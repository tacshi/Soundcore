import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:http/http.dart' as http;

import '../audio/ogg_opus.dart';
import 'elevenlabs_transcript.dart';
import 'progress_multipart.dart';
import 'stt_types.dart';

class ElevenLabsException implements Exception {
  const ElevenLabsException(this.code, {this.statusCode});
  final String code;
  final int? statusCode;
  String get message => switch (code) {
    'credentials' => 'ElevenLabs API Key 无效，请在设置中更新',
    'rate_limit' => 'ElevenLabs 请求过多，稍后重试',
    'audio' => '无法读取录音，请重新下载',
    'network' => '无法连接 ElevenLabs，请检查网络后重试',
    'empty' => '未识别到语音，可重试',
    _ => 'ElevenLabs 转写失败，请重试',
  };
  @override
  String toString() => 'ElevenLabsException($code, $statusCode)';
}

class ElevenLabsSttService {
  ElevenLabsSttService({http.Client? client})
    : _client = client ?? http.Client();
  final http.Client _client;
  String? apiKeyOverride;
  String? get apiKey {
    final override = apiKeyOverride?.trim();
    if (override != null && override.isNotEmpty) return override;
    final env = Platform.environment['ELEVENLABS_API_KEY']?.trim();
    return env == null || env.isEmpty ? null : env;
  }

  bool get isConfigured => apiKey != null;

  Future<SttResult> transcribePath(
    String path, {
    String? language,
    SttFileProgressCallback? onProgress,
  }) async {
    final key = apiKey;
    if (key == null) throw const ElevenLabsException('credentials');
    onProgress?.call(const SttFileProgress(SttFileStage.preparing));
    late final String playable;
    late final Uint8List bytes;
    try {
      playable = await OggOpus.ensurePlayable(path);
      final file = File(playable);
      if (!await file.exists() || await file.length() < 64) {
        throw const ElevenLabsException('audio');
      }
      bytes = await file.readAsBytes();
    } on FileSystemException {
      throw const ElevenLabsException('audio');
    } on StateError {
      throw const ElevenLabsException('audio');
    }
    final name = playable.split('/').last;
    final filename = name.endsWith('.ogg') ? name : '$name.ogg';
    final request = http.MultipartRequest(
      'POST',
      Uri.parse('https://api.elevenlabs.io/v1/speech-to-text'),
    );
    request.headers['xi-api-key'] = key;
    request.fields.addAll({
      'model_id': 'scribe_v3',
      'diarize': 'true',
      'timestamps_granularity': 'word',
      'tag_audio_events': 'false',
    });
    final requested = language?.trim();
    if (requested != null && requested.isNotEmpty && requested != 'auto') {
      request.fields['language_code'] = requested;
    }
    request.files.add(
      multipartFileWithProgress(
        field: 'file',
        bytes: bytes,
        filename: filename,
        onProgress: (sent, total) {
          onProgress?.call(
            SttFileProgress(
              SttFileStage.uploading,
              uploadedBytes: sent,
              totalBytes: total,
            ),
          );
        },
      ),
    );
    try {
      final response = await (() async {
        final streamed = await _client.send(request);
        onProgress?.call(const SttFileProgress(SttFileStage.processing));
        return http.Response.fromStream(streamed);
      })().timeout(const Duration(minutes: 10));
      final status = response.statusCode;
      if (status < 200 || status >= 300) {
        throw ElevenLabsException(switch (status) {
          401 || 403 => 'credentials',
          429 => 'rate_limit',
          400 || 413 || 422 => 'audio',
          _ => 'server',
        }, statusCode: status);
      }
      dynamic data;
      try {
        data = jsonDecode(utf8.decode(response.bodyBytes));
      } on FormatException {
        throw const ElevenLabsException('server');
      }
      if (data is! Map) throw const ElevenLabsException('server');
      final words = data['words'];
      var text = words is List
          ? renderElevenLabsWords(words, ElevenLabsSpeakers())
          : '';
      if (text.isEmpty) text = normalizeSttText('${data['text'] ?? ''}');
      if (text.isEmpty) throw const ElevenLabsException('empty');
      return SttResult(
        text: text,
        sourcePath: path,
        language:
            requested != null && requested.isNotEmpty && requested != 'auto'
            ? requested
            : data['language_code']?.toString(),
      );
    } on TimeoutException {
      throw const ElevenLabsException('network');
    } on SocketException {
      throw const ElevenLabsException('network');
    } on http.ClientException {
      throw const ElevenLabsException('network');
    }
  }

  void dispose() => _client.close();
}
