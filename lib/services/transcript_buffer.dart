import 'dart:async';
import 'dart:convert';

import 'package:uuid/uuid.dart';

import '../data/local/app_database.dart';
import '../data/models/chat_message.dart';
import '../data/models/tool_call_state.dart';
import '../data/secure/safe_log.dart';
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

/// The live tail of one chat's transcript: the rows the UI has mounted, the
/// byte budget that bounds them, and the tool-row index that keeps repeated
/// output updates O(1).
///
/// Runtime/UI memory is a live tail, not the transcript archive. SQLite and
/// the host remain authoritative for older history, so trimming here loses
/// nothing — [TranscriptBuffer] only decides what is mounted.
///
/// No transport and no timers live here. Writes that a row implies (a merged
/// tool row, a duplicate to delete) go straight to SQLite, because the row in
/// memory and the row on disk are the same row.
class TranscriptBuffer {
  TranscriptBuffer({
    required this.chatId,
    required AppDatabase db,
    this.onChanged,
    this.onLocalChange,
    this.onToolsChanged,
  }) : _db = db;

  final String chatId;
  final AppDatabase _db;

  /// Something the UI paints changed.
  final void Function()? onChanged;

  /// A row on disk changed, so the catalog / agents list should re-read it.
  final void Function()? onLocalChange;

  /// A tool row landed, so the code-delta totals want recomputing.
  final void Function()? onToolsChanged;

  /// Soft cap is ~1 MiB of content; users can expand with explicit "load
  /// more". The row count is a hard safety net against tiny-message floods.
  static const residentTranscriptLimit = 900;
  static const residentTranscriptBytes = kTranscriptChunkBytes;

  final List<TranscriptEntry> entries = [];
  final Map<String, String> _toolMessageIds = {};
  final Map<String, int> _toolEntryIndexes = {};
  final Set<String> _activeToolIds = {};

  /// Full tool payloads kept off the UI transcript — used for code/explore
  /// stats only. Expand loads details from ADSM / SQLite instead.
  final Map<String, ToolCallState> _toolPayloads = {};

  /// How many bytes of archive the UI is allowed to keep mounted.
  /// Starts at one chunk; each "load earlier" adds another chunk.
  int displayBudgetBytes = kTranscriptChunkBytes;

  /// Host/SQLite still has messages older than the current [entries] head.
  bool hasMoreOlder = false;

  /// Any tool call still pending or running.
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

  /// The full tool if its payloads are still cached, else the UI summary.
  ToolCallState? payloadOrSummary(ToolCallState? tool) {
    if (tool == null) return null;
    return _toolPayloads[tool.toolCallId] ?? tool;
  }

  /// Replace the window with [rows]. [skipIds] are queued messages, which are
  /// painted from the queue instead.
  void hydrate(List<ParsedTranscriptRow> rows, {Set<String> skipIds = const {}}) {
    entries.clear();
    _toolMessageIds.clear();
    _toolEntryIndexes.clear();
    _toolPayloads.clear();
    _activeToolIds.clear();
    final queuedIds = skipIds;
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
    trim();
  }

  /// Merge rows into the live window without clearing anything, preferring the
  /// longer body for a message already mounted and merging tool updates onto
  /// the row they belong to.
  void absorb(List<ParsedTranscriptRow> rows, {Set<String> skipIds = const {}}) {
    final queuedIds = skipIds;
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
              payloadOrSummary(entries[index].tool!) ?? entries[index].tool!;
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
    trim();
  }

  /// Sort the window by clock and drop the head until it fits the budget.
  void trim() {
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
      rebuildToolIndexes();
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
  void maybeTrim() {
    if (_residentNeedsTrim()) trim();
  }

  /// Append a row and trim if that pushed the window over budget.
  void append(TranscriptEntry entry) {
    entries.add(entry);
    maybeTrim();
  }

  /// Reset to a single live chunk (e.g. jump-to-latest) and drop older rows.
  void pinDisplayToLiveChunk() {
    displayBudgetBytes = kTranscriptChunkBytes;
    trim();
  }

  /// Widen the window by one chunk, for "load earlier".
  void widenDisplayBudget() => displayBudgetBytes += kTranscriptChunkBytes;

  void rebuildToolIndexes() {
    _toolEntryIndexes.clear();
    _activeToolIds.clear();
    for (var i = 0; i < entries.length; i++) {
      final tool = entries[i].tool;
      if (tool == null) continue;
      _toolEntryIndexes[tool.toolCallId] = i;
      if (tool.isActive) _activeToolIds.add(tool.toolCallId);
    }
  }

  /// Remove every row in [ids]; the caller owns what happens to them next.
  void removeRows(Set<String> ids) {
    if (ids.isEmpty) return;
    entries.removeWhere(
      (e) => e.messageId != null && ids.contains(e.messageId),
    );
    rebuildToolIndexes();
  }

  bool has(String messageId) => entries.any((e) => e.messageId == messageId);

  /// Tool calls from today, with their payloads where still cached — the
  /// code-churn chip measures real edits, so the summaries will not do.
  Iterable<ToolCallState> toolsSinceStartOfLocalDay() sync* {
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
      yield payloadOrSummary(tool)!;
    }
  }

