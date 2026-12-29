import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:latlong2/latlong.dart' show LatLng;

import '../app_state.dart';
import '../game/progress.dart';
import '../game/stats.dart';
import '../models.dart';
import '../settings.dart';
import 'format.dart';
import 'icons.dart';
import 'moments.dart';
import 'place_screen.dart';
import 'theme.dart';
import 'widgets.dart';

/// What the chart and the headline figure show.
enum _Metric { distancia, area, xp, lugares }

/// Quick ranges; [custom] is any range picked on the calendar or reached
/// with the arrows.
enum _Preset { semana, mes30, esteMes, mesPasado, esteAnio, todo, custom }

/// "Estadísticas": everything about any range of days. The range applies to
/// the whole screen: headline, chart, figures and lists always agree.
class StatsScreen extends StatefulWidget {
  const StatsScreen(
      {super.key, required this.state, required this.settings, required this.onBack});
  final AppState state;
  final Settings settings;
  final VoidCallback onBack;

  @override
  State<StatsScreen> createState() => _StatsScreenState();
}

class _StatsScreenState extends State<StatsScreen> {
  // Kept while the app runs, so coming back shows the same range.
  static _Preset _preset = _Preset.semana;
  static DateTimeRange? _custom;
  static _Metric _metric = _Metric.distancia;

  int? _selected;
  bool _table = false;
  final Set<String> _expanded = {};

  AppState get s => widget.state;

  DateTime get _today {
    final n = DateTime.now();
    return DateTime(n.year, n.month, n.day);
  }

  DateTime get _firstDay {
    final candidates = [
      s.firstDay,
      ...s.dayMeters.keys.map(DateTime.tryParse),
    ].whereType<DateTime>();
    if (candidates.isEmpty) return _today;
    final first = candidates.reduce((a, b) => a.isBefore(b) ? a : b);
    return DateTime(first.year, first.month, first.day);
  }

  DateTimeRange get _range {
    final t = _today;
    switch (_preset) {
      case _Preset.semana:
        return DateTimeRange(start: t.subtract(const Duration(days: 6)), end: t);
      case _Preset.mes30:
        return DateTimeRange(start: t.subtract(const Duration(days: 29)), end: t);
      case _Preset.esteMes:
        return DateTimeRange(start: DateTime(t.year, t.month), end: t);
      case _Preset.mesPasado:
        return DateTimeRange(
            start: DateTime(t.year, t.month - 1), end: DateTime(t.year, t.month, 0));
      case _Preset.esteAnio:
        return DateTimeRange(start: DateTime(t.year), end: t);
      case _Preset.todo:
        final f = _firstDay;
        return DateTimeRange(start: f.isAfter(t) ? t : f, end: t);
      case _Preset.custom:
        return _custom ?? DateTimeRange(start: t, end: t);
    }
  }

  void _setRange(_Preset p, [DateTimeRange? custom]) {
    HapticFeedback.selectionClick();
    setState(() {
      _preset = p;
      if (custom != null) _custom = custom;
      _selected = null;
      _expanded.clear();
    });
  }

  /// The range starts on the 1st and ends on the last day of a month (or
  /// today, in the current month).
  bool _isMonth(DateTimeRange r) =>
      r.start.day == 1 &&
      r.start.month == r.end.month &&
      r.start.year == r.end.year &&
      (DateTime(r.end.year, r.end.month + 1, 0).day == r.end.day ||
          r.end == _today);

  /// Moves the range back ([dir] -1) or forward (+1) by its own length,
  /// or by a month for whole months.
  void _shift(int dir) {
    final r = _range;
    DateTime start, end;
    if (_isMonth(r)) {
      start = DateTime(r.start.year, r.start.month + dir);
      end = DateTime(start.year, start.month + 1, 0);
    } else {
      final len = r.end.difference(r.start).inDays + 1;
      start = DateTime(r.start.year, r.start.month, r.start.day + dir * len);
      end = DateTime(r.end.year, r.end.month, r.end.day + dir * len);
    }
    if (end.isAfter(_today)) end = _today;
    if (start.isAfter(end)) return;
    _setRange(_Preset.custom, DateTimeRange(start: start, end: end));
  }

