"""Stop must not queue behind a 45-second ensure.

One connection dispatched its RPCs strictly one after another, so a
`session.cancel` sent while `agents.ensure` was relaunching an agent sat
unread until that finished — the user pressed Stop and nothing happened for
most of a minute. Replies carry their request id, so nothing in the protocol
needs them in order.
"""

from __future__ import annotations

import asyncio
import json
import tempfile
import unittest
from pathlib import Path
from unittest import mock

from adsm import paths, protocol
from adsm.daemon import Daemon


class _Writer:
    def __init__(self) -> None:
        self.lines: list[dict] = []

    def write(self, raw: bytes) -> None:
        for line in raw.decode("utf-8").splitlines():
            if line.strip():
                self.lines.append(json.loads(line))

    async def drain(self) -> None:
        return None

    def close(self) -> None:
        return None

    async def wait_closed(self) -> None:
        return None

    def replies(self) -> list:
        return [m.get("id") for m in self.lines if "id" in m]


class _Reader:
    """Feeds pre-canned NDJSON lines, then EOF."""

    def __init__(self, lines: list[dict]) -> None:
        self._queue = [protocol.encode(line) for line in lines]

    async def readline(self) -> bytes:
        if self._queue:
            return self._queue.pop(0)
        return b""


class DispatchTest(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory()
        self._patch = mock.patch.object(
            paths, "agentdock_root", return_value=Path(self._tmp.name)
        )
        self._patch.start()
        self.daemon = Daemon()

    async def asyncTearDown(self) -> None:
        await self.daemon.aclose()
        self._patch.stop()
        self._tmp.cleanup()

    async def test_a_cancel_overtakes_a_slow_ensure(self) -> None:
        async def _slow_ensure(_params: dict) -> dict:
            await asyncio.sleep(0.3)
            return {"status": "idle"}

        reader = _Reader(
            [
                {"id": "ensure", "method": "agents.ensure", "params": {"chatId": "c1"}},
                {"id": "cancel", "method": "session.cancel", "params": {"chatId": "c1"}},
            ]
        )
        writer = _Writer()
        with mock.patch.object(self.daemon, "_ensure", _slow_ensure):
            await self.daemon._on_client(reader, writer)

        self.assertEqual(["cancel", "ensure"], writer.replies())

    async def test_one_connection_cannot_run_unbounded_rpcs(self) -> None:
        live = 0
        peak = 0

        async def _slow_ensure(_params: dict) -> dict:
            nonlocal live, peak
            live += 1
            peak = max(peak, live)
            await asyncio.sleep(0.05)
            live -= 1
            return {"status": "idle"}

        reader = _Reader(
            [
                {"id": i, "method": "agents.ensure", "params": {"chatId": "c1"}}
                for i in range(30)
            ]
        )
        writer = _Writer()
        with mock.patch.object(self.daemon, "_ensure", _slow_ensure):
            await self.daemon._on_client(reader, writer)

        self.assertEqual(30, len(writer.replies()))
        self.assertLessEqual(peak, 8)

    async def test_status_says_what_build_it_is_and_how_long_it_has_run(self) -> None:
        writer = _Writer()
        await self.daemon._dispatch(
            {"id": 1, "method": "daemon.status", "params": {}}, writer
        )
        [reply] = writer.lines
        result = reply["result"]
        self.assertEqual(protocol.VERSION, result["build"])
        self.assertGreaterEqual(result["uptimeSec"], 0)
        self.assertEqual(0, result["strayReaps"])
        # Still carries everything it used to.
        self.assertIn("pid", result)
        self.assertIn("workers", result)

    async def test_errors_carry_a_stable_code_beside_the_prose(self) -> None:
        writer = _Writer()
        await self.daemon._dispatch(
            {
                "id": 7,
                "method": "session.prompt",
                "params": {"chatId": "nope", "text": "hi"},
            },
            writer,
        )
        [reply] = writer.lines
        error = reply["error"]
        # The message is unchanged — the app still greps it — and the code is
        # there for the app to switch to.
        self.assertIn("unknown chatId", error["message"])
        self.assertEqual(protocol.ERR_UNKNOWN_CHAT, error["data"]["code"])

    async def test_a_second_prompt_mid_turn_says_turn_in_progress(self) -> None:
        worker = self.daemon._worker("c1")
        worker.acp_session_id = "s1"

        async def _noop(*_a, **_k) -> None:
            return None

        async def _hang(_blocks) -> None:
            await asyncio.sleep(3600)

        writer = _Writer()
        with mock.patch.object(worker, "_revive_transport", _noop), mock.patch.object(
            worker, "_prompt_acp", _hang
        ):
            await worker.prompt("first", user_message_id="m-1")
            await self.daemon._dispatch(
                {
                    "id": 9,
                    "method": "session.prompt",
                    "params": {"chatId": "c1", "text": "second", "userMessageId": "m-2"},
                },
                writer,
            )
            await worker.cancel()

        error = writer.lines[-1]["error"]
        self.assertIn("already running a turn", error["message"])
        self.assertEqual(protocol.ERR_TURN_IN_PROGRESS, error["data"]["code"])

    async def test_a_replayed_message_id_is_refused_with_a_code(self) -> None:
        worker = self.daemon._worker("c1")
        worker._remember_prompted("m-1")
        result = await worker.prompt("again", user_message_id="m-1")
        self.assertFalse(result["accepted"])
        self.assertEqual(protocol.ERR_DUPLICATE_PROMPT, result["code"])


if __name__ == "__main__":
    unittest.main()
