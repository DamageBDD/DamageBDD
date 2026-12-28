# ECAI virtual compute for Linux

## ERM Games

Run `python3 install-user.py` from this source directory for a staged build and local tests. Start ERM Games, scan and choose **Launch with ECAI** for a single session. The ERM Steam hook uses `erm-ecai-launch --print-option 782330` from the **installed** directory. The separate standalone command below always opts in. Choose just one Steam launch option. See the [Games guide](../../doc/erm_games.md) in the source tree.

Workbench stores scripts as ordinary source files. The installer sets executable permissions only inside the private release. Run the direct script examples below from that release with `cd "${XDG_DATA_HOME:-$HOME/.local/share}/erm/games/ecai"`. For a source-only check in a disposable checkout, use `make test`. Run `sh ./compare.sh` for benchmarks from that checkout.

## Standalone DOOM Eternal experiment

Start with [the Steam and Proton guide](compat/doom-eternal.md) for the named game. The independent experiment requests Mesa lavapipe for CPU Vulkan rendering. It runs two device probes and presents a test cube before the original Steam command can proceed. There is no CUDA-to-Vulkan bridge. This environment had no Vulkan driver, Steam or game installation, so there is no verified launch or gameplay result. The script needs no build, no game modification and no ECAI environment variables.

```sh
./doom-eternal.sh --check && ./doom-eternal.sh --print-options
```

## CUDA clients

The Linux x86-64 private driver and runtime handle a subset of CUDA compute on the CPU. ECAI Locate indexes entry names, generated C++ and OpenMP execute the work, and compatible OpenGL clients can exchange buffers with the service. The existing Rift Foundry guest executable passed without modification. It already uses the CUDA Driver API. This result only applies to the tested workloads.

| Component | Details |
| --- | --- |
| [Fatbinary](compat/fatbin.md) | Version 1 frames, PTX and ELF cubins, bounded compression handling, candidate selection |
| [SASS](compat/sass.md) | Experimental binary decoding of selected SM 75, 80 and 86 forms into PTX |
| [Runtime](compat/runtime.md) | Dynamic Linux ABI subsets for 10.2, 11.0 and 12, constructor registration, modern and legacy launches, copies, logical streams and events |
| [Graphics](compat/graphics.md) | Desktop OpenGL buffer transfers via the Runtime and Driver APIs, including a full headless Mesa test |

## Build and benchmark on a GeForce RTX 3090

Use 64-bit x86 Linux with glibc, GNU Make, GCC and G++ with OpenMP, Python 3.10 or newer, an executable temporary filesystem and SDL2 (`libSDL2-2.0.so.0`). The full tests also use Mesa llvmpipe, EGL and desktop OpenGL. The host calls `/usr/bin/python3` and `/usr/bin/g++` at module load time. Use the normal NVIDIA driver and `nvidia-smi` for the paired run. The included clients require no CUDA toolkit or CUDA headers.

From the extracted project directory, check the source files, build, then run the tests. The rejection tests intentionally print diagnostics for malformed images, unsupported instructions and invalid labels.

```bash
sha256sum --quiet -c SHA256SUMS
make -j"$(nproc)"
make test
nvidia-smi --query-gpu=index,name,uuid --format=csv
./compare.sh --device 0 --warmup 3 --iterations 30 --verify-game
```

Replace 0 with your 3090's listed index or full GPU UUID. Results are written to the printed `results/ptx-*` directory. A new directory is created for each run. The harness starts with the physical GPU and then runs the same executable on the private CPU device. A wrong model, mismatched output, changed inputs, changed code or failed replay stops the comparison. The `--verify-game` option runs the same game binary on both drivers and compares the final state and framebuffer outside the timed trials.

The table gives host elapsed median and p95 milliseconds for dispatch through completion and for the full upload, dispatch and readback. **CPU/GPU above 1 means the 3090 was faster.** First launch, module loading and warmups are separate. A local PTY has different costs to a real VM. The current game computes its lightmap once at startup. These results measure three compute workloads and cannot be converted to game FPS. See [the benchmark notes](bench/README.md) for the exact timing boundaries and evidence format.

To control CPU parallelism on a 32-core Threadripper, repeat with a fixed thread count. This is a suggested experiment. The best setting depends on scheduling and system load.

