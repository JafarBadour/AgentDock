"""Keep ACP worker process trees from bloating host RAM.

Claude ACP has been observed to leave multiple `claude` SDK child processes
alive under one `claude-agent-acp` parent after session/new or resume cycles.
Each child is typically 200–300 MB RSS — a handful looks like “ADSM used 1 GB”.
"""

from __future__ import annotations

import os
import signal
import subprocess
import sys
import time
from pathlib import Path
from typing import Optional


# Journals grow with every ACP stream line. Cap disk + future tail memory.
JOURNAL_MAX_BYTES = 8 * 1024 * 1024
JOURNAL_KEEP_BYTES = 2 * 1024 * 1024


def tmux_pane_pid(tmux_session: str) -> Optional[int]:
    try:
        r = subprocess.run(
            ["tmux", "list-panes", "-t", tmux_session, "-F", "#{pane_pid}"],
            capture_output=True,
            text=True,
            timeout=3,
        )
    except (OSError, subprocess.TimeoutExpired):
        return None
    if r.returncode != 0:
        return None
    for line in r.stdout.splitlines():
        line = line.strip()
        if line.isdigit():
            return int(line)
    return None


def _procfs_available() -> bool:
    return Path("/proc/self/stat").exists()


def _parse_etime(text: str) -> float:
    """`ps` elapsed time (`[[dd-]hh:]mm:ss`) in seconds."""
    rest = text.strip()
    days = 0.0
    if "-" in rest:
        head, _, rest = rest.partition("-")
        try:
            days = float(head)
        except ValueError:
            days = 0.0
    try:
        parts = [float(p) for p in rest.split(":")]
    except ValueError:
        return 0.0
    seconds = 0.0
    for part in parts:
        seconds = seconds * 60 + part
    return days * 86400 + seconds


def _ps_snapshot() -> dict[int, tuple[int, float, str]]:
    """`{pid: (ppid, start_key, cmdline)}` for every process, read from `ps`.

    macOS and the BSDs have no procfs, so the /proc readers below each
    returned nothing and the reaper concluded there was never more than one
    child. That is how one laptop accumulated five ~250 MB `claude` orphans
    under a single live adapter. `ps` is the portable handle.
    """
    try:
        r = subprocess.run(
            ["ps", "-Ao", "pid=,ppid=,etime=,args="],
            capture_output=True,
            text=True,
            timeout=5,
        )
    except (OSError, subprocess.TimeoutExpired):
        return {}
    if r.returncode != 0:
        return {}
    table: dict[int, tuple[int, float, str]] = {}
    for line in r.stdout.splitlines():
        parts = line.split(None, 3)
        if len(parts) < 4:
            continue
        try:
            pid = int(parts[0])
            ppid = int(parts[1])
        except ValueError:
            continue
        # `ps` reports elapsed time, not start time: the longer a process has
        # run the earlier it began, so negate to keep "larger key = newer".
        table[pid] = (ppid, -_parse_etime(parts[2]), parts[3])
    return table


def _cmdline(pid: int) -> str:
    try:
        raw = Path(f"/proc/{pid}/cmdline").read_bytes()
    except OSError:
        return ""
    return raw.replace(b"\0", b" ").decode("utf-8", "replace")


def _start_time(pid: int) -> float:
    try:
        # field 22 (1-based) of /proc/pid/stat is starttime in clock ticks
        stat = Path(f"/proc/{pid}/stat").read_text(encoding="utf-8")
        # comm can contain spaces/parens — split after last ')'
        rest = stat.rsplit(")", 1)[-1].strip().split()
        return float(rest[19]) if len(rest) > 19 else float(pid)
    except (OSError, IndexError, ValueError):
        return float(pid)


