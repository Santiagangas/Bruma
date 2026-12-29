import 'dart:async';
import 'dart:convert';
import 'dart:isolate';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:geolocator/geolocator.dart';
import 'package:latlong2/latlong.dart';

import 'data/store.dart';
import 'game/progress.dart';
import 'game/stats.dart';
import 'geo/cells.dart';
import 'geo/fill.dart';
import 'geo/timeline_import.dart';
import 'models.dart';
import 'services/osm.dart';
import 'services/tracker.dart';

/// Land area of the Earth, used for the "% of the world" figure.
const worldLandKm2 = 148940000.0;

/// Gaps between two fixes up to this long are filled with a straight line:
/// enough for a bus losing GPS for a minute on a mountain road.
const maxGapMeters = 1500.0;

/// After a longer pause (the phone stopped the app, or no GPS indoors)
/// the gap is still filled when the two points are this close.
const maxPauseGapMeters = 500.0;

/// Faster than this (162 km/h) a gap is treated as a GPS jump or a flight
/// and is not filled.
const maxGapSpeed = 45.0;

/// From this speed on (about 29 km/h) you are in a vehicle: places are not
/// downloaded on the way, only noted to fetch later.
const vehicleSpeed = 8.0;

/// A GPS reading, whatever produced it (the location stream today, batches
/// from a native service later).
class Fix {
  const Fix(this.lat, this.lon,
      {required this.accuracy,
      required this.time,
      this.speed = -1,
      this.heading = -1});

  factory Fix.fromPosition(Position p) => Fix(p.latitude, p.longitude,
      accuracy: p.accuracy, time: p.timestamp, speed: p.speed, heading: p.heading);

  final double lat;
  final double lon;
  final double accuracy;
  final DateTime time;

  /// m/s, negative when unknown.
  final double speed;

  /// Degrees, negative when unknown.
  final double heading;

  /// Readings from the native service, one CSV line each:
  /// lat,lon,accuracy,timeMillis,speed,heading.
  static List<Fix> parseAll(String csv) {
    final out = <Fix>[];
    for (final line in csv.split('\n')) {
      final f = line.split(',');
      if (f.length < 6) continue;
      final v = [for (final x in f) double.tryParse(x)];
      if (v.any((x) => x == null)) continue;
      out.add(Fix(v[0]!, v[1]!,
          accuracy: v[2]!,
          time: DateTime.fromMillisecondsSinceEpoch(v[3]!.toInt()),
          speed: v[4]!,
          heading: v[5]!));
    }
    return out;
  }
}

/// A place you passed through, in grid units (see [Cells]), with the radius
/// of fog it clears, also in grid units.
class FogPoint {
  FogPoint(double lat, double lon, {this.born})
      : x = Cells.lonToX(lon),
        y = Cells.latToY(lat),
        r = Cells.revealRadius / Cells.cellSizeMeters(lat);

  FogPoint.raw(this.x, this.y, this.r, {this.born});

  /// Clears a whole cell enclosed by explored ground (see [Filler]).
  FogPoint.fill(int key, {this.born})
      : x = Cells.xOf(key) + .5,
        y = Cells.yOf(key) + .5,
        r = Filler.fillRadius;

  final double x;
  final double y;
  final double r;

  /// When it was revealed during this run (null for loaded points); used to
  /// animate the circle opening.
  final DateTime? born;
}

enum EventKind { badge, place, level, city }

class GameEvent {
  GameEvent(this.kind, {this.poi, this.badge, this.city, this.level, this.xp = 0});
  final EventKind kind;
  final Poi? poi;
  final Achievement? badge;
  final City? city;
  final int? level;
  final int xp;
}

/// Where the XP total comes from (shown on the level-up screen).
class XpBreakdown {
  const XpBreakdown(this.cells, this.places, this.extras);
  final int cells;
  final int places;

  /// Cities and badges.
  final int extras;
  int get total => cells + places + extras;
}

/// Counts explored cells per city. Runs in a background isolate because it
/// can mean hundreds of thousands of point-in-polygon tests.
Map<String, int> _countCellsPerCity(
    List<int> cells, Map<String, String> cityGeojson) {
  final cities = [
    for (final e in cityGeojson.entries)
      City(id: e.key, name: '', geojson: e.value)
  ];
  final counts = {for (final c in cities) c.id: 0};
  final byBucket = <int, List<int>>{};
  for (final key in cells) {
    (byBucket[Cells.bucketOf(key)] ??= []).add(key);
  }
  byBucket.forEach((bucket, keys) {
    for (final c in cities) {
      counts[c.id] = counts[c.id]! + c.shape.countInBucket(bucket, keys);
    }
  });
  return counts;
}

Future<Map<String, int>> _countInBackground(
        List<int> cells, Map<String, String> geo) =>
    Isolate.run(() => _countCellsPerCity(cells, geo));

/// A top-level function, so the isolate gets only these lists.
Future<({List<int> cells, List<int> fills, Map<int, int> specks})>
    _backfillInBackground(List<int> cells, List<(double, double)> points,
            List<int> fills, Map<int, int> specks) =>
        Isolate.run(() => backfill(cells, points, fills, specks));

Future<TimelineImport> _readTimelineInBackground(
        String path, ExploredSnapshot have, SendPort progress) =>
    Isolate.run(() => readTimeline(
        path,
        have,
        const PathRules(
            maxGapMeters: maxGapMeters,
            maxPauseGapMeters: maxPauseGapMeters,
            maxGapSpeed: maxGapSpeed),
        onProgress: progress.send));

class AppState extends ChangeNotifier {
  AppState({Store? store, OsmClient? osm, NativeTracker? tracker})
      : _store = store ?? Store(),
        _osm = osm ?? OsmClient(),
        _native = tracker ?? (NativeTracker.supported ? NativeTracker() : null);

  final Store _store;
  final OsmClient _osm;

  /// The native recording service (Android); null elsewhere.
  final NativeTracker? _native;

  /// The native recording service (Android), for its settings screen.
  NativeTracker? get nativeTracker => _native;

  /// The current session is recorded by [_native] rather than the Flutter
  /// location stream.
  bool _nativeSession = false;
  StreamSubscription<String>? _nativeSub;

  /// Whether the app is on screen (readings are then delivered live).
  bool _foreground = true;

  final Set<int> cells = {};
  final Map<int, List<int>> buckets = {};

  /// Fog-clearing points, grouped by bucket for fast drawing.
  final Map<int, List<FogPoint>> fogBuckets = {};
  final Set<int> _pointCells = {};

  /// The same circles thinned out for drawing from far away: per level, at
  /// most one in each square of 2^level cells.
  static const _coarseLevels = [1, 2, 4, 6, 8];
  final List<Set<int>> _coarseTaken = [for (final _ in _coarseLevels) {}];
  final List<Map<int, List<FogPoint>>> _coarseFog = [
    for (final _ in _coarseLevels) {}
  ];

