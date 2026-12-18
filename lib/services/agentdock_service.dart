import 'dart:async';
import 'dart:convert';
import 'dart:isolate';
import 'dart:math' show max, min;

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../data/local/app_database.dart';
import '../data/models/agent_provider.dart';
import '../data/models/archon_brief.dart';
import '../data/models/chat.dart';
import '../data/models/chat_message.dart';
import '../data/models/host.dart';
import '../data/models/iso_time.dart';
import '../data/models/repo.dart';
import '../data/secure/safe_log.dart';
import 'mcp_deploy_service.dart';
import 'outbound_queue_policy.dart';
import 'skill_deploy_service.dart';
import 'ssh_service.dart';

/// One agent metadata file under `~/.agentdock/agents/<id>.json`.
class AgentDockRecord {
  const AgentDockRecord({
    required this.id,
    required this.title,
    required this.provider,
    required this.repoPath,
    required this.repoName,
    this.tmuxSession,
    required this.status,
    required this.createdAt,
    required this.updatedAt,
    this.titleUpdatedAt,
    this.lastReadAt,
    this.outboundQueue = const [],
    this.acpSessionId,
    this.journalOffset = 0,
    this.modelId,
    this.modelUpdatedAt,
    this.archonManaged = false,
    this.archonGoal,
    this.archonNote,
  });

  final String id;
  final String title;
  final String provider;
  final String repoPath;
  final String repoName;
  final String? tmuxSession;
  final String status;
  final DateTime createdAt;
  final DateTime updatedAt;

  /// When [title] last changed. Independent of [updatedAt] so ADSM status
  /// patches cannot roll a rename back on catalog sync.
  final DateTime? titleUpdatedAt;

  /// Read watermark, shared through the host so the unread badge is consistent
  /// across every device pointed at the same agent.
  final DateTime? lastReadAt;

  /// User messages queued on another device, waiting for the agent turn.
  final List<ChatMessage> outboundQueue;

  /// Live ACP session id on the remote agent — without this, another device
  /// reconnects as a brand-new conversation even when the transcript matches.
  final String? acpSessionId;

  /// Bytes of the remote ACP journal already consumed on whichever device last
  /// connected, so a handoff does not replay old turns into the transcript.
  final int journalOffset;

  /// Last model id chosen for this chat, re-applied on reconnect.
  final String? modelId;

  /// When [modelId] was chosen. Its own clock, like [titleUpdatedAt]: status
  /// churn bumps [updatedAt] every turn, so arbitrating the model by that let
  /// the busiest device's stale pick win.
  final DateTime? modelUpdatedAt;

  /// Archon's brief for this agent, published so the host-side manager can
  /// read what the user asked for. Field names are contract: `archon_managed`,
  /// `archon_goal`, `archon_note`.
  final bool archonManaged;
  final String? archonGoal;
  final String? archonNote;

  Map<String, Object?> toJson() => {
    'id': id,
    'title': title,
    'provider': provider,
    'repo_path': repoPath,
    'repo_name': repoName,
    'tmux_session': tmuxSession,
    'status': status,
    // Always UTC: devices and the host compare these as text, and a naive
    // local stamp from one phone sorts hours away from the host's own rows.
    'created_at': isoUtc(createdAt),
    'updated_at': isoUtc(updatedAt),
    if (titleUpdatedAt != null) 'title_updated_at': isoUtc(titleUpdatedAt!),
    'last_read_at': isoUtcOrNull(lastReadAt),
    if (outboundQueue.isNotEmpty)
      'outbound_queue': outboundQueue
          .map((m) => m.toMap())
          .toList(growable: false),
    if (acpSessionId != null) 'acp_session_id': acpSessionId,
    if (journalOffset > 0) 'journal_offset': journalOffset,
    if (modelId != null) 'model_id': modelId,
    if (modelUpdatedAt != null) 'model_updated_at': isoUtc(modelUpdatedAt!),
    'archon_managed': archonManaged,
    if (archonGoal != null) 'archon_goal': archonGoal,
    if (archonNote != null) 'archon_note': archonNote,
  };

  factory AgentDockRecord.fromJson(Map<String, dynamic> json) {
    return AgentDockRecord(
      id: json['id'] as String,
      title: (json['title'] as String?) ?? 'Agent',
      provider: (json['provider'] as String?) ?? AgentProvider.cursor.id,
      repoPath: SshService.normalizeRemotePath(
        (json['repo_path'] as String?) ?? '',
      ),
      repoName: (json['repo_name'] as String?) ?? 'repo',
      tmuxSession: json['tmux_session'] as String?,
      status: (json['status'] as String?) ?? ChatStatus.idle.name,
      createdAt: tryParseLocal(json['created_at']) ?? DateTime.now(),
      updatedAt: tryParseLocal(json['updated_at']) ?? DateTime.now(),
      titleUpdatedAt: tryParseLocal(json['title_updated_at']),
      lastReadAt: tryParseLocal(json['last_read_at']),
      outboundQueue: _parseOutboundQueue(json['outbound_queue']),
      acpSessionId: json['acp_session_id'] as String?,
      journalOffset: (json['journal_offset'] as int?) ?? 0,
      modelId: json['model_id'] as String?,
      modelUpdatedAt: tryParseLocal(json['model_updated_at']),
      archonManaged: json['archon_managed'] == true,
      archonGoal: json['archon_goal'] as String?,
      archonNote: json['archon_note'] as String?,
    );
  }

  static List<ChatMessage> _parseOutboundQueue(Object? raw) {
    if (raw is! List) return const [];
    final out = <ChatMessage>[];
    for (final item in raw) {
      if (item is! Map) continue;
      try {
        out.add(ChatMessage.fromMap(Map<String, Object?>.from(item)));
      } catch (_) {}
    }
    return out;
  }

