/// Why the busy chrome was cleared. One value per site that clears it, so a
/// transition reads as the thing that happened rather than as four
/// assignments, and so the log of how a chat went quiet is in the type.
enum TurnCleared {
  /// A fresh transport took over; the host's own status may re-assert it.
  transportReplaced,

  /// The user tapped Retry / reconnect while the chrome was still up.
  userResynced,

  /// The host's own tick says idle / dead / error.
  hostIdle,

  /// The ACP resume id was gone; the session is being rebuilt without it.
  acpSessionGone,

  /// Reconnect is starting — stop advertising Exploring/tools meanwhile.
  reconnectStarting,

  /// Reconnect gave up (attempts exhausted, fatal SSH, host switched off).
  /// Nothing is left that could ever clear the chrome, so it goes now.
  reconnectGaveUp,

  /// Force run is taking the turn over by hand.
  forceRunTakingOver,

  /// The watchdog found a sticky `remoteTurnActive` with nothing behind it.
  watchdogStuckTurn,

  /// The watchdog ran out of patience with total silence.
  watchdogSilence,

  /// The bridge is closed or the host has not ticked — contact is lost.
  lostHostContact,

  /// The watchdog cancelled a prompt that was going nowhere.
  watchdogUnstuckPrompt,

  /// The user tapped Stop / unstick.
  userUnstuck,
}

/// Where a chat stands, as one state instead of four booleans set together
/// from fifteen places.
///
/// The state is the triple (local prompt in flight, host turn active, delivery
/// in flight) plus the activity label; [phase] is the reading of it that the
/// UI and the tests speak in. Nothing outside this class assigns to the
/// triple: every site that used to is a named transition below, keyed on the
/// current state where the original code read it.
///
/// The transition table ([phase] on the left, event across the top) is in
/// `test/turn_state_table_test.dart`, which asserts every cell.
///
/// Three things sit *beside* the phase rather than inside it, because the code
/// they drive has always been able to coexist with any phase:
///
///  * [reconnecting] — a bridge is being rebuilt. It suppresses [isWorking]
///    whatever the phase is, and a policy restart sets it without touching the
///    chrome at all.
///  * [hostStopped] / [hostStoppedReason] — the host stopped the *agent*
///    (almost always the 15-minute idle reaper). It outlives the turn: the
///    chat still says "paused · send to resume" while the next send is already
///    on its way, and only delivery clears it.
///  * [hostRunningStale] — the host says `running` but has produced nothing
///    for [ChatSessionRuntime.staleRunningAfter]. Shown as idle, which is a
///    phase of its own only in the sense that the chrome is down.
class TurnState {
  TurnState({required bool Function() hasActiveTools})
    : _hasActiveTools = hasActiveTools;

  /// Live tool rows hold the busy chrome up on their own, so [isWorking] has
  /// to ask the transcript. Injected rather than read, because the transcript
  /// is not this class's to know about.
  final bool Function() _hasActiveTools;

  static const sendingLabel = 'Sending to host…';
  static const thinkingLabel = 'Thinking';
  static const workingOnHostLabel = 'Working on host…';
  static const waitingPermissionLabel = 'Waiting for permission';

  /// How long the host's `running` is ignored after the user presses Stop. A
  /// tick in flight from before the cancel must not put the chrome back.
  static const stopGrace = Duration(seconds: 20);

  bool _promptInFlight = false;
  bool _remoteTurnActive = false;
  bool _sendingToHost = false;
  String? _activityLabel;

  /// A local prompt owns the turn.
  bool get promptInFlight => _promptInFlight;

  /// Turn was handed to the durable host after the phone disconnected.
  bool get remoteTurnActive => _remoteTurnActive;

  /// User message is on its way to ADSM (before host ack).
  bool get sendingToHost => _sendingToHost;

  /// Cursor-style activity label from ADSM (`Thinking`, tool name, …).
  String? get activityLabel => _activityLabel;

  /// True while a silent reconnect is pending or running.
  bool reconnecting = false;

  /// The host stopped this agent and said so — almost always the 15-minute
  /// idle reaper.
  ///
  /// Without this the chat read as `live` while the agent was gone: `dead`
  /// was handled in the same branch as `idle` ("the turn finished"), which
  /// clears the busy chrome, and the only thing left for the status line to
  /// say was that the SSH bridge is still open. The bridge being up says
  /// nothing about the agent. The host even sends a reason; it was dropped
  /// because the label only renders while streaming.
  bool hostStopped = false;