  Future<void> _pick() async {
    final first = DateTime(_firstDay.year - 1);
    final picked = await showDateRangePicker(
      context: context,
      firstDate: first,
      lastDate: _today,
      initialDateRange: _range,
      helpText: 'Elige los días',
      saveText: 'Listo',
      builder: (context, child) => Theme(
        data: Theme.of(context).copyWith(
          colorScheme: const ColorScheme.dark(
            primary: Br.green,
            onPrimary: Br.bg,
            surface: Br.bg,
            onSurface: Br.text,
            secondaryContainer: Br.greenDeep,
            onSecondaryContainer: Br.text,
          ),
          datePickerTheme: const DatePickerThemeData(
            backgroundColor: Br.bg,
            headerBackgroundColor: Br.surface,
            headerForegroundColor: Br.text,
            rangeSelectionBackgroundColor: Color(0x33A8C686),
            rangePickerBackgroundColor: Br.bg,
            rangePickerHeaderBackgroundColor: Br.surface,
            rangePickerHeaderForegroundColor: Br.text,
          ),
        ),
        child: child!,
      ),
    );
    if (picked != null) {
      _setRange(
          _Preset.custom,
          DateTimeRange(
              start: DateTime(picked.start.year, picked.start.month, picked.start.day),
              end: DateTime(picked.end.year, picked.end.month, picked.end.day)));
    }
  }

  // ---------------------------------------------------------------- metrics

  String get _distUnit => widget.settings.miles ? 'mi' : 'km';
  double _dist(double meters) => widget.settings.distance(meters / 1000).$1;

  String _fmtDist(double meters) {
    final v = _dist(meters);
    return fmtDec(v, v < 10 ? 2 : 1);
  }

  String _fmtKm2(double km2) => fmtDec(km2, km2 < 1 ? 3 : 2);

  double _value(_Metric m, Bucket b, double perCell) => switch (m) {
        _Metric.distancia => _dist(b.meters),
        _Metric.area => b.cells * perCell,
        _Metric.xp => b.xp.toDouble(),
        _Metric.lugares => b.places.toDouble(),
      };

  double _total(_Metric m, RangeStats r) => switch (m) {
        _Metric.distancia => _dist(r.meters),
        _Metric.area => r.km2,
        _Metric.xp => r.xp.toDouble(),
        _Metric.lugares => r.places.length.toDouble(),
      };

  String _fmtMetric(_Metric m, double v) => switch (m) {
        _Metric.distancia => fmtDec(v, v < 10 ? 2 : 1),
        _Metric.area => _fmtKm2(v),
        _Metric.xp || _Metric.lugares => fmtInt(v),
      };

  String _unit(_Metric m) => switch (m) {
        _Metric.distancia => _distUnit,
        _Metric.area => 'km²',
        _Metric.xp => 'XP',
        _Metric.lugares => 'lugares',
      };

  // ------------------------------------------------------------------ dates

  static const _wd = ['lunes', 'martes', 'miércoles', 'jueves', 'viernes', 'sábado', 'domingo'];

  String _fmtRange(DateTime a, DateTime b) {
    if (a == b) return fmtDate(a);
    final ma = monthShort(a.month).toLowerCase(), mb = monthShort(b.month).toLowerCase();
    if (a.year == b.year && a.month == b.month) return '${a.day} – ${b.day} $mb ${b.year}';
    if (a.year == b.year) return '${a.day} $ma – ${b.day} $mb ${b.year}';
    return '${fmtDate(a)} – ${fmtDate(b)}';
  }

  String _bucketTitle(Bucket b, BucketSize size) => switch (size) {
        BucketSize.day => '${_wd[b.from.weekday - 1]} ${fmtDate(b.from)}',
        BucketSize.week => 'Semana del ${_fmtRange(b.from, b.to)}',
        BucketSize.month => '${monthName(b.from.month)} ${b.from.year}',
      };

  String _presetLabel(_Preset p) => switch (p) {
        _Preset.semana => '7 días',
        _Preset.mes30 => '30 días',
        _Preset.esteMes => 'Este mes',
        _Preset.mesPasado => 'Mes pasado',
        _Preset.esteAnio => 'Este año',
        _Preset.todo => 'Todo',
        _Preset.custom => 'Elegir días',
      };

