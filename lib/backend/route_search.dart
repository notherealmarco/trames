import 'package:maplibre_gl/maplibre_gl.dart';

import 'backend.dart';
import 'trip_variants.dart';
import 'walk_rules.dart';

/// One way of asking the planner. Several profiles run in parallel and their
/// results are merged, which surfaces routes a single search drops (a planner
/// keeps only the best trade-offs, so "211 › MEB" at five times can hide a
/// "450 › MEB" that is only slightly worse).
class PlanProfile {
  const PlanProfile(this.id, this.options);
  final String id;
  final PlanOptions options;
}

const kDefaultProfiles = [
  PlanProfile('default', PlanOptions()),
  PlanProfile('fewer-changes', PlanOptions(maxTransfers: 1)),
  PlanProfile('less-walking', PlanOptions(maxWalkMinutes: 10)),
];

/// How much a change costs when ordering routes: routes are ranked by
/// arrival + changes × [penalty], so one fewer change can win while arriving
/// a little later. Scaled by trip length like the delay rules. (A settings
/// page may let users tune this later.)
class RankPolicy {
  const RankPolicy({
    this.changeFloor = const Duration(minutes: 3),
    this.changeShare = 0.10,
    this.changeCap = const Duration(minutes: 10),
  });

  final Duration changeFloor;
  final double changeShare;

  /// Upper bound of the penalty; null: none.
  final Duration? changeCap;

  /// max(floor, share × trip), capped, rounded up to a whole minute.
  Duration penalty(Duration trip) {
    var secs = trip.inSeconds * changeShare;
    if (secs < changeFloor.inSeconds) secs = changeFloor.inSeconds.toDouble();
    final cap = changeCap;
    if (cap != null && secs > cap.inSeconds) secs = cap.inSeconds.toDouble();
    return Duration(minutes: (secs / 60).ceil());
  }

  /// Ranking time of [it]: its arrival plus the cost of its changes.
  DateTime score(Itinerary it) => it.end.add(penalty(it.duration) * it.transfers);

  /// The mirror, arriving by a time: its departure minus the cost of its
  /// changes (later ranks first).
  DateTime scoreLeaving(Itinerary it) => it.start.subtract(penalty(it.duration) * it.transfers);
}

const kRankPolicy = RankPolicy();

/// Journeys not all live arriving more than this after the first to arrive
/// (arriving by a time: before the arrival closest to it) are listed under
/// "show more" (see RouteSearch._farFromBestArrival).
const kArrivalWindow = Duration(minutes: 30);

enum RouteTag { fastest, fewestChanges, leastWalking, onFoot, stayOnBoard, leaveEarlier }

/// All departures of one line sequence, earliest arrival first.
class RouteGroup {
  RouteGroup(this.signature, this.options);
  final String signature;
  final List<Itinerary> options;
  final Set<RouteTag> tags = {};

  Itinerary get best => options.first;

  /// The first vehicle to catch has real-time data: the departure you plan
  /// around is a live prediction, not just the timetable.
  ///
  /// Metro-only routes count as live too: Rome's metro has no real-time feed,
  /// but it runs on frequent, reliable headways.
  bool get isLive {
    final rides = best.transitLegs;
    if (rides.isEmpty) return false;
    return rides.first.realtime || rides.every((l) => l.mode == 'SUBWAY');
  }

  /// Walking the whole way.
  bool get isWalk => best.walkOnly;

  /// Under "show more", and why (see [Itinerary.hiddenBecause]).
  HiddenReason? get hiddenBecause => best.hiddenBecause;
}

/// Per ride of [it]: its own line first, then the other lines that can
/// replace it boarded at the same stop (from its swipe options), as a row's
/// split pill shows them: "3/19L" means both from the same stop. Options
/// from a stop nearby stay in the swipe, under their stop's name.
List<List<LineTag>> lineOptions(Itinerary it) => [
  for (final leg in it.transitLegs)
    lineTags([
      leg,
      for (final a in leg.alternatives)
        if (boardsAtSameStop(a.ride, leg)) a.ride,
    ]),
];

/// Why [RouteSearch.group] leaves a journey out.
enum LeftOut {
  /// It walks at most [WalkPolicy.pointlessWalkSaved] less than walking the
  /// whole way.
  littleWalkSaved,

  /// Its last bus takes you away from the destination, for nothing.
  lastBusOfNoUse,
}

class RouteSearch {
  RouteSearch(
    this.planner, {
    this.profiles = kDefaultProfiles,
    this.walks,
    this.policy = kWalkPolicy,
    this.rank = kRankPolicy,
    this.stayOn = kStayOnPolicy,
    this.trips,
    this.tramite,
    this.onLeftOut,
    DateTime Function()? clock,
  }) : _clock = clock ?? DateTime.now;

  final TripPlanner planner;
  final List<PlanProfile> profiles;

  /// Walking routes; without them no ride is replaced by walking.
  final WalkCache? walks;
  final WalkPolicy policy;
  final RankPolicy rank;

  /// When getting off a vehicle you ride is worth it (rule 2, see
  /// [checkStayingOn]).
  final StayOnPolicy stayOn;

  /// Where runs go, for rule 2; without it nothing is put under "show more".
  final TripDetails? trips;

