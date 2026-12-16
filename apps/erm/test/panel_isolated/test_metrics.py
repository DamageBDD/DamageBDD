"""Exercise the activity sampler without X, D-Bus, or real hardware."""
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "priv/herbstluftwm/panel"))
from metrics import Sampler, Snapshot


class MetricsTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.now = 0
        self.sampler = Sampler(self.root, clock=lambda: self.now)

    def put(self, name, value):
        path = self.root / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(str(value) + "\n")

    @patch("shutil.disk_usage", return_value=(100, 45, 45))
    def test_used_capacity_and_cpu(self, disk):
        self.put("proc/meminfo", "MemTotal: 200 kB\nMemAvailable: 150 kB")
        self.put("proc/uptime", "300.55 401.11")
        self.put("proc/loadavg", "0.10 0.50 1.00 3/1045 128")
        self.put("proc/stat", "cpu 10 0 20 70 0 0 0 0 0 0")
        self.assertIsNone(self.sampler.sample().cpu)
        self.now = 1
        self.put("proc/stat", "cpu 40 0 30 120 10 0 0 0 20 0\ncpu0 1 2 3 4")
        sample = self.sampler.sample()
        self.assertEqual(sample.cpu, 40)  # Skip guest ticks and count iowait as idle.
        self.assertEqual((sample.memory, sample.mem_available, sample.mem_total),
                         (25, 150 * 1024, 200 * 1024))
        self.assertEqual((sample.disk, sample.disk_free, sample.disk_total), (50, 45, 100))
        self.assertEqual(sample.uptime, 300.55)
        self.assertEqual(sample.load, (0.1, 0.5, 1.0))
        disk.assert_called_once_with(self.root)

    def test_interfaces_hotplug_and_reset(self):
        self.put("sys/class/net/eth0/device/id", "adapter")
        self.put("sys/class/net/wlan0/device/id", "adapter")
        self.put("sys/class/net/wlan0/operstate", "down")

        def traffic(n):
            self.put("proc/net/dev", "\n".join(
                f"{name}: {n} 0 0 0 0 0 0 0 {3*n} 0 0 0 0 0 0 0"
                for name in ["eth0", "wlan0", "lo", "tun0"]))
            return self.sampler.sample()

        first = traffic(30000)
        self.assertEqual(first.interfaces, ("eth0",))
        self.assertIsNone(first.rx)
        self.now = 2
        self.put("sys/class/net/wlan0/operstate", "up")
        sample = traffic(30050)
        self.assertEqual(sample.interfaces, ("eth0", "wlan0"))
        self.assertEqual((sample.rx, sample.tx), (25, 75))
        self.now = 3
        self.assertIsNone(traffic(40).rx)
        self.now = 4
        self.assertEqual(traffic(40).rx, 0)
        self.now = 1
        self.assertIsNone(traffic(400).tx)

    def test_whole_device_io(self):
        self.put("sys/block/nvme0n1/device/model", "test")
        for n in (0, 10):
            for name in ("nvme0n1", "nvme0n1/nvme0n1p1", "dm-0", "loop0"):
                self.put(f"sys/block/{name}/stat", f"0 0 {n} 0 0 0 {2*n} 0 0 0 0")
            if not n:
                self.assertIsNone(self.sampler.sample().read)
        self.now = 2
        sample = self.sampler.sample()
        self.assertEqual((sample.read, sample.write), (2560, 5120))

    def test_sensor_selection_and_unplug(self):
        self.put("sys/class/hwmon/hwmon0/name", "nvme")
        self.put("sys/class/hwmon/hwmon0/temp1_input", 81000)
        self.put("sys/class/hwmon/hwmon1/name", "k10temp")
        self.put("sys/class/hwmon/hwmon1/temp1_input", 70000)
        self.put("sys/class/hwmon/hwmon1/temp2_label", "Tdie")
        self.put("sys/class/hwmon/hwmon1/temp2_input", 43500)
        self.put("sys/class/power_supply/AB/type", "Battery")
        self.put("sys/class/power_supply/AB/scope", "Device")
        self.put("sys/class/power_supply/AB/capacity", 99)
        self.put("sys/class/power_supply/BAT0/type", "Battery")
        self.put("sys/class/power_supply/BAT0/status", "Charging")
        self.put("sys/class/power_supply/BAT0/capacity", 0)
        sample = self.sampler.sample()
        self.assertEqual((sample.temperature, sample.battery, sample.battery_status),
                         (43.5, 0, "Charging"))
        self.now = 10
        self.put("sys/class/power_supply/BAT0/present", 0)
        self.put("sys/class/hwmon/hwmon1/temp2_input", 999999)
        self.put("sys/class/thermal/thermal_zone0/type", "cpu-thermal")
        self.put("sys/class/thermal/thermal_zone0/temp", 34000)
        sample = self.sampler.sample()
        self.assertIsNone(sample.battery)
        self.assertEqual(sample.temperature, 34)

    @patch("shutil.disk_usage", side_effect=OSError)
    def test_inaccessible_or_malformed(self, _disk):
        self.assertEqual(self.sampler.sample(), Snapshot())
        self.now = 10
        self.put("proc/stat", "cpu 0 x 0 1")
        self.put("proc/meminfo", "MemTotal: 0 kB\nMemAvailable: ?? kB")
        self.put("proc/loadavg", "1 2 nan")
        self.put("proc/uptime", "-1")
        self.put("proc/net/dev", "eth0: oops")
        self.assertEqual(self.sampler.sample(), Snapshot())


if __name__ == "__main__":
    unittest.main()
