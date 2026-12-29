import 'package:flutter/material.dart';

import '../app_state.dart';
import '../game/places.dart';
import '../models.dart';
import 'browse.dart';
import 'finds_screen.dart';
import 'format.dart';
import 'icons.dart';
import 'theme.dart';
import 'widgets.dart';

enum _Sort { porcentaje, area, nuevos, nombre }

/// Every municipality you have been to: search, sort, and fold by region.
class CitiesScreen extends StatefulWidget {
  const CitiesScreen({super.key, required this.state, required this.onShowMap});
  final AppState state;

  /// Switches to the map tab (after asking it to focus somewhere).
  final VoidCallback onShowMap;

  static Route<void> route(AppState state, VoidCallback onShowMap) =>
      MaterialPageRoute(
          builder: (_) => CitiesScreen(state: state, onShowMap: onShowMap));

  @override
  State<CitiesScreen> createState() => _CitiesScreenState();
}

class _CitiesScreenState extends State<CitiesScreen> {
  // Kept while the app runs, so coming back shows the same view.
  static _Sort _sort = _Sort.porcentaje;
  static bool _grouped = true;
  static final Set<String> _open = {};

  final _search = TextEditingController();

  AppState get s => widget.state;

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  int _compare(City a, City b) {
    final c = switch (_sort) {
      _Sort.porcentaje => s.cityPercent(b).compareTo(s.cityPercent(a)),
      _Sort.area => s.cityKm2(b).compareTo(s.cityKm2(a)),
      _Sort.nuevos => (s.areaAdded[b.id] ?? 0).compareTo(s.areaAdded[a.id] ?? 0),
      _Sort.nombre => 0,
    };
    return c != 0 ? c : foldText(a.name).compareTo(foldText(b.name));
  }

  @override
  Widget build(BuildContext context) =>
      ListenableBuilder(listenable: s, builder: (context, _) => _build(context));

  Widget _build(BuildContext context) {
    final query = _search.text.trim();
    final regions = {
      for (final c in s.cities) c: s.parentOf(c, AreaKind.region)
    };
    final shown = [
      for (final c in s.cities)
        if (matchesSearch('${c.name} ${regions[c]?.name ?? ''}', query)) c
    ]..sort(_compare);
    // Shares are tiny, so the bars compare with the largest one shown.
    double measure(City c) =>
        _sort == _Sort.area ? s.cityKm2(c) : s.cityPercent(c);
    final top = shown.fold(0.0, (m, c) => measure(c) > m ? measure(c) : m);

    Widget row(City c, {bool region = false}) => CityRow(
          key: ValueKey(c.id),
          state: s,
          city: c,
          share: top <= 0 ? 0 : measure(c) / top,
          byArea: _sort == _Sort.area,
          note: region ? regions[c]?.name : null,
          onTap: () => showCity(context, s, c, widget.onShowMap),
        );

    final items = <Widget Function()>[];
    if (_grouped) {
      final groups = <City?, List<City>>{};
      for (final c in shown) {
        (groups[regions[c]] ??= []).add(c);
      }
      final order = groups.keys.toList()
        ..sort((a, b) => a == null
            ? 1
            : b == null
                ? -1
                : _sort == _Sort.nuevos
                    // Each list is sorted already: its first is the newest.
                    ? _compare(groups[a]!.first, groups[b]!.first)
                    : _compare(a, b));
      final several = {
            for (final r in order)
              if (r != null) s.parentOf(r, AreaKind.pais)?.id
          }.length >
          1;
      for (final r in order) {
        final list = groups[r]!;
        final id = r?.id ?? '';
        final forced = query.isNotEmpty || order.length == 1;
        final open = forced || _open.contains(id);
        final country =
            several && r != null ? s.parentOf(r, AreaKind.pais)?.name : null;
        items.add(() => Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: GroupHeader(
                title: r?.name ?? 'Sin región identificada',
                note: [
                  list.length == 1 ? '1 municipio' : '${list.length} municipios',
                  ?country,
                ].join(' · '),
                trailing: r == null
                    ? null
                    : _sort == _Sort.area
                        ? '${fmtDec(s.cityKm2(r))} km²'
                        : fmtPercent(s.cityPercent(r)),
                open: open,
                onTap: forced
                    ? null
                    : () => setState(
                        () => open ? _open.remove(id) : _open.add(id)),
              ),
            ));
        if (!open) continue;
        for (final c in list) {
          items.add(() => Padding(
              padding: const EdgeInsets.symmetric(horizontal: 6), child: row(c)));
        }
        items.add(() => const SizedBox(height: 10));
      }
    } else {
      for (final c in shown) {
        items.add(() => row(c, region: true));
      }
    }

    Widget sort(_Sort v, String label) => BrChip(label,
        selected: _sort == v, onTap: () => setState(() => _sort = v));

