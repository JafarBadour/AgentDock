import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:dartssh2/dartssh2.dart';
import 'package:flutter/foundation.dart'
    show ValueListenable, ValueNotifier, visibleForTesting;
import 'package:uuid/uuid.dart';

import '../data/models/agent_mode.dart';
import '../data/models/agent_model.dart';
import '../data/models/agent_provider.dart';
import '../data/models/chat_message.dart';
import '../data/models/host_notice_message.dart';
import '../data/models/host.dart';
import '../data/models/prompt_image.dart';
import '../data/models/tool_call_state.dart';
import '../data/secure/safe_log.dart';
import '../data/secure/secure_store.dart';
import 'adsm_build.g.dart';
import 'adsm_bundle.dart';
import 'agent_session.dart';
import 'adsm_version.dart';
import 'cursor_acp_service.dart';
import 'host_link.dart';
import 'local_host_bootstrap.dart';
import 'reconnect_policy.dart';
import 'ssh_service.dart';
import 'transcript_budget.dart';
import 'windows_local_agent.dart';

export 'adsm_version.dart';

/// One long-lived `agentdock-adsm client` SSH bridge per host.
///
/// ADSM already multiplexes many chats over a single NDJSON client. Opening a
/// fresh exclusive SSH per agent exhausts sshd channels (especially via
/// ProxyJump) and surfaces as `SSHChannelOpenError(...: open failed)`.
class AdsmBridgePool {
  AdsmBridgePool(SshService ssh)
    : _ssh = ssh,
      openBridge = null,
      supervise = true;

  /// A pool with no SSH behind it, so the refcount and retry rules can be
  /// exercised without a host on the other end.
  ///
  /// Supervision is off unless asked for: it runs a real periodic timer, and
  /// the rules it enforces have their own tests (`host_link_test`).
  @visibleForTesting
  AdsmBridgePool.forTesting({required this.openBridge, this.supervise = false})
    : _ssh = null;

  /// How many fresh logins one [acquire] will spend on a host before it gives
  /// up and says so.
  ///
  /// Every lap is a full SSH login — two for a jumped host, because the
  /// bastion is dialled as well. The loop used to be `while (true)` with no
  /// delay and no ceiling, so a host that accepts a connection and drops it
  /// straight away (sshd `MaxSessions`, a daemon that exits at startup) turned
  /// opening one chat into a login storm against the bastion.
  ///
  /// The cap and the quiet period below are [ReconnectPolicy.bridgeAcquire] —
  /// the same value object the chat runtime retries by, so there is one place
  /// that says how hard this app dials a host.
  @visibleForTesting
  static int get maxAcquireLogins => ReconnectPolicy.bridgeAcquire.maxAttempts;

  @visibleForTesting
  static set maxAcquireLogins(int value) => ReconnectPolicy.bridgeAcquire =
      ReconnectPolicy.bridgeAcquire.copyWith(maxAttempts: value);

  /// Quiet period after a bridge came back already closed.
  ///
  /// Held per host rather than per caller, so it also covers the waiters that
  /// were sharing that connect: each of them used to wake up, see a dead
  /// client, and immediately open its own replacement.
  @visibleForTesting
  static Duration get acquireRetryDelay =>
      ReconnectPolicy.bridgeAcquire.backoffFor(0);

  @visibleForTesting
  static set acquireRetryDelay(Duration value) =>
      ReconnectPolicy.bridgeAcquire = ReconnectPolicy.bridgeAcquire.copyWith(
        firstBackoff: value,
        maxBackoff: value,
      );

  final SshService? _ssh;

  /// Whether each acquired bridge gets a [HostLinkSupervisor] — the only code
  /// allowed to close a bridge that several chats, the digest link and the
  /// relay are sharing.
  final bool supervise;

  /// Stands in for [AdsmClient.connect]; set only by [AdsmBridgePool.forTesting].
  @visibleForTesting
  final Future<AdsmClient> Function(Host host)? openBridge;

  final Map<String, _AdsmBridgeEntry> _entries = {};
  final Map<String, Future<AdsmClient>> _connecting = {};

  /// Earliest moment a new login for this host is allowed; see
  /// [acquireRetryDelay].
  final Map<String, DateTime> _nextAcquireAt = {};

  Future<AdsmClient> _open(Host host) {
    final override = openBridge;
    if (override != null) return override(host);
    return AdsmClient.connect(_ssh!, host);
  }

  /// Borrow the shared bridge for [host]. Pair with [releaseClient].
  Future<AdsmClient> acquire(Host host) async {
    var logins = 0;
    while (true) {
      final existing = _entries[host.id];
      if (existing != null && existing.client.isOpen) {
        existing.refs++;
        return existing.client;
      }
      if (existing != null) {
        _entries.remove(host.id);
      }

      var inflight = _connecting[host.id];
      if (inflight == null) {
        if (logins >= maxAcquireLogins) {
          throw StateError(
            'ADSM bridge for ${host.alias} would not stay open '
            '($logins attempts)',
          );
        }
        final notBefore = _nextAcquireAt[host.id];
        final now = DateTime.now();
        if (notBefore != null && notBefore.isAfter(now)) {
          await Future<void>.delayed(notBefore.difference(now));
          // Someone who shared the dead connect may have landed a good bridge
          // while we held off; take theirs instead of opening another.
          continue;
        }
        logins++;
        late final Future<AdsmClient> created;
        created = () async {
          try {
            return await _open(host);
          } finally {
            if (identical(_connecting[host.id], created)) {
              _connecting.remove(host.id);
            }
          }
        }();
        _connecting[host.id] = created;
        inflight = created;
      }

      final client = await inflight;
      if (!client.isOpen) {
        // Stale connect — hold this host off briefly, then open a fresh one.
        _nextAcquireAt[host.id] = DateTime.now().add(acquireRetryDelay);
        continue;
      }
      _nextAcquireAt.remove(host.id);
      final entry = _entries.putIfAbsent(host.id, () {
        unawaited(
          client.done.whenComplete(() {
            final cur = _entries[host.id];
            if (cur != null && identical(cur.client, client)) {
              _entries.remove(host.id)?.supervisor?.stop();
            }
          }),
        );
        final fresh = _AdsmBridgeEntry(client);
        if (supervise) {
          fresh.supervisor = HostLinkSupervisor(
            client: client,
            hostLabel: host.alias,
            subscribers: () => fresh.refs,
          )..start();
        }
        return fresh;
      });
      if (!identical(entry.client, client) || !entry.client.isOpen) {
        continue;
      }
      entry.refs++;
      return entry.client;
    }
  }

  /// Drop a live bridge (e.g. after the host ADSM daemon was restarted).
  Future<void> drop(String hostId) async {
    final entry = _entries.remove(hostId);
    if (entry == null) return;
    entry.supervisor?.stop();
    entry.refs = 0;
    try {
      await entry.client.close();
    } catch (_) {}
  }

  /// [release], but only while [client] is still the host's bridge — a
  /// borrower whose bridge already died must not drop a newer one.
  Future<void> releaseClient(String hostId, AdsmClient client) async {
    final entry = _entries[hostId];
    if (entry == null || !identical(entry.client, client)) return;
    await release(hostId);
  }

  /// Drop one borrower. Closes the SSH bridge when the last chat releases.
  Future<void> release(String hostId) async {
    final entry = _entries[hostId];
    if (entry == null) return;
    entry.refs--;
    if (entry.refs > 0) return;
    _entries.remove(hostId);
    entry.supervisor?.stop();
    try {
      await entry.client.close();
    } catch (_) {}
  }
}

class _AdsmBridgeEntry {
  _AdsmBridgeEntry(this.client);

  final AdsmClient client;
  int refs = 0;

  /// Watches this bridge's heartbeat; see [HostLinkSupervisor].
  HostLinkSupervisor? supervisor;
}

/// An `error` body returned by the host for one of our requests.
///
/// Carries the decoded payload so callers can branch on a machine-readable
/// code instead of the prose. [toString] is byte-for-byte what the plain
/// `Exception(error.toString())` used to produce, because a long tail of
/// guards (`agentNeedsReensure`, `isTransientBridgeError`,
/// `isAcpSessionGoneText`) still matches on the text.
class AdsmRpcError implements Exception {
  AdsmRpcError(this.payload);

  /// Whatever sat under `error` — `{code, message, data?}` from
  /// `protocol.err`, or a bare string from an older daemon.
  final Object? payload;

