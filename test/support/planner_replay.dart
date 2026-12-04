// Records and replays the planner's network traffic, and runs the app's
// journey pipeline on it (as home_page does): planner search, Tramite's
// view of every ride, live times, the list's rows, and each journey opened
// with its swipe options. A snapshot of the result lets a change to the
// planner be compared against the code before it on the same real data.
import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:maplibre_gl/maplibre_gl.dart';
import 'package:roma_transit/backend/backend.dart';
import 'package:roma_transit/backend/config.dart' show kMotisUrl;
import 'package:roma_transit/backend/live_rides.dart';
import 'package:roma_transit/backend/motis.dart';
import 'package:roma_transit/backend/preferences.dart';
import 'package:roma_transit/backend/route_search.dart';
import 'package:roma_transit/backend/tramite_rides.dart';
import 'package:roma_transit/backend/trip_variants.dart';
import 'package:roma_transit/backend/walk_rules.dart';

const kTramiteUrlForTests = 'https://tramite.realac.ci';

/// Every GET/POST answered, by method, URL and body; and the status of
/// those answered with an error (e.g. a trip Tramite doesn't know there),
/// so the replay fails them the same way. Each is asked once.
class RecordingClient extends http.BaseClient {
  RecordingClient(this._inner);
  final http.Client _inner;
  final calls = <String, String>{};
  final failed = <String, int>{};

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final body = request is http.Request ? request.body : '';
    // Asked again (e.g. by another walking setting): the same answer, so
    // every run sees one moment and the replay gives each what it saw.
    final seen = callKey(request.method, request.url, body);
    if (calls[seen] case final hit?) {
      return http.StreamedResponse(Stream.value(utf8.encode(hit)), 200, request: request);
    }
    if (failed[seen] case final status?) {
      return http.StreamedResponse(Stream.value(utf8.encode('failed when recorded')), status, request: request);
    }
    final res = await _inner.send(request);
    final bytes = await res.stream.toBytes();
    if (res.statusCode == 200) {
      calls[seen] = utf8.decode(bytes);
    } else {
      failed[seen] = res.statusCode;
    }
    return http.StreamedResponse(Stream.value(bytes), res.statusCode, headers: res.headers, request: request);
  }
}

/// Answers only what was recorded; anything else fails the test loudly.
class ReplayClient extends http.BaseClient {
  ReplayClient(this.calls, [this.failed = const {}]);
  final Map<String, String> calls;
  final Map<String, int> failed;
  final missing = <String>[];

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final body = request is http.Request ? request.body : '';
    final k = callKey(request.method, request.url, body);
    final hit = calls[k];
    if (failed[k] case final status?) {
      return http.StreamedResponse(Stream.value(utf8.encode('failed when recorded')), status, request: request);
    }
    if (hit == null) {
      missing.add(k);
      return http.StreamedResponse(Stream.value(utf8.encode('not recorded')), 404, request: request);
    }
    return http.StreamedResponse(Stream.value(utf8.encode(hit)), 200, request: request);
  }
}

String callKey(String method, Uri url, String body) {
  final q = url.queryParameters.entries.toList()..sort((a, b) => a.key.compareTo(b.key));
  return '$method ${url.replace(queryParameters: {for (final e in q) e.key: e.value})} $body';
}

/// One recorded search.
class PlannerCase {
  PlannerCase({
    required this.name,
    required this.from,
    required this.to,
    required this.at,
    required this.calls,
    this.failed = const {},
  });
  final String name;
  final LatLng from;
  final LatLng to;
  final DateTime at;
  final Map<String, String> calls;

  /// Requests answered with an error, by status.
  final Map<String, int> failed;

  Map<String, dynamic> toJson() => {
    'name': name,
    'from': [from.latitude, from.longitude],
    'to': [to.latitude, to.longitude],
    'at': at.toUtc().toIso8601String(),
    'calls': calls,
    'failed': failed,
  };

  static PlannerCase fromJson(Map<String, dynamic> j) => PlannerCase(
    name: j['name'] as String,
    from: LatLng((j['from'] as List)[0] as double, (j['from'] as List)[1] as double),
    to: LatLng((j['to'] as List)[0] as double, (j['to'] as List)[1] as double),
    at: DateTime.parse(j['at'] as String),
    calls: (j['calls'] as Map).cast<String, String>(),
    failed: ((j['failed'] as Map?) ?? const {}).cast<String, int>(),
  );

  void save(File f) => f.writeAsBytesSync(gzip.encode(utf8.encode(jsonEncode(toJson()))));
  static PlannerCase load(File f) =>
      fromJson(jsonDecode(utf8.decode(gzip.decode(f.readAsBytesSync()))) as Map<String, dynamic>);
}

