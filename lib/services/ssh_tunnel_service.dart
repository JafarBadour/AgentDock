import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dartssh2/dartssh2.dart';
import 'package:flutter/foundation.dart';

import '../data/models/host.dart';
import '../data/secure/safe_log.dart';
import 'background_keep_alive.dart';
import 'local_host_bootstrap.dart';
import 'local_notification_service.dart';
import 'ssh_service.dart';

/// Local proxy protocol exposed by [HostTunnelService].
enum HostProxyKind {
  socks5,
  http,
}

extension HostProxyKindLabel on HostProxyKind {
  String get label => switch (this) {
        HostProxyKind.socks5 => 'SOCKS5',
        HostProxyKind.http => 'HTTP',
      };

  int get defaultPort => switch (this) {
        HostProxyKind.socks5 => 1080,
        HostProxyKind.http => 8080,
      };
}

/// Active local proxy tunnel over SSH (ssh -D / HTTP CONNECT).
///
/// The in-app browser points its WebView at [endpoint]; everything it fetches
/// leaves from the host, not from the phone.
class HostTunnel {
  const HostTunnel({
    required this.hostId,
    required this.hostLabel,
    required this.bindHost,
    required this.port,
    required this.kind,
  });

  final String hostId;
  final String hostLabel;
  final String bindHost;
  final int port;
  final HostProxyKind kind;

  String get endpoint => '$bindHost:$port';
}

/// Rolling-window cap on automatic reconnects.
///
/// A plain attempt counter was reset by every *successful* reconnect, so a
/// link that dropped every thirty seconds reconnected forever — each one a
/// full SSH login, a notification, and a keep-alive flap.
@visibleForTesting
class ReconnectWindow {
  ReconnectWindow({
    this.limit = 3,
    this.window = const Duration(minutes: 5),
    DateTime Function()? clock,
  }) : _now = clock ?? DateTime.now;

  final int limit;
  final Duration window;
  final DateTime Function() _now;
  final List<DateTime> _attempts = [];

  bool get allowed {
    final cutoff = _now().subtract(window);
    _attempts.removeWhere((t) => t.isBefore(cutoff));
    return _attempts.length < limit;
  }

  void record() => _attempts.add(_now());

  /// The user asked for this one; forgive the history.
  void reset() => _attempts.clear();
}

/// What [BrowserTunnelManager] needs of a tunnel, so a test can hand it a
/// fake instead of an SSH connection.
abstract class HostTunnelEngine implements Listenable {
  /// The listening proxy, or null when nothing is up.
  HostTunnel? get active;

  bool get isRunning;

  /// Why the last attempt (or the last drop) failed, for the host chip.
  String? get lastError;

  /// True while connecting — the chip says "connecting".
  bool get busy;

  Future<HostTunnel> start(Host host, {int? preferredPort});

  Future<void> stop();

  void dispose();
}

/// One local proxy over a dedicated SSH session to one host.
///
/// [BrowserTunnelManager] keeps an instance per host, each on its own
/// loopback port.
class HostTunnelService extends ChangeNotifier implements HostTunnelEngine {
  HostTunnelService(
    this._ssh, {
    LocalNotificationService? notifications,
    BackgroundKeepAlive? keepAlive,
  })  : _notifications = notifications,
        _keepAlive = keepAlive;

  final SshService _ssh;
  final LocalNotificationService? _notifications;
  final BackgroundKeepAlive? _keepAlive;

  static const bindHost = '127.0.0.1';

  SSHClient? _client;
  SSHDynamicForward? _socksForward;
  HttpConnectProxyServer? _httpProxy;
  HostTunnel? _active;
  Host? _lastHost;
  HostProxyKind _lastKind = HostProxyKind.socks5;
  String? _error;
  bool _busy = false;
  bool _userStopped = true;
  bool _dropHandling = false;
  bool _reconnectInFlight = false;
  int _generation = 0;
  Timer? _healthTimer;

  /// Caps how often a flapping link is reconnected on its own.
  final ReconnectWindow _reconnects = ReconnectWindow();

  @override
  HostTunnel? get active => _active;
  @override
  String? get lastError => _error;
  @override
  bool get busy => _busy;
  HostProxyKind get lastKind => _lastKind;

  @override
  bool get isRunning {
    if (_active == null || _client == null || _client!.isClosed) return false;
    if (_active!.kind == HostProxyKind.socks5) {
      return !(_socksForward?.isClosed ?? true);
    }
    return !(_httpProxy?.isClosed ?? true);
  }