  /// The daemon's message, if it gave one.
  String? get message {
    final body = payload;
    if (body is Map) return body['message']?.toString();
    return payload?.toString();
  }

  @override
  String toString() => 'Exception: $payload';
}

/// Symbolic failure code from an ADSM error payload, if it carries one.
///
/// Today's daemon answers in the JSON-RPC shape `{code: -32603, message: …}`,
/// where `code` is a transport-level *number* that says nothing about why a
/// prompt failed; a symbolic code (`"agent_busy"`), under `code` or
/// `data.code`, is what the classifiers want. Numbers are ignored so the
/// message text still decides until the host starts sending one.
String? adsmErrorCode(Object? error) {
  Object? body = error is AdsmRpcError ? error.payload : null;
  if (body is! Map) return null;
  Object? code = body['code'];
  if (code is! String || int.tryParse(code) != null) {
    final data = body['data'];
    code = data is Map ? data['code'] : null;
  }
  if (code is! String) return null;
  final trimmed = code.trim();
  if (trimmed.isEmpty || int.tryParse(trimmed) != null) return null;
  return trimmed.toLowerCase();
}

/// What a failed `session.prompt` means for the outbound queue.
enum PromptFailure {
  /// The host is still on the previous turn. Park the message and wait —
  /// retrying now just collects the same refusal.
  hostBusy,

  /// Transport-level; the same send is worth another attempt.
  retryable,

  /// Anything else: surface it and leave the message queued.
  fatal,
}

/// Classify a delivery failure, preferring a structured code over prose.
///
/// Whether a user's message is parked-and-kept or reported as a failed send
/// hung entirely on English substrings of the daemon's wording. Reword one
/// message on the host and "the host is busy, hold the bubble" silently
/// becomes "delivery failed" — with the working chrome torn down mid-turn.
/// The code is read first so that stops being true the day the host sends
/// one; until then the substring match is still the only answer available.
PromptFailure classifyPromptFailure(Object error) {
  switch (adsmErrorCode(error)) {
    case 'agent_busy':
    case 'already_running':
      return PromptFailure.hostBusy;
    case 'channel_closed':
    case 'timeout':
    case 'transport':
      return PromptFailure.retryable;
  }
  final msg = error.toString().toLowerCase();
  if (msg.contains('already running')) return PromptFailure.hostBusy;
  if (msg.contains('channel closed') ||
      msg.contains('timed out') ||
      msg.contains('timeout') ||
      msg.contains('adsm write') ||
      msg.contains('connection') ||
      msg.contains('socket') ||
      msg.contains('broken pipe')) {
    return PromptFailure.retryable;
  }
  return PromptFailure.fatal;
}

/// `turnId:seq` for a streamed ADSM chunk, or null from hosts before 0.6.0.
String? adsmStreamId(Map<String, dynamic> params) {
  final turn = params['turnId']?.toString() ?? '';
  final seq = params['seq'];
  if (turn.isEmpty || seq == null) return null;
  return '$turn:$seq';
}

/// Message id of the streamed segment that starts with chunk [streamId]
/// (from [adsmStreamId]). Every device — and the host, which persists the
/// same segments (`segment_message_id` in worker.py) — derives the same id,
/// so a reply is one row everywhere instead of one per device.
String? streamSegmentMessageId(String chatId, String? streamId) {
  if (streamId == null || streamId.isEmpty) return null;
  return const Uuid().v5(Namespace.url.value, 'agentdock:$chatId:$streamId');
}

/// The message in an ADSM `user_message` event (sent from any device).
ChatMessage? adsmUserMessage(Map<String, dynamic> params) {
  final id = params['messageId']?.toString() ?? '';
  final chatId = params['chatId']?.toString() ?? '';
  if (id.isEmpty || chatId.isEmpty) return null;
  var text = params['text']?.toString() ?? '';
  final images = params['imageCount'];
  if (images is int && images > 0) {
    // The pixels stay on the sending device; say they were there.
    final note = images == 1 ? '🖼 Image' : '🖼 $images images';
    text = text.trim().isEmpty ? note : '$note\n\n$text';
  }
  if (text.trim().isEmpty) return null;
  final created =
      DateTime.tryParse(params['createdAt']?.toString() ?? '')?.toLocal() ??
      DateTime.now();
  return ChatMessage(
    id: id,
    chatId: chatId,
    role: MessageRole.user,
    content: text,
    createdAt: created,
  );
}

/// A `notice` event: the host telling the user something about the agent
/// (idle for a long time, still running). Lands as a marked system row.
ChatMessage? adsmNoticeMessage(Map<String, dynamic> params) {
  final id = params['messageId']?.toString() ?? '';
  final chatId = params['chatId']?.toString() ?? '';
  final text = params['text']?.toString().trim() ?? '';
  if (id.isEmpty || chatId.isEmpty || text.isEmpty) return null;
  final created =
      DateTime.tryParse(params['createdAt']?.toString() ?? '')?.toLocal() ??
      DateTime.now();
  return ChatMessage(
    id: id,
    chatId: chatId,
    role: MessageRole.system,
    content: HostNoticeMessage.encode(text),
    createdAt: created,
  );
}

/// One chat's line in a host `tick` — the host's own account of that agent.
class HostChatTick {
  const HostChatTick({
    required this.chatId,
    required this.status,
    this.lastEventAgeSec,
    this.turnId,
    this.seq,
  });

  final String chatId;

  /// `idle` / `running` / `waiting_permission` / `starting` / `dead` / `error`.
  final String status;

  /// Seconds since the agent last produced anything — text, tool or status.
  ///
  /// This is what separates "working" from a `running` flag that outlived its
  /// turn (a dead agent process, a turn that ended without the journal saying
  /// so). A spinner that never stops reads as "still going", so nobody looks.
  final int? lastEventAgeSec;

  /// Turn the host is on, so a device that reconnects can tell "the turn I was
  /// watching" from "a new one started while I was away".
  final String? turnId;

  /// Last event seq the host emitted for this chat.
  final int? seq;

  Duration? get sinceLastEvent =>
      lastEventAgeSec == null ? null : Duration(seconds: lastEventAgeSec!);

  static HostChatTick? parse(Object? raw) {
    if (raw is! Map) return null;
    final chatId = raw['chatId']?.toString() ?? '';
    final status = raw['status']?.toString() ?? '';
    if (chatId.isEmpty || status.isEmpty) return null;
    final age = raw['lastEventAgeSec'];
    final seq = raw['seq'];
    final turn = raw['turnId']?.toString();
    return HostChatTick(
      chatId: chatId,
      status: status.toLowerCase(),
      lastEventAgeSec: age is num ? age.toInt() : null,
      turnId: turn == null || turn.isEmpty ? null : turn,
      seq: seq is num ? seq.toInt() : null,
    );
  }
}

/// A host `tick`: where every chat this bridge watches stands, pushed on the
/// host's own clock (ADSM `_TICK_EVERY`, 10 s).
///
/// Also the bridge's heartbeat: see [HostLinkSupervisor], which is the only
/// thing allowed to close a shared bridge, and decides from the gap between
/// inbound frames rather than from a poll it had to get an answer to.
class HostTick {
  const HostTick({
    required this.at,
    required this.chats,
    this.build,
    this.uptime,
  });

  /// When this device received it (local clock).
  final DateTime at;

  /// Per chat id. A chat the host does not mention has no live worker.
  final Map<String, HostChatTick> chats;

  /// Daemon build string, for the status sheet.
  final String? build;

  final Duration? uptime;

  HostChatTick? forChat(String chatId) => chats[chatId];

  static HostTick? parse(Map<String, dynamic> params, {DateTime? at}) {
    final raw = params['chats'];
    if (raw is! List) return null;
    final chats = <String, HostChatTick>{};
    for (final item in raw) {
      final chat = HostChatTick.parse(item);
      if (chat != null) chats[chat.chatId] = chat;
    }
    final uptime = params['uptimeSec'];
    return HostTick(
      at: at ?? DateTime.now(),
      chats: chats,
      build: params['build']?.toString(),
      uptime: uptime is num ? Duration(seconds: uptime.toInt()) : null,
    );
  }
}

/// NDJSON control client for the host ADSM daemon (`agentdock-adsm client`).
class AdsmClient {
  AdsmClient._ssh(this._sshClient, this._session)
    : _process = null,
      _testStdin = null;

