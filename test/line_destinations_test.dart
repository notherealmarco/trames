import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:maplibre_gl/maplibre_gl.dart';
import 'package:roma_transit/backend/backend.dart';

/// Pisa's 5 as GET /v1/lines/it-Toscana-AT_5@1324 gave it on 2026-12-04
/// (stops trimmed to their number): five destinations, Scornigiana and
/// Putignano 1 on the same way.
const _p = 'it-Toscana-AT';
const _pisa = '${_p}_134668', _buffalmacco = '${_p}_137929', _scornigiana = '${_p}_139057';
const _putignano = '${_p}_137893', _montanelli = '${_p}_138527';

List<Map<String, dynamic>> _stops(int n) => [
  for (var i = 0; i < n; i++) {'stopId': '${_p}_s$i', 'name': 'S$i', 'lat': 43.7 + i / 1000, 'lon': 10.4},
];

Map<String, dynamic> _pisa5({bool withStops = true}) => {
  'source': 'toscana',
  'lineId': '${_p}_5@1324',
  'routeShortName': '5',
  'routeColor': '0063A6',
  'routeTextColor': 'FFFFFF',
  'routeType': 3,
  'vehicles': 2,
  'distance': 91.9,
  // Not busiest first on purpose: the app sorts them.
  'destinations': [
    {
      'id': _buffalmacco,
      'name': 'BUFFALMACCO',
      'share': 0.2437,
      'shapeId': '${_p}_6615',
      if (withStops) 'stops': _stops(21),
    },
    {
      'id': _pisa,
      'name': 'PISA stazione',
      'share': 0.4919,
      'shapeId': '${_p}_6603',
      if (withStops) 'stops': _stops(22),
    },
    {
      'id': _scornigiana,
      'name': 'SCORNIGIANA',
      'share': 0.2066,
      'along': [_putignano],
      'shapeId': '${_p}_6590',
      if (withStops) 'stops': _stops(13),
    },
    {
      'id': _putignano,
      'name': 'PUTIGNANO 1',
      'share': 0.0539,
      'along': [_scornigiana],
      'shapeId': '${_p}_6602',
      if (withStops) 'stops': _stops(17),
    },
    {
      'id': _montanelli,
      'name': 'MONTANELLI',
      'share': 0.0039,
      'shapeId': '${_p}_6728',
      if (withStops) 'stops': _stops(6),
    },
  ],
};

Map<String, dynamic> _destination(String id, double share, {List<String> along = const [], int stops = 5}) => {
  'id': id,
  'name': id,
  'share': share,
  'along': along,
  'stops': _stops(stops),
};

LineInfo _line(List<Map<String, dynamic>> destinations) =>
    LineInfo.parse({'lineId': '${_p}_9', 'routeShortName': '9', 'routeType': 3, 'destinations': destinations});

Vehicle _bus(String id, {String? destination, String? trip}) => Vehicle(
  id: id,
  label: id,
  tripId: trip,
  backendTripId: trip == null ? null : '20261204_16:16_${_p}_$trip',
  routeShortName: '5',
  position: const LatLng(43.7, 10.4),
  timestamp: DateTime(2026, 12, 4, 16),
  lineId: '${_p}_5@1324',
  destinationId: destination,
);

/// A trip as GET /v1/trips/{id} gives it (trimmed).
Map<String, dynamic> _trip(String id, {String? shapeId}) => {
  'source': 'toscana',
  'tripId': id,
  'gtfsTripId': '15514-29',
  'routeShortName': '5',
  'routeColor': '0063A6',
  'routeTextColor': 'FFFFFF',
  'routeType': 3,
  'lineId': '${_p}_5@1324',
  'destinationId': _pisa,
  'shapeId': ?shapeId,
  'directionId': 1,
  'headsign': 'PISA stazione',
  'vehicle': {
    'id': 'A4108',
    'started': true,
    'currentStopSequence': 2,
    'lat': 43.72,
    'lon': 10.38,
    'timestamp': '2026-12-04T15:22:12Z',
  },
  'stopTimes': [
    for (final (i, (stop, name, sched, dep, live)) in [
      ('${_p}_137929', 'BUFFALMACCO', '15:16', '15:15', true),
      ('${_p}_138968', 'VIA X', '15:20', '15:23', true),
      ('${_p}_134649', 'PISA stazione', '15:40', '15:40', false),
    ].indexed)
      {
        'stopId': stop,
        'name': name,
        'lat': 43.70 + i / 100,
        'lon': 10.39,
        'stopSequence': i + 1,
        'scheduledArrival': '2026-12-04T$sched:00Z',
        'arrival': '2026-12-04T$dep:00Z',
        'scheduledDeparture': '2026-12-04T$sched:00Z',
        'departure': '2026-12-04T$dep:00Z',
        'realTime': live,
        'departureTimestampReason': live ? 'PREDICTED' : 'NO_RT_DATA',
      },
  ],
};

