import 'dart:convert';
import 'dart:math' as math;

import 'package:http/http.dart' as http;
import 'package:latlong2/latlong.dart';

import '../models.dart';

/// Free OpenStreetMap services. Only coordinates of the area being looked up
/// are sent; your history and progress never leave the phone.
class OsmClient {
  static const userAgent = 'Bruma/1.0 (app personal de exploracion)';
  static const poiTileZoom = 14;

  final http.Client _http = http.Client();

  /// OSM admin_level used for municipalities in each country (8 elsewhere).
  static const _municipalityLevel = {
    'CO': 6, 'MX': 6, 'EC': 6, 'VE': 6, 'BO': 6, 'PY': 6,
  };

  /// OSM admin_level of localities (localidades, comunas) by country. Where
  /// missing, the first level inside the municipality is used.
  static const _localityLevel = {'CO': 8};

  /// Local name of the first level below the country.
  static const _regionLabel = {
    'CO': 'Departamento', 'PE': 'Departamento', 'BO': 'Departamento',
    'PY': 'Departamento', 'UY': 'Departamento', 'GT': 'Departamento',
    'HN': 'Departamento', 'SV': 'Departamento', 'NI': 'Departamento',
    'AR': 'Provincia', 'EC': 'Provincia', 'ES': 'Provincia',
    'PA': 'Provincia', 'CR': 'Provincia', 'DO': 'Provincia', 'CU': 'Provincia',
    'MX': 'Estado', 'VE': 'Estado', 'BR': 'Estado', 'US': 'Estado',
    'CL': 'Región', 'FR': 'Región', 'IT': 'Región',
  };

  /// Outline detail (degrees) by kind: big areas need far fewer points.
  static const _detail = {
    AreaKind.localidad: '0.0002',
    AreaKind.urbana: '0.0002',
    AreaKind.ciudad: '0.0002',
    AreaKind.region: '0.002',
    AreaKind.pais: '0.01',
  };

  /// The administrative areas containing [p], one per kind when OSM has it:
  /// Overpass finds which boundaries contain the point. Outlines are fetched
  /// separately with [boundary].
  Future<List<AreaRef>> areasAt(LatLng p) async {
    final q = '[out:json][timeout:25];'
        'is_in(${p.latitude},${p.longitude})->.a;'
        'rel(pivot.a)[boundary=administrative];out tags;';
    final rels = [
      for (final e in (await _overpass(q))['elements'] as List<dynamic>)
        e as Map<String, dynamic>
    ];
    int levelOf(Map<String, dynamic> e) =>
        int.tryParse('${(e['tags'] as Map?)?['admin_level']}') ?? 0;
    Map<String, dynamic>? countryRel;
    String? country;
    for (final e in rels) {
      if (levelOf(e) == 2) {
        countryRel = e;
        country = (e['tags'] as Map)['ISO3166-1:alpha2'] as String? ??
            (e['tags'] as Map)['ISO3166-1'] as String?;
      }
    }
    final target = _municipalityLevel[country] ?? 8;

    // City: the exact level if present, otherwise the closest larger area.
    Map<String, dynamic>? city;
    for (final e in rels) {
      final l = levelOf(e);
      if (l < 3 || l > target) continue;
      if (city == null || l > levelOf(city)) city = e;
    }
    final cityLevel = city == null ? target : levelOf(city);

    // Region: the level below the country, ideally 4.
    Map<String, dynamic>? region;
    for (final e in rels) {
      final l = levelOf(e);
      if (l < 3 || l >= cityLevel) continue;
      if (region == null ||
          (l - 4).abs() < (levelOf(region) - 4).abs() ||
          ((l - 4).abs() == (levelOf(region) - 4).abs() &&
              l < levelOf(region))) {
        region = e;
      }
    }

    // Locality: the country's usual level, else the first one inside the
    // city.
    Map<String, dynamic>? local;
    if (city != null) {
      final wanted = _localityLevel[country];
      for (final e in rels) {
        final l = levelOf(e);
        if (l <= cityLevel || l > 10) continue;
        if (l == wanted) {
          local = e;
          break;
        }
        if (local == null || l < levelOf(local)) local = e;
      }
    }

    // Urban area: a level between the municipality and the locality, when
    // OSM has one (Bogotá ciudad, inside the Bogotá D.C. municipality).
    Map<String, dynamic>? urban;
    if (local != null && levelOf(local) == _localityLevel[country]) {
      for (final e in rels) {
        final l = levelOf(e);
        if (l <= cityLevel || l >= levelOf(local)) continue;
        if (urban == null || l > levelOf(urban)) urban = e;
      }
    }

    AreaRef ref(Map<String, dynamic> e, AreaKind kind, String label) => AreaRef(
          id: 'relation/${e['id']}',
          kind: kind,
          label: label,
          name: ((e['tags'] as Map)['name:es'] as String? ??
                  (e['tags'] as Map)['name'] as String?)
              ?.trim(),
        );
    return [
      if (local != null) ref(local, AreaKind.localidad, _localLabel(local)),
      if (urban != null) ref(urban, AreaKind.urbana, 'Ciudad'),
      if (city != null) ref(city, AreaKind.ciudad, 'Municipio'),
      if (region != null)
        ref(region, AreaKind.region, _regionLabel[country] ?? 'Región'),
      if (countryRel != null) ref(countryRel, AreaKind.pais, 'País'),
    ];
  }