  /// Circles to draw when a pixel is [cellsPerPixel] cells wide, grouped in
  /// squares of 2^shift cells (see [fogGroup]).
  ({int shift, Map<int, List<FogPoint>> groups}) fogFor(double cellsPerPixel) {
    for (var i = _coarseLevels.length - 1; i >= 0; i--) {
      final level = _coarseLevels[i];
      if (1 << level <= cellsPerPixel) {
        return (shift: Cells.bucketShift + level, groups: _coarseFog[i]);
      }
    }
    return (shift: Cells.bucketShift, groups: fogBuckets);
  }

  /// Key of a group of [fogFor]; the same as [Cells.bucketKey].
  static int fogGroup(int gx, int gy) => Cells.bucketKey(gx, gy);

  void _putFog(int bucket, FogPoint p) {
    (fogBuckets[bucket] ??= []).add(p);
    final x = p.x.floor(), y = p.y.floor();
    for (var i = 0; i < _coarseLevels.length; i++) {
      final level = _coarseLevels[i];
      // Taken in a finer level: also taken in the coarser ones.
      if (!_coarseTaken[i].add(Cells.key(x >> level, y >> level))) return;
      final shift = Cells.bucketShift + level;
      (_coarseFog[i][fogGroup(x >> shift, y >> shift)] ??= []).add(p);
    }
  }

  /// Cells cleared because they were enclosed by explored ground.
  final Set<int> _fillCells = {};

  /// Slivers of fog cleared between circles: fine squares by cell, as bit
  /// masks (see [Specks]).
  final Map<int, int> _specks = {};

  /// Every fog circle by cell, to know whether a cell is fully clear.
  final CoverIndex _cover = CoverIndex();

  /// Bumped when badges are unlocked, for the navigation bar dot.
  final ValueNotifier<int> badgesVersion = ValueNotifier(0);

  /// Bumped whenever cells change, so the fog repaints.
  final ValueNotifier<int> cellsVersion = ValueNotifier(0);

  final Map<String, Poi> pois = {};
  final Set<int> _poiTiles = {};
  /// Municipalities you have explored (the "cities" of badges and XP).
  final List<City> cities = [];

  /// Localities, regions and countries, for the scale slider.
  final List<City> areas = [];

  /// Explored cells per area id (cities and [areas]).
  final Map<String, int> cityCells = {};
  final Map<String, int> unlocked = {};
  final Map<String, int> days = {};

  double distanceM = 0;
  int nightCells = 0;
  int earlyCells = 0;
  int sessions = 0;
  double walkSeconds = 0;

  /// Metres walked per day ("yyyy-mm-dd").
  final Map<String, double> dayMeters = {};

  /// Seconds spent moving per day (recorded since [dayStatsSince]).
  final Map<String, double> daySeconds = {};

  /// Sessions started per day (recorded since [dayStatsSince]).
  final Map<String, int> daySessions = {};

  /// First day with time and sessions recorded per day.
  DateTime? dayStatsSince;

  /// Every finished session (recorded since [dayStatsSince]).
  final List<SessionRecord> sessionLog = [];

  /// When each area (municipality, locality…) was first found, in ms.
  final Map<String, int> areaAdded = {};

  /// Your notes about discovered places, by place id.
  final Map<String, String> notes = {};

  bool ready = false;
  bool tracking = false;
  LatLng? position;
  LatLng? lastKnown;
  double? accuracy;
  City? currentCity;

  /// The known area of each kind around you (city included).
  final Map<AreaKind, City> currentAreas = {};

  /// Direction of travel in degrees, when moving.
  double? heading;
  bool moving = false;

  // Current exploration session.
  DateTime? sessionStart;
  double sessionMeters = 0;
  int sessionCells = 0;
  int sessionXpStart = 0;

  /// Bumped when the phone had stopped the recording during a session (it
  /// has been started again); the map then offers "Mantener Bruma activa".
  final ValueNotifier<int> recordingStopped = ValueNotifier(0);

  /// XP gained by the latest fix (for the "+4 XP" bubble); bumps each time.
  final ValueNotifier<(int, int)> gain = ValueNotifier((0, 0));

  /// Asks the map to fly to a point (from Descubrir or a place card). The
  /// number changes on every request.
  final ValueNotifier<(int, LatLng)?> focus = ValueNotifier(null);
  void focusOn(LatLng p) => focus.value = ((focus.value?.$1 ?? 0) + 1, p);

  /// Last time a map tile failed to load (no connection).
  final ValueNotifier<DateTime?> tileError = ValueNotifier(null);

  final _events = StreamController<GameEvent>.broadcast();
  Stream<GameEvent> get events => _events.stream;

  StreamSubscription<Position>? _sub;
  Fix? _lastFix;
  Future<void> _chain = Future.value();
  DateTime _lastMetaSave = DateTime.fromMillisecondsSinceEpoch(0);

  /// Current speed in m/s (from the GPS, or measured between fixes).
  double _speed = 0;
  bool get _inVehicle => _speed > vehicleSpeed;

  // Network use. After a failure (no signal) nothing is attempted until
  // [_netRetryAt], with a growing wait, so the radio is not kept busy in
  // places without coverage.
  DateTime _netRetryAt = DateTime.fromMillisecondsSinceEpoch(0);
  int _netFails = 0;
  bool get _netAllowed => DateTime.now().isAfter(_netRetryAt);

  void _netFailed() {
    _netFails++;
    final minutes = math.min(15, 1 << math.min(_netFails, 4)); // 2, 4, 8, 15
    _netRetryAt = DateTime.now().add(Duration(minutes: minutes));
  }

  void _netOk() {
    final wasDown = _netFails > 0;
    _netFails = 0;
    _netRetryAt = DateTime.fromMillisecondsSinceEpoch(0);
    if (wasDown) unawaited(_drainPending());
  }

  // Area lookups are throttled (Nominatim allows 1 request per second, and
  // we need far less than that).
  bool _cityBusy = false;
  DateTime _lastCityLookup = DateTime.fromMillisecondsSinceEpoch(0);
  final List<LatLng> _cityMisses = [];

  /// Where localities, regions and countries were already looked up this
  /// run, so a place without a locality is not asked about again and again.
  final List<LatLng> _areaChecks = [];

  /// Places explored without signal whose municipality, locality… are still
  /// unknown. Saved, and looked up as soon as there is internet again.
  final List<LatLng> _pendingAreas = [];
  DateTime _lastPendingRun = DateTime.fromMillisecondsSinceEpoch(0);

  /// Zoom-14 tiles whose places still have to be downloaded, the most urgent
  /// first. Saved, so tiles crossed without signal are fetched later.
  final List<int> _pendingTiles = [];
  bool _tilesBusy = false;

  /// Left to look up after importing a Google Maps history: like
  /// [_pendingAreas] and [_pendingTiles], but without a celebration for
  /// every municipality and place of the past.
  final List<LatLng> _importedAreas = [];
  final Set<int> _importedTiles = {};

  // ---------------------------------------------------------------- loading

  Future<void> init() async {
    await _store.open();
    await _loadAll();
    // Award badges already earned with existing progress, without a
    // celebration for each one.
    await _checkBadges(DateTime.now(), silent: true);
    await _restoreSession();
    ready = true;
    notifyListeners();
    // Older progress gets the 40 m radius and closed blocks once.
    unawaited(_backfill(onlyOnce: true));
    // Anything left pending from a trip without signal.
    unawaited(_drainPending());
  }