  /// What the host said when it stopped the agent, for the status line.
  String? hostStoppedReason;

  /// The host still says `running`, but nothing has come out of the agent for
  /// a long time. Shown as idle; see `_showIdleForStaleRunning`.
  bool hostRunningStale = false;

  /// When set, ignore host `running` status until this time (user pressed
  /// Stop).
  DateTime? _ignoreHostRunningUntil;

  /// Last sign of life from the host, for the busy watchdog's thresholds.
  DateTime? lastHostActivityAt;

  bool get suppressHostRunning {
    final until = _ignoreHostRunningUntil;
    return until != null && DateTime.now().isBefore(until);
  }

  /// How long the host has been silent; a day when it has never spoken, so a
  /// chat with no activity at all is treated as long-stale rather than fresh.
  Duration get silentFor => lastHostActivityAt == null
      ? const Duration(days: 1)
      : DateTime.now().difference(lastHostActivityAt!);

  /// The reading of the state the UI and the tests speak in.
  TurnPhase get phase {
    if (_sendingToHost) return TurnPhase.sending;
    if (_activityLabel == waitingPermissionLabel &&
        (_promptInFlight || _remoteTurnActive)) {
      return TurnPhase.waitingPermission;
    }
    if (_remoteTurnActive) {
      return _promptInFlight ? TurnPhase.running : TurnPhase.hostOnly;
    }
    if (_promptInFlight) return TurnPhase.promptOpen;
    return TurnPhase.idle;
  }

  /// True while a local prompt is in flight, the host is still producing, or
  /// any tool call is still pending/running — so the UI stays on "working"
  /// through long tool chains, not only while text is streaming.
  bool get isWorking =>
      !reconnecting &&
      (_sendingToHost ||
          _promptInFlight ||
          _remoteTurnActive ||
          _hasActiveTools());

  /// Whether anything still needs the busy watchdog watching it.
  bool get needsWatchdog => isWorking;

  // --- Sending -------------------------------------------------------------

  /// Take the turn before a send's first `await`, from either drain or the
  /// composer. Synchronous on purpose: see `claimTurnForDrain`.
  void claimForSend() {
    _promptInFlight = true;
    _sendingToHost = true;
    _activityLabel = sendingLabel;
  }

  /// A prompt body is starting. Same claim, plus the two things only the send
  /// path knows: the host does not own this turn yet, and a Stop from before
  /// it is no longer in force.
  void promptStarting() {
    _remoteTurnActive = false;
    _ignoreHostRunningUntil = null;
    _promptInFlight = true;
    _sendingToHost = true;
    _activityLabel = sendingLabel;
    lastHostActivityAt = DateTime.now();
  }

  /// Delivery attempt [attempt] of 3.
  void retryingDelivery(int attempt) {
    _sendingToHost = true;
    _activityLabel = 'Retrying delivery ($attempt/3)…';
  }

  /// The send returned and the host has the message. Leave Thinking up until
  /// turn_complete / idle clears it. Pair with [clearHostStopped] and
  /// [noteHostActivity] — the host is demonstrably alive.
  void delivered() {
    _sendingToHost = false;
    _activityLabel = thinkingLabel;
    _promptInFlight = true;
    _remoteTurnActive = true;
  }

  /// The host acked the prompt over the event stream.
  void hostAcceptedPrompt() {
    _sendingToHost = false;
    _activityLabel = thinkingLabel;
  }

  /// The send failed before the host could have started anything — a closed
  /// bridge, a transport error. The host turn flag is left alone: a durable
  /// turn from before this send may still be running.
  void sendNotDelivered() {
    _promptInFlight = false;
    _sendingToHost = false;
    _activityLabel = null;
  }

  /// The send failed in transit; nothing local or remote owns the turn now.
  void deliveryFailed() {
    _sendingToHost = false;
    _promptInFlight = false;
    _remoteTurnActive = false;
  }

  /// Delivered, but the host was still on the previous turn, so the message
  /// went back on the queue and this device waits.
  void deferredUntilHostFree() {
    _remoteTurnActive = true;
    _promptInFlight = true;
    _sendingToHost = false;
    _activityLabel = workingOnHostLabel;
  }

