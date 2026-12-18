"""One account, one daemon.

The restart scripts killed the old daemon with `pkill -f '[p]ython…'`, which
never matched Homebrew's `Python` on macOS. Every upgrade left the previous
daemon running: one laptop had 21, the oldest 106 days. Each adopted every
session directory and ran its own idle reaper, so a fresh daemon with no
subscribers killed a live, watched worker 15 minutes after it started.
"""

from __future__ import annotations

import os
import signal
import time
import unittest
from pathlib import Path
from unittest import mock

from adsm import daemon, paths, process_hygiene


class ReapStrayDaemonsTest(unittest.TestCase):
    def test_everything_but_the_keeper_gets_sigterm(self) -> None:
        sent: list[tuple[int, int]] = []
        reaped = process_hygiene.reap_stray_daemons(
            4016,
            pids=[4016, 723, 43142],
            kill=lambda p, sig: sent.append((p, sig)),
            sleep=lambda _s: None,
            alive=lambda _p: False,
        )
        self.assertEqual(sorted(reaped), [723, 43142])
        self.assertEqual(
            sorted(sent), [(723, signal.SIGTERM), (43142, signal.SIGTERM)]
        )

    def test_the_sweeping_process_never_targets_itself(self) -> None:
        sent: list[tuple[int, int]] = []
        reaped = process_hygiene.reap_stray_daemons(
            1,
            pids=[1, os.getpid()],
            kill=lambda p, sig: sent.append((p, sig)),
            sleep=lambda _s: None,
            alive=lambda _p: False,
        )
        self.assertEqual(reaped, [])
        self.assertEqual(sent, [])

    def test_a_survivor_is_killed_after_the_grace_period(self) -> None:
        sent: list[tuple[int, int]] = []
        reaped = process_hygiene.reap_stray_daemons(
            1,
            pids=[1, 99],
            kill=lambda p, sig: sent.append((p, sig)),
            sleep=lambda _s: None,
            alive=lambda _p: True,
            grace=0.0,
        )
        self.assertEqual(reaped, [99])
        self.assertEqual(sent, [(99, signal.SIGTERM), (99, signal.SIGKILL)])

    def test_nothing_to_do_is_a_cheap_no_op(self) -> None:
        reaped = process_hygiene.reap_stray_daemons(
            1,
            pids=[1],
            kill=lambda p, sig: self.fail("must not signal"),
            sleep=lambda _s: self.fail("must not wait"),
        )
        self.assertEqual(reaped, [])

    def test_the_listing_matches_the_module_not_the_interpreter(self) -> None:
        # Capital-P `Python` (Homebrew framework build) is exactly the case
        # the old pattern missed.
        ps = (
            "  723 /opt/homebrew/.../Python -m adsm serve\n"
            " 4016 /opt/homebrew/.../Python -m adsm serve\n"
            " 5555 python3.10 -m adsm client\n"
            " 6666 /usr/bin/python3 -m adsm serve\n"
            " 7777 grep -m adsm serve\n"
        )
        fake = mock.Mock(stdout=ps)
        with mock.patch.object(
            process_hygiene.subprocess, "run", return_value=fake
        ), mock.patch.object(process_hygiene.os, "name", "posix"):
            pids = process_hygiene.list_adsm_daemon_pids()
        self.assertEqual(pids, [723, 4016, 6666])

    def test_a_shell_that_only_mentions_the_daemon_is_not_one(self) -> None:
        # The first live sweep killed the very shell that had installed the
        # daemon: its command line held a `pkill -f '… -m adsm serve'`.
        is_daemon = process_hygiene.is_adsm_daemon_cmdline
        self.assertFalse(
            is_daemon("bash -c pkill -f '[Pp]ython[0-9.]* -m adsm serve'; sleep 1")
        )
        self.assertFalse(is_daemon("grep -m adsm serve"))
        self.assertFalse(is_daemon("python3 -m adsm client"))
        self.assertFalse(is_daemon("python3 -m adsm ensure-running"))
        self.assertTrue(is_daemon("/usr/bin/python3.12 -m adsm serve"))
        self.assertTrue(is_daemon("C:\\Python312\\python.exe -m adsm serve"))
        self.assertTrue(is_daemon("/opt/homebrew/.../Python -m adsm serve"))