```bash
OMP_NUM_THREADS=32 OMP_PLACES=cores OMP_PROC_BIND=spread OMP_WAIT_POLICY=PASSIVE \
  ./compare.sh --device 0 --warmup 3 --iterations 30 --verify-game
```

If no GPU is present, run the virtual side on its own.

```bash
OMP_NUM_THREADS=4 ./compare.sh --cpu-only --warmup 3 --iterations 30 --verify-game
```

For a machine without SDL2, use `make -j4 core bench` and omit `--verify-game`. On a machine with a non-executable /tmp, set TMPDIR to a private directory on an executable filesystem.

## Run a client unchanged

```bash
python3 run.py ./build/rift-guest --verify
python3 run.py ./build/rift-guest
python3 check_ptx.py --jit lighting.ptx tests/particles.ptx bench/*.ptx
```

For another compatible executable, change to its normal working directory and use the full path to this kit's `run.py` followed by the executable and its usual arguments. For example, from a directory with a program called `game` run

```bash
python3 "$HOME/Downloads/ecai-vgpu/run.py" ./game
```

The launcher runs a private host on a raw pseudo-terminal and prepends this project's driver directory only to the child process's library search path. It preserves the program's working directory. No root access, system driver replacement or system daemon is required. The launcher assumes ordinary dynamic library resolution. A program using a bundled driver, an absolute driver path or a separate loader may bypass it. Run only trusted applications and PTX. The JIT compiles and loads native code in the host process. This is a development environment, with no security isolation for hostile guests.

For a standalone PTX, fatbin or cubin, run `python3 check_ptx.py --jit file.cubin` to inspect entry names and parameter widths and compile the module. This test launches no threads from that PTX and cannot establish whether a whole game will work. Omit `--jit` for parsing and code generation alone.

## What happens at runtime

1. The guest sends a module to the host. The loader selects an image from a fatbinary if necessary. The SASS lifter turns recognised CUDA ELF instructions into PTX. The translator reads every entry, declaration, register, label and instruction. Unsupported module constructs stop loading. There is no list of known kernel names or accepted checksums.
2. The host generates C++ from the parsed operations and numeric operands, invokes G++ in a fresh temporary directory, then loads the resulting native module. The last four distinct compiled modules are cached by full source equality within the context. A source edit triggers fresh translation. The host discards the temporary files after loading.
3. ECAI Locate postings index module entry names. The host verifies the full name of each candidate. The resulting signature drives normal parameter arrays and naturally aligned packed argument buffers. ECAI's role here is lookup. Generated code and OpenMP execute the arithmetic on the CPU.
4. Device pointers are opaque allocation tags with byte offsets. The host keeps data between launches. A worker schedules blocks, each with its own shared memory. A barrier suspends the block's lanes and resumes them after the block arrives. The implementation is synchronous and enforces allocation, instruction, branch, barrier and time limits. Only independent, race-free kernels with supported synchronization should be used.

## Compatibility limits

| Area | Implemented here |
| --- | --- |
| Driver | One owning thread, one active context with flags 0, default stream, selected device and parameter queries, module management, allocation, copies, memset, launch and synchronization. Run `nm -D --defined-only build/guest/libcuda.so.1` for exact symbols. |
| Input | PTX, supported ELF cubins and fatbinary images via file, LoadData or LoadDataEx with zero JIT options. LoadFatBinary accepts a frame or process-local registration wrapper. The parser recognises version headers 3.x through 9.x with an sm target. Header recognition does not imply complete ISA coverage. |
| Data and execution | 1, 2, 4 or 8 byte scalar arguments. Integer and bit operations, selected FP32/FP64 arithmetic and conversions, FMA, predicates, labels, branches, index registers and 1D to 3D grids. See host/lower.py for exact forms and modifiers. |
| Memory and synchronization | Checked scalar and selected v2/v4 loads and stores, global, static and dynamic shared, local and parameter storage, integer atomics, unconditional bar.sync 0. |
| Resource limits | 128 MiB resident, 256 live allocations, 64 live modules, 32 MiB per input image, 2 MiB expanded PTX per module, 64 MiB total active input, 256 entries per module, 512 resolved functions, 256 arguments, 1,024 threads per block, 48 KiB shared per block, 4 KiB local per lane, 2^27 lanes per launch. Up to 64 OpenMP workers. A 30-second launch budget is checked cooperatively. |
| Errors | Examples include 218 malformed PTX, 801 unsupported feature, 700 invalid memory access and 702 exhausted execution budget. A failed launch can leave partial results. Discard that run. A missing API export can stop the application at load time. |

