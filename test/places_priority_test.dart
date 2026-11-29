import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:geolocator/geolocator.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:notmiss/l10n/app_lang.dart';
import 'package:notmiss/models/destination.dart';
import 'package:notmiss/models/enriched_poi.dart';
import 'package:notmiss/models/poi.dart';
import 'package:notmiss/services/ai_service.dart';
import 'package:notmiss/services/alternative_places_service.dart';
import 'package:notmiss/services/analytics_service.dart';
import 'package:notmiss/services/audio_player_service.dart';
import 'package:notmiss/services/location_service.dart';
import 'package:notmiss/services/navigation_service.dart';
import 'package:notmiss/services/overpass_service.dart';
import 'package:notmiss/services/photon_places_source.dart';
import 'package:notmiss/services/poi_cache_service.dart';
import 'package:notmiss/services/poi_category_service.dart';
import 'package:notmiss/services/research_queue.dart';
import 'package:notmiss/services/research_service.dart';
import 'package:notmiss/services/tts_service.dart';
import 'package:notmiss/services/wikidata_places_source.dart';
import 'package:notmiss/services/wikidata_service.dart';
import 'package:notmiss/services/wikipedia_service.dart';
import 'package:notmiss/ui/walk_controller.dart';

const _lat = 49.8419;
const _lng = 24.0315;

// ── What each source sends ────────────────────────────────────────────────────

String _overpass(List<(int, String)> places) => jsonEncode({
      'elements': [
        for (final (id, name) in places)
          {
            'type': 'node',
            'id': id,
            'lat': _lat + id * 0.0001,
            'lon': _lng,
            'tags': {'name': name, 'historic': 'memorial'},
          }
      ],
    });

Map<String, dynamic> _feature(String type, int id, String? name,
        {String key = 'historic', String value = 'memorial', double dLat = 0, List<double>? extent}) =>
    {
      'type': 'Feature',
      'properties': {
        'osm_type': type,
        'osm_id': id,
        'osm_key': key,
        'osm_value': value,
        if (name != null) 'name': name,
        if (extent != null) 'extent': extent,
      },
      'geometry': {
        'type': 'Point',
        'coordinates': [_lng, _lat + dLat],
      },
    };

String _photon(List<Map<String, dynamic>> features) => jsonEncode({'type': 'FeatureCollection', 'features': features});

Map<String, dynamic> _row(String qid, String label, {String desc = '', String classes = 'Q41176', double dLat = 0}) => {
      'item': {'type': 'uri', 'value': 'http://www.wikidata.org/entity/$qid'},
      'itemLabel': {'type': 'literal', 'value': label},
      if (desc.isNotEmpty) 'itemDescription': {'type': 'literal', 'value': desc},
      'coord': {'type': 'literal', 'value': 'Point($_lng ${_lat + dLat})'},
      'classes': {'type': 'literal', 'value': classes},
    };

String _wikidata(List<Map<String, dynamic>> rows) => jsonEncode({
      'head': {'vars': ['item', 'itemLabel', 'itemDescription', 'coord', 'dist', 'classes']},
      'results': {'bindings': rows},
    });

String _wikipedia(List<(int, String, String)> pages) => jsonEncode({
      'query': {
        'pages': [
          for (final (id, title, wd) in pages)
            {
              'pageid': id,
              'title': title,
              'coordinates': [
                {'lat': _lat, 'lon': _lng}
              ],
              'pageprops': {'wikibase_item': wd},
            }
        ],
      },
    });

http.Response _ok(String body) =>
    http.Response.bytes(utf8.encode(body), 200, headers: {'content-type': 'application/json; charset=utf-8'});

/// Which source a request goes to.
String _sourceOf(Uri u) {
  if (u.host == 'photon.komoot.io') return 'photon';
  if (u.host == 'query.wikidata.org') return 'wikidata';
  if (u.host.endsWith('wikipedia.org')) return 'wikipedia';
  return 'overpass';
}

/// A network where each source answers as told (null: it is down), counting the requests.
class _Net {
  _Net({this.overpass, this.photon, this.wikidata, this.wikipedia});
  Future<http.Response> Function()? overpass, photon, wikidata, wikipedia;
  final asked = <String, int>{};
  final requests = <Uri>[];

