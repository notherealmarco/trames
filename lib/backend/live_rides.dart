import 'backend.dart';
import 'trip_variants.dart';
import 'walk_rules.dart';

/// What the live data says about one ride of a journey: when it really
/// leaves its boarding stop ([start]) and reaches the stop you get off at
/// ([end]); null = no better time than the planner's. Or that it can't be
/// caught any more ([gone]: its bus has passed the boarding stop, the trip
/// is cancelled or skips it).
class LiveRide {
  const LiveRide({this.start, this.end, this.gone = false, this.cancelled = false, this.certainty});
  final DateTime? start;
  final DateTime? end;

  /// How sure Tramite is of the trip (its colour); null when it doesn't say.
  final Certainty? certainty;

  /// Can't be caught: cancelled ([cancelled]: the trip, or its stop), or
  /// its bus has passed the stop.
  final bool gone;
  final bool cancelled;
}

/// Tramite's trip is another run than the planner's ride when their
/// timetable times at the boarding stop are this far apart.
const _sameRun = Duration(minutes: 3);

/// Which times a ride gets, from Tramite's view of its [trip] (null: not
/// followed, or not covered). At each of its two stops:
///  * Tramite has a live time: that one, whatever the planner says;
///  * only the planner has a live time: the planner's;
///  * neither: Tramite's inferred time (a known bus should run it) when
///    there is one, else the timetable.
/// A time more than 12 hours from the timetable is a feed error and is
/// not used. A stop the trip calls at twice (loop lines) is taken at the visit the
/// planner means, by its timetable time. Null when the planner's times
/// stand.
LiveRide? liveRideFor(Leg leg, TramiteTrip? trip) {
  if (trip == null || !leg.transit) return null;
  if (leg.onBoard) {
    // The bus you're on: nothing to catch, only when it gets you there
    // (looked for among the stops still ahead of the bus).
    final seq = trip.busSequence;
    final ahead = seq == null ? 0 : trip.stops.indexWhere((s) => s.sequence >= seq);
    final a = ahead < 0 ? null : trip.visit(leg.toStopId, leg.scheduledEnd, from: ahead, arrival: true);
    return a != null && trip.stops[a].realtime && trip.stops[a].plausible ? LiveRide(end: trip.stops[a].arrival) : null;
  }
  final b = trip.visit(leg.fromStopId, leg.scheduledStart);
  if (b == null) return null;
  final board = trip.stops[b];
  if (board.scheduledDeparture.difference(leg.scheduledStart).abs() > _sameRun) return null;
  if (trip.cancelled || board.cancelled) return const LiveRide(gone: true, cancelled: true);
  if (trip.passed(board)) return const LiveRide(gone: true);
  final a = trip.visit(leg.toStopId, leg.scheduledEnd, from: b + 1, arrival: true);
  final alight = a == null ? null : trip.stops[a];
  bool usable(TramiteTripStop s) => s.plausible && (s.realtime || (s.inferred && !leg.realtime));
  final start = usable(board) ? board.departure : null;
  final end = alight != null && usable(alight) ? alight.arrival : null;
  final certainty = trip.certainty;
  // No better times, but Tramite knows the trip should have left with no bus.
  if (start == null && end == null) return certainty == Certainty.noBus ? LiveRide(certainty: certainty) : null;
  return LiveRide(start: start, end: end, certainty: certainty);
}

/// Whether the first ride of [it] can't be caught any more.
bool firstRideGone(Itinerary it, LiveRide? Function(Leg ride) liveOf) {
  final first = it.transitLegs.firstOrNull;
  return first != null && (liveOf(first)?.gone ?? false);
}

