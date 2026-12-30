import 'stt_types.dart';

/// Maps provider speaker IDs to stable, one-based display numbers.
class ElevenLabsSpeakers {
  ElevenLabsSpeakers({int offset = 0}) : _next = offset + 1;
  int _next;
  final _parents = <String, String>{};
  final _numbers = <String, int>{};

  String _root(String id) {
    final parent = _parents[id];
    if (parent == null) return id;
    return _parents[id] = _root(parent);
  }

  int numberFor(String speakerId) =>
      _numbers.putIfAbsent(_root(speakerId), () => _next++);

  void merge(String fromId, String toId) {
    final from = _root(fromId);
    final to = _root(toId);
    if (from == to) return;
    if (!_numbers.containsKey(to) && _numbers.containsKey(from)) {
      _numbers[to] = _numbers[from]!;
    }
    _parents[from] = to;
  }
}

String renderElevenLabsWords(
  Iterable<dynamic> words,
  ElevenLabsSpeakers speakers,
) {
  final buffer = StringBuffer();
  int? current;
  for (final word in words) {
    if (word is! Map || (word['type'] != 'word' && word['type'] != 'spacing')) {
      continue;
    }
    var text = '${word['text'] ?? ''}';
    if (text.isEmpty) continue;
    final id = word['speaker_id']?.toString().trim();
    final number = id == null || id.isEmpty ? current : speakers.numberFor(id);
    if (number != null && number != current) {
      if (buffer.isNotEmpty) buffer.write('\n');
      buffer.write('说话人 $number：');
      current = number;
      text = text.trimLeft();
    }
    buffer.write(text);
  }
  return normalizeSttText(buffer.toString());
}

int highestSpeakerNumber(String transcript) {
  var highest = 0;
  for (final match in RegExp(
    r'^说话人\s+(\d+)：',
    multiLine: true,
  ).allMatches(transcript)) {
    final number = int.parse(match.group(1)!);
    if (number > highest) highest = number;
  }
  return highest;
}
