/// Describes a local network interface bound to the active hotspot subnet.
class HotspotInterfaceInfo {
  const HotspotInterfaceInfo({
    required this.interfaceName,
    required this.localIp,
    required this.subnetMask,
    this.gatewayIp,
    this.broadcastIp,
    this.ssid,
    this.isWifiDirect = false,
  });

  final String interfaceName;
  final String localIp;
  final String subnetMask;
  final String? gatewayIp;
  final String? broadcastIp;
  final String? ssid;
  final bool isWifiDirect;
}

/// Result returned when starting a local hotspot on Android or Windows.
class HotspotHostResult {
  const HotspotHostResult({
    required this.ssid,
    required this.passphrase,
    this.localIp,
    this.interfaceName,
  });

  final String ssid;
  final String passphrase;
  final String? localIp;
  final String? interfaceName;
}

/// Capabilities and conflict status checked before starting a session.
class NetworkCapabilities {
  const NetworkCapabilities({
    required this.wifiPresent,
    required this.wifiEnabled,
    required this.canHostHotspot,
    this.mobileHotspotConflict = false,
    this.locationOrNearbyPermissionGranted = true,
    this.cameraPermissionGranted = true,
    this.platformDetails,
  });

  final bool wifiPresent;
  final bool wifiEnabled;
  final bool canHostHotspot;
  final bool mobileHotspotConflict;
  final bool locationOrNearbyPermissionGranted;
  final bool cameraPermissionGranted;
  final String? platformDetails;
}

/// Hotspot connectivity status events emitted by the native adapter.
enum NativeNetworkEventType {
  hostReady,
  hostStopped,
  clientConnected,
  clientDisconnected,
  joinedNetworkAvailable,
  joinedNetworkLost,
  hardwareError,
}

class NativeNetworkEvent {
  const NativeNetworkEvent({
    required this.type,
    this.message,
  });

  final NativeNetworkEventType type;
  final String? message;
}

/// Platform abstraction for Android (Kotlin) and Windows (C# OffShareNetHelper).
abstract class NetworkPlatform {
  Future<NetworkCapabilities> checkCapabilities();

  Future<HotspotHostResult> startHost({
    String? preferredSsid,
    String? preferredPassphrase,
  });

  Future<void> stopHost();

  /// Joins a hotspot (automatic via WifiNetworkSpecifier on Android QR;
  /// on Windows manual Wi-Fi, verifies interface presence & binds route).
  Future<HotspotInterfaceInfo> joinNetwork({
    required String ssid,
    required String passphrase,
  });

  Future<void> leaveNetwork();

  /// Returns active non-loopback Wi-Fi / hotspot interfaces with gateway & broadcast.
  Future<List<HotspotInterfaceInfo>> getHotspotInterfaces();

  Stream<NativeNetworkEvent> get events;
}

/// Handle representing an in-progress atomic receiver write target
/// (`MediaStore IS_PENDING=1` on Android 10+, `.part` temp file on Windows).
abstract class PendingFileHandle {
  Future<void> writeChunk(List<int> bytes);
  Future<String> commit({required String safeTargetName});
  Future<void> abortAndDelete();
}

/// Abstract receiver storage layer so core transfer logic stays OS-agnostic.
abstract class SafeFileStore {
  Future<PendingFileHandle> openPending({
    required String fileId,
    required String originalFileName,
    required int expectedSize,
  });
}

/// Sender-side random-access/streamed source reader (local storage only).
abstract class LocalFileSource {
  Stream<List<int>> openChunkStream(String localSourceRef, {int chunkSize});
}
