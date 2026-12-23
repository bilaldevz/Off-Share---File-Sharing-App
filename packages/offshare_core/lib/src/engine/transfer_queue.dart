import 'dart:async';
import 'dart:collection';

import '../models/session_models.dart';

/// Strictly sequential FIFO queue for up to 5 TransferJobs (SRS §4.3.1 / §4.10).
class TransferQueue {
  final Queue<TransferJob> _pending = Queue<TransferJob>();
  TransferJob? _active;
  final _changes = StreamController<TransferQueueSnapshot>.broadcast();

  TransferJob? get active => _active;
  List<TransferJob> get pending => List.unmodifiable(_pending);
  int get totalPendingAndActive => _pending.length + (_active != null ? 1 : 0);
  Stream<TransferQueueSnapshot> get changes => _changes.stream;

  void enqueue(TransferJob job) {
    _pending.addLast(job);
    _emit();
  }

  /// Promotes the next queued job if no job is currently active.
  TransferJob? startNext() {
    if (_active != null || _pending.isEmpty) return _active;
    _active = _pending.removeFirst();
    _active!.startedAt = DateTime.now().toUtc();
    _active!.status = ReceiverStatus.awaitingAcceptance;
    _emit();
    return _active;
  }

  /// Completes/terminates the current active job and leaves slot ready for next.
  void finishActive(ReceiverStatus terminalStatus) {
    final current = _active;
    if (current == null) return;
    current.status = terminalStatus;
    current.finishedAt = DateTime.now().toUtc();
    _active = null;
    _emit();
  }

  /// Removes a receiver waiting in queue without disrupting the active job.
  bool removeQueuedByReceiver(String receiverId) {
    final before = _pending.length;
    _pending.removeWhere((job) => job.receiverId == receiverId);
    final removed = _pending.length != before;
    if (removed) _emit();
    return removed;
  }

  /// Returns 1-based queue position (1 = active or next up if idle), or null.
  int? positionOfReceiver(String receiverId) {
    if (_active?.receiverId == receiverId) return 1;
    var pos = _active != null ? 2 : 1;
    for (final job in _pending) {
      if (job.receiverId == receiverId) return pos;
      pos++;
    }
    return null;
  }

  void clear() {
    _pending.clear();
    _active = null;
    _emit();
  }

  void _emit() {
    if (!_changes.isClosed) {
      _changes.add(
        TransferQueueSnapshot(
          activeJob: _active,
          pendingJobs: List.unmodifiable(_pending),
        ),
      );
    }
  }

  Future<void> dispose() async {
    await _changes.close();
  }
}

class TransferQueueSnapshot {
  const TransferQueueSnapshot({
    required this.activeJob,
    required this.pendingJobs,
  });

  final TransferJob? activeJob;
  final List<TransferJob> pendingJobs;
}
