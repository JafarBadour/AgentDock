import 'dart:async';
import 'dart:collection';

import 'package:uuid/uuid.dart';

import '../data/local/app_database.dart';
import '../data/models/agent_mode.dart';
import '../data/models/agent_provider.dart';
import '../data/models/archon_brief.dart';
import '../data/models/archon_chat.dart';
import '../data/models/chat.dart';
import '../data/models/host.dart';
import '../data/models/repo.dart';
import '../data/secure/safe_log.dart';
import 'adsm_client.dart';
import 'agent_recovery.dart';

/// The slice of [AdsmClient] the relay uses.
///
/// Named as an interface so the routing rules can be exercised without an SSH
/// bridge, a daemon or a device — everything below this line is pure logic.
abstract class ArchonRelayChannel {
  Stream<Map<String, dynamic>> get events;

  bool get isOpen;

  /// Completes when the channel ends (triggers a reconnect).
  Future<void> get done;

  Future<Map<String, dynamic>> request(
    String method,
    Map<String, dynamic> params, {
    Duration timeout = const Duration(seconds: 60),
  });
}

/// Borrow a channel to [host]. Paired with an [ArchonChannelClose].
typedef ArchonChannelOpen = Future<ArchonRelayChannel> Function(Host host);

/// Give back a channel from [ArchonChannelOpen].
typedef ArchonChannelClose =
    Future<void> Function(Host host, ArchonRelayChannel channel);

/// Start [chat]'s worker on [host] (normally `ChatConnectCoordinator.ensure`).
///
/// Injected rather than reached for: starting a worker needs the provider API
/// key from `SecureStore`, which is a file read this service must not own.
///
/// [permission] is the policy recorded for that agent, never a choice made
/// here: starting the worker is what writes the policy onto the host record,
/// so passing the wrong one widens the user's own setting permanently.
typedef ArchonPrepareChat =
    Future<void> Function(
      Host host,
      Chat chat, {
      required PermissionPolicy permission,
    });

/// The agent records ADSM keeps on [host], keyed by chat id.
///
/// The permission the user chose for an agent is written down in exactly one
/// place — that host's record — and `archon done` writes its note and switches
/// the toggle off there too. Both are things the relay must not guess at, so
/// it reads the records rather than inferring from what the app happens to
/// hold.
typedef ArchonHostRecords =
    Future<Map<String, Map<String, dynamic>>> Function(Host host);

/// This app acting as Archon's route to the user's other hosts.
///
/// Archon manages agents everywhere but runs on one host, and it has no SSH
/// credentials for the others — those are the user's and live here. So the app
/// volunteers as the route: it subscribes to Archon's host with
/// `session.subscribe {relay: true}`, and the daemon hands it the calls Archon
/// cannot make itself. Each arrives as an `archon_request` event and is
/// answered with `archon.reply`.
///
/// The daemon gives up on a call after 60s, so every request is answered —
/// with an error if that is all there is to say. A relay that goes quiet looks
/// to Archon exactly like a phone in a tunnel, and it stops trusting the route.
/// Bring ADSM up on a host for Archon.
///
/// [upgrade] false is the soft reconnect that must never restart a daemon
/// mid-chat; [force] discards cached readiness and stops the daemon first, for
/// when a host is wedged rather than merely stale.
typedef ArchonHostEnsure =
    Future<void> Function(Host host, {required bool upgrade, bool force});

/// Stop the ADSM daemon on a host.
typedef ArchonHostStop = Future<void> Function(Host host);

class ArchonRelayService {
  ArchonRelayService({
    required AppDatabase db,
    required Future<Host?> Function() archonHost,
    required ArchonChannelOpen open,
    ArchonChannelClose? close,
    ArchonPrepareChat? prepareChat,
    ArchonHostEnsure? ensureHost,
    ArchonHostStop? stopHost,
    ArchonHostRecords? hostRecords,
    Duration retryDelay = const Duration(seconds: 5),
    Duration actionBudget = const Duration(seconds: 45),
    Duration heartbeat = const Duration(seconds: 60),
  }) : _db = db,
       _archonHost = archonHost,
       _open = open,
       _close = close,
       _prepareChat = prepareChat,
       _ensureHost = ensureHost,
       _stopHost = stopHost,
       _hostRecords = hostRecords,
       _retryDelay = retryDelay,
       _actionBudget = actionBudget,
       _heartbeat = heartbeat;

