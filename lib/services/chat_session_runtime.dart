import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:uuid/uuid.dart';

import '../data/local/app_database.dart';
import '../data/models/agent_mode.dart';
import '../data/models/agent_model.dart';
import '../data/models/chat.dart';
import '../data/models/chat_message.dart';
import '../data/models/code_change_stats.dart';
import '../data/models/explore_stats.dart';
import '../data/models/prompt_image.dart';
import '../data/models/thought_message.dart';
import '../data/models/tool_call_state.dart';
import '../data/models/turn_stats_message.dart';
import '../data/secure/safe_log.dart';
import 'agent_recovery.dart';
import 'adsm_client.dart';
import 'agent_session.dart';
import 'cursor_acp_service.dart';
import 'outbound_queue.dart';
import 'ssh_service.dart';
import 'transcript_budget.dart';
import 'transcript_parse.dart';

/// One transcript row — message and/or live tool.
class TranscriptEntry {
  TranscriptEntry._({
    this.message,
    this.tool,
    this.messageId,
    DateTime? createdAt,
  }) : _createdAt = createdAt;

  factory TranscriptEntry.message(ChatMessage message) => TranscriptEntry._(
    message: message,
    messageId: message.id,
    createdAt: message.createdAt,
  );

  factory TranscriptEntry.tool(
    ToolCallState tool, {
    String? messageId,
    DateTime? createdAt,
  }) => TranscriptEntry._(
    tool: tool,
    messageId: messageId,
    createdAt: createdAt ?? DateTime.now(),
  );

  final ChatMessage? message;
  final ToolCallState? tool;
  final String? messageId;
  final DateTime? _createdAt;
  int? _bytes;

  DateTime? get createdAt => _createdAt ?? message?.createdAt;

  /// What this row costs against the resident window, measured once.
  ///
  /// The trim pass re-measured every row on every append — a utf8 length over
  /// the whole window per streamed tool tick. Rows are immutable (a changed
  /// message is a new entry), so one measurement holds for the row's life.
  int get bytes => _bytes ??= _measureBytes();

  int _measureBytes() {
    final m = message;
    if (m != null) return chatMessageBytes(m);
    final t = tool;
    if (t != null) return toolCallBytes(t);
    return kTranscriptRowOverheadBytes;
  }
}

/// Long-lived ACP session + transcript for one chat.
///
/// Keeps listening and persisting even when [ChatScreen] is disposed, so
/// switching chats does not lose in-flight agent work.
class ChatSessionRuntime extends ChangeNotifier implements OutboundQueueHost {
  ChatSessionRuntime({
    required this.chatId,
    required AgentSession session,
    required AppDatabase db,
    this.onLocalChange,
    this.onTransportReady,
    this.sessionFactory,
    this.onAssistantText,
    this.shouldAutoReconnect,
  }) : _session = session,
       _db = db,
       preferredMode = session.mode,
       preferredPermissionPolicy = session.permissionPolicy;

  /// Maximum automatic attempts before we stop and wait for the user.
  static const maxReconnectAttempts = 10;
  static const _maxBackoff = Duration(seconds: 30);

  /// How long a new bridge must survive before it counts as a good one.
  ///
  /// The attempt counter used to reset the moment a session attached, which
  /// is before anything is known about it. A bridge that died seconds later
  /// therefore reconnected from attempt zero every time: the backoff stayed
  /// at its first step and `maxReconnectAttempts` was never reached, so the
  /// loop ran unbounded and silent. One host showed 16 jump-host logins in
  /// 14 minutes, tightening to one every ten seconds.
  ///
  /// Connecting is not succeeding. Staying connected is.
  /// Overridable so a test can watch the credit land without waiting a
  /// minute of wall clock.
  @visibleForTesting
  static Duration stableAfter = const Duration(seconds: 60);

  /// A host that says `running` but has produced nothing for this long is
  /// shown as idle. The flag outlives the work it describes — an agent
  /// process that died, a turn that ended without the journal saying so —
  /// and a spinner that never stops is worse than one that is late: it reads
  /// as "still going", so nobody looks. Fresh output, or a newer snapshot
  /// with a young age, brings the busy chrome straight back.
  @visibleForTesting
  static Duration staleRunningAfter = const Duration(minutes: 10);

  /// Runtime/UI memory is a live tail, not the transcript archive. SQLite and
  /// the host remain authoritative for older history.
  ///
  /// Soft cap is ~1 MiB of content; users can expand with explicit "load more".
  static const residentTranscriptLimit = 900;
  static const residentTranscriptBytes = kTranscriptChunkBytes;
  static const transcriptPushTail = 64;

  final String chatId;
  final AppDatabase _db;
  final void Function(String chatId)? onLocalChange;

  /// Ids the host already holds, for reconciling the outbound queue.
  ///
  /// Normally read from the ADSM session's transcript; injectable so the
  /// reconcile can be driven without a host on the other end.
  Future<Set<String>> Function()? hostMessageIdsProbe;

  /// The host transcript's id index, for [backfillMissingFromHost]. Normally
  /// `transcript.index` on the ADSM session; injectable so the gap-fill can be
  /// driven without a host on the other end.
  Future<List<String>> Function(int limit)? hostIndexProbe;

  /// Full bodies for ids [backfillMissingFromHost] found to be missing.
  Future<List<ChatMessage>> Function(List<String> ids)? hostFetchProbe;

  /// Fired after a successful [replaceSession] so owners can bump UI state.
  final void Function(String chatId)? onTransportReady;

  /// Local notify hook for assistant text deltas (not tools/thoughts).
  final void Function(String snippet)? onAssistantText;

  /// Background chats are host-durable and do not need to fight for a new SSH
  /// transport. The owner allows retries only while this chat is focused.
  final bool Function()? shouldAutoReconnect;

  /// Opens a fresh transport for this chat. Set by the owner so the runtime can
  /// recover on its own after a drop, even with no chat screen mounted.
  Future<AgentSession> Function()? sessionFactory;

  AgentSession _session;
  StreamSubscription<AcpUpdate>? _sub;

  final List<TranscriptEntry> entries = [];
  final Map<String, String> _toolMessageIds = {};
  final Map<String, int> _toolEntryIndexes = {};
  final Set<String> _activeToolIds = {};
  final _random = Random();

  /// How many bytes of archive the UI is allowed to keep mounted.
  /// Starts at one chunk; each "load earlier" adds another chunk.
  int displayBudgetBytes = kTranscriptChunkBytes;

  /// Host/SQLite still has messages older than the current [entries] head.
  bool hasMoreOlder = false;

  /// Serializes tool upserts so parallel tool_call / tool_call_update events
  /// cannot insert two SQLite rows for the same toolCallId.
  Future<void> _toolUpsertTail = Future<void>.value();
  final Map<String, ToolCallState> _pendingToolUpdates = {};
  Timer? _toolFlushTimer;

  StringBuffer _assistantText = StringBuffer();
  String? _assistantTextCache = '';
  StringBuffer _thoughtText = StringBuffer();
  String? _thoughtTextCache = '';

  String get assistantBuffer =>
      _assistantTextCache ??= _assistantText.toString();

  set assistantBuffer(String value) {
    _assistantText = StringBuffer(value);
    _assistantTextCache = value;
  }

  String get thoughtBuffer => _thoughtTextCache ??= _thoughtText.toString();

  set thoughtBuffer(String value) {
    _thoughtText = StringBuffer(value);
    _thoughtTextCache = value;
  }

  void _appendAssistantText(String value) {
    _assistantText.write(value);
    _assistantTextCache = null;
  }

  void _appendThoughtText(String value) {
    _thoughtText.write(value);
    _thoughtTextCache = null;
  }

  /// Row id for the agent turn currently streaming, so progressive writes
  /// update one message instead of appending fragments.
  String? _assistantMessageId;
  DateTime? _assistantStartedAt;

  /// Row id for the thought currently buffering (see [_streamMessageId]).
  String? _thoughtMessageId;
  Timer? _assistantPersistTimer;
  Timer? _codeDeltaPersistTimer;
  int _writesInFlight = 0;

  /// Id of the assistant row currently mirrored from [assistantBuffer], if any.
  String? get liveAssistantMessageId =>
      assistantBuffer.isEmpty ? null : _assistantMessageId;

  /// True while decoded output exists that SQLite has not caught up with.
  ///
  /// The remote journal offset must not advance past this point: the next
  /// connection resumes from that offset, so committing it early means the
  /// tail of the turn is read, never stored, and never replayed.
  bool get hasUnpersistedOutput =>
      _assistantPersistTimer != null ||
      thoughtBuffer.isNotEmpty ||
      _writesInFlight > 0;
  String? lastError;
  bool closed = false;

  @override
  bool promptInFlight = false;

  /// Cursor-style activity label from ADSM (`Thinking`, tool name, …).
  String? activityLabel;

  /// Turn was handed to the durable host after the phone disconnected.
  @override
  bool remoteTurnActive = false;

  /// User message is on its way to ADSM (before host ack).
  @override
  bool sendingToHost = false;

  /// Last delivery failure for the UI snackbar / banner.
  @override
  String? deliveryError;

  /// True while a local prompt is in flight, the host is still producing, or
  /// any tool call is still pending/running — so the UI stays on "working"
  /// through long tool chains, not only while text is streaming.
  bool get hasActiveTools => _activeToolIds.isNotEmpty;

  /// Active tool summaries for chrome labels (no full-list scan).
  List<ToolCallState> get activeToolSummaries {
    if (_activeToolIds.isEmpty) return const [];
    final out = <ToolCallState>[];
    for (final e in entries) {
      final tool = e.tool;
      if (tool == null) continue;
      if (_activeToolIds.contains(tool.toolCallId)) out.add(tool);
    }
    return out;
  }

  bool get isWorking =>
      !reconnecting &&
      (sendingToHost || promptInFlight || remoteTurnActive || hasActiveTools);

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

  /// The host still says `running`, but nothing has come out of the agent
  /// for [staleRunningAfter]. Shown as idle; see [_showIdleForStaleRunning].
  bool hostRunningStale = false;

  /// What the host said when it stopped the agent, for the status line.
  String? hostStoppedReason;

  void _noteHostStopped(String? reason) {
    hostStopped = true;
    if (reason != null && reason.trim().isNotEmpty) {
      hostStoppedReason = reason.trim();
    }
  }

  /// Any sign of life clears it — a prompt, a tool, a running status.
  void _clearHostStopped() {
    if (!hostStopped && hostStoppedReason == null) return;
    hostStopped = false;
    hostStoppedReason = null;
  }

  /// Live code churn from edit/write tools since local midnight.
  CodeChangeStats get codeDelta =>
      CodeChangeStats.fromTools(_toolsSinceStartOfLocalDay());

  /// Code churn for the open turn (since last user message).
  CodeChangeStats get turnCodeDelta =>
      CodeChangeStats.fromTools(_toolsSinceLastUserMessage());

  /// Latest ACP context-window reading (`usage_update`).
  int? usageTokensUsed;
  int? usageContextSize;

  /// Cheap explore chip — summaries only (no raw I/O re-scan).
  ExploreStats get turnExploreStats =>
      ExploreStats.fromTools(_toolSummariesSinceLastUserMessage());

  Iterable<ToolCallState> _toolsSinceStartOfLocalDay() sync* {
    final start = DateTime(
      DateTime.now().year,
      DateTime.now().month,
      DateTime.now().day,
    );
    for (final e in entries) {
      final tool = e.tool;
      if (tool == null) continue;
      final at = e.createdAt;
      if (at != null && at.isBefore(start)) continue;
      yield _payloadOrSummary(tool)!;
    }
  }

  /// Reads + searches since the last user message (current turn).
  /// Uses UI summaries — enough for explore chips without decoding payloads.
  Iterable<ToolCallState> _toolSummariesSinceLastUserMessage() sync* {
    var start = 0;
    for (var i = entries.length - 1; i >= 0; i--) {
      final m = entries[i].message;
      if (m != null && m.role == MessageRole.user) {
        start = i + 1;
        break;
      }
    }
    for (var i = start; i < entries.length; i++) {
      final tool = entries[i].tool;
      if (tool != null) yield tool;
    }
  }

  Iterable<ToolCallState> _toolsSinceLastUserMessage() sync* {
    var start = 0;
    for (var i = entries.length - 1; i >= 0; i--) {
      final m = entries[i].message;
      if (m != null && m.role == MessageRole.user) {
        start = i + 1;
        break;
      }
    }
    for (var i = start; i < entries.length; i++) {
      final tool = entries[i].tool;
      if (tool != null) yield _payloadOrSummary(tool)!;
    }
  }

  Chat? chatMeta;

  /// Everything this device still owes the host; see [OutboundQueue].
  late final OutboundQueue _queue = OutboundQueue(
    chatId: chatId,
    db: _db,
    host: this,
  );

  /// User messages waiting for the current turn to finish (or for Force run).
  /// Read-only view — mutating it goes through [OutboundQueue].
  List<ChatMessage> get outboundQueue => _queue.messages;

  // --- What [OutboundQueue] reads back from the runtime. The queue decides
  // what to send and when; the turn, the transport and the transcript are
  // this class's, so it answers for them here rather than being poked at.

  @override
  bool get isDisposed => _disposed;

  @override
  bool get isClosed => closed;

  @override
  bool get isReconnecting => reconnecting;

  @override
  bool get skipAutoDrain => _skipAutoDrain;

  @override
  bool get sessionPromptActive => _session.isPromptActive;

  @override
  void notifyQueue() => notifyListeners();

  @override
  void notifyQueueUi() => _notifyUi(immediate: true);

  @override
  void notifyLocalChange() => onLocalChange?.call(chatId);

  /// Serialises prompt turns so a force-run cannot interleave with an old one.
  Future<void> _promptTail = Future<void>.value();

  /// Bumped when a hung prompt chain is broken so a stale turn's `finally`
  /// cannot clear [promptInFlight] or drain the queue under a newer turn.
  int _promptEpoch = 0;

  /// When true, a cancelled turn's `finally` must not auto-start the next
  /// queued message — [forceRun] is about to pick one explicitly.
  bool _skipAutoDrain = false;

  /// True while we intentionally recycle the host for Ask ↔ Full access.
  bool _restartingForPolicy = false;

