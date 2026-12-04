import 'package:material_3_expressive/material_3_expressive.dart';
import 'package:material_ui/material_ui.dart' hide CornerRounding, RoundedPolygon;
import 'package:maplibre_gl/maplibre_gl.dart' show LatLng;

import 'backend/backend.dart';
import 'l10n.dart';
import 'sheet_widgets.dart';

/// What the line view shows: one line, one way of it (a main destination
/// and its limitate, [selected]) with its path and stops, and the live buses
/// going that way, on the map and on the stop list. Each stop's time is
/// when the first of them gets there. A line Tramite doesn't group
/// ([byDirection]): one of its trips, and the buses going its direction.
class LineState {
  LineState(this.name, this.mode);
  final String name;
  final String mode;

  /// The line in Tramite (e.g. "it-Lazio-Rome_85",
  /// "it-Toscana-AT_5@1324"), when it has it.
  String? lineId;

  /// The line's destinations, from Tramite ([TramiteClient.line]); null
  /// until it answers, and for good on a line it doesn't group (another
  /// city, an older Tramite: see [byDirection]).
  LineInfo? info;

  /// No [info] to be had: the line goes by GTFS direction ([directions]),
  /// as before Tramite grouped lines.
  bool byDirection = false;

  /// The destinations of the way shown (ids of [info]'s, see [wayIds]).
  Set<String> selected = {};

  /// The way shown.
  LineWay? get way => info == null ? null : selectedWay(info!, selected);

  /// Where the tapped trip ([tripId]) goes, when known.
  String? destinationId;

  /// The destination whose usual trip is the stop list (or loading): the
  /// way's main one, when the tapped trip doesn't go there or there's none.
  /// Null while the tapped trip is the stop list.
  String? usualId;

  /// Tramite's view of each bus going the way shown, by trip id: when it
  /// gets to each stop (see [earliestArrivals]).
  final busTrips = <String, TramiteTrip>{};

  /// The paths of the selected destinations' usual trips, by destination.
  final paths = <String, List<LatLng>>{};

  /// The line's colours (see line_style.dart).
  LineColors get colors => lineColors(
    mode: mode,
    line: name,
    color: trip?.routeColor,
    textColor: trip?.routeTextColor,
    id: lineId ?? tripId,
  );

  /// [name] as shown (its friendly name).
  String get label => lineName(name, id: lineId ?? tripId);

  /// The trip tapped (a departure, a bus), when one was; with [trip] its
  /// route and stops, unless the way's main destination's usual trip
  /// stands in ([usualId]).
  String? tripId;
  TripInfo? trip;

  /// Tramite's view of the tapped trip, when it covers it: its times.
  TramiteTrip? live;

  /// The stops listed, with the times to show. Of a way: when the first
  /// bus gets to each one ([arrivals]); where none is coming, the tapped
  /// trip's own time (none for a usual trip). Of a trip: Tramite's time
  /// where it has a live one, else the planner's (see [stopsAtLiveTimes]).
  List<TripStop> get stops {
    final t = trip, seen = live;
    if (t == null) return const [];
    final own = seen == null || usualId != null
        ? t.stops
        : stopsAtLiveTimes(t.stops, matchTripStops(t.stops, seen), arrival: false);
    if (info == null) return own;
    final first = arrivals;
    return [
      for (var i = 0; i < own.length; i++)
        if (first[i] case final a?)
          TripStop(
            name: own[i].name,
            position: own[i].position,
            stopId: own[i].stopId,
            time: a.time,
            scheduled: own[i].scheduled,
            live: a.certainty == Certainty.moving || a.certainty == Certainty.waiting,
          )
        else
          own[i],
    ];
  }

  /// Of a way: when the first of its buses gets to each listed stop.
  List<StopArrival?> get arrivals {
    final t = trip;
    if (info == null || t == null) return const [];
    return earliestArrivals(t.stops, busTrips.values);
  }

  bool loading = true;
  String? error;

  /// GTFS direction id -> a trip id running that way (from live vehicles);
  /// only for a line going [byDirection].
  Map<int, String> directions = {};

  /// Every live bus of the line; the map shows the ones going to a
  /// [selected] destination (see [showsLineBus]).
  List<({Vehicle vehicle, String? color})> buses = const [];

  /// Where each known trip can be found again if the planner doesn't know
  /// its id (another timetable version; see TripDetails.sameRun).
  Map<String, RunHint> runHints = {};

