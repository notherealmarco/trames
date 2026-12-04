import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart' show kIsWeb, setEquals;
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:geolocator/geolocator.dart';
import 'package:maplibre_gl/maplibre_gl.dart';
import 'package:material_3_expressive/material_3_expressive.dart';
import 'package:material_ui/material_ui.dart' hide CornerRounding, RoundedPolygon;

import 'backend/backend.dart';
import 'backend/board_detector.dart';
import 'backend/board_log.dart';
import 'backend/config.dart';
import 'backend/live_rides.dart';
import 'backend/live_connection.dart';
import 'backend/motis.dart' show MotisClient;
import 'backend/route_search.dart';
import 'backend/tramite_rides.dart';
import 'backend/trip_variants.dart';
import 'area_buses.dart';
import 'attribution.dart';
import 'bus_cone.dart';
import 'favorites.dart';
import 'l10n.dart';
import 'line_view.dart';
import 'map_touch.dart';
import 'on_board_bar.dart';
import 'live_buses.dart';
import 'near_buses.dart';
import 'route_picker.dart';
import 'settings.dart';
import 'settings_page.dart';
import 'sheet_widgets.dart';
import 'swipe_slot.dart';

/// Free vector tiles from OpenFreeMap (OSM data, no API key).
const kMapStyleLight = 'https://tiles.openfreemap.org/styles/positron';
const kMapStyleDark = 'https://tiles.openfreemap.org/styles/fiord';

const kWalkColor = '#9E9E9E';

/// Sheet peek: drag handle + destination search bar.
const kSheetPeek = 128.0;

/// The bottom sheet's widest (M3EBottomSheetTheme.maxWidth): centred, so
/// on wider screens the map shows on both sides of it.
const kSheetMaxWidth = 640.0;

/// Room the map credit (left) and the center button (right) need beside the
/// sheet to sit in the bottom corners instead of above it.
const _kCornerSpace = 140.0;

/// Below this zoom the map shows no stops and the sheet only the search bar.
const kMinStopsZoom = 14.0;

/// A stop farther than this from you offers Directions to it.
const kStopDirectionsMeters = 150.0;

/// Room a floating button takes at the bottom of the sheet (56 + margin).
const kFabRoom = 72.0;

/// From this zoom up, stop names are drawn next to the pins.
const kStopNamesZoom = 16.0;

/// Wait this long after the map stops moving before loading its stops.
const kAreaIdleDelay = Duration(milliseconds: 600);

/// At most this many stops get their departures loaded (nearest first).
const kMaxBoardStops = 8;

/// At most this many stop pins drawn at once.
const kMaxStopPins = 80;

class HomePage extends StatefulWidget {
  const HomePage({super.key});

  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> with SingleTickerProviderStateMixin {
  /// The configured city around the map / you (null: Transitous only).
  CityConfig? city = kCities.first;
  late TransitBackend backend = createBackend(city: city);

  /// Where to start without location: the city's, else the first city's.
  Place get _fallback => (city ?? kCities.first).fallbackCenter;
  final sheet = M3EBottomSheetController();

  /// The sheet's height, followed frame by frame while it moves (the
  /// controller only says when it settles), for what sits right above it.
  final _sheetTop = ValueNotifier<double>(0);

  /// The sheet's scroll view, to tell how much of it is below the screen.
  final _sheetScrollKey = GlobalKey();
  late final Ticker _sheetTicker = createTicker(_onSheetTick);
  var _sheetStill = 0;
  var _sheetTouched = false;

  /// Asking "are you on the 341?" when you seem to ride a bus.
  final _boardDetector = BoardDetector();
  ({String id, Vehicle vehicle})? _boardQuestion;

  /// The bus whose ride is loading to board you (see [_startBoarding]).
  ({String id, Vehicle vehicle})? _boarding;

  /// Runs (backend trip ids) you got off: not offered again.
  final _leftRuns = <String>{};
  StreamSubscription<Position>? _positions;
  final toSearch = M3ESearchController();
  final fromSearch = M3ESearchController();
  MapLibreMapController? map;
  bool styleReady = false;
  bool locationGranted = false;
  M3EBottomSheetValue sheetValue = M3EBottomSheetValue.collapsed;

  LatLng? here;
  // Named in didChangeDependencies, once the locale is known.
  Place from = Place(name: '', position: kCities.first.fallbackCenter.position, isMyLocation: true);

  /// No location and no origin chosen: journeys wait for the user to pick
  /// one (the "From" field asks, see [RoutePicker.fromMissing]).
  Place get _noOrigin => Place(name: '', position: _fallback.position);
  bool get _originMissing => from.name.isEmpty && !from.isMyLocation && from.onBoard == null;

  /// Still waiting for the first fix (or for the location to fail).
  bool get _awaitingLocation => from.isMyLocation && here == null && from.onBoard == null;
  Place? to;
  DateTime? planTime;
  bool planArriveBy = false;

  // Departures for the visible map area (idle state).
  List<BoardRow> nearby = [];

  /// Tramite's view of the journeys' rides, by raw trip id: each one's
  /// whole trip (how sure it is, its bus, its times at every stop). Only
  /// for rides Tramite covers; kept in step with the shown journeys by
  /// [_syncLegTopics].
  final Map<String, TramiteTrip> _legTrips = {};
  late final LiveTopics _legTopics = LiveTopics(live);

  /// The bus you're on, followed through Tramite while on board: where it
  /// really is and its times, for planning from it (see [OnBoardTrip]).
  LiveSubscription? _rideSub;
  String? _rideTopic;
  TramiteTrip? _rideTrip;
  Completer<void>? _rideKnown;

  /// Tramite's view of [ride] now (waiting a little for the first answer);
  /// null when Tramite doesn't cover it or doesn't answer.
  Future<TramiteTrip?> _rideLive(OnBoardRide ride) async {
    final id = ride.liveTripId ?? ride.backendTripId;
    if (!tramite.covers(id)) {
      _leaveRide();
      return null;
    }
    final topic = TramiteClient.tripTopic(id);
    if (_rideTopic != topic) {
      _leaveRide();
      _rideTopic = topic;
      final known = _rideKnown = Completer<void>();
      _rideSub = live.subscribe(topic, (data) {
        if (_rideTopic != topic) return;
        _rideTrip = TramiteClient.parseTrip(data);
        if (!known.isCompleted) known.complete();
      });
    }
    await _rideKnown!.future.timeout(const Duration(seconds: 4), onTimeout: () {});
    return _rideTopic == topic ? _rideTrip : null;
  }

  void _leaveRide() {
    _rideSub?.cancel();
    _rideSub = null;
    _rideTopic = null;
    _rideTrip = null;
  }

  /// What Tramite says about a ride of a journey: its times, or that it's gone.
  /// Trips followed at once for the journeys (a Tramite stream takes 200
  /// topics: with the stretch boards, the bus you're on and the buses
  /// around you, they stay within it).
  static const _maxLegTopics = 150;

  LiveRide? _liveOf(Leg ride) => liveRideFor(ride, _legTrips[ride.tripId]);

  /// Board rows from Transitous (stops Tramite doesn't cover), and from
  /// Tramite by stop id (pushed), to rebuild [nearby].
  List<BoardRow> _transitousRows = [];
  final Map<String, List<BoardRow>> _tramiteRows = {};

  /// Per followed stop, the timetable times its board left out as stand-ins
  /// for a live bus (see [TramiteClient.parseBoard]).
  final Map<String, Set<String>> _boardHidden = {};
  late final LiveTopics _boardTopics = LiveTopics(live);

  /// The open line's buses.
  late final LiveTopics _lineTopics = LiveTopics(live);

  /// The trip shown in the line view, for its times at each stop.
  late final LiveTopics _lineTripTopics = LiveTopics(live);

  /// The trips of the buses going the open line's way (see
  /// [_followWayBuses]).
  late final LiveTopics _lineBusTopics = LiveTopics(live);

  /// Follows the line view's trip [id] through Tramite, when it covers it:
  /// the stop list shows Tramite's times. An id the planner gave (a tapped
  /// departure) is found by its line and the stop it was seen at.
  void _followLineTrip(LineState state, String id) {
    final prefix = tramite.prefixOf(id);
    if (prefix == null) {
      _lineTripTopics.clear();
      return;
    }
    final hint = state.runHints[id]?.stopId;
    // A ride shown by its number ("REG 21087") is its line view's only one:
    // its vehicle is the one on the map, and its name is no line to match.
    final single = showsTripNumber(id);
    _lineTripTopics.sync({
      TramiteClient.tripTopic(
        id,
        lineId: single ? null : TramiteClient.lineId(prefix, state.name),
        stopId: tramite.covers(hint) ? hint : null,
      ): (data) {
        if (!mounted || line != state || state.tripId != id) return;
        final live = TramiteClient.parseTrip(data);
        setState(() => state.live = live);
        if (single) {
          state.buses = [if (live?.bus case final b?) (vehicle: b, color: null)];
          _showLineBuses();
        }
      },
    });
  }

  /// How sure a ride's time is: what Tramite says for rides it covers;
  /// otherwise live (counted as on its way: no way to tell) or timetable.
  Certainty _certainty(bool realtime, String? tripId) =>
      (tripId == null ? null : _legTrips[tripId])?.certainty ?? certaintyOf(realtime: realtime, tripId: tripId);

  /// How sure a ride's bus is, for choosing among buses: live (on its way
  /// or waiting to leave; the metro counts as live), estimated, timetable.
  int _sureness(Leg l) => switch (l.mode == 'SUBWAY' ? Certainty.moving : _certainty(l.realtime, l.tripId)) {
    Certainty.moving || Certainty.waiting => 2,
    Certainty.estimated || Certainty.returning => 1,
    Certainty.scheduled || Certainty.noBus => 0,
  };

  Certainty _depCertainty(Departure d) => d.certainty ?? _certainty(d.realtime, d.tripId);

  /// Follows, through Tramite, the rides of the shown journeys (the
  /// selected one, else the whole list), and applies what is known of them.
  void _syncLegTopics() {
    _followLegs();
    _applyLegRows();
  }

  /// One topic per trip ridden in the shown journeys: the selected
  /// journey's, else the planner's and (a late bus can swap in another one)
  /// those of the journeys as listed. Rides Tramite doesn't cover keep
  /// Transitous's data.
  void _followLegs() {
    final rides =
        selected?.transitLegs.toList() ??
        [
          for (final it in _routeItineraries) ...it.transitLegs,
          for (final g in routes)
            for (final it in g.options) ...it.transitLegs,
        ];
    // And the buses each ride could swap to: an earlier one the planner
    // counts as left may still be caught, a later one is the fallback when
    // a connection breaks. After the rides themselves, as many as the
    // stream has room for.
    final legs = [
      ...rides,
      for (final it in selected == null ? _journeys : [selected!.base ?? selected!])
        for (final l in it.transitLegs)
          for (final a in l.alternatives) a.ride,
    ];
    final wanted = <String, void Function(Object?)>{};
    final trips = <String>{};
    for (final l in legs) {
      final stop = l.fromStopId, trip = l.backendTripId, raw = l.tripId, prefix = tramite.prefixOf(l.backendTripId);
      if (trip == null || raw == null || prefix == null || trips.contains(raw)) continue;
      if (trips.length >= _maxLegTopics) break;
      trips.add(raw);
      final line = l.routeShortName;
      // The line and a stop of the ride: to find the run when the planner's
      // trip id is from another timetable version.
      final topic = TramiteClient.tripTopic(
        trip,
        lineId: line == null || showsTripNumber(trip) ? null : TramiteClient.lineId(prefix, line),
        stopId: tramite.covers(stop) ? stop : null,
      );
      wanted[topic] = (data) {
        if (!mounted) return;
        final t = TramiteClient.parseTrip(data);
        setState(() {
          if (t == null) {
            _legTrips.remove(raw);
          } else {
            _legTrips[raw] = t;
          }
          _applyLegRows();
        });
      };
    }
    // A trip already followed keeps its topic, whichever ride asked first.
    final known = {for (final t in _legTopics.topics) t.split(',').first: t};
    _legTopics.sync({
      for (final MapEntry(key: topic, value: onData) in wanted.entries)
        if (known[topic.split(',').first] case final same? when !wanted.containsKey(same))
          same: onData
        else
          topic: onData,
    });
    _legTrips.removeWhere((trip, _) => !trips.contains(trip));
  }

  /// New ride data: the journeys take Tramite's times (re-planned around
  /// them), the selected journey's buses go onto the map.
  void _applyLegRows() {
    final v = variants;
    if (selected == null || v == null) {
      if (to != null) {
        routes = _buildRoutes();
        _followLegs(); // a bus swapped in is followed too
      }
      return;
    }
    // The open journey moves with its buses, keeping the rides chosen: a
    // ride you swiped to is never changed for you (it says when it's gone).
    final now = applyLiveTimes(
      v.current,
      _liveOf,
      walks: walkCache,
      policy: appSettings.walkPolicy,
      when: _planWhen,
      pinned: _pinnedSlots,
    );
    if (!identical(now, v.current)) {
      // The swipe shows the rides the journey has (by trip, not position).
      variants = variantsFor(now, walks: walkCache, policy: appSettings.walkPolicy, when: _planWhen);
      final swapped = !_sameRides(now, selected!);
      selected = now;
      if (swapped) {
        _followLegs();
        _loadTripPaths(now);
      }
      _drawSelected(fit: false);
    }
    final it = selected!;
    // The bus you're on has moved: its ride starts where it is now.
    if (identical(now, v.current) && it.transitLegs.any((l) => l.onBoard)) _drawSelected(fit: false);
    tracker.show({
      for (final l in it.transitLegs)
        if (_legTrips[l.tripId]?.bus case final bus?) l.tripId!: (vehicle: bus, color: l.colors.color),
    });
    _drawApproach();
  }

  /// [nearby] from the fetched rows: one stop lists every bus, nearby one
  /// row per line + direction (from whichever stop has it soonest).
  List<BoardRow> _buildNearby() {
    final rows = [..._transitousRows, for (final r in _tramiteRows.values) ...r];
    if (filterStop != null) return boardPerDeparture(rows);
    final best = <String, BoardRow>{};
    for (final r in rows) {
      final k = '${r.line}|${r.headsign}';
      if (!best.containsKey(k) || r.next.first.time.isBefore(best[k]!.next.first.time)) best[k] = r;
    }
    return best.values.toList()..sort((a, b) => a.next.first.time.compareTo(b.next.first.time));
  }

  List<Stop> nearbyStops = [];
  final Map<String, Stop> stopById = {};
  bool nearbyLoading = true;

  /// The map was moved away from you: "Departures in this area".
  bool areaMode = false;

  /// Zoomed out past [kMinStopsZoom]: no stops, no departures.
  bool zoomedOut = false;

  /// Tapped stop: departures from this stop only.
  Stop? filterStop;

  /// How to bring back each view the one on screen was opened from, last
  /// on top (see [_leaving], [_goBack]).
  final List<VoidCallback> _backStack = [];

  /// The stop view's floating Directions: icon only while scrolling down
  /// the departures, label back on scrolling up or at the top.
  final _directionsFab = M3EExtendedFabController();
  bool _restoring = false;
  Timer? idleDebounce;

  /// Line view (a line's route, stops and live buses), when open.
  LineState? line;
  int _areaSeq = 0;

  // Routes.
  /// Walking routes fetched so far, shared by the route search and the trip view.
  /// Favourite stops and destinations (on the device).
  final favorites = FavoritesStore()..load();
  late final WalkCache? walkCache = backend.walks == null ? null : WalkCache(backend.walks!);

  /// Searches with the user's walking and change preferences (settings).
  RouteSearch get routeSearch => RouteSearch(
    backend.planner,
    walks: walkCache,
    policy: appSettings.walkPolicy,
    rank: appSettings.rankPolicy,
    stayOn: appSettings.routePreference.stayOn,
    trips: backend.trips,
    tramite: tramiteRides,
  );
  List<RouteGroup> routes = [];

  /// The planner's itineraries behind [routes], before estimates (purple
  /// rides) are applied, to re-plan them when new estimates arrive.
  List<Itinerary> _routeItineraries = [];

  /// [_routeItineraries] with every bus their rides can take: the other
  /// journeys' and those only Tramite has ([_tramiteRides], see
  /// withAllRides), without the timetable-only buses that won't come
  /// (withoutGhosts). The list and an opened journey both work on these, so
  /// what opens is what the list shows. Made again when the journeys or
  /// the stretch boards change.
  List<Itinerary> get _journeys {
    final (planned, rides, journeys) = _journeysOf;
    if (identical(planned, _routeItineraries) && identical(rides, _tramiteRides)) return journeys;
    final all = [
      for (final it in _routeItineraries)
        withAllRides(it, _routeItineraries, extraOf: (more) => tramiteRidesOf(more, _tramiteRides)),
    ];
    final ghosts = ghostRides(all, _isLive);
    final made = [
      for (final it in all)
        withoutGhosts(it, ghosts, walks: walkCache, policy: appSettings.walkPolicy, when: _planWhen),
    ];
    _journeysOf = (_routeItineraries, _tramiteRides, made);
    return made;
  }

  /// How sure each bus of the stretch boards is, by trip (Tramite's view:
  /// those Transitous gave too).
  Map<String, Certainty> _boardCertainty = const {};

  /// Whether [ride] is live, estimated or predicted (green, yellow, purple),
  /// not timetable only (grey). The metro counts as live.
  bool _isLive(Leg ride) =>
      ride.mode == 'SUBWAY' ||
      switch (_boardCertainty[ride.tripId] ?? _certainty(ride.realtime, ride.tripId)) {
        Certainty.scheduled || Certainty.noBus => false,
        _ => true,
      };

  (List<Itinerary>, Map<String, List<Leg>>, List<Itinerary>) _journeysOf = (const [], const {}, const []);

  /// Every bus of the listed journeys' stretches from Tramite, by stretch
  /// ([StretchQuery.key], see stretchRides): followed as soon as the list
  /// comes ([_followStretches]), so a journey opens with them in its swipe
  /// and a row's pill names them.
  Map<String, List<Leg>> _tramiteRides = const {};
  late final LiveTopics _stretchTopics = LiveTopics(live);

  /// The buses of [_tramiteRides] the open journey took, by stretch: those
  /// there when it opened, and once each stretch that came after. Its dots
  /// don't change under you as the boards do.
  Map<String, List<Leg>> _openedRides = const {};

  /// [routes] from [_routeItineraries] at Tramite's times ([_liveOf]): rides
  /// moved and connections re-planned, then grouped and ranked again.
  /// Journeys whose first bus has gone by take the next one; rows where
  /// no journey makes its connections go last.
  List<RouteGroup> _buildRoutes() {
    final groups = routeSearch.group(
      // Each journey at its live times: on an earlier bus when that pays.
      liveJourneys(
        _journeys,
        _liveOf,
        walks: walkCache,
        policy: appSettings.walkPolicy,
        when: _planWhen,
        sureness: _sureness,
      ),
      when: _planWhen,
      sureness: _sureness,
    );
    return [...groups.where((g) => !g.best.missedConnection), ...groups.where((g) => g.best.missedConnection)];
  }

  static bool _sameRides(Itinerary a, Itinerary b) =>
      a.transitLegs.map((l) => l.tripId).join(',') == b.transitLegs.map((l) => l.tripId).join(',');
  Itinerary? selected;

  /// Swappable rides of the selected trip; [selected] is its current composition.
  TripVariants? variants;

  /// Full vehicle paths of the selected trip's rides, by GTFS trip id.
  final Map<String, List<LatLng>> tripPaths = {};

  /// Rides whose path is being fetched (asked once at a time).
  final _loadingPaths = <String>{};
  bool planning = false;
  String? error;

  Timer? refreshTimer;
  Timer? clock;

  /// Buses of the selected journey or the open line, on the map.
  late final LiveBusTracker tracker = LiveBusTracker(
    onFrame: (g) => _drawBuses('buses', g),
    pathOf: _busPath,
    stopPosition: (id) => _stopPositions[id],
  );

  /// Every bus around you, whatever the map shows, to notice which one you
  /// board ([_checkBoarding]).
  late final NearBuses _nearBuses = NearBuses(
    subscribe: (topic, onData) => live.subscribe(topic, onData).cancel,
    covered: () => live.client.prefixes.isNotEmpty,
  );

  /// Every bus around the map while browsing (no journey or line open).
  late final AreaBuses areaBuses = AreaBuses(
    connection: live,
    tracker: LiveBusTracker(onFrame: (g) => _drawBuses('area-buses', g), stopPosition: (id) => _stopPositions[id]),
  );

  /// Every stop seen on the map so far, by id: where buses are heading.
  final Map<String, LatLng> _stopPositions = {};

  Future<void> _drawBuses(String source, Map<String, dynamic> g) async {
    final m = map;
    if (m == null || !styleReady) return;
    await m.setGeoJsonSource(source, g);
    if (source == 'area-buses') _checkCones();
  }

  /// Browsed buses showing their badge (the rest are dots), as the map
  /// last placed them; null until known (every cone shown).
  Set<String>? _badged;
  bool _conesChecking = false, _conesCheckAgain = false;

  /// Cones only on buses showing their badge. The map decides alone which
  /// badges fit (see the area-buses-badge layer), so after it redraws or
  /// moves we ask it which are on screen. One check at a time, and none
  /// sooner than the map settles its placement: a cone can be a moment
  /// late to follow a bus turning into a dot or back.
  Future<void> _checkCones() async {
    if (_conesChecking) {
      _conesCheckAgain = true;
      return;
    }
    _conesChecking = true;
    try {
      do {
        _conesCheckAgain = false;
        await Future<void>.delayed(const Duration(milliseconds: 200));
        final m = map;
        if (m == null || !styleReady || !mounted) return;
        // Whole map (generous: the rect may be in physical pixels).
        final size = MediaQuery.sizeOf(context) * 4;
        final hits = await m.queryRenderedFeaturesInRect(Offset.zero & size, ['area-buses-badge'], null);
        final ids = <String>{
          for (final f in hits)
            if ((f as Map)['properties']?['id'] ?? f['id'] case final Object id) '$id',
        };
        if (setEquals(ids, _badged)) continue;
        _badged = ids;
        await m.setLayerFilter('area-buses-cone', [
          'all',
          ['has', 'heading'],
          if (ids.isEmpty)
            [
              '==',
              ['get', 'id'],
              '',
            ]
          else
            [
              'match',
              ['get', 'id'],
              ids.toList(),
              true,
              false,
            ],
        ]);
      } while (_conesCheckAgain);
    } catch (_) {
      // try again on the next redraw
    } finally {
      _conesChecking = false;
    }
  }

  /// The path a bus of the open line or the selected journey drives along:
  /// the shown trip's (the line view shows one direction's buses), or the
  /// ride's whole path.
  List<LatLng>? _busPath(String key, Vehicle v) => line != null ? line!.trip?.points : tripPaths[key];

  /// The live stream is closed while the app is in the background.
  late final AppLifecycleListener _lifecycle = AppLifecycleListener(
    onHide: () {
      if (BoardLog.enabled) BoardLog.write('hide', {});
      live.pause();
    },
    onShow: () {
      if (BoardLog.enabled) BoardLog.write('show', {});
      live.resume();
      _updateAreaBuses();
    },
  );

  /// Leaving the browsing view (journeys or a line open): no more area
  /// buses or stop boards followed.
  void _leaveBrowsing() {
    areaBuses.hide();
    _followNear();
    _boardTopics.clear();
    _tramiteRows.clear();
    _boardHidden.clear();
  }

  /// Shows the buses around the visible map when browsing, hides them when
  /// a route or a line is open (those show their own buses).
  Future<void> _updateAreaBuses() async {
    final m = map;
    if (m == null || !styleReady) return;
    if (to != null || line != null || selected != null) {
      areaBuses.hide();
      _followNear();
      return;
    }
    try {
      final view = await m.getVisibleRegion();
      if (!mounted || to != null || line != null) return;
      areaBuses.show(view, m.cameraPosition?.zoom ?? 15);
      _followNear();
    } catch (_) {}
  }

  /// Follows the buses around you for [_checkBoarding], unless the map's
  /// area already brings them all; none on board (nothing to notice).
  void _followNear() {
    final p = here;
    if (p == null || from.onBoard != null) return _nearBuses.stop();
    _nearBuses.follow(p, mapArea: areaBuses.area);
  }

  /// The "My location" origin at [p], named in the current language.
  Place _myLocation(LatLng p) => Place(name: context.l10n.myLocation, position: p, isMyLocation: true);

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // Name "My location" in the current language (also after a change).
    if (from.isMyLocation && from.name != context.l10n.myLocation) {
      final shown = fromSearch.text.isEmpty || fromSearch.text == from.name;
      from = _myLocation(from.position);
      if (shown) fromSearch.text = from.name;
    }
  }

