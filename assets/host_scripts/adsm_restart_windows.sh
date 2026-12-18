set -e
chmod +x "$HOME/.local/bin/agentdock-adsm"
export PATH="$HOME/.local/bin:$PATH"
agentdock-adsm stop >/dev/null 2>&1 || true
if ! agentdock-adsm ensure-running; then
  echo "ADSM_START_FAILED" >&2
  tail -n 25 "$HOME/.agentdock/adsm.log" >&2 2>/dev/null || true
  exit 1
fi
