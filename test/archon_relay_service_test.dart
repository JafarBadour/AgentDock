import 'dart:async';
import 'dart:io';

import 'package:agenthorde/data/local/app_database.dart';
import 'package:agenthorde/data/models/agent_mode.dart';
import 'package:agenthorde/data/models/agent_provider.dart';
import 'package:agenthorde/data/models/archon_brief.dart';
import 'package:agenthorde/data/models/chat.dart';
import 'package:agenthorde/data/models/chat_message.dart';
import 'package:agenthorde/data/models/host.dart';
import 'package:agenthorde/data/models/repo.dart';
import 'package:agenthorde/services/archon_relay_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

/// A stand-in for the ADSM bridge: records what the relay asked the host to
/// do, and lets a test push the events the daemon would have pushed.
class _FakeChannel implements ArchonRelayChannel {
  final _events = StreamController<Map<String, dynamic>>.broadcast();
  final _done = Completer<void>();
  final _waiters = <String, Completer<Map<String, dynamic>>>{};

  /// Every `request` made, in order.
  final calls = <(String, Map<String, dynamic>)>[];

  /// Per-method answers; a method with no handler answers `{}`.
  final handlers =
      <String, Future<Map<String, dynamic>> Function(Map<String, dynamic>)>{};

  bool open = true;

  @override
  Stream<Map<String, dynamic>> get events => _events.stream;

  @override
  bool get isOpen => open;

  @override
  Future<void> get done => _done.future;

  @override
  Future<Map<String, dynamic>> request(
    String method,
    Map<String, dynamic> params, {
    Duration timeout = const Duration(seconds: 60),
  }) {
    calls.add((method, params));
    _waiters.remove(method)?.complete(params);
    final handler = handlers[method];
    return handler == null
        ? Future.value(<String, dynamic>{})
        : handler(params);
  }

  List<Map<String, dynamic>> paramsFor(String method) => [
    for (final c in calls)
      if (c.$1 == method) c.$2,
  ];

  /// The params of the next (or already made) [method] call.
  Future<Map<String, dynamic>> nextCall(String method) {
    final made = paramsFor(method);
    if (made.isNotEmpty) return Future.value(made.last);
    return (_waiters[method] ??= Completer<Map<String, dynamic>>()).future;
  }

  void push(Map<String, dynamic> event) => _events.add(event);

  void dispose() {
    if (!_done.isCompleted) _done.complete();
    _events.close();
  }
}

Map<String, dynamic> _request(
  String callId,
  String action, [
  Map<String, dynamic> payload = const {},
]) => {
  'chatId': '',
  'seq': 0,
  'kind': 'archon_request',
  'callId': callId,
  'action': action,
  'payload': payload,
};

Host _host(String id) => Host(
  id: id,
  alias: 'host-$id',
  hostname: '$id.example',
  username: 'me',
  createdAt: DateTime.utc(2026, 9, 30),
);

Chat _chat(String id, String repoId) => Chat(
  id: id,
  repoId: repoId,
  title: 'chat $id',
  provider: AgentProvider.claude,
  createdAt: DateTime.utc(2026, 9, 30),
  updatedAt: DateTime.utc(2026, 9, 30),
);

