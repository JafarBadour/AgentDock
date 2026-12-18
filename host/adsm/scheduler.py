"""Host-side schedule persistence and ticker for ADSM."""

from __future__ import annotations

import json
import re
from datetime import datetime, timedelta, timezone, tzinfo
from pathlib import Path
from typing import Any, Optional

from . import diag, paths

DONE_YES_RE = re.compile(r"DONE\s*:\s*yes", re.IGNORECASE)
DONE_NO_RE = re.compile(r"DONE\s*:\s*no", re.IGNORECASE)

# The shapes a schedule can have. Anything else used to be stored happily and
# then never fire, because [compute_next_run] returned None for it.
KINDS = ("once", "interval", "daily", "weekly")

# How long one job may hold the ticker. The turn itself gives up earlier on
# real silence (see Worker's activity-based wait); this is the backstop that
# keeps one stuck chat from starving every other automation on the host.
JOB_TURN_TIMEOUT_SECONDS = 2 * 3600.0


def _now() -> datetime:
    return datetime.now(timezone.utc)


def _parse_dt(value: Any) -> Optional[datetime]:
    if value is None:
        return None
    if isinstance(value, datetime):
        dt = value
    else:
        try:
            dt = datetime.fromisoformat(str(value).replace("Z", "+00:00"))
        except ValueError:
            return None
    if dt.tzinfo is None:
        dt = dt.replace(tzinfo=timezone.utc)
    return dt.astimezone(timezone.utc)


def _fmt_dt(dt: Optional[datetime]) -> Optional[str]:
    if dt is None:
        return None
    return dt.astimezone(timezone.utc).isoformat()


def list_jobs() -> list[dict[str, Any]]:
    paths.ensure_layout()
    out: list[dict[str, Any]] = []
    for p in sorted(paths.schedules_dir().glob("*.json")):
        try:
            data = json.loads(p.read_text(encoding="utf-8"))
            if isinstance(data, dict) and data.get("id"):
                out.append(data)
        except (OSError, json.JSONDecodeError):
            continue
    out.sort(key=lambda j: (j.get("number") or 0, str(j.get("id") or "")))
    return out


def load_job(job_id: str) -> Optional[dict[str, Any]]:
    p = paths.schedule_path(job_id)
    if not p.exists():
        return None
    try:
        data = json.loads(p.read_text(encoding="utf-8"))
        return data if isinstance(data, dict) else None
    except (OSError, json.JSONDecodeError):
        return None


def job_zone(job: dict[str, Any]) -> Optional[tzinfo]:
    """The zone a daily/weekly job's wall-clock time is written in.

    The app sends an IANA name in `timeZone`; without one the host's own
    local zone is the only guess available, which is why a schedule set on a
    phone in Amsterdam fired at the host's 09:00 in Zurich — close enough to
    look right and wrong twice a year. None means "host local".
    """
    name = str(job.get("timeZone") or job.get("timezone") or "").strip()
    if not name:
        return None
    try:
        from zoneinfo import ZoneInfo

        return ZoneInfo(name)
    except Exception as e:  # noqa: BLE001 — unknown zone, no tzdata, …
        diag.log(f"ADSM schedule: unusable timeZone {name!r} ({e}) — using host local")
        return None


def _wall_clock(dt: datetime, zone: Optional[tzinfo]) -> datetime:
    """[dt] as a naive wall-clock reading in [zone] (None = host local).

    Daily and weekly times are wall-clock promises ("09:00"), so the
    arithmetic has to happen on the wall clock and be converted once at the
    end. Doing it on an aware datetime instead carried a *fixed* offset
    across the day boundary — `astimezone()` with no zone hands back the
    offset in force right now — so the first run after a DST change landed an
    hour out.
    """
    return (dt.astimezone(zone) if zone is not None else dt.astimezone()).replace(
        tzinfo=None
    )


def _from_wall_clock(wall: datetime, zone: Optional[tzinfo]) -> datetime:
    """A naive wall-clock time in [zone] (None = host local), as UTC."""
    if zone is None:
        # A naive datetime is interpreted as host local time, by the OS,
        # with that date's real offset.
        return wall.astimezone(timezone.utc)
    return wall.replace(tzinfo=zone).astimezone(timezone.utc)


