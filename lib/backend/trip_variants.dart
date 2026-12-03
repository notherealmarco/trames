import 'package:maplibre_gl/maplibre_gl.dart';

import 'backend.dart';
import 'walk_rules.dart';

/// Lets the user swap individual rides of an itinerary for one of their
/// alternatives, or for walking, and keeps the rest of the trip consistent.
///
/// Every transit leg of the base itinerary is a *slot*. A slot's *span* is the
/// ride plus the walks right before and after it. Its ride variants are the
/// original span and the span's [Leg.alternatives] (each `[walk, ride,
/// walk]`), by departure, the original chosen by default; last, when the
/// span is short enough, comes *walking*: one walk from where the span
/// starts to where it ends.
///
/// Rides of [WalkPolicy.hideRidesUpTo] or less are never offered. A slot whose
/// own ride is that short starts on walking (or its first other ride); with
/// neither, the itinerary is [impossible].
///
/// Composing a trip replaces each slot's span with its chosen variant:
///  * consecutive walked slots become a single walk (one street route from
///    the first span's start to the last span's end, not the pieces glued);
///  * a walk next to a walked slot is absorbed by it (the walk covers it);
///  * picking a ride again brings back that ride's own walks.
/// Walks are then re-timed around the rides: walks before the first ride end
/// when it leaves, every other walk starts when the previous ride arrives.
///
/// Alternatives and walks are computed against the *original* neighbours, so
/// mixing two swapped slots can break a connection. [choose] detects that and
/// resets the other slots to the original ride, which always fits.
///
/// Walk routes come from [walks]; routes not fetched yet are estimated and
/// listed in [missingWalks] so the caller can fetch them and [refresh].
/// A ride's identity across live updates: its trip and timetable time.
String rideKey(Leg ride) => '${ride.tripId}@${ride.planned.toIso8601String()}';

/// [t]'s minute (as shown, "11:56"), as a number to compare.
int _minute(DateTime t) => t.millisecondsSinceEpoch ~/ 60000;