  /// The shown trip's live arrival at each of [stops], where Tramite has
  /// one (its bus's own: see busPlaceOnTrip).
  List<DateTime?> get liveArrivals {
    final t = trip, seen = live;
    if (t == null || seen == null) return const [];
    return [for (final m in matchTripStops(t.stops, seen)) m != null && m.plausible && m.realtime ? m.arrival : null];
  }

  /// The stop each bus was last shown at, by bus and shown trip (see
  /// keepAtStop).
  final atStop = <String, int>{};
}

/// Header + stop list for the line view.
List<Widget> lineSlivers(
  BuildContext context,
  LineState s, {
  required Color color,

  /// Live buses of the line on the map; null where the city has no Tramite.
  required int? liveBuses,

  /// How sure the shown trip's live times are (see [certaintyOf]).
  required Certainty certainty,
  required VoidCallback onBack,
  required VoidCallback? onSwitchDirection,

  /// The switch button opens the destinations panel (else it toggles).
  bool switchOpensPanel = false,
  required ValueChanged<TripStop> onStopTap,

  /// The bus running the shown trip, when it's live: drawn in the stop list.
  Vehicle? bus,

  /// The line's other buses on the map (the shown direction): drawn in the
  /// stop list too, where they are along the shown trip's stops.
  List<Vehicle> others = const [],
}) {
  final cs = Theme.of(context).colorScheme;
  final tt = Theme.of(context).textTheme;
  final trip = s.trip;
  final stops = s.stops;
  final places = <BusOnList>[
    if (trip != null) ...[
      if (bus != null)
        if (busPlaceOnTrip(stops, bus, arrivals: s.liveArrivals, now: DateTime.now()) case final p?)
          if (keepAtStop(s.atStop, '${bus.id}|${s.tripId}', p) case final kept)
            (index: kept.index, atStop: kept.atStop, color: _busColor(context, certainty)),
      // Another trip's bus: placed by the stop it's at or heading to, which
      // must be on the shown trip (its sequence number is its own trip's).
      for (final v in others)
        if (v.id != bus?.id)
          if (busPlaceOnTrip(stops, v, bySequence: false) case final p?)
            if (keepAtStop(s.atStop, '${v.id}|${s.tripId}', p) case final kept)
              (
                index: kept.index,
                atStop: kept.atStop,
                color: certaintyColor(context, v.started ? Certainty.moving : Certainty.waiting),
              ),
    ],
  ];
  return [
    SliverToBoxAdapter(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 0, 16, 12),
        child: Row(
          children: [
            M3EIconButton(
              icon: const Icon(Icons.arrow_back_rounded),
              tooltip: context.l10n.back,
              variant: M3EIconButtonVariant.standard,
              onPressed: onBack,
            ),
            const SizedBox(width: 4),
            LinePill.of(line: s.label, mode: s.mode, colors: s.colors, large: true),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  if (trip != null)
                    Row(
                      children: [
                        Icon(Icons.arrow_forward_rounded, size: 18, color: cs.onSurface),
                        const SizedBox(width: 4),
                        Flexible(
                          child: Text(
                            titleCase(s.way?.main.name ?? trip.headsign),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: emphasized(context).titleMedium.copyWith(color: cs.onSurface),
                          ),
                        ),
                      ],
                    ),
                  Row(
                    children: [
                      if ((liveBuses ?? 0) > 0) ...[
                        Icon(Icons.sensors_rounded, size: 14, color: liveColor(context)),
                        const SizedBox(width: 4),
                      ],
                      Text(
                        [
                          if (liveBuses != null) context.l10n.busesLive(liveBuses),
                          if (trip != null) context.l10n.stopsCount(trip.stops.length),
                        ].join(' · '),
                        style: tt.labelMedium?.copyWith(color: cs.onSurfaceVariant),
                      ),
                    ],
                  ),
                ],
              ),
            ),
            if (onSwitchDirection != null)
              M3EIconButton(
                icon: Icon(switchOpensPanel ? Icons.alt_route_rounded : Icons.swap_horiz_rounded),
                tooltip: switchOpensPanel ? context.l10n.chooseDestinations : context.l10n.otherDirection,
                variant: M3EIconButtonVariant.tonal,
                onPressed: onSwitchDirection,
              ),
          ],
        ),
      ),
    ),
    if (s.error != null)
      SliverToBoxAdapter(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Text(s.error!, style: TextStyle(color: cs.error)),
        ),
      )
    else if (trip == null)
      SliverToBoxAdapter(child: SheetLoading(label: context.l10n.loadingLine))
    else
      SliverToBoxAdapter(
        child: _StopList(
          stops: stops,
          color: color,
          certainty: certainty,
          certainties: [for (final a in s.arrivals) a?.certainty],
          buses: places,
          // With the line's live buses known, the stops behind the last of
          // them (no bus left to come) are dimmed; else those passed by time.
          dimBefore: liveBuses == null
              ? null
              : places.map((p) => p.index).fold<int?>(null, (a, b) => a == null || b < a ? b : a) ?? 0,
          onStopTap: onStopTap,
        ),
      ),
  ];
}

