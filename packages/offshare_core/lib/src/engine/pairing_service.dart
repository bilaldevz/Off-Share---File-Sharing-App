import '../crypto/ephemeral_cert.dart';
import '../models/session_models.dart';

enum PairingRejectionReason {
  sessionNotActive,
  sessionFull,
  admissionExpired,
  admissionLocked,
  invalidCredential,
}

class PairingDecision {
  const PairingDecision.accepted({
    required this.receiver,
    required this.job,
  })  : accepted = true,
        rejectionReason = null,
        remainingAttempts = null;

  const PairingDecision.rejected(
    this.rejectionReason, {
    this.remainingAttempts,
  })  : accepted = false,
        receiver = null,
        job = null;

  final bool accepted;
  final ReceiverRecord? receiver;
  final TransferJob? job;
  final PairingRejectionReason? rejectionReason;
  final int? remainingAttempts;
}

/// Validates QR tokens and 6-digit session codes, enforces capacity (5),
/// rate-limits wrong code guesses (5 tries -> lock/auto-rotate), and supports
/// admission rotation without disrupting active transfers (SRS §4.3.1 / §4.7).
class PairingService {
  PairingService({
    this.admissionTtl = const Duration(minutes: 5),
    this.maxFailedCodeAttempts = 5,
  });

  final Duration admissionTtl;
  final int maxFailedCodeAttempts;

  int _failedCodeAttempts = 0;
  int get failedAttempts => _failedCodeAttempts;

  /// Generates a fresh admission window (`sessionCode` + `qrToken` + `expiresAt`).
  void rotateAdmission(SharingSession session, {DateTime? now}) {
    final secrets = session.secrets;
    if (secrets == null) return;
    final current = (now ?? DateTime.now()).toUtc();
    secrets.sessionCode = EphemeralCrypto.generateSixDigitCode();
    secrets.qrToken = EphemeralCrypto.generateTokenHex(16);
    session.admissionExpiresAt = current.add(admissionTtl);
    session.admissionState = AdmissionState.open;
    _failedCodeAttempts = 0;
  }

  /// Checks expiry timestamp against current clock and updates admissionState.
  void refreshAdmissionExpiry(SharingSession session, {DateTime? now}) {
    if (session.admissionState != AdmissionState.open &&
        session.admissionState != AdmissionState.rotated) {
      return;
    }
    final current = (now ?? DateTime.now()).toUtc();
    if (!current.isBefore(session.admissionExpiresAt)) {
      session.admissionState = AdmissionState.expired;
    }
  }

  /// Validates either `qrToken` or `sessionCode` and admits a ReceiverRecord.
  PairingDecision admitReceiver({
    required SharingSession session,
    required String deviceName,
    required DevicePlatform platform,
    String? qrToken,
    String? sessionCode,
    DateTime? now,
  }) {
    if (session.state == SessionState.idle ||
        session.state == SessionState.preparing ||
        session.state == SessionState.closing) {
      return const PairingDecision.rejected(
        PairingRejectionReason.sessionNotActive,
      );
    }

    refreshAdmissionExpiry(session, now: now);

    if (session.admissionState == AdmissionState.locked) {
      return const PairingDecision.rejected(
        PairingRejectionReason.admissionLocked,
        remainingAttempts: 0,
      );
    }
    if (session.admissionState == AdmissionState.expired) {
      return const PairingDecision.rejected(
        PairingRejectionReason.admissionExpired,
      );
    }
    if (!session.hasCapacity) {
      return const PairingDecision.rejected(
        PairingRejectionReason.sessionFull,
      );
    }

    final secrets = session.secrets;
    if (secrets == null) {
      return const PairingDecision.rejected(
        PairingRejectionReason.sessionNotActive,
      );
    }

    final qrValid = qrToken != null &&
        qrToken.isNotEmpty &&
        _constantTimeEquals(qrToken, secrets.qrToken);

    final codeValid = sessionCode != null &&
        sessionCode.isNotEmpty &&
        _constantTimeEquals(sessionCode.trim(), secrets.sessionCode);

    if (!qrValid && !codeValid) {
      if (sessionCode != null) {
        _failedCodeAttempts++;
        if (_failedCodeAttempts >= maxFailedCodeAttempts) {
          session.admissionState = AdmissionState.locked;
          return const PairingDecision.rejected(
            PairingRejectionReason.admissionLocked,
            remainingAttempts: 0,
          );
        }
        return PairingDecision.rejected(
          PairingRejectionReason.invalidCredential,
          remainingAttempts: maxFailedCodeAttempts - _failedCodeAttempts,
        );
      }
      return const PairingDecision.rejected(
        PairingRejectionReason.invalidCredential,
      );
    }

    _failedCodeAttempts = 0;
    final activeReceivers = session.receivers
        .where((r) => r.status != ReceiverStatus.left)
        .length;
    final receiverId = EphemeralCrypto.generateTokenHex(8);
    final token = EphemeralCrypto.generateTokenHex(16);
    final nowUtc = (now ?? DateTime.now()).toUtc();

    final receiver = ReceiverRecord(
      receiverId: receiverId,
      sessionId: session.sessionId,
      name: deviceName.trim().isEmpty ? 'OffShare Device' : deviceName.trim(),
      platform: platform,
      pairedAt: nowUtc,
      position: activeReceivers + 1,
      receiverToken: token,
      status: ReceiverStatus.waiting,
    );
    session.receivers.add(receiver);

    final job = TransferJob(
      jobId: EphemeralCrypto.generateTokenHex(8),
      receiverId: receiverId,
      status: ReceiverStatus.waiting,
    );

    return PairingDecision.accepted(receiver: receiver, job: job);
  }

  static bool _constantTimeEquals(String a, String b) {
    if (a.length != b.length) return false;
    var diff = 0;
    for (var i = 0; i < a.length; i++) {
      diff |= a.codeUnitAt(i) ^ b.codeUnitAt(i);
    }
    return diff == 0;
  }
}
