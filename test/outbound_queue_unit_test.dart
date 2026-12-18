// [OutboundQueue] on its own, with the runtime replaced by a recording fake.
//
// The queue's rules were only ever exercised through the whole runtime
// (`outbound_queue_retry_test`, `outbound_queue_handoff_test`), which means a
// turn, a transport and a transcript had to be stood up to ask whether one
// message would be sent twice. These drive the rules directly.
import 'package:agenthorde/data/local/app_database.dart';
import 'package:agenthorde/data/models/agent_provider.dart';
import 'package:agenthorde/data/models/chat.dart';
import 'package:agenthorde/data/models/chat_message.dart';
import 'package:agenthorde/data/models/host.dart';
import 'package:agenthorde/data/models/repo.dart';
import 'package:agenthorde/services/outbound_queue.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

/// The runtime as the queue sees it: a transcript it can take rows out of, a
/// turn it can claim, and a record of every prompt it asked for.
class _FakeHost implements OutboundQueueHost {
  _FakeHost({this.transcript = const []})
    : rows = List<ChatMessage>.from(transcript);

  final List<ChatMessage> transcript;
  final List<ChatMessage> rows;

  @override
  bool isDisposed = false;
  @override
  bool isClosed = false;
  @override
  bool isReconnecting = false;
  @override
  bool promptInFlight = false;
  @override
  bool remoteTurnActive = false;
  @override
  bool sendingToHost = false;
  @override
  bool skipAutoDrain = false;
  @override
  bool sessionPromptActive = false;
  @override
  String? deliveryError;

  /// What the host would answer [hostMessageIds] with. Null means "could not
  /// ask", which must never be read as "the host has nothing".
  Set<String>? hostIds;

  final List<String> sent = [];
  final List<bool> forced = [];
  final List<ChatMessage> promoted = [];
  int claims = 0;
  int notifies = 0;

  /// Claims observed before the first `await` of a drain.
  int claimsAtSend = 0;

  @override
  void claimTurnForDrain() {
    claims++;
    promptInFlight = true;
    sendingToHost = true;
  }

  @override
  Future<ChatMessage> promoteQueuedMessage(ChatMessage message) async {
    promoted.add(message);
    rows.add(message);
    return message;
  }

  @override
  Future<void> sendQueuedPrompt(
    ChatMessage promoted, {
    required bool force,
  }) async {
    claimsAtSend = claims;
    sent.add(promoted.content);
    forced.add(force);
  }

  @override
  ChatMessage? takeTranscriptMessage(String messageId) {
    final idx = rows.indexWhere((m) => m.id == messageId);
    if (idx < 0) return null;
    return rows.removeAt(idx);
  }

  @override
  void dropTranscriptRows(Set<String> ids) =>
      rows.removeWhere((m) => ids.contains(m.id));

  @override
  bool transcriptHas(String messageId) => rows.any((m) => m.id == messageId);

  @override
  ChatMessage? trailingUserMessage() => rows.isEmpty ? null : rows.last;

  @override
  List<ChatMessage> trailingUserRun() => rows.reversed.toList();

  @override
  Future<Set<String>?> hostMessageIds() async => hostIds;

  @override
  void notifyQueue() => notifies++;

  @override
  void notifyQueueUi() => notifies++;

  @override
  void notifyLocalChange() {}
}

