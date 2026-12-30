import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../audio/recording_highlights.dart';
import '../crypto/device_crypto.dart';
import '../protocol/commands.dart';
import '../protocol/frame.dart';
import '../protocol/models.dart';
import 'transfer_spool.dart';

class BleFilePullCancelled implements Exception {
  const BleFilePullCancelled();
}

/// Pull one offline recording over BLE (0x1A/0x07 head → 0x08 slices → 0x0A done).
///
/// Streams slices to a disk-backed [TransferSpool] so partial downloads survive
/// disconnects/cancellations and resume using `offset = contiguousSlices * 166`.
/// Slices are accepted ONLY after a valid matching `1A/07` head unlocks the
/// per-file decryption key, so leftover slices from an earlier cancelled pull
/// or undecryptable ciphertext can never corrupt the recording.
class BleFilePull {
  BleFilePull({
    required this.packets,
    required this.write,
    required this.crypto,
    this.onTransferActiveChanged,
  });

  final Stream<DecodedPacket> packets;
  final Future<void> Function(List<int> frame) write;
  final DeviceCrypto crypto;
  final void Function(bool active)? onTransferActiveChanged;

  bool _cancelled = false;
  Completer<void>? _cancelCompleter;

  /// True only when the most recent transfer ended early (cancelled, timeout,
  /// error, or mismatch) while the recorder may still be streaming slices.
  /// Cleared to `false` whenever a transfer completes cleanly.
  bool lastAttemptMayStillBeStreaming = false;

  void cancel() {
    _cancelled = true;
    final completer = _cancelCompleter;
    if (completer != null && !completer.isCompleted) completer.complete();
  }

  void _log(String m) => debugPrint('[BlePull] $m');

