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

      final socket = _socket;
      if (socket == null) return;

      while (true) {
        final datagram = socket.receive();
        if (datagram == null) break;
        if (!_active) continue;

        try {
          final msg = jsonDecode(utf8.decode(datagram.data));
          if (msg is! Map<String, dynamic> ||
              msg['type'] != 'OFFSHARE_DISCOVER' ||
              msg['v'] != 1) {
            continue;
          }
          final nonce = msg['nonce'] as String?;
          if (nonce == null || nonce.isEmpty) continue;

          socket.send(
            utf8.encode(
              jsonEncode({
                'type': 'OFFSHARE_HOST',
                'v': 1,
                'sid': sessionId,
                'host': hostName,
                'plat': platform.wireValue,
                'port': tlsPort,
                'nonce': nonce,
              }),
            ),
            datagram.address,
            datagram.port,
          );
        } catch (_) {
          // Ignore malformed datagrams on the local network.
        }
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

/// Receiver-side UDP discovery prober targeting the reported gateway and
/// directed broadcast for each local IPv4 interface.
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
    Timer? timeoutTimer;
    Timer? settleTimer;
    Object? firstSocketError;
    var attemptedProbes = 0;
    var sentProbes = 0;

    void collectFromSocket(RawDatagramSocket sock) {
      sock.listen((event) {
        if (event != RawSocketEvent.read) return;

        while (true) {
          final datagram = sock.receive();
          if (datagram == null) break;

          try {
            final message = jsonDecode(utf8.decode(datagram.data));
            if (message is! Map<String, dynamic> ||
                message['type'] != 'OFFSHARE_HOST' ||
                message['nonce'] != nonce) {
              continue;
            }

            final sessionId = message['sid'] as String?;
            final port = (message['port'] as num?)?.toInt();
            if (sessionId == null ||
                sessionId.isEmpty ||
                port == null ||
                port < 1 ||
                port > 65535) {
              continue;
            }

            final key = '${datagram.address.address}:$port:$sessionId';
            found[key] = DiscoveredHost(
              hostAddress: datagram.address,
              tlsPort: port,
              sessionId: sessionId,
              hostName: (message['host'] as String?) ?? 'OffShare Device',
              platform: DevicePlatform.fromWire(message['plat'] as String?),
            );

            settleTimer ??= Timer(const Duration(milliseconds: 200), () {
              if (!completer.isCompleted) {
                completer.complete(found.values.toList());
              }
            });
          } catch (_) {
            // Ignore malformed or unrelated datagrams.
          }
        }
      });
    }

    void sendProbe(
      RawDatagramSocket sock,
      InternetAddress target,
    ) {
      attemptedProbes++;
      sentProbes += sock.send(probeBytes, target, udpPort);
    }

    try {
      for (final iface in interfaces) {
        final localAddr = InternetAddress.tryParse(iface.localIp);
        if (localAddr == null || localAddr.type != InternetAddressType.IPv4) {
          continue;
        }

        try {
          final sock = await RawDatagramSocket.bind(localAddr, 0);
          sock.broadcastEnabled = true;
          sockets.add(sock);
          collectFromSocket(sock);

          final gateway = iface.gatewayIp == null
              ? null
              : InternetAddress.tryParse(iface.gatewayIp!);
          if (gateway != null && gateway.type == InternetAddressType.IPv4) {
            try {
              sendProbe(sock, gateway);
            } on SocketException catch (error) {
              firstSocketError ??= error;
            }
          }
          if (iface.broadcastIp != null) {
            final broadcast = InternetAddress.tryParse(iface.broadcastIp!);
            if (broadcast != null &&
                broadcast.type == InternetAddressType.IPv4) {
              try {
                sendProbe(sock, broadcast);
              } on SocketException catch (error) {
                firstSocketError ??= error;
              }
            }
          }
        } on SocketException catch (error) {
          firstSocketError ??= error;
        }
      }

      if (extraTargets.isNotEmpty) {
        final sock = await RawDatagramSocket.bind(InternetAddress.anyIPv4, 0);
        sock.broadcastEnabled = true;
        sockets.add(sock);
        collectFromSocket(sock);
        for (final target in extraTargets) {
          if (target.type != InternetAddressType.IPv4) continue;
          try {
            sendProbe(sock, target);
          } on SocketException catch (error) {
            firstSocketError ??= error;
          }
        }
      }

      if (sockets.isEmpty && interfaces.isNotEmpty) {
        throw StateError(
          'Could not bind a UDP socket to any available IPv4 interface'
          '${firstSocketError == null ? '.' : ': $firstSocketError'}',
        );
      }

      if (attemptedProbes > 0 && sentProbes == 0) {
        throw StateError(
          'Could not send UDP discovery probes'
          '${firstSocketError == null ? '.' : ': $firstSocketError'}',
        );
      }
      timeoutTimer = Timer(timeout, () {
        if (!completer.isCompleted) {
          completer.complete(found.values.toList());
        }
      });

      return await completer.future;
    } finally {
      timeoutTimer?.cancel();
      settleTimer?.cancel();
      for (final sock in sockets) {
        sock.close();
      }
    }
  }
}
