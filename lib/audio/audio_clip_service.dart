import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:path/path.dart' as p;

import 'audio_duration.dart';
import 'ogg_opus.dart';
import 'opus_pcm_decoder.dart';

/// One contiguous kept interval inside a source recording.
class AudioClipRange {
  const AudioClipRange({required this.start, required this.end});

  final Duration start;
  final Duration end;

  Duration get duration => end - start;

  @override
  bool operator ==(Object other) =>
      other is AudioClipRange && start == other.start && end == other.end;

  @override
  int get hashCode => Object.hash(start, end);

  @override
  String toString() => 'AudioClipRange($start, $end)';
}

/// A saved clip created by [AudioClipService.createClip] or
/// [AudioClipService.createClipFromRanges].
class AudioClipResult {
  const AudioClipResult({
    required this.path,
    required this.clipId,
    required this.start,
    required this.end,
    this.ranges = const [],
  });

  final String path;

  /// Synthetic local id prefixing the clip filename. Clips intentionally do
  /// not reuse the source recording's device file id: the local catalog
  /// deduplicates by that id, so a shared id would hide either the original
  /// recording or the clip.
  final int clipId;
  final Duration start;
  final Duration end;
  final List<AudioClipRange> ranges;

  Duration get duration => ranges.isEmpty
      ? end - start
      : ranges.fold(Duration.zero, (sum, range) => sum + range.duration);
}

/// Metadata for a clip found next to its source recording.
class SavedAudioClip {
  const SavedAudioClip({
    required this.path,
    required this.clipId,
    required this.startMs,
    required this.endMs,
    required this.label,
    required this.createdAtMs,
    this.durationMs,
    this.segmentCount = 1,
  });

  final String path;
  final int clipId;
  final int startMs;
  final int endMs;
  final String label;
  final int createdAtMs;
  final int? durationMs;
  final int segmentCount;

  Duration get start => Duration(milliseconds: startMs);
  Duration get end => Duration(milliseconds: endMs);
  Duration get duration =>
      Duration(milliseconds: durationMs ?? (endMs - startMs));
}

typedef OpusDecoderFactory = OpusPcmDecoder Function(int sampleRate);

/// Trims local recordings (WAV / raw Opus / Ogg Opus) into standalone clips.
///
/// WAV clips are sample-accurate and boundary-adjusted to a near-silent frame
/// to avoid clicks. Raw Opus clips decode to WAV when libopus is available
/// and otherwise fall back to a frame-aligned raw Opus slice, which the app
/// already knows how to play and convert. Encrypted `.opus.bin` exports have
/// no decodable audio and are rejected.
class AudioClipService {
  AudioClipService._();

  static const minimumClip = Duration(seconds: 1);
  static const _frameMs = 20;
  static const _decodeSampleRate = 48000;
  static const _peakSampleRate = 16000;

  /// Creates a clip file next to [sourcePath] and returns its location.
  ///
  /// The clip gets a fresh timestamp-shaped local id (derived from the
  /// creation time and bumped until unused in the export directory), so it
  /// coexists with the source recording in the local catalog instead of
  /// deduplicating against it.
  static Future<AudioClipResult> createClip({
    required String sourcePath,
    required Duration start,
    required Duration end,
    int? sourceFileId,
    String? sourceLabel,
    Directory? outputDirectory,
    OpusDecoderFactory? decoderFactory,
  }) => createClipFromRanges(
    sourcePath: sourcePath,
    ranges: [AudioClipRange(start: start, end: end)],
    sourceFileId: sourceFileId,
    sourceLabel: sourceLabel,
    outputDirectory: outputDirectory,
    decoderFactory: decoderFactory,
  );

  /// Creates a clip by keeping and seamlessly splicing one or more [ranges]
  /// from [sourcePath].
  static Future<AudioClipResult> createClipFromRanges({
    required String sourcePath,
    required List<AudioClipRange> ranges,
    int? sourceFileId,
    String? sourceLabel,
    Directory? outputDirectory,
    OpusDecoderFactory? decoderFactory,
  }) async {
    if (sourcePath.endsWith('.opus.bin')) {
      throw StateError('这是加密的原始文件，下载解密后的录音才能剪辑');
    }
    final source = File(sourcePath);
    if (!await source.exists()) throw StateError('找不到录音文件');
    if (await source.length() == 0) throw StateError('录音文件为空');

    final total = await AudioDuration.read(sourcePath);
    if (total == null || total <= Duration.zero) {
      throw StateError('无法读取录音时长，请重新下载后重试');
    }
    final normalized = _validatedRanges(ranges, total);

    final directory = outputDirectory ?? Directory(p.dirname(sourcePath));
    await directory.create(recursive: true);
    final clipId = await _unusedClipId(directory);
    final label = normalized.length == 1
        ? clipLabel(sourceLabel, normalized.single.start, normalized.single.end)
        : multiRangeClipLabel(sourceLabel, normalized);
    final stem = '${clipId}_$label';

    final prefix = await _readPrefix(source);
    final String outputPath;
    final List<AudioClipRange> actualRanges;
    if (OggOpus.isWav(prefix)) {
      final trimmed = await _trimWavRanges(
        source,
        '$stem.wav',
        normalized,
        directory,
      );
      outputPath = trimmed.path;
      actualRanges = trimmed.ranges;
    } else if (OggOpus.isOgg(prefix)) {
      final trimmed = await _trimOggRangesToWav(
        source,
        '$stem.wav',
        normalized,
        directory,
        decoderFactory,
      );
      outputPath = trimmed.path;
      actualRanges = trimmed.ranges;
    } else {
      final trimmed = await _trimRawOpusRanges(
        source,
        stem,
        normalized,
        directory,
        decoderFactory,
      );
      outputPath = trimmed.path;
      actualRanges = trimmed.ranges;
    }

    await _writeSidecar(
      directory: directory,
      clipId: clipId,
      sourceFileId: sourceFileId,
      sourcePath: sourcePath,
      sourceLabel: sourceLabel,
      label: label,
      ranges: actualRanges,
    );
    return AudioClipResult(
      path: outputPath,
      clipId: clipId,
      start: actualRanges.first.start,
      end: actualRanges.last.end,
      ranges: actualRanges,
    );
  }