void main() {
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  late AppDatabase db;
  late Map<String, _FakeChannel> channels;
  late _FakeChannel archonChannel;
  late List<(Host, Chat, PermissionPolicy)> prepared;
  late List<String> hostOps;

  /// The agent records each host keeps, keyed by host then chat id. The
  /// permission the user chose lives here and nowhere else.
  late Map<String, Map<String, Map<String, dynamic>>> records;

  /// Hosts whose records were asked for, in the order they were asked.
  late List<String> recordReads;

  /// Hosts a and b, each with one repo and one chat; only a is reachable
  /// unless a test adds b to [channels].
  setUp(() async {
    final dir = await Directory.systemTemp.createTemp('archon-relay');
    addTearDown(() => dir.delete(recursive: true));
    db = AppDatabase(overridePath: p.join(dir.path, 'relay.db'));
    for (final id in ['a', 'b']) {
      await db.upsertHost(_host(id));
      await db.upsertRepo(
        Repo(
          id: 'repo-$id',
          hostId: id,
          name: 'repo $id',
          remotePath: '/srv/$id',
          createdAt: DateTime.utc(2026, 9, 30),
        ),
      );
      await db.upsertChat(_chat('chat-$id', 'repo-$id'));
    }
    archonChannel = _FakeChannel();
    channels = {'a': archonChannel};
    prepared = [];
    hostOps = [];
    recordReads = [];
    // Both agents are on Allow all unless a test says otherwise — that is the
    // only state in which Archon may drive them at all.
    records = {
      for (final id in ['a', 'b'])
        id: {
          'chat-$id': {
            'id': 'chat-$id',
            'title': 'chat $id',
            'permission_ask': false,
          },
        },
    };
    addTearDown(() {
      for (final c in channels.values) {
        c.dispose();
      }
    });
  });

  Future<ArchonRelayService> startRelay({
    Duration actionBudget = const Duration(seconds: 45),
    Duration retryDelay = const Duration(seconds: 5),
    Duration heartbeat = const Duration(seconds: 60),
    bool withPrepare = true,
    bool withHostControl = true,
    bool withRecords = true,
    Future<void> Function(Host host)? beforeRecords,
  }) async {
    final service = ArchonRelayService(
      db: db,
      archonHost: () async => _host('a'),
      open: (host) async {
        final channel = channels[host.id];
        if (channel == null) throw StateError('no route to ${host.alias}');
        return channel;
      },
      prepareChat: withPrepare
          ? (host, chat, {required permission}) async =>
                prepared.add((host, chat, permission))
          : null,
      ensureHost: withHostControl
          ? (host, {required bool upgrade, bool force = false}) async =>
                hostOps.add('ensure:${host.id}:upgrade=$upgrade:force=$force')
          : null,
      stopHost: withHostControl
          ? (host) async => hostOps.add('stop:${host.id}')
          : null,
      hostRecords: withRecords
          ? (host) async {
              recordReads.add(host.id);
              if (beforeRecords != null) await beforeRecords(host);
              return records[host.id] ?? const {};
            }
          : null,
      actionBudget: actionBudget,
      retryDelay: retryDelay,
      heartbeat: heartbeat,
    );
    addTearDown(service.stop);
    await service.start();
    await service.subscribed.timeout(const Duration(seconds: 5));
    return service;
  }

  /// The single reply the relay sent, failing if it sent none.
  Future<Map<String, dynamic>> reply() => archonChannel
      .nextCall('archon.reply')
      .timeout(const Duration(seconds: 5));

  test('volunteers as a route rather than a chat subscriber', () async {
    await startRelay();
    expect(archonChannel.paramsFor('session.subscribe'), [
      {'relay': true},
    ]);
  });

  test('answers a relayed call', () async {
    await startRelay();
    archonChannel.push(_request('relay-1', 'routes'));

    final answer = await reply();
    expect(answer['callId'], 'relay-1');
    expect(answer['ok'], isTrue);
    final hosts = (answer['result'] as Map)['hosts'] as List;
    expect(hosts.map((h) => (h as Map)['hostId']), containsAll(['a', 'b']));
  });

  test('connect brings a host up, installing a stale daemon', () async {
    await startRelay();
    archonChannel.push(_request('relay-h1', 'connect', {'hostId': 'b'}));

    expect((await reply())['ok'], isTrue);
    expect(hostOps, ['ensure:b:upgrade=true:force=false']);
  });

  test('reconnect is the soft path and never restarts a busy daemon', () async {
    // Other agents work through that daemon; a reconnect that restarts it
    // was the reconnect loop this flag exists to prevent.
    await startRelay();
    archonChannel.push(_request('relay-h2', 'reconnect', {'hostId': 'b'}));

    expect((await reply())['ok'], isTrue);
    expect(hostOps, ['ensure:b:upgrade=false:force=false']);
  });

  test('forceconnect stops a wedged daemon before bringing it back', () async {
    await startRelay();
    archonChannel.push(_request('relay-h3', 'forceconnect', {'hostId': 'b'}));

    expect((await reply())['ok'], isTrue);
    expect(hostOps, ['ensure:b:upgrade=true:force=true']);
  });

  test('adsm-off stops a host and says what it did', () async {
    await startRelay();
    archonChannel.push(_request('relay-h4', 'adsm-off', {'hostId': 'b'}));

    final answer = await reply();
    expect(answer['ok'], isTrue);
    expect((answer['result'] as Map)['action'], 'adsm-off');
    expect(hostOps, ['stop:b']);
  });

  test('refuses to stop the daemon carrying the request', () async {
    // Host a is where Archon runs; stopping it cuts the line this very call
    // travels on, and Archon would not be there to notice it had.
    await startRelay();
    archonChannel.push(_request('relay-h5', 'adsm-off', {'hostId': 'a'}));

    final answer = await reply();
    expect(answer['ok'], isFalse);
    expect(answer['error'], 'refused');
    expect(hostOps, isEmpty);
  });

  test('refuses forceconnect on its own host too', () async {
    // Same hole by the back door: forceconnect stops the daemon first.
    await startRelay();
    archonChannel.push(_request('relay-h6', 'forceconnect', {'hostId': 'a'}));

    final answer = await reply();
    expect(answer['ok'], isFalse);
    expect(answer['error'], 'refused');
    expect(hostOps, isEmpty);
  });

  test('a host op for an unknown host is refused, not guessed at', () async {
    await startRelay();
    archonChannel.push(_request('relay-h7', 'connect', {'hostId': 'ghost'}));

    final answer = await reply();
    expect(answer['ok'], isFalse);
    expect(answer['error'], 'unknown_host');
    expect(hostOps, isEmpty);
  });

  test('says so when the build cannot drive hosts at all', () async {
    await startRelay(withHostControl: false);
    archonChannel.push(_request('relay-h8', 'connect', {'hostId': 'b'}));

    final answer = await reply();
    expect(answer['ok'], isFalse);
    expect(answer['error'], 'unsupported');
  });

  test('remote agents carry the goal the user set in the app', () async {
    // The toggle and goal live in the app's own store; Archon reads agent
    // records on its host, which never carry them. The relay is the only
    // place the two meet, so without this Archon sees no managed agents.
    await db.saveArchonBrief(
      ArchonBrief(
        chatId: 'chat-b',
        enabled: true,
        goal: 'verify his results and rerun the experiments',
        updatedAt: DateTime.utc(2026, 10, 6),
      ),
    );
    await startRelay();
    archonChannel.push(_request('relay-g1', 'agents'));

    final answer = await reply();
    final agents = (answer['result'] as Map)['agents'] as List;
    final b = agents.firstWhere((a) => (a as Map)['chatId'] == 'chat-b') as Map;
    expect(b['managed'], isTrue);
    expect(b['goal'], 'verify his results and rerun the experiments');
    expect(b['effectiveGoal'], 'verify his results and rerun the experiments');

    // An agent nobody switched on is still listed, just not managed.
    final a = agents.firstWhere((x) => (x as Map)['chatId'] == 'chat-a') as Map;
    expect(a['managed'], isFalse);
    expect(a['goal'], isNull);
    // Without a goal of its own it still has something to work toward.
    expect(a['effectiveGoal'], ArchonBrief.defaultGoal);
  });

  test('reads a remote agent live from the host it lives on', () async {
    final hostB = _FakeChannel();
    channels['b'] = hostB;
    hostB.handlers['transcript.pull'] = (params) async => {
      'messages': [
        {
          'id': 'm1',
          'role': 'user',
          'content': 'run wave 2',
          'createdAt': '2026-10-05T23:40:00Z',
        },
        {
          'id': 'm2',
          'role': 'assistant',
          'content': 'queued tier 2',
          'createdAt': '2026-10-05T23:41:00Z',
        },
      ],
    };
    await startRelay();
    archonChannel.push(
      _request('relay-r1', 'read', {'hostId': 'b', 'chatId': 'chat-b'}),
    );

    final answer = await reply();
    expect(answer['ok'], isTrue);
    final result = answer['result'] as Map;
    expect(result['source'], 'host');
    expect(result['hostId'], 'b');
    expect(result['count'], 2);
    final messages = result['messages'] as List;
    expect((messages.first as Map)['text'], 'run wave 2');
    expect((messages.last as Map)['role'], 'assistant');
    // The host decides the slice, so the limit has to reach it.
    expect(hostB.paramsFor('transcript.pull').single['chatId'], 'chat-b');
  });

  test('falls back to the app copy when the host cannot be reached', () async {
    // chat-b lives on host b, which has no channel in this test.
    await db.insertMessage(
      ChatMessage(
        id: 'local-1',
        chatId: 'chat-b',
        role: MessageRole.assistant,
        content: 'what the app last synced',
        createdAt: DateTime.utc(2026, 10, 5, 23, 30),
      ),
    );
    await startRelay();
    archonChannel.push(
      _request('relay-r2', 'read', {'hostId': 'b', 'chatId': 'chat-b'}),
    );

    final answer = await reply();
    // A sleeping host should cost staleness, not the whole answer.
    expect(answer['ok'], isTrue);
    final result = answer['result'] as Map;
    expect(result['source'], 'app');
    expect(result['staleBecause'], isNotNull);
    expect((result['messages'] as List).single, containsPair(
      'text',
      'what the app last synced',
    ));
  });

  test('finds the host from the chat when Archon names the wrong one', () async {
    final hostB = _FakeChannel();
    channels['b'] = hostB;
    hostB.handlers['transcript.pull'] = (params) async => {
      'messages': [
        {'id': 'm1', 'role': 'assistant', 'content': 'here'},
      ],
    };
    await startRelay();
    // Archon knows the chat but guesses a host id that does not exist.
    archonChannel.push(
      _request('relay-r3', 'read', {'hostId': 'nope', 'chatId': 'chat-b'}),
    );

    final answer = await reply();
    expect(answer['ok'], isTrue);
    expect((answer['result'] as Map)['hostId'], 'b');
  });

  test('a read without a chatId is refused, not guessed at', () async {
    await startRelay();
    archonChannel.push(_request('relay-r4', 'read', {'hostId': 'b'}));

    final answer = await reply();
    expect(answer['ok'], isFalse);
    expect(answer['error'], 'bad_request');
  });

  test(
    'refuses an unknown action instead of leaving Archon to time out',
    () async {
      await startRelay();
      archonChannel.push(_request('relay-7', 'teleport'));

      final answer = await reply();
      expect(answer['callId'], 'relay-7');
      expect(answer['ok'], isFalse);
      expect(answer['error'], 'unknown_action');
      expect(answer['message'], contains('teleport'));
    },
  );

  test('ignores events that are not relayed calls', () async {
    await startRelay();
    archonChannel.push({'chatId': 'chat-a', 'seq': 1, 'kind': 'status'});
    archonChannel.push({'method': 'closed'});
    await Future<void>.delayed(const Duration(milliseconds: 50));

    expect(archonChannel.paramsFor('archon.reply'), isEmpty);
  });

  test('one unreachable host does not sink the agent list', () async {
    // Only host a answers; b is not in [channels], so opening it throws.
    archonChannel.handlers['agents.list'] = (_) async => {
      'agents': [
        {'chatId': 'chat-a', 'status': 'running', 'cwd': '/srv/a/live'},
        {'chatId': 'stray', 'status': 'idle'},
      ],
    };
    await startRelay();
    archonChannel.push(_request('relay-2', 'agents'));

    final answer = await reply();
    expect(answer['ok'], isTrue, reason: 'b being down is not a failed call');
    final result = answer['result'] as Map;
    final agents = (result['agents'] as List).cast<Map>();
    final byChat = {for (final a in agents) a['chatId']: a};

    expect(byChat['chat-a']!['live'], isTrue);
    expect(byChat['chat-a']!['status'], 'running');
    expect(byChat['chat-a']!['cwd'], '/srv/a/live');
    // Known to the app, unreachable right now: still an agent Archon can see.
    expect(byChat['chat-b']!['hostId'], 'b');
    expect(byChat['chat-b']!['live'], isFalse);
    // Running on the host but never seen by this app.
    expect(byChat['stray']!['knownToApp'], isFalse);

    final unreachable = (result['unreachable'] as List).cast<Map>();
    expect(unreachable.map((u) => u['hostId']), ['b']);
  });

  test('answers within its budget when a host stops responding', () async {
    // A host that accepts the call and never answers is the worst case: the
    // relay must give up first, or Archon's own timeout fires with nothing.
    archonChannel.handlers['agents.list'] = (_) =>
        Completer<Map<String, dynamic>>().future;
    await startRelay(actionBudget: const Duration(milliseconds: 80));
    archonChannel.push(_request('relay-3', 'agents'));

    final answer = await reply();
    expect(answer['ok'], isFalse);
    expect(answer['error'], 'timeout');
  });

  test('answers a call exactly once even if it is delivered twice', () async {
    await startRelay();
    archonChannel.push(_request('relay-4', 'routes'));
    archonChannel.push(_request('relay-4', 'routes'));
    await reply();
    await Future<void>.delayed(const Duration(milliseconds: 80));

    expect(archonChannel.paramsFor('archon.reply').length, 1);
  });

  test('sends a prompt to the named host', () async {
    final hostB = _FakeChannel();
    channels['b'] = hostB;
    await startRelay();
    archonChannel.push(
      _request('relay-5', 'prompt', {
        'hostId': 'b',
        'chatId': 'chat-b',
        'text': 'ship it',
      }),
    );

    final sent = await hostB
        .nextCall('session.prompt')
        .timeout(const Duration(seconds: 5));
    expect(sent['chatId'], 'chat-b');
    expect(sent['text'], 'ship it');
    // Carries an id so every device stores the prompt as one message.
    expect(sent['userMessageId'], isNotEmpty);

    final answer = await reply();
    expect(answer['ok'], isTrue);
    expect((answer['result'] as Map)['delivered'], isTrue);
    expect((answer['result'] as Map)['hostId'], 'b');
    expect(archonChannel.paramsFor('session.prompt'), isEmpty);
  });

  test('starts a worker that is not running, then delivers once', () async {
    final hostB = _FakeChannel();
    channels['b'] = hostB;
    var attempts = 0;
    hostB.handlers['session.prompt'] = (_) async {
      if (++attempts == 1) {
        throw StateError('unknown chatId — call agents.ensure first');
      }
      return {'accepted': true};
    };
    await startRelay();
    archonChannel.push(
      _request('relay-6', 'prompt', {
        'hostId': 'b',
        'chatId': 'chat-b',
        'text': 'wake up',
      }),
    );

    final answer = await reply();
    expect(answer['ok'], isTrue);
    expect(attempts, 2);
    expect(prepared.map((e) => (e.$1.id, e.$2.id, e.$3)), [
      ('b', 'chat-b', PermissionPolicy.allowAll),
    ]);
  });

  test('restarts a worker whose FIFO is cold, then delivers once', () async {
    // An idle-stopped worker still exists, so the host does not say "unknown
    // chatId" — it says the FIFO is not attached and asks for the chat to be
    // reopened. Only an ensure can restate cwd/binary, and the relay holds
    // them, so this must recover rather than surface as a failed delivery.
    final hostB = _FakeChannel();
    channels['b'] = hostB;
    var attempts = 0;
    hostB.handlers['session.prompt'] = (_) async {
      if (++attempts == 1) {
        throw StateError(
          'FIFO not attached: FIFO not attached — reopen this chat to '
          'reconnect the agent',
        );
      }
      return {'accepted': true};
    };
    await startRelay();
    archonChannel.push(
      _request('relay-7', 'prompt', {
        'hostId': 'b',
        'chatId': 'chat-b',
        'text': 'wake up',
      }),
    );

    final answer = await reply();
    expect(answer['ok'], isTrue);
    expect(attempts, 2);
    expect(prepared.map((e) => (e.$1.id, e.$2.id, e.$3)), [
      ('b', 'chat-b', PermissionPolicy.allowAll),
    ]);
  });

  test('reports a prompt that cannot be delivered', () async {
    // b has no route at all, and nothing must be invented on its behalf.
    await startRelay();
    archonChannel.push(
      _request('relay-8', 'prompt', {
        'hostId': 'b',
        'chatId': 'chat-b',
        'text': 'hello',
      }),
    );

    final answer = await reply();
    expect(answer['ok'], isFalse);
    expect(answer['error'], 'failed');
    expect(answer['message'], contains('host-b'));
    expect(prepared, isEmpty);
  });

  test('refuses a prompt for a host it has never seen', () async {
    await startRelay();
    archonChannel.push(
      _request('relay-9', 'prompt', {
        'hostId': 'zz',
        'chatId': 'nobody',
        'text': 'hello',
      }),
    );

    final answer = await reply();
    expect(answer['ok'], isFalse);
    expect(answer['error'], 'unknown_host');
  });

  test('routes a prompt by the chat when the hostId is wrong', () async {
    final hostB = _FakeChannel();
    channels['b'] = hostB;
    await startRelay();
    archonChannel.push(
      _request('relay-10', 'prompt', {
        'hostId': '',
        'chatId': 'chat-b',
        'text': 'ship it',
      }),
    );

    await hostB.nextCall('session.prompt').timeout(const Duration(seconds: 5));
    expect((await reply())['ok'], isTrue);
  });

  test('refuses an empty prompt', () async {
    await startRelay();
    archonChannel.push(
      _request('relay-11', 'prompt', {
        'hostId': 'a',
        'chatId': 'chat-a',
        'text': '   ',
      }),
    );

    final answer = await reply();
    expect(answer['error'], 'bad_request');
    expect(archonChannel.paramsFor('session.prompt'), isEmpty);
  });

  test('refuses to let Archon prompt itself', () async {
    await startRelay();
    archonChannel.push(
      _request('relay-12', 'prompt', {
        'hostId': 'a',
        'chatId': 'archon',
        'text': 'do it again',
      }),
    );

    final answer = await reply();
    expect(answer['error'], 'refused');
    expect(archonChannel.paramsFor('session.prompt'), isEmpty);
  });

  test('stops listening once the route is given up', () async {
    final service = await startRelay();
    await service.stop();
    archonChannel.push(_request('relay-13', 'routes'));
    await Future<void>.delayed(const Duration(milliseconds: 80));

    expect(service.running, isFalse);
    expect(archonChannel.paramsFor('archon.reply'), isEmpty);
  });

  test('refuses to prompt an agent the user set to Ask', () async {
    // The relay was the way around the whole permission system: it prompted
    // an agent on Ask, and starting its worker to do so rewrote the record to
    // Allow all — so one relayed prompt widened the user's own choice
    // permanently and nothing ever told them.
    final hostB = _FakeChannel();
    channels['b'] = hostB;
    records['b']!['chat-b']!['permission_ask'] = true;
    await startRelay();
    archonChannel.push(
      _request('relay-p1', 'prompt', {
        'hostId': 'b',
        'chatId': 'chat-b',
        'text': 'deploy it',
      }),
    );

    final answer = await reply();
    expect(answer['ok'], isFalse);
    expect(answer['error'], 'not_permitted');
    // The same words Archon's own host side uses, so the answer reads the
    // same whichever side refused.
    expect(answer['message'], contains('is set to Ask'));
    expect(answer['message'], contains('Switch it to Allow all'));
    expect(hostB.paramsFor('session.prompt'), isEmpty);
    expect(prepared, isEmpty);
  });

  test('refuses an agent with nothing recorded, rather than assuming', () async {
    // A record predating the setting is not a granted permission. Treating
    // it as Allow all would have handed Archon every agent that existed
    // before the field did.
    final hostB = _FakeChannel();
    channels['b'] = hostB;
    records['b']!.remove('chat-b');
    await startRelay();
    archonChannel.push(
      _request('relay-p2', 'prompt', {
        'hostId': 'b',
        'chatId': 'chat-b',
        'text': 'go on then',
      }),
    );

    final answer = await reply();
    expect(answer['error'], 'not_permitted');
    expect(hostB.paramsFor('session.prompt'), isEmpty);
  });

  test('a build that cannot read records drives nothing', () async {
    // Fail closed: with no way to tell what the user chose, the answer is no.
    final hostB = _FakeChannel();
    channels['b'] = hostB;
    await startRelay(withRecords: false);
    archonChannel.push(
      _request('relay-p3', 'prompt', {
        'hostId': 'b',
        'chatId': 'chat-b',
        'text': 'ship it',
      }),
    );

    expect((await reply())['error'], 'not_permitted');
    expect(hostB.paramsFor('session.prompt'), isEmpty);
  });

  test('the prompt id is derived from the call, not rolled', () async {
    // The daemon hands a call to one app at a time but falls through on a
    // timeout, so the same work can still reach two of them. Two random ids
    // would be two prompts in the agent's chat; one derived id is the host's
    // own repeat guard catching it.
    final hostB = _FakeChannel();
    channels['b'] = hostB;
    await startRelay();
    archonChannel.push(
      _request('relay-same', 'prompt', {
        'hostId': 'b',
        'chatId': 'chat-b',
        'text': 'ship it',
      }),
    );
    await reply();
    final first = hostB.paramsFor('session.prompt').single['userMessageId'];

    // A second app, handed the same call id.
    final second = _FakeChannel();
    addTearDown(second.dispose);
    channels['a'] = second;
    archonChannel = second;
    await startRelay();
    second.push(
      _request('relay-same', 'prompt', {
        'hostId': 'b',
        'chatId': 'chat-b',
        'text': 'ship it',
      }),
    );
    await reply();

    expect(hostB.paramsFor('session.prompt').length, 2);
    expect(hostB.paramsFor('session.prompt').last['userMessageId'], first);
  });

  test('a listed agent says what Archon may do with it', () async {
    // `elsewhere` agents arrived with no permission at all, so Archon had to
    // prompt one to find out whether it was allowed to.
    records['b']!['chat-b']!['permission_ask'] = true;
    await startRelay();
    archonChannel.push(_request('relay-perm', 'agents'));

    final answer = await reply();
    final agents = (answer['result'] as Map)['agents'] as List;
    final byChat = {for (final a in agents.cast<Map>()) a['chatId']: a};
    expect(byChat['chat-a']!['permission'], 'allow_all');
    expect(byChat['chat-a']!['commandable'], isTrue);
    expect(byChat['chat-b']!['permission'], 'ask');
    expect(byChat['chat-b']!['commandable'], isFalse);
  });

  test('an agent with no record reads as Ask in the listing too', () async {
    records['a']!.clear();
    await startRelay();
    archonChannel.push(_request('relay-perm2', 'agents'));

    final agents = ((await reply())['result'] as Map)['agents'] as List;
    final a = agents.cast<Map>().firstWhere((x) => x['chatId'] == 'chat-a');
    expect(a['permission'], 'ask');
    expect(a['commandable'], isFalse);
  });

  test('brings `archon done` back from the host record', () async {
    // `archon done` switches the toggle off and leaves its note on the host's
    // agent record; the panel and this listing read the app's own table. So
    // the agent kept reporting managed, with no note, and Archon kept being
    // told it still had work it had already finished.
    await db.saveArchonBrief(
      ArchonBrief(
        chatId: 'chat-a',
        enabled: true,
        goal: 'get CI green',
        updatedAt: DateTime.utc(2026, 10, 6),
      ),
    );
    records['a']!['chat-a']!.addAll({
      'archon_managed': false,
      'archon_note': 'CI green on main since 14:02.',
      'archon_done_at': '2026-10-07T14:05:00Z',
    });
    await startRelay();
    archonChannel.push(_request('relay-done', 'agents'));

    final agents = ((await reply())['result'] as Map)['agents'] as List;
    final a = agents.cast<Map>().firstWhere((x) => x['chatId'] == 'chat-a');
    expect(a['managed'], isFalse);
    expect(a['note'], 'CI green on main since 14:02.');

    // And written down, so the Archon tab agrees with what Archon reported.
    final brief = await db.archonBrief('chat-a');
    expect(brief!.enabled, isFalse);
    expect(brief.note, 'CI green on main since 14:02.');
    expect(brief.isDone, isTrue);
    // The goal the user typed is kept: it is what the note is about.
    expect(brief.goal, 'get CI green');
  });

  test('a goal still running is left alone', () async {
    await db.saveArchonBrief(
      ArchonBrief(
        chatId: 'chat-a',
        enabled: true,
        goal: 'get CI green',
        updatedAt: DateTime.utc(2026, 10, 6),
      ),
    );
    records['a']!['chat-a']!['archon_managed'] = true;
    await startRelay();
    archonChannel.push(_request('relay-live', 'agents'));

    final agents = ((await reply())['result'] as Map)['agents'] as List;
    final a = agents.cast<Map>().firstWhere((x) => x['chatId'] == 'chat-a');
    expect(a['managed'], isTrue);
    expect((await db.archonBrief('chat-a'))!.enabled, isTrue);
  });

  test('probes every host at once, not one after another', () async {
    // Sequentially, each host cost up to its own timeout before the next was
    // even tried, so a fleet could not answer inside any budget Archon was
    // willing to wait for.
    final hostB = _FakeChannel();
    channels['b'] = hostB;
    final open = <String>[];
    final release = Completer<void>();
    archonChannel.handlers['agents.list'] = (_) async {
      open.add('a');
      await release.future;
      return {'agents': []};
    };
    hostB.handlers['agents.list'] = (_) async {
      open.add('b');
      await release.future;
      return {'agents': []};
    };
    await startRelay();
    archonChannel.push(_request('relay-par', 'agents'));

    for (var i = 0; i < 100 && open.length < 2; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    expect(open, containsAll(['a', 'b']));
    release.complete();
    expect((await reply())['ok'], isTrue);
  });

  test('keeps saying it is still a route', () async {
    // The daemon drops a route that has gone quiet, because a wedged tunnel
    // keeps accepting writes long after the app behind it stopped answering.
    await startRelay(heartbeat: const Duration(milliseconds: 20));
    for (var i = 0; i < 100; i++) {
      if (archonChannel.paramsFor('session.subscribe').length > 2) break;
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    expect(
      archonChannel.paramsFor('session.subscribe').length,
      greaterThan(2),
    );
  });

  test('a call redelivered over a fresh link is answered again', () async {
    // The dedupe set was never cleared and the daemon numbered its calls from
    // `relay-1` on every run, so after a daemon restart the app recognised
    // every call as one it had already answered, stayed silent, and Archon
    // reported "No app answered within 60s" with the app connected.
    await startRelay(retryDelay: const Duration(milliseconds: 10));
    archonChannel.push(_request('relay-1', 'routes'));
    await reply();

    // The bridge dies and the link reconnects onto a fresh channel.
    final next = _FakeChannel();
    addTearDown(next.dispose);
    final dead = archonChannel;
    channels['a'] = next;
    archonChannel = next;
    dead.open = false;
    dead.dispose();
    for (var i = 0; i < 200; i++) {
      if (next.paramsFor('session.subscribe').isNotEmpty) break;
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    expect(next.paramsFor('session.subscribe'), isNotEmpty);

    next.push(_request('relay-1', 'routes'));
    expect((await reply())['callId'], 'relay-1');
  });
}
