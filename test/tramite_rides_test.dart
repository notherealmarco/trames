import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:maplibre_gl/maplibre_gl.dart';
import 'package:roma_transit/backend/models.dart';
import 'package:roma_transit/backend/tramite.dart';
import 'package:roma_transit/backend/tramite_rides.dart';
import 'package:roma_transit/backend/trip_variants.dart';

// Buses Transitous leaves out, from Tramite's board: the 60 at Nomentana/
// Regina Margherita (71502) to Lgo Pugliese (71527).

final _t0 = DateTime(2026, 12, 2, 18, 30);
DateTime _m(int min) => _t0.add(Duration(minutes: min));
String _iso(DateTime t) => t.toUtc().toIso8601String();

const _nomentana = LatLng(41.912588, 12.506382), _pugliese = LatLng(41.946303, 12.553862);

Leg _ride(String trip, int a, int b, {String headsign = 'LGO PUGLIESE', String line = '60', List<LegAlternative> alts = const []}) => Leg(
    mode: 'BUS', transit: true, start: _m(a), end: _m(b), fromName: 'NOMENTANA/REGINA MARGHERITA', toName: 'LGO PUGLIESE',
    from: _nomentana, to: _pugliese, points: const [_nomentana, _pugliese], distanceMeters: 4000, routeShortName: line,
    headsign: headsign, tripId: trip, backendTripId: '20261202_x_it-Lazio-Rome_$trip',
    fromStopId: 'it-Lazio-Rome_71502', toStopId: 'it-Lazio-Rome_71527', alternatives: alts);

/// A Tramite departure from 71502 at [dep] (timetable [sched]).
Map<String, dynamic> _row(String trip, int dep, {int? sched, String line = '60', String headsign = 'LGO PUGLIESE', bool cancelled = false}) => {
      'departure': _iso(_m(dep)),
      'scheduledDeparture': _iso(_m(sched ?? dep)),
      'routeShortName': line,
      'headsign': headsign,
      'gtfsTripId': trip,
      'tripId': '20261202_x_it-Lazio-Rome_$trip',
      'stopId': 'it-Lazio-Rome_71502',
      'routeType': 3,
      'realTime': true,
      if (cancelled) 'cancelled': true,
    };

/// That trip's stops: 71502 at [dep], 71527 [ride] min later.
Map<String, dynamic> _trip(String trip, int dep, int ride, {bool reachesPugliese = true}) {
  Map<String, dynamic> stop(String id, int seq, int at) => {
        'stopId': 'it-Lazio-Rome_$id', 'name': id, 'lat': 41.9, 'lon': 12.5, 'stopSequence': seq,
        'scheduledArrival': _iso(_m(at)), 'arrival': _iso(_m(at)), 'scheduledDeparture': _iso(_m(at)), 'departure': _iso(_m(at)),
        'realTime': true,
      };
  return {
    'gtfsTripId': trip, 'tripId': '20261202_x_it-Lazio-Rome_$trip', 'routeShortName': '60', 'routeType': 3,
    'stopTimes': [stop('71502', 5, dep), if (reachesPugliese) stop('71527', 20, dep + ride)],
  };
}

List<TramiteRow> _board(List<Map<String, dynamic>> rows) => TramiteClient.parseRows({'stopTimes': rows});

