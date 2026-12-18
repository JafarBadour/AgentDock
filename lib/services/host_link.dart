import 'dart:async';

import 'package:flutter/foundation.dart' show visibleForTesting;

import '../data/secure/safe_log.dart';
import 'adsm_client.dart';

/// What one supervisor check decided.
enum HostLinkVerdict {
  /// The host has been heard from recently; nothing to do.
  fresh,

  /// Quiet for too long, but the probe came back — the link is fine.
  probedAlive,

  /// Quiet, and the probe did not come back. The bridge was closed.
  closed,

  /// The bridge is already gone; there is nothing left to supervise.
  gone,
}

/// The one owner of a shared ADSM bridge's liveness.
///
/// Three subsystems ride one [AdsmClient] per host — each chat's
/// `session.subscribe` stream, the `HostLiveSync` digest link, and the Archon
/// relay — and until 0.7.20 one of them closed it: the chat status poll gave
/// up after two unanswered 8-second `agents.list` calls. Those go unanswered
/// under exactly the condition the poll was watching for — a turn spraying
/// tool frames, which dispatch serially ahead of the reply — so a busy agent
/// tore down every chat on its host. Nothing else was asking whether the link
/// was alive, so nothing else was in a position to object.
///
/// Liveness is now one question asked in one place: has *anything* arrived
/// from the host lately. The host ticks every 10 s on its own, so silence
/// past [quietAfter] is real; one `ping` confirms it before the bridge goes,
/// because a tick can be missed for reasons that are not a dead socket (a
/// daemon that has not been upgraded yet does not tick at all — treated as
/// unknown, never as dead, which is why the probe decides and not the clock).
///
/// Re-opening is not this object's business: backoff and the attempt ceiling
/// live in [AdsmBridgePool.acquire], and each borrower reconnects through its
/// own path once the `closed` event reaches it.
class HostLinkSupervisor {
  HostLinkSupervisor({
    required AdsmClient client,
    required this.hostLabel,
    int Function()? subscribers,
    this.quietAfter = const Duration(seconds: 25),
    this.probeTimeout = const Duration(seconds: 8),
    this.checkEvery = const Duration(seconds: 5),
    DateTime Function()? clock,
    Future<void> Function()? probe,
    Future<void> Function()? closeBridge,
  }) : _client = client,
       _subscribers = subscribers,
       _clock = clock ?? DateTime.now,
       _probe = probe,
       _closeBridge = closeBridge {
    _since = _clock();
  }

  final AdsmClient _client;

  /// Host alias, for the one log line that explains a closed bridge.
  final String hostLabel;

  /// 2.5 host ticks. One missed beat is a slow moment; three is a dead link.
  final Duration quietAfter;

  /// How long the confirming `ping` may take before the bridge is given up on.
  final Duration probeTimeout;

  /// How often [check] runs. Finer than [quietAfter] so the decision lands
  /// within a few seconds of the silence becoming real.
  final Duration checkEvery;

  final int Function()? _subscribers;
  final DateTime Function() _clock;
  final Future<void> Function()? _probe;
  final Future<void> Function()? _closeBridge;

  /// Stands in for the first inbound frame: a bridge that has said nothing
  /// since it was opened is as quiet as one that went silent later.
  late DateTime _since;

  Timer? _timer;
  bool _checking = false;
  bool _stopped = false;

  /// Last verdict, for tests and the status sheet.
  HostLinkVerdict? lastVerdict;

  void start() {
    if (_stopped || _timer != null) return;
    _timer = Timer.periodic(checkEvery, (_) => unawaited(check()));
  }

  void stop() {
    _stopped = true;
    _timer?.cancel();
    _timer = null;
  }

  /// How long the host has been silent as of now.
  Duration get silentFor =>
      _clock().difference(_client.lastInboundAt ?? _since);

  /// One decision. Exposed so the rules can be exercised against a fake clock
  /// instead of waiting out real seconds.
  @visibleForTesting
  Future<HostLinkVerdict> check() async {
    if (_stopped) return HostLinkVerdict.gone;
    if (!_client.isOpen) {
      stop();
      return lastVerdict = HostLinkVerdict.gone;
    }
    if (_checking) return lastVerdict ?? HostLinkVerdict.fresh;
    final quiet = silentFor;
    if (quiet < quietAfter) return lastVerdict = HostLinkVerdict.fresh;

    _checking = true;
    try {
      final probe = _probe;
      if (probe != null) {
        await probe().timeout(probeTimeout);
      } else {
        await _client.request('ping', const {}, timeout: probeTimeout);
      }
      return lastVerdict = HostLinkVerdict.probedAlive;
    } catch (e) {
      final subs = _subscribers?.call();
      // The one line that explains why N chats are reconnecting. Every
      // incident on 2026-12-18 was read off host logs because the app could
      // not say which side gave up, or why.
      SafeLog.d(
        'bridge.close host=$hostLabel reason=probe-failed '
        'lastInboundMsAgo=${quiet.inMilliseconds} '
        'subscribers=${subs ?? '?'} error=$e',
      );
      stop();
      try {
        await (_closeBridge ?? _client.close)();
      } catch (_) {}
      return lastVerdict = HostLinkVerdict.closed;
    } finally {
      _checking = false;
    }
  }
}
