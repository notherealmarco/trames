import 'dart:async';
import 'dart:js_interop';
import 'dart:math' as math;

import 'package:web/web.dart' as web;

/// A finger held still on the map, on the web. The map plugin's "long
/// click" there is a double click: right for a mouse, but with a finger
/// there is no long press, and a double tap to zoom would count as one.
///
/// Each press says what it is (the browser's pointerType: "touch", "mouse",
/// "pen"): a finger ([lastWasTouch]) held [hold] within [slop] px calls
/// [onLongPress] with the point on the map, in the map's pixels. The tap
/// the browser may send when it lifts is dropped. Listens on the document
/// for presses on the map's canvas, so a map rebuilt (dark mode) needs
/// nothing.
class MapTouches {
  MapTouches({required this.onLongPress}) {
    _listen('pointerdown', _onDown);
    _listen('pointermove', _onMove);
    _listen('pointerup', _onEnd);
    _listen('pointercancel', _onEnd);
    _listen('click', _onClick);
    _listen('contextmenu', _onClick);
  }

  static const hold = Duration(milliseconds: 500);
  static const slop = 10.0;

  final void Function(math.Point<double> point) onLongPress;

  /// Whether the last press on the map was a finger (its double tap is no
  /// long press).
  bool lastWasTouch = false;

  final _listeners = <(String, JSFunction)>[];
  final _fingers = <int>{};
  Timer? _timer;
  int? _finger;
  double _x = 0, _y = 0;
  DateTime? _firedAt;

  void _listen(String type, void Function(web.Event) f) {
    final js = f.toJS;
    _listeners.add((type, js));
    web.document.addEventListener(type, js, web.AddEventListenerOptions(capture: true));
  }

  /// The map's canvas, when [e] is on it (not on what covers it).
  static web.Element? _canvas(web.Event e) {
    final path = e.composedPath().toDart;
    final first = path.isEmpty ? null : path.first;
    if (first == null || !first.isA<web.Element>()) return null;
    final el = first as web.Element;
    return el.classList.contains('maplibregl-canvas') ? el : null;
  }

  void _onDown(web.Event event) {
    final e = event as web.PointerEvent;
    if (_canvas(e) case final canvas?) {
      lastWasTouch = e.pointerType == 'touch';
      if (!lastWasTouch) return;
      _fingers.add(e.pointerId);
      if (_fingers.length > 1) return _cancel(); // two fingers: pinch, rotate
      final rect = canvas.getBoundingClientRect();
      _finger = e.pointerId;
      _x = e.clientX.toDouble();
      _y = e.clientY.toDouble();
      final point = math.Point<double>(_x - rect.left, _y - rect.top);
      _timer?.cancel();
      _timer = Timer(hold, () {
        _timer = null;
        _firedAt = DateTime.now();
        onLongPress(point);
      });
    }
  }

  void _onMove(web.Event event) {
    final e = event as web.PointerEvent;
    if (e.pointerId != _finger || _timer == null) return;
    final dx = e.clientX - _x, dy = e.clientY - _y;
    if (dx * dx + dy * dy > slop * slop) _cancel();
  }

  void _onEnd(web.Event event) {
    final e = event as web.PointerEvent;
    _fingers.remove(e.pointerId);
    if (e.pointerId == _finger) _cancel();
  }

  void _cancel() {
    _timer?.cancel();
    _timer = null;
    _finger = null;
  }

  /// The tap (or menu) the browser may send when the held finger lifts:
  /// not for the map (a tap on a bus would open its line).
  void _onClick(web.Event e) {
    final at = _firedAt;
    if (at == null || _canvas(e) == null) return;
    if (DateTime.now().difference(at) > const Duration(seconds: 2)) return;
    if (e.type == 'click') _firedAt = null;
    e.preventDefault();
    e.stopPropagation();
  }

  void dispose() {
    _cancel();
    for (final (type, f) in _listeners) {
      web.document.removeEventListener(type, f, web.EventListenerOptions(capture: true));
    }
    _listeners.clear();
  }
}
