import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:geolocator/geolocator.dart';
import 'package:latlong2/latlong.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../app.dart';
import '../models/place.dart';
import '../models/road_report.dart';
import '../services/location_service.dart';
import '../services/route_service.dart';
import '../services/report_storage_service.dart';
import '../services/shared_report_service.dart';
import '../services/ride_history_service.dart';
import '../services/speech_service.dart';
import '../utils/formatters.dart';

class HomeScreen extends StatefulWidget {
  const HomeScreen({super.key});

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> {
  static const LatLng _netherlandsCenter = LatLng(52.0907, 5.1214);

  final MapController _mapController = MapController();
  final TextEditingController _searchController = TextEditingController();
  final LocationService _locationService = LocationService();
  final RouteService _routeService = RouteService();
  final SpeechService _speechService = SpeechService();
  final ReportStorageService _reportStorageService = ReportStorageService();
  final SharedReportService _sharedReportService = SharedReportService();
  final RideHistoryService _rideHistoryService = RideHistoryService();
  final SharedPreferencesAsync _preferences = SharedPreferencesAsync();
  final ValueNotifier<int> _navigationUiTick = ValueNotifier<int>(0);

  static const String _favoritePlacesKey = 'fietsradar.favorite_places.v1';
  static const String _recentPlacesKey = 'fietsradar.recent_places.v1';
  List<Place> _favoritePlaces = [];
  List<Place> _recentPlaces = [];
  List<RideRecord> _rideHistory = [];
  DateTime? _rideStartedAt;
  DateTime? _ridePausedAt;
  Duration _ridePausedDuration = Duration.zero;
  bool _ridePaused = false;
  Position? _lastRidePosition;
  double _recordedRideMeters = 0;
  double _lastPersistedRideMeters = 0;
  double _rideMaxSpeedKmh = 0;

  static const String _routeProfileKey = 'fietsradar.route_profile.v1';
  String _routeProfile = 'trekking';
  static const Map<String, String> _routeProfiles = {
    'trekking': 'Gebalanceerd',
    'fastbike': 'Vlot doorfietsen',
    'safety': 'Veiligere route',
  };

  Future<void>? _reportsLoadFuture;
  StreamSubscription<List<RoadReport>>? _sharedReportsSubscription;
  Timer? _reportExpiryTimer;
  Timer? _sharedReconnectTimer;
  List<RoadReport> _sharedReports = [];
  bool _sharingConnecting = false;
  bool _sharingActive = false;
  String? _sharingError;

  StreamSubscription<Position>? _positionSubscription;
  Timer? _positionReconnectTimer;
  int _positionTrackingGeneration = 0;
  Position? _position;
  List<Place> _suggestions = [];
  List<RoadReport> _reports = [];
  ReportType? _selectedReportFilter;
  int _selectedReportStatusFilter = 0; // 0 = all, 1 = active, 2 = resolved
  int _selectedReportSort = 0; // 0 = newest first, 1 = oldest first
  ReportType? _selectedMapReportFilter;
  BikeRoute? _route;
  Place? _destination;

  bool _locationLoading = true;
  bool _searchLoading = false;
  bool _routeLoading = false;
  bool _navigating = false;
  bool _offRoute = false;
  int _selectedTab = 0;
  String? _locationError;
  String? _searchError;
  int _instructionCursor = 0;
  int _furthestRouteIndex = 0;
  int _lastAnnouncedGuidanceStage = 0;
  int _offRouteUpdates = 0;
  bool _rerouting = false;
  bool _backgroundTrackingActive = false;
  bool _arrivalAnnounced = false;
  int _navigationSessionGeneration = 0;
  int _routeRequestGeneration = 0;
  bool _startingNavigation = false;
  bool _voiceGuidanceEnabled = true;
  bool _nearbySafetyAlertsEnabled = true;
  bool _showReportDistances = true;
  static const String _showReportDistancesKey = 'fietsradar.show_report_distances.v1';
  static const String _voiceGuidanceKey = 'fietsradar.voice_guidance.v1';
  static const String _nearbySafetyAlertsKey = 'fietsradar.nearby_safety_alerts.v1';
  final Set<String> _announcedNearbyReportIds = <String>{};
  DateTime? _lastRerouteAttempt;

  LatLng get _currentLocation => _position == null
      ? _netherlandsCenter
      : LatLng(_position!.latitude, _position!.longitude);

  Duration get _activeRideDuration {
    final startedAt = _rideStartedAt;
    if (startedAt == null) return Duration.zero;
    final pausedNow = _ridePausedAt == null
        ? Duration.zero
        : DateTime.now().difference(_ridePausedAt!);
    final elapsed = DateTime.now().difference(startedAt) -
        _ridePausedDuration -
        pausedNow;
    return elapsed.isNegative ? Duration.zero : elapsed;
  }

  double get _averageRideSpeedKmh {
    final hours = _activeRideDuration.inSeconds / 3600;
    return hours <= 0 ? 0 : (_recordedRideMeters / 1000) / hours;
  }

  double _averageSpeedForRide(RideRecord ride) {
    if (ride.durationSeconds <= 0) return 0;
    return (ride.distanceMeters / 1000) / (ride.durationSeconds / 3600);
  }

  String get _historyAverageSpeedLabel {
    final totalSeconds = _rideHistory.fold<int>(
      0,
      (total, ride) => total + ride.durationSeconds,
    );
    if (totalSeconds <= 0) return '—';
    final totalMeters = _rideHistory.fold<double>(
      0,
      (total, ride) => total + ride.distanceMeters,
    );
    return '${((totalMeters / 1000) / (totalSeconds / 3600)).toStringAsFixed(1).replaceAll('.', ',')} km/u';
  }

  double get _speedKmh {
    final position = _position;
    if (position == null) return 0.0;

    // Never display an old GPS speed as if it were live. Ignore fixes with
    // poor horizontal or speed accuracy, which commonly cause speed jumps.
    final age = DateTime.now().difference(position.timestamp);
    if (age.isNegative || age > const Duration(seconds: 5)) return 0.0;
    if (!position.accuracy.isFinite || position.accuracy > 30) return 0.0;
    if (!position.speedAccuracy.isFinite || position.speedAccuracy > 3.0) {
      return 0.0;
    }

    final speed = position.speed;
    if (!speed.isFinite || speed < 0.45) return 0.0;
    return (speed * 3.6).clamp(0.0, 99.0).toDouble();
  }

  double? _lastMapHeading;
  bool _mapReady = false;
  bool _followMode = true;

  double get _navigationZoom {
    final speed = _speedKmh;
    if (speed >= 30) return 16.8;
    if (speed >= 20) return 17.2;
    if (speed >= 10) return 17.7;
    return 18.2;
  }

  void _followRider({double? zoom}) {
    final position = _position;
    if (!mounted || !_mapReady || position == null || !_followMode) return;

    // Ignore stale or very inaccurate GPS fixes for camera movement. This
    // prevents the map from jumping to a bad position while the GPS recovers.
    final fixAge = DateTime.now().difference(position.timestamp);
    if (fixAge.isNegative ||
        fixAge > const Duration(seconds: 8) ||
        !position.accuracy.isFinite ||
        position.accuracy > 50) {
      return;
    }

    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_mapReady || !_navigating || _ridePaused || !_followMode) return;

      // GPS updates can arrive faster than FlutterMap can apply camera moves.
      // Read the newest accepted fix here so queued callbacks never pull the
      // camera back toward an older position.
      final latestPosition = _position;
      if (latestPosition == null) return;
      final latestFixAge = DateTime.now().difference(latestPosition.timestamp);
      if (latestFixAge.isNegative ||
          latestFixAge > const Duration(seconds: 8) ||
          !latestPosition.accuracy.isFinite ||
          latestPosition.accuracy > 50) {
        return;
      }

      // Resolve zoom from the newest GPS speed when the queued camera
      // update actually runs. A speed change between scheduling and this
      // frame must not apply an outdated zoom level.
      final targetZoom = zoom ?? _navigationZoom;
      final riderLocation = LatLng(
        latestPosition.latitude,
        latestPosition.longitude,
      );

      // Keep the rider a little below the screen center so more of the road
      // ahead remains visible. The offset grows gently with cycling speed.
      // When heading is unreliable or the cyclist is nearly stationary, keep
      // the camera centered directly on the rider instead.
      var target = riderLocation;
      final heading = latestPosition.heading;
      final canLookAhead = _speedKmh >= 5 &&
          heading.isFinite &&
          heading >= 0 &&
          heading <= 360 &&
          latestPosition.headingAccuracy.isFinite &&
          latestPosition.headingAccuracy <= 35;
      if (canLookAhead) {
        final lookAheadMeters = _speedKmh >= 25
            ? 38.0
            : _speedKmh >= 15
                ? 28.0
                : 18.0;
        final headingRadians = heading * math.pi / 180;
        final latitudeRadians = riderLocation.latitude * math.pi / 180;
        final northOffset = math.cos(headingRadians) * lookAheadMeters;
        final eastOffset = math.sin(headingRadians) * lookAheadMeters;
        // Put the camera center behind the rider; with heading-up rotation
        // this places the rider lower on screen and opens up the road ahead.
        target = LatLng(
          riderLocation.latitude -
              northOffset / 111320,
          riderLocation.longitude -
              eastOffset / (111320 * math.cos(latitudeRadians)),
        );
      }

      // Avoid tiny GPS-noise corrections that make the map visibly tremble.
      // Ease normal GPS updates toward the rider instead of snapping on every fix.
      final camera = _mapController.camera;
      final distanceToTarget = const Distance().as(
        LengthUnit.Meter,
        camera.center,
        target,
      );
      final zoomDelta = targetZoom - camera.zoom;
      if (distanceToTarget < 2.5 && zoomDelta.abs() < 0.1) return;

      // Catch up immediately after a large GPS displacement; use a softer
      // correction for ordinary movement so the map feels stable while riding.
      final centerFactor = distanceToTarget > 80
          ? 1.0
          : distanceToTarget > 20
              ? 0.8
              : 0.55;
      final smoothedCenter = LatLng(
        camera.center.latitude +
            (target.latitude - camera.center.latitude) * centerFactor,
        camera.center.longitude +
            (target.longitude - camera.center.longitude) * centerFactor,
      );
      // Let speed-adaptive zoom settle promptly. The previous 0.14-step per
      // GPS update could take many seconds to reach the intended scale.
      final smoothedZoom = camera.zoom + zoomDelta.clamp(-0.5, 0.5) * 0.75;

      _mapController.move(smoothedCenter, smoothedZoom);
    });
  }

  @override
  void initState() {
    super.initState();
    _reportsLoadFuture = _loadReports();
    unawaited(_loadSavedPlaces());
    unawaited(_loadRideHistory());
    unawaited(_loadRouteProfile());
    unawaited(_loadAppPreferences());
    unawaited(_connectSharedReports());
    _reportExpiryTimer = Timer.periodic(
      const Duration(minutes: 1),
      (_) => _removeExpiredSharedReports(),
    );
    _initializeLocation();
  }

  @override
  void dispose() {
    // Invalidate any asynchronous stream setup that is still awaiting cancel.
    _positionTrackingGeneration++;
    _positionSubscription?.cancel();
    _positionReconnectTimer?.cancel();
    _sharedReportsSubscription?.cancel();
    _sharedReconnectTimer?.cancel();
    _reportExpiryTimer?.cancel();
    _searchController.dispose();
    _navigationUiTick.dispose();
    unawaited(_speechService.dispose());
    super.dispose();
  }

  Future<void> _initializeLocation() async {
    try {
      final position = await _locationService.determinePosition();
      if (!mounted) return;
      setState(() {
        _position = position;
        _locationLoading = false;
        _locationError = null;
      });
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _mapReady && !_navigating) {
          _mapController.move(_currentLocation, 15);
        }
      });
      await _startPositionTracking();
      await _loadRouteProfile();
      await _restoreActiveRideSession();
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _locationLoading = false;
        _locationError = error.toString().replaceFirst('Exception: ', '');
      });

      // A one-shot GPS fix can time out while the continuous location stream
      // is still able to acquire a position. Keep listening so the map can
      // recover automatically instead of requiring an app restart.
      unawaited(_startPositionTracking());
    }
  }

  Future<void> _startPositionTracking({
    bool keepAliveInBackground = false,
  }) async {
    // Multiple lifecycle/reconnect events can request a stream switch at
    // nearly the same time. Only the newest request may install a listener.
    final generation = ++_positionTrackingGeneration;
    final previousSubscription = _positionSubscription;
    _positionSubscription = null;
    await previousSubscription?.cancel();
    if (!mounted || generation != _positionTrackingGeneration) return;

    final subscription = _locationService
        .watchPosition(keepAliveInBackground: keepAliveInBackground)
        .listen(
      _onPositionChanged,
      onError: (Object error) {
        if (!mounted || generation != _positionTrackingGeneration) return;
        setState(() {
          _locationError = keepAliveInBackground
              ? 'Achtergrond-GPS kon niet worden gestart.'
              : 'GPS-signaal tijdelijk niet beschikbaar.';
          if (keepAliveInBackground) {
            _backgroundTrackingActive = false;
            _navigating = false;
            _offRoute = false;
          }
        });

        if (keepAliveInBackground) {
          _showMessage(
            'Achtergrond-GPS kon niet starten. De navigatie is gestopt. '
            'Controleer je locatietoestemming en probeer opnieuw.',
          );
          unawaited(
            _announce(
              'De achtergrond GPS kon niet starten. De navigatie is gestopt.',
            ),
          );
          unawaited(_startPositionTracking());
        }
        _schedulePositionReconnect();
      },
      onDone: () {
        if (generation != _positionTrackingGeneration) return;
        _schedulePositionReconnect(
          keepAliveInBackground: keepAliveInBackground,
        );
      },
    );
    if (!mounted || generation != _positionTrackingGeneration) {
      await subscription.cancel();
      return;
    }
    _positionSubscription = subscription;

    setState(() {
      _backgroundTrackingActive = keepAliveInBackground &&
          defaultTargetPlatform == TargetPlatform.android;
    });
  }

  void _schedulePositionReconnect({
    bool keepAliveInBackground = false,
  }) {
    if (!mounted || _positionReconnectTimer?.isActive == true) return;
    _positionReconnectTimer = Timer(const Duration(seconds: 5), () {
      if (!mounted) return;
      // Preserve the Android foreground service after a navigation stream
      // closes, so tracking continues when the screen is turned off.
      final resumeInBackground = keepAliveInBackground &&
          _navigating &&
          !_ridePaused;
      unawaited(
        _startPositionTracking(
          keepAliveInBackground: resumeInBackground,
        ),
      );
    });
  }

  void _onPositionChanged(Position position) {
    if (!mounted) return;

    // Location streams can occasionally deliver delayed, duplicated or poor
    // fixes. Keep the last accepted rider position instead of moving the map
    // backwards or replacing a good fix with unreliable coordinates.
    if (!position.latitude.isFinite ||
        !position.longitude.isFinite ||
        position.latitude < -90 ||
        position.latitude > 90 ||
        position.longitude < -180 ||
        position.longitude > 180 ||
        !isNewerUsableNavigationFix(
          position.timestamp,
          position.accuracy,
          previousTimestamp: _position?.timestamp,
        )) {
      return;
    }
    _positionReconnectTimer?.cancel();
    _recordRidePosition(position);
    setState(() {
      _position = position;
      _locationLoading = false;
      _locationError = null;
    });

    if (_navigating && !_ridePaused && _route != null) {
      // Follow the cyclist closely and rotate the map so the riding direction
      // stays at the top, like a dedicated car/bicycle navigation device.
      // Re-center after the widget has applied this GPS update. Doing this
      // post-frame avoids sending camera commands while FlutterMap is being
      // rebuilt (for example immediately after switching back to the map tab).
      _followRider();
      final heading = position.heading;
      final headingIsReliable = heading.isFinite &&
          heading >= 0 &&
          heading <= 360 &&
          position.headingAccuracy.isFinite &&
          position.headingAccuracy <= 35;
      final previousHeading = _lastMapHeading;
      final headingDelta = previousHeading == null
          ? double.infinity
          : ((heading - previousHeading + 540) % 360) - 180;
      if (_speedKmh >= 5 && headingIsReliable && headingDelta.abs() >= 4) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!mounted || !_mapReady || !_navigating || _ridePaused || !_followMode) return;

          // Use the newest heading when this queued frame runs. A delayed
          // callback must not rotate the map back to an older GPS direction.
          final latestPosition = _position;
          if (latestPosition == null ||
              !latestPosition.heading.isFinite ||
              latestPosition.heading < 0 ||
              latestPosition.heading > 360 ||
              !latestPosition.headingAccuracy.isFinite ||
              latestPosition.headingAccuracy > 35 ||
              _speedKmh < 5) {
            return;
          }

          // Turn toward the latest riding direction using the shortest
          // angular path. Limiting each correction prevents abrupt compass
          // changes from making the map spin while the cyclist is moving.
          final currentRotation = _mapController.camera.rotation;
          final targetRotation = -latestPosition.heading;
          final rotationDelta =
              ((targetRotation - currentRotation + 540) % 360) - 180;
          final rotationStep = rotationDelta.clamp(-12.0, 12.0);
          if (rotationStep.abs() >= 0.5) {
            _mapController.rotate(currentRotation + rotationStep);
          }
        });
        _lastMapHeading = heading;
      }
      _checkRouteProgress();
      // Keep an already-open route instruction sheet synchronized with GPS.
      _navigationUiTick.value++;
    }
  }

  Future<void> _searchPlaces(String value) async {
    if (value.trim().length < 3) {
      setState(() {
        _suggestions = [];
        _searchError = null;
      });
      return;
    }

    setState(() {
      _searchLoading = true;
      _searchError = null;
    });

    try {
      final places = await _routeService.searchPlaces(value);
      if (!mounted) return;
      setState(() {
        _suggestions = places;
        _searchLoading = false;
        if (places.isEmpty) {
          _searchError = 'Geen Nederlandse locaties gevonden.';
        }
      });
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _searchLoading = false;
        _searchError = error.toString().replaceFirst('Exception: ', '');
        _suggestions = [];
      });
    }
  }

  Future<void> _loadAppPreferences() async {
    try {
      final voice = await _preferences.getBool(_voiceGuidanceKey);
      final alerts = await _preferences.getBool(_nearbySafetyAlertsKey);
      final distances = await _preferences.getBool(_showReportDistancesKey);
      if (!mounted) return;
      setState(() {
        _voiceGuidanceEnabled = voice ?? true;
        _nearbySafetyAlertsEnabled = alerts ?? true;
        _showReportDistances = distances ?? true;
      });
    } catch (_) {
      // Defaults keep navigation and nearby safety alerts enabled.
    }
  }

  Future<void> _setVoiceGuidanceEnabled(bool enabled) async {
    setState(() => _voiceGuidanceEnabled = enabled);
    try {
      await _preferences.setBool(_voiceGuidanceKey, enabled);
    } catch (_) {
      if (!mounted) return;
      setState(() => _voiceGuidanceEnabled = !enabled);
      _showMessage('De spraakinstelling kon niet worden opgeslagen.');
    }
  }

  Future<void> _setNearbySafetyAlertsEnabled(bool enabled) async {
    setState(() => _nearbySafetyAlertsEnabled = enabled);
    if (!enabled) _announcedNearbyReportIds.clear();
    try {
      await _preferences.setBool(_nearbySafetyAlertsKey, enabled);
    } catch (_) {
      if (!mounted) return;
      setState(() => _nearbySafetyAlertsEnabled = !enabled);
      _showMessage('De veiligheidsinstelling kon niet worden opgeslagen.');
    }
  }

  Future<void> _setShowReportDistances(bool enabled) async {
    setState(() => _showReportDistances = enabled);
    try {
      await _preferences.setBool(_showReportDistancesKey, enabled);
    } catch (_) {
      if (!mounted) return;
      setState(() => _showReportDistances = !enabled);
      _showMessage('De kaartinstelling kon niet worden opgeslagen.');
    }
  }

  Future<void> _announce(String message) async {
    if (!_voiceGuidanceEnabled) return;
    await _speechService.announce(message);
  }

  Future<void> _loadRouteProfile() async {
    try {
      final saved = await _preferences.getString(_routeProfileKey);
      if (!mounted || saved == null || !_routeProfiles.containsKey(saved)) return;
      setState(() => _routeProfile = saved);
    } catch (_) {}
  }

  Future<void> _showRoutePreferences() async {
    final selected = await showModalBottomSheet<String>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (sheetContext) => StatefulBuilder(
        builder: (context, setSheetState) => SafeArea(
          child: Container(
            padding: const EdgeInsets.fromLTRB(20, 12, 20, 24),
            decoration: const BoxDecoration(
              color: Colors.white,
              borderRadius: BorderRadius.vertical(top: Radius.circular(26)),
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Center(child: Container(width: 38, height: 4, decoration: BoxDecoration(color: Colors.black12, borderRadius: BorderRadius.circular(4)))),
                const SizedBox(height: 18),
                const Text('Routevoorkeuren', style: TextStyle(fontSize: 22, fontWeight: FontWeight.w900, color: FietsRadarApp.forest)),
                const SizedBox(height: 5),
                const Text('Kies hoe FietsRadar jouw fietsroute berekent.', style: TextStyle(color: Colors.black54)),
                const SizedBox(height: 14),
                RadioGroup<String>(
                  groupValue: _routeProfile,
                  onChanged: (value) {
                    if (value == null) return;
                    Navigator.pop(sheetContext, value);
                  },
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: _routeProfiles.entries.map((entry) => RadioListTile<String>(
                      value: entry.key,
                      activeColor: FietsRadarApp.forest,
                      contentPadding: EdgeInsets.zero,
                      title: Text(entry.value, style: const TextStyle(fontWeight: FontWeight.w700)),
                      subtitle: Text(entry.key == 'trekking' ? 'Een goede balans tussen comfort en afstand.' : entry.key == 'fastbike' ? 'Gericht op vlot en efficiënt doorfietsen.' : 'Geeft meer prioriteit aan rustigere fietsroutes.'),
                    )).toList(),
                  ),
                ),
                const SizedBox(height: 8),
                SizedBox(width: double.infinity, child: OutlinedButton(onPressed: () => Navigator.pop(sheetContext), child: const Text('Sluiten'))),
              ],
            ),
          ),
        ),
      ),
    );
    if (selected == null || !_routeProfiles.containsKey(selected)) return;
    setState(() => _routeProfile = selected);
    try {
      await _preferences.setString(_routeProfileKey, selected);
    } catch (_) {
      _showMessage('Routevoorkeur kon niet worden opgeslagen.');
    }
    if (_destination != null && !_navigating) {
      final destination = _destination!;
      await _selectDestination(destination);
    } else {
      _showMessage('Routevoorkeur ingesteld op ${_routeProfiles[selected]}.');
    }
  }

  Future<void> _loadSavedPlaces() async {
    try {
      final favoritesRaw = await _preferences.getString(_favoritePlacesKey);
      final recentRaw = await _preferences.getString(_recentPlacesKey);
      List<Place> decode(String? raw) {
        if (raw == null || raw.isEmpty) return [];
        try {
          final decoded = jsonDecode(raw);
          if (decoded is! List) return [];
          return decoded
              .whereType<Map<String, dynamic>>()
              .map((item) => Place(
                    name: item['name'] as String,
                    displayName: item['displayName'] as String,
                    latitude: (item['latitude'] as num).toDouble(),
                    longitude: (item['longitude'] as num).toDouble(),
                  ))
              .toList();
        } catch (_) {
          return [];
        }
      }

      if (!mounted) return;
      setState(() {
        _favoritePlaces = decode(favoritesRaw);
        _recentPlaces = decode(recentRaw);
      });
    } catch (_) {
      // Saved destinations are optional; the map remains usable without them.
    }
  }

  Future<void> _savePlaces() async {
    Map<String, dynamic> encode(Place place) => {
          'name': place.name,
          'displayName': place.displayName,
          'latitude': place.latitude,
          'longitude': place.longitude,
        };
    await _preferences.setString(
      _favoritePlacesKey,
      jsonEncode(_favoritePlaces.map(encode).toList()),
    );
    await _preferences.setString(
      _recentPlacesKey,
      jsonEncode(_recentPlaces.map(encode).toList()),
    );
  }

  bool _isFavorite(Place place) => _favoritePlaces.any(
        (saved) =>
            saved.latitude == place.latitude &&
            saved.longitude == place.longitude,
      );

  Future<void> _toggleFavorite(Place place) async {
    setState(() {
      if (_isFavorite(place)) {
        _favoritePlaces.removeWhere((saved) =>
            saved.latitude == place.latitude &&
            saved.longitude == place.longitude);
      } else {
        _favoritePlaces.insert(0, place);
      }
    });
    try {
      await _savePlaces();
      _showMessage(_isFavorite(place)
          ? '${place.name} toegevoegd aan favorieten.'
          : '${place.name} verwijderd uit favorieten.');
    } catch (_) {
      _showMessage('Favorieten konden niet worden opgeslagen.');
    }
  }

  Future<void> _rememberRecentPlace(Place place) async {
    _recentPlaces.removeWhere((saved) =>
        saved.latitude == place.latitude &&
        saved.longitude == place.longitude);
    _recentPlaces.insert(0, place);
    if (_recentPlaces.length > 8) {
      _recentPlaces = _recentPlaces.take(8).toList();
    }
    try {
      await _savePlaces();
    } catch (_) {
      // Recent destinations are a convenience, not required for navigation.
    }
  }

  Widget _buildQuickDestinations() {
    if (_favoritePlaces.isEmpty && _recentPlaces.isEmpty) {
      return const SizedBox.shrink();
    }

    Widget destinationChips(List<Place> places, IconData icon) {
      return SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        child: Row(
          children: places
              .map((place) => Padding(
                    padding: const EdgeInsets.only(right: 7),
                    child: ActionChip(
                      avatar: Icon(icon, size: 16, color: FietsRadarApp.forest),
                      label: Text(
                        place.name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                      onPressed: () => _selectDestination(place),
                    ),
                  ))
              .toList(),
        ),
      );
    }

    return Container(
      width: double.infinity,
      margin: const EdgeInsets.only(top: 7),
      padding: const EdgeInsets.fromLTRB(12, 9, 12, 4),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(16),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: 0.08),
            blurRadius: 12,
          ),
        ],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          if (_favoritePlaces.isNotEmpty) ...[
            const Text('Favorieten',
                style: TextStyle(fontWeight: FontWeight.w800, fontSize: 12)),
            destinationChips(_favoritePlaces.take(8).toList(), Icons.star_rounded),
          ],
          if (_recentPlaces.isNotEmpty) ...[
            const Text('Recent',
                style: TextStyle(fontWeight: FontWeight.w800, fontSize: 12)),
            destinationChips(_recentPlaces.take(5).toList(), Icons.history_rounded),
          ],
        ],
      ),
    );
  }

  Future<void> _selectDestination(Place place) async {
    final requestGeneration = ++_routeRequestGeneration;
    FocusScope.of(context).unfocus();
    if (_navigating) {
      await _stopNavigation();
    }
    if (!mounted || requestGeneration != _routeRequestGeneration) return;
    if (_position == null) {
      await _initializeLocation();
    }
    if (!mounted || requestGeneration != _routeRequestGeneration) return;

    final position = _position;
    if (position == null) {
      _showMessage('Zet GPS aan om een fietsroute te berekenen.');
      return;
    }

    await _rememberRecentPlace(place);
    if (!mounted || requestGeneration != _routeRequestGeneration) return;

    setState(() {
      _destination = place;
      _suggestions = [];
      _searchController.text = place.name;
      _routeLoading = true;
      _route = null;
      _navigating = false;
    });

    try {
      final route = await _routeService.getBikeRoute(
        start: LatLng(position.latitude, position.longitude),
        destination: place.location,
        profile: _routeProfile,
      );
      if (!mounted || requestGeneration != _routeRequestGeneration) return;
      setState(() {
        _route = route;
        _routeLoading = false;
        _offRoute = false;
        _offRouteUpdates = 0;
        _instructionCursor = 0;
        _furthestRouteIndex = 0;
          _lastAnnouncedGuidanceStage = 0;
          _arrivalAnnounced = false;
      });
      _mapController.fitCamera(
        CameraFit.bounds(
          bounds: LatLngBounds.fromPoints(route.points),
          padding: const EdgeInsets.fromLTRB(44, 150, 44, 170),
        ),
      );
    } catch (error) {
      if (!mounted || requestGeneration != _routeRequestGeneration) return;
      setState(() {
        _routeLoading = false;
        _destination = null;
      });
      _showMessage(error.toString().replaceFirst('Exception: ', ''));
    }
  }

  void _recordRidePosition(Position position) {
    if (!_navigating || _ridePaused || _rideStartedAt == null || position.accuracy > 35) {
      return;
    }

    final measuredSpeed = position.speed * 3.6;
    if (measuredSpeed.isFinite && measuredSpeed >= 0) {
      _rideMaxSpeedKmh = math.max(_rideMaxSpeedKmh, measuredSpeed).toDouble();
    }
    final previous = _lastRidePosition;
    _lastRidePosition = position;
    if (previous == null || previous.accuracy > 35) return;

    final elapsedSeconds =
        position.timestamp.difference(previous.timestamp).inMilliseconds / 1000;
    if (elapsedSeconds <= 0 || elapsedSeconds > 20) return;

    const distance = Distance();
    final meters = distance.as(
      LengthUnit.Meter,
      LatLng(previous.latitude, previous.longitude),
      LatLng(position.latitude, position.longitude),
    );
    // Reject stationary GPS drift and implausible jumps between fixes.
    if (!meters.isFinite || meters < 2.5 || meters > 100) return;
    if (meters / elapsedSeconds > 15) return;

    _recordedRideMeters += meters;
    if (_recordedRideMeters - _lastPersistedRideMeters >= 25) {
      _lastPersistedRideMeters = _recordedRideMeters;
      unawaited(_persistActiveRideSession());
    }
  }

  Future<void> _persistActiveRideSession() async {
    final startedAt = _rideStartedAt;
    final destination = _destination;
    if (startedAt == null || destination == null || !_navigating) return;
    try {
      await _rideHistoryService.saveActiveSession(ActiveRideSession(
        startedAt: startedAt,
        destinationName: destination.name,
        destinationDisplayName: destination.displayName,
        destinationLatitude: destination.latitude,
        destinationLongitude: destination.longitude,
        pausedDurationMs: _ridePausedDuration.inMilliseconds,
        pausedAt: _ridePausedAt,
        isPaused: _ridePaused,
        distanceMeters: _recordedRideMeters,
        maxSpeedKmh: _rideMaxSpeedKmh,
        routeProfile: _routeProfile,
        savedAt: DateTime.now(),
      ));
    } catch (_) {
      // A storage failure must never interrupt live navigation.
    }
  }

  Future<void> _restoreActiveRideSession() async {
    final requestGeneration = _routeRequestGeneration;
    ActiveRideSession? session;
    try {
      session = await _rideHistoryService.loadActiveSession();
    } catch (_) {
      return;
    }
    if (!mounted || requestGeneration != _routeRequestGeneration || session == null) return;
    final restoredSession = session;

    final now = DateTime.now();
    if (restoredSession.savedAt.isAfter(now.add(const Duration(minutes: 5))) ||
        now.difference(restoredSession.savedAt) > const Duration(hours: 12) ||
        restoredSession.startedAt.isAfter(now.add(const Duration(minutes: 5)))) {
      await _rideHistoryService.clearActiveSession();
      return;
    }

    final position = _position;
    if (position == null) return;
    final profile = _routeProfiles.containsKey(restoredSession.routeProfile)
        ? restoredSession.routeProfile
        : 'trekking';
    final destination = Place(
      name: restoredSession.destinationName,
      displayName: restoredSession.destinationDisplayName,
      latitude: restoredSession.destinationLatitude,
      longitude: restoredSession.destinationLongitude,
    );

    try {
      final route = await _routeService.getBikeRoute(
        start: LatLng(position.latitude, position.longitude),
        destination: destination.location,
        profile: profile,
      );
      if (!mounted || requestGeneration != _routeRequestGeneration) return;
      setState(() {
        _destination = destination;
        _searchController.text = destination.name;
        _routeProfile = profile;
        _route = route;
        _rideStartedAt = restoredSession.startedAt;
        _ridePausedDuration = Duration(milliseconds: restoredSession.pausedDurationMs);
        _ridePausedAt = restoredSession.pausedAt;
        _ridePaused = restoredSession.isPaused;
        _recordedRideMeters = restoredSession.distanceMeters;
        _rideMaxSpeedKmh = restoredSession.maxSpeedKmh;
        _lastPersistedRideMeters = restoredSession.distanceMeters;
        _lastRidePosition = restoredSession.isPaused ? null : position;
        _navigating = true;
        _offRoute = false;
        _offRouteUpdates = 0;
        _instructionCursor = 0;
        _furthestRouteIndex = 0;
          _lastAnnouncedGuidanceStage = 0;
          _arrivalAnnounced = false;
      });
      await _startPositionTracking(keepAliveInBackground: true);
      if (!mounted) return;
      _showMessage(restoredSession.isPaused
          ? 'Je gepauzeerde fietstocht is hersteld.'
          : 'Je fietstocht is hersteld en de navigatie is hervat.');
      if (!restoredSession.isPaused) {
        await _announce('Je eerdere fietsnavigatie is hersteld.');
      }
    } catch (_) {
      // Keep the snapshot so the user can retry when routing is available.
      if (mounted) {
        _showMessage('Je actieve rit is gevonden, maar de route kon niet worden hersteld.');
      }
    }
  }

  Future<void> _loadRideHistory() async {
    try {
      final rides = await _rideHistoryService.loadRides();
      if (!mounted) return;
      setState(() => _rideHistory = rides);
    } catch (_) {
      // Navigation must remain available if local history cannot be read.
    }
  }

  Future<void> _saveCurrentRide() async {
    final startedAt = _rideStartedAt;
    if (startedAt == null) return;

    // Clear first so arrival + manual stop cannot save the same ride twice.
    _rideStartedAt = null;
    await _rideHistoryService.clearActiveSession();
    final now = DateTime.now();
    final pausedDuration = _ridePausedDuration +
        (_ridePausedAt == null ? Duration.zero : now.difference(_ridePausedAt!));
    final duration = now.difference(startedAt) - pausedDuration;
    final distanceMeters = _recordedRideMeters;
    final maxSpeedKmh = _rideMaxSpeedKmh;
    _ridePausedAt = null;
    _ridePausedDuration = Duration.zero;
    _ridePaused = false;
    _lastRidePosition = null;
    _recordedRideMeters = 0;
    _lastPersistedRideMeters = 0;
    _rideMaxSpeedKmh = 0;

    // Ignore accidental starts and GPS sessions without enough valid movement.
    if (duration.inSeconds < 20 || distanceMeters < 25) return;

    final ride = RideRecord(
      id: startedAt.microsecondsSinceEpoch.toString(),
      startedAt: startedAt,
      durationSeconds: duration.inSeconds,
      distanceMeters: distanceMeters,
      destination: _destination?.name ?? 'Fietstocht',
      maxSpeedKmh: maxSpeedKmh,
    );

    try {
      await _rideHistoryService.saveRide(ride);
      if (!mounted) return;
      await _loadRideHistory();
      if (mounted) _showMessage('Rit opgeslagen in je ritgeschiedenis.');
    } catch (_) {
      if (mounted) {
        _showMessage('Rit voltooid, maar opslaan in de ritgeschiedenis is mislukt.');
      }
    }
  }

  Future<void> _showRideHistory() async {
    await _loadRideHistory();
    if (!mounted) return;

    final totalMeters = _rideHistory.fold<double>(
      0,
      (total, ride) => total + ride.distanceMeters,
    );
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (sheetContext) => SafeArea(
        child: Container(
          height: MediaQuery.of(sheetContext).size.height * 0.72,
          padding: const EdgeInsets.fromLTRB(18, 18, 18, 12),
          decoration: const BoxDecoration(
            color: Colors.white,
            borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text(
                'Ritgeschiedenis',
                style: TextStyle(
                  color: FietsRadarApp.forest,
                  fontSize: 22,
                  fontWeight: FontWeight.w900,
                ),
              ),
              const SizedBox(height: 5),
              Text(
                '${_rideHistory.length} ritten · ${formatDistance(totalMeters)} totaal',
                style: const TextStyle(color: Colors.black54),
              ),
              const SizedBox(height: 12),
              Expanded(
                child: _rideHistory.isEmpty
                    ? const Center(
                        child: Text(
                          'Je opgeslagen fietstochten verschijnen hier nadat je een navigatierit hebt voltooid.',
                          textAlign: TextAlign.center,
                          style: TextStyle(color: Colors.black54, height: 1.4),
                        ),
                      )
                    : ListView.separated(
                        itemCount: _rideHistory.length,
                        separatorBuilder: (_, _) => const Divider(height: 1),
                        itemBuilder: (context, index) {
                          final ride = _rideHistory[index];
                          final date = ride.startedAt.toLocal();
                          return ListTile(
                            contentPadding: EdgeInsets.zero,
                            leading: const CircleAvatar(
                              backgroundColor: Color(0xFFEAF2E6),
                              child: Icon(
                                Icons.directions_bike_rounded,
                                color: FietsRadarApp.forest,
                              ),
                            ),
                            title: Text(
                              ride.destination,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(fontWeight: FontWeight.w800),
                            ),
                            subtitle: Text(
                              '${date.day.toString().padLeft(2, '0')}-${date.month.toString().padLeft(2, '0')}-${date.year} · ${formatClock(date)} · ${formatDuration(Duration(seconds: ride.durationSeconds))} · gem. ${_averageSpeedForRide(ride).toStringAsFixed(1).replaceAll('.', ',')} km/u',
                            ),
                            trailing: Column(
                              mainAxisSize: MainAxisSize.min,
                              crossAxisAlignment: CrossAxisAlignment.end,
                              mainAxisAlignment: MainAxisAlignment.center,
                              children: [
                                Text(
                                  formatDistance(ride.distanceMeters),
                                  style: const TextStyle(
                                    color: FietsRadarApp.forest,
                                    fontWeight: FontWeight.w900,
                                  ),
                                ),
                                Text(
                                  'Top ${ride.maxSpeedKmh.toStringAsFixed(1).replaceAll('.', ',')} km/u',
                                  style: const TextStyle(
                                    color: Colors.black54,
                                    fontSize: 10,
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                              ],
                            ),
                          );
                        },
                      ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Future<void> _startNavigation() async {
    if (_startingNavigation || _navigating || _route == null || _destination == null) {
      return;
    }
    _startingNavigation = true;
    try {
      // Android 13+ hides ordinary app notifications until the user grants
      // POST_NOTIFICATIONS. Ask while the app is visible, before starting the
      // location foreground service.
      final notificationsAllowed =
          await _locationService.requestNotificationPermission();
      if (!mounted) return;
      if (!notificationsAllowed &&
          defaultTargetPlatform == TargetPlatform.android) {
        _showMessage(
          'Meldingen zijn niet toegestaan. Navigatie kan starten, maar de '
          'blijvende melding is mogelijk niet zichtbaar. Zet meldingen aan '
          'voor FietsRadar in de Android-instellingen.',
        );
      }
      // The selected route may have changed while Android displayed permission UI.
      if (_route == null || _destination == null || _navigating) return;
      _navigationSessionGeneration++;
      _announcedNearbyReportIds.clear();
      _rideStartedAt = DateTime.now();
      _ridePausedAt = null;
      _ridePausedDuration = Duration.zero;
      _ridePaused = false;
      _lastRidePosition = _position;
      _recordedRideMeters = 0;
      _lastPersistedRideMeters = 0;
      _rideMaxSpeedKmh = 0;
      _lastMapHeading = null;
      setState(() {
        _followMode = true;
        _selectedTab = 0;
        _navigating = true;
        _offRoute = false;
        _offRouteUpdates = 0;
        _instructionCursor = 0;
        _furthestRouteIndex = 0;
        _lastAnnouncedGuidanceStage = 0;
        _arrivalAnnounced = false;
      });
      // Keep user-initiated navigation alive when the screen is off.
      await _startPositionTracking(keepAliveInBackground: true);
      if (!mounted || !_navigating) return;
      _followRider();
      if (_position != null &&
          _position!.heading.isFinite &&
          _position!.heading >= 0 &&
          _position!.heading <= 360 &&
          _position!.headingAccuracy.isFinite &&
          _position!.headingAccuracy <= 35 &&
          _position!.speed >= 1.4) {
        final heading = _position!.heading;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!mounted || !_mapReady || !_navigating || !_followMode) return;
          _mapController.rotate(-heading);
        });
        _lastMapHeading = heading;
      }
      await _persistActiveRideSession();
      if (!mounted || !_navigating) return;
      await _announce(
        'FietsRadar navigatie gestart. '
        'Je route is ${formatDistance(_route!.distanceMeters)}. '
        'Volg de route op de kaart en let op het verkeer.',
      );
    } catch (error) {
      if (mounted && !_navigating) {
        _showMessage('Navigatie starten is mislukt: ${error.toString()}');
      }
    } finally {
      _startingNavigation = false;
    }
  }

  Future<void> _pauseRide() async {
    if (!_navigating || _ridePaused || _rideStartedAt == null) return;
    setState(() {
      _ridePaused = true;
      _ridePausedAt = DateTime.now();
      _lastRidePosition = null;
    });
    await _persistActiveRideSession();
    await _speechService.stop();
    if (mounted) _showMessage('Rit gepauzeerd. Je afstand en ritduur lopen niet door.');
  }

  Future<void> _resumeRide() async {
    if (!_navigating || !_ridePaused || _rideStartedAt == null) return;
    final pausedAt = _ridePausedAt;
    setState(() {
      if (pausedAt != null) {
        _ridePausedDuration += DateTime.now().difference(pausedAt);
      }
      _ridePausedAt = null;
      _ridePaused = false;
      _lastRidePosition = _position;
    });
    await _persistActiveRideSession();
    await _announce('Je fietsnavigatie wordt hervat.');
  }

  Future<void> _stopNavigation() async {
    // Invalidate pending arrival work before saving. A new ride may start
    // while storage is busy, so this stop must not tear down that newer ride.
    final sessionGeneration = ++_navigationSessionGeneration;
    await _saveCurrentRide();
    if (!mounted || sessionGeneration != _navigationSessionGeneration) return;
    setState(() {
      _navigating = false;
      _offRoute = false;
      _backgroundTrackingActive = false;
      _offRouteUpdates = 0;
    });
    await _speechService.stop();
    if (!mounted || sessionGeneration != _navigationSessionGeneration) return;
    // Stopping navigation removes the ongoing foreground notification and
    // returns location updates to normal foreground-only tracking.
    await _startPositionTracking();
  }

  int _nearestRouteIndexNearProgress(BikeRoute route, LatLng current) {
    if (route.points.isEmpty) return 0;

    // Allow a small look-back for normal GPS drift, but keep the search
    // bounded ahead so nearby parallel sections cannot steal route progress.
    final start = math.max(0, _furthestRouteIndex - 8);
    final end = math.min(route.points.length - 1, _furthestRouteIndex + 200);
    const distance = Distance();
    var nearestIndex = start;
    var nearestDistance = double.infinity;

    for (var index = start; index <= end; index++) {
      final meters = distance.as(
        LengthUnit.Meter,
        current,
        route.points[index],
      );
      if (meters < nearestDistance) {
        nearestDistance = meters;
        nearestIndex = index;
      }
    }
    return nearestIndex;
  }

  int _nearestRouteIndex(BikeRoute route, LatLng current) {
    const distance = Distance();
    var nearestIndex = 0;
    var nearestDistance = double.infinity;

    for (var index = 0; index < route.points.length; index++) {
      final meters = distance.as(
        LengthUnit.Meter,
        current,
        route.points[index],
      );
      if (meters < nearestDistance) {
        nearestDistance = meters;
        nearestIndex = index;
      }
    }
    return nearestIndex;
  }

  double _distanceAlongRoute(BikeRoute route, int fromIndex, int toIndex) {
    if (route.points.length < 2 || toIndex <= fromIndex) return 0;
    const distance = Distance();
    final start = fromIndex.clamp(0, route.points.length - 1).toInt();
    final end = toIndex.clamp(0, route.points.length - 1).toInt();
    var meters = 0.0;

    for (var index = start + 1; index <= end; index++) {
      meters += distance.as(
        LengthUnit.Meter,
        route.points[index - 1],
        route.points[index],
      );
    }
    return meters;
  }

  RouteInstruction? get _nextInstruction {
    final route = _route;
    if (route == null || route.instructions.isEmpty) return null;
    final index = _navigating ? _instructionCursor : 0;
    if (index >= route.instructions.length) return null;
    return route.instructions[index];
  }

  double get _metersToNextInstruction {
    final route = _route;
    final position = _position;
    final instruction = _nextInstruction;
    if (route == null || position == null || instruction == null) return 0;

    // Use the same bounded route-progress search as live guidance. A global
    // nearest-point lookup can jump to a nearby parallel/loop section and make
    // the distance shown in the instruction panel disagree with spoken prompts.
    final current = LatLng(position.latitude, position.longitude);
    final hasFreshFix = isUsableNavigationFix(
      position.timestamp,
      position.accuracy,
    );
    // Keep the instruction distance stable while GPS is temporarily stale.
    // Using an old coordinate here could move the displayed turn distance
    // backwards even though the accepted route progress has not changed.
    final nearestIndex = _navigating
        ? (hasFreshFix
            ? _nearestRouteIndexNearProgress(route, current)
            : _furthestRouteIndex)
        : _nearestRouteIndex(route, current);
    final progressIndex = _navigating
        ? math.max(_furthestRouteIndex, nearestIndex)
        : nearestIndex;
    return _distanceAlongRoute(route, progressIndex, instruction.pointIndex);
  }

  void _checkRouteProgress() {
    final route = _route;
    final position = _position;
    if (route == null || position == null || route.points.isEmpty) return;

    // Ignore stale, future-dated or inaccurate GPS fixes. A stale point
    // must never trigger a false off-route warning or automatic reroute.
    if (!isUsableNavigationFix(position.timestamp, position.accuracy)) return;

    final current = LatLng(position.latitude, position.longitude);
    const distance = Distance();
    _checkNearbyReportAlerts(current, distance);
    // Search near the cyclist's current progress instead of across the
    // entire route. On loops, switchbacks or roads running alongside an
    // earlier section, a global nearest-point search can jump far ahead and
    // skip upcoming turn instructions.
    var nearestIndex = _nearestRouteIndexNearProgress(route, current);
    final nearestDistance = distance.as(
      LengthUnit.Meter,
      current,
      route.points[nearestIndex],
    );

    if (nearestDistance > 90) {
      _offRouteUpdates++;
      if (_offRouteUpdates >= 2 && !_offRoute) {
        setState(() => _offRoute = true);
      }

      final lastAttempt = _lastRerouteAttempt;
      final retryAllowed = lastAttempt == null ||
          DateTime.now().difference(lastAttempt) > const Duration(seconds: 20);
      if (_offRouteUpdates >= 2 && !_rerouting && retryAllowed) {
        unawaited(_recalculateRoute());
      }
      return;
    }

    _offRouteUpdates = 0;
    _furthestRouteIndex = math.max(_furthestRouteIndex, nearestIndex);
    nearestIndex = _furthestRouteIndex;
    if (_offRoute && !_rerouting) {
      setState(() => _offRoute = false);
    }

    // Retire a manoeuvre once the rider has travelled more than 15 m
    // beyond its route point. A fixed number of polyline points is unreliable:
    // point spacing varies between routing responses and can leave an old
    // instruction active long after the turn has been passed.
    while (_instructionCursor < route.instructions.length) {
      final instructionPoint =
          route.instructions[_instructionCursor].pointIndex;
      final passedMeters = _distanceAlongRoute(
        route,
        instructionPoint,
        nearestIndex,
      );
      if (passedMeters <= 15) break;
      _instructionCursor++;
      _lastAnnouncedGuidanceStage = 0;
    }

    final instruction = _nextInstruction;
    if (instruction != null) {
      final metersToTurn = _distanceAlongRoute(
        route,
        nearestIndex,
        instruction.pointIndex,
      );
      // Announce each manoeuvre in stages, without repeating a stage on
      // every GPS update. If a GPS fix jumps past a stage, announce only the
      // closest useful instruction rather than replaying missed warnings.
      final guidanceStage = RouteInstruction.guidanceStageForDistance(
        metersToTurn,
        _speedKmh,
      );
      if (guidanceStage > _lastAnnouncedGuidanceStage) {
        _lastAnnouncedGuidanceStage = guidanceStage;
        if (guidanceStage == 4) {
          unawaited(_announce('Nu: ${instruction.spokenText}.'));
        } else {
          final roundedMeters = (metersToTurn / 10).round() * 10;
          unawaited(
            _announce(
              'Over ongeveer $roundedMeters meter, ${instruction.spokenText}.',
            ),
          );
        }
      }
    }

    final remaining = _distanceAlongRoute(
      route,
      nearestIndex,
      route.points.length - 1,
    );
    final destinationDistance = distance.as(
      LengthUnit.Meter,
      current,
      route.points.last,
    );
    if (remaining <= 20 &&
        destinationDistance <= 30 &&
        !_arrivalAnnounced) {
      unawaited(_completeArrival());
    }
  }

  Future<void> _completeArrival() async {
    if (!_navigating || _arrivalAnnounced) return;
    final sessionGeneration = _navigationSessionGeneration;
    final destination = _destination;
    setState(() => _arrivalAnnounced = true);
    await _saveCurrentRide();
    if (!mounted ||
        !_navigating ||
        sessionGeneration != _navigationSessionGeneration ||
        !identical(_destination, destination)) {
      return;
    }
    await _announce('Je bent aangekomen op je bestemming.');
    if (!mounted ||
        !_navigating ||
        sessionGeneration != _navigationSessionGeneration ||
        !identical(_destination, destination)) {
      return;
    }

    // The destination is reached: stop the foreground navigation service so
    // it does not keep GPS running in the background after the ride is saved.
    setState(() {
      _navigating = false;
      _offRoute = false;
      _backgroundTrackingActive = false;
      _offRouteUpdates = 0;
    });
    await _startPositionTracking();
  }

  void _clearCompletedRoute() {
    _routeRequestGeneration++;
    _navigationSessionGeneration++;
    setState(() {
      _arrivalAnnounced = false;
      _route = null;
      _destination = null;
      _suggestions = [];
    });
  }

  void _checkNearbyReportAlerts(LatLng current, Distance distance) {
    if (!_nearbySafetyAlertsEnabled) return;
    RoadReport? closestReport;
    var closestMeters = 150.0;

    for (final report in _reports) {
      if (!report.isActive || _announcedNearbyReportIds.contains(report.id)) continue;
      final meters = distance.as(LengthUnit.Meter, current, report.location);
      if (meters <= closestMeters) {
        closestMeters = meters;
        closestReport = report;
      }
    }

    if (closestReport == null) return;
    _announcedNearbyReportIds.add(closestReport.id);
    final roundedMeters = (closestMeters / 10).round() * 10;
    unawaited(
      _announce(
        'Let op. ${closestReport.type.label} in de buurt, op ongeveer $roundedMeters meter.',
      ),
    );
  }

  Future<void> _recalculateRoute() async {
    final destination = _destination;
    final position = _position;
    if (!_navigating || destination == null || position == null || _rerouting) {
      return;
    }

    final sessionGeneration = _navigationSessionGeneration;
    _lastRerouteAttempt = DateTime.now();
    setState(() => _rerouting = true);
    await _announce(
      'Je rijdt niet meer op de geplande route. Ik bereken een nieuwe fietsroute. Keer om zodra dat veilig kan.',
    );

    // Speech can yield while the rider stops navigation or starts a new ride.
    // Never let this reroute continue into a different navigation session.
    if (!mounted ||
        !_navigating ||
        sessionGeneration != _navigationSessionGeneration ||
        !identical(_destination, destination)) {
      if (mounted && sessionGeneration == _navigationSessionGeneration) {
        setState(() => _rerouting = false);
      }
      return;
    }

    // Speech may take long enough for the GPS fix to become stale. Start the
    // request from the newest reliable location, never the old trigger point.
    final latestPosition = _position;
    if (latestPosition == null ||
        !isUsableNavigationFix(
          latestPosition.timestamp,
          latestPosition.accuracy,
          maxAccuracy: 35,
        )) {
      if (mounted) {
        setState(() => _rerouting = false);
        _showMessage(
          'Wachten op een nauwkeurige GPS-locatie voordat de route opnieuw wordt berekend.',
        );
      }
      return;
    }

    try {
      final route = await _routeService.getBikeRoute(
        start: LatLng(latestPosition.latitude, latestPosition.longitude),
        destination: destination.location,
        profile: _routeProfile,
      );
      if (!mounted) return;
      // Do not install a late response after navigation was stopped or the
      // rider selected a different destination while routing was in flight.
      if (!_navigating ||
          sessionGeneration != _navigationSessionGeneration ||
          !identical(_destination, destination)) {
        if (sessionGeneration == _navigationSessionGeneration) {
          setState(() => _rerouting = false);
        }
        return;
      }

      setState(() {
        _route = route;
        _rerouting = false;
        _offRoute = false;
        _offRouteUpdates = 0;
        _instructionCursor = 0;
        _furthestRouteIndex = 0;
          _lastAnnouncedGuidanceStage = 0;
          _arrivalAnnounced = false;
      });

      _mapController.fitCamera(
        CameraFit.bounds(
          bounds: LatLngBounds.fromPoints(route.points),
          padding: const EdgeInsets.fromLTRB(44, 150, 44, 170),
        ),
      );
      await _announce(
        'De nieuwe fietsroute is klaar. ${formatDistance(route.distanceMeters)} naar ${destination.name}.',
      );
    } catch (_) {
      if (!mounted) return;
      // A failed response can arrive after navigation was stopped or a new
      // destination was selected. Do not show stale errors or speak over the
      // newer route/session.
      if (!_navigating ||
          sessionGeneration != _navigationSessionGeneration ||
          !identical(_destination, destination)) {
        if (sessionGeneration == _navigationSessionGeneration) {
          setState(() => _rerouting = false);
        }
        return;
      }
      setState(() => _rerouting = false);
      _showMessage(
        'Nieuwe route berekenen is niet gelukt. Controleer je internetverbinding.',
      );
      await _announce(
        'Het opnieuw berekenen van de route is niet gelukt. Volg de kaart voorzichtig.',
      );
    }
  }

  double get _remainingMeters {
    final route = _route;
    final position = _position;
    if (route == null || route.points.isEmpty) return 0;
    if (position == null) return route.distanceMeters;

    // Keep the remaining-distance display on the same route section as turn
    // guidance. A global nearest-point search can jump to a nearby parallel
    // road or an earlier loop segment and make the displayed distance shrink
    // unexpectedly while navigation is active.
    final current = LatLng(position.latitude, position.longitude);
    final hasFreshFix = isUsableNavigationFix(
      position.timestamp,
      position.accuracy,
    );
    final nearestIndex = _navigating
        ? (hasFreshFix
            ? _nearestRouteIndexNearProgress(route, current)
            : _furthestRouteIndex)
        : _nearestRouteIndex(route, current);
    final progressIndex = _navigating
        ? math.max(_furthestRouteIndex, nearestIndex)
        : nearestIndex;
    return _distanceAlongRoute(route, progressIndex, route.points.length - 1);
  }

  Future<void> _showReportSheet() async {
    final selectedType = await showModalBottomSheet<ReportType>(
      context: context,
      backgroundColor: Colors.white,
      showDragHandle: true,
      builder: (context) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(18, 4, 18, 22),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text(
                'Wat zie je onderweg?',
                style: TextStyle(fontSize: 20, fontWeight: FontWeight.w800),
              ),
              const SizedBox(height: 8),
              Text(
                _sharingActive
                    ? 'Deze melding wordt met andere FietsRadar-gebruikers gedeeld.'
                    : 'De melding wordt op dit toestel bewaard. Online delen is nog niet actief.',
                style: const TextStyle(color: Colors.black54),
              ),
              const SizedBox(height: 12),
              for (final type in ReportType.values)
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  leading: CircleAvatar(
                    backgroundColor: type.color.withValues(alpha: 0.12),
                    child: Icon(type.icon, color: type.color),
                  ),
                  title: Text(
                    type.label,
                    style: const TextStyle(fontWeight: FontWeight.w700),
                  ),
                  subtitle: Text(type.description),
                  onTap: () => Navigator.pop(context, type),
                ),
            ],
          ),
        ),
      ),
    );

    if (selectedType != null) {
      await _addReport(selectedType);
    }
  }

  List<RoadReport> _combineReports(
    Iterable<RoadReport> local,
    Iterable<RoadReport> shared,
  ) {
    final byId = <String, RoadReport>{};
    for (final report in [...local, ...shared]) {
      byId[report.id] = report;
    }
    final combined = byId.values.toList()
      ..sort((a, b) => b.createdAt.compareTo(a.createdAt));
    return combined;
  }

  Future<void> _loadReports() async {
    try {
      final savedReports = await _reportStorageService.loadReports();
      if (!mounted) return;
      setState(() {
        _reports = _combineReports(savedReports, _sharedReports);
      });
    } catch (_) {
      if (mounted) {
        _showMessage('Opgeslagen meldingen konden niet worden geladen.');
      }
    }
  }

  Future<void> _connectSharedReports() async {
    if (!_sharedReportService.isConfigured || _sharingConnecting) return;

    _sharedReconnectTimer?.cancel();
    _sharedReconnectTimer = null;
    await _sharedReportsSubscription?.cancel();
    if (!mounted) return;
    setState(() {
      _sharingConnecting = true;
      _sharingError = null;
    });

    try {
      await _sharedReportService.ensureSignedIn();
      if (!mounted) return;
      _sharedReportsSubscription = _sharedReportService.watchReports().listen(
        (reports) {
          if (!mounted) return;
          _sharedReports = reports;
          setState(() {
            _sharingConnecting = false;
            _sharingActive = true;
            _sharingError = null;
            _sharedReconnectTimer?.cancel();
            _sharedReconnectTimer = null;
            _reports = _combineReports(
              _reports.where((report) => !report.isShared),
              _sharedReports,
            );
          });
        },
        onError: (Object error) {
          if (!mounted) return;
          setState(() {
            _sharingConnecting = false;
            _sharingActive = false;
            _sharingError =
                'Live meldingen tijdelijk niet beschikbaar. Opnieuw verbinden…';
          });
          _scheduleSharedReportsReconnect();
        },
        onDone: () {
          if (!mounted) return;
          setState(() {
            _sharingConnecting = false;
            _sharingActive = false;
            _sharingError =
                'Live meldingenverbinding is gesloten. Opnieuw verbinden…';
          });
          _scheduleSharedReportsReconnect();
        },
      );
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _sharingConnecting = false;
        _sharingActive = false;
        _sharingError =
            'Verbinden met gedeelde meldingen is niet gelukt. Opnieuw proberen…';
      });
      _scheduleSharedReportsReconnect();
    }
  }

  void _scheduleSharedReportsReconnect() {
    if (!mounted || !_sharedReportService.isConfigured ||
        _sharedReconnectTimer?.isActive == true) {
      return;
    }
    _sharedReconnectTimer = Timer(const Duration(seconds: 20), () {
      if (mounted) unawaited(_connectSharedReports());
    });
  }

  void _removeExpiredSharedReports() {
    final now = DateTime.now();
    final activeReports = _sharedReports
        .where((report) =>
            report.expiresAt == null || report.expiresAt!.isAfter(now))
        .toList();
    if (activeReports.length == _sharedReports.length || !mounted) return;
    _sharedReports = activeReports;
    setState(() {
      _reports = _combineReports(
        _reports.where((report) => !report.isShared),
        _sharedReports,
      );
    });
  }

  Future<void> _markReportResolved(RoadReport report) async {
    if (!report.isShared || report.isResolved ||
        report.ownerId != _sharedReportService.currentUserId) {
      return;
    }
    try {
      await _sharedReportService.resolveReport(report.id);
      if (!mounted) return;
      _showMessage('Melding als opgelost gemarkeerd.');
    } catch (_) {
      if (!mounted) return;
      _showMessage('Melding kon niet als opgelost worden gemarkeerd.');
    }
  }

  Future<void> _addReport(ReportType type) async {
    await _reportsLoadFuture;
    final position = _position;
    if (position == null) {
      _showMessage('Je GPS-locatie is nodig om een melding te plaatsen.');
      return;
    }

    final report = RoadReport(
      id: DateTime.now().microsecondsSinceEpoch.toString(),
      type: type,
      location: LatLng(position.latitude, position.longitude),
      createdAt: DateTime.now(),
    );
    final localReports = <RoadReport>[
      report,
      ..._reports.where((saved) => !saved.isShared),
    ];

    setState(() {
      _reports = _combineReports(localReports, _sharedReports);
      _selectedTab = 1;
    });

    try {
      await _reportStorageService.saveReports(localReports);
    } catch (_) {
      _showMessage(
        'Melding staat voorlopig alleen in deze sessie. Opslaan is mislukt.',
      );
      return;
    }

    if (_sharingActive) {
      try {
        final sharedReport =
            await _sharedReportService.publishReport(report);
        if (!mounted) return;
        _sharedReports = [
          sharedReport,
          ..._sharedReports.where((saved) => saved.id != sharedReport.id),
        ];
        final remainingLocal = localReports
            .where((saved) => saved.id != report.id)
            .toList();
        await _reportStorageService.saveReports(remainingLocal);
        setState(() {
          _reports = _combineReports(remainingLocal, _sharedReports);
        });
        _showMessage('Melding gedeeld met andere FietsRadar-gebruikers.');
      } catch (_) {
        _showMessage(
          'Melding lokaal opgeslagen. Online delen is niet gelukt; probeer later opnieuw.',
        );
      }
    } else {
      _showMessage(
        _sharedReportService.isConfigured
            ? 'Melding lokaal opgeslagen. Live delen is niet verbonden.'
            : 'Melding lokaal opgeslagen. Online delen is nog niet ingesteld.',
      );
    }
  }

  Future<void> _deleteReport(String reportId) async {
    RoadReport? target;
    for (final report in _reports) {
      if (report.id == reportId) {
        target = report;
        break;
      }
    }
    if (target == null) return;

    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Melding verwijderen?'),
        content: Text(
          'Weet je zeker dat je deze melding wilt verwijderen: ${target!.type.label.toLowerCase()}?',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('Annuleren'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            style: FilledButton.styleFrom(
              backgroundColor: const Color(0xFFB42318),
            ),
            child: const Text('Verwijderen'),
          ),
        ],
      ),
    );
    if (!mounted || confirmed != true) return;

    if (target.isShared) {
      if (target.ownerId != _sharedReportService.currentUserId) {
        _showMessage('Je kunt alleen je eigen gedeelde meldingen verwijderen.');
        return;
      }
      try {
        await _sharedReportService.deleteReport(reportId);
        _sharedReports =
            _sharedReports.where((report) => report.id != reportId).toList();
        if (!mounted) return;
        setState(() {
          _reports = _combineReports(
            _reports.where((report) => !report.isShared),
            _sharedReports,
          );
        });
        _showMessage('Gedeelde melding verwijderd.');
      } catch (_) {
        _showMessage('De gedeelde melding kon niet worden verwijderd.');
      }
      return;
    }

    final previousReports = List<RoadReport>.of(_reports);
    final localReports = _reports
        .where((report) => !report.isShared && report.id != reportId)
        .toList();
    setState(() {
      _reports = _combineReports(localReports, _sharedReports);
    });

    try {
      await _reportStorageService.saveReports(localReports);
      _showMessage('Melding verwijderd.');
    } catch (_) {
      if (!mounted) return;
      setState(() => _reports = previousReports);
      _showMessage('Verwijderen kon niet worden opgeslagen.');
    }
  }

  void _showMessage(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message)));
  }

  void _showReportDetails(RoadReport report) {
    final distanceMeters = _position == null
        ? null
        : const Distance().as(
            LengthUnit.Meter,
            _currentLocation,
            report.location,
          );
    showModalBottomSheet<void>(
      context: context,
      backgroundColor: Colors.transparent,
      builder: (sheetContext) => SafeArea(
        child: Container(
          width: double.infinity,
          padding: const EdgeInsets.fromLTRB(22, 18, 22, 24),
          decoration: const BoxDecoration(
            color: Colors.white,
            borderRadius: BorderRadius.vertical(top: Radius.circular(26)),
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Center(
                child: Container(
                  width: 38,
                  height: 4,
                  decoration: BoxDecoration(
                    color: Colors.black12,
                    borderRadius: BorderRadius.circular(4),
                  ),
                ),
              ),
              const SizedBox(height: 18),
              Row(
                children: [
                  CircleAvatar(
                    radius: 25,
                    backgroundColor: report.type.color.withValues(alpha: 0.13),
                    child: Icon(report.type.icon, color: report.type.color, size: 27),
                  ),
                  const SizedBox(width: 13),
                  Expanded(
                    child: Text(
                      report.type.label,
                      style: const TextStyle(
                        color: FietsRadarApp.forest,
                        fontSize: 19,
                        fontWeight: FontWeight.w900,
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 12),
              Text(
                report.type.description,
                style: const TextStyle(color: Colors.black87, height: 1.4),
              ),
              const SizedBox(height: 14),
              if (distanceMeters != null) ...[
                Row(
                  children: [
                    const Icon(Icons.near_me_rounded, size: 18, color: FietsRadarApp.forest),
                    const SizedBox(width: 8),
                    Text(
                      'Ongeveer ${formatDistance(distanceMeters)} van jouw locatie',
                      style: const TextStyle(color: FietsRadarApp.forest, fontWeight: FontWeight.w800),
                    ),
                  ],
                ),
                const SizedBox(height: 10),
              ],
              Row(
                children: [
                  const Icon(Icons.schedule_rounded, size: 18, color: Colors.black54),
                  const SizedBox(width: 8),
                  Text(
                    'Gemeld om ${formatClock(report.createdAt)} · ${formatRelativeTime(report.createdAt)}',
                    style: const TextStyle(color: Colors.black54, fontWeight: FontWeight.w600),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              Row(
                children: [
                  Icon(
                    report.isShared ? Icons.public_rounded : Icons.phone_android_rounded,
                    size: 18,
                    color: Colors.black54,
                  ),
                  const SizedBox(width: 8),
                  Text(
                    report.isShared ? 'Gedeeld met andere fietsers' : 'Alleen zichtbaar op dit toestel',
                    style: const TextStyle(color: Colors.black54, fontWeight: FontWeight.w600),
                  ),
                ],
              ),
              const SizedBox(height: 18),
              SizedBox(
                width: double.infinity,
                child: FilledButton.icon(
                  onPressed: () {
                    Navigator.pop(sheetContext);
                    _mapController.move(report.location, 17);
                  },
                  icon: const Icon(Icons.center_focus_strong_rounded),
                  label: const Text('Toon melding op kaart'),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  List<Marker> _buildMarkers() {
    final markers = <Marker>[];

    if (_position != null) {
      markers.add(
        Marker(
          point: _currentLocation,
          width: _navigating ? 92 : 56,
          height: _navigating ? 112 : 56,
          // Keep the bicycle upright while the map itself turns to follow
          // the rider's heading during active navigation.
          rotate: _navigating,
          child: _navigating
              ? Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Container(
                      width: 82,
                      height: 96,
                      decoration: BoxDecoration(
                        color: const Color(0xFF123D32),
                        borderRadius: BorderRadius.circular(28),
                        border: Border.all(color: Colors.white, width: 4),
                        boxShadow: [
                          BoxShadow(
                            color: Colors.black.withValues(alpha: 0.32),
                            blurRadius: 18,
                            offset: const Offset(0, 5),
                          ),
                        ],
                      ),
                      child: Stack(
                        alignment: Alignment.center,
                        children: [
                          const Positioned(
                            top: 7,
                            child: Icon(Icons.navigation_rounded,
                                color: Color(0xFFB9F36A), size: 25),
                          ),
                          const Icon(Icons.directions_bike_rounded,
                              color: Colors.white, size: 58),
                          Positioned(
                            bottom: 5,
                            child: Container(
                              padding: const EdgeInsets.symmetric(
                                  horizontal: 8, vertical: 2),
                              decoration: BoxDecoration(
                                color: const Color(0xFFB9F36A),
                                borderRadius: BorderRadius.circular(10),
                              ),
                              child: Text(
                                '${_speedKmh.toStringAsFixed(0)} km/u',
                                style: const TextStyle(
                                  color: Color(0xFF123D32),
                                  fontSize: 10,
                                  fontWeight: FontWeight.w900,
                                ),
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                    Container(
                      width: 4,
                      height: 10,
                      decoration: const BoxDecoration(
                        color: Color(0xFF123D32),
                        borderRadius: BorderRadius.vertical(
                            bottom: Radius.circular(4)),
                      ),
                    ),
                  ],
                )
              : Container(
                  decoration: BoxDecoration(
                    color: FietsRadarApp.forest,
                    shape: BoxShape.circle,
                    border: Border.all(color: Colors.white, width: 4),
                    boxShadow: [
                      BoxShadow(
                        color: Colors.black.withValues(alpha: 0.22),
                        blurRadius: 12,
                      ),
                    ],
                  ),
                  child: const Icon(Icons.pedal_bike,
                      color: Colors.white, size: 29),
                ),
        ),
      );
    }

    final destination = _destination;
    if (destination != null) {
      markers.add(
        Marker(
          point: destination.location,
          width: 42,
          height: 50,
          child: const Icon(
            Icons.location_on,
            color: Color(0xFFDC3D45),
            size: 44,
          ),
        ),
      );
    }

    for (final report in _reports.where((report) =>
        report.isActive &&
        (_selectedMapReportFilter == null || report.type == _selectedMapReportFilter))) {
      final reportDistance = _position == null
          ? null
          : const Distance().as(
              LengthUnit.Meter,
              _currentLocation,
              report.location,
            );
      final showDistance = _showReportDistances && reportDistance != null && reportDistance <= 1000;
      final markerWidth = showDistance ? 76.0 : 44.0;
      final markerHeight = showDistance ? 66.0 : 44.0;

      markers.add(
        Marker(
          point: report.location,
          width: markerWidth,
          height: markerHeight,
          child: GestureDetector(
            onTap: () => _showReportDetails(report),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Container(
                  width: 40,
                  height: 40,
                  decoration: BoxDecoration(
                    color: report.type.color,
                    shape: BoxShape.circle,
                    border: Border.all(color: Colors.white, width: 3),
                    boxShadow: [
                      BoxShadow(
                        color: Colors.black.withValues(alpha: 0.20),
                        blurRadius: 8,
                        offset: const Offset(0, 2),
                      ),
                    ],
                  ),
                  child: Icon(report.type.icon, color: Colors.white, size: 21),
                ),
                if (showDistance)
                  Container(
                    margin: const EdgeInsets.only(top: 2),
                    padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                    decoration: BoxDecoration(
                      color: Colors.white,
                      borderRadius: BorderRadius.circular(9),
                      boxShadow: [
                        BoxShadow(
                          color: Colors.black.withValues(alpha: 0.14),
                          blurRadius: 5,
                        ),
                      ],
                    ),
                    child: Text(
                      formatDistance(reportDistance),
                      style: const TextStyle(
                        color: FietsRadarApp.forest,
                        fontSize: 10,
                        fontWeight: FontWeight.w900,
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ),
      );
    }

    return markers;
  }

  Widget _buildMapView() {
    final route = _route;

    return Stack(
      children: [
        FlutterMap(
          mapController: _mapController,
          options: MapOptions(
            initialCenter: _netherlandsCenter,
            initialZoom: 7.5,
            minZoom: 4,
            maxZoom: 19,
            onPositionChanged: (camera, hasGesture) {
              if (hasGesture && _navigating && !_ridePaused && _followMode) {
                setState(() => _followMode = false);
              }
            },
            onMapReady: () {
              _mapReady = true;
              // GPS and map initialization can finish in either order.
              // Center on the acquired fix unless live navigation owns the camera.
              if (_navigating && !_ridePaused && _followMode) {
                _followRider();
              } else if (_position != null) {
                _mapController.move(_currentLocation, 15);
              }
            },
          ),
          children: [
            TileLayer(
              urlTemplate: const String.fromEnvironment(
                'FIETSRADAR_TILE_URL',
                defaultValue: 'https://tile.openstreetmap.org/{z}/{x}/{y}.png',
              ),
              userAgentPackageName: 'nl.fietsradar.fietsradar',
            ),
            if (route != null)
              PolylineLayer(
                polylines: [
                  Polyline(
                    points: route.points,
                    strokeWidth: 7,
                    color: FietsRadarApp.forest.withValues(alpha: 0.18),
                  ),
                  Polyline(
                    points: route.points,
                    strokeWidth: 4,
                    color: const Color(0xFF358B5C),
                  ),
                ],
              ),
            MarkerLayer(markers: _buildMarkers()),
            const RichAttributionWidget(
              attributions: [
                TextSourceAttribution('© OpenStreetMap contributors'),
              ],
            ),
          ],
        ),
        Positioned(
          top: 8,
          left: 14,
          right: 14,
          child: SafeArea(
            bottom: false,
            child: Column(
              children: [
                Material(
                  color: Colors.white,
                  elevation: 5,
                  shadowColor: Colors.black.withValues(alpha: 0.10),
                  borderRadius: BorderRadius.circular(19),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 12),
                    child: Row(
                      children: [
                        const Icon(
                          Icons.search_rounded,
                          color: FietsRadarApp.forest,
                          size: 25,
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: TextField(
                            controller: _searchController,
                            textInputAction: TextInputAction.search,
                            onSubmitted: _searchPlaces,
                            onChanged: (value) {
                              setState(() {
                                if (value.trim().length < 3) {
                                  _suggestions = [];
                                }
                                _searchError = null;
                              });
                            },
                            decoration: const InputDecoration(
                              hintText: 'Waar wil je naartoe fietsen?',
                              filled: false,
                              contentPadding: EdgeInsets.symmetric(vertical: 17),
                              border: InputBorder.none,
                            ),
                          ),
                        ),
                        IconButton(
                          tooltip: 'Routevoorkeuren',
                          onPressed: _showRoutePreferences,
                          icon: const Icon(Icons.tune_rounded),
                          color: FietsRadarApp.forest,
                        ),
                        if (_searchLoading)
                          const SizedBox(
                            width: 22,
                            height: 22,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        else
                          IconButton(
                            tooltip: 'Zoeken',
                            onPressed: () =>
                                _searchPlaces(_searchController.text),
                            icon: const Icon(Icons.arrow_forward_rounded),
                            color: FietsRadarApp.forest,
                          ),
                      ],
                    ),
                  ),
                ),
                const SizedBox(height: 8),
                SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  child: Row(
                    children: [
                      Padding(
                        padding: const EdgeInsets.only(right: 6),
                        child: ChoiceChip(
                          label: const Text('Alle meldingen'),
                          selected: _selectedMapReportFilter == null,
                          onSelected: (_) => setState(() => _selectedMapReportFilter = null),
                          selectedColor: const Color(0xFFDCEBDD),
                        ),
                      ),
                      ...ReportType.values.map((type) => Padding(
                        padding: const EdgeInsets.only(right: 6),
                        child: ChoiceChip(
                          label: Text(type.label),
                          selected: _selectedMapReportFilter == type,
                          onSelected: (_) => setState(() => _selectedMapReportFilter = type),
                          selectedColor: const Color(0xFFDCEBDD),
                        ),
                      )),
                    ],
                  ),
                ),
                if (_suggestions.isEmpty && _searchController.text.trim().isEmpty)
                  _buildQuickDestinations(),
                if (_suggestions.isNotEmpty)
                  Container(
                    margin: const EdgeInsets.only(top: 7),
                    decoration: BoxDecoration(
                      color: Colors.white,
                      borderRadius: BorderRadius.circular(18),
                      boxShadow: [
                        BoxShadow(
                          color: Colors.black.withValues(alpha: 0.12),
                          blurRadius: 16,
                        ),
                      ],
                    ),
                    child: ListView.separated(
                      shrinkWrap: true,
                      padding: const EdgeInsets.symmetric(vertical: 6),
                      itemCount: _suggestions.length,
                      separatorBuilder: (_, _) =>
                          const Divider(height: 1, indent: 54),
                      itemBuilder: (context, index) {
                        final place = _suggestions[index];
                        return ListTile(
                          dense: true,
                          leading: const Icon(
                            Icons.place_outlined,
                            color: FietsRadarApp.forest,
                          ),
                          title: Text(
                            place.name,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(fontWeight: FontWeight.w700),
                          ),
                          subtitle: Text(
                            place.displayName,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                          trailing: IconButton(
                            tooltip: _isFavorite(place)
                                ? 'Verwijder favoriet'
                                : 'Voeg toe aan favorieten',
                            onPressed: () => _toggleFavorite(place),
                            icon: Icon(
                              _isFavorite(place)
                                  ? Icons.star_rounded
                                  : Icons.star_border_rounded,
                              color: _isFavorite(place)
                                  ? const Color(0xFFE5A000)
                                  : Colors.black45,
                            ),
                          ),
                          onTap: () => _selectDestination(place),
                        );
                      },
                    ),
                  ),
                if (_searchError != null)
                  Container(
                    width: double.infinity,
                    margin: const EdgeInsets.only(top: 7),
                    padding: const EdgeInsets.all(12),
                    decoration: BoxDecoration(
                      color: Colors.white,
                      borderRadius: BorderRadius.circular(14),
                    ),
                    child: Text(
                      _searchError!,
                      style: const TextStyle(color: Colors.black87),
                    ),
                  ),
              ],
            ),
          ),
        ),
        Positioned(
          top: 94,
          right: 16,
          child: _speedCard(),
        ),
        Positioned(
          right: 16,
          bottom: route == null ? 92 : 178,
          child: FloatingActionButton.small(
            heroTag: 'my-location',
            backgroundColor: Colors.white,
            foregroundColor: FietsRadarApp.forest,
            tooltip: _navigating && !_followMode ? 'Volg mijn locatie' : 'Mijn locatie',
            onPressed: () async {
              if (_position == null) {
                await _initializeLocation();
              } else if (_navigating && !_ridePaused) {
                setState(() => _followMode = true);
                // Recenter using the same speed-adaptive zoom as live follow.
                _followRider();
              } else {
                _mapController.move(_currentLocation, 16);
              }
            },
            child: Icon(_navigating && !_followMode
                ? Icons.gps_fixed_rounded
                : Icons.my_location_rounded),
          ),
        ),
        Positioned(
          left: 15,
          bottom: route == null ? 18 : 176,
          child: FloatingActionButton.extended(
            heroTag: 'new-report',
            backgroundColor: FietsRadarApp.forest,
            foregroundColor: Colors.white,
            onPressed: _showReportSheet,
            icon: const Icon(Icons.add_alert_rounded),
            label: const Text('Melding'),
          ),
        ),
        if (_locationError != null)
          Positioned(
            left: 14,
            right: 14,
            bottom: route == null ? 82 : 235,
            child: Material(
              color: const Color(0xFFFFF3D6),
              borderRadius: BorderRadius.circular(14),
              child: Padding(
                padding: const EdgeInsets.all(11),
                child: Row(
                  children: [
                    const Icon(Icons.gps_off_rounded, color: Color(0xFF8A5A00)),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        _locationError!,
                        style: const TextStyle(color: Color(0xFF654300)),
                      ),
                    ),
                    if (!_locationLoading)
                      TextButton(
                        onPressed: _initializeLocation,
                        child: const Text('Opnieuw'),
                      ),
                  ],
                ),
              ),
            ),
          ),
        if (_routeLoading)
          const Positioned(
            left: 20,
            right: 20,
            bottom: 20,
            child: Card(
              child: Padding(
                padding: EdgeInsets.all(18),
                child: Row(
                  children: [
                    SizedBox(
                      width: 22,
                      height: 22,
                      child: CircularProgressIndicator(strokeWidth: 2.5),
                    ),
                    SizedBox(width: 14),
                    Expanded(
                      child: Text(
                        'De beste fietsroute wordt berekend…',
                        style: TextStyle(fontWeight: FontWeight.w700),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          )
        else if (route != null)
          Positioned(
            left: 12,
            right: 12,
            bottom: 10,
            child: _routePanel(route),
          ),
      ],
    );
  }

  Widget _speedCard() {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 10),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(18),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: 0.10),
            blurRadius: 12,
          ),
        ],
      ),
      child: Column(
        children: [
          const Text(
            'SNELHEID',
            style: TextStyle(
              color: Colors.black54,
              fontSize: 9,
              letterSpacing: 1,
              fontWeight: FontWeight.w800,
            ),
          ),
          Text(
            _position == null ? '—' : _speedKmh.toStringAsFixed(0),
            style: const TextStyle(
              fontSize: 27,
              height: 1.15,
              fontWeight: FontWeight.w900,
              color: FietsRadarApp.forest,
            ),
          ),
          const Text(
            'km/u',
            style: TextStyle(fontSize: 10, color: Colors.black54),
          ),
        ],
      ),
    );
  }

  Widget _routePanel(BikeRoute route) {
    final remaining = _arrivalAnnounced
        ? 0.0
        : _navigating
            ? _remainingMeters
            : route.distanceMeters;
    final estimatedRemainingDuration =
        RouteService.estimateRemainingRouteDuration(
      totalMeters: route.distanceMeters,
      remainingMeters: remaining,
      totalDuration: route.estimatedDuration,
    );
    final estimatedRemainingSeconds = estimatedRemainingDuration.inSeconds;
    final minutes = _arrivalAnnounced
        ? 0
        : _navigating
            ? math.max(1, (estimatedRemainingSeconds / 60).ceil())
            : route.estimatedDuration.inMinutes;
    final instruction = _nextInstruction;
    final metersToTurn = _metersToNextInstruction;
    final progress = (_navigating || _arrivalAnnounced) && route.distanceMeters > 0
        ? (1 - remaining / route.distanceMeters).clamp(0.0, 1.0).toDouble()
        : 0.0;
    final turnIcon = instruction == null
        ? Icons.flag_rounded
        : instruction.command == 1
            ? Icons.arrow_upward_rounded
            : instruction.command == 13 || instruction.command == 14
                ? Icons.alt_route_rounded
                : instruction.command == 5 ||
                        instruction.command == 6 ||
                        instruction.command == 7 ||
                        instruction.command == 9 ||
                        instruction.command == 18
                    ? Icons.turn_right_rounded
                    : Icons.turn_left_rounded;

    return Card(
      margin: EdgeInsets.zero,
      elevation: 10,
      shadowColor: Colors.black.withValues(alpha: 0.18),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(22)),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 15, 16, 15),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (_navigating || _arrivalAnnounced) ...[
              Row(
                children: [
                  Container(
                    width: 58,
                    height: 58,
                    decoration: BoxDecoration(
                      color: _arrivalAnnounced
                          ? const Color(0xFF358B5C)
                          : FietsRadarApp.forest,
                      borderRadius: BorderRadius.circular(17),
                    ),
                    child: Icon(
                      _arrivalAnnounced ? Icons.flag_rounded : turnIcon,
                      color: Colors.white,
                      size: 34,
                    ),
                  ),
                  const SizedBox(width: 14),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          _arrivalAnnounced
                              ? 'Bestemming bereikt'
                              : instruction?.label ?? 'Volg de route naar je bestemming',
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            fontWeight: FontWeight.w900,
                            fontSize: 16,
                            color: FietsRadarApp.forest,
                          ),
                        ),
                        const SizedBox(height: 3),
                        Text(
                          _arrivalAnnounced
                              ? 'Je bent aangekomen op je bestemming.'
                              : instruction == null
                                  ? 'Volgende aanwijzing'
                                  : 'Over ${formatDistance(metersToTurn)}',
                          style: const TextStyle(
                            color: Colors.black54,
                            fontWeight: FontWeight.w700,
                            fontSize: 13,
                          ),
                        ),
                      ],
                    ),
                  ),
                  if (_rerouting && !_arrivalAnnounced)
                    const SizedBox(
                      width: 22,
                      height: 22,
                      child: CircularProgressIndicator(strokeWidth: 2.5),
                    ),
                ],
              ),
              const SizedBox(height: 14),
              const Divider(height: 1),
              const SizedBox(height: 12),
            ],
            Row(
              children: [
                Container(
                  width: 40,
                  height: 40,
                  decoration: BoxDecoration(
                    color: FietsRadarApp.lime.withValues(alpha: 0.42),
                    borderRadius: BorderRadius.circular(13),
                  ),
                  child: const Icon(
                    Icons.directions_bike_rounded,
                    color: FietsRadarApp.forest,
                    size: 24,
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        _navigating
                            ? (_arrivalAnnounced
                                ? 'Aangekomen'
                                : _offRoute
                                    ? 'Route controleren'
                                    : 'Je bent onderweg')
                            : 'Fietsroute gevonden',
                        style: const TextStyle(
                          fontWeight: FontWeight.w900,
                          fontSize: 14,
                        ),
                      ),
                      Text(
                        _destination?.name ?? 'Bestemming',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          color: Colors.black54,
                          fontSize: 12,
                        ),
                      ),
                    ],
                  ),
                ),
                Column(
                  crossAxisAlignment: CrossAxisAlignment.end,
                  children: [
                    Text(
                      formatDistance(remaining),
                      style: const TextStyle(
                        fontSize: 20,
                        fontWeight: FontWeight.w900,
                        color: FietsRadarApp.forest,
                      ),
                    ),
                    Text(
                      _arrivalAnnounced
                            ? 'bestemming bereikt'
                            : _navigating
                                ? 'nog $minutes min'
                                : '$minutes min fietsen',
                      style: const TextStyle(color: Colors.black54, fontSize: 11),
                    ),
                  ],
                ),
              ],
            ),
            if (_navigating || _arrivalAnnounced) ...[
              const SizedBox(height: 13),
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  const Text(
                    'ROUTEVOORTGANG',
                    style: TextStyle(
                      color: Colors.black54,
                      fontSize: 10,
                      letterSpacing: 0.8,
                      fontWeight: FontWeight.w800,
                    ),
                  ),
                  Text(
                    '${(progress * 100).round()}%',
                    style: const TextStyle(
                      color: FietsRadarApp.forest,
                      fontSize: 11,
                      fontWeight: FontWeight.w900,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 6),
              ClipRRect(
                borderRadius: BorderRadius.circular(20),
                child: LinearProgressIndicator(
                  value: progress,
                  minHeight: 7,
                  backgroundColor: FietsRadarApp.lime.withValues(alpha: 0.35),
                  valueColor: const AlwaysStoppedAnimation<Color>(
                    FietsRadarApp.forest,
                  ),
                ),
              ),
            ],
            if (_navigating && _backgroundTrackingActive)
              const Padding(
                padding: EdgeInsets.only(top: 9),
                child: Row(
                  children: [
                    Icon(Icons.screen_lock_portrait_rounded,
                        color: Color(0xFF358B5C), size: 15),
                    SizedBox(width: 6),
                    Expanded(
                      child: Text(
                        'Navigatie blijft actief met je scherm uit',
                        style: TextStyle(
                          color: Color(0xFF358B5C),
                          fontWeight: FontWeight.w700,
                          fontSize: 11,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            if (_offRoute)
              const Padding(
                padding: EdgeInsets.only(top: 9),
                child: Row(
                  children: [
                    Icon(Icons.warning_amber_rounded,
                        color: Color(0xFFD97706), size: 17),
                    SizedBox(width: 6),
                    Expanded(
                      child: Text(
                        'Je fietst buiten de geplande route. We zoeken een nieuwe route.',
                        style: TextStyle(
                          color: Color(0xFF9A5B00),
                          fontWeight: FontWeight.w600,
                          fontSize: 11,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            const SizedBox(height: 12),
            SizedBox(
              width: double.infinity,
              child: FilledButton.icon(
                style: FilledButton.styleFrom(
                  backgroundColor: _navigating || _arrivalAnnounced
                      ? const Color(0xFFB42318)
                      : FietsRadarApp.forest,
                  padding: const EdgeInsets.symmetric(vertical: 13),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(14),
                  ),
                ),
                onPressed: _navigating
                    ? _stopNavigation
                    : _arrivalAnnounced
                        ? _clearCompletedRoute
                        : _startNavigation,
                icon: Icon(
                  _navigating || _arrivalAnnounced
                      ? Icons.check_circle_outline_rounded
                      : Icons.navigation_rounded,
                ),
                label: Text(
                  _arrivalAnnounced
                      ? 'Rit afronden'
                      : _navigating
                          ? 'Navigatie stoppen'
                          : 'Start navigatie',
                  style: const TextStyle(fontWeight: FontWeight.w800),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildReportsView() {
    return SafeArea(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(18, 14, 18, 8),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text(
              'Meldingen onderweg',
              style: TextStyle(
                fontSize: 25,
                fontWeight: FontWeight.w900,
                color: FietsRadarApp.forest,
              ),
            ),
            const SizedBox(height: 5),
            Text(
              '${_reports.where((report) => report.isActive).length} actief · '
              '${_reports.where((report) => report.isResolved).length} opgelost'
              '${_sharingActive ? ' · live gedeeld' : ' · op dit toestel'}',
              style: const TextStyle(color: Colors.black54),
            ),
            const SizedBox(height: 13),
            Container(
              width: double.infinity,
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: _sharingActive
                    ? const Color(0xFFEAF2E6)
                    : const Color(0xFFFFF3D6),
                borderRadius: BorderRadius.circular(14),
              ),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Icon(
                    _sharingActive
                        ? Icons.cell_tower_rounded
                        : Icons.cloud_off_rounded,
                    color: _sharingActive
                        ? FietsRadarApp.forest
                        : const Color(0xFF8A5A00),
                  ),
                  const SizedBox(width: 9),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          _sharingActive
                              ? 'Live meldingen actief'
                              : _sharingConnecting
                                  ? 'Verbinden met live meldingen…'
                                  : 'Live meldingen niet actief',
                          style: TextStyle(
                            color: _sharingActive
                                ? FietsRadarApp.forest
                                : const Color(0xFF654300),
                            fontWeight: FontWeight.w800,
                          ),
                        ),
                        const SizedBox(height: 3),
                        Text(
                          _sharingActive
                              ? 'Meldingen van andere fietsers verschijnen automatisch. Eigen meldingen kun je verwijderen.'
                              : _sharedReportService.isConfigured
                                  ? (_sharingError ??
                                      'Je meldingen blijven lokaal totdat de verbinding is hersteld.')
                                  : 'De online backend moet nog worden ingesteld. Je meldingen blijven veilig lokaal bewaard.',
                          style: TextStyle(
                            color: _sharingActive
                                ? FietsRadarApp.forest
                                : const Color(0xFF654300),
                            fontSize: 12,
                            height: 1.4,
                          ),
                        ),
                        if (_sharedReportService.isConfigured &&
                            !_sharingActive &&
                            !_sharingConnecting)
                          TextButton(
                            onPressed: _connectSharedReports,
                            child: const Text('Opnieuw verbinden'),
                          ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 12),
            SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: Row(
                children: [
                  for (final status in const [
                    (label: 'Alle statussen', value: 0),
                    (label: 'Actief', value: 1),
                    (label: 'Opgelost', value: 2),
                  ])
                    Padding(
                      padding: const EdgeInsets.only(right: 7),
                      child: ChoiceChip(
                        label: Text(status.label),
                        selected: _selectedReportStatusFilter == status.value,
                        onSelected: (_) => setState(
                          () => _selectedReportStatusFilter = status.value,
                        ),
                      ),
                    ),
                ],
              ),
            ),
            const SizedBox(height: 7),
            Row(
              children: [
                const Text(
                  'Sorteren:',
                  style: TextStyle(
                    color: Colors.black54,
                    fontSize: 12,
                    fontWeight: FontWeight.w700,
                  ),
                ),
                const SizedBox(width: 8),
                ChoiceChip(
                  label: const Text('Nieuwste'),
                  selected: _selectedReportSort == 0,
                  onSelected: (_) => setState(() => _selectedReportSort = 0),
                ),
                const SizedBox(width: 7),
                ChoiceChip(
                  label: const Text('Oudste'),
                  selected: _selectedReportSort == 1,
                  onSelected: (_) => setState(() => _selectedReportSort = 1),
                ),
              ],
            ),
            const SizedBox(height: 7),
            SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: Row(
                children: [
                  Padding(
                    padding: const EdgeInsets.only(right: 7),
                    child: ChoiceChip(
                      label: const Text('Alle categorieën'),
                      selected: _selectedReportFilter == null,
                      onSelected: (_) => setState(() => _selectedReportFilter = null),
                    ),
                  ),
                  for (final type in ReportType.values)
                    Padding(
                      padding: const EdgeInsets.only(right: 7),
                      child: ChoiceChip(
                        avatar: Icon(type.icon, size: 16, color: type.color),
                        label: Text(type.label),
                        selected: _selectedReportFilter == type,
                        onSelected: (_) => setState(() => _selectedReportFilter = type),
                      ),
                    ),
                ],
              ),
            ),
            const SizedBox(height: 8),
            Expanded(
              child: _reports.isEmpty
                  ? _emptyState(
                      icon: Icons.notifications_none_rounded,
                      title: 'Nog geen meldingen',
                      message:
                          'Zie je onderweg een obstakel of gevaarlijke plek? Plaats dan een melding op de kaart.',
                      buttonLabel: 'Melding plaatsen',
                      onPressed: _showReportSheet,
                    )
                  : Builder(
                      builder: (context) {
                        final filteredReports = _reports.where((report) {
                          final matchesType = _selectedReportFilter == null ||
                              report.type == _selectedReportFilter;
                          final matchesStatus = _selectedReportStatusFilter == 0 ||
                              (_selectedReportStatusFilter == 1 && report.isActive) ||
                              (_selectedReportStatusFilter == 2 && report.isResolved);
                          return matchesType && matchesStatus;
                        }).toList()
                          ..sort((a, b) => _selectedReportSort == 0
                              ? b.createdAt.compareTo(a.createdAt)
                              : a.createdAt.compareTo(b.createdAt));
                        if (filteredReports.isEmpty) {
                          return _emptyState(
                            icon: Icons.filter_alt_off_rounded,
                            title: 'Geen meldingen gevonden',
                            message: 'Pas de status- of categoriefilter aan om andere meldingen te bekijken.',
                            buttonLabel: 'Wis filters',
                            onPressed: () => setState(() {
                              _selectedReportFilter = null;
                              _selectedReportStatusFilter = 0;
                            }),
                          );
                        }
                        return ListView.separated(
                      itemCount: filteredReports.length,
                      separatorBuilder: (_, _) =>
                          const SizedBox(height: 8),
                      itemBuilder: (context, index) {
                        final report = filteredReports[index];
                        return Card(
                          margin: EdgeInsets.zero,
                          child: ListTile(
                            contentPadding: const EdgeInsets.symmetric(
                              horizontal: 15,
                              vertical: 5,
                            ),
                            leading: CircleAvatar(
                              backgroundColor:
                                  report.type.color.withValues(alpha: 0.12),
                              child: Icon(
                                report.type.icon,
                                color: report.type.color,
                              ),
                            ),
                            title: Text(
                              report.type.label,
                              style:
                                  const TextStyle(fontWeight: FontWeight.w800),
                            ),
                            subtitle: Padding(
                              padding: const EdgeInsets.only(top: 3),
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    '${report.isShared ? 'Gedeeld' : 'Alleen op dit toestel'} · ${formatRelativeTime(report.createdAt)}',
                                  ),
                                  if (_position != null) ...[
                                    const SizedBox(height: 3),
                                    Text(
                                      'Ongeveer ${formatDistance(const Distance().as(LengthUnit.Meter, _currentLocation, report.location))} van je locatie',
                                      style: const TextStyle(fontSize: 11, color: Colors.black54),
                                    ),
                                  ],
                                  const SizedBox(height: 3),
                                  if (report.isResolved)
                                    const Text(
                                      'Opgelost door melder',
                                      style: TextStyle(fontSize: 11, fontWeight: FontWeight.w700, color: FietsRadarApp.forest),
                                    ),
                                  Text(
                                    report.validityLabelAt(DateTime.now()),
                                    style: TextStyle(
                                      fontSize: 11,
                                      fontWeight: FontWeight.w600,
                                      color: report.isShared &&
                                              (report.expiresAt?.isAfter(DateTime.now()) ?? false)
                                          ? FietsRadarApp.forest
                                          : Colors.black54,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                            trailing: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                IconButton(
                                  tooltip: 'Toon op kaart',
                                  onPressed: () {
                                    setState(() => _selectedTab = 0);
                                    WidgetsBinding.instance.addPostFrameCallback((_) {
                                      _mapController.move(report.location, 17);
                                    });
                                  },
                                  icon: const Icon(Icons.map_outlined),
                                ),
                                if (report.isShared && !report.isResolved &&
                                    report.ownerId == _sharedReportService.currentUserId)
                                  IconButton(
                                    tooltip: 'Markeer als opgelost',
                                    onPressed: () => _markReportResolved(report),
                                    icon: const Icon(Icons.check_circle_outline_rounded, color: FietsRadarApp.forest),
                                  ),
                                if (!report.isShared ||
                                    report.ownerId ==
                                        _sharedReportService.currentUserId)
                                  IconButton(
                                    tooltip: 'Melding verwijderen',
                                    onPressed: () => _deleteReport(report.id),
                                    icon: const Icon(Icons.delete_outline_rounded),
                                  ),
                              ],
                            ),
                          ),
                        );
                      },
                    );
                      },
                    ),
            ),
            SizedBox(
              width: double.infinity,
              child: FilledButton.icon(
                onPressed: _showReportSheet,
                icon: const Icon(Icons.add_alert_rounded),
                label: const Text('Nieuwe melding plaatsen'),
              ),
            ),
            const SizedBox(height: 8),
          ],
        ),
      ),
    );
  }

  Future<void> _showRouteInstructions(BikeRoute route) async {
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (sheetContext) => ValueListenableBuilder<int>(
        valueListenable: _navigationUiTick,
        builder: (context, navigationTick, child) => SafeArea(
        child: Container(
          height: MediaQuery.of(sheetContext).size.height * 0.72,
          decoration: const BoxDecoration(
            color: Colors.white,
            borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 18, 20, 12),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text(
                      'Routebeschrijving',
                      style: TextStyle(
                        fontSize: 22,
                        fontWeight: FontWeight.w900,
                        color: FietsRadarApp.forest,
                      ),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      '${formatDistance(route.distanceMeters)} · ${formatDuration(route.estimatedDuration)} naar ${_destination?.name ?? 'bestemming'}',
                      style: const TextStyle(color: Colors.black54),
                    ),
                  ],
                ),
              ),
              const Divider(height: 1),
              Expanded(
                child: route.instructions.isEmpty
                    ? const Center(
                        child: Padding(
                          padding: EdgeInsets.all(24),
                          child: Text(
                            'Voor deze route zijn geen afzonderlijke afslagaanwijzingen beschikbaar. Volg de route op de kaart.',
                            textAlign: TextAlign.center,
                            style: TextStyle(color: Colors.black54, height: 1.4),
                          ),
                        ),
                      )
                    : ListView.separated(
                        padding: const EdgeInsets.fromLTRB(18, 12, 18, 20),
                        itemCount: route.instructions.length + 1,
                        separatorBuilder: (_, _) => const Divider(height: 1),
                        itemBuilder: (context, index) {
                          if (index == route.instructions.length) {
                            return ListTile(
                              contentPadding: EdgeInsets.zero,
                              leading: const CircleAvatar(
                                backgroundColor: Color(0xFFEAF2E6),
                                child: Icon(Icons.flag_rounded, color: FietsRadarApp.forest),
                              ),
                              title: const Text(
                                'Bestemming bereikt',
                                style: TextStyle(fontWeight: FontWeight.w800),
                              ),
                              subtitle: Text(_destination?.name ?? 'Eindpunt'),
                            );
                          }
                          final instruction = route.instructions[index];
                          final distanceFromStart = _distanceAlongRoute(
                            route,
                            0,
                            instruction.pointIndex,
                          );
                          final isCurrentInstruction =
                              _navigating && index == _instructionCursor;
                          final isLeft = instruction.command == 2 ||
                              instruction.command == 3 ||
                              instruction.command == 4 ||
                              instruction.command == 8 ||
                              instruction.command == 16 ||
                              instruction.command == 17;
                          final isRight = instruction.command == 5 ||
                              instruction.command == 6 ||
                              instruction.command == 7 ||
                              instruction.command == 9 ||
                              instruction.command == 18;
                          final isRoundabout = instruction.command == 13 ||
                              instruction.command == 14;
                          final icon = isLeft
                              ? Icons.turn_left_rounded
                              : isRight
                                  ? Icons.turn_right_rounded
                                  : isRoundabout
                                      ? Icons.roundabout_left_rounded
                                      : instruction.command == 10 ||
                                              instruction.command == 11 ||
                                              instruction.command == 15
                                          ? Icons.u_turn_left_rounded
                                          : Icons.straight_rounded;
                          return Container(
                            decoration: BoxDecoration(
                              color: isCurrentInstruction
                                  ? const Color(0xFFEAF2E6)
                                  : Colors.transparent,
                              borderRadius: BorderRadius.circular(14),
                            ),
                            child: ListTile(
                              contentPadding: const EdgeInsets.symmetric(horizontal: 10),
                              leading: CircleAvatar(
                                backgroundColor: isCurrentInstruction
                                    ? FietsRadarApp.forest
                                    : const Color(0xFFEAF2E6),
                                child: Icon(
                                  icon,
                                  color: isCurrentInstruction
                                      ? Colors.white
                                      : FietsRadarApp.forest,
                                ),
                              ),
                              title: Row(
                                children: [
                                  Expanded(
                                    child: Text(
                                      instruction.label,
                                      style: TextStyle(
                                        fontWeight: FontWeight.w800,
                                        color: isCurrentInstruction
                                            ? FietsRadarApp.forest
                                            : Colors.black87,
                                      ),
                                    ),
                                  ),
                                  if (isCurrentInstruction)
                                    const Chip(
                                      label: Text('VOLGENDE'),
                                      visualDensity: VisualDensity.compact,
                                      backgroundColor: Colors.white,
                                      labelStyle: TextStyle(
                                        color: FietsRadarApp.forest,
                                        fontSize: 10,
                                        fontWeight: FontWeight.w900,
                                      ),
                                    ),
                                ],
                              ),
                              subtitle: Text(
                                isCurrentInstruction
                                    ? 'Nog ${formatDistance(_metersToNextInstruction)} tot deze afslag'
                                    : 'Na ${formatDistance(distanceFromStart)} vanaf vertrek',
                              ),
                            ),
                          );
                        },
                      ),
              ),
            ],
          ),
        ),
      ),
      ),
    );
  }

  Widget _buildSettingsView() {
    return SafeArea(
      child: ListView(
        padding: const EdgeInsets.fromLTRB(18, 18, 18, 24),
        children: [
          const Text(
            'Instellingen',
            style: TextStyle(
              fontSize: 25,
              fontWeight: FontWeight.w900,
              color: FietsRadarApp.forest,
            ),
          ),
          const SizedBox(height: 5),
          const Text(
            'Pas je navigatie en fietsveiligheidsmeldingen aan.',
            style: TextStyle(color: Colors.black54),
          ),
          const SizedBox(height: 16),
          Card(
            margin: EdgeInsets.zero,
            child: Column(
              children: [
                SwitchListTile.adaptive(
                  secondary: const Icon(Icons.record_voice_over_rounded,
                      color: FietsRadarApp.forest),
                  title: const Text('Gesproken navigatie',
                      style: TextStyle(fontWeight: FontWeight.w800)),
                  subtitle: const Text(
                    'Schakel gesproken afslagen en routewaarschuwingen in of uit.',
                  ),
                  value: _voiceGuidanceEnabled,
                  onChanged: _setVoiceGuidanceEnabled,
                ),
                const Divider(height: 1, indent: 16, endIndent: 16),
                SwitchListTile.adaptive(
                  secondary: const Icon(Icons.map_outlined,
                      color: FietsRadarApp.forest),
                  title: const Text('Afstand bij meldingen op de kaart',
                      style: TextStyle(fontWeight: FontWeight.w800)),
                  subtitle: const Text(
                    'Toon de afstand tot actieve wegmeldingen binnen één kilometer.',
                  ),
                  value: _showReportDistances,
                  onChanged: _setShowReportDistances,
                ),
                const Divider(height: 1, indent: 16, endIndent: 16),
                SwitchListTile.adaptive(
                  secondary: const Icon(Icons.health_and_safety_rounded,
                      color: FietsRadarApp.forest),
                  title: const Text('Waarschuwingen voor gevaar',
                      style: TextStyle(fontWeight: FontWeight.w800)),
                  subtitle: const Text(
                    'Laat FietsRadar tijdens navigatie waarschuwen voor actieve meldingen in de buurt.',
                  ),
                  value: _nearbySafetyAlertsEnabled,
                  onChanged: _setNearbySafetyAlertsEnabled,
                ),
              ],
            ),
          ),
          const SizedBox(height: 14),
          Card(
            margin: EdgeInsets.zero,
            child: ListTile(
              leading: const Icon(Icons.tune_rounded,
                  color: FietsRadarApp.forest),
              title: const Text('Routevoorkeuren',
                  style: TextStyle(fontWeight: FontWeight.w800)),
              subtitle: Text(
                'Huidig profiel: ${_routeProfiles[_routeProfile] ?? 'Gebalanceerd'}',
              ),
              trailing: const Icon(Icons.chevron_right_rounded),
              onTap: _showRoutePreferences,
            ),
          ),
          const SizedBox(height: 14),
          Card(
            margin: EdgeInsets.zero,
            child: ListTile(
              leading: const Icon(Icons.notifications_active_outlined,
                  color: FietsRadarApp.forest),
              title: const Text('Wegmeldingen',
                  style: TextStyle(fontWeight: FontWeight.w800)),
              subtitle: const Text(
                'Bekijk actieve meldingen, filters en meldingen van andere fietsers.',
              ),
              trailing: const Icon(Icons.chevron_right_rounded),
              onTap: () => setState(() => _selectedTab = 1),
            ),
          ),
          const SizedBox(height: 14),
          const Card(
            margin: EdgeInsets.zero,
            child: Padding(
              padding: EdgeInsets.all(16),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Icon(Icons.privacy_tip_outlined,
                      color: FietsRadarApp.forest),
                  SizedBox(width: 12),
                  Expanded(
                    child: Text(
                      'Privacy: je ritgeschiedenis wordt lokaal op dit toestel bewaard. Je doorlopende GPS-beweging wordt niet met andere fietsers gedeeld.',
                      style: TextStyle(color: Colors.black54, height: 1.4),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildRideView() {
    final route = _route;
    final remainingDistance = route == null
        ? 0.0
        : (_navigating ? _remainingMeters : route.distanceMeters);
    final estimatedRemainingSeconds = route == null
        ? 0.0
        : RouteService.estimateRemainingRouteDuration(
            totalMeters: route.distanceMeters,
            remainingMeters: remainingDistance,
            totalDuration: route.estimatedDuration,
          ).inSeconds.toDouble();
    final remainingDuration = route == null
        ? Duration.zero
        : _navigating
            ? Duration(
                seconds: _arrivalAnnounced
                    ? 0
                    : math.max(1, (estimatedRemainingSeconds / 60).ceil()) * 60,
              )
            : route.estimatedDuration;
    return SafeArea(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(18, 14, 18, 12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text(
              'Mijn rit',
              style: TextStyle(
                fontSize: 25,
                fontWeight: FontWeight.w900,
                color: FietsRadarApp.forest,
              ),
            ),
            const SizedBox(height: 5),
            const Text(
              'Je huidige fietsroute en ritgegevens',
              style: TextStyle(color: Colors.black54),
            ),
            const SizedBox(height: 10),
            Card(
              margin: EdgeInsets.zero,
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 15, vertical: 12),
                child: Row(
                  children: [
                    const Icon(Icons.history_rounded, color: FietsRadarApp.forest),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text('${_rideHistory.length} opgeslagen ritten', style: const TextStyle(fontWeight: FontWeight.w800)),
                          Text(
                            'Totaal ${formatDistance(_rideHistory.fold<double>(0, (total, ride) => total + ride.distanceMeters))} · gemiddelde $_historyAverageSpeedLabel',
                            style: const TextStyle(color: Colors.black54, fontSize: 12),
                          ),
                          Text(
                            'Deze week: ${formatDistance(_rideHistory.where((ride) {
                              final now = DateTime.now();
                              final startOfWeek = DateTime(now.year, now.month, now.day)
                                  .subtract(Duration(days: now.weekday - 1));
                              return !ride.startedAt.isBefore(startOfWeek);
                            }).fold<double>(0, (total, ride) => total + ride.distanceMeters))}',
                            style: const TextStyle(color: Colors.black54, fontSize: 12),
                          ),
                        ],
                      ),
                    ),
                    TextButton(onPressed: _showRideHistory, child: const Text('Bekijken')),
                  ],
                ),
              ),
            ),
            const SizedBox(height: 10),
            if (route == null)
              Expanded(
                child: _emptyState(
                  icon: Icons.route_rounded,
                  title: 'Nog geen route gepland',
                  message:
                      'Zoek een bestemming op de kaart om je fietsroute te berekenen.',
                  buttonLabel: 'Naar de kaart',
                  onPressed: () => setState(() => _selectedTab = 0),
                ),
              )
            else ...[
              Card(
                child: Padding(
                  padding: const EdgeInsets.all(19),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          const Icon(
                            Icons.route_rounded,
                            color: FietsRadarApp.forest,
                          ),
                          const SizedBox(width: 8),
                          const Text(
                            'Geplande fietsroute',
                            style: TextStyle(fontWeight: FontWeight.w800),
                          ),
                          const Spacer(),
                          if (_navigating)
                            Chip(
                              avatar: Icon(Icons.circle, size: 9, color: _ridePaused ? Colors.orange : Colors.green),
                              label: Text(_ridePaused ? 'Gepauzeerd' : 'Actief'),
                              visualDensity: VisualDensity.compact,
                            ),
                        ],
                      ),
                      const SizedBox(height: 15),
                      Text(
                        formatDistance(
                          remainingDistance,
                        ),
                        style: const TextStyle(
                          color: FietsRadarApp.forest,
                          fontWeight: FontWeight.w900,
                          fontSize: 34,
                        ),
                      ),
                      Text(
                        'naar ${_destination?.name ?? 'bestemming'}',
                        style: const TextStyle(color: Colors.black54),
                      ),
                      const Divider(height: 28),
                      _detailRow(
                        Icons.schedule_rounded,
                        'Geschatte reistijd',
                        formatDuration(remainingDuration),
                      ),
                      const SizedBox(height: 12),
                      if (_navigating)
                        _detailRow(
                          Icons.route_rounded,
                          'Afgelegde afstand',
                          formatDistance(_recordedRideMeters),
                        ),
                      if (_navigating) const SizedBox(height: 12),
                      if (_navigating)
                        _detailRow(
                          Icons.pause_circle_outline_rounded,
                          'Ritstatus',
                          _ridePaused ? 'Gepauzeerd' : 'Loopt',
                        ),
                      if (_navigating) const SizedBox(height: 12),
                      _detailRow(
                        Icons.speed_rounded,
                        'Huidige snelheid',
                        _position == null
                            ? 'Geen GPS'
                            : '${_speedKmh.toStringAsFixed(0)} km/u',
                      ),
                      const SizedBox(height: 12),
                      if (_navigating)
                        _detailRow(
                          Icons.speed_rounded,
                          'Gemiddelde snelheid',
                          '${_averageRideSpeedKmh.toStringAsFixed(1).replaceAll('.', ',')} km/u',
                        ),
                      if (_navigating) const SizedBox(height: 12),
                      if (_navigating)
                        _detailRow(
                          Icons.trending_up_rounded,
                          'Topsnelheid',
                          '${_rideMaxSpeedKmh.toStringAsFixed(1).replaceAll('.', ',')} km/u',
                        ),
                      const SizedBox(height: 12),
                      _detailRow(
                        Icons.my_location_rounded,
                        'GPS-status',
                        _position == null ? 'Niet beschikbaar' : 'Verbonden',
                      ),
                    ],
                  ),
                ),
              ),
              const SizedBox(height: 12),
              if (_navigating)
                Row(
                  children: [
                    Expanded(
                      child: FilledButton.icon(
                        onPressed: _ridePaused ? _resumeRide : _pauseRide,
                        icon: Icon(_ridePaused ? Icons.play_arrow_rounded : Icons.pause_rounded),
                        label: Text(_ridePaused ? 'Hervatten' : 'Pauzeren'),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: OutlinedButton.icon(
                        onPressed: _stopNavigation,
                        icon: const Icon(Icons.stop_rounded),
                        label: const Text('Rit beëindigen'),
                      ),
                    ),
                  ],
                ),
              if (_navigating) const SizedBox(height: 8),
              SizedBox(
                width: double.infinity,
                child: OutlinedButton.icon(
                  onPressed: () => _showRouteInstructions(route),
                  icon: const Icon(Icons.format_list_numbered_rounded),
                  label: const Text('Bekijk routebeschrijving'),
                ),
              ),
              const SizedBox(height: 8),
              SizedBox(
                width: double.infinity,
                child: FilledButton.icon(
                  onPressed: () => setState(() => _selectedTab = 0),
                  icon: const Icon(Icons.map_rounded),
                  label: const Text('Toon route op kaart'),
                ),
              ),
              const SizedBox(height: 8),
              SizedBox(
                width: double.infinity,
                child: OutlinedButton.icon(
                  onPressed: () {
                    _stopNavigation();
                    setState(() {
                      _route = null;
                      _destination = null;
                      _rerouting = false;
                      _offRouteUpdates = 0;
                      _instructionCursor = 0;
                      _searchController.clear();
                    });
                  },
                  icon: const Icon(Icons.delete_outline_rounded),
                  label: const Text('Route wissen'),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _detailRow(IconData icon, String label, String value) {
    return Row(
      children: [
        Icon(icon, size: 19, color: Colors.black54),
        const SizedBox(width: 10),
        Expanded(child: Text(label, style: const TextStyle(color: Colors.black54))),
        Text(value, style: const TextStyle(fontWeight: FontWeight.w800)),
      ],
    );
  }

  Widget _emptyState({
    required IconData icon,
    required String title,
    required String message,
    required String buttonLabel,
    required VoidCallback onPressed,
  }) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(20),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Container(
              width: 76,
              height: 76,
              decoration: BoxDecoration(
                color: FietsRadarApp.lime.withValues(alpha: 0.35),
                borderRadius: BorderRadius.circular(25),
              ),
              child: Icon(icon, size: 37, color: FietsRadarApp.forest),
            ),
            const SizedBox(height: 18),
            Text(
              title,
              style: const TextStyle(
                fontSize: 19,
                fontWeight: FontWeight.w900,
              ),
            ),
            const SizedBox(height: 7),
            Text(
              message,
              textAlign: TextAlign.center,
              style: const TextStyle(color: Colors.black54, height: 1.45),
            ),
            const SizedBox(height: 18),
            FilledButton.icon(
              onPressed: onPressed,
              icon: const Icon(Icons.arrow_forward_rounded),
              label: Text(buttonLabel),
            ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: IndexedStack(
        index: _selectedTab,
        children: [
          _buildMapView(),
          _buildReportsView(),
          _buildRideView(),
          _buildSettingsView(),
        ],
      ),
      bottomNavigationBar: NavigationBar(
        selectedIndex: _selectedTab,
        onDestinationSelected: (index) {
          setState(() => _selectedTab = index);
        },
        destinations: const [
          NavigationDestination(
            icon: Icon(Icons.map_outlined),
            selectedIcon: Icon(Icons.map_rounded),
            label: 'Kaart',
          ),
          NavigationDestination(
            icon: Icon(Icons.notifications_none_rounded),
            selectedIcon: Icon(Icons.notifications_rounded),
            label: 'Meldingen',
          ),
          NavigationDestination(
            icon: Icon(Icons.directions_bike_outlined),
            selectedIcon: Icon(Icons.directions_bike_rounded),
            label: 'Mijn rit',
          ),
          NavigationDestination(
            icon: Icon(Icons.settings_outlined),
            selectedIcon: Icon(Icons.settings_rounded),
            label: 'Instellingen',
          ),
        ],
      ),
    );
  }
}
