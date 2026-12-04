import 'package:maplibre_gl/maplibre_gl.dart';

import 'backend.dart';

/// A line as Tramite groups it: the routes passengers know by one number in
/// one place (Pisa's 5, not Florence's), and where its trips end.
class LineInfo {
  LineInfo({
    required this.lineId,
    required this.number,
    required this.mode,
    required this.destinations,
    this.source,
    this.friendlyName,
    this.color,
    this.textColor,
    this.distance,
    this.vehicles = 0,
  });

  /// `<prefix>_<number>`, or `<prefix>_<number>@<route>` when the number is
  /// several lines in its source.
  final String lineId;
  final String? source;

  /// routeShortName ("5") and its friendly name, when it has one.
  final String number;
  final String? friendlyName;

  /// BUS, TRAM, ... (see [modeOfRouteType]); GTFS colours.
  final String mode;
  final String? color;
  final String? textColor;

  /// From the point asked about to the line's nearest stop (m), in a
  /// search; its live buses when asked.
  final double? distance;
  final int vehicles;

  /// Busiest first.
  final List<DestinationInfo> destinations;

  /// The line's colours (see line_style.dart).
  LineColors get colors => lineColors(mode: mode, line: number, color: color, textColor: textColor, id: lineId);

  DestinationInfo? destination(String? id) => destinations.where((d) => d.id == id).firstOrNull;

  /// [id] and the destinations on its way (its "limitate", or the longer
  /// run it shortens).
  Set<String> withAlong(String id) => {id, ...?destination(id)?.along.where((a) => destination(a) != null)};

  static LineInfo parse(Map<String, dynamic> j) => LineInfo(
        lineId: j['lineId'] as String,
        source: j['source'] as String?,
        number: j['routeShortName'] as String? ?? '',
        friendlyName: switch (j['routeFriendlyName']) { final String s when s.isNotEmpty => s, _ => null },
        mode: modeOfRouteType(j['routeType'] as int?),
        color: j['routeColor'] as String?,
        textColor: j['routeTextColor'] as String?,
        distance: (j['distance'] as num?)?.toDouble(),
        vehicles: j['vehicles'] as int? ?? 0,
        destinations: [
          for (final d in (j['destinations'] as List? ?? const []).cast<Map<String, dynamic>>()) DestinationInfo.parse(d),
        ]..sort((a, b) => b.share.compareTo(a.share)),
      );
}

/// Where some of a line's trips end (their last stops within 300 m are one
/// destination).
class DestinationInfo {
  DestinationInfo({
    required this.id,
    required this.name,
    required this.share,
    this.along = const [],
    this.shapeId,
    this.stops = const [],
  });

  /// The prefixed stop id of where they end.
  final String id;
  final String name;

  /// Of the line's trips, how many end here (0–1).
  final double share;

  /// Destinations on the same way: runs ending earlier on the same path,
  /// or the longer one this shortens.
  final List<String> along;

  /// The path of its usual trip (see [TramiteClient.shape]).
  final String? shapeId;

  /// The stops of its usual trip (only from [TramiteClient.line]).
  final List<TripStop> stops;

  static DestinationInfo parse(Map<String, dynamic> j) => DestinationInfo(
        id: j['id'] as String,
        name: j['name'] as String? ?? '',
        share: (j['share'] as num?)?.toDouble() ?? 0,
        along: [for (final a in (j['along'] as List? ?? const [])) a as String],
        shapeId: j['shapeId'] as String?,
        stops: [
          for (final s in (j['stops'] as List? ?? const []).cast<Map<String, dynamic>>())
            TripStop(
              name: s['name'] as String? ?? '',
              position: LatLng((s['lat'] as num).toDouble(), (s['lon'] as num).toDouble()),
              stopId: s['stopId'] as String?,
            ),
        ],
      );
}

/// One way of a line: its [main] destination and the runs ending earlier
/// on the same path ([short], its "limitate", busiest first). The line view
/// shows one way at a time.
typedef LineWay = ({DestinationInfo main, List<DestinationInfo> short});

/// The line's ways, busiest first (by its busiest destination).
List<LineWay> lineWays(LineInfo line) {
  final out = <LineWay>[];
  for (final g in destinationGroups(line)) {
    if (g.shortens == null) {
      out.add((main: g.destination, short: []));
    } else {
      out.last.short.add(g.destination);
    }
  }
  return out;
}

/// The way [destinationId] is on (its main destination or a limitata).
LineWay? wayOf(LineInfo line, String? destinationId) => lineWays(line)
    .where((w) => w.main.id == destinationId || w.short.any((d) => d.id == destinationId))
    .firstOrNull;

