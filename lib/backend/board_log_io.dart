import 'dart:convert';
import 'dart:io';

import 'package:path_provider/path_provider.dart';

/// See board_log.dart.
class BoardLog {
  static const enabled = bool.fromEnvironment('BOARD_LOG');
  static File? _file;

  static Future<void> open() async {
    if (!enabled || _file != null) return;
    try {
      final dir = await getExternalStorageDirectory() ?? await getApplicationDocumentsDirectory();
      _file = File('${dir.path}/board_log.jsonl');
      write('start', {'path': _file!.path});
    } catch (_) {}
  }

  /// One line, written at once (a killed app loses nothing).
  static void write(String event, Map<String, Object?> data) {
    final f = _file;
    if (f == null) return;
    try {
      f.writeAsStringSync(
        '${jsonEncode({'t': DateTime.now().toUtc().toIso8601String(), 'ev': event, ...data})}\n',
        mode: FileMode.append,
        flush: true,
      );
    } catch (_) {}
  }
}
