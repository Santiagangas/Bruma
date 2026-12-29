import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:bruma/app_state.dart';
import 'package:bruma/data/store.dart';
import 'package:bruma/geo/cells.dart';
import 'package:bruma/geo/shape.dart';
import 'package:bruma/geo/timeline_import.dart';
import 'package:bruma/models.dart';
import 'package:bruma/services/osm.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:latlong2/latlong.dart';

/// Keeps the points in memory instead of SQLite.
class _MemStore extends Store {
  final points = <(double, double)>[];
  final meta = <String, String>{};
  bool fail = false;

  @override
  Future<List<(double, double)>> loadPoints() async => points.toList();
  @override
  Future<void> saveProgress({
    required Iterable<int> newCells,
    Iterable<(double, double)> newPoints = const [],
    Iterable<int> newFills = const [],
    Map<int, int> newSpecks = const {},
    required int ts,
    required String day,
    required Map<String, String> meta,
  }) async {
    points.addAll(newPoints);
    this.meta.addAll(meta);
  }

  @override
  Future<void> addHistory({
    required List<int> cells,
    required List<int> cellTs,
    required List<(double, double)> points,
    required List<int> fills,
    required Map<int, int> specks,
    required Map<String, int> dayCells,
    required Map<String, String> meta,
  }) async {
    if (fail) throw Exception('disco lleno');
    this.points.addAll(points);
    this.meta.addAll(meta);
  }

  @override
  Future<void> addBadge(String id, int ts) async {}
}

class _Offline extends OsmClient {
  @override
  Future<List<AreaRef>> areasAt(LatLng p) async => throw Exception('sin red');
  @override
  Future<List<Poi>> poisInTile(int tile) async => throw Exception('sin red');
}

const _deg = 111195.0;

String _t(int seconds) {
  String two(int n) => '$n'.padLeft(2, '0');
  final h = 23 + seconds ~/ 3600; // starts at 23:00 local time
  return '2024-03-${two(5 + h ~/ 24)}T${two(h % 24)}:${two(seconds ~/ 60 % 60)}'
      ':${two(seconds % 60)}.000-05:00';
}

/// (metres north of 5.0, -75.0; seconds)
Map<String, Object> _path(List<(num, int)> pts) => {
      'startTime': _t(pts.first.$2),
      'endTime': _t(pts.last.$2),
      'timelinePath': [
        for (final (m, s) in pts)
          {'point': '${5 + m / _deg}°, -75.0°', 'time': _t(s)}
      ],
    };

Map<String, Object> _activity(String type, int from, int to, double meters) => {
      'startTime': _t(from),
      'endTime': _t(to),
      'activity': {
        'distanceMeters': meters,
        'topCandidate': {'type': type, 'probability': 0.5},
      },
    };

