// Records real searches for test/planner_snapshot_test.dart:
//   flutter test test/live/record_planner_test.dart --tags live
// Set RECORD_ONLY=<name> to record one case.
@Tags(['live'])
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:maplibre_gl/maplibre_gl.dart';

import 'package:roma_transit/backend/preferences.dart';

import '../support/planner_replay.dart';

/// Public places across Rome (stations, squares, termini).
const kPlannerCases = <String, (LatLng, LatLng)>{
  'nomentana_pugliese': (LatLng(41.912588, 12.506382), LatLng(41.946303, 12.553862)),
  'termini_eur': (LatLng(41.9010, 12.5016), LatLng(41.8302, 12.4669)),
  'venezia_trastevere_fs': (LatLng(41.8960, 12.4823), LatLng(41.8714, 12.4686)),
  'sanpietro_colosseo': (LatLng(41.9022, 12.4539), LatLng(41.8902, 12.4922)),
  'piramide_tiburtina': (LatLng(41.8762, 12.4810), LatLng(41.9105, 12.5309)),
  'verano_concadoro': (LatLng(41.90215, 12.51899), LatLng(41.94003, 12.52944)),
  'policlinico_montesacro': (LatLng(41.9077, 12.5115), LatLng(41.932715, 12.533667)),
  'popolo_pigneto': (LatLng(41.9107, 12.4763), LatLng(41.8885, 12.5280)),
  'ostiense_colarienzo': (LatLng(41.8721, 12.4863), LatLng(41.9070, 12.4650)),
  'anagnina_termini': (LatLng(41.8424, 12.5866), LatLng(41.9010, 12.5016)),
  'pontemammolo_bologna': (LatLng(41.9218, 12.5636), LatLng(41.9136, 12.5200)),
  'pugliese_venezia': (LatLng(41.946303, 12.553862), LatLng(41.8960, 12.4823)),
  'monteverde_rediroma': (LatLng(41.8781, 12.4593), LatLng(41.8826, 12.5129)),
  'flaminio_euclide': (LatLng(41.9112, 12.4757), LatLng(41.9255, 12.4875)),
  'sangiovanni_istria': (LatLng(41.8858, 12.5066), LatLng(41.9258, 12.5106)),
  'laurentina_ostiense': (LatLng(41.8300, 12.4820), LatLng(41.8721, 12.4863)),
  'garbatella_bologna': (LatLng(41.8664, 12.4893), LatLng(41.9136, 12.5200)),
  'torpignattara_termini': (LatLng(41.8771, 12.5405), LatLng(41.9010, 12.5016)),
  'pinciano_nomentana': (LatLng(41.9140, 12.4920), LatLng(41.912588, 12.506382)),
  'balduina_venezia': (LatLng(41.9230, 12.4380), LatLng(41.8960, 12.4823)),
  // Short ones (10-30 min on foot): walking the whole way is listed, so the
  // walking-saved rule (WalkLiking.minWalkSaved) is at work.
  'sanlorenzo_termini': (LatLng(41.8977, 12.5160), LatLng(41.9010, 12.5013)),
  'esquilino_colosseo': (LatLng(41.8950, 12.5040), LatLng(41.8902, 12.4922)),
  'bologna_policlinico': (LatLng(41.9133, 12.5203), LatLng(41.9066, 12.5110)),
  'prati_popolo': (LatLng(41.9070, 12.4610), LatLng(41.9109, 12.4763)),
  'trastevere_argentina': (LatLng(41.8890, 12.4700), LatLng(41.8955, 12.4768)),
};

void main() {
  // RECORD_EXTRA=name,fromLat,fromLon,toLat,toLon,outDir: a one-off case
  // saved outside the project (e.g. a private address).
  final extra = Platform.environment['RECORD_EXTRA']?.split(',');
  if (extra != null) {
    test('record ${extra[0]}', () async {
      final rec = RecordingClient(http.Client());
      final at = DateTime.now();
      final n = [for (final x in extra.sublist(1, 5)) double.parse(x)];
      for (final l in WalkLiking.values) {
        await runPipeline(rec, LatLng(n[0], n[1]), LatLng(n[2], n[3]), at, liking: l);
      }
      PlannerCase(
        name: extra[0],
        from: LatLng(n[0], n[1]),
        to: LatLng(n[2], n[3]),
        at: at,
        calls: rec.calls,
        failed: rec.failed,
      ).save(File('${extra[5]}/${extra[0]}.json.gz'));
    }, timeout: const Timeout(Duration(minutes: 3)));
    return;
  }
  final only = Platform.environment['RECORD_ONLY'];
  for (final MapEntry(key: name, value: (from, to)) in kPlannerCases.entries) {
    if (only != null && only != name) continue;
    test('record $name', () async {
      final rec = RecordingClient(http.Client());
      final at = DateTime.now();
      // Every walking setting: each asks for its own walks.
      for (final l in WalkLiking.values) {
        await runPipeline(rec, from, to, at, liking: l);
      }
      final stamp = at.toUtc().toIso8601String().substring(0, 16).replaceAll(RegExp('[-:]'), '');
      final c = PlannerCase(name: '${name}_$stamp', from: from, to: to, at: at, calls: rec.calls, failed: rec.failed);
      c.save(File('test/fixtures/planner/${c.name}.json.gz'));
      // ignore: avoid_print
      print('$name: ${rec.calls.length} calls');
    }, timeout: const Timeout(Duration(minutes: 3)));
  }
}
