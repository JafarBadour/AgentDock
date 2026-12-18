// The shared bridge is refcounted per host, and until 0.7.20 a borrower gave
// it back by host id. After a bridge died and a reconnect opened a fresh one,
// closing the *old* session therefore dropped the *new* bridge to zero refs
// and closed it — the chat reconnected, worked for a moment, and died again.
import 'dart:async';

import 'package:agenthorde/data/models/host.dart';
import 'package:agenthorde/services/adsm_client.dart';
import 'package:flutter_test/flutter_test.dart';

Host _host() => Host(
  id: 'h1',
  alias: 'colibri',
  hostname: 'colibri.example',
  username: 'test',
  createdAt: DateTime.utc(2026),
);

/// An open client with no host behind it: enough for refcount and retry rules.
AdsmClient _client(StreamController<List<int>> out) =>
    AdsmClient.overStreams(out.stream, const Stream.empty());

void main() {
  late List<StreamController<List<int>>> streams;

  setUp(() => streams = []);

  tearDown(() async {
    for (final s in streams) {
      if (!s.isClosed) await s.close();
    }
    AdsmBridgePool.maxAcquireLogins = 3;
    AdsmBridgePool.acquireRetryDelay = const Duration(milliseconds: 500);
  });

  AdsmClient open() {
    final s = StreamController<List<int>>();
    streams.add(s);
    return _client(s);
  }

  group('releasing a bridge', () {
    test('a stale borrower cannot close the bridge that replaced it', () async {
      final host = _host();
      final opened = <AdsmClient>[];
      final pool = AdsmBridgePool.forTesting(
        openBridge: (_) async {
          final c = open();
          opened.add(c);
          return c;
        },
      );

      final first = await pool.acquire(host);
      // The bridge dies; the pool drops the entry through `client.done`.
      await first.close();
      await Future<void>.delayed(Duration.zero);

      // Reconnect lands a fresh bridge for this host.
      final second = await pool.acquire(host);
      expect(identical(first, second), isFalse);
      expect(second.isOpen, isTrue);

      // Now the old session is closed, as `replaceSession` does.
      final stale = AdsmSession.forTesting(
        host: host,
        chatId: 'chat',
        client: first,
        bridgePool: pool,
      );
      await stale.close();

      expect(
        second.isOpen,
        isTrue,
        reason: 'the bridge the stale session never borrowed must survive',
      );
      // And the live borrower can still hand it back the normal way.
      await pool.releaseClient(host.id, second);
      expect(second.isOpen, isFalse);
      expect(opened, hasLength(2));
    });

    test('the last live borrower still closes the bridge', () async {
      final host = _host();
      final pool = AdsmBridgePool.forTesting(openBridge: (_) async => open());

      final a = await pool.acquire(host);
      final b = await pool.acquire(host);
      expect(identical(a, b), isTrue, reason: 'one bridge per host');

      final session = AdsmSession.forTesting(
        host: host,
        chatId: 'chat',
        client: a,
        bridgePool: pool,
      );
      await session.close();
      expect(a.isOpen, isTrue, reason: 'one chat still holds it');

      await pool.releaseClient(host.id, b);
      expect(a.isOpen, isFalse);
    });
  });

  group('acquiring a bridge that will not stay open', () {
    test('gives up instead of looping on fresh logins', () async {
      // Each lap is a full SSH login, two for a jumped host. The loop used to
      // be `while (true)` with no delay, so sshd refusing sessions turned one
      // chat opening into a login storm against the bastion.
      AdsmBridgePool.maxAcquireLogins = 3;
      AdsmBridgePool.acquireRetryDelay = const Duration(milliseconds: 1);
      var logins = 0;
      final pool = AdsmBridgePool.forTesting(
        openBridge: (_) async {
          logins++;
          final c = open();
          // Dead on arrival, the way a daemon that exits at startup looks.
          await c.close();
          return c;
        },
      );

      await expectLater(pool.acquire(_host()), throwsStateError);
      expect(logins, 3);
    });

    test('waiters sharing a dead connect do not each open their own', () async {
      AdsmBridgePool.maxAcquireLogins = 2;
      AdsmBridgePool.acquireRetryDelay = const Duration(milliseconds: 40);
      var logins = 0;
      final pool = AdsmBridgePool.forTesting(
        openBridge: (_) async {
          logins++;
          final c = open();
          if (logins == 1) {
            await c.close();
          }
          return c;
        },
      );

      final host = _host();
      final results = await Future.wait([
        pool.acquire(host),
        pool.acquire(host),
        pool.acquire(host),
      ]);

      expect(logins, 2, reason: 'one retry, shared by all three waiters');
      expect(results.toSet(), hasLength(1), reason: 'all got the same bridge');
      expect(results.first.isOpen, isTrue);
    });
  });
}
