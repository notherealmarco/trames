// Simulated rides through the on-board detector (BoardDetector), from a
// recorded day of Rome's buses. Skipped unless BOARD_SIM is set:
//
//   BOARD_SIM=<dir>/riders_<day>          passengers (riders.py: .json + .tsv.gz)
//   BOARD_SIM_NEAR=<dir>/near_<day>.tsv.gz the buses around each, as the app
//                                          would have seen them every 3 s
//                                          (Tramite's TestReplay with
//                                          TRAMITE_REPLAY_RIDERS)
//   BOARD_SIM_SET="matchMeters=80 radius=600 ..." (optional: other settings;
//                                          busGps: bus GPS error, m, default 12)
//   (switch=1: an unanswered question switches to a guess based on a fix;
//    switch=2: to any other guess. Default 0: it stays.)
//   BOARD_SIM_OUT=<file.tsv>              (optional: one line per passenger)
//
// The phone: a position every ~5 s (some lost), only once it moved 10 m
// (the app's distanceFilter), with GPS error, its speed known most of the
// time; indoors much worse and no speed. The app looks on every position
// and every 15 s. Each passenger is run twice: answering (yes to the right
// bus, no to others) and never answering (to see boarding without asking).
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';
import 'package:maplibre_gl/maplibre_gl.dart';
import 'package:roma_transit/backend/board_detector.dart';

class _Rider {
  _Rider(this.m);
  final Map<String, dynamic> m;
  int get id => m['ride'] as int;
  String get kind => m['kind'] as String;
  int get t0 => m['t0'] as int;
  final lat = <double>[], lon = <double>[];

  /// Snapshot times (s) and the buses around at each.
  final snapT = <int>[];
  final snaps = <List<_Bus>>[];

  /// Its bus's vehicle ids (ride), from the trip it rides.
  final own = <String>{};

  /// Each bus's line.
  final lineOf = <String, String>{};

  LatLng at(int t) {
    final i = (t - t0).clamp(0, lat.length - 1);
    return LatLng(lat[i], lon[i]);
  }

  double speedAt(int t) {
    final a = at(t - 2), b = at(t + 2);
    return _dist(a, b) / 4;
  }
}

class _Bus {
  _Bus(this.id, this.line, this.drawn, this.fix, this.fixTime);
  final String id, line;
  final LatLng drawn, fix;
  final DateTime fixTime;
}

double _dist(LatLng a, LatLng b) {
  final dy = (a.latitude - b.latitude) * 110540;
  final dx = (a.longitude - b.longitude) * 111320 * math.cos(a.latitude * math.pi / 180);
  return math.sqrt(dx * dx + dy * dy);
}

/// Within [m] each way of [c]: the app's area around you (NearBuses).
bool _inSquare(LatLng c, LatLng p, double m) =>
    (p.latitude - c.latitude).abs() * 111320 <= m &&
    (p.longitude - c.longitude).abs() * 111320 * math.cos(c.latitude * math.pi / 180) <= m;

DateTime _time(int s) => DateTime.fromMillisecondsSinceEpoch(s * 1000, isUtc: true);

/// One run of a passenger: what the detector did, seconds after they left
/// the stop (ride) or after the start (others).
class _Outcome {
  double? firstAsk, rightAsk, sure;
  String? firstAskBus, sureBus, firstVia;
  bool sureRight = false;
  int wrongAsks = 0;

  /// Not answering: the question shown over time (seconds, right bus?),
  /// when it may switch to a better guess (BOARD_SIM_SET switch=1|2).
  final shown = <(double, bool)>[];
  int switches = 0, badSwitches = 0;
  String? shownBus;
  bool shownFix = false;

  bool? rightAt(double t) {
    bool? r;
    for (final (at, ok) in shown) {
      if (at > t) break;
      r = ok;
    }
    return r;
  }
}