/// What the last [runPipeline] built, for simulations on top of it, and
/// the journeys it left out as not worth taking.
late ({
  List<RouteGroup> rows,
  // The planner's journeys, and those with every bus their rides can take.
  List<Itinerary> searched,
  List<Itinerary> planned,
  LiveRide? Function(Leg) liveOf,
  WalkCache walks,
  DateTime Function() clock,
  List<(Itinerary, LeftOut)> leftOut,
})
lastContext;

String _hm(DateTime t) => t.toUtc().toIso8601String().substring(11, 16);
String _ride(Leg l) => '${l.routeShortName ?? l.mode}@${_hm(l.start)}[${l.tripId}] ${l.fromStopId}>${l.toStopId}';

/// The app's pipeline on [http] at time [at]: what the list shows and what
/// each journey offers when opened. Deterministic for the same answers.
/// [liking] and [prefer] are the settings "how much you like walking" and
/// "route preference": the app's defaults unless given.
Future<Map<String, dynamic>> runPipeline(
  http.Client client,
  LatLng from,
  LatLng to,
  DateTime at, {
  WalkLiking liking = WalkLiking.aBit,
  RoutePreference prefer = RoutePreference.balanced,
}) async {
  final policy = liking.policy;
  DateTime clock() => at;
  final motis = MotisClient(baseUrl: kMotisUrl, client: client)..walkingSpeedKmh = walkingSpeedKmh;
  final walks = WalkCache(motis);
  final leftOut = <(Itinerary, LeftOut)>[];
  final search = RouteSearch(
    motis,
    walks: walks,
    policy: policy,
    rank: prefer.rank,
    stayOn: prefer.stayOn,
    trips: motis,
    clock: clock,
    onLeftOut: (it, why) => leftOut.add((it, why)),
  );
  final groups = await search.search(from, to, toName: 'dest');
  final its = [for (final g in groups) ...g.options];

  // Every bus of the stretches from Tramite, asked as the list comes (as
  // the app does on the stream; the data is the same as the endpoint's). A
  // recording without these boards has none.
  final known = [
    for (final it in its)
      for (final x in {it, ?it.base})
        for (final l in x.transitLegs) ...[l, for (final a in l.alternatives) a.ride],
  ];
  final tramiteRides = <String, List<Leg>>{};
  final boardCertainty = <String, Certainty>{};
  for (final q in stretchQueries(its, covers: (stop) => stop.startsWith('it-Lazio-Rome_'), now: at, leave: at)) {
    final uri = Uri.parse('$kTramiteUrlForTests/v1/stops/${Uri.encodeComponent(q.stop)}/departures')
        .replace(queryParameters: q.queryParameters);
    final res = await client.get(uri);
    if (res.statusCode != 200) continue;
    final rows = TramiteClient.parseRows(jsonDecode(utf8.decode(res.bodyBytes)));
    boardCertainty.addAll({for (final r in rows) ?r.departure.tripId: r.departure.certainty ?? Certainty.scheduled});
    final rides = stretchRides(q, rows, known);
    if (rides.isNotEmpty) tramiteRides[q.key] = rides;
  }
  // Each journey with every bus its rides can take: the list and an opened
  // journey work on these (as the app does); the grey buses that won't come
  // are taken out once Tramite's view of them is known (below).
  final all = [for (final it in its) withAllRides(it, its, extraOf: (more) => tramiteRidesOf(more, tramiteRides))];

  // Tramite's view of every ride and bus it covers (the app follows them as
  // stream topics; the data is the same as the trip endpoint's).
  final trips = <String, TramiteTrip?>{};
  final rides = [
    for (final it in all)
      for (final x in {it, ?it.base})
        for (final l in x.transitLegs) ...[l, for (final a in l.alternatives) a.ride],
  ];
  for (final l in rides) {
    final id = l.backendTripId, raw = l.tripId;
    if (id == null || raw == null || trips.containsKey(raw) || !id.contains('_it-Lazio-Rome_')) continue;
    final uri = Uri.parse('$kTramiteUrlForTests/v1/trips/${Uri.encodeComponent(id)}')
        .replace(queryParameters: {'line': 'it-Lazio-Rome_${l.routeShortName}', 'stop': l.fromStopId ?? ''});
    final res = await client.get(uri);
    trips[raw] = res.statusCode == 200 ? TramiteClient.parseTrip(jsonDecode(utf8.decode(res.bodyBytes))) : null;
  }
  LiveRide? liveOf(Leg l) => liveRideFor(l, trips[l.tripId]);
  Certainty certainty(Leg l) =>
      (l.tripId == null ? null : trips[l.tripId])?.certainty ?? certaintyOf(realtime: l.realtime, tripId: l.tripId);
  int sureness(Leg l) => switch (l.mode == 'SUBWAY' ? Certainty.moving : certainty(l)) {
    Certainty.moving || Certainty.waiting => 2,
    Certainty.estimated || Certainty.returning => 1,
    Certainty.scheduled || Certainty.noBus => 0,
  };
  bool isLive(Leg l) =>
      l.mode == 'SUBWAY' ||
      switch (boardCertainty[l.tripId] ?? certainty(l)) {
        Certainty.scheduled || Certainty.noBus => false,
        _ => true,
      };
  final ghosts = ghostRides(all, isLive);
  final journeys = [for (final it in all) withoutGhosts(it, ghosts, walks: walks, policy: policy, clock: clock)];
  String kind(Itinerary it) {
    if (it.walkOnly) return 'walk';
    final sure = [for (final l in it.transitLegs) l.mode == 'SUBWAY' ? Certainty.moving : certainty(l)];
    if (sure.every((c) => c == Certainty.moving || c == Certainty.waiting)) return 'live';
    if (sure.any((c) => c == Certainty.estimated || c == Certainty.returning)) return 'predicted';
    return 'scheduled';
  }

  final listed = search.group(
    liveJourneys(journeys, liveOf, walks: walks, policy: policy, clock: clock, sureness: sureness),
    sureness: sureness,
  );
  final rows = [...listed.where((g) => !g.best.missedConnection), ...listed.where((g) => g.best.missedConnection)];

  Map<String, dynamic> journey(Itinerary it) {
    final out = <String, dynamic>{
      'rides': [for (final l in it.transitLegs) '${_ride(l)} ${certainty(l).name}'],
      'start': _hm(it.start),
      'end': _hm(it.end),
      'missed': it.missedConnection,
    };
    if (it.walkOnly) return out;
    // Opened as the app does (as listed, nothing added), then moved to the
    // live times as it does.
    final v = variantsFor(it, walks: walks, policy: policy, clock: clock);
    // The dots: the rides (or walking) that give a journey that works.
    out['swipe'] = [
      for (var s = 0; s < v.slotCount; s++)
        [for (final k in v.dotsOf(s)) v.isWalk(s, k) ? 'walk' : _ride(v.rideOf(s, k))],
    ];
    out['opened'] = [for (final l in v.current.transitLegs) _ride(l)];
    final live = applyLiveTimes(v.current, liveOf, walks: walks, policy: policy, clock: clock);
    out['openedLive'] = [for (final l in live.transitLegs) _ride(l)];
    out['openedLiveMissed'] = live.missedConnection;
    // Every swipe lands on the option asked for, also after the live update
    // that follows it (as in the app: the slot is then the user's).
    final jumps = <String>[];
    for (var s = 0; s < v.slotCount; s++) {
      for (final k in v.dotsOf(s)) {
        final w = variantsFor(it, walks: walks, policy: policy, clock: clock);
        // Which bus (trip and timetable time, in UTC like the rest of the
        // snapshot: CI runs in UTC), not its time shown: that moves with
        // the live times.
        String name(TripVariants t, int slot, int i) {
          if (t.isWalk(slot, i)) return 'walk';
          final r = t.rideOf(slot, i);
          return '${r.routeShortName}[${r.tripId}@${r.planned.toUtc().toIso8601String()}]';
        }

        final asked = name(w, s, k);
        w.choose(s, k);
        final after = applyLiveTimes(w.current, liveOf, walks: walks, policy: policy, clock: clock, pinned: {s});
        final w2 = identical(after, w.current) ? w : variantsFor(after, walks: walks, policy: policy, clock: clock);
        final got = name(w2, s, w2.choiceOf(s));
        if (got != asked) jumps.add('slot $s: asked $asked, got $got');
      }
    }
    if (jumps.isNotEmpty) out['swipeJumps'] = jumps;
    // Connections: every ride leaves no sooner than the walk before it ends.
    for (var j = 1; j < live.legs.length; j++) {
      if (live.legs[j].transit && live.legs[j - 1].end.isAfter(live.legs[j].start.add(const Duration(seconds: 1)))) {
        out['brokenConnection'] = true;
      }
    }
    return out;
  }

  lastContext = (
    rows: rows,
    searched: its,
    planned: journeys,
    liveOf: liveOf,
    walks: walks,
    clock: clock,
    leftOut: leftOut,
  );
  return {
    // Buses only Tramite's boards have, by stretch (when the boards were recorded).
    if (tramiteRides.isNotEmpty)
      'tramiteRides': {
        for (final k in tramiteRides.keys.toList()..sort()) k: [for (final l in tramiteRides[k]!) _ride(l)],
      },
    'rows': [
      for (final g in rows)
        {
          'signature': g.signature,
          'section': kind(g.best),
          if (g.hiddenBecause != null) 'showMore': g.hiddenBecause.runtimeType.toString(),
          'tags': [for (final t in g.tags) t.name],
          'options': [for (final it in g.options) journey(it)],
        },
    ],
    // Left out as not worth taking (each once, the first time).
    'leftOut': [
      ...{
        for (final (it, why) in leftOut)
          '${why.name}: ${it.transitLegs.map(_ride).join(' + ')} ${_hm(it.start)}-${_hm(it.end)}',
      },
    ],
  };
}
