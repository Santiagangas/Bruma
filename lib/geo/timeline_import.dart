import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:latlong2/latlong.dart';

import 'cells.dart';
import 'fill.dart';

/// Reads the Timeline file exported by Google Maps on Android ("Rutas.json",
/// "Timeline.json"): a top-level object whose `semanticSegments` list holds
/// the path points, the trips and the visits. Files run to hundreds of
/// megabytes, so it is read as a stream, one segment at a time.
///
/// The same rules as live exploring apply: 40 m around the path, straight
/// lines between points that are close enough, no flights and no GPS jumps.

/// Limits for joining two points, shared with live exploring.
class PathRules {
  const PathRules({
    required this.maxGapMeters,
    required this.maxPauseGapMeters,
    required this.maxGapSpeed,
  });
  final double maxGapMeters;
  final double maxPauseGapMeters;
  final double maxGapSpeed;
}

/// What is already explored; the import only adds to it.
class ExploredSnapshot {
  const ExploredSnapshot(
      {required this.cells,
      required this.points,
      required this.fills,
      required this.specks});
  final List<int> cells;
  final List<(double, double)> points;
  final List<int> fills;
  final Map<int, int> specks;
}

/// Everything a Timeline file adds to the current progress.
class TimelineImport {
  final List<int> cells = [];

  /// For each of [cells]: when it was first visited (ms), the local day
  /// ("yyyy-mm-dd") and the local hour.
  final List<int> cellTs = [];
  final List<String> cellDay = [];
  final List<int> cellHour = [];

  /// Cells enclosed by the new path: explored, but on no particular day.
  final List<int> enclosed = [];
  final List<(double, double)> points = [];
  final List<int> fills = [];
  final Map<int, int> specks = {};

  /// Metres and seconds travelled per day according to Google, without
  /// flights.
  final Map<String, double> dayMeters = {};
  final Map<String, double> daySeconds = {};

  /// Path points in the file, and the days of the first and last ones.
  int pointsRead = 0;
  String? firstDay;
  String? lastDay;

  int get newCells => cells.length + enclosed.length;
}

/// Growable list of doubles without boxing: a big file has millions.
class _Doubles {
  Float64List _data = Float64List(1024);
  int length = 0;

  void add(double v) {
    if (length == _data.length) {
      _data = Float64List(length * 2)..setAll(0, _data);
    }
    _data[length++] = v;
  }

  double operator [](int i) => _data[i];
}

/// Path points in the order of the file.
class _Track {
  final lat = _Doubles();
  final lon = _Doubles();

  /// Milliseconds since epoch.
  final time = _Doubles();

  /// Local wall-clock hour the point belongs to, as yyyymmddhh.
  final local = _Doubles();

  int get length => lat.length;
}

/// Splits the elements of the `semanticSegments` list out of the bytes of
/// the file, skipping everything else without decoding it.
class SegmentScanner {
  SegmentScanner(this.onSegment);
  final void Function(Uint8List json) onSegment;

  /// Whether the list was in the file at all.
  bool found = false;

  /// The file ended where it should (it was not cut short).
  bool get complete => _started && _depth == 0 && !_inString;

  static const _key = 'semanticSegments';
  bool _started = false;
  int _depth = 0;
  bool _inString = false;
  bool _escaped = false;
  bool _inList = false;

  /// Last string read directly inside the top-level object.
  final List<int> _word = [];
  final BytesBuilder _segment = BytesBuilder(copy: true);

  void add(List<int> data) {
    final chunk = data is Uint8List ? data : Uint8List.fromList(data);
    // Start of the current segment in this chunk, or -1 outside segments.
    var start = _inList && _depth >= 3 ? 0 : -1;
    for (var i = 0; i < chunk.length; i++) {
      final b = chunk[i];
      if (_inString) {
        if (_escaped) {
          _escaped = false;
        } else if (b == 0x5C) {
          _escaped = true;
        } else if (b == 0x22) {
          _inString = false;
        } else if (_depth == 1 && _word.length < 64) {
          _word.add(b);
        }
        continue;
      }
      switch (b) {
        case 0x22: // "
          _inString = true;
          if (_depth == 1) _word.clear();
        case 0x7B: // {
        case 0x5B: // [
          if (!_started) {
            _started = true;
          } else if (_depth == 1 &&
              b == 0x5B &&
              String.fromCharCodes(_word) == _key) {
            _inList = true;
            found = true;
          }
          _depth++;
          if (_inList && _depth == 3) start = i;
        case 0x7D: // }
        case 0x5D: // ]
          _depth--;
          if (_inList && _depth == 2) {
            _segment.add(Uint8List.sublistView(chunk, start, i + 1));
            onSegment(_segment.takeBytes());
            start = -1;
          } else if (_depth == 1) {
            _inList = false;
          }
      }
    }
    if (start >= 0) _segment.add(Uint8List.sublistView(chunk, start));
  }
}

