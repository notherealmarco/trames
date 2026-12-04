/// A finger held still on the map, on the web (see [MapTouches]); nothing
/// elsewhere: Android and iOS have the map's own long press.
library;

export 'map_touch_stub.dart' if (dart.library.js_interop) 'map_touch_web.dart';
