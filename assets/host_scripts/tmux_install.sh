set -e
export PATH="$HOME/.local/bin:/usr/local/bin:/opt/homebrew/bin:$PATH"
if command -v tmux >/dev/null 2>&1; then command -v tmux; exit 0; fi

# Environment modules (common on HPC — no sudo).
if [ -f /etc/profile.d/modules.sh ]; then . /etc/profile.d/modules.sh; fi
if [ -f /usr/share/lmod/lmod/init/bash ]; then . /usr/share/lmod/lmod/init/bash; fi
if command -v module >/dev/null 2>&1; then
  module load tmux 2>/dev/null || true
  module load tools/tmux 2>/dev/null || true
  module load app/tmux 2>/dev/null || true
  if command -v tmux >/dev/null 2>&1; then command -v tmux; exit 0; fi
fi

# User-local conda/mamba (also no sudo).
if command -v conda >/dev/null 2>&1; then
  conda install -y -c conda-forge tmux </dev/null && command -v tmux && exit 0
fi
if command -v mamba >/dev/null 2>&1; then
  mamba install -y -c conda-forge tmux </dev/null && command -v tmux && exit 0
fi

# System package managers (need sudo / brew).
if command -v apt-get >/dev/null 2>&1; then
  sudo DEBIAN_FRONTEND=noninteractive apt-get update -y
  sudo DEBIAN_FRONTEND=noninteractive apt-get install -y tmux
elif command -v dnf >/dev/null 2>&1; then
  sudo dnf install -y tmux
elif command -v yum >/dev/null 2>&1; then
  sudo yum install -y tmux
elif command -v brew >/dev/null 2>&1; then
  brew install tmux
elif command -v zypper >/dev/null 2>&1; then
  sudo zypper install -y tmux
else
  echo "no package manager for tmux" >&2
  exit 1
fi
command -v tmux
