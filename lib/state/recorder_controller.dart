import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:just_audio/just_audio.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../ai/soniox_stt.dart';
import '../ai/elevenlabs_stt.dart';
import '../ai/elevenlabs_stt_stream.dart';
import '../ai/moss_stt.dart';
import '../ai/soniox_stt_stream.dart';
import '../ai/soniox_languages.dart';
import '../ai/stt_types.dart';
import '../ai/apple_speech.dart';
import '../ai/speech_provider.dart';
import '../audio/audio_clip_service.dart';
import '../audio/audio_duration.dart';
import '../audio/ogg_opus.dart';
import '../audio/opus_pcm_decoder.dart';
import '../audio/opus_wave.dart';
import '../audio/recording_highlights.dart';
import '../ble/ble_service.dart';
import '../ble/ble_file_pull.dart';
import '../ble/realtime_stream.dart';
import '../ble/transfer_spool.dart';
import '../crypto/btsnoop_parser.dart';
import '../crypto/device_crypto.dart';
import '../platform/background_playback_service.dart';
import '../platform/background_sync_service.dart';
import '../protocol/commands.dart';
import '../protocol/frame.dart';
import '../protocol/models.dart';
import '../wifi/wifi_export_service.dart';
import 'app_settings_store.dart';
import 'device_store.dart';
import 'export_catalog.dart';
import 'local_deletion_store.dart';
import 'transcript_store.dart';
import 'recording.dart';
import 'moss_jobs.dart';

export '../audio/audio_clip_service.dart'
    show AudioClipRange, AudioClipResult, SavedAudioClip;
export 'device_store.dart' show DeviceAuthCredentials;
export '../crypto/btsnoop_parser.dart' show ExtractedBindingCredentials;
export 'recording.dart';
export '../ai/speech_provider.dart';

enum AppPhase { idle, scanning, connecting, ready, busy }

enum DeviceAuthState {
  unknown,
  unconfigured,
  authenticating,
  authenticated,
  failed,
  noBindingKey,
}

class RecorderController extends ChangeNotifier {
  static const _bleScanTimeout = Duration(seconds: 30);
  static const _boundReconnectDelays = <Duration>[
    Duration(seconds: 2),
    Duration(seconds: 5),
    Duration(seconds: 10),
    Duration(seconds: 30),
  ];

  RecorderController({
    BleService? ble,
    bool loadPersistedState = true,
    PersistedDeviceLoader? persistedDeviceLoader,
    AppleSpeechService? appleSpeech,
    SonioxSttService? sonioxSpeech,
    ElevenLabsSttService? elevenLabsSpeech,
    MossSttService? mossSpeech,
    MossJobStore? mossJobStore,
    BackgroundPlaybackService? backgroundPlayback,
    this.recordingShortcutScanTimeout = const Duration(seconds: 30),
    this.wifiSoftApStartupDelay = WifiExportService.softApStartupDelay,
  }) : _ble = ble ?? BleService(),
       _appleSpeech = appleSpeech ?? AppleSpeechService(),
       _sonioxStt = sonioxSpeech ?? SonioxSttService(),
       _elevenLabsStt = elevenLabsSpeech ?? ElevenLabsSttService(),
       _mossStt = mossSpeech ?? MossSttService(),
       _persistedDeviceLoader = persistedDeviceLoader ?? DeviceStore.load,
       _persistAuth = loadPersistedState,
       _backgroundPlayback = backgroundPlayback ?? BackgroundPlaybackService() {
    _subs.add(
      _ble.scanResults.listen((list) {
        devices = list;
        // If we have no saved unit yet, promote a bound D3200 from ads.
        if (lastKnownDevice == null) {
          for (final d in list) {
            if (d.isD3200 || d.looksLikeSoundcore) {
              if (d.isBoundAdvertised || bound) {
                lastKnownDevice = d;
                if (d.isBoundAdvertised) bound = true;
                activeDevice ??= d;
                unawaited(_persistDevice());
                break;
              }
            }
          }
        } else {
          // Refresh MAC/name from ads for the saved id.
          for (final d in list) {
            final saved = lastKnownDevice!;
            if (d.id == saved.id ||
                (d.macAddress != null && d.macAddress == saved.macAddress)) {
              lastKnownDevice = d;
              if (d.isBoundAdvertised) bound = true;
              if (!connected) activeDevice = d;
              break;
            }
          }
        }
        // Bound devices reconnect independently of the scan sheet. Previously
        // auto-connect only lived in that sheet, so a persisted bound device
        // stayed offline until the user opened it manually.
        unawaited(_tryAutoConnectBoundDevice(list));
        notifyListeners();
      }),
    );
    _subs.add(
      _ble.connectionState.listen((up) {
        connected = up;
        if (!up) {
          final wifiHandoff = isWifiExportSession || _wifiExportStarting;
          // Ignore transient "not ready" while a connect attempt is still running.
          // Emitting false mid-GATT used to force phase=idle and re-enable multi-tap.
          if (phase == AppPhase.connecting || _ble.isConnecting) {
            notifyListeners();
            return;
          }
          phase = wifiHandoff ? AppPhase.busy : AppPhase.idle;
          // Keep lastKnown* + bound + activeDevice for Device-tab offline UI.
          if (info != null) lastKnownInfo = info;
          if (activeDevice != null) lastKnownDevice = activeDevice;
          info = null;
          files = [];
          selectedFileIds.clear();
          selecting = false;
          recording = false;
          _snapshotLiveText();
          _currentRecording?.active = false;
          _recordWireStatus = 0;
          if (!wifiHandoff) {
            encryptReady = false;
            _crypto.resetSession();
            _crypto.clearBindSession();
            _encryptCompleter = null;
            _resetAuthSessionState();
          }
          _stopBatteryPoll();
          _fileListPageTimeout?.cancel();
          _loadingFileListPages = false;
          _useLegacyFileList = false;
          _cancelPendingControlWaiters();
          _completeFileRefresh();
          unawaited(_realtime.stop());
          realtimeState = const RealtimeStreamState();
          unawaited(_finishStreamStt());
          // Reconnect unexpected drops immediately, except for the expected
          // BLE→Wi-Fi handoff; that reconnect starts after transfer cleanup.
          if (bound &&
              !_explicitDisconnect &&
              !_userDisconnected &&
              !wifiHandoff) {
            _resetBoundReconnectBackoff();
            unawaited(startScan());
          }
          _explicitDisconnect = false;
        } else {
          _resetBoundReconnectBackoff();
          // Connected (or reconnected) — keep battery fresh while linked.
          // Also drop any stale "未连接"-type error a command fired mid-drop
          // (e.g. a battery poll racing the Wi‑Fi SoftAP handoff) — it no
          // longer reflects reality and would otherwise stick around
          // forever next to a now-online status pill.
          errorMessage = null;
          _startBatteryPoll();
        }
        notifyListeners();
      }),
    );
    _subs.add(_ble.packets.listen(_onPacket));
    _subs.add(
      _ble.logs.listen((m) {
        logs = [m, ...logs].take(80).toList();
        notifyListeners();
      }),
    );

    _wifi = WifiExportService(
      blePackets: _ble.packets,
      bleWrite: _ble.writeCommand,
      crypto: _crypto,
    );
    _realtime = RealtimeBleStream(
      packets: _ble.packets,
      write: _ble.writeCommand,
      crypto: _crypto,
      onDecryptedFrame: _onRealtimeOpusFrame,
      onTransferActiveChanged: _onRealtimeConsumerChanged,
    );
    _blePull = BleFilePull(
      packets: _ble.packets,
      write: _ble.writeCommand,
      crypto: _crypto,
      onTransferActiveChanged: _onBlePullConsumerChanged,
    );
    _subs.add(
      _wifi.progress.listen((p) {
        exportProgress = p;
        notifyListeners();
      }),
    );
    _subs.add(_realtime.stateStream.listen(_onRealtimeState));
    _wirePlayer();
    _mossJobs = MossJobQueue(
      service: _mossStt,
      store: mossJobStore ?? MossJobStore(inMemory: !loadPersistedState),
      apiKey: () => _mossStt.apiKey,
      canStart: () => !_disposed && _fileJobKey == null && !_liveProcessing,
      onChanged: notifyListeners,
      onResult: (job, result) async {
        await _transcriptsLoaded;
        if (_disposed || job.discarded) return;
        if (!await File(job.path).exists()) throw const MossException('audio');
        final path =
            recordingView(RecordingReference(path: job.path)).path ?? job.path;
        if (_disposed || job.discarded) return;
        rememberTranscript(
          path,
          result.text,
          provider: SttProvider.moss,
          sourceLanguage: result.language ?? 'auto',
        );
        await _persistTranscripts(strict: true);
        final session = _sessionForReference(RecordingReference(path: path));
        if (session != null) {
          session.error = null;
          session.text = result.text;
        }
      },
    );
    _settingsReady = !loadPersistedState;
    _settingsLoaded = loadPersistedState
        ? _loadPersistedSettings().whenComplete(() => _settingsReady = true)
        : Future<void>.value();
    if (loadPersistedState) {
      unawaited(_settingsLoaded);
      unawaited(_loadLocalExports());
      _deletionsLoaded = _loadPersistedDeletions();
      _transcriptsLoaded = _loadPersistedTranscripts();
      unawaited(
        Future.wait([
          _settingsLoaded,
          _transcriptsLoaded,
        ]).then((_) => _mossJobs.load()),
      );
    }
    if (loadPersistedState || persistedDeviceLoader != null) {
      _persistedDeviceLoaded = _loadPersistedDevice();
      unawaited(_persistedDeviceLoaded);
    } else {
      _persistedDeviceLoaded = Future<void>.value();
    }
  }

  String? get mossApiKeyStored => _mossStt.apiKeyOverride;
  bool get mossConfigured => _mossStt.apiKey != null;
  String? get mossRecoveryError => _mossJobs.loadError;

  Future<void> validateAndSaveMossApiKey(String key) async {
    final candidate = key.trim();
    if (candidate.isEmpty) throw const MossException('credentials');
    await _mossStt.validateKey(candidate);
    if (_disposed) return;
    final previous = _mossStt.apiKeyOverride;
    _mossStt.apiKeyOverride = candidate;
    try {
      await _persistSettings(strict: true);
    } catch (_) {
      _mossStt.apiKeyOverride = previous;
      rethrow;
    }
    notifyListeners();
  }

  void clearMossApiKey() {
    _mossStt.apiKeyOverride = null;
    unawaited(_persistSettings());
    notifyListeners();
  }

  Future<void> _enqueueMossRecording(
    _RecordingSession owner,
    String path,
  ) async {
    if (_disposed ||
        owner.active ||
        owner.paused ||
        !owner.ended ||
        _finalizingRecordings.contains(_recordingKey(path: path)) ||
        owner.configuration.provider != SttProvider.moss ||
        !owner.configuration.enabled ||
        !_isConfigured(owner.configuration)) {
      return;
    }
    try {
      await _mossJobs.enqueue(
        _recordingKey(path: path),
        path,
        key: owner.configuration.mossKey,
      );
    } catch (_) {
      owner.error = '无法保存转写任务，请在录音详情中重试';
      notifyListeners();
    }
  }

  Future<void> _loadPersistedSettings() async {
    final s = await AppSettingsStore.load();
    if (s.sonioxApiKey != null) _sonioxStt.apiKeyOverride = s.sonioxApiKey;
    _mossStt.apiKeyOverride = s.mossApiKey;
    _elevenLabsStt.apiKeyOverride = s.elevenLabsApiKey;
    autoTranscribe = s.autoTranscribe;
    autoRealtime = s.autoRealtime;
    transcriptLanguage = s.transcriptLanguage;
    appleSourceLanguage = s.appleSourceLanguage;
    translationTargetLanguage = s.translationTargetLanguage;
    ownerLanguage = isSonioxLanguage(s.ownerLanguage)
        ? s.ownerLanguage.toLowerCase()
        : 'zh';
    guestLanguage = isSonioxLanguage(s.guestLanguage)
        ? s.guestLanguage.toLowerCase()
        : 'en';
    if (ownerLanguage == guestLanguage) {
      ownerLanguage = 'zh';
      guestLanguage = 'en';
    }
    sttMode = autoTranscribe ? s.sttMode : SttDisplayMode.transcription;
    await refreshAppleCapabilities();
    if (_disposed) return;
    speechProvider = initialSpeechProvider(
      saved: s.speechProvider,
      appleSupported: appleCapabilities.supported,
      sonioxConfigured: _sonioxStt.isConfigured,
    );
    if (!speechProvider.supportsTranslation ||
        (speechProvider == SttProvider.apple &&
            sttMode == SttDisplayMode.conversation)) {
      sttMode = SttDisplayMode.transcription;
    }
    if (s.speechProvider == null) unawaited(_persistSettings());
    notifyListeners();
  }

  Future<void> _persistSettings({bool strict = false}) async {
    await AppSettingsStore.save(
      AppSettings(
        speechProvider: speechProvider,
        appleSourceLanguage: appleSourceLanguage,
        sonioxApiKey: _sonioxStt.apiKeyOverride,
        mossApiKey: _mossStt.apiKeyOverride,
        elevenLabsApiKey: _elevenLabsStt.apiKeyOverride,
        autoTranscribe: autoTranscribe,
        autoRealtime: autoRealtime,
        transcriptLanguage: transcriptLanguage,
        sttMode: sttMode,
        translationTargetLanguage: translationTargetLanguage,
        ownerLanguage: ownerLanguage,
        guestLanguage: guestLanguage,
      ),
      strict: strict,
    );
  }

  bool get appleSpeechReady =>
      appleSourceLanguage.isNotEmpty &&
      appleCapabilities.supported &&
      appleCapabilities.speechStatus == SpeechResourceStatus.ready &&
      !appleCapabilitiesLoading;

  bool get appleTranslationAvailable =>
      appleSourceLanguage.isNotEmpty &&
      appleCapabilities.supported &&
      appleCapabilities.translationStatus == SpeechResourceStatus.ready &&
      !appleCapabilitiesLoading;

  bool get conversationModeAvailable =>
      autoTranscribe && speechProvider == SttProvider.soniox;

  Future<void> refreshAppleCapabilities() async {
    final revision = ++_capabilityRevision;
    appleCapabilitiesLoading = true;
    appleSetupError = null;
    notifyListeners();
    try {
      var result = await _appleSpeech.capabilities(
        sourceLanguage: appleSourceLanguage.isEmpty
            ? null
            : appleSourceLanguage,
        targetLanguage: translationTargetLanguage,
      );
      if (_disposed || revision != _capabilityRevision) return;
      if (appleSourceLanguage.isEmpty &&
          result.suggestedSourceLanguage != null) {
        appleSourceLanguage = result.suggestedSourceLanguage!;
        result = await _appleSpeech.capabilities(
          sourceLanguage: appleSourceLanguage,
          targetLanguage: translationTargetLanguage,
        );
        if (_disposed || revision != _capabilityRevision) return;
      }
      appleCapabilities = result;
    } catch (error) {
      if (_disposed || revision != _capabilityRevision) return;
      appleCapabilities = const AppleSpeechCapabilities.unsupported();
      appleSetupError = _speechErrorMessage(error);
    } finally {
      if (!_disposed && revision == _capabilityRevision) {
        appleCapabilitiesLoading = false;
        notifyListeners();
      }
    }
  }

  Future<void> prepareAppleLanguages() async {
    if (appleLanguagePreparationBusy) return;
    if (appleSourceLanguage.isEmpty) {
      appleSetupError = '请选择录音语言';
      notifyListeners();
      return;
    }
    appleLanguagePreparationBusy = true;
    appleSetupError = null;
    notifyListeners();
    try {
      await _appleSpeech.prepareLanguages(
        sourceLanguage: appleSourceLanguage,
        targetLanguage: translationTargetLanguage,
      );
      if (_disposed) return;
      await refreshAppleCapabilities();
      await _persistSettings();
    } catch (error) {
      if (!_disposed) {
        // Speech may have installed even if the optional translation pair failed.
        await refreshAppleCapabilities();
        appleSetupError = _speechErrorMessage(error);
      }
    } finally {
      if (!_disposed) {
        appleLanguagePreparationBusy = false;
        notifyListeners();
      }
    }
  }

  void setSpeechProvider(SttProvider provider) {
    if (provider == speechProvider) return;
    speechProvider = provider;
    if (!provider.supportsTranslation ||
        (provider == SttProvider.apple &&
            sttMode == SttDisplayMode.conversation)) {
      sttMode = SttDisplayMode.transcription;
    }
    notifyListeners();
    unawaited(_persistSettings());
    if (provider == SttProvider.apple) unawaited(refreshAppleCapabilities());
  }

  void setAppleSourceLanguage(String language) {
    final code = language.trim();
    if (appleSourceLanguage == code) return;
    appleSourceLanguage = code;
    unawaited(refreshAppleCapabilities());
    unawaited(_persistSettings());
  }

  _SpeechConfiguration get _settingsConfiguration => _SpeechConfiguration(
    provider: speechProvider,
    sourceLanguage: speechProvider == SttProvider.apple
        ? appleSourceLanguage
        : transcriptLanguage,
    targetLanguage: translationTargetLanguage,
    ownerLanguage: ownerLanguage,
    guestLanguage: guestLanguage,
    mode: !speechProvider.supportsTranslation
        ? SttDisplayMode.transcription
        : sttMode,
    enabled: autoTranscribe,
    appleReady: appleSpeechReady,
    appleTranslationReady: appleTranslationAvailable,
    sonioxKey: _sonioxStt.apiKey,
    mossKey: _mossStt.apiKey,
    elevenLabsKey: _elevenLabsStt.apiKey,
  );

  _RecordingSession? get _currentRecording =>
      _recordingSessions[_currentSessionId];
  bool get _liveProcessing =>
      recording ||
      realtimeState.active ||
      streamingSttActive ||
      _streamSttStarting ||
      (_currentRecording?.finalizing ?? false);
  // Final BLE/file callbacks can arrive after capture and stream flags clear.
  // They still belong to this take and must never adopt the next provider.
  _SpeechConfiguration get _activeConfiguration =>
      _liveConfiguration ?? _settingsConfiguration;
  bool _isConfigured(_SpeechConfiguration config) => switch (config.provider) {
    SttProvider.apple => config.appleReady && config.sourceLanguage.isNotEmpty,
    SttProvider.moss => config.mossKey?.isNotEmpty == true,
    SttProvider.soniox => config.sonioxKey?.isNotEmpty == true,
    SttProvider.elevenlabs => config.elevenLabsKey?.isNotEmpty == true,
  };
  bool get _activeSttConfigured => _isConfigured(_activeConfiguration);
  bool get _activeAutoTranscribe => _activeConfiguration.enabled;
  String get activeTranslationTargetLanguage =>
      _activeConfiguration.targetLanguage;
  String get activeOwnerLanguage => _activeConfiguration.ownerLanguage;
  String get activeGuestLanguage => _activeConfiguration.guestLanguage;

  RecordingReference? get currentRecordingReference {
    final session = _currentRecording;
    if (session == null) return null;
    return RecordingReference(
      sessionId: session.id,
      fileId: session.fileId,
      path: session.path,
    );
  }

  String _recordingKey({int? fileId, String? path}) {
    final id = fileId ?? (path == null ? null : fileIdFromPath(path));
    return id == null ? 'path:$path' : 'file:$id';
  }

  String _referenceKey(RecordingReference ref) {
    final session = _recordingSessions[ref.sessionId];
    return _recordingKey(
      fileId: session?.fileId ?? ref.fileId,
      path: session?.path ?? ref.path,
    );
  }

  _RecordingSession? _sessionForReference(RecordingReference ref) {
    if (ref.sessionId != null) return _recordingSessions[ref.sessionId];
    final id =
        ref.fileId ?? (ref.path == null ? null : fileIdFromPath(ref.path!));
    for (final session in _recordingSessions.values.toList().reversed) {
      if (id != null && session.fileId == id ||
          ref.path != null && session.path == ref.path) {
        return session;
      }
    }
    return null;
  }

  RecordingViewData recordingView(RecordingReference ref) {
    final session = _sessionForReference(ref);
    final id =
        session?.fileId ??
        ref.fileId ??
        (ref.path == null ? null : fileIdFromPath(ref.path!));
    var path = id == null ? null : localPathsByFileId[id];
    if (path == null && id != null) {
      for (final candidate in exportedPaths) {
        if (fileIdFromPath(candidate) == id) {
          path = candidate;
          break;
        }
      }
    }
    path ??= session?.path ?? ref.path;
    final key = _recordingKey(fileId: id, path: path);
    final metadata = _transcriptMetadata[key];
    final stored = path == null
        ? (id == null ? null : transcriptForFileId(id))
        : transcriptForPath(path);
    final current = session != null && session.id == _currentSessionId;
    final readingLive = current && (session.active || session.finalizing);
    final text = readingLive ? session.text : (stored ?? session?.text ?? '');
    final savedTranslation = _recordingTranslations[key];
    final translated = readingLive
        ? session.translation
        : (savedTranslation?.sourceRevision == metadata?.revision
              ? savedTranslation
              : null);
    final label = path == null ? '' : ExportCatalog.editableLabelFromPath(path);
    final title = label.isNotEmpty
        ? label
        : id == null
        ? '当前录音'
        : _recordingDateTitle(id);
    return RecordingViewData(
      reference: RecordingReference(
        sessionId: ref.sessionId,
        fileId: id,
        path: path,
      ),
      path: path,
      title: title,
      text: text,
      translation: translated ?? (stored == null ? session?.translation : null),
      sourceLanguage:
          metadata?.sourceLanguage ?? session?.configuration.sourceLanguage,
      mode: session?.configuration.mode ?? SttDisplayMode.transcription,
      provider:
          metadata?.provider ??
          session?.configuration.provider ??
          speechProvider,
      transcriptionEnabled: session?.configuration.enabled ?? autoTranscribe,
      speechReady: _isConfigured(
        session?.configuration ?? _settingsConfiguration,
      ),
      live: current && recording,
      paused: session?.paused ?? false,
      audioLocked:
          (current && (recording || session.finalizing)) ||
          _isRecordingAudioLocked(id, path),
      processing:
          _fileJobKey == key ||
          session?.finalizing == true ||
          (_mossJobs.forRecording(key)?.pending ?? false) ||
          _mossJobs.active?.recordingKey == key,
      error:
          _recordingErrors[key] ??
          _mossJobs.forRecording(key)?.error ??
          session?.error,
      progress: _fileJobKey == key
          ? fileTranscriptionProgress
          : _mossJobs.forRecording(key)?.progress,
    );
  }

  String _recordingDateTitle(int id) {
    final date = DateTime.fromMillisecondsSinceEpoch(id * 1000);
    String pad(int value) => value.toString().padLeft(2, '0');
    return '${date.year}/${pad(date.month)}/${pad(date.day)} ${pad(date.hour)}:${pad(date.minute)}';
  }

  bool _isRecordingAudioLocked(int? id, String? path) {
    final current = _currentRecording;
    final matches =
        current != null &&
        ((id != null && current.fileId == id) ||
            (path != null && current.path == path));
    return matches &&
            (recording || realtimeState.active || current.finalizing) ||
        (id != null && recording && realtimeState.fileId == id) ||
        _finalizingRecordings.contains(_recordingKey(fileId: id, path: path));
  }

  void _requireFinishedRecording(String path) {
    if (_isRecordingAudioLocked(fileIdFromPath(path), path)) {
      throw StateError('录音保存后再试');
    }
  }

  bool get fileProcessingBusy =>
      _fileJobKey != null || _mossJobs.busy || _liveProcessing;

  void _bindCurrentRecording({int? fileId, String? path}) {
    final session = _currentRecording;
    if (session == null) return;
    // A previous take can finish asynchronously after the next one starts.
    if (session.fileId != null && fileId != null && session.fileId != fileId) {
      return;
    }
    session.fileId ??= fileId ?? (path == null ? null : fileIdFromPath(path));
    if (path != null) session.path = path;
  }

  void _snapshotLiveText() {
    final session = _currentRecording;
    if (session == null) return;
    session.text =
        (transcriptPartial?.isNotEmpty == true
                ? transcriptPartial!
                : transcript)
            .trim();
    session.error = transcriptError;
    final turns = translationTurns.where((turn) => turn.text.trim().isNotEmpty);
    if (turns.isNotEmpty) {
      session.translation = RecordingTranslation(
        text: turns.map((turn) => turn.text.trim()).join('\n\n'),
        sourceLanguage: session.configuration.sourceLanguage,
        targetLanguage: session.configuration.targetLanguage,
        provider: session.configuration.provider,
        sourceRevision: 0,
      );
    }
  }

  void _saveLiveRecording(_RecordingSession session, {String? path}) {
    final destination = path ?? session.path;
    if (destination == null || session.text.isEmpty) return;
    session.path = destination;
    rememberTranscript(
      destination,
      session.text,
      provider: session.configuration.provider,
      sourceLanguage: session.configuration.sourceLanguage,
    );
    final translated = session.translation;
    if (translated != null) {
      final key = _recordingKey(path: destination);
      _recordingTranslations[key] = RecordingTranslation(
        text: translated.text,
        sourceLanguage: translated.sourceLanguage,
        targetLanguage: translated.targetLanguage,
        provider: translated.provider,
        sourceRevision: _transcriptMetadata[key]!.revision,
      );
      unawaited(_persistTranscripts());
    }
  }

