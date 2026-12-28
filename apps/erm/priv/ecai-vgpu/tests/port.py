# SPDX-License-Identifier: Apache-2.0
"""Exercise host --port and guest.sh across two linked raw PTYs."""
import json
import os
import queue
import selectors
import subprocess
import threading
import tty
from pathlib import Path


def transport(first, second, stop, errors):
    """Forward deliberately small chunks to exercise partial reads and writes."""
    try:
        with selectors.DefaultSelector() as selector:
            selector.register(first, selectors.EVENT_READ, second)
            selector.register(second, selectors.EVENT_READ, first)
            while not stop.is_set():
                for event, _ in selector.select(0.1):
                    chunk = os.read(event.fd, 1709)
                    if not chunk:
                        return
                    while chunk:
                        chunk = chunk[os.write(event.data, chunk):]
    except OSError as exc:
        if not stop.is_set():
            errors.put(exc)


def main():
    os.chdir(Path(__file__).resolve().parents[1])
    host_link, host_port = os.openpty()
    guest_link, guest_port = os.openpty()
    tty.setraw(host_port)
    tty.setraw(guest_port)
    stop = threading.Event()
    errors = queue.Queue()
    thread = threading.Thread(target=transport, daemon=True,
                              args=(host_link, guest_link, stop, errors))
    thread.start()
    host = subprocess.Popen(['./build/ecai-host', '--port', os.ttyname(host_port)])
    try:
        env = dict(os.environ, ECAI_PORT=os.ttyname(guest_port))
        for _ in range(2):
            result = subprocess.run(['bash', './guest.sh', '--client'], env=env,
                                    capture_output=True, timeout=180)
            if result.returncode:
                raise SystemExit(result.stderr.decode(errors='replace'))
            rows = [json.loads(line) for line in result.stdout.splitlines()]
            if len(rows) != 4 or any(row['mismatches'] for row in rows):
                raise AssertionError(result.stdout)
    finally:
        stop.set()
        thread.join(1)
        for fd in (host_link, host_port, guest_link, guest_port):
            os.close(fd)
        try:
            host.wait(timeout=2)
        except subprocess.TimeoutExpired:
            host.terminate()
            host.wait()
    if not errors.empty():
        raise errors.get()
    print('Two clients reconnected across raw PTYs with fragmented transfers')


if __name__ == '__main__':
    main()
