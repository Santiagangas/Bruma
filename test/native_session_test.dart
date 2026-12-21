import 'dart:async';

import 'package:bruma/app_state.dart';
import 'package:bruma/data/store.dart';
import 'package:bruma/game/stats.dart';
import 'package:bruma/geo/cells.dart';
import 'package:bruma/models.dart';
import 'package:bruma/services/osm.dart';
import 'package:bruma/services/tracker.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:latlong2/latlong.dart';

/// In-memory database that keeps what a real one would between app runs.
class _MemStore extends Store {
  final meta = <String, String>{};
  final savedCells = <int>{};

  @override
  Future<void> open() async {}
  @override
  Future<List<int>> loadCells() async => savedCells.toList();
  @override
  Future<List<(double, double)>> loadPoints() async => const [];
  @override
  Future<List<int>> loadFills() async => const [];
  @override
  Future<Map<int, int>> loadSpecks() async => const {};
  @override
  Future<List<SessionRecord>> loadSessions() async => const [];
  @override
  Future<void> addSession(SessionRecord s) async {}
  @override
  Future<Map<String, int>> loadAreaDates() async => const {};
  @override
  Future<void> addFills(
      {required Iterable<int> cells,
      required Iterable<int> fills,
      Map<int, int> specks = const {},
      required int ts,
      Map<String, String> meta = const {}}) async {
    savedCells.addAll(cells);
    this.meta.addAll(meta);
  }
  @override
  Future<List<Poi>> loadPois() async => const [];
  @override
  Future<List<int>> loadPoiTiles() async => const [];
  @override
  Future<List<City>> loadCities() async => const [];
  @override
  Future<Map<String, int>> loadBadges() async => const {};
  @override
  Future<Map<String, int>> loadDays() async => const {};
  @override
  Future<Map<String, String>> loadMeta() async => Map.of(meta);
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
    savedCells.addAll(newCells);
    this.meta.addAll(meta);
  }

  @override
  Future<void> markDiscovered(String poiId, int ts) async {}
  @override
  Future<void> addPois(List<Poi> pois, int tile, int ts) async {}
  @override
  Future<void> addCity(City city, int ts) async {}
  @override
  Future<void> addBadge(String id, int ts) async {}
}

class _Offline extends OsmClient {
  @override
  Future<List<AreaRef>> areasAt(LatLng p) => throw Exception('Sin conexión');
  @override
  Future<List<Poi>> poisInTile(int tile) => throw Exception('Sin conexión');
}

/// Stand-in for the Android service: collects readings in a buffer.
class _FakeTracker extends NativeTracker {
  bool running = false;

  /// The phone had stopped the recording; the next status starts it again.
  bool wasStopped = false;
  final buffer = StringBuffer();
  final _events = StreamController<String>.broadcast();

  void record(double lat, double lon, DateTime t, {double speed = 1.4}) {
    buffer.writeln('$lat,$lon,10.0,${t.millisecondsSinceEpoch},$speed,0.0');
  }

  void emit(String e) => _events.add(e);

  @override
  Stream<String> get events => _events.stream;
  @override
  Future<void> start() async {
    running = true;
  }

  @override
  Future<void> stop() async => running = false;
  @override
  Future<({bool running, DateTime? since, bool restarted})> status() async {
    final r = wasStopped;
    wasStopped = false;
    return (running: running, since: null, restarted: r);
  }
  @override
  Future<String> take() async {
    final s = buffer.toString();
    buffer.clear();
    return s;
  }
}

const _mPerDeg = 111195.0;
final _t0 = DateTime(2026, 11, 2, 8);

/// Walks [meters] north from (5.0, -75.0) at 1,4 m/s, a reading every 5 s.
void _walk(_FakeTracker t, double fromM, double meters) {
  for (var m = fromM; m <= fromM + meters; m += 7) {
    t.record(5.0 + m / _mPerDeg, -75.0,
        _t0.add(Duration(milliseconds: (m / 1.4 * 1000).round())));
  }
}

