set +e
export PATH="$HOME/.local/bin:$PATH"
if command -v agentdock-adsm >/dev/null 2>&1; then
  agentdock-adsm stop 2>/dev/null || true
fi
pkill -f '[Pp]ython[0-9.]* -m adsm serve' 2>/dev/null || true
rm -f "$HOME/.agentdock/adsm.sock" 2>/dev/null || true
rm -f "$HOME/.agentdock/adsm.pid" 2>/dev/null || true
exit 0
