import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:anker_recorder/ai/elevenlabs_stt_stream.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

class FakeChannel implements WebSocketChannel {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
  final incoming = StreamController<dynamic>();
  final frames = <dynamic>[];
  late final StreamController<dynamic> outgoing = StreamController<dynamic>(
    onListen: () {},
  );
  FakeChannel() {
    outgoing.stream.listen(frames.add);
  }
  @override
  Stream<dynamic> get stream => incoming.stream;
  @override
  WebSocketSink get sink => _FakeSink(outgoing.sink);
  @override
  Future<void> get ready async {}
  @override
  String? get protocol => null;
  @override
  int? get closeCode => null;
  @override
  String? get closeReason => null;
  void send(Map<String, dynamic> message) => incoming.add(jsonEncode(message));
}

class _FakeSink implements WebSocketSink {
  _FakeSink(this.inner);
  final StreamSink<dynamic> inner;
  @override
  void add(dynamic data) => inner.add(data);
  @override
  void addError(Object error, [StackTrace? stackTrace]) =>
      inner.addError(error, stackTrace);
  @override
  Future<void> addStream(Stream<dynamic> stream) => inner.addStream(stream);
  @override
  Future<void> close([int? closeCode, String? closeReason]) => inner.close();
  @override
  Future<void> get done => inner.done;
}