  /// The relay over the shared per-host SSH bridges — how the app wires it.
  factory ArchonRelayService.overBridgePool({
    required AdsmBridgePool pool,
    required AppDatabase db,
    required Future<Host?> Function() archonHost,
    ArchonPrepareChat? prepareChat,
    ArchonHostEnsure? ensureHost,
    ArchonHostStop? stopHost,
    ArchonHostRecords? hostRecords,
  }) => ArchonRelayService(
    db: db,
    archonHost: archonHost,
    open: (host) async => _AdsmRelayChannel(await pool.acquire(host)),
    close: (host, channel) async {
      if (channel is _AdsmRelayChannel) {
        await pool.releaseClient(host.id, channel.client);
      }
    },
    prepareChat: prepareChat,
    ensureHost: ensureHost,
    stopHost: stopHost,
    hostRecords: hostRecords,
  );

  final AppDatabase _db;

  /// Where Archon lives right now — re-read on [refreshHost] because Archon
  /// can be moved to another host while the app is open.
  final Future<Host?> Function() _archonHost;

  final ArchonChannelOpen _open;
  final ArchonChannelClose? _close;
  final ArchonPrepareChat? _prepareChat;
  final ArchonHostEnsure? _ensureHost;
  final ArchonHostStop? _stopHost;
  final ArchonHostRecords? _hostRecords;
  final Duration _retryDelay;

  _RelayLink? _link;
  bool _running = false;
  Completer<void> _subscribed = Completer<void>();

  /// Answered call ids, oldest first. Kept so a call redelivered after a
  /// reconnect is not performed (and paid for) a second time.
  final Set<String> _answered = {};
  final Queue<String> _answeredOrder = Queue<String>();
  static const _answeredMemory = 256;

  /// Every action must finish inside the daemon's 60s patience, with room for
  /// the reply to travel back — a late answer is worth less than a fast "no".
  final Duration _actionBudget;

  /// One unreachable host must not eat the whole `agents` budget.
  ///
  /// Hosts are probed in parallel, so this is the wait for the whole sweep
  /// rather than a per-host instalment of it. Sequentially, four hosts could
  /// spend 48s before answering a call Archon only waits 20s for — it was
  /// told "no route" by a relay that was working perfectly.
  static const _perHostTimeout = Duration(seconds: 8);

  /// How often the relay says it is still there. The daemon expires a route
  /// that has gone quiet, because a wedged SSH tunnel keeps accepting writes
  /// long after the app behind it stopped answering — and a route that cannot
  /// be noticed as dead is one Archon's calls keep being handed to.
  final Duration _heartbeat;

  bool get running => _running;

  /// True while the route is live and Archon can actually be served.
  bool get isSubscribed => _link?.channel?.isOpen ?? false;

  /// Completes once the relay subscription is established (again after
  /// [stop]). Lets callers — and tests — wait for a usable route.
  Future<void> get subscribed => _subscribed.future;

  /// Volunteer as Archon's route. Returns without waiting for the handshake:
  /// the link retries on its own, and the app must not stall on a dead host.
  Future<void> start() async {
    _running = true;
    await refreshHost();
  }

  Future<void> stop() async {
    _running = false;
    final link = _link;
    _link = null;
    await link?.close();
    if (_subscribed.isCompleted) _subscribed = Completer<void>();
  }

  /// Point the route at the host Archon currently runs on.
  ///
  /// Archon moving hosts is a normal operation, and the old host's daemon has
  /// no Archon to relay for — so the subscription follows rather than lingers.
  Future<void> refreshHost() async {
    if (!_running) return;
    Host? host;
    try {
      host = await _archonHost();
    } catch (e) {
      SafeLog.d('archon relay host lookup failed', e);
      return;
    }
    if (!_running) return;
    final current = _link;
    if (current != null && current.host.id == host?.id) return;
    _link = null;
    await current?.close();
    if (host == null || !_running) return;
    if (_subscribed.isCompleted) _subscribed = Completer<void>();
    _link = _RelayLink(this, host)..run();
  }