class TripVariants {
  TripVariants(
    this.base, {
    this.walks,
    Set<int> walkSlots = const {},
    List<int>? choices,
    this.policy = kWalkPolicy,
    DateTime Function()? clock,
    this.when = const PlanTime(),
    Set<String> alwaysOffer = const {},
    this.hide = const {},
  }) : _clock = clock ?? DateTime.now {
    // Rides to swap to: any you can still catch from now. Planning for
    // later, those before the time chosen are offered too (you choose to
    // leave sooner) but never picked for you (see [beforeLeave]).
    final now = _clock();
    _leave = when.leaveFrom(now);
    for (var i = 0; i < base.legs.length; i++) {
      final leg = base.legs[i];
      if (!leg.transit) continue;
      final start = i > 0 && !base.legs[i - 1].transit ? i - 1 : i;
      final end = i + 1 < base.legs.length && !base.legs[i + 1].transit ? i + 1 : i;
      final from = base.legs[start].from, to = base.legs[end].to;
      // The ride you're on can't be swapped, walked or hidden.
      final pinned = leg.onBoard;
      // A ride this short is walked instead, unless walking the ride itself
      // (from its stop to where it gets off) is longer than the walking
      // setting accepts: then it can't really be that short (broken
      // times), and stays.
      final cap = policy.maxRideWalk;
      final longWalk = cap != null && _estimate(leg.from, leg.to).$1 > cap;
      bool keep(Leg ride) => pinned || longWalk || ride.duration > policy.hideRidesUpTo;
      // A ride in use ([alwaysOffer]) is offered whatever the filters: gone,
      // can't be made any more, or too short at its live times (the 83 at
      // Conca d'Oro, 2 min by the timetable, 48 s live). Only [hide] takes
      // it out, for the live bus it stands in for (see applyLiveTimes).
      bool inUse(Leg ride) => alwaysOffer.contains(rideKey(ride));
      String bus(Leg ride) => ride.tripId ?? '${ride.routeShortName ?? ride.mode}@${ride.start}';
      // One entry per bus: the planner may list the same bus getting off at
      // different stops (see [_whereToGetOff]); the journey's own bus may
      // be among them.
      final ownBus = bus(leg);
      final versions = <String, List<List<Leg>>>{};
      if ((keep(leg) || inUse(leg)) && !hide.contains(rideKey(leg))) versions[ownBus] = [base.legs.sublist(start, end + 1)];
      for (final alt in leg.alternatives) {
        if (pinned || hide.contains(rideKey(alt.ride))) continue;
        if (!inUse(alt.ride) && (!keep(alt.ride) || !alt.reachableFrom(now))) continue;
        final b = bus(alt.ride);
        if (b == ownBus && !keep(leg) && !inUse(alt.ride)) continue; // a hidden ride's bus isn't offered
        (versions[b] ??= []).add(alt.legs);
      }
      final picked = {for (final e in versions.entries) e.key: e.value.reduce(_whereToGetOff)};
      final own = picked[ownBus];
      if (own != null && !identical(own, versions[ownBus]!.first)) _ownStopMoved = true;
      final rides = picked.values.toList();
      // By departure, to the minute shown: swiping left is sooner, right
      // later. Buses shown at the same minute keep the planner's order, so
      // a forecast moving by a few seconds doesn't swap them under your
      // finger. Walking stays last.
      int departs(List<Leg> v) => _minute(v.firstWhere((l) => l.transit).start);
      final order = [for (var k = 0; k < rides.length; k++) k]
        ..sort((a, b) {
          final c = departs(rides[a]).compareTo(departs(rides[b]));
          return c != 0 ? c : a.compareTo(b);
        });
      final sorted = [for (final k in order) rides[k]];
      _slots.add(_Slot(
        start,
        end,
        sorted,
        own: own == null ? null : sorted.indexOf(own),
        walkable: !pinned && walks != null && distanceMeters(from, to) / 1000 <= policy.maxWalkKm,
        hidden: !keep(leg),
      ));
    }
    // Default per slot: the original ride; for a hidden one walking, else
    // the first other ride you don't have to leave sooner for.
    defaults = [
      for (var s = 0; s < _slots.length; s++)
        _slots[s].hidden && _slots[s].walkable ? _slots[s].variants.length : _slots[s].own ?? _firstOnTime(s),
    ];
    impossible = _slots.any((s) => s.variants.isEmpty && !s.walkable);
    _choice = [
      for (var s = 0; s < _slots.length; s++)
        walkSlots.contains(s) && _slots[s].walkable ? _slots[s].variants.length : defaults[s],
    ];
    // Given choices (e.g. a route re-planned around a late bus) win when
    // they still fit.
    if (choices != null &&
        choices.length == _slots.length &&
        [for (var s = 0; s < _slots.length; s++) choices[s] >= 0 && choices[s] < variantCount(s)].every((ok) => ok)) {
      final fallback = _choice;
      _choice = List.of(choices);
      if (!_compose()) _choice = fallback;
    }
    if (!_compose()) {
      _choice = List.of(defaults);
      if (!_compose()) {
        // A hidden ride's walk doesn't fit: try its first other ride.
        for (var s = 0; s < _slots.length; s++) {
          if (_slots[s].hidden && _slots[s].variants.isNotEmpty) _choice[s] = _firstOnTime(s);
        }
        _compose();
      }
    }
  }

  /// Default choice per slot (the original ride, or walking / another ride
  /// for a hidden one).
  late final List<int> defaults;

  /// A hidden ride with neither walking nor another ride to replace it.
  late final bool impossible;

  /// Whether a ride of the journey itself gets off elsewhere than the
  /// planner said (the same bus, see [_whereToGetOff]): [current] then
  /// differs from [base] even with nothing swapped.
  bool get ownStopMoved => _ownStopMoved;
  var _ownStopMoved = false;

  /// Whether any original ride is hidden (too short to offer).
  bool get hasHidden => _slots.any((s) => s.hidden);

  /// Slots whose original ride is hidden.
  Iterable<int> get hiddenSlots => [for (var s = 0; s < _slots.length; s++) if (_slots[s].hidden) s];

  final Itinerary base;

  /// Rides (by [rideKey]) not offered: timetable times standing in for a
  /// live bus of the same line at the same stop (see [duplicateWindow]).
  /// They stay in [base], so they come back once they stop standing in.
  final Set<String> hide;
  final WalkCache? walks;
  final WalkPolicy policy;
  final DateTime Function() _clock;

  /// When the journey is planned for: walks and rides start no sooner than
  /// you set off ([PlanTime.leaveFrom]); arriving by a time, walking the
  /// whole way arrives when the planned journey does.
  final PlanTime when;
  late final DateTime _leave;

  /// Whether ride [variant] of [slot] means leaving before the time chosen
  /// (only planning for later): offered to swipe to, never picked for you.
  bool beforeLeave(int slot, int variant) =>
      !isWalk(slot, variant) && !LegAlternative(_slots[slot].variants[variant]).reachableFrom(_leave);

