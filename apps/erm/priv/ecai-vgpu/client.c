// SPDX-License-Identifier: Apache-2.0
// Linux x86-64 CUDA Driver API client. No backend-specific symbols or paths.
#include <dlfcn.h>
#include <inttypes.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

typedef int CUdevice;
typedef uint64_t CUdeviceptr;
typedef struct CUctx_st *CUcontext;
typedef struct CUmod_st *CUmodule;
typedef struct CUfunc_st *CUfunction;
typedef struct CUstream_st *CUstream;

#define CUDA_SYMBOLS(X) \
    X(cuInit, unsigned) \
    X(cuDeviceGetCount, int *) \
    X(cuDeviceGet, CUdevice *, int) \
    X(cuDeviceGetName, char *, int, CUdevice) \
    X(cuCtxCreate_v2, CUcontext *, unsigned, CUdevice) \
    X(cuCtxDestroy_v2, CUcontext) \
    X(cuModuleLoadData, CUmodule *, const void *) \
    X(cuModuleGetFunction, CUfunction *, CUmodule, const char *) \
    X(cuMemAlloc_v2, CUdeviceptr *, size_t) \
    X(cuMemcpyHtoD_v2, CUdeviceptr, const void *, size_t) \
    X(cuLaunchKernel, CUfunction, unsigned, unsigned, unsigned, unsigned, \
      unsigned, unsigned, unsigned, CUstream, void **, void **) \
    X(cuCtxSynchronize, void) \
    X(cuMemcpyDtoH_v2, void *, CUdeviceptr, size_t) \
    X(cuMemFree_v2, CUdeviceptr) \
    X(cuModuleUnload, CUmodule)

#define DECLARE(name, ...) static int (*name)(__VA_ARGS__);
CUDA_SYMBOLS(DECLARE)
#undef DECLARE