  /// A fresh link to Archon's host: nothing it sends can be a redelivery of
  /// something answered over the old one.
  ///
  /// The dedupe set was never cleared, and the daemon numbered its calls from
  /// `relay-1` on every run — so after a daemon restart the app recognised
  /// every call as one it had already answered, stayed silent, and Archon
  /// reported "No app answered within 60s" with the app connected. The ids
  /// carry a per-run prefix now; this is the other half of it.
  void _onSubscribed() {
    _answered.clear();
    _answeredOrder.clear();
    if (!_subscribed.isCompleted) _subscribed.complete();
  }

  /// One relayed call. Claimed before it runs, so a duplicate delivery is
  /// dropped instead of prompting an agent twice.
  Future<void> _onEvent(_RelayLink link, Map<String, dynamic> params) async {
    if (params['kind']?.toString() != 'archon_request') return;
    final callId = params['callId']?.toString() ?? '';
    // Without a call id there is no one to answer; the daemon never sends one.
    if (callId.isEmpty || !_claim(callId)) return;
    final action = params['action']?.toString() ?? '';
    final raw = params['payload'];
    final payload = raw is Map
        ? Map<String, dynamic>.from(raw)
        : <String, dynamic>{};

    Object? result;
    var ok = true;
    String? error;
    String? message;
    try {
      result = await _perform(action, payload, callId).timeout(_actionBudget);
    } on _RelayRefusal catch (r) {
      ok = false;
      error = r.error;
      message = r.message;
    } on TimeoutException {
      ok = false;
      error = 'timeout';
      message = 'The app could not finish "$action" in time.';
    } catch (e) {
      SafeLog.d('archon relay "$action" failed', e);
      ok = false;
      error = 'failed';
      message = SafeLog.redact('$e');
    }
    await link.reply(
      callId,
      ok: ok,
      result: result,
      error: error,
      message: message,
    );
  }

  /// False when [callId] was already taken on — see [_answered].
  bool _claim(String callId) {
    if (!_answered.add(callId)) return false;
    _answeredOrder.add(callId);
    while (_answeredOrder.length > _answeredMemory) {
      _answered.remove(_answeredOrder.removeFirst());
    }
    return true;
  }

  Future<Object?> _perform(
    String action,
    Map<String, dynamic> payload,
    String callId,
  ) {
    switch (action) {
      case 'routes':
        return _routes();
      case 'agents':
        return _agents();
      case 'connect':
      case 'reconnect':
      case 'forceconnect':
      case 'adsm-off':
        return _hostOp(action, payload);
      case 'read':
        return _read(payload);
      case 'prompt':
        return _prompt(payload, callId);
      default:
        // An older app meeting a newer Archon. Saying so beats timing out:
        // Archon can pick another way round instead of waiting a minute.
        throw _RelayRefusal(
          'unknown_action',
          'This app cannot do "$action". It can do: routes, agents, read, '
              'prompt, connect, reconnect, forceconnect, adsm-off.',
        );
    }
  }

  /// What this route can reach, so Archon knows a host exists before it asks.
  Future<Object?> _routes() async {
    final hosts = await _db.listHosts();
    return {
      'hosts': [
        for (final h in hosts)
          {'hostId': h.id, 'host': h.displayLabel, 'endpoint': h.endpointLabel},
      ],
    };
  }

  /// Every agent on every host this app can see.
  ///
  /// Built from the app's own catalog and enriched with each host's live
  /// `agents.list`, rather than from the hosts alone: an idle chat that no
  /// daemon has a worker for is still an agent Archon can send work to, and a
  /// host that is asleep should cost Archon a stale status, not the answer.
  Future<Object?> _agents() async {
    final hosts = await _db.listHosts();
    final repos = {for (final r in await _db.listRepos()) r.id: r};
    final chats = await _db.listAllChats();
    // The user switches agents on and sets goals in the app, and that was
    // only ever written to the app's own store — so Archon, reading agent
    // records on its host, saw no managed agents and no goals at all. The
    // relay is the only place the two sides meet.
    final briefs = await _db.archonBriefs();

    // In parallel. Sequentially, each host cost up to its own timeout before
    // the next was even tried, so a four-host fleet could not answer inside
    // any budget Archon was willing to wait.
    final perHost = await Future.wait([
      for (final host in hosts) _hostAgents(host, repos, chats, briefs),
    ]);

    return {
      'agents': [for (final h in perHost) ...h.agents],
      'unreachable': [
        for (final h in perHost)
          if (h.unreachable != null) h.unreachable!,
      ],
    };
  }