Device linking, textured memory, warp collectives, true concurrent streams, managed memory, GL image registration, Vulkan resource sharing and Direct3D interoperability are unsupported. It does not emulate an NVIDIA GPU's hardware identity or complete floating-point and memory model. A multi-entry module containing unsupported code can fail as a whole. A game relying on any of those features needs further compatibility work. The optional virtual display is separate from this compute service.

## Verification evidence

- The SASS tests construct ELF metadata and encoded instructions. A separate test used 16 published instruction words in a locally built ELF container. See [decoder notes](compat/sass.md) for limits and provenance. The runtime tests are independently compiled ABI clients, without an installed CUDA toolkit.
- The CPU OpenGL test compares 4,096 pixels twice, first from a PTX launch, then via a synthetic SASS-only fatbinary, runtime registration and launch. It does not exercise Vulkan or DOOM Eternal.

- `tests/particles.ptx` was emitted by LLVM 19 from `tests/particles.ll`. To regenerate the fixture on a development machine with the NVPTX target, run `python3 tests/emit_particles.py`. Standard tests use the included file.
- The system includes an optional VM path. Only its PTY transport was exercised here.

## Boot a virtual video device

The following path is provided for testing. QEMU, an actual Linux virtual video device and NVIDIA hardware were unavailable in the build environment. No OS disk is included.

Use an existing, powered-off, trusted x86-64 Linux lab image in QCOW2 format that boots with BIOS and virtio disks. The guest needs a graphical desktop, SDL2, the virtio GPU, virtio console and virtio block drivers and a suitable glibc. The host needs QEMU with GTK display support, virtio-vga and the `pty,path=` chardev option. KVM is used when accessible. Otherwise the launcher requests TCG. It creates a disposable disk overlay, disables the VM's network and adds a read-only disk containing a tar archive of the test kit. Changes inside the VM disappear on shutdown.

```bash
make vm-kit
./vm.sh /absolute/path/to/linux-lab.qcow2
```

The launcher starts the compute service on the PTY allocated for this VM. It does not attach to your desktop's terminal. In the guest, use the read-only raw archive on the labelled virtual disk. Only read the exact device created by the launcher.

```bash
kit=$(mktemp -d)
cd "$kit"
sudo cat /dev/disk/by-id/virtio-ECAIKIT | tar -xf -
ls -l /dev/virtio-ports/org.ecai.compute.0
./guest.sh --client
./guest.sh --verify
./guest.sh --play
```

If the guest account lacks access to the channel, the guest administrator can grant the current user access just to this device in the temporary VM. Run inside the guest only.

```bash
sudo setfacl -m "u:$(id -un):rw" /dev/virtio-ports/org.ecai.compute.0
```

If host-built binaries require a newer glibc, rebuild the kit in the guest with `make clean && make`. The scripts print the DRM driver links they find. Confirm a `virtio_gpu` device and check that the game appears on that desktop. For the VM path, use `./guest.sh`. The local launcher always creates its own PTY.

To run a different compatible executable inside that VM from its own working directory, use `"$kit/guest.sh" --run ./game`. The guest launcher uses the virtual serial port. The host still needs the source tree and compiler.

## References

- [QEMU virtio GPU](https://www.qemu.org/docs/master/system/devices/virtio/virtio-gpu.html)
- [QEMU invocation and character devices](https://www.qemu.org/docs/master/system/invocation.html)
- [Linux guest virtio channel naming](https://libvirt.org/formatdomain.html#channel)
- [CUDA module API](https://docs.nvidia.com/cuda/cuda-driver-api/cuda_driver_api/group__CUDA__MODULE.html)
- [CUDA launch API](https://docs.nvidia.com/cuda/cuda-driver-api/cuda_driver_api/group__CUDA__EXEC.html)
- [NVIDIA PTX ISA](https://docs.nvidia.com/cuda/parallel-thread-execution/)
- [CUDA performance timing](https://docs.nvidia.com/cuda/cuda-c-best-practices-guide/index.html#timing)