def normalize_job(job: dict[str, Any]) -> dict[str, Any]:
    """Validate and canonicalise a schedule as the app sent it."""
    out = dict(job)
    kind = str(out.get("kind") or "once").strip().lower()
    if kind not in KINDS:
        raise ValueError(
            f"unknown schedule kind {kind!r} — expected one of {', '.join(KINDS)}"
        )
    out["kind"] = kind
    if out.get("hour") is not None:
        out["hour"] = max(0, min(23, int(out["hour"])))
    if out.get("minute") is not None:
        out["minute"] = max(0, min(59, int(out["minute"])))
    if kind == "interval":
        mins = int(out.get("intervalMinutes") or 60)
        out["intervalMinutes"] = max(1, min(mins, 60 * 24 * 30))
    if kind == "weekly":
        raw = out.get("weekdays") or []
        if isinstance(raw, list):
            days = sorted({int(d) for d in raw if 1 <= int(d) <= 7})
            if days:
                out["weekdays"] = days
    zone = str(out.get("timeZone") or "").strip()
    if zone:
        out["timeZone"] = zone
    return out


def save_job(job: dict[str, Any]) -> dict[str, Any]:
    paths.ensure_layout()
    job_id = str(job.get("id") or "").strip()
    if not job_id:
        raise ValueError("id required")
    job = normalize_job(job)
    job["id"] = job_id
    job["updatedAt"] = _fmt_dt(_now())
    if not job.get("createdAt"):
        job["createdAt"] = job["updatedAt"]
    # Nothing used to compute this, and [due_jobs] skips a job without it: a
    # schedule the user had just saved and could see enabled in the app was
    # dormant forever on the host.
    existing = _parse_dt(job.get("nextRunAt"))
    if existing is not None:
        job["nextRunAt"] = _fmt_dt(existing)
    else:
        nxt = compute_next_run(job, _now())
        # A one-off with no time on it means "as soon as the ticker sees it".
        job["nextRunAt"] = _fmt_dt(nxt or _now())
    path = paths.schedule_path(job_id)
    path.write_text(json.dumps(job, indent=2, ensure_ascii=False), encoding="utf-8")
    return job


def delete_job(job_id: str) -> bool:
    path = paths.schedule_path(job_id)
    if path.exists():
        path.unlink(missing_ok=True)
        return True
    return False


def due_jobs(now: Optional[datetime] = None) -> list[dict[str, Any]]:
    now = now or _now()
    out: list[dict[str, Any]] = []
    for job in list_jobs():
        if not job.get("enabled", True):
            continue
        next_run = _parse_dt(job.get("nextRunAt"))
        if next_run is None:
            # Saved by a daemon that never computed one. Give it a time now
            # rather than skipping it forever, but do not treat "unknown" as
            # "overdue": the user did not ask for it to run this second.
            try:
                job = save_job(job)
            except ValueError:
                pass
            continue
        if next_run <= now:
            out.append(job)
    out.sort(key=lambda j: str(j.get("nextRunAt") or ""))
    return out


def compute_next_run(job: dict[str, Any], from_dt: datetime) -> Optional[datetime]:
    """When this job should next run, in UTC. None when it never should.

    Wall-clock kinds are computed in the job's own zone (`timeZone`, IANA),
    falling back to the host's. Arithmetic is done on the wall clock and
    converted at the end, so "every day at 09:00" stays 09:00 across a DST
    change rather than drifting an hour.
    """
    kind = str(job.get("kind") or "once")
    if kind == "once":
        return None
    if kind == "interval":
        mins = int(job.get("intervalMinutes") or 60)
        mins = max(1, min(mins, 60 * 24 * 30))
        return from_dt + timedelta(minutes=mins)
    zone = job_zone(job)
    h = int(job.get("hour") if job.get("hour") is not None else 9)
    m = int(job.get("minute") if job.get("minute") is not None else 0)
    wall = _wall_clock(from_dt, zone)
    if kind == "daily":
        nxt = wall.replace(hour=h, minute=m, second=0, microsecond=0)
        if nxt <= wall:
            nxt = nxt + timedelta(days=1)
        return _from_wall_clock(nxt, zone)
    if kind == "weekly":
        days = job.get("weekdays") or []
        if not isinstance(days, list) or not days:
            days = [wall.isoweekday()]
        days_i = sorted({int(d) for d in days if 1 <= int(d) <= 7})
        for offset in range(0, 8):
            candidate = wall + timedelta(days=offset)
            if candidate.isoweekday() not in days_i:
                continue
            nxt = candidate.replace(hour=h, minute=m, second=0, microsecond=0)
            if nxt > wall:
                return _from_wall_clock(nxt, zone)
        return _from_wall_clock(
            (wall + timedelta(days=7)).replace(
                hour=h, minute=m, second=0, microsecond=0
            ),
            zone,
        )
    return None


