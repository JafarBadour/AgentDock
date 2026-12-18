import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:dartssh2/dartssh2.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter/services.dart' show rootBundle;
import 'package:shared_preferences/shared_preferences.dart';

import '../data/local/app_database.dart';
import '../data/models/host.dart';
import 'agent_log.dart';
import '../data/models/remote_path.dart' as remote_path;
import '../data/secure/safe_log.dart';
import '../data/secure/secure_store.dart';
import 'adsm_build.g.dart';
import 'adsm_bundle.dart';
import 'adsm_version.dart';
import 'local_host_bootstrap.dart';
import 'remote_setup_guide.dart';
import 'ssh_host_keys.dart';
import 'ssh_no_delay_socket.dart';
import 'windows_local_agent.dart';

export 'ssh_host_keys.dart'
    show SshHostKeyPin, SshHostKeyMismatchException, SshHostKeyStore;

class SshConnectResult {
  const SshConnectResult({required this.ok, this.detail, this.error});

  final bool ok;
  final String? detail;
  final String? error;
}

class MissingToolException implements Exception {
  MissingToolException(this.tool, this.installHint);

  final String tool;
  final String installHint;

  @override
  String toString() => '$tool is not installed on the remote host.';
}

enum _BundledAdsmPush { ok, noAssets, failed }

/// What one ADSM probe learned about a host.
///
/// [build] is the content digest of the files the app last uploaded there, as
/// the daemon reports it; it — not [version] — decides whether the host is
/// replaced. A daemon too old to report one, or one installed by hand, leaves
/// it null, which reads as stale.
typedef _AdsmProbe = ({
  bool ok,
  bool hasBin,
  String? version,
  String? build,
  String raw,
});

/// Why a connection attempt failed, and whether retrying could ever help.
enum SshFailureKind {
  /// Bad credentials or an unusable key — retrying will never succeed and may
  /// trip fail2ban or lock the account.
  auth,

  /// No key configured on the device yet.
  missingKey,

  /// Host key rejected.
  hostKey,

  /// Transport-level problem: unreachable, refused, reset, timed out.
  network,

  /// A jump host answered, but refused to connect *through* to the target —
  /// wrong hostname/port, the target's sshd is down, or the bastion forbids
  /// forwarding. Distinct from [network] on purpose: every retry costs a full
  /// bastion login and gets the same answer, which is how one refused port
  /// turned into an auth storm.
  tunnel,

  /// Something the remote is missing, e.g. the Cursor CLI. Retrying the same
  /// connection cannot install it.
  tooling,

  unknown,
}

extension SshFailureKindX on SshFailureKind {
  /// Fatal failures must never be retried automatically.
  bool get isFatal =>
      this == SshFailureKind.auth ||
      this == SshFailureKind.missingKey ||
      this == SshFailureKind.hostKey ||
      this == SshFailureKind.tunnel ||
      this == SshFailureKind.tooling;
}

/// RFC 4254 §5.1 channel-open failure reason codes, as carried by
/// [SSHChannelOpenError.code].
const int kSshOpenAdministrativelyProhibited = 1;
const int kSshOpenConnectFailed = 2;

/// True when a channel open failed because the *far side of a tunnel* refused
/// the connection, rather than because the host is out of session slots.
///
/// OpenSSH reports a hit `MaxSessions` as reason 1 with the description
/// "open failed"; a `direct-tcpip` to a dead port is reason 2 with
/// "connect failed: Connection refused", and a bastion with
/// `AllowTcpForwarding no` is reason 1 with "administratively prohibited".
/// Matching on "open failed" alone reported all three as "too many sessions"
/// and retried them forever.
bool isSshTunnelOpenFailure(Object error) {
  if (error is SSHChannelOpenError) {
    if (error.code == kSshOpenConnectFailed) return true;
    final d = error.description.toLowerCase();
    return d.contains('connect failed') ||
        d.contains('connection refused') ||
        d.contains('administratively prohibited');
  }
  final t = error.toString().toLowerCase();
  if (t.contains('administratively prohibited')) return true;
  // Our own friendly rewrite and anything that wrapped the channel error.
  return t.contains('connect failed') &&
      (t.contains('sshchannelopenerror') ||
          t.contains('cannot reach') ||
          t.contains('connection refused'));
}

/// Classify an arbitrary error thrown from the SSH stack.
SshFailureKind classifySshFailure(Object error) {
  if (error is MissingToolException) return SshFailureKind.tooling;
  if (error is SSHAuthFailError) return SshFailureKind.auth;
  if (error is SSHKeyDecodeError) return SshFailureKind.missingKey;
  if (error is SSHHostkeyError) return SshFailureKind.hostKey;
  if (error is SshHostKeyMismatchException) return SshFailureKind.hostKey;
  if (isSshTunnelOpenFailure(error)) return SshFailureKind.tunnel;
  if (error is SSHAuthAbortError) {
    // Aborted auth is usually the socket dying mid-handshake.
    return SshFailureKind.network;
  }
  if (error is SSHSocketError ||
      error is SocketException ||
      error is TimeoutException ||
      error is SSHHandshakeError) {
    return SshFailureKind.network;
  }
  if (error is StateError) {
    final message = error.message.toLowerCase();
    if (message.contains('no ssh private key'))
      return SshFailureKind.missingKey;
    if (message.contains('passphrase') || message.contains('parse')) {
      return SshFailureKind.missingKey;
    }
  }
  final text = error.toString().toLowerCase();
  if (text.contains('adsm channel closed') ||
      text.contains('adsm closed') ||
      text.contains('adsm write failed') ||
      text.contains('acp connection closed') ||
      text.contains('acp connection error') ||
      text.contains('acp stdin closed') ||
      text.contains('connection closed') ||
      text.contains('transport is closed') ||
      text.contains('channel open') ||
      text.contains('broken pipe') ||
      text.contains('connection reset') ||
      text.contains('socketexception')) {
    return SshFailureKind.network;
  }
  return SshFailureKind.unknown;
}

/// True when the ADSM/ACP/SSH bridge dropped and auto-reconnect should handle it
/// without a sticky red banner.
bool isTransientBridgeError(Object error) {
  if (classifySshFailure(error) == SshFailureKind.network) return true;
  return isTransientBridgeErrorText(error.toString());
}

bool isTransientBridgeErrorText(String text) {
  final t = text.toLowerCase();
  return t.contains('adsm channel closed') ||
      t.contains('adsm closed') ||
      t.contains('adsm write failed') ||
      t.contains('acp connection closed') ||
      t.contains('acp connection error') ||
      t.contains('acp stdin closed') ||
      t.contains('connection closed') ||
      t.contains('transport is closed') ||
      t.contains('broken pipe') ||
      t.contains('connection reset') ||
      // Host idle-reaper closed the worker FIFO; ADSM revive / reconnect fixes it.
      t.contains('fifo not attached') ||
      t.contains('agent fifo recycled');
}

/// Claude/Cursor OAuth or API key rejected — user must re-authenticate.
bool isAgentAuthFailureText(String text) {
  final t = text.toLowerCase();
  return t.contains('authentication_failed') ||
      t.contains('errorkind\': \'authentication') ||
      t.contains('"errorkind":"authentication') ||
      t.contains('oauth access token has expired') ||
      t.contains('re-authenticate') ||
      t.contains('reauthenticate') ||
      (t.contains('401') &&
          (t.contains('oauth') ||
              t.contains('token') ||
              t.contains('unauthorized') ||
              t.contains('authenticate'))) ||
      t.contains('not logged in') ||
      t.contains('please run /login') ||
      t.contains('claude auth login') ||
      t.contains('agent login') ||
      // Codex: ACP `authentication required`, expired ChatGPT tokens, or a
      // rejected OPENAI_API_KEY (`invalid_api_key`).
      t.contains('authentication required') ||
      t.contains('invalid_api_key') ||
      t.contains('incorrect api key') ||
      t.contains('codex login');
}

/// ACP session id is gone (common after Stop/cancel on Claude).
bool isAcpSessionGoneText(String text) {
  final t = text.toLowerCase();
  if (t.contains('session not found') || t.contains('unknown session')) {
    return true;
  }
  // The Claude adapter reports a resume id it no longer holds as a missing
  // *resource*, naming the session only in the payload:
  // {'code': -32002, 'message': 'Resource not found', 'data': {'sessionId': …}}
  // Matching on the word "session" alone was never going to catch that, so the
  // chat kept the dead id, accepted messages and answered none of them.
  final namesSessionId = t.contains('sessionid') || t.contains('session_id');
  if (namesSessionId &&
      (t.contains('-32002') || t.contains('resource not found'))) {
    return true;
  }
  return t.contains('-32603') && t.contains('session');
}

/// Caps concurrent exec channels on one connection.
///
/// sshd's `MaxSessions` defaults to 10 channels per network connection. Now
/// that everything shares one connection per host, unbounded fan-out would hit
/// that ceiling and get channels refused.
@visibleForTesting
class SshChannelGate {
  SshChannelGate(this.limit);

  final int limit;
  int _active = 0;
  final Queue<Completer<void>> _waiting = Queue();

  bool get saturated => _active >= limit;

  /// Take a slot, waiting for one when the host is already at the cap.
  Future<void> acquire() async {
    if (_active >= limit) {
      final waiter = Completer<void>();
      _waiting.add(waiter);
      try {
        await waiter.future.timeout(
          const Duration(seconds: 45),
          onTimeout: () {
            _waiting.remove(waiter);
            throw TimeoutException(
              'SSH channel gate timed out — too many commands in flight',
            );
          },
        );
      } catch (e) {
        if (!waiter.isCompleted) {
          _waiting.remove(waiter);
        }
        rethrow;
      }
    }
    _active++;
  }

  /// Take a slot only when one is already free.
  ///
  /// For channels that outlive a single call (a PTY sign-in shell, a ProxyJump
  /// tunnel): they must not sit in [acquire]'s queue behind agent traffic, and
  /// the caller has a fallback when the answer is no.
  bool tryAcquire() {
    if (_active >= limit) return false;
    _active++;
    return true;
  }

  void release() {
    if (_active > 0) _active--;
    if (_waiting.isNotEmpty) _waiting.removeFirst().complete();
  }

  Future<T> run<T>(Future<T> Function() body) async {
    await acquire();
    try {
      return await body();
    } finally {
      release();
    }
  }
}

/// A host we just failed to reach *through its jump host*, and when to stop
/// short-circuiting. Without this, a per-chat retry loop re-authenticated at
/// the bastion once a second for as long as the target stayed down.
class _UnreachableHost {
  _UnreachableHost(this.error, this.until);

  final Object error;
  final DateTime until;

  bool get expired => DateTime.now().isAfter(until);
}

class _PooledHost {
  _PooledHost(this.connecting);

  Future<SSHClient> connecting;
  SSHClient? client;
  final SshChannelGate gate = SshChannelGate(6);
}

/// Quick host resource snapshot for the ADSM status sheet.
class HostSystemMetrics {
  const HostSystemMetrics({
    this.cpuPercent,
    this.memUsedBytes,
    this.memTotalBytes,
    this.diskFreeBytes,
    this.diskTotalBytes,
    this.error,
  });

  final double? cpuPercent;
  final int? memUsedBytes;
  final int? memTotalBytes;
  final int? diskFreeBytes;
  final int? diskTotalBytes;
  final String? error;

  bool get hasAny =>
      cpuPercent != null || memTotalBytes != null || diskFreeBytes != null;

  String get cpuLabel {
    final c = cpuPercent;
    if (c == null) return '—';
    return '${c.toStringAsFixed(c >= 10 ? 0 : 1)}%';
  }

  String get memoryLabel {
    final used = memUsedBytes;
    final total = memTotalBytes;
    if (used == null || total == null || total <= 0) return '—';
    final pct = (100.0 * used / total).clamp(0, 100);
    return '${_fmtBytes(used)} / ${_fmtBytes(total)} '
        '(${pct.toStringAsFixed(0)}%)';
  }

  String get diskFreeLabel {
    final free = diskFreeBytes;
    final total = diskTotalBytes;
    if (free == null) return '—';
    if (total == null || total <= 0) return _fmtBytes(free);
    final pct = (100.0 * free / total).clamp(0, 100);
    return '${_fmtBytes(free)} free of ${_fmtBytes(total)} '
        '(${pct.toStringAsFixed(0)}%)';
  }

  static String _fmtBytes(int bytes) {
    const kb = 1024.0;
    const mb = kb * 1024;
    const gb = mb * 1024;
    const tb = gb * 1024;
    final b = bytes.toDouble();
    if (b >= tb) return '${(b / tb).toStringAsFixed(1)} TB';
    if (b >= gb) return '${(b / gb).toStringAsFixed(1)} GB';
    if (b >= mb) return '${(b / mb).toStringAsFixed(0)} MB';
    if (b >= kb) return '${(b / kb).toStringAsFixed(0)} KB';
    return '$bytes B';
  }
}

/// SSH client wrapper. Secrets come from [SecureStore] only for the duration
/// of a connection attempt — never logged.
///
/// Connections are pooled per host and shared. Callers must **not** close the
/// client returned by [connect]; the pool owns its lifetime and evicts it when
/// it dies or fails a health check.
class SshService {
  SshService(this._secureStore, this._db, {SshHostKeyStore? hostKeyStore})
    : hostKeys = SshHostKeyVerifier(
        hostKeyStore ?? SharedPreferencesSshHostKeyStore(),
      );

  final SecureStore _secureStore;
  final AppDatabase _db;

  /// Trust-on-first-use host-key pins. Every connection — including each hop
  /// of a ProxyJump chain, which goes through [connect] under its own host id —
  /// is checked against one.
  final SshHostKeyVerifier hostKeys;

  final Map<String, _PooledHost> _pool = {};
  Timer? _healthTimer;
  bool _suspended = false;

  /// Hosts whose jump host refused to tunnel to them recently.
  final Map<String, _UnreachableHost> _unreachable = {};

  /// How long a refused tunnel suppresses further bastion logins.
  static const _unreachableTtl = Duration(seconds: 60);

  /// Hosts running an ADSM *newer* than this build expects. Not blocking — the
  /// wire is backward compatible — but worth surfacing before someone spends
  /// an hour on a method the app does not know about.
  final Set<String> _hostAheadOfApp = {};

  /// Replaces the handshake in tests, so the pool's races (two waiters on one
  /// failed connect, invalidate mid-handshake) can be driven deterministically
  /// without an sshd.
  @visibleForTesting
  Future<SSHClient> Function(Host host, {Set<String>? visited, bool exclusive})?
  debugClientFactory;

  Future<SSHClient> _openClient(
    Host host, {
    Set<String>? visited,
    bool exclusive = false,
  }) async {
    // Short-circuit a host whose jump host just refused to reach it, so a
    // retry loop cannot hammer the bastion with a fresh login per attempt.
    final blocked = _unreachable[host.id];
    if (blocked != null) {
      if (blocked.expired) {
        _unreachable.remove(host.id);
      } else {
        throw blocked.error;
      }
    }
    final hook = debugClientFactory;
    try {
      return await (hook == null
          ? _createClient(host, visited: visited, exclusive: exclusive)
          : hook(host, visited: visited, exclusive: exclusive));
    } catch (e) {
      if (isSshTunnelOpenFailure(e)) {
        _unreachable[host.id] = _UnreachableHost(
          e,
          DateTime.now().add(_unreachableTtl),
        );
      }
      rethrow;
    }
  }

  /// How long [hostId] will be refused without touching its jump host, or null
  /// when it is not currently short-circuited.
  @visibleForTesting
  Duration? unreachableFor(String hostId) {
    final blocked = _unreachable[hostId];
    if (blocked == null || blocked.expired) return null;
    return blocked.until.difference(DateTime.now());
  }

  /// The ADSM release each host last reported. Human-facing only — the
  /// upload decision reads [_adsmVerifiedBuild].
  final Map<String, String> _adsmVerifiedVersion = {};

  /// The payload digest each host last reported. A host is "ready" when this
  /// equals [kAdsmPayloadDigest]: it is running exactly the bytes this build
  /// ships, which a version number could never establish.
  final Map<String, String> _adsmVerifiedBuild = {};

  /// Cached absolute paths for Cursor / Claude binaries per host.
  final Map<String, String> _toolPathCache = {};

  /// Parsed private keys are immutable and can be reused by every connection.
  /// PEM decoding (especially RSA) is CPU-heavy pure Dart work; parsing the
  /// same key once per host made bulk refresh visibly stop Flutter frames.
  String? _cachedIdentityPem;
  String? _cachedIdentityPassphrase;
  List<SSHKeyPair>? _cachedIdentities;

  /// Serializes [ensureAdsm] per host so parallel chats cannot double-upgrade.
  final Map<String, Future<void>> _adsmEnsureInflight = {};

  static const _healthInterval = Duration(seconds: 45);
  static const _pingTimeout = Duration(seconds: 6);

  /// The last `KEY=value` the probe script printed, or null.
  ///
  /// Last, not first: the probe pings, runs `ensure-running`, then pings
  /// again, and the daemon that answers the second ping is the one that will
  /// serve the session.
  static String? _probeField(String out, String key) {
    String? value;
    for (final line in out.split('\n')) {
      final t = line.trim();
      if (t.startsWith('$key=')) {
        final v = t.substring(key.length + 1).trim();
        if (v.isNotEmpty) value = v;
      }
    }
    return value;
  }

  /// True when this app already verified the host is running this build's
  /// exact ADSM payload.
  bool isAdsmReady(String hostId) =>
      adsmBuildMatches(_adsmVerifiedBuild[hostId]);

  /// The ADSM release [hostId] last reported, for messages and the status
  /// sheet. Never the upload decision.
  String? adsmVersionOn(String hostId) => _adsmVerifiedVersion[hostId];

