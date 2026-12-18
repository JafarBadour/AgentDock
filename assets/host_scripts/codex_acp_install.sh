set -e
export PATH="$HOME/.local/bin:$HOME/.npm-global/bin:/usr/local/bin:/opt/homebrew/bin:$PATH"
[ -s "$HOME/.nvm/nvm.sh" ] && . "$HOME/.nvm/nvm.sh"
mkdir -p "$HOME/.local/bin"

node_ok() {
  command -v node >/dev/null 2>&1 || return 1
  major="$(node -p 'process.versions.node.split(".")[0]' 2>/dev/null || echo 0)"
  [ "${major:-0}" -ge 20 ]
}
if ! node_ok || ! command -v npm >/dev/null 2>&1; then
  if [ ! -s "$HOME/.nvm/nvm.sh" ]; then
    curl -fsSL https://raw.githubusercontent.com/nvm-sh/nvm/v0.40.1/install.sh | bash
  fi
  . "$HOME/.nvm/nvm.sh"
  nvm install --lts
fi
# `.` of a missing file is fatal under set -e in POSIX sh, even with || true.
if [ -s "$HOME/.nvm/nvm.sh" ]; then . "$HOME/.nvm/nvm.sh"; fi
node_ok

npm install -g @agentclientprotocol/codex-acp@latest

NODE_BIN="$(dirname "$(command -v node)")"
PREFIX_BIN="$(npm prefix -g 2>/dev/null)/bin"
REAL=
for dir in "$NODE_BIN" "$PREFIX_BIN"; do
  [ -d "$dir" ] || continue
  [ "$(cd "$dir" && pwd -P)" = "$(cd "$HOME/.local/bin" && pwd -P)" ] && continue
  if [ -x "$dir/codex-acp" ]; then REAL="$dir/codex-acp"; break; fi
done
[ -n "$REAL" ]

{
  printf '#!/usr/bin/env bash\n'
  printf 'export NVM_DIR="${NVM_DIR:-$HOME/.nvm}"\n'
  printf '[ -s "$NVM_DIR/nvm.sh" ] && . "$NVM_DIR/nvm.sh"\n'
  printf 'for d in "$HOME"/.nvm/versions/node/*/bin; do\n'
  printf '  [ -d "$d" ] && PATH="$d:$PATH"\n'
  printf 'done\n'
  printf 'export PATH="$HOME/.local/bin:%s:$PATH"\n' "$NODE_BIN"
  printf 'export NO_BROWSER=1\n'
  printf 'exec %q "$@"\n' "$REAL"
} > "$HOME/.local/bin/codex-acp"
chmod +x "$HOME/.local/bin/codex-acp"

# `codex` CLI for `codex login` — the adapter bundles it.
CODEX_JS="$(npm root -g 2>/dev/null)/@agentclientprotocol/codex-acp/node_modules/@openai/codex/bin/codex.js"
if ! command -v codex >/dev/null 2>&1 && [ -f "$CODEX_JS" ]; then
  {
    printf '#!/usr/bin/env bash\n'
    printf 'export NVM_DIR="${NVM_DIR:-$HOME/.nvm}"\n'
    printf '[ -s "$NVM_DIR/nvm.sh" ] && . "$NVM_DIR/nvm.sh"\n'
    printf 'for d in "$HOME"/.nvm/versions/node/*/bin; do\n'
    printf '  [ -d "$d" ] && PATH="$d:$PATH"\n'
    printf 'done\n'
    printf 'export PATH="%s:$PATH"\n' "$NODE_BIN"
    printf 'exec node %q "$@"\n' "$CODEX_JS"
  } > "$HOME/.local/bin/codex"
  chmod +x "$HOME/.local/bin/codex"
fi
test -x "$HOME/.local/bin/codex-acp"
