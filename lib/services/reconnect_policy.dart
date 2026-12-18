import 'dart:math';

/// How hard, how often, and for how long this app retries a connection.
///
/// Two places reconnect: a chat runtime rebuilding its own transport, and
/// [AdsmBridgePool.acquire] opening the shared bridge a host's chats all ride
/// on. They had separate, unrelated rules — one an unbounded `while (true)`
/// with no delay, the other a doubling backoff with a ceiling — and the
/// unbounded one turned opening a single chat on a flaky host into a login
/// storm against the bastion. A connection attempt is a connection attempt;
/// the numbers differ, the rules should not.
///
/// A value object, so the numbers can be read, compared and swapped out in a
/// test rather than being thirty lines apart from the loop they govern.
class ReconnectPolicy {
  const ReconnectPolicy({
    required this.maxAttempts,
    required this.firstBackoff,
    required this.maxBackoff,
    required this.jitter,
    required this.stableAfter,
  });

  /// Maximum automatic attempts before we stop and wait for the user.
  final int maxAttempts;

  /// Delay after the first failure; each one after that doubles it.
  final Duration firstBackoff;

  /// Ceiling on that doubling.
  final Duration maxBackoff;

  /// Random spread added to each delay. Keeps several chats on the same host
  /// from retrying in lockstep (and, through them, several SSH logins from
  /// arriving at the bastion in the same millisecond).
  final Duration jitter;

  /// How long a new connection must survive before it counts as a good one.
  ///
  /// The attempt counter used to reset the moment a session attached, which
  /// is before anything is known about it. A bridge that died seconds later
  /// therefore reconnected from attempt zero every time: the backoff stayed
  /// at its first step and [maxAttempts] was never reached, so the loop ran
  /// unbounded and silent. One host showed 16 jump-host logins in 14 minutes,
  /// tightening to one every ten seconds.
  ///
  /// Connecting is not succeeding. Staying connected is.
  final Duration stableAfter;

  /// One chat's own transport. Ten attempts from one second to thirty.
  static ReconnectPolicy chatBridge = const ReconnectPolicy(
    maxAttempts: 10,
    firstBackoff: Duration(seconds: 1),
    maxBackoff: Duration(seconds: 30),
    jitter: Duration(milliseconds: 400),
    stableAfter: Duration(seconds: 60),
  );

  /// One `acquire` of the shared host bridge.
  ///
  /// Every lap here is a full SSH login — two for a jumped host, because the
  /// bastion is dialled as well — so the budget is small and the quiet period
  /// flat rather than doubling: the caller is a user waiting for a chat to
  /// open, not a background retry loop.
  static ReconnectPolicy bridgeAcquire = const ReconnectPolicy(
    maxAttempts: 3,
    firstBackoff: Duration(milliseconds: 500),
    maxBackoff: Duration(milliseconds: 500),
    jitter: Duration.zero,
    stableAfter: Duration(seconds: 60),
  );

  /// Delay before attempt number [attempt] (zero-based), jitter included.
  Duration backoffFor(int attempt, {Random? random}) {
    // Clamp the shift: a counter that somehow ran past 62 would otherwise
    // wrap to a negative delay rather than to the ceiling.
    final doubled = firstBackoff.inMilliseconds * (1 << min(attempt, 30));
    final capped = min(doubled, maxBackoff.inMilliseconds);
    final spread = jitter.inMilliseconds;
    final jitterMs = spread <= 0 ? 0 : (random ?? _random).nextInt(spread);
    return Duration(milliseconds: capped + jitterMs);
  }

  /// Whether [attempts] failures is the point to stop and say so.
  bool exhausted(int attempts) => attempts >= maxAttempts;

  /// Whether a connection opened at [since] has now held long enough to clear
  /// the backoff. Takes [now] so a test does not have to wait a minute of
  /// wall clock for the answer.
  bool heldLongEnough({required DateTime since, required DateTime now}) =>
      now.difference(since) >= stableAfter;

  /// Whether a chat nobody is looking at may spend one connection on draining
  /// its queue.
  ///
  /// A background chat normally does not fight for a socket: the host is
  /// durable and the chat reconnects when it is opened. But a runtime closed
  /// with something still queued has nothing that will ever send it — every
  /// drain point needs a live session — so the message sat for days while the
  /// chat showed it as sent. One attempt covers that; [wakeSpent] stops a
  /// switched-off host from being dialled forever in the background.
  bool mayWakeUnfocused({required bool wakeSpent, required bool hasWork}) =>
      !wakeSpent && hasWork;

  ReconnectPolicy copyWith({
    int? maxAttempts,
    Duration? firstBackoff,
    Duration? maxBackoff,
    Duration? jitter,
    Duration? stableAfter,
  }) => ReconnectPolicy(
    maxAttempts: maxAttempts ?? this.maxAttempts,
    firstBackoff: firstBackoff ?? this.firstBackoff,
    maxBackoff: maxBackoff ?? this.maxBackoff,
    jitter: jitter ?? this.jitter,
    stableAfter: stableAfter ?? this.stableAfter,
  );

  static final _random = Random();
}
