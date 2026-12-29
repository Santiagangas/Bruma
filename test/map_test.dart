import 'dart:ui' as ui;

import 'package:bruma/app_state.dart';
import 'package:bruma/data/store.dart';
import 'package:bruma/models.dart';
import 'package:bruma/services/osm.dart';
import 'package:bruma/settings.dart';
import 'package:bruma/ui/map_screen.dart';
import 'package:bruma/ui/widgets.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:latlong2/latlong.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Every tile is the same image, already in memory.
class _OneImage extends TileProvider {
  _OneImage(this.image);
  final ui.Image image;
  @override
  ImageProvider getImage(TileCoordinates coordinates, TileLayer options) =>
      _Memory(image);
}

class _Memory extends ImageProvider<_Memory> {
  const _Memory(this.image);
  final ui.Image image;
  @override
  Future<_Memory> obtainKey(ImageConfiguration configuration) =>
      SynchronousFuture(this);
  @override
  ImageStreamCompleter loadImage(_Memory key, ImageDecoderCallback decode) =>
      OneFrameImageStreamCompleter(
          SynchronousFuture(ImageInfo(image: image.clone())));
}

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
}

class _Offline extends OsmClient {
  @override
  Future<List<AreaRef>> areasAt(LatLng p) async => throw Exception('sin red');
  @override
  Future<List<Poi>> poisInTile(int tile) async => throw Exception('sin red');
}

void main() {
  for (final style in MapStyle.values) {
    testWidgets('tiles fade in and show in style ${style.name}', (t) async {
      final image = (await t.runAsync(() async {
        final rec = ui.PictureRecorder();
        Canvas(rec).drawColor(const Color(0xFFF2EFE9), BlendMode.src);
        return rec.endRecording().toImage(256, 256);
      }))!;
      final key = GlobalKey();
      await t.pumpWidget(MaterialApp(
        home: RepaintBoundary(
          key: key,
          child: FlutterMap(
            options: const MapOptions(
                initialCenter: LatLng(5, -75),
                initialZoom: 16,
                backgroundColor: Color(0xFFFF0000)),
            children: [styledTiles(style, provider: _OneImage(image))],
          ),
        ),
      ));
      Future<Color> middle() async {
        final box =
            key.currentContext!.findRenderObject()! as RenderRepaintBoundary;
        final data = (await t.runAsync(() async =>
            (await box.toImage()).toByteData()))!;
        final at = ((box.size.height ~/ 2) * box.size.width.toInt() +
                box.size.width ~/ 2) *
            4;
        return Color.fromARGB(255, data.getUint8(at), data.getUint8(at + 1),
            data.getUint8(at + 2));
      }

      await t.pump();
      // Half way through the fade: the crash was here.
      await t.pump(const Duration(milliseconds: 50));
      expect(t.takeException(), isNull);
      await t.pump(const Duration(milliseconds: 500));
      await t.pump();
      expect(t.takeException(), isNull);
      final c = await middle();
      // No red background left, and dark only in the dark style.
      expect((c.r - c.g).abs(), lessThan(.1), reason: '$c');
      expect(c.computeLuminance() < .1, style == MapStyle.oscuro,
          reason: '$c');
      await t.pumpWidget(const SizedBox());
    });
  }

  testWidgets('the whole map screen moves and zooms with places on it',
      (t) async {
    t.view.physicalSize = const Size(1080, 2400);
    t.view.devicePixelRatio = 3;
    addTearDown(t.view.reset);
    SharedPreferences.setMockInitialValues({});
    final settings = Settings();
    late AppState s;
    await t.runAsync(() async {
      // The test font is much wider than the real one.
      final font = FontLoader('Sora');
      for (final w in [500, 600, 700, 800]) {
        font.addFont(rootBundle.load('assets/fonts/Sora-$w.ttf'));
      }
      await font.load();
      await settings.load();
      s = AppState(store: _MemStore(), osm: _Offline());
      for (var i = 0; i < 30; i++) {
        await s.processFix(Fix(5 + i * .0001, -75,
            accuracy: 8, time: DateTime(2026, 11, 2, 8, 0, i * 9)));
      }
    });
    for (var i = 0; i < 40; i++) {
      final p = Poi(
          id: 'node/$i',
          name: 'Lugar $i',
          category: poiCategories.keys.elementAt(i % poiCategories.length),
          lat: 5 + (i % 8) * .0006,
          lon: -75 + (i ~/ 8) * .0006,
          discovered: i.isEven ? 1 : null);
      s.pois[p.id] = p;
    }
    await t.pumpWidget(MaterialApp(
      home: Scaffold(
        body: MapScreen(
            state: s, settings: settings, onOpenTab: (_) {}, onOpenStats: () {}),
      ),
    ));
    await t.pump(const Duration(seconds: 1));
    expect(t.takeException(), isNull);
    expect(find.byType(FoundMarker), findsWidgets);
    expect(find.byType(MysteryMarker), findsWidgets);

    final map = t.widget<FlutterMap>(find.byType(FlutterMap)).mapController!;
    for (final zoom in [17.0, 16.2, 15.0, 13.5, 12.0, 8.0, 3.0, 14.0, 19.0]) {
      for (final shift in [0.0, .001, .004]) {
        map.move(LatLng(5 + shift, -75 + shift), zoom);
        await t.pump(const Duration(milliseconds: 16));
        expect(t.takeException(), isNull, reason: 'zoom $zoom');
      }
    }
    // A place found while looking at it changes its marker.
    map.move(const LatLng(5, -75), 17);
    await t.pump();
    final before = t.widgetList(find.byType(FoundMarker)).length;
    s.pois['node/1']!.discovered = 1;
    s.badgesVersion.value++;
    s.notifyListeners();
    await t.pump();
    expect(t.widgetList(find.byType(FoundMarker)).length, before + 1);
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 5));
  });
}
