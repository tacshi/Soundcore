import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:anker_recorder/ai/elevenlabs_stt.dart';
import 'package:anker_recorder/ai/stt_types.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

class _NoKeyService extends ElevenLabsSttService {
  _NoKeyService({required super.client});
  @override
  String? get apiKey => null;
}

void main() {
  late Directory dir;
  late String path;
  setUp(() async {
    dir = await Directory.systemTemp.createTemp('elevenlabs_test');
    path = '${dir.path}/sample.ogg';
    await File(
      path,
    ).writeAsBytes([...ascii.encode('OggS'), ...List<int>.filled(124, 0)]);
  });
  tearDown(() async {
    await dir.delete(recursive: true);
  });
  test('uploads fields and renders speakers', () async {
    late String body;
    final service = ElevenLabsSttService(
      client: MockClient.streaming((request, stream) async {
        expect(request.headers['xi-api-key'], 'key');
        body = utf8.decode(await stream.toBytes());
        return http.StreamedResponse(
          Stream.value(
            utf8.encode(
              jsonEncode({
                'words': [
                  {'text': '你好', 'type': 'word', 'speaker_id': 'speaker_0'},
                ],
                'language_code': 'zh',
              }),
            ),
          ),
          200,
        );
      }),
    )..apiKeyOverride = 'key';
    final result = await service.transcribePath(path, language: 'auto');
    expect(body, contains('scribe_v3'));
    expect(body, contains('timestamps_granularity'));
    expect(body, isNot(contains('language_code')));
    expect(result.text, '说话人 1：你好');
    expect(result.language, 'zh');
    service.dispose();
  });
  for (final entry in {
    401: 'credentials',
    403: 'credentials',
    429: 'rate_limit',
    400: 'audio',
    413: 'audio',
    422: 'audio',
    500: 'server',
  }.entries) {
    test('maps HTTP ${entry.key}', () async {
      final service = ElevenLabsSttService(
        client: MockClient.streaming(
          (request, stream) async =>
              http.StreamedResponse(const Stream.empty(), entry.key),
        ),
      )..apiKeyOverride = 'key';
      await expectLater(
        service.transcribePath(path),
        throwsA(
          isA<ElevenLabsException>().having((e) => e.code, 'code', entry.value),
        ),
      );
      service.dispose();
    });
  }
  test('network exceptions and invalid responses are mapped safely', () async {
    for (final error in [
      const SocketException('offline'),
      TimeoutException('late'),
      http.ClientException('offline'),
    ]) {
      final service = ElevenLabsSttService(
        client: MockClient.streaming((request, stream) async => throw error),
      )..apiKeyOverride = 'key';
      await expectLater(
        service.transcribePath(path),
        throwsA(
          isA<ElevenLabsException>().having((e) => e.code, 'code', 'network'),
        ),
      );
      service.dispose();
    }
    final service = ElevenLabsSttService(
      client: MockClient.streaming(
        (request, stream) async => http.StreamedResponse(
          Stream.value(utf8.encode('bad response')),
          200,
        ),
      ),
    )..apiKeyOverride = 'key';
    await expectLater(
      service.transcribePath(path),
      throwsA(
        isA<ElevenLabsException>().having((e) => e.code, 'code', 'server'),
      ),
    );
    service.dispose();
  });
  test('requested language and progress are passed through', () async {
    final stages = <SttFileStage>[];
    final service = ElevenLabsSttService(
      client: MockClient.streaming((request, stream) async {
        final body = utf8.decode(await stream.toBytes());
        expect(body, contains('language_code'));
        expect(body, contains('en'));
        expect(body, contains('tag_audio_events'));
        return http.StreamedResponse(
          Stream.value(utf8.encode('{"text":"hello","language_code":"zh"}')),
          200,
        );
      }),
    )..apiKeyOverride = 'key';
    final result = await service.transcribePath(
      path,
      language: 'en',
      onProgress: (p) => stages.add(p.stage),
    );
    expect(result.text, 'hello');
    expect(result.language, 'en');
    expect(stages.first, SttFileStage.preparing);
    expect(stages, contains(SttFileStage.uploading));
    expect(stages.last, SttFileStage.processing);
    service.dispose();
  });
  test('missing key fails without sending a request', () async {
    var calls = 0;
    final service = _NoKeyService(
      client: MockClient.streaming((request, stream) async {
        calls++;
        return http.StreamedResponse(const Stream.empty(), 200);
      }),
    );
    await expectLater(
      service.transcribePath(path),
      throwsA(
        isA<ElevenLabsException>().having((e) => e.code, 'code', 'credentials'),
      ),
    );
    expect(calls, 0);
    service.dispose();
  });
}
