import 'package:flutter_test/flutter_test.dart';
import 'package:maplibre_gl/maplibre_gl.dart';
import 'package:roma_transit/backend/models.dart';
import 'package:roma_transit/backend/tramite.dart';
import 'package:roma_transit/backend/tramite_rides.dart';
import 'package:roma_transit/backend/trip_variants.dart';

// Every bus of a leg's stretch, from Tramite's board limited to it: the 60
// and the 66 from Nomentana/Regina Margherita (71502) to Lgo Pugliese
// (71527), with the arrival there.

final _t0 = DateTime(2026, 12, 2, 18, 30);
DateTime _m(int min) => _t0.add(Duration(minutes: min));
String _iso(DateTime t) => t.toUtc().toIso8601String();

const _nomentana = LatLng(41.912588, 12.506382), _pugliese = LatLng(41.946303, 12.553862);
const _a = 'it-Lazio-Rome_71502', _b = 'it-Lazio-Rome_71527';

Leg _ride(
  String trip,
  int a,
  int b, {
  String line = '60',
  String from = _a,
  String to = _b,
  List<LegAlternative> alts = const [],
  bool onBoard = false,
}) => Leg(
  mode: 'BUS',
  transit: true,
  start: _m(a),
  end: _m(b),
  fromName: 'NOMENTANA/REGINA MARGHERITA',
  toName: 'LGO PUGLIESE',
  from: _nomentana,
  to: _pugliese,
  points: const [_nomentana, _pugliese],
  distanceMeters: 4000,
  routeShortName: line,
  headsign: 'LGO PUGLIESE',
  tripId: trip,
  backendTripId: '20261202_x_it-Lazio-Rome_$trip',
  fromStopId: from,
  toStopId: to,
  alternatives: alts,
  onBoard: onBoard,
  intermediateStops: 12,
);

Leg _walk(int a, int b) => Leg(
  mode: 'WALK',
  transit: false,
  start: _m(a),
  end: _m(b),
  fromName: '',
  toName: '',
  from: _nomentana,
  to: _nomentana,
  points: const [],
  distanceMeters: 100,
);

Itinerary _journey(List<Leg> legs) => Itinerary(
  start: legs.first.start,
  end: legs.last.end,
  transfers: legs.where((l) => l.transit).length - 1,
  legs: legs,
);

/// A row of the board from 71502 to 71527: leaving at [dep] (timetable
/// [sched]), there at [arr] (timetable [arrSched]).
Map<String, dynamic> _row(
  String trip,
  int dep,
  int arr, {
  int? sched,
  int? arrSched,
  String line = '60',
  bool cancelled = false,
  String? color,
}) => {
  'departure': _iso(_m(dep)),
  'scheduledDeparture': _iso(_m(sched ?? dep)),
  'arrival': _iso(_m(dep)),
  'scheduledArrival': _iso(_m(sched ?? dep)),
  'routeShortName': line,
  'headsign': 'LGO PUGLIESE',
  'gtfsTripId': trip,
  'tripId': '20261202_x_it-Lazio-Rome_$trip',
  'stopId': _a,
  'stopSequence': 5,
  'routeType': 3,
  'realTime': true,
  'routeColor': ?color,
  if (cancelled) 'cancelled': true,
  'to': {'arrival': _iso(_m(arr)), 'scheduledArrival': _iso(_m(arrSched ?? arr))},
};

List<TramiteRow> _board(List<Map<String, dynamic>> rows) => TramiteClient.parseRows({'stopTimes': rows});

StretchQuery _query() =>
    StretchQuery(stop: _a, to: _b, lines: {'60'}, start: _m(0), window: const Duration(minutes: 30));