  /// The same bus, getting off at two different stops ([a] and [b], each
  /// `[walk, ride, walk]`): get off at the earlier one and walk on only
  /// when the walking rule says so for the stretch ridden in between
  /// ([WalkPolicy.walkInsteadOfRide], so "I like walking" decides: e.g.
  /// a 13-min walk from Nomentana/Sannazzaro, 2 min sooner than riding on
  /// to Romagnoli/Talenti and walking 9, is too long a walk unless you like
  /// walking a lot). Otherwise ride on to where there is less to walk.
  List<Leg> _whereToGetOff(List<Leg> a, List<Leg> b) {
    Leg ride(List<Leg> v) => v.firstWhere((l) => l.transit);
    final ra = ride(a), rb = ride(b);
    if (ra.end == rb.end) return a;
    final (early, late) = ra.end.isBefore(rb.end) ? (a, b) : (b, a);
    final off = ride(early);
    final walkOn = early.skipWhile((l) => !identical(l, off)).skip(1).fold(Duration.zero, (d, l) => d + l.duration);
    return policy.walkInsteadOfRide(
      rideDuration: ride(late).end.difference(off.end),
      rideArrival: late.last.end,
      walkArrival: early.last.end,
      walk: walkOn,
    )
        ? early
        : late;
  }

  int _firstOnTime(int slot) {
    final n = _slots[slot].variants.length;
    for (var v = 0; v < n; v++) {
      if (!beforeLeave(slot, v)) return v;
    }
    return 0;
  }

  final _slots = <_Slot>[];
  late List<int> _choice;
  late Itinerary _current;
  late List<int?> _slotOfLeg;
  var _feasible = true;
  final _missing = <String, (LatLng, LatLng)>{};

  Itinerary get current => _current;
  bool get feasible => _feasible;
  int get slotCount => _slots.length;
  int variantCount(int slot) => _slots[slot].variants.length + (_slots[slot].walkable ? 1 : 0);
  int choiceOf(int slot) => _choice[slot];

  /// Index of the walking variant of [slot], or null when it can't be walked.
  int? walkIndex(int slot) => _slots[slot].walkable ? _slots[slot].variants.length : null;
  bool isWalk(int slot, int variant) => variant == walkIndex(slot);

  /// Walk routes used in [current] that aren't fetched yet (estimated).
  Iterable<(LatLng, LatLng)> get missingWalks => _missing.values;

  /// Where walking [slot] would start and end (for fetching its route).
  (LatLng, LatLng) slotSpan(int slot) => (base.legs[_slots[slot].start].from, base.legs[_slots[slot].end].to);

  /// The original ride of [slot] and when its span starts / ends.
  Leg slotRide(int slot) => base.legs[_slots[slot].start].transit
      ? base.legs[_slots[slot].start]
      : base.legs[_slots[slot].start + 1];
  DateTime spanStart(int slot) => base.legs[_slots[slot].start].start;
  DateTime spanEnd(int slot) => base.legs[_slots[slot].end].end;

  /// Slot of a leg in [current] (rides and walks that replace a ride), or
  /// null for ordinary walks.
  int? slotOfLeg(int legIndex) => _slotOfLeg[legIndex];

  /// The ride a slot would use for a ride [variant] (for labels).
  Leg rideOf(int slot, int variant) => _slots[slot].variants[variant].firstWhere((l) => l.transit);

  /// Where [ride] is among [slot]'s rides: the same bus at the same
  /// timetable time ([rideKey]), else the same bus (another version of it,
  /// e.g. boarded a stop further on); null when [slot] doesn't offer it.
  /// The one way a ride is found again when the variants are rebuilt: by
  /// what it is, never by its position, which moves when buses come and go.
  int? variantOfRide(int slot, Leg ride) {
    final rides = _slots[slot].variants.length;
    for (var v = 0; v < rides; v++) {
      if (rideKey(rideOf(slot, v)) == rideKey(ride)) return v;
    }
    if (ride.tripId == null) return null;
    for (var v = 0; v < rides; v++) {
      if (rideOf(slot, v).tripId == ride.tripId) return v;
    }
    return null;
  }