  /// Picks up what the native service recorded while the app was closed:
  /// the session goes on if it is still running, or is closed if it was
  /// stopped from the notification.
  Future<void> _restoreSession() async {
    final native = _native;
    if (native == null) return;
    try {
      final st = await native.status();
      final saved = int.tryParse((await _store.loadMeta())['session_start'] ?? '');
      if (st.running) {
        _nativeSession = true;
        tracking = true;
        sessionStart = saved != null
            ? DateTime.fromMillisecondsSinceEpoch(saved)
            : st.since ?? DateTime.now();
        sessionMeters = 0;
        sessionCells = 0;
        sessionXpStart = xp;
        // Picks up the path where it was left, so a gap while the phone
        // had stopped the app is filled in.
        _lastFix = await _savedLastFix();
        _listenNative();
        if (st.restarted) recordingStopped.value++;
        await _pullNative();
      } else {
        await _pullNative();
        if (saved != null) {
          // Ended from the notification while the app was closed.
          sessions++;
          await _saveMeta(extra: {
            'session_start': '',
            ..._countSession(DateTime.fromMillisecondsSinceEpoch(saved)),
          });
        }
      }
    } catch (e) {
      debugPrint('No se pudo consultar el servicio de exploración: $e');
    }
  }

  /// Adds a session to the day it started on; returns the value to save.
  Map<String, String> _countSession(DateTime start) {
    final k = dayKey(start);
    daySessions[k] = (daySessions[k] ?? 0) + 1;
    return {'ses:$k': '${daySessions[k]}'};
  }

  /// The last reading saved before the app was closed.
  Future<Fix?> _savedLastFix() async {
    final meta = await _store.loadMeta();
    final lat = double.tryParse(meta['last_lat'] ?? '');
    final lon = double.tryParse(meta['last_lon'] ?? '');
    final t = int.tryParse(meta['last_t'] ?? '');
    if (lat == null || lon == null || t == null) return null;
    return Fix(lat, lon,
        accuracy: 10, time: DateTime.fromMillisecondsSinceEpoch(t));
  }

  Future<void> _loadAll() async {
    cells.clear();
    buckets.clear();
    fogBuckets.clear();
    for (var i = 0; i < _coarseLevels.length; i++) {
      _coarseTaken[i].clear();
      _coarseFog[i].clear();
    }
    _pointCells.clear();
    _fillCells.clear();
    _specks.clear();
    _cover.clear();
    pois.clear();
    _poiTiles.clear();
    cities.clear();
    areas.clear();
    cityCells.clear();
    unlocked.clear();
    days.clear();
    dayMeters.clear();
    daySeconds.clear();
    daySessions.clear();
    sessionLog.clear();
    areaAdded.clear();
    notes.clear();

    final cellList = await _store.loadCells();
    _addToMemory(cellList);
    for (final (lat, lon) in await _store.loadPoints()) {
      _addPoint(lat, lon);
    }
    for (final k in await _store.loadFills()) {
      _addFill(k);
    }
    (await _store.loadSpecks()).forEach(_addSpecks);
    for (final p in await _store.loadPois()) {
      pois[p.id] = p;
    }
    _poiTiles.addAll(await _store.loadPoiTiles());
    for (final c in await _store.loadCities()) {
      (c.kind == AreaKind.ciudad ? cities : areas).add(c);
    }
    unlocked.addAll(await _store.loadBadges());
    // Badges from older versions of the app no longer exist.
    unlocked.removeWhere((id, _) => badgeById(id) == null);
    days.addAll(await _store.loadDays());

    final meta = await _store.loadMeta();
    distanceM = double.tryParse(meta['distance_m'] ?? '') ?? 0;
    nightCells = int.tryParse(meta['night_cells'] ?? '') ?? 0;
    earlyCells = int.tryParse(meta['early_cells'] ?? '') ?? 0;
    sessions = int.tryParse(meta['sessions'] ?? '') ?? 0;
    walkSeconds = double.tryParse(meta['walk_s'] ?? '') ?? 0;
    meta.forEach((k, v) {
      if (k.startsWith('dist:')) {
        dayMeters[k.substring(5)] = double.tryParse(v) ?? 0;
      } else if (k.startsWith('walk:')) {
        daySeconds[k.substring(5)] = double.tryParse(v) ?? 0;
      } else if (k.startsWith('ses:')) {
        daySessions[k.substring(4)] = int.tryParse(v) ?? 0;
      } else if (k.startsWith('note:') && v.isNotEmpty) {
        notes[k.substring(5)] = v;
      }
    });
    final since = int.tryParse(meta['day_stats_since'] ?? '');
    dayStatsSince = since == null ? null : DateTime.fromMillisecondsSinceEpoch(since);
    if (dayStatsSince == null) {
      dayStatsSince = DateTime.now();
      await _store.saveProgress(newCells: const [], ts: 0, day: '', meta: {
        'day_stats_since': '${dayStatsSince!.millisecondsSinceEpoch}',
      });
    }
    sessionLog.addAll(await _store.loadSessions());
    areaAdded.addAll(await _store.loadAreaDates());
    _pendingAreas
      ..clear()
      ..addAll(_decodePoints(meta['pending_areas']));
    _pendingTiles
      ..clear()
      ..addAll(_decodeInts(meta['pending_tiles']));
    _importedAreas
      ..clear()
      ..addAll(_decodePoints(meta['pending_import_areas']));
    _importedTiles
      ..clear()
      ..addAll(_decodeInts(meta['pending_import_tiles']));
    final lat = double.tryParse(meta['last_lat'] ?? '');
    final lon = double.tryParse(meta['last_lon'] ?? '');
    if (lat != null && lon != null) lastKnown = LatLng(lat, lon);
    currentCity = null;
    currentAreas.clear();

    if (cities.isNotEmpty || areas.isNotEmpty) {
      cityCells.addAll(await _countInBackground(
          cellList, {for (final c in allAreas) c.id: c.geojson}));
    }
    if (lastKnown != null) _updateCurrentCity(lastKnown!);
    cellsVersion.value++;
  }

  /// Adds a fog point unless its cell already has one. Returns true if added.
  bool _addPoint(double lat, double lon, {DateTime? born}) {
    final key = Cells.keyAt(lat, lon);
    if (!_pointCells.add(key)) return false;
    final p = FogPoint(lat, lon, born: born);
    _putFog(Cells.bucketOf(key), p);
    _cover.add(p.x, p.y, p.r);
    return true;
  }

  /// Clears a whole cell. Returns true if it was not cleared yet.
  bool _addFill(int key, {DateTime? born}) {
    if (!_fillCells.add(key)) return false;
    final p = FogPoint.fill(key, born: born);
    _putFog(Cells.bucketOf(key), p);
    _cover.add(p.x, p.y, p.r);
    return true;
  }

  /// Clears the fine squares of [mask] in [cell]. Returns the squares that
  /// were not cleared yet.
  int _addSpecks(int cell, int mask, {DateTime? born}) {
    final had = _specks[cell] ?? 0;
    final added = mask & ~had;
    if (added == 0) return 0;
    _specks[cell] = had | added;
    final bucket = Cells.bucketOf(cell);
    for (final (x, y) in Specks.centres(cell, added)) {
      final p = FogPoint.raw(x, y, Specks.radius, born: born);
      _putFog(bucket, p);
      _cover.add(p.x, p.y, p.r);
    }
    return added;
  }

