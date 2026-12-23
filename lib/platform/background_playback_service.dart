import 'dart:async';

import 'package:audio_session/audio_session.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

class BackgroundPlaybackHandlers {
  const BackgroundPlaybackHandlers({
    required this.onPlay,
    required this.onPause,
    required this.onTogglePlayPause,
    required this.onStop,
    required this.onSeekBy,
    required this.onSeekTo,
  });

  final Future<void> Function() onPlay;
  final Future<void> Function() onPause;
  final Future<void> Function() onTogglePlayPause;
  final Future<void> Function() onStop;
  final Future<void> Function(Duration delta) onSeekBy;
  final Future<void> Function(Duration position) onSeekTo;
}

/// Configures OS audio sessions and bridges Now Playing / lock-screen controls
/// so local recording playback continues in the background on iOS and Android.
class BackgroundPlaybackService {
  BackgroundPlaybackService({
    MethodChannel? channel,
    Future<void> Function()? configureAudioSession,
    Future<void> Function()? deactivateAudioSession,
  }) : _channel = channel ?? defaultChannel,
       _configureAudioSession =
           configureAudioSession ?? _defaultConfigureAudioSession,
       _deactivateAudioSession =
           deactivateAudioSession ?? _defaultDeactivateAudioSession;

  static const channelName = 'com.capyvibe.soundcore/background_playback';
  static const defaultChannel = MethodChannel(channelName);
  static final Map<String, BackgroundPlaybackService> _boundOwners = {};

  final MethodChannel _channel;
  final Future<void> Function() _configureAudioSession;
  final Future<void> Function() _deactivateAudioSession;
  bool _sessionConfigured = false;
  BackgroundPlaybackHandlers? _handlers;

  static Future<void> _defaultConfigureAudioSession() async {
    final session = await AudioSession.instance;
    await session.configure(const AudioSessionConfiguration.speech());
  }

  static Future<void> _defaultDeactivateAudioSession() async {
    final session = await AudioSession.instance;
    await session.setActive(false);
  }

  void bindHandlers(BackgroundPlaybackHandlers handlers) {
    _handlers = handlers;
    _boundOwners[_channel.name] = this;
    _channel.setMethodCallHandler(_handleMethodCall);
  }

  void unbindHandlers() {
    _handlers = null;
    if (identical(_boundOwners[_channel.name], this)) {
      _boundOwners.remove(_channel.name);
      _channel.setMethodCallHandler(null);
    }
  }

  Future<void> configureSession() async {
    if (_sessionConfigured) return;
    try {
      await _configureAudioSession();
      _sessionConfigured = true;
    } on MissingPluginException {
      // Tests or unsupported desktop platforms.
    } on PlatformException catch (error) {
      debugPrint('[BackgroundPlayback] AudioSession configure failed: $error');
    }
  }

  Future<void> updateState({
    required String title,
    String artist = '安克录音豆',
    required Duration duration,
    required Duration position,
    required bool playing,
    required double speed,
  }) async {
    try {
      await _channel.invokeMethod<void>('updateState', <String, Object>{
        'title': title,
        'artist': artist,
        'durationMs': duration.inMilliseconds < 0 ? 0 : duration.inMilliseconds,
        'positionMs': position.inMilliseconds < 0 ? 0 : position.inMilliseconds,
        'playing': playing,
        'speed': speed,
      });
    } on MissingPluginException {
      // macOS / tests without native channel.
    } on PlatformException catch (error) {
      debugPrint('[BackgroundPlayback] Could not update state: $error');
    }
  }

  Future<void> clear() async {
    try {
      await _channel.invokeMethod<void>('clear');
    } on MissingPluginException {
      // macOS / tests without native channel.
    } on PlatformException catch (error) {
      debugPrint('[BackgroundPlayback] Could not clear state: $error');
    }
    if (_sessionConfigured) {
      try {
        await _deactivateAudioSession();
      } on MissingPluginException {
        // Tests or unsupported desktop platforms.
      } on PlatformException catch (error) {
        debugPrint(
          '[BackgroundPlayback] AudioSession deactivate failed: $error',
        );
      }
    }
  }

  Future<void> _handleMethodCall(MethodCall call) async {
    final handlers = _handlers;
    if (handlers == null) return;
    switch (call.method) {
      case 'play':
        await handlers.onPlay();
      case 'pause':
        await handlers.onPause();
      case 'togglePlayPause':
        await handlers.onTogglePlayPause();
      case 'stop':
        await handlers.onStop();
      case 'seekBy':
        final args = call.arguments as Map<Object?, Object?>?;
        final deltaMs = (args?['deltaMs'] as num?)?.toInt() ?? 0;
        if (deltaMs != 0) {
          await handlers.onSeekBy(Duration(milliseconds: deltaMs));
        }
      case 'seekTo':
        final args = call.arguments as Map<Object?, Object?>?;
        final positionMs = (args?['positionMs'] as num?)?.toInt() ?? 0;
        await handlers.onSeekTo(
          Duration(milliseconds: positionMs < 0 ? 0 : positionMs),
        );
    }
  }
}
