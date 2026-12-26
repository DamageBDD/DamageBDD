#!/usr/bin/python3 -I
"""Adopt only verified files from the legacy erm-user setup hook in one pacman -U."""
import argparse
import hashlib
import os
from pathlib import Path
import stat
import subprocess
import sys

PACMAN = "/usr/bin/pacman"
OLD, NEW = "erm-user", "damagebdd-unified"
RELEASE = "opt/erm-user/"
DESKTOP = RELEASE + "share/erm-desktop/"
USER = RELEASE + "share/erm-user/"
ROBOTICS = "usr/share/applications/erm-robotics.desktop"
APITOR = "usr/share/polkit-1/actions/org.damagebdd.erm.apitor.policy"
# Match the action pinned by erm-setup and erm-cli-cleanup, even if someone
# modified both the installed template and the system copy identically.
APITOR_SHA256 = "6c53d03e3374fe145ed196ef67670e86016960a76550f332d09c9391896bab0b"

# Mirror apps/erm/packaging/desktop/erm-setup. Never use glob patterns.
LINKS = {"usr/bin/" + name: RELEASE + "bin/" + name
         for name in ("erm", "erm-desk", "erm-session", "erm-shell", "elocate")}
LINKS["usr/bin/erm-dm"] = RELEASE + "bin/erm-login-manager"
for item in (
    "usr/share/applications/erm-desk.desktop",
    ROBOTICS,
    "usr/lib/systemd/user/xdg-desktop-portal-erm.service",
    "usr/share/dbus-1/services/org.freedesktop.impl.portal.desktop.erm.service",
    "usr/share/xdg-desktop-portal/portals/erm.portal",
    "usr/share/xdg-desktop-portal/erm-portals.conf",
):
    LINKS[item] = DESKTOP + Path(item).name

COPIES = {
    "usr/lib/erm-greeter/bin/erm_greeter": (DESKTOP + "erm_greeter", 0o755),
    "usr/lib/erm-session/bin/erm_session": (DESKTOP + "erm_session", 0o755),
    "usr/lib/systemd/system/erm-greetd-switch.service": (DESKTOP + "erm-greetd-switch.service", 0o644),
    "usr/lib/systemd/user/erm-session.target": (DESKTOP + "erm-session.target", 0o644),
    "usr/lib/systemd/user/erm-user.service": (USER + "systemd/user/erm-user.service", 0o644),
    "usr/lib/systemd/user/erm-panel.service": (USER + "systemd/user/erm-panel.service", 0o644),
    "usr/lib/sysusers.d/erm-greeter.conf": (DESKTOP + "erm-greeter.sysusers", 0o644),
    "usr/lib/tmpfiles.d/erm-greeter.conf": (DESKTOP + "erm-greeter.tmpfiles", 0o644),
    "usr/share/xsessions/erm-herbstluftwm.desktop": (USER + "erm-herbstluftwm.desktop", 0o644),
    APITOR: (DESKTOP + Path(APITOR).name, 0o644),
}
TARGETS = set(LINKS) | set(COPIES)
SOURCES = set(LINKS.values()) | {src for src, _ in COPIES.values()}
MARKERS = {"opt/damage/bin/damage-node", "usr/lib/systemd/system/damage.service",
           "opt/erm-user/bin/erm", "usr/lib/systemd/user/erm-user.service"}


def inventory(package=None):
    # Use exact database paths. A failed -Qo must never count as unowned.
    args = ["-Qlp", "--", str(package)] if package is not None else ["-Ql"]
    wanted = {os.fsencode(k): k for k in TARGETS | SOURCES | MARKERS}
    found = {}
    with subprocess.Popen([PACMAN, "--color", "never", *args],
                          stdout=subprocess.PIPE) as proc:
        for line in proc.stdout:
            owner, _, path = line.rstrip(b"\n").partition(b" ")
            key = wanted.get(path.lstrip(b"/"))
            if key is not None:
                found.setdefault(key, set()).add(os.fsdecode(owner))
        if proc.wait():
            raise ValueError("pacman could not read the package inventory")
    if package is not None and (not MARKERS <= found.keys() or
                                any(names != {NEW} for names in found.values())):
        raise ValueError("expected the DamageBDD unified Arch package")
    return found


