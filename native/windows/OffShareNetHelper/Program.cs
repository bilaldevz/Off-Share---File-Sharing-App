using System.Diagnostics;
using System.Net;
using System.Net.NetworkInformation;
using System.Net.Sockets;
using System.Text.Json;
using System.Text.Json.Serialization;
using Windows.Devices.Enumeration;
using Windows.Devices.WiFiDirect;
using Windows.Networking.Connectivity;
using Windows.Networking.NetworkOperators;
using Windows.Security.Credentials;

namespace OffShareNetHelper;

internal static class Program
{
    private static readonly SemaphoreSlim WriteLock = new(1, 1);
    private static readonly JsonSerializerOptions JsonOpts = new()
    {
        PropertyNamingPolicy = JsonNamingPolicy.CamelCase,
        DefaultIgnoreCondition = JsonIgnoreCondition.WhenWritingNull
    };

    private static WiFiDirectAdvertisementPublisher? _publisher;
    private static WiFiDirectConnectionListener? _listener;
    private static readonly List<WiFiDirectDevice> _connectedP2pDevices = new();

    public static async Task<int> Main(string[] args)
    {
        // Watch parent PID if passed (--parent-pid <pid>) so orphaned helpers never leave SoftAP up.
        int? parentPid = ParseParentPid(args);
        if (parentPid.HasValue)
        {
            _ = Task.Run(() => WatchParentProcess(parentPid.Value));
        }

        // Also allow quick CLI diagnostic mode: `OffShareNetHelper.exe --probe`
        if (args.Contains("--probe", StringComparer.OrdinalIgnoreCase))
        {
            var caps = await CheckCapabilitiesAsync();
            var ifaces = GetHotspotInterfaces();
            Console.WriteLine(JsonSerializer.Serialize(new { capabilities = caps, interfaces = ifaces }, JsonOpts));
            return 0;
        }

        try
        {
            while (true)
            {
                var line = await Console.In.ReadLineAsync();
                if (line is null)
                {
                    // Stdin EOF -> Flutter parent closed or crashed; stop SoftAP cleanly.
                    break;
                }
                if (string.IsNullOrWhiteSpace(line)) continue;

                _ = Task.Run(() => HandleLineAsync(line));
            }
        }
        finally
        {
            StopLegacyHotspot();
        }

        return 0;
    }

    private static int? ParseParentPid(string[] args)
    {
        for (int i = 0; i < args.Length - 1; i++)
        {
            if (args[i] == "--parent-pid" && int.TryParse(args[i + 1], out int pid))
            {
                return pid;
            }
        }
        return null;
    }

    private static async Task WatchParentProcess(int parentPid)
    {
        try
        {
            using var proc = Process.GetProcessById(parentPid);
            await proc.WaitForExitAsync();
        }
        catch
        {
            // Parent already exited.
        }
        StopLegacyHotspot();
        Environment.Exit(0);
    }

    private static async Task HandleLineAsync(string line)
    {
        string? id = null;
        try
        {
            using var doc = JsonDocument.Parse(line);
            var root = doc.RootElement;
            id = root.TryGetProperty("id", out var idEl) ? idEl.GetString() : null;
            var method = root.TryGetProperty("method", out var mEl) ? mEl.GetString() : null;
            root.TryGetProperty("params", out var pEl);

            object? result = method switch
            {
                "checkCapabilities" => await CheckCapabilitiesAsync(),
                "startLegacyHotspot" => await StartLegacyHotspotAsync(pEl),
                "stopLegacyHotspot" => StopLegacyHotspotResponse(),
                "getHotspotInterfaces" => GetHotspotInterfaces(),
                "ping" => new { ok = true, pid = Environment.ProcessId },
                _ => throw new InvalidOperationException($"Unknown IPC method: {method}")
            };

            await WriteResponseAsync(id, result, null);
        }
        catch (Exception ex)
        {
            await WriteResponseAsync(id, null, ex.Message);
        }
    }