  /// Peak amplitudes (0..1) for waveform rendering, one value per bucket.
  static Future<List<double>> readPeaks(
    String path, {
    int buckets = 360,
    OpusDecoderFactory? decoderFactory,
  }) async {
    final file = File(path);
    if (!await file.exists()) return List.filled(buckets, 0);
    final prefix = await _readPrefix(file);
    final total = await AudioDuration.read(path);
    if (OggOpus.isWav(prefix)) {
      return _wavPeaks(file, buckets);
    }
    if (total == null || total <= Duration.zero) {
      return List.filled(buckets, 0);
    }
    final packets = OggOpus.isOgg(prefix)
        ? demuxOggPackets(
            await file.readAsBytes(),
          ).where((packet) => !_isOggHeaderPacket(packet)).toList()
        : null;
    final factory = decoderFactory ?? _defaultDecoder;
    final decoder = factory(_peakSampleRate);
    try {
      if (!decoder.ensureStarted()) return List.filled(buckets, 0);
      final accumulator = _PeakAccumulator(
        buckets,
        bucketSize: math.max(
          1,
          (total.inMilliseconds * _peakSampleRate ~/ 1000) ~/ buckets,
        ),
      );
      if (packets != null) {
        for (final packet in packets) {
          final pcm = decoder.decodeFrame(packet);
          if (pcm != null) accumulator.addPcm16(pcm);
        }
      } else {
        final input = await file.open();
        try {
          var carry = Uint8List(0);
          while (true) {
            final chunk = await input.read(OggOpus.frameSize * 200);
            if (chunk.isEmpty) break;
            final data = carry.isEmpty
                ? chunk
                : (Uint8List(carry.length + chunk.length)
                    ..setRange(0, carry.length, carry)
                    ..setRange(
                      carry.length,
                      carry.length + chunk.length,
                      chunk,
                    ));
            final complete =
                (data.length ~/ OggOpus.frameSize) * OggOpus.frameSize;
            for (var o = 0; o < complete; o += OggOpus.frameSize) {
              final pcm = decoder.decodeFrame(
                Uint8List.sublistView(data, o, o + OggOpus.frameSize),
              );
              if (pcm != null) accumulator.addPcm16(pcm);
            }
            carry = Uint8List.fromList(data.sublist(complete));
          }
        } finally {
          await input.close();
        }
      }
      return accumulator.finish();
    } finally {
      decoder.dispose();
    }
  }

  /// Clips recorded next to a source recording, newest first.
  static Future<List<SavedAudioClip>> listClips({
    required Directory directory,
    int? sourceFileId,
    String? sourcePath,
  }) async {
    if (!await directory.exists()) return const [];
    final names = <String>{};
    await for (final entity in directory.list(followLinks: false)) {
      if (entity is File) names.add(p.basename(entity.path));
    }
    final clips = <SavedAudioClip>[];
    for (final name in names) {
      if (!name.endsWith('.clip.json')) continue;
      final clipId = int.tryParse(
        name.substring(0, name.length - '.clip.json'.length),
      );
      if (clipId == null) continue;
      Map<String, dynamic> meta;
      try {
        final decoded = jsonDecode(
          await File(p.join(directory.path, name)).readAsString(),
        );
        if (decoded is! Map<String, dynamic>) continue;
        meta = decoded;
      } catch (_) {
        continue;
      }
      final metaSourceId = meta['sourceFileId'];
      final matchesById = sourceFileId != null && metaSourceId == sourceFileId;
      final matchesByName =
          sourceFileId == null &&
          sourcePath != null &&
          meta['sourcePath'] == p.basename(sourcePath);
      if (!matchesById && !matchesByName) continue;
      String? audioName;
      for (final preferred in const ['wav', 'opus']) {
        for (final candidate in names) {
          if (candidate.startsWith('${clipId}_') &&
              candidate.endsWith('.$preferred')) {
            audioName = candidate;
            break;
          }
        }
        if (audioName != null) break;
      }
      if (audioName == null) continue;
      final startMs = meta['startMs'];
      final endMs = meta['endMs'];
      if (startMs is! int || endMs is! int || endMs <= startMs) continue;
      // Prefer the label encoded in the current filename so a renamed clip
      // shows its new name; the sidecar label is only a fallback.
      final extension = audioName.endsWith('.opus') ? '.opus' : '.wav';
      final stem = audioName.substring(0, audioName.length - extension.length);
      final prefix = '${clipId}_';
      final filenameLabel = stem.startsWith(prefix)
          ? stem.substring(prefix.length)
          : '';
      final segments = meta['segments'];
      final durationMs = meta['durationMs'] as int?;
      clips.add(
        SavedAudioClip(
          path: p.join(directory.path, audioName),
          clipId: clipId,
          startMs: startMs,
          endMs: endMs,
          label: filenameLabel.isNotEmpty
              ? filenameLabel
              : (meta['label'] as String?) ?? audioName,
          createdAtMs: (meta['createdAtMs'] as int?) ?? clipId * 1000,
          durationMs: durationMs,
          segmentCount: segments is List && segments.isNotEmpty
              ? segments.length
              : 1,
        ),
      );
    }
    clips.sort((a, b) => b.createdAtMs.compareTo(a.createdAtMs));
    return clips;
  }

