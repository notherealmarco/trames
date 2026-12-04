import 'package:flutter_test/flutter_test.dart';
import 'package:maplibre_gl/maplibre_gl.dart';
import 'package:roma_transit/backend/backend.dart';
import 'package:roma_transit/backend/preferences.dart';
import 'package:roma_transit/backend/route_search.dart';

// Journeys by bus against walking the whole way, and how rows are formed
// (RouteSearch.group). Times in minutes from 5 min from now.

final _t0 = DateTime.now().add(const Duration(minutes: 5));
DateTime _m(num min) => _t0.add(Duration(seconds: (min * 60).round()));

const _dest = LatLng(41.90, 12.50);
LatLng _north(double meters) => LatLng(_dest.latitude + meters / 111320, _dest.longitude);
final _home = _north(1200);

Leg _walk(num a, num b, LatLng from, LatLng to) => Leg(
  mode: 'WALK',
  transit: false,
  start: _m(a),
  end: _m(b),
  fromName: '',
  toName: '',
  from: from,
  to: to,
  points: const [],
  distanceMeters: distanceMeters(from, to),
);
Leg _ride(String line, String trip, num a, num b, LatLng from, LatLng to, {bool onBoard = false}) => Leg(
  mode: 'BUS',
  transit: true,
  start: _m(a),
  end: _m(b),
  fromName: '',
  toName: '',
  from: from,
  to: to,
  points: const [],
  distanceMeters: 0,
  routeShortName: line,
  tripId: trip,
  onBoard: onBoard,
);
Itinerary _it(List<Leg> legs) => Itinerary(
  start: legs.first.start,
  end: legs.last.end,
  legs: legs,
  transfers: legs.where((l) => l.transit).length - 1,
);

/// Walking the whole way: 18 min.
final _walkAll = _it([_walk(0, 18, _home, _dest)]);

/// A bus from 900 m to 300 m from the destination, walking [before] min to
/// it and [after] min on (line [line], trip [trip], boarding [stop]).
Itinerary _bus(num before, num after, {String line = '90', String trip = 't', LatLng? stop}) {
  final from = stop ?? _north(900), to = _north(300);
  return _it([
    _walk(0, before, _home, from),
    _ride(line, trip, before + 1, before + 4, from, to),
    _walk(before + 4, before + 4 + after, to, _dest),
  ]);
}

class _NoPlanner implements TripPlanner {
  @override
  Future<List<Itinerary>> plan(LatLng from, LatLng to, {PlanOptions options = const PlanOptions()}) async => const [];
}

RouteSearch _search(WalkLiking liking) => RouteSearch(_NoPlanner(), policy: liking.policy);

/// Each row's journeys by trip, hidden ones marked.
List<List<String>> _rows(List<RouteGroup> groups) => [
  for (final g in groups)
    [
      for (final it in g.options)
        it.walkOnly ? 'walk' : '${it.transitLegs.first.tripId}${it.hiddenBecause == null ? '' : ' hidden'}',
    ],
];

