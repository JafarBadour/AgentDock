"""Daemon log lines, timestamped.

`~/.agentdock/adsm.log` is what the app shows when someone asks why their
agent disconnected, and an untimestamped line cannot answer "when" — which
is most of the question. The daemon's own prints go through here so every
line carries the moment it happened.

UTC with an explicit offset, so a log read from another timezone still sorts
and reads correctly. (A naive local stamp is what put assistant replies an
hour into the past in the transcript store; the same mistake is not worth
repeating in the log.)
"""

from __future__ import annotations

import os
from datetime import datetime, timezone
from pathlib import Path
from typing import Optional

from . import paths

# Nothing ever rotated `adsm.log`: the daemon appends to it for the life of
# the account, and the app reads its tail to answer "why did my agent
# disconnect?". Rolled by copy-then-truncate rather than rename, because the
# daemon's stdout is an already-open `O_APPEND` handle on that exact inode —
# renaming it would leave every later line in a file nobody looks at.
LOG_MAX_BYTES = 8 * 1024 * 1024
LOG_ARCHIVES = 3


def stamp() -> str:
    return datetime.now(timezone.utc).isoformat(timespec="seconds")


def log(message: str) -> None:
    """One timestamped line on stdout, flushed so a tail sees it at once."""
    print(f"{stamp()} {message}", flush=True)


def log_archive_dir() -> Path:
    return paths.agentdock_root() / "logs"


def roll_log_if_large(
    *,
    path: Optional[Path] = None,
    max_bytes: int = LOG_MAX_BYTES,
    keep: int = LOG_ARCHIVES,
) -> bool:
    """Archive and empty the daemon log once it passes [max_bytes]."""
    target = path or paths.log_path()
    try:
        size = target.stat().st_size
    except OSError:
        return False
    if size <= max_bytes:
        return False
    archives = log_archive_dir()
    try:
        archives.mkdir(parents=True, exist_ok=True)
        dest = archives / f"adsm-{datetime.now(timezone.utc):%Y%m%dT%H%M%SZ}.log"
        with target.open("rb") as src, dest.open("wb") as out:
            while True:
                chunk = src.read(1024 * 1024)
                if not chunk:
                    break
                out.write(chunk)
        os.truncate(target, 0)
    except OSError:
        return False
    old = sorted(archives.glob("adsm-*.log"))
    for stale in old[: max(0, len(old) - keep)]:
        try:
            stale.unlink()
        except OSError:
            pass
    return True