def inspect_path(root, rel, identity):
    path = root / rel
    parent = root
    for part in Path(rel).parts[:-1]:
        parent /= part
        mode = parent.lstat()
        if (not stat.S_ISDIR(mode.st_mode) or mode.st_uid != identity[0]
                or mode.st_mode & 0o022):
            raise ValueError(f"unsafe parent {parent}")
    info = path.lstat()
    if (info.st_uid, info.st_gid) != identity or info.st_nlink != 1:
        raise ValueError(f"unexpected ownership or hard links at {path}")
    return path, info.st_mode


def validate(root, rel, owners, identity):
    src = LINKS[rel] if rel in LINKS else COPIES[rel][0]
    if owners.get(src) != {OLD}:
        raise ValueError(f"no unique erm-user package record for /{src}")
    path, mode = inspect_path(root, rel, identity)
    source, source_mode = inspect_path(root, src, identity)
    if rel in LINKS:
        if rel == ROBOTICS and not stat.S_ISREG(source_mode):
            raise ValueError("expected a regular ECAI Robotics Lab desktop entry")
        # The packaged erm-shell and elocate may themselves be relative links.
        if stat.S_ISLNK(source_mode):
            real = source.resolve(strict=True)
            if not real.is_relative_to(root / RELEASE):
                raise ValueError("source link escapes the installed ERM release")
            _, source_mode = inspect_path(root, str(real.relative_to(root)), identity)
        if not stat.S_ISREG(source_mode) or source_mode & 0o022:
            raise ValueError("unsafe ERM link source")
        target = "/" + src if rel.startswith("usr/bin/") else os.path.relpath(source, path.parent)
        if not stat.S_ISLNK(mode) or os.readlink(path) != target:
            raise ValueError(f"expected an ERM symlink to {target}")
    else:
        if not stat.S_ISREG(mode) or stat.S_IMODE(mode) != COPIES[rel][1]:
            raise ValueError("unexpected file type or permissions")
        if not stat.S_ISREG(source_mode) or source_mode & 0o022:
            raise ValueError("unsafe installed template")
        template = source.read_bytes()
        if rel == APITOR and hashlib.sha256(template).hexdigest() != APITOR_SHA256:
            raise ValueError("unrecognised Apitor policy template")
        if path.read_bytes() != template:
            raise ValueError(f"local changes differ from /{src}")


def plan(root, incoming, owners, identity=(0, 0)):
    adopt, errors = [], []
    for rel in sorted(TARGETS.intersection(incoming)):
        try:
            names = owners.get(rel, set())
            if names - {OLD, NEW}:
                raise ValueError("owned by " + ", ".join(sorted(names)))
            if names:
                continue  # pacman already knows how to handle a package-owned path
            try:
                (root / rel).lstat()
            except FileNotFoundError:
                continue
            validate(root, rel, owners, identity)
            adopt.append(rel)
        except (ValueError, OSError, RuntimeError) as exc:
            errors.append(f"/{rel} — {exc}")
    if errors:
        raise ValueError("refusing migration, review these paths\n" + "\n".join(errors))
    return adopt


def command(package, adopt):
    args = [PACMAN, "-U"]
    for path in adopt:
        if path not in TARGETS:
            raise ValueError("invalid overwrite path")
        args.extend(["--overwrite", path])
    return [*args, "--", str(package)]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--check", action="store_true", help="read-only preflight (default)")
    mode.add_argument("--install", action="store_true", help="recheck and start interactive pacman")
    parser.add_argument("package", type=Path)
    args = parser.parse_args()
    if args.install and os.geteuid() != 0:
        parser.error("run --install as root")
    package = args.package.resolve(strict=True)
    if not package.is_file():
        parser.error("expected a local package file")
    incoming = inventory(package)
    adopt = plan(Path("/"), incoming, inventory())
    print(f"Verified {len(adopt)} unowned legacy ERM paths for adoption.")
    for path in adopt:
        print("  /" + path)
    if not args.install:
        print("Check only. No changes made.")
        return 0
    # Only pacman writes files. Keep all prompts and all other conflict checks.
    sys.stdout.flush()
    return subprocess.call(command(package, adopt))


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (OSError, RuntimeError, ValueError) as error:
        print(f"DamageBDD Arch migration failed — {error}", file=sys.stderr)
        sys.exit(1)