  MockClient get client => MockClient((r) async {
        final s = _sourceOf(r.url);
        asked[s] = (asked[s] ?? 0) + 1;
        requests.add(r.url);
        final answer = switch (s) {
          'photon' => photon,
          'wikidata' => wikidata,
          'wikipedia' => wikipedia,
          _ => overpass,
        };
        if (answer == null) throw SocketException('$s down');
        return answer();
      });

  int n(String s) => asked[s] ?? 0;
}

final _osmPlaces = _overpass([(1, 'Пам\'ятник 1'), (2, 'Пам\'ятник 2'), (3, 'Пам\'ятник 3'), (4, 'Пам\'ятник 4')]);
final _photonPlaces = _photon([
  for (var i = 11; i <= 13; i++) _feature('N', i, 'Фото-місце $i', dLat: i * 0.0001),
]);
final _wikidataPlaces = _wikidata([
  _row('Q101', 'Кам\'яниця Толочківська', dLat: 0.0001),
  _row('Q102', 'Фонтан «Нептун»', classes: 'Q179700', dLat: 0.0002),
  _row('Q103', 'Кам\'яниця Гепнерівська', dLat: 0.0003),
]);
final _wikipediaPlaces =
    _wikipedia([(1, 'Львівська ратуша', 'Q201'), (2, 'Площа Ринок (Львів)', 'Q202'), (3, 'Галерея', 'Q203')]);