ChatMessage _msg(String id, {String body = 'hello', Duration? age}) =>
    ChatMessage(
      id: id,
      chatId: 'chat',
      role: MessageRole.user,
      content: body,
      createdAt: DateTime.now().subtract(age ?? const Duration(minutes: 5)),
    );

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
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  OutboundQueue queueFor(AppDatabase db, _FakeHost host) =>
      OutboundQueue(chatId: 'chat', db: db, host: host);

  group('restoring', () {
    test('keeps a fresh undelivered message and hides its bubble', () async {
      final db = await _dbWithChat();
      final queued = _msg('m-1');
      await db.setOutboundQueue('chat', [queued]);
      final host = _FakeHost(transcript: [queued]);
      final queue = queueFor(db, host);

      await queue.restore();

      expect(queue.messages.map((m) => m.id), ['m-1']);
      // Queued bubbles are painted from the queue; a transcript copy would
      // show the message twice.
      expect(host.rows, isEmpty);
    });

    test('retires one the host already confirmed', () async {
      final db = await _dbWithChat();
      await db.setOutboundQueue('chat', [_msg('m-1')]);
      await db.setDeliveredUserIds('chat', ['m-1']);
      final queue = queueFor(db, _FakeHost());

      await queue.restore();

      expect(queue.messages, isEmpty);
      expect(await db.getOutboundQueue('chat'), isEmpty);
    });

    test('retires one older than the recovery window', () async {
      final db = await _dbWithChat();
      await db.setOutboundQueue('chat', [
        _msg('old', age: const Duration(days: 16)),
        _msg('new'),
      ]);
      final queue = queueFor(db, _FakeHost());

      await queue.restore();

      expect(queue.messages.map((m) => m.id), ['new']);
    });
  });

  group('reconciling against the host', () {
    test('drops what the host already has', () async {
      final db = await _dbWithChat();
      final host = _FakeHost()..hostIds = {'m-1'};
      final queue = queueFor(db, host)
        ..add(_msg('m-1'))
        ..add(_msg('m-2'))
        ..needsRedelivery = true;

      expect(await queue.reconcile(), 1);
      expect(queue.messages.map((m) => m.id), ['m-2']);
      // Still something owed, so the retry chrome stays up.
      expect(queue.needsRedelivery, isTrue);
    });

    test('a check that could not be made drops nothing', () async {
      final db = await _dbWithChat();
      // Null, not {} — "we could not ask" must not retire the queue.
      final host = _FakeHost()..hostIds = null;
      final queue = queueFor(db, host)..add(_msg('m-1'));

      expect(await queue.reconcile(), 0);
      expect(queue.messages, hasLength(1));
    });

    test('spares a message queued for forced redelivery', () async {
      // The host transcript holds it precisely because it landed and was
      // never run; the transcript is no evidence for that one.
      final db = await _dbWithChat();
      final lost = _msg('m-1');
      final host = _FakeHost(transcript: [lost])..hostIds = {'m-1'};
      final queue = queueFor(db, host);
      await queue.reclaimTurnLostWithSession();

      expect(queue.messages.map((m) => m.id), ['m-1']);
      expect(await queue.reconcile(), 0);
      expect(queue.messages, hasLength(1));
    });

    test('the last one landing clears the retry chrome', () async {
      final db = await _dbWithChat();
      final host = _FakeHost()
        ..hostIds = {'m-1'}
        ..deliveryError = 'Message may not have reached the host.';
      final queue = queueFor(db, host)
        ..add(_msg('m-1'))
        ..needsRedelivery = true;

      expect(await queue.dropLanded({'m-1'}), 1);
      expect(queue.needsRedelivery, isFalse);
      expect(host.deliveryError, isNull);
    });
  });

  group('draining', () {
    test('claims the turn before the first await', () async {
      // Two drains used to pull from the queue and only then await, so a
      // second drain — or the user pressing send — passed the same
      // promptInFlight check and the host refused the loser.
      final db = await _dbWithChat();
      final host = _FakeHost();
      final queue = queueFor(db, host)..add(_msg('m-1', body: 'go'));

      queue.drain();
      expect(host.claims, 1, reason: 'claimed synchronously');
      expect(host.promptInFlight, isTrue);
      queue.drain();
      expect(host.claims, 1, reason: 'the second drain found the turn taken');

      await Future<void>.delayed(Duration.zero);
      expect(host.sent, ['go']);
      expect(host.claimsAtSend, 1);
    });

    test('stands down while Force run is choosing by hand', () async {
      final db = await _dbWithChat();
      final host = _FakeHost()..skipAutoDrain = true;
      final queue = queueFor(db, host)..add(_msg('m-1'));

      queue.drain();
      await Future<void>.delayed(Duration.zero);

      expect(host.sent, isEmpty);
      expect(queue.messages, hasLength(1));
    });

    test('sends a reclaimed message with force', () async {
      final db = await _dbWithChat();
      final lost = _msg('m-1', body: 'again');
      final host = _FakeHost(transcript: [lost]);
      final queue = queueFor(db, host);
      await queue.reclaimTurnLostWithSession();

      queue.resume();
      await Future<void>.delayed(Duration.zero);

      expect(host.sent, ['again']);
      expect(host.forced, [true]);
    });

    test('an ordinary message is not forced', () async {
      final db = await _dbWithChat();
      final host = _FakeHost();
      final queue = queueFor(db, host)..add(_msg('m-1', body: 'hi'));

      queue.resume();
      await Future<void>.delayed(Duration.zero);

      expect(host.forced, [false]);
    });

    test('the periodic sweep stands down mid-turn', () async {
      final db = await _dbWithChat();
      final host = _FakeHost()..remoteTurnActive = true;
      final queue = queueFor(db, host)..add(_msg('m-1'));

      expect(queue.hasUndelivered, isFalse);
      queue.retryPending();
      await Future<void>.delayed(Duration.zero);
      expect(host.sent, isEmpty);

      host.remoteTurnActive = false;
      expect(queue.hasUndelivered, isTrue);
      queue.retryPending();
      await Future<void>.delayed(Duration.zero);
      expect(host.sent, hasLength(1));
    });
  });

  group('holding on to a failed send', () {
    test('requeues from the head and persists', () async {
      final db = await _dbWithChat();
      final first = _msg('m-1');
      final host = _FakeHost(transcript: [first]);
      final queue = queueFor(db, host)..add(_msg('m-2'));

      await queue.requeueUndelivered('m-1');

      expect(queue.messages.map((m) => m.id), ['m-1', 'm-2']);
      expect(host.rows, isEmpty, reason: 'the bubble moved, not copied');
      expect(
        (await db.getOutboundQueue('chat')).map((m) => m.id),
        ['m-1', 'm-2'],
      );
    });

    test('a superseded prompt is parked, not dropped', () async {
      final db = await _dbWithChat();
      final host = _FakeHost(transcript: [_msg('m-1')]);
      final queue = queueFor(db, host);

      await queue.abandonSupersededPrompt('m-1');

      expect(queue.messages.map((m) => m.id), ['m-1']);
      expect(queue.needsRedelivery, isTrue);
    });

    test('a delivered one is left where it is', () async {
      final db = await _dbWithChat();
      final host = _FakeHost(transcript: [_msg('m-1')]);
      final queue = queueFor(db, host)..rememberDelivered('m-1');

      await queue.abandonSupersededPrompt('m-1');

      expect(queue.messages, isEmpty);
      expect(host.rows, hasLength(1));
    });

    test('a lost session forgets the delivery and forces the retry', () async {
      final db = await _dbWithChat();
      final host = _FakeHost(transcript: [_msg('m-1')]);
      final queue = queueFor(db, host)..rememberDelivered('m-1');
      await Future<void>.delayed(Duration.zero);

      await queue.reclaimTurnLostWithSession();

      expect(queue.wasDelivered('m-1'), isFalse);
      expect(queue.isForced('m-1'), isTrue);
      expect(await db.getDeliveredUserIds('chat'), isEmpty);
    });
  });

  group('recovering a trailing user bubble', () {
    test('re-queues one nothing has confirmed', () async {
      final db = await _dbWithChat();
      final host = _FakeHost(transcript: [_msg('m-1', body: 'where are we?')]);
      final queue = queueFor(db, host);

      await queue.recoverTrailingUserPromptIfStuck();
      await Future<void>.delayed(Duration.zero);

      expect(host.sent, ['where are we?']);
      expect(host.deliveryError, contains('may not have reached the host'));
    });

    test('leaves a send that only just went out', () async {
      final db = await _dbWithChat();
      final host = _FakeHost(
        transcript: [_msg('m-1', age: const Duration(seconds: 2))],
      );
      final queue = queueFor(db, host);

      await queue.recoverTrailingUserPromptIfStuck();
      await Future<void>.delayed(Duration.zero);

      expect(host.sent, isEmpty);
    });

    test('leaves one older than the window alone', () async {
      final db = await _dbWithChat();
      final host = _FakeHost(
        transcript: [_msg('m-1', age: const Duration(days: 3))],
      );
      final queue = queueFor(db, host);

      await queue.recoverTrailingUserPromptIfStuck();
      await Future<void>.delayed(Duration.zero);

      expect(host.sent, isEmpty);
      expect(queue.messages, isEmpty);
    });

    test('leaves one the host is known to have taken', () async {
      // Re-sending it is what made every reconnect repeat a question.
      final db = await _dbWithChat();
      await db.setDeliveredUserIds('chat', ['m-1']);
      final host = _FakeHost(transcript: [_msg('m-1')]);
      final queue = queueFor(db, host);
      await queue.restoreDeliveredUserIds();

      await queue.recoverTrailingUserPromptIfStuck();
      await Future<void>.delayed(Duration.zero);

      expect(host.sent, isEmpty);
    });

    test('a queue in play blocks recovery', () async {
      final db = await _dbWithChat();
      final host = _FakeHost(transcript: [_msg('m-1')]);
      final queue = queueFor(db, host)..add(_msg('m-2'));

      await queue.recoverTrailingUserPromptIfStuck();
      await Future<void>.delayed(Duration.zero);

      expect(host.sent, isEmpty);
      expect(queue.messages.map((m) => m.id), ['m-2']);
    });
  });

  group('another device', () {
    test('its pending sends are folded in, not dropped', () async {
      final db = await _dbWithChat();
      final host = _FakeHost();
      final queue = queueFor(db, host)..add(_msg('mine'));

      await queue.absorbImported([_msg('theirs')]);

      expect(queue.messages.map((m) => m.id), containsAll(['mine', 'theirs']));
      // Written from memory, so the next persist cannot lose theirs.
      expect(
        (await db.getOutboundQueue('chat')).map((m) => m.id),
        containsAll(['mine', 'theirs']),
      );
      // And no delivery is kicked off: an import is not a reason to barge in.
      expect(host.sent, isEmpty);
    });

    test('a message this device already delivered is not re-imported', () async {
      final db = await _dbWithChat();
      final queue = queueFor(db, _FakeHost())..rememberDelivered('theirs');

      await queue.absorbImported([_msg('theirs')]);

      expect(queue.messages, isEmpty);
    });
  });

  group('taking one out', () {
    test('by id, else the head', () async {
      final db = await _dbWithChat();
      final queue = queueFor(db, _FakeHost())
        ..add(_msg('m-1'))
        ..add(_msg('m-2'));

      expect(queue.take(messageId: 'm-2')?.id, 'm-2');
      expect(queue.take()?.id, 'm-1');
      expect(queue.take(), isNull);
    });

    test('an id that is not queued takes nothing', () async {
      final db = await _dbWithChat();
      final queue = queueFor(db, _FakeHost())..add(_msg('m-1'));

      expect(queue.take(messageId: 'gone'), isNull);
      expect(queue.messages, hasLength(1));
    });

    test('remove deletes the row as well', () async {
      final db = await _dbWithChat();
      final msg = _msg('m-1');
      await db.insertMessage(msg);
      final queue = queueFor(db, _FakeHost())..add(msg);

      await queue.remove('m-1');

      expect(queue.messages, isEmpty);
      expect(await db.getMessage('m-1'), isNull);
    });
  });
}
