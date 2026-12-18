"""Automations, which had no tests at all and did not work.

`prompt()` returns the moment the host accepts a message, so the scheduler
read an empty `last_turn_text`, fired its "are you done?" check into the
running turn, got "already running a turn" back and recorded a lastError on
every job it ever ran. `save_job` never computed a `nextRunAt`, and
`due_jobs` skips a job without one — so a schedule the app showed as enabled
was dormant on the host. Daily and weekly times were resolved in whatever
zone the host happened to be in.
"""

from __future__ import annotations

import asyncio
import unittest
from datetime import datetime, timedelta
from unittest import mock
from zoneinfo import ZoneInfo

from adsm import paths, scheduler


def _at(text: str) -> datetime:
    return datetime.fromisoformat(text)


class ComputeNextRunTest(unittest.TestCase):
    def test_daily_keeps_its_wall_clock_across_a_dst_change(self) -> None:
        job = {
            "kind": "daily",
            "hour": 9,
            "minute": 0,
            "timeZone": "Europe/Amsterdam",
        }
        # The Saturday before Europe's spring forward (2026-03-29 02:00).
        before = _at("2026-03-28T10:00:00+01:00")
        nxt = scheduler.compute_next_run(job, before)
        local = nxt.astimezone(ZoneInfo("Europe/Amsterdam"))
        self.assertEqual((2026, 3, 29, 9, 0), (
            local.year, local.month, local.day, local.hour, local.minute
        ))
        # Which is 07:00 UTC, not 08:00: the offset moved, the alarm did not.
        self.assertEqual("2026-03-29T07:00:00+00:00", nxt.isoformat())

        # And the day after the change it is still 09:00 local.
        after = scheduler.compute_next_run(job, nxt)
        self.assertEqual(
            9, after.astimezone(ZoneInfo("Europe/Amsterdam")).hour
        )

    def test_daily_falls_back_to_host_local_without_a_zone(self) -> None:
        job = {"kind": "daily", "hour": 9, "minute": 30}
        nxt = scheduler.compute_next_run(job, _at("2026-03-28T10:00:00+00:00"))
        local = nxt.astimezone()
        self.assertEqual((9, 30), (local.hour, local.minute))

    def test_an_unknown_zone_does_not_stop_the_schedule(self) -> None:
        job = {"kind": "daily", "hour": 9, "timeZone": "Mars/Olympus_Mons"}
        self.assertIsNone(scheduler.job_zone(job))
        self.assertIsNotNone(
            scheduler.compute_next_run(job, _at("2026-03-28T10:00:00+00:00"))
        )

    def test_weekly_picks_the_next_listed_weekday(self) -> None:
        job = {
            "kind": "weekly",
            "hour": 8,
            "minute": 15,
            "weekdays": [1, 4],  # Monday, Thursday
            "timeZone": "Europe/Amsterdam",
        }
        # A Tuesday.
        nxt = scheduler.compute_next_run(job, _at("2026-12-15T12:00:00+01:00"))
        local = nxt.astimezone(ZoneInfo("Europe/Amsterdam"))
        self.assertEqual(4, local.isoweekday())
        self.assertEqual((8, 15), (local.hour, local.minute))

    def test_weekly_wraps_to_next_week_when_today_is_already_past(self) -> None:
        job = {
            "kind": "weekly",
            "hour": 8,
            "weekdays": [2],
            "timeZone": "Europe/Amsterdam",
        }
        nxt = scheduler.compute_next_run(job, _at("2026-12-15T12:00:00+01:00"))
        local = nxt.astimezone(ZoneInfo("Europe/Amsterdam"))
        self.assertEqual(2, local.isoweekday())
        self.assertEqual(22, local.day)

    def test_interval_is_bounded(self) -> None:
        start = _at("2026-12-15T12:00:00+00:00")
        self.assertEqual(
            start + timedelta(minutes=45),
            scheduler.compute_next_run(
                {"kind": "interval", "intervalMinutes": 45}, start
            ),
        )
        # Absurd values are clamped, not trusted.
        self.assertEqual(
            start + timedelta(days=30),
            scheduler.compute_next_run(
                {"kind": "interval", "intervalMinutes": 10_000_000}, start
            ),
        )
        # Zero reads as "the app did not set one", not as "every instant".
        self.assertEqual(
            60,
            scheduler.normalize_job({"kind": "interval", "intervalMinutes": 0})[
                "intervalMinutes"
            ],
        )

    def test_a_one_off_has_no_next_run(self) -> None:
        self.assertIsNone(
            scheduler.compute_next_run({"kind": "once"}, scheduler._now())
        )