  /// [now]'s choices on these variants: each slot on the ride [now] takes
  /// ([variantOfRide]) or walked where [now] walks it; slots whose ride
  /// isn't offered keep [choices]' own. [now] is a journey on the same
  /// planner rides (its [Itinerary.walkSlots] among them).
  List<int> choicesOf(Itinerary now) {
    final choice = choices;
    final used = now.transitLegs.toList();
    if (used.length != slotCount - now.walkSlots.length) return choice;
    var u = 0;
    for (var s = 0; s < slotCount; s++) {
      // Walked: walking, wherever it now stands among the variants (the
      // constructor may have fallen back to a ride when its mix didn't work).
      if (now.walkSlots.contains(s)) {
        choice[s] = walkIndex(s) ?? choice[s];
        continue;
      }
      if (variantOfRide(s, used[u++]) case final v?) choice[s] = v;
    }
    return choice;
  }

  /// Walking time of [slot] alone (fetched route, else estimate).
  Duration walkDurationOf(int slot) {
    final (from, to) = slotSpan(slot);
    return walks?.lookup(from, to)?.duration ?? _estimate(from, to).$1;
  }

  List<int> get choices => List.of(_choice);
  void restore(List<int> choices) {
    _choice = List.of(choices);
    _compose();
  }

  /// Re-composes with walk routes fetched since (see [missingWalks]).
  void refresh() => _compose();

  /// Back to the original rides ([defaults]) except in [kept], the slots
  /// the user swiped: a ride you picked is never changed for you.
  void restoreExcept(Set<int> kept) =>
      restore([for (var s = 0; s < _choice.length; s++) kept.contains(s) ? _choice[s] : defaults[s]]);

  /// Selects [variant] for [slot]. When that misses a connection, the
  /// other rides adapt ([adapted]): those after it move forward to the
  /// first ride that connects, those before it back to the last one (e.g.
  /// the 310 at 19:52 instead of 19:41: the MEB1 moves from 19:50 to
  /// 20:08); rides that still connect stay. Returns false when no such
  /// mix works: then the other slots go back to their original ride.
  bool choose(int slot, int variant) {
    _adapted = const {};
    _choice[slot] = variant.clamp(0, variantCount(slot) - 1);
    if (_compose()) return true;
    final chosen = List.of(_choice);
    if (_adapt(slot)) {
      _adapted = {for (var s = 0; s < _choice.length; s++) if (_choice[s] != chosen[s]) s};
      return true;
    }
    _choice = chosen;
    for (var s = 0; s < _choice.length; s++) {
      if (s != slot) _choice[s] = defaults[s];
    }
    _compose();
    return false;
  }

  /// The slots the last [choose] moved to keep the connections.
  Set<int> get adapted => _adapted;
  Set<int> _adapted = const {};

  /// Slots whose ride is missed: it leaves before the leg before it ends.
  Set<int> _missed() {
    final legs = _current.legs;
    return {
      for (var j = 1; j < legs.length; j++)
        if (legs[j].transit && legs[j - 1].end.isAfter(legs[j].start)) ?_slotOfLeg[j],
    };
  }

  /// The ride slot before [slot] (walked slots skipped), or null.
  int? _rideBefore(int slot) {
    for (var s = slot - 1; s >= 0; s--) {
      if (!isWalk(s, _choice[s])) return s;
    }
    return null;
  }

  /// See [choose]: around [slot], later rides forward, earlier rides back,
  /// each only when its connection is missed. Whether it all works.
  bool _adapt(int slot) {
    // Later rides: the first (by departure) that is not missed.
    for (var s = slot + 1; s < _slots.length; s++) {
      if (isWalk(s, _choice[s]) || !_missed().contains(s)) continue;
      var ok = false;
      for (var k = 0; k < _slots[s].variants.length && !ok; k++) {
        _choice[s] = k;
        _compose();
        ok = !_missed().contains(s);
      }
      if (!ok) return false;
    }
    // Earlier rides: the last (by departure) that the ride after makes.
    for (var s = slot; s > 0; s--) {
      if (isWalk(s, _choice[s]) || !_missed().contains(s)) continue;
      final p = _rideBefore(s);
      if (p == null) return false;
      var ok = false;
      for (var k = _slots[p].variants.length - 1; k >= 0 && !ok; k--) {
        _choice[p] = k;
        _compose();
        ok = !_missed().contains(s);
      }
      if (!ok) return false;
    }
    return _compose();
  }

  /// Lines among [slot]'s ride variants (too-short rides already excluded).
  List<LineTag> _rideLines(int slot) => lineTags([
        for (final v in _slots[slot].variants)
          for (final l in v)
            if (l.transit) l,
      ]);

