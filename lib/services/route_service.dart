import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:latlong2/latlong.dart';

import '../models/place.dart';

/// Rejects delayed GPS events so an older fix cannot move the rider backwards.
bool isNewerUsableNavigationFix(
  DateTime timestamp,
  double accuracy, {
  DateTime? previousTimestamp,
  DateTime? now,
  Duration maxAge = const Duration(seconds: 15),
  double maxAccuracy = 100,
}) {
  if (previousTimestamp != null && !timestamp.isAfter(previousTimestamp)) {
    return false;
  }
  return isUsableNavigationFix(
    timestamp,
    accuracy,
    now: now,
    maxAge: maxAge,
    maxAccuracy: maxAccuracy,
  );
}

/// Shared GPS quality gate for navigation progress and automatic rerouting.
bool isUsableNavigationFix(
  DateTime timestamp,
  double accuracy, {
  DateTime? now,
  Duration maxAge = const Duration(seconds: 8),
  double maxAccuracy = 55,
}) {
  final age = (now ?? DateTime.now()).difference(timestamp);
  return !age.isNegative &&
      age <= maxAge &&
      accuracy.isFinite &&
      accuracy > 0 &&
      accuracy <= maxAccuracy;
}

class RouteInstruction {
  const RouteInstruction({
    required this.pointIndex,
    required this.command,
    required this.exitNumber,
    required this.distanceToNextMeters,
    required this.angleDegrees,
  });

  /// Index of the instruction location in the route's GeoJSON coordinate list.
  final int pointIndex;
  final int command;
  final int exitNumber;
  final double distanceToNextMeters;
  final int angleDegrees;

  /// Select a useful spoken-warning stage based on current cycling speed.
  /// Faster riders receive the first warning earlier; at low speed the
  /// distance thresholds stay shorter to avoid announcing turns too soon.
  static int guidanceStageForDistance(double meters, double speedKmh) {
    if (!meters.isFinite || meters < 0) return 0;
    final speed = speedKmh.isFinite ? speedKmh.clamp(0.0, 60.0) : 0.0;
    final thresholds = speed >= 20
        ? const [600.0, 250.0, 65.0, 20.0]
        : speed >= 10
            ? const [400.0, 160.0, 45.0, 15.0]
            : const [300.0, 120.0, 35.0, 12.0];

    if (meters <= thresholds[3]) return 4;
    if (meters <= thresholds[2]) return 3;
    if (meters <= thresholds[1]) return 2;
    if (meters <= thresholds[0]) return 1;
    return 0;
  }

  String get label {
    switch (command) {
      case 1:
        return 'Ga rechtdoor';
      case 2:
        return 'Sla linksaf';
      case 3:
        return 'Houd licht links aan';
      case 4:
        return 'Sla scherp linksaf';
      case 5:
        return 'Sla rechtsaf';
      case 6:
        return 'Houd licht rechts aan';
      case 7:
        return 'Sla scherp rechtsaf';
      case 8:
        return 'Houd links aan';
      case 9:
        return 'Houd rechts aan';
      case 10:
      case 11:
      case 15:
        return 'Keer om';
      case 13:
      case 14:
        return exitNumber > 0
            ? 'Neem de ${exitNumber}e afslag op de rotonde'
            : 'Neem de volgende afslag op de rotonde';
      case 16:
        return 'Blijf links';
      case 17:
        return 'Neem de linker afslag';
      case 18:
        return 'Neem de rechter afslag';
      default:
        return 'Volg de fietsroute';
    }
  }

  String get spokenText {
    switch (command) {
      case 1:
        return 'Ga rechtdoor';
      case 2:
        return 'Sla linksaf';
      case 3:
        return 'Houd licht links aan';
      case 4:
        return 'Sla scherp linksaf';
      case 5:
        return 'Sla rechtsaf';
      case 6:
        return 'Houd licht rechts aan';
      case 7:
        return 'Sla scherp rechtsaf';
      case 8:
        return 'Houd links aan';
      case 9:
        return 'Houd rechts aan';
      case 10:
      case 11:
      case 15:
        return 'Keer om';
      case 13:
      case 14:
        return exitNumber > 0
            ? 'Neem op de rotonde de ${exitNumber}e afslag'
            : 'Neem op de rotonde de volgende afslag';
      case 16:
        return 'Blijf links';
      case 17:
        return 'Neem de linker afslag';
      case 18:
        return 'Neem de rechter afslag';
      default:
        return 'Volg de fietsroute';
    }
  }