  /// Every agent on one host: what the app knows, what the host is running,
  /// and what the user allowed Archon to do with it.
  Future<_HostAgents> _hostAgents(
    Host host,
    Map<String, Repo> repos,
    List<Chat> chats,
    Map<String, ArchonBrief> briefs,
  ) async {
    var live = <String, Map<String, dynamic>>{};
    Map<String, Object?>? unreachable;
    // The records are a separate read over SSH, so they go at the same time
    // as the daemon's listing rather than after it.
    final records = _recordsFor(host);
    try {
      live = await _liveAgents(host);
    } catch (e) {
      SafeLog.d('archon relay agents ${host.alias} unreachable', e);
      unreachable = {
        'hostId': host.id,
        'host': host.displayLabel,
        'error': SafeLog.redact('$e'),
      };
    }
    final recorded = await records;

    final agents = <Map<String, Object?>>[];
    for (final chat in chats) {
      final repo = repos[chat.repoId];
      if (repo == null || repo.hostId != host.id) continue;
      final record = recorded[chat.id];
      // `archon done` writes its note onto the host record; the app's own
      // table is what the panel and this listing read, so without bringing it
      // back the agent kept reporting `managed: true` and Archon kept being
      // told it still had work it had already finished.
      final brief = await _reconcileBrief(chat.id, briefs[chat.id], record);
      agents.add(
        _agentEntry(host, chat, repo, live.remove(chat.id), brief, record),
      );
    }
    // Started on the host itself, or on a device this one has not synced
    // with — Archon can still reach it, so it belongs in the list.
    for (final entry in live.entries) {
      final record = recorded[entry.key];
      agents.add({
        'hostId': host.id,
        'host': host.displayLabel,
        'chatId': entry.key,
        'title': record?['title']?.toString() ?? entry.value['cwd']?.toString(),
        'cwd': entry.value['cwd']?.toString(),
        'provider': entry.value['provider']?.toString(),
        'status': entry.value['status']?.toString() ?? 'unknown',
        'live': true,
        'knownToApp': false,
        'permission': _policyOf(record),
        'commandable': _isCommandable(record),
      });
    }
    return _HostAgents(agents, unreachable);
  }

  Map<String, Object?> _agentEntry(
    Host host,
    Chat chat,
    Repo repo,
    Map<String, dynamic>? live,
    ArchonBrief? brief,
    Map<String, dynamic>? record,
  ) => {
    'hostId': host.id,
    'host': host.displayLabel,
    'chatId': chat.id,
    'title': chat.title,
    'cwd': live?['cwd']?.toString() ?? repo.remotePath,
    'repo': repo.name,
    'provider': live?['provider']?.toString() ?? chat.provider.id,
    // A cached status is flagged as such: the host may have moved on since.
    'status': live?['status']?.toString() ?? chat.status.name,
    'live': live != null,
    'knownToApp': true,
    if (live?['lastError'] != null) 'lastError': live?['lastError'].toString(),
    'updatedAt': chat.updatedAt.toIso8601String(),
    'isArchon': chat.id == kArchonChatId,
    // Named the same as the host directory's fields so an agent reads the
    // same whether Archon found it here or on its own host. Without the
    // permission, `elsewhere` agents arrived with no sign of what Archon was
    // allowed to do with them, and it had to prompt one to find out.
    'permission': _policyOf(record),
    'commandable': _isCommandable(record),
    'managed': brief?.isActive ?? false,
    'goal': brief?.hasGoal ?? false ? brief!.goal!.trim() : null,
    'effectiveGoal': brief?.effectiveGoal ?? ArchonBrief.defaultGoal,
    if (brief?.note != null) 'note': brief!.note,
    if (brief?.doneAt != null)
      'doneAt': brief!.doneAt!.toUtc().toIso8601String(),
  };

  /// The agent records on [host], or empty when they cannot be read.
  ///
  /// Empty is the fail-closed answer, not a permissive one: an agent with no
  /// record reads as Ask, exactly as it does on Archon's own host.
  Future<Map<String, Map<String, dynamic>>> _recordsFor(Host host) async {
    final read = _hostRecords;
    if (read == null) return const {};
    try {
      return await read(host).timeout(_perHostTimeout);
    } catch (e) {
      SafeLog.d('archon relay records ${host.alias} unreadable', e);
      return const {};
    }
  }