  // ------------------------------------------------------------------ build

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: Listenable.merge([widget.state, widget.settings]),
      builder: (context, _) => _build(context),
    );
  }

  Widget _build(BuildContext context) {
    final range = _range;
    final r = RangeStats.compute(s, range.start, range.end);
    final len = r.length;
    final prev = RangeStats.compute(
        s,
        DateTime(range.start.year, range.start.month, range.start.day - len),
        DateTime(range.start.year, range.start.month, range.start.day - 1));
    final buckets = r.buckets();
    final size = r.bucketSize;
    final perCell = r.areaPerCellKm2;
    if (_selected != null && _selected! >= buckets.length) _selected = null;
    final top = MediaQuery.paddingOf(context).top;
    final m = _metric;
    final total = _total(m, r);
    final before = _total(m, prev);
    final canForward = range.end.isBefore(_today);

    return ListView(
      padding: EdgeInsets.fromLTRB(20, top + 20, 20, 120),
      children: [
        Row(children: [
          Transform.translate(offset: const Offset(-10, 0), child: BackArrow(onTap: widget.onBack)),
          Text('Estadísticas', style: BrText.display(28)),
        ]),
        const SizedBox(height: 14),

        // Range: arrows around the dates (tap them for the calendar).
        SurfaceCard(
          radius: 16,
          padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 4),
          child: Row(children: [
            _arrow(BrIcons.back, 'Periodo anterior', () => _shift(-1)),
            Expanded(
              child: Semantics(
                button: true,
                label: 'Elegir días en el calendario',
                child: InkWell(
                  borderRadius: BorderRadius.circular(12),
                  onTap: _pick,
                  child: Padding(
                    padding: const EdgeInsets.symmetric(vertical: 8),
                    child: Column(children: [
                      Text(_fmtRange(range.start, range.end),
                          textAlign: TextAlign.center,
                          style: BrText.ui(15, weight: FontWeight.w700)),
                      const SizedBox(height: 2),
                      Text('$len ${len == 1 ? 'día' : 'días'} · toca para elegir',
                          style: BrText.ui(11.5, color: Br.textMuted)),
                    ]),
                  ),
                ),
              ),
            ),
            _arrow(BrIcons.next, 'Periodo siguiente', canForward ? () => _shift(1) : null),
          ]),
        ),
        const SizedBox(height: 10),
        SizedBox(
          height: 36,
          child: ListView(
            scrollDirection: Axis.horizontal,
            children: [
              for (final p in _Preset.values) ...[
                BrChip(_presetLabel(p),
                    selected: _preset == p,
                    onTap: p == _Preset.custom ? _pick : () => _setRange(p)),
                const SizedBox(width: 8),
              ],
            ],
          ),
        ),
        const SizedBox(height: 20),

        Segmented<_Metric>(
          options: const [
            (_Metric.distancia, 'Distancia'),
            (_Metric.area, 'Área'),
            (_Metric.xp, 'XP'),
            (_Metric.lugares, 'Lugares'),
          ],
          value: m,
          onChanged: (v) => setState(() {
            _metric = v;
          }),
        ),
        const SizedBox(height: 16),
        Figure(_fmtMetric(m, total), unit: _unit(m), size: 48, unitSize: 16, height: 1),
        const SizedBox(height: 6),
        _delta(total, before, len),
        const SizedBox(height: 18),

        _BarChart(
          values: [for (final b in buckets) _value(m, b, perCell)],
          labels: [for (final b in buckets) b.label],
          selected: _selected,
          format: (v) => _fmtMetric(m, v),
          semantics: 'Gráfico de ${_unit(m)} por '
              '${size == BucketSize.day ? 'día' : size == BucketSize.week ? 'semana' : 'mes'}',
          onSelect: (i) {
            HapticFeedback.selectionClick();
            setState(() => _selected = i == _selected ? null : i);
          },
        ),
        const SizedBox(height: 10),
        if (_selected != null)
          _bucketCard(buckets[_selected!], size, perCell)
        else
          Text(
              'Toca una barra para ver ese '
              '${size == BucketSize.day ? 'día' : size == BucketSize.week ? 'semana' : 'mes'}.',
              style: BrText.ui(12, color: Br.textMuted)),
        const SizedBox(height: 26),

        const MonoLabel('En este periodo'),
        const SizedBox(height: 10),
        _tiles(_periodTiles(r)),
        if (range.start.isBefore(_day(s.dayStatsSince))) ...[
          const SizedBox(height: 10),
          _note('El tiempo y las sesiones se registran día a día desde el '
              '${fmtDate(_day(s.dayStatsSince))}; antes solo existe el total.'),
        ],

        ..._placesSection(r),
        ..._badgesSection(r),
        ..._territoriesSection(r),
        ..._sessionsSection(r),

        const SizedBox(height: 26),
        _tableToggle(size),
        if (_table) ...[
          const SizedBox(height: 8),
          _dataTable(buckets, size, perCell),
        ],

        const SizedBox(height: 26),
        const MonoLabel('Récords de siempre'),
        const SizedBox(height: 10),
        _records(),
      ],
    );
  }

  DateTime _day(DateTime? d) {
    final x = d ?? _today;
    return DateTime(x.year, x.month, x.day);
  }

  Widget _arrow(String icon, String label, VoidCallback? onTap) => Semantics(
        button: true,
        label: label,
        child: InkResponse(
          onTap: onTap,
          radius: 24,
          child: SizedBox(
            width: 44,
            height: 44,
            child: Center(
                child: BrIcon(icon,
                    size: 20, color: onTap == null ? Br.outline : Br.text, stroke: 2)),
          ),
        ),
      );

  /// Change against the period of the same length just before.
  Widget _delta(double now, double before, int len) {
    final against = len == 1 ? 'el día anterior' : 'los $len días anteriores';
    if (before == 0) {
      return Text(now == 0 ? 'Sin actividad en este periodo' : 'Sin actividad en $against',
          style: BrText.ui(13, color: Br.textMuted));
    }
    final pct = (now - before) / before * 100;
    final up = pct >= 0;
    return Row(children: [
      RotatedBox(
        quarterTurns: up ? 0 : 2,
        child: BrIcon(BrIcons.arrowUp, size: 15, color: up ? Br.green : Br.danger, stroke: 2.4),
      ),
      const SizedBox(width: 6),
      Expanded(
        child: Text.rich(
          TextSpan(children: [
            TextSpan(
                text: '${up ? '+' : '−'}${fmtDec(pct.abs(), pct.abs() < 10 ? 1 : 0)} %',
                style: BrText.ui(13, weight: FontWeight.w700)),
            TextSpan(text: ' frente a $against', style: BrText.ui(13, color: Br.textMuted)),
          ]),
        ),
      ),
    ]);
  }

  /// The numbers of the bar the user tapped.
  Widget _bucketCard(Bucket b, BucketSize size, double perCell) {
    final places = size == BucketSize.day
        ? [
            for (final p in s.pois.values)
              if (p.discovered != null &&
                  dayKey(DateTime.fromMillisecondsSinceEpoch(p.discovered!)) == dayKey(b.from))
                p
          ]
        : const <Poi>[];
    Widget cell(String label, String value) => Expanded(
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(value, style: BrText.display(17, height: 1.2)),
            Text(label, style: BrText.ui(11, color: Br.textMuted)),
          ]),
        );
    return SurfaceCard(
      radius: 16,
      padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Text(_capital(_bucketTitle(b, size)), style: BrText.ui(14, weight: FontWeight.w700)),
        const SizedBox(height: 10),
        Row(children: [
          cell(_distUnit, _fmtDist(b.meters)),
          cell('km²', _fmtKm2(b.cells * perCell)),
          cell('XP', fmtInt(b.xp)),
          cell('lugares', '${b.places}'),
        ]),
        if (b.seconds > 0 || b.sessions > 0) ...[
          const SizedBox(height: 8),
          Text(
              '${fmtHours(Duration(seconds: b.seconds.round()))} en movimiento · '
              '${b.sessions} ${b.sessions == 1 ? 'sesión' : 'sesiones'}',
              style: BrText.ui(12, color: Br.textMuted)),
        ],
        if (places.isNotEmpty) ...[
          const SizedBox(height: 6),
          for (final p in places)
            _row(
              leading: FoundTile(p.info.icon, size: 32),
              title: p.name,
              sub: '${p.info.label} · ${fmtTime(DateTime.fromMillisecondsSinceEpoch(p.discovered!))}',
              trailing: '+${p.info.xp} XP',
              onTap: () => Navigator.of(context).push(PlaceScreen.route(s, p)),
            ),
        ],
      ]),
    );
  }

  String _capital(String t) => t.isEmpty ? t : t[0].toUpperCase() + t.substring(1);

  Widget _tile(String label, String value, {String? sub, Color? color}) => SurfaceCard(
        radius: 16,
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text(label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: BrText.ui(11.5, color: Br.textMuted)),
          const SizedBox(height: 2),
          Text(value,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: BrText.display(19, height: 1.25, color: color ?? Br.text)),
          if (sub != null)
            Text(sub,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: BrText.ui(11, color: Br.textMuted)),
        ]),
      );

  /// Two tiles per row; each row as tall as its tallest tile.
  Widget _tiles(List<Widget> items) => Column(children: [
        for (var i = 0; i < items.length; i += 2) ...[
          if (i > 0) const SizedBox(height: 8),
          IntrinsicHeight(
            child: Row(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
              Expanded(child: items[i]),
              const SizedBox(width: 8),
              Expanded(child: i + 1 < items.length ? items[i + 1] : const SizedBox()),
            ]),
          ),
        ],
      ]);

  List<Widget> _periodTiles(RangeStats r) {
    final active = r.activeDays;
    final best = r.bestDistanceDay;
    final avg = active == 0 ? 0.0 : r.meters / active;
    return [
      _tile('Distancia', '${_fmtDist(r.meters)} $_distUnit'),
      _tile('Área despejada', '${_fmtKm2(r.km2)} km²'),
      _tile('XP ganado', fmtInt(r.xp), color: Br.gold),
      _tile('Días activos', '$active de ${r.length}'),
      _tile('Lugares descubiertos', '${r.places.length}', color: Br.gold),
      _tile('Territorios nuevos', '${r.territories.length}'),
      _tile('Insignias', '${r.badges.length}'),
      _tile('Racha más larga', '${r.longestStreak} ${r.longestStreak == 1 ? 'día' : 'días'}'),
      _tile('En movimiento',
          r.seconds > 0 ? fmtHours(Duration(seconds: r.seconds.round())) : '—'),
      _tile('Sesiones', r.sessionCount > 0 ? '${r.sessionCount}' : '—'),
      _tile('Promedio diario', active == 0 ? '—' : '${_fmtDist(avg)} $_distUnit',
          sub: active == 0 ? null : 'por día activo'),
      _tile('Mejor día', best == null ? '—' : '${_fmtDist(best.meters)} $_distUnit',
          sub: best == null ? null : fmtDate(best.day)),
    ];
  }

  Widget _note(String text) => Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
        const BrIcon(BrIcons.info, size: 15, color: Br.textMuted),
        const SizedBox(width: 8),
        Expanded(child: Text(text, style: BrText.ui(12, color: Br.textMuted, height: 1.4))),
      ]);

  // ----------------------------------------------------------------- lists

  /// A titled list showing the first few rows, with "Ver todos".
  List<Widget> _list(String key, String title, List<Widget> rows) {
    if (rows.isEmpty) return const [];
    final open = _expanded.contains(key);
    const few = 4;
    return [
      const SizedBox(height: 26),
      MonoLabel('$title · ${rows.length}'),
      const SizedBox(height: 6),
      ...(open ? rows : rows.take(few)),
      if (rows.length > few)
        Align(
          alignment: Alignment.centerLeft,
          child: TextAction(open ? 'Ver menos' : 'Ver los ${rows.length}',
              onPressed: () => setState(() => open ? _expanded.remove(key) : _expanded.add(key))),
        ),
    ];
  }

  Widget _row({required Widget leading, required String title, required String sub,
      String? trailing, VoidCallback? onTap}) =>
      InkWell(
        borderRadius: BorderRadius.circular(12),
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 8),
          child: Row(children: [
            leading,
            const SizedBox(width: 12),
            Expanded(
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text(title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: BrText.ui(14, weight: FontWeight.w600)),
                Text(sub,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: BrText.ui(12, color: Br.textMuted)),
              ]),
            ),
            if (trailing != null)
              Text(trailing, style: BrText.ui(13, weight: FontWeight.w700, color: Br.gold)),
          ]),
        ),
      );

  List<Widget> _placesSection(RangeStats r) => _list('places', 'Lugares descubiertos', [
        for (final p in r.places)
          _row(
            leading: FoundTile(p.info.icon, size: 40),
            title: p.name,
            sub: '${p.info.label} · ${fmtWhen(DateTime.fromMillisecondsSinceEpoch(p.discovered!))}',
            trailing: '+${p.info.xp} XP',
            onTap: () => Navigator.of(context).push(PlaceScreen.route(s, p)),
          ),
      ]);

  List<Widget> _badgesSection(RangeStats r) => _list('badges', 'Insignias ganadas', [
        for (final (b, at) in r.badges)
          _row(
            leading: BadgeArt(b, earned: true, size: 40, inner: false),
            title: b.name,
            sub: fmtWhen(at),
            trailing: '+$xpPerBadge XP',
            onTap: () => BadgeSheet.show(context, s, b),
          ),
      ]);

  List<Widget> _territoriesSection(RangeStats r) => _list('areas', 'Territorios nuevos', [
        for (final (c, at) in r.territories)
          _row(
            leading: Container(
              width: 40,
              height: 40,
              decoration: BoxDecoration(
                  color: Br.surfaceHigh, borderRadius: BorderRadius.circular(12)),
              alignment: Alignment.center,
              child: const BrIcon(BrIcons.pin, size: 18, color: Br.green),
            ),
            title: c.name,
            sub: '${c.label} · ${fmtWhen(at)}',
            trailing: c.kind == AreaKind.ciudad ? '+$xpPerCity XP' : null,
            onTap: () {
              s.focusOn(LatLng(c.shape.centerLat, (c.shape.minLon + c.shape.maxLon) / 2));
              widget.onBack();
            },
          ),
      ]);

  List<Widget> _sessionsSection(RangeStats r) => _list('sessions', 'Sesiones', [
        for (final ses in r.sessions)
          _row(
            leading: Container(
              width: 40,
              height: 40,
              decoration: BoxDecoration(
                  color: Br.surfaceHigh, borderRadius: BorderRadius.circular(12)),
              alignment: Alignment.center,
              child: const BrIcon(BrIcons.route, size: 18, color: Br.green),
            ),
            title: '${_capital(_wd[ses.start.weekday - 1])} ${fmtDate(ses.start)}, '
                '${fmtTime(ses.start)}',
            sub: '${fmtHours(ses.duration)} · ${_fmtDist(ses.meters)} $_distUnit · '
                '${fmtInt(ses.cells)} celdas',
            trailing: ses.xp > 0 ? '+${fmtInt(ses.xp)} XP' : null,
          ),
      ]);

  // ------------------------------------------------------------ table view

  Widget _tableToggle(BucketSize size) => InkWell(
        borderRadius: BorderRadius.circular(12),
        onTap: () => setState(() => _table = !_table),
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 6),
          child: Row(children: [
            Expanded(
              child: MonoLabel(
                  'Datos por ${size == BucketSize.day ? 'día' : size == BucketSize.week ? 'semana' : 'mes'}'),
            ),
            Text(_table ? 'Ocultar' : 'Ver tabla',
                style: BrText.ui(13, weight: FontWeight.w700, color: Br.green)),
          ]),
        ),
      );

  Widget _dataTable(List<Bucket> buckets, BucketSize size, double perCell) {
    final head = BrText.mono(10.5, weight: FontWeight.w600, tracking: .06);
    const num = TextStyle(fontFeatures: [FontFeature.tabularFigures()]);
    Widget c(String t, {bool first = false, TextStyle? style}) => Expanded(
          flex: first ? 5 : 3,
          child: Text(t,
              textAlign: first ? TextAlign.left : TextAlign.right,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: (style ?? BrText.ui(12.5)).merge(num)),
        );
    String label(Bucket b) => switch (size) {
          BucketSize.day => '${_wd[b.from.weekday - 1].substring(0, 3)} ${b.from.day} '
              '${monthShort(b.from.month).toLowerCase()}',
          BucketSize.week => _fmtRange(b.from, b.to).replaceAll(RegExp(r' \d{4}$'), ''),
          BucketSize.month => '${monthShort(b.from.month)} ${b.from.year}',
        };
    return SurfaceCard(
      radius: 16,
      padding: const EdgeInsets.fromLTRB(14, 10, 14, 6),
      child: Column(children: [
        Row(children: [
          c('PERIODO', first: true, style: head),
          c(_distUnit.toUpperCase(), style: head),
          c('KM²', style: head),
          c('XP', style: head),
          c('LUG.', style: head),
        ]),
        const SizedBox(height: 6),
        for (final b in buckets.reversed)
          Container(
            padding: const EdgeInsets.symmetric(vertical: 7),
            decoration: const BoxDecoration(border: Border(top: BorderSide(color: Br.divider))),
            child: Row(children: [
              c(label(b), first: true),
              c(_fmtDist(b.meters)),
              c(_fmtKm2(b.cells * perCell)),
              c(fmtInt(b.xp)),
              c('${b.places}'),
            ]),
          ),
      ]),
    );
  }

  // --------------------------------------------------------------- records

  Widget _records() {
    final all = RangeStats.compute(s, _firstDay, _today);
    final bestDist = all.bestDistanceDay;
    final bestArea = all.bestAreaDay;
    final st = s.stats;
    return _tiles([
      _tile('Día más largo',
          bestDist == null ? '—' : '${_fmtDist(bestDist.meters)} $_distUnit',
          sub: bestDist == null ? null : fmtDate(bestDist.day)),
      _tile('Día con más área',
          bestArea == null ? '—' : '${_fmtKm2(bestArea.cells * all.areaPerCellKm2)} km²',
          sub: bestArea == null ? null : fmtDate(bestArea.day)),
      _tile('Racha más larga', '${st.bestStreak} ${st.bestStreak == 1 ? 'día' : 'días'}',
          sub: 'Actual: ${st.currentStreak}'),
      _tile('Días explorando', '${all.activeDays}', sub: 'Desde el ${fmtDate(_firstDay)}'),
      _tile('Distancia total', '${_fmtDist(s.distanceM)} $_distUnit'),
      _tile('Área total', '${_fmtKm2(st.km2)} km²'),
      _tile('En movimiento', fmtHours(Duration(seconds: s.walkSeconds.round()))),
      _tile('Sesiones', fmtInt(s.sessions)),
    ]);
  }
}

