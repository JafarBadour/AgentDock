"""Tests for Claude child reaping / journal trim helpers."""

from __future__ import annotations

import sys
import unittest
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest import mock

from adsm import process_hygiene


class ProcessHygieneTest(unittest.TestCase):
    def test_trim_journal_keeps_tail(self) -> None:
        with TemporaryDirectory() as tmp:
            path = Path(tmp) / "out.jsonl"
            pad = "x" * 80
            lines = [f'{{"i":{i},"pad":"{pad}"}}\n' for i in range(200)]
            path.write_text("".join(lines), encoding="utf-8")
            self.assertGreater(path.stat().st_size, 5_000)
            changed = process_hygiene.trim_journal_file(
                path, max_bytes=5_000, keep_bytes=2_000
            )
            self.assertTrue(changed)
            self.assertLessEqual(path.stat().st_size, 2_500)
            # Surviving content should still be JSON lines.
            for line in path.read_text(encoding="utf-8").splitlines():
                self.assertTrue(line.startswith("{"))

    def test_is_claude_sdk_detects_sdk_binary(self) -> None:
        cmd = (
            "/home/u/.nvm/.../claude-agent-sdk-linux-x64/claude "
            "--output-format stream-json"
        )
        self.assertTrue(process_hygiene._is_claude_sdk(cmd))
        self.assertFalse(process_hygiene._is_claude_sdk("python3 -m adsm serve"))

    @unittest.skipIf(sys.platform == "win32", "reaper is POSIX-only")
    def test_reap_keeps_newest(self) -> None:
        # Fake three children; reap should kill the two older.
        with mock.patch.object(
            process_hygiene,
            "list_claude_sdk_pids",
            return_value=[(11, 1.0), (22, 2.0), (33, 3.0)],
        ), mock.patch.object(
            process_hygiene.os, "kill"
        ) as kill, mock.patch.object(
            process_hygiene.time, "sleep"
        ):
            # First pass SIGTERM; second pass SIGKILL checks use kill(pid,0)
            def _kill(pid: int, sig: int) -> None:
                if sig == 0 and pid in (11, 22):
                    return  # still alive → will SIGKILL
                if sig == 0 and pid == 33:
                    raise ProcessLookupError()

            kill.side_effect = _kill
            n = process_hygiene.reap_extra_claude_children(100)
            self.assertEqual(n, 2)
            term_pids = [
                c.args[0]
                for c in kill.call_args_list
                if c.args[1] == process_hygiene.signal.SIGTERM
            ]
            self.assertEqual(sorted(term_pids), [11, 22])


class PsFallbackTest(unittest.TestCase):
    """Darwin and the BSDs have no /proc.

    Every reader in this module parsed `/proc/<pid>/…`, so on macOS the
    descendant walk returned an empty list and the reaper concluded there was
    never more than one child. One laptop was found with five ~250 MB `claude`
    orphans under a single live adapter, all of them invisible to the reaper.
    """

    PS_OUTPUT = (
        "  101     1    05:00 node /usr/bin/claude-agent-acp\n"
        "  102   101 01:20:00 /x/claude-agent-sdk-darwin-arm64/claude "
        "--output-format stream-json\n"
        "  103   101    30:00 /x/claude-agent-sdk-darwin-arm64/claude "
        "--output-format stream-json\n"
        "  104   101    00:10 sleep 2147483647\n"
        "  105   999  2-01:00 /x/claude-agent-sdk-darwin-arm64/claude "
        "--output-format stream-json\n"
    )

    def _snapshot(self):
        completed = mock.Mock(returncode=0, stdout=self.PS_OUTPUT)
        with mock.patch.object(
            process_hygiene.subprocess, "run", return_value=completed
        ):
            return process_hygiene._ps_snapshot()

    def test_etime_parses_every_ps_shape(self) -> None:
        self.assertEqual(30.0, process_hygiene._parse_etime("00:30"))
        self.assertEqual(90.0, process_hygiene._parse_etime("01:30"))
        self.assertEqual(3661.0, process_hygiene._parse_etime("01:01:01"))
        self.assertEqual(90000.0, process_hygiene._parse_etime("1-01:00:00"))
        self.assertEqual(0.0, process_hygiene._parse_etime("??"))

    def test_snapshot_reads_the_tree(self) -> None:
        table = self._snapshot()
        self.assertEqual(101, table[102][0])
        self.assertIn("claude-agent-sdk", table[102][2])

    def test_children_are_found_without_procfs(self) -> None:
        with mock.patch.object(
            process_hygiene, "_procfs_available", return_value=False
        ), mock.patch.object(
            process_hygiene, "_ps_snapshot", return_value=self._snapshot()
        ):
            rows = process_hygiene.list_claude_sdk_pids(101)

        # 104 is not an SDK child and 105 hangs off another parent entirely.
        self.assertEqual([102, 103], [pid for pid, _ in rows])
        # Oldest first, so [reap_extra_claude_children] keeps the newest: 103
        # has run for 30 minutes against 102's 80, so 103 started later.
        self.assertEqual(103, rows[-1][0])

    def test_procfs_hosts_keep_the_procfs_path(self) -> None:
        with mock.patch.object(
            process_hygiene, "_procfs_available", return_value=True
        ), mock.patch.object(
            process_hygiene, "_descendants", return_value=[7]
        ), mock.patch.object(
            process_hygiene, "_cmdline", return_value="/x/claude --stream-json"
        ), mock.patch.object(
            process_hygiene, "_start_time", return_value=5.0
        ), mock.patch.object(
            process_hygiene, "_ps_snapshot"
        ) as ps:
            rows = process_hygiene.list_claude_sdk_pids(1)
        self.assertEqual([(7, 5.0)], rows)
        ps.assert_not_called()


if __name__ == "__main__":
    unittest.main()
