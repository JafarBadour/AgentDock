import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:agenthorde/services/adsm_client.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('AdsmClient NDJSON ingestion', () {
    test('lines split across chunks and batched chunks arrive in order',
        () async {
      final out = StreamController<List<int>>();
      final client = AdsmClient.overStreams(out.stream, const Stream.empty());
      final seen = <String>[];
      final sub = client.events.listen((e) => seen.add('${e['n']}'));

      String ev(int n) =>
          '${jsonEncode({'method': 'event', 'params': {'n': n}})}\n';
      final joined = ev(1) + ev(2) + ev(3);
      // Split the first line mid-JSON, then send several lines in one chunk.
      out.add(utf8.encode(joined.substring(0, 10)));
      out.add(utf8.encode(joined.substring(10)));
      out.add(utf8.encode(ev(4) + ev(5) + ev(6) + ev(7) + ev(8) + ev(9)));
      await Future<void>.delayed(const Duration(milliseconds: 50));

      expect(seen, ['1', '2', '3', '4', '5', '6', '7', '8', '9']);
      await sub.cancel();
      await out.close();
    });

    test('heavy tool line decodes off-thread with payloads flattened',
        () async {
      final out = StreamController<List<int>>();
      final client = AdsmClient.overStreams(out.stream, const Stream.empty());
      final events = <Map<String, dynamic>>[];
      final sub = client.events.listen(events.add);

      final big = List.generate(4000, (i) => {'line': i, 'text': 'x' * 8});
      final heavy = jsonEncode({
        'method': 'event',
        'params': {
          'type': 'tool',
          'tool': {
            'toolCallId': 't1',
            'title': 'Bash',
            'rawOutput': big,
            'rawInput': 'already a string',
          },
        },
      });
      expect(heavy.length, greaterThan(24 * 1024));
      final small = jsonEncode({'method': 'event', 'params': {'after': true}});
      out.add(utf8.encode('$heavy\n$small\n'));
      await Future<void>.delayed(const Duration(milliseconds: 500));

      expect(events, hasLength(2));
      final tool = events.first['tool'] as Map;
      // Blob stringified in the worker; strings pass through untouched.
      expect(tool['rawOutput'], isA<String>());
      expect(tool['rawOutput'], startsWith('[{"line":0'));
      expect(tool['rawInput'], 'already a string');
      // Ordering preserved across the async decode.
      expect(events.last['after'], isTrue);
      await sub.cancel();
      await out.close();
    });

    // One connection carries this host's whole event stream and every request
    // on it. Dispatch is serial, so a turn spraying tool frames pushed the 8 s
    // `agents.list` status poll past its timeout; two misses close the bridge
    // and every chat on the host reconnects — because the agent was busy.
    test('an RPC reply overtakes a backlog of notifications', () async {
      final out = StreamController<List<int>>();
      final client = AdsmClient.overStreams(out.stream, const Stream.empty());
      final events = <Map<String, dynamic>>[];
      final sub = client.events.listen(events.add);

      final reply = client.request('agents.list', const {});
      final backlog = [
        for (var i = 0; i < 40; i++)
          jsonEncode({
            'method': 'event',
            'params': {'n': i},
          }),
        jsonEncode({
          'id': 1,
          'result': {'agents': <Object>[]},
        }),
      ];
      out.add(utf8.encode('${backlog.join('\n')}\n'));

      final result = await reply;
      expect(result['agents'], isEmpty);
      expect(
        events.length,
        lessThan(40),
        reason: 'the reply waited behind the whole notification backlog',
      );

      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(events, hasLength(40), reason: 'notifications still all arrive');
      expect(
        [for (final e in events) e['n']],
        List.generate(40, (i) => i),
        reason: 'and keep their order relative to each other',
      );

      await sub.cancel();
      await out.close();
    });
  });

  group('when stdout errors', () {
    // Failing only the pending requests left the client advertising isOpen, so
    // the pool kept handing it to new chats, every request on it timed out, and
    // `done` never completed — nothing ever reconnected.
    test('the client ends the same way a clean close does', () async {
      final out = StreamController<List<int>>();
      final client = AdsmClient.overStreams(out.stream, const Stream.empty());
      final events = <Map<String, dynamic>>[];
      final sub = client.events.listen(events.add);
      var doneCompleted = false;
      unawaited(client.done.then((_) => doneCompleted = true));

      final pending = client.request('ping', const {});
      out.addError(const SocketException('Connection reset by peer'));
      await expectLater(pending, throwsA(isA<SocketException>()));

      expect(client.isOpen, isFalse, reason: 'the pool must stop handing it out');
      expect(events, [
        {'method': 'closed'},
      ]);
      await Future<void>.delayed(Duration.zero);
      expect(doneCompleted, isTrue, reason: 'borrowers wait on done to reconnect');
      expect(
        () => client.request('ping', const {}),
        throwsStateError,
        reason: 'a dead channel refuses new requests',
      );

      await sub.cancel();
      await out.close();
    });
  });
}
