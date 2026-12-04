import 'package:flutter_test/flutter_test.dart';
import 'package:maplibre_gl/maplibre_gl.dart';
import 'package:roma_transit/backend/backend.dart';
import 'package:roma_transit/backend/preferences.dart';
import 'package:roma_transit/backend/route_search.dart';

final _t0 = DateTime.now().add(const Duration(minutes: 5));
DateTime _m(int min) => _t0.add(Duration(minutes: min));
const _p = LatLng(41.9, 12.5);

Leg _walk(int a, int b) => Leg(
  mode: 'WALK',
  transit: false,
  start: _m(a),
  end: _m(b),
  fromName: '',
  toName: '',
  from: _p,
  to: _p,
  points: const [],
  distanceMeters: 100,
);
Leg _ride(String line, String trip, int a, int b) => Leg(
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
  fromStopId: 'stop of the $line',
); // each line its stop: different lines are different rows
Itinerary _it(List<Leg> legs) => Itinerary(
  start: legs.first.start,
  end: legs.last.end,
  legs: legs,
  transfers: legs.where((l) => l.transit).length - 1,
);

class _FakePlanner implements TripPlanner {
  _FakePlanner(this.byProfile);
  final List<List<Itinerary>> byProfile;
  var _call = 0;
  @override
  Future<List<Itinerary>> plan(LatLng from, LatLng to, {PlanOptions options = const PlanOptions()}) async =>
      byProfile[_call++ % byProfile.length];
}

void main() {
  _reachTests();
  _missedTests();
  _sensibleTests();
  _moreChangesThanLiveTests();
  _farFromBestArrivalTests();
  test('merges profiles, dedupes the same trip, groups by line sequence and tags', () async {
    final fast = _it([_walk(0, 4), _ride('211', 'a', 4, 10), _ride('MEB', 'b', 12, 30), _walk(30, 34)]);
    final fastAgainMoreWalk = _it([_walk(0, 8), _ride('211', 'a', 4, 10), _ride('MEB', 'b', 12, 30), _walk(30, 40)]);
    final fastLater = _it([_walk(10, 14), _ride('211', 'c', 14, 20), _ride('MEB', 'd', 22, 40), _walk(40, 44)]);
    final direct = _it([_walk(0, 2), _ride('60', 'e', 2, 45), _walk(45, 46)]);
    final search = RouteSearch(
      _FakePlanner([
        [fast, fastLater],
        [fastAgainMoreWalk, direct],
        [],
      ]),
    );

    final groups = await search.search(_p, _p);

    expect(groups.map((g) => g.signature), ['211 › MEB', '60']);
    expect(groups.first.options, hasLength(2)); // duplicate trip merged
    expect(groups.first.best.walkMinutes, 8); // kept the version with less walking
    expect(groups.first.tags, {RouteTag.fastest});
    expect(groups[1].tags, {RouteTag.fewestChanges, RouteTag.leastWalking});
  });

  test('one failing profile does not lose the others; all failing rethrows', () async {
    final ok = _it([_walk(0, 2), _ride('60', 'e', 2, 45)]);
    final planner = _ThrowingPlanner([ok]);
    expect(await RouteSearch(planner).search(_p, _p), hasLength(1));
    expect(() => RouteSearch(_ThrowingPlanner(null)).search(_p, _p), throwsException);
  });
}

class _ThrowingPlanner implements TripPlanner {
  _ThrowingPlanner(this.okResult);
  final List<Itinerary>? okResult;
  var _call = 0;
  @override
  Future<List<Itinerary>> plan(LatLng from, LatLng to, {PlanOptions options = const PlanOptions()}) async {
    if (okResult != null && _call++ == 0) return okResult!;
    throw Exception('boom');
  }
}

