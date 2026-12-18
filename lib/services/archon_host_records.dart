import 'dart:convert';

import '../data/models/host.dart';
import '../data/secure/safe_log.dart';
import 'ssh_service.dart';

/// Runs [command] on [host] and returns its stdout — `SshService.exec`.
typedef HostRecordExec =
    Future<String> Function(
      Host host,
      String command, {
      Duration timeout,
      List<int>? input,
    });

/// Reads the agent records ADSM keeps on a host, as raw JSON.
///
/// Two things the relay must not guess at live only in these files:
///
/// - **the permission the user set.** It is kept per session in the app and
///   written down nowhere else, so the record is the only durable answer to
///   "may Archon drive this agent". Reading it is what lets a relayed prompt
///   be refused instead of widening the agent to Allow all on the way past.
/// - **what `archon done` wrote.** Archon closes a goal out by switching the
///   toggle off and leaving a note on the record; the app's own table is what
///   the Archon tab shows, so without reading these the agent reads as still
///   managed and Archon is told it has work it already finished.
///
/// Deliberately raw maps rather than `AgentDockRecord`: the fields that matter
/// here are exactly the ones a typed record drops, and a parse that keeps only
/// what it already knew about is the reason this was invisible.
Future<Map<String, Map<String, dynamic>>> readArchonHostRecords(
  HostRecordExec exec,
  Host host, {
  Duration timeout = const Duration(seconds: 8),
}) async {
  const marker = '--8<--agentdock-record--8<--';
  // One round trip, and `$HOME` is expanded by the host's own shell rather
  // than resolved in a second call. Nothing is created: a host Archon has
  // never touched answers empty instead of gaining a directory.
  final script =
      'for f in "\$HOME"/.agentdock/agents/*.json; do '
      '[ -f "\$f" ] || continue; '
      'echo ${SshService.shellQuote(marker)}; '
      'cat "\$f"; '
      'done';
  final raw = await exec(
    host,
    'sh -c ${SshService.shellQuote(script)}',
    timeout: timeout,
  );

  final out = <String, Map<String, dynamic>>{};
  for (final chunk in raw.split(marker)) {
    final trimmed = chunk.trim();
    if (trimmed.isEmpty) continue;
    try {
      final decoded = jsonDecode(trimmed);
      if (decoded is! Map) continue;
      final record = Map<String, dynamic>.from(decoded);
      final id = record['id']?.toString() ?? '';
      if (id.isNotEmpty) out[id] = record;
    } catch (e) {
      // One unreadable record must not cost the permission of every other
      // agent on the host — a missing record reads as Ask, not as Allow all.
      SafeLog.d('archon host record parse failed', e);
    }
  }
  return out;
}
