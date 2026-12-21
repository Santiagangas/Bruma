import 'dart:convert';

import 'package:bruma/app_state.dart';
import 'package:bruma/data/store.dart';
import 'package:bruma/geo/cells.dart';
import 'package:bruma/models.dart';
import 'package:bruma/services/osm.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:latlong2/latlong.dart';

/// Keeps everything in memory instead of SQLite.
class _MemStore extends Store {
  @override
  Future<void> saveProgress({
    required Iterable<int> newCells,
    Iterable<(double, double)> newPoints = const [],
    Iterable<int> newFills = const [],
    Map<int, int> newSpecks = const {},
    required int ts,
    required String day,
    required Map<String, String> meta,
  }) async {}
  @override
  Future<void> markDiscovered(String poiId, int ts) async {}
  @override
  Future<void> addPois(List<Poi> pois, int tile, int ts) async {}
  @override
  Future<void> addCity(City city, int ts) async {}
  @override
  Future<void> addBadge(String id, int ts) async {}
}

/// OpenStreetMap stand-in: a single municipality and one place, and a
/// switch to simulate having no signal.
class _FakeOsm extends OsmClient {
  bool online = true;
  int tileCalls = 0;
  final poi = Poi(
      id: 'node/1', name: 'Mirador', category: 'mirador', lat: 5.02, lon: -75.0);

  void _net() {
    if (!online) throw Exception('Sin conexión');
  }

  @override
  Future<List<AreaRef>> areasAt(LatLng p) async {
    _net();
    return const [
      AreaRef(
          id: 'relation/1',
          kind: AreaKind.ciudad,
          label: 'Municipio',
          name: 'Palocabildo'),
    ];
  }

  @override
  Future<City?> boundary(AreaRef area) async {
    _net();
    return City(
      id: area.id,
      name: 'Palocabildo',
      geojson: jsonEncode({
        'type': 'Polygon',
        'coordinates': [
          [[-75.1, 4.9], [-74.9, 4.9], [-74.9, 5.2], [-75.1, 5.2], [-75.1, 4.9]]
        ],
      }),
    );
  }

  @override
  Future<List<Poi>> poisInTile(int tile) async {
    _net();
    tileCalls++;
    return OsmClient.tileOf(poi.point) == tile ? [poi] : [];
  }
}

const _metersPerDegree = 111195.0;
final _t0 = DateTime(2026, 11, 2, 8);

/// Drives north from (5.0, -75.0) at [kmh], one fix every [every] seconds,
/// skipping fixes between [lostFrom] and [lostTo] seconds (no GPS).
Future<void> drive(AppState s,
    {required double kmh,
    required int seconds,
    int every = 5,
    int lostFrom = -1,
    int lostTo = -1}) async {
  final mps = kmh / 3.6;
  for (var t = 0; t <= seconds; t += every) {
    if (t > lostFrom && t < lostTo) continue;
    await s.processFix(Fix(5.0 + mps * t / _metersPerDegree, -75.0,
        accuracy: 12, time: _t0.add(Duration(seconds: t)), speed: mps));
  }
}

/// Share of the route, sampled every 5 m, that is free of fog.
double covered(AppState s, double fromM, double toM) {
  var inside = 0, total = 0;
  for (var m = fromM; m <= toM; m += 5) {
    total++;
    if (s.cells.contains(Cells.keyAt(5.0 + m / _metersPerDegree, -75.0))) {
      inside++;
    }
  }
  return inside / total;
}

AppState _newState(_FakeOsm osm) => AppState(store: _MemStore(), osm: osm);

