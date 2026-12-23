import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../crypto/ephemeral_cert.dart';
import 'network_platform.dart';

/// Communicates with the supervised C# child process `OffShareNetHelper.exe`
/// over newline-delimited JSON-RPC via stdin/stdout (SRS §3.3.2 / §4.14).
class WindowsNetworkAdapter implements NetworkPlatform {
  WindowsNetworkAdapter({this.helperExecutablePath});

  final String? helperExecutablePath;

  Process? _proc;
  StreamSubscription<String>? _stdoutSub;
  final Map<String, Completer<dynamic>> _pending = {};
  final _events = StreamController<NativeNetworkEvent>.broadcast();
  int _seq = 0;

  String _resolveHelperExe() {
    if (helperExecutablePath != null &&
        File(helperExecutablePath!).existsSync()) {
      return helperExecutablePath!;
    }
    final exeDir = File(Platform.resolvedExecutable).parent.path;
    final candidates = <String>[
      '$exeDir${Platform.pathSeparator}OffShareNetHelper.exe',
      'd:\\offshare\\native\\windows\\OffShareNetHelper\\bin\\Release\\net10.0-windows10.0.19041.0\\OffShareNetHelper.exe',
      'd:\\offshare\\native\\windows\\OffShareNetHelper\\bin\\Debug\\net10.0-windows10.0.19041.0\\OffShareNetHelper.exe',
      '${Directory.current.path}${Platform.pathSeparator}native${Platform.pathSeparator}windows${Platform.pathSeparator}OffShareNetHelper${Platform.pathSeparator}bin${Platform.pathSeparator}Release${Platform.pathSeparator}net10.0-windows10.0.19041.0${Platform.pathSeparator}OffShareNetHelper.exe',
      '${Directory.current.parent.path}${Platform.pathSeparator}native${Platform.pathSeparator}windows${Platform.pathSeparator}OffShareNetHelper${Platform.pathSeparator}bin${Platform.pathSeparator}Release${Platform.pathSeparator}net10.0-windows10.0.19041.0${Platform.pathSeparator}OffShareNetHelper.exe',
      '${Directory.current.parent.parent.path}${Platform.pathSeparator}native${Platform.pathSeparator}windows${Platform.pathSeparator}OffShareNetHelper${Platform.pathSeparator}bin${Platform.pathSeparator}Release${Platform.pathSeparator}net10.0-windows10.0.19041.0${Platform.pathSeparator}OffShareNetHelper.exe',
    ];
    for (final path in candidates) {
      if (File(path).existsSync()) return path;
    }
    throw StateError(
      'OffShareNetHelper.exe not found. Build native/windows/OffShareNetHelper first.',
    );
  }

  Future<void> _ensureRunning() async {
    if (_proc != null) return;
    final exe = _resolveHelperExe();
    _proc = await Process.start(
      exe,
      ['--parent-pid', '$pid'],
      runInShell: false,
    );
    _stdoutSub = _proc!.stdout
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen(_onLine, onDone: _onHelperExit);
  }

  void _onLine(String line) {
    if (line.trim().isEmpty) return;
    try {
      final map = jsonDecode(line) as Map<String, dynamic>;
      if (map.containsKey('event')) {
        final evName = map['event'] as String?;
        final data = map['data'];
        final type = switch (evName) {
          'onHostReady' => NativeNetworkEventType.hostReady,
          'onHotspotStopped' => NativeNetworkEventType.hostStopped,
          'onClientConnected' => NativeNetworkEventType.clientConnected,
          'onClientDisconnected' => NativeNetworkEventType.clientDisconnected,
          _ => NativeNetworkEventType.hardwareError,
        };
        _events.add(NativeNetworkEvent(type: type, message: jsonEncode(data)));
        return;
      }

      final id = map['id'] as String?;
      if (id != null && _pending.containsKey(id)) {
        final completer = _pending.remove(id)!;
        final err = map['error'] as String?;
        if (err != null) {
          completer.completeError(StateError(err));
        } else {
          completer.complete(map['result']);
        }
      }
    } catch (_) {}
  }

