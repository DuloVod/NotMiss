import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

import '../models/poi.dart';
import 'alternative_places_service.dart';
import 'places_source.dart';

/// Places from Wikidata's own map search (query.wikidata.org, "items around a point"): monuments,
/// old houses, fountains and churches that often have no Wikipedia article and no name in
/// OpenStreetMap, but do have an entry the research can build a story from. Run by the Wikimedia
/// Foundation, separately from both Overpass and the Wikipedia search.
///
/// Only the position of the search is sent.
class WikidataPlacesSource implements PlacesSource {
  WikidataPlacesSource({this.radiusM = 1000, this.limit = 300, this.timeout = const Duration(seconds: 15)});

  final double radiusM;
  final int limit;
  final Duration timeout;

  static const _userAgent = 'NotMiss/1.1 (https://github.com/DuloVod/NotMiss; walking tour guide app)';

  @override
  String get name => 'wikidata';

  @override
  Future<SourceResult> search(double lat, double lng, {required List<String> languages}) async {
    final uri = Uri.https('query.wikidata.org', '/sparql', {'query': buildQuery(lat, lng, languages)});
    final res = await http.get(uri, headers: {
      'User-Agent': _userAgent,
      'Accept': 'application/sparql-results+json',
    }).timeout(timeout);
    if (res.statusCode != 200) throw http.ClientException('HTTP ${res.statusCode}', uri);
    final (pois, sent) = parseCounted(utf8.decode(res.bodyBytes));
    return SourceResult(pois, coveredRadius(pois, lat, lng, radiusM, hitLimit: sent >= limit));
  }

  /// Everything with coordinates within [radiusM], nearest first, with its kinds (P31) so that
  /// events and administrative units can be left out here instead of in the (slow) query.
  String buildQuery(double lat, double lng, List<String> languages) {
    final langs = [...languages.where((l) => RegExp(r'^[a-z]{2,3}$').hasMatch(l)), 'mul'].join(',');
    return '''
SELECT ?item ?itemLabel ?itemDescription ?coord ?dist (GROUP_CONCAT(DISTINCT STRAFTER(STR(?c), "entity/"); separator=" ") AS ?classes) WHERE {
  SERVICE wikibase:around { ?item wdt:P625 ?coord . bd:serviceParam wikibase:center "Point($lng $lat)"^^geo:wktLiteral . bd:serviceParam wikibase:radius "${radiusM / 1000}" . bd:serviceParam wikibase:distance ?dist . }
  OPTIONAL { ?item wdt:P31 ?c }
  SERVICE wikibase:label { bd:serviceParam wikibase:language "$langs". }
} GROUP BY ?item ?itemLabel ?itemDescription ?coord ?dist ORDER BY ?dist LIMIT $limit''';
  }

  /// Kinds of things that have coordinates but are not something to walk up to: events, wars and
  /// festivals, administrative units, towns and regions, organisations, lists.
  static const Set<String> notPlaceKinds = {
    // events
    'Q1190554', 'Q1656682', 'Q178561', 'Q188055', 'Q132241', 'Q868557', 'Q11483816', 'Q124757',
    'Q645883', 'Q198', 'Q831663', 'Q3839081', 'Q8065', 'Q2223653',
    // administrative units, settlements, regions
    'Q56061', 'Q19953632', 'Q515', 'Q1549591', 'Q7930989', 'Q12131624', 'Q486972', 'Q532', 'Q3957',
    'Q5084', 'Q104841013', 'Q1620908', 'Q82794', 'Q3024240', 'Q676050', 'Q702492', 'Q123705',
    'Q2983893', 'Q188509', 'Q15284', 'Q1907114',
    // organisations and Wikimedia pages
    'Q43229', 'Q4830453', 'Q783794', 'Q7210356', 'Q4167410', 'Q13406463', 'Q4167836',
    // too big to arrive at
    'Q4022', 'Q23397', 'Q46831',
  };

  static final RegExp _notPlaceWords = RegExp(
    r'(^|[\s(«"])(повіт|округ|громад\p{L}*|рада|митрополі\p{L}*|єпархі\p{L}*|архієпархі\p{L}*|фестиваль|подія|погром\p{L}*|'
    r'королівство|воєводство|провінці\p{L}*|регіон|county|council|diocese|eparchy|archeparchy|festival|'
    r'event|pogrom|kingdom|voivodeship|province|region)([\s,.)»"]|$)',
    caseSensitive: false,
    unicode: true,
  );

  /// Reads the query answer into places.
  static List<Poi> parse(String body) => parseCounted(body).$1;

  /// The places, and how many rows were sent (the limit applies to those).
  static (List<Poi>, int) parseCounted(String body) {
    try {
      final json = jsonDecode(body);
      final results = json is Map ? json['results'] : null;
      final rows = results is Map ? results['bindings'] : null;
      if (rows is! List) return (const [], 0);
      final out = <Poi>[];
      final seen = <String>{};
      for (final raw in rows) {
        try {
          final row = raw as Map<String, dynamic>;
          String? v(String k) {
            final cell = row[k];
            return cell is Map ? cell['value'] as String? : null;
          }

          final qid = (v('item') ?? '').split('/').last;
          final label = (v('itemLabel') ?? '').trim();
          final description = (v('itemDescription') ?? '').trim();
          final kinds = (v('classes') ?? '').split(' ').where((k) => k.isNotEmpty);
          if (!RegExp(r'^Q\d+$').hasMatch(qid) || !seen.add(qid)) continue;
          if (label.isEmpty || RegExp(r'^Q\d+$').hasMatch(label)) continue; // no name in any language asked
          if (kinds.any(notPlaceKinds.contains)) continue;
          if (_notPlaceWords.hasMatch(label) || _notPlaceWords.hasMatch(description)) continue;
          if (!AlternativePlacesService.isPlace(label, description)) continue;
          final point = RegExp(r'Point\(\s*(-?[\d.]+)\s+(-?[\d.]+)\s*\)').firstMatch(v('coord') ?? '');
          if (point == null) continue;
          out.add(Poi(
            id: 'wiki_$qid',
            name: AlternativePlacesService.cleanTitle(label),
            latitude: double.parse(point.group(2)!),
            longitude: double.parse(point.group(1)!),
            triggerRadius: 50,
            shortDescription: description,
            facts: const [],
            narrationText: '',
            sources: [PoiSource(title: 'Wikidata', url: 'https://www.wikidata.org/wiki/$qid')],
            confidence: 'wikidata',
            wikidataId: qid,
          ));
        } catch (_) {} // one odd row must not lose the others
      }
      return (out, rows.length);
    } catch (_) {
      return (const [], 0);
    }
  }
}
