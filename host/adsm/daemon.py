"""ADSM asyncio daemon — Unix socket (loopback TCP on Windows) control plane."""

from __future__ import annotations

import asyncio
import json
import os
import signal
import sys
import time
from typing import Any, Optional

from . import diag, paths, protocol, scheduler
from . import process_hygiene
from . import transport
from . import transcript as transcript_store
from .worker import Worker, agent_alive


# Idle workers (tmux + Claude/Cursor) are stopped after this many seconds so
# hosts like the Switzerland bastion do not keep multi‑hundred‑MB agent
# processes warm forever. ACP session ids stay on disk for resume.
# How long a worker may sit idle before the host frees it.
#
# Idle windows. Past one of these the host posts a notice into the chat —
# and leaves the agent running. It used to stop it: "idle" is a poor proxy
# for "abandoned" when the agent is waiting on a long job or running
# subagents that stream nothing, and a stop there reads as the agent dying on
# its own (a nine-agent review fleet went that way on 2026-12-18). Agents
# that pile up on a shared host are the user's to stop, with the notice as
# the nudge.
#
# The window depends on whether any device is still attached: a chat nobody
# is watching gets the short one, one with a live subscriber the long one.
# Subscriptions drop when the socket closes, so this reverts by itself.
_IDLE_STOP_SECONDS = 15 * 60
_IDLE_STOP_SECONDS_ATTACHED = 2 * 60 * 60
# Minimum gap between sibling-daemon sweeps triggered by client connects.
_STRAY_SWEEP_EVERY = 60.0


def owns_pid_file() -> bool:
    """True when the pid file names this process — i.e. we are *the* daemon."""
    try:
        text = paths.pid_path().read_text(encoding="utf-8")
    except OSError:
        return False
    return text.strip() == str(os.getpid())


def journal_age_seconds(journal) -> float:
    """Seconds since the agent last wrote its journal; 0 when there is none."""
    import time

    try:
        mtime = os.stat(journal).st_mtime
    except OSError:
        return 0.0
    return max(0.0, time.time() - mtime)


_MAINTENANCE_EVERY = 60

# How often every connected device is told where the chats it watches stand.
#
# The app used to ask instead, with an `agents.list` poll per bridge, and it
# closed the bridge after two 8-second misses — misses a tool-spam turn causes
# all by itself, because replies queue behind the event stream. Every chat on
# the host then reconnected *because the agent was busy*. A push costs the
# host one small line per device and needs no reply, so nothing can time out.
_TICK_EVERY = 10.0
# Stream chunks are fanned out live but must not accumulate in RAM.
_EVENT_LOG_SKIP_KINDS = frozenset({"text", "thought", "activity", "chat_changed"})
_EVENT_LOG_MAX = 200

# Fan-out backpressure. Events used to be written *and drained* per
# subscriber, serially, from inside the worker's journal tail: one phone on a
# hotel wifi stalled the agent's whole event pipeline for every other device,
# permission prompts included, for as long as its socket stayed blocked.
# Each writer now drains on its own task, and a device that cannot keep up is
# dropped rather than allowed to hold the host.
_EVENT_DRAIN_TIMEOUT = 5.0
_EVENT_PENDING_MAX_BYTES = 4 * 1024 * 1024

# How many RPCs from one connection may run at once. Dispatch was strictly
# serial, so a `session.cancel` queued behind a 45-second `agents.ensure` and
# the user's Stop button did nothing for most of a minute. Replies carry
# their request id, so nothing in the protocol needs them to be ordered.
_MAX_CONCURRENT_RPC = 8


class _EventPump:
    """The drain side of one subscribed device.

    `StreamWriter.write` is non-blocking by contract; `drain()` is the part
    that waits for a slow socket. Keeping the write inline preserves event
    order exactly as before, while the wait happens here — and a writer whose
    drain never completes, or that has accumulated
    [_EVENT_PENDING_MAX_BYTES] of undrained events, is dropped with a reason
    in the log instead of silently wedging the daemon.
    """

    def __init__(
        self,
        writer: asyncio.StreamWriter,
        *,
        label: str,
        on_drop: Any,
        drain_timeout: float = _EVENT_DRAIN_TIMEOUT,
        max_pending_bytes: int = _EVENT_PENDING_MAX_BYTES,
    ) -> None:
        self._writer = writer
        self._label = label
        self._on_drop = on_drop
        self._drain_timeout = drain_timeout
        self._max_pending = max_pending_bytes
        self._pending_bytes = 0
        self._wake = asyncio.Event()
        self.dropped_reason: Optional[str] = None
        self._task: asyncio.Task[None] = asyncio.create_task(
            self._pump(), name=f"adsm-events-{label}"
        )

    def send(self, raw: bytes) -> bool:
        """Queue [raw] for this device. False once it has been given up on."""
        if self.dropped_reason is not None:
            return False
        if self._pending_bytes + len(raw) > self._max_pending:
            self._drop(
                f"{self._pending_bytes + len(raw)} bytes of events undrained "
                f"(cap {self._max_pending})"
            )
            return False
        try:
            self._writer.write(raw)
        except Exception as e:  # noqa: BLE001
            self._drop(f"write failed: {e}")
            return False
        self._pending_bytes += len(raw)
        self._wake.set()
        return True

    async def _pump(self) -> None:
        while True:
            await self._wake.wait()
            self._wake.clear()
            outstanding = self._pending_bytes
            if not outstanding:
                continue
            # Deliberately not `wait_for`: when the inner future finishes in
            # the same loop pass as a cancel, 3.11's wait_for returns the
            # result and swallows the CancelledError, and this task then
            # ignores every later cancel — which hung shutdown.
            drain = asyncio.ensure_future(self._writer.drain())
            done, _pending = await asyncio.wait(
                {drain}, timeout=self._drain_timeout
            )
            if not done:
                drain.cancel()
                self._drop(
                    f"drain exceeded {self._drain_timeout:g}s with "
                    f"{outstanding} bytes outstanding"
                )
                return
            error = drain.exception()
            if error is not None:
                self._drop(f"drain failed: {error}")
                return
            self._pending_bytes = max(0, self._pending_bytes - outstanding)

    def _drop(self, reason: str) -> None:
        if self.dropped_reason is not None:
            return
        self.dropped_reason = reason
        diag.log(f"ADSM dropped event subscriber {self._label}: {reason}")
        try:
            self._on_drop(self._writer)
        except Exception:  # noqa: BLE001
            pass
        try:
            self._writer.close()
        except Exception:  # noqa: BLE001
            pass

    def close(self) -> None:
        if not self._task.done():
            self._task.cancel()

    async def flush(self) -> None:
        """Wait for everything queued so far to be drained (tests)."""
        for _ in range(100):
            if self.dropped_reason is not None or not self._pending_bytes:
                return
            await asyncio.sleep(0)
# What a `digest` subscriber (a device keeping its chat list live) receives
# for chats it has not opened: new messages, turn ends, status and catalog
# changes — not the token stream.
_DIGEST_KINDS = frozenset(
    {"user_message", "prompt_accepted", "turn_complete", "status", "chat_changed"}
)