  /// The user's permission choice for an agent, read the way Archon's own
  /// host side reads it (`directory.policy_of`).
  ///
  /// A record with nothing written down is not a granted one: it predates the
  /// field, and treating that as Allow all would have handed Archon every
  /// agent that existed before the setting did.
  static String _policyOf(Map<String, dynamic>? record) {
    final value = record?['permission_ask'];
    if (value == null) return 'ask';
    final ask = value is bool ? value : value != 0;
    return ask ? 'ask' : 'allow_all';
  }

  static bool _isCommandable(Map<String, dynamic>? record) =>
      _policyOf(record) == 'allow_all';

  /// The recorded choice as the app's own policy type, for the call that
  /// starts a worker — which is also the call that writes it back.
  static PermissionPolicy _permissionOf(Map<String, dynamic>? record) =>
      _isCommandable(record) ? PermissionPolicy.allowAll : PermissionPolicy.ask;

  /// Why Archon will not drive an agent, in the words its host side uses
  /// (`directory.refusal_for`) so the answer reads the same either way.
  static String _refusalFor(String title) =>
      '"$title" is set to Ask, so it needs you to approve each tool. '
      'Switch it to Allow all if you want me to run it.';

  /// Bring `archon done` back from the host record into the app's own table.
  ///
  /// Returns the brief the listing should report.
  Future<ArchonBrief?> _reconcileBrief(
    String chatId,
    ArchonBrief? brief,
    Map<String, dynamic>? record,
  ) async {
    if (record == null) return brief;
    if (record['archon_managed'] == true) return brief;
    final note = record['archon_note']?.toString().trim() ?? '';
    final doneAt = DateTime.tryParse('${record['archon_done_at'] ?? ''}');
    if (note.isEmpty || doneAt == null) return brief;
    // Already reconciled: switched off, with the same note.
    if (brief != null && !brief.enabled && (brief.note?.trim() ?? '') == note) {
      return brief;
    }
    final next =
        (brief ?? ArchonBrief(chatId: chatId, updatedAt: doneAt.toLocal()))
            .copyWith(
              enabled: false,
              note: note,
              doneAt: doneAt.toLocal(),
              updatedAt: doneAt.toLocal(),
            );
    try {
      await _db.saveArchonBrief(next);
    } catch (e) {
      SafeLog.d('archon relay brief reconcile $chatId failed', e);
      return brief;
    }
    return next;
  }

  /// Live worker snapshots on [host], keyed by chat id.
  Future<Map<String, Map<String, dynamic>>> _liveAgents(Host host) async {
    final channel = await _open(host).timeout(_perHostTimeout);
    try {
      final result = await channel.request(
        'agents.list',
        {},
        timeout: _perHostTimeout,
      );
      final raw = result['agents'];
      final out = <String, Map<String, dynamic>>{};
      if (raw is! List) return out;
      for (final item in raw) {
        if (item is! Map) continue;
        final snap = Map<String, dynamic>.from(item);
        final id = snap['chatId']?.toString() ?? '';
        if (id.isNotEmpty) out[id] = snap;
      }
      return out;
    } finally {
      await _release(host, channel);
    }
  }

