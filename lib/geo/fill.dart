import 'dart:math' as math;

import 'package:latlong2/latlong.dart';

import 'cells.dart';

/// Closes the gaps you cannot walk into.
///
/// Going around a big block leaves its middle in fog: houses and private
/// land nobody can enter. Two rules clear it:
///
/// * **Pockets**: unexplored cells completely surrounded by explored ones,
///   if the pocket is at most [maxPocketSide] metres across, count as
///   explored. You went all the way around it.
/// * **Specks**: slivers of fog left between circles, closed in by clear
///   ground, are cleared too (see [Specks]).
///
/// Both clear a [fillRadius] circle on each cell, enough to cover the whole
/// square, so no fog is left behind.
abstract final class Filler {
  /// Largest pocket closed automatically, measured across in both
  /// directions. A 50 m patch of fog can touch four 19 m cells, so this
  /// allows a little more than 50 m.
  static const double maxPocketSide = 80;

  /// Radius of the circle that clears a filled cell, in cells. Half the
  /// diagonal (0.707) covers the square; a little more hides the seams.
  static const double fillRadius = 0.75;

  static const _n4 = [(1, 0), (-1, 0), (0, 1), (0, -1)];
  static const _n8 = [
    (1, 0), (-1, 0), (0, 1), (0, -1),
    (1, 1), (1, -1), (-1, 1), (-1, -1),
  ];

  /// Largest pocket, in cells per side, at latitude [lat].
  static int maxSpan(double lat) =>
      math.max(1, (maxPocketSide / Cells.cellSizeMeters(lat)).floor());

  static int? _neighbour(int key, int dx, int dy) {
    final x = Cells.xOf(key) + dx;
    final y = Cells.yOf(key) + dy;
    if (x < 0 || y < 0 || x >= Cells.n || y >= Cells.n) return null;
    return Cells.key(x, y);
  }

  /// Unexplored cells in small enclosed pockets that touch [around].
  static Set<int> pockets(Set<int> explored, Iterable<int> around) {
    final out = <int>{};
    // Cells known to belong to big, open regions: reaching one means the
    // region being explored is open too.
    final open = <int>{};
    int? span;
    for (final k in around) {
      span ??= maxSpan(Cells.center(k).latitude);
      for (final (dx, dy) in _n4) {
        final start = _neighbour(k, dx, dy);
        if (start == null ||
            explored.contains(start) ||
            open.contains(start) ||
            out.contains(start)) {
          continue;
        }
        final region = <int>{};
        if (_flood(explored, start, open, span, region)) {
          out.addAll(region);
        } else {
          open.addAll(region);
        }
      }
    }
    return out;
  }

  /// Collects the unexplored region around [start] into [region]. Returns
  /// false as soon as it turns out too big (it opens onto unexplored land).
  static bool _flood(Set<int> explored, int start, Set<int> open, int span,
      Set<int> region) {
    final queue = <int>[start];
    region.add(start);
    var minX = Cells.xOf(start), maxX = minX;
    var minY = Cells.yOf(start), maxY = minY;
    for (var i = 0; i < queue.length; i++) {
      for (final (dx, dy) in _n4) {
        final next = _neighbour(queue[i], dx, dy);
        // The edge of the world is never a wall.
        if (next == null || open.contains(next)) return false;
        if (explored.contains(next) || !region.add(next)) continue;
        queue.add(next);
        final x = Cells.xOf(next), y = Cells.yOf(next);
        minX = math.min(minX, x);
        maxX = math.max(maxX, x);
        minY = math.min(minY, y);
        maxY = math.max(maxY, y);
        if (maxX - minX >= span || maxY - minY >= span) return false;
      }
    }
    return true;
  }

  /// [keys] plus their eight neighbours.
  static Set<int> withNeighbours(Iterable<int> keys) {
    final out = <int>{};
    for (final k in keys) {
      out.add(k);
      for (final (dx, dy) in _n8) {
        final nk = _neighbour(k, dx, dy);
        if (nk != null) out.add(nk);
      }
    }
    return out;
  }

  /// Explored, and so are its eight neighbours.
  static bool isInterior(Set<int> explored, int key) {
    if (!explored.contains(key)) return false;
    for (final (dx, dy) in _n8) {
      final nk = _neighbour(key, dx, dy);
      if (nk == null || !explored.contains(nk)) return false;
    }
    return true;
  }
}

/// The fog-clearing circles by cell, to tell whether a spot is clear.
/// Coordinates and radii are in cells (see [Cells]).
class CoverIndex {
  final Map<int, List<(double, double, double)>> _byCell = {};

  /// Largest radius added, in cells; bounds how far a search looks.
  double _maxR = 0;

  /// Circles near each cell, kept until the next [add].
  final Map<int, List<(double, double, double)>> _near = {};

  void add(double x, double y, double r) {
    final key = Cells.key(
        x.floor().clamp(0, Cells.n - 1), y.floor().clamp(0, Cells.n - 1));
    (_byCell[key] ??= []).add((x, y, r));
    if (r > _maxR) _maxR = r;
    _near.clear();
  }

