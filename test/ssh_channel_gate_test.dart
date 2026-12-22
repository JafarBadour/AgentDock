import 'dart:async';

import 'package:agenthorde/services/adsm_version.dart';
import 'package:agenthorde/services/ssh_service.dart';
import 'package:agenthorde/services/ssh_tunnel_service.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('SshChannelGate', () {
    test('run caps concurrency at the limit', () async {
      final gate = SshChannelGate(2);
      var active = 0;
      var peak = 0;
      final release = <Completer<void>>[];

      Future<void> body() async {
        active++;
        peak = peak > active ? peak : active;
        final done = Completer<void>();
        release.add(done);
        await done.future;
        active--;
      }

      final runs = [gate.run(body), gate.run(body), gate.run(body)];
      await Future<void>.delayed(Duration.zero);
      expect(active, 2, reason: 'third call must wait for a slot');

      for (var i = 0; i < 3; i++) {
        while (release.length <= i) {
          await Future<void>.delayed(Duration.zero);
        }
        release[i].complete();
        await Future<void>.delayed(Duration.zero);
      }
      await Future.wait(runs);
      expect(peak, 2);
    });

    test('tryAcquire holds a slot until released, then refuses', () {
      // Long-lived channels (a PTY sign-in, a ProxyJump tunnel) take a slot
      // without a body, and must be told "no" rather than queueing behind
      // agent traffic — the caller opens its own connection instead.
      final gate = SshChannelGate(2);

      expect(gate.tryAcquire(), isTrue);
      expect(gate.tryAcquire(), isTrue);
      expect(gate.saturated, isTrue);
      expect(gate.tryAcquire(), isFalse);

      gate.release();
      expect(gate.saturated, isFalse);
      expect(gate.tryAcquire(), isTrue);
    });

    test('releasing a long-lived slot wakes a queued run', () async {
      final gate = SshChannelGate(1);
      expect(gate.tryAcquire(), isTrue);

      var ran = false;
      final queued = gate.run(() async {
        ran = true;
      });
      await Future<void>.delayed(Duration.zero);
      expect(ran, isFalse);

      gate.release();
      await queued;
      expect(ran, isTrue);
    });

    test('release never drives the count below zero', () {
      final gate = SshChannelGate(1);
      gate.release();
      gate.release();
      expect(gate.tryAcquire(), isTrue);
      expect(gate.tryAcquire(), isFalse);
    });
  });

  group('ReconnectWindow', () {
    test('allows the first few drops, then stops on its own', () {
      var now = DateTime(2026, 12, 18, 9);
      final w = ReconnectWindow(
        limit: 3,
        window: const Duration(minutes: 5),
        clock: () => now,
      );

      for (var i = 0; i < 3; i++) {
        expect(w.allowed, isTrue);
        w.record();
        now = now.add(const Duration(seconds: 30));
      }
      // A successful reconnect in between used to zero the counter, so this
      // was never reached and a flapping link reconnected forever.
      expect(w.allowed, isFalse);
    });

    test('the window rolls, so an hour later is a fresh budget', () {
      var now = DateTime(2026, 12, 18, 9);
      final w = ReconnectWindow(
        limit: 3,
        window: const Duration(minutes: 5),
        clock: () => now,
      );
      for (var i = 0; i < 3; i++) {
        w.record();
      }
      expect(w.allowed, isFalse);

      now = now.add(const Duration(minutes: 6));
      expect(w.allowed, isTrue);
    });

    test('a user-initiated start forgives the window', () {
      final w = ReconnectWindow(limit: 1);
      w.record();
      expect(w.allowed, isFalse);

      w.reset();
      expect(w.allowed, isTrue);
    });
  });

  group('ADSM version ceiling', () {
    test('a host ahead of the app is flagged but never blocking', () {
      expect(adsmVersionAhead('0.7.20', '0.7.19'), isTrue);
      expect(adsmVersionAhead('0.8.0', '0.7.19'), isTrue);
      // Still "meets" — the wire stays compatible, so nothing is refused.
      expect(adsmVersionMeets('0.7.20', '0.7.19'), isTrue);
    });

    test('equal or older is not ahead', () {
      expect(adsmVersionAhead('0.7.19', '0.7.19'), isFalse);
      expect(adsmVersionAhead('0.7.18', '0.7.19'), isFalse);
      expect(adsmVersionAhead(null, '0.7.19'), isFalse);
      expect(adsmVersionAhead('', '0.7.19'), isFalse);
    });
  });
}
