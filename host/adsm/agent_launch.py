"""Starting, adopting and killing one chat's agent process.

Everything between "the daemon wants an agent for this chat" and "there is a
process whose stdin and stdout ADSM owns": the tmux session, the `run.sh` it
executes, the 0600 env file carrying the API key, the stdin FIFO and its
holder, and the liveness/kill primitives. On Windows the same contract is
served by a daemon-owned child process (see [winproc]).

No ACP in here. The JSON-RPC session that runs over the pipes this module
opens lives in [worker].
"""

from __future__ import annotations

import os
import shlex
import subprocess
import sys
import time
from typing import Optional

from . import diag, paths
from . import winproc

IS_WINDOWS = sys.platform == "win32"


def _shell_quote(s: str) -> str:
    return shlex.quote(s)


def _agent_argv(
    provider: str, full_access: bool, model_id: Optional[str]
) -> list[str]:
    """Arguments after the agent binary (shared by run.sh and Windows)."""
    if provider in ("claude", "codex"):
        # claude-agent-acp and codex-acp are bare stdio ACP agents: model,
        # reasoning effort and the approval preset are set per session over RPC.
        return []
    model = ["--model", model_id] if provider == "cursor" and model_id else []
    if full_access:
        return model + ["--force", "--approve-mcps", "--trust", "acp"]
    return model + ["acp"]


def _agent_env(
    provider: str, api_key: Optional[str], model_id: Optional[str]
) -> dict[str, str]:
    """Secrets and model selection passed to the agent process."""
    env: dict[str, str] = {}
    if api_key:
        if provider == "claude":
            env["ANTHROPIC_API_KEY"] = api_key
        elif provider == "codex":
            env["OPENAI_API_KEY"] = api_key
        else:
            env["CURSOR_API_KEY"] = api_key
    if provider == "claude" and model_id:
        env["CLAUDE_ACP_MODEL"] = model_id
    return env


def _run_script(
    *,
    dir_path: str,
    cwd: str,
    binary: str,
    provider: str,
    full_access: bool,
    model_id: Optional[str] = None,
) -> str:
    q = _shell_quote
    agent_args = " ".join(
        q(a) for a in _agent_argv(provider, full_access, model_id)
    )
    skip_perms = (
        "export CLAUDE_ACP_SKIP_PERMISSIONS=true\n"
        if provider == "claude" and full_access
        else ""
    )
    exec_line = q(binary) if not agent_args else f"{q(binary)} {agent_args}"
    return f"""#!/bin/sh
DIR={q(dir_path)}

if [ -f "$DIR/env" ]; then
  . "$DIR/env"
  rm -f "$DIR/env"
fi

{skip_perms}for d in "$HOME"/.nvm/versions/node/*/bin; do
  [ -d "$d" ] && PATH="$d:$PATH"
done
export PATH="$HOME/.local/bin:$HOME/.cursor/bin:/usr/local/bin:/opt/homebrew/bin:$PATH"
cd {q(cwd)} || exit 1

sleep 2147483647 > "$DIR/in" &
echo $! > "$DIR/holder.pid"

exec < "$DIR/in"
exec >> "$DIR/out.jsonl"
exec 2>> "$DIR/err.log"

if command -v stdbuf >/dev/null 2>&1; then
  exec stdbuf -oL -eL {exec_line}
fi
exec {exec_line}
"""


def _env_file(
    provider: str,
    api_key: Optional[str],
    model_id: Optional[str] = None,
) -> Optional[str]:
    lines: list[str] = []
    for key, value in _agent_env(provider, api_key, model_id).items():
        lines.append(f"{key}={_shell_quote(value)}")
        lines.append(f"export {key}")
    if not lines:
        return None
    return "\n".join(lines) + "\n"


