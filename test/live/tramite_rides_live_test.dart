// Buses Transitous leaves out, taken from Tramite's boards, on a real search:
//   flutter test --tags live test/live/tramite_rides_live_test.dart
// Checks that Transitous and Tramite agree on what's needed to match a
// ride with the board (stop ids, line, headsign, trip ids): each ride's own
// bus is found on its stop's board as the same line the same way.
@Tags(['live'])
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:maplibre_gl/maplibre_gl.dart';
import 'package:roma_transit/backend/backend.dart';
import 'package:roma_transit/backend/config.dart';
import 'package:roma_transit/backend/route_search.dart';
import 'package:roma_transit/backend/tramite_rides.dart';

String _hm(DateTime t) => t.toLocal().toIso8601String().substring(11, 16);

void main() {
  test('rides matched with their stop board, missing buses built', () async {
    final t = TramiteClient(baseUrl: kTramiteUrl);
    await t.loadCoverage();
    final b = transitousRome();
    // Termini to Piazza Venezia: buses day and night.
    final groups = await RouteSearch(b.planner).search(const LatLng(41.9010, 12.5013), const LatLng(41.8960, 12.4823));
    final rides = [
      for (final g in groups)
        for (final it in g.options) ...it.transitLegs,
    ].where((l) => l.fromStopId != null && t.covers(l.fromStopId) && l.mode == 'BUS').take(8).toList();
    expect(rides, isNotEmpty, reason: 'no bus ride covered by Tramite in this search');
    var matched = 0, added = 0;
    for (final ride in rides) {
      final board = await t.departures(ride.fromStopId!);
      // The ride's own bus, as the same line the same way.
      final own = missingRides(ride, board, known: const {}, notBefore: DateTime.now().subtract(const Duration(minutes: 2)))
          .where((r) => r.departure.tripId == ride.tripId);
      if (own.isNotEmpty) matched++;
      final missing = missingRides(ride, board, known: {ride.tripId}, knownTimes: [ride.start], notBefore: DateTime.now());
      for (final r in missing) {
        final trip = await t.trip(r.departure.backendTripId ?? r.departure.tripId!, stopId: ride.fromStopId);
        final leg = rideFromTramite(ride, r, trip);
        if (leg != null) {
          added++;
          expect(leg.end.isAfter(leg.start), isTrue);
        }
        // ignore: avoid_print
        print('${ride.routeShortName} ${ride.fromName} -> ${ride.toName}: ${r.departure.tripId} ${_hm(r.departure.time)} '
            '${leg == null ? 'no time at ${ride.toName}' : 'there ${_hm(leg.end)}'}');
      }
    }
    // ignore: avoid_print
    print('rides ${rides.length}: own bus found on the board for $matched, buses built $added');
    expect(matched, greaterThan(rides.length ~/ 2), reason: 'Transitous and Tramite should agree on most rides');
  }, timeout: const Timeout(Duration(minutes: 3)));
}
