// What a swipe promises, checked on every recorded real search
// (test/fixtures/planner), every journey listed, with every walking
// setting. Each journey is opened as the app does (at its live times); then
// every dot of every leg is swiped to straight from there, and every leg is
// swept dot by dot all the way right and back left (and the other way), each
// swipe followed by a live update as in the app. After every swipe:
//  1. the journey works: every ride leaves no sooner than the leg before it
//     ends (a bus in use that already misses a connection is offered anyway,
//     and the journey says so);
//  2. the leg stays on the bus swiped to after the live update;
//  3. the other legs move only the way the swiped one did: those after it
//     follow when it gets you where the next ride is boarded (judged by
//     when they leave), those before it when you must set off to its stop
//     (judged by when they get you to the change). The 62 at 11:05 instead
//     of the 64 at 11:07 leaves sooner but reaches Ara Coeli later: the ride
//     after it may only move later;
//  4. the other legs offer the same dots as before (besides the buses in
//     use, always offered).
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:roma_transit/backend/live_rides.dart';
import 'package:roma_transit/backend/models.dart';
import 'package:roma_transit/backend/preferences.dart';
import 'package:roma_transit/backend/trip_variants.dart';

import 'support/planner_replay.dart';

String _hm(DateTime t) => t.toLocal().toIso8601String().substring(11, 16);

/// What [v] has on [slot]: its bus ([rideKey]) or walking.
String _on(TripVariants v, int slot, [int? variant]) {
  final k = variant ?? v.choiceOf(slot);
  return v.isWalk(slot, k) ? 'walk' : rideKey(v.rideOf(slot, k));
}

String _name(TripVariants v, int slot, [int? variant]) {
  final k = variant ?? v.choiceOf(slot);
  if (v.isWalk(slot, k)) return 'walk';
  final r = v.rideOf(slot, k);
  return '${r.routeShortName} ${_hm(r.start)}';
}

/// [v]'s journey as times per slot: when the slot's leg starts and ends,
/// when it gets you where the next ride is boarded, and when you
/// must set off to its stop (a ride: its start less the walk to it, not one
/// that replaces a ride).
({List<DateTime> start, List<DateTime> end, List<DateTime?> reach, List<DateTime?> boardBy}) _times(TripVariants v) {
  final legs = v.current.legs;
  final n = v.slotCount;
  final firstRide = legs.indexWhere((l) => l.transit);
  final start = List<DateTime?>.filled(n, null), end = List<DateTime?>.filled(n, null);
  final reach = List<DateTime?>.filled(n, null), boardBy = List<DateTime?>.filled(n, null);
  final placed = List<bool>.filled(n, false);
  for (var j = 0; j < legs.length; j++) {
    final s = v.slotOfLeg(j);
    if (s == null || placed[s]) continue;
    placed[s] = true;
    start[s] = legs[j].start;
    end[s] = legs[j].end;
    var e = j;
    while (e + 1 < legs.length && !legs[e + 1].transit) {
      e++;
    }
    // A walk before the first ride ends when that ride leaves: no time of
    // its own to follow.
    if (legs[j].transit || j > firstRide) reach[s] = legs[e].end;
    if (legs[j].transit) {
      var by = legs[j].start;
      for (var w = j - 1; w >= 0 && !legs[w].transit && v.slotOfLeg(w) == null; w--) {
        by = by.subtract(legs[w].duration);
      }
      boardBy[s] = by;
    }
  }
  for (var s = 0; s < n; s++) {
    if (placed[s]) continue;
    start[s] = start[s - 1];
    end[s] = end[s - 1];
    reach[s] = reach[s - 1];
  }
  return (start: [for (final t in start) t!], end: [for (final t in end) t!], reach: reach, boardBy: boardBy);
}

/// Whether every ride of [it] leaves no sooner than the leg before it ends.
bool _works(Itinerary it) {
  for (var j = 1; j < it.legs.length; j++) {
    if (it.legs[j].transit && it.legs[j - 1].end.isAfter(it.legs[j].start)) return false;
  }
  return true;
}