  /// The host already ran this message. It is delivered, so the retry chrome
  /// goes — but nothing new is coming, so do not claim Thinking.
  ///
  /// [promptStillOpen] is the session's own `session/prompt`: while that is
  /// open the turn is genuinely still this device's, and only the delivery
  /// flag may be dropped.
  void duplicateRefused({required bool promptStillOpen}) {
    _sendingToHost = false;
    if (promptStillOpen) return;
    _promptInFlight = false;
    _remoteTurnActive = false;
    _activityLabel = null;
  }

  /// The refusal arrived while the send was still awaiting its reply.
  void duplicateRefusedMidSend() {
    _sendingToHost = false;
  }

  /// The local await finished with the turn still running on the host.
  void sendFinishedHostStillRunning() {
    _sendingToHost = false;
  }

  /// The local prompt returned and nothing is running behind it.
  void localTurnFinished() {
    _sendingToHost = false;
    _promptInFlight = false;
  }

  /// The bridge went with the app's background handoff; the durable host keeps
  /// the turn, so the chrome stays up with no local prompt behind it.
  void handedOffToHost() {
    _remoteTurnActive = true;
    _promptInFlight = false;
    _sendingToHost = false;
  }

  // --- What the host says --------------------------------------------------

  /// The host is on a turn — from a tick or a `running`/`starting` status.
  /// A label already describing the work (a tool name) is kept.
  void hostRunning() {
    hostRunningStale = false;
    _sendingToHost = false;
    _remoteTurnActive = true;
    _promptInFlight = true;
    _activityLabel = _activityLabel?.isNotEmpty == true
        ? _activityLabel
        : workingOnHostLabel;
  }

  /// The host is on a turn, and this is the first thing we have heard about
  /// it, so the label is stated rather than kept.
  void hostRunningFromTick({required bool waitingPermission}) {
    hostRunningStale = false;
    _remoteTurnActive = true;
    _promptInFlight = true;
    _activityLabel = waitingPermission
        ? waitingPermissionLabel
        : workingOnHostLabel;
  }

  /// The host stopped to ask for a tool approval.
  void hostWaitingPermission() {
    _sendingToHost = false;
    _remoteTurnActive = true;
    _promptInFlight = true;
    _activityLabel = waitingPermissionLabel;
  }

  /// This device is being asked for the approval.
  void permissionRequested() {
    _activityLabel = waitingPermissionLabel;
  }

  /// `idle` / `dead` / `error` from the host: the host is done, even if some
  /// tool rows never got a terminal status. [promptInFlight] is left to the
  /// caller, which clears it only once no tool row is holding it.
  void hostWentIdle() {
    _sendingToHost = false;
    _remoteTurnActive = false;
    _activityLabel = null;
  }

  /// `end_turn`. Same shape as [hostWentIdle]: clearing [promptInFlight] here
  /// while a local await is open lets a new send race ahead.
  void turnComplete() {
    _sendingToHost = false;
    _remoteTurnActive = false;
    _activityLabel = null;
  }

  /// The turn ended with no tool row and no open prompt holding it, so the
  /// local claim goes too. Pairs with [hostWentIdle] / [turnComplete].
  void turnReleased() {
    _promptInFlight = false;
  }

  /// A `running` the host cannot back with any recent event. Not an idle: the
  /// queue is left alone and nothing is told to the host; only what the user
  /// sees changes.
  void staleRunning() {
    _sendingToHost = false;
    _remoteTurnActive = false;
    _promptInFlight = false;
    _activityLabel = null;
    hostRunningStale = true;
  }

  /// Any sign of life from the host. Re-asserts the turn if this device had
  /// already given up on it.
  void noteHostActivity() {
    lastHostActivityAt = DateTime.now();
    hostRunningStale = false;
    if (!_promptInFlight) {
      _promptInFlight = true;
      _remoteTurnActive = true;
    }
  }

  /// ADSM's activity chip changed. A label that is not "sending" means the
  /// host is past accepting the message, so delivery is over.
  void activityLabelChanged(String? label) {
    final next = label == null || label.isEmpty ? null : label;
    if (hostStopped && next != null) {
      // The host explains an idle stop through an activity label right after
      // the status. Keep it; it is the best wording we have.
      hostStoppedReason = next;
    }
    _activityLabel = next;
    if (next != null && _sendingToHost && next != sendingLabel) {
      _sendingToHost = false;
    }
  }

