import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:speech_to_text/speech_to_text.dart';

import '../data/secure/safe_log.dart';
import '../data/secure/secure_store.dart';
import 'dictation_transcript.dart';

/// Hold-to-talk mic using **on-device** speech recognition (fast; no Gemini).
///
/// Gemini upload was routinely slower than the UI's 3s budget, so the mic now
/// uses the platform recognizer (`speech_to_text`) and returns as soon as you
/// release. [SecureStore] language preference is still used as a locale hint.
class GcpSpeechService {
  GcpSpeechService(this._store);

  final SecureStore _store;
  final SpeechToText _speech = SpeechToText();

  bool _ready = false;
  bool _recording = false;
  String? _lastError;

  /// Across recogniser sessions — see [DictationTranscript].
  final DictationTranscript _transcript = DictationTranscript();

  /// Locale chosen for this hold, reused when a session is restarted.
  String? _localeId;

  /// Sessions in a row that ended with nothing heard. A recogniser that keeps
  /// dying (error, no service) must not be restarted forever.
  int _emptySessions = 0;
  static const _maxEmptySessions = 3;

  bool get isRecording => _recording;

  /// What the recognizer has heard so far in this hold, updated as each
  /// partial lands — so the words appear while you speak instead of all at
  /// once on release. Reset when the next hold starts.
  final ValueNotifier<String> liveWords = ValueNotifier('');

  /// Mic no longer needs a cloud key — native STT is enough.
  Future<bool> hasApiKey() => isAvailable();

  Future<bool> isAvailable() async {
    try {
      return await _ensureReady();
    } catch (e) {
      SafeLog.d('speech init failed', e);
      return false;
    }
  }

  Future<bool> hasMicPermission() async {
    return _ensureReady();
  }

  /// The plugin's last reported error, for a notice that names the cause.
  String? get lastError => _lastError;

  /// One initialise at a time, and never forever.
  ///
  /// Hold-to-talk warms the recogniser on pointer-down and presses half a
  /// second later, so two `initialize()` calls could overlap; the plugin
  /// answers one and the other could wait indefinitely. And an initialise
  /// that never completes (a recogniser it cannot bind, a permission dialog
  /// that never shows) used to leave the controller "starting" with no
  /// notice — the hold did nothing, silently.
  Future<bool>? _initInFlight;

  Future<bool> _ensureReady() {
    if (_ready) return Future.value(true);
    return _initInFlight ??= _initialize().whenComplete(() {
      _initInFlight = null;
    });
  }

  Future<bool> _initialize() async {
    _lastError = null;
    bool ok;
    try {
      ok = await _speech
          .initialize(
            onError: (e) {
              _lastError = e.errorMsg;
              SafeLog.d('speech error', e.errorMsg);
            },
            onStatus: _onStatus,
          )
          .timeout(const Duration(seconds: 8));
    } on TimeoutException {
      _lastError = 'the speech recogniser did not answer';
      ok = false;
    }
    SafeLog.event(
      'speech.init',
      fields: {'ok': ok, if (!ok) 'error': _lastError},
    );
    _ready = ok;
    return ok;
  }

  /// Start listening; partial results accumulate until [stopAndTranscribe].
  Future<void> start() async {
    if (_recording) return;
    final ok = await _ensureReady();
    if (!ok) {
      throw StateError(
        _lastError == null || _lastError!.isEmpty
            ? 'Speech recognition is not available on this device.'
            : 'Speech recognition unavailable: $_lastError',
      );
    }

    final language = await _store.readGcpSpeechLanguage();
    _transcript.clear();
    liveWords.value = '';
    _emptySessions = 0;
    _recording = true;

    // Prefer the saved BCP-47 code when the OS exposes it.
    String? localeId;
    try {
      final locales = await _speech.locales();
      final want = language.toLowerCase();
      for (final loc in locales) {
        final id = loc.localeId.toLowerCase();
        if (id == want || id.startsWith(want.split('-').first)) {
          localeId = loc.localeId;
          break;
        }
      }
    } catch (e) {
      SafeLog.d('speech locales failed', e);
    }
    _localeId = localeId;

    await _listen();
  }