  void clear() {
    _byCell.clear();
    _near.clear();
    _maxR = 0;
  }

  /// Forgets the remembered searches once there are many of them.
  void trimCache() {
    if (_near.length > 50000) _near.clear();
  }

  /// Every circle that can reach cell (cx, cy).
  List<(double, double, double)> near(int cx, int cy) {
    final key = Cells.key(cx, cy);
    final cached = _near[key];
    if (cached != null) return cached;
    final span = _maxR.ceil() + 1;
    final out = <(double, double, double)>[];
    for (var dx = -span; dx <= span; dx++) {
      for (var dy = -span; dy <= span; dy++) {
        final x = cx + dx, y = cy + dy;
        if (x < 0 || y < 0 || x >= Cells.n || y >= Cells.n) continue;
        final list = _byCell[Cells.key(x, y)];
        if (list == null) continue;
        for (final c in list) {
          // Keep it only if it reaches the cell's square at all.
          final ex = math.max(0.0, math.max(cx - c.$1, c.$1 - (cx + 1)));
          final ey = math.max(0.0, math.max(cy - c.$2, c.$2 - (cy + 1)));
          if (ex * ex + ey * ey <= c.$3 * c.$3) out.add(c);
        }
      }
    }
    // Biggest first: a point is usually inside one of them.
    out.sort((a, b) => b.$3.compareTo(a.$3));
    return _near[key] = out;
  }

  /// Whether point (x, y) is inside some circle.
  bool coversPoint(double x, double y) {
    final cx = x.floor(), cy = y.floor();
    if (cx < 0 || cy < 0 || cx >= Cells.n || cy >= Cells.n) return false;
    for (final (px, py, r) in near(cx, cy)) {
      final dx = x - px, dy = y - py;
      if (dx * dx + dy * dy <= r * r) return true;
    }
    return false;
  }

  /// Whether a single circle covers the whole cell (the usual case inside
  /// explored ground, and a quick way to skip it).
  bool oneCircleCovers(int key) {
    final cx = Cells.xOf(key), cy = Cells.yOf(key);
    for (final (px, py, r) in near(cx, cy)) {
      final fx = math.max((px - cx).abs(), (px - cx - 1).abs());
      final fy = math.max((py - cy).abs(), (py - cy - 1).abs());
      if (fx * fx + fy * fy <= r * r) return true;
    }
    return false;
  }

  /// Sample points of a cell: corners (slightly inside), edge midpoints and
  /// centre. If all are inside some circle, no fog is visible on it.
  static const _samples = [0.04, 0.5, 0.96];

  bool coversCell(int key) {
    if (oneCircleCovers(key)) return true;
    final cx = Cells.xOf(key), cy = Cells.yOf(key);
    for (final fx in _samples) {
      for (final fy in _samples) {
        if (!coversPoint(cx + fx, cy + fy)) return false;
      }
    }
    return true;
  }
}

/// The small leftovers: slivers of fog a few metres wide that stay between
/// circles where paths cross. They are found on a fine grid of
/// [sub]×[sub] squares per cell (about 5 m): a square counts as fog unless
/// it is completely clear, so no sliver can hide between samples. Every
/// group of fog squares closed in by clear ground (up to
/// [Filler.maxPocketSide] across) is cleared with small circles, one per
/// square.
///
/// A cell's cleared squares are kept as a bit mask (bit i * sub + j).
abstract final class Specks {
  static const int sub = 4;

  /// Radius of the circle that clears one square, in cells.
  static const double radius = 0.75 / sub;

  /// Fine grid columns (and rows) across the world.
  static const int _fn = Cells.n * sub;

  static int _fkey(int fx, int fy) => fx * _fn + fy;

  /// Centres (in cells) of the squares set in [mask] of [cell].
  static Iterable<(double, double)> centres(int cell, int mask) sync* {
    final cx = Cells.xOf(cell), cy = Cells.yOf(cell);
    for (var i = 0; i < sub; i++) {
      for (var j = 0; j < sub; j++) {
        if (mask & (1 << (i * sub + j)) == 0) continue;
        yield (cx + (i + .5) / sub, cy + (j + .5) / sub);
      }
    }
  }

  /// Corners (slightly inside) and centre of a square, as fractions of it.
  static const _probe = [
    (.02, .02), (.98, .02), (.02, .98), (.98, .98), (.5, .5),
    (.5, .02), (.02, .5), (.98, .5), (.5, .98),
  ];

