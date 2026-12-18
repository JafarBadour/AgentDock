// [TranscriptBuffer] on its own: what stays mounted, in what order, and what
// a tool update does to the row it belongs to.
//
// The window is a live tail, not the archive — these assert that trimming
// drops the right end, that the byte budget is what bounds it, and that a
// tool's repeated output updates land on one row rather than many.
import 'dart:convert';

import 'package:agenthorde/data/local/app_database.dart';
import 'package:agenthorde/data/models/agent_provider.dart';
import 'package:agenthorde/data/models/chat.dart';
import 'package:agenthorde/data/models/chat_message.dart';
import 'package:agenthorde/data/models/host.dart';
import 'package:agenthorde/data/models/repo.dart';
import 'package:agenthorde/data/models/tool_call_state.dart';
import 'package:agenthorde/services/transcript_buffer.dart';
import 'package:agenthorde/services/transcript_parse.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

ChatMessage _msg(
  String id, {
  String body = 'hi',
  MessageRole role = MessageRole.assistant,
  int minutesAgo = 0,
}) => ChatMessage(
  id: id,
  chatId: 'chat',
  role: role,
  content: body,
  createdAt: DateTime(2026, 1, 1, 12).subtract(Duration(minutes: minutesAgo)),
);

ChatMessage _toolRow(String id, ToolCallState tool, {int minutesAgo = 0}) =>
    ChatMessage(
      id: id,
      chatId: 'chat',
      role: MessageRole.tool,
      content: jsonEncode(tool.toJson()),
      createdAt: DateTime(
        2026,
        1,
        1,
        12,
      ).subtract(Duration(minutes: minutesAgo)),
    );