    private static Task<object> CheckCapabilitiesAsync()
    {
        var nics = NetworkInterface.GetAllNetworkInterfaces();
        var wirelessNics = nics
            .Where(n => n.NetworkInterfaceType == NetworkInterfaceType.Wireless80211 ||
                        n.Description.Contains("Wi-Fi Direct", StringComparison.OrdinalIgnoreCase))
            .ToList();

        bool wifiPresent = wirelessNics.Count > 0;
        bool wifiEnabled = wirelessNics.Any(n => n.OperationalStatus == OperationalStatus.Up);

        bool wifiDirectSupported = false;
        string? adapterInfo = null;
        try
        {
            var selector = WiFiDirectDevice.GetDeviceSelector(WiFiDirectDeviceSelectorType.AssociationEndpoint);
            var probePub = new WiFiDirectAdvertisementPublisher();
            _ = probePub.Advertisement.LegacySettings;
            wifiDirectSupported = wifiPresent && !string.IsNullOrEmpty(selector);
            adapterInfo = $"WirelessNics={wirelessNics.Count}, WfdReady={wifiDirectSupported}";
        }
        catch (Exception ex)
        {
            wifiDirectSupported = false;
            adapterInfo = $"WiFiDirect unavailable: {ex.Message}";
        }

        bool mobileHotspotConflict = false;
        try
        {
            var profiles = NetworkInformation.GetConnectionProfiles();
            foreach (var profile in profiles)
            {
                if (profile.GetNetworkConnectivityLevel() == NetworkConnectivityLevel.None)
                    continue;
                var tethering = NetworkOperatorTetheringManager.CreateFromConnectionProfile(profile);
                if (tethering != null &&
                    tethering.TetheringOperationalState != TetheringOperationalState.Off)
                {
                    mobileHotspotConflict = true;
                    break;
                }
            }
        }
        catch
        {
            // Ignore when no tethering-capable profile exists (offline device).
        }

        return Task.FromResult<object>(new
        {
            wifiPresent,
            wifiEnabled,
            wifiDirectSupported,
            mobileHotspotConflict,
            windowsVersion = Environment.OSVersion.Version.ToString(),
            details = adapterInfo
        });
    }

    private static async Task<object> StartLegacyHotspotAsync(JsonElement paramsEl)
    {
        string ssid = paramsEl.ValueKind == JsonValueKind.Object &&
                      paramsEl.TryGetProperty("ssid", out var sEl) &&
                      !string.IsNullOrWhiteSpace(sEl.GetString())
            ? sEl.GetString()!
            : $"OffShare-{Random.Shared.Next(1000, 9999)}";

        string passphrase = paramsEl.ValueKind == JsonValueKind.Object &&
                            paramsEl.TryGetProperty("passphrase", out var pEl) &&
                            !string.IsNullOrWhiteSpace(pEl.GetString())
            ? pEl.GetString()!
            : throw new ArgumentException("Missing hotspot passphrase");

        StopLegacyHotspot();

        var publisher = new WiFiDirectAdvertisementPublisher();
        publisher.Advertisement.IsAutonomousGroupOwnerEnabled = true;
        publisher.Advertisement.ListenStateDiscoverability =
            WiFiDirectAdvertisementListenStateDiscoverability.Normal;

        var legacy = publisher.Advertisement.LegacySettings;
        legacy.IsEnabled = true;
        legacy.Ssid = ssid;
        legacy.Passphrase = new PasswordCredential
        {
            Password = passphrase
        };

        var startedTcs = new TaskCompletionSource<bool>(TaskCreationOptions.RunContinuationsAsynchronously);

        publisher.StatusChanged += (sender, args) =>
        {
            if (args.Status == WiFiDirectAdvertisementPublisherStatus.Started)
            {
                startedTcs.TrySetResult(true);
            }
            else if (args.Status == WiFiDirectAdvertisementPublisherStatus.Aborted)
            {
                startedTcs.TrySetException(
                    new InvalidOperationException($"Wi-Fi Direct SoftAP aborted: {args.Error}"));
                _ = EmitEventAsync("onHotspotStopped", new { reason = args.Error.ToString() });
            }
            else if (args.Status == WiFiDirectAdvertisementPublisherStatus.Stopped)
            {
                _ = EmitEventAsync("onHotspotStopped", new { reason = "stopped" });
            }
        };

        var listener = new WiFiDirectConnectionListener();
        listener.ConnectionRequested += async (sender, reqArgs) =>
        {
            try
            {
                using var req = reqArgs.GetConnectionRequest();
                var dev = await WiFiDirectDevice.FromIdAsync(req.DeviceInformation.Id);
                if (dev != null)
                {
                    lock (_connectedP2pDevices) _connectedP2pDevices.Add(dev);
                    await EmitEventAsync("onClientConnected", new { name = req.DeviceInformation.Name });
                }
            }
            catch
            {
                // Legacy WPA2 clients associate via standard 802.11 without P2P handshake.
            }
        };

        _publisher = publisher;
        _listener = listener;
        publisher.Start();

        using var timeoutCts = new CancellationTokenSource(TimeSpan.FromSeconds(12));
        using var reg = timeoutCts.Token.Register(() =>
            startedTcs.TrySetException(new TimeoutException("Timed out waiting for Wi-Fi Direct SoftAP startup.")));

        await startedTcs.Task;

        // Wait for a usable Wi-Fi Direct IPv4 address.
        List<object> ifaces = new();

        for (int attempt = 0; attempt < 20; attempt++)
        {
            ifaces = GetHotspotInterfaces()
                .Where(x =>
                {
                    var json = JsonSerializer.SerializeToElement(x);
                    var isWfd = json.GetProperty("isWifiDirect").GetBoolean();
                    var ip = IPAddress.Parse(json.GetProperty("localIp").GetString()!);

                    return isWfd &&
                           ip.AddressFamily == AddressFamily.InterNetwork &&
                           !IPAddress.IsLoopback(ip) &&
                           !ip.ToString().StartsWith("169.254.");
                })
                .ToList();

            if (ifaces.Any()) break;

            await Task.Delay(250);
        }

        if (ifaces.Count == 0)
        {
            StopLegacyHotspot();

            throw new InvalidOperationException(
                "WFD_NETWORK_NOT_READY: Wi-Fi Direct started, but no usable Wi-Fi Direct IPv4 address was assigned.");
        }

        await EmitEventAsync("onHostReady", new { ssid });
        return new
        {
            ok = true,
            ssid,
            passphrase,
            interfaces = ifaces
        };
    }