  static (Duration, double) _estimate(LatLng from, LatLng to) {
    final meters = distanceMeters(from, to) * 1.3; // streets aren't straight
    return (Duration(seconds: (meters / (walkingSpeedKmh / 3.6)).round()), meters);
  }

  Leg _walk(LatLng from, LatLng to, String fromName, String toName, DateTime start) {
    final route = walks?.lookup(from, to);
    if (route == null) _missing[walkKey(from, to)] = (from, to);
    final (estimate, estMeters) = _estimate(from, to);
    final duration = route?.duration ?? estimate;
    return Leg(
      mode: 'WALK',
      transit: false,
      start: start,
      end: start.add(duration),
      fromName: fromName,
      toName: toName,
      from: from,
      to: to,
      points: route?.points ?? [from, to],
      distanceMeters: route?.distanceMeters ?? estMeters,
    );
  }

  /// Builds [current]; returns whether every connection still works.
  bool _compose() {
    _missing.clear();
    final legs = <Leg>[];
    final slotOf = <int?>[];
    var i = 0;
    var s = 0;
    var replaceable = true;
    while (s < _slots.length) {
      final slot = _slots[s];
      for (; i < slot.start; i++) {
        legs.add(base.legs[i]);
        slotOf.add(null);
      }
      if (isWalk(s, _choice[s])) {
        // Extend over following walked slots whose spans touch: one walk.
        var e = s;
        while (e + 1 < _slots.length && isWalk(e + 1, _choice[e + 1]) && _slots[e + 1].start <= _slots[e].end + 1) {
          e++;
        }
        final first = base.legs[_slots[s].start], last = base.legs[_slots[e].end];
        legs.add(_walk(first.from, last.to, first.fromName, last.toName, first.start));
        slotOf.add(s);
        i = _slots[e].end + 1;
        s = e + 1;
        continue;
      }
      if (slot.variants.isEmpty) {
        // Hidden ride with nothing to replace it (see [impossible]).
        replaceable = false;
        for (; i <= slot.end; i++) {
          legs.add(base.legs[i]);
          slotOf.add(base.legs[i].transit ? s : null);
        }
        s++;
        continue;
      }
      for (final l in slot.variants[_choice[s]]) {
        if (!l.transit && l.duration.inSeconds <= 0 && l.distanceMeters < 1) continue; // empty footpath
        legs.add(l);
        slotOf.add(l.transit ? s : null);
      }
      i = slot.end + 1;
      s++;
    }
    for (; i < base.legs.length; i++) {
      legs.add(base.legs[i]);
      slotOf.add(null);
    }

    // Two walks in a row: a walk that replaces a ride covers its neighbour
    // (its span included it); otherwise both describe the same transfer and
    // the longer one is kept.
    for (var j = legs.length - 1; j > 0; j--) {
      if (!legs[j].transit && !legs[j - 1].transit) {
        final a = j - 1, b = j;
        final keepB = slotOf[b] != null && slotOf[a] == null
            ? true
            : slotOf[a] != null && slotOf[b] == null
                ? false
                : legs[b].duration >= legs[a].duration;
        if (keepB) {
          legs[a] = legs[b];
          slotOf[a] = slotOf[b];
        }
        legs.removeAt(b);
        slotOf.removeAt(b);
      }
    }

    // Re-time walks around the rides and check every connection.
    var feasible = replaceable;
    final firstRide = legs.indexWhere((l) => l.transit);
    final leave = _leave;
    for (var j = 0; j < legs.length; j++) {
      final l = legs[j];
      if (l.transit) continue;
      if (firstRide >= 0 && j < firstRide) {
        // Walk(s) before the first ride: end exactly when it leaves.
        legs[j] = l.movedTo(legs[j + 1].start.subtract(l.duration));
      } else if (j > 0) {
        legs[j] = l.movedTo(legs[j - 1].end);
      } else {
        // Walking the whole way: leave when you set off; arriving by a
        // time, arrive when the planned journey would.
        legs[j] = l.movedTo(when.arriveBy && when.time != null ? base.end.subtract(l.duration) : leave);
      }
    }
    for (var j = 1; j < legs.length; j++) {
      if (legs[j].transit && legs[j - 1].end.isAfter(legs[j].start)) feasible = false;
    }
    // A walk that replaces the first ride can't start before you set off.
    if (legs.isNotEmpty && slotOf[0] != null && !legs[0].transit &&
        legs[0].start.isBefore(leave.subtract(const Duration(minutes: 1)))) {
      feasible = false;
    }

    _current = Itinerary(
      start: legs.first.start,
      end: legs.last.end,
      legs: legs,
      transfers: (legs.where((l) => l.transit).length - 1).clamp(0, 99),
      base: base,
      walkSlots: {for (var k = 0; k < _slots.length; k++) if (isWalk(k, _choice[k])) k},
      rideChoices: List.of(_choice),
      hiddenBecause: base.hiddenBecause,
      hiddenRides: hide,
      walkOptions: {
        for (var j = 0; j < legs.length; j++)
          if (!legs[j].transit && slotOf[j] != null && _rideLines(slotOf[j]!).isNotEmpty) j: _rideLines(slotOf[j]!),
      },
    );
    _slotOfLeg = slotOf;
    _feasible = feasible;
    return feasible;
  }
}

