"""NDJSON request / response / event framing for ADSM."""

from __future__ import annotations

import base64
import json
from typing import Any, Mapping, Optional

# The release this daemon's source calls itself. It is no longer what decides
# whether a host gets new code — the app compares a content digest of the
# uploaded files (`build`, see paths.build_path) — so this names a release for
# humans: logs, the "host has 0.7.x" message, and the handful of app-side
# feature gates that must reason about daemons older than the digest scheme.
VERSION = "0.7.20"

# Wire-format generation. Bump only for a genuine protocol break: NDJSON
# framing, `rpc.chunk` assembly, or a field whose meaning flips under an old
# reader. New methods and new reply fields are backward compatible and need no
# bump — the digest already guarantees the daemon gets replaced. Daemons that
# predate this constant report no `wire`, which the app reads as 1.
WIRE = 2

# asyncio StreamReader.readline default is 64 KiB. Prompts with images and
# transcript.sync payloads routinely exceed that and used to kill the client
# with LimitOverrunError — which looks like the agent "dying" mid-send.
STREAM_LIMIT = 16 * 1024 * 1024

# Phone splits oversized RPCs into `rpc.chunk` lines under this size so SSH /
# stdio bridges and older readers never see a giant single line.
CHUNK_SOFT_LIMIT = 48 * 1024
CHUNK_METHOD = "rpc.chunk"

# Host-authored transcript rows (role "system") the app shows as a notice
# rather than folding into the agent's thinking. Mirrored in Dart as
# HostNoticeMessage.marker.
NOTICE_MARKER = "<!--agentdock-notice-->"


def encode(obj: Mapping[str, Any]) -> bytes:
    return (json.dumps(obj, ensure_ascii=False, separators=(",", ":")) + "\n").encode(
        "utf-8"
    )


def decode_line(line: str) -> Optional[dict[str, Any]]:
    line = line.strip()
    if not line:
        return None
    data = json.loads(line)
    if not isinstance(data, dict):
        raise ValueError("ADSM message must be a JSON object")
    return data


def assemble_chunk_payload(parts: list[str], encoding: str = "base64") -> dict[str, Any]:
    """Join `rpc.chunk` data parts back into the original request object."""
    blob = "".join(parts)
    if encoding == "base64":
        raw = base64.b64decode(blob.encode("ascii"))
        text = raw.decode("utf-8")
    elif encoding in ("utf-8", "plain", ""):
        text = blob
    else:
        raise ValueError(f"unsupported rpc.chunk encoding: {encoding}")
    msg = decode_line(text)
    if msg is None:
        raise ValueError("empty reassembled rpc.chunk payload")
    return msg


# Stable machine-readable reasons, carried in the JSON-RPC error `data.code`.
#
# The app classifies daemon failures by matching English prose today ("already
# running a turn", "Session not found"), so any reworded message silently
# changed behaviour on every device that had not been updated with it. The
# message text is deliberately left untouched — these are additive, and the
# app's substring fallback keeps working until it switches over.
ERR_TURN_IN_PROGRESS = "turn_in_progress"
ERR_TURN_STALLED = "turn_stalled"
ERR_SESSION_NOT_FOUND = "session_not_found"
ERR_DUPLICATE_PROMPT = "duplicate_prompt"
ERR_UNKNOWN_CHAT = "unknown_chat"
ERR_INVALID_PARAMS = "invalid_params"
ERR_AGENT_UNREACHABLE = "agent_unreachable"
ERR_INTERNAL = "internal"


class CodedError(RuntimeError):
    """A daemon error that names its own reason.

    Raised where the reason is known at the throw site; everything else is
    classified from the message by [error_code] so an old call site still
    produces a usable code.
    """

    def __init__(self, message: str, *, code: str) -> None:
        super().__init__(message)
        self.code = code


def error_code(exc: BaseException) -> str:
    """The stable `data.code` for [exc]."""
    declared = getattr(exc, "code", None)
    if isinstance(declared, str) and declared:
        return declared
    text = str(exc).lower()
    if "already running a turn" in text:
        return ERR_TURN_IN_PROGRESS
    if "session not ready" in text or "session not found" in text:
        return ERR_SESSION_NOT_FOUND
    if "unknown chatid" in text:
        return ERR_UNKNOWN_CHAT
    if "fifo not attached" in text or "agent fifo recycled" in text:
        return ERR_AGENT_UNREACHABLE
    if isinstance(exc, (ValueError, TypeError, KeyError)):
        return ERR_INVALID_PARAMS
    return ERR_INTERNAL


def ok(req_id: Any, result: Any = None) -> dict[str, Any]:
    return {"id": req_id, "result": result if result is not None else {}}


def err(req_id: Any, code: int, message: str, data: Any = None) -> dict[str, Any]:
    body: dict[str, Any] = {"code": code, "message": message}
    if data is not None:
        body["data"] = data
    return {"id": req_id, "error": body}


def event(chat_id: str, seq: int, kind: str, **payload: Any) -> dict[str, Any]:
    params: dict[str, Any] = {"chatId": chat_id, "seq": seq, "kind": kind}
    params.update(payload)
    return {"method": "event", "params": params}


# Agent status values (authoritative on the host).
STATUS_STARTING = "starting"
STATUS_IDLE = "idle"
STATUS_RUNNING = "running"
STATUS_WAITING_PERMISSION = "waiting_permission"
STATUS_DEAD = "dead"
STATUS_ERROR = "error"