  /// "Comuna" for Medellín's comunas, "Localidad" otherwise.
  static String _localLabel(Map<String, dynamic> e) {
    final name = '${(e['tags'] as Map)['name'] ?? ''}'.toLowerCase();
    return name.startsWith('comuna') ? 'Comuna' : 'Localidad';
  }

  /// Outline of [area] from Nominatim, or null if it has none usable.
  Future<City?> boundary(AreaRef area) async {
    final uri = Uri.https('nominatim.openstreetmap.org', '/lookup', {
      'osm_ids': 'R${area.id.split('/').last}',
      'format': 'jsonv2',
      'polygon_geojson': '1',
      'polygon_threshold': _detail[area.kind]!,
      'accept-language': 'es',
    });
    final res = await _http
        .get(uri, headers: {'User-Agent': userAgent})
        .timeout(const Duration(seconds: 30));
    if (res.statusCode != 200) return null;
    final list = jsonDecode(utf8.decode(res.bodyBytes)) as List<dynamic>;
    if (list.isEmpty) return null;
    final j = list.first as Map<String, dynamic>;
    final geo = j['geojson'];
    if (geo is! Map<String, dynamic>) return null;
    if (geo['type'] != 'Polygon' && geo['type'] != 'MultiPolygon') return null;
    final name = (j['name'] as String?)?.trim();
    return City(
      id: area.id,
      name: (name != null && name.isNotEmpty)
          ? name
          : (area.name ?? 'Lugar sin nombre'),
      geojson: jsonEncode(geo),
      kind: area.kind,
      label: area.label,
    );
  }

  /// Runs an Overpass query. If the free server is busy it waits and tries
  /// again; without connection it fails at once, so no signal does not mean
  /// a minute of retries.
  Future<Map<String, dynamic>> _overpass(String query) async {
    for (var attempt = 0;; attempt++) {
      final res = await _http
          .post(Uri.https('overpass-api.de', '/api/interpreter'),
              headers: {'User-Agent': userAgent}, body: {'data': query})
          .timeout(const Duration(seconds: 40));
      if (res.statusCode == 200) {
        return jsonDecode(utf8.decode(res.bodyBytes)) as Map<String, dynamic>;
      }
      final busy = res.statusCode == 429 ||
          res.statusCode == 503 ||
          res.statusCode == 504;
      if (!busy || attempt >= 2) {
        throw http.ClientException('Overpass ${res.statusCode}');
      }
      await Future<void>.delayed(Duration(seconds: 8 * (attempt + 1)));
    }
  }

