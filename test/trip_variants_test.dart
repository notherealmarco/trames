import 'package:flutter_test/flutter_test.dart';
import 'package:maplibre_gl/maplibre_gl.dart';
import 'package:roma_transit/backend/models.dart';
import 'package:roma_transit/backend/preferences.dart';
import 'package:roma_transit/backend/trip_variants.dart';
import 'package:roma_transit/backend/walk_rules.dart';

final _t0 = DateTime(2026, 11, 12, 8);
DateTime _m(int min) => _t0.add(Duration(minutes: min));
const _p = LatLng(41.9, 12.5);

Leg _walk(int a, int b, [String to = '']) => Leg(
    mode: 'WALK', transit: false, start: _m(a), end: _m(b), fromName: '', toName: to,
    from: _p, to: _p, points: const [], distanceMeters: 100);
Leg _ride(String line, String trip, int a, int b, {List<LegAlternative> alts = const []}) => Leg(
    mode: 'BUS', transit: true, start: _m(a), end: _m(b), fromName: '', toName: '',
    from: _p, to: _p, points: const [], distanceMeters: 0, routeShortName: line, tripId: trip, alternatives: alts);

void main() {
  group('buses of the other journeys', _otherJourneysTests);

  // walk 0-4, 88 4-10, walk 10-12, 60 15-40, walk 40-43
  Itinerary base({List<LegAlternative> first = const [], List<LegAlternative> second = const []}) => Itinerary(
        start: _m(0),
        end: _m(43),
        transfers: 1,
        legs: [_walk(0, 4), _ride('88', 'a', 4, 10, alts: first), _walk(10, 12), _ride('60', 'b', 15, 40, alts: second), _walk(40, 43)],
      );

  test('variant 0 reproduces the original trip', () {
    final v = TripVariants(clock: () => _t0, base());
    expect(v.slotCount, 2);
    expect(v.current.legs.map((l) => l.routeShortName ?? 'walk'), ['walk', '88', 'walk', '60', 'walk']);
    expect(v.current.start, _m(0));
    expect(v.current.end, _m(43));
  });

  test('swapping the first ride re-times the walks and the departure', () {
    final alt3 = LegAlternative([_walk(1, 6), _ride('3', 'c', 6, 11), _walk(11, 14)]);
    final v = TripVariants(clock: () => _t0, base(first: [alt3]));
    expect(v.variantCount(0), 2);
    expect(v.choose(0, 1), isTrue);
    final legs = v.current.legs;
    expect(legs.map((l) => l.routeShortName ?? 'walk'), ['walk', '3', 'walk', '60', 'walk']);
    expect(legs.first.start, _m(1)); // leave when the walk to the 3 starts (5 min before 6)
    expect(legs[2].start, _m(11)); // transfer walk hangs off the 3's arrival
    expect(legs[2].end, _m(14));
    expect(v.current.end, _m(43));
    expect(v.slotOfLeg(1), 0);
    expect(v.slotOfLeg(3), 1);
  });

  test('swapping the last ride moves the arrival', () {
    final alt = LegAlternative([_walk(10, 13), _ride('61', 'd', 14, 36), _walk(36, 41)]);
    final v = TripVariants(clock: () => _t0, base(second: [alt]));
    v.choose(1, 0); // the 61 at 14 comes before the 60 at 15
    expect(v.current.legs.map((l) => l.routeShortName ?? 'walk'), ['walk', '88', 'walk', '61', 'walk']);
    expect(v.current.end, _m(41));
  });

  test('incompatible combination resets the other slot', () {
    // 3 arrives 14, transfer walk 3 min -> 17: too late for the alt 61 at 15.
    final late3 = LegAlternative([_walk(4, 6), _ride('3', 'c', 7, 14), _walk(14, 17)]);
    final early61 = LegAlternative([_walk(10, 12), _ride('61', 'd', 13, 35), _walk(35, 38)]);
    final v = TripVariants(clock: () => _t0, base(first: [late3], second: [early61]));
    expect(v.choose(1, 0), isTrue); // the 61 at 13, before the 60 at 15
    expect(v.choose(0, 1), isFalse); // can't keep the 61
    expect(v.choiceOf(1), 1); // back on the 60
    expect(v.current.legs.map((l) => l.routeShortName ?? 'walk'), ['walk', '3', 'walk', '60', 'walk']);
  });

  test('alternatives that have already left are not offered', () {
    // Now is 6: the 3 at 5 has left, the 3 at 7 needs a 2-min walk from 5.
    final gone = LegAlternative([_walk(3, 5), _ride('3', 'c', 5, 11), _walk(11, 14)]);
    final missed = LegAlternative([_walk(5, 7), _ride('3', 'd', 7, 12), _walk(12, 14)]);
    final ok = LegAlternative([_walk(7, 9), _ride('3', 'e', 9, 12), _walk(12, 14)]);
    final v = TripVariants(base(first: [gone, missed, ok]), clock: () => _m(6));
    expect(v.variantCount(0), 3); // original (kept as the default), 7 with 1 min slack, 9
    expect(v.rideOf(0, 2).tripId, 'e');
  });

  test('a ride\'s buses are in departure order, the planner\'s own chosen', () {
    final later = LegAlternative([_walk(7, 9), _ride('3', 'e', 9, 12), _walk(12, 14)]);
    final sooner = LegAlternative([_walk(0, 2), _ride('19', 'c', 2, 9), _walk(9, 12)]);
    final v = TripVariants(base(first: [later, sooner]), clock: () => _t0);
    expect([for (var k = 0; k < v.variantCount(0); k++) v.rideOf(0, k).tripId], ['c', 'a', 'e']);
    expect(v.choiceOf(0), 1);
    expect(v.defaults[0], 1);
    expect(v.current.transitLegs.first.tripId, 'a');
  });

  test('leaving at a later time, buses before it are offered, to the left, never chosen', () {
    // Now is 8:00, you said 8:06; the planner's ride (walk 8:00, 88 at 8:04)
    // was found for it. A 3 at 8:05 needs you out at 8:03; one at 8:09 doesn't.
    final early = LegAlternative([_walk(3, 5), _ride('3', 'c', 5, 11), _walk(11, 14)]);
    final ok = LegAlternative([_walk(7, 9), _ride('3', 'e', 9, 12), _walk(12, 14)]);
    final v = TripVariants(base(first: [ok, early]), clock: () => _t0, when: PlanTime(time: _m(6)));
    expect([for (var k = 0; k < v.variantCount(0); k++) v.rideOf(0, k).tripId], ['a', 'c', 'e']);
    expect(v.choiceOf(0), 0); // the planner's, as found
    expect(v.beforeLeave(0, 1), isTrue);
    expect(v.beforeLeave(0, 2), isFalse);
    // Buses already gone (before now) stay out.
    final gone = TripVariants(base(first: [early]), clock: () => _m(6), when: PlanTime(time: _m(8)));
    expect(gone.variantCount(0), 1);
  });

  test('arriving by a time, any alternative still ahead of now is offered', () {
    final early = LegAlternative([_walk(1, 3), _ride('3', 'c', 3, 9), _walk(9, 12)]);
    final v = TripVariants(base(first: [early]), clock: () => _t0, when: PlanTime(time: _m(50), arriveBy: true));
    expect(v.variantCount(0), 2);
  });

  group('the same bus, two stops to get off at', () {
    // The 60 'x' at 20: off at 41 and walk 13 min (home 54), or ride on 6 min
    // to 47 and walk 9 (home 56). As Nomentana/Sannazzaro vs Romagnoli/Talenti.
    final early = LegAlternative([_walk(10, 12), _ride('60', 'x', 20, 41), _walk(41, 54)]);
    final late = LegAlternative([_walk(10, 12), _ride('60', 'x', 20, 47), _walk(47, 56)]);
    DateTime offAt(WalkPolicy p, List<LegAlternative> alts) {
      final v = TripVariants(base(second: alts), clock: () => _t0, policy: p);
      expect(v.variantCount(1), 2); // the 60 'b' and one 'x', not two
      final k = [for (var k = 0; k < 2; k++) k].firstWhere((k) => v.rideOf(1, k).tripId == 'x');
      return v.rideOf(1, k).end;
    }

    test('13 min of walking to arrive 2 min sooner: only if you like walking a lot', () {
      expect(offAt(WalkLiking.notAtAll.policy, [early, late]), _m(47));
      expect(offAt(WalkLiking.aBit.policy, [early, late]), _m(47));
      expect(offAt(WalkLiking.aLot.policy, [late, early]), _m(41)); // whichever the planner lists first
    });

    test('a 10-min walk, 2 min sooner: fine if you like walking a bit', () {
      final early10 = LegAlternative([_walk(10, 12), _ride('60', 'x', 20, 41), _walk(41, 51)]);
      final late53 = LegAlternative([_walk(10, 12), _ride('60', 'x', 20, 47), _walk(47, 53)]);
      expect(offAt(WalkLiking.notAtAll.policy, [early10, late53]), _m(47));
      expect(offAt(WalkLiking.aBit.policy, [early10, late53]), _m(41));
    });

    test('3 min of riding saved, walking 1 min later: as the short-ride rule says', () {
      final early8 = LegAlternative([_walk(10, 12), _ride('60', 'x', 20, 41), _walk(41, 49)]);
      final late3 = LegAlternative([_walk(10, 12), _ride('60', 'x', 20, 44), _walk(44, 48)]);
      expect(offAt(WalkLiking.notAtAll.policy, [early8, late3]), _m(44));
      expect(offAt(WalkLiking.aBit.policy, [early8, late3]), _m(41));
    });

    test('the journey\'s own bus too: its stop moves, and it says so', () {
      // The planner's own 60 'b' gets off early (walk 13); the same bus, to
      // a later stop, is among its alternatives.
      final it = Itinerary(start: _m(0), end: _m(54), transfers: 1, legs: [
        _walk(0, 4), _ride('88', 'a', 4, 10), _walk(10, 12),
        _ride('60', 'b', 20, 41, alts: [LegAlternative([_walk(10, 12), _ride('60', 'b', 20, 47), _walk(47, 56)])]),
        _walk(41, 54),
      ]);
      final v = TripVariants(it, clock: () => _t0, policy: WalkLiking.aBit.policy);
      expect(v.variantCount(1), 1);
      expect(v.current.transitLegs.last.end, _m(47));
      expect(v.ownStopMoved, isTrue);
      expect(TripVariants(it, clock: () => _t0, policy: WalkLiking.aLot.policy).ownStopMoved, isFalse);
    });
  });

  test('alternative identical to the chosen ride is not offered twice', () {
    final same = LegAlternative([_walk(0, 4), _ride('88', 'a', 4, 10), _walk(10, 12)]);
    expect(TripVariants(clock: () => _t0, base(first: [same])).variantCount(0), 1);
  });
}

