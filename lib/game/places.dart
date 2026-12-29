import 'package:latlong2/latlong.dart';

import '../app_state.dart';
import '../geo/cells.dart';
import '../models.dart';

/// Text without accents or capitals, to search "bogota" and find "Bogotá".
String foldText(String s) {
  const from = 'áàäâãéèëêíìïîóòöôõúùüûñç';
  const to = 'aaaaaeeeeiiiiooooouuuunc';
  final b = StringBuffer();
  for (final c in s.toLowerCase().split('')) {
    final i = from.indexOf(c);
    b.write(i < 0 ? c : to[i]);
  }
  return b.toString();
}

/// Whether every word of [query] appears in [text], in any order.
bool matchesSearch(String text, String query) {
  final t = foldText(text);
  return foldText(query)
      .split(RegExp(r'\s+'))
      .every((word) => word.isEmpty || t.contains(word));
}

final _inside = Expando<LatLng>();
final _parents = Expando<Map<AreaKind, City>>();

/// Some point inside [c] (its outline can be any shape, so the centre of its
/// box may be outside).
LatLng pointInside(City c) {
  final known = _inside[c];
  if (known != null) return known;
  final s = c.shape;
  for (var n = 2; n <= 32; n *= 2) {
    for (var i = 1; i < n; i++) {
      for (var j = 1; j < n; j++) {
        final lat = s.minLat + (s.maxLat - s.minLat) * i / n;
        final lon = s.minLon + (s.maxLon - s.minLon) * j / n;
        if (s.contains(lat, lon)) return _inside[c] = LatLng(lat, lon);
      }
    }
  }
  return _inside[c] =
      LatLng(s.centerLat, (s.minLon + s.maxLon) / 2);
}

extension Territories on AppState {
  /// The known area of [kind] that contains [c].
  City? parentOf(City c, AreaKind kind) {
    final known = _parents[c]?[kind];
    if (known != null) return known;
    final p = pointInside(c);
    for (final a in areas) {
      if (a.kind == kind && a.shape.contains(p.latitude, p.longitude)) {
        return (_parents[c] ??= {})[kind] = a;
      }
    }
    return null; // may still be looked up later
  }

  /// Where you have been the most inside [c], to show it on the map.
  LatLng mostExploredIn(City c) {
    LatLng? best;
    var most = 0;
    for (final keys in buckets.values) {
      if (keys.length <= most) continue;
      final p = Cells.center(keys[keys.length ~/ 2]);
      if (!c.shape.contains(p.latitude, p.longitude)) continue;
      best = p;
      most = keys.length;
    }
    return best ?? pointInside(c);
  }
}