  /// After [fresh] cells and [freshPoints] were explored: closes the small
  /// pockets of fog they enclose and the slivers left between circles.
  /// Cells that end up clear are added to [fresh]. Returns what to save.
  (List<int>, Map<int, int>) _closeGaps(
      Set<int> fresh, List<(double, double)> freshPoints, DateTime now) {
    final fills = <int>[];
    if (fresh.isNotEmpty) {
      final pocket = Filler.pockets(cells, fresh);
      _addToMemory(pocket);
      fresh.addAll(pocket);
      for (final k in pocket) {
        if (_addFill(k, born: now)) fills.add(k);
      }
    }
    // Slivers can only appear next to the new circles.
    final around = Filler.withNeighbours(fresh);
    for (final (lat, lon) in freshPoints) {
      around.addAll(Cells.around(LatLng(lat, lon),
          Cells.revealRadius + Cells.cellSizeMeters(lat)));
    }
    final specks = <int, int>{};
    Specks.find(_cover, around).forEach((cell, mask) {
      final added = _addSpecks(cell, mask, born: now);
      if (added != 0) specks[cell] = _specks[cell]!;
      if (!cells.contains(cell) &&
          _cover.coversPoint(Cells.xOf(cell) + .5, Cells.yOf(cell) + .5)) {
        _addToMemory([cell]);
        fresh.add(cell);
      }
    });
    return (fills, specks);
  }

  /// Applies the 40 m radius and the closing of blocks to progress saved
  /// before them. With [onlyOnce] it runs only the first time.
  Future<void> _backfill({bool onlyOnce = false}) async {
    try {
      if (onlyOnce && (await _store.loadMeta())['fill_v2'] == '1') return;
      final cellList = cells.toList();
      final points = await _store.loadPoints();
      final fills = _fillCells.toList();
      final r = await _backfillInBackground(
          cellList, points, fills, Map.of(_specks));
      await (_chain = _chain.then((_) async {
        final fresh = r.cells.where((k) => !cells.contains(k)).toList();
        _addToMemory(fresh);
        for (final k in r.fills) {
          _addFill(k);
        }
        final specks = <int, int>{};
        r.specks.forEach((cell, mask) {
          if (_addSpecks(cell, mask) != 0) specks[cell] = _specks[cell]!;
        });
        for (final c in allAreas) {
          for (final k in fresh) {
            if (c.shape.containsCell(k)) {
              cityCells[c.id] = (cityCells[c.id] ?? 0) + 1;
            }
          }
        }
        await _store.addFills(
            cells: fresh,
            fills: r.fills,
            specks: specks,
            ts: DateTime.now().millisecondsSinceEpoch,
            meta: const {'fill_v2': '1'});
        if (fresh.isNotEmpty || r.fills.isNotEmpty || specks.isNotEmpty) {
          await _checkBadges(DateTime.now(), silent: true);
          cellsVersion.value++;
          notifyListeners();
        }
      }));
    } catch (e) {
      debugPrint('No se pudo actualizar el progreso anterior: $e');
    }
  }

  void _addToMemory(Iterable<int> keys) {
    for (final k in keys) {
      if (cells.add(k)) {
        (buckets[Cells.bucketOf(k)] ??= []).add(k);
      }
    }
  }

  // ---------------------------------------------------------------- derived

  int get discoveredCount => pois.values.where((p) => p.discovered != null).length;

  XpBreakdown get xpBreakdown {
    var places = 0;
    for (final p in pois.values) {
      if (p.discovered != null) places += p.info.xp;
    }
    return XpBreakdown(cells.length, places,
        xpPerCity * cities.length + xpPerBadge * unlocked.length);
  }

  int get xp => xpBreakdown.total;

  int get level => levelFor(xp);

  /// Area of one cell, in m², at your latitude.
  double get cellAreaM2 => _cellArea;

  double get _cellArea => Cells.cellAreaM2((position ?? lastKnown)?.latitude ?? 0);

  double get exploredKm2 => cells.length * _cellArea / 1e6;

  double get worldPercent => exploredKm2 / worldLandKm2 * 100;

  double cityPercent(City c) => c.percent(cityCells[c.id] ?? 0);

  /// Cities plus localities, regions and countries.
  Iterable<City> get allAreas => cities.followedBy(areas);

  double cityKm2(City c) =>
      (cityCells[c.id] ?? 0) * Cells.cellAreaM2(c.shape.centerLat) / 1e6;

  /// Places inside [c]: (discovered, total).
  (int, int) placesIn(City c) {
    var found = 0, total = 0;
    for (final p in pois.values) {
      if (!c.shape.contains(p.lat, p.lon)) continue;
      total++;
      if (p.discovered != null) found++;
    }
    return (found, total);
  }

  /// Order in which [poi] was discovered (1 = first).
  int discoveryNumber(Poi poi) {
    final at = poi.discovered;
    if (at == null) return 0;
    return pois.values
        .where((p) => p.discovered != null && p.discovered! <= at)
        .length;
  }

  /// The city containing a point, among those already known.
  City? cityAt(double lat, double lon) {
    for (final c in cities) {
      if (c.shape.contains(lat, lon)) return c;
    }
    return null;
  }

  /// First day with exploration, if any.
  DateTime? get firstDay {
    if (days.isEmpty) return null;
    final first = days.keys.reduce((a, b) => a.compareTo(b) <= 0 ? a : b);
    return DateTime.tryParse(first);
  }

  Stats get stats {
    final byCat = <String, int>{};
    for (final p in pois.values) {
      if (p.discovered != null) {
        byCat[p.category] = (byCat[p.category] ?? 0) + 1;
      }
    }
    var maxPct = 0.0;
    String? maxName;
    var completed = 0;
    for (final c in cities) {
      final pct = cityPercent(c);
      if (pct >= completedCityPercent) completed++;
      if (maxName == null || pct > maxPct) {
        maxPct = pct;
        maxName = c.name;
      }
    }
    return Stats(
      cells: cells.length,
      km2: exploredKm2,
      distanceKm: distanceM / 1000,
      pois: discoveredCount,
      poisByCategory: byCat,
      cities: cities.length,
      maxCityPercent: maxPct,
      maxCityName: maxName,
      completedCities: completed,
      bestStreak: bestStreak(days),
      currentStreak: currentStreak(days),
      activeDays: days.values.where((v) => v >= streakMinCells).length,
      sessions: sessions,
      nightCells: nightCells,
      earlyCells: earlyCells,
    );
  }

  /// Locked badge closest to being unlocked.
  Achievement? get nextBadge {
    final s = stats;
    Achievement? best;
    var bestP = -1.0;
    for (final b in badges) {
      if (unlocked.containsKey(b.id)) continue;
      final p = b.progress(s);
      if (p > bestP) {
        bestP = p;
        best = b;
      }
    }
    return best;
  }

