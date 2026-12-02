// The journey pipeline on recorded real searches (test/fixtures/planner,
// recorded by test/live/record_planner_test.dart), compared with a snapshot
// of what the code gave before (`<case>.golden.json`): the list's rows and,
// for every journey, its swipe options and how it is once opened with live
// times. A change to the planner shows here as the exact rows, journeys and
// swipes it changes.
//
//   flutter test test/planner_snapshot_test.dart                    compare
//   UPDATE_GOLDEN=1 flutter test test/planner_snapshot_test.dart    save new snapshots
//
// EXTRA_PLANNER_CASES=a.json.gz:b.json.gz adds cases kept outside the
// project (e.g. a private address); their snapshots are saved beside them.
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import 'support/planner_replay.dart';

/// Where [a] and [b] differ, as `path: old -> new` lines.
List<String> diff(Object? a, Object? b, [String path = '']) {
  if (a is Map && b is Map) {
    return [
      for (final k in {...a.keys, ...b.keys}) ...diff(a[k], b[k], '$path.$k'),
    ];
  }
  if (a is List && b is List) {
    return [
      for (var i = 0; i < (a.length > b.length ? a.length : b.length); i++)
        ...diff(i < a.length ? a[i] : null, i < b.length ? b[i] : null, '$path[$i]'),
    ];
  }
  return a == b ? const [] : ['$path: ${jsonEncode(a)} -> ${jsonEncode(b)}'];
}

void main() {
  final update = Platform.environment['UPDATE_GOLDEN'] == '1';
  final dir = Directory('test/fixtures/planner');
  final files = [
    if (dir.existsSync()) ...dir.listSync().whereType<File>().where((f) => f.path.endsWith('.json.gz')),
    for (final p in (Platform.environment['EXTRA_PLANNER_CASES'] ?? '').split(':'))
      if (p.isNotEmpty) File(p),
  ]..sort((a, b) => a.path.compareTo(b.path));

  for (final f in files) {
    final name = f.uri.pathSegments.last.replaceAll('.json.gz', '');
    test(name, () async {
      final c = PlannerCase.load(f);
      final replay = ReplayClient(c.calls);
      final snap = await runPipeline(replay, c.from, c.to, c.at);
      expect(replay.missing, isEmpty, reason: 'requests not recorded: the pipeline asked for something new');
      final again = await runPipeline(ReplayClient(c.calls), c.from, c.to, c.at);
      expect(diff(snap, again), isEmpty, reason: 'the same replay must give the same result');

      final golden = File(f.path.replaceAll('.json.gz', '.golden.json'));
      final text = const JsonEncoder.withIndent(' ').convert(snap);
      if (update || !golden.existsSync()) {
        golden.writeAsStringSync('$text\n');
        if (!update) fail('no snapshot yet: saved ${golden.path}, check it and run again');
        return;
      }
      final d = diff(jsonDecode(golden.readAsStringSync()), jsonDecode(text));
      if (d.isNotEmpty) fail('${d.length} differences from ${golden.path}:\n${d.take(40).join('\n')}');
    }, timeout: const Timeout(Duration(minutes: 2)));
  }
}
