import 'package:flutter/material.dart';

import '../app_state.dart';
import '../game/places.dart';
import '../models.dart';
import 'browse.dart';
import 'format.dart';
import 'icons.dart';
import 'place_screen.dart';
import 'theme.dart';
import 'widgets.dart';

enum _Group { municipio, tipo, fecha }

/// Every place you have found: search, filter by type, and fold by
/// municipality, type or month.
class FindsScreen extends StatefulWidget {
  const FindsScreen({super.key, required this.state, this.category, this.city});
  final AppState state;

  /// Type to start with, or null for all.
  final String? category;

  /// Only the finds of this municipality.
  final City? city;

  static Route<void> route(AppState state, {String? category, City? city}) =>
      MaterialPageRoute(
          builder: (_) =>
              FindsScreen(state: state, category: category, city: city));

  @override
  State<FindsScreen> createState() => _FindsScreenState();
}

class _FindsScreenState extends State<FindsScreen> {
  // Kept while the app runs, so coming back shows the same view.
  static _Group _lastGroup = _Group.municipio;

  /// Within a single municipality, by type.
  late _Group _group = widget.city != null ? _Group.tipo : _lastGroup;
  late String? _type = widget.category;
  final Set<String> _open = {};
  final _search = TextEditingController();

  /// Municipality of each place, worked out once.
  final Map<String, City?> _cityOf = {};
  int _citiesKnown = -1;

  AppState get s => widget.state;

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  City? _city(Poi p) => _cityOf.putIfAbsent(p.id, () => s.cityAt(p.lat, p.lon));

  @override
  Widget build(BuildContext context) =>
      ListenableBuilder(listenable: s, builder: (context, _) => _build(context));

  static DateTime _when(Poi p) =>
      DateTime.fromMillisecondsSinceEpoch(p.discovered!);

  Widget _build(BuildContext context) {
    if (_citiesKnown != s.cities.length) {
      _citiesKnown = s.cities.length;
      _cityOf.clear();
    }
    final query = _search.text.trim();
    final only = widget.city;
    final all = [
      for (final p in s.pois.values)
        if (p.discovered != null &&
            (only == null || only.shape.contains(p.lat, p.lon)))
          p
    ]..sort((a, b) {
        final c = b.discovered!.compareTo(a.discovered!);
        return c != 0 ? c : foldText(a.name).compareTo(foldText(b.name));
      });
    final counts = <String, int>{};
    for (final p in all) {
      counts[p.category] = (counts[p.category] ?? 0) + 1;
    }
    final shown = [
      for (final p in all)
        if ((_type == null || p.category == _type) &&
            matchesSearch(
                '${p.name} ${p.info.label} ${_city(p)?.name ?? ''}', query))
          p
    ];

    // Groups in the order of their newest find; types by size.
    final groups = <String, List<Poi>>{};
    final titles = <String, String>{};
    for (final p in shown) {
      final (key, title) = switch (_group) {
        _Group.municipio => (
            _city(p)?.id ?? '',
            _city(p)?.name ?? 'Sin municipio identificado'
          ),
        _Group.tipo => (p.category, p.info.plural),
        _Group.fecha => (
            '${_when(p).year}-${_when(p).month}',
            '${monthShort(_when(p).month)} ${_when(p).year}'
          ),
      };
      (groups[key] ??= []).add(p);
      titles[key] = title;
    }
    final order = groups.keys.toList();
    if (_group != _Group.fecha) {
      order.sort((a, b) {
        if (a.isEmpty != b.isEmpty) return a.isEmpty ? 1 : -1;
        final c = groups[b]!.length.compareTo(groups[a]!.length);
        return c != 0
            ? c
            : foldText(titles[a]!).compareTo(foldText(titles[b]!));
      });
    }

    final items = <Widget Function()>[];
    for (final key in order) {
      final list = groups[key]!;
      final forced = query.isNotEmpty || order.length == 1;
      final open = forced || _open.contains('${_group.name}/$key');
      items.add(() => Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: GroupHeader(
              title: titles[key]!,
              note: list.length == 1 ? '1 lugar' : '${list.length} lugares',
              leading: _group == _Group.tipo
                  ? FoundTile(list.first.info.icon, size: 36)
                  : null,
              open: open,
              onTap: forced
                  ? null
                  : () => setState(() {
                        final id = '${_group.name}/$key';
                        open ? _open.remove(id) : _open.add(id);
                      }),
            ),
          ));
      if (!open) continue;
      for (final p in list) {
        items.add(() => FindRow(
              key: ValueKey(p.id),
              poi: p,
              note: _group == _Group.municipio ? null : _city(p)?.name,
              onTap: () => Navigator.of(context).push(PlaceScreen.route(s, p)),
            ));
      }
      items.add(() => const SizedBox(height: 10));
    }

    return BrowseFrame(
      title: only == null ? 'Tus hallazgos' : 'Hallazgos en ${only.name}',
      count: shown.length == all.length
          ? '${all.length}'
          : '${shown.length} de ${all.length}',
      search: SearchBox(
          controller: _search,
          hint: only == null ? 'Buscar lugar o municipio' : 'Buscar lugar',
          onChanged: (_) => setState(() {})),
      controls: [
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 20),
          child: Segmented<_Group>(
            options: [
              if (only == null) (_Group.municipio, 'Municipio'),
              (_Group.tipo, 'Tipo'),
              (_Group.fecha, 'Fecha'),
            ],
            value: _group,
            height: 36,
            onChanged: (v) => setState(() {
              _group = v;
              if (only == null) _lastGroup = v;
            }),
          ),
        ),
        ChipRow(children: [
          BrChip('Todos',
              selected: _type == null, onTap: () => setState(() => _type = null)),
          for (final e in poiCategories.entries)
            if ((counts[e.key] ?? 0) > 0 || _type == e.key)
              BrChip('${e.value.plural} · ${counts[e.key] ?? 0}',
                  selected: _type == e.key,
                  onTap: () =>
                      setState(() => _type = _type == e.key ? null : e.key)),
        ]),
      ],
      items: items,
      empty: all.isEmpty
          ? 'Aún no has encontrado lugares.'
          : 'Ningún hallazgo coincide. Prueba con otra palabra u otro tipo.',
    );
  }
}

/// One found place in a compact line.
class FindRow extends StatelessWidget {
  const FindRow({super.key, required this.poi, required this.onTap, this.note});
  final Poi poi;
  final String? note;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => InkWell(
        borderRadius: BorderRadius.circular(12),
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 7),
          child: Row(children: [
            FoundTile(poi.info.icon, size: 36),
            const SizedBox(width: 12),
            Expanded(
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text(poi.name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: BrText.ui(14, weight: FontWeight.w600)),
                const SizedBox(height: 1),
                Text(
                    [
                      poi.info.label,
                      ?note,
                      fmtWhen(DateTime.fromMillisecondsSinceEpoch(poi.discovered!)),
                    ].join(' · '),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: BrText.ui(12, color: Br.textMuted)),
              ]),
            ),
            const SizedBox(width: 8),
            const BrIcon(BrIcons.chevron, size: 16, color: Br.textMuted, stroke: 2),
          ]),
        ),
      );
}