class SaveJobTest(unittest.TestCase):
    def test_saving_computes_the_first_run(self) -> None:
        saved = scheduler.save_job(
            {
                "id": "job-1",
                "kind": "daily",
                "hour": 7,
                "timeZone": "Europe/Amsterdam",
                "chatId": "c1",
                "prompt": "status",
            }
        )
        self.assertIsNotNone(saved["nextRunAt"])
        local = scheduler._parse_dt(saved["nextRunAt"]).astimezone(
            ZoneInfo("Europe/Amsterdam")
        )
        self.assertEqual(7, local.hour)

    def test_an_unknown_kind_is_refused_rather_than_stored_dormant(self) -> None:
        with self.assertRaises(ValueError):
            scheduler.save_job({"id": "job-2", "kind": "fortnightly"})

    def test_out_of_range_times_are_clamped(self) -> None:
        saved = scheduler.save_job(
            {"id": "job-3", "kind": "daily", "hour": 99, "minute": -4}
        )
        self.assertEqual(23, saved["hour"])
        self.assertEqual(0, saved["minute"])

    def test_an_explicit_next_run_is_kept(self) -> None:
        saved = scheduler.save_job(
            {
                "id": "job-4",
                "kind": "daily",
                "hour": 9,
                "nextRunAt": "2027-01-01T09:00:00+00:00",
            }
        )
        self.assertEqual("2027-01-01T09:00:00+00:00", saved["nextRunAt"])


class DueJobsTest(unittest.TestCase):
    def test_only_enabled_jobs_whose_time_has_come(self) -> None:
        now = scheduler._now()
        scheduler.save_job(
            {
                "id": "due",
                "kind": "interval",
                "intervalMinutes": 5,
                "nextRunAt": scheduler._fmt_dt(now - timedelta(minutes=1)),
            }
        )
        scheduler.save_job(
            {
                "id": "later",
                "kind": "interval",
                "intervalMinutes": 5,
                "nextRunAt": scheduler._fmt_dt(now + timedelta(minutes=30)),
            }
        )
        scheduler.save_job(
            {
                "id": "off",
                "kind": "interval",
                "enabled": False,
                "nextRunAt": scheduler._fmt_dt(now - timedelta(minutes=1)),
            }
        )
        self.assertEqual(["due"], [j["id"] for j in scheduler.due_jobs(now)])

    def test_a_job_an_old_daemon_left_without_a_time_gets_one(self) -> None:
        paths.ensure_layout()
        path = paths.schedule_path("legacy")
        path.write_text(
            '{"id": "legacy", "kind": "daily", "hour": 9, "enabled": true}',
            encoding="utf-8",
        )
        # Not run on the spot — but no longer dormant forever either.
        self.assertEqual([], [j["id"] for j in scheduler.due_jobs()])
        self.assertIsNotNone(scheduler.load_job("legacy")["nextRunAt"])


class ParseDoneAnswerTest(unittest.TestCase):
    def test_the_marker_wins(self) -> None:
        self.assertIs(True, scheduler.parse_done_answer("blah DONE: yes blah"))
        self.assertIs(False, scheduler.parse_done_answer("DONE:no, CI is red"))

    def test_a_first_word_verdict_is_accepted(self) -> None:
        self.assertIs(True, scheduler.parse_done_answer("Yes. The deploy went out."))
        self.assertIs(False, scheduler.parse_done_answer("no — still waiting"))

    def test_an_unclear_answer_is_not_a_verdict(self) -> None:
        self.assertIsNone(scheduler.parse_done_answer("probably?"))
        self.assertIsNone(scheduler.parse_done_answer(""))