  @override
  Future<HostTunnel> start(
    Host host, {
    HostProxyKind kind = HostProxyKind.socks5,
    int? preferredPort,
  }) async {
    if (isDesktopLocalHostPlatform && isLocalThisComputerHost(host)) {
      throw StateError(
        'A browser tunnel needs a remote SSH host — pick a host other than '
        'This Mac/PC.',
      );
    }

    _busy = true;
    _error = null;
    _userStopped = false;
    // The auto-reconnect path comes through here too; only a start the user
    // asked for forgives the window.
    if (!_reconnectInFlight) _reconnects.reset();
    notifyListeners();

    try {
      await _teardown(notify: false, clearActive: true);

      final client = await _ssh.connectExclusive(host).timeout(
        const Duration(seconds: 45),
        onTimeout: () => throw TimeoutException(
          'Timed out opening SSH to ${host.displayLabel}.',
        ),
      );

      final portHint = preferredPort ?? kind.defaultPort;
      late final String boundHost;
      late final int boundPort;

      if (kind == HostProxyKind.socks5) {
        SSHDynamicForward forward;
        try {
          forward = await client.forwardDynamic(
            bindHost: bindHost,
            bindPort: portHint,
          );
        } catch (e) {
          SafeLog.d('SOCKS bind $portHint failed, trying ephemeral', e);
          forward = await client.forwardDynamic(bindHost: bindHost);
        }
        _socksForward = forward;
        boundHost = forward.host;
        boundPort = forward.port;
      } else {
        HttpConnectProxyServer http;
        Future<SSHSocket> openTunnel(String h, int p) =>
            client.forwardLocal(h, p);
        bool isLive() => !client.isClosed;
        try {
          http = await HttpConnectProxyServer.bind(
            bindHost: bindHost,
            bindPort: portHint,
            openTunnel: openTunnel,
            isLive: isLive,
          );
        } catch (e) {
          SafeLog.d('HTTP proxy bind $portHint failed, trying ephemeral', e);
          http = await HttpConnectProxyServer.bind(
            bindHost: bindHost,
            bindPort: 0,
            openTunnel: openTunnel,
            isLive: isLive,
          );
        }
        _httpProxy = http;
        boundHost = http.host;
        boundPort = http.port;
      }

      _client = client;
      _lastHost = host;
      _lastKind = kind;
      _active = HostTunnel(
        hostId: host.id,
        hostLabel: host.displayLabel,
        bindHost: boundHost.isEmpty ? bindHost : boundHost,
        port: boundPort,
        kind: kind,
      );
      _watchClient(client);
      _startHealthTimer();
      await _syncKeepAlive();

      SafeLog.d(
        '${kind.label} tunnel up on ${_active!.endpoint} via ${host.displayLabel}',
      );
      return _active!;
    } catch (e) {
      _error = e.toString();
      SafeLog.d('proxy start failed', e);
      await _teardown(notify: false, clearActive: true);
      rethrow;
    } finally {
      _busy = false;
      notifyListeners();
    }
  }

  @override
  Future<void> stop({bool notify = true}) async {
    _userStopped = true;
    _reconnects.reset();
    await _teardown(notify: false, clearActive: true);
    _error = null;
    await _syncKeepAlive();
    if (notify) notifyListeners();
  }

  void _watchClient(SSHClient client) {
    final gen = ++_generation;
    // [done] completes when the transport dies — including silent drops.
    unawaited(
      client.done.then((_) {
        if (gen != _generation) return;
        unawaited(_onTransportLost('SSH session closed'));
      }).catchError((Object e) {
        if (gen != _generation) return;
        unawaited(_onTransportLost('SSH session error: $e'));
      }),
    );
  }

  void _startHealthTimer() {
    _healthTimer?.cancel();
    _healthTimer = Timer.periodic(const Duration(seconds: 20), (_) {
      unawaited(_healthTick());
    });
  }

  Future<void> _healthTick() async {
    final client = _client;
    if (_userStopped || client == null || _busy) return;
    if (client.isClosed) {
      await _onTransportLost('SSH transport closed');
      return;
    }
    try {
      await client.ping().timeout(const Duration(seconds: 8));
    } catch (e) {
      SafeLog.d('tunnel SSH health ping failed', e);
      await _onTransportLost('SSH keep-alive failed — connection dropped');
    }
  }