class Daemon:
    def __init__(self) -> None:
        self.workers: dict[str, Worker] = {}
        self._seq = 0
        self._subscribers: dict[str, set[asyncio.StreamWriter]] = {}
        self._global_subscribers: set[asyncio.StreamWriter] = set()
        self._digest_subscribers: set[asyncio.StreamWriter] = set()
        # Apps offering to reach hosts on Archon's behalf, and the calls
        # waiting on them. Mapped to the last time each proved it was still a
        # usable route (subscribe or reply), because a wedged SSH tunnel keeps
        # accepting writes long after the app behind it stopped answering —
        # and in insertion order, so the oldest route is offered a call first.
        self._relay_subscribers: dict[asyncio.StreamWriter, float] = {}
        self._relay_waiters: dict[str, asyncio.Future[dict[str, Any]]] = {}
        self._relay_seq = 0
        # Call ids must be unique across daemon restarts. The app remembers
        # which calls it has already performed so a redelivery cannot prompt
        # an agent twice, and a restarted daemon counting from `relay-1` again
        # made every call look like one already answered: Archon got "No app
        # answered within 60s" with the app sitting right there.
        self._relay_run = os.urandom(4).hex()
        # Archon's wake loop, on the host Archon lives on (see
        # _start_archon_wake_loop).
        self._archon_wake_task: Optional[asyncio.Task] = None
        self._event_log: dict[str, list[dict[str, Any]]] = {}
        # In-flight `rpc.chunk` transfers: (writer_id, req_id) → buffer.
        self._chunk_bufs: dict[tuple[int, Any], dict[str, Any]] = {}
        # One drain task per subscribed device, and one drain lock per writer
        # (concurrent `drain()` on one StreamWriter is an assertion error in
        # asyncio, and RPCs no longer reply one at a time).
        self._pumps: dict[asyncio.StreamWriter, _EventPump] = {}
        self._drain_locks: dict[asyncio.StreamWriter, asyncio.Lock] = {}
        self._server: Optional[asyncio.AbstractServer] = None
        self.scheduler = scheduler.Scheduler(self)
        # Set by run_serve(); daemon.shutdown flips it to exit cleanly.
        self._stop_event: Optional[asyncio.Event] = None
        # Last time this daemon swept its siblings (monotonic seconds).
        # -inf, not 0.0: monotonic() is time since boot, so on a host up for
        # less than _STRAY_SWEEP_EVERY a zero sentinel read as "swept moments
        # ago" and the first connect-triggered sweep was skipped.
        self._last_stray_sweep = float("-inf")
        # A bare create_task() reference is the only thing keeping the
        # maintenance loop alive; the loop drops weak references to tasks and
        # the idle reaper could be garbage-collected mid-flight.
        self._maintenance_task: Optional[asyncio.Task[None]] = None
        # The status heartbeat (see [_TICK_EVERY]); same reason for holding a
        # reference as the maintenance loop above.
        self._tick_task: Optional[asyncio.Task[None]] = None
        # Last event seq emitted per chat, so a tick can tell a device whether
        # it has seen everything that chat produced.
        self._last_chat_seq: dict[str, int] = {}
        self._started_at = time.monotonic()
        # The payload digest AgentHorde recorded when it uploaded this code,
        # read once at start-up: the upload rewrites the file and restarts the
        # daemon, so re-reading it per request could only ever report a build
        # that is not the one running. Falls back to VERSION on hosts installed
        # before the digest existed (install-adsm.sh, a hand-run `pip`), which
        # the app reads as "not my build" and replaces.
        self._build = paths.read_build(protocol.VERSION)
        self._stray_reaps = 0

    def request_shutdown(self) -> None:
        if self._stop_event is not None:
            self._stop_event.set()
        # Also stop accepting new connections so clients disconnect promptly.
        if self._server is not None:
            self._server.close()

    async def start(self) -> None:
        paths.ensure_layout()
        self._server = await transport.start_server(self._on_client)

        pid = paths.pid_path()
        pid.write_text(str(os.getpid()), encoding="utf-8")

        # The restart scripts could not always kill the previous daemon (a
        # case-sensitive pkill missed Homebrew's `Python`), so take over
        # explicitly: whoever holds the pid file is the daemon, every other
        # `adsm serve` on this account is a stray.
        await self._reap_strays(force=True)

        # Adopt existing session dirs (status only until ensure attaches).
        for d in paths.sessions_dir().iterdir():
            if d.is_dir():
                chat_id = d.name
                if chat_id not in self.workers:
                    w = Worker(
                        chat_id,
                        emit=self._worker_emit,
                        set_status=self._set_status,
                    )
                    self.workers[chat_id] = w
                    alive = await asyncio.to_thread(agent_alive, chat_id)
                    w.status = (
                        protocol.STATUS_IDLE if alive else protocol.STATUS_DEAD
                    )
                    # An adopted worker is as idle as its journal is old — not
                    # "active as of now". Seeding it fresh gave a replacement
                    # daemon a 15-minute fuse on every live agent it inherited.
                    age = journal_age_seconds(d / "out.jsonl")
                    if age:
                        w.last_activity -= age
                        w.last_event -= age

        self.scheduler.start()
        self._maintenance_task = asyncio.create_task(
            self._maintenance_loop(), name="adsm-maintenance"
        )
        self.start_tick_loop()
        self.start_archon_wake_loop()

        async with self._server:
            await self._server.serve_forever()

    async def _reap_strays(self, *, force: bool = False) -> list[int]:
        """Stop sibling daemons; only the pid-file owner may do this.

        Without the ownership check two daemons would each decide the other
        is the stray and both die. Throttled so a burst of client connects
        costs one `ps`, not one per connection.
        """
        import time

        now = time.monotonic()
        if not force and now - self._last_stray_sweep < _STRAY_SWEEP_EVERY:
            return []
        self._last_stray_sweep = now
        if not owns_pid_file():
            return []
        try:
            reaped = await asyncio.to_thread(
                process_hygiene.reap_stray_daemons, os.getpid()
            )
        except Exception as e:  # noqa: BLE001
            diag.log(f"ADSM stray sweep failed: {e}")
            return []
        if reaped:
            self._stray_reaps += len(reaped)
            diag.log(
                f"ADSM stopped {len(reaped)} stray daemon(s) "
                f"{sorted(reaped)} — pid {os.getpid()} keeps the socket"
            )
        return reaped

    async def aclose(self) -> None:
        """Stop the daemon's own background work.

        The maintenance loop and the per-device drain tasks outlived a
        shutdown otherwise, and on an upgrade that meant the old daemon was
        still reaping workers the new one had just adopted.
        """
        tasks = [self._maintenance_task, self._tick_task]
        self._maintenance_task = None
        self._tick_task = None
        for task in tasks:
            if task is not None and not task.done():
                task.cancel()
                try:
                    await task
                except (asyncio.CancelledError, Exception):  # noqa: BLE001
                    pass
        for pump in list(self._pumps.values()):
            pump.close()
        self._pumps.clear()
        self._drain_locks.clear()

    async def _maintenance_loop(self) -> None:
        """Reap leaked Claude children, idle workers, and oversized journals."""
        while True:
            try:
                await asyncio.sleep(_MAINTENANCE_EVERY)
                await self._run_maintenance()
            except asyncio.CancelledError:
                raise
            except Exception as e:  # noqa: BLE001
                diag.log(f"ADSM maintenance error: {e}")

    async def _run_maintenance(self) -> None:
        import time

        now = time.monotonic()
        # 1) Kill leaked Claude SDK children under each live tmux worker.
        for chat_id, w in list(self.workers.items()):
            tmux = paths.tmux_session_name(chat_id)
            try:
                killed = await asyncio.to_thread(
                    process_hygiene.reap_claude_children_for_tmux, tmux
                )
                if killed:
                    diag.log(
                        f"ADSM maintenance: reaped {killed} stale claude "
                        f"process(es) for {chat_id}"
                    )
            except Exception:  # noqa: BLE001
                pass
            # Trim journals so tails cannot balloon. The worker is told how
            # much came off the front: a shrink it cannot account for reads
            # as a restart, and it replays the kept 2 MB as live ACP.
            journal = paths.session_dir(chat_id) / "out.jsonl"
            try:
                removed = await asyncio.to_thread(
                    process_hygiene.trim_journal_file, journal
                )
                if removed:
                    w.note_journal_trimmed(removed)
                    diag.log(
                        f"ADSM maintenance: trimmed {removed} byte(s) off "
                        f"{chat_id}'s journal"
                    )
            except Exception:  # noqa: BLE001
                pass
            # And the durable transcript, which nothing trimmed at all. Rows
            # are moved to messages/archive/, never deleted — this is the
            # user's own history.
            try:
                moved = await asyncio.to_thread(
                    transcript_store.roll_messages_if_large, chat_id
                )
                if moved:
                    diag.log(
                        f"ADSM maintenance: archived {moved} old message(s) "
                        f"for {chat_id}"
                    )
            except Exception:  # noqa: BLE001
                pass

        # 2) Idle workers: say so in the chat, once per quiet spell, and
        #    leave them running. Only the user stops an agent (`agents.stop`).
        #    Stopping here killed agents whose silence was legitimate — long
        #    jobs, background subagents — and read as the agent dying.
        for chat_id, w in list(self.workers.items()):
            if w.status in (
                protocol.STATUS_RUNNING,
                protocol.STATUS_WAITING_PERMISSION,
                protocol.STATUS_STARTING,
                protocol.STATUS_DEAD,
            ):
                continue
            idle_for = now - getattr(w, "last_activity", now)
            limit = self._idle_limit_for(chat_id)
            if idle_for < limit:
                continue
            watchers = self._watchers(chat_id)
            try:
                if await w.warn_idle(idle_for, watchers=watchers):
                    diag.log(
                        f"ADSM maintenance: idle worker {chat_id} left running "
                        f"(idle {int(idle_for)}s, limit {limit}s, "
                        f"watchers {watchers}) — user notified in chat"
                    )
            except Exception as e:  # noqa: BLE001
                diag.log(f"ADSM idle notice failed {chat_id}: {e}")

        # 3) Bound in-memory event logs.
        for chat_id, log in list(self._event_log.items()):
            if len(log) > _EVENT_LOG_MAX:
                del log[:-_EVENT_LOG_MAX]
            if not log and chat_id not in self.workers:
                self._event_log.pop(chat_id, None)
                self._last_chat_seq.pop(chat_id, None)

        # 4) And the daemon's own log, which grew for the life of the account.
        try:
            if await asyncio.to_thread(diag.roll_log_if_large):
                diag.log("ADSM maintenance: rolled adsm.log into logs/")
        except Exception:  # noqa: BLE001
            pass

    async def _set_status(
        self, chat_id: str, status: str, error: Optional[str]
    ) -> None:
        w = self.workers.get(chat_id)
        if w:
            w.status = status
            if error is not None:
                # Empty string clears a sticky lastError after recovery.
                w.last_error = error or None
        await self._patch_agent_record(chat_id, status=status, error=error)

    def _watchers(self, chat_id: str) -> int:
        """Devices subscribed to this chat right now."""
        return len(self._subscribers.get(chat_id) or ())

    def _idle_limit_for(self, chat_id: str) -> int:
        """Seconds this chat may idle before the host frees it."""
        if self._watchers(chat_id):
            return _IDLE_STOP_SECONDS_ATTACHED
        return _IDLE_STOP_SECONDS

    def _read_agent_record(self, chat_id: str) -> dict[str, Any]:
        path = paths.agent_record_path(chat_id)
        if not path.exists():
            return {}
        try:
            data = json.loads(path.read_text(encoding="utf-8"))
        except (OSError, json.JSONDecodeError):
            return {}
        return data if isinstance(data, dict) else {}

    def _recorded_provider(self, chat_id: str) -> Optional[str]:
        """What this agent already is, for a caller that did not say."""
        value = self._read_agent_record(chat_id).get("provider")
        return value if isinstance(value, str) and value else None

    def _recorded_binary(self, chat_id: str) -> Optional[str]:
        """What it already launches. An empty binary exec's nothing at all."""
        value = self._read_agent_record(chat_id).get("binary")
        return value if isinstance(value, str) and value else None

    def _recorded_cwd(self, chat_id: str) -> Optional[str]:
        """Where it already runs. `repo_path` is the placement's own record."""
        rec = self._read_agent_record(chat_id)
        for key in ("cwd", "repo_path"):
            value = rec.get(key)
            if isinstance(value, str) and value:
                return value
        return None

    async def _patch_agent_record(
        self,
        chat_id: str,
        *,
        status: Optional[str] = None,
        error: Optional[str] = None,
        acp_session_id: Optional[str] = None,
        model_id: Optional[str] = None,
        cwd: Optional[str] = None,
        binary: Optional[str] = None,
        provider: Optional[str] = None,
        permission_ask: Optional[bool] = None,
    ) -> None:
        path = paths.agent_record_path(chat_id)
        data: dict[str, Any] = {}
        if path.exists():
            try:
                data = json.loads(path.read_text(encoding="utf-8"))
            except json.JSONDecodeError:
                data = {"id": chat_id}
        else:
            data = {"id": chat_id}
        if status is not None:
            data["status"] = status
        if acp_session_id is not None:
            data["acp_session_id"] = acp_session_id
        if model_id is not None:
            data["model_id"] = model_id
        if cwd:
            data["cwd"] = cwd
        if binary:
            data["binary"] = binary
        if provider:
            data["provider"] = provider
        if permission_ask is not None:
            # Recorded because it is a permission, and something other than
            # the device that set it may want to know: Archon acts with the
            # user's own rights, so an agent left on "ask" — where a human
            # approves each tool on their device — is one Archon must not
            # drive unattended.
            data["permission_ask"] = bool(permission_ask)
        if error is not None:
            if error:
                data["last_error"] = error
            else:
                data.pop("last_error", None)
        from datetime import datetime, timezone

        data["updated_at"] = datetime.now(timezone.utc).isoformat()
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(json.dumps(data, indent=2), encoding="utf-8")

    async def _worker_emit(self, payload: dict[str, Any]) -> int:
        chat_id = str(payload.get("chatId") or "")
        kind = str(payload.get("kind") or "status")
        self._seq += 1
        seq = self._seq
        event = protocol.event(chat_id, seq, kind, **{
            k: v for k, v in payload.items() if k not in ("chatId", "kind")
        })
        log = self._event_log.setdefault(chat_id, [])
        # Live-broadcast everything; only retain durable kinds in RAM.
        if kind not in _EVENT_LOG_SKIP_KINDS:
            log.append(event)
            if len(log) > _EVENT_LOG_MAX:
                del log[:-_EVENT_LOG_MAX]

        if chat_id:
            self._last_chat_seq[chat_id] = seq

        targets = set(self._global_subscribers)
        targets |= self._subscribers.get(chat_id, set())
        if kind in _DIGEST_KINDS:
            targets |= self._digest_subscribers
        raw = protocol.encode(event)
        for w in targets:
            self._pump_for(w, label=chat_id or "global").send(raw)

        # Keep agent json in sync for acp session id.
        if kind == "session":
            sid = payload.get("acpSessionId")
            if sid:
                await self._patch_agent_record(
                    chat_id, acp_session_id=str(sid)
                )
        return seq

    def _tick_chats(self, writer: asyncio.StreamWriter) -> Optional[list[str]]:
        """Chats [writer] is owed a status for, or None if it watches none.

        Its own subscriptions, plus every worker when it watches the whole
        host (a digest link keeping a device's chat list live, or a global
        subscriber): those are exactly the devices whose fleet view is wrong
        when a chat they have not opened is working. A relay-only connection
        asked for nothing but Archon's calls and is left alone.
        """
        whole_host = (
            writer in self._digest_subscribers
            or writer in self._global_subscribers
        )
        chat_ids = list(self.workers.keys()) if whole_host else []
        own = False
        for chat_id, subs in self._subscribers.items():
            if writer not in subs:
                continue
            own = True
            if chat_id not in chat_ids:
                chat_ids.append(chat_id)
        if not whole_host and not own:
            return None
        return chat_ids

    def tick_payload(self, writer: asyncio.StreamWriter) -> dict[str, Any]:
        """The `tick` notification body for one device."""
        chats: list[dict[str, Any]] = []
        for chat_id in self._tick_chats(writer) or ():
            w = self.workers.get(chat_id)
            if w is None:
                continue
            snap = w.snapshot()
            chats.append(
                {
                    "chatId": chat_id,
                    "status": snap.get("status"),
                    "lastEventAgeSec": snap.get("lastEventAgeSec"),
                    "turnId": snap.get("turnId"),
                    "seq": self._last_chat_seq.get(chat_id, 0),
                }
            )
        return {
            # The content digest the app installed, not VERSION: the status
            # sheet compares it to the app's own, and VERSION no longer moves
            # for every deploy.
            "build": self._build,
            "uptimeSec": int(time.monotonic() - self._started_at),
            "chats": chats,
        }

    def send_tick(self, writer: asyncio.StreamWriter) -> bool:
        """Push one tick to [writer] through its own drain task.

        Never `await writer.drain()` here: this runs for every device on a
        timer, and one phone on a bad link would hold the others — the fan-out
        bug this daemon already fixed once.
        """
        if self._tick_chats(writer) is None:
            return False
        raw = protocol.encode({"method": "tick", "params": self.tick_payload(writer)})
        return self._pump_for(writer).send(raw)

    def broadcast_tick(self) -> int:
        """Tick every subscribed device; returns how many were reached."""
        sent = 0
        for writer in list(self._pumps.keys()):
            if self.send_tick(writer):
                sent += 1
        return sent

    def start_tick_loop(self) -> None:
        if self._tick_task is not None and not self._tick_task.done():
            return
        self._tick_task = asyncio.create_task(
            self._tick_loop(), name="adsm-tick"
        )

    async def _tick_loop(self) -> None:
        while True:
            try:
                await asyncio.sleep(_TICK_EVERY)
                self.broadcast_tick()
            except asyncio.CancelledError:
                raise
            except Exception as e:  # noqa: BLE001
                diag.log(f"ADSM tick error: {e}")

    def _pump_for(
        self, writer: asyncio.StreamWriter, *, label: str = ""
    ) -> _EventPump:
        pump = self._pumps.get(writer)
        if pump is None or pump.dropped_reason is not None:
            pump = _EventPump(
                writer, label=label or "client", on_drop=self._drop_writer
            )
            self._pumps[writer] = pump
        return pump

    def _drain_lock(self, writer: asyncio.StreamWriter) -> asyncio.Lock:
        lock = self._drain_locks.get(writer)
        if lock is None:
            lock = asyncio.Lock()
            self._drain_locks[writer] = lock
        return lock

    async def _drain(self, writer: asyncio.StreamWriter) -> None:
        """Drain [writer] under its own lock.

        asyncio asserts when two coroutines drain one writer at once, and
        since RPCs now reply concurrently there is more than one.
        """
        async with self._drain_lock(writer):
            await writer.drain()

    def _drop_relay(self, writer: asyncio.StreamWriter) -> None:
        self._relay_subscribers.pop(writer, None)

    def _drop_writer(self, writer: asyncio.StreamWriter) -> None:
        self._global_subscribers.discard(writer)
        self._digest_subscribers.discard(writer)
        self._relay_subscribers.pop(writer, None)
        for s in self._subscribers.values():
            s.discard(writer)
        wid = id(writer)
        stale = [k for k in self._chunk_bufs if k[0] == wid]
        for k in stale:
            self._chunk_bufs.pop(k, None)
        pump = self._pumps.pop(writer, None)
        if pump is not None:
            pump.close()
        self._drain_locks.pop(writer, None)

    async def _on_client(
        self, reader: asyncio.StreamReader, writer: asyncio.StreamWriter
    ) -> None:
        # A device connecting is the moment to make sure it is talking to the
        # only daemon: anything else still running will reap its workers.
        await self._reap_strays()
        # One connection used to run its RPCs strictly one after another, so a
        # `session.cancel` sat behind a 45-second `agents.ensure` and Stop did
        # nothing until it finished. Up to [_MAX_CONCURRENT_RPC] run at once
        # per connection; the set is a strong reference so none of them can be
        # collected mid-flight.
        gate = asyncio.Semaphore(_MAX_CONCURRENT_RPC)
        in_flight: set[asyncio.Task[None]] = set()

        async def _serve(msg: dict[str, Any]) -> None:
            async with gate:
                await self._dispatch(msg, writer)

        try:
            while True:
                try:
                    line = await reader.readline()
                except ValueError as e:
                    # Still oversized relative to the reader limit — drop the
                    # client cleanly instead of taking down the task uncaught.
                    writer.write(
                        protocol.encode(
                            protocol.err(
                                None,
                                -32600,
                                f"NDJSON line too large: {e}",
                            )
                        )
                    )
                    await self._drain(writer)
                    break
                if not line:
                    break
                try:
                    msg = protocol.decode_line(line.decode("utf-8", "replace"))
                except Exception as e:  # noqa: BLE001
                    writer.write(
                        protocol.encode(
                            protocol.err(None, -32700, f"parse error: {e}")
                        )
                    )
                    await self._drain(writer)
                    continue
                if msg is None:
                    continue
                task = asyncio.create_task(_serve(msg))
                in_flight.add(task)
                task.add_done_callback(in_flight.discard)
        finally:
            # Let whatever is still running answer before the socket goes:
            # a reply written after close is a request the device never sees.
            if in_flight:
                try:
                    await asyncio.wait(set(in_flight), timeout=10.0)
                except Exception:  # noqa: BLE001
                    pass
                for task in list(in_flight):
                    task.cancel()
            self._drop_writer(writer)
            try:
                writer.close()
                await writer.wait_closed()
            except Exception:  # noqa: BLE001
                pass

    async def _dispatch(
        self, msg: dict[str, Any], writer: asyncio.StreamWriter
    ) -> None:
        req_id = msg.get("id")
        method = msg.get("method")
        params = msg.get("params") if isinstance(msg.get("params"), dict) else {}

        try:
            if method == protocol.CHUNK_METHOD:
                try:
                    assembled = self._ingest_chunk(writer, params)
                except Exception as e:  # noqa: BLE001
                    rid = params.get("reqId")
                    self._chunk_bufs.pop((id(writer), rid), None)
                    writer.write(
                        protocol.encode(
                            protocol.err(
                                rid,
                                -32000,
                                str(e),
                                {"code": protocol.error_code(e)},
                            )
                        )
                    )
                    await self._drain(writer)
                    return
                if assembled is None:
                    # Intermediate chunk — no reply until the transfer completes.
                    return
                await self._dispatch(assembled, writer)
                return

            if method == "ping":
                # `build` rides ping as well as daemon.status because the
                # deployment gate runs before any bridge exists: ensureAdsm
                # pings the socket from a one-shot shell and decides from that
                # line alone whether to upload.
                result: Any = {
                    "ok": True,
                    "version": protocol.VERSION,
                    "build": self._build,
                    "wire": protocol.WIRE,
                }
            elif method == "daemon.status":
                result = {
                    "pid": os.getpid(),
                    "workers": len(self.workers),
                    "seq": self._seq,
                    "version": protocol.VERSION,
                    # `version` only names the release; two daemons claiming
                    # 0.7.19 can still be different code, which is how four
                    # behaviour-only fixes shipped invisibly in one day.
                    # [build] is the content digest of the files the app
                    # uploaded (~/.agentdock/adsm.build), and is what decides
                    # whether this host is replaced on the next connect.
                    "build": self._build,
                    "wire": protocol.WIRE,
                    "uptimeSec": int(time.monotonic() - self._started_at),
                    "strayReaps": self._stray_reaps,
                }
            elif method == "daemon.shutdown":
                result = {"ok": True, "pid": os.getpid()}
                # Reply first, then tear down so the client gets the ack.
                loop = asyncio.get_running_loop()
                loop.call_soon(self.request_shutdown)
            elif method == "agents.list":
                result = {
                    "agents": [w.snapshot() for w in self.workers.values()]
                }
            elif method == "agents.ensure":
                result = await self._ensure(params)
            elif method == "agents.stop":
                result = await self._stop(params, delete=False)
            elif method == "agents.delete":
                result = await self._stop(params, delete=True)
            elif method == "session.subscribe":
                result = await self._subscribe(params, writer)
            elif method == "session.prompt":
                result = await self._prompt(params)
            elif method == "session.cancel":
                result = await self._cancel(params)
            elif method == "session.respond_permission":
                result = await self._respond_permission(params)
            elif method == "session.set_mode":
                result = await self._set_mode(params)
            elif method == "session.set_model":
                result = await self._set_model(params)
            elif method == "session.refresh_models":
                result = await self._refresh_models(params)
            elif method == "schedules.list":
                result = {"schedules": scheduler.list_jobs()}
            elif method == "schedules.upsert":
                result = await self._schedules_upsert(params)
            elif method == "schedules.delete":
                result = await self._schedules_delete(params)
            elif method == "schedules.run_now":
                result = await self._schedules_run_now(params)
            elif method == "transcript.pull":
                result = await self._transcript_pull(params)
            elif method == "transcript.index":
                result = await self._transcript_index(params)
            elif method == "transcript.fetch":
                result = await self._transcript_fetch(params)
            elif method == "transcript.sync":
                result = await self._transcript_sync(params)
            elif method == "chats.notify":
                result = await self._chats_notify(params)
            elif method == "chats.fork":
                result = await self._chats_fork(params)
            elif method == "archon.relay":
                result = await self._archon_relay(params)
            elif method == "archon.reply":
                result = await self._archon_reply(params, writer)
            elif method == "archon.routes":
                result = self._archon_routes()
            elif method == "archon.log":
                result = await self._archon_log(params)
            else:
                writer.write(
                    protocol.encode(
                        protocol.err(
                            req_id, -32601, f"Method not found: {method}"
                        )
                    )
                )
                await self._drain(writer)
                return

            writer.write(protocol.encode(protocol.ok(req_id, result)))
            await self._drain(writer)
        except asyncio.CancelledError:
            raise
        except Exception as e:  # noqa: BLE001
            # The message text is unchanged on purpose — the app still
            # classifies these by substring — but `data.code` now says which
            # failure this is without reading English.
            writer.write(
                protocol.encode(
                    protocol.err(
                        req_id,
                        -32000,
                        str(e),
                        {"code": protocol.error_code(e)},
                    )
                )
            )
            await self._drain(writer)

    def _ingest_chunk(
        self, writer: asyncio.StreamWriter, params: dict[str, Any]
    ) -> Optional[dict[str, Any]]:
        """Buffer an `rpc.chunk` piece; return the full request when complete."""
        req_id = params.get("reqId")
        if req_id is None:
            raise ValueError("rpc.chunk missing reqId")
        try:
            index = int(params.get("i"))
            total = int(params.get("n"))
        except (TypeError, ValueError) as e:
            raise ValueError(f"rpc.chunk bad i/n: {e}") from e
        if total < 1 or index < 0 or index >= total:
            raise ValueError(f"rpc.chunk out of range i={index} n={total}")
        data = params.get("data")
        if not isinstance(data, str):
            raise ValueError("rpc.chunk data must be a string")
        encoding = str(params.get("encoding") or "base64")

        key = (id(writer), req_id)
        buf = self._chunk_bufs.get(key)
        if buf is None:
            buf = {
                "n": total,
                "encoding": encoding,
                "parts": [None] * total,
            }
            self._chunk_bufs[key] = buf
        elif buf["n"] != total:
            self._chunk_bufs.pop(key, None)
            raise ValueError("rpc.chunk n mismatch mid-transfer")

        parts: list[Any] = buf["parts"]
        parts[index] = data
        if any(p is None for p in parts):
            return None

        self._chunk_bufs.pop(key, None)
        return protocol.assemble_chunk_payload(
            [str(p) for p in parts],
            encoding=str(buf.get("encoding") or encoding),
        )

    def _worker(self, chat_id: str) -> Worker:
        w = self.workers.get(chat_id)
        if w is None:
            w = Worker(
                chat_id, emit=self._worker_emit, set_status=self._set_status
            )
            self.workers[chat_id] = w
        return w

    async def _ensure(self, params: dict[str, Any]) -> dict[str, Any]:
        chat_id = str(params.get("chatId") or "")
        if not chat_id:
            raise ValueError("chatId required")
        is_new = (
            chat_id not in self.workers
            and not paths.agent_record_path(chat_id).exists()
        )
        w = self._worker(chat_id)
        cwd = str(params.get("cwd") or "")
        binary = str(params.get("binary") or "")
        # Falling straight back to "cursor" rewrote the identity of any agent
        # whose caller simply did not mention a provider — a reconnect, a
        # health check — and a Claude agent relaunched as Cursor in no working
        # directory cannot answer at all. An existing record is the better
        # answer than a default; the default is only for a genuinely new one.
        provider = str(params.get("provider") or "")
        if not provider:
            provider = self._recorded_provider(chat_id) or "cursor"
        if not cwd:
            cwd = self._recorded_cwd(chat_id) or ""
        if not binary:
            binary = self._recorded_binary(chat_id) or ""
        snap = await w.ensure(
            cwd=cwd,
            binary=binary,
            provider=provider,
            api_key=params.get("apiKey"),
            full_access=bool(params.get("fullAccess", True)),
            resume_session_id=params.get("resumeSessionId"),
            mcp_servers=params.get("mcpServers") or [],
            mode=params.get("mode"),
            model_id=params.get("modelId"),
            permission_ask=bool(params.get("permissionAsk", False)),
            force_new_session=bool(params.get("forceNewSession", False)),
        )
        await self._patch_agent_record(
            chat_id,
            status=snap.get("status"),
            acp_session_id=snap.get("acpSessionId"),
            model_id=snap.get("modelId"),
            cwd=cwd or None,
            binary=binary or None,
            provider=provider or None,
            permission_ask=bool(params.get("permissionAsk", False)),
        )
        if is_new:
            await self._broadcast_chat_changed(chat_id, "created")
        return snap

    async def _broadcast_chat_changed(self, chat_id: str, change: str) -> None:
        """Tell every connected device a chat's catalog entry changed."""
        await self._worker_emit(
            {"chatId": chat_id, "kind": "chat_changed", "change": change}
        )

    async def _chats_notify(self, params: dict[str, Any]) -> dict[str, Any]:
        """A device changed a chat record (rename, read marker, new chat,
        delete) through the files; fan that out so other devices re-sync."""
        chat_id = str(params.get("chatId") or "")
        if not chat_id:
            raise ValueError("chatId required")
        change = str(params.get("change") or "updated")
        await self._broadcast_chat_changed(chat_id, change)
        return {"ok": True}

    # Archon's wake loop lives in host/archon and reasons only from files on
    # this disk. What it could never do on its own is *be a process*: nothing
    # started it, so `archon schedule` wrote rows nobody read and the skill's
    # promise of waking on a timer was prompt-level fiction. The daemon is the
    # right host for it — it is already long-lived on the machine Archon runs
    # on, and it is the only thing that can hand Archon's session a prompt.
    def start_archon_wake_loop(self) -> None:
        """Run Archon's wake loop, but only where Archon actually lives."""
        if self._archon_wake_task is not None:
            return
        try:
            from archon import CHAT_ID as archon_chat_id
            from archon.daemon import ArchonDaemon
        except Exception as e:  # noqa: BLE001
            # A host provisioned before Archon shipped has no package.
            diag.log(f"Archon wake loop unavailable: {e}")
            return
        # Every host runs ADSM; only one runs Archon. Starting the loop on the
        # others would survey agent records that are not Archon's to manage
        # and prompt a chat that does not exist there.
        if not paths.agent_record_path(archon_chat_id).exists():
            return
        try:
            self._archon_wake_task = asyncio.create_task(
                ArchonDaemon(wake=self._archon_wake).run()
            )
        except Exception as e:  # noqa: BLE001
            diag.log(f"Archon wake loop not started: {e}")

    async def _archon_wake(self, wake: Any) -> None:
        """Deliver one wake to Archon's own session."""
        from archon import CHAT_ID as archon_chat_id

        if archon_chat_id not in self.workers:
            # Nobody has opened Archon's chat since this daemon started. A
            # wake with no session does nothing at all, so bring it up from
            # its own record the way a device would — cwd, binary and
            # provider are all recorded there.
            await self._ensure({"chatId": archon_chat_id})
        await self._prompt({"chatId": archon_chat_id, "text": wake.prompt})

    # Archon runs on one host but manages agents on all of them. It cannot
    # open an SSH connection to another host itself — the credentials are the
    # user's and live in the app. So the app is the route: it already holds
    # bridges to every host it can see, and lends one on request.
    #
    # The call travels Archon -> this daemon -> a live app -> the far host,
    # and the answer comes back the same way. No app connected means no route,
    # which is a normal state to be in at 3am and is reported as such rather
    # than left to hang.
    _RELAY_TIMEOUT_SECONDS = 60.0
    # Below this an attempt is not worth making: the app still has to reach
    # another host and get an answer back inside it.
    _RELAY_MIN_WINDOW_SECONDS = 2.0
    # A route that has neither re-subscribed nor answered in this long is gone
    # in every way except its socket. The app re-subscribes on a timer, so a
    # live one always beats this.
    _RELAY_SUBSCRIBER_TTL_SECONDS = 300.0

    def _touch_relay(self, writer: asyncio.StreamWriter) -> None:
        """Mark [writer] as still a usable route for Archon."""
        if writer in self._relay_subscribers:
            self._relay_subscribers[writer] = asyncio.get_running_loop().time()

    def _live_relay_subscribers(self) -> list[asyncio.StreamWriter]:
        """Routes worth offering a call to, oldest first."""
        now = asyncio.get_running_loop().time()
        for w in [
            w
            for w, seen in self._relay_subscribers.items()
            if now - seen > self._RELAY_SUBSCRIBER_TTL_SECONDS
        ]:
            self._drop_relay(w)
        return list(self._relay_subscribers)

    def _archon_routes(self) -> dict[str, Any]:
        """Whether anything can route for Archon right now.

        Answerable without an app, which is the whole point: asking the app
        whether an app exists can only ever report the no-app case as a failed
        call, and Archon reads that as a broken host.
        """
        apps = len(self._live_relay_subscribers())
        return {"ok": apps > 0, "apps": apps}

    async def _archon_relay(self, params: dict[str, Any]) -> dict[str, Any]:
        """Ask a live app to do something Archon cannot reach on its own.

        Handed to **one** app at a time, falling through to the next if that
        one cannot be written to or does not answer in its share of the
        budget. Broadcasting looked cheaper — whoever can do it replies — but
        every connected app performed the action, so a user with a phone and a
        laptop open got each of Archon's prompts twice.
        """
        action = str(params.get("action") or "")
        if not action:
            raise ValueError("action required")
        payload = params.get("payload") or {}
        timeout = float(params.get("timeout") or self._RELAY_TIMEOUT_SECONDS)
        loop = asyncio.get_running_loop()
        deadline = loop.time() + timeout

        candidates = self._live_relay_subscribers()
        if not candidates:
            return {
                "ok": False,
                "error": "no_app",
                "message": (
                    "No AgentHorde app is connected, so I cannot reach other "
                    "hosts right now."
                ),
            }

        # One call id for the whole call, kept across the fall-through on
        # purpose: the app derives the agent's message id from it, so if a
        # second route does end up running the same work the host's repeat
        # guard sees one prompt rather than two.
        self._relay_seq += 1
        call_id = f"relay-{self._relay_run}-{self._relay_seq}"
        raw = protocol.encode(
            protocol.event(
                "", 0, "archon_request",
                callId=call_id,
                action=action,
                payload=payload,
            )
        )
        waiter: asyncio.Future[dict[str, Any]] = loop.create_future()
        self._relay_waiters[call_id] = waiter
        try:
            while candidates:
                writer = candidates.pop(0)
                remaining = deadline - loop.time()
                if remaining <= 0:
                    break
                # Split what is left between the routes still to try, so one
                # wedged app cannot spend the whole budget by itself.
                window = min(
                    remaining,
                    max(
                        remaining / (len(candidates) + 1),
                        self._RELAY_MIN_WINDOW_SECONDS,
                    ),
                )
                try:
                    writer.write(raw)
                    # The locked drain: this writer is also answering RPCs
                    # concurrently, and asyncio asserts on two drains at once.
                    await asyncio.wait_for(self._drain(writer), 5.0)
                except Exception:  # noqa: BLE001
                    self._drop_relay(writer)
                    continue
                # Not wait_for: that cancels the future on expiry, and the
                # same one has to survive to be offered to the next route.
                await asyncio.wait([waiter], timeout=window)
                if waiter.done():
                    return waiter.result()
        finally:
            self._relay_waiters.pop(call_id, None)

        # Every route died while the call was in flight — a different answer
        # from "nobody replied", and the one Archon should hear.
        if not self._relay_subscribers:
            return {
                "ok": False,
                "error": "no_app",
                "message": "The app disconnected before it could answer.",
            }
        return {
            "ok": False,
            "error": "timeout",
            "message": (
                f"No app answered within {int(timeout)}s — it may have "
                "lost its connection to that host."
            ),
        }

    async def _archon_log(self, params: dict[str, Any]) -> dict[str, Any]:
        """What Archon has done, for the app to show.

        Read here rather than through Archon: the point of the log is that the
        user can check it without asking the thing being checked.
        """
        limit = int(params.get("limit") or 100)

        def read() -> list[dict[str, Any]]:
            try:
                from archon import paths as archon_paths
                from archon.store import ArchonStore

                # Opening the store creates the folder and an empty database.
                # On a host Archon has never run on that is a lie told in
                # files — and the app would show an empty log for an Archon
                # that does not live there.
                if not archon_paths.db_path().exists():
                    return []
                return ArchonStore().actions(limit=limit)
            except Exception:  # noqa: BLE001
                return []

        return {"actions": await asyncio.to_thread(read)}

    async def _archon_reply(
        self, params: dict[str, Any], writer: asyncio.StreamWriter
    ) -> dict[str, Any]:
        """An app answering a relayed call."""
        # Answering proves the route is alive, which is what keeps it from
        # being expired as stale.
        self._touch_relay(writer)
        call_id = str(params.get("callId") or "")
        waiter = self._relay_waiters.get(call_id)
        # A second app answering after the first, or answering a call that
        # already timed out, is ordinary — not an error worth raising.
        if waiter is None or waiter.done():
            return {"accepted": False}
        waiter.set_result(
            {
                "ok": bool(params.get("ok", True)),
                "result": params.get("result"),
                "error": params.get("error"),
                "message": params.get("message"),
            }
        )
        return {"accepted": True}

    async def _chats_fork(self, params: dict[str, Any]) -> dict[str, Any]:
        """Start a new chat carrying another one's conversation.

        The fork gets its own copy of the durable transcript but deliberately
        no ACP session id: it opens a fresh session and rebuilds context from
        that transcript on its first prompt (see Worker's history bootstrap).
        Forking therefore costs nothing until the fork is actually used, and
        the source chat keeps running untouched.
        """
        src = str(params.get("fromChatId") or "")
        dst = str(params.get("chatId") or "")
        if not src or not dst:
            raise ValueError("fromChatId and chatId required")
        if src == dst:
            raise ValueError("cannot fork a chat onto itself")
        if paths.agent_record_path(dst).exists():
            raise ValueError(f"chat already exists: {dst}")

        rows = await asyncio.to_thread(
            transcript_store.fork_messages,
            src,
            dst,
            through_id=str(params.get("throughMessageId") or "") or None,
        )

        # Land the fork in the same repo, on the same agent and model.
        source: dict[str, Any] = {}
        src_path = paths.agent_record_path(src)
        if src_path.exists():
            try:
                source = json.loads(src_path.read_text(encoding="utf-8"))
            except (json.JSONDecodeError, OSError):
                source = {}
        await self._patch_agent_record(
            dst,
            status=protocol.STATUS_IDLE,
            cwd=source.get("cwd"),
            binary=source.get("binary"),
            provider=source.get("provider"),
            model_id=source.get("model_id"),
        )

        # Tells the worker to introduce the replayed history as a fork rather
        # than as a dropped session. Consumed once, on the first prompt.
        session_dir = paths.session_dir(dst)
        try:
            session_dir.mkdir(parents=True, exist_ok=True)
            (session_dir / "forked_from").write_text(src, encoding="utf-8")
        except OSError:
            pass

        await self._broadcast_chat_changed(dst, "created")
        return {"chatId": dst, "fromChatId": src, "messages": len(rows)}

    async def _stop(
        self, params: dict[str, Any], *, delete: bool
    ) -> dict[str, Any]:
        chat_id = str(params.get("chatId") or "")
        w = self.workers.get(chat_id)
        if w:
            await w.stop(delete_files=delete)
            if delete:
                self.workers.pop(chat_id, None)
                rec = paths.agent_record_path(chat_id)
                if rec.exists():
                    rec.unlink(missing_ok=True)
                await asyncio.to_thread(
                    transcript_store.clear_messages, chat_id
                )
        if delete and chat_id:
            await self._broadcast_chat_changed(chat_id, "deleted")
        return {"ok": True}

    async def _subscribe(
        self, params: dict[str, Any], writer: asyncio.StreamWriter
    ) -> dict[str, Any]:
        chat_id = str(params.get("chatId") or "")
        after = int(params.get("afterSeq") or 0)
        self._pump_for(writer, label=chat_id or "global")
        if chat_id:
            self._subscribers.setdefault(chat_id, set()).add(writer)
            log = self._event_log.get(chat_id, [])
            replayed = 0
            for ev in log:
                seq = (ev.get("params") or {}).get("seq", 0)
                if seq > after:
                    writer.write(protocol.encode(ev))
                    replayed += 1
            if replayed:
                await self._drain(writer)
        elif params.get("relay"):
            # An app volunteering as Archon's route to other hosts. Repeating
            # it is how the app says it is still there: a tunnel that wedged
            # still takes writes, so silence is indistinguishable from health
            # without something the app has to keep doing.
            self._relay_subscribers[writer] = asyncio.get_running_loop().time()
        elif params.get("digest"):
            self._digest_subscribers.add(writer)
        else:
            self._global_subscribers.add(writer)
        # Say where things stand straight away. Waiting for the next beat left
        # a device that had just attached showing "unknown" for up to
        # [_TICK_EVERY] seconds — which is most of the time a user spends
        # looking at the list right after opening the app.
        self.send_tick(writer)
        w = self.workers.get(chat_id) if chat_id else None
        return {
            "subscribed": True,
            "seq": self._seq,
            "agent": w.snapshot() if w else None,
        }

    async def _prompt(self, params: dict[str, Any]) -> dict[str, Any]:
        chat_id = str(params.get("chatId") or "")
        text = str(params.get("text") or "")
        images = params.get("images") or []
        if not isinstance(images, list):
            images = []
        w = self.workers.get(chat_id)
        if not w:
            raise protocol.CodedError(
                "unknown chatId — call agents.ensure first",
                code=protocol.ERR_UNKNOWN_CHAT,
            )
        return await w.prompt(
            text,
            images=images,
            user_message_id=(
                str(params["userMessageId"])
                if params.get("userMessageId")
                else None
            ),
            user_created_at=(
                str(params["userCreatedAt"])
                if params.get("userCreatedAt")
                else None
            ),
            force=bool(params.get("force")),
        )

    async def _transcript_pull(self, params: dict[str, Any]) -> dict[str, Any]:
        chat_id = str(params.get("chatId") or "")
        if not chat_id:
            raise ValueError("chatId required")
        try:
            limit = max(1, min(int(params.get("limit") or 900), 5000))
        except (TypeError, ValueError):
            limit = 900
        try:
            max_bytes = max(0, int(params.get("maxBytes") or 0))
        except (TypeError, ValueError):
            max_bytes = 0
        before_id = params.get("beforeId")
        before_id_s = str(before_id).strip() if before_id else None
        # Off the event loop: a 42 MB transcript takes ~0.3 s to parse, and
        # every millisecond of that is a millisecond in which no permission
        # prompt, cancel or event reaches any device on this host.
        return await asyncio.to_thread(
            lambda: transcript_store.pull_messages(
                chat_id,
                limit=limit,
                max_bytes=max_bytes,
                before_id=before_id_s or None,
            )
        )

    async def _transcript_index(self, params: dict[str, Any]) -> dict[str, Any]:
        chat_id = str(params.get("chatId") or "")
        if not chat_id:
            raise ValueError("chatId required")
        try:
            limit = max(1, min(int(params.get("limit") or 1000), 20000))
        except (TypeError, ValueError):
            limit = 1000
        return await asyncio.to_thread(
            transcript_store.message_index, chat_id, limit=limit
        )

    async def _transcript_fetch(self, params: dict[str, Any]) -> dict[str, Any]:
        chat_id = str(params.get("chatId") or "")
        if not chat_id:
            raise ValueError("chatId required")
        raw = params.get("ids") or []
        if not isinstance(raw, list):
            raise ValueError("ids must be a list")
        # Bounded so one request cannot build a reply past the NDJSON line
        # limit the transport reads with; the device already chunks its asks.
        ids = [str(i) for i in raw][:200]
        rows = await asyncio.to_thread(
            transcript_store.get_messages, chat_id, ids
        )
        return {
            "messages": rows,
            "bytes": sum(transcript_store.message_bytes(r) for r in rows),
        }

    async def _transcript_sync(self, params: dict[str, Any]) -> dict[str, Any]:
        chat_id = str(params.get("chatId") or "")
        if not chat_id:
            raise ValueError("chatId required")
        raw = params.get("messages") or []
        if not isinstance(raw, list):
            raise ValueError("messages must be a list")
        rows = [m for m in raw if isinstance(m, dict)]
        # Every app→host transcript write lands here, from this device and
        # from the catalog push that used to `cat >` the file behind the
        # daemon's back. Merge and count happen under one per-chat lock, so a
        # segment the worker appends mid-sync is neither lost nor miscounted.
        changed, count = await asyncio.to_thread(
            transcript_store.sync_messages, chat_id, rows
        )
        return {"ok": True, "changed": changed, "count": count}

    async def _cancel(self, params: dict[str, Any]) -> dict[str, Any]:
        chat_id = str(params.get("chatId") or "")
        w = self.workers.get(chat_id)
        if w:
            await w.cancel()
        return {"ok": True}

    async def _respond_permission(
        self, params: dict[str, Any]
    ) -> dict[str, Any]:
        chat_id = str(params.get("chatId") or "")
        request_id = str(params.get("requestId") or "")
        option_id = str(params.get("optionId") or "")
        w = self.workers.get(chat_id)
        if not w:
            raise RuntimeError("unknown chatId")
        await w.respond_permission(request_id, option_id)
        return {"ok": True}

    async def _set_mode(self, params: dict[str, Any]) -> dict[str, Any]:
        chat_id = str(params.get("chatId") or "")
        mode = str(params.get("mode") or params.get("modeId") or "")
        w = self.workers.get(chat_id)
        if not w:
            raise RuntimeError("unknown chatId")
        await w.set_mode(mode)
        return w.snapshot()

    async def _set_model(self, params: dict[str, Any]) -> dict[str, Any]:
        chat_id = str(params.get("chatId") or "")
        model_id = str(params.get("modelId") or "")
        w = self.workers.get(chat_id)
        if not w:
            raise RuntimeError("unknown chatId")
        await w.set_model(model_id)
        await self._patch_agent_record(chat_id, model_id=model_id)
        return w.snapshot()

    async def _refresh_models(self, params: dict[str, Any]) -> dict[str, Any]:
        chat_id = str(params.get("chatId") or "")
        if not chat_id:
            raise ValueError("chatId required")
        w = self._worker(chat_id)
        return await w.refresh_models(
            mcp_servers=params.get("mcpServers") or [],
        )

    async def _schedules_upsert(self, params: dict[str, Any]) -> dict[str, Any]:
        job = params.get("job") if isinstance(params.get("job"), dict) else params
        if not isinstance(job, dict):
            raise ValueError("job object required")
        saved = scheduler.save_job(job)
        return {"schedule": saved}

    async def _schedules_delete(self, params: dict[str, Any]) -> dict[str, Any]:
        job_id = str(params.get("id") or params.get("jobId") or "")
        if not job_id:
            raise ValueError("id required")
        ok = scheduler.delete_job(job_id)
        return {"ok": ok}

    async def _schedules_run_now(self, params: dict[str, Any]) -> dict[str, Any]:
        job_id = str(params.get("id") or params.get("jobId") or "")
        job = scheduler.load_job(job_id)
        if not job:
            raise RuntimeError("unknown schedule id")
        updated = await self.scheduler.run_job(job, force=True)
        return {"schedule": updated}


