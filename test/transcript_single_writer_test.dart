// `~/.agentdock/messages/<chat>.jsonl` had three writers: the daemon's worker,
// `transcript.sync` from any device, and this service's own `cat >>` / `cat >`
// over SSH, coordinated by nothing. The raw writer is gone — everything the app
// puts in a host transcript now goes through `transcript.sync`, which merges by
// id under the host's per-chat lock. These cover what that has to keep doing:
// never shell out to write the file, never send a message still waiting in the
// outbound queue, and leave the chat for the next flush when the host is down.
import 'dart:convert';
import 'dart:io';

import 'package:agenthorde/data/local/app_database.dart';
import 'package:agenthorde/data/models/agent_provider.dart';
import 'package:agenthorde/data/models/chat.dart';
import 'package:agenthorde/data/models/chat_message.dart';
import 'package:agenthorde/data/models/host.dart';
import 'package:agenthorde/data/models/repo.dart';
import 'package:agenthorde/data/secure/secure_store.dart';
import 'package:agenthorde/services/agentdock_service.dart';
import 'package:agenthorde/services/ssh_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _FakeSsh extends SshService {
  _FakeSsh(super.secureStore, super.db);

  final commands = <String>[];

  /// Thrown by every `exec` — a host that is switched off or unreachable.
  bool offline = false;

  @override
  Future<String> remoteHomeDirectory(Host host) async => '/home/u';

  @override
  Future<String> exec(
    Host host,
    String command, {
    Duration timeout = const Duration(seconds: 12),
    List<int>? input,
  }) async {
    if (offline) throw const SocketException('host unreachable');
    commands.add(command);
    return '';
  }
}

ChatMessage _msg(
  String id, {
  MessageRole role = MessageRole.user,
  String content = 'hello',
  required DateTime at,
}) => ChatMessage(
  id: id,
  chatId: 'chat',
  role: role,
  content: content,
  createdAt: at,
);

