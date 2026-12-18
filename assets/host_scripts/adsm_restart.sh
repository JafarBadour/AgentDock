set -e
chmod +x "$HOME/.local/bin/agentdock-adsm"
export PATH="$HOME/.local/bin:$PATH"
pkill -f '[Pp]ython[0-9.]* -m adsm serve' 2>/dev/null || true
for i in 1 2 3 4 5 6 7 8 9 10; do
  pgrep -f '[Pp]ython[0-9.]* -m adsm serve' >/dev/null 2>&1 || break
  sleep 0.5
done
pkill -KILL -f '[Pp]ython[0-9.]* -m adsm serve' 2>/dev/null || true
rm -f "$HOME/.agentdock/adsm.sock" 2>/dev/null || true
if ! agentdock-adsm ensure-running; then
  echo "ADSM_START_FAILED" >&2
  tail -n 25 "$HOME/.agentdock/adsm.log" >&2 2>/dev/null || true
  exit 1
fi
