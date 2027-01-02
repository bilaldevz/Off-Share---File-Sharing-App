import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart' as crypto;

import '../crypto/ephemeral_cert.dart';
import '../models/session_models.dart';
import '../platform/network_platform.dart';
import '../protocol/frame_codec.dart';
import '../protocol/peer_channel.dart';
import '../protocol/udp_discovery.dart';
import 'pairing_service.dart';
import 'transfer_engine.dart';
import 'transfer_queue.dart';

class HostSessionView {
  const HostSessionView({
    required this.session,
    required this.qrPayload,
    required this.sessionCode,
    required this.shortVerificationFingerprint,
    required this.ssid,
    required this.passphrase,
    required this.tlsPort,
    required this.udpPort,
  });

  final SharingSession session;
  final PairingPayload qrPayload;
  final String sessionCode;
  final String shortVerificationFingerprint;
  final String ssid;
  final String passphrase;
  final int tlsPort;
  final int udpPort;
}

/// Pending TLS-connected Receiver waiting for user confirmation of SEC-07
/// Short Verification Fingerprint before sending PAIR_REQ.
class PendingCodeVerification {
  PendingCodeVerification._({
    required this.discoveredHost,
    required this.channel,
    required this.serverCertSha256Hex,
  });

  final DiscoveredHost discoveredHost;
  final PeerChannel channel;
  final String serverCertSha256Hex;

  String get shortVerificationFingerprint =>
      EphemeralSessionSecrets.formatShortFingerprint(serverCertSha256Hex);
}

class IncomingOffer {
  const IncomingOffer({
    required this.jobId,
    required this.senderName,
    required this.files,
  });

  final String jobId;
  final String senderName;
  final List<FileEntry> files;
}

/// Top-level coordinator for both Sender and Receiver roles (SRS §4.3.1 / §4.7).
class SessionController {
  SessionController({
    required NetworkPlatform networkPlatform,
    required LocalFileSource fileSource,
    required SafeFileStore fileStore,
    PairingService? pairingService,
    TransferEngine? transferEngine,
    this.idleSessionTimeout = const Duration(minutes: 10),
  })  : _networkPlatform = networkPlatform,
        _fileSource = fileSource,
        _fileStore = fileStore,
        _pairingService = pairingService ?? PairingService(),
        _transferEngine = transferEngine ?? TransferEngine();

  final NetworkPlatform _networkPlatform;
  final LocalFileSource _fileSource;
  final SafeFileStore _fileStore;
  final PairingService _pairingService;
  final TransferEngine _transferEngine;
  final Duration idleSessionTimeout;

  final TransferQueue _queue = TransferQueue();
  final _progressController = StreamController<TransferProgress>.broadcast();
  final _stateController = StreamController<SessionState>.broadcast();
  final _logController = StreamController<String>.broadcast();
  final _queuePositionController = StreamController<int>.broadcast();
  final _offerController = StreamController<IncomingOffer>.broadcast();

  SharingSession? _session;
  SessionRole? _activeRole;
  SecureServerSocket? _tlsServer;
  UdpDiscoveryResponder? _udpResponder;
  final Map<String, PeerChannel> _pairedChannels = {};
  StreamSubscription<NativeNetworkEvent>? _netEventSub;

  Timer? _admissionTimer;
  Timer? _idleTimer;
  bool _processingQueue = false;
  bool _activeJobCancelled = false;

  // Receiver state
  PeerChannel? _receiverChannel;
  bool _receiverCancelled = false;

  SharingSession? get currentSession => _session;
  SessionRole? get activeRole => _activeRole;
  TransferQueue get queue => _queue;
  Stream<TransferProgress> get progressStream => _progressController.stream;
  Stream<SessionState> get stateStream => _stateController.stream;
  Stream<String> get logs => _logController.stream;
  Stream<int> get queuePositionStream => _queuePositionController.stream;
  Stream<IncomingOffer> get offerStream => _offerController.stream;

  void _log(String msg) {
    if (!_logController.isClosed) {
      _logController.add('[${DateTime.now().toIso8601String()}] $msg');
    }
  }

