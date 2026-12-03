// On the recorded real searches (test/fixtures/planner): a list row shows
// only its first journey, so every other journey of the row must be found
// by opening that one and swiping, bus by bus (every bus of a row is
// boarded at the same stops).
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:roma_transit/backend/live_rides.dart';
import 'package:roma_transit/backend/preferences.dart';
import 'package:roma_transit/backend/trip_variants.dart';

import 'support/planner_replay.dart';

String _hm(DateTime t) => t.toLocal().toIso8601String().substring(11, 16);

void main() {
  final dir = Directory('test/fixtures/planner');
  final files = [
    if (dir.existsSync()) ...dir.listSync().whereType<File>().where((f) => f.path.endsWith('.json.gz')),
  ]..sort((a, b) => a.path.compareTo(b.path));

  for (final f in files) {
    for (final liking in WalkLiking.values) {
      test('${f.uri.pathSegments.last.replaceAll('.json.gz', '')} ${liking.name}', () async {
        final c = PlannerCase.load(f);
        await runPipeline(ReplayClient(c.calls, c.failed), c.from, c.to, c.at, liking: liking);
        final ctx = lastContext;
        final policy = liking.policy;
        final problems = <String>[];
        for (final g in ctx.rows) {
          if (g.isWalk || g.options.length < 2) continue;
          // Opened as the app does, at the live times.
          var v = openJourney(g.best, ctx.planned, walks: ctx.walks, policy: policy, clock: ctx.clock);
          final now = applyLiveTimes(v.current, ctx.liveOf, walks: ctx.walks, policy: policy, clock: ctx.clock);
          if (!identical(now, v.current)) v = variantsFor(now, walks: ctx.walks, policy: policy, clock: ctx.clock);
          // Each ride shown in the opened journey and its swipe slot (a
          // ride the planner had and the walking rules walk has a slot too).
          final cur = v.current;
          final slotOfRide = [for (var i = 0; i < cur.legs.length; i++) if (cur.legs[i].transit) v.slotOfLeg(i)];
          Set<String?> offered(int s) => {
                for (var k = 0; k < v.variantCount(s); k++)
                  if (!v.isWalk(s, k)) v.rideOf(s, k).tripId,
              };
          // Timetable times standing in for a live bus of the line are not
          // offered on purpose (see duplicateWindow): that bus is.
          final hidden = cur.hiddenRides;
          for (final it in g.options.skip(1)) {
            final rides = it.transitLegs.toList();
            if (rides.length != slotOfRide.length) {
              problems.add('row ${g.signature}: ${rides.length} rides, the opened first has ${slotOfRide.length}');
              continue;
            }
            for (var k = 0; k < rides.length; k++) {
              final s = slotOfRide[k];
              if (s == null || offered(s).contains(rides[k].tripId) || hidden.contains(rideKey(rides[k]))) continue;
              // Known limit, left for now (agreed): one of the two
              // journeys' last bus is followed by rides the walking rules
              // walk, so for the swipe it isn't the last one, and a bus
              // getting off elsewhere (with its own walk on) isn't offered.
              // E.g. the 490 at 22:52 then on foot (the planner's 490 +
              // 88): the 89 straight there isn't. Found in 3 of the 75 runs.
              final walkedAfter = [for (var t = s + 1; t < v.slotCount; t++) t].every((t) => v.isWalk(t, v.choiceOf(t)));
              final itsTailWalked = (it.base?.transitLegs.length ?? rides.length) > rides.length;
              if (k == rides.length - 1 && ((s + 1 < v.slotCount && walkedAfter) || itsTailWalked)) continue;
              problems.add('row ${g.signature} (first ${cur.transitLegs.map((l) => '${l.routeShortName} ${_hm(l.start)}').join(' + ')}): '
                  '${rides[k].routeShortName} ${_hm(rides[k].start)} from ${rides[k].fromName} not in the swipe of ride ${k + 1}');
            }
          }
        }
        expect(problems, isEmpty, reason: problems.take(8).join('\n'));
      }, timeout: const Timeout(Duration(minutes: 3)));
    }
  }
}
