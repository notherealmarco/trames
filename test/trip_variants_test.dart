import 'package:flutter_test/flutter_test.dart';
import 'package:maplibre_gl/maplibre_gl.dart';
import 'package:roma_transit/backend/backend.dart';
import 'package:roma_transit/backend/preferences.dart';
import 'package:roma_transit/backend/trip_variants.dart';
import 'package:roma_transit/backend/walk_rules.dart';

final _t0 = DateTime(2026, 11, 12, 8);
DateTime _m(int min) => _t0.add(Duration(minutes: min));
const _p = LatLng(41.9, 12.5);

Leg _walk(int a, int b, [String to = '']) => Leg(
  mode: 'WALK',
  transit: false,
  start: _m(a),
  end: _m(b),
  fromName: '',
  toName: to,
  from: _p,
  to: _p,
  points: const [],
  distanceMeters: 100,
);
Leg _ride(String line, String trip, int a, int b, {List<LegAlternative> alts = const []}) => Leg(
  mode: 'BUS',
  transit: true,
  start: _m(a),
  end: _m(b),
  fromName: '',
  toName: '',
  from: _p,
  to: _p,
  points: const [],
  distanceMeters: 0,
  routeShortName: line,
  tripId: trip,
  alternatives: alts,
);

void main() {
  group('buses of the other journeys', _otherJourneysTests);
  group('the fit: a swipe moves the other legs as little as needed, the way it moves', _fitTests);
  group('grey buses before a live one of the line are left out', _ghostTests);

  // walk 0-4, 88 4-10, walk 10-12, 60 15-40, walk 40-43
  Itinerary base({List<LegAlternative> first = const [], List<LegAlternative> second = const []}) => Itinerary(
    start: _m(0),
    end: _m(43),
    transfers: 1,
    legs: [
      _walk(0, 4),
      _ride('88', 'a', 4, 10, alts: first),
      _walk(10, 12),
      _ride('60', 'b', 15, 40, alts: second),
      _walk(40, 43),
    ],
  );

  test('the bus a journey takes stays offered and chosen when its live times make it too short to offer', () {
    // The 61 takes 2 min by the timetable: offered, and swiped to. Live, it
    // takes 0 min (the 83 at Conca d'Oro: 48 s): a ride that short isn't
    // offered, but the one in use stays, chosen, not the bus after it.
    Itinerary withSecond(int end61) => base(
      second: [
        LegAlternative([_walk(10, 13), _ride('61', 'd', 14, end61), _walk(end61, end61 + 5)]),
        LegAlternative([_walk(10, 13), _ride('62', 'e', 16, 38), _walk(38, 41)]),
      ],
    );
    final v = TripVariants(clock: () => _t0, withSecond(16));
    final k61 = [for (var k = 0; k < v.variantCount(1); k++) k]
        .firstWhere((k) => !v.isWalk(1, k) && v.rideOf(1, k).tripId == 'd');
    expect(v.choose(1, k61), isTrue);
    final live = withSecond(14);
    expect(TripVariants(clock: () => _t0, live).variantCount(1), 2, reason: 'a 0-min 61 is not offered to swipe to');
    final ridden = v.current.legs.map((l) => l.tripId == 'd' ? live.legs[3].alternatives.first.ride : l).toList();
    final now = Itinerary(
      start: v.current.start,
      end: v.current.end,
      transfers: 1,
      legs: ridden,
      base: live,
      rideChoices: v.current.rideChoices,
    );
    final w = variantsFor(now, clock: () => _t0);
    expect(w.rideOf(1, w.choiceOf(1)).tripId, 'd');
    expect(w.current.transitLegs.last.tripId, 'd');
  });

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

  test('a bus no mix makes work is not a dot; the bus after it still is', () {
    // The 3 arrives at 14, then 3 min on foot: 17. On the 61 at 13, the
    // second ride would have to move later, and there is no later bus: the
    // 3 is not offered. On the 60 at 15 neither (no bus after 17).
    final late3 = LegAlternative([_walk(4, 6), _ride('3', 'c', 7, 14), _walk(14, 17)]);
    final early61 = LegAlternative([_walk(10, 12), _ride('61', 'd', 13, 35), _walk(35, 38)]);
    final v = TripVariants(
      clock: () => _t0,
      base(first: [late3], second: [early61]),
    );
    expect(v.choose(1, 0), isTrue); // the 61 at 13, before the 60 at 15
    expect(v.dotsOf(0).map((k) => v.rideOf(0, k).tripId), ['a']);
    // Swiped to anyway: the 3 is taken, the other ride stays, and the
    // journey says it doesn't work.
    expect(v.choose(0, 1), isFalse);
    expect(v.current.transitLegs.map((l) => l.tripId), ['c', 'd']);
    expect(v.feasible, isFalse);
  });

  group('a swipe that misses a connection moves the other rides', () {
    // walk 0-4, 88 4-10, walk 10-12, 60 15-40, walk 40-43
    test('a later first bus: the second moves forward to the first one it makes', () {
      final late88 = LegAlternative([_walk(10, 12), _ride('88', 'f', 12, 18), _walk(18, 20)]);
      final at22 = LegAlternative([_walk(18, 20), _ride('60', 'g', 22, 47), _walk(47, 50)]);
      final at30 = LegAlternative([_walk(18, 20), _ride('60', 'h', 30, 55), _walk(55, 58)]);
      final v = TripVariants(
        clock: () => _t0,
        base(first: [late88], second: [at22, at30]),
      );
      expect(v.rideOf(0, 1).tripId, 'f');
      expect(v.choose(0, 1), isTrue);
      expect(v.current.transitLegs.map((l) => l.tripId), ['f', 'g'], reason: 'the 60 at 22, not 30');
      expect(v.adapted, {1});
      expect(v.feasible, isTrue);
    });

    test('an earlier second bus: the first moves back to the last one that makes it', () {
      final early88 = LegAlternative([_walk(0, 1), _ride('88', 'x', 1, 7), _walk(7, 9)]);
      final earlier88 = LegAlternative([_walk(0, 1), _ride('88', 'y', 1, 5), _walk(5, 7)]);
      final at11 = LegAlternative([_walk(9, 11), _ride('61', 'e', 11, 33), _walk(33, 36)]);
      final v = TripVariants(
        clock: () => _t0,
        base(first: [early88, earlier88], second: [at11]),
      );
      expect(v.rideOf(1, 0).tripId, 'e');
      expect(v.choose(1, 0), isTrue);
      // The 88 at 4 gets you there at 12, too late for 11; of those before, the
      // last that makes it.
      expect(v.current.transitLegs.map((l) => l.tripId).last, 'e');
      expect(v.adapted, {0});
      expect(v.feasible, isTrue);
    });

    test('a swipe that keeps the connection moves nothing', () {
      final at22 = LegAlternative([_walk(10, 12), _ride('60', 'g', 22, 47), _walk(47, 50)]);
      final v = TripVariants(clock: () => _t0, base(second: [at22]));
      expect(v.choose(1, 1), isTrue);
      expect(v.adapted, isEmpty);
      expect(v.current.transitLegs.map((l) => l.tripId), ['a', 'g']);
    });
  });

  group('a ride of a minute or less', () {
    // walk, a 1-min ride from A to B, walk. B is ~[meters] from A.
    Itinerary oneMinute(double meters) {
      const a = LatLng(41.9, 12.5);
      final b = LatLng(41.9 + meters / 111320, 12.5);
      Leg at(Leg l, LatLng f, LatLng t) => Leg(
        mode: l.mode,
        transit: l.transit,
        start: l.start,
        end: l.end,
        fromName: '',
        toName: '',
        from: f,
        to: t,
        points: [f, t],
        distanceMeters: 0,
        routeShortName: l.routeShortName,
        tripId: l.tripId,
      );
      return Itinerary(
        start: _m(0),
        end: _m(8),
        transfers: 0,
        legs: [at(_walk(0, 4), a, a), at(_ride('63', 'r', 5, 6), a, b), at(_walk(6, 8), b, b)],
      );
    }

    test('is walked instead when the walk is short', () {
      final v = TripVariants(oneMinute(300), clock: () => _t0, policy: WalkLiking.aBit.policy);
      expect(v.hasHidden, isTrue);
    });

    test('stays when walking it is longer than the setting accepts (broken times)', () {
      // ~2.5 km: about 39 min on foot, over the 12 of "a bit".
      expect(TripVariants(oneMinute(2500), clock: () => _t0, policy: WalkLiking.aBit.policy).hasHidden, isFalse);
      // "A lot" has no time limit: walked, as before.
      expect(TripVariants(oneMinute(2500), clock: () => _t0, policy: WalkLiking.aLot.policy).hasHidden, isTrue);
    });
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
    final v = TripVariants(
      base(first: [ok, early]),
      clock: () => _t0,
      when: PlanTime(time: _m(6)),
    );
    expect([for (var k = 0; k < v.variantCount(0); k++) v.rideOf(0, k).tripId], ['a', 'c', 'e']);
    expect(v.choiceOf(0), 0); // the planner's, as found
    expect(v.beforeLeave(0, 1), isTrue);
    expect(v.beforeLeave(0, 2), isFalse);
    // Buses already gone (before now) stay out.
    final gone = TripVariants(
      base(first: [early]),
      clock: () => _m(6),
      when: PlanTime(time: _m(8)),
    );
    expect(gone.variantCount(0), 1);
  });

  test('arriving by a time, any alternative still ahead of now is offered', () {
    final early = LegAlternative([_walk(1, 3), _ride('3', 'c', 3, 9), _walk(9, 12)]);
    final v = TripVariants(
      base(first: [early]),
      clock: () => _t0,
      when: PlanTime(time: _m(50), arriveBy: true),
    );
    expect(v.variantCount(0), 2);
  });

  group('the same bus, two stops to get off at', () {
    // The 60 'x' at 20: off at 41 and walk 13 min (home 54), or ride on 6 min
    // to 47 and walk 9 (home 56). As Nomentana/Sannazzaro vs Romagnoli/Talenti.
    final early = LegAlternative([_walk(10, 12), _ride('60', 'x', 20, 41), _walk(41, 54)]);
    final late = LegAlternative([_walk(10, 12), _ride('60', 'x', 20, 47), _walk(47, 56)]);
    DateTime offAt(WalkPolicy p, List<LegAlternative> alts) {
      final v = TripVariants(
        base(second: alts),
        clock: () => _t0,
        policy: p,
      );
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
      final it = Itinerary(
        start: _m(0),
        end: _m(54),
        transfers: 1,
        legs: [
          _walk(0, 4),
          _ride('88', 'a', 4, 10),
          _walk(10, 12),
          _ride(
            '60',
            'b',
            20,
            41,
            alts: [
              LegAlternative([_walk(10, 12), _ride('60', 'b', 20, 47), _walk(47, 56)]),
            ],
          ),
          _walk(41, 54),
        ],
      );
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
// opened (withOtherJourneysRides / withAllRides), and the swipe rebuilt on the
// rides a journey uses (variantsFor).
Leg _at(String line, String trip, int a, int b, String from, String to) => Leg(
  mode: 'BUS',
  transit: true,
  start: _m(a),
  end: _m(b),
  fromName: from,
  toName: to,
  from: _p,
  to: _p,
  points: const [],
  distanceMeters: 0,
  routeShortName: line,
  tripId: trip,
  fromStopId: from,
  toStopId: to,
);
Itinerary _journey(List<Leg> legs) => Itinerary(
  start: legs.first.start,
  end: legs.last.end,
  transfers: legs.where((l) => l.transit).length - 1,
  legs: legs,
);

void _otherJourneysTests() {
  // walk 0-4, 88 A>B 4-10, walk 10-12, 60 C>D 15-40, walk 40-43
  Itinerary j() => _journey([
    _walk(0, 4),
    _at('88', 'a', 4, 10, 'A', 'B'),
    _walk(10, 12),
    _at('60', 'b', 15, 40, 'C', 'D'),
    _walk(40, 43),
  ]);
  List<String?> alts(Itinerary it, int ride) => [
    for (final a in it.transitLegs.elementAt(ride).alternatives) a.ride.tripId,
  ];

  test('a bus of another journey from the same stops is added, the journey around it as it is', () {
    final other = _journey([
      _walk(0, 6),
      _at('88', 'x', 6, 12, 'A', 'B'),
      _walk(12, 14),
      _at('60', 'y', 20, 45, 'C', 'D'),
      _walk(45, 48),
    ]);
    final r = withOtherJourneysRides(j(), [other]);
    expect(alts(r, 0), ['x']);
    expect(alts(r, 1), ['y']);
    expect(r.transitLegs.map((l) => l.tripId), ['a', 'b'], reason: 'its own rides untouched');
  });

  test('not added: another stop, another stop to change at', () {
    final others = [
      _journey([
        _walk(0, 6),
        _at('88', 'w', 6, 12, 'A', 'F'),
        _walk(12, 14),
        _at('60', 'g2', 22, 45, 'G', 'D'),
        _walk(45, 48),
      ]), // changes at G
      _journey([_walk(0, 6), _at('60', 'u', 16, 41, 'G', 'D'), _walk(41, 44)]), // boards at G
    ];
    final r = withOtherJourneysRides(j(), others);
    expect(alts(r, 0), isEmpty);
    expect(alts(r, 1), isEmpty);
  });

  test('a bus no ride before gets you to is added, but is not a dot', () {
    // The 60 z leaves C at 11, before any 88 gets you there (12).
    final other = _journey([_walk(0, 9), _at('60', 'z', 11, 38, 'C', 'D'), _walk(38, 41)]);
    expect(alts(withOtherJourneysRides(j(), [other]), 1), ['z'], reason: 'whether it connects is the swipe\'s call');
    final v = variantsFor(withAllRides(j(), [other]), clock: () => _t0.subtract(const Duration(minutes: 10)));
    expect(
      [
        for (final k in v.dotsOf(1))
          if (!v.isWalk(1, k)) v.rideOf(1, k).tripId,
      ],
      ['b'],
    );
  });

  test('a bus getting off elsewhere is added when its journey changes at the same stop, with its walk there', () {
    // The 88 to F, then 2 min on foot to C, where this journey changes too.
    final other = _journey([
      _walk(0, 6),
      _at('88', 'v', 6, 12, 'A', 'F'),
      _walk(12, 14),
      _at('60', 'b2', 22, 45, 'C', 'D'),
      _walk(45, 48),
    ]);
    final r = withOtherJourneysRides(j(), [other]);
    final added = r.transitLegs.first.alternatives.single;
    expect(added.ride.tripId, 'v');
    expect(added.ride.toStopId, 'F', reason: 'it gets off where it does');
    expect(added.legs.last.end, _m(14), reason: 'with its own walk to the change');
    expect(alts(r, 1), ['b2'], reason: 'the 60 leaving C after the 88 gets you there');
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
      mode: l.mode,
      transit: true,
      start: l.start,
      end: l.end,
      fromName: l.fromName,
      toName: l.toName,
      from: l.from,
      to: l.to,
      points: const [],
      distanceMeters: 0,
      routeShortName: l.routeShortName,
      tripId: l.tripId,
      fromStopId: l.fromStopId,
      toStopId: l.toStopId,
      headsign: headsign,
    );
    // This journey: the 66 from C to D (the last ride, 25 min).
    final mine = _journey([_walk(0, 4), h(_at('66', 'a', 4, 29, 'C', 'D'), 'MARX'), _walk(29, 32)]);
    // Another journey takes a 66 from C only to E, to change there.
    final other = _journey([
      _walk(0, 8),
      h(_at('66', 'g', 8, 20, 'C', 'E'), 'MARX'),
      _walk(20, 22),
      _at('PL4D', 'p', 25, 40, 'E', 'F'),
      _walk(40, 45),
    ]);
    final added = withOtherJourneysRides(mine, [other]).transitLegs.single.alternatives.single;
    expect(added.ride.tripId, 'g');
    expect(added.ride.toStopId, 'D', reason: 'ridden on to this ride\'s stop');
    expect(added.ride.end, _m(33), reason: 'leaves at 8, the same 25 min ride');
    // Another line, or the same line the other way: not added.
    final otherWay = _journey([
      _walk(0, 8),
      h(_at('66', 'k', 8, 20, 'C', 'E'), 'TERMINI'),
      _walk(20, 22),
      _at('PL4D', 'q', 25, 40, 'E', 'F'),
      _walk(40, 45),
    ]);
    expect(withOtherJourneysRides(mine, [otherWay]).transitLegs.single.alternatives, isEmpty);
  });

  test('opened with the buses added: the same rides chosen, a walked ride still walked', () {
    final other = _journey([
      _walk(0, 6),
      _at('88', 'x', 2, 8, 'A', 'B'),
      _walk(8, 10),
      _at('60', 'y', 20, 45, 'C', 'D'),
      _walk(45, 48),
    ]);
    final v = variantsFor(withAllRides(j(), [other]), clock: () => _t0.subtract(const Duration(minutes: 10)));
    expect(v.current.transitLegs.map((l) => l.tripId), ['a', 'b']);
    expect(v.variantCount(0), greaterThan(1));
    // The same journey with its second ride walked (as the walk rules do).
    final walked = TripVariants(
      j(),
      walks: null,
      walkSlots: {1},
      clock: () => _t0.subtract(const Duration(minutes: 10)),
    ).current;
    final w = variantsFor(withAllRides(walked, [other]), clock: () => _t0.subtract(const Duration(minutes: 10)));
    expect(w.current.transitLegs.map((l) => l.tripId), walked.transitLegs.map((l) => l.tripId));
  });

  test('the swipe rebuilt on a journey that misses a connection shows its rides, not the planner\'s', () {
    // The 60 e leaves C at 9, before the 88 gets there: a missed mix.
    final it = _journey([
      _walk(0, 4),
      _at('88', 'a', 4, 10, 'A', 'B'),
      _walk(10, 12),
      _at('60', 'b', 15, 40, 'C', 'D').withAlternatives([
        LegAlternative([_walk(10, 12), _at('60', 'e', 9, 35, 'C', 'D'), _walk(35, 38)]),
      ]),
      _walk(40, 43),
    ]);
    final tv = TripVariants(it, clock: () => _t0.subtract(const Duration(minutes: 10)));
    final e = [for (var k = 0; k < tv.variantCount(1); k++) k]
        .firstWhere((k) => !tv.isWalk(1, k) && tv.rideOf(1, k).tripId == 'e');
    tv.restore([tv.choiceOf(0), e]);
    final missed = tv.current.withMissedConnection();
    final again = variantsFor(missed, clock: () => _t0.subtract(const Duration(minutes: 10)));
    expect(again.rideOf(1, again.choiceOf(1)).tripId, 'e');
  });
}

/// A walk router that knows one walk: [minutes] long.
class _Router implements WalkRouter {
  _Router(this.minutes);
  final int minutes;
  @override
  Future<WalkRoute?> walk(LatLng from, LatLng to) async => WalkRoute(
    duration: Duration(minutes: minutes),
    distanceMeters: minutes * 70.0,
    points: [from, to],
  );
}

List<String?> _trips(TripVariants v) => [for (final l in v.current.transitLegs) l.tripId];
int _variant(TripVariants v, int slot, String trip) =>
    [for (var k = 0; k < v.variantCount(slot); k++) k]
        .firstWhere((k) => !v.isWalk(slot, k) && v.rideOf(slot, k).tripId == trip);

/// [ride] with [before] minutes on foot to it and [after] on from it.
LegAlternative _alt(Leg ride, {int before = 0, int after = 0}) {
  final (a, b) = (ride.start.difference(_t0).inMinutes, ride.end.difference(_t0).inMinutes);
  return LegAlternative([_walk(a - before, a), ride, _walk(b, b + after)]);
}

void _fitTests() {
  // San Pietro to Colosseo, the times shifted: the 64 at 7 gets to Ara
  // Coeli at 21, the 62 at 5 only at 24 (it leaves sooner, arrives later).
  // Then the 51 at 21 or the 85 at 26.
  Itinerary sanPietro() => Itinerary(
    start: _m(0),
    end: _m(33),
    transfers: 1,
    legs: [
      _walk(0, 7),
      _ride('64', 'a', 7, 21, alts: [_alt(_ride('62', 'p', 5, 24), before: 5)]),
      _walk(21, 21),
      _ride('51', 'b', 21, 29, alts: [_alt(_ride('85', 'q', 26, 34), after: 4)]),
      _walk(29, 33),
    ],
  );

  test('a bus that leaves sooner but arrives later: the leg after it moves later', () {
    final v = TripVariants(sanPietro(), clock: () => _t0);
    final p = _variant(v, 0, 'p');
    expect(v.dotsOf(0), contains(p), reason: 'the 62 gives a journey that works');
    expect(v.choose(0, p), isTrue);
    expect(_trips(v), ['p', 'q'], reason: 'the 62 at 5, then the 85 at 26');
    expect(v.adapted, {1});
  });

  test('a later bus on the leg after: the leg before may take a bus that leaves later but gets there sooner', () {
    // Ponte Mammolo to Tiburtina: the 163 at 56 gets there at 74, the P30
    // at 61 at 68. On the 163 and the MEB at 81, the MEB at 72 is offered:
    // the first leg moves to the P30.
    final it = Itinerary(
      start: _m(50),
      end: _m(85),
      transfers: 1,
      legs: [
        _walk(50, 56),
        _ride('163', 'a', 56, 74, alts: [_alt(_ride('P30', 'p', 61, 68), before: 6, after: 2)]),
        _walk(74, 76),
        _ride('MEB', 'm', 81, 83, alts: [_alt(_ride('MEB', 'e', 72, 74), before: 2, after: 2)]),
        _walk(83, 85),
      ],
    );
    final v = TripVariants(it, clock: () => _m(40));
    final e = _variant(v, 1, 'e');
    expect(v.dotsOf(1), contains(e));
    expect(v.choose(1, e), isTrue);
    expect(_trips(v), ['p', 'e']);
  });

  test('when the first bus that connects leads nowhere, the closest mix that works', () {
    // Swiped to the A at 14 (there at 18): the B at 12 is missed. The first
    // B that connects, at 19, is slow (40): no C after it. The B at 21
    // gets there at 25, in time for the C at 27.
    final it = Itinerary(
      start: _m(0),
      end: _m(31),
      transfers: 2,
      legs: [
        _walk(0, 2),
        _ride('A', 'a0', 2, 10, alts: [_alt(_ride('A', 'a1', 14, 18), before: 2, after: 1)]),
        _walk(10, 11),
        _ride(
          'B',
          'b0',
          12,
          20,
          alts: [_alt(_ride('B', 'b1', 19, 40), after: 1), _alt(_ride('X', 'b2', 21, 25), after: 1)],
        ),
        _walk(20, 21),
        _ride('C', 'c0', 22, 30, alts: [_alt(_ride('C', 'c1', 27, 35), after: 1)]),
        _walk(30, 31),
      ],
    );
    final v = TripVariants(it, clock: () => _t0);
    expect(v.choose(0, _variant(v, 0, 'a1')), isTrue);
    expect(_trips(v), ['a1', 'b2', 'c1']);
    expect(v.adapted, {1, 2});
  });

  test('walking is never added: a bus that only works walking the leg after is not offered', () {
    // The 88 at 30 gets there at 36; no 60 after it. The 60 leg could be
    // walked, but the swipe doesn't walk it for you.
    final it = base2(firstAlts: [_alt(_ride('88', 'f', 30, 36), before: 2, after: 2)]);
    final v = TripVariants(it, walks: WalkCache(_Router(10)), clock: () => _t0);
    final f = _variant(v, 0, 'f');
    expect(v.walkIndex(1), isNotNull);
    expect(v.dotsOf(0), isNot(contains(f)));
    expect(v.choose(0, f), isFalse);
    expect(v.isWalk(1, v.choiceOf(1)), isFalse, reason: 'the 60 stays a ride');
  });

  test('a walked leg may become a ride again', () async {
    // The middle leg is walked: 20 min. Swiped to the A at 20 (there at
    // 28), walking gets you to the C at 46 at 48, too late: the B at 29
    // (there at 33) makes it.
    const far = LatLng(41.91, 12.51);
    Leg at(Leg l, LatLng from, LatLng to) => Leg(
      mode: l.mode,
      transit: l.transit,
      start: l.start,
      end: l.end,
      fromName: '',
      toName: '',
      from: from,
      to: to,
      points: const [],
      distanceMeters: l.distanceMeters,
      routeShortName: l.routeShortName,
      tripId: l.tripId,
      alternatives: l.alternatives,
    );
    final it = Itinerary(
      start: _m(0),
      end: _m(52),
      transfers: 2,
      legs: [
        _walk(0, 2),
        _ride('A', 'a0', 2, 10, alts: [_alt(_ride('A', 'a1', 20, 28), before: 2)]),
        at(_walk(10, 11), _p, _p),
        at(
          _ride(
            'B',
            'b0',
            12,
            15,
            alts: [
              LegAlternative([_walk(28, 29), at(_ride('B', 'b1', 29, 33), _p, far), at(_walk(33, 34), far, far)]),
            ],
          ),
          _p,
          far,
        ),
        at(_walk(15, 16), far, far),
        at(_ride('C', 'c0', 46, 51), far, far),
        _walk(51, 52),
      ],
    );
    final cache = WalkCache(_Router(20));
    await cache.fetch([(_p, far)]);
    final v = TripVariants(it, walks: cache, walkSlots: {1}, clock: () => _t0);
    expect(v.isWalk(1, v.choiceOf(1)), isTrue);
    expect(v.choose(0, _variant(v, 0, 'a1')), isTrue);
    expect(_trips(v), ['a1', 'b1', 'c0']);
  });
}

/// walk 0-4, 88 4-10, walk 10-12, 60 15-40, walk 40-43.
Itinerary base2({List<LegAlternative> firstAlts = const []}) => Itinerary(
  start: _m(0),
  end: _m(43),
  transfers: 1,
  legs: [
    _walk(0, 4),
    _ride('88', 'a', 4, 10, alts: firstAlts),
    _walk(10, 12),
    _ride('60', 'b', 15, 40),
    _walk(40, 43),
  ],
);

void _ghostTests() {
  // The 60 at 15 (grey), then 60s at 20 (grey), 25 (yellow), 30 (grey), 35
  // (green), 40 (grey); a 61 at 18 (grey). Live: 25 and 35.
  final live = {'y25', 'g35'};
  bool isLive(Leg l) => live.contains(l.tripId);
  Itinerary journey(String own, int at) => Itinerary(
    start: _m(0),
    end: _m(at + 30),
    transfers: 0,
    legs: [
      _walk(at - 4, at),
      _ride(
        '60',
        own,
        at,
        at + 25,
        alts: [
          for (final (id, t, line) in [
            ('a15', 15, '60'),
            ('b20', 20, '60'),
            ('y25', 25, '60'),
            ('c30', 30, '60'),
            ('g35', 35, '60'),
            ('d40', 40, '60'),
            ('e18', 18, '61'),
          ])
            if (id != own) _alt(_ride(line, id, t, t + 25), before: 4, after: 5),
        ],
      ),
      _walk(at + 25, at + 30),
    ],
  );
  List<String?> buses(Itinerary it) => [
    for (final l in (it.base ?? it).transitLegs) ...[l.tripId, for (final a in l.alternatives) a.ride.tripId],
  ];

  test('every grey of the line before its last live bus there goes; later greys and other lines stay', () {
    final it = withoutGhosts(journey('y25', 25), ghostRides([journey('y25', 25)], isLive));
    expect(buses(it), ['y25', 'g35', 'd40', 'e18']);
  });

  test('a journey on one takes the next bus of the same stretch, composed again', () {
    final it = withoutGhosts(journey('b20', 20), ghostRides([journey('b20', 20)], isLive), clock: () => _t0);
    expect(it.transitLegs.single.tripId, 'y25');
    expect(it.start, _m(21), reason: 'the walk to it: 4 min before 25');
    expect(buses(it), ['y25', 'g35', 'd40', 'e18']);
  });

  test('a journey on one takes the next bus of the line even if it gets off elsewhere, with its walk', () {
    // The grey 60 at 10 from A to B; the live 60 at 20 is listed from A to
    // C only, then 8 min on foot.
    final it = _journey([
      _walk(6, 10),
      _at('60', 'grey', 10, 30, 'A', 'B').withAlternatives([
        LegAlternative([_walk(16, 20), _at('60', 'live', 20, 38, 'A', 'C'), _walk(38, 46)]),
      ]),
      _walk(30, 33),
    ]);
    final out = withoutGhosts(it, ghostRides([it], (l) => l.tripId == 'live'), clock: () => _t0);
    expect(out.transitLegs.single.tripId, 'live');
    expect(out.transitLegs.single.toStopId, 'C');
    expect(out.end, _m(46), reason: 'its own walk on from C');
  });

  test('with no live bus of the line, nothing goes', () {
    final it = journey('b20', 20);
    expect(identical(withoutGhosts(it, ghostRides([it], (_) => false)), it), isTrue);
  });
}