  String _speechErrorMessage(Object error) {
    if (error is MossException) return error.message;
    if (error is ElevenLabsException) return error.message;
    final code = error is PlatformException ? error.code : error.toString();
    return switch (code) {
      'unsupported' => '此设备不支持设备端处理，请在设置中选择云端语音服务',
      'language_unsupported' => '不支持此语言，请更换语言',
      'resources_missing' => '请在设置中下载所需语言',
      'cancelled' => '处理已取消，可重试',
      'busy' => '请等待当前处理完成后重试',
      'audio_invalid' => '无法读取录音，请重新下载',
      _ => '处理失败，请重试',
    };
  }

  Future<void> _loadPersistedDevice() async {
    if (_persistAuth) {
      final savedAuth = await DeviceStore.loadAuth();
      if (!_disposed && savedAuth != null) {
        authCredentials = savedAuth;
        if (authState == DeviceAuthState.unconfigured ||
            authState == DeviceAuthState.unknown) {
          authState = DeviceAuthState.unknown;
        }
        notifyListeners();
      }
    }
    final saved = await _persistedDeviceLoader();
    if (saved.device == null && !saved.bound) return;
    lastKnownDevice = saved.device;
    lastKnownInfo = saved.info;
    if (saved.bound) bound = true;
    // Surface on Device tab even before this session connects.
    activeDevice ??= lastKnownDevice;
    notifyListeners();
    if (saved.bound && saved.device != null) {
      unawaited(_startBoundDeviceReconnect());
    }
  }

  Future<void> _startBoundDeviceReconnect() async {
    if (connected ||
        phase == AppPhase.scanning ||
        phase == AppPhase.connecting ||
        _ble.isConnecting) {
      return;
    }
    statusMessage = '正在自动连接已绑定设备…';
    await startScan();
  }

  /// Handle the one-shot action exposed through the iOS Action Button.
  ///
  /// Repeated invocations coalesce while a request is pending or sending. A
  /// request is never retained beyond its reconnect attempt, preventing a
  /// later unrelated auto-reconnect from unexpectedly starting a recording.
  Future<void> requestRecordingFromShortcut() async {
    shortcutNavigationRevision++;
    notifyListeners();

    if (_recordingShortcutPending || _recordingShortcutStarting) return;
    if (recording) {
      statusMessage = '录音中';
      errorMessage = null;
      notifyListeners();
      return;
    }
    if (isWifiExportSession || isExporting) {
      _failRecordingShortcut('正在导出录音，暂时无法开始新的录音');
      return;
    }

    _recordingShortcutPending = true;
    statusMessage = connected ? '正在开始快捷录音…' : '快捷录音：正在准备连接…';
    errorMessage = null;
    notifyListeners();

    await _persistedDeviceLoaded;
    if (!_recordingShortcutPending) return;

    if (recording) {
      _finishRecordingShortcut();
      statusMessage = '录音中';
      notifyListeners();
      return;
    }

    if (connected && _ble.isConnected) {
      if (blocksRecordingControl) {
        _failRecordingShortcut('设备正忙，请稍后再按一次操作按钮');
        return;
      }
      await _runPendingRecordingShortcutIfReady();
      return;
    }

    if (!bound || lastKnownDevice == null) {
      _failRecordingShortcut('未找到已绑定的录音豆，请先在应用中连接设备');
      return;
    }

    statusMessage = '快捷录音：正在连接 ${lastKnownDevice!.displayName}…';
    _startRecordingShortcutScanTimeout();
    if (phase == AppPhase.connecting || _ble.isConnecting) {
      _recordingShortcutConnecting = true;
      _recordingShortcutTimer?.cancel();
      _recordingShortcutTimer = null;
    }
    notifyListeners();

    if (phase != AppPhase.scanning &&
        phase != AppPhase.connecting &&
        !_ble.isConnecting) {
      await startScan();
      if (_recordingShortcutPending &&
          !connected &&
          phase == AppPhase.idle &&
          errorMessage != null) {
        _failRecordingShortcut(errorMessage!);
      }
    }
  }

  void _startRecordingShortcutScanTimeout() {
    _recordingShortcutTimer?.cancel();
    _recordingShortcutTimer = Timer(recordingShortcutScanTimeout, () {
      if (!_recordingShortcutPending || _recordingShortcutConnecting) return;
      _failRecordingShortcut('未在 30 秒内找到已绑定的录音豆，请靠近设备后重试');
    });
  }

  void _finishRecordingShortcut() {
    _recordingShortcutPending = false;
    _recordingShortcutConnecting = false;
    _recordingShortcutTimer?.cancel();
    _recordingShortcutTimer = null;
  }

  void _failRecordingShortcut(String message) {
    _finishRecordingShortcut();
    statusMessage = '快捷录音未开始';
    errorMessage = message;
    notifyListeners();
  }

  /// Returns null when there was no shortcut request, true for success/no-op,
  /// and false when the BLE start command failed.
  Future<bool?> _runPendingRecordingShortcutIfReady() async {
    if (!_recordingShortcutPending || _recordingShortcutStarting) return null;
    if (recording) {
      _finishRecordingShortcut();
      statusMessage = '录音中';
      notifyListeners();
      return true;
    }
    if (!connected || !_ble.isConnected) return null;
    if (isWifiExportSession || isExporting) {
      _failRecordingShortcut('正在导出录音，暂时无法开始新的录音');
      return false;
    }
    if (blocksRecordingControl) {
      _failRecordingShortcut('设备正忙，请稍后再按一次操作按钮');
      return false;
    }

    _finishRecordingShortcut();
    _recordingShortcutStarting = true;
    try {
      final started = await _startRecordChecked();
      if (!started) {
        statusMessage = '快捷录音未开始';
        notifyListeners();
      }
      return started;
    } finally {
      _recordingShortcutStarting = false;
    }
  }

  Future<void> _tryAutoConnectBoundDevice(List<ScannedDevice> scanned) async {
    if (!bound ||
        connected ||
        phase == AppPhase.connecting ||
        _ble.isConnecting) {
      return;
    }
    final saved = lastKnownDevice;
    if (saved == null) return;

    ScannedDevice? target;
    for (final candidate in scanned) {
      final sameId = candidate.id == saved.id;
      final sameMac =
          saved.macAddress != null &&
          candidate.macAddress != null &&
          candidate.macAddress == saved.macAddress;
      if (sameId || sameMac) {
        target = candidate;
        break;
      }
    }
    if (target == null) return;

    await connect(target);
  }

  Future<void> _persistDevice() async {
    final d = activeDevice ?? lastKnownDevice;
    if (d == null && !bound) {
      await DeviceStore.clear();
      return;
    }
    await DeviceStore.save(
      bound: bound,
      device: d,
      info: info ?? lastKnownInfo,
    );
  }

  Future<void> _loadPersistedTranscripts() async {
    final saved = await TranscriptStore.load();
    // Merge so a transcript completed during startup is never overwritten.
    for (final entry in saved.byPath.entries) {
      transcriptsByPath.putIfAbsent(entry.key, () => entry.value);
    }
    for (final entry in saved.byFileId.entries) {
      transcriptsByFileId.putIfAbsent(entry.key, () => entry.value);
    }
    for (final entry in saved.aliasesByPath.entries) {
      speakerAliasesByPath.putIfAbsent(
        entry.key,
        () => Map<String, String>.from(entry.value),
      );
    }
    for (final entry in saved.aliasesByFileId.entries) {
      speakerAliasesByFileId.putIfAbsent(
        entry.key,
        () => Map<String, String>.from(entry.value),
      );
    }
    for (final entry in saved.metadata.entries) {
      _transcriptMetadata.putIfAbsent(entry.key, () => entry.value);
    }
    for (final entry in saved.translations.entries) {
      final metadata = _transcriptMetadata[entry.key];
      if (metadata?.revision == entry.value.sourceRevision) {
        _recordingTranslations.putIfAbsent(entry.key, () => entry.value);
      }
    }
    notifyListeners();
  }

  Future<void> _loadPersistedDeletions() async {
    final saved = await LocalDeletionStore.load();
    if (_disposed) return;
    locallyDeletedFileIds.addAll(saved);
    notifyListeners();
  }

  Future<void> _persistLocalDeletions() async {
    await _deletionsLoaded;
    await LocalDeletionStore.save(locallyDeletedFileIds);
  }

  Future<void> _persistTranscripts({bool strict = false}) async {
    await _transcriptsLoaded;
    await TranscriptStore.save(
      byPath: transcriptsByPath,
      byFileId: transcriptsByFileId,
      aliasesByPath: speakerAliasesByPath,
      aliasesByFileId: speakerAliasesByFileId,
      metadata: _transcriptMetadata,
      translations: _recordingTranslations,
      strict: strict,
    );
  }

  void _onRealtimeState(RealtimeStreamState s) {
    if (s.fileId != null || s.path != null) {
      final owner = _sessionForReference(
        RecordingReference(fileId: s.fileId, path: s.path),
      );
      if (owner != null && owner.id != _currentSessionId) {
        if (s.path != null && s.bytesReceived > 0 && !s.active) {
          _registerExportedPaths([s.path!]);
          _saveLiveRecording(owner, path: s.path);
          final key = _recordingKey(path: s.path);
          _finalizingRecordings.add(key);
          unawaited(
            _convertExportToWav(s.path!).whenComplete(() {
              _finalizingRecordings.remove(key);
              unawaited(_enqueueMossRecording(owner, s.path!));
              notifyListeners();
            }),
          );
        }
        notifyListeners();
        return;
      }
    }
    final wasActive = realtimeState.active;
    realtimeState = s;
    _bindCurrentRecording(fileId: s.fileId, path: s.path);
    if (s.path != null && s.bytesReceived > 0) {
      final path = s.path!;
      _registerExportedPaths([path]);
      // Prefer low-latency PCM stream STT; fall back to rolling Ogg batch.
      if (s.active &&
          _activeAutoTranscribe &&
          !_streamSttPreferred &&
          _activeConfiguration.provider == SttProvider.soniox &&
          !sonioxTranslationModeActive) {
        unawaited(
          _maybeTranscribeRolling(path, s.bytesReceived, finalPass: false),
        );
      }
    }
    // When a session finishes with data, keep path listed for playback + final STT.
    if (!s.active && s.path != null && s.bytesReceived > 0) {
      final finishedPath = s.path!;
      final finishedKey = _recordingKey(path: finishedPath);
      _finalizingRecordings.add(finishedKey);
      unawaited(
        _convertExportToWav(finishedPath).whenComplete(() {
          _finalizingRecordings.remove(finishedKey);
          final owner = _sessionForReference(
            RecordingReference(path: finishedPath),
          );
          if (owner?.configuration.provider == SttProvider.moss) {
            owner!.finalizing = false;
            unawaited(_enqueueMossRecording(owner, finishedPath));
          }
          notifyListeners();
        }),
      );
      statusMessage =
          '实时录音已保存 ${s.path!.split('/').last}（${(s.bytesReceived / 1024).toStringAsFixed(1)} KB）';
      // Attach any live transcript we already have to this file card.
      final session = _sessionForReference(
        RecordingReference(fileId: s.fileId, path: s.path),
      );
      if (session != null) {
        if (session.id == _currentSessionId) _snapshotLiveText();
        _saveLiveRecording(session, path: s.path);
      }
      if (_activeAutoTranscribe && _recordWireStatus != 2) {
        if (_streamSttPreferred) {
          unawaited(_finishStreamStt(bindPath: s.path));
        } else if (_activeConfiguration.provider == SttProvider.soniox) {
          unawaited(
            _maybeTranscribeRolling(s.path!, s.bytesReceived, finalPass: true),
          );
        }
      }
    } else if (wasActive && !s.active) {
      unawaited(_finishStreamStt(bindPath: s.path));
      _scheduleAutoTransferMissing();
    }
    notifyListeners();
  }

  /// Store per-file transcript so Home list can show text (not just a button).
  void rememberTranscript(
    String path,
    String text, {
    SttProvider? provider,
    String? sourceLanguage,
  }) {
    final t = normalizeSttText(text);
    if (path.isEmpty || t.isEmpty) return;
    final key = _recordingKey(path: path);
    final previous = _rawTranscriptForPath(path);
    final metadata = _transcriptMetadata[key];
    final changed =
        previous != t ||
        metadata == null ||
        (sourceLanguage != null && sourceLanguage != metadata.sourceLanguage);
    if (changed) {
      _clearSpeakerAliases(path);
      _recordingTranslations.remove(key);
    }
    _transcriptMetadata[key] = TranscriptMetadata(
      provider: provider ?? metadata?.provider ?? SttProvider.soniox,
      sourceLanguage: sourceLanguage ?? metadata?.sourceLanguage,
      revision: (metadata?.revision ?? 0) + (changed ? 1 : 0),
    );
    transcriptsByPath[path] = t;
    // Also index by file id when known.
    final id = fileIdFromPath(path);
    if (id != null) transcriptsByFileId[id] = t;
    unawaited(_persistTranscripts());
  }

  String? transcriptForPath(String path) {
    final raw = _rawTranscriptForPath(path);
    if (raw == null) return null;
    return applyTranscriptSpeakerAliases(
      normalizeSttText(raw),
      _speakerAliasesForPath(path),
    );
  }

  String? _rawTranscriptForPath(String path) {
    final direct = transcriptsByPath[path];
    if (direct != null && direct.isNotEmpty) return direct;
    final id = fileIdFromPath(path);
    if (id != null) {
      final byId = transcriptsByFileId[id];
      if (byId != null && byId.isNotEmpty) return byId;
    }
    // Only mirror *live* draft onto the newest export while a session is active.
    // Avoids showing a previous take's text on the file list after a new start.
    if (isLiveSession &&
        _currentRecording != null &&
        (fileIdFromPath(path) == _currentRecording!.fileId ||
            path == _currentRecording!.path)) {
      final live = transcript.trim();
      if (live.isNotEmpty) return live;
      final partial = transcriptPartial?.trim();
      if (partial != null && partial.isNotEmpty) return partial;
    }
    return null;
  }

  String? transcriptForFileId(int fileId) {
    final raw = transcriptsByFileId[fileId];
    if (raw == null) return null;
    return applyTranscriptSpeakerAliases(
      normalizeSttText(raw),
      speakerAliasesByFileId[fileId] ?? const {},
    );
  }

  List<TranscriptSpeaker> transcriptSpeakersForPath(String path) {
    final raw = _rawTranscriptForPath(path);
    if (raw == null) return const [];
    return extractTranscriptSpeakers(
      normalizeSttText(raw),
      aliases: _speakerAliasesForPath(path),
    );
  }

  Future<void> renameTranscriptSpeaker(
    String path,
    String speakerId,
    String value,
  ) async {
    final id = speakerId.trim();
    final raw = _rawTranscriptForPath(path);
    if (id.isEmpty ||
        raw == null ||
        !extractTranscriptSpeakers(
          normalizeSttText(raw),
        ).any((speaker) => speaker.id == id)) {
      throw ArgumentError('说话人不存在');
    }

    var alias = value.trim();
    alias = alias.replaceFirst(RegExp(r'[:：]\s*$'), '').trimRight();
    if (alias.isEmpty) throw ArgumentError('请输入说话人姓名');
    if (alias.runes.length > 40) throw ArgumentError('说话人姓名不能超过 40 个字符');

    final defaultLabel = '说话人 $id';
    _setSpeakerAlias(speakerAliasesByPath, path, id, alias, defaultLabel);
    final fileId = fileIdFromPath(path);
    if (fileId != null) {
      _setSpeakerAlias(speakerAliasesByFileId, fileId, id, alias, defaultLabel);
    }
    notifyListeners();
    await _persistTranscripts();
  }

  Map<String, String> _speakerAliasesForPath(String path) {
    final direct = speakerAliasesByPath[path];
    if (direct != null) return direct;
    final id = fileIdFromPath(path);
    return id == null ? const {} : speakerAliasesByFileId[id] ?? const {};
  }

  void _setSpeakerAlias<K>(
    Map<K, Map<String, String>> aliasesByRecording,
    K recording,
    String speakerId,
    String alias,
    String defaultLabel,
  ) {
    if (alias == defaultLabel) {
      final aliases = aliasesByRecording[recording];
      aliases?.remove(speakerId);
      if (aliases?.isEmpty ?? false) aliasesByRecording.remove(recording);
      return;
    }
    aliasesByRecording.putIfAbsent(
      recording,
      () => <String, String>{},
    )[speakerId] = alias;
  }

  void _clearSpeakerAliases(String path) {
    speakerAliasesByPath.remove(path);
    final id = fileIdFromPath(path);
    if (id != null) speakerAliasesByFileId.remove(id);
  }

  /// Live BLE Opus frame → PCM16 → provider WS STT (when auto-transcribe on).
  void _onRealtimeOpusFrame(Uint8List frame) {
    if (_activeConfiguration.provider == SttProvider.moss ||
        !_activeAutoTranscribe ||
        !_activeSttConfigured ||
        _recordWireStatus == 2) {
      return;
    }
    if (!_preferStreamStt) return;
    if (!_opusPcm.ensureStarted()) {
      _preferStreamStt = false;
      if (sonioxTranslationModeActive) {
        transcriptError = '$_activeTranslationModeLabel无法启动实时音频解码';
        notifyListeners();
      }
      return;
    }
    final pcm = _opusPcm.decodeFrame(frame);
    if (pcm == null || pcm.isEmpty) return;
    pcmFramesDecoded = _opusPcm.framesDecoded;

    final session = _sttStream;
    if (session != null && session.isServerReady) {
      session.sendPcm(pcm);
      return;
    }
    // Buffer PCM while WS handshakes so early frames are not dropped.
    _pendingPcm.add(pcm);
    if (_pendingPcm.length > 16000 * 2 * 5) {
      // Cap ~5s pending to avoid RAM blow-up if WS never comes up.
      final all = _pendingPcm.toBytes();
      _pendingPcm.clear();
      _pendingPcm.add(Uint8List.sublistView(all, all.length ~/ 2));
    }
    unawaited(_ensureStreamStt());
  }

  /// Prefer PCM WS when decode works; false after hard stream failure → Ogg batch.
  bool get _streamSttPreferred =>
      _activeConfiguration.provider != SttProvider.moss &&
      _preferStreamStt &&
      _opusPcm.isReady &&
      _activeAutoTranscribe;

  Future<bool> _ensureStreamStt() async {
    if (_activeConfiguration.provider == SttProvider.moss ||
        !_activeAutoTranscribe ||
        !_activeSttConfigured ||
        !_preferStreamStt) {
      return false;
    }
    if (_sttStream != null && _sttStream!.isServerReady) {
      streamingSttActive = true;
      _flushPendingPcm();
      return true;
    }
    if (_streamSttStarting) return false;
    final config = _activeConfiguration;
    if (config.provider == SttProvider.apple &&
        config.mode == SttDisplayMode.translation &&
        !config.appleTranslationReady) {
      transcriptError = '请在设置中下载翻译语言';
      _snapshotLiveText();
      notifyListeners();
      // Recognition remains useful even if translation resources are missing.
    }
    if (!_opusPcm.ensureStarted()) {
      _preferStreamStt = false;
      if (sonioxTranslationModeActive) {
        transcriptError = '$_activeTranslationModeLabel无法启动实时音频解码';
        notifyListeners();
      }
      return false;
    }

    _streamSttStarting = true;
    final revision = ++_sttLifecycleRevision;
    SttStreamSession? session;
    StreamSubscription<SttStreamEvent>? subscription;
    try {
      final previousSession = _sttStream;
      final previousSubscription = _sttStreamSub;
      _sttStream = null;
      _sttStreamSub = null;
      await previousSubscription?.cancel();
      await previousSession?.close();
      await previousSession?.dispose();
      if (revision != _sttLifecycleRevision) return false;

      if (config.provider == SttProvider.apple) {
        await _fileCancellation;
        if (revision != _sttLifecycleRevision) return false;
      }

      session = _createStreamSession(config);
      subscription = session.events.listen((event) {
        if (revision == _sttLifecycleRevision) {
          _onSttStreamEvent(event);
        }
      });
      _sttStream = session;
      _sttStreamSub = subscription;
      await session.start();
      if (revision != _sttLifecycleRevision) return false;
      streamingSttActive = true;
      _preferStreamStt = true;
      transcriptError =
          config.provider == SttProvider.apple &&
              config.mode == SttDisplayMode.translation &&
              !config.appleTranslationReady
          ? '请在设置中下载翻译语言，下次录音生效'
          : null;
      statusMessage = '正在转写';
      _snapshotLiveText();
      _flushPendingPcm();
      notifyListeners();
      return true;
    } catch (e) {
      if (revision != _sttLifecycleRevision) return false;
      debugPrint('[STT] ${config.provider.name} stream start failed: $e');
      streamingSttActive = false;
      _preferStreamStt = false;
      _pendingPcm.clear();
      transcriptError = config.provider == SttProvider.apple
          ? _speechErrorMessage(e)
          : '实时转写失败，可在录音保存后重试';
      _snapshotLiveText();
      if (identical(_sttStream, session)) _sttStream = null;
      if (identical(_sttStreamSub, subscription)) _sttStreamSub = null;
      await subscription?.cancel();
      await session?.close();
      await session?.dispose();
      notifyListeners();
      return false;
    } finally {
      if (revision == _sttLifecycleRevision) {
        _streamSttStarting = false;
      }
    }
  }

  @visibleForTesting
  ElevenLabsChannelFactory? elevenLabsConnectForTesting;

  @visibleForTesting
  SttStreamSession createStreamSessionForTesting() =>
      _createStreamSession(_activeConfiguration);

  SttStreamSession _createStreamSession(_SpeechConfiguration config) {
    switch (config.provider) {
      case SttProvider.apple:
        return _appleSpeech.createStreamSession(
          sourceLanguage: config.sourceLanguage,
          targetLanguage:
              config.mode == SttDisplayMode.translation &&
                  config.appleTranslationReady
              ? config.targetLanguage
              : null,
        );
      case SttProvider.elevenlabs:
        return ElevenLabsSttStreamSession(
          apiKey: config.elevenLabsKey!,
          language: config.sourceLanguage,
          initialText: _currentRecording?.text ?? '',
          connect: elevenLabsConnectForTesting,
        );
      case SttProvider.moss:
        throw StateError('MOSS does not support streaming');
      case SttProvider.soniox:
        final communication = config.mode == SttDisplayMode.conversation;
        final translationConfig = switch (config.mode) {
          SttDisplayMode.transcription => const SonioxTranslationConfig.none(),
          SttDisplayMode.translation => SonioxTranslationConfig.oneWay(
            config.targetLanguage,
          ),
          SttDisplayMode.conversation => SonioxTranslationConfig.twoWay(
            config.ownerLanguage,
            config.guestLanguage,
          ),
        };
        return SonioxSttStreamSession(
          apiKey: config.sonioxKey!,
          sampleRate: 16000,
          languageHints: communication
              ? [config.ownerLanguage, config.guestLanguage]
              : (config.sourceLanguage == 'auto'
                    ? const []
                    : [config.sourceLanguage]),
          translation: translationConfig,
        );
    }
  }

  void _flushPendingPcm() {
    final session = _sttStream;
    if (session == null || !session.isServerReady) return;
    if (_pendingPcm.isEmpty) return;
    final buf = _pendingPcm.toBytes();
    _pendingPcm.clear();
    session.sendPcm(buf);
  }

