import 'dart:convert';

import 'package:bruma/app_state.dart';
import 'package:bruma/data/store.dart';
import 'package:bruma/game/places.dart';
import 'package:bruma/models.dart';
import 'package:bruma/settings.dart';
import 'package:bruma/ui/browse.dart';
import 'package:bruma/ui/cities_screen.dart';
import 'package:bruma/ui/discover_screen.dart';
import 'package:bruma/ui/finds_screen.dart';
import 'package:bruma/ui/progress_screen.dart';
import 'package:bruma/ui/theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

City _box(String id, String name, AreaKind kind, double lat, double lon,
        double h, double w) =>
    City(
      id: id,
      name: name,
      kind: kind,
      geojson: jsonEncode({
        'type': 'Polygon',
        'coordinates': [
          [[lon, lat], [lon + w, lat], [lon + w, lat + h], [lon, lat + h], [lon, lat]]
        ],
      }),
    );

/// 90 municipalities in three regions and 400 finds.
AppState _bigState() {
  final s = AppState(store: Store());
  s.areas.add(_box('pais', 'Colombia', AreaKind.pais, 0, -80, 10, 10));
  const regions = ['Tolima', 'Quindío', 'Bogotá D.C.'];
  for (var r = 0; r < 3; r++) {
    s.areas.add(_box('r$r', regions[r], AreaKind.region, r * 3.0, -80, 3, 3));
    s.cityCells['r$r'] = 200000 * (r + 1);
    for (var i = 0; i < 30; i++) {
      final c = _box('c$r-$i', i == 0 ? ['Falan', 'Armenia', 'Bogotá'][r] : 'Pueblo $r-$i',
          AreaKind.ciudad, r * 3.0 + (i ~/ 6) * .5, -80 + (i % 6) * .5, .4, .4);
      s.cities.add(c);
      s.cityCells[c.id] = 100000 ~/ (i + 1 + r);
      s.areaAdded[c.id] = DateTime(2026, 1 + r, 1 + i % 28).millisecondsSinceEpoch;
    }
  }
  final kinds = poiCategories.keys.toList();
  for (var i = 0; i < 400; i++) {
    final c = s.cities[(i * i) % 90];
    final p = Poi(
      id: 'node/$i',
      name: i == 7 ? 'Mirador del Águila' : 'Lugar número $i',
      category: kinds[i % kinds.length],
      lat: c.shape.minLat + .1,
      lon: c.shape.minLon + .1,
      discovered: DateTime(2026, 1 + i % 12, 1 + i % 28).millisecondsSinceEpoch,
    );
    s.pois[p.id] = p;
  }
  return s;
}