// Buses of the other journeys listed, added to a journey's rides when it is
// opened (withOtherJourneysRides / openJourney), and the swipe rebuilt on the
// rides a journey uses (variantsFor).
Leg _at(String line, String trip, int a, int b, String from, String to) => Leg(
    mode: 'BUS', transit: true, start: _m(a), end: _m(b), fromName: from, toName: to, from: _p, to: _p,
    points: const [], distanceMeters: 0, routeShortName: line, tripId: trip, fromStopId: from, toStopId: to);
Itinerary _journey(List<Leg> legs) =>
    Itinerary(start: legs.first.start, end: legs.last.end, transfers: legs.where((l) => l.transit).length - 1, legs: legs);

void _otherJourneysTests() {
  // walk 0-4, 88 A>B 4-10, walk 10-12, 60 C>D 15-40, walk 40-43
  Itinerary j() => _journey([_walk(0, 4), _at('88', 'a', 4, 10, 'A', 'B'), _walk(10, 12), _at('60', 'b', 15, 40, 'C', 'D'), _walk(40, 43)]);
  List<String?> alts(Itinerary it, int ride) => [for (final a in it.transitLegs.elementAt(ride).alternatives) a.ride.tripId];

  test('a bus of another journey from the same stops is added, the journey around it as it is', () {
    final other = _journey([_walk(0, 6), _at('88', 'x', 6, 12, 'A', 'B'), _walk(12, 14), _at('60', 'y', 20, 45, 'C', 'D'), _walk(45, 48)]);
    final r = withOtherJourneysRides(j(), [other]);
    expect(alts(r, 0), ['x']);
    expect(alts(r, 1), ['y']);
    expect(r.transitLegs.map((l) => l.tripId), ['a', 'b'], reason: 'its own rides untouched');
  });

  test('not added: another stop, another stop to change at, or a bus that breaks the connection', () {
    final others = [
      _journey([_walk(0, 6), _at('88', 'v', 6, 12, 'A', 'F'), _walk(12, 14), _at('60', 'b2', 22, 45, 'C', 'D'), _walk(45, 48)]), // gets off at F: change elsewhere
      _journey([_walk(0, 6), _at('60', 'u', 16, 41, 'G', 'D'), _walk(41, 44)]), // boards at G
      _journey([_walk(0, 9), _at('60', 'z', 11, 38, 'C', 'D'), _walk(38, 41)]), // leaves C at 11, before the 88 gets you there (12)
    ];
    final r = withOtherJourneysRides(j(), others);
    expect(alts(r, 0), isEmpty);
    expect(alts(r, 1), ['b2'], reason: 'only the 60 leaving C after 12');
  });

  test('on the last ride a bus getting off elsewhere comes with its own walk to the destination', () {
    final other = _journey([_walk(0, 14), _at('60', 'w', 18, 38, 'C', 'E'), _walk(38, 46)]);
    final r = withOtherJourneysRides(j(), [other]);
    final added = r.transitLegs.last.alternatives.single;
    expect(added.ride.tripId, 'w');
    expect(added.legs.last.end, _m(46), reason: "its own walk on from E");
    // Not on a ride before a change: there it must get off where the journey changes.
    final first = _journey([_walk(0, 6), _at('88', 'q', 5, 11, 'A', 'E'), _walk(11, 20)]);
    expect(alts(withOtherJourneysRides(j(), [first]), 0), isEmpty);
  });

  test('a bus of the same line the same way is added, ridden on to where this ride gets off', () {
    Leg h(Leg l, String headsign) => Leg(
        mode: l.mode, transit: true, start: l.start, end: l.end, fromName: l.fromName, toName: l.toName, from: l.from, to: l.to,
        points: const [], distanceMeters: 0, routeShortName: l.routeShortName, tripId: l.tripId, fromStopId: l.fromStopId,
        toStopId: l.toStopId, headsign: headsign);
    // This journey: the 66 from C to D (the last ride, 25 min).
    final mine = _journey([_walk(0, 4), h(_at('66', 'a', 4, 29, 'C', 'D'), 'MARX'), _walk(29, 32)]);
    // Another journey takes a 66 from C only to E, to change there.
    final other = _journey([_walk(0, 8), h(_at('66', 'g', 8, 20, 'C', 'E'), 'MARX'), _walk(20, 22), _at('PL4D', 'p', 25, 40, 'E', 'F'), _walk(40, 45)]);
    final added = withOtherJourneysRides(mine, [other]).transitLegs.single.alternatives.single;
    expect(added.ride.tripId, 'g');
    expect(added.ride.toStopId, 'D', reason: 'ridden on to this ride\'s stop');
    expect(added.ride.end, _m(33), reason: 'leaves at 8, the same 25 min ride');
    // Another line, or the same line the other way: not added.
    final otherWay = _journey([_walk(0, 8), h(_at('66', 'k', 8, 20, 'C', 'E'), 'TERMINI'), _walk(20, 22), _at('PL4D', 'q', 25, 40, 'E', 'F'), _walk(40, 45)]);
    expect(withOtherJourneysRides(mine, [otherWay]).transitLegs.single.alternatives, isEmpty);
  });

  test('opened with the buses added: the same rides chosen, a walked ride still walked', () {
    final other = _journey([_walk(0, 6), _at('88', 'x', 2, 8, 'A', 'B'), _walk(8, 10), _at('60', 'y', 20, 45, 'C', 'D'), _walk(45, 48)]);
    final v = openJourney(j(), [other], clock: () => _t0.subtract(const Duration(minutes: 10)));
    expect(v.current.transitLegs.map((l) => l.tripId), ['a', 'b']);
    expect(v.variantCount(0), greaterThan(1));
    // The same journey with its second ride walked (as the walk rules do).
    final walked = TripVariants(j(), walks: null, walkSlots: {1}, clock: () => _t0.subtract(const Duration(minutes: 10))).current;
    final w = openJourney(walked, [other], clock: () => _t0.subtract(const Duration(minutes: 10)));
    expect(w.current.transitLegs.map((l) => l.tripId), walked.transitLegs.map((l) => l.tripId));
  });

  test('the swipe rebuilt on a journey that misses a connection shows its rides, not the planner\'s', () {
    // The 60 e leaves C at 9, before the 88 gets there: a missed mix.
    final it = _journey([
      _walk(0, 4), _at('88', 'a', 4, 10, 'A', 'B'), _walk(10, 12),
      _at('60', 'b', 15, 40, 'C', 'D').withAlternatives([LegAlternative([_walk(10, 12), _at('60', 'e', 9, 35, 'C', 'D'), _walk(35, 38)])]),
      _walk(40, 43),
    ]);
    final tv = TripVariants(it, clock: () => _t0.subtract(const Duration(minutes: 10)));
    final e = [for (var k = 0; k < tv.variantCount(1); k++) k].firstWhere((k) => !tv.isWalk(1, k) && tv.rideOf(1, k).tripId == 'e');
    tv.restore([tv.choiceOf(0), e]);
    final missed = tv.current.withMissedConnection();
    final again = variantsFor(missed, clock: () => _t0.subtract(const Duration(minutes: 10)));
    expect(again.rideOf(1, again.choiceOf(1)).tripId, 'e');
  });
}