  /// Points of interest inside one zoom-14 tile, via the Overpass API.
  Future<List<Poi>> poisInTile(int tile) async {
    final n = 1 << poiTileZoom;
    final x = tile ~/ n, y = tile % n;
    final west = x / n * 360 - 180;
    final east = (x + 1) / n * 360 - 180;
    final north = _tileLat(y, n);
    final south = _tileLat(y + 1, n);
    final bbox = '$south,$west,$north,$east';
    final query = '[out:json][timeout:25];('
        'nwr["historic"]["name"]($bbox);'
        'nwr["tourism"~"^(attraction|viewpoint|museum|gallery|artwork)\$"]["name"]($bbox);'
        'nwr["leisure"~"^(park|garden|nature_reserve)\$"]["name"]($bbox);'
        'nwr["natural"~"^(peak|waterfall|cave_entrance|spring|volcano|beach)\$"]["name"]($bbox);'
        ');out center tags;';
    final j = await _overpass(query);
    final out = <Poi>[];
    for (final e in j['elements'] as List<dynamic>) {
      final el = e as Map<String, dynamic>;
      final tags = (el['tags'] as Map?)?.cast<String, dynamic>() ?? {};
      final name = tags['name'] as String?;
      final pos = el['center'] as Map<String, dynamic>? ?? el;
      final lat = (pos['lat'] as num?)?.toDouble();
      final lon = (pos['lon'] as num?)?.toDouble();
      final cat = _category(tags);
      if (name == null || lat == null || lon == null || cat == null) continue;
      out.add(Poi(
        id: '${el['type']}/${el['id']}',
        name: name,
        category: cat,
        lat: lat,
        lon: lon,
      ));
    }
    return out;
  }

  static int tileOf(LatLng p) {
    final n = 1 << poiTileZoom;
    final x = ((p.longitude + 180) / 360 * n).floor().clamp(0, n - 1);
    final r = p.latitude * math.pi / 180;
    final y = ((1 - math.log(math.tan(r) + 1 / math.cos(r)) / math.pi) / 2 * n)
        .floor()
        .clamp(0, n - 1);
    return x * n + y;
  }

  /// The tile at [tile] plus its 8 neighbours.
  static List<int> neighbourhood(int tile) {
    final n = 1 << poiTileZoom;
    final x = tile ~/ n, y = tile % n;
    return [
      for (var dx = -1; dx <= 1; dx++)
        for (var dy = -1; dy <= 1; dy++)
          if (y + dy >= 0 && y + dy < n) ((x + dx + n) % n) * n + (y + dy)
    ];
  }

  static double _tileLat(int y, int n) {
    final m = math.pi * (1 - 2 * y / n);
    return 180 / math.pi * math.atan(0.5 * (math.exp(m) - math.exp(-m)));
  }

  static String? _category(Map<String, dynamic> t) {
    final tourism = t['tourism'];
    if (tourism == 'viewpoint') return 'mirador';
    if (tourism == 'museum' || tourism == 'gallery') return 'museo';
    if (tourism == 'artwork') return 'arte';
    if (t['natural'] != null) return 'naturaleza';
    if (t['leisure'] == 'nature_reserve') return 'naturaleza';
    if (t['leisure'] == 'park' || t['leisure'] == 'garden') return 'parque';
    final historic = t['historic'];
    if (historic == 'monument' ||
        historic == 'memorial' ||
        historic == 'statue' ||
        historic == 'obelisk') {
      return 'monumento';
    }
    if (historic != null) return 'historico';
    if (tourism == 'attraction') return 'monumento';
    return null;
  }
}

/// An administrative area found by [OsmClient.areasAt], before its outline
/// is downloaded.
class AreaRef {
  const AreaRef(
      {required this.id, required this.kind, required this.label, this.name});
  final String id;
  final AreaKind kind;
  final String label;
  final String? name;
}