  AdsmClient._local(this._process)
    : _sshClient = null,
      _session = null,
      _testStdin = null;

  /// Client over raw byte streams, for exercising NDJSON ingestion in tests.
  ///
  /// Requests written by the test's own calls go to [stdin], or nowhere when
  /// the test only cares about what comes back.
  @visibleForTesting
  AdsmClient.overStreams(
    Stream<List<int>> stdout,
    Stream<List<int>> stderr, {
    void Function(List<int> data)? stdin,
  }) : _sshClient = null,
       _session = null,
       _process = null,
       _testStdout = stdout,
       _testStderr = stderr,
       _testStdin = stdin ?? ((_) {}) {
    _listen();
  }

  Stream<List<int>>? _testStdout;
  Stream<List<int>>? _testStderr;
  final void Function(List<int> data)? _testStdin;

  /// Dedicated SSH connection — not pooled, so periodic pool health checks
  /// cannot tear down a long-lived ADSM bridge mid-turn.
  final SSHClient? _sshClient;
  final SSHSession? _session;

  /// Local `agentdock-adsm client` process for This Mac/PC (no SSH).
  final Process? _process;

  final _pending = <Object, Completer<Map<String, dynamic>>>{};
  final _events = StreamController<Map<String, dynamic>>.broadcast();
  final _ticks = StreamController<HostTick>.broadcast();
  final _lastTick = ValueNotifier<HostTick?>(null);

  /// When this bridge last had *anything* from the host — a reply or a
  /// notification.
  ///
  /// Liveness is this, not whether a poll came back in time. dartssh2 stops
  /// its keepalive after the first unanswered ping, so a half-dead TCP path
  /// (a network handover, a sleeping laptop) otherwise stays `isOpen` until the OS
  /// gives up: a quarter of an hour of a chat that neither works nor
  /// reconnects. Stamped as frames are split off the socket, before they are
  /// decoded, so a backlog of 150 KB tool frames still counts as alive.
  DateTime? lastInboundAt;

  /// Complete NDJSON lines waiting to be handled, plus the partial tail of
  /// the last chunk. Splitting per chunk keeps ingestion O(n): the old
  /// StringBuffer scan re-copied the whole backlog for every line.
  ///
  /// Replies are queued apart from notifications so a request cannot wait
  /// behind a turn's worth of tool frames; see [_drainStdout].
  final _responses = Queue<String>();
  final _notifications = Queue<String>();
  final _partial = StringBuffer();
  StreamSubscription<List<int>>? _sub;
  bool _open = true;
  bool _drainingStdout = false;
  int _nextId = 1;
  final Completer<void> _done = Completer<void>();

  StreamSubscription? _stderrSub;

  void _writeStdin(List<int> data) {
    final test = _testStdin;
    if (test != null) {
      test(data);
      return;
    }
    final process = _process;
    if (process != null) {
      process.stdin.add(data);
      return;
    }
    _session!.stdin.add(Uint8List.fromList(data));
  }

  Future<void> _closeStdin() async {
    if (_testStdin != null) return;
    final process = _process;
    if (process != null) {
      await process.stdin.close();
      return;
    }
    await _session!.stdin.close();
  }

  Stream<List<int>> get _stdout {
    final test = _testStdout;
    if (test != null) return test;
    final process = _process;
    if (process != null) return process.stdout;
    return _session!.stdout;
  }

  Stream<List<int>> get _stderr {
    final test = _testStderr;
    if (test != null) return test;
    final process = _process;
    if (process != null) return process.stderr;
    return _session!.stderr;
  }

  Stream<Map<String, dynamic>> get events => _events.stream;

  /// Host status pushes (see [HostTick]).
  Stream<HostTick> get ticks => _ticks.stream;

  /// The most recent [HostTick], for anything that wants a value rather than
  /// a subscription. Null means "not told yet" — never "dead": a host that
  /// has not been upgraded does not tick at all, and during the first connect
  /// `ensureAdsm` runs before `session.subscribe`, so there is always a
  /// window where the truthful answer is "unknown".
  ValueListenable<HostTick?> get lastTick => _lastTick;

  bool get isOpen => _open;

  /// Completes when the ADSM channel / SSH session ends.
  Future<void> get done => _done.future;

  static const _clientLaunch = r'''
export PATH="$HOME/.local/bin:$PATH"
if command -v agentdock-adsm >/dev/null 2>&1; then
  exec agentdock-adsm client
elif [ -x "$HOME/.local/bin/agentdock-adsm" ]; then
  exec "$HOME/.local/bin/agentdock-adsm" client
else
  echo "agentdock-adsm not found" >&2
  exit 127
fi
''';

  static Future<AdsmClient> connect(SshService ssh, Host host) async {
    if (isDesktopLocalHostPlatform && isLocalThisComputerHost(host)) {
      return _connectLocal();
    }
    final client = await ssh.connectExclusive(host);
    final session = await client.execute(_clientLaunch);
    final adsm = AdsmClient._ssh(client, session);
    adsm._listen();
    // Warm ping — also learns protocol version for wire chunking.
    final pong = await adsm
        .request('ping', {})
        .timeout(const Duration(seconds: 8));
    adsm.protocolVersion = pong['version']?.toString();
    return adsm;
  }

  static Future<AdsmClient> _connectLocal() async {
    final home =
        Platform.environment['HOME'] ??
        Platform.environment['USERPROFILE'] ??
        '';
    if (Platform.isWindows) {
      // No bash wrapper on Windows: run the bridge with Python directly.
      final adsm = AdsmClient._local(await WindowsLocalAgent.startClient());
      adsm._listen();
      final pong = await adsm
          .request('ping', {})
          .timeout(const Duration(seconds: 15));
      adsm.protocolVersion = pong['version']?.toString();
      return adsm;
    }
    final Process process;
    try {
      process = await Process.start(
        localBashExecutable(),
        ['-lc', _clientLaunch],
        workingDirectory: home.isEmpty ? null : home,
        environment: {...Platform.environment, 'PATH': localShellPathEnv()},
      );
    } on ProcessException catch (e) {
      throw StateError(localShellMissingHint(e));
    }
    final adsm = AdsmClient._local(process);
    adsm._listen();
    final pong = await adsm
        .request('ping', {})
        .timeout(const Duration(seconds: 8));
    adsm.protocolVersion = pong['version']?.toString();
    return adsm;
  }

  void _listen() {
    _sub = _stdout.listen(
      (data) {
        _splitLines(utf8.decode(data, allowMalformed: true));
        unawaited(_drainStdout());
      },
      onError: (Object e) {
        SafeLog.d('ADSM stdout error', e);
        // A stdout error is the end of this bridge just as much as onDone is.
        // Failing only the pending requests left the client advertising
        // `isOpen`, so the pool kept handing it to new chats, every request on
        // it timed out, and `done` never completed — nothing ever reconnected.
        _open = false;
        if (!_events.isClosed) {
          _events.add({'method': 'closed'});
        }
        if (!_done.isCompleted) _done.complete();
        _failAll(e);
      },
      onDone: () {
        _open = false;
        _failAll(StateError('ADSM channel closed'));
        if (!_events.isClosed) {
          _events.add({'method': 'closed'});
        }
        if (!_done.isCompleted) _done.complete();
      },
    );
    _stderrSub = _stderr.listen((data) {
      final text = utf8.decode(data, allowMalformed: true).trim();
      if (text.isNotEmpty) SafeLog.d('ADSM stderr: $text');
    });
  }

  void _splitLines(String chunk) {
    var start = 0;
    while (true) {
      final nl = chunk.indexOf('\n', start);
      if (nl < 0) break;
      _partial.write(chunk.substring(start, nl));
      final line = _partial.toString().trim();
      _partial.clear();
      if (line.isNotEmpty) _enqueueLine(line);
      start = nl + 1;
    }
    if (start < chunk.length) _partial.write(chunk.substring(start));
  }

  /// Park a line on the queue it belongs to; see [_drainStdout].
  void _enqueueLine(String line) {
    lastInboundAt = DateTime.now();
    if (_pending.isNotEmpty && looksLikeRpcResponse(line)) {
      _responses.add(line);
      return;
    }
    _notifications.add(line);
  }

