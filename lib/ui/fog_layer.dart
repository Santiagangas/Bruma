import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter_map/flutter_map.dart';

import '../app_state.dart';
import '../geo/cells.dart';
import '../settings.dart';
import 'theme.dart';

/// Covers the map in opaque fog and opens a 40 m circle around every place
/// you have passed through. The edge of each opening has a 1.5 px green
/// border and the fog casts a soft shadow onto the map, as in the design.
class FogLayer extends StatefulWidget {
  const FogLayer({super.key, required this.state, required this.settings});
  final AppState state;
  final Settings settings;

  @override
  State<FogLayer> createState() => _FogLayerState();
}

class _FogLayerState extends State<FogLayer>
    with SingleTickerProviderStateMixin {
  late final Ticker _ticker = createTicker(_tick);
  final _cache = _FogCache();
  DateTime _until = DateTime.fromMillisecondsSinceEpoch(0);

  @override
  void initState() {
    super.initState();
    widget.state.cellsVersion.addListener(_animate);
  }

  @override
  void dispose() {
    widget.state.cellsVersion.removeListener(_animate);
    _ticker.dispose();
    _cache.dispose();
    super.dispose();
  }

  void _animate() {
    _until = DateTime.now().add(_FogPainter.openTime);
    if (!_ticker.isActive) _ticker.start();
  }

  void _tick(Duration _) {
    if (DateTime.now().isAfter(_until)) _ticker.stop();
    setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final camera = MapCamera.of(context);
    final reduce = MediaQuery.of(context).disableAnimations;
    return MobileLayerTransformer(
      child: ListenableBuilder(
        listenable: widget.settings,
        builder: (context, _) => CustomPaint(
          size: camera.size,
          isComplex: true,
          painter: _FogPainter(
            camera: camera,
            state: widget.state,
            fog: widget.settings.fog.color,
            contours: widget.settings.contours,
            now: DateTime.now(),
            animate: !reduce,
            cache: _cache,
          ),
        ),
      ),
    );
  }
}

/// The circles of an area somewhat larger than the screen, ready for the GPU.
/// While the map moves or zooms inside it nothing is computed again.
class _FogBatch {
  _FogBatch._(this.version, this.shift, this.detail, this.area);

  /// What it was made from: progress version, thinning level, and whether
  /// covered ground was simplified.
  final int version;
  final int shift;
  final bool detail;

  /// The area covered, in cells.
  final Rect area;

  /// Circle centres relative to the corner of [area], by radius in cells.
  final Map<double, Float32List> circles = {};

  /// Ground well inside the clearing, as triangles.
  ui.Vertices? solid;

  /// Circles that are still opening.
  final List<FogPoint> opening = [];

  bool serves(int version, int shift, bool detail, Rect view) =>
      this.version == version &&
      this.shift == shift &&
      this.detail == detail &&
      area.left <= view.left &&
      area.top <= view.top &&
      area.right >= view.right &&
      area.bottom >= view.bottom &&
      area.width < 5 * view.width;

  void dispose() => solid?.dispose();

  /// Pixels per cell from which covered ground is worth simplifying.
  static const detailFrom = 2.0;

  static _FogBatch build(AppState state, double unitPx, Rect view, DateTime now,
      {required bool animate}) {
    final (:shift, :groups) = state.fogFor(1 / unitPx);
    final detail = unitPx >= detailFrom;
    final area = Rect.fromLTRB(
        (view.left - view.width / 2).floorToDouble(),
        (view.top - view.height / 2).floorToDouble(),
        (view.right + view.width / 2).ceilToDouble(),
        (view.bottom + view.height / 2).ceilToDouble());
    final b = _FogBatch._(state.cellsVersion.value, shift, detail, area);

    final found = <FogPoint>[];
    void take(FogPoint p) {
      if (p.x < area.left || p.x > area.right) return;
      if (p.y < area.top || p.y > area.bottom) return;
      final born = p.born;
      if (animate &&
          born != null &&
          now.difference(born) < _FogPainter.openTime) {
        b.opening.add(p);
      } else {
        found.add(p);
      }
    }

    int group(double v) => v.floor().clamp(0, Cells.n - 1) >> shift;
    final gx0 = group(area.left), gx1 = group(area.right);
    final gy0 = group(area.top), gy1 = group(area.bottom);
    if ((gx1 - gx0 + 1) * (gy1 - gy0 + 1) < groups.length) {
      for (var gx = gx0; gx <= gx1; gx++) {
        for (var gy = gy0; gy <= gy1; gy++) {
          groups[AppState.fogGroup(gx, gy)]?.forEach(take);
        }
      }
    } else {
      for (final list in groups.values) {
        list.forEach(take);
      }
    }

    final byRadius = <double, List<FogPoint>>{};
    for (final p in detail ? b._simplify(found) : found) {
      // The radius changes a little with latitude; a tenth of a cell (2 m)
      // is enough when seen from afar.
      final r = detail || p.r < 1 ? p.r : (p.r * 10).roundToDouble() / 10;
      (byRadius[detail ? (r * 200).roundToDouble() / 200 : r] ??= []).add(p);
    }
    byRadius.forEach((r, list) {
      final xy = Float32List(list.length * 2);
      for (var i = 0; i < list.length; i++) {
        xy[2 * i] = list[i].x - area.left;
        xy[2 * i + 1] = list[i].y - area.top;
      }
      b.circles[r] = xy;
    });
    return b;
  }