    private static object StopLegacyHotspotResponse()
    {
        StopLegacyHotspot();
        return new { ok = true };
    }

    private static void StopLegacyHotspot()
    {
        try
        {
            if (_publisher != null)
            {
                if (_publisher.Status == WiFiDirectAdvertisementPublisherStatus.Started)
                {
                    _publisher.Stop();
                }
                _publisher = null;
            }
        }
        catch
        {
            _publisher = null;
        }

        _listener = null;
        lock (_connectedP2pDevices)
        {
            foreach (var d in _connectedP2pDevices)
            {
                d.Dispose();
            }
            _connectedP2pDevices.Clear();
        }
    }

    private static List<object> GetHotspotInterfaces()
    {
        var results = new List<object>();
        foreach (var nic in NetworkInterface.GetAllNetworkInterfaces())
        {
            if (nic.OperationalStatus != OperationalStatus.Up) continue;
            if (nic.NetworkInterfaceType == NetworkInterfaceType.Loopback) continue;

            bool isWifiOrWfd =
                nic.NetworkInterfaceType == NetworkInterfaceType.Wireless80211 ||
                nic.Description.Contains("Wi-Fi Direct", StringComparison.OrdinalIgnoreCase) ||
                nic.Description.Contains("Microsoft Wi-Fi", StringComparison.OrdinalIgnoreCase) ||
                nic.Description.Contains("Wireless", StringComparison.OrdinalIgnoreCase);

            if (!isWifiOrWfd) continue;

            var ipProps = nic.GetIPProperties();
            string? gatewayIp = ipProps.GatewayAddresses
                .Select(g => g.Address)
                .FirstOrDefault(a => a.AddressFamily == AddressFamily.InterNetwork)
                ?.ToString();

            bool isWfd = nic.Description.Contains("Wi-Fi Direct", StringComparison.OrdinalIgnoreCase);

            foreach (var ua in ipProps.UnicastAddresses)
            {
                if (ua.Address.AddressFamily != AddressFamily.InterNetwork) continue;
                var mask = ua.IPv4Mask ?? IPAddress.Parse("255.255.255.0");
                var broadcast = ComputeDirectedBroadcast(ua.Address, mask);

                results.Add(new
                {
                    interfaceName = $"{nic.Name} ({nic.Description})",
                    localIp = ua.Address.ToString(),
                    subnetMask = mask.ToString(),
                    gatewayIp,
                    broadcastIp = broadcast.ToString(),
                    isWifiDirect = isWfd
                });
            }
        }
        return results;
    }

    private static IPAddress ComputeDirectedBroadcast(IPAddress ip, IPAddress mask)
    {
        var ipBytes = ip.GetAddressBytes();
        var maskBytes = mask.GetAddressBytes();
        var bcast = new byte[4];
        for (int i = 0; i < 4; i++)
        {
            bcast[i] = (byte)(ipBytes[i] | ~maskBytes[i]);
        }
        return new IPAddress(bcast);
    }

    private static async Task WriteResponseAsync(string? id, object? result, string? error)
    {
        var payload = JsonSerializer.Serialize(new { id, result, error }, JsonOpts);
        await WriteLock.WaitAsync();
        try
        {
            await Console.Out.WriteLineAsync(payload);
            await Console.Out.FlushAsync();
        }
        finally
        {
            WriteLock.Release();
        }
    }

    private static async Task EmitEventAsync(string eventName, object data)
    {
        var payload = JsonSerializer.Serialize(new { @event = eventName, data }, JsonOpts);
        await WriteLock.WaitAsync();
        try
        {
            await Console.Out.WriteLineAsync(payload);
            await Console.Out.FlushAsync();
        }
        finally
        {
            WriteLock.Release();
        }
    }
}
