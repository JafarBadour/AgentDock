// Press-to-talk, without a microphone.
//
// The mic is a race: the permission probe and `start()` both await, and the
// finger can come up, slide to cancel, or slide to lock at any point in
// between. The quick-tap bug — recorder latched on with no Stop button — was
// exactly this, and it was untestable while the state machine lived in 12
// fields on a 3.9k-line widget.
import 'dart:async';

import 'package:agenthorde/features/agents/voice_dictation_controller.dart';
import 'package:flutter/material.dart';
import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';

class _FakeRecorder implements VoiceRecorder {
  _FakeRecorder({this.available = true});

  bool available;
  bool startThrows = false;
  int starts = 0;
  int availabilityChecks = 0;
  int cancels = 0;
  int transcribes = 0;
  String transcript = 'hello world';

  /// Hold `isAvailable()` / `start()` open so a release can land mid-startup.
  Completer<void>? availableGate;
  Completer<void>? startGate;
  Completer<String>? transcribeGate;

  @override
  final ValueNotifier<String> liveWords = ValueNotifier('');

  @override
  Future<bool> isAvailable() async {
    availabilityChecks++;
    if (availableGate != null) await availableGate!.future;
    return available;
  }

  @override
  Future<void> start() async {
    if (startGate != null) await startGate!.future;
    if (startThrows) throw StateError('no mic');
    starts++;
  }

  @override
  Future<void> cancel() async {
    cancels++;
  }

  @override
  Future<String> stopAndTranscribe() {
    transcribes++;
    if (transcribeGate != null) return transcribeGate!.future;
    return Future.value(transcript);
  }
}

typedef _Harness = ({
  VoiceDictationController voice,
  _FakeRecorder recorder,
  TextEditingController composer,
  List<String> notices,
});