  /// Where you have been many times dozens of circles overlap. Cells well
  /// inside the clearing become plain rectangles ([solid]) and only the
  /// circles that reach beyond them are returned: the outline is the same.
  Iterable<FogPoint> _simplify(List<FogPoint> points) {
    final w = area.width.toInt() + 2, h = area.height.toInt() + 2;
    final covered = Uint8List(w * h);

    // Calls [f] with each cell the circle touches, and whether it covers it
    // whole, until it returns false.
    bool visit(FogPoint p, bool Function(int cell, bool whole) f) {
      final x = p.x - area.left, y = p.y - area.top, r2 = p.r * p.r;
      final x0 = math.max((x - p.r).floor(), 0);
      final x1 = math.min((x + p.r).floor(), w - 1);
      final y0 = math.max((y - p.r).floor(), 0);
      final y1 = math.min((y + p.r).floor(), h - 1);
      for (var cx = x0; cx <= x1; cx++) {
        final nx = x < cx ? cx - x : (x > cx + 1 ? x - cx - 1 : 0.0);
        final fx = math.max((x - cx).abs(), (x - cx - 1).abs());
        for (var cy = y0; cy <= y1; cy++) {
          final ny = y < cy ? cy - y : (y > cy + 1 ? y - cy - 1 : 0.0);
          if (nx * nx + ny * ny > r2) continue;
          final fy = math.max((y - cy).abs(), (y - cy - 1).abs());
          if (!f(cy * w + cx, fx * fx + fy * fy <= r2)) return false;
        }
      }
      return true;
    }

    for (final p in points) {
      visit(p, (cell, whole) {
        if (whole) covered[cell] = 1;
        return true;
      });
    }

    // Deep: covered, and so are its eight neighbours.
    final deep = Uint8List(w * h);
    final corners = <double>[];
    for (var y = 1; y < h - 1; y++) {
      int? start;
      for (var x = 1; x < w; x++) {
        final c = y * w + x;
        final isDeep = x < w - 1 &&
            covered[c] &
                    covered[c - 1] &
                    covered[c + 1] &
                    covered[c - w - 1] &
                    covered[c - w] &
                    covered[c - w + 1] &
                    covered[c + w - 1] &
                    covered[c + w] &
                    covered[c + w + 1] ==
                1;
        if (isDeep) {
          deep[c] = 1;
          start ??= x;
        } else if (start != null) {
          // Overlapping a little, so no seams show.
          final x0 = start - .1, x1 = x + .1, y0 = y - .1, y1 = y + 1.1;
          corners.addAll([x0, y0, x1, y0, x0, y1, x1, y0, x1, y1, x0, y1]);
          start = null;
        }
      }
    }
    if (corners.isNotEmpty) {
      solid = ui.Vertices.raw(
          ui.VertexMode.triangles, Float32List.fromList(corners));
    }
    return points.where((p) => !visit(p, (cell, _) => deep[cell] == 1));
  }
}

class _FogPainter extends CustomPainter {
  _FogPainter({
    required this.camera,
    required this.state,
    required this.fog,
    required this.contours,
    required this.now,
    required this.animate,
    required this.cache,
  });

  final MapCamera camera;
  final AppState state;
  final Color fog;
  final bool contours;
  final DateTime now;
  final bool animate;
  final _FogCache cache;

  /// A new circle opens from its centre in this time.
  static const openTime = Duration(milliseconds: 420);

