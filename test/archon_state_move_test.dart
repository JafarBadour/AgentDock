import 'dart:convert';

import 'package:agenthorde/data/models/host.dart';
import 'package:agenthorde/services/archon_state_move.dart';
import 'package:flutter_test/flutter_test.dart';

Host _host(String id) => Host(
  id: id,
  alias: 'host-$id',
  hostname: '$id.example',
  username: 'me',
  createdAt: DateTime.utc(2026, 9, 30),
);

void main() {
  late List<(String, String, List<int>?)> runs;

  /// A host shell that answers [stdout] for whatever it is asked.
  Future<String> Function(
    Host host,
    String command, {
    Duration timeout,
    List<int>? input,
  })
  shell(String Function(Host host) stdout) =>
      (host, command, {Duration timeout = const Duration(seconds: 12),
            List<int>? input}) async {
        runs.add((host.id, command, input));
        return stdout(host);
      };

  setUp(() => runs = []);

  test('carries the folder across and leaves the workspace behind', () async {
    final payload = base64Encode(utf8.encode('a tarball, more or less'));
    await moveArchonState(
      shell((host) => host.id == 'a' ? payload : ''),
      _host('a'),
      _host('b'),
    );

    expect(runs.length, 2);
    // Packed on the source, written on the target.
    expect(runs.first.$1, 'a');
    expect(runs.first.$2, contains('tar -czf -'));
    // The workspace is Archon's scratch directory and placement recreates it;
    // copying it would make the move as big as whatever is sitting in there.
    expect(runs.first.$2, contains('--exclude archon/workspace'));

    expect(runs.last.$1, 'b');
    expect(runs.last.$2, contains('tar -xzf -'));
    // Bytes, not text: the tar does not survive a UTF-8 round trip.
    expect(runs.last.$3, utf8.encode('a tarball, more or less'));
    // A stale write-ahead log beside a replaced database is how a copy
    // becomes a corrupt copy.
    expect(runs.last.$2, contains('archon.db-wal'));
  });

  test('a host that never ran Archon has nothing to carry', () async {
    // The normal first placement. Writing an empty archive onto the target
    // would be worse than doing nothing.
    await moveArchonState(shell((_) => '\n'), _host('a'), _host('b'));
    expect(runs.length, 1);
  });

  test('moving onto the same host does nothing at all', () async {
    await moveArchonState(shell((_) => 'x'), _host('a'), _host('a'));
    expect(runs, isEmpty);
  });

  test('refuses an implausibly large folder', () async {
    // Archon's state is a small database and some text. Anything on this
    // scale means the exclusion did not take, and it is about to be pushed
    // down a phone connection.
    final huge = 'A' * (65 * 1024 * 1024);
    await expectLater(
      moveArchonState(shell((_) => huge), _host('a'), _host('b')),
      throwsA(isA<StateError>()),
    );
    expect(runs.length, 1, reason: 'nothing was written to the target');
  });
}