  /// One recogniser session. Restarted by [_onStatus] while the user is
  /// still holding, because the recogniser ends sessions on its own.
  Future<void> _listen() {
    return _speech.listen(
      onResult: (result) {
        if (result.finalResult) {
          _transcript.onFinal(result.recognizedWords);
        } else {
          _transcript.onPartial(result.recognizedWords);
        }
        if (result.recognizedWords.trim().isNotEmpty) _emptySessions = 0;
        liveWords.value = _transcript.text;
      },
      listenOptions: SpeechListenOptions(
        localeId: _localeId,
        listenFor: const Duration(minutes: 2),
        pauseFor: const Duration(seconds: 8),
        partialResults: true,
        cancelOnError: true,
        listenMode: ListenMode.dictation,
        // Prefer OS recognizer (on-device when available, network otherwise).
        // Still far faster than uploading WAV to Gemini.
        onDevice: false,
      ),
    );
  }

  /// The recogniser's lifecycle. `done` / `notListening` arrive whenever a
  /// session ends — silence, the two-minute cap, an internal limit — and
  /// used to be the point where a long paragraph silently stopped being
  /// heard. While the user is still recording, commit what the session said
  /// and start another; give up only after several sessions in a row heard
  /// nothing, which is a recogniser that is failing, not a pause.
  void _onStatus(String status) {
    SafeLog.d('speech status: $status');
    final ended =
        status == SpeechToText.doneStatus ||
        status == SpeechToText.notListeningStatus;
    if (!ended || !_recording) return;
    final hadWords = _transcript.current.trim().isNotEmpty;
    _transcript.onSessionEnded();
    liveWords.value = _transcript.text;
    if (!hadWords) _emptySessions++;
    final restart = _emptySessions < _maxEmptySessions;
    SafeLog.event(
      'speech.session_end',
      fields: {'restart': restart, 'emptySessions': _emptySessions},
    );
    if (!restart) return;
    // A beat for the engine to release the mic before it is asked again.
    unawaited(
      Future<void>.delayed(const Duration(milliseconds: 250), () async {
        if (!_recording || _speech.isListening) return;
        try {
          await _listen();
        } catch (e) {
          SafeLog.event('speech.restart_failed', error: e);
        }
      }),
    );
  }

  /// Stop listening and return the recognized text (may be empty).
  Future<String> stopAndTranscribe() async {
    if (!_recording) return _transcript.text;
    // Cleared first: the `done` this stop produces must not restart a session.
    _recording = false;
    try {
      await _speech.stop();
    } catch (e) {
      SafeLog.d('speech stop failed', e);
    }
    // Brief settle so a final partial can land.
    await Future<void>.delayed(const Duration(milliseconds: 120));
    _transcript.onSessionEnded();
    return _transcript.text;
  }

  /// Cancel without keeping the transcript.
  Future<void> cancel() async {
    if (!_recording && !_speech.isListening) {
      _transcript.clear();
      liveWords.value = '';
      return;
    }
    _recording = false;
    _transcript.clear();
    liveWords.value = '';
    try {
      await _speech.cancel();
    } catch (e) {
      SafeLog.d('speech cancel failed', e);
    }
  }

  /// The end of [words] that fits a preview: dictation grows at the tail,
  /// so that is the part worth seeing. Cut on a word when one is near.
  static String tailForPreview(String words, {int maxChars = 160}) {
    final t = words.trim();
    if (t.length <= maxChars) return t;
    final cut = t.substring(t.length - maxChars);
    final space = cut.indexOf(' ');
    return '…${space > 0 && space < 40 ? cut.substring(space + 1) : cut}';
  }

  static String userFacingMessage(Object error) {
    final raw = error.toString();
    const prefix = 'Bad state: ';
    if (raw.startsWith(prefix)) return raw.substring(prefix.length);
    return raw;
  }

  Future<void> dispose() async {
    await cancel();
  }
}

/// Legacy Gemini response parser (unit tests).
@visibleForTesting
String extractGeminiTranscript(String responseBody) {
  final decoded = jsonDecode(responseBody);
  if (decoded is! Map) return '';
  final candidates = decoded['candidates'];
  if (candidates is! List || candidates.isEmpty) {
    final feedback = decoded['promptFeedback'];
    if (feedback is Map) {
      final reason = feedback['blockReason']?.toString();
      if (reason != null && reason.isNotEmpty) {
        throw StateError('Speech blocked by Gemini ($reason).');
      }
    }
    return '';
  }
  final first = candidates.first;
  if (first is! Map) return '';
  final content = first['content'];
  if (content is! Map) return '';
  final parts = content['parts'];
  if (parts is! List) return '';
  final buf = StringBuffer();
  for (final part in parts) {
    if (part is! Map) continue;
    if (part['thought'] == true) continue;
    final text = part['text'];
    if (text is String) buf.write(text);
  }
  return buf.toString();
}