Future<http.Response> Function() _answer(String body) => () async => _ok(body);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;
  late DateTime clock;

  setUp(() {
    dir = Directory.systemTemp.createTempSync('notmiss_priority');
    clock = DateTime(2026, 11, 26, 12);
    L.lang = AppLang.uk;
  });
  tearDown(() => dir.deleteSync(recursive: true));

  OverpassService service({Duration delay = const Duration(hours: 1), Duration step = const Duration(hours: 1)}) =>
      OverpassService(
        staggerDelay: Duration.zero,
        requestTimeout: const Duration(seconds: 3),
        alternativeDelay: delay,
        alternativeStep: step,
        cacheDirectory: () async => dir.path,
        now: () => clock,
        alternativeLanguages: () => ['uk'],
      );

  Future<List<Poi>> load(OverpassService s, _Net net, {bool force = false}) =>
      http.runWithClient(() => s.loadPois(_lat, _lng, force: force), () => net.client);

  group('sources in order of priority', () {
    test('Overpass answers: nobody else is asked', () async {
      final net = _Net(overpass: _answer(_osmPlaces), photon: _answer(_photonPlaces));
      final s = service(delay: Duration.zero, step: Duration.zero);
      final pois = await load(s, net);
      expect(pois, hasLength(4));
      expect(s.currentSource, 'overpass');
      expect(net.n('photon') + net.n('wikidata') + net.n('wikipedia'), 0);
    });

    test('Overpass down: Photon (the same OpenStreetMap data) comes next, the rest are not asked', () async {
      final net = _Net(photon: _answer(_photonPlaces), wikidata: _answer(_wikidataPlaces), wikipedia: _answer(_wikipediaPlaces));
      final s = service();
      final pois = await load(s, net);
      expect(pois.map((p) => p.id), ['osm_node_11', 'osm_node_12', 'osm_node_13']);
      expect(pois.first.confidence, 'osm');
      expect(s.currentSource, 'photon');
      expect(s.usedAlternative, isTrue);
      expect(net.n('photon'), PhotonPlacesSource.groups.length);
      expect(net.n('wikidata') + net.n('wikipedia'), 0);
    });

    test('Overpass and Photon down: Wikidata, and Wikipedia is not asked', () async {
      final net = _Net(wikidata: _answer(_wikidataPlaces), wikipedia: _answer(_wikipediaPlaces));
      final s = service();
      final pois = await load(s, net);
      expect(pois.map((p) => p.name), contains('Фонтан «Нептун»'));
      expect(s.currentSource, 'wikidata');
      expect(net.n('wikipedia'), 0);
    });

    test('only Wikipedia answers: the places come from Wikipedia', () async {
      final net = _Net(wikipedia: _answer(_wikipediaPlaces));
      final s = service();
      expect(await load(s, net), hasLength(3));
      expect(s.currentSource, 'wikipedia');
      expect(s.lastLoadFailed, isFalse);
    });

    test('nothing answers and nothing is saved: a failure to retry, not an empty area', () async {
      final s = service();
      expect(await load(s, _Net()), isEmpty);
      expect(s.lastLoadFailed, isTrue);
    });

    test('Overpass finding nothing here: the other sources are still asked', () async {
      final net = _Net(overpass: _answer(_overpass([])), photon: _answer(_photonPlaces));
      final s = service();
      expect(await load(s, net), hasLength(3));
      expect(s.currentSource, 'photon');
    });

    test('nobody finding anything is an empty area, not a failure', () async {
      final net = _Net(
          overpass: _answer(_overpass([])),
          photon: _answer(_photon([])),
          wikidata: _answer(_wikidata([])),
          wikipedia: _answer(_wikipedia([])));
      final s = service();
      expect(await load(s, net), isEmpty);
      expect(s.lastLoadFailed, isFalse);
    });

    test('a slow Overpass: Photon after the delay, then Overpass\'s late answer replaces it', () async {
      final net = _Net(
        overpass: () async {
          await Future<void>.delayed(const Duration(milliseconds: 300));
          return _ok(_osmPlaces);
        },
        photon: _answer(_photonPlaces),
      );
      final s = service(delay: const Duration(milliseconds: 30));
      final upgrade = s.upgrades.first;
      final watch = Stopwatch()..start();
      final pois = await load(s, net);
      expect(watch.elapsed, lessThan(const Duration(milliseconds: 250)), reason: 'did not wait for Overpass');
      expect(pois.first.id, 'osm_node_11');

      final better = await upgrade.timeout(const Duration(seconds: 2));
      expect(better.tier, 0);
      expect(better.pois, hasLength(4));
      expect(better.radiusM, OverpassService.quickRadiusM);
      expect(s.currentSource, 'overpass');
      expect(s.lastUpdate!.pois, hasLength(4));

      // And it is what the disk keeps.
      await Future<void>.delayed(const Duration(milliseconds: 50));
      final restarted = service();
      expect((await load(restarted, _Net())).first.id, 'osm_node_1');
    });

    test('the next source starts after its delay even while the ones before still wait', () async {
      final hang = Completer<http.Response>();
      final net = _Net(overpass: () => hang.future, photon: () => hang.future, wikidata: _answer(_wikidataPlaces));
      final s = service(delay: const Duration(milliseconds: 20), step: const Duration(milliseconds: 20));
      final pois = await load(s, net).timeout(const Duration(seconds: 2));
      expect(s.currentSource, 'wikidata');
      expect(pois, isNotEmpty);
    });
  });

  group('back to OpenStreetMap as soon as it works', () {
    test('after a fallback, Overpass is asked again after the gap, not before', () async {
      final s = service();
      await load(s, _Net(photon: _answer(_photonPlaces)));
      expect(s.shouldReload(_lat, _lng), isFalse);
      clock = clock.add(const Duration(seconds: 29));
      expect(s.shouldReload(_lat, _lng), isFalse);
      clock = clock.add(const Duration(seconds: 1));
      expect(s.shouldReload(_lat, _lng), isTrue);
    });

    test('the retry asks only better sources, and Overpass\'s list replaces the fallback\'s', () async {
      final s = service();
      await load(s, _Net(wikipedia: _answer(_wikipediaPlaces)));
      expect(s.currentSource, 'wikipedia');

      clock = clock.add(const Duration(seconds: 30));
      final net = _Net(overpass: _answer(_osmPlaces), wikipedia: _answer(_wikipediaPlaces));
      final pois = await load(s, net);
      expect(pois, hasLength(4));
      expect(s.currentSource, 'overpass');
      expect(s.lastUpdate!.radiusM, OverpassService.searchRadiusM, reason: 'the retry is the full search');
      expect(net.n('wikipedia'), 0);
      expect(s.needsUpgrade, isFalse);
      expect(s.shouldReload(_lat, _lng), isFalse);
    });

    test('a retry never makes it worse: from Photon, only Overpass is asked', () async {
      final s = service(delay: Duration.zero, step: Duration.zero);
      await load(s, _Net(photon: _answer(_photonPlaces)));
      clock = clock.add(const Duration(seconds: 30));
      final net = _Net(photon: _answer(_photonPlaces), wikidata: _answer(_wikidataPlaces), wikipedia: _answer(_wikipediaPlaces));
      final pois = await load(s, net);
      expect(pois.first.id, 'osm_node_11', reason: 'the Photon places stay');
      expect(net.n('overpass'), greaterThan(0));
      expect(net.n('photon') + net.n('wikidata') + net.n('wikipedia'), 0);
      expect(s.currentSource, 'photon');
      expect(s.lastLoadFailed, isFalse);
    });

    test('each failed retry waits twice as long, up to four minutes', () async {
      final s = service();
      await load(s, _Net(photon: _answer(_photonPlaces)));
      final gaps = <int>[];
      for (var i = 0; i < 5; i++) {
        var waited = 0;
        while (!s.shouldReload(_lat, _lng)) {
          clock = clock.add(const Duration(seconds: 1));
          waited++;
        }
        gaps.add(waited);
        await load(s, _Net()); // still down
      }
      expect(gaps, [30, 60, 120, 240, 240]);
    });

    test('an old OpenStreetMap list beats a fresh one from a fallback', () async {
      await load(service(), _Net(overpass: _answer(_osmPlaces)));
      clock = clock.add(const Duration(days: 3));
      final s = service();
      final pois = await load(s, _Net(photon: _answer(_photonPlaces)));
      expect(pois.first.id, 'osm_node_1');
      expect(s.servedFromOldCache, isTrue);
      expect(s.currentSource, 'overpass');
      expect(s.needsUpgrade, isTrue, reason: 'a fresh Overpass list is still looked for');
    });

    test('a fallback\'s list never overwrites a saved OpenStreetMap list of the same place', () async {
      await load(service(), _Net(overpass: _answer(_osmPlaces)));
      // "Refresh" while Overpass is down: Photon's places are shown…
      final s = service();
      expect((await load(s, _Net(photon: _answer(_photonPlaces)), force: true)).first.id, 'osm_node_11');
      // …but the disk keeps OpenStreetMap's.
      final restarted = service();
      expect((await load(restarted, _Net())).first.id, 'osm_node_1');
    });

    test('a saved quick search is shown at once and the full search really goes to the network', () async {
      await load(service(), _Net(overpass: _answer(_osmPlaces))); // the quick search, saved
      final s = service();
      final offline = _Net();
      expect(await load(s, offline), hasLength(4));
      expect(offline.requests, isEmpty, reason: 'fresh enough: shown without waiting');
      expect(s.shouldReload(_lat, _lng), isTrue);

      final net = _Net(overpass: _answer(_overpass([for (var i = 1; i <= 6; i++) (i, 'Місце $i')])));
      expect(await load(s, net), hasLength(6), reason: 'not the saved quick list again');
      expect(net.n('overpass'), greaterThan(0));
      expect(s.needsUpgrade, isFalse);
    });

    test('Wikipedia places saved by 1.1.7 are known as such: OpenStreetMap is looked for', () async {
      File('${dir.path}/osm_poi_cache.json').writeAsStringSync(jsonEncode({
        'version': 2,
        'areas': [
          {
            'center_lat': _lat,
            'center_lng': _lng,
            'timestamp': clock.toIso8601String(),
            'partial': true,
            'pois': [
              for (var i = 1; i <= 3; i++)
                {'id': 'wiki_Q$i', 'name': 'Місце $i', 'latitude': _lat, 'longitude': _lng, 'confidence': 'wikipedia'}
            ],
          }
        ],
      }));
      final s = service();
      expect(await load(s, _Net()), hasLength(3));
      expect(s.currentSource, 'wikipedia');
      expect(s.shouldReload(_lat, _lng), isTrue);
    });
  });

  group('reading Photon', () {
    test('node, way and relation become OpenStreetMap places with the same ids as from Overpass', () {
      final pois = PhotonPlacesSource.parse(_photon([
        _feature('N', 1, 'Пам\'ятник'),
        _feature('W', 2, 'Парк', key: 'leisure', value: 'park', extent: [24.020, 49.850, 24.040, 49.830]),
        _feature('R', 3, 'Собор', key: 'amenity', value: 'place_of_worship'),
        _feature('N', 4, null), // no name
        _feature('R', 5, 'Львів', key: 'place', value: 'city'),
        _feature('W', 6, 'Площа Ринок', key: 'place', value: 'square'),
      ]));
      expect(pois.map((p) => p.id), ['osm_node_1', 'osm_way_2', 'osm_relation_3', 'osm_way_6']);
      final park = pois[1];
      expect(park.triggerRadius, greaterThan(OverpassService.defaultTriggerRadiusM), reason: 'a big park is reached early');
      expect(park.osmTags, {'leisure': 'park', 'name': 'Парк'});
      expect(park.sources.single.url, 'https://www.openstreetmap.org/way/2');
      expect(pois.first.shortDescription, 'historic: memorial');
      expect(PhotonPlacesSource.parse('garbage'), isEmpty);
    });

    test('asks each group of kinds around the point, in the user\'s language where Photon has it', () async {
      final net = _Net(photon: _answer(_photonPlaces));
      final r = await http.runWithClient(
          () => PhotonPlacesSource().search(_lat, _lng, languages: ['uk', 'en']), () => net.client);
      expect(net.requests, hasLength(PhotonPlacesSource.groups.length));
      for (final u in net.requests) {
        expect(u.path, '/reverse');
        expect(u.queryParameters['lat'], '$_lat');
        expect(u.queryParameters['lon'], '$_lng');
        expect(u.queryParameters['radius'], '1.0');
        expect(u.queryParameters['lang'], 'default', reason: 'local names, as OpenStreetMap gives them');
      }
      expect(net.requests.expand((u) => u.queryParametersAll['osm_tag']!), containsAll(['historic', 'amenity:fountain']));
      expect(r.pois, hasLength(3), reason: 'the same objects from several groups are kept once');
      expect(r.radiusM, 1000);

      final en = _Net(photon: _answer(_photonPlaces));
      await http.runWithClient(() => PhotonPlacesSource().search(_lat, _lng, languages: ['en']), () => en.client);
      expect(en.requests.first.queryParameters['lang'], 'default',
          reason: 'local names in English too: the research finds places by them');
    });

    test('a group cut at the limit covers only as far as its farthest place; a failed group, nothing', () async {
      final full = _photon([for (var i = 1; i <= PhotonPlacesSource.limit; i++) _feature('N', i, 'М $i', dLat: i * 0.00005)]);
      final r = await http.runWithClient(
          () => PhotonPlacesSource().search(_lat, _lng, languages: ['uk']), () => _Net(photon: _answer(full)).client);
      expect(r.radiusM, closeTo(PhotonPlacesSource.limit * 0.00005 * 111320, 30));

      var call = 0;
      final oneDown = _Net(photon: () async {
        if (call++ == 0) throw const SocketException('down');
        return _ok(_photonPlaces);
      });
      final r2 = await http.runWithClient(
          () => PhotonPlacesSource().search(_lat, _lng, languages: ['uk']), () => oneDown.client);
      expect(r2.pois, isNotEmpty);
      expect(r2.radiusM, 0, reason: 'a kind of places is missing: nothing may be replaced by this list');

      expect(
          () => http.runWithClient(() => PhotonPlacesSource().search(_lat, _lng, languages: ['uk']), () => _Net().client),
          throwsA(isA<http.ClientException>()));
    });
  });

  group('reading Wikidata', () {
    test('keeps buildings and monuments, leaves out events, administrations, towns and nameless items', () {
      final pois = WikidataPlacesSource.parse(_wikidata([
        _row('Q1', 'Кам\'яниця Толочківська'),
        _row('Q2', 'битва за Львів (1939)', classes: 'Q178561'),
        _row('Q3', 'Облога Львова 1655', classes: ''),
        _row('Q4', 'Львівська митрополія УГКЦ', classes: 'Q999999'),
        _row('Q5', 'Львів', desc: 'місто на заході України', classes: 'Q1549591'),
        _row('Q6', 'Q6'),
        _row('Q7', 'Свято музики', desc: 'музичний фестиваль', classes: 'Q999998'),
        _row('Q8', 'Фонтан «Нептун»', desc: 'statue in Lviv', classes: 'Q179700', dLat: 0.001),
        // Only its kind (a music festival) tells that it is not a place.
        _row('Q9', 'Флюгери Львова', desc: 'міжнародний етно-джазовий фест', classes: 'Q868557 Q11483816'),
      ]));
      expect(pois.map((p) => p.id), ['wiki_Q1', 'wiki_Q8']);
      final f = pois.last;
      expect(f.latitude, closeTo(_lat + 0.001, 1e-9), reason: 'WKT is "Point(longitude latitude)"');
      expect(f.longitude, _lng);
      expect(f.wikidataId, 'Q8');
      expect(f.confidence, 'wikidata');
      expect(f.sources.single.url, 'https://www.wikidata.org/wiki/Q8');
      expect(WikidataPlacesSource.parse('{}'), isEmpty);
    });

    test('the query is around the point (longitude first) in the user\'s languages', () async {
      final net = _Net(wikidata: _answer(_wikidataPlaces));
      final r = await http.runWithClient(
          () => WikidataPlacesSource().search(_lat, _lng, languages: ['uk', 'en']), () => net.client);
      final q = net.requests.single.queryParameters['query']!;
      expect(q, contains('Point($_lng $_lat)'));
      expect(q, contains('wikibase:radius "1.0"'));
      expect(q, contains('"uk,en,mul"'));
      expect(r.pois, hasLength(3));
      expect(r.radiusM, 1000);

      final down = _Net(wikidata: () async => http.Response('busy', 503));
      expect(() => http.runWithClient(() => WikidataPlacesSource().search(_lat, _lng, languages: ['uk']), () => down.client),
          throwsA(isA<http.ClientException>()));
    });
  });

  group('Wikipedia fixes', () {
    test('coordinates are asked for every page, not only the first ten', () async {
      final net = _Net(wikipedia: _answer(_wikipediaPlaces));
      await http.runWithClient(() => AlternativePlacesService().fetch(_lat, _lng, languages: ['uk']), () => net.client);
      expect(net.requests.single.queryParameters['colimit'], 'max');
      expect(net.requests.single.queryParameters['ggslimit'], '100');
    });

    test('events with Ukrainian titles are recognised without a year in brackets', () {
      expect(AlternativePlacesService.isPlace('Облога Львова 1655', ''), isFalse);
      expect(AlternativePlacesService.isPlace('Битва за Київ', ''), isFalse);
      expect(AlternativePlacesService.isPlace('Історичний музей', ''), isTrue);
      expect(AlternativePlacesService.isPlace('Бійниці замку', ''), isTrue);
    });
  });

  group('a place first seen through Photon, then through Overpass', () {
    ResearchService research(PoiCacheService cache) => ResearchService(
          categoryService: PoiCategoryService(),
          cacheService: cache,
          queue: ResearchQueue(),
          wikidataService: WikidataService(),
          wikipediaService: WikipediaService(),
          aiService: _Ai(),
        );
    const fromOverpass = Poi(
        id: 'osm_relation_254623', name: 'Національний музей імені Андрея Шептицького', latitude: _lat,
        longitude: _lng, triggerRadius: 40, shortDescription: '', facts: [], narrationText: '', sources: [],
        confidence: 'osm', wikidataId: 'Q1352405',
        osmTags: {'tourism': 'museum', 'name': 'Національний музей імені Андрея Шептицького', 'wikidata': 'Q1352405',
            'wikipedia': 'uk:Національний музей у Львові'});

    test('found nothing with Photon\'s bare record: researched again with Overpass\'s tags', () async {
      final cache = PoiCacheService();
      await cache.put(EnrichedPoi(
        poiId: fromOverpass.id, name: 'Lviv National Museum', category: 'museum', latitude: _lat, longitude: _lng,
        researchStatus: ResearchStatus.complete, osmTags: const {'tourism': 'museum', 'name': 'Lviv National Museum'},
        narrationText: '${EnrichedPoi.noVerifiedInfoPhraseUk}.', lastResearchedAt: DateTime.now(),
      ));
      research(cache).processDiscoveredPois([fromOverpass], queueIf: (_) => false);
      final e = cache.get(fromOverpass.id)!;
      expect(e.wikidataId, 'Q1352405');
      expect(e.osmTags['wikipedia'], 'uk:Національний музей у Львові');
      expect(e.name, fromOverpass.name, reason: 'the local name to look up');
      expect(e.researchStatus, ResearchStatus.notStarted);
      expect(cache.needsResearch(fromOverpass.id), isTrue);
    });

    test('a place with a verified story keeps it, and only gains the tags', () async {
      final cache = PoiCacheService();
      await cache.put(EnrichedPoi(
        poiId: fromOverpass.id, name: 'Львівський національний музей', category: 'museum', latitude: _lat,
        longitude: _lng, researchStatus: ResearchStatus.complete, osmTags: const {'tourism': 'museum'},
        narrationText: 'Музей заснував митрополит Андрей Шептицький у 1905 році.', lastResearchedAt: DateTime.now(),
      ));
      research(cache).processDiscoveredPois([fromOverpass], queueIf: (_) => false);
      final e = cache.get(fromOverpass.id)!;
      expect(e.researchStatus, ResearchStatus.complete);
      expect(e.name, 'Львівський національний музей');
      expect(e.wikidataId, 'Q1352405');
    });
  });

  group('the map follows the better source', () {
    Poi place(String id, String name, {String? wd, double dLat = 0, String confidence = 'osm'}) => Poi(
        id: id, name: name, latitude: _lat + dLat, longitude: _lng, triggerRadius: 40, shortDescription: '',
        facts: const [], narrationText: '', sources: const [], confidence: confidence, wikidataId: wd);

    // Wikipedia found three places: one OpenStreetMap also has (same Wikidata item), one it does
    // not, and one farther than the quick search reaches.
    final w1 = place('wiki_Q1', 'Ратуша', wd: 'Q1', confidence: 'wikipedia');
    final w2 = place('wiki_Q2', 'Кам\'яниця', wd: 'Q2', dLat: 0.0005, confidence: 'wikipedia');
    final w3 = place('wiki_Q3', 'Далекий костел', wd: 'Q3', dLat: 0.006, confidence: 'wikipedia'); // ~670 m
    final o1 = place('osm_way_1', 'Львівська ратуша', wd: 'Q1');
    final o2 = place('osm_node_2', 'Фонтан Нептун', dLat: 0.0002);
    final o3 = place('osm_way_3', 'Кам\'яниця Гепнерівська', wd: 'Q2', dLat: 0.0005);
    final fromWikipedia = PlacesUpdate(pois: [w1, w2, w3], tier: 3, lat: _lat, lng: _lng, radiusM: 1000);
    final fromOverpass =
        PlacesUpdate(pois: [o1, o2, o3], tier: 0, lat: _lat, lng: _lng, radiusM: OverpassService.quickRadiusM);

    Set<String> ids(WalkController c) => c.allPois.map((p) => p.id).toSet();

    test('Overpass\'s places replace the fallback\'s within its radius; those beyond stay', () async {
      final places = _Places(fromWikipedia);
      final c = await _walking(places);
      expect(ids(c), {'wiki_Q1', 'wiki_Q2', 'wiki_Q3'});
      places.better.add(fromOverpass);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(ids(c), {'osm_way_1', 'osm_node_2', 'osm_way_3', 'wiki_Q3'});
      expect(c.osmLoaded, isTrue);
      c.dispose();
    });

    test('a place in use stays, and its twin from the better source is not added', () async {
      final places = _Places(fromWikipedia);
      final c = await _walking(places);
      await c.startNavigation(w2); // walking to it right now
      places.better.add(fromOverpass);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(ids(c), {'osm_way_1', 'osm_node_2', 'wiki_Q2', 'wiki_Q3'});
      expect(c.navTarget!.id, 'wiki_Q2');
      c.dispose();
    });

    test('a list from a worse source never removes places of a better one', () async {
      final places = _Places(PlacesUpdate(pois: [o1, o2], tier: 0, lat: _lat, lng: _lng, radiusM: 1000));
      final c = await _walking(places);
      places.better.add(fromWikipedia); // whatever comes, a lower source only adds
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(ids(c), {'osm_way_1', 'osm_node_2', 'wiki_Q2', 'wiki_Q3'}, reason: 'Ратуша once: the same Wikidata item');
      c.dispose();
    });

    test('after the walk is stopped, a late list changes nothing', () async {
      final places = _Places(fromWikipedia);
      final c = await _walking(places);
      c.stopWalk();
      final before = ids(c);
      places.better.add(fromOverpass);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(ids(c), before);
      c.dispose();
    });
  });
}