bool _cleared(AppState s, double m) =>
    s.cells.contains(Cells.keyAt(5.0 + m / _mPerDeg, -75.0));

void main() {
  test('a session recorded with the app closed is picked up on opening',
      () async {
    final store = _MemStore();
    final tracker = _FakeTracker()..running = true;
    // The app was closed; the service kept walking 2 km.
    store.meta['session_start'] = '${_t0.millisecondsSinceEpoch}';
    _walk(tracker, 0, 2000);

    final s = AppState(store: store, osm: _Offline(), tracker: tracker);
    await s.init();

    expect(s.tracking, isTrue);
    expect(s.sessionStart, _t0);
    expect(_cleared(s, 0) && _cleared(s, 1000) && _cleared(s, 2000), isTrue);
    expect(s.distanceM, closeTo(2000, 20));
    expect(store.savedCells, isNotEmpty);
  });

  test('a gap while the phone had closed Bruma is filled in', () async {
    final store = _MemStore();
    final tracker = _FakeTracker()..running = true;
    store.meta['session_start'] = '${_t0.millisecondsSinceEpoch}';
    _walk(tracker, 0, 300);
    final first = AppState(store: store, osm: _Offline(), tracker: tracker);
    await first.init();
    expect(_cleared(first, 300), isTrue);

    // The phone closed everything; nothing was recorded from 300 to 650 m
    // (over 4 minutes), then the watchdog brought the service back.
    _walk(tracker, 650, 300);
    tracker.wasStopped = true;
    final s = AppState(store: store, osm: _Offline(), tracker: tracker);
    var noticed = 0;
    s.recordingStopped.addListener(() => noticed++);
    await s.init();

    expect(noticed, 1);
    for (final m in [350.0, 450.0, 550.0, 650.0, 950.0]) {
      expect(_cleared(s, m), isTrue, reason: 'a $m m');
    }
  });

  test('batches arriving while the app runs are processed', () async {
    final store = _MemStore();
    final tracker = _FakeTracker()..running = true;
    store.meta['session_start'] = '${_t0.millisecondsSinceEpoch}';
    final s = AppState(store: store, osm: _Offline(), tracker: tracker);
    await s.init();

    _walk(tracker, 0, 500);
    tracker.emit('fixes');
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(_cleared(s, 500), isTrue);
  });

  test('stopped from the notification while closed counts the session',
      () async {
    final store = _MemStore();
    final tracker = _FakeTracker(); // not running any more
    store.meta['session_start'] = '${_t0.millisecondsSinceEpoch}';
    _walk(tracker, 0, 800); // recorded before it was stopped

    final s = AppState(store: store, osm: _Offline(), tracker: tracker);
    await s.init();

    expect(s.tracking, isFalse);
    expect(s.sessions, 1);
    expect(_cleared(s, 800), isTrue);
    expect(store.meta['session_start'], '');
  });

  test('stopped from the notification with the app open', () async {
    final store = _MemStore();
    final tracker = _FakeTracker()..running = true;
    store.meta['session_start'] = '${_t0.millisecondsSinceEpoch}';
    final s = AppState(store: store, osm: _Offline(), tracker: tracker);
    await s.init();

    _walk(tracker, 0, 300);
    tracker.running = false;
    tracker.emit('stopped');
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(s.tracking, isFalse);
    expect(s.sessions, 1);
    expect(_cleared(s, 300), isTrue);
  });

  test('parses the service readings', () {
    final fixes = Fix.parseAll('4.6,-74.06,8.5,1793606400000,12.5,90.0\n'
        'basura\n'
        '4.61,-74.06,9.0,1793606405000,-1.0,-1.0\n');
    expect(fixes.length, 2);
    expect(fixes.first.speed, 12.5);
    expect(fixes.last.time.millisecondsSinceEpoch, 1793606405000);
  });
}