  factory AgentDockRecord.fromChat(
    Chat chat,
    Repo repo, {
    List<ChatMessage> outboundQueue = const [],
    ArchonBrief? archon,
  }) {
    return AgentDockRecord(
      id: chat.id,
      title: chat.title,
      provider: chat.provider.id,
      repoPath: SshService.normalizeRemotePath(repo.remotePath),
      repoName: repo.name,
      tmuxSession: chat.tmuxSession,
      status: chat.status.name,
      createdAt: chat.createdAt,
      updatedAt: chat.updatedAt,
      titleUpdatedAt: chat.titleUpdatedAt,
      lastReadAt: chat.lastReadAt,
      outboundQueue: outboundQueue,
      acpSessionId: chat.acpSessionId,
      journalOffset: chat.journalOffset,
      modelId: chat.modelId,
      modelUpdatedAt: chat.modelUpdatedAt,
      archonManaged: archon?.enabled ?? false,
      archonGoal: archon?.goal,
      archonNote: archon?.note,
    );
  }

  Chat toChat({required String repoId, int sortOrder = 0}) {
    return Chat(
      id: id,
      repoId: repoId,
      title: title,
      provider: AgentProviderX.fromId(provider),
      tmuxSession: tmuxSession,
      acpSessionId: acpSessionId,
      journalOffset: journalOffset,
      modelId: modelId,
      status: ChatStatus.values.firstWhere(
        (s) => s.name == status,
        orElse: () => ChatStatus.idle,
      ),
      sortOrder: sortOrder,
      titleUpdatedAt: titleUpdatedAt ?? updatedAt,
      modelUpdatedAt: modelUpdatedAt,
      createdAt: createdAt,
      updatedAt: updatedAt,
      lastReadAt: lastReadAt,
    );
  }

  /// Pick the newer title using [titleUpdatedAt], not [updatedAt].
  ///
  /// When neither side has a title clock (legacy host JSON), keep the local
  /// title so an ADSM `updated_at` bump cannot resurrect an old name.
  static String mergedTitle(Chat local, AgentDockRecord remote) {
    final lAt = local.titleUpdatedAt;
    final rAt = remote.titleUpdatedAt;
    if (rAt != null && (lAt == null || !lAt.isAfter(rAt))) {
      return remote.title;
    }
    return local.title;
  }

  static DateTime? mergedTitleUpdatedAt(Chat local, AgentDockRecord remote) {
    final lAt = local.titleUpdatedAt;
    final rAt = remote.titleUpdatedAt;
    if (rAt != null && (lAt == null || !lAt.isAfter(rAt))) {
      return rAt;
    }
    return lAt ?? rAt;
  }

  /// Apply the remote title when its title clock is ahead of local.
  static Chat mergeTitle(Chat local, AgentDockRecord remote) {
    final title = mergedTitle(local, remote);
    final titleAt = mergedTitleUpdatedAt(local, remote);
    if (title == local.title && titleAt == local.titleUpdatedAt) {
      return local;
    }
    return local.copyWith(title: title, titleUpdatedAt: titleAt);
  }

  /// Fold session handles from a host record into a local chat row.
  static Chat mergeSessionState(Chat local, AgentDockRecord remote) {
    var acpSessionId = local.acpSessionId;
    if (remote.acpSessionId != null &&
        (acpSessionId == null || !local.updatedAt.isAfter(remote.updatedAt))) {
      acpSessionId = remote.acpSessionId;
    }
    // The model has its own clock, exactly like the title. Arbitrating it by
    // `updated_at` meant whichever device posted the most status churn won:
    // open the chat on a second phone and the model you just picked on the
    // first was replaced by that phone's older one.
    final modelId = mergedModelId(local, remote);
    return local.copyWith(
      acpSessionId: acpSessionId,
      journalOffset: max(local.journalOffset, remote.journalOffset),
      modelId: modelId,
      modelUpdatedAt: modelId == local.modelId
          ? local.modelUpdatedAt
          : (remote.modelUpdatedAt ?? local.modelUpdatedAt),
    );
  }

  /// Pick the newer model id using [AgentDockRecord.modelUpdatedAt].
  ///
  /// With no remote clock (a record written before this field) the local model
  /// is kept whenever there is one, so an un-clocked host record cannot undo a
  /// deliberate local pick.
  @visibleForTesting
  static String? mergedModelId(Chat local, AgentDockRecord remote) {
    if (remote.modelId == null) return local.modelId;
    if (local.modelId == null) return remote.modelId;
    final lAt = local.modelUpdatedAt;
    final rAt = remote.modelUpdatedAt;
    if (rAt != null && (lAt == null || !lAt.isAfter(rAt))) {
      return remote.modelId;
    }
    return local.modelId;
  }
}

/// One read of a host's `agents/` directory.
class HostAgentPull {
  const HostAgentPull({
    required this.records,
    required this.listed,
    this.malformedRecords = 0,
  });

  final List<AgentDockRecord> records;

  /// The directory existed and the listing loop ran to completion.
  final bool listed;

  /// Files that were present but unreadable as a record.
  final int malformedRecords;

  /// Whether "this chat has no record on the host" may be read as "it was
  /// deleted". Needs a listing that worked *and* produced something: a host
  /// whose `agents/` reads empty is far more often a wrong `$HOME`, a reset
  /// machine, or a truncated command than a user who deleted every agent, and
  /// acting on it costs the entire local transcript for that host.
  bool get trustworthyForPruning =>
      listed && records.isNotEmpty && malformedRecords == 0;
}

/// Sync agents + transcripts via `$HOME/.agentdock` on each SSH host.
/// Shell to write an agent record **without** dropping the fields only the
/// host knows about.
///
/// `agents.ensure` records how to launch an agent — `cwd`, `binary`,
/// `permission_ask` — and the catalog push below carries none of them. While
/// this wrote the file with `> path` every push erased them, and a record
/// with no `binary` launches nothing at all: the worker exec'd the empty
/// string, so the daemon answered every later prompt with "FIFO not
/// attached" and the chat looked disconnected until it was reopened by hand.
///
/// Keys the app sends win; keys only the host has survive. Falls back to the
/// plain overwrite when the host has no `python3` — it is the daemon's own
/// interpreter, so in practice it is there.
String agentRecordWriteCommand({
  required String dir,
  required String path,
  required String json,
}) {
  const merge = r"""
import json, os, sys
tmp, dst = sys.argv[1], sys.argv[2]
with open(tmp) as f:
    new = json.load(f)
old = {}
if os.path.exists(dst):
    try:
        with open(dst) as f:
            old = json.load(f)
    except Exception:
        old = {}
if not isinstance(old, dict):
    old = {}
merged = dict(old)
merged.update(new)
with open(tmp, "w") as f:
    json.dump(merged, f, indent=2)
os.replace(tmp, dst)
""";
  final q = SshService.shellQuote;
  final tmp = '$path.new';
  final payload = base64Encode(utf8.encode(json));
  return 'mkdir -p ${q(dir)} && '
      'printf %s ${q(payload)} | base64 -d > ${q(tmp)} && '
      '{ python3 -c ${q(merge)} ${q(tmp)} ${q(path)} '
      '|| mv ${q(tmp)} ${q(path)}; }';
}

