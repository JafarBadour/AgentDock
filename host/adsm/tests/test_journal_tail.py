"""What the tail does with a journal that shrinks, restarts, or outlived us.

Three separate incidents live here. The maintenance trimmer rewrites
`out.jsonl` in place, and a tail that read the shrink as a restart rewound to
0 and replayed the kept 2 MB as live ACP — every reply and tool card in a
long chat arrived twice. Attaching seeked straight to the end, so whatever
the agent wrote while the daemon was down was lost. And liveness was checked
on the journal's own 50 ms beat, forking `tmux has-session` twenty times a
second per open chat.
"""

from __future__ import annotations

import asyncio
import json
import os
import unittest
from unittest import mock

from adsm import paths, process_hygiene, transcript
from adsm.worker import Worker


class _Recorder:
    def __init__(self) -> None:
        self.events: list[dict] = []

    async def emit(self, payload: dict) -> int:
        self.events.append(payload)
        return len(self.events)

    async def set_status(self, _cid: str, _status: str, _error: str | None) -> None:
        return None

    def kinds(self) -> list[str]:
        return [e["kind"] for e in self.events]


def _worker(rec: _Recorder, chat_id: str) -> Worker:
    paths.ensure_layout()
    w = Worker(chat_id, emit=rec.emit, set_status=rec.set_status)
    w.dir.mkdir(parents=True, exist_ok=True)
    return w


def _acp_text(text: str) -> str:
    return json.dumps(
        {
            "method": "session/update",
            "params": {"update": {"sessionUpdate": "agent_message_chunk",
                                  "content": {"text": text}}},
        }
    )


class JournalTrimTest(unittest.IsolatedAsyncioTestCase):
    async def test_a_trim_moves_the_offset_down_not_back_to_zero(self) -> None:
        rec = _Recorder()
        w = _worker(rec, "chat-trim")
        journal = w.dir / "out.jsonl"
        journal.write_text("".join(f"{_acp_text('x' * 60)}\n" for _ in range(200)))
        before = journal.stat().st_size
        w._journal_pos = before

        removed = process_hygiene.trim_journal_file(
            journal, max_bytes=5_000, keep_bytes=2_000
        )
        self.assertGreater(removed, 0)
        w.note_journal_trimmed(removed)

        # Still parked at the end of the file, so nothing is replayed.
        self.assertEqual(journal.stat().st_size, w._journal_pos)

    async def test_a_shrink_nobody_announced_is_still_not_a_restart(self) -> None:
        rec = _Recorder()
        w = _worker(rec, "chat-shrink")
        journal = w.dir / "out.jsonl"
        journal.write_text(f"{_acp_text('hello')}\n")
        w._journal_pos = 10_000  # as if the trim had happened unseen

        with mock.patch.object(w, "_agent_alive_cheap", return_value=True):
            task = asyncio.create_task(w._tail_journal())
            await asyncio.sleep(0.15)
            task.cancel()
            await asyncio.gather(task, return_exceptions=True)

        self.assertEqual(journal.stat().st_size, w._journal_pos)
        self.assertEqual([], [k for k in rec.kinds() if k == "text"])

    async def test_an_emptied_journal_is_a_restart(self) -> None:
        rec = _Recorder()
        w = _worker(rec, "chat-restart")
        journal = w.dir / "out.jsonl"
        journal.write_text("")
        w._journal_pos = 10_000

        with mock.patch.object(w, "_agent_alive_cheap", return_value=True):
            task = asyncio.create_task(w._tail_journal())
            await asyncio.sleep(0.1)
            journal.write_text(f"{_acp_text('after restart')}\n")
            await asyncio.sleep(0.15)
            task.cancel()
            await asyncio.gather(task, return_exceptions=True)

        self.assertIn("text", rec.kinds())


class JournalPositionTest(unittest.IsolatedAsyncioTestCase):
    async def test_the_offset_survives_a_daemon_restart(self) -> None:
        rec = _Recorder()
        w = _worker(rec, "chat-pos")
        w._journal_pos = 4242
        w._save_journal_pos(force=True)

        fresh = _worker(_Recorder(), "chat-pos")
        self.assertEqual(4242, fresh._stored_journal_pos())

    async def test_a_backfilled_reply_reaches_the_transcript_not_the_devices(self) -> None:
        rec = _Recorder()
        w = _worker(rec, "chat-backfill")
        w._backfilling = True
        await w._handle_acp_line(_acp_text("written while we were down"))
        w._close_segment(dedupe=True)

        rows = transcript.list_messages("chat-backfill")
        self.assertEqual(
            ["written while we were down"], [r["content"] for r in rows]
        )
        # No live event: the turn it belonged to is over.
        self.assertEqual([], rec.kinds())

    async def test_a_replayed_permission_request_is_not_answered_again(self) -> None:
        rec = _Recorder()
        w = _worker(rec, "chat-backfill-perm")
        w._backfilling = True
        with mock.patch.object(w, "_write", new=mock.AsyncMock()) as write:
            await w._handle_acp_line(
                json.dumps(
                    {
                        "id": 5,
                        "method": "session/request_permission",
                        "params": {"title": "rm -rf"},
                    }
                )
            )
        write.assert_not_called()
        self.assertEqual([], rec.kinds())


class LivenessTest(unittest.IsolatedAsyncioTestCase):
    async def test_liveness_is_checked_at_most_every_five_seconds(self) -> None:
        rec = _Recorder()
        w = _worker(rec, "chat-live")
        with mock.patch.object(
            w, "_agent_alive_cheap", return_value=True
        ) as probe:
            for _ in range(50):
                await w._check_agent_alive()
        self.assertEqual(1, probe.call_count)

    async def test_the_pane_pid_answers_without_forking_tmux(self) -> None:
        rec = _Recorder()
        w = _worker(rec, "chat-pid")
        w._pane_pid = os.getpid()
        with mock.patch.object(process_hygiene, "tmux_pane_pid") as lookup:
            self.assertTrue(w._agent_alive_cheap())
        lookup.assert_not_called()

    async def test_a_dead_pane_pid_is_forgotten_and_retried(self) -> None:
        rec = _Recorder()
        w = _worker(rec, "chat-pid2")
        w._pane_pid = 2_147_483_600  # no such process
        with mock.patch.object(
            process_hygiene, "tmux_pane_pid", return_value=4242
        ) as lookup:
            self.assertTrue(w._agent_alive_cheap())
        lookup.assert_called_once()
        self.assertEqual(4242, w._pane_pid)


if __name__ == "__main__":
    unittest.main()
