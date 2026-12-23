import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import '../protocol/frame_codec.dart';

class TransferCancelledException implements Exception {
  TransferCancelledException(this.reason);
  final String reason;
  @override
  String toString() => 'TransferCancelledException: $reason';
}

class SessionClosedException implements Exception {
  SessionClosedException(this.reason);
  final String reason;
  @override
  String toString() => 'SessionClosedException: $reason';
}

/// Serialized writer + buffered frame reader over a single TLS 1.3 socket.
class PeerChannel {
  PeerChannel(this.socket) : _reader = FrameStreamReader(socket) {
    _iterator = StreamIterator<ProtocolFrame>(_reader.frames);
  }

  final SecureSocket socket;
  final FrameStreamReader _reader;
  late final StreamIterator<ProtocolFrame> _iterator;

  Future<void> _writeChain = Future<void>.value();
  bool _closed = false;

  bool get isClosed => _closed;

  Future<void> sendFrame(Uint8List frameBytes) {
    if (_closed) return Future<void>.value();
    _writeChain = _writeChain.then((_) async {
      if (_closed) return;
      socket.add(frameBytes);
      await socket.flush();
    });
    return _writeChain;
  }

  Future<void> sendJson(FrameMessageType type, Map<String, Object?> body) {
    return sendFrame(FrameCodec.encodeJson(type, body));
  }

  /// Reads the next frame with an optional timeout. Returns null on clean EOF.
  Future<ProtocolFrame?> nextFrame({Duration? timeout}) async {
    if (_closed) return null;
    final hasNextFuture = _iterator.moveNext();
    final hasNext = timeout != null
        ? await hasNextFuture.timeout(
            timeout,
            onTimeout: () => throw TimeoutException('Timed out waiting for frame'),
          )
        : await hasNextFuture;
    if (!hasNext) return null;
    return _iterator.current;
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    await _iterator.cancel();
    await _reader.close();
    await socket.close();
  }
}
