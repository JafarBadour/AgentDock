import 'dart:async';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../app/app_theme.dart';
import '../../app/platform_layout.dart';
import '../../app/providers.dart';
import '../../data/models/agent_mode.dart';
import '../../data/models/agent_model.dart';
import '../../data/models/agent_provider.dart';
import '../../data/models/archon_chat.dart';
import '../../data/models/chat.dart';
import '../../data/models/chat_message.dart';
import '../../data/models/host.dart';
import '../../data/models/prompt_image.dart';
import '../../data/models/repo.dart';
import '../../data/models/tool_call_state.dart';
import '../../data/secure/safe_log.dart';
import '../../services/adsm_client.dart';
import '../../services/agent_session.dart';
import '../../services/archon_voice.dart';
import '../../services/chat_connect_coordinator.dart';
import '../../services/chat_session_runtime.dart';
import '../../services/cursor_acp_service.dart';
import '../../services/gcp_speech_service.dart';
import '../../services/ssh_service.dart';
import 'agent_activity_strip.dart';
import '../archon/archon_activity_panel.dart';
import '../archon/archon_voice_bar.dart';
import '../archon/archon_managed_panel.dart';
import '../archon/archon_settings.dart';
import 'agent_setup_guide.dart';
import 'agent_status_indicators.dart';
import 'composer_model_footer.dart';
import 'file_mention.dart';
import 'image_paste.dart';
import '../connect/claude_login_sheet.dart';
import '../connect/codex_login_sheet.dart';
import 'model_picker_sheet.dart';
import 'project_files_screen.dart';
import 'transcript_blocks.dart';
import 'transcript_snapshot.dart';
import 'transcript_view.dart';
import '../../services/transcript_budget.dart';
import '../../services/transcript_parse.dart';

/// What a mic-button release should do, given where the recorder is.
///
/// Separated from the widget because the bug it fixes is invisible in the
/// widget: the release handler used to be wired only while `_recordingVoice`,
/// so a tap released *during* startup had no handler to run at all and the
/// recorder came up latched on, with no Stop button anywhere.
@visibleForTesting
enum VoiceRelease {
  /// Nothing is running — the press never opened the mic.
  ignore,

  /// The recorder is still starting: remember the release and apply it when
  /// it comes up.
  deferRelease,

  /// As [deferRelease], but the finger had already slid into the cancel zone.
  deferCancel,

  /// Throw the recording away.
  cancel,

  /// Hands-free: keep recording until Stop.
  lock,

  /// Stop and transcribe.
  finish,
}

/// Decide what a mic release means. Pure — see [VoiceRelease].
@visibleForTesting
VoiceRelease voiceReleaseAction({
  required bool starting,
  required bool recording,
  required bool cancelArmed,
  required bool lockArmed,
  required bool locked,
}) {
  if (starting && !recording) {
    return cancelArmed ? VoiceRelease.deferCancel : VoiceRelease.deferRelease;
  }
  if (!recording) return VoiceRelease.ignore;
  if (cancelArmed) return VoiceRelease.cancel;
  if (lockArmed || locked) return VoiceRelease.lock;
  return VoiceRelease.finish;
}

class ChatScreen extends ConsumerStatefulWidget {
  const ChatScreen({super.key, required this.chatId});

  final String chatId;

  @override
  ConsumerState<ChatScreen> createState() => _ChatScreenState();
}

