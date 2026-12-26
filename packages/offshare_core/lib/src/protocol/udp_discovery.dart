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

    print('[WIN-DISCOVERY] Responder started');
    print(
        '[WIN-DISCOVERY] Listening on ${_socket!.address.address}:${_socket!.port}');

    _sub = _socket!.listen((event) {
      print('[WIN-DISCOVERY] Socket event: $event');

      if (event != RawSocketEvent.read) return;

      final datagram = _socket?.receive();

      if (datagram == null) {
        print('[WIN-DISCOVERY] READ event but receive() returned null');
        return;
      }

      if (!_active) {
        print('[WIN-DISCOVERY] Packet received but responder inactive');
        return;
      }

      print(
        '[WIN-DISCOVERY] Packet received from '
        '${datagram.address.address}:${datagram.port}',
      );

      try {
        final rawMessage = utf8.decode(datagram.data);
        print('[WIN-DISCOVERY] Payload: $rawMessage');

        final msg = jsonDecode(rawMessage);

        if (msg is! Map<String, dynamic>) {
          print('[WIN-DISCOVERY] Rejected: invalid JSON structure');
          return;
        }

        if (msg['type'] != 'OFFSHARE_DISCOVER' || msg['v'] != 1) {
          print('[WIN-DISCOVERY] Rejected: unexpected type/version');
          return;
        }

        final nonce = msg['nonce'] as String?;

        if (nonce == null || nonce.isEmpty) {
          print('[WIN-DISCOVERY] Rejected: missing nonce');
          return;
        }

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

        final sent = _socket?.send(
          reply,
          datagram.address,
          datagram.port,
        );

        print(
          '[WIN-DISCOVERY] Reply sent: $sent bytes to '
          '${datagram.address.address}:${datagram.port}',
        );
      } catch (e) {
        print('[WIN-DISCOVERY] ERROR: $e');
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

    print('========== DISCOVERY START ==========');
    print('[DISCOVERY] Nonce: $nonce');
    print('[DISCOVERY] UDP port: $udpPort');
    print('[DISCOVERY] Payload: ${utf8.decode(probeBytes)}');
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
      sock.listen(
        (event) {
          if (event != RawSocketEvent.read) return;

          // Drain all queued datagrams.
          while (true) {
            final dg = sock.receive();
            if (dg == null) break;

            print(
              '[DISCOVERY] UDP received from '
              '${dg.address.address}:${dg.port}',
            );

            try {
              final raw = utf8.decode(dg.data);
              print('[DISCOVERY] Response payload: $raw');

              final map = jsonDecode(raw);

              if (map is! Map<String, dynamic>) {
                print('[DISCOVERY] Rejected: invalid JSON');
                continue;
              }

              print('[DISCOVERY] Message type: ${map['type']}');
              print('[DISCOVERY] Response nonce: ${map['nonce']}');

              if (map['type'] != 'OFFSHARE_HOST') {
                print('[DISCOVERY] Rejected: unexpected message type');
                continue;
              }

              if (map['nonce'] != nonce) {
                print('[DISCOVERY] Rejected: nonce mismatch');
                continue;
              }

              final sid = map['sid'] as String?;
              final port = (map['port'] as num?)?.toInt();

              if (sid == null || port == null) {
                print('[DISCOVERY] Rejected: missing SID or TLS port');
                continue;
              }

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
            } catch (e, st) {
              print('[DISCOVERY] Response parsing error: $e');
              print(st);
            }
          }
        },
        onError: (Object error) {
          print('[DISCOVERY] Socket stream error: $error');
        },
        onDone: () {
          print('[DISCOVERY] Socket stream closed');
        },
      );
    }

    void sendProbe(
      RawDatagramSocket sock,
      InternetAddress target,
      String targetType,
    ) {
      try {
        final sent = sock.send(probeBytes, target, udpPort);

        print(
          '[DISCOVERY] Sent $sent bytes to $targetType '
          '${target.address}:$udpPort '
          'from ${sock.address.address}:${sock.port}',
        );
      } catch (e) {
        print(
          '[DISCOVERY] SEND ERROR to $targetType '
          '${target.address}:$udpPort : $e',
        );
      }
    }

    try {
      for (final iface in interfaces) {
        final localAddr = InternetAddress.tryParse(iface.localIp);

        if (localAddr == null) {
          print('[DISCOVERY] Invalid local IP: ${iface.localIp}');
          continue;
        }

        try {
          final sock = await RawDatagramSocket.bind(localAddr, 0);

          sock.broadcastEnabled = true;
          sockets.add(sock);
          collectFromSocket(sock);

          print(
            '[DISCOVERY] SOCKET BOUND: '
            'local=${sock.address.address}:${sock.port}, '
            'broadcast=${sock.broadcastEnabled}',
          );

          InternetAddress? gateway;

          if (iface.gatewayIp != null) {
            gateway = InternetAddress.tryParse(iface.gatewayIp!);
          }

// Windows OffShare hotspot uses 192.168.137.1.
// Android may not report its gateway through NetworkInterface.
          if (gateway == null && iface.localIp.startsWith('192.168.137.')) {
            gateway = InternetAddress.tryParse('192.168.137.1');
            print('[DISCOVERY] Using OffShare hotspot gateway fallback: '
                '${gateway!.address}');
          }

          if (gateway != null) {
            sendProbe(sock, gateway, 'GATEWAY');
          } else {
            print('[DISCOVERY] No usable gateway for ${iface.interfaceName}');
          }

          if (iface.broadcastIp != null) {
            final bcast = InternetAddress.tryParse(iface.broadcastIp!);

            if (bcast != null) {
              sendProbe(sock, bcast, 'BROADCAST');
            } else {
              print('[DISCOVERY] Invalid broadcast: ${iface.broadcastIp}');
            }
          } else {
            print('[DISCOVERY] No broadcast for ${iface.interfaceName}');
          }
        } catch (e) {
          print(
            '[DISCOVERY] SOCKET ERROR on '
            '${iface.interfaceName} (${iface.localIp}): $e',
          );
        }
      }

      if (extraTargets.isNotEmpty) {
        try {
          final sock = await RawDatagramSocket.bind(
            InternetAddress.anyIPv4,
            0,
          );

          sock.broadcastEnabled = true;
          sockets.add(sock);
          collectFromSocket(sock);

          print(
            '[DISCOVERY] EXTRA SOCKET BOUND: '
            '${sock.address.address}:${sock.port}',
          );

          for (final target in extraTargets) {
            sendProbe(sock, target, 'EXTRA TARGET');
          }
        } catch (e) {
          print('[DISCOVERY] EXTRA SOCKET ERROR: $e');
        }
      }

      if (sockets.isEmpty) {
        print('[DISCOVERY] ERROR: No UDP sockets could be bound');
      }

      print('[DISCOVERY] Waiting ${timeout.inMilliseconds} ms for replies');

      Timer(timeout, () {
        if (!completer.isCompleted) {
          print('[DISCOVERY] TIMEOUT. Hosts found: ${found.length}');
          completer.complete(found.values.toList());
        }
      });

      return await completer.future;
    } finally {
      for (final sock in sockets) {
        sock.close();
      }

      print('[DISCOVERY] Sockets closed');
      print('========== DISCOVERY END ==========');
    }
  }
}
