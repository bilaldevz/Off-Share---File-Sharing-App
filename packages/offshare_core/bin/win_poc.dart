import 'dart:io';

import 'package:offshare_core/offshare_core.dart';

/// Pure-Dart Windows CLI runner for validating §4.14 hardware compatibility
/// directly from PowerShell against an Android 10+ device (or another PC).
///
/// Usage:
///   `dart run bin/win_poc.dart probe`
///   `dart run bin/win_poc.dart send <file1> [file2...]`
///   `dart run bin/win_poc.dart receive`
Future<void> main(List<String> args) async {
  if (args.isEmpty) {
    _printUsage();
    exit(1);
  }

  final net = WindowsNetworkAdapter();
  final downloadsDir = Directory(
    '${Platform.environment['USERPROFILE'] ?? Directory.current.path}\\Downloads\\OffShare',
  );
  final controller = SessionController(
    networkPlatform: net,
    fileSource: const DiskLocalFileSource(),
    fileStore: DirectorySafeFileStore(downloadsDir),
  );

  controller.logs.listen(stdout.writeln);
  controller.progressStream.listen((p) {
    final pct = (p.fileFraction * 100).toStringAsFixed(1);
    final mbps = (p.speedBytesPerSec / (1024 * 1024)).toStringAsFixed(2);
    stdout.writeln(
      '[PROGRESS] ${p.fileName} (${p.fileIndex + 1}/${p.totalFiles}) '
      '$pct% | $mbps MB/s | ETA ${p.etaSeconds ?? '-'}s | ${p.phase.name}',
    );
  });

  try {
    final cmd = args.first.toLowerCase();
    if (cmd == 'probe') {
      final caps = await net.checkCapabilities();
      final ifaces = await net.getHotspotInterfaces();
      stdout.writeln('Capabilities: wifiPresent=${caps.wifiPresent}, '
          'wifiEnabled=${caps.wifiEnabled}, canHost=${caps.canHostHotspot}, '
          'mobileHotspotConflict=${caps.mobileHotspotConflict}, '
          'details=${caps.platformDetails}');
      for (final i in ifaces) {
        stdout.writeln('Interface: ${i.interfaceName} ip=${i.localIp} '
            'gw=${i.gatewayIp} bcast=${i.broadcastIp} wfd=${i.isWifiDirect}');
      }
    } else if (cmd == 'send') {
      final paths = args.skip(1).toList();
      if (paths.isEmpty) {
        stderr.writeln('Provide at least one local file path to send.');
        exit(1);
      }
      final files = <FileEntry>[];
      for (var i = 0; i < paths.length; i++) {
        final f = File(paths[i]);
        if (!f.existsSync()) {
          stderr.writeln('File not found: ${paths[i]}');
          exit(1);
        }
        files.add(
          FileEntry(
            fileId: 'f_$i',
            sessionId: 'pending',
            name: f.uri.pathSegments.last,
            sizeBytes: await f.length(),
            order: i,
            localSourceRef: f.path,
          ),
        );
      }

      final sw = Stopwatch()..start();
      final view = await controller.startHosting(
        hostName: Platform.localHostname,
        platform: DevicePlatform.windows,
        files: files,
      );
      sw.stop();

      stdout.writeln('');
      stdout.writeln('=== OFFSHARE WINDOWS HOST READY (${sw.elapsedMilliseconds} ms) ===');
      stdout.writeln('Wi-Fi SSID:   ${view.ssid}');
      stdout.writeln('Passphrase:   ${view.passphrase}');
      stdout.writeln('6-Digit Code: ${view.sessionCode}');
      stdout.writeln('Verify Code:  ${view.shortVerificationFingerprint} (SEC-07)');
      stdout.writeln('QR JSON:      ${view.qrPayload.encodeQrJson()}');
      stdout.writeln('Save/Enter Q + Enter to stop hosting...');

      while (true) {
        final line = stdin.readLineSync()?.trim().toLowerCase();
        if (line == 'q' || line == 'quit' || line == 'exit') break;
        if (line == 'r') {
          controller.rotateAdmission();
          stdout.writeln('Rotated code: ${controller.currentSession?.secrets?.sessionCode}');
        }
      }
    } else if (cmd == 'receive') {
      stdout.writeln('Discovering sender on local hotspot (UDP 53318)...');
      final pending = await controller.discoverAndConnectForCode();
      stdout.writeln(
        'Found Sender: ${pending.discoveredHost.hostName} '
        '(${pending.discoveredHost.hostAddress.address}:${pending.discoveredHost.tlsPort})',
      );
      stdout.writeln(
        'SEC-07 Short Verification Fingerprint: ${pending.shortVerificationFingerprint}',
      );
      stdout.write('Does this match the sender screen? (y/N): ');
      final ok = stdin.readLineSync()?.trim().toLowerCase();
      if (ok != 'y' && ok != 'yes') {
        stdout.writeln('Aborted due to fingerprint check.');
        return;
      }
      stdout.write('Enter 6-digit session code: ');
      final code = stdin.readLineSync()?.trim() ?? '';

      final offer = await controller.confirmFingerprintAndPair(
        pending: pending,
        sessionCode: code,
        deviceName: Platform.localHostname,
        platform: DevicePlatform.windows,
      );

      stdout.writeln('Incoming Offer from ${offer.senderName}:');
      for (final f in offer.files) {
        stdout.writeln('  - ${f.name} (${f.sizeBytes} bytes)');
      }
      stdout.write('Accept offer and save to ${downloadsDir.path}? (y/N): ');
      final accept = stdin.readLineSync()?.trim().toLowerCase();
      if (accept != 'y' && accept != 'yes') {
        await controller.declineOffer(offer);
        stdout.writeln('Offer declined.');
        return;
      }
      final results = await controller.acceptOfferAndReceive(offer);
      stdout.writeln('=== TRANSFER SUMMARY ===');
      for (final r in results) {
        stdout.writeln(
          '${r.fileId}: ${r.status.name} | saved=${r.savedPath} | err=${r.errorMessage}',
        );
      }
    } else {
      _printUsage();
      exit(1);
    }
  } finally {
    await controller.dispose();
    await net.dispose();
  }
}

void _printUsage() {
  stdout.writeln('OffShare Windows POC CLI');
  stdout.writeln('  dart run bin/win_poc.dart probe');
  stdout.writeln('  dart run bin/win_poc.dart send <file1> [file2...]');
  stdout.writeln('  dart run bin/win_poc.dart receive');
}