  /// Give an agent on another host work.
  ///
  /// Gated on the permission the user set for that agent, the same gate
  /// `archon prompt` applies on Archon's own host. Without it, `remote
  /// prompt` was the way around the whole permission system: the relay
  /// prompted an agent on Ask, and starting its worker to do so rewrote the
  /// record to Allow all — so one relayed prompt widened the user's setting
  /// permanently and nothing ever told them.
  Future<Object?> _prompt(Map<String, dynamic> payload, String callId) async {
    final hostId = payload['hostId']?.toString() ?? '';
    final chatId = payload['chatId']?.toString() ?? '';
    final text = payload['text']?.toString() ?? '';
    if (chatId.isEmpty || text.trim().isEmpty) {
      throw const _RelayRefusal(
        'bad_request',
        'A prompt needs a chatId and some text.',
      );
    }
    if (chatId == kArchonChatId) {
      // Archon relaying a prompt to itself is a loop that bills every lap.
      throw const _RelayRefusal(
        'refused',
        'That is Archon\'s own chat — it cannot prompt itself.',
      );
    }

    final chat = await _db.getChat(chatId);
    final host = await _hostFor(hostId, chat);
    if (host == null) {
      throw _RelayRefusal(
        'unknown_host',
        hostId.isEmpty
            ? 'No hostId given, and this app does not know chat $chatId.'
            : 'This app has no host "$hostId".',
      );
    }

    final record = (await _recordsFor(host))[chatId];
    final permission = _permissionOf(record);
    if (permission != PermissionPolicy.allowAll) {
      throw _RelayRefusal(
        'not_permitted',
        _refusalFor(record?['title']?.toString() ?? chat?.title ?? chatId),
      );
    }

    // Every device derives the message from this id, so the prompt Archon
    // sends is one row everywhere rather than one per device that sees it.
    //
    // Derived from the call id rather than random: the daemon hands a call to
    // one app at a time but falls through on a timeout, so the same work can
    // still reach two of them. Two random ids would be two prompts in the
    // agent's chat; one derived id is the host's own repeat guard catching it.
    final target = host;
    final messageId = const Uuid().v5(
      Namespace.url.value,
      'agenthorde/archon-relay/$callId',
    );
    final createdAt = DateTime.now().toUtc().toIso8601String();
    Future<void> send() async {
      final channel = await _open(target).timeout(_perHostTimeout);
      try {
        await channel.request('session.prompt', {
          'chatId': chatId,
          'text': text,
          'userMessageId': messageId,
          'userCreatedAt': createdAt,
        }, timeout: const Duration(seconds: 30));
      } finally {
        await _release(target, channel);
      }
    }

    try {
      await send();
    } catch (e) {
      final prepare = _prepareChat;
      if (chat == null || prepare == null || !_needsWorker(e)) rethrow;
      // The host has no worker for this chat — usual for an agent nobody has
      // opened since the daemon restarted. Start it and deliver once, on the
      // permission the record says the user chose; starting it is what writes
      // that permission back, so anything else would rewrite their setting.
      await prepare(target, chat, permission: permission);
      await send();
    }
    // The host has this turn. Without the marker the app reads the bubble it
    // syncs back as a send that never left the device, and redelivers it.
    try {
      await _db.appendDeliveredUserId(chatId, messageId);
    } catch (e) {
      SafeLog.d('archon relay delivered marker failed', e);
    }
    return {
      'hostId': target.id,
      'host': target.displayLabel,
      'chatId': chatId,
      'messageId': messageId,
      'delivered': true,
    };
  }

  /// Bring a host's ADSM up, or take it down, on Archon's behalf.
  ///
  /// Archon has no credentials for the user's hosts, so a wedged daemon used
  /// to mean waiting for the user to open the app and press Connect. These are
  /// the same operations the app performs itself, not a second implementation.
  ///
  /// - `connect` installs a stale daemon and brings it up.
  /// - `reconnect` is the soft path: it will not restart a daemon mid-chat,
  ///   so it is safe while other agents are working.
  /// - `forceconnect` discards cached readiness and stops the daemon first,
  ///   for a host that is wedged rather than merely out of date.
  /// - `adsm-off` stops it and leaves it off.
  Future<Object?> _hostOp(String action, Map<String, dynamic> payload) async {
    final ensure = _ensureHost;
    final stop = _stopHost;
    if (ensure == null || stop == null) {
      throw _RelayRefusal(
        'unsupported',
        'This app build cannot "$action" a host.',
      );
    }

    final hostId = payload['hostId']?.toString() ?? '';
    if (hostId.isEmpty) {
      throw _RelayRefusal('bad_request', 'A $action needs a hostId.');
    }
    final host = await _db.getHost(hostId);
    if (host == null) {
      throw _RelayRefusal('unknown_host', 'This app has no host "$hostId".');
    }

    // Stopping ADSM on Archon's own host kills the daemon this very call is
    // travelling through — Archon would cut its own line and not be there to
    // notice. Restarting it is the same hole, so both are refused.
    final stopsDaemon = action == 'adsm-off' || action == 'forceconnect';
    if (stopsDaemon) {
      final mine = await _archonHost();
      if (mine != null && mine.id == host.id) {
        throw _RelayRefusal(
          'refused',
          'That is the host Archon runs on — "$action" would stop the daemon '
              'carrying this request. Ask the user to do it from the app.',
        );
      }
    }

    switch (action) {
      case 'connect':
        await ensure(host, upgrade: true, force: false);
      case 'reconnect':
        await ensure(host, upgrade: false, force: false);
      case 'forceconnect':
        await ensure(host, upgrade: true, force: true);
      case 'adsm-off':
        await stop(host);
    }
    return {
      'hostId': host.id,
      'host': host.displayLabel,
      'action': action,
      'done': true,
    };
  }

