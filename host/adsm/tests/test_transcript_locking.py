"""The host transcript has more than one writer, and always did.

The worker appends a streamed reply segment while `transcript.sync` from any
device rewrites the whole file: upsert read every row, the worker appended,
and `tmp.replace()` dropped what had just arrived. The reply simply vanished
from the host's copy. Nothing trimmed these files either — one real chat
reached 40 MB over 37k lines — nor `adsm.log`.
"""

from __future__ import annotations

import threading
import unittest
from datetime import datetime, timedelta, timezone

from adsm import diag, paths, transcript


class ConcurrentWriteTest(unittest.TestCase):
    def test_appends_survive_a_sync_running_beside_them(self) -> None:
        chat = "chat-race"
        appended: list[str] = []
        errors: list[BaseException] = []

        def _append() -> None:
            try:
                for i in range(40):
                    row = transcript.append_message(
                        chat, role="assistant", content=f"segment {i}"
                    )
                    appended.append(row["id"])
            except BaseException as e:  # noqa: BLE001
                errors.append(e)

        def _sync() -> None:
            try:
                for i in range(20):
                    transcript.upsert_messages(
                        chat,
                        [
                            {
                                "id": f"device-{i}",
                                "role": "user",
                                "content": f"from the phone {i}",
                                "created_at": transcript.now_iso(),
                            }
                        ],
                    )
            except BaseException as e:  # noqa: BLE001
                errors.append(e)

        threads = [threading.Thread(target=_append), threading.Thread(target=_sync)]
        for t in threads:
            t.start()
        for t in threads:
            t.join(30)

        self.assertEqual([], errors)
        ids = {row["id"] for row in transcript.list_messages(chat)}
        missing = [i for i in appended if i not in ids]
        self.assertEqual([], missing, "a streamed segment was rewritten away")
        self.assertEqual(40, len(appended))

    def test_the_lock_is_a_sidecar_so_a_rewrite_cannot_drop_it(self) -> None:
        chat = "chat-lockfile"
        transcript.append_message(chat, role="user", content="hi")
        self.assertNotEqual(
            transcript.lock_path(chat), transcript.messages_path(chat)
        )


class RetentionTest(unittest.TestCase):
    def test_old_rows_are_moved_to_the_archive_never_deleted(self) -> None:
        chat = "chat-roll"
        now = datetime.now(timezone.utc)
        for i in range(10):
            transcript.append_message(
                chat,
                role="assistant",
                content=f"ancient {i}",
                created_at=(now - timedelta(days=90 + i)).isoformat(),
            )
        for i in range(3):
            transcript.append_message(
                chat,
                role="assistant",
                content=f"recent {i}",
                created_at=(now - timedelta(hours=i)).isoformat(),
            )

        moved = transcript.roll_messages_if_large(
            chat, max_bytes=100, keep_days=30, now=now
        )
        self.assertEqual(10, moved)

        kept = [r["content"] for r in transcript.list_messages(chat)]
        self.assertEqual(["recent 2", "recent 1", "recent 0"], kept)

        archives = list(transcript.archive_dir().glob(f"{chat}-*.jsonl"))
        self.assertEqual(1, len(archives))
        self.assertEqual(
            10, len(archives[0].read_text(encoding="utf-8").strip().splitlines())
        )

    def test_a_big_but_recent_transcript_is_left_alone(self) -> None:
        chat = "chat-recent"
        now = datetime.now(timezone.utc)
        for i in range(20):
            transcript.append_message(
                chat, role="assistant", content=f"today {i}", created_at=now.isoformat()
            )
        # Over the size cap, but losing the live window would be worse.
        self.assertEqual(
            0,
            transcript.roll_messages_if_large(
                chat, max_bytes=10, keep_days=30, now=now
            ),
        )
        self.assertEqual(20, len(transcript.list_messages(chat)))

    def test_a_small_transcript_is_not_touched(self) -> None:
        chat = "chat-small"
        transcript.append_message(chat, role="user", content="hi")
        self.assertEqual(0, transcript.roll_messages_if_large(chat))


class LogRotationTest(unittest.TestCase):
    def test_the_daemon_log_is_archived_and_emptied_in_place(self) -> None:
        paths.ensure_layout()
        log = paths.log_path()
        log.write_text("x" * 5_000, encoding="utf-8")

        self.assertTrue(diag.roll_log_if_large(max_bytes=1_000))

        # Truncated rather than renamed: the daemon's stdout is an open
        # O_APPEND handle on this inode and has to keep working.
        self.assertTrue(log.exists())
        self.assertEqual(0, log.stat().st_size)
        archives = list(diag.log_archive_dir().glob("adsm-*.log"))
        self.assertEqual(1, len(archives))
        self.assertEqual(5_000, archives[0].stat().st_size)

    def test_a_small_log_is_left_alone(self) -> None:
        paths.ensure_layout()
        paths.log_path().write_text("short\n", encoding="utf-8")
        self.assertFalse(diag.roll_log_if_large(max_bytes=1_000))


if __name__ == "__main__":
    unittest.main()