int _sign(Duration d) => d == Duration.zero ? 0 : (d.isNegative ? -1 : 1);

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
        var swipes = 0;
        for (final g in ctx.rows) {
          for (final it in g.options) {
            if (it.walkOnly) continue;
            TripVariants open() => openJourneyLive(it, ctx.liveOf, walks: ctx.walks, policy: policy, clock: ctx.clock);
            final opened = open();

            /// Swipes [w]'s [slot] to [variant] and checks 1-4; the journey
            /// after the live update.
            TripVariants swipe(TripVariants w, int slot, int variant, Set<int> pinned) {
              swipes++;
              final where = '${g.signature} leg $slot ${_name(w, slot)} → ${_name(w, slot, variant)}';
              final inUseBefore = {for (final l in w.current.transitLegs) rideKey(l)};
              final asked = _on(w, slot, variant);
              final before = _times(w);
              final was = [for (var s = 0; s < w.slotCount; s++) _on(w, s)];
              final dotsBefore = [
                for (var s = 0; s < w.slotCount; s++) {for (final k in w.dotsOf(s)) _on(w, s, k)},
              ];
              final worked = w.feasible;
              // How the swiped leg moves, the others as they were (as the
              // fit judges it).
              final keep = w.choices;
              w.restore(w.choices..[slot] = variant);
              final moved = _times(w);
              w.restore(keep);
              bool uncatchable(TripVariants v) =>
                  [for (var s = 0; s < v.slotCount; s++) v.beforeLeave(s, v.choiceOf(s))].any((b) => b);
              final lateBefore = uncatchable(w);
              final works = w.choose(slot, variant);
              // 1. It works, unless the bus asked for is one in use that
              // already misses a connection.
              if (!works || !_works(w.current)) {
                if (!inUseBefore.contains(asked)) problems.add('1 $where: the journey doesn\'t work');
              }
              // 3. The other legs move only the way this one did.
              final after = _times(w);
              final (r0, r1) = (before.reach[slot], moved.reach[slot]);
              final down = r0 == null || r1 == null ? 0 : _sign(r1.difference(r0));
              final (b0, b1) = (before.boardBy[slot], moved.boardBy[slot]);
              final up = b0 == null || b1 == null ? 0 : _sign(b1.difference(b0));
              for (var s = 0; s < w.slotCount; s++) {
                if (s == slot || _on(w, s) == was[s]) continue;
                final d = s < slot ? up : down;
                // Before it: by when it gets you to the change; after it:
                // by when it leaves.
                final (t0, t1) = s < slot ? (before.end[s], after.end[s]) : (before.start[s], after.start[s]);
                final moved = _sign(t1.difference(t0));
                if (d != 0 && moved == -d) {
                  problems.add(
                    '3 $where: leg $s moved ${moved < 0 ? 'sooner' : 'later'} '
                    '(${_hm(t0)} → ${_hm(t1)})',
                  );
                }
              }
              // 4. The other legs offer the same dots (buses in use aside),
              // from a journey that works (one missing a connection offers
              // what fixes it). Not when walking a leg or back: buses
              // reached only on foot are offered while you walk (a swipe
              // never adds walking), nor when the fit rides a leg that was
              // walked (62 › on foot › 51 at San Pietro: the 51 at 18:49
              // needs the 40, and the 62s that only walking connected go).
              // Not with a bus in use you can no longer catch: it is
              // offered, never picked for you.
              final inUse = {...inUseBefore, for (final l in w.current.transitLegs) rideKey(l)};
              final walking =
                  was[slot] == 'walk' ||
                  asked == 'walk' ||
                  [for (var s = 0; s < w.slotCount; s++) (was[s] == 'walk') != (_on(w, s) == 'walk')].any((x) => x);
              for (var s = 0; s < w.slotCount; s++) {
                if (s == slot || !worked || walking || lateBefore || uncatchable(w)) continue;
                final now = {for (final k in w.dotsOf(s)) _on(w, s, k)}.difference(inUse);
                final then = dotsBefore[s].difference(inUse);
                if (now.length != then.length || !now.containsAll(then)) {
                  problems.add(
                    '4 $where: leg $s dots changed, '
                    'gone ${then.difference(now).length}, new ${now.difference(then).length}',
                  );
                }
              }
              // 2. It stays on the bus swiped to after the live update.
              pinned.addAll({slot, ...w.adapted});
              final missed = w.current.missedConnection;
              w.refresh();
              if (!w.feasible && !missed) w.refit(pinned);
              final next = liveUpdate(w, pinned);
              if (_on(next, slot) != asked) problems.add('2 $where: after the live update on ${_name(next, slot)}');
              return next;
            }

            for (var s = 0; s < opened.slotCount; s++) {
              // Every dot, straight from the opened journey.
              for (final k in opened.dotsOf(s)) {
                swipe(open(), s, k, {});
              }
              // Swept dot by dot right then left, and left then right.
              for (final first in [1, -1]) {
                var w = open();
                final pinned = <int>{};
                for (final step in [first, -first]) {
                  for (var guard = 0; guard < 200; guard++) {
                    final dots = w.dotsOf(s);
                    final at = dots.indexOf(w.choiceOf(s)) + step;
                    if (at < 0 || at >= dots.length) break;
                    w = swipe(w, s, dots[at], pinned);
                  }
                }
              }
            }
          }
        }
        expect(
          problems.toSet(),
          isEmpty,
          reason: '${problems.toSet().length} problems in $swipes swipes:\n${problems.toSet().take(8).join('\n')}',
        );
      }, timeout: const Timeout(Duration(minutes: 10)));
    }
  }
}
