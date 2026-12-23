import 'dart:async';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:mobile_scanner/mobile_scanner.dart';
import 'package:offshare_core/offshare_core.dart';
import 'package:path_provider/path_provider.dart';
import 'package:qr_flutter/qr_flutter.dart';

import 'adapters/android_network_adapter.dart';
import 'storage/android_mediastore_file_store.dart';
import 'storage/platform_file_source.dart';
import 'theme/offshare_tokens.dart';

/// Diagnostic POC screen to validate SRS §4.14 hardware feasibility across
/// Android 10+ and Windows before building the full 8-screen UI.
class PocHomePage extends StatefulWidget {
  const PocHomePage({
    super.key,
    this.networkPlatform,
    this.fileSource,
    this.fileStore,
  });

  final NetworkPlatform? networkPlatform;
  final LocalFileSource? fileSource;
  final SafeFileStore? fileStore;

  @override
  State<PocHomePage> createState() => _PocHomePageState();
}

class _PocHomePageState extends State<PocHomePage> {
  late final NetworkPlatform _networkPlatform;
  late final PlatformAwareFileSource _fileSource;
  late final SessionController _controller;

  final List<FileEntry> _selectedFiles = [];
  final List<String> _logs = [];
  final TextEditingController _codeInput = TextEditingController();
  final TextEditingController _deviceNameInput = TextEditingController(
    text: Platform.isAndroid ? 'Android-Device' : Platform.localHostname,
  );

  NetworkCapabilities? _capabilities;
  HostSessionView? _hostView;
  SessionState _sessionState = SessionState.idle;
  TransferProgress? _progress;
  List<FileResult>? _lastResults;
  int? _startupElapsedMs;
  int? _queuePosition;
  String? _statusMessage;
  bool _busy = false;

  final List<StreamSubscription<dynamic>> _subs = [];

  @override
  void initState() {
    super.initState();
    _networkPlatform = widget.networkPlatform ??
        (Platform.isAndroid
            ? AndroidNetworkAdapter()
            : WindowsNetworkAdapter());
    _fileSource = PlatformAwareFileSource();

    _controller = SessionController(
      networkPlatform: _networkPlatform,
      fileSource: widget.fileSource ?? _fileSource,
      fileStore: widget.fileStore ??
          (Platform.isAndroid
              ? AndroidMediaStoreFileStore()
              : DirectorySafeFileStore(_defaultDesktopDownloadsDir())),
    );

    _subs.add(
      _controller.logs.listen((msg) => _appendLog(msg)),
    );
    _subs.add(
      _controller.stateStream.listen((s) {
        if (!mounted) return;
        setState(() => _sessionState = s);
      }),
    );
    _subs.add(
      _controller.progressStream.listen((p) {
        if (!mounted) return;
        setState(() => _progress = p);
      }),
    );
    _subs.add(
      _controller.queuePositionStream.listen((pos) {
        if (!mounted) return;
        setState(() => _queuePosition = pos);
      }),
    );

    unawaited(_refreshCapabilities());
  }

  static Directory _defaultDesktopDownloadsDir() {
    final home = Platform.environment['USERPROFILE'] ??
        Platform.environment['HOME'] ??
        Directory.current.path;
    return Directory('$home${Platform.pathSeparator}Downloads${Platform.pathSeparator}OffShare');
  }

  void _appendLog(String line) {
    if (!mounted) return;
    setState(() {
      _logs.insert(0, line);
      if (_logs.length > 60) _logs.removeLast();
    });
  }

  Future<void> _refreshCapabilities() async {
    try {
      final caps = await _networkPlatform.checkCapabilities();
      if (!mounted) return;
      setState(() => _capabilities = caps);
      _appendLog('Capabilities: ${caps.platformDetails} | '
          'wifi=${caps.wifiEnabled} | hostReady=${caps.canHostHotspot} | '
          'conflict=${caps.mobileHotspotConflict}');
    } catch (e) {
      _appendLog('Capability check error: $e');
    }
  }

