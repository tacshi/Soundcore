import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:web_socket_channel/io.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

import 'elevenlabs_transcript.dart';
import 'stt_types.dart';

typedef ElevenLabsChannelFactory =
    WebSocketChannel Function(Uri uri, Map<String, String> headers);

class _Segment {
  _Segment(this.index, this.text);
  final Object index;
  String text;
  List<dynamic>? words;
}

class ElevenLabsSttStreamSession implements SttStreamSession {
  ElevenLabsSttStreamSession({
    required this.apiKey,
    this.language,
    this.initialText = '',
    ElevenLabsChannelFactory? connect,
    this.keepAliveAfter = const Duration(seconds: 10),
    this.finishTimeout = const Duration(seconds: 5),
    this.finishSettle = const Duration(seconds: 1),
  }) : _connect = connect ?? _defaultConnect,
       _speakers = ElevenLabsSpeakers(
         offset: highestSpeakerNumber(initialText),
       );

  static WebSocketChannel _defaultConnect(
    Uri uri,
    Map<String, String> headers,
  ) => IOWebSocketChannel.connect(uri, headers: headers);
  final String apiKey;
  final String? language;
  final String initialText;
  final ElevenLabsChannelFactory _connect;
  final Duration keepAliveAfter;
  final Duration finishTimeout;
  final Duration finishSettle;
  final ElevenLabsSpeakers _speakers;
  final _events = StreamController<SttStreamEvent>.broadcast();
  final _buffer = BytesBuilder(copy: false);
  final _segments = <_Segment>[];
  WebSocketChannel? _channel;
  StreamSubscription<dynamic>? _subscription;
  Completer<void>? _ready;
  Completer<void>? _finishWait;
  Object? _finishSegment;
  bool _finishSegmentDiarized = false;
  Timer? _finishSettleTimer;
  Timer? _keepAlive;
  String _draft = '';
  List<dynamic>? _draftWords;
  bool _open = false;
  bool _serverReady = false;
  bool _closing = false;
  int _nextIndex = 0;

  @override
  Stream<SttStreamEvent> get events => _events.stream;
  @override
  bool get isOpen => _open && !_closing;
  @override
  bool get isServerReady => _serverReady;

  @override
  Future<void> start({Duration timeout = const Duration(seconds: 15)}) async {
    if (_open) return;
    _closing = false;
    _ready = Completer<void>();
    final code = language?.trim();
    final uri = Uri.https('api.elevenlabs.io', '/v1/speech-to-text/realtime', {
      'model_id': 'scribe_v3_live',
      'audio_format': 'pcm_16000',
      'commit_strategy': 'turn_prediction',
      'diarize': 'true',
      if (code != null && code.isNotEmpty && code != 'auto')
        'language_code': code,
    }).replace(scheme: 'wss');
    try {
      _channel = _connect(uri, {'xi-api-key': apiKey});
      _open = true;
      _subscription = _channel!.stream.listen(
        _onMessage,
        onError: (Object error) {
          final message = '$error'.replaceAll(apiKey, '[redacted]');
          _emit(SttStreamEvent(type: 'error', error: message));
          if (!(_ready?.isCompleted ?? true)) {
            _ready!.completeError(StateError(message));
          }
          _completeFinish();
        },
        onDone: () {
          _open = false;
          _serverReady = false;
          _emit(const SttStreamEvent(type: 'closed'));
          if (!(_ready?.isCompleted ?? true)) {
            _ready!.completeError(
              StateError('ElevenLabs socket closed before ready'),
            );
          }
          _completeFinish();
        },
      );
      await _ready!.future.timeout(timeout);
    } catch (error) {
      await close();
      if (apiKey.isNotEmpty && error.toString().contains(apiKey)) {
        throw StateError(error.toString().replaceAll(apiKey, '[redacted]'));
      }
      rethrow;
    }
  }

  void _onMessage(dynamic data) {
    if (data is! String) return;
    dynamic decoded;
    try {
      decoded = jsonDecode(data);
    } catch (_) {
      return;
    }
    if (decoded is! Map) return;
    final type = '${decoded['message_type'] ?? ''}';
    if (type == 'commit_throttled' &&
        _finishWait != null &&
        !_finishWait!.isCompleted) {
      _completeFinish();
      return;
    }
    if (type != 'warning' &&
        (decoded['error'] != null || type == 'commit_throttled')) {
      final message = '$type ${decoded['error'] ?? ''}'.trim().replaceAll(
        apiKey,
        '[redacted]',
      );
      _emit(SttStreamEvent(type: 'error', error: message));
      if (!(_ready?.isCompleted ?? true)) {
        _ready!.completeError(StateError(message));
      }
      return;
    }
    switch (type) {
      case 'session_started':
        if (!_serverReady) {
          _serverReady = true;
          if (!(_ready?.isCompleted ?? true)) _ready!.complete();
          _emit(const SttStreamEvent(type: 'created'));
          _resetKeepAlive();
        }
      case 'partial_transcript':
        final words = decoded['words'];
        final text = '${decoded['text'] ?? ''}';
        if (words is! List && text.trim().isEmpty) return;
        _draftWords = words is List ? words : null;
        _draft = _draftWords == null
            ? normalizeSttText(text)
            : renderElevenLabsWords(_draftWords!, _speakers);
        _emitPartial();
        _finishTranscriptActivity();
      case 'committed_transcript':
        final text = normalizeSttText('${decoded['text'] ?? ''}');
        final index = decoded['segment_index'] ?? _nextIndex;
        _nextIndex++;
        if (text.isNotEmpty) _segments.add(_Segment(index, text));
        _draft = '';
        _draftWords = null;
        if (_finishWait != null && !_finishWait!.isCompleted) {
          _finishSegment = index;
          _finishSegmentDiarized = false;
        }
        _emitPartial();
        _finishTranscriptActivity();
      case 'diarized_transcript':
        final index = decoded['segment_index'];
        final words = decoded['words'];
        if (words is List) {
          for (final segment in _segments) {
            if (segment.index == index) {
              final rendered = renderElevenLabsWords(words, _speakers);
              if (rendered.isNotEmpty) {
                segment.words = words;
                segment.text = rendered;
                _emitPartial();
              }
              break;
            }
          }
        }
        if (_finishWait != null &&
            !_finishWait!.isCompleted &&
            _finishSegment != null &&
            _finishSegment == index) {
          _finishSegmentDiarized = true;
        }
        _finishTranscriptActivity();
      case 'speakers_merged':
        final from = decoded['from_speaker_id'];
        final to = decoded['to_speaker_id'];
        if (from is String && to is String) {
          _speakers.merge(from, to);
          for (final segment in _segments) {
            if (segment.words != null) {
              segment.text = renderElevenLabsWords(segment.words!, _speakers);
            }
          }
          if (_draftWords != null) {
            _draft = renderElevenLabsWords(_draftWords!, _speakers);
          }
          _emitPartial();
        }
    }
  }

