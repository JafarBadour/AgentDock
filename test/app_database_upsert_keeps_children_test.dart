// Upserting a chat used to empty it. `INSERT OR REPLACE` is a delete plus an
// insert in SQLite, and with foreign keys on the delete cascades to the
// chat's messages — so every status bump wiped local history, a reconnect
// never kept what the host handed over, and a second device opened an empty
// transcript. The same held one level up: replacing a repo or host took every
// chat under it, messages included.
import 'dart:io';

import 'package:agentplantation/data/local/app_database.dart';
import 'package:agentplantation/data/models/agent_provider.dart';
import 'package:agentplantation/data/models/chat.dart';
import 'package:agentplantation/data/models/chat_message.dart';
import 'package:agentplantation/data/models/host.dart';
import 'package:agentplantation/data/models/repo.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  final now = DateTime.utc(2026, 12, 14, 12);
  final host = Host(
    id: 'host',
    alias: 'host',
    hostname: 'example.com',
    username: 'u',
    createdAt: now,
  );
  final repo = Repo(
    id: 'repo',
    hostId: 'host',
    name: 'repo',
    remotePath: '/repo',
    createdAt: now,
  );
  final chat = Chat(
    id: 'chat',
    repoId: 'repo',
    title: 'chat',
    provider: AgentProvider.claude,
    createdAt: now,
    updatedAt: now,
  );

  // One file per test: an in-memory path is shared within the isolate.
  Future<AppDatabase> fresh() async {
    final dir = await Directory.systemTemp.createTemp('agenthorde-upsert');
    addTearDown(() => dir.delete(recursive: true));
    return AppDatabase(overridePath: p.join(dir.path, 'a.db'));
  }

  Future<AppDatabase> seeded() async {
    final db = await fresh();
    await db.upsertHost(host);
    await db.upsertRepo(repo);
    await db.upsertChat(chat);
    for (var i = 0; i < 3; i++) {
      await db.insertMessage(
        ChatMessage(
          id: 'm$i',
          chatId: 'chat',
          role: i.isEven ? MessageRole.user : MessageRole.assistant,
          content: 'message $i',
          createdAt: now.add(Duration(minutes: i)),
        ),
      );
    }
    expect(await db.countMessages('chat'), 3);
    return db;
  }

  test('a status bump on the chat keeps its messages', () async {
    final db = await seeded();
    await db.upsertChat(chat.copyWith(status: ChatStatus.running));
    expect(await db.countMessages('chat'), 3);
    expect((await db.getChat('chat'))?.status, ChatStatus.running);
  });

  test('re-upserting the repo keeps the chats and their messages', () async {
    final db = await seeded();
    await db.upsertRepo(repo);
    expect(await db.getChat('chat'), isNotNull);
    expect(await db.countMessages('chat'), 3);
  });

  test('re-upserting the host keeps everything under it', () async {
    final db = await seeded();
    await db.upsertHost(host);
    expect(await db.getChat('chat'), isNotNull);
    expect(await db.countMessages('chat'), 3);
  });

  test('a first upsert still inserts', () async {
    final db = await fresh();
    await db.upsertHost(host);
    await db.upsertRepo(repo);
    await db.upsertChat(chat);
    expect(await db.getChat('chat'), isNotNull);
  });
}