  void _onHelperExit() {
    _proc = null;
    for (final c in _pending.values) {
      if (!c.isCompleted) {
        c.completeError(StateError('OffShareNetHelper exited unexpectedly.'));
      }
    }
    _pending.clear();
  }

  Future<dynamic> _rpc(
    String method, [
    Map<String, Object?>? params,
  ]) async {
    await _ensureRunning();
    final id = 'rpc_${++_seq}';
    final completer = Completer<dynamic>();
    _pending[id] = completer;

    final line = jsonEncode({
      'id': id,
      'method': method,
      if (params != null) 'params': params,
    });
    _proc!.stdin.writeln(line);
    await _proc!.stdin.flush();
    return completer.future.timeout(const Duration(seconds: 15));
  }

  @override
  Future<NetworkCapabilities> checkCapabilities() async {
    final res = Map<String, dynamic>.from(
      await _rpc('checkCapabilities') as Map,
    );
    final conflict = res['mobileHotspotConflict'] as bool? ?? false;
    final wifiEnabled = res['wifiEnabled'] as bool? ?? false;
    final wfd = res['wifiDirectSupported'] as bool? ?? false;
    return NetworkCapabilities(
      wifiPresent: res['wifiPresent'] as bool? ?? false,
      wifiEnabled: wifiEnabled,
      canHostHotspot: wifiEnabled && wfd && !conflict,
      mobileHotspotConflict: conflict,
      platformDetails: 'Windows ${res['windowsVersion']} (${res['details']})',
    );
  }

  @override
  Future<HotspotHostResult> startHost({
    String? preferredSsid,
    String? preferredPassphrase,
  }) async {
    final res = Map<String, dynamic>.from(
      await _rpc('startLegacyHotspot', {
        'ssid': preferredSsid ?? 'OffShare-Win',
        'passphrase':
            preferredPassphrase ?? EphemeralCrypto.generateHotspotPassphrase(),
      }) as Map,
    );
    final ifaces = (res['interfaces'] as List?) ?? const [];
    final first = ifaces.isNotEmpty
        ? Map<String, dynamic>.from(ifaces.first as Map)
        : null;
    return HotspotHostResult(
      ssid: res['ssid'] as String,
      passphrase: res['passphrase'] as String,
      localIp: first?['localIp'] as String?,
      interfaceName: first?['interfaceName'] as String?,
    );
  }

  @override
  Future<void> stopHost() async {
    if (_proc == null) return;
    try {
      await _rpc('stopLegacyHotspot');
    } catch (_) {}
  }

  @override
  Future<HotspotInterfaceInfo> joinNetwork({
    required String ssid,
    required String passphrase,
  }) async {
    final ifaces = await getHotspotInterfaces();
    if (ifaces.isEmpty) {
      throw StateError(
        'No active Wi-Fi interface found. Connect to "$ssid" in Windows Wi-Fi settings first.',
      );
    }
    return ifaces.first;
  }

  @override
  Future<void> leaveNetwork() async {}

  @override
  Future<List<HotspotInterfaceInfo>> getHotspotInterfaces() async {
    final list = (await _rpc('getHotspotInterfaces') as List?) ?? const [];
    return list.map((raw) {
      final m = Map<String, dynamic>.from(raw as Map);
      return HotspotInterfaceInfo(
        interfaceName: m['interfaceName'] as String? ?? 'Wi-Fi',
        localIp: m['localIp'] as String,
        subnetMask: m['subnetMask'] as String? ?? '255.255.255.0',
        gatewayIp: m['gatewayIp'] as String?,
        broadcastIp: m['broadcastIp'] as String?,
        isWifiDirect: m['isWifiDirect'] as bool? ?? false,
      );
    }).toList();
  }

  @override
  Stream<NativeNetworkEvent> get events => _events.stream;

  Future<void> dispose() async {
    await stopHost();
    await _stdoutSub?.cancel();
    _proc?.kill();
    _proc = null;
    await _events.close();
  }
}
