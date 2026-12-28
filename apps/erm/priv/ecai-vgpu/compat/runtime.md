# Dynamic CUDA Runtime compatibility

The private Linux x86-64 library implements a shared subset of the `libcudart.so.10.2`, `libcudart.so.11.0` and `libcudart.so.12` ABIs. Run these commands in the project root.

```sh
make core
python3 tests/runtime.py
python3 run.py -- /absolute/path/to/your-client
```

The launcher prepends the private library directory for that child process. It leaves the system CUDA installation alone. The program must load this runtime dynamically, use supported functions and supply a compatible image. An executable with a statically linked CUDA runtime bypasses this library. Applications that use a different ABI, private loader paths, missing symbols or mandatory hardware checks can fail before the first launch. This layer supplies compute calls only. It does not present a PCI display device or implement a graphics API.

Inspect a candidate binary and the available dynamic symbols locally.

```sh
readelf -d /absolute/path/to/your-client | grep NEEDED
readelf -Ws /absolute/path/to/your-client | grep -E 'UND.*(__cuda|cuda[A-Z])'
nm -D --defined-only build/guest/libcudart.so.12 | sort -k3
```

## Registration and launch

- Compiler-style constructors call `__cudaRegisterFatBinary`, `__cudaRegisterFunction` and `__cudaRegisterFatBinaryEnd`. The runtime associates each host stub address with its exact device entry name. The wrapper must have magic `0x466243b1`, version 1 or 2, and a pointer to a complete linked image. Keep the image readable until `__cudaUnregisterFatBinary`. Separate device linking and registered globals are unsupported. A call to `__cudaRegisterVar` marks that module unsupported.
- The first launch or parameter query loads the image via the private driver. All its image, translation, memory and execution limits apply. A reset invalidates streams, events, allocations and cached code. Constructor registrations remain available for lazy reload.
- `cudaLaunchKernel`, `cudaLaunchKernelExC` with zero extra attributes, `__cudaPushCallConfiguration` and `__cudaPopCallConfiguration` support modern stubs. Legacy `cudaConfigureCall`, `cudaSetupArgument` and `cudaLaunch` preserve byte offsets and validate coverage of each scalar parameter. Stack depth is 16. The runtime allows 64 registered images, 512 host stubs and 256 scalar parameters per launch. `cudaFuncGetParamCount` and `cudaFuncGetParamInfo` query the resolved signature.

## Execution and memory

- One calling thread owns device 0 and the current driver context. The runtime reuses that context or creates one with default flags. `cudaDeviceReset` destroys it. Choose a dedicated process if mixing runtime and direct driver calls.
- Use `cudaGetDeviceCount`, `cudaSetDevice`, `cudaGetDevice`, `cudaDeviceGetAttribute` and default device flags. Both versions of `cudaGetDeviceProperties` return 801. No NVIDIA compute capability is advertised. `cudaRuntimeGetVersion` reports 10020, 11000 or 12000 according to the selected library and `cudaDriverGetVersion` reports 0 because there is no NVIDIA driver behind this runtime.
- `cudaMalloc`, `cudaFree`, `cudaMemGetInfo`, `cudaMemcpy` and `cudaMemset` use resident driver storage. Use explicit host-to-host, host-to-device, device-to-host or device-to-device directions. The caller supplies valid host pointers and ranges. Opaque device addresses cannot be dereferenced by the CPU client. Automatic copy direction, unified memory, pinned host allocations and peer access are unsupported.
- `cudaMallocPitch` aligns rows to 128 bytes. `cudaMemcpy2D` and `cudaMemset2D` use byte widths and pitches with a maximum of 65,535 rows and 128 MiB per spanned range. A strided transfer may issue a separate call per row.
- Up to 128 logical streams support creation with optional nonblocking flags, queries, synchronization, event waits and destruction. All operations, including the Async copy and fill variants, complete synchronously on a single ordered queue. No work overlaps. The standard, legacy and per-thread default stream handles share that queue.
- Up to 256 events support creation with blocking or disable-timing flags, recording, query, synchronization, elapsed time and destruction. Timestamps use the client monotonic clock. They include intervening translation, transport and host work. Use separate end-to-end measurements for comparisons against an RTX card.
- The last error is thread-local. `cudaPeekAtLastError` reads it and `cudaGetLastError` clears it. `cudaGetErrorName` and `cudaGetErrorString` describe supported errors. Unregistered kernels return 98 and invalidated stream and event handles return 400.

## What the test demonstrates

`tests/runtime.py` compiles an independent C executable once per runtime SONAME against the private library, with a synthetic fatbinary containing `tests/generic.ptx`. Its constructor registers a host stub using the compiler-style wrapper. It checks modern and legacy launches against exact expected values, a guard word, pitched transfers, event handling, error state, reset, reload and unregister. No CUDA toolkit, NVCC build, commercial game or NVIDIA hardware is involved in this test.
