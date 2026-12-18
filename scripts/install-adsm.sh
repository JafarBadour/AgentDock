#!/usr/bin/env bash
# AgentHorde — install / start ADSM (AgentHorde Session Manager) on the host.
#
#   curl -fsSL https://raw.githubusercontent.com/JafarBadour/AgentDock/main/scripts/install-adsm.sh | bash
#
# Idempotent. Copies the Python package next to this install or from a
# sibling checkout, then ensures the daemon is running.

set -euo pipefail

say() { printf '\n==> %s\n' "$*"; }
ok() { printf '    ✓ %s\n' "$*"; }
warn() { printf '    ! %s\n' "$*" >&2; }

DEST_SHARE="${HOME}/.local/share/agentdock"
DEST_BIN="${HOME}/.local/bin"
REPO_URL="${AGENTDOCK_ADSM_URL:-https://raw.githubusercontent.com/JafarBadour/AgentDock/main}"

mkdir -p "$DEST_SHARE" "$DEST_BIN"
export PATH="$DEST_BIN:$PATH"

# Prefer a local host/ tree (when installing from a git checkout).
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" 2>/dev/null && pwd || true)"
LOCAL_HOST=""
if [ -n "${SCRIPT_DIR}" ] && [ -d "${SCRIPT_DIR}/../host/adsm" ]; then
  LOCAL_HOST="$(cd "${SCRIPT_DIR}/../host" && pwd)"
elif [ -d "$(pwd)/host/adsm" ]; then
  LOCAL_HOST="$(pwd)/host"
fi

say "AgentHorde · ADSM install"

# Keep in sync with `kBundledAdsmFiles` / `kBundledArchonFiles` in
# lib/services/adsm_bundle.dart — adsm_version_sync_test asserts both lists
# match. A missing module is an ImportError on the first `-m adsm`, which is
# how the documented one-liner (and the in-app GitHub fallback) used to fail.
ADSM_MODULES="__init__.py __main__.py paths.py protocol.py diag.py worker.py agent_launch.py provider_capabilities.py daemon.py cli.py scheduler.py transcript.py process_hygiene.py images.py transport.py winproc.py"
ARCHON_MODULES="__init__.py __main__.py paths.py store.py triggers.py directory.py cli.py daemon.py"

if [ -n "$LOCAL_HOST" ]; then
  ok "using local package at $LOCAL_HOST"
  rm -rf "$DEST_SHARE/host"
  mkdir -p "$DEST_SHARE/host"
  cp -R "$LOCAL_HOST/adsm" "$DEST_SHARE/host/"
  # The adsm wrapper and the archon wrapper share one PYTHONPATH; without the
  # package, Archon's skill runs `archon agents` and gets "command not found".
  [ -d "$LOCAL_HOST/archon" ] && cp -R "$LOCAL_HOST/archon" "$DEST_SHARE/host/"
else
  say "fetching ADSM sources from GitHub"
  TMP="$(mktemp -d)"
  cleanup() { rm -rf "$TMP"; }
  trap cleanup EXIT
  # Sparse-ish: pull individual modules.
  mkdir -p "$TMP/adsm" "$TMP/archon"
  for f in $ADSM_MODULES; do
    curl -fsSL "$REPO_URL/host/adsm/$f" -o "$TMP/adsm/$f"
  done
  for f in $ARCHON_MODULES; do
    curl -fsSL "$REPO_URL/host/archon/$f" -o "$TMP/archon/$f" || warn "archon/$f not fetched"
  done
  rm -rf "$DEST_SHARE/host"
  mkdir -p "$DEST_SHARE/host"
  cp -R "$TMP/adsm" "$DEST_SHARE/host/"
  cp -R "$TMP/archon" "$DEST_SHARE/host/"
fi

