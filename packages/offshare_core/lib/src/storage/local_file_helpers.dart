import 'dart:io';

import '../platform/network_platform.dart';

/// Bounded-memory local file reader (`128 KiB` default chunk size).
class DiskLocalFileSource implements LocalFileSource {
  const DiskLocalFileSource();

  @override
  Stream<List<int>> openChunkStream(
    String localSourceRef, {
    int chunkSize = 128 * 1024,
  }) async* {
    final file = File(localSourceRef);
    final raf = await file.open(mode: FileMode.read);
    try {
      while (true) {
        final chunk = await raf.read(chunkSize);
        if (chunk.isEmpty) break;
        yield chunk;
      }
    } finally {
      await raf.close();
    }
  }
}

/// Desktop / test SafeFileStore writing to `.offshare_tmp_<fileId>.part`
/// and atomically committing to a collision-safe target filename (`name (1).ext`).
class DirectorySafeFileStore implements SafeFileStore {
  DirectorySafeFileStore(this.destinationDirectory);

  final Directory destinationDirectory;

  @override
  Future<PendingFileHandle> openPending({
    required String fileId,
    required String originalFileName,
    required int expectedSize,
  }) async {
    if (!await destinationDirectory.exists()) {
      await destinationDirectory.create(recursive: true);
    }
    final sanitizedId = fileId.replaceAll(RegExp(r'[^a-zA-Z0-9_-]'), '_');
    final partFile = File(
      '${destinationDirectory.path}${Platform.pathSeparator}.offshare_tmp_$sanitizedId.part',
    );
    if (await partFile.exists()) {
      await partFile.delete();
    }
    final sink = partFile.openWrite(mode: FileMode.writeOnly);
    return _DesktopPendingFileHandle(
      destinationDirectory: destinationDirectory,
      partFile: partFile,
      sink: sink,
    );
  }

  /// Resolves a collision-safe file name (`report.pdf` -> `report (1).pdf`).
  static Future<File> resolveUniqueTargetFile(
    Directory dir,
    String desiredName,
  ) async {
    final cleanName = _sanitizeFileName(desiredName);
    final dotIdx = cleanName.lastIndexOf('.');
    final hasExt = dotIdx > 0;
    final stem = hasExt ? cleanName.substring(0, dotIdx) : cleanName;
    final ext = hasExt ? cleanName.substring(dotIdx) : '';

    var candidate = File('${dir.path}${Platform.pathSeparator}$cleanName');
    var suffix = 1;
    while (await candidate.exists()) {
      candidate = File(
        '${dir.path}${Platform.pathSeparator}$stem ($suffix)$ext',
      );
      suffix++;
    }
    return candidate;
  }

  static String _sanitizeFileName(String raw) {
    final base = raw.split(RegExp(r'[\\/]')).last.trim();
    final safe = base.replaceAll(RegExp(r'[<>:"|?*\x00-\x1F]'), '_');
    if (safe.isEmpty || safe == '.' || safe == '..') {
      return 'offshare_file';
    }
    return safe;
  }
}

class _DesktopPendingFileHandle implements PendingFileHandle {
  _DesktopPendingFileHandle({
    required this.destinationDirectory,
    required this.partFile,
    required this.sink,
  });

  final Directory destinationDirectory;
  final File partFile;
  final IOSink sink;
  bool _closed = false;

  @override
  Future<void> writeChunk(List<int> bytes) async {
    sink.add(bytes);
  }

  @override
  Future<String> commit({required String safeTargetName}) async {
    if (!_closed) {
      await sink.flush();
      await sink.close();
      _closed = true;
    }
    final targetFile = await DirectorySafeFileStore.resolveUniqueTargetFile(
      destinationDirectory,
      safeTargetName,
    );
    final moved = await partFile.rename(targetFile.path);
    return moved.path;
  }

  @override
  Future<void> abortAndDelete() async {
    if (!_closed) {
      await sink.close();
      _closed = true;
    }
    if (await partFile.exists()) {
      await partFile.delete();
    }
  }
}
