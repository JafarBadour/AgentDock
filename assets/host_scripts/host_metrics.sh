set +e
python3 - <<'PY'
import os, re, shutil, subprocess, sys

def emit(k, v):
    if v is None:
        return
    print(f"{k}={v}")

# --- disk (root) ---
try:
    u = shutil.disk_usage("/")
    emit("DISK_FREE", u.free)
    emit("DISK_TOTAL", u.total)
except Exception:
    pass

# --- memory ---
try:
    if sys.platform == "darwin":
        total = int(subprocess.check_output(["sysctl", "-n", "hw.memsize"], text=True).strip())
        vm = subprocess.check_output(["vm_stat"], text=True)
        m = re.search(r"page size of (\d+)", vm)
        page = int(m.group(1)) if m else 4096
        def pages(label):
            mm = re.search(rf"{re.escape(label)}:\s+(\d+)", vm)
            return int(mm.group(1)) if mm else 0
        # Approx used: active + wired + compressed (fallback speculative).
        used_pages = (
            pages("Pages active")
            + pages("Pages wired down")
            + pages("Pages occupied by compressor")
        )
        if used_pages <= 0:
            used_pages = total // page - pages("Pages free") - pages("Pages speculative")
        used = max(0, min(total, used_pages * page))
        emit("MEM_USED", used)
        emit("MEM_TOTAL", total)
    elif os.path.exists("/proc/meminfo"):
        info = {}
        with open("/proc/meminfo", encoding="utf-8", errors="replace") as f:
            for line in f:
                parts = line.split()
                if len(parts) >= 2 and parts[0].endswith(":"):
                    info[parts[0][:-1]] = int(parts[1]) * 1024
        total = info.get("MemTotal")
        avail = info.get("MemAvailable")
        if total:
            emit("MEM_TOTAL", total)
            if avail is not None:
                emit("MEM_USED", max(0, total - avail))
except Exception:
    pass

# --- cpu (sum of process %cpu / ncpu; fast, no sleep sample) ---
try:
    ncpu = os.cpu_count() or 1
    out = subprocess.check_output(["ps", "-A", "-o", "%cpu="], text=True, stderr=subprocess.DEVNULL)
    s = 0.0
    for tok in out.split():
        try:
            s += float(tok)
        except ValueError:
            pass
    pct = max(0.0, min(100.0, s / float(ncpu)))
    emit("CPU_PCT", f"{pct:.1f}")
except Exception:
    pass
PY
exit 0
