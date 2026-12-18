"""One slow device must not stop the host talking to the others.

Events were written *and drained* per subscriber, serially, from inside the
worker's journal tail. A phone on a hotel wifi whose socket stopped accepting
bytes therefore held the agent's entire event pipeline — for every other
device, in every other chat — including the permission prompt that was
waiting for someone to tap Allow.
"""

from __future__ import annotations

import asyncio
import json
import tempfile
import time
import unittest
from pathlib import Path
from unittest import mock

from adsm import paths
from adsm.daemon import Daemon, _EventPump


class _Writer:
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

    def kinds(self) -> list[str]:
        return [
            m["params"]["kind"]
            for m in self.lines
            if m.get("method") == "event"
        ]


class _StuckWriter(_Writer):
    """Accepts writes and never finishes draining them.

    Stuck only once [stick] is set, so the test can subscribe it the way a
    real device does before its link goes bad.
    """

    def __init__(self) -> None:
        super().__init__()
        self.stuck = False

    async def drain(self) -> None:
        if self.stuck:
            await asyncio.Event().wait()


class EventFanoutTest(unittest.IsolatedAsyncioTestCase):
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

    def _retune(self, writer, **kwargs) -> _EventPump:
        """Swap in a pump with test-sized limits for [writer]."""
        old = self.daemon._pumps.pop(writer, None)
        if old is not None:
            old.close()
        if isinstance(writer, _StuckWriter):
            writer.stuck = True
        pump = _EventPump(
            writer,
            label="c1",
            on_drop=self.daemon._drop_writer,
            **kwargs,
        )
        self.daemon._pumps[writer] = pump
        return pump

    async def test_a_stuck_device_never_delays_the_others(self) -> None:
        good = _Writer()
        stuck = _StuckWriter()
        await self.daemon._subscribe({"chatId": "c1"}, good)
        await self.daemon._subscribe({"chatId": "c1"}, stuck)
        self._retune(stuck, drain_timeout=60.0, max_pending_bytes=1 << 20)

        started = time.monotonic()
        for i in range(20):
            await self.daemon._worker_emit(
                {"chatId": "c1", "kind": "text", "text": f"chunk {i}"}
            )
        # The whole fan-out is a write per device; nothing waits on a drain.
        self.assertLess(time.monotonic() - started, 1.0)
        self.assertEqual(20, len(good.kinds()))

    async def test_an_overflowing_subscriber_is_dropped_with_a_reason(self) -> None:
        good = _Writer()
        stuck = _StuckWriter()
        await self.daemon._subscribe({"chatId": "c1"}, good)
        await self.daemon._subscribe({"chatId": "c1"}, stuck)
        pump = self._retune(stuck, drain_timeout=60.0, max_pending_bytes=256)

        for i in range(20):
            await self.daemon._worker_emit(
                {"chatId": "c1", "kind": "text", "text": f"chunk {i}"}
            )

        self.assertIsNotNone(pump.dropped_reason)
        self.assertIn("undrained", str(pump.dropped_reason))
        self.assertTrue(stuck.closed)
        self.assertNotIn(stuck, self.daemon._subscribers["c1"])
        # The healthy device still has every event.
        self.assertEqual(20, len(good.kinds()))

        # And it keeps getting them afterwards.
        await self.daemon._worker_emit({"chatId": "c1", "kind": "text", "text": "x"})
        self.assertEqual(21, len(good.kinds()))

    async def test_a_drain_that_never_finishes_times_out(self) -> None:
        stuck = _StuckWriter()
        await self.daemon._subscribe({"chatId": "c1"}, stuck)
        pump = self._retune(stuck, drain_timeout=0.05, max_pending_bytes=1 << 20)

        await self.daemon._worker_emit({"chatId": "c1", "kind": "text", "text": "hi"})
        for _ in range(100):
            if pump.dropped_reason:
                break
            await asyncio.sleep(0.01)

        self.assertIsNotNone(pump.dropped_reason)
        self.assertIn("drain exceeded", str(pump.dropped_reason))
        self.assertNotIn(stuck, self.daemon._subscribers["c1"])

    async def test_a_device_that_hangs_up_mid_event_is_forgotten(self) -> None:
        class _Broken(_Writer):
            def write(self, raw: bytes) -> None:
                raise ConnectionResetError("gone")

        broken = _Broken()
        await self.daemon._subscribe({"chatId": "c1"}, broken)
        await self.daemon._worker_emit({"chatId": "c1", "kind": "text", "text": "hi"})
        self.assertNotIn(broken, self.daemon._subscribers["c1"])


if __name__ == "__main__":
    unittest.main()