  /// Read back what this device already handed to the host.
  Future<void> restoreDeliveredUserIds() => _queue.restoreDeliveredUserIds();

  /// Prompt epoch whose send was refused as a repeat, so [_sendPrompt] can
  /// tell "the host took it" from "the host had already run it" when it
  /// resumes after the await.
  int? _duplicateRefusedEpoch;

  /// True while a silent reconnect is pending or running.
  bool reconnecting = false;
  int reconnectAttempts = 0;
  Timer? _retryTimer;

  /// Fires once a bridge has held for [stableAfter], clearing the backoff.
  Timer? _stabilityTimer;

  /// Clears stale "working" after reconnect when the host already went idle
  /// while we were away (we miss that `turnComplete` in the journal gap).
  Timer? _hostBusyWatchdog;
  DateTime? _lastHostActivityAt;
  bool _disposed = false;
  bool _suspended = false;

  /// Coalesce high-frequency ACP updates so agents sidebar / chat listeners
  /// are not rebuilt on every token.
  Timer? _uiNotifyCoalesce;
  bool _uiNotifyDirty = false;

  /// Push UI listeners. High-rate stream events use a short coalesce window;
  /// structural / error / permission changes flush immediately.
  void _notifyUi({bool immediate = false}) {
    if (_disposed) return;
    if (immediate) {
      _uiNotifyCoalesce?.cancel();
      _uiNotifyCoalesce = null;
      _uiNotifyDirty = false;
      notifyListeners();
      return;
    }
    _uiNotifyDirty = true;
    if (_uiNotifyCoalesce?.isActive ?? false) return;
    _uiNotifyCoalesce = Timer(const Duration(milliseconds: 150), () {
      _uiNotifyCoalesce = null;
      if (_disposed || !_uiNotifyDirty) return;
      _uiNotifyDirty = false;
      notifyListeners();
    });
  }

  AgentSession get session => _session;
  AgentSessionMode get mode => _session.mode;
  PermissionPolicy get permissionPolicy => preferredPermissionPolicy;
  List<AgentModel> get availableModels => _session.availableModels;
  String? get currentModelId => _session.currentModelId;

  /// Toolbar preference — also used by [sessionFactory] on reconnect so toggles
  /// are not frozen at the value captured when the factory was first built.
  AgentSessionMode preferredMode;
  PermissionPolicy preferredPermissionPolicy;

  /// Ask-mode tool approval waiting for the user on this device.
  PendingPermissionRequest? pendingPermission;

  /// Full tool payloads kept off the UI transcript — used for code/explore
  /// stats only. Expand loads details from ADSM / SQLite instead.
  final Map<String, ToolCallState> _toolPayloads = {};

  void _rememberToolPayload(ToolCallState tool) {
    if (!tool.hasPayloads) return;
    _toolPayloads[tool.toolCallId] = tool;
    // Cap payload cache — tool-spam turns used to pin tens of MB on the UI
    // isolate and stall GC on Mac.
    const maxCached = 40;
    if (_toolPayloads.length <= maxCached) return;
    final keep = <String>{
      ..._activeToolIds,
      for (final e in entries.reversed)
        if (e.tool != null) e.tool!.toolCallId,
    };
    final drop = <String>[];
    for (final id in _toolPayloads.keys) {
      if (!keep.contains(id)) drop.add(id);
      if (_toolPayloads.length - drop.length <= maxCached) break;
    }
    for (final id in drop) {
      _toolPayloads.remove(id);
    }
    while (_toolPayloads.length > maxCached) {
      _toolPayloads.remove(_toolPayloads.keys.first);
    }
  }

  void _trackToolActivity(ToolCallState tool) {
    if (tool.isActive) {
      _activeToolIds.add(tool.toolCallId);
    } else {
      _activeToolIds.remove(tool.toolCallId);
    }
  }

  /// Persist-ready full tool; UI-resident copy has no raw I/O blobs.
  ///
  /// [summary] is the precomputed `withoutPayloads()` when a worker isolate
  /// already produced it (history hydration), so this stays O(1) on the UI.
  ToolCallState _uiToolSummary(ToolCallState tool, {ToolCallState? summary}) {
    _rememberToolPayload(tool);
    _trackToolActivity(tool);
    return summary ?? tool.withoutPayloads();
  }

  ToolCallState? _payloadOrSummary(ToolCallState? tool) {
    if (tool == null) return null;
    return _toolPayloads[tool.toolCallId] ?? tool;
  }

  void hydrateFromMessages(List<ChatMessage> messages) =>
      hydrateParsed(parseTranscriptRows(messages));

  /// [hydrateFromMessages] with the JSON decode off the UI isolate.
  Future<void> hydrateFromMessagesAsync(List<ChatMessage> messages) async =>
      hydrateParsed(await parseTranscriptRowsOffThread(messages));

  void hydrateParsed(List<ParsedTranscriptRow> rows) {
    entries.clear();
    _toolMessageIds.clear();
    _toolEntryIndexes.clear();
    _toolPayloads.clear();
    _activeToolIds.clear();
    final queuedIds = {for (final m in outboundQueue) m.id};
    final seenToolIds = <String>{};
    for (final row in rows) {
      final m = row.message;
      if (queuedIds.contains(m.id)) continue;
      if (m.role == MessageRole.tool) {
        final tool = row.tool;
        if (tool != null) {
          final tid = tool.toolCallId;
          if (seenToolIds.contains(tid)) {
            // Prefer the later row (usually a richer status/output update).
            final index = _toolEntryIndexes[tid] ?? -1;
            if (index >= 0) {
              final prev = entries[index].tool!;
              final orphanId = entries[index].messageId;
              final merged = prev.merge(
                title: tool.title,
                kind: tool.kind,
                status: tool.status,
                locations: tool.locations.isEmpty ? null : tool.locations,
                rawInput: tool.rawInput,
                rawOutput: tool.rawOutput,
                content: tool.content,
              );
              entries[index] = TranscriptEntry.tool(
                _uiToolSummary(merged),
                messageId: m.id,
                createdAt: entries[index].createdAt ?? m.createdAt,
              );
              _toolMessageIds[tid] = m.id;
              if (orphanId != null && orphanId != m.id) {
                unawaited(() async {
                  try {
                    await _db.deleteMessage(orphanId);
                  } catch (e) {
                    SafeLog.d('delete dup tool on load failed', e);
                  }
                }());
              }
            }
            continue;
          }
          seenToolIds.add(tid);
          entries.add(
            TranscriptEntry.tool(
              _uiToolSummary(tool, summary: row.summary),
              messageId: m.id,
              createdAt: m.createdAt,
            ),
          );
          _toolEntryIndexes[tid] = entries.length - 1;
          _toolMessageIds[tid] = m.id;
          continue;
        }
      }
      entries.add(TranscriptEntry.message(m));
    }
    _trimResidentTranscript();
    _scheduleCodeDeltaPersist();
    _notifyUi(immediate: true);
  }

  /// Merge remote/local DB rows into the live transcript without clearing
  /// in-flight assistant or thought buffers.
  void absorbMessages(List<ChatMessage> messages) =>
      absorbParsed(parseTranscriptRows(messages));

  /// [absorbMessages] with the JSON decode off the UI isolate.
  Future<void> absorbMessagesAsync(List<ChatMessage> messages) async =>
      absorbParsed(await parseTranscriptRowsOffThread(messages));

  void absorbParsed(List<ParsedTranscriptRow> rows) {
    final queuedIds = {for (final m in outboundQueue) m.id};
    final messageIndex = <String, int>{};
    final toolIndex = <String, int>{};
    for (var i = 0; i < entries.length; i++) {
      final entry = entries[i];
      final messageId = entry.messageId;
      if (messageId != null) messageIndex[messageId] = i;
      final toolId = entry.tool?.toolCallId;
      if (toolId != null) toolIndex[toolId] = i;
    }

    for (final row in rows) {
      final m = row.message;
      if (queuedIds.contains(m.id)) continue;
      if (m.role == MessageRole.tool) {
        final tool = row.tool;
        if (tool == null) continue;
        final index = toolIndex[tool.toolCallId] ?? -1;
        if (index >= 0) {
          final prevFull =
              _payloadOrSummary(entries[index].tool!) ?? entries[index].tool!;
          final merged = prevFull.merge(
            title: tool.title,
            kind: tool.kind,
            status: tool.status,
            locations: tool.locations.isEmpty ? null : tool.locations,
            rawInput: tool.rawInput,
            rawOutput: tool.rawOutput,
            content: tool.content,
          );
          entries[index] = TranscriptEntry.tool(
            _uiToolSummary(merged),
            messageId: entries[index].messageId ?? m.id,
            createdAt: entries[index].createdAt ?? m.createdAt,
          );
        } else {
          entries.add(
            TranscriptEntry.tool(
              _uiToolSummary(tool, summary: row.summary),
              messageId: m.id,
              createdAt: m.createdAt,
            ),
          );
          toolIndex[tool.toolCallId] = entries.length - 1;
          _toolEntryIndexes[tool.toolCallId] = entries.length - 1;
          messageIndex[m.id] = entries.length - 1;
          _toolMessageIds[tool.toolCallId] = m.id;
        }
        continue;
      }
      final index = messageIndex[m.id] ?? -1;
      if (index >= 0) {
        final prev = entries[index].message;
        if (prev != null && m.content.length > prev.content.length) {
          entries[index] = TranscriptEntry.message(m);
        }
      } else {
        entries.add(TranscriptEntry.message(m));
        messageIndex[m.id] = entries.length - 1;
      }
    }
    _trimResidentTranscript();
    _notifyUi(immediate: true);
  }

  void _trimResidentTranscript() {
    final originalOrder = <TranscriptEntry, int>{
      for (var i = 0; i < entries.length; i++) entries[i]: i,
    };
    entries.sort((a, b) {
      final at = a.createdAt;
      final bt = b.createdAt;
      if (at == null && bt == null) {
        return originalOrder[a]!.compareTo(originalOrder[b]!);
      }
      if (at == null) return 1;
      if (bt == null) return -1;
      final byTime = at.compareTo(bt);
      if (byTime != 0) return byTime;
      return originalOrder[a]!.compareTo(originalOrder[b]!);
    });

    var used = 0;
    for (final entry in entries) {
      used += entry.bytes;
    }
    final budget = displayBudgetBytes > 0
        ? displayBudgetBytes
        : residentTranscriptBytes;
    var removed = 0;
    while (entries.length > 1 && used > budget) {
      used -= entries.first.bytes;
      entries.removeAt(0);
      removed++;
      hasMoreOlder = true;
    }
    // Hard safety net against pathological tiny-message floods.
    if (entries.length > residentTranscriptLimit) {
      removed += entries.length - residentTranscriptLimit;
      entries.removeRange(0, entries.length - residentTranscriptLimit);
      hasMoreOlder = true;
    }
    if (removed == 0) {
      _rebuildToolEntryIndexes();
      return;
    }
    final retainedTools = <String, String>{};
    _toolEntryIndexes.clear();
    for (var i = 0; i < entries.length; i++) {
      final entry = entries[i];
      final toolId = entry.tool?.toolCallId;
      final messageId = entry.messageId;
      if (toolId != null && messageId != null) {
        retainedTools[toolId] = messageId;
        _toolEntryIndexes[toolId] = i;
      }
    }
    _toolMessageIds
      ..clear()
      ..addAll(retainedTools);
    _toolPayloads.removeWhere((id, _) => !retainedTools.containsKey(id));
    _activeToolIds.removeWhere((id) => !retainedTools.containsKey(id));
  }

  bool _residentNeedsTrim() {
    if (entries.length > residentTranscriptLimit) return true;
    // Avoid the sort on every tool tick; only re-add when crowded. The row
    // sizes themselves are cached, so this is a walk over ints.
    if (entries.length < 120) return false;
    final budget = displayBudgetBytes > 0
        ? displayBudgetBytes
        : residentTranscriptBytes;
    var used = 0;
    for (final entry in entries) {
      used += entry.bytes;
      if (used > budget) return true;
    }
    return false;
  }

  /// Trim only when the window is actually over budget.
  ///
  /// Every append used to re-sort and re-measure the whole resident window:
  /// with a streaming turn that is a full sort plus a utf8 length over ~900
  /// rows several times a second, on the UI isolate. Rows appended at the tail
  /// are already in order, so there is nothing for the sort to do.
  void _maybeTrimResident() {
    if (_residentNeedsTrim()) _trimResidentTranscript();
  }

  /// Reset to a single live chunk (e.g. jump-to-latest) and drop older rows.
  void pinDisplayToLiveChunk() {
    displayBudgetBytes = kTranscriptChunkBytes;
    _trimResidentTranscript();
    _notifyUi(immediate: true);
  }

  /// Pull another ~1 MiB of older messages from SQLite / host and prepend.
  ///
  /// Returns how many messages were added.
  Future<int> loadOlderTranscriptChunk() async {
    if (closed) return 0;
    String? beforeId;
    for (final entry in entries) {
      final id = entry.messageId;
      if (id != null && id.isNotEmpty) {
        beforeId = id;
        break;
      }
    }
    if (beforeId == null) {
      hasMoreOlder = false;
      _notifyUi(immediate: true);
      return 0;
    }

    final local = await _db.listOlderMessagesByBytes(
      chatId,
      beforeId: beforeId,
      maxBytes: kTranscriptChunkBytes,
    );
    var older = List<ChatMessage>.from(local.messages);
    var hasMore = local.hasMore;

    final session = _session;
    if (session is AdsmSession) {
      try {
        final remote = await session.pullTranscriptPage(
          maxBytes: kTranscriptChunkBytes,
          beforeId: beforeId,
        );
        if (remote.messages.isNotEmpty) {
          await _db.mergeMessages(chatId, remote.messages);
          // Prefer the merged chronological view from DB for this window.
          final refreshed = await _db.listOlderMessagesByBytes(
            chatId,
            beforeId: beforeId,
            maxBytes: kTranscriptChunkBytes,
          );
          older = List<ChatMessage>.from(refreshed.messages);
          hasMore = refreshed.hasMore || remote.hasMore;
        } else {
          hasMore = hasMore || remote.hasMore;
        }
      } catch (e) {
        SafeLog.d('load older transcript from host failed', e);
      }
    }

    if (older.isEmpty) {
      hasMoreOlder = hasMore;
      _notifyUi(immediate: true);
      return 0;
    }

    displayBudgetBytes += kTranscriptChunkBytes;
    await absorbMessagesAsync(older);
    hasMoreOlder = hasMore;
    _notifyUi(immediate: true);
    return older.length;
  }

