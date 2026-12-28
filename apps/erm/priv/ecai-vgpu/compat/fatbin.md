# CUDA fatbinary input

A CUDA fatbinary can carry several versions of one module. ECAI tries embedded PTX first, then CUDA ELF images (cubins). Within each group it tries the highest numeric SM target first and preserves file order for ties. This CPU-oriented policy favors code the PTX translator can run. An SM number identifies an input image, without promising that all instructions for that GPU are implemented.

## Accepted layout

The guest handles the process-local registration wrapper with magic `0x466243b1`. The host parser accepts one raw little-endian version 1 frame with magic `0xba55ed50`. Its 16-byte prefix gives the full header length and byte count following the header. Each record has a 64-byte minimum prefix plus optional metadata, followed by a payload padded to an eight-byte boundary.

| Record | Behavior |
| --- | --- |
| Kind 1 | Strip trailing NULs and pass PTX text to the translator. |
| Kind 2 | Check for a little-endian CUDA ELF prefix and pass the image to the cubin translator. |
| Compression flag `0x2000` | Decode the raw LZ4 block in Python. |
| Compression flag `0x8000` | Decode a Zstandard frame using the optional system `libzstd.so.1`. |
| Unknown record kind, unsupported record version or codec | Skip that record and try an alternative. |

The frame and cumulative decoded data each have a 32 MiB limit. At most 256 records are accepted. The parser checks declared lengths before copying, including compressed lengths, output lengths and back-reference ranges. A malformed frame fails as invalid input. A well-formed container without a supported alternative reports unsupported input. Separate translator limits still apply to each selected image.

The parser reads a single frame. It does not scan a host executable, merge adjacent modules, link relocatable device code, interpret LTO IR, or handle concatenated compression layouts. It never follows pointers embedded in the bytes. Extracting a cubin does not establish that the instruction translator can execute it.

## Checks

Run from the project directory. The first command checks synthetic multi-image containers, both supported codecs, malformed lengths and fallback. It also wraps the included LLVM-generated PTX. The second command writes an uncompressed test container.

```sh
python3 tests/fatbin_test.py
python3 tests/fatbin_fixture.py tests/particles.ptx build/particles.fatbin
```

On a machine with NVIDIA's `nvcc` supporting SM 86, run the optional independent check. It compiles a small original kernel with both PTX and cubin in the same frame, once with compression disabled and once with the compiler default. It verifies both images and the kernel name without requiring a GPU. The development environment lacked `nvcc`, so this check remains unverified there.

```sh
ECAI_TEST_NVCC=1 python3 tests/fatbin_test.py
```

## Format references

- NVIDIA's [nvFatbin API](https://docs.nvidia.com/cuda/nvfatbin/) and [compiler options](https://docs.nvidia.com/cuda/cuda-compiler-driver-nvcc/) describe supported inputs, targets and compression modes.
- The historical [CUDA fatbinary header](https://github.com/Geof23/Gklee/blob/master/Gklee/include/cuda/fatbinary.h) documents the outer frame and alignment.
- The internal layout is based on published observations. See [CUDA fatbin decompression](https://github.com/n-eiling/cuda-fatbin-decompression) for earlier records, [format notes](https://github.com/aresbit/re-gpu-skill/blob/main/fatbin/FORMAT_SPECIFICATION.md) for Zstandard entries and [wrapper layout](https://stealthium.io/blog/fatbins-cuda-gpu-binary-formats-part-1) for registration. These details may change across toolkit releases.
