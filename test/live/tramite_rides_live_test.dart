// Every bus of a stretch, from Tramite's board limited to it, on a real
// search:
//   flutter test --tags live test/live/tramite_rides_live_test.dart
// Checks that Transitous and Tramite agree on what's needed to match a
// ride with its stretch board (stop ids, lines, trip ids): each ride's own
// bus is on its stretch's board, and the board's other buses are made
// into rides over the same stretch.
@Tags(['live'])
library;

import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:maplibre_gl/maplibre_gl.dart';
import 'package:roma_transit/backend/backend.dart';
import 'package:roma_transit/backend/config.dart';
import 'package:roma_transit/backend/route_search.dart';
import 'package:roma_transit/backend/tramite_rides.dart';

String _hm(DateTime t) => t.toLocal().toIso8601String().substring(11, 16);

void main() {
  test('rides found on their stretch board, its buses made rides', () async {
    final t = TramiteClient(baseUrl: kTramiteUrl);
    await t.loadCoverage();
    final b = transitousRome();
    // Termini to Piazza Venezia: buses day and night.
    final groups = await RouteSearch(b.planner).search(const LatLng(41.9010, 12.5013), const LatLng(41.8960, 12.4823));
    final journeys = [for (final g in groups) ...g.options];
    final known = [
      for (final it in journeys)
        for (final l in it.transitLegs) ...[l, for (final a in l.alternatives) a.ride],
    ];
    final queries = stretchQueries(journeys, covers: t.covers, now: DateTime.now());
    expect(queries, isNotEmpty, reason: 'no stretch covered by Tramite in this search');
    var found = 0, added = 0;
    for (final q in queries) {
      final uri = Uri.parse('$kTramiteUrl/v1/stops/${Uri.encodeComponent(q.stop)}/departures')
          .replace(queryParameters: q.queryParameters);
      final res = await http.get(uri);
      expect(res.statusCode, 200, reason: '$uri');
      final rows = TramiteClient.parseRows(jsonDecode(utf8.decode(res.bodyBytes)));
      final ids = {for (final r in rows) r.departure.tripId};
      found += known.where((l) => l.fromStopId == q.stop && l.toStopId == q.to && ids.contains(l.tripId)).length;
      for (final l in stretchRides(q, rows, known)) {
        added++;
        // ignore: avoid_print
        print('${q.key} ${l.routeShortName} ${_hm(l.start)}→${_hm(l.end)} ${l.tripId}');
      }
    }
    expect(found, greaterThan(0), reason: "Transitous's buses are on Tramite's stretch boards");
    // ignore: avoid_print
    print('$found of Transitous on the boards, $added more from Tramite');
  }, timeout: const Timeout(Duration(minutes: 2)));
}
