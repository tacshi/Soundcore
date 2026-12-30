import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

File recordingHighlightsFile(String audioPath, int fileId) =>
    File(p.join(p.dirname(audioPath), '$fileId.highlights.json'));

Future<List<int>> readRecordingHighlights(String audioPath, int fileId) async {
  final file = recordingHighlightsFile(audioPath, fileId);
  try {
    final data = jsonDecode(await file.readAsString());
    if (data is List) {
      return data.whereType<int>().where((offset) => offset >= 0).toList();
    }
  } on FileSystemException {
    // Earlier downloads do not have a highlights file.
  } on FormatException {
    // A damaged sidecar must not prevent playback.
  }
  return const [];
}

Future<void> saveRecordingHighlights(
  String audioPath,
  int fileId,
  List<int> highlights,
) async {
  final file = recordingHighlightsFile(audioPath, fileId);
  try {
    if (highlights.isEmpty) {
      if (await file.exists()) await file.delete();
      return;
    }
    final staged = File('${file.path}.tmp');
    try {
      await staged.writeAsString(jsonEncode(highlights), flush: true);
      await staged.rename(file.path);
    } finally {
      if (await staged.exists()) await staged.delete();
    }
  } on FileSystemException {
    // Sidecar write failure must not discard the audio export.
  }
}
