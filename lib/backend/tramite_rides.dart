import 'models.dart';
import 'tramite.dart';

/// At most this many buses per ride are added from Tramite (each needs its
/// trip asked, for when it gets there).
const kMaxTramiteRidesPerRide = 4;

/// Departures in [board] (Tramite's, at the stop [ride] is boarded at) of
/// [ride]'s line the same way (headsign), not cancelled, that leave no
/// sooner than [notBefore] and are not among [known] (trip ids the swipe
/// already has): the buses Transitous left out (e.g. a 60 an hour late,
/// only on Tramite's board), soonest first, at most
/// [kMaxTramiteRidesPerRide]. One leaving within 30 s of a bus the
/// swipe has ([knownTimes]) or of one taken already is the same bus under
/// another trip id (the timetable has the n70 at 04:04 twice): left out.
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
  final taken = <TramiteRow>[];
  final times = [...knownTimes];
  bool near(DateTime t) => times.any((x) => x.difference(t).abs() <= const Duration(seconds: 30));
  for (final r in rows) {
    if (taken.length == kMaxTramiteRidesPerRide) break;
    if (near(r.departure.time)) continue;
    taken.add(r);
    times.add(r.departure.time);
  }
  return taken;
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
