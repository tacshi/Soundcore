import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:anker_recorder/audio/audio_clip_service.dart';
import 'package:anker_recorder/audio/audio_duration.dart';
import 'package:anker_recorder/audio/ogg_opus.dart';
import 'package:anker_recorder/audio/opus_pcm_decoder.dart';
import 'package:anker_recorder/state/export_catalog.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

/// A 1 kHz mono WAV whose samples ramp with the frame index, so a trim can
/// be located precisely in the output.
Future<File> writeRampWav(
  Directory dir,
  String name, {
  int sampleRate = 1000,
  int frames = 10000,
  int? Function(int frame)? sampleAt,
}) async {
  final data = ByteData(frames * 2);
  for (var i = 0; i < frames; i++) {
    data.setInt16(i * 2, sampleAt?.call(i) ?? i, Endian.little);
  }
  final bytes = BytesBuilder(copy: false)
    ..add(_wavHeader(sampleRate, 1, 16, frames * 2))
    ..add(data.buffer.asUint8List());
  final file = File('${dir.path}/$name');
  await file.writeAsBytes(bytes.toBytes(), flush: true);
  return file;
}

Uint8List _wavHeader(
  int sampleRate,
  int channels,
  int bitsPerSample,
  int dataLength,
) {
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
  header.setUint16(20, 1, Endian.little);
  header.setUint16(22, channels, Endian.little);
  header.setUint32(24, sampleRate, Endian.little);
  header.setUint32(
    28,
    sampleRate * channels * bitsPerSample ~/ 8,
    Endian.little,
  );
  header.setUint16(32, channels * bitsPerSample ~/ 8, Endian.little);
  header.setUint16(34, bitsPerSample, Endian.little);
  ascii(36, 'data');
  header.setUint32(40, dataLength, Endian.little);
  return header.buffer.asUint8List();
}

List<int> readWavSamples(File file) {
  final bytes = file.readAsBytesSync();
  final data = ByteData.sublistView(bytes.sublist(44));
  return List.generate(
    data.lengthInBytes ~/ 2,
    (i) => data.getInt16(i * 2, Endian.little),
  );
}

Uint8List rawOpusFrames(int frames) {
  final raw = Uint8List(frames * OggOpus.frameSize);
  for (var frame = 0; frame < frames; frame++) {
    final offset = frame * OggOpus.frameSize;
    raw[offset] = 0xbc;
    for (var j = 1; j < OggOpus.frameSize; j++) {
      raw[offset + j] = (j * 17 + frame) & 0xFF;
    }
  }
  return raw;
}

class _UnavailableDecoder extends OpusPcmDecoder {
  _UnavailableDecoder() : super(outputSampleRate: 48000);

  @override
  bool ensureStarted() => false;
}

class _ConstantDecoder extends OpusPcmDecoder {
  _ConstantDecoder() : super(outputSampleRate: 48000);

  @override
  bool ensureStarted() => true;

  @override
  Uint8List? decodeFrame(Uint8List frame) {
    final pcm = ByteData(960 * 2);
    for (var i = 0; i < 960; i++) {
      pcm.setInt16(i * 2, 1000, Endian.little);
    }
    return pcm.buffer.asUint8List();
  }
}

