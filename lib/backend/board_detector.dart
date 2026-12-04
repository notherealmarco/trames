import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:maplibre_gl/maplibre_gl.dart';

import 'backend.dart';
import 'board_log.dart';

/// A bus as the detector sees it: its last GPS [fix], taken at [fixTime],
/// and where the map draws it now ([drawn]: the fix, or Tramite's estimate).
typedef BusSighting = ({LatLng fix, DateTime fixTime, LatLng drawn});

/// What the detector thinks: you're on bus [id]; [sure] when a fix taken
/// while you moved says so (board without asking), else ask.
typedef BoardGuess = ({String id, bool sure});

/// Guesses that you're riding a bus.
///
/// Going [movingSpeed] or faster for [movingFor] you are on a vehicle: it
/// asks which bus, in this order:
///  1. one whose fix, taken within [fixWindow], landed where you were then
///     ("good": within [matchMeters] plus your position's accuracy): the
///     journey's; else, of those not falling behind you (left at the stop)
///     and preferring those the estimate moves, the only one or the one
///     drawn clearly nearest ([clearRatio]); none while unclear;
///  2. the open journey's bus drawn nearest, within [guessMeters];
///  3. any bus drawn nearest, within [guessMeters].
///
/// Bus fixes are about a minute old when we see them, so they are compared
/// with your own track at the fix's time, not with where you are now.
///
/// It is sure when a good fix was taken while you were moving, no other bus
/// had one lately (or it is the journey's), and you still move:
/// then you're boarded without asking. A bus you said "no" to needs
/// [sureAfterNo] such fixes in a row.
class BoardDetector {
  BoardDetector({
    this.movingSpeed = 3,
    this.movingFor = const Duration(seconds: 5),
    this.matchMeters = 100,
    this.maxAccuracyMeters = 50,
    this.fixWindow = const Duration(minutes: 2),
    this.guessMeters = 300,
    this.clearRatio = 0.6,
    this.behindMeters = 20,
    this.lookMeters = 1000,
    this.sureAfterNo = 2,
    this.sureMeters = 100,
    this.sureFixes = 1,
    this.rivalsLeftBehind = false,
    this.metFirst = true,
    this.keepTrack = const Duration(minutes: 10),
    this.snooze = const Duration(minutes: 1),
  });

  /// You're on a vehicle at this speed (m/s) or more...
  final double movingSpeed;

  /// ...kept for this long (every position over it).
  final Duration movingFor;

  /// A fix is good when it is this close to where you were then...
  final double matchMeters;

  /// ...plus your position's accuracy, up to this much.
  final double maxAccuracyMeters;

  /// A good fix older than this no longer makes a bus a candidate.
  final Duration fixWindow;

  /// Without a good fix, only buses drawn this close are asked about.
  final double guessMeters;

  /// Of several buses that were with you, the one drawn nearest is asked
  /// about once it is at most this fraction of the next one's distance.
  final double clearRatio;

  /// A bus drawn this much farther from you than 4–20 s ago is falling
  /// behind: you left it (e.g. at the stop).
  final double behindMeters;

  /// Only buses drawn this close to you are looked at.
  final double lookMeters;

  /// Good fixes while moving, in a row, to board you on a bus you said
  /// "no" to.
  final int sureAfterNo;

  /// To board without asking, its fixes taken while you moved must be this
  /// close to you (plus your accuracy)...
  final double sureMeters;

  /// ...this many in a row.
  final int sureFixes;

  /// Whether a bus that was with you but is falling behind (left at the
  /// stop) stops being a rival. Off: the estimate of the bus you're on can
  /// lag as it leaves, and look left behind (simulated rides: 30 of 200
  /// boarded a bus running alongside instead; none with it off).
  final bool rivalsLeftBehind;

  /// Whether a bus that wasn't with you while you stood (at the stop) needs
  /// one more such fix: as you leave, another bus may pass close by before
  /// yours sends a good fix.
  final bool metFirst;

  /// How much of your track is kept.
  final Duration keepTrack;

  /// A bus you said "no" to isn't asked about again for this long.
  final Duration snooze;

  /// Why the last guess was made (for simulations and logs).
  String? lastVia;

  final _track = <_Pos>[];
  final _buses = <String, _Bus>{};
  final _dismissed = <String, DateTime>{};
  final _refused = <String>{};

  /// Where your phone put you at [time], with its [accuracy] (m) and
  /// [speed] (m/s; null or 0 when it doesn't know: worked out from the
  /// track). Call on every position update.
  void addPosition(LatLng p, DateTime time, {double accuracy = 0, double? speed}) {
    if (_track.isNotEmpty && !time.isAfter(_track.last.t)) return;
    final prev = _track.isEmpty ? null : _track.last;
    final v = speed != null && speed > 0
        ? speed
        : prev == null
        ? 0.0
        // Only what goes beyond both positions' accuracy: indoors they wander.
        : math.max(0.0, distanceMeters(prev.p, p) - prev.accuracy - accuracy) /
              (time.difference(prev.t).inMilliseconds / 1000);
    _track.add(_Pos(p, time, accuracy, v));
    // Keep the newest one however old: you are still there.
    while (_track.length > 1 && time.difference(_track.first.t) > keepTrack) {
      _track.removeAt(0);
    }
  }

