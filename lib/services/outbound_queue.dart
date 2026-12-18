import 'dart:async';

import 'package:flutter/foundation.dart';

import '../data/local/app_database.dart';
import '../data/models/chat_message.dart';
import '../data/secure/safe_log.dart';
import 'outbound_queue_policy.dart';

/// What [OutboundQueue] needs back from the runtime that owns it.
///
/// The queue decides *whether* and *in which order* a user message is handed
/// to the host; everything about the turn itself — the busy chrome, the
/// transport, the visible transcript — stays with [ChatSessionRuntime] and is
/// reached only through this interface. Keeping it explicit is what makes the
/// queue testable without a session, a screen or a host.
abstract interface class OutboundQueueHost {
  /// The runtime is gone; nothing may be sent or notified.
  bool get isDisposed;

  /// The transport is down. A queued message is kept, not delivered.
  bool get isClosed;

  /// A silent reconnect is pending or running.
  bool get isReconnecting;

  /// A local prompt owns the turn.
  bool get promptInFlight;

  /// The durable host is still producing for this chat.
  bool get remoteTurnActive;

  /// A user message is on its way to the host (before the ack).
  bool get sendingToHost;

  /// [ChatSessionRuntime.forceRun] is about to pick a message explicitly, so a
  /// cancelled turn's `finally` must not auto-start the next queued one.
  bool get skipAutoDrain;

  /// Whether the session's own `session/prompt` RPC is still open.
  bool get sessionPromptActive;

  /// Last delivery failure for the UI snackbar / banner.
  String? get deliveryError;
  set deliveryError(String? value);

  /// Take the turn before a drain's first `await`; see [OutboundQueue.drain].
  void claimTurnForDrain();

  /// Move a queued message into the visible transcript, stamped *now* so it
  /// sorts after the turn that just finished. Returns the row as stored.
  Future<ChatMessage> promoteQueuedMessage(ChatMessage message);

  /// Send a promoted queued message as a turn.
  Future<void> sendQueuedPrompt(ChatMessage promoted, {required bool force});

  /// Remove [messageId] from the live transcript and hand its row back, or
  /// null when the transcript does not hold it.
  ChatMessage? takeTranscriptMessage(String messageId);

  /// Drop every row in [ids] from the live transcript (they are painted from
  /// the queue instead, so a copy in the transcript shows the message twice).
  void dropTranscriptRows(Set<String> ids);

  /// Whether the live transcript still holds [messageId].
  bool transcriptHas(String messageId);

  /// The trailing user bubble, if the transcript ends on one.
  ChatMessage? trailingUserMessage();

  /// The trailing *run* of user bubbles, newest first; see
  /// [OutboundQueue.reclaimTurnLostWithSession].
  List<ChatMessage> trailingUserRun();

  /// Ids the host already holds, or null when nothing could answer.
  Future<Set<String>?> hostMessageIds();

  /// Push UI listeners now (structural queue change).
  void notifyQueue();

  /// Push UI listeners now, flushing the coalesce window.
  void notifyQueueUi();

  /// A local row changed, so the catalog / agents list should re-read it.
  void notifyLocalChange();
}

/// The durable list of user messages this device still owes the host.
///
/// A message is on this queue from the moment the host cannot take it (a turn
/// is running, the bridge is down, the app was killed mid-send) until the host
/// has confirmed it. Nothing else in the app is allowed to decide a message
/// was delivered: this is the only place that reconciles against the host's
/// own transcript, the only place that re-sends, and the only place that
/// retires an attempt as too old to be worth repeating.
class OutboundQueue {
  OutboundQueue({
    required this.chatId,
    required AppDatabase db,
    required OutboundQueueHost host,
  }) : _db = db,
       _host = host;

  final String chatId;
  final AppDatabase _db;
  final OutboundQueueHost _host;

  /// How long a trailing user bubble stays eligible for automatic redelivery.
  ///
  /// The case it exists for is the app being killed between painting the
  /// bubble and parking it on the durable queue — a gap of seconds, though the
  /// chat may not be reopened until the next morning. Older than this and
  /// re-sending is far more likely to be replaying a stopped turn.
  @visibleForTesting
  static Duration trailingRecoveryWindow = const Duration(hours: 24);