void main() {
  late Directory dir;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('audio-clip-');
  });

  tearDown(() async {
    await dir.delete(recursive: true);
  });

  test(
    'WAV clip is a contiguous sample-accurate slice with its own id',
    () async {
      final source = await writeRampWav(dir, '100_访谈.wav');
      final result = await AudioClipService.createClip(
        sourcePath: source.path,
        start: const Duration(seconds: 2),
        end: const Duration(seconds: 5),
        sourceFileId: 100,
        sourceLabel: '访谈',
      );

      expect(result.clipId, isNot(100));
      expect(result.path, endsWith('.wav'));
      expect(File(result.path).existsSync(), isTrue);
      final name = p.basename(result.path);
      expect(name, contains('访谈_片段_00m02s-00m05s'));
      expect(ExportCatalog.isSupportedExportPath(name), isTrue);
      expect(ExportCatalog.fileIdFromPath(result.path), result.clipId);

      expect(await AudioDuration.read(result.path), const Duration(seconds: 3));
      final samples = readWavSamples(File(result.path));
      expect(samples.length, 3000);
      // Boundary is adjusted to the quietest nearby frame (±5 ms window) and
      // the ramp stays contiguous from there.
      expect(samples.first, inInclusiveRange(1985, 2015));
      for (var i = 1; i < samples.length; i++) {
        expect(samples[i], samples[i - 1] + 1);
      }

      // The clip coexists with the source in the local catalog.
      final catalog = ExportCatalog.newestPathsFirst([
        source.path,
        result.path,
      ]);
      expect(catalog, containsAll(<String>[source.path, result.path]));

      // Sidecar links the clip back to its source.
      final clips = await AudioClipService.listClips(
        directory: dir,
        sourceFileId: 100,
      );
      expect(clips, hasLength(1));
      expect(clips.single.path, result.path);
      expect(clips.single.startMs, inInclusiveRange(1985, 2015));
      expect(clips.single.endMs - clips.single.startMs, 3000);
      final sidecar =
          jsonDecode(
                File(
                  '${dir.path}/${result.clipId}.clip.json',
                ).readAsStringSync(),
              )
              as Map<String, dynamic>;
      expect(sidecar['sourceFileId'], 100);
    },
  );

  test('rejects invalid ranges and encrypted exports', () async {
    final source = await writeRampWav(dir, '100.wav');
    expect(
      () => AudioClipService.createClip(
        sourcePath: source.path,
        start: const Duration(seconds: 5),
        end: const Duration(seconds: 2),
      ),
      throwsStateError,
    );
    expect(
      () => AudioClipService.createClip(
        sourcePath: source.path,
        start: const Duration(seconds: 2),
        end: const Duration(milliseconds: 2500),
      ),
      throwsStateError,
    );
    expect(
      () => AudioClipService.createClip(
        sourcePath: source.path,
        start: const Duration(seconds: 2),
        end: const Duration(seconds: 11),
      ),
      throwsStateError,
    );
    final encrypted = File('${dir.path}/100.opus.bin');
    await encrypted.writeAsBytes(Uint8List(1600));
    expect(
      () => AudioClipService.createClip(
        sourcePath: encrypted.path,
        start: Duration.zero,
        end: const Duration(seconds: 2),
      ),
      throwsStateError,
    );
  });

  test(
    'raw Opus falls back to a frame-aligned slice without a decoder',
    () async {
      final source = File('${dir.path}/100.opus');
      await source.writeAsBytes(rawOpusFrames(500), flush: true);

      final result = await AudioClipService.createClip(
        sourcePath: source.path,
        start: const Duration(seconds: 2),
        end: const Duration(seconds: 4),
        decoderFactory: (_) => _UnavailableDecoder(),
      );

      expect(result.path, endsWith('.opus'));
      expect(await File(result.path).length(), 100 * OggOpus.frameSize);
      expect(await AudioDuration.read(result.path), const Duration(seconds: 2));
      expect(result.start, const Duration(seconds: 2));
      expect(result.end, const Duration(seconds: 4));
    },
  );

  test(
    'raw Opus decodes to WAV with fades when a decoder is available',
    () async {
      final source = File('${dir.path}/100.opus');
      await source.writeAsBytes(rawOpusFrames(500), flush: true);

      final result = await AudioClipService.createClip(
        sourcePath: source.path,
        start: const Duration(seconds: 2),
        end: const Duration(seconds: 4),
        decoderFactory: (_) => _ConstantDecoder(),
      );

      expect(result.path, endsWith('.wav'));
      expect(await AudioDuration.read(result.path), const Duration(seconds: 2));
      final samples = readWavSamples(File(result.path));
      expect(samples.length, 96000);
      expect(samples.first, 0);
      expect(samples.last, 0);
      expect(samples[samples.length ~/ 2], 1000);
    },
  );

  test('Ogg Opus input demuxes packets and trims to WAV', () async {
    final ogg = OggOpus.muxRawFrames(rawOpusFrames(500));
    final source = File('${dir.path}/100.ogg');
    await source.writeAsBytes(ogg, flush: true);

    final packets = AudioClipService.demuxOggPackets(ogg);
    expect(String.fromCharCodes(packets.first.sublist(0, 8)), 'OpusHead');
    expect(packets.length, 502);

    final result = await AudioClipService.createClip(
      sourcePath: source.path,
      start: const Duration(seconds: 1),
      end: const Duration(seconds: 3),
      decoderFactory: (_) => _ConstantDecoder(),
    );
    expect(result.path, endsWith('.wav'));
    expect(await AudioDuration.read(result.path), const Duration(seconds: 2));
  });

  test('peaks summarize loud and quiet halves', () async {
    final source = await writeRampWav(
      dir,
      '100.wav',
      sampleAt: (frame) => frame < 5000
          ? (frame.isEven ? 1000 : -1000)
          : (frame.isEven ? 30000 : -30000),
    );
    final peaks = await AudioClipService.readPeaks(source.path, buckets: 10);
    expect(peaks, hasLength(10));
    expect(peaks.first, lessThan(0.2));
    expect(peaks.last, closeTo(1.0, 0.05));
  });

  test('long multi-byte names keep the range within the byte limit', () async {
    final source = await writeRampWav(dir, '100.wav');
    final longLabel = '录音访谈记录' * 20; // 120 Chinese characters
    final label = AudioClipService.clipLabel(
      longLabel,
      const Duration(seconds: 2),
      const Duration(seconds: 5),
    );
    expect(utf8.encode(label).length, lessThanOrEqualTo(200));
    expect(label, endsWith('_片段_00m02s-00m05s'));

    final result = await AudioClipService.createClip(
      sourcePath: source.path,
      start: const Duration(seconds: 2),
      end: const Duration(seconds: 5),
      sourceFileId: 100,
      sourceLabel: longLabel,
    );
    expect(File(result.path).existsSync(), isTrue);
    final name = p.basename(result.path);
    expect(utf8.encode(name).length, lessThan(255));
    expect(name, endsWith('_片段_00m02s-00m05s.wav'));
  });

  test('renamed clips report their new filename label', () async {
    final source = await writeRampWav(dir, '100.wav');
    final result = await AudioClipService.createClip(
      sourcePath: source.path,
      start: const Duration(seconds: 2),
      end: const Duration(seconds: 5),
      sourceFileId: 100,
      sourceLabel: '旧名字',
    );
    final renamed = File(p.join(dir.path, '${result.clipId}_新名字.wav'));
    await File(result.path).rename(renamed.path);

    final clips = await AudioClipService.listClips(
      directory: dir,
      sourceFileId: 100,
    );
    expect(clips, hasLength(1));
    expect(clips.single.label, '新名字');
    expect(clips.single.path, renamed.path);
  });

  test('frame range and naming helpers', () {
    expect(
      AudioClipService.opusFrameRange(
        const Duration(milliseconds: 1010),
        const Duration(milliseconds: 2020),
      ),
      (startFrame: 50, endFrame: 101),
    );
    expect(
      AudioClipService.opusFrameRange(
        Duration.zero,
        const Duration(seconds: 30),
        totalFrames: 100,
      ),
      (startFrame: 0, endFrame: 100),
    );
    expect(AudioClipService.clipStamp(const Duration(seconds: 90)), '01m30s');
    expect(
      AudioClipService.clipStamp(
        const Duration(hours: 1, minutes: 2, seconds: 3),
      ),
      '1h02m03s',
    );
    final label = AudioClipService.clipLabel(
      'a/b:c',
      const Duration(seconds: 12),
      const Duration(seconds: 48),
    );
    expect(label, 'a_b_c_片段_00m12s-00m48s');
    expect(
      AudioClipService.clipLabel(
        null,
        Duration.zero,
        const Duration(seconds: 5),
      ),
      '片段_00m00s-00m05s',
    );
  });

  test(
    'multi-range WAV splicing removes deleted middle and records segment metadata',
    () async {
      final source = await writeRampWav(
        dir,
        '100_会议.wav',
        sampleAt: (frame) => 1000,
      );
      final result = await AudioClipService.createClipFromRanges(
        sourcePath: source.path,
        ranges: const [
          AudioClipRange(start: Duration.zero, end: Duration(seconds: 3)),
          AudioClipRange(
            start: Duration(seconds: 6),
            end: Duration(seconds: 10),
          ),
        ],
        sourceFileId: 100,
        sourceLabel: '会议',
      );

      expect(result.path, endsWith('.wav'));
      expect(p.basename(result.path), contains('会议_片段_2段_00m07s'));
      expect(result.ranges, hasLength(2));
      expect(result.duration, const Duration(seconds: 7));
      expect(await AudioDuration.read(result.path), const Duration(seconds: 7));

      final samples = readWavSamples(File(result.path));
      expect(samples.length, 7000);
      // Splice boundary fades out then back in to avoid clicks.
      final splice = result.ranges.first.duration.inMilliseconds;
      expect(samples[splice - 1].abs(), lessThan(500));
      expect(samples[splice].abs(), lessThan(500));
      expect(samples[1500], 1000);
      expect(samples[5000], 1000);

      final clips = await AudioClipService.listClips(
        directory: dir,
        sourceFileId: 100,
      );
      expect(clips, hasLength(1));
      expect(clips.single.segmentCount, 2);
      expect(clips.single.duration, const Duration(seconds: 7));
    },
  );

  test(
    'multi-range raw Opus splicing works with decoder and raw fallback',
    () async {
      final source = File('${dir.path}/100.opus');
      await source.writeAsBytes(rawOpusFrames(500), flush: true);

      final fallback = await AudioClipService.createClipFromRanges(
        sourcePath: source.path,
        ranges: const [
          AudioClipRange(start: Duration.zero, end: Duration(seconds: 2)),
          AudioClipRange(
            start: Duration(seconds: 5),
            end: Duration(seconds: 8),
          ),
        ],
        decoderFactory: (_) => _UnavailableDecoder(),
      );
      expect(fallback.path, endsWith('.opus'));
      expect(await File(fallback.path).length(), 250 * OggOpus.frameSize);
      expect(
        await AudioDuration.read(fallback.path),
        const Duration(seconds: 5),
      );

      final decoded = await AudioClipService.createClipFromRanges(
        sourcePath: source.path,
        ranges: const [
          AudioClipRange(start: Duration.zero, end: Duration(seconds: 2)),
          AudioClipRange(
            start: Duration(seconds: 5),
            end: Duration(seconds: 8),
          ),
        ],
        decoderFactory: (_) => _ConstantDecoder(),
      );
      expect(decoded.path, endsWith('.wav'));
      expect(
        await AudioDuration.read(decoded.path),
        const Duration(seconds: 5),
      );
    },
  );
}
