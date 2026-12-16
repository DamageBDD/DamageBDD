#!/usr/bin/env python3
"""Build and photograph real GTK Lens with isolated, generated media fixtures."""
import argparse
import csv
import hashlib
import json
import os
from pathlib import Path
import select
import shlex
import subprocess
import time

HERE = Path(__file__).resolve().parent
APP = HERE.parents[1]


def run(args, **kwargs):
    subprocess.run([str(a) for a in args], check=True, **kwargs)


def build(out):
    ebin = out / "ebin"
    ebin.mkdir(exist_ok=True)
    names = ["erm_log", "gtkgs", "gtknode4", "gtknode4_port", "gtknode4_sup"]
    sources = [APP / "src" / (name + ".erl") for name in names]
    sources.extend((APP / "src").glob("erm_lens*.erl"))
    run(["erlc", "-DTEST", "-I", APP / "src", "-o", ebin, *sources, HERE / "lens_fixture.erl"])
    erl_root = subprocess.check_output(["erl", "-noshell", "-eval",
        'io:format("~s", [code:root_dir()]), halt().'], text=True)
    cflags = shlex.split(subprocess.check_output(["pkg-config", "--cflags", "gtk4"], text=True))
    libs = shlex.split(subprocess.check_output(["pkg-config", "--libs", "gtk4", "x11"], text=True))
    native = out / "lens-native"
    run([os.environ.get("CC", "cc"), "-std=gnu11", "-O1", "-Wall", "-Wextra", *cflags,
         "-I" + erl_root + "/usr/include", HERE / "lens_capture.c",
         APP / "c_src/gtknode4/gtknode4_motion.c", *libs,
         "-L" + erl_root + "/usr/lib", "-lei", "-pthread", "-lm", "-o", native])
    inputs = sources + [HERE / "lens_fixture.erl", HERE / "lens_capture.c"]
    inputs.extend((APP / "c_src/gtknode4").glob("*.[ch]"))
    (out / "source-sha256.json").write_text(json.dumps(
        {str(p): hashlib.sha256(p.read_bytes()).hexdigest() for p in inputs}, indent=2) + "\n")
    media = out / "generated-test-video.mp4"
    run(["ffmpeg", "-hide_banner", "-loglevel", "error", "-y", "-f", "lavfi", "-i",
         "testsrc2=s=540x960:r=24", "-vf",
         "drawbox=x=0:y=400:w=540:h=150:color=black@0.8:t=fill,"
         "drawtext=text='LENS TEST FOOTAGE':fontcolor=white:fontsize=30:x=(w-tw)/2:y=430,"
         "drawtext=text='Generated locally':fontcolor=white:fontsize=22:x=(w-tw)/2:y=480",
         "-t", "6", "-c:v", "libx264", "-pix_fmt", "yuv420p", "-movflags", "+faststart", media])
    return ebin, native, media


def wait_for(predicate, seconds=20):
    deadline = time.monotonic() + seconds
    while time.monotonic() < deadline:
        if predicate():
            return
        time.sleep(.1)
    raise AssertionError("Timed out waiting for fixture")


def inspect(path, expected_width, expected_height, scene, expected_playing=1):
    with path.open() as stream:
        rows = list(csv.DictReader(stream, delimiter="\t"))
    for row in rows:
        for key in ["x", "y", "width", "height", "min_width", "min_height"]:
            row[key] = float(row[key])
    window = next(r for r in rows if r["type"] == "window")
    errors = []
    if abs(window["width"] - expected_width) > .5:
        errors.append(f"window expanded to {window['width']} instead of {expected_width}")
    if abs(window["height"] - expected_height) > 2:
        errors.append(f"window expanded to {window['height']} instead of {expected_height}")
    overflow = [r for r in rows if r["mapped"] == "1" and
                (r["x"] < -1 or r["x"] + r["width"] > window["width"] + 1)]
    if overflow:
        errors.append("horizontal overflow: " + str([(r["id"], r["type"], r["width"]) for r in overflow]))
    buttons = [r for r in rows if r["type"] == "button" and r["mapped"] == "1"]
    tall = [r for r in buttons if r["height"] > 72]
    if tall:
        errors.append("buttons expanded vertically: " + str([(r["id"], r["height"]) for r in tall]))
    scrolls = [r for r in rows if r["type"] == "scrolled_box"]
    scroll_height = max((r["height"] for r in scrolls), default=0)
    if scroll_height < expected_height * .55:
        errors.append(f"feed occupies only {scroll_height}/{expected_height} pixels vertically")
    videos = [r for r in rows if r["type"] == "video"]
    if scene == "populated" and not videos:
        errors.append("populated fixture has no native video widgets")
    prepared = sum(r["media_prepared"] == "1" for r in videos)
    playing = sum(r["media_playing"] == "1" for r in videos)
    if scene == "populated" and not prepared:
        errors.append("local fixture video did not decode; check GTK media backend/codecs")
    if scene == "populated" and playing != expected_playing:
        errors.append(f"expected {expected_playing} playing visible video, got {playing}")
    if scene == "populated" and videos and max(r["height"] for r in videos) < expected_height * .4:
        errors.append("video stage does not dominate the feed")
    return {"width": window["width"], "height": window["height"], "feed_height": scroll_height,
            "max_button_height": max((r["height"] for r in buttons), default=0),
            "videos": len(videos), "prepared_videos": prepared, "playing_videos": playing,
            "playing_ids": [r["id"] for r in videos if r["media_playing"] == "1"],
            "errors": errors}