void main() {
  test('simulated rides', () {
    final base = Platform.environment['BOARD_SIM'];
    final nearPath = Platform.environment['BOARD_SIM_NEAR'];
    if (base == null || nearPath == null) {
      markTestSkipped('BOARD_SIM / BOARD_SIM_NEAR not set');
      return;
    }
    final set = {
      for (final kv
          in (Platform.environment['BOARD_SIM_SET'] ?? '').split(RegExp(r'\s+')).where((s) => s.contains('=')))
        kv.split('=')[0]: double.parse(kv.split('=')[1]),
    };
    double opt(String k, double d) => set[k] ?? d;
    // The app's area: 500 m, moved every 200 m, so at worst 300 m around you.
    final radius = opt('radius', 300);
    final switchMode = opt('switch', 0).round();

    // Passengers.
    final riders = {
      for (final m in (jsonDecode(File('$base.json').readAsStringSync()) as List).cast<Map<String, dynamic>>())
        m['ride'] as int: _Rider(m),
    };
    for (final line in _gzLines('$base.tsv.gz').skip(1)) {
      final f = line.split('\t');
      final r = riders[int.parse(f[0])]!;
      r.lat.add(double.parse(f[2]));
      r.lon.add(double.parse(f[3]));
    }
    // The buses around them.
    for (final line in _gzLines(nearPath).skip(1)) {
      final f = line.split('\t');
      final r = riders[int.parse(f[0])];
      if (r == null) continue;
      final t = int.parse(f[1]);
      if (r.snapT.isEmpty || r.snapT.last != t) {
        r.snapT.add(t);
        r.snaps.add([]);
      }
      final bus = _Bus(
        f[2],
        f[5],
        LatLng(double.parse(f[7]), double.parse(f[8])),
        LatLng(double.parse(f[9]), double.parse(f[10])),
        _time(int.parse(f[11])),
      );
      r.snaps.last.add(bus);
      r.lineOf[f[2]] = f[5];
      if (r.kind == 'ride' && f[3] == r.m['trip_id'] && f[4] == r.m['start_date']) r.own.add(f[2]);
    }

    BoardDetector detector() => BoardDetector(
      movingSpeed: opt('movingSpeed', 3),
      movingFor: Duration(milliseconds: (opt('movingFor', 5) * 1000).round()),
      matchMeters: opt('matchMeters', 100),
      fixWindow: Duration(seconds: opt('fixWindow', 120).round()),
      guessMeters: opt('guessMeters', 300),
      clearRatio: opt('clearRatio', 0.6),
      behindMeters: opt('behindMeters', 20),
      sureMeters: opt('sureMeters', 100),
      sureFixes: opt('sureFixes', 1).round(),
      rivalsLeftBehind: opt('rivalsLeftBehind', 0) == 1,
      metFirst: opt('metFirst', 1) == 1,
    );

    // Bus GPS error: the passengers' truth comes from their bus's own fixes,
    // so those would land on them exactly. Each fix is moved by a random
    // error (the same for every look at it), about [busGps] m each way.
    final busGps = opt('busGps', 12);
    LatLng blur(_Bus b) {
      // (Not Object.hash: it changes from run to run.)
      final rnd = math.Random(
        b.id.codeUnits.fold<int>(b.fixTime.millisecondsSinceEpoch ~/ 1000, (h, c) => (h * 31 + c) & 0x3fffffff),
      );
      double g() => math.sqrt(-2 * math.log(1 - rnd.nextDouble())) * math.cos(2 * math.pi * rnd.nextDouble());
      return LatLng(
        b.fix.latitude + g() * busGps / 110540,
        b.fix.longitude + g() * busGps / (111320 * math.cos(b.fix.latitude * math.pi / 180)),
      );
    }

    _Outcome run(_Rider r, {required bool answer}) {
      final rnd = math.Random(r.id * 7919 + (answer ? 1 : 0));
      double gauss() => math.sqrt(-2 * math.log(1 - rnd.nextDouble())) * math.cos(2 * math.pi * rnd.nextDouble());
      final indoor = r.kind == 'indoor';
      final d = detector();
      final o = _Outcome();
      final zero = r.kind == 'ride' ? (r.m['depart'] as num).toDouble() : r.t0.toDouble();
      final t1 = r.t0 + r.lat.length - 1;
      LatLng? lastSent;
      var nextPos = r.t0 + rnd.nextDouble() * 5, nextClock = r.t0 + 15.0;
      var si = 0;
      var done = false;

      void look(double t) {
        final sec = t.floor();
        while (si + 1 < r.snapT.length && r.snapT[si + 1] <= sec) {
          si++;
        }
        if (r.snapT.isEmpty || r.snapT[si] > sec) return;
        final here = r.at(sec);
        final buses = {
          for (final b in r.snaps[si])
            if (_inSquare(here, b.drawn, radius))
              b.id: (fix: blur(b), fixTime: b.fixTime, drawn: b.drawn == b.fix ? blur(b) : b.drawn),
        };
        final g = d.update(buses, DateTime.fromMillisecondsSinceEpoch((t * 1000).round(), isUtc: true));
        if (g == null) return;
        final rel = t - zero;
        final right = r.own.contains(g.id);
        if (g.sure) {
          o.sure ??= rel;
          o.sureBus = g.id;
          o.sureRight = right;
          done = true;
          return;
        }
        if (o.firstAsk == null) {
          o.firstAsk = rel;
          o.firstAskBus = g.id;
          o.firstVia = d.lastVia;
        }
        if (!answer) {
          // The question stays; it may switch to a guess based on a fix.
          final viaFix = (d.lastVia ?? '').startsWith('fix');
          if (o.shownBus == null) {
            o.shownBus = g.id;
            o.shownFix = viaFix;
            o.shown.add((rel, right));
          } else if (g.id != o.shownBus && (switchMode == 2 || switchMode == 1 && viaFix && !o.shownFix)) {
            if (r.own.contains(o.shownBus) && !right) o.badSwitches++;
            o.switches++;
            o.shownBus = g.id;
            o.shownFix = viaFix;
            o.shown.add((rel, right));
          }
          return;
        }
        if (right) {
          o.rightAsk = rel;
          done = true;
        } else {
          o.wrongAsks++;
          d.dismiss(g.id, _time(sec));
        }
      }

      // An unanswered question stays up: the app asks nothing else, but may
      // still board you when sure. Modelled by not answering at all.
      while (!done) {
        final t = math.min(nextPos, nextClock);
        if (t > t1) break;
        if (t == nextPos) {
          nextPos += 5 + (rnd.nextDouble() - 0.5) * 0.6;
          if (rnd.nextDouble() < 0.05) continue; // lost
          final sec = t.floor();
          final truth = r.at(sec);
          final acc = indoor ? 20 + rnd.nextDouble() * 40 : 4 + rnd.nextDouble() * 11;
          final p = LatLng(
            truth.latitude + gauss() * acc * 0.5 / 110540,
            truth.longitude + gauss() * acc * 0.5 / (111320 * math.cos(truth.latitude * math.pi / 180)),
          );
          if (lastSent != null && _dist(lastSent, p) < 10) continue; // distanceFilter
          lastSent = p;
          final v = indoor || rnd.nextDouble() < 0.1 ? 0.0 : math.max(0.0, r.speedAt(sec) + gauss() * 0.3);
          d.addPosition(
            p,
            DateTime.fromMillisecondsSinceEpoch((t * 1000).round(), isUtc: true),
            accuracy: acc,
            speed: v,
          );
          look(t);
        } else {
          nextClock += 15;
          look(t);
        }
      }
      return o;
    }

    final out = Platform.environment['BOARD_SIM_OUT'];
    final lines = <String>[
      'ride\tkind\tline\tstops\tanswer\tfirst_ask\tfirst_ask_right\tright_ask\twrong_asks\tsure\tsure_right\tsure_bus\town\tfirst_via\tfirst_line\town_line',
    ];
    final byKind = <String, List<(_Rider, _Outcome, _Outcome)>>{};
    final only = int.tryParse(Platform.environment['BOARD_SIM_ONLY'] ?? '');
    for (final r in riders.values) {
      if (only != null && r.id != only) continue;
      if (r.kind == 'ride' && r.own.isEmpty) continue; // its bus never showed in the replay
      final a = run(r, answer: true), n = run(r, answer: false);
      byKind.putIfAbsent(r.kind, () => []).add((r, a, n));
      for (final (o, ans) in [(a, 1), (n, 0)]) {
        lines.add(
          [
            r.id,
            r.kind,
            r.m['route_id'] ?? '',
            r.m['stops'] ?? '',
            ans,
            o.firstAsk?.round() ?? '',
            o.firstAskBus == null ? '' : (r.own.contains(o.firstAskBus) ? 1 : 0),
            o.rightAsk?.round() ?? '',
            o.wrongAsks,
            o.sure?.round() ?? '',
            o.sure == null ? '' : (o.sureRight ? 1 : 0),
            o.sureBus ?? '',
            r.own.join(','),
            o.firstVia ?? '',
            r.lineOf[o.firstAskBus] ?? '',
            r.own.map((v) => r.lineOf[v]).toSet().join(','),
          ].join('\t'),
        );
      }
    }
    if (out != null) File(out).writeAsStringSync('${lines.join('\n')}\n');

    String q(List<double> xs) {
      if (xs.isEmpty) return '-';
      xs.sort();
      double p(double f) => xs[((xs.length - 1) * f).round()];
      return 'median ${p(.5).round()} s, p90 ${p(.9).round()} s';
    }

    final rides = byKind['ride'] ?? [];
    final n = rides.length;
    String pc(int k) => '$k (${(100 * k / math.max(n, 1)).toStringAsFixed(0)}%)';
    final rightFirst = rides.where((x) => x.$2.firstAskBus != null && x.$1.own.contains(x.$2.firstAskBus)).length;
    final asked = rides.where((x) => x.$2.rightAsk != null).toList();
    final wrongSure = [for (final k in byKind.values) ...k]
        .where((x) => x.$2.sure != null && !x.$2.sureRight || x.$3.sure != null && !x.$3.sureRight)
        .toList();
    final sures = rides.where((x) => x.$3.sure != null && x.$3.sureRight).toList();
    final report = StringBuffer()
      ..writeln('settings: ${set.isEmpty ? 'defaults' : set}')
      ..writeln('rides: $n')
      ..writeln('  asked about its bus first: ${pc(rightFirst)}; asked about it at all: ${pc(asked.length)}')
      ..writeln('  right question, after leaving the stop: ${q([for (final x in asked) x.$2.rightAsk!])}')
      ..writeln(
        '  wrong questions before the right one: ${rides.fold<int>(0, (s, x) => s + x.$2.wrongAsks)} in ${rides.where((x) => x.$2.wrongAsks > 0).length} rides',
      )
      ..writeln('  never asked about its bus: ${pc(n - asked.length)}')
      ..writeln('  not answering, boarded on its bus: ${pc(sures.length)}, ${q([for (final x in sures) x.$3.sure!])}')
      ..writeln(
        '  not answering, question shown about its bus at 30 / 60 / 120 s: '
        '${[30.0, 60.0, 120.0].map((t) => pc(rides.where((x) => x.$3.rightAt(t) == true).length)).join(' / ')}'
        '; switches ${rides.fold<int>(0, (s, x) => s + x.$3.switches)}, from the right bus to a wrong one ${rides.fold<int>(0, (s, x) => s + x.$3.badSwitches)}',
      )
      ..writeln(
        'BOARDED ON THE WRONG BUS: ${wrongSure.length}${wrongSure.isEmpty ? '' : ' (rides ${wrongSure.map((x) => '${x.$1.id} ${x.$1.kind}').join(', ')})'}',
      );
    for (final kind in ['wait', 'walk', 'indoor']) {
      final xs = byKind[kind] ?? [];
      report.writeln(
        '$kind: ${xs.length}, asked in ${xs.where((x) => x.$2.firstAsk != null).length}'
        ' (${xs.fold<int>(0, (s, x) => s + x.$2.wrongAsks)} questions)',
      );
    }
    // ignore: avoid_print
    print(report);
  }, timeout: const Timeout(Duration(minutes: 20)));
}

Iterable<String> _gzLines(String path) =>
    const LineSplitter().convert(utf8.decode(gzip.decode(File(path).readAsBytesSync())));
