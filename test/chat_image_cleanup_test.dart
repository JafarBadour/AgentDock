// `chat_images/<chatId>/` was never deleted: on a phone it is the one
// directory in the app that only ever grows, and deleting the chat left every
// picked image behind for the life of the install.
import 'dart:io';

import 'package:agenthorde/data/local/app_database.dart';
import 'package:agenthorde/data/models/agent_provider.dart';
import 'package:agenthorde/data/models/chat.dart';
import 'package:agenthorde/data/models/host.dart';
import 'package:agenthorde/data/models/prompt_image.dart';
import 'package:agenthorde/data/models/repo.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  late Directory docs;

  setUp(() {
    docs = Directory.systemTemp.createTempSync('chat-image-cleanup');
    addTearDown(() => docs.deleteSync(recursive: true));
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/path_provider'),
          (call) async => docs.path,
        );
  });

  Directory imageDir(String chatId) =>
      Directory(p.join(docs.path, 'chat_images', chatId))
        ..createSync(recursive: true);

  test('deleting a chat removes its images', () async {
    final db = AppDatabase(overridePath: inMemoryDatabasePath);
    addTearDown(() async => (await db.database).close());
    await db.upsertHost(
      Host(
        id: 'h1',
        alias: 'box',
        hostname: 'box.example',
        username: 'u',
        createdAt: DateTime.now(),
      ),
    );
    await db.upsertRepo(
      Repo(
        id: 'r1',
        hostId: 'h1',
        name: 'app',
        remotePath: '/srv/app',
        createdAt: DateTime.now(),
      ),
    );
    await db.upsertChat(
      Chat(
        id: 'c1',
        repoId: 'r1',
        title: 'Agent',
        provider: AgentProvider.claude,
        createdAt: DateTime.now(),
        updatedAt: DateTime.now(),
      ),
    );
    final dir = imageDir('c1');
    File(p.join(dir.path, 'shot.png')).writeAsStringSync('x');

    await db.deleteChat('c1');

    expect(dir.existsSync(), isFalse);
  });

  test('the sweep drops directories with no chat row', () async {
    final live = imageDir('live');
    final orphan = imageDir('orphan');
    File(p.join(orphan.path, 'old.png')).writeAsStringSync('x');

    final removed = await ChatImageCodec.sweepOrphanImageDirs({'live'});

    expect(removed, 1);
    expect(live.existsSync(), isTrue);
    expect(orphan.existsSync(), isFalse);
  });

  test('a chat id that is a path is never acted on', () async {
    // The id reaches here from a host record.
    final secrets = Directory(p.join(docs.path, 'secrets'))
      ..createSync(recursive: true);
    await ChatImageCodec.deleteChatImages('../secrets');
    expect(secrets.existsSync(), isTrue);
  });
}