  static List<RouteInstruction> parseAll(
    dynamic rawInstructions, {
    int? maxPointIndex,
  }) {
    if (rawInstructions is! List) return const [];

    final parsed = <RouteInstruction>[];
    for (final raw in rawInstructions) {
      if (raw is! List || raw.length < 5) continue;

      // Preserve the provider's positional fields. Filtering non-numeric
      // values would shift later fields left and could turn malformed data
      // into a different, but apparently valid, manoeuvre.
      final values = raw.take(5).toList();
      if (values.any((value) => value is! num || !value.isFinite)) {
        continue;
      }

      final pointValue = values[0] as num;
      final commandValue = values[1] as num;
      final exitValue = values[2] as num;
      final distanceValue = values[3] as num;
      final angleValue = values[4] as num;
      // These fields are discrete provider codes/indexes, not measurements.
      // Reject fractional values instead of silently rounding them.
      if (pointValue % 1 != 0 ||
          commandValue % 1 != 0 ||
          exitValue % 1 != 0 ||
          angleValue % 1 != 0 ||
          exitValue < 0 ||
          exitValue > 20 ||
          angleValue < -360 ||
          angleValue > 360 ||
          distanceValue < 0) {
        continue;
      }

      final pointIndex = pointValue.toInt();
      final command = commandValue.toInt();
      if (pointIndex < 0 ||
          (maxPointIndex != null && pointIndex > maxPointIndex) ||
          command < 1 ||
          command > 18) {
        continue;
      }

      parsed.add(
        RouteInstruction(
          pointIndex: pointIndex,
          command: command,
          exitNumber: exitValue.toInt(),
          distanceToNextMeters: distanceValue.toDouble(),
          angleDegrees: angleValue.toInt(),
        ),
      );
    }
    parsed.sort((a, b) => a.pointIndex.compareTo(b.pointIndex));
    return List.unmodifiable(parsed);
  }
}

class BikeRoute {
  const BikeRoute({
    required this.points,
    required this.distanceMeters,
    required this.estimatedDuration,
    this.instructions = const [],
  });

  final List<LatLng> points;
  final double distanceMeters;
  final Duration estimatedDuration;
  final List<RouteInstruction> instructions;
}

class RouteService {
  static const String _userAgent =
      'FietsRadar/0.1.0 (https://github.com/hamjordy/FietsRadar)';
  static const int _maxProviderDurationSeconds = 7 * 24 * 60 * 60;

  /// Uses provider ETA only when it is finite and within a plausible bound.
  /// Malformed values fall back to a conservative 15 km/h estimate.
  static Duration estimateRouteDuration({
    required double totalMeters,
    required double? providerSeconds,
  }) {
    if (providerSeconds != null &&
        providerSeconds.isFinite &&
        providerSeconds > 0 &&
        providerSeconds <= _maxProviderDurationSeconds) {
      return Duration(seconds: providerSeconds.round());
    }

    if (!totalMeters.isFinite || totalMeters <= 0) {
      return Duration.zero;
    }
    final fallbackMinutes = (totalMeters / 1000 / 15 * 60).ceil();
    return Duration(minutes: fallbackMinutes);
  }

  /// Scales the original route ETA to the remaining distance without
  /// allowing stale or out-of-range progress to create negative/oversized ETAs.
  static Duration estimateRemainingRouteDuration({
    required double totalMeters,
    required double remainingMeters,
    required Duration totalDuration,
  }) {
    if (totalMeters <= 0 ||
        !totalMeters.isFinite ||
        !remainingMeters.isFinite ||
        totalDuration.isNegative) {
      return Duration.zero;
    }
    final ratio = (remainingMeters / totalMeters).clamp(0.0, 1.0);
    return Duration(
      seconds: (totalDuration.inSeconds * ratio).round(),
    );
  }

  DateTime? _lastGeocodeRequest;

  Future<List<Place>> searchPlaces(String query) async {
    final trimmedQuery = query.trim();
    if (trimmedQuery.length < 3) {
      return const [];
    }

    // Public Nominatim servers ask clients to stay at or below one request per second.
    final previous = _lastGeocodeRequest;
    if (previous != null) {
      final elapsed = DateTime.now().difference(previous);
      if (elapsed < const Duration(seconds: 1)) {
        await Future<void>.delayed(const Duration(seconds: 1) - elapsed);
      }
    }
    _lastGeocodeRequest = DateTime.now();

    final uri = Uri.https(
      'nominatim.openstreetmap.org',
      '/search',
      {
        'q': trimmedQuery,
        'format': 'jsonv2',
        'limit': '5',
        'countrycodes': 'nl',
        'accept-language': 'nl',
      },
    );

    final response = await http.get(
      uri,
      headers: {
        'User-Agent': _userAgent,
        'Accept': 'application/json',
      },
    ).timeout(const Duration(seconds: 15));

    if (response.statusCode != 200) {
      throw Exception('Locaties zoeken is tijdelijk niet beschikbaar.');
    }

    final decoded = jsonDecode(response.body) as List<dynamic>;
    return decoded
        .whereType<Map<String, dynamic>>()
        .map(Place.fromNominatim)
        .toList();
  }