void main() {
  test("a bus ending its trip at the stop is on the board with an arrival only: not a departure", () {
    final ending = {..._row('ends', 15, 15)}
      ..remove('departure')
      ..remove('scheduledDeparture')
      ..remove('to');
    expect(_board([_row('leaves', 12, 40), ending]).map((r) => r.departure.tripId), ['leaves']);
  });

  test('a row carries its arrival where the board was asked to get off', () {
    final r = _board([_row('late', 12, 41, sched: -50, arrSched: -22)]).single;
    expect(r.to?.arrival, _m(41));
    expect(r.to?.scheduled, _m(-22));
    expect(
      _board([
        {..._row('x', 12, 40)}..remove('to'),
      ]).single.to,
      isNull,
    );
  });

  group('the boards asked', () {
    test('one per pair of stops a leg goes between, with the lines that do it', () {
      // 60 or 66 from 71502 to 71527; the 66 may get off at 71600 too.
      final it = _journey([
        _walk(0, 4),
        _ride(
          'a',
          5,
          35,
          alts: [
            LegAlternative([_walk(0, 4), _ride('b', 8, 37, line: '66'), _walk(37, 38)]),
            LegAlternative([_walk(0, 4), _ride('c', 9, 30, line: '66', to: 'it-Lazio-Rome_71600'), _walk(30, 40)]),
          ],
        ),
        _walk(35, 38),
      ]);
      final qs = stretchQueries([it], covers: (_) => true, now: _m(0));
      expect(
        {for (final q in qs) q.key: q.lines},
        {
          '$_a>$_b': {'60', '66'},
          '$_a>it-Lazio-Rome_71600': {'66'},
        },
      );
      final q = qs.first;
      expect(q.start, _m(4), reason: 'from when you can be there: now, and 4 min on foot');
      expect(q.window, const Duration(minutes: 31), reason: 'the first leg: to 30 min past its bus (5)');
      expect(q.perLine, 2);
    });

    test('later legs go further: 30 min more per place in the journey', () {
      final it = _journey([
        _walk(0, 4),
        _ride('a', 5, 10, to: 'it-Lazio-Rome_X'),
        _walk(10, 12),
        _ride('b', 15, 40, from: 'it-Lazio-Rome_Y'),
        _walk(40, 42),
      ]);
      final qs = {
        for (final q in stretchQueries([it], covers: (_) => true, now: _m(0))) q.key: q,
      };
      expect(qs['it-Lazio-Rome_Y>$_b']!.start, _m(10), reason: 'from when the ride before gets there');
      expect(qs['it-Lazio-Rome_Y>$_b']!.window, const Duration(minutes: 65), reason: 'to 60 min past its bus (15)');
    });

    test('journeys over the same stretch share it: from the earliest to the latest, plus its window', () {
      final early = _journey([_walk(0, 4), _ride('a', 5, 35), _walk(35, 38)]);
      final late = _journey([_walk(10, 14), _ride('b', 20, 50), _walk(50, 53)]);
      final q = stretchQueries([early, late], covers: (_) => true, now: _m(0)).single;
      expect(q.start, _m(4), reason: 'now, and the shorter walk there');
      expect(q.window, const Duration(minutes: 46), reason: 'to 20 + 30');
    });

    test('leaving later: from the time chosen, and the walk there', () {
      final it = _journey([_walk(30, 34), _ride('a', 35, 50), _walk(50, 52)]);
      expect(stretchQueries([it], covers: (_) => true, now: _m(0), leave: _m(25)).single.start, _m(29));
    });

    test('none for a journey leaving in more than an hour, a bus you are on, or stops Tramite lacks', () {
      expect(
        stretchQueries(
          [
            _journey([_ride('a', 70, 90)]),
          ],
          covers: (_) => true,
          now: _m(0),
        ),
        isEmpty,
      );
      expect(
        stretchQueries(
          [
            _journey([_ride('a', 5, 35, onBoard: true)]),
          ],
          covers: (_) => true,
          now: _m(0),
        ),
        isEmpty,
      );
      expect(
        stretchQueries(
          [
            _journey([_ride('a', 5, 35)]),
          ],
          covers: (s) => s != _b,
          now: _m(0),
        ),
        isEmpty,
      );
    });

    test('asked the same way on the stream and on the endpoint', () {
      final q = StretchQuery(
        stop: _a,
        to: _b,
        lines: {'66', '60'},
        start: DateTime.utc(2026, 12, 2, 17, 35),
        window: const Duration(minutes: 30),
      );
      expect(q.topic, 'departures=$_a,200,lines=60;66,to=$_b,from=2026-12-02T17:35:00Z,window=30m,perLine=2');
      expect(q.queryParameters, {
        'n': '200',
        'lines': '60,66',
        'to': _b,
        'from': '2026-12-02T17:35:00Z',
        'window': '30m',
        'perLine': '2',
      });
    });
  });

  group('the buses of a board', () {
    test('like the ride Transitous gave over the stretch, at the board times', () {
      final known = _ride('known', 10, 40);
      final rides = stretchRides(_query(), _board([_row('late', 12, 41, sched: -50, arrSched: -22, color: 'FF0000')]), [
        known,
      ]);
      final r = rides.single;
      expect(r.tripId, 'late');
      expect((r.start, r.end), (_m(12), _m(41)));
      expect(r.delaySeconds, 62 * 60);
      expect(r.arrivalDelaySeconds, 63 * 60);
      expect(r.scheduledStart, _m(-50), reason: 'found again on its trip by its timetable time');
      expect(
        (r.fromStopId, r.toStopId, r.points, r.intermediateStops),
        (_a, _b, known.points, 12),
        reason: "the stretch's path and stops",
      );
      expect(r.routeColor, 'FF0000');
    });

    test(
      'left out: a bus Transitous has (same trip, or same line there within 30 s), cancelled, a line with no ride',
      () {
        final known = [_ride('known', 10, 40)];
        final rides = stretchRides(
          _query(),
          _board([
            _row('known', 10, 40),
            _row('same bus', 10, 41), // another trip id, same minute: the bus Transitous gave
            _row('cancelled', 20, 50, cancelled: true),
            _row('a 66', 22, 50, line: '66'), // no 66 over this stretch to take it from
            _row('twice-a', 30, 60),
            _row('twice-b', 30, 60), // two of Tramite's own at one time: both (Tramite's to fix)
          ]),
          known,
        );
        expect(rides.map((r) => r.tripId), ['twice-a', 'twice-b']);
      },
    );

    test("a leg's buses: those of every stretch its own bus and its swipe's buses go over", () {
      final it = _journey([
        _walk(0, 4),
        _ride(
          'a',
          5,
          35,
          alts: [
            LegAlternative([_walk(0, 4), _ride('c', 9, 30, line: '66', to: 'it-Lazio-Rome_71600'), _walk(30, 40)]),
          ],
        ),
        _walk(35, 38),
      ]);
      final rides = {
        '$_a>$_b': [_ride('x', 20, 50)],
        '$_a>it-Lazio-Rome_71600': [_ride('y', 25, 45, line: '66', to: 'it-Lazio-Rome_71600')],
        'elsewhere': [_ride('z', 25, 45)],
      };
      expect(tramiteRidesOf(it, rides)[0]!.map((l) => l.tripId), ['x', 'y']);
    });

    test('opened, each comes with the walks of the bus of its stretch', () {
      final it = _journey([
        _walk(0, 4),
        _ride(
          'a',
          5,
          35,
          alts: [
            LegAlternative([_walk(0, 6), _ride('c', 9, 30, line: '66', to: 'it-Lazio-Rome_71600'), _walk(30, 40)]),
          ],
        ),
        _walk(35, 38),
      ]);
      final v = variantsFor(
        withAllRides(
          it,
          const [],
          extraOf: (_) => {
            0: [_ride('y', 25, 45, line: '66', to: 'it-Lazio-Rome_71600')],
          },
        ),
        clock: () => _m(0),
      );
      final k = [for (var k = 0; k < v.variantCount(0); k++) k]
          .firstWhere((k) => !v.isWalk(0, k) && v.rideOf(0, k).tripId == 'y');
      expect(v.choose(0, k), isTrue);
      expect(v.current.legs.last.end, _m(55), reason: "the 66's own 10 min on from 71600");
    });
  });
}
