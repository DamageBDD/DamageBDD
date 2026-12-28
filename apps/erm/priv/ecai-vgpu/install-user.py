#!/usr/bin/env python3
"""Stage, validate and activate the optional ERM Games runtime for just this user."""
import argparse
import fcntl
import hashlib
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile

SRC = Path(__file__).resolve().parent
XDG = Path(os.environ.get("XDG_DATA_HOME") or Path.home()/".local/share")
BASE = XDG/"erm/games"
LIVE = BASE/"ecai"
MARKER = ".erm-games-ecai"
FILES = ("erm-ecai-launch","doom-eternal.sh","build/ecai-host","build/rift-guest",
         "build/guest/libcuda.so.1","build/guest/libcudart.so.12","lighting.ptx")


# The source tree stays data-only. Restore only these entry points in the
# private release directory. Nothing in the checkout needs a mode change.
ENTRY_POINTS = ("erm-ecai-launch", "doom-eternal.sh", "test.sh", "guest.sh",
                "compare.sh", "vm.sh", "tests/nvcc-sm75.sh", "check_ptx.py",
                "install-user.py", "run.py", "local.py")


def require(test, msg):
    if not test:
        raise ValueError(msg)


def release(name):
    require(re.fullmatch(r"\.ecai-release-[0-9a-z_]+",name), "Refusing unmanaged release path " + name)
    p = BASE/name
    require(not p.is_symlink() and (p/MARKER).is_file(), "Missing managed release at " + str(p))
    return p


def current():
    if not LIVE.is_symlink():
        require(not LIVE.exists(), f"Preserving existing {LIVE}. Choose a different path or inspect it first.")
        return None
    return release(os.readlink(LIVE))


def activate(target, previous):
    require(current() == previous, "Active release changed during installation. Retry.")
    with tempfile.TemporaryDirectory(dir=BASE) as temp:
        pointer = Path(temp)/"ecai"
        pointer.symlink_to(target.name, target_is_directory=True)
        os.replace(pointer,LIVE)
    print("Active ERM Games runtime",LIVE,"->",target.name,flush=True)


def source():
    manifest = (SRC/"SHA256SUMS").read_bytes()
    paths = []
    for line in manifest.decode().splitlines():
        sha, name = line.split("  ",1)
        src = SRC/name
        require(src.is_relative_to(SRC) and src.resolve()==src and src.is_file(), "Invalid file " + name)
        require(hashlib.sha256(src.read_bytes()).hexdigest()==sha, "Source hash mismatch for " + name)
        paths.append(name)
    return hashlib.sha256(manifest).hexdigest(),paths


def run(path,*cmd):
    env = dict(os.environ, PYTHONDONTWRITEBYTECODE="1", OMP_NUM_THREADS="4")
    subprocess.run(cmd,cwd=path,env=env,check=True)


def verify(path):
    for name in FILES:
        require((path/name).is_file(), "Missing " + name)
    for name in ("erm-ecai-launch", "doom-eternal.sh", "build/ecai-host", "build/rift-guest"):
        require(os.access(path/name, os.X_OK), "Not executable in the staged runtime: " + name)
    # Old managed releases predate the --rift desktop shortcut.
    run(path, "./erm-ecai-launch","--native","--",str(path/"build/rift-guest"),"--verify")


def install(action):
    old = current()
    if action.rollback:
        require(old is not None and (old/".previous").is_file(),"No previous release recorded.")
        target = release((old/".previous").read_text().strip())
        verify(target)
        activate(target,old)
        return
    sha, names = source()
    if action.check:
        print("Verified",len(names),"runtime source files. User destination",LIVE)
        return
    if old and not action.rebuild and (old/MARKER).read_text().strip() == sha:
        verify(old)
        print("Release already active. Use --rebuild to replace this build.")
        return
    stage = Path(tempfile.mkdtemp(prefix=".ecai-release-",dir=BASE))
    try:
        for name in names+["SHA256SUMS"]:
            dst = stage/name
            dst.parent.mkdir(parents=True,exist_ok=True)
            shutil.copy2(SRC/name,dst)
        for name in ENTRY_POINTS:
            (stage/name).chmod(0o700)
        run(stage,"make","-j4","all")
        run(stage,sys.executable,"-B","tests/erm_launch.py")
        run(stage,sys.executable,"-B","tests/doom-launcher.py")
        verify(stage)
        if old:
            (stage/".previous").write_text(old.name+"\n")
        (stage/MARKER).write_text(sha+"\n")
        activate(stage,old)
    except BaseException:
        if not LIVE.is_symlink() or os.readlink(LIVE) != stage.name:
            shutil.rmtree(stage)
        raise


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    actions = parser.add_mutually_exclusive_group()
    for opt in ("check","rollback","rebuild"):
        actions.add_argument("--"+opt,action="store_true")
    action = parser.parse_args()
    require(BASE.is_absolute() and ":" not in str(BASE) and "%" not in str(BASE)
            and not any(ord(c)<32 or ord(c)==127 for c in str(BASE)),
            "Use an absolute XDG data path without colons, percent signs or control characters.")
    if action.check:
        install(action)
        return
    os.umask(0o077)
    BASE.mkdir(parents=True,exist_ok=True)
    fd = os.open(BASE,os.O_RDONLY|os.O_DIRECTORY|os.O_CLOEXEC)
    try:
        fcntl.flock(fd,fcntl.LOCK_EX|fcntl.LOCK_NB)
        install(action)
    finally:
        os.close(fd)


if __name__=="__main__":
    try:
        main()
    except (ValueError,OSError,subprocess.CalledProcessError) as exc:
        sys.exit("ECAI installation stopped. "+str(exc))
