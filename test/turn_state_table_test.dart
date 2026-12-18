// The whole of [TurnState] as a decision table: every state, every event.
//
// These four flags used to be assigned together from fifteen places in
// `chat_session_runtime.dart`, and most of the chat's stuck-spinner incidents
// were one of those places setting three of them. The table is the contract:
// if a transition's cell changes, this file says so.
import 'package:agenthorde/services/turn_state.dart';
import 'package:flutter_test/flutter_test.dart';

/// Stands a state up in [phase] without replaying the events that got it
/// there, so each row of the table starts from a known place.
TurnState _inPhase(TurnPhase phase, {bool hasActiveTools = false}) {
  final s = TurnState(hasActiveTools: () => hasActiveTools);
  switch (phase) {
    case TurnPhase.idle:
      break;
    case TurnPhase.sending:
      s.claimForSend();
    case TurnPhase.running:
      s
        ..claimForSend()
        ..delivered();
    case TurnPhase.waitingPermission:
      s.hostWaitingPermission();
    case TurnPhase.hostOnly:
      s.handedOffToHost();
    case TurnPhase.promptOpen:
      s
        ..claimForSend()
        ..duplicateRefused(promptStillOpen: true);
  }
  return s;
}

/// One column of the table.
class _Event {
  const _Event(this.name, this.apply, this.to);

  final String name;
  final void Function(TurnState) apply;

  /// Resulting phase per starting phase. Anything not named lands in [to]'s
  /// `null` key, which stands for "from everywhere else".
  final Map<TurnPhase?, TurnPhase> to;
}

const _idle = TurnPhase.idle;
const _sending = TurnPhase.sending;
const _running = TurnPhase.running;
const _waiting = TurnPhase.waitingPermission;
const _hostOnly = TurnPhase.hostOnly;
const _promptOpen = TurnPhase.promptOpen;

