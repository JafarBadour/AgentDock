"""CLI entrypoints: serve / client / status."""

from __future__ import annotations

import argparse
import asyncio
import os
import sys
from pathlib import Path

from . import paths, protocol, transport


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(prog="agentdock-adsm")
    sub = parser.add_subparsers(dest="cmd", required=True)

    sub.add_parser("serve", help="Run the ADSM daemon")
    sub.add_parser(
        "client", help="Stdio NDJSON proxy to the daemon socket (for SSH)"
    )
    sub.add_parser("status", help="Ping the daemon and print status")
    sub.add_parser("stop", help="Shut down the ADSM daemon if it is running")
    p_ensure = sub.add_parser("ensure-running", help="Start daemon if needed")
    p_ensure.add_argument(
        "--python",
        default=sys.executable,
        help="Python used to spawn the daemon",
    )

    args = parser.parse_args(argv)

    if args.cmd == "serve":
        from .daemon import run_serve

        asyncio.run(run_serve())
        return 0
    if args.cmd == "client":
        return asyncio.run(_client())
    if args.cmd == "status":
        return asyncio.run(_status())
    if args.cmd == "stop":
        return asyncio.run(_stop())
    if args.cmd == "ensure-running":
        return _ensure_running(args.python)
    return 1


def _daemon_alive() -> bool:
    if not transport.endpoint_exists():
        return False
    try:
        return asyncio.run(_ping_ok())
    except Exception:  # noqa: BLE001
        return False


async def _ping_ok() -> bool:
    try:
        reader, writer = await transport.open_connection()
    except Exception:  # noqa: BLE001
        return False
    try:
        writer.write(protocol.encode({"id": 1, "method": "ping", "params": {}}))
        await writer.drain()
        line = await asyncio.wait_for(reader.readline(), timeout=3.0)
        msg = protocol.decode_line(line.decode("utf-8", "replace"))
        return bool(msg and "result" in msg)
    finally:
        writer.close()
        try:
            await writer.wait_closed()
        except Exception:  # noqa: BLE001
            pass


def _ensure_running(python: str) -> int:
    paths.ensure_layout()
    if _daemon_alive():
        _stop_strays()
        print("ADSM already running")
        return 0

    # Stale socket / endpoint file.
    transport.remove_endpoint()

    # Locate package root (parent of adsm/).
    pkg_root = Path(__file__).resolve().parent.parent
    env = os.environ.copy()
    pp = env.get("PYTHONPATH", "")
    env["PYTHONPATH"] = (
        f"{pkg_root}{os.pathsep}{pp}" if pp else str(pkg_root)
    )

    import subprocess

    log = paths.log_path()
    cmd = [python, "-m", "adsm", "serve"]
    logf = open(log, "a", encoding="utf-8")
    _spawn_detached(
        cmd,
        env=env,
        stdin=subprocess.DEVNULL,
        stdout=logf,
        stderr=subprocess.STDOUT,
        cwd=str(pkg_root),
    )

    for _ in range(40):
        if _daemon_alive():
            print("ADSM started")
            return 0
        import time

        time.sleep(0.1)
    print("ADSM failed to start — see", log, file=sys.stderr)
    return 1


def _live_pid() -> int:
    """Pid of the daemon answering on the socket, 0 when unknown."""
    try:
        return int(asyncio.run(_daemon_status()).get("pid") or 0)
    except Exception:  # noqa: BLE001
        return 0


async def _daemon_status() -> dict:
    reader, writer = await transport.open_connection()
    try:
        writer.write(
            protocol.encode({"id": 1, "method": "daemon.status", "params": {}})
        )
        await writer.drain()
        line = await asyncio.wait_for(reader.readline(), timeout=3.0)
        msg = protocol.decode_line(line.decode("utf-8", "replace")) or {}
        result = msg.get("result")
        return result if isinstance(result, dict) else {}
    finally:
        writer.close()
        try:
            await writer.wait_closed()
        except Exception:  # noqa: BLE001
            pass


def _stop_strays() -> None:
    """Every `adsm serve` except the one on the socket is a leftover."""
    from . import process_hygiene

    keep = _live_pid()
    if not keep:
        return
    reaped = process_hygiene.reap_stray_daemons(keep)
    if reaped:
        print(f"ADSM stopped {len(reaped)} stray daemon(s): {sorted(reaped)}")


def _spawn_detached(cmd: list[str], **kwargs) -> None:
    """Start the daemon so it outlives the client that launched it."""
    import subprocess

    if not transport.IS_WINDOWS:
        subprocess.Popen(cmd, start_new_session=True, **kwargs)
        return
    # No console, own process group, not tied to the launching console. Try
    # to leave the parent's job too: AgentHorde (or a terminal) may run in a
    # job that kills its children when it closes.
    flags = (
        subprocess.DETACHED_PROCESS
        | subprocess.CREATE_NEW_PROCESS_GROUP
        | subprocess.CREATE_NO_WINDOW
    )
    try:
        subprocess.Popen(
            cmd, creationflags=flags | subprocess.CREATE_BREAKAWAY_FROM_JOB, **kwargs
        )
    except OSError:
        subprocess.Popen(cmd, creationflags=flags, **kwargs)


