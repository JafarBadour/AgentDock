set +e
export PATH="$HOME/.local/bin:$PATH"
BIN="$(command -v agentdock-adsm 2>/dev/null)"
[ -n "$BIN" ] || BIN="$HOME/.local/bin/agentdock-adsm"

# Direct socket ping — works even when the wrapper is not on PATH.
python3 - <<'PY' 2>/dev/null
import json, os, socket, sys
p = os.path.expanduser("~/.agentdock/adsm.sock")
if not os.path.exists(p):
    sys.exit(2)
s = socket.socket(socket.AF_UNIX)
s.settimeout(3)
try:
    s.connect(p)
    s.sendall(b'{"id":1,"method":"ping","params":{}}\n')
    data = s.recv(8192).decode("utf-8", "replace")
    print(data.strip())
    ver = ""
    build = ""
    try:
        msg = json.loads(data.strip().splitlines()[0])
        result = msg.get("result") or {}
        ver = str(result.get("version") or "")
        build = str(result.get("build") or "")
    except Exception:
        pass
    if ver:
        print(f"ADSM_VERSION={ver}")
    if build:
        print(f"ADSM_BUILD={build}")
    if '"ok"' in data or "version" in data:
        print("ADSM_PROBE=ok")
        sys.exit(0)
except Exception as e:
    print(f"ADSM_SOCK_ERR={e}")
    sys.exit(1)
finally:
    try:
        s.close()
    except Exception:
        pass
sys.exit(1)
PY
SOCK_EC=$?
if [ "$SOCK_EC" -eq 0 ]; then
  exit 0
fi

if [ ! -x "$BIN" ]; then
  echo "ADSM_PROBE=missing_bin"
  exit 0
fi
echo "ADSM_BIN=$BIN"
OUT="$("$BIN" ensure-running 2>&1)"
EC=$?
printf '%s\n' "$OUT"
# Re-ping after ensure-running for version.
python3 - <<'PY' 2>/dev/null
import json, os, socket, sys
p = os.path.expanduser("~/.agentdock/adsm.sock")
if not os.path.exists(p):
    sys.exit(0)
s = socket.socket(socket.AF_UNIX)
s.settimeout(3)
try:
    s.connect(p)
    s.sendall(b'{"id":1,"method":"ping","params":{}}\n')
    data = s.recv(8192).decode("utf-8", "replace")
    print(data.strip())
    msg = json.loads(data.strip().splitlines()[0])
    result = msg.get("result") or {}
    ver = str(result.get("version") or "")
    build = str(result.get("build") or "")
    if ver:
        print(f"ADSM_VERSION={ver}")
    if build:
        print(f"ADSM_BUILD={build}")
except Exception:
    pass
finally:
    try:
        s.close()
    except Exception:
        pass
PY
if [ "$EC" -eq 0 ]; then
  echo "ADSM_PROBE=ok"
else
  echo "ADSM_PROBE=ensure_failed ec=$EC"
fi
"$BIN" status 2>/dev/null | head -1 || true
exit 0