  Future<void> _onTransportLost(String reason) async {
    if (_userStopped || _dropHandling) return;
    if (_active == null && _client == null) return;
    _dropHandling = true;
    try {
      final was = _active;
      final host = _lastHost;
      final kind = _lastKind;
      SafeLog.d('browser tunnel lost: $reason');

      await _teardown(notify: false, clearActive: true);
      _error = reason;
      notifyListeners();
      await _syncKeepAlive();

      final endpoint = was?.endpoint ?? 'proxy';
      await _notifications?.notifyTunnelStatus(
        title: 'Browser tunnel dropped',
        body: '$endpoint — $reason. Reconnecting…',
      );

      if (host != null && !_userStopped && _reconnects.allowed) {
        _reconnects.record();
        _busy = true;
        _reconnectInFlight = true;
        notifyListeners();
        try {
          await start(host, kind: kind);
          await _notifications?.notifyTunnelStatus(
            title: 'Browser tunnel restored',
            body: '${_active?.endpoint ?? endpoint} is listening again.',
          );
        } catch (e) {
          _error = 'Dropped ($reason). Reconnect failed: $e';
          SafeLog.d('browser tunnel reconnect failed', e);
          await _notifications?.notifyTunnelStatus(
            title: 'Browser tunnel dropped',
            body: 'Could not reconnect. Reopen the browser to try again.',
          );
          notifyListeners();
        } finally {
          _reconnectInFlight = false;
          _busy = false;
          notifyListeners();
        }
      } else if (!_userStopped) {
        if (host != null) {
          _error =
              'Dropped ($reason). This link has dropped '
              '${_reconnects.limit} times in the last '
              '${_reconnects.window.inMinutes} minutes — not reconnecting again '
              'on its own.';
          notifyListeners();
        }
        await _notifications?.notifyTunnelStatus(
          title: 'Browser tunnel dropped',
          body: 'Open the Browser tab and load a page to try again.',
        );
      }
    } finally {
      _dropHandling = false;
    }
  }

  Future<void> _syncKeepAlive() async {
    final keep = _keepAlive;
    if (keep == null) return;
    try {
      final key = _lastHost?.id ?? 'tunnel';
      if (isRunning && _active != null) {
        await keep.setTunnelActive(
          key,
          '${_active!.endpoint} via ${_active!.hostLabel}',
        );
      } else {
        await keep.setTunnelActive(key, null);
      }
    } catch (e) {
      SafeLog.d('browser tunnel keep-alive sync failed', e);
    }
  }

  Future<void> _teardown({
    required bool notify,
    required bool clearActive,
  }) async {
    _generation++;
    _healthTimer?.cancel();
    _healthTimer = null;

    final socks = _socksForward;
    final http = _httpProxy;
    final client = _client;
    _socksForward = null;
    _httpProxy = null;
    _client = null;
    if (clearActive) _active = null;

    if (socks != null && !socks.isClosed) {
      try {
        await socks.close();
      } catch (e) {
        SafeLog.d('SOCKS forward close', e);
      }
    }
    if (http != null && !http.isClosed) {
      try {
        await http.close();
      } catch (e) {
        SafeLog.d('HTTP proxy close', e);
      }
    }
    if (client != null) {
      try {
        client.close();
      } catch (e) {
        SafeLog.d('browser tunnel SSH close', e);
      }
    }
    if (notify) notifyListeners();
  }

  @override
  void dispose() {
    _userStopped = true;
    unawaited(_teardown(notify: false, clearActive: true));
    super.dispose();
  }
}

/// Opens a tunnel to `host:port`.
///
/// Normally one SSH `direct-tcpip` channel. Injectable so the CONNECT path can
/// be driven over a loopback socket in a test — this proxy shipped unable to
/// serve a single request and had no test that would have caught it.
typedef ProxyTunnelOpener = Future<SSHSocket> Function(String host, int port);

/// Minimal HTTP CONNECT proxy that tunnels via SSH direct-tcpip.
@visibleForTesting
class HttpConnectProxyServer {
  HttpConnectProxyServer._(this._server, this._openTunnel, this._isLive) {
    _sub = _server.listen(_handleClient);
  }

  final ServerSocket _server;
  final ProxyTunnelOpener _openTunnel;
  final bool Function() _isLive;
  late final StreamSubscription<Socket> _sub;
  final _active = <_HttpConnectSession>{};
  bool _closed = false;

  String get host => _server.address.address;
  int get port => _server.port;
  bool get isClosed => _closed;

  static bool _alwaysLive() => true;

  static Future<HttpConnectProxyServer> bind({
    required String bindHost,
    required int bindPort,
    required ProxyTunnelOpener openTunnel,
    bool Function() isLive = _alwaysLive,
  }) async {
    final server = await ServerSocket.bind(
      InternetAddress(bindHost, type: InternetAddressType.IPv4),
      bindPort,
    );
    return HttpConnectProxyServer._(server, openTunnel, isLive);
  }

  void _handleClient(Socket socket) {
    if (_closed || !_isLive()) {
      socket.destroy();
      return;
    }
    late final _HttpConnectSession session;
    session = _HttpConnectSession(
      socket: socket,
      openTunnel: _openTunnel,
      isLive: _isLive,
      onDone: () => _active.remove(session),
    );
    _active.add(session);
    unawaited(session.run());
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    await _sub.cancel();
    await _server.close();
    final copies = _active.toList();
    _active.clear();
    for (final s in copies) {
      await s.close();
    }
  }
}

