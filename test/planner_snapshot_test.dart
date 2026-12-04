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
// Each case runs with every walking setting (`<case>.<setting>.golden.json`).
//
// EXTRA_PLANNER_CASES=a.json.gz:b.json.gz adds cases kept outside the
// project (e.g. a private address); their snapshots are saved beside them.
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:roma_transit/backend/preferences.dart';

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

  // Every case with each "how much you like walking" setting (the app's
  // default is aBit): each gives its own list.
  for (final f in files) {
    for (final liking in WalkLiking.values) {
      final name = '${f.uri.pathSegments.last.replaceAll('.json.gz', '')} ${liking.name}';
      test(name, () async {
        final c = PlannerCase.load(f);
        final replay = ReplayClient(c.calls, c.failed);
        final snap = await runPipeline(replay, c.from, c.to, c.at, liking: liking);
        // A bus's live data not recorded (a journey listed since the
        // recording): it has none, as when Tramite doesn't know it; the
        // snapshot says which. Anything else new fails: re-record.
        // The same for a run's stops asked of the planner (to tell whether
        // staying on a bus takes you there): unknown, that check is skipped.
        // A stop's board not recorded (older recordings): no buses from it.
        bool live(String k) => k.contains('/v1/trips/') || k.contains('/api/v6/trip?') || k.contains('/departures?');
        expect(
          replay.missing.where((k) => !live(k)),
          isEmpty,
          reason: 'requests not recorded: the pipeline asked for something new',
        );
        final noLive = {
          for (final k in replay.missing.where((k) => live(k) && !k.contains('/departures?')))
            Uri.parse(k.split(' ')[1]).queryParameters['tripId'] ?? Uri.parse(k.split(' ')[1]).pathSegments.last,
        };
        final again = await runPipeline(ReplayClient(c.calls, c.failed), c.from, c.to, c.at, liking: liking);
        expect(diff(snap, again), isEmpty, reason: 'the same replay must give the same result');
        if (noLive.isNotEmpty) snap['liveNotRecorded'] = noLive.toList()..sort();
        // A swipe lands on the bus asked for, always: a jump is a bug, never
        // a snapshot to keep.
        final jumps = <String>[];
        void findJumps(Object? x) {
          if (x is Map) {
            if (x['swipeJumps'] case final List j) jumps.addAll(['${x['rides']}', ...j.map((e) => '  $e')]);
            x.values.forEach(findJumps);
          } else if (x is List) {
            x.forEach(findJumps);
          }
        }

        findJumps(snap);
        expect(jumps, isEmpty, reason: 'swiping jumps to another bus:\n${jumps.take(12).join('\n')}');

        final golden = File(f.path.replaceAll('.json.gz', '.${liking.name}.golden.json'));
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
}