  Future<String> pullFile(
    OfflineFileEntry file, {
    // Maximum time without a file packet, not a cap on total transfer time.
    Duration timeout = const Duration(seconds: 90),
    void Function(int received, int expected)? onProgress,
    bool fallbackToStartOnResumeMismatch = true,
  }) async {
    _cancelled = false;
    _cancelCompleter = Completer<void>();

    final dir = await _exportDir();
    final path = p.join(dir.path, '${file.fileId}.opus');
    final spool = await TransferSpool.open(path, keepExisting: true);
    final fileIdStr = '${file.fileId}';

    onTransferActiveChanged?.call(true);
    try {
      final listFrames = file.frameCount;
      final plan = TransferSpool.nextResumePlan(
        contiguous: spool.contiguousCount(from: 0),
        expectedFrames: listFrames,
      );
      if (plan.fromSeq > 0) {
        _log(
          'resuming file ${file.fileId} from seq=${plan.fromSeq} '
          '(offset=${plan.offset}, spooled=${spool.count})',
        );
      }

      var attempt = await _runAttempt(
        file: file,
        spool: spool,
        offset: plan.offset,
        fromSeq: plan.fromSeq,
        strictStart: false,
        timeout: timeout,
        onProgress: onProgress,
      );

      if (attempt.resumeMismatch &&
          plan.fromSeq > 0 &&
          fallbackToStartOnResumeMismatch &&
          !_cancelled) {
        _log(
          'resume mismatch for ${file.fileId}: expected seq=${plan.fromSeq}, '
          'got ${attempt.firstSliceSeq}; retrying from offset 0',
        );
        crypto.clearFile(fileIdStr);
        attempt = await _runAttempt(
          file: file,
          spool: spool,
          offset: 0,
          fromSeq: 0,
          strictStart: true,
          timeout: timeout,
          onProgress: onProgress,
        );
      }

      if (_cancelled) {
        await spool.close();
        throw const BleFilePullCancelled();
      }
      _throwIfMismatchedHead(attempt.mismatchedHeadId, file.fileId);
      if (attempt.refusedUnbound) {
        await spool.close();
        throw StateError('设备未绑定密钥（0xFE），请先绑定密钥后重试');
      }
      if (attempt.refusedUnauthorized) {
        await spool.close();
        throw StateError('设备拒绝了文件传输请求（0xFF），请先完成 0B/8B 认证');
      }
      if (attempt.headErrorCode != null && attempt.headErrorCode != 0) {
        await spool.close();
        throw StateError(
          '设备拒绝传输文件 ${file.fileId}（err=${attempt.headErrorCode}）',
        );
      }
      if (attempt.decryptFailed) {
        if (spool.count == 0) {
          await spool.remove();
        } else {
          await spool.close();
        }
        throw StateError('无法解密文件 ${file.fileId} 的密钥，请重新连接设备后重试');
      }
      if (attempt.resumeMismatch) {
        await spool.close();
        throw StateError(
          '断点续传首片序号不匹配（期望 ${attempt.fromSeq}，收到 ${attempt.firstSliceSeq}）',
        );
      }

      final verdict = spool.evaluate(
        listFrames: listFrames,
        headSize: attempt.headSize,
        gotDone: attempt.gotDone,
        decrypted: attempt.decryptOn,
        resumedFrom: attempt.fromSeq,
      );
      if (verdict.kind == TransferVerdictKind.rejected) {
        await spool.remove();
        throw StateError(verdict.reason);
      }
      if (!verdict.isUsable) {
        await spool.close();
        if (spool.count == 0) {
          throw StateError(
            'No audio data received for ${file.fileId}. '
            'Keep BLE connected and try again.',
          );
        }
        throw StateError(
          'Incomplete BLE export: ${spool.count * 160}/${verdict.expectedFrames * 160} bytes '
          '(${verdict.reason})',
        );
      }

      final finalized = await spool.finalizeToOpus(
        path,
        firstSeq: verdict.firstSeq,
        expectedFrames: verdict.expectedFrames,
      );
      crypto.clearFile(fileIdStr);
      lastAttemptMayStillBeStreaming = false;

      await saveRecordingHighlights(
        path,
        file.fileId,
        finalized.highlightOffsetsMs,
      );
      _log(
        'saved $path (${finalized.frames * 160} bytes, '
        'filled=${finalized.filled}, decrypt=${attempt.decryptOn})',
      );
      return path;
    } catch (e) {
      await spool.close();
      crypto.clearFile(fileIdStr);
      rethrow;
    } finally {
      onTransferActiveChanged?.call(false);
      _cancelCompleter = null;
    }
  }

