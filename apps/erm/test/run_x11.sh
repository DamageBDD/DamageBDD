#!/bin/sh
# The caller owns the private scratch directory and removes it on exit.
set -eu
scratch=$1
screen=$2
shift 2
export GSK_RENDERER=cairo G_DEBUG=fatal-criticals
if [ "${MOTION_USE_DISPLAY:-0}" = 1 ]; then
    exec "$@"
fi

for tool in xvfb-run Xvfb xauth; do
    command -v "$tool" >/dev/null || {
        echo "Headless GTK tests require $tool" >&2
        exit 1
    }
done

# Keep X11 authentication enabled. xvfb-run otherwise sends the server's
# diagnostics to /dev/null, leaving just a GTK display error in EUnit.
log="$scratch/xvfb.log"
: > "$log"
export GDK_BACKEND=x11
# These tests render with Cairo. Avoid loading the server's GLX driver
# stack in the device-less sandbox. Keep this private display alive when
# the last probe client disconnects, until xvfb-run tears it down.
server_args="-screen 0 $screen -extension GLX -noreset"
if xvfb-run -a -e "$log" -s "$server_args" sh -ec '
    # xvfb-run can start the command even if Xvfb died during startup.
    # Use an installed X client when available, before starting the VM.
    if command -v xdpyinfo >/dev/null; then
        xdpyinfo -display "$DISPLAY" >/dev/null || {
            echo "Xvfb display $DISPLAY failed the xdpyinfo probe" >&2
            exit 1
        }
    elif command -v xdotool >/dev/null; then
        xdotool getdisplaygeometry >/dev/null || {
            echo "Xvfb display $DISPLAY failed the xdotool probe" >&2
            exit 1
        }
    fi
    exec "$@"
' erm-x11 "$@"; then
    exit 0
else
    status=$?
    echo "Headless GTK command $1 failed (exit $status). Xvfb diagnostics follow." >&2
    cat "$log" >&2
    exit "$status"
fi