/// Bars for one measure over the range. Tap or drag across to pick a bar.
/// Thin bars with rounded tops anchored to the baseline, two recessive
/// gridlines with their values, the highest bar (or the picked one)
/// labelled, and x labels thinned out so they never collide.
class _BarChart extends StatelessWidget {
  const _BarChart({
    required this.values,
    required this.labels,
    required this.selected,
    required this.format,
    required this.onSelect,
    required this.semantics,
  });

  final List<double> values;
  final List<String> labels;
  final int? selected;
  final String Function(double) format;
  final ValueChanged<int> onSelect;
  final String semantics;

  static const height = 190.0;

  @override
  Widget build(BuildContext context) {
    return Semantics(
      label: semantics,
      child: LayoutBuilder(builder: (context, c) {
        final w = c.maxWidth;
        int indexAt(double dx) {
          final plot = w - _BarPainter.gutter;
          return (dx / (plot / values.length)).floor().clamp(0, values.length - 1);
        }

        return GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTapDown: (d) => onSelect(indexAt(d.localPosition.dx)),
          onHorizontalDragUpdate: (d) {
            final i = indexAt(d.localPosition.dx);
            if (i != selected) onSelect(i);
          },
          child: TweenAnimationBuilder<double>(
            key: ValueKey('${values.length}-${labels.firstOrNull}-${labels.lastOrNull}'),
            tween: Tween(begin: 0, end: 1),
            duration: const Duration(milliseconds: 450),
            curve: Br.curve,
            builder: (context, t, _) => CustomPaint(
              size: Size(w, height),
              painter: _BarPainter(
                values: values,
                labels: labels,
                selected: selected,
                format: format,
                grow: t,
              ),
            ),
          ),
        );
      }),
    );
  }
}