class WindowsSweepTest(unittest.TestCase):
    """Windows had no sweep at all, so a PC grew one daemon per restart.

    `tasklist` cannot show a command line, so the listing comes from `wmic`
    (PowerShell's CIM where wmic has been removed). The sample below is what
    that command actually prints: a blank first line, a repeated header, and
    quoted interpreter paths.
    """

    WMIC_CSV = (
        "\r\n"
        "Node,CommandLine,Name,ProcessId\r\n"
        'DESKTOP-AH,"C:\\Program Files\\Python312\\python.exe" -m adsm serve,'
        "python.exe,4312\r\n"
        'DESKTOP-AH,"C:\\Program Files\\Python312\\pythonw.exe" -m adsm serve,'
        "pythonw.exe,991\r\n"
        "DESKTOP-AH,C:\\Python312\\python.exe -m adsm client,python.exe,7788\r\n"
        'DESKTOP-AH,"C:\\Windows\\system32\\cmd.exe" /c python -m adsm serve,'
        "cmd.exe,2211\r\n"
        "DESKTOP-AH,,System Idle Process,0\r\n"
    )

    def test_the_cmdline_parser_reads_a_captured_wmic_table(self) -> None:
        rows = process_hygiene.parse_windows_process_table(self.WMIC_CSV)
        self.assertEqual([4312, 991, 7788, 2211, 0], [pid for pid, _n, _c in rows])
        self.assertEqual("python.exe", rows[0][1])
        self.assertIn("-m adsm serve", rows[0][2])

    def test_only_the_daemons_in_that_table_are_strays(self) -> None:
        with mock.patch.object(process_hygiene.os, "name", "nt"), mock.patch.object(
            process_hygiene,
            "_windows_process_table",
            return_value=process_hygiene.parse_windows_process_table(self.WMIC_CSV),
        ):
            self.assertEqual([4312, 991], process_hygiene.list_adsm_daemon_pids())

    def test_the_image_name_settles_what_the_lost_quotes_cannot(self) -> None:
        is_daemon = process_hygiene.is_adsm_daemon_process
        # CSV drops the quotes, so this path reads as two tokens.
        self.assertTrue(
            is_daemon(
                "python.exe",
                "C:\\Program Files\\Python312\\python.exe -m adsm serve",
            )
        )
        # And a shell that merely launches one is still not a daemon.
        self.assertFalse(
            is_daemon("cmd.exe", "C:\\Windows\\cmd.exe /c python -m adsm serve")
        )
        self.assertFalse(is_daemon("python.exe", "python.exe -m adsm client"))

    def test_windows_kills_hard_because_there_is_no_sigterm(self) -> None:
        sent: list[tuple[int, int]] = []
        with mock.patch.object(process_hygiene.os, "name", "nt"):
            reaped = process_hygiene.reap_stray_daemons(
                4016,
                pids=[4016, 4312],
                kill=lambda p, sig: sent.append((p, sig)),
                sleep=lambda _s: None,
                alive=lambda _p: False,
            )
        self.assertEqual([4312], reaped)
        self.assertEqual([(4312, signal.SIGTERM)], sent)


class PidFileOwnershipTest(unittest.TestCase):
    def test_owner_is_whoever_the_pid_file_names(self) -> None:
        paths.ensure_layout()
        pid = paths.pid_path()
        pid.write_text(str(os.getpid()), encoding="utf-8")
        self.assertTrue(daemon.owns_pid_file())
        pid.write_text("1", encoding="utf-8")
        self.assertFalse(daemon.owns_pid_file())

    def test_no_pid_file_means_not_the_owner(self) -> None:
        paths.ensure_layout()
        Path(paths.pid_path()).unlink(missing_ok=True)
        self.assertFalse(daemon.owns_pid_file())


class AdoptedClockTest(unittest.TestCase):
    def test_journal_age_comes_from_its_mtime(self) -> None:
        paths.ensure_layout()
        journal = paths.sessions_dir() / "chat" / "out.jsonl"
        journal.parent.mkdir(parents=True)
        journal.write_text("{}\n", encoding="utf-8")
        old = time.time() - 900
        os.utime(journal, (old, old))
        age = daemon.journal_age_seconds(journal)
        self.assertGreaterEqual(age, 899)
        self.assertLess(age, 960)

    def test_a_missing_journal_is_not_old(self) -> None:
        self.assertEqual(0.0, daemon.journal_age_seconds(Path("/nope/out.jsonl")))


class SweepGuardTest(unittest.IsolatedAsyncioTestCase):
    def setUp(self) -> None:
        self.d = daemon.Daemon.__new__(daemon.Daemon)
        # "Long enough ago to be due". `time.monotonic()` is time since boot,
        # so a literal 0.0 here read as "swept moments ago" on a freshly
        # booted CI runner (monotonic() was about 40) and the sweep skipped.
        self.d._last_stray_sweep = time.monotonic() - 3600.0
        # Counted for `daemon.status`, so the app can see a host that keeps
        # growing siblings without reading the log.
        self.d._stray_reaps = 0
        paths.ensure_layout()

    async def test_a_daemon_that_lost_the_pid_file_does_not_sweep(self) -> None:
        paths.pid_path().write_text("1", encoding="utf-8")
        with mock.patch.object(
            process_hygiene, "reap_stray_daemons"
        ) as reap:
            self.assertEqual([], await self.d._reap_strays(force=True))
        reap.assert_not_called()

    async def test_the_owner_sweeps_and_keeps_itself(self) -> None:
        paths.pid_path().write_text(str(os.getpid()), encoding="utf-8")
        with mock.patch.object(
            process_hygiene, "reap_stray_daemons", return_value=[7]
        ) as reap:
            self.assertEqual([7], await self.d._reap_strays(force=True))
        reap.assert_called_once_with(os.getpid())

    async def test_connect_storms_cost_one_sweep_per_minute(self) -> None:
        paths.pid_path().write_text(str(os.getpid()), encoding="utf-8")
        with mock.patch.object(
            process_hygiene, "reap_stray_daemons", return_value=[]
        ) as reap:
            await self.d._reap_strays()
            await self.d._reap_strays()
            await self.d._reap_strays()
        self.assertEqual(1, reap.call_count)


if __name__ == "__main__":
    unittest.main()
