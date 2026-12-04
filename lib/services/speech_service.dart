import 'package:flutter_tts/flutter_tts.dart';

class SpeechService {
  final FlutterTts _tts = FlutterTts();
  bool _ready = false;

  Future<void> initialize() async {
    if (_ready) return;
    await _tts.setLanguage('nl-NL');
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
      // Keep Android's default Dutch voice if voice discovery is unavailable.
    }
    await _tts.setSpeechRate(0.46);
    await _tts.setPitch(1.08);
    await _tts.setVolume(1.0);
    await _tts.awaitSpeakCompletion(true);
    _ready = true;
  }

  Future<void> announce(String message) async {
    await initialize();
    await _tts.stop();
    await _tts.speak(message);
  }

  Future<void> stop() => _tts.stop();

  Future<void> dispose() => _tts.stop();
}
