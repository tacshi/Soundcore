import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import '../protocol/frame.dart';
import '../protocol/models.dart';

/// Outcome of validating a spooled BLE or Wi-Fi transfer before finalizing.
enum TransferVerdictKind { complete, completeWithGaps, incomplete, rejected }

class TransferVerdict {
  const TransferVerdict({
    required this.kind,
    required this.expectedFrames,
    required this.firstSeq,
    this.missing = 0,
    this.reason = '',
  });

  final TransferVerdictKind kind;
  final int expectedFrames;
  final int firstSeq;
  final int missing;
  final String reason;

  bool get isUsable =>
      kind == TransferVerdictKind.complete ||
      kind == TransferVerdictKind.completeWithGaps;
}

/// Decision for waiting until a cancelled D3200 transfer stops streaming.
///
/// The D3200 has no "stop transfer" command: once `1A/07` starts, the recorder
/// keeps sending slices until EOF even after the host stops listening.
enum StreamQuietStep { proceed, wait, relink, giveUp }

class StreamQuietPolicy {
  StreamQuietPolicy._();

  /// Consecutive silence required before sending the next transfer or SoftAP command.
  static const quietWindow = Duration(seconds: 3);

  /// If stray slices keep arriving this long, disconnect/reconnect BLE once.
  static const relinkAfter = Duration(seconds: 8);

  /// Upper bound before giving up on waiting in the current sync cycle.
  static const maxWait = Duration(minutes: 20);

  /// Minimum interval between stream-silencing BLE relinks.
  static const relinkCooldown = Duration(minutes: 5);

  static StreamQuietStep next({
    required Duration? sinceLastStray,
    required Duration listened,
    required Duration? sinceRelink,
    Duration quietWindow = quietWindow,
    Duration relinkAfter = relinkAfter,
    Duration maxWait = maxWait,
    Duration relinkCooldown = relinkCooldown,
  }) {
    final quietFor = sinceLastStray == null
        ? listened
        : (sinceLastStray < listened ? sinceLastStray : listened);
    if (quietFor >= quietWindow) return StreamQuietStep.proceed;
    if (listened >= maxWait) return StreamQuietStep.giveUp;
    final streaming = sinceLastStray != null && sinceLastStray < quietWindow;
    final relinkedRecently =
        sinceRelink != null && sinceRelink < relinkCooldown;
    if (streaming && listened >= relinkAfter && !relinkedRecently) {
      return StreamQuietStep.relink;
    }
    return StreamQuietStep.wait;
  }
}

/// Disk-backed slice spool shared by BLE and Wi-Fi transfers.
///
/// Each 164-byte record on disk is `[seq u32 LE][160-byte Opus frame]`.
/// Hardware double-tap marks (`SliceFlags.mark`) are persisted alongside in
/// `<part>.marks` so resumed and repeated attempts never lose or duplicate
/// marks or slices.
class TransferSpool {
  TransferSpool._(
    this._handle, {
    required this.partFile,
    required this.marksFile,
  });

  static const int frameSize = 160;
  static const int recordSize = 4 + frameSize;
  static const int _flushThresholdBytes = 64 * 1024;
  static const double minTocConsistency = 0.8;

  final File partFile;
  final File marksFile;

  RandomAccessFile? _handle;
  final _writeBuffer = BytesBuilder(copy: false);
  final Set<int> _receivedSeqs = {};
  final Set<int> _markSeqs = {};
  final List<int> _tocCounts = List<int>.filled(256, 0);

  int? _minSeq;
  int? _maxSeq;
  int? _lastSeq;
  bool _inOrder = true;
  Object? writeError;

  static File partFileFor(String destPath) => File('$destPath.part');
  static File marksFileFor(String destPath) => File('$destPath.part.marks');

  static Future<TransferSpool> open(
    String destPath, {
    bool keepExisting = true,
  }) async {
    final part = partFileFor(destPath);
    final marks = marksFileFor(destPath);
    if (!await part.parent.exists()) {
      await part.parent.create(recursive: true);
    }

    if (!keepExisting) {
      if (await part.exists()) await part.delete();
      if (await marks.exists()) await marks.delete();
      await part.create();
    } else if (!await part.exists()) {
      await part.create();
    }

    final handle = await part.open(mode: FileMode.append);
    final spool = TransferSpool._(handle, partFile: part, marksFile: marks);
    if (keepExisting) {
      await spool._scanExisting();
      await spool._readMarks();
    }
    return spool;
  }

