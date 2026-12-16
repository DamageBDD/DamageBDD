"""X11 window geometry and the herbstluftwm command boundary."""
from __future__ import annotations

import ctypes as C
import re
import secrets
import subprocess
from dataclasses import dataclass


@dataclass(frozen=True)
class Monitor:
    number: int
    x: int
    y: int
    width: int
    height: int

    def dock(self, edge, height):
        return self.x, self.y if edge == "top" else self.y + self.height - height, self.width, height


def struts(rect, edge, root_height):
    """Root pixel coordinates, inclusive endpoints, including offset outputs."""
    x, y, width, height = rect
    result = [0] * 12
    top = edge == "top"
    result[2 if top else 3] = y + height if top else root_height - y
    i = 8 if top else 10
    result[i:i + 2] = [x, x + width - 1]
    return result


class Properties:
    """GDK3 doesn't expose XChangeProperty via GObject introspection."""
    def __init__(self, display):
        self.x = C.CDLL("libX11.so.6")
        self.display = C.c_void_p(hash(display.get_xdisplay()))
        self.x.XInternAtom.argtypes = [C.c_void_p, C.c_char_p, C.c_int]
        self.x.XInternAtom.restype = C.c_ulong
        self.x.XChangeProperty.argtypes = [
            C.c_void_p, C.c_ulong, C.c_ulong, C.c_ulong, C.c_int, C.c_int,
            C.POINTER(C.c_ulong), C.c_int]
        self.atoms = {name: self.x.XInternAtom(self.display, name, 0) for name in
                      (b"_NET_WM_STRUT", b"_NET_WM_STRUT_PARTIAL", b"_NET_WM_DESKTOP")}

    def reserve(self, window, values):
        for key, data in zip(self.atoms.values(), (values[:4], values, [0xffffffff])):
            # Xlib takes native longs even for a 32-bit CARDINAL on LP64.
            self.x.XChangeProperty(self.display, window.get_xid(), key, 6, 32, 0,
                                   (C.c_ulong * len(data))(*data), len(data))


def monitors(output):
    result = []
    for line in output.splitlines():
        match = re.match(r"^(\d+):\s+(\d+)x(\d+)([+-]\d+)([+-]\d+)(?:\s|$)", line)
        if match:
            index, width, height, x, y = map(int, match.groups())
            if width and height and min(x, y) >= 0:
                result.append(Monitor(index, x, y, width, height))
    return result


def tag_list(output):
    return tuple((s[0], s[1:]) for s in output.strip("\n").split("\t")
                 if len(s) > 1 and s[0] in "#+:!.-%")


def hc(*command):
    return subprocess.run(["herbstclient", "-n", *command], check=True, timeout=2,
                          capture_output=True, encoding="utf-8", errors="replace").stdout


def snapshot():
    screens = monitors(hc("list_monitors"))
    if not screens:
        raise ValueError("No monitor geometry yet")
    # Delimit raw output rather than splitting titles on tabs or newlines.
    boundary = "ERM" + secrets.token_hex(12)
    cmd = ["chain"]
    for screen in screens:
        cmd.extend([",", "tag_status", str(screen.number), ",", "echo", boundary])
    parts = hc(*cmd, ",", "try", "get_attr", "clients.focus.title").split(boundary)
    if len(parts) != len(screens) + 1:
        raise ValueError("Incomplete monitor update")
    return (screens, {s.number: tag_list(out) for s, out in zip(screens, parts)},
            " ".join(parts[-1].split())[:512])


def select_tag(index, name):
    # A tag could itself be a chain delimiter. Never interpolate names into
    # a shell or accept them as parts of the chain command.
    separator = "," if name != "," else "."
    return ["herbstclient", "and", separator, "focus_monitor", str(index),
            separator, "use", name]