void main() {
  test('bus at 80 km/h leaves a continuous route', () async {
    final s = _newState(_FakeOsm()..online = false);
    await drive(s, kmh: 80, seconds: 600); // 13,3 km
    expect(covered(s, 0, 13300), 1.0);
  });

  test('car at 120 km/h with a fix every 5 s is continuous', () async {
    final s = _newState(_FakeOsm()..online = false);
    await drive(s, kmh: 120, seconds: 300);
    expect(covered(s, 0, 10000), 1.0);
  });

  test('a minute without GPS on the bus is filled in', () async {
    final s = _newState(_FakeOsm()..online = false);
    // 60 s lost at 80 km/h: a gap of about 1,3 km.
    await drive(s, kmh: 80, seconds: 300, lostFrom: 100, lostTo: 160);
    expect(covered(s, 0, 6600), 1.0);
  });

  test('a flight is not drawn as a route', () async {
    final s = _newState(_FakeOsm()..online = false);
    await drive(s, kmh: 220, seconds: 120);
    // Only isolated circles: most of the line stays in fog.
    expect(covered(s, 0, 7300), lessThan(0.3));
  });

  test('a GPS jump is not drawn as a route', () async {
    final s = _newState(_FakeOsm()..online = false);
    await s.processFix(Fix(5.0, -75.0, accuracy: 10, time: _t0));
    // 1 km away five seconds later: 720 km/h.
    await s.processFix(Fix(5.0 + 1000 / _metersPerDegree, -75.0,
        accuracy: 10, time: _t0.add(const Duration(seconds: 5))));
    expect(covered(s, 100, 900), 0.0);
  });

  test('a trip without signal is identified once back online', () async {
    final osm = _FakeOsm()..online = false;
    final s = _newState(osm);
    await drive(s, kmh: 5, seconds: 900, every: 10); // walking 1,25 km
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(s.cities, isEmpty);
    expect(s.pendingCount, greaterThan(0));

    // Later, with signal, somewhere else entirely.
    osm.online = true;
    await s.syncPending();
    await Future<void>.delayed(const Duration(seconds: 1));
    expect(s.cities.single.name, 'Palocabildo');
    expect(s.cityPercent(s.cities.single), greaterThan(0));
  });

  test('on a bus places are not downloaded, but are later', () async {
    final osm = _FakeOsm();
    final s = _newState(osm);
    // Passes right by the place (2,2 km north) without stopping.
    await drive(s, kmh: 80, seconds: 200);
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(osm.tileCalls, 0);
    expect(osm.poi.discovered, isNull);

    // Stopped: the noted tiles are downloaded and the place you went past
    // counts as discovered.
    await s.processFix(Fix(5.05, -75.0,
        accuracy: 10, time: _t0.add(const Duration(seconds: 400)), speed: 0));
    await s.syncPending();
    // Tiles come one every 5 s, the ones around you first.
    for (var i = 0; i < 120 && s.pois['node/1']?.discovered == null; i++) {
      await Future<void>.delayed(const Duration(seconds: 1));
    }
    expect(osm.tileCalls, greaterThan(0));
    expect(s.pois['node/1']?.discovered, isNotNull);
  }, timeout: const Timeout(Duration(minutes: 3)));

  /// Walks around a square block of [side] metres (street centre lines),
  /// one fix every 10 m, and returns whether its centre ended up explored.
  Future<bool> walkBlock(double side) async {
    final s = _newState(_FakeOsm()..online = false);
    const lat0 = 5.0, lon0 = -75.0;
    final dLat = side / _metersPerDegree;
    final dLon = dLat; // close enough at 5° N for this test
    final corners = [
      (lat0, lon0), (lat0 + dLat, lon0), (lat0 + dLat, lon0 + dLon),
      (lat0, lon0 + dLon), (lat0, lon0),
    ];
    var t = 0;
    for (var i = 0; i < corners.length - 1; i++) {
      final (aLat, aLon) = corners[i];
      final (bLat, bLon) = corners[i + 1];
      final steps = (side / 10).round();
      for (var j = 0; j < steps; j++) {
        final f = j / steps;
        await s.processFix(Fix(aLat + (bLat - aLat) * f, aLon + (bLon - aLon) * f,
            accuracy: 8, time: _t0.add(Duration(seconds: t += 7)), speed: 1.4));
      }
    }
    await s.processFix(Fix(lat0, lon0,
        accuracy: 8, time: _t0.add(Duration(seconds: t + 7)), speed: 1.4));
    return s.cells
        .contains(Cells.keyAt(lat0 + dLat / 2, lon0 + dLon / 2));
  }

  test('walking around a 130 m block clears its middle', () async {
    expect(await walkBlock(130), isTrue);
  });

  test('walking around a 300 m park leaves its middle in fog', () async {
    expect(await walkBlock(300), isFalse);
  });
}
