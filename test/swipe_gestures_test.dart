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
  final files = [if (dir.existsSync()) ...dir.listSync().whereType<File>().where((f) => f.path.endsWith('.json.gz'))]
    ..sort((a, b) => a.path.compareTo(b.path));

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
            [for (final k in v.dotsOf(s)) '${k == v.choiceOf(s) ? '>' : ''}${id(v, s, k)}'].join(' | ');
        // A live update, as _applyLegRows does.
        TripVariants liveUpdate(TripVariants v, Set<int> pinned) {
          final now = applyLiveTimes(
            v.current,
            ctx.liveOf,
            walks: ctx.walks,
            policy: policy,
            clock: ctx.clock,
            pinned: pinned,
          );
          return identical(now, v.current) ? v : variantsFor(now, walks: ctx.walks, policy: policy, clock: ctx.clock);
        }

        final problems = <String>[];
        for (final g in ctx.rows) {
          for (final it in g.options) {
            if (it.walkOnly) continue;
            // Opened as the app does: at the live times at once.
            TripVariants open() => openJourneyLive(it, ctx.liveOf, walks: ctx.walks, policy: policy, clock: ctx.clock);
            final opened = open();
            final all = [for (var s = 0; s < opened.slotCount; s++) opened.dotsOf(s).length]
                .fold(0, (a, b) => a > b ? a : b);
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
                  final shown = w.dotsOf(s);
                  final at = shown.indexOf(w.choiceOf(s)) + d;
                  if (at < 0 || at >= shown.length) continue; // at the edge: nothing happens
                  final target = shown[at];
                  final asked = id(w, s, target);
                  final before = dots(w, s);
                  // As _swapRide does: every dot works; the slot and those
                  // moved to keep the connections are the user's.
                  // A bus in use may already miss a connection: it stays
                  // offered (the journey says so). Any other dot works.
                  final inUse = {
                    for (final l in [...it.transitLegs, ...opened.current.transitLegs]) rideKey(l),
                  };
                  final ride = w.isWalk(s, target) ? null : rideKey(w.rideOf(s, target));
                  if (!w.choose(s, target) && !inUse.contains(ride)) {
                    problems.add('${g.signature} leg $s: dot $asked gives no journey that works');
                  }
                  pinned.addAll({s, ...w.adapted});
                  // The walks fetched (as _fetchTripWalks does).
                  final missed = w.current.missedConnection;
                  w.refresh();
                  if (!w.feasible && !missed) w.refit(pinned);
                  w = liveUpdate(w, pinned);
                  // The same bus: nothing moved under the finger (the live
                  // times haven't changed).
                  if (id(w, s, w.choiceOf(s)) != asked) {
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