  /// Runs as Tramite knows them, asked before [trips] for rule 2 (see
  /// [rideRun]); without it, [trips] only.
  final TramiteRides? tramite;

  /// Told of each journey [group] leaves out as not worth taking, and why
  /// (for tests and logs).
  final void Function(Itinerary it, LeftOut why)? onLeftOut;
  final DateTime Function() _clock;

  /// Journeys for someone riding [ride] now (needs an [OnBoardPlanner]):
  /// every journey starts on board. Staying on comes first; getting off is
  /// listed normally only when it clearly pays (rule 2, as for any ride of
  /// any journey). [live] is Tramite's view of the ride, when it covers it:
  /// where the bus really is and its times (see [OnBoardTrip]). Throws
  /// [OnBoardTripOver] when the ride has no stops left.
  Future<List<RouteGroup>> searchOnBoard(OnBoardRide ride, LatLng to, {String toName = '', TramiteTrip? live}) async {
    final TripPlanner p = planner;
    if (p is! OnBoardPlanner) throw UnsupportedError('This planner cannot plan from a vehicle');
    final onBoard = p as OnBoardPlanner;
    final trip = OnBoardTrip(ride, await onBoard.liveTrip(ride.backendTripId), now: _clock(), live: live);
    if (trip.remaining.isEmpty) throw const OnBoardTripOver();
    final cache = walks;
    final stay = cache == null
        ? Future<Itinerary?>.value()
        : stayOnBoard(trip, to, cache, toName: toName).catchError((Object _) => null);
    Object? firstError;
    final batches = await Future.wait(
      profiles.map((pr) async {
        try {
          return await onBoard.planOnBoard(trip, to, options: pr.options);
        } catch (e) {
          firstError ??= e;
          return <Itinerary>[];
        }
      }),
    );
    final stayIt = await stay;
    if (batches.every((b) => b.isEmpty) && stayIt == null && firstError != null) throw firstError!;
    return _finish([...batches.expand((b) => b), ?stayIt], to, toName, riding: trip);
  }

  /// Journeys from [from] to [to] ([toName] names the last walk).
  /// [when] is when the journey is planned for (leave now by default).
  Future<List<RouteGroup>> search(
    LatLng from,
    LatLng to, {
    String toName = '',
    PlanTime when = const PlanTime(),
  }) async {
    Object? firstError;
    final batches = await Future.wait(
      profiles.map((p) async {
        try {
          return await planner.plan(
            from,
            to,
            options: p.options.copyWith(time: when.time, arriveBy: when.arriveBy),
          );
        } catch (e) {
          firstError ??= e;
          return <Itinerary>[];
        }
      }),
    );
    if (batches.every((b) => b.isEmpty) && firstError != null) throw firstError!;
    return _finish(batches.expand((b) => b).toList(), to, toName, when: when);
  }

  /// Rule 1 on the alternatives, then the walking rule, then rule 2 on the
  /// journeys as they will be shown (buses replaced by a walk are not
  /// judged), then grouping.
  Future<List<RouteGroup>> _finish(
    List<Itinerary> raw,
    LatLng to,
    String toName, {
    OnBoardTrip? riding,
    PlanTime when = const PlanTime(),
  }) async {
    raw = mergeSameJourneys(raw);
    final rides = [for (final it in raw) ...it.transitLegs];
    final everyRide = [
      for (final l in rides) ...[l, for (final a in l.alternatives) a.ride],
    ];
    var all = [
      for (final it in raw) ...[
        trimAlternatives(it, rides: rides),
        // The same rules for their other rides as for every journey.
        for (final split in splitFarAlternatives(it, when: when, rides: everyRide))
          trimAlternatives(split, rides: rides),
      ],
    ];
    final cache = walks;
    if (cache != null) all = await applyWalkRules(all, when: when);
    // final details = trips;
    // if (cache != null && details != null) {
    //   all = await checkStayingOn(
    //     all,
    //     riding: riding,
    //     to: to,
    //     toName: toName,
    //     runOf: (ride) => rideRun(ride, tramite: tramite, planner: details),
    //     walks: cache,
    //     policy: stayOn,
    //     maxWalk: policy.maxStayOnWalk,
    //     walkSpeed: walkingSpeedKmh / 3.6,
    //   );
    // }
    return group(all, when: when);
  }

  /// [all] without the journeys that make no sense next to another one
  /// listed: the same lines (as many rides, each with a line in common, its
  /// own or one its swipe offers from that stop: "60/66" and "60", "1/2 > 3/4"
  /// and "1 > 3"), boarded somewhere else, arriving no sooner and either
  /// walking more (its stops farther away) or as much and leaving sooner.
  /// (Boarded at the same stops they share a row: its later buses are a
  /// swipe away.) E.g. Nomentana/Regina Margherita to Jacopone, 19:46: the
  /// 60 from Porta Pia (7 min on foot, there at 20:54) next to the 66/60
  /// from the stop at hand (4 min, there at 20:17); the 90 at 20:03 then
  /// the 343 from Tirreno/Sempione next to the 90 at 20:09 then the 343
  /// from Maiella/Sempione (both 5 min on foot, there at 20:37). Only
  /// journeys that make their connections and are listed normally count
  /// against another.
  List<Itinerary> _sensible(List<Itinerary> all) {
    final lines = {
      for (final it in all)
        if (!it.walkOnly)
          it: [
            for (final ride in swipeLines(it)) {for (final t in ride) t.label},
          ],
    };
    bool same(Itinerary a, Itinerary b) {
      final x = lines[a]!, y = lines[b]!;
      if (x.length != y.length) return false;
      for (var k = 0; k < x.length; k++) {
        if (x[k].intersection(y[k]).isEmpty) return false;
      }
      return true;
    }

    bool senseless(Itinerary it) {
      if (it.walkOnly || it.legs.any((l) => l.onBoard)) return false;
      for (final other in all) {
        if (identical(other, it) || other.walkOnly || other.missedConnection || other.hiddenBecause != null) continue;
        // Arriving no sooner: walking more, or as much and leaving sooner.
        final worse =
            !it.end.isBefore(other.end) &&
            (it.walkTime > other.walkTime || (it.walkTime == other.walkTime && it.start.isBefore(other.start)));
        if (worse && !_interchangeable(it, other) && same(it, other)) return true;
      }
      return false;
    }

    return [
      for (final it in all)
        if (!senseless(it)) it,
    ];
  }

