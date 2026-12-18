// The per-device outbound queue used to round-trip through the host's chat
// record: each device pushed its queue into the record and overwrote its own
// queue from the record on every catalog import. A message the host had
// refused as a repeat therefore bounced between devices for weeks, re-sent on
// every connect. These pin the two rules that stop it: stale or confirmed
// entries are retired, and an import can only add, never replace.
import 'package:agenthorde/data/models/chat_message.dart';
import 'package:agenthorde/services/outbound_queue_policy.dart';
import 'package:flutter_test/flutter_test.dart';

ChatMessage _msg(String id, DateTime at) => ChatMessage(
  id: id,
  chatId: 'chat',
  role: MessageRole.user,
  content: id,
  createdAt: at,
);

void main() {
  final now = DateTime.utc(2026, 12, 18, 4, 30);

  group('pruneStaleOutbound', () {
    test('keeps recent unconfirmed entries in order', () {
      final q = [
        _msg('a', now.subtract(const Duration(minutes: 1))),
        _msg('b', now.subtract(const Duration(hours: 23))),
      ];
      final kept = pruneStaleOutbound(q, delivered: {}, now: now);
      expect(kept.map((m) => m.id), ['a', 'b']);
    });

    test('drops entries older than the window', () {
      final q = [
        _msg('old', now.subtract(const Duration(days: 16))),
        _msg(
          'edge',
          now.subtract(kOutboundQueueMaxAge + const Duration(seconds: 1)),
        ),
        _msg('ok', now.subtract(const Duration(minutes: 5))),
      ];
      final kept = pruneStaleOutbound(q, delivered: {}, now: now);
      expect(kept.map((m) => m.id), ['ok']);
    });

    test('drops entries the host confirmed, however recent', () {
      final q = [_msg('done', now)];
      expect(pruneStaleOutbound(q, delivered: {'done'}, now: now), isEmpty);
    });

    test('an empty queue is returned as-is', () {
      const q = <ChatMessage>[];
      expect(
        identical(pruneStaleOutbound(q, delivered: {}, now: now), q),
        isTrue,
      );
    });
  });

  group('mergeImportedOutbound', () {
    test('never shortens the local queue', () {
      final local = [_msg('mine', now)];
      final merged = mergeImportedOutbound(
        local: local,
        imported: const [],
        delivered: {},
        now: now,
      );
      expect(merged.map((m) => m.id), ['mine']);
    });

    test('appends a fresh entry another device still has to send', () {
      final local = [_msg('mine', now)];
      final merged = mergeImportedOutbound(
        local: local,
        imported: [_msg('theirs', now.subtract(const Duration(minutes: 2)))],
        delivered: {},
        now: now,
      );
      expect(merged.map((m) => m.id), ['mine', 'theirs']);
    });

    test('ignores stale, confirmed and already-queued entries', () {
      final local = [_msg('mine', now)];
      final merged = mergeImportedOutbound(
        local: local,
        imported: [
          _msg('mine', now.subtract(const Duration(minutes: 1))),
          _msg('stale', now.subtract(const Duration(days: 16))),
          _msg('confirmed', now),
        ],
        delivered: {'confirmed'},
        now: now,
      );
      expect(merged.map((m) => m.id), ['mine']);
      expect(identical(merged, local), isTrue, reason: 'no change, no write');
    });
  });
}
