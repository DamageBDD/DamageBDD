"""Optional Linux notifications for elocate. Each event is a rescan hint only."""

import ctypes
import datetime
import json
import errno
import math
import os
import selectors
import signal
import struct
import sys
import threading
import time


# linux/inotify.h: data/attribute writes, close-write, moves, create, delete,
# delete-self and move-self. Reading a file during a scan must not fire events.
_MASK = 0x00000FCE | 0x01000000  # IN_ONLYDIR
_REARM = 0x40000000 | 0x0000EC00  # ISDIR, UNMOUNT, OVERFLOW, IGNORED, *_SELF
_EVENT = struct.Struct("iIII")
_SKIP = {".git", ".hg", ".svn"}
_DEBOUNCE = 0.2


def _open_root(root):
    # A configured directory, or any of its parents, may have been replaced.
    flags = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW
    fd = os.open("/", flags)
    try:
        for part in root.split("/"):
            if part:
                child = os.open(part, flags, dir_fd=fd)
                os.close(fd)
                fd = child
        return fd
    except BaseException:
        os.close(fd)
        raise


def _listen(root, exclude):
    libc = ctypes.CDLL(None, use_errno=True)
    if not sys.platform.startswith("linux") or not hasattr(libc, "inotify_init1"):
        raise OSError(errno.ENOSYS, "inotify unavailable")
    fd = libc.inotify_init1(os.O_NONBLOCK | os.O_CLOEXEC)
    if fd < 0:
        raise OSError(ctypes.get_errno(), "cannot create inotify listener")
    try:
        base = _open_root(root)
        try:
            device = os.fstat(base).st_dev
            visited = set()
            # Register the actual opened directories rather than reopening
            # their names. fwalk does not follow replaced child symlinks.
            for rel, dirs, _, here in os.fwalk(".", dir_fd=base, follow_symlinks=False):
                info = os.fstat(here)
                if info.st_dev != device or info.st_ino in visited:
                    dirs.clear()
                    continue
                visited.add(info.st_ino)
                path = os.path.normpath(os.path.join(root, rel))
                dirs[:] = [n for n in dirs if n not in _SKIP
                           and os.path.join(path, n) not in exclude
                           and os.stat(n, dir_fd=here, follow_symlinks=False).st_dev == device]
                target = os.fsencode(f"/proc/self/fd/{here}")
                if libc.inotify_add_watch(fd, target, _MASK) < 0:
                    raise OSError(ctypes.get_errno(), "cannot install inotify watch")
        finally:
            os.close(base)
        return fd
    except BaseException:
        os.close(fd)
        raise


def _events(data):
    dirty = rebuild = False
    pos = 0
    while pos < len(data):
        _, mask, _, length = _EVENT.unpack_from(data, pos)
        pos += _EVENT.size
        name = data[pos:pos + length].rstrip(b"\0")
        pos += length
        if os.fsdecode(name) not in _SKIP:
            dirty = True
            rebuild |= bool(mask & _REARM)
    return dirty, rebuild


_ROOT_POLL = 3.0


def _notify(event, **data):
    # Only path-free aggregate records may travel over the ERM control port.
    print(json.dumps(dict(event=event, **data), separators=(",", ":")), flush=True)


def _commands(wake):
    """Monitor the port even during a long scan. EOF cancels the transaction."""
    try:
        pending = b""
        while chunk := os.read(0, 4096):
            *commands, pending = (pending + chunk).split(b"\n")
            if b"stop" in commands or len(pending) > 64:
                return
            if b"reload" in commands:
                try:
                    os.write(wake, b"r")
                except BlockingIOError:
                    pass  # a reload is already queued
    except OSError:
        pass
    finally:
        # SIGTERM wakes select and interrupts hashing as well as Python code.
        os.kill(os.getpid(), signal.SIGTERM)