void main() {
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  late AppDatabase db;
  late _FakeSsh ssh;
  late AgentDockService dock;
  late Host host;
  late List<({String chatId, List<ChatMessage> rows})> synced;

  setUp(() async {
    db = AppDatabase(overridePath: inMemoryDatabasePath);
    ssh = _FakeSsh(SecureStore(), db);
    dock = AgentDockService(ssh, db);
    synced = [];
    dock.syncTranscript = (h, chatId, rows) async {
      synced.add((chatId: chatId, rows: rows));
    };
    host = Host(
      id: 'h1',
      alias: 'box',
      hostname: 'box.example',
      username: 'u',
      createdAt: DateTime.utc(2026),
    );
    await db.upsertHost(host);
    await db.upsertRepo(
      Repo(
        id: 'r1',
        hostId: 'h1',
        name: 'app',
        remotePath: '/srv/app',
        createdAt: DateTime.utc(2026),
      ),
    );
    await db.upsertChat(
      Chat(
        id: 'chat',
        repoId: 'r1',
        title: 'chat',
        provider: AgentProvider.claude,
        createdAt: DateTime.utc(2026),
        updatedAt: DateTime.utc(2026),
      ),
    );
  });

  tearDown(() async => (await db.database).close());

  Future<void> seedTranscript(int count) async {
    final base = DateTime.utc(2026, 12, 18, 10);
    for (var i = 0; i < count; i++) {
      await db.insertMessage(
        _msg(
          'm$i',
          role: i.isEven ? MessageRole.user : MessageRole.assistant,
          content: 'turn $i',
          at: base.add(Duration(seconds: i)),
        ),
      );
    }
  }

  group('the raw transcript writer is gone', () {
    test('a push shells out for the agent record and nothing else', () async {
      await seedTranscript(3);

      await dock.pushChatById('chat');

      expect(
        ssh.commands.where((c) => c.contains('messages/chat.jsonl')),
        isEmpty,
        reason: 'the transcript file must only be written by the daemon',
      );
      expect(
        ssh.commands.where((c) => c.contains('wc -l')),
        isEmpty,
        reason: 'nothing counts the host\'s lines any more',
      );
      expect(
        ssh.commands.where((c) => c.contains('agents/chat.json')),
        isNotEmpty,
        reason: 'the catalog record is this service\'s own file',
      );
    });

    test('the rows go to transcript.sync instead', () async {
      await seedTranscript(3);

      await dock.pushChatById('chat');

      expect(synced, hasLength(1));
      expect(synced.single.chatId, 'chat');
      expect(synced.single.rows.map((m) => m.id), ['m0', 'm1', 'm2']);
    });

    test('only the newest window is offered, not the whole archive', () async {
      // Re-uploading everything would drag rows the host deliberately moved to
      // `messages/archive/` straight back into the live file.
      await seedTranscript(AgentDockService.transcriptSyncRows + 25);

      await dock.pushChatById('chat');

      expect(
        synced.single.rows,
        hasLength(AgentDockService.transcriptSyncRows),
      );
      expect(synced.single.rows.last.id, 'm${AgentDockService.transcriptSyncRows + 24}');
    });

    test('a live runtime syncs its own tail, so the push does not', () async {
      await seedTranscript(3);
      dock.hostOwnsTranscript = (_) => true;

      await dock.pushChatById('chat');

      expect(synced, isEmpty);
      expect(
        ssh.commands.where((c) => c.contains('agents/chat.json')),
        isNotEmpty,
        reason: 'the record still has to reach the other devices',
      );
    });
  });

  group('a message still waiting in the outbound queue', () {
    // Pushing one into the host transcript makes the runtime's reconcile read
    // it back as already delivered and drop it: the message disappears,
    // unanswered, while the chat shows it as sent.
    test('is never handed to transcript.sync', () async {
      await seedTranscript(3);
      final queued = _msg(
        'queued',
        content: 'and now the tests',
        // Relative to now: a queued row older than the 24 h recovery window
        // is retired before the push, which is correct and not what this
        // test is about. A fixed date here went stale four days later.
        at: DateTime.now().toUtc().subtract(const Duration(minutes: 50)),
      );
      await db.insertMessage(queued);
      await db.setOutboundQueue('chat', [queued]);

      await dock.pushChatById('chat');

      expect(synced.single.rows.map((m) => m.id), ['m0', 'm1', 'm2']);
    });

    test('does not hold back the turns recorded after it', () async {
      // The old append path cut the slice at the queued row because its
      // watermark doubled as a SQL offset. `transcript.sync` merges by id, so
      // the rows around a queued one can travel without it.
      final base = DateTime.now().toUtc().subtract(const Duration(hours: 1));
      final queued = _msg('queued', content: 'later', at: base);
      await db.insertMessage(queued);
      await db.insertMessage(
        _msg(
          'after',
          role: MessageRole.assistant,
          content: 'answer to something earlier',
          at: base.add(const Duration(seconds: 1)),
        ),
      );
      await db.setOutboundQueue('chat', [queued]);

      await dock.pushChatById('chat');

      expect(synced.single.rows.map((m) => m.id), ['after']);
    });

    test('withoutQueued returns the same list when nothing is queued', () {
      final messages = [
        _msg('m1', at: DateTime.utc(2026)),
        _msg('m2', at: DateTime.utc(2026)),
      ];
      expect(AgentDockService.withoutQueued(messages, const {}), same(messages));
    });
  });

  group('a host that cannot be reached', () {
    test('leaves the chat dirty for the next flush, and never falls back to '
        'writing the file', () async {
      await seedTranscript(2);
      ssh.offline = true;

      await dock.pushChatById('chat');

      expect(synced, isEmpty);
      expect(ssh.commands, isEmpty);

      // Nothing was lost: the rows are still in SQLite, and the retry lands
      // once the host answers.
      ssh.offline = false;
      await dock.flushPendingPushes();

      expect(synced, hasLength(1));
      expect(synced.single.rows.map((m) => m.id), ['m0', 'm1']);
    });

    test('a transcript.sync that fails is retried, record and all', () async {
      await seedTranscript(2);
      var attempts = 0;
      dock.syncTranscript = (h, chatId, rows) async {
        attempts++;
        if (attempts == 1) throw StateError('bridge closed');
        synced.add((chatId: chatId, rows: rows));
      };

      await dock.pushChatById('chat');
      expect(synced, isEmpty);

      await dock.flushPendingPushes();
      expect(attempts, 2);
      expect(synced, hasLength(1));
    });
  });

  group('the dedupe rule shared with the host', () {
    // One rule, two implementations: `mergeMessages` here and
    // `transcript._upsert_messages_locked` there. While they disagreed,
    // answering "yes" twice was one bubble on the phone and two on the host.
    late Map<String, dynamic> fixture;

    setUp(() {
      fixture =
          jsonDecode(
                File('test/fixtures/transcript_dedupe.json').readAsStringSync(),
              )
              as Map<String, dynamic>;
    });

    ChatMessage fromFixture(Object? raw) => ChatMessage.fromMap({
      ...Map<String, Object?>.from(raw! as Map),
      'chat_id': 'chat',
    });

    test('the host copy of the fixture is identical', () {
      expect(
        File('host/adsm/tests/fixtures/transcript_dedupe.json')
            .readAsBytesSync(),
        File('test/fixtures/transcript_dedupe.json').readAsBytesSync(),
        reason: 'both suites must be asserting the same rule',
      );
    });

    test('both sides reach the fixture\'s expected transcript', () async {
      for (final raw in fixture['existing'] as List) {
        await db.insertMessage(fromFixture(raw));
      }

      await db.mergeMessages('chat', [
        for (final raw in fixture['incoming'] as List) fromFixture(raw),
      ]);

      expect(
        (await db.listMessages('chat')).map((m) => m.id).toList(),
        fixture['expectedIds'],
      );
    });
  });
}
