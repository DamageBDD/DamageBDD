#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Collect matched, correctness-checked CUDA Driver API measurements."""
import argparse
import csv
import datetime as dt
import hashlib
import json
import math
import os
import platform
import re
import shutil
import statistics
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
BINARY = "build/ptx-bench"
MODULES = {"rift_light": "lighting.ptx", "saxpy": "bench/saxpy.ptx", "luma2d": "bench/luma.ptx"}
GRID = {"rift_light": [2500, 1, 1], "saxpy": [1025, 1, 1], "luma2d": [41, 23, 1]}
TIMES = ("h2d_ns", "launch_sync_ns", "d2h_ns", "roundtrip_ns")
METADATA = ("elements", "grid", "block", "h2d_bytes", "d2h_bytes", "input_fnv64", "reference_fnv64")


def files(verify_game):
    paths = [BINARY, *MODULES.values(), "build/guest/libcuda.so.1", "build/ecai-host",
             "host/lower.py", "host/module_image.py", "host/fatbin.py", "host/sass.py", "host/runtime.hpp", "run.py", "local.py", "bench/compare.py"]
    if verify_game:
        paths.append("build/rift-guest")
    return {path: hashlib.sha256(Path(path).read_bytes()).hexdigest() for path in paths}


def write_json(path, data):
    path.write_text(json.dumps(data, indent=2, allow_nan=False) + "\n")


def gpu_inventory():
    if not shutil.which("nvidia-smi"):
        return []
    fields = ["index", "uuid", "name", "pci.bus_id", "driver_version"]
    cmd = ["nvidia-smi", "--query-gpu=" + ",".join(fields), "--format=csv,noheader,nounits"]
    try:
        r = subprocess.run(cmd, capture_output=True, text=True, check=True, timeout=15)
    except (OSError, subprocess.SubprocessError):
        return []
    return [dict(zip(fields, row)) for row in csv.reader(r.stdout.splitlines(), skipinitialspace=True)
            if len(row) == len(fields)]


def stats(values):
    return {"median_ns": statistics.median(values),
            "p95_ns": sorted(values)[math.ceil(.95 * len(values)) - 1]}


def ms(pair):
    return f"{pair['median_ns']/1e6:.4f}/{pair['p95_ns']/1e6:.4f}"


def parse(rows, args, native):
    if not rows or rows[0]["type"] != "device":
        raise ValueError("Missing driver identity")
    device = rows[0]
    if native:
        if device["name"] not in ("NVIDIA GeForce RTX 3090", "GeForce RTX 3090"):
            raise ValueError("Requested comparison requires an RTX 3090")
        if device["driver_api_version"] <= 0 or not device["uuid"].startswith("GPU-"):
            raise ValueError("Incomplete NVIDIA driver metadata")
        if Path(device["driver_library"]).samefile("build/guest/libcuda.so.1"):
            raise ValueError("Native run loaded the virtual driver")
    else:
        if not device["name"].startswith("ECAI") or not Path(device["driver_library"]).samefile("build/guest/libcuda.so.1"):
            raise ValueError("Unexpected virtual driver")
    raw = rows[1:]
    step = args.iterations + args.warmup + 2
    if len(raw) != len(MODULES) * step:
        raise ValueError("Incomplete trial output")
    result = {}
    for n, kernel in enumerate(MODULES):
        m, *trials = raw[n*step:(n+1)*step]
        if (m["type"] != "module" or m["kernel"] != kernel or m["grid"] != GRID[kernel]
                or min(m["elements"], m["load_ns"], m["lookup_ns"]) <= 0):
            raise ValueError(f"Missing or inconsistent module data for {kernel}")
        for i, sample in enumerate(trials, -args.warmup-1):
            phase = "first" if i == -args.warmup-1 else ("warmup" if i < 0 else "sample")
            if (sample["type"] != "trial" or sample["trial"] != i or sample["phase"] != phase
                    or sample["kernel"] != kernel or sample["checked_words"] != m["elements"]
                    or sample["output_fnv64"] != m["reference_fnv64"]
                    or any(sample[t] <= 0 for t in TIMES)
                    or sum(sample[t] for t in TIMES[:3]) != sample["roundtrip_ns"]):
                raise ValueError(f"Invalid {kernel} trial {i}")
        result[kernel] = {
            "module": m, "first": trials[0], "sample_count": args.iterations,
            "measurements": {t[:-3]: stats([s[t] for s in trials if s["phase"] == "sample"]) for t in TIMES},
        }
    return {"device": device, "kernels": result}