def _wait(selector, deadline):
    changed, rearm = set(), set()
    while time.monotonic() < deadline:
        for key, _ in selector.select(max(0, deadline - time.monotonic())):
            data = os.read(key.fd, 65536)
            if key.data is None:
                return set(), set(), True
            dirty, rebuild = _events(data)
            if dirty:
                changed.add(key.data)
                # Bound latency even when events keep arriving.
                deadline = min(deadline, time.monotonic() + _DEBOUNCE)
            if rebuild:
                rearm.add(key.data)
    return changed, rearm, False


def _daily_due(daily, last_day, now):
    # Compare civil dates, not "last + 86400". A repeated clock hour runs once
    # and a skipped hour or suspended laptop catches up on the next poll.
    return (daily is not None and now.time() >= daily
            and (last_day is None or now.date() > last_day))


def _loop(roots, refresh, interval, exclude, managed, daily):
    # One instance per root lets a directory move or queue overflow rebuild
    # just that tree. A root over the kernel budget stays on periodic checks.
    listeners, warned = {}, set()
    changed, rearm = set(), set()
    known, last_day = None, None
    deadline, reload_requested = 0, False
    control = ()
    with selectors.DefaultSelector() as selector:
        try:
            if managed:
                control = os.pipe2(os.O_NONBLOCK | os.O_CLOEXEC)
                selector.register(control[0], selectors.EVENT_READ, None)
                threading.Thread(target=_commands, args=(control[1],), daemon=True).start()
                _notify("ready")
            while True:
                current = set(roots()) - exclude
                now = datetime.datetime.now()
                due = _daily_due(daily, last_day, now)
                if due:
                    last_day = now.date()
                if known is None:
                    reason = "startup"
                elif reload_requested:
                    reason = "reload"
                elif due:
                    reason = "daily"
                elif time.monotonic() >= deadline:
                    reason = "interval"
                elif current != known:
                    reason = "roots"
                else:
                    reason = "event" if changed else None
                full = reason in ("startup", "reload", "daily", "interval")
                if full:
                    changed = rearm = current
                else:
                    added = current - known
                    changed = (changed & current) | added
                    rearm = rearm | added
                known = current
                for root in (listeners.keys() - current) | (listeners.keys() & rearm):
                    fd = listeners.pop(root)
                    selector.unregister(fd)
                    os.close(fd)
                warned.intersection_update(current)
                for root in sorted(current & rearm):
                    try:
                        fd = _listen(root, exclude)
                    except (OSError, RecursionError) as exc:
                        if not managed and root not in warned:
                            print(f"elocate: polling {root!r} ({exc})", file=sys.stderr)
                            warned.add(root)
                    else:
                        listeners[root] = fd
                        selector.register(fd, selectors.EVENT_READ, root)
                        warned.discard(root)
                # Install watches first, so changes during a scan queue up.
                errors = sum(refresh(root) is False for root in sorted(changed))
                if managed and reason:
                    _notify("scan", reason=reason, count=len(changed), errors=errors)
                if full:
                    deadline = time.monotonic() + interval
                check = min(deadline, time.monotonic() + _ROOT_POLL)
                changed, rearm, reload_requested = _wait(selector, check)
        finally:
            for fd in (*listeners.values(), *control):
                os.close(fd)


def watch(roots, refresh, interval=300, *, exclude=(), managed=False, daily=None):
    """Watch online roots, rechecking membership without rescanning unchanged trees.

    In managed mode the parent owns stdin and receives aggregate records. A
    refresh callback returns False on a recoverable error, e.g. a missing mount.
    """
    if not math.isfinite(interval) or interval <= 0:
        raise ValueError("watch interval must be positive and finite")
    main = threading.current_thread() is threading.main_thread()
    if main:
        previous = signal.signal(signal.SIGTERM, signal.default_int_handler)
    try:
        _loop(roots, refresh, interval, {os.fspath(path) for path in exclude}, managed, daily)
    except KeyboardInterrupt:
        pass
    finally:
        if main:
            signal.signal(signal.SIGTERM, previous)
