import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:offshare_core/offshare_core.dart';
import 'package:test/test.dart';

class _MockNetworkPlatform implements NetworkPlatform {
  final _events = StreamController<NativeNetworkEvent>.broadcast();
  bool hostRunning = false;
  bool joined = false;
  Object? stopHostFailure;

  @override
  Future<NetworkCapabilities> checkCapabilities() async =>
      const NetworkCapabilities(
        wifiPresent: true,
        wifiEnabled: true,
        canHostHotspot: true,
      );

  @override
  Stream<NativeNetworkEvent> get events => _events.stream;

  @override
  Future<List<HotspotInterfaceInfo>> getHotspotInterfaces() async => const [
        HotspotInterfaceInfo(
          interfaceName: 'Loopback',
          localIp: '127.0.0.1',
          subnetMask: '255.0.0.0',
          gatewayIp: '127.0.0.1',
          broadcastIp: '127.0.0.1',
        ),
      ];

  @override
  Future<HotspotInterfaceInfo> joinNetwork({
    required String ssid,
    required String passphrase,
  }) async {
    joined = true;
    return const HotspotInterfaceInfo(
      interfaceName: 'Loopback',
      localIp: '127.0.0.1',
      subnetMask: '255.0.0.0',
      gatewayIp: '127.0.0.1',
      broadcastIp: '127.0.0.1',
    );
  }

  @override
  Future<void> leaveNetwork() async {
    joined = false;
  }

  @override
  Future<HotspotHostResult> startHost({
    String? preferredSsid,
    String? preferredPassphrase,
  }) async {
    hostRunning = true;
    return HotspotHostResult(
      ssid: preferredSsid ?? 'OffShare-Test',
      passphrase: preferredPassphrase ?? 'Pass12345678!',
      localIp: '127.0.0.1',
      interfaceName: 'Loopback',
    );
  }

  @override
  Future<void> stopHost() async {
    if (stopHostFailure != null) throw stopHostFailure!;
    hostRunning = false;
  }

  Future<void> dispose() async => _events.close();
}

/// Fault-injecting file source to test SHA-256 tamper detection.
class _CorruptingFileSource implements LocalFileSource {
  @override
  Stream<List<int>> openChunkStream(
    String localSourceRef, {
    int chunkSize = 128 * 1024,
  }) async* {
    // Emit slightly different bytes than actual file on disk (simulated bit-flip).
    final realBytes = await File(localSourceRef).readAsBytes();
    final corrupted = Uint8List.fromList(realBytes);
    corrupted[0] = corrupted[0] ^ 0xFF;
    yield corrupted;
  }
}