def verify_game(dest, env, native):
    tag = "native" if native else "virtual"
    cmd = ["./build/rift-guest", "--verify"]
    if not native:
        cmd = [sys.executable, "run.py", *cmd]
    game = subprocess.run(cmd, env=env, capture_output=True, timeout=180, text=True)
    (dest/(tag+"-game.log")).write_text(game.stderr + game.stdout)
    device = re.search(r"^Guest compute device 0 = (.+)$", game.stderr, re.M)
    expected = ({"NVIDIA GeForce RTX 3090", "GeForce RTX 3090"} if native
                else {"ECAI virtual compute / PTX CPU"})
    replay = re.fullmatch(r"RIFT_VERIFY_OK ticks=720 state=[0-9a-f]{16} framebuffer=[0-9a-f]{16}",
                          game.stdout.strip())
    if game.returncode or not replay or not device or device[1] not in expected:
        raise ValueError(f"{tag} game verification failed. See {tag}-game.log")
    return replay[0]


def collect(dest, args, native, manifest):
    tag = "native" if native else "virtual"
    env = dict(os.environ)
    for key in ("LD_LIBRARY_PATH", "LD_PRELOAD", "ECAI_PORT"):
        env.pop(key, None)
    cmd = ["./"+BINARY, tag, str(args.warmup), str(args.iterations)]
    if native:
        env["CUDA_DEVICE_ORDER"] = "PCI_BUS_ID"
        env["CUDA_VISIBLE_DEVICES"] = manifest["selector"]
    else:
        env["CUDA_VISIBLE_DEVICES"] = ""
        cmd = [sys.executable, "run.py", *cmd]
    print(f"Running {tag} backend", flush=True)
    log, raw = dest/(tag+".log"), dest/(tag+".jsonl")
    if files(args.verify_game) != manifest["sha256"]:
        raise ValueError("Build or module changed before measurement")
    with raw.open("wb") as out, log.open("wb") as err:
        rc = subprocess.run(cmd, env=env, stdout=out, stderr=err).returncode
    if rc:
        print(log.read_text(errors="replace")[-2000:], file=sys.stderr)
        raise ValueError(f"{tag} backend failed (exit {rc}). See {log}")
    if files(args.verify_game) != manifest["sha256"]:
        raise ValueError("Build or module changed during measurement")
    report = parse([json.loads(line) for line in raw.read_text().splitlines()], args, native)
    if native and manifest["selector"].startswith("GPU-"):
        if report["device"]["uuid"].lower() != manifest["selector"].lower():
            raise ValueError("GPU UUID does not match selection")
    if args.verify_game:
        report["game_replay"] = verify_game(dest, env, native)
        if files(args.verify_game) != manifest["sha256"]:
            raise ValueError("Build or module changed during game replay")
    return report