  @override
  void initState() {
    super.initState();
    _lifecycle;
    _mapTouches = MapTouches(onLongPress: _onWebLongPress);
    if (BoardLog.enabled) BoardLog.open();
    sheet.addListener(_followSheet);
    appSettings.addListener(_onSettingsChanged);
    // What Tramite covers decides, per stop and ride, where live data comes
    // from; until it answers, Transitous.
    tramite.loadCoverage().then((_) {
      if (!mounted) return;
      _refreshArea(silent: true);
      _followNear();
    });
    _initLocation();
    // Nearby boards every 30 s while idle; routes every 60 s while listing.
    refreshTimer = Timer.periodic(const Duration(seconds: 30), (t) {
      tramite.loadCoverage(); // no-op once known; retries while unreachable
      if (_expirePlanTime() && to != null && selected == null && !planning) {
        _plan(silent: true);
        return;
      }
      if (line != null) {
        // the line's buses are pushed
      } else if (to == null) {
        _refreshArea(silent: true);
      } else if (selected == null && !planning && t.tick.isEven) {
        _plan(silent: true);
      }
    });
    clock = Timer.periodic(const Duration(seconds: 15), (_) {
      if (!mounted) return;
      _checkBoarding(); // buses move even when you don't get a new fix
      setState(() {});
    });
  }

  @override
  void dispose() {
    _mapTouches.dispose();
    _directionsFab.dispose();
    refreshTimer?.cancel();
    clock?.cancel();
    _positions?.cancel();
    sheet.removeListener(_followSheet);
    appSettings.removeListener(_onSettingsChanged);
    _sheetTicker.dispose();
    _sheetTop.dispose();
    idleDebounce?.cancel();
    _lifecycle.dispose();
    _leaveBrowsing();
    _legTopics.clear();
    _stretchTopics.clear();
    _leaveRide();
    _lineTopics.clear();
    _lineTripTopics.clear();
    toSearch.dispose();
    fromSearch.dispose();
    favorites.dispose();
    sheet.dispose();
    super.dispose();
  }

  Future<void> _initLocation() async {
    try {
      if (await Geolocator.isLocationServiceEnabled()) {
        var p = await Geolocator.checkPermission();
        if (p == LocationPermission.denied) p = await Geolocator.requestPermission();
        if (p != LocationPermission.denied && p != LocationPermission.deniedForever) {
          setState(() => locationGranted = true);
          final pos = await Geolocator.getCurrentPosition(
            locationSettings: const LocationSettings(timeLimit: Duration(seconds: 10)),
          );
          here = LatLng(pos.latitude, pos.longitude);
          _showWebPuck(pos);
          _switchCityFor(here!);
          from = _myLocation(here!);
          map?.animateCamera(CameraUpdate.newLatLngZoom(here!, 15.5));
          _followNear();
          _followLocation();
        }
      }
    } catch (_) {
      // No location: the user picks the origin (see [_originMissing]).
    }
    if (!mounted) return;
    if (here == null && from.isMyLocation) {
      setState(() => from = _noOrigin);
      fromSearch.text = '';
    }
    // A destination picked while waiting for the fix: plan (or ask) now.
    if (to != null) _plan();
    _refreshArea();
  }

  Position? _lastFix;

  /// On web the map draws our own fixes (see [MapLibreMap.locationSource]).
  void _showWebPuck(Position pos) {
    if (!kIsWeb) return;
    _lastFix = pos;
    map?.updateManualLocation(
      ManualLocationUpdate(
        target: LatLng(pos.latitude, pos.longitude),
        horizontalAccuracy: pos.accuracy,
        timestamp: pos.timestamp,
      ),
    );
  }

  /// Keeps [here] current (and "My location" with it), for the center
  /// button and to notice you riding a bus.
  void _followLocation() {
    _positions ??= Geolocator.getPositionStream(locationSettings: const LocationSettings(distanceFilter: 10))
        .listen((pos) {
          if (!mounted) return;
          setState(() {
            here = LatLng(pos.latitude, pos.longitude);
            if (from.isMyLocation) from = _myLocation(here!);
          });
          _showWebPuck(pos);
          if (BoardLog.enabled) {
            BoardLog.write('pos', {
              'p': [pos.latitude, pos.longitude],
              'acc': pos.accuracy,
              'speed': pos.speed,
              'time': pos.timestamp.toUtc().toIso8601String(),
            });
          }
          _boardDetector.addPosition(
            LatLng(pos.latitude, pos.longitude),
            pos.timestamp,
            accuracy: pos.accuracy,
            speed: pos.speed,
          );
          _followNear();
          _checkBoarding();
          appSettings.observeWalking(
            WalkFix(
              position: LatLng(pos.latitude, pos.longitude),
              time: pos.timestamp,
              accuracy: pos.accuracy,
              // Android/iOS report 0 (or less) when they don't know the speed.
              speed: pos.speed > 0 ? pos.speed : null,
            ),
            riding: from.onBoard != null,
          );
        }, onError: (Object _) {});
  }

  /// You seem to ride a bus: ask whether you're on it, or board you when
  /// the detector is sure (see [BoardDetector]). Not while on board or
  /// while a ride is loading.
  void _checkBoarding() {
    if (here == null || from.onBoard != null || _boarding != null) {
      if (BoardLog.enabled) {
        BoardLog.write('skip', {'here': here != null, 'onBoard': from.onBoard != null, 'loading': _boarding != null});
      }
      return;
    }
    // Every bus around you, whatever the map shows, by vehicle id (one bus
    // may be both near you and the journey's); where the map draws it, if
    // it does.
    final all = <String, ({Vehicle vehicle, LatLng drawn})>{
      for (final v in _nearBuses.buses.values) v.id: (vehicle: v, drawn: v.position),
      for (final b in [...areaBuses.tracker.buses.values, ...tracker.buses.values])
        b.vehicle.id: (vehicle: b.vehicle, drawn: b.drawn),
    }..removeWhere((_, b) => _leftRuns.contains(b.vehicle.backendTripId)); // got off: not offered again
    final it = selected;
    final legTrips = {
      if (it != null)
        for (final l in it.transitLegs) ?l.tripId,
    };
    final guess = _boardDetector.update(
      {
        for (final MapEntry(:key, value: b) in all.entries)
          key: (fix: b.vehicle.fix, fixTime: b.vehicle.timestamp, drawn: b.drawn),
      },
      DateTime.now(),
      journey: {
        for (final MapEntry(:key, value: b) in tracker.buses.entries)
          if (legTrips.contains(key)) b.vehicle.id,
      },
    );
    if (BoardLog.enabled) _logCheck(all, guess);
    final v = guess == null ? null : all[guess.id]?.vehicle;
    if (v == null || v.routeShortName == null || v.backendTripId == null) return;
    if (guess!.sure) {
      _startBoarding((id: guess.id, vehicle: v));
    } else if (_boardQuestion == null) {
      HapticFeedback.mediumImpact();
      setState(() => _boardQuestion = (id: guess.id, vehicle: v));
    }
  }

  /// Test builds (BoardLog): what the detector was given, and what the
  /// screen showed (area buses are hidden while a route or line is open).
  void _logCheck(Map<String, ({Vehicle vehicle, LatLng drawn})> all, BoardGuess? guess) {
    final p = here!;
    BoardLog.write('check', {
      'here': [p.latitude, p.longitude],
      'to': to != null,
      'line': line != null,
      'selected': selected != null,
      'zoom': map?.cameraPosition?.zoom,
      'area': areaBuses.tracker.buses.length,
      'shown': tracker.buses.length,
      'nearYou': _nearBuses.buses.length,
      'guess': guess?.id,
      'sure': guess?.sure,
      'asking': _boardQuestion?.id,
      'near': [
        for (final MapEntry(:key, value: b) in all.entries)
          if (distanceMeters(p, b.drawn) <= 1500)
            {
              'bus': key,
              'id': b.vehicle.id,
              'line': b.vehicle.routeShortName,
              'trip': b.vehicle.tripId,
              'fix': [b.vehicle.fix.latitude, b.vehicle.fix.longitude],
              'fixTime': b.vehicle.timestamp.toUtc().toIso8601String(),
              'drawn': [b.drawn.latitude, b.drawn.longitude],
              'estimated': b.vehicle.gpsPosition != null,
              'm': distanceMeters(p, b.drawn).round(),
            },
      ],
    });
  }

  void _answerBoarding(bool yes) {
    final q = _boardQuestion;
    if (q == null) return;
    if (BoardLog.enabled) BoardLog.write('answer', {'bus': q.id, 'yes': yes});
    if (yes) {
      _startBoarding(q);
    } else {
      setState(() => _boardQuestion = null);
      _boardDetector.dismiss(q.id, DateTime.now());
      _checkBoarding(); // the next most likely bus, if any
    }
  }

  /// Boards [b] ([_board]); meanwhile the bar says the ride is loading and
  /// can be cancelled, and nothing else is asked.
  void _startBoarding(({String id, Vehicle vehicle}) b) {
    if (BoardLog.enabled) BoardLog.write('boarding', {'bus': b.id, 'asked': _boardQuestion?.id});
    setState(() {
      _boardQuestion = null;
      _boarding = b;
    });
    _board(b);
  }

  /// "Cancel" while the ride loads: as a "no" to that bus.
  void _cancelBoarding() {
    final b = _boarding;
    if (b == null) return;
    if (BoardLog.enabled) BoardLog.write('cancel', {'bus': b.id});
    setState(() => _boarding = null);
    _boardDetector.dismiss(b.id, DateTime.now());
    _checkBoarding();
  }

  /// Preferences or servers changed: the routes shown were made with the
  /// old ones.
  void _onSettingsChanged() {
    if (!mounted) return;
    if (to != null && selected == null) {
      _plan(silent: true);
    } else {
      _refreshArea(silent: true);
    }
  }