    return BrowseFrame(
      title: 'Municipios',
      count: query.isEmpty
          ? '${s.cities.length}'
          : '${shown.length} de ${s.cities.length}',
      search: SearchBox(
          controller: _search,
          hint: 'Buscar municipio o región',
          onChanged: (_) => setState(() {})),
      controls: [
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 20),
          child: Segmented<bool>(
            options: const [(true, 'Por región'), (false, 'Lista completa')],
            value: _grouped,
            height: 36,
            onChanged: (v) => setState(() => _grouped = v),
          ),
        ),
        ChipRow(children: [
          sort(_Sort.porcentaje, 'Más explorados'),
          sort(_Sort.area, 'Más km²'),
          sort(_Sort.nuevos, 'Más nuevos'),
          sort(_Sort.nombre, 'A–Z'),
        ]),
      ],
      items: items,
      empty: query.isEmpty
          ? 'Explora para identificar tu primer municipio.'
          : 'No hay ningún municipio con “$query” en tu registro.',
    );
  }
}

/// One municipality in a line: name, share and a bar to compare.
class CityRow extends StatelessWidget {
  const CityRow({
    super.key,
    required this.state,
    required this.city,
    required this.share,
    required this.onTap,
    this.byArea = false,
    this.note,
  });
  final AppState state;
  final City city;

  /// Length of the bar, 0 to 1.
  final double share;

  /// Shows km² instead of the percentage.
  final bool byArea;
  final String? note;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => InkWell(
        borderRadius: BorderRadius.circular(12),
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 10),
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Row(
              crossAxisAlignment: CrossAxisAlignment.baseline,
              textBaseline: TextBaseline.alphabetic,
              children: [
                Expanded(
                  child: Text.rich(
                    TextSpan(children: [
                      TextSpan(text: city.name),
                      if (note != null)
                        TextSpan(
                            text: '  $note',
                            style: BrText.ui(12, color: Br.textMuted)),
                    ]),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: BrText.ui(14, weight: FontWeight.w600),
                  ),
                ),
                const SizedBox(width: 10),
                Text(
                    byArea
                        ? '${fmtDec(state.cityKm2(city))} km²'
                        : fmtPercent(state.cityPercent(city)),
                    style: BrText.display(15)),
              ],
            ),
            const SizedBox(height: 7),
            BrBar(value: share, height: 3, color: Br.green, minWidth: 3),
          ]),
        ),
      );
}

/// The card of a municipality, with its figures and where to go from there.
Future<void> showCity(
    BuildContext context, AppState s, City c, VoidCallback onShowMap) {
  final region = s.parentOf(c, AreaKind.region);
  final country = s.parentOf(c, AreaKind.pais);
  final (found, total) = s.placesIn(c);
  final added = s.areaAdded[c.id];
  final nav = Navigator.of(context);

  Widget line(String label, String value) => Padding(
        padding: const EdgeInsets.symmetric(vertical: 7),
        child: Row(children: [
          Text(label, style: BrText.ui(13, color: Br.textMuted)),
          const SizedBox(width: 12),
          Expanded(
            child: Text(value,
                textAlign: TextAlign.end,
                style: BrText.ui(14, weight: FontWeight.w700)),
          ),
        ]),
      );

  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    builder: (sheet) => SafeArea(
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(24, 12, 24, 20),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            const SheetHandle(),
            const SizedBox(height: 18),
            if (region != null || country != null)
              Text(
                  [?region?.name, ?country?.name].join(' · ').toUpperCase(),
                  style: BrText.mono(11, tracking: .12)),
            const SizedBox(height: 4),
            Text(c.name, style: BrText.display(26, height: 1.15)),
            const SizedBox(height: 14),
            Text(fmtPercentExact(s.cityPercent(c), localDecimals),
                style: BrText.display(36, color: Br.green)),
            const SizedBox(height: 10),
            BrBar(
                value: s.cityPercent(c) / 100,
                height: 6,
                color: Br.green,
                minWidth: 6),
            const SizedBox(height: 12),
            line('Explorado',
                '${fmtDec(s.cityKm2(c))} de ${fmtInt(c.area / 1e6)} km²'),
            line('Lugares hallados', '$found de $total'),
            if (added != null)
              line('En tu registro desde',
                  fmtDate(DateTime.fromMillisecondsSinceEpoch(added))),
            const SizedBox(height: 14),
            PrimaryButton('Ver en el mapa', icon: BrIcons.map, onPressed: () {
              nav.popUntil((r) => r.isFirst);
              s.focusOn(s.mostExploredIn(c));
              onShowMap();
            }),
            if (found > 0) ...[
              const SizedBox(height: 10),
              SecondaryButton(
                  found == 1 ? 'Ver su hallazgo' : 'Ver sus $found hallazgos',
                  onPressed: () {
                Navigator.of(sheet).pop();
                nav.push(FindsScreen.route(s, city: c));
              }),
            ],
          ],
        ),
      ),
    ),
  );
}
