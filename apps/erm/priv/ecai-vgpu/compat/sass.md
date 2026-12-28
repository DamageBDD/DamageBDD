# Experimental CUDA ELF and SASS lifter

The driver accepts a little-endian, 64-bit CUDA executable as a whole file, an in-memory image, or an entry in a version 1 fatbinary. Use trusted, complete images. The file interface has an explicit size. The in-memory Driver API has no length argument and requires the caller to supply readable memory through the end of the declared object. The driver never follows a wrapper pointer received from a file. Only process-local registration calls may pass a wrapper.

## Execution path

The code in `host/sass.py` reads the section table, matches each `.text.<entry>` to its `.nv.info.<entry>` record and infers natural scalar argument offsets from the parameter bank. It checks opcodes and operands from both halves of each 128-bit instruction. The decoded operations become PTX for the regular CPU compiler. The CPU service uses allocation tags for global addresses, so a SASS register pair cannot be used as a raw host pointer. Command line inspection uses the same translator as the service.

```sh
make core
python3 tests/sass_fixture.py build/example.cubin
python3 check_ptx.py --jit build/example.cubin
python3 run.py python3 tests/sass_test.py
```

## Coverage

- Architecture tags 75, 80 and 86 only. Selected straight-line scalar programs with 4-byte and 8-byte arguments, simple integer indexing, aligned pointer pairs, single-precision register arithmetic and selected global memory accesses. Includes recognised MOV, S2R, IMAD, IMAD.WIDE, ISETP, predicated EXIT, LDG, STG, FADD, FMUL, FFMA, descriptor setup and terminal padding forms. Each opcode has restrictions on modifiers, addressing and source forms.
- The implementation does not schedule a real warp. It omits scheduling metadata. It accepts a known stack prologue only when its result is unused. Conditional exit handles the common tail guard. Ordinary conditional control flow, loops, calls, stack use, relocation, textures, tensor instructions, atomics in machine code and warp intrinsics remain unsupported.
- A module can fail because of an unsupported entry it never calls. Unknown architecture and instruction forms report 801. Malformed ELF metadata reports 200. ELF information records and instruction formats can differ between releases. Check correctness against an independent reference for every new workload.
- This research prototype does not implement all encodings for any NVIDIA architecture. A device compute capability query returns unsupported. The CUDA binaries and source in the tests are fixtures for the CPU decoder only.

## What was tested

`tests/sass_fixture.py` generates small synthetic ELF images for the three supported tags. The tests vary the symbol, load an image as raw bytes, a file and a wrapped fatbinary, change an FP operation and verify results and guards. The GL test combines the SM 86 fixture with the runtime and a real Mesa OpenGL buffer. Synthetic ELF files are not suitable for an NVIDIA driver.

One independent check used the 16 SM 75 machine instructions in the [published cuobjdump example](https://www.javaadvent.com/2026/12/cuda-wuda-shuda-gpu-kernels-the-hard-way-with-project-panama-part-1.html). The test packed the words in little-endian order and generated local metadata for the documented three pointers and length. It verified 1,007 sums and 17 untouched guards. The listing is not bundled. To repeat with your own copy of those lines, save just the instruction rows and second words from offsets 0000 through 00f0, then run

```sh
python3 run.py python3 tests/cuobjdump_add.py /path/to/add.sass
```

This exercises compiler-emitted machine words with synthetic container metadata. A complete vendor-generated cubin and a real commercial title remain unverified. If a compatible toolkit is installed, the optional NVCC test below checks a real compiler output, including the ELF metadata. Toolchain versions can select unsupported instructions. Any resulting diagnostic is a compatibility result.

```sh
./tests/nvcc-sm75.sh
```

## References

- [NVIDIA CUDA Binary Utilities](https://docs.nvidia.com/cuda/cuda-binary-utilities/) explains disassembly tools and the instruction families.
- [CUDA metadata analysis](https://blog.vivekpanyam.com/parsing-an-undocumented-file-format) and [Turing assembler metadata notes](https://github.com/daadaada/turingas/blob/master/turingas/cubin.py) describe the observed format. The [Ampere specimen](https://kernels.rudrite.com/specimen) illustrates global memory descriptors.
