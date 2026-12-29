import 'package:bruma/geo/cells.dart';
import 'package:bruma/geo/fill.dart';
import 'package:bruma/ui/format.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  // A spot in Bogotá, where cells are about 19 m across.
  final origin = Cells.keyAt(4.6488, -74.0636);
  final ox = Cells.xOf(origin), oy = Cells.yOf(origin);
  int k(int dx, int dy) => Cells.key(ox + dx, oy + dy);

  /// A square ring of explored cells, [size] cells per side, [wall] thick.
  Set<int> ring(int size, {int wall = 1}) => {
        for (var x = 0; x < size; x++)
          for (var y = 0; y < size; y++)
            if (x < wall || y < wall || x >= size - wall || y >= size - wall)
              k(x, y)
      };

  test('a small block walked all around is closed', () {
    final explored = ring(5); // 3×3 cells inside, about 57 m
    final pocket = Filler.pockets(explored, explored);
    expect(pocket, hasLength(9));
    expect(pocket, contains(k(2, 2)));
  });

  test('a big area walked around stays in fog', () {
    final explored = ring(12); // 10×10 cells inside, about 190 m
    expect(Filler.pockets(explored, explored), isEmpty);
  });

  test('an open block (one side not walked) stays in fog', () {
    final explored = ring(5)..remove(k(2, 0));
    expect(Filler.pockets(explored, explored), isEmpty);
  });

  test('a cell already covered by circles is not filled again', () {
    final cover = CoverIndex()..add(ox + .5, oy + .5, 2.1);
    expect(cover.coversCell(origin), isTrue);
    expect(cover.coversCell(k(5, 5)), isFalse);
  });

  test('percentages keep every decimal of their scale', () {
    expect(fmtPercentExact(0.00000123456789, 10), '0,0000012346 %');
    expect(fmtPercentExact(0.0000011, 10), '0,0000011000 %');
    expect(fmtPercentExact(12.3456, 4), '12,3456 %');
    expect(fmtPercentExact(0, 8), '0,00000000 %');
  });

  test('the sliver between three crossing circles is cleared', () {
    // Three 40 m circles whose middle stays in fog, as where paths cross.
    final r = Cells.revealRadius / Cells.cellSizeMeters(4.6488);
    final l = r * 1.85;
    final cx = ox + .3, cy = oy + .7;
    final centres = [
      (cx, cy),
      (cx + l, cy),
      (cx + l / 2, cy + l * 0.866),
    ];
    final cover = CoverIndex();
    for (final (x, y) in centres) {
      cover.add(x, y, r);
    }
    final gx = cx + l / 2, gy = cy + l * 0.866 / 3; // centroid
    expect(cover.coversPoint(gx, gy), isFalse);

    final cellsAround = {
      for (var dx = -6; dx <= 8; dx++)
        for (var dy = -6; dy <= 8; dy++) k(dx, dy)
    };
    final found = Specks.find(cover, cellsAround);
    expect(found, isNotEmpty);
    found.forEach((cell, mask) {
      for (final (x, y) in Specks.centres(cell, mask)) {
        cover.add(x, y, Specks.radius);
      }
    });
    // Every spot of the old sliver is clear now.
    for (var a = -1.0; a <= 1.0; a += .05) {
      for (var b = -1.0; b <= 1.0; b += .05) {
        final x = gx + a, y = gy + b;
        final inTriangle = centres.every((c) {
          final dx = x - c.$1, dy = y - c.$2;
          return dx * dx + dy * dy > r * r;
        });
        if (inTriangle) expect(cover.coversPoint(x, y), isTrue);
      }
    }
  });

  test('the edge of the fog is never cleared', () {
    final cover = CoverIndex()..add(ox + .5, oy + .5, 2.1);
    final cellsAround = {
      for (var dx = -4; dx <= 4; dx++)
        for (var dy = -4; dy <= 4; dy++) k(dx, dy)
    };
    expect(Specks.find(cover, cellsAround), isEmpty);
  });
}