  Future<void> setNote(Poi poi, String text) async {
    final t = text.trim();
    if (t.isEmpty) {
      notes.remove(poi.id);
    } else {
      notes[poi.id] = t;
    }
    await _store.saveProgress(
        newCells: const [], ts: 0, day: '', meta: {'note:${poi.id}': t});
    notifyListeners();
  }

  /// Size of the progress database, in bytes.
  Future<int> databaseBytes() => _store.sizeBytes();

  // --------------------------------------------------------------- tracking

  /// Returns an error message for the user, or null on success.
  Future<String?> _ensurePermission() async {
    if (!await Geolocator.isLocationServiceEnabled()) {
      return 'Activa la ubicación (GPS) del teléfono.';
    }
    var perm = await Geolocator.checkPermission();
    if (perm == LocationPermission.denied) {
      perm = await Geolocator.requestPermission();
    }
    if (perm == LocationPermission.denied ||
        perm == LocationPermission.deniedForever) {
      return 'Bruma necesita el permiso de ubicación para despejar la niebla.';
    }
    return null;
  }

  /// Starts an exploration session. On Android it is always recorded by the
  /// native service (with its fixed notification), so it keeps going with
  /// the screen off or another app on top: a plain location stream is cut
  /// off by Android as soon as the app leaves the screen. [background]
  /// decides whether it also goes on after the app is closed from the
  /// recent apps list.
  Future<String?> startTracking({bool background = true}) async {
    if (tracking) return null;
    final error = await _ensurePermission();
    if (error != null) return error;
    sessionStart = DateTime.now();
    sessionMeters = 0;
    sessionCells = 0;
    sessionXpStart = xp;
    _lastFix = null;
    final native = _native;
    if (native != null) {
      await _saveMeta(extra: {
        'session_start': '${sessionStart!.millisecondsSinceEpoch}',
      });
      _nativeSession = true;
      _listenNative();
      await native.start();
    } else {
      _nativeSession = false;
      final settings = AndroidSettings(
        accuracy: LocationAccuracy.best,
        // Every 5 s or 10 m is plenty: each point clears 40 m and the gaps
        // between points are filled, and it lets the GPS rest more.
        distanceFilter: 10,
        intervalDuration: const Duration(seconds: 5),
      );
      _sub = Geolocator.getPositionStream(locationSettings: settings).listen(
        (p) => _chain = _chain
            .then((_) => processFix(Fix.fromPosition(p)))
            .catchError((Object e) {
          debugPrint('Error procesando posición: $e');
        }),
        onError: (Object e) {
          debugPrint('Error de GPS: $e');
          stopTracking();
        },
      );
    }
    tracking = true;
    notifyListeners();
    return null;
  }

  Future<void> stopTracking() async {
    await _sub?.cancel();
    _sub = null;
    if (!tracking) return;
    tracking = false;
    if (_nativeSession) {
      _nativeSession = false;
      await _native?.stop();
      await _pullNative();
      await _nativeSub?.cancel();
      _nativeSub = null;
    }
    final started = sessionStart;
    sessionStart = null;
    moving = false;
    sessions++;
    final extra = <String, String>{'session_start': ''};
    if (started != null) {
      final record = SessionRecord(
        start: started,
        end: DateTime.now(),
        meters: sessionMeters,
        cells: sessionCells,
        xp: math.max(0, xp - sessionXpStart),
      );
      sessionLog.add(record);
      await _store.addSession(record);
      extra.addAll(_countSession(started));
    }
    await _saveMeta(extra: extra);
    await _checkBadges(DateTime.now());
    notifyListeners();
  }

  void _listenNative() {
    _nativeSub ??= _native?.events.listen((e) {
      if (e == 'stopped') {
        unawaited(stopTracking()); // from the notification's Stop button
      } else {
        unawaited(_pullNative());
      }
    });
  }

  /// Processes the readings the native service has collected.
  Future<void> _pullNative() {
    final native = _native;
    if (native == null) return Future.value();
    return _chain = _chain.then((_) async {
      final fixes = Fix.parseAll(await native.take());
      if (fixes.isEmpty) return;
      final levelBefore = level;
      final xpBefore = xp;
      for (var i = 0; i < fixes.length - 1; i++) {
        // A long backlog (the app was closed or another app was on top) is
        // processed without updating the screen or checking badges for
        // every reading: only once, with the last one.
        await processFix(fixes[i], notify: false, quiet: true);
      }
      await processFix(fixes.last, quiet: true);
      await _checkBadges(DateTime.now());
      if (level > levelBefore) {
        _events.add(GameEvent(EventKind.level, level: level));
      }
      final gained = xp - xpBefore;
      if (gained > 0 && _foreground) gain.value = (gain.value.$1 + 1, gained);
      notifyListeners();
    }).catchError((Object e) {
      debugPrint('Error procesando el recorrido: $e');
    });
  }

  /// Tells the session whether the app is on screen: live readings for the
  /// map, or batches every minute or so to save battery.
  void setForeground(bool value) {
    if (_foreground == value) return;
    _foreground = value;
    if (_nativeSession && value) {
      unawaited(_checkRecording());
      unawaited(_pullNative());
    }
  }

  /// Back in the app during a session: makes sure the recording is still
  /// going (the phone may have stopped it) and starts it again if not.
  Future<void> _checkRecording() async {
    try {
      final st = await _native!.status();
      if (st.restarted) recordingStopped.value++;
    } catch (e) {
      debugPrint('No se pudo consultar el servicio de exploración: $e');
    }
  }

  /// One-off location, used by the "centre on me" button when not exploring.
  Future<String?> locateOnce() async {
    final error = await _ensurePermission();
    if (error != null) return error;
    final p = await Geolocator.getCurrentPosition(
        locationSettings:
            const LocationSettings(accuracy: LocationAccuracy.high));
    position = LatLng(p.latitude, p.longitude);
    accuracy = p.accuracy;
    _updateCurrentCity(position!);
    unawaited(_maybeLookupCity(position!));
    notifyListeners();
    return null;
  }