  /// A rule after the others (only [_farFromBestArrival] comes later): it
  /// only moves journeys under "show more", never leaves one out. A journey
  /// goes there when, next to another one listed (live or not), it has at
  /// least one change more, doesn't arrive sooner by more than what those
  /// changes cost (the ranking's [RankPolicy.penalty] per change more:
  /// max(5 min, 25% of the trip) for "balanced") and doesn't walk
  /// [WalkPolicy.minWalkSaved] or more less than that one (3, 5 or 7 min by
  /// how much you like walking). Arriving by a time, the mirror: by when it
  /// leaves. Judged from the fewest changes up, each next to the journeys
  /// still listed only, so the one named in the reason is always in the
  /// list. Only a journey at least as sure judges ([sureness] of its least
  /// sure bus: timetable only judges timetable only, predicted judges
  /// predicted and timetable, live judges all): a bus that may not come
  /// never hides a surer journey. Journeys all live (every bus on its way
  /// or waiting to leave, by [sureness]: the arrival is green or yellow),
  /// walking the whole way, starting on the bus you're on or already under
  /// "show more" stay as they are; those with a missed connection are
  /// judged but never judge.
  List<Itinerary> _moreChangesThanLive(List<Itinerary> all, int Function(Leg ride) sureness, PlanTime when) {
    bool judged(Itinerary it) =>
        !it.walkOnly && !_allLive(it, sureness) && it.hiddenBecause == null && !it.legs.any((l) => l.onBoard);
    bool judges(Itinerary it) =>
        !it.walkOnly && !it.missedConnection && it.transitLegs.isNotEmpty && it.hiddenBecause == null;
    int sure(Itinerary it) => it.transitLegs.map(sureness).reduce((a, b) => a < b ? a : b);
    final out = List.of(all);
    final byChanges = [for (var i = 0; i < out.length; i++) i]
      ..sort((a, b) => out[a].transfers.compareTo(out[b].transfers));
    for (final i in byChanges) {
      final it = out[i];
      if (!judged(it)) continue;
      // The one it loses to that arrives first (then with fewest changes):
      // named in the reason. Those with fewer changes are judged already.
      Itinerary? by;
      for (final f in out) {
        if (!judges(f)) continue;
        final more = it.transfers - f.transfers;
        if (more < 1 || sure(f) < sure(it)) continue;
        final cost = rank.penalty(it.duration) * more;
        final pays = when.arriveBy ? it.start.isAfter(f.start.add(cost)) : it.end.isBefore(f.end.subtract(cost));
        if (pays || f.walkTime - it.walkTime >= policy.minWalkSaved) continue;
        if (by == null || f.end.isBefore(by.end) || (f.end == by.end && f.transfers < by.transfers)) by = f;
      }
      if (by == null) continue;
      out[i] = it.hiddenFor(
        MoreChangesThanLive(lines: by.signature, arrival: by.end, changesSaved: it.transfers - by.transfers),
      );
    }
    return out;
  }

  /// Every bus of [it] live (on its way or waiting to leave, by [sureness]:
  /// its arrival is green or yellow) and its connections made.
  static bool _allLive(Itinerary it, int Function(Leg ride) sureness) =>
      !it.walkOnly &&
      !it.missedConnection &&
      it.transitLegs.isNotEmpty &&
      it.transitLegs.every((l) => sureness(l) >= 2);

  /// The very last rule, after [_moreChangesThanLive]: it only moves
  /// journeys under "show more", never leaves one out. Leaving now or at a
  /// time, a journey arriving more than [kArrivalWindow] after the first to
  /// arrive goes there; arriving by a time, one arriving more than that
  /// before the arrival closest to the time chosen. The first (or closest)
  /// is among the journeys listed normally that make their connections,
  /// walking the whole way included. Journeys all live, walking the whole
  /// way, starting on the bus you're on or already under "show more" stay as
  /// they are.
  List<Itinerary> _farFromBestArrival(List<Itinerary> all, int Function(Leg ride) sureness, PlanTime when) {
    final listed = [
      for (final it in all)
        if (it.hiddenBecause == null && !it.missedConnection) it,
    ];
    if (listed.isEmpty) return all;
    final target = when.time;
    final DateTime best;
    if (when.arriveBy && target != null) {
      Duration off(Itinerary it) => it.end.difference(target).abs();
      best = listed.reduce((a, b) => off(b) < off(a) ? b : a).end;
    } else {
      best = listed.map((it) => it.end).reduce((a, b) => b.isBefore(a) ? b : a);
    }
    final arriveBy = when.arriveBy && target != null;
    return [
      for (final it in all)
        () {
          if (it.walkOnly || it.hiddenBecause != null || it.legs.any((l) => l.onBoard) || _allLive(it, sureness)) {
            return it;
          }
          final far = arriveBy
              ? it.end.isBefore(best.subtract(kArrivalWindow))
              : it.end.isAfter(best.add(kArrivalWindow));
          return far ? it.hiddenFor(FarFromBestArrival(best: best, arriveBy: arriveBy)) : it;
        }(),
    ];
  }

