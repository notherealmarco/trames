import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:maplibre_gl/maplibre_gl.dart';
import 'package:roma_transit/backend/board_detector.dart';

final _t0 = DateTime(2026, 11, 14, 15);
DateTime _s(num sec) => _t0.add(Duration(milliseconds: (sec * 1000).round()));
// ~111 m per 0.001° of latitude: positions are metres along a straight road.
LatLng _at(double m) => LatLng(41.9 + m / 111000, 12.5);

typedef _Where = double Function(double t);

/// A bus at [where](t) metres: a fix every 35 s, seen 40 s later. Drawn at
/// its fix, or where [drawn] says (Tramite's estimate).
BusSighting Function(double now) _bus(_Where where, {_Where? drawn}) => (now) {
  final fixT = ((now - 40) / 35).floor() * 35.0;
  return (fix: _at(where(fixT)), fixTime: _s(fixT), drawn: _at(drawn?.call(now) ?? where(fixT)));
};

/// You at [you](t), a position every 5 s from [from] to [until]: the first
/// time each bus is asked about and the first time it is sure, by id.
/// [onAsk] can answer (e.g. "no").
({Map<String, double> asked, Map<String, double> sure}) _run(
  _Where you,
  Map<String, BusSighting Function(double now)> buses, {
  double from = 0,
  double until = 300,
  Set<String> journey = const {},
  void Function(BoardDetector d, String id, double t)? onAsk,
}) {
  final d = BoardDetector();
  final asked = <String, double>{}, sure = <String, double>{};
  for (var t = from; t <= until; t += 5) {
    d.addPosition(_at(you(t)), _s(t), accuracy: 10, speed: (you(t + 1) - you(t - 1)).abs() / 2);
    // An answer is followed by another look at once (the next bus).
    for (var again = true; again;) {
      again = false;
      final g = d.update({for (final e in buses.entries) e.key: e.value(t)}, _s(t), journey: journey);
      if (g == null) break;
      if (g.sure) {
        sure.putIfAbsent(g.id, () => t);
      } else if (!asked.containsKey(g.id)) {
        asked[g.id] = t;
        onAsk?.call(d, g.id, t);
        again = onAsk != null;
      }
    }
  }
  return (asked: asked, sure: sure);
}

// You wait at the stop (0 m) until 100 s, then ride at 7 m/s (~25 km/h).
double _rider(double t) => t < 100 ? 0 : 7 * (t - 100);
// The bus comes at 8 m/s, waits at the stop from 40 s, leaves with you.
double _yourBus(double t) => t < 40 ? -8 * (40 - t) : _rider(t);