  void _rebuildToolEntryIndexes() {
    _toolEntryIndexes.clear();
    _activeToolIds.clear();
    for (var i = 0; i < entries.length; i++) {
      final tool = entries[i].tool;
      if (tool == null) continue;
      _toolEntryIndexes[tool.toolCallId] = i;
      if (tool.isActive) _activeToolIds.add(tool.toolCallId);
    }
  }

  /// Pull the recent on-disk tail (and queue) into memory after remote sync.
  Future<void> syncTranscriptFromDb() async {
    await restoreOutboundQueue();
    await restoreDeliveredUserIds();
    final page = await _db.listRecentMessagesByBytes(
      chatId,
      maxBytes: displayBudgetBytes,
    );
    await absorbMessagesAsync(page.messages);
    hasMoreOlder = page.hasMore || hasMoreOlder;
  }

  /// How many host ids a single reconnect compares against SQLite.
  static const int backfillIndexLimit = 1000;

  bool _backfillInFlight = false;

  /// Pull every turn the host recorded while this device was not listening.
  ///
  /// A bridge that dies mid-turn takes the event stream with it, but the host
  /// keeps writing the agent's output to `messages/<chatId>.jsonl`. Reconnect
  /// used to rebuild the transport and nothing else, so whatever the agent
  /// said during the gap stayed on the host and the chat simply resumed one
  /// or more answers short — the work looked lost when it was only unsent.
  ///
  /// The byte-budgeted [AdsmSession.pullTranscript] is not an answer on its
  /// own: it returns a tail, so a gap wider than the budget is still missed,
  /// and a gap narrower than it re-ships megabytes of tool payloads this
  /// device already has. Diffing ids first makes the question exact and the
  /// transfer proportional to what is actually absent.
  ///
  /// Returns how many messages were recovered.
  Future<int> backfillMissingFromHost() async {
    final session = _session;
    final indexProbe = hostIndexProbe;
    final fetchProbe = hostFetchProbe;
    final viaProbe = indexProbe != null && fetchProbe != null;
    if (!viaProbe && session is! AdsmSession) return 0;
    if (closed || _disposed) return 0;
    if (_backfillInFlight) return 0;
    _backfillInFlight = true;
    try {
      final hostIds = viaProbe
          ? await indexProbe(backfillIndexLimit)
          : [
              for (final ref
                  in await (session as AdsmSession).pullTranscriptIndex(
                    limit: backfillIndexLimit,
                  ))
                ref.id,
            ];
      if (hostIds.isEmpty || _disposed) return 0;
      final known = await _db.existingMessageIds(chatId, hostIds);
      // A queued message is one this device is still trying to send; the
      // host's copy of it is the landing record [reconcileOutboundQueue]
      // reads, not a turn to render.
      final queuedIds = {for (final m in outboundQueue) m.id};
      final missing = [
        for (final id in hostIds)
          if (!known.contains(id) && !queuedIds.contains(id)) id,
      ];
      if (missing.isEmpty || _disposed) return 0;
      SafeLog.d(
        'backfilling ${missing.length} message(s) from host for $chatId',
      );
      final rows = viaProbe
          ? await fetchProbe(missing)
          : await (session as AdsmSession).fetchMessagesByIds(missing);
      if (rows.isEmpty || _disposed || closed) return 0;
      await _db.mergeMessages(chatId, rows);
      // Render them: absorbParsed inserts by id and _trimResidentTranscript
      // re-sorts on createdAt, so a recovered turn lands in its real place
      // rather than at the bottom.
      await absorbMessagesAsync(rows);
      onLocalChange?.call(chatId);
      return rows.length;
    } catch (e) {
      SafeLog.d('host backfill failed for $chatId', e);
      return 0;
    } finally {
      _backfillInFlight = false;
    }
  }

  /// Push local SQLite messages into the host ADSM store.
  Future<void> pushTranscriptToHost() async {
    final session = _session;
    if (session is! AdsmSession || closed) return;
    try {
      // ADSM merges by id, so only the mutable live tail needs periodic sync.
      // AgentDockService separately persists the durable archive.
      final local = await _db.listRecentMessages(
        chatId,
        limit: transcriptPushTail,
      );
      // A queued message has a row on disk but has never been sent. Pushing it
      // into the host transcript would make [reconcileOutboundQueue] read it
      // back as already delivered and drop it — the message would vanish
      // without the agent ever seeing it.
      final queuedIds = {for (final m in outboundQueue) m.id};
      await session.syncTranscriptToHost(
        queuedIds.isEmpty
            ? local
            : [
                for (final m in local)
                  if (!queuedIds.contains(m.id)) m,
              ],
      );
    } catch (e) {
      SafeLog.d('push transcript to host failed', e);
    }
  }

  /// Reload the durable outbound queue and drop those rows from [entries].
  Future<void> restoreOutboundQueue() => _queue.restore();

  /// Fold another device's still-pending sends into this runtime's queue.
  Future<void> absorbImportedQueue(List<ChatMessage> imported) =>
      _queue.absorbImported(imported);

  /// Drop queued messages the host has already recorded.
  Future<int> reconcileOutboundQueue() => _queue.reconcile();

  /// Ids the host already holds, or null when nothing could answer.
  ///
  /// Normally read from the ADSM session's transcript; [hostMessageIdsProbe]
  /// stands in for it so the reconcile can be driven without a host on the
  /// other end. Null, not an empty set: "the host has nothing of ours" and
  /// "we could not ask" must not read the same, or a failed check would retire
  /// the queue.
  @override
  Future<Set<String>?> hostMessageIds() async {
    final probe = hostMessageIdsProbe;
    if (probe != null) {
      try {
        return await probe();
      } catch (e) {
        SafeLog.d('outbound reconcile probe failed', e);
        return null;
      }
    }
    final session = _session;
    if (session is! AdsmSession) return null;
    try {
      var known = session.hostTranscript;
      if (known.isEmpty) {
        known = await session.pullTranscript(
          limit: 200,
          maxBytes: kTranscriptChunkBytes,
        );
      }
      return {for (final m in known) m.id};
    } catch (e) {
      SafeLog.d('outbound reconcile pull failed', e);
      return null;
    }
  }

  /// True when a queued prompt is waiting and nothing is in the way.
  bool get hasUndeliveredOutbound => _queue.hasUndelivered;

  /// Periodic safety net for [hasUndeliveredOutbound]; see the status sweep.
  void retryPendingOutbound() => _queue.retryPending();

  /// If the agent is idle and work is waiting, start the next queued prompt.
  void resumeOutboundQueue() => _queue.resume();

  /// Take the turn before the first `await` of a drain.
  ///
  /// Both drains used to pull from the queue and then await, leaving a window
  /// in which a second drain — or the user pressing send — passed the same
  /// `promptInFlight` check. Two `session.prompt`s then raced and the host
  /// refused the loser with "already running", which bounced its message back
  /// onto the queue for the next sweep to race again. [enqueueOrPrompt] has
  /// claimed the turn synchronously for the same reason since 0.7.11.
  @override
  void claimTurnForDrain() {
    promptInFlight = true;
    sendingToHost = true;
    activityLabel = 'Sending to host…';
  }

  @override
  Future<void> sendQueuedPrompt(ChatMessage promoted, {required bool force}) =>
      _runPrompt(
        promoted.content,
        userMessageId: promoted.id,
        // The promoted stamp, not the original: the row on this device was
        // just restamped to sort after the turn that finished, and telling the
        // host the old clock put the same message somewhere else in the thread
        // on every other device.
        userCreatedAt: promoted.createdAt,
        force: force,
      );

  /// Drop a hung prompt chain so Force run / send can make progress again.
  void _breakPromptChain() {
    _promptEpoch++;
    promptInFlight = false;
    _promptTail = Future<void>.value();
  }

  void startListening() {
    _sub?.cancel();
    _sub = _session.updates.listen(
      _onUpdate,
      onError: (Object e) {
        if (isTransientBridgeError(e)) {
          // Same as a clean closed event — reconnect quietly.
          SafeLog.d('session stream dropped', e);
          lastError = null;
          if (!closed && sessionFactory != null && !_suspended) {
            closed = true;
            _scheduleReconnect(immediate: true);
          }
        } else {
          lastError = e.toString();
        }
        notifyListeners();
      },
    );
  }

  void replaceSession(AgentSession session) {
    _sub?.cancel();
    _retryTimer?.cancel();
    _retryTimer = null;
    _clearHostBusyWatchdog();
    final old = _session;
    _session = session;
    if (old != session) {
      unawaited(old.close());
    }
    session.mode = preferredMode;
    session.permissionPolicy = preferredPermissionPolicy;
    pendingPermission = null;
    // An explicit Connect/Send after app suspension owns this new transport.
    // Leaving the runtime marked suspended disabled later recovery even though
    // the replacement session was live.
    _suspended = false;
    closed = false;
    lastError = null;
    reconnecting = false;
    // A live bridge again: the next drop is a fresh situation, so an unfocused
    // chat may spend another wake on it if the queue is still not empty.
    _unfocusedWakeSpent = false;
    // Do NOT clear reconnectAttempts here — attaching is not the same as
    // holding. It is cleared once this bridge has lasted [stableAfter], so
    // a flapping host keeps escalating its backoff and eventually says so
    // instead of looping in silence.
    _armStabilityTimer();
    // A reconnect must not inherit a hung prompt chain from the dead socket.
    _breakPromptChain();
    // Drop sticky "working / Exploring" from the dead bridge immediately.
    // Host status below can re-assert running if the turn is truly still live.
    remoteTurnActive = false;
    promptInFlight = false;
    sendingToHost = false;
    activityLabel = null;
    if (hasActiveTools) {
      unawaited(_finalizeStaleTools(reason: 'reconnect'));
    }
    if (session is AdsmSession) {
      // The bridge was down and the host kept recording. Recover whatever it
      // wrote in the gap before the chat settles on its local copy.
      unawaited(backfillMissingFromHost());
      // And reconcile the busy chrome against what the host says *now*. This
      // used to be an `agents.list` round trip per reconnect; the daemon
      // pushes one tick on `session.subscribe`, so by the time the new
      // session is handed over the answer is usually already here. If it is
      // not — a host that has not been upgraded, or a subscribe still in
      // flight — the next tick settles it within 10 s, and until then the
      // chrome stays cleared rather than guessing.
      _reconcileBusyFromHostTick(session.hostTick);
    }
    startListening();
    unawaited(rememberSessionId());
    notifyListeners();
    onTransportReady?.call(chatId);
    // Pick up anything that was waiting while the socket was down.
    if (!remoteTurnActive && !promptInFlight) {
      _queue.resumeAfterReconcile();
      unawaited(recoverTrailingUserPromptIfStuck());
    }
  }

  /// Force-clear sticky busy chrome, then put back whatever the host says is
  /// genuinely still running.
  ///
  /// Used when the user taps Retry / reconnect while the UI still says
  /// "working" after a dead turn.
  Future<void> resyncBusyFromHost() async {
    if (_disposed) return;
    remoteTurnActive = false;
    promptInFlight = false;
    sendingToHost = false;
    activityLabel = null;
    if (hasActiveTools) {
      await _finalizeStaleTools(reason: 'user-resync');
    } else {
      notifyListeners();
    }
    if (_session is! AdsmSession || closed) return;
    if (_disposed) return;
    _reconcileBusyFromHostTick((_session as AdsmSession).hostTick);
  }

  /// Settle the busy chrome against the host's last push.
  ///
  /// The host is the authority on whether a turn is still running — this
  /// device can be wrong in both directions: a reconnect misses the
  /// `turn_complete` that landed while the bridge was down, and a chat
  /// reattached mid-turn has no local reason to believe anything is running.
  /// A null [chat] means the host has not said yet (a daemon with no tick, a
  /// subscribe still in flight); that is unknown, so nothing is asserted and
  /// the next tick decides.
  void _reconcileBusyFromHostTick(HostChatTick? chat) {
    if (_disposed) return;
    final st = chat?.status ?? '';
    if (st == 'dead') {
      _noteHostStopped(null);
    } else if (st.isNotEmpty) {
      _clearHostStopped();
    }
    if (st == 'idle' || st == 'dead' || st == 'error' || st.isEmpty) {
      remoteTurnActive = false;
      promptInFlight = false;
      sendingToHost = false;
      activityLabel = null;
      if (!_queue.needsRedelivery && outboundQueue.isEmpty) {
        deliveryError = null;
      }
      if (hasActiveTools) {
        unawaited(_finalizeStaleTools(reason: 'reconnect-daemon-$st'));
      }
      notifyListeners();
      if (!closed && st.isNotEmpty) _queue.resumeAfterReconcile();
      return;
    }
    final idleFor = chat?.sinceLastEvent;
    if (st != 'waiting_permission' &&
        idleFor != null &&
        idleFor >= staleRunningAfter) {
      // A `running` the host cannot back with any recent event. Showing it as
      // working is how a chat sat on a spinner for hours.
      unawaited(_showIdleForStaleRunning(idleFor));
      return;
    }
    hostRunningStale = false;
    remoteTurnActive = true;
    promptInFlight = true;
    activityLabel = st == 'waiting_permission'
        ? 'Waiting for permission'
        : 'Working on host…';
    _armHostBusyWatchdog();
    notifyListeners();
  }

  /// The trailing user bubble, if the transcript ends on one.
  ///
  /// A tool row or an assistant answer after it means the host did receive it,
  /// so there is nothing to recover; a system row (a thought, a turn footer)
  /// says nothing either way and is stepped over.
  @override
  ChatMessage? trailingUserMessage() {
    for (var i = entries.length - 1; i >= 0; i--) {
      final e = entries[i];
      if (e.tool != null) return null;
      final m = e.message;
      if (m == null) continue;
      if (m.role == MessageRole.system) continue;
      if (m.role == MessageRole.assistant) return null;
      if (m.role == MessageRole.user) return m;
    }
    return null;
  }

