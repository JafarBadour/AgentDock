"""A long turn is not a failed turn, and a stopped worker stays stopped.

Two incidents on 2026-12-18. `session/prompt` carried a flat 600 s timeout, so
a 40-minute refactor was reported to the phone as an error while the agent
kept working — and the host then let the next prompt into a live ACP turn.
`agents.stop` left the turn task running and its futures unresolved, so ten
minutes after the user stopped an agent the dead worker posted an error and
an idle status as if it had come back.
"""

from __future__ import annotations

import asyncio
import time
import unittest
from unittest import mock

from adsm import paths, protocol, worker as worker_mod
from adsm.worker import TurnStalled, Worker


class _Recorder:
    def __init__(self) -> None:
        self.events: list[dict] = []
        self.statuses: list[tuple[str, str | None]] = []

    async def emit(self, payload: dict) -> int:
        self.events.append(payload)
        return len(self.events)

    async def set_status(self, _cid: str, status: str, error: str | None) -> None:
        self.statuses.append((status, error))

    def kinds(self) -> list[str]:
        return [e["kind"] for e in self.events]


def _worker(rec: _Recorder, chat_id: str = "chat-turn") -> Worker:
    paths.ensure_layout()
    w = Worker(chat_id, emit=rec.emit, set_status=rec.set_status)
    w.dir.mkdir(parents=True, exist_ok=True)
    return w


class ActivityBasedWaitTest(unittest.IsolatedAsyncioTestCase):
    async def test_silence_long_enough_gives_up(self) -> None:
        rec = _Recorder()
        w = _worker(rec)
        fut: asyncio.Future = asyncio.get_running_loop().create_future()
        with mock.patch.object(worker_mod, "_TURN_POLL_SECONDS", 0.01):
            with self.assertRaises(TurnStalled):
                await w._wait_while_working(fut, 0.05)

    async def test_a_turn_that_keeps_writing_is_waited_for(self) -> None:
        rec = _Recorder()
        w = _worker(rec)
        loop = asyncio.get_running_loop()
        fut: asyncio.Future = loop.create_future()

        async def _work() -> None:
            # Streams something every 10 ms for well past the give-up window,
            # then finishes: exactly the shape a long tool-heavy turn has.
            for _ in range(20):
                await asyncio.sleep(0.01)
                w._journal_touched_at = time.monotonic()
            fut.set_result({"stopReason": "end_turn"})

        loop.create_task(_work())
        with mock.patch.object(worker_mod, "_TURN_POLL_SECONDS", 0.01):
            result = await w._wait_while_working(fut, 0.05)
        self.assertEqual({"stopReason": "end_turn"}, result)

    async def test_a_stalled_turn_is_not_handed_back_as_idle(self) -> None:
        rec = _Recorder()
        w = _worker(rec)
        w.acp_session_id = "s1"

        async def _noop(*_a, **_k) -> None:
            return None

        async def _stall(_blocks) -> None:
            raise TurnStalled("the agent has written nothing for 30 min")

        with mock.patch.object(w, "_revive_transport", _noop), mock.patch.object(
            w, "_prompt_acp", _stall
        ):
            await w.prompt("go", user_message_id="m-1")
            await w.wait_for_turn()

        # Reported, but never as a finished turn: ACP never ended it.
        self.assertIn("error", rec.kinds())
        self.assertNotIn("turn_complete", rec.kinds())
        self.assertEqual(protocol.STATUS_ERROR, rec.statuses[-1][0])
        [err] = [e for e in rec.events if e["kind"] == "error"]
        self.assertEqual(protocol.ERR_TURN_STALLED, err["code"])

        # And the chat refuses a new prompt rather than injecting it into a
        # turn the agent may still be running.
        with mock.patch.object(w, "_revive_transport", _noop):
            with self.assertRaises(protocol.CodedError) as caught:
                await w.prompt("another", user_message_id="m-2")
        self.assertEqual(
            protocol.ERR_TURN_IN_PROGRESS, getattr(caught.exception, "code")
        )

    async def test_the_real_end_of_the_turn_unblocks_the_chat(self) -> None:
        rec = _Recorder()
        w = _worker(rec)
        w._turn_abandoned = True
        await w._handle_update({"update": {"sessionUpdate": "state_update", "state": "idle"}})
        self.assertFalse(w._turn_abandoned)


class StopTest(unittest.IsolatedAsyncioTestCase):
    async def test_stop_cancels_the_turn_and_fails_its_requests(self) -> None:
        rec = _Recorder()
        w = _worker(rec, "chat-stop")
        w.acp_session_id = "s1"
        loop = asyncio.get_running_loop()
        # The prompt the turn is waiting on, and a second request (a mode
        # change, say) that was in flight beside it.
        prompt_fut: asyncio.Future = loop.create_future()
        other: asyncio.Future = loop.create_future()
        w._pending["prompt"] = prompt_fut
        w._pending["other"] = other

        async def _run() -> None:
            await prompt_fut

        w._turn_task = loop.create_task(_run())
        await asyncio.sleep(0)

        with mock.patch.object(worker_mod, "kill_agent") as kill:
            await w.stop(reason="test")

        kill.assert_called_once()
        self.assertIsNone(w._turn_task)
        # Nothing is left waiting on an answer that can never come.
        self.assertEqual({}, w._pending)
        self.assertTrue(prompt_fut.done())
        self.assertTrue(other.done())
        self.assertIsInstance(other.exception(), RuntimeError)
        self.assertEqual(protocol.STATUS_DEAD, rec.statuses[-1][0])

    async def test_stop_clears_what_the_turn_left_open(self) -> None:
        rec = _Recorder()
        w = _worker(rec, "chat-stop2")
        w._term_output["t1"] = "x" * 100
        w._term_sent["t1"] = 100
        w._open_permissions["p1"] = {"title": "Allow?"}
        with mock.patch.object(worker_mod, "kill_agent"):
            await w.stop(reason="test")
        self.assertEqual({}, w._term_output)
        self.assertEqual({}, w._term_sent)
        self.assertEqual({}, w._open_permissions)

    async def test_cancel_clears_them_too(self) -> None:
        rec = _Recorder()
        w = _worker(rec, "chat-cancel-buffers")
        w.acp_session_id = "s1"
        w._term_output["t1"] = "x" * 100
        w._open_permissions["p1"] = {"title": "Allow?"}
        with mock.patch.object(w, "_request", new=mock.AsyncMock(return_value={})):
            await w.cancel()
        self.assertEqual({}, w._term_output)
        self.assertEqual({}, w._open_permissions)

    async def test_tool_buffers_are_capped_for_a_turn_that_never_ends(self) -> None:
        rec = _Recorder()
        w = _worker(rec, "chat-caps")
        for i in range(worker_mod._TERM_BUFFER_MAX_TOOLS * 2):
            tool = {"toolCallId": f"t{i}", "status": "in_progress"}
            w._merge_terminal_output(
                {"_meta": {"terminal_output_delta": {"data": "out"}}}, tool
            )
        self.assertLessEqual(
            len(w._term_output), worker_mod._TERM_BUFFER_MAX_TOOLS + 1
        )


if __name__ == "__main__":
    unittest.main()
