#!/usr/bin/env python3
"""Install the checkout's CLI and watcher as one executable, without pip."""
# SPDX-License-Identifier: Apache-2.0
import os
from pathlib import Path
import stat
import subprocess
import sys
import tempfile
import zipfile

SOURCE = Path(__file__).resolve().parents[1] / "priv" / "locate"
MARKER = b"ecai-locate/user-install/v1"


def install():
    if sys.version_info < (3, 10):
        raise SystemExit("ECAI Locate requires Python 3.10 or newer.")
    dest = Path.home() / ".local" / "bin" / "elocate"
    dest.parent.mkdir(parents=True, exist_ok=True)
    exists = os.path.lexists(dest)
    if exists:
        info = dest.lstat()
        managed = False
        if stat.S_ISREG(info.st_mode) and info.st_uid == os.geteuid() and zipfile.is_zipfile(dest):
            with zipfile.ZipFile(dest) as old:
                managed = old.comment == MARKER
        if not managed:
            raise SystemExit(f"Kept the existing {dest}. Run {SOURCE / 'elocate'} directly.")
    # Stage beside the destination so a failed build leaves the old command intact.
    with tempfile.TemporaryDirectory(dir=dest.parent, prefix=".elocate-") as work:
        candidate = Path(work) / "elocate"
        with candidate.open("xb") as stream:
            stream.write(b"#!/usr/bin/env python3\n")
            with zipfile.ZipFile(stream, "w", compression=zipfile.ZIP_DEFLATED) as z:
                z.comment = MARKER
                z.write(SOURCE / "elocate", "__main__.py")
                z.write(SOURCE / "elocate_watch.py", "elocate_watch.py")
        candidate.chmod(0o755)
        subprocess.run([candidate, "--help"], check=True, stdout=subprocess.DEVNULL)
        if exists:
            os.replace(candidate, dest)
        else:
            os.link(candidate, dest)
    print(f"Installed {dest}")


if __name__ == "__main__":
    try:
        install()
    except (OSError, subprocess.CalledProcessError, zipfile.BadZipFile) as error:
        raise SystemExit(f"Install failed. {error}") from None