  static final _clear = Paint()..blendMode = BlendMode.clear;

  /// The shadow the fog casts on the map below its edges, in steps: (shift
  /// down in pixels, darkness from there on). Blurring the whole screen on
  /// every frame, as a soft shadow needs, is what phones do worst.
  static const _shadow = [(1.2, .13), (3.0, 0.0)];
  static const _shadowDark = .25;

  @override
  void paint(Canvas canvas, Size size) {
    final rect = Offset.zero & size;

    // Pixels per grid unit at the current zoom.
    final unitPx = camera.getWorldWidthAtZoom() / Cells.n;
    final origin = camera.pixelOrigin;
    // Circles centred outside the screen can reach into it.
    final reach = Cells.revealRadius /
            Cells.cellSizeMeters(camera.center.latitude.clamp(-80.0, 80.0)) *
            1.2 +
        3 / unitPx;
    final view = Rect.fromLTWH(origin.dx / unitPx, origin.dy / unitPx,
            size.width / unitPx, size.height / unitPx)
        .inflate(reach);
    final batch = cache.batchFor(state, unitPx, view, now, animate: animate);

    final dx = batch.area.left * unitPx - origin.dx;
    final dy = batch.area.top * unitPx - origin.dy;
    void inCells(void Function() draw) {
      canvas.save();
      canvas.translate(dx, dy);
      canvas.scale(unitPx);
      draw();
      canvas.restore();
    }

    // Draws every circle [grow] pixels larger and [down] pixels lower.
    void circles(Paint paint, double grow, double down) {
      paint
        ..strokeCap = StrokeCap.round
        ..style = PaintingStyle.stroke;
      canvas.save();
      canvas.translate(0, down / unitPx);
      void draw(double r, void Function() points) {
        final px = math.max(r * unitPx, 1.5) + grow;
        paint.strokeWidth = 2 * px / unitPx;
        points();
      }

      batch.circles.forEach((r, xy) => draw(
          r, () => canvas.drawRawPoints(ui.PointMode.points, xy, paint)));
      for (final p in batch.opening) {
        final t =
            now.difference(p.born!).inMilliseconds / openTime.inMilliseconds;
        final r = p.r * Curves.easeOutCubic.transform(t.clamp(0.0, 1.0));
        draw(
            r,
            () => canvas.drawPoints(ui.PointMode.points,
                [Offset(p.x - batch.area.left, p.y - batch.area.top)], paint));
      }
      canvas.restore();
    }

    void clearSolid() {
      final solid = batch.solid;
      if (solid != null) canvas.drawVertices(solid, BlendMode.dst, _clear);
    }

    // 1. The shadow. It fades out between zooms 16 and 15: from further away
    // it would only muddy the streets.
    final strength = ((unitPx - 4) / 4).clamp(0.0, 1.0);
    if (strength > 0) {
      canvas.saveLayer(rect, Paint());
      canvas.drawRect(rect,
          Paint()..color = Br.bg.withValues(alpha: _shadowDark * strength));
      inCells(() {
        for (final (down, dark) in _shadow) {
          circles(
              Paint()
                ..color = Br.bg.withValues(alpha: dark * strength)
                ..blendMode = dark == 0 ? BlendMode.clear : BlendMode.src,
              0,
              down);
        }
        clearSolid();
      });
      canvas.restore();
    }

    // 2. The fog with its contour texture, the green border around the
    // openings, and the openings.
    canvas.saveLayer(rect, Paint());
    canvas.drawRect(rect, Paint()..color = fog);
    if (contours) _paintContours(canvas, size, origin);
    inCells(() {
      circles(Paint()..color = Br.green, 1.5, 0);
      circles(Paint()..blendMode = BlendMode.clear, 0, 0);
      clearSolid();
    });
    canvas.restore();
  }

  /// Atlas-style contour lines, anchored to the map so they move with it.
  void _paintContours(Canvas canvas, Size size, Offset origin) {
    final paint = Paint()
      ..color = Br.fogLineFor(fog)
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1
      ..isAntiAlias = true;
    final grid = Paint()
      ..color = Br.fogLineFor(fog)
      ..style = PaintingStyle.stroke
      ..strokeWidth = 0.75;
    const w = _Contours.width, h = _Contours.height;
    final ox = -(origin.dx % w);
    final oy = -(origin.dy % h);
    for (var x = ox; x < size.width; x += w) {
      for (var y = oy; y < size.height; y += h) {
        canvas.save();
        canvas.translate(x, y);
        canvas.drawPath(_Contours.lines, paint);
        canvas.drawRawPoints(ui.PointMode.lines, _Contours.grid, grid);
        canvas.restore();
      }
    }
  }