void _reachTests() {
  // _t0 is 5 min from now.
  test('first bus still coming but its stop out of reach: listed where it is, not as missed (you may run)', () {
    final search = RouteSearch(_FakePlanner(const []));
    // An 8 min walk to a bus leaving in 5: you should have left 3 min ago.
    final late = _it([_walk(-8, 0), _ride('60', 'a', 0, 20), _walk(20, 22)]);
    final fine = _it([_walk(-4, 0), _ride('62', 'c', 0, 30), _walk(30, 32)]);
    final groups = search.group([late, fine]);
    expect({for (final g in groups) g.signature: g.best.missedConnection}, {'60': false, '62': false});
    expect(groups.first.signature, '60', reason: 'in its place: it arrives first');
    expect(late.lateForFirstRide(DateTime.now()), isTrue);
    expect(fine.lateForFirstRide(DateTime.now()), isFalse);
  });

  test('its bus gone by: on the next bus of that ride you can catch, else left out', () {
    final search = RouteSearch(_FakePlanner(const []));
    // The 61 left 6 min ago; the next one leaves in 15 (minute 10).
    final next = LegAlternative([_walk(8, 10), _ride('61', 'd', 10, 31), _walk(31, 33)]);
    final gone = _it([
      _walk(-13, -11),
      _ride('61', 'b', -11, 10).withAlternatives([next]),
      _walk(10, 12),
    ]);
    final groups = search.group([gone]);
    expect(groups.single.best.transitLegs.single.tripId, 'd');
    expect(gone.lateForFirstRide(DateTime.now()), isFalse);
    final alone = _it([_walk(-13, -11), _ride('61', 'b', -11, 10), _walk(10, 12)]);
    expect(search.group([alone]), isEmpty);
  });
}

void _missedTests() {
  test('a missed journey joins the row of its lines, never ahead of one that works', () {
    final search = RouteSearch(_FakePlanner(const []));
    final missed = _it([_walk(0, 4), _ride('60', 'a', 4, 20), _walk(20, 22)]).withMissedConnection();
    final next = _it([_walk(10, 14), _ride('60', 'b', 14, 30), _walk(30, 32)]);
    final groups = search.group([missed, next]);
    expect(groups.single.best, same(next));
    expect(groups.single.options, hasLength(2));
    expect(groups.single.tags, contains(RouteTag.fastest));
  });

  test('a row with only missed journeys is never the fastest', () {
    final search = RouteSearch(_FakePlanner(const []));
    final missed = _it([_walk(0, 4), _ride('60', 'a', 4, 20), _walk(20, 22)]).withMissedConnection();
    final other = _it([_walk(10, 14), _ride('62', 'b', 14, 30), _walk(30, 32)]);
    final groups = search.group([missed, other]);
    expect(groups.firstWhere((g) => !g.best.missedConnection).tags, contains(RouteTag.fastest));
    expect(groups.firstWhere((g) => g.best.missedConnection).tags, isEmpty);
  });
}

void _sensibleTests() {
  // Nomentana/Regina Margherita to Jacopone, 19:46: the 66 (or the 60 from
  // the same stop) gets there at 20:17 walking 4 min; the 60 from Porta Pia
  // (7 min on foot, then 10) at 20:54.
  final sixty = LegAlternative([_walk(0, 2), ride2('60', 's', 2, 27, 'NOMENTANA'), _walk(27, 31)]);
  final near = _it([
    _walk(0, 2),
    ride2('66', 'n', 2, 27, 'NOMENTANA').withAlternatives([sixty]),
    _walk(27, 31),
  ]);
  Itinerary portaPia(int ride, int there) =>
      _it([_walk(10, 17), ride2('60', 'p', 17, ride, 'PORTA PIA'), _walk(ride, there)]);

  test('the same lines from a stop farther away, arriving no sooner: left out', () {
    final groups = RouteSearch(_FakePlanner(const [])).group([near, portaPia(58, 68)]);
    expect([for (final g in groups) g.best.transitLegs.single.tripId], ['n']);
  });

  test('the same lines from another stop, leaving sooner for the same arrival and walk: left out', () {
    // The 90 at 20:03 then the 343 from Tirreno/Sempione, and the 90 at
    // 20:09 then the 343 from Maiella/Sempione: both 5 min on foot, there
    // at 20:37.
    Itinerary two(String trip, int leave, String stop) => _it([
      _walk(leave, leave + 2),
      ride2('90', '90$trip', leave + 2, leave + 14, 'NOMENTANA'),
      _walk(leave + 14, leave + 15),
      ride2('343', '343$trip', 30, 40, stop),
      _walk(40, 42),
    ]);
    final early = two('a', 3, 'TIRRENO'), late = two('b', 9, 'MAIELLA');
    final groups = RouteSearch(_FakePlanner(const [])).group([early, late]);
    expect([for (final g in groups) g.best.transitLegs.first.tripId], ['90b']);
    // Leaving at the same time too: nothing is worse, both stay.
    expect(RouteSearch(_FakePlanner(const [])).group([two('a', 9, 'TIRRENO'), late]), hasLength(2));
    // Leaving later and arriving later, walking as much: another departure, both stay.
    Itinerary later(String trip, int leave, int there, String stop) => _it([
      _walk(leave, leave + 2),
      ride2('90', '90$trip', leave + 2, leave + 14, 'NOMENTANA'),
      _walk(leave + 14, leave + 15),
      ride2('343', '343$trip', leave + 20, there - 2, stop),
      _walk(there - 2, there),
    ]);
    expect(
      RouteSearch(_FakePlanner(const [])).group([later('a', 3, 42, 'TIRRENO'), later('b', 9, 48, 'MAIELLA')]),
      hasLength(2),
    );
  });

  test('kept when it gets you there sooner, or its lines are others', () {
    expect(RouteSearch(_FakePlanner(const [])).group([near, portaPia(20, 28)]), hasLength(2));
    final other = _it([_walk(10, 17), ride2('62', 'x', 17, 58, 'PORTA PIA'), _walk(58, 68)]);
    expect(RouteSearch(_FakePlanner(const [])).group([near, other]), hasLength(2));
  });
}