  /// Journeys by bus measured against walking the whole way (when the
  /// planner gives it): one that walks at most
  /// [WalkPolicy.pointlessWalkSaved] less is left out, one that walks less
  /// than [WalkPolicy.minWalkSaved] less goes under "show more"
  /// ([LittleWalkSaved]). E.g. Pinciano to Nomentana/Regina Margherita,
  /// 18 min on foot: the 80 from Fiume, walking 16 of its 18 min, is left
  /// out; the 90 from Porta Pia, walking 14, is under "show more" for "a
  /// bit" of walking. Also left out: a last bus that gets off farther from
  /// where you're going than it boards, when walking on from where it is
  /// boarded gets you there no later (a 92 one stop the wrong way, from
  /// Salaria/Aniene). Worked out anew at every call: live times move the
  /// journeys. The bus you're on is never left out.
  List<Itinerary> _worthTaking(Iterable<Itinerary> all) {
    final walk = all.where((it) => it.walkOnly).firstOrNull?.walkTime;
    final out = <Itinerary>[];
    for (var it in all) {
      if (it.hiddenBecause is LittleWalkSaved) it = it.unhidden();
      if (it.walkOnly || it.legs.any((l) => l.onBoard)) {
        out.add(it);
        continue;
      }
      if (_lastBusOfNoUse(it)) {
        onLeftOut?.call(it, LeftOut.lastBusOfNoUse);
        continue;
      }
      final saved = walk == null ? null : walk - it.walkTime;
      if (saved != null && saved <= policy.pointlessWalkSaved) {
        onLeftOut?.call(it, LeftOut.littleWalkSaved);
        continue;
      }
      // This reason wins over one given before (e.g. staying on a bus,
      // given before live times walked the change it saved).
      if (saved != null && saved < policy.minWalkSaved) it = it.hiddenFor(LittleWalkSaved(walk: walk!, saved: saved));
      out.add(it);
    }
    return out;
  }

  /// The last bus of [it] gets off farther from the destination than it
  /// boards, and walking on from where it is boarded arrives no later.
  bool _lastBusOfNoUse(Itinerary it) {
    final last = it.transitLegs.last, to = it.legs.last.to;
    final from = distanceMeters(last.from, to);
    if (distanceMeters(last.to, to) <= from) return false;
    final on =
        walks?.lookup(last.from, to)?.duration ??
        Duration(seconds: (from * 1.3 / (walkingSpeedKmh / 3.6)).round()); // streets aren't straight
    return !last.start.add(on).isAfter(it.end);
  }