  String get _text {
    var result = '';
    for (final part in [initialText, ..._segments.map((s) => s.text), _draft]) {
      if (part.isEmpty) continue;
      if (result.isEmpty) {
        result = part;
        continue;
      }
      final last = RegExp(
        r'^说话人 (\d+)：',
        multiLine: true,
      ).allMatches(result).toList();
      final first = RegExp(r'^说话人 (\d+)：').firstMatch(part);
      if (last.isNotEmpty &&
          first != null &&
          last.last.group(1) == first.group(1)) {
        result += '\n${part.substring(first.end)}';
      } else {
        result += '\n$part';
      }
    }
    return normalizeSttText(result);
  }

  void _emit(SttStreamEvent event) {
    if (!_events.isClosed) _events.add(event);
  }

  void _emitPartial() =>
      _emit(SttStreamEvent(type: 'partial', text: _text, speechFinal: false));
  void _finishTranscriptActivity() {
    if (_finishWait == null || _finishWait!.isCompleted) return;
    _finishSettleTimer?.cancel();
    if (_finishSegmentDiarized) {
      _finishSettleTimer = Timer(finishSettle, _completeFinish);
    }
  }

  void _completeFinish() {
    _finishSettleTimer?.cancel();
    _finishSettleTimer = null;
    if (_finishWait != null && !_finishWait!.isCompleted) {
      _finishWait!.complete();
    }
  }

  void _resetKeepAlive() {
    _keepAlive?.cancel();
    if (isOpen && _serverReady) {
      _keepAlive = Timer(keepAliveAfter, () => _send(Uint8List(3200), false));
    }
  }

  void _send(Uint8List bytes, bool commit) {
    if (!isOpen || !_serverReady) return;
    _channel?.sink.add(
      jsonEncode({
        'message_type': 'input_audio_chunk',
        'audio_base_64': base64Encode(bytes),
        'commit': commit,
        'sample_rate': 16000,
      }),
    );
    _resetKeepAlive();
  }

  @override
  void sendPcm(Uint8List pcm16le) {
    if (!isOpen || !_serverReady || pcm16le.isEmpty) return;
    _buffer.add(pcm16le);
    _flush(false);
  }

  void _flush(bool force) {
    while (_buffer.length >= 3200) {
      final bytes = _buffer.takeBytes();
      _send(Uint8List.sublistView(bytes, 0, 3200), false);
      if (bytes.length > 3200) _buffer.add(Uint8List.sublistView(bytes, 3200));
    }
    if (force && _buffer.isNotEmpty) _send(_buffer.takeBytes(), false);
  }

  @override
  void finalizeUtterance() {}
  @override
  Future<SttStreamEvent?> finish({
    Duration timeout = const Duration(seconds: 20),
  }) async {
    if (!_open) return null;
    _flush(true);
    _finishWait = Completer<void>();
    _finishSegment = null;
    _finishSegmentDiarized = false;
    _send(Uint8List(3200), true);
    try {
      await _finishWait!.future.timeout(
        finishTimeout < timeout ? finishTimeout : timeout,
      );
    } on TimeoutException {
      // Return the transcript collected so far.
    } finally {
      _finishSettleTimer?.cancel();
      _finishSettleTimer = null;
    }
    final text = _text;
    final event = SttStreamEvent(
      type: 'done',
      text: text,
      isFinal: true,
      speechFinal: true,
    );
    _emit(event);
    await close();
    return text.isEmpty ? null : event;
  }

  @override
  Future<void> close() async {
    if (_closing) return;
    _closing = true;
    _open = false;
    _serverReady = false;
    _keepAlive?.cancel();
    _buffer.clear();
    if (!(_ready?.isCompleted ?? true)) {
      _ready!.completeError(
        StateError('ElevenLabs socket closed before ready'),
      );
    }
    _completeFinish();
    await _subscription?.cancel();
    await _channel?.sink.close();
    _subscription = null;
    _channel = null;
  }

  @override
  Future<void> dispose() async {
    await close();
    await _events.close();
  }
}
