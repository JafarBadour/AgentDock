import 'package:flutter/foundation.dart';

import '../../data/models/chat_message.dart';
import '../../services/chat_session_runtime.dart';
import 'transcript_blocks.dart';
import 'transcript_snapshot.dart';

/// The slice of a live session the transcript list reads.
///
/// An interface rather than [ChatSessionRuntime] itself so the publisher can
/// be driven from plain fake entries: what the list paints is decided here,
/// and deciding it should not need a session, a database and an SSH bridge.
abstract class TranscriptSource {
  List<TranscriptEntry> get entries;
  List<ChatMessage> get outboundQueue;
  String? get liveAssistantMessageId;
  String get assistantBuffer;
  String get thoughtBuffer;
  bool get isWorking;

  /// Id of the permission request awaiting an answer, if any.
  Object? get pendingPermissionId;
}

/// [TranscriptSource] over the real runtime.
class RuntimeTranscriptSource implements TranscriptSource {
  const RuntimeTranscriptSource(this.runtime);

  final ChatSessionRuntime runtime;

  @override
  List<TranscriptEntry> get entries => runtime.entries;

  @override
  List<ChatMessage> get outboundQueue => runtime.outboundQueue;

  @override
  String? get liveAssistantMessageId => runtime.liveAssistantMessageId;

  @override
  String get assistantBuffer => runtime.assistantBuffer;

  @override
  String get thoughtBuffer => runtime.thoughtBuffer;

  @override
  bool get isWorking => runtime.isWorking;

  @override
  Object? get pendingPermissionId => runtime.pendingPermission?.requestId;
}

/// Turns a session (or the offline SQLite tail) into the immutable picture
/// the transcript list paints.
///
/// Three things live together here because they are one decision: the cheap
/// content fingerprint that says whether the list needs rebuilding at all,
/// the memoized block build, and the snapshot handed to the view. A streaming
/// turn notifies dozens of times a second and almost none of those
/// notifications change what the list shows.
class TranscriptPublisher {
  /// What the transcript list paints. Only `TranscriptView` listens, so a
  /// stream flush never rebuilds the chrome around it.
  final ValueNotifier<TranscriptSnapshot> snapshot = ValueNotifier(
    TranscriptSnapshot.empty,
  );

  /// Memoized [buildTranscriptBlocks] result (keyed on the cheap fingerprint).
  List<ChatBlock>? _cachedBlocks;
  String? _blocksCacheKey;

  /// Fingerprint of transcript content; activity-only changes skip list
  /// rebuild. Owned by the caller's flush loop, which compares it against a
  /// fresh [fingerprintOf] before publishing.
  String lastFingerprint = '';

  /// A cheap summary of everything the list would paint differently.
  ///
  /// Bucketed on purpose: stdout growth and a streaming assistant buffer
  /// would otherwise thrash the list on every byte.
  String fingerprintOf(
    TranscriptSource? source, {
    required int dbEntryCount,
  }) {
    if (source == null) {
      return 'db:$dbEntryCount';
    }
    final tools = <String>[];
    for (final e in source.entries) {
      final t = e.tool;
      if (t == null || !t.isActive) continue;
      // Bucket output length so stdout growth does not thrash the list.
      final outBucket = (t.rawOutput?.length ?? 0) >> 12; // 4 KiB buckets
      tools.add('${t.toolCallId}:${t.status}:$outBucket');
      if (tools.length >= 8) break;
    }
    return [
      source.entries.length,
      source.outboundQueue.length,
      source.liveAssistantMessageId ?? '',
      source.assistantBuffer.length >> 5, // 32-char buckets
      source.thoughtBuffer.length >> 5,
      source.isWorking ? 1 : 0,
      source.pendingPermissionId ?? '',
      tools.join(','),
    ].join('|');
  }

  List<ChatBlock> _blocksForMemoized(
    List<TranscriptEntry> entries, {
    bool openTurnActive = false,
  }) {
    final key = transcriptBlocksCacheKey(
      entries,
      openTurnActive: openTurnActive,
    );
    if (_cachedBlocks != null && _blocksCacheKey == key) {
      return _cachedBlocks!;
    }
    final blocks = buildTranscriptBlocks(
      entries,
      openTurnActive: openTurnActive,
    );
    _cachedBlocks = blocks;
    _blocksCacheKey = key;
    return blocks;
  }

  /// Build the immutable picture the list paints and hand it to the view.
  void publish({
    required TranscriptSource? source,
    required List<TranscriptEntry> dbEntries,
    required bool hasMoreOlder,
    required bool loadingOlder,
  }) {
    final queue = source?.outboundQueue ?? const <ChatMessage>[];
    final queuedIds = {for (final m in queue) m.id};
    // Queued messages live in the DB but stay out of [entries] until promoted,
    // so filter defensively in case a stale row is still present.
    final rawEntries = source?.entries ?? dbEntries;
    final liveAssistantId = source?.liveAssistantMessageId;
    final filtered = [
      for (final e in rawEntries)
        if (e.messageId == null ||
            (!queuedIds.contains(e.messageId) &&
                e.messageId != liveAssistantId))
          e,
    ];
    final entries = entriesByTime(filtered);
    final streaming = source?.isWorking ?? false;
    final blocks = _blocksForMemoized(entries, openTurnActive: streaming);
    final next = TranscriptSnapshot(
      blocks: blocks,
      liveThinking: source?.thoughtBuffer ?? '',
      liveAssistant: source?.assistantBuffer ?? '',
      liveAssistantId: liveAssistantId,
      streaming: streaming,
      queued: queue.isEmpty ? const [] : List<ChatMessage>.from(queue),
      hasMoreOlder: hasMoreOlder,
      loadingOlder: loadingOlder,
    );
    snapshot.value = next;
  }

  void dispose() {
    snapshot.dispose();
  }
}