def wrap_auto_prompt(number: int, prompt: str) -> str:
    return f"[Auto #{number}]\n{prompt}"


def build_run_prompt(job: dict[str, Any]) -> str:
    number = int(job.get("number") or 0)
    prompt = str(job.get("prompt") or "").strip()
    ctx = str(job.get("contextSummary") or "").strip()
    body = prompt
    if ctx:
        body = (
            "Prior compressed context for this automation:\n"
            "-----\n"
            f"{ctx}\n"
            "-----\n\n"
            f"{prompt}"
        )
    return wrap_auto_prompt(number, body)


def build_done_prompt(job: dict[str, Any]) -> str:
    criteria = str(job.get("donePrompt") or "").strip()
    return (
        "You are checking whether a scheduled automation is finished.\n"
        f"Done criteria:\n{criteria}\n\n"
        "Answer with the first word yes or no, then a short explanation.\n"
        "yes = the work is done — stop this automation.\n"
        "no = not done yet — keep the schedule running.\n"
        "Example: yes The deploy succeeded.\n"
        "Example: no Still waiting on CI.\n"
    )


def parse_done_answer(text: str) -> Optional[bool]:
    if not text:
        return None
    if DONE_YES_RE.search(text):
        return True
    if DONE_NO_RE.search(text):
        return False
    # Prefer an explicit first-word yes/no (suffix instruction above).
    first = text.strip().split(None, 1)[0].rstrip(".,:;!?")
    low = first.lower()
    if low == "yes":
        return True
    if low == "no":
        return False
    return None


def mark_finished(
    job: dict[str, Any],
    *,
    now: Optional[datetime] = None,
    error: Optional[str] = None,
    disable: bool = False,
    advance: bool = True,
) -> dict[str, Any]:
    now = now or _now()
    job = dict(job)
    job["lastRunAt"] = _fmt_dt(now)
    job.pop("inProgressSince", None)
    if error:
        job["lastError"] = error
    else:
        job["lastError"] = None
    if disable or str(job.get("kind") or "") == "once":
        job["enabled"] = False
        # Keep nextRunAt as last run for history.
        job["nextRunAt"] = _fmt_dt(now)
    elif advance:
        nxt = compute_next_run(job, now)
        if nxt is None:
            job["enabled"] = False
            job["nextRunAt"] = _fmt_dt(now)
        else:
            job["nextRunAt"] = _fmt_dt(nxt)
    return save_job(job)


def _claim_run(
    job: dict[str, Any], *, now: Optional[datetime] = None
) -> dict[str, Any]:
    """Move [job]'s next run into the future before its prompt is sent.

    Written to disk straight away: the point is that a daemon which dies
    mid-turn does not come back and run the same job over again.
    """
    now = now or _now()
    claimed = dict(job)
    claimed["lastRunAt"] = _fmt_dt(now)
    claimed["inProgressSince"] = _fmt_dt(now)
    nxt = compute_next_run(claimed, now)
    claimed["nextRunAt"] = _fmt_dt(nxt) if nxt is not None else _fmt_dt(now)
    if nxt is None:
        # A one-off ends disabled however the run goes, so disable it now
        # rather than leaving a due job behind for a restart to pick up.
        claimed["enabled"] = False
    return save_job(claimed)