  /// Cheap "this answers a request we are waiting on" probe.
  ///
  /// Decoding first is exactly the cost being avoided: the point is to let a
  /// small `agents.list` reply overtake a queue of 150 KB tool frames, not to
  /// parse them sooner. The daemon writes replies id-first (`protocol.ok` /
  /// `protocol.err`) and every notification carries `method`, so the answer is
  /// in the first few dozen bytes. Anything not clearly a reply keeps its
  /// place in notification order.
  @visibleForTesting
  static bool looksLikeRpcResponse(String line) {
    if (!line.startsWith('{"id"')) return false;
    final head = line.length > 64 ? line.substring(0, 64) : line;
    if (head.contains('"method"')) return false;
    return head.contains('"result"') || head.contains('"error"');
  }

  /// Lines above this are decoded in a worker isolate: a 150 KB tool payload
  /// takes milliseconds to parse, which is a dropped frame mid-scroll.
  static const int _offloadDecodeBytes = 24 * 1024;

  /// Handle queued NDJSON off the critical path in batches so a tool-spam
  /// burst cannot freeze scrolling / panel switches on the UI isolate.
  ///
  /// RPC replies go first. One connection carries both the chat's event
  /// stream and every request on this host, and dispatch here is serial: a
  /// turn spraying 150 KB tool frames (each decoded in a worker isolate, with
  /// a yield between batches) pushed the 8 s `agents.list` status poll past
  /// its timeout. Two such misses close the bridge, so every chat on the host
  /// reconnects — because the agent was busy. Notifications keep their order
  /// relative to each other.
  Future<void> _drainStdout() async {
    if (_drainingStdout) return;
    _drainingStdout = true;
    try {
      var processed = 0;
      while (_responses.isNotEmpty || _notifications.isNotEmpty) {
        final line = _responses.isNotEmpty
            ? _responses.removeFirst()
            : _notifications.removeFirst();
        await _onLine(line);
        processed++;
        // Yield between batches so Flutter frames interleave with ingestion.
        if (line.length > 1024 || processed % 4 == 0) {
          await Future<void>.delayed(Duration.zero);
          processed = 0;
        }
      }
    } finally {
      _drainingStdout = false;
      if (_responses.isNotEmpty || _notifications.isNotEmpty) {
        unawaited(_drainStdout());
      }
    }
  }

  /// Worker-isolate half of a heavy line: decode, then stringify tool
  /// payload blobs there too, so the UI isolate's [_toolFrom] only sees
  /// pass-through strings instead of re-encoding 100 KB of JSON.
  static Map<String, dynamic> _decodeHeavyLine(String line) {
    final msg = jsonDecode(line) as Map<String, dynamic>;
    final params = msg['params'];
    final tool = params is Map ? params['tool'] : null;
    if (tool is Map) {
      for (final key in const ['rawInput', 'rawOutput', 'content']) {
        final value = tool[key];
        if (value != null && value is! String) {
          tool[key] = ToolCallState.formatOpaque(value);
        }
      }
    }
    return msg;
  }

  Future<void> _onLine(String line) async {
    try {
      final Map<String, dynamic> msg;
      if (line.length > _offloadDecodeBytes) {
        // Isolate.run hands the result back via Isolate.exit — no copy.
        msg = await Isolate.run(() => _decodeHeavyLine(line));
      } else {
        msg = jsonDecode(line) as Map<String, dynamic>;
      }
      if (msg.containsKey('id') &&
          (msg.containsKey('result') || msg.containsKey('error'))) {
        final id = msg['id'];
        final c = _pending.remove(id);
        if (c == null || c.isCompleted) return;
        if (msg['error'] != null) {
          c.completeError(AdsmRpcError(msg['error']));
        } else {
          final result = msg['result'];
          c.complete(
            result is Map<String, dynamic>
                ? result
                : <String, dynamic>{'value': result},
          );
        }
        return;
      }
      if (msg['method'] == 'event') {
        final params = msg['params'];
        if (params is Map<String, dynamic>) {
          _events.add(params);
        } else if (params is Map) {
          _events.add(Map<String, dynamic>.from(params));
        }
        return;
      }
      if (msg['method'] == 'tick') {
        final params = msg['params'];
        if (params is Map && !_ticks.isClosed) {
          final tick = HostTick.parse(Map<String, dynamic>.from(params));
          if (tick != null) {
            _lastTick.value = tick;
            _ticks.add(tick);
          }
        }
        return;
      }
      if (msg['method'] == 'closed') {
        _events.add({'method': 'closed'});
      }
    } catch (e) {
      SafeLog.d('ADSM parse error', e);
    }
  }

  /// Host ADSM protocol version from the last successful `ping` (e.g. `0.4.2`).
  String? protocolVersion;

  /// Soft max NDJSON line size. Larger RPCs go out as `rpc.chunk` pieces when
  /// the host is ≥ 0.4.2 (avoids killing the channel on big prompts/images).
  static const int chunkSoftLimit = 48 * 1024;

  /// Payload bytes per `rpc.chunk` line (ASCII base64); leave headroom for framing.
  static const int chunkPayloadBytes = 36 * 1024;

  bool get _supportsWireChunks => adsmSupportsWireChunks(protocolVersion);

  Future<Map<String, dynamic>> request(
    String method,
    Map<String, dynamic> params, {
    Duration timeout = const Duration(seconds: 60),
  }) async {
    if (!_open) throw StateError('ADSM channel closed');
    final id = _nextId++;
    final c = Completer<Map<String, dynamic>>();
    _pending[id] = c;
    final payload = jsonEncode({'id': id, 'method': method, 'params': params});
    try {
      _writeRequest(id, payload);
    } catch (e) {
      _pending.remove(id);
      throw StateError('ADSM write failed: $e');
    }
    try {
      return await c.future.timeout(
        timeout,
        onTimeout: () {
          _pending.remove(id);
          throw TimeoutException('ADSM "$method" timed out');
        },
      );
    } finally {
      _pending.remove(id);
    }
  }

  void _writeRequest(Object id, String payload) {
    final bytes = utf8.encode(payload);
    if (!_supportsWireChunks || bytes.length <= chunkSoftLimit) {
      _writeStdin(utf8.encode('$payload\n'));
      return;
    }
    final b64 = base64Encode(bytes);
    final n = (b64.length + chunkPayloadBytes - 1) ~/ chunkPayloadBytes;
    for (var i = 0; i < n; i++) {
      final start = i * chunkPayloadBytes;
      final end = start + chunkPayloadBytes > b64.length
          ? b64.length
          : start + chunkPayloadBytes;
      final chunkLine = jsonEncode({
        'method': 'rpc.chunk',
        'params': {
          'reqId': id,
          'i': i,
          'n': n,
          'encoding': 'base64',
          'data': b64.substring(start, end),
        },
      });
      _writeStdin(utf8.encode('$chunkLine\n'));
    }
  }

  void _failAll(Object e) {
    final pending = Map<Object, Completer<Map<String, dynamic>>>.from(_pending);
    _pending.clear();
    for (final c in pending.values) {
      if (!c.isCompleted) c.completeError(e);
    }
  }

  Future<void> close() async {
    _open = false;
    await _sub?.cancel();
    _sub = null;
    await _stderrSub?.cancel();
    _stderrSub = null;
    try {
      await _closeStdin();
    } catch (_) {}
    try {
      _session?.close();
    } catch (_) {}
    try {
      _sshClient?.close();
    } catch (_) {}
    try {
      _process?.kill();
    } catch (_) {}
    _failAll(StateError('ADSM closed'));
    // Notify borrowers before closing the broadcast — otherwise sessions keep
    // a dead client while the UI still shows Bridge · Connected.
    if (!_events.isClosed) {
      try {
        _events.add({'method': 'closed'});
      } catch (_) {}
    }
    if (!_done.isCompleted) _done.complete();
    await _events.close();
    await _ticks.close();
    _lastTick.dispose();
  }
}

/// Snapshot for the ADSM host status sheet (daemon + this chat's worker).
class AdsmHostHealth {
  const AdsmHostHealth({
    required this.hostLabel,
    required this.bridgeOpen,
    required this.pingVersion,
    required this.requiredVersion,
    this.hostBuild,
    this.daemonPid,
    this.workerCount,
    this.eventSeq,
    this.agentStatus,
    this.agentLastError,
    this.acpSessionId,
    this.fetchError,
  });

  final String hostLabel;
  final bool bridgeOpen;
  final String? pingVersion;
  final String requiredVersion;

