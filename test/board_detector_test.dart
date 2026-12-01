import 'package:flutter_test/flutter_test.dart';
import 'package:maplibre_gl/maplibre_gl.dart';
import 'package:roma_transit/backend/board_detector.dart';

final _t0 = DateTime(2026, 11, 14, 15);
DateTime _s(num sec) => _t0.add(Duration(milliseconds: (sec * 1000).round()));
// ~111 m per 0.001° of latitude: positions are metres along a straight road.
LatLng _at(double m) => LatLng(41.9 + m / 111000, 12.5);

/// A bus whose position (metres along the road) at time t is [where]: it
/// takes a fix every 35 s, which we see 40 s later. Drawn at its fix, or
/// where [drawn] says.
BusSighting Function(double now) _bus(double Function(double t) where, {double Function(double now)? drawn}) =>
    (now) {
      final fixT = ((now - 40) / 35).floor() * 35.0;
      return (fix: _at(where(fixT)), fixTime: _s(fixT), drawn: _at(drawn?.call(now) ?? where(fixT)));
    };

/// Runs from 0 s to [until] (you at [you](t), seen every 5 s); the first
/// time each bus is asked about, by id. [onAsk] can answer "no".
Map<String, double> _run(
  double Function(double t) you,
  Map<String, BusSighting Function(double now)> buses, {
  double until = 300,
  void Function(BoardDetector d, String id, double t)? onAsk,
  BoardDetector? detector,
}) {
  final d = detector ?? BoardDetector();
  final asked = <String, double>{};
  for (var t = 0.0; t <= until; t += 5) {
    d.addPosition(_at(you(t)), _s(t), accuracy: 10);
    final id = d.update({for (final e in buses.entries) e.key: e.value(t)}, _s(t));
    if (id != null && !asked.containsKey(id)) {
      asked[id] = t;
      onAsk?.call(d, id, t);
    }
  }
  return asked;
}

double _riding(double t) => 8 * t; // ~29 km/h

void main() {
  test('riding: asks after three fixes, though they are drawn ~300 m behind', () {
    // Fixes at 0, 35, 70 s, seen at 40, 75, 110 s.
    final asked = _run(_riding, {'341': _bus(_riding)}, until: 200);
    expect(asked, {'341': 110});
  });

  test('riding, drawn near you (estimate): asks after two fixes', () {
    final asked = _run(_riding, {'341': _bus(_riding, drawn: _riding)});
    expect(asked, {'341': 75});
  });

  test('the estimate drifting away: back to three fixes', () {
    final asked = _run(_riding, {'341': _bus(_riding, drawn: (now) => _riding(now) + 400)});
    expect(asked, {'341': 110});
  });

  test('standing at a stop while a bus waits there: no', () {
    expect(_run((t) => 0, {'341': _bus((t) => 15)}), isEmpty);
  });

  test('a bus passing by while you walk: no', () {
    expect(_run((t) => 1.4 * t, {'341': _bus((t) => 10 * (t - 60))}), isEmpty);
  });

  test('a bus of the same line two minutes behind you: no', () {
    expect(_run(_riding, {'341': _bus((t) => _riding(t - 120))}), isEmpty);
  });

  test('two buses on the road: only the one you are on', () {
    final asked = _run(_riding, {'341': _bus(_riding), '60': _bus((t) => _riding(t) - 300)});
    expect(asked.keys, ['341']);
  });

  test('a fix from before your track starts does not count', () {
    final d = BoardDetector();
    d.addPosition(_at(0), _s(100));
    expect(d.update({'341': (fix: _at(0), fixTime: _s(50), drawn: _at(0))}, _s(100)), isNull);
  });

  test('buses drawn over a kilometre away are not looked at', () {
    final d = BoardDetector(lookMeters: 1000);
    d.addPosition(_at(0), _s(0));
    d.addPosition(_at(2000), _s(100));
    // Its fix matches where you were, but it is drawn far away.
    final far = (fix: _at(0), fixTime: _s(0), drawn: _at(3500));
    for (var i = 0; i < 4; i++) {
      expect(d.update({'341': far}, _s(100)), isNull);
    }
  });

  test('"no" snoozes that bus for a minute; another bus can still be asked about', () {
    final asked = _run(
      _riding,
      {'341': _bus(_riding), '60': _bus((t) => _riding(t) + 25)},
      until: 400,
      onAsk: (d, id, t) => d.dismiss(id, _s(t)),
    );
    // The 341 is closer: asked first. After "no" the 60 is asked next.
    expect(asked, {'341': 110, '60': 115});
  });
}
