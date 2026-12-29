import 'package:bruma/app_state.dart';
import 'package:bruma/data/store.dart';
import 'package:bruma/game/progress.dart';
import 'package:bruma/game/stats.dart';
import 'package:bruma/models.dart';
import 'package:flutter_test/flutter_test.dart';

AppState _state() {
  final s = AppState(store: Store());
  // 5, 6 and 7 Dec walked; 4 and 8 Dec too, outside the range below.
  for (final (d, m, c) in [
    (4, 900.0, 30),
    (5, 1200.0, 40),
    (6, 0.0, 0),
    (7, 2500.0, 15),
    (8, 400.0, 12),
  ]) {
    final k = dayKey(DateTime(2026, 12, d));
    s.dayMeters[k] = m;
    s.days[k] = c;
  }
  s.pois['a'] = Poi(
      id: 'a', name: 'Mirador', category: 'mirador', lat: 0, lon: 0,
      discovered: DateTime(2026, 12, 7, 18).millisecondsSinceEpoch);
  s.pois['b'] = Poi(
      id: 'b', name: 'Museo', category: 'museo', lat: 0, lon: 0,
      discovered: DateTime(2026, 12, 8, 9).millisecondsSinceEpoch);
  return s;
}

void main() {
  test('only the days of the range count', () {
    final s = _state();
    final r = RangeStats.compute(s, DateTime(2026, 12, 5), DateTime(2026, 12, 7));
    expect(r.length, 3);
    expect(r.meters, 3700);
    expect(r.cells, 55);
    expect(r.places.map((p) => p.name), ['Mirador']);
    // Cells plus the place found on the 7th.
    expect(r.xp, 55 + s.pois['a']!.info.xp);
    expect(r.activeDays, 2);
    expect(r.bestDistanceDay!.day, DateTime(2026, 12, 7));
    expect(r.longestStreak, 1);
  });

  test('a single day', () {
    final r = RangeStats.compute(_state(), DateTime(2026, 12, 8), DateTime(2026, 12, 8));
    expect(r.meters, 400);
    expect(r.places.single.name, 'Museo');
  });

  test('long ranges are grouped in weeks, then months', () {
    final s = _state();
    final week = RangeStats.compute(s, DateTime(2026, 10, 1), DateTime(2026, 12, 20));
    expect(week.bucketSize, BucketSize.week);
    final buckets = week.buckets();
    // Every week starts on Monday except, perhaps, the first.
    expect(buckets.skip(1).every((b) => b.from.weekday == DateTime.monday), isTrue);
    expect(buckets.fold<double>(0, (a, b) => a + b.meters), week.meters);

    final year = RangeStats.compute(s, DateTime(2026, 1, 1), DateTime(2026, 12, 31));
    expect(year.bucketSize, BucketSize.month);
    expect(year.buckets(), hasLength(12));
    expect(year.buckets().last.meters, 5000);
  });
}