class _Slot {
  _Slot(this.start, this.end, this.variants, {this.own, required this.walkable, required this.hidden});

  /// Index range in the base itinerary that a variant replaces (inclusive).
  final int start;
  final int end;

  /// Ride variants by departure; walking, when [walkable], comes after.
  final List<List<Leg>> variants;

  /// Index of the original ride among [variants] (null when [hidden]).
  final int? own;
  final bool walkable;

  /// The original ride is too short to offer (not among [variants]).
  final bool hidden;
}

/// [base] with, for each ride, the buses of [others] (the other journeys
/// listed: their rides and those rides' alternatives) as more alternatives:
/// a bus not offered yet that boards at the same stop and gets off at the
/// same stop, so the journey around it stays as it is; or one of the same
/// line the same way (headsign), ridden on to where this ride gets off
/// (its own journey may change sooner); or one whose journey changes at
/// the same stop as this one, with its own walk there (so every journey of
/// a list row, all boarding at the same stops, can be swiped to). On the
/// last ride another bus may
/// get off elsewhere: it brings its own walk on to the destination (the
/// planner gives at most a few alternatives per ride and skips some live
/// buses it lists as journeys of their own). [base] itself when nothing is
/// added.
Itinerary withOtherJourneysRides(
  Itinerary base,
  Iterable<Itinerary> others, {
  Map<int, Leg> riding = const {},
  Set<int> walked = const {},
  Map<int, List<Leg>> extra = const {},
}) {
  bool lastRide(List<Leg> legs, int i) => !legs.skip(i + 1).any((l) => l.transit);
  Leg? walkAt(List<Leg> legs, int i) => i >= 0 && i < legs.length && !legs[i].transit ? legs[i] : null;

  Leg? nextRide(List<Leg> legs, int i) => legs.skip(i + 1).where((l) => l.transit).firstOrNull;

  // Every bus the other journeys offer: the ride, its walk after it, the
  // ride after it in its journey (none: nothing is ridden after it).
  final offered = <({Leg ride, Leg? walkAfter, Leg? next})>[];
  for (final x in others) {
    final legs = (x.base ?? x).legs;
    for (var j = 0; j < legs.length; j++) {
      final l = legs[j];
      if (!l.transit || l.onBoard) continue;
      final next = nextRide(legs, j);
      offered.add((ride: l, walkAfter: walkAt(legs, j + 1), next: next));
      for (final a in l.alternatives) {
        final k = a.legs.indexWhere((x) => x.transit);
        offered.add((ride: a.ride, walkAfter: walkAt(a.legs, k + 1), next: next));
      }
    }
  }

  // The buses each ride can take (where they board and get off, not yet
  // when), with their walk on.
  final legs = [...base.legs];
  final candidates = <int, List<({Leg ride, Leg? walkOn})>>{};
  // The walk to each ride and the walk on from it, as the journey rides it
  // now: its own, or those of the alternative it took (another stop).
  final walkTo = <int, Leg?>{}, walkFrom = <int, Leg?>{};
  final rideOrdinal = <int, int>{};
  for (var i = 0, k = 0; i < legs.length; i++) {
    if (legs[i].transit) rideOrdinal[i] = k++;
  }
  for (var i = 0; i < legs.length; i++) {
    final r0 = legs[i];
    if (!r0.transit || r0.onBoard) continue;
    // The bus the journey takes for this ride (the planner's, or one of its
    // alternatives, e.g. an earlier bus from another stop at live times).
    final using = riding[rideOrdinal[i]];
    // By bus and stop: the same bus may be an alternative from another
    // stop (the 81 boarded at Cola di Rienzo/Catone instead of Crescenzio/
    // Risorgimento).
    final alt = using == null || (using.tripId == r0.tripId && boardsAtSameStop(using, r0))
        ? null
        : r0.alternatives.where((a) => a.ride.tripId == using.tripId && boardsAtSameStop(a.ride, using)).firstOrNull;
    final r = alt?.ride ?? r0;
    walkTo[i] = alt == null ? walkAt(legs, i - 1) : walkAt(alt.legs, 0);
    walkFrom[i] = alt == null ? walkAt(legs, i + 1) : walkAt(alt.legs, alt.legs.length - 1);
    final last = lastRide(legs, i);
    final after = walkFrom[i];
    final next = legs.skip(i + 1).firstWhere((l) => l.transit, orElse: () => r0);
    final buses = {r0.tripId, for (final a in r0.alternatives) a.ride.tripId};
    final list = candidates[i] = [];
    for (final o in offered) {
      final c = o.ride;
      if (c.tripId == null || buses.contains(c.tripId) || !boardsAtSameStop(c, r)) continue;
      final sameStop = getsOffAtSameStop(c, r);
      // The same line the same way (its journey may get off sooner, to
      // change): it goes on to where this ride gets off.
      final sameLine = !sameStop &&
          c.routeShortName != null &&
          c.routeShortName == r.routeShortName &&
          c.headsign != null &&
          c.headsign == r.headsign &&
          r.toStopId != null;
      // Before a change: its journey changes at the same stop (getting off
      // wherever, with its walk there), e.g. the 223 to Bertoloni for the
      // 360 to Liegi/Ungheria when both go on from Rossini.
      final sameChange = !last && o.next != null && boardsAtSameStop(o.next!, next);
      // Otherwise, before a change: same stop to get off, or the change
      // breaks. Last ride: anywhere, with its own walk to the destination.
      if (!sameStop && !sameLine && !sameChange && !(last && o.next == null)) continue;
      buses.add(c.tripId);
      list.add((ride: sameLine ? c.ridingTo(r) : c, walkOn: sameStop || sameLine ? after : o.walkAfter));
    }
    // Buses of this line from Tramite's board that the planner left out
    // (see missingRides): from this stop to where this ride gets off.
    for (final c in extra[rideOrdinal[i]] ?? const <Leg>[]) {
      if (c.tripId == null || buses.contains(c.tripId) || !boardsAtSameStop(c, r) || !getsOffAtSameStop(c, r)) continue;
      buses.add(c.tripId);
      list.add((ride: c, walkOn: after));
    }
  }

  // When: like the planner's own alternatives, a bus that some bus of the
  // ride before gets you to, and that gets you in time for some bus of the
  // ride after (the swipe moves those to make the connection, see
  // TripVariants.choose). E.g. the 310 at 19:52 for the 310 at 19:41: the
  // MEB1 at 20:08 is still to come.
  Iterable<Leg> options(int i) => [legs[i], for (final a in legs[i].alternatives) a.ride, for (final c in candidates[i] ?? const []) c.ride];
  var added = false;
  // A walked ride has no bus to make: it doesn't bound the others.
  final ridden = [for (final i in candidates.keys) if (!walked.contains(rideOrdinal[i])) i];
  for (final i in candidates.keys) {
    final r = legs[i];
    final before = walkTo[i];
    final prev = ridden.where((k) => k < i).lastOrNull;
    final next = ridden.where((k) => k > i).firstOrNull;
    final earliest = prev == null
        ? null
        : options(prev).map((l) => l.end).reduce((a, b) => a.isBefore(b) ? a : b).add(before?.duration ?? Duration.zero);
    final lastStart = next == null ? null : options(next).map((l) => l.start).reduce((a, b) => a.isAfter(b) ? a : b);
    final more = <LegAlternative>[
      for (final c in candidates[i]!)
        if ((earliest == null || !c.ride.start.isBefore(earliest)) &&
            (lastStart == null || !c.ride.end.add(c.walkOn?.duration ?? Duration.zero).isAfter(lastStart)))
          LegAlternative([?before, c.ride, ?c.walkOn]),
    ];
    if (more.isEmpty) continue;
    legs[i] = r.withAlternatives([...r.alternatives, ...more]);
    added = true;
  }
  if (!added) return base;
  return Itinerary(
      start: base.start,
      end: base.end,
      legs: legs,
      transfers: base.transfers,
      walkSlots: base.walkSlots,
      walkOptions: base.walkOptions,
      rideChoices: base.rideChoices,
      missedConnection: base.missedConnection,
      hiddenBecause: base.hiddenBecause,
      hiddenRides: base.hiddenRides);
}

