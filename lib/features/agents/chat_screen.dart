import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:shared_preferences/shared_preferences.dart';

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
import '../../services/chat_connect_coordinator.dart';
import '../../services/chat_session_runtime.dart';
import '../../services/cursor_acp_service.dart';
import '../../services/ssh_service.dart';
import 'agent_activity_strip.dart';
import '../archon/archon_voice_bar.dart';
import 'agent_setup_guide.dart';
import 'agent_status_indicators.dart';
import 'chat_composer.dart';
import 'chat_connection_banner.dart';
import 'chat_title_bar.dart';
import 'chat_toolbar_row.dart';
import 'composer_model_footer.dart';
import 'file_mention.dart';
import 'image_paste.dart';
import '../connect/claude_login_sheet.dart';
import '../connect/codex_login_sheet.dart';
import 'model_picker_sheet.dart';
import 'outbound_queue_bar.dart';
import 'permission_prompt_bar.dart';
import 'project_files_screen.dart';
import 'transcript_publisher.dart';
import 'transcript_view.dart';
import 'voice_dictation_controller.dart';
import '../../services/transcript_budget.dart';
import '../../services/transcript_parse.dart';

class ChatScreen extends ConsumerStatefulWidget {
  const ChatScreen({super.key, required this.chatId});

  final String chatId;

  @override
  ConsumerState<ChatScreen> createState() => _ChatScreenState();
}

