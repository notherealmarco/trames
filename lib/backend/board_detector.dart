import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:maplibre_gl/maplibre_gl.dart';

import 'backend.dart';

/// A bus as the detector sees it: its last GPS [fix], taken at [fixTime],
/// and where the map draws it now ([drawn]: the fix, or Tramite's estimate).
typedef BusSighting = ({LatLng fix, DateTime fixTime, LatLng drawn});

/// Guesses that you're riding a bus: its GPS fixes keep landing where you
/// were when each was taken, while you move.
///
/// Bus fixes are about a minute old when we see them, so they are compared
/// with your own track at the fix's time, not with where you are now; then
/// only the GPS error of the bus and of the phone is left. Standing at a
/// stop while a bus waits there doesn't count (you don't move); a bus
/// passing by doesn't either (its next fix is elsewhere), nor a bus of the
/// same line a little behind (it is where you were, but later).
///
/// Where the bus is drawn (Tramite's estimate) only helps to ask sooner:
/// with [fixesWithEstimate] matching fixes if it stayed near you all along.
class BoardDetector {
  BoardDetector({
    this.nearMeters = 60,
    this.maxAccuracyMeters = 50,
    this.fixesToAsk = 3,
    this.fixesWithEstimate = 2,
    this.estimateMeters = 150,
    this.minMoveMeters = 150,
    this.lookMeters = 1000,
    this.keepTrack = const Duration(minutes: 10),
    this.snooze = const Duration(minutes: 1),
  });

  /// A fix matches when it is this close to where you were then...
  final double nearMeters;

  /// ...plus your position's accuracy, up to this much.
  final double maxAccuracyMeters;

  /// Matching fixes in a row before asking...
  final int fixesToAsk;

  /// ...or this many, when the drawn bus also stayed within
  /// [estimateMeters] of you the whole time.
  final int fixesWithEstimate;
  final double estimateMeters;

  /// You must have moved this far between the first and the last matching
  /// fix.
  final double minMoveMeters;

  /// Only buses drawn this close to you are looked at (a fix is about a
  /// minute old: the bus may be several hundred metres on).
  final double lookMeters;

  /// How much of your track is kept.
  final Duration keepTrack;

  /// A bus you said "no" to isn't asked about again for this long.
  final Duration snooze;

  final _track = <({LatLng p, DateTime t, double accuracy})>[];
  final _runs = <String, _Run>{};
  final _dismissed = <String, DateTime>{};

  /// Where your phone put you at [time] (with its [accuracy] in metres).
  /// Call on every position update.
  void addPosition(LatLng p, DateTime time, {double accuracy = 0}) {
    if (_track.isNotEmpty && time.isBefore(_track.last.t)) return;
    _track.add((p: p, t: time, accuracy: accuracy));
    // Keep the newest one however old: you are still there.
    while (_track.length > 1 && time.difference(_track.first.t) > keepTrack) {
      _track.removeAt(0);
    }
  }

  /// The bus (its key in [buses]) you seem to be riding at [now]; null
  /// while unsure. Call when buses or your position change.
  String? update(Map<String, BusSighting> buses, DateTime now) {
    if (_track.isEmpty) return null;
    final here = _track.last.p;
    final looked = <String>{};
    for (final MapEntry(key: id, value: b) in buses.entries) {
      if (_snoozed(id, now) || distanceMeters(here, b.drawn) > lookMeters) continue;
      looked.add(id);
      final drawnNear = distanceMeters(here, b.drawn) <= estimateMeters;
      final run = _runs[id];
      if (run != null && run.fixTime == b.fixTime) {
        run.estimateNear &= drawnNear;
        continue;
      }
      final you = _youAt(b.fixTime);
      final d = you == null ? double.infinity : distanceMeters(b.fix, you.p);
      final matches = you != null && d <= nearMeters + math.min(you.accuracy, maxAccuracyMeters);
      if (kDebugMode && (run != null || matches)) {
        debugPrint('board: $id fix ${b.fixTime.toIso8601String()} ${d.round()} m from you then'
            '${matches ? '' : ' (no match)'}');
      }
      if (!matches) {
        _runs.remove(id);
        continue;
      }
      (_runs[id] ??= _Run(you.p, drawnNear))
        ..fixTime = b.fixTime
        ..lastYou = you.p
        ..matches += 1
        ..sumMeters += d
        ..estimateNear &= drawnNear;
    }
    _runs.removeWhere((id, _) => !looked.contains(id));

    String? best;
    _Run? bestRun;
    for (final MapEntry(key: id, value: r) in _runs.entries) {
      final enough = r.matches >= fixesToAsk || (r.matches >= fixesWithEstimate && r.estimateNear);
      if (!enough || distanceMeters(r.firstYou, r.lastYou) < minMoveMeters) continue;
      if (bestRun == null ||
          r.matches > bestRun.matches ||
          (r.matches == bestRun.matches && r.meanMeters < bestRun.meanMeters)) {
        best = id;
        bestRun = r;
      }
    }
    return best;
  }

  /// "No, I'm not on [id]": not asked again for [snooze]; other buses may be.
  void dismiss(String id, DateTime now) {
    _dismissed[id] = now;
    _dismissed.removeWhere((_, t) => now.difference(t) >= snooze);
    _runs.remove(id);
  }

  bool _snoozed(String id, DateTime now) {
    final t = _dismissed[id];
    return t != null && now.difference(t) < snooze;
  }

  /// Where you were at [t]: between the two positions around it, or the
  /// last one after it (the phone reports only once you move); null before
  /// the track starts.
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

/// Matching fixes in a row of one bus.
class _Run {
  _Run(this.firstYou, this.estimateNear) : lastYou = firstYou;

  /// Where you were at its first and last matching fix.
  final LatLng firstYou;
  LatLng lastYou;
  DateTime? fixTime;
  int matches = 0;
  double sumMeters = 0;

  /// Whether the drawn bus stayed near you all along.
  bool estimateNear;

  double get meanMeters => sumMeters / matches;
}
