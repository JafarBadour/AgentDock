// The delivered-id record lives on the chat row, and chat rows are written
// whole by callers holding a Chat snapshot that knows nothing about it. One
// such write silently emptying it would bring back the re-send on the next
// launch, with nothing in the UI to say why.
import 'package:agentplantation/data/local/app_database.dart';
import 'package:agentplantation/data/models/agent_provider.dart';
import 'package:agentplantation/data/models/chat.dart';
import 'package:agentplantation/data/models/host.dart';
import 'package:agentplantation/data/models/repo.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

Future<AppDatabase> _dbWithChat() async {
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
  await db.upsertChat(
    Chat(
      id: 'chat',
      repoId: 'repo',
      title: 'chat',
      provider: AgentProvider.claude,
      createdAt: now,
      updatedAt: now,
    ),
  );
  return db;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  test('round-trips, newest last', () async {
    final db = await _dbWithChat();
    await db.setDeliveredUserIds('chat', ['a', 'b', 'c']);
    expect(await db.getDeliveredUserIds('chat'), ['a', 'b', 'c']);
    await db.setDeliveredUserIds('chat', []);
    expect(await db.getDeliveredUserIds('chat'), isEmpty);
  });

  test('an unknown chat reads as nothing delivered', () async {
    final db = await _dbWithChat();
    expect(await db.getDeliveredUserIds('nope'), isEmpty);
  });

  test('survives a full-row chat write', () async {
    final db = await _dbWithChat();
    await db.setDeliveredUserIds('chat', ['m-1']);

    // A rename, carrying a Chat snapshot that predates the record.
    final chat = (await db.getChat('chat'))!;
    await db.upsertChat(
      Chat(
        id: chat.id,
        repoId: chat.repoId,
        title: 'renamed',
        provider: chat.provider,
        createdAt: chat.createdAt,
        updatedAt: DateTime.now(),
      ),
    );

    expect((await db.getChat('chat'))!.title, 'renamed');
    expect(await db.getDeliveredUserIds('chat'), ['m-1']);
  });
}