/// The destinations of [way].
Set<String> wayIds(LineWay way) => {way.main.id, for (final d in way.short) d.id};

/// The way the line view shows for [selected] (see [wayIds]).
LineWay? selectedWay(LineInfo line, Set<String> selected) =>
    lineWays(line).where((w) => selected.contains(w.main.id)).firstOrNull;

/// What the line view shows first: the way of the bus or departure tapped
/// ([destinationId]); not known, the busiest way.
Set<String> initialSelection(LineInfo line, String? destinationId) {
  final way = wayOf(line, destinationId) ?? lineWays(line).firstOrNull;
  return way == null ? {} : wayIds(way);
}

/// The destination of a trip known only by its stops (the planner's): the
/// one whose usual trip ends nearest its last stop, within 300 m.
DestinationInfo? destinationOfTrip(LineInfo line, TripInfo trip) {
  final last = trip.stops.lastOrNull;
  if (last == null) return null;
  DestinationInfo? best;
  double? bestGap;
  for (final d in line.destinations) {
    final end = d.stops.lastOrNull;
    if (end == null) continue;
    final gap = last.stopId != null && last.stopId == end.stopId ? 0.0 : distanceMeters(last.position, end.position);
    if (gap <= 300 && (bestGap == null || gap < bestGap)) {
      best = d;
      bestGap = gap;
    }
  }
  return best;
}

/// What the line view's switch button does.
enum DestinationSwitch {
  /// One way and no limitate: no button.
  none,

  /// Two ways, no limitate: from one to the other.
  toggle,

  /// Three ways or more, or limitate to leave out: the panel.
  panel,
}

DestinationSwitch destinationSwitch(LineInfo line) {
  final ways = lineWays(line);
  if (ways.any((w) => w.short.isNotEmpty)) return DestinationSwitch.panel;
  return switch (ways.length) {
    < 2 => DestinationSwitch.none,
    2 => DestinationSwitch.toggle,
    _ => DestinationSwitch.panel,
  };
}

/// The way the toggle goes to from [selected] (see
/// [DestinationSwitch.toggle]): its destinations.
Set<String> toggledWay(LineInfo line, Set<String> selected) {
  final ways = lineWays(line);
  final other = ways.where((w) => !selected.contains(w.main.id)).firstOrNull ?? ways.first;
  return wayIds(other);
}

/// A limitata: a destination on the same way as a longer one (more stops on
/// its usual trip; the same number, the busier one), which it shortens.
/// Null for a destination that isn't one.
DestinationInfo? longerRun(LineInfo line, DestinationInfo d) {
  DestinationInfo? best;
  bool longer(DestinationInfo a, DestinationInfo b) =>
      a.stops.length > b.stops.length || (a.stops.length == b.stops.length && a.share > b.share);
  for (final id in d.along) {
    final o = line.destination(id);
    if (o == null || !longer(o, d)) continue;
    if (best == null || longer(o, best)) best = o;
  }
  return best;
}

/// The destinations as the panel lists them: each main one (busiest group
/// first), followed by its limitate ([longerRun]), busiest first.
List<({DestinationInfo destination, DestinationInfo? shortens})> destinationGroups(LineInfo line) {
  DestinationInfo root(DestinationInfo d) {
    var r = d;
    for (var i = 0; i < line.destinations.length; i++) {
      final up = longerRun(line, r);
      if (up == null) break;
      r = up;
    }
    return r;
  }

  final groups = <String, List<DestinationInfo>>{};
  for (final d in line.destinations) {
    (groups[root(d).id] ??= []).add(d);
  }
  double busiest(List<DestinationInfo> g) => g.map((d) => d.share).reduce((a, b) => a > b ? a : b);
  final ordered = groups.entries.toList()..sort((a, b) => busiest(b.value).compareTo(busiest(a.value)));
  return [
    for (final MapEntry(key: rootId, value: members) in ordered) ...[
      (destination: line.destination(rootId)!, shortens: null),
      for (final d in members..sort((a, b) => b.share.compareTo(a.share)))
        if (d.id != rootId) (destination: d, shortens: longerRun(line, d) ?? line.destination(rootId)),
    ],
  ];
}

/// Whether the line view's map shows [bus]: going to a [selected]
/// destination, the one running the tapped trip ([shownTripId]), or one
/// whose destination Tramite didn't give.
bool showsLineBus(Vehicle bus, Set<String> selected, String? shownTripId) =>
    bus.destinationId == null || selected.contains(bus.destinationId) || (shownTripId != null && bus.backendTripId == shownTripId);