  void _onSttStreamEvent(SttStreamEvent e) {
    final translationSnapshotUpdated =
        (translationModeActive || communicationModeActive) &&
        (e.type == 'partial' || e.type == 'done');
    if (translationSnapshotUpdated) {
      if (translationModeActive) {
        translationTurns = e.translationTurns
            .where(
              (turn) => turn.targetLanguage == activeTranslationTargetLanguage,
            )
            .toList(growable: false);
        pendingTranslationSource = e.pendingTranslationSource;
      } else if (communicationModeActive) {
        ownerTranslationTurns = e.translationTurns
            .where((turn) => turn.targetLanguage == activeOwnerLanguage)
            .toList(growable: false);
        guestTranslationTurns = e.translationTurns
            .where((turn) => turn.targetLanguage == activeGuestLanguage)
            .toList(growable: false);
      }
    }
    switch (e.type) {
      case 'partial':
        if (e.text.isEmpty) {
          if (translationSnapshotUpdated) {
            transcribing = true;
            _snapshotLiveText();
            notifyListeners();
          }
          return;
        }
        final incoming = normalizeSttText(e.text);
        if (incoming.isEmpty) return;
        if (_activeConfiguration.provider == SttProvider.elevenlabs) {
          transcriptPartial = incoming;
        } else if (_activeConfiguration.provider == SttProvider.apple) {
          if (e.speechFinal) {
            transcript = incoming;
            transcriptPartial = null;
          } else {
            transcriptPartial = incoming;
          }
        } else if (e.speechFinal) {
          final prev = transcript.trim();
          // Cumulative drafts (Soniox) already include prior text.
          if (prev.isNotEmpty && incoming.startsWith(prev)) {
            transcript = incoming;
          } else {
            transcript = prev.isEmpty ? incoming : '$prev $incoming'.trim();
          }
          transcriptPartial = null;
        } else {
          final base = transcript.trim();
          if (base.isEmpty || incoming.startsWith(base)) {
            transcriptPartial = incoming;
          } else {
            transcriptPartial = '$base $incoming'.trim();
          }
        }
        transcribing = true;
        _snapshotLiveText();
        notifyListeners();
      case 'done':
        if (e.text.isNotEmpty) {
          transcript = normalizeSttText(e.text);
          transcriptPartial = null;
        }
        transcribing = false;
        streamingSttActive = false;
        statusMessage = '转写完成';
        _snapshotLiveText();
        notifyListeners();
      case 'error':
        transcriptError = _activeConfiguration.provider == SttProvider.apple
            ? _speechErrorMessage(
                PlatformException(code: e.error ?? 'processing_failed'),
              )
            : '实时转写中断，可在录音保存后重试';
        streamingSttActive = false;
        _preferStreamStt = false;
        _snapshotLiveText();
        notifyListeners();
      case 'translationError':
        transcriptError = '翻译失败，原文已保留；可在录音保存后重试';
        _snapshotLiveText();
        notifyListeners();
      case 'closed':
        streamingSttActive = false;
        transcribing = false;
        _snapshotLiveText();
        notifyListeners();
      default:
        break;
    }
  }

  @visibleForTesting
  void attachSttStreamForTesting(SttStreamSession session) {
    final revision = ++_sttLifecycleRevision;
    _sttStream = session;
    _sttStreamSub = session.events.listen((event) {
      if (revision == _sttLifecycleRevision) {
        _onSttStreamEvent(event);
      }
    });
    streamingSttActive = true;
  }

  @visibleForTesting
  void handleRealtimeOpusFrameForTesting(Uint8List frame) =>
      _onRealtimeOpusFrame(frame);

  @visibleForTesting
  void handleRealtimeStateForTesting(RealtimeStreamState state) =>
      _onRealtimeState(state);

  Future<void> _finishStreamStt({String? bindPath}) async {
    final session = _sttStream;
    final recordingSession = _currentRecording;
    if (session == null && _pendingPcm.isEmpty) {
      if (recordingSession != null) {
        recordingSession.finalizing = false;
        _snapshotLiveText();
        _saveLiveRecording(recordingSession, path: bindPath);
      }
      return;
    }
    if (recordingSession != null) recordingSession.finalizing = true;
    final revision = _sttLifecycleRevision;
    final subscription = _sttStreamSub;
    _sttStream = null;
    _sttStreamSub = null;
    streamingSttActive = false;
    try {
      if (session != null) {
        _flushPendingPcmTo(session);
        final done = await session.finish();
        if (revision != _sttLifecycleRevision) return;
        if (done != null && done.text.isNotEmpty) {
          // Prefer stitched session text when longer / complete.
          if (done.text.length >= transcript.length) {
            transcript = done.text;
          }
          transcriptPartial = null;
        }
      }
      if (revision != _sttLifecycleRevision) return;
      _snapshotLiveText();
      if (recordingSession != null) {
        _saveLiveRecording(recordingSession, path: bindPath);
      }
    } catch (e) {
      debugPrint('[STT] stream finish: $e');
      if (revision == _sttLifecycleRevision && recordingSession != null) {
        transcriptError = '部分处理未完成，可在录音详情中重试';
        _snapshotLiveText();
        _saveLiveRecording(recordingSession, path: bindPath);
      }
    } finally {
      await subscription?.cancel();
      await session?.dispose();
      if (recordingSession != null) recordingSession.finalizing = false;
      if (revision == _sttLifecycleRevision) {
        _pendingPcm.clear();
        transcribing = _fileJobKey != null;
        notifyListeners();
      }
    }
  }

  void _cancelStreamSttAfterPause() {
    _snapshotLiveText();
    final recordingSession = _currentRecording;
    if (recordingSession != null) {
      recordingSession.active = false;
      recordingSession.paused = true;
      recordingSession.finalizing = false;
      _saveLiveRecording(recordingSession);
    }
    final session = _sttStream;
    final subscription = _sttStreamSub;
    _sttLifecycleRevision++;
    _sttStream = null;
    _sttStreamSub = null;
    _streamSttStarting = false;
    _pendingPcm.clear();
    streamingSttActive = false;
    if (transcribingPath == null) transcribing = false;
    transcriptError = null;

    Future<void>? closeFuture;
    try {
      // Soniox marks the socket closed synchronously before its first await.
      closeFuture = session?.close();
    } catch (e) {
      debugPrint('[STT] pause close: $e');
    }
    unawaited(() async {
      try {
        await subscription?.cancel();
        await closeFuture;
        await session?.dispose();
      } catch (e) {
        debugPrint('[STT] pause dispose: $e');
      }
    }());
  }

  void _flushPendingPcmTo(SttStreamSession session) {
    if (_pendingPcm.isEmpty) return;
    final buf = _pendingPcm.toBytes();
    _pendingPcm.clear();
    session.sendPcm(buf);
  }

  void setAutoTranscribe(bool v) {
    autoTranscribe = v;
    if (!v) {
      sttMode = SttDisplayMode.transcription;
      if (!_liveProcessing) _resetTranslationTurns();
    }
    notifyListeners();
    unawaited(_persistSettings());
  }

  void setAutoRealtime(bool v) {
    autoRealtime = v;
    if (!v && _autoTransferRunning) _blePull.cancel();
    notifyListeners();
    unawaited(_persistSettings());
    if (v && connected) {
      if (recording || info?.recording == true) {
        unawaited(_maybeStartAutoRealtime(reason: 'setting_enabled'));
      } else {
        unawaited(refreshFilesOnTabEnter());
      }
    }
  }

  /// Background stream finalization can outlive a recorder disconnect after a
  /// long take; it must not keep the live page open once the device is gone.
  bool get isLiveSession =>
      connected && (recording || realtimeState.active || streamingSttActive);

  bool get sonioxTranslationModeAvailable =>
      autoTranscribe &&
      (speechProvider == SttProvider.soniox ||
          (speechProvider == SttProvider.apple && appleTranslationAvailable));

  bool get translationModeActive =>
      _activeConfiguration.enabled &&
      _activeConfiguration.mode == SttDisplayMode.translation;

  bool get communicationModeActive =>
      _activeConfiguration.enabled &&
      _activeConfiguration.provider == SttProvider.soniox &&
      _activeConfiguration.mode == SttDisplayMode.conversation;

  bool get sonioxTranslationModeActive =>
      _activeConfiguration.provider == SttProvider.soniox &&
      (translationModeActive || communicationModeActive);

  String get _activeTranslationModeLabel =>
      translationModeActive ? '翻译模式' : '交流模式';

  bool get isCommunicationLiveSession =>
      communicationModeActive && isLiveSession;

  void setTranscriptLanguage(String code) {
    final normalized = code.trim().toLowerCase();
    transcriptLanguage = normalized.isEmpty ? 'auto' : normalized;
    notifyListeners();
    unawaited(_persistSettings());
  }

  void setSonioxApiKey(String? key) {
    final t = key?.trim();
    _sonioxStt.apiKeyOverride = (t == null || t.isEmpty) ? null : t;
    notifyListeners();
    unawaited(_persistSettings());
  }

  void setElevenLabsApiKey(String? key) {
    final value = key?.trim();
    _elevenLabsStt.apiKeyOverride = value == null || value.isEmpty
        ? null
        : value;
    notifyListeners();
    unawaited(_persistSettings());
  }

  String? get elevenLabsApiKeyStored => _elevenLabsStt.apiKeyOverride;

  /// Saved / override keys for Settings text fields (not env-only secrets).
  String? get sonioxApiKeyStored => _sonioxStt.apiKeyOverride;

  bool get sttConfigured =>
      _settingsReady && _isConfigured(_settingsConfiguration);

  bool get sonioxConfigured => _sonioxStt.isConfigured;

  void clearTranscript() {
    transcript = '';
    transcriptPartial = null;
    transcriptError = null;
    _resetTranslationTurns();
    notifyListeners();
  }

  void setSttMode(SttDisplayMode mode) {
    if (!speechProvider.supportsTranslation &&
        mode != SttDisplayMode.transcription) {
      return;
    }
    if (mode != SttDisplayMode.transcription &&
        (!autoTranscribe ||
            (mode == SttDisplayMode.conversation &&
                !conversationModeAvailable) ||
            (mode == SttDisplayMode.translation &&
                !sonioxTranslationModeAvailable))) {
      return;
    }
    if (sttMode == mode) return;
    sttMode = mode;
    if (!_liveProcessing) {
      _preferStreamStt = true;
      transcriptError = null;
      _resetTranslationTurns();
    }
    notifyListeners();
    unawaited(_persistSettings());
  }

  void setTranslationTargetLanguage(String code) {
    final normalized = code.trim().toLowerCase();
    if (normalized.isEmpty) return;
    if (translationTargetLanguage == normalized) return;
    translationTargetLanguage = normalized;
    if (!_liveProcessing) _resetTranslationTurns();
    unawaited(refreshAppleCapabilities());
    notifyListeners();
    unawaited(_persistSettings());
  }

  void setOwnerLanguage(String code) {
    final normalized = code.trim().toLowerCase();
    if (!isSonioxLanguage(normalized) || normalized == guestLanguage) return;
    if (ownerLanguage == normalized) return;
    ownerLanguage = normalized;
    if (!_liveProcessing) _resetTranslationTurns();
    notifyListeners();
    unawaited(_persistSettings());
  }

  void setGuestLanguage(String code) {
    final normalized = code.trim().toLowerCase();
    if (!isSonioxLanguage(normalized) || normalized == ownerLanguage) return;
    if (guestLanguage == normalized) return;
    guestLanguage = normalized;
    if (!_liveProcessing) _resetTranslationTurns();
    notifyListeners();
    unawaited(_persistSettings());
  }

  void swapCommunicationLanguages() {
    final previousOwner = ownerLanguage;
    ownerLanguage = guestLanguage;
    guestLanguage = previousOwner;
    if (!_liveProcessing) _resetTranslationTurns();
    notifyListeners();
    unawaited(_persistSettings());
  }

  void _resetTranslationTurns() {
    translationTurns = const [];
    pendingTranslationSource = null;
    ownerTranslationTurns = const [];
    guestTranslationTurns = const [];
  }

  /// Fresh recording session: clear live draft and STT stream (keep per-file history).
  Future<void> _beginNewLiveTranscriptSession() async {
    final previous = _currentRecording;
    if (previous != null) {
      _snapshotLiveText();
      previous.active = false;
      if (previous.configuration.provider == SttProvider.moss) {
        previous.paused = false;
        previous.ended = true;
      }
      previous.finalizing = false;
      _saveLiveRecording(previous);
      if (previous.path != null &&
          !realtimeState.active &&
          !_finalizingRecordings.contains(_recordingKey(path: previous.path))) {
        unawaited(_enqueueMossRecording(previous, previous.path!));
      }
    }
    final config = _settingsConfiguration;
    _currentSessionId =
        '${DateTime.now().microsecondsSinceEpoch}-${++liveSessionRevision}';
    _recordingSessions[_currentSessionId!] = _RecordingSession(
      _currentSessionId!,
      config,
    );
    _liveConfiguration = config;
    if (appleLanguagePreparationBusy) {
      _fileCancellation = _appleSpeech.cancelFileProcessing();
    }
    if (_fileJobKey != null && _fileJobProvider == SttProvider.apple) {
      _fileJobRevision++;
      if (_fileJobKey != null) {
        _recordingErrors[_fileJobKey!] = '处理因录音暂停，可在录音结束后重试';
      }
      _fileCancellation = _appleSpeech.cancelFileProcessing();
      _fileJobKey = null;
      _fileJobProvider = null;
      transcribingPath = null;
      fileTranscriptionProgress = null;
    }
    _sttLifecycleRevision++;
    transcript = '';
    transcriptPartial = null;
    transcriptError = null;
    transcribing = _fileJobKey != null;
    if (config.enabled && !_isConfigured(config)) {
      transcriptError = config.provider == SttProvider.apple
          ? '请在设置中选择并下载录音语言，下次录音生效'
          : '请在设置中配置 ${config.provider.label}，下次录音生效';
      _currentRecording?.error = transcriptError;
    }
    _resetTranslationTurns();
    _lastSttBytes = 0;
    _lastSttAt = DateTime.fromMillisecondsSinceEpoch(0);
    pcmFramesDecoded = 0;
    streamingSttActive = false;
    _streamSttStarting = false;
    _pendingPcm.clear();
    final session = _sttStream;
    final subscription = _sttStreamSub;
    _sttStream = null;
    _sttStreamSub = null;
    try {
      await subscription?.cancel();
    } catch (_) {}
    if (session != null) {
      try {
        // Close without waiting for done — avoid pasting previous session text.
        await session.close();
        await session.dispose();
      } catch (e) {
        debugPrint('[STT] reset session: $e');
      }
    }
    notifyListeners();
  }

  Future<SpeechResourceStatus> recordingSpeechStatus(
    String sourceLanguage,
  ) async {
    final capabilities = await _appleSpeech.capabilities(
      sourceLanguage: sourceLanguage,
    );
    return capabilities.speechStatus;
  }

  Future<void> transcribeRecording(
    RecordingReference ref, {
    String? sourceLanguage,
    bool prepareLanguages = false,
  }) async {
    final view = recordingView(ref);
    if (view.path == null) {
      _recordingErrors[_referenceKey(ref)] = '请先下载录音';
      notifyListeners();
      return;
    }
    await transcribeLocalFile(
      view.path!,
      sourceLanguage:
          sourceLanguage ??
          (speechProvider == SttProvider.apple && view.sourceLanguage != 'auto'
              ? view.sourceLanguage
              : null),
      prepareLanguages: prepareLanguages,
    );
  }

  /// File jobs never write the current live transcript.
  Future<void> transcribeLocalFile(
    String path, {
    String? sourceLanguage,
    bool prepareLanguages = false,
  }) async {
    await _settingsLoaded;
    if (_disposed) return;
    final settings = _settingsConfiguration;
    final config =
        settings.provider == SttProvider.apple && sourceLanguage != null
        ? settings.withSourceLanguage(sourceLanguage.trim())
        : settings;
    final key = _recordingKey(path: path);
    if (fileProcessingBusy ||
        _isRecordingAudioLocked(fileIdFromPath(path), path)) {
      _recordingErrors[key] = '请在当前录音或处理结束后重试';
      notifyListeners();
      return;
    }
    if (config.provider == SttProvider.apple
        ? config.sourceLanguage.isEmpty
        : !_isConfigured(config)) {
      _recordingErrors[key] = config.provider == SttProvider.apple
          ? '请选择录音语言'
          : '请在设置中配置 ${config.provider.label}';
      notifyListeners();
      return;
    }
    if (config.provider == SttProvider.moss) {
      _recordingErrors.remove(key);
      try {
        await _mossJobs.enqueue(key, path, key: config.mossKey, retry: true);
      } catch (_) {
        _recordingErrors[key] = '无法保存转写任务，请检查存储空间后重试';
      }
      notifyListeners();
      return;
    }
    final revision = ++_fileJobRevision;
    _fileJobKey = key;
    _fileJobProvider = config.provider;
    transcribingPath = path;
    transcribing = true;
    fileTranscriptionProgress = const SttFileProgress(SttFileStage.preparing);
    _recordingErrors.remove(key);
    notifyListeners();
    try {
      if (config.provider == SttProvider.apple) {
        final capabilities = await _appleSpeech.capabilities(
          sourceLanguage: config.sourceLanguage,
        );
        if (_disposed || revision != _fileJobRevision) return;
        if (!capabilities.supported) {
          throw PlatformException(code: 'unsupported');
        }
        if (capabilities.speechStatus == SpeechResourceStatus.unsupported) {
          throw PlatformException(code: 'language_unsupported');
        }
        if (capabilities.speechStatus == SpeechResourceStatus.needsDownload) {
          if (!prepareLanguages) {
            throw PlatformException(code: 'resources_missing');
          }
          await _appleSpeech.prepareLanguages(
            sourceLanguage: config.sourceLanguage,
          );
          if (_disposed || revision != _fileJobRevision) return;
        }
      }
      final result = await _transcribePath(
        path,
        configuration: config,
        isCurrent: () => !_disposed && revision == _fileJobRevision,
        onProgress: (progress) {
          if (_disposed || revision != _fileJobRevision) return;
          fileTranscriptionProgress = progress;
          notifyListeners();
        },
      );
      if (_disposed || revision != _fileJobRevision) return;
      if (result.text.trim().isEmpty) {
        _recordingErrors[key] = '未识别到语音，可重试';
      } else {
        final currentPath =
            recordingView(RecordingReference(path: path)).path ?? path;
        rememberTranscript(
          currentPath,
          result.text,
          provider: config.provider,
          sourceLanguage: config.provider == SttProvider.apple
              ? config.sourceLanguage
              : result.language ?? config.sourceLanguage,
        );
        statusMessage = '转写已保存';
        // Refresh a closed live route without retaining an obsolete error.
        final session = _sessionForReference(
          RecordingReference(path: currentPath),
        );
        if (session != null && !session.active) session.error = null;
      }
    } catch (error) {
      if (!_disposed && revision == _fileJobRevision) {
        _recordingErrors[key] =
            error is PlatformException && error.code == 'resources_missing'
            ? '请下载所选录音语言后重试'
            : _speechErrorMessage(error);
      }
    } finally {
      if (!_disposed && revision == _fileJobRevision) {
        _fileJobKey = null;
        _fileJobProvider = null;
        transcribingPath = null;
        fileTranscriptionProgress = null;
        transcribing = streamingSttActive;
        notifyListeners();
      }
    }
  }

  Future<void> prepareRecordingTranslation(
    RecordingReference ref, {
    required String sourceLanguage,
    required String targetLanguage,
  }) => translateRecording(
    ref,
    sourceLanguage: sourceLanguage,
    targetLanguage: targetLanguage,
    prepareLanguages: true,
  );

  Future<void> translateRecording(
    RecordingReference ref, {
    String? sourceLanguage,
    String? targetLanguage,
    bool prepareLanguages = false,
  }) async {
    final view = recordingView(ref);
    final key = _referenceKey(ref);
    if (fileProcessingBusy || view.audioLocked) {
      _recordingErrors[key] = '请在当前录音或处理结束后重试';
      notifyListeners();
      return;
    }
    if (view.text.trim().isEmpty) return;
    final source =
        sourceLanguage ??
        (view.sourceLanguage == null || view.sourceLanguage == 'auto'
            ? appleSourceLanguage
            : view.sourceLanguage!);
    final target = targetLanguage ?? translationTargetLanguage;
    if (source.isEmpty) {
      _recordingErrors[key] = '请在设置中选择录音语言';
      notifyListeners();
      return;
    }
    final revision = ++_fileJobRevision;
    final sourceRevision = _transcriptMetadata[key]?.revision ?? 0;
    _fileJobKey = key;
    _fileJobProvider = SttProvider.apple;
    _recordingErrors.remove(key);
    fileTranscriptionProgress = const SttFileProgress(SttFileStage.processing);
    notifyListeners();
    try {
      if (prepareLanguages) {
        await _appleSpeech.prepareTranslation(
          sourceLanguage: source,
          targetLanguage: target,
        );
        if (_disposed || revision != _fileJobRevision) return;
      }
      final translated = await _appleSpeech.translate(
        view.text,
        sourceLanguage: source,
        targetLanguage: target,
      );
      if (_disposed ||
          revision != _fileJobRevision ||
          sourceRevision != (_transcriptMetadata[key]?.revision ?? 0) ||
          recordingView(ref).text != view.text) {
        return;
      }
      if (translated.trim().isEmpty) throw StateError('empty_translation');
      _transcriptMetadata.putIfAbsent(
        key,
        () => TranscriptMetadata(
          provider: view.provider,
          sourceLanguage: source,
          revision: sourceRevision,
        ),
      );
      _recordingTranslations[key] = RecordingTranslation(
        text: translated,
        sourceLanguage: source,
        targetLanguage: target,
        provider: SttProvider.apple,
        sourceRevision: sourceRevision,
      );
      _sessionForReference(ref)?.error = null;
      await _persistTranscripts();
    } catch (error) {
      if (!_disposed && revision == _fileJobRevision) {
        _recordingErrors[key] = _speechErrorMessage(error);
      }
    } finally {
      if (!_disposed && revision == _fileJobRevision) {
        _fileJobKey = null;
        _fileJobProvider = null;
        fileTranscriptionProgress = null;
        notifyListeners();
      }
    }
  }

  Future<SttResult> _transcribePath(
    String path, {
    _SpeechConfiguration? configuration,
    SttFileProgressCallback? onProgress,
    bool Function()? isCurrent,
  }) async {
    final config = configuration ?? _activeConfiguration;
    switch (config.provider) {
      case SttProvider.apple:
        final wavPath = await _convertExportToWav(path);
        if (isCurrent != null && !isCurrent()) {
          throw PlatformException(code: 'cancelled');
        }
        if (!wavPath.endsWith('.wav')) {
          throw PlatformException(code: 'audio_invalid');
        }
        return _appleSpeech.transcribePath(
          wavPath,
          sourceLanguage: config.sourceLanguage,
          onProgress: onProgress,
        );
      case SttProvider.elevenlabs:
        return _elevenLabsStt.transcribePath(
          path,
          language: config.sourceLanguage == 'auto'
              ? null
              : config.sourceLanguage,
          onProgress: onProgress,
        );
      case SttProvider.moss:
        throw StateError('MOSS uses its job queue');
      case SttProvider.soniox:
        return _sonioxStt.transcribePath(
          path,
          language: config.sourceLanguage == 'auto'
              ? null
              : config.sourceLanguage,
          onProgress: onProgress,
        );
    }
  }

  Future<void> _maybeTranscribeRolling(
    String path,
    int bytes, {
    required bool finalPass,
  }) async {
    if (_activeConfiguration.provider != SttProvider.soniox ||
        !_activeSttConfigured ||
        !_activeAutoTranscribe) {
      return;
    }
    if (_recordWireStatus == 2) return;
    if (transcribing && !finalPass) return;
    final revision = _sttLifecycleRevision;
    final now = DateTime.now();
    final minBytes = finalPass ? 1600 : 24 * 1024; // ~2.5s vs ~3s of frames
    final minInterval = finalPass ? Duration.zero : const Duration(seconds: 8);
    if (bytes < minBytes) return;
    if (!finalPass) {
      if (bytes - _lastSttBytes < 16 * 1024) return;
      if (now.difference(_lastSttAt) < minInterval) return;
    }
    _lastSttAt = now;
    _lastSttBytes = bytes;
    transcribing = true;
    transcriptError = null;
    notifyListeners();
    try {
      final r = await _transcribePath(path);
      if (revision != _sttLifecycleRevision || _recordWireStatus == 2) return;
      if (r.text.isNotEmpty) {
        if (finalPass) {
          transcript = r.text;
          transcriptPartial = null;
          rememberTranscript(
            path,
            r.text,
            provider: SttProvider.soniox,
            sourceLanguage: _activeConfiguration.sourceLanguage,
          );
        } else {
          // Keep growing draft; prefer longer / newer full-file STT.
          transcriptPartial = r.text;
          if (r.text.length >= transcript.length) {
            transcript = r.text;
          }
          rememberTranscript(
            path,
            r.text,
            provider: SttProvider.soniox,
            sourceLanguage: _activeConfiguration.sourceLanguage,
          );
        }
      }
      _snapshotLiveText();
    } catch (e) {
      if (revision != _sttLifecycleRevision || _recordWireStatus == 2) return;
      // Soft-fail during rolling; surface message.
      transcriptError = _speechErrorMessage(e);
      debugPrint('[STT] rolling failed: $e');
    } finally {
      if (revision == _sttLifecycleRevision) {
        transcribing = false;
        notifyListeners();
      }
    }
  }

  DateTime _lastPositionNotify = DateTime.fromMillisecondsSinceEpoch(0);

