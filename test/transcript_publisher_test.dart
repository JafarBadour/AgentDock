// What the transcript list is told to paint.
//
// A streaming turn notifies dozens of times a second; almost none of those
// change what the list shows. The fingerprint is what keeps an 800-row list
// from rebuilding on every 4 KiB of tool stdout, and the memo is what keeps
// the blocks from being rebuilt when it does.
import 'package:agenthorde/data/models/chat_message.dart';
import 'package:agenthorde/data/models/tool_call_state.dart';
import 'package:agenthorde/features/agents/transcript_publisher.dart';
import 'package:agenthorde/services/chat_session_runtime.dart';
import 'package:flutter_test/flutter_test.dart';

ChatMessage _msg(String id, MessageRole role, String body, {int minute = 0}) =>
    ChatMessage(
      id: id,
      chatId: 'c1',
      role: role,
      content: body,
      createdAt: DateTime.utc(2026, 12, 18, 9, minute),
    );

TranscriptEntry _user(String id, String body, {int minute = 0}) =>
    TranscriptEntry.message(_msg(id, MessageRole.user, body, minute: minute));

TranscriptEntry _assistant(String id, String body, {int minute = 0}) =>
    TranscriptEntry.message(
      _msg(id, MessageRole.assistant, body, minute: minute),
    );

TranscriptEntry _tool(
  String id, {
  String status = 'in_progress',
  String? output,
}) => TranscriptEntry.tool(
  ToolCallState(
    toolCallId: id,
    title: 'Read',
    kind: 'read',
    status: status,
    locations: ['lib/$id.dart'],
    rawOutput: output,
  ),
  messageId: 'm-$id',
  createdAt: DateTime.utc(2026, 12, 18, 9),
);

class _FakeSource implements TranscriptSource {
  @override
  List<TranscriptEntry> entries = [];

  @override
  List<ChatMessage> outboundQueue = [];

  @override
  String? liveAssistantMessageId;

  @override
  String assistantBuffer = '';

  @override
  String thoughtBuffer = '';

  @override
  bool isWorking = false;

  @override
  Object? pendingPermissionId;
}