/// [it]'s planner journey with the buses of [others] (and [extra]) added
/// to its rides, compared with the bus each ride takes now in [it].
Itinerary _withSwipeRides(Itinerary it, Iterable<Itinerary> others, {Map<int, List<Leg>> extra = const {}}) {
  final base = it.base ?? it;
  // The bus each ride takes now (by ride, walked ones left out).
  final walked = it.walkSlots;
  final now = it.transitLegs.toList();
  final riding = <int, Leg>{};
  if (now.length == base.transitLegs.length - walked.length) {
    for (var k = 0, u = 0; k < base.transitLegs.length; k++) {
      if (!walked.contains(k)) riding[k] = now[u++];
    }
  }
  return withOtherJourneysRides(base, others, riding: riding, walked: walked, extra: extra);
}

/// Per ride [it] takes: its line first, then the other lines its swipe
/// offers boarded at the same stop (the planner's alternatives and the
/// buses of [others], see [openJourney]), as a list row's split pill shows
/// them: "60/90/62/66" when the 66 comes from another journey listed.
/// Buses only Tramite's board has are known once the journey is opened.
List<List<LineTag>> swipeLines(Itinerary it, Iterable<Itinerary> others) {
  final more = _withSwipeRides(it, others).transitLegs.toList();
  final walked = it.walkSlots;
  final taken = it.transitLegs.toList();
  if (taken.length != more.length - walked.length) {
    return [
      for (final l in taken) lineTags([l, for (final a in l.alternatives) if (boardsAtSameStop(a.ride, l)) a.ride]),
    ];
  }
  return [
    for (var k = 0, u = 0; k < more.length; k++)
      if (!walked.contains(k))
        () {
          final l = taken[u++], planned = more[k];
          return lineTags([
            l,
            for (final x in [planned, for (final a in planned.alternatives) a.ride])
              if (boardsAtSameStop(x, l)) x,
          ]);
        }(),
  ];
}