  /// User messages waiting for the current turn to finish (or for Force run).
  ///
  /// Persisted to the DB and to [AppDatabase.setOutboundQueue]. Not in the
  /// transcript until promoted — the chat paints them after the live agent
  /// turn. Read-only for everyone but this class.
  final List<ChatMessage> messages = [];

  /// Message ids the host has confirmed, newest last, so
  /// [recoverTrailingUserPromptIfStuck] does not keep offering a message that
  /// was delivered.
  ///
  /// Kept on disk, not just in memory. The host refuses a repeat, but only
  /// after the app has sent it — so the message still shows as going out
  /// again, the chat still locks on "Agent is busy", and the device still
  /// spends a round trip to be told what it already knew. A relaunch is
  /// exactly when this list matters, which is exactly when an in-memory one
  /// is empty.
  final List<String> _deliveredUserIds = [];

  /// Queued ids that must be sent with `force`, because the session that was
  /// credited with running them is gone.
  final Set<String> _forceOnRedelivery = {};

  /// User message was accepted locally but not confirmed delivered to the host.
  /// Kept sticky across reconnect so we retry instead of silently dropping it.
  bool needsRedelivery = false;

  bool get isEmpty => messages.isEmpty;
  bool get isNotEmpty => messages.isNotEmpty;
  int get length => messages.length;

  /// Ids this device is still trying to send. A host copy of one of these is a
  /// landing record, not a turn to render.
  Set<String> get ids => {for (final m in messages) m.id};

  bool contains(String messageId) => messages.any((m) => m.id == messageId);

  /// Whether the host is known to have taken [messageId].
  bool wasDelivered(String messageId) =>
      _deliveredUserIds.contains(messageId);

  /// Whether [messageId] must be re-sent with `force`.
  bool isForced(String messageId) => _forceOnRedelivery.contains(messageId);

  void clearForced(String messageId) => _forceOnRedelivery.remove(messageId);

  /// Park a message that cannot be sent yet. Persisting is the caller's, so
  /// the row and the queue are written in one unit of work.
  void add(ChatMessage message) => messages.add(message);

  /// Pull a message out for an explicit send (Force run). [messageId] prefers
  /// that entry; otherwise the head.
  ChatMessage? take({String? messageId}) {
    if (messageId != null) {
      final idx = messages.indexWhere((m) => m.id == messageId);
      return idx >= 0 ? messages.removeAt(idx) : null;
    }
    if (messages.isEmpty) return null;
    return messages.removeAt(0);
  }

  void rememberDelivered(String messageId) {
    if (messageId.isEmpty) return;
    if (_deliveredUserIds.contains(messageId)) return;
    _deliveredUserIds.add(messageId);
    if (_deliveredUserIds.length > 200) _deliveredUserIds.removeAt(0);
    unawaited(_persistDeliveredUserIds());
  }

  Future<void> _persistDeliveredUserIds() async {
    try {
      await _db.setDeliveredUserIds(
        chatId,
        List<String>.unmodifiable(_deliveredUserIds),
      );
    } catch (e) {
      SafeLog.d('persist delivered ids failed', e);
    }
  }

  /// Read back what this device already handed to the host.
  Future<void> restoreDeliveredUserIds() async {
    try {
      final stored = await _db.getDeliveredUserIds(chatId);
      for (final id in stored) {
        if (!_deliveredUserIds.contains(id)) _deliveredUserIds.add(id);
      }
    } catch (e) {
      SafeLog.d('restore delivered ids failed', e);
    }
  }

  Future<void> persist() async {
    try {
      await _db.setOutboundQueue(chatId, List.unmodifiable(messages));
    } catch (e) {
      SafeLog.d('persist outbound queue failed', e);
    }
  }