class AgentDockService {
  AgentDockService(this._ssh, this._db);

  final SshService _ssh;
  final AppDatabase _db;

  /// Called when a local chat is removed because the host says it was deleted.
  void Function(String chatId)? onChatRemoved;

  /// True while [chatId] has a live ADSM runtime. The daemon then owns
  /// `messages/<chatId>.jsonl` (it persists turns itself and takes the phone's
  /// rows via `transcript.sync`), so pushes send only the agent record. Two
  /// writers on that file kept the line-count check failing, sending every
  /// push down the pull-whole-file / rewrite-whole-file path.
  bool Function(String chatId)? hostOwnsTranscript;

  /// Hands another device's pending sends to the chat's live runtime, if it
  /// has one. Returns true when a runtime took them. A live runtime treats its
  /// in-memory queue as the truth and rewrites the row on its next persist, so
  /// anything written straight to SQLite behind it is dropped unsent.
  Future<bool> Function(String chatId, List<ChatMessage> imported)?
  absorbIntoRuntime;

  /// Called after a push that changed what other devices show for the chat
  /// in their list (title, read marker, queue, new chat), so they can be told
  /// right away instead of on their next catalog refresh.
  void Function(Host host, String chatId)? onChatMetaPushed;

  /// Last pushed list-visible fields per chat — see [_noteMetaPushed].
  final Map<String, String> _pushedMeta = {};

  final Map<String, Timer> _pushTimers = {};
  final Set<String> _dirtyChats = {};
  Future<String?>? _catalogSyncInFlight;
  Future<void>? _flushInFlight;

  /// `~/.agentdock` per host — resolving it costs a round trip, so cache it.
  final Map<String, String> _rootCache = {};

  /// Lines of each chat's remote JSONL we have already written, so a push only
  /// sends what is new instead of rewriting the whole transcript every time.
  final Map<String, int> _pushedLines = {};

  /// Fingerprint only the mutable edge of the pushed prefix. Streaming edits
  /// update the latest row; hashing every byte of a multi-year transcript on
  /// every debounce was pure UI-isolate work.
  final Map<String, int> _pushedPrefixHash = {};

  /// Stable across launches (unlike `Object.hash`, whose seed is per-run) so
  /// the persisted watermark still verifies after a restart.
  static int _hashPrefixTail(List<ChatMessage> messages, int prefixLength) {
    const tailSize = 12;
    final end = min(prefixLength, messages.length);
    final start = max(0, end - tailSize);
    var h = 0x811C9DC5;
    void mix(int v) {
      h = ((h ^ (v & 0xFFFFFFFF)) * 0x01000193) & 0xFFFFFFFF;
    }

    for (var i = start; i < end; i++) {
      final m = messages[i];
      mix(m.id.hashCode);
      mix(m.content.length);
      mix(m.content.hashCode);
    }
    return h;
  }

  /// [messages] up to the first row still waiting in the outbound queue.
  ///
  /// A queued message has a SQLite row but has never reached the agent. The
  /// runtime reconciles its queue against the host transcript, so writing one
  /// there makes it read back as already delivered and get dropped: the
  /// message disappears, unanswered, with the chat showing it as sent. The
  /// same rule guards [ChatSessionRuntime.pushTranscriptToHost].
  @visibleForTesting
  static List<ChatMessage> upToFirstQueued(
    List<ChatMessage> messages,
    Set<String> queuedIds,
  ) => _upToFirstQueued(messages, queuedIds);

  static List<ChatMessage> _upToFirstQueued(
    List<ChatMessage> messages,
    Set<String> queuedIds,
  ) {
    if (queuedIds.isEmpty) return messages;
    for (var i = 0; i < messages.length; i++) {
      if (queuedIds.contains(messages[i].id)) return messages.sublist(0, i);
    }
    return messages;
  }

  /// [messages] without the rows still waiting in the outbound queue.
  ///
  /// For the rewrite path only: cutting there would truncate the host file at
  /// the queued row and delete every turn recorded after it.
  static List<ChatMessage> _withoutQueued(
    List<ChatMessage> messages,
    Set<String> queuedIds,
  ) {
    if (queuedIds.isEmpty) return messages;
    return [
      for (final m in messages)
        if (!queuedIds.contains(m.id)) m,
    ];
  }

  static const _watermarkPrefsKey = 'agentdock.push_watermarks.v1';
  Timer? _watermarkSaveTimer;

