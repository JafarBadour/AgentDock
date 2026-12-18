"""`transcript.index` / `transcript.fetch` — the reconnect gap-fill path.

A bridge that dies mid-turn stops the event stream, but the host keeps
writing the agent's output. These two calls are how a device that comes back
works out exactly which turns it missed and asks for only those.
"""

from __future__ import annotations

import os
import tempfile
import unittest
from pathlib import Path
from unittest import mock


class MessageIndexTest(unittest.TestCase):
    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self._tmp.cleanup)
        self.home = Path(self._tmp.name)
        self._home_patch = mock.patch.dict(
            os.environ, {"HOME": str(self.home), "USERPROFILE": str(self.home)}
        )
        self._home_patch.start()
        self.addCleanup(self._home_patch.stop)
        from adsm import transcript as transcript_store

        self.transcript = transcript_store
        self.chat_id = "chat-backfill"

    def _seed(self, count: int, *, body: str = "body") -> None:
        for i in range(count):
            self.transcript.append_message(
                self.chat_id,
                role="user" if i % 2 == 0 else "assistant",
                content=f"{body} {i}",
                message_id=f"m{i}",
                created_at=f"2026-01-01T10:00:{i:02d}+00:00",
            )

    def test_index_carries_keys_but_no_bodies(self) -> None:
        self._seed(3)
        index = self.transcript.message_index(self.chat_id)
        self.assertEqual(["m0", "m1", "m2"], [r["id"] for r in index["ids"]])
        self.assertEqual(3, index["total"])
        self.assertFalse(index["hasMore"])
        row = index["ids"][0]
        self.assertEqual("user", row["role"])
        self.assertEqual("2026-01-01T10:00:00+00:00", row["createdAt"])
        self.assertGreater(row["bytes"], 0)
        # The whole point: comparing keys must not ship the payloads.
        self.assertNotIn("content", row)

    def test_index_returns_the_newest_window(self) -> None:
        self._seed(10)
        index = self.transcript.message_index(self.chat_id, limit=3)
        self.assertEqual(["m7", "m8", "m9"], [r["id"] for r in index["ids"]])
        self.assertEqual(10, index["total"])
        self.assertTrue(index["hasMore"])

    def test_index_of_an_unknown_chat_is_empty_not_an_error(self) -> None:
        index = self.transcript.message_index("never-seen")
        self.assertEqual([], index["ids"])
        self.assertEqual(0, index["total"])

    def test_fetch_returns_only_what_was_asked_for_in_order(self) -> None:
        self._seed(6)
        rows = self.transcript.get_messages(self.chat_id, ["m4", "m1"])
        self.assertEqual(["m1", "m4"], [r["id"] for r in rows])
        self.assertEqual("body 1", rows[0]["content"])

    def test_fetch_skips_ids_the_host_does_not_have(self) -> None:
        self._seed(2)
        rows = self.transcript.get_messages(self.chat_id, ["m1", "ghost", ""])
        self.assertEqual(["m1"], [r["id"] for r in rows])

    def test_fetch_with_no_ids_does_no_work(self) -> None:
        self._seed(2)
        self.assertEqual([], self.transcript.get_messages(self.chat_id, []))


class BackfillRpcTest(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory()
        self.home = Path(self._tmp.name)
        self._home_patch = mock.patch.dict(
            os.environ, {"HOME": str(self.home), "USERPROFILE": str(self.home)}
        )
        self._home_patch.start()
        from adsm.daemon import Daemon

        self.daemon = Daemon()
        self.chat_id = "rpc-backfill"

    async def asyncTearDown(self) -> None:
        self._home_patch.stop()
        self._tmp.cleanup()

    async def _sync(self, rows: list[dict[str, str]]) -> None:
        await self.daemon._transcript_sync(
            {"chatId": self.chat_id, "messages": rows}
        )

    async def test_device_recovers_exactly_the_turns_it_missed(self) -> None:
        # The host recorded four turns; the device only ever saw the first two.
        await self._sync(
            [
                {
                    "id": f"m{i}",
                    "role": "assistant" if i % 2 else "user",
                    "content": f"turn {i}",
                    "created_at": f"2026-01-01T10:00:0{i}+00:00",
                }
                for i in range(4)
            ]
        )
        index = await self.daemon._transcript_index({"chatId": self.chat_id})
        host_ids = [r["id"] for r in index["ids"]]
        device_has = {"m0", "m1"}
        missing = [i for i in host_ids if i not in device_has]
        self.assertEqual(["m2", "m3"], missing)

        fetched = await self.daemon._transcript_fetch(
            {"chatId": self.chat_id, "ids": missing}
        )
        self.assertEqual(["m2", "m3"], [m["id"] for m in fetched["messages"]])
        self.assertEqual("turn 2", fetched["messages"][0]["content"])
        self.assertGreater(fetched["bytes"], 0)

    async def test_a_caught_up_device_finds_nothing_to_fetch(self) -> None:
        await self._sync(
            [
                {
                    "id": "m0",
                    "role": "user",
                    "content": "hi",
                    "created_at": "2026-01-01T10:00:00+00:00",
                }
            ]
        )
        index = await self.daemon._transcript_index({"chatId": self.chat_id})
        missing = [r["id"] for r in index["ids"] if r["id"] != "m0"]
        self.assertEqual([], missing)
        fetched = await self.daemon._transcript_fetch(
            {"chatId": self.chat_id, "ids": missing}
        )
        self.assertEqual([], fetched["messages"])

    async def test_fetch_caps_one_request_so_a_reply_stays_framable(
        self,
    ) -> None:
        await self._sync(
            [
                {
                    "id": f"m{i:04d}",
                    "role": "assistant",
                    "content": f"turn {i}",
                    "created_at": f"2026-01-01T10:00:00.{i:06d}+00:00",
                }
                for i in range(300)
            ]
        )
        fetched = await self.daemon._transcript_fetch(
            {"chatId": self.chat_id, "ids": [f"m{i:04d}" for i in range(300)]}
        )
        self.assertEqual(200, len(fetched["messages"]))

    async def test_both_rpcs_require_a_chat_id(self) -> None:
        with self.assertRaises(ValueError):
            await self.daemon._transcript_index({})
        with self.assertRaises(ValueError):
            await self.daemon._transcript_fetch({})

    async def test_fetch_rejects_a_non_list_ids_argument(self) -> None:
        with self.assertRaises(ValueError):
            await self.daemon._transcript_fetch(
                {"chatId": self.chat_id, "ids": "m0"}
            )


if __name__ == "__main__":
    unittest.main()
