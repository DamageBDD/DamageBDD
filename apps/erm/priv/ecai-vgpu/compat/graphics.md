# OpenGL buffer interoperability

The private CUDA Driver and Runtime libraries can exchange vertex, index and other desktop OpenGL buffer objects with the PTX service. Mesa llvmpipe handles rasterization on the CPU. The service runs the translated compute kernel. Each map uses a separate allocation in that service, so the data crosses the connection.

## Reproduce the headless test

Use a Linux machine with the core build tools, Mesa software rasterizer, desktop GL and EGL. On Debian or Ubuntu the additional runtime packages are `libgl1`, `libegl1`, `libegl-mesa0` and `libgl1-mesa-dri`. From the project root run

```sh
make -j4 core build/gl-test
bash test.sh --gl-only
```

The test selects the Mesa EGL vendor manifest for the GL subprocess and requests surfaceless llvmpipe. On Arch the mesa package supplies `/usr/share/glvnd/egl_vendor.d/50_mesa.json`. The test logs the manifest, EGL vendor, OpenGL vendor and renderer before checking the renderer. The same check runs during `make test`. These settings are local to the test. Vulkan and Steam use their own device selection.

The test requires a surfaceless EGL desktop OpenGL compatibility context and checks for llvmpipe by name. It needs no X server or NVIDIA hardware. It creates a real vertex buffer and maps it via `cudaGraphicsGLRegisterBuffer` and `cudaGraphicsMapResources`. A six-thread PTX kernel reads and doubles the six coordinates through the mapped device pointer. Unmapping sends the result to OpenGL.

The test reads back all six floats, draws the triangle to a 64 × 64 EGL pbuffer and compares all 4,096 RGB pixels against the expected triangle. It expects 1,152 white pixels and 2,944 black pixels. A second draw resets the vertices and runs a synthetic SM 86 SASS-only fatbinary registered with the CUDA Runtime. The kernel adds the mapped vertex buffer to itself, and all pixels are checked again. A further pass maps two buffers on one runtime stream, copies between their device pointers and checks the destination in OpenGL. The test also checks the original buffer binding, invalid resource transitions, stale stream handles, unsupported image registration, duplicate resources, and the legacy read-only and write-discard paths.

## Contract for applications

- Make the same desktop GL context current on the CUDA owner thread during registration, mapping, pointer lookup, unmapping and unregistration. The bridge recognizes current EGL and GLX contexts. The automated test covers EGL.
- Use a nonempty, mutable GL buffer with storage allocated before registration. Keep the object and its size stable until unregistration. The maximum size follows the service's total 128 MiB memory budget across active allocations. Each mapped buffer consumes its full size plus temporary staging space in the client.
- Keep GL access outside the mapped interval. The bridge finishes outstanding GL work before mapping and finishes CUDA work before transferring results back. Use the returned CUDA pointer only while mapped. Obtain a fresh pointer after each map. Never free or dereference it on the CPU.
- Flag 0 copies in both directions. Read-only (1) copies GL data in and omits writeback. Write-discard (2) skips the initial copy, so the kernel must completely overwrite the buffer. Set flags only while unmapped. A read-only flag relies on the application respecting the access promise.
- Keep GL error state clear. The bridge checks and consumes GL errors during transfers. A failed batch map releases any allocations added by the batch. A failed batch unmap may have updated earlier GL buffers. Check every status and stop drawing on failure.

The Runtime exposes `cudaGLGetDevices`, `cudaGLSetGLDevice`, the graphics buffer registration, resource mapping, mapped pointer, flags, unmapping and unregistration calls, plus the legacy `cudaGL*BufferObject*` path. The Driver uses the corresponding `cuGraphics*` and `cuGL*` calls with the 64-bit `_v2` mapped-pointer ABI. The device query reports one virtual compute device. Runtime stream handles are validated, and operations including legacy async wrappers complete synchronously.

Texture and renderbuffer registration return unsupported. GL images, OpenGL ES, Vulkan, Direct3D, shared contexts, persistent mappings, immutable storage and zero-copy transfers are outside this implementation. This test checks one complete GL buffer workflow. A game must also use supported CUDA entry points and compatible PTX.