  /// Keeps only alternatives boarded at the planned ride's stop (the same
  /// stop, [boardsAtSameStop]: the swipe offers what the row's pill names)
  /// and getting off near its stop ([WalkPolicy.maxAlternativeStopDistanceMeters]):
  /// a change stays where it is, and you board where the journey says (those
  /// boarding elsewhere become journeys, see [splitFarAlternatives]). Termini
  /// has many stops all called "TERMINI (MA-MB-FS)": the A10 from 70240 is
  /// no bus to swipe to from the 514's stop (80725), 60 m away. On the last
  /// ride where you get off doesn't matter: the planner picks, per bus, the
  /// stop that gets you there first and walks you on (the later 60s to the
  /// Lgo Pugliese terminus, 543 m from home instead of 886 m). Those the
  /// planner says have left stay: a bus running late may still be caught,
  /// and only its live time tells (see [applyLiveTimes]; [TripVariants]
  /// offers a ride only while it can be reached).
  ///
  /// Alternatives [trimAlternatives] leaves out because they board at
  /// another stop (e.g. the 88 from Verano for the 19L from Reti, 354 m
  /// apart, or the A10 from another Termini stop for the 514) are other ways
  /// to go, not mistakes: never thrown away, they become journeys of their
  /// own. Per ride, those boarding at the same stop make one journey: the ride
  /// swapped for one of them (the rest of the trip as planned), the others its
  /// alternatives to swipe to. Its ride is the one arriving first, then leaving
  /// latest, among those you don't have to leave before [when]'s time for (any,
  /// when none is). Those alighting far, at a change, are still left out for
  /// now.
  ///
  /// When such a bus goes on, on the same run, to where the ride after it
  /// gets off ([rides]: every ride and alternative the planner gave), the
  /// journey stays on it rather than changing: the 63 from Fiume, an
  /// alternative to the metro B1 to Conca d'Oro, runs on to Ojetti/Jacopone
  /// da Todi, where the journey's 63 from Conca d'Oro gets off: one 63.
  List<Itinerary> splitFarAlternatives(
    Itinerary it, {
    PlanTime when = const PlanTime(),
    Iterable<Leg> rides = const [],
  }) {
    final max = policy.maxAlternativeStopDistanceMeters;
    bool near(LatLng a, LatLng b) => distanceMeters(a, b) <= max;
    final now = _clock(), leave = when.leaveFrom(now);
    final out = <Itinerary>[];
    for (final (i, l) in it.legs.indexed) {
      if (!l.transit || l.onBoard) continue;
      final far = [
        for (final a in l.alternatives)
          if (!boardsAtSameStop(a.ride, l) && (_lastRide(it, i) || near(a.ride.to, l.to)) && a.reachableFrom(now)) a,
      ];
      // Boarding at the same stop: one journey.
      final clusters = <List<LegAlternative>>[];
      for (final a in far) {
        final c = clusters.where((c) => boardsAtSameStop(c.first.ride, a.ride)).firstOrNull;
        if (c == null) {
          clusters.add([a]);
        } else {
          c.add(a);
        }
      }
      // The span the alternatives replace: the ride and the walks around it.
      final start = i > 0 && !it.legs[i - 1].transit ? i - 1 : i;
      final end = i + 1 < it.legs.length && !it.legs[i + 1].transit ? i + 1 : i;
      // The ride after the span, and what stays on to where it gets off.
      final rest = it.legs.sublist(end + 1);
      final n = rest.indexWhere((x) => x.transit);
      Leg? stayingOn(LegAlternative a) {
        if (n < 0) return null;
        final p = a.ride, next = rest[n];
        bool fromHere(Leg x) => x.fromStopId != null && p.toStopId != null
            ? x.fromStopId == p.toStopId
            : distanceMeters(x.from, p.to) <= 30;
        final on = rides
            .where((x) => x.tripId != null && x.tripId == p.tripId && fromHere(x) && getsOffAtSameStop(x, next))
            .firstOrNull;
        return on == null ? null : p.stayingOn(on);
      }

      final walkOn = n >= 0 && n + 1 < rest.length && !rest[n + 1].transit ? rest[n + 1] : null;
      final staying = {for (final a in far) a: ?stayingOn(a)};
      if (staying.isNotEmpty) {
        // Per cluster (boarding near each other): one journey, on the
        // first to arrive (of those you don't have to leave sooner for).
        final byArrival = staying.keys.toList()..sort((a, b) => staying[a]!.end.compareTo(staying[b]!.end));
        for (final group in [
          for (final c in clusters)
            [
              for (final a in byArrival)
                if (c.contains(a)) a,
            ],
        ]) {
          if (group.isEmpty) continue;
          final onTime = group.where((a) => a.reachableFrom(leave)).toList();
          final pick = (onTime.isEmpty ? group : onTime).first;
          // The walk on leaves when the bus stayed on gets there.
          LegAlternative whole(LegAlternative a) => LegAlternative([
            for (final x in a.legs.takeWhile((x) => !x.transit)) x,
            staying[a]!,
            ?walkOn?.movedTo(staying[a]!.end),
          ]);
          final after = rest.sublist(n + 1);
          final legs = [
            ...it.legs.sublist(0, start),
            for (final x in pick.legs.takeWhile((x) => !x.transit)) x,
            staying[pick]!.withAlternatives([
              for (final a in group)
                if (!identical(a, pick)) whole(a),
            ]),
            for (final (j, x) in after.indexed) j == 0 && !x.transit ? x.movedTo(staying[pick]!.end) : x,
          ];
          out.add(Itinerary(start: legs.first.start, end: legs.last.end, legs: legs, transfers: it.transfers - 1));
        }
      }
      for (final c0 in clusters) {
        final c = [
          for (final a in c0)
            if (!staying.containsKey(a)) a,
        ];
        if (c.isEmpty) continue;
        final onTime = c.where((a) => a.reachableFrom(leave)).toList();
        // With a ride after it they all arrive with that ride: the latest
        // to leave wins. Replacing the last ride, the first to arrive.
        DateTime arrives(LegAlternative a) => end + 1 < it.legs.length ? it.end : a.legs.last.end;
        final pick = (onTime.isEmpty ? c : onTime).reduce((a, b) {
          final x = arrives(a).compareTo(arrives(b));
          if (x != 0) return x < 0 ? a : b;
          return a.legs.first.start.isBefore(b.legs.first.start) ? b : a;
        });
        final others = [
          for (final a in c)
            if (!identical(a, pick)) a,
        ];
        final legs = [
          ...it.legs.sublist(0, start),
          for (final x in pick.legs) x.transit ? x.withAlternatives(others) : x,
          ...it.legs.sublist(end + 1),
        ];
        out.add(Itinerary(start: legs.first.start, end: legs.last.end, legs: legs, transfers: it.transfers));
      }
    }
    return out;
  }