  int get count => _receivedSeqs.length;
  int? get firstSeq => _minSeq;
  int? get lastSeq => _maxSeq;
  bool get inOrder => _inOrder;
  List<int> get markSeqs => _markSeqs.toList()..sort();

  /// Dominant Opus TOC byte (byte 0 of each frame). Valid decrypted audio has
  /// a single dominant TOC byte (typically `0xBC`); wrong keys look uniform.
  int? get dominantToc {
    var bestIndex = -1;
    var bestCount = 0;
    for (var i = 0; i < _tocCounts.length; i++) {
      if (_tocCounts[i] > bestCount) {
        bestCount = _tocCounts[i];
        bestIndex = i;
      }
    }
    return bestCount > 0 ? bestIndex : null;
  }

  double get tocConsistency {
    var total = 0;
    var best = 0;
    for (final c in _tocCounts) {
      total += c;
      if (c > best) best = c;
    }
    return total > 0 ? best / total : 0;
  }

  /// Number of contiguous slices already on disk starting at [from].
  int contiguousCount({int from = 0}) {
    var k = 0;
    while (_receivedSeqs.contains(from + k)) {
      k++;
    }
    return k;
  }

  /// Gap tolerance when `1A/0A` (done) was received: 1 s (50 frames) or 0.1%.
  static int gapTolerance(int expectedFrames) =>
      max(50, expectedFrames ~/ 1000);

  /// Computes the next `1A/07` resume request (`offset` in 166-byte wire units).
  static ({int offset, int fromSeq}) nextResumePlan({
    required int contiguous,
    required int expectedFrames,
  }) {
    if (contiguous <= 0) return (offset: 0, fromSeq: 0);
    final fromSeq = expectedFrames > 0 && contiguous >= expectedFrames
        ? expectedFrames - 1
        : contiguous;
    if (fromSeq <= 0) return (offset: 0, fromSeq: 0);
    return (
      offset: fromSeq * OfflineFileEntry.transportBytesPerFrame,
      fromSeq: fromSeq,
    );
  }

  /// Resolves expected total frames from a `1A/07` head size during resume.
  ///
  /// Some firmwares report full-file head size while resumed transfers may
  /// report remaining size; choose whichever matches the list duration best.
  static int headFramesForResume(
    int headSize, {
    required int fromSeq,
    required int listFrames,
  }) {
    final frames = headSize ~/ OfflineFileEntry.transportBytesPerFrame;
    if (fromSeq <= 0 || listFrames <= 0) return frames;
    final withPrefix = frames + fromSeq;
    return (withPrefix - listFrames).abs() < (frames - listFrames).abs()
        ? withPrefix
        : frames;
  }

  /// Store one decrypted 160-byte slice at [seq]. Returns `true` if new.
  bool put(int seq, Uint8List frame, {int flags = 0}) {
    if (frame.length != frameSize) return false;
    if (SliceFlags.isMark(flags)) {
      _noteMark(seq);
    }
    if (writeError != null || _receivedSeqs.contains(seq)) {
      return false;
    }
    _noteRecord(seq, frame[0]);
    _writeBuffer
      ..add(u32Le(seq))
      ..add(frame);
    if (_writeBuffer.length >= _flushThresholdBytes) {
      flush();
    }
    return writeError == null;
  }

  void flush() {
    if (_writeBuffer.isEmpty || _handle == null || writeError != null) return;
    try {
      _handle!.writeFromSync(_writeBuffer.takeBytes());
    } catch (e) {
      writeError = e;
    }
  }

