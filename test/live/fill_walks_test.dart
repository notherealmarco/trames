// Adds to the recorded searches (test/fixtures/planner) the walks the
// pipeline asks for now and they lack, e.g. after a change that lists new
// journeys:
//   flutter test test/live/fill_walks_test.dart --tags live
// A walk asked of the planner (directModes=WALK, no transit) carries no
// time: asked today it is the same street walk as when recorded. Nothing
// else is asked: buses and live data stay as recorded.
@Tags(['live'])
library;

import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

import 'package:roma_transit/backend/preferences.dart';

import '../support/planner_replay.dart';

/// [ReplayClient] that asks the planner for walks not recorded, and keeps
/// them in [calls].
class _WalkFiller extends ReplayClient {
  _WalkFiller(super.calls, super.failed);
  final _inner = http.Client();
  var added = 0;

  static bool isWalk(Uri u) =>
      u.path.endsWith('/plan') &&
      u.queryParameters['directModes'] == 'WALK' &&
      (u.queryParameters['transitModes'] ?? '').isEmpty;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final k = callKey(request.method, request.url, request is http.Request ? request.body : '');
    if (calls.containsKey(k) || failed.containsKey(k) || !isWalk(request.url)) return super.send(request);
    final res = await _inner.send(request);
    final bytes = await res.stream.toBytes();
    if (res.statusCode != 200) return http.StreamedResponse(Stream.value(bytes), res.statusCode, request: request);
    calls[k] = utf8.decode(bytes);
    added++;
    return http.StreamedResponse(Stream.value(bytes), 200, request: request);
  }
}

void main() {
  final files =
      Directory('test/fixtures/planner').listSync().whereType<File>().where((f) => f.path.endsWith('.json.gz')).toList()
        ..sort((a, b) => a.path.compareTo(b.path));
  for (final f in files) {
    test(f.uri.pathSegments.last, () async {
      final c = PlannerCase.load(f);
      final calls = {...c.calls};
      var added = 0;
      // Again until nothing new: a walk found may change what is asked next.
      for (var round = 0; round < 4; round++) {
        var more = 0;
        for (final l in WalkLiking.values) {
          final client = _WalkFiller(calls, c.failed);
          await runPipeline(client, c.from, c.to, c.at, liking: l);
          more += client.added;
        }
        added += more;
        if (more == 0) break;
      }
      if (added == 0) return;
      PlannerCase(name: c.name, from: c.from, to: c.to, at: c.at, calls: calls, failed: c.failed).save(f);
      // ignore: avoid_print
      print('${c.name}: $added walks added');
    }, timeout: const Timeout(Duration(minutes: 5)));
  }
}
