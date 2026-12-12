import 'package:flutter_tts/flutter_tts.dart';

class SpeechService {
  final FlutterTts _tts = FlutterTts();
  bool _ready = false;

  Future<void> initialize() async {
    if (_ready) return;

    // Speech engines differ between Android devices. A missing Dutch voice or
    // unsupported tuning option must not disable navigation guidance entirely.
    try {
      await _tts.setLanguage('nl-NL');
    } catch (_) {
      // Continue with the device's default speech language.
    }

    // Prefer a Dutch female voice when Android exposes one. The exact voice
    // catalogue depends on the speech engine installed on the user's phone.
    try {
      final voices = await _tts.getVoices;
      if (voices is List) {
        final dutchVoices = voices.where((voice) {
          if (voice is! Map) return false;
          final locale = (voice['locale'] ?? '').toString().toLowerCase();
          return locale == 'nl-nl' || locale.startsWith('nl-');
        }).toList();
        Map? preferred;
        for (final voice in dutchVoices) {
          final details = voice.entries
              .map((entry) => '${entry.key} ${entry.value}')
              .join(' ')
              .toLowerCase();
          if (details.contains('female') ||
              details.contains('feminine') ||
              details.contains('vrouw')) {
            preferred = voice;
            break;
          }
        }
        if (preferred != null) {
          await _tts.setVoice(
            preferred.map((key, value) =>
                MapEntry(key.toString(), value.toString())),
          );
        }
      }
    } catch (_) {
      // Keep Android's default voice if voice discovery is unavailable.
    }

    try {
      await _tts.setSpeechRate(0.46);
    } catch (_) {}
    try {
      await _tts.setPitch(1.08);
    } catch (_) {}
    try {
      await _tts.setVolume(1.0);
    } catch (_) {}
    try {
      await _tts.awaitSpeakCompletion(true);
    } catch (_) {}
    _ready = true;
  }

  Future<void> announce(String message) async {
    try {
      await initialize();
      await _tts.stop();
      await _tts.speak(message);
    } catch (_) {
      // A device speech-engine failure must not interrupt GPS navigation.
    }
  }

  Future<void> stop() async {
    try {
      await _tts.stop();
    } catch (_) {}
  }

  Future<void> dispose() => stop();
}