  /// Processes one GPS reading: clears fog, updates counters and saves.
  /// Readings must arrive in time order.
  ///
  /// With [quiet] (the middle of a backlog) badges and level-ups are left
  /// for the caller to check once at the end.
  Future<void> processFix(Fix p, {bool notify = true, bool quiet = false}) async {
    final here = LatLng(p.lat, p.lon);
    position = here;
    accuracy = p.accuracy;
    // Fixes this imprecise would reveal places you never went.
    if (p.accuracy > 40) {
      if (notify) notifyListeners();
      return;
    }

    final levelBefore = level;
    final xpBefore = xp;
    final now = DateTime.now();
    final fresh = <int>{};
    final freshPoints = <(double, double)>[];
    void reveal(LatLng q) {
      if (_addPoint(q.latitude, q.longitude, born: now)) {
        freshPoints.add((q.latitude, q.longitude));
      }
      for (final k in Cells.around(q, Cells.revealRadius)) {
        if (!cells.contains(k)) fresh.add(k);
      }
    }

    final last = _lastFix;
    var measured = -1.0;
    if (last != null) {
      final from = LatLng(last.lat, last.lon);
      final d = quickDistance(from, here);
      final dt = p.time.difference(last.time).inMilliseconds.abs() / 1000;
      if (dt > 0) measured = d / dt;
      // Fill the gap between fixes, unless it looks like a GPS jump or a
      // flight: walking, cycling, car and bus all stay well below the limit.
      final plausible = dt == 0 ? d < 50 : measured < maxGapSpeed;
      // A long pause is filled too when the two points are close: the
      // phone stopped the app for a while and you walked on.
      final recent = dt < 300 || (d < maxPauseGapMeters && dt < 3 * 3600);
      if (d < maxGapMeters && recent && plausible) {
        final steps = (d / 10).ceil().clamp(1, (maxGapMeters / 10).ceil());
        for (var i = 1; i <= steps; i++) {
          final t = i / steps;
          reveal(LatLng(from.latitude + (here.latitude - from.latitude) * t,
              from.longitude + (here.longitude - from.longitude) * t));
        }
        distanceM += d;
        sessionMeters += d;
        final day = dayKey(now);
        dayMeters[day] = (dayMeters[day] ?? 0) + d;
        if (d > 1) {
          walkSeconds += dt;
          daySeconds[day] = (daySeconds[day] ?? 0) + dt;
        }
      } else {
        reveal(here);
      }
    } else {
      reveal(here);
    }
    _speed = p.speed >= 0 ? p.speed : math.max(0, measured);
    moving = _speed > 0.5;
    if (moving && p.heading >= 0) heading = p.heading;
    _lastFix = p;
    lastKnown = here;

    _updateCurrentCity(here);

    var fills = const <int>[];
    var specks = const <int, int>{};
    if (fresh.isNotEmpty || freshPoints.isNotEmpty) {
      _addToMemory(fresh);
      (fills, specks) = _closeGaps(fresh, freshPoints, now);
    }
    if (fresh.isNotEmpty || freshPoints.isNotEmpty) {
      final day = dayKey(now);
      if (fresh.isNotEmpty) days[day] = (days[day] ?? 0) + fresh.length;
      sessionCells += fresh.length;
      if (now.hour >= 22 || now.hour < 4) nightCells += fresh.length;
      if (now.hour >= 4 && now.hour < 8) earlyCells += fresh.length;
      for (final c in allAreas) {
        for (final k in fresh) {
          if (c.shape.containsCell(k)) {
            cityCells[c.id] = (cityCells[c.id] ?? 0) + 1;
          }
        }
      }
      await _store.saveProgress(
        newCells: fresh,
        newPoints: freshPoints,
        newFills: fills,
        newSpecks: specks,
        ts: now.millisecondsSinceEpoch,
        day: day,
        meta: _metaValues(),
      );
      _lastMetaSave = now;
      cellsVersion.value++;
    } else if (now.difference(_lastMetaSave).inSeconds > 30) {
      await _saveMeta();
    }

    await _checkPlaces(here, now);
    _queuePoiTiles(here);
    unawaited(_maybeLookupCity(here));
    unawaited(_drainPending());
    if (quiet) return;
    await _checkBadges(now);
    final levelAfter = level;
    if (levelAfter > levelBefore) {
      _events.add(GameEvent(EventKind.level, level: levelAfter));
    }
    final gained = xp - xpBefore;
    if (gained > 0 && notify) gain.value = (gain.value.$1 + 1, gained);
    if (notify) notifyListeners();
  }

  Map<String, String> _metaValues() {
    final today = dayKey(DateTime.now());
    return {
        'distance_m': distanceM.toStringAsFixed(1),
        'night_cells': '$nightCells',
        'early_cells': '$earlyCells',
        'sessions': '$sessions',
        'walk_s': walkSeconds.toStringAsFixed(0),
        if (dayMeters[today] != null)
          'dist:$today': dayMeters[today]!.toStringAsFixed(1),
        if (daySeconds[today] != null)
          'walk:$today': daySeconds[today]!.toStringAsFixed(0),
        if (lastKnown != null) 'last_lat': '${lastKnown!.latitude}',
        if (lastKnown != null) 'last_lon': '${lastKnown!.longitude}',
        if (_lastFix != null)
          'last_t': '${_lastFix!.time.millisecondsSinceEpoch}',
        'pending_areas': jsonEncode(
            [for (final q in _pendingAreas) [q.latitude, q.longitude]]),
        'pending_tiles': jsonEncode(_pendingTiles),
        'pending_import_areas': jsonEncode(
            [for (final q in _importedAreas) [q.latitude, q.longitude]]),
        'pending_import_tiles': jsonEncode(_importedTiles.toList()),
      };
  }

  Future<void> _saveMeta({Map<String, String> extra = const {}}) async {
    _lastMetaSave = DateTime.now();
    await _store.saveProgress(
        newCells: const [], ts: 0, day: '', meta: {..._metaValues(), ...extra});
  }

  // ----------------------------------------------------------------- places

  Future<void> _checkPlaces(LatLng here, DateTime now) async {
    for (final poi in pois.values) {
      if (poi.discovered != null) continue;
      if ((poi.lat - here.latitude).abs() > 0.002) continue;
      if (quickDistance(poi.point, here) <= poi.discoverRadius) {
        poi.discovered = now.millisecondsSinceEpoch;
        await _store.markDiscovered(poi.id, poi.discovered!);
        _events.add(GameEvent(EventKind.place, poi: poi, xp: poi.info.xp));
      }
    }
  }

  /// Notes the place tiles around [here] for download. In a vehicle only the
  /// tile you are on is noted and nothing is downloaded until you slow down:
  /// on a bus places go by too fast and a trip would mean hundreds of
  /// downloads in a row.
  void _queuePoiTiles(LatLng here) {
    final centre = OsmClient.tileOf(here);
    final wanted = _inVehicle ? [centre] : OsmClient.neighbourhood(centre);
    // The tiles around you go first, ahead of older pending ones.
    for (final t in wanted.reversed) {
      if (_poiTiles.contains(t)) continue;
      _pendingTiles.remove(t);
      _pendingTiles.insert(0, t);
    }
    unawaited(_drainTiles());
  }

  Future<void> _drainTiles() async {
    if (_tilesBusy) return;
    _tilesBusy = true;
    try {
      while (_pendingTiles.isNotEmpty && _netAllowed && !_inVehicle) {
        final tile = _pendingTiles.first;
        try {
          final found = await _osm.poisInTile(tile);
          _netOk();
          await _store.addPois(found, tile, DateTime.now().millisecondsSinceEpoch);
          _poiTiles.add(tile);
          _pendingTiles.remove(tile);
          final added = <Poi>[];
          for (final p in found) {
            if (!pois.containsKey(p.id)) {
              pois[p.id] = p;
              added.add(p);
            }
          }
          await _discoverExplored(added, quiet: _importedTiles.remove(tile));
          await _saveMeta();
          notifyListeners();
        } catch (e) {
          debugPrint('No se pudieron descargar lugares: $e');
          _netFailed();
          break;
        }
        await Future<void>.delayed(const Duration(seconds: 5));
      }
    } finally {
      _tilesBusy = false;
    }
  }

