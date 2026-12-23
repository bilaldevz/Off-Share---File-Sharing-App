import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:offshare_core/offshare_core.dart';

/// Streams from picked [PlatformFile] SAF/URI handles on Android & Windows,
/// falling back to [DiskLocalFileSource] for raw filesystem paths.
class PlatformAwareFileSource implements LocalFileSource {
  PlatformAwareFileSource();

  final Map<String, PlatformFile> _pickedHandles = {};
  final DiskLocalFileSource _diskFallback = const DiskLocalFileSource();

  String registerPicked(String id, PlatformFile file) {
    final key = 'picked://$id';
    _pickedHandles[key] = file;
    return key;
  }

  void clearPicked() => _pickedHandles.clear();

  @override
  Stream<List<int>> openChunkStream(
    String localSourceRef, {
    int chunkSize = 128 * 1024,
  }) async* {
    final picked = _pickedHandles[localSourceRef];
    if (picked == null) {
      yield* _diskFallback.openChunkStream(localSourceRef, chunkSize: chunkSize);
      return;
    }

    final buffer = BytesBuilder(copy: false);
    await for (final piece in picked.readAsByteStream()) {
      buffer.add(piece);
      while (buffer.length >= chunkSize) {
        final full = buffer.takeBytes();
        yield Uint8List.sublistView(full, 0, chunkSize);
        if (full.length > chunkSize) {
          buffer.add(Uint8List.sublistView(full, chunkSize));
        }
      }
    }
    if (buffer.isNotEmpty) {
      yield buffer.takeBytes();
    }
  }
}