def measure(args, dest):
    inventory = [] if args.cpu_only else gpu_inventory()
    device = args.device
    if not args.cpu_only and inventory:
        match = [r for r in inventory if r["index"] == device or r["uuid"].lower() == device.lower()]
        if len(match) != 1:
            raise ValueError("No matching device in nvidia-smi. Run nvidia-smi -L and select the 3090.")
        device = match[0]["uuid"]
    model = next((s.split(":", 1)[1].strip() for s in Path("/proc/cpuinfo").read_text().splitlines()
                  if s.startswith("model name") and ":" in s), platform.processor())
    settings = ("OMP_NUM_THREADS", "OMP_PROC_BIND", "OMP_PLACES", "OMP_WAIT_POLICY", "OMP_THREAD_LIMIT",
                "OMP_DYNAMIC", "GOMP_CPU_AFFINITY", "CUDA_CACHE_DISABLE",
                "CUDA_MODULE_LOADING", "CUDA_LAUNCH_BLOCKING", "CUDA_FORCE_PTX_JIT", "CUDA_DISABLE_PTX_JIT")
    manifest = {
        "schema": 1, "created_utc": dt.datetime.now(dt.timezone.utc).isoformat(),
        "platform": platform.platform(), "cpu": model, "cpu_affinity": sorted(os.sched_getaffinity(0)),
        "settings": {k: os.environ[k] for k in settings if k in os.environ},
        "python": platform.python_version(),
        "jit_compiler": subprocess.check_output(["/usr/bin/g++", "-dumpfullversion"], text=True).strip(),
        "clock": "CLOCK_MONOTONIC_RAW", "units": "ns", "warmup": args.warmup,
        "iterations": args.iterations, "cpu_only": args.cpu_only, "verify_game": args.verify_game,
        "requested_device": None if args.cpu_only else args.device,
        "selector": None if args.cpu_only else device,
        "nvidia_smi": [r for r in inventory if r["uuid"] == device],
        "sha256": files(args.verify_game),
    }
    write_json(dest/"manifest.json", manifest)
    summary = {}
    if not args.cpu_only:
        summary["native"] = collect(dest, args, True, manifest)
    summary["virtual"] = collect(dest, args, False, manifest)
    heading = f"{'kernel':<12} {'metric':<12} {'ECAI CPU':>17}"
    if not args.cpu_only:
        heading += f" {'RTX 3090':>17}    CPU/GPU median"
    report = ["Host elapsed milliseconds, median / p95", heading]
    ratios = {}
    for kernel in MODULES:
        v = summary["virtual"]["kernels"][kernel]
        if not args.cpu_only:
            n = summary["native"]["kernels"][kernel]
            if any(n["module"][k] != v["module"][k] for k in METADATA):
                raise ValueError("Inputs or reference fingerprints differ for " + kernel)
        ratios[kernel] = {}
        for key in ("launch_sync", "roundtrip"):
            vstats = v["measurements"][key]
            line = f"{kernel:<12} {key:<12} {ms(vstats):>17}"
            if not args.cpu_only:
                nstats = n["measurements"][key]
                ratio = vstats["median_ns"]/nstats["median_ns"]
                ratios[kernel][key] = ratio
                line += f" {ms(nstats):>17} {ratio:17.3f}"
            report.append(line)
    if args.cpu_only:
        report.append("CPU-only run. No NVIDIA comparison.")
    else:
        report.append("CPU/GPU above 1 means RTX 3090 was faster.")
        summary["cpu_over_gpu_median"] = ratios
    if args.verify_game:
        line = summary["virtual"]["game_replay"]
        if not args.cpu_only and line != summary["native"]["game_replay"]:
            raise ValueError("Game replay differs between devices")
        report.append(("Virtual replay  " if args.cpu_only else "Matching replays  ")+line)
    summary["all_outputs_checked"] = True
    write_json(dest/"summary.json", summary)
    text = "\n".join(report) + "\n"
    (dest/"summary.txt").write_text(text)
    print(text, end="")


def main():
    os.chdir(ROOT)
    ap = argparse.ArgumentParser(prog="./compare.sh", description=__doc__)
    ap.add_argument("--verify-game", action="store_true", help="also verify the untimed 720-tick game replay")
    ap.add_argument("--device", default="0", help="nvidia-smi index or full GPU UUID, default 0")
    ap.add_argument("--cpu-only", action="store_true", help="validate and time only the virtual backend")
    ap.add_argument("--warmup", type=int, default=3, help="warmup count after first launch (default 3)")
    ap.add_argument("--iterations", type=int, default=30, help="measured launches per kernel (default 30)")
    args = ap.parse_args()
    if not (0 <= args.warmup <= 1000 and 1 <= args.iterations <= 10000):
        ap.error("Warmup must be 0–1000 and iterations 1–10000")
    if not re.fullmatch(r"(?:[0-9]+|GPU-[0-9a-fA-F]{8}(?:-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12})",args.device):
        ap.error("--device requires one nonnegative index or full GPU UUID")
    Path("results").mkdir(exist_ok=True)
    dest = Path(tempfile.mkdtemp(prefix="ptx-", dir="results")).resolve()
    print("Evidence directory", dest, flush=True)
    try:
        measure(args, dest)
    except (OSError, KeyError, TypeError, ValueError, subprocess.SubprocessError) as exc:
        (dest/"FAILED.txt").write_text(str(exc)+"\n")
        print(f"Benchmark incomplete. {exc}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
