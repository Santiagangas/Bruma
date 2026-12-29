import 'package:bruma/geo/shape.dart';
import 'package:flutter_test/flutter_test.dart';

GeoShape _box(double s, double w, double n, double e) => GeoShape.fromGeoJson({
      'type': 'Polygon',
      'coordinates': [
        [
          [w, s], [e, s], [e, n], [w, n], [w, s],
        ]
      ],
    })!;

void main() {
  test('area of a 1° square at the equator', () {
    // Spherical value: R² · Δλ · (sin φ2 − sin φ1) ≈ 12 364 km².
    final km2 = _box(0, 0, 1, 1).areaM2() / 1e6;
    expect(km2, closeTo(12364, 15));
  });

  test('area of a country-sized box far from the equator', () {
    // 40°–60° N, 0°–20° E: R² · Δλ · (sin 60° − sin 40°) ≈ 3 162 900 km².
    final km2 = _box(40, 0, 60, 20).areaM2() / 1e6;
    expect(km2, closeTo(3162900, 3000));
  });

  test('area of a city block stays accurate', () {
    // About 111 m × 111 m at the equator.
    final m2 = _box(0, 0, 0.001, 0.001).areaM2();
    expect(m2, closeTo(12364, 20));
  });
}
