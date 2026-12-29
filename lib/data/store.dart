import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:sqflite/sqflite.dart';

import '../game/stats.dart';
import '../geo/cells.dart';
import '../models.dart';

/// Everything Bruma knows lives in this SQLite file on the phone.
class Store {
  late Database _db;

  Future<void> open() async {
    final dir = await getDatabasesPath();
    _db = await openDatabase(
      p.join(dir, 'bruma.db'),
      version: 6,
      onUpgrade: (db, from, to) async {
        if (from < 2) await _createPoints(db, fromCells: true);
        if (from < 3) await _addAreaKinds(db);
        if (from < 4) await _createFills(db);
        if (from < 5) await _createSpecks(db);
        if (from < 6) await _createSessions(db);
      },
      onCreate: (db, version) async {
        await _createPoints(db, fromCells: false);
        await _createFills(db);
        await _createSpecks(db);
        await _createSessions(db);
        await db.execute(
            'CREATE TABLE cells (id INTEGER PRIMARY KEY, ts INTEGER NOT NULL)');
        await db.execute('CREATE TABLE pois (id TEXT PRIMARY KEY, '
            'name TEXT NOT NULL, category TEXT NOT NULL, lat REAL NOT NULL, '
            'lon REAL NOT NULL, discovered INTEGER)');
        await db.execute(
            'CREATE TABLE poi_tiles (id INTEGER PRIMARY KEY, ts INTEGER NOT NULL)');
        await db.execute('CREATE TABLE cities (id TEXT PRIMARY KEY, '
            'name TEXT NOT NULL, geojson TEXT NOT NULL, ts INTEGER NOT NULL, '
            "kind TEXT NOT NULL DEFAULT 'ciudad', label TEXT)");
        await db.execute(
            'CREATE TABLE badges (id TEXT PRIMARY KEY, ts INTEGER NOT NULL)');
        await db.execute(
            'CREATE TABLE days (day TEXT PRIMARY KEY, cells INTEGER NOT NULL)');
        await db.execute(
            'CREATE TABLE meta (key TEXT PRIMARY KEY, value TEXT NOT NULL)');
      },
    );
  }

  /// Exact places you passed through; each clears a circle of fog.
  static Future<void> _createPoints(Database db,
      {required bool fromCells}) async {
    await db.execute('CREATE TABLE points (id INTEGER PRIMARY KEY '
        'AUTOINCREMENT, lat REAL NOT NULL, lon REAL NOT NULL)');
    if (fromCells) {
      final rows = await db.rawQuery('SELECT id FROM cells');
      final batch = db.batch();
      for (final r in rows) {
        final c = Cells.center(r['id'] as int);
        batch.insert('points', {'lat': c.latitude, 'lon': c.longitude});
      }
      await batch.commit(noResult: true);
    }
  }

  /// Cells cleared because they were enclosed by ground you walked (see
  /// Filler): each clears a circle covering the whole cell.
  static Future<void> _createFills(Database db) =>
      db.execute('CREATE TABLE IF NOT EXISTS fills (id INTEGER PRIMARY KEY)');

  /// Slivers of fog cleared between circles: per cell, a bit mask of the
  /// fine squares cleared (see Specks).
  static Future<void> _createSpecks(Database db) => db.execute(
      'CREATE TABLE IF NOT EXISTS specks (id INTEGER PRIMARY KEY, '
      'mask INTEGER NOT NULL)');

  /// Every exploration session, saved when it ends (since version 6).
  static Future<void> _createSessions(Database db) => db.execute(
      'CREATE TABLE IF NOT EXISTS sessions (start INTEGER PRIMARY KEY, '
      'finish INTEGER NOT NULL, meters REAL NOT NULL, cells INTEGER NOT NULL, '
      'xp INTEGER NOT NULL)');

  Future<List<SessionRecord>> loadSessions() async {
    final rows = await _db.query('sessions', orderBy: 'start');
    return [for (final r in rows) _session(r)];
  }

  static SessionRecord _session(Map<String, Object?> r) => SessionRecord(
        start: DateTime.fromMillisecondsSinceEpoch(r['start'] as int),
        end: DateTime.fromMillisecondsSinceEpoch(r['finish'] as int),
        meters: (r['meters'] as num).toDouble(),
        cells: r['cells'] as int,
        xp: r['xp'] as int,
      );

  static Map<String, Object?> _sessionRow(SessionRecord s) => {
        'start': s.start.millisecondsSinceEpoch,
        'finish': s.end.millisecondsSinceEpoch,
        'meters': s.meters,
        'cells': s.cells,
        'xp': s.xp,
      };

  Future<void> addSession(SessionRecord s) => _db.insert(
      'sessions', _sessionRow(s),
      conflictAlgorithm: ConflictAlgorithm.replace);