void main() {
  test(
    'waits for session, chunks PCM and finishes with cumulative text',
    () async {
      final channel = FakeChannel();
      Uri? uri;
      Map<String, String>? headers;
      final session = ElevenLabsSttStreamSession(
        apiKey: 'key',
        language: 'auto',
        finishTimeout: const Duration(milliseconds: 20),
        connect: (u, h) {
          uri = u;
          headers = h;
          return channel;
        },
      );
      final events = <String>[];
      final subscription = session.events.listen((event) {
        if (event.type == 'partial') events.add(event.text);
      });
      var ready = false;
      final start = session.start().then((_) => ready = true);
      await Future<void>.delayed(Duration.zero);
      expect(ready, isFalse);
      expect(uri!.queryParameters['model_id'], 'scribe_v3_live');
      expect(uri!.queryParameters.containsKey('language_code'), isFalse);
      expect(headers!['xi-api-key'], 'key');
      channel.send({'message_type': 'session_started'});
      await start;
      session.sendPcm(Uint8List(7000));
      channel.send({'message_type': 'partial_transcript', 'text': 'one'});
      channel.send({
        'message_type': 'committed_transcript',
        'text': 'one',
        'segment_index': 0,
      });
      channel.send({'message_type': 'partial_transcript', 'text': 'two'});
      await Future<void>.delayed(Duration.zero);
      expect(events.last, 'one\ntwo');
      expect(channel.frames.length, 2);
      final result = await session.finish();
      await Future<void>.delayed(Duration.zero);
      expect(result!.text, 'one\ntwo');
      final frames = channel.frames
          .map((f) => jsonDecode(f as String) as Map)
          .toList();
      expect(base64Decode(frames[2]['audio_base_64'] as String).length, 600);
      expect(frames.last['commit'], isTrue);
      await subscription.cancel();
      await session.dispose();
      await channel.incoming.close();
    },
  );
  test('errors prevent readiness and are surfaced', () async {
    final channel = FakeChannel();
    final session = ElevenLabsSttStreamSession(
      apiKey: 'key',
      connect: (_, _) => channel,
    );
    final events = <String?>[];
    final subscription = session.events
        .where((e) => e.type == 'error')
        .listen((e) => events.add(e.error));
    final start = session.start();
    final failure = expectLater(start, throwsStateError);
    channel.send({'message_type': 'auth_error', 'error': 'invalid'});
    await failure;
    expect(events, contains('auth_error invalid'));
    await subscription.cancel();
    await session.dispose();
    await channel.incoming.close();
  });
  test('diarization and speaker merges rerender cumulative text', () async {
    final channel = FakeChannel();
    final session = ElevenLabsSttStreamSession(
      apiKey: 'key',
      initialText: '说话人 1：前面',
      connect: (_, _) => channel,
    );
    final events = <String>[];
    final subscription = session.events
        .where((e) => e.type == 'partial')
        .listen((e) => events.add(e.text));
    final start = session.start();
    channel.send({'message_type': 'session_started'});
    await start;
    channel.send({
      'message_type': 'committed_transcript',
      'text': 'ab',
      'segment_index': 4,
    });
    channel.send({
      'message_type': 'diarized_transcript',
      'segment_index': 4,
      'words': [
        {'text': 'a', 'type': 'word', 'speaker_id': 'speaker_0'},
        {'text': 'b', 'type': 'word', 'speaker_id': 'speaker_1'},
      ],
    });
    await Future<void>.delayed(Duration.zero);
    expect(events.last, '说话人 1：前面\n说话人 2：a\n说话人 3：b');
    channel.send({
      'message_type': 'speakers_merged',
      'from_speaker_id': 'speaker_1',
      'to_speaker_id': 'speaker_0',
    });
    await Future<void>.delayed(Duration.zero);
    expect(events.last, '说话人 1：前面\n说话人 2：ab');
    final finish = session.finish();
    channel.send({
      'message_type': 'committed_transcript',
      'text': 'c',
      'segment_index': 5,
    });
    channel.send({
      'message_type': 'diarized_transcript',
      'segment_index': 5,
      'words': [
        {'text': 'c', 'type': 'word', 'speaker_id': 'speaker_0'},
      ],
    });
    expect((await finish)!.text, '说话人 1：前面\n说话人 2：ab\nc');
    await subscription.cancel();
    await session.dispose();
    await channel.incoming.close();
  });
  test('keep-alive sends silence and is cancelled by close', () async {
    final channel = FakeChannel();
    final session = ElevenLabsSttStreamSession(
      apiKey: 'key',
      language: 'zh',
      keepAliveAfter: const Duration(milliseconds: 15),
      connect: (uri, _) {
        expect(uri.queryParameters['language_code'], 'zh');
        expect(uri.queryParameters['audio_format'], 'pcm_16000');
        expect(uri.queryParameters['commit_strategy'], 'turn_prediction');
        expect(uri.queryParameters['diarize'], 'true');
        return channel;
      },
    );
    final start = session.start();
    channel.send({'message_type': 'session_started'});
    await start;
    await Future<void>.delayed(const Duration(milliseconds: 25));
    expect(channel.frames, isNotEmpty);
    final frame = jsonDecode(channel.frames.first as String) as Map;
    expect(base64Decode(frame['audio_base_64'] as String), Uint8List(3200));
    await session.close();
    final count = channel.frames.length;
    await Future<void>.delayed(const Duration(milliseconds: 30));
    expect(channel.frames.length, count);
    await session.dispose();
    await channel.incoming.close();
  });
  test('closed socket and readiness timeout fail start', () async {
    final closed = FakeChannel();
    final session = ElevenLabsSttStreamSession(
      apiKey: 'key',
      connect: (_, _) => closed,
    );
    final start = session.start();
    final failure = expectLater(start, throwsStateError);
    await closed.incoming.close();
    await failure;
    await session.dispose();
    final idle = FakeChannel();
    final timeout = ElevenLabsSttStreamSession(
      apiKey: 'key',
      connect: (_, _) => idle,
    );
    await expectLater(
      timeout.start(timeout: const Duration(milliseconds: 10)),
      throwsA(isA<TimeoutException>()),
    );
    await timeout.dispose();
    await idle.incoming.close();
  });
  test(
    'warnings and empty keep-alive messages are ignored and throttling ends finish',
    () async {
      final channel = FakeChannel();
      final session = ElevenLabsSttStreamSession(
        apiKey: 'key',
        connect: (_, _) => channel,
      );
      final events = <String>[];
      final subscription = session.events.listen((e) => events.add(e.type));
      final start = session.start();
      channel.send({'message_type': 'session_started'});
      await start;
      channel.send({'message_type': 'warning', 'error': 'ignored'});
      channel.send({'message_type': 'session_started'});
      channel.send({'message_type': 'partial_transcript', 'text': ''});
      channel.send({'message_type': 'unrecognized'});
      await Future<void>.delayed(Duration.zero);
      expect(events, ['created']);
      final finish = session.finish();
      channel.send({'message_type': 'commit_throttled'});
      expect(await finish, isNull);
      expect(events, contains('done'));
      await subscription.cancel();
      await session.dispose();
      await channel.incoming.close();
    },
  );
  test('commit throttling is an error only outside finish', () async {
    final channel = FakeChannel();
    final session = ElevenLabsSttStreamSession(
      apiKey: 'key',
      connect: (_, _) => channel,
    );
    final errors = <String?>[];
    final subscription = session.events
        .where((event) => event.type == 'error')
        .listen((event) => errors.add(event.error));
    final start = session.start();
    channel.send({'message_type': 'session_started'});
    await start;
    channel.send({'message_type': 'commit_throttled', 'error': 'too soon'});
    await Future<void>.delayed(Duration.zero);
    expect(errors, ['commit_throttled too soon']);
    channel.send({'message_type': 'commit_throttled'});
    await Future<void>.delayed(Duration.zero);
    expect(errors, ['commit_throttled too soon', 'commit_throttled']);
    final finish = session.finish();
    channel.send({'message_type': 'commit_throttled', 'error': 'too soon'});
    await finish;
    await Future<void>.delayed(Duration.zero);
    expect(errors, ['commit_throttled too soon', 'commit_throttled']);
    await subscription.cancel();
    await session.dispose();
    await channel.incoming.close();
  });

  test('finish waits for quiet and diarization of the latest commit', () async {
    final channel = FakeChannel();
    final session = ElevenLabsSttStreamSession(
      apiKey: 'key',
      connect: (_, _) => channel,
      finishSettle: const Duration(milliseconds: 100),
      finishTimeout: const Duration(seconds: 2),
    );
    final start = session.start();
    channel.send({'message_type': 'session_started'});
    await start;
    var completed = false;
    final finish = session.finish().then((event) {
      completed = true;
      return event;
    });
    channel.send({
      'message_type': 'committed_transcript',
      'segment_index': 0,
      'text': 'earlier',
    });
    channel.send({
      'message_type': 'diarized_transcript',
      'segment_index': 0,
      'words': [
        {'type': 'word', 'text': 'earlier'},
      ],
    });
    await Future<void>.delayed(const Duration(milliseconds: 60));
    expect(completed, isFalse);
    channel.send({'message_type': 'partial_transcript', 'text': 'last'});
    await Future<void>.delayed(const Duration(milliseconds: 60));
    expect(completed, isFalse);
    channel.send({
      'message_type': 'committed_transcript',
      'segment_index': 1,
      'text': 'last',
    });
    channel.send({
      'message_type': 'diarized_transcript',
      'segment_index': 0,
      'words': [
        {'type': 'word', 'text': 'earlier'},
      ],
    });
    await Future<void>.delayed(const Duration(milliseconds: 120));
    expect(completed, isFalse);
    channel.send({
      'message_type': 'diarized_transcript',
      'segment_index': 1,
      'words': [
        {'type': 'word', 'text': 'last'},
      ],
    });
    expect(
      (await finish.timeout(const Duration(milliseconds: 400)))!.text,
      'earlier\nlast',
    );
    await session.dispose();
    await channel.incoming.close();
  });

  test(
    'empty diarized words preserve committed text after speaker merges',
    () async {
      final channel = FakeChannel();
      final session = ElevenLabsSttStreamSession(
        apiKey: 'key',
        connect: (_, _) => channel,
        finishTimeout: const Duration(milliseconds: 20),
      );
      final texts = <String>[];
      final subscription = session.events
          .where((event) => event.type == 'partial')
          .listen((event) => texts.add(event.text));
      final start = session.start();
      channel.send({'message_type': 'session_started'});
      await start;
      channel.send({
        'message_type': 'committed_transcript',
        'segment_index': 0,
        'text': 'keep this',
      });
      channel.send({
        'message_type': 'diarized_transcript',
        'segment_index': 0,
        'words': [
          {'type': 'audio_event', 'text': '(noise)'},
        ],
      });
      channel.send({
        'message_type': 'speakers_merged',
        'from_speaker_id': 'a',
        'to_speaker_id': 'b',
      });
      await Future<void>.delayed(Duration.zero);
      expect(texts.last, 'keep this');
      expect((await session.finish())!.text, 'keep this');
      await subscription.cancel();
      await session.dispose();
      await channel.incoming.close();
    },
  );
  test('finish timeout bounds the settle period', () async {
    final channel = FakeChannel();
    final session = ElevenLabsSttStreamSession(
      apiKey: 'key',
      connect: (_, _) => channel,
      finishSettle: const Duration(seconds: 1),
      finishTimeout: const Duration(milliseconds: 30),
    );
    final start = session.start();
    channel.send({'message_type': 'session_started'});
    await start;
    final finish = session.finish();
    channel.send({
      'message_type': 'committed_transcript',
      'segment_index': 0,
      'text': 'hello',
    });
    channel.send({
      'message_type': 'diarized_transcript',
      'segment_index': 0,
      'words': [
        {'type': 'word', 'text': 'hello'},
      ],
    });
    expect(
      (await finish.timeout(const Duration(milliseconds: 500)))!.text,
      'hello',
    );
    await session.dispose();
    await channel.incoming.close();
  });
}