void main() {
  late Directory dir;
  setUp(() => dir = Directory.systemTemp.createTempSync('bruma_test'));
  tearDown(() => dir.deleteSync(recursive: true));

  String write(List<Object> segments) {
    final f = File('${dir.path}/Rutas.json');
    f.writeAsStringSync(jsonEncode({
      'rawSignals': [
        {'semanticSegments': 'engaño ] } "'}
      ],
      'semanticSegments': segments,
      'userLocationProfile': {'a': []},
    }));
    return f.path;
  }

  bool clear(AppState s, double m) =>
      s.cells.contains(Cells.keyAt(5 + m / _deg, -75.0));

  Future<AppState> imported(List<Object> segments) async {
    final s = AppState(store: _MemStore(), osm: _Offline());
    await s.applyTimeline(await s.readTimelineFile(write(segments)));
    return s;
  }

  test('segments are found whatever the chunk size', () {
    final bytes = utf8.encode(jsonEncode({
      'otro': ['semanticSegments', {'x': [1]}],
      'semanticSegments': [
        {'a': 'llaves } ] y "comillas" \\'},
        {'b': [{'c': '°'}]},
      ],
      'fin': [{'z': 1}],
    }));
    for (final size in [1, 2, 7, 64, 5000]) {
      final got = <Object?>[];
      final sc = SegmentScanner((b) => got.add(jsonDecode(utf8.decode(b))));
      for (var i = 0; i < bytes.length; i += size) {
        sc.add(bytes.sublist(i, math.min(i + size, bytes.length)));
      }
      expect(got, [
        {'a': 'llaves } ] y "comillas" \\'},
        {'b': [{'c': '°'}]},
      ], reason: 'chunk $size');
      expect(sc.found && sc.complete, isTrue);
    }
  });

  test('a walk is joined and counted on its own local day', () async {
    final s = await imported([
      _path([(0, 0), (300, 240), (600, 480)]),
      _activity('WALKING', 0, 480, 640),
    ]);
    for (var m = 0.0; m <= 600; m += 10) {
      expect(clear(s, m), isTrue, reason: '$m m');
    }
    expect(s.days.keys, ['2024-03-05']);
    expect(s.dayMeters['2024-03-05'], 640);
    expect(s.distanceM, 640);
    expect(s.nightCells, s.days['2024-03-05']);
  });

  test('flights, jumps and long gaps stay in fog', () async {
    final s = await imported([
      _path([(0, 0), (900000, 60), (100, 120)]), // jump and back
      _path([(100, 200), (50100, 1000), (200100, 3000)]), // the flight
      _activity('FLYING', 150, 3100, 200000),
      _path([(300000, 9000), (304000, 9250)]), // 4 km apart: not joined
    ]);
    expect(clear(s, 0), isTrue);
    expect(clear(s, 900000), isFalse);
    expect(clear(s, 50100), isFalse);
    expect(clear(s, 200100), isFalse);
    expect(clear(s, 300000), isTrue);
    expect(clear(s, 302000), isFalse);
    expect(s.distanceM, 0);
  });

  test('importing twice adds nothing, and current progress is kept', () async {
    final store = _MemStore();
    final s = AppState(store: store, osm: _Offline());
    for (var i = 0; i < 20; i++) {
      await s.processFix(Fix(5 - i * 10 / _deg, -75.0,
          accuracy: 8, time: DateTime(2026, 11, 2, 8, 0, i * 7)));
    }
    final mine = s.cells.toSet();
    final meters = s.distanceM;
    final days = Map.of(s.days);
    final path = write([
      _path([(0, 0), (300, 240), (600, 480)]),
      _activity('WALKING', 0, 480, 640),
    ]);
    await s.applyTimeline(await s.readTimelineFile(path));
    expect(s.cells.containsAll(mine), isTrue);
    expect(s.cells.length, greaterThan(mine.length));
    expect(s.distanceM, closeTo(meters + 640, .01));
    days.forEach((d, n) => expect(s.days[d], n));

    final cells = s.cells.length, total = s.distanceM, pts = store.points.length;
    final again = await s.readTimelineFile(path);
    expect(again.newCells, 0);
    await s.applyTimeline(again);
    expect(s.cells.length, cells);
    expect(s.distanceM, total);
    expect(store.points.length, pts);
  });

  test('if saving fails nothing changes and exploring goes on', () async {
    final store = _MemStore()..fail = true;
    final s = AppState(store: store, osm: _Offline());
    final t = await s.readTimelineFile(write([
      _path([(0, 0), (300, 240)])
    ]));
    await expectLater(s.applyTimeline(t), throwsException);
    expect(s.cells, isEmpty);
    store.fail = false;
    await s.applyTimeline(t);
    expect(s.cells, isNotEmpty);
  });

  test('other or truncated files are refused', () async {
    final s = AppState(store: _MemStore(), osm: _Offline());
    final f = File('${dir.path}/x.json')..writeAsStringSync('{"app":"bruma"}');
    await expectLater(s.readTimelineFile(f.path), throwsFormatException);
    final whole = File(write([_path([(0, 0), (300, 240)])])).readAsStringSync();
    f.writeAsStringSync(whole.substring(0, whole.length - 60));
    await expectLater(s.readTimelineFile(f.path), throwsFormatException);
  });

  test('counting by bucket matches cell by cell', () {
    final shape = GeoShape.fromGeoJson({
      'type': 'Polygon',
      'coordinates': [
        [[-75.02, 4.99], [-74.98, 5.0], [-75.0, 5.03], [-75.02, 4.99]],
        [[-75.005, 5.0], [-75.0, 5.0], [-75.0, 5.005], [-75.005, 5.0]],
      ],
    })!;
    final rnd = math.Random(1);
    final byBucket = <int, List<int>>{};
    var expected = 0;
    for (var i = 0; i < 20000; i++) {
      final k = Cells.keyAt(
          4.98 + rnd.nextDouble() * .06, -75.03 + rnd.nextDouble() * .06);
      (byBucket[Cells.bucketOf(k)] ??= []).add(k);
      if (shape.containsCell(k)) expected++;
    }
    var got = 0;
    byBucket.forEach((b, ks) => got += shape.countInBucket(b, ks));
    expect(expected, greaterThan(1000));
    expect(got, expected);
  });
}