/// When the first bus gets to a stop, and how sure that is.
typedef StopArrival = ({DateTime time, Certainty certainty});

/// For each of [stops] (the shown way's), the first of [trips]' buses to
/// get there: the earliest live or inferred time of a bus that hasn't gone
/// by it yet (at the stop a trip starts from, when it leaves). Null where
/// no bus is coming.
List<StopArrival?> earliestArrivals(List<TripStop> stops, Iterable<TramiteTrip> trips) {
  final out = List<StopArrival?>.filled(stops.length, null);
  for (final t in trips) {
    if (t.cancelled || t.stops.isEmpty) continue;
    final match = matchTripStops(stops, t);
    for (var i = 0; i < stops.length; i++) {
      final m = match[i];
      if (m == null || m.cancelled || t.passed(m) || !m.plausible || !(m.realtime || m.inferred)) continue;
      final first = identical(m, t.stops.first);
      final time = first ? m.departure : m.arrival;
      final scheduled = first ? m.scheduledDeparture : m.scheduledArrival;
      final certainty = m.realtime
          ? (t.started == true ? Certainty.moving : Certainty.waiting)
          : (time.isAfter(scheduled) ? Certainty.estimated : Certainty.returning);
      if (out[i] == null || time.isBefore(out[i]!.time)) out[i] = (time: time, certainty: certainty);
    }
  }
  return out;
}

/// Live buses by destination id.
Map<String, int> busesByDestination(Iterable<Vehicle> buses) {
  final out = <String, int>{};
  for (final b in buses) {
    if (b.destinationId case final d?) out[d] = (out[d] ?? 0) + 1;
  }
  return out;
}

/// One row of the line search: a line toward one of its destinations.
typedef LineSearchRow = ({LineInfo line, DestinationInfo destination, int buses});

/// The line search's rows: every destination of each of [lines] (nearest
/// line first, as Tramite gives them), busiest first, with its live buses
/// ([buses]: per line id, null when not asked).
List<LineSearchRow> lineSearchRows(List<LineInfo> lines, Map<String, List<Vehicle>> buses) => [
      for (final l in lines)
        if (busesByDestination(buses[l.lineId] ?? const []) case final count)
          for (final d in l.destinations) (line: l, destination: d, buses: count[d.id] ?? 0),
    ];

/// A trip as Tramite knows it, as the line view shows it: its stops at
/// their times now (live where believable), along [path] (Tramite's shape;
/// null: a straight line through the stops).
TripInfo tripInfoFromTramite(TramiteTrip t, List<LatLng>? path) {
  final stops = [
    for (final s in t.stops)
      TripStop(
        name: s.name,
        position: s.position,
        stopId: s.stopId,
        time: s.plausible && (s.realtime || s.inferred) ? s.departure : s.scheduledDeparture,
        scheduled: s.scheduledDeparture,
        live: s.plausible && s.realtime,
      ),
  ];
  return TripInfo(
    line: t.routeShortName ?? t.line,
    mode: t.mode,
    headsign: t.headsign ?? t.stops.lastOrNull?.name ?? '',
    points: path != null && path.length >= 2 ? path : [for (final s in stops) s.position],
    stops: stops,
    realtime: t.stops.any((s) => s.realtime),
    directionId: t.directionId,
    routeColor: t.routeColor,
    routeTextColor: t.routeTextColor,
  );
}

/// A destination's usual trip with no bus on it: its stops without times,
/// along [path] (null: a straight line through them).
TripInfo usualTrip(LineInfo line, DestinationInfo d, List<LatLng>? path) => TripInfo(
      line: line.number,
      mode: line.mode,
      headsign: d.name,
      points: path != null && path.length >= 2 ? path : [for (final s in d.stops) s.position],
      stops: d.stops,
      realtime: false,
      routeColor: line.color,
      routeTextColor: line.textColor,
    );

/// The trip the line view shows for [tripId], from the best source: Tramite
/// when it covers and knows it (its stops and times, its shape), else the
/// planner (Transitous), whose id may be another timetable version's (see
/// [TripDetails.sameRun], found where [hint] says the run passes). [line]
/// is the line's number, to match the run.
Future<({TripInfo info, TramiteTrip? tramite})> lineTrip(
  String tripId, {
  required TramiteClient tramite,
  required TripDetails planner,
  required String line,
  RunHint? hint,
}) async {
  if (await _fromTramite(tripId, tramite: tramite, line: line, stopId: hint?.stopId, lenient: true) case final r?) {
    return (info: tripInfoFromTramite(r.trip, r.path), tramite: r.trip);
  }
  try {
    return (info: await planner.trip(tripId), tramite: null);
  } catch (_) {
    if (hint == null) rethrow;
    final same = await planner.sameRun(tripId, stopId: hint.stopId, at: hint.at, line: line);
    if (same == null || same == tripId) rethrow;
    return (info: await planner.trip(same), tramite: null);
  }
}

