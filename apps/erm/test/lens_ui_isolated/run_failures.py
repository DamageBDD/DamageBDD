#!/usr/bin/env python3
"""Exercise corrupt-clip removal through the real Lens UI and GTK decoder."""
import argparse
import csv
import json
import os
from pathlib import Path
import select
import subprocess
import time

import run as visual


def post_id(n):
    return f"{n:064x}"


def stop(process):
    if process and process.poll() is None:
        process.terminate()
        try:
            process.wait(timeout=5)
        except subprocess.TimeoutExpired:
            process.kill()
            process.wait()


def scene(out, build_info, broken, name):
    ebin, native, good = build_info
    folder = out / name
    folder.mkdir(exist_ok=True)
    for pending in ["capture.request", "input.request", "ui-snapshot.json"]:
        (folder / pending).unlink(missing_ok=True)
    env = {**os.environ, "LENS_CAPTURE_DIR": str(folder), "LENS_NATIVE": str(native),
           "LENS_VIDEO": str(good), "LENS_BROKEN_VIDEO": str(broken), "LENS_SCENE": name,
           "LENS_WIDTH": "360", "LENS_HEIGHT": "840", "GTK_A11Y": "none",
           "GSETTINGS_BACKEND": "memory", "GSK_RENDERER": "cairo", "G_DEBUG": "fatal-criticals",
           "LENS_AUTOPLAY": "false" if name == "bad_prefix_paused" else "true",
           "LENS_MUTED": "false" if name == "bad_prefix_paused" else "true"}
    with (folder / "runtime.log").open("w+") as log:
        vm = subprocess.Popen(["erl", "+S", "2:2", "-noshell", "-name",
            "lens_failures_" + str(os.getpid()) + "@127.0.0.1", "-pa", str(ebin),
            "-s", "lens_fixture", "main"], cwd=folder, env=env,
            stdin=subprocess.PIPE, stdout=log, stderr=log)
        try:
            def alive():
                if vm.poll() is not None:
                    raise RuntimeError((folder / "runtime.log").read_text())

            def ready():
                alive()
                return "LENS_READY" in (folder / "runtime.log").read_text()

            visual.wait_for(ready)

            def command(value):
                alive()
                vm.stdin.write((value + "\n").encode())
                vm.stdin.flush()

            def snapshot():
                path = folder / "ui-snapshot.json"
                path.unlink(missing_ok=True)
                command("snapshot")
                visual.wait_for(lambda: path.exists())
                return json.loads(path.read_text())

            def settled(predicate, seconds=25):
                deadline = time.monotonic() + seconds
                last = None
                while time.monotonic() < deadline:
                    last = snapshot()
                    if predicate(last):
                        return last
                    time.sleep(.15)
                raise AssertionError(f"{name}: did not settle: {last}")

            def click(button):
                (folder / "input.request").write_text((folder / f"{button}-control.txt").read_text())
                visual.wait_for(lambda: not (folder / "input.request").exists())
                time.sleep(.15)

            def capture(stem, expected_playing):
                (folder / (stem + ".done")).unlink(missing_ok=True)
                (folder / "capture.request").write_text(stem)
                visual.wait_for(lambda: (folder / (stem + ".done")).exists())
                layout = visual.inspect(folder / (stem + ".tsv"), 360, 840, name, expected_playing)
                assert not layout["errors"], (name, layout)
                with (folder / (stem + ".tsv")).open() as stream:
                    videos = [r for r in csv.DictReader(stream, delimiter="\t") if r["type"] == "video"]
                playing = [v for v in videos if v["media_playing"] == "1"]
                assert len(playing) == expected_playing, (name, videos)
                assert all(v["media_error"] == "0" for v in videos), (name, videos)
                assert all(v["media_prepared"] == "1" for v in playing), (name, playing)
                state = snapshot()
                active = next((w["native_id"] for w in state["widgets"]
                               if w["id"] == state["active"]), None)
                assert all(int(v["id"]) == active for v in playing), (name, state, playing)
                for video in videos:
                    if video["media_prepared"] == "1":
                        assert (video["media_muted"] == "1") == state["muted"], (name, state, video)
                        if not state["muted"]:
                            assert float(video["media_volume"]) > 0, (name, video)
                return {"playing": len(playing), "native_ids": [int(v["id"]) for v in playing],
                        "videos": len(videos)}

            if name in ("bad_prefix", "bad_prefix_paused"):
                state = settled(lambda s: s["skipped"] == 2 and s["rows"] == [post_id(3), post_id(4)]
                    and s["active"] == post_id(3) and any(w["id"] == post_id(3) and w["ready"] for w in s["widgets"]))
                assert state["photos"] == [post_id(3), post_id(4)], state
                paused = name == "bad_prefix_paused"
                assert state["paused"] == paused and state["muted"] != paused, state
                playback = capture("recovered", 0 if paused else 1)
                assert not state["blocked"], state
                return {"state": state, "native": playback}
            if name == "all_bad":
                state = settled(lambda s: s["rows"] == [] and s["skipped"] == 3)
                assert state["photos"] == [] and state["video_order"] == [], state
                assert state["active"] is None, state
                before = state["skipped"]
                time.sleep(2.5)
                assert snapshot()["skipped"] == before, "All-bad feed entered a retry loop"
                return {"state": state, "native": capture("empty", 0)}

            # The second clip's media response is held until the user has
            # paused and unmuted. Releasing corrupt bytes then exercises a
            # native preloader error without altering those preferences.
            settled(lambda s: s["active"] == post_id(1) and any(w["id"] == post_id(1) and w["ready"] for w in s["widgets"]))
            capture("initial", 1)
            click("play")
            click("sound")
            settled(lambda s: s["paused"] and not s["muted"])
            command("release_failure")
            state = settled(lambda s: s["skipped"] == 1 and s["rows"] == [post_id(1), post_id(3)])
            assert state["active"] == post_id(1) and state["paused"] and not state["muted"], state
            capture("preload-removed", 0)
            command("refresh")
            state = settled(lambda s: s["rows"] == [post_id(1), post_id(3)] and s["active"] == post_id(1))
            assert state["paused"] and not state["muted"] and state["skipped"] == 1, state
            click("play")
            settled(lambda s: not s["paused"])
            capture("resumed", 1)
            command("scroll")
            state = settled(lambda s: s["active"] == post_id(3) and any(w["id"] == post_id(3) and w["ready"] for w in s["widgets"]))
            assert not state["paused"] and not state["muted"], state
            return {"state": state, "native": capture("scrolled", 1),
                    "preferences_preserved": True, "refresh_quarantine": True}
        finally:
            if vm.poll() is None:
                vm.stdin.write(b"quit\n")
                vm.stdin.flush()
                try:
                    vm.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    stop(vm)
            vm.stdin.close()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--out", type=Path, required=True)
    parser.add_argument("--scenes", default="bad_prefix,bad_prefix_paused,preload_error,all_bad")
    parser.add_argument("--tcp", action="store_true", help="Isolated-container TCP Xvfb transport")
    args = parser.parse_args()
    scenes = args.scenes.split(",")
    valid_scenes = {"bad_prefix", "bad_prefix_paused", "preload_error", "all_bad"}
    if any(name not in valid_scenes for name in scenes):
        parser.error("Unknown scene; choose from " + ", ".join(sorted(valid_scenes)))
    out = args.out.resolve()
    out.mkdir(parents=True, exist_ok=True)
    build_info = visual.build(out)
    broken = out / "corrupt-video.mp4"
    broken.write_bytes(b"This is not an MP4 container or a decodable video.\n")
    read_fd, write_fd = os.pipe()
    transport = ["-nolisten", "unix", "-nolisten", "local", "-listen", "tcp", "-ac", "-nolock"] if args.tcp else ["-nolisten", "tcp"]
    with (out / "xvfb.log").open("w") as log:
        xvfb = subprocess.Popen(["Xvfb", "-screen", "0", "900x1000x24", *transport,
            "-displayfd", str(write_fd)], pass_fds=[write_fd], stdout=log, stderr=log)
        os.close(write_fd)
        try:
            if not select.select([read_fd], [], [], 10)[0]:
                raise RuntimeError("Xvfb did not start")
            display = os.read(read_fd, 32).decode().strip()
            if not display:
                raise RuntimeError("Xvfb exited before starting a display")
            os.environ["DISPLAY"] = ("127.0.0.1:" if args.tcp else ":") + display
            results = {}
            for name in scenes:
                results[name] = scene(out, build_info, broken, name)
                print(name, json.dumps(results[name]), flush=True)
            (out / "failure-results.json").write_text(json.dumps(results, indent=2) + "\n")
        finally:
            os.close(read_fd)
            stop(xvfb)


if __name__ == "__main__":
    main()