  /// The host a chat actually lives on.
  ///
  /// Archon may know the chat but guess the host id wrong; the chat's own repo
  /// is authoritative and saves a pointless round trip.
  Future<Host?> _hostFor(String hostId, Chat? chat) async {
    final named = hostId.isEmpty ? null : await _db.getHost(hostId);
    if (named != null) return named;
    if (chat == null) return null;
    final repo = await _db.getRepo(chat.repoId);
    return repo == null ? null : await _db.getHost(repo.hostId);
  }

  /// An agent's recent transcript, from whichever host it lives on.
  ///
  /// Archon could already send a remote agent work but had no way to see what
  /// came back, so taking a chat over meant prompting into the dark — `archon
  /// read` only ever asked the daemon Archon itself runs on, which holds
  /// nothing for a chat on another host.
  ///
  /// The live pull wins; the app's own synced copy is the fallback, so a host
  /// that is asleep costs staleness rather than the whole answer. `source`
  /// always says which one it got: acting on a stale transcript is a different
  /// risk from acting on a live one, and Archon should be able to tell.
  Future<Object?> _read(Map<String, dynamic> payload) async {
    final chatId = payload['chatId']?.toString() ?? '';
    if (chatId.isEmpty) {
      throw const _RelayRefusal('bad_request', 'A read needs a chatId.');
    }
    final limit = (int.tryParse('${payload['limit'] ?? ''}') ?? 40).clamp(
      1,
      400,
    );

    final chat = await _db.getChat(chatId);
    final host = await _hostFor(payload['hostId']?.toString() ?? '', chat);
    if (host == null) {
      throw _RelayRefusal(
        'unknown_host',
        'This app does not know which host chat $chatId lives on.',
      );
    }

    Map<String, Object?> envelope(String source, int count) => {
      'hostId': host.id,
      'host': host.displayLabel,
      'chatId': chatId,
      'title': chat?.title,
      'source': source,
      'count': count,
    };

    String? stale;
    try {
      final channel = await _open(host).timeout(_perHostTimeout);
      try {
        final result = await channel.request('transcript.pull', {
          'chatId': chatId,
          'limit': limit,
        }, timeout: _perHostTimeout);
        final messages = _transcriptRows(result['messages']);
        if (messages.isNotEmpty) {
          return {...envelope('host', messages.length), 'messages': messages};
        }
        // Reaching the host and finding nothing is a real answer about the
        // host, not a failure — but the app may still hold the history, so
        // it is worth looking before reporting an empty chat.
        stale = 'the host has no stored transcript for that chat';
      } finally {
        await _release(host, channel);
      }
    } catch (e) {
      SafeLog.d('archon relay read ${host.alias} live pull failed', e);
      stale = SafeLog.redact('$e');
    }

    final local = await _db.listRecentMessages(chatId, limit: limit);
    return {
      ...envelope('app', local.length),
      'staleBecause': stale,
      'messages': [
        for (final m in local)
          {
            'id': m.id,
            'role': m.role.name,
            'text': m.content,
            'createdAt': m.createdAt.toUtc().toIso8601String(),
          },
      ],
    };
  }

  /// Normalise a host transcript into the shape Archon reads, so a live pull
  /// and the app's own copy are indistinguishable to whatever consumes them.
  List<Map<String, Object?>> _transcriptRows(Object? raw) {
    if (raw is! List) return const [];
    final out = <Map<String, Object?>>[];
    for (final item in raw) {
      if (item is! Map) continue;
      final row = Map<String, dynamic>.from(item);
      out.add({
        'id': row['id']?.toString(),
        'role': row['role']?.toString(),
        'text': (row['content'] ?? row['text'])?.toString(),
        'createdAt': (row['createdAt'] ?? row['created_at'])?.toString(),
      });
    }
    return out;
  }

  /// True when the host refused because the worker cannot be reached — no
  /// worker at all, or one that lost its transport or session.
  bool _needsWorker(Object error) => agentNeedsReensure(error);

  Future<void> _release(Host host, ArchonRelayChannel channel) async {
    final close = _close;
    if (close == null) return;
    try {
      await close(host, channel);
    } catch (e) {
      SafeLog.d('archon relay release ${host.alias} failed', e);
    }
  }
}

