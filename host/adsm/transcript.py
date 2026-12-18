"""Durable UI transcript under ~/.agentdock/messages/<chatId>.jsonl."""

from __future__ import annotations

import json
import uuid
from datetime import datetime, timezone
from pathlib import Path
from typing import Any, Optional

from . import paths


def messages_dir() -> Path:
    return paths.agentdock_root() / "messages"


def messages_path(chat_id: str) -> Path:
    return messages_dir() / f"{paths.safe_chat_id(chat_id)}.jsonl"


def ensure_messages_dir() -> None:
    messages_dir().mkdir(parents=True, exist_ok=True)


# How far back `upsert_messages` looks for a repeated body. Matches the
# `duplicateWindow` floor in app_database.dart so both sides agree on what
# counts as the same turn arriving twice.
_DUPLICATE_WINDOW = 1_800


def now_iso() -> str:
    return datetime.now(timezone.utc).isoformat()


_now_iso = now_iso


def sort_instant(created: Any) -> datetime:
    """When a message actually happened, for ordering.

    Transcripts carry three shapes of `created_at` at once: UTC with `Z` from
    the app, UTC with `+00:00` from here, and naive local time from the app's
    own `DateTime.now()`. Sorting those as strings put every UTC-stamped
    message a whole timezone behind the naive ones, so on a CET host the
    agent's reply sorted an hour into the past and landed over a hundred rows
    below the tool output of its own turn — the answer never appeared at the
    bottom of the chat.

    A naive stamp has lost the offset it was written with; reading it as local
    time is the best guess left, and is what makes the two populations line up.
    """
    text = str(created or "").strip()
    if not text:
        return datetime.min.replace(tzinfo=timezone.utc)
    try:
        parsed = datetime.fromisoformat(text.replace("Z", "+00:00"))
    except ValueError:
        return datetime.min.replace(tzinfo=timezone.utc)
    if parsed.tzinfo is None:
        parsed = parsed.astimezone()
    return parsed.astimezone(timezone.utc)


def _sort_key(row: dict[str, Any]) -> tuple[datetime, str]:
    return (sort_instant(row.get("created_at")), str(row.get("id")))


def _normalize(row: dict[str, Any], chat_id: str) -> Optional[dict[str, Any]]:
    msg_id = str(row.get("id") or "").strip()
    role = str(row.get("role") or "").strip()
    content = row.get("content")
    if not msg_id or not role or content is None:
        return None
    # Canonical UTC on the way in, so the store stops accumulating shapes
    # that only a parser can compare.
    created = sort_instant(
        row.get("created_at") or row.get("createdAt") or _now_iso()
    ).isoformat()
    return {
        "id": msg_id,
        "chat_id": str(row.get("chat_id") or row.get("chatId") or chat_id),
        "role": role,
        "content": str(content),
        "created_at": created,
    }


def list_messages(chat_id: str) -> list[dict[str, Any]]:
    """Return deduped messages (longest content wins per id), sorted by time."""
    path = messages_path(chat_id)
    if not path.exists():
        return []
    by_id: dict[str, dict[str, Any]] = {}
    try:
        for line in path.read_text(encoding="utf-8").splitlines():
            line = line.strip()
            if not line:
                continue
            try:
                raw = json.loads(line)
            except json.JSONDecodeError:
                continue
            if not isinstance(raw, dict):
                continue
            row = _normalize(raw, chat_id)
            if row is None:
                continue
            prev = by_id.get(row["id"])
            if prev is None or len(row["content"]) >= len(prev["content"]):
                by_id[row["id"]] = row
    except OSError:
        return []
    out = list(by_id.values())
    out.sort(key=_sort_key)
    return out


def _message_bytes(row: dict[str, Any]) -> int:
    """UTF-8 content size + small fixed overhead (matches Dart budget helper)."""
    content = str(row.get("content") or "")
    return len(content.encode("utf-8")) + 64


message_bytes = _message_bytes


