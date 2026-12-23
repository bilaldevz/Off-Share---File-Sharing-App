import 'dart:convert';
import 'dart:typed_data';

/// Supported OffShare v1.0 operating systems.
enum DevicePlatform {
  android('android'),
  windows('windows'),
  unknown('unknown');

  const DevicePlatform(this.wireValue);
  final String wireValue;

  static DevicePlatform fromWire(String? raw) {
    return DevicePlatform.values.firstWhere(
      (p) => p.wireValue == raw,
      orElse: () => DevicePlatform.unknown,
    );
  }
}

/// Exclusive role held by a device within an OffShare session.
enum SessionRole { sender, receiver }

/// Sender session controller states (SRS Figure 4.9).
enum SessionState {
  idle,
  preparing,
  hosting,
  awaitingAcceptance,
  transferring,
  verifying,
  closing,
}

/// Separate admission state so code/QR expiry never terminates active transfers.
enum AdmissionState { open, expired, rotated, locked }

/// Per-receiver lifecycle statuses (SRS §4.7).
enum ReceiverStatus {
  connected,
  waiting,
  awaitingAcceptance,
  transferring,
  verifying,
  completed,
  declined,
  timedOut,
  failed,
  cancelled,
  left,
}

/// Per-file outcome status within a TransferJob.
enum FileTransferStatus {
  pending,
  streaming,
  verifying,
  verified,
  failed,
  cancelled,
}

/// Represents a single local file offered in a sharing session.
class FileEntry {
  FileEntry({
    required this.fileId,
    required this.sessionId,
    required this.name,
    required this.sizeBytes,
    required this.order,
    this.sha256,
    this.localSourceRef,
  });

  final String fileId;
  final String sessionId;
  final String name;
  final int sizeBytes;
  final int order;

  /// Cached once first receiver stream completes (never computed upfront if
  /// doing so would violate the <15s startup target).
  String? sha256;

  /// Sender-only local URI/path; deliberately omitted from wire JSON.
  final String? localSourceRef;

  Map<String, Object?> toWireJson() => {
        'fileId': fileId,
        'name': name,
        'sizeBytes': sizeBytes,
        'order': order,
        if (sha256 != null) 'sha256': sha256,
      };

  factory FileEntry.fromWireJson(
    String sessionId,
    Map<String, dynamic> json,
  ) {
    return FileEntry(
      fileId: json['fileId'] as String,
      sessionId: sessionId,
      name: json['name'] as String,
      sizeBytes: (json['sizeBytes'] as num).toInt(),
      order: (json['order'] as num).toInt(),
      sha256: json['sha256'] as String?,
    );
  }
}

/// Result recorded for one (jobId, fileId) pair.
class FileResult {
  FileResult({
    required this.resultId,
    required this.jobId,
    required this.fileId,
    this.status = FileTransferStatus.pending,
    this.bytesTransferred = 0,
    this.actualHash,
    this.savedPath,
    this.errorMessage,
  });

  final String resultId;
  final String jobId;
  final String fileId;
  FileTransferStatus status;
  int bytesTransferred;
  String? actualHash;
  String? savedPath;
  String? errorMessage;
}

/// Paired receiver record (0..5 per session).
class ReceiverRecord {
  ReceiverRecord({
    required this.receiverId,
    required this.sessionId,
    required this.name,
    required this.platform,
    required this.pairedAt,
    required this.position,
    required this.receiverToken,
    this.status = ReceiverStatus.connected,
  });

  final String receiverId;
  final String sessionId;
  final String name;
  final DevicePlatform platform;
  final DateTime pairedAt;
  int position;

  /// Transient CSPRNG bearer token, zeroed/cleared on session close.
  String receiverToken;
  ReceiverStatus status;
}

/// Sequential FIFO job tied 1:1 to a paired ReceiverRecord.
class TransferJob {
  TransferJob({
    required this.jobId,
    required this.receiverId,
    this.status = ReceiverStatus.waiting,
    this.fileIndex = 0,
    this.startedAt,
    this.finishedAt,
    Map<String, FileResult>? results,
  }) : results = results ?? {};

  final String jobId;
  final String receiverId;
  ReceiverStatus status;
  int fileIndex;
  DateTime? startedAt;
  DateTime? finishedAt;
  final Map<String, FileResult> results;
}

/// Transient in-memory cryptographic and hotspot credentials.
/// Never logged or persisted to disk (SRS §4.11 / HST-11).
class EphemeralSessionSecrets {
  EphemeralSessionSecrets({
    required this.sessionCode,
    required this.qrToken,
    required this.hotspotSsid,
    required this.hotspotPassphrase,
    required this.certPem,
    required this.privateKeyDer,
    required this.privateKeyPem,
    required this.certSha256Hex,
  });

  String sessionCode;
  String qrToken;
  String hotspotSsid;
  String hotspotPassphrase;
  String certPem;
  Uint8List privateKeyDer;
  String privateKeyPem;
  String certSha256Hex;

  /// First 4 bytes formatted as XX-XX-XX-XX for out-of-band SEC-07 comparison.
  String get shortVerificationFingerprint =>
      formatShortFingerprint(certSha256Hex);