  /// Starts hosting an offline sharing session (Sender role).
  Future<HostSessionView> startHosting({
    required String hostName,
    required DevicePlatform platform,
    required List<FileEntry> files,
    int tlsPort = 53319,
    int udpPort = 53318,
    String? preferredSsid,
    String? preferredPassphrase,
  }) async {
    if (_activeRole != null) {
      throw StateError('A session role ($_activeRole) is already active.');
    }
    if (files.isEmpty) {
      throw ArgumentError('At least one local file must be selected.');
    }

    _activeRole = SessionRole.sender;
    _setState(SessionState.preparing);

    final sessionId = EphemeralCrypto.generateTokenHex(12);
    final now = DateTime.now().toUtc();

    final certMaterial = EphemeralCrypto.generateSelfSignedP256(
      commonName: 'OffShare-$sessionId',
    );
    final code = EphemeralCrypto.generateSixDigitCode();
    final qrToken = EphemeralCrypto.generateTokenHex(16);

    try {
      // 1. Bind TLS 1.3 SecureServerSocket BEFORE announcing readiness (§4.14)
      final securityCtx = SecurityContext()
        ..useCertificateChainBytes(utf8.encode(certMaterial.certPem))
        ..usePrivateKeyBytes(utf8.encode(certMaterial.privateKeyPem));

      _tlsServer = await SecureServerSocket.bind(
        InternetAddress.anyIPv4,
        tlsPort,
        securityCtx,
        requestClientCertificate: false,
      );
      final actualTlsPort = _tlsServer!.port;

      // 2. Start platform hotspot (LocalOnlyHotspot / WiFiDirectLegacySettings)
      final hostInfo = await _networkPlatform.startHost(
        preferredSsid: preferredSsid ?? 'OffShare-${code.substring(0, 4)}',
        preferredPassphrase:
            preferredPassphrase ?? EphemeralCrypto.generateHotspotPassphrase(),
      );
      // 3. Bind UDP discovery responder (53318)
      _udpResponder = UdpDiscoveryResponder(
        sessionId: sessionId,
        hostName: hostName,
        platform: platform,
        tlsPort: actualTlsPort,
        udpPort: udpPort,
      );
      await _udpResponder!.start();
      final actualUdpPort = _udpResponder!.boundPort;
      // Start the admission window only after hosting is ready.
      final admissionExpires =
          DateTime.now().toUtc().add(_pairingService.admissionTtl);

      final secrets = EphemeralSessionSecrets(
        sessionCode: code,
        qrToken: qrToken,
        hotspotSsid: hostInfo.ssid,
        hotspotPassphrase: hostInfo.passphrase,
        certPem: certMaterial.certPem,
        privateKeyDer: certMaterial.privateKeyDer,
        privateKeyPem: certMaterial.privateKeyPem,
        certSha256Hex: certMaterial.certSha256Hex,
      );

      _session = SharingSession(
        sessionId: sessionId,
        hostName: hostName,
        platform: platform,
        createdAt: now,
        admissionExpiresAt: admissionExpires,
        files: files,
        state: SessionState.hosting,
        admissionState: AdmissionState.open,
        secrets: secrets,
      );

      _listenTlsClients();
      _listenNetworkEvents();
      _startAdmissionTimer();
      _resetIdleTimer();
      _setState(SessionState.hosting);
      _log(
        'Hosting ready on SSID=${hostInfo.ssid} TLS=$actualTlsPort UDP=$actualUdpPort',
      );

      final qrPayload = PairingPayload(
        version: 1,
        sessionId: sessionId,
        ssid: hostInfo.ssid,
        passphrase: hostInfo.passphrase,
        certFingerprintHex: certMaterial.certSha256Hex,
        qrToken: qrToken,
        tlsPort: actualTlsPort,
        udpPort: actualUdpPort,
        expiresAtEpochSec: admissionExpires.millisecondsSinceEpoch ~/ 1000,
        hostName: hostName,
        platform: platform,
      );

      return HostSessionView(
        session: _session!,
        qrPayload: qrPayload,
        sessionCode: code,
        shortVerificationFingerprint: secrets.shortVerificationFingerprint,
        ssid: hostInfo.ssid,
        passphrase: hostInfo.passphrase,
        tlsPort: actualTlsPort,
        udpPort: actualUdpPort,
      );
    } catch (e) {
      _log('Host startup failed: $e');
      await endSession();
      rethrow;
    }
  }

  /// Rotates QR + 6-digit code without interrupting active/queued receivers.
  void rotateAdmission() {
    final session = _session;
    if (session == null) return;
    _pairingService.rotateAdmission(session);
    _startAdmissionTimer();
    _log('Admission code and QR rotated cleanly.');
  }

