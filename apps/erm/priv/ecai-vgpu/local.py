#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Start a private host for one local Linux driver client."""
import os
import subprocess
import sys
import tty
from pathlib import Path

root = Path(__file__).resolve().parent


def run(cmd, *, capture=False, overrides=None, log=None, timeout=None, cwd=None):
    driver = root / 'build/guest'
    service = root / 'build/ecai-host'
    if not (driver/'libcuda.so.1').is_file() or not service.is_file():
        raise SystemExit('Build the private compute library and host with make core')
    paths = [str(driver)]
    if os.environ.get('LD_LIBRARY_PATH'):
        paths.append(os.environ['LD_LIBRARY_PATH'])
    if ':' in str(driver):
        raise SystemExit('Choose a project path without colons for the dynamic loader')
    master, slave = os.openpty()
    try:
        tty.setraw(slave)
        env = dict(os.environ, ECAI_PORT=os.ttyname(slave), LD_LIBRARY_PATH=os.pathsep.join(paths))
        env.update(overrides or {})
        backend = subprocess.Popen([service, '--fd', str(master)], pass_fds=(master,),
                                   cwd=root, stderr=log)
    except BaseException:
        os.close(slave)
        raise
    finally:
        os.close(master)
    try:
        return subprocess.run(cmd, env=env, capture_output=capture, timeout=timeout, cwd=cwd or root)
    finally:
        os.close(slave)
        try:
            backend.wait(timeout=2)
        except subprocess.TimeoutExpired:
            backend.terminate()
            backend.wait()
        if backend.returncode:
            raise RuntimeError('backend failed, status '+str(backend.returncode))


if __name__ == '__main__':
    modes = {'--client':['./build/client','lighting.ptx'], '--play':['./build/rift-guest'],
             '--verify':['./build/rift-guest','--verify'], '--smoke':['./build/rift-guest']}
    if len(sys.argv)!=2 or sys.argv[1] not in modes:
        sys.exit('Use --client, --play, --verify or --smoke')
    opts = {}
    if sys.argv[1]=='--smoke':
        opts = dict(SDL_VIDEODRIVER='dummy', SDL_AUDIODRIVER='dummy', ECAI_SMOKE_FRAMES='12')
    sys.exit(run(modes[sys.argv[1]], overrides=opts).returncode)