  /// The content digest the daemon reports for the code it is running
  /// (`~/.agentdock/adsm.build`). Null on a daemon too old to report one.
  final String? hostBuild;
  final int? daemonPid;
  final int? workerCount;
  final int? eventSeq;
  final String? agentStatus;
  final String? agentLastError;
  final String? acpSessionId;
  final String? fetchError;

  /// What this app build ships, to show beside [hostBuild].
  String get appBuild => kAdsmPayloadDigest;

  /// "host build abc123def456 / app abc123def456" — equal strings are the
  /// whole point, so the sheet shows both rather than a verdict.
  String get buildSummary =>
      'host ${shortAdsmBuild(hostBuild)} / app $kAdsmPayloadDigestShort';

  /// Whether the daemon is running exactly the payload this app ships. False
  /// does not mean broken — the wire stays compatible — it means the next
  /// connect that may restart will replace it.
  bool get buildMatches => adsmBuildMatches(hostBuild);

  bool get versionMeets => adsmVersionMeets(pingVersion, requiredVersion);

  bool get daemonReachable =>
      bridgeOpen && fetchError == null && daemonPid != null;

  bool get agentHealthy {
    final st = agentStatus?.toLowerCase();
    return st != 'dead' && st != 'error';
  }

  bool get healthy =>
      bridgeOpen && versionMeets && daemonReachable && agentHealthy;
}

/// What a `session.prompt` reply says about the message we just sent.
enum PromptReplyKind {
  /// The host took it and a turn is starting (ADSM ≥0.4.3).
  accepted,

  /// The host had already run this message id and will not run it again
  /// (ADSM ≥0.7.13). A delivery, not a failure.
  alreadyRun,

  /// Pre-0.4.3 host: the RPC blocked until the whole turn was done.
  legacyTurnFinished,

  /// The reply says nothing we recognise. Not a delivery.
  unrecognised,
}

/// Fields a pre-0.4.3 host's blocking reply carried: it handed back the ACP
/// `session/prompt` result, whose one universal member is the stop reason.
const _legacyTurnFinishedKeys = {'stopReason', 'stop_reason'};

PromptReplyKind classifyPromptReply(Map<String, dynamic> reply) {
  if (reply['accepted'] == true) return PromptReplyKind.accepted;
  if (reply['duplicate'] == true) return PromptReplyKind.alreadyRun;
  // "Turn already finished" used to be the default, so any reply shape the
  // app did not understand — a newer daemon, a truncated frame, a relayed
  // answer meant for something else — was read as a completed turn and the
  // user's message was marked delivered. Nothing was ever sent. The legacy
  // case now has to say so explicitly; everything else is a failed delivery
  // and keeps its place in the queue.
  if (_legacyTurnFinishedKeys.any(reply.containsKey)) {
    return PromptReplyKind.legacyTurnFinished;
  }
  return PromptReplyKind.unrecognised;
}

/// Whether the refusing host is still working on a turn — the difference
/// between keeping the chat's working chrome up and clearing it.
bool promptReplySaysHostRunning(Map<String, dynamic> reply) =>
    reply['status']?.toString().toLowerCase() == 'running';

/// One row of `transcript.index` — enough to diff against SQLite, no body.
class HostMessageRef {
  const HostMessageRef({
    required this.id,
    required this.role,
    required this.createdAt,
    required this.bytes,
  });

  final String id;
  final String role;
  final String createdAt;
  final int bytes;
}

/// Durable agent session mediated by ADSM (not a raw ACP journal bridge).
class AdsmSession implements AgentSession {
  AdsmSession._({
    required this.host,
    required this.chatId,
    required AdsmClient client,
    AdsmBridgePool? bridgePool,
  }) : _client = client,
       _bridgePool = bridgePool;

  /// A session over an already-open bridge, so lifecycle rules (refcounts,
  /// close ordering) can be exercised without a host on the other end.
  @visibleForTesting
  factory AdsmSession.forTesting({
    required Host host,
    required String chatId,
    required AdsmClient client,
    AdsmBridgePool? bridgePool,
  }) => AdsmSession._(
    host: host,
    chatId: chatId,
    client: client,
    bridgePool: bridgePool,
  );

  final Host host;
  final String chatId;
  final AdsmClient _client;
  final AdsmBridgePool? _bridgePool;

  final _updates = StreamController<AcpUpdate>.broadcast();
  StreamSubscription<Map<String, dynamic>>? _eventSub;
  StreamSubscription<HostTick>? _tickSub;

  @override
  String? sessionId;

  @override
  AcpTransport get transport => AcpTransport.durable;

  @override
  AgentSessionMode mode = AgentSessionMode.agent;

  @override
  PermissionPolicy permissionPolicy = PermissionPolicy.allowAll;

  @override
  List<AgentModel> availableModels = const [];

  @override
  String? currentModelId;

  @override
  List<String> availableModeIds = const ['ask', 'agent', 'plan'];

  @override
  AcpAgentCapabilities capabilities = const AcpAgentCapabilities();

  @override
  bool resumedInPlace = false;

  @override
  bool get isPromptActive => _promptInFlight;

  bool _promptInFlight = false;
  Completer<void>? _promptCompleter;
  String? _daemonStatus;

  @override
  Stream<AcpUpdate> get updates => _updates.stream;

  /// Shared ADSM client this session rides on (for coalescing `agents.list`).
  AdsmClient get bridgeClient => _client;

  /// Host-authoritative status when known (`idle` / `running` / …).
  String? get daemonStatus => _daemonStatus;

  /// What the host last said about *this* chat, from its own 10 s push.
  ///
  /// Null means the host has not told us yet — a daemon that predates the
  /// tick, or the seconds between connecting and subscribing. Unknown, not
  /// idle and not dead.
  HostChatTick? get hostTick => _hostTick;
  HostChatTick? _hostTick;

  /// When [hostTick] arrived on this device.
  DateTime? get hostTickAt => _hostTickAt;
  DateTime? _hostTickAt;

  /// ADSM protocol version from the last successful `ping`.
  String? get protocolVersion => _client.protocolVersion;

  /// Fold one host push into this session, emitting a status update only when
  /// something a listener cares about moved.
  ///
  /// Re-emitting `running` on every beat rebuilt every agents-list row and
  /// fought scrolling, so an unchanged status is silent — except once a
  /// minute, which is how a `running` the host cannot back with any recent
  /// event gets a chance to be shown as idle (see
  /// [ChatSessionRuntime.staleRunningAfter]) without the runtime polling for
  /// it.
  void applyTick(HostTick tick) {
    if (_updates.isClosed) return;
    final chat = tick.forChat(chatId);
    if (chat == null) {
      // The host no longer carries this chat: the worker finished or was
      // reaped. Only interesting if we were showing it as busy.
      final prev = _daemonStatus;
      _hostTick = null;
      _hostTickAt = tick.at;
      if (prev == 'running' || prev == 'starting' ||
          prev == 'waiting_permission') {
        _daemonStatus = 'idle';
        _updates.add(const AcpUpdate.daemonStatus('idle'));
        _updates.add(const AcpUpdate.activity(''));
      }
      return;
    }
    final prev = _hostTick;
    final prevStatus = _daemonStatus;
    _hostTick = chat;
    _hostTickAt = tick.at;
    _daemonStatus = chat.status;
    final ageMinutes = (chat.lastEventAgeSec ?? 0) ~/ 60;
    final prevAgeMinutes = (prev?.lastEventAgeSec ?? 0) ~/ 60;
    final changed = chat.status != prevStatus;
    if (!changed && ageMinutes == prevAgeMinutes) return;
    final idleFor = chat.sinceLastEvent;
    _updates.add(AcpUpdate.daemonStatus(chat.status, idleFor: idleFor));
    if (chat.status == 'idle' ||
        chat.status == 'dead' ||
        chat.status == 'error') {
      _updates.add(const AcpUpdate.activity(''));
    } else if (changed && chat.status == 'waiting_permission') {
      _updates.add(const AcpUpdate.activity('Waiting for permission'));
    } else if (changed &&
        (chat.status == 'running' || chat.status == 'starting') &&
        idleFor == null) {
      // An activity label counts as fresh host work in the runtime. When the
      // host says how stale this `running` is, the runtime decides whether it
      // deserves a label and names it itself.
      _updates.add(const AcpUpdate.activity('Working on host…'));
    }
  }