  /// The profiles can find the same journey (same buses) with different
  /// alternatives: "less walking" lists the 60 to Romagnoli/Talenti where
  /// the others list the same bus to Nomentana/Sannazzaro. One journey,
  /// every alternative any of them found (the stop to get off at is then
  /// chosen per bus, see TripVariants).
  static List<Itinerary> mergeSameJourneys(List<Itinerary> raw) {
    String key(Itinerary it) => it.walkOnly
        ? 'walk@${it.start}'
        : it.transitLegs
              .map(
                (l) =>
                    '${l.tripId ?? l.routeShortName}@${l.start}|${l.fromStopId ?? l.fromName}|${l.toStopId ?? l.toName}',
              )
              .join(',');
    String altKey(LegAlternative a) => '${a.ride.tripId ?? a.line}@${a.ride.start}|${a.ride.toStopId ?? a.ride.toName}';
    final byKey = <String, Itinerary>{};
    for (final it in raw) {
      final k = key(it);
      final had = byKey[k];
      if (had == null) {
        byKey[k] = it;
        continue;
      }
      // Same rides in the same order (the walks around them may differ).
      final theirs = it.transitLegs.toList();
      var r = 0;
      final legs = [
        for (final l in had.legs)
          if (!l.transit)
            l
          else
            () {
              final other = theirs[r++];
              final seen = {for (final a in l.alternatives) altKey(a)};
              final more = [
                for (final a in other.alternatives)
                  if (seen.add(altKey(a))) a,
              ];
              return more.isEmpty ? l : l.withAlternatives([...l.alternatives, ...more]);
            }(),
      ];
      byKey[k] = had.withLegs(legs);
    }
    return byKey.values.toList();
  }

  /// Whether leg [i] of [it] is its last ride (only walking after it).
  static bool _lastRide(Itinerary it, int i) => !it.legs.skip(i + 1).any((l) => l.transit);

  /// Rule 1: right after a ride on line X, an alternative on X is pointless
  /// when [rides] (every ride of every journey found) include a direct X
  /// from that ride's boarding stop to this leg's destination: staying on
  /// gets you there, so getting off to wait for the next X never helps.
  /// Without such a ride (e.g. the first X ends here) it's a real option.
  Itinerary trimAlternatives(Itinerary it, {Iterable<Leg> rides = const []}) {
    final max = policy.maxAlternativeStopDistanceMeters;
    var changed = false;
    String line(Leg l) => l.routeShortName ?? l.mode;
    bool near(LatLng a, LatLng b) => distanceMeters(a, b) <= max;
    Leg? previousRide(int i) {
      for (var j = i - 1; j >= 0; j--) {
        if (it.legs[j].transit) return it.legs[j];
      }
      return null;
    }

    final legs = [
      for (final (i, l) in it.legs.indexed)
        if (l.alternatives.isEmpty)
          l
        else
          () {
            final prev = previousRide(i);
            final stayOnWorks =
                prev != null && rides.any((d) => line(d) == line(prev) && near(d.from, prev.from) && near(d.to, l.to));
            final keep = [
              for (final a in l.alternatives)
                if (!(stayOnWorks && a.line == line(prev)) &&
                    boardsAtSameStop(a.ride, l) &&
                    (_lastRide(it, i) || near(a.ride.to, l.to)))
                  a,
            ];
            if (keep.length == l.alternatives.length) return l;
            changed = true;
            return l.withAlternatives(keep);
          }(),
    ];
    return changed ? it.withLegs(legs) : it;
  }

  /// Rule 1: replace rides by walking where it's pointless or slower to ride.
  ///
  /// For every ride whose span (ride + walks around it) is at most
  /// [WalkPolicy.maxWalkKm] long, the street walk over that span is fetched
  /// (cached, at most [WalkPolicy.maxWalkRequests] per search, earliest
  /// itineraries first). Arrivals are compared from when you could start
  /// walking (for the first ride when you set off, [PlanTime.leaveFrom],
  /// else when the previous ride arrives), so waiting for the bus counts.
  /// Arriving by a time you choose when to leave, so there is no wait: the
  /// first ride's walk is compared from when the journey sets off. Rides are only replaced when the rest of
  /// the trip still connects; the original stays in [Itinerary.base].
  Future<List<Itinerary>> applyWalkRules(List<Itinerary> all, {PlanTime when = const PlanTime()}) async {
    final cache = walks;
    if (cache == null) return all;
    final leave = when.leaveFrom(_clock());
    final transit = all.where((it) => !it.walkOnly).toList()..sort(_byArrival);
    final tvs = [for (final it in transit) TripVariants(it, walks: cache, policy: policy, clock: _clock, when: when)];

    // Rides too short to show must be replaced: their walks come first.
    await cache.fetch([
      for (final tv in tvs)
        for (final s in tv.hiddenSlots)
          if (tv.walkIndex(s) != null) tv.slotSpan(s),
    ], max: policy.maxWalkRequests);
    await cache.fetch([
      for (final tv in tvs)
        for (var s = 0; s < tv.slotCount; s++)
          if (tv.walkIndex(s) != null) tv.slotSpan(s),
    ], max: policy.maxWalkRequests);
    for (final tv in tvs) {
      tv.restore(tv.choices); // recompose with the routes just fetched
    }

    for (final tv in tvs) {
      for (var s = 0; s < tv.slotCount; s++) {
        final wi = tv.walkIndex(s);
        if (wi == null || tv.isWalk(s, tv.choiceOf(s))) continue;
        final (from, to) = tv.slotSpan(s);
        final route = cache.lookup(from, to);
        if (route == null) continue; // unknown: keep the ride, never guess
        final start = s == 0 && !when.arriveBy ? leave : tv.spanStart(s);
        final walkArrival = start.add(route.duration);
        if (!policy.walkInsteadOfRide(
          rideDuration: tv.slotRide(s).duration,
          rideArrival: tv.spanEnd(s),
          walkArrival: walkArrival,
          walk: route.duration,
        )) {
          continue;
        }
        final before = tv.choices;
        if (!tv.choose(s, wi) || !tv.feasible) tv.restore(before);
      }
    }

    // Consecutive walked rides merge into one walk: fetch those routes too.
    await cache.fetch(tvs.expand((tv) => tv.missingWalks), max: policy.maxWalkRequests);
    final keep = <TripVariants>[];
    for (final tv in tvs) {
      tv.refresh();
      if (!tv.feasible || tv.missingWalks.isNotEmpty) tv.restore(tv.defaults);
      // A too-short ride that can't be walked (route unknown or too long) or
      // replaced by another ride: drop the whole itinerary.
      if (tv.hasHidden && (tv.impossible || !tv.feasible || tv.missingWalks.isNotEmpty)) continue;
      keep.add(tv);
    }
    return [
      for (final tv in keep) tv.current.walkSlots.isEmpty && !tv.hasHidden && !tv.ownStopMoved ? tv.base : tv.current,
      ...all.where((it) => it.walkOnly),
    ];
  }

