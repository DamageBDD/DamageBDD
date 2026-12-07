#!/usr/bin/env bash
if pgrep -u "$(id -u)" -x onboard >/dev/null 2>&1; then
    pkill -u "$(id -u)" -x onboard
else
    exec onboard
fi