  /// Converts provider GeoJSON coordinates into validated route points.
  /// Rejects the whole route if any coordinate is malformed or outside the
  /// geographic range; silently skipping points could create false shortcuts.
  static List<LatLng> parseRoutePoints(dynamic coordinates) {
    if (coordinates is! List || coordinates.length < 2) {
      throw Exception('De gevonden fietsroute bevat geen geldige routepunten.');
    }

    final points = <LatLng>[];
    for (final coordinate in coordinates) {
      if (coordinate is! List ||
          coordinate.length < 2 ||
          coordinate[0] is! num ||
          coordinate[1] is! num) {
        throw Exception('De routeprovider gaf ongeldige coördinaten terug.');
      }

      final longitude = (coordinate[0] as num).toDouble();
      final latitude = (coordinate[1] as num).toDouble();
      if (!longitude.isFinite ||
          !latitude.isFinite ||
          longitude < -180 ||
          longitude > 180 ||
          latitude < -90 ||
          latitude > 90) {
        throw Exception('De routeprovider gaf ongeldige coördinaten terug.');
      }
      points.add(LatLng(latitude, longitude));
    }

    if (points.length < 2) {
      throw Exception('De gevonden fietsroute bevat te weinig routepunten.');
    }
    return List.unmodifiable(points);
  }

  Future<BikeRoute> getBikeRoute({
    required LatLng start,
    required LatLng destination,
    String profile = 'trekking',
  }) async {
    final uri = Uri.https(
      'brouter.de',
      '/brouter',
      {
        'lonlats':
            '${start.longitude},${start.latitude}|${destination.longitude},${destination.latitude}',
        'profile': profile,
        'alternativeidx': '0',
        'format': 'geojson',
        'timode': '1',
        'trackname': 'FietsRadar',
      },
    );

    final response = await http.get(
      uri,
      headers: {
        'User-Agent': _userAgent,
        'Accept': 'application/geo+json, application/json',
      },
    ).timeout(const Duration(seconds: 30));

    if (response.statusCode != 200) {
      throw Exception(
        'De fietsroute kon niet worden berekend. Probeer het over een moment opnieuw.',
      );
    }

    final decoded = jsonDecode(response.body);
    final Map<String, dynamic> feature;

    if (decoded is Map<String, dynamic> &&
        decoded['type'] == 'FeatureCollection') {
      final features = decoded['features'] as List<dynamic>? ?? const [];
      final routeFeatures = features.whereType<Map<String, dynamic>>().where(
        (item) {
          final geometry = item['geometry'];
          return geometry is Map<String, dynamic> &&
              geometry['type'] == 'LineString';
        },
      );
      if (routeFeatures.isEmpty) {
        throw Exception('Er is geen fietsroute gevonden voor deze bestemming.');
      }
      feature = routeFeatures.first;
    } else if (decoded is Map<String, dynamic> &&
        decoded['type'] == 'Feature') {
      feature = decoded;
    } else {
      throw Exception('De routeprovider gaf een onbekend antwoord terug.');
    }

    final geometry = feature['geometry'] as Map<String, dynamic>?;
    final points = parseRoutePoints(geometry?['coordinates']);

    const distance = Distance();
    var totalMeters = 0.0;
    for (var index = 1; index < points.length; index++) {
      totalMeters += distance.as(
        LengthUnit.Meter,
        points[index - 1],
        points[index],
      );
    }

    final properties = feature['properties'] is Map<String, dynamic>
        ? feature['properties'] as Map<String, dynamic>
        : const <String, dynamic>{};
    final rawSeconds = double.tryParse(
      properties['total-time']?.toString() ?? '',
    );
    final estimatedDuration = estimateRouteDuration(
      totalMeters: totalMeters,
      providerSeconds: rawSeconds,
    );
    // Voice hints refer to indexes in the route geometry. Reject
    // provider hints outside that geometry so guidance never points at a
    // nonexistent route coordinate.
    final instructions = RouteInstruction.parseAll(
      properties['voicehints'],
      maxPointIndex: points.length - 1,
    );

    return BikeRoute(
      points: List.unmodifiable(points),
      distanceMeters: totalMeters,
      estimatedDuration: estimatedDuration,
      instructions: instructions,
    );
  }
}
