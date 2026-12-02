import 'dart:math' as math;

import 'package:maplibre_gl/maplibre_gl.dart';

import 'backend/backend.dart';

/// The live buses around you, to notice which one you board (see
/// BoardDetector), whatever the map shows: a journey or a line hides the
/// other buses there, and the map may be far from you. Not drawn.
///
/// Follows one area topic of about [radiusMeters] around you, moved once
/// you are [moveMeters] from its centre; none while the map's own area
/// holds it all (those buses come with the map).
///
/// 500 m, moved every 200 m: always at least 300 m around you. Simulated
/// rides (test/board_sim_test.dart) did as well with 300 m as with 1.2 km.
/// 1.2 km sent ~31 KB of buses per push.
class NearBuses {
  NearBuses({
    required this.subscribe,
    required this.covered,
    this.radiusMeters = 500,
    this.moveMeters = 200,
  });

  /// Follows a Tramite topic; returns how to stop.
  final void Function() Function(String topic, void Function(Object? data) onData) subscribe;

  /// Whether Tramite covers anything (else there's nothing to follow).
  final bool Function() covered;
  final double radiusMeters;
  final double moveMeters;

  /// The buses around you, by vehicle id.
  final Map<String, Vehicle> buses = {};

  LatLng? _center;
  void Function()? _cancel;

  /// You're at [here]: follow the buses around it, unless [mapArea] (the
  /// area the map follows already) holds all of them.
  void follow(LatLng here, {LatLngBounds? mapArea}) {
    if (!covered() || (mapArea != null && contains(mapArea, around(here, radiusMeters)))) return stop();
    final c = _center;
    if (c != null && distanceMeters(c, here) < moveMeters) return;
    final old = _cancel;
    _center = here;
    _cancel = subscribe(TramiteClient.bboxTopic(around(here, radiusMeters)), (data) {
      buses
        ..clear()
        ..addAll({for (final (:vehicle, color: _) in TramiteClient.parseVehicles(data)) vehicle.id: vehicle});
    });
    old?.call(); // after subscribing: both changes go out together
  }

  /// Stops following (e.g. on board: nothing to notice).
  void stop() {
    _cancel?.call();
    _cancel = null;
    _center = null;
    buses.clear();
  }

  static bool contains(LatLngBounds outer, LatLngBounds inner) =>
      inner.southwest.latitude >= outer.southwest.latitude &&
      inner.southwest.longitude >= outer.southwest.longitude &&
      inner.northeast.latitude <= outer.northeast.latitude &&
      inner.northeast.longitude <= outer.northeast.longitude;

  /// A square of [meters] on each side of [p].
  static LatLngBounds around(LatLng p, double meters) {
    final dLat = meters / 111320;
    final dLon = meters / (111320 * math.cos(p.latitude * math.pi / 180));
    return LatLngBounds(
      southwest: LatLng(p.latitude - dLat, p.longitude - dLon),
      northeast: LatLng(p.latitude + dLat, p.longitude + dLon),
    );
  }
}
