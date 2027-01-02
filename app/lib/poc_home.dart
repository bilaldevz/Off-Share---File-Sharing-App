import 'dart:async';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:mobile_scanner/mobile_scanner.dart';
import 'package:offshare_core/offshare_core.dart';
import 'package:qr_flutter/qr_flutter.dart';

import 'adapters/android_network_adapter.dart';
import 'storage/android_mediastore_file_store.dart';
import 'storage/platform_file_source.dart';
import 'theme/offshare_tokens.dart';

enum _AppPage {
  setup,
  home,
  fileSelection,
  hostSession,
  joinSession,
  incomingOffer,
  transfer,
  results,
}

class OffShareHomePage extends StatefulWidget {
  const OffShareHomePage({
    super.key,
    this.networkPlatform,
    this.fileSource,
    this.fileStore,
  });

  final NetworkPlatform? networkPlatform;
  final LocalFileSource? fileSource;
  final SafeFileStore? fileStore;

  @override
  State<OffShareHomePage> createState() => _OffShareHomePageState();
}

class _OffShareHomePageState extends State<OffShareHomePage> {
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
  IncomingOffer? _incomingOffer;
  _AppPage _page = _AppPage.home;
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
    _networkPlatform =
        widget.networkPlatform ??
        (Platform.isAndroid
            ? AndroidNetworkAdapter()
            : WindowsNetworkAdapter());
    _fileSource = PlatformAwareFileSource();

    _controller = SessionController(
      networkPlatform: _networkPlatform,
      fileSource: widget.fileSource ?? _fileSource,
      fileStore:
          widget.fileStore ??
          (Platform.isAndroid
              ? AndroidMediaStoreFileStore()
              : DirectorySafeFileStore(_defaultDesktopDownloadsDir())),
    );

