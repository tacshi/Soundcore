# ElevenLabs Scribe Implementation Plan

> **For agentic workers:** implement task by task, test first. Steps use checkbox (`- [ ]`) syntax.

**Goal:** Add ElevenLabs as a speech provider: live transcription (`scribe_v3_live`) and saved-file transcription (`scribe_v3`).

**Architecture:** Three new files under `lib/ai/`, plugged into the existing `SttStreamSession` interface and `RecorderController` provider branches. A shared renderer produces the app's `说话人 N：` transcript format.

**Tech Stack:** Flutter/Dart, `web_socket_channel`, `http`, `flutter_test`. No new dependencies.

**Spec:** `docs/superpowers/specs/2026-12-07-elevenlabs-scribe-design.md` — read it first.

**Division of work:** Codex writes code and tests. It does not commit, does not run `git`, and does not call the real ElevenLabs API. The reviewing session runs `flutter test` / `flutter analyze` / the build and sends failures back. This plan therefore fixes interfaces and test cases rather than listing full implementations.

**Constraints**
- Do not change Soniox, MOSS or Apple behaviour. Do not refactor unrelated code. Do not edit `pubspec.yaml`, lock files or platform folders.
- Follow the existing style. UI strings are Chinese.
- Never log the API key.
- Baseline: 205 tests pass; `flutter analyze` reports 21 pre-existing issues. Add no new ones.

---

### Task 1: Transcript renderer

**Files:** Create `lib/ai/elevenlabs_transcript.dart`, `test/elevenlabs_transcript_test.dart`

**Interface**

```dart
/// Maps provider speaker ids ("speaker_0") to stable 1-based display numbers.
class ElevenLabsSpeakers {
  ElevenLabsSpeakers({int offset = 0});   // first new speaker is offset + 1
  int numberFor(String speakerId);        // first-appearance order, follows merges
  void merge(String fromId, String toId); // fromId now resolves to toId
}

/// Renders `words[]` entries ({text, type, speaker_id}).
String renderElevenLabsWords(Iterable<dynamic> words, ElevenLabsSpeakers speakers);

/// Highest N among line-start `说话人 N：` labels, 0 if none.
int highestSpeakerNumber(String transcript);
```

Rules: `type` `word` and `spacing` are concatenated verbatim (so Chinese gets no inserted spaces); `audio_event` is skipped; a change of speaker starts a new line `说话人 N：` and left-trims the first text; a missing `speaker_id` continues the current speaker; output goes through `normalizeSttText` (from `stt_types.dart`).

- [ ] **Step 1: Write failing tests**

```dart
Map<String, String?> w(String text, [String? speaker, String type = 'word']) =>
    {'text': text, 'type': type, 'speaker_id': speaker};

test('splits lines by speaker', () {
  final speakers = ElevenLabsSpeakers();
  expect(
    renderElevenLabsWords([
      w('你好', 'speaker_0'), w('。', 'speaker_0'),
      w(' ', 'speaker_1', 'spacing'), w('Hi', 'speaker_1'),
      w('(laughs)', 'speaker_1', 'audio_event'),
      w(' ', null, 'spacing'), w('there', null),
    ], speakers),
    '说话人 1：你好。\n说话人 2：Hi there',
  );
});

test('merge rewrites later rendering', () {
  final speakers = ElevenLabsSpeakers();
  final words = [w('a', 'speaker_0'), w('b', 'speaker_1')];
  renderElevenLabsWords(words, speakers);
  speakers.merge('speaker_1', 'speaker_0');
  expect(renderElevenLabsWords(words, speakers), '说话人 1：ab');
});

test('offset continues numbering', () {
  expect(highestSpeakerNumber('说话人 2：x\n说话人 1：y'), 2);
  expect(
    renderElevenLabsWords([w('z', 'speaker_0')], ElevenLabsSpeakers(offset: 2)),
    '说话人 3：z',
  );
});
```

- [ ] **Step 2:** Implement the interface until these pass.

### Task 2: Live session

**Files:** Create `lib/ai/elevenlabs_stt_stream.dart`, `test/elevenlabs_stt_stream_test.dart`

**Interface**

```dart
typedef ElevenLabsChannelFactory =
    WebSocketChannel Function(Uri uri, Map<String, String> headers);

class ElevenLabsSttStreamSession implements SttStreamSession {
  ElevenLabsSttStreamSession({
    required String apiKey,
    String? language,              // null or 'auto' => omit language_code
    String initialText = '',       // transcript from before a pause
    ElevenLabsChannelFactory? connect, // default: IOWebSocketChannel.connect
    Duration keepAliveAfter = const Duration(seconds: 10),
    Duration finishTimeout = const Duration(seconds: 5),
  });
}
```

Model it on `lib/ai/soniox_stt_stream.dart` (same event types, `isOpen`, `isServerReady`, `close`, `dispose`).

