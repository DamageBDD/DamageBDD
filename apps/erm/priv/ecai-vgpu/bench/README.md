# ECAI PTX and GeForce RTX 3090 benchmark

Run from the project root on 64-bit Linux. Install the core build dependencies listed in the main README. The NVIDIA run needs a working driver with a system-visible `libcuda.so.1`. The benchmark dynamically loads the CUDA Driver API and requires no CUDA headers or `nvcc`.

```sh
make -j4 core
make -C bench
nvidia-smi -L
./compare.sh --device 0 --warmup 3 --iterations 30
```

Replace 0 with the RTX 3090 index shown by `nvidia-smi -L`. A full `GPU-…` UUID also works. When available, `nvidia-smi` resolves the index to a UUID. Otherwise a numerical index means CUDA ordinal in PCI bus order. The runner sets `CUDA_VISIBLE_DEVICES` to the selected device for NVIDIA and hides GPUs for the virtual run. It clears `LD_PRELOAD`, `LD_LIBRARY_PATH` and `ECAI_PORT` before launching each backend. The NVIDIA process runs first. It requires exactly one visible device, checks the CUDA-reported model and records the driver API version and GPU UUID. A UUID selection must match. Any failure ends the run without a comparison.

To check the virtual backend on its own, run the same two build commands above, then run

```sh
./compare.sh --cpu-only --warmup 1 --iterations 3
```

## Workloads

Both processes use the same `build/ptx-bench` executable, PTX files and deterministic input bytes. Each kernel loads once and runs in the default stream.

| Kernel | Work per launch | Grid | Block |
| --- | --- | --- | --- |
| `rift_light` | 800 × 800 light samples, 34 emitters from the game fixture | 2500 × 1 | 256 × 1 |
| `saxpy` | 262,147 single-precision fused multiply-adds | 1025 × 1 | 256 × 1 |
| `luma2d` | 641 × 359 RGB pixels converted to integer luma | 41 × 23 | 16 × 16 |

The host computes independent scalar answers once per kernel, including `fmaf` for SAXPY. Before every launch it fills both output buffers with the bitwise complement of the expected answer. After every readback it checks every byte, including the first launch and warmups. A mismatch reports the trial, element and differing bit patterns. Input and reference FNV-1a fingerprints, launch dimensions and transfer sizes must also agree across processes.

## Interpreting the numbers

The benchmark uses host `CLOCK_MONOTONIC_RAW`. It records input upload, launch and output download as adjacent stages, each ending with `cuCtxSynchronize`. **Launch + sync** includes dispatch, execution, waiting and any virtual transport overhead in that stage. **Round trip** covers all three stages with pageable host buffers, including virtual transport or NVIDIA copies. Both exclude driver setup, PTX loading, allocations, output prefilling, scalar reference work, validation and logging.

The table reports milliseconds, median and nearest-rank p95 over measured iterations. Each kernel first executes one separately recorded launch, then the requested warmups. Those trials are excluded from percentiles. Module load, function lookup and first launch are recorded separately because drivers may compile lazily or use an existing cache. Caches are left intact. For repeatable measurements keep CPU affinity, power settings, background load and driver versions consistent. Repeat the entire command to assess run-to-run variability.

**CPU/GPU** divides the ECAI median elapsed time by the RTX 3090 median for the same workload and timing scope. Values above one mean the RTX 3090 finished faster. These measurements describe three compute kernels on a local virtual connection and the selected NVIDIA device. They do not measure game FPS, graphics API compatibility or performance over a VM connection.

## Evidence

Each invocation prints a new directory under `results/ptx-*`. Keep its contents together.

- `manifest.json` records settings, device selection, system information, and SHA-256 digests of the client, PTX and backend. The runner checks these files before and after both processes.
- `native.jsonl` and `virtual.jsonl` preserve device details, per-module timings, and per-trial timings in nanoseconds. The matching `.log` files capture stderr.
- `summary.json` contains validation status, median and p95 by stage, and comparison ratios for paired runs. `summary.txt` contains the printed table.
- `FAILED.txt` records a failed run. Discard any partial samples from it. A CPU-only run produces virtual evidence only and no ratios.

Review the GPU UUID, device information and local paths before sharing evidence publicly.

## Optional replay

Build the demo with `make demo`, then add `--verify-game` to either command. The runner also starts the same Rift Foundry executable on each enabled driver. It checks the reported device, the game's independent lighting check and the 720-tick replay. A paired run must return identical state and framebuffer digests. It saves the replay logs and records the game binary digest. The replay runs outside the timed trials.