class _FakeWorker:
    """A worker whose turn finishes a tick after the prompt is accepted."""

    def __init__(self) -> None:
        self.cwd = "/repo"
        self.binary = "claude"
        self.last_turn_text = ""
        self.prompts: list[str] = []
        self._task: asyncio.Task | None = None
        self.reply = "Yes. All done."

    async def prompt(self, text: str, **_kwargs) -> dict:
        if self._task is not None and not self._task.done():
            raise RuntimeError(
                "agent is already running a turn — wait for it to finish"
            )
        self.prompts.append(text)
        self.last_turn_text = ""

        async def _run() -> None:
            await asyncio.sleep(0.01)
            self.last_turn_text = self.reply

        self._task = asyncio.get_running_loop().create_task(_run())
        return {"accepted": True}

    async def wait_for_turn(self, *, timeout: float | None = None) -> bool:
        if self._task is None or self._task.done():
            return True
        done, _ = await asyncio.wait({self._task}, timeout=timeout)
        return bool(done)


class _FakeDaemon:
    def __init__(self, worker: _FakeWorker) -> None:
        self.workers = {"c1": worker}

    async def _ensure(self, _params: dict) -> dict:
        return {"status": "idle"}


class RunJobTest(unittest.IsolatedAsyncioTestCase):
    async def test_the_done_check_waits_for_the_turn_it_is_checking(self) -> None:
        worker = _FakeWorker()
        sched = scheduler.Scheduler(_FakeDaemon(worker))
        job = scheduler.save_job(
            {
                "id": "run-1",
                "kind": "interval",
                "intervalMinutes": 60,
                "chatId": "c1",
                "cwd": "/repo",
                "binary": "claude",
                "prompt": "check the deploy",
                "donePrompt": "is the deploy out?",
                "number": 3,
            }
        )
        updated = await sched.run_job(job, force=True)

        self.assertEqual(2, len(worker.prompts))
        self.assertIn("[Auto #3]", worker.prompts[0])
        # "Yes." → the automation is finished and switches itself off.
        self.assertFalse(updated["enabled"])
        self.assertIsNone(updated["lastError"])

    async def test_a_not_done_verdict_keeps_the_schedule_running(self) -> None:
        worker = _FakeWorker()
        worker.reply = "no — CI is still red"
        sched = scheduler.Scheduler(_FakeDaemon(worker))
        job = scheduler.save_job(
            {
                "id": "run-2",
                "kind": "interval",
                "intervalMinutes": 60,
                "chatId": "c1",
                "cwd": "/repo",
                "binary": "claude",
                "prompt": "check the deploy",
                "donePrompt": "is the deploy out?",
            }
        )
        updated = await sched.run_job(job, force=True)
        self.assertTrue(updated.get("enabled", True))
        self.assertIsNone(updated["lastError"])
        self.assertGreater(
            scheduler._parse_dt(updated["nextRunAt"]), scheduler._now()
        )

    async def test_the_slot_is_claimed_before_the_prompt_goes_out(self) -> None:
        worker = _FakeWorker()
        sched = scheduler.Scheduler(_FakeDaemon(worker))
        job = scheduler.save_job(
            {
                "id": "run-3",
                "kind": "interval",
                "intervalMinutes": 60,
                "chatId": "c1",
                "cwd": "/repo",
                "binary": "claude",
                "prompt": "long job",
            }
        )
        seen: list[dict] = []
        real_prompt = worker.prompt

        async def _spy(text: str, **kwargs) -> dict:
            # What a daemon restarting mid-run would find on disk.
            seen.append(scheduler.load_job("run-3"))
            return await real_prompt(text, **kwargs)

        with mock.patch.object(worker, "prompt", _spy):
            await sched.run_job(job, force=True)

        [mid_run] = seen
        self.assertGreater(
            scheduler._parse_dt(mid_run["nextRunAt"]), scheduler._now()
        )
        self.assertIsNotNone(mid_run.get("inProgressSince"))
        self.assertEqual([], [j["id"] for j in scheduler.due_jobs()])

    async def test_a_missing_chat_disables_the_job_with_a_reason(self) -> None:
        sched = scheduler.Scheduler(_FakeDaemon(_FakeWorker()))
        job = scheduler.save_job(
            {"id": "run-4", "kind": "daily", "hour": 9, "prompt": "hi"}
        )
        updated = await sched.run_job(job, force=True)
        self.assertFalse(updated["enabled"])
        self.assertEqual("Missing chatId", updated["lastError"])


if __name__ == "__main__":
    unittest.main()
