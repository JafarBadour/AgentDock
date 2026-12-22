import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../data/secure/safe_log.dart';
import '../../services/gcp_speech_service.dart';

/// What a mic-button release should do, given where the recorder is.
///
/// Separated from the widget because the bug it fixes is invisible in the
/// widget: the release handler used to be wired only while `_recordingVoice`,
/// so a tap released *during* startup had no handler to run at all and the
/// recorder came up latched on, with no Stop button anywhere.
@visibleForTesting
enum VoiceRelease {
  /// Nothing is running — the press never opened the mic.
  ignore,

  /// The recorder is still starting: remember the release and apply it when
  /// it comes up.
  deferRelease,

  /// As [deferRelease], but the finger had already slid into the cancel zone.
  deferCancel,

  /// Throw the recording away.
  cancel,

  /// Hands-free: keep recording until Stop.
  lock,

  /// Stop and transcribe.
  finish,
}

/// Decide what a mic release means. Pure — see [VoiceRelease].
@visibleForTesting
VoiceRelease voiceReleaseAction({
  required bool starting,
  required bool recording,
  required bool cancelArmed,
  required bool lockArmed,
  required bool locked,
}) {
  if (starting && !recording) {
    return cancelArmed ? VoiceRelease.deferCancel : VoiceRelease.deferRelease;
  }
  if (!recording) return VoiceRelease.ignore;
  if (cancelArmed) return VoiceRelease.cancel;
  if (lockArmed || locked) return VoiceRelease.lock;
  return VoiceRelease.finish;
}

/// The slice of the speech service press-to-talk needs.
///
/// Declared here rather than in `services/` so the state machine below can be
/// driven in a unit test — the real recorder needs a microphone, a network
/// round-trip and a platform channel, none of which say anything about which
/// of press / release / lock / cancel won a race.
abstract class VoiceRecorder {
  Future<bool> isAvailable();
  Future<void> start();
  Future<String> stopAndTranscribe();
  Future<void> cancel();

  /// Words recognised so far in the current recording.
  ValueListenable<String> get liveWords;
}

/// [VoiceRecorder] backed by the real Google speech service.
class GcpVoiceRecorder implements VoiceRecorder {
  GcpVoiceRecorder(this._speech);

  final GcpSpeechService _speech;

  @override
  Future<bool> isAvailable() => _speech.isAvailable();

  @override
  Future<void> start() => _speech.start();

  @override
  Future<String> stopAndTranscribe() => _speech.stopAndTranscribe();

  @override
  Future<void> cancel() => _speech.cancel();

  /// Why the recogniser refused, when the plugin said.
  String? get lastError => _speech.lastError;

  @override
  ValueListenable<String> get liveWords => _speech.liveWords;
}

/// How the composer tells the user what the mic just did.
///
/// A snackbar in the app; a recorded line in a test.
typedef VoiceNotice = void Function(String message, {Duration? duration});

/// Telegram-style press-to-talk dictation for the chat composer.
///
/// Owns every `_voice*` field the chat screen used to carry, so the race the
/// 2026-12-18 review found — a tap released during the permission probe
/// latching the recorder on — can be tested without a microphone.
class VoiceDictationController extends ChangeNotifier {
  VoiceDictationController({
    required VoiceRecorder recorder,
    required TickerProvider vsync,
    required TextEditingController composer,
    required bool Function() canRecord,
    required VoiceNotice onNotice,
  }) : _recorder = recorder,
       _composer = composer,
       _canRecord = canRecord,
       _onNotice = onNotice,
       pulse = AnimationController(
         vsync: vsync,
         duration: const Duration(milliseconds: 700),
       );

  final VoiceRecorder _recorder;
  final TextEditingController _composer;

  /// Whether a press may open the mic at all (not mid-send, provider usable).
  final bool Function() _canRecord;
  final VoiceNotice _onNotice;

  /// Drives the recording dot and the mic button's colour.
  final AnimationController pulse;

  static const cancelThreshold = -72.0;
  static const lockThreshold = -56.0;

  /// Telegram-style: recording continues after finger-up until stop.
  bool _locked = false;
  bool _cancelArmed = false;
  bool _lockArmed = false;
  double _dragDx = 0;
  double _dragDy = 0;
  DateTime? _startedAt;
  Timer? _tick;
  int _elapsedSec = 0;
  bool _starting = false;
  bool _releasePending = false;
  bool _cancelPending = false;
  bool _recording = false;
  bool _transcribing = false;
  bool _disposed = false;