def ensure_tmux_worker(
    *,
    chat_id: str,
    cwd: str,
    binary: str,
    provider: str = "cursor",
    api_key: Optional[str] = None,
    full_access: bool = True,
    model_id: Optional[str] = None,
) -> tuple[str, int]:
    """Start or adopt tmux worker. Returns (state, journal_size)."""
    dir_path = paths.session_dir(chat_id)
    tmux = paths.tmux_session_name(chat_id)
    dir_path.mkdir(parents=True, exist_ok=True)
    os.chmod(dir_path, 0o700)

    run_sh = _run_script(
        dir_path=str(dir_path),
        cwd=cwd,
        binary=binary,
        provider=provider,
        full_access=full_access,
        model_id=model_id,
    )
    (dir_path / "run.sh").write_text(run_sh, encoding="utf-8")
    os.chmod(dir_path / "run.sh", 0o755)

    fifo = dir_path / "in"
    if not fifo.exists():
        os.mkfifo(fifo, 0o600)
    journal = dir_path / "out.jsonl"
    journal.touch(exist_ok=True)

    want = "1" if full_access else "0"
    marker = dir_path / "full_access"
    have = marker.read_text(encoding="utf-8").strip() if marker.exists() else ""
    model_marker = dir_path / "desired_model"
    want_model = model_id or ""
    have_model = (
        model_marker.read_text(encoding="utf-8").strip()
        if model_marker.exists()
        else ""
    )

    env_body = _env_file(provider, api_key, model_id)

    def _write_env() -> None:
        if env_body is None:
            return
        env_path = dir_path / "env"
        env_path.write_text(env_body, encoding="utf-8")
        os.chmod(env_path, 0o600)

    def _tmux_alive() -> bool:
        r = subprocess.run(
            ["tmux", "has-session", "-t", tmux],
            capture_output=True,
        )
        return r.returncode == 0

    def _start() -> None:
        _write_env()
        marker.write_text(want, encoding="utf-8")
        model_marker.write_text(want_model, encoding="utf-8")
        r = subprocess.run(
            [
                "tmux",
                "new-session",
                "-d",
                "-s",
                tmux,
                "-c",
                cwd,
                f"sh {dir_path / 'run.sh'}",
            ],
            capture_output=True,
            text=True,
        )
        if r.returncode != 0:
            env_path = dir_path / "env"
            if env_path.exists():
                env_path.unlink(missing_ok=True)
            raise RuntimeError(
                f"tmux start failed: {r.stderr.strip() or r.stdout.strip() or r.returncode}"
            )

    if _tmux_alive():
        if have == want and have_model == want_model:
            state = "RUNNING"
        else:
            subprocess.run(
                ["tmux", "kill-session", "-t", tmux],
                capture_output=True,
            )
            _start()
            state = "RESTARTED"
    else:
        journal.write_text("", encoding="utf-8")
        _start()
        state = "STARTED"

    size = journal.stat().st_size if journal.exists() else 0
    return state, size


def ensure_agent_worker(
    *,
    chat_id: str,
    cwd: str,
    binary: str,
    provider: str = "cursor",
    api_key: Optional[str] = None,
    full_access: bool = True,
    model_id: Optional[str] = None,
) -> tuple[str, int]:
    """Start or adopt this chat's agent process. Returns (state, journal_size)."""
    if not IS_WINDOWS:
        return ensure_tmux_worker(
            chat_id=chat_id,
            cwd=cwd,
            binary=binary,
            provider=provider,
            api_key=api_key,
            full_access=full_access,
            model_id=model_id,
        )
    env = _agent_env(provider, api_key, model_id)
    if provider == "claude" and full_access:
        env["CLAUDE_ACP_SKIP_PERMISSIONS"] = "true"
    return winproc.ensure_worker(
        chat_id=chat_id,
        cwd=cwd,
        binary=binary,
        argv=_agent_argv(provider, full_access, model_id),
        env=env,
        full_access=full_access,
        model_id=model_id,
    )


def agent_alive(chat_id: str) -> bool:
    if IS_WINDOWS:
        return winproc.alive(chat_id)
    r = subprocess.run(
        ["tmux", "has-session", "-t", paths.tmux_session_name(chat_id)],
        capture_output=True,
    )
    return r.returncode == 0


def kill_agent(chat_id: str, reason: str = "unspecified") -> None:
    """Stop this chat's agent process, on the record.

    Every death used to be anonymous: three call sites in [worker] plus the
    idle reaper, none of them logged, so "why did my agent disconnect?" could
    only be answered by elimination from timestamps. The reason is mandatory in
    spirit — the default exists so an old caller cannot crash, not so a new
    one can stay quiet.
    """
    diag.log(f"ADSM kill_agent: {chat_id} — {reason}")
    if IS_WINDOWS:
        winproc.kill(chat_id)
        return
    subprocess.run(
        ["tmux", "kill-session", "-t", paths.tmux_session_name(chat_id)],
        capture_output=True,
    )


class _FifoInput:
    """Write end of the tmux worker's stdin FIFO."""

    def __init__(self, fd: int) -> None:
        self._fd = fd

    def write(self, data: bytes) -> None:
        # FIFO may briefly block; retry with a hard deadline so a stalled
        # reader cannot freeze the journal tail (and leave permissions
        # unanswered).
        remaining = data
        deadline = time.monotonic() + 5.0
        while remaining:
            try:
                n = os.write(self._fd, remaining)
                remaining = remaining[n:]
            except BlockingIOError:
                if time.monotonic() >= deadline:
                    raise TimeoutError(
                        f"FIFO write timed out ({len(data) - len(remaining)}/"
                        f"{len(data)} bytes)"
                    )
                time.sleep(0.01)

    def close(self) -> None:
        try:
            os.close(self._fd)
        except OSError:
            pass


class _PipeInput:
    """Stdin pipe of a Windows agent process (owned by winproc)."""

    def __init__(self, chat_id: str) -> None:
        self._chat_id = chat_id

    def write(self, data: bytes) -> None:
        winproc.write(self._chat_id, data)

    def close(self) -> None:
        # The pipe lives as long as the process; kill_agent closes it.
        pass