  /// Newly downloaded places you already walked past (e.g. without signal)
  /// count as discovered. Only the first few get their own moment.
  Future<void> _discoverExplored(List<Poi> fresh, {bool quiet = false}) async {
    final now = DateTime.now();
    var shown = 0;
    for (final poi in fresh) {
      if (poi.discovered != null) continue;
      // Explored cells are within 40 m of your path, so look that much less
      // far to match the live rule (path within the discovery radius).
      final r = math.max(10.0, poi.discoverRadius - Cells.revealRadius);
      if (!Cells.around(poi.point, r).any(cells.contains)) continue;
      poi.discovered = now.millisecondsSinceEpoch;
      await _store.markDiscovered(poi.id, poi.discovered!);
      if (shown++ < 3 && !quiet) {
        _events.add(GameEvent(EventKind.place, poi: poi, xp: poi.info.xp));
      }
    }
    if (shown > 0) await _checkBadges(now, silent: quiet);
  }

  // ----------------------------------------------------------------- cities

  void _updateCurrentCity(LatLng here) {
    currentAreas.clear();
    for (final c in allAreas) {
      if (currentAreas.containsKey(c.kind)) continue;
      if (c.shape.contains(here.latitude, here.longitude)) {
        currentAreas[c.kind] = c;
      }
    }
    currentCity = currentAreas[AreaKind.ciudad];
  }

  /// Looks up the municipality, locality, region and country around [here]
  /// when some of them are not known yet. Without signal the place is saved
  /// to look up later.
  Future<void> _maybeLookupCity(LatLng here) async {
    if (_cityBusy) return;
    final needCity = currentCity == null;
    final needOther = AreaKind.values.any((k) => !currentAreas.containsKey(k));
    if (!needCity && !needOther) return;
    if (DateTime.now().difference(_lastCityLookup).inSeconds < 60) return;
    if (needCity) {
      for (final miss in _cityMisses) {
        if (quickDistance(miss, here) < 1000) return;
      }
    } else {
      for (final done in _areaChecks) {
        if (quickDistance(done, here) < 2000) return;
      }
    }
    _lastCityLookup = DateTime.now();
    if (!_netAllowed) {
      if (needCity) _addPendingArea(here);
      return;
    }
    _cityBusy = true;
    try {
      await _identifyAreas(here);
      _areaChecks.add(here);
      if (needCity && currentCity == null) _cityMisses.add(here);
    } catch (e) {
      debugPrint('No se pudo identificar la zona: $e');
      _netFailed();
      if (needCity) _addPendingArea(here);
    } finally {
      _cityBusy = false;
    }
  }

  void _addPendingArea(LatLng p) {
    for (final q in _pendingAreas) {
      if (quickDistance(q, p) < 2000) return;
    }
    if (_pendingAreas.length >= 500) _pendingAreas.removeAt(0);
    _pendingAreas.add(p);
  }

  /// Retries what was left pending without signal right away, e.g. when
  /// the app comes back to the foreground.
  Future<void> syncPending() {
    _netFails = 0;
    _netRetryAt = DateTime.fromMillisecondsSinceEpoch(0);
    _lastPendingRun = DateTime.fromMillisecondsSinceEpoch(0);
    return _drainPending();
  }

  /// Places and tiles still waiting for a connection.
  int get pendingCount =>
      _pendingAreas.length + _importedAreas.length + _pendingTiles.length;

  /// Looks up what was left pending without signal: areas first (they give
  /// percentages and XP), then place tiles.
  Future<void> _drainPending() async {
    if (_cityBusy || !_netAllowed) return;
    if (_pendingAreas.isEmpty &&
        _importedAreas.isEmpty &&
        _pendingTiles.isEmpty) {
      return;
    }
    if (DateTime.now().difference(_lastPendingRun).inMinutes < 2) return;
    _lastPendingRun = DateTime.now();
    _cityBusy = true;
    try {
      while (_pendingAreas.isNotEmpty && _netAllowed) {
        final p = _pendingAreas.first;
        try {
          await _identifyAreas(p);
        } catch (e) {
          debugPrint('Zona pendiente sin conexión: $e');
          _netFailed();
          break;
        }
        _pendingAreas.removeAt(0);
        await _saveMeta();
        await Future<void>.delayed(const Duration(seconds: 2));
      }
      while (_importedAreas.isNotEmpty && _netAllowed) {
        final p = _importedAreas.first;
        // Usually found already with another point of the same municipality.
        final known = cityAt(p.latitude, p.longitude) != null;
        if (!known) {
          try {
            await _identifyAreas(p, quiet: true);
          } catch (e) {
            debugPrint('Zona importada sin conexión: $e');
            _netFailed();
            break;
          }
        }
        _importedAreas.remove(p);
        if (known) continue;
        await _saveMeta();
        await Future<void>.delayed(const Duration(seconds: 2));
      }
    } finally {
      _cityBusy = false;
    }
    unawaited(_drainTiles());
  }

  /// Finds and saves the areas around [p] that are not known yet. Throws if
  /// there is no connection, so the caller can try again later.
  Future<void> _identifyAreas(LatLng p, {bool quiet = false}) async {
    bool knownAt(AreaKind k) => allAreas
        .any((c) => c.kind == k && c.shape.contains(p.latitude, p.longitude));
    final missing = {
      for (final k in AreaKind.values)
        if (!knownAt(k)) k
    };
    if (missing.isEmpty) return;
    final refs = await _osm.areasAt(p);
    _netOk();
    final known = {for (final c in allAreas) c.id};
    var first = true;
    for (final ref in refs) {
      if (known.contains(ref.id) || !missing.contains(ref.kind)) continue;
      // Nominatim allows one request per second.
      if (!first) await Future<void>.delayed(const Duration(milliseconds: 1100));
      first = false;
      final area = await _osm.boundary(ref);
      if (area == null || !area.shape.contains(p.latitude, p.longitude)) {
        continue;
      }
      known.add(area.id);
      // Counts everything explored inside, including earlier trips.
      final counts =
          await _countInBackground(cells.toList(), {area.id: area.geojson});
      final added = DateTime.now().millisecondsSinceEpoch;
      await _store.addCity(area, added);
      areaAdded[area.id] = added;
      cityCells[area.id] = counts[area.id] ?? 0;
      (area.kind == AreaKind.ciudad ? cities : areas).add(area);
      final at = position ?? lastKnown;
      if (at != null) _updateCurrentCity(at);
      if (area.kind == AreaKind.ciudad) {
        if (!quiet) {
          _events.add(GameEvent(EventKind.city, city: area, xp: xpPerCity));
        }
        await _checkBadges(DateTime.now(), silent: quiet);
      }
      notifyListeners();
    }
  }

  static List<LatLng> _decodePoints(String? json) {
    if (json == null || json.isEmpty) return const [];
    try {
      return [
        for (final e in jsonDecode(json) as List<dynamic>)
          LatLng(((e as List<dynamic>)[0] as num).toDouble(),
              (e[1] as num).toDouble())
      ];
    } catch (_) {
      return const [];
    }
  }

  static List<int> _decodeInts(String? json) {
    if (json == null || json.isEmpty) return const [];
    try {
      return [for (final e in jsonDecode(json) as List<dynamic>) e as int];
    } catch (_) {
      return const [];
    }
  }

  // ----------------------------------------------------------------- badges