  /// When each municipality, locality, region and country was first found.
  Future<Map<String, int>> loadAreaDates() async {
    final rows = await _db.rawQuery('SELECT id, ts FROM cities');
    return {for (final r in rows) r['id'] as String: r['ts'] as int};
  }

  /// The cities table also holds localities, regions and countries.
  static Future<void> _addAreaKinds(Database db) async {
    await db.execute(
        "ALTER TABLE cities ADD COLUMN kind TEXT NOT NULL DEFAULT 'ciudad'");
    await db.execute('ALTER TABLE cities ADD COLUMN label TEXT');
  }

  Future<List<(double, double)>> loadPoints() async {
    final rows = await _db.rawQuery('SELECT lat, lon FROM points');
    return [for (final r in rows) (r['lat'] as double, r['lon'] as double)];
  }

  Future<Map<int, int>> loadSpecks() async {
    final rows = await _db.rawQuery('SELECT id, mask FROM specks');
    return {for (final r in rows) r['id'] as int: r['mask'] as int};
  }

  Future<List<int>> loadFills() async {
    final rows = await _db.rawQuery('SELECT id FROM fills');
    return [for (final r in rows) r['id'] as int];
  }

  /// Adds explored cells and fills without counting them for any day (used
  /// when updating old progress to new rules).
  Future<void> addFills(
      {required Iterable<int> cells,
      required Iterable<int> fills,
      Map<int, int> specks = const {},
      required int ts,
      Map<String, String> meta = const {}}) async {
    await _db.transaction((txn) async {
      final batch = txn.batch();
      for (final c in cells) {
        batch.rawInsert(
            'INSERT OR IGNORE INTO cells (id, ts) VALUES (?, ?)', [c, ts]);
      }
      for (final f in fills) {
        batch.rawInsert('INSERT OR IGNORE INTO fills (id) VALUES (?)', [f]);
      }
      _putSpecks(batch, specks);
      meta.forEach((k, v) {
        batch.insert('meta', {'key': k, 'value': v},
            conflictAlgorithm: ConflictAlgorithm.replace);
      });
      await batch.commit(noResult: true);
    });
  }

  /// Adds an imported history, all of it or nothing. Existing rows are never
  /// changed, except [specks] (complete masks) and [meta]. [dayCells] is
  /// added to each day's count.
  Future<void> addHistory({
    required List<int> cells,
    required List<int> cellTs,
    required List<(double, double)> points,
    required List<int> fills,
    required Map<int, int> specks,
    required Map<String, int> dayCells,
    required Map<String, String> meta,
  }) async {
    await _db.transaction((txn) async {
      // Many rows per statement: there can be millions. Only numbers go in
      // the text of the statement.
      Future<void> insert(
          String into, int count, String Function(int) row) async {
        const size = 400;
        for (var i = 0; i < count; i += size) {
          final end = i + size < count ? i + size : count;
          await txn.execute('INSERT OR $into VALUES '
              '${[for (var j = i; j < end; j++) '(${row(j)})'].join(',')}');
        }
      }

      await insert('IGNORE INTO cells (id, ts)', cells.length,
          (i) => '${cells[i]},${cellTs[i]}');
      await insert('IGNORE INTO points (lat, lon)', points.length,
          (i) => '${points[i].$1},${points[i].$2}');
      await insert('IGNORE INTO fills (id)', fills.length, (i) => '${fills[i]}');
      final masks = specks.entries.toList();
      await insert('REPLACE INTO specks (id, mask)', masks.length,
          (i) => '${masks[i].key},${masks[i].value}');
      final batch = txn.batch();
      dayCells.forEach((day, count) {
        batch.rawInsert(
            'INSERT OR IGNORE INTO days (day, cells) VALUES (?, 0)', [day]);
        batch.rawUpdate(
            'UPDATE days SET cells = cells + ? WHERE day = ?', [count, day]);
      });
      meta.forEach((k, v) {
        batch.insert('meta', {'key': k, 'value': v},
            conflictAlgorithm: ConflictAlgorithm.replace);
      });
      await batch.commit(noResult: true);
    });
  }

  Future<List<int>> loadCells() async {
    final rows = await _db.rawQuery('SELECT id FROM cells');
    return [for (final r in rows) r['id'] as int];
  }

  Future<List<Poi>> loadPois() async {
    final rows = await _db.query('pois');
    return [for (final r in rows) Poi.fromJson(r)];
  }

  Future<List<int>> loadPoiTiles() async {
    final rows = await _db.query('poi_tiles', columns: ['id']);
    return [for (final r in rows) r['id'] as int];
  }