  /// Restore push watermarks so a relaunch appends instead of rewriting every
  /// chat's whole transcript on its first push. The `wc -l` and prefix-hash
  /// checks in [pushChatById] still verify them against the host.
  Future<void> loadPersistedCaches() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_watermarkPrefsKey);
      if (raw == null || raw.isEmpty) return;
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return;
      for (final e in decoded.entries) {
        final v = e.value;
        if (e.key is String && v is List && v.length == 2) {
          final lines = v[0];
          final hash = v[1];
          if (lines is int && hash is int && lines > 0) {
            _pushedLines.putIfAbsent(e.key as String, () => lines);
            _pushedPrefixHash.putIfAbsent(e.key as String, () => hash);
          }
        }
      }
    } catch (e) {
      SafeLog.d('load push watermarks failed', e);
    }
  }

  void _scheduleWatermarkSave() {
    _watermarkSaveTimer?.cancel();
    _watermarkSaveTimer = Timer(const Duration(seconds: 2), () {
      _watermarkSaveTimer = null;
      unawaited(_persistWatermarks());
    });
  }

  Future<void> _persistWatermarks() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final out = <String, List<int>>{
        for (final e in _pushedLines.entries)
          if (_pushedPrefixHash.containsKey(e.key))
            e.key: [e.value, _pushedPrefixHash[e.key]!],
      };
      await prefs.setString(_watermarkPrefsKey, jsonEncode(out));
    } catch (e) {
      SafeLog.d('persist push watermarks failed', e);
    }
  }

  static const _marker = '===AGENTDOCK===';

  static String normalizePath(String path) =>
      SshService.normalizeRemotePath(path);

  /// Debounced push of one chat's metadata + messages (after local writes).
  void schedulePushChat(String chatId) {
    _dirtyChats.add(chatId);
    _pushTimers[chatId]?.cancel();
    _pushTimers[chatId] = Timer(const Duration(seconds: 5), () {
      _pushTimers.remove(chatId);
      unawaited(pushChatById(chatId));
    });
  }

  /// Push immediately — used after rename so other devices see the name before
  /// the next catalog sync, without waiting for the debounce.
  void pushChatNow(String chatId) {
    _dirtyChats.add(chatId);
    _pushTimers[chatId]?.cancel();
    _pushTimers.remove(chatId);
    unawaited(pushChatById(chatId));
  }

  /// Push metadata and any new transcript lines in a single round trip.
  Future<void> pushChatById(String chatId) async {
    _dirtyChats.add(chatId);
    try {
      final chat = await _db.getChat(chatId);
      if (chat == null) {
        _dirtyChats.remove(chatId);
        return;
      }
      final repo = await _db.getRepo(chat.repoId);
      if (repo == null) {
        _dirtyChats.remove(chatId);
        return;
      }
      final host = await _db.getHost(repo.hostId);
      if (host == null) {
        _dirtyChats.remove(chatId);
        return;
      }

      // Another device may have deleted this agent — honor the tombstone and
      // drop the local copy instead of resurrecting it on the host.
      if (await _isDeletedOnHost(host, chatId)) {
        await _db.deleteChat(chatId);
        _pushedLines.remove(chatId);
        _pushedPrefixHash.remove(chatId);
        _dirtyChats.remove(chatId);
        onChatRemoved?.call(chatId);
        return;
      }

      final localCount = await _db.countMessages(chatId);
      // Only what is still worth sending goes into the shared record. A stale
      // entry pushed here is re-imported by every other device on the host.
      final queue = pruneStaleOutbound(
        await _db.getOutboundQueue(chatId),
        delivered: (await _db.getDeliveredUserIds(chatId)).toSet(),
      );

      final root = await _root(host);
      final record = AgentDockRecord.fromChat(
        chat,
        repo,
        outboundQueue: queue,
        archon: await _db.archonBrief(chatId),
      );
      final agentJson = const JsonEncoder.withIndent(
        '  ',
      ).convert(record.toJson());
      final agentPath = '$root/agents/$chatId.json';
      final messagePath = '$root/messages/$chatId.jsonl';
      final q = SshService.shellQuote;

      if (hostOwnsTranscript?.call(chatId) ?? false) {
        await _ssh.exec(
          host,
          agentRecordWriteCommand(
            dir: '$root/agents',
            path: agentPath,
            json: agentJson,
          ),
          timeout: const Duration(seconds: 60),
        );
        // The file moves under us now; re-verify from scratch next time.
        _pushedLines.remove(chatId);
        _pushedPrefixHash.remove(chatId);
        _dirtyChats.remove(chatId);
        _noteMetaPushed(host, record);
        return;
      }

      final pushed = _pushedLines[chatId] ?? 0;
      // A streaming turn is checkpointed in place, so a message we already
      // pushed can change without the count moving. Appending would leave the
      // host holding the truncated copy, so verify only the mutable prefix tail.
      var prefixTail = const <ChatMessage>[];
      var appendSafely =
          pushed > 0 &&
          pushed <= localCount &&
          _pushedPrefixHash.containsKey(chatId);
      if (appendSafely) {
        const tailSize = 12;
        final offset = max(0, pushed - tailSize);
        prefixTail = await _db.listMessagePage(
          chatId,
          offset: offset,
          limit: pushed - offset,
        );
        appendSafely =
            _pushedPrefixHash[chatId] ==
            _hashPrefixTail(prefixTail, prefixTail.length);
      }
      if (appendSafely) {
        final count = await _ssh.exec(
          host,
          'wc -l < ${q(messagePath)} 2>/dev/null || echo 0',
        );
        appendSafely = int.tryParse(count.trim()) == pushed;
      }

      late final List<ChatMessage> slice;
      late final List<ChatMessage> finalTail;
      late final int finalCount;
      // A message still waiting in the outbound queue must not reach the host
      // transcript: the runtime reconciles the queue against what the host
      // holds, so a queued row written here comes straight back as "already
      // delivered" and is dropped — the user's message vanishes without the
      // agent ever seeing it. [hostOwnsTranscript] above covers the connected
      // case; queued is precisely when it is false.
      final queuedIds = {for (final m in queue) m.id};
      // True when something was held back, so the watermark cannot be trusted
      // as a local SQL offset any more (see below).
      var heldBackQueued = false;
      if (appendSafely) {
        // Stable SQL page: normal pushes deserialize only newly appended rows,
        // not the entire chat archive.
        final page = await _db.listMessagePage(chatId, offset: pushed);
        // Cut rather than filter: this path appends, and [_pushedLines] doubles
        // as the host's line count and the next page's SQL offset, so skipping
        // a row in the middle would make the next append start past a message
        // that was never written. Queued rows are the newest ones, so nothing
        // else waits long.
        slice = _upToFirstQueued(page, queuedIds);
        finalTail = [...prefixTail, ...slice];
        finalCount = pushed + slice.length;
      } else {
        // Full rewrite must union with the host file — ADSM may have appended
        // turns the phone has not pulled yet, and a blind overwrite would drop
        // them. This expensive path is only first sync / watermark mismatch.
        final localMessages = await _db.listMessages(chatId);
        var messages = localMessages;
        try {
          final remote = await pullMessages(host, chatId);
          if (remote.isNotEmpty) {
            messages = _unionMessages(remote, localMessages);
            if (messages.length != localMessages.length) {
              await _db.mergeMessages(chatId, remote);
            }
          }
        } catch (e) {
          SafeLog.d('agentdock merge remote before push failed', e);
        }
        // This path truncates the host file, so a queued row cannot be cut at
        // — that would delete every host turn after it. Drop just the queued
        // rows and give up the watermark instead.
        final sendable = _withoutQueued(messages, queuedIds);
        heldBackQueued = sendable.length != messages.length;
        slice = sendable;
        finalTail = sendable;
        finalCount = sendable.length;
      }

      // Serialize off the UI isolate — a full rewrite of a tool-heavy chat is
      // megabytes of JSON. The bytes come back via Isolate.exit (no copy).
      final payload = slice.isEmpty
          ? null
          : await Isolate.run(() => utf8.encode(_encodeAll(slice)));

      // The agent record is small and rides in the command; the transcript
      // streams over stdin so its size is unbounded (see [SshService.exec]).
      final commands = <String>[
        'mkdir -p ${q('$root/agents')} ${q('$root/messages')}',
        agentRecordWriteCommand(
          dir: '$root/agents',
          path: agentPath,
          json: agentJson,
        ),
        if (payload != null)
          appendSafely ? 'cat >> ${q(messagePath)}' : 'cat > ${q(messagePath)}',
      ];

      await _ssh.exec(
        host,
        'sh -c ${q(commands.join('\n'))}',
        input: payload ?? const <int>[],
        timeout: const Duration(seconds: 60),
      );
      if (heldBackQueued) {
        // A gap was left in the middle of the file, so the line count no
        // longer maps to a local SQL offset. Next push rewrites from scratch.
        _pushedLines.remove(chatId);
        _pushedPrefixHash.remove(chatId);
      } else {
        _pushedLines[chatId] = finalCount;
        _pushedPrefixHash[chatId] = _hashPrefixTail(
          finalTail,
          finalTail.length,
        );
      }
      _dirtyChats.remove(chatId);
      _scheduleWatermarkSave();
      _noteMetaPushed(host, record);
    } catch (e) {
      SafeLog.d('agentdock pushChat failed', e);
      // Force a full rewrite next time; the remote state is now unknown.
      _pushedLines.remove(chatId);
      _pushedPrefixHash.remove(chatId);
    }
  }

  /// Fire [onChatMetaPushed] when [record]'s list-visible fields differ from
  /// the last push. Status and session handles churn every turn and reach
  /// other devices through live ADSM events instead.
  void _noteMetaPushed(Host host, AgentDockRecord record) {
    final json = record.toJson()
      ..remove('status')
      ..remove('updated_at')
      ..remove('acp_session_id')
      ..remove('journal_offset')
      ..remove('model_id')
      ..remove('model_updated_at');
    final meta = jsonEncode(json);
    if (_pushedMeta[record.id] == meta) return;
    _pushedMeta[record.id] = meta;
    onChatMetaPushed?.call(host, record.id);
  }

  Future<void> pushAgent({
    required Host host,
    required Chat chat,
    required Repo repo,
  }) async {
    final root = await _root(host);
    final record = AgentDockRecord.fromChat(
      chat,
      repo,
      archon: await _db.archonBrief(chat.id),
    );
    final payload = const JsonEncoder.withIndent('  ').convert(record.toJson());
    final q = SshService.shellQuote;
    // Creating/updating clears any delete tombstone from another device.
    await _ssh.exec(
      host,
      'rm -f ${q('$root/deleted/${chat.id}.json')} && '
      '${agentRecordWriteCommand(dir: '$root/agents', path: '$root/agents/${chat.id}.json', json: payload)}',
    );
  }

  Future<void> deleteAgent({required Host host, required String chatId}) async {
    final root = await _root(host);
    _pushedLines.remove(chatId);
    _pushedPrefixHash.remove(chatId);
    _dirtyChats.remove(chatId);
    _pushTimers.remove(chatId)?.cancel();
    final q = SshService.shellQuote;
    final tombstone = jsonEncode({
      'id': chatId,
      'deleted_at': DateTime.now().toUtc().toIso8601String(),
    });
    final deleteRpc = jsonEncode({
      'id': 1,
      'method': 'agents.delete',
      'params': {'chatId': chatId},
    });
    // Tombstone first so another device cannot resurrect via push, then stop
    // any ADSM worker and remove the live record + transcript.
    await _ssh.exec(
      host,
      'mkdir -p ${q('$root/deleted')} ${q('$root/agents')} ${q('$root/messages')} && '
      'printf %s ${q(base64Encode(utf8.encode(tombstone)))} | base64 -d > '
      '${q('$root/deleted/$chatId.json')} && '
      'export PATH="\$HOME/.local/bin:\$PATH"; '
      'if command -v agentdock-adsm >/dev/null 2>&1; then '
      'printf %s ${q(deleteRpc)} | agentdock-adsm client >/dev/null 2>&1 || true; '
      'fi; '
      'rm -f ${q('$root/agents/$chatId.json')} '
      '${q('$root/messages/$chatId.jsonl')}',
    );
  }

  /// How long a delete tombstone is kept. Past this, a device that has been
  /// offline longer than a month may resurrect the agent — a fair trade
  /// against a `deleted/` directory that only ever grows.
  static const tombstoneLifetime = Duration(days: 30);

  /// Agent ids tombstoned under `~/.agentdock/deleted/` (deleted on any device).
  ///
  /// The id is the filename, so this lists rather than `cat`s: every sync used
  /// to read the full body of every tombstone the host had ever written, and
  /// nothing but `id` was used.
  Future<Set<String>> pullDeletedAgentIds(Host host) async {
    final root = await _root(host);
    final q = SshService.shellQuote;
    final days = tombstoneLifetime.inDays;
    final script =
        'd=${q('$root/deleted')}; '
        '[ -d "\$d" ] || exit 0; '
        'find "\$d" -name ${q('*.json')} -mtime +$days -delete 2>/dev/null; '
        'ls -1 "\$d" 2>/dev/null || true';
    final raw = await _ssh.exec(host, 'sh -c ${q(script)}');
    final out = <String>{};
    for (final line in raw.split('\n')) {
      final name = line.trim();
      if (!name.endsWith('.json')) continue;
      final id = name.substring(0, name.length - '.json'.length);
      if (id.isNotEmpty) out.add(id);
    }
    return out;
  }

  Future<void> pushMessages({
    required Host host,
    required String chatId,
    required List<ChatMessage> messages,
  }) async {
    final root = await _root(host);
    await _writeFile(
      host,
      '$root/messages/$chatId.jsonl',
      _encodeAll(messages),
    );
    _pushedLines[chatId] = messages.length;
  }

  /// Read every agent record for [host] in one round trip.
  Future<List<AgentDockRecord>> pullAgents(Host host) async =>
      (await pullHostAgents(host)).records;

  /// Marker the remote script prints once it has actually listed `agents/`.
  ///
  /// Without it an empty result is indistinguishable from a working host with
  /// no agents, a `$HOME` that resolved to the wrong place, a cleaned
  /// directory, or a shell that failed before the loop — and
  /// [_pruneDeletedLocals] reads "no remote records" as "the user deleted
  /// every agent", deleting the chats and cascading to their messages.
  static const _listedMarker = '===AGENTDOCK-LISTED===';

  /// Agent records plus whether the listing itself can be trusted.
  Future<HostAgentPull> pullHostAgents(Host host) async {
    final root = await _root(host);
    final q = SshService.shellQuote;
    final dir = '$root/agents';
    final script =
        'd=${q(dir)}; '
        '[ -d "\$d" ] || exit 0; '
        'echo ${q(_listedMarker)}; '
        'for f in "\$d"/*.json; do '
        '[ -f "\$f" ] || continue; '
        'echo ${q(_marker)}; '
        'cat "\$f"; '
        'done';
    final raw = await _ssh.exec(host, 'sh -c ${q(script)}');
    final listed = raw.contains(_listedMarker);

    final out = <AgentDockRecord>[];
    var malformed = 0;
    for (final chunk in raw.split(_marker).skip(1)) {
      final trimmed = chunk.trim();
      if (trimmed.isEmpty) continue;
      try {
        final decoded = jsonDecode(trimmed);
        if (decoded is Map) {
          out.add(AgentDockRecord.fromJson(Map<String, dynamic>.from(decoded)));
        } else {
          malformed++;
        }
      } catch (e) {
        malformed++;
        SafeLog.d('agentdock agent record parse failed', e);
      }
    }
    return HostAgentPull(
      records: out,
      listed: listed,
      malformedRecords: malformed,
    );
  }

  Future<List<ChatMessage>> pullMessages(Host host, String chatId) async {
    final root = await _root(host);
    final path = SshService.shellQuote('$root/messages/$chatId.jsonl');
    final raw = await _ssh.exec(
      host,
      'cat $path 2>/dev/null || true',
      timeout: const Duration(seconds: 30),
    );
    // A whole archive can be megabytes of JSONL: parse it in a worker isolate.
    if (raw.length < 16 * 1024) return _decodeJsonl(raw);
    return Isolate.run(() => _decodeJsonl(raw));
  }

  static List<ChatMessage> _decodeJsonl(String raw) {
    final messages = <ChatMessage>[];
    for (final line in raw.split('\n')) {
      final t = line.trim();
      if (t.isEmpty) continue;
      try {
        final decoded = jsonDecode(t);
        if (decoded is Map) {
          messages.add(ChatMessage.fromMap(Map<String, Object?>.from(decoded)));
        }
      } catch (_) {
        // Skip a corrupt line rather than lose the archive.
      }
    }
    return messages;
  }

  static String _encodeAll(List<ChatMessage> messages) {
    final buf = StringBuffer();
    for (final m in messages) {
      buf.writeln(jsonEncode(m.toMap()));
    }
    return buf.toString();
  }

  /// Union by id (longer body wins), sorted by createdAt then id.
  static List<ChatMessage> _unionMessages(
    List<ChatMessage> a,
    List<ChatMessage> b,
  ) {
    final byId = <String, ChatMessage>{};
    for (final m in [...a, ...b]) {
      final prev = byId[m.id];
      if (prev == null || m.content.length >= prev.content.length) {
        byId[m.id] = m;
      }
    }
    final out = byId.values.toList()
      ..sort((x, y) {
        final c = x.createdAt.compareTo(y.createdAt);
        if (c != 0) return c;
        return x.id.compareTo(y.id);
      });
    return out;
  }

  /// Test seam for [_unionMessages].
  @visibleForTesting
  static List<ChatMessage> unionMessagesForTest(
    List<ChatMessage> a,
    List<ChatMessage> b,
  ) => _unionMessages(a, b);

  /// Pull all agents for [host] into local DB (create repos by path as needed).
  ///
  /// Also removes local chats that were deleted on another device (tombstones
  /// under `~/.agentdock/deleted/`).
  ///
  /// [probes]: also refresh remote MCP / skill state (slow; off for live
  /// updates, which only need the chat records).
  Future<int> syncHostCatalog(Host host, {bool probes = true}) async {
    final pull = await pullHostAgents(
      host,
    ).timeout(const Duration(seconds: 12));
    final remote = pull.records;
    final deletedIds = await pullDeletedAgentIds(
      host,
    ).timeout(const Duration(seconds: 8), onTimeout: () => <String>{});
    var merged = 0;
    final remoteIds = <String>{};
    // One read of this host's repos and chats for the whole sweep. Per-record
    // `findOrCreateRepoByPath` + `getChat` made a refresh O(chats) queries on a
    // 1 s debounce, all decoded on Flutter's isolate.
    final repos = await _db.listRepos(hostId: host.id);
    final reposByPath = {
      for (final repo in repos) normalizePath(repo.remotePath): repo,
    };
    final hostRepoIds = {for (final repo in repos) repo.id};
    final localChats = <String, Chat>{
      for (final chat in await _db.listAllChats())
        if (hostRepoIds.contains(chat.repoId)) chat.id: chat,
    };
    for (final record in remote) {
      if (record.repoPath.isEmpty) {
        // A record we cannot place still proves the agent exists on the host.
        // Skipping it before this line is what made one malformed file enough
        // to have every local chat on the host reaped as "deleted remotely".
        remoteIds.add(record.id);
        continue;
      }
      // Prefer deletion: a tombstone wins over a leftover/resurrected JSON.
      if (deletedIds.contains(record.id)) {
        unawaited(_reapResurrectedAgent(host, record.id));
        continue;
      }
      remoteIds.add(record.id);
      var repo = reposByPath[normalizePath(record.repoPath)];
      if (repo == null) {
        repo = await _db.findOrCreateRepoByPath(
          hostId: host.id,
          remotePath: record.repoPath,
          name: record.repoName,
        );
        reposByPath[normalizePath(repo.remotePath)] = repo;
        hostRepoIds.add(repo.id);
      }
      final local = localChats[record.id];
      if (local == null) {
        final sort = await _db.nextChatSortOrder(repo.id);
        await _db.upsertChat(record.toChat(repoId: repo.id, sortOrder: sort));
        merged++;
      } else if (!local.updatedAt.isAfter(record.updatedAt)) {
        await _db.upsertChat(
          AgentDockRecord.mergeSessionState(
            AgentDockRecord.mergeTitle(
              local.copyWith(
                status: ChatStatus.values.firstWhere(
                  (s) => s.name == record.status,
                  orElse: () => local.status,
                ),
                updatedAt: record.updatedAt,
              ),
              record,
            ),
            record,
          ),
        );
        merged++;
      } else {
        // Local is newer for status, but title / session handles may still
        // have been updated on another device.
        final withTitle = AgentDockRecord.mergeTitle(local, record);
        final withSession = AgentDockRecord.mergeSessionState(
          withTitle,
          record,
        );
        if (withSession.title != local.title ||
            withSession.titleUpdatedAt != local.titleUpdatedAt ||
            withSession.acpSessionId != local.acpSessionId ||
            withSession.journalOffset != local.journalOffset ||
            withSession.modelId != local.modelId) {
          await _db.upsertChat(withSession);
          merged++;
        }
      }
      // Read state is its own axis: another device may have read the chat
      // without being the newest writer of the agent record itself.
      if (record.lastReadAt != null) {
        await _db.markChatRead(record.id, at: record.lastReadAt);
      }
      await _absorbImportedOutbound(record);
      // Catalog refresh intentionally stops at metadata. Pulling every full
      // transcript here made one refresh O(hosts × chats × transcript size)
      // and parsed all of that JSON on Flutter's UI isolate. The selected chat
      // performs its targeted transcript merge after Connect instead.
    }

    merged += await _pruneDeletedLocals(
      chats: localChats.values.toList(growable: false),
      deletedIds: deletedIds,
      remoteIds: remoteIds,
      pruneMissing: pull.trustworthyForPruning,
    );
    if (!probes) return merged;
    try {
      await McpDeployService(
        _ssh,
        _db,
      ).syncRemoteMcpState(host).timeout(const Duration(seconds: 20));
    } catch (e) {
      SafeLog.d('remote MCP probe ${host.alias} failed', e);
    }
    try {
      await SkillDeployService(
        _ssh,
        _db,
      ).syncRemoteSkillState(host).timeout(const Duration(seconds: 30));
    } catch (e) {
      SafeLog.d('remote skill probe ${host.alias} failed', e);
    }
    return merged;
  }

  /// Take over another device's still-pending sends without clobbering ours.
  ///
  /// This used to overwrite the local queue with the record's. The record is
  /// written from whichever device pushed last, so a message the host refused
  /// weeks ago bounced between phone and Mac indefinitely: imported, re-sent,
  /// refused, pushed back. See [mergeImportedOutbound].
  Future<void> _absorbImportedOutbound(AgentDockRecord record) async {
    if (record.outboundQueue.isEmpty) return;
    // A live runtime does the same merge in memory and persists it itself;
    // see [absorbIntoRuntime].
    final taken = await absorbIntoRuntime?.call(record.id, record.outboundQueue);
    if (taken == true) return;
    final local = await _db.getOutboundQueue(record.id);
    final merged = mergeImportedOutbound(
      local: local,
      imported: record.outboundQueue,
      delivered: (await _db.getDeliveredUserIds(record.id)).toSet(),
    );
    if (merged.length == local.length) return;
    await _db.setOutboundQueue(record.id, merged);
  }

  /// Drop local chats deleted remotely, and any leftover row whose host record
  /// is gone (with a short grace window for brand-new unpushed agents).
  ///
  /// [pruneMissing] gates only the second, inferred case. A tombstone is an
  /// explicit "this was deleted" and is always honoured; "no record came back"
  /// is a guess, and an empty or partial read of `agents/` makes it a wrong
  /// one that costs the user every chat on the host.
  Future<int> _pruneDeletedLocals({
    required List<Chat> chats,
    required Set<String> deletedIds,
    required Set<String> remoteIds,
    required bool pruneMissing,
  }) async {
    var pruned = 0;
    final now = DateTime.now();
    for (final chat in chats) {
      final tombstoned = deletedIds.contains(chat.id);
      final missing = !remoteIds.contains(chat.id);
      if (!tombstoned && !missing) continue;
      if (!tombstoned) {
        if (!pruneMissing) continue;
        // Brand-new local create may not have landed on the host yet.
        final age = now.difference(chat.createdAt);
        if (age < const Duration(minutes: 2)) continue;
      }
      await _db.deleteChat(chat.id);
      _pushedLines.remove(chat.id);
      _pushedPrefixHash.remove(chat.id);
      _dirtyChats.remove(chat.id);
      _pushTimers.remove(chat.id)?.cancel();
      onChatRemoved?.call(chat.id);
      pruned++;
    }
    return pruned;
  }

  Future<bool> _isDeletedOnHost(Host host, String chatId) async {
    final root = await _root(host);
    final path = SshService.shellQuote('$root/deleted/$chatId.json');
    final raw = await _ssh.exec(host, 'test -f $path && echo YES || echo NO');
    return raw.trim() == 'YES';
  }

  /// Remove a host agent record that came back after a delete tombstone.
  Future<void> _reapResurrectedAgent(Host host, String chatId) async {
    try {
      final root = await _root(host);
      final q = SshService.shellQuote;
      await _ssh.exec(
        host,
        'rm -f ${q('$root/agents/$chatId.json')} '
        '${q('$root/messages/$chatId.jsonl')}',
      );
    } catch (e) {
      SafeLog.d('reap resurrected agent $chatId failed', e);
    }
  }

  /// Fold the remote transcript for [chatId] into the local one.
  ///
  /// Union by message id rather than picking a winner: the phone may hold
  /// messages written offline that the host has never seen, and the host may
  /// hold messages produced by an agent that ran while the phone was away.
  /// Both belong in the transcript.
  Future<bool> syncChatMessages({
    required Host host,
    required String chatId,
  }) async {
    final remote = await pullMessages(
      host,
      chatId,
    ).timeout(const Duration(seconds: 12));
    if (remote.isEmpty) return false;
    final changed = await _db.mergeMessages(chatId, remote);
    if (changed > 0) {
      // Remote gained lines we did not have, so our append watermark is stale.
      _pushedLines.remove(chatId);
    }
    return changed > 0;
  }

  /// Pull one agent record from the host and merge session handles locally.
  ///
  /// Called before connecting on a second device so it resumes the same ACP
  /// conversation the first device opened, not a blank session. Also picks up
  /// a rename that landed on the host from another device.
  Future<bool> syncChatRecord({
    required Host host,
    required String chatId,
  }) async {
    final record = await pullAgentRecord(
      host,
      chatId,
    ).timeout(const Duration(seconds: 8));
    if (record == null) return false;
    final local = await _db.getChat(chatId);
    if (local == null) return false;
    final merged = AgentDockRecord.mergeSessionState(
      AgentDockRecord.mergeTitle(local, record),
      record,
    );
    if (merged.title == local.title &&
        merged.titleUpdatedAt == local.titleUpdatedAt &&
        merged.acpSessionId == local.acpSessionId &&
        merged.journalOffset == local.journalOffset &&
        merged.modelId == local.modelId) {
      return false;
    }
    await _db.upsertChat(merged);
    return true;
  }

  Future<AgentDockRecord?> pullAgentRecord(Host host, String chatId) async {
    final root = await _root(host);
    final path = SshService.shellQuote('$root/agents/$chatId.json');
    final raw = await _ssh.exec(host, 'cat $path 2>/dev/null || true');
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return null;
    try {
      final decoded = jsonDecode(trimmed);
      if (decoded is Map) {
        return AgentDockRecord.fromJson(Map<String, dynamic>.from(decoded));
      }
    } catch (e) {
      SafeLog.d('agentdock agent record parse failed', e);
    }
    return null;
  }

  /// Push pending chat writes immediately — used when the app backgrounds so
  /// another device can pull the latest transcript from the host.
  Future<void> flushPendingPushes() {
    final active = _flushInFlight;
    if (active != null) return active;
    late final Future<void> run;
    run = _flushPendingPushes().whenComplete(() {
      if (identical(_flushInFlight, run)) _flushInFlight = null;
    });
    _flushInFlight = run;
    return run;
  }

  Future<void> _flushPendingPushes() async {
    final pending = <String>{..._dirtyChats, ..._pushTimers.keys};
    for (final timer in _pushTimers.values) {
      timer.cancel();
    }
    _pushTimers.clear();
    // The old implementation uploaded every chat ever created whenever the
    // app lost focus. On desktop that can happen while switching windows and
    // caused minutes of hidden SSH/JSON work. Only dirty chats need flushing.
    for (final chatId in pending) {
      try {
        await pushChatById(chatId);
      } catch (e) {
        SafeLog.d('agentdock flush push $chatId failed', e);
      }
    }
  }

  /// Best-effort catalog sync for every host (used by Agents refresh).
  Future<String?> syncAllHostsCatalog() {
    final active = _catalogSyncInFlight;
    if (active != null) return active;
    late final Future<String?> run;
    run = _syncAllHostsCatalog().whenComplete(() {
      if (identical(_catalogSyncInFlight, run)) {
        _catalogSyncInFlight = null;
      }
    });
    _catalogSyncInFlight = run;
    return run;
  }

  Future<String?> _syncAllHostsCatalog() async {
    final hosts = await _db.listHosts();
    if (hosts.isEmpty) return null;
    final errors = <String>[];
    var total = 0;
    // Cap parallelism — many hosts share one ProxyJump (bastion), and blasting
    // every catalog sync at once surfaces as "ssh open failed" / create-agent
    // failures on jumped machines like RTX.
    // One host at a time. Even where dartssh2 offloads key exchange, packet
    // decoding, JSON parsing, and local merges return to Flutter's isolate;
    // parallel sweeps create bursty frame starvation.
    const maxConcurrent = 1;
    var next = 0;
    Future<void> worker() async {
      while (true) {
        final i = next++;
        if (i >= hosts.length) return;
        final host = hosts[i];
        try {
          total += await syncHostCatalog(host);
        } catch (e) {
          SafeLog.d('agentdock sync ${host.alias} failed', e);
          errors.add(host.displayLabel);
        }
      }
    }

    await Future.wait([
      for (var i = 0; i < maxConcurrent && i < hosts.length; i++) worker(),
    ]);
    if (errors.isEmpty) {
      return total > 0 ? 'Synced $total agent(s) from remote' : null;
    }
    return 'AgentDock: failed for ${errors.join(', ')}'
        '${total > 0 ? ' · merged $total' : ''}';
  }

  Future<String> _root(Host host) async {
    final cached = _rootCache[host.id];
    if (cached != null) return cached;
    final home = await _ssh.remoteHomeDirectory(host);
    final root = '${home == '/' ? '' : home}/.agentdock';
    await _ssh.exec(
      host,
      'mkdir -p ${SshService.shellQuote('$root/agents')} '
      '${SshService.shellQuote('$root/messages')} '
      '${SshService.shellQuote('$root/deleted')}',
    );
    _rootCache[host.id] = root;
    return root;
  }

  Future<void> _writeFile(Host host, String path, String contents) async {
    // Body over stdin, never inline: the command-line limit is 128 KiB.
    await _ssh.exec(
      host,
      'cat > ${SshService.shellQuote(path)}',
      input: utf8.encode(contents),
      timeout: const Duration(seconds: 60),
    );
  }

  void dispose() {
    for (final t in _pushTimers.values) {
      t.cancel();
    }
    _pushTimers.clear();
    _dirtyChats.clear();
    _watermarkSaveTimer?.cancel();
  }
}