  void _openSettings() {
    HapticFeedback.selectionClick();
    Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => const SettingsPage()));
  }

  /// Follows the sheet's height until it has stopped moving.
  void _followSheet() {
    _sheetStill = 0;
    if (!_sheetTicker.isActive) _sheetTicker.start();
  }

  /// How much of the sheet's scroll view is below the bottom of the screen
  /// (as last laid out): the sheet slides down rather than shrinking.
  double _sheetBelowScreen() {
    final box = _sheetScrollKey.currentContext?.findRenderObject();
    if (box is! RenderBox || !box.hasSize || !box.attached) return 0;
    final bottom = box.localToGlobal(Offset(0, box.size.height)).dy;
    return math.max(0, bottom - MediaQuery.sizeOf(context).height);
  }

  void _onSheetTick(Duration _) {
    final e = sheet.extent;
    if ((e - _sheetTop.value).abs() > 0.5) {
      _sheetTop.value = e;
      _sheetStill = 0;
    } else if (!_sheetTouched && ++_sheetStill > 10) {
      _sheetTicker.stop();
    }
  }

  /// The map is centred on you (nothing for the center button to do).
  bool get _centeredOnMe {
    final p = here, c = map?.cameraPosition?.target;
    return p == null || (c != null && distanceMeters(p, c) < 40);
  }

  // ---------- data ----------

  /// Map stopped moving: after [kAreaIdleDelay] load what's in view.
  void _onCameraIdle() {
    setState(() {}); // the center button shows only when away from you
    _checkCones();
    _updateAreaBuses();
    if (to != null || line != null) return; // the area list isn't shown
    idleDebounce?.cancel();
    idleDebounce = Timer(kAreaIdleDelay, _refreshArea);
  }

  /// Loads stops in the visible map area (pins) and departures from the
  /// nearest of them, or from [filterStop] only when one is selected.
  Future<void> _refreshArea({bool silent = false}) async {
    _updateAreaBuses();
    final m = map;
    if (m == null || !styleReady || to != null || line != null) return;
    final seq = ++_areaSeq;
    final camera = m.cameraPosition;
    final zoom = camera?.zoom ?? 15;

    final far = zoom < kMinStopsZoom;
    if (far && filterStop == null) {
      // Only the search bar is left: drop the sheet to its lowest height
      // (dragging is disabled while in this state, see build()).
      if (!zoomedOut) sheet.animateTo(M3EBottomSheetValue.preview);
      _boardTopics.clear();
      setState(() {
        zoomedOut = true;
        nearbyStops = [];
        nearby = [];
        _tramiteRows.clear();
        _boardHidden.clear();
        _transitousRows = [];
        nearbyLoading = false;
      });
      _drawNearbyStops();
      return;
    }

    final center = camera?.target ?? here ?? _fallback.position;
    _switchCityFor(center);
    final home = here ?? _fallback.position;
    if (zoomedOut) sheet.animateTo(M3EBottomSheetValue.collapsed); // content is back
    setState(() {
      zoomedOut = false;
      // "near you" while the view is still around your position.
      areaMode = distanceMeters(center, home) > 250;
      if (!silent) nearbyLoading = true;
    });

    try {
      final area = await _visibleArea(m);
      final reference = areaMode ? center : home;
      // Zoomed out on a stop: just its departures, no pins for the area.
      final stops = far ? <Stop>[] : await backend.stops.stopsInArea(area, from: reference);
      if (seq != _areaSeq || !mounted) return;
      final pins = stops.take(kMaxStopPins).toList();
      final boardStops = filterStop != null ? [filterStop!] : pins.take(kMaxBoardStops).toList();
      // Stops Tramite covers are followed there (pushed, all colours); the
      // rest are asked to Transitous on each refresh. A station mixes
      // operators: its departures from stops Tramite covers come from
      // Tramite too, listed under the station.
      final followed = <String, Stop>{}; // Tramite stop id -> stop its rows show under
      final asked = <Stop>[];
      for (final s in boardStops) {
        if (!s.station && tramite.covers(s.id)) {
          followed[s.id] = s;
        } else {
          asked.add(s);
        }
      }
      final boards = await Future.wait(asked.map((s) => backend.stops.board(s).catchError((_) => <BoardRow>[])));
      if (seq != _areaSeq || !mounted) return;
      final rows = <BoardRow>[];
      for (final (i, s) in asked.indexed) {
        for (final r in boards[i]) {
          final next = <Departure>[];
          for (final d in r.next) {
            final id = d.stopId;
            if (s.station && id != null && tramite.covers(id)) {
              followed[id] = s;
            } else {
              next.add(d);
            }
          }
          if (next.isNotEmpty) {
            rows.add(BoardRow(stop: r.stop, line: r.line, mode: r.mode, headsign: r.headsign, next: next));
          }
        }
      }
      for (final s in pins) {
        _stopPositions[s.id] = s.position;
      }
      areaBuses.tracker.refreshHeadings(); // buses can now point at these stops
      setState(() {
        nearbyStops = pins;
        stopById
          ..clear()
          ..addEntries(pins.map((s) => MapEntry(s.id, s)));
        _transitousRows = rows;
        _tramiteRows.removeWhere((id, _) => !followed.containsKey(id));
        _boardHidden.removeWhere((id, _) => !followed.containsKey(id));
        nearby = _buildNearby();
        error = null;
      });
      _boardTopics.sync({
        for (final MapEntry(key: id, value: stop) in followed.entries)
          TramiteClient.departuresTopic(id): (data) {
            if (!mounted) return;
            setState(() {
              _tramiteRows[id] = TramiteClient.parseBoard(data, stop, hidden: _boardHidden.putIfAbsent(id, () => {}));
              nearby = _buildNearby();
            });
          },
      });
      _drawNearbyStops();
    } catch (e) {
      if (mounted && !silent && seq == _areaSeq) setState(() => error = '$e');
    } finally {
      if (mounted && seq == _areaSeq) setState(() => nearbyLoading = false);
    }
  }

  /// The part of the map you can actually see: the visible region minus the
  /// strip hidden under the sheet (bottom content inset).
  Future<LatLngBounds> _visibleArea(MapLibreMapController m) async {
    final h = MediaQuery.sizeOf(context).height;
    final hidden = (_mapInsets().bottom / h).clamp(0.0, 0.8);
    final r = await m.getVisibleRegion();
    final latSpan = r.northeast.latitude - r.southwest.latitude;
    return LatLngBounds(
      southwest: LatLng(r.southwest.latitude + latSpan * hidden, r.southwest.longitude),
      northeast: r.northeast,
    );
  }

  /// The stop view: [stop]'s departures, the search bar out of the way.
  /// Opened the same way from the map, a line or search; back returns to
  /// where it was opened from (see [_goBack]).
  void _openStop(Stop stop, {bool moveCamera = false}) {
    _leaving(_View.stop);
    HapticFeedback.selectionClick();
    _directionsFab.expand();
    setState(() {
      filterStop = stop;
      nearby = [];
    });
    if (line != null) _closeLine();
    if (to != null) _clearDestination();
    if (sheetValue == M3EBottomSheetValue.preview) sheet.animateTo(M3EBottomSheetValue.collapsed);
    _drawNearbyStops();
    // Moving there triggers the area reload, which honours the stop; load
    // right away too in case the camera is already there (no move, no idle).
    if (moveCamera) map?.animateCamera(CameraUpdate.newLatLngZoom(stop.position, 17));
    _refreshArea();
  }

  _View get _view => line != null
      ? _View.line
      : to != null
      ? _View.journeys
      : filterStop != null
      ? _View.stop
      : _View.browse;

  /// About to open a [next] view: remember how to bring back the one on
  /// screen, for [_goBack]. From the plain map there's nothing to remember
  /// (back closes to it anyway), so the history starts over there.
  void _leaving(_View next) {
    if (_restoring) return;
    final now = _view;
    if (now == next) return; // a view replacing one of its kind
    switch (now) {
      case _View.browse:
        _backStack.clear();
      case _View.stop:
        final stop = filterStop!;
        _backStack.add(() => _openStop(stop, moveCamera: true));
      case _View.journeys:
        final dest = to!;
        _backStack.add(() => _setDestination(dest));
      case _View.line:
        final l = line!;
        final name = l.name, mode = l.mode, tripId = l.tripId, lineId = l.lineId, dest = l.destinationId;
        final picked = l.info == null ? null : {...l.selected};
        final hint = tripId == null ? null : l.runHints[tripId];
        _backStack.add(
          () => _openLine(
            name: name,
            mode: mode,
            tripId: tripId,
            lineId: lineId,
            destinationId: dest,
            destinations: picked,
            hint: hint,
          ),
        );
    }
  }

  /// Back (arrow or gesture): a journey's details go back to the list;
  /// any other view closes and the one it was opened from comes back.
  void _goBack() {
    if (selected != null) return _deselect();
    final restore = _backStack.isEmpty ? null : _backStack.removeLast();
    _restoring = true;
    try {
      if (line != null) _closeLine();
      if (to != null) _clearDestination();
      if (filterStop != null) _clearFilter();
      restore?.call();
    } finally {
      _restoring = false;
    }
  }

  void _clearFilter() {
    setState(() {
      filterStop = null;
      nearby = [];
    });
    _drawNearbyStops();
    _refreshArea();
  }

  /// Minutes [it] sets off before the departure time chosen, or null
  /// (leaving now, arriving by a time, or within the minute of slack every
  /// bus gets, see [LegAlternative.reachableFrom]).
  int? _leavesEarly(Itinerary it) {
    final t = planTime;
    if (t == null || planArriveBy) return null;
    final minutes = t.difference(it.start).inMinutes;
    return minutes > 1 ? minutes : null;
  }

  /// When the journeys are planned for (the time chosen, or leave now).
  PlanTime get _planWhen => PlanTime(time: planTime, arriveBy: planArriveBy);

  /// A chosen time that has come: back to "leave now", as if never set.
  /// True when it changed.
  bool _expirePlanTime() {
    if (!PlanTime(time: planTime, arriveBy: planArriveBy).passed(DateTime.now())) return false;
    setState(() {
      planTime = null;
      planArriveBy = false;
    });
    return true;
  }

  /// Raises the sheet all the way, to show the highlighted "From" field.
  /// Retried: while the search view closes, the keyboard going away
  /// re-lays out the sheet every frame, and each time it settles back to
  /// its current height, cancelling the rise.
  Future<void> _raiseForOrigin() async {
    for (var i = 0; i < 6; i++) {
      if (!mounted || !_originMissing || to == null) return;
      if (sheet.value == M3EBottomSheetValue.expanded || sheet.value == M3EBottomSheetValue.fullScreen) return;
      _followSheet(); // the picker opens on the way up (see [_searchArea])
      await sheet.animateTo(M3EBottomSheetValue.expanded);
      await Future<void>.delayed(const Duration(milliseconds: 250));
    }
  }

  /// Which search is the latest: an older one still running (e.g. the
  /// 60-second refresh, with the origin as it was) must not land on top.
  int _planSeq = 0;

  Future<void> _plan({bool silent = false}) async {
    final dest = to;
    if (dest == null) return; // nothing searched: a search running keeps going
    final seq = ++_planSeq;
    if (_awaitingLocation) {
      // _initLocation plans once it knows where you are.
      setState(() {
        planning = true;
        error = null;
        routes = [];
      });
      return;
    }
    if (_originMissing) {
      _deselect();
      setState(() {
        planning = false;
        error = null;
        routes = [];
        _routeItineraries = [];
        _tramiteRides = const {};
        _boardCertainty = const {};
      });
      _syncLegTopics();
      _followStretches();
      if (!silent) _raiseForOrigin();
      return;
    }
    _expirePlanTime();
    // The walking pace (setting or newly learned) applies from this search.
    if (useWalkingSpeed(appSettings.walkingSpeedKmh)) walkCache?.clear();
    _leaveBrowsing();
    setState(() {
      planning = true;
      error = null;
      // A new search (origin, destination or time changed): the old journeys
      // go too, or live updates would list them again while it runs. The
      // periodic refresh keeps them until the new ones come (no flicker).
      if (!silent) {
        routes = [];
        _routeItineraries = [];
        _tramiteRides = const {};
        _boardCertainty = const {};
      }
    });
    try {
      // Several planner profiles merged and grouped by line sequence,
      // groups ordered by earliest arrival (see RouteSearch).
      // On a bus: every route starts on board (see on_board.dart).
      final ride = from.onBoard;
      if (ride == null) _leaveRide();
      final list = ride != null
          ? await routeSearch.searchOnBoard(ride, dest.position, toName: dest.name, live: await _rideLive(ride))
          : await routeSearch.search(from.position, dest.position, toName: dest.name, when: _planWhen);
      if (!mounted || to != dest || seq != _planSeq) return;
      setState(() {
        _routeItineraries = [for (final g in list) ...g.options];
        // Then Tramite's view of the rides it covers, pushed as it changes:
        // colours, and inferred times (re-planned around). Rides still
        // listed keep what is known until then (no flicker).
        _syncLegTopics();
        routes = _buildRoutes();
      });
      _followStretches();
    } on OnBoardTripOver {
      if (mounted && seq == _planSeq) setState(() => error = context.l10n.onBoardTripOver);
    } catch (e) {
      if (mounted && seq == _planSeq) setState(() => error = '$e');
    } finally {
      // A newer search still running keeps its spinner.
      if (mounted && seq == _planSeq) setState(() => planning = false);
    }
  }

  // ---------- map ----------

  /// Fetch the full path of each ride: Tramite's where it knows the ride,
  /// else the backend's (see ridePath).
  void _loadTripPaths(Itinerary it) {
    final paths = backend.paths;
    for (final leg in it.transitLegs) {
      final id = leg.tripId;
      if (id == null || tripPaths.containsKey(id) || !_loadingPaths.add(id)) continue;
      ridePath(leg, tramite: tramiteRides, planner: paths)
          .then((p) {
            if (!mounted || p.isEmpty) return;
            tripPaths[id] = p;
            tracker.refreshHeadings();
            _drawApproach();
          }, onError: (Object _) {})
          .whenComplete(() => _loadingPaths.remove(id));
    }
  }

  /// Dotted line from each tracked vehicle to the stop where you board it,
  /// only while it hasn't reached that stop yet. Not for the bus you're on.
  Future<void> _drawApproach() async {
    if (!styleReady) return;
    final it = selected;
    final features = <Map<String, dynamic>>[];
    if (it != null) {
      for (final leg in it.transitLegs) {
        if (leg.onBoard) continue; // you're on it: its ride starts at the bus
        final path = tripPaths[leg.tripId];
        final bus = tracker.buses[leg.tripId];
        if (path == null || bus == null) continue;
        final seg = approachPath(path, bus.vehicle.position, leg.from);
        if (seg.length < 2) continue;
        features.add({
          'type': 'Feature',
          'geometry': {
            'type': 'LineString',
            'coordinates': [
              for (final p in seg) [p.longitude, p.latitude],
            ],
          },
          'properties': {'color': _colorHexFor(it, leg)},
        });
      }
    }
    await map!.setGeoJsonSource('approach', _collection(features));
  }

  // ---------- line view ----------

  /// Opens the line view for [name]. [tripId] (a tapped departure or bus,
  /// in Transitous form) is the trip to show; otherwise a bus going to the
  /// destinations picked. [lineId] is the line in Tramite (e.g.
  /// "it-Toscana-AT_5@1324"), from the bus, departure or search tapped;
  /// else the one Tramite's view of [tripId] names. [destinationId] is
  /// where the tapped one goes: with its limitate, what the map shows,
  /// unless [destinations] says. Without Tramite for the line: its route only,
  /// no live buses.
  Future<void> _openLine({
    required String name,
    required String mode,
    String? tripId,
    String? lineId,
    String? destinationId,
    Set<String>? destinations,
    RunHint? hint,
  }) async {
    final trips = backend.trips;
    if (trips == null) return;
    _leaving(_View.line);
    HapticFeedback.selectionClick();
    if (selected != null) _deselect();
    if (to != null) _clearDestination();
    final state = LineState(name, mode)
      ..tripId = tripId
      ..lineId = lineId
      ..destinationId = destinationId;
    if (tripId != null && hint != null) state.runHints[tripId] = hint;
    setState(() {
      line = state;
      filterStop = null;
      nearby = [];
    });
    if (sheetValue == M3EBottomSheetValue.preview) sheet.animateTo(M3EBottomSheetValue.collapsed);
    _drawNearbyStops();
    _leaveBrowsing();
    if (tripId != null) _loadLineTrip(tripId);
    // Rides told apart by number (trains): that one ride, not every vehicle
    // of a "line" like REG (see kTripNumberFeeds).
    if (showsTripNumber(tripId)) return;
    if (lineId != null) {
      _startLine(state, selected: destinations);
    } else if (tripId == null) {
      setState(() => state.error = context.l10n.errorNoLiveBusesForLine);
    }
    // Else the line is the one Tramite's view of the trip names, when it
    // has it (see [_lineFromTrip]).
  }

  /// The line of the trip shown first, when the view was opened without
  /// one: the one Tramite names ([seen]), else (an older Tramite, or a
  /// trip it doesn't know) every route with that number, as before.
  void _lineFromTrip(LineState state, TramiteTrip? seen) {
    if (state.lineId != null || showsTripNumber(state.tripId)) return;
    final prefix = tramite.prefixOf(state.tripId);
    if (prefix == null) return;
    state.lineId = seen?.lineId ?? TramiteClient.lineId(prefix, state.name);
    state.destinationId ??= seen?.destinationId;
    _startLine(state);
  }

  /// Follows the open line's buses (pushed) and asks Tramite for its
  /// destinations: the view shows one way of the line, [selected] (else
  /// the tapped trip's, or the busiest). Without destinations (a Tramite
  /// that doesn't group lines), the line goes by GTFS direction as before.
  void _startLine(LineState state, {Set<String>? selected}) {
    final id = state.lineId!;
    _lineTopics.sync({
      TramiteClient.lineTopic(id): (data) {
        if (!mounted || line != state) return;
        final buses = state.buses = TramiteClient.parseVehicles(data);
        for (final b in buses) {
          final t = b.vehicle.backendTripId, stop = b.vehicle.stopId;
          if (t == null) continue;
          state.directions.putIfAbsent(b.vehicle.directionId ?? 0, () => t);
          // The stop it heads to, now: where the planner can find the run.
          if (stop != null) state.runHints[t] = (stopId: stop, at: DateTime.now());
        }
        _showLineBuses();
        _followWayBuses(state);
        _settleLineTrip(state, busesHeard: true);
        setState(() {});
        _drawApproach();
      },
    });
    () async {
      LineInfo? info;
      try {
        info = await tramite.line(id);
      } catch (_) {
        // not grouped by this Tramite: by direction
      }
      if (!mounted || line != state) return;
      if (info == null || info.destinations.isEmpty) {
        setState(() => state.byDirection = true);
      } else {
        final known = {...?selected?.where((d) => info!.destination(d) != null)};
        setState(() {
          state.info = info;
          // A trip the planner gave: where it goes, by its last stop.
          if (state.trip case final t? when state.destinationId == null) {
            state.destinationId = destinationOfTrip(info!, t)?.id;
          }
          state.selected = known.isNotEmpty ? known : initialSelection(info!, state.destinationId);
        });
        _loadLinePaths(state);
        _followWayBuses(state);
      }
      _showLineBuses();
      _settleLineTrip(state);
      _drawLine();
    }();
  }

  /// Follows, through Tramite, the trip of every bus going the way shown:
  /// each stop's time is when the first of them gets there (see
  /// [earliestArrivals]).
  void _followWayBuses(LineState state) {
    if (state.info == null) {
      _lineBusTopics.clear();
      return;
    }
    final ids = {
      for (final b in state.buses)
        if (b.vehicle.destinationId case final d? when state.selected.contains(d)) ?b.vehicle.backendTripId,
    }.take(_maxWayBuses).toSet();
    state.busTrips.removeWhere((id, _) => !ids.contains(id));
    _lineBusTopics.sync({
      for (final id in ids)
        TramiteClient.tripTopic(id): (data) {
          if (!mounted || line != state) return;
          final t = TramiteClient.parseTrip(data);
          setState(() {
            if (t == null) {
              state.busTrips.remove(id);
            } else {
              state.busTrips[id] = t;
            }
          });
        },
    });
  }

  /// Buses of the shown way followed at most (a Tramite stream takes 200
  /// topics).
  static const _maxWayBuses = 40;

  /// The stop list of the line view. Of a way: the tapped trip's stops
  /// when it goes to the way's main destination (and could be loaded),
  /// else the main destination's usual trip. By direction: the first
  /// direction's bus ([busesHeard]: none running is an error).
  void _settleLineTrip(LineState state, {bool busesHeard = false}) {
    if (line != state) return;
    if (state.byDirection) {
      if (state.tripId != null || state.trip != null) return;
      final first = state.directions.values.firstOrNull;
      if (first != null) {
        _loadLineTrip(first);
      } else if (busesHeard) {
        setState(() => state.error = context.l10n.errorNoBusRunning(state.label));
      }
      return;
    }
    final info = state.info;
    final main = state.way?.main;
    if (info == null || main == null) return; // its destinations not known yet
    final tapped =
        state.tripId != null &&
        state.usualId == null &&
        state.error == null &&
        (state.destinationId == null || state.destinationId == main.id);
    if (tapped || state.usualId == main.id) return;
    _showUsualTrip(state, info, main);
  }

  /// [d]'s usual trip as the line view's stop list: its stops and path; the
  /// times are its buses' (see [LineState.stops]).
  Future<void> _showUsualTrip(LineState state, LineInfo info, DestinationInfo d) async {
    setState(() {
      state.usualId = d.id;
      state.trip = null;
      state.error = null;
    });
    if (d.stops.length < 2) {
      setState(() => state.error = context.l10n.errorNoBusRunning(state.label));
      return;
    }
    final path = await _destinationPath(d);
    if (!mounted || line != state || state.usualId != d.id) return;
    final t = usualTrip(info, d, path);
    setState(() => state.trip = t);
    _showLineBuses();
    _drawLine();
    _fitTo(t.points);
  }

  /// The path of [d]'s usual trip, null when Tramite has none.
  Future<List<LatLng>?> _destinationPath(DestinationInfo d) async {
    final id = d.shapeId;
    if (id == null) return null;
    try {
      return await tramite.shape(id);
    } catch (_) {
      return null;
    }
  }

  /// The paths of the open line's picked destinations, drawn as they come.
  void _loadLinePaths(LineState state) {
    for (final d in state.info?.destinations ?? const <DestinationInfo>[]) {
      if (!state.selected.contains(d.id) || state.paths.containsKey(d.id)) continue;
      _destinationPath(d).then((p) {
        if (p == null || !mounted || line != state) return;
        state.paths[d.id] = p;
        _drawLine();
      });
    }
  }

  /// The open line shows [picked]: a way's main destination and the
  /// limitate kept of it. Another way: its main destination's usual trip,
  /// and its buses; the tapped trip, on the way left, is let go. The same
  /// way: the limitate left out (or taken back) only change the buses
  /// shown and the times.
  void _selectDestinations(Set<String> picked) {
    final state = line;
    final info = state?.info;
    if (state == null || info == null || picked.isEmpty || setEquals(picked, state.selected)) return;
    HapticFeedback.selectionClick();
    if (selectedWay(info, picked)?.main.id == state.way?.main.id) {
      setState(() => state.selected = picked);
      _loadLinePaths(state);
      _followWayBuses(state);
      _showLineBuses();
      _drawLine();
      return;
    }
    setState(() {
      state.selected = picked;
      state.tripId = null;
      state.live = null;
      state.destinationId = null;
      state.trip = null;
      state.usualId = null;
      state.error = null;
      state.busTrips.clear();
    });
    _lineTripTopics.clear();
    _loadLinePaths(state);
    _followWayBuses(state);
    _settleLineTrip(state);
    _showLineBuses();
    _drawLine();
  }

  /// What the open line's switch button does: with two ways, from one to
  /// the other; with more, the panel to pick one; by direction, to the
  /// other one's bus. Null: no button.
  VoidCallback? _lineSwitch(LineState state) {
    final info = state.info;
    if (info != null) {
      return switch (destinationSwitch(info)) {
        DestinationSwitch.none => null,
        DestinationSwitch.toggle => () => _selectDestinations(toggledWay(info, state.selected)),
        DestinationSwitch.panel => () => showDestinationsPanel(
          context,
          line: info,
          selected: state.selected,
          buses: busesByDestination([for (final b in state.buses) b.vehicle]),
          color: hexColor(state.colors.color),
          onChanged: (picked) {
            if (line == state) _selectDestinations(picked);
          },
        ),
      };
    }
    if (!state.byDirection) return null;
    final other = _otherDirection();
    return other == null ? null : () => _loadLineTrip(other);
  }

  /// Loads the trip [id] (tapped, or by direction a bus's) as the line
  /// view's stop list; of a way, the main destination's usual trip takes
  /// its place when it goes elsewhere (see [_settleLineTrip]).
  Future<void> _loadLineTrip(String id) async {
    final state = line;
    final trips = backend.trips;
    if (state == null || trips == null) return;
    setState(() {
      state.tripId = id;
      state.trip = null;
      state.live = null;
      state.error = null;
      state.usualId = null;
    });
    _followLineTrip(state, id);
    _showLineBuses();
    try {
      final r = await lineTrip(id, tramite: tramite, planner: trips, line: state.name, hint: state.runHints[id]);
      if (line != state || state.tripId != id) return;
      setState(() {
        state.live ??= r.tramite;
        if (r.tramite?.destinationId case final d?) state.destinationId = d;
        if (state.usualId == null) state.trip = r.info;
      });
      _lineFromTrip(state, r.tramite);
      _settleLineTrip(state);
      _showLineBuses();
      _drawLine();
      if (state.usualId == null) _fitTo(r.info.points);
    } catch (e) {
      if (line != state || state.tripId != id) return;
      _lineFromTrip(state, null);
      if (state.usualId == null) setState(() => state.error = context.l10n.errorLoadLine('$e'));
      _settleLineTrip(state);
    }
  }

  /// A bus tapped on the map while browsing: its trip in the line view, as
  /// when tapping a departure. Its next stop, now, is where the planner can
  /// find the run if the trip id is from another timetable version.
  void _openBus(String vehicleId) {
    final v = areaBuses.tracker.buses[vehicleId]?.vehicle;
    final name = v?.routeShortName;
    if (v == null || name == null) return;
    final stop = v.stopId;
    _openLine(
      name: name,
      mode: v.mode,
      tripId: v.backendTripId,
      lineId: v.lineId,
      destinationId: v.destinationId,
      hint: stop == null ? null : (stopId: stop, at: DateTime.now()),
    );
  }

  /// Web: a finger held on the map (the map's own "long click" there is a
  /// double click, see [MapTouches]).
  late final MapTouches _mapTouches;

  /// The map's long click: on the web a double click, kept for a mouse; a
  /// finger's double tap is a zoom, its long press comes from [_mapTouches].
  void _onMapLongClick(math.Point<double> point, LatLng ll) {
    if (_mapTouches.lastWasTouch) return;
    _onMapLongPress(point, ll);
  }

  Future<void> _onWebLongPress(math.Point<double> point) async {
    final m = map;
    if (m == null) return;
    try {
      final ll = await m.toLatLng(point);
      if (mounted) _onMapLongPress(point, ll);
    } catch (_) {
      // the map went away
    }
  }

  /// A map long press: on a bus, you're riding it ([_board]); elsewhere,
  /// a dropped pin to go to.
  Future<void> _onMapLongPress(math.Point<double> point, LatLng ll) async {
    final m = map;
    if (m != null && styleReady) {
      try {
        // A finger is bigger than a bus dot: a box around the press.
        final hits = await m.queryRenderedFeaturesInRect(
          Rect.fromCenter(center: Offset(point.x, point.y), width: 36, height: 36),
          ['area-buses-badge', 'area-buses-dot', 'buses-circle'],
          null,
        );
        for (final f in hits) {
          final id = '${(f as Map)['properties']?['id'] ?? f['id']}';
          final v = areaBuses.tracker.buses[id]?.vehicle ?? tracker.buses[id]?.vehicle;
          if (v != null) {
            _startBoarding((id: v.id, vehicle: v));
            return;
          }
        }
      } catch (_) {
        // can't tell: treat it as a pin
      }
    }
    if (mounted) _setDestination(Place(name: context.l10n.droppedPin, position: ll));
  }

  /// You're riding [v]: journeys start on board from now on, the toolbar at
  /// the top says so (its ✕ goes back to your location). Its run is looked up in
  /// the planner, under another id if it came from another timetable
  /// version (see TripDetails.sameRun). Started by [_startBoarding]; dropped
  /// if that boarding was cancelled meanwhile.
  Future<void> _board(({String id, Vehicle vehicle}) b) async {
    final v = b.vehicle;
    final trips = backend.trips;
    final id = v.backendTripId, name = v.routeShortName;
    bool current() => mounted && identical(_boarding, b);
    void done() {
      if (current()) setState(() => _boarding = null);
    }

    if (trips == null || id == null || name == null) return done();
    HapticFeedback.heavyImpact();
    final watch = BoardLog.enabled ? (Stopwatch()..start()) : null; // ride load times, for the log
    String? plannerId = id;
    TripInfo? info;
    try {
      info = await trips.trip(id);
      if (BoardLog.enabled) BoardLog.write('boardLoad', {'step': 'trip', 'ms': watch?.elapsedMilliseconds, 'ok': true});
    } catch (e) {
      if (BoardLog.enabled) {
        BoardLog.write('boardLoad', {'step': 'trip', 'ms': watch?.elapsedMilliseconds, 'ok': false, 'error': '$e'});
      }
      try {
        final stop = v.stopId;
        plannerId = stop == null ? null : await trips.sameRun(id, stopId: stop, at: DateTime.now(), line: name);
        if (BoardLog.enabled) {
          BoardLog.write('boardLoad', {
            'step': 'sameRun',
            'ms': watch?.elapsedMilliseconds,
            'found': plannerId != null,
          });
        }
        if (plannerId != null) info = await trips.trip(plannerId);
        if (BoardLog.enabled) {
          BoardLog.write('boardLoad', {'step': 'trip2', 'ms': watch?.elapsedMilliseconds, 'ok': info != null});
        }
      } catch (e) {
        if (BoardLog.enabled) {
          BoardLog.write('boardLoad', {
            'step': 'sameRun',
            'ms': watch?.elapsedMilliseconds,
            'ok': false,
            'error': '$e',
          });
        }
      }
    }
    if (!mounted || !current()) return; // cancelled
    if (plannerId == null || info == null) {
      done();
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(context.l10n.errorLoadLine(name))));
      return;
    }
    final place = Place(
      name: context.l10n.onBoardOrigin(name, titleCase(info.headsign)),
      position: v.position,
      onBoard: OnBoardRide(
        backendTripId: plannerId,
        tripId: MotisClient.rawTripId(plannerId) ?? plannerId,
        liveTripId: id,
        line: name,
        mode: info.mode,
        headsign: info.headsign,
      ),
    );
    if (line != null) _closeLine();
    await _setOrigin(place);
    if (BoardLog.enabled) BoardLog.write('boardLoad', {'step': 'boarded', 'ms': watch?.elapsedMilliseconds});
    done();
    if (mounted && to == null) {
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(SnackBar(content: Text(context.l10n.onBoardPickDestination(name))));
    }
  }

  /// Off the bus: journeys start from your location again.
  void _leaveBoard() {
    // That run isn't offered again (you'd still be near it for a while).
    if (from.onBoard?.liveTripId case final run?) _leftRuns.add(run);
    if (BoardLog.enabled) BoardLog.write('leave', {'run': from.onBoard?.liveTripId});
    _setOrigin(here != null ? _myLocation(here!) : _noOrigin);
  }

  /// The open line's buses on the map: those going to the destinations
  /// picked (see [showsLineBus]). Until its destinations are known, and for
  /// a line by direction, those going the shown trip's way: its direction
  /// is the loaded trip's, else that of the bus running it; unknown, every
  /// bus.
  void _showLineBuses() {
    final state = line;
    if (state == null) return;
    final dir =
        state.trip?.directionId ??
        state.buses.where((b) => b.vehicle.backendTripId == state.tripId).firstOrNull?.vehicle.directionId;
    bool shows(Vehicle v) => state.info != null
        ? showsLineBus(v, state.selected, state.tripId)
        : dir == null || v.directionId == null || v.directionId == dir || v.backendTripId == state.tripId;
    tracker.show({
      for (final b in state.buses)
        if (shows(b.vehicle)) b.vehicle.tripId ?? b.vehicle.id: (vehicle: b.vehicle, color: state.colors.color),
    });
    tracker.refreshHeadings(); // the shown trip's path may be new
    _drawApproach();
  }

  /// Trip id of the other direction, if a live bus is running it (a line
  /// by direction).
  String? _otherDirection() {
    final state = line;
    final dir = state?.trip?.directionId;
    if (state == null || state.directions.length < 2) return null;
    return state.directions.entries.where((e) => e.key != dir).map((e) => e.value).firstOrNull;
  }

  void _closeLine() {
    if (line == null) return;
    setState(() => line = null);
    _lineTopics.clear();
    _lineTripTopics.clear();
    _lineBusTopics.clear();
    tracker.clear();
    _drawLine();
    _drawNearbyStops();
    _refreshArea();
  }

  /// The line view's map: the shown trip's path and stops, over the paths
  /// of the other destinations picked (lighter).
  Future<void> _drawLine() async {
    if (!styleReady) return;
    final l = line;
    final t = l?.trip;
    final color = l?.colors.color;
    Map<String, dynamic> path(List<LatLng> points, {required bool shown}) => {
      'type': 'Feature',
      'geometry': {
        'type': 'LineString',
        'coordinates': [
          for (final p in points) [p.longitude, p.latitude],
        ],
      },
      'properties': {'color': color, 'width': shown ? 5 : 4, 'opacity': shown ? 1 : 0.4},
    };
    await map!.setGeoJsonSource(
      'line',
      _collection([
        if (l != null)
          for (final d in l.info?.destinations ?? const <DestinationInfo>[])
            if (l.selected.contains(d.id) && (t == null || d.id != l.destinationId))
              if (l.paths[d.id] case final p? when p.length >= 2) path(p, shown: false),
        if (t != null) path(t.points, shown: true),
      ]),
    );
    await map!.setGeoJsonSource(
      'line-stops',
      _collection([
        if (t != null)
          for (final (i, st) in t.stops.indexed)
            {
              ..._point(st.position, {'color': color, 'name': titleCase(st.name)}),
              'id': '$i',
            },
      ]),
    );
  }

  /// A stop of the line on screen, tapped on the map or in the sheet: its
  /// departures. One the backend gave no id for can only be shown.
  void _openLineStop(TripStop stop) {
    final id = stop.stopId;
    if (id == null) {
      map?.animateCamera(CameraUpdate.newLatLngZoom(stop.position, 16.5));
      return;
    }
    _openStop(
      Stop(
        id: id,
        name: titleCase(stop.name),
        position: stop.position,
        distanceMeters: here == null ? 0 : distanceMeters(here!, stop.position).round(),
      ),
      moveCamera: true,
    );
  }

  /// A stop tapped in the single search bar: show its departures, like
  /// tapping its pin.
  void _openStopTimetable(Place p) {
    _openStop(
      Stop(
        id: p.stopId!,
        name: p.name,
        position: p.position,
        distanceMeters: here == null ? 0 : distanceMeters(here!, p.position).round(),
        // Metro / rail stations show all platforms (Termini: A + B); a bus or
        // tram stop shows just this pole, i.e. one direction.
        station: p.station,
      ),
      moveCamera: true,
    );
  }

  /// Picks the configured city around [p] (or none: Transitous only) and
  /// rebuilds the city-specific backend parts. Caches and favourites stay.
  void _switchCityFor(LatLng p) {
    final next = cityAt(p);
    if (next?.id == city?.id) return;
    setState(() {
      city = next;
      backend = createBackend(city: next);
    });
  }

  Future<void> _onStyleLoaded() async {
    final m = map!;
    final primary = _hex(Theme.of(context).colorScheme.primary);
    const empty = {'type': 'FeatureCollection', 'features': []};
    final labelColor = _hex(Theme.of(context).colorScheme.onSurface);
    final haloColor = _hex(Theme.of(context).colorScheme.surface);
    // One badge and one cone image for every bus, tinted per bus by the
    // map. Added here, before any bus: images added while the map draws
    // can come out with other images' pixels on Android.
    await m.addImage(kBusBadgeImage, await busBadgeSdf(), true, 3);
    await m.addImage(kBusConeImage, await busConeSdf(), true, 3);
    await m.addGeoJsonSource('nearby', empty, promoteId: 'id');
    for (final id in ['line', 'line-stops', 'approach', 'route', 'via', 'stops', 'endpoints', 'buses']) {
      await m.addGeoJsonSource(id, empty);
    }
    // Feature id = vehicle id: a tapped bus opens its trip.
    await m.addSource('area-buses', const GeojsonSourceProperties(data: empty, promoteId: 'id'));
    // Stop pins: tappable (filters departures to that stop); the selected one
    // is bigger.
    await m.addCircleLayer(
      'nearby',
      'nearby-circle',
      CircleLayerProperties(
        circleRadius: [
          'case',
          ['get', 'selected'],
          10,
          6,
        ],
        circleColor: primary,
        circleStrokeColor: '#FFFFFF',
        circleStrokeWidth: [
          'case',
          ['get', 'selected'],
          3,
          2,
        ],
      ),
      minzoom: kMinStopsZoom,
    );
    m.onFeatureTapped.add((_, latLng, id, layerId, _) {
      if (layerId == 'area-buses-badge' || layerId == 'area-buses-dot') {
        _openBus(id);
        return;
      }
      if (layerId == 'line-stops-circle' || layerId == 'line-stops-label') {
        final stops = line?.trip?.stops;
        final i = int.tryParse(id);
        if (stops != null && i != null && i < stops.length) _openLineStop(stops[i]);
        return;
      }
      if (layerId != 'nearby-circle' && layerId != 'nearby-label') return;
      final stop = stopById[id];
      if (stop != null) _openStop(stop);
    });
    await m.addLineLayer(
      'route',
      'route-casing',
      const LineLayerProperties(lineColor: '#FFFFFF', lineWidth: 10, lineCap: 'round', lineJoin: 'round'),
      filter: [
        '==',
        ['get', 'walk'],
        false,
      ],
      enableInteraction: false,
    );
    await m.addLineLayer(
      'route',
      'route-line',
      const LineLayerProperties(lineColor: ['get', 'color'], lineWidth: 6, lineCap: 'round', lineJoin: 'round'),
      filter: [
        '==',
        ['get', 'walk'],
        false,
      ],
      enableInteraction: false,
    );
    await m.addLineLayer(
      'route',
      'route-walk',
      const LineLayerProperties(lineColor: kWalkColor, lineWidth: 4, lineDasharray: [0.5, 2], lineCap: 'round'),
      filter: [
        '==',
        ['get', 'walk'],
        true,
      ],
      enableInteraction: false,
    );
    // Where a live vehicle still has to travel before reaching your stop:
    // dotted, in the leg's color, under the route itself.
    await m.addLineLayer(
      'approach',
      'approach-line',
      const LineLayerProperties(
        lineColor: ['get', 'color'],
        lineWidth: 4,
        lineOpacity: 0.85,
        lineDasharray: [0.1, 2],
        lineCap: 'round',
      ),
      belowLayerId: 'route-casing',
      enableInteraction: false,
    );
    // Line view: the whole route and its stops (names when zoomed in).
    await m.addLineLayer(
      'line',
      'line-path',
      const LineLayerProperties(
        lineColor: ['get', 'color'],
        lineWidth: ['get', 'width'],
        lineOpacity: ['get', 'opacity'],
        lineCap: 'round',
        lineJoin: 'round',
      ),
      belowLayerId: 'approach-line',
      enableInteraction: false,
    );
    await m.addCircleLayer(
      'line-stops',
      'line-stops-circle',
      const CircleLayerProperties(
        circleRadius: 4,
        circleColor: '#FFFFFF',
        circleStrokeColor: ['get', 'color'],
        circleStrokeWidth: 2.5,
      ),
    );
    await m.addSymbolLayer(
      'line-stops',
      'line-stops-label',
      SymbolLayerProperties(
        textField: ['get', 'name'],
        textFont: ['Noto Sans Regular'],
        textSize: 11,
        textColor: labelColor,
        textHaloColor: haloColor,
        textHaloWidth: 1.5,
        textAnchor: 'left',
        textOffset: [0.8, 0],
        textOptional: true,
      ),
      minzoom: 15,
    );
    // A route's rides: the stops they pass on the way (names when zoomed in),
    // smaller than where you get on and off.
    await m.addCircleLayer(
      'via',
      'via-circle',
      const CircleLayerProperties(
        circleRadius: 3.5,
        circleColor: '#FFFFFF',
        circleStrokeColor: ['get', 'color'],
        circleStrokeWidth: 2,
      ),
      minzoom: 12,
      enableInteraction: false,
    );
    await m.addSymbolLayer(
      'via',
      'via-label',
      SymbolLayerProperties(
        textField: ['get', 'name'],
        textFont: ['Noto Sans Regular'],
        textSize: 11,
        textColor: labelColor,
        textHaloColor: haloColor,
        textHaloWidth: 1.5,
        textAnchor: 'left',
        textOffset: [0.8, 0],
        textOptional: true,
      ),
      minzoom: 15,
      enableInteraction: false,
    );
    await m.addCircleLayer(
      'stops',
      'stops-circle',
      const CircleLayerProperties(
        circleRadius: 6,
        circleColor: '#FFFFFF',
        circleStrokeColor: ['get', 'color'],
        circleStrokeWidth: 3,
      ),
      enableInteraction: false,
    );
    await m.addCircleLayer(
      'endpoints',
      'endpoints-circle',
      const CircleLayerProperties(
        circleRadius: 9,
        circleColor: ['get', 'color'],
        circleStrokeColor: '#FFFFFF',
        circleStrokeWidth: 3,
      ),
      enableInteraction: false,
    );
    // Heading cones, under the bus circles: see-through wedges in the bus
    // color fading towards the tip, with soft sides, turned with the map. Only buses whose heading
    // is known have one.
    for (final (source, size) in [('area-buses', 0.9), ('buses', 1.2)]) {
      await m.addSymbolLayer(
        source,
        '$source-cone',
        SymbolLayerProperties(
          iconImage: kBusConeImage,
          // Only the halo is drawn: with this width and blur it turns
          // the image into the fade (see busConeSdf). The fill would
          // be a solid wedge on top.
          iconColor: 'rgba(0, 0, 0, 0)',
          iconHaloColor: ['get', 'color'],
          iconHaloWidth: coneHaloWidth(size),
          iconHaloBlur: coneHaloBlur(size),
          iconOpacity: kConeOpacity,
          iconRotate: ['get', 'heading'],
          iconRotationAlignment: 'map',
          iconPitchAlignment: 'map',
          iconSize: size,
          iconAllowOverlap: true,
          iconIgnorePlacement: true,
        ),
        filter: ['has', 'heading'],
        minzoom: source == 'area-buses' ? AreaBuses.minZoom : null,
        enableInteraction: false,
      );
    }
    // Browsing: every bus around, smaller than a route's or line's own.
    // Each is a small dot in its color, and on it a badge with its line
    // where there's room: a badge that would overlap one already shown is
    // hidden (moving buses go first), leaving just the dot.
    await m.addCircleLayer(
      'area-buses',
      'area-buses-dot',
      const CircleLayerProperties(
        circleRadius: 3.5,
        circleColor: ['get', 'color'],
        circleStrokeColor: '#FFFFFF',
        circleStrokeWidth: 1,
      ),
      minzoom: AreaBuses.minZoom,
    );
    await m.addSymbolLayer(
      'area-buses',
      'area-buses-badge',
      const SymbolLayerProperties(
        iconImage: kBusBadgeImage,
        iconColor: ['get', 'color'],
        // The white ring.
        iconHaloColor: '#FFFFFF',
        iconHaloWidth: kBusBadgeRing,
        iconPadding: 0,
        symbolSortKey: [
          'case',
          ['get', 'moving'],
          0,
          1,
        ],
        textField: ['get', 'line'],
        textFont: ['Noto Sans Bold'],
        textSize: 9,
        textColor: ['get', 'text'],
        // The badge decides: the line on it goes wherever it goes.
        textAllowOverlap: true,
        textIgnorePlacement: true,
      ),
      minzoom: AreaBuses.minZoom,
    );
    // Stop names once zoomed in enough. Above the browsed buses: placed
    // first, so a bus badge that would cover a name is left as its dot.
    await m.addSymbolLayer(
      'nearby',
      'nearby-label',
      SymbolLayerProperties(
        textField: ['get', 'name'],
        textFont: ['Noto Sans Regular'],
        textSize: 12,
        textColor: labelColor,
        textHaloColor: haloColor,
        textHaloWidth: 1.5,
        textAnchor: 'top',
        textOffset: [0, 0.9],
        textOptional: true,
      ),
      minzoom: kStopNamesZoom,
    );
    await m.addCircleLayer(
      'buses',
      'buses-circle',
      const CircleLayerProperties(
        circleRadius: 15,
        circleColor: ['get', 'color'],
        circleStrokeColor: '#FFFFFF',
        circleStrokeWidth: 3,
      ),
      enableInteraction: false,
    );
    await m.addSymbolLayer(
      'buses',
      'buses-label',
      const SymbolLayerProperties(
        textField: ['get', 'line'],
        textFont: ['Noto Sans Bold'],
        textSize: 11,
        textColor: ['get', 'text'],
        textAllowOverlap: true,
        textIgnorePlacement: true,
      ),
      enableInteraction: false,
    );
    styleReady = true;
    await m.updateContentInsets(_mapInsets());
    _drawNearbyStops();
    _drawEndpoints();
    _drawSelected();
    _refreshArea();
  }

  static String _hex(Color c) => '#${(c.toARGB32() & 0xFFFFFF).toRadixString(16).padLeft(6, '0')}';

  Map<String, dynamic> _point(LatLng p, Map<String, dynamic> props) => {
    'type': 'Feature',
    'geometry': {
      'type': 'Point',
      'coordinates': [p.longitude, p.latitude],
    },
    'properties': props,
  };

  Map<String, dynamic> _collection(List<Map<String, dynamic>> f) => {'type': 'FeatureCollection', 'features': f};

  Future<void> _drawNearbyStops() async {
    if (!styleReady) return;
    await map!.setGeoJsonSource(
      'nearby',
      _collection([
        if (to == null && line == null)
          for (final s in nearbyStops)
            {
              ..._point(s.position, {'id': s.id, 'name': titleCase(s.name), 'selected': s.id == filterStop?.id}),
              'id': s.id,
            },
      ]),
    );
  }

  Future<void> _drawEndpoints() async {
    if (!styleReady) return;
    await map!.setGeoJsonSource(
      'endpoints',
      _collection([
        // (On board the origin moves with the bus: no fixed dot.)
        if (to != null && !from.isMyLocation && !_originMissing && from.onBoard == null)
          _point(from.position, {'color': '#43A047'}),
        if (to != null) _point(to!.position, {'color': '#E53935'}),
      ]),
    );
  }

  /// A leg's color: its line's (see line_style.dart), grey for walking.
  String _colorHexFor(Itinerary it, Leg leg) => leg.transit ? leg.colors.color : kWalkColor;

  Color _colorFor(Itinerary it, Leg leg) => hexColor(_colorHexFor(it, leg));

  /// A leg's line on the map. The ride you're on starts at its bus, as
  /// last seen: what is left of it, shorter as the bus moves on.
  List<LatLng> _legPoints(Leg l) {
    final bus = l.onBoard ? _legTrips[l.tripId]?.bus : null;
    if (bus == null) return l.points;
    final left = approachPath(tripPaths[l.tripId] ?? l.points, bus.position, l.to);
    return left.length < 2 ? [bus.position, l.to] : left;
  }

  /// The stops a ride still passes: on the bus you're on, those it hasn't
  /// gone by yet.
  List<TripStop> _viaStops(Leg l) {
    final bus = l.onBoard ? _legTrips[l.tripId]?.bus : null;
    if (bus == null) return l.via;
    final path = tripPaths[l.tripId] ?? l.points;
    return [
      for (final s in l.via)
        if (approachPath(path, bus.position, s.position).isNotEmpty) s,
    ];
  }

  Future<void> _drawSelected({bool fit = true}) async {
    if (!styleReady) return;
    final it = selected;
    if (it == null) {
      await map!.setGeoJsonSource('route', _collection([]));
      await map!.setGeoJsonSource('via', _collection([]));
      await map!.setGeoJsonSource('stops', _collection([]));
      return;
    }
    await map!.setGeoJsonSource(
      'route',
      _collection([
        for (final l in it.legs)
          {
            'type': 'Feature',
            'geometry': {
              'type': 'LineString',
              'coordinates': [
                for (final p in _legPoints(l)) [p.longitude, p.latitude],
              ],
            },
            'properties': {'walk': !l.transit, 'color': _colorHexFor(it, l)},
          },
      ]),
    );
    await map!.setGeoJsonSource(
      'via',
      _collection([
        for (final l in it.transitLegs)
          for (final st in _viaStops(l))
            _point(st.position, {'color': _colorHexFor(it, l), 'name': titleCase(st.name)}),
      ]),
    );
    await map!.setGeoJsonSource(
      'stops',
      _collection([
        for (final l in it.transitLegs) ...[
          if (!l.onBoard) _point(l.from, {'color': _colorHexFor(it, l)}), // on board: the bus itself
          _point(l.to, {'color': _colorHexFor(it, l)}),
        ],
      ]),
    );
    if (fit) _fitTo([for (final l in it.legs) ...l.points]);
  }

  /// Map area hidden by overlays. The bottom is the sheet's resting height, so
  /// every camera move (fit, center on a leg, recenter) targets the part of the
  /// map you can actually see.
  EdgeInsets _mapInsets() {
    final mq = MediaQuery.of(context);
    // When the sheet covers (almost) everything, keep framing for the
    // half-height sheet: the map is about to be revealed at that size anyway.
    final h = sheet.extent > 0 ? sheet.extent : mq.size.height * 0.5;
    final bottom = math.min(h, mq.size.height * 0.62);
    return EdgeInsets.only(top: mq.padding.top + 64, bottom: bottom);
  }

  /// Whatever the current screen shows on the map.
  List<LatLng> _visibleContent() {
    final it = selected;
    if (it != null) return [for (final l in it.legs) ...l.points];
    if (line?.trip case final t?) return t.points;
    if (to != null) return [if (!_originMissing) from.position, to!.position];
    // Browsing stops: keep the camera where the user put it.
    return const [];
  }

  /// Called when the sheet comes to rest: update the map's insets and reframe.
  Future<void> _onSheetSettled() async {
    final m = map;
    if (m == null || !styleReady) return;
    if (sheetValue == M3EBottomSheetValue.expanded || sheetValue == M3EBottomSheetValue.fullScreen) return;
    // Glide to the new visible area instead of jumping (the inset change
    // itself moves the map's centre)...
    await m.updateContentInsets(_mapInsets(), true);
    final pts = _visibleContent();
    if (pts.isEmpty) return;
    // ...then reframe once that glide is done: starting a camera animation
    // right away would cancel it and bring the jump back.
    await Future<void>.delayed(const Duration(milliseconds: 320));
    if (!mounted) return;
    if (pts.length > 1) {
      _fitTo(pts);
    } else if (pts.length == 1) {
      m.animateCamera(CameraUpdate.newLatLng(pts.first), duration: const Duration(milliseconds: 450));
    }
  }

  void _fitTo(List<LatLng> pts) {
    if (map == null || pts.isEmpty) return;
    var s = pts.first.latitude, n = s, w = pts.first.longitude, e = w;
    for (final p in pts) {
      s = math.min(s, p.latitude);
      n = math.max(n, p.latitude);
      w = math.min(w, p.longitude);
      e = math.max(e, p.longitude);
    }
    // Sheet and status bar are already content insets; this is just breathing room.
    map!.animateCamera(
      CameraUpdate.newLatLngBounds(
        LatLngBounds(southwest: LatLng(s, w), northeast: LatLng(n, e)),
        left: 48,
        right: 48,
        top: 32,
        bottom: 32,
      ),
      duration: const Duration(milliseconds: 600),
    );
  }

  // ---------- actions ----------

  void _setDestination(Place p) {
    _leaving(_View.journeys);
    HapticFeedback.mediumImpact();
    // Routes need room: lift the sheet if it was lowered to just the search bar.
    if (sheetValue == M3EBottomSheetValue.preview) sheet.animateTo(M3EBottomSheetValue.collapsed);
    // A line on screen would hide the journeys: leave it.
    if (line != null) _closeLine();
    _deselect();
    setState(() {
      to = p;
      filterStop = null;
    });
    toSearch.text = p.name;
    _drawNearbyStops();
    _drawEndpoints();
    if (_originMissing) {
      map?.animateCamera(CameraUpdate.newLatLng(p.position), duration: const Duration(milliseconds: 450));
    } else {
      _fitTo([from.position, p.position]);
    }
    _plan();
  }

  Future<void> _setOrigin(Place p) async {
    if (p.isMyLocation) {
      if (here == null) return;
      p = _myLocation(here!);
    }
    _deselect();
    setState(() {
      from = p;
      // On a bus you leave now: a chosen time doesn't apply.
      if (p.onBoard != null) {
        planTime = null;
        planArriveBy = false;
      }
    });
    fromSearch.text = p.name;
    _drawEndpoints();
    if (to != null) _plan();
  }

  void _clearDestination() {
    _deselect();
    setState(() {
      to = null;
      routes = [];
      _routeItineraries = [];
      _tramiteRides = const {};
      _boardCertainty = const {};
      error = null;
    });
    _syncLegTopics(); // nothing left to follow
    _followStretches();
    toSearch.clear();
    _drawNearbyStops();
    _drawEndpoints();
    _refreshArea(silent: true);
  }

  /// Slots of the open journey whose ride the user swiped to: live updates
  /// never change them (see [applyLiveTimes] `pinned`).
  Set<int> _pinnedSlots = {};

  void _select(Itinerary it) {
    HapticFeedback.selectionClick();
    _pinnedSlots = {};
    // A maximized sheet would hide the trip: bring it down so map and legs share the screen.
    if (sheetValue == M3EBottomSheetValue.expanded || sheetValue == M3EBottomSheetValue.fullScreen) {
      sheet.animateTo(M3EBottomSheetValue.collapsed);
    }
    // Rebuild the swipeable trip from the planner's original, with the rides
    // the walk rules replaced still walked by default, and the buses of the
    // other journeys listed that do the same stretch as more to swipe to.
    // With the buses only Tramite's boards have, when they came already.
    // As listed: the same buses (see _journeys), nothing added.
    _openedRides = _tramiteRides;
    final v = openJourneyLive(it, _liveOf, walks: walkCache, policy: appSettings.walkPolicy, when: _planWhen);
    setState(() {
      variants = v;
      // Its buses may already miss a connection (it says so).
      selected = v.feasible ? v.current : v.current.withMissedConnection();
    });
    _syncLegTopics();
    _loadTripPaths(v.current);
    _drawSelected();
    _fetchTripWalks(v, all: true);
  }

  /// Follows on the stream the stretch boards of the listed journeys (see
  /// stretchQueries): every bus of each stretch, kept in [_tramiteRides]
  /// when a board's buses change (the list is made again with them). Asked
  /// from the planner's times, so live updates of the list don't change
  /// what is followed; again with each new list.
  void _followStretches() {
    final now = DateTime.now();
    final queries = stretchQueries(
      _routeItineraries,
      covers: tramite.covers,
      now: now,
      leave: _planWhen.leaveFrom(now),
    );
    final keys = {for (final q in queries) q.key};
    _tramiteRides = {
      for (final e in _tramiteRides.entries)
        if (keys.contains(e.key)) e.key: e.value,
    };
    _stretchTopics.sync({
      for (final q in queries)
        q.topic: (data) {
          if (!mounted) return;
          // Every bus Transitous gave for the journeys.
          final known = [
            for (final it in _routeItineraries)
              for (final x in {it, ?it.base})
                for (final l in x.transitLegs) ...[l, for (final a in l.alternatives) a.ride],
          ];
          final rows = TramiteClient.parseRows(data);
          final rides = stretchRides(q, rows, known);
          final sure = {for (final r in rows) ?r.departure.tripId: r.departure.certainty ?? Certainty.scheduled};
          // Only a new set of buses, or one turning live or back to the
          // timetable, changes the journeys: their live times come from
          // their trips, followed like any ride's.
          bool grey(Certainty? c) => c == null || c == Certainty.scheduled || c == Certainty.noBus;
          final had = _tramiteRides[q.key];
          if (had != null &&
              had.map((l) => l.tripId).join(',') == rides.map((l) => l.tripId).join(',') &&
              sure.entries.every((e) => grey(_boardCertainty[e.key]) == grey(e.value))) {
            return;
          }
          setState(() {
            _boardCertainty = {..._boardCertainty, ...sure};
            _tramiteRides = {..._tramiteRides, q.key: rides};
            _syncLegTopics(); // their trips followed, the list made again
          });
          _openedStretchCame(q.key);
        },
    });
  }

  /// A stretch's buses came while a journey is open: it takes them, once.
  void _openedStretchCame(String key) {
    final v = variants;
    final rides = _tramiteRides[key];
    if (v == null || rides == null || _openedRides.containsKey(key)) return;
    _openedRides = {..._openedRides, key: rides};
    final extra = tramiteRidesOf(v.current, {key: rides});
    if (extra.isEmpty) return;
    final more = openJourneyLive(
      () {
        final more = withAllRides(v.current, const [], extraOf: (_) => extra);
        return withoutGhosts(
          more,
          ghostRides([more], _isLive),
          walks: walkCache,
          policy: appSettings.walkPolicy,
          when: _planWhen,
        );
      }(),
      _liveOf,
      walks: walkCache,
      policy: appSettings.walkPolicy,
      when: _planWhen,
      pinned: _pinnedSlots,
    );
    setState(() {
      variants = more;
      selected = more.feasible ? more.current : more.current.withMissedConnection();
    });
  }

  /// Fetches walking routes the trip shows estimated, and (with [all]) every
  /// leg's walk option for the swipe; then recomposes with real routes.
  Future<void> _fetchTripWalks(TripVariants v, {bool all = false}) async {
    final cache = walkCache;
    if (cache == null) return;
    await cache.fetch([
      ...v.missingWalks,
      if (all)
        for (var s = 0; s < v.slotCount; s++)
          if (v.walkIndex(s) != null) v.slotSpan(s),
    ], max: 8);
    if (!mounted || selected == null) return;
    // Live times may have rebuilt the journey meanwhile: the one open now.
    v = variants ?? v;
    final missed = selected!.missedConnection;
    v.refresh();
    // The real walk turned out too long to make a connection: the other
    // rides fitted around it (unless the live times already break it).
    // A ride you swiped to stays: it is never changed for you.
    if (!v.feasible && !missed) v.refit(_pinnedSlots);
    setState(() => selected = missed && !v.feasible ? v.current.withMissedConnection() : v.current);
    _syncLegTopics();
    _drawSelected(fit: false);
  }

  /// User swiped a leg to another ride: recompose the trip, keep the camera.
  void _swapRide(int slot, int variant) {
    final v = variants;
    if (v == null) return;
    // Every dot gives a journey that works: the other rides move to keep
    // the connections, and are part of your choice too.
    final works = v.choose(slot, variant);
    _pinnedSlots = {..._pinnedSlots, slot, ...v.adapted};
    setState(() => selected = works ? v.current : v.current.withMissedConnection());
    _syncLegTopics();
    _loadTripPaths(v.current);
    _drawSelected(fit: false);
    // A new walk (e.g. two walked legs merged) may need its street route.
    if (v.missingWalks.isNotEmpty) _fetchTripWalks(v);
  }

  void _deselect() {
    if (selected == null) return;
    _pinnedSlots = {};
    setState(() {
      selected = null;
      variants = null;
    });
    tracker.clear();
    _syncLegTopics(); // back to following the whole list
    tripPaths.clear();
    _drawApproach();
    _drawSelected();
  }

  void _recenter() {
    final p = here;
    if (p != null) map?.animateCamera(CameraUpdate.newLatLngZoom(p, 15.5));
  }

  // ---------- search ----------

  /// A search result or favourite: icon by kind, star to (un)favourite. Tap
  /// sets it as origin / destination; from the single search bar
  /// ([fromSearchBar]) a stop opens its departures instead (directions are
  /// one tap away there).
  Widget _placeTile(M3ESearchController c, Place p, {required bool isFrom, bool fromSearchBar = false}) {
    final cs = Theme.of(context).colorScheme;
    final isStop = p.kind == PlaceKind.stop;
    return ListTile(
      leading: isStop
          ? Icon(Icons.directions_bus_filled_rounded, color: cs.primary)
          : Icon(p.kind == PlaceKind.address ? Icons.home_outlined : Icons.place_outlined, color: cs.onSurfaceVariant),
      title: Text(p.name),
      subtitle: Text(
        [
          if (isStop && p.stopId != null) stopCodeFromId(p.stopId!),
          placeKindLabel(context.l10n, p.kind),
          ?p.subtitle,
        ].join(' · '),
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
      ),
      trailing: ListenableBuilder(
        listenable: favorites,
        builder: (context, _) {
          final fav = favorites.isFavorite(p);
          return M3EIconButton(
            icon: Icon(fav ? Icons.star_rounded : Icons.star_outline_rounded, color: fav ? cs.primary : null),
            tooltip: fav ? context.l10n.removeFavourite : context.l10n.addFavourite,
            variant: M3EIconButtonVariant.standard,
            onPressed: () async {
              HapticFeedback.selectionClick();
              final place = await _located(p);
              if (place != null) favorites.toggle(place);
            },
          );
        },
      ),
      onTap: () async {
        if (fromSearchBar && isStop && p.stopId != null) {
          c.closeView(to?.name ?? '');
          _openStopTimetable(p);
          return;
        }
        c.closeView(p.name);
        final place = await _located(p);
        if (place == null || !mounted) return;
        isFrom ? _setOrigin(place) : _setDestination(place);
      },
    );
  }

  /// [p] with its position: a search suggestion is located first. Null
  /// (and a message) when that fails.
  Future<Place?> _located(Place p) async {
    if (!p.needsLocating) return p;
    if (backend.places case final PlaceLocator locator) {
      final l = context.l10n;
      final messenger = ScaffoldMessenger.of(context);
      try {
        return await locator.locate(p);
      } catch (e) {
        messenger.showSnackBar(SnackBar(content: Text(l.searchFailed('$e'))));
        return null;
      }
    }
    return p;
  }

  /// The geocoder returns one result per stop *name*; the pole across the
  /// road (other direction) has the same name and is left out. For the first
  /// few bus/tram stop results, look up same-name stops within ~150 m (one
  /// small area request each, in parallel) and list each right after it.
  Future<List<Place>> _withTwinStops(List<Place> results) async {
    final candidates = results
        .where((p) => p.kind == PlaceKind.stop && !p.station && p.stopId != null)
        .take(5)
        .toList();
    final twins = <String, List<Place>>{};
    await Future.wait(
      candidates.map((p) async {
        try {
          const dLat = 0.0014, dLon = 0.0019; // ~150 m
          final near = await backend.stops.stopsInArea(
            LatLngBounds(
              southwest: LatLng(p.position.latitude - dLat, p.position.longitude - dLon),
              northeast: LatLng(p.position.latitude + dLat, p.position.longitude + dLon),
            ),
            from: p.position,
          );
          twins[p.stopId!] = [
            for (final s in near)
              if (s.id != p.stopId && s.name.toUpperCase() == p.name.toUpperCase())
                Place(name: s.name, subtitle: p.subtitle, position: s.position, kind: PlaceKind.stop, stopId: s.id),
          ];
        } catch (_) {
          // no twins: the single result stays
        }
      }),
    );
    return [
      for (final p in results) ...[p, ...?twins[p.stopId]],
    ];
  }

  /// The line search on a Tramite that doesn't group lines: the lines
  /// numbered [q] with buses running right now, one per source of
  /// [sources], nearest to [center] first.
  Future<void> _searchLinesByNumber(
    M3ESearchController c,
    String q,
    LatLng center,
    List<String> sources,
    List<Widget> items,
  ) async {
    final l = context.l10n;
    final found = await Future.wait([
      for (final p in sources)
        // A friendly name ("MA") finds its line ("MEA").
        if (TramiteClient.lineId(p, lineOverrides.lineOfFriendlyName(p, q) ?? q) case final id)
          tramite
              .lineVehicles(id)
              .then((buses) => (id: id, buses: buses))
              .catchError((Object _) => (id: '', buses: <({Vehicle vehicle, String? color})>[])),
    ]);
    if (c.text.trim() != q) return;
    double nearest(List<({Vehicle vehicle, String? color})> buses) =>
        buses.map((b) => distanceMeters(b.vehicle.position, center)).reduce(math.min);
    final lines = found.where((f) => f.buses.isNotEmpty).toList()
      ..sort((a, b) => nearest(a.buses).compareTo(nearest(b.buses)));
    for (final (:id, :buses) in lines) {
      final first = buses.first.vehicle;
      final name = first.routeShortName ?? q;
      final colors = lineColors(mode: first.mode, line: name, id: id, color: buses.first.color);
      items.add(
        ListTile(
          leading: LinePill.of(
            line: lineName(name, id: id),
            mode: first.mode,
            colors: colors,
          ),
          title: Text(l.lineName(lineName(name, id: id))),
          subtitle: Text(l.busesLive(buses.length)),
          onTap: () {
            c.closeView('');
            _openLine(name: name, mode: first.mode, lineId: id);
          },
        ),
      );
    }
  }

  /// [fromSearchBar]: the destination field while it is the single search
  /// bar (see [_placeTile]).
  Future<Iterable<Widget>> _suggestions(
    M3ESearchController c, {
    required bool isFrom,
    bool fromSearchBar = false,
  }) async {
    final q = c.text.trim();
    final cs = Theme.of(context).colorScheme;
    final l = context.l10n; // also after the awaits below
    final items = <Widget>[
      if (isFrom && here != null)
        ListTile(
          leading: Icon(Icons.my_location_rounded, color: cs.primary),
          title: Text(context.l10n.myLocation),
          onTap: () {
            c.closeView(context.l10n.myLocation);
            _setOrigin(_myLocation(here ?? _fallback.position));
          },
        ),
    ];
    // Nothing typed yet (empty, or still the field's current value):
    // favourites, as Stops and Destinations.
    if (q.isEmpty || q == context.l10n.myLocation || q == to?.name || (isFrom && q == from.name)) {
      for (final (title, list) in [
        (context.l10n.favouriteStops, favorites.stops),
        (context.l10n.favouriteDestinations, favorites.destinations),
      ]) {
        if (list.isEmpty) continue;
        items.add(_SuggestionHeader(title));
        items.addAll(list.map((p) => _placeTile(c, p, isFrom: isFrom, fromSearchBar: fromSearchBar)));
      }
      return items;
    }
    await Future<void>.delayed(const Duration(milliseconds: 250));
    if (c.text.trim() != q) return items; // a newer query is on its way
    // A line ("492", "n6", a friendly name like "MA"): one row per
    // destination of each line with that number with a stop near the map's
    // centre (the city on screen; others' "11" aren't shown), nearest line
    // first. A Tramite that doesn't group lines: the lines with buses
    // running right now, by number, per source whose area holds the centre.
    final center = map?.cameraPosition?.target ?? here ?? _fallback.position;
    // A ride number ("12633"): today's trains with it, wherever the map
    // is (asked alongside the line, shown after it).
    final byNumber = !isFrom && RegExp(r'^\d{3,6}$').hasMatch(q) && tramite.prefixes.any(kTripNumberFeeds.contains)
        ? tramite.tripsByNumber(q).catchError((Object _) => <TramiteTrip>[])
        : null;
    final sources = tramite.prefixesAt(center);
    if (!isFrom && q.length <= 6 && !q.contains(' ') && backend.trips != null && sources.isNotEmpty) {
      List<LineInfo>? near;
      try {
        near = await tramite.linesNear(q, center);
      } on TramiteException catch (e) {
        near = e.status == 404 ? null : const [];
      } catch (_) {
        near = const [];
      }
      if (c.text.trim() != q) return items;
      if (near != null) {
        // Each line's buses, to count them by destination.
        final buses = {
          for (final f in await Future.wait([
            for (final l in near)
              if (l.vehicles > 0)
                tramite
                    .lineVehicles(l.lineId)
                    .then((b) => (id: l.lineId, buses: [for (final v in b) v.vehicle]))
                    .catchError((Object _) => (id: l.lineId, buses: <Vehicle>[])),
          ]))
            f.id: f.buses,
        };
        if (c.text.trim() != q) return items;
        for (final (line: info, :destination, buses: count) in lineSearchRows(near, buses)) {
          final name = lineName(info.number, id: info.lineId);
          items.add(
            ListTile(
              leading: LinePill.of(line: name, mode: info.mode, colors: info.colors),
              title: Text(l.lineToward(name, titleCase(destination.name))),
              subtitle: Text(count > 0 ? l.busesLive(count) : l.noBusLive),
              onTap: () {
                c.closeView('');
                _openLine(
                  name: info.number,
                  mode: info.mode,
                  lineId: info.lineId,
                  destinationId: destination.id,
                  destinations: info.withAlong(destination.id),
                );
              },
            ),
          );
        }
      } else {
        await _searchLinesByNumber(c, q, center, sources, items);
      }
    }
    if (byNumber != null) {
      final rides = (await byNumber).where((t) => showsTripNumber(t.backendTripId) && t.stops.isNotEmpty);
      if (c.text.trim() != q) return items;
      for (final t in rides) {
        final first = t.stops.first, last = t.stops.last;
        items.add(
          ListTile(
            leading: LinePill.of(
              line: t.line.split(' ').first,
              mode: t.mode,
              colors: lineColors(mode: t.mode, line: t.line, id: t.backendTripId, color: t.color),
            ),
            title: Text(t.line),
            subtitle: Text(
              '${titleCase(first.name)} ${hm(first.scheduledDeparture)} → ${titleCase(last.name)} ${hm(last.scheduledArrival)}',
            ),
            onTap: () {
              c.closeView('');
              _openLine(
                name: t.line,
                mode: t.mode,
                tripId: t.backendTripId,
                hint: (stopId: first.stopId, at: first.scheduledDeparture),
              );
            },
          ),
        );
      }
    }
    if (q.length < 2) return items;
    try {
      // Around the map's centre (the city on screen), as the line search.
      final ranked = rankByProximity(await backend.places.search(q, near: center), center);
      // A typed stop number means that exact pole: no twins then.
      final results = RegExp(r'^\d+$').hasMatch(q) ? ranked : await _withTwinStops(ranked);
      if (c.text.trim() != q) return items;
      // Stops are distinct by stop id (each pole is one direction); other
      // results drop exact duplicates (same name and label).
      final seen = <String>{};
      // A list: walked twice (tiles, credits), and the filter adds to [seen].
      final unique = results.where((p) => seen.add(p.stopId ?? '${p.name}|${p.subtitle}')).toList();
      // Stop names come in capitals; addresses and places as written.
      items.addAll(
        unique.map(
          (p) => _placeTile(
            c,
            p.kind != PlaceKind.stop
                ? p
                : Place(
                    name: titleCase(p.name),
                    subtitle: p.subtitle,
                    position: p.position,
                    kind: p.kind,
                    stopId: p.stopId,
                    station: p.station,
                  ),
            isFrom: isFrom,
            fromSearchBar: fromSearchBar,
          ),
        ),
      );
      // Credit the place search where its data is shown, as it requires.
      for (final credit in {for (final p in unique) ?p.credit}) {
        items.add(_SearchCredit(credit));
      }
    } catch (e) {
      items.add(ListTile(title: Text(l.searchFailed('$e'))));
    }
    return items;
  }

  /// The picker opens (From and time rows) as soon as the sheet is past
  /// halfway between its initial height (half the screen) and the top,
  /// while it is still rising, instead of once it has settled; it closes
  /// on the way down past the same point.
  Widget _searchArea() => ValueListenableBuilder<double>(
    valueListenable: _sheetTop,
    builder: (context, top, _) {
      final h = MediaQuery.sizeOf(context).height;
      final highest = h - math.max(72.0, MediaQuery.paddingOf(context).top); // the sheet's top margin
      return _routePicker(expanded: top > (h * 0.5 + highest) / 2);
    },
  );

  Widget _routePicker({required bool expanded}) {
    return RoutePicker(
      expanded: expanded,
      fromSearch: fromSearch,
      toSearch: toSearch,
      fromLabel: from.name,
      toLabel: to?.name,
      fromIsMyLocation: from.isMyLocation,
      fromMissing: _originMissing && to != null,
      fromSuggestions: (_, c) => _suggestions(c, isFrom: true),
      // Collapsed with no destination: the single search bar.
      toSuggestions: (_, c) => _suggestions(c, isFrom: false, fromSearchBar: !expanded && to == null),
      planTime: _planWhen,
      timeLocked: from.onBoard != null,
      onTimeLocked: () => ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(SnackBar(content: Text(context.l10n.timeUnavailableOnBoard))),
      onOpen: () => sheet.animateTo(M3EBottomSheetValue.expanded),
      onPlanTimeChanged: (p) {
        setState(() {
          planTime = p.time;
          planArriveBy = p.arriveBy;
        });
        _plan();
      },
      onClear: _clearDestination,
      onSwap: _originMissing ? null : _swap,
    );
  }

  void _swap() {
    final dest = to;
    // A bus you're on can't be where you go.
    if (dest == null || from.onBoard != null || _originMissing) return;
    final origin = from;
    _deselect();
    setState(() {
      from = dest;
      to = origin;
    });
    fromSearch.text = dest.name;
    toSearch.text = origin.name;
    _drawEndpoints();
    _plan();
  }

  // ---------- UI ----------

  @override
  Widget build(BuildContext context) {
    // Content changes can change the sheet's height too.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _followSheet();
    });
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final cs = Theme.of(context).colorScheme;
    return PopScope(
      canPop: selected == null && to == null && line == null && filterStop == null,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) _goBack();
      },
      child: AnnotatedRegion<SystemUiOverlayStyle>(
        value: (isDark ? SystemUiOverlayStyle.light : SystemUiOverlayStyle.dark).copyWith(
          statusBarColor: Colors.transparent,
          systemNavigationBarColor: Colors.transparent,
        ),
        child: Scaffold(
          backgroundColor: cs.surface,
          body: Stack(
            children: [
              MapLibreMap(
                key: ValueKey(isDark),
                styleString: isDark ? kMapStyleDark : kMapStyleLight,
                initialCameraPosition: CameraPosition(target: here ?? _fallback.position, zoom: 15.5),
                onMapCreated: (c) {
                  map = c;
                  if (_lastFix case final f?) _showWebPuck(f); // a new map (e.g. dark mode)
                  styleReady = false;
                  _badged = null; // nor a cone filter
                },
                onStyleLoadedCallback: _onStyleLoaded,
                onCameraIdle: _onCameraIdle,
                // Zooming changes which buses are dots: their cones follow.
                onCameraMove: (_) => _checkCones(),
                // Keeps controller.cameraPosition (centre, zoom) current; the
                // area logic reads it after every move.
                trackCameraPosition: true,
                onMapLongClick: _onMapLongClick,
                myLocationEnabled: locationGranted,
                // Which way the phone faces: MapLibre's own heading marker on
                // the location dot (Android, iOS; nothing on web).
                myLocationRenderMode: locationGranted && !kIsWeb
                    ? MyLocationRenderMode.compass
                    : MyLocationRenderMode.normal,
                // On web the platform source is MapLibre's GeolocateControl, which
                // brings its own button; feed it Geolocator's fixes instead.
                locationSource: kIsWeb ? const ManualLocationSource() : const PlatformLocationSource(),
                compassEnabled: false,
                attributionEnabled: false, // replaced by MapCredit
              ),
              // Credit and center button: in the bottom corners when the sheet
              // leaves room beside it (wide screens), else right above it.
              ValueListenableBuilder<double>(
                valueListenable: _sheetTop,
                builder: (context, top, child) {
                  final size = MediaQuery.sizeOf(context);
                  if ((size.width - math.min(size.width, kSheetMaxWidth)) / 2 >= _kCornerSpace) {
                    return Positioned(left: 0, right: 0, bottom: MediaQuery.paddingOf(context).bottom, child: child!);
                  }
                  return top > size.height * 0.6
                      ? const SizedBox.shrink() // sheet up: nothing to sit on
                      : Positioned(left: 0, right: 0, bottom: top, child: child!);
                },
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(4, 0, 12, 8),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.end,
                    children: [
                      const MapCredit(),
                      const Spacer(),
                      if (here != null)
                        AnimatedScale(
                          scale: _centeredOnMe ? 0 : 1,
                          duration: const Duration(milliseconds: 250),
                          curve: Curves.easeOutBack,
                          child: _PointerShield(
                            child: M3EIconButton(
                              icon: const Icon(Icons.my_location_rounded),
                              tooltip: context.l10n.myLocation,
                              variant: M3EIconButtonVariant.tonal,
                              size: M3EIconButtonSize.md,
                              onPressed: _centeredOnMe ? null : _recenter,
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
              ),
              // Settings, top left; not while the on-board toolbar is up there.
              if (from.onBoard == null && _boardQuestion == null && _boarding == null)
                SafeArea(
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(12, 8, 0, 0),
                    child: _PointerShield(
                      child: M3EIconButton(
                        icon: const Icon(Icons.person_rounded),
                        tooltip: context.l10n.settingsTitle,
                        variant: M3EIconButtonVariant.tonal,
                        size: M3EIconButtonSize.md,
                        onPressed: _openSettings,
                      ),
                    ),
                  ),
                ),
              // On board (or asked whether you are): floating toolbar on top.
              if (from.onBoard case final ride?)
                Positioned.fill(
                  // (The toolbar's own safeArea flag leaves it under the status bar.)
                  child: SafeArea(
                    child: OnBoardBar(
                      line: lineName(ride.line),
                      mode: ride.mode,
                      headsign: ride.headsign,
                      onLeave: _leaveBoard,
                    ),
                  ),
                )
              else if (_boarding case final b?)
                Positioned.fill(
                  child: SafeArea(
                    child: BoardLoadingBar(mode: b.vehicle.mode, onCancel: _cancelBoarding),
                  ),
                )
              else if (_boardQuestion case final q?)
                Positioned.fill(
                  child: SafeArea(
                    child: BoardQuestionBar(
                      line: lineName(q.vehicle.routeShortName ?? '', id: q.vehicle.backendTripId),
                      mode: q.vehicle.mode,
                      onYes: () => _answerBoarding(true),
                      onNo: () => _answerBoarding(false),
                    ),
                  ),
                ),
              // Web: the map is a DOM element under Flutter's canvas and would
              // also get the pointer events meant for the sheet (dragging it
              // panned the map). An empty element over the map, where the sheet
              // is, takes them instead; they still reach Flutter.
              if (kIsWeb)
                ValueListenableBuilder<double>(
                  valueListenable: _sheetTop,
                  builder: (context, top, _) {
                    final w = MediaQuery.sizeOf(context).width;
                    return Positioned(
                      left: (w - math.min(w, kSheetMaxWidth)) / 2,
                      width: math.min(w, kSheetMaxWidth),
                      bottom: 0,
                      height: top,
                      child: const _PointerShield(),
                    );
                  },
                ),
              Positioned.fill(
                // Touching the sheet may drag it: follow its height meanwhile.
                child: Listener(
                  onPointerDown: (_) {
                    _sheetTouched = true;
                    _followSheet();
                  },
                  onPointerUp: (_) => _sheetTouched = false,
                  onPointerCancel: (_) => _sheetTouched = false,
                  child: M3EBottomSheet.standard(
                    controller: sheet,
                    // Nothing to reveal when only the search bar is shown.
                    enableDrag: !_onlySearchBar,
                    previewHeight: kSheetPeek + MediaQuery.paddingOf(context).bottom,
                    initialValue: M3EBottomSheetValue.collapsed,
                    onValueChanged: (v) {
                      setState(() => sheetValue = v);
                      _onSheetSettled();
                    },
                    child: NotificationListener<ScrollNotification>(
                      onNotification: (n) {
                        if (n.depth != 0) return false;
                        _directionsFab.handleScrollNotification(n);
                        if (n is ScrollEndNotification && n.metrics.pixels <= n.metrics.minScrollExtent) {
                          _directionsFab.expand(); // back at the top: label again
                        }
                        return false;
                      },
                      child: CustomScrollView(
                        key: _sheetScrollKey,
                        slivers: [
                          if (selected == null && line == null && filterStop == null)
                            SliverToBoxAdapter(child: _searchArea()),
                          ..._content(),
                          // The floating Directions button must not hide the last row.
                          SliverToBoxAdapter(
                            child: SizedBox(
                              height:
                                  24 + MediaQuery.paddingOf(context).bottom + (_stopDirections != null ? kFabRoom : 0),
                            ),
                          ),
                          // The sheet keeps its full height and slides down below
                          // the screen when lower: room for the part out of sight,
                          // so the last rows can still be scrolled up into view.
                          ValueListenableBuilder<double>(
                            valueListenable: _sheetTop,
                            builder: (context, _, _) =>
                                SliverToBoxAdapter(child: SizedBox(height: _sheetBelowScreen())),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
              // Stop view: Directions to the stop, floating at the bottom
              // right of the sheet. Not at the sheet's lowest height, where
              // it would sit on the stop's name.
              if (_stopDirections case final dest? when sheetValue != M3EBottomSheetValue.preview)
                Positioned(
                  right:
                      (MediaQuery.sizeOf(context).width - math.min(MediaQuery.sizeOf(context).width, kSheetMaxWidth)) /
                          2 +
                      16,
                  bottom: MediaQuery.paddingOf(context).bottom + 16,
                  child: M3EExtendedFab(
                    label: context.l10n.directions,
                    icon: const Icon(Icons.directions_rounded),
                    controller: _directionsFab,
                    appear: true,
                    onPressed: () => _setDestination(dest),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }

  /// How sure a journey's times are, by its rides:
  ///  * live: every ride is on its way or waiting to start (green, yellow);
  ///    the metro counts as live (no feed, but frequent and reliable);
  ///  * predicted: some ride's time is our estimate (purple);
  ///  * scheduled: the rest (some ride is timetable only).
  String _journeyKind(Itinerary it) {
    if (it.walkOnly) return 'walk';
    final sure = [
      for (final l in it.transitLegs) l.mode == 'SUBWAY' ? Certainty.moving : _certainty(l.realtime, l.tripId),
    ];
    if (sure.every((c) => c == Certainty.moving || c == Certainty.waiting)) return 'live';
    if (sure.any((c) => c == Certainty.estimated || c == Certainty.returning)) return 'predicted';
    return 'scheduled';
  }

  /// Like [_certainty], also from the buses on the map (the line view's,
  /// whose trips aren't rides of a journey): live with its bus seen is on
  /// its way, or waiting while the bus hasn't started.
  Certainty _trackedCertainty(bool realtime, String? tripId) {
    final bus = tripId == null ? null : tracker.buses[tripId]?.vehicle;
    if (realtime && bus != null && _legTrips[tripId] == null) return bus.started ? Certainty.moving : Certainty.waiting;
    return _certainty(realtime, tripId);
  }

  /// Zoomed out on the stops view: the sheet holds just the search bar.
  bool get _onlySearchBar => selected == null && to == null && line == null && filterStop == null && zoomedOut;

  List<Widget> _content() {
    if (line case final l?) {
      return lineSlivers(
        context,
        l,
        color: hexColor(l.colors.color),
        liveBuses: _lineTopics.topics.isEmpty ? null : tracker.buses.length,
        certainty: l.live?.certainty ?? _trackedCertainty(l.trip?.realtime ?? false, MotisClient.rawTripId(l.tripId)),
        onBack: _goBack,
        onSwitchDirection: _lineSwitch(l),
        switchOpensPanel: l.info != null && destinationSwitch(l.info!) == DestinationSwitch.panel,
        onStopTap: _openLineStop,
        // The tapped trip's bus, placed by its own stop sequence when its
        // trip is the stop list.
        bus: l.usualId == null ? tracker.buses[MotisClient.rawTripId(l.tripId)]?.vehicle : null,
        others: [for (final b in tracker.buses.values) b.vehicle],
      );
    }
    if (selected != null) return _tripSlivers(selected!);
    if (to != null) return _routeSlivers();
    if (zoomedOut && filterStop == null) return const []; // only the search bar
    return _nearbySlivers();
  }

  Widget _errorBox(String e) => SliverToBoxAdapter(
    child: Padding(
      padding: const EdgeInsets.all(24),
      child: Text(e, style: TextStyle(color: Theme.of(context).colorScheme.error)),
    ),
  );

  /// Top of the stop view: back to the view it was opened from, the stop's
  /// name, number and distance, and its star. Directions float at the
  /// bottom of the sheet (see [_stopDirections]).
  Widget _stopHeader(Stop stop) {
    final cs = Theme.of(context).colorScheme;
    final tt = Theme.of(context).textTheme;
    final away = here == null ? null : distanceMeters(here!, stop.position);
    final place = Place(name: titleCase(stop.name), position: stop.position, kind: PlaceKind.stop, stopId: stop.id);
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 0, 12, 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              M3EIconButton(
                icon: const Icon(Icons.arrow_back_rounded),
                tooltip: context.l10n.back,
                variant: M3EIconButtonVariant.standard,
                onPressed: _goBack,
              ),
              const SizedBox(width: 4),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      titleCase(stop.name),
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: emphasized(context).titleMedium.copyWith(color: cs.onSurface),
                    ),
                    Text(
                      [context.l10n.stopNumber(stop.code), if (away != null) _distanceLabel(away)].join(' · '),
                      style: tt.labelMedium?.copyWith(color: cs.onSurfaceVariant),
                    ),
                  ],
                ),
              ),
              if (nearbyLoading && nearby.isNotEmpty)
                const Padding(
                  padding: EdgeInsets.symmetric(horizontal: 8),
                  child: SizedBox(width: 24, height: 24, child: M3ELoadingIndicator(size: 24)),
                ),
              const CertaintyLegendButton(),
              // Favourite this exact stop (same store as the stars in search).
              ListenableBuilder(
                listenable: favorites,
                builder: (context, _) {
                  final fav = favorites.isFavorite(place);
                  return M3EIconButton(
                    icon: Icon(fav ? Icons.star_rounded : Icons.star_outline_rounded, color: fav ? cs.primary : null),
                    tooltip: fav ? context.l10n.removeFavourite : context.l10n.addFavourite,
                    variant: M3EIconButtonVariant.standard,
                    onPressed: () {
                      HapticFeedback.selectionClick();
                      favorites.toggle(place);
                    },
                  );
                },
              ),
            ],
          ),
        ],
      ),
    );
  }

  /// Where the floating Directions button of the stop view goes: the stop,
  /// when it's not where you are; else null (no button).
  Place? get _stopDirections {
    final stop = filterStop, me = here;
    if (stop == null || line != null || to != null || me == null) return null;
    if (distanceMeters(me, stop.position) <= kStopDirectionsMeters) return null;
    return Place(name: titleCase(stop.name), position: stop.position, kind: PlaceKind.stop, stopId: stop.id);
  }

  /// "650 m", "1.2 km" (in the app's language).
  String _distanceLabel(double meters) => meters < 1000
      ? context.l10n.distanceMeters(meters.round())
      : context.l10n.distanceKm((meters / 1000).toStringAsFixed(1).replaceAll('.', context.l10n.decimalSeparator));

  List<Widget> _nearbySlivers() {
    return [
      if (filterStop case final stop?)
        SliverToBoxAdapter(child: _stopHeader(stop))
      else
        SliverToBoxAdapter(
          child: SheetSectionHeader(
            areaMode
                ? context.l10n.departuresInArea
                : here == null
                ? context.l10n.departuresNearTermini
                : context.l10n.departuresNearYou,
            trailing: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (nearbyLoading && nearby.isNotEmpty)
                  const Padding(
                    padding: EdgeInsets.symmetric(horizontal: 8),
                    child: SizedBox(width: 24, height: 24, child: M3ELoadingIndicator(size: 24)),
                  ),
                const CertaintyLegendButton(),
              ],
            ),
          ),
        ),
      if (error != null) _errorBox(error!),
      if (nearbyLoading && nearby.isEmpty)
        SliverToBoxAdapter(
          child: SheetLoading(label: filterStop != null ? context.l10n.loadingDepartures : context.l10n.findingStops),
        )
      else if (nearby.isEmpty)
        SliverToBoxAdapter(
          child: Padding(
            padding: const EdgeInsets.all(24),
            child: Text(
              filterStop != null
                  ? context.l10n.noDeparturesFromStop
                  : nearbyStops.isEmpty
                  ? context.l10n.noStopsInArea
                  : context.l10n.noDeparturesHere,
            ),
          ),
        )
      else ...[
        // Live first (backed by a real bus: on its way, parked, or coming
        // back around), then timetable-only; each keeps the soonest-first
        // order.
        for (final (live, list) in [
          (true, nearby.where((r) => !_depCertainty(r.next.first).timetable).toList()),
          (false, nearby.where((r) => _depCertainty(r.next.first).timetable).toList()),
        ])
          if (list.isNotEmpty) ...[
            SliverToBoxAdapter(
              child: RouteSectionLabel(live: live, count: list.length),
            ),
            M3EList.sliver(
              margin: const EdgeInsets.symmetric(horizontal: 16),
              itemCount: list.length,
              itemBuilder: (_, i) => NearbyDepartureRow(
                row: list[i],
                certainty: _depCertainty(list[i].next.first),
                showStop: filterStop == null,
              ),
              onTap: (i) {
                final d = list[i].next.first;
                _openLine(
                  name: list[i].line,
                  mode: list[i].mode,
                  tripId: d.backendTripId,
                  lineId: d.lineId,
                  destinationId: d.destinationId,
                  hint: d.stopId == null ? null : (stopId: d.stopId!, at: d.time),
                );
              },
            ),
          ],
      ],
    ];
  }

  List<Widget> _routeSlivers() {
    if (_originMissing) {
      return [
        SliverToBoxAdapter(
          child: Padding(
            padding: const EdgeInsets.all(24),
            child: Text(
              context.l10n.chooseOriginForJourneys,
              textAlign: TextAlign.center,
              style: TextStyle(color: Theme.of(context).colorScheme.onSurfaceVariant),
            ),
          ),
        ),
      ];
    }
    return [
      SliverToBoxAdapter(
        child: SheetSectionHeader(
          context.l10n.routesByArrival(routes.where((g) => g.hiddenBecause == null).length),
          trailing: planning && routes.isNotEmpty
              ? const SizedBox(width: 24, height: 24, child: M3ELoadingIndicator(size: 24))
              : M3EIconButton(
                  icon: const Icon(Icons.refresh_rounded),
                  tooltip: context.l10n.refresh,
                  variant: M3EIconButtonVariant.standard,
                  onPressed: planning ? null : () => _plan(),
                ),
        ),
      ),
      if (error != null) _errorBox(error!),
      if (planning && routes.isEmpty)
        SliverToBoxAdapter(child: SheetLoading(label: context.l10n.comparingRoutes))
      else ...[
        // Walking suggested ("Faster on foot") first, then the journeys by
        // bus (each bus shows how sure its time is), then walking when it
        // isn't competitive; each list keeps the ranking order.
        for (final (label, list) in [
          (null, routes.where((g) => g.tags.contains(RouteTag.onFoot)).toList()),
          ('transit', _shown()),
          ('walk', routes.where((g) => g.isWalk && !g.tags.contains(RouteTag.onFoot)).toList()),
        ])
          if (list.isNotEmpty || (label == 'transit' && _hidden().isNotEmpty)) ...[
            if (label == 'walk')
              SliverToBoxAdapter(child: RouteSectionLabel(live: false, onFoot: true, count: list.length))
            else
              const SliverToBoxAdapter(child: SizedBox(height: 4)),
            _routeList(list, label == 'transit' ? _hidden() : const []),
          ],
      ],
    ];
  }

  /// Journeys by bus listed normally.
  List<RouteGroup> _shown() => routes.where((g) => !g.isWalk && g.hiddenBecause == null).toList();

  /// Journeys by bus under "show more" (see checkStayingOn and
  /// RouteSearch.group).
  List<RouteGroup> _hidden() => routes.where((g) => !g.isWalk && g.hiddenBecause != null).toList();

  /// A section's journeys; those staying on a bus would beat, or that
  /// save little walking, end in one expandable "N more journeys" item,
  /// each saying why.
  Widget _routeList(List<RouteGroup> list, List<RouteGroup> hidden) {
    Widget row(RouteGroup g) => RouteGroupRow(
      group: g,
      colorFor: _colorFor,
      certaintyFor: (l) => _certainty(l.realtime, l.tripId),
      // The lines its swipe offers (other journeys' buses included).
      lines: g.isWalk ? null : swipeLines(g.best),
    );
    return M3EList.sliver(
      margin: const EdgeInsets.symmetric(horizontal: 16),
      itemCount: list.length + (hidden.isEmpty ? 0 : 1),
      itemBuilder: (context, i) {
        if (i < list.length) return row(list[i]);
        final cs = Theme.of(context).colorScheme;
        return M3EListItem(
          headline: context.l10n.moreJourneys(hidden.length),
          leading: const Icon(Icons.unfold_more_rounded),
          expanded: M3EExpandableExpanded.list(
            M3EList(
              embedded: true,
              itemCount: hidden.length,
              itemBuilder: (context, j) => Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Padding(
                    padding: const EdgeInsets.fromLTRB(20, 14, 20, 0),
                    child: Row(
                      children: [
                        Icon(
                          switch (hidden[j].hiddenBecause) {
                            LittleWalkSaved() => Icons.directions_walk_rounded,
                            FarFromBestArrival() => Icons.schedule_rounded,
                            _ => Icons.event_seat_rounded,
                          },
                          size: 16,
                          color: cs.onSurfaceVariant,
                        ),
                        const SizedBox(width: 6),
                        Flexible(
                          child: Text(switch (hidden[j].hiddenBecause!) {
                            StayOnReason r => context.l10n.hiddenJourneyReason(
                              lineName(r.line),
                              hm(r.arrival),
                              r.changesSaved,
                            ),
                            LittleWalkSaved r => context.l10n.littleWalkSavedReason(
                              r.walk.inMinutes,
                              r.saved.inMinutes,
                            ), // as the list shows minutes
                            MoreChangesThanLive r => context.l10n.moreChangesThanLiveReason(
                              r.lines,
                              hm(r.arrival),
                              r.changesSaved,
                            ),
                            FarFromBestArrival r =>
                              r.arriveBy
                                  ? context.l10n.arrivesTooEarlyReason(hm(r.best))
                                  : context.l10n.arrivesTooLateReason(hm(r.best)),
                          }, style: Theme.of(context).textTheme.labelMedium?.copyWith(color: cs.onSurfaceVariant)),
                        ),
                      ],
                    ),
                  ),
                  row(hidden[j]),
                ],
              ),
              onTap: (j) => _select(hidden[j].best),
            ),
          ),
        );
      },
      onTap: (i) {
        if (i < list.length) _select(list[i].best);
      },
    );
  }

  /// The line under a selected journey's header: how many of its rides
  /// have their bus on the map.
  String _tripStatus(Itinerary it, int? feedAge) {
    final l = context.l10n;
    if (it.transitLegs.isEmpty) return l.tripWalkingOnly;
    final covered = it.transitLegs.where((leg) => tramite.covers(leg.backendTripId)).length;
    if (covered == 0) return l.tripNoLivePositions;
    if (!live.connected.value) return l.tripLivePositionsUnavailable;
    return [
      l.tripTracking(tracker.buses.length, covered),
      if (feedAge != null) l.tripPositionsAge(feedAge),
    ].join(' · ');
  }

  /// On the bus you're on: how many stops before the one you get off at,
  /// by where Tramite sees the bus now. Null otherwise (the leg's own count).
  int? _stopsLeft(Leg l) {
    final trip = l.onBoard ? _legTrips[l.tripId] : null;
    final seq = trip?.busSequence;
    if (trip == null || seq == null) return null;
    final ahead = trip.stops.indexWhere((s) => s.sequence >= seq);
    final off = ahead < 0 ? null : trip.visit(l.toStopId, l.scheduledEnd, from: ahead, arrival: true);
    return off == null ? null : off - ahead;
  }

  List<Widget> _tripSlivers(Itinerary it) {
    final cs = Theme.of(context).colorScheme;
    final tt = Theme.of(context).textTheme;
    final feedAge = tracker.lastFeed == null ? null : DateTime.now().difference(tracker.lastFeed!).inSeconds;
    return [
      SliverToBoxAdapter(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(12, 0, 24, 8),
          child: Row(
            children: [
              M3EIconButton(
                icon: const Icon(Icons.arrow_back_rounded),
                tooltip: context.l10n.backToRoutes,
                variant: M3EIconButtonVariant.standard,
                onPressed: _deselect,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Semantics(
                      label: context.l10n.fromToSemantics(hm(it.start), hm(it.end)),
                      excludeSemantics: true,
                      child: Row(
                        children: [
                          Text(hm(it.start), style: emphasized(context).headlineSmall.copyWith(color: cs.onSurface)),
                          Padding(
                            padding: const EdgeInsets.symmetric(horizontal: 6),
                            child: Icon(Icons.arrow_forward_rounded, size: 22, color: cs.onSurfaceVariant),
                          ),
                          Text(hm(it.end), style: emphasized(context).headlineSmall.copyWith(color: cs.onSurface)),
                        ],
                      ),
                    ),
                    Text(
                      context.l10n.tripSummary(it.duration.inMinutes, it.transfers, to?.name ?? ''),
                      overflow: TextOverflow.ellipsis,
                      style: tt.bodyMedium?.copyWith(color: cs.onSurfaceVariant),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
      SliverToBoxAdapter(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(24, 0, 24, 12),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(_tripStatus(it, feedAge), style: tt.labelMedium?.copyWith(color: cs.onSurfaceVariant)),
              // Its times can't be made any more (a missed connection, or the
              // first stop out of reach): the next bus is a swipe away.
              if (it.missedConnection || it.lateForFirstRide(DateTime.now())) ...[
                const SizedBox(height: 4),
                MissedWarning(it, live: _journeyKind(it) == 'live', next: nextFirstBus(it, DateTime.now())),
              ],
              // A bus swiped to that leaves before the time chosen: say so.
              if (_leavesEarly(it) case final minutes?) ...[
                const SizedBox(height: 4),
                Row(
                  children: [
                    Icon(Icons.schedule_rounded, size: 16, color: cs.tertiary),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Text(
                        context.l10n.leaveEarlierNote(hm(it.start), minutes),
                        style: tt.labelLarge?.copyWith(color: cs.tertiary),
                      ),
                    ),
                  ],
                ),
              ],
            ],
          ),
        ),
      ),
      M3EList.sliver(
        margin: const EdgeInsets.symmetric(horizontal: 16),
        itemCount: it.legs.length,
        itemBuilder: (_, i) {
          final l = it.legs[i];
          // Minutes until this vehicle reaches its boarding stop. (The gap
          // between arriving on foot and boarding is ~0 by construction: the
          // planner times walks to end when the bus comes.)
          final wait = l.transit && !l.onBoard ? minutesUntil(l.start) : null; // nothing to catch on board
          final row = LegRow(
            leg: l,
            stopsLeft: _stopsLeft(l),
            color: _colorFor(it, l),
            bus: tracker.buses[l.tripId],
            waitMinutes: wait,
            certainty: _trackedCertainty(l.realtime, l.tripId),
            gone: l.transit && !l.onBoard && (_liveOf(l)?.gone ?? false),
            cancelled: l.transit && (_liveOf(l)?.cancelled ?? false),
          );
          final v = variants;
          final slot = v?.slotOfLeg(i);
          if (v == null || slot == null) return row;
          // The rides that give a journey that works (and the one chosen).
          final dots = v.dotsOf(slot);
          if (dots.length < 2) return row;
          final shown = v.choiceOf(slot);
          return SwipeSlot(
            index: dots.indexOf(shown),
            itemKey: v.isWalk(slot, shown) ? 'walk' : rideKey(v.rideOf(slot, shown)),
            count: dots.length,
            labels: [
              for (final k in dots)
                v.isWalk(slot, k)
                    ? context.l10n.swipeWalk(v.walkDurationOf(slot).inMinutes)
                    : '${v.rideOf(slot, k).label} ${hm(v.rideOf(slot, k).start)}',
            ],
            onChanged: (k) => _swapRide(slot, dots[k]),
            child: row,
          );
        },
        onTap: (i) {
          final l = it.legs[i];
          final bus = tracker.buses[l.tripId];
          map?.animateCamera(CameraUpdate.newLatLngZoom(bus?.drawn ?? l.from, 16));
        },
      ),
    ];
  }
}

/// Section title in the search view ("Stops", "Destinations").
/// The place search's credit under its results ("Google Maps"), as it
/// asks: not translated, not wrapped.
class _SearchCredit extends StatelessWidget {
  const _SearchCredit(this.credit);
  final String credit;

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context).textTheme.bodySmall?.copyWith(color: Theme.of(context).colorScheme.onSurfaceVariant);
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 16),
      child: Align(
        alignment: Alignment.centerRight,
        child: Text(credit, style: t, maxLines: 1, softWrap: false),
      ),
    );
  }
}

class _SuggestionHeader extends StatelessWidget {
  const _SuggestionHeader(this.title);
  final String title;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.fromLTRB(20, 16, 20, 4),
    child: Text(title, style: emphasized(context).labelLarge.copyWith(color: Theme.of(context).colorScheme.primary)),
  );
}

/// Web only: an invisible DOM element, behind [child] (or alone, filling its
/// space), that keeps pointer events from reaching the map element beneath
/// it; Flutter still gets them. Otherwise the map handles them too: a tap on
/// a button over it stops the camera move the button just started.
class _PointerShield extends StatelessWidget {
  const _PointerShield({this.child});

  final Widget? child;

  @override
  Widget build(BuildContext context) {
    if (!kIsWeb) return child ?? const SizedBox.shrink();
    final shield = HtmlElementView.fromTagName(tagName: 'div', isVisible: false);
    final c = child;
    if (c == null) return shield;
    return Stack(
      children: [
        Positioned.fill(child: shield),
        c,
      ],
    );
  }
}

/// What the sheet shows: the plain map's departures, one stop's, the
/// journeys to a destination, or a line.
enum _View { browse, stop, journeys, line }
