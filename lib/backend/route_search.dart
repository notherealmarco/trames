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

  /// Under "show more": staying on one of its buses takes you there about
  /// as soon (see [Itinerary.hiddenBecause]).
  StayOnReason? get hiddenBecause => best.hiddenBecause;
}

class RouteSearch {
  RouteSearch(
    this.planner, {
    this.profiles = kDefaultProfiles,
    this.maxPerGroup = 4,
    this.walks,
    this.policy = kWalkPolicy,
    this.rank = kRankPolicy,
    this.stayOn = kStayOnPolicy,
    this.trips,
    DateTime Function()? clock,
  }) : _clock = clock ?? DateTime.now;

  final TripPlanner planner;
  final List<PlanProfile> profiles;
  final int maxPerGroup;

  /// Walking routes; without them no ride is replaced by walking.
  final WalkCache? walks;
  final WalkPolicy policy;
  final RankPolicy rank;

  /// When getting off a vehicle you ride is worth it (rule 2, see
  /// [checkStayingOn]).
  final StayOnPolicy stayOn;

  /// Where runs go, for rule 2; without it nothing is put under "show more".
  final TripDetails? trips;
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
    final batches = await Future.wait(profiles.map((pr) async {
      try {
        return await onBoard.planOnBoard(trip, to, options: pr.options);
      } catch (e) {
        firstError ??= e;
        return <Itinerary>[];
      }
    }));
    final stayIt = await stay;
    if (batches.every((b) => b.isEmpty) && stayIt == null && firstError != null) throw firstError!;
    return _finish([...batches.expand((b) => b), ?stayIt], to, toName, riding: trip);
  }

  /// Journeys from [from] to [to] ([toName] names the last walk).
  /// [when] is when the journey is planned for (leave now by default).
  Future<List<RouteGroup>> search(LatLng from, LatLng to, {String toName = '', PlanTime when = const PlanTime()}) async {
    Object? firstError;
    final batches = await Future.wait(profiles.map((p) async {
      try {
        return await planner.plan(from, to, options: p.options.copyWith(time: when.time, arriveBy: when.arriveBy));
      } catch (e) {
        firstError ??= e;
        return <Itinerary>[];
      }
    }));
    if (batches.every((b) => b.isEmpty) && firstError != null) throw firstError!;
    return _finish(batches.expand((b) => b).toList(), to, toName, when: when);
  }

  /// Rule 1 on the alternatives, then the walking rule, then rule 2 on the
  /// journeys as they will be shown (buses replaced by a walk are not
  /// judged), then grouping.
  Future<List<RouteGroup>> _finish(List<Itinerary> raw, LatLng to, String toName,
      {OnBoardTrip? riding, PlanTime when = const PlanTime()}) async {
    raw = mergeSameJourneys(raw);
    final rides = [for (final it in raw) ...it.transitLegs];
    var all = [
      for (final it in raw) ...[
        trimAlternatives(it, rides: rides),
        // The same rules for their other rides as for every journey.
        for (final split in splitFarAlternatives(it, when: when)) trimAlternatives(split, rides: rides),
      ],
    ];
    final cache = walks, details = trips;
    if (cache != null) all = await applyWalkRules(all, when: when);
    if (cache != null && details != null) {
      all = await checkStayingOn(
        all,
        riding: riding,
        to: to,
        toName: toName,
        runOf: details.trip,
        walks: cache,
        policy: stayOn,
        maxWalk: policy.maxStayOnWalk,
        walkSpeed: walkingSpeedKmh / 3.6,
      );
    }
    return group(all, when: when);
  }

  /// Keeps only alternatives that board and get off near the planned ride's
  /// stops ([WalkPolicy.maxAlternativeStopDistanceMeters]): a change stays
  /// where it is, and you board where the journey says (those boarding
  /// elsewhere become journeys, see [splitFarAlternatives]). On the last
  /// ride where you get off doesn't matter: the planner picks, per bus, the
  /// stop that gets you there first and walks you on (the later 60s to the
  /// Lgo Pugliese terminus, 543 m from home instead of 886 m). Those the
  /// planner says have left stay: a bus running late may still be caught,
  /// and only its live time tells (see [applyLiveTimes]; [TripVariants]
  /// offers a ride only while it can be reached).
  ///
  /// Alternatives [trimAlternatives] leaves out because they board too far
  /// from the ride's stop (e.g. the 88 from Verano for the 19L from Reti,
  /// 354 m apart) are other ways to go, not mistakes: never thrown away,
  /// they become journeys of their own. Per ride, those boarding near each
  /// other make one journey: the ride swapped for one of them (the rest of
  /// the trip as planned), the others its alternatives to swipe to. Its
  /// ride is the one arriving first, then leaving latest, among those you
  /// don't have to leave before [when]'s time for (any, when none is).
  /// Those alighting far, at a change, are still left out for now.
  List<Itinerary> splitFarAlternatives(Itinerary it, {PlanTime when = const PlanTime()}) {
    final max = policy.maxAlternativeStopDistanceMeters;
    bool near(LatLng a, LatLng b) => distanceMeters(a, b) <= max;
    final now = _clock(), leave = when.leaveFrom(now);
    final out = <Itinerary>[];
    for (final (i, l) in it.legs.indexed) {
      if (!l.transit || l.onBoard) continue;
      final far = [
        for (final a in l.alternatives)
          if (!near(a.ride.from, l.from) && (_lastRide(it, i) || near(a.ride.to, l.to)) && a.reachableFrom(now)) a,
      ];
      // Boarding near each other: one journey.
      final clusters = <List<LegAlternative>>[];
      for (final a in far) {
        final c = clusters.where((c) => near(c.first.ride.from, a.ride.from)).firstOrNull;
        if (c == null) {
          clusters.add([a]);
        } else {
          c.add(a);
        }
      }
      // The span the alternatives replace: the ride and the walks around it.
      final start = i > 0 && !it.legs[i - 1].transit ? i - 1 : i;
      final end = i + 1 < it.legs.length && !it.legs[i + 1].transit ? i + 1 : i;
      for (final c in clusters) {
        final onTime = c.where((a) => a.reachableFrom(leave)).toList();
        // With a ride after it they all arrive with that ride: the latest
        // to leave wins. Replacing the last ride, the first to arrive.
        DateTime arrives(LegAlternative a) => end + 1 < it.legs.length ? it.end : a.legs.last.end;
        final pick = (onTime.isEmpty ? c : onTime).reduce((a, b) {
          final x = arrives(a).compareTo(arrives(b));
          if (x != 0) return x < 0 ? a : b;
          return a.legs.first.start.isBefore(b.legs.first.start) ? b : a;
        });
        final others = [for (final a in c) if (!identical(a, pick)) a];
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
        : it.transitLegs.map((l) => '${l.tripId ?? l.routeShortName}@${l.start}|${l.fromStopId ?? l.fromName}|${l.toStopId ?? l.toName}').join(',');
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
              final more = [for (final a in other.alternatives) if (seen.add(altKey(a))) a];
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
            final stayOnWorks = prev != null &&
                rides.any((d) => line(d) == line(prev) && near(d.from, prev.from) && near(d.to, l.to));
            final keep = [
              for (final a in l.alternatives)
                if (!(stayOnWorks && a.line == line(prev)) &&
                    near(a.ride.from, l.from) &&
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
  /// [sectionOf] puts each journey in its list section (e.g. live or
  /// scheduled, by how sure its buses' times are): a row only holds
  /// journeys of one section, so every option you swipe to belongs where
  /// the row is.
  ///
  /// Arriving by a time ([when]) the order is the mirror: the journey that
  /// lets you leave latest first, and "fastest" is the shortest one.
  List<RouteGroup> group(Iterable<Itinerary> all,
      {String Function(Itinerary)? sectionOf, PlanTime when = const PlanTime()}) {
    final order = when.arriveBy ? _byDeparture : _byArrival;
    final now = _clock().subtract(const Duration(minutes: 1));
    final unique = <String, Itinerary>{};
    for (var it in all) {
      // Its first ride has left: gone (unless it starts on the vehicle
      // you're already on). Still to leave, but you can't be at its stop in
      // time: listed as a missed connection, its next bus a swipe away.
      if (it.start.isBefore(now) && !(it.legs.firstOrNull?.onBoard ?? false)) {
        if (!it.lateForFirstRide(_clock())) continue;
        it = it.withMissedConnection();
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

    // Journeys under "show more" form their own groups.
    final groups = <String, List<Itinerary>>{};
    for (final it in unique.values) {
      final section = sectionOf?.call(it) ?? '';
      (groups['$section|${it.hiddenBecause == null ? '' : 'hidden:'}${it.signature}'] ??= []).add(it);
    }
    // Routes that differ only by which interchangeable line they take (60 ›
    // 19BUS and 60 › 3BUS, when the 3BUS is an alternative of the 19BUS) show
    // the same split pill: one route, its earliest departure first.
    final merged = <List<Itinerary>>[];
    for (final g in groups.values.map((v) => v..sort(order)).toList()..sort((a, b) => order(a.first, b.first))) {
      final same = g.first.walkOnly
          ? null
          : merged
              .where((m) =>
                  (m.first.hiddenBecause == null) == (g.first.hiddenBecause == null) &&
                  sectionOf?.call(m.first) == sectionOf?.call(g.first) &&
                  _interchangeable(m.first, g.first))
              .firstOrNull;
      if (same == null) {
        merged.add(g);
      } else {
        same
          ..addAll(g)
          ..sort(order);
      }
    }
    final result = [
      for (final m in merged) RouteGroup(m.first.signature, m.take(m.first.walkOnly ? 1 : maxPerGroup).toList()),
    ]..sort((a, b) => order(a.best, b.best));
    if (result.isEmpty) return result;

    // Tags describe the journeys listed normally that can be made.
    final shown = result.where((g) => g.hiddenBecause == null && !g.best.missedConnection).toList();
    // Leaving now or at a time, the fastest arrives first (the first one);
    // arriving by a time, it is the shortest.
    RouteGroup? fastestOf(List<RouteGroup> gs) => !when.arriveBy || gs.isEmpty
        ? gs.firstOrNull
        : gs.reduce((a, b) => b.best.duration < a.best.duration ? b : a);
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

  /// Same rides leg by leg, up to interchangeable lines: boarding and getting
  /// off near the same stops, with a line in common among each leg's line
  /// and its alternatives.
  bool _interchangeable(Itinerary a, Itinerary b) {
    final ra = a.transitLegs.toList(), rb = b.transitLegs.toList();
    if (ra.isEmpty || ra.length != rb.length) return false;
    final max = policy.maxAlternativeStopDistanceMeters;
    Set<String> lines(Leg l) => {l.routeShortName ?? l.mode, for (final x in l.alternatives) x.line};
    for (var i = 0; i < ra.length; i++) {
      // The last ride may get off anywhere: each walks you on to the
      // destination (as its alternatives may, see [trimAlternatives]).
      final last = i == ra.length - 1;
      if (distanceMeters(ra[i].from, rb[i].from) > max || (!last && distanceMeters(ra[i].to, rb[i].to) > max)) return false;
      if (lines(ra[i]).intersection(lines(rb[i])).isEmpty) return false;
    }
    return true;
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
