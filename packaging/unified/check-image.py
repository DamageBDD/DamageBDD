"""Reject architecture mismatches, leaked runtime state and non-relocatable releases."""
import os
from pathlib import Path
import stat
import sys


def verify(root, machine):
    abi = {"x86_64": 62, "aarch64": 183}[machine]
    for role in ("damage", "erm-user"):
        release = (root / "opt" / role).resolve(strict=True)
        erts, _ = (release / "releases/start_erl.data").read_text().split()
        required = {release / f"erts-{erts}/bin" / name for name in ("beam.smp", "erlexec")}
        if role == "erm-user":
            gtk, = release.glob("lib/erm-*/priv/bin/gtknode4")
            required.add(gtk)
        for path in release.rglob("*"):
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
            if header.startswith(b"\x7fELF"):
                if header[4:7] != b"\x02\x01\x01" or int.from_bytes(header[18:20], "little") != abi:
                    raise ValueError(f"wrong native architecture for {machine}: {path}")
                if mode & 0o111:
                    required.discard(path)
        if required:
            raise ValueError(f"missing native executables: {required}")


if __name__ == "__main__":
    verify(Path(sys.argv[1]), os.uname().machine)