Leg ride2(String line, String trip, int a, int b, String stop) => Leg(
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
  fromStopId: stop,
);

void _moreChangesThanLiveTests() {
  // "Balanced" (a change costs max(5 min, 25% of the trip)), "a bit" of
  // walking (5 min). The 60 straight there, all live: on foot 5 + 5 min,
  // there at 40.
  final search = RouteSearch(
    _FakePlanner(const []),
    rank: RoutePreference.balanced.rank,
    policy: WalkLiking.aBit.policy,
  );
  final live = _it([_walk(0, 5), _ride('60', 'f', 5, 35), _walk(35, 40)]);
  // A then B, timetable only: one change more.
  Itinerary change({int first = 3, int off = 33, int there = 37}) =>
      _it([_walk(0, first), _ride('A', 'a', first, 15), _walk(15, 16), _ride('B', 'b', 18, off), _walk(off, there)]);
  int onlyLive(Leg l) => l.tripId == 'f' ? 2 : 0;
  HiddenReason? why(List<RouteGroup> groups, String trip) =>
      groups.firstWhere((g) => g.best.transitLegs.first.tripId == trip).hiddenBecause;

  test('one change more next to a journey all live, not worth it: under "show more", with why', () {
    // There at 37, 3 min sooner where the change costs 10 (25% of 37 min);
    // on foot 8 min, 2 less than the 60's 10.
    final groups = search.group([live, change()], sureness: onlyLive);
    final r = why(groups, 'a');
    expect(r, isA<MoreChangesThanLive>());
    expect(((r as MoreChangesThanLive).lines, r.arrival, r.changesSaved), ('60', _m(40), 1));
    expect(why(groups, 'f'), isNull);
    expect(groups, hasLength(2), reason: 'moved, never left out');
  });

  test('listed when it gets you there sooner than the change costs, or walks enough less', () {
    // There at 28: 12 min sooner, the change costs 7 (25% of 28).
    expect(why(search.group([live, change(off: 24, there: 28)], sureness: onlyLive), 'a'), isNull);
    // On foot 4 min: 6 less than the 60, "a bit" asks 5.
    expect(why(search.group([live, change(first: 1, there: 35)], sureness: onlyLive), 'a'), isNull);
  });

  test('judged next to journeys not live too', () {
    final r = why(search.group([live, change()], sureness: (_) => 0), 'a');
    expect(r, isA<MoreChangesThanLive>());
    expect(((r as MoreChangesThanLive).lines, r.arrival, r.changesSaved), ('60', _m(40), 1));
  });

  test('listed when it is all live itself, or without knowing what is live', () {
    expect(why(search.group([live, change()], sureness: (_) => 2), 'a'), isNull);
    expect(why(search.group([live, change()]), 'a'), isNull);
  });

  test('judged from the fewest changes up, next to the journeys still listed only', () {
    // Two changes, there at 38, on foot 5 min: 3 less than A > B (under
    // "show more" next to the 60), 5 less than the 60 ("a bit" asks 5).
    final two = _it([
      _walk(0, 1), _ride('X', 'x', 1, 12), _walk(12, 13), _ride('Y', 'y', 14, 24), //
      _walk(24, 25), _ride('Z', 'z', 26, 36), _walk(36, 38),
    ]);
    final groups = search.group([live, change(), two], sureness: (_) => 0);
    expect(why(groups, 'a'), isA<MoreChangesThanLive>());
    expect(why(groups, 'x'), isNull, reason: 'A > B is under "show more": only the 60 judges it');
  });

  test('judged only next to journeys at least as sure', () {
    // A then B predicted, the 60 timetable only: the 60 may not come.
    int predicted(Leg l) => l.tripId == 'f' ? 0 : 1;
    expect(why(search.group([live, change()], sureness: predicted), 'a'), isNull);
    // The 60 predicted too, A then B timetable only: under "show more".
    int surer(Leg l) => l.tripId == 'f' ? 1 : 0;
    expect(why(search.group([live, change()], sureness: surer), 'a'), isA<MoreChangesThanLive>());
  });

  test('walking compared with the journey it loses to', () {
    // One change, there at 35 (the change costs 9), on foot 4 min.
    final one = _it([_walk(0, 1), _ride('A', 'a', 1, 15), _walk(15, 16), _ride('B', 'b', 18, 33), _walk(33, 35)]);
    // The 60 there at 37, on foot 13 min: 9 more. The 70 there at 60, on
    // foot 2 min: too late to matter.
    final far = _it([_walk(0, 8), _ride('60', 'f', 8, 32), _walk(32, 37)]);
    final late = _it([_walk(0, 1), _ride('70', 'd', 1, 59), _walk(59, 60)]);
    expect(why(search.group([one, far, late], sureness: (_) => 0), 'a'), isNull);
  });
}