  /// The payload digest [hostId] last reported.
  String? adsmBuildOn(String hostId) => _adsmVerifiedBuild[hostId];

  /// Before a background (non-chat) connect: on Windows This PC, upgrade a
  /// stale daemon first — pre-0.7 ADSM uses Unix sockets, which the Windows
  /// client cannot reach, so live sync would fail until a chat is opened.
  Future<void> ensureAdsmForBackground(Host host) async {
    if (!_isWindowsLocal(host) || isAdsmReady(host.id)) return;
    await ensureAdsm(host);
  }

  /// True when [hostId] runs an ADSM newer than [kRequiredAdsmVersion].
  ///
  /// The app never blocks on this — an old client against a new daemon still
  /// speaks a compatible wire — but it is the one state where "ADSM ready"
  /// hides a real mismatch, so the UI can warn and the log always records it.
  bool hostAhead(String hostId) => _hostAheadOfApp.contains(hostId);

  /// Record what a host reported. [build] is what makes it "ready";
  /// [version] only feeds messages and the host-ahead warning.
  void _markAdsmReady(String hostId, {String? version, String? build}) {
    if (build != null && build.isNotEmpty) {
      _adsmVerifiedBuild[hostId] = build;
    }
    if (version == null || version.isEmpty) return;
    _adsmVerifiedVersion[hostId] = version;
    if (adsmVersionAhead(version)) {
      if (_hostAheadOfApp.add(hostId)) {
        SafeLog.d(
          'host $hostId runs ADSM v$version, ahead of this app '
          '(v$kRequiredAdsmVersion) — update AgentHorde if something is missing',
        );
      }
    } else {
      _hostAheadOfApp.remove(hostId);
    }
  }

  void clearAdsmReady(String hostId) {
    _adsmVerifiedVersion.remove(hostId);
    _adsmVerifiedBuild.remove(hostId);
    _hostAheadOfApp.remove(hostId);
  }

  /// Drop a stuck [ensureAdsm] waiter so the next connect is not blocked.
  void abandonAdsmEnsure(String hostId) {
    _adsmEnsureInflight.remove(hostId);
  }

  /// Stop the ADSM daemon on [host] (local shell or SSH). Clears ready cache.
  Future<void> stopAdsm(Host host) async {
    clearAdsmReady(host.id);
    await exec(host, r'''
set +e
export PATH="$HOME/.local/bin:$PATH"
if command -v agentdock-adsm >/dev/null 2>&1; then
  agentdock-adsm stop 2>/dev/null || true
fi
pkill -f '[Pp]ython[0-9.]* -m adsm serve' 2>/dev/null || true
rm -f "$HOME/.agentdock/adsm.sock" 2>/dev/null || true
rm -f "$HOME/.agentdock/adsm.pid" 2>/dev/null || true
exit 0
''', timeout: const Duration(seconds: 20));
  }

  /// CPU / memory / free disk on [host]. Hard-capped at [timeout] (default 1s).
  Future<HostSystemMetrics> fetchHostSystemMetrics(
    Host host, {
    Duration timeout = const Duration(seconds: 1),
  }) async {
    try {
      final out = await exec(host, _hostMetricsScript, timeout: timeout);
      return _parseHostSystemMetrics(out);
    } on TimeoutException {
      return const HostSystemMetrics(error: 'Timed out (>1s)');
    } catch (e) {
      SafeLog.d('host system metrics failed', e);
      return HostSystemMetrics(error: '$e');
    }
  }

  /// The tail of the host's `adsm.log`, for "why did my agent disconnect?".
  ///
  /// Read as a file rather than through an RPC on purpose: the daemon is
  /// often the thing that died, and this still has to work then. It also
  /// means a host on an older ADSM can be read without upgrading it first.
  Future<AgentLogSnapshot> fetchAgentLog(
    Host host, {
    int lines = 500,
    Duration timeout = const Duration(seconds: 8),
  }) async {
    final n = lines.clamp(1, 5000);
    try {
      final out = await exec(host, _agentLogScript(n), timeout: timeout);
      return AgentLogSnapshot.parse(out);
    } on TimeoutException {
      return AgentLogSnapshot(
        text: 'Timed out reading the log on ${host.displayLabel}.',
      );
    } catch (e) {
      SafeLog.d('agent log fetch failed', e);
      return AgentLogSnapshot(
        text: 'Could not read the log on ${host.displayLabel}: $e',
      );
    }
  }

  /// Python rather than `tail`, so This PC behaves like a Linux box — ADSM
  /// needs python on the host anyway.
  static String _agentLogScript(int lines) =>
      _agentLogTemplate.replaceAll('__LINES__', '$lines');

  static const _agentLogTemplate = r'''
set +e
python3 - <<'ADSMLOG'
import collections, os
path = os.path.join(os.path.expanduser("~"), ".agentdock", "adsm.log")
try:
    # The last write dates the last line, which is what lets the app put a
    # time on a log from a daemon too old to stamp its own lines.
    print("#adsm-log-mtime %d" % int(os.path.getmtime(path)))
    with open(path, "r", encoding="utf-8", errors="replace") as fh:
        tail = collections.deque(fh, maxlen=__LINES__)
except FileNotFoundError:
    print("(no adsm.log on this host yet)")
except Exception as e:
    print("(could not read adsm.log: %s)" % e)
else:
    for line in tail:
        print(line.rstrip("\n"))
ADSMLOG
''';

  static const _hostMetricsScript = r'''
set +e
python3 - <<'PY'
import os, re, shutil, subprocess, sys

def emit(k, v):
    if v is None:
        return
    print(f"{k}={v}")

# --- disk (root) ---
try:
    u = shutil.disk_usage("/")
    emit("DISK_FREE", u.free)
    emit("DISK_TOTAL", u.total)
except Exception:
    pass

# --- memory ---
try:
    if sys.platform == "darwin":
        total = int(subprocess.check_output(["sysctl", "-n", "hw.memsize"], text=True).strip())
        vm = subprocess.check_output(["vm_stat"], text=True)
        m = re.search(r"page size of (\d+)", vm)
        page = int(m.group(1)) if m else 4096
        def pages(label):
            mm = re.search(rf"{re.escape(label)}:\s+(\d+)", vm)
            return int(mm.group(1)) if mm else 0
        # Approx used: active + wired + compressed (fallback speculative).
        used_pages = (
            pages("Pages active")
            + pages("Pages wired down")
            + pages("Pages occupied by compressor")
        )
        if used_pages <= 0:
            used_pages = total // page - pages("Pages free") - pages("Pages speculative")
        used = max(0, min(total, used_pages * page))
        emit("MEM_USED", used)
        emit("MEM_TOTAL", total)
    elif os.path.exists("/proc/meminfo"):
        info = {}
        with open("/proc/meminfo", encoding="utf-8", errors="replace") as f:
            for line in f:
                parts = line.split()
                if len(parts) >= 2 and parts[0].endswith(":"):
                    info[parts[0][:-1]] = int(parts[1]) * 1024
        total = info.get("MemTotal")
        avail = info.get("MemAvailable")
        if total:
            emit("MEM_TOTAL", total)
            if avail is not None:
                emit("MEM_USED", max(0, total - avail))
except Exception:
    pass

# --- cpu (sum of process %cpu / ncpu; fast, no sleep sample) ---
try:
    ncpu = os.cpu_count() or 1
    out = subprocess.check_output(["ps", "-A", "-o", "%cpu="], text=True, stderr=subprocess.DEVNULL)
    s = 0.0
    for tok in out.split():
        try:
            s += float(tok)
        except ValueError:
            pass
    pct = max(0.0, min(100.0, s / float(ncpu)))
    emit("CPU_PCT", f"{pct:.1f}")
except Exception:
    pass
PY
exit 0
''';

  static HostSystemMetrics _parseHostSystemMetrics(String out) {
    double? cpu;
    int? memUsed;
    int? memTotal;
    int? diskFree;
    int? diskTotal;
    for (final line in out.split('\n')) {
      final t = line.trim();
      final i = t.indexOf('=');
      if (i <= 0) continue;
      final key = t.substring(0, i);
      final val = t.substring(i + 1).trim();
      switch (key) {
        case 'CPU_PCT':
          cpu = double.tryParse(val);
        case 'MEM_USED':
          memUsed = int.tryParse(val);
        case 'MEM_TOTAL':
          memTotal = int.tryParse(val);
        case 'DISK_FREE':
          diskFree = int.tryParse(val);
        case 'DISK_TOTAL':
          diskTotal = int.tryParse(val);
      }
    }
    if (cpu == null && memTotal == null && diskFree == null) {
      return const HostSystemMetrics(error: 'No metrics returned');
    }
    return HostSystemMetrics(
      cpuPercent: cpu,
      memUsedBytes: memUsed,
      memTotalBytes: memTotal,
      diskFreeBytes: diskFree,
      diskTotalBytes: diskTotal,
    );
  }

  String? cachedCursorCli(String hostId) => _toolPathCache['cursor:$hostId'];

  String? cachedClaudeAcp(String hostId) => _toolPathCache['claude:$hostId'];

  String? cachedCodexAcp(String hostId) => _toolPathCache['codex:$hostId'];

  static const _toolPathPrefsKey = 'ssh_tool_path_cache_v1';

  /// A saved Claude path that may be the deprecated `claude-code-acp`.
  /// Lookups used to try that name first, so a host with both adapters kept
  /// the old one — and its model list, with no newer models — for good.
  /// Dropping it costs one fresh lookup, which now prefers the current one.
  static bool isStaleClaudeAdapterPath(String key, String path) =>
      key.startsWith('claude:') && path.trim().endsWith('/claude-code-acp');

