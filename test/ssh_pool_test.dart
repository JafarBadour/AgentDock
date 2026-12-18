import 'dart:async';
import 'dart:io';

import 'package:agenthorde/data/local/app_database.dart';
import 'package:agenthorde/data/models/host.dart';
import 'package:agenthorde/data/secure/secure_store.dart';
import 'package:agenthorde/services/ssh_host_keys.dart';
import 'package:agenthorde/services/ssh_service.dart';
import 'package:dartssh2/dartssh2.dart';
import 'package:flutter_test/flutter_test.dart';

/// The pool handed out connections nobody could close:
///   * two waiters on one failed `connecting` each removed whatever `_pool`
///     held, so the second deleted the fresh entry the first had inserted and
///     its live client was orphaned;
///   * `invalidate()` during a handshake closed `entry.client`, which is still
///     null then, so the connection the handshake went on to produce leaked.
/// Driven here with a fake handshake — no sshd, no sockets.
class _FakeSshClient implements SSHClient {
  final Completer<void> _done = Completer<void>();
  bool _closed = false;

  @override
  bool get isClosed => _closed;

  @override
  Future<void> get done => _done.future;

  @override
  void close() {
    if (_closed) return;
    _closed = true;
    _done.complete();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      super.noSuchMethod(invocation);
}

Host _host(String id) => Host(
  id: id,
  alias: id,
  hostname: '$id.example',
  port: 22,
  username: 'u',
  createdAt: DateTime(2026, 12, 18),
);

void main() {
  late SshService ssh;

  setUp(() {
    ssh = SshService(
      SecureStore(),
      AppDatabase(overridePath: ':memory:'),
      hostKeyStore: InMemorySshHostKeyStore(),
    );
  });

  tearDown(() {
    // Stops the 45 s health timer the first successful connect starts.
    ssh.onAppPaused();
  });

  test('concurrent callers share one handshake', () async {
    final host = _host('h0');
    final attempts = <Completer<SSHClient>>[];
    ssh.debugClientFactory = (host, {visited, exclusive = false}) {
      final c = Completer<SSHClient>();
      attempts.add(c);
      return c.future;
    };

    final first = ssh.connect(host);
    final second = ssh.connect(host);
    await Future<void>.delayed(Duration.zero);
    expect(attempts, hasLength(1));

    final live = _FakeSshClient();
    attempts[0].complete(live);
    expect(identical(await first, await second), isTrue);
    expect(identical(await ssh.connect(host), live), isTrue);
  });

  test('a late handshake failure does not evict a newer entry', () async {
    // The orphaning race: the first attempt's cleanup used to remove whatever
    // `_pool` held by then, which is the fresh entry a second caller had just
    // inserted — leaving that caller's live client unreachable and unreaped.
    final host = _host('h1');
    final attempts = <Completer<SSHClient>>[];
    ssh.debugClientFactory = (host, {visited, exclusive = false}) {
      final c = Completer<SSHClient>();
      attempts.add(c);
      return c.future;
    };

    final first = ssh.connect(host);
    await Future<void>.delayed(Duration.zero);
    expect(attempts, hasLength(1));

    // The host is edited (or the app pauses) and someone reconnects, so a
    // second entry exists while the first handshake is still in flight.
    ssh.invalidate(host.id);
    final second = ssh.connect(host);
    await Future<void>.delayed(Duration.zero);
    expect(attempts, hasLength(2));

    attempts[0].completeError(StateError('handshake failed'));
    await expectLater(first, throwsA(isA<StateError>()));

    final live = _FakeSshClient();
    attempts[1].complete(live);
    expect(identical(await second, live), isTrue);
    expect(live.isClosed, isFalse);
    // Still pooled: the stale cleanup must not have removed it.
    expect(identical(await ssh.connect(host), live), isTrue);
    expect(attempts, hasLength(2));
  });

  test('invalidate during a handshake closes the connection it produces', () async {
    final host = _host('h2');
    final opened = Completer<SSHClient>();
    ssh.debugClientFactory = (host, {visited, exclusive = false}) =>
        opened.future;

    final pending = ssh.connect(host);
    await Future<void>.delayed(Duration.zero);

    // The host was edited (or the app was paused) mid-handshake.
    ssh.invalidate(host.id);

    final leaked = _FakeSshClient();
    opened.complete(leaked);
    await expectLater(pending, throwsA(isA<StateError>()));
    await Future<void>.delayed(Duration.zero);

    expect(
      leaked.isClosed,
      isTrue,
      reason: 'the handshake result must not outlive the entry',
    );
  });

  test('the invalidated-mid-handshake error reads as a transient drop', () async {
    // Otherwise a pause/resume cycle leaves a sticky red banner on the chat.
    final host = _host('h3');
    final opened = Completer<SSHClient>();
    ssh.debugClientFactory = (host, {visited, exclusive = false}) =>
        opened.future;

    final pending = ssh.connect(host);
    await Future<void>.delayed(Duration.zero);
    ssh.invalidate(host.id);
    opened.complete(_FakeSshClient());

    Object? error;
    try {
      await pending;
    } catch (e) {
      error = e;
    }
    expect(error, isNotNull);
    expect(classifySshFailure(error!), SshFailureKind.network);
    expect(isTransientBridgeError(error), isTrue);
  });

  test('a refused tunnel is cached, so retries skip the bastion', () async {
    // The storm: every retry used to re-authenticate at the jump host and get
    // the same refusal.
    final host = _host('h5');
    var handshakes = 0;
    ssh.debugClientFactory = (host, {visited, exclusive = false}) async {
      handshakes++;
      throw SSHChannelOpenError(
        kSshOpenConnectFailed,
        'connect failed: Connection refused',
      );
    };

    await expectLater(ssh.connect(host), throwsA(anything));
    expect(handshakes, 1);
    expect(ssh.unreachableFor(host.id), isNotNull);

    // Two more attempts, neither of which may touch the jump host.
    await expectLater(ssh.connect(host), throwsA(anything));
    await expectLater(ssh.connect(host), throwsA(anything));
    expect(handshakes, 1);

    // Saving or testing the host clears it, so the user is never stuck for a
    // minute after fixing the port.
    ssh.invalidate(host.id);
    expect(ssh.unreachableFor(host.id), isNull);
    await expectLater(ssh.connect(host), throwsA(anything));
    expect(handshakes, 2);
  });

  test('a plain handshake failure is not cached', () async {
    final host = _host('h6');
    var handshakes = 0;
    ssh.debugClientFactory = (host, {visited, exclusive = false}) async {
      handshakes++;
      throw const SocketException('Connection reset by peer');
    };

    await expectLater(ssh.connect(host), throwsA(anything));
    await expectLater(ssh.connect(host), throwsA(anything));
    expect(handshakes, 2);
    expect(ssh.unreachableFor(host.id), isNull);
  });

  test('a closed pooled client is replaced, not reused', () async {
    final host = _host('h4');
    final clients = <_FakeSshClient>[];
    ssh.debugClientFactory = (host, {visited, exclusive = false}) async {
      final c = _FakeSshClient();
      clients.add(c);
      return c;
    };

    final first = await ssh.connect(host);
    first.close();
    await Future<void>.delayed(Duration.zero);

    final second = await ssh.connect(host);
    expect(identical(first, second), isFalse);
    expect(second.isClosed, isFalse);
    expect(clients, hasLength(2));
  });
}