/// Planned rides as Tramite knows them, each kept [keep] after it was asked:
/// the stay-on check and the journey's map ask Tramite once for a ride (its
/// times are live, so not for long). A ride Tramite answered it doesn't
/// know is kept as unknown as long; one it couldn't answer is asked again.
class TramiteRides {
  TramiteRides(this.tramite, {this.keep = const Duration(minutes: 2), DateTime Function()? clock})
      : _clock = clock ?? DateTime.now;

  final TramiteClient tramite;
  final Duration keep;
  final DateTime Function() _clock;
  final _rides = <String, ({DateTime at, Future<({TramiteTrip trip, List<LatLng>? path})?> ride})>{};

  /// [leg]'s ride with its shape (null: none, drawn straight between the
  /// stops); null when Tramite doesn't cover or know it.
  Future<({TramiteTrip trip, List<LatLng>? path})?> of(Leg leg) {
    final id = leg.backendTripId, line = leg.routeShortName;
    if (id == null || line == null || !tramite.covers(id)) return Future.value();
    final now = _clock();
    if (_rides[id] case final kept? when now.difference(kept.at) < keep) return kept.ride;
    final ride = _fromTramite(id, tramite: tramite, line: line, stopId: leg.fromStopId).catchError((Object _) {
      _rides.remove(id); // couldn't ask: asked again next time
      return null;
    });
    _rides[id] = (at: now, ride: ride);
    return ride;
  }

  /// [leg]'s whole run, first stop to last, as the line view shows it;
  /// null when Tramite doesn't cover or know it.
  Future<TripInfo?> run(Leg leg) async => switch (await of(leg)) {
        final r? => tripInfoFromTramite(r.trip, r.path),
        null => null,
      };
}

/// The whole path of [leg]'s ride (first stop to last), from the best
/// source: Tramite when it covers and knows the trip (its shape, else
/// straight between its stops), else [planner]. Transitous answers some
/// feeds' trips (Naples, Turin, Parma, Verona, Bari, Romagna on 2026-12-04)
/// with the vehicle's whole day as one ride: its path would be that day's.
Future<List<LatLng>> ridePath(Leg leg, {required TramiteRides tramite, TripPaths? planner}) async {
  if (await tramite.run(leg) case final t?) return t.points;
  return planner?.tripPath(leg) ?? const [];
}

/// [leg]'s whole run (its stops and times, its path), from the best source
/// as [ridePath]: Tramite when it covers and knows it, else [planner]. For
/// the stay-on check: Transitous's "run" may be the vehicle's whole day.
Future<TripInfo> rideRun(Leg leg, {TramiteRides? tramite, required TripDetails planner}) async {
  if (await tramite?.run(leg) case final t?) return t;
  return planner.trip(leg.backendTripId!);
}

/// [tripId] as Tramite knows it, with its shape (null: none, drawn straight
/// between the stops); null when Tramite doesn't cover or know it (or
/// [lenient] and it can't be asked). [line] (its number) and [stopId] (a
/// stop it calls at) let Tramite match an id of another timetable version.
Future<({TramiteTrip trip, List<LatLng>? path})?> _fromTramite(
  String tripId, {
  required TramiteClient tramite,
  required String line,
  String? stopId,
  bool lenient = false,
}) async {
  final prefix = tramite.prefixOf(tripId);
  if (prefix == null) return null;
  final TramiteTrip? t;
  try {
    final single = showsTripNumber(tripId);
    t = await tramite.trip(tripId,
        lineId: single ? null : TramiteClient.lineId(prefix, line), stopId: tramite.covers(stopId) ? stopId : null);
  } on TramiteException catch (e) {
    if (e.status == 404 || lenient) return null; // not known to Tramite
    rethrow;
  } catch (_) {
    if (lenient) return null;
    rethrow;
  }
  if (t == null || t.stops.length < 2) return null;
  List<LatLng>? path;
  if (t.shapeId case final s?) {
    try {
      path = await tramite.shape(s);
    } catch (_) {
      // no path: straight between the stops
    }
  }
  return (trip: t, path: path);
}