  Future<_PullAttemptResult> _runAttempt({
    required OfflineFileEntry file,
    required TransferSpool spool,
    required int offset,
    required int fromSeq,
    required bool strictStart,
    required Duration timeout,
    void Function(int received, int expected)? onProgress,
  }) async {
    final fileIdStr = '${file.fileId}';
    final listFrames = file.frameCount;
    var expectedFrames = listFrames;
    var headReceived = false;
    var decryptOn = false;
    var decryptFailed = false;
    int? headSize;
    int? headErrorCode;
    int? mismatchedHeadId;
    var refusedUnauthorized = false;
    var refusedUnbound = false;
    int? firstSliceSeq;
    var resumeMismatch = false;
    var receivedAnySlice = false;

    final head = Completer<void>();
    final done = Completer<void>();
    final inactivity = Stopwatch()..start();

    final sub = packets.listen((pkt) {
      if (pkt.cmdType != RxCmd.transportType &&
          pkt.cmdType != RxCmd.transportTypeAlt) {
        return;
      }
      if (mismatchedHeadId != null ||
          refusedUnauthorized ||
          refusedUnbound ||
          decryptFailed ||
          (headErrorCode != null && headErrorCode != 0) ||
          resumeMismatch) {
        return;
      }
      if (pkt.cmdId == RxCmd.fileHeadId) {
        inactivity.reset();
        if (pkt.isRejected) {
          if (pkt.isUnbound) {
            refusedUnbound = true;
          } else {
            refusedUnauthorized = true;
          }
          if (!head.isCompleted) head.complete();
          return;
        }
        final secret = AudioFileSecretKey.parseFrame(pkt.raw);
        if (secret == null) {
          decryptFailed = true;
          _log('head too short for file keys (${pkt.raw.length}B)');
          if (!head.isCompleted) head.complete();
          return;
        }
        if (secret.fileId != file.fileId) {
          // The device can answer with another file's head (for example while
          // a recording is active). Its key and slices do not belong here.
          mismatchedHeadId = secret.fileId;
          _log('head id=${secret.fileId} does not match ${file.fileId}');
          if (!head.isCompleted) head.complete();
          return;
        }
        if (secret.errorCode != 0) {
          // Device reported error (e.g. err=4 busy sending a previous file).
          // Never install a decryptor or write slices from this attempt.
          headErrorCode = secret.errorCode;
          _log('head error=${secret.errorCode} for ${file.fileId}');
          if (!head.isCompleted) head.complete();
          return;
        }
        if (secret.fileSize > 0) {
          headSize = secret.fileSize;
          expectedFrames = TransferSpool.headFramesForResume(
            secret.fileSize,
            fromSeq: fromSeq,
            listFrames: listFrames,
          );
        }
        // Fresh file key on each 1A/07 request; replace any stale decryptor.
        crypto.clearFile(fileIdStr);
        decryptOn = crypto.initFileDecrypt(
          fileId: fileIdStr,
          encryptedFileKey: secret.encryptedFileKey,
          sessionNonce: secret.sessionNonce,
          nonce: secret.nonce,
        );
        if (!decryptOn) {
          decryptFailed = true;
          _log('failed to unwrap file key for ${secret.fileId}');
        } else {
          headReceived = true;
          _log(
            'head id=${secret.fileId} expectedFrames=$expectedFrames '
            'decrypt=$decryptOn',
          );
        }
        if (!head.isCompleted) head.complete();
        return;
      }
      if (pkt.cmdId == RxCmd.fileSliceId ||
          pkt.cmdId == RxCmd.fileSliceMarkId) {
        receivedAnySlice = true;
        // Drop slices arriving before a valid matching head has unlocked the
        // file key — these belong to an earlier cancelled transfer or cannot
        // be decrypted and would otherwise poison the spool.
        if (!headReceived || !decryptOn) return;
        inactivity.reset();
        final expectFirst = firstSliceSeq == null
            ? (fromSeq > 0 ? fromSeq : (strictStart ? 0 : null))
            : null;
        final mismatch = _ingestSlices(
          pkt.raw,
          spool: spool,
          fileId: fileIdStr,
          expectFirstSeq: expectFirst,
          onFirstSliceSeq: (seq) => firstSliceSeq ??= seq,
        );
        if (mismatch) {
          resumeMismatch = true;
          return;
        }
        onProgress?.call(
          spool.count * OfflineFileEntry.payloadBytesPerFrame,
          expectedFrames * OfflineFileEntry.payloadBytesPerFrame,
        );
        return;
      }
      if (pkt.cmdId == RxCmd.fileDoneId) {
        if (!headReceived) return;
        if (pkt.payload.length >= 9) {
          final doneId = readU32Le(pkt.payload, 5);
          if (doneId != 0 && doneId != file.fileId) return;
        }
        inactivity.reset();
        if (!done.isCompleted) done.complete();
      }
    });

    try {
      await write(
        DeviceCommands.startTransportAudioFile(
          fileId: file.fileId,
          alreadyTransferred: offset,
          realtimeFlag: 0,
        ),
      );
      _log('requested file ${file.fileId} offset=$offset');

      try {
        await Future.any([
          head.future,
          _cancelCompleter!.future,
        ]).timeout(const Duration(seconds: 15));
      } on TimeoutException {
        _log('no file head yet — waiting for slices');
      }

      while (!_cancelled && inactivity.elapsed < timeout) {
        if (mismatchedHeadId != null ||
            refusedUnauthorized ||
            refusedUnbound ||
            decryptFailed ||
            (headErrorCode != null && headErrorCode != 0) ||
            resumeMismatch) {
          break;
        }
        if (done.isCompleted) break;
        if (headReceived &&
            expectedFrames > 0 &&
            spool.count >= expectedFrames) {
          break;
        }
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }

      final completedCleanly =
          !_cancelled &&
          mismatchedHeadId == null &&
          !refusedUnauthorized &&
          !refusedUnbound &&
          !decryptFailed &&
          (headErrorCode == null || headErrorCode == 0) &&
          !resumeMismatch &&
          (done.isCompleted ||
              (headReceived &&
                  expectedFrames > 0 &&
                  spool.count >= expectedFrames));
      lastAttemptMayStillBeStreaming =
          !completedCleanly && (receivedAnySlice || headReceived);

      return _PullAttemptResult(
        fromSeq: fromSeq,
        headSize: headSize,
        headErrorCode: headErrorCode,
        mismatchedHeadId: mismatchedHeadId,
        refusedUnauthorized: refusedUnauthorized,
        refusedUnbound: refusedUnbound,
        decryptOn: decryptOn,
        decryptFailed: decryptFailed,
        gotDone: done.isCompleted,
        firstSliceSeq: firstSliceSeq,
        resumeMismatch: resumeMismatch,
      );
    } finally {
      await sub.cancel();
    }
  }