void main() {
  test('from a stop: asks once you go 3 m/s for 5 s, boards on a fix taken while moving', () {
    // Its fix at 35 s (40 m before the stop) is good; you're moving at 105 s.
    // The first fix taken while you moved is at 105 s, seen at 145 s.
    final r = _run(_rider, {'3': _bus(_yourBus)});
    expect(r.asked, {'3': 105});
    expect(r.sure, {'3': 145});
  });

  test('app opened on a moving bus: asks the bus drawn near you at once', () {
    double you(double t) => 7 * t;
    final r = _run(you, {'3': _bus(you, drawn: you), '8': _bus((t) => 2000)});
    expect(r.asked, {'3': 5});
    // Not met at a stop: two fixes taken while moving (seen at 40 s, 75 s).
    expect(r.sure, {'3': 75});
  });

  test('waiting at a stop while buses come and go: nothing', () {
    final r = _run((t) => 0, {'3': _bus((t) => 8 * (t - 120)), '8': _bus((t) => 15)});
    expect(r.asked, isEmpty);
    expect(r.sure, isEmpty);
  });

  test('walking, a bus passing by: nothing', () {
    final r = _run((t) => 1.4 * t, {'3': _bus((t) => 10 * (t - 60))});
    expect(r.asked, isEmpty);
    expect(r.sure, isEmpty);
  });

  test('two lines at the stop: the one that leaves with you', () {
    // The 8 was at the stop too (good fixes), but stays: drawn behind you.
    // Its fix at 105 s is still within 100 m of you (35 m on): not sure yet;
    // at 140 s you are 280 m on, only the 3 is with you.
    final r = _run(_rider, {'3': _bus(_yourBus, drawn: _rider), '8': _bus((t) => 0)});
    expect(r.asked, {'3': 105});
    expect(r.sure, {'3': 180});
  });

  test('two buses side by side: asks the nearest, never sure', () {
    final r = _run(_rider, {'3': _bus(_yourBus, drawn: _rider), '8': _bus((t) => _yourBus(t) + 30)});
    expect(r.asked.keys, ['3']);
    expect(r.sure, isEmpty);
  });

  test("side by side, one is the journey's: that one, and sure", () {
    final r = _run(_rider, {'3': _bus(_yourBus, drawn: _rider), '8': _bus((t) => _yourBus(t) + 30)}, journey: {'8'});
    expect(r.asked, {'8': 105});
    expect(r.sure, {'8': 145});
  });

  test("without a good fix: the journey's bus within 300 m, else the nearest", () {
    double you(double t) => 7 * t;
    final buses = {
      '3': _bus((t) => 5000, drawn: (t) => you(t) + 40),
      '8': _bus((t) => 5000, drawn: (t) => you(t) + 200),
    };
    expect(_run(you, buses, until: 10).asked, {'3': 5});
    expect(_run(you, buses, until: 10, journey: {'8'}).asked, {'8': 5});
    // The journey's bus 400 m away can't be the one: the nearest instead.
    final far = {'3': _bus((t) => 5000, drawn: (t) => you(t) + 40), '8': _bus((t) => 5000, drawn: (t) => you(t) + 400)};
    expect(_run(you, far, until: 10, journey: {'8'}).asked, {'3': 5});
  });

  test('"no" asks the next bus at once; boards the refused one only after two fixes', () {
    final r = _run(_rider, {
      '3': _bus(_yourBus, drawn: _rider),
      '8': _bus((t) => _rider(t) + 150, drawn: (t) => _rider(t) + 150),
    }, onAsk: (d, id, t) => d.dismiss(id, _s(t)));
    expect(r.asked, {'3': 105, '8': 105});
    // Fixes taken while moving: 105 s (seen 145 s), 140 s (seen 180 s).
    expect(r.sure, {'3': 180});
  });

  test('a fix from before your track starts does not count', () {
    final d = BoardDetector();
    d.addPosition(_at(0), _s(100));
    d.addPosition(_at(50), _s(105), speed: 10);
    d.addPosition(_at(100), _s(110), speed: 10);
    final g = d.update({'3': (fix: _at(0), fixTime: _s(50), drawn: _at(2000))}, _s(110));
    expect(g, isNull);
  });

  // Replays a ride recorded by a BOARD_LOG build (positions and the buses
  // each check saw): BOARD_LOG_REPLAY=<board_log.jsonl>, optionally
  // BOARD_LOG_FROM/BOARD_LOG_TO (UTC ISO times) to cut it. Prints when it
  // would ask and board.
  test('replay a recorded ride', () {
    final path = Platform.environment['BOARD_LOG_REPLAY'];
    if (path == null) {
      markTestSkipped('BOARD_LOG_REPLAY not set');
      return;
    }
    final from = Platform.environment['BOARD_LOG_FROM'] ?? '';
    final to = Platform.environment['BOARD_LOG_TO'] ?? '~';
    final d = BoardDetector();
    String? asking;
    LatLng ll(Object? p) => LatLng(((p as List)[0] as num).toDouble(), (p[1] as num).toDouble());
    for (final line in File(path).readAsLinesSync()) {
      final e = jsonDecode(line) as Map<String, dynamic>;
      final t = e['t'] as String;
      if (t.compareTo(from) < 0 || t.compareTo(to) > 0) continue;
      final now = DateTime.parse(t);
      switch (e['ev']) {
        case 'pos':
          d.addPosition(
            ll(e['p']),
            DateTime.parse(e['time'] as String),
            accuracy: (e['acc'] as num).toDouble(),
            speed: (e['speed'] as num?)?.toDouble(),
          );
        case 'check':
          final g = d.update({
            for (final b in (e['near'] as List).cast<Map<String, dynamic>>())
              '${b['bus']} (${b['line']})': (
                fix: ll(b['fix']),
                fixTime: DateTime.parse(b['fixTime'] as String),
                drawn: ll(b['drawn']),
              ),
          }, now);
          if (g == null) continue;
          if (g.sure) {
            // ignore: avoid_print
            print('${t.substring(11, 19)} sure: ${g.id}');
            return;
          }
          if (asking == null) {
            asking = g.id;
            // ignore: avoid_print
            print('${t.substring(11, 19)} ask: ${g.id}');
          }
      }
    }
  });
}
