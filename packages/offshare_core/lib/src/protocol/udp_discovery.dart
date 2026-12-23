import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../crypto/ephemeral_cert.dart';
import '../models/session_models.dart';
import '../platform/network_platform.dart';

class DiscoveredHost {
  const DiscoveredHost({
    required this.hostAddress,
    required this.tlsPort,
    required this.sessionId,
    required this.hostName,
    required this.platform,
  });

  final InternetAddress hostAddress;
  final int tlsPort;
  final String sessionId;
  final String hostName;
  final DevicePlatform platform;
}

/// Sender-side UDP discovery responder on port 53318 (SRS §4.3.4 / Fig 4.14).
class UdpDiscoveryResponder {
  UdpDiscoveryResponder({
    required this.sessionId,
    required this.hostName,
    required this.platform,
    required this.tlsPort,
    this.udpPort = 53318,
  });

  final String sessionId;
  final String hostName;
  final DevicePlatform platform;
  final int tlsPort;
  final int udpPort;

  RawDatagramSocket? _socket;
  StreamSubscription<RawSocketEvent>? _sub;
  bool _active = true;

  int get boundPort => _socket?.port ?? udpPort;

  Future<void> start({InternetAddress? bindAddress}) async {
    _socket = await RawDatagramSocket.bind(
      bindAddress ?? InternetAddress.anyIPv4,
      udpPort,
      reuseAddress: true,
    );
    _socket!.broadcastEnabled = true;
    _sub = _socket!.listen((event) {
      if (event != RawSocketEvent.read) return;
      final datagram = _socket?.receive();
      if (datagram == null || !_active) return;

      try {
        final msg = jsonDecode(utf8.decode(datagram.data));
        if (msg is! Map<String, dynamic>) return;
        if (msg['type'] != 'OFFSHARE_DISCOVER' || msg['v'] != 1) return;
        final nonce = msg['nonce'] as String?;
        if (nonce == null || nonce.isEmpty) return;

        final reply = utf8.encode(
          jsonEncode({
            'type': 'OFFSHARE_HOST',
            'v': 1,
            'sid': sessionId,
            'host': hostName,
            'plat': platform.wireValue,
            'port': tlsPort,
            'nonce': nonce,
          }),
        );
        _socket?.send(reply, datagram.address, datagram.port);
      } catch (_) {
        // Ignore malformed UDP datagrams on local network.
      }
    });
  }

  void setAcceptingDiscovery(bool active) {
    _active = active;
  }

  Future<void> stop() async {
    _active = false;
    await _sub?.cancel();
    _socket?.close();
    _socket = null;
  }
}

/// Receiver-side UDP discovery prober targeting hotspot gateway unicast +
/// directed broadcast simultaneously (SRS §4.14 Interface Discovery).
class UdpDiscoveryProber {
  UdpDiscoveryProber({this.udpPort = 53318});

  final int udpPort;

  Future<List<DiscoveredHost>> discover({
    required List<HotspotInterfaceInfo> interfaces,
    List<InternetAddress> extraTargets = const [],
    Duration timeout = const Duration(seconds: 3),
  }) async {
    final nonce = EphemeralCrypto.generateTokenHex(8);
    final probeBytes = utf8.encode(
      jsonEncode({
        'type': 'OFFSHARE_DISCOVER',
        'v': 1,
        'nonce': nonce,
      }),
    );

    final sockets = <RawDatagramSocket>[];
    final found = <String, DiscoveredHost>{};
    final completer = Completer<List<DiscoveredHost>>();

    void collectFromSocket(RawDatagramSocket sock) {
      sock.listen((event) {
        if (event != RawSocketEvent.read) return;
        final dg = sock.receive();
        if (dg == null) return;
        try {
          final map = jsonDecode(utf8.decode(dg.data));
          if (map is! Map<String, dynamic>) return;
          if (map['type'] != 'OFFSHARE_HOST' || map['nonce'] != nonce) return;
          final sid = map['sid'] as String?;
          final port = (map['port'] as num?)?.toInt();
          if (sid == null || port == null) return;
          final key = '${dg.address.address}:$port:$sid';
          found[key] = DiscoveredHost(
            hostAddress: dg.address,
            tlsPort: port,
            sessionId: sid,
            hostName: (map['host'] as String?) ?? 'OffShare Device',
            platform: DevicePlatform.fromWire(map['plat'] as String?),
          );
          if (!completer.isCompleted) {
            // Give other interfaces a brief 200ms window, or complete quickly.
            Future<void>.delayed(const Duration(milliseconds: 200), () {
              if (!completer.isCompleted) {
                completer.complete(found.values.toList());
              }
            });
          }
        } catch (_) {}
      });
    }

    try {
      // Bind per-interface sockets where available so traffic stays on hotspot.
      for (final iface in interfaces) {
        final localAddr = InternetAddress.tryParse(iface.localIp);
        if (localAddr == null) continue;
        final sock = await RawDatagramSocket.bind(localAddr, 0);
        sock.broadcastEnabled = true;
        sockets.add(sock);
        collectFromSocket(sock);

        if (iface.gatewayIp != null) {
          final gw = InternetAddress.tryParse(iface.gatewayIp!);
          if (gw != null) sock.send(probeBytes, gw, udpPort);
        }
        if (iface.broadcastIp != null) {
          final bcast = InternetAddress.tryParse(iface.broadcastIp!);
          if (bcast != null) sock.send(probeBytes, bcast, udpPort);
        }
      }

      if (extraTargets.isNotEmpty) {
        final sock = await RawDatagramSocket.bind(InternetAddress.anyIPv4, 0);
        sock.broadcastEnabled = true;
        sockets.add(sock);
        collectFromSocket(sock);
        for (final target in extraTargets) {
          sock.send(probeBytes, target, udpPort);
        }
      }

      Timer(timeout, () {
        if (!completer.isCompleted) {
          completer.complete(found.values.toList());
        }
      });

      return await completer.future;
    } finally {
      for (final sock in sockets) {
        sock.close();
      }
    }
  }
}