void main() {
  late Directory tempDir;
  late Directory sourceDir;
  late Directory destDir;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('offshare_test_');
    sourceDir = Directory('${tempDir.path}/src')..createSync();
    destDir = Directory('${tempDir.path}/dst')..createSync();
  });

  tearDown(() async {
    if (await tempDir.exists()) {
      await tempDir.delete(recursive: true);
    }
  });

  test(
      'Ephemeral P-256 cert + QR join + chunked TLS transfer + collision-safe save',
      () async {
    final file1 = File('${sourceDir.path}/notes.txt')
      ..writeAsStringSync('OffShare offline test payload!');
    final bigPayload = Uint8List.fromList(
      List<int>.generate(350 * 1024, (i) => (i * 31) & 0xFF),
    );
    final file2 = File('${sourceDir.path}/bundle.bin')
      ..writeAsBytesSync(bigPayload);

    // Pre-existing file in destination to verify collision-safe naming (no overwrite!)
    final preExisting = File('${destDir.path}/notes.txt')
      ..writeAsStringSync('DO NOT OVERWRITE');

    final senderNet = _MockNetworkPlatform();
    final receiverNet = _MockNetworkPlatform();

    final sender = SessionController(
      networkPlatform: senderNet,
      fileSource: const DiskLocalFileSource(),
      fileStore: DirectorySafeFileStore(destDir),
    );
    final receiver = SessionController(
      networkPlatform: receiverNet,
      fileSource: const DiskLocalFileSource(),
      fileStore: DirectorySafeFileStore(destDir),
    );

    final hostView = await sender.startHosting(
      hostName: 'Sender-Win',
      platform: DevicePlatform.windows,
      tlsPort: 0,
      udpPort: 0,
      files: [
        FileEntry(
          fileId: 'f1',
          sessionId: 'pending',
          name: 'notes.txt',
          sizeBytes: await file1.length(),
          order: 0,
          localSourceRef: file1.path,
        ),
        FileEntry(
          fileId: 'f2',
          sessionId: 'pending',
          name: 'bundle.bin',
          sizeBytes: await file2.length(),
          order: 1,
          localSourceRef: file2.path,
        ),
      ],
    );

    final parsedQr =
        PairingPayload.tryParseQr(hostView.qrPayload.encodeQrJson());
    expect(parsedQr, isNotNull);
    expect(hostView.shortVerificationFingerprint,
        matches(RegExp(r'^[0-9A-F]{2}(-[0-9A-F]{2}){3}$')));

    final offer = await receiver.joinByQr(
      qrPayload: parsedQr!,
      deviceName: 'Pixel-Test',
      platform: DevicePlatform.android,
      overrideHostIp: '127.0.0.1',
    );
    expect(offer.files.length, 2);

    final results = await receiver.acceptOfferAndReceive(offer);
    expect(
        results.every((r) => r.status == FileTransferStatus.verified), isTrue);

    // Existing file stayed untouched; new file saved as notes (1).txt
    expect(preExisting.readAsStringSync(), 'DO NOT OVERWRITE');
    expect(File('${destDir.path}/notes (1).txt').readAsStringSync(),
        'OffShare offline test payload!');
    expect(File('${destDir.path}/bundle.bin').readAsBytesSync(), bigPayload);

    // Ephemeral secrets cleared cleanly on endSession
    await sender.endSession();
    expect(hostView.session.secrets?.sessionCode, isEmpty);
    await sender.dispose();
    await receiver.dispose();
    await senderNet.dispose();
    await receiverNet.dispose();
  });

  test('UDP 53318 discovery + SEC-07 fingerprint + 6-digit code join',
      () async {
    final f = File('${sourceDir.path}/hello.dat')
      ..writeAsBytesSync([1, 2, 3, 4, 5]);
    final senderNet = _MockNetworkPlatform();
    final receiverNet = _MockNetworkPlatform();

    final sender = SessionController(
      networkPlatform: senderNet,
      fileSource: const DiskLocalFileSource(),
      fileStore: DirectorySafeFileStore(destDir),
    );
    final receiver = SessionController(
      networkPlatform: receiverNet,
      fileSource: const DiskLocalFileSource(),
      fileStore: DirectorySafeFileStore(destDir),
    );

    final hostView = await sender.startHosting(
      hostName: 'Windows-Host',
      platform: DevicePlatform.windows,
      tlsPort: 0,
      udpPort: 0,
      files: [
        FileEntry(
          fileId: 'f1',
          sessionId: 'pending',
          name: 'hello.dat',
          sizeBytes: 5,
          order: 0,
          localSourceRef: f.path,
        ),
      ],
    );

    final pending = await receiver.discoverAndConnectForCode(
      udpPort: hostView.udpPort,
      extraTargets: [InternetAddress('127.0.0.1')],
    );

    // SEC-07 fingerprint must match the Sender's screen fingerprint
    expect(
      pending.shortVerificationFingerprint,
      equals(hostView.shortVerificationFingerprint),
    );

    final offer = await receiver.confirmFingerprintAndPair(
      pending: pending,
      sessionCode: hostView.sessionCode,
      deviceName: 'Win-Receiver',
      platform: DevicePlatform.windows,
    );
    final results = await receiver.acceptOfferAndReceive(offer);
    expect(results.single.status, FileTransferStatus.verified);

    await sender.dispose();
    await receiver.dispose();
    await senderNet.dispose();
    await receiverNet.dispose();
  });

  test('host shutdown errors are surfaced after local session cleanup',
      () async {
    final source = File('${sourceDir.path}/shutdown.txt')
      ..writeAsStringSync('shutdown test');
    final network = _MockNetworkPlatform();
    final controller = SessionController(
      networkPlatform: network,
      fileSource: const DiskLocalFileSource(),
      fileStore: DirectorySafeFileStore(destDir),
    );
    final host = await controller.startHosting(
      hostName: 'Sender',
      platform: DevicePlatform.windows,
      tlsPort: 0,
      udpPort: 0,
      files: [
        FileEntry(
          fileId: 'f1',
          sessionId: 'pending',
          name: 'shutdown.txt',
          sizeBytes: await source.length(),
          order: 0,
          localSourceRef: source.path,
        ),
      ],
    );
    network.stopHostFailure = StateError('native stop failed');

    await expectLater(controller.endSession(), throwsA(isA<StateError>()));

    expect(controller.currentSession, isNull);
    expect(controller.activeRole, SessionRole.sender);
    expect(host.session.secrets?.sessionCode, isEmpty);
    expect(network.hostRunning, isTrue);

    network.stopHostFailure = null;
    await controller.endSession();
    expect(controller.activeRole, isNull);
    expect(network.hostRunning, isFalse);

    await controller.dispose();
    await network.dispose();
  });

  test('Tampered stream bytes rejected via SHA-256 and .part file deleted',
      () async {
    final f = File('${sourceDir.path}/integrity.txt')
      ..writeAsStringSync('Authentic content');
    final senderNet = _MockNetworkPlatform();
    final receiverNet = _MockNetworkPlatform();

    final sender = SessionController(
      networkPlatform: senderNet,
      fileSource: _CorruptingFileSource(),
      fileStore: DirectorySafeFileStore(destDir),
    );
    final receiver = SessionController(
      networkPlatform: receiverNet,
      fileSource: const DiskLocalFileSource(),
      fileStore: DirectorySafeFileStore(destDir),
    );

    final hostView = await sender.startHosting(
      hostName: 'Sender',
      platform: DevicePlatform.android,
      tlsPort: 0,
      udpPort: 0,
      files: [
        FileEntry(
          fileId: 'f1',
          sessionId: 'pending',
          name: 'integrity.txt',
          sizeBytes: await f.length(),
          order: 0,
          sha256:
              '0000000000000000000000000000000000000000000000000000000000000000',
          localSourceRef: f.path,
        ),
      ],
    );

    final offer = await receiver.joinByQr(
      qrPayload: hostView.qrPayload,
      deviceName: 'Rx',
      platform: DevicePlatform.android,
      overrideHostIp: '127.0.0.1',
    );
    final results = await receiver.acceptOfferAndReceive(offer);

    expect(results.single.status, FileTransferStatus.failed);
    expect(
        destDir.listSync(), isEmpty); // .part deleted, no corrupt output file!

    await sender.dispose();
    await receiver.dispose();
    await senderNet.dispose();
    await receiverNet.dispose();
  });

  test(
      'PairingService enforces 5 wrong code lockout, expiry, rotation, and max 5 receivers',
      () {
    final pairing = PairingService(
      admissionTtl: const Duration(minutes: 5),
      maxFailedCodeAttempts: 5,
    );
    final start = DateTime.utc(2026, 12, 4, 12, 0);
    final cert = EphemeralCrypto.generateSelfSignedP256();
    final session = SharingSession(
      sessionId: 's1',
      hostName: 'Host',
      platform: DevicePlatform.windows,
      createdAt: start,
      admissionExpiresAt: start.add(const Duration(minutes: 5)),
      state: SessionState.hosting,
      files: [
        FileEntry(
          fileId: 'f1',
          sessionId: 's1',
          name: 'a.txt',
          sizeBytes: 10,
          order: 0,
        ),
      ],
      secrets: EphemeralSessionSecrets(
        sessionCode: '123456',
        qrToken: 'qr_ok',
        hotspotSsid: 'OffShare',
        hotspotPassphrase: 'pass',
        certPem: cert.certPem,
        privateKeyDer: cert.privateKeyDer,
        privateKeyPem: cert.privateKeyPem,
        certSha256Hex: cert.certSha256Hex,
      ),
    );

    // 4 wrong attempts -> still open with remaining attempts; 5th -> locked!
    for (var i = 1; i <= 4; i++) {
      final d = pairing.admitReceiver(
        session: session,
        deviceName: 'R',
        platform: DevicePlatform.android,
        sessionCode: '999999',
        now: start,
      );
      expect(d.accepted, isFalse);
      expect(d.rejectionReason, PairingRejectionReason.invalidCredential);
      expect(d.remainingAttempts, 5 - i);
    }
    final locked = pairing.admitReceiver(
      session: session,
      deviceName: 'R',
      platform: DevicePlatform.android,
      sessionCode: '999999',
      now: start,
    );
    expect(locked.rejectionReason, PairingRejectionReason.admissionLocked);

    // Rotate reopens admission cleanly
    pairing.rotateAdmission(session, now: start);
    expect(session.admissionState, AdmissionState.open);

    // Expiry blocks late joiner
    final expired = pairing.admitReceiver(
      session: session,
      deviceName: 'Late',
      platform: DevicePlatform.windows,
      sessionCode: session.secrets!.sessionCode,
      now: start.add(const Duration(minutes: 6)),
    );
    expect(expired.rejectionReason, PairingRejectionReason.admissionExpired);

    // Rotate again and admit 5 receivers, verify 6th rejected as sessionFull
    pairing.rotateAdmission(session, now: start);
    for (var i = 1; i <= 5; i++) {
      final ok = pairing.admitReceiver(
        session: session,
        deviceName: 'Rx$i',
        platform: DevicePlatform.android,
        sessionCode: session.secrets!.sessionCode,
        now: start,
      );
      expect(ok.accepted, isTrue);
      expect(ok.receiver!.position, i);
    }
    final sixth = pairing.admitReceiver(
      session: session,
      deviceName: 'Rx6',
      platform: DevicePlatform.android,
      sessionCode: session.secrets!.sessionCode,
      now: start,
    );
    expect(sixth.accepted, isFalse);
    expect(sixth.rejectionReason, PairingRejectionReason.sessionFull);
  });

  test('Sequential FIFO delivery across multiple receivers', () async {
    final f = File('${sourceDir.path}/shared.txt')
      ..writeAsStringSync('FIFO test');
    final senderNet = _MockNetworkPlatform();
    final rxNet1 = _MockNetworkPlatform();
    final rxNet2 = _MockNetworkPlatform();
    final dest1 = Directory('${tempDir.path}/dst1')..createSync();
    final dest2 = Directory('${tempDir.path}/dst2')..createSync();

    final sender = SessionController(
      networkPlatform: senderNet,
      fileSource: const DiskLocalFileSource(),
      fileStore: DirectorySafeFileStore(destDir),
    );
    final rx1 = SessionController(
      networkPlatform: rxNet1,
      fileSource: const DiskLocalFileSource(),
      fileStore: DirectorySafeFileStore(dest1),
    );
    final rx2 = SessionController(
      networkPlatform: rxNet2,
      fileSource: const DiskLocalFileSource(),
      fileStore: DirectorySafeFileStore(dest2),
    );

    final host = await sender.startHosting(
      hostName: 'Host',
      platform: DevicePlatform.windows,
      tlsPort: 0,
      udpPort: 0,
      files: [
        FileEntry(
          fileId: 'f1',
          sessionId: 'pending',
          name: 'shared.txt',
          sizeBytes: await f.length(),
          order: 0,
          localSourceRef: f.path,
        ),
      ],
    );

    // Pair rx1 first, then rx2 while rx1 holds offer
    final offer1 = await rx1.joinByQr(
      qrPayload: host.qrPayload,
      deviceName: 'Rx1',
      platform: DevicePlatform.android,
      overrideHostIp: '127.0.0.1',
    );
    final offer2Future = rx2.joinByQr(
      qrPayload: host.qrPayload,
      deviceName: 'Rx2',
      platform: DevicePlatform.android,
      overrideHostIp: '127.0.0.1',
    );

    // Complete rx1 -> rx2 automatically advances and receives offer2
    final res1 = await rx1.acceptOfferAndReceive(offer1);
    expect(res1.single.status, FileTransferStatus.verified);

    final offer2 = await offer2Future;
    final res2 = await rx2.acceptOfferAndReceive(offer2);
    expect(res2.single.status, FileTransferStatus.verified);

    await sender.dispose();
    await rx1.dispose();
    await rx2.dispose();
    await senderNet.dispose();
    await rxNet1.dispose();
    await rxNet2.dispose();
  });
}
