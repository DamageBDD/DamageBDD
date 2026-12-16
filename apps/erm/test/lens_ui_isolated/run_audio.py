#!/usr/bin/env python3
"""Verify actual Lens audio samples using a private PulseAudio null sink."""
import argparse
from array import array
import csv
import json
import math
import os
from pathlib import Path
import select
import socket
import subprocess
import tempfile
import time

import run as visual


def stop(process):
    if process and process.poll() is None:
        process.terminate()
        try:
            process.wait(timeout=5)
        except subprocess.TimeoutExpired:
            process.kill()
            process.wait()


def record(env, path, seconds=1):
    """Record PCM from this test's sink, not the host's default microphone."""
    cmd = ["parec", "--device=lens_test.monitor", "--format=s16le", "--rate=48000",
           "--channels=2", "--raw", "--latency-msec=20"]
    process = subprocess.Popen(cmd, env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    wanted = int(48000 * 2 * 2 * seconds)
    data = bytearray()
    deadline = time.monotonic() + seconds + 10
    try:
        while len(data) < wanted:
            left = deadline - time.monotonic()
            if left <= 0 or not select.select([process.stdout], [], [], left)[0]:
                raise AssertionError("Timed out recording the private test sink")
            chunk = os.read(process.stdout.fileno(), min(65536, wanted - len(data)))
            if not chunk:
                raise RuntimeError(process.stderr.read().decode())
            data.extend(chunk)
    finally:
        stop(process)
    path.write_bytes(data)
    samples = array("h", data)
    if os.sys.byteorder != "little":
        samples.byteswap()
    return {"samples": len(samples), "rms": math.sqrt(sum(x*x for x in samples) / len(samples)),
            "peak": max(map(abs, samples))}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--out", type=Path, required=True)
    parser.add_argument("--tcp", action="store_true", help="Isolated-container TCP transport for Xvfb and authenticated loopback PulseAudio")
    args = parser.parse_args()
    out = args.out.resolve()
    out.mkdir(parents=True, exist_ok=True)
    ebin, native, silent_media = visual.build(out)
    media = out / "generated-test-av.mp4"
    visual.run(["ffmpeg", "-hide_banner", "-loglevel", "error", "-y", "-i", silent_media,
                "-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000",
                "-map", "0:v:0", "-map", "1:a:0", "-c:v", "copy", "-c:a", "aac",
                "-t", "6", "-shortest", "-movflags", "+faststart", media])
    processes = []
    with tempfile.TemporaryDirectory(prefix="lens-audio-") as tmp, \
         (out / "runtime.log").open("w+") as log:
        private = Path(tmp)
        pulse = private / "pulse.sock"
        cookie = private / "pulse.cookie"
        cookie.write_bytes(os.urandom(256))
        cookie.chmod(0o600)
        if args.tcp:
            with socket.socket() as chooser:
                chooser.bind(("127.0.0.1", 0))
                port = chooser.getsockname()[1]
            address = f"tcp:127.0.0.1:{port}"
            protocol = f"load-module module-native-protocol-tcp listen=127.0.0.1 port={port} auth-cookie={cookie}\n"
        else:
            address = "unix:" + str(pulse)
            protocol = f"load-module module-native-protocol-unix socket={pulse} auth-cookie={cookie}\n"
        conf = private / "pulse.pa"
        conf.write_text(".fail\n" + protocol +
            "load-module module-null-sink sink_name=lens_test rate=48000 channels=2\n"
            "set-default-sink lens_test\n")
        env = {**os.environ, "PULSE_SERVER": address, "PULSE_SINK": "lens_test", "PULSE_COOKIE": str(cookie),
               "PULSE_RUNTIME_PATH": str(private / "pulse-runtime"),
               "LENS_CAPTURE_DIR": str(out), "LENS_NATIVE": str(native), "LENS_VIDEO": str(media),
               "LENS_SCENE": "populated", "LENS_WIDTH": "360", "LENS_HEIGHT": "840",
               "GTK_A11Y": "none", "GSETTINGS_BACKEND": "memory", "GSK_RENDERER": "cairo",
               "G_DEBUG": "fatal-criticals"}
        try:
            daemon = subprocess.Popen(["pulseaudio", "--daemonize=no", "--use-pid-file=no",
                "--exit-idle-time=-1", "--disable-shm=yes", "--log-target=file:" + str(out / "pulse.log"),
                "-n", "--file=" + str(conf)], env=env, stdout=log, stderr=log)
            processes.append(daemon)
            def pulse_ready():
                if daemon.poll() is not None:
                    raise RuntimeError("Private PulseAudio failed: " + (out / "pulse.log").read_text())
                return subprocess.run(["pactl", "info"], env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL).returncode == 0
            visual.wait_for(pulse_ready)
            read_fd, write_fd = os.pipe()
            transport = ["-nolisten", "unix", "-nolisten", "local", "-listen", "tcp", "-ac", "-nolock"] if args.tcp else ["-nolisten", "tcp"]
            xvfb = subprocess.Popen(["Xvfb", "-screen", "0", "900x1000x24", *transport,
                    "-displayfd", str(write_fd)], pass_fds=[write_fd], stdout=log, stderr=log)
            processes.append(xvfb)
            os.close(write_fd)
            if not select.select([read_fd], [], [], 10)[0]:
                raise RuntimeError("Private Xvfb did not start")
            display = os.read(read_fd, 32).decode().strip()
            os.close(read_fd)
            if not display:
                raise RuntimeError("Private Xvfb exited")
            env["DISPLAY"] = ("127.0.0.1:" if args.tcp else ":") + display
            for name in ["capture.request", "input.request", "volume.request", "sound-control.txt", "audio-status.json"]:
                (out / name).unlink(missing_ok=True)
            vm = subprocess.Popen(["erl", "+S", "2:2", "-noshell", "-name",
                "lens_audio_" + str(os.getpid()) + "@127.0.0.1", "-pa", str(ebin),
                "-s", "lens_fixture", "main"], cwd=out, env=env,
                stdin=subprocess.PIPE, stdout=log, stderr=log)
            processes.append(vm)
            def ready():
                if vm.poll() is not None:
                    raise RuntimeError((out / "runtime.log").read_text())
                return "LENS_READY" in (out / "runtime.log").read_text()
            visual.wait_for(ready)
            time.sleep(3)
            def click_sound():
                (out / "input.request").write_text((out / "sound-control.txt").read_text())
                visual.wait_for(lambda: not (out / "input.request").exists())
                time.sleep(.8)
            def measure(name):
                (out / (name + ".done")).unlink(missing_ok=True)
                (out / "capture.request").write_text(name)
                visual.wait_for(lambda: (out / (name + ".done")).exists())
                with (out / (name + ".tsv")).open() as f:
                    videos = [r for r in csv.DictReader(f, delimiter="\t") if r["type"] == "video"]
                (out / (name + "-sinks.json")).write_bytes(subprocess.check_output(
                    ["pactl", "--format=json", "list", "sink-inputs"], env=env))
                sound = record(env, out / (name + ".s16le"))
                sound["videos"] = [{k:r[k] for k in ["id", "media_prepared", "media_playing", "media_error",
                    "media_has_audio", "media_muted", "media_volume"]} for r in videos]
                (out / "audio-status.json").unlink(missing_ok=True)
                vm.stdin.write(b"audio_status\n")
                vm.stdin.flush()
                visual.wait_for(lambda: (out / "audio-status.json").exists())
                sound["audio_status"] = json.loads((out / "audio-status.json").read_text())
                print(name, json.dumps(sound), flush=True)
                return sound
            results = {"muted": measure("muted")}
            click_sound()
            results["unmuted"] = measure("unmuted")
            (out / "volume.request").write_text("0.4")
            visual.wait_for(lambda: not (out / "volume.request").exists())
            time.sleep(.8)
            results["lowered"] = measure("lowered")
            click_sound()
            results["lowered_muted"] = measure("lowered_muted")
            click_sound()
            results["lowered_restored"] = measure("lowered_restored")
            vm.stdin.write(b"scroll\n")
            vm.stdin.flush()
            time.sleep(2)
            results["scrolled"] = measure("scrolled")
            click_sound()
            results["remuted"] = measure("remuted")
            click_sound()
            results["unmuted_again"] = measure("unmuted_again")
            (out / "audio-results.json").write_text(json.dumps(results, indent=2) + "\n")
            for state in results.values():
                playing = [v for v in state["videos"] if v["media_playing"] == "1"]
                assert len(playing) == 1, "Expected exactly one playing native video"
                assert playing[0]["media_has_audio"] == "1", "GTK did not detect the generated audio track"
                assert playing[0]["media_error"] == "0", "GTK reported a decoder error"
                stream = state["audio_status"]["stream"]
                assert stream["has_audio"] is True and stream["playing"] is True
                assert stream["muted"] == (playing[0]["media_muted"] == "1")
                assert abs(stream["volume"] - float(playing[0]["media_volume"])) < .002
            assert results["muted"]["rms"] < 50, "Muted Lens emitted audio"
            assert results["unmuted"]["rms"] > 500, "Unmuting Lens did not emit audible PCM"
            # GTK media backends can shape their volume curve. Compare the
            # remembered level with itself instead of assuming linear gain.
            assert 50 < results["lowered"]["rms"] < results["unmuted"]["rms"] * .8
            assert results["lowered_muted"]["rms"] < 50
            assert .8 < results["lowered_restored"]["rms"] / results["lowered"]["rms"] < 1.2
            assert abs(results["lowered_restored"]["audio_status"]["stream"]["volume"] - .4) < .002
            assert results["scrolled"]["rms"] > 500, "New visible clip lost audio after scrolling"
            assert results["remuted"]["rms"] < 50, "Muting Lens did not silence PCM"
            assert results["unmuted_again"]["rms"] > 500, "Repeated unmute lost audio"
            print("Real Lens audio roundtrip passed", flush=True)
        finally:
            for process in reversed(processes):
                stop(process)


if __name__ == "__main__":
    main()