  /// Bumped when a new transcription starts or is abandoned so late results drop.
  int _transcribeEpoch = 0;

  bool get recording => _recording;
  bool get transcribing => _transcribing;

  /// Between the hold registering and the mic actually opening. Shown, so a
  /// hold is never a second of nothing.
  bool get starting => _starting;
  bool get locked => _locked;
  bool get cancelArmed => _cancelArmed;
  bool get lockArmed => _lockArmed;
  double get dragDx => _dragDx;
  double get dragDy => _dragDy;
  int get elapsedSeconds => _elapsedSec;

  /// Words recognised so far, for the preview under the recording row.
  ValueListenable<String> get liveWords => _recorder.liveWords;

  String get elapsedLabel {
    final m = _elapsedSec ~/ 60;
    final s = _elapsedSec % 60;
    return '${m.toString().padLeft(1, '0')}:${s.toString().padLeft(2, '0')}';
  }

  void _notify() {
    if (_disposed) return;
    notifyListeners();
  }

  /// Bring the recogniser up without recording.
  ///
  /// Hold-to-talk only calls [press] once the long press is recognised, half
  /// a second after the finger lands; on a phone the plugin's initialise and
  /// permission check can take another second or two, so a short hold used
  /// to end before anything was audible or visible — "nothing happens". The
  /// composer calls this on pointer-down, so by the time the hold registers
  /// the recorder is ready and [press] is instant. Idempotent and silent.
  void prewarm() {
    if (!_canRecord() || _recording || _starting || _disposed) return;
    unawaited(
      _recorder.isAvailable().catchError((Object e) {
        SafeLog.d('voice prewarm failed', e);
        return false;
      }),
    );
  }

  Future<void> press() async {
    final canRecord = _canRecord();
    SafeLog.event(
      'voice.press',
      fields: {
        'canRecord': canRecord,
        'recording': _recording,
        'starting': _starting,
      },
    );
    if (!canRecord || _recording || _starting) return;
    // New recording abandons any in-flight transcription.
    if (_transcribing) {
      _transcribeEpoch++;
      _transcribing = false;
      _notify();
    }
    // Armed before the first await, not after `recorder.start()`: a quick tap
    // released during the permission probe used to leave no record of the
    // release at all, so the recorder came up to a finger that was already
    // gone and latched on with no Stop button anywhere.
    _starting = true;
    _releasePending = false;
    _cancelPending = false;
    _notify();
    try {
      // Bounded: an availability check that never answers used to leave this
      // controller "starting" forever, so every later hold returned at the
      // guard above and the mic was dead for the rest of the session.
      final available = await _recorder
          .isAvailable()
          .timeout(const Duration(seconds: 10), onTimeout: () => false);
      SafeLog.event('voice.available', fields: {'available': available});
      if (_disposed) return;
      if (!available) {
        final recorder = _recorder;
        final reason = recorder is GcpVoiceRecorder ? recorder.lastError : null;
        _onNotice(
          reason == null || reason.isEmpty
              ? 'Microphone unavailable. Allow the microphone for AgentHorde '
                    'in Android Settings → Apps, then hold again.'
              : 'Microphone unavailable ($reason). Allow the microphone for '
                    'AgentHorde in Android Settings → Apps, then hold again.',
          duration: const Duration(seconds: 6),
        );
        return;
      }
      // Released (or dragged to cancel) while we were asking — don't open the
      // mic at all.
      if (_cancelPending || _releasePending) {
        _cancelPending = false;
        _releasePending = false;
        return;
      }
      await _recorder.start();
      if (_disposed) {
        await _recorder.cancel();
        return;
      }
      if (_cancelPending) {
        await _recorder.cancel();
        _cancelPending = false;
        _releasePending = false;
        return;
      }
      HapticFeedback.mediumImpact();
      _tick?.cancel();
      _recording = true;
      _locked = false;
      _cancelArmed = false;
      _lockArmed = false;
      _dragDx = 0;
      _dragDy = 0;
      _startedAt = DateTime.now();
      _elapsedSec = 0;
      _notify();
      unawaited(pulse.repeat(reverse: true));
      _tick = Timer.periodic(const Duration(seconds: 1), (_) {
        if (_disposed || _startedAt == null) return;
        _elapsedSec = DateTime.now().difference(_startedAt!).inSeconds;
        _notify();
      });
      if (_releasePending) {
        _releasePending = false;
        await release();
      }
    } catch (e) {
      SafeLog.event('voice.start_failed', error: e);
      if (!_disposed) {
        _onNotice('Mic failed: ${GcpSpeechService.userFacingMessage(e)}');
      }
    } finally {
      _starting = false;
      _notify();
    }
  }