  /// Frame indices (20 ms each) covering [start, end) in a raw Opus stream.
  static ({int startFrame, int endFrame}) opusFrameRange(
    Duration start,
    Duration end, {
    int? totalFrames,
  }) {
    var startFrame = start.inMilliseconds ~/ _frameMs;
    var endFrame = (end.inMilliseconds + _frameMs - 1) ~/ _frameMs;
    if (startFrame < 0) startFrame = 0;
    if (endFrame < startFrame) endFrame = startFrame;
    if (totalFrames != null) {
      if (startFrame > totalFrames) startFrame = totalFrames;
      if (endFrame > totalFrames) endFrame = totalFrames;
    }
    return (startFrame: startFrame, endFrame: endFrame);
  }

  /// Human-readable clip name, e.g. `访谈_片段_00m12s-00m48s`.
  ///
  /// The label is budgeted in UTF-8 bytes (not characters) and the time-range
  /// suffix is always preserved in full: truncating only the source-name head
  /// keeps the whole filename (`{id}_` + label + extension + `.part` temp
  /// suffix) comfortably below the 255-byte filesystem limit even for long
  /// multi-byte titles.
  static String clipLabel(String? sourceLabel, Duration start, Duration end) {
    final range = '${clipStamp(start)}-${clipStamp(end)}';
    return _budgetedLabel(sourceLabel, '片段_$range');
  }

  /// Human-readable name for a multi-segment clip, e.g. `访谈_片段_2段_02m49s`.
  static String multiRangeClipLabel(
    String? sourceLabel,
    List<AudioClipRange> ranges,
  ) {
    final total = ranges.fold(Duration.zero, (sum, r) => sum + r.duration);
    return _budgetedLabel(
      sourceLabel,
      '片段_${ranges.length}段_${clipStamp(total)}',
    );
  }

  static String _budgetedLabel(String? sourceLabel, String suffix) {
    final clean = (sourceLabel ?? '')
        .replaceAll(RegExp(r'[\\/:*?"<>|\x00-\x1f]'), '_')
        .trim();
    final tail = clean.isEmpty ? suffix : '_$suffix';
    const maxLabelBytes = 200;
    final headBudget = maxLabelBytes - utf8.encode(tail).length;
    if (clean.isEmpty || headBudget <= 0) return tail;
    final head = StringBuffer();
    var bytes = 0;
    for (final rune in clean.runes) {
      final runeBytes = rune < 0x80
          ? 1
          : rune < 0x800
          ? 2
          : rune < 0x10000
          ? 3
          : 4;
      if (bytes + runeBytes > headBudget) break;
      bytes += runeBytes;
      head.writeCharCode(rune);
    }
    final truncatedHead = head.toString().trim();
    return truncatedHead.isEmpty ? tail : '$truncatedHead$tail';
  }

  /// Filename-safe timestamp such as `0m12s` or `1h02m03s`.
  static String clipStamp(Duration value) {
    var totalSeconds = value.inSeconds;
    if (totalSeconds < 0) totalSeconds = 0;
    final hours = totalSeconds ~/ 3600;
    final minutes = (totalSeconds % 3600) ~/ 60;
    final seconds = totalSeconds % 60;
    final mm = minutes.toString().padLeft(2, '0');
    final ss = seconds.toString().padLeft(2, '0');
    return hours > 0 ? '${hours}h${mm}m${ss}s' : '${mm}m${ss}s';
  }

  /// Splits Ogg pages back into packets (pure; used for Ogg Opus inputs).
  static List<Uint8List> demuxOggPackets(Uint8List bytes) {
    final packets = <Uint8List>[];
    final pending = BytesBuilder(copy: false);
    var offset = 0;
    while (offset + 27 <= bytes.length) {
      if (bytes[offset] != 0x4f ||
          bytes[offset + 1] != 0x67 ||
          bytes[offset + 2] != 0x67 ||
          bytes[offset + 3] != 0x53) {
        offset++;
        continue;
      }
      final segmentCount = bytes[offset + 26];
      final headerLength = 27 + segmentCount;
      if (offset + headerLength > bytes.length) break;
      var bodyLength = 0;
      for (var i = 0; i < segmentCount; i++) {
        bodyLength += bytes[offset + 27 + i];
      }
      final bodyStart = offset + headerLength;
      final bodyEnd = bodyStart + bodyLength;
      if (bodyEnd > bytes.length) break;
      var cursor = bodyStart;
      for (var i = 0; i < segmentCount; i++) {
        final segmentLength = bytes[offset + 27 + i];
        pending.add(
          Uint8List.sublistView(bytes, cursor, cursor + segmentLength),
        );
        cursor += segmentLength;
        if (segmentLength < 255) packets.add(pending.takeBytes());
      }
      offset = bodyEnd;
    }
    return packets;
  }