class _BarPainter extends CustomPainter {
  _BarPainter({
    required this.values,
    required this.labels,
    required this.selected,
    required this.format,
    required this.grow,
  });

  final List<double> values;
  final List<String> labels;
  final int? selected;
  final String Function(double) format;
  final double grow;

  /// Room on the right for the gridline values.
  static const gutter = 40.0;
  static const _labelH = 20.0;
  static const _topPad = 20.0;

  /// A clean top for the axis: 1, 2, 2.5 or 5 times a power of ten.
  static double _niceMax(double v) {
    if (v <= 0) return 1;
    final p = math.pow(10, (math.log(v) / math.ln10).floor()).toDouble();
    for (final m in [1.0, 2.0, 2.5, 5.0, 10.0]) {
      if (v <= m * p) return m * p;
    }
    return 10 * p;
  }

  TextPainter _text(String t, TextStyle style) =>
      TextPainter(text: TextSpan(text: t, style: style), textDirection: TextDirection.ltr)
        ..layout();

  @override
  void paint(Canvas canvas, Size size) {
    final n = values.length;
    if (n == 0) return;
    final plotW = size.width - gutter;
    final baseY = size.height - _labelH;
    final plotH = baseY - _topPad;
    final maxV = values.fold<double>(0, math.max);
    final top = _niceMax(maxV);

    // Gridlines: the top value and half of it, hairline and recessive.
    final grid = Paint()
      ..color = Br.surfaceHigh
      ..strokeWidth = 1;
    final tick = BrText.mono(9.5);
    for (final f in [0.5, 1.0]) {
      final y = baseY - plotH * f;
      canvas.drawLine(Offset(0, y), Offset(plotW, y), grid);
      final tp = _text(format(top * f), tick);
      tp.paint(canvas, Offset(plotW + 6, y - tp.height / 2));
    }
    canvas.drawLine(Offset(0, baseY), Offset(plotW, baseY), grid);

    // Bars.
    final slot = plotW / n;
    final barW = math.max(1.0, math.min(24.0, slot - 2));
    final radius = math.min(4.0, barW / 2);
    var labelled = selected;
    if (labelled == null && maxV > 0) labelled = values.indexOf(maxV);
    for (var i = 0; i < n; i++) {
      final v = values[i];
      if (v <= 0) continue;
      final h = math.max(2.0, v / top * plotH) * grow;
      final x = slot * i + (slot - barW) / 2;
      final color = selected == null
          ? Br.green
          : i == selected
              ? Br.greenLight
              : Br.greenDeep;
      canvas.drawRRect(
        RRect.fromRectAndCorners(Rect.fromLTWH(x, baseY - h, barW, h),
            topLeft: Radius.circular(radius), topRight: Radius.circular(radius)),
        Paint()..color = color,
      );
    }

    // Selected bar: a faint column behind it so the pick reads clearly.
    if (selected != null) {
      final x = slot * selected!;
      canvas.drawRect(Rect.fromLTWH(x, _topPad, slot, plotH),
          Paint()..color = const Color(0x0FF0F1E9));
    }

    // One value label: the picked bar, or the highest one.
    if (labelled != null && values[labelled] > 0) {
      final v = values[labelled];
      final tp = _text(format(v), BrText.ui(11, weight: FontWeight.w700));
      final cx = slot * labelled + slot / 2;
      final y = baseY - math.max(2.0, v / top * plotH) * grow - tp.height - 4;
      final x = (cx - tp.width / 2).clamp(0.0, plotW - tp.width);
      tp.paint(canvas, Offset(x, math.max(0, y)));
    }

    // X labels, thinned so they keep at least 26 px apart; the picked one
    // always shows.
    final every = math.max(1, (26 / slot).ceil());
    for (var i = 0; i < n; i++) {
      final show = i == selected || (selected == null || (i - selected!).abs() >= every)
          ? (i % every == 0 || i == selected)
          : false;
      if (!show) continue;
      final tp = _text(
          labels[i],
          BrText.ui(10.5,
              weight: i == selected ? FontWeight.w800 : FontWeight.w500,
              color: i == selected ? Br.text : Br.textMuted));
      final cx = slot * i + slot / 2;
      final x = (cx - tp.width / 2).clamp(0.0, size.width - tp.width);
      tp.paint(canvas, Offset(x, baseY + 5));
    }
  }

  @override
  bool shouldRepaint(_BarPainter old) =>
      old.values != values || old.selected != selected || old.grow != grow;
}
