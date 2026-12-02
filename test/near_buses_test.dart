import 'package:flutter_test/flutter_test.dart';
import 'package:maplibre_gl/maplibre_gl.dart';
import 'package:roma_transit/near_buses.dart';

// ~111 m per 0.001° of latitude.
LatLng _at(double m) => LatLng(41.9 + m / 111000, 12.5);

Map<String, Object?> _bus(String id) =>
    {'id': id, 'lat': 41.9, 'lon': 12.5, 'timestamp': '2026-12-02T10:00:00Z', 'routeShortName': '3'};

void main() {
  late List<String> topics, cancelled;
  late Map<String, void Function(Object?)> feeds;
  var covered = true;
  NearBuses make() => NearBuses(
        covered: () => covered,
        subscribe: (topic, onData) {
          topics.add(topic);
          feeds[topic] = onData;
          return () => cancelled.add(topic);
        },
      );
  setUp(() {
    topics = [];
    cancelled = [];
    feeds = {};
    covered = true;
  });

  test('follows the buses around you; moves the area only once you are 400 m on', () {
    final near = make();
    near.follow(_at(0));
    expect(topics, hasLength(1));
    expect(topics.single, startsWith('bbox='));
    feeds[topics.single]!([_bus('9216'), _bus('9007')]);
    expect(near.buses.keys, {'9216', '9007'});

    near.follow(_at(300));
    expect(topics, hasLength(1), reason: 'still near the centre');
    near.follow(_at(450));
    expect(topics, hasLength(2));
    expect(cancelled, [topics.first], reason: 'the old area goes once the new one is followed');
    feeds[topics.last]!([_bus('9205')]);
    expect(near.buses.keys, {'9205'});
  });

  test('stop (on board) cancels and forgets; following again starts afresh', () {
    final near = make();
    near.follow(_at(0));
    feeds[topics.single]!([_bus('9216')]);
    near.stop();
    expect(cancelled, [topics.single]);
    expect(near.buses, isEmpty);
    near.follow(_at(10));
    expect(topics, hasLength(2));
  });

  test('nothing covered by Tramite: nothing followed', () {
    covered = false;
    make().follow(_at(0));
    expect(topics, isEmpty);
  });

  test('the area spans about 1.2 km each way', () {
    final b = NearBuses.around(const LatLng(41.9, 12.5), 1200);
    expect((b.northeast.latitude - b.southwest.latitude) * 111320, closeTo(2400, 1));
    expect((b.northeast.longitude - b.southwest.longitude) * 111320 * 0.7444, closeTo(2400, 5));
  });
}
