import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:maplibre_gl/maplibre_gl.dart';
import 'package:roma_transit/backend/backend.dart';
import 'package:roma_transit/backend/live_connection.dart';

/// Tramite answers shaped as served by tramite.realac.ci (trimmed).
Map<String, dynamic> stopTime(
  String trip,
  String sched,
  String dep, {
  bool realTime = false,
  String reason = 'NO_RT_DATA',
  Map<String, dynamic>? vehicle,
}) => {
  'source': 'rome',
  'tripId': '20261113_${sched.substring(11, 16)}_it-Lazio-Rome_$trip',
  'gtfsTripId': trip,
  'serviceDate': '20261113',
  'routeId': 'it-Lazio-Rome_60',
  'routeShortName': '60',
  'routeType': 3,
  'directionId': 1,
  'headsign': 'P.ZA VENEZIA',
  'stopId': 'it-Lazio-Rome_71527',
  'stopSequence': 1,
  'scheduledDeparture': sched,
  'departure': dep,
  'scheduledArrival': sched,
  'arrival': dep,
  'realTime': realTime,
  'departureTimestampReason': reason,
  'tripFrom': {'stopId': 'it-Lazio-Rome_71527', 'name': 'LGO PUGLIESE', 'lat': 41.946, 'lon': 12.554},
  'tripTo': {'stopId': 'it-Lazio-Rome_70038', 'name': 'P.ZA VENEZIA', 'lat': 41.896, 'lon': 12.482},
  'vehicle': ?vehicle,
};

