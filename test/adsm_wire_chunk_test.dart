import 'package:agenthorde/services/adsm_version.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('adsm version helpers', () {
    test('compare and meets', () {
      expect(compareAdsmVersions(null, '0.4.2'), lessThan(0));
      expect(compareAdsmVersions('0.4.1', '0.4.2'), lessThan(0));
      expect(compareAdsmVersions('0.4.2', '0.4.2'), 0);
      expect(compareAdsmVersions('0.5.0', '0.4.2'), greaterThan(0));
      expect(adsmVersionMeets('0.4.1', kRequiredAdsmVersion), isFalse);
      expect(adsmVersionMeets('0.4.2', kRequiredAdsmVersion), isFalse);
      expect(adsmVersionMeets('0.4.14', kRequiredAdsmVersion), isFalse);
      expect(adsmVersionMeets('0.4.15', kRequiredAdsmVersion), isFalse);
      expect(adsmVersionMeets('0.4.18', kRequiredAdsmVersion), isFalse);
      expect(adsmVersionMeets('0.4.20', kRequiredAdsmVersion), isFalse);
      expect(adsmVersionMeets('0.4.19', kRequiredAdsmVersion), isFalse);
      expect(adsmVersionMeets('0.5.0', kRequiredAdsmVersion), isFalse);
      expect(adsmVersionMeets('0.6.0', kRequiredAdsmVersion), isFalse);
      // 0.7.1 carries the transcript.pull pivot fix, so 0.7.0 is stale.
      expect(adsmVersionMeets('0.7.0', kRequiredAdsmVersion), isFalse);
      // 0.7.2 exits when its server fails to start, so 0.7.1 is stale.
      expect(adsmVersionMeets('0.7.1', kRequiredAdsmVersion), isFalse);
      // 0.7.3 is the first daemon that answers `archon.relay`. 0.7.2 shipped
      // on main without it, so a host reporting 0.7.2 must read as stale —
      // treating it as current is what left Archon with no route.
      expect(adsmVersionMeets('0.7.2', kRequiredAdsmVersion), isFalse);
      // 0.7.4 renames the product in the daemon's own user-visible messages,
      // which only reach a host when the version says the host is behind.
      expect(adsmVersionMeets('0.7.3', kRequiredAdsmVersion), isFalse);
      // 0.7.5 replays the user's own turns into a restored session and stops
      // re-imports duplicating the transcript. A host left on 0.7.4 keeps
      // answering its own old output instead of the message just sent.
      expect(adsmVersionMeets('0.7.4', kRequiredAdsmVersion), isFalse);
      // 0.7.6 adds `archon remote read`. The command lives in the archon
      // package on the host, which rides the same version-gated upload, so a
      // host left on 0.7.5 has no way to read a remote agent before driving
      // it — which is the whole point of the command.
      expect(adsmVersionMeets('0.7.5', kRequiredAdsmVersion), isFalse);
      // 0.7.7 makes `archon goals` look past this host. The command and the
      // skill that explains it both live in the archon package, so a host
      // left on 0.7.6 keeps reporting no managed agents however many the
      // user has switched on in the app.
      expect(adsmVersionMeets('0.7.6', kRequiredAdsmVersion), isFalse);
      // 0.7.8 lets Archon connect, reconnect and stop a host's daemon. The
      // subcommands live in the archon package on the host, so a host left on
      // 0.7.7 still has to wait for the user to come and press Connect.
      expect(adsmVersionMeets('0.7.7', kRequiredAdsmVersion), isFalse);
      // 0.7.9 stops `agents.ensure` rewriting an agent's provider and
      // working directory when the caller did not name them. A host left on
      // 0.7.8 can still relaunch a Claude agent as Cursor in no directory,
      // which is a chat that cannot answer at all.
      expect(adsmVersionMeets('0.7.8', kRequiredAdsmVersion), isFalse);
      // 0.7.10 restores an agent's `binary` and falls back to `repo_path`
      // for its `cwd`, so a worker the idle reaper stopped can revive. A host
      // left on 0.7.9 answers every prompt to such a chat with "FIFO not
      // attached", which the user sees as the chat disconnecting.
      expect(adsmVersionMeets('0.7.9', kRequiredAdsmVersion), isFalse);
      // 0.7.11 timestamps the daemon log. Without it "View logs" can say
      // what stopped an agent but never when, which is most of the question.
      expect(adsmVersionMeets('0.7.10', kRequiredAdsmVersion), isFalse);
      // 0.7.12 leaves a chat alone while a device is watching it, instead
      // of reaping everything at a flat 15 minutes.
      expect(adsmVersionMeets('0.7.11', kRequiredAdsmVersion), isFalse);
      // 0.7.13 refuses a prompt whose message id it has already run, so a
      // reconnect stops re-asking the agent the last question.
      expect(adsmVersionMeets('0.7.12', kRequiredAdsmVersion), isFalse);
      // 0.7.14 reports how long an agent has been silent, so a `running`
      // that outlived its work is shown idle instead of spinning forever.
      expect(adsmVersionMeets('0.7.13', kRequiredAdsmVersion), isFalse);
      // 0.7.15 reopens the agent session when the adapter says it has
      // forgotten the resume id, instead of failing every prompt in the chat.
      expect(adsmVersionMeets('0.7.14', kRequiredAdsmVersion), isFalse);
      // 0.7.16 stops every other `adsm serve` on the account when a device
      // connects, so a leftover daemon cannot reap the workers the live one
      // is serving.
      expect(adsmVersionMeets('0.7.15', kRequiredAdsmVersion), isFalse);
      // 0.7.17 has the idle reaper warn in the chat instead of stopping the
      // agent. 0.7.16 was already on hosts, so it must read as stale.
      expect(adsmVersionMeets('0.7.16', kRequiredAdsmVersion), isFalse);
      // 0.7.18 answers transcript.index / transcript.fetch, which the
      // reconnect gap-fill needs. 0.7.17 cannot, so it must read as stale.
      expect(adsmVersionMeets('0.7.17', kRequiredAdsmVersion), isFalse);
      // 0.7.19 keeps the ACP session id across a cancel so the next prompt
      // resumes instead of opening a blank session. 0.7.18 was already on
      // hosts, so it must read as stale.
      expect(adsmVersionMeets('0.7.18', kRequiredAdsmVersion), isFalse);
      // 0.7.20 is the 2026-12-18 review: non-blocking fan-out, the host tick,
      // activity-based turn waits, single-writer transcripts, the content
      // digest. Deployment now rides the digest, so this bump is the
      // changelog entry rather than the mechanism — but 0.7.19 was on hosts,
      // so it must still read as stale.
      expect(adsmVersionMeets('0.7.19', kRequiredAdsmVersion), isFalse);
      expect(adsmVersionMeets('0.7.20', kRequiredAdsmVersion), isTrue);
    });

    test('wire chunks gate at 0.4.2', () {
      expect(adsmSupportsWireChunks(null), isFalse);
      expect(adsmSupportsWireChunks('0.4.1'), isFalse);
      expect(adsmSupportsWireChunks('0.4.2'), isTrue);
      expect(adsmSupportsWireChunks('1.0.0'), isTrue);
    });

    test('required version matches protocol bump', () {
      expect(kRequiredAdsmVersion, '0.7.20');
    });
  });
}
