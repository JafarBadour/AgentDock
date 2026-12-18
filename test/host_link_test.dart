// Until 0.7.20 the chat status poll owned the shared bridge's life: two
// unanswered 8-second `agents.list` calls and it closed the client that every
// chat, the digest link and the Archon relay were riding — and those calls go
// unanswered under exactly the condition the poll existed to watch for, a turn
// spraying tool frames ahead of the reply. One object now owns that decision,
// and it asks whether anything at all has arrived from the host.
import 'dart:async';

import 'package:agenthorde/services/adsm_client.dart';
import 'package:agenthorde/services/host_link.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late List<StreamController<List<int>>> streams;

  setUp(() => streams = []);

  tearDown(() async {
    for (final s in streams) {
      if (!s.isClosed) await s.close();
    }
  });

  AdsmClient open() {
    final s = StreamController<List<int>>();
    streams.add(s);
    return AdsmClient.overStreams(s.stream, const Stream.empty());
  }

  group('the decision table', () {
    test('a host heard from recently is left alone', () async {
      final client = open();
      var now = DateTime(2026, 12, 18, 9);
      var probes = 0;
      final link = HostLinkSupervisor(
        client: client,
        hostLabel: 'colibri',
        clock: () => now,
        probe: () async => probes++,
      );
      client.lastInboundAt = now;

      now = now.add(const Duration(seconds: 24));
      expect(await link.check(), HostLinkVerdict.fresh);
      expect(probes, 0, reason: 'one missed beat is a slow moment');
      expect(client.isOpen, isTrue);
    });

    test('silence past the window is confirmed, not assumed', () async {
      final client = open();
      var now = DateTime(2026, 12, 18, 9);
      var probes = 0;
      final link = HostLinkSupervisor(
        client: client,
        hostLabel: 'colibri',
        clock: () => now,
        probe: () async => probes++,
      );
      client.lastInboundAt = now;

      now = now.add(const Duration(seconds: 26));
      expect(await link.check(), HostLinkVerdict.probedAlive);
      expect(probes, 1);
      expect(
        client.isOpen,
        isTrue,
        reason: 'a daemon that does not tick at all is unknown, not dead',
      );
    });

    test('a probe that does not come back closes the bridge', () async {
      final client = open();
      var now = DateTime(2026, 12, 18, 9);
      final link = HostLinkSupervisor(
        client: client,
        hostLabel: 'colibri',
        clock: () => now,
        probe: () async => throw TimeoutException('ADSM "ping" timed out'),
      );
      client.lastInboundAt = now;

      now = now.add(const Duration(seconds: 40));
      expect(await link.check(), HostLinkVerdict.closed);
      expect(client.isOpen, isFalse);
    });

    test('a probe that hangs is given a deadline of its own', () async {
      final client = open();
      var now = DateTime(2026, 12, 18, 9);
      final link = HostLinkSupervisor(
        client: client,
        hostLabel: 'colibri',
        probeTimeout: const Duration(milliseconds: 20),
        clock: () => now,
        probe: () => Completer<void>().future,
      );
      client.lastInboundAt = now;

      now = now.add(const Duration(minutes: 5));
      expect(await link.check(), HostLinkVerdict.closed);
      expect(client.isOpen, isFalse);
    });

    test('a bridge that is already gone is not probed or re-closed', () async {
      final client = open();
      await client.close();
      var probes = 0;
      final link = HostLinkSupervisor(
        client: client,
        hostLabel: 'colibri',
        probe: () async => probes++,
      );
      expect(await link.check(), HostLinkVerdict.gone);
      expect(probes, 0);
    });

    test('a bridge that has never said anything still ages', () async {
      // No `lastInboundAt` at all: a client whose warm ping never landed is
      // as quiet as one that went silent later, and used to sit "open".
      final client = open();
      final start = DateTime(2026, 12, 18, 9);
      var now = start;
      final link = HostLinkSupervisor(
        client: client,
        hostLabel: 'colibri',
        clock: () => now,
        probe: () async => throw StateError('ADSM channel closed'),
      );
      expect(link.silentFor, Duration.zero);
      now = now.add(const Duration(seconds: 30));
      expect(link.silentFor, const Duration(seconds: 30));
      expect(await link.check(), HostLinkVerdict.closed);
    });

    test('a stopped supervisor decides nothing', () async {
      final client = open();
      var now = DateTime(2026, 12, 18, 9);
      var probes = 0;
      final link = HostLinkSupervisor(
        client: client,
        hostLabel: 'colibri',
        clock: () => now,
        probe: () async => probes++,
      );
      link.stop();
      now = now.add(const Duration(minutes: 5));
      expect(await link.check(), HostLinkVerdict.gone);
      expect(probes, 0);
      expect(client.isOpen, isTrue);
    });
  });

  test('any inbound frame counts as life, decoded or not', () async {
    // The point of stamping at the split, not after decoding: 150 KB tool
    // frames are decoded in an isolate with yields between batches, and that
    // backlog is what used to be mistaken for a dead host.
    final s = StreamController<List<int>>();
    streams.add(s);
    final client = AdsmClient.overStreams(s.stream, const Stream.empty());
    expect(client.lastInboundAt, isNull);

    s.add('{"method":"event","params":{"chatId":"c1","kind":"text"}}\n'.codeUnits);
    await Future<void>.delayed(const Duration(milliseconds: 10));
    expect(client.lastInboundAt, isNotNull);
  });
}