  /// Dedupe identical trips, group by line sequence, rank and tag.
  ///
  /// Arriving by a time ([when]) the order is the mirror: the journey that
  /// lets you leave latest first, and "fastest" is the shortest one.
  ///
  /// [sureness] (how sure each bus is, 2 = live: on its way or waiting to
  /// leave) moves under "show more" journeys not all live with changes that
  /// don't pay next to another one listed ([_moreChangesThanLive]), then those not all live
  /// arriving far from the best arrival ([_farFromBestArrival]); without
  /// it, none.
  List<RouteGroup> group(
    Iterable<Itinerary> all, {
    PlanTime when = const PlanTime(),
    int Function(Leg ride)? sureness,
  }) {
    final order = when.arriveBy ? _byDeparture : _byArrival;
    final now = _clock().subtract(const Duration(minutes: 1));
    final unique = <String, Itinerary>{};
    for (var it in all) {
      // Whether it saves enough walking, changes too much next to a journey
      // all live or arrives too far from the best is worked out below, anew.
      if (it.hiddenBecause case LittleWalkSaved() || MoreChangesThanLive() || FarFromBestArrival()) it = it.unhidden();
      // You should have left already (unless it starts on the vehicle
      // you're already on). Its first bus still to come: listed as it is,
      // where it is (running, you may make it; it says you're late). Gone
      // by: on the next bus of that ride you can catch, the rest fitted
      // around it; left out when there is none.
      if (it.start.isBefore(now) && !(it.legs.firstOrNull?.onBoard ?? false) && !it.lateForFirstRide(_clock())) {
        final next = onNextBus(it, walks: walks, policy: policy, when: when, clock: _clock);
        if (next == null) continue;
        it = next;
      }
      // Same lines on the same vehicles = same trip, whatever the walking
      // around it. Walking the whole way is one option, whenever you leave.
      final key = it.walkOnly
          ? 'walk'
          : '${it.signature}|${it.transitLegs.map((l) => l.tripId ?? l.start.toIso8601String()).join(',')}';
      // The same journey shown and under "show more": keep the shown one.
      final prev = unique[key];
      final prevHidden = prev?.hiddenBecause != null, hidden = it.hiddenBecause != null;
      if (prev == null || (prevHidden && !hidden) || (prevHidden == hidden && _better(it, prev))) unique[key] = it;
    }

    // One row per way to go: a journey joins a row when it is
    // interchangeable with the row's first journey (each journey checked,
    // not only the first of its line), however sure its buses; journeys
    // under "show more" form their own rows. Walking the whole way is one
    // option. One missing a connection joins the row of its lines, never
    // ahead of one that works: those come first.
    final merged = <List<Itinerary>>[];
    // Judged after the dedupe: the version of a journey that is kept (shown
    // rather than under "show more", the one walking least) is judged.
    int working(Itinerary a, Itinerary b) =>
        a.missedConnection == b.missedConnection ? order(a, b) : (a.missedConnection ? 1 : -1);
    final kept = _sensible(_worthTaking(unique.values));
    final judged = sureness == null
        ? kept
        : _farFromBestArrival(_moreChangesThanLive(kept, sureness, when), sureness, when);
    for (final it in judged..sort(working)) {
      final same = it.walkOnly
          ? null
          : merged
                .where(
                  (m) =>
                      !m.first.walkOnly &&
                      (m.first.hiddenBecause == null) == (it.hiddenBecause == null) &&
                      _interchangeable(m.first, it),
                )
                .firstOrNull;
      if (same == null) {
        merged.add([it]);
      } else {
        same.add(it);
      }
    }
    // Every journey of a row stays in it: the row shows the first, the
    // others are buses to swipe to once opened and are followed live.
    final result = [
      for (final m in merged) RouteGroup(m.first.signature, m.first.walkOnly ? [m.first] : m),
    ];
    result.sort((a, b) => order(a.best, b.best));
    if (result.isEmpty) return result;

    // Tags describe the journeys listed normally that can be made.
    final shown = result.where((g) => g.hiddenBecause == null && !g.best.missedConnection).toList();
    // Leaving now or at a time, the fastest arrives first (the first one);
    // arriving by a time, it is the shortest.
    RouteGroup? fastestOf(List<RouteGroup> gs) =>
        !when.arriveBy || gs.isEmpty ? gs.firstOrNull : gs.reduce((a, b) => b.best.duration < a.best.duration ? b : a);
    fastestOf(shown)?.tags.add(RouteTag.fastest);
    final transit = shown.where((g) => !g.isWalk).toList();
    if (transit.isNotEmpty) {
      // Every route that has the fewest changes (or the least walking) says
      // so, when that's better than the fastest route: otherwise one route
      // with one bus would go untagged while another with two had the tag.
      final fastestTransit = fastestOf(transit)!;
      void tagMin(RouteTag tag, int Function(Itinerary) f) {
        final least = transit.map((g) => f(g.best)).reduce((a, b) => a < b ? a : b);
        if (least >= f(fastestTransit.best)) return;
        for (final g in transit) {
          if (f(g.best) == least) g.tags.add(tag);
        }
      }

      tagMin(RouteTag.fewestChanges, (it) => it.transfers);
      tagMin(RouteTag.leastWalking, (it) => it.walkMinutes);
    }

    // A row with no bus at or after the departure chosen: going that way
    // means leaving sooner (otherwise its row starts from a later bus).
    final chosen = when.time;
    if (chosen != null && !when.arriveBy) {
      for (final g in result) {
        if (g.best.start.isBefore(chosen.subtract(const Duration(minutes: 1)))) g.tags.add(RouteTag.leaveEarlier);
      }
    }

    // Order by arrival + the cost of changes (tags above stay on the
    // truly fastest / fewest-changes routes); arriving by a time, by
    // departure - the cost of changes, latest first.
    result.sort((a, b) {
      final c = when.arriveBy
          ? rank.scoreLeaving(b.best).compareTo(rank.scoreLeaving(a.best))
          : rank.score(a.best).compareTo(rank.score(b.best));
      return c != 0 ? c : order(a.best, b.best);
    });

    // Rule 2: walking the whole way, suggested first when about as fast.
    final walk = result.where((g) => g.isWalk).firstOrNull;
    if (walk != null &&
        policy.suggestWalking(
          walk: walk.best.duration,
          walkArrival: walk.best.end,
          bestTransitArrival: transit.firstOrNull?.best.end,
        )) {
      walk.tags.add(RouteTag.onFoot);
      result
        ..remove(walk)
        ..insert(0, walk);
    }

    // On board: staying on first (changes not worth it are under "show
    // more", see checkStayingOn).
    final stay = result.where((g) => g.hiddenBecause == null && staysOnBoard(g.best)).firstOrNull;
    if (stay != null) {
      stay.tags.add(RouteTag.stayOnBoard);
      result
        ..remove(stay)
        ..insert(0, stay);
    }
    return result;
  }