// ── A walk with a places service the test drives ─────────────────────────────

Position _at(double lat, double lng) => Position(
    latitude: lat, longitude: lng, timestamp: DateTime(2026, 1, 1), accuracy: 5,
    altitude: 0, altitudeAccuracy: 0, heading: 0, headingAccuracy: 0, speed: 1, speedAccuracy: 0);

class _Places extends OverpassService {
  _Places(this.first);
  final PlacesUpdate first;
  final better = StreamController<PlacesUpdate>.broadcast();
  @override
  Stream<PlacesUpdate> get upgrades => better.stream;
  @override
  bool shouldReload(double lat, double lng) => false;
  @override
  Future<List<Poi>> loadPois(double lat, double lng, {bool force = false}) async {
    lastLoadFailed = false;
    lastUpdate = first;
    return first.pois;
  }
}

class _Loc extends LocationService {
  final StreamController<Position> ctrl = StreamController<Position>.broadcast();
  @override
  Stream<Position> get positionStream => ctrl.stream;
  @override
  Position? get lastPosition => null;
  @override
  Future<Position?> lastKnownPosition() async => _at(_lat, _lng);
  @override
  Future<bool> requestPermission() async => true;
  @override
  void start() {}
  @override
  void stop() {}
  @override
  void dispose() {}
}