void main() {
  final stop = Stop(
    id: 'it-Lazio-Rome_71527',
    name: 'LGO PUGLIESE',
    position: const LatLng(41.946, 12.554),
    distanceMeters: 0,
  );

  test('board rows: waiting bus, inferred late, timetable', () {
    final rows = TramiteClient.parseRows({
      'stopTimes': [
        stopTime(
          '0#2384-15',
          '2026-11-13T13:33:00Z',
          '2026-11-13T13:44:54Z',
          realTime: true,
          reason: 'PREDICTED',
          vehicle: {
            'id': '5039',
            'started': false,
            'currentStopSequence': 1,
            'lat': 41.946,
            'lon': 12.554,
            'timestamp': '2026-11-13T13:43:36Z',
            'occupancyStatus': 'STANDING_ROOM_ONLY',
          },
        ),
        stopTime(
          '0#2363-9',
          '2026-11-13T13:49:00Z',
          '2026-11-13T13:56:06Z',
          reason: 'INFERRED',
          vehicle: {'id': '5088'},
        ),
        stopTime('0#2346-14', '2026-11-13T13:56:00Z', '2026-11-13T13:56:00Z'),
      ],
    });
    expect(rows.map((r) => r.departure.certainty), [Certainty.waiting, Certainty.estimated, Certainty.scheduled]);
    expect(rows[0].departure.backendTripId, '20261113_13:33_it-Lazio-Rome_0#2384-15');
    expect(rows[0].departure.stopId, 'it-Lazio-Rome_71527');
    expect(rows[1].inferred, isTrue);
    expect(rows[0].departure.occupancy, Occupancy.fewSeats);
    expect(rows[1].departure.occupancy, isNull, reason: 'none reported');
    expect(rows[1].departure.time.difference(rows[1].scheduled), const Duration(seconds: 426));
    final board = TramiteClient.parseBoard({
      'stopTimes': [stopTime('a', '2026-11-13T13:33:00Z', '2026-11-13T13:33:00Z')],
    }, stop);
    expect(board.single.line, '60');
    expect(board.single.stop, stop);
  });

  test('board: a NO_BUS time next to a live 60 is left out, one further away stays', () {
    final board = TramiteClient.parseBoard({
      'stopTimes': [
        stopTime(
          'live',
          '2026-11-13T13:30:00Z',
          '2026-11-13T13:33:00Z',
          realTime: true,
          reason: 'PREDICTED',
          vehicle: {'id': '5039', 'started': true},
        ),
        stopTime('dup', '2026-11-13T13:35:00Z', '2026-11-13T13:35:00Z', reason: 'NO_BUS'),
        stopTime('far', '2026-11-13T13:45:00Z', '2026-11-13T13:45:00Z', reason: 'NO_BUS'),
        stopTime('next', '2026-11-13T13:36:00Z', '2026-11-13T13:36:00Z'),
      ],
    }, stop);
    expect(board.single.next.map((d) => d.tripId), ['live', 'next', 'far']);
    expect(board.single.next.last.certainty, Certainty.noBus);
  });

  test('board: a NO_BUS time hidden next to a live 60 stays hidden until it is over 7 minutes away', () {
    Map<String, dynamic> data(String live) => {
      'stopTimes': [
        stopTime(
          'live',
          '2026-11-13T13:30:00Z',
          live,
          realTime: true,
          reason: 'PREDICTED',
          vehicle: {'id': '5039', 'started': true},
        ),
        stopTime('dup', '2026-11-13T13:35:00Z', '2026-11-13T13:35:00Z', reason: 'NO_BUS'),
      ],
    };
    List<String?> trips(List<BoardRow> b) => [for (final d in b.single.next) d.tripId];
    final hidden = <String>{};
    expect(trips(TramiteClient.parseBoard(data('2026-11-13T13:31:00Z'), stop, hidden: hidden)), ['live']); // 4 min
    expect(trips(TramiteClient.parseBoard(data('2026-11-13T13:29:00Z'), stop, hidden: hidden)), [
      'live',
    ]); // 6 min: stays
    expect(trips(TramiteClient.parseBoard(data('2026-11-13T13:27:00Z'), stop, hidden: hidden)), [
      'live',
      'dup',
    ]); // 8 min
    expect(trips(TramiteClient.parseBoard(data('2026-11-13T13:29:00Z'), stop)), [
      'live',
      'dup',
    ], reason: 'never hidden: 5 to hide');
  });

  test('a whole trip: its bus, every stop, the certainty', () {
    Map<String, dynamic> st(
      String id,
      int seq,
      String sched,
      String time, {
      bool rt = true,
      String reason = 'PREDICTED',
    }) => {
      'stopId': 'it-Lazio-Rome_$id',
      'name': id,
      'lat': 41.9,
      'lon': 12.5,
      'stopSequence': seq,
      'scheduledArrival': sched,
      'arrival': time,
      'scheduledDeparture': sched,
      'departure': time,
      'realTime': rt,
      'departureTimestampReason': reason,
    };
    final t = TramiteClient.parseTrip({
      'tripId': '20261113_14:33_it-Lazio-Rome_0#2384-15',
      'gtfsTripId': '0#2384-15',
      'routeShortName': '60',
      'directionId': 0,
      'vehicle': {
        'id': '5039',
        'started': true,
        'currentStopSequence': 2,
        'lat': 41.91,
        'lon': 12.51,
        'timestamp': '2026-11-13T13:43:36Z',
      },
      'stopTimes': [
        st('A', 1, '2026-11-13T13:33:00Z', '2026-11-13T13:33:00Z', rt: false, reason: 'NO_RT_DATA'),
        st('B', 2, '2026-11-13T13:40:00Z', '2026-11-13T13:45:00Z'),
        st('C', 3, '2026-11-13T13:50:00Z', '2026-11-13T13:55:00Z', reason: 'PROPAGATED'),
      ],
    })!;
    expect(t.tripId, '0#2384-15');
    expect(t.certainty, Certainty.moving);
    expect(t.bus?.id, '5039');
    expect(t.bus?.stopId, 'it-Lazio-Rome_B', reason: 'the stop it is heading to');
    expect(t.passed(t.stops[0]), isTrue);
    expect(t.passed(t.stops[1]), isFalse);
    expect(t.stops[2].arrival.difference(t.stops[2].scheduledArrival), const Duration(minutes: 5));
    expect(TramiteClient.parseTrip(null), isNull);
    final noBus = TramiteClient.parseTrip({
      'tripId': 'x',
      'gtfsTripId': 'x',
      'routeShortName': '60',
      'stopTimes': [
        st('A', 1, '2026-11-13T13:33:00Z', '2026-11-13T13:33:00Z', rt: false, reason: 'NO_BUS'),
        st('B', 2, '2026-11-13T13:40:00Z', '2026-11-13T13:40:00Z', rt: false, reason: 'NO_BUS'),
      ],
    })!;
    expect(noBus.certainty, Certainty.noBus);
    expect(noBus.stops.every((s) => s.noBus), isTrue);
    expect(TramiteClient.tripTopic('T', lineId: 'p_60', stopId: 'p_A'), 'trip=T,line=p_60,stop=p_A');
  });

  test('rides by number: whole trips with their line, mode and colour', () async {
    Uri? asked;
    final t = TramiteClient(
      baseUrl: 'https://tramite.test',
      client: MockClient((req) async {
        asked = req.url;
        Map<String, dynamic> st(String id, int seq, String time) => {
          'stopId': 'it-trenitalia_$id',
          'name': id,
          'lat': 41.9,
          'lon': 12.5,
          'stopSequence': seq,
          'scheduledArrival': time,
          'arrival': time,
          'scheduledDeparture': time,
          'departure': time,
          'realTime': false,
          'departureTimestampReason': 'NO_RT_DATA',
        };
        return http.Response(
          jsonEncode([
            {
              'tripId': '20261129_17:05_it-trenitalia_12633',
              'gtfsTripId': '12633',
              'routeShortName': 'REG',
              'tripShortName': '12633',
              'routeType': 2,
              'routeColor': '00843D',
              'stopTimes': [st('S08409', 1, '2026-11-29T16:05:00Z'), st('S09218', 9, '2026-11-29T18:20:00Z')],
            },
          ]),
          200,
        );
      }),
    );
    final rides = await t.tripsByNumber('12633');
    expect(asked?.path, '/v1/trips');
    expect(asked?.queryParameters['number'], '12633');
    final r = rides.single;
    expect(r.line, 'REG 12633', reason: 'Trenitalia shows its train numbers');
    expect(r.mode, 'RAIL');
    expect(r.color, isNotNull);
    expect(r.backendTripId, '20261129_17:05_it-trenitalia_12633');
    expect(r.stops.length, 2);
  });

  test('occupancy: GTFS-RT statuses in four steps', () {
    expect(Occupancy.parse('EMPTY'), Occupancy.manySeats);
    expect(Occupancy.parse('MANY_SEATS_AVAILABLE'), Occupancy.manySeats);
    expect(Occupancy.parse('FEW_SEATS_AVAILABLE'), Occupancy.fewSeats);
    expect(Occupancy.parse('STANDING_ROOM_ONLY'), Occupancy.fewSeats);
    expect(Occupancy.parse('CRUSHED_STANDING_ROOM_ONLY'), Occupancy.crowded);
    expect(Occupancy.parse('FULL'), Occupancy.crowded);
    expect(Occupancy.parse('NOT_ACCEPTING_PASSENGERS'), Occupancy.notBoarding);
    expect(Occupancy.parse('NO_DATA_AVAILABLE'), isNull);
    expect(Occupancy.parse(null), isNull);
  });

  test('vehicles with their line colour', () {
    final vs = TramiteClient.parseVehicles([
      {
        'source': 'rome',
        'id': '5039',
        'routeShortName': '60',
        'routeColor': 'D02F2F',
        'gtfsTripId': '0#2384-15',
        'tripId': '20261113_14:33_it-Lazio-Rome_0#2384-15',
        'directionId': 1,
        'lat': 41.946,
        'lon': 12.554,
        'currentStopSequence': 1,
        'timestamp': '2026-11-13T13:43:36Z',
        'occupancyStatus': 'NOT_ACCEPTING_PASSENGERS',
      },
    ]);
    expect(vs.single.color, '#D02F2F');
    expect(vs.single.vehicle.occupancy, Occupancy.notBoarding);
    expect(vs.single.vehicle.backendTripId, '20261113_14:33_it-Lazio-Rome_0#2384-15');
    expect(vs.single.vehicle.started, isFalse);
    expect(vs.single.vehicle.fix, vs.single.vehicle.position);
  });

  test('an estimated position keeps its GPS fix apart', () {
    final v = TramiteClient.parseVehicle({
      'id': '5039',
      'lat': 41.95,
      'lon': 12.56,
      'estimated': true,
      'gpsLat': 41.946,
      'gpsLon': 12.554,
      'timestamp': '2026-11-13T13:43:36Z',
    }).vehicle;
    expect(v.position, const LatLng(41.95, 12.56));
    expect(v.fix, const LatLng(41.946, 12.554));
  });

  test('coverage: by id prefix, for stops, lines and trips', () async {
    final t = TramiteClient(
      baseUrl: 'https://tramite.test',
      client: MockClient(
        (req) async => http.Response(
          jsonEncode([
            {'id': 'rome', 'idPrefix': 'it-Lazio-Rome'},
          ]),
          200,
        ),
      ),
    );
    expect(t.covers('it-Lazio-Rome_71527'), isFalse, reason: 'unknown until Tramite answers');
    await t.loadCoverage();
    expect(t.covers('it-Lazio-Rome_71527'), isTrue);
    expect(t.covers('20261113_14:33_it-Lazio-Rome_0#2384-15'), isTrue);
    expect(t.covers('it-Lazio-Cotral_123'), isFalse);
    expect(t.covers('20261113_14:33_it-Lazio-Cotral_9'), isFalse);
    expect(t.prefixOf('it-Lazio-Rome_60'), 'it-Lazio-Rome');
    expect(TramiteClient.lineId('it-Lazio-Rome', '85'), 'it-Lazio-Rome_85');
    expect(TramiteClient.departuresTopic('it-Lazio-Rome_71527', tripId: 'T'), 'departures=it-Lazio-Rome_71527,trip=T');
    expect(
      TramiteClient.departuresTopic('it-Lazio-Cotral_f13889', tripId: 'T', lineId: 'it-Lazio-Cotral_MR1A'),
      'departures=it-Lazio-Cotral_f13889,trip=T,line=it-Lazio-Cotral_MR1A',
    );
  });

  test('coverage: sources whose area holds a place', () async {
    var calls = 0;
    final t = TramiteClient(
      baseUrl: 'https://tramite.test',
      client: MockClient((req) async {
        calls++;
        return http.Response(
          jsonEncode([
            {
              'id': 'rome',
              'idPrefix': 'it-Lazio-Rome',
              'bbox': [41.6, 12.2, 42.1, 12.9],
            },
            {
              'id': 'tper-bo',
              'idPrefix': 'it-Emilia-Romagna-TPER-Bologna',
              'bbox': [44.1, 10.9, 44.8, 11.8],
            },
            {
              'id': 'trenitalia',
              'idPrefix': 'it-trenitalia',
              'bbox': [36.6, 6.6, 47.1, 18.5],
            },
            {'id': 'new', 'idPrefix': 'it-New'}, // timetable still loading: no area yet
          ]),
          200,
        );
      }),
    );
    await t.loadCoverage();
    expect(t.prefixesAt(const LatLng(41.90, 12.49)), ['it-Lazio-Rome', 'it-trenitalia', 'it-New']);
    expect(t.prefixesAt(const LatLng(44.49, 11.34)), ['it-Emilia-Romagna-TPER-Bologna', 'it-trenitalia', 'it-New']);
    expect(t.prefixesAt(const LatLng(42.13, 12.49)), contains('it-Lazio-Rome'), reason: 'within the margin');
    expect(t.prefixesAt(const LatLng(45.46, 9.19)), ['it-trenitalia', 'it-New'], reason: 'Milan: national only');
    await t.loadCoverage();
    expect(calls, 1, reason: 'a missing area is asked again only after a few minutes');
  });

  test('coverage: unreachable Tramite covers nothing', () async {
    final t = TramiteClient(baseUrl: 'https://tramite.test', client: MockClient((_) async => http.Response('', 503)));
    await t.loadCoverage();
    expect(t.prefixes, isEmpty);
    expect(t.covers('it-Lazio-Rome_71527'), isFalse);
  });

  group('live connection', () {
    late _FakeTramite server;
    late LiveConnection live;
    setUp(() async {
      server = await _FakeTramite.start();
      live = LiveConnection(TramiteClient(baseUrl: server.url));
    });
    tearDown(() async {
      live.pause();
      await server.close();
    });

    test('subscribing sends one batch and delivers the current state, then changes', () async {
      final a = <Object?>[], b = <Object?>[];
      final subA = live.subscribe('line=it-Lazio-Rome_60', a.add);
      live.subscribe('bbox=1,2,3,4', b.add);
      await server.waitForTopics({'line=it-Lazio-Rome_60', 'bbox=1,2,3,4'});
      expect(server.posts, hasLength(1), reason: 'both topics in one request');
      await _until(() => a.isNotEmpty && b.isNotEmpty);
      expect(a.single, ['current line=it-Lazio-Rome_60']);
      server.push('line=it-Lazio-Rome_60', ['moved']);
      await _until(() => a.length == 2);
      expect(a.last, ['moved']);

      subA.cancel();
      await server.waitForTopics({'bbox=1,2,3,4'});
      server.push('line=it-Lazio-Rome_60', ['ignored']);
      server.push('bbox=1,2,3,4', ['area']);
      await _until(() => b.length == 2);
      expect(a, hasLength(2), reason: 'unsubscribed: no more data');
    });

    test('a second subscriber to a followed topic gets the last state at once', () async {
      final first = <Object?>[], second = <Object?>[];
      live.subscribe('line=it-Lazio-Rome_60', first.add);
      await _until(() => first.isNotEmpty);
      live.subscribe('line=it-Lazio-Rome_60', second.add);
      await _until(() => second.isNotEmpty);
      expect(second.single, ['current line=it-Lazio-Rome_60']);
      expect(server.posts, hasLength(1), reason: 'already followed: nothing to tell Tramite');
    });

    test('after a dropped connection everything is subscribed again', () async {
      final got = <Object?>[];
      live.subscribe('line=it-Lazio-Rome_60', got.add);
      await _until(() => got.isNotEmpty);
      await server.dropStreams();
      await _until(
        () => server.streams == 2 && server.topics.contains('line=it-Lazio-Rome_60'),
        timeout: const Duration(seconds: 10),
      );
      await _until(() => got.length == 2);
    });
  });
}