final _table = <_Event>[
  // --- taking the turn ---------------------------------------------------
  _Event('claimForSend', (s) => s.claimForSend(), {null: _sending}),
  _Event('promptStarting', (s) => s.promptStarting(), {null: _sending}),
  _Event('retryingDelivery', (s) => s.retryingDelivery(2), {null: _sending}),

  // --- the host answering -------------------------------------------------
  _Event('delivered', (s) => s.delivered(), {null: _running}),
  _Event('hostAcceptedPrompt', (s) => s.hostAcceptedPrompt(), {
    _idle: _idle,
    _sending: _promptOpen,
    _running: _running,
    // The ack overwrites "Waiting for permission" with Thinking.
    _waiting: _running,
    _hostOnly: _hostOnly,
    _promptOpen: _promptOpen,
  }),
  _Event('deferredUntilHostFree', (s) => s.deferredUntilHostFree(), {
    null: _running,
  }),
  _Event('hostRunning', (s) => s.hostRunning(), {
    // A label already describing the work is kept, including the permission
    // one — the host has not said that stopped.
    _waiting: _waiting,
    null: _running,
  }),
  _Event('hostRunningFromTick', (s) => s.hostRunningFromTick(
        waitingPermission: false,
      ), {
    // A tick does not end a delivery; only the host's own ack does.
    _sending: _sending,
    null: _running,
  }),
  _Event('hostRunningFromTick(permission)', (s) => s.hostRunningFromTick(
        waitingPermission: true,
      ), {
    _sending: _sending,
    null: _waiting,
  }),
  _Event('hostWaitingPermission', (s) => s.hostWaitingPermission(), {
    null: _waiting,
  }),
  _Event('permissionRequested', (s) => s.permissionRequested(), {
    // Only a turn that is running can be waiting on an approval; the label on
    // its own does not claim one.
    _idle: _idle,
    _sending: _sending,
    _running: _waiting,
    _waiting: _waiting,
    _hostOnly: _waiting,
    _promptOpen: _waiting,
  }),
  _Event('noteHostActivity', (s) => s.noteHostActivity(), {
    _idle: _running,
    _sending: _sending,
    _running: _running,
    _waiting: _waiting,
    _hostOnly: _running,
    _promptOpen: _promptOpen,
  }),
  _Event('activityLabelChanged', (s) => s.activityLabelChanged('Exploring'), {
    _idle: _idle,
    // A label that is not "sending" means the host is past accepting it.
    _sending: _promptOpen,
    _running: _running,
    _waiting: _running,
    _hostOnly: _hostOnly,
    _promptOpen: _promptOpen,
  }),
  _Event('activityLabelChanged(null)', (s) => s.activityLabelChanged(null), {
    _idle: _idle,
    _sending: _sending,
    _running: _running,
    _waiting: _running,
    _hostOnly: _hostOnly,
    _promptOpen: _promptOpen,
  }),

  // --- the turn ending ----------------------------------------------------
  _Event('hostWentIdle', (s) => s.hostWentIdle(), {
    _idle: _idle,
    // The local prompt is still this device's until it returns.
    _sending: _promptOpen,
    _running: _promptOpen,
    _waiting: _promptOpen,
    _hostOnly: _idle,
    _promptOpen: _promptOpen,
  }),
  _Event('turnComplete', (s) => s.turnComplete(), {
    _idle: _idle,
    _sending: _promptOpen,
    _running: _promptOpen,
    _waiting: _promptOpen,
    _hostOnly: _idle,
    _promptOpen: _promptOpen,
  }),
  _Event('turnReleased', (s) => s.turnReleased(), {
    _idle: _idle,
    // A send in flight is not released by the turn before it ending.
    _sending: _sending,
    _running: _hostOnly,
    _waiting: _waiting,
    _hostOnly: _hostOnly,
    _promptOpen: _idle,
  }),
  _Event('localTurnFinished', (s) => s.localTurnFinished(), {
    _idle: _idle,
    _sending: _idle,
    _running: _hostOnly,
    _waiting: _waiting,
    _hostOnly: _hostOnly,
    _promptOpen: _idle,
  }),
  _Event(
    'sendFinishedHostStillRunning',
    (s) => s.sendFinishedHostStillRunning(),
    {
      _idle: _idle,
      _sending: _promptOpen,
      _running: _running,
      _waiting: _waiting,
      _hostOnly: _hostOnly,
      _promptOpen: _promptOpen,
    },
  ),
  _Event('handedOffToHost', (s) => s.handedOffToHost(), {
    _waiting: _waiting,
    null: _hostOnly,
  }),
  _Event('transportClosed', (s) => s.transportClosed(), {
    _idle: _idle,
    // Still trying to deliver; the composer unlocks on the error, not here.
    _sending: _sending,
    _running: _running,
    _waiting: _running,
    _hostOnly: _hostOnly,
    _promptOpen: _idle,
  }),
  _Event('toolsFinalized(prompt open)', (s) => s.toolsFinalized(
        promptStillOpen: true,
        hadTools: true,
      ), {
    _idle: _idle,
    _sending: _sending,
    _running: _promptOpen,
    _waiting: _promptOpen,
    _hostOnly: _idle,
    _promptOpen: _promptOpen,
  }),
  _Event('toolsFinalized(prompt closed)', (s) => s.toolsFinalized(
        promptStillOpen: false,
        hadTools: true,
      ), {
    _sending: _sending,
    null: _idle,
  }),

  // --- giving up ----------------------------------------------------------
  _Event('sendNotDelivered', (s) => s.sendNotDelivered(), {
    _idle: _idle,
    _sending: _idle,
    // A durable turn from before this send may still be running.
    _running: _hostOnly,
    _waiting: _hostOnly,
    _hostOnly: _hostOnly,
    _promptOpen: _idle,
  }),
  _Event('deliveryFailed', (s) => s.deliveryFailed(), {null: _idle}),
  _Event('duplicateRefused(prompt open)', (s) => s.duplicateRefused(
        promptStillOpen: true,
      ), {
    _idle: _idle,
    _sending: _promptOpen,
    _running: _running,
    _waiting: _waiting,
    _hostOnly: _hostOnly,
    _promptOpen: _promptOpen,
  }),
  _Event('duplicateRefused(prompt closed)', (s) => s.duplicateRefused(
        promptStillOpen: false,
      ), {
    null: _idle,
  }),
  _Event('duplicateRefusedMidSend', (s) => s.duplicateRefusedMidSend(), {
    _idle: _idle,
    _sending: _promptOpen,
    _running: _running,
    _waiting: _waiting,
    _hostOnly: _hostOnly,
    _promptOpen: _promptOpen,
  }),
  _Event('staleRunning', (s) => s.staleRunning(), {null: _idle}),
  _Event('clearBusy', (s) => s.clearBusy(TurnCleared.userUnstuck), {
    null: _idle,
  }),
];