  Future<List<City>> loadCities() async {
    final rows = await _db.query('cities', orderBy: 'ts');
    final out = <City>[];
    for (final r in rows) {
      try {
        out.add(City(
            id: r['id'] as String,
            name: r['name'] as String,
            geojson: r['geojson'] as String,
            kind: City.kindFromName(r['kind'] as String?),
            // Municipalities always get the current label.
            label: r['kind'] == AreaKind.ciudad.name
                ? null
                : r['label'] as String?));
      } catch (_) {
        // Skip a boundary that no longer parses rather than failing startup.
      }
    }
    return out;
  }

  Future<Map<String, int>> loadBadges() async {
    final rows = await _db.query('badges');
    return {for (final r in rows) r['id'] as String: r['ts'] as int};
  }

  Future<Map<String, int>> loadDays() async {
    final rows = await _db.query('days');
    return {for (final r in rows) r['day'] as String: r['cells'] as int};
  }

  Future<Map<String, String>> loadMeta() async {
    final rows = await _db.query('meta');
    return {for (final r in rows) r['key'] as String: r['value'] as String};
  }

  /// Saves newly explored cells plus the counters that change with them.
  Future<void> saveProgress({
    required Iterable<int> newCells,
    Iterable<(double, double)> newPoints = const [],
    Iterable<int> newFills = const [],
    Map<int, int> newSpecks = const {},
    required int ts,
    required String day,
    required Map<String, String> meta,
  }) async {
    await _db.transaction((txn) async {
      final batch = txn.batch();
      var count = 0;
      for (final c in newCells) {
        batch.rawInsert(
            'INSERT OR IGNORE INTO cells (id, ts) VALUES (?, ?)', [c, ts]);
        count++;
      }
      if (count > 0) {
        batch.rawInsert(
            'INSERT OR IGNORE INTO days (day, cells) VALUES (?, 0)', [day]);
        batch.rawUpdate(
            'UPDATE days SET cells = cells + ? WHERE day = ?', [count, day]);
      }
      for (final (lat, lon) in newPoints) {
        batch.insert('points', {'lat': lat, 'lon': lon});
      }
      for (final f in newFills) {
        batch.rawInsert('INSERT OR IGNORE INTO fills (id) VALUES (?)', [f]);
      }
      _putSpecks(batch, newSpecks);
      meta.forEach((k, v) {
        batch.insert('meta', {'key': k, 'value': v},
            conflictAlgorithm: ConflictAlgorithm.replace);
      });
      await batch.commit(noResult: true);
    });
  }

  /// [specks] hold each cell's complete mask (what was there plus the new
  /// squares), so a plain replace keeps everything.
  static void _putSpecks(Batch batch, Map<int, int> specks) {
    specks.forEach((cell, mask) {
      batch.insert('specks', {'id': cell, 'mask': mask},
          conflictAlgorithm: ConflictAlgorithm.replace);
    });
  }

  Future<void> addPois(List<Poi> pois, int tile, int ts) async {
    await _db.transaction((txn) async {
      final batch = txn.batch();
      for (final poi in pois) {
        batch.insert('pois', poi.toJson(),
            conflictAlgorithm: ConflictAlgorithm.ignore);
      }
      batch.insert('poi_tiles', {'id': tile, 'ts': ts},
          conflictAlgorithm: ConflictAlgorithm.replace);
      await batch.commit(noResult: true);
    });
  }

  Future<void> markDiscovered(String poiId, int ts) => _db.update(
      'pois', {'discovered': ts},
      where: 'id = ? AND discovered IS NULL', whereArgs: [poiId]);

  Future<void> addCity(City city, int ts) => _db.insert(
      'cities',
      {
        'id': city.id,
        'name': city.name,
        'geojson': city.geojson,
        'ts': ts,
        'kind': city.kind.name,
        'label': city.label,
      },
      conflictAlgorithm: ConflictAlgorithm.ignore);

  Future<void> addBadge(String id, int ts) => _db.insert(
      'badges', {'id': id, 'ts': ts},
      conflictAlgorithm: ConflictAlgorithm.ignore);

  /// Full dump used for the backup file.
  Future<Map<String, dynamic>> exportAll() async {
    final cities = await _db.query('cities');
    final cells = await _db.query('cells');
    return {
      'app': 'bruma',
      'version': 2,
      'points': [
        for (final (lat, lon) in await loadPoints()) [lat, lon]
      ],
      'fills': await loadFills(),
      'sessions': [
        for (final r in await _db.query('sessions')) r
      ],
      'specks': [
        for (final e in (await loadSpecks()).entries) [e.key, e.value]
      ],
      'exported': DateTime.now().toIso8601String(),
      'cells': [
        for (final r in cells) [r['id'], r['ts']]
      ],
      'pois': [for (final p in await loadPois()) p.toJson()],
      'cities': cities,
      'badges': await loadBadges(),
      'days': await loadDays(),
      'meta': await loadMeta(),
    };
  }