Future<void> _until(bool Function() ok, {Duration timeout = const Duration(seconds: 5)}) async {
  final end = DateTime.now().add(timeout);
  while (!ok()) {
    if (DateTime.now().isAfter(end)) fail('timed out');
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
}

/// A minimal Tramite stream server: GET /v1/stream (hello, then pushes),
/// POST /v1/stream/{id}/topics (current state of each added topic).
class _FakeTramite {
  _FakeTramite._(this._server);
  final HttpServer _server;
  final Set<String> topics = {};
  final List<Map<String, dynamic>> posts = [];
  final List<HttpResponse> _open = [];
  int streams = 0;

  String get url => 'http://127.0.0.1:${_server.port}';

  static Future<_FakeTramite> start() async {
    final f = _FakeTramite._(await HttpServer.bind(InternetAddress.loopbackIPv4, 0));
    f._server.listen(f._handle);
    return f;
  }

  Future<void> _handle(HttpRequest req) async {
    if (req.method == 'GET' && req.uri.path == '/v1/stream') {
      streams++;
      topics.clear();
      final res = req.response
        ..headers.contentType = ContentType('text', 'event-stream')
        ..bufferOutput = false;
      _open.add(res);
      res.write('event: hello\ndata: {"id":"s$streams"}\n\n'); // unbuffered: sent now
      return;
    }
    if (req.method == 'POST' && req.uri.path == '/v1/stream/s$streams/topics') {
      final body = jsonDecode(await utf8.decodeStream(req)) as Map<String, dynamic>;
      posts.add(body);
      topics.removeAll((body['remove'] as List).cast<String>());
      final added = (body['add'] as List).cast<String>();
      topics.addAll(added);
      req.response.statusCode = 204;
      await req.response.close();
      for (final t in added) {
        push(t, ['current $t']);
      }
      return;
    }
    req.response.statusCode = 404;
    await req.response.close();
  }

  void push(String topic, Object data) {
    final res = _open.lastOrNull;
    if (res == null || !topics.contains(topic)) return;
    res.write('event: x\ndata: ${jsonEncode({'topic': topic, 'data': data})}\n\n');
  }

  Future<void> waitForTopics(Set<String> want) =>
      _until(() => topics.length == want.length && topics.containsAll(want));

  Future<void> dropStreams() async {
    for (final r in _open) {
      await r.close();
    }
    _open.clear();
  }

  Future<void> close() async {
    await dropStreams();
    await _server.close(force: true);
  }
}
