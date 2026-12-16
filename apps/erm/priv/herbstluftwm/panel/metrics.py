"""Linux samples for the panel. Share one Sampler across monitors on one worker."""
from __future__ import annotations

import math
import shutil
import time
from dataclasses import dataclass
from pathlib import Path


@dataclass(frozen=True)
class Snapshot:
    """Percentages, bytes, bytes/s, °C, seconds and 1/5/15 minute load averages.

    Missing data, including counters without a baseline, is None. Zero is a
    valid reading and must be displayed differently from a missing reading.
    """
    cpu: float | None = None
    memory: float | None = None
    mem_available: int | None = None
    mem_total: int | None = None
    disk: float | None = None
    disk_free: int | None = None
    disk_total: int | None = None
    rx: float | None = None
    tx: float | None = None
    interfaces: tuple[str, ...] = ()
    read: float | None = None
    write: float | None = None
    temperature: float | None = None
    battery: float | None = None
    battery_status: str | None = None
    uptime: float | None = None
    load: tuple[float, float, float] | None = None


def _text(path):
    try:
        return path.read_text(encoding="utf-8", errors="replace").strip()
    except OSError:
        return ""


def _values(path, count):
    try:
        values = tuple(map(float, _text(path).split()[:count]))
    except ValueError:
        return None
    if len(values) == count and all(math.isfinite(v) and v >= 0 for v in values):
        return values
    return None


def _cpu(path):
    try:
        with path.open("rb") as source:
            # Guest time is already accounted for in the user and nice columns.
            row = source.readline().split()
            ticks = list(map(int, row[1:9]))
            if len(ticks) >= 4 and row[0] == b"cpu":
                return sum(ticks), sum(ticks[3:5])  # total, idle + I/O wait
    except (OSError, ValueError):
        pass
    return None


def _memory(path):
    data = {}
    for line in _text(path).splitlines():
        key, _, value = line.partition(":")
        if key in ("MemAvailable", "MemTotal") and value.strip().endswith("kB"):
            try:
                data[key] = int(value.strip()[:-2]) * 1024
            except ValueError:
                pass
    total, available = data.get("MemTotal", 0), data.get("MemAvailable", -1)
    if total > 0 and 0 <= available <= total:
        return 100 * (total - available) / total, available, total
    return None, None, None


def _network(proc, sys):
    physical, virtual = {}, {}
    for row in _text(proc / "net/dev").splitlines():
        name, sep, stats = row.rpartition(":")
        name = name.strip()
        if not sep or name == "lo" or not name:
            continue
        device = sys / "class/net" / name
        if _text(device / "operstate") not in ("up", "unknown", ""):
            continue
        counters = stats.split()
        if len(counters) > 8 and counters[0].isdecimal() and counters[8].isdecimal():
            target = physical if (device / "device").exists() else virtual
            target[name] = int(counters[0]), int(counters[8])
    # Prefer the actual links to avoid counting traffic again on a VPN/bridge.
    return physical or virtual


def _blocks(sys):
    counters = {}
    # A whole device, not its partitions, loop images or stacked dm/md volumes.
    for device in (sys / "block").glob("*/device"):
        row = _text(device.parent / "stat").split()
        if len(row) >= 7 and row[2].isdecimal() and row[6].isdecimal():
            counters[device.parent.name] = int(row[2]) * 512, int(row[6]) * 512
    return counters


def _rates(current, previous, elapsed):
    # Compute per-device deltas so hotplug and resets cannot cause spikes.
    deltas = []
    for device in current.keys() & previous.keys():
        a, b = current[device]
        x, y = previous[device]
        if a >= x and b >= y:
            deltas.append((a - x, b - y))
    if elapsed <= 0 or not deltas:
        return None, None
    return tuple(sum(column) / elapsed for column in zip(*deltas))


def _temperature(sys):
    sensors = []
    for sensor in (sys / "class/hwmon").glob("hwmon*"):
        driver = _text(sensor / "name")
        if driver in ("coretemp", "k10temp", "zenpower", "cpu_thermal"):
            # On AMD use Tdie where present, ahead of the offset Tctl value.
            die = driver == "k10temp" and _text(sensor / "temp2_label") == "Tdie"
            sensors.append(sensor / ("temp2_input" if die else "temp1_input"))
    for zone in (sys / "class/thermal").glob("thermal_zone*"):
        if _text(zone / "type").lower().startswith(("cpu", "x86_pkg_temp")):
            sensors.append(zone / "temp")
    readings = (_values(path, 1) for path in sensors)
    return max((v[0] / 1000 for v in readings if v and 0 < v[0] <= 130000), default=None)


def _battery(sys):
    for supply in sorted((sys / "class/power_supply").glob("*")):
        if (_text(supply / "type") != "Battery" or _text(supply / "scope") == "Device"
                or _text(supply / "present") == "0"):
            continue
        charge = _values(supply / "capacity", 1)
        if charge and charge[0] <= 100:
            return charge[0], _text(supply / "status") or None
    return None, None


class Sampler:
    def __init__(self, root="/", clock=time.monotonic):
        self.root, self.clock = Path(root), clock
        self.proc, self.sys = self.root / "proc", self.root / "sys"
        self.last, self.ticks, self.net, self.blocks = None, None, {}, {}
        self.sensors_at = None

    def sample(self) -> Snapshot:
        now = self.clock()
        elapsed = now - self.last if self.last is not None else 0
        ticks = _cpu(self.proc / "stat")
        cpu = None
        if elapsed > 0 and ticks and self.ticks:
            total = ticks[0] - self.ticks[0]
            idle = ticks[1] - self.ticks[1]
            if total > 0 and 0 <= idle <= total:
                cpu = 100 * (total - idle) / total
        net, blocks = _network(self.proc, self.sys), _blocks(self.sys)
        rx, tx = _rates(net, self.net, elapsed)
        read, write = _rates(blocks, self.blocks, elapsed)
        self.last, self.ticks, self.net, self.blocks = now, ticks, net, blocks

        memory, available, size = _memory(self.proc / "meminfo")
        uptime = _values(self.proc / "uptime", 1)
        # Avoid waking hardware sensors for every frame or every monitor.
        if self.sensors_at is None or not 0 <= now - self.sensors_at < 5:
            self.sensors_at = now
            self.charge, self.status = _battery(self.sys)
            self.temperature = _temperature(self.sys)
            try:
                total, used, free = shutil.disk_usage(self.root)
                self.disk = 100 * used / (used + free), free, total
            except (OSError, ZeroDivisionError):
                self.disk = None, None, None
        return Snapshot(
            cpu=cpu, memory=memory, mem_available=available, mem_total=size,
            disk=self.disk[0], disk_free=self.disk[1], disk_total=self.disk[2],
            rx=rx, tx=tx, interfaces=tuple(sorted(net)), read=read, write=write,
            temperature=self.temperature, battery=self.charge, battery_status=self.status,
            uptime=uptime[0] if uptime else None, load=_values(self.proc / "loadavg", 3),
        )