  void cancelActiveTransfer() {
    _activeJobCancelled = true;
  }

  void _listenNetworkEvents() {
    _netEventSub = _networkPlatform.events.listen((event) {
      if (event.type == NativeNetworkEventType.hostStopped ||
          event.type == NativeNetworkEventType.hardwareError) {
        _log(
            'Host network lost (${event.message ?? event.type.name}); closing.');
        unawaited(
          endSession().catchError((Object error, StackTrace stackTrace) {
            _log('Automatic session shutdown failed: $error');
          }),
        );
      }
    });
  }

  void _listenTlsClients() {
    _tlsServer?.listen((SecureSocket client) {
      unawaited(_handleIncomingPeer(client));
    });
  }

  Future<void> _handleIncomingPeer(SecureSocket socket) async {
    final channel = PeerChannel(socket);
    try {
      final first = await channel.nextFrame(
        timeout: const Duration(seconds: 20),
      );
      if (first == null || first.type != FrameMessageType.pairReq) {
        await channel.close();
        return;
      }

      final session = _session;
      if (session == null) {
        await channel.close();
        return;
      }

      final req = first.decodeJson();
      final decision = _pairingService.admitReceiver(
        session: session,
        deviceName: (req['deviceName'] as String?) ?? 'Receiver',
        platform: DevicePlatform.fromWire(req['platform'] as String?),
        qrToken: req['qrToken'] as String?,
        sessionCode: req['sessionCode'] as String?,
      );

      if (!decision.accepted) {
        await channel.sendJson(FrameMessageType.pairAck, {
          'accepted': false,
          'reason': decision.rejectionReason?.name ?? 'rejected',
          if (decision.remainingAttempts != null)
            'remainingAttempts': decision.remainingAttempts,
        });
        await channel.close();
        return;
      }

      final receiver = decision.receiver!;
      final job = decision.job!;
      _pairedChannels[receiver.receiverId] = channel;
      _idleTimer?.cancel();

      _queue.enqueue(job);
      final pos = _queue.positionOfReceiver(receiver.receiverId) ?? 1;

      await channel.sendJson(FrameMessageType.pairAck, {
        'accepted': true,
        'receiverId': receiver.receiverId,
        'token': receiver.receiverToken,
        'position': pos,
        'jobId': job.jobId,
      });

      _log('Paired receiver ${receiver.name} at FIFO position #$pos');
      unawaited(_broadcastQueuePositions());
      unawaited(_pumpQueue());
    } catch (e) {
      _log('Client pairing error: $e');
      await channel.close();
    }
  }

  Future<void> _pumpQueue() async {
    if (_processingQueue) return;
    _processingQueue = true;

    try {
      while (_session != null && _session!.state != SessionState.closing) {
        final job = _queue.startNext();
        if (job == null) break;

        _idleTimer?.cancel();
        _activeJobCancelled = false;
        final session = _session!;
        final receiver = session.receivers.firstWhere(
          (r) => r.receiverId == job.receiverId,
        );
        final channel = _pairedChannels[receiver.receiverId];

        if (channel == null || channel.isClosed) {
          receiver.status = ReceiverStatus.left;
          _queue.finishActive(ReceiverStatus.left);
          unawaited(_broadcastQueuePositions());
          continue;
        }

        receiver.status = ReceiverStatus.awaitingAcceptance;
        await _broadcastQueuePositions();

        final outcome = await _transferEngine.serveJob(
          session: session,
          job: job,
          channel: channel,
          fileSource: _fileSource,
          isCancelled: () => _activeJobCancelled,
          onSessionStateChange: _setState,
          onProgress: (p) {
            if (!_progressController.isClosed) {
              _progressController.add(p);
            }
          },
        );

        receiver.status = outcome;
        _queue.finishActive(outcome);
        await channel.close();
        _pairedChannels.remove(receiver.receiverId);
        _log('Job ${job.jobId} for ${receiver.name} finished: ${outcome.name}');

        if (_session != null && _session!.state != SessionState.closing) {
          _setState(SessionState.hosting);
        }
        await _broadcastQueuePositions();
      }
    } finally {
      _processingQueue = false;
      if (_session != null &&
          _session!.state == SessionState.hosting &&
          _queue.totalPendingAndActive == 0) {
        _resetIdleTimer();
      }
    }
  }

