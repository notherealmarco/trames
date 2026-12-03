// Swiping on the recorded real searches (test/fixtures/planner) as the app
// does: every journey opened, then moved to the live times; on each of its
// legs, swipes left and right (a few, and all the way to the last dot and
// back to the first), each followed by the walks being fetched and a live
// update. Every swipe must land on the ride swiped to, and stay there: a
// ride you picked is never changed for you.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:roma_transit/backend/live_rides.dart';
import 'package:roma_transit/backend/preferences.dart';
import 'package:roma_transit/backend/trip_variants.dart';

import 'support/planner_replay.dart';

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
        String id(TripVariants v, int s, int k) =>
            v.isWalk(s, k) ? 'walk' : '${v.rideOf(s, k).routeShortName} ${rideKey(v.rideOf(s, k))}';
        String dots(TripVariants v, int s) =>
            [for (var k = 0; k < v.variantCount(s); k++) '${k == v.choiceOf(s) ? '>' : ''}${id(v, s, k)}'].join(' | ');
        // A live update, as _applyLegRows does.
        TripVariants liveUpdate(TripVariants v, Set<int> pinned) {
          final now = applyLiveTimes(v.current, ctx.liveOf,
              walks: ctx.walks, policy: policy, clock: ctx.clock, pinned: pinned);
          return identical(now, v.current) ? v : variantsFor(now, walks: ctx.walks, policy: policy, clock: ctx.clock);
        }

        final problems = <String>[];
        for (final g in ctx.rows) {
          for (final it in g.options) {
            if (it.walkOnly) continue;
            // Opened as the app does: at the live times at once.
            TripVariants open() => openJourneyLive(it, ctx.planned, ctx.liveOf, extra: ctx.extraOf(it), walks: ctx.walks, policy: policy, clock: ctx.clock);
            final opened = open();
            final all = [for (var s = 0; s < opened.slotCount; s++) opened.variantCount(s)].fold(0, (a, b) => a > b ? a : b);
            for (final deltas in [
              [-1, -1, -1],
              [1, 1, 1],
              [-1, 1],
              [1, -1],
              // All the way right, then all the way left; and the other way.
              [for (var k = 0; k < all; k++) 1, for (var k = 0; k < all; k++) -1],
              [for (var k = 0; k < all; k++) -1, for (var k = 0; k < all; k++) 1],
            ]) {
              for (var s = 0; s < opened.slotCount; s++) {
                var w = open();
                final pinned = <int>{};
                for (final d in deltas) {
                  final target = w.choiceOf(s) + d;
                  if (target < 0 || target >= w.variantCount(s)) continue; // at the edge: nothing happens
                  final asked = id(w, s, target);
                  final before = dots(w, s);
                  // Pinned as _swapRide does: the slot, and those moved to
                  // keep the connections (all others back when none works).
                  final kept = w.choose(s, target);
                  if (!kept) pinned.clear();
                  pinned.addAll({s, if (kept) ...w.adapted});
                  // The walks fetched (as _fetchTripWalks does).
                  final missed = w.current.missedConnection;
                  w.refresh();
                  if (!w.feasible && !missed) w.restoreExcept(pinned);
                  w = liveUpdate(w, pinned);
                  // The same bus, on the same dot: nothing moved under the
                  // finger (the live times haven't changed).
                  if (id(w, s, w.choiceOf(s)) != asked || w.choiceOf(s) != target) {
                    problems.add('${g.signature} leg $s, swiped to $asked\n  before: $before\n  after:  ${dots(w, s)}');
                  }
                }
              }
            }
          }
        }
        expect(problems, isEmpty, reason: problems.take(5).join('\n'));
      }, timeout: const Timeout(Duration(minutes: 10)));
    }
  }
}