  void _wirePlayer() {
    _backgroundPlayback.bindHandlers(
      BackgroundPlaybackHandlers(
        onPlay: play,
        onPause: pause,
        onTogglePlayPause: togglePlayPause,
        onStop: stopPlayback,
        onSeekBy: seekBy,
        onSeekTo: seekTo,
      ),
    );
    _subs.add(
      _player.playerStateStream.listen((s) {
        final changed = isPlaying != s.playing;
        isPlaying = s.playing;
        // Clear sticky "正在播放" header once audio is no longer playing.
        if (!s.playing) {
          _clearPlayingStatus();
        }
        if (changed && playingPath != null) {
          _syncBackgroundPlayback();
        }
        notifyListeners();
      }),
    );
    // Throttle position UI updates (~8 Hz) to avoid rebuilding the whole tree.
    _subs.add(
      _player.positionStream.listen((pos) {
        position = pos;
        final now = DateTime.now();
        if (now.difference(_lastPositionNotify) >=
            const Duration(milliseconds: 120)) {
          _lastPositionNotify = now;
          notifyListeners();
        }
      }),
    );
    _subs.add(
      _player.durationStream.listen((d) {
        duration = d ?? Duration.zero;
        if (playingPath != null) {
          _syncBackgroundPlayback();
        }
        notifyListeners();
      }),
    );
    _subs.add(
      _player.processingStateStream.listen((state) {
        if (state == ProcessingState.completed) {
          isPlaying = false;
          // Leave file loaded so user can scrub / replay from start.
          position = Duration.zero;
          _clearPlayingStatus();
          unawaited(_player.seek(Duration.zero));
          unawaited(_player.pause());
          if (playingPath != null) {
            _syncBackgroundPlayback(playing: false, position: Duration.zero);
          }
          notifyListeners();
        }
      }),
    );
  }

  String _backgroundPlaybackTitle() {
    final path = playingPath;
    if (path == null) return '安克录音豆';
    return recordingView(
      RecordingReference(
        fileId: playingFileId ?? fileIdFromPath(path),
        path: path,
      ),
    ).title;
  }

  void _syncBackgroundPlayback({bool? playing, Duration? position}) {
    if (_disposed || playingPath == null) return;
    unawaited(
      _backgroundPlayback.updateState(
        title: _backgroundPlaybackTitle(),
        duration: duration,
        position: position ?? this.position,
        playing: playing ?? isPlaying,
        speed: playbackSpeed,
      ),
    );
  }

  /// Drop playback-only status so Home header does not stick on "正在播放".
  void _clearPlayingStatus() {
    final m = statusMessage;
    if (m == null) return;
    if (m.startsWith('正在播放') || m.startsWith('正在准备播放')) {
      statusMessage = null;
    }
  }

  final BleService _ble;
  final PersistedDeviceLoader _persistedDeviceLoader;
  final BackgroundPlaybackService _backgroundPlayback;
  final Duration recordingShortcutScanTimeout;
  final Duration wifiSoftApStartupDelay;
  late final Future<void> _settingsLoaded;
  bool _settingsReady = false;
  late final Future<void> _persistedDeviceLoaded;
  final DeviceCrypto _crypto = DeviceCrypto();
  late final WifiExportService _wifi;
  late final RealtimeBleStream _realtime;
  late final BleFilePull _blePull;
  final AudioPlayer _player = AudioPlayer();
  final List<StreamSubscription> _subs = [];

  /// Auto BLE realtime transfer while device is recording (no SoftAP).
  bool autoRealtime = true;
  bool _autoTransferRunning = false;
  Completer<void>? _autoTransferDone;
  Completer<void>? _manualBleDownloadDone;
  bool _autoTransferYieldRequested = false;
  bool _wifiExportStarting = false;
  int? _autoDownloadingFileId;
  bool get autoTransferActive => _autoTransferRunning;
  bool get bleDownloadActive => autoTransferActive || downloadingFileId != null;
  bool get wifiExportStarting => _wifiExportStarting;
  int? get activeBleDownloadFileId =>
      downloadingFileId ?? _autoDownloadingFileId;
  bool get canDownloadOverBle =>
      connected &&
      !_liveProcessing &&
      !realtimeState.active &&
      downloadingFileId == null &&
      !isWifiExportSession &&
      !isExporting &&
      !_wifiExportStarting &&
      phase != AppPhase.connecting &&
      (phase != AppPhase.busy || autoTransferActive);
  bool get canStartWifiExport =>
      connected &&
      !_liveProcessing &&
      !realtimeState.active &&
      !isWifiExportSession &&
      !isExporting &&
      !_wifiExportStarting &&
      phase != AppPhase.connecting &&
      (phase != AppPhase.busy || bleDownloadActive);
  bool get blocksRecordingControl =>
      phase == AppPhase.busy && !_autoTransferRunning;
  RealtimeStreamState realtimeState = const RealtimeStreamState();

  /// Near-realtime AI transcription (PCM WS stream + Ogg batch fallback).
  bool autoTranscribe = true;

  String transcriptLanguage = 'auto';
  SttDisplayMode sttMode = SttDisplayMode.transcription;
  String translationTargetLanguage = 'zh';
  String ownerLanguage = 'zh';
  String guestLanguage = 'en';
  List<SttTranslationTurn> translationTurns = const [];
  SttSourceChunk? pendingTranslationSource;
  List<SttTranslationTurn> ownerTranslationTurns = const [];
  List<SttTranslationTurn> guestTranslationTurns = const [];
  String transcript = '';
  String? transcriptPartial;
  bool transcribing = false;
  String? transcribingPath;
  SttFileProgress? fileTranscriptionProgress;
  String? transcriptError;

  /// Live streaming STT session active after Opus→PCM decode.
  bool streamingSttActive = false;

  /// Decoded Opus frames in the current session (diagnostics).
  int pcmFramesDecoded = 0;
  final SonioxSttService _sonioxStt;
  final ElevenLabsSttService _elevenLabsStt;
  final MossSttService _mossStt;
  late final MossJobQueue _mossJobs;
  final AppleSpeechService _appleSpeech;
  SttProvider speechProvider = SttProvider.soniox;
  String appleSourceLanguage = '';
  AppleSpeechCapabilities appleCapabilities =
      const AppleSpeechCapabilities.unsupported();
  bool appleCapabilitiesLoading = false;
  bool appleLanguagePreparationBusy = false;
  String? appleSetupError;
  int _capabilityRevision = 0;
  bool _disposed = false;
  int liveSessionRevision = 0;
  String? _currentSessionId;
  final Map<String, _RecordingSession> _recordingSessions = {};
  _SpeechConfiguration? _liveConfiguration;
  final Map<String, TranscriptMetadata> _transcriptMetadata = {};
  final Map<String, RecordingTranslation> _recordingTranslations = {};
  final Map<String, String> _recordingErrors = {};
  final Set<String> _finalizingRecordings = {};
  int _fileJobRevision = 0;
  String? _fileJobKey;
  SttProvider? _fileJobProvider;
  Future<void> _fileCancellation = Future<void>.value();
  final OpusPcmDecoder _opusPcm = OpusPcmDecoder(outputSampleRate: 16000);
  SttStreamSession? _sttStream;
  StreamSubscription? _sttStreamSub;
  bool _streamSttStarting = false;
  int _sttLifecycleRevision = 0;

  /// When false, use rolling Ogg batch STT (stream failed or Opus unavailable).
  bool _preferStreamStt = true;
  final BytesBuilder _pendingPcm = BytesBuilder(copy: false);
  DateTime _lastSttAt = DateTime.fromMillisecondsSinceEpoch(0);
  int _lastSttBytes = 0;

  Completer<bool>? _encryptCompleter;
  Completer<int?>? _authCompleter;
  Completer<bool>? _bindKeyCompleter;
  String? _pendingBindEmail;
  final bool _persistAuth;
  DeviceAuthCredentials? authCredentials;
  DeviceAuthState authState = DeviceAuthState.unconfigured;
  bool get hasAuthCredentials => authCredentials?.isValid == true;
  bool get authReady => authState == DeviceAuthState.authenticated;
  AppPhase phase = AppPhase.idle;
  bool connected = false;
  List<ScannedDevice> devices = [];
  DeviceInfoModel? info;
  List<OfflineFileEntry> files = [];
  List<String> logs = [];
  String? statusMessage;
  String? errorMessage;
  bool recording = false;
  bool bound = false;
  ScannedDevice? activeDevice;

  /// Incremented for each shortcut invocation so AppShell can select Home.
  int shortcutNavigationRevision = 0;
  bool _recordingShortcutPending = false;
  bool _recordingShortcutConnecting = false;
  bool _recordingShortcutStarting = false;
  Timer? _recordingShortcutTimer;
  Timer? _scanTimeoutTimer;
  Timer? _boundReconnectTimer;
  int _boundReconnectAttempt = 0;
  bool get recordingShortcutPending => _recordingShortcutPending;

  /// Set right before a user-initiated disconnect() so the connection-state
  /// listener doesn't immediately try to auto-reconnect a bound device.
  bool _explicitDisconnect = false;

  /// Survives disconnect so the Device tab can still show a known/bound unit.
  ScannedDevice? lastKnownDevice;
  DeviceInfoModel? lastKnownInfo;

  /// Multi-select for batch export.
  bool selecting = false;
  final Set<int> selectedFileIds = {};

  /// ECDH session established (needed to decrypt exports).
  bool encryptReady = false;

  /// Local exported paths (standard WAV when decryption succeeds).
  List<String> exportedPaths = [];
  final Map<String, Future<String>> _wavConversions = {};
  bool _catalogConversionRunning = false;
  final Map<String, Duration> _localDurations = {};
  final Set<String> _durationLoads = {};

  /// fileId → local path after Wi‑Fi export.
  final Map<int, String> localPathsByFileId = {};

  /// Device file currently being downloaded on demand over BLE.
  int? downloadingFileId;

  /// path → last STT text for that local export.
  final Map<String, String> transcriptsByPath = {};

  /// fileId → STT text (device list + local).
  final Map<int, String> transcriptsByFileId = {};

  /// Local recording path → provider speaker id → custom display name.
  final Map<String, Map<String, String>> speakerAliasesByPath = {};

  /// Device file id → provider speaker id → custom display name.
  final Map<int, Map<String, String>> speakerAliasesByFileId = {};
  Future<void> _transcriptsLoaded = Future<void>.value();

  /// Device file ids deleted from local storage. Auto-transfer skips these
  /// so a local delete is not silently undone by re-downloading from the
  /// device; an explicit manual download removes the tombstone again.
  final Set<int> locallyDeletedFileIds = {};
  Future<void> _deletionsLoaded = Future<void>.value();

  bool isLocallyDeleted(int fileId) => locallyDeletedFileIds.contains(fileId);

  String? playingPath;

  /// File id of the currently loaded local track (if parseable from path).
  int? playingFileId;
  bool isPlaying = false;
  Duration position = Duration.zero;
  Duration duration = Duration.zero;
  double playbackSpeed = 1.0;

  /// Available playback rates for the speed dropdown.
  static const List<double> playbackSpeeds = [
    0.5,
    0.75,
    1.0,
    1.25,
    1.5,
    1.75,
    2.0,
  ];

  bool get hasLoadedTrack => playingPath != null;

  double get playbackProgress {
    if (duration.inMilliseconds <= 0) return 0;
    return (position.inMilliseconds / duration.inMilliseconds).clamp(0.0, 1.0);
  }

  ExportProgress exportProgress = ExportProgress();
  bool get isExporting =>
      exportProgress.phase != ExportPhase.idle &&
      exportProgress.phase != ExportPhase.done &&
      exportProgress.phase != ExportPhase.error &&
      exportProgress.phase != ExportPhase.awaitJoin;

  /// SoftAP open succeeded; waiting for user to join network.
  bool get needsWifiJoin => exportProgress.phase == ExportPhase.awaitJoin;

  /// Any active Wi‑Fi export session (opening SoftAP → transfer → closing).
  /// Used to avoid yanking the user back to Scan when BLE drops mid-export.
  bool get isWifiExportSession {
    final p = exportProgress.phase;
    return p == ExportPhase.openingSoftAp ||
        p == ExportPhase.awaitJoin ||
        p == ExportPhase.connectingWs ||
        p == ExportPhase.transferring ||
        p == ExportPhase.closing;
  }

  /// Check whether a local interface joined the device's SoftAP subnet.
  /// This intentionally does not touch the device's WebSocket port.
  Future<bool> isOnSoftApNetwork() async {
    final ep = exportProgress.endpoint;
    if (ep == null) return false;
    return WifiExportService.isOnSoftApNetwork(ep);
  }

  int get adsSeen => _ble.adsSeen;

  void toggleSelecting() {
    selecting = !selecting;
    if (!selecting) selectedFileIds.clear();
    notifyListeners();
  }

  void toggleFileSelected(int fileId) {
    if (_isRecordingAudioLocked(fileId, localPathFor(fileId))) return;
    if (selectedFileIds.contains(fileId)) {
      selectedFileIds.remove(fileId);
    } else {
      selectedFileIds.add(fileId);
    }
    notifyListeners();
  }

  void selectAllFiles() {
    selectedFileIds
      ..clear()
      ..addAll(
        files
            .where(
              (f) => !_isRecordingAudioLocked(f.fileId, localPathFor(f.fileId)),
            )
            .map((f) => f.fileId),
      );
    selecting = true;
    notifyListeners();
  }

  void clearSelection() {
    selectedFileIds.clear();
    notifyListeners();
  }

  /// Select a single file and enter selection mode (for one-tap export).
  void selectOnly(int fileId) {
    if (_isRecordingAudioLocked(fileId, localPathFor(fileId))) return;
    selecting = true;
    selectedFileIds
      ..clear()
      ..add(fileId);
    notifyListeners();
  }

  List<OfflineFileEntry> get selectedFiles =>
      files.where((f) => selectedFileIds.contains(f.fileId)).toList();

  List<OfflineFileEntry> get unexportedFiles =>
      files.where((f) => localPathFor(f.fileId) == null).toList();

  List<OfflineFileEntry> get selectedUnexportedFiles =>
      selectedFiles.where((f) => localPathFor(f.fileId) == null).toList();

  Future<void> startScan() async {
    _boundReconnectTimer?.cancel();
    _boundReconnectTimer = null;
    _userDisconnected = false;
    _scanTimeoutTimer?.cancel();
    errorMessage = null;
    phase = AppPhase.scanning;
    statusMessage = '正在检查蓝牙…';
    notifyListeners();
    try {
      final saved = bound ? lastKnownDevice : null;
      if (saved != null && await _ble.isD3200ConnectedToSystem(saved.id)) {
        statusMessage = '正在恢复 ${saved.displayName} 的连接…';
        notifyListeners();
        await connect(saved);
        if (connected) return;

        // The restored link went stale while being adopted. Fall back to a
        // normal scan without leaving the failed direct-connect error visible.
        errorMessage = null;
        phase = AppPhase.scanning;
        statusMessage = '正在检查蓝牙…';
        notifyListeners();
      }
      await _ble.startScan(timeout: _bleScanTimeout);
      statusMessage = '正在扫描 soundcore Work（D3200）…';
      notifyListeners();
      if (!connected && phase == AppPhase.scanning) {
        // FlutterBluePlus stops its native scan when the timeout elapses, but
        // startScan() returns as soon as scanning begins. Mirror that timeout
        // in controller state so the UI cannot remain stuck on a dead scan.
        _scanTimeoutTimer = Timer(_bleScanTimeout, () {
          if (!connected && phase == AppPhase.scanning) {
            unawaited(_finishTimedOutScan());
          }
        });
      }
    } catch (e) {
      _scanTimeoutTimer?.cancel();
      errorMessage = e.toString().replaceFirst(
        RegExp(r'^(Bad state|Exception|StateError):\s*'),
        '',
      );
      phase = AppPhase.idle;
      statusMessage = null;
      notifyListeners();
    }
  }

  Future<void> stopScan() async {
    _boundReconnectTimer?.cancel();
    _boundReconnectTimer = null;
    _scanTimeoutTimer?.cancel();
    await _ble.stopScan();
    if (!connected) phase = AppPhase.idle;
    statusMessage = devices.isEmpty && adsSeen > 0
        ? '已见 $adsSeen 条 BLE 广播，无匹配 D3200 — 请重启录音豆后重试'
        : null;
    notifyListeners();
  }

  Future<void> _finishTimedOutScan() async {
    await stopScan();
    _scheduleBoundReconnect();
  }

  bool get _canRetryBoundConnection =>
      bound &&
      !_userDisconnected &&
      lastKnownDevice != null &&
      !connected &&
      phase == AppPhase.idle &&
      !_ble.isConnecting &&
      !isWifiExportSession &&
      !isExporting &&
      !needsWifiJoin;

  void _scheduleBoundReconnect() {
    if (!_canRetryBoundConnection || _boundReconnectTimer != null) return;
    final index = _boundReconnectAttempt < _boundReconnectDelays.length
        ? _boundReconnectAttempt
        : _boundReconnectDelays.length - 1;
    final delay = _boundReconnectDelays[index];
    _boundReconnectAttempt++;
    statusMessage = '未找到已绑定设备，${delay.inSeconds} 秒后自动重试…';
    notifyListeners();
    _boundReconnectTimer = Timer(delay, () {
      _boundReconnectTimer = null;
      if (_canRetryBoundConnection) {
        unawaited(startScan());
      }
    });
  }

  void _resetBoundReconnectBackoff() {
    _boundReconnectTimer?.cancel();
    _boundReconnectTimer = null;
    _boundReconnectAttempt = 0;
  }

  Future<void> connect(ScannedDevice d) async {
    // Single-flight: ignore extra taps while connecting (or BLE layer busy).
    if (phase == AppPhase.connecting || _ble.isConnecting) {
      statusMessage = '正在连接…';
      notifyListeners();
      return;
    }

    if (_recordingShortcutPending) {
      _recordingShortcutConnecting = true;
      _recordingShortcutTimer?.cancel();
      _recordingShortcutTimer = null;
    }

    _userDisconnected = false;
    _scanTimeoutTimer?.cancel();
    errorMessage = null;
    activeDevice = d;
    phase = AppPhase.connecting;
    statusMessage = '正在连接 ${d.displayName}…';
    connected = false;
    notifyListeners();
    // Start while the activity is visible. Android 12+ restricts launching a
    // foreground service after the app has already entered the background.
    await BackgroundSyncService.start();
    bool? shortcutResult;
    String? shortcutFailure;
    try {
      await _ble.connect(d.id, serviceUuidHint: d.serviceUuid);
      // Retry after GATT is ready in case Android initially rejected the
      // connected-device service before Bluetooth permission settled.
      await BackgroundSyncService.start();
      connected = true;
      phase = AppPhase.ready;
      statusMessage = '已连接';
      lastKnownDevice = d;
      // D3200 treats the first successful GATT connection as ownership: after
      // connecting it stops discoverable advertising to other hosts even when
      // no separate bind command was sent. Persist that observed device state
      // so only this exact recorder is eligible for automatic reconnection.
      bound = true;
      unawaited(_persistDevice());
      notifyListeners();
      await Future<void>.delayed(const Duration(milliseconds: 300));
      await refreshInfo();
      // ECDH encrypt handshake so file exports can be decrypted.
      await Future<void>.delayed(const Duration(milliseconds: 300));
      await establishEncryptSession();
      // On iOS/low-MTU restored links, a failed handshake drops the stale
      // connection and schedules a fresh reconnect; stop setting up this link.
      if (!connected || !_ble.isConnected) return;
      // Firmware 03.56 / 03.66+ gates 01/A6, 1A/0E, 1B/0E, and 1A/07 behind
      // 0B/8B authentication when a binding key is stored.
      if (hasAuthCredentials) {
        await Future<void>.delayed(const Duration(milliseconds: 200));
        await authenticateSession();
      }
      await Future<void>.delayed(const Duration(milliseconds: 200));
      await syncTime();
      shortcutResult = await _runPendingRecordingShortcutIfReady();
      if (shortcutResult == false) shortcutFailure = errorMessage;
      _startBatteryPoll();
      // Home may already be visible before an iOS connection completes, so its
      // initial tab refresh has already returned while disconnected. Always
      // request the device inventory once the GATT session is fully ready.
      await listFiles();
      // If the bean is already recording, start BLE realtime pull automatically.
      if (recording || info?.recording == true) {
        await _maybeStartAutoRealtime(reason: 'connected');
      }
      if (shortcutResult == false) {
        statusMessage = '快捷录音未开始';
        errorMessage = shortcutFailure ?? '无法开始录音';
        notifyListeners();
      } else if (shortcutResult == true && recording) {
        statusMessage = '录音中';
        notifyListeners();
      }
    } catch (e) {
      // Prefer cleaned message from BleService / strip noisy prefixes.
      final connectionError = e.toString().replaceFirst(
        RegExp(r'^(Bad state|Exception|StateError|TimeoutException):\s*'),
        '',
      );
      errorMessage = connectionError;
      phase = AppPhase.idle;
      statusMessage = null;
      // Keep lastKnownDevice if we had one from a prior session.
      activeDevice = lastKnownDevice;
      connected = false;
      if (!_ble.isConnected) {
        await BackgroundSyncService.stop();
      }
      _scheduleBoundReconnect();
      if (_recordingShortcutPending) {
        _failRecordingShortcut(connectionError);
      } else {
        notifyListeners();
      }
    }
  }

  Future<void> disconnect() async {
    _explicitDisconnect = true;
    _userDisconnected = true;
    _resetBoundReconnectBackoff();
    _scanTimeoutTimer?.cancel();
    _postBindFileRefreshTimer?.cancel();
    _stopBatteryPoll();
    await _wifi.cancel();
    if (info != null) lastKnownInfo = info;
    if (activeDevice != null) lastKnownDevice = activeDevice;
    await _ble.disconnect();
    // Keep lastKnownDevice / bound for offline Device tab; clear live session only.
    activeDevice = lastKnownDevice;
    info = null;
    files = [];
    selectedFileIds.clear();
    selecting = false;
    recording = false;
    _snapshotLiveText();
    _currentRecording?.active = false;
    _recordWireStatus = 0;
    encryptReady = false;
    _crypto.resetSession();
    _crypto.clearBindSession();
    _resetAuthSessionState();
    _useLegacyFileList = false;
    _cancelPendingControlWaiters();
    phase = AppPhase.idle;
    statusMessage = null;
    connected = false;
    await BackgroundSyncService.stop();
    unawaited(_persistDevice());
    notifyListeners();
  }

  /// Display name for Device tab (live or last known).
  String get displayDeviceName =>
      activeDevice?.displayName ?? lastKnownDevice?.displayName ?? '设备';

  /// Snapshot used when offline.
  ScannedDevice? get displayDevice => activeDevice ?? lastKnownDevice;

  /// BLE `0x2E/0x01` ECDH handshake (Feishu `notifyEncryptFileData`).
  Future<bool> establishEncryptSession({
    Duration timeout = const Duration(seconds: 12),
    Duration mtuWaitTimeout = const Duration(seconds: 3),
  }) async {
    if (!_ble.isConnected) return false;
    if (encryptReady && _crypto.hasSession) return true;

    final mac =
        activeDevice?.macAddress ??
        info?.boxMac ??
        activeDevice?.id ??
        'unknown';
    statusMessage = '正在准备设备…';
    phase = AppPhase.busy;
    notifyListeners();

    final mtuLimit = await _ble.waitForUsableMtu(timeout: mtuWaitTimeout);
    if (!_ble.isConnected) {
      phase = AppPhase.idle;
      notifyListeners();
      return false;
    }

    _encryptCompleter = Completer<bool>();
    var handshakeFailureShouldDrop = false;
    String? dropReason;
    try {
      final pub = _crypto.ensureKeyPair();
      // Feishu stores MAC on EncryptMessageDispatch for session storage key.
      logs = [
        'ENCRYPT TX pub ${pub.length}B mac=$mac mtu=${mtuLimit ?? "?"}',
        ...logs,
      ].take(80).toList();
      await _ble.writeCommand(DeviceCommands.notifyEncryptPublicKey(pub));
      final ok = await _encryptCompleter!.future.timeout(timeout);
      encryptReady = ok;
      if (!ok && _ble.shouldDropOnHandshakeFailure) {
        handshakeFailureShouldDrop = true;
        dropReason = 'ECDH 握手失败（MTU 上限 ${mtuLimit ?? "?"}B）';
      } else {
        statusMessage = ok ? '设备已就绪' : '设备准备失败，请重新连接';
        phase = AppPhase.ready;
        notifyListeners();
      }
      return ok;
    } on TimeoutException {
      encryptReady = false;
      if (_ble.shouldDropOnHandshakeFailure) {
        handshakeFailureShouldDrop = true;
        dropReason = 'ECDH 握手超时（MTU 上限 ${mtuLimit ?? "?"}B）';
      } else {
        errorMessage = '设备准备超时，请重新连接';
        statusMessage = '设备准备超时，请重新连接';
        phase = AppPhase.ready;
        notifyListeners();
      }
      return false;
    } catch (e) {
      encryptReady = false;
      errorMessage = e.toString();
      phase = AppPhase.ready;
      notifyListeners();
      return false;
    } finally {
      _encryptCompleter = null;
      if (handshakeFailureShouldDrop) {
        await forceReconnect(reason: dropReason ?? 'ECDH 握手失败');
      }
    }
  }

  void _resetAuthSessionState() {
    if (_authCompleter != null && !_authCompleter!.isCompleted) {
      _authCompleter!.complete(null);
    }
    _authCompleter = null;
    if (_bindKeyCompleter != null && !_bindKeyCompleter!.isCompleted) {
      _bindKeyCompleter!.complete(false);
    }
    _bindKeyCompleter = null;
    _pendingBindEmail = null;
    authState = hasAuthCredentials
        ? DeviceAuthState.unknown
        : DeviceAuthState.unconfigured;
  }