  Future<void> _broadcastQueuePositions() async {
    final session = _session;
    if (session == null) return;
    final activeId = _queue.active?.receiverId;
    final activeName = activeId == null
        ? null
        : session.receivers
            .where((r) => r.receiverId == activeId)
            .map((r) => r.name)
            .firstOrNull;

    for (final job in _queue.pending) {
      final pos = _queue.positionOfReceiver(job.receiverId);
      final channel = _pairedChannels[job.receiverId];
      if (pos != null && channel != null && !channel.isClosed) {
        try {
          await channel.sendJson(FrameMessageType.queueUpdate, {
            'position': pos,
            'activeDeviceName': activeName,
            'totalQueued': _queue.totalPendingAndActive,
          });
        } catch (_) {}
      }
    }
  }

  void _startAdmissionTimer() {
    _admissionTimer?.cancel();
    final session = _session;
    if (session == null) return;
    final remaining =
        session.admissionExpiresAt.difference(DateTime.now().toUtc());
    _admissionTimer = Timer(
      remaining.isNegative ? Duration.zero : remaining,
      () {
        if (_session != null) {
          _pairingService.refreshAdmissionExpiry(_session!);
          _log('Admission code/QR expired (active transfers remain intact).');
        }
      },
    );
  }

  void _resetIdleTimer() {
    _idleTimer?.cancel();
    _idleTimer = Timer(idleSessionTimeout, () {
      if (_session != null &&
          _session!.state == SessionState.hosting &&
          _queue.totalPendingAndActive == 0) {
        _log('Session idle timeout reached; closing automatically.');
        unawaited(endSession());
      }
    });
  }

  // ---------------------------------------------------------------------------
  // Receiver Role APIs
  // ---------------------------------------------------------------------------

  /// Route A (Android QR): joins hotspot via WifiNetworkSpecifier, verifies
  /// exact TLS cert SHA-256 fingerprint from QR, and pairs automatically.
  Future<IncomingOffer> joinByQr({
    required PairingPayload qrPayload,
    required String deviceName,
    required DevicePlatform platform,
    String? overrideHostIp,
  }) async {
    if (_activeRole != null) {
      throw StateError('A session role ($_activeRole) is already active.');
    }
    final nowEpoch = DateTime.now().toUtc().millisecondsSinceEpoch ~/ 1000;
    if (nowEpoch > qrPayload.expiresAtEpochSec) {
      throw StateError(
          'This QR code has expired. Ask the sender to refresh it.');
    }

    _activeRole = SessionRole.receiver;
    _receiverCancelled = false;

    try {
      String targetHostIp;
      if (overrideHostIp != null) {
        targetHostIp = overrideHostIp;
      } else {
        final iface = await _networkPlatform.joinNetwork(
          ssid: qrPayload.ssid,
          passphrase: qrPayload.passphrase,
        );
        targetHostIp = iface.gatewayIp ??
            await _discoverHostIpFromInterfaces(
              [iface],
              udpPort: qrPayload.udpPort,
            );
      }

      final socket = await SecureSocket.connect(
        targetHostIp,
        qrPayload.tlsPort,
        timeout: const Duration(seconds: 10),
        onBadCertificate: (cert) {
          final fp = crypto.sha256.convert(cert.der).toString();
          return fp.toLowerCase() == qrPayload.certFingerprintHex.toLowerCase();
        },
      );
      final peerCert = socket.peerCertificate;
      if (peerCert == null ||
          crypto.sha256.convert(peerCert.der).toString().toLowerCase() !=
              qrPayload.certFingerprintHex.toLowerCase()) {
        await socket.close();
        throw StateError('Sender TLS certificate pin mismatch.');
      }
      _receiverChannel = PeerChannel(socket);

      return await _pairAndWaitForOffer(
        channel: _receiverChannel!,
        deviceName: deviceName,
        platform: platform,
        qrToken: qrPayload.qrToken,
      );
    } catch (e) {
      await leaveReceiverSession();
      rethrow;
    }
  }