void main() {
  late TranscriptPublisher publisher;

  setUp(() {
    publisher = TranscriptPublisher();
    addTearDown(publisher.dispose);
  });

  group('offline', () {
    test('with no session the SQLite tail is what gets painted', () {
      publisher.publish(
        source: null,
        dbEntries: [_user('u1', 'hello'), _assistant('a1', 'hi')],
        hasMoreOlder: true,
        loadingOlder: false,
      );
      final snap = publisher.snapshot.value;
      expect(snap.blocks, hasLength(2));
      expect(snap.streaming, isFalse);
      expect(snap.liveAssistant, isEmpty);
      expect(snap.queued, isEmpty);
      expect(snap.hasMoreOlder, isTrue);
    });

    test('the offline fingerprint is just the row count', () {
      expect(publisher.fingerprintOf(null, dbEntryCount: 7), 'db:7');
      expect(
        publisher.fingerprintOf(null, dbEntryCount: 8),
        isNot(publisher.fingerprintOf(null, dbEntryCount: 7)),
      );
    });
  });

  group('fingerprint', () {
    test('activity with no new content does not change it', () {
      final source = _FakeSource()
        ..entries = [_user('u1', 'go'), _tool('t1', output: 'a' * 100)];
      final before = publisher.fingerprintOf(source, dbEntryCount: 0);

      // 100 more bytes of stdout: same 4 KiB bucket, same picture.
      source.entries = [_user('u1', 'go'), _tool('t1', output: 'a' * 200)];
      expect(publisher.fingerprintOf(source, dbEntryCount: 0), before);
    });

    test('a tool crossing a 4 KiB bucket does change it', () {
      final source = _FakeSource()..entries = [_tool('t1', output: 'a' * 100)];
      final before = publisher.fingerprintOf(source, dbEntryCount: 0);
      source.entries = [_tool('t1', output: 'a' * 5000)];
      expect(
        publisher.fingerprintOf(source, dbEntryCount: 0),
        isNot(before),
      );
    });

    test('a tool finishing changes it even at the same length', () {
      final source = _FakeSource()
        ..entries = [_tool('t1', status: 'in_progress', output: 'x')];
      final before = publisher.fingerprintOf(source, dbEntryCount: 0);
      source.entries = [_tool('t1', status: 'completed', output: 'x')];
      expect(publisher.fingerprintOf(source, dbEntryCount: 0), isNot(before));
    });

    test('a streamed reply changes it every 32 characters', () {
      final source = _FakeSource()..assistantBuffer = 'a' * 32;
      final before = publisher.fingerprintOf(source, dbEntryCount: 0);
      source.assistantBuffer = 'a' * 40;
      expect(publisher.fingerprintOf(source, dbEntryCount: 0), before);
      source.assistantBuffer = 'a' * 64;
      expect(publisher.fingerprintOf(source, dbEntryCount: 0), isNot(before));
    });

    test('a permission request changes it', () {
      final source = _FakeSource();
      final before = publisher.fingerprintOf(source, dbEntryCount: 0);
      source.pendingPermissionId = 'req-1';
      expect(publisher.fingerprintOf(source, dbEntryCount: 0), isNot(before));
    });

    test('a queued follow-up changes it', () {
      final source = _FakeSource();
      final before = publisher.fingerprintOf(source, dbEntryCount: 0);
      source.outboundQueue = [_msg('q1', MessageRole.user, 'later')];
      expect(publisher.fingerprintOf(source, dbEntryCount: 0), isNot(before));
    });

    test('only the first eight live tools are fingerprinted', () {
      // The cap is what keeps a 40-tool fan-out from building a 40-field key
      // several times a second; the ninth tool is covered by the entry count.
      final source = _FakeSource()
        ..entries = [for (var i = 0; i < 9; i++) _tool('t$i', output: 'x')];
      final before = publisher.fingerprintOf(source, dbEntryCount: 0);
      source.entries = [
        for (var i = 0; i < 9; i++)
          _tool('t$i', output: i == 8 ? 'y' * 9000 : 'x'),
      ];
      expect(publisher.fingerprintOf(source, dbEntryCount: 0), before);
    });

    test('a completed tool is not part of the live set at all', () {
      final source = _FakeSource()
        ..entries = [_tool('t1', status: 'completed', output: 'x')];
      final withOutput = publisher.fingerprintOf(source, dbEntryCount: 0);
      source.entries = [_tool('t1', status: 'completed', output: 'x' * 9000)];
      expect(publisher.fingerprintOf(source, dbEntryCount: 0), withOutput);
    });
  });

  group('snapshot', () {
    test('queued messages are kept out of the transcript rows', () {
      // They live in SQLite from the moment they are queued; painting them
      // twice would show the follow-up both above and below the live reply.
      final queued = _msg('q1', MessageRole.user, 'and then this');
      final source = _FakeSource()
        ..entries = [_user('u1', 'go'), TranscriptEntry.message(queued)]
        ..outboundQueue = [queued];

      publisher.publish(
        source: source,
        dbEntries: const [],
        hasMoreOlder: false,
        loadingOlder: false,
      );
      final snap = publisher.snapshot.value;
      expect(snap.blocks.map((b) => b.entry?.messageId), ['u1']);
      expect(snap.queued.single.id, 'q1');
    });

    test('the row being streamed is left to the live buffer', () {
      final source = _FakeSource()
        ..entries = [_user('u1', 'go'), _assistant('a1', 'partial')]
        ..liveAssistantMessageId = 'a1'
        ..assistantBuffer = 'partial'
        ..isWorking = true;

      publisher.publish(
        source: source,
        dbEntries: const [],
        hasMoreOlder: false,
        loadingOlder: false,
      );
      final snap = publisher.snapshot.value;
      expect(snap.blocks.map((b) => b.entry?.messageId), ['u1']);
      expect(snap.liveAssistant, 'partial');
      expect(snap.liveAssistantId, 'a1');
      expect(snap.streaming, isTrue);
    });

    test('rows are ordered by time, not by arrival', () {
      publisher.publish(
        source: null,
        dbEntries: [
          _user('u2', 'second', minute: 5),
          _user('u1', 'first', minute: 1),
        ],
        hasMoreOlder: false,
        loadingOlder: false,
      );
      expect(
        publisher.snapshot.value.blocks.map((b) => b.entry?.messageId),
        ['u1', 'u2'],
      );
    });

    test('an unchanged transcript reuses the same block list', () {
      final entries = [_user('u1', 'go'), _assistant('a1', 'done')];
      publisher.publish(
        source: null,
        dbEntries: entries,
        hasMoreOlder: false,
        loadingOlder: false,
      );
      final first = publisher.snapshot.value.blocks;

      // Only the "loading older" flag moved — the memo must hold.
      publisher.publish(
        source: null,
        dbEntries: entries,
        hasMoreOlder: false,
        loadingOlder: true,
      );
      expect(identical(publisher.snapshot.value.blocks, first), isTrue);

      publisher.publish(
        source: null,
        dbEntries: [...entries, _user('u2', 'more', minute: 9)],
        hasMoreOlder: false,
        loadingOlder: false,
      );
      expect(identical(publisher.snapshot.value.blocks, first), isFalse);
    });

    test('a publish always hands the view a new snapshot object', () {
      final entries = [_user('u1', 'go')];
      publisher.publish(
        source: null,
        dbEntries: entries,
        hasMoreOlder: false,
        loadingOlder: false,
      );
      final first = publisher.snapshot.value;
      publisher.publish(
        source: null,
        dbEntries: entries,
        hasMoreOlder: true,
        loadingOlder: false,
      );
      expect(identical(publisher.snapshot.value, first), isFalse);
      expect(publisher.snapshot.value.hasMoreOlder, isTrue);
    });

    test('the queue is copied, so a later drain cannot mutate the picture',
        () {
      final queued = _msg('q1', MessageRole.user, 'later');
      final source = _FakeSource()..outboundQueue = [queued];
      publisher.publish(
        source: source,
        dbEntries: const [],
        hasMoreOlder: false,
        loadingOlder: false,
      );
      source.outboundQueue.clear();
      expect(publisher.snapshot.value.queued, hasLength(1));
    });
  });
}
