// One tunnel per host, and only for as long as a browser is using it.
//
// Without a fake engine none of this is testable without an SSH server, and
// the two failures that matter — two SSH logins for one host, and a tunnel
// left running for hours after the last browser closed — are invisible until
// a user's phone is warm.
import 'package:agenthorde/data/models/host.dart';
import 'package:agenthorde/services/browser_tunnel_manager.dart';
import 'package:agenthorde/services/ssh_tunnel_service.dart';
import 'package:fake_async/fake_async.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';

Host _host(String id) => Host(
      id: id,
      alias: id,
      hostname: '$id.example',
      username: 'u',
      createdAt: DateTime(2026, 1, 1),
    );

class _FakeEngine extends ChangeNotifier implements HostTunnelEngine {
  _FakeEngine(this.hostId, this.port);

  final String hostId;
  final int port;

  int starts = 0;
  int stops = 0;
  bool disposed = false;
  bool failNext = false;

  HostTunnel? _active;
  String? _error;
  bool _busy = false;

  @override
  HostTunnel? get active => _active;

  @override
  bool get isRunning => _active != null;

  @override
  String? get lastError => _error;

  @override
  bool get busy => _busy;

  @override
  Future<HostTunnel> start(Host host, {int? preferredPort}) async {
    starts++;
    _busy = true;
    notifyListeners();
    await Future<void>.delayed(const Duration(milliseconds: 10));
    _busy = false;
    if (failNext) {
      _error = 'no route to host';
      notifyListeners();
      throw StateError(_error!);
    }
    _error = null;
    _active = HostTunnel(
      hostId: host.id,
      hostLabel: host.displayLabel,
      bindHost: '127.0.0.1',
      port: port,
      kind: HostProxyKind.socks5,
    );
    notifyListeners();
    return _active!;
  }

  @override
  Future<void> stop() async {
    stops++;
    _active = null;
    notifyListeners();
  }

  @override
  void dispose() {
    disposed = true;
    super.dispose();
  }
}

/// Manager plus the engines it built, in creation order.
({BrowserTunnelManager manager, List<_FakeEngine> engines}) _build({
  Duration idle = const Duration(minutes: 10),
}) {
  final engines = <_FakeEngine>[];
  var port = 9000;
  final manager = BrowserTunnelManager(
    idleTimeout: idle,
    createEngine: (host) {
      final engine = _FakeEngine(host.id, port++);
      engines.add(engine);
      return engine;
    },
  );
  return (manager: manager, engines: engines);
}

void main() {
  test('one engine per host, on its own port', () {
    fakeAsync((async) {
      final (:manager, :engines) = _build();
      HostTunnel? a;
      HostTunnel? b;
      manager.ensure(_host('h1')).then((t) => a = t);
      manager.ensure(_host('h2')).then((t) => b = t);
      async.elapse(const Duration(milliseconds: 50));

      expect(engines, hasLength(2));
      expect(a!.hostId, 'h1');
      expect(b!.hostId, 'h2');
      expect(
        a!.port,
        isNot(b!.port),
        reason: 'two hosts cannot share one loopback port',
      );
      manager.dispose();
    });
  });

  test('a second browser on the same host rides the first tunnel', () {
    fakeAsync((async) {
      final (:manager, :engines) = _build();
      final host = _host('h1');
      HostTunnel? first;
      HostTunnel? second;
      // Both opened before the SSH login finished: the classic double login.
      manager.ensure(host).then((t) => first = t);
      manager.ensure(host).then((t) => second = t);
      async.elapse(const Duration(milliseconds: 50));

      expect(engines, hasLength(1));
      expect(engines.single.starts, 1);
      expect(identical(first, second), isTrue);

      // And once it is up, reopening does not start it again.
      manager.ensure(host);
      async.elapse(const Duration(milliseconds: 50));
      expect(engines.single.starts, 1);
      manager.dispose();
    });
  });

  test('the tunnel outlives the screen, then stops on the idle timer', () {
    fakeAsync((async) {
      final (:manager, :engines) = _build(idle: const Duration(minutes: 10));
      final host = _host('h1');
      manager.ensure(host);
      async.elapse(const Duration(milliseconds: 50));
      expect(manager.statusFor('h1').isUp, isTrue);

      manager.release('h1');
      // Flicking back to the list must not cost a reconnect.
      async.elapse(const Duration(minutes: 9));
      expect(engines.single.stops, 0);
      expect(manager.statusFor('h1').isUp, isTrue);

      async.elapse(const Duration(minutes: 2));
      expect(engines.single.stops, 1);
      expect(engines.single.disposed, isTrue);
      expect(manager.statusFor('h1').phase, HostTunnelPhase.idle);
      manager.dispose();
    });
  });

  test('reopening inside the idle window keeps the same tunnel', () {
    fakeAsync((async) {
      final (:manager, :engines) = _build(idle: const Duration(minutes: 10));
      final host = _host('h1');
      manager.ensure(host);
      async.elapse(const Duration(milliseconds: 50));
      manager.release('h1');
      async.elapse(const Duration(minutes: 5));

      manager.ensure(host);
      async.elapse(const Duration(minutes: 20));
      expect(engines, hasLength(1));
      expect(engines.single.starts, 1);
      expect(engines.single.stops, 0, reason: 'the hold cancels the timer');
      manager.dispose();
    });
  });

  test('re-ensure after a stop builds a fresh engine', () {
    fakeAsync((async) {
      final (:manager, :engines) = _build(idle: const Duration(minutes: 1));
      final host = _host('h1');
      manager.ensure(host);
      async.elapse(const Duration(milliseconds: 50));
      manager.release('h1');
      async.elapse(const Duration(minutes: 2));
      expect(manager.statusFor('h1').phase, HostTunnelPhase.idle);

      manager.ensure(host);
      async.elapse(const Duration(milliseconds: 50));
      expect(engines, hasLength(2));
      expect(manager.statusFor('h1').isUp, isTrue);
      manager.dispose();
    });
  });

  test('a failed start is reported as failed, with the reason', () {
    fakeAsync((async) {
      final engines = <_FakeEngine>[];
      final manager = BrowserTunnelManager(
        createEngine: (host) {
          final engine = _FakeEngine(host.id, 9000)..failNext = true;
          engines.add(engine);
          return engine;
        },
      );
      Object? thrown;
      manager.ensure(_host('h1')).catchError((Object e) {
        thrown = e;
        throw e;
      }).ignore();
      async.elapse(const Duration(milliseconds: 50));

      expect(thrown, isStateError);
      final status = manager.statusFor('h1');
      expect(status.phase, HostTunnelPhase.failed);
      expect(status.error, contains('no route to host'));
      manager.dispose();
    });
  });

  test('stop() tears a tunnel down before disposing its engine', () {
    fakeAsync((async) {
      final (:manager, :engines) = _build();
      manager.ensure(_host('h1'));
      async.elapse(const Duration(milliseconds: 50));

      manager.stop('h1');
      async.flushMicrotasks();
      // stop() first: dispose() alone never tells the keep-alive, leaving a
      // foreground notification for a tunnel that is gone.
      expect(engines.single.stops, 1);
      expect(engines.single.disposed, isTrue);
      expect(manager.hostIds, isEmpty);
      manager.dispose();
    });
  });
}