  /// Route B Step 1 (Code Join): discovers Sender via hotspot gateway + UDP 53318,
  /// opens TLS 1.3 handshake, and returns SEC-07 Short Verification Fingerprint.
  Future<PendingCodeVerification> discoverAndConnectForCode({
    int udpPort = 53318,
    List<InternetAddress> extraTargets = const [],
  }) async {
    if (_activeRole != null) {
      throw StateError('A session role ($_activeRole) is already active.');
    }
    _activeRole = SessionRole.receiver;
    _receiverCancelled = false;

    try {
      final interfaces = await _networkPlatform.getHotspotInterfaces();
      final prober = UdpDiscoveryProber(udpPort: udpPort);
      final hosts = await prober.discover(
        interfaces: interfaces,
        extraTargets: extraTargets,
      );
      if (hosts.isEmpty) {
        throw StateError(
          'Could not find the sender on this Wi-Fi network. Confirm you are connected to the sender hotspot and retry.',
        );
      }
      final host = hosts.first;
      String? capturedSha256;
      final socket = await SecureSocket.connect(
        host.hostAddress,
        host.tlsPort,
        timeout: const Duration(seconds: 10),
        onBadCertificate: (cert) {
          capturedSha256 = crypto.sha256.convert(cert.der).toString();
          // TLS session starts; identity pairing waits for SEC-07 confirmation!
          return true;
        },
      );
      capturedSha256 ??= socket.peerCertificate != null
          ? crypto.sha256.convert(socket.peerCertificate!.der).toString()
          : null;
      if (capturedSha256 == null) {
        await socket.close();
        throw StateError('Missing server certificate during TLS handshake.');
      }
      _receiverChannel = PeerChannel(socket);
      return PendingCodeVerification._(
        discoveredHost: host,
        channel: _receiverChannel!,
        serverCertSha256Hex: capturedSha256!,
      );
    } catch (_) {
      await leaveReceiverSession();
      rethrow;
    }
  }

  /// Route B Step 2: after user confirms SEC-07 fingerprint match, sends 6-digit code
  /// over the already-encrypted TLS 1.3 socket and waits for turn in FIFO queue.
  Future<IncomingOffer> confirmFingerprintAndPair({
    required PendingCodeVerification pending,
    required String sessionCode,
    required String deviceName,
    required DevicePlatform platform,
  }) async {
    try {
      return await _pairAndWaitForOffer(
        channel: pending.channel,
        deviceName: deviceName,
        platform: platform,
        sessionCode: sessionCode,
      );
    } catch (_) {
      await leaveReceiverSession();
      rethrow;
    }
  }

  Future<String> _discoverHostIpFromInterfaces(
    List<HotspotInterfaceInfo> interfaces, {
    required int udpPort,
  }) async {
    final prober = UdpDiscoveryProber(udpPort: udpPort);
    final hosts = await prober.discover(interfaces: interfaces);
    if (hosts.isEmpty) {
      throw StateError('Unable to locate sender on hotspot subnet.');
    }
    return hosts.first.hostAddress.address;
  }

  Future<IncomingOffer> _pairAndWaitForOffer({
    required PeerChannel channel,
    required String deviceName,
    required DevicePlatform platform,
    String? qrToken,
    String? sessionCode,
  }) async {
    await channel.sendJson(FrameMessageType.pairReq, {
      'deviceName': deviceName,
      'platform': platform.wireValue,
      if (qrToken != null) 'qrToken': qrToken,
      if (sessionCode != null) 'sessionCode': sessionCode,
    });

    final ack = await channel.nextFrame(timeout: const Duration(seconds: 15));
    if (ack == null || ack.type != FrameMessageType.pairAck) {
      throw StateError('Sender disconnected before pairing response.');
    }
    final ackJson = ack.decodeJson();
    if (ackJson['accepted'] != true) {
      final reason = ackJson['reason'] as String? ?? 'rejected';
      final rem = ackJson['remainingAttempts'];
      throw StateError(
        rem != null
            ? 'Pairing failed ($reason). Remaining attempts: $rem'
            : 'Pairing failed ($reason).',
      );
    }

    final initialPos = (ackJson['position'] as num?)?.toInt() ?? 1;
    if (!_queuePositionController.isClosed) {
      _queuePositionController.add(initialPos);
    }

    // Wait in FIFO queue until OFFER_MANIFEST arrives
    while (true) {
      if (_receiverCancelled) {
        throw TransferCancelledException('Left queue before turn started');
      }
      final frame = await channel.nextFrame();
      if (frame == null) {
        throw SessionClosedException('Sender closed connection while waiting.');
      }
      if (frame.type == FrameMessageType.queueUpdate) {
        final pos = (frame.decodeJson()['position'] as num?)?.toInt() ?? 1;
        if (!_queuePositionController.isClosed) {
          _queuePositionController.add(pos);
        }
      } else if (frame.type == FrameMessageType.sessionEnd) {
        throw SessionClosedException('Sender ended the session.');
      } else if (frame.type == FrameMessageType.offerManifest) {
        final offerJson = frame.decodeJson();
        final jobId = offerJson['jobId'] as String;
        final senderName = (offerJson['senderName'] as String?) ?? 'Sender';
        final rawFiles =
            (offerJson['files'] as List).cast<Map<String, dynamic>>();
        final files = rawFiles
            .map((m) => FileEntry.fromWireJson(jobId, m))
            .toList()
          ..sort((a, b) => a.order.compareTo(b.order));
        final offer = IncomingOffer(
          jobId: jobId,
          senderName: senderName,
          files: files,
        );
        if (!_offerController.isClosed) {
          _offerController.add(offer);
        }
        return offer;
      }
    }
  }

