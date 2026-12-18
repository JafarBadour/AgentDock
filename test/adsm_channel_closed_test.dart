import 'package:agenthorde/services/ssh_service.dart';
import 'package:flutter_test/flutter_test.dart';

/// A reconnect used to leave "Bad state: ADSM channel closed" painted in red
/// over a chat that was live again: `ChatScreen._bindRuntime` copied the
/// runtime's transient error into screen-local sticky state and never cleared
/// it. The fix turns on one predicate — [isTransientBridgeErrorText] — which
/// decides both whether the banner is cleared on reconnect and whether a
/// genuine failure is allowed to stick. That predicate is what these tests
/// pin.
///
/// Not covered here: the `runtime.reconnecting || !runtime.closed` guard that
/// calls it. It lives in a closure inside the private `_bindRuntime` of a
/// private `State` class (`chat_screen.dart:442-453`) with no test-visible
/// seam, and a previous version of this file "tested" it by re-declaring the
/// same `if` over local variables — which asserted nothing about the app (it
/// also produced the tree's only `unnecessary_null_comparison` warning,
/// because with `const closed = false` the compiler could see both operands
/// were constant). Extracting the guard means editing `lib/`; until that
/// happens the honest coverage is the predicate, both ways round.
void main() {
  group('transient bridge errors', () {
    test('Bad state: ADSM channel closed is transient', () {
      final err = StateError('ADSM channel closed');
      expect(err.toString(), contains('Bad state: ADSM channel closed'));
      expect(classifySshFailure(err), SshFailureKind.network);
      expect(isTransientBridgeError(err), isTrue);
      expect(
        isTransientBridgeErrorText('Bad state: ADSM channel closed'),
        isTrue,
      );
    });

    test('FIFO not attached is transient', () {
      expect(isTransientBridgeErrorText('FIFO not attached'), isTrue);
      expect(
        isTransientBridgeErrorText('RuntimeError: agent FIFO recycled'),
        isTrue,
      );
    });

    test('a real failure is not transient, so the banner still sticks', () {
      // The other half of the contract. If these ever read as transient, a
      // reconnect would silently wipe the only notice the user gets that the
      // host rejected them or the agent is not installed — the banner would
      // clear and the chat would look fine while nothing works.
      for (final text in <String>[
        'Permission denied (publickey,password)',
        'No such file or directory',
        'agent: command not found',
        'Host key verification failed',
      ]) {
        expect(
          isTransientBridgeErrorText(text),
          isFalse,
          reason: '"$text" must survive a reconnect, not be cleared as flap',
        );
      }
    });

    test('no error at all is not a transient error', () {
      expect(isTransientBridgeErrorText(''), isFalse);
      expect(isTransientBridgeErrorText('   '), isFalse);
    });
  });
}