async def run_serve() -> None:
    paths.ensure_layout()
    # Redirect logs
    log = paths.log_path()
    sys.stdout.flush()
    sys.stderr.flush()
    # Keep stderr for nohup redirect from installer.

    daemon = Daemon()

    loop = asyncio.get_running_loop()
    stop = asyncio.Event()
    daemon._stop_event = stop

    def _stop(*_args: Any) -> None:
        stop.set()

    for sig in (signal.SIGINT, signal.SIGTERM):
        try:
            loop.add_signal_handler(sig, _stop)
        except NotImplementedError:
            pass

    serve_task = asyncio.create_task(daemon.start())

    def _served(task: asyncio.Task) -> None:
        # start() serves forever, so finishing means it failed. Without this
        # a daemon whose server never came up (e.g. no Unix sockets on
        # Windows) waited on [stop] forever as an orphan with no endpoint.
        if not task.cancelled() and task.exception() is not None:
            print(
                f"{diag.stamp()} ADSM serve failed: {task.exception()!r}",
                file=sys.stderr,
                flush=True,
            )
        stop.set()

    serve_task.add_done_callback(_served)
    await stop.wait()

    async def _shutdown() -> None:
        await daemon.scheduler.stop()
        await daemon.aclose()
        serve_task.cancel()
        try:
            await serve_task
        except asyncio.CancelledError:
            pass

    # Python 3.12's Server.wait_closed() blocks until every client hangs up,
    # so a phone bridge that stays attached would keep an old daemon alive
    # forever after an upgrade. Give the graceful path a few seconds, then go.
    try:
        await asyncio.wait_for(_shutdown(), timeout=5.0)
    except (asyncio.TimeoutError, asyncio.CancelledError):
        pass
    except Exception:  # noqa: BLE001
        pass

    # Only clean up files that belong to *this* process — a replacement
    # daemon may already own the socket and pid file.
    if owns_pid_file():
        transport.remove_endpoint()
        paths.pid_path().unlink(missing_ok=True)
