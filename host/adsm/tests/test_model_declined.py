"""A model the agent will not move to must be asked for once, not forever.

`session/set_config_option` can answer success and still report a different
`currentValue` — the switch was accepted and dropped. The host wrote the
agent's answer into the catalog but kept the device's choice in
`desired_model`, so every reconnect saw a mismatch and asked again. On this
Mac `desired_model` read `claude-fable-5-1[1m]` against a catalog of
`default` for a whole day, and on an adapter without the model RPCs that
mismatch is a relaunch each time.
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


class DeclinedModelTest(unittest.TestCase):
    def setUp(self) -> None:
        paths.ensure_layout()
        self.w = Worker("chat-model", emit=_emit, set_status=_set_status)
        self.w.provider = "claude"
        self.w.acp_session_id = "sess-1"
        self.w.dir.mkdir(parents=True, exist_ok=True)

    def _set_model_returning(self, current: str) -> None:
        reply = {
            "configOptions": [
                {
                    "id": "model",
                    "currentValue": current,
                    "options": [
                        {"value": "default", "name": "Default"},
                        {"value": "claude-fable-5-1[1m]", "name": "Fable"},
                    ],
                }
            ]
        }
        with mock.patch.object(
            self.w, "_request", new=mock.AsyncMock(return_value=reply)
        ):
            asyncio.run(self.w.set_model("claude-fable-5-1[1m]"))

    def test_a_dropped_switch_is_remembered(self) -> None:
        self._set_model_returning("default")
        self.assertEqual("default", self.w.model_id)
        self.assertTrue(self.w.model_switch_is_futile("claude-fable-5-1[1m]"))
        self.assertIn("not applied", self.w.last_error or "")

    def test_only_that_model_is_given_up_on(self) -> None:
        self._set_model_returning("default")
        self.assertFalse(self.w.model_switch_is_futile("sonnet"))
        self.assertFalse(self.w.model_switch_is_futile(None))

    def test_a_switch_that_takes_clears_the_memo(self) -> None:
        self._set_model_returning("default")
        self._set_model_returning("claude-fable-5-1[1m]")
        self.assertEqual("claude-fable-5-1[1m]", self.w.model_id)
        self.assertFalse(self.w.model_switch_is_futile("claude-fable-5-1[1m]"))

    def test_the_memo_survives_a_daemon_restart(self) -> None:
        self._set_model_returning("default")
        fresh = Worker("chat-model", emit=_emit, set_status=_set_status)
        fresh._restore_catalog()
        self.assertTrue(fresh.model_switch_is_futile("claude-fable-5-1[1m]"))

    def test_an_explicit_pick_is_still_honoured(self) -> None:
        # The memo only gates the reconnect re-apply. Someone tapping the
        # model picker gets a real attempt, and a working one clears it.
        self._set_model_returning("default")
        self._set_model_returning("claude-fable-5-1[1m]")
        self.assertIsNone(self.w._declined_model_id)


if __name__ == "__main__":
    unittest.main()