class _Ai extends AiService {
  _Ai() : super(apiKey: 'x');
}

class _Tts extends TtsService {
  _Tts() : super(apiKey: 'x');
}

class _Audio extends AudioPlayerService {
  @override
  Future<void> prepareSession() async {}
  @override
  Future<void> play(String source) async {}
  @override
  Future<void> stop() async {}
}

class _Router extends NavigationService {
  @override
  Future<WalkRoute?> fetchRoute(GeoPoint from, GeoPoint to) async => null;
}

Future<WalkController> _walking(OverpassService places) async {
  final analytics = AnalyticsService(
      apiKey: 'k', client: MockClient((_) async => http.Response('{}', 200)), flushEvery: const Duration(hours: 1), platform: 'iOS')
    ..configure(distinctId: 'anon', enabled: true);
  final c = WalkController(
    destination: const Destination(
        id: 'l', name: 'Львів', centerLatitude: 49.84, centerLongitude: 24.03, defaultZoom: 16, pois: []),
    apiKey: '',
    locationService: _Loc(),
    overpassService: places,
    ttsService: _Tts(),
    audioService: _Audio(),
    navigation: _Router(),
    analytics: analytics,
    researchService: ResearchService(
      categoryService: PoiCategoryService(),
      cacheService: PoiCacheService(),
      queue: ResearchQueue(),
      wikidataService: WikidataService(),
      wikipediaService: WikipediaService(),
      aiService: _Ai(),
    ),
  );
  await c.startWalk();
  await c.debugOnPosition(_at(_lat, _lng));
  for (var i = 0; i < 20 && !c.osmLoaded; i++) {
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
  return c;
}