  /// If the transcript ends on a user bubble the host never took, re-queue it
  /// once; see [OutboundQueue.recoverTrailingUserPromptIfStuck].
  Future<void> recoverTrailingUserPromptIfStuck() =>
      _queue.recoverTrailingUserPromptIfStuck();

  /// Store the live ACP session id so the next launch can resume this
  /// conversation instead of starting a fresh one.
  ///
  /// Reconnects can mint a new id (the agent process may have been restarted
  /// under it), and an id that only ever lived in memory is the difference
  /// between resuming with full context and the agent acting like it has never
  /// met you.
  Future<void> rememberSessionId() async {
    final id = _session.sessionId;
    if (id == null) return;
    final current = chatMeta ?? await _db.getChat(chatId);
    if (current == null || current.acpSessionId == id) return;
    chatMeta = current.copyWith(acpSessionId: id, updatedAt: DateTime.now());
    try {
      await _db.upsertChat(chatMeta!);
      onLocalChange?.call(chatId);
    } catch (e) {
      SafeLog.d('persist acp session id failed', e);
    }
  }

  /// Drop a dead ACP resume id and reopen the transport without it.
  Future<void> _recoverFromGoneAcpSession() async {
    try {
      final current = chatMeta ?? await _db.getChat(chatId);
      if (current != null && current.acpSessionId != null) {
        chatMeta = current.copyWith(
          clearAcpSessionId: true,
          updatedAt: DateTime.now(),
        );
        await _db.upsertChat(chatMeta!);
        onLocalChange?.call(chatId);
      }
    } catch (e) {
      SafeLog.d('clear acp session id failed', e);
    }
    if (_session is AdsmSession) {
      (_session as AdsmSession).sessionId = null;
    }
    promptInFlight = false;
    remoteTurnActive = false;
    sendingToHost = false;
    activityLabel = null;
    await _queue.reclaimTurnLostWithSession();
    notifyListeners();
    if (!_suspended && sessionFactory != null && !closed) {
      closed = true;
      _scheduleReconnect(immediate: true);
    }
  }

  /// The trailing run of user bubbles, newest first.
  ///
  /// Only the trailing run counts. The walk used to stop at the first
  /// non-empty assistant message and skip everything else on the way, so a
  /// turn the agent answered with tool calls alone — no text to stop on — was
  /// invisible, and every question before it was force-resent as well. Any
  /// progress recorded after a user message means the host did receive it.
  @override
  List<ChatMessage> trailingUserRun() {
    final lost = <ChatMessage>[];
    for (var i = entries.length - 1; i >= 0; i--) {
      final entry = entries[i];
      if (entry.tool != null) break;
      final m = entry.message;
      if (m == null) continue;
      if (m.role != MessageRole.user) break;
      lost.add(m);
    }
    return lost;
  }

  /// The app is going into the background — stop fighting for a socket the OS
  /// is about to kill. For durable sessions the host agent keeps the turn.
  void suspend() {
    _suspended = true;
    _retryTimer?.cancel();
    _retryTimer = null;
    reconnecting = false;
    // The OS may never let us run again, so get the streaming turn on disk now
    // rather than waiting out the checkpoint debounce.
    _assistantPersistTimer?.cancel();
    _assistantPersistTimer = null;
    unawaited(_writeAssistantProgress());

    // If we were mid-delivery, park the user bubble so resume can re-send.
    if (sendingToHost && !_queue.needsRedelivery) {
      ChatMessage? lastUser;
      for (var i = entries.length - 1; i >= 0; i--) {
        final m = entries[i].message;
        if (m == null) continue;
        if (m.role == MessageRole.user) {
          lastUser = m;
          break;
        }
        if (m.role == MessageRole.assistant) break;
      }
      if (lastUser != null) {
        _queue.needsRedelivery = true;
        unawaited(_queue.requeueUndelivered(lastUser.id));
      }
    }

    if (promptInFlight || _session.isPromptActive || sendingToHost) {
      // Hand the turn to the host: complete the local await so the UI unlocks,
      // then tear down only the SSH ADSM client channel. Daemon + tmux keep working.
      remoteTurnActive = true;
      _session.handOffPrompt();
      promptInFlight = false;
      sendingToHost = false;
      closed = true;
      unawaited(_session.close());
    } else if (!closed) {
      // Idle session — drop the bridge; reconnect on resume.
      closed = true;
      unawaited(_session.close());
    }
    notifyListeners();
  }

  /// Back in the foreground — recover immediately rather than on next tap.
  void resume() {
    _suspended = false;
    if (closed && sessionFactory != null) {
      reconnectAttempts = 0;
      // Drop the "tap Reconnect" notice; we are about to do it automatically.
      lastError = null;
      _scheduleReconnect(immediate: true);
    } else if (!closed) {
      // Bridge survived background — still flush anything parked while paused.
      resumeOutboundQueue();
      unawaited(recoverTrailingUserPromptIfStuck());
    }
  }

  /// Credit the bridge only after it has actually held.
  void _armStabilityTimer() {
    _stabilityTimer?.cancel();
    _stabilityTimer = Timer(stableAfter, () {
      _stabilityTimer = null;
      if (_disposed || closed) return;
      if (reconnectAttempts != 0) {
        SafeLog.d('bridge for $chatId held — clearing reconnect backoff');
      }
      reconnectAttempts = 0;
    });
  }

  Duration _backoffFor(int attempt) {
    final seconds = min(1 << attempt, _maxBackoff.inSeconds);
    // Jitter keeps several chats on the same host from retrying in lockstep.
    final jitterMs = _random.nextInt(400);
    return Duration(milliseconds: seconds * 1000 + jitterMs);
  }

  /// Stop claiming a turn is running when there is no bridge left to hear it
  /// finish.
  ///
  /// Backgrounding hands the turn to the durable host and keeps the working
  /// chrome up on purpose, which is right while a reconnect is still coming.
  /// Once reconnect gives up — attempts exhausted, a fatal SSH failure, or the
  /// host switched off — nothing will ever clear that chrome, and the chat
  /// sits on "Working" for as long as the app stays open.
  void _dropBusyChromeWithoutBridge() {
    if (!isWorking && activityLabel == null) return;
    remoteTurnActive = false;
    promptInFlight = false;
    sendingToHost = false;
    activityLabel = null;
    _clearHostBusyWatchdog();
    if (hasActiveTools) {
      unawaited(_finalizeStaleTools(reason: 'reconnect-gave-up'));
    }
  }

  /// Whether an unfocused chat may open one transport to drain its queue.
  ///
  /// A background chat normally does not fight for a socket: the host is
  /// durable and the chat reconnects when it is opened. But a runtime closed
  /// with something still queued has nothing that will ever send it — every
  /// drain point needs a live session — so the message sat for days while the
  /// chat showed it as sent. One attempt covers that; `_unfocusedWakeSpent`
  /// stops a switched-off host from being dialled forever in the background.
  bool get _mayWakeUnfocusedToDrain =>
      !_unfocusedWakeSpent && (outboundQueue.isNotEmpty || _queue.needsRedelivery);

  bool _unfocusedWakeSpent = false;

  /// The retry currently scheduled is that one grant, so its timer lets it
  /// through even though the chat is still unfocused.
  bool _unfocusedWakeArmed = false;

  void _scheduleReconnect({bool immediate = false}) {
    if (_disposed || _suspended) return;
    // The bridge is down, so it never earned its reset.
    _stabilityTimer?.cancel();
    _stabilityTimer = null;
    var unfocusedWake = false;
    if (!(shouldAutoReconnect?.call() ?? true)) {
      if (!_mayWakeUnfocusedToDrain) {
        reconnecting = false;
        _dropBusyChromeWithoutBridge();
        notifyListeners();
        return;
      }
      unfocusedWake = true;
      _unfocusedWakeSpent = true;
      SafeLog.d(
        'unfocused chat $chatId still holds ${outboundQueue.length} queued '
        'message(s) — one reconnect to drain them',
      );
    }
    final factory = sessionFactory;
    if (factory == null) return;
    if (_retryTimer != null) return;

    if (reconnectAttempts >= maxReconnectAttempts) {
      reconnecting = false;
      _dropBusyChromeWithoutBridge();
      lastError =
          'Could not reconnect after $maxReconnectAttempts attempts. '
          'Tap Reconnect to try again — your chat history is kept.';
      notifyListeners();
      return;
    }

    final delay = immediate ? Duration.zero : _backoffFor(reconnectAttempts);
    reconnectAttempts++;
    reconnecting = true;
    // Don't keep advertising Exploring/tools while the bridge is being rebuilt.
    remoteTurnActive = false;
    promptInFlight = false;
    sendingToHost = false;
    activityLabel = null;
    if (hasActiveTools) {
      unawaited(_finalizeStaleTools(reason: 'reconnect-start'));
    }
    // Drop sticky transport nags — reconnect is already underway.
    if (lastError != null && isTransientBridgeErrorText(lastError!)) {
      lastError = null;
    }
    _unfocusedWakeArmed = unfocusedWake;
    notifyListeners();

    _retryTimer = Timer(delay, () async {
      _retryTimer = null;
      final wake = _unfocusedWakeArmed;
      _unfocusedWakeArmed = false;
      if (_disposed || _suspended) return;
      if (!wake && !(shouldAutoReconnect?.call() ?? true)) {
        reconnecting = false;
        _dropBusyChromeWithoutBridge();
        _notifyUi(immediate: true);
        return;
      }
      try {
        final session = await factory();
        replaceSession(session);
        SafeLog.d('reconnected chat $chatId');
      } catch (e) {
        SafeLog.d('reconnect attempt $reconnectAttempts failed', e);
        if (classifySshFailure(e).isFatal) {
          reconnecting = false;
          _dropBusyChromeWithoutBridge();
          if (e is MissingToolException) {
            lastError =
                'Cannot reconnect: ${e.tool} is not installed on the remote.\n\n'
                '${e.installHint}';
          } else {
            lastError = 'Cannot reconnect: $e';
          }
          notifyListeners();
          return;
        }
        _scheduleReconnect();
      }
    });
  }

  void setPermissionPolicy(PermissionPolicy policy) {
    preferredPermissionPolicy = policy;
    _session.setPermissionPolicy(policy);
    if (policy.fullAccess) pendingPermission = null;
    notifyListeners();
  }

  /// Apply Ask ↔ Full access. Restarts the durable host process when the
  /// `--force` flag must change, so the toolbar choice matches the agent.
  Future<void> applyPermissionPolicy(PermissionPolicy policy) async {
    final needsHostRestart =
        preferredPermissionPolicy.fullAccess != policy.fullAccess;
    setPermissionPolicy(policy);
    if (!needsHostRestart) return;

    final factory = sessionFactory;
    if (factory == null) return;

    _restartingForPolicy = true;
    _retryTimer?.cancel();
    _retryTimer = null;
    reconnecting = true;
    notifyListeners();
    try {
      await _session.close();
      closed = true;
      final session = await factory();
      replaceSession(session);
      // After a policy restart the process is fresh — re-apply session mode.
      if (preferredMode != AgentSessionMode.agent) {
        try {
          await session.setMode(preferredMode);
        } catch (e) {
          SafeLog.d('setMode after permission restart failed', e);
        }
      }
    } catch (e) {
      SafeLog.d('permission policy restart failed', e);
      lastError = 'Could not switch to ${policy.label}: $e';
      reconnecting = false;
      notifyListeners();
      rethrow;
    } finally {
      _restartingForPolicy = false;
    }
  }

  Future<void> setMode(AgentSessionMode mode) async {
    preferredMode = mode;
    await _session.setMode(mode);
    notifyListeners();
  }

  void resolvePermission(Object requestId, String optionId) {
    _session.resolvePermission(requestId, optionId);
    if (pendingPermission?.requestId == requestId) {
      pendingPermission = null;
      notifyListeners();
    }
  }

  /// Load the model catalogue when we resumed an agent that was already running.
  Future<void> ensureModelCatalog(List<Map<String, dynamic>> mcpServers) async {
    // Only skip during an active prompt send — sticky remoteTurnActive / tools
    // used to block the catalogue forever ("cannot get the model list").
    if (promptInFlight || sendingToHost) return;
    if (availableModels.isEmpty) {
      await _restoreCachedModelCatalog();
    }
    await _session.ensureModelCatalog(mcpServers: mcpServers);
    await _persistCachedModelCatalog();
    notifyListeners();
  }

  static String _modelCatalogPrefsKey(String chatId) => 'model_catalog_$chatId';

  Future<void> _persistCachedModelCatalog() async {
    final models = availableModels;
    if (models.isEmpty) return;
    try {
      final prefs = await SharedPreferences.getInstance();
      final encoded = jsonEncode([
        for (final m in models) {'modelId': m.modelId, 'name': m.name},
      ]);
      await prefs.setString(_modelCatalogPrefsKey(chatId), encoded);
    } catch (e) {
      SafeLog.d('persist model catalog cache failed', e);
    }
  }

