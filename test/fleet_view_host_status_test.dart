// The agents list derived "working" from an in-memory runtime alone, so a
// chat nobody had opened on this device read idle while its agent was
// running — and so did every chat whose bridge had just died. The host was
// already saying otherwise on the digest link; nothing stored it.
import 'package:agenthorde/data/local/app_database.dart';
import 'package:agenthorde/data/models/agent_provider.dart';
import 'package:agenthorde/data/models/chat.dart';
import 'package:agenthorde/data/models/host.dart';
import 'package:agenthorde/data/models/repo.dart';
import 'package:agenthorde/features/agents/agent_row_activity.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

Chat _chat({
  ChatStatus status = ChatStatus.idle,
  DateTime? statusAt,
  DateTime? updatedAt,
}) => Chat(
  id: 'chat',
  repoId: 'repo',
  title: 'chat',
  provider: AgentProvider.claude,
  status: status,
  statusAt: statusAt,
  createdAt: DateTime.utc(2026),
  updatedAt: updatedAt ?? DateTime.utc(2026),
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  group('the row with no runtime', () {
    test('reads the host status rather than assuming idle', () {
      final activity = AgentRowActivity.of(
        null,
        chat: _chat(status: ChatStatus.running, statusAt: DateTime.now()),
      );
      expect(activity.working, isTrue);
      expect(
        activity.hostStatusAge,
        isNull,
        reason: 'a fresh push is presented as the current state',
      );
    });

    test('says how old the host status is once it is not fresh', () {
      final activity = AgentRowActivity.of(
        null,
        chat: _chat(
          status: ChatStatus.running,
          statusAt: DateTime.now().subtract(const Duration(minutes: 4)),
        ),
      );
      expect(activity.working, isTrue);
      expect(activity.hostStatusAge!.inMinutes, 4);
      expect(hostStatusAsOf(activity.hostStatusAge!), 'as of 4m ago');
    });

    test('a host that never said when is shown without a claim', () {
      final activity = AgentRowActivity.of(
        null,
        chat: _chat(status: ChatStatus.running),
      );
      expect(activity.working, isTrue);
      expect(activity.hostStatusAge, isNull);
    });

    test('idle, dead and error rows stay quiet', () {
      for (final status in [
        ChatStatus.idle,
        ChatStatus.dead,
        ChatStatus.error,
      ]) {
        final activity = AgentRowActivity.of(
          null,
          chat: _chat(status: status, statusAt: DateTime.now()),
        );
        expect(activity.working, isFalse, reason: status.name);
      }
    });

    test('with no chat either it is the shared idle value', () {
      expect(AgentRowActivity.of(null), same(AgentRowActivity.idle));
      expect(AgentRowActivity.fromHost(null), same(AgentRowActivity.idle));
    });

    testWidgets('and the builder paints it', (tester) async {
      AgentRowActivity? seen;
      await tester.pumpWidget(
        MaterialApp(
          home: AgentRowActivityBuilder(
            runtime: null,
            chat: _chat(status: ChatStatus.running, statusAt: DateTime.now()),
            builder: (context, activity) {
              seen = activity;
              return const SizedBox.shrink();
            },
          ),
        ),
      );
      expect(seen!.working, isTrue);
    });
  });

  group('the stored status', () {
    test('round-trips the host word and when it was said', () async {
      final db = AppDatabase(overridePath: inMemoryDatabasePath);
      final now = DateTime.utc(2026);
      await db.upsertHost(
        Host(
          id: 'host',
          alias: 'host',
          hostname: 'example.com',
          username: 'test',
          createdAt: now,
        ),
      );
      await db.upsertRepo(
        Repo(
          id: 'repo',
          hostId: 'host',
          name: 'repo',
          remotePath: '/repo',
          createdAt: now,
        ),
      );
      await db.upsertChat(_chat(updatedAt: now));

      final at = DateTime.utc(2026, 12, 18, 9, 30);
      await db.updateChatStatus('chat', ChatStatus.running, asOf: at);

      final stored = (await db.getChat('chat'))!;
      expect(stored.status, ChatStatus.running);
      expect(stored.statusAt?.toUtc(), at);
      // A status beat must not touch the activity clock the list sorts by.
      expect(stored.updatedAt.toUtc(), now);

      // And it survives a round trip through the model, so an upsert from
      // anywhere else does not quietly drop the freshness.
      await db.upsertChat(stored);
      expect((await db.getChat('chat'))!.statusAt?.toUtc(), at);
    });

    test('a plain status with no stamp still reads', () {
      final decoded = decodeChatStatus('running');
      expect(decoded.status, ChatStatus.running);
      expect(decoded.at, isNull);
      expect(decodeChatStatus(null).status, ChatStatus.idle);
      expect(decodeChatStatus('nonsense@bad').status, ChatStatus.idle);
      expect(decodeChatStatus('running@bad').at, isNull);
    });
  });
}
