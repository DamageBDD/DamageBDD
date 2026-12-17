#!/bin/sh
# Run from any directory. All input, screenshots and clipboard operations
# stay in the temporary HOME and the private X server.
set -eu
cd "$(dirname "$0")/../.."
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
export HOME="$tmp" XDG_CONFIG_HOME="$tmp/.config" ERM_SHOT_DIR="$tmp/My Shots"
export ERL_CRASH_DUMP=/dev/null
unset PYTHONOPTIMIZE
erlc -Werror -DTEST -o "$tmp" src/erm_panel_x11_wire.erl src/erm_shot*.erl test/shot_isolated/*_tests.erl
erl +S 2:2 -boot no_dot_erlang -pa "$tmp" -noshell -eval '
    Suites = [list_to_atom(filename:basename(F, ".erl"))
              || F <- filelib:wildcard("test/shot_isolated/*_tests.erl")],
    case eunit:test(Suites, [verbose]) of ok -> halt(0); _ -> halt(1) end.'

# -noreset retains the test background between independent X clients.
xvfb-run -a -s '-screen 0 1024x768x24 -noreset' python3 - <<'PY'
import io
import os
from pathlib import Path
from subprocess import Popen, check_output, run, DEVNULL
import time
from contextlib import contextmanager
from PIL import Image

out = Path(os.environ["ERM_SHOT_DIR"])
colour = "#146693"


def xdo(*args):
    return check_output(["xdotool", *map(str, args)], timeout=6)


def drag(x1, y1, x2, y2):
    xdo("mousemove", x1, y1, "mousedown", 1, "mousemove", x2, y2, "mouseup", 1)


@contextmanager
def running(*argv):
    with Popen(argv) as proc:
        try:
            yield proc
        finally:
            if proc.poll() is None:
                proc.kill()


@contextmanager
def editor(mode):
    with running("erl", "+S", "2:2", "-boot", "no_dot_erlang", "-pa", os.environ["HOME"],
                 "-noshell", "-noinput", "-s", "erm_shot", "main", "-extra", mode) as proc:
        xdo("search", "--sync", "--onlyvisible", "--name", "^ERM Shot$")
        yield
        status = proc.wait(timeout=8)
        assert status == 0, (mode, status)


def clipboard():
    return check_output(["xclip", "-selection", "clipboard", "-t", "image/png", "-o"], timeout=4)


run(["xsetroot", "-solid", colour], check=True)
with editor("region"):
    # Drag backwards. A subsequent desktop change must not reach the frozen image.
    drag(610, 503, 210, 203)
    run(["xsetroot", "-solid", "#fedcba"], check=True)
    xdo("key", "b")
    drag(310, 303, 410, 403)
    xdo("key", "ctrl+z", "ctrl+shift+z", "a")
    drag(230, 230, 500, 275)
    xdo("key", "ctrl+z", "ctrl+s")

saved, = out.glob("*.png")
assert saved.stat().st_mode & 0o777 == 0o600
expected = Image.new("RGB", (400, 300), colour)
expected.paste("black", (100, 100, 200, 200))
with Image.open(saved) as image:
    assert image.format == "PNG" and image.size == expected.size, image.size
    assert image.convert("RGBA").tobytes() == expected.convert("RGBA").tobytes(), "crop or blackout changed"

with editor("full"):
    xdo("key", "Return")
data = clipboard()
assert data == clipboard(), "clipboard owner must survive exit and repeated pastes"
with Image.open(io.BytesIO(data)) as image:
    assert image.size == (1024, 768), image.size
    assert image.convert("RGB").getcolors(1) == [(1024 * 768, (254, 220, 186))], "overlay leaked"

with editor("region"):
    drag(100, 200, 500, 490)
    xdo("key", "Escape")
assert clipboard() == data and list(out.iterdir()) == [saved], "cancel changed an output"

# Each annotation should change only its own horizontal band in the crop.
with editor("region"):
    drag(100, 100, 500, 500)
    for y, key in enumerate(("a", "r", "p")):
        xdo("key", key)
        drag(150, 120 + y * 100, 300, 180 + y * 100)
    xdo("key", "t", "mousemove", 150, 430, "click", 1, "type", "Hello")
    xdo("key", "Return", "ctrl+c")
with Image.open(io.BytesIO(clipboard())) as image:
    assert image.size == (400, 400), image.size
    for y in range(0, 400, 100):
        assert len(image.crop((0, y, 400, y + 100)).getcolors()) > 1, y

# Supply a real EWMH active window, with a parent frame and nonzero offsets.
with running("herbstluftwm", "-c", "/bin/true"):
    for _ in range(100):
        if run(["herbstclient", "version"], stdout=DEVNULL, stderr=DEVNULL).returncode == 0:
            break
        time.sleep(0.03)
    run(["herbstclient", "rule", "title=Fixture", "floating=on", "focus=on"], check=True)
    with running("xmessage", "-geometry", "333x177+161+241", "-title", "Fixture", "Hello"):
        xdo("search", "--sync", "--onlyvisible", "--name", "^Fixture$")
        with editor("window"):
            xdo("key", "ctrl+c")
        with Image.open(io.BytesIO(clipboard())) as image:
            assert image.size == (333, 177), image.size
print("ERM Shot X11 tests passed")
PY
