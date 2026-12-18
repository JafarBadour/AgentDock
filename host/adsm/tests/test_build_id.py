"""The daemon reports the build AgentHorde recorded, not its own VERSION.

`VERSION` only names a release. Two daemons both answering "0.7.19" can be
different code, which is how all four of 2026-12-18's behaviour-only fixes
reached hosts that were judged up to date and received none of them. The app
now writes the sha256 of exactly the bytes it uploaded to
`~/.agentdock/adsm.build`, and uploads again whenever what the host reports
back differs — so what `ping` and `daemon.status` put in `build` is the whole
deployment gate.
"""

from __future__ import annotations

import json
import unittest

from adsm import paths, protocol
from adsm.daemon import Daemon

DIGEST = "7685c2951df2287f2dcab333cda2b4a41721e268236802ca5615b642ffe8c93c"


class _Writer:
    def __init__(self) -> None:
        self.lines: list[dict] = []

    def write(self, raw: bytes) -> None:
        for line in raw.decode("utf-8").splitlines():
            if line.strip():
                self.lines.append(json.loads(line))

    async def drain(self) -> None:
        return None

    def close(self) -> None:
        return None

    async def wait_closed(self) -> None:
        return None

    def result(self) -> dict:
        return self.lines[-1]["result"]


class BuildIdTest(unittest.IsolatedAsyncioTestCase):
    def _write_build(self, text: str) -> None:
        paths.ensure_layout()
        paths.build_path().write_text(text, encoding="utf-8")

    async def _report(self, method: str) -> dict:
        daemon = Daemon()
        writer = _Writer()
        await daemon._dispatch({"id": 1, "method": method, "params": {}}, writer)
        return writer.result()

    async def test_ping_reports_the_recorded_build(self) -> None:
        self._write_build(DIGEST + "\n")
        result = await self._report("ping")
        self.assertEqual(result["build"], DIGEST)
        # The release string stays, because the human-facing message still
        # wants "host has 0.7.x, this app needs 0.7.y".
        self.assertEqual(result["version"], protocol.VERSION)
        self.assertEqual(result["wire"], protocol.WIRE)

    async def test_status_reports_the_recorded_build(self) -> None:
        self._write_build(DIGEST)
        result = await self._report("daemon.status")
        self.assertEqual(result["build"], DIGEST)
        self.assertEqual(result["version"], protocol.VERSION)
        self.assertEqual(result["wire"], protocol.WIRE)

    async def test_missing_build_falls_back_to_version(self) -> None:
        # A host installed by scripts/install-adsm.sh, or before the digest
        # existed. The app does not recognise a version string as one of its
        # digests, so it uploads — which is the safe direction.
        self.assertFalse(paths.build_path().exists())
        result = await self._report("ping")
        self.assertEqual(result["build"], protocol.VERSION)

    async def test_corrupt_build_file_falls_back(self) -> None:
        # A half-written upload must not look like a valid build; anything
        # that is not a single hex token is treated as absent.
        self._write_build("not a digest\n")
        self.assertEqual(paths.read_build("fallback"), "fallback")
        self._write_build("")
        self.assertEqual(paths.read_build("fallback"), "fallback")
        self._write_build("A" * 200)
        self.assertEqual(paths.read_build("fallback"), "fallback")

    async def test_build_is_read_once_at_startup(self) -> None:
        # The upload rewrites the file and restarts the daemon, so re-reading
        # per request could only ever report code that is not running.
        self._write_build(DIGEST)
        daemon = Daemon()
        self._write_build("0" * 64)
        writer = _Writer()
        await daemon._dispatch({"id": 1, "method": "ping", "params": {}}, writer)
        self.assertEqual(writer.result()["build"], DIGEST)

    async def test_build_file_is_case_normalised(self) -> None:
        self._write_build(DIGEST.upper())
        self.assertEqual(paths.read_build(), DIGEST)


if __name__ == "__main__":
    unittest.main()