  void dragBy(Offset delta) {
    if (!_recording || _locked) return;
    _dragDx = (_dragDx + delta.dx).clamp(-160.0, 24.0);
    _dragDy = (_dragDy + delta.dy).clamp(-120.0, 24.0);
    final cancel = _dragDx <= cancelThreshold;
    final lock = !cancel && _dragDy <= lockThreshold;
    if (cancel != _cancelArmed) {
      HapticFeedback.selectionClick();
    } else if (lock != _lockArmed) {
      HapticFeedback.selectionClick();
    }
    _cancelArmed = cancel;
    _lockArmed = lock;
    _notify();
  }

  Future<void> release() async {
    final action = voiceReleaseAction(
      starting: _starting,
      recording: _recording,
      cancelArmed: _cancelArmed,
      lockArmed: _lockArmed,
      locked: _locked,
    );
    switch (action) {
      case VoiceRelease.ignore:
        return;
      case VoiceRelease.deferCancel:
        _releasePending = true;
        _cancelPending = true;
        return;
      case VoiceRelease.deferRelease:
        _releasePending = true;
        return;
      case VoiceRelease.cancel:
        await cancelRecording();
        return;
      case VoiceRelease.lock:
        if (!_locked) {
          HapticFeedback.lightImpact();
          _locked = true;
          _lockArmed = false;
          _cancelArmed = false;
          _dragDx = 0;
          _dragDy = 0;
          _notify();
        }
        return;
      case VoiceRelease.finish:
        await finish();
        return;
    }
  }

  Future<void> cancelRecording() async {
    if (!_recording) return;
    _tick?.cancel();
    pulse.stop();
    pulse.value = 0;
    _recording = false;
    _locked = false;
    _cancelArmed = false;
    _lockArmed = false;
    _dragDx = 0;
    _dragDy = 0;
    _startedAt = null;
    _elapsedSec = 0;
    _notify();
    HapticFeedback.heavyImpact();
    try {
      await _recorder.cancel();
    } catch (e) {
      SafeLog.d('voice cancel failed', e);
    }
  }

  Future<void> finish() async {
    if (!_recording || _transcribing) return;
    _tick?.cancel();
    pulse.stop();
    pulse.value = 0;
    final epoch = ++_transcribeEpoch;
    final baseline = _composer.text;
    _recording = false;
    _locked = false;
    _cancelArmed = false;
    _lockArmed = false;
    _dragDx = 0;
    _dragDy = 0;
    _startedAt = null;
    _transcribing = true;
    _notify();
    HapticFeedback.lightImpact();
    try {
      final text = await _recorder.stopAndTranscribe().timeout(
        const Duration(seconds: 2),
        onTimeout: () => throw TimeoutException('Speech-to-text timed out'),
      );
      if (_disposed || epoch != _transcribeEpoch) return;
      // User typed while we waited — their text wins; drop the transcript.
      if (_composer.text != baseline) {
        _onNotice(
          'Kept your typed text (skipped late transcript).',
          duration: const Duration(seconds: 2),
        );
        return;
      }
      if (text.isEmpty) {
        _onNotice('No speech detected — try again.');
      } else {
        _composer.text = baseline.trim().isEmpty
            ? text
            : '${baseline.trim()} $text';
        _composer.selection = TextSelection.collapsed(
          offset: _composer.text.length,
        );
      }
    } on TimeoutException {
      SafeLog.d('voice transcribe timed out (>3s)');
      if (!_disposed && epoch == _transcribeEpoch) {
        _onNotice('Transcription took too long — type your message instead.');
      }
    } catch (e) {
      SafeLog.d('voice transcribe failed', e);
      if (!_disposed && epoch == _transcribeEpoch) {
        _onNotice(GcpSpeechService.userFacingMessage(e));
      }
    } finally {
      if (!_disposed && epoch == _transcribeEpoch) {
        _transcribing = false;
        _elapsedSec = 0;
        _notify();
      }
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _tick?.cancel();
    pulse.dispose();
    if (_recording) {
      unawaited(_recorder.cancel());
    }
    super.dispose();
  }
}
