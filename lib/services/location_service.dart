import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:geolocator/geolocator.dart';

class LocationService {
  static const MethodChannel _permissionChannel =
      MethodChannel('nl.fietsradar/permissions');

  /// Requests the Android 13+ notification permission used by the ongoing
  /// foreground-navigation notification. Older Android versions need no prompt.
  Future<bool> requestNotificationPermission() async {
    if (defaultTargetPlatform != TargetPlatform.android) return true;
    try {
      return await _permissionChannel.invokeMethod<bool>(
            'requestNotificationPermission',
          ) ??
          false;
    } on PlatformException {
      return false;
    } on MissingPluginException {
      return false;
    }
  }

  Future<Position> determinePosition() async {
    final serviceEnabled = await Geolocator.isLocationServiceEnabled();
    if (!serviceEnabled) {
      throw Exception('Zet de GPS-locatie van je telefoon aan.');
    }

    var permission = await Geolocator.checkPermission();
    if (permission == LocationPermission.denied) {
      permission = await Geolocator.requestPermission();
    }

    if (permission == LocationPermission.denied) {
      throw Exception('Geef FietsRadar toestemming om je locatie te gebruiken.');
    }

    if (permission == LocationPermission.deniedForever) {
      throw Exception(
        'Locatietoestemming is permanent geweigerd. Pas dit aan bij de Android-appinstellingen.',
      );
    }

    return Geolocator.getCurrentPosition(
      locationSettings: const LocationSettings(
        accuracy: LocationAccuracy.bestForNavigation,
        timeLimit: Duration(seconds: 20),
      ),
    );
  }

  /// Uses Android's native location stream for frequent, precise updates.
  /// Navigation opts into a foreground service so tracking can continue
  /// when the screen is off; ordinary map tracking stays foreground-only.
  Stream<Position> watchPosition({
    bool keepAliveInBackground = false,
  }) {
    if (defaultTargetPlatform == TargetPlatform.android) {
      return Geolocator.getPositionStream(
        locationSettings: AndroidSettings(
          accuracy: LocationAccuracy.bestForNavigation,
          distanceFilter: 0,
          intervalDuration: const Duration(seconds: 1),
          foregroundNotificationConfig: keepAliveInBackground
              ? const ForegroundNotificationConfig(
                  notificationTitle: 'FietsRadar · Navigatie actief',
                  notificationText:
                      'Je GPS-route wordt bijgehouden. Open FietsRadar om de navigatie te stoppen.',
                  notificationChannelName: 'FietsRadar navigatie',
                  enableWakeLock: true,
                  setOngoing: true,
                )
              : null,
        ),
      );
    }

    return Geolocator.getPositionStream(
      locationSettings: const LocationSettings(
        accuracy: LocationAccuracy.bestForNavigation,
        distanceFilter: 0,
      ),
    );
  }
}
