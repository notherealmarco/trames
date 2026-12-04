// On the recorded real searches (test/fixtures/planner): a list row shows
// only its first journey, so every other journey of the row must be found
// by opening that one and swiping, bus by bus (every bus of a row is
// boarded at the same stops).
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:roma_transit/backend/backend.dart';
import 'package:roma_transit/backend/live_rides.dart';
import 'package:roma_transit/backend/preferences.dart';
import 'package:roma_transit/backend/trip_variants.dart';

import 'support/planner_replay.dart';

String _hm(DateTime t) => t.toLocal().toIso8601String().substring(11, 16);

void main() {
  final dir = Directory('test/fixtures/planner');
  final files = [if (dir.existsSync()) ...dir.listSync().whereType<File>().where((f) => f.path.endsWith('.json.gz'))]
    ..sort((a, b) => a.path.compareTo(b.path));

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
          var v = variantsFor(g.best, walks: ctx.walks, policy: policy, clock: ctx.clock);
          final now = applyLiveTimes(v.current, ctx.liveOf, walks: ctx.walks, policy: policy, clock: ctx.clock);
          if (!identical(now, v.current)) v = variantsFor(now, walks: ctx.walks, policy: policy, clock: ctx.clock);
          // The row's pill names every line the swipe offers from the same
          // stop as the bus taken (the 66 of another journey listed too).
          final pill = swipeLines(g.best);
          final taken = v.current.transitLegs.toList();
          for (var k = 0, i = 0; i < v.current.legs.length; i++) {
            if (!v.current.legs[i].transit) continue;
            final s = v.slotOfLeg(i), ride = taken[k];
            if (s != null && k < pill.length) {
              final lines = {
                for (var x = 0; x < v.variantCount(s); x++)
                  if (!v.isWalk(s, x) && boardsAtSameStop(v.rideOf(s, x), ride)) v.rideOf(s, x).label,
              };
              final missing = lines.difference(pill[k].map((l) => l.label).toSet());
              if (missing.isNotEmpty) {
                problems.add(
                  'row ${g.signature}: pill ${pill[k].map((l) => l.label).toList()} lacks $missing of ride ${k + 1}',
                );
              }
            }
            k++;
          }
          // One swipe slot per ride of the planner's journey, walked ones
          // included (rows are formed on those, see RouteSearch.group).
          final cur = v.current;
          Set<String?> offered(int s) => {
            for (var k = 0; k < v.variantCount(s); k++)
              if (!v.isWalk(s, k)) v.rideOf(s, k).tripId,
          };
          // Timetable times standing in for a live bus of the line are not
          // offered on purpose (see duplicateWindow): that bus is.
          final hidden = cur.hiddenRides;
          for (final it in g.options.skip(1)) {
            // Too late for its first bus (listed where it was, "the next
            // one comes in…"): the swipe offers only buses you can catch.
            if (it.lateForFirstRide(ctx.clock())) continue;
            // Its rides by slot: taken, or (walked) null.
            final taken = it.transitLegs.toList();
            final planned = (it.base ?? it).transitLegs.length;
            final bySlot = <Leg?>[
              for (var k = 0, u = 0; k < planned; k++)
                it.walkSlots.contains(k) ? null : (u < taken.length ? taken[u++] : null),
            ];
            if (bySlot.length != v.slotCount) {
              problems.add('row ${g.signature}: ${bySlot.length} rides, the opened first has ${v.slotCount}');
              continue;
            }
            for (var s = 0; s < bySlot.length; s++) {
              final ride = bySlot[s];
              final ok = ride == null
                  ? v.walkIndex(s) != null
                  : offered(s).contains(ride.tripId) || hidden.contains(rideKey(ride));
              if (ok) continue;
              problems.add(
                'row ${g.signature} (first ${cur.transitLegs.map((l) => '${l.routeShortName} ${_hm(l.start)}').join(' + ')}): '
                '${ride == null ? 'walking' : '${ride.routeShortName} ${_hm(ride.start)} from ${ride.fromName}'} not in the swipe of ride ${s + 1}',
              );
            }
          }
        }
        expect(problems, isEmpty, reason: problems.take(8).join('\n'));
      }, timeout: const Timeout(Duration(minutes: 3)));
    }
  }
}
