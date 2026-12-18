"""A stop must cost a restart, not the conversation.

Claude ACP stops answering on a session id after `session/cancel`, so the
host has to re-open one before the next prompt. It used to delete the stored
id at the same time, which turned that re-open into `session/new` with
`resume=none`: the agent came back with no memory of anything it had done,
and the device saw a "previous session ended" preamble instead of its work.
One chat on 2026-12-18 had minted 72 sessions that way, every one of them
blank, while its `session/load` calls worked fine whenever they were tried.
"""

from __future__ import annotations

import asyncio
import unittest
from unittest import mock

from adsm import paths
from adsm.worker import Worker


async def _set_status(_cid: str, _st: str, _err: str | None) -> None:
    return None


async def _emit(_payload: dict) -> int:
    return 1


class CancelKeepsSessionTest(unittest.TestCase):
    def setUp(self) -> None:
        paths.ensure_layout()
        self.w = Worker("chat-cancel", emit=_emit, set_status=_set_status)
        self.w.provider = "claude"
        self.w.load_session = True
        self.w.acp_session_id = "sess-live"
        self.w.dir.mkdir(parents=True, exist_ok=True)
        (self.w.dir / "acp_session_id").write_text("sess-live", encoding="utf-8")

    def test_cancel_keeps_the_id_on_disk(self) -> None:
        with mock.patch.object(
            self.w, "_request", new=mock.AsyncMock(return_value={})
        ):
            asyncio.run(self.w.cancel())
        # The live binding is released so the next prompt re-opens...
        self.assertIsNone(self.w.acp_session_id)
        # ...but the id it should re-open is still there.
        self.assertEqual("sess-live", self.w._stored_acp_session_id())

    def test_next_prompt_resumes_that_id(self) -> None:
        self.w.acp_session_id = None
        opened: list[str | None] = []

        async def _open(*, mcp_servers: list, resume_session_id: str | None) -> None:
            opened.append(resume_session_id)
            self.w.acp_session_id = resume_session_id or "sess-new"

        with mock.patch.object(
            self.w, "_tmux_alive", return_value=True
        ), mock.patch.object(
            self.w, "_initialize", new=mock.AsyncMock()
        ), mock.patch.object(
            self.w, "_open_session", new=_open
        ):
            self.w._input = object()  # transport already attached
            asyncio.run(self.w._ensure_acp_session())

        self.assertEqual(["sess-live"], opened)
        self.assertEqual("sess-live", self.w.acp_session_id)

    def test_a_blank_session_is_the_fallback_not_the_default(self) -> None:
        # Nothing stored (first ever turn) — then session/new is correct.
        (self.w.dir / "acp_session_id").unlink()
        self.w.acp_session_id = None
        opened: list[str | None] = []

        async def _open(*, mcp_servers: list, resume_session_id: str | None) -> None:
            opened.append(resume_session_id)
            self.w.acp_session_id = "sess-new"

        with mock.patch.object(
            self.w, "_tmux_alive", return_value=True
        ), mock.patch.object(
            self.w, "_initialize", new=mock.AsyncMock()
        ), mock.patch.object(
            self.w, "_open_session", new=_open
        ):
            self.w._input = object()
            asyncio.run(self.w._ensure_acp_session())

        self.assertEqual([None], opened)

    def test_open_session_prefers_load_and_falls_back(self) -> None:
        # [_open_session] is what makes the fallback safe: a stored id that
        # genuinely cannot be loaded still ends in a usable session.
        calls: list[str] = []

        async def _load(session_id: str, _mcp: list) -> None:
            calls.append(f"load:{session_id}")
            raise RuntimeError("Resource not found")

        async def _new(_mcp: list) -> None:
            calls.append("new")

        with mock.patch.object(self.w, "_load_session", new=_load), (
            mock.patch.object(self.w, "_new_session", new=_new)
        ):
            asyncio.run(
                self.w._open_session(mcp_servers=[], resume_session_id="sess-live")
            )

        self.assertEqual(["load:sess-live", "new"], calls)

    def test_a_non_claude_cancel_keeps_its_live_session(self) -> None:
        self.w.provider = "cursor"
        with mock.patch.object(
            self.w, "_request", new=mock.AsyncMock(return_value={})
        ):
            asyncio.run(self.w.cancel())
        self.assertEqual("sess-live", self.w.acp_session_id)


if __name__ == "__main__":
    unittest.main()