void _farFromBestArrivalTests() {
  final search = RouteSearch(
    _FakePlanner(const []),
    rank: RoutePreference.balanced.rank,
    policy: WalkLiking.aBit.policy,
  );
  // One bus each, its own line: the first there at 30.
  Itinerary bus(String trip, int leave, int there) =>
      _it([_walk(leave, leave + 2), _ride(trip, trip, leave + 2, there - 2), _walk(there - 2, there)]);
  int none(Leg l) => 0;
  HiddenReason? why(List<RouteGroup> groups, String trip) =>
      groups.firstWhere((g) => g.best.transitLegs.first.tripId == trip).hiddenBecause;

  test('leaving now: more than 30 min after the first to arrive, under "show more", unless all live', () {
    final groups = search.group([bus('a', 0, 30), bus('b', 5, 60), bus('c', 10, 61)], sureness: none);
    expect(why(groups, 'a'), isNull);
    expect(why(groups, 'b'), isNull, reason: '30 min after: still listed');
    final r = why(groups, 'c');
    expect(r, isA<FarFromBestArrival>());
    expect(((r as FarFromBestArrival).best, r.arriveBy), (_m(30), false));
    expect(groups, hasLength(3), reason: 'moved, never left out');
    // All live: listed whenever it arrives.
    expect(
      why(search.group([bus('a', 0, 30), bus('c', 10, 61)], sureness: (l) => l.tripId == 'c' ? 2 : 0), 'c'),
      isNull,
    );
  });

  test('arriving by a time: more than 30 min before the arrival closest to it, under "show more", unless all live', () {
    final by = PlanTime(time: _m(100), arriveBy: true);
    final groups = search.group([bus('a', 60, 95), bus('b', 30, 65), bus('c', 20, 64)], when: by, sureness: none);
    expect(why(groups, 'a'), isNull);
    expect(why(groups, 'b'), isNull, reason: '30 min before 95: still listed');
    final r = why(groups, 'c');
    expect(r, isA<FarFromBestArrival>());
    expect(((r as FarFromBestArrival).best, r.arriveBy), (_m(95), true));
    expect(
      why(search.group([bus('a', 60, 95), bus('c', 20, 64)], when: by, sureness: (l) => l.tripId == 'c' ? 2 : 0), 'c'),
      isNull,
    );
  });
}