void main() {
  group('the transition table', () {
    for (final event in _table) {
      for (final from in TurnPhase.values) {
        final expected = event.to[from] ?? event.to[null];
        test('$from + ${event.name} → $expected', () {
          final state = _inPhase(from);
          expect(state.phase, from, reason: 'setup');
          event.apply(state);
          expect(state.phase, expected);
        });
      }
    }
  });

  group('what the flags still read as', () {
    test('sending claims the turn and says so', () {
      final s = TurnState(hasActiveTools: () => false)..claimForSend();
      expect(s.promptInFlight, isTrue);
      expect(s.sendingToHost, isTrue);
      expect(s.remoteTurnActive, isFalse);
      expect(s.activityLabel, 'Sending to host…');
      expect(s.isWorking, isTrue);
    });

    test('delivered leaves Thinking up for the host turn', () {
      final s = TurnState(hasActiveTools: () => false)
        ..claimForSend()
        ..delivered();
      expect(s.sendingToHost, isFalse);
      expect(s.promptInFlight, isTrue);
      expect(s.remoteTurnActive, isTrue);
      expect(s.activityLabel, 'Thinking');
    });

    test('the retry says which attempt it is on', () {
      final s = TurnState(hasActiveTools: () => false)..retryingDelivery(3);
      expect(s.activityLabel, 'Retrying delivery (3/3)…');
    });

    test('a running tool names the work', () {
      final s = TurnState(hasActiveTools: () => true)
        ..toolRunning('Exploring 3 files…');
      expect(s.activityLabel, 'Exploring 3 files…');
      expect(s.isWorking, isTrue, reason: 'the tool row holds it up');
    });

    test('a live tool row keeps the chat working with no turn claimed', () {
      // "Exploring 1 file…" when the bridge died: the busy chrome is held by
      // the tool row, not the prompt flags.
      final s = TurnState(hasActiveTools: () => true);
      expect(s.phase, TurnPhase.idle);
      expect(s.isWorking, isTrue);
    });

    test('labelIfUnset does not overwrite a better label', () {
      final s = TurnState(hasActiveTools: () => false)
        ..toolRunning('Reading lib/main.dart')
        ..labelIfUnset('Writing');
      expect(s.activityLabel, 'Reading lib/main.dart');

      final fresh = TurnState(hasActiveTools: () => false)
        ..labelIfUnset('Writing');
      expect(fresh.activityLabel, 'Writing');
    });

    test('finalizing tools under an open prompt shows Thinking', () {
      final s = TurnState(hasActiveTools: () => false)
        ..claimForSend()
        ..delivered()
        ..toolsFinalized(promptStillOpen: true, hadTools: true);
      expect(s.activityLabel, 'Thinking');
      expect(s.promptInFlight, isTrue);
    });

    test('finalizing with no tool row leaves no label', () {
      final s = TurnState(hasActiveTools: () => false)
        ..claimForSend()
        ..delivered()
        ..toolsFinalized(promptStillOpen: true, hadTools: false);
      expect(s.activityLabel, isNull);
      expect(s.promptInFlight, isTrue);
    });
  });

  group('reconnecting sits beside the phase', () {
    test('it suppresses working without touching the turn', () {
      final s = TurnState(hasActiveTools: () => false)
        ..claimForSend()
        ..delivered();
      expect(s.isWorking, isTrue);
      s.reconnecting = true;
      expect(s.isWorking, isFalse, reason: 'nothing can hear the turn finish');
      expect(s.phase, TurnPhase.running, reason: 'the turn itself is unchanged');
      s.reconnectSettled();
      expect(s.isWorking, isTrue);
    });

    test('a policy restart leaves the chrome exactly as it was', () {
      final s = TurnState(hasActiveTools: () => false)
        ..claimForSend()
        ..delivered()
        ..restartingTransport();
      expect(s.reconnecting, isTrue);
      expect(s.remoteTurnActive, isTrue);
      expect(s.activityLabel, 'Thinking');
    });

    test('starting a reconnect drops it', () {
      final s = TurnState(hasActiveTools: () => false)
        ..claimForSend()
        ..delivered()
        ..reconnectStarted();
      expect(s.reconnecting, isTrue);
      expect(s.phase, TurnPhase.idle);
      expect(s.lastClearedBecause, TurnCleared.reconnectStarting);
    });
  });

  group('the host stopping the agent', () {
    test('outlives the turn and the next send', () {
      // The chat says "paused · send to resume" while the next send is
      // already on its way; only delivery clears it.
      final s = TurnState(hasActiveTools: () => false)
        ..noteHostStopped('idle for 15 minutes')
        ..claimForSend();
      expect(s.hostStopped, isTrue);
      expect(s.hostStoppedReason, 'idle for 15 minutes');

      s.clearHostStopped();
      expect(s.hostStopped, isFalse);
      expect(s.hostStoppedReason, isNull);
    });

    test('an activity label right after the stop becomes the reason', () {
      final s = TurnState(hasActiveTools: () => false)
        ..noteHostStopped(null)
        ..activityLabelChanged('Stopped after 15 min idle');
      expect(s.hostStoppedReason, 'Stopped after 15 min idle');
    });

    test('a blank reason is not a reason', () {
      final s = TurnState(hasActiveTools: () => false)..noteHostStopped('   ');
      expect(s.hostStopped, isTrue);
      expect(s.hostStoppedReason, isNull);
    });
  });

  group('the watchdog flags', () {
    test('Stop ignores host running for its grace window', () {
      final s = TurnState(hasActiveTools: () => false);
      expect(s.suppressHostRunning, isFalse);
      s.stopRequested();
      expect(s.suppressHostRunning, isTrue);
      // A send of our own ends the suppression: it is a new turn.
      s.promptStarting();
      expect(s.suppressHostRunning, isFalse);
    });

    test('a host that has never spoken reads as long-silent', () {
      final s = TurnState(hasActiveTools: () => false);
      expect(s.silentFor, const Duration(days: 1));
      s.noteHostActivity();
      expect(s.silentFor.inSeconds, lessThan(2));
    });

    test('stale running is cleared by the next sign of life', () {
      final s = TurnState(hasActiveTools: () => false)..staleRunning();
      expect(s.hostRunningStale, isTrue);
      expect(s.isWorking, isFalse);
      s.noteHostActivity();
      expect(s.hostRunningStale, isFalse);
      expect(s.isWorking, isTrue);
    });

    test('the watchdog is wanted exactly while the chat looks busy', () {
      final s = TurnState(hasActiveTools: () => false);
      expect(s.needsWatchdog, isFalse);
      s.claimForSend();
      expect(s.needsWatchdog, isTrue);
      s.clearBusy(TurnCleared.watchdogSilence);
      expect(s.needsWatchdog, isFalse);
    });
  });
}
