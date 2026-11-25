"""A message id the host has already run is never run twice.

A device that reconnects without the reply in hand re-sends its trailing
message (`recoverTrailingUserPromptIfStuck`). The host used to take the id
only as a label for the turn, so every reconnect spent a real turn answering
a question the agent had already answered.
"""

from __future__ import annotations

import asyncio
import tempfile
import unittest
from pathlib import Path
from unittest import mock

from adsm import paths, protocol
from adsm.daemon import Daemon


class PromptRepeatTest(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory()
        self._patch = mock.patch.object(
            paths, "agentdock_root", return_value=Path(self._tmp.name)
        )
        self._patch.start()
        paths.ensure_layout()
        self.daemon = Daemon()
        self.turns: list[list[dict]] = []

    async def asyncTearDown(self) -> None:
        self._patch.stop()
        self._tmp.cleanup()

    def _worker(self, chat_id: str = "c1"):
        w = self.daemon._worker(chat_id)
        w.acp_session_id = "s1"
        return w

    def _wired(self, worker):
        """Patch out the transport and record the blocks each turn would send."""

        async def _noop(*_a, **_k):
            return None

        async def _run(blocks):
            self.turns.append(blocks)
            return {"stopReason": "end_turn"}

        return mock.patch.object(
            worker, "_revive_transport", _noop
        ), mock.patch.object(worker, "_prompt_acp", _run)

    async def _prompt(self, worker, text: str, mid: str, **kw) -> dict:
        revive, run = self._wired(worker)
        with revive, run:
            result = await worker.prompt(text, user_message_id=mid, **kw)
            task = worker._turn_task
            if task is not None:
                await task
        return result

    async def test_a_repeated_message_id_is_refused(self) -> None:
        worker = self._worker()
        first = await self._prompt(worker, "where are we?", "m-1")
        self.assertTrue(first["accepted"])

        again = await self._prompt(worker, "where are we?", "m-1")
        self.assertFalse(again["accepted"])
        self.assertTrue(again["duplicate"])
        self.assertEqual(again["userMessageId"], "m-1")
        self.assertEqual(len(self.turns), 1, "the agent must not answer twice")

    async def test_a_new_message_still_runs(self) -> None:
        worker = self._worker()
        await self._prompt(worker, "where are we?", "m-1")
        # Same words, new id — people really do send "yes" twice.
        result = await self._prompt(worker, "where are we?", "m-2")
        self.assertTrue(result["accepted"])
        self.assertEqual(len(self.turns), 2)

    async def test_force_repeats_a_message_on_purpose(self) -> None:
        # Force run is the way back when a turn died without answering.
        worker = self._worker()
        await self._prompt(worker, "where are we?", "m-1")
        result = await self._prompt(worker, "where are we?", "m-1", force=True)
        self.assertTrue(result["accepted"])
        self.assertEqual(len(self.turns), 2)

    async def test_the_refusal_survives_losing_the_worker(self) -> None:
        # The idle reaper drops workers after 15 minutes, so the replay that
        # has to be refused usually reaches a freshly built one.
        worker = self._worker()
        await self._prompt(worker, "where are we?", "m-1")
        self.daemon.workers.pop("c1", None)

        rebuilt = self._worker()
        self.assertIsNot(rebuilt, worker)
        result = await self._prompt(rebuilt, "where are we?", "m-1")
        self.assertTrue(result["duplicate"])
        self.assertEqual(len(self.turns), 1)

    async def test_a_prompt_with_no_id_is_always_run(self) -> None:
        worker = self._worker()
        revive, run = self._wired(worker)
        with revive, run:
            for _ in range(2):
                result = await worker.prompt("hello")
                self.assertTrue(result["accepted"])
                task = worker._turn_task
                if task is not None:
                    await task
        self.assertEqual(len(self.turns), 2)

    async def test_the_refusal_reports_what_the_host_is_doing(self) -> None:
        # The device needs to know whether to keep showing a working chat.
        worker = self._worker()
        await self._prompt(worker, "where are we?", "m-1")
        self.assertEqual(worker.status, protocol.STATUS_IDLE)

        revive, run = self._wired(worker)
        async def _hang(_blocks):
            await asyncio.sleep(3600)

        with revive, mock.patch.object(worker, "_prompt_acp", _hang):
            await worker.prompt("and now?", user_message_id="m-2")
            repeat = await worker.prompt("and now?", user_message_id="m-2")
            self.assertEqual(repeat["status"], protocol.STATUS_RUNNING)
            await worker.cancel()

    async def test_only_the_newest_ids_are_remembered(self) -> None:
        from adsm.worker import _PROMPTED_ID_MEMORY

        worker = self._worker()
        worker._remember_prompted("oldest")
        for n in range(_PROMPTED_ID_MEMORY):
            worker._remember_prompted(f"m-{n}")
        self.assertFalse(worker.already_prompted("oldest"))
        self.assertTrue(worker.already_prompted(f"m-{_PROMPTED_ID_MEMORY - 1}"))


if __name__ == "__main__":
    unittest.main()