/// [it] with its rides at their live times ([liveOf], see [liveRideFor]),
/// re-planned around them.
///
/// Each ride (and each alternative) moves to its live times, or back to the
/// planner's when there is none any more; the journey is recomposed (walks
/// re-timed, connections checked; see [TripVariants]). When a connection
/// breaks, or a ride is gone, the rides from there on try their other buses
/// (or walking, within [WalkPolicy.maxRideWalk]) and the feasible mix
/// arriving earliest wins; the rides before stay. With no feasible mix the journey keeps its buses and is
/// flagged [Itinerary.missedConnection].
///
///
/// With [earlier], a journey that works is still moved to an earlier bus
/// among a ride's alternatives (its line or another one doing the same
/// stretch) that can be caught: one running late, which the planner counts
/// as left, or one the planner passes over because leaving later gets you
/// there at the same time (it never returns that journey itself): the rides after it are chosen again for the
/// earliest arrival. It is taken when you arrive sooner, or no later while
/// leaving at most [WalkPolicy.earlierRideWait] before (that much more waiting on the
/// way rather than at the start), and never onto buses less sure than the
/// ones it has ([sureness]: higher is surer, e.g. live over estimated over
/// timetable). Not for a journey whose rides the user picked.
///
/// With [surest], a journey that works takes instead, ride by ride, the
/// surest bus among the alternatives: the mix whose least sure ride is the
/// surest, then with the surest rides overall, then arriving earliest.
/// Walking is not tried. Unchanged when no ride has a surer alternative.
///
/// Rides in [pinned] slots (picked by the user) are never changed: one that
/// is gone stays, its slot left out of the repair (the leg says it's gone).
/// Gone alternatives are dropped, except the rides [it] uses.
///
/// A timetable time standing in for a live bus of the same line at the same
/// stop ([standInFor]: its trip should have left with no bus on it) is not
/// offered ([Itinerary.hiddenRides], worked out again at every call, so it
/// comes back once it gets a bus, the live one goes, or the two drift apart
/// past [duplicateKeepWindow]). A ride in use that is one moves to that live
/// bus when the app picked it (on screen, the same bus turning live); one
/// the user swiped to ([pinned]) never moves: it stays, shown, until they
/// swipe away.
///
/// Returns [it] itself when nothing moves, no ride is gone, no alternative
/// is dropped and the hidden rides are the same.
Itinerary applyLiveTimes(
  Itinerary it,
  LiveRide? Function(Leg ride) liveOf, {
  WalkCache? walks,
  WalkPolicy policy = kWalkPolicy,
  DateTime Function()? clock,
  PlanTime when = const PlanTime(),
  int maxCombinations = 200,
  bool earlier = false,
  bool surest = false,
  int Function(Leg ride)? sureness,
  Set<int> pinned = const {},
}) {
  final base = it.base ?? it;
  var moved = false;
  // The rides in use stay among the variants even when gone.
  final inUse = {for (final l in it.transitLegs) rideKey(l)};
  var dropped = false;
  bool gone(Leg ride) => liveOf(ride)?.gone ?? false;
  Leg live(Leg l) {
    if (!l.transit) return l;
    final now = liveOf(l);
    final at = l.at(now?.start, now?.end);
    if (!identical(at, l)) moved = true;
    return at;
  }

  List<LegAlternative> stillThere(Leg l) {
    final out = <LegAlternative>[];
    for (final a in l.alternatives) {
      if (gone(a.ride) && !inUse.contains(rideKey(a.ride))) {
        dropped = true;
        continue;
      }
      out.add(LegAlternative([for (final x in a.legs) live(x)]));
    }
    return out;
  }

  final legs = [for (final l in base.legs) l.transit ? live(l).withAlternatives(stillThere(l)) : l];

  // Timetable times standing in for a live bus of the line at the same stop,
  // and that bus for each.
  Certainty sureOf(Leg r) => liveOf(r)?.certainty ?? (r.realtime ? Certainty.moving : Certainty.scheduled);
  String? lineAtStop(Leg r) => r.fromStopId == null ? null : '${r.routeShortName ?? r.mode}|${r.fromStopId}';
  final coverOf = <String, Leg>{};
  for (final l in legs) {
    if (!l.transit || l.onBoard) continue;
    final rides = [l, for (final a in l.alternatives) a.ride];
    for (final r in rides) {
      final hiddenBefore = it.hiddenRides;
      if (standInFor(r, rides,
              key: lineAtStop,
              time: (x) => x.start,
              certainty: sureOf,
              wasHidden: (x) => hiddenBefore.contains(rideKey(x)))
          case final c?) {
        coverOf[rideKey(r)] = c;
      }
    }
  }
  final usedKeys = {for (final l in it.transitLegs) rideKey(l)};
  bool sameSet(Set<String> a, Set<String> b) => a.length == b.length && a.containsAll(b);
  bool hiddenChanged() => !sameSet(coverOf.keys.toSet(), it.hiddenRides);
  bool usedHidden() => usedKeys.any(coverOf.containsKey);
  if (!moved && !dropped && !hiddenChanged() && !usedHidden() && !earlier && !surest && !it.transitLegs.any(gone)) {
    return it;
  }
  final liveBase = Itinerary(
      start: base.start, end: base.end, legs: legs, transfers: base.transfers, hiddenBecause: base.hiddenBecause);

  TripVariants variants() => TripVariants(liveBase,
      walks: walks,
      walkSlots: it.walkSlots,
      choices: it.rideChoices,
      policy: policy,
      clock: clock,
      when: when,
      alwaysOffer: inUse,
      hide: coverOf.keys.toSet());
  var tv = variants();

  int rideCount(int slot) => tv.variantCount(slot) - (tv.walkIndex(slot) == null ? 0 : 1);
  int? variantOf(int slot, Leg ride) {
    for (var v = 0; v < rideCount(slot); v++) {
      if (tv.rideOf(slot, v).tripId == ride.tripId && tv.rideOf(slot, v).planned == ride.planned) return v;
    }
    return null;
  }

  // Which buses a ride can swap to changes with the live times (a late one
  // can be caught again, another has left): keep the rides [it] uses, not
  // their positions among the variants. A ride in use that stands in for a
  // live bus takes that bus, unless the user swiped to it (it stays) or that
  // bus isn't offered (you can't catch it): then the ride stays, shown.
  final used = it.transitLegs.toList();
  if ((it.base != null || usedHidden()) && used.length == tv.slotCount - it.walkSlots.length) {
    List<int> mapChoices() {
      final choice = tv.choices;
      var u = 0;
      for (var s = 0; s < tv.slotCount; s++) {
        // Walked: walking, wherever it now stands among the variants.
        if (it.walkSlots.contains(s)) {
          choice[s] = tv.walkIndex(s) ?? choice[s];
          continue;
        }
        final ride = used[u++];
        final cover = coverOf[rideKey(ride)];
        if (cover != null && (pinned.contains(s) || variantOf(s, cover) == null)) coverOf.remove(rideKey(ride));
        if (variantOf(s, coverOf[rideKey(ride)] ?? ride) case final v?) choice[s] = v;
      }
      return choice;
    }

    var choice = mapChoices();
    if (!sameSet(coverOf.keys.toSet(), tv.hide)) {
      tv = variants(); // a ride in use stays shown after all
      choice = mapChoices();
    }
    tv.restore(choice);
  }

  /// The ride [slot] uses now, or null when it is walked.
  Leg? chosen(int slot) {
    final c = tv.choiceOf(slot);
    if (tv.isWalk(slot, c)) return null;
    return rideCount(slot) == 0 ? tv.slotRide(slot) : tv.rideOf(slot, c);
  }

  /// What the rules may switch to: what the journey has now always; never
  /// a bus before the time you chose to leave (only you pick that, by
  /// swiping); walking only within the walk the user accepts
  /// ([WalkPolicy.maxRideWalk]); a walk the journey already had stays.
  final had = tv.choices;
  bool allowed(int slot, int variant) {
    if (variant == had[slot]) return true;
    if (pinned.contains(slot)) return false;
    if (tv.beforeLeave(slot, variant)) return false;
    if (!tv.isWalk(slot, variant) || it.walkSlots.contains(slot)) return true;
    final cap = policy.maxRideWalk;
    return cap == null || tv.walkDurationOf(slot) <= cap;
  }

  // A pinned ride that is gone is the user's call: not repaired.
  List<int> goneSlots() => [
        for (var s = 0; s < tv.slotCount; s++)
          if (!pinned.contains(s))
            if (chosen(s) case final ride? when gone(ride)) s,
      ];
  bool ok() => tv.feasible && goneSlots().isEmpty;
  if (!moved && !hiddenChanged() && !usedHidden() && !it.transitLegs.any(gone) && !ok()) return it; // nothing live to re-plan around
  /// How sure the rides in use are: the least sure one, then all together
  /// (a walked ride is as sure as it gets).
  const top = 1 << 20;
  (int, int) score() {
    var least = top, sum = 0;
    for (var s = 0; s < tv.slotCount; s++) {
      final ride = chosen(s);
      final v = ride == null ? top : (sureness?.call(ride) ?? 0);
      if (v < least) least = v;
      sum += ride == null ? 0 : v;
    }
    return (least, sum);
  }

  bool surer((int, int) a, (int, int) b) => a.$1 > b.$1 || (a.$1 == b.$1 && a.$2 > b.$2);

  /// Tries every mix of [options] (per slot, the variants to try) and
  /// keeps the best working one by [better]; false when none works.
  bool pick(List<List<int>> options, bool Function(Itinerary now, Itinerary? best) better) {
    final start = tv.choices;
    List<int>? best;
    Itinerary? bestIt;
    var tried = 0;
    void go(int s, List<int> choice) {
      if (tried >= maxCombinations) return;
      if (s == tv.slotCount) {
        tried++;
        tv.restore(choice);
        if (ok() && better(tv.current, bestIt)) {
          best = List.of(choice);
          bestIt = tv.current;
        }
        return;
      }
      for (final v in options[s]) {
        go(s + 1, List.of(choice)..[s] = v);
      }
    }

    go(0, start);
    tv.restore(best ?? start);
    return best != null;
  }

  // The journey works. Its surest buses, when asked for.
  void takeSurest() {
    final sure = sureness;
    if (sure == null) return;
    final options = [
      for (var s = 0; s < tv.slotCount; s++)
        [
          tv.choiceOf(s),
          if (chosen(s) case final ride? when !ride.onBoard)
            for (var v = 0; v < rideCount(s); v++)
              if (v != tv.choiceOf(s) && allowed(s, v) && sure(tv.rideOf(s, v)) > sure(ride)) v,
        ],
    ];
    if (options.every((o) => o.length == 1)) return;
    (int, int)? bestScore;
    pick(options, (now, best) {
      final sc = score();
      final wins = best == null ||
          surer(sc, bestScore!) ||
          (sc == bestScore && (now.end.isBefore(best.end) || (now.end == best.end && now.start.isAfter(best.start))));
      if (wins) bestScore = sc;
      return wins;
    });
  }

  // An earlier bus at the first ride that has one; the rides after it take
  // whichever variant arrives first. Never onto less sure buses.
  void takeEarlier() {
    final was = tv.current;
    final wasScore = score();
    for (var s = 0; s < tv.slotCount; s++) {
      final ride = chosen(s);
      if (ride == null || ride.onBoard) continue;
      final sooner = [
        for (var v = 0; v < rideCount(s); v++)
          if (tv.rideOf(s, v).start.isBefore(ride.start) && allowed(s, v)) v,
      ];
      if (sooner.isEmpty) continue;
      final options = [
        for (var k = 0; k < tv.slotCount; k++)
          k < s
              ? [tv.choiceOf(k)]
              : k == s
                  ? sooner
                  : [for (var v = 0; v < tv.variantCount(k); v++) if (allowed(k, v)) v],
      ];
      (int, int)? bestScore;
      final found = pick(options, (now, best) {
        final sc = score();
        if (surer(wasScore, sc)) return false;
        final worth = now.end.isBefore(was.end) ||
            (!now.end.isAfter(was.end) && was.start.difference(now.start) <= policy.earlierRideWait);
        if (!worth) return false;
        final wins = best == null ||
            now.end.isBefore(best.end) ||
            (now.end == best.end &&
                (surer(sc, bestScore!) || (sc == bestScore && now.start.isBefore(best.start))));
        if (wins) bestScore = sc;
        return wins;
      });
      if (found) return;
    }
  }

  if (ok()) {
    if (surest) takeSurest();
    if (earlier) takeEarlier();
    return !moved && !dropped && !hiddenChanged() && _sameChoices(tv.current, it) ? it : tv.current;
  }

  // Repair: a gone ride and the rides after it, and the rides after one
  // that runs late, try their variants; a ride that runs early may have
  // left before you get there, so it tries its own too. Earlier ones stay.
  final start = tv.choices;
  var first = tv.slotCount;
  for (final s in goneSlots()) {
    if (s < first) first = s;
  }
  for (var s = 0; s < tv.slotCount; s++) {
    final ride = tv.slotRide(s);
    if (ride.start == ride.planned && ride.end == ride.plannedArrival) continue;
    final from = ride.start.isBefore(ride.planned) ? s : s + 1;
    if (from < first) first = from;
  }
  if (first == tv.slotCount) first = 0;
  final free = [for (var s = first; s < tv.slotCount; s++) s];
  List<int>? best;
  DateTime? bestEnd;
  var bestChanges = 0;
  var tried = 0;
  void search(int k, List<int> choice) {
    if (tried >= maxCombinations) return;
    if (k == free.length) {
      tried++;
      tv.restore(choice);
      if (!ok()) return;
      final end = tv.current.end;
      final changes = [for (final s in free) if (choice[s] != start[s]) s].length;
      if (bestEnd == null || end.isBefore(bestEnd!) || (end == bestEnd && changes < bestChanges)) {
        best = List.of(choice);
        bestEnd = end;
        bestChanges = changes;
      }
      return;
    }
    final s = free[k];
    for (var v = 0; v < tv.variantCount(s); v++) {
      if (allowed(s, v)) search(k + 1, List.of(choice)..[s] = v);
    }
  }

  search(0, start);
  if (best != null) {
    tv.restore(best!);
    return tv.current;
  }
  tv.restore(start);
  return tv.current.withMissedConnection();
}