  static void _throwIfMismatchedHead(int? headId, int requestedId) {
    if (headId == null) return;
    throw StateError(
      '设备返回了其他文件 ($headId) 的数据，而不是 $requestedId。'
      '请在录音结束后重试。',
    );
  }

  /// Returns `true` if a resume-sequence mismatch was detected.
  bool _ingestSlices(
    Uint8List frame, {
    required TransferSpool spool,
    required String fileId,
    required int? expectFirstSeq,
    required void Function(int seq) onFirstSliceSeq,
  }) {
    final slices = parseAudioSlices(frame);
    var checkedFirst = false;
    for (final slice in slices) {
      if (!checkedFirst) {
        checkedFirst = true;
        onFirstSliceSeq(slice.seq);
        if (expectFirstSeq != null &&
            slice.seq != expectFirstSeq &&
            slice.seq != 0) {
          return true;
        }
      }
      final plain = crypto.decryptChunk(
        fileId: fileId,
        sequence: slice.seq,
        data: slice.data,
      );
      if (plain == null) continue;
      spool.put(slice.seq, plain, flags: slice.flags);
    }
    return false;
  }

  Future<Directory> _exportDir() async {
    Directory base;
    try {
      base = await getApplicationDocumentsDirectory();
    } catch (_) {
      base = Directory.systemTemp;
    }
    final dir = Directory(p.join(base.path, 'AnkerRecorder', 'exports'));
    if (!await dir.exists()) await dir.create(recursive: true);
    return dir;
  }
}

class _PullAttemptResult {
  const _PullAttemptResult({
    required this.fromSeq,
    required this.headSize,
    required this.headErrorCode,
    required this.mismatchedHeadId,
    required this.refusedUnauthorized,
    required this.refusedUnbound,
    required this.decryptOn,
    required this.decryptFailed,
    required this.gotDone,
    required this.firstSliceSeq,
    required this.resumeMismatch,
  });

  final int fromSeq;
  final int? headSize;
  final int? headErrorCode;
  final int? mismatchedHeadId;
  final bool refusedUnauthorized;
  final bool refusedUnbound;
  final bool decryptOn;
  final bool decryptFailed;
  final bool gotDone;
  final int? firstSliceSeq;
  final bool resumeMismatch;
}
