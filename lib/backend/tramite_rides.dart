import 'backend.dart' show boardsAtSameStop;
import 'models.dart';
import 'tramite.dart';

/// At most this many buses per ride are added from Tramite (each needs its
/// trip asked, for when it gets there).
const kMaxTramiteRidesPerRide = 4;

/// Departures in [board] (Tramite's, at the stop [ride] is boarded at) of
/// [ride]'s line the same way (headsign), not cancelled, that leave no
/// sooner than [notBefore] and are not among [known] (trip ids Transitous
/// gave): the buses Transitous left out (e.g. a 60 an hour late, only on
/// Tramite's board), soonest first, at most [kMaxTramiteRidesPerRide].
/// One leaving within 30 s of a bus of the line Transitous gave there
/// ([knownTimes]) is that bus under another trip id (the two sources'
/// timetables differ): left out, as the app joins the two sources. Two
/// departures of Tramite's own board are both kept, however close: if
/// they are one bus, that is Tramite's to fix.
List<TramiteRow> missingRides(Leg ride, List<TramiteRow> board,
    {required Set<String?> known, Iterable<DateTime> knownTimes = const [], required DateTime notBefore}) {
  final rows = [
    for (final r in board)
      if (!r.cancelled &&
          r.item.line == ride.routeShortName &&
          ride.headsign != null &&
          r.item.headsign == ride.headsign &&
          r.departure.tripId != null &&
          !known.contains(r.departure.tripId) &&
          !r.departure.time.isBefore(notBefore))
        r,
  ]..sort((a, b) => a.departure.time.compareTo(b.departure.time));
  bool near(DateTime t) => knownTimes.any((x) => x.difference(t).abs() <= const Duration(seconds: 30));
  return rows.where((r) => !near(r.departure.time)).take(kMaxTramiteRidesPerRide).toList();
}

/// [row] (a departure from [ride]'s stop) as a ride like [ride]: boarding
/// where it does, getting off where [ride] does at the time [trip] (that
/// departure's whole trip, from Tramite) says. Null when [trip] doesn't
/// call there after the stop: nothing is guessed.
Leg? rideFromTramite(Leg ride, TramiteRow row, TramiteTrip? trip) {
  if (trip == null) return null;
  final board = trip.stops.where((s) => s.stopId == ride.fromStopId).firstOrNull;
  final off = trip.stops.where((s) => s.stopId == ride.toStopId && (board == null || s.sequence > board.sequence)).firstOrNull;
  if (off == null) return null;
  final d = row.departure;
  return Leg(
    mode: ride.mode,
    transit: true,
    start: d.time,
    end: off.arrival,
    fromName: ride.fromName,
    toName: ride.toName,
    from: ride.from,
    to: ride.to,
    points: ride.points,
    distanceMeters: ride.distanceMeters,
    routeShortName: ride.routeShortName,
    routeColor: ride.routeColor,
    routeTextColor: ride.routeTextColor,
    headsign: ride.headsign,
    tripId: d.tripId,
    backendTripId: d.backendTripId,
    realtime: d.realtime,
    delaySeconds: d.delaySeconds,
    arrivalDelaySeconds: off.arrival.difference(off.scheduledArrival).inSeconds,
    intermediateStops: ride.intermediateStops,
    via: ride.via,
    origin: d.origin,
    fromStopId: ride.fromStopId,
    toStopId: ride.toStopId,
    plannedStart: row.scheduled,
    plannedEnd: off.scheduledArrival,
  );
}

/// What buses from Tramite's boards are found for: a ride's stretch, from
/// the stop it is boarded at to the one it gets off at, its line and way.
/// Rides of different journeys over the same stretch share them.
String stretchOf(Leg ride) => '${ride.fromStopId}|${ride.toStopId}|${ride.routeShortName}|${ride.headsign}';

/// The buses only Tramite's boards have (see [missingRides]) for the rides
/// [journeys] take, by stretch ([stretchOf]), asked as soon as the list
/// is there: so a journey opens with them already in its swipe, and a
/// row's pill names them. One board per stop boarded at ([covers]: that
/// Tramite has), one trip per bus found (for when it gets where the ride
/// gets off). [notBefore]: buses leaving sooner are gone already.
Future<Map<String, List<Leg>>> tramiteRidesFor(
  Iterable<Itinerary> journeys, {
  required bool Function(String stopId) covers,
  required Future<List<TramiteRow>> Function(String stopId) departures,
  required Future<TramiteTrip?> Function(String tripId, String stopId) trip,
  required DateTime notBefore,
}) async {
  // Every bus Transitous gave: the rides and their alternatives, and the
  // planner's rides the walking rules walk.
  final known = <Leg>[
    for (final it in journeys)
      for (final x in {it, ?it.base})
        for (final l in x.transitLegs) ...[l, for (final a in l.alternatives) a.ride],
  ];
  final knownTrips = {for (final l in known) l.tripId};
  // One ride per stretch taken.
  final stretches = <String, Leg>{};
  for (final it in journeys) {
    for (final l in it.transitLegs) {
      final stop = l.fromStopId;
      if (l.onBoard || stop == null || l.toStopId == null || l.headsign == null || !covers(stop)) continue;
      stretches.putIfAbsent(stretchOf(l), () => l);
    }
  }
  final boards = <String, Future<List<TramiteRow>?>>{};
  Future<List<TramiteRow>?> boardAt(String stop) =>
      boards[stop] ??= departures(stop).then<List<TramiteRow>?>((b) => b, onError: (_) => null);
  final trips = <String, Future<TramiteTrip?>>{};
  Future<TramiteTrip?> tripOf(String id, String stop) =>
      trips['$id|$stop'] ??= trip(id, stop).then<TramiteTrip?>((t) => t, onError: (_) => null);
  final out = <String, List<Leg>>{};
  await Future.wait([
    for (final MapEntry(key: key, value: ride) in stretches.entries)
      () async {
        final board = await boardAt(ride.fromStopId!);
        if (board == null) return;
        final rows = missingRides(ride, board,
            known: knownTrips,
            knownTimes: [
              for (final l in known)
                if (l.routeShortName == ride.routeShortName && boardsAtSameStop(l, ride)) l.start,
            ],
            notBefore: notBefore);
        final legs = await Future.wait([
          for (final r in rows)
            tripOf(r.departure.backendTripId ?? r.departure.tripId!, ride.fromStopId!).then((t) => rideFromTramite(ride, r, t)),
        ]);
        final added = [for (final l in legs) ?l];
        if (added.isNotEmpty) out[key] = added;
      }(),
  ]);
  return out;
}

/// [rides] ([tramiteRidesFor]) for opening [it]: by its place among the
/// planner's rides (see openJourney `extra`), those of the stretch each
/// ride it takes covers; walked rides get none.
Map<int, List<Leg>> tramiteRidesOf(Itinerary it, Map<String, List<Leg>> rides) {
  if (rides.isEmpty) return const {};
  final base = it.base ?? it;
  final now = it.transitLegs.toList();
  final walked = it.walkSlots;
  if (now.length != base.transitLegs.length - walked.length) return const {};
  return {
    for (var k = 0, u = 0; k < base.transitLegs.length; k++)
      if (!walked.contains(k)) k: ?rides[stretchOf(now[u++])],
  };
}
