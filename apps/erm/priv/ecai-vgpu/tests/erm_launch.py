#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""End-to-end fixture tests. No Steam client or GPU needed."""
import json
import os
from pathlib import Path
import shlex
import shutil
import subprocess
import tempfile
import time

ROOT = Path(__file__).resolve().parents[1]
APP = "782330"
OTHER = "12345678901234567890"
ARGS = ["--flag", "a b", "literal; $(exit 42)", "", "unicode ✓"]


def write_exe(path, text):
    path.write_text(text)
    path.chmod(0o700)


def wait_until(test):
    deadline = time.monotonic()+5
    while not test():
        assert time.monotonic()<deadline, "Timed out waiting for fixture"
        time.sleep(.03)


with tempfile.TemporaryDirectory(prefix="erm play ") as tmp:
    base = Path(tmp)
    kit = base/"release"
    kit.mkdir()
    linked = base/"Sam's launcher"
    linked.symlink_to(kit, target_is_directory=True)
    launch = linked/"erm-ecai-launch"
    # Workbench exports regular source files. Only our fixture must execute.
    shutil.copyfile(ROOT/"erm-ecai-launch", launch)
    launch.chmod(0o700)
    src = (ROOT/"doom-eternal.sh").read_text()
    search = "/usr/lib/pressure-vessel/overrides/share/vulkan/icd.d /usr/share/vulkan/icd.d /etc/vulkan/icd.d"
    assert search in src
    write_exe(kit/"doom-eternal.sh", src.replace(search, '"$HOME"'))
    (base/"lvp_icd.json").touch()
    (kit/"run.py").write_text('import sys,os;assert sys.argv[1]=="--";os.execvp(sys.argv[2],sys.argv[2:])')
    marker = base/"ran.json"
    game = base/"game with spaces"
    steam = base/"Steam program"
    write_exe(game, """#!/usr/bin/env python3
import json, os, sys
from pathlib import Path
data = [sys.argv[1:]] + [os.getenv(k) for k in ('GALLIUM_DRIVER','LIBGL_ALWAYS_SOFTWARE','VK_LOADER_DRIVERS_SELECT','ERM_ECAI_GATE')]
p = Path.home()/'ran.tmp'
p.write_text(json.dumps(data))
p.replace(Path.home()/'ran.json')
""")
    write_exe(base/"vulkaninfo", """#!/bin/bash
set -eu
[[ $1 == --summary && $VK_LOADER_DRIVERS_SELECT == 'lvp_icd*' ]]
echo 'GPU0:'
echo "deviceType = ${TYPE:-PHYSICAL_DEVICE_TYPE_CPU}"
echo 'deviceName = llvmpipe (fixture)'
""")
    write_exe(base/"vkcube", """#!/bin/bash
touch "$HOME/cube"
exit 1
""")
    write_exe(steam, """#!/bin/bash
set -eu
[[ $1 == -silent && $2 == -applaunch ]]
export SteamAppId=${FAKE_ID:-$3}
shift 3
exec "$@"
""")
    env = dict(HOME=tmp, XDG_STATE_HOME=str(base/"my state"), PATH=f"{tmp}:/usr/bin:/bin",
               DISPLAY="test", ERM_ECAI_TIMEOUT="2")
    state = Path(env["XDG_STATE_HOME"])/"erm"/"ecai"
    active = state/("pending-"+APP)/"active"

    def run(*cmd, **extra):
        return subprocess.run([launch,*cmd], env={**env,**extra}, cwd=tmp,
                              capture_output=True, text=True, timeout=7)

    def request(app=APP, **extra):
        return run("--steam",app,"--",steam,"-silent","-applaunch",app,
                   launch,"--steam-hook",app,game,*ARGS,**extra)

    def check_game(gl=None, vk=None):
        wait_until(marker.exists)
        assert json.loads(marker.read_text()) == [ARGS,gl,"1" if gl else None,vk,None]
        marker.unlink()

    def normal():
        assert run("--steam-hook",APP,game,*ARGS).returncode==0
        check_game()

    result=run("--print-option",APP)
    assert shlex.split(result.stdout)==[str(launch),"--steam-hook",APP,"%command%"]
    assert result.stdout.startswith("'")
    for bad in ("-1","1a","１２","7"*21):
        assert run("--print-option",bad).returncode
    percent=base/"bad%dir"
    percent.symlink_to(kit,target_is_directory=True)
    assert subprocess.run([percent/launch.name,"--print-option",APP],capture_output=True).returncode

    normal()
    (kit/"build").mkdir()
    write_exe(kit/"build/rift-guest", """#!/usr/bin/env python3
import os, sys
from pathlib import Path
assert Path.cwd() == Path(__file__).resolve().parents[1]
assert os.environ['GALLIUM_DRIVER'] == 'llvmpipe'
assert sys.argv[1:] in ([], ['--verify'])
""")
    assert run("--rift").returncode == run("--rift","--verify").returncode == 0
    assert run("--rift","--unexpected").returncode != 0
    assert run("--native","--",game,*ARGS).returncode==0
    check_game("llvmpipe")
    assert run("--software","--",game,*ARGS).returncode==0
    check_game("llvmpipe","lvp_icd*")
    for app in (APP,OTHER):
        result=request(app)
        assert result.returncode==0, result.stderr
        check_game("llvmpipe","lvp_icd*")
        normal()
        normal()
    assert not (base/"cube").exists()
    result=request(TYPE="DISCRETE_GPU")
    assert result.returncode and "lavapipe CPU" in result.stderr
    assert not marker.exists()
    assert any("lavapipe CPU" in p.read_text() for p in state.glob("steam-*/request.log"))
    assert request(FAKE_ID="42").returncode
    assert run("--steam",APP,"--",steam,"-applaunch","1").returncode
    assert not marker.exists()
    normal()

    # A previously running Steam process triggers the hook independently.
    # The initial client exits immediately, without passing a private env.
    silent=[launch,"--steam",APP,"--","/bin/true","-applaunch",APP]
    with subprocess.Popen(silent,env=env,stdout=subprocess.PIPE,stderr=subprocess.PIPE) as proc:
        wait_until(active.exists)
        time.sleep(.1)
        assert run("--steam-hook",APP,game,*ARGS,SteamAppId=APP).returncode==0
        proc.communicate(timeout=4)
        assert proc.returncode==0
    check_game("llvmpipe","lvp_icd*")
    normal()
    # No callback and a simultaneous second CPU request.
    with subprocess.Popen(silent,env={**env,"ERM_ECAI_TIMEOUT":"1"},
                          stdout=subprocess.PIPE,stderr=subprocess.PIPE) as proc:
        wait_until(active.exists)
        conflict=request()
        assert conflict.returncode and "already pending" in conflict.stderr
        _, err = proc.communicate(timeout=4)
        assert proc.returncode and b"Launch Options" in err
    assert not active.exists()
    normal()
    # A crash can leave files behind. Their directory no longer has a live
    # owner lock. The next normal Play must remain entirely unchanged.
    with subprocess.Popen(silent,env=env,stdout=subprocess.PIPE,stderr=subprocess.PIPE) as proc:
        wait_until(active.exists)
        proc.kill()
        proc.wait()
    assert active.exists()
    normal()
    assert request().returncode==0
    check_game("llvmpipe","lvp_icd*")
    assert not active.exists()
    print("PASS ERM launch fixtures, CPU probes, Steam handshake, timeout, concurrent and ordinary Play")