  /// Evaluate whether the spooled slices are complete and valid.
  TransferVerdict evaluate({
    required int listFrames,
    int? headSize,
    required bool gotDone,
    required bool decrypted,
    int resumedFrom = 0,
  }) {
    if (!decrypted) {
      return TransferVerdict(
        kind: TransferVerdictKind.rejected,
        expectedFrames: listFrames,
        firstSeq: _minSeq ?? 0,
        reason: '文件密钥未解开，无法解密录音',
      );
    }
    if (_receivedSeqs.isEmpty || _minSeq == null || _maxSeq == null) {
      return const TransferVerdict(
        kind: TransferVerdictKind.incomplete,
        expectedFrames: 0,
        firstSeq: 0,
        reason: '未收到音频分片',
      );
    }
    if (count >= 50 && tocConsistency < minTocConsistency) {
      return TransferVerdict(
        kind: TransferVerdictKind.rejected,
        expectedFrames: listFrames,
        firstSeq: _minSeq!,
        reason: '解密后的音频格式异常（Opus TOC 一致率 ${(tocConsistency * 100).round()}%）',
      );
    }

    final first = _minSeq!;
    final last = _maxSeq!;
    final span = last - first + 1;
    final holes = span - count;

    final candidates = <int>[];
    if (headSize != null && headSize > 0) {
      final hf = headFramesForResume(
        headSize,
        fromSeq: resumedFrom,
        listFrames: listFrames,
      );
      if (hf > 0) candidates.add(hf);
    }
    if (listFrames > 0) candidates.add(listFrames);

    int expected = span;
    if (candidates.isNotEmpty) {
      expected = candidates.reduce(
        (a, b) => (a - span).abs() <= (b - span).abs() ? a : b,
      );
    }
    final short = max(0, expected - span);
    final missing = holes + short;
    final tol = gapTolerance(expected);

    if (missing == 0 && (gotDone || span >= expected)) {
      return TransferVerdict(
        kind: TransferVerdictKind.complete,
        expectedFrames: expected,
        firstSeq: first,
      );
    }
    if (gotDone && missing <= tol) {
      return TransferVerdict(
        kind: TransferVerdictKind.completeWithGaps,
        expectedFrames: expected,
        firstSeq: first,
        missing: missing,
      );
    }
    return TransferVerdict(
      kind: TransferVerdictKind.incomplete,
      expectedFrames: expected,
      firstSeq: first,
      missing: missing,
      reason:
          '音频传输不完整（收到 $count/$expected 片，缺 $missing 片'
          '${gotDone ? "" : "，未收到结束信号"}）',
    );
  }

  /// Assemble sorted 160-byte Opus frames into [destPath], filling any
  /// accepted small gaps with 160-byte empty Opus PLC frames (`[toc, 0, ...]`)
  /// so audio and highlight timelines never drift. Removes temporary files.
  Future<({int frames, int filled, List<int> highlightOffsetsMs})>
  finalizeToOpus(
    String destPath, {
    required int firstSeq,
    required int expectedFrames,
  }) async {
    flush();
    if (writeError != null) throw writeError!;
    await _closeHandle();

    final tmp = File('$destPath.tmp');
    final out = await tmp.open(mode: FileMode.write);
    final filler = Uint8List(frameSize)..[0] = dominantToc ?? 0xBC;
    final lo = _minSeq == null ? firstSeq : min(firstSeq, _minSeq!);
    var nextSeq = lo;
    var framesWritten = 0;
    var filled = 0;

    void fillUpTo(int targetSeq) {
      while (nextSeq < targetSeq) {
        out.writeFromSync(filler);
        framesWritten++;
        filled++;
        nextSeq++;
      }
    }

    try {
      await _forEachRecordSorted((seq, frame) {
        fillUpTo(seq);
        out.writeFromSync(frame);
        framesWritten++;
        nextSeq = seq + 1;
      });
      if (expectedFrames > 0) {
        fillUpTo(firstSeq + expectedFrames);
      }
      await out.flush();
      await out.close();

      final dest = File(destPath);
      if (await dest.exists()) {
        await dest.delete();
      }
      await tmp.rename(destPath);
    } catch (_) {
      try {
        await out.close();
      } catch (_) {}
      try {
        if (await tmp.exists()) await tmp.delete();
      } catch (_) {}
      rethrow;
    }

    final highlights = (_markSeqs.where((seq) => seq >= lo).toList()..sort())
        .map((seq) => (seq - lo) * OfflineFileEntry.frameDurationMs)
        .toList();

    await remove();
    return (
      frames: framesWritten,
      filled: filled,
      highlightOffsetsMs: highlights,
    );
  }

