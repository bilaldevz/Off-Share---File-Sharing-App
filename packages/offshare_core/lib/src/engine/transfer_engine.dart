import 'dart:async';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;

import '../models/session_models.dart';
import '../platform/network_platform.dart';
import '../protocol/frame_codec.dart';
import '../protocol/peer_channel.dart';

class _DigestCaptureSink implements Sink<crypto.Digest> {
  crypto.Digest? value;

  @override
  void add(crypto.Digest data) {
    value = data;
  }

  @override
  void close() {}
}

/// Executes bounded-memory chunked file streaming and SHA-256 verification
/// for one active TransferJob at a time (SRS §4.3.1 / §4.4.3 / PER-01..05).
class TransferEngine {
  TransferEngine({
    this.chunkSizeBytes = 128 * 1024,
    this.offerTimeout = const Duration(seconds: 60),
  });

  final int chunkSizeBytes;
  final Duration offerTimeout;

  /// Runs the Sender side of one active [TransferJob] over [channel].
  Future<ReceiverStatus> serveJob({
    required SharingSession session,
    required TransferJob job,
    required PeerChannel channel,
    required LocalFileSource fileSource,
    required bool Function() isCancelled,
    void Function(SessionState newState)? onSessionStateChange,
    void Function(TransferProgress progress)? onProgress,
  }) async {
    final totalBatchBytes = session.totalBatchBytes;
    var batchBytesSent = 0;

    // 1. Send OFFER_MANIFEST
    onSessionStateChange?.call(SessionState.awaitingAcceptance);
    job.status = ReceiverStatus.awaitingAcceptance;
    await channel.sendJson(FrameMessageType.offerManifest, {
      'jobId': job.jobId,
      'senderName': session.hostName,
      'files': session.files.map((f) => f.toWireJson()).toList(),
    });

    // 2. Await OFFER_RESPONSE (or cancel / timeout / leave)
    ProtocolFrame? respFrame;
    try {
      while (true) {
        if (isCancelled()) {
          await channel.sendJson(FrameMessageType.cancelJob, {
            'jobId': job.jobId,
            'reason': 'Sender cancelled transfer',
          });
          return ReceiverStatus.cancelled;
        }
        respFrame = await channel.nextFrame(timeout: offerTimeout);
        if (respFrame == null) return ReceiverStatus.left;
        if (respFrame.type == FrameMessageType.leaveSession) {
          return ReceiverStatus.left;
        }
        if (respFrame.type == FrameMessageType.cancelJob) {
          return ReceiverStatus.cancelled;
        }
        if (respFrame.type == FrameMessageType.offerResponse) {
          break;
        }
      }
    } on TimeoutException {
      await channel.sendJson(FrameMessageType.cancelJob, {
        'jobId': job.jobId,
        'reason': 'Offer response timed out',
      });
      return ReceiverStatus.timedOut;
    }

    final offerJson = respFrame.decodeJson();
    if (offerJson['jobId'] != job.jobId || offerJson['accepted'] != true) {
      return ReceiverStatus.declined;
    }

    // 3. Stream each offered file sequentially upon FILE_REQ
    final startedAt = DateTime.now().toUtc();
    for (var i = 0; i < session.files.length; i++) {
      final file = session.files[i];
      job.fileIndex = i;
      final result = FileResult(
        resultId: '${job.jobId}_${file.fileId}',
        jobId: job.jobId,
        fileId: file.fileId,
        status: FileTransferStatus.pending,
      );
      job.results[file.fileId] = result;

      // Wait for FILE_REQ
      ProtocolFrame? reqFrame;
      while (true) {
        if (isCancelled()) {
          await channel.sendJson(FrameMessageType.cancelJob, {
            'jobId': job.jobId,
            'reason': 'Cancelled by sender',
          });
          result.status = FileTransferStatus.cancelled;
          return ReceiverStatus.cancelled;
        }
        reqFrame = await channel.nextFrame(timeout: const Duration(seconds: 30));
        if (reqFrame == null) {
          result.status = FileTransferStatus.failed;
          return ReceiverStatus.left;
        }
        if (reqFrame.type == FrameMessageType.leaveSession) {
          result.status = FileTransferStatus.cancelled;
          return ReceiverStatus.left;
        }
        if (reqFrame.type == FrameMessageType.cancelJob) {
          result.status = FileTransferStatus.cancelled;
          return ReceiverStatus.cancelled;
        }
        if (reqFrame.type == FrameMessageType.fileReq) {
          final reqJson = reqFrame.decodeJson();
          if (reqJson['fileId'] == file.fileId) break;
        }
      }

      onSessionStateChange?.call(SessionState.transferring);
      job.status = ReceiverStatus.transferring;
      result.status = FileTransferStatus.streaming;

      final sourceRef = file.localSourceRef;
      if (sourceRef == null) {
        result.status = FileTransferStatus.failed;
        result.errorMessage = 'Missing local source file reference';
        return ReceiverStatus.failed;
      }

      final digestSink = _DigestCaptureSink();
      final shaInput = file.sha256 == null
          ? crypto.sha256.startChunkedConversion(digestSink)
          : null;

      var offset = 0;
      var lastEmit = DateTime.now();

      try {
        await for (final chunk in fileSource.openChunkStream(
          sourceRef,
          chunkSize: chunkSizeBytes,
        )) {
          if (isCancelled()) {
            shaInput?.close();
            await channel.sendJson(FrameMessageType.cancelJob, {
              'jobId': job.jobId,
              'reason': 'Cancelled by sender',
            });
            result.status = FileTransferStatus.cancelled;
            return ReceiverStatus.cancelled;
          }

          final chunkBytes = chunk is Uint8List
              ? chunk
              : Uint8List.fromList(chunk);
          shaInput?.add(chunkBytes);

          await channel.sendFrame(
            FrameCodec.encodeChunk(
              FileChunkPayload(
                fileId: file.fileId,
                offset: offset,
                data: chunkBytes,
              ),
            ),
          );

          offset += chunkBytes.length;
          batchBytesSent += chunkBytes.length;
          result.bytesTransferred = offset;

          final now = DateTime.now();
          if (now.difference(lastEmit).inMilliseconds >= 100 ||
              offset >= file.sizeBytes) {
            lastEmit = now;
            final elapsedSec =
                now.difference(startedAt).inMilliseconds / 1000.0;
            final speed = elapsedSec > 0 ? batchBytesSent / elapsedSec : 0.0;
            final remainingBytes = totalBatchBytes - batchBytesSent;
            final eta = speed > 1 ? (remainingBytes / speed).ceil() : null;
            onProgress?.call(
              TransferProgress(
                jobId: job.jobId,
                fileId: file.fileId,
                fileName: file.name,
                fileIndex: i,
                totalFiles: session.files.length,
                bytesTransferred: offset,
                totalBytes: file.sizeBytes,
                batchBytesTransferred: batchBytesSent,
                batchTotalBytes: totalBatchBytes,
                speedBytesPerSec: speed,
                etaSeconds: eta,
                phase: FileTransferStatus.streaming,
              ),
            );
          }
        }
      } catch (e) {
        shaInput?.close();
        result.status = FileTransferStatus.failed;
        result.errorMessage = 'Read or network failure: $e';
        return ReceiverStatus.failed;
      }

      if (shaInput != null) {
        shaInput.close();
        file.sha256 = digestSink.value!.toString();
      }

      // 4. Send FILE_EOF with finalized expectedSha256 and enter Verifying
      onSessionStateChange?.call(SessionState.verifying);
      job.status = ReceiverStatus.verifying;
      result.status = FileTransferStatus.verifying;

      await channel.sendJson(FrameMessageType.fileEof, {
        'jobId': job.jobId,
        'fileId': file.fileId,
        'expectedSize': offset,
        'expectedSha256': file.sha256,
      });

      // 5. Wait for receiver VERIFY_ACK (must confirm before sender marks success)
      ProtocolFrame? ackFrame;
      while (true) {
        ackFrame = await channel.nextFrame(timeout: const Duration(seconds: 60));
        if (ackFrame == null) {
          result.status = FileTransferStatus.failed;
          return ReceiverStatus.left;
        }
        if (ackFrame.type == FrameMessageType.cancelJob) {
          result.status = FileTransferStatus.cancelled;
          return ReceiverStatus.cancelled;
        }
        if (ackFrame.type == FrameMessageType.leaveSession) {
          result.status = FileTransferStatus.cancelled;
          return ReceiverStatus.left;
        }
        if (ackFrame.type == FrameMessageType.verifyAck) {
          break;
        }
      }

      final ackJson = ackFrame.decodeJson();
      final verified = ackJson['verified'] == true;
      if (!verified) {
        result.status = FileTransferStatus.failed;
        result.errorMessage =
            (ackJson['reason'] as String?) ?? 'Receiver verification failed';
        return ReceiverStatus.failed;
      }

      result.status = FileTransferStatus.verified;
      result.actualHash = file.sha256;
    }

    return ReceiverStatus.completed;
  }