def _children(pid: int) -> list[int]:
    out: list[int] = []
    try:
        for ent in Path("/proc").iterdir():
            if not ent.name.isdigit():
                continue
            child = int(ent.name)
            try:
                status = (ent / "status").read_text(encoding="utf-8")
            except OSError:
                continue
            for line in status.splitlines():
                if line.startswith("PPid:"):
                    try:
                        ppid = int(line.split()[1])
                    except (IndexError, ValueError):
                        break
                    if ppid == pid:
                        out.append(child)
                    break
    except OSError:
        pass
    return out


def _descendants(root: int) -> list[int]:
    return _walk(root, _children)


def _walk(root: int, children_of) -> list[int]:
    found: list[int] = []
    stack = [root]
    seen = {root}
    while stack:
        pid = stack.pop()
        for child in children_of(pid):
            if child in seen:
                continue
            seen.add(child)
            found.append(child)
            stack.append(child)
    return found


def _is_claude_sdk(cmdline: str) -> bool:
    c = cmdline.lower()
    return "claude-agent-sdk" in c or (
        "/claude" in c and "stream-json" in c
    )


def list_claude_sdk_pids(acp_pid: int) -> list[tuple[int, float]]:
    """Return (pid, start_time) for Claude SDK processes under [acp_pid]."""
    rows: list[tuple[int, float]] = []
    if _procfs_available():
        for pid in _descendants(acp_pid):
            if _is_claude_sdk(_cmdline(pid)):
                rows.append((pid, _start_time(pid)))
    else:
        table = _ps_snapshot()
        kids: dict[int, list[int]] = {}
        for pid, (ppid, _start, _cmd) in table.items():
            kids.setdefault(ppid, []).append(pid)
        for pid in _walk(acp_pid, lambda p: kids.get(p, [])):
            _ppid, start, cmd = table[pid]
            if _is_claude_sdk(cmd):
                rows.append((pid, start))
    rows.sort(key=lambda r: r[1])
    return rows


def reap_extra_claude_children(acp_pid: int) -> int:
    """Keep the newest Claude SDK child; SIGTERM the rest. Returns killed count."""
    # POSIX only: on Windows `os.kill(pid, 0)` terminates instead of probing,
    # and there is no /proc to find the children with.
    if sys.platform == "win32":
        return 0
    rows = list_claude_sdk_pids(acp_pid)
    if len(rows) <= 1:
        return 0
    keep = rows[-1][0]
    killed = 0
    for pid, _ in rows[:-1]:
        if pid == keep:
            continue
        try:
            os.kill(pid, signal.SIGTERM)
            killed += 1
        except OSError:
            pass
    if killed:
        # Brief grace, then SIGKILL leftovers.
        time.sleep(0.4)
        for pid, _ in rows[:-1]:
            try:
                os.kill(pid, 0)
            except OSError:
                continue
            try:
                os.kill(pid, signal.SIGKILL)
            except OSError:
                pass
    return killed


def reap_claude_children_for_tmux(tmux_session: str) -> int:
    pane = tmux_pane_pid(tmux_session)
    if pane is None:
        return 0
    return reap_extra_claude_children(pane)


def trim_journal_file(
    path: Path,
    *,
    max_bytes: int = JOURNAL_MAX_BYTES,
    keep_bytes: int = JOURNAL_KEEP_BYTES,
) -> int:
    """If journal exceeds [max_bytes], keep only the trailing [keep_bytes].

    Returns how many leading bytes were dropped (0 when nothing was trimmed),
    because the worker tailing this file has to move its own offset down by
    exactly that much — a shrink it cannot explain reads as a restart, and it
    then replays the kept window as live ACP.
    """
    try:
        size = path.stat().st_size
    except OSError:
        return 0
    if size <= max_bytes:
        return 0
    try:
        with path.open("rb") as fh:
            fh.seek(max(0, size - keep_bytes))
            # Align to next newline so we don't leave a torn JSON line.
            fh.readline()
            data = fh.read()
        path.write_bytes(data)
        return max(0, size - len(data))
    except OSError:
        return 0


# ---------------------------------------------------------------------------
# Stray daemons
# ---------------------------------------------------------------------------

