// The host pushes where every chat stands every 10 s. The app used to ask,
// with an `agents.list` poll that a busy turn could starve — and then closed
// the bridge for it.
import 'dart:async';
import 'dart:convert';

import 'package:agenthorde/data/models/host.dart';
import 'package:agenthorde/services/adsm_client.dart';
import 'package:agenthorde/services/cursor_acp_service.dart';
import 'package:flutter_test/flutter_test.dart';

Host _host() => Host(
  id: 'h1',
  alias: 'colibri',
  hostname: 'colibri.example',
  username: 'test',
  createdAt: DateTime.utc(2026),
);

HostTick _tick(List<Map<String, Object?>> chats, {DateTime? at}) =>
    HostTick.parse({
      'build': '0.7.20',
      'uptimeSec': 42,
      'chats': chats,
    }, at: at)!;

void main() {
  group('parsing', () {
    test('a tick carries build, uptime and one entry per chat', () {
      final tick = _tick([
        {
          'chatId': 'c1',
          'status': 'running',
          'lastEventAgeSec': 4,
          'turnId': 'turn-7',
          'seq': 19,
        },
        {'chatId': 'c2', 'status': 'idle', 'lastEventAgeSec': 900},
      ]);
      expect(tick.build, '0.7.20');
      expect(tick.uptime, const Duration(seconds: 42));
      expect(tick.chats, hasLength(2));
      final c1 = tick.forChat('c1')!;
      expect(c1.status, 'running');
      expect(c1.sinceLastEvent, const Duration(seconds: 4));
      expect(c1.turnId, 'turn-7');
      expect(c1.seq, 19);
      expect(tick.forChat('c2')!.sinceLastEvent, const Duration(minutes: 15));
      expect(tick.forChat('nope'), isNull);
    });

    test('a daemon too old to say something leaves it unknown', () {
      final tick = _tick([
        {'chatId': 'c1', 'status': 'RUNNING'},
      ]);
      final c1 = tick.forChat('c1')!;
      expect(c1.status, 'running', reason: 'case is not the wire contract');
      expect(c1.lastEventAgeSec, isNull);
      expect(c1.sinceLastEvent, isNull);
      expect(c1.turnId, isNull);
    });

    test('junk is dropped, not guessed at', () {
      expect(HostTick.parse(const {'chats': 'not a list'}), isNull);
      expect(HostChatTick.parse(const {'status': 'running'}), isNull);
      expect(HostChatTick.parse(const {'chatId': 'c1'}), isNull);
      expect(HostChatTick.parse('nope'), isNull);
      final tick = _tick([
        {'chatId': 'c1', 'status': 'idle'},
        {'chatId': '', 'status': 'idle'},
      ]);
      expect(tick.chats.keys, ['c1']);
    });

    test('the client surfaces a tick off the wire', () async {
      final out = StreamController<List<int>>();
      addTearDown(out.close);
      final client = AdsmClient.overStreams(out.stream, const Stream.empty());
      final seen = <HostTick>[];
      client.ticks.listen(seen.add);

      out.add(
        utf8.encode(
          '${jsonEncode({
            'method': 'tick',
            'params': {
              'build': '0.7.20',
              'chats': [
                {'chatId': 'c1', 'status': 'running', 'lastEventAgeSec': 2},
              ],
            },
          })}\n',
        ),
      );
      await Future<void>.delayed(const Duration(milliseconds: 20));

      expect(seen, hasLength(1));
      expect(seen.single.forChat('c1')!.status, 'running');
      expect(client.lastTick.value?.forChat('c1')?.status, 'running');
      await client.close();
    });
  });

  group('a session folding in the host truth', () {
    late StreamController<List<int>> out;
    late AdsmClient client;
    late AdsmSession session;
    late List<AcpUpdate> updates;

    setUp(() {
      out = StreamController<List<int>>();
      client = AdsmClient.overStreams(out.stream, const Stream.empty());
      session = AdsmSession.forTesting(
        host: _host(),
        chatId: 'c1',
        client: client,
      );
      updates = [];
      session.updates.listen(updates.add);
    });

    tearDown(() async {
      if (!out.isClosed) await out.close();
    });

    Future<void> settle() =>
        Future<void>.delayed(const Duration(milliseconds: 10));

    test('a status change is published once', () async {
      session.applyTick(
        _tick([
          {'chatId': 'c1', 'status': 'running', 'lastEventAgeSec': 3},
        ]),
      );
      await settle();
      expect(session.daemonStatus, 'running');
      expect(session.hostTick?.sinceLastEvent, const Duration(seconds: 3));
      expect(
        updates.where((u) => u.kind == AcpUpdateKind.daemonStatus).length,
        1,
      );

      // Same status, same minute: nothing is republished. Re-emitting running
      // every beat rebuilt every row in the agents list.
      updates.clear();
      session.applyTick(
        _tick([
          {'chatId': 'c1', 'status': 'running', 'lastEventAgeSec': 13},
        ]),
      );
      await settle();
      expect(updates, isEmpty);
    });

    test('a running the host cannot back is re-published as it ages', () async {
      session.applyTick(
        _tick([
          {'chatId': 'c1', 'status': 'running', 'lastEventAgeSec': 5},
        ]),
      );
      await settle();
      updates.clear();

      // The runtime decides what counts as too old; the session's job is to
      // keep telling it how old, which it does once a minute.
      session.applyTick(
        _tick([
          {'chatId': 'c1', 'status': 'running', 'lastEventAgeSec': 1800},
        ]),
      );
      await settle();
      final status = updates.firstWhere(
        (u) => u.kind == AcpUpdateKind.daemonStatus,
      );
      expect(status.text, 'running');
      expect(status.hostIdleFor, const Duration(minutes: 30));
    });

    test('a chat the host stopped carrying reads idle, once', () async {
      session.applyTick(
        _tick([
          {'chatId': 'c1', 'status': 'running', 'lastEventAgeSec': 1},
        ]),
      );
      await settle();
      updates.clear();

      // Worker finished or was reaped: it is simply not in the tick.
      session.applyTick(_tick(const []));
      await settle();
      expect(session.daemonStatus, 'idle');
      expect(
        updates.map((u) => u.kind),
        containsAllInOrder([AcpUpdateKind.daemonStatus, AcpUpdateKind.activity]),
      );

      updates.clear();
      session.applyTick(_tick(const []));
      await settle();
      expect(updates, isEmpty, reason: 'already idle — nothing moved');
    });

    test('another chat on the same bridge is ignored', () async {
      session.applyTick(
        _tick([
          {'chatId': 'c2', 'status': 'running', 'lastEventAgeSec': 1},
        ]),
      );
      await settle();
      expect(session.daemonStatus, isNull);
      expect(session.hostTick, isNull);
      expect(updates, isEmpty);
    });
  });
}