/// [it] opened for swiping, with the buses of [others] added to its rides
/// ([withOtherJourneysRides]): the same rides chosen, found by trip and
/// timetable time (adding buses moves the positions), walked slots kept.
/// [extra]: more buses per ride (by its place among the planner's rides),
/// e.g. those only Tramite's board has (see missingRides). Exactly as
/// before when nothing is added.
TripVariants openJourney(
  Itinerary it,
  Iterable<Itinerary> others, {
  Map<int, List<Leg>> extra = const {},
  WalkCache? walks,
  WalkPolicy policy = kWalkPolicy,
  PlanTime when = const PlanTime(),
  DateTime Function()? clock,
}) {
  final base = it.base ?? it;
  final more = _withSwipeRides(it, others, extra: extra);
  // [Itinerary.rideChoices] are positions among the buses as they were
  // listed (adding buses, or one gone since, moves them): only a fallback,
  // the rides are found by what they are.
  final tv = TripVariants(more,
      walks: walks,
      walkSlots: it.walkSlots,
      choices: identical(more, base) ? it.rideChoices : null,
      policy: policy,
      when: when,
      clock: clock,
      alwaysOffer: {for (final l in it.transitLegs) rideKey(l)},
      hide: it.hiddenRides);
  tv.restore(tv.choicesOf(it));
  return tv;
}

/// The swipe for [now], a journey [applyLiveTimes] gave: its buses at their
/// live times, each slot on the ride [now] uses (found by trip and timetable
/// time) or walked as [now] walks it, even when the mix misses a connection
/// ([now] says so). Not by position: what is offered can change between
/// updates (a bus gone, a time hidden), and a missed mix would otherwise go
/// back to the planner's rides, showing other buses than the journey's.
TripVariants variantsFor(
  Itinerary now, {
  WalkCache? walks,
  WalkPolicy policy = kWalkPolicy,
  PlanTime when = const PlanTime(),
  DateTime Function()? clock,
}) {
  final tv = TripVariants(now.base ?? now,
      walks: walks,
      walkSlots: now.walkSlots,
      policy: policy,
      when: when,
      clock: clock,
      alwaysOffer: {for (final l in now.transitLegs) rideKey(l)},
      hide: now.hiddenRides);
  tv.restore(tv.choicesOf(now));
  return tv;
}