  static OpusPcmDecoder _defaultDecoder(int sampleRate) =>
      OpusPcmDecoder(outputSampleRate: sampleRate);

  static List<AudioClipRange> _validatedRanges(
    List<AudioClipRange> ranges,
    Duration total,
  ) {
    if (ranges.isEmpty) throw StateError('至少保留一个片段');
    final sorted = List<AudioClipRange>.from(ranges)
      ..sort((a, b) => a.start.compareTo(b.start));
    final merged = <AudioClipRange>[];
    for (final range in sorted) {
      var actualStart = range.start;
      var actualEnd = range.end;
      if (actualStart < Duration.zero) actualStart = Duration.zero;
      if (actualEnd > total) {
        if (actualEnd - total <= const Duration(milliseconds: 50)) {
          actualEnd = total;
        } else {
          throw StateError('结束位置超过了录音时长');
        }
      }
      if (actualEnd <= actualStart) {
        throw StateError('结束位置必须晚于开始位置');
      }
      if (merged.isNotEmpty && actualStart <= merged.last.end) {
        final last = merged.removeLast();
        merged.add(
          AudioClipRange(
            start: last.start,
            end: actualEnd > last.end ? actualEnd : last.end,
          ),
        );
      } else {
        merged.add(AudioClipRange(start: actualStart, end: actualEnd));
      }
    }
    final combined = merged.fold(Duration.zero, (sum, r) => sum + r.duration);
    if (combined < minimumClip) {
      throw StateError('片段至少需要 1 秒');
    }
    return merged;
  }

  static Future<int> _unusedClipId(Directory directory) async {
    final used = <int>{};
    await for (final entity in directory.list(followLinks: false)) {
      if (entity is! File) continue;
      final match = RegExp(r'^(\d+)').firstMatch(p.basename(entity.path));
      final id = match == null ? null : int.tryParse(match.group(1)!);
      if (id != null) used.add(id);
    }
    var candidate = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    while (used.contains(candidate)) {
      candidate++;
    }
    return candidate;
  }

  static Future<Uint8List> _readPrefix(File file) async {
    final input = await file.open();
    try {
      return Uint8List.fromList(await input.read(12));
    } finally {
      await input.close();
    }
  }

  static bool _isOggHeaderPacket(Uint8List packet) =>
      packet.length >= 8 &&
      (String.fromCharCodes(packet.sublist(0, 8)) == 'OpusHead' ||
          String.fromCharCodes(packet.sublist(0, 8)) == 'OpusTags');

  static Future<void> _writeSidecar({
    required Directory directory,
    required int clipId,
    required int? sourceFileId,
    required String sourcePath,
    required String? sourceLabel,
    required String label,
    required List<AudioClipRange> ranges,
  }) async {
    final totalDuration = ranges.fold(
      Duration.zero,
      (sum, range) => sum + range.duration,
    );
    try {
      await File(p.join(directory.path, '$clipId.clip.json')).writeAsString(
        jsonEncode({
          'clipId': clipId,
          'sourceFileId': sourceFileId,
          'sourcePath': p.basename(sourcePath),
          'sourceLabel': sourceLabel,
          'label': label,
          'startMs': ranges.first.start.inMilliseconds,
          'endMs': ranges.last.end.inMilliseconds,
          'durationMs': totalDuration.inMilliseconds,
          if (ranges.length > 1)
            'segments': [
              for (final range in ranges)
                {
                  'startMs': range.start.inMilliseconds,
                  'endMs': range.end.inMilliseconds,
                },
            ],
          'createdAtMs': DateTime.now().millisecondsSinceEpoch,
        }),
        flush: true,
      );
    } catch (_) {
      // The clip audio is the source of truth; a missing sidecar only means
      // the clip will not be listed under its source recording.
    }
  }

  // ── WAV ────────────────────────────────────────────────────────────────