void main() {
  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    final font = FontLoader('Sora');
    for (final w in [500, 600, 700, 800]) {
      font.addFont(rootBundle.load('assets/fonts/Sora-$w.ttf'));
    }
    await font.load();
  });

  Future<void> show(WidgetTester t, Widget child) async {
    t.view.physicalSize = const Size(360, 800);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    await t.pumpWidget(MaterialApp(theme: buildTheme(), home: Scaffold(body: child)));
    await t.pumpAndSettle();
  }

  test('search ignores accents, capitals and word order', () {
    expect(matchesSearch('Bogotá D.C.', 'bogota'), isTrue);
    expect(matchesSearch('Mirador del Águila', 'aguila mir'), isTrue);
    expect(matchesSearch('Falan', 'falanx'), isFalse);
    expect(matchesSearch('Falan', ''), isTrue);
  });

  testWidgets('progress and discover only show a summary', (t) async {
    final s = _bigState()..distanceM = 20817400;
    await show(t, ProgressScreen(
        state: s, settings: Settings(), onOpenStats: () {}, onShowMap: () {}));
    expect(find.text('20 817'), findsOneWidget);
    await t.scrollUntilVisible(find.byType(SeeAllCard), 200);
    expect(find.text('Ver los 90 municipios'), findsOneWidget);
    expect(find.byType(CityRow, skipOffstage: false), findsNWidgets(3));

    await show(t, DiscoverScreen(state: s, onShowMap: () {}));
    await t.scrollUntilVisible(find.byType(SeeAllCard), 200,
        scrollable: find.byType(Scrollable).first);
    expect(find.text('Ver los 400 hallazgos'), findsOneWidget);
    expect(t.takeException(), isNull);
  });

  testWidgets('municipalities fold by region and can be searched', (t) async {
    var toMap = false;
    final s = _bigState();
    await show(t, CitiesScreen(state: s, onShowMap: () => toMap = true));
    // Folded: just the three regions.
    expect(find.byType(GroupHeader), findsNWidgets(3));
    expect(find.byType(CityRow), findsNothing);
    await t.tap(find.text('Tolima'));
    await t.pumpAndSettle();
    expect(find.text('Falan'), findsOneWidget);
    await t.tap(find.text('Tolima'));
    await t.pumpAndSettle();
    expect(find.byType(CityRow), findsNothing);

    await t.enterText(find.byType(TextField), 'bogota');
    await t.pumpAndSettle();
    expect(find.text('30 de 90'), findsOneWidget); // the whole region
    await t.enterText(find.byType(TextField), 'fálan');
    await t.pumpAndSettle();
    expect(find.text('1 de 90'), findsOneWidget);
    await t.enterText(find.byType(TextField), 'zzz');
    await t.pumpAndSettle();
    expect(find.textContaining('No hay ningún municipio'), findsOneWidget);
    await t.enterText(find.byType(TextField), 'falan');
    await t.pumpAndSettle();

    await t.tap(find.byType(CityRow));
    await t.pumpAndSettle();
    expect(find.text('TOLIMA · COLOMBIA'), findsOneWidget);
    await t.tap(find.text('Ver en el mapa'));
    await t.pumpAndSettle();
    expect(toMap, isTrue);
    final at = s.focus.value!.$2;
    expect(s.cities.first.shape.contains(at.latitude, at.longitude), isTrue);
  });

  testWidgets('the full list sorts by share, area, newest and name', (t) async {
    final s = _bigState();
    await show(t, CitiesScreen(state: s, onShowMap: () {}));
    await t.tap(find.text('Lista completa'));
    await t.pumpAndSettle();
    City first() => t.widget<CityRow>(find.byType(CityRow).first).city;
    double top(double Function(City) f) =>
        s.cities.map(f).reduce((a, b) => a > b ? a : b);
    expect(s.cityPercent(first()), top(s.cityPercent));
    await t.tap(find.text('Más km²'));
    await t.pumpAndSettle();
    expect(s.cityKm2(first()), top(s.cityKm2));
    await t.tap(find.text('Más nuevos'));
    await t.pumpAndSettle();
    expect(s.areaAdded[first().id], top((c) => s.areaAdded[c.id]!.toDouble()));
    await t.ensureVisible(find.text('A–Z'));
    await t.tap(find.text('A–Z'));
    await t.pumpAndSettle();
    expect(first().name, 'Armenia');
    expect(t.takeException(), isNull);
  });

  testWidgets('finds fold by municipality, type and month', (t) async {
    final s = _bigState();
    await show(t, FindsScreen(state: s));
    expect(find.byType(FindRow), findsNothing);
    await t.tap(find.text('Tipo'));
    await t.pumpAndSettle();
    expect(find.byType(GroupHeader), findsNWidgets(poiCategories.length));
    await t.tap(find.text('Fecha'));
    await t.pumpAndSettle();
    expect(find.text('Dic 2026'), findsOneWidget);
    await t.tap(find.text('Dic 2026'));
    await t.pumpAndSettle();
    expect(find.byType(FindRow), findsWidgets);

    await t.enterText(find.byType(TextField), 'aguila');
    await t.pumpAndSettle();
    expect(find.text('1 de 400'), findsOneWidget);
    expect(find.text('Mirador del Águila'), findsOneWidget);
    expect(t.takeException(), isNull);

    // Only one municipality.
    await show(t, FindsScreen(key: UniqueKey(), state: s, city: s.cities[1]));
    final n = s.placesIn(s.cities[1]).$1;
    expect(n, greaterThan(0));
    expect(find.text('$n'), findsOneWidget);
  });
}
