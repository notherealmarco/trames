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
/// Whether a mix of choices works is decided in one place, [_build]: every
/// ride leaves no sooner than the leg before it ends. Swiping a slot to a
/// ride ([choose]) and which rides a slot offers ([dotsOf]) both go through
/// one fit ([_fit]): the other slots move as little as needed, and only the
/// way the swiped one moved.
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
      if ((keep(leg) || inUse(leg)) && !hide.contains(rideKey(leg))) {
        versions[ownBus] = [base.legs.sublist(start, end + 1)];
      }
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
      _slots.add(
        _Slot(
          start,
          end,
          sorted,
          own: own == null ? null : sorted.indexOf(own),
          walkable: !pinned && walks != null && distanceMeters(from, to) / 1000 <= policy.maxWalkKm,
          hidden: !keep(leg),
        ),
      );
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
  Iterable<int> get hiddenSlots => [
    for (var s = 0; s < _slots.length; s++)
      if (_slots[s].hidden) s,
  ];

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
  Leg slotRide(int slot) =>
      base.legs[_slots[slot].start].transit ? base.legs[_slots[slot].start] : base.legs[_slots[slot].start + 1];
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

  /// The journey made to work again (e.g. a walk turned out longer than
  /// its estimate) keeping the slots in [kept], the ones the user swiped:
  /// the working mix closest to the current one ([_closest]). False, and
  /// nothing changed, when there is none.
  bool refit(Set<int> kept) {
    if (_feasible) return true;
    final fit = _closest(_choice, kept, (_) => 0);
    if (fit == null) return false;
    _choice = fit;
    return _compose();
  }

  /// Selects [variant] for [slot], with the other slots fitted around it
  /// ([_fit]): e.g. the 310 at 19:52 instead of 19:41, and the MEB1 moves
  /// from 19:50 to 20:08. [adapted] says which slots moved. False when no
  /// mix works (never for one of [dotsOf]): then [slot] takes [variant]
  /// anyway, the others stay, and the journey doesn't work.
  bool choose(int slot, int variant) {
    variant = variant.clamp(0, variantCount(slot) - 1);
    final fit = _fit(slot, variant);
    _adapted = fit == null
        ? const {}
        : {
            for (var s = 0; s < fit.length; s++)
              if (s != slot && fit[s] != _choice[s]) s,
          };
    _choice = fit ?? (List.of(_choice)..[slot] = variant);
    return _compose();
  }

  /// The slots the last [choose] moved to keep the connections.
  Set<int> get adapted => _adapted;
  Set<int> _adapted = const {};

  /// Whether [choice] makes every connection up to [slot]'s ride (a
  /// connection only depends on the slots before it): [_build] checking
  /// only, for searches that try many mixes.
  bool worksUpTo(List<int> choice, int slot) => !_build(choice).missed.any((m) => m <= slot);

  /// The variants [slot] offers (its dots), in order: those that give a
  /// journey that works ([_fit]), and always the one chosen (even once it
  /// can't be made: the journey says so). Worked out again after every
  /// change.
  List<int> dotsOf(int slot) => _dots[slot] ??= [
    for (var v = 0; v < variantCount(slot); v++)
      if (v == _choice[slot] || _fit(slot, v) != null) v,
  ];
  final _dots = <int, List<int>>{};

  /// The choices that put [slot] on [variant] with every connection made,
  /// or null when there are none. Tried in order:
  ///  * everything else as it is;
  ///  * [_directional]: the slots after it keep their ride when they still
  ///    connect, else take the first that does; the slots before keep theirs
  ///    when the next ride is still made, else take the last that makes it;
  ///  * [_closest]: any mix of the other slots' rides, the one closest to now.
  /// The other slots only move the way [slot] does: those after it follow
  /// when it gets you where the next ride is boarded (judged by when they
  /// leave), those before it when it leaves (judged by when they get you to
  /// the change, see [_may]). E.g. the 62 at 11:05 instead of the 64 at
  /// 11:07 leaves sooner but reaches Ara Coeli at 11:24, not 11:21: the ride
  /// after it may only move later (the 85 at 11:26 for the 51 at 11:21).
  /// Walking is never added; a walked slot may become a ride again.
  List<int>? _fit(int slot, int variant) {
    final c = List.of(_choice)..[slot] = variant;
    final first = _build(c);
    if (first.works) return c;
    final now = _times;
    int sign(Duration d) => d == Duration.zero ? 0 : (d.isNegative ? -1 : 1);
    final (was0, then0) = (now.reach[slot], first.reach[slot]);
    final after = was0 == null || then0 == null ? 0 : sign(then0.difference(was0));
    final (was, by) = (now.boardBy[slot], first.boardBy[slot]);
    final before = was == null || by == null ? 0 : sign(by.difference(was));
    int dir(int s) => s < slot ? before : after;
    return _directional(c, slot, first, dir) ?? _closest(c, {slot}, dir, pivot: slot);
  }

  /// Whether a fit around [pivot] may put [slot] on [variant]: the variant
  /// it has always; otherwise a ride (walking is never added), not one
  /// before the time you chose to leave ([beforeLeave]: only you pick that,
  /// by swiping), moving the way [dir] says (1: no sooner, -1: no later, 0:
  /// either). A slot after [pivot] is judged by when it leaves, one before
  /// it by when it gets you to the change: the 163 at 19:56 reaches
  /// Tiburtina at 20:14, the P30 at 20:01 at 20:08, so for an earlier MEB
  /// the 163 may move to the P30.
  bool _may(int slot, int variant, int dir, int pivot) {
    if (variant == _choice[slot]) return true;
    if (isWalk(slot, variant) || beforeLeave(slot, variant)) return false;
    if (dir == 0) return true;
    final ride = rideOf(slot, variant);
    final (t, was) = slot < pivot ? (ride.end, _times.end[slot]) : (ride.start, _times.start[slot]);
    return dir > 0 ? !t.isBefore(was) : !t.isAfter(was);
  }

  /// See [_fit]: [c] with [slot] fixed, its build [b].
  List<int>? _directional(List<int> c, int slot, _Build b, int Function(int) dir) {
    final n = _slots.length;
    // Later slots, in order: a missed ride takes the first (by departure)
    // that connects.
    for (var s = slot + 1; s < n; s++) {
      if (!b.missed.contains(s)) continue;
      var ok = false;
      for (var x = 0; x < _slots[s].variants.length && !ok; x++) {
        if (x == c[s] || !_may(s, x, dir(s), slot)) continue;
        final t = List.of(c)..[s] = x;
        final bt = _build(t);
        if (bt.missed.contains(s)) continue;
        (c, b, ok) = (t, bt, true);
      }
      if (!ok) return null;
    }
    // Earlier slots, backwards: when the ride after one is missed, it takes
    // the last (by departure) that makes it.
    for (var s = slot - 1; s >= 0; s--) {
      if (isWalk(s, c[s]) || _slots[s].variants.isEmpty) continue;
      final next = [
        for (var k = s + 1; k < n; k++)
          if (!isWalk(k, c[k])) k,
      ].firstOrNull;
      if (next == null || !b.missed.contains(next)) continue;
      var ok = false;
      for (var x = _slots[s].variants.length - 1; x >= 0 && !ok; x--) {
        if (x == c[s] || !_may(s, x, dir(s), slot)) continue;
        final t = List.of(c)..[s] = x;
        final bt = _build(t);
        if (bt.missed.contains(next)) continue;
        (c, b, ok) = (t, bt, true);
      }
      if (!ok) return null;
    }
    return b.works ? c : null;
  }

  /// At most this many mixes are built by one [_closest].
  static const _maxTries = 4000;

  /// The working mix closest to the current choices: the fewest slots
  /// moved, then the fewest minutes moved. Slots in [fixed] keep their
  /// choice in [c]; the others any variant [_may] allows ([dir] per slot).
  /// Slots are tried in order and a mix whose rides so far miss a
  /// connection is not followed further (a connection only depends on the
  /// slots before it). Null when none works.
  List<int>? _closest(List<int> c, Set<int> fixed, int Function(int) dir, {int pivot = 0}) {
    final n = _slots.length;
    int cost(int s, int x) {
      if (fixed.contains(s) || x == _choice[s]) return 0;
      if (isWalk(s, x)) return 1 << 30; // never: see [_may]
      return 1000000 + rideOf(s, x).start.difference(_times.start[s]).inMinutes.abs();
    }

    List<int>? best;
    var bestCost = 0;
    var tries = 0;
    void go(int s, List<int> mix, int spent) {
      if (s == n) {
        if (_build(mix).works && (best == null || spent < bestCost)) (best, bestCost) = (List.of(mix), spent);
        return;
      }
      final options = fixed.contains(s)
          ? [mix[s]]
          : ([
              for (var x = 0; x < variantCount(s); x++)
                if (_may(s, x, dir(s), pivot)) x,
            ]..sort((a, b) => cost(s, a).compareTo(cost(s, b))));
      for (final x in options) {
        final total = spent + cost(s, x);
        if (best != null && total >= bestCost) break; // sorted: no cheaper one left
        if (tries++ >= _maxTries) return;
        final t = List.of(mix)..[s] = x;
        if (_build(t).missed.any((m) => m <= s)) continue;
        go(s + 1, t, total);
      }
    }

    go(0, List.of(c), 0);
    return best;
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

  /// A walk; one whose route isn't fetched yet is estimated, and listed in
  /// [missingWalks] when [record].
  Leg _walk(LatLng from, LatLng to, String fromName, String toName, DateTime start, {bool record = false}) {
    final route = walks?.lookup(from, to);
    if (route == null && record) _missing[walkKey(from, to)] = (from, to);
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

  /// Builds [current] from the choices; returns whether every connection
  /// works.
  bool _compose() {
    final b = _times = _build(_choice, record: true);
    final legs = b.legs, slotOf = b.slotOf;
    _current = Itinerary(
      start: legs.first.start,
      end: legs.last.end,
      legs: legs,
      transfers: (legs.where((l) => l.transit).length - 1).clamp(0, 99),
      base: base,
      walkSlots: {
        for (var k = 0; k < _slots.length; k++)
          if (isWalk(k, _choice[k])) k,
      },
      rideChoices: List.of(_choice),
      hiddenBecause: base.hiddenBecause,
      hiddenRides: hide,
      walkOptions: {
        for (var j = 0; j < legs.length; j++)
          if (!legs[j].transit && slotOf[j] != null && _rideLines(slotOf[j]!).isNotEmpty) j: _rideLines(slotOf[j]!),
      },
    );
    _slotOfLeg = slotOf;
    _feasible = b.works;
    _dots.clear();
    return b.works;
  }

  /// The current choices as built ([_compose]).
  late _Build _times;

  /// The one rule of what works: the journey [choice] makes, and whether
  /// every connection is made. Replacing each slot's span with its chosen
  /// variant:
  ///  * consecutive walked slots become a single walk;
  ///  * two walks in a row become one (see below);
  ///  * walks before the first ride end when it leaves, every other walk
  ///    starts when the leg before it ends.
  /// It works when every ride leaves no sooner than the leg before it ends,
  /// a walk replacing the first ride doesn't start before you set off, and
  /// no slot is a hidden ride with nothing to replace it. [record]: walk
  /// routes not fetched yet go to [missingWalks] (only for [current]).
  _Build _build(List<int> choice, {bool record = false}) {
    if (record) _missing.clear();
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
      if (isWalk(s, choice[s])) {
        // Extend over following walked slots whose spans touch: one walk.
        var e = s;
        while (e + 1 < _slots.length && isWalk(e + 1, choice[e + 1]) && _slots[e + 1].start <= _slots[e].end + 1) {
          e++;
        }
        final first = base.legs[_slots[s].start], last = base.legs[_slots[e].end];
        legs.add(_walk(first.from, last.to, first.fromName, last.toName, first.start, record: record));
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
      for (final l in slot.variants[choice[s]]) {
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

    // Re-time walks around the rides.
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

    // The connections.
    var works = replaceable;
    final missed = <int>{};
    for (var j = 1; j < legs.length; j++) {
      if (legs[j].transit && legs[j - 1].end.isAfter(legs[j].start)) {
        works = false;
        if (slotOf[j] case final m?) missed.add(m);
      }
    }
    // A walk that replaces the first ride can't start before you set off.
    if (legs.isNotEmpty &&
        slotOf[0] != null &&
        !legs[0].transit &&
        legs[0].start.isBefore(leave.subtract(const Duration(minutes: 1)))) {
      works = false;
    }

    // When each slot's leg starts, when it gets you where the next ride is
    // boarded, and (a ride) when you must be at its stop.
    final n = _slots.length;
    final start = List<DateTime?>.filled(n, null), end = List<DateTime?>.filled(n, null);
    final reach = List<DateTime?>.filled(n, null), boardBy = List<DateTime?>.filled(n, null);
    final placed = List<bool>.filled(n, false);
    for (var j = 0; j < legs.length; j++) {
      final k = slotOf[j];
      if (k == null || placed[k]) continue;
      placed[k] = true;
      start[k] = legs[j].start;
      end[k] = legs[j].end;
      var e = j;
      while (e + 1 < legs.length && !legs[e + 1].transit) {
        e++;
      }
      // A walk before the first ride ends when that ride leaves: it gets
      // you there whenever needed.
      if (legs[j].transit || j > firstRide) reach[k] = legs[e].end;
      if (legs[j].transit) {
        var by = legs[j].start;
        for (var w = j - 1; w >= 0 && !legs[w].transit && slotOf[w] == null; w--) {
          by = by.subtract(legs[w].duration);
        }
        boardBy[k] = by;
      }
    }
    // Walked slots merged into the walk of the slot before share its times.
    for (var k = 0; k < n; k++) {
      if (placed[k]) continue;
      start[k] = k > 0 ? start[k - 1] : legs.first.start;
      end[k] = k > 0 ? end[k - 1] : legs.first.end;
      reach[k] = k > 0 ? reach[k - 1] : null;
    }
    return _Build(legs, slotOf, missed, works, [for (final t in start) t!], [for (final t in end) t!], reach, boardBy);
  }
}

/// One mix of choices as [TripVariants._build] makes it.
class _Build {
  _Build(this.legs, this.slotOf, this.missed, this.works, this.start, this.end, this.reach, this.boardBy);
  final List<Leg> legs;

  /// Per leg, the slot it rides (or walks, replacing a ride); null for
  /// ordinary walks.
  final List<int?> slotOf;

  /// Slots whose ride leaves before the leg before it ends.
  final Set<int> missed;

  /// Every connection is made.
  final bool works;

  /// Per slot: when its leg starts and ends (the ride, or the walk
  /// replacing it), when it gets you where the next ride is boarded (with the walks after
  /// it; null for a walk before the first ride, which ends when that ride
  /// leaves), and, for a ride, when you must set off to its stop (its start
  /// less the walk to it, not one replacing a ride; null when walked).
  final List<DateTime> start;
  final List<DateTime> end;
  final List<DateTime?> reach;
  final List<DateTime?> boardBy;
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
/// buses it lists as journeys of their own). Whatever their times: which
/// ones make a journey that works is the swipe's call ([TripVariants.dotsOf]).
/// [base] itself when nothing is added.
Itinerary withOtherJourneysRides(Itinerary base, Iterable<Itinerary> others, {Map<int, List<Leg>> extra = const {}}) {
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
  final candidates = <int, List<({Leg ride, Leg? walkTo, Leg? walkOn})>>{};
  // The walk to each ride and the walk on from it.
  final walkTo = <int, Leg?>{}, walkFrom = <int, Leg?>{};
  final rideOrdinal = <int, int>{};
  for (var i = 0, k = 0; i < legs.length; i++) {
    if (legs[i].transit) rideOrdinal[i] = k++;
  }
  for (var i = 0; i < legs.length; i++) {
    final r0 = legs[i];
    if (!r0.transit || r0.onBoard) continue;
    walkTo[i] = walkAt(legs, i - 1);
    walkFrom[i] = walkAt(legs, i + 1);
    final last = lastRide(legs, i);
    final next = legs.skip(i + 1).firstWhere((l) => l.transit, orElse: () => r0);
    final buses = {r0.tripId, for (final a in r0.alternatives) a.ride.tripId};
    final list = candidates[i] = [];
    // The buses this ride already has, each with its walks: another
    // journey's bus is matched with any of them (the 81 boarded at Cola di
    // Rienzo/Catone, an alternative of the one from Crescenzio/
    // Risorgimento, takes the other 81s from Catone).
    final own = [
      (ride: r0, walkTo: walkTo[i], walkOn: walkFrom[i]),
      for (final a in r0.alternatives)
        (ride: a.ride, walkTo: walkAt(a.legs, 0), walkOn: walkAt(a.legs, a.legs.length - 1)),
    ];
    for (final o in offered) {
      final c = o.ride;
      if (c.tripId == null || buses.contains(c.tripId)) continue;
      for (final x in own) {
        final r = x.ride;
        if (!boardsAtSameStop(c, r)) continue;
        final sameStop = getsOffAtSameStop(c, r);
        // The same line the same way (its journey may get off sooner, to
        // change): it goes on to where this ride gets off.
        final sameLine =
            !sameStop &&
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
        list.add((
          ride: sameLine ? c.ridingTo(r) : c,
          walkTo: x.walkTo,
          walkOn: sameStop || sameLine ? x.walkOn : o.walkAfter,
        ));
        break;
      }
    }
    // Buses only Tramite has (see stretchRides) over a stretch one of this
    // ride's buses goes over (the same stops to board and get off at): with
    // that bus's walks.
    final like = [...own, for (final c in list) (ride: c.ride, walkTo: c.walkTo ?? walkTo[i], walkOn: c.walkOn)];
    for (final c in extra[rideOrdinal[i]] ?? const <Leg>[]) {
      if (c.tripId == null || buses.contains(c.tripId)) continue;
      final same = like.where((o) => boardsAtSameStop(o.ride, c) && getsOffAtSameStop(o.ride, c)).firstOrNull;
      if (same == null) continue;
      buses.add(c.tripId);
      list.add((ride: c, walkTo: same.walkTo, walkOn: same.walkOn));
    }
  }

  // Every bus the stretch has: whether it connects is the swipe's call (see
  // TripVariants.dotsOf), never decided here.
  var added = false;
  for (final i in candidates.keys) {
    final r = legs[i];
    final before = walkTo[i];
    final more = [
      for (final c in candidates[i]!) LegAlternative([?(c.walkTo ?? before), c.ride, ?c.walkOn]),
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
    hiddenRides: base.hiddenRides,
  );
}

/// [it] (a journey the planner gave, its rides perhaps walked by the walk
/// rules) with every bus its rides can take: the planner's alternatives,
/// the buses of [others] (the journeys listed, see [withOtherJourneysRides])
/// and then [extraOf] those (more buses per ride, by its place among the
/// planner's rides: those only Tramite has over every stretch its buses
/// now go over, see stretchRides). The one set of buses the list and an
/// opened journey both work on: what opens is what the list shows. [it]
/// itself when nothing is added.
Itinerary withAllRides(Itinerary it, Iterable<Itinerary> others, {Map<int, List<Leg>> Function(Itinerary)? extraOf}) {
  final base = it.base ?? it;
  var more = withOtherJourneysRides(base, others);
  final extra = extraOf?.call(more) ?? const {};
  if (extra.isNotEmpty) more = withOtherJourneysRides(more, const [], extra: extra);
  if (identical(more, base)) return it;
  return it.base == null ? more : it.withBase(more);
}

/// The buses that won't come among every bus of [journeys] (their rides
/// and alternatives), by [rideKey]: a timetable-only ride ([live] false:
/// grey) of a line boarded at a stop, leaving before a live, estimated or
/// predicted one ([live] true: green, yellow or purple) of that line there.
/// That bus would be ahead of the live one on the route, so running and on
/// the feed: there is none. E.g. at Nomentana/Regina Margherita, 18:33, the
/// grey 60s at 18:37 and 18:49 before the yellow one at 18:58. Only the last
/// of those live buses counts, so every grey before it goes. Worked out on
/// all the journeys at once, so each sees the same buses go.
Set<String> ghostRides(Iterable<Itinerary> journeys, bool Function(Leg ride) live) {
  final rides = [
    for (final it in journeys)
      for (final x in {it, ?it.base})
        for (final l in x.transitLegs) ...[l, for (final a in l.alternatives) a.ride],
  ];
  String key(Leg o) => '${o.routeShortName}|${o.fromStopId}';
  final lastLive = <String, DateTime>{};
  for (final o in rides) {
    if (o.onBoard || !live(o)) continue;
    if (lastLive[key(o)] case final t? when !o.start.isAfter(t)) continue;
    lastLive[key(o)] = o.start;
  }
  return {
    for (final o in rides)
      if (!o.onBoard && !live(o) && (lastLive[key(o)]?.isAfter(o.start) ?? false)) rideKey(o),
  };
}

/// [it] without [ghosts] (see [ghostRides]): left out of every leg's buses.
/// A leg on one takes the next bus of that line from that stop that isn't
/// one: getting off where it does if one does, else where that bus does,
/// with its walks (the journey is composed again). [it] itself when
/// nothing goes.
Itinerary withoutGhosts(
  Itinerary it,
  Set<String> ghosts, {
  WalkCache? walks,
  WalkPolicy policy = kWalkPolicy,
  PlanTime when = const PlanTime(),
  DateTime Function()? clock,
}) {
  final base = it.base ?? it;
  final legs = [...base.legs];
  var changed = false, moved = false;
  // Backwards: a leg taking another bus may get other walks, moving the
  // places of the legs after it.
  for (var i = legs.length - 1; i >= 0; i--) {
    final r = legs[i];
    if (!r.transit || r.onBoard) continue;
    bool ghost(Leg o) => ghosts.contains(rideKey(o));
    final alts = [
      for (final a in r.alternatives)
        if (!ghost(a.ride)) a,
    ];
    if (!ghost(r)) {
      if (alts.length == r.alternatives.length) continue;
      legs[i] = r.withAlternatives(alts);
      changed = true;
      continue;
    }
    // The next bus of the line from the stop: getting off where this one
    // does if one does, else wherever.
    final next =
        [
          for (final a in alts)
            if (a.ride.routeShortName == r.routeShortName &&
                boardsAtSameStop(a.ride, r) &&
                a.ride.start.isAfter(r.start))
              a,
        ]..sort((a, b) {
          final same = (getsOffAtSameStop(b.ride, r) ? 1 : 0) - (getsOffAtSameStop(a.ride, r) ? 1 : 0);
          return same != 0 ? same : a.ride.start.compareTo(b.ride.start);
        });
    final take = next.firstOrNull;
    if (take == null) {
      if (alts.length != r.alternatives.length) {
        legs[i] = r.withAlternatives(alts);
        changed = true;
      }
      continue;
    }
    // Its span (the ride and the walks right before and after it) becomes
    // that bus's, as a swipe to it would.
    final start = i > 0 && !legs[i - 1].transit ? i - 1 : i;
    final end = i + 1 < legs.length && !legs[i + 1].transit ? i + 1 : i;
    final rest = [
      for (final a in alts)
        if (!identical(a, take)) a,
    ];
    legs.replaceRange(start, end + 1, [
      for (final l in take.legs)
        if (l.transit) l.withAlternatives(rest) else if (l.duration.inSeconds > 0 || l.distanceMeters >= 1) l,
    ]);
    changed = moved = true;
  }
  if (!changed) return it;
  final cleaned = base.withLegs(legs);
  if (!moved) return it.base == null ? cleaned : it.withBase(cleaned);
  // A ride of the journey was one: composed again on the bus after it.
  return TripVariants(cleaned, walks: walks, walkSlots: it.walkSlots, policy: policy, when: when, clock: clock).current;
}

/// [it], whose first bus has gone by, on the next bus of that ride from
/// the same stop you can still catch, the other rides fitted around it as a
/// swipe would ([_fit]). Null when none gives a journey that works.
Itinerary? onNextBus(
  Itinerary it, {
  WalkCache? walks,
  WalkPolicy policy = kWalkPolicy,
  PlanTime when = const PlanTime(),
  DateTime Function()? clock,
}) {
  final tv = variantsFor(it, walks: walks, policy: policy, when: when, clock: clock);
  if (tv.slotCount == 0 || tv.isWalk(0, tv.choiceOf(0))) return null;
  final taken = tv.rideOf(0, tv.choiceOf(0));
  for (final k in tv.dotsOf(0)) {
    if (tv.isWalk(0, k) || tv.beforeLeave(0, k)) continue;
    final bus = tv.rideOf(0, k);
    if (!bus.start.isAfter(taken.start) || !boardsAtSameStop(bus, taken)) continue;
    if (tv.choose(0, k)) return tv.current;
  }
  return null;
}

/// The first bus of [it]'s first ride after the one it takes that you can
/// still get to from [now] (walking there), among the buses that ride can
/// take; null when there is none.
Leg? nextFirstBus(Itinerary it, DateTime now) {
  final taken = it.transitLegs.firstOrNull;
  final base = it.base ?? it;
  final i = base.legs.indexWhere((l) => l.transit);
  if (taken == null || i < 0) return null;
  final ride = base.legs[i];
  final options = [LegAlternative(base.legs.sublist(0, i + 1)), ...ride.alternatives];
  Leg? next;
  for (final a in options) {
    final bus = a.ride;
    if (!bus.start.isAfter(taken.start) || !a.reachableFrom(now)) continue;
    if (next == null || bus.start.isBefore(next.start)) next = bus;
  }
  return next;
}

/// Per ride [it] takes: its line first, then the other lines its swipe
/// offers boarded at the same stop ([withAllRides] gave them), as a list
/// row's split pill shows them: "60/90/62/66" when the 66 comes from
/// another journey listed.
List<List<LineTag>> swipeLines(Itinerary it) {
  final planned = (it.base ?? it).transitLegs.toList();
  final walked = it.walkSlots;
  final taken = it.transitLegs.toList();
  if (taken.length != planned.length - walked.length) {
    return [
      for (final l in taken)
        lineTags([
          l,
          for (final a in l.alternatives)
            if (boardsAtSameStop(a.ride, l)) a.ride,
        ]),
    ];
  }
  return [
    for (var k = 0, u = 0; k < planned.length; k++)
      if (!walked.contains(k))
        () {
          final l = taken[u++], p = planned[k];
          return lineTags([
            l,
            for (final x in [p, for (final a in p.alternatives) a.ride])
              if (boardsAtSameStop(x, l)) x,
          ]);
        }(),
  ];
}

/// The swipe for [now], a journey as listed ([withAllRides], at its live
/// times, see [applyLiveTimes]) or as the swipe made it: its buses at their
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
  final tv = TripVariants(
    now.base ?? now,
    walks: walks,
    walkSlots: now.walkSlots,
    policy: policy,
    when: when,
    clock: clock,
    alwaysOffer: {for (final l in now.transitLegs) rideKey(l)},
    hide: now.hiddenRides,
  );
  tv.restore(tv.choicesOf(now));
  return tv;
}
