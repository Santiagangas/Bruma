import 'dart:ui' as ui;

import 'package:bruma/app_state.dart';
import 'package:bruma/data/store.dart';
import 'package:bruma/geo/cells.dart';
import 'package:bruma/models.dart';
import 'package:bruma/services/osm.dart';
import 'package:bruma/settings.dart';
import 'package:bruma/ui/fog_layer.dart';
import 'package:bruma/ui/timeline_screen.dart';
import 'package:bruma/ui/widgets.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:latlong2/latlong.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _MemStore extends Store {
  @override
  Future<void> saveProgress({
    required Iterable<int> newCells,
    Iterable<(double, double)> newPoints = const [],
    Iterable<int> newFills = const [],
    Map<int, int> newSpecks = const {},
    required int ts,
    required String day,
    required Map<String, String> meta,
  }) async {}
  @override
  Future<void> addBadge(String id, int ts) async {}
}

class _Offline extends OsmClient {
  @override
  Future<List<AreaRef>> areasAt(LatLng p) async => throw Exception('sin red');
  @override
  Future<List<Poi>> poisInTile(int tile) async => throw Exception('sin red');
}

const _deg = 111195.0;
const _paper = Color(0xFFFF00FF);

void main() {
  testWidgets('the fog opens exactly over the circles at every zoom',
      (t) async {
    SharedPreferences.setMockInitialValues({});
    late AppState s;
    final settings = Settings();
    await t.runAsync(() async {
      await settings.load();
      s = AppState(store: _MemStore(), osm: _Offline());
      // A dense square of 300 m, walked in rows 20 m apart, and a tail.
      var time = DateTime(2026, 11, 2, 8);
      Future<void> go(double north, double east) => s.processFix(Fix(
          5 + north / _deg, -75 + east / _deg,
          accuracy: 8, time: time = time.add(const Duration(seconds: 15))));
      for (var row = 0; row <= 15; row++) {
        for (var i = 0; i <= 15; i++) {
          await go(row * 20 - 150, (row.isEven ? i : 15 - i) * 20 - 150);
        }
      }
      for (var i = 0; i < 20; i++) {
        await go(150.0 + i * 20, 150);
      }
    });
    final circles = s.fogBuckets.values.expand((l) => l).toList();

    final key = GlobalKey();
    final map = MapController();
    await t.pumpWidget(MaterialApp(
      home: RepaintBoundary(
        key: key,
        child: FlutterMap(
          mapController: map,
          options: const MapOptions(
              initialCenter: LatLng(5, -75),
              initialZoom: 17,
              backgroundColor: _paper),
          children: [FogLayer(state: s, settings: settings)],
        ),
      ),
    ));
    for (final (zoom, north) in [
      (17.0, 0.0), (17.0, 150.0), (17.6, 300.0), (16.0, 0.0), (15.0, 0.0),
      (14.5, 0.0), (14.0, 0.0),
    ]) {
      map.move(LatLng(5 + north / _deg, -75), zoom);
      await t.pump(const Duration(seconds: 1));
      final box =
          key.currentContext!.findRenderObject()! as RenderRepaintBoundary;
      final bytes = (await t.runAsync(() async {
        final image = await box.toImage();
        return image.toByteData(format: ui.ImageByteFormat.rawRgba);
      }))!;
      final camera = map.camera;
      final unit = camera.getWorldWidthAtZoom() / Cells.n;
      final w = box.size.width.toInt(), h = box.size.height.toInt();
      var open = 0;
      for (var y = 3; y < h; y += 7) {
        for (var x = 3; x < w; x += 7) {
          final cx = (camera.pixelOrigin.dx + x + .5) / unit;
          final cy = (camera.pixelOrigin.dy + y + .5) / unit;
          // Distance to the edge of the clearing, in pixels (inside > 0).
          var depth = double.negativeInfinity;
          for (final c in circles) {
            final d =
                (c.r - (Offset(c.x, c.y) - Offset(cx, cy)).distance) * unit;
            if (d > depth) depth = d;
          }
          final at = (y * w + x) * 4;
          final red = bytes.getUint8(at), green = bytes.getUint8(at + 1);
          final reason = 'zoom $zoom, ($x, $y), $depth px';
          if (depth > 4) {
            open++;
            expect((red, green), (255, 0), reason: reason);
          } else if (depth < -3) {
            expect(red, lessThan(120), reason: reason); // fog
          }
        }
      }
      expect(open, greaterThan(0), reason: 'zoom $zoom');
    }
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('the Google Maps guide fits a narrow phone', (t) async {
    t.view.physicalSize = const Size(320, 640);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    await t.pumpWidget(MaterialApp(
        home: TimelineScreen(
            state: AppState(store: _MemStore(), osm: _Offline()))));
    await t.scrollUntilVisible(find.text('Exporta los datos'), 100);
    await t.scrollUntilVisible(find.byType(GoogleMapsButton), 200);
    expect(find.text('Elegir archivo de Google Maps'), findsOneWidget);
    expect(t.takeException(), isNull);
  });
}