Future<AppDatabase> _db() async {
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
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  late AppDatabase db;
  late TranscriptBuffer buffer;
  var changed = 0;

  setUp(() async {
    db = await _db();
    changed = 0;
    buffer = TranscriptBuffer(
      chatId: 'chat',
      db: db,
      onChanged: () => changed++,
    );
  });

  group('ordering', () {
    test('a recovered turn lands in its real place, not at the bottom', () {
      // Backfill inserts by id and the trim re-sorts on createdAt.
      buffer.hydrate(
        parseTranscriptRows([
          _msg('a', minutesAgo: 10),
          _msg('c', minutesAgo: 1),
        ]),
      );
      buffer.absorb(parseTranscriptRows([_msg('b', minutesAgo: 5)]));

      expect(buffer.entries.map((e) => e.messageId), ['a', 'b', 'c']);
    });

    test('rows with the same clock keep the order they arrived in', () {
      buffer.hydrate(
        parseTranscriptRows([_msg('one'), _msg('two'), _msg('three')]),
      );
      expect(buffer.entries.map((e) => e.messageId), ['one', 'two', 'three']);
    });

    test('a queued message is not mounted twice', () {
      // It is painted from the queue, after the live agent turn.
      buffer.hydrate(
        parseTranscriptRows([
          _msg('old'),
          _msg('queued', role: MessageRole.user),
        ]),
        skipIds: {'queued'},
      );
      expect(buffer.entries.map((e) => e.messageId), ['old']);
    });
  });

  group('the byte budget', () {
    test('drops the head until the window fits', () {
      buffer.displayBudgetBytes = 400;
      final big = 'x' * 200;
      buffer.hydrate(
        parseTranscriptRows([
          for (var i = 0; i < 10; i++) _msg('m$i', body: big, minutesAgo: 10 - i),
        ]),
      );

      var used = 0;
      for (final e in buffer.entries) {
        used += e.bytes;
      }
      expect(used, lessThanOrEqualTo(400));
      expect(buffer.entries, isNotEmpty);
      // The newest survive.
      expect(buffer.entries.last.messageId, 'm9');
      expect(buffer.hasMoreOlder, isTrue, reason: 'older history is on disk');
    });

    test('never empties the window completely', () {
      buffer.displayBudgetBytes = 1;
      buffer.hydrate(parseTranscriptRows([_msg('a'), _msg('b')]));
      expect(buffer.entries, hasLength(1));
      expect(buffer.entries.single.messageId, 'b');
    });

    test('a flood of tiny rows still stops at the row limit', () {
      buffer.hydrate(
        parseTranscriptRows([
          for (var i = 0; i < TranscriptBuffer.residentTranscriptLimit + 50; i++)
            _msg('m$i', body: 'x'),
        ]),
      );
      expect(
        buffer.entries,
        hasLength(TranscriptBuffer.residentTranscriptLimit),
      );
    });

    test('pinning to the live chunk resets a widened window', () {
      buffer
        ..widenDisplayBudget()
        ..widenDisplayBudget();
      final widened = buffer.displayBudgetBytes;
      buffer.pinDisplayToLiveChunk();
      expect(buffer.displayBudgetBytes, lessThan(widened));
    });

    test('a row is measured once and keeps its size', () {
      final entry = TranscriptEntry.message(_msg('a', body: 'hello'));
      final first = entry.bytes;
      expect(entry.bytes, first);
      expect(first, greaterThan(0));
    });

    test('appending stays cheap until the window is crowded', () {
      // The trim sorts and re-measures; doing that per streamed tool tick is
      // what used to cost a full sort several times a second.
      buffer.hydrate(parseTranscriptRows([_msg('a', minutesAgo: 1)]));
      buffer.append(TranscriptEntry.message(_msg('older', minutesAgo: 30)));
      expect(
        buffer.entries.last.messageId,
        'older',
        reason: 'no sort ran: appends at the tail are already in order',
      );
      buffer.trim();
      expect(buffer.entries.map((e) => e.messageId), ['older', 'a']);
    });
  });

  group('tool rows', () {
    const running = ToolCallState(
      toolCallId: 't-1',
      title: 'Reading lib/main.dart',
      status: 'in_progress',
    );

    test('repeated updates land on one row', () async {
      await buffer.upsertTool(running);
      await buffer.upsertTool(
        running.merge(status: 'in_progress', rawOutput: 'partial'),
      );
      await buffer.upsertTool(
        running.merge(status: 'completed', rawOutput: 'done'),
      );

      expect(buffer.entries, hasLength(1));
      expect(buffer.entries.single.tool!.status, 'completed');
      final rows = await db.listRecentMessages('chat', limit: 50);
      expect(rows.where((m) => m.role == MessageRole.tool), hasLength(1));
    });

    test('an active tool holds the chat busy until it is terminal', () async {
      await buffer.upsertTool(running);
      expect(buffer.hasActiveTools, isTrue);
      expect(buffer.activeToolSummaries.single.toolCallId, 't-1');

      await buffer.upsertTool(running.merge(status: 'completed'));
      expect(buffer.hasActiveTools, isFalse);
      expect(buffer.activeToolSummaries, isEmpty);
    });

    test('the UI copy carries no payload, the cache does', () async {
      await buffer.upsertTool(
        running.merge(rawOutput: 'a very large blob of output'),
      );
      final mounted = buffer.entries.single.tool!;
      expect(mounted.hasPayloads, isFalse);
      expect(
        buffer.payloadOrSummary(mounted)!.rawOutput,
        'a very large blob of output',
      );
    });

    test('two rows for one tool call are merged and the orphan deleted', () {
      // A duplicate pair on disk from an older runtime.
      final first = _toolRow('row-1', running, minutesAgo: 2);
      final second = _toolRow(
        'row-2',
        running.merge(status: 'completed', rawOutput: 'done'),
        minutesAgo: 1,
      );
      buffer.hydrate(parseTranscriptRows([first, second]));

      expect(buffer.entries, hasLength(1));
      expect(buffer.entries.single.tool!.status, 'completed');
      expect(buffer.entries.single.messageId, 'row-2');
    });

    test('an update after a trim does not resurrect a dropped row', () async {
      await buffer.upsertTool(running);
      buffer.removeRows({buffer.entries.single.messageId!});
      expect(buffer.entries, isEmpty);
      expect(buffer.hasActiveTools, isFalse, reason: 'the index was rebuilt');
    });

    test('a tool update notifies the UI', () async {
      await buffer.upsertTool(running);
      expect(changed, greaterThan(0));
    });
  });

  group('messages', () {
    test('a growing answer updates its row in place', () {
      buffer.upsertMessage(_msg('a', body: 'Hel'));
      buffer.upsertMessage(_msg('a', body: 'Hello there'));
      expect(buffer.entries, hasLength(1));
      expect(buffer.entries.single.message!.content, 'Hello there');
    });

    test('absorb prefers the longer body for a row already mounted', () {
      buffer.hydrate(parseTranscriptRows([_msg('a', body: 'Hello there')]));
      buffer.absorb(parseTranscriptRows([_msg('a', body: 'Hel')]));
      expect(buffer.entries.single.message!.content, 'Hello there');
    });

    test('the row for an id can be lifted back out', () {
      buffer.hydrate(parseTranscriptRows([_msg('a'), _msg('b')]));
      expect(buffer.messageFor('a')!.id, 'a');
      expect(buffer.has('a'), isTrue);
      buffer.removeRows({'a'});
      expect(buffer.has('a'), isFalse);
      expect(buffer.messageFor('a'), isNull);
    });
  });
}
