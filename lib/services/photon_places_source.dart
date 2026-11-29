import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart' show debugPrint;
import 'package:geolocator/geolocator.dart';
import 'package:http/http.dart' as http;

import '../models/poi.dart';
import 'overpass_service.dart';
import 'places_source.dart';

/// OpenStreetMap data from another door: komoot's Photon (photon.komoot.io), a search engine built
/// on the same OSM database but run on its own servers. When every Overpass mirror is overloaded,
/// this still gives the same objects with the same ids (`osm_node_…`), so the places that Overpass
/// later brings simply replace them.
///
/// One request returns at most [limit] places, nearest first, so the kinds of places are split into
/// a few groups asked side by side. Only the position of the search is sent, as with Overpass.
class PhotonPlacesSource implements PlacesSource {
  PhotonPlacesSource({this.radiusM = 1000, this.timeout = const Duration(seconds: 12)});

  final double radiusM;
  final Duration timeout;

  /// Photon never returns more than this per request.
  static const int limit = 50;

  static const _userAgent = 'NotMiss/1.1 (https://github.com/DuloVod/NotMiss; walking tour guide app)';

  /// The kinds of places a walker comes up to, in groups of one request each.
  static const List<List<String>> groups = [
    ['historic'],
    [
      'tourism:attraction', 'tourism:museum', 'tourism:artwork', 'tourism:viewpoint', 'tourism:gallery',
      'man_made:tower', 'man_made:lighthouse', 'man_made:windmill', 'man_made:obelisk',
    ],
    [
      'amenity:place_of_worship', 'amenity:fountain', 'amenity:theatre', 'amenity:library',
      'amenity:arts_centre', 'amenity:monastery', 'leisure:park', 'leisure:garden', 'place:square',
    ],
  ];

  @override
  String get name => 'photon';

  @override
  Future<SourceResult> search(double lat, double lng, {required List<String> languages}) async {
    // Photon knows only a few languages; "default" gives the local name, as OSM's `name` does.
    final first = languages.isEmpty ? '' : languages.first;
    final lang = const {'en', 'de', 'fr'}.contains(first) ? first : 'default';
    final answers = await Future.wait([
      for (final g in groups)
        _ask(lat, lng, g, lang).then<(List<Poi>, bool)?>((v) => v, onError: (Object e) {
          debugPrint('[Photon] ${g.first}… failed: $e');
          return null;
        }),
    ]);
    if (answers.every((a) => a == null)) throw http.ClientException('Photon did not answer');

    final out = <Poi>[];
    final seen = <String>{};
    var covered = radiusM;
    for (final answer in answers) {
      if (answer == null) {
        covered = 0; // a kind of places is missing: the list is not complete anywhere
        continue;
      }
      final (list, hitLimit) = answer;
      final r = coveredRadius(list, lat, lng, radiusM, hitLimit: hitLimit);
      if (r < covered) covered = r;
      for (final p in list) {
        if (seen.add(p.id)) out.add(p);
      }
    }
    return SourceResult(OverpassService.dedupeByName(out), covered);
  }

  /// One group: the places, and whether Photon stopped at its limit (then farther ones are missing).
  Future<(List<Poi>, bool)> _ask(double lat, double lng, List<String> tags, String lang) async {
    final query = [
      'lat=$lat',
      'lon=$lng',
      'radius=${radiusM / 1000}',
      'limit=$limit',
      'lang=$lang',
      for (final t in tags) 'osm_tag=${Uri.encodeQueryComponent(t)}',
    ].join('&');
    final uri = Uri.parse('https://photon.komoot.io/reverse?$query');
    final res = await http.get(uri, headers: {'User-Agent': _userAgent}).timeout(timeout);
    if (res.statusCode != 200) throw http.ClientException('HTTP ${res.statusCode}', uri);
    final features = _features(utf8.decode(res.bodyBytes));
    // Counted before filtering: the limit is on what Photon sent.
    return (parseFeatures(features), features.length >= limit);
  }

  static List<dynamic> _features(String body) {
    try {
      final json = jsonDecode(body);
      final f = json is Map ? json['features'] : null;
      return f is List ? f : const [];
    } catch (_) {
      return const [];
    }
  }

  /// Reads a Photon answer (GeoJSON) into places.
  static List<Poi> parse(String body) => parseFeatures(_features(body));

  static List<Poi> parseFeatures(List<dynamic> features) {
    final out = <Poi>[];
    for (final raw in features) {
      try {
        final f = raw as Map<String, dynamic>;
        final props = f['properties'] as Map<String, dynamic>;
        final coords = (f['geometry'] as Map<String, dynamic>)['coordinates'] as List;
        final name = (props['name'] as String? ?? '').trim();
        final key = props['osm_key'] as String?;
        final value = props['osm_value'] as String?;
        final type = const {'N': 'node', 'W': 'way', 'R': 'relation'}[props['osm_type']];
        final id = props['osm_id'];
        if (name.isEmpty || key == null || value == null || type == null || id == null) continue;
        if (key == 'place' && value != 'square') continue; // a town surrounds you, it is not a stop
        final lng = (coords[0] as num).toDouble();
        final lat = (coords[1] as num).toDouble();
        final tags = <String, String>{key: value, 'name': name};
        out.add(Poi(
          id: 'osm_${type}_$id',
          name: name,
          latitude: lat,
          longitude: lng,
          triggerRadius: OverpassService.triggerRadiusFor(_halfDiagonal(props['extent']), tags),
          shortDescription: OverpassService.describe(tags),
          facts: const [],
          narrationText: '',
          sources: [
            PoiSource(title: '© OpenStreetMap contributors', url: 'https://www.openstreetmap.org/$type/$id'),
          ],
          confidence: 'osm',
          osmTags: tags,
        ));
      } catch (_) {} // one odd feature must not lose the others
    }
    return out;
  }

  /// Photon's extent is [west, north, east, south].
  static double? _halfDiagonal(Object? extent) {
    if (extent is! List || extent.length != 4) return null;
    final e = [for (final v in extent) (v as num).toDouble()];
    return Geolocator.distanceBetween(e[3], e[0], e[1], e[2]) / 2;
  }
}