  Future<void> _checkBadges(DateTime now, {bool silent = false}) async {
    final s = stats;
    for (final b in badges) {
      if (unlocked.containsKey(b.id) || !b.test(s)) continue;
      unlocked[b.id] = now.millisecondsSinceEpoch;
      await _store.addBadge(b.id, now.millisecondsSinceEpoch);
      badgesVersion.value++;
      if (!silent) _events.add(GameEvent(EventKind.badge, badge: b, xp: xpPerBadge));
    }
  }

  // ------------------------------------------------------------ backup/data

  Future<String> exportJson() async => jsonEncode(await _store.exportAll());

  Future<void> importJson(String text) async {
    final data = jsonDecode(text) as Map<String, dynamic>;
    await _store.importAll(data);
    await _loadAll();
    await _checkBadges(DateTime.now());
    badgesVersion.value++;
    notifyListeners();
    unawaited(_backfill());
  }

  /// Reads a Timeline file exported by Google Maps and works out what it
  /// would add. Nothing changes until [applyTimeline].
  Future<TimelineImport> readTimelineFile(String path,
      {void Function(double)? onProgress}) async {
    final port = ReceivePort();
    port.listen((v) => onProgress?.call(v as double));
    try {
      return await _readTimelineInBackground(
          path,
          ExploredSnapshot(
              cells: cells.toList(),
              points: await _store.loadPoints(),
              fills: _fillCells.toList(),
              specks: Map.of(_specks)),
          port.sendPort);
    } finally {
      port.close();
    }
  }

  /// Adds an imported history to the progress, on the days it happened.
  /// Everything already here stays; importing the same file again adds
  /// nothing.
  Future<void> applyTimeline(TimelineImport t) {
    // Between two GPS readings, never in the middle of one.
    final done = _chain.then((_) => _applyTimeline(t));
    _chain = done.catchError((Object e) {
      debugPrint('No se pudo importar el historial: $e');
    });
    return done;
  }

  Future<void> _applyTimeline(TimelineImport t) async {
    final xpBefore = xp;
    // What was explored while the file was being read is not new any more.
    final fresh = <int>[], ts = <int>[];
    final dayCells = <String, int>{};
    var night = 0, early = 0;
    for (var i = 0; i < t.cells.length; i++) {
      if (cells.contains(t.cells[i])) continue;
      fresh.add(t.cells[i]);
      ts.add(t.cellTs[i]);
      final day = t.cellDay[i], hour = t.cellHour[i];
      dayCells[day] = (dayCells[day] ?? 0) + 1;
      if (hour >= 22 || hour < 4) night++;
      if (hour >= 4 && hour < 8) early++;
    }
    final now = DateTime.now();
    for (final k in t.enclosed) {
      if (cells.contains(k)) continue;
      fresh.add(k);
      ts.add(now.millisecondsSinceEpoch);
    }
    final points = [
      for (final p in t.points)
        if (!_pointCells.contains(Cells.keyAt(p.$1, p.$2))) p
    ];
    final fills = [
      for (final k in t.fills)
        if (!_fillCells.contains(k)) k
    ];
    final specks = {
      for (final e in t.specks.entries) e.key: e.value | (_specks[e.key] ?? 0)
    };

    // A day recorded by both keeps the larger figure: it is the same walk.
    final meters = <String, double>{}, seconds = <String, double>{};
    var moreMeters = 0.0, moreSeconds = 0.0;
    t.dayMeters.forEach((day, m) {
      final mine = dayMeters[day] ?? 0;
      if (m <= mine) return;
      meters[day] = m;
      moreMeters += m - mine;
    });
    t.daySeconds.forEach((day, s) {
      final mine = daySeconds[day] ?? 0;
      if (s <= mine) return;
      seconds[day] = s;
      moreSeconds += s - mine;
    });

    await _store.addHistory(
      cells: fresh,
      cellTs: ts,
      points: points,
      fills: fills,
      specks: specks,
      dayCells: dayCells,
      meta: {
        for (final e in meters.entries)
          'dist:${e.key}': e.value.toStringAsFixed(1),
        for (final e in seconds.entries)
          'walk:${e.key}': e.value.toStringAsFixed(0),
        'distance_m': (distanceM + moreMeters).toStringAsFixed(1),
        'walk_s': (walkSeconds + moreSeconds).toStringAsFixed(0),
        'night_cells': '${nightCells + night}',
        'early_cells': '${earlyCells + early}',
      },
    );

    // Saved: now the same in memory.
    _addToMemory(fresh);
    for (final (lat, lon) in points) {
      _addPoint(lat, lon);
    }
    fills.forEach(_addFill);
    specks.forEach(_addSpecks);
    dayCells.forEach((d, n) => days[d] = (days[d] ?? 0) + n);
    dayMeters.addAll(meters);
    daySeconds.addAll(seconds);
    distanceM += moreMeters;
    walkSeconds += moreSeconds;
    nightCells += night;
    earlyCells += early;
    _queueImported(fresh);
    await _saveMeta();
    cellsVersion.value++;
    notifyListeners();

    if (allAreas.isNotEmpty && fresh.isNotEmpty) {
      final added = await _countInBackground(
          fresh, {for (final c in allAreas) c.id: c.geojson});
      added.forEach((id, n) => cityCells[id] = (cityCells[id] ?? 0) + n);
    }
    await _discoverExplored(pois.values.toList(), quiet: true);
    await _checkBadges(now, silent: true);
    // The running session did not earn any of this.
    sessionXpStart += xp - xpBefore;
    notifyListeners();
    unawaited(syncPending());
  }

  /// Notes where to look up municipalities (one point every 5 km or so) and
  /// the tiles whose places to download: only those explored the most, as
  /// years of travel cross thousands. The rest come when you go back.
  void _queueImported(List<int> fresh) {
    const maxTiles = 150, maxAreas = 600;
    List<MapEntry<int, List<int>>> grouped(int zoom) {
      final shift = Cells.zoom - zoom;
      final groups = <int, List<int>>{};
      for (final k in fresh) {
        final id = (Cells.xOf(k) >> shift) * (1 << zoom) + (Cells.yOf(k) >> shift);
        (groups[id] ??= []).add(k);
      }
      return groups.entries.toList()
        ..sort((a, b) => b.value.length.compareTo(a.value.length));
    }

    for (final g in grouped(13).take(maxAreas)) {
      final p = Cells.center(g.value[g.value.length ~/ 2]);
      if (cityAt(p.latitude, p.longitude) == null) _importedAreas.add(p);
    }
    for (final g in grouped(OsmClient.poiTileZoom).take(maxTiles)) {
      if (_poiTiles.contains(g.key) || _pendingTiles.contains(g.key)) continue;
      _pendingTiles.add(g.key);
      _importedTiles.add(g.key);
    }
  }

  Future<void> wipe() async {
    await stopTracking();
    await _store.wipe();
    distanceM = 0;
    nightCells = 0;
    earlyCells = 0;
    sessions = 0;
    walkSeconds = 0;
    lastKnown = null;
    currentCity = null;
    _cityMisses.clear();
    _areaChecks.clear();
    _netFails = 0;
    _netRetryAt = DateTime.fromMillisecondsSinceEpoch(0);
    await _loadAll();
    badgesVersion.value++;
    notifyListeners();
  }
}
