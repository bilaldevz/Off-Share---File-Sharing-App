import 'package:flutter/services.dart';
import 'package:offshare_core/offshare_core.dart';

/// Android 10+ SafeFileStore backed by MediaStore.Downloads (IS_PENDING = 1 -> 0).
class AndroidMediaStoreFileStore implements SafeFileStore {
  static const MethodChannel _channel = MethodChannel('com.offshare/mediastore');

  @override
  Future<PendingFileHandle> openPending({
    required String fileId,
    required String originalFileName,
    required int expectedSize,
  }) async {
    final handleId = await _channel.invokeMethod<String>('openPending', {
      'fileName': originalFileName,
    });
    if (handleId == null) {
      throw StateError('Failed to open Android MediaStore pending file');
    }
    return _AndroidMediaStorePendingHandle(handleId);
  }
}

class _AndroidMediaStorePendingHandle implements PendingFileHandle {
  _AndroidMediaStorePendingHandle(this.handleId);

  final String handleId;
  bool _finalized = false;

  @override
  Future<void> writeChunk(List<int> bytes) async {
    final payload = bytes is Uint8List ? bytes : Uint8List.fromList(bytes);
    await AndroidMediaStoreFileStore._channel.invokeMethod('writeChunk', {
      'handleId': handleId,
      'bytes': payload,
    });
  }

  @override
  Future<String> commit({required String safeTargetName}) async {
    if (_finalized) return 'Downloads/OffShare/$safeTargetName';
    _finalized = true;
    final saved = await AndroidMediaStoreFileStore._channel.invokeMethod<String>(
      'commitPending',
      {'handleId': handleId},
    );
    return saved ?? 'Downloads/OffShare/$safeTargetName';
  }

  @override
  Future<void> abortAndDelete() async {
    if (_finalized) return;
    _finalized = true;
    await AndroidMediaStoreFileStore._channel.invokeMethod('abortPending', {
      'handleId': handleId,
    });
  }
}
