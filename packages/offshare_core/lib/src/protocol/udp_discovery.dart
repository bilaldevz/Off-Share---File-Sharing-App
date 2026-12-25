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

    print('[DISCOVERY] Starting discovery');
    print('[DISCOVERY] Interfaces found: ${interfaces.length}');

    for (final iface in interfaces) {
      print(
        '[DISCOVERY] Interface=${iface.interfaceName}, '
        'IP=${iface.localIp}, '
        'Gateway=${iface.gatewayIp}, '
        'Broadcast=${iface.broadcastIp}',
      );
    }

    final sockets = <RawDatagramSocket>[];
    final found = <String, DiscoveredHost>{};
    final completer = Completer<List<DiscoveredHost>>();

    void collectFromSocket(RawDatagramSocket sock) {
      sock.listen((event) {
        if (event != RawSocketEvent.read) return;

        final dg = sock.receive();
        if (dg == null) return;

        print(
          '[DISCOVERY] UDP packet received from '
          '${dg.address.address}:${dg.port}',
        );

        try {
          final map = jsonDecode(utf8.decode(dg.data));

          if (map is! Map<String, dynamic>) return;

          print('[DISCOVERY] Received message type: ${map['type']}');

          if (map['type'] != 'OFFSHARE_HOST' || map['nonce'] != nonce) {
            return;
          }

          final sid = map['sid'] as String?;
          final port = (map['port'] as num?)?.toInt();

          if (sid == null || port == null) return;

          final key = '${dg.address.address}:$port:$sid';

          found[key] = DiscoveredHost(
            hostAddress: dg.address,
            tlsPort: port,
            sessionId: sid,
            hostName: (map['host'] as String?) ?? 'OffShare Device',
            platform: DevicePlatform.fromWire(
              map['plat'] as String?,
            ),
          );

          print(
            '[DISCOVERY] HOST FOUND: '
            '${dg.address.address}:$port',
          );

          if (!completer.isCompleted) {
            Future<void>.delayed(
              const Duration(milliseconds: 200),
              () {
                if (!completer.isCompleted) {
                  completer.complete(found.values.toList());
                }
              },
            );
          }
        } catch (e) {
          print('[DISCOVERY] Error parsing UDP response: $e');
        }
      });
    }

    try {
      // Bind per-interface sockets where available.
      for (final iface in interfaces) {
        final localAddr = InternetAddress.tryParse(iface.localIp);

        if (localAddr == null) {
          print(
            '[DISCOVERY] Invalid local IP: ${iface.localIp}',
          );
          continue;
        }

        final sock = await RawDatagramSocket.bind(
          localAddr,
          0,
        );

        sock.broadcastEnabled = true;
        sockets.add(sock);
        collectFromSocket(sock);

        print(
          '[DISCOVERY] Socket bound to ${iface.localIp}',
        );

        if (iface.gatewayIp != null) {
          final gw = InternetAddress.tryParse(
            iface.gatewayIp!,
          );

          if (gw != null) {
            final sent = sock.send(
              probeBytes,
              gw,
              udpPort,
            );

            print(
              '[DISCOVERY] Sent $sent bytes to gateway '
              '${gw.address}:$udpPort',
            );
          }
        }

        if (iface.broadcastIp != null) {
          final bcast = InternetAddress.tryParse(
            iface.broadcastIp!,
          );

          if (bcast != null) {
            final sent = sock.send(
              probeBytes,
              bcast,
              udpPort,
            );

            print(
              '[DISCOVERY] Sent $sent bytes to broadcast '
              '${bcast.address}:$udpPort',
            );
          } else {
            print(
              '[DISCOVERY] Invalid broadcast address: '
              '${iface.broadcastIp}',
            );
          }
        } else {
          print(
            '[DISCOVERY] No broadcast address for '
            '${iface.interfaceName}',
          );
        }
      }

      if (extraTargets.isNotEmpty) {
        final sock = await RawDatagramSocket.bind(
          InternetAddress.anyIPv4,
          0,
        );

        sock.broadcastEnabled = true;
        sockets.add(sock);
        collectFromSocket(sock);

        for (final target in extraTargets) {
          final sent = sock.send(
            probeBytes,
            target,
            udpPort,
          );

          print(
            '[DISCOVERY] Sent $sent bytes to extra target '
            '${target.address}:$udpPort',
          );
        }
      }

      Timer(timeout, () {
        if (!completer.isCompleted) {
          print(
            '[DISCOVERY] Timeout. Hosts found: ${found.length}',
          );

          completer.complete(found.values.toList());
        }
      });

      return await completer.future;
    } finally {
      for (final sock in sockets) {
        sock.close();
      }

      print('[DISCOVERY] Sockets closed');
    }
  }
}