  /// The bus you seem to be on at [now], among [buses]; null while unsure
  /// or not moving. [journey]: the keys of the open journey's buses.
  BoardGuess? update(Map<String, BusSighting> buses, DateTime now, {Set<String> journey = const {}}) {
    if (_track.isEmpty) return null;
    final here = _track.last.p;
    final looked = <String>{};
    for (final MapEntry(key: id, value: b) in buses.entries) {
      if (distanceMeters(here, b.drawn) > lookMeters) continue;
      looked.add(id);
      final bus = _buses[id] ??= _Bus();
      bus.drawn = b.drawn;
      bus.lastSeen = now;
      bus.estimated = b.drawn != b.fix;
      bus.seen.add((t: now, m: distanceMeters(here, b.drawn)));
      bus.seen.removeWhere((s) => now.difference(s.t) > const Duration(seconds: 20));
      if (bus.fixTime == b.fixTime) continue;
      bus.fixTime = b.fixTime;
      final you = _youAt(b.fixTime);
      final d = you == null ? double.infinity : distanceMeters(b.fix, you.p);
      final good = you != null && d <= matchMeters + math.min(you.accuracy, maxAccuracyMeters);
      final moving = good && _movingAt(b.fixTime);
      if (good) {
        bus.lastGood = b.fixTime;
        // Still together at a stop doesn't undo having moved together.
        if (!moving) bus.metStill = true;
        if (moving) {
          bus.movingGood++;
          final close = d <= sureMeters + math.min(you.accuracy, maxAccuracyMeters);
          bus.movingClose = close ? bus.movingClose + 1 : 0;
        }
      } else {
        // It went on without you.
        bus.lastGood = null;
        bus.movingGood = 0;
        bus.movingClose = 0;
        bus.metStill = false;
      }
      if (BoardLog.enabled) {
        BoardLog.write('fix', {
          'bus': id,
          'fixTime': b.fixTime.toUtc().toIso8601String(),
          'fix': [b.fix.latitude, b.fix.longitude],
          'you': you == null ? null : [you.p.latitude, you.p.longitude],
          'acc': you?.accuracy,
          'm': d.isFinite ? d.round() : null,
          'good': good,
          'moving': moving,
          'movingGood': bus.movingGood,
        });
      }
      if (kDebugMode && good) debugPrint('board: $id fix ${b.fixTime.toIso8601String()} ${d.round()} m from you then');
    }
    // A bus missing from the feed for a while (Rome's drops one now and then
    // for a version or two) is kept: still a rival, though not asked about.
    _buses.removeWhere((id, b) => !looked.contains(id) && now.difference(b.lastSeen!) > fixWindow);

    // Buses that have been where you were, lately.
    bool recentGood(_Bus b) => b.lastGood != null && now.difference(b.lastGood!) <= fixWindow;
    final withYou = [
      for (final MapEntry(key: id, value: b) in _buses.entries)
        if (recentGood(b)) id,
    ];

    // Sure: its last fix, taken while you moved, was good, and no other bus
    // moved with you lately (unless it's the journey's). Only while you
    // still move: fixes are a minute old, you may have got off since.
    bool confirmed(String id) {
      final b = _buses[id]!;
      final need = _refused.contains(id)
          ? math.max(sureAfterNo, sureFixes)
          : (b.metStill || !metFirst ? sureFixes : sureFixes + 1);
      return b.lastGood == b.fixTime && b.movingClose >= need;
    }

    // Not one drawn falling behind you: it stayed (at the stop) while you left.
    // (Only where it is estimated: a bus drawn at its fix stays put till the next.)
    bool behind(String id) =>
        _buses[id]!.estimated &&
        _buses[id]!.seen.any(
          (s) =>
              now.difference(s.t) >= const Duration(seconds: 4) &&
              distanceMeters(here, _buses[id]!.drawn!) - s.m > behindMeters,
        );
    // Rivals: buses that moved with you (a good fix taken while you moved),
    // or were with you and aren't falling behind; one left at the stop
    // you came from is no rival.
    final rivals = [
      for (final id in withYou)
        if (!rivalsLeftBehind || _buses[id]!.movingGood > 0 || !behind(id)) id,
    ];
    final pick =
        withYou.where((id) => journey.contains(id) && confirmed(id)).firstOrNull ??
        (rivals.length == 1 && confirmed(rivals.single) ? rivals.single : null);
    final moving = _movingNow(now);
    if (pick != null && moving && looked.contains(pick)) {
      lastVia = 'sure';
      return (id: pick, sure: true);
    }
    if (!moving) return null;
    String? nearest(bool Function(String id) ok, double within) {
      String? best;
      var bestM = within;
      for (final MapEntry(key: id, value: b) in _buses.entries) {
        if (!looked.contains(id) || _snoozed(id, now) || !ok(id)) continue;
        final m = distanceMeters(here, b.drawn!);
        if (m <= bestM) {
          bestM = m;
          best = id;
        }
      }
      return best;
    }

    // Several were with you (a stop of many lines): the one drawn clearly
    // nearest, once there is one (just after leaving, the estimate of the
    // bus you're on may still lag behind the others); until then, none.
    var open = [
      for (final id in withYou)
        if (looked.contains(id) && !_snoozed(id, now) && !behind(id)) id,
    ];
    final journeyBus = open.where(journey.contains).firstOrNull;
    // Buses the estimate moves beat those it holds (waiting at their first
    // stop, off route): you're moving.
    if (open.any((id) => _buses[id]!.estimated)) {
      open = [
        for (final id in open)
          if (_buses[id]!.estimated) id,
      ];
    }
    String? clearlyNearest() {
      final byDistance = [for (final id in open) (id: id, m: distanceMeters(here, _buses[id]!.drawn!))]
        ..sort((a, b) => a.m.compareTo(b.m));
      return byDistance.first.m <= byDistance[1].m * clearRatio ? byDistance.first.id : null;
    }

    String? ask;
    if (open.isNotEmpty) {
      ask = journeyBus ?? (open.length == 1 ? open.single : clearlyNearest());
      lastVia = journeyBus != null
          ? 'fix, journey'
          : open.length == 1
          ? 'fix, only one'
          : 'fix, nearest';
    } else {
      final j = nearest(journey.contains, guessMeters);
      ask = j ?? nearest((_) => true, guessMeters);
      lastVia = j != null ? 'no fix, journey' : 'no fix, nearest';
    }
    return ask == null ? null : (id: ask, sure: false);
  }