  /// Reload the durable outbound queue and drop those rows from the transcript.
  ///
  /// Entries the host has already confirmed, or older than
  /// [trailingRecoveryWindow], are retired here rather than sent: the host
  /// refuses them as repeats anyway, and each attempt first re-stamps the
  /// bubble to "now" and pushes it back into the shared transcript — which is
  /// the "random old message before my real one" every reconnect showed.
  Future<void> restore() async {
    final stored = await _db.getOutboundQueue(chatId);
    await restoreDeliveredUserIds();
    final queued = pruneStaleOutbound(
      stored,
      delivered: _deliveredUserIds.toSet(),
      maxAge: trailingRecoveryWindow,
    );
    if (queued.length != stored.length) {
      SafeLog.d(
        'retired ${stored.length - queued.length} stale queued message(s) '
        'for $chatId',
      );
      await _db.setOutboundQueue(chatId, List.unmodifiable(queued));
    }
    messages
      ..clear()
      ..addAll(queued);
    if (queued.isEmpty) {
      _host.notifyQueueUi();
      return;
    }
    _host.dropTranscriptRows({for (final m in queued) m.id});
    _host.notifyQueueUi();
  }

  /// Fold another device's still-pending sends into this runtime's queue.
  ///
  /// The catalog sync writes an imported queue straight to SQLite. A live
  /// runtime holds its queue in memory and rewrites that row wholesale on its
  /// next persist, so the other device's message was dropped without ever
  /// being seen. Whenever a runtime exists, the merge has to happen here
  /// first; the row is written from memory afterwards.
  ///
  /// Delivery is left to the periodic sweep ([retryPending]) rather than
  /// kicked off here: an import is not a reason to barge into a turn.
  Future<void> absorbImported(List<ChatMessage> imported) async {
    if (imported.isEmpty || _host.isDisposed) return;
    final merged = mergeImportedOutbound(
      local: List<ChatMessage>.from(messages),
      imported: imported,
      delivered: _deliveredUserIds.toSet(),
      maxAge: trailingRecoveryWindow,
    );
    if (merged.length == messages.length) return;
    final added = merged.length - messages.length;
    messages
      ..clear()
      ..addAll(merged);
    // Queued bubbles are painted from the queue, not the transcript; leaving a
    // copy in the transcript would show the message twice.
    _host.dropTranscriptRows({for (final m in merged) m.id});
    await persist();
    SafeLog.d('absorbed $added imported queued message(s) for $chatId');
    _host.notifyQueueUi();
  }

  /// Drop queued messages the host has already recorded.
  ///
  /// `prompt()` on the host writes the user turn to its transcript and acks
  /// *before* the long ACP call, so a bridge that dies around the ack leaves
  /// the app believing a delivered message never landed. It gets requeued,
  /// and the next reconnect sends it again — which reads as the agent
  /// starting work on its own, out of nowhere.
  ///
  /// Both sides key the turn on the same id, so the host's transcript is a
  /// definitive answer to "did you already get this?". A failed check returns
  /// 0 rather than blocking delivery: resending is recoverable, losing a
  /// message is not.
  Future<int> reconcile() async {
    if (messages.isEmpty || _host.isDisposed) return 0;
    final hostIds = await _host.hostMessageIds();
    if (hostIds == null) return 0;
    return dropLanded(hostIds);
  }

  /// Remove everything in [hostIds] from the queue; returns how many went.
  Future<int> dropLanded(Set<String> hostIds) async {
    if (hostIds.isEmpty) return 0;
    // "The host has it" means it landed in the host transcript, which is
    // written before the prompt is forwarded. A message queued for forced
    // redelivery is there precisely because it landed and was never run, so
    // the transcript is no evidence for it.
    bool landedFor(ChatMessage m) =>
        hostIds.contains(m.id) && !_forceOnRedelivery.contains(m.id);
    final landed = messages.where(landedFor).toList();
    if (landed.isEmpty) return 0;
    SafeLog.d(
      'dropping ${landed.length} queued message(s) the host already has '
      'for $chatId',
    );
    messages.removeWhere(landedFor);
    if (messages.isEmpty) {
      needsRedelivery = false;
      _host.deliveryError = null;
    }
    await persist();
    _host.notifyQueue();
    return landed.length;
  }

