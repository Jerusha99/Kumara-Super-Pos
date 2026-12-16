import 'package:flutter/foundation.dart';
import 'package:flutter_tts/flutter_tts.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../core/utils/greeting.dart';

/// Owns the spoken welcome that plays once when the system opens, the spoken
/// farewell when it closes, and the on/off choice for both.
///
/// Deliberately best-effort: every platform call is wrapped, so a PC with no
/// voice engine, no audio device, or the plugin missing simply opens in
/// silence instead of throwing. The preference is stored in
/// [SharedPreferences] (not the shop database) so no schema migration is
/// needed on an existing live shop install.
class VoiceGreetingProvider extends ChangeNotifier {
  factory VoiceGreetingProvider() => _instance;

  VoiceGreetingProvider._internal();

  static final VoiceGreetingProvider _instance =
      VoiceGreetingProvider._internal();

  static const String _prefKey = 'voiceGreetingEnabled';

  bool _enabled = true;
  FlutterTts? _tts;

  bool get isEnabled => _enabled;
  bool get isAvailable => defaultTargetPlatform != TargetPlatform.windows;

  Future<void> init() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      _enabled = prefs.getBool(_prefKey) ?? true;
    } catch (_) {
      _enabled = true;
    }
    notifyListeners();
  }

  Future<void> setEnabled(bool value) async {
    _enabled = value;
    notifyListeners();
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(_prefKey, value);
    } catch (_) {
      // A failed preference write must never break the POS.
    }
    if (!value) {
      await stop();
    }
  }

  Future<void> toggle() => setEnabled(!_enabled);

  /// Speaks [text] once. Does nothing — and never throws — when the welcome is
  /// switched off or when this PC cannot speak.
  ///
  /// The written text is passed through [forSpeech] so the shop's name is said
  /// the way the shopkeeper says it.
  Future<void> greet(String text) async {
    if (!isAvailable || !_enabled || text.trim().isEmpty) {
      return;
    }
    try {
      await _greetInner(text).timeout(const Duration(seconds: 5));
    } catch (_) {
      // No voice installed / no audio device / plugin missing / hung: stay silent.
    }
  }

  Future<void> _greetInner(String text) async {
    final tts = await _prepare();
    await tts.speak(forSpeech(text));
  }

  /// Speaks [text] and completes only once the speech has finished.
  ///
  /// Used for the farewell on close, where the caller must know when it is
  /// safe to shut the window down. Still never throws.
  Future<void> sayAndWait(String text) async {
    if (!isAvailable || !_enabled || text.trim().isEmpty) {
      return;
    }
    try {
      final tts = await _prepare();
      await tts.awaitSpeakCompletion(true);
      await tts.speak(forSpeech(text));
    } catch (_) {
      // Staying silent beats holding the window open.
    }
  }

  /// Creates (once) and configures the engine, ready for a single utterance.
  Future<FlutterTts> _prepare() async {
    final tts = _tts ??= FlutterTts();
    await tts.setVolume(1.0);
    await tts.setPitch(1.0);
    await tts.setSpeechRate(0.5); // calm and unhurried
    await tts.setLanguage('en-US');
    await tts.stop();
    return tts;
  }

  /// Stops any welcome that is still speaking (e.g. when switched off).
  Future<void> stop() async {
    if (!isAvailable) return;
    try {
      await _tts?.stop();
    } catch (_) {
      // Ignore: stopping an idle engine is harmless.
    }
  }
}