  /// "No, I'm not on [id]" (or a cancelled boarding): not asked again for
  /// [snooze], and boarded without asking only after [sureAfterNo] fixes.
  void dismiss(String id, DateTime now) {
    _dismissed[id] = now;
    _dismissed.removeWhere((_, t) => now.difference(t) >= snooze);
    _refused.add(id);
    _buses[id]?.movingClose = 0; // boarded without asking only on new fixes
  }

  bool _snoozed(String id, DateTime now) {
    final t = _dismissed[id];
    return t != null && now.difference(t) < snooze;
  }

  /// Whether you've been going [movingSpeed] or faster for [movingFor] up to
  /// your last position, and that position is recent (the phone reports
  /// only once you move).
  bool _movingNow(DateTime now) {
    if (_track.isEmpty || now.difference(_track.last.t) > movingFor * 2) return false;
    return _fastUntil(_track.length - 1);
  }

  /// Whether you were moving at [t]: fast over [movingFor] around it.
  bool _movingAt(DateTime t) {
    var i = _track.indexWhere((p) => !p.t.isBefore(t));
    if (i < 0) return false;
    // The first position at or after t, or the next ones within movingFor.
    for (; i < _track.length && _track[i].t.difference(t) <= movingFor; i++) {
      if (_fastUntil(i)) return true;
    }
    return false;
  }

  /// Positions up to [i], going back [movingFor], all fast.
  bool _fastUntil(int i) {
    final end = _track[i].t;
    for (var k = i; k >= 0; k--) {
      if (_track[k].speed < movingSpeed) return false;
      // (Half a second less: the phone reports about every 5 s.)
      if (end.difference(_track[k].t) >= movingFor - const Duration(milliseconds: 500)) return true;
    }
    return false;
  }

  /// Where you were at [t]: between the two positions around it, or the
  /// last one after it; null before the track starts.
  ({LatLng p, double accuracy})? _youAt(DateTime t) {
    if (_track.isEmpty || t.isBefore(_track.first.t)) return null;
    for (var i = 1; i < _track.length; i++) {
      final b = _track[i];
      if (b.t.isBefore(t)) continue;
      final a = _track[i - 1];
      final span = b.t.difference(a.t).inMilliseconds;
      final f = span <= 0 ? 1.0 : t.difference(a.t).inMilliseconds / span;
      return (
        p: LatLng(
          a.p.latitude + (b.p.latitude - a.p.latitude) * f,
          a.p.longitude + (b.p.longitude - a.p.longitude) * f,
        ),
        accuracy: math.max(a.accuracy, b.accuracy),
      );
    }
    return (p: _track.last.p, accuracy: _track.last.accuracy);
  }
}

class _Pos {
  _Pos(this.p, this.t, this.accuracy, this.speed);
  final LatLng p;
  final DateTime t;
  final double accuracy;
  final double speed;
}

/// What the detector knows of one bus.
class _Bus {
  LatLng? drawn;

  /// When it was last among the buses around you.
  DateTime? lastSeen;

  /// Whether [drawn] is an estimate (Tramite's position_estimate), not its fix.
  bool estimated = false;

  /// How far from you it was drawn, the last 20 s.
  final seen = <({DateTime t, double m})>[];
  DateTime? fixTime;

  /// Its last fix, when that one was good.
  DateTime? lastGood;

  /// Good fixes taken while you moved, since the last bad one.
  int movingGood = 0;

  /// Of those, in a row, within [BoardDetector.sureMeters] of you.
  int movingClose = 0;

  /// Whether a good fix was taken while you stood (with it at the stop),
  /// since the last bad one.
  bool metStill = false;
}