  Future<void> _restoreCachedModelCatalog() async {
    if (availableModels.isNotEmpty) return;
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_modelCatalogPrefsKey(chatId));
      if (raw == null || raw.isEmpty) return;
      final decoded = jsonDecode(raw);
      if (decoded is! List) return;
      final models = <AgentModel>[
        for (final item in decoded)
          if (item is Map) AgentModel.fromJson(Map<String, dynamic>.from(item)),
      ];
      if (models.isEmpty) return;
      _session.seedModelCatalog(models);
    } catch (e) {
      SafeLog.d('restore model catalog cache failed', e);
    }
  }

  /// Switch model and remember it, so reconnects and restarts keep the choice.
  Future<void> setModel(String modelId) async {
    try {
      await _session.setModel(modelId);
    } on AcpModelSwitchUnsupported {
      SafeLog.d(
        'agent lacks in-session model RPCs; restarting with model=$modelId',
      );
      await _persistModelPreference(modelId);
      await _restartSessionForModel(modelId);
      return;
    } catch (e) {
      // Host idle-stop / recycled FIFO — revive the worker then apply the model.
      if (isTransientBridgeError(e) && sessionFactory != null) {
        SafeLog.d(
          'setModel hit dead FIFO/bridge; reconnecting with model=$modelId',
          e,
        );
        await _persistModelPreference(modelId);
        await _restartSessionForModel(modelId);
        return;
      }
      rethrow;
    }
    await _persistModelPreference(modelId);
    notifyListeners();
  }

  Future<void> _persistModelPreference(String modelId) async {
    final meta = chatMeta;
    if (meta != null) {
      chatMeta = meta.copyWith(modelId: modelId, updatedAt: DateTime.now());
      await _db.upsertChat(chatMeta!);
      onLocalChange?.call(chatId);
    } else {
      final stored = await _db.getChat(chatId);
      if (stored != null) {
        chatMeta = stored.copyWith(modelId: modelId, updatedAt: DateTime.now());
        await _db.upsertChat(chatMeta!);
        onLocalChange?.call(chatId);
      }
    }
    await _persistCachedModelCatalog();
  }

  /// Relaunch the durable agent so startup `--model` / `CLAUDE_ACP_MODEL` apply.
  Future<void> _restartSessionForModel(String modelId) async {
    final factory = sessionFactory;
    if (factory == null) {
      throw StateError(
        'Cannot switch model: agent does not support in-session model '
        'changes and no reconnect factory is available.',
      );
    }

    _restartingForPolicy = true;
    _retryTimer?.cancel();
    _retryTimer = null;
    reconnecting = true;
    notifyListeners();
    try {
      await _session.close();
      closed = true;
      final session = await factory();
      replaceSession(session);
      // Prefer startup --model / preferredModelId; force RPC if still wrong.
      if (session.currentModelId != modelId) {
        try {
          await session.setModel(modelId);
        } on AcpModelSwitchUnsupported {
          // Startup flags/env already applied the model.
        } catch (e) {
          SafeLog.d('post-restart setModel skipped', e);
        }
      }
    } catch (e) {
      SafeLog.d('model switch restart failed', e);
      lastError = 'Could not switch model: $e';
      reconnecting = false;
      notifyListeners();
      rethrow;
    } finally {
      _restartingForPolicy = false;
      reconnecting = false;
      notifyListeners();
    }
  }

  Future<void> prompt(String text, {List<ChatImageRef> images = const []}) =>
      enqueueOrPrompt(text, images: images);

  /// Append the user message, then either start a turn or queue it.
  ///
  /// While a turn is in flight the new message is persisted and kept in
  /// [outboundQueue] only — it is *not* spliced into [entries] mid-turn, so
  /// continuing agent output cannot bury it. The chat UI paints queued bubbles
  /// after the live agent bubble. When the turn finishes (or Force run fires)
  /// the message is promoted into [entries] and then sent.
  Future<void> enqueueOrPrompt(
    String text, {
    List<ChatImageRef> images = const [],
  }) async {
    final trimmed = text.trim();
    if (trimmed.isEmpty && images.isEmpty) return;

    final content = ChatImageCodec.encodeMessage(text: trimmed, images: images);

    final message = ChatMessage(
      id: const Uuid().v4(),
      chatId: chatId,
      role: MessageRole.user,
      content: content,
      createdAt: DateTime.now(),
    );

    // Queue while the host turn is live — barging in used to clear busy chrome
    // and hit "already running", leaving the bubble in the transcript unsent.
    if (promptInFlight ||
        remoteTurnActive ||
        sendingToHost ||
        (closed && sessionFactory != null)) {
      _queue.add(message);
      _writesInFlight++;
      try {
        await _db.insertMessage(message);
        await _queue.persist();
        onLocalChange?.call(chatId);
      } catch (e) {
        SafeLog.d('persist queued message failed', e);
      } finally {
        _writesInFlight--;
      }
      notifyListeners();
      // Bridge is down — wake it when we can so the queue drains.
      if (closed && !_suspended && sessionFactory != null) {
        _scheduleReconnect(immediate: true);
      }
      return;
    }

    // A previous Force run / cancel may have left the chain wedged. Never park
    // a fresh send behind a future that will never complete.
    await _promptTail.timeout(
      const Duration(seconds: 2),
      onTimeout: _breakPromptChain,
    );

    // Finish any leftover text from the previous turn before the new user
    // bubble, otherwise a late flush lands *under* the question with an older
    // clock and the thread looks scrambled.
    await flushAssistantBuffer();
    await commitThought();

    await appendUserMessage(message);
    // Claim the turn *before* the async gap so an Android lifecycle pause
    // cannot idle-close the bridge and orphan the bubble (phone "unresponsive").
    promptInFlight = true;
    sendingToHost = true;
    activityLabel = 'Sending to host…';
    notifyListeners();
    // Do not await the turn — the composer must unlock as soon as the
    // message is accepted. The runtime keeps driving the prompt.
    unawaited(
      _runPrompt(
        content,
        userMessageId: message.id,
        userCreatedAt: message.createdAt,
      ),
    );
  }

  /// Interrupt the current turn and run the next queued message immediately.
  ///
  /// If [messageId] is set, that queued item is preferred; otherwise the head
  /// of the queue. The cancelled turn's partial answer is kept in the
  /// transcript.
  Future<void> forceRun({String? messageId}) async {
    final target = _queue.take(messageId: messageId);
    if (target == null) {
      notifyListeners();
      return;
    }

    // Promote first so the bubble never vanishes if cancel/prompt hangs.
    await _queue.persist();
    final promoted = await promoteQueuedMessage(target);
    notifyListeners();

    _skipAutoDrain = true;
    try {
      _ignoreHostRunningUntil = DateTime.now().add(const Duration(seconds: 20));
      try {
        await _session.cancel().timeout(const Duration(seconds: 8));
      } catch (e) {
        SafeLog.d('cancel before force-run failed', e);
      }
      await flushAssistantBuffer();
      await commitThought();
      _breakPromptChain();
      promptInFlight = false;
      remoteTurnActive = false;
      sendingToHost = false;
      activityLabel = null;
      notifyListeners();
    } finally {
      _skipAutoDrain = false;
    }

    await _runPrompt(
      promoted.content,
      userMessageId: promoted.id,
      // See [resumeOutboundQueue]: send the stamp the transcript got.
      userCreatedAt: promoted.createdAt,
      // Asked for by hand, so it outranks the host's repeat guard — this is
      // the way back if a turn died without answering.
      force: true,
    );
  }

  Future<void> removeFromQueue(String messageId) => _queue.remove(messageId);

  String? _streamMessageId(String? streamId) =>
      streamSegmentMessageId(chatId, streamId);

  bool _knowsMessage(String id) =>
      entries.any((e) => e.messageId == id) || _queue.contains(id);

  /// A message sent into this chat from another device. The host fans every
  /// accepted prompt out to all devices, messenger-style; this device's own
  /// sends come back too and are dropped by id.
  Future<void> _adoptRemoteUserMessage(ChatMessage m) async {
    if (_knowsMessage(m.id)) return;
    try {
      if (await _db.getMessage(m.id) != null) return;
    } catch (_) {}
    if (_disposed || _knowsMessage(m.id)) return;
    entries.add(TranscriptEntry.message(m));
    _maybeTrimResident();
    _writesInFlight++;
    try {
      await _db.upsertMessage(m);
      onLocalChange?.call(chatId);
    } catch (e) {
      SafeLog.d('store remote user message failed', e);
    } finally {
      _writesInFlight--;
    }
    _notifyUi(immediate: true);
  }

  /// Move a queued message into the visible transcript, stamped *now* so it
  /// sorts after the turn that just finished.
  ///
  /// Returns the row as stored, so the send can carry the same clock the
  /// transcript got.
  @override
  Future<ChatMessage> promoteQueuedMessage(ChatMessage message) async {
    for (final e in entries) {
      if (e.messageId == message.id) return e.message ?? message;
    }
    final stamped = ChatMessage(
      id: message.id,
      chatId: message.chatId,
      role: message.role,
      content: message.content,
      createdAt: DateTime.now(),
    );
    entries.add(TranscriptEntry.message(stamped));
    _maybeTrimResident();
    _writesInFlight++;
    try {
      await _db.upsertMessage(stamped);
      onLocalChange?.call(chatId);
    } catch (e) {
      SafeLog.d('promote queued message failed', e);
    } finally {
      _writesInFlight--;
    }
    notifyListeners();
    return stamped;
  }

  Future<void> _runPrompt(
    String text, {
    String? userMessageId,
    DateTime? userCreatedAt,
    bool force = false,
  }) {
    // Chain onto the previous turn so cancel+force-run cannot start a second
    // session/prompt while the first await is still unwinding.
    final epoch = _promptEpoch;
    final run = _promptTail.then((_) {
      if (epoch != _promptEpoch) {
        return _queue.abandonSupersededPrompt(userMessageId);
      }
      return _runPromptBody(
        text,
        userMessageId: userMessageId,
        userCreatedAt: userCreatedAt,
        force: force,
      );
    });
    _promptTail = run.catchError((Object _) {});
    return run;
  }

  Future<void> _runPromptBody(
    String content, {
    String? userMessageId,
    DateTime? userCreatedAt,
    bool force = false,
  }) async {
    if (_disposed) return;
    if (closed) {
      // Bubble may already be in the transcript — park it for reconnect instead
      // of silently returning (common when Android pauses mid-send).
      if (userMessageId != null) {
        _queue.needsRedelivery = true;
        await _queue.requeueUndelivered(userMessageId);
      }
      promptInFlight = false;
      sendingToHost = false;
      activityLabel = null;
      notifyListeners();
      if (!_suspended && sessionFactory != null) {
        _scheduleReconnect(immediate: true);
      }
      return;
    }
    final epoch = _promptEpoch;
    remoteTurnActive = false;
    // Only a refusal for *this* send may suppress the busy chrome below.
    _duplicateRefusedEpoch = null;
    _clearHostBusyWatchdog();
    _ignoreHostRunningUntil = null;
    promptInFlight = true;
    sendingToHost = true;
    deliveryError = null;
    activityLabel = 'Sending to host…';
    _lastHostActivityAt = DateTime.now();
    _armHostBusyWatchdog();
    notifyListeners();
    var transportFailed = false;
    try {
      await flushAssistantBuffer();
      final payload = await ChatImageCodec.toPromptPayload(content);

      Object? lastError;
      for (var attempt = 1; attempt <= 3; attempt++) {
        if (_disposed || closed || epoch != _promptEpoch) {
          // The transport went away, or Force run took over, between retries.
          // Returning here dropped the message: its bubble is in the
          // transcript and no one is holding it any more.
          if (!_disposed) await _queue.abandonSupersededPrompt(userMessageId);
          return;
        }
        try {
          if (attempt > 1) {
            sendingToHost = true;
            activityLabel = 'Retrying delivery ($attempt/3)…';
            notifyListeners();
            await Future<void>.delayed(Duration(milliseconds: 400 * attempt));
          }
          await _session.prompt(
            payload.text,
            images: payload.images,
            userMessageId: userMessageId,
            userCreatedAt: userCreatedAt,
            force: force,
          );
          lastError = null;
          break;
        } catch (e) {
          lastError = e;
          SafeLog.d('prompt delivery attempt $attempt failed', e);
          final retryable =
              classifyPromptFailure(e) == PromptFailure.retryable;
          if (agentNeedsReensure(e)) {
            // The worker cannot be reached — reconnect runs agents.ensure
            // again, restating what the app is already holding. See
            // [kNeedsEnsureMarkers] for why each of these means the same
            // thing; an unrecognised one reaches the UI as a dead chat.
            if (!closed && sessionFactory != null) {
              closed = true;
              _scheduleReconnect(immediate: true);
            }
            rethrow;
          }
          if (!retryable || attempt == 3) rethrow;
        }
      }
      if (lastError != null) throw lastError;

      // Refused as a repeat while we were awaiting the send. Its handler has
      // already settled the chrome — saying Thinking here is what left every
      // reconnected chat working for an answer that was never coming.
      if (_duplicateRefusedEpoch == epoch) {
        _duplicateRefusedEpoch = null;
        sendingToHost = false;
        deliveryError = null;
        _queue.needsRedelivery = false;
        return;
      }

      // Delivered — leave Thinking until turn_complete / idle clears busy.
      // Record it here too, not only on the host's ack: transports that never
      // send `promptAccepted` would otherwise leave no trace that this device
      // handed the message over, and recovery would offer it again next launch.
      if (userMessageId != null) {
        _queue.rememberDelivered(userMessageId);
        _queue.clearForced(userMessageId);
      }
      sendingToHost = false;
      deliveryError = null;
      _queue.needsRedelivery = false;
      activityLabel = 'Thinking';
      promptInFlight = true;
      remoteTurnActive = true;
      _clearHostStopped();
      _noteHostActivity();
      notifyListeners();
      if (userMessageId != null) {
        // Remember it reached the host even if this turn ends up stopped or
        // silent, so reconnect does not mistake the bubble for a lost send.
        // ADSM also says so through `promptAccepted`; a transport that sends
        // no such event is covered here.
        _queue.rememberDelivered(userMessageId);
      }

      // The turn is already over: either it finished while the send was still
      // in flight (short answers do), or nothing started. Either way whatever
      // streamed belongs on disk now, because no turn_complete is coming.
      if (!_session.isPromptActive) {
        if (assistantBuffer.trim().isEmpty && thoughtBuffer.trim().isNotEmpty) {
          assistantBuffer = thoughtBuffer;
          thoughtBuffer = '';
        }
        await flushAssistantBuffer();
        await commitThought();
      }
    } catch (e) {
      SafeLog.d('prompt failed', e);
      // Late failure from a session that Force-run / reconnect already replaced.
      if (epoch != _promptEpoch) {
        transportFailed = true;
      } else if (classifyPromptFailure(e) == PromptFailure.hostBusy) {
        // Host still on the previous turn — park the bubble and wait.
        SafeLog.d('prompt deferred: host still running chat=$chatId');
        remoteTurnActive = true;
        promptInFlight = true;
        sendingToHost = false;
        activityLabel = 'Working on host…';
        _queue.needsRedelivery = true;
        if (userMessageId != null) {
          await _queue.requeueUndelivered(userMessageId);
        }
        _armHostBusyWatchdog();
        _notifyUi();
        return;
      } else if (isTransientBridgeError(e)) {
        // Quiet reconnect — do not leave "Bad state: ADSM channel closed" up.
        lastError = null;
        deliveryError =
            'Trying to reach the host… message may not have been delivered.';
        transportFailed = true;
        if (!closed && sessionFactory != null) {
          closed = true;
          _scheduleReconnect(immediate: true);
        }
      } else {
        lastError = e.toString();
        deliveryError =
            'Message may not have reached the host. Tap Stop and send again.';
        transportFailed = true;
        // Dead bridge / silence timeout — recover so the next send is not wedged.
        if (!closed && sessionFactory != null) {
          closed = true;
          _scheduleReconnect(immediate: true);
        }
      }
    } finally {
      // Superseded by Force run / reconnect — do not touch shared state, but
      // the message still has to go somewhere. Dropping it left a bubble in
      // the transcript that no queue and no turn was holding.
      final superseded = epoch != _promptEpoch;
      if (superseded) {
        await _queue.abandonSupersededPrompt(userMessageId);
      } else {
        sendingToHost = false;
        if (transportFailed) {
          promptInFlight = false;
          remoteTurnActive = false;
          _settleBusyWatchdog();
          _queue.needsRedelivery = true;
          if (userMessageId != null) {
            await _queue.requeueUndelivered(userMessageId);
          }
          notifyListeners();
          if (!closed) _queue.drain();
        } else if (closed && !transportFailed) {
          // Bridge dropped via background handoff. Durable host may still be
          // mid-turn — keep the working indicator until idle arrives.
          remoteTurnActive = true;
          promptInFlight = false;
          _armHostBusyWatchdog();
          notifyListeners();
        } else if (!_session.isPromptActive && !remoteTurnActive) {
          // Turn finished inside the send, or nothing started.
          promptInFlight = false;
          _settleBusyWatchdog();
          notifyListeners();
          if (!closed) _queue.drain();
        } else {
          // Delivered; turn still running on host — keep busy chrome, and
          // keep something watching it. Busy with no watchdog armed is how a
          // chat gets stuck on Working with nothing left to notice.
          _armHostBusyWatchdog();
          notifyListeners();
        }
      }
    }
  }

  /// Lift [messageId] out of the live transcript so the queue can hold it
  /// again. Keeps the DB row; only the in-memory transcript moves.
  @override
  ChatMessage? takeTranscriptMessage(String messageId) {
    ChatMessage? msg;
    for (final e in entries) {
      if (e.messageId == messageId && e.message != null) {
        msg = e.message;
        break;
      }
    }
    if (msg == null) return null;
    entries.removeWhere((e) => e.messageId == messageId);
    _rebuildToolEntryIndexes();
    return msg;
  }

  @override
  void dropTranscriptRows(Set<String> ids) {
    if (ids.isEmpty) return;
    entries.removeWhere(
      (e) => e.messageId != null && ids.contains(e.messageId),
    );
    _rebuildToolEntryIndexes();
  }

  @override
  bool transcriptHas(String messageId) =>
      entries.any((e) => e.messageId == messageId);

  Future<void> _flushTurnBuffers() async {
    if (assistantBuffer.trim().isEmpty && thoughtBuffer.trim().isNotEmpty) {
      assistantBuffer = thoughtBuffer;
      thoughtBuffer = '';
    }
    await flushAssistantBuffer();
    await commitThought();
  }

  /// Drop the busy chrome for a `running` the host cannot back with any
  /// recent event. Not an idle: the queue is left alone and nothing is told
  /// to the host; only what the user sees changes.
  ///
  /// [idleFor] is the host's own `lastEventAgeSec`, which arrives with every
  /// tick — the app never had to ask for it and never has to carry a stale
  /// reading forward. Fresh output, or a tick with a young age, brings the
  /// busy chrome straight back (see [_noteHostActivity]).
  Future<void> _showIdleForStaleRunning(Duration idleFor) async {
    _clearHostBusyWatchdog();
    sendingToHost = false;
    remoteTurnActive = false;
    promptInFlight = false;
    activityLabel = null;
    hostRunningStale = true;
    SafeLog.d(
      'host says running but silent for ${idleFor.inMinutes}m — '
      'showing idle chat=$chatId',
    );
    if (hasActiveTools) {
      await _finalizeStaleTools(reason: 'stale-running');
    } else {
      _notifyUi(immediate: true);
    }
  }

  void _noteHostActivity() {
    _lastHostActivityAt = DateTime.now();
    hostRunningStale = false;
    if (!promptInFlight) {
      promptInFlight = true;
      remoteTurnActive = true;
    }
    // Always re-arm — previously we skipped this while session/prompt was open,
    // so a tool left "in_progress" after the answer finished could choke forever.
    _armHostBusyWatchdog();
  }

  void _armHostBusyWatchdog() {
    _hostBusyWatchdog?.cancel();
    // Tick often enough to notice stalls, but thresholds below decide action.
    _hostBusyWatchdog = Timer(const Duration(seconds: 20), () {
      if (_disposed) return;
      if (!isWorking) return;
      unawaited(_hostBusyWatchdogTick());
    });
  }

  Future<void> _hostBusyWatchdogTick() async {
    if (_disposed || !isWorking) return;

    final silentFor = _lastHostActivityAt == null
        ? const Duration(days: 1)
        : DateTime.now().difference(_lastHostActivityAt!);

    // Mid-turn assistant text ("let me check…") is normal before more tools,
    // so a leftover in_progress row is given minutes, not seconds: ADSM is
    // asked about the host before any busy chrome is cleared.
    final answered = _turnHasAssistantReply;
    final toolStaleAfter = answered
        ? const Duration(minutes: 2)
        : const Duration(minutes: 3);
    final promptStaleAfter = answered
        ? const Duration(minutes: 3)
        : const Duration(minutes: 4);

    // Status is the host's to tell, and it tells it: [AdsmSession.applyTick]
    // folds every push straight into the busy chrome, so the watchdog no
    // longer asks (it used to, with an `agents.list` whose two misses closed
    // the bridge). What is left here is the two things a tick cannot say —
    // this device's bridge is gone, and this device's send never landed.
    if (_session is AdsmSession) {
      final adsm = _session as AdsmSession;
      if (!adsm.bridgeClient.isOpen) {
        if (silentFor >= const Duration(seconds: 35)) {
          SafeLog.d(
            'watchdog: ADSM bridge closed after ${silentFor.inSeconds}s '
            'silence — clear sticky busy chat=$chatId',
          );
          await _clearStickyBusyAfterLostHost(
            reason: 'bridge-closed',
            notifyLost: true,
          );
          return;
        }
        _armHostBusyWatchdog();
        return;
      }

      // The bridge is open but the host has gone quiet — no events and no
      // ticks. [HostLinkSupervisor] is probing it and will close it if it is
      // really gone, but the spinner must not wait for that: unlock rather
      // than keep advertising Exploring/tools for a host we cannot hear.
      // A host that has never ticked is unknown, not silent — a daemon that
      // predates the tick would otherwise have every long shell command read
      // as a lost host.
      final tickAge = _hostTickAge(adsm);
      final hostSilent = tickAge != null && tickAge >= _hostTickStale;
      final lostAfter = answered
          ? const Duration(seconds: 45)
          : const Duration(seconds: 75);
      if (hostSilent && silentFor >= lostAfter) {
        SafeLog.d(
          'watchdog: no host tick for '
          '${tickAge.inSeconds}s and ${silentFor.inSeconds}s silence '
          'chat=$chatId',
        );
        await _clearStickyBusyAfterLostHost(
          reason: 'host-silent',
          notifyLost: true,
        );
        return;
      }
      if (sendingToHost && silentFor >= const Duration(seconds: 45)) {
        SafeLog.d(
          'watchdog: delivery stall ${silentFor.inSeconds}s chat=$chatId',
        );
        await _watchdogUnstickPrompt();
        return;
      }
      _armHostBusyWatchdog();
      return;
    }

    if (hasActiveTools) {
      if (silentFor >= toolStaleAfter) {
        await _finalizeStaleTools(reason: 'watchdog-silent-tools');
      } else {
        _armHostBusyWatchdog();
      }
      return;
    }

    // Stuck in delivery (SSH/ADSM never acked) — fail fast vs long Thinking.
    if (sendingToHost && silentFor >= const Duration(seconds: 25)) {
      SafeLog.d(
        'watchdog: delivery stall ${silentFor.inSeconds}s chat=$chatId',
      );
      await _watchdogUnstickPrompt();
      return;
    }

    // Hung on "Thinking" with no tools and no host events.
    if (_session.isPromptActive && silentFor >= promptStaleAfter) {
      SafeLog.d(
        'watchdog: silent prompt ${silentFor.inSeconds}s chat=$chatId — unstick',
      );
      await _watchdogUnstickPrompt();
      return;
    }

    // Sticky remoteTurnActive with silence: host likely finished while we
    // missed turn_complete. Clear after a short grace period (non-durable).
    if (remoteTurnActive &&
        !_session.isPromptActive &&
        silentFor >= const Duration(seconds: 25)) {
      SafeLog.d(
        'watchdog: clear sticky remoteTurnActive after '
        '${silentFor.inSeconds}s silence chat=$chatId',
      );
      remoteTurnActive = false;
      promptInFlight = false;
      sendingToHost = false;
      activityLabel = null;
      notifyListeners();
      if (!closed) _queue.drain();
      return;
    }

    // Still awaiting a live local prompt — keep polling.
    if (_session.isPromptActive) {
      _armHostBusyWatchdog();
      return;
    }

    // Silence after reconnect: host likely finished while we were away.
    remoteTurnActive = false;
    promptInFlight = false;
    sendingToHost = false;
    activityLabel = null;
    _notifyUi(immediate: true);
    if (!closed) _queue.drain();
  }

  /// True when this turn already produced visible progress (answer / tools).
  bool get _turnHasProgress {
    for (var i = entries.length - 1; i >= 0; i--) {
      final m = entries[i].message;
      if (m != null && m.role == MessageRole.user) break;
      if (m != null &&
          m.role == MessageRole.assistant &&
          m.content.trim().isNotEmpty) {
        return true;
      }
      if (entries[i].tool != null) return true;
    }
    if (assistantBuffer.trim().isNotEmpty) return true;
    if (thoughtBuffer.trim().isNotEmpty) return true;
    return false;
  }

  /// True when the agent already posted a visible answer this turn.
  bool get _turnHasAssistantReply {
    if (assistantBuffer.trim().isNotEmpty) return true;
    for (var i = entries.length - 1; i >= 0; i--) {
      final m = entries[i].message;
      if (m != null && m.role == MessageRole.user) break;
      if (m != null &&
          m.role == MessageRole.assistant &&
          m.content.trim().isNotEmpty) {
        return true;
      }
    }
    return false;
  }

  Future<void> _clearStickyBusyAfterLostHost({
    required String reason,
    required bool notifyLost,
  }) async {
    _clearHostBusyWatchdog();
    if (hasActiveTools) {
      await _finalizeStaleTools(reason: reason);
    }
    promptInFlight = false;
    remoteTurnActive = false;
    sendingToHost = false;
    activityLabel = null;
    if (notifyLost) {
      deliveryError =
          'Lost contact with the host — status may be stale. Tap Retry or check VPN.';
    }
    _notifyUi(immediate: true);
    if (!closed) _queue.drain();
  }

  Future<void> _watchdogUnstickPrompt() async {
    final hadProgress = _turnHasProgress;
    final wasSending = sendingToHost;

    // Always cancel — leaving a durable turn "unlocked" in the UI while the
    // host kept running made follow-ups look sent and then hang forever.
    try {
      await _session.cancel().timeout(const Duration(seconds: 5));
    } catch (e) {
      SafeLog.d('watchdog prompt cancel failed', e);
    }

    await flushAssistantBuffer();
    await commitThought();
    _breakPromptChain();
    promptInFlight = false;
    remoteTurnActive = false;
    sendingToHost = false;
    activityLabel = null;
    if (wasSending && !hadProgress) {
      deliveryError =
          'Could not reach the host. Check the connection and send again.';
      lastError = deliveryError;
    } else if (!hadProgress) {
      lastError =
          'Agent went quiet with no reply (often a large image or a stuck turn). '
          'Tap Stop if it hangs again, or resend with a smaller screenshot.';
    } else {
      lastError = null;
      deliveryError = null;
    }
    notifyListeners();
    if (!closed) _queue.drain();
  }

  /// Mark leftover pending/running tools finished so [isWorking] can clear.
  Future<void> _finalizeStaleTools({required String reason}) async {
    final active = [
      for (final e in entries)
        if (e.tool?.isActive ?? false) e.tool!,
    ];
    if (active.isEmpty) {
      remoteTurnActive = false;
      // Don't clear promptInFlight while session/prompt is genuinely open —
      // only release the UI busy flags that tools were holding.
      if (!_session.isPromptActive) promptInFlight = false;
      activityLabel = null;
      notifyListeners();
      if (!closed && !promptInFlight) _queue.drain();
      return;
    }
    SafeLog.d(
      'finalizing ${active.length} stale tool(s) ($reason) chat=$chatId',
    );
    for (final tool in active) {
      await _upsertTool(
        tool.merge(status: 'completed', rawOutput: tool.rawOutput ?? ''),
      );
    }
    remoteTurnActive = false;
    activityLabel = null;
    if (!_session.isPromptActive) {
      promptInFlight = false;
    } else {
      // Prompt RPC still open, but stop advertising a phantom tool. Show
      // Thinking until the real end_turn / prompt return arrives.
      activityLabel = 'Thinking';
    }
    notifyListeners();
    if (!closed && !promptInFlight) _queue.drain();
  }

  /// Stand the watchdog down only if the chat has actually stopped looking
  /// busy.
  ///
  /// Several turn-ending paths clear the prompt flags and cancel the watchdog
  /// in one breath, but a tool row the host never closed keeps [isWorking]
  /// true — and then nothing is left to notice. That is how a chat ends up
  /// saying "Agent is busy" with an idle host behind it.
  void _settleBusyWatchdog() {
    if (isWorking) {
      _armHostBusyWatchdog();
    } else {
      _clearHostBusyWatchdog();
    }
  }

  /// Whether anything is currently watching the busy chrome.
  @visibleForTesting
  bool get hasBusyWatchdog => _hostBusyWatchdog != null;

  /// Three missed host pushes. The daemon ticks every 10 s, so this is the
  /// point where "the host has not said anything" stops being a slow moment.
  static const _hostTickStale = Duration(seconds: 35);

  /// How long since the host last said where this chat stands, or null when
  /// it has never said (a daemon with no tick, or a subscribe still in
  /// flight — unknown, not dead).
  Duration? _hostTickAge(AdsmSession session) {
    final at = session.hostTickAt;
    if (at == null) return null;
    final age = DateTime.now().difference(at);
    return age.isNegative ? Duration.zero : age;
  }

  void _clearHostBusyWatchdog() {
    _hostBusyWatchdog?.cancel();
    _hostBusyWatchdog = null;
  }

  /// When set, ignore host `running` status until this time (user pressed Stop).
  DateTime? _ignoreHostRunningUntil;

  bool get _suppressHostRunning {
    final until = _ignoreHostRunningUntil;
    return until != null && DateTime.now().isBefore(until);
  }

  /// User-facing unblock when the UI is stuck on "Agent is working".
  Future<void> unstick() async {
    _clearHostBusyWatchdog();
    // Always cancel — after ADSM prompt-accept, [isPromptActive] is false while
    // the durable turn (and long shell polls) keep running on the host. Skipping
    // cancel left Stop as a no-op and "Thinking…" stuck forever.
    _ignoreHostRunningUntil = DateTime.now().add(const Duration(seconds: 20));
    try {
      await _session.cancel().timeout(const Duration(seconds: 8));
    } catch (e) {
      SafeLog.d('unstick cancel failed', e);
    }
    if (hasActiveTools) {
      await _finalizeStaleTools(reason: 'unstick');
    }
    await flushAssistantBuffer();
    await commitThought();
    _breakPromptChain();
    promptInFlight = false;
    remoteTurnActive = false;
    sendingToHost = false;
    activityLabel = null;
    lastError = null;
    deliveryError = null;
    notifyListeners();
    if (closed && sessionFactory != null && !_suspended) {
      _scheduleReconnect(immediate: true);
    } else {
      _queue.drain();
    }
  }

  void _onUpdate(AcpUpdate update) {
    switch (update.kind) {
      case AcpUpdateKind.ignored:
        break;
      case AcpUpdateKind.userMessage:
        final m = update.message;
        if (m != null && m.chatId == chatId) {
          unawaited(_adoptRemoteUserMessage(m));
        }
      case AcpUpdateKind.notice:
        // The host explaining itself (idle for a long time, still running).
        // Same path as a message from another device: show it, keep it.
        final m = update.message;
        if (m != null && m.chatId == chatId) {
          unawaited(_adoptRemoteUserMessage(m));
        }
      case AcpUpdateKind.status:
        // Only accept ACP-suggested titles while the row is still a placeholder
        // ("New agent"). User renames must stick across devices.
        if (update.title != null &&
            update.title!.isNotEmpty &&
            chatMeta != null &&
            chatMeta!.isPlaceholderTitle) {
          final now = DateTime.now();
          chatMeta = chatMeta!.copyWith(
            title: update.title,
            titleUpdatedAt: now,
            updatedAt: now,
          );
          unawaited(_db.upsertChat(chatMeta!));
          onLocalChange?.call(chatId);
        }
        notifyListeners();
      case AcpUpdateKind.activity:
        final label = update.text.trim();
        // The host explains an idle stop through an activity label right
        // after the status. Keep it; it is the best wording we have.
        if (hostStopped && label.isNotEmpty) hostStoppedReason = label;
        activityLabel = label.isEmpty ? null : label;
        if (activityLabel != null) {
          if (sendingToHost && activityLabel != 'Sending to host…') {
            sendingToHost = false;
          }
          _noteHostActivity();
        } else {
          // ADSM clears the chip between phases — keep the watchdog armed, but
          // do not treat the clear as fresh host work (that froze "Exploring…"
          // forever after the answer already landed).
          _armHostBusyWatchdog();
        }
        _notifyUi();
      case AcpUpdateKind.promptAccepted:
        sendingToHost = false;
        deliveryError = null;
        if (update.text.isNotEmpty) _queue.rememberDelivered(update.text);
        activityLabel = 'Thinking';
        _noteHostActivity();
        _notifyUi(immediate: true);
      case AcpUpdateKind.promptDuplicate:
        // The host already ran this message. It is delivered, so clear the
        // retry chrome — but nothing new is coming, so do not claim Thinking.
        if (update.text.isNotEmpty) _queue.rememberDelivered(update.text);
        // The refusal travels up the update stream, which runs a turn of the
        // loop before `prompt()`'s caller resumes. Mark the epoch so the send
        // path knows not to put the busy chrome straight back.
        _duplicateRefusedEpoch = _promptEpoch;
        sendingToHost = false;
        deliveryError = null;
        _queue.needsRedelivery = false;
        if (!_session.isPromptActive) {
          promptInFlight = false;
          remoteTurnActive = false;
          activityLabel = null;
          _settleBusyWatchdog();
          if (!closed) _queue.drain();
        }
        _notifyUi(immediate: true);
      case AcpUpdateKind.daemonStatus:
        final st = update.text.trim().toLowerCase();
        if (st == 'dead') {
          // Not the same as idle: idle means the turn finished, dead means
          // the agent is gone. Collapsing them is what made the chat claim
          // "live" while nothing was running.
          _noteHostStopped(null);
        } else {
          _clearHostStopped();
        }
        if (st == 'idle' || st == 'dead' || st == 'error') {
          // Host is done — even if some tool rows never got a terminal status.
          _clearHostBusyWatchdog();
          sendingToHost = false;
          remoteTurnActive = false;
          activityLabel = null;
          _completePendingToolUpdates();
          if (_session.isPromptActive && _session is AdsmSession) {
            (_session as AdsmSession).handOffPrompt();
          }
          // Idle can arrive without turn_complete (missed journal) — flush so
          // we do not leave a shimmering Thinking fold while status says live.
          unawaited(_flushTurnBuffers());
          if (hasActiveTools) {
            unawaited(_finalizeStaleTools(reason: 'daemon-$st'));
          } else {
            promptInFlight = false;
            _notifyUi(immediate: true);
            if (!closed) _queue.drain();
          }
        } else if (st == 'waiting_permission') {
          if (_suppressHostRunning) break;
          sendingToHost = false;
          remoteTurnActive = true;
          promptInFlight = true;
          activityLabel = 'Waiting for permission';
          _noteHostActivity();
          _notifyUi(immediate: true);
        } else if (st == 'running' || st == 'starting') {
          // User pressed Stop — a tick from before the cancel landed must not
          // put the busy chrome back.
          if (_suppressHostRunning) break;
          final idleFor = update.hostIdleFor;
          if (idleFor != null && idleFor >= staleRunningAfter) {
            unawaited(_showIdleForStaleRunning(idleFor));
            break;
          }
          hostRunningStale = false;
          // Host still on a turn — keep busy chrome even when journal events
          // went quiet (HPC polls, long shell). Re-attach after a false idle.
          sendingToHost = false;
          remoteTurnActive = true;
          promptInFlight = true;
          activityLabel = activityLabel?.isNotEmpty == true
              ? activityLabel
              : 'Working on host…';
          _noteHostActivity();
          _notifyUi();
        }
      case AcpUpdateKind.mode:
        _notifyUi(immediate: true);
      case AcpUpdateKind.delta:
        _noteHostActivity();
        if (lastError != null || deliveryError != null) {
          lastError = null;
          deliveryError = null;
        }
        activityLabel ??= 'Writing';
        if (thoughtBuffer.isNotEmpty) {
          unawaited(commitThought());
        }
        _appendAssistantText(update.text);
        // Assign id immediately so the live bubble and the checkpointed row
        // share one identity (avoids double-painting when id was still null).
        _assistantMessageId ??=
            _streamMessageId(update.streamId) ?? const Uuid().v4();
        _assistantStartedAt ??= DateTime.now();
        if (update.text.trim().isNotEmpty) {
          onAssistantText?.call(update.text);
        }
        _scheduleAssistantPersist();
        _notifyUi();
      case AcpUpdateKind.thought:
        _noteHostActivity();
        if (lastError != null || deliveryError != null) {
          lastError = null;
          deliveryError = null;
        }
        activityLabel ??= 'Thinking';
        if (assistantBuffer.isNotEmpty) {
          unawaited(flushAssistantBuffer());
        }
        if (thoughtBuffer.isEmpty) {
          _thoughtMessageId = _streamMessageId(update.streamId);
        }
        _appendThoughtText(update.text);
        _notifyUi();
      case AcpUpdateKind.tool:
        final tool = update.tool;
        if (tool == null) break;
        _noteHostActivity();
        if (lastError != null || deliveryError != null) {
          lastError = null;
          deliveryError = null;
        }
        if (tool.isActive) {
          // Name the delegate, so the header says who is working, not just what.
          final agent = tool.isSubagent ? tool.subagentTypeLabel : null;
          activityLabel = agent == null
              ? tool.displayTitle
              : '$agent subagent · ${tool.subagentTask ?? tool.displayTitle}';
        }
        if (assistantBuffer.isNotEmpty) {
          unawaited(flushAssistantBuffer());
        }
        if (thoughtBuffer.isNotEmpty) {
          unawaited(commitThought());
        }
        unawaited(_upsertTool(tool));
      case AcpUpdateKind.permission:
        pendingPermission = update.permissionRequest;
        activityLabel = 'Waiting for permission';
        _notifyUi(immediate: true);
      case AcpUpdateKind.error:
        final msg = update.text.trim();
        if (msg.isEmpty) break;
        if (isAcpSessionGoneText(msg)) {
          // Stale Claude session after Stop/cancel — clear resume id and
          // soft-reconnect so the next message gets session/new.
          lastError =
              'Agent session expired after stop — reconnecting with a fresh session…';
          unawaited(_recoverFromGoneAcpSession());
          _notifyUi(immediate: true);
          break;
        }
        if (isTransientBridgeErrorText(msg)) {
          // e.g. "FIFO not attached" after host idle-stop — quiet reconnect.
          lastError = null;
          deliveryError = 'Host agent paused — reconnecting…';
          if (!closed && sessionFactory != null && !_suspended) {
            closed = true;
            _scheduleReconnect(immediate: true);
          }
          _notifyUi(immediate: true);
          break;
        }
        lastError = msg;
        _notifyUi(immediate: true);
      case AcpUpdateKind.closed:
        // Unlock the composer immediately — a hanging prompt would otherwise
        // keep the spinner up while reconnect runs underneath.
        if (promptInFlight && !remoteTurnActive) {
          promptInFlight = false;
        }
        activityLabel = null;
        _completePendingToolUpdates();
        unawaited(flushAssistantBuffer());
        unawaited(commitThought());
        closed = true;
        if (sessionFactory != null) {
          // Recover quietly. A suspended runtime reconnects from resume()
          // instead, so in neither case is there anything for the user to do.
          // Intentional Ask ↔ Full access recycle handles its own reconnect.
          if (!_suspended && !_restartingForPolicy) _scheduleReconnect();
        }
        // No "tap Reconnect" nag — auto-reconnect handles it when possible.
        _notifyUi(immediate: true);
      case AcpUpdateKind.usage:
        if (update.tokensUsed != null) {
          usageTokensUsed = update.tokensUsed;
        }
        if (update.contextSize != null) {
          usageContextSize = update.contextSize;
        }
        _notifyUi();
      case AcpUpdateKind.turnComplete:
        // Flush streaming buffers once the host turn ends, then record
        // per-command code delta + token footer.
        unawaited(() async {
          await _flushTurnBuffers();
          await _persistTurnStats();
        }());
        // Clearing promptInFlight here while a local await is open lets a new
        // send race ahead — only clear UI busy when nothing owns the prompt.
        _clearHostBusyWatchdog();
        sendingToHost = false;
        remoteTurnActive = false;
        activityLabel = null;
        _completePendingToolUpdates();
        if (hasActiveTools) {
          // end_turn with rows still "in_progress" — agent will not send more
          // updates for them. Finalize so the UI does not choke forever.
          unawaited(_finalizeStaleTools(reason: 'turnComplete'));
        } else if (!_session.isPromptActive) {
          promptInFlight = false;
          _notifyUi(immediate: true);
          if (!closed) _queue.drain();
        } else {
          _notifyUi(immediate: true);
        }
        break;
    }
  }

  /// Persist `+X -Y · Z φ · N τ` for the turn that just finished.
  Future<void> _persistTurnStats() async {
    if (_disposed) return;
    final code = turnCodeDelta;
    final tokens = usageTokensUsed;
    final size = usageContextSize;
    if (code.isEmpty && tokens == null) return;

    // Avoid stacking duplicates when turn_complete fires more than once.
    for (var i = entries.length - 1; i >= 0; i--) {
      final m = entries[i].message;
      if (m == null) continue;
      if (m.role == MessageRole.user) break;
      if (m.role == MessageRole.system &&
          TurnStatsMessage.isTurnStats(m.content)) {
        return;
      }
    }

    final message = ChatMessage(
      id: const Uuid().v4(),
      chatId: chatId,
      role: MessageRole.system,
      content: TurnStatsMessage.encode(
        added: code.added,
        removed: code.removed,
        files: code.fileCount,
        tokensUsed: tokens,
        contextSize: size,
      ),
      createdAt: DateTime.now(),
    );
    entries.add(TranscriptEntry.message(message));
    _maybeTrimResident();
    _writesInFlight++;
    try {
      await _db.insertMessage(message);
      onLocalChange?.call(chatId);
    } catch (e) {
      SafeLog.d('persist turn stats failed', e);
    } finally {
      _writesInFlight--;
    }
    notifyListeners();
  }

  Future<void> commitThought() async {
    final text = thoughtBuffer.trim();
    thoughtBuffer = '';
    final streamedId = _thoughtMessageId;
    _thoughtMessageId = null;
    if (text.isEmpty) {
      _notifyUi();
      return;
    }
    final message = ChatMessage(
      id: streamedId ?? const Uuid().v4(),
      chatId: chatId,
      role: MessageRole.system,
      content: ThoughtMessage.encode(text),
      createdAt: DateTime.now(),
    );
    entries.add(TranscriptEntry.message(message));
    _maybeTrimResident();
    _writesInFlight++;
    try {
      await _db.insertMessage(message);
      onLocalChange?.call(chatId);
    } catch (e) {
      SafeLog.d('persist thought failed', e);
    } finally {
      _writesInFlight--;
    }
    _notifyUi(immediate: true);
  }

  /// Checkpoint the streaming turn to disk shortly after output stops arriving.
  ///
  /// Without this the whole answer lives only in memory until the turn ends, so
  /// a crash, a prompt timeout, or the process being killed loses everything
  /// the user could already read on screen.
  void _scheduleAssistantPersist() {
    _assistantPersistTimer?.cancel();
    _assistantPersistTimer = Timer(const Duration(seconds: 2), () {
      _assistantPersistTimer = null;
      unawaited(_writeAssistantProgress());
    });
  }

  Future<void> flushAssistantBuffer() async {
    _assistantPersistTimer?.cancel();
    _assistantPersistTimer = null;
    final text = assistantBuffer.trim();
    assistantBuffer = '';
    if (text.isEmpty) {
      // A checkpointed row with no final text would be an empty bubble.
      _assistantMessageId = null;
      _assistantStartedAt = null;
      _notifyUi();
      return;
    }
    final message = _assistantSnapshot(text);
    _assistantMessageId = null;
    _assistantStartedAt = null;
    _upsertAssistantEntry(message);
    _writesInFlight++;
    try {
      await _db.upsertMessage(message);
      onLocalChange?.call(chatId);
    } catch (e) {
      SafeLog.d('persist assistant failed', e);
    } finally {
      _writesInFlight--;
    }
    _notifyUi(immediate: true);
  }

  /// Keep the live answer in [entries] as it grows so the bubble does not
  /// vanish when [isWorking] clears a tick before [flushAssistantBuffer].
  void _upsertAssistantEntry(ChatMessage message) {
    final index = entries.indexWhere((e) => e.messageId == message.id);
    if (index >= 0) {
      entries[index] = TranscriptEntry.message(message);
    } else {
      entries.add(TranscriptEntry.message(message));
      _maybeTrimResident();
    }
  }

  /// The in-progress turn as a row. Id and timestamp are stable for the whole
  /// turn so repeated writes land on the same message.
  ChatMessage _assistantSnapshot(String text) {
    return ChatMessage(
      id: _assistantMessageId ??= const Uuid().v4(),
      chatId: chatId,
      role: MessageRole.assistant,
      content: text,
      createdAt: _assistantStartedAt ??= DateTime.now(),
    );
  }

  Future<void> _writeAssistantProgress() async {
    final text = assistantBuffer.trim();
    if (text.isEmpty) return;
    final message = _assistantSnapshot(text);
    // Disk checkpoint only — do not mutate [entries] while the live buffer is
    // painting. Updating entries on every checkpoint invalidated the transcript block
    // cache and re-parsed every visible GptMarkdown bubble.
    _writesInFlight++;
    try {
      await _db.upsertMessage(message);
      onLocalChange?.call(chatId);
    } catch (e) {
      SafeLog.d('checkpoint assistant failed', e);
    } finally {
      _writesInFlight--;
    }
  }

  Future<void> _upsertTool(ToolCallState tool) {
    if (tool.isActive) {
      // Tool stdout/progress can arrive dozens of times a second. Keep only
      // the newest state for each tool and persist a short batch.
      _pendingToolUpdates[tool.toolCallId] = tool;
      _toolFlushTimer ??= Timer(const Duration(milliseconds: 400), () {
        _toolFlushTimer = null;
        unawaited(_flushPendingToolUpdates());
      });
      return Future<void>.value();
    }

    // A terminal update must win over any queued active snapshot.
    _pendingToolUpdates.remove(tool.toolCallId);
    return _serializeToolUpsert(tool);
  }

  Future<void> _flushPendingToolUpdates() async {
    if (_pendingToolUpdates.isEmpty) return;
    final batch = _pendingToolUpdates.values.toList(growable: false);
    _pendingToolUpdates.clear();
    for (final tool in batch) {
      await _serializeToolUpsert(tool);
    }
  }

  void _completePendingToolUpdates() {
    if (_pendingToolUpdates.isEmpty) return;
    _toolFlushTimer?.cancel();
    _toolFlushTimer = null;
    final pending = _pendingToolUpdates.values.toList(growable: false);
    _pendingToolUpdates.clear();
    for (final tool in pending) {
      unawaited(
        _serializeToolUpsert(
          tool.merge(status: 'completed', rawOutput: tool.rawOutput ?? ''),
        ),
      );
    }
  }

  Future<void> _serializeToolUpsert(ToolCallState tool) {
    final run = _toolUpsertTail.then((_) => _upsertToolUnlocked(tool));
    _toolUpsertTail = run.catchError((Object e) {
      SafeLog.d('tool upsert failed', e);
    });
    return run;
  }

  Future<void> _upsertToolUnlocked(ToolCallState tool) async {
    // The index makes repeated output updates O(1). Only scan when importing a
    // legacy runtime that has not populated the index yet.
    final knownIndex = _toolEntryIndexes[tool.toolCallId];
    final dupIndexes = knownIndex == null
        ? <int>[
            for (var i = 0; i < entries.length; i++)
              if (entries[i].tool?.toolCallId == tool.toolCallId) i,
          ]
        : <int>[knownIndex];
    if (dupIndexes.length > 1) {
      final keep = dupIndexes.first;
      var mergedTool =
          _payloadOrSummary(entries[keep].tool!) ?? entries[keep].tool!;
      final orphanIds = <String>[];
      for (var d = 1; d < dupIndexes.length; d++) {
        final idx = dupIndexes[d];
        final other =
            _payloadOrSummary(entries[idx].tool!) ?? entries[idx].tool!;
        mergedTool = mergedTool.merge(
          title: other.title,
          kind: other.kind,
          status: other.status,
          locations: other.locations.isEmpty ? null : other.locations,
          rawInput: other.rawInput,
          rawOutput: other.rawOutput,
          content: other.content,
        );
        final oid = entries[idx].messageId;
        if (oid != null) orphanIds.add(oid);
      }
      for (var d = dupIndexes.length - 1; d >= 1; d--) {
        entries.removeAt(dupIndexes[d]);
      }
      for (final oid in orphanIds) {
        try {
          await _db.deleteMessage(oid);
        } catch (e) {
          SafeLog.d('delete dup tool row failed', e);
        }
      }
      final keepId =
          entries[keep].messageId ?? _toolMessageIds[tool.toolCallId];
      final full = mergedTool.merge(
        title: tool.title,
        kind: tool.kind,
        status: tool.status,
        locations: tool.locations.isEmpty ? null : tool.locations,
        rawInput: tool.rawInput,
        rawOutput: tool.rawOutput,
        content: tool.content,
      );
      entries[keep] = TranscriptEntry.tool(
        _uiToolSummary(full),
        messageId: keepId,
        createdAt: entries[keep].createdAt,
      );
      if (keepId != null) {
        _toolMessageIds[tool.toolCallId] = keepId;
        try {
          await _db.updateMessage(
            ChatMessage(
              id: keepId,
              chatId: chatId,
              role: MessageRole.tool,
              content: jsonEncode(full.toJson()),
              createdAt: DateTime.now(),
            ),
          );
        } catch (e) {
          SafeLog.d('update merged tool failed', e);
        }
      }
      _rebuildToolEntryIndexes();
      _scheduleCodeDeltaPersist();
      _notifyUi();
      return;
    }

    final index = knownIndex ?? (dupIndexes.isEmpty ? -1 : dupIndexes.first);
    if (index >= 0) {
      final prev =
          _payloadOrSummary(entries[index].tool!) ?? entries[index].tool!;
      final merged = prev.merge(
        title: tool.title,
        kind: tool.kind,
        status: tool.status,
        locations: tool.locations.isEmpty ? null : tool.locations,
        rawInput: tool.rawInput,
        rawOutput: tool.rawOutput,
        content: tool.content,
      );
      final msgId =
          entries[index].messageId ?? _toolMessageIds[tool.toolCallId];
      entries[index] = TranscriptEntry.tool(
        _uiToolSummary(merged),
        messageId: msgId,
        createdAt: entries[index].createdAt,
      );
      if (msgId != null) {
        final message = ChatMessage(
          id: msgId,
          chatId: chatId,
          role: MessageRole.tool,
          content: jsonEncode(merged.toJson()),
          createdAt: DateTime.now(),
        );
        try {
          await _db.updateMessage(message);
          onLocalChange?.call(chatId);
        } catch (e) {
          SafeLog.d('update tool message failed', e);
        }
      }
    } else {
      final existingId = _toolMessageIds[tool.toolCallId];
      final msgId = existingId ?? const Uuid().v4();
      _toolMessageIds[tool.toolCallId] = msgId;
      entries.add(TranscriptEntry.tool(_uiToolSummary(tool), messageId: msgId));
      _toolEntryIndexes[tool.toolCallId] = entries.length - 1;
      final message = ChatMessage(
        id: msgId,
        chatId: chatId,
        role: MessageRole.tool,
        content: jsonEncode(tool.toJson()),
        createdAt: DateTime.now(),
      );
      try {
        if (existingId != null) {
          await _db.updateMessage(message);
        } else {
          await _db.insertMessage(message);
        }
        onLocalChange?.call(chatId);
      } catch (e) {
        SafeLog.d('insert tool message failed', e);
      }
    }
    _maybeTrimResident();
    _scheduleCodeDeltaPersist();
    _notifyUi();
  }

  void _scheduleCodeDeltaPersist() {
    _codeDeltaPersistTimer?.cancel();
    _codeDeltaPersistTimer = Timer(const Duration(seconds: 2), () {
      unawaited(_persistCodeDelta());
    });
  }

  Future<void> _persistCodeDelta() async {
    if (_disposed) return;
    final stats = codeDelta;
    final meta = chatMeta;
    if (meta == null) return;
    final today = codeDeltaLocalDayKey();
    final sameDay = meta.codeDeltaDay == null || meta.codeDeltaDay == today;
    // New local day — do not carry yesterday's persisted totals forward.
    final added = sameDay
        ? (stats.added > meta.linesAdded ? stats.added : meta.linesAdded)
        : stats.added;
    final removed = sameDay
        ? (stats.removed > meta.linesRemoved
              ? stats.removed
              : meta.linesRemoved)
        : stats.removed;
    final files = sameDay
        ? (stats.fileCount > meta.filesChanged
              ? stats.fileCount
              : meta.filesChanged)
        : stats.fileCount;
    if (sameDay &&
        meta.linesAdded == added &&
        meta.linesRemoved == removed &&
        meta.filesChanged == files) {
      return;
    }
    final updated = meta.copyWith(
      linesAdded: added,
      linesRemoved: removed,
      filesChanged: files,
      codeDeltaDay: today,
      updatedAt: DateTime.now(),
    );
    chatMeta = updated;
    try {
      await _db.upsertChat(updated);
      onLocalChange?.call(chatId);
    } catch (e) {
      SafeLog.d('persist code delta failed', e);
    }
    _notifyUi();
  }

  Future<void> appendUserMessage(ChatMessage message) async {
    entries.add(TranscriptEntry.message(message));
    _maybeTrimResident();
    await _db.insertMessage(message);
    onLocalChange?.call(chatId);
    _notifyUi(immediate: true);
  }

  /// Load full tool payloads for an expanded group (ephemeral UI only).
  ///
  /// Prefer targeted SQLite rows (cheap). Only fall back to ADSM for ids still
  /// missing — never re-scan the whole in-memory payload map on the UI isolate.
  Future<List<ToolCallState>> resolveToolDetails({
    required List<String> toolCallIds,
    List<String?> messageIds = const [],
  }) async {
    if (toolCallIds.isEmpty) return const [];
    final wanted = toolCallIds.toSet();
    final byId = <String, ToolCallState>{};

    final missingIds = [
      for (final id in messageIds)
        if (id != null && id.isNotEmpty) id,
    ];
    if (missingIds.isNotEmpty) {
      try {
        final rows = await _db.getMessagesByIds(missingIds);
        for (final row in rows) {
          if (row.role != MessageRole.tool) continue;
          final tool = ToolCallState.tryParseContent(row.content);
          if (tool == null || !wanted.contains(tool.toolCallId)) continue;
          byId[tool.toolCallId] = tool;
        }
      } catch (e) {
        SafeLog.d('resolveToolDetails local load failed', e);
      }
    }

    final stillMissing = [
      for (final id in toolCallIds)
        if (!(byId[id]?.hasPayloads ?? false)) id,
    ];
    if (stillMissing.isNotEmpty && session is AdsmSession) {
      try {
        final adsm = session as AdsmSession;
        final remote = await adsm
            .pullTranscript(limit: 400, maxBytes: 512 * 1024)
            .timeout(const Duration(seconds: 8));
        for (final row in remote) {
          if (row.role != MessageRole.tool) continue;
          final tool = ToolCallState.tryParseContent(row.content);
          if (tool == null || !wanted.contains(tool.toolCallId)) continue;
          byId[tool.toolCallId] = tool;
        }
      } catch (e) {
        SafeLog.d('resolveToolDetails ADSM pull failed', e);
      }
    }

    // Summaries only if nothing richer is available.
    for (final id in toolCallIds) {
      if (byId.containsKey(id)) continue;
      for (final entry in entries) {
        final tool = entry.tool;
        if (tool?.toolCallId == id) {
          byId[id] = tool!;
          break;
        }
      }
    }

    return [
      for (final id in toolCallIds)
        if (byId[id] != null) byId[id]!,
    ];
  }

  Future<void> disposeRuntime() async {
    _disposed = true;
    _retryTimer?.cancel();
    _retryTimer = null;
    _stabilityTimer?.cancel();
    _stabilityTimer = null;
    _uiNotifyCoalesce?.cancel();
    _uiNotifyCoalesce = null;
    _clearHostBusyWatchdog();
    _assistantPersistTimer?.cancel();
    _assistantPersistTimer = null;
    _codeDeltaPersistTimer?.cancel();
    _codeDeltaPersistTimer = null;
    _toolFlushTimer?.cancel();
    _toolFlushTimer = null;
    await _flushPendingToolUpdates();
    try {
      await _toolUpsertTail;
    } catch (_) {}
    await _sub?.cancel();
    _sub = null;
    try {
      await flushAssistantBuffer();
      await commitThought();
    } catch (_) {}
    await _session.close();
  }
}