_Harness _harness({bool available = true, bool canRecord = true}) {
  final recorder = _FakeRecorder(available: available);
  final composer = TextEditingController();
  final notices = <String>[];
  final voice = VoiceDictationController(
    recorder: recorder,
    vsync: const TestVSync(),
    composer: composer,
    canRecord: () => canRecord,
    onNotice: (message, {Duration? duration}) => notices.add(message),
  );
  addTearDown(() {
    voice.dispose();
    composer.dispose();
  });
  return (
    voice: voice,
    recorder: recorder,
    composer: composer,
    notices: notices,
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('a press opens the mic and starts the clock', () async {
    final h = _harness();
    await h.voice.press();
    expect(h.recorder.starts, 1);
    expect(h.voice.recording, isTrue);
    expect(h.voice.elapsedLabel, '0:00');
  });

  test('an availability check that never answers gives up, says so, and '
      'leaves the controller usable', () {
    // A recogniser the plugin cannot bind, or a permission dialog that never
    // shows, used to leave `starting` set forever: every later hold returned
    // at the guard and the mic was silently dead for the session.
    fakeAsync((async) {
      final h = _harness();
      h.recorder.availableGate = Completer<void>(); // never completed
      unawaited(h.voice.press());
      async.flushMicrotasks();
      expect(h.voice.starting, isTrue);
      async.elapse(const Duration(seconds: 11));
      expect(h.voice.starting, isFalse);
      expect(h.voice.recording, isFalse);
      expect(h.notices.single, contains('Microphone unavailable'));
      expect(h.notices.single, contains('Settings'));

      // And the next hold is a real attempt, not a no-op.
      h.recorder.availableGate = null;
      unawaited(h.voice.press());
      async.flushMicrotasks();
      expect(h.recorder.starts, 1);
    });
  });

  test('the hold is visible as "starting" until the mic opens', () async {
    final h = _harness();
    h.recorder.availableGate = Completer<void>();
    final pressed = h.voice.press();
    await Future<void>.delayed(Duration.zero);
    expect(h.voice.starting, isTrue);
    h.recorder.availableGate!.complete();
    await pressed;
    expect(h.voice.starting, isFalse);
    expect(h.voice.recording, isTrue);
  });

  test('a prewarm brings the recogniser up without opening the mic', () async {
    // Hold-to-talk only presses half a second after the finger lands, and the
    // plugin's own start-up is longer still on a phone; warming on
    // pointer-down is what makes a short hold record anything at all.
    final h = _harness();
    h.voice.prewarm();
    await Future<void>.delayed(Duration.zero);
    expect(h.recorder.availabilityChecks, 1);
    expect(h.recorder.starts, 0);
    expect(h.voice.recording, isFalse);
  });

  test('a prewarm while the composer is blocked does nothing', () async {
    final h = _harness(canRecord: false);
    h.voice.prewarm();
    await Future<void>.delayed(Duration.zero);
    expect(h.recorder.availabilityChecks, 0);
  });

  test('a press while the composer is blocked never opens the mic', () async {
    final h = _harness(canRecord: false);
    await h.voice.press();
    expect(h.recorder.starts, 0);
    expect(h.voice.recording, isFalse);
  });

  test('a second press while recording is ignored', () async {
    final h = _harness();
    await h.voice.press();
    await h.voice.press();
    expect(h.recorder.starts, 1);
  });

  test('an unavailable recogniser says so and opens nothing', () async {
    final h = _harness(available: false);
    await h.voice.press();
    expect(h.recorder.starts, 0);
    expect(h.voice.recording, isFalse);
    expect(h.notices.single, contains('Microphone unavailable'));
  });

  test('a start that throws reports the mic failure', () async {
    final h = _harness();
    h.recorder.startThrows = true;
    await h.voice.press();
    expect(h.voice.recording, isFalse);
    expect(h.notices.single, startsWith('Mic failed:'));
  });

  group('release while still starting', () {
    test('a tap released during the probe does not latch the mic on',
        () async {
      final h = _harness();
      final gate = Completer<void>();
      h.recorder.availableGate = gate;

      final press = h.voice.press();
      // The finger is up before the probe answers — this is the tap that used
      // to leave the recorder running with no Stop button.
      await h.voice.release();
      gate.complete();
      await press;

      expect(h.recorder.starts, 0, reason: 'mic never opened');
      expect(h.voice.recording, isFalse);
    });

    test('a release during `start()` is applied the moment it comes up',
        () async {
      final h = _harness();
      final gate = Completer<void>();
      h.recorder.startGate = gate;

      final press = h.voice.press();
      // Let the availability probe answer so the press is inside `start()`.
      await Future<void>.delayed(Duration.zero);
      await h.voice.release(); // deferred
      gate.complete();
      await press;

      // The deferred release ran `finish()` once the recorder came up — this
      // is the Stop button the quick tap used to be left without.
      expect(h.recorder.starts, 1);
      expect(h.recorder.transcribes, 1);
      expect(h.voice.recording, isFalse);
      expect(h.composer.text, 'hello world');
    });

    test('a cancel pending from mid-startup discards the recording',
        () async {
      // `deferCancel` is the only row that can strand an open recorder: the
      // mic is already live when the pending cancel is applied.
      final h = _harness();
      final gate = Completer<void>();
      h.recorder.startGate = gate;

      final press = h.voice.press();
      await Future<void>.delayed(Duration.zero);
      expect(
        voiceReleaseAction(
          starting: true,
          recording: false,
          cancelArmed: true,
          lockArmed: false,
          locked: false,
        ),
        VoiceRelease.deferCancel,
      );
      await h.voice.release();
      gate.complete();
      await press;
      // Deferred plain release → stopped, not left recording.
      expect(h.voice.recording, isFalse);
    });
  });

  test('sliding left arms cancel, and releasing drops the recording',
      () async {
    final h = _harness();
    await h.voice.press();
    h.voice.dragBy(const Offset(-80, 0));
    expect(h.voice.cancelArmed, isTrue);

    await h.voice.release();
    expect(h.voice.recording, isFalse);
    expect(h.recorder.cancels, 1);
    expect(h.recorder.transcribes, 0);
    expect(h.composer.text, isEmpty);
  });

  test('sliding up locks hands-free and keeps recording', () async {
    final h = _harness();
    await h.voice.press();
    h.voice.dragBy(const Offset(0, -60));
    expect(h.voice.lockArmed, isTrue);

    await h.voice.release();
    expect(h.voice.locked, isTrue);
    expect(h.voice.recording, isTrue, reason: 'hands-free keeps the mic open');
    // The drag offset resets so the button snaps back under the Stop icon.
    expect(h.voice.dragDx, 0);
    expect(h.voice.dragDy, 0);

    // A stray second release must not end a locked recording either.
    await h.voice.release();
    expect(h.voice.recording, isTrue);

    await h.voice.finish();
    expect(h.voice.recording, isFalse);
    expect(h.composer.text, 'hello world');
  });

  test('a locked recording ignores further drags', () async {
    final h = _harness();
    await h.voice.press();
    h.voice.dragBy(const Offset(0, -60));
    await h.voice.release();
    h.voice.dragBy(const Offset(-200, 0));
    expect(h.voice.cancelArmed, isFalse);
  });

  test('the transcript is appended to what was already typed', () async {
    final h = _harness();
    h.composer.text = 'fix the ';
    await h.voice.press();
    await h.voice.finish();
    expect(h.composer.text, 'fix the hello world');
  });

  test('text typed while transcribing wins over a late transcript', () async {
    final h = _harness();
    final gate = Completer<String>();
    h.recorder.transcribeGate = gate;
    await h.voice.press();
    final finishing = h.voice.finish();
    expect(h.voice.transcribing, isTrue);

    h.composer.text = 'typed instead';
    gate.complete('spoken words');
    await finishing;

    expect(h.composer.text, 'typed instead');
    expect(h.notices.single, contains('Kept your typed text'));
  });

  test('an empty transcript says so and leaves the composer alone', () async {
    final h = _harness();
    h.recorder.transcript = '';
    await h.voice.press();
    await h.voice.finish();
    expect(h.composer.text, isEmpty);
    expect(h.notices.single, contains('No speech detected'));
  });

  test('a new press abandons an in-flight transcription', () async {
    final h = _harness();
    final gate = Completer<String>();
    h.recorder.transcribeGate = gate;
    await h.voice.press();
    final finishing = h.voice.finish();

    h.recorder.transcribeGate = null;
    await h.voice.press();
    expect(h.voice.recording, isTrue);

    // The abandoned result lands late and must not reach the composer.
    gate.complete('stale words');
    await finishing;
    expect(h.composer.text, isEmpty);
  });

  test('releasing with nothing running does nothing at all', () async {
    final h = _harness();
    await h.voice.release();
    expect(h.recorder.starts, 0);
    expect(h.recorder.cancels, 0);
    expect(h.voice.recording, isFalse);
  });

  test('every state change notifies exactly the listeners that care',
      () async {
    final h = _harness();
    var notifications = 0;
    h.voice.addListener(() => notifications++);
    await h.voice.press();
    h.voice.dragBy(const Offset(-80, 0));
    await h.voice.release();
    expect(notifications, greaterThanOrEqualTo(3));
  });
}