class _ChatScreenState extends ConsumerState<ChatScreen>
    with SingleTickerProviderStateMixin
    implements ConnectUiDelegate {
  final _composer = TextEditingController();

  /// Offline / pre-connect transcript from DB.
  final List<TranscriptEntry> _dbEntries = [];

  Chat? _chat;
  Repo? _repo;
  Host? _host;
  bool _loading = true;
  bool _sending = false;
  bool _forking = false;

  /// Whether Archon should speak its replies, and how. Set by the voice bar;
  /// read when a reply completes.
  ArchonVoiceMode _archonVoiceMode = ArchonVoiceMode.text;

  /// SSH/ADSM bring-up — ValueNotifiers so progress never setStates the
  /// whole transcript (that was freezing scroll/typing on the UI isolate).
  final ValueNotifier<bool> _connectingN = ValueNotifier(false);
  final ValueNotifier<String?> _connectStatusN = ValueNotifier(null);
  bool get _connecting => _connectingN.value;
  set _connecting(bool value) => _connectingN.value = value;
  String? get _connectStatus => _connectStatusN.value;
  set _connectStatus(String? value) => _connectStatusN.value = value;
  String? _error;

  /// Next connect should mint `session/new` (e.g. after deploying MCPs).
  bool _forceFreshSession = false;

  /// Message typed while SSH/ADSM is still coming up — delivered after connect.
  String? _deferredSendText;
  List<ChatImageRef> _deferredSendImages = const [];
  bool _showSdkInstallGuide = false;

  /// Avoid looping ClaudeLoginSheet when the same auth error stays sticky.
  bool _authReauthPrompted = false;
  bool _authReauthInFlight = false;

  /// True when the last connect attached to an agent that was still running,
  /// so the conversation carried over untouched.
  bool _resumedInPlace = false;

  AgentSessionMode _mode = AgentSessionMode.agent;
  PermissionPolicy _permission = PermissionPolicy.allowAll;

  ChatSessionRuntime? _runtime;
  VoidCallback? _runtimeListener;
  Timer? _markReadTimer;
  Timer? _runtimeUiCoalesce;
  bool _runtimeUiDirty = false;

  /// Streaming invalidates the small status labels ([_chromeUiEpoch]) far
  /// more often than the Scaffold chrome around the transcript
  /// ([_transcriptUiEpoch]: queue bar, permission prompt, error banners).
  /// The list itself listens to [_transcriptN] only.
  final ValueNotifier<int> _chromeUiEpoch = ValueNotifier(0);
  final ValueNotifier<int> _transcriptUiEpoch = ValueNotifier(0);
  final ValueNotifier<int> _composerUiEpoch = ValueNotifier(0);

  /// What the transcript list paints. Only [TranscriptView] listens, so a
  /// stream flush never rebuilds the chrome around it.
  final ValueNotifier<TranscriptSnapshot> _transcriptN = ValueNotifier(
    TranscriptSnapshot.empty,
  );
  final TranscriptController _transcriptCtl = TranscriptController();
  final ValueNotifier<({bool streaming, bool connected, int queuedCount})>
  _composerRuntimeN = ValueNotifier((
    streaming: false,
    connected: false,
    queuedCount: 0,
  ));
  bool _wasWorking = false;
  int _lastOutboundQueueLen = 0;
  int _messageCount = 0;
  final List<ChatImageRef> _pendingImages = [];
  bool _pickingImages = false;
  bool _composerHasText = false;
  bool _recordingVoice = false;
  bool _transcribingVoice = false;

  /// Bumped when a new transcription starts or is abandoned so late results drop.
  int _transcribeEpoch = 0;
  bool _showSlashMenu = false;
  bool _compressing = false;

  /// Memoized [buildTranscriptBlocks] result (keyed on the cheap fingerprint).
  List<ChatBlock>? _cachedBlocks;
  String? _blocksCacheKey;

  /// Fingerprint of transcript content; activity-only changes skip list rebuild.
  String _lastTranscriptFp = '';

  /// Telegram-style: recording continues after finger-up until stop.
  bool _voiceLocked = false;
  bool _voiceCancelArmed = false;
  bool _voiceLockArmed = false;
  double _voiceDragDx = 0;
  double _voiceDragDy = 0;
  DateTime? _voiceStartedAt;
  Timer? _voiceTick;
  int _voiceElapsedSec = 0;
  late final AnimationController _voicePulse;
  bool _voiceStarting = false;
  bool _voiceReleasePending = false;
  bool _voiceCancelPending = false;

  static const _slashCommands = [
    (cmd: 'compress', hint: 'Summarize this conversation for later schedules'),
    (cmd: 'schedule', hint: 'Schedule a prompt on the host'),
  ];

  static const _voiceCancelThreshold = -72.0;
  static const _voiceLockThreshold = -56.0;

  void _syncComposerDraft([String? text]) {
    _composerDrafts.setDraft(widget.chatId, text ?? _composer.text);
  }

  // Riverpod refuses `ref` once the element is unmounted, and on current
  // Flutter `StatefulElement.unmount` runs before `State.dispose`, so
  // everything dispose() touches through a provider is captured here.
  late final ChatComposerDrafts _composerDrafts;
  late final StateController<String?> _focusedChatId;
  late final GcpSpeechService _speech;

  @override
  void initState() {
    super.initState();
    _composerDrafts = ref.read(chatComposerDraftsProvider.notifier);
    _focusedChatId = ref.read(focusedChatIdProvider.notifier);
    _speech = ref.read(gcpSpeechServiceProvider);
    _voicePulse = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 700),
    );
    _composer.addListener(_onComposerChanged);
    final saved = ref.read(chatComposerDraftsProvider)[widget.chatId];
    if (saved != null && saved.isNotEmpty) {
      _composer.text = saved;
      _composerHasText = saved.trim().isNotEmpty;
      _showSlashMenu =
          saved.startsWith('/') &&
          !saved.contains('\n') &&
          !saved.contains(' ');
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _focusedChatId.state = widget.chatId;
    });
    // The coordinator owns bring-up; this screen only reflects it and lends
    // it a `context` for the sign-in sheets while mounted.
    ref
        .read(chatConnectCoordinatorProvider.notifier)
        .attachUi(widget.chatId, this);
    ref.listenManual(
      chatConnectCoordinatorProvider.select((m) => m[widget.chatId]),
      (_, next) => _applyConnectProgress(next),
      fireImmediately: true,
    );
    _bootstrap();
  }

  void _onComposerChanged() {
    final raw = _composer.text;
    // The controller already owns the live text. Publishing a copied Riverpod
    // map on every keystroke needlessly woke the whole provider graph; the
    // draft is captured when this screen is disposed (and when Send clears it).
    final has = raw.trim().isNotEmpty;
    final slash =
        raw.startsWith('/') && !raw.contains('\n') && !raw.contains(' ');
    if (has != _composerHasText || slash != _showSlashMenu) {
      _composerHasText = has;
      _showSlashMenu = slash;
      if (mounted) _composerUiEpoch.value++;
    } else if (mounted && slash) {
      _composerUiEpoch.value++; // refresh slash-command filtering only
    }
  }

  /// When true, SQLite still has messages older than [_dbEntries] (offline).
  bool _localHasMoreOlder = false;

  bool get _hasMoreOlderArchive => _runtime?.hasMoreOlder ?? _localHasMoreOlder;

  bool _loadingOlderHistory = false;

  /// Explicit "load earlier" — pulls another ~1 MiB from SQLite / host.
  ///
  /// Rows land at the far (top) end of a reversed list, so nothing on screen
  /// moves and no scroll correction is needed.
  Future<void> _loadOlderHistoryChunk() async {
    if (!mounted || _loadingOlderHistory) return;
    _loadingOlderHistory = true;
    _publishTranscript();
    try {
      final runtime = _runtime;
      final int added;
      if (runtime != null && !runtime.closed) {
        added = await runtime.loadOlderTranscriptChunk();
        _localHasMoreOlder = runtime.hasMoreOlder;
      } else {
        added = await _loadOlderChunkOffline();
      }
      if (!mounted) return;
      if (added == 0 && !_hasMoreOlderArchive) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('No earlier messages'),
            duration: Duration(seconds: 2),
            behavior: SnackBarBehavior.floating,
          ),
        );
      }
    } catch (e) {
      SafeLog.d('load older transcript chunk failed', e);
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('Could not load earlier messages: $e'),
            behavior: SnackBarBehavior.floating,
          ),
        );
      }
    } finally {
      _loadingOlderHistory = false;
      if (mounted) _publishTranscript();
    }
  }

  Future<int> _loadOlderChunkOffline() async {
    final db = ref.read(appDatabaseProvider);
    String? beforeId;
    for (final entry in _dbEntries) {
      final id = entry.messageId;
      if (id != null && id.isNotEmpty) {
        beforeId = id;
        break;
      }
    }
    if (beforeId == null) {
      _localHasMoreOlder = false;
      return 0;
    }
    final page = await db.listOlderMessagesByBytes(
      widget.chatId,
      beforeId: beforeId,
      maxBytes: kTranscriptChunkBytes,
    );
    if (page.messages.isEmpty) {
      _localHasMoreOlder = page.hasMore;
      return 0;
    }
    final olderEntries = await entriesFromMessagesOffThread(page.messages);
    if (!mounted) return 0;
    _dbEntries.insertAll(0, olderEntries);
    _localHasMoreOlder = page.hasMore;
    _messageCount = _dbEntries.length;
    return page.messages.length;
  }

  /// Paint from SQLite immediately; the network only ever upgrades what is
  /// already on screen.
  Future<void> _bootstrap() async {
    final db = ref.read(appDatabaseProvider);
    final chat = await db.getChat(widget.chatId);
    if (chat == null) {
      setState(() {
        _loading = false;
        _error = 'Chat not found';
      });
      return;
    }
    final repo = await db.getRepo(chat.repoId);
    final host = repo == null ? null : await db.getHost(repo.hostId);
    final page = await db.listRecentMessagesByBytes(
      chat.id,
      maxBytes: kTranscriptChunkBytes,
    );
    final messages = page.messages;

    // Tool JSON decodes in a worker isolate; the screen only ever holds
    // summaries (same shape as the live runtime), so block building is cheap.
    final entries = await entriesFromMessagesOffThread(messages);
    if (!mounted) return;
    _dbEntries
      ..clear()
      ..addAll(entries);
    _localHasMoreOlder = page.hasMore;

    setState(() {
      _chat = chat;
      _repo = repo;
      _host = host;
      _messageCount = messages.length;
      _loading = false;
    });
    _publishTranscript();

    final existing = ref.read(activeAcpSessionsProvider.notifier).get(chat.id);
    if (existing != null) {
      _bindRuntime(existing);
      _localHasMoreOlder = existing.hasMoreOlder || _localHasMoreOlder;
      // A live runtime already owns the current tail. Re-reading and merging
      // hundreds of DB rows on every tab switch made chat selection stutter.
      if (existing.entries.isEmpty) {
        unawaited(existing.syncTranscriptFromDb());
      }
    }
    // Do NOT auto-run SSH/ADSM or remote sync on open. Key decoding, SSH packet
    // handling, transcript JSON, and merge notifications contend with Flutter
    // frames. Connect happens on send or an explicit Connect tap.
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

  /// While the transcript is on screen the user is by definition seeing it, so
  /// keep the read watermark moving. Debounced: a streaming turn notifies far
  /// too often to write on every tick.
  void _scheduleMarkRead() {
    _markReadTimer ??= Timer(const Duration(seconds: 3), () {
      _markReadTimer = null;
      if (!mounted) return;
      unawaited(
        ref.read(appDatabaseProvider).markChatRead(widget.chatId).then((_) {
          if (!mounted) return;
          ref.read(agentDockServiceProvider).schedulePushChat(widget.chatId);
        }),
      );
    });
  }

  void _syncComposerRuntime(ChatSessionRuntime? runtime) {
    final next = (
      streaming: runtime?.isWorking ?? false,
      connected: runtime != null && !runtime.closed,
      queuedCount: runtime?.outboundQueue.length ?? 0,
    );
    if (_composerRuntimeN.value != next) {
      _composerRuntimeN.value = next;
    }
  }

  /// Attach this screen to [runtime].
  ///
  /// [jumpToLatest] only when the user's own action caused the bind (send,
  /// deferred flush, /compress). Every bind used to scroll to the live end,
  /// and a bind happens on adoption too — reconnect, a sibling device
  /// attaching, the post-frame adopt in `build` — so a reader scrolled up in
  /// history was yanked to the bottom by a flapping bridge they could not see.
  void _bindRuntime(ChatSessionRuntime runtime, {bool jumpToLatest = false}) {
    if (_runtimeListener != null && _runtime != null) {
      _runtime!.removeListener(_runtimeListener!);
    }
    _runtime = runtime;
    runtime.chatMeta = _chat;
    _mode = runtime.mode;
    _permission = runtime.permissionPolicy;
    _wasWorking = runtime.isWorking;
    _runtimeListener = () {
      if (!mounted) return;
      if (runtime.chatMeta != null) {
        _chat = runtime.chatMeta;
      }
      _mode = runtime.mode;
      _permission = runtime.permissionPolicy;
      // Auto-reconnect clears runtime.lastError, but this screen used to copy
      // "ADSM channel closed" into sticky [_error] and keep it after · live.
      if (runtime.reconnecting || !runtime.closed) {
        if (_error != null && isTransientBridgeErrorText(_error!)) {
          _error = null;
        }
        if (runtime.lastError != null &&
            isTransientBridgeErrorText(runtime.lastError!)) {
          runtime.lastError = null;
        }
      } else if (runtime.lastError != null &&
          !isTransientBridgeErrorText(runtime.lastError!)) {
        _error = runtime.lastError;
      }
      // Live output means the turn recovered — drop sticky banners so they
      // don't sit empty/red over the transcript.
      if (runtime.isWorking &&
          (runtime.assistantBuffer.isNotEmpty ||
              runtime.thoughtBuffer.isNotEmpty ||
              runtime.hasActiveTools)) {
        _error = null;
        _showSdkInstallGuide = false;
        _authReauthPrompted = false;
      }
      final authProbe = runtime.lastError ?? _error;
      if (authProbe != null && isAgentAuthFailureText(authProbe)) {
        _scheduleAuthReauthPrompt(authProbe);
      } else if (authProbe == null || authProbe.trim().isEmpty) {
        _authReauthPrompted = false;
      }
      final n = runtime.entries.length;
      if (n != _messageCount) _messageCount = n;

      final working = runtime.isWorking;
      final turnEnded = _wasWorking && !working;
      _wasWorking = working;
      if (turnEnded) unawaited(_speakArchonReply(runtime));
      final queueLen = runtime.outboundQueue.length;
      final queueChanged = queueLen != _lastOutboundQueueLen;
      _lastOutboundQueueLen = queueLen;
      _syncComposerRuntime(runtime);
      final needsImmediate =
          turnEnded ||
          queueChanged ||
          runtime.pendingPermission != null ||
          (runtime.lastError != null &&
              !isTransientBridgeErrorText(runtime.lastError!)) ||
          runtime.deliveryError != null;

      _scheduleRuntimeUi(immediate: needsImmediate);
    };
    runtime.addListener(_runtimeListener!);
    _lastOutboundQueueLen = runtime.outboundQueue.length;
    _syncComposerRuntime(runtime);
    _lastTranscriptFp = _transcriptContentFingerprint(runtime);
    _publishTranscript();
    _chromeUiEpoch.value++;
    _transcriptUiEpoch.value++;
    if (jumpToLatest) _jumpToLatest();
    // Coming back to a chat whose turn already finished should drain the queue.
    runtime.resumeOutboundQueue();
    unawaited(runtime.recoverTrailingUserPromptIfStuck());
    final stickyAuth = runtime.lastError ?? _error;
    if (stickyAuth != null && isAgentAuthFailureText(stickyAuth)) {
      _scheduleAuthReauthPrompt(stickyAuth);
    }
  }

  /// Coalesce ACP stream notifications — Claude can emit dozens per second.
  void _scheduleRuntimeUi({bool immediate = false}) {
    _runtimeUiDirty = true;
    if (immediate) {
      _runtimeUiCoalesce?.cancel();
      _runtimeUiCoalesce = null;
      _flushRuntimeUi();
      return;
    }
    if (_runtimeUiCoalesce?.isActive ?? false) return;
    // ~3 Hz: the list only repaints the streaming tail, so this is cheap.
    _runtimeUiCoalesce = Timer(const Duration(milliseconds: 320), () {
      _runtimeUiCoalesce = null;
      _flushRuntimeUi();
    });
  }

  String _chromeStatusLabel(ChatSessionRuntime? runtime) {
    final streaming = runtime?.isWorking ?? false;
    final connected = runtime != null && !runtime.closed;
    final reconnecting = runtime?.reconnecting ?? false;
    final remoteRunning = runtime?.remoteTurnActive == true;
    final sending = runtime?.sendingToHost == true;
    final activeToolEntries = runtime?.activeToolSummaries ?? const [];
    final activeTools = activeToolEntries.length;
    final pollingTools = [
      for (final t in activeToolEntries)
        if (t.isPollingWait) t,
    ];
    final isPolling = pollingTools.isNotEmpty;
    final activityLabel = runtime?.activityLabel;
    final hostStopped = runtime?.hostStopped ?? false;
    return switch (true) {
      _ when reconnecting => ' · reconnecting…',
      _ when remoteRunning && !connected => ' · running on host',
      _ when sending =>
        ' · ${activityLabel?.isNotEmpty == true ? activityLabel! : 'Sending to host…'}',
      _ when streaming && isPolling =>
        ' · Polling · ${pollingTools.first.displayTitle}',
      _ when streaming && activityLabel != null && activityLabel.isNotEmpty =>
        ' · $activityLabel',
      _ when streaming && activeTools == 1 =>
        ' · working · ${activeToolEntries.first.displayTitle}',
      _ when streaming && activeTools > 1 => ' · working · $activeTools tools',
      _ when streaming => ' · Thinking',
      // Before `live`: the bridge being open says nothing about the agent,
      // and saying "live" when the host has stopped it is how a reaped agent
      // used to disappear without a word.
      _ when hostStopped => ' · paused · send to resume',
      _ when connected && _resumedInPlace => ' · live · resumed',
      _ when connected => ' · live',
      _ => '',
    };
  }

  String _transcriptContentFingerprint(ChatSessionRuntime? runtime) {
    if (runtime == null) {
      return 'db:${_dbEntries.length}';
    }
    final tools = <String>[];
    for (final e in runtime.entries) {
      final t = e.tool;
      if (t == null || !t.isActive) continue;
      // Bucket output length so stdout growth does not thrash the list.
      final outBucket = (t.rawOutput?.length ?? 0) >> 12; // 4 KiB buckets
      tools.add('${t.toolCallId}:${t.status}:$outBucket');
      if (tools.length >= 8) break;
    }
    return [
      runtime.entries.length,
      runtime.outboundQueue.length,
      runtime.liveAssistantMessageId ?? '',
      runtime.assistantBuffer.length >> 5, // 32-char buckets
      runtime.thoughtBuffer.length >> 5,
      runtime.isWorking ? 1 : 0,
      runtime.pendingPermission?.requestId ?? '',
      tools.join(','),
    ].join('|');
  }

  void _flushRuntimeUi() {
    if (!mounted || !_runtimeUiDirty) return;
    _runtimeUiDirty = false;
    final fp = _transcriptContentFingerprint(_runtime);
    if (fp != _lastTranscriptFp) {
      _lastTranscriptFp = fp;
      _publishTranscript();
      // Chrome that mirrors transcript state (queue bar, permission prompt,
      // error banners) — cheap Scaffold rebuild, never the list itself.
      _transcriptUiEpoch.value++;
    }
    // Status / activity / error chrome — never forces a list rebuild.
    _chromeUiEpoch.value++;
    _scheduleMarkRead();
  }

  /// Resume following and scroll the transcript to its live end.
  void _jumpToLatest() => _transcriptCtl.jumpToLatest();

  /// Session closed — paint the SQLite transcript instead.
  void _dropRuntime() {
    _runtime = null;
    _lastTranscriptFp = '';
    _publishTranscript();
  }

  /// Build the immutable picture the list paints and hand it to the view.
  void _publishTranscript() {
    if (!mounted) return;
    final runtime = _runtime;
    final queue = runtime?.outboundQueue ?? const <ChatMessage>[];
    final queuedIds = {for (final m in queue) m.id};
    // Queued messages live in the DB but stay out of [entries] until promoted,
    // so filter defensively in case a stale row is still present.
    final rawEntries = runtime?.entries ?? _dbEntries;
    final liveAssistantId = runtime?.liveAssistantMessageId;
    final filtered = [
      for (final e in rawEntries)
        if (e.messageId == null ||
            (!queuedIds.contains(e.messageId) &&
                e.messageId != liveAssistantId))
          e,
    ];
    final entries = entriesByTime(filtered);
    final streaming = runtime?.isWorking ?? false;
    final blocks = _blocksForMemoized(entries, openTurnActive: streaming);
    final next = TranscriptSnapshot(
      blocks: blocks,
      liveThinking: runtime?.thoughtBuffer ?? '',
      liveAssistant: runtime?.assistantBuffer ?? '',
      liveAssistantId: liveAssistantId,
      streaming: streaming,
      queued: queue.isEmpty ? const [] : List<ChatMessage>.from(queue),
      hasMoreOlder: _hasMoreOlderArchive,
      loadingOlder: _loadingOlderHistory,
    );
    _transcriptN.value = next;
  }

  Future<void> _prefetchModelCatalogIfNeeded(
    ChatSessionRuntime runtime, {
    bool swallowErrors = true,
  }) async {
    if (runtime.closed ||
        runtime.availableModels.isNotEmpty ||
        runtime.promptInFlight ||
        runtime.sendingToHost) {
      return;
    }
    final host = _host;
    if (host == null) return;
    try {
      final mcps = await ref
          .read(appDatabaseProvider)
          .listEnabledMcpsForHost(host.id);
      await runtime.ensureModelCatalog(
        mcps.map((m) => m.toAcpConfig()).toList(growable: false),
      );
      if (mounted) setState(() {});
    } catch (e) {
      SafeLog.d('prefetch model catalog failed', e);
      if (!swallowErrors) rethrow;
    }
  }

  Future<void> _pickModel() async {
    String? connectError;
    // The model list only exists on a live session, so connect first rather
    // than showing an empty picker.
    if ((_runtime?.availableModels ?? const []).isEmpty && !_connecting) {
      try {
        await _ensureAcp();
      } catch (e) {
        connectError = e.toString();
        SafeLog.d('connect before model picker failed', e);
      }
    }
    if (!mounted) return;

    var runtime =
        _runtime ??
        ref.read(activeAcpSessionsProvider.notifier).get(widget.chatId);

    if (runtime != null && !runtime.closed) {
      try {
        await _prefetchModelCatalogIfNeeded(runtime, swallowErrors: false);
        // Session events can land a tick after Connect — retry once if empty.
        if (runtime.availableModels.isEmpty) {
          await Future<void>.delayed(const Duration(milliseconds: 600));
          if (!mounted) return;
          await _prefetchModelCatalogIfNeeded(runtime, swallowErrors: false);
        }
      } catch (e) {
        connectError ??= e.toString();
        SafeLog.d('model catalog refresh in picker failed', e);
      }
    }
    if (!mounted) return;

    runtime =
        _runtime ??
        ref.read(activeAcpSessionsProvider.notifier).get(widget.chatId);

    final models = runtime?.availableModels ?? const <AgentModel>[];
    if (models.isEmpty) {
      final connected = runtime != null && !runtime.closed;
      final detail =
          connectError ??
          _error ??
          runtime?.lastError ??
          runtime?.deliveryError;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            detail != null && detail.trim().isNotEmpty
                ? 'Cannot get the model list: $detail'
                : connected
                ? 'No models from the agent yet. Wait for Connect to finish, then try again.'
                : 'Connect to the agent first — models load from the live session.',
          ),
        ),
      );
    }

    final chosen = await ModelPickerSheet.show(
      context,
      models: models,
      selectedId: _selectedModel?.modelId,
      connected: runtime != null && !runtime.closed,
    );
    if (chosen == null || !mounted) return;

    try {
      if (runtime != null && !runtime.closed) {
        await runtime.setModel(chosen);
      } else {
        // Offline: remember it so the next connect applies it.
        final chat = _chat;
        if (chat != null) {
          final updated = chat.copyWith(
            modelId: chosen,
            updatedAt: DateTime.now(),
          );
          await ref.read(appDatabaseProvider).upsertChat(updated);
          ref.read(agentDockServiceProvider).schedulePushChat(updated.id);
        }
      }
      if (!mounted) return;
      final confirmed = runtime?.currentModelId ?? chosen;
      setState(() => _chat = _chat?.copyWith(modelId: confirmed));
    } catch (e) {
      SafeLog.d('setModel failed', e);
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text(_friendlySetModelError(e))));
      }
    }
  }

  /// Shorten nested JSON-RPC dumps for the switch-model snackbar.
  static String _friendlySetModelError(Object e) {
    final text = e.toString();
    if (e is AcpModelSwitchUnsupported ||
        text.contains('AcpModelSwitchUnsupported') ||
        (text.contains('set_config_option') &&
            text.contains('set_model') &&
            text.toLowerCase().contains('method not found'))) {
      return 'Could not switch model: this agent needs a restart to change '
          'models. Reconnect and try again, or update claude-agent-acp on the host.';
    }
    if (isTransientBridgeError(e)) {
      return 'Could not switch model: host agent paused (FIFO). '
          'Wait for reconnect, then try the model picker again.';
    }
    final compact = text
        .replaceFirst(RegExp(r'^Exception:\s*'), '')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
    if (compact.length > 160) {
      return 'Could not switch model: ${compact.substring(0, 157)}…';
    }
    return 'Could not switch model: $compact';
  }

  /// One-line connect failure for the compact banner (full text on tap).
  static String _compactConnectError(
    Object error, {
    required AgentProvider provider,
  }) => compactConnectError(error, provider: provider);

  Future<void> _showFullConnectError(String full) async {
    if (!mounted) return;
    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Connection error'),
        content: SingleChildScrollView(child: SelectableText(full)),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('OK'),
          ),
        ],
      ),
    );
  }

  /// Start (or join) this chat's bring-up.
  ///
  /// The handshake itself runs in [ChatConnectCoordinator], outside the widget
  /// tree, so switching chats/agents or backgrounding the app no longer
  /// cancels a connect the user just asked for. This method only does the
  /// parts that need the screen: the credential check and adopting a runtime
  /// that is already live.
  Future<void> _ensureAcp() async {
    final repo = _repo;
    final host = _host;
    final chat = _chat;
    if (chat == null || repo == null || host == null) return;

    final canAuth = await ref
        .read(secureStoreProvider)
        .canAuthenticateToHost(host.id);
    if (!canAuth) {
      if (mounted) {
        setState(() {
          _error =
              'No SSH credentials for this host. Add a password on the host, '
              'or an SSH key in Settings.';
          _showSdkInstallGuide = false;
        });
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text(
              'Add a host password or an SSH key in Settings first.',
            ),
          ),
        );
      }
      return;
    }

    final existing = ref.read(activeAcpSessionsProvider.notifier).get(chat.id);
    if (existing != null && !existing.closed) {
      existing.sessionFactory = _buildSessionFactory(
        chatId: chat.id,
        cwd: repo.remotePath,
      );
      _bindRuntime(existing);
      // Re-open of an already-attached chat: clear sticky "working" from a
      // previous dead turn, then ask ADSM whether anything is still live.
      unawaited(existing.resyncBusyFromHost());
      if (existing.permissionPolicy != _permission) {
        try {
          await existing.applyPermissionPolicy(_permission);
        } catch (e) {
          SafeLog.d('applyPermissionPolicy on existing session failed', e);
        }
      }
      if (existing.mode != _mode) {
        try {
          await existing.setMode(_mode);
        } catch (e) {
          SafeLog.d('setMode on existing session failed', e);
        }
      }
      return;
    }

    // Consumed here so a background retry does not re-mint another session.
    final forceFresh = _forceFreshSession;
    if (forceFresh) _forceFreshSession = false;

    await ref
        .read(chatConnectCoordinatorProvider.notifier)
        .ensure(
          chat: chat,
          repo: repo,
          host: host,
          mode: _mode,
          permission: _permission,
          forceFreshSession: forceFresh,
        );
  }

  /// Mirror coordinator progress onto the screen's notifiers.
  ///
  /// Status/spinner go through [_connectingN]/[_connectStatusN] so streaming
  /// progress never setStates the transcript; only the banner fields do.
  void _applyConnectProgress(ConnectProgress? progress) {
    if (progress == null) return;
    _connecting = progress.connecting;
    _connectStatus = progress.status;
    final changed =
        progress.error != _error ||
        progress.showSdkInstallGuide != _showSdkInstallGuide ||
        progress.resumedInPlace != _resumedInPlace;
    if (changed && mounted) {
      setState(() {
        _error = progress.error;
        _showSdkInstallGuide = progress.showSdkInstallGuide;
        _resumedInPlace = progress.resumedInPlace;
      });
    }
    if (progress.phase == ConnectPhase.connected) {
      unawaited(_adoptConnectedSession());
    }
  }

  /// Bind the runtime a coordinator connect just attached, and deliver
  /// anything typed while it was still coming up.
  Future<void> _adoptConnectedSession() async {
    final runtime = ref
        .read(activeAcpSessionsProvider.notifier)
        .get(widget.chatId);
    if (runtime != null && _runtime != runtime) _bindRuntime(runtime);
    final refreshed = await ref
        .read(appDatabaseProvider)
        .getChat(widget.chatId);
    if (!mounted) return;
    if (refreshed != null) setState(() => _chat = refreshed);
    unawaited(_flushDeferredSend());
  }

  @override
  Future<bool> requestLogin(AgentProvider provider, Host host) async {
    if (!mounted) return false;
    // Pick the sheet before awaiting so `context` is never used across the
    // async gap.
    final sheet = switch (provider) {
      AgentProvider.claude => ClaudeLoginSheet.show(context, host: host),
      AgentProvider.codex => CodexLoginSheet.show(context, host: host),
      AgentProvider.cursor => Future<bool?>.value(false),
    };
    return await sheet == true;
  }

  /// Tear down everything on this device for the chat — the in-flight
  /// connect, the runtime, and the shared SSH bridge to the host — then
  /// connect again from scratch. The worker keeps running on the host, so
  /// this is safe to hit whenever "Connecting…" never settles.
  Future<void> _forceReconnect() async {
    final chat = _chat;
    final host = _host;
    if (chat == null || host == null) return;

    // Abandon a wedged connect instead of joining it; [cancel] bumps the
    // coordinator's epoch so the old run tears itself down.
    _cancelConnect();
    _runtime?.lastError = null;
    _runtime?.deliveryError = null;
    try {
      await ref.read(activeAcpSessionsProvider.notifier).close(chat.id);
    } catch (e) {
      SafeLog.d('force reconnect: closing runtime failed', e);
    }
    await ref.read(adsmBridgePoolProvider).drop(host.id);
    if (!mounted) return;
    _syncComposerRuntime(null);
    setState(() {
      _dropRuntime();
      _error = null;
      _showSdkInstallGuide = false;
    });
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text('Reconnecting to ${host.displayLabel}…')),
    );
    await _ensureAcp();
  }

  void _cancelConnect() {
    ref
        .read(chatConnectCoordinatorProvider.notifier)
        .cancel(widget.chatId, host: _host);
    _connecting = false;
    _connectStatus = null;
  }

  Future<void> _showConnectionControls({
    required bool connecting,
    required bool connected,
  }) async {
    final host = _host;
    final chat = _chat;
    if (host == null || chat == null || !mounted) return;

    final action = await showModalBottomSheet<String>(
      context: context,
      showDragHandle: true,
      builder: (ctx) {
        final status = _connectStatus;
        return SafeArea(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              ListTile(
                title: Text(
                  connecting
                      ? (status ?? 'Connecting…')
                      : connected
                      ? 'Agent connected'
                      : 'Agent disconnected',
                ),
                subtitle: Text(host.displayLabel),
              ),
              if (connecting)
                ListTile(
                  leading: Icon(
                    Icons.stop_circle_outlined,
                    color: Theme.of(ctx).colorScheme.error,
                  ),
                  title: const Text('Cancel connecting'),
                  onTap: () => Navigator.pop(ctx, 'cancel'),
                ),
              if (!connected && !connecting)
                ListTile(
                  leading: const Icon(Icons.link),
                  title: const Text('Connect'),
                  onTap: () => Navigator.pop(ctx, 'connect'),
                ),
              if (connected)
                ListTile(
                  leading: const Icon(Icons.link_off),
                  title: const Text('Disconnect this chat'),
                  onTap: () => Navigator.pop(ctx, 'disconnect'),
                ),
              ListTile(
                leading: const Icon(Icons.restart_alt),
                title: const Text('Force reconnect'),
                subtitle: const Text(
                  'Drops the SSH bridge and attaches again — the agent '
                  'keeps running on the host',
                ),
                onTap: () => Navigator.pop(ctx, 'force_reconnect'),
              ),
              ListTile(
                leading: const Icon(Icons.refresh),
                title: const Text('Start a new session'),
                subtitle: const Text(
                  'Fresh ACP session so newly added MCP tools attach',
                ),
                onTap: () => Navigator.pop(ctx, 'new_session'),
              ),
              ListTile(
                leading: Icon(
                  Icons.power_settings_new,
                  color: Theme.of(ctx).colorScheme.error,
                ),
                title: const Text('Turn off ADSM'),
                subtitle: const Text('Stops the daemon on this host'),
                onTap: () => Navigator.pop(ctx, 'stop_adsm'),
              ),
            ],
          ),
        );
      },
    );
    if (!mounted || action == null) return;

    switch (action) {
      case 'cancel':
        _cancelConnect();
      case 'connect':
        unawaited(_ensureAcp());
      case 'force_reconnect':
        unawaited(_forceReconnect());
      case 'disconnect':
        _cancelConnect();
        await ref.read(activeAcpSessionsProvider.notifier).close(chat.id);
        if (mounted) {
          _syncComposerRuntime(null);
          setState(() {
            _dropRuntime();
            _error = null;
          });
        }
      case 'new_session':
        unawaited(_startFreshSession());
      case 'stop_adsm':
        final ok = await showDialog<bool>(
          context: context,
          builder: (ctx) => AlertDialog(
            title: const Text('Turn off ADSM?'),
            content: Text(
              'Stops the ADSM daemon on ${host.displayLabel}. '
              'Open chats disconnect until you reconnect.',
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(ctx, false),
                child: const Text('Cancel'),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(ctx, true),
                child: const Text('Turn off'),
              ),
            ],
          ),
        );
        if (ok != true || !mounted) return;
        _cancelConnect();
        try {
          await ref.read(activeAcpSessionsProvider.notifier).close(chat.id);
          await ref.read(sshServiceProvider).stopAdsm(host);
          if (mounted) {
            _syncComposerRuntime(null);
            setState(() {
              _dropRuntime();
              _error = null;
            });
            ScaffoldMessenger.of(
              context,
            ).showSnackBar(const SnackBar(content: Text('ADSM turned off')));
          }
        } catch (e) {
          SafeLog.d('stop ADSM from connecting sheet failed', e);
          if (mounted) {
            ScaffoldMessenger.of(
              context,
            ).showSnackBar(SnackBar(content: Text('Could not stop ADSM: $e')));
          }
        }
    }
  }

  void _scheduleAuthReauthPrompt(String errorText) {
    if (_authReauthPrompted || _authReauthInFlight) return;
    if (!isAgentAuthFailureText(errorText)) return;
    _authReauthPrompted = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      unawaited(_promptAuthReauth());
    });
  }

  Future<void> _promptAuthReauth({bool fromUser = false}) async {
    if (!mounted || _authReauthInFlight) return;
    final chat = _chat;
    final host = _host;
    if (chat == null || host == null) return;
    if (fromUser) _authReauthPrompted = true;

    _authReauthInFlight = true;
    try {
      if (chat.provider == AgentProvider.claude) {
        final ok = await ClaudeLoginSheet.show(context, host: host);
        if (!mounted) return;
        if (ok == true) {
          await _reconnectAfterReauth();
        }
        return;
      }
      if (chat.provider == AgentProvider.codex) {
        final ok = await CodexLoginSheet.show(context, host: host);
        if (!mounted) return;
        if (ok == true) {
          await _reconnectAfterReauth();
        }
        return;
      }

      final goConnect = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('Cursor authentication required'),
          content: const Text(
            'The agent reported an auth failure. Save a Cursor API key in '
            'Settings, or run `agent login` on this host from Hosts → Terminal.',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('Dismiss'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('Open Settings'),
            ),
          ],
        ),
      );
      if (!mounted) return;
      if (goConnect == true) context.go('/settings');
    } finally {
      _authReauthInFlight = false;
    }
  }

  Future<void> _reconnectAfterReauth() async {
    final chat = _chat;
    if (chat == null) return;
    setState(() {
      _error = null;
      _showSdkInstallGuide = false;
      _authReauthPrompted = false;
    });
    _runtime?.lastError = null;
    _runtime?.deliveryError = null;
    await ref.read(activeAcpSessionsProvider.notifier).close(chat.id);
    if (!mounted) return;
    _syncComposerRuntime(null);
    setState(_dropRuntime);
    await _ensureAcp();
  }

  /// Kill the live ACP peer and open `session/new` with current MCPs.
  ///
  /// Resume/load keeps the old tool set — newly deployed MCP servers only
  /// bind when the agent mints a fresh session.
  Future<void> _startFreshSession() async {
    final chat = _chat;
    final host = _host;
    if (chat == null || host == null) return;

    _cancelConnect();
    setState(() {
      _error = null;
      _showSdkInstallGuide = false;
      _forceFreshSession = true;
    });
    _runtime?.lastError = null;
    _runtime?.deliveryError = null;

    try {
      final cleared = chat.copyWith(
        clearAcpSessionId: true,
        updatedAt: DateTime.now(),
      );
      await ref.read(appDatabaseProvider).upsertChat(cleared);
      ref.read(agentDockServiceProvider).schedulePushChat(cleared.id);
      if (mounted) setState(() => _chat = cleared);
      await ref.read(activeAcpSessionsProvider.notifier).close(chat.id);
      if (!mounted) return;
      _syncComposerRuntime(null);
      setState(_dropRuntime);
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Starting a new session so MCP tools can attach…'),
          ),
        );
      }
      await _ensureAcp();
    } catch (e) {
      SafeLog.d('start fresh session failed', e);
      if (mounted) {
        setState(() => _forceFreshSession = false);
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Could not start a new session: $e')),
        );
      }
    }
  }

  /// A closure that can open a transport for this chat at any later time.
  ///
  /// Delegates to [buildSessionFactory], which captures services instead of
  /// `ref` because the runtime keeps reconnecting in the background after
  /// this screen is disposed.
  Future<AgentSession> Function() _buildSessionFactory({
    required String chatId,
    required String cwd,
  }) {
    // Consume once — background reconnects must resume the new session id.
    final forceNew = _forceFreshSession;
    if (forceNew) _forceFreshSession = false;
    return buildSessionFactory(
      ssh: ref.read(sshServiceProvider),
      secureStore: ref.read(secureStoreProvider),
      db: ref.read(appDatabaseProvider),
      sessions: ref.read(activeAcpSessionsProvider.notifier),
      bridgePool: ref.read(adsmBridgePoolProvider),
      chatId: chatId,
      cwd: cwd,
      host: _host!,
      provider: _chat?.provider ?? AgentProvider.cursor,
      fallbackMode: _mode,
      fallbackPermission: _permission,
      forceFreshSession: forceNew,
      onProgress: (message) {
        // Never setState the chat for SSH progress — only the toolbar listens.
        if (!mounted || !_connecting) return;
        _connectStatus = message;
      },
    );
  }

  Future<void> _flushDeferredSend() async {
    final text = _deferredSendText;
    if (text == null) return;
    final images = List<ChatImageRef>.from(_deferredSendImages);
    final runtime = ref
        .read(activeAcpSessionsProvider.notifier)
        .get(widget.chatId);
    if (runtime == null || runtime.closed) {
      // Connect failed — put the draft back.
      if (!mounted) return;
      _composer.text = text;
      setState(() {
        _deferredSendText = null;
        _deferredSendImages = const [];
        _pendingImages
          ..clear()
          ..addAll(images);
      });
      return;
    }
    _deferredSendText = null;
    _deferredSendImages = const [];
    _bindRuntime(runtime, jumpToLatest: true);
    try {
      await runtime.enqueueOrPrompt(text, images: images);
      _jumpToLatest();
    } catch (e) {
      SafeLog.d('deferred send failed', e);
      if (!mounted) return;
      _composer.text = text;
      setState(() {
        _pendingImages
          ..clear()
          ..addAll(images);
      });
    }
  }

  Future<void> _setMode(AgentSessionMode mode) async {
    setState(() => _mode = mode);
    final runtime =
        _runtime ??
        ref.read(activeAcpSessionsProvider.notifier).get(widget.chatId);
    if (runtime == null) return;
    try {
      await runtime.setMode(mode);
    } catch (e) {
      SafeLog.d('setMode failed', e);
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text('Could not set mode: $e')));
      }
    }
  }

  /// The live session's model when connected, otherwise the stored preference.
  AgentModel? get _selectedModel {
    final id = _runtime?.currentModelId ?? _chat?.modelId;
    if (id == null || id.isEmpty) return null;
    for (final model in _runtime?.availableModels ?? const <AgentModel>[]) {
      if (model.modelId == id) return model;
    }
    // Not connected yet, so derive what we can from the id itself.
    return AgentModel.parse(id);
  }

  Future<void> _pickMode() async {
    final chosen = await showModalBottomSheet<AgentSessionMode>(
      context: context,
      showDragHandle: true,
      builder: (context) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            for (final m in AgentSessionMode.values)
              ListTile(
                leading: Icon(
                  m == _mode
                      ? Icons.radio_button_checked
                      : Icons.radio_button_unchecked,
                  color: m == _mode
                      ? Theme.of(context).colorScheme.primary
                      : null,
                ),
                title: Text(m.label),
                subtitle: Text(
                  m.subtitleFor(_chat?.provider ?? AgentProvider.cursor),
                ),
                onTap: () => Navigator.pop(context, m),
              ),
          ],
        ),
      ),
    );
    if (chosen != null && chosen != _mode) await _setMode(chosen);
  }

  void _setPermission(PermissionPolicy policy) {
    setState(() => _permission = policy);
    final runtime =
        _runtime ??
        ref.read(activeAcpSessionsProvider.notifier).get(widget.chatId);
    if (runtime == null) return;
    // Keep reconnect factory current even before apply finishes.
    final repo = _repo;
    if (repo != null) {
      runtime.sessionFactory = _buildSessionFactory(
        chatId: widget.chatId,
        cwd: repo.remotePath,
      );
    }
    unawaited(() async {
      try {
        await runtime.applyPermissionPolicy(policy);
      } catch (e) {
        if (!mounted) return;
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Could not switch permission: $e')),
        );
      }
      if (mounted) setState(() => _permission = runtime.permissionPolicy);
    }());
  }

  /// Branch this conversation into a second agent and open it. The agent here
  /// keeps running — the fork inherits the history and goes its own way.
  Future<void> _forkChat() async {
    final chat = _chat;
    final repo = _repo;
    final host = _host;
    if (chat == null || repo == null || host == null || _forking) return;

    setState(() => _forking = true);
    final messenger = ScaffoldMessenger.of(context);
    try {
      final fork = await ref
          .read(chatForkServiceProvider)
          .fork(host: host, repo: repo, source: chat);
      // Rebuilds the agents list wherever it is mounted.
      ref.read(agentsCatalogEpochProvider.notifier).state++;
      if (!mounted) return;
      messenger.showSnackBar(
        SnackBar(content: Text('Forked into "${fork.title}"')),
      );
      if (useDesktopShell(context)) {
        context.go('/agents/chat/${fork.id}');
      } else {
        await context.push('/agents/chat/${fork.id}');
      }
    } catch (e) {
      SafeLog.d('fork chat failed', e);
      if (!mounted) return;
      messenger.showSnackBar(SnackBar(content: Text('Could not fork — $e')));
    } finally {
      if (mounted) setState(() => _forking = false);
    }
  }

  /// Say Archon's reply out loud, when the user asked for one.
  ///
  /// Only on a finished turn: speaking a reply while it is still streaming
  /// would start mid-sentence and be overtaken by the rest of it.
  Future<void> _speakArchonReply(ChatSessionRuntime runtime) async {
    if (!(_chat?.isArchon ?? false)) return;
    if (_archonVoiceMode == ArchonVoiceMode.text) return;
    final text = runtime.entries.reversed
        .map((e) => e.message)
        .whereType<ChatMessage>()
        .where((m) => m.role == MessageRole.assistant)
        .map((m) => m.content.trim())
        .firstWhere((c) => c.isNotEmpty, orElse: () => '');
    if (text.isEmpty) return;
    try {
      await ref.read(archonVoiceProvider).speak(text);
    } catch (e) {
      // A reply that could not be spoken is still on screen; saying so in a
      // snackbar would interrupt reading it.
      SafeLog.d('speaking archon reply failed', e);
    }
  }

  Future<void> _pickImages() async {
    if (_chat == null || _pickingImages) return;
    final room = ChatImageCodec.maxImagesPerPrompt - _pendingImages.length;
    if (room <= 0) {
      _showImageLimitSnack();
      return;
    }
    setState(() => _pickingImages = true);
    try {
      final result = await FilePicker.pickFiles(
        type: FileType.image,
        allowMultiple: true,
        withData: false,
      );
      if (result == null || result.files.isEmpty || !mounted) return;
      final added = <ChatImageRef>[];
      for (final f in result.files.take(room)) {
        final path = f.path;
        if (path == null) continue;
        try {
          added.add(
            await ChatImageCodec.storePickedFile(
              chatId: _chat!.id,
              sourcePath: path,
              fileName: f.name,
            ),
          );
        } catch (e) {
          SafeLog.d('store image failed', e);
          if (mounted) {
            ScaffoldMessenger.of(
              context,
            ).showSnackBar(SnackBar(content: Text('$e')));
          }
        }
      }
      if (!mounted || added.isEmpty) return;
      setState(() => _pendingImages.addAll(added));
    } catch (e) {
      SafeLog.d('pick images failed', e);
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text('Could not pick images: $e')));
      }
    } finally {
      if (mounted) setState(() => _pickingImages = false);
    }
  }

  void _showImageLimitSnack() {
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          'You can attach up to ${ChatImageCodec.maxImagesPerPrompt} images.',
        ),
      ),
    );
  }

  /// Attach pasted / keyboard-inserted images as pending composer images.
  Future<void> _attachPastedImages(List<PastedImage> images) async {
    if (_chat == null || images.isEmpty) return;
    final room = ChatImageCodec.maxImagesPerPrompt - _pendingImages.length;
    if (room <= 0) {
      _showImageLimitSnack();
      return;
    }
    final added = <ChatImageRef>[];
    for (final img in images.take(room)) {
      try {
        added.add(
          await ChatImageCodec.storeBytes(
            chatId: _chat!.id,
            bytes: img.bytes,
            fileName: img.name,
          ),
        );
      } catch (e) {
        SafeLog.d('store pasted image failed', e);
        if (mounted) {
          ScaffoldMessenger.of(
            context,
          ).showSnackBar(SnackBar(content: Text('$e')));
        }
      }
    }
    if (!mounted || added.isEmpty) return;
    setState(() => _pendingImages.addAll(added));
    if (images.length > room) _showImageLimitSnack();
  }

  /// Cmd/Ctrl+V and "Paste image": attach clipboard images when there are
  /// any, otherwise paste text as usual (unless [imagesOnly]).
  Future<void> _pasteIntoComposer({bool imagesOnly = false}) async {
    final images = await readClipboardImages(
      max: ChatImageCodec.maxImagesPerPrompt,
    );
    if (!mounted) return;
    if (images.isNotEmpty) {
      await _attachPastedImages(images);
      return;
    }
    if (imagesOnly) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('No image on the clipboard')),
      );
      return;
    }
    final text = (await Clipboard.getData(Clipboard.kTextPlain))?.text;
    if (!mounted || text == null || text.isEmpty) return;
    final value = _composer.value;
    final sel = value.selection.isValid
        ? value.selection
        : TextSelection.collapsed(offset: value.text.length);
    _composer.value = TextEditingValue(
      text: value.text.replaceRange(sel.start, sel.end, text),
      selection: TextSelection.collapsed(offset: sel.start + text.length),
    );
  }

  void _onKeyboardInsertedContent(KeyboardInsertedContent content) {
    final bytes = content.data;
    if (bytes == null || bytes.isEmpty) return;
    unawaited(
      _attachPastedImages([
        (bytes: bytes, name: 'inserted.${extForImageMime(content.mimeType)}'),
      ]),
    );
  }

  Widget _composerContextMenu(
    BuildContext context,
    EditableTextState editableTextState,
  ) {
    return AdaptiveTextSelectionToolbar.buttonItems(
      anchors: editableTextState.contextMenuAnchors,
      buttonItems: [
        ...editableTextState.contextMenuButtonItems,
        ContextMenuButtonItem(
          label: 'Paste image',
          onPressed: () {
            ContextMenuController.removeAny();
            unawaited(_pasteIntoComposer(imagesOnly: true));
          },
        ),
      ],
    );
  }

  void _removePendingImage(int index) {
    if (index < 0 || index >= _pendingImages.length) return;
    setState(() => _pendingImages.removeAt(index));
  }

  /// Expand a tools group: pull full payloads, then drop them again on collapse.
  Future<List<ToolCallState>> _resolveToolGroupDetails(
    List<ToolCallState> summaries,
    List<String?> messageIds,
  ) async {
    final ids = [for (final t in summaries) t.toolCallId];
    final runtime = ref
        .read(activeAcpSessionsProvider.notifier)
        .get(widget.chatId);
    if (runtime != null) {
      return runtime.resolveToolDetails(
        toolCallIds: ids,
        messageIds: messageIds,
      );
    }

    final byId = <String, ToolCallState>{
      for (final t in summaries) t.toolCallId: t,
    };
    final mids = [
      for (final id in messageIds)
        if (id != null && id.isNotEmpty) id,
    ];
    if (mids.isNotEmpty) {
      try {
        final rows = await ref.read(appDatabaseProvider).getMessagesByIds(mids);
        for (final row in rows) {
          if (row.role != MessageRole.tool) continue;
          final tool = ToolCallState.tryParseContent(row.content);
          if (tool == null) continue;
          byId[tool.toolCallId] = tool;
        }
      } catch (e) {
        SafeLog.d('offline tool detail load failed', e);
      }
    }
    return [
      for (final id in ids)
        if (byId[id] != null) byId[id]!,
    ];
  }

  Future<void> _send() async {
    final text = _composer.text.trim();
    if (text.startsWith('/')) {
      await _handleSlashCommand(text);
      return;
    }
    final images = List<ChatImageRef>.from(_pendingImages);
    if ((text.isEmpty && images.isEmpty) || _chat == null) return;
    if (!_chat!.provider.isAvailable) return;

    // Composer stays usable while a turn runs — messages go on the outbound
    // queue. Never hold the send button across SSH/ADSM bring-up.
    _composer.clear();
    _syncComposerDraft('');
    setState(() {
      _pendingImages.clear();
      _showSlashMenu = false;
    });

    final live = ref.read(activeAcpSessionsProvider.notifier).get(_chat!.id);
    if (live != null && !live.closed) {
      setState(() => _sending = true);
      try {
        _bindRuntime(live, jumpToLatest: true);
        await live.enqueueOrPrompt(text, images: images);
        _jumpToLatest();
      } catch (e) {
        SafeLog.d('send failed', e);
        if (mounted) {
          _composer.text = text;
          setState(() {
            _pendingImages
              ..clear()
              ..addAll(images);
            _showSdkInstallGuide = false;
            if (!isTransientBridgeError(e)) {
              _error = 'Send failed: $e';
            }
          });
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Text(
                isTransientBridgeError(e)
                    ? 'Connection blip — reconnecting and will retry send…'
                    : 'Send failed: $e',
              ),
            ),
          );
        }
      } finally {
        if (mounted) setState(() => _sending = false);
      }
      return;
    }

    // Not connected yet — park the message and keep the UI free while SSH
    // finishes in the background (same fire-and-forget path as open-chat).
    setState(() {
      _deferredSendText = text;
      _deferredSendImages = images;
    });
    unawaited(_ensureAcp());
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Queued — will send when the host connects'),
          duration: Duration(seconds: 2),
        ),
      );
    }
  }

  Future<void> _handleSlashCommand(String raw) async {
    final trimmed = raw.trim();
    final space = trimmed.indexOf(' ');
    final cmd = (space < 0 ? trimmed : trimmed.substring(0, space))
        .toLowerCase()
        .replaceFirst('/', '');
    final arg = space < 0 ? '' : trimmed.substring(space + 1).trim();

    _composer.clear();
    setState(() => _showSlashMenu = false);

    if (cmd == 'compress' || cmd.startsWith('comp')) {
      await _runCompress();
      return;
    }
    if (cmd == 'schedule' || cmd.startsWith('sched')) {
      final q = <String, String>{
        'chatId': widget.chatId,
        if (arg.isNotEmpty) 'prompt': arg,
        'useCtx': '1',
      };
      final uri = Uri(path: '/archon/schedule/new', queryParameters: q);
      if (mounted) context.push(uri.toString());
      return;
    }

    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('Unknown command /$cmd — try /compress or /schedule'),
        ),
      );
    }
  }

  Future<void> _runCompress() async {
    if (_chat == null || _compressing) return;
    setState(() => _compressing = true);
    try {
      await _ensureAcp();
      final runtime = ref
          .read(activeAcpSessionsProvider.notifier)
          .get(_chat!.id);
      if (runtime == null || runtime.closed) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(
              content: Text('Connect the agent before /compress.'),
            ),
          );
        }
        return;
      }
      _bindRuntime(runtime, jumpToLatest: true);
      const compressPrompt =
          'Summarize this conversation for a future agent that will continue '
          'the work. Include goals, decisions, open tasks, key file paths, '
          'and constraints. Be concise but complete. Reply with only the summary.';
      await runtime.prompt(compressPrompt);
      String? summary;
      for (var i = runtime.entries.length - 1; i >= 0; i--) {
        final m = runtime.entries[i].message;
        if (m != null && m.role == MessageRole.assistant) {
          summary = m.content.trim();
          break;
        }
      }
      if (summary == null || summary.isEmpty) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text('Compress produced no summary.')),
          );
        }
        return;
      }
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString('compressed_ctx_${widget.chatId}', summary);
      if (mounted) {
        final preview = summary.length > 100
            ? '${summary.substring(0, 100)}…'
            : summary;
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Compressed context saved: $preview')),
        );
      }
    } catch (e) {
      SafeLog.d('compress failed', e);
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text('Compress failed: $e')));
      }
    } finally {
      if (mounted) setState(() => _compressing = false);
    }
  }

  void _pickSlashCommand(String cmd) {
    if (cmd == 'compress') {
      _composer.text = '/compress';
      unawaited(_handleSlashCommand('/compress'));
      return;
    }
    if (cmd == 'schedule') {
      _composer.text = '/schedule ';
      _composer.selection = const TextSelection.collapsed(offset: 10);
      setState(() {
        _composerHasText = true;
        _showSlashMenu = false;
      });
    }
  }

  Widget _buildSlashMenu(ThemeData theme) {
    final filter = _composer.text
        .trimLeft()
        .replaceFirst('/', '')
        .toLowerCase();
    final matches = _slashCommands
        .where((c) => filter.isEmpty || c.cmd.startsWith(filter))
        .toList();
    if (matches.isEmpty) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.only(bottom: 6),
      child: Material(
        elevation: 2,
        borderRadius: BorderRadius.circular(8),
        color: theme.colorScheme.surfaceContainerHighest,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            for (final c in matches)
              ListTile(
                dense: true,
                leading: Icon(
                  c.cmd == 'compress' ? Icons.compress : Icons.schedule,
                  size: 20,
                ),
                title: Text('/${c.cmd}'),
                subtitle: Text(c.hint),
                onTap: () => _pickSlashCommand(c.cmd),
              ),
          ],
        ),
      ),
    );
  }

  Future<void> _forceRun({String? messageId}) async {
    final runtime =
        _runtime ??
        ref.read(activeAcpSessionsProvider.notifier).get(widget.chatId);
    if (runtime == null) return;
    try {
      await runtime.forceRun(messageId: messageId);
      _jumpToLatest();
    } catch (e) {
      SafeLog.d('force-run failed', e);
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text('Force run failed: $e')));
      }
    }
  }

  Future<void> _renameChat() async {
    final chat = _chat;
    if (chat == null) return;
    final controller = TextEditingController(text: chat.title);
    final next = await showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Rename agent'),
        content: TextField(
          controller: controller,
          autofocus: true,
          decoration: const InputDecoration(labelText: 'Name'),
          onSubmitted: (v) => Navigator.pop(context, v.trim()),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, controller.text.trim()),
            child: const Text('Save'),
          ),
        ],
      ),
    );
    if (next == null || next.isEmpty || next == chat.title || !mounted) return;
    final now = DateTime.now();
    final updated = chat.copyWith(
      title: next,
      titleUpdatedAt: now,
      updatedAt: now,
    );
    await ref.read(appDatabaseProvider).upsertChat(updated);
    ref.read(agentDockServiceProvider).pushChatNow(chat.id);
    final runtime = ref.read(activeAcpSessionsProvider.notifier).get(chat.id);
    if (runtime != null) runtime.chatMeta = updated;
    ref.read(chatActivityTickProvider.notifier).state++;
    if (mounted) setState(() => _chat = updated);
  }

  @override
  void dispose() {
    // Keep remote ACP alive — only detach UI listener.
    if (_runtimeListener != null && _runtime != null) {
      _runtime!.removeListener(_runtimeListener!);
    }
    // Hand back the login-sheet delegate without disturbing an in-flight
    // connect; the coordinator keeps going without a screen.
    ref
        .read(chatConnectCoordinatorProvider.notifier)
        .detachUi(widget.chatId, this);
    // Providers must not change mid-frame (unmount runs inside finalizeTree),
    // so clear focus once this frame is done; the guard keeps a chat that
    // took focus in the meantime untouched.
    final focus = _focusedChatId;
    final chatId = widget.chatId;
    Future<void>(() {
      if (focus.state == chatId) focus.state = null;
    });
    _markReadTimer?.cancel();
    _runtimeUiCoalesce?.cancel();
    _chromeUiEpoch.dispose();
    _transcriptUiEpoch.dispose();
    _composerUiEpoch.dispose();
    _transcriptN.dispose();
    _transcriptCtl.dispose();
    _composerRuntimeN.dispose();
    _connectingN.dispose();
    _connectStatusN.dispose();
    _voiceTick?.cancel();
    _voicePulse.dispose();
    _composer.removeListener(_onComposerChanged);
    _syncComposerDraft();
    if (_recordingVoice) {
      unawaited(_speech.cancel());
    }
    _composer.dispose();
    super.dispose();
  }

  Future<void> _startVoiceHold() async {
    if (_sending ||
        _recordingVoice ||
        _voiceStarting ||
        !_chat!.provider.isAvailable) {
      return;
    }
    // New recording abandons any in-flight transcription.
    if (_transcribingVoice) {
      _transcribeEpoch++;
      setState(() => _transcribingVoice = false);
    }
    // Armed before the first await, not after `speech.start()`: a quick tap
    // released during the permission probe used to leave no record of the
    // release at all, so the recorder came up to a finger that was already
    // gone and latched on with no Stop button anywhere.
    _voiceStarting = true;
    _voiceReleasePending = false;
    _voiceCancelPending = false;
    try {
      final speech = ref.read(gcpSpeechServiceProvider);
      final available = await speech.isAvailable();
      if (!mounted) return;
      if (!available) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text(
              'Speech recognition unavailable — enable mic + speech permissions.',
            ),
          ),
        );
        return;
      }
      // Released (or dragged to cancel) while we were asking — don't open the
      // mic at all.
      if (_voiceCancelPending || _voiceReleasePending) {
        _voiceCancelPending = false;
        _voiceReleasePending = false;
        return;
      }
      await speech.start();
      if (!mounted) {
        await speech.cancel();
        return;
      }
      if (_voiceCancelPending) {
        await speech.cancel();
        _voiceCancelPending = false;
        _voiceReleasePending = false;
        return;
      }
      HapticFeedback.mediumImpact();
      _voiceTick?.cancel();
      setState(() {
        _recordingVoice = true;
        _voiceLocked = false;
        _voiceCancelArmed = false;
        _voiceLockArmed = false;
        _voiceDragDx = 0;
        _voiceDragDy = 0;
        _voiceStartedAt = DateTime.now();
        _voiceElapsedSec = 0;
      });
      unawaited(_voicePulse.repeat(reverse: true));
      _voiceTick = Timer.periodic(const Duration(seconds: 1), (_) {
        if (!mounted || _voiceStartedAt == null) return;
        setState(() {
          _voiceElapsedSec = DateTime.now()
              .difference(_voiceStartedAt!)
              .inSeconds;
        });
      });
      if (_voiceReleasePending) {
        _voiceReleasePending = false;
        await _onVoicePointerUp();
      }
    } catch (e) {
      SafeLog.d('voice start failed', e);
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              'Mic failed: ${GcpSpeechService.userFacingMessage(e)}',
            ),
          ),
        );
      }
    } finally {
      _voiceStarting = false;
    }
  }

  void _onVoiceDragUpdate(Offset delta) {
    if (!_recordingVoice || _voiceLocked) return;
    setState(() {
      _voiceDragDx = (_voiceDragDx + delta.dx).clamp(-160.0, 24.0);
      _voiceDragDy = (_voiceDragDy + delta.dy).clamp(-120.0, 24.0);
      final cancel = _voiceDragDx <= _voiceCancelThreshold;
      final lock = !cancel && _voiceDragDy <= _voiceLockThreshold;
      if (cancel != _voiceCancelArmed) {
        HapticFeedback.selectionClick();
      } else if (lock != _voiceLockArmed) {
        HapticFeedback.selectionClick();
      }
      _voiceCancelArmed = cancel;
      _voiceLockArmed = lock;
    });
  }

  Future<void> _onVoicePointerUp() async {
    final action = voiceReleaseAction(
      starting: _voiceStarting,
      recording: _recordingVoice,
      cancelArmed: _voiceCancelArmed,
      lockArmed: _voiceLockArmed,
      locked: _voiceLocked,
    );
    switch (action) {
      case VoiceRelease.ignore:
        return;
      case VoiceRelease.deferCancel:
        _voiceReleasePending = true;
        _voiceCancelPending = true;
        return;
      case VoiceRelease.deferRelease:
        _voiceReleasePending = true;
        return;
      case VoiceRelease.cancel:
        await _cancelVoiceRecord();
        return;
      case VoiceRelease.lock:
        if (!_voiceLocked) {
          HapticFeedback.lightImpact();
          setState(() {
            _voiceLocked = true;
            _voiceLockArmed = false;
            _voiceCancelArmed = false;
            _voiceDragDx = 0;
            _voiceDragDy = 0;
          });
        }
        return;
      case VoiceRelease.finish:
        await _finishVoiceRecord();
        return;
    }
  }

  Future<void> _cancelVoiceRecord() async {
    if (!_recordingVoice) return;
    final speech = ref.read(gcpSpeechServiceProvider);
    _voiceTick?.cancel();
    _voicePulse.stop();
    _voicePulse.value = 0;
    setState(() {
      _recordingVoice = false;
      _voiceLocked = false;
      _voiceCancelArmed = false;
      _voiceLockArmed = false;
      _voiceDragDx = 0;
      _voiceDragDy = 0;
      _voiceStartedAt = null;
      _voiceElapsedSec = 0;
    });
    HapticFeedback.heavyImpact();
    try {
      await speech.cancel();
    } catch (e) {
      SafeLog.d('voice cancel failed', e);
    }
  }

  Future<void> _finishVoiceRecord() async {
    if (!_recordingVoice || _transcribingVoice) return;
    final speech = ref.read(gcpSpeechServiceProvider);
    _voiceTick?.cancel();
    _voicePulse.stop();
    _voicePulse.value = 0;
    final epoch = ++_transcribeEpoch;
    final baseline = _composer.text;
    setState(() {
      _recordingVoice = false;
      _voiceLocked = false;
      _voiceCancelArmed = false;
      _voiceLockArmed = false;
      _voiceDragDx = 0;
      _voiceDragDy = 0;
      _voiceStartedAt = null;
      _transcribingVoice = true;
    });
    HapticFeedback.lightImpact();
    try {
      final text = await speech.stopAndTranscribe().timeout(
        const Duration(seconds: 2),
        onTimeout: () => throw TimeoutException('Speech-to-text timed out'),
      );
      if (!mounted || epoch != _transcribeEpoch) return;
      // User typed while we waited — their text wins; drop the transcript.
      if (_composer.text != baseline) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Kept your typed text (skipped late transcript).'),
            duration: Duration(seconds: 2),
          ),
        );
        return;
      }
      if (text.isEmpty) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('No speech detected — try again.')),
        );
      } else {
        _composer.text = baseline.trim().isEmpty
            ? text
            : '${baseline.trim()} $text';
        _composer.selection = TextSelection.collapsed(
          offset: _composer.text.length,
        );
      }
    } on TimeoutException {
      SafeLog.d('voice transcribe timed out (>3s)');
      if (mounted && epoch == _transcribeEpoch) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text(
              'Transcription took too long — type your message instead.',
            ),
          ),
        );
      }
    } catch (e) {
      SafeLog.d('voice transcribe failed', e);
      if (mounted && epoch == _transcribeEpoch) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(GcpSpeechService.userFacingMessage(e))),
        );
      }
    } finally {
      if (mounted && epoch == _transcribeEpoch) {
        setState(() {
          _transcribingVoice = false;
          _voiceElapsedSec = 0;
        });
      }
    }
  }

  String _fmtVoiceElapsed(int sec) {
    final m = sec ~/ 60;
    final s = sec % 60;
    return '${m.toString().padLeft(1, '0')}:${s.toString().padLeft(2, '0')}';
  }

  Widget _buildVoiceHintBar(ThemeData theme) {
    if (_transcribingVoice) {
      return Padding(
        padding: const EdgeInsets.only(bottom: 8),
        child: Row(
          children: [
            SizedBox(
              width: 14,
              height: 14,
              child: CircularProgressIndicator(
                strokeWidth: 2,
                color: theme.colorScheme.primary,
              ),
            ),
            const SizedBox(width: 8),
            Text(
              'Finishing speech…',
              style: theme.textTheme.labelMedium?.copyWith(
                fontWeight: FontWeight.w600,
              ),
            ),
          ],
        ),
      );
    }
    if (!_recordingVoice) return const SizedBox.shrink();

    final cancel = _voiceCancelArmed;
    final locked = _voiceLocked;
    final lockHint = _voiceLockArmed && !locked;
    final label = cancel
        ? 'Release to cancel'
        : locked
        ? 'Locked — tap stop when done'
        : lockHint
        ? 'Release to lock'
        : 'Slide left to cancel · up to lock';

    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              AnimatedBuilder(
                animation: _voicePulse,
                builder: (context, child) {
                  final t = _voicePulse.value;
                  return Container(
                    width: 10,
                    height: 10,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      color: (cancel ? theme.colorScheme.error : Colors.red)
                          .withValues(alpha: 0.45 + 0.55 * t),
                      boxShadow: [
                        BoxShadow(
                          color: Colors.red.withValues(alpha: 0.25 + 0.35 * t),
                          blurRadius: 6 + 8 * t,
                          spreadRadius: 1 + 2 * t,
                        ),
                      ],
                    ),
                  );
                },
              ),
              const SizedBox(width: 8),
              Text(
                _fmtVoiceElapsed(_voiceElapsedSec),
                style: theme.textTheme.labelLarge?.copyWith(
                  fontFeatures: const [FontFeature.tabularFigures()],
                  fontWeight: FontWeight.w700,
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Text(
                  label,
                  style: theme.textTheme.labelMedium?.copyWith(
                    color: cancel
                        ? theme.colorScheme.error
                        : theme.colorScheme.onSurfaceVariant,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              if (!locked && !cancel)
                Opacity(
                  opacity: (_voiceDragDx / _voiceCancelThreshold).clamp(
                    0.0,
                    1.0,
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(
                        Icons.chevron_left,
                        size: 18,
                        color: theme.colorScheme.error,
                      ),
                      Text(
                        'Cancel',
                        style: theme.textTheme.labelSmall?.copyWith(
                          color: theme.colorScheme.error,
                        ),
                      ),
                    ],
                  ),
                ),
              if (lockHint || locked)
                Padding(
                  padding: const EdgeInsets.only(left: 8),
                  child: Icon(
                    Icons.lock,
                    size: 16,
                    color: theme.colorScheme.primary,
                  ),
                ),
            ],
          ),
          _liveWordsPreview(theme),
        ],
      ),
    );
  }

  /// The words recognised so far, under the recording row while the mic is
  /// held. Without this nothing showed until release, so a long dictation
  /// was a leap of faith — and a misheard opening went unnoticed until the
  /// whole thing landed in the composer.
  Widget _liveWordsPreview(ThemeData theme) {
    return ValueListenableBuilder<String>(
      valueListenable: _speech.liveWords,
      builder: (context, words, _) {
        final tail = GcpSpeechService.tailForPreview(words);
        if (tail.isEmpty) return const SizedBox.shrink();
        return Padding(
          padding: const EdgeInsets.only(top: 6, left: 18),
          child: Text(
            tail,
            maxLines: 3,
            overflow: TextOverflow.ellipsis,
            style: theme.textTheme.bodyMedium?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
            ),
          ),
        );
      },
    );
  }

  /// Desktop: Enter sends, Shift+Enter inserts a newline.
  /// Cmd/Ctrl+V on any hardware keyboard; Enter-to-send on desktop only.
  KeyEventResult _composerKey(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent) return KeyEventResult.ignored;
    if (event.logicalKey == LogicalKeyboardKey.keyV) {
      final keyboard = HardwareKeyboard.instance;
      final apple = Platform.isMacOS || Platform.isIOS;
      final primary = apple
          ? keyboard.isMetaPressed
          : keyboard.isControlPressed;
      final other = apple ? keyboard.isControlPressed : keyboard.isMetaPressed;
      if (primary &&
          !other &&
          !keyboard.isShiftPressed &&
          !keyboard.isAltPressed) {
        unawaited(_pasteIntoComposer());
        return KeyEventResult.handled;
      }
      return KeyEventResult.ignored;
    }
    if (!useDesktopShell()) return KeyEventResult.ignored;
    if (event.logicalKey != LogicalKeyboardKey.enter &&
        event.logicalKey != LogicalKeyboardKey.numpadEnter) {
      return KeyEventResult.ignored;
    }
    // Let IME finish composition.
    if (_composer.value.isComposingRangeValid) {
      return KeyEventResult.ignored;
    }
    final pressed = HardwareKeyboard.instance.logicalKeysPressed;
    final shift =
        pressed.contains(LogicalKeyboardKey.shiftLeft) ||
        pressed.contains(LogicalKeyboardKey.shiftRight);
    if (shift) return KeyEventResult.ignored;
    if (!_sending && !_compressing) {
      unawaited(_send());
    }
    return KeyEventResult.handled;
  }

  Widget _buildComposerField({
    required ThemeData theme,
    required bool streaming,
    required bool connected,
    int queuedCount = 0,
  }) {
    const fieldRadius = 26.0;
    final fill = theme.colorScheme.surfaceContainerHighest.withValues(
      alpha: 0.55,
    );
    final outline = theme.colorScheme.outlineVariant;

    final hint = () {
      if (_connecting) return 'Connecting agent…';
      if (queuedCount > 0) {
        return queuedCount == 1
            ? '1 follow-up waiting — Force run is above…'
            : '$queuedCount follow-ups waiting — Force run is above…';
      }
      if (streaming) {
        return 'Agent is busy — send to queue a follow-up…';
      }
      if (connected) return 'Message ${_chat!.provider.label} agent…';
      return 'Message agent…';
    }();

    // Row-inside-pill (not a Stack overlay) so mic/send stay inside the
    // rounded chrome on desktop density — the old bottomRight Stack let the
    // send circle hang past the curve.
    return DecoratedBox(
      decoration: BoxDecoration(
        color: fill,
        borderRadius: BorderRadius.circular(fieldRadius),
        border: Border.all(color: outline),
      ),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(4, 4, 4, 4),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.end,
          children: [
            Expanded(
              child: Focus(
                onKeyEvent: _composerKey,
                child: TextField(
                  controller: _composer,
                  contextMenuBuilder: _composerContextMenu,
                  contentInsertionConfiguration: ContentInsertionConfiguration(
                    allowedMimeTypes: kInsertableImageMimeTypes,
                    onContentInserted: _onKeyboardInsertedContent,
                  ),
                  minLines: 1,
                  maxLines: 5,
                  textInputAction: useDesktopShell()
                      ? TextInputAction.newline
                      : TextInputAction.send,
                  enabled: _chat!.provider.isAvailable,
                  decoration: InputDecoration(
                    hintText: hint,
                    filled: false,
                    isDense: true,
                    contentPadding: const EdgeInsets.fromLTRB(12, 10, 8, 10),
                    border: InputBorder.none,
                    enabledBorder: InputBorder.none,
                    focusedBorder: InputBorder.none,
                    disabledBorder: InputBorder.none,
                  ),
                  onSubmitted: useDesktopShell()
                      ? null
                      : (_) {
                          if (!_sending && !_compressing) {
                            unawaited(_send());
                          }
                        },
                ),
              ),
            ),
            _buildInlineMicButton(theme: theme),
            const SizedBox(width: 2),
            _buildInlinePrimaryButton(theme: theme, streaming: streaming),
          ],
        ),
      ),
    );
  }

  /// Diameter of the composer's circular buttons (send / mic).
  ///
  /// 36 px is below every platform's minimum touch target, and these two sit
  /// side by side at the very bottom of a phone screen where the thumb is
  /// least accurate — a mis-hit sends instead of recording. Desktop keeps the
  /// compact circle: the pointer is exact and the composer row is short.
  double get _composerButtonSize => useDesktopShell(context) ? 36 : 44;

  /// Filled circle inside the composer: Send, Queue, or Stop.
  Widget _buildInlinePrimaryButton({
    required ThemeData theme,
    required bool streaming,
  }) {
    // Only block on an in-flight send/compress. [_connecting] used to freeze
    // the button as a spinner for the whole SSH/ADSM bring-up (often stuck on
    // a misleading "Claude ACP ready"), so users could type but never send.
    // [_send] still awaits [_ensureAcp] before delivering.
    final busy = _sending || _compressing;
    final hasPayload = _composerHasText || _pendingImages.isNotEmpty;
    final isStop = streaming && !hasPayload;
    final isQueue = streaming && hasPayload;
    final enabled =
        !busy && _chat!.provider.isAvailable && (streaming || hasPayload);

    final tooltip = isStop
        ? 'Stop'
        : isQueue
        ? 'Queue message'
        : 'Send';

    return Tooltip(
      message: tooltip,
      child: Material(
        color: enabled
            ? theme.colorScheme.onSurface
            : theme.colorScheme.onSurface.withValues(alpha: 0.35),
        shape: const CircleBorder(),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: !enabled
              ? null
              : () async {
                  if (isStop) {
                    final rt =
                        _runtime ??
                        ref
                            .read(activeAcpSessionsProvider.notifier)
                            .get(widget.chatId);
                    if (rt == null) return;
                    try {
                      await rt.unstick();
                    } catch (e) {
                      SafeLog.d('stop turn failed', e);
                    }
                    if (mounted) setState(() {});
                    return;
                  }
                  unawaited(_send());
                },
          child: SizedBox(
            width: _composerButtonSize,
            height: _composerButtonSize,
            child: Center(
              child: busy
                  ? SizedBox(
                      width: 16,
                      height: 16,
                      child: CircularProgressIndicator(
                        strokeWidth: 2,
                        color: theme.colorScheme.surface,
                      ),
                    )
                  : Icon(
                      isStop
                          ? Icons.stop_rounded
                          : isQueue
                          ? Icons.playlist_add
                          : Icons.arrow_upward_rounded,
                      size: isStop ? 20 : 22,
                      color: theme.colorScheme.surface,
                    ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildInlineMicButton({required ThemeData theme}) {
    final busy = _sending || _compressing;

    if (_voiceLocked && _recordingVoice) {
      return Tooltip(
        message: 'Stop & transcribe',
        child: Material(
          color: theme.colorScheme.primary,
          shape: const CircleBorder(),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            onTap: busy ? null : () => unawaited(_finishVoiceRecord()),
            child: SizedBox(
              width: _composerButtonSize,
              height: _composerButtonSize,
              child: Icon(
                Icons.stop_rounded,
                size: 20,
                color: theme.colorScheme.onPrimary,
              ),
            ),
          ),
        ),
      );
    }

    return Listener(
      behavior: HitTestBehavior.opaque,
      onPointerDown: busy || !_chat!.provider.isAvailable
          ? null
          : (_) => unawaited(_startVoiceHold()),
      // Release is always wired, never gated on [_recordingVoice]. Gating it
      // here meant a quick tap — up before the recorder finished starting —
      // had no handler to run, so recording latched on with no Stop button;
      // [_onVoicePointerUp] does the gating (and defers a release that lands
      // mid-startup).
      onPointerMove: (e) => _onVoiceDragUpdate(e.delta),
      onPointerUp: (_) => unawaited(_onVoicePointerUp()),
      onPointerCancel: (_) => unawaited(_onVoicePointerUp()),
      child: AnimatedBuilder(
        animation: _voicePulse,
        builder: (context, _) {
          final pulse = _recordingVoice ? _voicePulse.value : 0.0;
          final cancel = _voiceCancelArmed;
          final recording = _recordingVoice;

          return Transform.translate(
            offset: recording
                ? Offset(_voiceDragDx * 0.25, _voiceDragDy * 0.2)
                : Offset.zero,
            child: SizedBox(
              width: _composerButtonSize,
              height: _composerButtonSize,
              child: Stack(
                alignment: Alignment.center,
                clipBehavior: Clip.none,
                children: [
                  if (recording && !cancel)
                    Positioned(
                      top: -22,
                      child: Opacity(
                        opacity: (-_voiceDragDy / 56).clamp(0.0, 1.0),
                        child: Icon(
                          Icons.lock_outline,
                          size: 16,
                          color: theme.colorScheme.primary,
                        ),
                      ),
                    ),
                  Material(
                    color: cancel
                        ? theme.colorScheme.error
                        : recording
                        ? Color.lerp(
                            theme.colorScheme.error,
                            const Color(0xFFE53935),
                            pulse,
                          )!
                        : Colors.transparent,
                    shape: const CircleBorder(),
                    clipBehavior: Clip.antiAlias,
                    child: SizedBox(
                      width: _composerButtonSize,
                      height: _composerButtonSize,
                      child: Icon(
                        cancel ? Icons.delete_outline : Icons.mic_none_outlined,
                        size: 22,
                        color: cancel || recording
                            ? theme.colorScheme.onError
                            : theme.colorScheme.onSurfaceVariant,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          );
        },
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    // Only rebuild this chat when *this* runtime attaches/detaches — not when
    // unrelated chats reconnect and the session map is rewritten.
    final live = ref.watch(
      activeAcpSessionsProvider.select((m) => m[widget.chatId]),
    );
    if (live != null && live != _runtime) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _bindRuntime(live);
      });
    }

    if (_loading) {
      return const Scaffold(body: Center(child: CircularProgressIndicator()));
    }
    if (_chat == null) {
      return Scaffold(
        appBar: AppBar(),
        body: Center(child: Text(_error ?? 'Missing chat')),
      );
    }

    // Scaffold chrome rebuilds on [_transcriptUiEpoch] (content changes,
    // ≤3 Hz); status labels on [_chromeUiEpoch]. The transcript list is a
    // [TranscriptView] fed by [_transcriptN] and never rebuilt from here.
    final Widget shell = ListenableBuilder(
      listenable: _transcriptUiEpoch,
      child: _buildIsolatedComposer(),
      builder: (context, composerChild) {
        final theme = Theme.of(context);

        final runtime = _runtime;
        final adsmSession = runtime?.session is AdsmSession
            ? runtime!.session as AdsmSession
            : null;
        final queue = runtime?.outboundQueue ?? const <ChatMessage>[];
        // Composer no longer locks for the whole turn — only the live buffer
        // counts as "working" for the agent bubble.
        final streaming = runtime?.isWorking ?? false;

        final liveError = runtime?.lastError;
        final deliveryError = runtime?.deliveryError;
        final rawError = _error ?? liveError ?? deliveryError;
        final trimmedError = rawError?.trim();
        // Blank / whitespace-only errors still opened the red banner (ListTile +
        // SingleChildScrollView collapsed the title to 0px — empty red strip).
        final displayError = (trimmedError == null || trimmedError.isEmpty)
            ? null
            : trimmedError;
        final guide = () {
          final err = (displayError ?? '').toLowerCase();
          if (err.contains('tmux')) return kRemoteTmuxSetupGuide;
          if (err.contains('adsm')) return kRemoteAdsmSetupGuide;
          return switch (_chat!.provider) {
            AgentProvider.cursor => kRemoteCursorSetupGuide,
            AgentProvider.claude => kRemoteClaudeSetupGuide,
            AgentProvider.codex => kRemoteCodexSetupGuide,
          };
        }();
        final connected = runtime != null && !runtime.closed;
        final reconnecting = runtime?.reconnecting ?? false;

        return Scaffold(
          appBar: AppBar(
            automaticallyImplyLeading: !useDesktopShell(context),
            title: InkWell(
              onTap: _renameChat,
              borderRadius: BorderRadius.circular(8),
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 2),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Flexible(
                          child: Text(
                            _chat!.title,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                        const SizedBox(width: 4),
                        Icon(
                          Icons.edit_outlined,
                          size: 14,
                          color: theme.colorScheme.onSurfaceVariant,
                        ),
                      ],
                    ),
                    ListenableBuilder(
                      listenable: _chromeUiEpoch,
                      builder: (context, _) {
                        final statusLabel = _chromeStatusLabel(_runtime);
                        return Text(
                          '${_repo?.name ?? ''} · ${_chat!.provider.label}$statusLabel',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.bodySmall,
                        );
                      },
                    ),
                  ],
                ),
              ),
            ),
            actions: [
              if (_repo != null && _host != null)
                IconButton(
                  tooltip: 'Project files',
                  onPressed: () {
                    ProjectFilesScreen.open(
                      context,
                      host: _host!,
                      rootPath: _repo!.remotePath,
                      title: _repo!.name,
                    );
                  },
                  icon: const Icon(Icons.folder_open_outlined),
                ),
              if (_repo != null && _host != null)
                IconButton(
                  tooltip: 'Terminal in project',
                  onPressed: () {
                    final loc = Uri(
                      path: '/hosts/terminal/${_host!.id}',
                      queryParameters: {'cwd': _repo!.remotePath},
                    ).toString();
                    if (useDesktopShell(context)) {
                      context.go(loc);
                    } else {
                      context.push(loc);
                    }
                  },
                  icon: const Icon(Icons.terminal),
                ),
              // Archon's own controls: who it looks after, and how it speaks.
              if (_chat?.isArchon ?? false) ...[
                IconButton(
                  tooltip: 'What Archon did',
                  icon: const Icon(Icons.history),
                  onPressed: () => unawaited(ArchonActivityPanel.show(context)),
                ),
                IconButton(
                  tooltip: 'Auto-managed agents',
                  icon: const Icon(Icons.checklist_outlined),
                  onPressed: () => unawaited(ArchonManagedPanel.show(context)),
                ),
                IconButton(
                  tooltip: 'Archon settings',
                  icon: const Icon(Icons.settings_outlined),
                  onPressed: () => unawaited(ArchonSettingsSheet.show(context)),
                ),
              ],
              // Forking Archon would make a second manager; there is one.
              if (_repo != null &&
                  _host != null &&
                  _chat != null &&
                  !_chat!.isArchon)
                IconButton(
                  tooltip: 'Fork agent — new agent, same context',
                  onPressed: _forking ? null : () => unawaited(_forkChat()),
                  icon: _forking
                      ? const SizedBox(
                          width: 18,
                          height: 18,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Icon(Icons.call_split),
                ),
              ListenableBuilder(
                listenable: Listenable.merge([_connectingN, _connectStatusN]),
                builder: (context, _) {
                  final connecting = _connecting;
                  final connectStatus = _connectStatus;
                  return Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      if (connecting || reconnecting)
                        Padding(
                          padding: const EdgeInsets.only(right: 4),
                          child: Tooltip(
                            message:
                                connectStatus ??
                                'Reconnecting (${runtime?.reconnectAttempts ?? 0})…',
                            child: const SizedBox(
                              width: 18,
                              height: 18,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            ),
                          ),
                        ),
                      IconButton(
                        tooltip: connecting
                            ? (connectStatus ?? 'Connecting — tap for controls')
                            : reconnecting
                            ? 'Reconnecting — tap for controls'
                            : adsmSession != null
                            ? 'ADSM host status'
                            : connected
                            ? 'Agent live — keeps running on the host if you disconnect'
                            : 'Connect agent',
                        onPressed: () {
                          if (adsmSession != null) {
                            unawaited(
                              AdsmHealthSheet.show(
                                context,
                                session: adsmSession,
                                bridgeOpen: connected,
                                provider: _chat?.provider,
                                onReconnect: connected || connecting
                                    ? null
                                    : _ensureAcp,
                                onForceReconnect: () {
                                  unawaited(_forceReconnect());
                                },
                                onNewSession: () {
                                  unawaited(_startFreshSession());
                                },
                                onReauthed: () {
                                  unawaited(_reconnectAfterReauth());
                                },
                                onStopped: () {
                                  unawaited(() async {
                                    _cancelConnect();
                                    final chat = _chat;
                                    if (chat == null) return;
                                    await ref
                                        .read(
                                          activeAcpSessionsProvider.notifier,
                                        )
                                        .close(chat.id);
                                    if (mounted) {
                                      _syncComposerRuntime(null);
                                      setState(() {
                                        _dropRuntime();
                                        _error = null;
                                      });
                                    }
                                  }());
                                },
                              ),
                            );
                            return;
                          }
                          if (!connected && !connecting) {
                            unawaited(_ensureAcp());
                            return;
                          }
                          unawaited(
                            _showConnectionControls(
                              connecting: connecting || reconnecting,
                              connected: connected,
                            ),
                          );
                        },
                        icon: Icon(
                          connecting || reconnecting
                              ? Icons.power_settings_new
                              : connected
                              ? Icons.sensors
                              : Icons.link,
                        ),
                      ),
                    ],
                  );
                },
              ),
            ],
          ),
          body: Column(
            children: [
              Material(
                color: theme.colorScheme.surfaceContainerHighest.withValues(
                  alpha: 0.4,
                ),
                child: SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  padding: const EdgeInsets.fromLTRB(12, 8, 12, 8),
                  child: Row(
                    children: [
                      _ToolbarChip(
                        icon: Icons.tune,
                        label: _mode.label,
                        opensMenu: true,
                        onTap: _pickMode,
                      ),
                      const SizedBox(width: 8),
                      _ToolbarChip(
                        icon: Icons.auto_awesome_outlined,
                        label: _selectedModel?.name ?? 'Model',
                        detail: () {
                          final usage = TurnMetricsLabel.formatContextUsage(
                            runtime?.usageTokensUsed,
                            runtime?.usageContextSize,
                          );
                          if (usage != null) return usage;
                          final badges = _selectedModel?.badges.join(' · ');
                          return (badges != null && badges.isNotEmpty)
                              ? badges
                              : null;
                        }(),
                        opensMenu: true,
                        onTap: _pickModel,
                      ),
                      const SizedBox(width: 8),
                      _ToolbarChip(
                        icon: _permission == PermissionPolicy.allowAll
                            ? Icons.verified_user_outlined
                            : Icons.privacy_tip_outlined,
                        label: _permission.label,
                        selected: _permission == PermissionPolicy.allowAll,
                        onTap: () => _setPermission(
                          _permission == PermissionPolicy.allowAll
                              ? PermissionPolicy.ask
                              : PermissionPolicy.allowAll,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              ListenableBuilder(
                listenable: Listenable.merge([_connectingN, _connectStatusN]),
                builder: (context, _) {
                  if (_deferredSendText == null) return const SizedBox.shrink();
                  return Material(
                    color: theme.colorScheme.surfaceContainerHighest.withValues(
                      alpha: 0.7,
                    ),
                    child: Padding(
                      padding: const EdgeInsets.fromLTRB(12, 6, 8, 6),
                      child: Row(
                        children: [
                          Icon(
                            Icons.schedule,
                            size: 16,
                            color: theme.colorScheme.onSurfaceVariant,
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Text(
                              _connecting
                                  ? 'Message queued — ${_connectStatus ?? 'connecting…'}'
                                  : 'Message queued — waiting for host',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: theme.textTheme.bodySmall,
                            ),
                          ),
                          TextButton(
                            style: TextButton.styleFrom(
                              visualDensity: VisualDensity.compact,
                              padding: const EdgeInsets.symmetric(
                                horizontal: 8,
                              ),
                            ),
                            onPressed: () {
                              final text = _deferredSendText;
                              final images = List<ChatImageRef>.from(
                                _deferredSendImages,
                              );
                              setState(() {
                                _deferredSendText = null;
                                _deferredSendImages = const [];
                                if (text != null) _composer.text = text;
                                _pendingImages
                                  ..clear()
                                  ..addAll(images);
                              });
                            },
                            child: const Text('Edit'),
                          ),
                        ],
                      ),
                    ),
                  );
                },
              ),
              if (displayError != null &&
                  (_showSdkInstallGuide ||
                      displayError.toLowerCase().contains('tmux') ||
                      displayError.toLowerCase().contains('not installed')))
                ConstrainedBox(
                  constraints: BoxConstraints(
                    maxHeight: MediaQuery.sizeOf(context).height * 0.38,
                  ),
                  child: SingleChildScrollView(
                    child: AgentSetupErrorBanner(
                      message: displayError,
                      setupGuide: guide,
                      onDismiss: () => setState(() {
                        _error = null;
                        _showSdkInstallGuide = false;
                      }),
                    ),
                  ),
                )
              else if (displayError != null)
                Material(
                  color: theme.colorScheme.errorContainer.withValues(
                    alpha: 0.9,
                  ),
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(8, 2, 0, 2),
                    child: Row(
                      children: [
                        Icon(
                          Icons.error_outline,
                          size: 18,
                          color: theme.colorScheme.onErrorContainer,
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: InkWell(
                            onTap: () =>
                                unawaited(_showFullConnectError(displayError)),
                            child: Text(
                              _compactConnectError(
                                displayError,
                                provider:
                                    _chat?.provider ?? AgentProvider.cursor,
                              ),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: theme.textTheme.bodySmall?.copyWith(
                                color: theme.colorScheme.onErrorContainer,
                                fontWeight: FontWeight.w500,
                              ),
                            ),
                          ),
                        ),
                        if (!connected)
                          TextButton(
                            style: TextButton.styleFrom(
                              visualDensity: VisualDensity.compact,
                              padding: const EdgeInsets.symmetric(
                                horizontal: 8,
                              ),
                            ),
                            onPressed: _connecting
                                ? null
                                : () {
                                    setState(() {
                                      _error = null;
                                      _showSdkInstallGuide = false;
                                    });
                                    runtime?.lastError = null;
                                    runtime?.deliveryError = null;
                                    unawaited(() async {
                                      await runtime?.resyncBusyFromHost();
                                      await _ensureAcp();
                                    }());
                                  },
                            child: const Text('Retry'),
                          ),
                        IconButton(
                          tooltip: 'Connection controls',
                          visualDensity: VisualDensity.compact,
                          icon: Icon(
                            Icons.power_settings_new,
                            size: 20,
                            color: theme.colorScheme.onErrorContainer,
                          ),
                          onPressed: () {
                            if (adsmSession != null) {
                              unawaited(
                                AdsmHealthSheet.show(
                                  context,
                                  session: adsmSession,
                                  bridgeOpen: connected,
                                  provider: _chat?.provider,
                                  onReconnect: connected || _connecting
                                      ? null
                                      : _ensureAcp,
                                  onNewSession: () {
                                    unawaited(_startFreshSession());
                                  },
                                  onReauthed: () {
                                    unawaited(_reconnectAfterReauth());
                                  },
                                  onStopped: () {
                                    unawaited(() async {
                                      _cancelConnect();
                                      final chat = _chat;
                                      if (chat == null) return;
                                      await ref
                                          .read(
                                            activeAcpSessionsProvider.notifier,
                                          )
                                          .close(chat.id);
                                      if (mounted) {
                                        _syncComposerRuntime(null);
                                        setState(() {
                                          _dropRuntime();
                                          _error = null;
                                        });
                                      }
                                    }());
                                  },
                                ),
                              );
                            } else {
                              unawaited(
                                _showConnectionControls(
                                  connecting: _connecting || reconnecting,
                                  connected: connected,
                                ),
                              );
                            }
                          },
                        ),
                        if (isAgentAuthFailureText(displayError))
                          TextButton(
                            style: TextButton.styleFrom(
                              visualDensity: VisualDensity.compact,
                              padding: const EdgeInsets.symmetric(
                                horizontal: 8,
                              ),
                            ),
                            onPressed: (_connecting || _authReauthInFlight)
                                ? null
                                : () => unawaited(
                                    _promptAuthReauth(fromUser: true),
                                  ),
                            child: const Text('Reauth'),
                          ),
                        IconButton(
                          tooltip: 'Dismiss',
                          visualDensity: VisualDensity.compact,
                          icon: Icon(
                            Icons.close,
                            size: 18,
                            color: theme.colorScheme.onErrorContainer,
                          ),
                          onPressed: () {
                            setState(() {
                              _error = null;
                              _showSdkInstallGuide = false;
                            });
                            runtime?.lastError = null;
                            runtime?.deliveryError = null;
                          },
                        ),
                      ],
                    ),
                  ),
                ),
              Expanded(
                child: TranscriptView(
                  snapshot: _transcriptN,
                  controller: _transcriptCtl,
                  resolveToolDetails: _resolveToolGroupDetails,
                  onLoadOlder: _loadOlderHistoryChunk,
                  onJumpToLatest: () => _runtime?.pinDisplayToLiveChunk(),
                  // Activity strip overlays the list so turn status cannot
                  // resize the scroll viewport; its height is reserved below
                  // so the newest line never hides behind it.
                  overlayHeight: AgentActivityStrip.heightFor(context),
                  overlay: ListenableBuilder(
                    listenable: _chromeUiEpoch,
                    builder: (context, _) {
                      final rt = _runtime;
                      if (rt == null || !rt.isWorking) {
                        return const SizedBox.shrink();
                      }
                      return AgentActivityStrip(
                        label: _buildStreamingActivityLabel(theme, rt),
                      );
                    },
                  ),
                ),
              ),
              if (queue.isNotEmpty)
                OutboundQueueBar(
                  queue: queue,
                  busy: streaming,
                  onForceRun: (id) => unawaited(_forceRun(messageId: id)),
                  onForceRunNext: () => unawaited(_forceRun()),
                  onRemove: (id) => unawaited(
                    runtime?.removeFromQueue(id) ?? Future<void>.value(),
                  ),
                ),
              if (runtime?.pendingPermission != null)
                PermissionPromptBar(
                  request: runtime!.pendingPermission!,
                  onSelect: (optionId) {
                    runtime.resolvePermission(
                      runtime.pendingPermission!.requestId,
                      optionId,
                    );
                  },
                ),
              composerChild!,
            ],
          ),
        );
      },
    );

    // Paths the agent mentions resolve against this chat's project, so they can
    // be viewed or downloaded straight from the transcript.
    final mentionHost = _host;
    final mentionRoot = _repo?.remotePath;
    final droppable = ImageDropRegion(
      max: ChatImageCodec.maxImagesPerPrompt,
      onImages: _attachPastedImages,
      child: shell,
    );
    if (mentionHost == null || mentionRoot == null) return droppable;
    return FileMentionScope(
      host: mentionHost,
      rootPath: mentionRoot,
      child: droppable,
    );
  }

  Widget _buildStreamingActivityLabel(ThemeData theme, ChatSessionRuntime rt) {
    final explore = rt.turnExploreStats;
    final style = theme.textTheme.bodyMedium?.copyWith(
      color: theme.colorScheme.onSurfaceVariant,
      fontWeight: FontWeight.w500,
      fontFeatures: const [FontFeature.tabularFigures()],
    );
    final active = rt.activeToolSummaries;
    final polling = [
      for (final t in active)
        if (t.isPollingWait) t,
    ];
    final act = rt.activityLabel;
    if (polling.isNotEmpty) {
      final label = '${polling.first.displayTitle} · Polling';
      final text = label.endsWith('…') || label.endsWith('...')
          ? label
          : '$label…';
      return Text(
        text,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: style,
      );
    }
    if (explore.isNotEmpty) {
      return ExploreStatsLabel(
        files: explore.fileCount,
        searches: explore.searchCount,
        style: style,
        showEllipsis: true,
      );
    }
    final String label;
    if (rt.sendingToHost) {
      label = act?.isNotEmpty == true ? act! : 'Sending to host…';
    } else if (act != null && act.isNotEmpty) {
      label = act;
    } else if (active.length == 1) {
      label = active.first.displayTitle;
    } else if (active.length > 1) {
      final agents = active.where((t) => t.isSubagent).length;
      label = agents == active.length
          ? '$agents subagents working'
          : 'Working · ${active.length} tools';
    } else {
      label = 'Thinking';
    }
    final text = label.endsWith('…') || label.endsWith('...')
        ? label
        : '$label…';
    return Text(
      text,
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: style,
    );
  }

  Widget _buildIsolatedComposer() {
    return ValueListenableBuilder<
      ({bool streaming, bool connected, int queuedCount})
    >(
      valueListenable: _composerRuntimeN,
      builder: (context, runtimeState, _) {
        return ValueListenableBuilder<int>(
          valueListenable: _composerUiEpoch,
          builder: (context, _, __) {
            final theme = Theme.of(context);
            return RepaintBoundary(
              child: SafeArea(
                top: false,
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(12, 0, 12, 12),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      if (_recordingVoice || _transcribingVoice)
                        _buildVoiceHintBar(theme),
                      if (_pendingImages.isNotEmpty)
                        Padding(
                          padding: const EdgeInsets.only(bottom: 8),
                          child: SizedBox(
                            height: 72,
                            child: ListView.separated(
                              scrollDirection: Axis.horizontal,
                              itemCount: _pendingImages.length,
                              separatorBuilder: (_, _) =>
                                  const SizedBox(width: 8),
                              itemBuilder: (context, i) {
                                final img = _pendingImages[i];
                                final path = img.absolutePath;
                                return Stack(
                                  clipBehavior: Clip.none,
                                  children: [
                                    ClipRRect(
                                      borderRadius: BorderRadius.circular(10),
                                      child: path == null
                                          ? Container(
                                              width: 72,
                                              height: 72,
                                              color: theme
                                                  .colorScheme
                                                  .surfaceContainerHighest,
                                              child: const Icon(Icons.image),
                                            )
                                          : Image(
                                              image: thumbnailImage(
                                                File(path),
                                                logicalSize: 72,
                                                devicePixelRatio:
                                                    MediaQuery.devicePixelRatioOf(
                                                      context,
                                                    ),
                                              ),
                                              width: 72,
                                              height: 72,
                                              fit: BoxFit.cover,
                                            ),
                                    ),
                                    Positioned(
                                      top: -6,
                                      right: -6,
                                      child: IconButton.filledTonal(
                                        visualDensity: VisualDensity.compact,
                                        padding: EdgeInsets.zero,
                                        constraints: const BoxConstraints(
                                          minWidth: 28,
                                          minHeight: 28,
                                        ),
                                        onPressed: () => _removePendingImage(i),
                                        icon: const Icon(Icons.close, size: 14),
                                      ),
                                    ),
                                  ],
                                );
                              },
                            ),
                          ),
                        ),
                      Row(
                        crossAxisAlignment: CrossAxisAlignment.center,
                        children: [
                          IconButton(
                            tooltip: 'Attach image',
                            visualDensity: VisualDensity.compact,
                            padding: EdgeInsets.zero,
                            constraints: const BoxConstraints(
                              minWidth: 40,
                              minHeight: 36,
                            ),
                            onPressed:
                                _pickingImages || !_chat!.provider.isAvailable
                                ? null
                                : () => unawaited(_pickImages()),
                            icon: _pickingImages
                                ? const SizedBox(
                                    width: 18,
                                    height: 18,
                                    child: CircularProgressIndicator(
                                      strokeWidth: 2,
                                    ),
                                  )
                                : const Icon(
                                    Icons.add_photo_alternate_outlined,
                                  ),
                          ),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              children: [
                                if (_showSlashMenu) _buildSlashMenu(theme),
                                // Archon is the one chat you can hold a
                                // conversation with out loud.
                                if (_chat?.isArchon ?? false)
                                  ArchonVoiceBar(
                                    voice: ref.read(archonVoiceProvider),
                                    onTranscribed: (text) {
                                      _composer.text = text;
                                      unawaited(_send());
                                    },
                                    onModeChanged: (mode) =>
                                        _archonVoiceMode = mode,
                                    readMic: ref
                                        .read(secureStoreProvider)
                                        .readArchonMicDevice,
                                    saveMic: ref
                                        .read(secureStoreProvider)
                                        .saveArchonMicDevice,
                                  ),
                                _buildComposerField(
                                  theme: theme,
                                  streaming: runtimeState.streaming,
                                  connected: runtimeState.connected,
                                  queuedCount: runtimeState.queuedCount,
                                ),
                              ],
                            ),
                          ),
                        ],
                      ),
                      _buildComposerModelHint(theme),
                    ],
                  ),
                ),
              ),
            );
          },
        );
      },
    );
  }

  /// Model + context footer under the composer.
  ///
  /// Full width and strictly one line: model names arrive from the agent's own
  /// catalog and run long ("Default (recommended)"), so a narrow two-line box
  /// used to break them mid-word and clip the second line. The model name
  /// gives up space first; the context reading stays whole.
  Widget _buildComposerModelHint(ThemeData theme) {
    final model = _selectedModel;
    final label =
        model?.summary ??
        (_chat?.modelId != null && _chat!.modelId!.isNotEmpty
            ? AgentModel.parse(_chat!.modelId!).summary
            : null);
    if (label == null || label.isEmpty) {
      return const SizedBox.shrink();
    }
    final usage = TurnMetricsLabel.formatContextUsage(
      _runtime?.usageTokensUsed,
      _runtime?.usageContextSize,
    );
    return ComposerModelFooter(label: label, usage: usage, onTap: _pickModel);
  }
}

/// Pending outbound prompts while the agent is still on a turn.
///
/// Only the first [_inlineLimit] are listed. This bar sat in the body
/// `Column` with no height bound, so ~8 queued follow-ups plus the keyboard
/// squeezed the transcript to 0 px and overflowed the column — the user lost
/// the conversation to the list of things they had asked about it.
@visibleForTesting
class OutboundQueueBar extends StatelessWidget {
  const OutboundQueueBar({
    super.key,
    required this.queue,
    required this.busy,
    required this.onForceRun,
    required this.onForceRunNext,
    required this.onRemove,
  });

  final List<ChatMessage> queue;
  final bool busy;
  final void Function(String id) onForceRun;
  final VoidCallback onForceRunNext;
  final void Function(String id) onRemove;

  /// Rows shown in the bar itself; the rest live behind "+N more".
  static const int _inlineLimit = 2;

  Future<void> _showAll(BuildContext context) async {
    await showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      builder: (ctx) {
        final theme = Theme.of(ctx);
        return SafeArea(
          child: ConstrainedBox(
            constraints: BoxConstraints(
              maxHeight: MediaQuery.sizeOf(ctx).height * 0.7,
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(20, 0, 20, 8),
                  child: Text(
                    '${queue.length} queued ${queue.length == 1 ? 'message' : 'messages'}',
                    style: theme.textTheme.titleSmall?.copyWith(
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
                Flexible(
                  child: ListView.builder(
                    shrinkWrap: true,
                    itemCount: queue.length,
                    itemBuilder: (context, i) {
                      final m = queue[i];
                      return ListTile(
                        title: Text(
                          m.content,
                          maxLines: 4,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.bodySmall,
                        ),
                        trailing: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            TextButton(
                              onPressed: () {
                                Navigator.pop(ctx);
                                onForceRun(m.id);
                              },
                              child: const Text('Run'),
                            ),
                            IconButton(
                              tooltip: 'Remove from queue',
                              onPressed: () {
                                Navigator.pop(ctx);
                                onRemove(m.id);
                              },
                              icon: const Icon(Icons.close, size: 18),
                            ),
                          ],
                        ),
                      );
                    },
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final shown = queue.length <= _inlineLimit
        ? queue
        : queue.sublist(0, _inlineLimit);
    final hidden = queue.length - shown.length;
    return Material(
      color: theme.colorScheme.surfaceContainerHighest.withValues(alpha: 0.55),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 8, 12, 8),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            Row(
              children: [
                Icon(
                  Icons.schedule,
                  size: 14,
                  color: theme.colorScheme.primary,
                ),
                const SizedBox(width: 6),
                Flexible(
                  child: Text(
                    busy
                        ? 'Queued · agent is working'
                        : 'Queued${queue.length > 1 ? ' · ${queue.length}' : ''}',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.labelMedium?.copyWith(
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
                const Spacer(),
                TextButton(
                  onPressed: onForceRunNext,
                  child: const Text('Force run'),
                ),
              ],
            ),
            const SizedBox(height: 4),
            for (final m in shown)
              Padding(
                padding: const EdgeInsets.only(bottom: 4),
                child: Row(
                  children: [
                    Expanded(
                      child: Text(
                        m.content,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.bodySmall,
                      ),
                    ),
                    TextButton(
                      onPressed: () => onForceRun(m.id),
                      child: const Text('Run'),
                    ),
                    IconButton(
                      tooltip: 'Remove from queue',
                      visualDensity: VisualDensity.compact,
                      onPressed: () => onRemove(m.id),
                      icon: const Icon(Icons.close, size: 16),
                    ),
                  ],
                ),
              ),
            if (hidden > 0)
              Align(
                alignment: Alignment.centerLeft,
                child: TextButton(
                  style: TextButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                    padding: const EdgeInsets.symmetric(horizontal: 8),
                  ),
                  onPressed: () => unawaited(_showAll(context)),
                  child: Text('+$hidden more'),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

/// Ask-mode approval strip — compact card above the composer.
///
/// "Always" is the most consequential button in the app: it widens this
/// agent's permissions for the rest of the session. This bar used to elide the
/// title *and* the command to one line each with nothing tappable but the
/// buttons, so the only way to find out what was being approved was to approve
/// it. Tapping the text expands it in place; long-press opens the whole
/// request (and the same buttons) in a sheet.
@visibleForTesting
class PermissionPromptBar extends StatefulWidget {
  const PermissionPromptBar({
    super.key,
    required this.request,
    required this.onSelect,
  });

  final PendingPermissionRequest request;
  final void Function(String optionId) onSelect;

  @override
  State<PermissionPromptBar> createState() => _PermissionPromptBarState();
}

class _PermissionPromptBarState extends State<PermissionPromptBar> {
  bool _expanded = false;

  @override
  void didUpdateWidget(covariant PermissionPromptBar oldWidget) {
    super.didUpdateWidget(oldWidget);
    // A different request is a different decision — never let the previous
    // one's expanded state make this one look already-read.
    if (oldWidget.request.requestId != widget.request.requestId) {
      _expanded = false;
    }
  }

  static String _shortLabel(PermissionOption o) {
    if (o.isAllowAlways) return 'Always';
    if (o.isReject) return 'Deny';
    if (o.isAllowOnce) return 'Allow';
    final n = o.name.trim();
    final lower = n.toLowerCase();
    if (lower.startsWith('allow once')) return 'Allow';
    if (lower.startsWith('allow always')) return 'Always';
    if (lower.startsWith('reject') || lower.startsWith('deny')) return 'Deny';
    return n.length > 14 ? '${n.substring(0, 13)}…' : n;
  }

  /// Allow → Always → Deny, so the primary action sits first.
  static List<PermissionOption> _sortedOptions(
    PendingPermissionRequest request,
  ) {
    final options = request.options.isNotEmpty
        ? request.options
        : const [
            PermissionOption(
              optionId: 'allow-once',
              name: 'Allow once',
              kind: 'allow_once',
            ),
            PermissionOption(
              optionId: 'reject-once',
              name: 'Reject',
              kind: 'reject_once',
            ),
          ];
    return [...options]..sort((a, b) {
      int rank(PermissionOption o) {
        if (o.isAllowOnce) return 0;
        if (o.isAllowAlways) return 1;
        if (o.isReject) return 2;
        return 3;
      }

      return rank(a).compareTo(rank(b));
    });
  }

  /// The whole request, unelided, with the same choices.
  Future<void> _showDetails() async {
    final request = widget.request;
    final chosen = await showModalBottomSheet<String>(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      builder: (ctx) {
        final theme = Theme.of(ctx);
        final desc = request.description?.trim();
        return SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(20, 0, 20, 16),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Icon(
                      Icons.shield_outlined,
                      size: 18,
                      color: AppColors.accent,
                    ),
                    const SizedBox(width: 8),
                    Text(
                      'Permission request',
                      style: theme.textTheme.titleSmall?.copyWith(
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 12),
                Flexible(
                  child: SingleChildScrollView(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        SelectableText(
                          request.title.trim().isEmpty
                              ? 'Allow this action?'
                              : request.title.trim(),
                          style: theme.textTheme.bodyMedium?.copyWith(
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        if (desc != null && desc.isNotEmpty) ...[
                          const SizedBox(height: 10),
                          SelectableText(
                            desc,
                            style: theme.textTheme.bodySmall?.copyWith(
                              fontFamily: 'monospace',
                              color: theme.colorScheme.onSurfaceVariant,
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
                ),
                const SizedBox(height: 16),
                for (final o in _sortedOptions(request))
                  Padding(
                    padding: const EdgeInsets.only(bottom: 8),
                    child: SizedBox(
                      width: double.infinity,
                      child: FilledButton(
                        style: FilledButton.styleFrom(
                          minimumSize: const Size(0, 48),
                          backgroundColor: o.isReject
                              ? theme.colorScheme.surfaceContainerHighest
                              : o.isAllowAlways
                              ? AppColors.accent.withValues(alpha: 0.2)
                              : AppColors.accent,
                          foregroundColor: o.isReject
                              ? theme.colorScheme.onSurfaceVariant
                              : o.isAllowAlways
                              ? AppColors.accent
                              : AppColors.deep,
                        ),
                        onPressed: () => Navigator.pop(ctx, o.optionId),
                        child: Text(o.name.trim().isEmpty
                            ? _shortLabel(o)
                            : o.name.trim()),
                      ),
                    ),
                  ),
              ],
            ),
          ),
        );
      },
    );
    if (chosen != null) widget.onSelect(chosen);
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final desktop = useDesktopShell(context);
    final sorted = _sortedOptions(widget.request);

    final title = widget.request.title.trim();
    final desc = widget.request.description?.trim();
    final hasDesc = desc != null && desc.isNotEmpty;

    // 28 px with `shrinkWrap` put the most consequential button in the app
    // under every platform's minimum touch target. Phone gets 44; desktop,
    // where the pointer is precise, keeps the compact strip.
    final double minHeight = desktop ? 30 : 44;
    ButtonStyle filled(Color background, Color foreground, double hPad) =>
        FilledButton.styleFrom(
          visualDensity: desktop ? VisualDensity.compact : null,
          padding: EdgeInsets.symmetric(horizontal: hPad, vertical: 5),
          minimumSize: Size(0, minHeight),
          backgroundColor: background,
          foregroundColor: foreground,
          textStyle: theme.textTheme.labelMedium?.copyWith(
            fontWeight: FontWeight.w700,
          ),
        );
    final allowStyle = filled(AppColors.accent, AppColors.deep, 14);
    final alwaysStyle = filled(
      AppColors.accent.withValues(alpha: 0.2),
      AppColors.accent,
      12,
    );
    final denyStyle = TextButton.styleFrom(
      visualDensity: desktop ? VisualDensity.compact : null,
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
      minimumSize: Size(0, minHeight),
      foregroundColor: scheme.onSurfaceVariant,
      textStyle: theme.textTheme.labelMedium?.copyWith(
        fontWeight: FontWeight.w600,
      ),
    );

    Widget optionButton(PermissionOption o) {
      final label = _shortLabel(o);
      if (o.isAllowOnce) {
        return FilledButton(
          style: allowStyle,
          onPressed: () => widget.onSelect(o.optionId),
          child: Text(label),
        );
      }
      if (o.isAllowAlways) {
        return FilledButton(
          style: alwaysStyle,
          onPressed: () => widget.onSelect(o.optionId),
          child: Text(label),
        );
      }
      return TextButton(
        style: denyStyle,
        onPressed: () => widget.onSelect(o.optionId),
        child: Text(label),
      );
    }

    final text = InkWell(
      onTap: () => setState(() => _expanded = !_expanded),
      onLongPress: () => unawaited(_showDetails()),
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 4),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    title.isEmpty ? 'Allow this action?' : title,
                    maxLines: _expanded ? null : 1,
                    overflow: _expanded
                        ? TextOverflow.clip
                        : TextOverflow.ellipsis,
                    style: theme.textTheme.labelLarge?.copyWith(
                      color: scheme.onSurface,
                      fontWeight: FontWeight.w600,
                      height: 1.25,
                    ),
                  ),
                  // The command preview is the whole point of the prompt, so
                  // it stays on screen under the title rather than being the
                  // first thing dropped.
                  if (hasDesc)
                    Text(
                      desc,
                      maxLines: _expanded ? null : 2,
                      overflow: _expanded
                          ? TextOverflow.clip
                          : TextOverflow.ellipsis,
                      style: theme.textTheme.labelSmall?.copyWith(
                        color: scheme.onSurfaceVariant,
                        fontFamily: 'monospace',
                        height: 1.3,
                      ),
                    ),
                  if (!_expanded)
                    Text(
                      'Tap to read it all · long-press for details',
                      style: theme.textTheme.labelSmall?.copyWith(
                        color: scheme.onSurfaceVariant.withValues(alpha: 0.7),
                        fontSize: 10,
                      ),
                    ),
                ],
              ),
            ),
            Icon(
              _expanded
                  ? Icons.expand_less_rounded
                  : Icons.expand_more_rounded,
              size: 18,
              color: scheme.onSurfaceVariant,
            ),
          ],
        ),
      ),
    );

    return Material(
      color: scheme.surfaceContainerHigh,
      child: DecoratedBox(
        decoration: BoxDecoration(
          border: Border(
            top: BorderSide(color: AppColors.accent.withValues(alpha: 0.35)),
          ),
        ),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(10, 6, 10, 6),
          child: LayoutBuilder(
            builder: (context, constraints) {
              final header = Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Padding(
                    padding: const EdgeInsets.only(top: 6),
                    child: Icon(
                      Icons.shield_outlined,
                      size: 14,
                      color: AppColors.accent.withValues(alpha: 0.95),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(child: text),
                ],
              );
              final buttons = [
                for (var i = 0; i < sorted.length; i++) ...[
                  if (i > 0) const SizedBox(width: 6),
                  optionButton(sorted[i]),
                ],
              ];
              // Wide shells keep the one-line strip; a phone gets the buttons
              // on their own row so neither the text nor the targets shrink.
              if (constraints.maxWidth >= 520) {
                return Row(
                  crossAxisAlignment: CrossAxisAlignment.center,
                  children: [
                    Expanded(child: header),
                    const SizedBox(width: 8),
                    ...buttons,
                  ],
                );
              }
              return Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                mainAxisSize: MainAxisSize.min,
                children: [
                  header,
                  const SizedBox(height: 6),
                  Row(mainAxisAlignment: MainAxisAlignment.end, children: buttons),
                ],
              );
            },
          ),
        ),
      ),
    );
  }
}

/// Compact toolbar control. Sized for a phone: icon, short label, and an
/// optional detail line that is dropped when there is no room.
class _ToolbarChip extends StatelessWidget {
  const _ToolbarChip({
    required this.icon,
    required this.label,
    required this.onTap,
    this.detail,
    this.selected = false,
    this.opensMenu = false,
  });

  final IconData icon;
  final String label;
  final String? detail;
  final bool selected;
  final bool opensMenu;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final foreground = selected
        ? scheme.onSecondaryContainer
        : scheme.onSurface;

    return Material(
      color: selected ? scheme.secondaryContainer : scheme.surface,
      shape: StadiumBorder(side: BorderSide(color: scheme.outlineVariant)),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(12, 7, 10, 7),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(icon, size: 16, color: foreground),
              const SizedBox(width: 7),
              ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 220),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      label,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.labelLarge?.copyWith(
                        color: foreground,
                      ),
                    ),
                    if (detail != null && detail!.isNotEmpty)
                      Text(
                        detail!,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.labelSmall?.copyWith(
                          color: scheme.onSurfaceVariant,
                        ),
                      ),
                  ],
                ),
              ),
              if (opensMenu)
                Icon(
                  Icons.expand_more,
                  size: 16,
                  color: scheme.onSurfaceVariant,
                ),
            ],
          ),
        ),
      ),
    );
  }
}