**Protocol**
- URI `wss://api.elevenlabs.io/v1/speech-to-text/realtime?model_id=scribe_v3_live&audio_format=pcm_16000&commit_strategy=turn_prediction&diarize=true[&language_code=xx]`; header `xi-api-key`.
- `start()` completes only on `session_started`; it fails on an error message, socket close or timeout. Emit `created`.
- `sendPcm` buffers into 3200-byte (100 ms) chunks, each sent as a text frame: `{"message_type":"input_audio_chunk","audio_base_64":…,"commit":false,"sample_rate":16000}`.
- Keep-alive: if nothing has been sent for `keepAliveAfter`, send 3200 zero bytes. Cancel the timer in `close()`.
- `partial_transcript {text, words?}`: replaces the draft. Render `words` when present, else `text`. Empty text with no words is a keep-alive: ignore.
- `committed_transcript {text, segment_index?}`: append a segment (skip if empty), clear the draft.
- `diarized_transcript {segment_index, words}`: replace that segment's text with the rendered words. Keep each segment's raw words so it can be re-rendered.
- `speakers_merged {from_speaker_id, to_speaker_id}`: `merge`, re-render all segments.
- `warning`, `session_started` duplicates, unknown types without an `error` field: ignore.
- Any message with an `error` field whose type is not `warning`: emit `SttStreamEvent(type: 'error', error: '<message_type> <error>')`.
- Every transcript change emits `type: 'partial'`, `speechFinal: false`, `text` = the **full cumulative** transcript: `initialText`, committed segments, draft, joined by `\n`. Number speakers with `offset: highestSpeakerNumber(initialText)`. When consecutive parts continue the same speaker, do not repeat the label.
- `finalizeUtterance()` is a no-op.
- `finish()`: flush buffered audio; send one 100 ms silent chunk with `commit: true`; wait for the following `committed_transcript` and its `diarized_transcript`, or socket close, or `commit_throttled`, at most `finishTimeout`; then emit and return a `done` event with the full text (return `null` if empty), and `close()`.

- [ ] **Step 1: Write failing tests** with a fake `WebSocketChannel` (record sink frames, push server JSON). Cases:
  1. URI parameters and header; `language_code` omitted for `auto`.
  2. `start()` pending until `session_started`; fails on `auth_error`.
  3. 7000 bytes of PCM send exactly two 3200-byte chunks; remainder goes out on `finish()`.
  4. partial → committed → partial yields cumulative text.
  5. `diarized_transcript` adds labels; `speakers_merged` relabels.
  6. `initialText: '说话人 1：前面'` is preserved and new speakers start at 2.
  7. `finish()` sends `commit: true`, returns `done`; times out with the text it has.
  8. keep-alive fires after a short `keepAliveAfter`, not after `close()`.
  9. error message becomes an `error` event.
- [ ] **Step 2:** Implement until they pass.

### Task 3: File transcription

**Files:** Create `lib/ai/elevenlabs_stt.dart`, `test/elevenlabs_stt_test.dart`

**Interface**

```dart
class ElevenLabsException implements Exception {
  const ElevenLabsException(this.code, {this.statusCode});
  final String code; // credentials | rate_limit | audio | network | server | empty
  final int? statusCode;
  String get message; // Chinese, same tone as MossException
}

class ElevenLabsSttService {
  ElevenLabsSttService({http.Client? client});
  String? apiKeyOverride;
  String? get apiKey;      // override, else env ELEVENLABS_API_KEY
  bool get isConfigured;
  Future<SttResult> transcribePath(String path,
      {String? language, SttFileProgressCallback? onProgress});
  void dispose();
}
```

Mirror `SonioxSttService.transcribePath` for audio preparation (`OggOpus.ensurePlayable`, minimum 64 bytes, `.ogg` filename) and `multipartFileWithProgress`. POST `https://api.elevenlabs.io/v1/speech-to-text`, header `xi-api-key`, fields `model_id=scribe_v3`, `diarize=true`, `timestamps_granularity=word`, `tag_audio_events=false`, `language_code` only if set and not `auto`. Timeout 10 minutes. Progress: preparing → uploading → processing. Result text = rendered `words`, falling back to `text`; `language` = requested language, else response `language_code`.

Errors: 401/403 `credentials`; 429 `rate_limit`; 400/413/422 `audio`; other non-2xx `server`; `TimeoutException`, `SocketException`, `http.ClientException` → `network`; unparsable body → `server`. Never include the response body or key in the message.

- [ ] **Step 1: Write failing tests** using `package:http/testing.dart` `MockClient.streaming` and a temp `.ogg` file of 128 bytes starting with `OggS`: request fields and header; speaker rendering; `auto` omits `language_code`; each error mapping; missing key throws `credentials` without any request.
- [ ] **Step 2:** Implement until they pass.