  static String formatShortFingerprint(String sha256Hex) {
    final clean = sha256Hex.replaceAll(':', '').toUpperCase();
    if (clean.length < 8) return clean;
    return '${clean.substring(0, 2)}-${clean.substring(2, 4)}-'
        '${clean.substring(4, 6)}-${clean.substring(6, 8)}';
  }

  /// Wipes sensitive bytes and strings when session closes.
  void dispose() {
    for (var i = 0; i < privateKeyDer.length; i++) {
      privateKeyDer[i] = 0;
    }
    sessionCode = '';
    qrToken = '';
    hotspotSsid = '';
    hotspotPassphrase = '';
    certPem = '';
    privateKeyPem = '';
    certSha256Hex = '';
  }
}

/// QR-encoded pairing payload containing hotspot credentials + TLS cert pin.
class PairingPayload {
  PairingPayload({
    required this.version,
    required this.sessionId,
    required this.ssid,
    required this.passphrase,
    required this.certFingerprintHex,
    required this.qrToken,
    required this.tlsPort,
    required this.udpPort,
    required this.expiresAtEpochSec,
    required this.hostName,
    required this.platform,
  });

  final int version;
  final String sessionId;
  final String ssid;
  final String passphrase;
  final String certFingerprintHex;
  final String qrToken;
  final int tlsPort;
  final int udpPort;
  final int expiresAtEpochSec;
  final String hostName;
  final DevicePlatform platform;

  String encodeQrJson() => jsonEncode({
        'v': version,
        'sid': sessionId,
        'ssid': ssid,
        'psk': passphrase,
        'fp': certFingerprintHex,
        'tok': qrToken,
        'port': tlsPort,
        'udp': udpPort,
        'exp': expiresAtEpochSec,
        'host': hostName,
        'plat': platform.wireValue,
      });

  static PairingPayload? tryParseQr(String raw) {
    try {
      final map = jsonDecode(raw);
      if (map is! Map<String, dynamic>) return null;
      if ((map['v'] as num?)?.toInt() != 1) return null;
      final sid = map['sid'] as String?;
      final ssid = map['ssid'] as String?;
      final psk = map['psk'] as String?;
      final fp = map['fp'] as String?;
      final tok = map['tok'] as String?;
      final port = (map['port'] as num?)?.toInt();
      final udp = (map['udp'] as num?)?.toInt();
      final exp = (map['exp'] as num?)?.toInt();
      if (sid == null ||
          ssid == null ||
          psk == null ||
          fp == null ||
          tok == null ||
          port == null ||
          udp == null ||
          exp == null) {
        return null;
      }
      return PairingPayload(
        version: 1,
        sessionId: sid,
        ssid: ssid,
        passphrase: psk,
        certFingerprintHex: fp,
        qrToken: tok,
        tlsPort: port,
        udpPort: udp,
        expiresAtEpochSec: exp,
        hostName: (map['host'] as String?) ?? 'OffShare Device',
        platform: DevicePlatform.fromWire(map['plat'] as String?),
      );
    } catch (_) {
      return null;
    }
  }
}

/// Live telemetry snapshot emitted to presentation layer.
class TransferProgress {
  const TransferProgress({
    required this.jobId,
    required this.fileId,
    required this.fileName,
    required this.fileIndex,
    required this.totalFiles,
    required this.bytesTransferred,
    required this.totalBytes,
    required this.batchBytesTransferred,
    required this.batchTotalBytes,
    required this.speedBytesPerSec,
    required this.etaSeconds,
    required this.phase,
    this.queuePosition = 1,
  });

  final String jobId;
  final String fileId;
  final String fileName;
  final int fileIndex;
  final int totalFiles;
  final int bytesTransferred;
  final int totalBytes;
  final int batchBytesTransferred;
  final int batchTotalBytes;
  final double speedBytesPerSec;
  final int? etaSeconds;
  final FileTransferStatus phase;
  final int queuePosition;

  double get fileFraction =>
      totalBytes <= 0 ? 1.0 : (bytesTransferred / totalBytes).clamp(0.0, 1.0);

  double get batchFraction => batchTotalBytes <= 0
      ? 1.0
      : (batchBytesTransferred / batchTotalBytes).clamp(0.0, 1.0);
}

/// In-memory session root aggregate (SRS Figure 4.12 / 4.13).
class SharingSession {
  SharingSession({
    required this.sessionId,
    required this.hostName,
    required this.platform,
    required this.createdAt,
    required this.admissionExpiresAt,
    required this.files,
    this.state = SessionState.idle,
    this.admissionState = AdmissionState.open,
    this.secrets,
  });

  final String sessionId;
  final String hostName;
  final DevicePlatform platform;
  final DateTime createdAt;
  DateTime admissionExpiresAt;
  SessionState state;
  AdmissionState admissionState;
  final List<FileEntry> files;
  final List<ReceiverRecord> receivers = [];
  EphemeralSessionSecrets? secrets;

  static const int maxReceivers = 5;

  bool get hasCapacity =>
      receivers.where((r) => r.status != ReceiverStatus.left).length <
      maxReceivers;

  int get totalBatchBytes =>
      files.fold<int>(0, (sum, file) => sum + file.sizeBytes);
}
