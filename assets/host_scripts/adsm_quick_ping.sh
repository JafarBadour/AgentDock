set +e
python3 - <<'PY' 2>/dev/null
import json, os, socket, sys
p = os.path.expanduser("~/.agentdock/adsm.sock")
if not os.path.exists(p):
    print("ADSM_PROBE=missing_sock")
    sys.exit(0)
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
finally:
    try:
        s.close()
    except Exception:
        pass
sys.exit(0)
PY