def _executable_token(args: str) -> str:
    """The interpreter a command line starts with, quotes and all removed.

    Windows reports `"C:\\Program Files\\Python\\python.exe" -m adsm serve`,
    where a plain `split()` leaves `"C:\\Program` as the first token and the
    daemon looks like something else entirely.
    """
    text = args.strip()
    if text.startswith('"'):
        end = text.find('"', 1)
        head = text[1:end] if end > 0 else text[1:]
    else:
        head = text.split(None, 1)[0] if text else ""
    return head.replace("\\", "/").rsplit("/", 1)[-1].lower()


def is_adsm_daemon_cmdline(args: str) -> bool:
    """True for `<something>/python3.x -m adsm serve` and nothing else.

    Both ends matter. The interpreter check is case-insensitive because
    Homebrew's framework build runs as `Python`, which is how a lowercase
    `pkill -f '[p]ython…'` missed every daemon on macOS and let one pile up
    per restart (21 on one laptop, the oldest 106 days). The trailing check
    keeps us off any shell whose command line merely *mentions* the daemon —
    the install script's own `pkill` line, a `grep` — which a substring match
    killed on the first live run.
    """
    tokens = args.split()
    if len(tokens) < 4 or tokens[-3:] != ["-m", "adsm", "serve"]:
        return False
    exe = _executable_token(args)
    return exe.startswith("python") or exe.startswith("pythonw")


def is_adsm_daemon_process(image: str, args: str) -> bool:
    """[is_adsm_daemon_cmdline] for a host that also reports the image name.

    Windows is the reason this exists. Its CSV loses the quotes around an
    interpreter path, so `"C:\\Program Files\\Python312\\python.exe" -m adsm
    serve` arrives as something whose first whitespace-separated token is
    `C:\\Program` — unrecognisable as an interpreter, while
    `cmd.exe /c python -m adsm serve` looks like one. The image name settles
    it without guessing where the quotes were.
    """
    tokens = args.split()
    if len(tokens) < 4 or tokens[-3:] != ["-m", "adsm", "serve"]:
        return False
    exe = (image or "").replace("\\", "/").rsplit("/", 1)[-1].lower()
    if exe:
        return exe.startswith("python")
    return is_adsm_daemon_cmdline(args)


def parse_windows_process_table(text: str) -> list[tuple[int, str, str]]:
    """`(pid, image, command line)` rows out of `wmic process ... /format:csv`.

    wmic emits a blank first line, repeats the header, and quotes any field
    containing a comma. Parsed with the csv module rather than a split so a
    path like `C:\\Users\\a,b\\python.exe` does not shift the pid column.
    """
    import csv
    import io

    rows: list[tuple[int, str, str]] = []
    lines = [ln for ln in text.splitlines() if ln.strip()]
    if not lines:
        return rows
    header: list[str] = []
    for raw in lines:
        fields = next(csv.reader(io.StringIO(raw)))
        lowered = [f.strip().lower() for f in fields]
        if "processid" in lowered and "commandline" in lowered:
            header = lowered
            continue
        if not header or len(fields) != len(header):
            continue
        record = dict(zip(header, fields))
        try:
            pid = int(str(record.get("processid") or "").strip())
        except ValueError:
            continue
        rows.append(
            (
                pid,
                str(record.get("name") or "").strip(),
                str(record.get("commandline") or "").strip(),
            )
        )
    return rows


def _windows_process_table() -> list[tuple[int, str, str]]:
    """Every process with its command line, on a host with no `ps`."""
    no_window = getattr(subprocess, "CREATE_NO_WINDOW", 0)
    commands = [
        [
            "wmic",
            "process",
            "get",
            "commandline,name,processid",
            "/format:csv",
        ],
        [
            "powershell",
            "-NoProfile",
            "-NonInteractive",
            "-Command",
            "Get-CimInstance Win32_Process | "
            "Select-Object ProcessId,Name,CommandLine | "
            "ConvertTo-Csv -NoTypeInformation",
        ],
    ]
    for cmd in commands:
        try:
            r = subprocess.run(
                cmd,
                capture_output=True,
                text=True,
                check=False,
                timeout=20,
                creationflags=no_window,
            )
        except (OSError, subprocess.TimeoutExpired):
            continue
        rows = parse_windows_process_table(r.stdout or "")
        if rows:
            return rows
    return []


