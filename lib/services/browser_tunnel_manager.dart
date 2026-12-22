import 'dart:async';

import 'package:flutter/foundation.dart';

import '../data/models/host.dart';
import '../data/secure/safe_log.dart';
import 'ssh_tunnel_service.dart';

/// How a host's tunnel is doing, for the chip above the page.
enum HostTunnelPhase { idle, connecting, up, failed }

@immutable
class HostTunnelStatus {
  const HostTunnelStatus({required this.phase, this.tunnel, this.error});

  static const idle = HostTunnelStatus(phase: HostTunnelPhase.idle);

  final HostTunnelPhase phase;
  final HostTunnel? tunnel;
  final String? error;

  bool get isUp => phase == HostTunnelPhase.up && tunnel != null;
}

/// Builds the engine for one host. Replaced in tests by a fake.
typedef HostTunnelEngineFactory = HostTunnelEngine Function(Host host);

/// One SSH proxy per host, started when a browser on it opens and dropped
/// again once nothing has used it for a while.
///
/// Per host, not per browser: two browsers on the same machine share one SSH
/// login, and a tunnel outlives the screen so flicking between a browser and
/// the list does not re-authenticate every time. Each host's engine binds its
/// own ephemeral loopback port, so hosts never fight over 1080.
class BrowserTunnelManager extends ChangeNotifier {
  BrowserTunnelManager({
    required HostTunnelEngineFactory createEngine,
    this.idleTimeout = const Duration(minutes: 10),
  }) : _createEngine = createEngine;

  final HostTunnelEngineFactory _createEngine;

  /// How long a tunnel with no open browser is kept before it is torn down.
  final Duration idleTimeout;

  final Map<String, _HostTunnel> _hosts = {};
  bool _disposed = false;

  /// Hosts that currently have an engine — up, connecting, or failed.
  Iterable<String> get hostIds => _hosts.keys;

  HostTunnelStatus statusFor(String hostId) =>
      _hosts[hostId]?.status ?? HostTunnelStatus.idle;

  /// The live proxy for [host], starting it if needed.
  ///
  /// Every call takes a hold on the tunnel; call [release] when the browser
  /// that asked closes, or the tunnel never reaches its idle timer.
  Future<HostTunnel> ensure(Host host) {
    final entry = _hosts.putIfAbsent(host.id, _HostTunnel.new);
    entry.holders++;
    entry.idle?.cancel();
    entry.idle = null;

    final engine = entry.engine;
    if (engine != null && engine.isRunning && engine.active != null) {
      return Future.value(engine.active);
    }
    // Two browsers on the same host opening at once must not each start an
    // SSH login; the second rides the first one's attempt.
    final inFlight = entry.starting;
    if (inFlight != null) return inFlight;

    final started = _start(host, entry);
    entry.starting = started;
    return started;
  }

  Future<HostTunnel> _start(Host host, _HostTunnel entry) async {
    var engine = entry.engine;
    if (engine == null) {
      engine = _createEngine(host);
      // Drops and automatic reconnects happen inside the engine; without
      // this the host chip would still claim "up" after the link died.
      engine.addListener(_notify);
      entry.engine = engine;
    }
    _notify();
    try {
      // Port 0: every host gets its own loopback port, so a second tunnel
      // does not fail to bind because the first one took the default.
      return await engine.start(host, preferredPort: 0);
    } catch (e) {
      SafeLog.d('browser tunnel for ${host.displayLabel} failed', e);
      rethrow;
    } finally {
      entry.starting = null;
      _notify();
    }
  }

  /// Give up one hold taken by [ensure]; the last one starts the idle timer.
  void release(String hostId) {
    final entry = _hosts[hostId];
    if (entry == null) return;
    if (entry.holders > 0) entry.holders--;
    if (entry.holders > 0) return;
    entry.idle?.cancel();
    entry.idle = Timer(idleTimeout, () {
      // Re-check: a browser may have been reopened inside the window.
      if (_hosts[hostId]?.holders == 0) unawaited(stop(hostId));
    });
  }

  /// Tear a host's tunnel down now, whoever is holding it.
  Future<void> stop(String hostId) async {
    final entry = _hosts.remove(hostId);
    if (entry == null) return;
    entry.idle?.cancel();
    final engine = entry.engine;
    entry.engine = null;
    if (engine != null) {
      engine.removeListener(_notify);
      try {
        // stop() before dispose(): dispose tears the SSH down without telling
        // the keep-alive, which would leave a foreground notification for a
        // tunnel that no longer exists.
        await engine.stop();
      } catch (e) {
        SafeLog.d('browser tunnel stop failed', e);
      }
      engine.dispose();
    }
    _notify();
  }

  Future<void> stopAll() async {
    for (final id in _hosts.keys.toList()) {
      await stop(id);
    }
  }

  void _notify() {
    if (_disposed) return;
    notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    for (final entry in _hosts.values) {
      entry.idle?.cancel();
      final engine = entry.engine;
      if (engine != null) {
        engine.removeListener(_notify);
        unawaited(engine.stop().catchError((Object e) {
          SafeLog.d('browser tunnel stop on dispose failed', e);
        }));
        engine.dispose();
      }
    }
    _hosts.clear();
    super.dispose();
  }
}

class _HostTunnel {
  HostTunnelEngine? engine;
  Future<HostTunnel>? starting;
  int holders = 0;
  Timer? idle;

  HostTunnelStatus get status {
    final e = engine;
    if (e == null) return HostTunnelStatus.idle;
    final active = e.active;
    if (e.isRunning && active != null) {
      return HostTunnelStatus(phase: HostTunnelPhase.up, tunnel: active);
    }
    if (e.busy || starting != null) {
      return const HostTunnelStatus(phase: HostTunnelPhase.connecting);
    }
    final error = e.lastError;
    if (error != null) {
      return HostTunnelStatus(phase: HostTunnelPhase.failed, error: error);
    }
    return HostTunnelStatus.idle;
  }
}