static int bind_driver(void *driver) {
#define RESOLVE(name, ...) do { \
    name = dlsym(driver, #name); \
    if (!name) {fprintf(stderr, "Missing CUDA entry point %s\n", #name); return 1;} \
} while (0);
    CUDA_SYMBOLS(RESOLVE)
#undef RESOLVE
    return 0;
}

// Frozen 34-emitter fixture from Rift Foundry's 25 by 25 level (32 units/cell).
typedef struct { int32_t x, y, radius, blue; } Light;
_Static_assert(sizeof(Light) == 16, "PTX light stride");
static Light lights[] = {
    {112, 560, 128, 1}, {688, 560, 128, 1}, {400, 144, 128, 1},
    {304,  48,  96, 0}, {336,  48,  96, 0}, {464,  48,  96, 0},
    {496,  48,  96, 0}, {304,  80,  96, 0}, {336,  80,  96, 0},
    {464,  80,  96, 0}, {496,  80,  96, 0}, {240, 272,  96, 0},
    {560, 272,  96, 0}, {240, 304,  96, 0}, {560, 304,  96, 0},
    {144, 336,  96, 0}, {400, 336,  96, 0}, {656, 336,  96, 0},
    {144, 368,  96, 0}, {656, 368,  96, 0}, {208, 496,  96, 0},
    {240, 496,  96, 0}, {560, 496,  96, 0}, {592, 496,  96, 0},
    {304, 624,  96, 0}, {496, 624,  96, 0}, {400,  16, 160, 1},
    { 80, 176,  96, 0}, {720, 176,  96, 0}, {304, 528,  96, 0},
    {496, 528,  96, 0}, {400, 672,  64, 1}, {112, 704,  96, 0},
    {688, 704,  96, 0}
};

enum { COUNT = sizeof lights / sizeof lights[0], PIXELS = 800 * 800, BLOCK = 256 };
static uint32_t pixels[PIXELS];

static uint32_t reference(int x, int y) {
    uint32_t red = 0, blue = 0;
    for (int j = 0; j < COUNT; ++j) {
        const Light *l = &lights[j];
        int dx = x - l->x, dy = y - l->y, r2 = l->radius * l->radius;
        int remaining = r2 - dx*dx - dy*dy;
        if (remaining > 0) {
            uint32_t glow = (126 * remaining) / r2;
            if (l->blue) blue += glow;
            else red += glow;
        }
    }
    return ((red < 190 ? red : 190) << 8) | (blue < 180 ? blue : 180);
}

static int verify(const char *label, uint32_t width, uint32_t height) {
    uint32_t n = width * height, errors = 0;
    uint64_t hash = UINT64_C(14695981039346656037);
    for (uint32_t i = 0; i < PIXELS; i++) {
        uint32_t v = pixels[i];
        uint32_t expect = i < n ? reference(i % width, i / width) : UINT32_MAX;
        if (v != expect && errors++ == 0)
            fprintf(stderr, "%s: index %u, expected %08x, got %08x\n", label, i, expect, v);
        if (i < n) {
            for (int b = 0; b < 4; b++) {
                hash ^= (v >> (8*b)) & 255;
                hash *= UINT64_C(1099511628211);
            }
        }
    }
    printf("{\"case\":\"%s\",\"width\":%u,\"height\":%u,\"lights\":%u,"
           "\"pixels\":%u,\"guard_words\":%u,\"mismatches\":%u,"
           "\"fnv1a64_le\":\"%016" PRIx64 "\"}\n",
           label, width, height, (unsigned)COUNT, n, PIXELS-n, errors, hash);
    return errors != 0 || fflush(stdout) != 0 || ferror(stdout);
}

static char *read_ptx(const char *path) {
    FILE *f = fopen(path, "rb");
    if (!f) {perror(path); return NULL;}
    enum { LIMIT = 1024 * 1024 };
    char *ptx = malloc(LIMIT + 1);
    if (!ptx) {perror("malloc"); fclose(f); return NULL;}
    size_t n = fread(ptx, 1, LIMIT + 1, f);
    if (ferror(f) || !n || n > LIMIT || memchr(ptx, 0, n)) {
        fprintf(stderr, "Expected nonempty PTX text of at most 1 MiB\n");
        free(ptx);
        ptx = NULL;
    } else ptx[n] = 0;
    fclose(f);
    return ptx;
}

static int failed(int result, const char *operation) {
    if (result) fprintf(stderr, "%s failed with CUDA status %d\n", operation, result);
    return result != 0;
}
#define CHECK(call) do { if (failed((call), #call)) goto cleanup; } while (0)

int main(int argc, char **argv) {
    if (argc != 2) {fprintf(stderr, "Usage: %s lighting.ptx\n", argv[0]); return 2;}
    char *ptx = read_ptx(argv[1]);
    if (!ptx) return 1;
    void *driver = dlopen("libcuda.so.1", RTLD_NOW | RTLD_LOCAL);
    if (!driver) {fprintf(stderr, "%s\n", dlerror()); free(ptx); return 1;}

    int rc = 1, devices = 0;
    CUdevice dev;
    CUcontext ctx = NULL;
    CUmodule mod = NULL;
    CUfunction kernel;
    CUdeviceptr output = 0, emitters = 0;
    char name[256] = {0};
    if (bind_driver(driver)) goto cleanup;
    CHECK(cuInit(0));
    CHECK(cuDeviceGetCount(&devices));
    if (devices < 1) {fprintf(stderr, "No CUDA device found\n"); goto cleanup;}
    CHECK(cuDeviceGet(&dev, 0));
    CHECK(cuDeviceGetName(name, sizeof name, dev));
    fprintf(stderr, "CUDA device 0: %.255s\n", name);
    CHECK(cuCtxCreate_v2(&ctx, 0, dev));
    CHECK(cuModuleLoadData(&mod, ptx));
    CHECK(cuModuleGetFunction(&kernel, mod, "rift_light"));
    CHECK(cuMemAlloc_v2(&output, sizeof pixels));
    CHECK(cuMemAlloc_v2(&emitters, sizeof lights));
    CHECK(cuMemcpyHtoD_v2(emitters, lights, sizeof lights));

    static const char *const labels[] = {"base", "repeat", "moved", "tail"};
    for (unsigned j = 0; j < 4; ++j) {
        uint32_t width = j == 3 ? 797 : 800, height = j == 3 ? 799 : 800;
        uint32_t count = COUNT;
        if (j == 2) {
            // Change one emitter without changing its device address.
            lights[0].x += 160;
            CHECK(cuMemcpyHtoD_v2(emitters, lights, sizeof lights));
        }
        // Poison device storage each run. Also check the tail of the last grid.
        memset(pixels, 0xff, sizeof pixels);
        CHECK(cuMemcpyHtoD_v2(output, pixels, sizeof pixels));
        memset(pixels, 0xee, sizeof pixels);
        void *args[] = {&output, &emitters, &count, &width, &height};
        unsigned blocks = (width * height + BLOCK - 1) / BLOCK;
        CHECK(cuLaunchKernel(kernel, blocks, 1, 1, BLOCK, 1, 1, 0, NULL, args, NULL));
        CHECK(cuCtxSynchronize());
        CHECK(cuMemcpyDtoH_v2(pixels, output, sizeof pixels));
        if (verify(labels[j], width, height)) goto cleanup;
    }
    rc = 0;
cleanup:
    if (emitters) rc |= failed(cuMemFree_v2(emitters), "cuMemFree_v2(lights)");
    if (output) rc |= failed(cuMemFree_v2(output), "cuMemFree_v2(output)");
    if (mod) rc |= failed(cuModuleUnload(mod), "cuModuleUnload");
    if (ctx) rc |= failed(cuCtxDestroy_v2(ctx), "cuCtxDestroy_v2");
    dlclose(driver);
    free(ptx);
    return rc;
}