  static Future<({String path, List<AudioClipRange> ranges})> _trimWavRanges(
    File source,
    String fileName,
    List<AudioClipRange> ranges,
    Directory directory,
  ) async {
    final input = await source.open();
    try {
      final format = await _readWavFormat(input);
      if (format.audioFormat != 1 && format.audioFormat != 3) {
        throw StateError('不支持这个 WAV 格式');
      }
      final bytesPerFrame = format.blockAlign > 0
          ? format.blockAlign
          : (format.byteRate ~/ format.sampleRate);
      if (bytesPerFrame <= 0 || format.sampleRate <= 0) {
        throw StateError('无法解析这个 WAV 文件');
      }
      final totalFrames = format.dataLength ~/ bytesPerFrame;
      final frameRanges = <({int startFrame, int endFrame})>[];
      var minStart = 0;
      for (final range in ranges) {
        var startFrame =
            (range.start.inMilliseconds * format.sampleRate ~/ 1000).clamp(
              minStart,
              totalFrames,
            );
        var endFrame =
            ((range.end.inMilliseconds * format.sampleRate + 999) ~/ 1000)
                .clamp(startFrame, totalFrames);
        if (format.audioFormat == 1 && format.bitsPerSample == 16) {
          final quietStart = startFrame == 0
              ? 0
              : (await _quietestFrame(
                  input,
                  format,
                  bytesPerFrame,
                  startFrame,
                  totalFrames,
                )).clamp(minStart, totalFrames);
          final quietEnd = endFrame == totalFrames
              ? totalFrames
              : (await _quietestFrame(
                  input,
                  format,
                  bytesPerFrame,
                  endFrame,
                  totalFrames,
                )).clamp(quietStart, totalFrames);
          final minSegmentFrames = ranges.length == 1 ? format.sampleRate : 1;
          if (quietEnd - quietStart >= minSegmentFrames) {
            startFrame = quietStart;
            endFrame = quietEnd;
          }
        }
        if (endFrame > startFrame) {
          frameRanges.add((startFrame: startFrame, endFrame: endFrame));
          minStart = endFrame;
        }
      }
      final totalOutputFrames = frameRanges.fold(
        0,
        (sum, r) => sum + (r.endFrame - r.startFrame),
      );
      if (totalOutputFrames <= 0) {
        throw StateError('片段为空');
      }

      final applySpliceFades =
          frameRanges.length > 1 &&
          format.audioFormat == 1 &&
          format.bitsPerSample == 16;
      final spliceFadeFrames = math.max(1, format.sampleRate * 5 ~/ 1000);

      final outputPath = p.join(directory.path, fileName);
      final partial = File('$outputPath.part');
      final output = await partial.open(mode: FileMode.write);
      var completed = false;
      try {
        await output.writeFrom(_wavHeader(format, 0));
        var dataLength = 0;
        for (var i = 0; i < frameRanges.length; i++) {
          final fr = frameRanges[i];
          final segFrames = fr.endFrame - fr.startFrame;
          final fadeIn = applySpliceFades && i > 0;
          final fadeOut = applySpliceFades && i < frameRanges.length - 1;
          final effectiveFade = math.min(spliceFadeFrames, segFrames ~/ 2);
          var remaining = segFrames * bytesPerFrame;
          var copiedFrames = 0;
          await input.setPosition(
            format.dataOffset + fr.startFrame * bytesPerFrame,
          );
          while (remaining > 0) {
            final maxRead = (65536 ~/ bytesPerFrame) * bytesPerFrame;
            final toRead = math.min(
              remaining,
              math.max(bytesPerFrame, maxRead),
            );
            final chunk = await input.read(toRead);
            if (chunk.isEmpty) break;
            final chunkFrames = chunk.length ~/ bytesPerFrame;
            Uint8List toWrite = chunk;
            if ((fadeIn && copiedFrames < effectiveFade) ||
                (fadeOut &&
                    copiedFrames + chunkFrames > segFrames - effectiveFade)) {
              toWrite = Uint8List.fromList(chunk);
              if (fadeIn && copiedFrames < effectiveFade) {
                _applyGain(
                  toWrite,
                  channels: format.channels,
                  startFrame: copiedFrames,
                  fadeFrames: effectiveFade,
                  fadeIn: true,
                );
              }
              if (fadeOut &&
                  copiedFrames + chunkFrames > segFrames - effectiveFade) {
                _applyGain(
                  toWrite,
                  channels: format.channels,
                  startFrame: copiedFrames,
                  fadeFrames: effectiveFade,
                  totalFrames: segFrames,
                  fadeIn: false,
                );
              }
            }
            await output.writeFrom(toWrite);
            remaining -= chunk.length;
            dataLength += chunk.length;
            copiedFrames += chunkFrames;
          }
        }
        await output.setPosition(0);
        await output.writeFrom(_wavHeader(format, dataLength));
        await output.flush();
        completed = true;
      } finally {
        await output.close();
        if (!completed && await partial.exists()) await partial.delete();
      }
      if (await File(outputPath).exists()) await File(outputPath).delete();
      await partial.rename(outputPath);
      return (
        path: outputPath,
        ranges: [
          for (final fr in frameRanges)
            AudioClipRange(
              start: Duration(
                microseconds:
                    fr.startFrame *
                    Duration.microsecondsPerSecond ~/
                    format.sampleRate,
              ),
              end: Duration(
                microseconds:
                    fr.endFrame *
                    Duration.microsecondsPerSecond ~/
                    format.sampleRate,
              ),
            ),
        ],
      );
    } finally {
      await input.close();
    }
  }

  /// Finds the quietest frame near [target] (±5 ms) so cuts land on a low
  /// amplitude point instead of producing an audible click.
  static Future<int> _quietestFrame(
    RandomAccessFile input,
    _WavFormat format,
    int bytesPerFrame,
    int target,
    int totalFrames,
  ) async {
    final window = math.max(1, format.sampleRate ~/ 200);
    final from = math.max(0, target - window);
    final to = math.min(totalFrames, target + window);
    if (to <= from) return target.clamp(0, totalFrames);
    final bytes = Uint8List((to - from) * bytesPerFrame);
    await input.setPosition(format.dataOffset + from * bytesPerFrame);
    var read = 0;
    while (read < bytes.length) {
      final chunk = await input.read(bytes.length - read);
      if (chunk.isEmpty) break;
      bytes.setRange(read, read + chunk.length, chunk);
      read += chunk.length;
    }
    final data = ByteData.sublistView(bytes);
    var bestFrame = target;
    var bestAmp = 1 << 62;
    for (var frame = from; frame < to; frame++) {
      var amp = 0;
      final base = (frame - from) * bytesPerFrame;
      for (var ch = 0; ch < format.channels; ch++) {
        final sampleOffset = base + ch * 2;
        if (sampleOffset + 1 >= bytes.length) break;
        final value = data.getInt16(sampleOffset, Endian.little).abs();
        if (value > amp) amp = value;
      }
      if (amp < bestAmp) {
        bestAmp = amp;
        bestFrame = frame;
        if (amp == 0) break;
      }
    }
    return bestFrame;
  }

