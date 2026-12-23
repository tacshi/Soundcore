import 'dart:async';
import 'dart:io';

import 'package:anker_recorder/ble/ble_service.dart';
import 'package:anker_recorder/platform/background_playback_service.dart';
import 'package:anker_recorder/protocol/frame.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('BackgroundPlaybackService', () {
    const channel = MethodChannel(
      'com.capyvibe.soundcore/background_playback_test',
    );
    late List<MethodCall> calls;

    setUp(() {
      calls = [];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
            calls.add(call);
            return null;
          });
    });

    tearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null);
    });

    test(
      'configures audio session once, bridges state, and deactivates on clear',
      () async {
        var sessionConfigs = 0;
        var sessionDeactivations = 0;
        final service = BackgroundPlaybackService(
          channel: channel,
          configureAudioSession: () async => sessionConfigs++,
          deactivateAudioSession: () async => sessionDeactivations++,
        );

        await service.configureSession();
        await service.configureSession();
        expect(sessionConfigs, 1);

        await service.updateState(
          title: '会议录音',
          duration: const Duration(seconds: 90),
          position: const Duration(seconds: 12),
          playing: true,
          speed: 1.25,
        );
        await service.clear();

        expect(sessionDeactivations, 1);
        expect(calls.map((c) => c.method).toList(), ['updateState', 'clear']);
        expect(calls[0].arguments, {
          'title': '会议录音',
          'artist': '安克录音豆',
          'durationMs': 90000,
          'positionMs': 12000,
          'playing': true,
          'speed': 1.25,
        });
      },
    );

    test('dispatches remote media commands to bound handlers', () async {
      final events = <String>[];
      final service = BackgroundPlaybackService(
        channel: channel,
        configureAudioSession: () async {},
      );
      service.bindHandlers(
        BackgroundPlaybackHandlers(
          onPlay: () async => events.add('play'),
          onPause: () async => events.add('pause'),
          onTogglePlayPause: () async => events.add('toggle'),
          onStop: () async => events.add('stop'),
          onSeekBy: (delta) async => events.add('seekBy:${delta.inSeconds}'),
          onSeekTo: (pos) async => events.add('seekTo:${pos.inSeconds}'),
        ),
      );
      addTearDown(service.unbindHandlers);

      Future<void> send(String method, [Object? args]) async {
        final codec = const StandardMethodCodec();
        final data = codec.encodeMethodCall(MethodCall(method, args));
        await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .handlePlatformMessage(channel.name, data, (_) {});
      }

      await send('play');
      await send('pause');
      await send('togglePlayPause');
      await send('seekBy', {'deltaMs': -5000});
      await send('seekBy', {'deltaMs': 5000});
      await send('seekTo', {'positionMs': 42000});
      await send('stop');

      expect(events, [
        'play',
        'pause',
        'toggle',
        'seekBy:-5',
        'seekBy:5',
        'seekTo:42',
        'stop',
      ]);
    });
  });

  group('RecorderController background playback lifecycle', () {
    test('local playback survives BLE disconnects', () async {
      final ble = _MockBle();
      final bg = _FakeBackgroundPlayback();
      final controller = RecorderController(
        loadPersistedState: false,
        ble: ble,
        backgroundPlayback: bg,
      );
      // Let AudioPlayer's initial idle playerStateStream event settle.
      await Future<void>.delayed(Duration.zero);
      controller
        ..connected = true
        ..phase = AppPhase.ready
        ..playingPath = '/tmp/100.wav'
        ..playingFileId = 100
        ..isPlaying = true
        ..duration = const Duration(seconds: 60)
        ..position = const Duration(seconds: 10);
      addTearDown(() async {
        controller.dispose();
        await ble.dispose();
      });

      ble.emitConnection(false);
      await Future<void>.delayed(Duration.zero);

      expect(controller.playingPath, '/tmp/100.wav');
      expect(controller.isPlaying, isTrue);
      expect(bg.clearCalls, 0);

      await controller.disconnect();
      expect(controller.playingPath, '/tmp/100.wav');
      expect(controller.isPlaying, isTrue);
      expect(bg.clearCalls, 0);

      await controller.stopPlayback();
      expect(controller.playingPath, isNull);
      expect(controller.isPlaying, isFalse);
      expect(bg.clearCalls, 1);
    });
  });

  group('Native background playback configuration', () {
    test('iOS Info.plist enables audio background mode', () {
      final plist = File('ios/Runner/Info.plist').readAsStringSync();
      expect(plist, contains('<string>audio</string>'));
      expect(plist, contains('<string>bluetooth-central</string>'));
    });

    test('AndroidManifest declares mediaPlayback foreground service', () {
      final manifest = File(
        'android/app/src/main/AndroidManifest.xml',
      ).readAsStringSync();
      expect(manifest, contains('FOREGROUND_SERVICE_MEDIA_PLAYBACK'));
      expect(manifest, contains('android:name=".BackgroundPlaybackService"'));
      expect(
        manifest,
        contains('android:foregroundServiceType="mediaPlayback"'),
      );
    });
  });
}

class _FakeBackgroundPlayback extends BackgroundPlaybackService {
  _FakeBackgroundPlayback()
    : super(
        channel: const MethodChannel('com.capyvibe.soundcore/fake_bg_playback'),
        configureAudioSession: () async {},
        deactivateAudioSession: () async {},
      );

  int clearCalls = 0;

  @override
  Future<void> clear() async {
    clearCalls++;
  }

  @override
  Future<void> updateState({
    required String title,
    String artist = '安克录音豆',
    required Duration duration,
    required Duration position,
    required bool playing,
    required double speed,
  }) async {}
}

class _MockBle extends BleService {
  final _conn = StreamController<bool>.broadcast();

  void emitConnection(bool up) => _conn.add(up);

  @override
  Stream<DecodedPacket> get packets => const Stream.empty();
  @override
  Stream<List<ScannedDevice>> get scanResults => const Stream.empty();
  @override
  Stream<bool> get connectionState => _conn.stream;
  @override
  Stream<String> get logs => const Stream.empty();
  @override
  bool get isConnected => false;
  @override
  Future<void> disconnect() async {}
  @override
  Future<void> dispose() => _conn.close();
}