  /// Close handle while keeping `.part` and `.part.marks` for resume.
  Future<void> close() async {
    flush();
    await _closeHandle();
  }

  /// Close handle and remove `.part` and `.part.marks`.
  Future<void> remove() async {
    await _closeHandle();
    try {
      if (await partFile.exists()) await partFile.delete();
    } catch (_) {}
    try {
      if (await marksFile.exists()) await marksFile.delete();
    } catch (_) {}
  }

  Future<void> _closeHandle() async {
    final h = _handle;
    _handle = null;
    if (h == null) return;
    try {
      await h.flush();
    } catch (_) {}
    try {
      await h.close();
    } catch (_) {}
  }

  void _noteRecord(int seq, int toc) {
    if (_lastSeq != null && seq != _lastSeq! + 1) {
      _inOrder = false;
    }
    _lastSeq = seq;
    _receivedSeqs.add(seq);
    if (_minSeq == null || seq < _minSeq!) _minSeq = seq;
    if (_maxSeq == null || seq > _maxSeq!) _maxSeq = seq;
    _tocCounts[toc & 0xFF]++;
  }

  void _noteMark(int seq) {
    if (!_markSeqs.add(seq)) return;
    try {
      marksFile.writeAsBytesSync(u32Le(seq), mode: FileMode.append);
    } catch (_) {
      // Mark persistence must not fail audio capture.
    }
  }

  Future<void> _scanExisting() async {
    final reader = await partFile.open(mode: FileMode.append);
    try {
      final length = await reader.length();
      final whole = (length ~/ recordSize) * recordSize;
      if (whole != length) {
        await reader.truncate(whole);
      }
      if (whole == 0) return;
      await reader.setPosition(0);
      const chunkRecords = 4096;
      const chunkBytes = recordSize * chunkRecords;
      var offset = 0;
      while (offset < whole) {
        final toRead = min(whole - offset, chunkBytes);
        final data = await reader.read(toRead);
        if (data.length < recordSize) break;
        for (var i = 0; i + recordSize <= data.length; i += recordSize) {
          final seq = readU32Le(data, i);
          final toc = data[i + 4];
          if (!_receivedSeqs.contains(seq)) {
            _noteRecord(seq, toc);
          }
        }
        offset += data.length;
      }
    } finally {
      await reader.close();
    }
  }

  Future<void> _readMarks() async {
    try {
      if (!await marksFile.exists()) return;
      final bytes = await marksFile.readAsBytes();
      for (var i = 0; i + 4 <= bytes.length; i += 4) {
        _markSeqs.add(readU32Le(bytes, i));
      }
    } catch (_) {}
  }

  Future<void> _forEachRecordSorted(
    void Function(int seq, Uint8List frame) visit,
  ) async {
    final reader = await partFile.open(mode: FileMode.read);
    try {
      final length = await reader.length();
      final whole = (length ~/ recordSize) * recordSize;
      const chunkBytes = recordSize * 4096;
      if (_inOrder) {
        final seen = <int>{};
        var offset = 0;
        while (offset < whole) {
          final data = await reader.read(min(whole - offset, chunkBytes));
          if (data.length < recordSize) break;
          for (var i = 0; i + recordSize <= data.length; i += recordSize) {
            final seq = readU32Le(data, i);
            if (!seen.add(seq)) continue;
            visit(seq, Uint8List.sublistView(data, i + 4, i + recordSize));
          }
          offset += data.length;
        }
        return;
      }

      final index = <({int seq, int offset})>[];
      final seen = <int>{};
      var offset = 0;
      while (offset < whole) {
        final data = await reader.read(min(whole - offset, chunkBytes));
        if (data.length < recordSize) break;
        for (var i = 0; i + recordSize <= data.length; i += recordSize) {
          final seq = readU32Le(data, i);
          if (!seen.add(seq)) continue;
          index.add((seq: seq, offset: offset + i));
        }
        offset += data.length;
      }
      index.sort((a, b) => a.seq.compareTo(b.seq));
      for (final entry in index) {
        await reader.setPosition(entry.offset + 4);
        final frame = await reader.read(frameSize);
        if (frame.length == frameSize) {
          visit(entry.seq, frame);
        }
      }
    } finally {
      await reader.close();
    }
  }
}