    _subs.add(_controller.logs.listen((msg) => _appendLog(msg)));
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
    final home =
        Platform.environment['USERPROFILE'] ??
        Platform.environment['HOME'] ??
        Directory.current.path;
    return Directory(
      '$home${Platform.pathSeparator}Downloads${Platform.pathSeparator}OffShare',
    );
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
      setState(() {
        _capabilities = caps;
        if (Platform.isAndroid) {
          if (!caps.locationOrNearbyPermissionGranted) {
            _page = _AppPage.setup;
          } else if (_page == _AppPage.setup) {
            _page = _AppPage.home;
          }
        }
      });
      _appendLog(
        'Capabilities: ${caps.platformDetails} | '
        'wifi=${caps.wifiEnabled} | hostReady=${caps.canHostHotspot} | '
        'conflict=${caps.mobileHotspotConflict}',
      );
    } catch (e) {
      _appendLog('Capability check error: $e');
      if (mounted) {
        setState(() {
          _statusMessage = 'Could not check device readiness: $e';
        });
      }
    }
  }

  Future<void> _requestAndroidPermissions() async {
    if (_networkPlatform is AndroidNetworkAdapter) {
      try {
        final caps = await _networkPlatform.requestPermissions();
        if (!mounted) return;
        setState(() {
          _capabilities = caps;
          _page = caps.locationOrNearbyPermissionGranted
              ? _AppPage.home
              : _AppPage.setup;
          _statusMessage = caps.locationOrNearbyPermissionGranted
              ? (caps.cameraPermissionGranted
                    ? null
                    : 'Camera permission is optional. You can join with a code.')
              : 'Wi-Fi permission is required to host or join an offline session.';
        });
        _appendLog(
          'Permissions updated: wifiPerm=${caps.locationOrNearbyPermissionGranted}, '
          'camera=${caps.cameraPermissionGranted}',
        );
      } catch (e) {
        if (!mounted) return;
        setState(() {
          _statusMessage = 'Could not request permissions: $e';
          _page = _AppPage.setup;
        });
      }
    }
  }

  Future<void> _pickFiles() async {
    try {
      final picked = await FilePicker.pickFiles(
        dialogTitle: 'Select Local Files',
      );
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
      if (mounted) {
        setState(() => _statusMessage = 'Could not open local files: $e');
      }
    }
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
        _page = _AppPage.hostSession;
      });
    } catch (e) {
      sw.stop();
      if (!mounted) return;
      setState(() {
        _statusMessage = 'Could not start hosting: $e';
        _page = _AppPage.fileSelection;
      });
      _appendLog('Host start error: $e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _stopHosting() async {
    try {
      await _controller.endSession();
      if (!mounted) return;
      setState(() {
        _hostView = null;
        _progress = null;
        _page = _AppPage.home;
        _statusMessage = 'Sharing session ended.';
      });
    } catch (e) {
      if (!mounted) return;
      setState(() => _statusMessage = 'Could not end sharing session: $e');
    }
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
    if (!RegExp(r'^\d{6}$').hasMatch(code)) {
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
    setState(() {
      _incomingOffer = offer;
      _page = _AppPage.incomingOffer;
      _statusMessage = null;
    });
  }

  Future<void> _acceptOffer() async {
    final offer = _incomingOffer;
    if (offer == null) return;
    setState(() {
      _busy = true;
      _page = _AppPage.transfer;
      _statusMessage = 'Streaming and verifying received files...';
      _progress = null;
    });
    try {
      final results = await _controller.acceptOfferAndReceive(offer);
      if (!mounted) return;
      final okCount = results
          .where((r) => r.status == FileTransferStatus.verified)
          .length;
      setState(() {
        _incomingOffer = null;
        _lastResults = results;
        _statusMessage = 'Completed: $okCount/${results.length} verified.';
        _page = _AppPage.results;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _statusMessage = 'Transfer failed: $e';
        _page = _AppPage.results;
        _lastResults = const [];
      });
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _declineOffer() async {
    final offer = _incomingOffer;
    if (offer == null) return;
    setState(() => _busy = true);
    try {
      await _controller.declineOffer(offer);
      if (!mounted) return;
      setState(() {
        _incomingOffer = null;
        _statusMessage = 'Transfer declined.';
        _page = _AppPage.joinSession;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() => _statusMessage = 'Could not decline the transfer: $e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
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
    final title = switch (_page) {
      _AppPage.setup => 'Device setup',
      _AppPage.home => 'OffShare',
      _AppPage.fileSelection => 'Choose files',
      _AppPage.hostSession => 'Share session',
      _AppPage.joinSession => 'Join a session',
      _AppPage.incomingOffer => 'Incoming files',
      _AppPage.transfer => 'Receiving files',
      _AppPage.results => 'Transfer results',
    };

    return Scaffold(
      appBar: AppBar(
        leading: _page == _AppPage.home || _page == _AppPage.setup
            ? null
            : IconButton(
                tooltip: 'Back',
                onPressed: _navigateBack,
                icon: const Icon(Icons.arrow_back),
              ),
        title: Text(title),
        actions: [
          if (_page == _AppPage.home)
            IconButton(
              tooltip: 'Check device readiness',
              onPressed: _refreshCapabilities,
              icon: const Icon(Icons.refresh),
            ),
          if (_page == _AppPage.home)
            IconButton(
              tooltip: 'Diagnostics',
              onPressed: _showDiagnostics,
              icon: const Icon(Icons.info_outline),
            ),
        ],
      ),
      body: Column(
        children: [
          if (_statusMessage != null)
            Material(
              color: tokens.primarySubtle,
              child: Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 20,
                  vertical: 12,
                ),
                child: Row(
                  children: [
                    const Icon(Icons.info_outline, size: 18),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Text(
                        _statusMessage!,
                        style: TextStyle(
                          color: tokens.foreground,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                    IconButton(
                      tooltip: 'Dismiss',
                      onPressed: () => setState(() => _statusMessage = null),
                      icon: const Icon(Icons.close, size: 18),
                    ),
                  ],
                ),
              ),
            ),
          Expanded(
            child: AnimatedSwitcher(
              duration: const Duration(milliseconds: 180),
              child: KeyedSubtree(
                key: ValueKey(_page),
                child: _buildCurrentPage(tokens),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildCurrentPage(OffShareTokens tokens) {
    return switch (_page) {
      _AppPage.setup => _buildSetupPage(tokens),
      _AppPage.home => _buildHomePage(tokens),
      _AppPage.fileSelection => _buildSendTab(tokens),
      _AppPage.hostSession => _buildSendTab(tokens),
      _AppPage.joinSession => _buildReceiveTab(tokens),
      _AppPage.incomingOffer => _buildIncomingOfferPage(tokens),
      _AppPage.transfer => _buildTransferPage(tokens),
      _AppPage.results => _buildResultsPage(tokens),
    };
  }

  Widget _buildHomePage(OffShareTokens tokens) {
    final caps = _capabilities;
    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 760),
        child: ListView(
          padding: const EdgeInsets.all(24),
          children: [
            const SizedBox(height: 20),
            Icon(Icons.wifi_tethering, size: 48, color: tokens.primary),
            const SizedBox(height: 16),
            Text(
              'Share nearby. Stay offline.',
              textAlign: TextAlign.center,
              style: Theme.of(context).textTheme.headlineMedium?.copyWith(
                fontWeight: FontWeight.bold,
                color: tokens.foreground,
              ),
            ),
            const SizedBox(height: 8),
            Text(
              'Send files directly between Android and Windows devices. '
              'No account, cloud, or internet connection required.',
              textAlign: TextAlign.center,
              style: Theme.of(
                context,
              ).textTheme.bodyLarge?.copyWith(color: tokens.mutedForeground),
            ),
            const SizedBox(height: 28),
            if (caps == null)
              const Center(child: CircularProgressIndicator())
            else
              Card(
                child: ListTile(
                  leading: Icon(
                    caps.wifiEnabled ? Icons.wifi : Icons.wifi_off,
                    color: caps.wifiEnabled ? tokens.success : tokens.warning,
                  ),
                  title: Text(caps.platformDetails ?? 'Device readiness'),
                  subtitle: Text(
                    caps.wifiEnabled
                        ? 'Wi-Fi is on. Hosting available: ${caps.canHostHotspot}.'
                        : 'Turn on Wi-Fi to host or join an offline session.',
                  ),
                  trailing:
                      Platform.isAndroid &&
                          !caps.locationOrNearbyPermissionGranted
                      ? TextButton(
                          onPressed: () =>
                              setState(() => _page = _AppPage.setup),
                          child: const Text('Set up'),
                        )
                      : null,
                ),
              ),
            const SizedBox(height: 20),
            LayoutBuilder(
              builder: (context, constraints) {
                final sendCard = _actionCard(
                  tokens: tokens,
                  icon: Icons.upload_file,
                  title: 'Send files',
                  description: 'Choose files and host a private local session.',
                  onPressed: () {
                    setState(() {
                      _statusMessage = null;
                      _page = _AppPage.fileSelection;
                    });
                  },
                );
                final receiveCard = _actionCard(
                  tokens: tokens,
                  icon: Icons.download,
                  title: 'Receive files',
                  description: 'Scan a QR code or join with a six-digit code.',
                  onPressed: () {
                    setState(() {
                      _statusMessage = null;
                      _page = _AppPage.joinSession;
                    });
                  },
                );
                if (constraints.maxWidth < 580) {
                  return Column(
                    children: [
                      sendCard,
                      const SizedBox(height: 12),
                      receiveCard,
                    ],
                  );
                }
                return Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Expanded(child: sendCard),
                    const SizedBox(width: 16),
                    Expanded(child: receiveCard),
                  ],
                );
              },
            ),
            const SizedBox(height: 20),
            Center(
              child: Text(
                'Encrypted connection  •  SHA-256 file verification',
                style: Theme.of(
                  context,
                ).textTheme.labelLarge?.copyWith(color: tokens.mutedForeground),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _actionCard({
    required OffShareTokens tokens,
    required IconData icon,
    required String title,
    required String description,
    required VoidCallback onPressed,
  }) {
    return Card(
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onPressed,
        child: Padding(
          padding: const EdgeInsets.all(20),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Icon(icon, size: 28, color: tokens.primary),
              const SizedBox(width: 16),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      title,
                      style: Theme.of(context).textTheme.titleLarge?.copyWith(
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                    const SizedBox(height: 6),
                    Text(description),
                    const SizedBox(height: 12),
                    const Row(
                      children: [
                        Text('Continue'),
                        SizedBox(width: 6),
                        Icon(Icons.arrow_forward, size: 16),
                      ],
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildSetupPage(OffShareTokens tokens) {
    final caps = _capabilities;
    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 560),
        child: ListView(
          padding: const EdgeInsets.all(24),
          shrinkWrap: true,
          children: [
            Icon(Icons.phonelink_setup, size: 44, color: tokens.primary),
            const SizedBox(height: 18),
            Text(
              'Prepare your device',
              textAlign: TextAlign.center,
              style: Theme.of(context).textTheme.headlineSmall,
            ),
            const SizedBox(height: 12),
            const Text(
              'OffShare uses nearby Wi-Fi to create or join a private local '
              'network. Android may ask for Nearby Wi-Fi Devices or Location '
              'permission depending on your system version.',
              textAlign: TextAlign.center,
            ),
            const SizedBox(height: 18),
            const ListTile(
              leading: Icon(Icons.wifi),
              title: Text('Nearby Wi-Fi permission'),
              subtitle: Text('Required to host or join an offline transfer.'),
            ),
            const ListTile(
              leading: Icon(Icons.camera_alt_outlined),
              title: Text('Camera permission'),
              subtitle: Text('Optional. Needed only to scan a sender QR code.'),
            ),
            const SizedBox(height: 12),
            FilledButton.icon(
              onPressed: _busy ? null : _requestAndroidPermissions,
              icon: const Icon(Icons.lock_open),
              label: Text(
                _busy ? 'Requesting permissions…' : 'Grant permissions',
              ),
            ),
            if (caps?.locationOrNearbyPermissionGranted == true)
              TextButton(
                onPressed: () => setState(() => _page = _AppPage.home),
                child: const Text('Continue with code joining'),
              ),
          ],
        ),
      ),
    );
  }

  Widget _buildIncomingOfferPage(OffShareTokens tokens) {
    final offer = _incomingOffer;
    if (offer == null) return const SizedBox.shrink();
    final totalBytes = offer.files.fold<int>(0, (sum, f) => sum + f.sizeBytes);
    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 620),
        child: ListView(
          padding: const EdgeInsets.all(24),
          children: [
            const Icon(Icons.move_to_inbox_outlined, size: 48),
            const SizedBox(height: 16),
            Text(
              'Files from ${offer.senderName}',
              textAlign: TextAlign.center,
              style: Theme.of(context).textTheme.headlineSmall,
            ),
            const SizedBox(height: 8),
            Text(
              '${offer.files.length} file(s) • ${_formatBytes(totalBytes)} total',
              textAlign: TextAlign.center,
            ),
            const SizedBox(height: 20),
            Card(
              child: Column(
                children: [
                  for (final file in offer.files)
                    ListTile(
                      leading: const Icon(Icons.insert_drive_file_outlined),
                      title: Text(file.name),
                      subtitle: Text(_formatBytes(file.sizeBytes)),
                    ),
                ],
              ),
            ),
            const SizedBox(height: 20),
            Text(
              'Files will be saved to ${Platform.isAndroid ? "Downloads/OffShare" : "Downloads/OffShare"}.',
              textAlign: TextAlign.center,
              style: TextStyle(color: tokens.mutedForeground),
            ),
            const SizedBox(height: 16),
            FilledButton.icon(
              onPressed: _busy ? null : _acceptOffer,
              icon: const Icon(Icons.verified_outlined),
              label: const Text('Accept and verify'),
            ),
            TextButton(
              onPressed: _busy ? null : _declineOffer,
              child: const Text('Decline transfer'),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildTransferPage(OffShareTokens tokens) {
    final progress = _progress;
    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 620),
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(Icons.sync, size: 48),
              const SizedBox(height: 16),
              Text(
                progress?.fileName ?? 'Preparing secure transfer',
                textAlign: TextAlign.center,
                style: Theme.of(context).textTheme.headlineSmall,
              ),
              const SizedBox(height: 12),
              if (progress == null)
                const CircularProgressIndicator()
              else ...[
                Text(
                  '${(progress.fileFraction * 100).toStringAsFixed(1)}%  •  '
                  '${(progress.speedBytesPerSec / (1024 * 1024)).toStringAsFixed(2)} MB/s  •  '
                  'ETA ${progress.etaSeconds ?? "—"} s',
                  textAlign: TextAlign.center,
                ),
                const SizedBox(height: 12),
                LinearProgressIndicator(value: progress.fileFraction),
                const SizedBox(height: 8),
                Text(
                  'File ${progress.fileIndex + 1} of ${progress.totalFiles}',
                  style: TextStyle(color: tokens.mutedForeground),
                ),
              ],
              const SizedBox(height: 28),
              OutlinedButton.icon(
                onPressed: _busy ? _controller.cancelReceiverTransfer : null,
                icon: const Icon(Icons.cancel_outlined),
                label: const Text('Cancel transfer'),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildResultsPage(OffShareTokens tokens) {
    final results = _lastResults ?? const <FileResult>[];
    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 620),
        child: ListView(
          padding: const EdgeInsets.all(24),
          children: [
            Icon(
              results.isNotEmpty &&
                      results.every(
                        (r) => r.status == FileTransferStatus.verified,
                      )
                  ? Icons.check_circle_outline
                  : Icons.error_outline,
              size: 48,
              color:
                  results.isNotEmpty &&
                      results.every(
                        (r) => r.status == FileTransferStatus.verified,
                      )
                  ? tokens.success
                  : tokens.warning,
            ),
            const SizedBox(height: 16),
            Text(
              'Transfer summary',
              textAlign: TextAlign.center,
              style: Theme.of(context).textTheme.headlineSmall,
            ),
            const SizedBox(height: 16),
            if (results.isEmpty)
              const Card(
                child: ListTile(
                  leading: Icon(Icons.info_outline),
                  title: Text('No files were verified.'),
                ),
              )
            else
              Card(
                child: Column(
                  children: [
                    for (final result in results)
                      ListTile(
                        leading: Icon(
                          result.status == FileTransferStatus.verified
                              ? Icons.verified_outlined
                              : Icons.error_outline,
                          color: result.status == FileTransferStatus.verified
                              ? tokens.success
                              : tokens.destructive,
                        ),
                        title: Text('${result.fileId}: ${result.status.name}'),
                        subtitle: Text(
                          result.savedPath ?? result.errorMessage ?? '',
                        ),
                      ),
                  ],
                ),
              ),
            const SizedBox(height: 16),
            FilledButton(
              onPressed: () {
                setState(() {
                  _lastResults = null;
                  _statusMessage = null;
                  _page = _AppPage.home;
                });
              },
              child: const Text('Done'),
            ),
          ],
        ),
      ),
    );
  }

  void _navigateBack() {
    switch (_page) {
      case _AppPage.fileSelection:
      case _AppPage.joinSession:
      case _AppPage.results:
        setState(() {
          _statusMessage = null;
          _page = _AppPage.home;
        });
      case _AppPage.hostSession:
        unawaited(_stopHosting());
      case _AppPage.incomingOffer:
        unawaited(_declineOffer());
      case _AppPage.transfer:
        _controller.cancelReceiverTransfer();
      case _AppPage.setup:
      case _AppPage.home:
        break;
    }
  }

  Future<void> _showDiagnostics() async {
    await showDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Device diagnostics'),
        content: SizedBox(
          width: 520,
          height: 320,
          child: _logs.isEmpty
              ? const Center(child: Text('No diagnostic events yet.'))
              : ListView.builder(
                  itemCount: _logs.length,
                  itemBuilder: (context, index) => Padding(
                    padding: const EdgeInsets.symmetric(vertical: 3),
                    child: SelectableText(
                      _logs[index],
                      style: const TextStyle(
                        fontFamily: 'monospace',
                        fontSize: 12,
                      ),
                    ),
                  ),
                ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Close'),
          ),
        ],
      ),
    );
  }

  Widget _buildSendTab(OffShareTokens tokens) {
    final host = _hostView;
    if (_page == _AppPage.fileSelection) {
      final totalBytes = _selectedFiles.fold<int>(
        0,
        (sum, file) => sum + file.sizeBytes,
      );
      return Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 700),
          child: ListView(
            padding: const EdgeInsets.all(24),
            children: [
              Text(
                'Choose what to share',
                style: Theme.of(context).textTheme.headlineSmall,
              ),
              const SizedBox(height: 8),
              Text(
                'Files stay on this device until a nearby receiver accepts.',
                style: TextStyle(color: tokens.mutedForeground),
              ),
              const SizedBox(height: 20),
              TextField(
                controller: _deviceNameInput,
                textInputAction: TextInputAction.done,
                decoration: const InputDecoration(
                  labelText: 'Device name',
                  hintText: 'Shown to nearby receivers',
                  border: OutlineInputBorder(),
                  prefixIcon: Icon(Icons.devices_outlined),
                ),
              ),
              const SizedBox(height: 16),
              OutlinedButton.icon(
                onPressed: _busy ? null : _pickFiles,
                icon: const Icon(Icons.folder_open),
                label: const Text('Browse local files'),
              ),
              const SizedBox(height: 16),
              if (_selectedFiles.isEmpty)
                Card(
                  child: Padding(
                    padding: const EdgeInsets.all(24),
                    child: Column(
                      children: [
                        Icon(
                          Icons.insert_drive_file_outlined,
                          size: 36,
                          color: tokens.mutedForeground,
                        ),
                        const SizedBox(height: 10),
                        const Text('No files selected'),
                        const SizedBox(height: 4),
                        Text(
                          'Choose one or more files stored on this device.',
                          textAlign: TextAlign.center,
                          style: TextStyle(color: tokens.mutedForeground),
                        ),
                      ],
                    ),
                  ),
                )
              else
                Card(
                  child: Column(
                    children: [
                      for (final file in _selectedFiles)
                        ListTile(
                          leading: const Icon(Icons.insert_drive_file_outlined),
                          title: Text(file.name),
                          subtitle: Text(_formatBytes(file.sizeBytes)),
                        ),
                      const Divider(height: 1),
                      ListTile(
                        title: Text('${_selectedFiles.length} file(s)'),
                        trailing: Text(_formatBytes(totalBytes)),
                      ),
                      TextButton(
                        onPressed: _busy
                            ? null
                            : () => setState(() {
                                _selectedFiles.clear();
                                _fileSource.clearPicked();
                              }),
                        child: const Text('Clear selection'),
                      ),
                    ],
                  ),
                ),
              const SizedBox(height: 20),
              FilledButton.icon(
                onPressed: _busy || _selectedFiles.isEmpty
                    ? null
                    : _startHosting,
                icon: _busy
                    ? const SizedBox(
                        width: 18,
                        height: 18,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Icon(Icons.wifi_tethering),
                label: Text(
                  _busy ? 'Starting secure session…' : 'Start sharing',
                ),
              ),
            ],
          ),
        ),
      );
    }

    if (host == null) {
      return Center(
        child: _busy
            ? const CircularProgressIndicator()
            : const Text('The sharing session is not active.'),
      );
    }

    return ListView(
      padding: const EdgeInsets.all(24),
      children: [
        Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 600),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(
                  'Session ${_sessionState.name}',
                  textAlign: TextAlign.center,
                  style: Theme.of(context).textTheme.labelLarge,
                ),
                const SizedBox(height: 6),
                Text(
                  'Let a nearby device scan or enter your code.',
                  textAlign: TextAlign.center,
                  style: TextStyle(color: tokens.mutedForeground),
                ),
                if (_startupElapsedMs != null) ...[
                  const SizedBox(height: 12),
                  Text(
                    'Ready in ${(_startupElapsedMs! / 1000).toStringAsFixed(1)} s',
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      color: _startupElapsedMs! < 15000
                          ? tokens.success
                          : tokens.destructive,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                ],
                const SizedBox(height: 16),
                Center(
                  child: Container(
                    padding: const EdgeInsets.all(12),
                    decoration: BoxDecoration(
                      color: tokens.qrSurface,
                      borderRadius: BorderRadius.circular(16),
                      border: Border.all(color: tokens.border),
                    ),
                    child: QrImageView(
                      data: host.qrPayload.encodeQrJson(),
                      size: 208,
                      backgroundColor: tokens.qrSurface,
                    ),
                  ),
                ),
                const SizedBox(height: 16),
                Card(
                  child: Padding(
                    padding: const EdgeInsets.all(16),
                    child: Column(
                      children: [
                        _copyableRow('Six-digit code', host.sessionCode),
                        _copyableRow(
                          'Verify fingerprint',
                          host.shortVerificationFingerprint,
                        ),
                        _copyableRow('Wi-Fi name', host.ssid),
                        _copyableRow('Wi-Fi password', host.passphrase),
                      ],
                    ),
                  ),
                ),
                const SizedBox(height: 16),
                Card(
                  child: Padding(
                    padding: const EdgeInsets.all(16),
                    child: StreamBuilder<TransferQueueSnapshot>(
                      stream: _controller.queue.changes,
                      builder: (context, snapshot) {
                        final receivers = host.session.receivers;
                        return Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              'Receivers (${receivers.length}/5)',
                              style: Theme.of(context).textTheme.titleMedium,
                            ),
                            const SizedBox(height: 8),
                            if (receivers.isEmpty)
                              Text(
                                'Waiting for someone to join…',
                                style: TextStyle(color: tokens.mutedForeground),
                              ),
                            for (final receiver in receivers)
                              ListTile(
                                contentPadding: EdgeInsets.zero,
                                leading: CircleAvatar(
                                  child: Text('${receiver.position}'),
                                ),
                                title: Text(receiver.name),
                                subtitle: Text(receiver.status.name),
                                trailing: Text(receiver.platform.wireValue),
                              ),
                          ],
                        );
                      },
                    ),
                  ),
                ),
                const SizedBox(height: 16),
                OutlinedButton.icon(
                  onPressed: _busy ? null : _controller.rotateAdmission,
                  icon: const Icon(Icons.refresh),
                  label: const Text('Refresh join code and QR'),
                ),
                FilledButton.tonal(
                  onPressed: _busy ? null : _stopHosting,
                  child: const Text('End sharing session'),
                ),
              ],
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildReceiveTab(OffShareTokens tokens) {
    final canScan =
        Platform.isAndroid && _capabilities?.cameraPermissionGranted == true;
    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 620),
        child: ListView(
          padding: const EdgeInsets.all(24),
          children: [
            const Icon(Icons.wifi_find, size: 44),
            const SizedBox(height: 16),
            Text(
              'Connect to a sender',
              textAlign: TextAlign.center,
              style: Theme.of(context).textTheme.headlineSmall,
            ),
            const SizedBox(height: 8),
            Text(
              Platform.isAndroid
                  ? 'Scan the sender’s QR code, or join the sender’s Wi-Fi and enter the six-digit code.'
                  : 'Join the sender’s Wi-Fi from Windows network settings, then enter the six-digit code.',
              textAlign: TextAlign.center,
              style: TextStyle(color: tokens.mutedForeground),
            ),
            if (Platform.isAndroid) ...[
              const SizedBox(height: 20),
              FilledButton.icon(
                onPressed: canScan && !_busy ? _scanQrAndJoin : null,
                icon: const Icon(Icons.qr_code_scanner),
                label: const Text('Scan sender QR code'),
              ),
              if (!canScan)
                TextButton(
                  onPressed: _requestAndroidPermissions,
                  child: const Text('Enable camera for QR scanning'),
                ),
              const Divider(height: 36),
            ],
            TextField(
              controller: _codeInput,
              keyboardType: TextInputType.number,
              inputFormatters: [FilteringTextInputFormatter.digitsOnly],
              maxLength: 6,
              decoration: const InputDecoration(
                labelText: 'Six-digit session code',
                hintText: '000000',
                border: OutlineInputBorder(),
                prefixIcon: Icon(Icons.password),
              ),
            ),
            const SizedBox(height: 12),
            FilledButton.icon(
              onPressed: _busy ? null : _discoverAndCodeJoin,
              icon: const Icon(Icons.search),
              label: Text(_busy ? 'Connecting…' : 'Discover and pair'),
            ),
            if (_busy) ...[
              const SizedBox(height: 12),
              OutlinedButton(
                onPressed: _controller.cancelReceiverTransfer,
                child: const Text('Cancel connection'),
              ),
            ],
            if (_queuePosition != null)
              Padding(
                padding: const EdgeInsets.only(top: 20),
                child: Card(
                  child: ListTile(
                    leading: const Icon(Icons.queue),
                    title: Text('Queue position: #$_queuePosition'),
                    subtitle: const Text(
                      'The sender transfers to receivers in order.',
                    ),
                  ),
                ),
              ),
          ],
        ),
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
            child: Text(
              label,
              style: const TextStyle(fontWeight: FontWeight.w600),
            ),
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
              ScaffoldMessenger.of(
                context,
              ).showSnackBar(SnackBar(content: Text('Copied $label')));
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