  /// Enclosed fog squares in or next to [cells], by cell. [cover] must
  /// hold every circle drawn on the map.
  static Map<int, int> find(CoverIndex cover, Iterable<int> cells) {
    final clearCache = <int, bool>{};
    final wholeCell = <int, bool>{};

    bool isClear(int fx, int fy) {
      final k = _fkey(fx, fy);
      final known = clearCache[k];
      if (known != null) return known;
      final cell = Cells.key(fx ~/ sub, fy ~/ sub);
      var clear = wholeCell[cell] ??= cover.oneCircleCovers(cell);
      if (!clear) {
        clear = true;
        for (final (a, b) in _probe) {
          if (!cover.coversPoint((fx + a) / sub, (fy + b) / sub)) {
            clear = false;
            break;
          }
        }
      }
      return clearCache[k] = clear;
    }

    final out = <int, int>{};
    final open = <int>{};
    final taken = <int>{};
    int? span;
    for (final cell in cells) {
      span ??= math.max(
          2,
          (Filler.maxPocketSide /
                  (Cells.cellSizeMeters(Cells.center(cell).latitude) / sub))
              .floor());
      if (wholeCell[cell] ??= cover.oneCircleCovers(cell)) continue;
      final bx = Cells.xOf(cell) * sub, by = Cells.yOf(cell) * sub;
      for (var i = 0; i < sub; i++) {
        for (var j = 0; j < sub; j++) {
          final fx = bx + i, fy = by + j;
          final k = _fkey(fx, fy);
          if (open.contains(k) || taken.contains(k) || isClear(fx, fy)) {
            continue;
          }
          // Flood the fog around this square.
          final region = <int>{k};
          final queue = <(int, int)>[(fx, fy)];
          var minX = fx, maxX = fx, minY = fy, maxY = fy;
          var closed = true;
          for (var q = 0; q < queue.length && closed; q++) {
            final (x, y) = queue[q];
            for (final (dx, dy) in const [(1, 0), (-1, 0), (0, 1), (0, -1)]) {
              final nx = x + dx, ny = y + dy;
              if (nx < 0 || ny < 0 || nx >= _fn || ny >= _fn) {
                closed = false;
                break;
              }
              final nk = _fkey(nx, ny);
              if (open.contains(nk)) {
                closed = false;
                break;
              }
              if (region.contains(nk) || isClear(nx, ny)) continue;
              region.add(nk);
              queue.add((nx, ny));
              minX = math.min(minX, nx);
              maxX = math.max(maxX, nx);
              minY = math.min(minY, ny);
              maxY = math.max(maxY, ny);
              if (maxX - minX >= span || maxY - minY >= span) {
                closed = false;
                break;
              }
            }
          }
          if (!closed) {
            open.addAll(region);
            continue;
          }
          taken.addAll(region);
          for (final rk in region) {
            final x = rk ~/ _fn, y = rk % _fn;
            final c = Cells.key(x ~/ sub, y ~/ sub);
            out[c] = (out[c] ?? 0) | (1 << ((x % sub) * sub + (y % sub)));
          }
        }
      }
    }
    return out;
  }
}

/// Pass over saved progress: cells newly inside the 40 m circles, closed
/// blocks and the slivers of fog between circles. Runs in a background
/// isolate.
///
/// [points] are the saved path points (lat, lon). Returns the cells to add
/// as explored, the cells to clear whole and the fog squares to clear.
({List<int> cells, List<int> fills, Map<int, int> specks}) backfill(
    List<int> cellList,
    List<(double, double)> points,
    List<int> oldFills,
    Map<int, int> oldSpecks) {
  final explored = cellList.toSet();
  final added = <int>{};
  final cover = CoverIndex();
  for (final (lat, lon) in points) {
    final x = Cells.lonToX(lon), y = Cells.latToY(lat);
    cover.add(x, y, Cells.revealRadius / Cells.cellSizeMeters(lat));
    for (final k in Cells.around(LatLng(lat, lon), Cells.revealRadius)) {
      if (explored.add(k)) added.add(k);
    }
  }
  final filled = oldFills.toSet();
  for (final k in filled) {
    cover.add(Cells.xOf(k) + .5, Cells.yOf(k) + .5, Filler.fillRadius);
  }
  oldSpecks.forEach((cell, mask) {
    for (final (x, y) in Specks.centres(cell, mask)) {
      cover.add(x, y, Specks.radius);
    }
  });
  final fills = <int>[];
  final pocket = Filler.pockets(explored, explored.toList());
  explored.addAll(pocket);
  added.addAll(pocket);
  for (final k in pocket) {
    if (!filled.add(k)) continue;
    fills.add(k);
    cover.add(Cells.xOf(k) + .5, Cells.yOf(k) + .5, Filler.fillRadius);
  }
  final specks = Specks.find(cover, Filler.withNeighbours(explored));
  specks.forEach((cell, mask) {
    for (final (x, y) in Specks.centres(cell, mask)) {
      cover.add(x, y, Specks.radius);
    }
  });
  // A cell whose centre is now clear counts as explored.
  for (final cell in specks.keys) {
    if (explored.contains(cell)) continue;
    if (cover.coversPoint(Cells.xOf(cell) + .5, Cells.yOf(cell) + .5)) {
      explored.add(cell);
      added.add(cell);
    }
  }
  return (cells: added.toList(), fills: fills, specks: specks);
}
