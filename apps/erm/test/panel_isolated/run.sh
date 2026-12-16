#!/bin/sh
set -eu
tests=$(cd "$(dirname "$0")" && pwd)
export PYTHONDONTWRITEBYTECODE=1 GDK_BACKEND=x11 NO_AT_BRIDGE=1
if command -v xvfb-run >/dev/null && command -v dbus-run-session >/dev/null; then
    exec xvfb-run -a -s "-screen 0 1440x900x24" dbus-run-session -- \
        env ERM_PANEL_TEST_SESSION=1 /usr/bin/python3 -m unittest discover -s "$tests" -v
fi
echo 'Skipping display and D-Bus tests. Install Xvfb and dbus-run-session for full coverage.' >&2
unset ERM_PANEL_TEST_SESSION DISPLAY DBUS_SESSION_BUS_ADDRESS
exec /usr/bin/python3 -m unittest discover -s "$tests" -v