  /// Merges a backup into the current data (nothing already here is lost).
  Future<void> importAll(Map<String, dynamic> data) async {
    if (data['app'] != 'bruma') {
      throw const FormatException('No es un respaldo de Bruma');
    }
    final current = await loadMeta();
    final mySpecks = await loadSpecks();
    final pointCells = {
      for (final (lat, lon) in await loadPoints()) Cells.keyAt(lat, lon)
    };
    await _db.transaction((txn) async {
      final batch = txn.batch();
      for (final c in data['cells'] as List<dynamic>) {
        final pair = c as List<dynamic>;
        batch.rawInsert('INSERT OR IGNORE INTO cells (id, ts) VALUES (?, ?)',
            [pair[0], pair[1]]);
      }
      // At most one point per cell, the same rule the app uses while
      // exploring, so importing the same backup twice adds nothing.
      void addPoint(double lat, double lon) {
        if (pointCells.add(Cells.keyAt(lat, lon))) {
          batch.insert('points', {'lat': lat, 'lon': lon});
        }
      }

      final points = data['points'] as List<dynamic>?;
      if (points != null) {
        for (final pt in points) {
          final pair = pt as List<dynamic>;
          addPoint((pair[0] as num).toDouble(), (pair[1] as num).toDouble());
        }
      } else {
        // Old backup without points: use the centre of each cell.
        for (final c in data['cells'] as List<dynamic>) {
          final centre = Cells.center((c as List<dynamic>)[0] as int);
          addPoint(centre.latitude, centre.longitude);
        }
      }
      for (final r in (data['sessions'] as List<dynamic>?) ?? const []) {
        batch.insert('sessions', Map<String, Object?>.from(r as Map),
            conflictAlgorithm: ConflictAlgorithm.ignore);
      }
      for (final e in (data['specks'] as List<dynamic>?) ?? const []) {
        final pair = e as List<dynamic>;
        final cell = pair[0] as int;
        batch.insert(
            'specks', {'id': cell, 'mask': (mySpecks[cell] ?? 0) | (pair[1] as int)},
            conflictAlgorithm: ConflictAlgorithm.replace);
      }
      for (final f in (data['fills'] as List<dynamic>?) ?? const []) {
        batch.rawInsert('INSERT OR IGNORE INTO fills (id) VALUES (?)', [f]);
      }
      for (final pj in data['pois'] as List<dynamic>) {
        final poi = Poi.fromJson(pj as Map<String, dynamic>);
        batch.insert('pois', poi.toJson(),
            conflictAlgorithm: ConflictAlgorithm.ignore);
        if (poi.discovered != null) {
          batch.update('pois', {'discovered': poi.discovered},
              where: 'id = ? AND discovered IS NULL', whereArgs: [poi.id]);
        }
      }
      for (final cj in data['cities'] as List<dynamic>) {
        batch.insert('cities', Map<String, Object?>.from(cj as Map),
            conflictAlgorithm: ConflictAlgorithm.ignore);
      }
      (data['badges'] as Map<String, dynamic>).forEach((k, v) {
        batch.insert('badges', {'id': k, 'ts': v},
            conflictAlgorithm: ConflictAlgorithm.ignore);
      });
      (data['days'] as Map<String, dynamic>).forEach((k, v) {
        batch.insert('days', {'day': k, 'cells': 0},
            conflictAlgorithm: ConflictAlgorithm.ignore);
        batch.rawUpdate('UPDATE days SET cells = MAX(cells, ?) WHERE day = ?',
            [v, k]);
      });
      // Counters keep the larger value; the last position is only filled in
      // when this phone has none yet.
      (data['meta'] as Map<String, dynamic>).forEach((k, v) {
        // Pending lookups and the running session belong to this phone.
        if (k.startsWith('pending_') || k == 'session_start') return;
        final mine = double.tryParse(current[k] ?? '');
        final theirs = double.tryParse('$v');
        final take = k.startsWith('note:')
            ? (current[k] ?? '').isEmpty
            : mine == null ||
                (!k.startsWith('last_') && theirs != null && theirs > mine);
        if (take) {
          batch.insert('meta', {'key': k, 'value': '$v'},
              conflictAlgorithm: ConflictAlgorithm.replace);
        }
      });
      await batch.commit(noResult: true);
    });
  }

  /// Size of the database file in bytes (0 if unknown).
  Future<int> sizeBytes() async {
    try {
      return await File(_db.path).length();
    } catch (_) {
      return 0;
    }
  }

  Future<void> wipe() async {
    await _db.transaction((txn) async {
      for (final t in [
        'cells',
        'points',
        'fills',
        'specks',
        'sessions',
        'pois',
        'poi_tiles',
        'cities',
        'badges',
        'days',
        'meta'
      ]) {
        await txn.delete(t);
      }
    });
  }
}