async def _status() -> int:
    if not transport.endpoint_exists():
        # Name the build even with nothing listening: "which code is installed
        # here" is the first question when a daemon will not come up, and the
        # digest file outlives the process that was meant to report it.
        print(
            "ADSM not running (no socket; installed build "
            f"{paths.read_build('unknown')})"
        )
        return 1
    try:
        reader, writer = await transport.open_connection()
    except Exception as e:  # noqa: BLE001
        print(f"ADSM unreachable: {e}")
        return 1
    writer.write(
        protocol.encode({"id": 1, "method": "daemon.status", "params": {}})
    )
    await writer.drain()
    line = await reader.readline()
    print(line.decode("utf-8", "replace").rstrip())
    writer.close()
    await writer.wait_closed()
    return 0


def _force_kill() -> None:
    import subprocess

    if transport.IS_WINDOWS:
        _force_kill_windows()
        return

    # Matches python3 / python3.12 / python; bracketed so no shell whose
    # command line quotes this pattern can match itself.
    import time

    # `[Pp]`: Homebrew's framework interpreter runs as `Python`, and a
    # lowercase pattern left every macOS daemon alive across restarts.
    pattern = "[Pp]ython[0-9.]* -m adsm serve"
    subprocess.run(["pkill", "-f", pattern], check=False, capture_output=True)
    for _ in range(10):
        alive = subprocess.run(
            ["pgrep", "-f", pattern], check=False, capture_output=True
        )
        if alive.returncode != 0:
            break
        time.sleep(0.5)
    subprocess.run(
        ["pkill", "-KILL", "-f", pattern], check=False, capture_output=True
    )
    transport.remove_endpoint()
    pid = paths.pid_path()
    if pid.exists():
        try:
            pid.unlink()
        except OSError:
            pass


def _force_kill_windows() -> None:
    """No pkill on Windows: kill the daemon (and its agents) by pid file."""
    import subprocess

    pid_file = paths.pid_path()
    try:
        pid = int(pid_file.read_text(encoding="utf-8").strip())
    except (OSError, ValueError):
        pid = 0
    # A stale pid file may name a pid Windows has since reused; only kill it
    # when it is still a Python process.
    image = ""
    if pid > 0:
        listing = subprocess.run(
            ["tasklist", "/FI", f"PID eq {pid}", "/FO", "CSV", "/NH"],
            capture_output=True,
            text=True,
            creationflags=subprocess.CREATE_NO_WINDOW,
        )
        image = listing.stdout.strip().split(",", 1)[0].strip('"').lower()
    if image.startswith("python"):
        subprocess.run(
            ["taskkill", "/T", "/F", "/PID", str(pid)],
            capture_output=True,
            creationflags=subprocess.CREATE_NO_WINDOW,
        )
    transport.remove_endpoint()
    pid_file.unlink(missing_ok=True)


async def _stop() -> int:
    """Ask the daemon to exit; fall back to pkill if the socket is stale."""
    if transport.endpoint_exists():
        try:
            reader, writer = await transport.open_connection()
            try:
                writer.write(
                    protocol.encode(
                        {"id": 1, "method": "daemon.shutdown", "params": {}}
                    )
                )
                await writer.drain()
                try:
                    await asyncio.wait_for(reader.readline(), timeout=3.0)
                except Exception:  # noqa: BLE001
                    pass
            finally:
                writer.close()
                try:
                    await writer.wait_closed()
                except Exception:  # noqa: BLE001
                    pass
            for _ in range(20):
                if not await _ping_ok():
                    print("ADSM stopped")
                    return 0
                await asyncio.sleep(0.1)
        except Exception:  # noqa: BLE001
            pass

    await asyncio.to_thread(_force_kill)
    if await _ping_ok():
        print("ADSM still running after stop", file=sys.stderr)
        return 1
    print("ADSM stopped")
    return 0


async def _client() -> int:
    """Bridge stdio ↔ daemon socket (one long-lived SSH channel)."""
    paths.ensure_layout()
    if not (transport.endpoint_exists() and await _ping_ok()):
        # Best-effort auto-start (also replaces a stale endpoint). It runs its
        # own event loop, so keep it off this one. Its status lines go to
        # stderr: stdout is the NDJSON channel.
        import contextlib

        with contextlib.redirect_stdout(sys.stderr):
            await asyncio.to_thread(_ensure_running, sys.executable)
    try:
        reader, writer = await transport.open_connection()
    except Exception as e:  # noqa: BLE001
        sys.stderr.write(f"ADSM connect failed: {e}\n")
        return 1

    async def stdin_to_sock() -> None:
        loop = asyncio.get_running_loop()
        while True:
            line = await loop.run_in_executor(None, sys.stdin.buffer.readline)
            if not line:
                break
            writer.write(line)
            await writer.drain()
        writer.close()

    async def sock_to_stdout() -> None:
        while True:
            data = await reader.read(65536)
            if not data:
                break
            sys.stdout.buffer.write(data)
            sys.stdout.buffer.flush()

    t1 = asyncio.create_task(stdin_to_sock())
    t2 = asyncio.create_task(sock_to_stdout())
    done, pending = await asyncio.wait(
        {t1, t2}, return_when=asyncio.FIRST_COMPLETED
    )
    for t in pending:
        t.cancel()
    try:
        writer.close()
        await writer.wait_closed()
    except Exception:  # noqa: BLE001
        pass
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
