#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Exercise wrapper control flow with fixtures only. No Steam or Vulkan calls."""
import os
from pathlib import Path
import shlex
import subprocess
import tempfile


def write_exec(path, text):
    path.write_text(text)
    path.chmod(0o700)


src = Path(__file__).resolve().parents[1] / "doom-eternal.sh"
with tempfile.TemporaryDirectory(prefix="doom launcher ") as tmp:
    base = Path(tmp)
    wrapper = base / "doom-eternal.sh"
    # Only redirect the fixed system ICD search to this fixture directory.
    search = "/usr/lib/pressure-vessel/overrides/share/vulkan/icd.d /usr/share/vulkan/icd.d /etc/vulkan/icd.d"
    assert search in src.read_text()
    write_exec(wrapper, src.read_text().replace(search, '"$TEST_DIR"'))
    host_icd = base / "lvp_icd.json"
    marker = base / "command received"
    game = base / "command with spaces"
    write_exec(base / "vulkaninfo", """#!/bin/bash
set -eu
[[ $1 == --summary && $VK_LOADER_DRIVERS_SELECT == 'lvp_icd*' ]]
[[ -z ${VK_ICD_FILENAMES:-} ]]
if [[ ${VK_DRIVER_FILES:-} ]]; then
    [[ $VK_DRIVER_FILES == "$TEST_DIR/lvp_icd.json" ]]
    echo explicit >> "$TEST_DIR/calls"
else
    echo filtered >> "$TEST_DIR/calls"
fi
echo 'GPU0:'
echo '    deviceType = PHYSICAL_DEVICE_TYPE_CPU'
echo '    deviceName = llvmpipe (test only)'
case ${CASE:-} in
    mixed) echo 'GPU1:'; echo 'deviceType = PHYSICAL_DEVICE_TYPE_DISCRETE_GPU';;
    missing) echo 'deviceName = unknown';;
    failed) exit 7;;
    filterfail) [[ -n ${VK_DRIVER_FILES:-} ]] || exit 5;;
esac
""")
    write_exec(base / "vkcube", """#!/bin/bash
set -eu
[[ $1 == --c && $2 == 30 && -z ${VK_DRIVER_FILES:-} && ${CASE:-} != cubefail ]]
echo cube >> "$TEST_DIR/calls"
""")
    write_exec(game, """#!/bin/bash
set -eu
[[ $VK_LOADER_DEBUG == *driver* && $PROTON_LOG == 1 && -d $PROTON_LOG_DIR ]]
[[ $VK_LOADER_DRIVERS_SELECT == 'lvp_icd*' && -z ${VK_DRIVER_FILES:-} ]]
[[ $1 == 'literal argument' && $2 == '$(echo bad)' ]]
echo 'diagnostic' >&2
touch "$TEST_DIR/command received"
exit 17
""")
    env = dict(HOME=tmp, TEST_DIR=tmp, PATH=f"{tmp}:/usr/bin:/bin", DISPLAY="fixture",
               VK_DRIVER_FILES="old", VK_ICD_FILENAMES="old")

    def run(*args, **extra):
        return subprocess.run([wrapper, *args], env={**env, **extra}, cwd=base,
                              capture_output=True, text=True, timeout=10)

    options = run("--print-options")
    assert shlex.split(options.stdout) == [str(wrapper), "--steam", "%command%"]
    steam = ["--steam", str(game), "literal argument", "$(echo bad)"]
    assert run("--check").returncode == 1  # no manifest
    host_icd.touch()
    assert run("--check", DISPLAY="").returncode == 1
    assert run(*steam).returncode == 1
    assert run(*steam, SteamAppId="1").returncode == 1
    assert run("--check").returncode == 0
    assert (base / "calls").read_text().splitlines() == ["explicit", "filtered", "cube"]
    for failure in ("mixed", "missing", "failed", "filterfail", "cubefail"):
        assert run(*steam, SteamAppId="782330", CASE=failure).returncode == 1
        assert not marker.exists()
    assert run(*steam, SteamAppId="782330").returncode == 17
    assert marker.exists()
    log, = base.glob(".local/state/ecai/doom-eternal/*/steam.log")
    assert log.read_text().strip() == "diagnostic"
    assert (log.parent.stat().st_mode & 0o077) == 0
    print("PASS launcher fixtures, quoting, fail-closed checks, app ID, log capture and exit propagation")