def list_adsm_daemon_pids() -> list[int]:
    """Every `python -m adsm serve` process on this host, by pid.

    See [is_adsm_daemon_cmdline] for what counts. Windows used to be excluded
    outright, so a PC accumulated one daemon per restart exactly the way the
    Macs did before the sweep existed — each one adopting every session
    directory and running its own idle reaper over the same `~/.agentdock`.
    `wmic` (PowerShell where it has been removed) is that host's `ps`.
    """
    if os.name == "nt":
        return [
            pid
            for pid, image, args in _windows_process_table()
            if is_adsm_daemon_process(image, args)
        ]
    try:
        r = subprocess.run(
            ["ps", "-eo", "pid=,args="],
            capture_output=True,
            text=True,
            check=False,
        )
    except OSError:
        return []
    out: list[int] = []
    for line in r.stdout.splitlines():
        parts = line.strip().split(None, 1)
        if len(parts) != 2:
            continue
        pid_s, args = parts
        if not is_adsm_daemon_cmdline(args):
            continue
        try:
            out.append(int(pid_s))
        except ValueError:
            continue
    return out


def _pid_alive(pid: int) -> bool:
    if os.name == "nt":
        # `os.kill(pid, 0)` is TerminateProcess on Windows, not a probe: it
        # would kill the very process it is asked about.
        return pid in {p for p, _image, _args in _windows_process_table()}
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    except PermissionError:
        return True
    return True


def _terminate_windows(pid: int, _sig: int) -> None:
    """`taskkill /T /F` — the whole agent tree, not just the daemon."""
    subprocess.run(
        ["taskkill", "/T", "/F", "/PID", str(pid)],
        capture_output=True,
        check=False,
        creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0),
    )


def reap_stray_daemons(
    keep_pid: int,
    *,
    pids: Optional[list[int]] = None,
    kill=None,
    sleep=time.sleep,
    alive=_pid_alive,
    grace: float = 2.0,
) -> list[int]:
    """Stop every ADSM daemon except [keep_pid]; returns the pids signalled.

    Two daemons over one `~/.agentdock` is not redundancy, it is a split
    brain: each adopts every session directory, each runs the idle reaper,
    and the one no device is subscribed to kills workers after 15 minutes
    while the other still has a phone watching them. SIGTERM first so the
    loser can skip its own cleanup (it does not own the pid file), SIGKILL
    whatever is still there after [grace] seconds.

    Windows has no SIGTERM worth sending, so there the first signal is
    already `taskkill /T /F` and the grace loop just confirms it landed.
    """
    if kill is None:
        kill = _terminate_windows if os.name == "nt" else os.kill
    me = os.getpid()
    targets = [
        p
        for p in (pids if pids is not None else list_adsm_daemon_pids())
        if p not in (keep_pid, me)
    ]
    if not targets:
        return []
    for p in targets:
        try:
            kill(p, signal.SIGTERM)
        except ProcessLookupError:
            continue
        except PermissionError:
            continue
    deadline = time.monotonic() + grace
    pending = list(targets)
    while pending and time.monotonic() < deadline:
        sleep(0.1)
        pending = [p for p in pending if alive(p)]
    # Windows has no SIGKILL at all, and `taskkill /F` was already the first
    # attempt there, so repeating SIGTERM is the honest no-op.
    hard = getattr(signal, "SIGKILL", signal.SIGTERM)
    for p in pending:
        try:
            kill(p, hard)
        except (ProcessLookupError, PermissionError):
            continue
    return targets