/// The planner (Transitous), with the trips it knows.
class _Planner implements TripDetails {
  _Planner(this.known, {this.same});
  final Map<String, TripInfo> known;
  final String? same;
  final asked = <String>[];

  @override
  Future<TripInfo> trip(String backendTripId) async {
    asked.add(backendTripId);
    return known[backendTripId] ?? (throw Exception('404'));
  }

  @override
  Future<String?> sameRun(String tripId, {required String stopId, required DateTime at, String? line}) async => same;
}

/// The planner's paths (Transitous), counting what it is asked.
class _Paths implements TripPaths {
  static const path = [LatLng(1, 1), LatLng(2, 2)];
  final asked = <String?>[];

  @override
  Future<List<LatLng>> tripPath(Leg leg) async {
    asked.add(leg.backendTripId);
    return path;
  }
}

TripInfo _plannerTrip(String headsign) => TripInfo(
  line: '5',
  mode: 'BUS',
  headsign: headsign,
  points: const [LatLng(1, 1), LatLng(2, 2)],
  stops: [
    TripStop(name: 'A', position: const LatLng(1, 1)),
    TripStop(name: 'B', position: const LatLng(2, 2)),
  ],
  realtime: false,
);

void main() {
  group('parsing', () {
    test('a line: destinations busiest first, their way, usual stops', () {
      final l = LineInfo.parse(_pisa5());
      expect(l.lineId, 'it-Toscana-AT_5@1324');
      expect(l.number, '5');
      expect(l.mode, 'BUS');
      expect(l.vehicles, 2);
      expect(l.distance, 91.9);
      expect(l.colors.color, '#0063A6');
      expect(l.destinations.map((d) => d.name), [
        'PISA stazione',
        'BUFFALMACCO',
        'SCORNIGIANA',
        'PUTIGNANO 1',
        'MONTANELLI',
      ]);
      expect(l.destination(_scornigiana)!.along, [_putignano]);
      expect(l.destination(_pisa)!.stops, hasLength(22));
      expect(l.destination(_pisa)!.stops.first.stopId, '${_p}_s0');
      expect(l.destination(_pisa)!.shapeId, '${_p}_6603');
      // From the search (no stops).
      expect(LineInfo.parse(_pisa5(withStops: false)).destination(_pisa)!.stops, isEmpty);
    });

    test('buses, board rows and trips carry their line and destination', () {
      final v = TramiteClient.parseVehicle({
        'id': 'A4108',
        'routeShortName': '5',
        'routeType': 3,
        'lineId': '${_p}_5@1324',
        'destinationId': _pisa,
        'tripId': '20261204_16:16_${_p}_15514-29',
        'gtfsTripId': '15514-29',
        'lat': 43.7,
        'lon': 10.38,
        'timestamp': '2026-12-04T15:22:12Z',
      }).vehicle;
      expect(v.lineId, '${_p}_5@1324');
      expect(v.destinationId, _pisa);

      final row = TramiteClient.parseRows({
        'stopTimes': [
          {
            'tripId': '20261204_16:16_${_p}_15514-29',
            'gtfsTripId': '15514-29',
            'routeShortName': '5',
            'routeType': 3,
            'lineId': '${_p}_5@1324',
            'destinationId': _pisa,
            'headsign': 'PISA stazione',
            'stopId': '${_p}_137929',
            'scheduledDeparture': '2026-12-04T15:16:00Z',
            'departure': '2026-12-04T15:16:00Z',
          },
        ],
      }).single;
      expect(row.departure.lineId, '${_p}_5@1324');
      expect(row.departure.destinationId, _pisa);
      expect(row.departure.at(DateTime(2026)).destinationId, _pisa, reason: 'kept by a copy');

      final t = TramiteClient.parseTrip(_trip('20261204_16:16_${_p}_15514-29', shapeId: '${_p}_6603'))!;
      expect(t.lineId, '${_p}_5@1324');
      expect(t.destinationId, _pisa);
      expect(t.shapeId, '${_p}_6603');
      expect(t.headsign, 'PISA stazione');
      expect(t.routeShortName, '5');
      expect(t.directionId, 1);
      expect(t.bus!.destinationId, _pisa);
    });

    test('an older Tramite: no line or destination, nothing breaks', () {
      final t = TramiteClient.parseTrip(
        _trip('x')
          ..remove('lineId')
          ..remove('destinationId')
          ..remove('headsign'),
      )!;
      expect(t.lineId, isNull);
      expect(t.destinationId, isNull);
      expect(t.headsign, isNull);
      expect(tripInfoFromTramite(t, null).headsign, 'PISA stazione', reason: 'its last stop');
    });
  });

  group('selection', () {
    final pisa5 = LineInfo.parse(_pisa5());

    test('ways: a main destination with its limitate, busiest first', () {
      expect(lineWays(pisa5).map((w) => [w.main.name, for (final d in w.short) '↳ ${d.name}'].join(' ')), [
        'PISA stazione',
        'BUFFALMACCO',
        // Putignano 1 has more stops: Scornigiana (busier) shortens it.
        'PUTIGNANO 1 ↳ SCORNIGIANA',
        'MONTANELLI',
      ]);
      expect(wayOf(pisa5, _scornigiana)!.main.id, _putignano);
      expect(wayOf(pisa5, _putignano)!.main.id, _putignano);
      expect(selectedWay(pisa5, {_putignano, _scornigiana})!.main.name, 'PUTIGNANO 1');
      expect(selectedWay(pisa5, {_putignano})!.main.name, 'PUTIGNANO 1', reason: 'its limitata left out');
      expect(longerRun(pisa5, pisa5.destination(_putignano)!), isNull);
    });

    test('first: the way of the tapped destination', () {
      expect(initialSelection(pisa5, _pisa), {_pisa});
      expect(initialSelection(pisa5, _scornigiana), {_scornigiana, _putignano});
      expect(initialSelection(pisa5, _putignano), {_putignano, _scornigiana});
      expect(initialSelection(pisa5, null), {_pisa}, reason: 'not known: the busiest');
      expect(initialSelection(pisa5, '${_p}_elsewhere'), {_pisa});
    });

    test('a planner trip goes where its last stop is, within 300 m', () {
      TripInfo ending(LatLng at) => TripInfo(
        line: '5',
        mode: 'BUS',
        headsign: '',
        points: const [],
        stops: [
          TripStop(name: 'x', position: const LatLng(43, 10)),
          TripStop(name: 'end', position: at),
        ],
        realtime: false,
      );
      // The usual trips all end at S<n-1>: 43.7 + (n-1)/1000.
      expect(destinationOfTrip(pisa5, ending(const LatLng(43.7 + 21 / 1000, 10.4)))!.id, _pisa);
      expect(
        destinationOfTrip(pisa5, ending(const LatLng(43.7 + 5 / 1000 + 0.002, 10.4)))!.id,
        _montanelli,
        reason: '220 m away',
      );
      expect(destinationOfTrip(pisa5, ending(const LatLng(44, 10.4))), isNull);
    });

    test('switch: none with one way, toggle with two, panel with more or with limitate', () {
      expect(destinationSwitch(pisa5), DestinationSwitch.panel);
      expect(destinationSwitch(_line([_destination('a', 1)])), DestinationSwitch.none);
      final two = _line([_destination('a', .5), _destination('b', .5)]);
      expect(destinationSwitch(two), DestinationSwitch.toggle);
      expect(toggledWay(two, {'a'}), {'b'});
      expect(toggledWay(two, {'b'}), {'a'});
      final oneWay = _line([
        _destination('a', .8, along: ['b'], stops: 9),
        _destination('b', .2, along: ['a']),
      ]);
      expect(destinationSwitch(oneWay), DestinationSwitch.panel, reason: 'one way, a limitata to leave out');
      final twoWays = _line([
        _destination('a', .4, along: ['b'], stops: 9),
        _destination('b', .1, along: ['a']),
        _destination('c', .5),
      ]);
      expect(
        destinationSwitch(twoWays),
        DestinationSwitch.panel,
        reason: 'like Rome 3: Valle Giulia, Trastevere + limitata',
      );
      expect(toggledWay(twoWays, {'c'}), {'a', 'b'});
      expect(toggledWay(twoWays, {'a', 'b'}), {'c'});
    });

    test('map: buses going the way shown, the tapped one, and unknown ones', () {
      final picked = {_scornigiana, _putignano};
      expect(showsLineBus(_bus('1', destination: _scornigiana), picked, null), isTrue);
      expect(showsLineBus(_bus('2', destination: _pisa), picked, null), isFalse);
      expect(
        showsLineBus(_bus('3', destination: _pisa, trip: 't'), picked, '20261204_16:16_${_p}_t'),
        isTrue,
        reason: 'the tapped trip\'s bus',
      );
      expect(showsLineBus(_bus('4'), picked, null), isTrue, reason: 'an older Tramite');
      expect(busesByDestination([_bus('1', destination: _pisa), _bus('2', destination: _pisa), _bus('3')]), {_pisa: 2});
    });

    test('times: at each stop, the first bus to get there', () {
      final at = DateTime(2026, 12, 4, 10);
      DateTime m(int minute) => at.add(Duration(minutes: minute));
      // (stop, scheduled, forecast, live, inferred)
      TramiteTrip seen(
        String id,
        List<(String, int, int, bool, bool)> stops, {
        required int busSequence,
        bool? started,
      }) => TramiteTrip(
        tripId: id,
        backendTripId: id,
        line: '5',
        cancelled: false,
        busSequence: busSequence,
        started: started,
        stops: [
          for (final (i, (stop, sched, time, live, inferred)) in stops.indexed)
            TramiteTripStop(
              stopId: stop,
              name: stop,
              position: const LatLng(43.7, 10.4),
              sequence: i + 1,
              scheduledArrival: m(sched),
              arrival: m(time),
              scheduledDeparture: m(sched),
              departure: m(time),
              realtime: live,
              inferred: inferred,
              cancelled: false,
            ),
        ],
      );
      final list = [
        for (final id in ['a', 'b', 'c', 'd']) TripStop(name: id, position: const LatLng(43.7, 10.4), stopId: id),
      ];
      final ahead = seen(
        'ahead',
        [('a', 0, 0, true, false), ('b', 1, 2, true, false), ('c', 4, 5, true, false), ('d', 9, 10, true, false)],
        busSequence: 3,
        started: true,
      );
      final behind = seen(
        'behind',
        [('a', 2, 2, true, false), ('b', 5, 6, true, false), ('c', 8, 9, true, false), ('d', 13, 14, true, false)],
        busSequence: 1,
        started: false,
      );
      // A limitata from b to c, late: inferred.
      final short = seen('short', [('b', 2, 3, false, true), ('c', 6, 7, false, true)], busSequence: 1);
      final timetable = seen('timetable', [('a', 1, 1, false, false), ('b', 2, 2, false, false)], busSequence: 1);
      final first = earliestArrivals(list, [ahead, behind, short, timetable]);
      expect(first.map((a) => (a!.time, a.certainty)), [
        (m(2), Certainty.waiting), // ahead has gone by a and b
        (m(3), Certainty.estimated),
        (m(5), Certainty.moving),
        (m(10), Certainty.moving),
      ]);
      expect(earliestArrivals(list, [ahead]).first, isNull, reason: 'no bus coming');
    });

    test('a destination with no bus: its usual trip, no times', () {
      final d = pisa5.destination(_montanelli)!;
      final t = usualTrip(pisa5, d, null);
      expect(t.headsign, 'MONTANELLI');
      expect(t.stops, hasLength(6));
      expect(t.stops.every((s) => s.time == null), isTrue);
      expect(t.points, [for (final s in d.stops) s.position], reason: 'no path: straight through the stops');
      expect(usualTrip(pisa5, d, const [LatLng(1, 1), LatLng(2, 2)]).points, hasLength(2));
    });
  });

  test('search: one row per destination, nearest line first, live buses each', () {
    final pisa5 = LineInfo.parse(_pisa5(withStops: false));
    final other = _line([_destination('x', 1)]);
    final rows = lineSearchRows(
      [pisa5, other],
      {
        pisa5.lineId: [
          _bus('1', destination: _scornigiana),
          _bus('2', destination: _scornigiana),
          _bus('3', destination: _pisa),
        ],
      },
    );
    expect(rows.map((r) => (r.line.lineId, r.destination.name, r.buses)), [
      (pisa5.lineId, 'PISA stazione', 1),
      (pisa5.lineId, 'BUFFALMACCO', 0),
      (pisa5.lineId, 'SCORNIGIANA', 2),
      (pisa5.lineId, 'PUTIGNANO 1', 0),
      (pisa5.lineId, 'MONTANELLI', 0),
      (other.lineId, 'x', 0),
    ]);
  });

  group('lineTrip', () {
    const id = '20261204_16:16_${_p}_15514-29';
    final shape = <String, int>{};
    var tripsAsked = 0;

    Future<TramiteClient> tramite({bool knowsTrip = true, bool shape6603 = true, bool down = false}) async {
      final t = TramiteClient(
        baseUrl: 'https://tramite.test',
        client: MockClient((req) async {
          final path = req.url.path;
          if (path == '/v1/sources') {
            return http.Response(
              jsonEncode([
                {'id': 'toscana', 'idPrefix': _p},
              ]),
              200,
            );
          }
          if (path.startsWith('/v1/trips/')) tripsAsked++;
          if (path.startsWith('/v1/trips/') && down) return http.Response('busy', 503);
          if (path.startsWith('/v1/trips/') && knowsTrip) {
            return http.Response(jsonEncode(_trip(id, shapeId: '${_p}_6603')), 200);
          }
          if (path == '/v1/shapes/${_p}_6603' && shape6603) {
            shape[path] = (shape[path] ?? 0) + 1;
            // (43.7, 10.39) -> (43.72, 10.39) -> (43.72, 10.4)
            return http.Response(
              jsonEncode({'shapeId': '${_p}_6603', 'points': '_qfjrA_~cyR_af@??_pR', 'precision': 6}),
              200,
            );
          }
          return http.Response('not found', 404);
        }),
      );
      await t.loadCoverage();
      return t;
    }

    test('known to Tramite: its stops and times, its shape; the planner not asked', () async {
      final planner = _Planner({});
      final r = await lineTrip(id, tramite: await tramite(), planner: planner, line: '5');
      expect(r.tramite!.destinationId, _pisa);
      expect(r.info.headsign, 'PISA stazione');
      expect(r.info.stops.map((s) => s.stopId), ['${_p}_137929', '${_p}_138968', '${_p}_134649']);
      // Live where Tramite has it, else the timetable.
      expect(r.info.stops[1].live, isTrue);
      expect(r.info.stops[1].time, DateTime.utc(2026, 12, 4, 15, 23).toLocal());
      expect(r.info.stops[2].live, isFalse);
      expect(r.info.stops[2].time, DateTime.utc(2026, 12, 4, 15, 40).toLocal());
      expect(r.info.points, hasLength(3));
      expect(r.info.points.first.latitude, closeTo(43.7, 1e-6));
      expect(r.info.routeColor, '0063A6');
      expect(planner.asked, isEmpty);
    });

    test('no shape: straight through the stops', () async {
      final r = await lineTrip(id, tramite: await tramite(shape6603: false), planner: _Planner({}), line: '5');
      expect(r.info.points, [for (final s in r.info.stops) s.position]);
    });

    test('a shape is asked once', () async {
      shape.clear();
      final t = await tramite();
      await t.shape('${_p}_6603');
      await t.shape('${_p}_6603');
      expect(shape.values.single, 1);
    });

    test('not known to Tramite: the planner, its same run when it lacks the id', () async {
      final t = await tramite(knowsTrip: false);
      final r = await lineTrip(id, tramite: t, planner: _Planner({id: _plannerTrip('T')}), line: '5');
      expect(r.tramite, isNull);
      expect(r.info.headsign, 'T');
      final other = await lineTrip(
        id,
        tramite: t,
        planner: _Planner({'other': _plannerTrip('Same run')}, same: 'other'),
        line: '5',
        hint: (stopId: '${_p}_137929', at: DateTime(2026, 12, 4, 16)),
      );
      expect(other.info.headsign, 'Same run');
      expect(() => lineTrip(id, tramite: t, planner: _Planner({}), line: '5'), throwsException);
    });

    test('not covered by Tramite: the planner', () async {
      final t = await tramite();
      final r = await lineTrip(
        '20261204_16:16_it-Other_1',
        tramite: t,
        planner: _Planner({'20261204_16:16_it-Other_1': _plannerTrip('O')}),
        line: '5',
      );
      expect(r.info.headsign, 'O');
    });

    // A planned ride's path (the approach line, the bus's heading): Tramite's
    // where it knows the ride, as Transitous may give a bus's whole day.
    Leg ride(String trip) => Leg(
      mode: 'BUS',
      transit: true,
      start: DateTime(2026, 12, 4, 16),
      end: DateTime(2026, 12, 4, 16, 30),
      fromName: '',
      toName: '',
      from: const LatLng(43.7, 10.4),
      to: const LatLng(43.72, 10.4),
      points: const [],
      distanceMeters: 0,
      routeShortName: '5',
      backendTripId: trip,
      tripId: trip,
      fromStopId: '${_p}_137929',
    );

    test('ridePath: Tramite\'s shape; the planner not asked', () async {
      final planner = _Paths();
      final p = await ridePath(ride(id), tramite: TramiteRides(await tramite()), planner: planner);
      expect(p, hasLength(3));
      expect(p.last.longitude, closeTo(10.4, 1e-6));
      expect(planner.asked, isEmpty);
    });

    test('ridePath: no shape, straight through the stops', () async {
      final t = await tramite(shape6603: false);
      final p = await ridePath(ride(id), tramite: TramiteRides(t), planner: _Paths());
      final stops = (await lineTrip(id, tramite: t, planner: _Planner({}), line: '5')).info.stops;
      expect(p, [for (final s in stops) s.position]);
    });

    test('ridePath: not known to or covered by Tramite: the planner', () async {
      final planner = _Paths();
      expect(
        await ridePath(ride(id), tramite: TramiteRides(await tramite(knowsTrip: false)), planner: planner),
        _Paths.path,
      );
      final t = TramiteRides(await tramite());
      expect(await ridePath(ride('20261204_16:16_it-Other_1'), tramite: t, planner: planner), _Paths.path);
      expect(planner.asked, hasLength(2));
      expect(await ridePath(ride('20261204_16:16_it-Other_1'), tramite: t), isEmpty);
    });

    // The stay-on check's runs: Tramite's where it knows the ride, as
    // Transitous's "run" may be the vehicle's whole day.
    test('rideRun: Tramite\'s stops and shape; the planner not asked', () async {
      final planner = _Planner({id: _plannerTrip('Whole day')});
      final r = await rideRun(ride(id), tramite: TramiteRides(await tramite()), planner: planner);
      expect(r.headsign, 'PISA stazione');
      expect(r.stops.map((s) => s.stopId), ['${_p}_137929', '${_p}_138968', '${_p}_134649']);
      expect(r.points, hasLength(3));
      expect(planner.asked, isEmpty);
    });

    test('rideRun: not known, not covered or no Tramite: the planner', () async {
      final planner = _Planner({id: _plannerTrip('T'), '20261204_16:16_it-Other_1': _plannerTrip('O')});
      expect(
        (await rideRun(ride(id), tramite: TramiteRides(await tramite(knowsTrip: false)), planner: planner)).headsign,
        'T',
      );
      expect(
        (await rideRun(ride(id), tramite: TramiteRides(await tramite(down: true)), planner: planner)).headsign,
        'T',
      );
      expect(
        (await rideRun(
          ride('20261204_16:16_it-Other_1'),
          tramite: TramiteRides(await tramite()),
          planner: planner,
        )).headsign,
        'O',
      );
      expect((await rideRun(ride(id), planner: planner)).headsign, 'T');
    });

    test('a ride is asked to Tramite once while kept, for the check and the path', () async {
      var now = DateTime(2026, 12, 4, 16);
      final rides = TramiteRides(await tramite(), clock: () => now);
      tripsAsked = 0;
      await rideRun(ride(id), tramite: rides, planner: _Planner({}));
      await ridePath(ride(id), tramite: rides);
      expect(tripsAsked, 1);
      now = now.add(const Duration(minutes: 2));
      await ridePath(ride(id), tramite: rides);
      expect(tripsAsked, 2, reason: 'its live times: asked again after 2 min');
    });

    test('unknown to Tramite: kept as unknown; Tramite not answering: asked again', () async {
      final unknown = TramiteRides(await tramite(knowsTrip: false));
      tripsAsked = 0;
      await unknown.of(ride(id));
      await unknown.of(ride(id));
      expect(tripsAsked, 1);
      final down = TramiteRides(await tramite(down: true));
      tripsAsked = 0;
      expect(await down.of(ride(id)), isNull);
      expect(await down.of(ride(id)), isNull);
      expect(tripsAsked, 2);
    });
  });
}