/// The panel to pick the way a line view shows (its switch, with three
/// ways or more): ways busiest first, each with its limitate under it, and
/// their live buses ([buses], by destination). The way shown stands out.
/// Each change applies at once ([onChanged]: the destinations to show).
/// Tapping a way without limitate shows it and closes the panel; a way
/// with limitate is shown with all of them, and the panel stays open: each
/// limitata has a tick, to leave it out (or take it back).
Future<void> showDestinationsPanel(
  BuildContext context, {
  required LineInfo line,
  required Set<String> selected,
  required Map<String, int> buses,
  required Color color,
  required ValueChanged<Set<String>> onChanged,
}) {
  final ways = lineWays(line);
  var picked = {...selected};
  return showModalBottomSheet<void>(
    context: context,
    showDragHandle: true,
    isScrollControlled: true,
    builder: (context) => StatefulBuilder(
      builder: (context, setSheet) {
        final cs = Theme.of(context).colorScheme;
        final tt = Theme.of(context).textTheme;
        void pick(Set<String> next) {
          setSheet(() => picked = next);
          onChanged(next);
        }

        return SafeArea(
          child: ConstrainedBox(
            constraints: BoxConstraints(maxHeight: MediaQuery.sizeOf(context).height * 0.75),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(24, 0, 24, 4),
                  child: Text(
                    context.l10n.destinationsTitle,
                    style: emphasized(context).titleLarge.copyWith(color: cs.onSurface),
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(24, 0, 24, 12),
                  child: Text(
                    context.l10n.destinationsHint,
                    style: tt.bodyMedium?.copyWith(color: cs.onSurfaceVariant),
                  ),
                ),
                Flexible(
                  child: ListView(
                    shrinkWrap: true,
                    padding: const EdgeInsets.fromLTRB(12, 0, 12, 16),
                    children: [
                      for (final way in ways)
                        _WayRow(
                          way: way,
                          buses: buses,
                          color: color,
                          shown: picked.contains(way.main.id),
                          picked: picked,
                          onTap: () {
                            if (way.short.isEmpty) {
                              Navigator.of(context).pop();
                              onChanged({way.main.id});
                            } else {
                              pick(wayIds(way));
                            }
                          },
                          onShortRun: (d, on) {
                            // A limitata of another way: that way, with it.
                            final base = picked.contains(way.main.id) ? {...picked} : {way.main.id};
                            on ? base.add(d.id) : base.remove(d.id);
                            pick(base);
                          },
                        ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        );
      },
    ),
  );
}

/// One way in [showDestinationsPanel]: its main destination (no tick: tap
/// it) with its live buses and share of the line's trips, and its limitate
/// hanging under it, each with a tag and a tick. The way [shown] stands
/// out.
class _WayRow extends StatelessWidget {
  const _WayRow({
    required this.way,
    required this.buses,
    required this.color,
    required this.shown,
    required this.picked,
    required this.onTap,
    required this.onShortRun,
  });
  final LineWay way;
  final Map<String, int> buses;
  final Color color;
  final bool shown;
  final Set<String> picked;
  final VoidCallback onTap;
  final void Function(DestinationInfo, bool) onShortRun;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final tt = Theme.of(context).textTheme;
    final l = context.l10n;
    Widget facts(DestinationInfo d) {
      final n = buses[d.id] ?? 0;
      final percent = (d.share * 100).round();
      return Row(
        children: [
          if (n > 0) ...[Icon(Icons.sensors_rounded, size: 14, color: liveColor(context)), const SizedBox(width: 4)],
          Flexible(
            child: Text(
              [n > 0 ? l.busesLive(n) : l.noBusLive, if (percent > 0) l.tripsShare(percent)].join(' · '),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: tt.labelMedium?.copyWith(color: cs.onSurfaceVariant),
            ),
          ),
        ],
      );
    }

    return Padding(
      padding: const EdgeInsets.only(bottom: 4),
      child: Material(
        color: shown ? cs.secondaryContainer : Colors.transparent,
        borderRadius: BorderRadius.circular(16),
        clipBehavior: Clip.antiAlias,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            InkWell(
              onTap: onTap,
              child: Padding(
                padding: const EdgeInsets.fromLTRB(16, 10, 16, 10),
                child: Row(
                  children: [
                    Icon(
                      Icons.arrow_forward_rounded,
                      size: 20,
                      color: shown ? cs.onSecondaryContainer : cs.onSurfaceVariant,
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            titleCase(way.main.name),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: emphasized(context).bodyLarge
                                .copyWith(color: shown ? cs.onSecondaryContainer : cs.onSurface),
                          ),
                          const SizedBox(height: 2),
                          facts(way.main),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            ),
            for (final d in way.short)
              InkWell(
                onTap: () => onShortRun(d, !(shown && picked.contains(d.id))),
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(24, 0, 16, 6),
                  child: Row(
                    children: [
                      Icon(Icons.subdirectory_arrow_right_rounded, size: 18, color: cs.outline),
                      Checkbox(value: shown && picked.contains(d.id), onChanged: (on) => onShortRun(d, on ?? false)),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Row(
                              children: [
                                Flexible(
                                  child: Text(
                                    titleCase(d.name),
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: tt.bodyMedium?.copyWith(color: cs.onSurface),
                                  ),
                                ),
                                const SizedBox(width: 8),
                                Container(
                                  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                                  decoration: BoxDecoration(
                                    color: color.withValues(alpha: 0.14),
                                    borderRadius: BorderRadius.circular(8),
                                  ),
                                  child: Text(l.shortRun, style: tt.labelSmall?.copyWith(color: cs.onSurface)),
                                ),
                              ],
                            ),
                            facts(d),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

/// A bus drawn on the stop list: at stop [index] ([atStop]) or on the way
/// to it from the stop before, in [color].
typedef BusOnList = ({int index, bool atStop, Color color});

/// The trip's stops as a card list, with the buses on it: in place of the
/// dot when one is at a stop, else over the gap between the two cards it
/// runs between. The cards clip their content, so those are drawn on a
/// layer above the list, where the measured line of the stop left ends.
class _StopList extends StatefulWidget {
  const _StopList({
    required this.stops,
    required this.color,
    required this.certainty,
    required this.buses,
    required this.dimBefore,
    required this.onStopTap,
    this.certainties = const [],
  });
  final List<TripStop> stops;
  final Color color;
  final Certainty certainty;

  /// How sure each stop's time is, where it isn't [certainty] (the first
  /// bus there, see [LineState.arrivals]).
  final List<Certainty?> certainties;
  final List<BusOnList> buses;

  /// Stops before this index are dimmed; null: those passed by time.
  final int? dimBefore;
  final ValueChanged<TripStop> onStopTap;

  @override
  State<_StopList> createState() => _StopListState();
}

class _StopListState extends State<_StopList> {
  static const _gap = M3EListCardListTheme.defaultGap;
  final _stack = GlobalKey();

  /// The timeline of each stop a bus left, by stop index.
  final _lines = <int, GlobalKey>{};

  /// Centre of each gap a bus is over, in the stack, by the left stop's index.
  Map<int, Offset> _gaps = {};

  /// Stop index -> color of the bus between it and the next one.
  Map<int, Color> get _between => {
    for (final b in widget.buses.reversed)
      if (!b.atStop && b.index > 0) b.index - 1: b.color,
  };

  void _measure() {
    if (!mounted) return;
    final stack = _stack.currentContext?.findRenderObject() as RenderBox?;
    final at = <int, Offset>{};
    for (final i in _between.keys) {
      final line = _lines[i]?.currentContext?.findRenderObject() as RenderBox?;
      if (line == null || stack == null || !line.attached || !stack.attached) continue;
      at[i] = stack.globalToLocal(line.localToGlobal(line.size.bottomCenter(Offset.zero))) + const Offset(0, _gap / 2);
    }
    final same =
        at.length == _gaps.length &&
        at.entries.every((e) => _gaps[e.key] != null && (e.value - _gaps[e.key]!).distance <= 0.5);
    if (!same) setState(() => _gaps = at);
  }

  @override
  Widget build(BuildContext context) {
    final stops = widget.stops;
    final between = _between;
    // The first one listed (the shown trip's bus) wins a stop it shares.
    final atStop = <int, Color>{
      for (final b in widget.buses.reversed)
        if (b.atStop) b.index: b.color,
    };
    _lines.removeWhere((i, _) => !between.containsKey(i));
    for (final i in between.keys) {
      _lines.putIfAbsent(i, GlobalKey.new);
    }
    final now = DateTime.now().subtract(const Duration(minutes: 1));
    bool dimmed(int i) => switch (widget.dimBefore) {
      final before? => i < before,
      null => stops[i].time != null && stops[i].time!.isBefore(now),
    };
    WidgetsBinding.instance.addPostFrameCallback((_) => _measure());
    return Stack(
      key: _stack,
      clipBehavior: Clip.none,
      children: [
        M3EList(
          margin: const EdgeInsets.symmetric(horizontal: 16),
          gap: _gap,
          itemCount: stops.length,
          itemBuilder: (_, i) => _StopRow(
            stop: stops[i],
            color: widget.color,
            certainty: (i < widget.certainties.length ? widget.certainties[i] : null) ?? widget.certainty,
            first: i == 0,
            last: i == stops.length - 1,
            dimmed: dimmed(i) && !atStop.containsKey(i),
            busHere: atStop[i],
            lineKey: _lines[i],
          ),
          onTap: (i) => widget.onStopTap(stops[i]),
        ),
        for (final MapEntry(key: i, value: at) in _gaps.entries)
          if (between[i] case final c?)
            Positioned(
              left: at.dx - _BusBadge.size / 2,
              top: at.dy - _BusBadge.size / 2,
              child: IgnorePointer(child: _BusBadge(color: c)),
            ),
      ],
    );
  }
}

/// The bus badge's color: like its live times, live green on timetable.
Color _busColor(BuildContext context, Certainty c) => certaintyColor(context, c.timetable ? Certainty.moving : c);

/// One stop of the trip: time (colored by how sure it is), a line with a
/// dot, the name. Stops no bus is left to reach are [dimmed]. A bus
/// ([busHere], its color) replaces the dot when it's at the stop.
/// [lineKey] marks the timeline, to place a bus between stops (see
/// [_StopList]).
class _StopRow extends StatelessWidget {
  const _StopRow({
    required this.stop,
    required this.color,
    required this.certainty,
    required this.first,
    required this.last,
    required this.dimmed,
    this.busHere,
    this.lineKey,
  });
  final TripStop stop;
  final Color color;
  final Certainty certainty;
  final bool first;
  final bool last;
  final bool dimmed;
  final Color? busHere;
  final Key? lineKey;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final passed = stop.time != null && stop.time!.isBefore(DateTime.now().subtract(const Duration(minutes: 1)));
    final timeColor = passed ? cs.outline : (certainty.timetable ? cs.onSurface : certaintyColor(context, certainty));
    final dot = Container(
      width: first || last ? 14 : 10,
      height: first || last ? 14 : 10,
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        color: cs.surface,
        border: Border.all(color: color, width: 3),
      ),
    );
    return Opacity(
      opacity: dimmed ? 0.55 : 1,
      child: SizedBox(
        height: 48,
        child: Row(
          children: [
            const SizedBox(width: 16),
            SizedBox(
              width: 48,
              child: Text(
                stop.time == null ? '' : hm(stop.time!),
                style: emphasized(context).labelLarge.copyWith(color: timeColor),
              ),
            ),
            SizedBox(
              key: lineKey,
              width: 24,
              child: Stack(
                alignment: Alignment.center,
                children: [
                  Column(
                    children: [
                      Expanded(child: Container(width: 4, color: first ? Colors.transparent : color)),
                      Expanded(child: Container(width: 4, color: last ? Colors.transparent : color)),
                    ],
                  ),
                  if (busHere case final c?) _BusBadge(color: c) else dot,
                ],
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Text(
                titleCase(stop.name),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: (first || last ? emphasized(context).bodyLarge : Theme.of(context).textTheme.bodyLarge)
                    ?.copyWith(color: cs.onSurface),
              ),
            ),
            const SizedBox(width: 16),
          ],
        ),
      ),
    );
  }
}

/// The bus on the stop list's line: a filled circle with a bus icon,
/// colored like its live times.
class _BusBadge extends StatelessWidget {
  const _BusBadge({required this.color});
  final Color color;
  static const size = 24.0;

  @override
  Widget build(BuildContext context) {
    final fg = ThemeData.estimateBrightnessForColor(color) == Brightness.dark ? Colors.white : Colors.black;
    return Container(
      width: size,
      height: size,
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        color: color,
        border: Border.all(color: Theme.of(context).colorScheme.surface, width: 2),
      ),
      child: Icon(Icons.directions_bus_rounded, size: 14, color: fg),
    );
  }
}
