"""Why an agent died has to be in the log.

Three call sites in [worker] and the daemon's own maintenance could all stop
a worker, and none of them wrote a line. Three agent deaths in one night on
2026-12-18 could only be narrowed down by elimination from file timestamps,
and one of them was never attributed at all.
"""

from __future__ import annotations

import unittest
from unittest import mock

from adsm import agent_launch


class KillReasonTest(unittest.TestCase):
    def test_every_kill_names_itself(self) -> None:
        with mock.patch.object(
            agent_launch.subprocess, "run"
        ), mock.patch.object(agent_launch.diag, "log") as log:
            agent_launch.kill_agent("chat-9", "ensure(forceNewSession)")
        line = log.call_args.args[0]
        self.assertIn("chat-9", line)
        self.assertIn("forceNewSession", line)

    def test_an_old_caller_still_logs(self) -> None:
        # The default keeps a stale caller from crashing; it must not read as
        # a successful attribution.
        with mock.patch.object(
            agent_launch.subprocess, "run"
        ), mock.patch.object(agent_launch.diag, "log") as log:
            agent_launch.kill_agent("chat-9")
        self.assertIn("unspecified", log.call_args.args[0])


if __name__ == "__main__":
    unittest.main()