  /// Firmware 03.56 / 03.66+ BLE authentication (`0B/03` optional + `0B/8B`).
  Future<bool> authenticateSession({
    Duration timeout = const Duration(seconds: 8),
  }) async {
    if (!_ble.isConnected) return false;
    final creds = authCredentials;
    if (creds == null || !creds.isValid) {
      authState = DeviceAuthState.unconfigured;
      notifyListeners();
      return false;
    }
    final bindingKey = creds.bindingKey!;
    final payload = DeviceCrypto.buildAuthPayload(
      accountId: creds.accountId,
      bindingKey: bindingKey,
    );
    if (payload == null) {
      authState = DeviceAuthState.failed;
      errorMessage = '绑定密钥格式无效';
      notifyListeners();
      return false;
    }

    authState = DeviceAuthState.authenticating;
    statusMessage = '正在进行设备认证…';
    errorMessage = null;
    phase = AppPhase.busy;
    notifyListeners();

    _authCompleter = Completer<int?>();
    try {
      final email = creds.email?.trim();
      if (email != null && email.isNotEmpty) {
        await _ble.writeCommand(DeviceCommands.sendAccount(email));
        await Future<void>.delayed(const Duration(milliseconds: 120));
      }
      logs = [
        'AUTH TX 0B/8B ${payload.length}B accountId=${creds.accountId.substring(0, creds.accountId.length < 8 ? creds.accountId.length : 8)}…',
        ...logs,
      ].take(80).toList();
      await _ble.writeCommand(DeviceCommands.authenticate(payload));

      final code = await _authCompleter!.future.timeout(timeout);
      if (code == 0x00) {
        authState = DeviceAuthState.authenticated;
        statusMessage = '设备已认证';
        errorMessage = null;
        phase = AppPhase.ready;
        notifyListeners();
        return true;
      }
      if (code == 0xFD) {
        authState = DeviceAuthState.noBindingKey;
        statusMessage = '设备未保存绑定密钥';
        errorMessage = '设备未保存绑定密钥（0xFD），请在设备页执行密钥绑定';
      } else if (code == 0xFF) {
        authState = DeviceAuthState.failed;
        statusMessage = '设备认证失败';
        errorMessage = '设备认证被拒绝（0xFF）：绑定密钥不匹配或设备时钟偏差过大';
      } else {
        authState = DeviceAuthState.failed;
        final hex = code == null
            ? '无响应'
            : '0x${code.toRadixString(16).padLeft(2, '0').toUpperCase()}';
        statusMessage = '设备认证失败';
        errorMessage = '设备认证失败（$hex）';
      }
      phase = AppPhase.ready;
      notifyListeners();
      return false;
    } on TimeoutException {
      authState = DeviceAuthState.failed;
      statusMessage = '设备认证超时';
      errorMessage = '设备认证超时，当前固件可能不支持 0B/8B 或连接已中断';
      phase = AppPhase.ready;
      notifyListeners();
      return false;
    } catch (e) {
      authState = DeviceAuthState.failed;
      errorMessage = e.toString();
      phase = AppPhase.ready;
      notifyListeners();
      return false;
    } finally {
      _authCompleter = null;
    }
  }

  /// Parse Android `btsnoop_hci.log` bytes for `0B/87` account ID, `0B/88`
  /// shared secret (→ HKDF binding key), and optional `0B/03` email.
  ExtractedBindingCredentials parseBtsnoopBytes(Uint8List bytes) =>
      BtsnoopParser.extract(bytes);

  /// Save imported or derived binding credentials and optionally authenticate
  /// immediately if connected.
  Future<bool> saveAuthCredentials(
    DeviceAuthCredentials creds, {
    bool authenticateNow = true,
  }) async {
    if (!creds.isValid) {
      errorMessage = 'Account ID 或 32 字节绑定密钥格式无效';
      notifyListeners();
      return false;
    }
    authCredentials = creds;
    authState = DeviceAuthState.unknown;
    errorMessage = null;
    if (_persistAuth) {
      await DeviceStore.saveAuth(creds);
    }
    notifyListeners();
    if (authenticateNow && _ble.isConnected) {
      final ok = await authenticateSession();
      if (ok) {
        await Future<void>.delayed(const Duration(milliseconds: 150));
        await syncTime();
        await listFiles();
      }
      return ok;
    }
    return true;
  }

  Future<void> clearAuthCredentials() async {
    authCredentials = null;
    authState = DeviceAuthState.unconfigured;
    if (_persistAuth) {
      await DeviceStore.clearAuth();
    }
    statusMessage = '已清除绑定密钥';
    notifyListeners();
  }

  Future<bool> _sendChecked(List<int> frame, {String? label}) async {
    if (!_ble.isConnected) {
      errorMessage = '未连接';
      notifyListeners();
      return false;
    }
    phase = AppPhase.busy;
    if (label != null) statusMessage = label;
    notifyListeners();
    try {
      await _ble.writeCommand(frame);
      // A command just went through — any earlier error (e.g. a stale
      // "未连接" from a command that raced a disconnect) is no longer true.
      errorMessage = null;
      return true;
    } catch (e) {
      errorMessage = e.toString();
      return false;
    } finally {
      phase = connected ? AppPhase.ready : AppPhase.idle;
      notifyListeners();
    }
  }

  Future<void> _send(List<int> frame, {String? label}) async {
    await _sendChecked(frame, label: label);
  }

  Future<void> refreshInfo({bool silent = false}) =>
      _send(DeviceCommands.getDeviceInfo(), label: silent ? null : '正在获取设备信息…');

  Timer? _batteryPollTimer;
  Completer<DeviceInfoModel?>? _infoCompleter;
  int _consecutiveInfoFailures = 0;
  int _idlePollTicks = 0;
  bool _relinking = false;
  bool _userDisconnected = false;
  bool _blePullActive = false;
  bool _realtimeActive = false;
  DateTime? _lastStreamRelinkAt;

  void _onBlePullConsumerChanged(bool active) {
    _blePullActive = active;
    _ble.hasActiveTransferConsumer = _blePullActive || _realtimeActive;
  }

  void _onRealtimeConsumerChanged(bool active) {
    _realtimeActive = active;
    _ble.hasActiveTransferConsumer = _blePullActive || _realtimeActive;
  }

  /// Forward app background/foreground state to BLE scanning so iOS background
  /// scans filter by the D3200 service UUID (required by CoreBluetooth).
  void setAppInBackground(bool inBackground) {
    _ble.backgroundScan = inBackground;
  }

  /// Actively query `01/01` and await the response to detect zombie BLE links
  /// (e.g., after macOS sleep/wake where CoreBluetooth fires no `didDisconnect`).
  ///
  /// Never runs while recording, live-streaming, transferring, or busy so an
  /// active recording or transfer is never interrupted by a slow health probe.
  Future<bool> probeDeviceHealth({
    int reconnectAfterFailures = 2,
    Duration timeout = const Duration(seconds: 6),
    bool silent = true,
  }) async {
    if (_disposed ||
        !connected ||
        _relinking ||
        recording ||
        realtimeState.active ||
        _liveProcessing ||
        isWifiExportSession ||
        _wifiExportStarting ||
        isExporting ||
        downloadingFileId != null ||
        _autoTransferRunning ||
        phase == AppPhase.busy ||
        phase == AppPhase.connecting) {
      return false;
    }
    if (!_ble.isConnected) {
      await forceReconnect(reason: '底层蓝牙已断开');
      return false;
    }

    if (!silent) {
      statusMessage = '正在检查设备状态…';
      notifyListeners();
    }

    final waiter = _infoCompleter = Completer<DeviceInfoModel?>();
    try {
      await _ble.writeCommand(DeviceCommands.getDeviceInfo());
      await waiter.future.timeout(timeout);
      _consecutiveInfoFailures = 0;
      return true;
    } catch (e) {
      _consecutiveInfoFailures++;
      logs = [
        'HEALTH PROBE failed (#$_consecutiveInfoFailures): $e',
        ...logs,
      ].take(80).toList();
      final disconnected = !_ble.isConnected;
      if (disconnected ||
          _consecutiveInfoFailures >=
              (reconnectAfterFailures < 1 ? 1 : reconnectAfterFailures)) {
        await forceReconnect(
          reason: disconnected
              ? '底层蓝牙已断开'
              : '连续 $_consecutiveInfoFailures 次设备信息超时（疑似蓝牙假死）',
        );
      }
      return false;
    } finally {
      if (identical(_infoCompleter, waiter)) {
        _infoCompleter = null;
      }
    }
  }

  /// Called after macOS wake (`NSWorkspace.didWakeNotification`) or app resume.
  /// Probes the active link with threshold 1 (immediate recovery on stale link),
  /// refreshes files if healthy and idle, or triggers reconnect if offline.
  Future<void> probeAfterWake({
    Duration settleDelay = const Duration(seconds: 2),
    Duration probeTimeout = const Duration(seconds: 6),
  }) async {
    if (settleDelay > Duration.zero) {
      await Future<void>.delayed(settleDelay);
    }
    if (_disposed ||
        _relinking ||
        _userDisconnected ||
        isWifiExportSession ||
        _wifiExportStarting ||
        isExporting ||
        _ble.isConnecting ||
        phase == AppPhase.connecting) {
      return;
    }
    if (connected) {
      if (recording || realtimeState.active || _liveProcessing) {
        return;
      }
      final ok = await probeDeviceHealth(
        reconnectAfterFailures: 1,
        timeout: probeTimeout,
        silent: true,
      );
      if (ok &&
          !_disposed &&
          connected &&
          !recording &&
          !_loadingFileListPages &&
          !isWifiExportSession) {
        unawaited(listFiles());
      }
    } else if (bound &&
        !_userDisconnected &&
        lastKnownDevice != null &&
        phase == AppPhase.idle) {
      logs = [
        'WAKE offline bound device — reconnecting immediately',
        ...logs,
      ].take(80).toList();
      _resetBoundReconnectBackoff();
      unawaited(startScan());
    }
  }

  /// Tear down a suspected stale BLE connection and restart reconnection.
  Future<void> forceReconnect({
    required String reason,
    Duration reconnectDelay = const Duration(milliseconds: 1500),
  }) async {
    if (_disposed ||
        _relinking ||
        isWifiExportSession ||
        _wifiExportStarting ||
        isExporting) {
      return;
    }
    _relinking = true;
    logs = ['FORCE RECONNECT ($reason)', ...logs].take(80).toList();
    _stopBatteryPoll();
    _fileListPageTimeout?.cancel();
    _loadingFileListPages = false;
    _useLegacyFileList = false;
    _cancelPendingControlWaiters();
    _completeFileRefresh();
    if (info != null) lastKnownInfo = info;
    if (activeDevice != null) lastKnownDevice = activeDevice;
    connected = false;
    info = null;
    files = [];
    selectedFileIds.clear();
    selecting = false;
    recording = false;
    _snapshotLiveText();
    _currentRecording?.active = false;
    _recordWireStatus = 0;
    encryptReady = false;
    _crypto.resetSession();
    _crypto.clearBindSession();
    _encryptCompleter = null;
    _resetAuthSessionState();
    _consecutiveInfoFailures = 0;
    _idlePollTicks = 0;
    phase = AppPhase.idle;
    statusMessage = '连接已失效，正在重新连接…';
    unawaited(_realtime.stop());
    realtimeState = const RealtimeStreamState();
    unawaited(_finishStreamStt());
    notifyListeners();

    try {
      await _ble.dropConnection();
      if (reconnectDelay > Duration.zero) {
        await Future<void>.delayed(reconnectDelay);
      }
    } finally {
      _relinking = false;
    }
    if (!_disposed &&
        bound &&
        !_explicitDisconnect &&
        !_userDisconnected &&
        !isWifiExportSession) {
      _resetBoundReconnectBackoff();
      unawaited(startScan());
    }
  }

  /// Poll device info while connected so mic/case battery stay fresh and stale
  /// links (no `didDisconnect` after sleep/wake) are detected and recovered.
  /// Every ~5 minutes while idle and not recording, quietly refresh the device
  /// file list to catch any missed `1A/0A` stop notifications.
  void _startBatteryPoll() {
    _batteryPollTimer?.cancel();
    _idlePollTicks = 0;
    if (!connected) return;
    _batteryPollTimer = Timer.periodic(const Duration(seconds: 30), (_) {
      if (_disposed || !connected || !_ble.isConnected) return;
      if (_relinking ||
          phase == AppPhase.busy ||
          phase == AppPhase.connecting ||
          isWifiExportSession ||
          _wifiExportStarting ||
          isExporting ||
          downloadingFileId != null ||
          _autoTransferRunning) {
        return;
      }
      unawaited(() async {
        final ok = await probeDeviceHealth(
          reconnectAfterFailures: 2,
          silent: true,
        );
        if (!ok || _disposed || !connected) return;
        _idlePollTicks++;
        if (_idlePollTicks % 10 == 0 &&
            !recording &&
            !_loadingFileListPages &&
            !isWifiExportSession &&
            !isExporting &&
            downloadingFileId == null &&
            !_autoTransferRunning) {
          unawaited(listFiles());
        }
      }());
    });
  }

  void _stopBatteryPoll() {
    _batteryPollTimer?.cancel();
    _batteryPollTimer = null;
    _idlePollTicks = 0;
  }

  @visibleForTesting
  Duration streamQuietWindow = StreamQuietPolicy.quietWindow;
  @visibleForTesting
  Duration streamQuietRelinkAfter = StreamQuietPolicy.relinkAfter;
  @visibleForTesting
  Duration streamQuietMaxWait = const Duration(seconds: 25);
  @visibleForTesting
  Duration streamQuietPollInterval = const Duration(milliseconds: 250);

  /// Wait until the D3200 stops streaming stray slices from a previously
  /// cancelled BLE transfer (D3200 has no stop-transfer command). If stray
  /// slices continue past [relinkAfter], relink BLE once with a fresh ECDH
  /// handshake and optional `0B/8B` authentication to stop the stream.
  Future<bool> waitForStreamQuiet({
    bool allowRelink = true,
    Duration? quietWindow,
    Duration? relinkAfter,
    Duration? maxWait,
    Duration? pollInterval,
  }) async {
    final effectiveQuietWindow = quietWindow ?? streamQuietWindow;
    final effectiveRelinkAfter = relinkAfter ?? streamQuietRelinkAfter;
    final effectiveMaxWait = maxWait ?? streamQuietMaxWait;
    final effectivePollInterval = pollInterval ?? streamQuietPollInterval;
    final initialAge = _ble.straySliceAge();
    final streamingRecently =
        _blePull.lastAttemptMayStillBeStreaming ||
        (initialAge != null && initialAge < effectiveQuietWindow);
    if (!streamingRecently) return true;

    final started = DateTime.now();
    logs = [
      'STREAM QUIET waiting for recorder slices to stop…',
      ...logs,
    ].take(80).toList();
    while (!_disposed && connected && _ble.isConnected) {
      final now = DateTime.now();
      final step = StreamQuietPolicy.next(
        sinceLastStray: _ble.straySliceAge(now: now),
        listened: now.difference(started),
        sinceRelink: _lastStreamRelinkAt == null
            ? null
            : now.difference(_lastStreamRelinkAt!),
        quietWindow: effectiveQuietWindow,
        relinkAfter: effectiveRelinkAfter,
        maxWait: effectiveMaxWait,
      );
      switch (step) {
        case StreamQuietStep.proceed:
          _blePull.lastAttemptMayStillBeStreaming = false;
          return true;
        case StreamQuietStep.wait:
          await Future<void>.delayed(effectivePollInterval);
          continue;
        case StreamQuietStep.relink:
          if (!allowRelink) {
            await Future<void>.delayed(effectivePollInterval);
            continue;
          }
          _lastStreamRelinkAt = now;
          _blePull.lastAttemptMayStillBeStreaming = false;
          final target = activeDevice ?? lastKnownDevice;
          if (target == null) return false;
          logs = [
            'STREAM QUIET relinking BLE to stop stray slices',
            ...logs,
          ].take(80).toList();
          await _ble.dropConnection();
          // A new BLE connection requires a brand-new ECDH session key and
          // 0B/8B authentication on 03.5x/03.6x; reset the old session state
          // before reconnecting so establishEncryptSession() never short-circuits.
          encryptReady = false;
          _crypto.resetSession();
          _crypto.clearBindSession();
          _encryptCompleter = null;
          _resetAuthSessionState();
          _useLegacyFileList = false;
          await Future<void>.delayed(const Duration(milliseconds: 400));
          try {
            await _ble.connect(target.id, serviceUuidHint: target.serviceUuid);
            final hsOk = await establishEncryptSession();
            if (!hsOk) return false;
            if (hasAuthCredentials) {
              final authOk = await authenticateSession();
              if (!authOk) return false;
            }
            return _ble.isConnected;
          } catch (e) {
            connected = _ble.isConnected;
            if (!connected) phase = AppPhase.idle;
            logs = [
              'STREAM QUIET relink failed: $e',
              ...logs,
            ].take(80).toList();
            notifyListeners();
            return false;
          }
        case StreamQuietStep.giveUp:
          return false;
      }
    }
    return false;
  }

  /// Called when Device tab is shown — force a fresh battery snapshot.
  Future<void> refreshInfoOnDeviceTabEnter() async {
    if (!connected || !_ble.isConnected) return;
    if (phase == AppPhase.busy || phase == AppPhase.connecting) return;
    if (isWifiExportSession || isExporting) return;
    await refreshInfo(silent: true);
  }

  Future<void> syncTime() => _send(DeviceCommands.syncTime(), label: '正在同步时钟…');

  Future<void> startRecord() async {
    await _startRecordChecked();
  }

  Future<bool> _startRecordChecked() async {
    await _settingsLoaded;
    if (_disposed) return false;
    await _yieldAutoTransfer();
    final sent = await _sendChecked(
      DeviceCommands.startRecord(),
      label: '正在开始录音…',
    );
    if (!sent) return false;
    // Optimistic; device will confirm via 0x18/0x82 or 1A06.
    _applyRecordStatus(1, source: 'app_start');
    return true;
  }

  Future<void> pauseRecord() async {
    final sent = await _sendChecked(
      DeviceCommands.pauseRecord(),
      label: '正在暂停录音…',
    );
    if (!sent) return;
    // Optimistic; device will confirm via 0x18/0x82 status 0/2.
    _applyRecordStatus(2, source: 'app_pause');
  }

  bool _stoppingRecording = false;
  Completer<void>? _pauseAckCompleter;
  Completer<bool>? _stopAckCompleter;
  Completer<int?>? _stopFileDoneCompleter;
  Completer<bool>? _deleteAckCompleter;
  Future<void> _deleteSerial = Future<void>.value();
  final Set<int> _pendingDeleteVerifyIds = {};

  void _cancelPendingControlWaiters() {
    _stoppingRecording = false;
    if (_pauseAckCompleter != null && !_pauseAckCompleter!.isCompleted) {
      _pauseAckCompleter!.complete();
    }
    _pauseAckCompleter = null;
    if (_stopAckCompleter != null && !_stopAckCompleter!.isCompleted) {
      _stopAckCompleter!.complete(false);
    }
    _stopAckCompleter = null;
    if (_stopFileDoneCompleter != null &&
        !_stopFileDoneCompleter!.isCompleted) {
      _stopFileDoneCompleter!.complete(null);
    }
    _stopFileDoneCompleter = null;
    if (_deleteAckCompleter != null && !_deleteAckCompleter!.isCompleted) {
      _deleteAckCompleter!.complete(false);
    }
    _deleteAckCompleter = null;
    if (_infoCompleter != null && !_infoCompleter!.isCompleted) {
      _infoCompleter!.complete(null);
    }
    _infoCompleter = null;
    _pendingDeleteVerifyIds.clear();
  }

  Future<T> _runSerializedDelete<T>(Future<T> Function() action) {
    final previous = _deleteSerial;
    final done = Completer<void>();
    _deleteSerial = done.future;
    return previous.then((_) => action()).whenComplete(done.complete);
  }

  /// Fully stop and close the active recording file on the D3200.
  ///
  /// Hardware-verified order (firmware 04.82): send pause (`18/82 02`) first,
  /// then stop (`18/82 00`) to close the file so the blinking LED stops, the
  /// next start opens a new file, and `1A/10` can delete it. Requires an
  /// explicit `18/82` reply (or `1A/0A` close notice) before marking the
  /// recording stopped.
  Future<void> stopRecord({
    Duration pauseAckTimeout = const Duration(milliseconds: 500),
    Duration stopAckTimeout = const Duration(seconds: 3),
    Duration fileDoneTimeout = const Duration(seconds: 3),
  }) async {
    if (!_ble.isConnected) {
      errorMessage = '未连接';
      notifyListeners();
      return;
    }
    _stoppingRecording = true;
    final pauseAck = _pauseAckCompleter = Completer<void>();
    var pauseAcked = false;
    try {
      final pausedSent = await _sendChecked(
        DeviceCommands.pauseRecord(),
        label: '正在停止录音…',
      );
      if (!pausedSent) return;
      try {
        await pauseAck.future.timeout(pauseAckTimeout);
        pauseAcked = true;
      } on TimeoutException {
        pauseAcked = false;
      }
      if (!_ble.isConnected) return;

      final stopAck = _stopAckCompleter = Completer<bool>();
      final doneAck = _stopFileDoneCompleter = Completer<int?>();
      final stoppedSent = await _sendChecked(
        DeviceCommands.stopRecord(),
        label: '正在结束录音…',
      );
      if (!stoppedSent) {
        _stoppingRecording = false;
        if (pauseAcked) {
          _applyRecordStatus(2, source: 'app_pause');
        }
        return;
      }

      var stopConfirmed = false;
      try {
        stopConfirmed = await stopAck.future.timeout(stopAckTimeout);
      } on TimeoutException {
        stopConfirmed = doneAck.isCompleted;
      }

      if (!stopConfirmed && !doneAck.isCompleted) {
        _stoppingRecording = false;
        if (pauseAcked) {
          _applyRecordStatus(2, source: 'app_pause');
          errorMessage = '未收到设备结束录音确认，文件可能处于暂停状态，请重试';
        } else {
          statusMessage = '停止录音未确认';
          errorMessage = '设备未响应停止录音指令，请检查蓝牙连接后重试';
        }
        notifyListeners();
        return;
      }

      int? closedFileId;
      try {
        closedFileId = await doneAck.future.timeout(fileDoneTimeout);
      } on TimeoutException {
        closedFileId = null;
      }
      _stoppingRecording = false;
      _applyRecordStatus(0, fileId: closedFileId, source: 'app_stop');
    } finally {
      _stoppingRecording = false;
      if (identical(_pauseAckCompleter, pauseAck)) {
        _pauseAckCompleter = null;
      }
      _stopAckCompleter = null;
      _stopFileDoneCompleter = null;
    }
  }

  /// Feishu `onAudioStatusChanged` / device-info recording bit:
  /// status `0` stop, `1` recording, `2` pause.
  /// Last wire status: 0=stop, 1=recording, 2=pause (for resume vs new take).
  int _recordWireStatus = 0;