  static Future<List<double>> _wavPeaks(File file, int buckets) async {
    final input = await file.open();
    try {
      final format = await _readWavFormat(input);
      if (format.bitsPerSample != 16 || format.audioFormat != 1) {
        return List.filled(buckets, 0);
      }
      final bytesPerFrame = format.blockAlign > 0
          ? format.blockAlign
          : format.channels * 2;
      final totalFrames = format.dataLength ~/ bytesPerFrame;
      final accumulator = _PeakAccumulator(
        buckets,
        bucketSize: math.max(1, (totalFrames + buckets - 1) ~/ buckets),
      );
      await input.setPosition(format.dataOffset);
      var remaining = format.dataLength;
      final channels = math.max(1, format.channels);
      while (remaining > 0) {
        final chunk = await input.read(math.min(remaining, 65536));
        if (chunk.isEmpty) break;
        remaining -= chunk.length;
        final data = ByteData.sublistView(chunk);
        final frames = chunk.length ~/ bytesPerFrame;
        for (var frame = 0; frame < frames; frame++) {
          var amp = 0;
          for (var ch = 0; ch < channels; ch++) {
            final offset = frame * bytesPerFrame + ch * 2;
            if (offset + 1 >= chunk.length) break;
            final value = data.getInt16(offset, Endian.little).abs();
            if (value > amp) amp = value;
          }
          accumulator.addFrame(amp / 32768);
        }
      }
      return accumulator.finish();
    } finally {
      await input.close();
    }
  }

  static Future<_WavFormat> _readWavFormat(RandomAccessFile input) async {
    await input.setPosition(0);
    final riff = await input.read(12);
    if (riff.length < 12 ||
        String.fromCharCodes(riff.sublist(0, 4)) != 'RIFF' ||
        String.fromCharCodes(riff.sublist(8, 12)) != 'WAVE') {
      throw StateError('无法解析这个 WAV 文件');
    }
    _WavFormat? format;
    var position = 12;
    while (true) {
      await input.setPosition(position);
      final header = await input.read(8);
      if (header.length < 8) break;
      final id = String.fromCharCodes(header.sublist(0, 4));
      final size = ByteData.sublistView(header).getUint32(4, Endian.little);
      if (id == 'fmt ') {
        final fmtBytes = Uint8List.fromList(await input.read(size));
        if (fmtBytes.length < 16) throw StateError('无法解析这个 WAV 文件');
        final fmt = ByteData.sublistView(fmtBytes);
        format = _WavFormat(
          audioFormat: fmt.getUint16(0, Endian.little),
          channels: fmt.getUint16(2, Endian.little),
          sampleRate: fmt.getUint32(4, Endian.little),
          byteRate: fmt.getUint32(8, Endian.little),
          blockAlign: fmt.getUint16(12, Endian.little),
          bitsPerSample: fmt.getUint16(14, Endian.little),
          dataOffset: 0,
          dataLength: 0,
        );
      } else if (id == 'data') {
        if (format == null) throw StateError('无法解析这个 WAV 文件');
        return _WavFormat(
          audioFormat: format.audioFormat,
          channels: format.channels,
          sampleRate: format.sampleRate,
          byteRate: format.byteRate,
          blockAlign: format.blockAlign,
          bitsPerSample: format.bitsPerSample,
          dataOffset: position + 8,
          dataLength: size,
        );
      }
      position += 8 + size + (size.isOdd ? 1 : 0);
    }
    throw StateError('无法解析这个 WAV 文件');
  }

  static Uint8List _wavHeader(_WavFormat format, int dataLength) {
    final header = ByteData(44);
    void ascii(int offset, String value) {
      for (var i = 0; i < value.length; i++) {
        header.setUint8(offset + i, value.codeUnitAt(i));
      }
    }

    ascii(0, 'RIFF');
    header.setUint32(4, 36 + dataLength, Endian.little);
    ascii(8, 'WAVE');
    ascii(12, 'fmt ');
    header.setUint32(16, 16, Endian.little);
    header.setUint16(20, format.audioFormat, Endian.little);
    header.setUint16(22, format.channels, Endian.little);
    header.setUint32(24, format.sampleRate, Endian.little);
    header.setUint32(28, format.byteRate, Endian.little);
    header.setUint16(32, format.blockAlign, Endian.little);
    header.setUint16(34, format.bitsPerSample, Endian.little);
    ascii(36, 'data');
    header.setUint32(40, dataLength, Endian.little);
    return header.buffer.asUint8List();
  }

  // ── Opus (raw frames and Ogg container) ────────────────────────────────