  Future<void> _requestAndroidPermissions() async {
    if (_networkPlatform is AndroidNetworkAdapter) {
      final caps = await _networkPlatform.requestPermissions();
      if (!mounted) return;
      setState(() => _capabilities = caps);
      _appendLog('Permissions updated: wifiPerm=${caps.locationOrNearbyPermissionGranted}, '
          'camera=${caps.cameraPermissionGranted}');
    }
  }

  Future<void> _pickFiles() async {
    try {
      final picked = await FilePicker.pickFiles(dialogTitle: 'Select Local Files');
      if (picked.isEmpty) return;

      final entries = <FileEntry>[];
      _fileSource.clearPicked();
      for (var i = 0; i < picked.length; i++) {
        final pf = picked[i];
        final size = pf.lengthSync() ?? await pf.length() ?? 0;
        final fid = 'f_${DateTime.now().microsecondsSinceEpoch}_$i';
        final ref = pf.path ?? _fileSource.registerPicked(fid, pf);
        entries.add(
          FileEntry(
            fileId: fid,
            sessionId: 'pending',
            name: pf.name,
            sizeBytes: size,
            order: i,
            localSourceRef: ref,
          ),
        );
      }
      if (!mounted) return;
      setState(() {
        _selectedFiles
          ..clear()
          ..addAll(entries);
      });
      _appendLog('Selected ${entries.length} local file(s).');
    } catch (e) {
      _appendLog('File picker error: $e');
    }
  }

  Future<void> _addDummyTestFile() async {
    final tmp = await getTemporaryDirectory();
    final testFile = File('${tmp.path}${Platform.pathSeparator}offshare_probe_256kb.bin');
    final bytes = Uint8List.fromList(List<int>.generate(256 * 1024, (i) => i & 0xFF));
    await testFile.writeAsBytes(bytes, flush: true);
    if (!mounted) return;
    setState(() {
      _selectedFiles.add(
        FileEntry(
          fileId: 'probe_${DateTime.now().microsecondsSinceEpoch}',
          sessionId: 'pending',
          name: 'offshare_probe_256kb.bin',
          sizeBytes: bytes.length,
          order: _selectedFiles.length,
          localSourceRef: testFile.path,
        ),
      );
    });
    _appendLog('Generated 256 KB local probe file for quick transfer testing.');
  }