  void _applyRecordStatus(
    int status, {
    int? fileId,
    int? durationSec,
    String source = '',
  }) {
    if (!_settingsReady) {
      unawaited(
        _settingsLoaded.then((_) {
          if (!_disposed) {
            _applyRecordStatus(
              status,
              fileId: fileId,
              durationSec: durationSec,
              source: source,
            );
          }
        }),
      );
      return;
    }
    final wasRecording = recording;
    final prevWire = _recordWireStatus;
    final active = status == 1;
    final retargetFile = active && fileId != null && fileId > 0;
    // Skip no-ops; still apply when a new live file id must retarget realtime.
    if (recording == active && !retargetFile && status == prevWire) {
      return;
    }
    recording = active;
    _recordWireStatus = status;
    // Keep DeviceInfoModel bit aligned so later device-info packets don't re-stick UI.
    if (info != null && info!.recording != active) {
      info = info!.copyWith(recording: active);
      lastKnownInfo = info;
    }

    if (active) {
      // New take after a full stop (not pause→resume): wipe live draft UI.
      final resumableProvider = _currentRecording?.configuration.provider;
      final resumeSameTake =
          prevWire == 2 &&
          (resumableProvider == SttProvider.moss ||
              resumableProvider == SttProvider.elevenlabs) &&
          (fileId == null ||
              _currentRecording?.fileId == null ||
              _currentRecording?.fileId == fileId);
      final resumedNewFile =
          (resumableProvider == SttProvider.moss ||
              resumableProvider == SttProvider.elevenlabs) &&
          fileId != null &&
          _currentRecording?.fileId != null &&
          _currentRecording?.fileId != fileId;
      if (prevWire == 0 ||
          resumedNewFile ||
          (source == 'app_start' && !resumeSameTake)) {
        unawaited(_beginNewLiveTranscriptSession());
      }
      _bindCurrentRecording(fileId: fileId);
      _currentRecording?.active = true;
      _currentRecording?.paused = false;
      // New take: re-enable PCM stream STT (may have fallen back last session).
      _preferStreamStt = true;
      pcmFramesDecoded = 0;
      statusMessage = fileId != null && fileId > 0 ? '录音中 · 文件 $fileId' : '录音中';
      // The current recording always streams live over BLE — transcription
      // depends on it. `autoRealtime` ("自动传输") only gates catching up on
      // already-finished, un-exported recordings (see _autoTransferMissingFiles).
      if (!isWifiExportSession) {
        if (fileId != null && fileId > 0) {
          unawaited(_startCurrentRecordingTransfer(fileId));
        } else {
          unawaited(
            _maybeStartAutoRealtime(
              reason: source.isEmpty ? 'record_status' : source,
            ),
          );
        }
      }
    } else {
      _snapshotLiveText();
      _currentRecording?.active = false;
      _currentRecording?.paused = status == 2;
      if (status == 0) _currentRecording?.ended = true;
      _currentRecording?.finalizing =
          status == 0 && (realtimeState.active || _sttStream != null);
      const label = '已停止录音';
      if (durationSec != null && durationSec > 0) {
        statusMessage = '$label（${durationSec}s）';
      } else {
        statusMessage = label;
      }
      if (wasRecording || realtimeState.active) {
        _realtime.onRecordingStopped();
      }
      if (status == 2) {
        // Pause is a hard boundary: disconnect Soniox immediately and reject
        // queued callbacks or a batch fallback from the paused take.
        _cancelStreamSttAfterPause();
      } else {
        // A full stop may finish gracefully while realtime audio settles.
        try {
          _sttStream?.finalizeUtterance();
        } catch (_) {}
      }
      if (status == 0 && !realtimeState.active) {
        final owner = _currentRecording;
        if (owner?.path != null) {
          unawaited(_enqueueMossRecording(owner!, owner.path!));
        }
      }
      // Refresh inventory after hardware/app stop so Files tab shows the clip.
      if (status == 0 && connected) {
        unawaited(listFiles());
      }
    }
    debugPrint(
      '[Record] status=$status active=$active src=$source '
      'fileId=$fileId was=$wasRecording',
    );
    notifyListeners();
  }

  /// Resolve current recording file id and start BLE realtime stream.
  /// Not gated by `autoRealtime` — the current recording always streams live
  /// so transcription keeps working regardless of the backlog-transfer setting.
  Future<void> _maybeStartAutoRealtime({required String reason}) async {
    if (!connected || !_ble.isConnected) return;
    if (isWifiExportSession) return;
    final recordingNow = recording || info?.recording == true;
    if (recordingNow) await _yieldAutoTransfer();

    if (!encryptReady) {
      await establishEncryptSession();
    }

    // Prefer list-with-end-time unless this connection fell back to 1A/0E
    // (firmware 03.68 returns empty 1B/0E after 0B/8B authentication).
    try {
      await _ble.writeCommand(_listFilesCommand());
    } catch (_) {
      try {
        await _ble.writeCommand(DeviceCommands.listFiles());
      } catch (e) {
        debugPrint('[Realtime] listFiles failed: $e');
      }
    }
    // Packet handler will call _kickRealtimeFromFileList when list arrives.
    statusMessage = recordingNow ? '实时传输：等待当前录音文件…' : '正在检查未导出录音…';
    notifyListeners();
    debugPrint('[Realtime] arm auto stream ($reason)');
  }

  void _kickRealtimeFromFileList(OfflineFileList list) {
    if (!connected) return;
    if (isWifiExportSession) return;
    if (!recording && info?.recording != true) return;

    final curr = list.currentTransportTimestamp;
    int? fileId;
    if (curr != null && curr > 0) {
      fileId = curr;
    } else if (recording || info?.recording == true) {
      // Fall back to newest offline entry (often the live file once listed).
      if (list.files.isNotEmpty) {
        fileId = list.files.first.fileId; // already sorted newest-first
      }
    }

    if (fileId == null || fileId <= 0) {
      if (recording || info?.recording == true) {
        statusMessage = '等待录音开始…';
        notifyListeners();
      }
      return;
    }

    if (realtimeState.active && realtimeState.fileId == fileId) return;

    unawaited(() async {
      try {
        await _startCurrentRecordingTransfer(fileId!);
        statusMessage = '正在接收录音…';
        notifyListeners();
      } catch (e) {
        errorMessage = '无法接收录音，请重新连接设备';
        notifyListeners();
      }
    }());
  }

  Future<void> _startCurrentRecordingTransfer(int fileId) async {
    _bindCurrentRecording(fileId: fileId);
    await _yieldAutoTransfer();
    if (!connected || !_ble.isConnected) return;
    if (!recording && info?.recording != true) return;
    await _realtime.startForFile(fileId);
  }

  Future<void> _yieldAutoTransfer() async {
    final done = _autoTransferDone;
    if (done == null) return;
    _autoTransferYieldRequested = true;
    _blePull.cancel();
    // Wait for the old sink and packet subscription to close before another
    // caller takes ownership of the shared BLE puller.
    await done.future;
  }

  Future<void> _yieldBleDownloads() async {
    await _yieldAutoTransfer();
    final manualDone = _manualBleDownloadDone;
    if (manualDone != null && !manualDone.isCompleted) {
      _blePull.cancel();
      await manualDone.future;
    }
  }

  var _fileListPage = 0;
  var _loadingFileListPages = false;
  var _useLegacyFileList = false;
  final List<OfflineFileEntry> _fileListPages = [];
  Timer? _fileListPageTimeout;
  Completer<void>? _fileRefreshDone;
  Timer? _fileRefreshTimeout;

  Uint8List _listFilesCommand({int page = 0}) => _useLegacyFileList
      ? DeviceCommands.listFiles(page: page)
      : DeviceCommands.listFilesWithEndTime(page: page);

  Future<void> refreshLocalFiles() async {
    if (_liveProcessing ||
        isExporting ||
        needsWifiJoin ||
        _catalogConversionRunning) {
      return;
    }
    await _loadLocalExports();
  }

  /// Pull-to-refresh remains active until the device inventory has arrived.
  Future<void> refreshDeviceFiles() {
    final pending = _fileRefreshDone;
    if (pending != null) return pending.future;
    if (!connected ||
        isExporting ||
        needsWifiJoin ||
        downloadingFileId != null ||
        phase == AppPhase.busy ||
        phase == AppPhase.connecting) {
      return Future<void>.value();
    }
    final done = _fileRefreshDone = Completer<void>();
    _fileRefreshTimeout = Timer(const Duration(seconds: 20), () {
      _loadingFileListPages = false;
      _fileListPageTimeout?.cancel();
      errorMessage = '刷新超时，请下拉重试';
      _completeFileRefresh();
      notifyListeners();
    });
    unawaited(() async {
      try {
        if (!_loadingFileListPages) await listFiles();
        if (!identical(_fileRefreshDone, done)) return;
        if (!connected || errorMessage != null) {
          _loadingFileListPages = false;
          _completeFileRefresh();
        }
      } catch (_) {
        if (!identical(_fileRefreshDone, done)) return;
        errorMessage = '刷新失败，请下拉重试';
        _loadingFileListPages = false;
        _completeFileRefresh();
        notifyListeners();
      }
    }());
    return done.future;
  }

  void _completeFileRefresh() {
    _fileRefreshTimeout?.cancel();
    _fileRefreshTimeout = null;
    final done = _fileRefreshDone;
    _fileRefreshDone = null;
    if (done != null && !done.isCompleted) done.complete();
  }

  Future<void> listFiles() {
    _fileListPageTimeout?.cancel();
    _fileListPage = 0;
    _fileListPages.clear();
    _loadingFileListPages = true;
    // The D3200 SDK's public getAllAudioRecordFiles() uses 1B/0E and fetches
    // subsequent pages whenever a response contains the full 10 entries.
    // Firmware 03.68 answers 1B/0E with an empty payload after 0B/8B auth, so
    // once detected we switch to 1A/0E for the rest of the connection.
    return _send(_listFilesCommand(page: _fileListPage), label: '正在获取录音列表…');
  }

  void _armFileListPageTimeout(int requestedPage) {
    _fileListPageTimeout?.cancel();
    _fileListPageTimeout = Timer(const Duration(seconds: 8), () {
      if (!_loadingFileListPages || _fileListPage != requestedPage) {
        return;
      }
      _loadingFileListPages = false;
      statusMessage = '${files.length} 条录音（第 ${requestedPage + 1} 页无响应）';
      _completeFileRefresh();
      notifyListeners();
    });
  }

  void _handleFileListPage(OfflineFileList list) {
    _fileListPageTimeout?.cancel();
    if (!_loadingFileListPages) {
      files = _sortFilesNewestFirst(list.files);
      statusMessage = '${files.length} 条录音';
      _kickRealtimeFromFileList(list);
      _scheduleAutoTransferMissing();
      return;
    }

    final byId = <int, OfflineFileEntry>{
      for (final file in _fileListPages) file.fileId: file,
      for (final file in list.files) file.fileId: file,
    };
    _fileListPages
      ..clear()
      ..addAll(byId.values);
    files = _sortFilesNewestFirst(_fileListPages);

    if (list.fileCount == 10) {
      _fileListPage++;
      final requestedPage = _fileListPage;
      statusMessage = '正在获取录音列表…（${files.length} 条）';
      notifyListeners();
      unawaited(
        Future<void>.delayed(const Duration(milliseconds: 50), () async {
          if (!connected || !_loadingFileListPages) return;
          try {
            await _ble.writeCommand(_listFilesCommand(page: _fileListPage));
            // The device may silently never answer this page (BLE hiccup,
            // busy firmware) — without a timeout _loadingFileListPages would
            // stay stuck true and this partial list would never finalize.
            _armFileListPageTimeout(requestedPage);
          } catch (error) {
            _loadingFileListPages = false;
            errorMessage = '无法获取全部录音，请刷新重试';
            _completeFileRefresh();
            notifyListeners();
          }
        }),
      );
      return;
    }

    _loadingFileListPages = false;
    if (_pendingDeleteVerifyIds.isNotEmpty) {
      final remainingIds = files.map((f) => f.fileId).toSet();
      final stillThere = _pendingDeleteVerifyIds.intersection(remainingIds);
      _pendingDeleteVerifyIds.clear();
      if (stillThere.isNotEmpty) {
        errorMessage = '部分录音未能从设备删除（可能尚未结束录音），请停止录音后重试';
      }
    }
    statusMessage = '${files.length} 条录音';
    _completeFileRefresh();
    _kickRealtimeFromFileList(list);
    _scheduleAutoTransferMissing();
  }

  /// Auto-refresh offline file inventory when the Files tab is shown.
  /// Skips if disconnected, mid-export, or already busy on the wire.
  Future<void> refreshFilesOnTabEnter() async {
    if (!connected) return;
    if (isExporting || needsWifiJoin) return;
    if (phase == AppPhase.busy || phase == AppPhase.connecting) return;
    await listFiles();
  }

  void _scheduleAutoTransferMissing() {
    if (_disposed || !autoRealtime || _autoTransferRunning) return;
    unawaited(
      Future<void>.delayed(
        const Duration(milliseconds: 200),
        _autoTransferMissingFiles,
      ),
    );
  }

  /// Catch up completed recordings over BLE without interrupting the current
  /// recording/realtime stream. Device and local lists remain newest-first.
  Future<void> _autoTransferMissingFiles() async {
    if (_disposed || _autoTransferRunning || !autoRealtime) return;
    if (_loadingFileListPages || downloadingFileId != null) return;
    if (!connected || !_ble.isConnected || files.isEmpty) return;
    if (recording || info?.recording == true || realtimeState.active) return;
    if (isWifiExportSession || isExporting || _wifiExportStarting) return;
    if (phase == AppPhase.connecting || phase == AppPhase.busy) return;

    _autoTransferRunning = true;
    final done = _autoTransferDone = Completer<void>();
    _autoTransferYieldRequested = false;
    notifyListeners();
    var exported = 0;
    final failed = <int>[];
    try {
      await _deletionsLoaded;
      await _loadLocalExports(notify: false);
      final completeIds = await _completeLocalExportIds(files);
      // Locally deleted recordings are intentionally absent locally; never
      // auto-transfer them back. Manual downloads still work and clear the
      // tombstone when the file registers again.
      final missing = ExportCatalog.unexportedNewestFirst(files, {
        ...completeIds,
        ...locallyDeletedFileIds,
      });
      if (_shouldYieldAutoTransfer) return;
      if (missing.isEmpty) {
        statusMessage = '已导出录音已是最新';
        return;
      }

      if (!encryptReady) await establishEncryptSession();
      if (_shouldYieldAutoTransfer) return;
      if (!await waitForStreamQuiet(allowRelink: true)) {
        statusMessage = '设备仍在传输上一条录音，稍后重试';
        return;
      }
      if (_shouldYieldAutoTransfer) return;
      phase = AppPhase.busy;

      for (final file in missing) {
        if (_shouldYieldAutoTransfer) break;
        if (_blePull.lastAttemptMayStillBeStreaming) {
          if (!await waitForStreamQuiet(allowRelink: true)) break;
          if (_shouldYieldAutoTransfer) break;
        }
        _autoDownloadingFileId = file.fileId;
        String progressMessage([String progress = '']) {
          final eligibleIds = files
              .map((file) => file.fileId)
              .where((id) => !locallyDeletedFileIds.contains(id))
              .toSet();
          final completed = eligibleIds.intersection(completeIds).length;
          return '自动传输 $completed/${eligibleIds.length}$progress · ${file.title}';
        }

        var lastProgressAt = DateTime.fromMillisecondsSinceEpoch(0);
        try {
          statusMessage = progressMessage();
          notifyListeners();
          final rawPath = await _blePull.pullFile(
            file,
            onProgress: (received, expected) {
              if (_shouldYieldAutoTransfer) return;
              final now = DateTime.now();
              if (now.difference(lastProgressAt) <
                  const Duration(milliseconds: 250)) {
                return;
              }
              lastProgressAt = now;
              final progress = expected > 0
                  ? ' ${(received * 100 / expected).clamp(0, 100).floor()}%'
                  : '';
              statusMessage = progressMessage(progress);
              notifyListeners();
            },
          );
          final path = await _convertExportToWav(rawPath, register: false);
          _registerExportedPaths([path]);
          completeIds.add(file.fileId);
          exported++;
          if (!_shouldYieldAutoTransfer) statusMessage = progressMessage();
          notifyListeners();
        } on BleFilePullCancelled {
          break;
        } catch (error) {
          failed.add(file.fileId);
          logs = [
            'AUTO EXPORT ${file.fileId} failed: $error',
            ...logs,
          ].take(80).toList();
          if (!connected || !_ble.isConnected) break;
        }
      }

      if (failed.isNotEmpty) {
        errorMessage = '有 ${failed.length} 条录音自动传输失败，刷新后将重试';
      }
      if (!_autoTransferYieldRequested) {
        statusMessage = exported > 0
            ? '已自动传输 $exported 条录音'
            : failed.isEmpty
            ? statusMessage
            : '自动传输未完成';
      }
    } finally {
      _autoDownloadingFileId = null;
      _autoTransferRunning = false;
      _autoTransferDone = null;
      if (downloadingFileId == null &&
          !_wifiExportStarting &&
          !isWifiExportSession) {
        phase = connected ? AppPhase.ready : AppPhase.idle;
      }
      done.complete();
      notifyListeners();
    }
  }

  bool get _shouldYieldAutoTransfer =>
      _disposed ||
      _autoTransferYieldRequested ||
      _wifiExportStarting ||
      isWifiExportSession ||
      !autoRealtime ||
      !connected ||
      !_ble.isConnected ||
      downloadingFileId != null ||
      recording ||
      info?.recording == true ||
      realtimeState.active;

  /// On-demand single-file download over BLE — no Wi‑Fi SoftAP setup needed.
  /// Wi‑Fi export is only worth the join dance for multiple files at once.
  Future<void> downloadFileOverBle(OfflineFileEntry file) async {
    if (_liveProcessing ||
        _isRecordingAudioLocked(file.fileId, localPathFor(file.fileId))) {
      errorMessage = '录音保存后再下载';
      notifyListeners();
      return;
    }
    if (!connected || !_ble.isConnected) {
      errorMessage = '请先通过 BLE 连接';
      notifyListeners();
      return;
    }
    if (!canDownloadOverBle) {
      errorMessage = '当前传输结束后再下载';
      notifyListeners();
      return;
    }

    final manualDone = _manualBleDownloadDone = Completer<void>();
    downloadingFileId = file.fileId;
    phase = AppPhase.busy;
    errorMessage = null;
    statusMessage = '正在下载 ${file.title}…';
    notifyListeners();
    var lastProgressAt = DateTime.fromMillisecondsSinceEpoch(0);
    try {
      await _yieldAutoTransfer();
      if (_wifiExportStarting || isWifiExportSession) return;
      final quiet = await waitForStreamQuiet(allowRelink: true);
      if (_wifiExportStarting || isWifiExportSession) return;
      if (!quiet) {
        errorMessage = '设备仍在传输上一条录音，请稍后再试';
        statusMessage = '设备忙，请稍后再试';
        return;
      }
      // The auto transfer may have finished this file while yielding.
      if ((await _completeLocalExportIds([file])).contains(file.fileId)) {
        statusMessage = '已下载 ${file.title}';
        return;
      }
      if (!encryptReady) await establishEncryptSession();
      if (!connected ||
          !_ble.isConnected ||
          _liveProcessing ||
          _wifiExportStarting ||
          isWifiExportSession) {
        return;
      }

      phase = AppPhase.busy;
      notifyListeners();
      final rawPath = await _blePull.pullFile(
        file,
        onProgress: (received, expected) {
          final now = DateTime.now();
          if (now.difference(lastProgressAt) <
              const Duration(milliseconds: 250)) {
            return;
          }
          lastProgressAt = now;
          final progress = expected > 0
              ? ' ${(received * 100 / expected).clamp(0, 100).floor()}%'
              : '';
          statusMessage = '正在下载$progress · ${file.title}';
          notifyListeners();
        },
      );
      final path = await _convertExportToWav(rawPath, register: false);
      _registerExportedPaths([path]);
      statusMessage = '已下载 ${file.title}';
    } on BleFilePullCancelled {
      if (!_wifiExportStarting && !isWifiExportSession) {
        statusMessage = '已取消下载';
      }
    } catch (e) {
      if (!_wifiExportStarting && !isWifiExportSession) {
        errorMessage = '下载失败，请重新连接设备后重试';
        statusMessage = '下载失败';
      }
    } finally {
      downloadingFileId = null;
      if (!_wifiExportStarting && !isWifiExportSession) {
        phase = connected ? AppPhase.ready : AppPhase.idle;
      }
      if (identical(_manualBleDownloadDone, manualDone)) {
        _manualBleDownloadDone = null;
      }
      if (!manualDone.isCompleted) manualDone.complete();
      notifyListeners();
      if (!_wifiExportStarting && !isWifiExportSession) {
        _scheduleAutoTransferMissing();
      }
    }
  }

  Future<Set<int>> _completeLocalExportIds(
    Iterable<OfflineFileEntry> deviceFiles,
  ) async {
    final complete = <int>{};
    for (final file in deviceFiles) {
      final path = localPathsByFileId[file.fileId];
      if (path == null) continue;
      try {
        final local = File(path);
        if (!await local.exists()) continue;
        if (await local.length() <= 0) continue;
        // The list size is not a byte count, and local exports are WAV or
        // raw Opus, so compare audio duration rather than file size.
        final expectedMs = file.durationMs;
        final duration = expectedMs > 0 ? await AudioDuration.read(path) : null;
        if (duration == null ||
            duration.inMilliseconds >= (expectedMs * 0.95).floor()) {
          complete.add(file.fileId);
        }
      } catch (_) {}
    }
    return complete;
  }

  Future<Directory> _localExportDirectory() async {
    Directory base;
    try {
      base = await getApplicationDocumentsDirectory();
    } catch (_) {
      base = Directory.systemTemp;
    }
    return Directory(p.join(base.path, 'AnkerRecorder', 'exports'));
  }

  Future<void> _loadLocalExports({bool notify = true}) async {
    try {
      final dir = await _localExportDirectory();
      if (!await dir.exists()) {
        if (notify) notifyListeners();
        return;
      }
      final paths = <String>[];
      await for (final entity in dir.list(followLinks: false)) {
        if (entity is! File) continue;
        final name = p.basename(entity.path);
        if (ExportCatalog.isSupportedExportPath(name)) {
          paths.add(entity.path);
        }
      }
      _registerExportedPaths([...exportedPaths, ...paths]);
      final wavIds = paths
          .where((path) => path.endsWith('.wav'))
          .map(ExportCatalog.fileIdFromPath)
          .whereType<int>()
          .toSet();
      unawaited(_convertRawOnlyExports(paths, wavIds));
      if (notify) notifyListeners();
    } catch (error) {
      debugPrint('[Exports] load local catalog failed: $error');
    }
  }

  Future<void> _convertRawOnlyExports(
    Iterable<String> paths,
    Set<int> wavIds,
  ) async {
    if (_catalogConversionRunning) return;
    _catalogConversionRunning = true;
    try {
      for (final path in paths.where((path) => path.endsWith('.opus'))) {
        final id = ExportCatalog.fileIdFromPath(path);
        if (id == null || !wavIds.contains(id)) {
          await _convertExportToWav(path);
        }
      }
    } finally {
      _catalogConversionRunning = false;
    }
  }

  /// Copy local recordings and their transcripts to a user-selected folder.
  Future<({int audios, int transcripts, List<String> failed})> saveLocalCopies(
    Iterable<String> paths,
    String destinationPath,
  ) async {
    final destination = Directory(destinationPath);
    var audios = 0;
    var transcripts = 0;
    final failed = <String>[];

    try {
      if (!await destination.exists()) {
        await destination.create(recursive: true);
      }
    } catch (e) {
      return (audios: 0, transcripts: 0, failed: ['无法写入所选文件夹，请更换位置后重试']);
    }

    for (final path in paths.toSet()) {
      final source = File(path);
      final name = p.basename(path);
      try {
        _requireFinishedRecording(path);
        if (!await source.exists()) throw StateError('录音文件不存在');
        final audioTarget = p.join(destination.path, name);
        if (!p.equals(p.absolute(path), p.absolute(audioTarget))) {
          await source.copy(audioTarget);
        }
        audios++;

        final transcript = transcriptForPath(path)?.trim();
        if (transcript != null && transcript.isNotEmpty) {
          final stem = name.replaceFirst(
            RegExp(r'\.(?:wav|opus(?:\.bin)?)$'),
            '',
          );
          final textTarget = File(p.join(destination.path, '$stem.txt'));
          await textTarget.writeAsString(
            normalizeSttText(transcript),
            flush: true,
          );
          transcripts++;
        }
      } catch (e) {
        failed.add('$name：无法保存，请重试');
      }
    }

    statusMessage = failed.isEmpty
        ? '已另存 $audios 个录音、$transcripts 份转写'
        : '另存完成：$audios 个录音，${failed.length} 个失败';
    errorMessage = failed.isEmpty ? null : failed.join('\n');
    notifyListeners();
    return (audios: audios, transcripts: transcripts, failed: failed);
  }

  /// Materialize the selected recordings and transcript sidecars for the
  /// platform share sheet (AirDrop, Save to Files, and other apps on iOS).
  Future<List<String>> prepareLocalSharePaths(Iterable<String> paths) async {
    final result = <String>[];
    final sidecarDir = Directory(
      p.join(Directory.systemTemp.path, 'AnkerRecorder', 'share'),
    );
    await sidecarDir.create(recursive: true);

    for (final path in paths.toSet()) {
      _requireFinishedRecording(path);
      final audio = File(path);
      if (!await audio.exists()) continue;
      result.add(path);

      final transcript = transcriptForPath(path)?.trim();
      if (transcript == null || transcript.isEmpty) continue;
      final name = p.basename(path);
      final stem = name.replaceFirst(RegExp(r'\.(?:wav|opus(?:\.bin)?)$'), '');
      final sidecar = File(p.join(sidecarDir.path, '$stem.txt'));
      await sidecar.writeAsString(normalizeSttText(transcript), flush: true);
      result.add(sidecar.path);
    }
    return result;
  }