  /// Live daemon + agent snapshot for the status sheet.
  Future<AdsmHostHealth> fetchHostHealth({required bool bridgeOpen}) async {
    String? pingVersion = _client.protocolVersion;
    String? hostBuild;
    int? pid;
    int? workers;
    int? seq;
    String? agentStatus = _daemonStatus;
    String? agentError;
    String? acpId = sessionId;
    String? fetchError;

    // The SSH NDJSON client can die while ChatSessionRuntime still thinks the
    // bridge is up (missed closed event / shared-pool teardown).
    final live = bridgeOpen && _client.isOpen;
    if (!live) {
      return AdsmHostHealth(
        hostLabel: host.displayLabel,
        bridgeOpen: false,
        pingVersion: pingVersion,
        requiredVersion: kRequiredAdsmVersion,
        daemonPid: pid,
        workerCount: workers,
        eventSeq: seq,
        agentStatus: agentStatus,
        agentLastError: agentError,
        acpSessionId: acpId,
        fetchError: _client.isOpen
            ? 'Bridge closed — reconnect to refresh'
            : 'ADSM channel closed — tap Reconnect',
      );
    }

    try {
      final pong = await _client.request(
        'ping',
        {},
        timeout: const Duration(seconds: 6),
      );
      pingVersion = pong['version']?.toString() ?? pingVersion;
      final build = pong['build']?.toString();
      if (build != null && build.isNotEmpty) hostBuild = build;
      _client.protocolVersion = pingVersion;
    } catch (e) {
      fetchError = 'Ping failed: $e';
      if ('$e'.toLowerCase().contains('channel closed') ||
          '$e'.toLowerCase().contains('adsm closed')) {
        return AdsmHostHealth(
          hostLabel: host.displayLabel,
          bridgeOpen: false,
          pingVersion: pingVersion,
          requiredVersion: kRequiredAdsmVersion,
          agentStatus: agentStatus,
          agentLastError: agentError,
          acpSessionId: acpId,
          fetchError: 'ADSM channel closed — tap Reconnect',
        );
      }
    }

    try {
      final daemon = await _client.request(
        'daemon.status',
        {},
        timeout: const Duration(seconds: 6),
      );
      pid = daemon['pid'] is int
          ? daemon['pid'] as int
          : int.tryParse('${daemon['pid']}');
      workers = daemon['workers'] is int
          ? daemon['workers'] as int
          : int.tryParse('${daemon['workers']}');
      seq = daemon['seq'] is int
          ? daemon['seq'] as int
          : int.tryParse('${daemon['seq']}');
      pingVersion ??= daemon['version']?.toString();
      final build = daemon['build']?.toString();
      if (hostBuild == null && build != null && build.isNotEmpty) {
        hostBuild = build;
      }
    } catch (e) {
      fetchError ??= 'Daemon status failed: $e';
    }

    try {
      final list = await _client.request(
        'agents.list',
        {},
        timeout: const Duration(seconds: 8),
      );
      final agents = list['agents'];
      if (agents is List) {
        for (final raw in agents) {
          if (raw is! Map) continue;
          if (raw['chatId']?.toString() != chatId) continue;
          final snap = Map<String, dynamic>.from(raw);
          _applySnapshot(snap);
          agentStatus = snap['status']?.toString() ?? agentStatus;
          agentError = snap['lastError']?.toString();
          acpId = snap['acpSessionId']?.toString() ?? acpId;
          break;
        }
      }
    } catch (e) {
      fetchError ??= 'Agent list failed: $e';
    }

    return AdsmHostHealth(
      hostLabel: host.displayLabel,
      bridgeOpen: true,
      pingVersion: pingVersion,
      requiredVersion: kRequiredAdsmVersion,
      hostBuild: hostBuild,
      daemonPid: pid,
      workerCount: workers,
      eventSeq: seq,
      agentStatus: agentStatus,
      agentLastError: agentError,
      acpSessionId: acpId,
      fetchError: fetchError,
    );
  }

  static Future<AdsmSession> start({
    required SshService ssh,
    required SecureStore secureStore,
    required Host host,
    required String cwd,
    required String binary,
    required String chatId,
    required AgentProvider provider,
    required List<Map<String, dynamic>> mcpServers,
    AgentSessionMode initialMode = AgentSessionMode.agent,
    PermissionPolicy permissionPolicy = PermissionPolicy.allowAll,
    String? resumeSessionId,
    String? preferredModelId,
    AdsmBridgePool? bridgePool,
    bool forceNewSession = false,
  }) async {
    final apiKey = switch (provider) {
      AgentProvider.cursor => await secureStore.readCursorApiKey(),
      AgentProvider.claude => await secureStore.readAnthropicApiKey(),
      AgentProvider.codex => await secureStore.readOpenAiApiKey(),
    };

    final pool = bridgePool;
    final client = pool != null
        ? await pool.acquire(host)
        : await AdsmClient.connect(ssh, host);
    final session = AdsmSession._(
      host: host,
      chatId: chatId,
      client: client,
      bridgePool: pool,
    );
    session.mode = initialMode;
    session.permissionPolicy = permissionPolicy;
    // The host's own account of this chat, every 10 s, on the stream that is
    // already open. Nothing polls for status any more.
    session._tickSub = client.ticks.listen(
      session.applyTick,
      onError: (Object e) => SafeLog.d('ADSM tick stream error', e),
    );
    session._eventSub = client.events.listen(
      session._onEvent,
      onDone: () {
        if (!session._updates.isClosed) {
          session._updates.add(const AcpUpdate.closed());
        }
      },
      onError: (Object e) {
        SafeLog.d('ADSM event stream error', e);
        if (!session._updates.isClosed) {
          session._updates.add(const AcpUpdate.closed());
        }
      },
    );

    try {
      await client.request('session.subscribe', {
        'chatId': chatId,
        'afterSeq': 0,
      });

      final snap = await client.request('agents.ensure', {
        'chatId': chatId,
        'cwd': cwd,
        'binary': binary,
        'provider': provider.id,
        if (apiKey != null && apiKey.isNotEmpty) 'apiKey': apiKey,
        'fullAccess': permissionPolicy.fullAccess,
        'permissionAsk': !permissionPolicy.fullAccess,
        if (!forceNewSession && resumeSessionId != null)
          'resumeSessionId': resumeSessionId,
        if (forceNewSession) 'forceNewSession': true,
        'mcpServers': mcpServers,
        'mode': initialMode.id,
        if (preferredModelId != null && preferredModelId.isNotEmpty)
          'modelId': preferredModelId,
      }, timeout: const Duration(seconds: 90));

      session._applySnapshot(snap);
      // If ensure returned RUNNING attach without re-init, treat as resume.
      final state = snap['status']?.toString();
      if (!forceNewSession &&
          state == 'idle' &&
          (resumeSessionId != null || session.sessionId != null)) {
        session.resumedInPlace = snap['acpSessionId'] == resumeSessionId;
      }
      // Pull durable host transcript ASAP — before UI settles on SQLite-only.
      try {
        session.hostTranscript = await session.pullTranscript(
          maxBytes: kTranscriptChunkBytes,
        );
      } catch (e) {
        SafeLog.d('ADSM transcript.pull failed', e);
      }
      return session;
    } catch (e) {
      await session._eventSub?.cancel();
      session._eventSub = null;
      await session._tickSub?.cancel();
      session._tickSub = null;
      if (pool != null) {
        // Hand back the bridge we borrowed, not whichever one the pool holds
        // now: a failed ensure often means the bridge died, and a reconnect
        // may already have replaced it. Releasing by host id decremented the
        // *new* bridge to zero refs and closed it out from under the chats
        // that had just attached to it.
        await pool.releaseClient(host.id, client);
      } else {
        try {
          await client.close();
        } catch (_) {}
      }
      rethrow;
    }
  }

  /// Messages pulled from host `~/.agentdock/messages/<chatId>.jsonl`.
  List<ChatMessage> hostTranscript = const [];

  /// Whether the host archive has messages older than [hostTranscript].
  bool hostTranscriptHasMore = false;

  Future<List<ChatMessage>> pullTranscript({
    int limit = 300,
    int? maxBytes,
    String? beforeId,
  }) async {
    final result = await pullTranscriptPage(
      limit: limit,
      maxBytes: maxBytes,
      beforeId: beforeId,
    );
    return result.messages;
  }