  static Future<({String path, List<AudioClipRange> ranges})>
  _trimRawOpusRanges(
    File source,
    String stem,
    List<AudioClipRange> ranges,
    Directory directory,
    OpusDecoderFactory? decoderFactory,
  ) async {
    final length = await source.length();
    final totalFrames = (length + OggOpus.frameSize - 1) ~/ OggOpus.frameSize;
    final frameRanges = <({int startFrame, int endFrame})>[];
    for (final range in ranges) {
      final fr = opusFrameRange(
        range.start,
        range.end,
        totalFrames: totalFrames,
      );
      if (fr.endFrame > fr.startFrame) frameRanges.add(fr);
    }
    final actualRanges = [
      for (final fr in frameRanges)
        AudioClipRange(
          start: Duration(milliseconds: fr.startFrame * _frameMs),
          end: Duration(milliseconds: fr.endFrame * _frameMs),
        ),
    ];

    final factory = decoderFactory ?? _defaultDecoder;
    final decoder = factory(_decodeSampleRate);
    var decoded = false;
    String? wavPath;
    try {
      if (decoder.ensureStarted()) {
        wavPath = await _decodeSegmentsToWav(
          outputPath: p.join(directory.path, '$stem.wav'),
          segments: [
            for (final fr in frameRanges)
              () async* {
                final input = await source.open();
                try {
                  await input.setPosition(fr.startFrame * OggOpus.frameSize);
                  var remaining =
                      (fr.endFrame - fr.startFrame) * OggOpus.frameSize;
                  var index = 0;
                  while (remaining > 0) {
                    final chunk = await input.read(
                      math.min(remaining, OggOpus.frameSize * 100),
                    );
                    if (chunk.isEmpty) break;
                    remaining -= chunk.length;
                    var cursor = 0;
                    while (cursor + 1 < chunk.length) {
                      final end = math.min(
                        cursor + OggOpus.frameSize,
                        chunk.length,
                      );
                      final pcm = decoder.decodeFrame(
                        Uint8List.sublistView(chunk, cursor, end),
                      );
                      if (pcm != null && pcm.isNotEmpty) yield pcm;
                      cursor = end;
                      if (++index % 200 == 0) {
                        await Future<void>.delayed(Duration.zero);
                      }
                    }
                  }
                } finally {
                  await input.close();
                }
              }(),
          ],
        );
        decoded = wavPath != null;
      }
    } finally {
      decoder.dispose();
    }
    if (decoded) {
      return (path: wavPath!, ranges: actualRanges);
    }

    // libopus unavailable: keep the frame-aligned raw slices concatenated.
    final outputPath = p.join(directory.path, '$stem.opus');
    final partial = File('$outputPath.part');
    final input = await source.open();
    final output = await partial.open(mode: FileMode.write);
    var completed = false;
    try {
      for (final fr in frameRanges) {
        await input.setPosition(fr.startFrame * OggOpus.frameSize);
        var remaining = (fr.endFrame - fr.startFrame) * OggOpus.frameSize;
        while (remaining > 0) {
          final chunk = await input.read(math.min(remaining, 65536));
          if (chunk.isEmpty) break;
          await output.writeFrom(chunk);
          remaining -= chunk.length;
        }
      }
      await output.flush();
      completed = true;
    } finally {
      await input.close();
      await output.close();
      if (!completed && await partial.exists()) await partial.delete();
    }
    if (await File(outputPath).exists()) await File(outputPath).delete();
    await partial.rename(outputPath);
    return (path: outputPath, ranges: actualRanges);
  }

  static Future<({String path, List<AudioClipRange> ranges})>
  _trimOggRangesToWav(
    File source,
    String fileName,
    List<AudioClipRange> ranges,
    Directory directory,
    OpusDecoderFactory? decoderFactory,
  ) async {
    final packets = demuxOggPackets(
      await source.readAsBytes(),
    ).where((packet) => !_isOggHeaderPacket(packet)).toList();
    final frameRanges = <({int startFrame, int endFrame})>[];
    for (final range in ranges) {
      final fr = opusFrameRange(
        range.start,
        range.end,
        totalFrames: packets.length,
      );
      if (fr.endFrame > fr.startFrame) frameRanges.add(fr);
    }
    final factory = decoderFactory ?? _defaultDecoder;
    final decoder = factory(_decodeSampleRate);
    try {
      if (!decoder.ensureStarted()) {
        throw StateError('无法解码这段录音，请重新下载后重试');
      }
      final wavPath = await _decodeSegmentsToWav(
        outputPath: p.join(directory.path, fileName),
        segments: [
          for (final fr in frameRanges)
            () async* {
              final selected = packets.sublist(fr.startFrame, fr.endFrame);
              var index = 0;
              for (final packet in selected) {
                final pcm = decoder.decodeFrame(packet);
                if (pcm != null && pcm.isNotEmpty) yield pcm;
                if (++index % 200 == 0) {
                  await Future<void>.delayed(Duration.zero);
                }
              }
            }(),
        ],
      );
      if (wavPath == null) {
        throw StateError('无法解码这段录音，请重新下载后重试');
      }
      return (
        path: wavPath,
        ranges: [
          for (final fr in frameRanges)
            AudioClipRange(
              start: Duration(milliseconds: fr.startFrame * _frameMs),
              end: Duration(milliseconds: fr.endFrame * _frameMs),
            ),
        ],
      );
    } finally {
      decoder.dispose();
    }
  }