bool _sameChoices(Itinerary a, Itinerary b) =>
    a.transitLegs.map((l) => l.tripId).join(',') == b.transitLegs.map((l) => l.tripId).join(',') &&
    a.walkSlots.length == b.walkSlots.length &&
    a.walkSlots.containsAll(b.walkSlots);

/// The journeys to list for [planned] (the planner's) at their live times:
///  * each on an earlier bus when that pays ([applyLiveTimes] `earlier`),
///    unless another journey leaves no sooner and arrives before it: then
///    leaving earlier is pointless and the planner's stands;
///  * and each on its surest buses (`surest`), when those are other buses.
/// Journeys whose first ride has gone are left out. The same journey may
/// come out twice: grouping dedupes.
List<Itinerary> liveJourneys(
  List<Itinerary> planned,
  LiveRide? Function(Leg ride) liveOf, {
  WalkCache? walks,
  WalkPolicy policy = kWalkPolicy,
  DateTime Function()? clock,
  PlanTime when = const PlanTime(),
  int Function(Leg ride)? sureness,
}) {
  Itinerary at(Itinerary it, {bool earlier = false, bool surest = false}) => applyLiveTimes(it, liveOf,
      walks: walks, policy: policy, clock: clock, when: when, earlier: earlier, surest: surest, sureness: sureness);
  bool listed(Itinerary it) => !firstRideGone(it, liveOf);
  final plain = [for (final it in planned) at(it)];
  bool beaten(Itinerary it, int by) {
    for (var i = 0; i < plain.length; i++) {
      final x = plain[i];
      if (i == by || x.missedConnection || !listed(x)) continue;
      if (!x.start.isBefore(it.start) && x.end.isBefore(it.end)) return true;
    }
    return false;
  }

  final out = <Itinerary>[];
  for (final (i, it) in planned.indexed) {
    final sooner = at(it, earlier: true);
    final first = _sameChoices(sooner, plain[i]) || beaten(sooner, i) ? plain[i] : sooner;
    if (listed(first)) out.add(first);
    final sure = at(it, surest: true);
    if (!_sameChoices(sure, plain[i]) && listed(sure)) out.add(sure);
  }
  return out;
}

/// [it] opened for swiping ([openJourney], with [others]' buses and
/// [extra]) and at once at the live times ([applyLiveTimes], keeping the
/// [pinned] slots): the swipe's order is the buses' live order from the
/// start. Opened at the planner's times, the first live update reordered
/// them under your finger (the 490 swiped to from the 495 came back first:
/// it leaves first, live), and swiping on went back to the 495.
TripVariants openJourneyLive(
  Itinerary it,
  Iterable<Itinerary> others,
  LiveRide? Function(Leg ride) liveOf, {
  Map<int, List<Leg>> extra = const {},
  WalkCache? walks,
  WalkPolicy policy = kWalkPolicy,
  PlanTime when = const PlanTime(),
  DateTime Function()? clock,
  Set<int> pinned = const {},
}) {
  final v = openJourney(it, others, extra: extra, walks: walks, policy: policy, when: when, clock: clock);
  final now = applyLiveTimes(v.current, liveOf, walks: walks, policy: policy, when: when, clock: clock, pinned: pinned);
  return identical(now, v.current) ? v : variantsFor(now, walks: walks, policy: policy, when: when, clock: clock);
}