  Future<({int deleted, List<String> failed})> deleteLocalExports(
    Iterable<String> paths,
  ) async {
    final selected = paths.toSet();
    final removed = <String>{};
    final newlyDeletedIds = <int>{};
    var deleted = 0;
    final failed = <String>[];

    for (final path in selected) {
      final id = ExportCatalog.fileIdFromPath(path);
      final logicalPaths = id == null
          ? <String>{path}
          : <String>{
              path,
              p.join(p.dirname(path), '$id.wav'),
              p.join(p.dirname(path), '$id.opus'),
              p.join(p.dirname(path), '$id.ogg'),
              p.join(p.dirname(path), '$id.opus.bin'),
            };
      try {
        _requireFinishedRecording(path);
        if (_fileJobKey == _recordingKey(path: path)) {
          throw StateError('处理完成后再删除');
        }
        // Clips carry their own synthetic ids and a `.clip.json` sidecar;
        // only real device recordings get a do-not-auto-transfer tombstone.
        final isClip =
            id != null &&
            await File(p.join(p.dirname(path), '$id.clip.json')).exists();
        if (playingPath == path || (id != null && playingFileId == id)) {
          await stopPlayback();
        }
        for (final candidate in logicalPaths) {
          final file = File(candidate);
          if (await file.exists()) await file.delete();
          transcriptsByPath.remove(candidate);
          speakerAliasesByPath.remove(candidate);
          _localDurations.remove(candidate);
        }
        if (id != null) {
          final highlights = recordingHighlightsFile(path, id);
          try {
            if (await highlights.exists()) await highlights.delete();
          } on FileSystemException catch (error) {
            debugPrint('[Exports] Could not remove highlights for $id: $error');
          }
          transcriptsByFileId.remove(id);
          speakerAliasesByFileId.remove(id);
          // A clip's sidecar shares its own (synthetic) id; deleting any
          // recording also clears a same-id clip sidecar if one exists.
          final clipSidecar = File(p.join(p.dirname(path), '$id.clip.json'));
          try {
            if (await clipSidecar.exists()) await clipSidecar.delete();
          } on FileSystemException catch (error) {
            debugPrint(
              '[Exports] Could not remove clip sidecar for $id: $error',
            );
          }
        }
        final key = _recordingKey(path: path);
        await _mossJobs.discard(key);
        _transcriptMetadata.remove(key);
        _recordingTranslations.remove(key);
        _recordingErrors.remove(key);
        _recordingSessions.removeWhere(
          (_, session) =>
              id != null && session.fileId == id || session.path == path,
        );
        removed.add(path);
        deleted++;
        if (id != null && !isClip) newlyDeletedIds.add(id);
      } catch (error) {
        failed.add('${p.basename(path)}：无法删除，请稍后重试');
      }
    }

    exportedPaths.removeWhere((path) {
      final id = ExportCatalog.fileIdFromPath(path);
      return removed.contains(path) ||
          (id != null &&
              removed.any((item) => ExportCatalog.fileIdFromPath(item) == id));
    });
    _registerExportedPaths(exportedPaths);
    await _persistTranscripts();
    if (newlyDeletedIds.isNotEmpty) {
      locallyDeletedFileIds.addAll(newlyDeletedIds);
      await _persistLocalDeletions();
    }
    statusMessage = failed.isEmpty
        ? '已删除 $deleted 个本地录音'
        : '已删除 $deleted 个录音，${failed.length} 个失败';
    errorMessage = failed.isEmpty ? null : failed.join('\n');
    notifyListeners();
    return (deleted: deleted, failed: failed);
  }

  Future<String> renameLocalExport(String path, String label) async {
    _requireFinishedRecording(path);
    if (_fileJobKey == _recordingKey(path: path)) throw StateError('处理完成后再重命名');
    final mossJob = _mossJobs.active;
    if (mossJob?.recordingKey == _recordingKey(path: path) &&
        (mossJob?.stage == MossJobStage.queued ||
            mossJob?.stage == MossJobStage.uploadUnknown)) {
      throw StateError('上传完成后再重命名');
    }
    final source = File(path);
    if (!await source.exists()) throw StateError('文件不存在');

    final targetName = ExportCatalog.renamedFileName(path, label);
    final targetPath = p.join(p.dirname(path), targetName);
    if (targetPath == path) return path;
    final target = File(targetPath);
    if (await target.exists()) throw StateError('同名文件已存在');

    final id = ExportCatalog.fileIdFromPath(path);
    if (playingPath == path || (id != null && playingFileId == id)) {
      await stopPlayback();
    }

    await source.rename(targetPath);
    await _mossJobs.rename(
      _recordingKey(path: path),
      _recordingKey(path: targetPath),
      targetPath,
    );

    final transcript = transcriptsByPath.remove(path);
    if (transcript != null) transcriptsByPath[targetPath] = transcript;
    final aliases = speakerAliasesByPath.remove(path);
    if (aliases != null) speakerAliasesByPath[targetPath] = aliases;
    for (final session in _recordingSessions.values) {
      if (session.path == path) session.path = targetPath;
    }
    final cachedDuration = _localDurations.remove(path);
    if (cachedDuration != null) _localDurations[targetPath] = cachedDuration;
    final renamedPaths = exportedPaths
        .map((item) => item == path ? targetPath : item)
        .toList();
    exportedPaths = [];
    _registerExportedPaths(renamedPaths);
    await _persistTranscripts();

    statusMessage = '已重命名为 $targetName';
    errorMessage = null;
    notifyListeners();
    return targetPath;
  }

  void _registerExportedPaths(Iterable<String> paths) {
    // A recording that is present locally again (manual download, Wi-Fi
    // export, …) is no longer tombstoned against auto-transfer.
    final presentIds = paths
        .map(ExportCatalog.fileIdFromPath)
        .whereType<int>()
        .toSet();
    if (presentIds.isNotEmpty &&
        locallyDeletedFileIds.intersection(presentIds).isNotEmpty) {
      locallyDeletedFileIds.removeWhere(presentIds.contains);
      unawaited(_persistLocalDeletions());
    }
    exportedPaths = ExportCatalog.newestPathsFirst([
      ...exportedPaths,
      ...paths,
    ]);
    localPathsByFileId.clear();
    for (final path in exportedPaths) {
      final id = ExportCatalog.fileIdFromPath(path);
      if (id != null) localPathsByFileId[id] = path;
    }
    _localDurations.removeWhere((path, _) => !exportedPaths.contains(path));
  }

  Duration? localDurationForPath(String path) {
    final cached = _localDurations[path];
    if (cached != null) return cached;
    if (_durationLoads.add(path)) unawaited(_loadLocalDuration(path));
    return null;
  }

  Future<void> _loadLocalDuration(String path) async {
    try {
      final value = await AudioDuration.read(path);
      if (value != null && exportedPaths.contains(path)) {
        _localDurations[path] = value;
        notifyListeners();
      }
    } finally {
      _durationLoads.remove(path);
    }
  }

  Future<String> _convertExportToWav(
    String path, {
    bool register = true,
    List<String>? conversionFailures,
  }) async {
    if (!path.endsWith('.opus')) return path;
    final existing = _wavConversions[path];
    final ownsConversion = existing == null;
    final conversion = existing ?? OpusWave.convertRawFile(path);
    if (ownsConversion) {
      _wavConversions[path] = conversion;
    }
    try {
      final wavPath = await conversion;
      if (register) {
        _registerExportedPaths([wavPath]);
        if (errorMessage == '无法准备播放，录音已保留，请重试') {
          errorMessage = null;
        }
        notifyListeners();
      }
      return wavPath;
    } catch (error) {
      debugPrint('[Exports] WAV conversion failed for $path: $error');
      final failure = '${p.basename(path)}: $error';
      if (conversionFailures != null) {
        conversionFailures.add(failure);
      } else {
        errorMessage = '无法准备播放，录音已保留，请重试';
        notifyListeners();
      }
      return path;
    } finally {
      if (ownsConversion && identical(_wavConversions[path], conversion)) {
        _wavConversions.remove(path);
      }
    }
  }

  @visibleForTesting
  Duration deleteAckTimeout = const Duration(seconds: 10);

  /// Delete a single recording on the recorder (`1A/10`).
  ///
  /// Serializes overlapping delete requests, yields any running auto-transfer,
  /// refuses while recording or manually downloading, waits for the device's
  /// `1A/10` success ACK before removing the row, and refreshes the device list
  /// to verify the file actually disappeared.
  Future<void> deleteFile(int fileId) => _runSerializedDelete(() async {
    if (!connected || !_ble.isConnected) {
      errorMessage = '请先通过 BLE 连接';
      notifyListeners();
      return;
    }
    if (recording || info?.recording == true) {
      errorMessage = '录音豆正在录音，录完再删除';
      notifyListeners();
      return;
    }
    if (_isRecordingAudioLocked(fileId, localPathFor(fileId))) {
      errorMessage = '录音保存后再删除';
      notifyListeners();
      return;
    }
    if (downloadingFileId != null) {
      errorMessage = '正在下载录音，下载完成后再删除';
      notifyListeners();
      return;
    }
    await _yieldAutoTransfer();
    if (_disposed ||
        _wifiExportStarting ||
        isWifiExportSession ||
        !connected ||
        !_ble.isConnected) {
      return;
    }
    if (recording || info?.recording == true) {
      errorMessage = '录音豆正在录音，录完再删除';
      notifyListeners();
      return;
    }
    if (downloadingFileId != null) {
      errorMessage = '正在下载录音，下载完成后再删除';
      notifyListeners();
      return;
    }
    final ack = _deleteAckCompleter = Completer<bool>();
    final sent = await _sendChecked(
      DeviceCommands.deleteFile(fileId),
      label: '正在删除文件…',
    );
    if (!sent) {
      if (identical(_deleteAckCompleter, ack)) _deleteAckCompleter = null;
      errorMessage = '删除失败，请检查连接后重试';
      notifyListeners();
      return;
    }
    bool confirmed;
    try {
      confirmed = await ack.future.timeout(deleteAckTimeout);
    } on TimeoutException {
      confirmed = false;
    } finally {
      if (identical(_deleteAckCompleter, ack)) _deleteAckCompleter = null;
    }
    if (!confirmed) {
      statusMessage = '删除失败';
      errorMessage = '设备未确认删除该录音，请稍后重试';
      notifyListeners();
      return;
    }
    files.removeWhere((file) => file.fileId == fileId);
    selectedFileIds.remove(fileId);
    if (locallyDeletedFileIds.remove(fileId)) {
      unawaited(_persistLocalDeletions());
    }
    _pendingDeleteVerifyIds.add(fileId);
    statusMessage = '文件已删除';
    errorMessage = null;
    notifyListeners();
    unawaited(listFiles());
  });

  Future<int> deleteSelectedDeviceFiles() => _runSerializedDelete(() async {
    if (!_ble.isConnected || selectedFileIds.isEmpty) return 0;
    if (recording || info?.recording == true) {
      errorMessage = '录音豆正在录音，录完再删除';
      notifyListeners();
      return 0;
    }
    if (downloadingFileId != null) {
      errorMessage = '正在下载录音，下载完成后再删除';
      notifyListeners();
      return 0;
    }
    final ids = selectedFileIds
        .where((id) => !_isRecordingAudioLocked(id, localPathFor(id)))
        .toList();
    if (ids.isEmpty) return 0;
    await _yieldAutoTransfer();
    if (_disposed ||
        !_ble.isConnected ||
        recording ||
        info?.recording == true ||
        downloadingFileId != null) {
      return 0;
    }
    phase = AppPhase.busy;
    errorMessage = null;
    final deletedIds = <int>[];
    notifyListeners();
    try {
      for (var i = 0; i < ids.length; i++) {
        statusMessage = '正在删除 ${i + 1}/${ids.length}…';
        notifyListeners();
        final ack = _deleteAckCompleter = Completer<bool>();
        try {
          await _ble.writeCommand(DeviceCommands.deleteFile(ids[i]));
          final ok = await ack.future.timeout(deleteAckTimeout);
          if (ok) {
            deletedIds.add(ids[i]);
          }
        } on TimeoutException {
          // Leave unconfirmed item in list.
        } finally {
          if (identical(_deleteAckCompleter, ack)) _deleteAckCompleter = null;
        }
        await Future<void>.delayed(const Duration(milliseconds: 150));
      }
      final deletedSet = deletedIds.toSet();
      files.removeWhere((file) => deletedSet.contains(file.fileId));
      if (locallyDeletedFileIds.intersection(deletedSet).isNotEmpty) {
        locallyDeletedFileIds.removeAll(deletedSet);
        unawaited(_persistLocalDeletions());
      }
      _pendingDeleteVerifyIds.addAll(deletedSet);
      selectedFileIds.removeAll(deletedSet);
      if (deletedIds.length == ids.length) {
        selecting = false;
        statusMessage = '已删除 ${deletedIds.length} 个设备端录音';
      } else {
        errorMessage = '部分录音未删除（${deletedIds.length}/${ids.length}），请刷新后重试';
      }
      await Future<void>.delayed(const Duration(milliseconds: 250));
      await listFiles();
    } catch (error) {
      errorMessage = '部分录音未删除，请刷新后重试';
    } finally {
      phase = connected ? AppPhase.ready : AppPhase.idle;
      notifyListeners();
    }
    return deletedIds.length;
  });

  /// Last bind/unbind we sent: true=bind, false=unbind, null=unknown.
  /// Feishu uses the same RX id (0x87) for both; we need this to interpret ACKs.
  bool? _pendingBindRequest;
  Timer? _postBindFileRefreshTimer;

  void _schedulePostBindFileRefresh() {
    _postBindFileRefreshTimer?.cancel();
    _postBindFileRefreshTimer = Timer(const Duration(milliseconds: 700), () {
      if (!connected || !bound || isExporting || needsWifiJoin) return;
      unawaited(listFiles());
    });
  }

  Future<void> bindDevice() async {
    _pendingBindRequest = true;
    await _send(DeviceCommands.bind(), label: '正在绑定…');
  }

  /// Firmware 03.56 / 03.66+ extended binding (`0B/87` with accountId +
  /// timestamp + P-256 public key → `0B/88` with device pubkey + ECDH shared
  /// secret). Persists the derived `binding_key` and immediately authenticates.
  ///
  /// After ACKing `0B/87`, firmware 03.68 waits for the user to press the
  /// charging-case button before emitting `0B/88`, so default timeout is 60s.
  Future<bool> bindDeviceWithKey({
    String? accountId,
    String? email,
    Duration timeout = const Duration(seconds: 60),
  }) async {
    if (!_ble.isConnected) {
      errorMessage = '未连接';
      notifyListeners();
      return false;
    }
    final session = _crypto.startBindSession(
      accountId: accountId ?? authCredentials?.accountId,
    );
    _pendingBindRequest = true;
    _pendingBindEmail = email?.trim().isEmpty == true
        ? authCredentials?.email
        : email?.trim();
    _bindKeyCompleter = Completer<bool>();

    statusMessage = '请按一下充电盒按键确认密钥绑定…';
    errorMessage = null;
    phase = AppPhase.busy;
    notifyListeners();

    try {
      logs = [
        'BIND TX 0B/87 key-bind id=${session.accountId.substring(0, session.accountId.length < 8 ? session.accountId.length : 8)}… pub=${session.publicKey.length}B',
        ...logs,
      ].take(80).toList();
      await _ble.writeCommand(
        DeviceCommands.bindWithKey(
          accountId: session.accountId,
          publicKey: session.publicKey,
        ),
      );
      final ok = await _bindKeyCompleter!.future.timeout(timeout);
      phase = AppPhase.ready;
      if (ok) {
        statusMessage = '密钥绑定成功，正在认证…';
        notifyListeners();
        final authed = await authenticateSession();
        if (authed) {
          await Future<void>.delayed(const Duration(milliseconds: 150));
          await syncTime();
          await listFiles();
        }
        return authed;
      }
      statusMessage = '密钥绑定失败';
      errorMessage ??= '设备拒绝了密钥绑定（若已绑定官方 App，请先在官方 App 解绑，或改用导入绑定密钥）';
      notifyListeners();
      return false;
    } on TimeoutException {
      _crypto.clearBindSession();
      phase = AppPhase.ready;
      statusMessage = '密钥绑定超时';
      errorMessage = '等待设备 0B/88 响应超时（如设备需要按键确认，请按设备按键后重试）';
      notifyListeners();
      return false;
    } catch (e) {
      _crypto.clearBindSession();
      phase = AppPhase.ready;
      errorMessage = e.toString();
      notifyListeners();
      return false;
    } finally {
      _bindKeyCompleter = null;
      _pendingBindEmail = null;
    }
  }

  /// Unbind with the stock Feishu payload. This preserves recordings and
  /// disconnects BLE after a successful ACK.
  Future<void> unbindDevice() async {
    _postBindFileRefreshTimer?.cancel();
    _pendingBindRequest = false;
    await _send(DeviceCommands.unbind(), label: '正在解绑…');
  }

  Future<void> resetDevice() =>
      _send(DeviceCommands.resetDevice(), label: '正在恢复出厂…');

  Future<void> setFindMy(bool on) =>
      _send(DeviceCommands.setFindMy(on), label: on ? '正在开启查找…' : '正在关闭查找…');

  // ── Wi‑Fi batch export ────────────────────────────────────────────────

  /// Snapshot of files to transfer, taken while still BLE-connected. Joining
  /// the device's SoftAP for the actual transfer causes a natural BLE drop,
  /// which wipes `files`/`selectedFileIds` — continueWifiExport() must not
  /// re-derive its target list from those afterwards or it sees nothing.
  List<OfflineFileEntry> _pendingExportTargets = [];
  int _wifiExportRun = 0;

  /// Open device SoftAP and wait for IP:port. UI should then prompt join.
  ///
  /// Any active BLE download (auto-transfer or manual single-file pull) yields
  /// immediately so Wi-Fi fast transfer is always available.
  Future<WifiEndpoint?> beginWifiExport({List<OfflineFileEntry>? files}) async {
    if (_liveProcessing) {
      errorMessage = '录音保存后再导出';
      notifyListeners();
      return null;
    }
    if (!_ble.isConnected) {
      errorMessage = '请先通过 BLE 连接';
      notifyListeners();
      return null;
    }
    if (!canStartWifiExport) {
      errorMessage = '请等待当前操作完成后再试';
      notifyListeners();
      return null;
    }
    final requested =
        files ??
        (selectedFileIds.isNotEmpty
            ? selectedUnexportedFiles
            : unexportedFiles);
    var targets = requested
        .where(
          (file) =>
              !_isRecordingAudioLocked(file.fileId, localPathFor(file.fileId)),
        )
        .toList();
    if (targets.isEmpty) {
      errorMessage = files != null
          ? '录音正在保存，请稍后再试'
          : (selectedFileIds.isNotEmpty ? '所选录音均已导出' : '所有录音均已导出');
      notifyListeners();
      return null;
    }

    final run = ++_wifiExportRun;
    _wifiExportStarting = true;
    _pendingExportTargets = List.of(targets);
    errorMessage = null;
    phase = AppPhase.busy;
    statusMessage = '正在准备下载…';
    notifyListeners();

    try {
      await _yieldBleDownloads();
      if (_disposed || run != _wifiExportRun) return null;
      // On real hardware, asking for SoftAP while the recorder is still
      // draining slices from a cancelled BLE pull produces a bare ACK and the
      // hotspot never starts. Wait for silence (or relink once) first.
      final quiet = await waitForStreamQuiet(allowRelink: true);
      if (_disposed || run != _wifiExportRun) return null;
      if (!quiet) {
        _pendingExportTargets = [];
        phase = connected ? AppPhase.ready : AppPhase.idle;
        errorMessage = '设备仍在传输上一条录音，请稍后再试 Wi‑Fi 导出';
        statusMessage = null;
        notifyListeners();
        return null;
      }
      if (!connected || !_ble.isConnected || _liveProcessing) {
        _pendingExportTargets = [];
        phase = connected ? AppPhase.ready : AppPhase.idle;
        statusMessage = null;
        notifyListeners();
        return null;
      }

      // Drop any target that finished downloading locally while yielding BLE.
      final completeIds = await _completeLocalExportIds(targets);
      if (_disposed || run != _wifiExportRun) return null;
      targets = targets
          .where((file) => !completeIds.contains(file.fileId))
          .toList();
      if (targets.isEmpty) {
        _pendingExportTargets = [];
        phase = connected ? AppPhase.ready : AppPhase.idle;
        statusMessage = '录音已下载';
        notifyListeners();
        return null;
      }
      _pendingExportTargets = List.of(targets);

      // Ensure ECDH session before SoftAP so file keys can be unwrapped.
      if (!encryptReady) {
        final ok = await establishEncryptSession();
        if (_disposed || run != _wifiExportRun) return null;
        if (!ok) {
          statusMessage = '录音暂时无法解密，请重新连接设备后重试';
          notifyListeners();
        }
      }

      statusMessage = '正在开启设备 Wi‑Fi…';
      notifyListeners();

      final ep = await _wifi.openSoftAp(
        startupDelay: wifiSoftApStartupDelay,
        onConfigured: () async {
          // Match Soundcore SDK handleConfigSuccess(): preserve the encryption
          // session, disconnect BLE, then let the recorder finish SoftAP startup.
          _stopBatteryPoll();
          await _ble.disconnect();
        },
      );
      if (_disposed || run != _wifiExportRun) return null;
      statusMessage = '请连接 Wi‑Fi「${ep.ssid}」，然后点「继续导出」';
      // Stay "busy" while awaiting join so other ops don't collide.
      notifyListeners();
      return ep;
    } catch (e) {
      if (_disposed || run != _wifiExportRun) return null;
      errorMessage = e.toString();
      phase = connected ? AppPhase.ready : AppPhase.idle;
      statusMessage = null;
      notifyListeners();
      return null;
    } finally {
      _wifiExportStarting = false;
      if (!_disposed) notifyListeners();
    }
  }

  /// After user joined SoftAP, run WebSocket transfer for selection (or all).
  Future<List<String>> continueWifiExport() async {
    final run = _wifiExportRun;
    final ep = exportProgress.endpoint;
    if (ep == null) {
      const msg = '设备 Wi‑Fi 未就绪，请重新开始导出';
      errorMessage = msg;
      // The join sheet only reads exportProgress.error, not errorMessage —
      // without this it silently resets with no visible feedback.
      exportProgress = exportProgress.copyWith(
        phase: ExportPhase.error,
        error: msg,
      );
      notifyListeners();
      return const [];
    }
    final targets = _pendingExportTargets;
    if (targets.isEmpty) {
      const msg = '未选择文件';
      errorMessage = msg;
      exportProgress = exportProgress.copyWith(
        phase: ExportPhase.error,
        error: msg,
      );
      notifyListeners();
      return const [];
    }

    phase = AppPhase.busy;
    statusMessage = encryptReady ? '正在通过 Wi‑Fi 传输并解密…' : '正在通过 Wi‑Fi 传输（原始密文）…';
    notifyListeners();

    try {
      final rawPaths = await _wifi.transferFiles(endpoint: ep, files: targets);
      if (run != _wifiExportRun) return const [];
      final paths = <String>[];
      final conversionFailures = <String>[];
      for (final path in rawPaths) {
        paths.add(
          await _convertExportToWav(
            path,
            register: false,
            conversionFailures: conversionFailures,
          ),
        );
      }
      _registerExportedPaths(paths);
      _pendingExportTargets = [];
      phase = connected ? AppPhase.ready : AppPhase.idle;
      statusMessage = paths.isEmpty
          ? '导出完成但无数据'
          : '已导出 ${paths.length} 个文件'
                '${encryptReady ? "（已解密）" : "（原始密文 — 无会话）"}';
      // WAV conversion runs per file after the transfer; surface failures
      // instead of silently leaving the raw .opus frame stream behind.
      errorMessage = conversionFailures.isEmpty
          ? null
          : 'WAV 转码失败，已保留原始 Opus 帧：${conversionFailures.join("; ")}';
      selecting = false;
      selectedFileIds.clear();
      notifyListeners();
      _reconnectBleAfterWifiExport();
      return paths;
    } catch (e) {
      if (run != _wifiExportRun) return const [];
      errorMessage = e.toString();
      phase = connected ? AppPhase.ready : AppPhase.idle;
      statusMessage = '导出失败';
      notifyListeners();
      _reconnectBleAfterWifiExport();
      return const [];
    }
  }

  // ── Playback (local exported files only) ──────────────────────────────

  String? localPathFor(int fileId) => localPathsByFileId[fileId];

  int? fileIdFromPath(String path) => _fileIdFromPath(path);

  /// Load local [path] and start playback. Tapping the same track pauses.
  ///
  /// Completed exports are standard WAV. Legacy raw Opus files are still muxed
  /// to Ogg on demand for playback compatibility.
  Future<void> playExported(String path, {int? fileId}) async {
    if (_isRecordingAudioLocked(fileId ?? fileIdFromPath(path), path)) {
      errorMessage = '录音保存后即可播放';
      notifyListeners();
      return;
    }
    // Same logical track (raw .opus or its .ogg sidecar).
    final logicalId = fileId ?? _fileIdFromPath(path);
    if (playingPath != null &&
        (playingPath == path ||
            playingFileId == logicalId && logicalId != null)) {
      await togglePlayPause();
      return;
    }
    await _loadTrack(path, logicalId, autoplay: true);
  }

  /// Load local [path] without starting playback (clip editor audition).
  /// Keeps the already-loaded track, including its position, untouched.
  Future<void> prepareExported(String path, {int? fileId}) async {
    if (_isRecordingAudioLocked(fileId ?? fileIdFromPath(path), path)) {
      errorMessage = '录音保存后即可播放';
      notifyListeners();
      return;
    }
    final logicalId = fileId ?? _fileIdFromPath(path);
    if (playingPath != null &&
        (playingPath == path ||
            playingFileId == logicalId && logicalId != null)) {
      return;
    }
    await _loadTrack(path, logicalId, autoplay: false);
  }