/// One host's slice of the agent listing, so the hosts can be probed at once
/// and still be reported in a stable order.
class _HostAgents {
  _HostAgents(this.agents, this.unreachable);

  final List<Map<String, Object?>> agents;

  /// Why this host could not be reached, or null when it could.
  final Map<String, Object?>? unreachable;
}

/// A call this app will not or cannot make, phrased for Archon to read.
class _RelayRefusal implements Exception {
  const _RelayRefusal(this.error, this.message);

  final String error;
  final String message;

  @override
  String toString() => '$error: $message';
}

/// The relay subscription to Archon's host, reconnecting with backoff.
class _RelayLink {
  _RelayLink(this.owner, this.host);

  final ArchonRelayService owner;
  final Host host;

  ArchonRelayChannel? channel;
  StreamSubscription<Map<String, dynamic>>? _sub;
  bool _closed = false;
  Completer<void>? _wake;

  Future<void> run() async {
    var backoff = owner._retryDelay;
    while (!_closed) {
      ArchonRelayChannel? c;
      try {
        c = await owner._open(host);
        if (_closed) {
          await owner._release(host, c);
          return;
        }
        channel = c;
        _sub = c.events.listen((params) {
          if (params['method'] == 'closed') return;
          unawaited(
            owner._onEvent(this, params).catchError((Object e) {
              SafeLog.d('archon relay event failed ${host.alias}', e);
            }),
          );
        });
        await c.request('session.subscribe', {'relay': true});
        owner._onSubscribed();
        backoff = owner._retryDelay;
        // Then say it again, on a timer, for as long as the link lives. The
        // daemon drops a route that has gone quiet; without this the app
        // would be dropped mid-conversation, and with no heartbeat at all a
        // wedged tunnel could never be told apart from a healthy one.
        var ended = false;
        unawaited(c.done.whenComplete(() => ended = true));
        while (!_closed && !ended && c.isOpen) {
          await Future.any([c.done, _sleep(owner._heartbeat)]);
          if (_closed || ended || !c.isOpen) break;
          await c.request('session.subscribe', {'relay': true});
        }
      } catch (e) {
        SafeLog.d('archon relay ${host.alias} unavailable', e);
      }
      await _sub?.cancel();
      _sub = null;
      channel = null;
      if (c != null) await owner._release(host, c);
      if (_closed) return;
      await _sleep(backoff);
      final next = backoff * 2;
      backoff = next > const Duration(minutes: 5)
          ? const Duration(minutes: 5)
          : next;
    }
  }

  /// Wait [d] (or until [close]); null waits only for [close].
  Future<void> _sleep(Duration? d) {
    final wake = _wake = Completer<void>();
    Timer? t;
    if (d != null) {
      t = Timer(d, () {
        if (!wake.isCompleted) wake.complete();
      });
    }
    return wake.future.whenComplete(() => t?.cancel());
  }

  Future<void> reply(
    String callId, {
    required bool ok,
    Object? result,
    String? error,
    String? message,
  }) async {
    final c = channel;
    // The route died mid-call. The daemon's own timeout covers this, and
    // nothing here can reach Archon any more.
    if (c == null || !c.isOpen) return;
    try {
      await c.request('archon.reply', {
        'callId': callId,
        'ok': ok,
        'result': ?result,
        'error': ?error,
        'message': ?message,
      }, timeout: const Duration(seconds: 20));
    } catch (e) {
      SafeLog.d('archon reply $callId failed', e);
    }
  }

  Future<void> close() async {
    _closed = true;
    final wake = _wake;
    if (wake != null && !wake.isCompleted) wake.complete();
    await _sub?.cancel();
    _sub = null;
  }
}

/// The real channel: a borrowed [AdsmClient] on the shared bridge.
class _AdsmRelayChannel implements ArchonRelayChannel {
  _AdsmRelayChannel(this.client);

  final AdsmClient client;

  @override
  Stream<Map<String, dynamic>> get events => client.events;

  @override
  bool get isOpen => client.isOpen;

  @override
  Future<void> get done => client.done;

  @override
  Future<Map<String, dynamic>> request(
    String method,
    Map<String, dynamic> params, {
    Duration timeout = const Duration(seconds: 60),
  }) => client.request(method, params, timeout: timeout);
}