  /// Streams one or more decoded PCM16 segments into a single WAV file with
  /// short fades at every segment boundary so splices never click.
  /// Returns null (and removes the partial file) when nothing decoded.
  static Future<String?> _decodeSegmentsToWav({
    required String outputPath,
    required List<Stream<Uint8List>> segments,
  }) async {
    final partial = File('$outputPath.part');
    final output = await partial.open(mode: FileMode.write);
    const channels = 1;
    const bytesPerFrame = 2;
    final fadeFrames = _decodeSampleRate * 5 ~/ 1000;
    final fadeBytes = fadeFrames * bytesPerFrame;
    final format = _WavFormat(
      audioFormat: 1,
      channels: channels,
      sampleRate: _decodeSampleRate,
      byteRate: _decodeSampleRate * bytesPerFrame,
      blockAlign: bytesPerFrame,
      bitsPerSample: 16,
      dataOffset: 44,
      dataLength: 0,
    );
    var pcmLength = 0;
    var success = false;
    String? resultPath;
    try {
      await output.writeFrom(_wavHeader(format, 0));
      for (final frames in segments) {
        var completedFrames = 0;
        final tail = BytesBuilder(copy: false);
        var tailBytes = 0;
        await for (final pcm in frames) {
          var chunk = pcm;
          if (completedFrames < fadeFrames) {
            chunk = Uint8List.fromList(chunk);
            _applyGain(
              chunk,
              channels: channels,
              startFrame: completedFrames,
              fadeFrames: fadeFrames,
              fadeIn: true,
            );
          }
          tail.add(chunk);
          tailBytes += chunk.length;
          completedFrames += chunk.length ~/ bytesPerFrame;
          if (tailBytes > fadeBytes + 65536) {
            final buffered = tail.takeBytes();
            tailBytes = 0;
            final flushLength =
                ((buffered.length - fadeBytes) ~/ bytesPerFrame) *
                bytesPerFrame;
            if (flushLength > 0) {
              await output.writeFrom(
                Uint8List.sublistView(buffered, 0, flushLength),
              );
              pcmLength += flushLength;
            }
            if (buffered.length > flushLength) {
              tail.add(Uint8List.sublistView(buffered, flushLength));
              tailBytes = buffered.length - flushLength;
            }
          }
        }
        final tailData = Uint8List.fromList(tail.takeBytes());
        if (tailData.isEmpty) continue;
        final tailFrames = tailData.length ~/ bytesPerFrame;
        _applyGain(
          tailData,
          channels: channels,
          startFrame: completedFrames - tailFrames,
          fadeFrames: fadeFrames,
          totalFrames: completedFrames,
          fadeIn: false,
        );
        await output.writeFrom(tailData);
        pcmLength += tailData.length;
      }
      if (pcmLength == 0) {
        return null;
      }
      await output.setPosition(0);
      await output.writeFrom(_wavHeader(format, pcmLength));
      await output.flush();
      success = true;
      resultPath = outputPath;
    } finally {
      await output.close();
      if (!success && await partial.exists()) await partial.delete();
    }
    if (success) {
      if (await File(outputPath).exists()) await File(outputPath).delete();
      await partial.rename(outputPath);
    }
    return resultPath;
  }

  static void _applyGain(
    Uint8List pcm, {
    required int channels,
    required int startFrame,
    required int fadeFrames,
    int? totalFrames,
    required bool fadeIn,
  }) {
    final bytesPerFrame = 2 * channels;
    final frames = pcm.length ~/ bytesPerFrame;
    if (frames == 0 || fadeFrames <= 0) return;
    final data = ByteData.sublistView(pcm);
    for (var frame = 0; frame < frames; frame++) {
      final globalFrame = startFrame + frame;
      final double gain;
      if (fadeIn) {
        gain = (globalFrame / fadeFrames).clamp(0.0, 1.0);
      } else {
        final fromEnd = (totalFrames ?? 0) - 1 - globalFrame;
        gain = fromEnd >= fadeFrames
            ? 1.0
            : (fromEnd / fadeFrames).clamp(0.0, 1.0);
      }
      if (gain >= 1.0) continue;
      for (var ch = 0; ch < channels; ch++) {
        final offset = frame * bytesPerFrame + ch * 2;
        if (offset + 1 >= pcm.length) break;
        final sample = data.getInt16(offset, Endian.little);
        data.setInt16(
          offset,
          (sample * gain).round().clamp(-32768, 32767),
          Endian.little,
        );
      }
    }
  }
}

class _WavFormat {
  const _WavFormat({
    required this.audioFormat,
    required this.channels,
    required this.sampleRate,
    required this.byteRate,
    required this.blockAlign,
    required this.bitsPerSample,
    required this.dataOffset,
    required this.dataLength,
  });

  final int audioFormat;
  final int channels;
  final int sampleRate;
  final int byteRate;
  final int blockAlign;
  final int bitsPerSample;
  final int dataOffset;
  final int dataLength;
}

class _PeakAccumulator {
  _PeakAccumulator(this.buckets, {required this.bucketSize});

  final int buckets;
  final int bucketSize;
  final List<double> _peaks = [];
  double _current = 0;
  int _inBucket = 0;
  double _max = 0;

  void addFrame(double amplitude) {
    if (amplitude > _current) _current = amplitude;
    if (++_inBucket >= bucketSize) _flush();
  }

  void addPcm16(Uint8List pcm) {
    final data = ByteData.sublistView(pcm);
    final samples = pcm.length ~/ 2;
    for (var i = 0; i < samples; i++) {
      addFrame(data.getInt16(i * 2, Endian.little).abs() / 32768);
    }
  }

  void _flush() {
    _peaks.add(_current);
    if (_current > _max) _max = _current;
    _current = 0;
    _inBucket = 0;
  }

  List<double> finish() {
    if (_inBucket > 0 || _peaks.isEmpty) _flush();
    if (_peaks.length < buckets) {
      _peaks.addAll(List.filled(buckets - _peaks.length, 0));
    }
    if (_max > 0) {
      for (var i = 0; i < _peaks.length; i++) {
        _peaks[i] = (_peaks[i] / _max).clamp(0.0, 1.0);
      }
    }
    return _peaks.length > buckets ? _peaks.sublist(0, buckets) : _peaks;
  }
}