  bool isTrackLoaded(String path, int? fileId) {
    final logicalId = fileId ?? _fileIdFromPath(path);
    return playingPath != null &&
        (playingPath == path ||
            playingFileId == logicalId && logicalId != null);
  }

  Future<void> _loadTrack(
    String path,
    int? logicalId, {
    required bool autoplay,
  }) async {
    try {
      final file = File(path);
      if (!await file.exists()) {
        errorMessage = '找不到录音，请重新下载';
        statusMessage = '无法播放';
        notifyListeners();
        return;
      }
      if (await file.length() == 0) {
        errorMessage = '文件为空，无法播放';
        statusMessage = '无法播放';
        notifyListeners();
        return;
      }

      errorMessage = null;
      statusMessage = autoplay ? '正在准备播放 ${path.split('/').last}…' : null;
      notifyListeners();

      final playPath = await OggOpus.ensurePlayable(path);
      final len = await File(playPath).length();
      if (len < 64) {
        throw StateError('封装后的音频无效（${len}B）');
      }

      await _backgroundPlayback.configureSession();
      await _player.stop();
      final durationFromFile = await _player.setFilePath(playPath);
      await _player.setSpeed(playbackSpeed);
      playingPath = path; // keep UI key on original export path
      playingFileId = logicalId;
      position = Duration.zero;
      isPlaying = false;
      duration = durationFromFile ?? _player.duration ?? Duration.zero;
      // Duration may arrive async on some platforms.
      if (duration <= Duration.zero) {
        await Future<void>.delayed(const Duration(milliseconds: 80));
        duration = _player.duration ?? Duration.zero;
      }
      final sec = duration.inMilliseconds / 1000.0;
      statusMessage = autoplay
          ? (duration > Duration.zero
                ? '正在播放 · ${sec.toStringAsFixed(1)}s'
                : '正在播放 ${path.split('/').last}')
          : null;
      _syncBackgroundPlayback(playing: autoplay, position: Duration.zero);
      notifyListeners();
      if (autoplay) await _player.play();
    } catch (e) {
      errorMessage = '无法播放录音，请重新下载后重试';
      statusMessage = '无法播放';
      playingPath = null;
      playingFileId = null;
      isPlaying = false;
      duration = Duration.zero;
      unawaited(_backgroundPlayback.clear());
      notifyListeners();
    }
  }

  /// Trims [sourcePath] to [start]–[end] and saves the clip as a new local
  /// recording next to the original, which is left untouched. The returned
  /// clip is registered in the local catalog so it appears in the recordings
  /// list immediately.
  Future<AudioClipResult> createClip({
    required String sourcePath,
    int? sourceFileId,
    required Duration start,
    required Duration end,
  }) => createClipFromRanges(
    sourcePath: sourcePath,
    sourceFileId: sourceFileId,
    ranges: [AudioClipRange(start: start, end: end)],
  );

  /// Splices one or more kept [ranges] of [sourcePath] into a new local
  /// recording next to the original.
  Future<AudioClipResult> createClipFromRanges({
    required String sourcePath,
    int? sourceFileId,
    required List<AudioClipRange> ranges,
  }) async {
    _requireFinishedRecording(sourcePath);
    if (_fileJobKey == _recordingKey(path: sourcePath)) {
      throw StateError('处理完成后再剪辑');
    }
    final label = ExportCatalog.editableLabelFromPath(sourcePath);
    final result = await AudioClipService.createClipFromRanges(
      sourcePath: sourcePath,
      ranges: ranges,
      sourceFileId: sourceFileId ?? fileIdFromPath(sourcePath),
      sourceLabel: label.isNotEmpty
          ? label
          : recordingView(
              RecordingReference(
                fileId: sourceFileId ?? fileIdFromPath(sourcePath),
                path: sourcePath,
              ),
            ).title,
    );
    var saved = result;
    if (result.path.endsWith('.opus')) {
      // Raw Opus fallback: convert to the standard WAV form immediately so
      // the clip behaves exactly like other completed exports.
      final conversionFailures = <String>[];
      final wavPath = await _convertExportToWav(
        result.path,
        register: false,
        conversionFailures: conversionFailures,
      );
      if (wavPath.endsWith('.wav')) {
        saved = AudioClipResult(
          path: wavPath,
          clipId: result.clipId,
          start: result.start,
          end: result.end,
          ranges: result.ranges,
        );
      }
    }
    _registerExportedPaths([saved.path]);
    _localDurations[saved.path] = saved.duration;
    statusMessage = '片段已保存 · ${saved.duration.inMilliseconds / 1000} 秒';
    errorMessage = null;
    notifyListeners();
    return saved;
  }

  /// Clips previously saved from [sourcePath], newest first.
  Future<List<SavedAudioClip>> clipsForPath(String sourcePath) {
    return AudioClipService.listClips(
      directory: Directory(p.dirname(sourcePath)),
      sourceFileId: fileIdFromPath(sourcePath),
      sourcePath: sourcePath,
    );
  }

  int? _fileIdFromPath(String path) => ExportCatalog.fileIdFromPath(path);

  Future<void> play() async {
    if (playingPath == null || isPlaying) return;
    try {
      await _backgroundPlayback.configureSession();
      // Restart if finished.
      if (duration > Duration.zero &&
          position >= duration - const Duration(milliseconds: 200)) {
        await _player.seek(Duration.zero);
        position = Duration.zero;
      }
      final sec = duration.inMilliseconds / 1000.0;
      statusMessage = duration > Duration.zero
          ? '正在播放 · ${sec.toStringAsFixed(1)}s'
          : '正在播放';
      _syncBackgroundPlayback(playing: true);
      notifyListeners();
      await _player.play();
    } catch (e) {
      errorMessage = '无法控制播放，请重新打开录音';
      notifyListeners();
    }
  }

  Future<void> pause() async {
    if (playingPath == null || !isPlaying) return;
    try {
      await _player.pause();
      _clearPlayingStatus();
      _syncBackgroundPlayback(playing: false);
      notifyListeners();
    } catch (e) {
      errorMessage = '无法控制播放，请重新打开录音';
      notifyListeners();
    }
  }

  Future<void> togglePlayPause() async {
    if (playingPath == null) return;
    if (isPlaying) {
      await pause();
    } else {
      await play();
    }
  }

  Future<void> seekBy(Duration delta) async {
    if (playingPath == null) return;
    final total = duration > Duration.zero ? duration : position + delta;
    var target = position + delta;
    if (target < Duration.zero) target = Duration.zero;
    if (total > Duration.zero && target > total) target = total;
    await seekTo(target);
  }

  Future<void> seekTo(Duration target) async {
    if (playingPath == null) return;
    try {
      await _player.seek(target);
      position = target;
      _syncBackgroundPlayback(position: target);
      notifyListeners();
    } catch (e) {
      errorMessage = '无法跳转，请重试';
      notifyListeners();
    }
  }

  Future<void> setPlaybackSpeed(double speed) async {
    playbackSpeed = speed;
    try {
      await _player.setSpeed(speed);
      if (playingPath != null) {
        _syncBackgroundPlayback();
      }
    } catch (e) {
      errorMessage = '无法更改播放速度，请重试';
    }
    notifyListeners();
  }

  Future<void> stopPlayback() async {
    try {
      await _player.stop();
    } catch (_) {}
    playingPath = null;
    playingFileId = null;
    isPlaying = false;
    position = Duration.zero;
    duration = Duration.zero;
    _clearPlayingStatus();
    await _backgroundPlayback.clear();
    notifyListeners();
  }

  Future<void> cancelWifiExport() async {
    _wifiExportRun++;
    await _wifi.cancel();
    _pendingExportTargets = [];
    phase = connected ? AppPhase.ready : AppPhase.idle;
    statusMessage = '已取消导出';
    notifyListeners();
    _reconnectBleAfterWifiExport();
  }

  void _reconnectBleAfterWifiExport() {
    if (!connected &&
        bound &&
        !_explicitDisconnect &&
        !_userDisconnected &&
        !_ble.isConnecting) {
      unawaited(startScan());
    }
  }

  void clearExportState() {
    exportProgress = ExportProgress();
    notifyListeners();
  }

  /// Newest first. Prefer [OfflineFileEntry.endTime], else [fileId] (unix ts).
  List<OfflineFileEntry> _sortFilesNewestFirst(List<OfflineFileEntry> list) {
    final copy = List<OfflineFileEntry>.from(list);
    copy.sort((a, b) {
      final ta = a.endTime ?? a.fileId;
      final tb = b.endTime ?? b.fileId;
      return tb.compareTo(ta);
    });
    return copy;
  }

  void _onPacket(DecodedPacket p) {
    // Device info family (type 0x01)
    if (p.cmdType == RxCmd.deviceInfoType) {
      if (p.cmdId == RxCmd.deviceInfoId) {
        info = DeviceInfoModel.parsePacket(p.raw);
        lastKnownInfo = info;
        _consecutiveInfoFailures = 0;
        if (_infoCompleter != null && !_infoCompleter!.isCompleted) {
          _infoCompleter!.complete(info);
        }
        if (activeDevice != null) lastKnownDevice = activeDevice;
        unawaited(_persistDevice());
        statusMessage =
            '麦克风 ${info?.battery ?? "—"}% · 充电盒 ${info?.boxBattery ?? "—"}%';
        final hex = info?.rawHex ?? '';
        if (hex.isNotEmpty) {
          logs = [
            'DEVINFO ${hex.length > 120 ? '${hex.substring(0, 120)}…' : hex}',
            ...logs,
          ].take(80).toList();
        }
      } else if (p.cmdId == RxCmd.batteryId && p.payload.length >= 2) {
        // Convert D3200's 0–9 battery buckets to display percentages.
        final micRaw = p.payload[0] & 0xFF;
        final boxRaw = p.payload[1] & 0xFF;
        final mic = DeviceInfoModel.batteryRemaining(micRaw) ?? 0;
        final box = DeviceInfoModel.batteryRemaining(boxRaw) ?? 0;
        info = (info ?? DeviceInfoModel()).copyWith(
          battery: mic,
          boxBattery: box,
        );
        lastKnownInfo = info;
        statusMessage = '麦克风 $mic% · 充电盒 $box%';
        logs = [
          'BATT mic=$mic% (raw $micRaw) box=$box% (raw $boxRaw)',
          ...logs,
        ].take(80).toList();
        debugPrint('[Battery] mic=$mic% raw=$micRaw box=$box% raw=$boxRaw');
      } else if (p.cmdId == RxCmd.chargingId && p.payload.length >= 2) {
        final micChg = (p.payload[0] & 0xFF) == 1;
        final boxChg = (p.payload[1] & 0xFF) == 1;
        info = (info ?? DeviceInfoModel()).copyWith(
          charging: micChg,
          boxCharging: boxChg,
        );
        lastKnownInfo = info;
        statusMessage = micChg ? '充电中…' : '未充电';
        // Charging transitions often don't include % — refresh full device info.
        unawaited(
          Future<void>.delayed(
            const Duration(milliseconds: 400),
            () => refreshInfo(silent: true),
          ),
        );
      } else if (p.cmdId == RxCmd.resetId) {
        statusMessage = p.isSuccess ? '设备已重置' : '重置失败';
      } else if (p.cmdId == RxCmd.syncTimeId) {
        statusMessage = p.isSuccess ? '时钟已同步' : '时钟同步失败';
      }
    }

    // File list (newest first — fileId is a unix timestamp for D3200).
    final isFileList =
        (p.cmdType == RxCmd.transportType ||
            p.cmdType == RxCmd.transportTypeAlt) &&
        p.cmdId == RxCmd.fileListId;
    if (isFileList && p.isRejected) {
      // Keep the previous list: a refusal (0xFF unauthorized or 0xFE unbound)
      // says nothing about what is stored on the recorder.
      _fileListPageTimeout?.cancel();
      _loadingFileListPages = false;
      if (p.isUnbound) {
        authState = DeviceAuthState.noBindingKey;
        statusMessage = '设备未绑定密钥';
        errorMessage = '设备未保存绑定密钥（0xFE），请在「设备」页执行密钥绑定';
      } else {
        statusMessage = '设备拒绝了录音列表请求';
        errorMessage = authReady
            ? '设备拒绝了录音列表请求，请重新认证或重新连接'
            : '设备拒绝了录音列表请求，当前固件需要绑定密钥认证（请在「设备」页绑定或导入密钥）';
      }
      _completeFileRefresh();
    } else if (isFileList &&
        p.cmdType == RxCmd.transportTypeAlt &&
        p.payload.isEmpty) {
      if (_useLegacyFileList) {
        // Ignore duplicate/late empty 1B/0E responses once we have switched to
        // 1A/0E so they cannot prematurely terminate multi-page 1A/0E loading.
        return;
      }
      // Firmware 03.68 returns an empty payload for 1B/0E after 0B/8B auth.
      // Fall back to 1A/0E (8-byte entries) for the rest of this connection.
      _useLegacyFileList = true;
      final requestedPage = _fileListPage;
      _armFileListPageTimeout(requestedPage);
      unawaited(() async {
        try {
          await _ble.writeCommand(
            DeviceCommands.listFiles(page: requestedPage),
          );
        } catch (_) {
          _fileListPageTimeout?.cancel();
          _loadingFileListPages = false;
          errorMessage = '无法获取录音列表，请刷新重试';
          _completeFileRefresh();
          notifyListeners();
        }
      }());
    } else if (isFileList) {
      if (_useLegacyFileList && p.cmdType == RxCmd.transportTypeAlt) {
        return;
      }
      final list = OfflineFileList.parse(
        p.payload,
        withEndTime: p.cmdType == RxCmd.transportTypeAlt,
      );
      _handleFileListPage(list);
    }

    // 1A06 — new file while recording (Feishu: always status=recording + fileId LE @payload[0]).
    if (p.cmdType == RxCmd.transportType && p.cmdId == RxCmd.recordStatusId) {
      if (p.payload.length >= 4) {
        final fileId = readU32Le(p.payload, 0);
        if (fileId > 0) {
          _applyRecordStatus(1, fileId: fileId, source: '1A06');
        }
      }
    }

    // 1A/0A — file transfer/recording closed notification (file id @payload[5..8]).
    if ((p.cmdType == RxCmd.transportType ||
            p.cmdType == RxCmd.transportTypeAlt) &&
        p.cmdId == RxCmd.fileDoneId) {
      if (_stopFileDoneCompleter != null &&
          !_stopFileDoneCompleter!.isCompleted) {
        final closedId = p.payload.length >= 9 ? readU32Le(p.payload, 5) : null;
        _stopFileDoneCompleter!.complete(closedId);
      }
    }

    // Delete ACK (1A/10)
    if ((p.cmdType == RxCmd.transportType ||
            p.cmdType == RxCmd.transportTypeAlt) &&
        p.cmdId == RxCmd.deleteId) {
      if (_deleteAckCompleter != null && !_deleteAckCompleter!.isCompleted) {
        _deleteAckCompleter!.complete(p.isSuccess);
      } else {
        statusMessage = p.isSuccess ? '文件已删除' : '删除失败';
        if (p.isSuccess) {
          unawaited(listFiles());
        }
      }
    }

    // 0x18/0x82 — Feishu onReceiveAudioStatusChanged (not cmdId 6 path):
    // payload[0]: 0=stop, 1=resume/record, 2=pause; stop may include duration u32 @1.
    if (p.cmdType == RxCmd.audioType && p.cmdId == RxCmd.audioControlId) {
      if (_stopAckCompleter != null && !_stopAckCompleter!.isCompleted) {
        _stopAckCompleter!.complete(p.isSuccess);
      } else if (_pauseAckCompleter != null &&
          !_pauseAckCompleter!.isCompleted) {
        _pauseAckCompleter!.complete();
      }
      if (p.payload.isNotEmpty) {
        final status = p.payload[0] & 0xFF;
        // Ignore the intermediate pause ACK while stopRecord() is sending
        // pause (02) immediately followed by stop (00).
        if (_stoppingRecording && status == 2) {
          notifyListeners();
          return;
        }
        int? durationSec;
        if (status == 0 && p.payload.length >= 5) {
          durationSec = readU32Le(p.payload, 1);
        }
        // Only apply known statuses; ignore empty ACKs without a status byte meaning.
        if (status == 0 || status == 1 || status == 2) {
          _applyRecordStatus(
            status,
            durationSec: durationSec,
            source: '0x18/0x82',
          );
        }
      }
    }

    // Device info recording bit (0/1/2; we store bool as status==1 only).
    // Always sync UI so hardware mic-off clears the sticky 「录音中」 pill.
    if (p.cmdType == RxCmd.deviceInfoType && p.cmdId == RxCmd.deviceInfoId) {
      final deviceRecording = info?.recording == true;
      if (deviceRecording != recording) {
        _applyRecordStatus(deviceRecording ? 1 : 0, source: 'device_info');
      } else if (deviceRecording &&
          !realtimeState.active &&
          !isWifiExportSession) {
        unawaited(_maybeStartAutoRealtime(reason: 'device_info_recording'));
      }
    }

    // Binding & Auth — Feishu BindingMessageDispatch + firmware 03.56+ auth:
    //  0x03 = account email ACK
    //  0x87 = bind/unbind command result (successFlag low nibble of status)
    //  0x88 = device confirm after bind (may contain pubkey + ECDH shared secret)
    //  0x8B = session auth result (00=ok, FF=bad key/ts, FE=err, FD=no key)
    if (p.cmdType == RxCmd.bindType) {
      if (p.cmdId == RxCmd.authResultId) {
        final code = p.payload.isNotEmpty ? (p.payload[0] & 0xFF) : null;
        logs = [
          'AUTH RX 0B/8B code=${code == null ? "empty" : "0x${code.toRadixString(16).padLeft(2, '0').toUpperCase()}"}',
          ...logs,
        ].take(80).toList();
        if (!(_authCompleter?.isCompleted ?? true)) {
          _authCompleter!.complete(code);
        }
      } else if (p.cmdId == RxCmd.bindResultId) {
        final ok = p.isSuccess;
        if (_pendingBindRequest == false) {
          // Unbind ACK
          if (ok) {
            bound = false;
            statusMessage = '已解绑（可重新扫描连接）';
            unawaited(_persistDevice());
            // Match Feishu: drop link after successful unbind.
            unawaited(
              Future<void>.delayed(
                const Duration(milliseconds: 400),
                () => disconnect(),
              ),
            );
          } else {
            statusMessage = '解绑失败';
            errorMessage = '解绑失败，请重新连接后重试';
          }
        } else {
          // Bind ACK (or unknown — treat as bind)
          if (ok) {
            bound = true;
            if (activeDevice != null) lastKnownDevice = activeDevice;
            unawaited(_persistDevice());
            statusMessage = _bindKeyCompleter != null
                ? '请按一下充电盒按键确认密钥绑定…'
                : '正在绑定…';
            if (_bindKeyCompleter == null) {
              _schedulePostBindFileRefresh();
            }
          } else {
            statusMessage = '绑定失败';
            errorMessage = _bindKeyCompleter != null
                ? '设备拒绝了密钥绑定（若已绑定官方 App，请先在官方 App 解绑，或改用导入绑定密钥）'
                : '绑定失败，请重新连接后重试';
            _crypto.clearBindSession();
            if (!(_bindKeyCompleter?.isCompleted ?? true)) {
              _bindKeyCompleter!.complete(false);
            }
          }
        }
      } else if (p.cmdId == RxCmd.bindConfirmId) {
        final confirm = BindConfirmPayload.parse(p.payload);
        if (confirm != null) {
          final result = _crypto.completeBindSession(confirm);
          if (result != null && result.verified) {
            logs = [
              'BIND RX 0B/88 key derived verified=${result.verified}',
              ...logs,
            ].take(80).toList();
            final creds = DeviceAuthCredentials(
              accountId: result.accountId,
              bindingKeyHex: DeviceCrypto.toHex(result.bindingKey),
              email: _pendingBindEmail,
            );
            authCredentials = creds;
            if (_persistAuth) {
              unawaited(DeviceStore.saveAuth(creds));
            }
            bound = true;
            if (activeDevice != null) lastKnownDevice = activeDevice;
            unawaited(_persistDevice());
            if (!(_bindKeyCompleter?.isCompleted ?? true)) {
              _bindKeyCompleter!.complete(true);
            }
          } else {
            if (result != null && !result.verified) {
              logs = [
                'BIND RX 0B/88 ECDH shared secret mismatch — rejected',
                ...logs,
              ].take(80).toList();
              statusMessage = '密钥绑定校验失败';
              errorMessage = '密钥绑定校验失败（ECDH 共享密钥不匹配），请重试';
            }
            if (!(_bindKeyCompleter?.isCompleted ?? true)) {
              _bindKeyCompleter!.complete(false);
            }
          }
        } else if (p.isSuccess) {
          bound = true;
          if (activeDevice != null) lastKnownDevice = activeDevice;
          unawaited(_persistDevice());
          statusMessage = '已绑定';
          _schedulePostBindFileRefresh();
        } else {
          statusMessage = '绑定确认失败';
          errorMessage = '绑定失败，请重新连接后重试';
          if (!(_bindKeyCompleter?.isCompleted ?? true)) {
            _bindKeyCompleter!.complete(false);
          }
        }
      }
    }

    // Encrypt handshake RX (type 0x2E id 0x01)
    if (p.cmdType == RxCmd.encryptType && p.cmdId == RxCmd.encryptHandshakeId) {
      _onEncryptResponse(p);
    }

    notifyListeners();
  }

  void _onEncryptResponse(DecodedPacket p) {
    // Feishu EncryptMessageDispatch: need full frame ≥ 106
    // device pubkey @9 (65B), shared @74 (32B)
    final raw = p.raw;
    logs = [
      'ENCRYPT RX ok=${p.isSuccess} len=${raw.length}',
      ...logs,
    ].take(80).toList();
    if (raw.length < 106) {
      if (!(_encryptCompleter?.isCompleted ?? true)) {
        _encryptCompleter!.complete(false);
      }
      return;
    }
    final devPub = Uint8List.fromList(raw.sublist(9, 74));
    final devShared = Uint8List.fromList(raw.sublist(74, 106));
    final ok = _crypto.completeHandshake(
      devicePublicKey: devPub,
      deviceSharedKey: devShared,
    );
    encryptReady = ok;
    if (!(_encryptCompleter?.isCompleted ?? true)) {
      _encryptCompleter!.complete(ok);
    }
  }

  @override
  void notifyListeners() {
    if (!_disposed) {
      super.notifyListeners();
      _mossJobs.wake();
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _cancelPendingControlWaiters();
    _completeFileRefresh();
    _fileJobRevision++;
    _capabilityRevision++;
    _sttLifecycleRevision++;
    _postBindFileRefreshTimer?.cancel();
    _fileListPageTimeout?.cancel();
    _recordingShortcutTimer?.cancel();
    _scanTimeoutTimer?.cancel();
    _boundReconnectTimer?.cancel();
    _stopBatteryPoll();
    for (final s in _subs) {
      s.cancel();
    }
    unawaited(_sttStreamSub?.cancel());
    unawaited(_sttStream?.dispose());
    _opusPcm.dispose();
    _backgroundPlayback.unbindHandlers();
    unawaited(_backgroundPlayback.clear());
    unawaited(_player.dispose());
    unawaited(_realtime.dispose());
    _sonioxStt.dispose();
    _elevenLabsStt.dispose();
    _mossJobs.dispose();
    unawaited(_appleSpeech.dispose());
    _wifi.dispose();
    _ble.dispose();
    super.dispose();
  }
}

class _SpeechConfiguration {
  const _SpeechConfiguration({
    required this.provider,
    required this.sourceLanguage,
    required this.targetLanguage,
    required this.ownerLanguage,
    required this.guestLanguage,
    required this.mode,
    required this.enabled,
    required this.appleReady,
    required this.appleTranslationReady,
    this.sonioxKey,
    this.mossKey,
    this.elevenLabsKey,
  });
  final SttProvider provider;
  final String sourceLanguage;
  final String targetLanguage;
  final String ownerLanguage;
  final String guestLanguage;
  final SttDisplayMode mode;
  final bool enabled;
  final bool appleReady;
  final bool appleTranslationReady;
  final String? sonioxKey;
  final String? mossKey;
  final String? elevenLabsKey;

  _SpeechConfiguration withSourceLanguage(String source) =>
      _SpeechConfiguration(
        provider: provider,
        sourceLanguage: source,
        targetLanguage: targetLanguage,
        ownerLanguage: ownerLanguage,
        guestLanguage: guestLanguage,
        mode: mode,
        enabled: enabled,
        appleReady: appleReady,
        appleTranslationReady: appleTranslationReady,
        sonioxKey: sonioxKey,
        mossKey: mossKey,
        elevenLabsKey: elevenLabsKey,
      );
}

class _RecordingSession {
  _RecordingSession(this.id, this.configuration);
  final String id;
  final _SpeechConfiguration configuration;
  int? fileId;
  String? path;
  String text = '';
  RecordingTranslation? translation;
  String? error;
  bool ended = false;
  bool active = true;
  bool paused = false;
  bool finalizing = false;
}