  /// Reads + searches since the last user message (current turn).
  /// Uses UI summaries — enough for explore chips without decoding payloads.
  Iterable<ToolCallState> toolSummariesSinceLastUserMessage() sync* {
    for (var i = _lastUserMessageIndex() + 1; i < entries.length; i++) {
      final tool = entries[i].tool;
      if (tool != null) yield tool;
    }
  }

  /// The same window as [toolSummariesSinceLastUserMessage], with payloads.
  Iterable<ToolCallState> toolsSinceLastUserMessage() sync* {
    for (var i = _lastUserMessageIndex() + 1; i < entries.length; i++) {
      final tool = entries[i].tool;
      if (tool != null) yield payloadOrSummary(tool)!;
    }
  }

  /// Index of the newest user bubble, or -1 when the window holds none (so
  /// the turn is "everything mounted").
  int _lastUserMessageIndex() {
    for (var i = entries.length - 1; i >= 0; i--) {
      final m = entries[i].message;
      if (m != null && m.role == MessageRole.user) return i;
    }
    return -1;
  }

  /// True when this turn already produced visible progress (answer / tools).
  /// The live buffers are the caller's, so they are passed in.
  bool turnHasProgress({required bool hasLiveText}) {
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
    return hasLiveText;
  }

  /// True when the agent already posted a visible answer this turn.
  bool turnHasAssistantReply({required bool hasLiveAnswer}) {
    if (hasLiveAnswer) return true;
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

  /// The trailing user bubble, if the window ends on one.
  ///
  /// A tool row or an assistant answer after it means the host did receive
  /// it, so there is nothing to recover; a system row (a thought, a turn
  /// footer) says nothing either way and is stepped over.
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

  /// The trailing *run* of user bubbles, newest first.
  ///
  /// The walk used to stop at the first non-empty assistant message and skip
  /// everything else on the way, so a turn the agent answered with tool calls
  /// alone — no text to stop on — was invisible, and every question before it
  /// was force-resent as well. Any progress recorded after a user message
  /// means the host did receive it.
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

  /// The message row for [messageId], if the window holds one.
  ChatMessage? messageFor(String messageId) {
    for (final e in entries) {
      if (e.messageId == messageId && e.message != null) return e.message;
    }
    return null;
  }

  /// Keep the live answer in [entries] as it grows so the bubble does not
  /// vanish when the busy chrome clears a tick before the flush.
  void upsertMessage(ChatMessage message) {
    final index = entries.indexWhere((e) => e.messageId == message.id);
    if (index >= 0) {
      entries[index] = TranscriptEntry.message(message);
    } else {
      append(TranscriptEntry.message(message));
    }
  }

  /// Fold a tool update into the window and onto disk.
  ///
  /// Callers serialize this: parallel tool_call / tool_call_update events for
  /// one toolCallId must not insert two SQLite rows.
  Future<void> upsertTool(ToolCallState tool) async {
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
          payloadOrSummary(entries[keep].tool!) ?? entries[keep].tool!;
      final orphanIds = <String>[];
      for (var d = 1; d < dupIndexes.length; d++) {
        final idx = dupIndexes[d];
        final other =
            payloadOrSummary(entries[idx].tool!) ?? entries[idx].tool!;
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
      rebuildToolIndexes();
      onToolsChanged?.call();
      onChanged?.call();
      return;
    }

    final index = knownIndex ?? (dupIndexes.isEmpty ? -1 : dupIndexes.first);
    if (index >= 0) {
      final prev =
          payloadOrSummary(entries[index].tool!) ?? entries[index].tool!;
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
          onLocalChange?.call();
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
        onLocalChange?.call();
      } catch (e) {
        SafeLog.d('insert tool message failed', e);
      }
    }
    maybeTrim();
    onToolsChanged?.call();
    onChanged?.call();
  }
}
