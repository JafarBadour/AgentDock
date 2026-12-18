set +e
python3 - <<'ADSMLOG'
import collections, os
path = os.path.join(os.path.expanduser("~"), ".agentdock", "adsm.log")
try:
    # The last write dates the last line, which is what lets the app put a
    # time on a log from a daemon too old to stamp its own lines.
    print("#adsm-log-mtime %d" % int(os.path.getmtime(path)))
    with open(path, "r", encoding="utf-8", errors="replace") as fh:
        tail = collections.deque(fh, maxlen={{lines}})
except FileNotFoundError:
    print("(no adsm.log on this host yet)")
except Exception as e:
    print("(could not read adsm.log: %s)" % e)
else:
    for line in tail:
        print(line.rstrip("\n"))
ADSMLOG
