"""The host says where every chat stands, on its own, every few seconds.

Before this the app asked — one `agents.list` per shared bridge, with an
8-second timeout — and closed the bridge after two misses. A turn spraying
tool frames is enough to cause those misses, because replies queue behind the
event stream, so every chat on the host reconnected *because the agent was
busy*. A push has no reply to wait for, so nothing can time out, and it also
tells a device about chats it has never opened.
"""

from __future__ import annotations

import asyncio
import json
import tempfile
import unittest
from pathlib import Path
from unittest import mock

from adsm import daemon as daemon_mod
from adsm import paths, protocol
from adsm.daemon import Daemon
from adsm.worker import Worker


class _Writer:
    """A device socket that accepts everything, like a healthy phone."""

    def __init__(self) -> None:
        self.lines: list[dict] = []
        self.closed = False

    def write(self, raw: bytes) -> None:
        for line in raw.decode("utf-8").splitlines():
            if line.strip():
                self.lines.append(json.loads(line))

    async def drain(self) -> None:
        return None

    def close(self) -> None:
        self.closed = True

    def ticks(self) -> list[dict]:
        return [m["params"] for m in self.lines if m.get("method") == "tick"]


class TickTest(unittest.IsolatedAsyncioTestCase):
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

    def _worker(self, chat_id: str, *, status: str) -> Worker:
        w = Worker(
            chat_id,
            emit=self.daemon._worker_emit,
            set_status=self.daemon._set_status,
        )
        w.status = status
        self.daemon.workers[chat_id] = w
        return w

    async def test_subscribing_is_answered_with_a_tick_immediately(self) -> None:
        self._worker("c1", status=protocol.STATUS_RUNNING)
        writer = _Writer()
        await self.daemon._subscribe({"chatId": "c1"}, writer)

        ticks = writer.ticks()
        self.assertEqual(1, len(ticks), "a fresh subscriber must not wait a beat")
        self.assertEqual(protocol.VERSION, ticks[0]["build"])
        self.assertIn("uptimeSec", ticks[0])
        self.assertEqual(
            [
                {
                    "chatId": "c1",
                    "status": protocol.STATUS_RUNNING,
                    "lastEventAgeSec": ticks[0]["chats"][0]["lastEventAgeSec"],
                    "turnId": None,
                    "seq": 0,
                }
            ],
            ticks[0]["chats"],
        )
        self.assertIsInstance(ticks[0]["chats"][0]["lastEventAgeSec"], int)

    async def test_a_tick_carries_the_chats_this_device_watches(self) -> None:
        self._worker("c1", status=protocol.STATUS_RUNNING)
        self._worker("c2", status=protocol.STATUS_IDLE)
        one = _Writer()
        await self.daemon._subscribe({"chatId": "c1"}, one)
        one.lines.clear()

        self.daemon.broadcast_tick()
        self.assertEqual(
            ["c1"], [c["chatId"] for c in one.ticks()[0]["chats"]]
        )

    async def test_a_digest_link_is_told_about_every_chat(self) -> None:
        """The fleet view's whole point: a chat with no runtime on this device
        read as idle while the host had it running, because the digest stream
        carried the status and nothing stored it."""
        self._worker("c1", status=protocol.STATUS_RUNNING)
        self._worker("c2", status=protocol.STATUS_IDLE)
        digest = _Writer()
        await self.daemon._subscribe({"digest": True}, digest)
        digest.lines.clear()

        self.daemon.broadcast_tick()
        chats = {c["chatId"]: c["status"] for c in digest.ticks()[0]["chats"]}
        self.assertEqual(
            {"c1": protocol.STATUS_RUNNING, "c2": protocol.STATUS_IDLE}, chats
        )

    async def test_a_tick_reports_the_turn_and_the_last_event_seq(self) -> None:
        w = self._worker("c1", status=protocol.STATUS_RUNNING)
        w._turn_assistant_id = "turn-7"
        writer = _Writer()
        await self.daemon._subscribe({"chatId": "c1"}, writer)
        seq = await self.daemon._worker_emit(
            {"chatId": "c1", "kind": "text", "text": "hi"}
        )
        writer.lines.clear()

        self.daemon.broadcast_tick()
        chat = writer.ticks()[0]["chats"][0]
        self.assertEqual("turn-7", chat["turnId"])
        self.assertEqual(seq, chat["seq"])

    async def test_ticks_keep_coming_on_their_own(self) -> None:
        self._worker("c1", status=protocol.STATUS_IDLE)
        writer = _Writer()
        await self.daemon._subscribe({"chatId": "c1"}, writer)
        writer.lines.clear()

        with mock.patch.object(daemon_mod, "_TICK_EVERY", 0.01):
            self.daemon.start_tick_loop()
            for _ in range(200):
                if len(writer.ticks()) >= 3:
                    break
                await asyncio.sleep(0.01)
        self.assertGreaterEqual(len(writer.ticks()), 3)

    async def test_a_device_that_hung_up_is_not_ticked_forever(self) -> None:
        class _Broken(_Writer):
            def write(self, raw: bytes) -> None:
                raise ConnectionResetError("gone")

        self._worker("c1", status=protocol.STATUS_IDLE)
        broken = _Broken()
        await self.daemon._subscribe({"chatId": "c1"}, broken)
        self.assertEqual(0, self.daemon.broadcast_tick())
        self.assertNotIn(broken, self.daemon._subscribers["c1"])

    async def test_a_relay_only_connection_is_left_alone(self) -> None:
        """An app volunteering as Archon's route asked for nothing else; its
        stream is documented as carrying relay calls only."""
        self._worker("c1", status=protocol.STATUS_RUNNING)
        relay = _Writer()
        await self.daemon._subscribe({"relay": True}, relay)
        self.daemon.broadcast_tick()
        self.assertEqual([], relay.lines)

    async def test_agents_list_still_answers_the_same_shape(self) -> None:
        """Other callers (the status sheet, Archon, the CLI) still use it."""
        self._worker("c1", status=protocol.STATUS_IDLE)
        writer = _Writer()
        await self.daemon._dispatch({"id": 1, "method": "agents.list"}, writer)
        reply = [m for m in writer.lines if m.get("id") == 1][0]
        self.assertEqual(
            ["c1"], [a["chatId"] for a in reply["result"]["agents"]]
        )


if __name__ == "__main__":
    unittest.main()