def message_index(chat_id: str, *, limit: int = 1000) -> dict[str, Any]:
    """Return the ids this store holds, newest [limit], without bodies.

    A reconnecting device needs to know *which* turns it is missing before it
    can ask for them. Answering that with `pull_messages` means shipping whole
    tool payloads — hundreds of KB — just to compare keys, so the device used
    to settle for whatever fit in the byte budget and silently dropped
    anything older. This carries id, role and timestamp only, so the diff is
    cheap enough to run on every connect.

    Streamed rather than built on `list_messages`: this chat's own transcript
    is 40 MB over 37k lines, and materialising every body to return a list of
    keys peaked the daemon at ~570 MB. Each line's content is measured and
    dropped in the same step, so the footprint is one row at a time plus the
    key table.
    """
    path = messages_path(chat_id)
    limit = max(1, min(int(limit), 20000))
    if not path.exists():
        return {"ids": [], "total": 0, "hasMore": False}
    by_id: dict[str, dict[str, Any]] = {}
    try:
        with path.open(encoding="utf-8") as fh:
            for line in fh:
                line = line.strip()
                if not line:
                    continue
                try:
                    raw = json.loads(line)
                except json.JSONDecodeError:
                    continue
                if not isinstance(raw, dict):
                    continue
                row = _normalize(raw, chat_id)
                if row is None:
                    continue
                size = _message_bytes(row)
                prev = by_id.get(row["id"])
                # `list_messages` keeps the longest body per id, so the size
                # reported here has to come from that same winner.
                if prev is not None and prev["bytes"] > size:
                    continue
                by_id[row["id"]] = {
                    "id": row["id"],
                    "role": row["role"],
                    "createdAt": row["created_at"],
                    "bytes": size,
                }
    except OSError:
        return {"ids": [], "total": 0, "hasMore": False}
    ordered = sorted(
        by_id.values(),
        key=lambda r: (sort_instant(r["createdAt"]), r["id"]),
    )
    window = ordered[-limit:]
    return {
        "ids": window,
        "total": len(ordered),
        "hasMore": len(ordered) > len(window),
    }


def get_messages(chat_id: str, ids: list[str]) -> list[dict[str, Any]]:
    """Return full rows for [ids], chronological. Unknown ids are skipped."""
    wanted = {str(i).strip() for i in ids if str(i).strip()}
    if not wanted:
        return []
    return [row for row in list_messages(chat_id) if row["id"] in wanted]


def pull_messages(
    chat_id: str,
    *,
    limit: int = 900,
    max_bytes: int = 0,
    before_id: Optional[str] = None,
) -> dict[str, Any]:
    """Return a chronological slice for the UI working set.

    - Default: last [limit] messages (legacy count mode).
    - [max_bytes] > 0: last ~N UTF-8 bytes of content (at least one message).
    - [before_id]: only messages strictly older than that id, then apply the
      same limit/byte budget (for "load another MB" pagination).
    """
    messages = list_messages(chat_id)
    if before_id:
        pivot = next(
            (i for i, m in enumerate(messages) if m.get("id") == before_id),
            -1,
        )
        # pivot 0 → before_id is already the oldest, so nothing precedes it.
        # pivot -1 → the caller is showing something this store has never seen
        # (a live segment, or a device-only row), so everything here is older
        # than the view. Returning [] for that case ended pagination early and
        # reported an empty archive that was not empty.
        if pivot == 0:
            messages = []
        elif pivot > 0:
            messages = messages[:pivot]

    if max_bytes > 0:
        selected: list[dict[str, Any]] = []
        used = 0
        for row in reversed(messages):
            size = _message_bytes(row)
            if selected and used + size > max_bytes:
                break
            selected.append(row)
            used += size
        selected.reverse()
        older_remaining = 0
        if selected:
            first_id = selected[0].get("id")
            for row in messages:
                if row.get("id") == first_id:
                    break
                older_remaining += 1
        else:
            older_remaining = len(messages)
        return {
            "messages": selected,
            "hasMore": older_remaining > 0,
            "bytes": used,
            "oldestId": selected[0]["id"] if selected else None,
            "newestId": selected[-1]["id"] if selected else None,
        }

    limit = max(1, min(int(limit), 5000))
    sliced = messages[-limit:]
    return {
        "messages": sliced,
        "hasMore": len(messages) > len(sliced),
        "bytes": sum(_message_bytes(m) for m in sliced),
        "oldestId": sliced[0]["id"] if sliced else None,
        "newestId": sliced[-1]["id"] if sliced else None,
    }


