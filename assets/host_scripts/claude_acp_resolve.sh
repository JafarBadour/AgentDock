set +e
export PATH="$HOME/.local/bin:$HOME/.npm-global/bin:/usr/local/bin:/opt/homebrew/bin:$PATH"
# claude-agent-acp before claude-code-acp, everywhere: the second name is
# also the deprecated @zed-industries adapter, whose frozen model list has
# no newer models. A host with both installed must not land on it.
for p in \
  "$HOME/.local/bin/claude-agent-acp" \
  "$HOME/.local/bin/claude-code-acp" \
  "$HOME/.npm-global/bin/claude-agent-acp" \
  "$HOME/.npm-global/bin/claude-code-acp" \
  /usr/local/bin/claude-agent-acp \
  /usr/local/bin/claude-code-acp; do
  if [ -x "$p" ]; then printf %s "$p"; exit 0; fi
done
for p in "$HOME"/.nvm/versions/node/*/bin/claude-agent-acp \
         "$HOME"/.nvm/versions/node/*/bin/claude-code-acp; do
  if [ -x "$p" ]; then printf %s "$p"; exit 0; fi
done
command -v claude-agent-acp 2>/dev/null && exit 0
command -v claude-code-acp 2>/dev/null && exit 0
exit 1