  /// The same way to go: as many rides, each boarded at the same stop
  /// (whatever the line, wherever it gets off: the next one is boarded at
  /// the same stop anyway, the last walks you on). So a row's lines are all
  /// caught at the same stops, e.g. the tram 3 and the 3L/19L from Bioparco
  /// (71849); the 60 and the 80 to Lgo Pugliese, from Nomentana/Regina
  /// Margherita and Dalmazia 285 m apart, are two rows. A ride the walking
  /// rules walk still counts (see [_rowRides]).
  bool _interchangeable(Itinerary a, Itinerary b) {
    final ra = _rowRides(a), rb = _rowRides(b);
    if (ra.isEmpty || ra.length != rb.length) return false;
    for (var i = 0; i < ra.length; i++) {
      if (!boardsAtSameStop(ra[i], rb[i])) return false;
    }
    return true;
  }

  /// The rides a journey's row is about: those it takes, and the planner's
  /// ones the walking rules walk instead (still a stretch you may ride:
  /// swiping offers that bus). "490, then on foot instead of the 90 from
  /// Porta Pia" is not the 89 straight to Nizza/Regina Margherita, though
  /// both board at C.so d'Italia/Po.
  static List<Leg> _rowRides(Itinerary it) {
    final base = it.base;
    final taken = it.transitLegs.toList();
    if (base == null || it.walkSlots.isEmpty) return taken;
    final planned = base.transitLegs.toList();
    if (taken.length != planned.length - it.walkSlots.length) return taken;
    return [for (var k = 0, u = 0; k < planned.length; k++) it.walkSlots.contains(k) ? planned[k] : taken[u++]];
  }

  static int _byArrival(Itinerary a, Itinerary b) {
    final c = a.end.compareTo(b.end);
    return c != 0 ? c : b.start.compareTo(a.start); // same arrival: leave later
  }

  /// Arriving by a time: leave latest first; same departure, arrive first.
  static int _byDeparture(Itinerary a, Itinerary b) {
    final c = b.start.compareTo(a.start);
    return c != 0 ? c : a.end.compareTo(b.end);
  }

  /// Between two versions of the same trip prefer less walking, then later departure.
  static bool _better(Itinerary a, Itinerary b) =>
      a.walkMinutes != b.walkMinutes ? a.walkMinutes < b.walkMinutes : a.start.isAfter(b.start);
}