  /// Accepts an incoming offer and streams + SHA-256 verifies all offered files.
  Future<List<FileResult>> acceptOfferAndReceive(IncomingOffer offer) async {
    final channel = _receiverChannel;
    if (channel == null) throw StateError('No active receiver channel');
    try {
      await channel.sendJson(FrameMessageType.offerResponse, {
        'jobId': offer.jobId,
        'accepted': true,
      });
      return await _transferEngine.receiveFiles(
        jobId: offer.jobId,
        files: offer.files,
        channel: channel,
        fileStore: _fileStore,
        isCancelled: () => _receiverCancelled,
        onProgress: (p) {
          if (!_progressController.isClosed) _progressController.add(p);
        },
      );
    } finally {
      await leaveReceiverSession();
    }
  }

  Future<void> declineOffer(IncomingOffer offer) async {
    final channel = _receiverChannel;
    if (channel != null && !channel.isClosed) {
      await channel.sendJson(FrameMessageType.offerResponse, {
        'jobId': offer.jobId,
        'accepted': false,
      });
    }
    await leaveReceiverSession();
  }

  void cancelReceiverTransfer() {
    _receiverCancelled = true;
  }

  Future<void> leaveReceiverSession() async {
    _receiverCancelled = true;
    final channel = _receiverChannel;
    _receiverChannel = null;
    if (channel != null && !channel.isClosed) {
      try {
        await channel.sendJson(FrameMessageType.leaveSession, {});
      } catch (_) {}
      await channel.close();
    }
    if (_activeRole == SessionRole.receiver) {
      try {
        await _networkPlatform.leaveNetwork();
      } catch (_) {}
      _activeRole = null;
    }
  }

  Future<void> endSession() async {
    Object? hostStopError;
    StackTrace? hostStopStackTrace;
    if (_session != null) {
      _setState(SessionState.closing);
    }
    _activeJobCancelled = true;
    _admissionTimer?.cancel();
    _idleTimer?.cancel();
    await _netEventSub?.cancel();
    _netEventSub = null;

    for (final channel in _pairedChannels.values.toList()) {
      try {
        await channel.sendJson(FrameMessageType.sessionEnd, {
          'reason': 'Host ended session',
        });
      } catch (_) {}
      await channel.close();
    }
    _pairedChannels.clear();

    await _udpResponder?.stop();
    _udpResponder = null;
    await _tlsServer?.close();
    _tlsServer = null;

    if (_activeRole == SessionRole.sender) {
      try {
        await _networkPlatform.stopHost();
      } catch (error, stackTrace) {
        hostStopError = error;
        hostStopStackTrace = stackTrace;
        _log('Host network shutdown failed: $error');
      }
    }

    _queue.clear();
    _session?.secrets?.dispose();
    _session = null;
    if (hostStopError == null) {
      _activeRole = null;
    }
    _setState(SessionState.idle);

    if (hostStopError != null) {
      Error.throwWithStackTrace(hostStopError, hostStopStackTrace!);
    }
  }

  void _setState(SessionState next) {
    _session?.state = next;
    if (!_stateController.isClosed) {
      _stateController.add(next);
    }
  }

  Future<void> dispose() async {
    await endSession();
    await leaveReceiverSession();
    await _queue.dispose();
    await _progressController.close();
    await _stateController.close();
    await _logController.close();
    await _queuePositionController.close();
    await _offerController.close();
  }
}