  /// Reconcile first, then send whatever genuinely never landed.
  void resumeAfterReconcile() {
    unawaited(() async {
      await reconcile();
      if (_host.isDisposed || _host.isClosed) return;
      resume();
    }());
  }

  /// True when a queued prompt is waiting and nothing is in the way.
  ///
  /// The host refuses a prompt while a turn is running, so a message sent
  /// mid-turn lands back on the queue. Every other drain point fires on an
  /// event — focus, reconnect, turn_complete — and a message that misses all
  /// of them used to sit queued indefinitely while the chat looked sent.
  bool get hasUndelivered =>
      !_host.isDisposed &&
      !_host.isClosed &&
      !_host.isReconnecting &&
      !_host.promptInFlight &&
      !_host.remoteTurnActive &&
      !_host.sendingToHost &&
      messages.isNotEmpty;

  /// Periodic safety net for [hasUndelivered]; see the status sweep.
  void retryPending() {
    if (!hasUndelivered) return;
    SafeLog.d('retrying ${messages.length} queued message(s) for $chatId');
    resume();
  }

  /// If the agent is idle and work is waiting, start the next queued prompt.
  void resume() {
    if (_host.isDisposed ||
        _host.isClosed ||
        _host.promptInFlight ||
        messages.isEmpty) {
      return;
    }
    final next = messages.removeAt(0);
    _host.claimTurnForDrain();
    unawaited(persist());
    _host.notifyQueueUi();
    unawaited(_send(next));
  }

  /// Auto-drain after a turn ends. Same claim rules as [resume]; it also
  /// stands down while Force run is choosing a message by hand.
  void drain() {
    if (_host.skipAutoDrain ||
        _host.isDisposed ||
        _host.isClosed ||
        _host.promptInFlight ||
        messages.isEmpty) {
      return;
    }
    final next = messages.removeAt(0);
    _host.claimTurnForDrain();
    unawaited(persist());
    _host.notifyQueue();
    unawaited(_send(next));
  }

  Future<void> _send(ChatMessage next) async {
    final promoted = await _host.promoteQueuedMessage(next);
    await _host.sendQueuedPrompt(
      promoted,
      // Not consumed here: a send that fails in transit keeps its claim,
      // so the retry is still forced and reconcile still spares it.
      force: _forceOnRedelivery.contains(next.id),
    );
  }

  Future<void> remove(String messageId) async {
    final before = messages.length;
    messages.removeWhere((m) => m.id == messageId);
    if (messages.length == before) return;
    _host.notifyQueue();
    try {
      await persist();
      await _db.deleteMessage(messageId);
      _host.notifyLocalChange();
    } catch (e) {
      SafeLog.d('delete queued message failed', e);
    }
  }

  /// Move a failed prompt back onto the outbound queue so reconnect / Force
  /// run can deliver it. Keeps the DB row; only the in-memory transcript moves.
  Future<void> requeueUndelivered(String messageId) async {
    final msg = _host.takeTranscriptMessage(messageId);
    if (msg == null) return;
    if (!messages.any((m) => m.id == messageId)) {
      messages.insert(0, msg);
    }
    try {
      await persist();
    } catch (e) {
      SafeLog.d('persist requeue after failed delivery failed', e);
    }
  }

  /// A prompt that never ran because Force run / reconnect broke the chain.
  ///
  /// This used to return silently. The bubble was already in the transcript,
  /// nothing had been sent, and nothing was left holding the message: the chat
  /// showed a question the agent never received and never would. Park it so
  /// the next drain picks it up.
  ///
  /// Busy chrome is deliberately untouched — breaking the prompt chain
  /// released the claim when it bumped the epoch, and the run that superseded
  /// this one owns it now.
  Future<void> abandonSupersededPrompt(String? userMessageId) async {
    if (userMessageId == null || _deliveredUserIds.contains(userMessageId)) {
      return;
    }
    SafeLog.d('prompt superseded before it ran — requeued for $chatId');
    needsRedelivery = true;
    await requeueUndelivered(userMessageId);
    _host.notifyQueue();
  }

