#!/usr/bin/env bash
export PYTHONPATH="$HOME/.local/share/agentdock/host${PYTHONPATH:+:$PYTHONPATH}"
export PATH="$HOME/.local/bin:$PATH"
# Prefer the newest Python 3 on PATH (uv/pyenv installs live in ~/.local/bin);
# the system python3 on older distros can be 3.8.
for py in python3.14 python3.13 python3.12 python3.11 python3.10 python3.9 python3; do
  if command -v "$py" >/dev/null 2>&1 && "$py" -c 'import sys; sys.exit(0 if sys.version_info >= (3, 9) else 1)' 2>/dev/null; then
    exec "$py" -m adsm "$@"
  fi
done
exec python3 -m adsm "$@"
