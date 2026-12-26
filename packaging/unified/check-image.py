"""Reject architecture mismatches, leaked runtime state and non-relocatable releases."""
from configparser import ConfigParser
import os
from pathlib import Path
import stat
import sys
import xml.etree.ElementTree as ET


def metadata(path):
    mode = path.lstat().st_mode
    if (path.resolve(strict=True) != path or not stat.S_ISREG(mode)
            or mode & 0o6022 or mode & 0o444 != 0o444):
        raise ValueError(f"unsafe Robotics Lab metadata: {path}")
    return path.read_bytes()


def check_lab(root, release):
    share = release / "share/erm-desktop"
    launcher = root / "usr/share/applications/erm-robotics.desktop"
    entry = share / launcher.name
    if (not launcher.is_symlink() or os.path.isabs(os.readlink(launcher))
            or launcher.resolve(strict=True) != entry):
        raise ValueError(f"invalid ECAI Robotics Lab link: {launcher}")
    config = ConfigParser(interpolation=None)
    config.optionxform = str
    config.read_string(metadata(entry).decode())
    app = config["Desktop Entry"]
    if (app["Name"] != "ECAI Robotics Lab" or app["Type"] != "Application"
            or app["Exec"] != "erm robotics" or app["TryExec"] != "erm"
            or app.getboolean("Hidden", False) or app.getboolean("NoDisplay", False)):
        raise ValueError(f"incorrect ECAI Robotics Lab launcher: {entry}")

    policy = root / "usr/share/polkit-1/actions/org.damagebdd.erm.apitor.policy"
    installed = metadata(policy)
    if installed != metadata(share / policy.name):
        raise ValueError(f"installed policy differs from desktop policy: {policy}")
    action, = ET.fromstring(installed).findall("action")
    if (action.get("id") != "org.damagebdd.erm.apitor.run"
            or action.findtext("defaults/allow_any") != "no"
            or action.findtext("defaults/allow_inactive") != "no"
            or action.findtext("defaults/allow_active") != "auth_admin"):
        raise ValueError(f"unexpected adult approval policy: {policy}")


def verify(root, machine):
    root = root.resolve(strict=True)
    abi = {"x86_64": 62, "aarch64": 183}[machine]
    for role in ("damage", "erm-user"):
        release = (root / "opt" / role).resolve(strict=True)
        if release != root / "opt" / role:
            raise ValueError(f"unexpected release path: {release}")
        erts, _ = (release / "releases/start_erl.data").read_text().split()
        required = {release / f"erts-{erts}/bin" / name for name in ("beam.smp", "erlexec")}
        helper = None
        if role == "erm-user":
            check_lab(root, release)
            gtk, = release.glob("lib/erm-*/priv/bin/gtknode4")
            helper = gtk.with_name("erm_apitor")
            required.update((gtk, helper))
        for path in release.rglob("*"):
            if path.name == "erm_apitor" and path != helper:
                raise ValueError(f"misplaced or duplicate Apitor helper: {path}")
            if path.name in (".erlang.cookie", "erl_crash.dump") or path.suffix == ".dets":
                raise ValueError(f"runtime state inside release: {path}")
            if path.is_symlink():
                path.resolve(strict=True).relative_to(release)
                continue
            if path.is_dir():
                continue
            mode = path.stat().st_mode
            if not stat.S_ISREG(mode) or mode & 0o6022:
                raise ValueError(f"unsafe release file: {path}")
            with path.open("rb") as stream:
                header = stream.read(20)
                if path == helper:
                    # Catch stale test-bus builds without ever executing a staged binary.
                    data = stream.read()
                    if (mode & 0o555 != 0o555 or b"org.damagebdd.erm.apitor.run" not in data
                            or b"unix:path=/run/dbus/system_bus_socket" not in data
                            or b"DBUS_SESSION_BUS_ADDRESS" in data):
                        raise ValueError(f"expected a production Apitor helper: {path}")
            if header.startswith(b"\x7fELF"):
                if header[4:7] != b"\x02\x01\x01" or int.from_bytes(header[18:20], "little") != abi:
                    raise ValueError(f"wrong native architecture for {machine}: {path}")
                if mode & 0o111:
                    required.discard(path)
        if required:
            raise ValueError(f"missing native executables: {required}")


if __name__ == "__main__":
    verify(Path(sys.argv[1]), os.uname().machine)