class _HttpConnectSession {
  _HttpConnectSession({
    required this.socket,
    required this.openTunnel,
    required this.isLive,
    required this.onDone,
  });

  final Socket socket;
  final ProxyTunnelOpener openTunnel;
  final bool Function() isLive;
  final void Function() onDone;

  SSHSocket? _remote;
  StreamSubscription<List<int>>? _localSub;
  StreamSubscription<Uint8List>? _remoteSub;
  bool _closed = false;

  Future<void> run() async {
    try {
      // One subscription for the life of the connection. Reading the headers
      // with a subscription of its own and cancelling it left `run()` to call
      // `socket.listen` a second time on a single-subscription stream, so
      // every CONNECT died with `Bad state: Stream has already been listened
      // to` — HTTP proxy mode could never have worked.
      final (header, leftover) = await _readHeaders().timeout(
        const Duration(seconds: 15),
      );
      final first = header.split('\r\n').first;
      final match = RegExp(
        r'^CONNECT\s+([^:\s]+):(\d+)\s+HTTP/\d',
        caseSensitive: false,
      ).firstMatch(first);
      if (match == null) {
        socket.add(
          utf8.encode(
            'HTTP/1.1 405 Method Not Allowed\r\n'
            'Connection: close\r\n'
            'Content-Length: 0\r\n\r\n',
          ),
        );
        await socket.flush();
        await close();
        return;
      }
      final host = match.group(1)!;
      final port = int.parse(match.group(2)!);
      if (!isLive()) {
        throw StateError('SSH client closed');
      }
      _remote = await openTunnel(host, port).timeout(
        const Duration(seconds: 20),
      );
      socket.add(utf8.encode('HTTP/1.1 200 Connection Established\r\n\r\n'));
      await socket.flush();
      if (leftover.isNotEmpty) {
        _remote!.sink.add(leftover);
      }

      // Re-point the existing subscription at the tunnel rather than opening
      // a second one, then let the bytes that arrived behind the headers flow.
      final local = _localSub!;
      local.onData((data) {
        final remote = _remote;
        if (remote == null || _closed) return;
        remote.sink.add(data);
      });
      _remoteSub = _remote!.stream.listen(
        (data) {
          if (_closed) return;
          socket.add(data);
        },
        onError: (_) => unawaited(close()),
        onDone: () => unawaited(close()),
        cancelOnError: true,
      );
      if (local.isPaused) local.resume();
    } catch (e) {
      SafeLog.d('HTTP CONNECT failed', e);
      try {
        if (!_closed) {
          socket.add(
            utf8.encode(
              'HTTP/1.1 502 Bad Gateway\r\n'
              'Connection: close\r\n'
              'Content-Length: 0\r\n\r\n',
            ),
          );
        }
      } catch (_) {}
      await close();
    }
  }

  /// Read the CONNECT request line + headers off [_localSub], which stays
  /// attached afterwards and is re-pointed at the tunnel by [run].
  Future<(String, Uint8List)> _readHeaders() async {
    final buffer = BytesBuilder(copy: false);
    final completer = Completer<(String, Uint8List)>();
    final sub = socket.listen(null);
    _localSub = sub;
    sub
      ..onData((chunk) {
        if (completer.isCompleted) return;
        buffer.add(chunk);
        final bytes = buffer.toBytes();
        for (var i = 3; i < bytes.length; i++) {
          if (bytes[i - 3] == 13 &&
              bytes[i - 2] == 10 &&
              bytes[i - 1] == 13 &&
              bytes[i] == 10) {
            // Pause until run() has the tunnel, so bytes sent straight after
            // the headers are not dropped between the two handlers.
            sub.pause();
            completer.complete((
              utf8.decode(bytes.sublist(0, i + 1)),
              Uint8List.sublistView(bytes, i + 1),
            ));
            return;
          }
        }
        if (bytes.length > 65536) {
          completer.completeError(StateError('HTTP header too large'));
        }
      })
      ..onError((Object e) {
        if (!completer.isCompleted) completer.completeError(e);
        unawaited(close());
      })
      ..onDone(() {
        if (!completer.isCompleted) {
          completer.completeError(StateError('Client closed before headers'));
        }
        unawaited(close());
      });
    return completer.future;
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    try {
      await _localSub?.cancel();
    } catch (_) {}
    try {
      await _remoteSub?.cancel();
    } catch (_) {}
    try {
      await _remote?.close();
    } catch (_) {}
    try {
      socket.destroy();
    } catch (_) {}
    onDone();
  }
}
