"""Filesystem layout under ~/.agentdock."""

from __future__ import annotations

import os
from pathlib import Path


def home() -> Path:
    return Path(os.path.expanduser("~")).resolve()


def agentdock_root() -> Path:
    return home() / ".agentdock"


def socket_path() -> Path:
    return agentdock_root() / "adsm.sock"


def endpoint_path() -> Path:
    """Windows only: loopback `{port, token}` for the daemon (see transport)."""
    return agentdock_root() / "adsm.endpoint"


def pid_path() -> Path:
    return agentdock_root() / "adsm.pid"


def log_path() -> Path:
    return agentdock_root() / "adsm.log"


def build_path() -> Path:
    """Digest of the payload AgentHorde uploaded, written by the upload script.

    `VERSION` only names a release, so two daemons both claiming 0.7.19 can be
    different code — four behaviour-only fixes shipped to no host that way.
    The app records the sha256 of exactly the bytes it wrote here, the daemon
    reports it back as `build`, and the next connect uploads whenever the two
    differ.
    """
    return agentdock_root() / "adsm.build"


def read_build(default: str = "") -> str:
    """The recorded build id, or [default] when the file is absent/unreadable.

    Absent means an install that predates the digest (or a hand-installed
    daemon): the app treats a build it does not recognise as stale and
    uploads, which is the safe direction.
    """
    try:
        raw = build_path().read_text(encoding="utf-8").strip()
    except OSError:
        return default
    # One line of hex; anything else is a corrupt file, not a build.
    token = raw.splitlines()[0].strip() if raw else ""
    if not token or len(token) > 128 or not all(
        c in "0123456789abcdefABCDEF" for c in token
    ):
        return default
    return token.lower()


def agents_dir() -> Path:
    return agentdock_root() / "agents"


def sessions_dir() -> Path:
    return agentdock_root() / "sessions"


def schedules_dir() -> Path:
    return agentdock_root() / "schedules"


def messages_dir() -> Path:
    return agentdock_root() / "messages"


def schedule_path(job_id: str) -> Path:
    safe = "".join(c for c in job_id if c.isalnum() or c in "-_")
    return schedules_dir() / f"{safe}.json"


def safe_chat_id(chat_id: str) -> str:
    return "".join(c for c in chat_id if c.isalnum() or c in "-_")


def session_dir(chat_id: str) -> Path:
    return sessions_dir() / safe_chat_id(chat_id)


def tmux_session_name(chat_id: str) -> str:
    safe = safe_chat_id(chat_id)
    return f"ad-{safe[:24]}"


def agent_record_path(chat_id: str) -> Path:
    return agents_dir() / f"{safe_chat_id(chat_id)}.json"


def ensure_layout() -> None:
    agentdock_root().mkdir(parents=True, exist_ok=True)
    agents_dir().mkdir(parents=True, exist_ok=True)
    sessions_dir().mkdir(parents=True, exist_ok=True)
    schedules_dir().mkdir(parents=True, exist_ok=True)
    messages_dir().mkdir(parents=True, exist_ok=True)
    # Restrict socket directory permissions.
    try:
        os.chmod(agentdock_root(), 0o700)
    except OSError:
        pass
