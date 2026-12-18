"""An idle agent is the user's to stop, not the host's.

The idle reaper used to kill a worker after 15 minutes without a prompt or a
tool call (two hours if a device was watching). That is also what an agent
looks like while it waits on a long job or runs subagents in the background,
and it is exactly how a review fleet of nine agents died mid-task on
2026-12-18. The host now posts a notice into the chat and leaves the agent
alone.
"""

from __future__ import annotations

import asyncio
import time
import unittest
from unittest import mock

from adsm import daemon, paths, protocol, transcript
from adsm.worker import Worker


async def _set_status(_cid: str, _st: str, _err: str | None) -> None:
    return None


class _Recorder:
    def __init__(self) -> None:
        self.events: list[dict] = []

    async def __call__(self, payload: dict) -> int:
        self.events.append(payload)
        return len(self.events)


class WorkerIdleNoticeTest(unittest.TestCase):
    def setUp(self) -> None:
        paths.ensure_layout()
        self.emit = _Recorder()
        self.w = Worker("chat-idle", emit=self.emit, set_status=_set_status)

    def test_notice_lands_in_the_transcript_and_on_the_wire(self) -> None:
        posted = asyncio.run(self.w.warn_idle(900, watchers=0))
        self.assertTrue(posted)
        rows = transcript.list_messages("chat-idle")
        self.assertEqual(1, len(rows))
        self.assertEqual("system", rows[0]["role"])
        self.assertTrue(rows[0]["content"].startswith(protocol.NOTICE_MARKER))
        self.assertIn("15 min", rows[0]["content"])
        notices = [e for e in self.emit.events if e.get("kind") == "notice"]
        self.assertEqual(1, len(notices))
        self.assertEqual(rows[0]["id"], notices[0]["messageId"])
        self.assertNotIn(protocol.NOTICE_MARKER, notices[0]["text"])

    def test_one_notice_per_quiet_spell(self) -> None:
        self.assertTrue(asyncio.run(self.w.warn_idle(900, watchers=0)))
        self.assertFalse(asyncio.run(self.w.warn_idle(960, watchers=0)))
        self.assertEqual(1, len(transcript.list_messages("chat-idle")))

    def test_real_activity_arms_the_next_notice(self) -> None:
        asyncio.run(self.w.warn_idle(900, watchers=0))
        self.w.touch_activity()
        self.assertTrue(asyncio.run(self.w.warn_idle(900, watchers=1)))
        self.assertEqual(2, len(transcript.list_messages("chat-idle")))

    def test_the_notice_does_not_count_as_activity(self) -> None:
        self.w.last_activity = time.monotonic() - 900
        self.w.last_event = time.monotonic() - 900
        asyncio.run(self.w.warn_idle(900, watchers=0))
        self.assertGreaterEqual(time.monotonic() - self.w.last_activity, 899)
        self.assertGreaterEqual(time.monotonic() - self.w.last_event, 899)
        self.assertTrue(self.w._idle_warned)

    def test_the_wording_says_who_is_watching(self) -> None:
        asyncio.run(self.w.warn_idle(7200, watchers=1))
        row = transcript.list_messages("chat-idle")[0]
        self.assertIn("a device is watching", row["content"])
        self.assertIn("120 min", row["content"])


class _FakeWorker:
    def __init__(self, status: str, idle: float) -> None:
        self.status = status
        self.last_activity = time.monotonic() - idle
        self.warned: list[tuple[float, int]] = []
        self.stopped = False

    async def warn_idle(self, idle_for: float, *, watchers: int) -> bool:
        self.warned.append((idle_for, watchers))
        return True

    async def stop(self, delete_files: bool = False) -> None:
        self.stopped = True


class ReaperWarnsInsteadOfStopping(unittest.IsolatedAsyncioTestCase):
    def setUp(self) -> None:
        paths.ensure_layout()
        self.d = daemon.Daemon.__new__(daemon.Daemon)
        self.d._subscribers = {}
        self.d._event_log = {}
        self.d.workers = {}

    async def _tick(self) -> None:
        # Process hygiene shells out to tmux for every worker; not under test.
        with mock.patch.object(
            daemon.process_hygiene, "reap_claude_children_for_tmux", return_value=0
        ):
            await self.d._run_maintenance()

    async def test_an_idle_unwatched_worker_is_warned_not_stopped(self) -> None:
        w = _FakeWorker(protocol.STATUS_IDLE, idle=daemon._IDLE_STOP_SECONDS + 5)
        self.d.workers["a"] = w
        await self._tick()
        self.assertFalse(w.stopped)
        self.assertEqual(1, len(w.warned))
        self.assertEqual(0, w.warned[0][1])

    async def test_a_watched_worker_waits_for_the_long_window(self) -> None:
        w = _FakeWorker(protocol.STATUS_IDLE, idle=daemon._IDLE_STOP_SECONDS + 5)
        self.d.workers["a"] = w
        self.d._subscribers["a"] = {object()}
        await self._tick()
        self.assertEqual([], w.warned)
        w.last_activity = time.monotonic() - daemon._IDLE_STOP_SECONDS_ATTACHED - 5
        await self._tick()
        self.assertEqual([(mock.ANY, 1)], w.warned)
        self.assertFalse(w.stopped)

    async def test_a_running_worker_is_left_alone(self) -> None:
        w = _FakeWorker(protocol.STATUS_RUNNING, idle=10_000)
        self.d.workers["a"] = w
        await self._tick()
        self.assertEqual([], w.warned)
        self.assertFalse(w.stopped)


if __name__ == "__main__":
    unittest.main()
