import 'package:flutter_test/flutter_test.dart';
import 'package:maplibre_gl/maplibre_gl.dart';
import 'package:roma_transit/backend/backend.dart';

void main() {
  // Three stops ~110 m apart along a meridian; the last is the first again
  // (a loop line).
  final stops = [
    TripStop(name: 'A', position: const LatLng(41.900, 12.5), stopId: 's_a'),
    TripStop(name: 'B', position: const LatLng(41.901, 12.5), stopId: 's_b'),
    TripStop(name: 'C', position: const LatLng(41.902, 12.5), stopId: 's_c'),
    TripStop(name: 'A', position: const LatLng(41.900, 12.5), stopId: 's_a'),
  ];
  Vehicle bus(LatLng at, {String? stopId, int? seq}) => Vehicle(
        id: 'v',
        label: 'v',
        tripId: 't',
        routeShortName: '1',
        position: at,
        timestamp: DateTime(2026),
        stopId: stopId,
        stopSequence: seq,
      );

  test('at the stop it heads to when close, else between', () {
    expect(busPlaceOnTrip(stops, bus(const LatLng(41.90101, 12.5), stopId: 's_b')), (index: 1, atStop: true));
    expect(busPlaceOnTrip(stops, bus(const LatLng(41.9005, 12.5), stopId: 's_b')), (index: 1, atStop: false));
  });

  test('before the first stop it is at it', () {
    expect(busPlaceOnTrip(stops, bus(const LatLng(41.89, 12.5), stopId: 's_a', seq: 1)), (index: 0, atStop: true));
  });

  test('a stop on the trip twice: the one nearest the sequence', () {
    expect(busPlaceOnTrip(stops, bus(const LatLng(41.9015, 12.5), stopId: 's_a', seq: 4)), (index: 3, atStop: false));
  });

  test("another trip's bus: placed by its stop only", () {
    expect(busPlaceOnTrip(stops, bus(const LatLng(41.9015, 12.5), seq: 3), bySequence: false), isNull);
    expect(busPlaceOnTrip(stops, bus(const LatLng(41.90101, 12.5), stopId: 's_b', seq: 9), bySequence: false),
        (index: 1, atStop: true));
  });

  test('once at a stop, it stays there until the feed says the next one', () {
    final memory = <String, int>{};
    final b = bus(const LatLng(41.9005, 12.5), stopId: 's_b'); // between A and B
    expect(keepAtStop(memory, 'v', busPlaceOnTrip(stops, b)!), (index: 1, atStop: false));
    // Drawn at B: at B.
    final atB = bus(const LatLng(41.90101, 12.5), stopId: 's_b');
    expect(keepAtStop(memory, 'v', busPlaceOnTrip(stops, atB)!), (index: 1, atStop: true));
    // Drawn past B (the estimate goes on), the feed still says B: still at B.
    final past = bus(const LatLng(41.9016, 12.5), stopId: 's_b');
    expect(busPlaceOnTrip(stops, past), (index: 1, atStop: false), reason: 'without the memory');
    expect(keepAtStop(memory, 'v', busPlaceOnTrip(stops, past)!), (index: 1, atStop: true));
    // The feed says C: on the way from B to C.
    final toC = bus(const LatLng(41.9016, 12.5), stopId: 's_c');
    expect(keepAtStop(memory, 'v', busPlaceOnTrip(stops, toC)!), (index: 2, atStop: false));
    expect(memory, isEmpty);
    // Another bus is not kept anywhere by this one.
    expect(keepAtStop(memory, 'w', busPlaceOnTrip(stops, past)!), (index: 1, atStop: false));
  });

  test('heading to B but drawn already at C: on the way to B', () {
    final memory = <String, int>{};
    final atC = bus(const LatLng(41.902, 12.5), stopId: 's_b');
    expect(keepAtStop(memory, 'v', busPlaceOnTrip(stops, atC)!), (index: 1, atStop: false));
  });

  test('at the stop once its live arrival time is reached; never a later stop', () {
    final now = DateTime(2026, 12, 2, 10);
    // Heading to B, drawn 55 m before it.
    final b = bus(const LatLng(41.9005, 12.5), stopId: 's_b');
    final arrivals = [null, now.add(const Duration(seconds: 20)), now.subtract(const Duration(seconds: 30)), null];
    expect(busPlaceOnTrip(stops, b, arrivals: arrivals, now: now), (index: 1, atStop: false), reason: 'B is 20 s away');
    expect(busPlaceOnTrip(stops, b, arrivals: arrivals, now: now.add(const Duration(seconds: 20))), (index: 1, atStop: true));
    // C's time is past too, but the feed says B: at B, not C.
    expect(busPlaceOnTrip(stops, b, arrivals: [null, null, now, null], now: now), (index: 1, atStop: false));
    // No live time: as before.
    expect(busPlaceOnTrip(stops, b, now: now), (index: 1, atStop: false));
  });

  test('sequence alone, and unknown', () {
    expect(busPlaceOnTrip(stops, bus(const LatLng(41.9015, 12.5), seq: 3)), (index: 2, atStop: false));
    expect(busPlaceOnTrip(stops, bus(const LatLng(41.9015, 12.5), stopId: 'elsewhere')), isNull);
    expect(busPlaceOnTrip(stops, bus(const LatLng(41.9015, 12.5))), isNull);
  });
}