# Wrapper on PATH.
cat >"$DEST_BIN/agentdock-adsm" <<EOF
#!/usr/bin/env bash
export PYTHONPATH="${DEST_SHARE}/host\${PYTHONPATH:+:\$PYTHONPATH}"
export PATH="\$HOME/.local/bin:\$PATH"
# Prefer the newest Python 3 on PATH (uv/pyenv installs live in ~/.local/bin);
# the system python3 on older distros can be 3.8.
for py in python3.14 python3.13 python3.12 python3.11 python3.10 python3.9 python3; do
  if command -v "\$py" >/dev/null 2>&1 && "\$py" -c 'import sys; sys.exit(0 if sys.version_info >= (3, 9) else 1)' 2>/dev/null; then
    exec "\$py" -m adsm "\$@"
  fi
done
exec python3 -m adsm "\$@"
EOF
chmod +x "$DEST_BIN/agentdock-adsm"
ok "agentdock-adsm → $DEST_BIN/agentdock-adsm"

# `archon` on PATH too, so Archon's skill instructions are runnable.
cat >"$DEST_BIN/archon" <<EOF
#!/usr/bin/env bash
export PYTHONPATH="${DEST_SHARE}/host\${PYTHONPATH:+:\$PYTHONPATH}"
export PATH="\$HOME/.local/bin:\$PATH"
for py in python3.14 python3.13 python3.12 python3.11 python3.10 python3.9 python3; do
  if command -v "\$py" >/dev/null 2>&1 && "\$py" -c 'import sys; sys.exit(0 if sys.version_info >= (3, 9) else 1)' 2>/dev/null; then
    exec "\$py" -m archon "\$@"
  fi
done
exec python3 -m archon "\$@"
EOF
chmod +x "$DEST_BIN/archon"
ok "archon → $DEST_BIN/archon"

# PATH line for interactive shells.
line='export PATH="$HOME/.local/bin:$PATH"'
for rc in "$HOME/.bashrc" "$HOME/.zshrc" "$HOME/.profile"; do
  [ -f "$rc" ] || touch "$rc"
  if ! grep -Fqs '.local/bin' "$rc" 2>/dev/null; then
    printf '\n# AgentHorde\n%s\n' "$line" >>"$rc"
  fi
done

say "starting daemon"
if ! command -v python3 >/dev/null 2>&1; then
  warn "python3 not found"
  exit 1
fi
if ! command -v tmux >/dev/null 2>&1; then
  warn "tmux not found — install tmux (ADSM workers need it)"
fi

# Fail here rather than with an opaque daemon that never answers: a partial
# fetch above shows up as an ImportError on this line and nowhere else.
# Same interpreter the wrapper would pick, or the check lies on a host whose
# bare `python3` is 3.8.
SMOKE_PY="python3"
for py in python3.14 python3.13 python3.12 python3.11 python3.10 python3.9 python3; do
  if command -v "$py" >/dev/null 2>&1 && "$py" -c 'import sys; sys.exit(0 if sys.version_info >= (3, 9) else 1)' 2>/dev/null; then
    SMOKE_PY="$py"
    break
  fi
done
if ! PYTHONPATH="$DEST_SHARE/host" "$SMOKE_PY" -c "import adsm.daemon" 2>/dev/null; then
  warn "ADSM package is incomplete — 'import adsm.daemon' failed:"
  PYTHONPATH="$DEST_SHARE/host" "$SMOKE_PY" -c "import adsm.daemon" || true
  exit 1
fi
ok "adsm package imports ($SMOKE_PY)"

# Always restart so a prior daemon cannot keep old code in memory.
# `[Pp]` so a host whose interpreter is `Python3` (macOS framework builds,
# some conda shims) is matched too — the lowercase-only pattern left the old
# daemon running and the new code never took effect.
pkill -f '[Pp]ython[0-9.]* -m adsm serve' 2>/dev/null || true
for i in 1 2 3 4 5 6 7 8 9 10; do
  pgrep -f '[Pp]ython[0-9.]* -m adsm serve' >/dev/null 2>&1 || break
  sleep 0.5
done
pkill -KILL -f '[Pp]ython[0-9.]* -m adsm serve' 2>/dev/null || true
rm -f "${HOME}/.agentdock/adsm.sock" 2>/dev/null || true

"$DEST_BIN/agentdock-adsm" ensure-running
ok "ADSM daemon running"
"$DEST_BIN/agentdock-adsm" status || true
ok "ADSM ready"