void main() {
  test("a bus ending its trip at the stop is on the board with an arrival only: not a departure", () {
    final ending = {..._row('ends', 15)}
      ..remove('departure')
      ..remove('scheduledDeparture')
      ..['arrival'] = _iso(_m(15))
      ..['scheduledArrival'] = _iso(_m(15));
    expect(_board([_row('leaves', 12), ending]).map((r) => r.departure.tripId), ['leaves']);
  });

  group('which departures are missing', () {
    test('the same line the same way, not known, not cancelled, not gone, soonest first, at most 4', () {
      final ride = _ride('known', 10, 40);
      final board = _board([
        _row('known', 10), // already in the swipe
        _row('late', 12, sched: -50), // an hour late: Transitous left it out
        _row('other way', 13, headsign: 'TERMINI'),
        _row('other line', 14, line: '66'),
        _row('cancelled', 15, cancelled: true),
        _row('gone', -5),
        for (var i = 0; i < 6; i++) _row('next$i', 20 + i),
      ]);
      final rows = missingRides(ride, board, known: {'known'}, notBefore: _m(0));
      expect(rows.map((r) => r.departure.tripId), ['late', 'next0', 'next1', 'next2']);
    });

    test("a bus Transitous gave under another trip id is left out; two of Tramite's own board are both kept", () {
      final ride = _ride('known', 10, 40);
      final board = _board([_row('twice-a', 20), _row('twice-b', 20), _row('as known', 10), _row('later', 30)]);
      final rows = missingRides(ride, board, known: {'known'}, knownTimes: [_m(10)], notBefore: _m(0));
      // "as known" leaves when Transitous's 60 does: that bus. The two at
      // 20 may be one bus twice on Tramite's board: Tramite's to fix.
      expect(rows.map((r) => r.departure.tripId), ['twice-a', 'twice-b', 'later']);
    });

    test('a ride without a headsign: nothing (the way is unknown)', () {
      final ride = Leg(
          mode: 'BUS', transit: true, start: _m(10), end: _m(40), fromName: '', toName: '', from: _nomentana, to: _pugliese,
          points: const [], distanceMeters: 0, routeShortName: '60', tripId: 'k', fromStopId: 'it-Lazio-Rome_71502');
      expect(missingRides(ride, _board([_row('late', 12)]), known: {}, notBefore: _m(0)), isEmpty);
    });
  });

  group('asked as the list comes', () {
    Itinerary journey(Leg ride) => Itinerary(start: ride.start, end: ride.end, transfers: 0, legs: [ride]);
    test('one board per stop, one trip per bus, shared by the journeys over the same stretch', () async {
      final boards = <String>[], trips = <String>[];
      final a = journey(_ride('known', 10, 40)), b = journey(_ride('known2', 22, 52));
      final rides = await tramiteRidesFor([a, b],
          covers: (stop) => true,
          departures: (stop) async {
            boards.add(stop);
            return _board([_row('known', 10), _row('known2', 22), _row('late', 12, sched: -50), _row('other way', 13, headsign: 'TERMINI')]);
          },
          trip: (id, stop) async {
            trips.add(id);
            return TramiteClient.parseTrip(_trip('late', 12, 27));
          },
          notBefore: _m(0));
      expect(boards, ['it-Lazio-Rome_71502']);
      expect(trips, ['20261202_x_it-Lazio-Rome_late']);
      expect(rides.keys, [stretchOf(a.legs.single)]);
      expect(rides.values.single.map((l) => l.tripId), ['late']);
      expect(tramiteRidesOf(a, rides).map((k, l) => MapEntry(k, l.map((x) => x.tripId).toList())), {
        0: ['late'],
      });
      expect(tramiteRidesOf(b, rides)[0]!.single.tripId, 'late', reason: 'the same stretch: the same buses');
    });

    test("only a bus of the same line at that minute stands for one of Tramite's", () async {
      final mine = journey(_ride('known', 10, 40));
      final other = journey(_ride('k66', 12, 44, line: '66', headsign: 'X'));
      final rides = await tramiteRidesFor([mine, other],
          covers: (stop) => true,
          departures: (stop) async => _board([_row('late', 12, sched: -50)]),
          trip: (id, stop) async => TramiteClient.parseTrip(_trip('late', 12, 27)),
          notBefore: _m(0));
      expect(rides[stretchOf(mine.legs.single)]!.single.tripId, 'late', reason: 'the 66 at 12 is not a 60');
    });

    test('a board or a trip Tramite fails to give: nothing from it, the rest still comes', () async {
      final a = journey(_ride('known', 10, 40));
      final rides = await tramiteRidesFor([a],
          covers: (stop) => true,
          departures: (stop) async => _board([_row('late', 12), _row('later', 14)]),
          trip: (id, stop) async => id.endsWith('late') ? throw Exception('down') : TramiteClient.parseTrip(_trip('later', 14, 27)),
          notBefore: _m(0));
      expect(rides.values.single.map((l) => l.tripId), ['later']);
      expect(
          await tramiteRidesFor([a], covers: (stop) => true, departures: (stop) async => throw Exception('down'),
              trip: (id, stop) async => null, notBefore: _m(0)),
          isEmpty);
    });

    test('stops Tramite does not have, and rides on board, are not asked', () async {
      var asked = 0;
      final onBoard = Itinerary(
          start: _m(10), end: _m(40), transfers: 0,
          legs: [Leg(mode: 'BUS', transit: true, start: _m(10), end: _m(40), fromName: '', toName: '', from: _nomentana, to: _pugliese,
              points: const [], distanceMeters: 0, routeShortName: '60', headsign: 'LGO PUGLIESE', tripId: 'k', onBoard: true,
              fromStopId: 'it-Lazio-Rome_71502', toStopId: 'it-Lazio-Rome_71527')]);
      final rides = await tramiteRidesFor([journey(_ride('known', 10, 40)), onBoard],
          covers: (stop) => false,
          departures: (stop) async {
            asked++;
            return const [];
          },
          trip: (id, stop) async => null,
          notBefore: _m(0));
      expect(rides, isEmpty);
      expect(asked, 0);
    });
  });

  group('a departure as a ride', () {
    test('boards where the ride does and gets off where it does, when Tramite says', () {
      final ride = _ride('known', 10, 40);
      final row = _board([_row('late', 12, sched: -50)]).single;
      final leg = rideFromTramite(ride, row, TramiteClient.parseTrip(_trip('late', 12, 27)))!;
      expect(leg.tripId, 'late');
      expect(leg.start, _m(12));
      expect(leg.end, _m(39));
      expect(leg.fromStopId, ride.fromStopId);
      expect(leg.toStopId, ride.toStopId);
      expect(leg.planned, _m(-50), reason: 'its timetable time');
      expect(leg.realtime, isTrue);
    });

    test('no trip, or a trip not calling where the ride gets off: nothing guessed', () {
      final ride = _ride('known', 10, 40);
      final row = _board([_row('late', 12)]).single;
      expect(rideFromTramite(ride, row, null), isNull);
      expect(rideFromTramite(ride, row, TramiteClient.parseTrip(_trip('late', 12, 27, reachesPugliese: false))), isNull);
    });
  });

  test('asked of Tramite: the stop board and a trip, by their ids', () async {
    final asked = <Uri>[];
    final client = TramiteClient(
      baseUrl: 'https://tramite.example',
      client: MockClient((req) async {
        asked.add(req.url);
        final body = req.url.path.contains('/departures') ? {'stopTimes': [_row('late', 12)]} : _trip('late', 12, 27);
        return http.Response(jsonEncode(body), 200);
      }),
    );
    final rows = await client.departures('it-Lazio-Rome_71502');
    expect(rows.single.departure.tripId, 'late');
    final trip = await client.trip('20261202_19:42_it-Lazio-Rome_0#5095-18', stopId: 'it-Lazio-Rome_71502');
    expect(trip!.stops.length, 2);
    expect(asked[0].path, '/v1/stops/it-Lazio-Rome_71502/departures');
    expect(asked[0].queryParameters['window'], '90m');
    expect(Uri.decodeComponent(asked[1].path), '/v1/trips/20261202_19:42_it-Lazio-Rome_0#5095-18');
    expect(asked[1].queryParameters['stop'], 'it-Lazio-Rome_71502');
  });

  test("a row's pill names the lines its swipe offers, other journeys' buses included", () {
    final mine = Itinerary(start: _m(10), end: _m(40), transfers: 0, legs: [_ride('known', 10, 40)]);
    final other = Itinerary(start: _m(14), end: _m(44), transfers: 0, legs: [_ride('k66', 14, 44, line: '66', headsign: 'X')]);
    expect(swipeLines(mine, [other]).map((r) => r.map((l) => l.label)), [
      ['60', '66'],
    ]);
  });

  test('offered in the swipe of the open journey, like any other bus of the stretch', () {
    final it = Itinerary(start: _m(10), end: _m(40), transfers: 0, legs: [_ride('known', 10, 40)]);
    final late = rideFromTramite(it.legs.single, _board([_row('late', 12, sched: -50)]).single, TramiteClient.parseTrip(_trip('late', 12, 27)))!;
    final v = openJourney(it, const [], extra: {0: [late]}, clock: () => _t0);
    expect([for (var k = 0; k < v.variantCount(0); k++) if (!v.isWalk(0, k)) v.rideOf(0, k).tripId], ['known', 'late']);
    expect(v.current.transitLegs.single.tripId, 'known', reason: 'the journey still takes its own bus');
    expect(v.choose(0, 1), isTrue);
    expect(v.current.transitLegs.single.tripId, 'late');
    expect(v.current.end, _m(39));
  });
}
