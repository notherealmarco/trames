// The swipe on Reti to Jacopone da Todi, recorded on 3 Dec 2026 at 12:54
// (Rome): the case that showed dots leading to impossible journeys ("19L at
// 13:24, then the 66 at 13:02"). The recording is private (.private/, not
// in git): skipped without it.
//
// It was recorded before Tramite's stretch boards: it has the boards of the
// stops boarded at (90 min) and the trips asked then (at most 4 buses per
// stretch). The stretch boards the app asks now are made from those: the
// board's rows of the lines asked, from the time asked, that call where the
// stretch gets off, with the arrival there from the recorded trip. A bus
// whose trip wasn't asked then has no arrival: it is not on them.
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:roma_transit/backend/live_rides.dart';
import 'package:roma_transit/backend/models.dart';
import 'package:roma_transit/backend/trip_variants.dart';

import 'support/planner_replay.dart';

const _file = '.private/reti_jacopone.json.gz';

/// Rome's time ("13:02"; December is UTC+1), whatever the machine's zone.
String _hm(DateTime t) => t.toUtc().add(const Duration(hours: 1)).toIso8601String().substring(11, 16);

/// [ReplayClient] answering the stretch boards from what was recorded.
class StretchReplay extends ReplayClient {
  StretchReplay(super.calls, super.failed);

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final q = request.url.queryParameters;
    if (!request.url.path.endsWith('/departures') || q['to'] == null) return super.send(request);
    final stop = Uri.decodeComponent(request.url.pathSegments[request.url.pathSegments.length - 2]);
    final board = calls.entries
        .where((e) => e.key.contains('/v1/stops/${Uri.encodeComponent(stop)}/departures'))
        .firstOrNull;
    final lines = q['lines']!.split(',').toSet(), from = DateTime.parse(q['from']!);
    final rows = <Map<String, dynamic>>[];
    for (final r in ((board == null ? const {} : jsonDecode(board.value)) as Map)['stopTimes'] as List? ?? const []) {
      final row = (r as Map).cast<String, dynamic>();
      if (!lines.contains(row['routeShortName']) || row['departure'] == null) continue;
      if (DateTime.parse(row['departure'] as String).isBefore(from)) continue;
      final trip = calls.entries
          .where((e) => e.key.contains('/v1/trips/${Uri.encodeComponent(row['tripId'] as String)}'))
          .firstOrNull;
      if (trip == null) continue;
      final at = [
        for (final s in (jsonDecode(trip.value) as Map)['stopTimes'] as List)
          if (s['stopId'] == q['to'] && (s['stopSequence'] as int) > (row['stopSequence'] as int)) s,
      ].firstOrNull;
      if (at == null) continue;
      rows.add({
        ...row,
        'to': {'arrival': at['arrival'], 'scheduledArrival': at['scheduledArrival']},
      });
    }
    return http.StreamedResponse(Stream.value(utf8.encode(jsonEncode({'stopTimes': rows}))), 200, request: request);
  }
}

void main() {
  final skip = File(_file).existsSync() ? false : 'private recording not here';

  Future<void> replay() async {
    final c = PlannerCase.load(File(_file));
    await runPipeline(StretchReplay(c.calls, c.failed), c.from, c.to, c.at);
  }

  TripVariants open(Itinerary it) {
    final ctx = lastContext;
    return openJourneyLive(it, ctx.liveOf, walks: ctx.walks, clock: ctx.clock);
  }

  String name(TripVariants v, int s, int k) =>
      v.isWalk(s, k) ? 'walk' : '${v.rideOf(s, k).routeShortName} ${_hm(v.rideOf(s, k).start)}';

  test(
    'Reti to Jacopone: every dot gives a journey that works; no 66 leaves before a tram gets there',
    () async {
      await replay();
      // It was offered as "19L at 13:24, then the 66 at 13:02".
      for (final g in lastContext.rows) {
        for (final it in g.options) {
          if (it.walkOnly) continue;
          final v = open(it);
          for (var s = 0; s < v.slotCount; s++) {
            for (final k in v.dotsOf(s)) {
              if (k == v.choiceOf(s)) continue;
              final w = open(it);
              expect(w.choose(s, k), isTrue, reason: '${g.signature} leg $s: ${name(w, s, k)}');
            }
          }
          if (g.signature != '19L › 66') continue;
          // The first tram there: no 66 offered before it.
          final first = [
            for (final k in v.dotsOf(0))
              if (!v.isWalk(0, k)) v.rideOf(0, k).end,
          ].reduce((a, b) => a.isBefore(b) ? a : b);
          for (final k in v.dotsOf(1)) {
            if (v.isWalk(1, k)) continue;
            expect(
              v.rideOf(1, k).start.isBefore(first),
              isFalse,
              reason: '${name(v, 1, k)} leaves before the first tram gets there (${_hm(first)})',
            );
          }
        }
      }
    },
    skip: skip,
    timeout: const Timeout(Duration(minutes: 3)),
  );

  test(
    'Reti to Jacopone: the 135 at 14:01 is among the buses; with no 60 known after it, the 163 at 13:42 is not offered',
    () async {
      // The 135 at 14:01 is only on Tramite's board (the stretch board). The
      // 60 after it would be too, but this recording asked at most 4 buses
      // per stretch then: none leaving after the 135 at 14:01 gets there.
      await replay();
      final it = [
        for (final g in lastContext.rows)
          if (g.signature == '163 › 135 › 60') ...g.options,
      ].first;
      final v = open(it);
      List<String> buses(int s) => [for (var k = 0; k < v.variantCount(s); k++) name(v, s, k)];
      expect(buses(1), contains('135 14:01'));
      final k135 = [for (var k = 0; k < v.variantCount(1); k++) k].firstWhere((k) => name(v, 1, k) == '135 14:01');
      final there = v.rideOf(1, k135).end;
      expect([
        for (var k = 0; k < v.variantCount(2); k++)
          if (!v.isWalk(2, k) && v.rideOf(2, k).start.isAfter(there)) k,
      ], isEmpty);
      expect(buses(0), contains('163 13:42'));
      expect([for (final k in v.dotsOf(0)) name(v, 0, k)], isNot(contains('163 13:42')));
      expect([for (final k in v.dotsOf(1)) name(v, 1, k)], isNot(contains('135 14:01')));
    },
    skip: skip,
    timeout: const Timeout(Duration(minutes: 3)),
  );
}
