"""The snapshot says how long ago the agent last produced anything.

A worker's `running` can outlive the work: the agent process dies, or a turn
ends without the journal saying so. Devices use this age to stop showing such
a worker as busy. Text counts here even though it does not count for the
idle reaper — a turn that is still writing is not stale.
"""

from __future__ import annotations

import asyncio
import time
import unittest

from adsm.worker import Worker


async def _emit(_payload: dict) -> None:
    return None


async def _set_status(_cid: str, _st: str, _err: str | None) -> None:
    return None


class WorkerLastEventTest(unittest.TestCase):
    def test_fresh_worker_reports_no_age(self) -> None:
        w = Worker("chat-1", emit=_emit, set_status=_set_status)
        self.assertLessEqual(w.snapshot()["lastEventAgeSec"], 1)

    def test_age_grows_with_silence(self) -> None:
        w = Worker("chat-2", emit=_emit, set_status=_set_status)
        w.last_event = time.monotonic() - 700
        self.assertGreaterEqual(w.snapshot()["lastEventAgeSec"], 700)

    def test_streamed_text_resets_the_age(self) -> None:
        w = Worker("chat-3", emit=_emit, set_status=_set_status)
        w.last_event = time.monotonic() - 700
        w.last_activity = time.monotonic() - 700
        asyncio.run(w._emit_event("text", text="still here"))
        self.assertLessEqual(w.snapshot()["lastEventAgeSec"], 1)
        # Text is deliberately not reaper activity; only the event clock moved.
        self.assertGreaterEqual(time.monotonic() - w.last_activity, 699)

    def test_prompt_activity_resets_the_age(self) -> None:
        w = Worker("chat-4", emit=_emit, set_status=_set_status)
        w.last_event = time.monotonic() - 700
        w.touch_activity()
        self.assertLessEqual(w.snapshot()["lastEventAgeSec"], 1)


if __name__ == "__main__":
    unittest.main()