  /// Hand back whatever this turn was asked, after the session running it
  /// turned out not to exist.
  ///
  /// The host records a prompt id as run before it forwards the prompt, so a
  /// message lost this way is marked delivered on both sides while no agent
  /// ever saw it. Left alone the chat swallows it: sent, never answered, and
  /// never offered again. It goes back on the queue to be re-sent with
  /// `force`, which is honest — the session credited with running it is gone.
  ///
  /// Which bubbles count is [OutboundQueueHost.trailingUserRun]'s to say.
  Future<void> reclaimTurnLostWithSession() async {
    final lost = _host.trailingUserRun();
    if (lost.isEmpty) return;
    var forgot = false;
    for (final m in lost) {
      if (_deliveredUserIds.remove(m.id)) forgot = true;
      _forceOnRedelivery.add(m.id);
    }
    if (forgot) await _persistDeliveredUserIds();
    // Each requeue goes to the head, so walking newest-first leaves them in
    // the queue in the order they were written.
    for (final m in lost) {
      await requeueUndelivered(m.id);
    }
    needsRedelivery = true;
  }

  /// Nothing to recover while a turn, a send or a queue is already in play.
  bool get _trailingRecoveryBlocked =>
      _host.isDisposed ||
      _host.isClosed ||
      _host.promptInFlight ||
      _host.remoteTurnActive ||
      _host.sendingToHost ||
      messages.isNotEmpty ||
      _host.sessionPromptActive;

  /// Whether the host has already taken [messageId], re-reading the stored ids
  /// first: Archon can relay a prompt into this chat from outside the runtime,
  /// and that write must not be missed.
  Future<bool> _hostAlreadyHas(String messageId) async {
    await restoreDeliveredUserIds();
    return _deliveredUserIds.contains(messageId);
  }

  /// If the transcript ends on a user bubble, the host is idle, and nothing is
  /// queued — the last send likely failed after the bubble was painted. Re-queue
  /// it once so reconnect actually delivers instead of "error then silence".
  ///
  /// "Likely" is doing real work there: a turn the user stopped, and one that
  /// ended before the agent said anything, also leave the transcript on a user
  /// bubble. Those were delivered, and re-sending them on every reconnect is
  /// how an old message turns up again days later and the agent starts working
  /// on it unasked. So we only recover a bubble the host is not known to have
  /// taken, and only while it is new enough to plausibly be a lost send.
  Future<void> recoverTrailingUserPromptIfStuck() async {
    if (_trailingRecoveryBlocked) return;
    final lastUser = _host.trailingUserMessage();
    if (lastUser == null) return;
    // Already confirmed on the host this run — the reply simply has not come
    // back yet. Re-sending it is what made every reconnect repeat a question.
    if (_deliveredUserIds.contains(lastUser.id)) return;
    final target = lastUser;
    final age = DateTime.now().difference(target.createdAt);
    // Avoid racing a send that just landed.
    if (age < const Duration(seconds: 12)) return;
    // Past the window this is history, not an interrupted send: the queue is
    // durable, so a delivery that failed in this app run was already parked
    // there. Leave the bubble alone rather than surprise the user with it.
    if (age > trailingRecoveryWindow) {
      SafeLog.d(
        'leaving trailing user message ${target.id} alone — '
        '${age.inHours}h old, chat=$chatId',
      );
      return;
    }
    if (await _hostAlreadyHas(target.id)) {
      SafeLog.d(
        'trailing user message ${target.id} already reached the host '
        '— not resending, chat=$chatId',
      );
      return;
    }
    // The DB read above is an async gap; a turn may have started under it.
    if (_trailingRecoveryBlocked || !_host.transcriptHas(target.id)) {
      return;
    }
    SafeLog.d(
      'recovering undelivered trailing user message '
      '${target.id} chat=$chatId',
    );
    needsRedelivery = true;
    _host.deliveryError =
        'Last message may not have reached the host. Retrying…';
    await requeueUndelivered(target.id);
    _host.notifyQueue();
    resume();
  }
}
