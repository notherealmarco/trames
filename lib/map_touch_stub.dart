import 'dart:math' as math;

/// Web only (see map_touch_web.dart): here the map's own long press is used.
class MapTouches {
  MapTouches({required void Function(math.Point<double> point) onLongPress});

  /// Whether the last press on the map was a finger: never, here.
  bool get lastWasTouch => false;

  void dispose() {}
}