def append_message(
    chat_id: str,
    *,
    role: str,
    content: str,
    message_id: Optional[str] = None,
    created_at: Optional[str] = None,
) -> dict[str, Any]:
    ensure_messages_dir()
    row = {
        "id": message_id or str(uuid.uuid4()),
        "chat_id": chat_id,
        "role": role,
        "content": content,
        "created_at": created_at or _now_iso(),
    }
    path = messages_path(chat_id)
    with path.open("a", encoding="utf-8") as fh:
        fh.write(json.dumps(row, ensure_ascii=False) + "\n")
    return row


def upsert_messages(chat_id: str, messages: list[dict[str, Any]]) -> int:
    """Merge [messages] into the host file (id keyed, longer body wins).

    Keying on id alone was not enough. A device that stores a streamed
    segment under a locally minted id pushes a row the host already holds
    under its own deterministic id, so every sync appended another copy of
    the history — in one real chat 3742 of 6418 rows were re-imports, which
    then crowded the user's turns out of the replayed context window. Repeat
    bodies are therefore dropped the way `mergeMessages` already drops them
    on the device, within the same bounded window so a genuine repeat later
    in a long chat still lands.
    """
    ensure_messages_dir()
    current = list_messages(chat_id)
    existing = {m["id"]: m for m in current}
    # User turns carry a stable id minted once, and "yes"/"go on" recur in
    # normal use, so only agent-side rows are matched by body.
    recent_bodies = {
        (m["role"], m["content"])
        for m in current[-_DUPLICATE_WINDOW:]
        if m["role"] != "user"
    }
    changed = 0
    for raw in messages:
        if not isinstance(raw, dict):
            continue
        row = _normalize(raw, chat_id)
        if row is None:
            continue
        prev = existing.get(row["id"])
        if prev is None:
            body = (row["role"], row["content"])
            if row["role"] != "user":
                if body in recent_bodies:
                    continue
                recent_bodies.add(body)
            existing[row["id"]] = row
            changed += 1
        elif len(row["content"]) > len(prev["content"]):
            existing[row["id"]] = row
            changed += 1
    if changed == 0 and messages:
        # Still rewrite if file was corrupt/empty but we had rows — cheap path.
        pass
    path = messages_path(chat_id)
    ordered = sorted(existing.values(), key=_sort_key)
    tmp = path.with_suffix(".jsonl.tmp")
    with tmp.open("w", encoding="utf-8") as fh:
        for row in ordered:
            fh.write(json.dumps(row, ensure_ascii=False) + "\n")
    tmp.replace(path)
    return changed


def clear_messages(chat_id: str) -> bool:
    path = messages_path(chat_id)
    if path.exists():
        path.unlink(missing_ok=True)
        return True
    return False


def fork_messages(
    src_chat_id: str,
    dst_chat_id: str,
    *,
    through_id: Optional[str] = None,
) -> list[dict[str, Any]]:
    """Copy [src_chat_id]'s durable transcript onto [dst_chat_id].

    Message ids are regenerated: an id is unique per device database, not per
    chat, so reusing them would collide with the source's rows once the fork
    syncs back. Timestamps are kept, so the fork reads in the original order.

    [through_id] forks the conversation up to and including that message,
    leaving anything after it behind.
    """
    rows = list_messages(src_chat_id)
    if through_id:
        cut = next(
            (i for i, m in enumerate(rows) if m.get("id") == through_id), -1
        )
        if cut >= 0:
            rows = rows[: cut + 1]
    forked = [
        {
            "id": str(uuid.uuid4()),
            "chat_id": dst_chat_id,
            "role": row["role"],
            "content": row["content"],
            "created_at": row["created_at"],
        }
        for row in rows
    ]
    ensure_messages_dir()
    path = messages_path(dst_chat_id)
    tmp = path.with_suffix(".jsonl.tmp")
    with tmp.open("w", encoding="utf-8") as fh:
        for row in forked:
            fh.write(json.dumps(row, ensure_ascii=False) + "\n")
    tmp.replace(path)
    return forked
