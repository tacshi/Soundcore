import 'package:anker_recorder/ai/elevenlabs_transcript.dart';
import 'package:flutter_test/flutter_test.dart';

Map<String, String?> w(String text, [String? speaker, String type = 'word']) =>
    {'text': text, 'type': type, 'speaker_id': speaker};

void main() {
  test('splits lines by speaker', () {
    expect(
      renderElevenLabsWords([
        w('你好', 'speaker_0'),
        w('。', 'speaker_0'),
        w(' ', 'speaker_1', 'spacing'),
        w('Hi', 'speaker_1'),
        w('(laughs)', 'speaker_1', 'audio_event'),
        w(' ', null, 'spacing'),
        w('there'),
      ], ElevenLabsSpeakers()),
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
      renderElevenLabsWords([
        w('z', 'speaker_0'),
      ], ElevenLabsSpeakers(offset: 2)),
      '说话人 3：z',
    );
  });
}
