import 'dart:async';
import 'dart:typed_data';

import 'package:anker_recorder/ai/elevenlabs_stt.dart';
import 'package:anker_recorder/ble/ble_service.dart';
import 'package:anker_recorder/ble/realtime_stream.dart';
import 'package:anker_recorder/protocol/frame.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'elevenlabs_stt_stream_test.dart' show FakeChannel;
import 'package:anker_recorder/ai/soniox_stt.dart';
import 'package:anker_recorder/ai/stt_types.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:flutter_test/flutter_test.dart';

class FakeElevenLabs extends ElevenLabsSttService {
  @override
  String? get apiKey => apiKeyOverride;
  int calls = 0;
  bool fail = false;
  @override
  Future<SttResult> transcribePath(
    String path, {
    String? language,
    SttFileProgressCallback? onProgress,
  }) async {
    calls++;
    if (fail) throw const ElevenLabsException('credentials');
    return const SttResult(text: '文字');
  }
}

class FakeSoniox extends SonioxSttService {
  int calls = 0;
  @override
  Future<SttResult> transcribePath(
    String path, {
    String? language,
    SttFileProgressCallback? onProgress,
  }) async {
    calls++;
    return const SttResult(text: 'wrong provider');
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('ElevenLabs configuration, file routing, mode and errors', () async {
    final eleven = FakeElevenLabs();
    final soniox = FakeSoniox()..apiKeyOverride = 'soniox';
    final controller = RecorderController(
      loadPersistedState: false,
      elevenLabsSpeech: eleven,
      sonioxSpeech: soniox,
    );
    addTearDown(controller.dispose);
    controller.setSttMode(SttDisplayMode.translation);
    controller.setSpeechProvider(SttProvider.elevenlabs);
    expect(controller.sttMode, SttDisplayMode.transcription);
    controller.setSttMode(SttDisplayMode.translation);
    expect(controller.sttMode, SttDisplayMode.transcription);
    expect(controller.sttConfigured, isFalse);
    controller.setElevenLabsApiKey('eleven');
    expect(controller.sttConfigured, isTrue);
    await controller.transcribeLocalFile('/tmp/eleven-test.ogg');
    expect(eleven.calls, 1);
    expect(soniox.calls, 0);
    expect(
      controller
          .recordingView(const RecordingReference(path: '/tmp/eleven-test.ogg'))
          .provider,
      SttProvider.elevenlabs,
    );
    eleven.fail = true;
    await controller.transcribeLocalFile('/tmp/eleven-test.ogg');
    expect(
      controller
          .recordingView(const RecordingReference(path: '/tmp/eleven-test.ogg'))
          .error,
      const ElevenLabsException('credentials').message,
    );
  });
  test(
    'pause and resume preserves prior text once, including on retry',
    () async {
      final ble = _PauseBle();
      final channels = <FakeChannel>[];
      final controller = RecorderController(loadPersistedState: false, ble: ble)
        ..connected = true
        ..setSpeechProvider(SttProvider.elevenlabs)
        ..setElevenLabsApiKey('key')
        ..elevenLabsConnectForTesting = (_, _) {
          final channel = FakeChannel();
          channels.add(channel);
          return channel;
        };
      addTearDown(() async {
        controller.dispose();
        for (final channel in channels) {
          await channel.incoming.close();
        }
        await Future<void>.delayed(Duration.zero);
      });
      await controller.startRecord();
      const path = '/tmp/eleven-resume.wav';
      controller.handleRealtimeStateForTesting(
        const RealtimeStreamState(active: true, path: path),
      );
      final first = controller.createStreamSessionForTesting();
      controller.attachSttStreamForTesting(first);
      final startFirst = first.start();
      channels.last.send({'message_type': 'session_started'});
      await startFirst;
      channels.last.send({'message_type': 'partial_transcript', 'text': '前面'});
      await Future<void>.delayed(Duration.zero);
      await controller.pauseRecord();
      await controller.startRecord();
      final second = controller.createStreamSessionForTesting();
      controller.attachSttStreamForTesting(second);
      final startSecond = second.start();
      channels.last.send({'message_type': 'session_started'});
      await startSecond;
      channels.last.send({'message_type': 'partial_transcript', 'text': '后面'});
      await Future<void>.delayed(Duration.zero);
      expect(
        controller.recordingView(controller.currentRecordingReference!).text,
        '前面\n后面',
      );
      channels.last.send({
        'message_type': 'auth_error',
        'error': 'interrupted',
      });
      await Future<void>.delayed(Duration.zero);
      final retry = controller.createStreamSessionForTesting();
      controller.attachSttStreamForTesting(retry);
      final startRetry = retry.start();
      channels.last.send({'message_type': 'session_started'});
      await startRetry;
      channels.last.send({'message_type': 'partial_transcript', 'text': '继续'});
      await Future<void>.delayed(Duration.zero);
      ble.stopRecording();
      await Future<void>.delayed(Duration.zero);
      controller.handleRealtimeStateForTesting(
        const RealtimeStreamState(path: path, bytesReceived: 100),
      );
      await Future<void>.delayed(Duration.zero);
      expect(
        controller.recordingView(const RecordingReference(path: path)).text,
        '前面\n后面\n继续',
      );
      await second.dispose();
      await retry.dispose();
    },
  );
}

class _PauseBle extends BleService {
  final _packets = StreamController<DecodedPacket>.broadcast();
  void stopRecording() => _packets.add(
    DecodedPacket(
      raw: Uint8List(0),
      statusByte: 1,
      cmdType: 0x18,
      cmdId: 0x82,
      payload: Uint8List.fromList([0]),
    ),
  );
  @override
  Stream<DecodedPacket> get packets => _packets.stream;
  @override
  Stream<List<ScannedDevice>> get scanResults => const Stream.empty();
  @override
  Stream<bool> get connectionState => const Stream.empty();
  @override
  Stream<String> get logs => const Stream.empty();
  @override
  bool get isConnected => true;
  @override
  Future<void> writeCommand(List<int> frame) async {}
  @override
  Future<void> dispose() => _packets.close();
}
