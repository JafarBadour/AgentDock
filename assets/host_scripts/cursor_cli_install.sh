set -e
export PATH="$HOME/.local/bin:$HOME/.cursor/bin:$PATH"
curl -fsSL https://cursor.com/install | bash
mkdir -p "$HOME/.local/bin"
if command -v agent >/dev/null 2>&1 && ! command -v cursor-agent >/dev/null 2>&1; then
  ln -sfn "$(command -v agent)" "$HOME/.local/bin/cursor-agent"
fi
command -v cursor-agent >/dev/null || command -v agent >/dev/null