  Future<({List<ChatMessage> messages, bool hasMore, int bytes})>
  pullTranscriptPage({int limit = 300, int? maxBytes, String? beforeId}) async {
    final params = <String, dynamic>{
      'chatId': chatId,
      'limit': limit,
      if (maxBytes != null && maxBytes > 0) 'maxBytes': maxBytes,
      if (beforeId != null && beforeId.isNotEmpty) 'beforeId': beforeId,
    };
    final result = await _client.request('transcript.pull', params);
    final raw = result['messages'];
    final out = <ChatMessage>[];
    if (raw is List) {
      for (final item in raw) {
        if (item is! Map) continue;
        try {
          out.add(ChatMessage.fromMap(Map<String, Object?>.from(item)));
        } catch (_) {}
      }
    }
    final hasMore = result['hasMore'] == true;
    final bytes = (result['bytes'] is int)
        ? result['bytes'] as int
        : out.fold<int>(0, (sum, m) => sum + chatMessageBytes(m));
    if (beforeId == null) {
      hostTranscript = out;
      hostTranscriptHasMore = hasMore;
    }
    return (messages: out, hasMore: hasMore, bytes: bytes);
  }

  /// Ids the host transcript holds, newest [limit], without bodies.
  ///
  /// Cheap enough to call on every connect: the host ships id, role and
  /// timestamp only, so a device can work out what it is missing without
  /// pulling tool payloads it already has.
  Future<List<HostMessageRef>> pullTranscriptIndex({int limit = 1000}) async {
    final result = await _client.request('transcript.index', {
      'chatId': chatId,
      'limit': limit,
    });
    final raw = result['ids'];
    final out = <HostMessageRef>[];
    if (raw is List) {
      for (final item in raw) {
        if (item is! Map) continue;
        final id = (item['id'] ?? '').toString();
        if (id.isEmpty) continue;
        out.add(
          HostMessageRef(
            id: id,
            role: (item['role'] ?? '').toString(),
            createdAt: (item['createdAt'] ?? '').toString(),
            bytes: item['bytes'] is int ? item['bytes'] as int : 0,
          ),
        );
      }
    }
    return out;
  }

  /// Fetch full bodies for [ids]. Chunked to stay under the host's cap.
  Future<List<ChatMessage>> fetchMessagesByIds(List<String> ids) async {
    if (ids.isEmpty) return const [];
    const chunkSize = 40;
    final out = <ChatMessage>[];
    for (var i = 0; i < ids.length; i += chunkSize) {
      final end = i + chunkSize > ids.length ? ids.length : i + chunkSize;
      final result = await _client.request('transcript.fetch', {
        'chatId': chatId,
        'ids': ids.sublist(i, end),
      });
      final raw = result['messages'];
      if (raw is! List) continue;
      for (final item in raw) {
        if (item is! Map) continue;
        try {
          out.add(ChatMessage.fromMap(Map<String, Object?>.from(item)));
        } catch (_) {}
      }
    }
    return out;
  }

  /// Push local messages into the host store (merge by id).
  ///
  /// Chunked so a full history sync cannot blow asyncio's NDJSON line limit on
  /// the host (that used to kill the ADSM channel mid-send).
  Future<void> syncTranscriptToHost(List<ChatMessage> messages) async {
    if (messages.isEmpty) return;
    const chunkSize = 40;
    for (var i = 0; i < messages.length; i += chunkSize) {
      final end = i + chunkSize > messages.length
          ? messages.length
          : i + chunkSize;
      final slice = messages.sublist(i, end);
      await _client.request('transcript.sync', {
        'chatId': chatId,
        'messages': [for (final m in slice) m.toMap()],
      });
    }
  }

  void _applySnapshot(Map<String, dynamic> snap) {
    sessionId = snap['acpSessionId'] as String? ?? sessionId;
    _daemonStatus = snap['status']?.toString();
    final modeId = snap['mode']?.toString();
    if (modeId != null && modeId.isNotEmpty) {
      mode = AgentSessionMode.fromId(modeId);
    }
    currentModelId = snap['modelId'] as String? ?? currentModelId;
    final models = snap['availableModels'];
    if (models is List) {
      availableModels = models
          .whereType<Map>()
          .map((e) => AgentModel.fromJson(Map<String, dynamic>.from(e)))
          .toList();
    }
    final modes = snap['availableModes'];
    if (modes is List) {
      availableModeIds = modes.map((e) => e.toString()).toList();
    }
    final load = snap['loadSession'];
    if (load is bool) {
      capabilities = AcpAgentCapabilities(loadSession: load);
    }
  }

  void _onEvent(Map<String, dynamic> params) {
    if (params['method'] == 'closed') {
      if (!_updates.isClosed) _updates.add(const AcpUpdate.closed());
      return;
    }
    final chat = params['chatId']?.toString();
    if (chat != null && chat.isNotEmpty && chat != chatId) return;

    final kind = params['kind']?.toString() ?? '';
    switch (kind) {
      case 'text':
        final t = params['text']?.toString() ?? '';
        if (t.isNotEmpty) {
          _updates.add(AcpUpdate.delta(t, streamId: adsmStreamId(params)));
        }
      case 'thought':
        final t = params['text']?.toString() ?? '';
        if (t.isNotEmpty) {
          _updates.add(AcpUpdate.thought(t, streamId: adsmStreamId(params)));
        }
      case 'user_message':
        final m = adsmUserMessage(params);
        if (m != null) _updates.add(AcpUpdate.userMessage(m));
      case 'notice':
        final m = adsmNoticeMessage(params);
        if (m != null) _updates.add(AcpUpdate.notice(m));
      case 'tool_start':
      case 'tool_update':
        final tool = _toolFrom(params['tool']);
        if (tool != null) _updates.add(AcpUpdate.toolCall(tool));
      case 'permission':
        if (params['resolved'] == true) {
          _updates.add(
            AcpUpdate.permission(params['text']?.toString() ?? 'Permission'),
          );
          break;
        }
        final reqId = params['requestId'];
        final options = <PermissionOption>[];
        final rawOpts = params['options'];
        if (rawOpts is List) {
          for (final o in rawOpts) {
            if (o is Map) {
              options.add(
                PermissionOption(
                  optionId: (o['optionId'] ?? o['id'] ?? '').toString(),
                  name: (o['name'] ?? o['label'] ?? '').toString(),
                  kind: (o['kind'] ?? '').toString(),
                ),
              );
            }
          }
        }
        final title =
            params['title']?.toString() ??
            params['text']?.toString() ??
            'Allow this action?';
        if (reqId != null) {
          _updates.add(
            AcpUpdate.permission(
              title,
              request: PendingPermissionRequest(
                requestId: reqId,
                title: title,
                description: null,
                options: options,
              ),
            ),
          );
        } else {
          _updates.add(AcpUpdate.permission(title));
        }
      case 'turn_complete':
        _finishPrompt();
        _updates.add(const AcpUpdate.activity(''));
        _updates.add(
          AcpUpdate.turnComplete(params['reason']?.toString() ?? 'end_turn'),
        );
      case 'activity':
        final label = params['label']?.toString() ?? '';
        _updates.add(AcpUpdate.activity(label));
      case 'prompt_accepted':
        final mid = params['userMessageId']?.toString() ?? '';
        _updates.add(AcpUpdate.promptAccepted(mid));
        // Treat accept as host activity so Thinking can arm.
        _updates.add(const AcpUpdate.activity('Thinking'));
      case 'status':
        _daemonStatus = params['status']?.toString() ?? _daemonStatus;
        final title = params['title']?.toString();
        if (title != null && title.isNotEmpty) {
          _updates.add(AcpUpdate.status('Session', title: title));
        }
        final st = params['status']?.toString();
        if (st != null && st.isNotEmpty) {
          _updates.add(AcpUpdate.daemonStatus(st));
        }
        // Map daemon lifecycle into activity when no explicit activity event.
        if (st == 'running') {
          _updates.add(const AcpUpdate.activity('Thinking'));
        } else if (st == 'idle' || st == 'dead') {
          _updates.add(const AcpUpdate.activity(''));
        }
        if (st == 'waiting_permission') {
          _updates.add(const AcpUpdate.activity('Waiting for permission'));
        }
      case 'mode':
        final mid = params['mode']?.toString();
        if (mid != null && mid.isNotEmpty) {
          mode = AgentSessionMode.fromId(mid);
          _updates.add(AcpUpdate.mode(mode));
        }
      case 'usage':
        final used = _asInt(params['used']);
        final size = _asInt(params['size']);
        if (used != null && size != null) {
          _updates.add(AcpUpdate.usage(used: used, size: size));
        }
      case 'session':
        _applySnapshot({
          'acpSessionId': params['acpSessionId'],
          'models': params['models'] is List
              ? {
                  'availableModels': params['models'],
                  'currentModelId': params['modelId'],
                }
              : null,
          'availableModels': params['models'],
          'availableModes': params['modes'],
          'mode': params['mode'],
          'modelId': params['modelId'],
          'loadSession': params['loadSession'],
          'status': _daemonStatus,
        });
        if (params['models'] is Map) {
          _applySnapshot({
            ...params,
            'availableModels': (params['models'] as Map)['availableModels'],
            'modelId':
                (params['models'] as Map)['currentModelId'] ??
                params['modelId'],
          });
        }
      case 'error':
        _finishPrompt();
        final t = params['text']?.toString() ?? 'ADSM error';
        _updates.add(AcpUpdate.error(t));
      default:
        break;
    }
  }