  /// Runs the Receiver side after offer acceptance, returning per-file results.
  Future<List<FileResult>> receiveFiles({
    required String jobId,
    required List<FileEntry> files,
    required PeerChannel channel,
    required SafeFileStore fileStore,
    required bool Function() isCancelled,
    void Function(TransferProgress progress)? onProgress,
  }) async {
    final results = <FileResult>[];
    final totalBatchBytes = files.fold<int>(0, (s, f) => s + f.sizeBytes);
    var batchReceived = 0;
    final startedAt = DateTime.now();

    for (var i = 0; i < files.length; i++) {
      final file = files[i];
      final result = FileResult(
        resultId: '${jobId}_${file.fileId}',
        jobId: jobId,
        fileId: file.fileId,
        status: FileTransferStatus.streaming,
      );
      results.add(result);

      PendingFileHandle? pendingHandle;
      var committed = false;

      try {
        pendingHandle = await fileStore.openPending(
          fileId: file.fileId,
          originalFileName: file.name,
          expectedSize: file.sizeBytes,
        );

        await channel.sendJson(FrameMessageType.fileReq, {
          'jobId': jobId,
          'fileId': file.fileId,
        });

        final digestSink = _DigestCaptureSink();
        final shaInput = crypto.sha256.startChunkedConversion(digestSink);
        var receivedBytes = 0;
        var lastEmit = DateTime.now();
        String? expectedSha256;
        int? expectedSize;

        while (true) {
          if (isCancelled()) {
            await channel.sendJson(FrameMessageType.cancelJob, {
              'jobId': jobId,
              'reason': 'Cancelled by receiver',
            });
            throw TransferCancelledException('Transfer cancelled');
          }

          final frame = await channel.nextFrame(
            timeout: const Duration(seconds: 60),
          );
          if (frame == null) {
            throw SessionClosedException('Connection lost during transfer');
          }

          if (frame.type == FrameMessageType.cancelJob) {
            final reason = (frame.decodeJson()['reason'] as String?) ??
                'Sender cancelled transfer';
            throw TransferCancelledException(reason);
          }

          if (frame.type == FrameMessageType.sessionEnd) {
            throw SessionClosedException('Sender ended the session');
          }

          if (frame.type == FrameMessageType.fileChunk) {
            final chunk = FileChunkPayload.decode(frame.payload);
            if (chunk.fileId != file.fileId) {
              throw FormatException(
                'Unexpected chunk fileId ${chunk.fileId}, expected ${file.fileId}',
              );
            }
            if (chunk.offset != receivedBytes) {
              throw FormatException(
                'Out-of-order chunk offset ${chunk.offset} != $receivedBytes',
              );
            }
            shaInput.add(chunk.data);
            await pendingHandle.writeChunk(chunk.data);
            receivedBytes += chunk.data.length;
            batchReceived += chunk.data.length;
            result.bytesTransferred = receivedBytes;

            final now = DateTime.now();
            if (now.difference(lastEmit).inMilliseconds >= 100 ||
                receivedBytes >= file.sizeBytes) {
              lastEmit = now;
              final elapsedSec =
                  now.difference(startedAt).inMilliseconds / 1000.0;
              final speed = elapsedSec > 0 ? batchReceived / elapsedSec : 0.0;
              final remaining = totalBatchBytes - batchReceived;
              final eta = speed > 1 ? (remaining / speed).ceil() : null;
              onProgress?.call(
                TransferProgress(
                  jobId: jobId,
                  fileId: file.fileId,
                  fileName: file.name,
                  fileIndex: i,
                  totalFiles: files.length,
                  bytesTransferred: receivedBytes,
                  totalBytes: file.sizeBytes,
                  batchBytesTransferred: batchReceived,
                  batchTotalBytes: totalBatchBytes,
                  speedBytesPerSec: speed,
                  etaSeconds: eta,
                  phase: FileTransferStatus.streaming,
                ),
              );
            }
          } else if (frame.type == FrameMessageType.fileEof) {
            final eofJson = frame.decodeJson();
            expectedSize = (eofJson['expectedSize'] as num).toInt();
            expectedSha256 = (eofJson['expectedSha256'] as String?)?.toLowerCase();
            break;
          }
        }

        shaInput.close();
        final actualHash = digestSink.value!.toString().toLowerCase();
        result.actualHash = actualHash;

        onProgress?.call(
          TransferProgress(
            jobId: jobId,
            fileId: file.fileId,
            fileName: file.name,
            fileIndex: i,
            totalFiles: files.length,
            bytesTransferred: receivedBytes,
            totalBytes: file.sizeBytes,
            batchBytesTransferred: batchReceived,
            batchTotalBytes: totalBatchBytes,
            speedBytesPerSec: 0,
            etaSeconds: 0,
            phase: FileTransferStatus.verifying,
          ),
        );

        final sizeMatches =
            receivedBytes == file.sizeBytes && receivedBytes == expectedSize;
        final hashMatches =
            expectedSha256 != null && actualHash == expectedSha256;

        if (!sizeMatches || !hashMatches) {
          await pendingHandle.abortAndDelete();
          const msg =
              'File verification failed (data changed in transit). Incomplete file removed — please retry from the beginning.';
          result.status = FileTransferStatus.failed;
          result.errorMessage = msg;
          await channel.sendJson(FrameMessageType.verifyAck, {
            'jobId': jobId,
            'fileId': file.fileId,
            'verified': false,
            'reason': msg,
          });
          break;
        }

        final savedPath = await pendingHandle.commit(safeTargetName: file.name);
        committed = true;
        result.savedPath = savedPath;
        result.status = FileTransferStatus.verified;

        await channel.sendJson(FrameMessageType.verifyAck, {
          'jobId': jobId,
          'fileId': file.fileId,
          'verified': true,
        });

        onProgress?.call(
          TransferProgress(
            jobId: jobId,
            fileId: file.fileId,
            fileName: file.name,
            fileIndex: i,
            totalFiles: files.length,
            bytesTransferred: receivedBytes,
            totalBytes: file.sizeBytes,
            batchBytesTransferred: batchReceived,
            batchTotalBytes: totalBatchBytes,
            speedBytesPerSec: 0,
            etaSeconds: 0,
            phase: FileTransferStatus.verified,
          ),
        );
      } on TransferCancelledException catch (e) {
        if (!committed) await pendingHandle?.abortAndDelete();
        result.status = FileTransferStatus.cancelled;
        result.errorMessage = e.reason;
        break;
      } catch (e) {
        if (!committed) await pendingHandle?.abortAndDelete();
        result.status = FileTransferStatus.failed;
        result.errorMessage = 'Transfer interrupted ($e). Incomplete file removed.';
        try {
          await channel.sendJson(FrameMessageType.verifyAck, {
            'jobId': jobId,
            'fileId': file.fileId,
            'verified': false,
            'reason': result.errorMessage,
          });
        } catch (_) {}
        break;
      }
    }

    return results;
  }
}