/// "5.1252667°, -74.9673847°" -> (lat, lon), or null.
(double, double)? parseLatLng(Object? text) {
  if (text is! String) return null;
  final parts = text.replaceAll('°', '').split(',');
  if (parts.length != 2) return null;
  final lat = double.tryParse(parts[0].trim());
  final lon = double.tryParse(parts[1].trim());
  if (lat == null || lon == null) return null;
  // The map's projection ends at 85°.
  if (!(lat.abs() <= 85 && lon.abs() <= 180)) return null;
  return (lat, lon);
}

DateTime? _time(Object? text) =>
    text is String && text.length >= 19 ? DateTime.tryParse(text) : null;

/// Reads [path] and works out what it adds to [have]. Runs in a background
/// isolate. [onProgress] gets 0 to 1.
Future<TimelineImport> readTimeline(
    String path, ExploredSnapshot have, PathRules rules,
    {void Function(double)? onProgress}) async {
  final out = TimelineImport();
  final track = _Track();
  final flights = <(double, double)>[];

  void segment(Uint8List bytes) {
    final Object? s;
    try {
      s = jsonDecode(utf8.decode(bytes));
    } on FormatException {
      return; // one damaged segment does not spoil the rest
    }
    if (s is! Map<String, dynamic>) return;
    final points = s['timelinePath'];
    if (points is List) {
      for (final p in points) {
        if (p is! Map) continue;
        final at = parseLatLng(p['point']);
        final time = _time(p['time']);
        if (at == null || time == null) continue;
        final t = p['time'] as String;
        final local = int.tryParse(t.substring(0, 4) +
            t.substring(5, 7) +
            t.substring(8, 10) +
            t.substring(11, 13));
        if (local == null) continue;
        track.lat.add(at.$1);
        track.lon.add(at.$2);
        track.time.add(time.millisecondsSinceEpoch.toDouble());
        track.local.add(local.toDouble());
      }
    }
    final activity = s['activity'];
    if (activity is Map) {
      final from = _time(s['startTime']), to = _time(s['endTime']);
      if (from == null || to == null) return;
      final best = activity['topCandidate'];
      if (best is Map && best['type'] == 'FLYING') {
        flights.add((
          from.millisecondsSinceEpoch.toDouble(),
          to.millisecondsSinceEpoch.toDouble()
        ));
        return;
      }
      final meters = activity['distanceMeters'];
      final seconds = to.difference(from).inSeconds;
      // Over 360 km/h it is a flight Google did not recognise.
      if (meters is! num || meters <= 0 || seconds <= 0) return;
      if (meters / seconds > 100) return;
      final day = (s['startTime'] as String).substring(0, 10);
      out.dayMeters[day] = (out.dayMeters[day] ?? 0) + meters;
      // Slower than 1 km/h: mostly standing still, not time on the move.
      if (meters / seconds > 0.28) {
        out.daySeconds[day] = (out.daySeconds[day] ?? 0) + seconds;
      }
    }
  }

  final file = File(path);
  final size = math.max(1, await file.length());
  final scanner = SegmentScanner(segment);
  var read = 0, shown = 0;
  await for (final chunk in file.openRead()) {
    scanner.add(chunk);
    read += chunk.length;
    final percent = read * 60 ~/ size;
    if (percent > shown) onProgress?.call((shown = percent) / 100);
  }
  if (!scanner.found) {
    throw const FormatException(
        'No es un archivo de Rutas exportado desde Google Maps');
  }
  if (!scanner.complete) {
    throw const FormatException('El archivo está incompleto');
  }
  _trace(track, flights, have, rules, out, onProgress);
  return out;
}

String _dayOf(int local) {
  final d = '${local ~/ 100}'.padLeft(8, '0');
  return '${d.substring(0, 4)}-${d.substring(4, 6)}-${d.substring(6)}';
}

