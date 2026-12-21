import 'dart:math' as math;

import '../app_state.dart';
import '../models.dart';
import 'progress.dart';

/// One exploration session, as saved when it ends.
class SessionRecord {
  const SessionRecord({
    required this.start,
    required this.end,
    required this.meters,
    required this.cells,
    required this.xp,
  });

  final DateTime start;
  final DateTime end;
  final double meters;
  final int cells;
  final int xp;

  Duration get duration => end.difference(start);
}

/// What happened on one day.
class DayStat {
  DayStat(this.day);
  final DateTime day;
  double meters = 0;
  int cells = 0;
  int xp = 0;
  int places = 0;
  double seconds = 0;
  int sessions = 0;

  /// Area cleared in km² (see [RangeStats.areaPerCellKm2]).
  double km2(double perCell) => cells * perCell;

  bool get active => cells >= streakMinCells || meters >= 100;
}

/// A group of days drawn as one bar (a day, a week or a month).
class Bucket {
  Bucket(this.from, this.to, this.label, this.days);
  final DateTime from;
  final DateTime to;
  final String label;
  final List<DayStat> days;

  double get meters => days.fold(0, (a, d) => a + d.meters);
  int get cells => days.fold(0, (a, d) => a + d.cells);
  int get xp => days.fold(0, (a, d) => a + d.xp);
  int get places => days.fold(0, (a, d) => a + d.places);
  double get seconds => days.fold(0, (a, d) => a + d.seconds);
  int get sessions => days.fold(0, (a, d) => a + d.sessions);
}

enum BucketSize { day, week, month }

/// Everything about a range of days, inclusive, computed from the saved
/// progress. Nothing here is lost with time: each day keeps its distance
/// and its newly cleared cells, and places, badges and territories keep
/// the date they were found.
class RangeStats {
  RangeStats._(this.from, this.to, this.days, this.areaPerCellKm2);

  final DateTime from;
  final DateTime to;
  final List<DayStat> days;

  /// Area of one cell, in km², at your latitude.
  final double areaPerCellKm2;

  final List<Poi> places = [];
  final List<(Achievement, DateTime)> badges = [];
  final List<(City, DateTime)> territories = [];
  final List<SessionRecord> sessions = [];

  /// Days covered, from the first to the last.
  int get length => days.length;

  double get meters => days.fold(0, (a, d) => a + d.meters);
  int get cells => days.fold(0, (a, d) => a + d.cells);
  double get km2 => cells * areaPerCellKm2;
  int get xp => days.fold(0, (a, d) => a + d.xp);
  double get seconds => days.fold(0, (a, d) => a + d.seconds);
  int get sessionCount => days.fold(0, (a, d) => a + d.sessions);
  int get activeDays => days.where((d) => d.active).length;

  DayStat? get bestDistanceDay => _best((d) => d.meters);
  DayStat? get bestAreaDay => _best((d) => d.cells.toDouble());

  DayStat? _best(double Function(DayStat) v) {
    DayStat? best;
    for (final d in days) {
      if (v(d) > 0 && (best == null || v(d) > v(best))) best = d;
    }
    return best;
  }

  /// Longest run of days in a row with at least [streakMinCells] new cells.
  int get longestStreak {
    var best = 0, run = 0;
    for (final d in days) {
      run = d.cells >= streakMinCells ? run + 1 : 0;
      best = math.max(best, run);
    }
    return best;
  }

  /// Days, weeks or months, so the chart keeps a readable number of bars.
  BucketSize get bucketSize => length <= 31
      ? BucketSize.day
      : length <= 26 * 7
          ? BucketSize.week
          : BucketSize.month;

  List<Bucket> buckets() {
    final out = <Bucket>[];
    switch (bucketSize) {
      case BucketSize.day:
        for (final d in days) {
          out.add(Bucket(d.day, d.day, '${d.day.day}', [d]));
        }
      case BucketSize.week:
        // Weeks start on Monday; the first and last may be partial.
        var group = <DayStat>[];
        for (final d in days) {
          if (group.isNotEmpty && d.day.weekday == DateTime.monday) {
            out.add(_bucket(group));
            group = [];
          }
          group.add(d);
        }
        if (group.isNotEmpty) out.add(_bucket(group));
      case BucketSize.month:
        var group = <DayStat>[];
        for (final d in days) {
          if (group.isNotEmpty && d.day.month != group.first.day.month) {
            out.add(_bucket(group));
            group = [];
          }
          group.add(d);
        }
        if (group.isNotEmpty) out.add(_bucket(group));
    }
    return out;
  }

  Bucket _bucket(List<DayStat> group) {
    final first = group.first.day;
    const months = [
      'ene', 'feb', 'mar', 'abr', 'may', 'jun',
      'jul', 'ago', 'sep', 'oct', 'nov', 'dic',
    ];
    final label = bucketSize == BucketSize.month
        ? months[first.month - 1]
        : '${first.day}';
    return Bucket(first, group.last.day, label, group);
  }

  /// The stats of [from] to [to] (whole days, inclusive).
  static RangeStats compute(AppState s, DateTime from, DateTime to) {
    final a = DateTime(from.year, from.month, from.day);
    final b = DateTime(to.year, to.month, to.day);
    final days = <DayStat>[];
    final byKey = <String, DayStat>{};
    for (var d = a; !d.isAfter(b); d = DateTime(d.year, d.month, d.day + 1)) {
      final stat = DayStat(d);
      final k = dayKey(d);
      stat.meters = s.dayMeters[k] ?? 0;
      stat.cells = s.days[k] ?? 0;
      stat.seconds = s.daySeconds[k] ?? 0;
      stat.sessions = s.daySessions[k] ?? 0;
      stat.xp = stat.cells;
      days.add(stat);
      byKey[k] = stat;
    }
    final r = RangeStats._(a, b, days, s.cellAreaM2 / 1e6);

    DayStat? dayOf(int ms) =>
        byKey[dayKey(DateTime.fromMillisecondsSinceEpoch(ms))];

    for (final p in s.pois.values) {
      final at = p.discovered;
      if (at == null) continue;
      final d = dayOf(at);
      if (d == null) continue;
      d.places++;
      d.xp += p.info.xp;
      r.places.add(p);
    }
    r.places.sort((x, y) => y.discovered!.compareTo(x.discovered!));

    s.unlocked.forEach((id, at) {
      final d = dayOf(at);
      final badge = badgeById(id);
      if (d == null || badge == null) return;
      d.xp += xpPerBadge;
      r.badges.add((badge, DateTime.fromMillisecondsSinceEpoch(at)));
    });
    r.badges.sort((x, y) => y.$2.compareTo(x.$2));

    for (final c in s.allAreas) {
      final at = s.areaAdded[c.id];
      if (at == null) continue;
      final d = dayOf(at);
      if (d == null) continue;
      if (c.kind == AreaKind.ciudad) d.xp += xpPerCity;
      r.territories.add((c, DateTime.fromMillisecondsSinceEpoch(at)));
    }
    r.territories.sort((x, y) => y.$2.compareTo(x.$2));

    for (final ses in s.sessionLog) {
      if (byKey.containsKey(dayKey(ses.start))) r.sessions.add(ses);
    }
    r.sessions.sort((x, y) => y.start.compareTo(x.start));
    return r;
  }
}
