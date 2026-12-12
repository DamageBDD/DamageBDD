#!PYTHON
"""Real OS fixture: --idle never reads stdin or treats its EOF as shutdown."""
import json
import os
from pathlib import Path
import signal
import sys
import time

if sys.argv[1:] != ["--idle"]:
    # Empty `foreach clients` and attribute replies keep this independent of X.
    raise SystemExit(0)

root = Path(os.environ["HLWM_REAL_TEST_ROOT"])
pid = os.getpid()


def record(kind):
    row = json.dumps(dict(kind=kind, pid=pid, ppid=os.getppid(), argv=sys.argv[1:]))
    fd = os.open(root / "processes.jsonl", os.O_WRONLY | os.O_APPEND | os.O_CREAT, 0o600)
    try:
        os.write(fd, (row + "\n").encode())
    finally:
        os.close(fd)


def stop(signum, frame):
    raise SystemExit(0)


signal.signal(signal.SIGTERM, signal.SIG_IGN if os.environ.get("HLWM_FAKE_IGNORE_TERM") == "1" else stop)
record("start")
try:
    while True:
        event = root / f"emit-{pid}"
        if event.exists():
            data = event.read_bytes()
            event.unlink()
            os.write(1, data)
        if (root / f"exit-{pid}").exists():
            raise SystemExit(7)
        time.sleep(0.02)
finally:
    record("exit")
