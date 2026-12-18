"""`transcript.sync` is the only way into a host transcript from a device.

Three parties used to write `messages/<chat>.jsonl`: the worker, this RPC, and
the app's own `cat >>` / `cat >` over SSH. The app's writer knew nothing about
the daemon's per-chat lock, so a reply the agent streamed while a push was in
flight was rewritten away and never came back, and a device with a longer local
history overwrote the file wholesale. The raw writer is gone; these pin the
properties the surviving merge point has to hold.
"""

from __future__ import annotations

import json
import threading
import unittest
from pathlib import Path

from adsm import transcript

FIXTURES = Path(__file__).parent / "fixtures"


def _row(msg_id: str, role: str, content: str, second: int) -> dict[str, str]:
    return {
        "id": msg_id,
        "role": role,
        "content": content,
        "created_at": f"2026-12-18T10:00:{second:02d}.000Z",
    }


class SyncIsTheMergePointTest(unittest.TestCase):
    def test_a_200_row_sync_cannot_drop_a_segment_appended_beside_it(
        self,
    ) -> None:
        """A device syncs its window while the worker writes one reply.

        This is the exact shape of the reply that went missing: the push read
        the file, the agent finished its turn, the push wrote its own copy
        back over the top.
        """
        chat = "chat-200"
        rows = [
            {
                "id": f"d{i:03d}",
                "role": "assistant",
                "content": f"device row {i}",
                "created_at": f"2026-12-18T09:{i // 60:02d}:{i % 60:02d}.000Z",
            }
            for i in range(200)
        ]
        appended: list[str] = []
        errors: list[BaseException] = []

        def _append() -> None:
            try:
                appended.append(
                    transcript.append_message(
                        chat,
                        role="assistant",
                        content="the reply the agent just streamed",
                        created_at="2026-12-18T11:00:00.000Z",
                    )["id"]
                )
            except BaseException as e:  # noqa: BLE001
                errors.append(e)

        worker = threading.Thread(target=_append)
        worker.start()
        changed, count = transcript.sync_messages(chat, rows)
        worker.join(10)

        self.assertEqual([], errors)
        self.assertEqual(200, changed, "every device row is new to the host")
        self.assertGreaterEqual(count, 200)
        ids = [r["id"] for r in transcript.list_messages(chat)]
        self.assertEqual(
            201, len(ids), "one of the two writers was rewritten away"
        )
        # Order is by when each turn happened, not by who wrote last: the
        # worker's reply is stamped after every synced row whichever of the two
        # took the lock first.
        self.assertEqual([r["id"] for r in rows] + appended, ids)

    def test_a_device_with_more_history_than_the_host_adds_without_erasing(
        self,
    ) -> None:
        """What the app used `cat >` for, minus the data loss.

        The device holds the whole conversation; the host holds one turn the
        agent produced while that device was away. The old rewrite unioned the
        two on the device and then truncated the file, so anything written
        between its read and its write was gone. The merge keeps both.
        """
        chat = "chat-rewrite"
        transcript.append_message(
            chat,
            role="assistant",
            content="written while the phone was away",
            message_id="host-only",
            created_at="2026-12-18T10:00:03.000Z",
        )

        changed, count = transcript.sync_messages(
            chat,
            [
                _row("d1", "user", "do the thing", 0),
                _row("d2", "assistant", "doing it", 1),
                _row("d3", "user", "and the other thing", 2),
            ],
        )

        self.assertEqual(3, changed)
        self.assertEqual(4, count)
        self.assertEqual(
            ["d1", "d2", "d3", "host-only"],
            [r["id"] for r in transcript.list_messages(chat)],
        )

    def test_a_longer_body_for_a_row_the_host_already_has_wins(self) -> None:
        chat = "chat-longer"
        transcript.append_message(
            chat,
            role="assistant",
            content="partial",
            message_id="a1",
            created_at="2026-12-18T10:00:00.000Z",
        )

        transcript.sync_messages(
            chat, [_row("a1", "assistant", "partial then the rest", 0)]
        )

        stored = transcript.list_messages(chat)
        self.assertEqual(1, len(stored))
        self.assertEqual("partial then the rest", stored[0]["content"])

    def test_resyncing_the_same_window_changes_nothing(self) -> None:
        """The device re-offers its tail on every push; repeats must be free."""
        chat = "chat-repeat"
        rows = [_row(f"r{i}", "assistant", f"turn {i}", i) for i in range(5)]
        self.assertEqual((5, 5), transcript.sync_messages(chat, rows))
        self.assertEqual((0, 5), transcript.sync_messages(chat, rows))

    def test_the_count_comes_from_the_rows_actually_written(self) -> None:
        """Counting after the lock let the worker append between the two."""
        chat = "chat-count"
        _, count = transcript.sync_messages(
            chat,
            [_row("c1", "user", "hi", 0), _row("c2", "assistant", "yo", 1)],
        )
        self.assertEqual(2, count)
        on_disk = (
            transcript.messages_path(chat)
            .read_text(encoding="utf-8")
            .strip()
            .splitlines()
        )
        self.assertEqual(count, len(on_disk))


class DedupeParityTest(unittest.TestCase):
    """The rule in `test/fixtures/transcript_dedupe.json`, host side.

    The device runs the same fixture through `mergeMessages`. When the two
    drift, "yes" sent twice is one bubble on the phone and two on the host.
    """

    def setUp(self) -> None:
        self.path = FIXTURES / "transcript_dedupe.json"
        self.fixture = json.loads(self.path.read_text(encoding="utf-8"))

    def test_the_dart_copy_of_the_fixture_is_identical(self) -> None:
        repo_root = Path(__file__).resolve().parents[3]
        theirs = repo_root / "test" / "fixtures" / "transcript_dedupe.json"
        self.assertTrue(theirs.exists(), f"missing Dart copy at {theirs}")
        self.assertEqual(self.path.read_bytes(), theirs.read_bytes())

    def test_the_window_floor_matches_the_device(self) -> None:
        self.assertEqual(self.fixture["window"], transcript._DUPLICATE_WINDOW)
        # Both sides widen it with the batch, so a 2000-row sync compares
        # against 4000 rows of history on either end.
        self.assertEqual(4000, transcript._duplicate_window(2000))
        self.assertEqual(self.fixture["window"], transcript._duplicate_window(1))

    def test_the_fixture_merges_the_way_the_device_merges_it(self) -> None:
        chat = "chat-fixture"
        for row in self.fixture["existing"]:
            transcript.append_message(
                chat,
                role=row["role"],
                content=row["content"],
                message_id=row["id"],
                created_at=row["created_at"],
            )

        transcript.sync_messages(chat, list(self.fixture["incoming"]))

        self.assertEqual(
            self.fixture["expectedIds"],
            [r["id"] for r in transcript.list_messages(chat)],
        )


if __name__ == "__main__":
    unittest.main()
