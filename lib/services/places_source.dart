import 'package:geolocator/geolocator.dart';

import '../models/poi.dart';

/// What one search found: the places, and how far around the point the list is complete.
/// A source that stops at its result limit covers less than the radius it was asked for.
class SourceResult {
  final List<Poi> pois;
  final double radiusM;
  const SourceResult(this.pois, this.radiusM);
}

/// A way to find places around a point when OpenStreetMap's Overpass servers do not answer.
/// Sources are asked in the order of their priority (see [OverpassService]).
abstract class PlacesSource {
  /// Short name for logs and analytics ("photon", "wikidata", "wikipedia").
  String get name;

  /// Places around [lat], [lng]; names in the first of [languages] where the source has them.
  /// Throws when the source cannot be reached; an empty result means nothing was found.
  Future<SourceResult> search(double lat, double lng, {required List<String> languages});
}

/// How far a list reaches: the whole [radiusM], unless the source cut it at its limit — then only
/// as far as the farthest place it returned (the nearest ones come first).
double coveredRadius(List<Poi> pois, double lat, double lng, double radiusM, {required bool hitLimit}) {
  if (!hitLimit) return radiusM;
  if (pois.isEmpty) return 0;
  var far = 0.0;
  for (final p in pois) {
    final d = Geolocator.distanceBetween(lat, lng, p.latitude, p.longitude);
    if (d > far) far = d;
  }
  return far < radiusM ? far : radiusM;
}