  static int? _asInt(Object? v) {
    if (v is int) return v;
    if (v is num) return v.toInt();
    if (v == null) return null;
    return int.tryParse(v.toString());
  }

  static ToolCallState? _toolFrom(Object? raw) {
    if (raw is! Map) return null;
    final m = Map<String, dynamic>.from(raw);
    final id = (m['toolCallId'] ?? m['id'] ?? '').toString();
    final title = (m['title'] ?? 'Tool').toString();
    if (id.isEmpty && title == 'Tool') return null;
    final locations = <String>[];
    final locs = m['locations'];
    if (locs is List) {
      for (final loc in locs) {
        locations.add(loc.toString());
      }
    }
    return ToolCallState(
      toolCallId: id.isEmpty ? title : id,
      title: title,
      kind: m['kind']?.toString(),
      status: (m['status'] ?? 'pending').toString(),
      locations: locations,
      rawInput: ToolCallState.formatOpaque(m['rawInput']),
      rawOutput: ToolCallState.formatOpaque(m['rawOutput']),
      content: ToolCallState.formatOpaque(m['content']),
    );
  }

  void _finishPrompt() {
    _promptInFlight = false;
    final c = _promptCompleter;
    _promptCompleter = null;
    if (c != null && !c.isCompleted) c.complete();
  }

  @override
  Future<void> prompt(
    String text, {
    List<PromptImage> images = const [],
    String? userMessageId,
    DateTime? userCreatedAt,
    bool force = false,
  }) async {
    _promptInFlight = true;
    final c = Completer<void>();
    _promptCompleter = c;
    try {
      // ADSM ≥0.4.3 returns {accepted:true} immediately; older hosts block
      // until the full turn. Delivery retries must not wait for the turn.
      final result = await _client.request('session.prompt', {
        'chatId': chatId,
        'text': text,
        if (images.isNotEmpty)
          'images': [for (final img in images) img.toWire()],
        if (userMessageId != null && userMessageId.isNotEmpty)
          'userMessageId': userMessageId,
        if (userCreatedAt != null)
          'userCreatedAt': userCreatedAt.toUtc().toIso8601String(),
        if (force) 'force': true,
      }, timeout: const Duration(seconds: 25));

      switch (classifyPromptReply(result)) {
        case PromptReplyKind.accepted:
          _emitDelivered(result['userMessageId']?.toString() ?? '');
        case PromptReplyKind.alreadyRun:
          final mid = result['userMessageId']?.toString().isNotEmpty == true
              ? result['userMessageId'].toString()
              : (userMessageId ?? '');
          // A turn still on the host finishes through its own events; an idle
          // host owes us nothing, so release the prompt here.
          if (!promptReplySaysHostRunning(result)) _finishPrompt();
          if (!_updates.isClosed) {
            _updates.add(AcpUpdate.promptDuplicate(mid));
          }
        case PromptReplyKind.legacyTurnFinished:
          _finishPrompt();
        case PromptReplyKind.unrecognised:
          _finishPrompt();
          throw StateError(
            'ADSM session.prompt reply not understood '
            '(keys: ${result.keys.join(', ')})',
          );
      }
    } catch (e) {
      // Host mid-turn / transport errors — do not fake a delivery ack.
      _finishPrompt();
      rethrow;
    }
  }

  void _emitDelivered(String userMessageId) {
    if (_updates.isClosed) return;
    _updates.add(AcpUpdate.promptAccepted(userMessageId));
    _updates.add(const AcpUpdate.activity('Thinking'));
  }

  @override
  Future<void> cancel() async {
    try {
      await _client.request('session.cancel', {'chatId': chatId});
    } catch (e) {
      SafeLog.d('ADSM cancel failed', e);
    }
    _finishPrompt();
  }

  @override
  Future<void> setMode(AgentSessionMode next) async {
    final snap = await _client.request('session.set_mode', {
      'chatId': chatId,
      'modeId': next.id,
    });
    _applySnapshot(snap);
    mode = next;
    _updates.add(AcpUpdate.mode(next));
  }

  @override
  Future<void> setModel(String modelId) async {
    // May relaunch the remote tmux worker when the ACP adapter lacks model RPCs.
    final snap = await _client.request('session.set_model', {
      'chatId': chatId,
      'modelId': modelId,
    }, timeout: const Duration(seconds: 90));
    _applySnapshot(snap);
    currentModelId = snap['modelId']?.toString() ?? modelId;
  }

  @override
  void setPermissionPolicy(PermissionPolicy policy) {
    permissionPolicy = policy;
  }

  @override
  void resolvePermission(Object requestId, String optionId) {
    unawaited(
      _client
          .request('session.respond_permission', {
            'chatId': chatId,
            'requestId': '$requestId',
            'optionId': optionId,
          })
          .catchError((Object e) {
            SafeLog.d('ADSM respond_permission failed', e);
            return <String, dynamic>{};
          }),
    );
    _updates.add(AcpUpdate.permission(optionId));
  }

  @override
  void cancelOpenPermissions() {
    // Daemon auto-cancels on session.cancel; nothing local to clear.
  }

  @override
  Future<void> ensureModelCatalog({
    required List<Map<String, dynamic>> mcpServers,
  }) async {
    if (availableModels.isNotEmpty) return;
    try {
      final snap = await _client.request('session.refresh_models', {
        'chatId': chatId,
        'mcpServers': mcpServers,
      }, timeout: const Duration(seconds: 90));
      _applySnapshot(snap);
    } catch (e) {
      SafeLog.d('ADSM model catalog refresh failed', e);
      // Older ADSM: fall back to agents.list (may still be empty).
      try {
        final snap = await _client.request('agents.list', {});
        final agents = snap['agents'];
        if (agents is List) {
          for (final a in agents) {
            if (a is Map && a['chatId'] == chatId) {
              _applySnapshot(Map<String, dynamic>.from(a));
              break;
            }
          }
        }
      } catch (e2) {
        SafeLog.d('ADSM model catalog list fallback failed', e2);
      }
      if (availableModels.isEmpty) rethrow;
    }
  }

  @override
  void seedModelCatalog(List<AgentModel> models) {
    if (availableModels.isNotEmpty || models.isEmpty) return;
    availableModels = List<AgentModel>.unmodifiable(models);
  }

  @override
  void handOffPrompt() {
    // SSH client channel will close; daemon continues the turn.
    final c = _promptCompleter;
    if (c != null && !c.isCompleted) c.complete();
    _promptInFlight = false;
  }

  @override
  Future<void> close() async {
    await _eventSub?.cancel();
    _eventSub = null;
    await _tickSub?.cancel();
    _tickSub = null;
    _finishPrompt();
    final pool = _bridgePool;
    if (pool != null) {
      // Only the bridge this session borrowed. `replaceSession` closes the old
      // session *after* the reconnect has acquired a fresh bridge, so releasing
      // by host id dropped the new one to zero refs and closed it — the chat
      // reconnected, worked for a moment, and died again. The flap repeated for
      // as long as the host kept dropping sessions.
      await pool.releaseClient(host.id, _client);
    } else {
      try {
        await _client.close();
      } catch (_) {}
    }
    if (!_updates.isClosed) {
      try {
        _updates.add(const AcpUpdate.closed());
      } catch (_) {}
      await _updates.close();
    }
  }
}
