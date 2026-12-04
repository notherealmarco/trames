import 'models.dart';
import 'tramite.dart';
import 'trip_numbers.dart';

/// Every bus of a leg's stretch, from Tramite: the board of the stop where
/// it is boarded, limited to the lines that do the stretch and to the trips
/// that call where it gets off, each with its arrival there (see
/// [StretchQuery]). Transitous gives only a few buses per ride, and leaves
/// some out (e.g. a 60 an hour late): these complete them.

/// How far past a leg's bus its stretch's buses go, per place in the
/// journey: 30 min for the first leg, 60 for the second... so the swipe
/// can move the later legs as far as the earlier ones go.
const kStretchWindow = Duration(minutes: 30);

/// Below this many buses a line's stretch goes on past the window.
const kStretchPerLine = 2;

/// No stretch boards for a journey whose first bus leaves later than this
/// from now: the buses only Tramite has (late, extra) are the next hours'.
const kStretchesWithin = Duration(hours: 1);

/// At most this many stretch boards are followed (a Tramite stream takes
/// 200 topics, the journeys' trips included).
const kMaxStretchBoards = 45;

/// The stretch boards to ask for [journeys] (the journeys listed), one per
/// pair of stops a leg goes between (its own bus and the buses its swipe
/// offers from the planner), on stops Tramite has ([covers]): the lines that
/// do it, from when the journey can get you to that stop (you set off at
/// [leave] and walk there, or the ride before gets there: a bus in between
/// can be caught too) to the leg's
/// bus plus [kStretchWindow] per place in its journey, the earliest and the
/// latest of the journeys over it; by the planner's times (to the minute:
/// live times moving don't change what is asked). None for
/// journeys whose first bus leaves more than [kStretchesWithin] after
/// [now]. At most [kMaxStretchBoards], those of the journeys listed first.
List<StretchQuery> stretchQueries(
  Iterable<Itinerary> journeys, {
  required bool Function(String stopId) covers,
  required DateTime now,
  DateTime? leave,
}) {
  final lines = <String, Set<String>>{};
  final from = <String, DateTime>{}, until = <String, DateTime>{};
  final stops = <String, (String, String)>{};
  for (final it in journeys) {
    final first = it.transitLegs.firstOrNull;
    if (first == null || first.start.isAfter(now.add(kStretchesWithin))) continue;
    final planned = it.base ?? it;
    final legs = planned.transitLegs.toList();
    DateTime minute(DateTime t) => DateTime.fromMillisecondsSinceEpoch(t.millisecondsSinceEpoch ~/ 60000 * 60000);
    // On foot to the first stop.
    final walk = planned.legs.takeWhile((l) => !l.transit).fold(Duration.zero, (d, l) => d + l.duration);
    for (final (k, ride) in legs.indexed) {
      if (ride.onBoard) continue;
      // There from: when you can be, setting off now (or at the time
      // chosen), or when the ride before gets there.
      final at = minute(k == 0 ? (leave ?? now).add(walk) : legs[k - 1].plannedArrival);
      final end = minute(ride.planned).add(kStretchWindow * (k + 1));
      for (final bus in [ride, for (final a in ride.alternatives) a.ride]) {
        final a = bus.fromStopId, b = bus.toStopId, line = bus.routeShortName;
        // A ride told apart by its number (a train) is its own: no line to ask.
        if (a == null || b == null || line == null || showsTripNumber(bus.backendTripId) || !covers(a) || !covers(b)) {
          continue;
        }
        final key = '$a>$b';
        stops[key] = (a, b);
        (lines[key] ??= {}).add(line);
        if (from[key] == null || at.isBefore(from[key]!)) from[key] = at;
        if (until[key] == null || end.isAfter(until[key]!)) until[key] = end;
      }
    }
  }
  return [
    for (final MapEntry(:key, value: (a, b)) in stops.entries.take(kMaxStretchBoards))
      StretchQuery(
        stop: a,
        to: b,
        lines: lines[key]!,
        start: from[key]!,
        window: until[key]!.difference(from[key]!),
        perLine: kStretchPerLine,
      ),
  ];
}

/// The buses of [rows] (a stretch board, see [StretchQuery]) as rides like
/// those of its stretch Transitous gave ([known]: the listed journeys'
/// rides and their alternatives): boarded where they are, getting off where
/// the board says, at its times; the rest (path, stops, names, colours)
/// from a ride of the same line over the same stretch. Left out: a bus
/// Transitous has (the same trip; or the same line at the same stop within
/// 30 s: the two sources' timetables differ, as the app joins them),
/// cancelled ones, and lines with no such ride.
List<Leg> stretchRides(StretchQuery q, List<TramiteRow> rows, Iterable<Leg> known) {
  final same = [
    for (final l in known)
      if (l.fromStopId == q.stop && l.toStopId == q.to) l,
  ];
  final trips = {for (final l in known) l.tripId};
  bool near(TramiteRow r) => same.any(
    (l) => l.routeShortName == r.item.line && l.start.difference(r.departure.time).abs() <= const Duration(seconds: 30),
  );
  return [
    for (final r in rows)
      if (r.to case final to?
          when !r.cancelled && r.departure.tripId != null && !trips.contains(r.departure.tripId) && !near(r))
        if (same.where((l) => l.routeShortName == r.item.line).firstOrNull case final like?) _ride(like, r, to),
  ];
}

Leg _ride(Leg like, TramiteRow r, ({DateTime arrival, DateTime scheduled}) to) {
  final d = r.departure;
  return Leg(
    mode: like.mode,
    transit: true,
    start: d.time,
    end: to.arrival.isBefore(d.time) ? d.time : to.arrival,
    fromName: like.fromName,
    toName: like.toName,
    from: like.from,
    to: like.to,
    points: like.points,
    distanceMeters: like.distanceMeters,
    routeShortName: like.routeShortName,
    routeColor: d.routeColor ?? like.routeColor,
    routeTextColor: d.routeTextColor ?? like.routeTextColor,
    headsign: r.item.headsign.isEmpty ? like.headsign : r.item.headsign,
    tripId: d.tripId,
    backendTripId: d.backendTripId,
    realtime: d.realtime,
    delaySeconds: d.delaySeconds,
    arrivalDelaySeconds: to.arrival.difference(to.scheduled).inSeconds,
    intermediateStops: like.intermediateStops,
    via: like.via,
    origin: d.origin,
    fromStopId: like.fromStopId,
    toStopId: like.toStopId,
  );
}

/// The buses of the stretches ([rides], by [StretchQuery.key]) that [it]'s
/// legs offer, by the leg's place among the planner's rides (see
/// withAllRides `extra`): for each, those of the stretches its own bus and
/// its swipe's buses go over.
Map<int, List<Leg>> tramiteRidesOf(Itinerary it, Map<String, List<Leg>> rides) {
  if (rides.isEmpty) return const {};
  final out = <int, List<Leg>>{};
  for (final (k, ride) in (it.base ?? it).transitLegs.indexed) {
    final keys = {
      for (final bus in [ride, for (final a in ride.alternatives) a.ride]) '${bus.fromStopId}>${bus.toStopId}',
    };
    final buses = [for (final key in keys) ...?rides[key]];
    if (buses.isNotEmpty) out[k] = buses;
  }
  return out;
}