  /// First output of a phase names it, without overwriting a better label.
  void labelIfUnset(String label) => _activityLabel ??= label;

  /// A running tool names the work (and, for a delegate, who is doing it).
  void toolRunning(String label) => _activityLabel = label;

  /// Tool rows that will never get a terminal status were closed by hand.
  /// A still-open prompt keeps the turn, but shows Thinking rather than a
  /// phantom tool.
  void toolsFinalized({required bool promptStillOpen, required bool hadTools}) {
    _remoteTurnActive = false;
    _activityLabel = null;
    if (!promptStillOpen) {
      _promptInFlight = false;
    } else if (hadTools) {
      _activityLabel = thinkingLabel;
    }
  }

  /// The event stream closed. Unlock the composer immediately — a hanging
  /// prompt would otherwise keep the spinner up while reconnect runs
  /// underneath — but not a turn the durable host still owns.
  void transportClosed() {
    if (_promptInFlight && !_remoteTurnActive) _promptInFlight = false;
    _activityLabel = null;
  }

  // --- Clearing, reconnecting, stopping ------------------------------------

  /// Why the chrome last came down, for diagnostics and for the table test.
  TurnCleared? lastClearedBecause;

  /// Drop the busy chrome. [because] is the site; the effect is the same
  /// everywhere, and saying which one it was is the point.
  void clearBusy(TurnCleared because) {
    lastClearedBecause = because;
    _remoteTurnActive = false;
    _promptInFlight = false;
    _sendingToHost = false;
    _activityLabel = null;
  }

  /// A bridge is being rebuilt. The chrome goes with it; the host's status can
  /// re-assert the turn once there is something to hear it on.
  void reconnectStarted() {
    reconnecting = true;
    clearBusy(TurnCleared.reconnectStarting);
  }

  /// Reconnect is over, one way or another.
  void reconnectSettled() => reconnecting = false;

  /// A policy / model restart recycles the host on purpose; the chrome is left
  /// exactly as it was, because the turn is not what changed.
  void restartingTransport() => reconnecting = true;

  /// The user pressed Stop. Host `running` is ignored for [stopGrace] so a
  /// tick from before the cancel cannot put the chrome back.
  void stopRequested() {
    _ignoreHostRunningUntil = DateTime.now().add(stopGrace);
  }

  void noteHostStopped(String? reason) {
    hostStopped = true;
    if (reason != null && reason.trim().isNotEmpty) {
      hostStoppedReason = reason.trim();
    }
  }

  /// Any sign of life clears it — a prompt, a tool, a running status.
  void clearHostStopped() {
    if (!hostStopped && hostStoppedReason == null) return;
    hostStopped = false;
    hostStoppedReason = null;
  }

  /// Set one flag by hand.
  ///
  /// `ChatSessionRuntime` still exposes the four flags as settable properties
  /// so the chat screen and the existing tests compile against the same API
  /// they always did; those setters land here. Nothing in `lib/` uses them —
  /// they are how a test stands a chat up in the middle of a turn without
  /// replaying the events that got it there.
  void setFlag({
    bool? promptInFlight,
    bool? remoteTurnActive,
    bool? sendingToHost,
  }) {
    if (promptInFlight != null) _promptInFlight = promptInFlight;
    if (remoteTurnActive != null) _remoteTurnActive = remoteTurnActive;
    if (sendingToHost != null) _sendingToHost = sendingToHost;
  }

  /// Set the activity label by hand; see [setFlag].
  set label(String? value) => _activityLabel = value;
}

/// The reading of [TurnState] the UI and the tests speak in.
enum TurnPhase {
  /// Nothing local or remote owns a turn.
  idle,

  /// A user message is on its way to the host, before the ack.
  sending,

  /// A local prompt and the host turn are both live.
  running,

  /// The host stopped to ask for a tool approval.
  waitingPermission,

  /// The durable host owns the turn with no local prompt behind it — the
  /// background handoff, and the first moments after a mid-turn attach.
  hostOnly,

  /// A local `session/prompt` is still open with nothing claimed on the host:
  /// the tail of a turn whose tool rows have been closed by hand.
  promptOpen,
}