### Task 4: Provider and settings

**Files:** Modify `lib/ai/speech_provider.dart`, `lib/state/app_settings_store.dart`, `test/app_settings_test.dart`

- [ ] **Step 1: Failing test:** `AppSettings.fromJson({'speechProvider':'elevenlabs','elevenLabsApiKey':'k'})` round-trips both values; `copyWith(clearElevenLabs: true)` removes only that key; Soniox and MOSS keys are unaffected.
- [ ] **Step 2:** Add enum value `elevenlabs('ElevenLabs')` (last), plus `bool get supportsTranslation => this == apple || this == soniox;`. Add `elevenLabsApiKey` to `AppSettings` (constructor, field, `copyWith` with `clearElevenLabs`, `toJson`, `fromJson`).

### Task 5: Controller

**Files:** Modify `lib/state/recorder_controller.dart`; create `test/elevenlabs_controller_test.dart`

**Interface added**
- constructor parameter `ElevenLabsSttService? elevenLabsSpeech`
- `String? get elevenLabsApiKeyStored;`
- `void setElevenLabsApiKey(String? key);` (same shape as `setSonioxApiKey`)

- [ ] **Step 1: Failing tests.** Use `RecorderController(loadPersistedState: false, …)` with fake Soniox and ElevenLabs services. Assert: with ElevenLabs selected, `sttConfigured` depends only on the ElevenLabs key; transcribing a saved recording calls ElevenLabs and **never** Soniox, and stores `provider == SttProvider.elevenlabs`; selecting ElevenLabs forces `sttMode` to `transcription` and `setSttMode(translation)` is ignored; an `ElevenLabsException('credentials')` surfaces its message.
- [ ] **Step 2:** Update every site below.
  - `_SpeechConfiguration`: add `elevenLabsKey`, including `withSourceLanguage` and `_settingsConfiguration`.
  - `_isConfigured`, `_createStreamSession`, `_transcribePath`: explicit `elevenlabs` branch. Prefer an exhaustive `switch` on `SttProvider` so a future provider cannot fall through to Soniox.
  - `_speechErrorMessage`: return `error.message` for `ElevenLabsException`.
  - `_loadPersistedSettings`, `_persistSettings`: load and save the key.
  - `setSpeechProvider`, `_loadPersistedSettings`, `setSttMode`, `_settingsConfiguration.mode`: force transcription when `!provider.supportsTranslation` (replaces the MOSS-only checks; MOSS behaviour is unchanged).
  - `dispose`: dispose the service.
  - Search the file for `SttProvider.soniox` and `SttProvider.moss` and confirm each remaining comparison is correct for ElevenLabs. The rolling-batch fallback stays Soniox-only.

### Task 6: Pause and resume

**Files:** Modify `lib/state/recorder_controller.dart`; extend `test/elevenlabs_controller_test.dart`

- [ ] **Step 1: Failing test.** Following `test/stt_pause_test.dart` (fake BLE service), with ElevenLabs selected and an injectable session factory or channel: record, receive text, pause, resume, receive new text, stop. The saved transcript contains the pre-pause text exactly once, followed by the new text.
- [ ] **Step 2:** In `_createStreamSession`, for ElevenLabs pass `initialText: _currentRecording?.text ?? ''`. A new take has empty text; a resumed take keeps its text. If a test needs to observe the created session, add a minimal `@visibleForTesting` hook. Verify that a retry after a failed stream does not duplicate text.

### Task 7: UI and README

**Files:** Modify `lib/ui/screens/settings_screen.dart`, `README.md`; inspect `lib/ui/screens/recording_detail_screen.dart` and `lib/ui/widgets/transcript_panel.dart`; create `test/elevenlabs_ui_test.dart`

- [ ] **Step 1: Failing widget test** (follow the setup in `test/widget_test.dart`): with ElevenLabs selected, settings shows a field keyed `apikey-elevenlabs` and the transcript language selector, shows no Apple language settings and no `stt-display-mode-selector`.
- [ ] **Step 2:** In settings, add the branch with `_ApiKeyField(key: ValueKey('apikey-elevenlabs'), label: 'ElevenLabs API Key', …)` and `_TranscriptLanguageSelector`, placed before the Apple fallback; show the mode selector only when `supportsTranslation`. The auto-transcribe subtitle stays `录音时生成文字`.
- [ ] **Step 3:** README: mention ElevenLabs next to Soniox (settings bullet, `ai/` folder comment, a short section with `ELEVENLABS_API_KEY`).

### Task 8: Verification (reviewing session, not Codex)

- [ ] `flutter test` — all old and new tests pass.
- [ ] `flutter analyze` — no new issues.
- [ ] Review the diff against the spec; confirm no key is logged and no unrelated file changed.
- [ ] `flutter build macos --release`.
- [ ] Manual checks from spec section 7 (needs the user's key and recorder).