def capture(out, build_info, scene, width, height):
    ebin, native, media = build_info
    name = f"lens-{scene}-{width}x{height}"
    for suffix in [".done", ".png", ".tsv"]:
        (out / (name + suffix)).unlink(missing_ok=True)
    (out / "capture.request").unlink(missing_ok=True)
    env = {**os.environ, "LENS_CAPTURE_DIR": str(out), "LENS_NATIVE": str(native),
           "LENS_VIDEO": str(media), "LENS_SCENE": scene, "LENS_WIDTH": str(width),
           "LENS_HEIGHT": str(height), "GTK_A11Y": "none", "GSETTINGS_BACKEND": "memory",
           "GSK_RENDERER": "cairo", "G_DEBUG": "fatal-criticals"}
    with (out / (name + ".log")).open("w+") as log:
        vm = subprocess.Popen(["erl", "+S", "2:2", "-noshell", "-name", "lens_visual_" + str(os.getpid()) + "@127.0.0.1",
                               "-pa", str(ebin), "-s", "lens_fixture", "main"],
                              env=env, cwd=out, stdin=subprocess.PIPE, stdout=log, stderr=subprocess.STDOUT)
        try:
            def ready():
                log.flush()
                if vm.poll() is not None:
                    raise RuntimeError((out / (name + ".log")).read_text())
                return "LENS_READY" in (out / (name + ".log")).read_text()
            wait_for(ready)
            time.sleep(2.5)
            (out / "capture.request").write_text(name)
            wait_for(lambda: (out / (name + ".done")).exists())
            assert (out / (name + ".png")).is_file(), "GTK snapshot not produced"
            result = inspect(out / (name + ".tsv"), width, height, scene)
            if scene == "populated" and width == 360:
                # Emit the actual native GtkButton signal. It crosses the C-node
                # transport and GTKGS subscription before reaching Lens.
                for suffix, playing in [("paused", 0), ("resumed", 1)]:
                    stem = name + "-" + suffix
                    (out / (stem + ".done")).unlink(missing_ok=True)
                    (out / "input.request").write_text((out / "play-control.txt").read_text())
                    wait_for(lambda: not (out / "input.request").exists())
                    time.sleep(.5)
                    (out / "capture.request").write_text(stem)
                    wait_for(lambda: (out / (stem + ".done")).exists())
                    checked = inspect(out / (stem + ".tsv"), width, height, scene, playing)
                    result["errors"].extend(checked["errors"])
                result["native_pause_resume"] = True
                vm.stdin.write(b"scroll\n")
                vm.stdin.flush()
                time.sleep(2)
                stem = name + "-scrolled"
                (out / (stem + ".done")).unlink(missing_ok=True)
                (out / "capture.request").write_text(stem)
                wait_for(lambda: (out / (stem + ".done")).exists())
                checked = inspect(out / (stem + ".tsv"), width, height, scene)
                result["errors"].extend(checked["errors"])
                if checked["playing_ids"] == result["playing_ids"]:
                    result["errors"].append("scroll did not transfer playback to the next visible video")
                result["scroll_playback_transfer"] = True
            return result
        finally:
            if vm.poll() is None:
                vm.stdin.write(b"quit\n")
                vm.stdin.flush()
                try:
                    vm.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    vm.kill()
                    vm.wait()
            vm.stdin.close()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--out", type=Path, required=True)
    parser.add_argument("--widths", default="360,480,1280,1880")
    parser.add_argument("--scenes", default="empty,populated,verifier_unavailable")
    parser.add_argument("--display", help="Use this display instead of an isolated Xvfb")
    parser.add_argument("--tcp", action="store_true", help="Use TCP Xvfb in containers that block Unix sockets")
    args = parser.parse_args()
    out = args.out.resolve()
    out.mkdir(parents=True, exist_ok=True)
    build_info = build(out)
    xvfb = None
    if args.display:
        os.environ["DISPLAY"] = args.display
    else:
        read_fd, write_fd = os.pipe()
        transport = ["-nolisten", "unix", "-nolisten", "local", "-listen", "tcp", "-ac", "-nolock"] if args.tcp else ["-nolisten", "tcp"]
        xvfb = subprocess.Popen(["Xvfb", "-screen", "0", "2000x1200x24", *transport,
                                 "-displayfd", str(write_fd)], pass_fds=[write_fd],
                                stdout=subprocess.DEVNULL, stderr=(out / "xvfb.log").open("w"))
        os.close(write_fd)
        if not select.select([read_fd], [], [], 10)[0]:
            raise RuntimeError("Xvfb did not start")
        display_number = os.read(read_fd, 32).decode().strip()
        if not display_number:
            raise RuntimeError("Xvfb exited before opening a display; see xvfb.log")
        os.environ["DISPLAY"] = ("127.0.0.1:" if args.tcp else ":") + display_number
        os.close(read_fd)
    results = {}
    try:
        for scene in args.scenes.split(","):
            for width in map(int, args.widths.split(",")):
                height = 840 if width < 1000 else 1000
                key = f"{scene}-{width}x{height}"
                results[key] = capture(out, build_info, scene, width, height)
                print(key, json.dumps(results[key]), flush=True)
        (out / "results.json").write_text(json.dumps(results, indent=2) + "\n")
        if any(r["errors"] for r in results.values()):
            raise SystemExit(1)
    finally:
        if xvfb:
            xvfb.terminate()
            xvfb.wait(timeout=5)


if __name__ == "__main__":
    main()
