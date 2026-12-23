import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

/// Wire message opcodes for OffShare TLS 1.3 channel (port 53319).
enum FrameMessageType {
  pairReq(0x01),
  pairAck(0x02),
  queueUpdate(0x03),
  offerManifest(0x04),
  offerResponse(0x05),
  fileReq(0x06),
  fileChunk(0x07),
  fileEof(0x08),
  verifyAck(0x09),
  cancelJob(0x0A),
  leaveSession(0x0B),
  sessionEnd(0x0C);

  const FrameMessageType(this.opcode);
  final int opcode;

  static FrameMessageType? fromOpcode(int code) {
    for (final value in FrameMessageType.values) {
      if (value.opcode == code) return value;
    }
    return null;
  }
}

class ProtocolFrame {
  const ProtocolFrame(this.type, this.payload);

  final FrameMessageType type;
  final Uint8List payload;

  Map<String, dynamic> decodeJson() {
    final decoded = jsonDecode(utf8.decode(payload));
    if (decoded is! Map<String, dynamic>) {
      throw const FormatException('Expected JSON object payload');
    }
    return decoded;
  }
}

class FileChunkPayload {
  const FileChunkPayload({
    required this.fileId,
    required this.offset,
    required this.data,
  });

  final String fileId;
  final int offset;
  final Uint8List data;

  Uint8List encode() {
    final idBytes = utf8.encode(fileId);
    if (idBytes.length > 65535) {
      throw ArgumentError('fileId too long');
    }
    final out = Uint8List(2 + idBytes.length + 8 + data.length);
    final bd = ByteData.sublistView(out);
    bd.setUint16(0, idBytes.length, Endian.big);
    out.setRange(2, 2 + idBytes.length, idBytes);
    bd.setUint64(2 + idBytes.length, offset, Endian.big);
    out.setRange(10 + idBytes.length, out.length, data);
    return out;
  }

  static FileChunkPayload decode(Uint8List payload) {
    if (payload.length < 10) {
      throw const FormatException('FILE_CHUNK frame too short');
    }
    final bd = ByteData.sublistView(payload);
    final idLen = bd.getUint16(0, Endian.big);
    if (payload.length < 2 + idLen + 8) {
      throw const FormatException('FILE_CHUNK header truncated');
    }
    final fileId = utf8.decode(payload.sublist(2, 2 + idLen));
    final offset = bd.getUint64(2 + idLen, Endian.big);
    final data = Uint8List.sublistView(payload, 2 + idLen + 8);
    return FileChunkPayload(fileId: fileId, offset: offset, data: data);
  }
}

/// Encodes `[1-byte opcode][4-byte uint32 BE length][payload]`.
class FrameCodec {
  FrameCodec._();

  /// Caps max single frame payload at 1 MiB to guarantee bounded memory.
  static const int maxFramePayloadBytes = 1024 * 1024;

  static Uint8List encodeBytes(FrameMessageType type, Uint8List payload) {
    if (payload.length > maxFramePayloadBytes) {
      throw ArgumentError('Frame payload exceeds $maxFramePayloadBytes bytes');
    }
    final out = Uint8List(5 + payload.length);
    out[0] = type.opcode;
    ByteData.sublistView(out).setUint32(1, payload.length, Endian.big);
    out.setRange(5, out.length, payload);
    return out;
  }

  static Uint8List encodeJson(
    FrameMessageType type,
    Map<String, Object?> body,
  ) {
    final jsonBytes = Uint8List.fromList(utf8.encode(jsonEncode(body)));
    return encodeBytes(type, jsonBytes);
  }

  static Uint8List encodeChunk(FileChunkPayload chunk) {
    return encodeBytes(FrameMessageType.fileChunk, chunk.encode());
  }
}

/// Incremental TCP/TLS byte-stream parser emitting validated [ProtocolFrame]s.
class FrameStreamReader {
  FrameStreamReader(Stream<Uint8List> source) {
    _sub = source.listen(
      _onData,
      onError: _controller.addError,
      onDone: _onDone,
      cancelOnError: false,
    );
  }

  final _controller = StreamController<ProtocolFrame>();
  final BytesBuilder _buffer = BytesBuilder(copy: false);
  late final StreamSubscription<Uint8List> _sub;
  bool _closed = false;

  Stream<ProtocolFrame> get frames => _controller.stream;

  void _onData(Uint8List chunk) {
    if (_closed) return;
    _buffer.add(chunk);
    final data = _buffer.toBytes();
    var cursor = 0;

    while (data.length - cursor >= 5) {
      final opcode = data[cursor];
      final length = ByteData.sublistView(data, cursor + 1, cursor + 5)
          .getUint32(0, Endian.big);

      if (length > FrameCodec.maxFramePayloadBytes) {
        _controller.addError(
          FormatException('Incoming frame length $length exceeds limit'),
        );
        unawaited(close());
        return;
      }

      if (data.length - cursor < 5 + length) {
        break;
      }

      final type = FrameMessageType.fromOpcode(opcode);
      if (type == null) {
        _controller.addError(FormatException('Unknown frame opcode: $opcode'));
        unawaited(close());
        return;
      }

      final payload = Uint8List.fromList(
        data.sublist(cursor + 5, cursor + 5 + length),
      );
      _controller.add(ProtocolFrame(type, payload));
      cursor += 5 + length;
    }

    _buffer.clear();
    if (cursor < data.length) {
      _buffer.add(Uint8List.sublistView(data, cursor));
    }
  }

  void _onDone() {
    if (!_closed) {
      _closed = true;
      unawaited(_controller.close());
    }
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    await _sub.cancel();
    await _controller.close();
  }
}
