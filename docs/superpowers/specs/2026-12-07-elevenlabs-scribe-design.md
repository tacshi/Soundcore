# 接入 ElevenLabs Scribe：设计与实施顺序

日期：2026-12-07。范围：实时转写和录音文件转写（方案 B）。代码基于 `8ef8bc9`。

## 1. 目标

在设置里把“语音服务”选为 ElevenLabs 后：

- 录音时实时出文字（`scribe_v3_live`）。
- 已保存的录音可以转写和重新转写（`scribe_v3`）。
- 支持自动识别或指定语言，支持说话人区分。

不做：翻译、交流模式、关键词提示、说话人姓名推断、Key 在线验证、断线自动重连。

## 2. 新增文件

| 文件 | 职责 |
|---|---|
| `lib/ai/elevenlabs_transcript.dart` | 把 `words[]` 渲染成 `说话人 N：` 格式，实时和文件共用 |
| `lib/ai/elevenlabs_stt_stream.dart` | `ElevenLabsSttStreamSession implements SttStreamSession` |
| `lib/ai/elevenlabs_stt.dart` | `ElevenLabsSttService.transcribePath`，以及 `ElevenLabsException`（中文错误信息） |

网络连接和 HTTP client 都可注入，测试不访问真实服务。

## 3. 实时转写

**连接**：`wss://api.elevenlabs.io/v1/speech-to-text/realtime`，请求头 `xi-api-key`。

参数：`model_id=scribe_v3_live`、`audio_format=pcm_16000`、`commit_strategy=turn_prediction`、`diarize=true`；指定语言时加 `language_code`。

**启动**：收到 `session_started` 才算就绪，超时 15 秒。

**发送**：每 100 ms 一块：

```json
{"message_type":"input_audio_chunk","audio_base_64":"…","commit":false,"sample_rate":16000}
```

**保活**：服务端 15 秒收不到消息会断开。超过 10 秒没有音频时发 100 ms 静音。静音按时长计费。

**接收**

| 消息 | 处理 |
|---|---|
| `partial_transcript` | 更新当前草稿段 |
| `committed_transcript` | 该段定稿，清空草稿 |
| `diarized_transcript` | 按 `segment_index` 替换为带说话人的版本 |
| `speakers_merged` | 改写已保存各段的说话人编号 |
| `warning`、空文本保活 | 忽略 |
| 各类错误 | 发出 `error` 事件，沿用现有提示 |

对控制器始终发送完整累计文本，`speechFinal: false`，与 Soniox 一致。

**结束**：文档没有定义结束消息。发一个带 `commit: true` 的静音块，等最后的定稿和说话人结果，最多 5 秒，然后发 `done` 并关闭。超时则返回已有文字。

**暂停后继续**：暂停会关闭连接。从代码看，新连接的累计文本会覆盖暂停前的内容（Soniox 也可能如此，尚未复现）。处理方式：继续录音时，把已有文字作为 `initialText` 传给新会话。说话人编号接着往后排，同一个人暂停前后可能得到不同编号，可手动改名。

## 4. 文件转写

`POST https://api.elevenlabs.io/v1/speech-to-text`，multipart：

- `model_id=scribe_v3`
- `file`：现有 `OggOpus.ensurePlayable` 产出的 Ogg
- `diarize=true`、`timestamps_granularity=word`、`tag_audio_events=false`
- `language_code`（可选）

同步返回，超时 10 分钟。进度显示：准备 → 上传 → 处理。

错误映射：401 Key 无效；429 请求过多；422 音频或参数无效；网络或超时单独提示；其余为通用失败。除 422 外的状态码和错误体，文档没有说明，需实测校正。

## 5. 改动现有代码

现有代码多处是“不是 Apple/MOSS 就当 Soniox 或 Apple”，下列位置都要显式处理：

| 位置 | 改动 |
|---|---|
| `speech_provider.dart` | 增加 `elevenlabs('ElevenLabs')` |
| `app_settings_store.dart` | 保存 `elevenLabsApiKey`；环境变量 `ELEVENLABS_API_KEY` 作后备 |
| `_SpeechConfiguration` | 增加 `elevenLabsKey`，含 `withSourceLanguage` |
| `_isConfigured` | 否则会检查 Soniox Key |
| `_createStreamSession` | 否则会创建 Soniox 会话 |
| `_transcribePath` | 否则录音会上传给 Soniox |
| `_speechErrorMessage` | 识别 `ElevenLabsException` |
| `_loadPersistedSettings`、`_persistSettings` | 读写新 Key |
| `setSpeechProvider`、`setSttMode`、`_settingsConfiguration` | 强制纯转写 |
| `settings_screen.dart` | 增加 Key 输入框和语言选择（否则落到 Apple 设置界面）；隐藏“实时模式” |

录音详情页和转写面板的默认分支看起来适用，用 widget 测试确认。

Key 和现有两家一样，明文存在应用文档目录的 `app_settings.json`。

## 6. 实施顺序

每步先写失败的测试，再实现。

1. 在改动前跑一次 `flutter test`，记录基线。
2. 文字渲染器：说话人分行、编号、合并、中文空格。
3. 实时会话：参数、就绪、分块、事件、结束、超时、保活。
4. 文件服务：请求字段、解析、错误映射。
5. 服务枚举和设置存储。
6. 控制器接入。测试要断言选 ElevenLabs 时不会调用 Soniox。
7. 暂停后继续。
8. 界面和 widget 测试，README 补一段说明。
9. 全部测试、`flutter analyze`、Release 构建。
10. 真机验收。

## 7. 真机验收（需要你的 API Key 和录音豆）

- 中文、英文、中英混说的实时转写。
- 语言代码 `zh` 是否被接受；文档只出现 `zho`、`cmn`、`yue`。不接受就加转换。
- 两人对话的说话人区分。
- 暂停后继续，前文保留且不重复。
- 长录音（30 分钟以上）是否触发会话时长限制。
- 停止录音时最后一句不丢。
- 已保存录音的转写和重新转写。
- 填错 Key 时的提示。

## 8. 未确认事项

结束方式、会话时长上限、实时价格和部分错误格式，官方页面没有说明或我没有查到。

资料：
- https://elevenlabs.io/docs/api-reference/speech-to-text/v-1-speech-to-text-realtime
- https://elevenlabs.io/docs/api-reference/speech-to-text/convert
- https://elevenlabs.io/docs/eleven-api/guides/how-to/speech-to-text/realtime/transcripts-and-commit-strategies
- https://elevenlabs.io/docs/eleven-api/guides/how-to/speech-to-text/realtime/event-reference