  /// Load Cursor/Claude/Codex absolute paths saved from prior connects.
  Future<void> loadPersistedCaches() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_toolPathPrefsKey);
      if (raw == null || raw.isEmpty) return;
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return;
      for (final e in decoded.entries) {
        final v = e.value;
        if (e.key is String && v is String && v.isNotEmpty) {
          if (isStaleClaudeAdapterPath(e.key as String, v)) continue;
          _toolPathCache[e.key as String] = v;
        }
      }
    } catch (e) {
      SafeLog.d('load tool path cache failed', e);
    }
  }

  void _cacheToolPath(String key, String path) {
    _toolPathCache[key] = path;
    unawaited(_persistToolPathCache());
  }

  Future<void> _persistToolPathCache() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_toolPathPrefsKey, jsonEncode(_toolPathCache));
    } catch (e) {
      SafeLog.d('persist tool path cache failed', e);
    }
  }

  Future<SshConnectResult> testConnection(Host host) async {
    try {
      final client = await connect(host);
      final out = await _run(client, 'uname -a', hostId: host.id);
      return SshConnectResult(ok: true, detail: out.trim());
    } catch (e) {
      SafeLog.d('SSH test failed for ${host.hostname}', e);
      return SshConnectResult(ok: false, error: e.toString());
    }
  }

  /// A live, pooled client for [host]. Do not close the result.
  Future<SSHClient> connect(Host host, {Set<String>? visited}) async {
    // Join an in-flight or live entry. Bounded: each pass either returns, or
    // removes exactly the entry it inspected, or finds a newer one to join.
    for (var i = 0; i < 3; i++) {
      final pooled = _pool[host.id];
      if (pooled == null) break;
      try {
        final client = await pooled.connecting;
        if (!client.isClosed) return client;
      } catch (_) {
        // Fall through and reconnect below.
      }
      // Remove *this* entry only. Two waiters on one failed connect each used
      // to remove whatever the map held, so the second deleted the fresh entry
      // the first had just inserted and orphaned its live client.
      if (!identical(_pool[host.id], pooled)) continue;
      _pool.remove(host.id);
      break;
    }

    final entry = _PooledHost(_openClient(host, visited: visited));
    _pool[host.id] = entry;

    late final SSHClient client;
    try {
      client = await entry.connecting;
    } catch (e) {
      if (identical(_pool[host.id], entry)) _pool.remove(host.id);
      rethrow;
    }

    entry.client = client;
    if (!identical(_pool[host.id], entry)) {
      // invalidate()/closeAll() ran mid-handshake; it already arranged for this
      // client to be closed, so do not hand a dying one to the caller.
      throw StateError(
        'SSH connection closed while connecting to ${host.displayLabel}',
      );
    }
    _unreachable.remove(host.id);
    unawaited(
      client.done.whenComplete(() {
        if (identical(_pool[host.id], entry)) {
          _pool.remove(host.id);
          SafeLog.d('SSH pool evicted ${host.alias} (transport closed)');
        }
      }),
    );
    _startHealthTimer();
    return client;
  }

  /// A dedicated connection the caller owns and must close itself.
  Future<SSHClient> connectExclusive(Host host) async {
    Object? lastError;
    for (var attempt = 0; attempt < 2; attempt++) {
      try {
        return await _openClient(host, exclusive: true);
      } catch (e) {
        lastError = e;
        if (!_isRetryableChannelOpenError(e) || attempt == 1) {
          throw await _friendlySshOpenError(e, host);
        }
        SafeLog.d(
          'SSH exclusive connect retry after channel open failure '
          'for ${host.displayLabel}',
          e,
        );
        await Future<void>.delayed(const Duration(milliseconds: 350));
      }
    }
    throw await _friendlySshOpenError(
      lastError ?? StateError('SSH open failed'),
      host,
    );
  }

  /// Only "the host is out of session slots" is worth an immediate retry.
  ///
  /// A refused tunnel port used to land here too (it also says "open failed"),
  /// so a dead target was retried as if it were channel pressure — two bastion
  /// logins per attempt, forever.
  static bool _isRetryableChannelOpenError(Object e) {
    if (isSshTunnelOpenFailure(e)) return false;
    final t = e.toString().toLowerCase();
    return e is SSHChannelOpenError ||
        t.contains('open failed') ||
        t.contains('sshchannelopenerror');
  }

  Future<Object> _friendlySshOpenError(Object e, Host host) async {
    if (isSshTunnelOpenFailure(e)) return _tunnelError(e, host);
    if (!_isRetryableChannelOpenError(e)) return e;
    return StateError(
      'SSH open failed — too many sessions on this host (or its jump host). '
      'Close unused terminals/agents and retry. ($e)',
    );
  }

  /// Name both ends: "connect failed" on its own tells the user nothing about
  /// which hop refused.
  Future<Object> _tunnelError(Object e, Host host) async {
    var jumpLabel = 'its jump host';
    final jumpId = host.jumpHostId;
    if (jumpId != null && jumpId.isNotEmpty) {
      try {
        final jump = await _db.getHost(jumpId);
        if (jump != null) jumpLabel = jump.displayLabel;
      } catch (_) {}
    }
    return StateError(
      'Cannot reach ${host.hostname}:${host.port} through $jumpLabel — '
      'the jump host answered but the connection to the target was refused. '
      'Check the hostname, the port, and that sshd is running there. ($e)',
    );
  }

  /// Run [body] against a short-lived SFTP session on the pooled connection.
  ///
  /// Every SFTP session is one sshd session channel with an `sftp-server`
  /// behind it, and it stays open until closed. Browsing a project a few
  /// times used to leave nine of them on the connection, which is
  /// `MaxSessions` (10) — after that the host refused every new channel:
  /// sign-in, terminals, inline images, all "open failed". The session is
  /// closed here whatever [body] does, and it counts against the host's
  /// channel gate like an exec would.
  Future<T> _withSftp<T>(
    Host host,
    Future<T> Function(SftpClient sftp) body,
  ) async {
    final client = await connect(host);
    final gate = _pool[host.id]?.gate;
    Future<T> run() => withSftpSession(client.sftp, body);
    return gate == null ? run() : gate.run(run);
  }

  /// An interactive PTY shell on the pooled connection, counted against the
  /// host's channel gate.
  ///
  /// A sign-in shell lives for minutes, so it holds its slot until the session
  /// ends rather than for the duration of one call. Opening it outside the
  /// gate is how a sign-in became the channel that pushed a busy host past
  /// `MaxSessions` and got refused.
  Future<SSHSession> openShellSession(
    Host host, {
    SSHPtyConfig pty = const SSHPtyConfig(
      type: 'xterm-256color',
      width: 120,
      height: 40,
    ),
  }) async {
    final client = await connect(host);
    final gate = _pool[host.id]?.gate;
    if (gate != null) await gate.acquire();
    try {
      final session = await client.shell(pty: pty);
      if (gate != null) {
        unawaited(session.done.whenComplete(gate.release));
      }
      return session;
    } catch (e) {
      gate?.release();
      rethrow;
    }
  }

  /// Open a session with [open], run [body], and close the session even when
  /// [body] throws. Kept static so the close-on-every-path contract can be
  /// tested without an sshd.
  @visibleForTesting
  static Future<T> withSftpSession<T>(
    Future<SftpClient> Function() open,
    Future<T> Function(SftpClient sftp) body,
  ) async {
    final sftp = await open();
    try {
      return await body(sftp);
    } finally {
      try {
        await sftp.close();
      } catch (e) {
        SafeLog.d('sftp close failed', e);
      }
    }
  }

  Future<SSHClient> _createClient(
    Host host, {
    Set<String>? visited,
    bool exclusive = false,
  }) async {
    final chain = {...?visited};
    if (!chain.add(host.id)) {
      throw StateError('ProxyJump cycle detected for ${host.displayLabel}');
    }

    final password = await _secureStore.readHostPassword(host.id);
    final usePassword = password != null && password.isNotEmpty;

    List<SSHKeyPair>? pairs;
    if (!usePassword) {
      var pem = await _secureStore.readSshPrivateKey();
      // Local this-computer host: fall back to ~/.ssh/id_* so coding on the
      // same Mac/PC works without pasting a key into Settings first.
      if ((pem == null || pem.trim().isEmpty) &&
          isLocalThisComputerHost(host)) {
        pem = await readDefaultSshPrivateKeyPem();
      }
      if (pem == null || pem.trim().isEmpty) {
        throw StateError(
          isLocalThisComputerHost(host)
              ? 'No SSH key for this computer. Enable Remote Login (Mac) or '
                    'OpenSSH Server (Windows), then add your key in Settings, '
                    'or set a password on this host. Default ~/.ssh/id_ed25519 '
                    'or id_rsa is also tried automatically.'
              : 'No SSH private key in Settings, and no password on this host. '
                    'Add a key in Settings or set a password when editing the host.',
        );
      }
      final passphrase = await _secureStore.readSshPassphrase();
      try {
        final identityPem = pem;
        final normalizedPassphrase =
            (passphrase != null && passphrase.isNotEmpty) ? passphrase : null;
        if (_cachedIdentityPem == identityPem &&
            _cachedIdentityPassphrase == normalizedPassphrase &&
            _cachedIdentities != null) {
          pairs = _cachedIdentities;
        } else {
          // PEM/ASN.1 and encrypted-key decoding are synchronous CPU work.
          // Keep them off Flutter's event loop; the parsed immutable keypairs
          // are sendable and then cached for all later host connections.
          pairs = await Isolate.run(
            () => SSHKeyPair.fromPem(identityPem, normalizedPassphrase),
          );
          _cachedIdentityPem = identityPem;
          _cachedIdentityPassphrase = normalizedPassphrase;
          _cachedIdentities = pairs;
        }
      } catch (e) {
        throw StateError(
          'Could not parse SSH private key (wrong passphrase?).',
        );
      }
    }

    final SSHSocket socket;
    SSHClient? ownedJump;
    void Function()? releaseJumpSlot;
    if (host.jumpHostId != null && host.jumpHostId!.isNotEmpty) {
      final jumpHost = await _db.getHost(host.jumpHostId!);
      if (jumpHost == null) {
        throw StateError(
          'ProxyJump host is missing. Edit this host and pick a jump host again.',
        );
      }
      final SSHClient jumpClient;
      if (exclusive) {
        // Reuse the pooled jump while it has a free slot: an exclusive target
        // used to build its own jump client, so every attempt cost two bastion
        // logins. Only when the shared connection is saturated does a
        // long-lived tunnel get its own — that is the case that used to
        // surface as "ssh open failed" with a second agent connecting.
        final pooledJump = await connect(jumpHost, visited: chain);
        final gate = _pool[jumpHost.id]?.gate;
        if (gate == null || gate.tryAcquire()) {
          jumpClient = pooledJump;
          releaseJumpSlot = gate?.release;
        } else {
          ownedJump = await _createClient(
            jumpHost,
            visited: chain,
            exclusive: true,
          );
          jumpClient = ownedJump;
        }
      } else {
        jumpClient = await connect(jumpHost, visited: chain);
      }
      try {
        socket = await jumpClient
            .forwardLocal(host.hostname, host.port)
            .timeout(const Duration(seconds: 20));
      } catch (e) {
        releaseJumpSlot?.call();
        try {
          ownedJump?.close();
        } catch (_) {}
        // _openClient turns this into the per-host negative cache.
        if (isSshTunnelOpenFailure(e)) throw await _tunnelError(e, host);
        rethrow;
      }
    } else {
      try {
        socket = await SshNoDelaySocket.connect(
          host.hostname,
          host.port,
          timeout: const Duration(seconds: 15),
        );
      } catch (e) {
        if (isLocalThisComputerHost(host)) {
          throw StateError(describeLocalHostConnectError(e, host));
        }
        rethrow;
      }
    }

    // Set by the verify handler before the library tears the transport down,
    // so the user sees which host and which fingerprints — not dartssh2's
    // bare "Hostkey verification failed".
    SshHostKeyMismatchException? mismatch;
    final client = SSHClient(
      socket,
      username: host.username,
      identities: pairs,
      // Key exchange runs before any credential is sent, so a rejected key
      // means the password below never leaves the device.
      onVerifyHostKey: (type, fingerprint) async {
        final presented = utf8.decode(fingerprint);
        final pinned = await hostKeys.pinned(host.id);
        final decision = await hostKeys.decide(
          hostId: host.id,
          keyType: type,
          fingerprint: presented,
        );
        switch (decision) {
          case SshHostKeyDecision.pinned:
            SafeLog.d(
              'pinned host key for ${host.displayLabel}: $type $presented',
            );
            return true;
          case SshHostKeyDecision.matched:
            return true;
          case SshHostKeyDecision.mismatch:
            mismatch = SshHostKeyMismatchException(
              hostLabel: host.displayLabel,
              expected: pinned!,
              actual: SshHostKeyPin(keyType: type, fingerprint: presented),
            );
            return false;
        }
      },
      onPasswordRequest: usePassword ? () => password : null,
    );
    try {
      await client.authenticated.timeout(
        const Duration(seconds: 20),
        onTimeout: () => throw TimeoutException('SSH authentication timed out'),
      );
    } catch (e) {
      try {
        client.close();
      } catch (_) {}
      releaseJumpSlot?.call();
      try {
        ownedJump?.close();
      } catch (_) {}
      final changed = mismatch;
      if (changed != null) throw changed;
      rethrow;
    }
    if (releaseJumpSlot != null || ownedJump != null) {
      final jump = ownedJump;
      final release = releaseJumpSlot;
      unawaited(
        client.done.whenComplete(() {
          release?.call();
          try {
            jump?.close();
          } catch (_) {}
        }),
      );
    }
    return client;
  }

  /// Forget everything cached about [hostId] and drop its connection.
  ///
  /// Call this from host save / delete / "Test": an edited host may now point
  /// at a different machine, where the OS, the daemon version and the absolute
  /// paths of the agent binaries are all different. Keeping any of those would
  /// make "Test" pass against the old endpoint.
  void invalidate(String hostId) {
    _windowsRemote.remove(hostId);
    clearAdsmReady(hostId);
    _unreachable.remove(hostId);
    _forgetToolPaths(hostId);
    _evictTransport(hostId);
  }

  /// Drop the pooled *transport* only, leaving what we know about the machine
  /// behind it. Used by the health check and by app suspend, where the host is
  /// unchanged and re-probing its tooling would be pure latency.
  void _evictTransport(String hostId) {
    final entry = _pool.remove(hostId);
    if (entry == null) return;
    final client = entry.client;
    if (client != null) {
      try {
        client.close();
      } catch (_) {}
      return;
    }
    // Mid-handshake: there is no client to close yet, so closing `entry.client`
    // closed nothing and the connection the handshake went on to produce leaked
    // (an authenticated session nobody could reach or reap).
    unawaited(
      entry.connecting.then(
        (c) {
          try {
            c.close();
          } catch (_) {}
        },
        onError: (Object _) {},
      ),
    );
  }

  /// Forget the cached absolute paths of this host's agent binaries, in memory
  /// and on disk.
  void _forgetToolPaths(String hostId) {
    final keys = _toolPathCache.keys
        .where((k) => k.endsWith(':$hostId'))
        .toList();
    if (keys.isEmpty) return;
    for (final key in keys) {
      _toolPathCache.remove(key);
    }
    unawaited(_persistToolPathCache());
  }

  /// Forget the pinned host key for [hostId], so the next connect pins again.
  /// The UI offers this after a legitimate rebuild of the machine.
  Future<void> clearHostKey(String hostId) async {
    await hostKeys.clear(hostId);
    invalidate(hostId);
  }

  /// The pin currently stored for [hostId], for the host editor.
  Future<SshHostKeyPin?> pinnedHostKey(String hostId) =>
      hostKeys.pinned(hostId);

  void closeAll() {
    for (final id in _pool.keys.toList()) {
      _evictTransport(id);
    }
  }

  /// Actively verify pooled connections and evict the dead ones.
  ///
  /// dartssh2 pings every 10s but never times out waiting for the reply, and
  /// its in-flight guard means one lost reply silently stops all later pings.
  /// So a dead link is only noticed when TCP finally gives up, which can take
  /// minutes. This does the detection the library skips.
  Future<void> healthCheckAll() async {
    if (_pool.isEmpty) return;
    final ids = _pool.keys.toList();
    await Future.wait(
      ids.map((id) async {
        final entry = _pool[id];
        final client = entry?.client;
        if (entry == null || client == null) return;
        if (client.isClosed) {
          _evictTransport(id);
          return;
        }
        try {
          await client.ping().timeout(_pingTimeout);
        } catch (e) {
          SafeLog.d('SSH health check failed for $id; evicting', e);
          _evictTransport(id);
        }
      }),
    );
  }

  /// Evict the pooled transport for [hostId] only when it is genuinely dead.
  ///
  /// Returns true when it was (or there was nothing pooled). A slow probe in
  /// one chat used to evict the connection every other chat was using, so
  /// their next command failed with "transport is closed".
  Future<bool> _evictTransportIfDead(String hostId) async {
    final entry = _pool[hostId];
    if (entry == null) return true;
    final client = entry.client;
    // Mid-handshake: let it finish rather than racing it.
    if (client == null) return false;
    if (client.isClosed) {
      _evictTransport(hostId);
      return true;
    }
    try {
      await client.ping().timeout(_pingTimeout);
      return false;
    } catch (e) {
      SafeLog.d('pooled transport for $hostId failed ping; evicting', e);
      _evictTransport(hostId);
      return true;
    }
  }

  void _startHealthTimer() {
    if (_suspended || _healthTimer != null) return;
    _healthTimer = Timer.periodic(_healthInterval, (_) {
      unawaited(healthCheckAll());
    });
  }

  /// The OS is about to freeze us: stop timers and let sockets go.
  void onAppPaused() {
    _suspended = true;
    _healthTimer?.cancel();
    _healthTimer = null;
    // Sockets do not survive suspension; drop them so the next use reconnects
    // immediately instead of waiting for a dead connection to time out.
    closeAll();
  }

  /// Back in the foreground: re-verify everything before the user touches it.
  void onAppResumed() {
    _suspended = false;
    unawaited(healthCheckAll());
    _startHealthTimer();
  }

  /// Run [command] on [host]; [input], when given, is streamed to its stdin.
  ///
  /// Bulk payloads must go through [input]: a single `sh -c` argument is
  /// capped at 128 KiB on Linux, so inlining data in [command] fails with
  /// "Argument list too long" once a transcript grows past that.
  Future<String> exec(
    Host host,
    String command, {
    Duration timeout = const Duration(seconds: 12),
    List<int>? input,
  }) async {
    if (_preferLocalFs(host)) {
      return _execLocal(command, timeout: timeout, input: input);
    }
    final client = await connect(host);
    return _run(
      client,
      command,
      hostId: host.id,
      timeout: timeout,
      input: input,
    );
  }

  /// Run a shell command on This Mac/PC without SSH (same machine as the app).
  Future<String> _execLocal(
    String command, {
    Duration timeout = const Duration(seconds: 12),
    List<int>? input,
  }) async {
    final home =
        Platform.environment['HOME'] ?? Platform.environment['USERPROFILE'];
    final env = <String, String>{
      ...Platform.environment,
      'PATH': localShellPathEnv(),
    };
    final bash = localBashExecutable();
    late final ProcessResult result;
    // Held so the timeout handler can actually stop it: `Process.run().timeout`
    // only abandons the future — the shell (and whatever installer it spawned)
    // kept running, and on This Mac/PC that meant a second attempt racing the
    // first over the same files.
    Process? proc;
    try {
      result = await () async {
        final started = await Process.start(
          bash,
          ['-lc', command],
          workingDirectory: home != null && home.isNotEmpty ? home : null,
          environment: env,
        );
        proc = started;
        final out = utf8.decodeStream(started.stdout);
        final err = utf8.decodeStream(started.stderr);
        try {
          if (input != null) started.stdin.add(input);
          await started.stdin.close();
        } catch (e) {
          // A command that exited before reading stdin is not an error here;
          // its exit code below is what decides.
          SafeLog.d('local command stdin close failed', e);
        }
        return ProcessResult(
          started.pid,
          await started.exitCode,
          await out,
          await err,
        );
      }().timeout(timeout);
    } on TimeoutException {
      await _killLocalProcess(proc);
      throw TimeoutException('Local command timed out after $timeout');
    } on ProcessException catch (e) {
      throw StateError(localShellMissingHint(e));
    }
    if (result.exitCode != 0) {
      final err = (result.stderr as String).trim();
      throw Exception(
        err.isEmpty ? 'Command failed (exit ${result.exitCode})' : err,
      );
    }
    return result.stdout as String;
  }

  /// SIGTERM, then SIGKILL if it is still there two seconds later.
  static Future<void> _killLocalProcess(Process? proc) async {
    if (proc == null) return;
    try {
      proc.kill();
      await proc.exitCode.timeout(const Duration(seconds: 2));
    } on TimeoutException {
      try {
        proc.kill(ProcessSignal.sigkill);
      } catch (_) {}
    } catch (e) {
      SafeLog.d('killing timed-out local command failed', e);
    }
  }

  /// First line of a command, clipped — enough to name which command failed
  /// without pasting a whole here-doc into a user-visible message.
  static String _commandTag(String command) {
    final first = command.trimLeft().split('\n').first.trim();
    if (first.isEmpty) return 'remote command';
    return first.length <= 60 ? first : '${first.substring(0, 60)}…';
  }

  Future<String> _run(
    SSHClient client,
    String command, {
    required String hostId,
    Duration timeout = const Duration(seconds: 12),
    List<int>? input,
  }) async {
    final gate = _pool[hostId]?.gate;
    Future<String> body() async {
      // Cap execute() too — a hung open-channel left connects stuck on
      // "Starting ADSM…" with no progress forever.
      final opening = client.execute(command);
      final session = await opening.timeout(
        timeout,
        onTimeout: () {
          // The channel may still open after we stop waiting; close it then,
          // or it holds one of the host's MaxSessions slots for the life of
          // the connection.
          unawaited(opening.then((s) => s.close(), onError: (Object _) {}));
          throw TimeoutException(
            'Remote command timed out after $timeout (open)',
          );
        },
      );
      try {
        if (input != null) {
          session.stdin.add(
            input is Uint8List ? input : Uint8List.fromList(input),
          );
          unawaited(session.stdin.close());
        }
        // Read stdout + stderr in parallel — sequential reads can deadlock SSH channels.
        final chunks = await Future.wait<Uint8List>([
          _readAll(session.stdout),
          _readAll(session.stderr),
        ]).timeout(timeout);
        await session.done.timeout(const Duration(seconds: 5));
        final stdout = chunks[0];
        final stderr = chunks[1];
        final code = session.exitCode;
        // No exit status means the channel died before the command finished
        // (or it was killed by a signal). Reading that as success passed
        // truncated output — often an empty string — off as a result.
        if (code == null) {
          throw Exception(
            'Remote command ended with no exit status '
            '(${_commandTag(command)}) — connection dropped',
          );
        }
        if (code != 0) {
          final err = utf8.decode(stderr).trim();
          throw Exception(err.isEmpty ? 'Command failed (exit $code)' : err);
        }
        return utf8.decode(stdout);
      } on TimeoutException {
        try {
          session.close();
        } catch (_) {}
        throw TimeoutException('Remote command timed out after $timeout');
      }
    }

    return gate == null ? body() : gate.run(body);
  }

  Future<Uint8List> _readAll(Stream<Uint8List> stream) async {
    final builder = BytesBuilder(copy: false);
    await for (final chunk in stream) {
      builder.add(chunk);
    }
    return builder.takeBytes();
  }

  /// Probe remote tools; throws [MissingToolException] with install hints.
  Future<void> ensureRemoteTools(
    Host host, {
    void Function(String status)? onProgress,
  }) async {
    await ensureTmux(host, onProgress: onProgress);
    await ensureCursorCli(host, onProgress: onProgress);
  }

  Future<void> ensureTmux(
    Host host, {
    void Function(String status)? onProgress,
  }) async {
    // Windows agents are daemon-owned processes, not tmux sessions.
    if (_isWindowsLocal(host) || await isWindowsRemote(host)) return;
    onProgress?.call('Checking tmux…');
    var tmux = await _resolveTmuxPathOnHost(host);
    if (tmux != null) return;

    onProgress?.call(
      _preferLocalFs(host)
          ? 'Installing tmux…'
          : 'Installing tmux on the remote…',
    );
    try {
      await exec(host, r'''
set -e
export PATH="$HOME/.local/bin:/usr/local/bin:/opt/homebrew/bin:$PATH"
if command -v tmux >/dev/null 2>&1; then command -v tmux; exit 0; fi

# Environment modules (common on HPC — no sudo).
if [ -f /etc/profile.d/modules.sh ]; then . /etc/profile.d/modules.sh; fi
if [ -f /usr/share/lmod/lmod/init/bash ]; then . /usr/share/lmod/lmod/init/bash; fi
if command -v module >/dev/null 2>&1; then
  module load tmux 2>/dev/null || true
  module load tools/tmux 2>/dev/null || true
  module load app/tmux 2>/dev/null || true
  if command -v tmux >/dev/null 2>&1; then command -v tmux; exit 0; fi
fi

# User-local conda/mamba (also no sudo).
if command -v conda >/dev/null 2>&1; then
  conda install -y -c conda-forge tmux </dev/null && command -v tmux && exit 0
fi
if command -v mamba >/dev/null 2>&1; then
  mamba install -y -c conda-forge tmux </dev/null && command -v tmux && exit 0
fi

# System package managers (need sudo / brew).
if command -v apt-get >/dev/null 2>&1; then
  sudo DEBIAN_FRONTEND=noninteractive apt-get update -y
  sudo DEBIAN_FRONTEND=noninteractive apt-get install -y tmux
elif command -v dnf >/dev/null 2>&1; then
  sudo dnf install -y tmux
elif command -v yum >/dev/null 2>&1; then
  sudo yum install -y tmux
elif command -v brew >/dev/null 2>&1; then
  brew install tmux
elif command -v zypper >/dev/null 2>&1; then
  sudo zypper install -y tmux
else
  echo "no package manager for tmux" >&2
  exit 1
fi
command -v tmux
''', timeout: const Duration(minutes: 5));
    } catch (e) {
      SafeLog.d('tmux auto-install failed', e);
    }

    tmux = await _resolveTmuxPathOnHost(host);
    if (tmux == null) {
      throw MissingToolException('tmux', kRemoteTmuxSetupGuide.trim());
    }
  }

  /// Locate tmux via PATH, known paths, and HPC environment modules.
  Future<String?> _resolveTmuxPathOnHost(Host host) async {
    const script = r'''
set +e
export PATH="$HOME/.local/bin:/usr/local/bin:/opt/homebrew/bin:$PATH"
if command -v tmux >/dev/null 2>&1; then command -v tmux; exit 0; fi
for p in /usr/bin/tmux /usr/local/bin/tmux /opt/homebrew/bin/tmux \
         "$HOME/.local/bin/tmux"; do
  if [ -x "$p" ]; then printf %s "$p"; exit 0; fi
done
if [ -f /etc/profile.d/modules.sh ]; then . /etc/profile.d/modules.sh; fi
if [ -f /usr/share/lmod/lmod/init/bash ]; then . /usr/share/lmod/lmod/init/bash; fi
if [ -f /usr/share/Modules/init/bash ]; then . /usr/share/Modules/init/bash; fi
if command -v module >/dev/null 2>&1; then
  module load tmux 2>/dev/null || true
  module load tools/tmux 2>/dev/null || true
  module load app/tmux 2>/dev/null || true
  if command -v tmux >/dev/null 2>&1; then command -v tmux; exit 0; fi
fi
exit 1
''';
    try {
      final out = await exec(
        host,
        'bash -lc ${shellQuote(script)}',
        timeout: const Duration(seconds: 25),
      );
      final path = out.trim().split('\n').last.trim();
      return path.isEmpty ? null : path;
    } catch (_) {
      return null;
    }
  }

  /// True when tmux exists, without throwing.
  Future<bool> hasTmux(Host host) async {
    try {
      return await _resolveTmuxPathOnHost(host) != null;
    } catch (_) {
      return false;
    }
  }

  /// Resolves Cursor CLI to an absolute path, installing on the host if needed.
  Future<String> ensureCursorCli(
    Host host, {
    void Function(String status)? onProgress,
  }) async {
    final cached = cachedCursorCli(host.id);
    if (cached != null) {
      onProgress?.call('Cursor CLI ready');
      return cached;
    }
    if (_isWindowsLocal(host) || await isWindowsRemote(host)) {
      throw MissingToolException(
        'Cursor CLI',
        'Cursor agents are not supported on Windows PCs yet. '
            'Use Claude or Codex there, or run Cursor on a Linux or Mac host.',
      );
    }

    onProgress?.call('Looking for Cursor CLI…');
    var path = await _resolveCursorCliPathOnHost(host);
    if (path != null) {
      _cacheToolPath('cursor:${host.id}', path);
      onProgress?.call('Cursor CLI ready');
      return path;
    }

    onProgress?.call(
      _preferLocalFs(host)
          ? 'Installing Cursor CLI (this can take a few minutes)…'
          : 'Installing Cursor CLI on the remote (this can take a few minutes)…',
    );
    final installed = await _runAgentDockInstallScriptOnHost(
      host,
      scriptName: 'cursor-acp.sh',
      onProgress: onProgress,
    );
    if (!installed) {
      onProgress?.call('Trying Cursor official installer…');
      try {
        await exec(host, r'''
set -e
export PATH="$HOME/.local/bin:$HOME/.cursor/bin:$PATH"
curl -fsSL https://cursor.com/install | bash
mkdir -p "$HOME/.local/bin"
if command -v agent >/dev/null 2>&1 && ! command -v cursor-agent >/dev/null 2>&1; then
  ln -sfn "$(command -v agent)" "$HOME/.local/bin/cursor-agent"
fi
command -v cursor-agent >/dev/null || command -v agent >/dev/null
''', timeout: const Duration(minutes: 5));
      } catch (e) {
        SafeLog.d('Cursor official installer failed', e);
      }
    }

    path = await _resolveCursorCliPathOnHost(host);
    if (path == null) {
      throw MissingToolException(
        'Cursor Agent CLI / SDK',
        kRemoteCursorSetupGuide.trim(),
      );
    }
    _cacheToolPath('cursor:${host.id}', path);
    onProgress?.call('Cursor CLI ready');
    return path;
  }

  Future<String> _runWithInstallProgress(
    SSHClient client,
    String command, {
    required String hostId,
    Duration timeout = const Duration(minutes: 10),
    void Function(String status)? onProgress,
  }) async {
    final gate = _pool[hostId]?.gate;
    Future<String> body() async {
      final session = await client.execute(command);
      final stdout = StringBuffer();
      final stderr = StringBuffer();

      void pushLine(String source, String line) {
        if (source == 'out') {
          stdout.writeln(line);
        } else {
          stderr.writeln(line);
        }
        final t = line.trim();
        if (t.startsWith('==> ')) {
          onProgress?.call(t.substring(4));
        } else if (t.startsWith('✓ ')) {
          onProgress?.call(t.substring(2));
        }
      }

      Future<void> drain(Stream<Uint8List> stream, String source) async {
        final carry = StringBuffer();
        await for (final chunk in stream) {
          carry.write(utf8.decode(chunk, allowMalformed: true));
          var text = carry.toString();
          var idx = text.indexOf('\n');
          while (idx >= 0) {
            pushLine(source, text.substring(0, idx));
            text = text.substring(idx + 1);
            idx = text.indexOf('\n');
          }
          carry
            ..clear()
            ..write(text);
        }
        final tail = carry.toString();
        if (tail.isNotEmpty) pushLine(source, tail);
      }

      try {
        await Future.wait<void>([
          drain(session.stdout, 'out'),
          drain(session.stderr, 'err'),
        ]).timeout(timeout);
        await session.done.timeout(const Duration(seconds: 5));
        final code = session.exitCode;
        if (code == null) {
          throw Exception(
            'Remote install ended with no exit status '
            '(${_commandTag(command)}) — connection dropped',
          );
        }
        if (code != 0) {
          final err = stderr.toString().trim();
          throw Exception(err.isEmpty ? 'Command failed (exit $code)' : err);
        }
        return stdout.toString();
      } on TimeoutException {
        try {
          session.close();
        } catch (_) {}
        throw TimeoutException('Remote command timed out after $timeout');
      }
    }

    return gate == null ? body() : gate.run(body);
  }

  static const _claudeInlineInstall = r'''
set -e
export PATH="$HOME/.local/bin:$HOME/.npm-global/bin:/usr/local/bin:/opt/homebrew/bin:$PATH"
[ -s "$HOME/.nvm/nvm.sh" ] && . "$HOME/.nvm/nvm.sh"
mkdir -p "$HOME/.local/bin"

if ! command -v claude >/dev/null 2>&1; then
  curl -fsSL https://claude.ai/install.sh | bash
fi

if ! command -v node >/dev/null 2>&1 || ! command -v npm >/dev/null 2>&1; then
  if [ ! -s "$HOME/.nvm/nvm.sh" ]; then
    curl -fsSL https://raw.githubusercontent.com/nvm-sh/nvm/v0.40.1/install.sh | bash
  fi
  . "$HOME/.nvm/nvm.sh"
  nvm install --lts
fi
# `.` of a missing file is fatal under set -e in POSIX sh, even with || true.
if [ -s "$HOME/.nvm/nvm.sh" ]; then . "$HOME/.nvm/nvm.sh"; fi

npm install -g @agentclientprotocol/claude-agent-acp \
  || npm install -g @zed-industries/claude-code-acp

NODE_BIN="$(dirname "$(command -v node)")"
PREFIX_BIN="$(npm prefix -g 2>/dev/null)/bin"
REAL=
for dir in "$NODE_BIN" "$PREFIX_BIN"; do
  [ -d "$dir" ] || continue
  [ "$(cd "$dir" && pwd -P)" = "$(cd "$HOME/.local/bin" && pwd -P)" ] && continue
  for name in claude-agent-acp claude-code-acp; do
    if [ -x "$dir/$name" ]; then REAL="$dir/$name"; break 2; fi
  done
done
[ -n "$REAL" ]

cat > "$HOME/.local/bin/claude-code-acp" <<'EOF'
#!/usr/bin/env bash
export NVM_DIR="${NVM_DIR:-$HOME/.nvm}"
[ -s "$NVM_DIR/nvm.sh" ] && . "$NVM_DIR/nvm.sh"
for d in "$HOME"/.nvm/versions/node/*/bin; do
  [ -d "$d" ] && PATH="$d:$PATH"
done
export PATH="$HOME/.local/bin:$PATH"
EOF
printf 'exec %q "$@"\n' "$REAL" >> "$HOME/.local/bin/claude-code-acp"
chmod +x "$HOME/.local/bin/claude-code-acp"
ln -sfn "$HOME/.local/bin/claude-code-acp" "$HOME/.local/bin/claude-agent-acp"
test -x "$HOME/.local/bin/claude-code-acp"
''';

  Future<void> _tryClaudeInlineInstall(
    SSHClient client, {
    required String hostId,
    void Function(String status)? onProgress,
  }) async {
    onProgress?.call('Installing Claude ACP adapter (npm)…');
    await _runWithInstallProgress(
      client,
      _claudeInlineInstall,
      hostId: hostId,
      timeout: const Duration(minutes: 12),
      onProgress: onProgress,
    );
  }

  Future<void> _tryClaudeInlineInstallOnHost(
    Host host, {
    void Function(String status)? onProgress,
  }) async {
    if (_preferLocalFs(host)) {
      onProgress?.call('Installing Claude ACP adapter (npm)…');
      await exec(
        host,
        _claudeInlineInstall,
        timeout: const Duration(minutes: 12),
      );
      return;
    }
    final client = await connect(host).timeout(
      const Duration(seconds: 30),
      onTimeout: () => throw TimeoutException(
        'SSH connect timed out while installing Claude ACP',
      ),
    );
    await _tryClaudeInlineInstall(
      client,
      hostId: host.id,
      onProgress: onProgress,
    );
  }

  /// Resolves the Claude ACP adapter, installing Claude Code + adapter if needed.
  Future<String> ensureClaudeAcpBinary(
    Host host, {
    void Function(String status)? onProgress,
  }) async {
    final cached = cachedClaudeAcp(host.id);
    if (cached != null) {
      onProgress?.call('Claude ACP ready');
      return cached;
    }
    if (_isWindowsLocal(host)) {
      return _ensureWindowsNpmAgent(
        host,
        cacheKey: 'claude',
        label: 'Claude ACP',
        shimNames: const ['claude-agent-acp', 'claude-code-acp'],
        package: '@agentclientprotocol/claude-agent-acp',
        onProgress: onProgress,
      );
    }
    if (await isWindowsRemote(host)) {
      return _ensureWindowsRemoteNpmAgent(
        host,
        cacheKey: 'claude',
        label: 'Claude ACP',
        shimNames: const ['claude-agent-acp', 'claude-code-acp'],
        package: '@agentclientprotocol/claude-agent-acp',
        onProgress: onProgress,
      );
    }

    onProgress?.call('Looking for Claude ACP…');
    var path = await _resolveClaudeAcpPathOnHost(host);
    if (path != null) {
      _cacheToolPath('claude:${host.id}', path);
      onProgress?.call('Claude ACP ready');
      return path;
    }

    onProgress?.call('First Claude setup on this host — usually 3–8 minutes…');

    // Fast path: npm/nvm only (tmux + ADSM are handled separately).
    try {
      await _tryClaudeInlineInstallOnHost(host, onProgress: onProgress);
      path = await _resolveClaudeAcpPathOnHost(host);
      if (path != null) {
        _cacheToolPath('claude:${host.id}', path);
        onProgress?.call('Claude ACP ready');
        return path;
      }
    } catch (e) {
      SafeLog.d('claude ACP inline install failed', e);
      onProgress?.call('Inline install failed — trying full setup script…');
    }

    final installed = await _runAgentDockInstallScriptOnHost(
      host,
      scriptName: 'claude-acp.sh',
      onProgress: onProgress,
      timeout: const Duration(minutes: 15),
    );
    if (!installed) {
      onProgress?.call('Retrying npm install…');
      try {
        await _tryClaudeInlineInstallOnHost(host, onProgress: onProgress);
      } catch (e) {
        SafeLog.d('claude ACP inline install retry failed', e);
      }
    }

    path = await _resolveClaudeAcpPathOnHost(host);
    if (path == null) {
      throw MissingToolException(
        'Claude Code ACP adapter',
        kRemoteClaudeSetupGuide.trim(),
      );
    }
    _cacheToolPath('claude:${host.id}', path);
    onProgress?.call('Claude ACP ready');
    return path;
  }

  /// The maintained adapter is TypeScript (`@agentclientprotocol/codex-acp`)
  /// and bundles the Codex CLI's native binary, so only Node 20+ is needed.
  static const _codexInlineInstall = r'''
set -e
export PATH="$HOME/.local/bin:$HOME/.npm-global/bin:/usr/local/bin:/opt/homebrew/bin:$PATH"
[ -s "$HOME/.nvm/nvm.sh" ] && . "$HOME/.nvm/nvm.sh"
mkdir -p "$HOME/.local/bin"

node_ok() {
  command -v node >/dev/null 2>&1 || return 1
  major="$(node -p 'process.versions.node.split(".")[0]' 2>/dev/null || echo 0)"
  [ "${major:-0}" -ge 20 ]
}
if ! node_ok || ! command -v npm >/dev/null 2>&1; then
  if [ ! -s "$HOME/.nvm/nvm.sh" ]; then
    curl -fsSL https://raw.githubusercontent.com/nvm-sh/nvm/v0.40.1/install.sh | bash
  fi
  . "$HOME/.nvm/nvm.sh"
  nvm install --lts
fi
# `.` of a missing file is fatal under set -e in POSIX sh, even with || true.
if [ -s "$HOME/.nvm/nvm.sh" ]; then . "$HOME/.nvm/nvm.sh"; fi
node_ok

npm install -g @agentclientprotocol/codex-acp@latest

NODE_BIN="$(dirname "$(command -v node)")"
PREFIX_BIN="$(npm prefix -g 2>/dev/null)/bin"
REAL=
for dir in "$NODE_BIN" "$PREFIX_BIN"; do
  [ -d "$dir" ] || continue
  [ "$(cd "$dir" && pwd -P)" = "$(cd "$HOME/.local/bin" && pwd -P)" ] && continue
  if [ -x "$dir/codex-acp" ]; then REAL="$dir/codex-acp"; break; fi
done
[ -n "$REAL" ]

{
  printf '#!/usr/bin/env bash\n'
  printf 'export NVM_DIR="${NVM_DIR:-$HOME/.nvm}"\n'
  printf '[ -s "$NVM_DIR/nvm.sh" ] && . "$NVM_DIR/nvm.sh"\n'
  printf 'for d in "$HOME"/.nvm/versions/node/*/bin; do\n'
  printf '  [ -d "$d" ] && PATH="$d:$PATH"\n'
  printf 'done\n'
  printf 'export PATH="$HOME/.local/bin:%s:$PATH"\n' "$NODE_BIN"
  printf 'export NO_BROWSER=1\n'
  printf 'exec %q "$@"\n' "$REAL"
} > "$HOME/.local/bin/codex-acp"
chmod +x "$HOME/.local/bin/codex-acp"

# `codex` CLI for `codex login` — the adapter bundles it.
CODEX_JS="$(npm root -g 2>/dev/null)/@agentclientprotocol/codex-acp/node_modules/@openai/codex/bin/codex.js"
if ! command -v codex >/dev/null 2>&1 && [ -f "$CODEX_JS" ]; then
  {
    printf '#!/usr/bin/env bash\n'
    printf 'export NVM_DIR="${NVM_DIR:-$HOME/.nvm}"\n'
    printf '[ -s "$NVM_DIR/nvm.sh" ] && . "$NVM_DIR/nvm.sh"\n'
    printf 'for d in "$HOME"/.nvm/versions/node/*/bin; do\n'
    printf '  [ -d "$d" ] && PATH="$d:$PATH"\n'
    printf 'done\n'
    printf 'export PATH="%s:$PATH"\n' "$NODE_BIN"
    printf 'exec node %q "$@"\n' "$CODEX_JS"
  } > "$HOME/.local/bin/codex"
  chmod +x "$HOME/.local/bin/codex"
fi
test -x "$HOME/.local/bin/codex-acp"
''';

  Future<void> _tryCodexInlineInstallOnHost(
    Host host, {
    void Function(String status)? onProgress,
  }) async {
    onProgress?.call('Installing Codex ACP adapter (npm)…');
    if (_preferLocalFs(host)) {
      await exec(
        host,
        _codexInlineInstall,
        timeout: const Duration(minutes: 12),
      );
      return;
    }
    final client = await connect(host).timeout(
      const Duration(seconds: 30),
      onTimeout: () => throw TimeoutException(
        'SSH connect timed out while installing Codex ACP',
      ),
    );
    await _runWithInstallProgress(
      client,
      _codexInlineInstall,
      hostId: host.id,
      timeout: const Duration(minutes: 12),
      onProgress: onProgress,
    );
  }

  /// Resolves the Codex ACP adapter, installing it (with the bundled Codex
  /// CLI) if needed.
  Future<String> ensureCodexAcpBinary(
    Host host, {
    void Function(String status)? onProgress,
  }) async {
    final cached = cachedCodexAcp(host.id);
    if (cached != null) {
      onProgress?.call('Codex ACP ready');
      return cached;
    }
    if (_isWindowsLocal(host)) {
      return _ensureWindowsNpmAgent(
        host,
        cacheKey: 'codex',
        label: 'Codex ACP',
        shimNames: const ['codex-acp'],
        package: '@agentclientprotocol/codex-acp',
        onProgress: onProgress,
      );
    }
    if (await isWindowsRemote(host)) {
      return _ensureWindowsRemoteNpmAgent(
        host,
        cacheKey: 'codex',
        label: 'Codex ACP',
        shimNames: const ['codex-acp'],
        package: '@agentclientprotocol/codex-acp',
        onProgress: onProgress,
      );
    }

    onProgress?.call('Looking for Codex ACP…');
    var path = await _resolveCodexAcpPathOnHost(host);
    if (path != null) {
      _cacheToolPath('codex:${host.id}', path);
      onProgress?.call('Codex ACP ready');
      return path;
    }

    onProgress?.call('First Codex setup on this host — usually 2–5 minutes…');

    try {
      await _tryCodexInlineInstallOnHost(host, onProgress: onProgress);
      path = await _resolveCodexAcpPathOnHost(host);
      if (path != null) {
        _cacheToolPath('codex:${host.id}', path);
        onProgress?.call('Codex ACP ready');
        return path;
      }
    } catch (e) {
      SafeLog.d('codex ACP inline install failed', e);
      onProgress?.call('Inline install failed — trying full setup script…');
    }

    final installed = await _runAgentDockInstallScriptOnHost(
      host,
      scriptName: 'codex-acp.sh',
      onProgress: onProgress,
      timeout: const Duration(minutes: 15),
    );
    if (!installed) {
      onProgress?.call('Retrying npm install…');
      try {
        await _tryCodexInlineInstallOnHost(host, onProgress: onProgress);
      } catch (e) {
        SafeLog.d('codex ACP inline install retry failed', e);
      }
    }

    path = await _resolveCodexAcpPathOnHost(host);
    if (path == null) {
      throw MissingToolException(
        'Codex ACP adapter',
        kRemoteCodexSetupGuide.trim(),
      );
    }
    _cacheToolPath('codex:${host.id}', path);
    onProgress?.call('Codex ACP ready');
    return path;
  }

  /// Installs/starts ADSM on the host and verifies it is running *this build's
  /// payload* — `build == kAdsmPayloadDigest`, not a version comparison.
  ///
  /// The version gate this replaced could only ask "is the host at least
  /// 0.7.19?", so a behaviour-only change to `host/adsm` left every
  /// already-provisioned host judged up to date, and a hand-edited version
  /// string made a host up to date forever. The digest covers the bytes, so
  /// equal means equal and anything else — different digest, no digest, a
  /// daemon too old to report one — uploads.
  ///
  /// Prefers uploading the ADSM package bundled with this app. GitHub is only
  /// used when this build has no ADSM assets (should not happen in release).
  ///
  /// Set [allowUpgrade] to false on reconnects so we never restart the daemon
  /// mid-chat — that was killing the shared bridge and causing reconnect
  /// loops. Deferring is now purely a scheduling decision: the skipped host
  /// records the build it actually reported, so it stays visibly stale until
  /// a connect that may restart replaces it. Under the version gate, deferring
  /// and "up to date" were indistinguishable afterwards.
  Future<void> ensureAdsm(
    Host host, {
    void Function(String status)? onProgress,
    bool allowUpgrade = true,
  }) async {
    final prev = _adsmEnsureInflight[host.id];
    final run = () async {
      if (prev != null) {
        onProgress?.call('Waiting for ADSM setup on this host…');
        try {
          await prev.timeout(const Duration(seconds: 30));
          if (isAdsmReady(host.id) && !allowUpgrade) {
            onProgress?.call('ADSM ready');
            return;
          }
        } on TimeoutException {
          SafeLog.d(
            'prior ensureAdsm still running for ${host.id}; abandoning wait',
          );
          if (identical(_adsmEnsureInflight[host.id], prev)) {
            _adsmEnsureInflight.remove(host.id);
          }
          onProgress?.call('Retrying ADSM…');
          // Only drop the connection when it is actually dead: this host's
          // other chats are using it, and tearing it down for a slow probe
          // failed their next command with "transport is closed".
          await _evictTransportIfDead(host.id);
        } catch (_) {}
      }
      await _ensureAdsmBody(
        host,
        onProgress: onProgress,
        allowUpgrade: allowUpgrade,
      );
    }();
    _adsmEnsureInflight[host.id] = run;
    try {
      await run;
    } finally {
      if (identical(_adsmEnsureInflight[host.id], run)) {
        _adsmEnsureInflight.remove(host.id);
      }
    }
  }

  /// Find (or `npm install -g`) an ACP adapter on This PC.
  Future<String> _ensureWindowsNpmAgent(
    Host host, {
    required String cacheKey,
    required String label,
    required List<String> shimNames,
    required String package,
    void Function(String status)? onProgress,
  }) async {
    onProgress?.call('Looking for $label…');
    var path = await WindowsLocalAgent.findNpmAgent(shimNames);
    if (path == null) {
      try {
        await WindowsLocalAgent.npmInstallGlobal(
          package,
          onProgress: onProgress,
        );
      } on StateError catch (e) {
        throw MissingToolException(label, e.message);
      }
      path = await WindowsLocalAgent.findNpmAgent(shimNames);
    }
    if (path == null) {
      throw MissingToolException(
        label,
        '`npm install -g $package` finished but `${shimNames.first}` was not '
        'found. Check that npm\'s global folder is on PATH.',
      );
    }
    _cacheToolPath('$cacheKey:${host.id}', path);
    onProgress?.call('$label ready');
    return path;
  }

  /// Where npm put an agent's Windows shim (`__NAMES__` are the candidate
  /// names), as a native path. The daemon
  /// starts agents with CreateProcess, which can run `C:\…\x.cmd` but not
  /// the `/c/…/x` shell script that `command -v` finds in Git Bash.
  static const _windowsNpmShimLookup = r'''
for n in __NAMES__; do
  f="$APPDATA/npm/$n.cmd"
  if [ -f "$f" ]; then cygpath -w "$f"; exit 0; fi
done
for n in __NAMES__; do
  w="$(where.exe "$n" 2>/dev/null | tr -d '\r' | grep -iE '\.(cmd|exe|bat)$' | head -n 1)"
  if [ -n "$w" ]; then printf '%s\n' "$w"; exit 0; fi
done
exit 0
''';

  /// [_ensureWindowsNpmAgent] for a Windows PC reached over SSH.
  Future<String> _ensureWindowsRemoteNpmAgent(
    Host host, {
    required String cacheKey,
    required String label,
    required List<String> shimNames,
    required String package,
    void Function(String status)? onProgress,
  }) async {
    onProgress?.call('Looking for $label…');
    final lookup = _windowsNpmShimLookup.replaceAll(
      '__NAMES__',
      shimNames.map(shellQuote).join(' '),
    );
    Future<String?> find() async {
      final out = await exec(
        host,
        'sh -c ${shellQuote(lookup)}',
        timeout: const Duration(seconds: 20),
      );
      final path = out.trim().split('\n').last.trim();
      return path.isEmpty ? null : path;
    }

    var path = await find();
    if (path == null) {
      onProgress?.call('Installing $label on ${host.displayLabel}…');
      try {
        await exec(
          host,
          'npm install -g ${shellQuote(package)}',
          timeout: const Duration(minutes: 8),
        );
      } catch (e) {
        SafeLog.d('npm install of $package on ${host.displayLabel} failed', e);
      }
      path = await find();
    }
    if (path == null) {
      throw MissingToolException(
        label,
        '${shimNames.first} is not installed on ${host.displayLabel}. On that '
        'PC, install Node.js 20+ and run `npm install -g $package`, then '
        'reconnect.',
      );
    }
    _cacheToolPath('$cacheKey:${host.id}', path);
    onProgress?.call('$label ready');
    return path;
  }

  /// Windows ADSM listens on a token-protected loopback port, not the Unix
  /// socket the Linux probe looks for, and Git Bash has no `pkill` for the
  /// Linux restart. `agentdock-adsm` itself knows the port, so ask it.
  static const _adsmStatusWindows = r'''
export PATH="$HOME/.local/bin:$PATH"
agentdock-adsm status 2>/dev/null
''';

  static const _adsmRestartScriptWindows = r'''
set -e
chmod +x "$HOME/.local/bin/agentdock-adsm"
export PATH="$HOME/.local/bin:$PATH"
agentdock-adsm stop >/dev/null 2>&1 || true
if ! agentdock-adsm ensure-running; then
  echo "ADSM_START_FAILED" >&2
  tail -n 25 "$HOME/.agentdock/adsm.log" >&2 2>/dev/null || true
  exit 1
fi
''';

  Future<({String? version, String? build})> _windowsRemoteAdsmStatus(
    Host host,
  ) async {
    try {
      final out = await exec(
        host,
        _adsmStatusWindows,
        timeout: const Duration(seconds: 20),
      );
      return (
        version: WindowsLocalAgent.versionFromStatus(out),
        // `agentdock-adsm status` prints the raw `daemon.status` reply, so the
        // digest is in the same line the version comes from.
        build: RegExp(r'"build"\s*:\s*"([^"]+)"').firstMatch(out)?.group(1),
      );
    } catch (e) {
      SafeLog.d('ADSM status on ${host.displayLabel} failed', e);
      return (version: null, build: null);
    }
  }

  /// [_ensureAdsmWindowsLocal] for a Windows PC reached over SSH.
  Future<void> _ensureAdsmWindowsRemote(
    Host host, {
    void Function(String status)? onProgress,
    required bool allowUpgrade,
  }) async {
    onProgress?.call('Checking ADSM…');
    var running = await _windowsRemoteAdsmStatus(host);
    if (running.version == null) {
      onProgress?.call('Starting ADSM…');
      try {
        await exec(
          host,
          'export PATH="\$HOME/.local/bin:\$PATH"; agentdock-adsm ensure-running',
          timeout: const Duration(seconds: 30),
        );
      } catch (e) {
        SafeLog.d('ADSM ensure-running on ${host.displayLabel} failed', e);
      }
      running = await _windowsRemoteAdsmStatus(host);
    }
    if (running.version != null &&
        (adsmBuildMatches(running.build) || !allowUpgrade)) {
      _markAdsmReady(
        host.id,
        version: running.version,
        build: running.build,
      );
      onProgress?.call('ADSM ready');
      return;
    }
    final client = await connect(host);
    final push = await _pushBundledAdsm(
      client,
      hostId: host.id,
      onProgress: onProgress,
      restartScript: _adsmRestartScriptWindows,
    );
    final after = await _windowsRemoteAdsmStatus(host);
    if (push != _BundledAdsmPush.ok || !adsmBuildMatches(after.build)) {
      throw MissingToolException(
        'ADSM',
        'ADSM build $kAdsmPayloadDigestShort did not come up on '
            '${host.displayLabel} (running: v${after.version ?? 'none'} / '
            '${shortAdsmBuild(after.build)}). On that PC, see '
            '%USERPROFILE%\\.agentdock\\adsm.log.',
      );
    }
    _markAdsmReady(host.id, version: after.version, build: after.build);
    onProgress?.call('ADSM v${after.version} ready');
  }

  /// Windows This PC: install bundled ADSM and run it with Python directly.
  Future<void> _ensureAdsmWindowsLocal(
    Host host, {
    void Function(String status)? onProgress,
    required bool allowUpgrade,
  }) async {
    onProgress?.call('Checking ADSM…');
    final running = await WindowsLocalAgent.runningVersion();
    // This PC has no shell in the install path, so read the digest file the
    // same way the daemon does rather than parsing a status line.
    final runningBuild = await _readLocalAdsmBuild();
    if (running != null && (adsmBuildMatches(runningBuild) || !allowUpgrade)) {
      _markAdsmReady(host.id, version: running, build: runningBuild);
      onProgress?.call('ADSM ready');
      return;
    }
    onProgress?.call('Installing ADSM v$kRequiredAdsmVersion…');
    try {
      final payloads = await _loadBundledAdsmPayloads();
      // Before the restart: the daemon reads the digest once at start-up.
      await _writeLocalAdsmBuild();
      await WindowsLocalAgent.installAndRestart(payloads);
    } on StateError catch (e) {
      throw MissingToolException('ADSM', e.message);
    }
    final version = await WindowsLocalAgent.runningVersion();
    final build = await _readLocalAdsmBuild();
    if (version == null || !adsmBuildMatches(build)) {
      throw MissingToolException(
        'ADSM',
        'ADSM did not come up on This PC (running: v${version ?? 'none'} / '
            '${shortAdsmBuild(build)}, expected $kAdsmPayloadDigestShort). '
            'See %USERPROFILE%\\.agentdock\\adsm.log.',
      );
    }
    _markAdsmReady(host.id, version: version, build: build);
    onProgress?.call('ADSM v$version ready');
  }

  Future<void> _ensureAdsmBody(
    Host host, {
    void Function(String status)? onProgress,
    required bool allowUpgrade,
  }) async {
    if (_isWindowsLocal(host)) {
      return _ensureAdsmWindowsLocal(
        host,
        onProgress: onProgress,
        allowUpgrade: allowUpgrade,
      );
    }
    if (await isWindowsRemote(host)) {
      return _ensureAdsmWindowsRemote(
        host,
        onProgress: onProgress,
        allowUpgrade: allowUpgrade,
      );
    }
    final local = _preferLocalFs(host);
    SSHClient? client;
    if (!local) {
      onProgress?.call('Opening SSH for ADSM…');
      try {
        client = await connect(host).timeout(
          const Duration(seconds: 45),
          onTimeout: () => throw TimeoutException(
            'Timed out opening SSH to ${host.displayLabel}',
          ),
        );
      } on TimeoutException {
        rethrow;
      }
    }
    var lastProbe = '';

    Future<SSHClient> refreshClient() async {
      if (local) {
        throw StateError('Local This Mac/PC has no SSH client to refresh');
      }
      onProgress?.call('Reconnecting SSH for ADSM…');
      // Shared connection: evict it only once a ping confirms it is dead,
      // otherwise this chat's reconnect breaks every other chat on the host.
      await _evictTransportIfDead(host.id);
      client = await connect(host).timeout(
        const Duration(seconds: 45),
        onTimeout: () => throw TimeoutException(
          'Timed out reconnecting SSH to ${host.displayLabel}',
        ),
      );
      return client!;
    }

    Future<String> runCmd(
      String command, {
      Duration timeout = const Duration(seconds: 35),
    }) async {
      if (local) {
        return _execLocal(command, timeout: timeout);
      }
      if (client!.isClosed) await refreshClient();
      return _run(client!, command, hostId: host.id, timeout: timeout);
    }

    bool transportDead(Object e) {
      final t = e.toString().toLowerCase();
      return t.contains('transport is closed') ||
          t.contains('connection reset') ||
          t.contains('broken pipe') ||
          t.contains('socket has been shut down');
    }

    Future<_AdsmProbe> quickPing() async {
      try {
        final out = await runCmd(r'''
set +e
python3 - <<'PY' 2>/dev/null
import json, os, socket, sys
p = os.path.expanduser("~/.agentdock/adsm.sock")
if not os.path.exists(p):
    print("ADSM_PROBE=missing_sock")
    sys.exit(0)
s = socket.socket(socket.AF_UNIX)
s.settimeout(3)
try:
    s.connect(p)
    s.sendall(b'{"id":1,"method":"ping","params":{}}\n')
    data = s.recv(8192).decode("utf-8", "replace")
    print(data.strip())
    ver = ""
    build = ""
    try:
        msg = json.loads(data.strip().splitlines()[0])
        result = msg.get("result") or {}
        ver = str(result.get("version") or "")
        build = str(result.get("build") or "")
    except Exception:
        pass
    if ver:
        print(f"ADSM_VERSION={ver}")
    if build:
        print(f"ADSM_BUILD={build}")
    if '"ok"' in data or "version" in data:
        print("ADSM_PROBE=ok")
        sys.exit(0)
except Exception as e:
    print(f"ADSM_SOCK_ERR={e}")
finally:
    try:
        s.close()
    except Exception:
        pass
sys.exit(0)
PY
''', timeout: const Duration(seconds: 15));
        lastProbe = out.trim();
        return (
          ok: out.contains('ADSM_PROBE=ok'),
          hasBin: true,
          version: _probeField(out, 'ADSM_VERSION'),
          build: _probeField(out, 'ADSM_BUILD'),
          raw: lastProbe,
        );
      } catch (e) {
        SafeLog.d('ADSM quick ping failed', e);
        return (
          ok: false,
          hasBin: true,
          version: null,
          build: null,
          raw: '$e',
        );
      }
    }

    Future<_AdsmProbe> probe() async {
      try {
        final out = await runCmd(r'''
set +e
export PATH="$HOME/.local/bin:$PATH"
BIN="$(command -v agentdock-adsm 2>/dev/null)"
[ -n "$BIN" ] || BIN="$HOME/.local/bin/agentdock-adsm"

# Direct socket ping — works even when the wrapper is not on PATH.
python3 - <<'PY' 2>/dev/null
import json, os, socket, sys
p = os.path.expanduser("~/.agentdock/adsm.sock")
if not os.path.exists(p):
    sys.exit(2)
s = socket.socket(socket.AF_UNIX)
s.settimeout(3)
try:
    s.connect(p)
    s.sendall(b'{"id":1,"method":"ping","params":{}}\n')
    data = s.recv(8192).decode("utf-8", "replace")
    print(data.strip())
    ver = ""
    build = ""
    try:
        msg = json.loads(data.strip().splitlines()[0])
        result = msg.get("result") or {}
        ver = str(result.get("version") or "")
        build = str(result.get("build") or "")
    except Exception:
        pass
    if ver:
        print(f"ADSM_VERSION={ver}")
    if build:
        print(f"ADSM_BUILD={build}")
    if '"ok"' in data or "version" in data:
        print("ADSM_PROBE=ok")
        sys.exit(0)
except Exception as e:
    print(f"ADSM_SOCK_ERR={e}")
    sys.exit(1)
finally:
    try:
        s.close()
    except Exception:
        pass
sys.exit(1)
PY
SOCK_EC=$?
if [ "$SOCK_EC" -eq 0 ]; then
  exit 0
fi

if [ ! -x "$BIN" ]; then
  echo "ADSM_PROBE=missing_bin"
  exit 0
fi
echo "ADSM_BIN=$BIN"
OUT="$("$BIN" ensure-running 2>&1)"
EC=$?
printf '%s\n' "$OUT"
# Re-ping after ensure-running for version.
python3 - <<'PY' 2>/dev/null
import json, os, socket, sys
p = os.path.expanduser("~/.agentdock/adsm.sock")
if not os.path.exists(p):
    sys.exit(0)
s = socket.socket(socket.AF_UNIX)
s.settimeout(3)
try:
    s.connect(p)
    s.sendall(b'{"id":1,"method":"ping","params":{}}\n')
    data = s.recv(8192).decode("utf-8", "replace")
    print(data.strip())
    msg = json.loads(data.strip().splitlines()[0])
    result = msg.get("result") or {}
    ver = str(result.get("version") or "")
    build = str(result.get("build") or "")
    if ver:
        print(f"ADSM_VERSION={ver}")
    if build:
        print(f"ADSM_BUILD={build}")
except Exception:
    pass
finally:
    try:
        s.close()
    except Exception:
        pass
PY
if [ "$EC" -eq 0 ]; then
  echo "ADSM_PROBE=ok"
else
  echo "ADSM_PROBE=ensure_failed ec=$EC"
fi
"$BIN" status 2>/dev/null | head -1 || true
exit 0
''', timeout: const Duration(seconds: 20));
        lastProbe = out.trim();
        SafeLog.d('ADSM probe: $lastProbe');
        var version = _probeField(out, 'ADSM_VERSION');
        var build = _probeField(out, 'ADSM_BUILD');
        // Fallback: parse out of the status / ping JSON line the script also
        // echoes, in case the helper's own `print` was cut off.
        version ??= RegExp(
          r'"version"\s*:\s*"([^"]+)"',
        ).firstMatch(out)?.group(1);
        build ??= RegExp(r'"build"\s*:\s*"([^"]+)"').firstMatch(out)?.group(1);
        return (
          ok: out.contains('ADSM_PROBE=ok'),
          hasBin: !out.contains('ADSM_PROBE=missing_bin'),
          version: version,
          build: build,
          raw: out,
        );
      } catch (e) {
        lastProbe = e.toString();
        SafeLog.d('ADSM probe exception', e);
        if (transportDead(e)) {
          try {
            await refreshClient();
          } catch (_) {}
        }
        return (
          ok: false,
          hasBin: false,
          version: null,
          build: null,
          raw: lastProbe,
        );
      }
    }

    // Set when this build shipped without ADSM assets and the GitHub
    // installer ran instead. That payload is `main`'s, not ours, so it can
    // never hash to [kAdsmPayloadDigest] — insisting on the digest would
    // report a host that just installed correctly as permanently broken. The
    // version gate is the best this path can do, and it is the path that
    // "should not happen in release".
    var payloadFromGitHub = false;

    /// Whether [s] is a host we should leave alone.
    bool upToDate(_AdsmProbe s) =>
        s.ok &&
        (adsmBuildMatches(s.build) ||
            (payloadFromGitHub &&
                adsmVersionMeets(s.version, kRequiredAdsmVersion)));

    Future<void> installOrUpgrade({required String reason}) async {
      onProgress?.call(reason);
      if (!local && (client!.isClosed || transportDead(lastProbe))) {
        await refreshClient();
      }
      // Ship this app's ADSM first — GitHub main can lag a local version bump.
      final push = local
          ? await _pushBundledAdsmLocal(onProgress: onProgress)
          : await _pushBundledAdsm(
              client!,
              hostId: host.id,
              onProgress: onProgress,
            );
      if (push == _BundledAdsmPush.ok) return;

      if (push == _BundledAdsmPush.failed) {
        throw MissingToolException(
          'ADSM',
          'Could not upload the ADSM package bundled with this app '
              '(v$kRequiredAdsmVersion). GitHub install was skipped because '
              'main can lag this build and would restart the daemon on every '
              'retry.\n\nCheck SSH/SFTP to the host and reconnect.\n\n'
              '# Probe:\n$lastProbe',
        );
      }

      // Assets missing from this build — last resort.
      payloadFromGitHub = true;
      final installed = await _runAgentDockInstallScriptOnHost(
        host,
        scriptName: 'install-adsm.sh',
        onProgress: onProgress,
      );
      if (!installed) {
        onProgress?.call('Starting ADSM…');
        try {
          await runCmd(r'''
set +e
export PATH="$HOME/.local/bin:$PATH"
command -v agentdock-adsm >/dev/null || exit 1
agentdock-adsm ensure-running
exit 0
''', timeout: const Duration(seconds: 45));
        } catch (e) {
          SafeLog.d('ADSM ensure-running after failed install failed', e);
        }
      }
    }

    /// Why this host is about to be replaced, in the words the user sees.
    ///
    /// The version is still the readable half of the story — "host has 0.7.18,
    /// this app needs 0.7.19" is a sentence someone can act on — but it is no
    /// longer the question. Two daemons at the same version and different
    /// bytes is the case that shipped four fixes to nobody, so it gets a
    /// sentence of its own rather than being invisible.
    String upgradeReason(_AdsmProbe s) {
      final have = s.version ?? 'unknown';
      if (!adsmVersionMeets(s.version, kRequiredAdsmVersion)) {
        return 'ADSM mismatch — host has v$have, this app needs '
            'v$kRequiredAdsmVersion. Updating…';
      }
      return 'ADSM build mismatch on v$have — host has '
          '${shortAdsmBuild(s.build)}, this app ships '
          '$kAdsmPayloadDigestShort. Updating…';
    }

    String readyLine(_AdsmProbe s) =>
        'ADSM ready (v${s.version ?? "unknown"} · ${shortAdsmBuild(s.build)})';

    Future<bool> waitForPayload({int attempts = 10}) async {
      for (var i = 0; i < attempts; i++) {
        await Future<void>.delayed(Duration(milliseconds: 400 + i * 200));
        final state = await probe();
        if (upToDate(state)) {
          _markAdsmReady(host.id, version: state.version, build: state.build);
          onProgress?.call(readyLine(state));
          return true;
        }
        onProgress?.call(
          'Waiting for ADSM build $kAdsmPayloadDigestShort… '
          '(host reports ${shortAdsmBuild(state.build)})',
        );
      }
      return false;
    }

    onProgress?.call('Checking ADSM…');
    // Soft reconnect / already-ready: prefer a cheap unix-socket ping so a
    // hung `ensure-running` (common behind ProxyJump) does not burn the
    // whole connect budget. Full probe is the fallback.
    if (!allowUpgrade || isAdsmReady(host.id)) {
      final quick = await quickPing();
      if (quick.ok) {
        _markAdsmReady(host.id, version: quick.version, build: quick.build);
        // `!allowUpgrade` means "do not restart mid-chat" and stops here even
        // on a mismatch. When upgrading *is* allowed, a cached-ready host
        // whose digest moved under us (another device, a hand install) falls
        // through to the full probe instead of being waved past: the whole
        // point of the digest is that it is checked, not remembered.
        if (!allowUpgrade || adsmBuildMatches(quick.build)) {
          onProgress?.call(readyLine(quick));
          return;
        }
      }
    }
    var state = await probe();

    // Healthy and running exactly this build → done. This is the whole gate:
    // equal digests skip, anything else uploads.
    if (upToDate(state)) {
      _markAdsmReady(host.id, version: state.version, build: state.build);
      onProgress?.call(readyLine(state));
      return;
    }

    // Reconnect / soft path: keep a working daemon alive; never pkill.
    //
    // Deferring is safe now in a way it was not before. The gate is exact, so
    // a host skipped mid-chat is not "probably fine" — it is recorded as a
    // build this app did not ship, and the next connect that may restart
    // uploads. Nothing silently decides it is up to date in between.
    if (!allowUpgrade || isAdsmReady(host.id)) {
      if (state.ok) {
        _markAdsmReady(host.id, version: state.version, build: state.build);
        onProgress?.call(
          'ADSM v${state.version ?? "unknown"} (build '
          '${shortAdsmBuild(state.build)}) running; this app ships '
          '$kAdsmPayloadDigestShort — not restarting mid-chat',
        );
        return;
      }
      if (state.hasBin) {
        onProgress?.call('Starting ADSM…');
        state = await probe(); // ensure-running is inside probe path
        if (state.ok) {
          _markAdsmReady(host.id, version: state.version, build: state.build);
          onProgress?.call(readyLine(state));
          return;
        }
      }
      throw MissingToolException(
        'ADSM',
        'ADSM is not running on the host and upgrade was skipped '
            '(reconnect path).\n\n# Probe:\n$lastProbe',
      );
    }

    // Running, but not this payload — the one case the version gate missed.
    if (state.ok) {
      await installOrUpgrade(reason: upgradeReason(state));
      if (await waitForPayload()) return;
      throw MissingToolException(
        'ADSM',
        'ADSM mismatch — cannot run until the host runs this app\'s daemon '
            '(build $kAdsmPayloadDigestShort). The host still reports '
            'v${state.version ?? "unknown"} / '
            '${shortAdsmBuild(state.build)}.\n'
            'Open this agent again to retry the automatic update.\n\n'
            '# Probe:\n$lastProbe',
      );
    }

    // Binary present but daemon not healthy — start/repair only first.
    if (state.hasBin) {
      onProgress?.call('Starting ADSM…');
      for (var i = 0; i < 3; i++) {
        onProgress?.call('Starting ADSM… (${i + 1}/3)');
        // Yield so Flutter can paint / handle input between SSH probes.
        await Future<void>.delayed(Duration(milliseconds: 50 + i * 100));
        state = await probe();
        if (upToDate(state)) {
          _markAdsmReady(host.id, version: state.version, build: state.build);
          onProgress?.call(readyLine(state));
          return;
        }
        if (state.ok) break; // answering, wrong payload — fall through
      }
      if (state.ok) {
        await installOrUpgrade(reason: upgradeReason(state));
        if (await waitForPayload()) return;
      } else {
        throw MissingToolException(
          'ADSM',
          '${kRemoteAdsmSetupGuide.trim()}\n\n'
              '# Probe (daemon binary found but not healthy):\n$lastProbe',
        );
      }
    }

    // Missing binary, dead probe, or upgrade path above failed — push/install.
    if (!state.hasBin || !upToDate(state)) {
      await installOrUpgrade(
        reason: state.hasBin
            ? upgradeReason(state)
            : 'Installing ADSM on the remote…',
      );
    }

    if (await waitForPayload()) return;

    state = await probe();
    if (state.ok) {
      throw MissingToolException(
        'ADSM',
        'ADSM mismatch — cannot run. The host still reports '
            'v${state.version ?? "unknown"} / ${shortAdsmBuild(state.build)}; '
            'this app ships $kAdsmPayloadDigestShort.\n'
            'Reconnect to retry the automatic update.\n\n# Probe:\n$lastProbe',
      );
    }

    throw MissingToolException(
      'ADSM',
      '${kRemoteAdsmSetupGuide.trim()}\n\n# Probe:\n$lastProbe',
    );
  }

  /// The shipped file list lives in `adsm_bundle.dart`, because
  /// `tool/gen_adsm_build.dart` and the freshness test have to hash exactly
  /// what this uploads. A second copy here would let the digest describe a
  /// payload nobody sends.
  Future<Map<String, Uint8List>> _loadBundledAdsmPayloads() async {
    final payloads = <String, Uint8List>{};
    Uint8List read(ByteData data) =>
        data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes);
    for (final path in bundledHostPayloadPaths()) {
      payloads[path] = read(await rootBundle.load('host/$path'));
    }
    return payloads;
  }

  static const _adsmWrapper = r'''
#!/usr/bin/env bash
export PYTHONPATH="$HOME/.local/share/agentdock/host${PYTHONPATH:+:$PYTHONPATH}"
export PATH="$HOME/.local/bin:$PATH"
# Prefer the newest Python 3 on PATH (uv/pyenv installs live in ~/.local/bin);
# the system python3 on older distros can be 3.8.
for py in python3.14 python3.13 python3.12 python3.11 python3.10 python3.9 python3; do
  if command -v "$py" >/dev/null 2>&1 && "$py" -c 'import sys; sys.exit(0 if sys.version_info >= (3, 9) else 1)' 2>/dev/null; then
    exec "$py" -m adsm "$@"
  fi
done
exec python3 -m adsm "$@"
''';

  /// `archon` on PATH, so the skill's instructions are runnable.
  static const _archonWrapper = r'''
#!/usr/bin/env bash
export PYTHONPATH="$HOME/.local/share/agentdock/host${PYTHONPATH:+:$PYTHONPATH}"
export PATH="$HOME/.local/bin:$PATH"
for py in python3.14 python3.13 python3.12 python3.11 python3.10 python3.9 python3; do
  if command -v "$py" >/dev/null 2>&1 && "$py" -c 'import sys; sys.exit(0 if sys.version_info >= (3, 9) else 1)' 2>/dev/null; then
    exec "$py" -m archon "$@"
  fi
done
exec python3 -m archon "$@"
''';

  /// Records the digest of what we just wrote where the daemon reads it.
  ///
  /// Runs after the files land and before `ensure-running`, because the daemon
  /// reads the file once at start-up. Written with `printf` and no trailing
  /// newline games: `read_build` takes the first line and rejects anything
  /// that is not one hex token, so a torn write reads as "no build" and the
  /// next connect uploads again rather than trusting a half-digest.
  static String _recordBuildScript([String digest = kAdsmPayloadDigest]) =>
      'mkdir -p "\$HOME/.agentdock"\n'
      'printf %s ${shellQuote(digest)} > "\$HOME/.agentdock/adsm.build"\n';

  static const _adsmRestartScript = r'''
set -e
chmod +x "$HOME/.local/bin/agentdock-adsm"
export PATH="$HOME/.local/bin:$PATH"
pkill -f '[Pp]ython[0-9.]* -m adsm serve' 2>/dev/null || true
for i in 1 2 3 4 5 6 7 8 9 10; do
  pgrep -f '[Pp]ython[0-9.]* -m adsm serve' >/dev/null 2>&1 || break
  sleep 0.5
done
pkill -KILL -f '[Pp]ython[0-9.]* -m adsm serve' 2>/dev/null || true
rm -f "$HOME/.agentdock/adsm.sock" 2>/dev/null || true
if ! agentdock-adsm ensure-running; then
  echo "ADSM_START_FAILED" >&2
  tail -n 25 "$HOME/.agentdock/adsm.log" >&2 2>/dev/null || true
  exit 1
fi
''';

  /// `~/.agentdock/adsm.build` on This Mac/PC, written with dart:io rather
  /// than a shell line: Windows This PC has no shell in the install path at
  /// all, and the file is what the next connect's gate reads back.
  Future<void> _writeLocalAdsmBuild() async {
    final dir = Directory(localFsPath('${localHostHome()}/.agentdock'));
    await dir.create(recursive: true);
    await File(
      '${dir.path}${Platform.pathSeparator}adsm.build',
    ).writeAsString(kAdsmPayloadDigest, flush: true);
  }

  /// The build recorded on This Mac/PC, or null when none/unreadable.
  Future<String?> _readLocalAdsmBuild() async {
    try {
      final file = File(
        localFsPath('${localHostHome()}/.agentdock/adsm.build'),
      );
      if (!await file.exists()) return null;
      final raw = (await file.readAsString()).trim();
      return raw.isEmpty ? null : raw.split('\n').first.trim();
    } catch (e) {
      SafeLog.d('could not read local adsm.build', e);
      return null;
    }
  }

  /// Install bundled ADSM onto This Mac/PC via local filesystem (no SSH).
  Future<_BundledAdsmPush> _pushBundledAdsmLocal({
    void Function(String status)? onProgress,
  }) async {
    onProgress?.call('Installing ADSM v$kRequiredAdsmVersion…');
    late final Map<String, Uint8List> payloads;
    try {
      payloads = await _loadBundledAdsmPayloads();
    } catch (e) {
      SafeLog.d('Bundled ADSM assets missing from this build', e);
      onProgress?.call('App ADSM assets missing — trying GitHub…');
      return _BundledAdsmPush.noAssets;
    }

    try {
      final home = localHostHome();
      final share = Directory(localFsPath('$home/.local/share/agentdock/host'));
      final binDir = Directory(localFsPath('$home/.local/bin'));
      await binDir.create(recursive: true);
      for (final entry in payloads.entries) {
        // Keys carry their package directory (`adsm/…`, `archon/…`).
        final file = File(
          '${share.path}${Platform.pathSeparator}'
          '${entry.key.replaceAll('/', Platform.pathSeparator)}',
        );
        await file.parent.create(recursive: true);
        await file.writeAsBytes(entry.value);
      }
      // The restart script below marks agentdock-adsm executable.
      await File(
        '${binDir.path}${Platform.pathSeparator}agentdock-adsm',
      ).writeAsString(_adsmWrapper);
      final archonBin = File('${binDir.path}${Platform.pathSeparator}archon');
      await archonBin.writeAsString(_archonWrapper);
      await _execLocal(
        'chmod +x ${shellQuote(archonBin.path)}',
        timeout: const Duration(seconds: 15),
      );
      await _writeLocalAdsmBuild();
      await _execLocal(
        _adsmRestartScript,
        timeout: const Duration(seconds: 45),
      );
      onProgress?.call('ADSM v$kRequiredAdsmVersion installed');
      return _BundledAdsmPush.ok;
    } catch (e) {
      SafeLog.d('Bundled ADSM local install failed', e);
      onProgress?.call('Bundled ADSM install failed');
      return _BundledAdsmPush.failed;
    }
  }

  /// Upload bundled ADSM. Prefer stdin/base64 (reliable over ProxyJump);
  /// SFTP is a fallback. GitHub is only used when assets are missing.
  Future<_BundledAdsmPush> _pushBundledAdsm(
    SSHClient client, {
    required String hostId,
    void Function(String status)? onProgress,
    String restartScript = _adsmRestartScript,
  }) async {
    onProgress?.call('Uploading ADSM v$kRequiredAdsmVersion from this app…');
    late final Map<String, Uint8List> payloads;
    try {
      payloads = await _loadBundledAdsmPayloads();
    } catch (e) {
      SafeLog.d('Bundled ADSM assets missing from this build', e);
      onProgress?.call('App ADSM assets missing — trying GitHub…');
      return _BundledAdsmPush.noAssets;
    }

    try {
      await _pushBundledAdsmViaStdin(
        client,
        hostId: hostId,
        payloads: payloads,
        restartScript: restartScript,
      );
      onProgress?.call('ADSM v$kRequiredAdsmVersion uploaded');
      return _BundledAdsmPush.ok;
    } catch (e) {
      SafeLog.d('ADSM stdin upload failed, trying SFTP', e);
      onProgress?.call('Retrying ADSM upload over SFTP…');
    }

    try {
      await _pushBundledAdsmViaSftp(
        client,
        hostId: hostId,
        payloads: payloads,
        restartScript: restartScript,
      );
      onProgress?.call('ADSM v$kRequiredAdsmVersion uploaded');
      return _BundledAdsmPush.ok;
    } catch (e) {
      SafeLog.d('Bundled ADSM upload failed', e);
      onProgress?.call('Bundled ADSM upload failed');
      return _BundledAdsmPush.failed;
    }
  }

  Future<void> _runScriptViaStdin(
    SSHClient client, {
    required String hostId,
    required String script,
    Duration timeout = const Duration(minutes: 2),
  }) async {
    final gate = _pool[hostId]?.gate;
    Future<void> body() async {
      final session = await client.execute('bash -s');
      try {
        session.stdin.add(utf8.encode(script));
        await session.stdin.close();
        final chunks = await Future.wait<Uint8List>([
          _readAll(session.stdout),
          _readAll(session.stderr),
        ]).timeout(timeout);
        await session.done.timeout(const Duration(seconds: 10));
        final code = session.exitCode;
        if (code == null) {
          throw Exception(
            'Remote script ended with no exit status (bash -s) — '
            'connection dropped',
          );
        }
        if (code != 0) {
          final err = utf8.decode(chunks[1]).trim();
          final out = utf8.decode(chunks[0]).trim();
          final detail = err.isNotEmpty ? err : out;
          throw Exception(
            detail.isEmpty ? 'Remote script failed (exit $code)' : detail,
          );
        }
      } on TimeoutException {
        try {
          session.close();
        } catch (_) {}
        throw TimeoutException('Remote script timed out after $timeout');
      }
    }

    return gate == null ? body() : gate.run(body);
  }

  Future<void> _pushBundledAdsmViaStdin(
    SSHClient client, {
    required String hostId,
    required Map<String, Uint8List> payloads,
    String restartScript = _adsmRestartScript,
  }) async {
    final buf = StringBuffer()
      ..writeln('set -euo pipefail')
      ..writeln('SHARE="\$HOME/.local/share/agentdock/host"')
      ..writeln('BIN="\$HOME/.local/bin"')
      ..writeln('mkdir -p "\$SHARE/adsm" "\$SHARE/archon" "\$BIN"');
    for (final entry in payloads.entries) {
      buf
        ..writeln('base64 -d > "\$SHARE/${entry.key}" <<\'ADSM_B64\'')
        ..writeln(base64Encode(entry.value))
        ..writeln('ADSM_B64');
    }
    buf
      ..writeln('cat > "\$BIN/agentdock-adsm" <<\'ADSM_WRAP\'')
      ..writeln(_adsmWrapper.trimRight())
      ..writeln('ADSM_WRAP')
      ..writeln('cat > "\$BIN/archon" <<\'ARCHON_WRAP\'')
      ..writeln(_archonWrapper.trimRight())
      ..writeln('ARCHON_WRAP')
      ..writeln('chmod +x "\$BIN/archon"')
      ..write(_recordBuildScript())
      ..writeln(restartScript);
    await _runScriptViaStdin(
      client,
      hostId: hostId,
      script: buf.toString(),
      timeout: const Duration(minutes: 3),
    );
  }

  Future<void> _pushBundledAdsmViaSftp(
    SSHClient client, {
    required String hostId,
    required Map<String, Uint8List> payloads,
    String restartScript = _adsmRestartScript,
  }) async {
    final homeOut = await _run(
      client,
      r'printf %s "$HOME"',
      hostId: hostId,
      timeout: const Duration(seconds: 8),
    );
    final home = homeOut.trim();
    if (home.isEmpty) {
      throw Exception('Could not resolve remote HOME');
    }

    final share = '$home/.local/share/agentdock/host';
    final binDir = '$home/.local/bin';
    await _run(
      client,
      'mkdir -p ${shellQuote('$share/adsm')} ${shellQuote('$share/archon')} '
      '${shellQuote(binDir)}',
      hostId: hostId,
      timeout: const Duration(seconds: 10),
    );

    // Through the gate like every other channel: an upload that raced six
    // agent commands used to be the channel the host refused.
    Future<void> upload() => withSftpSession(client.sftp, (sftp) async {
      for (final entry in payloads.entries) {
        final remote = '$share/${entry.key}';
        final remoteFile = await sftp.open(
          remote,
          mode:
              SftpFileOpenMode.create |
              SftpFileOpenMode.truncate |
              SftpFileOpenMode.write,
        );
        try {
          await remoteFile.writeBytes(entry.value);
        } finally {
          await remoteFile.close();
        }
      }

      for (final wrapper in {
        '$binDir/agentdock-adsm': _adsmWrapper,
        '$binDir/archon': _archonWrapper,
      }.entries) {
        final wrapperFile = await sftp.open(
          wrapper.key,
          mode:
              SftpFileOpenMode.create |
              SftpFileOpenMode.truncate |
              SftpFileOpenMode.write,
        );
        try {
          await wrapperFile.writeBytes(
            Uint8List.fromList(utf8.encode(wrapper.value)),
          );
        } finally {
          await wrapperFile.close();
        }
      }
    });

    final uploadGate = _pool[hostId]?.gate;
    await (uploadGate == null ? upload() : uploadGate.run(upload));
    // SFTP does not carry the execute bit.
    await _run(
      client,
      'chmod +x ${shellQuote('$binDir/archon')}',
      hostId: hostId,
      timeout: const Duration(seconds: 10),
    );

    await _run(
      client,
      '${_recordBuildScript()}$restartScript',
      hostId: hostId,
      timeout: const Duration(seconds: 45),
    );
  }

  /// Downloads and runs an AgentHorde `scripts/*.sh` installer on the host.
  ///
  /// Returns false when the download/run failed so callers can try a fallback.
  Future<bool> _runAgentDockInstallScriptOnHost(
    Host host, {
    required String scriptName,
    void Function(String status)? onProgress,
    Duration timeout = const Duration(minutes: 10),
  }) async {
    if (_preferLocalFs(host)) {
      final url = '$kAgentDockScriptsBase/$scriptName';
      onProgress?.call('Running $scriptName…');
      try {
        await exec(host, '''
set -e
export AGENTDOCK_SKIP_TMUX=1
export AGENTDOCK_SKIP_ADSM=1
export PATH="\$HOME/.local/bin:\$HOME/.npm-global/bin:/usr/local/bin:/opt/homebrew/bin:\$PATH"
[ -s "\$HOME/.nvm/nvm.sh" ] && . "\$HOME/.nvm/nvm.sh"
curl -fsSL ${shellQuote(url)} | bash
''', timeout: timeout);
        return true;
      } catch (e) {
        SafeLog.d('AgentHorde install script $scriptName failed (local)', e);
        onProgress?.call('Install script failed — trying fallback…');
        return false;
      }
    }
    final client = await connect(host).timeout(
      const Duration(seconds: 30),
      onTimeout: () => throw TimeoutException(
        'SSH connect timed out while running $scriptName',
      ),
    );
    return _runAgentDockInstallScript(
      client,
      hostId: host.id,
      scriptName: scriptName,
      onProgress: onProgress,
      timeout: timeout,
    );
  }

  /// Downloads and runs an AgentHorde `scripts/*.sh` installer on the host.
  ///
  /// Returns false when the download/run failed so callers can try a fallback.
  Future<bool> _runAgentDockInstallScript(
    SSHClient client, {
    required String hostId,
    required String scriptName,
    void Function(String status)? onProgress,
    Duration timeout = const Duration(minutes: 10),
  }) async {
    final url = '$kAgentDockScriptsBase/$scriptName';
    onProgress?.call('Running $scriptName on the remote…');
    try {
      await _runWithInstallProgress(
        client,
        '''
set -e
export AGENTDOCK_SKIP_TMUX=1
export AGENTDOCK_SKIP_ADSM=1
export PATH="\$HOME/.local/bin:\$HOME/.npm-global/bin:/usr/local/bin:/opt/homebrew/bin:\$PATH"
[ -s "\$HOME/.nvm/nvm.sh" ] && . "\$HOME/.nvm/nvm.sh"
curl -fsSL ${shellQuote(url)} | bash
''',
        hostId: hostId,
        timeout: timeout,
        onProgress: onProgress,
      );
      return true;
    } catch (e) {
      SafeLog.d('AgentHorde install script $scriptName failed', e);
      onProgress?.call('Install script failed — trying fallback…');
      return false;
    }
  }

  Future<String?> _resolveClaudeAcpPathOnHost(Host host) async {
    // Fast path: known install locations only — never source nvm (that hangs
    // on some hosts and left the UI stuck on "Checking Claude…").
    const script = r'''
set +e
export PATH="$HOME/.local/bin:$HOME/.npm-global/bin:/usr/local/bin:/opt/homebrew/bin:$PATH"
# claude-agent-acp before claude-code-acp, everywhere: the second name is
# also the deprecated @zed-industries adapter, whose frozen model list has
# no newer models. A host with both installed must not land on it.
for p in \
  "$HOME/.local/bin/claude-agent-acp" \
  "$HOME/.local/bin/claude-code-acp" \
  "$HOME/.npm-global/bin/claude-agent-acp" \
  "$HOME/.npm-global/bin/claude-code-acp" \
  /usr/local/bin/claude-agent-acp \
  /usr/local/bin/claude-code-acp; do
  if [ -x "$p" ]; then printf %s "$p"; exit 0; fi
done
for p in "$HOME"/.nvm/versions/node/*/bin/claude-agent-acp \
         "$HOME"/.nvm/versions/node/*/bin/claude-code-acp; do
  if [ -x "$p" ]; then printf %s "$p"; exit 0; fi
done
command -v claude-agent-acp 2>/dev/null && exit 0
command -v claude-code-acp 2>/dev/null && exit 0
exit 1
''';
    try {
      final out = await exec(
        host,
        'sh -c ${shellQuote(script)}',
        timeout: const Duration(seconds: 12),
      );
      final path = out.trim().split('\n').last.trim();
      return path.isEmpty ? null : path;
    } catch (e) {
      SafeLog.d('resolve Claude ACP path failed', e);
      final t = e.toString().toLowerCase();
      if (t.contains('timed out') ||
          t.contains('transport') ||
          t.contains('channel') ||
          t.contains('connection') ||
          t.contains('broken pipe') ||
          t.contains('socket') ||
          t.contains('gate timed out')) {
        rethrow;
      }
      return null;
    }
  }

  Future<String?> _resolveCodexAcpPathOnHost(Host host) async {
    // Known install locations only — never source nvm here (it can hang).
    const script = r'''
set +e
export PATH="$HOME/.local/bin:$HOME/.npm-global/bin:/usr/local/bin:/opt/homebrew/bin:$PATH"
for p in \
  "$HOME/.local/bin/codex-acp" \
  "$HOME/.npm-global/bin/codex-acp" \
  /usr/local/bin/codex-acp \
  /opt/homebrew/bin/codex-acp; do
  if [ -x "$p" ]; then printf %s "$p"; exit 0; fi
done
for p in "$HOME"/.nvm/versions/node/*/bin/codex-acp; do
  if [ -x "$p" ]; then printf %s "$p"; exit 0; fi
done
command -v codex-acp 2>/dev/null && exit 0
exit 1
''';
    try {
      final out = await exec(
        host,
        'sh -c ${shellQuote(script)}',
        timeout: const Duration(seconds: 12),
      );
      final path = out.trim().split('\n').last.trim();
      return path.isEmpty ? null : path;
    } catch (e) {
      SafeLog.d('resolve Codex ACP path failed', e);
      final t = e.toString().toLowerCase();
      if (t.contains('timed out') ||
          t.contains('transport') ||
          t.contains('channel') ||
          t.contains('connection') ||
          t.contains('broken pipe') ||
          t.contains('socket') ||
          t.contains('gate timed out')) {
        rethrow;
      }
      return null;
    }
  }

  Future<String?> _resolveCursorCliPathOnHost(Host host) async {
    // Shell only — SFTP probes through ProxyJump often hang with no timeout
    // and left the UI stuck on "Checking Cursor CLI…".
    const script =
        r'export PATH="$HOME/.local/bin:$HOME/.cursor/bin:/usr/local/bin:$PATH"; '
        r'for p in "$HOME/.local/bin/cursor-agent" "$HOME/.local/bin/agent" '
        r'"$HOME/.cursor/bin/cursor-agent" "$HOME/.cursor/bin/agent" '
        r'/usr/local/bin/cursor-agent /usr/local/bin/agent; '
        r'do [ -x "$p" ] && printf %s "$p" && exit 0; done; '
        r'command -v cursor-agent 2>/dev/null && exit 0; '
        r'command -v agent 2>/dev/null && exit 0; '
        r'exit 1';
    try {
      final out = await exec(
        host,
        'sh -c ${shellQuote(script)}',
        timeout: const Duration(seconds: 15),
      );
      final path = out.trim().split('\n').last.trim();
      return path.isEmpty ? null : path;
    } catch (e) {
      SafeLog.d('resolve Cursor CLI path failed', e);
      final t = e.toString().toLowerCase();
      if (t.contains('timed out') ||
          t.contains('transport') ||
          t.contains('channel') ||
          t.contains('connection') ||
          t.contains('broken pipe') ||
          t.contains('socket') ||
          t.contains('gate timed out')) {
        rethrow;
      }
      // Clean "not found" (exit 1) — try install path.
      return null;
    }
  }

  Future<bool> remotePathExists(Host host, String path) async {
    final normalized = normalizeRemotePath(path.replaceAll(r'\', '/'));
    if (_preferLocalFs(host)) {
      try {
        return await Directory(localFsPath(normalized)).exists();
      } catch (e) {
        SafeLog.d('localPathExists failed', e);
        return false;
      }
    }
    try {
      final out = await exec(
        host,
        'test -d ${shellQuote(normalized)} && echo OK || true',
      );
      return out.trim() == 'OK';
    } catch (e) {
      SafeLog.d('remotePathExists failed', e);
      return false;
    }
  }

  /// Absolute home directory for the SSH user (no trailing slash, except `/`).
  ///
  /// For This Mac / This PC on desktop, uses local `$HOME` — no SSH
  /// (same idea as the local PTY terminal).
  Future<String> remoteHomeDirectory(Host host) async {
    if (_preferLocalFs(host)) {
      return normalizeRemotePath(localHostHome());
    }
    final out = await exec(host, 'printf %s "\$HOME"');
    final home = out.trim();
    if (home.isEmpty) return '/';
    return home.endsWith('/') && home != '/'
        ? home.substring(0, home.length - 1)
        : home;
  }

  /// Absolute path for one an agent wrote: `~` against the host's home,
  /// anything relative against [rootPath].
  ///
  /// Shared by the file-mention sheet and inline chat images so a path the
  /// agent printed cannot resolve one way when tapped and another when shown.
  Future<String> resolveAgentPath(
    Host host,
    String path, {
    required String rootPath,
  }) async {
    var out = path;
    if (out.startsWith('~')) {
      final home = await remoteHomeDirectory(host);
      out = out == '~'
          ? home
          : joinRemotePath(home, out.substring(out.startsWith('~/') ? 2 : 1));
    } else if (!remote_path.isAbsoluteRemotePath(out)) {
      out = joinRemotePath(rootPath, out);
    }
    return normalizeRemotePath(out);
  }

  /// Stat one remote path, or null when it does not exist.
  ///
  /// Used before offering to view or download a file the agent mentioned, so
  /// the sheet can show a size (and say "not found") without listing a whole
  /// directory.
  Future<RemoteFileEntry?> statRemoteFile(Host host, String path) async {
    final remote = normalizeRemotePath(path);
    final name = _localBasename(remote);
    if (_preferLocalFs(host)) {
      try {
        final fsPath = localFsPath(remote);
        final type = await FileSystemEntity.type(fsPath, followLinks: true);
        if (type == FileSystemEntityType.notFound) return null;
        final isDir = type == FileSystemEntityType.directory;
        final stat = await FileStat.stat(fsPath);
        return RemoteFileEntry(
          name: name,
          isDirectory: isDir,
          size: isDir ? null : stat.size,
          modifiedAt: stat.modified,
        );
      } catch (e) {
        SafeLog.d('local stat failed $remote', e);
        return null;
      }
    }
    try {
      final attrs = await _withSftp(host, (sftp) => sftp.stat(remote));
      return RemoteFileEntry(
        name: name,
        isDirectory: attrs.isDirectory,
        isSymlink: attrs.isSymbolicLink,
        size: attrs.isDirectory ? null : attrs.size,
        modifiedAt: attrs.modifyTime != null
            ? DateTime.fromMillisecondsSinceEpoch(attrs.modifyTime! * 1000)
            : null,
      );
    } catch (e) {
      SafeLog.d('stat failed $remote', e);
      return null;
    }
  }

  /// List directories (and symlink-to-dir) under [path] via SFTP.
  Future<RemoteListing> listRemoteDirectories(Host host, String path) async {
    final full = await listRemoteEntries(host, path);
    return RemoteListing(
      path: full.path,
      directories: full.entries
          .where((e) => e.isDirectory)
          .map((e) => RemoteDirEntry(name: e.name, isSymlink: e.isSymlink))
          .toList(),
    );
  }

  /// List files and directories under [path] via SFTP (or local FS on This Mac/PC).
  Future<RemoteFileListing> listRemoteEntries(Host host, String path) async {
    if (_preferLocalFs(host)) {
      return _listLocalEntries(path);
    }
    final normalized = normalizeRemotePath(path);
    final items = await _withSftp(host, (sftp) => sftp.listdir(normalized));
    final entries = <RemoteFileEntry>[];
    for (final item in items) {
      final name = item.filename;
      if (name == '.' || name == '..') continue;
      final attrs = item.attr;
      entries.add(
        RemoteFileEntry(
          name: name,
          isDirectory: attrs.isDirectory,
          isSymlink: attrs.isSymbolicLink,
          size: attrs.size,
          modifiedAt: attrs.modifyTime != null
              ? DateTime.fromMillisecondsSinceEpoch(attrs.modifyTime! * 1000)
              : null,
        ),
      );
    }
    _sortRemoteEntries(entries);
    return RemoteFileListing(path: normalized, entries: entries);
  }

  bool _preferLocalFs(Host host) => runsLocally(host);

  /// True for This Mac/PC on desktop: commands, files and ADSM go through a
  /// local shell / filesystem instead of SSH.
  bool runsLocally(Host host) =>
      isDesktopLocalHostPlatform && isLocalThisComputerHost(host);

  /// True for This Mac/PC: commands, files and ADSM run locally, never SSH.
  bool usesLocalShell(Host host) => _preferLocalFs(host);

  /// This PC on Windows: no tmux or bash scripts; see [WindowsLocalAgent].
  bool _isWindowsLocal(Host host) => Platform.isWindows && _preferLocalFs(host);

  /// What [isWindowsRemote] found, by host id.
  final Map<String, bool> _windowsRemote = {};

  /// A Windows PC reached over SSH — another device's view of a This PC
  /// install, often through a bastion. Its agents run under the same native
  /// ADSM as This PC on Windows, so tmux, the Unix socket, `pkill` and
  /// POSIX paths are all wrong for it too. Its sshd must use Git Bash as the
  /// default shell, which is what every remote script here assumes.
  Future<bool> isWindowsRemote(Host host) async {
    if (_preferLocalFs(host)) return false;
    final known = _windowsRemote[host.id];
    if (known != null) return known;
    try {
      final out = await exec(
        host,
        'uname -s',
        timeout: const Duration(seconds: 15),
      );
      return _windowsRemote[host.id] = isWindowsUname(out);
    } catch (e) {
      // Not cached: a dropped connection says nothing about the OS.
      SafeLog.d('uname probe failed on ${host.displayLabel}', e);
      return false;
    }
  }

  /// Whether `uname -s` came from Git Bash, MSYS2 or Cygwin on Windows.
  static bool isWindowsUname(String out) {
    final t = out.trim().toUpperCase();
    return t.startsWith('MINGW') ||
        t.startsWith('MSYS') ||
        t.startsWith('CYGWIN');
  }

  Future<RemoteFileListing> _listLocalEntries(String path) async {
    final normalized = normalizeRemotePath(path.replaceAll(r'\', '/'));
    final dir = Directory(localFsPath(normalized));
    if (!await dir.exists()) {
      throw FileSystemException('Directory not found', normalized);
    }
    final entries = <RemoteFileEntry>[];
    await for (final entity in dir.list(followLinks: false)) {
      // Directory.uri ends with `/`, so pathSegments.last is often "".
      final name = _localBasename(entity.path);
      if (name.isEmpty || name == '.' || name == '..') continue;
      final isLink = entity is Link;
      var isDirectory = entity is Directory;
      int? size;
      if (entity is File) {
        try {
          size = await entity.length();
        } catch (_) {}
      }
      DateTime? modifiedAt;
      try {
        modifiedAt = (await entity.stat()).modified;
        if (isLink) {
          try {
            final targetType = await FileSystemEntity.type(entity.path);
            isDirectory = targetType == FileSystemEntityType.directory;
          } catch (_) {}
        }
      } catch (_) {}
      entries.add(
        RemoteFileEntry(
          name: name,
          isDirectory: isDirectory,
          isSymlink: isLink,
          size: size,
          modifiedAt: modifiedAt,
        ),
      );
    }
    _sortRemoteEntries(entries);
    return RemoteFileListing(path: normalized, entries: entries);
  }

  void _sortRemoteEntries(List<RemoteFileEntry> entries) {
    entries.sort((a, b) {
      if (a.isDirectory != b.isDirectory) {
        return a.isDirectory ? -1 : 1;
      }
      return a.name.toLowerCase().compareTo(b.name.toLowerCase());
    });
  }

  static String _localBasename(String path) {
    final normalized = path.replaceAll(r'\', '/');
    final trimmed = normalized.endsWith('/') && normalized.length > 1
        ? normalized.substring(0, normalized.length - 1)
        : normalized;
    final i = trimmed.lastIndexOf('/');
    return i < 0 ? trimmed : trimmed.substring(i + 1);
  }

  /// Download a remote file to [localPath]. Returns bytes written.
  ///
  /// Uses a **dedicated** SSH connection (not the pooled ADSM/agent link) so
  /// agent traffic cannot starve SFTP. Multipart pipelining is used for large
  /// files; if progress stalls, the transfer is aborted and retried once with
  /// a single in-flight read (more reliable on some HPC SSHDs).
  ///
  /// Always re-stats the remote file for length — directory listing sizes can
  /// be wrong and previously caused truncated/corrupt archives.
  Future<int> downloadRemoteFile(
    Host host,
    String remotePath,
    String localPath, {
    void Function(int bytes, int? total)? onProgress,
    int? totalBytes,
    bool multipart = true,
    bool Function()? isCancelled,
  }) async {
    final remote = normalizeRemotePath(remotePath);
    if (_preferLocalFs(host)) {
      final src = File(localFsPath(remote));
      final len = await src.length();
      onProgress?.call(0, len);
      await src.copy(localPath);
      onProgress?.call(len, len);
      return len;
    }
    try {
      return await _downloadRemoteFileOnce(
        host,
        remote,
        localPath,
        onProgress: onProgress,
        totalBytes: totalBytes,
        multipart: multipart,
        isCancelled: isCancelled,
        maxPending: multipart ? 8 : 1,
      );
    } on _DownloadStalled catch (e) {
      SafeLog.d(
        'download stalled at ${e.bytesRead}B — retrying sequential '
        '$remote',
        e,
      );
      if (isCancelled?.call() == true) throw const _DownloadCancelled();
      onProgress?.call(0, e.total);
      return _downloadRemoteFileOnce(
        host,
        remote,
        localPath,
        onProgress: onProgress,
        totalBytes: e.total ?? totalBytes,
        multipart: false,
        isCancelled: isCancelled,
        maxPending: 1,
        chunkSize: 128 * 1024,
      );
    }
  }

  Future<int> _downloadRemoteFileOnce(
    Host host,
    String remote,
    String localPath, {
    void Function(int bytes, int? total)? onProgress,
    int? totalBytes,
    bool multipart = true,
    bool Function()? isCancelled,
    int maxPending = 8,
    int chunkSize = 64 * 1024,
  }) async {
    // Before anything is acquired, so a bad destination path cannot leak a
    // connection or a gate slot.
    final local = File(localPath);
    await local.parent.create(recursive: true);

    // Small transfers ride the pooled connection: an inline image on a jumped
    // host used to cost a fresh bastion login *each*. Big ones still get their
    // own, so a long transfer cannot starve the ADSM event channel.
    final pooled = totalBytes != null && totalBytes <= _pooledTransferLimit;
    final client = pooled ? await connect(host) : await connectExclusive(host);
    final gate = pooled ? _pool[host.id]?.gate : null;
    if (gate != null) await gate.acquire();

    var lastProgressAt = DateTime.now();
    var lastBytes = 0;
    var progressTotal = totalBytes;
    Timer? stallWatch;
    var stalled = false;
    SftpClient? session;

    // Never close a pooled client to abort a transfer: every other chat's next
    // command would fail with "transport is closed". Dropping the SFTP session
    // ends the transfer and leaves the transport alone.
    void abortTransfer() {
      if (pooled) {
        final s = session;
        if (s != null) unawaited(Future<void>.sync(s.close).catchError((_) {}));
        return;
      }
      try {
        client.close();
      } catch (_) {}
    }

    void armStallWatch() {
      stallWatch?.cancel();
      stallWatch = Timer.periodic(const Duration(seconds: 5), (_) {
        if (isCancelled?.call() == true) {
          abortTransfer();
          return;
        }
        final idle = DateTime.now().difference(lastProgressAt);
        // HPC links can pause between chunks; 45s with zero movement is stuck.
        if (idle >= const Duration(seconds: 45) && lastBytes > 0) {
          stalled = true;
          SafeLog.d(
            'SFTP download stall ${idle.inSeconds}s at $lastBytes '
            'of ${progressTotal ?? '?'} — aborting transfer',
          );
          abortTransfer();
        }
      });
    }

    try {
      final sftp = await client.sftp();
      session = sftp;
      final remoteFile = await sftp.open(remote, mode: SftpFileOpenMode.read);
      try {
        final attrs = await remoteFile.stat();
        final actualTotal = attrs.size ?? totalBytes;
        if (actualTotal == null || actualTotal < 0) {
          throw StateError('Cannot determine remote file size for $remote');
        }
        progressTotal = actualTotal;
        if (actualTotal == 0) {
          await local.writeAsBytes(const []);
          onProgress?.call(0, 0);
          return 0;
        }

        onProgress?.call(0, actualTotal);
        armStallWatch();

        final large = actualTotal >= (1 << 20); // 1 MiB
        final useMultipart = multipart && large;
        final pending = useMultipart ? maxPending : 1;

        final raf = await local.open(mode: FileMode.write);
        try {
          await raf.truncate(0);
          final written = await remoteFile.downloadToRandomAccess(
            raf,
            length: actualTotal,
            onProgress: (bytes) {
              if (isCancelled?.call() == true) {
                throw const _DownloadCancelled();
              }
              if (bytes > lastBytes) {
                lastBytes = bytes;
                lastProgressAt = DateTime.now();
              }
              onProgress?.call(bytes, actualTotal);
            },
            chunkSize: chunkSize,
            maxPendingRequests: pending,
          );
          await raf.flush();
          await raf.close();

          if (written != actualTotal) {
            try {
              await local.delete();
            } catch (_) {}
            throw StateError(
              'Download incomplete: got $written of $actualTotal bytes',
            );
          }

          final onDisk = await local.length();
          if (onDisk != actualTotal) {
            try {
              await local.delete();
            } catch (_) {}
            throw StateError(
              'Download size mismatch: file is $onDisk, expected $actualTotal',
            );
          }

          return written;
        } on _DownloadCancelled {
          try {
            await raf.close();
          } catch (_) {}
          try {
            if (await local.exists()) await local.delete();
          } catch (_) {}
          rethrow;
        } catch (e) {
          try {
            await raf.close();
          } catch (_) {}
          try {
            if (await local.exists()) await local.delete();
          } catch (_) {}
          if (stalled || _looksLikeSshDrop(e)) {
            throw _DownloadStalled(bytesRead: lastBytes, total: actualTotal);
          }
          rethrow;
        }
      } finally {
        try {
          await remoteFile.close();
        } catch (_) {}
      }
    } finally {
      stallWatch?.cancel();
      if (pooled) {
        try {
          await session?.close();
        } catch (e) {
          SafeLog.d('sftp download session close failed', e);
        }
        gate?.release();
      } else {
        try {
          client.close();
        } catch (_) {}
      }
    }
  }

  /// Transfers up to this size share the pooled connection; bigger ones get a
  /// dedicated link.
  static const int _pooledTransferLimit = 4 * 1024 * 1024;

  static bool _looksLikeSshDrop(Object e) {
    final s = e.toString().toLowerCase();
    return s.contains('closed') ||
        s.contains('socket') ||
        s.contains('connection') ||
        s.contains('broken pipe') ||
        (s.contains('sftp') && s.contains('error'));
  }

  /// Upload local bytes/file to [remotePath] (overwrites).
  Future<void> uploadRemoteFile(
    Host host,
    String localPath,
    String remotePath, {
    void Function(int bytes)? onProgress,
  }) async {
    final remote = normalizeRemotePath(remotePath);
    if (_preferLocalFs(host)) {
      final dest = localFsPath(remote);
      await File(localPath).copy(dest);
      onProgress?.call(await File(dest).length());
      return;
    }
    final client = await connect(host);
    final sftp = await client.sftp();
    try {
      final remoteFile = await sftp.open(
        remote,
        mode:
            SftpFileOpenMode.create |
            SftpFileOpenMode.truncate |
            SftpFileOpenMode.write,
      );
      try {
        // Stream from disk so large files never sit in memory whole.
        await remoteFile
            .write(
              File(localPath).openRead().cast<Uint8List>(),
              onProgress: onProgress,
            )
            .done;
      } finally {
        await remoteFile.close();
      }
    } finally {
      sftp.close();
    }
  }

  Future<void> mkdirRemote(Host host, String remotePath) async {
    final remote = normalizeRemotePath(remotePath);
    if (_preferLocalFs(host)) {
      await Directory(localFsPath(remote)).create(recursive: true);
      return;
    }
    await _withSftp(host, (sftp) => sftp.mkdir(remote));
  }

  Future<void> removeRemoteFile(Host host, String remotePath) async {
    final remote = normalizeRemotePath(remotePath);
    if (_preferLocalFs(host)) {
      final fsPath = localFsPath(remote);
      final type = await FileSystemEntity.type(fsPath);
      if (type == FileSystemEntityType.directory) {
        await Directory(fsPath).delete(recursive: false);
      } else {
        await File(fsPath).delete();
      }
      return;
    }
    await _withSftp(host, (sftp) => sftp.remove(remote));
  }

  /// True if [path] is [root] or a child of [root].
  static bool isUnderRoot(String root, String path) =>
      remote_path.isUnderRemoteRoot(root, path);

  static String normalizeRemotePath(String path) =>
      remote_path.normalizeRemotePath(path);

  static String joinRemotePath(String parent, String child) =>
      remote_path.joinRemotePath(parent, child);

  static String? parentRemotePath(String path) =>
      remote_path.parentRemotePath(path);

  /// `command -v` with an extended PATH (non-login; avoids hanging .bashrc).
  // ignore: unused_element
  Future<String?> _whichLogin(
    SSHClient client,
    String binary,
    String hostId,
  ) async {
    final name = binary.replaceAll("'", '');
    try {
      final out = await _run(
        client,
        "bash -c ${shellQuote('export PATH="\$HOME/.local/bin:\$PATH"; command -v $name')}",
        hostId: hostId,
        timeout: const Duration(seconds: 10),
      );
      final path = out.trim();
      return path.isEmpty ? null : path;
    } catch (_) {
      return null;
    }
  }

  static String shellQuote(String value) =>
      "'${value.replaceAll("'", "'\\''")}'";

  void dispose() {
    _healthTimer?.cancel();
    _healthTimer = null;
    closeAll();
  }
}

class RemoteDirEntry {
  const RemoteDirEntry({required this.name, this.isSymlink = false});

  final String name;
  final bool isSymlink;
}

class RemoteListing {
  const RemoteListing({required this.path, required this.directories});

  final String path;
  final List<RemoteDirEntry> directories;
}

class RemoteFileEntry {
  const RemoteFileEntry({
    required this.name,
    required this.isDirectory,
    this.isSymlink = false,
    this.size,
    this.modifiedAt,
  });

  final String name;
  final bool isDirectory;
  final bool isSymlink;
  final int? size;
  final DateTime? modifiedAt;

  String get sizeLabel {
    if (isDirectory || size == null) return '';
    final s = size!;
    if (s < 1024) return '$s B';
    if (s < 1024 * 1024) return '${(s / 1024).toStringAsFixed(1)} KB';
    if (s < 1024 * 1024 * 1024) {
      return '${(s / (1024 * 1024)).toStringAsFixed(1)} MB';
    }
    return '${(s / (1024 * 1024 * 1024)).toStringAsFixed(1)} GB';
  }
}

class RemoteFileListing {
  const RemoteFileListing({required this.path, required this.entries});

  final String path;
  final List<RemoteFileEntry> entries;
}

class _DownloadCancelled implements Exception {
  const _DownloadCancelled();

  @override
  String toString() => 'Download cancelled';
}

class _DownloadStalled implements Exception {
  const _DownloadStalled({required this.bytesRead, this.total});

  final int bytesRead;
  final int? total;

  @override
  String toString() =>
      'Download stalled after $bytesRead bytes'
      '${total != null ? ' of $total' : ''}';
}
