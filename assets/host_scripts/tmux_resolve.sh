set +e
export PATH="$HOME/.local/bin:/usr/local/bin:/opt/homebrew/bin:$PATH"
if command -v tmux >/dev/null 2>&1; then command -v tmux; exit 0; fi
for p in /usr/bin/tmux /usr/local/bin/tmux /opt/homebrew/bin/tmux \
         "$HOME/.local/bin/tmux"; do
  if [ -x "$p" ]; then printf %s "$p"; exit 0; fi
done
if [ -f /etc/profile.d/modules.sh ]; then . /etc/profile.d/modules.sh; fi
if [ -f /usr/share/lmod/lmod/init/bash ]; then . /usr/share/lmod/lmod/init/bash; fi
if [ -f /usr/share/Modules/init/bash ]; then . /usr/share/Modules/init/bash; fi
if command -v module >/dev/null 2>&1; then
  module load tmux 2>/dev/null || true
  module load tools/tmux 2>/dev/null || true
  module load app/tmux 2>/dev/null || true
  if command -v tmux >/dev/null 2>&1; then command -v tmux; exit 0; fi
fi
exit 1