class _ChatScreenState extends ConsumerState<ChatScreen>
    with SingleTickerProviderStateMixin
    implements ConnectUiDelegate {
  /// What the user has typed and attached. Owned here so a failed send and
  /// the queued-message banner can put it back.
  late final ChatComposerController _composerCtl;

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
  /// The list itself listens to [TranscriptPublisher.snapshot] only.
  final ValueNotifier<int> _chromeUiEpoch = ValueNotifier(0);
  final ValueNotifier<int> _transcriptUiEpoch = ValueNotifier(0);

  /// Fingerprint, memoized blocks and the snapshot the list paints.
  final TranscriptPublisher _publisher = TranscriptPublisher();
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
  bool _compressing = false;
  /// Press-to-talk dictation: every `_voice*` field and the start/release
  /// race it arbitrates now live here.
  late final VoiceDictationController _voice;

  void _syncComposerDraft([String? text]) {
    _composerDrafts.setDraft(widget.chatId, text ?? _composerCtl.text.text);
  }

  // Riverpod refuses `ref` once the element is unmounted, and on current
  // Flutter `StatefulElement.unmount` runs before `State.dispose`, so
  // everything dispose() touches through a provider is captured here.
  late final ChatComposerDrafts _composerDrafts;
  late final StateController<String?> _focusedChatId;
  late final ChatConnectCoordinator _connectCoordinator;

  @override
  void initState() {
    super.initState();
    _composerDrafts = ref.read(chatComposerDraftsProvider.notifier);
    _focusedChatId = ref.read(focusedChatIdProvider.notifier);
    _connectCoordinator = ref.read(chatConnectCoordinatorProvider.notifier);
    _composerCtl = ChatComposerController(
      chatId: widget.chatId,
      onNotice: _showNotice,
      initialText: ref.read(chatComposerDraftsProvider)[widget.chatId],
    );
    _voice = VoiceDictationController(
      recorder: GcpVoiceRecorder(ref.read(gcpSpeechServiceProvider)),
      vsync: this,
      composer: _composerCtl.text,
      canRecord: () => !_sending && (_chat?.provider.isAvailable ?? false),
      onNotice: _showNotice,
    );
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _focusedChatId.state = widget.chatId;
    });
    // The coordinator owns bring-up; this screen only reflects it and lends
    // it a `context` for the sign-in sheets while mounted.
    _connectCoordinator.attachUi(widget.chatId, this);
    ref.listenManual(
      chatConnectCoordinatorProvider.select((m) => m[widget.chatId]),
      (_, next) => _applyConnectProgress(next),
      fireImmediately: true,
    );
    _bootstrap();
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
    _publisher.lastFingerprint = _publisher.fingerprintOf(
      RuntimeTranscriptSource(runtime),
      dbEntryCount: _dbEntries.length,
    );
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
  void _flushRuntimeUi() {
    if (!mounted || !_runtimeUiDirty) return;
    _runtimeUiDirty = false;
    final fp = _publisher.fingerprintOf(
      _transcriptSource,
      dbEntryCount: _dbEntries.length,
    );
    if (fp != _publisher.lastFingerprint) {
      _publisher.lastFingerprint = fp;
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
    _publisher.lastFingerprint = '';
    _publishTranscript();
  }

  /// The live session as the publisher sees it, or null when offline.
  TranscriptSource? get _transcriptSource {
    final runtime = _runtime;
    return runtime == null ? null : RuntimeTranscriptSource(runtime);
  }

  /// Build the immutable picture the list paints and hand it to the view.
  void _publishTranscript() {
    if (!mounted) return;
    _publisher.publish(
      source: _transcriptSource,
      dbEntries: _dbEntries,
      hasMoreOlder: _hasMoreOlderArchive,
      loadingOlder: _loadingOlderHistory,
    );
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
      _composerCtl.restore(text: text, images: images);
      setState(() {
        _deferredSendText = null;
        _deferredSendImages = const [];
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
      _composerCtl.restore(text: text, images: images);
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

  /// Deliver what the composer handed over: straight to a live runtime, or
  /// parked until SSH/ADSM finishes coming up.
  Future<void> _deliver(String text, List<ChatImageRef> images) async {
    final chat = _chat;
    if (chat == null) return;
    _syncComposerDraft('');

    final live = ref.read(activeAcpSessionsProvider.notifier).get(chat.id);
    if (live != null && !live.closed) {
      setState(() => _sending = true);
      try {
        _bindRuntime(live, jumpToLatest: true);
        await live.enqueueOrPrompt(text, images: images);
        _jumpToLatest();
      } catch (e) {
        SafeLog.d('send failed', e);
        if (mounted) {
          _composerCtl.restore(text: text, images: images);
          setState(() {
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

    _composerCtl.clearText();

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
    //
    // Through the captured notifier, never `ref`: Riverpod refuses `ref` once
    // the element is unmounted, and `ConsumerStatefulElement.unmount` runs
    // before `State.dispose`. Reading it here threw on every single close of
    // a chat, and the throw took the whole rest of this method with it — the
    // timers, the notifiers, the open recording and the unsaved draft.
    _connectCoordinator.detachUi(widget.chatId, this);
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
    _publisher.dispose();
    _transcriptCtl.dispose();
    _composerRuntimeN.dispose();
    _connectingN.dispose();
    _connectStatusN.dispose();
    // Cancels an open recording and the elapsed ticker on its way out.
    _voice.dispose();
    // Saving the draft is a provider write, so it waits for the frame to end
    // for the same reason the focus clear does. (Nothing ever reached this
    // line before: the `ref` read above threw first, and the draft the user
    // had half-typed was dropped on every close.)
    final draft = _composerCtl.text.text;
    Future<void>(() => _composerDrafts.setDraft(chatId, draft));
    _composerCtl.dispose();
    super.dispose();
  }

  /// The composer's own user-facing messages: mic unavailable, late
  /// transcript, image limit, clipboard with no image on it.
  void _showNotice(String message, {Duration? duration}) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(message),
        // SnackBar's own default, spelled out because the controller may ask
        // for a shorter one.
        duration: duration ?? const Duration(milliseconds: 4000),
      ),
    );
  }


  /// Hand a message parked for a connect that has not landed back to the
  /// composer — the only way out of a bring-up that is not going to finish.
  void _editQueuedSend() {
    final text = _deferredSendText;
    final images = List<ChatImageRef>.from(_deferredSendImages);
    _composerCtl.restore(text: text, images: images);
    setState(() {
      _deferredSendText = null;
      _deferredSendImages = const [];
    });
  }

  void _openProjectTerminal() {
    final host = _host;
    final repo = _repo;
    if (host == null || repo == null) return;
    final loc = Uri(
      path: '/hosts/terminal/${host.id}',
      queryParameters: {'cwd': repo.remotePath},
    ).toString();
    if (useDesktopShell(context)) {
      context.go(loc);
    } else {
      context.push(loc);
    }
  }

  /// Clear the error and try the handshake again from the top.
  void _retryConnect(ChatSessionRuntime? runtime) {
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
  }

  /// Dismiss the error banner.
  ///
  /// [runtime] is null for the setup-guide variant, which only ever cleared
  /// the screen's own copy: a host that is still missing tmux should say so
  /// again on the next attempt.
  void _dismissError({ChatSessionRuntime? runtime}) {
    setState(() {
      _error = null;
      _showSdkInstallGuide = false;
    });
    runtime?.lastError = null;
    runtime?.deliveryError = null;
  }

  /// Close this device's session but leave the worker running on the host.
  void _stopSessionFromSheet() {
    unawaited(() async {
      _cancelConnect();
      final chat = _chat;
      if (chat == null) return;
      await ref.read(activeAcpSessionsProvider.notifier).close(chat.id);
      if (mounted) {
        _syncComposerRuntime(null);
        setState(() {
          _dropRuntime();
          _error = null;
        });
      }
    }());
  }

  /// The power icon, from the title bar or from the error banner.
  ///
  /// An ADSM bridge can report host-side health, so it gets the health sheet;
  /// anything else gets the plain connect/disconnect sheet.
  void _openConnectionControls({
    required AdsmSession? adsmSession,
    required bool connected,
    required bool reconnecting,
    bool fromTitleBar = false,
  }) {
    if (adsmSession != null) {
      unawaited(
        AdsmHealthSheet.show(
          context,
          session: adsmSession,
          bridgeOpen: connected,
          provider: _chat?.provider,
          onReconnect: connected || _connecting ? null : _ensureAcp,
          // Only ever offered from the title bar; the banner's icon sits next
          // to its own Retry.
          onForceReconnect: fromTitleBar
              ? () {
                  unawaited(_forceReconnect());
                }
              : null,
          onNewSession: () {
            unawaited(_startFreshSession());
          },
          onReauthed: () {
            unawaited(_reconnectAfterReauth());
          },
          onStopped: _stopSessionFromSheet,
        ),
      );
      return;
    }
    // Nothing connected and nothing in flight: the icon means "connect".
    if (fromTitleBar && !connected && !_connecting) {
      unawaited(_ensureAcp());
      return;
    }
    unawaited(
      _showConnectionControls(
        connecting: _connecting || reconnecting,
        connected: connected,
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
    // [TranscriptView] fed by [TranscriptPublisher] and never rebuilt here.
    final Widget shell = ListenableBuilder(
      listenable: _transcriptUiEpoch,
      child: _buildComposer(),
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
        final showGuide =
            displayError != null &&
            (_showSdkInstallGuide ||
                ChatConnectionBanner.looksLikeSetupFailure(displayError));

        return Scaffold(
          appBar: ChatTitleBar(
            title: _chat!.title,
            subtitle: () =>
                '${_repo?.name ?? ''} · ${_chat!.provider.label}'
                '${_chromeStatusLabel(_runtime)}',
            chromeEpoch: _chromeUiEpoch,
            onRename: _renameChat,
            connectState: Listenable.merge([_connectingN, _connectStatusN]),
            connecting: () => _connecting,
            connectStatus: () => _connectStatus,
            reconnecting: reconnecting,
            reconnectAttempts: runtime?.reconnectAttempts ?? 0,
            connected: connected,
            hasHostStatus: adsmSession != null,
            onConnectTap: () => _openConnectionControls(
              adsmSession: adsmSession,
              connected: connected,
              reconnecting: reconnecting,
              fromTitleBar: true,
            ),
            onProjectFiles: _repo != null && _host != null
                ? () => ProjectFilesScreen.open(
                    context,
                    host: _host!,
                    rootPath: _repo!.remotePath,
                    title: _repo!.name,
                  )
                : null,
            onTerminal: _repo != null && _host != null
                ? _openProjectTerminal
                : null,
            archon: _chat?.isArchon ?? false,
            // Forking Archon would make a second manager; there is one.
            onFork: _repo != null && _host != null && !_chat!.isArchon
                ? () => unawaited(_forkChat())
                : null,
            forking: _forking,
          ),
          body: Column(
            children: [
              ChatToolbarRow(
                mode: _mode,
                modelLabel: _selectedModel?.name ?? 'Model',
                modelDetail: () {
                  final usage = TurnMetricsLabel.formatContextUsage(
                    runtime?.usageTokensUsed,
                    runtime?.usageContextSize,
                  );
                  if (usage != null) return usage;
                  final badges = _selectedModel?.badges.join(' · ');
                  return (badges != null && badges.isNotEmpty) ? badges : null;
                }(),
                permission: _permission,
                onPickMode: _pickMode,
                onPickModel: _pickModel,
                onTogglePermission: () => _setPermission(
                  _permission == PermissionPolicy.allowAll
                      ? PermissionPolicy.ask
                      : PermissionPolicy.allowAll,
                ),
              ),
              QueuedSendBanner(
                connectState: Listenable.merge([
                  _connectingN,
                  _connectStatusN,
                ]),
                connecting: () => _connecting,
                connectStatus: () => _connectStatus,
                queued: () => _deferredSendText != null,
                onEdit: _editQueuedSend,
              ),
              if (displayError != null)
                ChatConnectionBanner(
                  message: displayError,
                  provider: _chat?.provider ?? AgentProvider.cursor,
                  setupGuide: guide,
                  showSetupGuide: showGuide,
                  connected: connected,
                  connecting: _connecting,
                  reauthInFlight: _authReauthInFlight,
                  onShowFull: (full) => unawaited(_showFullConnectError(full)),
                  onRetry: () => _retryConnect(runtime),
                  onConnectionControls: () => _openConnectionControls(
                    adsmSession: adsmSession,
                    connected: connected,
                    reconnecting: reconnecting,
                  ),
                  onReauth: () => unawaited(_promptAuthReauth(fromUser: true)),
                  onDismiss: () =>
                      _dismissError(runtime: showGuide ? null : runtime),
                ),

              Expanded(
                child: TranscriptView(
                  snapshot: _publisher.snapshot,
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
      onImages: _composerCtl.attachPastedImages,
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

  /// The bottom bar: attachments, slash menu, field, mic and send.
  Widget _buildComposer() {
    final chat = _chat!;
    return ChatComposer(
      controller: _composerCtl,
      voice: _voice,
      runtimeState: _composerRuntimeN,
      enabled: chat.provider.isAvailable,
      busy: _sending || _compressing,
      providerLabel: chat.provider.label,
      connecting: () => _connecting,
      onSubmit: _deliver,
      onSlashCommand: _handleSlashCommand,
      onStop: _stopTurn,
      // Archon is the one chat you can hold a conversation with out loud.
      header: chat.isArchon
          ? (theme) => ArchonVoiceBar(
              voice: ref.read(archonVoiceProvider),
              onTranscribed: (text) {
                _composerCtl.text.text = text;
                unawaited(_submitComposer());
              },
              onModeChanged: (mode) => _archonVoiceMode = mode,
              readMic: ref.read(secureStoreProvider).readArchonMicDevice,
              saveMic: ref.read(secureStoreProvider).saveArchonMicDevice,
            )
          : null,
      footer: _buildComposerModelHint,
    );
  }

  /// Send whatever is staged in the composer (Archon's voice bar fills it in
  /// and submits for the user).
  Future<void> _submitComposer() => _composerCtl.submit(
    onSubmit: _deliver,
    onSlashCommand: _handleSlashCommand,
    enabled: _chat?.provider.isAvailable ?? false,
  );

  /// Stop a turn the agent is still running.
  Future<void> _stopTurn() async {
    final rt =
        _runtime ??
        ref.read(activeAcpSessionsProvider.notifier).get(widget.chatId);
    if (rt == null) return;
    try {
      await rt.unstick();
    } catch (e) {
      SafeLog.d('stop turn failed', e);
    }
    if (mounted) setState(() {});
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