void _trace(
    _Track track,
    List<(double, double)> flights,
    ExploredSnapshot have,
    PathRules rules,
    TimelineImport out,
    void Function(double)? onProgress) {
  // In time order (Google already writes them so, but do not rely on it).
  var order = List<int>.generate(track.length, (i) => i, growable: false);
  for (var i = 1; i < order.length; i++) {
    if (track.time[i] < track.time[i - 1]) {
      order.sort((a, b) {
        final c = track.time[a].compareTo(track.time[b]);
        return c != 0 ? c : a.compareTo(b);
      });
      break;
    }
  }
  out.pointsRead = order.length;
  if (order.isNotEmpty) {
    out.firstDay = _dayOf(track.local[order.first].toInt());
    out.lastDay = _dayOf(track.local[order.last].toInt());
  }

  // Nothing seen from a plane counts.
  flights.sort((a, b) => a.$1.compareTo(b.$1));
  if (flights.isNotEmpty) {
    var f = 0;
    order = order.where((i) {
      final t = track.time[i];
      while (f < flights.length && flights[f].$2 < t) {
        f++;
      }
      return f >= flights.length || t < flights[f].$1;
    }).toList();
  }

  LatLng at(int i) => LatLng(track.lat[i], track.lon[i]);
  double seconds(int a, int b) => (track.time[b] - track.time[a]) / 1000;
  bool tooFast(int a, int b) {
    final d = quickDistance(at(a), at(b)), dt = seconds(a, b);
    return dt <= 0 ? d >= 50 : d / dt >= rules.maxGapSpeed;
  }

  final explored = have.cells.toSet();
  final pointCells = {
    for (final (lat, lon) in have.points) Cells.keyAt(lat, lon)
  };
  final touched = <int>{};

  void reveal(LatLng q, int i) {
    // One circle per cell, as in live exploring.
    if (!pointCells.add(Cells.keyAt(q.latitude, q.longitude))) return;
    out.points.add((q.latitude, q.longitude));
    final local = track.local[i].toInt();
    String? day;
    for (final k in Cells.around(q, Cells.revealRadius)) {
      touched.add(k);
      if (!explored.add(k)) continue;
      out.cells.add(k);
      out.cellTs.add(track.time[i].toInt());
      out.cellDay.add(day ??= _dayOf(local));
      out.cellHour.add(local % 100);
    }
  }

  int? last;
  for (var j = 0; j < order.length; j++) {
    final i = order[j];
    final next = j + 1 < order.length ? order[j + 1] : null;
    if (last != null && next != null) {
      // A point you could not have reached nor left in time is a jump (or
      // an unrecognised flight).
      if (tooFast(last, i) && tooFast(i, next)) continue;
      // So is a single point far off when you are back a moment later.
      if (seconds(last, next) < 300) {
        final a = at(last), b = at(i), c = at(next);
        final out = math.min(quickDistance(a, b), quickDistance(b, c));
        if (out > 150 && quickDistance(a, c) < out / 5) continue;
      }
    }
    final here = at(i);
    if (last != null && !tooFast(last, i)) {
      final from = at(last);
      final d = quickDistance(from, here), dt = seconds(last, i);
      final recent =
          dt < 300 || (d < rules.maxPauseGapMeters && dt < 3 * 3600);
      if (d < rules.maxGapMeters && recent) {
        // Every 20 m the circles still overlap into a smooth strip.
        final steps = (d / 20).ceil();
        for (var s = 1; s < steps; s++) {
          final t = s / steps;
          reveal(
              LatLng(from.latitude + (here.latitude - from.latitude) * t,
                  from.longitude + (here.longitude - from.longitude) * t),
              i);
        }
      }
    }
    reveal(here, i);
    last = i;
  }
  onProgress?.call(.7);
  if (out.points.isEmpty) return;

  // Close the blocks and slivers the new path encloses, together with what
  // was already explored.
  final cover = CoverIndex();
  for (final (lat, lon) in have.points.followedBy(out.points)) {
    cover.add(Cells.lonToX(lon), Cells.latToY(lat),
        Cells.revealRadius / Cells.cellSizeMeters(lat));
  }
  void coverFill(int k) =>
      cover.add(Cells.xOf(k) + .5, Cells.yOf(k) + .5, Filler.fillRadius);
  void coverSpecks(int cell, int mask) {
    for (final (x, y) in Specks.centres(cell, mask)) {
      cover.add(x, y, Specks.radius);
    }
  }

  final filled = have.fills.toSet()..forEach(coverFill);
  have.specks.forEach(coverSpecks);
  for (final k in Filler.pockets(explored, touched)) {
    explored.add(k);
    out.enclosed.add(k);
    touched.add(k);
    if (filled.add(k)) {
      out.fills.add(k);
      coverFill(k);
    }
  }
  onProgress?.call(.75);

  // By areas of about 1 km, so what is remembered while searching stays
  // small however long the history is.
  final groups = <int, List<int>>{};
  for (final k in Filler.withNeighbours(touched)) {
    (groups[Cells.bucketOf(k)] ??= []).add(k);
  }
  var done = 0;
  for (final group in groups.values) {
    Specks.find(cover, group).forEach((cell, mask) {
      out.specks[cell] = (out.specks[cell] ?? 0) | mask;
    });
    cover.trimCache();
    done++;
    if (done % 50 == 0) onProgress?.call(.75 + .25 * done / groups.length);
  }
  out.specks.forEach(coverSpecks);
  for (final cell in out.specks.keys) {
    if (!explored.contains(cell) &&
        cover.coversPoint(Cells.xOf(cell) + .5, Cells.yOf(cell) + .5)) {
      explored.add(cell);
      out.enclosed.add(cell);
    }
  }
  onProgress?.call(1);
}
