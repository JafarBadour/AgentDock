// A quick mic tap used to latch recording on with no Stop button.
//
// The release handlers were wired as `onPointerUp: !_recordingVoice ? null :
// …`, so a release that landed while the recorder was still starting — a tap,
// or any press shorter than the permission probe — had no handler to run.
// `_startVoiceHold` then finished, saw no pending release, and opened the mic
// against a finger that was long gone. The decision below is what the handler
// runs, and the `starting && !recording` row is the one that was unreachable.
import 'package:agenthorde/features/agents/voice_dictation_controller.dart';
import 'package:flutter_test/flutter_test.dart';

VoiceRelease _release({
  bool starting = false,
  bool recording = false,
  bool cancelArmed = false,
  bool lockArmed = false,
  bool locked = false,
}) => voiceReleaseAction(
  starting: starting,
  recording: recording,
  cancelArmed: cancelArmed,
  lockArmed: lockArmed,
  locked: locked,
);

void main() {
  test('a release while the recorder is still starting is remembered', () {
    // The latch: without this the recorder comes up with nobody holding it.
    expect(_release(starting: true), VoiceRelease.deferRelease);
  });

  test('a release while starting, already slid to cancel, cancels', () {
    expect(
      _release(starting: true, cancelArmed: true),
      VoiceRelease.deferCancel,
    );
  });

  test('a release once recording has begun finishes and transcribes', () {
    expect(_release(recording: true), VoiceRelease.finish);
    // Startup finished before the release landed — not a deferral.
    expect(_release(starting: true, recording: true), VoiceRelease.finish);
  });

  test('sliding left and releasing throws the recording away', () {
    expect(
      _release(recording: true, cancelArmed: true),
      VoiceRelease.cancel,
    );
    // Cancel beats lock when both are somehow armed.
    expect(
      _release(recording: true, cancelArmed: true, lockArmed: true),
      VoiceRelease.cancel,
    );
  });

  test('sliding up and releasing goes hands-free', () {
    expect(_release(recording: true, lockArmed: true), VoiceRelease.lock);
    // Already locked: a stray release must not end the recording.
    expect(_release(recording: true, locked: true), VoiceRelease.lock);
  });

  test('a release with nothing running does nothing', () {
    // The handler is now always wired, so it is reached on every press —
    // including presses that never opened the mic (busy, unavailable).
    expect(_release(), VoiceRelease.ignore);
    expect(_release(cancelArmed: true), VoiceRelease.ignore);
    expect(_release(locked: true), VoiceRelease.ignore);
  });
}