  @override
  bool shouldRepaint(_FogPainter old) => true;
}

/// Keeps the last [_FogBatch] between frames.
class _FogCache {
  _FogBatch? _batch;

  _FogBatch batchFor(AppState state, double unitPx, Rect view, DateTime now,
      {required bool animate}) {
    final old = _batch;
    if (old != null &&
        old.serves(state.cellsVersion.value, state.fogFor(1 / unitPx).shift,
            unitPx >= _FogBatch.detailFrom, view)) {
      return old;
    }
    old?.dispose();
    return _batch =
        _FogBatch.build(state, unitPx, view, now, animate: animate);
  }

  void dispose() {
    _batch?.dispose();
    _batch = null;
  }
}

/// One 390 × 844 tile of the fog texture, taken from the design.
abstract final class _Contours {
  static const width = 390.0;
  static const height = 844.0;

  static Path _loop(List<double> p) {
    // Closed cubic loop: p = [x0,y0, (c1x,c1y,c2x,c2y,x,y)×4].
    final path = Path()..moveTo(p[0], p[1]);
    for (var i = 2; i + 5 < p.length; i += 6) {
      path.cubicTo(p[i], p[i + 1], p[i + 2], p[i + 3], p[i + 4], p[i + 5]);
    }
    return path..close();
  }

  static Path _scaled(Path p, Offset c, double s) => p.transform(
      (Matrix4.identity()
            ..translateByDouble(c.dx, c.dy, 0, 1)
            ..scaleByDouble(s, s, 1, 1)
            ..translateByDouble(-c.dx, -c.dy, 0, 1))
          .storage);

  static final Path lines = () {
    final a = _loop([250, 230, 250, 165, 296, 140, 336, 146, 380, 152, 402, 196,
      396, 242, 390, 290, 346, 306, 306, 300, 270, 294, 250, 268, 250, 230]);
    final b = _loop([40, 130, 46, 92, 96, 76, 140, 84, 190, 94, 214, 124, 206,
      158, 198, 194, 150, 206, 104, 200, 62, 194, 34, 168, 40, 130]);
    final c = _loop([268, 560, 272, 520, 316, 500, 356, 510, 396, 520, 410, 556,
      400, 592, 390, 628, 344, 640, 308, 628, 278, 618, 264, 592, 268, 560]);
    final out = Path();
    for (final s in [1.0, .76, .52, .28]) {
      out.addPath(_scaled(a, const Offset(330, 225), s), Offset.zero);
    }
    for (final s in [1.0, .72, .44]) {
      out.addPath(_scaled(b, const Offset(124, 142), s), Offset.zero);
    }
    for (final s in [1.0, .7, .4]) {
      out.addPath(_scaled(c, const Offset(336, 570), s), Offset.zero);
    }
    out
      ..moveTo(-10, 760)
      ..cubicTo(60, 730, 120, 770, 190, 742)
      ..cubicTo(260, 714, 320, 750, 400, 720)
      ..moveTo(-10, 790)
      ..cubicTo(70, 762, 130, 800, 200, 774)
      ..cubicTo(270, 748, 330, 782, 400, 754)
      ..moveTo(-10, 318)
      ..cubicTo(40, 300, 70, 330, 120, 316)
      ..moveTo(-10, 336)
      ..cubicTo(44, 318, 76, 350, 128, 334);
    return out;
  }();

  /// Dashed survey grid (dash 2, gap 5), as pairs of points.
  static final Float32List grid = () {
    final out = <double>[];
    void dashed(Offset a, Offset b) {
      final len = (b - a).distance;
      final dir = (b - a) / len;
      for (var d = 0.0; d < len; d += 7) {
        final s = a + dir * d;
        final e = a + dir * math.min(d + 2, len);
        out.addAll([s.dx, s.dy, e.dx, e.dy]);
      }
    }

    for (final x in [0.0, 130.0, 260.0]) {
      dashed(Offset(x, 0), Offset(x, height));
    }
    for (final y in [0.0, 211.0, 422.0, 633.0]) {
      dashed(Offset(0, y), Offset(width, y));
    }
    return Float32List.fromList(out);
  }();
}
