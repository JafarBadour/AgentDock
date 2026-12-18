set +e
export PATH="$HOME/.local/bin:$HOME/.npm-global/bin:/usr/local/bin:/opt/homebrew/bin:$PATH"
for p in \
  "$HOME/.local/bin/codex-acp" \
  "$HOME/.npm-global/bin/codex-acp" \
  /usr/local/bin/codex-acp \
  /opt/homebrew/bin/codex-acp; do
  if [ -x "$p" ]; then printf %s "$p"; exit 0; fi
done
for p in "$HOME"/.nvm/versions/node/*/bin/codex-acp; do
  if [ -x "$p" ]; then printf %s "$p"; exit 0; fi
done
command -v codex-acp 2>/dev/null && exit 0
exit 1