  Future<void> _startHosting() async {
    if (_selectedFiles.isEmpty) {
      setState(() => _statusMessage = 'Pick at least one local file first.');
      return;
    }
    setState(() {
      _busy = true;
      _statusMessage = 'Starting hotspot & TLS 1.3 service...';
      _lastResults = null;
      _progress = null;
    });

    final sw = Stopwatch()..start();
    try {
      final view = await _controller.startHosting(
        hostName: _deviceNameInput.text.trim().isEmpty
            ? 'OffShare Device'
            : _deviceNameInput.text.trim(),
        platform: Platform.isAndroid
            ? DevicePlatform.android
            : DevicePlatform.windows,
        files: List<FileEntry>.from(_selectedFiles),
      );
      sw.stop();
      if (!mounted) return;
      setState(() {
        _hostView = view;
        _startupElapsedMs = sw.elapsedMilliseconds;
        _statusMessage = 'Hosting ready in ${sw.elapsedMilliseconds} ms';
      });
    } catch (e) {
      sw.stop();
      if (!mounted) return;
      setState(() => _statusMessage = 'Failed to host: $e');
      _appendLog('Host start error: $e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _stopHosting() async {
    await _controller.endSession();
    if (!mounted) return;
    setState(() {
      _hostView = null;
      _progress = null;
      _statusMessage = 'Session closed and RAM secrets cleared.';
    });
  }

  Future<void> _scanQrAndJoin() async {
    final rawQr = await showDialog<String>(
      context: context,
      builder: (ctx) => _QrScanDialog(),
    );
    if (rawQr == null) return;

    final qr = PairingPayload.tryParseQr(rawQr);
    if (qr == null) {
      setState(() => _statusMessage = 'Invalid OffShare QR code.');
      return;
    }

    setState(() {
      _busy = true;
      _statusMessage = 'Joining "${qr.ssid}" — tap Connect on system popup...';
      _lastResults = null;
      _progress = null;
    });

    try {
      final offer = await _controller.joinByQr(
        qrPayload: qr,
        deviceName: _deviceNameInput.text.trim(),
        platform: Platform.isAndroid
            ? DevicePlatform.android
            : DevicePlatform.windows,
      );
      await _promptAndReceiveOffer(offer);
    } catch (e) {
      if (!mounted) return;
      setState(() => _statusMessage = 'QR join failed: $e');
      _appendLog('QR join error: $e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _discoverAndCodeJoin() async {
    final code = _codeInput.text.trim();
    if (code.length != 6) {
      setState(() => _statusMessage = 'Enter the 6-digit session code first.');
      return;
    }

    setState(() {
      _busy = true;
      _statusMessage = 'Discovering sender on hotspot (UDP 53318)...';
      _lastResults = null;
      _progress = null;
    });

    try {
      final pending = await _controller.discoverAndConnectForCode();
      if (!mounted) return;

      final confirmed = await showDialog<bool>(
        context: context,
        barrierDismissible: false,
        builder: (ctx) => AlertDialog(
          title: const Text('Confirm Sender Identity (SEC-07)'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text('Sender: ${pending.discoveredHost.hostName}'),
              Text('Address: ${pending.discoveredHost.hostAddress.address}'),
              const SizedBox(height: 12),
              const Text('Confirm this code matches the Sender screen:'),
              const SizedBox(height: 8),
              SelectableText(
                pending.shortVerificationFingerprint,
                style: const TextStyle(
                  fontFamily: 'monospace',
                  fontSize: 22,
                  fontWeight: FontWeight.bold,
                ),
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('Does Not Match'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('Matches, Pair'),
            ),
          ],
        ),
      );

      if (confirmed != true) {
        await _controller.leaveReceiverSession();
        if (!mounted) return;
        setState(() => _statusMessage = 'Aborted: verification code rejected.');
        return;
      }

      setState(() => _statusMessage = 'Pairing & waiting in FIFO queue...');
      final offer = await _controller.confirmFingerprintAndPair(
        pending: pending,
        sessionCode: code,
        deviceName: _deviceNameInput.text.trim(),
        platform: Platform.isAndroid
            ? DevicePlatform.android
            : DevicePlatform.windows,
      );
      await _promptAndReceiveOffer(offer);
    } catch (e) {
      if (!mounted) return;
      setState(() => _statusMessage = 'Code join failed: $e');
      _appendLog('Code join error: $e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _promptAndReceiveOffer(IncomingOffer offer) async {
    if (!mounted) return;
    final totalBytes =
        offer.files.fold<int>(0, (sum, f) => sum + f.sizeBytes);
    final accepted = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => AlertDialog(
        title: Text('Offer from ${offer.senderName}'),
        content: SizedBox(
          width: 360,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text('${offer.files.length} file(s) • ${_formatBytes(totalBytes)}'),
              const SizedBox(height: 8),
              ConstrainedBox(
                constraints: const BoxConstraints(maxHeight: 180),
                child: ListView.builder(
                  shrinkWrap: true,
                  itemCount: offer.files.length,
                  itemBuilder: (_, idx) {
                    final f = offer.files[idx];
                    return Text('• ${f.name} (${_formatBytes(f.sizeBytes)})');
                  },
                ),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Decline'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Accept & Verify'),
          ),
        ],
      ),
    );

    if (accepted != true) {
      await _controller.declineOffer(offer);
      if (!mounted) return;
      setState(() => _statusMessage = 'Declined offer cleanly.');
      return;
    }

    setState(() => _statusMessage = 'Streaming & SHA-256 verifying...');
    final results = await _controller.acceptOfferAndReceive(offer);
    if (!mounted) return;
    final okCount =
        results.where((r) => r.status == FileTransferStatus.verified).length;
    setState(() {
      _lastResults = results;
      _statusMessage = 'Completed: $okCount/${results.length} verified.';
    });
  }

  @override
  void dispose() {
    for (final s in _subs) {
      unawaited(s.cancel());
    }
    unawaited(_controller.dispose());
    if (_networkPlatform is WindowsNetworkAdapter) {
      unawaited(_networkPlatform.dispose());
    }
    _codeInput.dispose();
    _deviceNameInput.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final tokens = Theme.of(context).extension<OffShareTokens>()!;
    final caps = _capabilities;

    return DefaultTabController(
      length: 2,
      child: Scaffold(
        appBar: AppBar(
          title: const Text('OffShare §4.14 Hardware POC'),
          actions: [
            IconButton(
              tooltip: 'Re-check capabilities',
              onPressed: _refreshCapabilities,
              icon: const Icon(Icons.refresh),
            ),
          ],
          bottom: const TabBar(
            tabs: [
              Tab(icon: Icon(Icons.upload_rounded), text: 'Send (Host)'),
              Tab(icon: Icon(Icons.download_rounded), text: 'Receive (Join)'),
            ],
          ),
        ),
        body: Column(
          children: [
            // Readiness / Capability Strip
            Container(
              width: double.infinity,
              padding: const EdgeInsets.all(12),
              color: caps?.canHostHotspot == true
                  ? tokens.successSubtle
                  : tokens.warningSubtle,
              child: Wrap(
                spacing: 12,
                runSpacing: 8,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  Text(
                    caps == null
                        ? 'Checking platform hardware...'
                        : 'Wi-Fi: ${caps.wifiEnabled ? "ON" : "OFF"} | '
                            'Can Host: ${caps.canHostHotspot} | '
                            '${caps.platformDetails ?? ""}',
                    style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600),
                  ),
                  if (Platform.isAndroid &&
                      caps != null &&
                      (!caps.locationOrNearbyPermissionGranted ||
                          !caps.cameraPermissionGranted))
                    FilledButton.tonal(
                      onPressed: _requestAndroidPermissions,
                      child: const Text('Grant Permissions'),
                    ),
                ],
              ),
            ),
            if (_statusMessage != null)
              Container(
                width: double.infinity,
                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                color: tokens.primarySubtle,
                child: Text(
                  _statusMessage!,
                  style: TextStyle(color: tokens.foreground, fontWeight: FontWeight.w600),
                ),
              ),
            Expanded(
              child: TabBarView(
                children: [
                  _buildSendTab(tokens),
                  _buildReceiveTab(tokens),
                ],
              ),
            ),
            // Live Progress Bar
            if (_progress != null) _buildProgressStrip(tokens, _progress!),
            // Diagnostic Log Drawer
            Container(
              height: 140,
              width: double.infinity,
              decoration: BoxDecoration(
                color: tokens.surfaceElevated,
                border: Border(top: BorderSide(color: tokens.border)),
              ),
              child: ListView.builder(
                padding: const EdgeInsets.all(8),
                itemCount: _logs.length,
                itemBuilder: (_, idx) => Text(
                  _logs[idx],
                  style: TextStyle(
                    fontFamily: 'monospace',
                    fontSize: 11,
                    color: tokens.mutedForeground,
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildSendTab(OffShareTokens tokens) {
    final host = _hostView;
    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        TextField(
          controller: _deviceNameInput,
          decoration: const InputDecoration(
            labelText: 'Device Display Name',
            border: OutlineInputBorder(),
          ),
        ),
        const SizedBox(height: 12),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            FilledButton.icon(
              onPressed: _busy ? null : _pickFiles,
              icon: const Icon(Icons.folder_open),
              label: const Text('Pick Local Files'),
            ),
            OutlinedButton.icon(
              onPressed: _busy ? null : _addDummyTestFile,
              icon: const Icon(Icons.science),
              label: const Text('+ 256KB Probe File'),
            ),
            if (host == null)
              FilledButton.icon(
                onPressed: _busy ? null : _startHosting,
                icon: const Icon(Icons.wifi_tethering),
                label: const Text('Start Hosting'),
              )
            else ...[
              OutlinedButton(
                onPressed: _controller.rotateAdmission,
                child: const Text('Rotate Code/QR'),
              ),
              FilledButton(
                style: FilledButton.styleFrom(backgroundColor: tokens.destructive),
                onPressed: _stopHosting,
                child: const Text('End Session'),
              ),
            ],
          ],
        ),
        const SizedBox(height: 12),
        Text(
          'Selected Files (${_selectedFiles.length}) • State: ${_sessionState.name}',
          style: const TextStyle(fontWeight: FontWeight.w600),
        ),
        for (final f in _selectedFiles)
          ListTile(
            dense: true,
            leading: const Icon(Icons.insert_drive_file),
            title: Text(f.name),
            subtitle: Text(_formatBytes(f.sizeBytes)),
          ),
        if (host != null) ...[
          const Divider(height: 24),
          Card(
            color: tokens.card,
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  if (_startupElapsedMs != null)
                    Text(
                      'Host Startup Time: $_startupElapsedMs ms '
                      '(${_startupElapsedMs! < 15000 ? "PASS < 15s" : "OVER 15s"})',
                      style: TextStyle(
                        color: _startupElapsedMs! < 15000
                            ? tokens.success
                            : tokens.destructive,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                  const SizedBox(height: 12),
                  Center(
                    child: Container(
                      padding: const EdgeInsets.all(12),
                      decoration: BoxDecoration(
                        color: tokens.qrSurface,
                        borderRadius: BorderRadius.circular(12),
                        border: Border.all(color: tokens.border),
                      ),
                      child: QrImageView(
                        data: host.qrPayload.encodeQrJson(),
                        size: 190,
                        backgroundColor: tokens.qrSurface,
                      ),
                    ),
                  ),
                  const SizedBox(height: 12),
                  _copyableRow('6-Digit Code', host.sessionCode),
                  _copyableRow(
                    'Verify Fingerprint (SEC-07)',
                    host.shortVerificationFingerprint,
                  ),
                  _copyableRow('Hotspot SSID', host.ssid),
                  _copyableRow('Hotspot Passphrase', host.passphrase),
                  const SizedBox(height: 8),
                  StreamBuilder<TransferQueueSnapshot>(
                    stream: _controller.queue.changes,
                    builder: (context, snap) {
                      final receivers = host.session.receivers;
                      return Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            'Paired Receivers (${receivers.length}/5)',
                            style: const TextStyle(fontWeight: FontWeight.bold),
                          ),
                          for (final r in receivers)
                            Text(
                              '#${r.position} ${r.name} (${r.platform.wireValue}) — ${r.status.name}',
                            ),
                        ],
                      );
                    },
                  ),
                ],
              ),
            ),
          ),
        ],
      ],
    );
  }

  Widget _buildReceiveTab(OffShareTokens tokens) {
    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        if (Platform.isAndroid) ...[
          FilledButton.icon(
            onPressed: _busy ? null : _scanQrAndJoin,
            icon: const Icon(Icons.qr_code_scanner),
            label: const Text('Scan Sender QR Code (Android Auto-Join)'),
          ),
          const SizedBox(height: 16),
          const Divider(),
          const SizedBox(height: 16),
        ],
        const Text(
          'Manual Wi-Fi + 6-Digit Code Join (Windows & Camera-less Android)',
          style: TextStyle(fontWeight: FontWeight.bold),
        ),
        const SizedBox(height: 8),
        const Text(
          '1. Connect to the sender\'s Wi-Fi SSID & passphrase in OS Wi-Fi settings.\n'
          '2. Enter the 6-digit code below — OffShare finds the sender via UDP 53318 and verifies SEC-07 fingerprint.',
        ),
        const SizedBox(height: 12),
        TextField(
          controller: _codeInput,
          keyboardType: TextInputType.number,
          maxLength: 6,
          decoration: const InputDecoration(
            labelText: '6-Digit Session Code',
            border: OutlineInputBorder(),
          ),
        ),
        const SizedBox(height: 8),
        Row(
          children: [
            FilledButton.icon(
              onPressed: _busy ? null : _discoverAndCodeJoin,
              icon: const Icon(Icons.search),
              label: const Text('Discover & Pair'),
            ),
            const SizedBox(width: 8),
            if (_busy)
              OutlinedButton(
                onPressed: _controller.cancelReceiverTransfer,
                child: const Text('Cancel'),
              ),
          ],
        ),
        if (_queuePosition != null)
          Padding(
            padding: const EdgeInsets.only(top: 12),
            child: Text(
              'Queue Position: #$_queuePosition',
              style: const TextStyle(fontWeight: FontWeight.bold),
            ),
          ),
        if (_lastResults != null) ...[
          const Divider(height: 24),
          const Text('Transfer Summary', style: TextStyle(fontWeight: FontWeight.bold)),
          for (final r in _lastResults!)
            ListTile(
              dense: true,
              leading: Icon(
                r.status == FileTransferStatus.verified
                    ? Icons.verified
                    : Icons.error,
                color: r.status == FileTransferStatus.verified
                    ? tokens.success
                    : tokens.destructive,
              ),
              title: Text('${r.fileId}: ${r.status.name}'),
              subtitle: Text(r.savedPath ?? r.errorMessage ?? ''),
            ),
        ],
      ],
    );
  }

  Widget _buildProgressStrip(OffShareTokens tokens, TransferProgress p) {
    final pct = (p.fileFraction * 100).toStringAsFixed(1);
    final mbps = (p.speedBytesPerSec / (1024 * 1024)).toStringAsFixed(2);
    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: tokens.card,
        border: Border(top: BorderSide(color: tokens.border)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            '${p.fileName} (${p.fileIndex + 1}/${p.totalFiles}) — $pct% | $mbps MB/s | ETA ${p.etaSeconds ?? '-'}s',
            style: const TextStyle(fontFamily: 'monospace', fontSize: 12),
          ),
          const SizedBox(height: 6),
          LinearProgressIndicator(value: p.fileFraction),
        ],
      ),
    );
  }

  Widget _copyableRow(String label, String value) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Row(
        children: [
          SizedBox(
            width: 170,
            child: Text(label, style: const TextStyle(fontWeight: FontWeight.w600)),
          ),
          Expanded(
            child: SelectableText(
              value,
              style: const TextStyle(fontFamily: 'monospace', fontSize: 15),
            ),
          ),
          IconButton(
            icon: const Icon(Icons.copy, size: 18),
            onPressed: () {
              unawaited(Clipboard.setData(ClipboardData(text: value)));
              ScaffoldMessenger.of(context).showSnackBar(
                SnackBar(content: Text('Copied $label')),
              );
            },
          ),
        ],
      ),
    );
  }

  String _formatBytes(int bytes) {
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
    if (bytes < 1024 * 1024 * 1024) {
      return '${(bytes / (1024 * 1024)).toStringAsFixed(2)} MB';
    }
    return '${(bytes / (1024 * 1024 * 1024)).toStringAsFixed(2)} GB';
  }
}

class _QrScanDialog extends StatefulWidget {
  @override
  State<_QrScanDialog> createState() => _QrScanDialogState();
}

class _QrScanDialogState extends State<_QrScanDialog> {
  bool _popped = false;

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('Scan OffShare QR'),
      content: SizedBox(
        width: 300,
        height: 300,
        child: MobileScanner(
          onDetect: (capture) {
            if (_popped) return;
            final raw = capture.barcodes.firstOrNull?.rawValue;
            if (raw != null && raw.isNotEmpty) {
              _popped = true;
              Navigator.of(context).pop(raw);
            }
          },
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Cancel'),
        ),
      ],
    );
  }
}
