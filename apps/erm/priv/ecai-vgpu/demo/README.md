# Rift Foundry guest

This is an explicit CUDA port of the original Rift Foundry game. The guest executable uses the same CUDA Driver API calls whether it loads the virtual guest library or a compatible NVIDIA driver. It has no GPU vendor check or custom transport dependency.

Build from the package root. The guest requires a C compiler and SDL2 for Linux, including for the headless verification binary.

```sh
make core demo
```

Run these commands from the package root with the private driver. For a native NVIDIA run, omit the python3 run.py prefix and leave the virtual driver path unset.

```sh
python3 run.py ./build/rift-guest --verify
python3 run.py ./build/rift-guest
```

To exercise presentation without a window or speakers, use the same driver settings with the following.

```sh
python3 local.py --smoke
```

Press Enter to start. Move with WASD, turn with the mouse or arrow keys, and hold Space or the left mouse button to fire. Gather three cores and press E near the north gate. M shows the map, B switches between the device lightmap and direct CPU lighting, Esc pauses and Q exits.

## Scope

At startup the process loads the PTX from the current directory and launches one grid of 2,500 blocks of 256 threads. It uploads 34 fixed lights and downloads 640,000 packed light samples (2,560,000 bytes). The level reuses those samples for the entire session, including retries. Changing a light would require rebuilding the lightmap. Ray casting, animation, sprite drawing, shading and SDL presentation remain in the guest. A driver failure aborts startup.

Verification compares each light sample against the independent CPU formula. Two 720-tick passes then check the direct and device paths against each other at each tick. A successful run requires three cores, survival and the gate opening. The original Linux x86-64 game's reference line was

```text
RIFT_VERIFY_OK ticks=720 state=2fd18ae763b2558a framebuffer=76b4b5ec94a17eab
```

These rolling checksums are for comparisons under the same ABI and build environment. This port carries no performance claim. The earlier per-frame lighting benchmark measured a different algorithm.