class Scheduler:
    """Periodic tick that runs due jobs against daemon workers."""

    def __init__(self, daemon: Any) -> None:
        self._daemon = daemon
        self._task: Any = None
        self._in_flight: set[str] = set()

    def start(self) -> None:
        import asyncio

        if self._task is None or self._task.done():
            self._task = asyncio.create_task(self._loop(), name="adsm-scheduler")

    async def stop(self) -> None:
        if self._task and not self._task.done():
            self._task.cancel()
            try:
                await self._task
            except BaseException:  # noqa: BLE001
                pass
        self._task = None

    async def _loop(self) -> None:
        import asyncio

        while True:
            try:
                await self.tick()
            except Exception:  # noqa: BLE001
                pass
            await asyncio.sleep(30)

    async def tick(self) -> None:
        for job in due_jobs():
            job_id = str(job.get("id") or "")
            if not job_id or job_id in self._in_flight:
                continue
            self._in_flight.add(job_id)
            try:
                await self.run_job(job, force=False)
            finally:
                self._in_flight.discard(job_id)

    async def run_job(self, job: dict[str, Any], *, force: bool = False) -> dict[str, Any]:
        now = _now()
        job_id = str(job.get("id") or "")
        if not force:
            if not job.get("enabled", True):
                return job
            nxt = _parse_dt(job.get("nextRunAt"))
            if nxt is not None and nxt > now:
                return job

        chat_id = str(job.get("chatId") or "")
        if not chat_id:
            return mark_finished(job, now=now, error="Missing chatId", disable=True)

        prompt = str(job.get("prompt") or "").strip()
        if not prompt:
            return mark_finished(job, now=now, error="Empty prompt", disable=True)

        # Claim the slot before the prompt goes out. A daemon that restarted
        # mid-run came back to a nextRunAt still in the past and fired the
        # same job again — twice over for a long turn.
        job = _claim_run(job, now=now)

        try:
            await self._ensure_worker(job)
            text = build_run_prompt(job)
            w = self._daemon.workers.get(chat_id)
            if not w:
                raise RuntimeError("worker missing after ensure")
            await w.prompt(text)
            # [prompt] returns on accept, not on completion: reading
            # `last_turn_text` here used to give the empty string, and the
            # done-check below went out *into* the running turn, came back
            # "already running a turn", and left a lastError on every job.
            if not await w.wait_for_turn(timeout=JOB_TURN_TIMEOUT_SECONDS):
                return mark_finished(
                    job,
                    now=now,
                    error="The turn was still running after 2 h — left alone.",
                    advance=True,
                )
            assistant = getattr(w, "last_turn_text", "") or ""

            done_prompt = str(job.get("donePrompt") or "").strip()
            repeat_until_done = bool(job.get("repeatUntilDone"))
            if done_prompt and (repeat_until_done or str(job.get("kind") or "") != "once"):
                await w.prompt(build_done_prompt(job))
                if not await w.wait_for_turn(timeout=JOB_TURN_TIMEOUT_SECONDS):
                    return mark_finished(
                        job,
                        now=now,
                        error="The done check was still running after 2 h.",
                        advance=True,
                    )
                verdict_text = getattr(w, "last_turn_text", "") or ""
                verdict = parse_done_answer(verdict_text)
                if verdict is True:
                    return mark_finished(job, now=now, disable=True)
                # no / unclear → keep repeating
                return mark_finished(job, now=now, advance=True)

            # Ignore unused assistant var for linters in once path.
            _ = assistant
            if str(job.get("kind") or "") == "once":
                return mark_finished(job, now=now, disable=True)
            return mark_finished(job, now=now, advance=True)
        except Exception as e:  # noqa: BLE001
            return mark_finished(job, now=now, error=str(e), advance=True)

    async def _ensure_worker(self, job: dict[str, Any]) -> None:
        chat_id = str(job.get("chatId") or "")
        cwd = str(job.get("cwd") or "")
        binary = str(job.get("binary") or "")
        if not cwd or not binary:
            # Fall back to agent record / live worker snapshot.
            w = self._daemon.workers.get(chat_id)
            if w and w.cwd and w.binary:
                cwd = cwd or w.cwd
                binary = binary or w.binary
            rec = paths.agent_record_path(chat_id)
            if rec.exists():
                try:
                    data = json.loads(rec.read_text(encoding="utf-8"))
                    cwd = cwd or str(data.get("cwd") or "")
                    binary = binary or str(data.get("binary") or "")
                except (OSError, json.JSONDecodeError):
                    pass
        if not cwd or not binary:
            raise RuntimeError(
                "Schedule is missing cwd/binary — open the chat once from the phone "
                "so ADSM can ensure the agent, then re-save the schedule."
            )
        await self._daemon._ensure(
            {
                "chatId": chat_id,
                "cwd": cwd,
                "binary": binary,
                "provider": job.get("provider") or "cursor",
                "apiKey": job.get("apiKey"),
                "fullAccess": bool(job.get("fullAccess", True)),
                "permissionAsk": bool(job.get("permissionAsk", False)),
                "resumeSessionId": job.get("resumeSessionId") or job.get("acpSessionId"),
                "mcpServers": job.get("mcpServers") or [],
                "mode": job.get("mode"),
                "modelId": job.get("modelId"),
            }
        )
