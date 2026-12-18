import 'dart:convert';

import '../data/models/host.dart';
import 'archon_host_records.dart' show HostRecordExec;
import 'ssh_service.dart';

/// Everything Archon keeps on a host, as one gzipped tar.
///
/// `~/.agentdock/archon` is deliberately one folder so that moving Archon is a
/// folder move — but nothing moved it. Archon's timers, its memory and its
/// action log stayed on the host it used to run on, and the settings screen
/// told the user their move brought "the conversation and its memory with it".
/// Only the conversation did, because the transcript is the app's.
///
/// The workspace is left behind on purpose: it is Archon's scratch directory,
/// recreated by placement, and copying it would make moving hosts proportional
/// to whatever happens to be sitting in it.
const _archonFolder = r'"$HOME"/.agentdock/archon';

/// Base64 rather than raw bytes: `exec` decodes stdout as UTF-8, which a tar
/// does not survive. Only this direction needs it — the write goes through
/// stdin, which is bytes.
const _pack =
    'd=$_archonFolder; '
    '[ -d "\$d" ] || exit 0; '
    'tar -czf - -C "\$HOME"/.agentdock '
    '--exclude archon/workspace archon | base64';

/// The database is removed before extracting rather than written over: a
/// stale write-ahead log left beside a replaced database is how a copy
/// becomes a corrupt copy.
const _unpack =
    'd="\$HOME"/.agentdock; '
    'mkdir -p "\$d"/archon; '
    'rm -f "\$d"/archon/archon.db "\$d"/archon/archon.db-wal '
    '"\$d"/archon/archon.db-shm; '
    'tar -xzf - -C "\$d"';

/// Refuse rather than push a surprise down a phone connection. Archon's own
/// state is a small database and some text; anything this size means the
/// exclusion did not take.
const _maxPackedBytes = 64 * 1024 * 1024;

/// Carry Archon's folder from [from] to [to].
///
/// A host that has never run Archon has nothing to carry and is not an error:
/// placement on a fresh host is the normal first move.
Future<void> moveArchonState(
  HostRecordExec exec,
  Host from,
  Host to, {
  Duration timeout = const Duration(seconds: 120),
}) async {
  if (from.id == to.id) return;
  final packed = await exec(
    from,
    'sh -c ${SshService.shellQuote(_pack)}',
    timeout: timeout,
  );
  final encoded = packed.replaceAll(RegExp(r'\s'), '');
  if (encoded.isEmpty) return;
  if (encoded.length > _maxPackedBytes) {
    throw StateError(
      'Archon\'s folder on ${from.displayLabel} is too large to move '
      '(${encoded.length ~/ (1024 * 1024)} MB).',
    );
  }
  await exec(
    to,
    'sh -c ${SshService.shellQuote(_unpack)}',
    input: base64Decode(encoded),
    timeout: timeout,
  );
}