void main() {
  group('walking saved against walking the whole way', () {
    test('a bit of walking: 3 min or less saved is left out, less than 5 under "show more"', () {
      final groups = _search(WalkLiking.aBit).group([
        _walkAll,
        _bus(10, 6, trip: 'saves2', stop: _north(900)), // walks 16
        _bus(9, 5, line: '92', trip: 'saves4', stop: _north(1000)), // walks 14 (another line: not beaten by saves6)
        _bus(7, 5, trip: 'saves6', stop: _north(1100)), // walks 12
      ]);
      final all = _rows(groups).expand((r) => r).toList();
      expect(all, containsAll(['walk', 'saves4 hidden', 'saves6']));
      expect(all.any((t) => t.startsWith('saves2')), isFalse);
      final hidden = groups.expand((g) => g.options).firstWhere((it) => it.hiddenBecause != null);
      expect(hidden.hiddenBecause, isA<LittleWalkSaved>());
      expect((hidden.hiddenBecause! as LittleWalkSaved).saved, const Duration(minutes: 4));
      expect((hidden.hiddenBecause! as LittleWalkSaved).walk, const Duration(minutes: 18));
    });

    test('not at all: 4 min saved is listed; a lot: 6 min saved is under "show more"', () {
      List<String> listed(WalkLiking l, Itinerary it) =>
          _rows(_search(l).group([_walkAll, it])).expand((r) => r).toList();
      expect(listed(WalkLiking.notAtAll, _bus(9, 5, trip: 'saves4')), ['walk', 'saves4']);
      expect(listed(WalkLiking.notAtAll, _bus(10, 5.5, trip: 'saves2.5')), ['walk']);
      expect(listed(WalkLiking.aLot, _bus(7, 5, trip: 'saves6')), ['walk', 'saves6 hidden']);
      expect(listed(WalkLiking.aLot, _bus(5, 5, trip: 'saves8')), unorderedEquals(['walk', 'saves8']));
    });

    test('no walking journey to compare with: nothing changes', () {
      expect(_rows(_search(WalkLiking.aLot).group([_bus(10, 6, trip: 'saves2')])), [
        ['saves2'],
      ]);
    });

    test('worked out again each time: once it saves enough it is listed normally', () {
      final it = _bus(
        5,
        5,
        trip: 'saves8',
      ).hiddenFor(const LittleWalkSaved(walk: Duration(minutes: 18), saved: Duration(minutes: 4)));
      expect(
        _rows(_search(WalkLiking.aBit).group([_walkAll, it])).expand((r) => r),
        unorderedEquals(['walk', 'saves8']),
      );
    });

    test('the bus you are on is never left out', () {
      final riding = _it([
        _ride('90', 'onboard', 0, 2, _north(1200), _north(1100), onBoard: true),
        _walk(2, 18, _north(1100), _dest),
      ]);
      expect(
        _rows(_search(WalkLiking.aBit).group([_walkAll, riding])).expand((r) => r),
        containsAll(['walk', 'onboard']),
      );
    });
  });

  group('a last bus the wrong way', () {
    // From 700 m from the destination, one stop to 840 m away, then walking:
    // walking on from where it is boarded (~11 min estimated) gets there sooner.
    final wrongWay = _it([
      _walk(0, 9, _home, _north(700)),
      _ride('92', 'wrong', 9, 11, _north(700), _north(840)),
      _walk(11, 22, _north(840), _dest),
    ]);
    test('is left out, with or without a walking journey to compare with', () {
      expect(_rows(_search(WalkLiking.notAtAll).group([wrongWay])), isEmpty);
      expect(_rows(_search(WalkLiking.notAtAll).group([_walkAll, wrongWay])), [
        ['walk'],
      ]);
    });
    test('one towards the destination stays', () {
      final right = _it([
        _walk(0, 9, _home, _north(840)),
        _ride('92', 'right', 9, 11, _north(840), _north(100)),
        _walk(11, 13, _north(100), _dest),
      ]);
      expect(_rows(_search(WalkLiking.notAtAll).group([right])), [
        ['right'],
      ]);
    });
  });

  group('rows', () {
    test('a journey joins a row only when every bus is boarded at the same stop, whatever its line', () {
      final rows = _rows(
        _search(WalkLiking.notAtAll).group([
          _bus(4, 4, line: '3', trip: 'tram', stop: _north(900)),
          _bus(5, 4, line: '19L', trip: 'bus', stop: _north(900)), // same stop, another line: joins
          _bus(6, 4, line: '8', trip: 'near', stop: _north(900 + 60)), // 60 m away: a row of its own
        ]),
      );
      expect(rows, [
        ['tram', 'bus'],
        ['near'],
      ]);
    });

    test(
      'a bus the walking rules walk still counts: "490, then on foot instead of the 90" is not the 89 straight there',
      () {
        // Both board at the same stop; the 490's journey had the 90 after it,
        // from Porta Pia, now walked.
        final porta = _north(600);
        final planned = _it([
          _walk(0, 4, _home, _north(900)),
          _ride('490', '490', 5, 9, _north(900), porta),
          _walk(9, 10, porta, porta),
          _ride('90', '90', 11, 13, porta, _north(50)),
          _walk(13, 14, _north(50), _dest),
        ]);
        final walked = Itinerary(
          start: _m(0),
          end: _m(16),
          transfers: 0,
          base: planned,
          walkSlots: {1},
          legs: [planned.legs[0], planned.legs[1], _walk(9, 16, porta, _dest)],
        );
        final rows = _rows(
          _search(WalkLiking.notAtAll).group([walked, _bus(4, 4, line: '89', trip: '89', stop: _north(900))]),
        );
        expect(
          rows,
          unorderedEquals([
            ['490'],
            ['89'],
          ]),
        );
      },
    );

    test("a row's pill lists only the lines boarded at the same stop", () {
      final it = _bus(4, 4, line: '3', trip: 'tram', stop: _north(900));
      final ride = it.legs[1];
      final withAlts = it.withLegs([
        it.legs[0],
        ride.withAlternatives([
          LegAlternative([_ride('19L', 'same', 6, 9, ride.from, ride.to)]),
          LegAlternative([_ride('3L', 'near', 6, 9, _north(1000), ride.to)]), // 100 m away: only in the swipe
        ]),
        it.legs[2],
      ]);
      expect(lineOptions(withAlts).map((r) => r.map((l) => l.label)), [
        ['3', '19L'],
      ]);
    });

    test('a row keeps all its journeys, none left out', () {
      final rows = _rows(
        _search(WalkLiking.notAtAll).group([for (var i = 0; i < 9; i++) _bus(4 + i, 4, line: 'MEA', trip: 'm$i')]),
      );
      expect(rows, [
        [for (var i = 0; i < 9; i++) 'm$i'],
      ]);
    });
  });
}
