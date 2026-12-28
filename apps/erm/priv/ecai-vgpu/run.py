#!/usr/bin/env python3
"""Run an unchanged Linux CUDA Driver API client with this private driver."""
import os
import sys

cwd = os.getcwd()
from local import run

cmd = sys.argv[1:]
if cmd[:1] == ['--']:
    cmd = cmd[1:]
if not cmd:
    sys.exit('Usage: python3 run.py [--] EXECUTABLE [ARG ...]')
sys.exit(run(cmd, cwd=cwd).returncode)
