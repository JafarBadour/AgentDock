// The retry numbers, on their own and with a clock the test owns.
//
// `reconnect_backoff_test` drives the same rules through a live runtime and a
// real timer; these pin the arithmetic, which is the part that was wrong when
// one host logged in 16 times in 14 minutes.
import 'dart:math';

import 'package:agenthorde/services/adsm_client.dart';
import 'package:agenthorde/services/chat_session_runtime.dart';
import 'package:agenthorde/services/reconnect_policy.dart';
import 'package:flutter_test/flutter_test.dart';

/// No jitter, so a delay is exactly the step it claims to be.
const _plain = ReconnectPolicy(
  maxAttempts: 10,
  firstBackoff: Duration(seconds: 1),
  maxBackoff: Duration(seconds: 30),
  jitter: Duration.zero,
  stableAfter: Duration(seconds: 60),
);

void main() {
  group('backoff', () {
    test('doubles from the first step', () {
      expect(_plain.backoffFor(0), const Duration(seconds: 1));
      expect(_plain.backoffFor(1), const Duration(seconds: 2));
      expect(_plain.backoffFor(2), const Duration(seconds: 4));
      expect(_plain.backoffFor(3), const Duration(seconds: 8));
      expect(_plain.backoffFor(4), const Duration(seconds: 16));
    });

    test('stops doubling at the ceiling', () {
      expect(_plain.backoffFor(5), const Duration(seconds: 30));
      expect(_plain.backoffFor(9), const Duration(seconds: 30));
    });

    test('an absurd attempt count still gives a sane delay', () {
      // The shift is clamped: an unclamped `1 << 64` wraps to a negative
      // delay, which a Timer treats as "right now" — the storm again.
      expect(_plain.backoffFor(1000), const Duration(seconds: 30));
    });

    test('jitter spreads chats on the same host', () {
      const jittered = ReconnectPolicy(
        maxAttempts: 10,
        firstBackoff: Duration(seconds: 1),
        maxBackoff: Duration(seconds: 30),
        jitter: Duration(milliseconds: 400),
        stableAfter: Duration(seconds: 60),
      );
      final delays = {
        for (var seed = 0; seed < 20; seed++)
          jittered.backoffFor(0, random: Random(seed)).inMilliseconds,
      };
      expect(delays.length, greaterThan(1), reason: 'not in lockstep');
      for (final ms in delays) {
        expect(ms, greaterThanOrEqualTo(1000));
        expect(ms, lessThan(1400));
      }
    });

    test('a flat policy has no doubling to do', () {
      // The pool's quiet period: the caller is a user waiting for a chat.
      expect(
        ReconnectPolicy.bridgeAcquire.backoffFor(3),
        ReconnectPolicy.bridgeAcquire.backoffFor(0),
      );
    });
  });

  group('giving up', () {
    test('ten failures is a ceiling, not an infinite loop', () {
      expect(_plain.exhausted(9), isFalse);
      expect(_plain.exhausted(10), isTrue);
      expect(_plain.exhausted(11), isTrue);
    });
  });

  group('staying connected', () {
    // Connecting is not succeeding. A bridge that died seconds after
    // attaching used to reset the attempt counter anyway, so the backoff
    // never grew and the ceiling was never reached.
    final opened = DateTime(2026, 1, 1, 12);

    test('a bridge that dies early earns no credit', () {
      expect(
        _plain.heldLongEnough(
          since: opened,
          now: opened.add(const Duration(seconds: 59)),
        ),
        isFalse,
      );
    });

    test('one that holds the window does', () {
      expect(
        _plain.heldLongEnough(
          since: opened,
          now: opened.add(const Duration(seconds: 60)),
        ),
        isTrue,
      );
    });
  });

  group('waking an unfocused chat', () {
    test('only for work, and only once', () {
      expect(
        _plain.mayWakeUnfocused(wakeSpent: false, hasWork: true),
        isTrue,
      );
      expect(
        _plain.mayWakeUnfocused(wakeSpent: true, hasWork: true),
        isFalse,
        reason: 'a switched-off host is not dialled forever',
      );
      expect(
        _plain.mayWakeUnfocused(wakeSpent: false, hasWork: false),
        isFalse,
      );
    });
  });

  group('the two users of the policy', () {
    test('the chat runtime reads its numbers from it', () {
      expect(ChatSessionRuntime.maxReconnectAttempts, 10);
      expect(ChatSessionRuntime.stableAfter, const Duration(seconds: 60));

      ChatSessionRuntime.stableAfter = const Duration(milliseconds: 40);
      addTearDown(
        () => ChatSessionRuntime.stableAfter = const Duration(seconds: 60),
      );
      expect(
        ReconnectPolicy.chatBridge.stableAfter,
        const Duration(milliseconds: 40),
      );
      expect(
        ReconnectPolicy.chatBridge.maxAttempts,
        10,
        reason: 'overriding one number leaves the rest alone',
      );
    });

    test('the bridge pool reads its cap and quiet period from it', () {
      expect(AdsmBridgePool.maxAcquireLogins, 3);
      expect(AdsmBridgePool.acquireRetryDelay, const Duration(milliseconds: 500));

      AdsmBridgePool.maxAcquireLogins = 2;
      AdsmBridgePool.acquireRetryDelay = const Duration(milliseconds: 40);
      addTearDown(() {
        AdsmBridgePool.maxAcquireLogins = 3;
        AdsmBridgePool.acquireRetryDelay = const Duration(milliseconds: 500);
      });

      expect(ReconnectPolicy.bridgeAcquire.maxAttempts, 2);
      expect(
        ReconnectPolicy.bridgeAcquire.backoffFor(0),
        const Duration(milliseconds: 40),
      );
    });
  });
}
