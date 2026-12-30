import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

/// Persists the device file ids the user deleted from local storage.
///
/// Without this, a locally deleted recording looks exactly like a recording
/// that was never downloaded, so auto-transfer keeps pulling it back from
/// the device. Tombstoned ids are skipped by auto-transfer only — an
/// explicit manual download clears the tombstone again.
class LocalDeletionStore {
  LocalDeletionStore._();

  static const _fileName = 'local-deletions.json';
  static Future<void> _pendingSave = Future<void>.value();

  static Future<File> _file() async {
    Directory base;
    try {
      base = await getApplicationDocumentsDirectory();
    } catch (_) {
      base = Directory.systemTemp;
    }
    final dir = Directory(p.join(base.path, 'AnkerRecorder'));
    if (!await dir.exists()) await dir.create(recursive: true);
    return File(p.join(dir.path, _fileName));
  }

  static Future<Set<int>> load() async {
    try {
      final file = await _file();
      if (!await file.exists()) return const {};
      return decode(jsonDecode(await file.readAsString()));
    } catch (e) {
      debugPrint('[LocalDeletionStore] load failed: $e');
      return const {};
    }
  }

  @visibleForTesting
  static Set<int> decode(Object? json) {
    if (json is! Map) return const {};
    final ids = json['fileIds'];
    if (ids is! List) return const {};
    return ids
        .map((value) => value is int ? value : int.tryParse('$value'))
        .whereType<int>()
        .toSet();
  }

  static Future<void> save(Set<int> fileIds) {
    final ids = Set<int>.from(fileIds);
    final operation = _pendingSave.then((_) => _write(ids));
    _pendingSave = operation.catchError((Object _) {});
    return operation;
  }

  @visibleForTesting
  static Map<String, Object?> encode(Set<int> fileIds) => <String, Object?>{
    'version': 1,
    'fileIds': fileIds.toList()..sort(),
  };

  static Future<void> _write(Set<int> fileIds) async {
    try {
      final file = await _file();
      final temporary = File('${file.path}.tmp');
      await temporary.writeAsString(
        const JsonEncoder.withIndent('  ').convert(encode(fileIds)),
        flush: true,
      );
      await temporary.rename(file.path);
    } catch (e) {
      debugPrint('[LocalDeletionStore] save failed: $e');
    }
  }
}
