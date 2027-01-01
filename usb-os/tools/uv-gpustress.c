/*
 * Undervolty USB — Native Multi-Engine Linux GPU Stress & Deterministic Checksum Engine
 *
 * Zero build-time GPU SDK dependencies (uses dlopen for libcuda.so.1 & libvulkan.so.1).
 * Implements full parity with Windows Undervolty GPU Undervolt Finder stress operations:
 *   1. CUDA PTX Compute (libcuda.so.1): FP32 FMA + INT32 ALU + sm_80+ Hardware Tensor Cores
 *      (mma.sync.aligned.m16n8k16.row.col.f32.f16.f16.f32) with 64-bit FNV-1a verification.
 *   2. GDDR7 / VRAM Bandwidth-Knee & Bitflip Engine (libcuda.so.1): 384 MB working set
 *      (2 x 192 MB > RTX 5080 64 MB L2), >=180 ms warmup, 5 x 19.3 GB CUDA hardware-event
 *      timed bursts (75th percentile), and full-buffer 64-bit FNV-1a checksum.
 *   3. Vulkan 1.2 Headless Offscreen 3D Rasterizer / Fragment Shader (libvulkan.so.1):
 *      1536x1536 R8G8B8A8_UNORM offscreen render target + 224-iter transcendental sin/cos
 *      fractal fragment shader (exact Linux equivalent of Windows D3D11 PSMain, zero X11).
 *   4. Vulkan 1.2 Hardware RT Core BVH Traversal (libvulkan.so.1, VK_KHR_ray_query +
 *      VK_KHR_acceleration_structure): 4-layer 8,192-triangle BLAS+TLAS, 524,288 rays/dispatch
 *      with deterministic 64-bit FNV-1a hit checksum.
 *   5. Vulkan Compute Fallback (AMD amdgpu / Mesa RADV / non-CUDA): SPIR-V FMA+INT32 & VRAM
 *      bandwidth + checksum shaders so all 5 phases operate even without libcuda.so.1.
 *   6. Out-of-process JSON-line worker (--worker) with --parent-pid watch, --stop-flag,
 *      context release op (before NVML Phase 4 locks), and --simulate / --selftest modes.
 *
 * Build: gcc -O2 -Wall -Wextra -Werror -std=gnu11 -o uv-gpustress uv-gpustress.c -lpthread -lm -ldl
 */

#define _GNU_SOURCE
#include <dlfcn.h>
#include <errno.h>
#include <inttypes.h>
#include <math.h>
#include <pthread.h>
#include <signal.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

#include "uv_gpu_shaders.h"

/* ============================================================================
 * Timing & Small Utilities
 * ============================================================================ */

static double monotonic_sec(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (double)ts.tv_sec + (double)ts.tv_nsec * 1e-9;
}

static uint64_t monotonic_ms(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000ULL + (uint64_t)(ts.tv_nsec / 1000000L);
}

static void sleep_ms(int ms) {
    if (ms <= 0) return;
    struct timespec req;
    req.tv_sec = ms / 1000;
    req.tv_nsec = (long)(ms % 1000) * 1000000L;
    while (nanosleep(&req, &req) == -1 && errno == EINTR) {
    }
}

static uint64_t fnv1a_64_u32(const uint32_t *words, size_t count) {
    uint64_t h = 0xCBF29CE484222325ULL;
    for (size_t i = 0; i < count; i++) {
        h ^= (uint64_t)words[i];
        h *= 0x100000001B3ULL;
    }
    return h;
}

static int cmp_double_asc(const void *a, const void *b) {
    double da = *(const double *)a;
    double db = *(const double *)b;
    return (da < db) ? -1 : ((da > db) ? 1 : 0);
}

static void json_escape(const char *src, char *dst, size_t dst_sz) {
    if (!dst || dst_sz == 0) return;
    if (!src) {
        dst[0] = '\0';
        return;
    }
    size_t o = 0;
    for (size_t i = 0; src[i] && o + 2 < dst_sz; i++) {
        unsigned char c = (unsigned char)src[i];
        if (c == '"' || c == '\\') {
            if (o + 2 >= dst_sz) break;
            dst[o++] = '\\';
            dst[o++] = (char)c;
        } else if (c == '\n' || c == '\r' || c == '\t') {
            dst[o++] = ' ';
        } else if (c >= 0x20) {
            dst[o++] = (char)c;
        }
    }
    dst[o] = '\0';
}

static bool parse_hex_u64(const char *s, uint64_t *out) {
    if (!s || !s[0] || !out) return false;
    while (*s == ' ' || *s == '\t') s++;
    if (s[0] == '0' && (s[1] == 'x' || s[1] == 'X')) s += 2;
    if (!*s) return false;
    char *end = NULL;
    errno = 0;
    unsigned long long v = strtoull(s, &end, 16);
    if (errno != 0 || end == s) return false;
    *out = (uint64_t)v;
    return true;
}

/* Minimal safe JSON field extractors for flat worker RPC requests */
static bool json_find_key(const char *json, const char *key, const char **val_out) {
    if (!json || !key || !val_out) return false;
    char pat[96];
    int n = snprintf(pat, sizeof(pat), "\"%s\"", key);
    if (n <= 0 || (size_t)n >= sizeof(pat)) return false;
    const char *p = strstr(json, pat);
    if (!p) return false;
    p += n;
    while (*p == ' ' || *p == '\t' || *p == '\r' || *p == '\n') p++;
    if (*p != ':') return false;
    p++;
    while (*p == ' ' || *p == '\t' || *p == '\r' || *p == '\n') p++;
    *val_out = p;
    return true;
}

static bool json_get_str(const char *json, const char *key, char *out, size_t out_sz) {
    const char *p = NULL;
    if (!out || out_sz == 0) return false;
    out[0] = '\0';
    if (!json_find_key(json, key, &p) || *p != '"') return false;
    p++;
    size_t i = 0;
    while (*p && *p != '"' && i + 1 < out_sz) {
        if (*p == '\\' && p[1]) {
            p++;
        }
        out[i++] = *p++;
    }
    out[i] = '\0';
    return true;
}

static int json_get_int(const char *json, const char *key, int fallback) {
    const char *p = NULL;
    if (!json_find_key(json, key, &p)) return fallback;
    char *end = NULL;
    long v = strtol(p, &end, 10);
    return (end != p) ? (int)v : fallback;
}

static double json_get_double(const char *json, const char *key, double fallback) {
    const char *p = NULL;
    if (!json_find_key(json, key, &p)) return fallback;
    char *end = NULL;
    double v = strtod(p, &end);
    return (end != p) ? v : fallback;
}

static bool json_get_bool(const char *json, const char *key, bool fallback) {
    const char *p = NULL;
    if (!json_find_key(json, key, &p)) return fallback;
    if (strncmp(p, "true", 4) == 0) return true;
    if (strncmp(p, "false", 5) == 0) return false;
    return fallback;
}

/* ============================================================================
 * Embedded CUDA PTX Kernels (Exact Parity with Windows GpuStressEngine.cs)
 * ============================================================================ */

#define UV_PTX_VRAM_KERNELS \
"\n" \
".visible .entry uv_vram_init(.param .u64 dstPtr, .param .u32 countWords, .param .u32 seed) {\n" \
"  .reg .u32 %r<10>;\n" \
"  .reg .u64 %rd<4>;\n" \
"  .reg .pred %p0;\n" \
"  ld.param.u64 %rd0, [dstPtr];\n" \
"  ld.param.u32 %r0, [countWords];\n" \
"  ld.param.u32 %r1, [seed];\n" \
"  mov.u32 %r2, %ctaid.x;\n" \
"  mov.u32 %r3, %ntid.x;\n" \
"  mov.u32 %r4, %tid.x;\n" \
"  mad.lo.u32 %r5, %r2, %r3, %r4;\n" \
"  mov.u32 %r6, %nctaid.x;\n" \
"  mul.lo.u32 %r6, %r6, %r3;\n" \
"INIT_LOOP:\n" \
"  setp.ge.u32 %p0, %r5, %r0;\n" \
"  @%p0 bra INIT_DONE;\n" \
"  xor.b32 %r7, %r5, %r1;\n" \
"  mul.lo.u32 %r7, %r7, 2654435761;\n" \
"  xor.b32 %r7, %r7, 0xA5A55A5A;\n" \
"  mul.wide.u32 %rd1, %r5, 4;\n" \
"  add.u64 %rd2, %rd0, %rd1;\n" \
"  st.global.u32 [%rd2], %r7;\n" \
"  add.u32 %r5, %r5, %r6;\n" \
"  bra INIT_LOOP;\n" \
"INIT_DONE:\n" \
"  ret;\n" \
"}\n" \
"\n" \
".visible .entry uv_vram_stream(.param .u64 srcPtr, .param .u64 dstPtr, .param .u32 countWords, .param .u32 xorMask) {\n" \
"  .reg .u32 %r<14>;\n" \
"  .reg .u64 %rd<6>;\n" \
"  .reg .pred %p0;\n" \
"  ld.param.u64 %rd0, [srcPtr];\n" \
"  ld.param.u64 %rd1, [dstPtr];\n" \
"  ld.param.u32 %r0, [countWords];\n" \
"  ld.param.u32 %r1, [xorMask];\n" \
"  shr.u32 %r0, %r0, 2;\n" \
"  mov.u32 %r2, %ctaid.x;\n" \
"  mov.u32 %r3, %ntid.x;\n" \
"  mov.u32 %r4, %tid.x;\n" \
"  mad.lo.u32 %r5, %r2, %r3, %r4;\n" \
"  mov.u32 %r6, %nctaid.x;\n" \
"  mul.lo.u32 %r6, %r6, %r3;\n" \
"STR_LOOP:\n" \
"  setp.ge.u32 %p0, %r5, %r0;\n" \
"  @%p0 bra STR_DONE;\n" \
"  mul.wide.u32 %rd2, %r5, 16;\n" \
"  add.u64 %rd3, %rd0, %rd2;\n" \
"  add.u64 %rd4, %rd1, %rd2;\n" \
"  ld.global.v4.u32 {%r7, %r8, %r9, %r10}, [%rd3];\n" \
"  xor.b32 %r7, %r7, %r1;\n" \
"  xor.b32 %r8, %r8, %r1;\n" \
"  xor.b32 %r9, %r9, %r1;\n" \
"  xor.b32 %r10, %r10, %r1;\n" \
"  st.global.v4.u32 [%rd4], {%r7, %r8, %r9, %r10};\n" \
"  add.u32 %r5, %r5, %r6;\n" \
"  bra STR_LOOP;\n" \
"STR_DONE:\n" \
"  ret;\n" \
"}\n" \
"\n" \
".visible .entry uv_vram_checksum(.param .u64 srcPtr, .param .u64 outHashPtr, .param .u32 countWords) {\n" \
"  .reg .u32 %r<10>;\n" \
"  .reg .u64 %rd<5>;\n" \
"  .reg .pred %p0;\n" \
"  ld.param.u64 %rd0, [srcPtr];\n" \
"  ld.param.u64 %rd1, [outHashPtr];\n" \
"  ld.param.u32 %r0, [countWords];\n" \
"  mov.u32 %r2, %ctaid.x;\n" \
"  mov.u32 %r3, %ntid.x;\n" \
"  mov.u32 %r4, %tid.x;\n" \
"  mad.lo.u32 %r5, %r2, %r3, %r4;\n" \
"  mov.u32 %r8, %r5;\n" \
"  mov.u32 %r6, %nctaid.x;\n" \
"  mul.lo.u32 %r6, %r6, %r3;\n" \
"  mov.u32 %r9, 2166136261;\n" \
"CHK_LOOP:\n" \
"  setp.ge.u32 %p0, %r5, %r0;\n" \
"  @%p0 bra CHK_DONE;\n" \
"  mul.wide.u32 %rd2, %r5, 4;\n" \
"  add.u64 %rd3, %rd0, %rd2;\n" \
"  ld.global.u32 %r7, [%rd3];\n" \
"  xor.b32 %r9, %r9, %r7;\n" \
"  mul.lo.u32 %r9, %r9, 16777619;\n" \
"  add.u32 %r5, %r5, %r6;\n" \
"  bra CHK_LOOP;\n" \
"CHK_DONE:\n" \
"  mul.wide.u32 %rd2, %r8, 4;\n" \
"  add.u64 %rd3, %rd1, %rd2;\n" \
"  st.global.u32 [%rd3], %r9;\n" \
"  ret;\n" \
"}\n"

static const char *const PTX_SOURCE_SM75 =
    ".version 7.0\n"
    ".target sm_75\n"
    ".address_size 64\n"
    "\n"
    ".visible .entry uv_fma_check(.param .u64 outPtr, .param .u32 iters, .param .u32 seed) {\n"
    "  .shared .u32 sdata[256];\n"
    "  .reg .u32 %r<18>;\n"
    "  .reg .u64 %rd<5>;\n"
    "  .reg .f32 %f<20>;\n"
    "  .reg .pred %p0;\n"
    "  ld.param.u64 %rd0, [outPtr];\n"
    "  ld.param.u32 %r0, [iters];\n"
    "  ld.param.u32 %r1, [seed];\n"
    "  mov.u32 %r2, %ctaid.x;\n"
    "  mov.u32 %r3, %ntid.x;\n"
    "  mov.u32 %r4, %tid.x;\n"
    "  mad.lo.u32 %r5, %r2, %r3, %r4;\n"
    "  add.u32 %r6, %r5, %r1;\n"
    "  and.b32 %r13, %r6, 1023; cvt.rn.f32.u32 %f0, %r13; fma.rn.f32 %f0, %f0, 0f3B400000, 0fBFC00000;\n"
    "  add.u32 %r6, %r6, 131; and.b32 %r13, %r6, 1023; cvt.rn.f32.u32 %f1, %r13; fma.rn.f32 %f1, %f1, 0f3B400000, 0fBFC00000;\n"
    "  add.u32 %r6, %r6, 131; and.b32 %r13, %r6, 1023; cvt.rn.f32.u32 %f2, %r13; fma.rn.f32 %f2, %f2, 0f3B400000, 0fBFC00000;\n"
    "  add.u32 %r6, %r6, 131; and.b32 %r13, %r6, 1023; cvt.rn.f32.u32 %f3, %r13; fma.rn.f32 %f3, %f3, 0f3B400000, 0fBFC00000;\n"
    "  add.u32 %r6, %r6, 131; and.b32 %r13, %r6, 1023; cvt.rn.f32.u32 %f4, %r13; fma.rn.f32 %f4, %f4, 0f3B400000, 0fBFC00000;\n"
    "  add.u32 %r6, %r6, 131; and.b32 %r13, %r6, 1023; cvt.rn.f32.u32 %f5, %r13; fma.rn.f32 %f5, %f5, 0f3B400000, 0fBFC00000;\n"
    "  add.u32 %r6, %r6, 131; and.b32 %r13, %r6, 1023; cvt.rn.f32.u32 %f6, %r13; fma.rn.f32 %f6, %f6, 0f3B400000, 0fBFC00000;\n"
    "  add.u32 %r6, %r6, 131; and.b32 %r13, %r6, 1023; cvt.rn.f32.u32 %f7, %r13; fma.rn.f32 %f7, %f7, 0f3B400000, 0fBFC00000;\n"
    "  mov.f32 %f16, 0f3CF5C28F;\n"
    "  mov.f32 %f17, 0f3FEE147B;\n"
    "  mul.lo.u32 %r6, %r5, 2654435761;\n"
    "  xor.b32 %r8, %r6, %r1;\n"
    "  add.u32 %r13, %r1, 2654435769; xor.b32 %r9, %r6, %r13;\n"
    "  add.u32 %r13, %r13, 2654435769; xor.b32 %r10, %r6, %r13;\n"
    "  add.u32 %r13, %r13, 2654435769; xor.b32 %r11, %r6, %r13;\n"
    "  mov.u32 %r7, 0;\n"
    "FMA_LOOP:\n"
    "  setp.ge.u32 %p0, %r7, %r0;\n"
    "  @%p0 bra FMA_DONE;\n"
    "  fma.rn.f32 %f8,  %f16, %f1, %f17;\n"
    "  fma.rn.f32 %f9,  %f16, %f2, %f17;\n"
    "  fma.rn.f32 %f10, %f16, %f3, %f17;\n"
    "  fma.rn.f32 %f11, %f16, %f4, %f17;\n"
    "  fma.rn.f32 %f12, %f16, %f5, %f17;\n"
    "  fma.rn.f32 %f13, %f16, %f6, %f17;\n"
    "  fma.rn.f32 %f14, %f16, %f7, %f17;\n"
    "  fma.rn.f32 %f15, %f16, %f0, %f17;\n"
    "  neg.f32 %f18, %f0; fma.rn.f32 %f0, %f18, %f0, %f8;\n"
    "  neg.f32 %f18, %f1; fma.rn.f32 %f1, %f18, %f1, %f9;\n"
    "  neg.f32 %f18, %f2; fma.rn.f32 %f2, %f18, %f2, %f10;\n"
    "  neg.f32 %f18, %f3; fma.rn.f32 %f3, %f18, %f3, %f11;\n"
    "  neg.f32 %f18, %f4; fma.rn.f32 %f4, %f18, %f4, %f12;\n"
    "  neg.f32 %f18, %f5; fma.rn.f32 %f5, %f18, %f5, %f13;\n"
    "  neg.f32 %f18, %f6; fma.rn.f32 %f6, %f18, %f6, %f14;\n"
    "  neg.f32 %f18, %f7; fma.rn.f32 %f7, %f18, %f7, %f15;\n"
    "  mad.lo.u32 %r8, %r8, 1664525, 1013904223;\n"
    "  shr.u32 %r13, %r9, 13; xor.b32 %r9, %r9, %r13; mad.lo.u32 %r9, %r9, 2246822519, %r8;\n"
    "  mul.lo.u32 %r10, %r10, 2654435761; xor.b32 %r10, %r10, %r9;\n"
    "  add.u32 %r11, %r11, %r10; mul.lo.u32 %r11, %r11, 3266489917; shr.u32 %r14, %r8, 7; xor.b32 %r11, %r11, %r14;\n"
    "  add.u32 %r7, %r7, 1;\n"
    "  bra FMA_LOOP;\n"
    "FMA_DONE:\n"
    "  mov.u32 %r12, 2166136261;\n"
    "  mov.b32 %r13, %f0; xor.b32 %r12, %r12, %r13; mul.lo.u32 %r12, %r12, 16777619;\n"
    "  mov.b32 %r13, %f1; xor.b32 %r12, %r12, %r13; mul.lo.u32 %r12, %r12, 16777619;\n"
    "  mov.b32 %r13, %f2; xor.b32 %r12, %r12, %r13; mul.lo.u32 %r12, %r12, 16777619;\n"
    "  mov.b32 %r13, %f3; xor.b32 %r12, %r12, %r13; mul.lo.u32 %r12, %r12, 16777619;\n"
    "  mov.b32 %r13, %f4; xor.b32 %r12, %r12, %r13; mul.lo.u32 %r12, %r12, 16777619;\n"
    "  mov.b32 %r13, %f5; xor.b32 %r12, %r12, %r13; mul.lo.u32 %r12, %r12, 16777619;\n"
    "  mov.b32 %r13, %f6; xor.b32 %r12, %r12, %r13; mul.lo.u32 %r12, %r12, 16777619;\n"
    "  mov.b32 %r13, %f7; xor.b32 %r12, %r12, %r13; mul.lo.u32 %r12, %r12, 16777619;\n"
    "  xor.b32 %r12, %r12, %r8;  mul.lo.u32 %r12, %r12, 16777619;\n"
    "  xor.b32 %r12, %r12, %r9;  mul.lo.u32 %r12, %r12, 16777619;\n"
    "  xor.b32 %r12, %r12, %r10; mul.lo.u32 %r12, %r12, 16777619;\n"
    "  xor.b32 %r12, %r12, %r11; mul.lo.u32 %r12, %r12, 16777619;\n"
    "  mov.u64 %rd1, sdata;\n"
    "  mul.wide.u32 %rd2, %r4, 4;\n"
    "  add.u64 %rd3, %rd1, %rd2;\n"
    "  st.shared.u32 [%rd3], %r12;\n"
    "  bar.sync 0;\n"
    "  setp.ne.u32 %p0, %r4, 0;\n"
    "  @%p0 bra FMA_RET;\n"
    "  mov.u32 %r12, 2166136261;\n"
    "  mov.u32 %r7, 0;\n"
    "RED_LOOP:\n"
    "  setp.ge.u32 %p0, %r7, %r3;\n"
    "  @%p0 bra RED_DONE;\n"
    "  mul.wide.u32 %rd2, %r7, 4;\n"
    "  add.u64 %rd3, %rd1, %rd2;\n"
    "  ld.shared.u32 %r13, [%rd3];\n"
    "  xor.b32 %r12, %r12, %r13;\n"
    "  mul.lo.u32 %r12, %r12, 16777619;\n"
    "  add.u32 %r7, %r7, 1;\n"
    "  bra RED_LOOP;\n"
    "RED_DONE:\n"
    "  mul.wide.u32 %rd2, %r2, 4;\n"
    "  add.u64 %rd3, %rd0, %rd2;\n"
    "  st.global.u32 [%rd3], %r12;\n"
    "FMA_RET:\n"
    "  ret;\n"
    "}\n" UV_PTX_VRAM_KERNELS;

static const char *const PTX_SOURCE_SM80_TENSOR =
    ".version 8.0\n"
    ".target sm_80\n"
    ".address_size 64\n"
    "\n"
    ".visible .entry uv_fma_check(.param .u64 outPtr, .param .u32 iters, .param .u32 seed) {\n"
    "  .shared .u32 sdata[256];\n"
    "  .reg .u32 %r<18>;\n"
    "  .reg .b32 %hm<6>;\n"
    "  .reg .u64 %rd<5>;\n"
    "  .reg .f32 %f<24>;\n"
    "  .reg .pred %p0;\n"
    "  ld.param.u64 %rd0, [outPtr];\n"
    "  ld.param.u32 %r0, [iters];\n"
    "  ld.param.u32 %r1, [seed];\n"
    "  mov.u32 %r2, %ctaid.x;\n"
    "  mov.u32 %r3, %ntid.x;\n"
    "  mov.u32 %r4, %tid.x;\n"
    "  mad.lo.u32 %r5, %r2, %r3, %r4;\n"
    "  add.u32 %r6, %r5, %r1;\n"
    "  and.b32 %r13, %r6, 1023; cvt.rn.f32.u32 %f0, %r13; fma.rn.f32 %f0, %f0, 0f3B400000, 0fBFC00000;\n"
    "  add.u32 %r6, %r6, 131; and.b32 %r13, %r6, 1023; cvt.rn.f32.u32 %f1, %r13; fma.rn.f32 %f1, %f1, 0f3B400000, 0fBFC00000;\n"
    "  add.u32 %r6, %r6, 131; and.b32 %r13, %r6, 1023; cvt.rn.f32.u32 %f2, %r13; fma.rn.f32 %f2, %f2, 0f3B400000, 0fBFC00000;\n"
    "  add.u32 %r6, %r6, 131; and.b32 %r13, %r6, 1023; cvt.rn.f32.u32 %f3, %r13; fma.rn.f32 %f3, %f3, 0f3B400000, 0fBFC00000;\n"
    "  add.u32 %r6, %r6, 131; and.b32 %r13, %r6, 1023; cvt.rn.f32.u32 %f4, %r13; fma.rn.f32 %f4, %f4, 0f3B400000, 0fBFC00000;\n"
    "  add.u32 %r6, %r6, 131; and.b32 %r13, %r6, 1023; cvt.rn.f32.u32 %f5, %r13; fma.rn.f32 %f5, %f5, 0f3B400000, 0fBFC00000;\n"
    "  add.u32 %r6, %r6, 131; and.b32 %r13, %r6, 1023; cvt.rn.f32.u32 %f6, %r13; fma.rn.f32 %f6, %f6, 0f3B400000, 0fBFC00000;\n"
    "  add.u32 %r6, %r6, 131; and.b32 %r13, %r6, 1023; cvt.rn.f32.u32 %f7, %r13; fma.rn.f32 %f7, %f7, 0f3B400000, 0fBFC00000;\n"
    "  mov.f32 %f16, 0f3CF5C28F;\n"
    "  mov.f32 %f17, 0f3FEE147B;\n"
    "  mov.f32 %f20, 0f00000000; mov.f32 %f21, 0f00000000; mov.f32 %f22, 0f00000000; mov.f32 %f23, 0f00000000;\n"
    "  mul.lo.u32 %r6, %r5, 2654435761;\n"
    "  xor.b32 %r8, %r6, %r1;\n"
    "  add.u32 %r13, %r1, 2654435769; xor.b32 %r9, %r6, %r13;\n"
    "  add.u32 %r13, %r13, 2654435769; xor.b32 %r10, %r6, %r13;\n"
    "  add.u32 %r13, %r13, 2654435769; xor.b32 %r11, %r6, %r13;\n"
    "  mov.u32 %r7, 0;\n"
    "FMA_LOOP:\n"
    "  setp.ge.u32 %p0, %r7, %r0;\n"
    "  @%p0 bra FMA_DONE;\n"
    "  fma.rn.f32 %f8,  %f16, %f1, %f17;\n"
    "  fma.rn.f32 %f9,  %f16, %f2, %f17;\n"
    "  fma.rn.f32 %f10, %f16, %f3, %f17;\n"
    "  fma.rn.f32 %f11, %f16, %f4, %f17;\n"
    "  fma.rn.f32 %f12, %f16, %f5, %f17;\n"
    "  fma.rn.f32 %f13, %f16, %f6, %f17;\n"
    "  fma.rn.f32 %f14, %f16, %f7, %f17;\n"
    "  fma.rn.f32 %f15, %f16, %f0, %f17;\n"
    "  neg.f32 %f18, %f0; fma.rn.f32 %f0, %f18, %f0, %f8;\n"
    "  neg.f32 %f18, %f1; fma.rn.f32 %f1, %f18, %f1, %f9;\n"
    "  neg.f32 %f18, %f2; fma.rn.f32 %f2, %f18, %f2, %f10;\n"
    "  neg.f32 %f18, %f3; fma.rn.f32 %f3, %f18, %f3, %f11;\n"
    "  neg.f32 %f18, %f4; fma.rn.f32 %f4, %f18, %f4, %f12;\n"
    "  neg.f32 %f18, %f5; fma.rn.f32 %f5, %f18, %f5, %f13;\n"
    "  neg.f32 %f18, %f6; fma.rn.f32 %f6, %f18, %f6, %f14;\n"
    "  neg.f32 %f18, %f7; fma.rn.f32 %f7, %f18, %f7, %f15;\n"
    "  mul.rn.f32 %f20, %f20, 0f3F000000; mul.rn.f32 %f21, %f21, 0f3F000000;\n"
    "  mul.rn.f32 %f22, %f22, 0f3F000000; mul.rn.f32 %f23, %f23, 0f3F000000;\n"
    "  cvt.rn.f16x2.f32 %hm0, %f0, %f1;\n"
    "  cvt.rn.f16x2.f32 %hm1, %f2, %f3;\n"
    "  cvt.rn.f16x2.f32 %hm2, %f4, %f5;\n"
    "  cvt.rn.f16x2.f32 %hm3, %f6, %f7;\n"
    "  mma.sync.aligned.m16n8k16.row.col.f32.f16.f16.f32 {%f20, %f21, %f22, %f23}, {%hm0, %hm1, %hm2, %hm3}, {%hm0, %hm1}, {%f20, %f21, %f22, %f23};\n"
    "  mad.lo.u32 %r8, %r8, 1664525, 1013904223;\n"
    "  shr.u32 %r13, %r9, 13; xor.b32 %r9, %r9, %r13; mad.lo.u32 %r9, %r9, 2246822519, %r8;\n"
    "  mul.lo.u32 %r10, %r10, 2654435761; xor.b32 %r10, %r10, %r9;\n"
    "  add.u32 %r11, %r11, %r10; mul.lo.u32 %r11, %r11, 3266489917; shr.u32 %r14, %r8, 7; xor.b32 %r11, %r11, %r14;\n"
    "  add.u32 %r7, %r7, 1;\n"
    "  bra FMA_LOOP;\n"
    "FMA_DONE:\n"
    "  mov.u32 %r12, 2166136261;\n"
    "  mov.b32 %r13, %f0; xor.b32 %r12, %r12, %r13; mul.lo.u32 %r12, %r12, 16777619;\n"
    "  mov.b32 %r13, %f1; xor.b32 %r12, %r12, %r13; mul.lo.u32 %r12, %r12, 16777619;\n"
    "  mov.b32 %r13, %f2; xor.b32 %r12, %r12, %r13; mul.lo.u32 %r12, %r12, 16777619;\n"
    "  mov.b32 %r13, %f3; xor.b32 %r12, %r12, %r13; mul.lo.u32 %r12, %r12, 16777619;\n"
    "  mov.b32 %r13, %f4; xor.b32 %r12, %r12, %r13; mul.lo.u32 %r12, %r12, 16777619;\n"
    "  mov.b32 %r13, %f5; xor.b32 %r12, %r12, %r13; mul.lo.u32 %r12, %r12, 16777619;\n"
    "  mov.b32 %r13, %f6; xor.b32 %r12, %r12, %r13; mul.lo.u32 %r12, %r12, 16777619;\n"
    "  mov.b32 %r13, %f7; xor.b32 %r12, %r12, %r13; mul.lo.u32 %r12, %r12, 16777619;\n"
    "  mov.b32 %r13, %f20; xor.b32 %r12, %r12, %r13; mul.lo.u32 %r12, %r12, 16777619;\n"
    "  mov.b32 %r13, %f21; xor.b32 %r12, %r12, %r13; mul.lo.u32 %r12, %r12, 16777619;\n"
    "  mov.b32 %r13, %f22; xor.b32 %r12, %r12, %r13; mul.lo.u32 %r12, %r12, 16777619;\n"
    "  mov.b32 %r13, %f23; xor.b32 %r12, %r12, %r13; mul.lo.u32 %r12, %r12, 16777619;\n"
    "  xor.b32 %r12, %r12, %r8;  mul.lo.u32 %r12, %r12, 16777619;\n"
    "  xor.b32 %r12, %r12, %r9;  mul.lo.u32 %r12, %r12, 16777619;\n"
    "  xor.b32 %r12, %r12, %r10; mul.lo.u32 %r12, %r12, 16777619;\n"
    "  xor.b32 %r12, %r12, %r11; mul.lo.u32 %r12, %r12, 16777619;\n"
    "  mov.u64 %rd1, sdata;\n"
    "  mul.wide.u32 %rd2, %r4, 4;\n"
    "  add.u64 %rd3, %rd1, %rd2;\n"
    "  st.shared.u32 [%rd3], %r12;\n"
    "  bar.sync 0;\n"
    "  setp.ne.u32 %p0, %r4, 0;\n"
    "  @%p0 bra FMA_RET;\n"
    "  mov.u32 %r12, 2166136261;\n"
    "  mov.u32 %r7, 0;\n"
    "RED_LOOP:\n"
    "  setp.ge.u32 %p0, %r7, %r3;\n"
    "  @%p0 bra RED_DONE;\n"
    "  mul.wide.u32 %rd2, %r7, 4;\n"
    "  add.u64 %rd3, %rd1, %rd2;\n"
    "  ld.shared.u32 %r13, [%rd3];\n"
    "  xor.b32 %r12, %r12, %r13;\n"
    "  mul.lo.u32 %r12, %r12, 16777619;\n"
    "  add.u32 %r7, %r7, 1;\n"
    "  bra RED_LOOP;\n"
    "RED_DONE:\n"
    "  mul.wide.u32 %rd2, %r2, 4;\n"
    "  add.u64 %rd3, %rd0, %rd2;\n"
    "  st.global.u32 [%rd3], %r12;\n"
    "FMA_RET:\n"
    "  ret;\n"
    "}\n" UV_PTX_VRAM_KERNELS;

/* ============================================================================
 * Engine 1: CUDA Driver API (libcuda.so.1)
 * ============================================================================ */

#define UV_FMA_BLOCKS            1024u
#define UV_FMA_THREADS           256u
#define UV_FMA_ITERS_STD         16000u
#define UV_FMA_ITERS_TENSOR      8000u
#define UV_FMA_SEED              0x5080CAFEu
#define UV_VRAM_DEFAULT_WORDS    (48u * 1024u * 1024u) /* 192 MB per buffer = 384 MB working set */
#define UV_VRAM_SEED             0x2C0210DEu
#define UV_VRAM_XORMASK          0x5A3C96F0u

typedef int (*pfn_cuInit)(unsigned int);
typedef int (*pfn_cuDeviceGetCount)(int *);
typedef int (*pfn_cuDeviceGet)(int *, int);
typedef int (*pfn_cuDeviceGetName)(char *, int, int);
typedef int (*pfn_cuDeviceComputeCapability)(int *, int *, int);
typedef int (*pfn_cuCtxCreate)(void **, unsigned int, int);
typedef int (*pfn_cuCtxDestroy)(void *);
typedef int (*pfn_cuCtxSetCurrent)(void *);
typedef int (*pfn_cuMemGetInfo)(size_t *, size_t *);
typedef int (*pfn_cuModuleLoadData)(void **, const void *);
typedef int (*pfn_cuModuleUnload)(void *);
typedef int (*pfn_cuModuleGetFunction)(void **, void *, const char *);
typedef int (*pfn_cuMemAlloc)(uint64_t *, size_t);
typedef int (*pfn_cuMemFree)(uint64_t);
typedef int (*pfn_cuMemcpyDtoH)(void *, uint64_t, size_t);
typedef int (*pfn_cuLaunchKernel)(void *, unsigned int, unsigned int, unsigned int,
                                  unsigned int, unsigned int, unsigned int,
                                  unsigned int, void *, void **, void **);
typedef int (*pfn_cuCtxSynchronize)(void);
typedef int (*pfn_cuEventCreate)(void **, unsigned int);
typedef int (*pfn_cuEventRecord)(void *, void *);
typedef int (*pfn_cuEventSynchronize)(void *);
typedef int (*pfn_cuEventElapsedTime)(float *, void *, void *);
typedef int (*pfn_cuEventDestroy)(void *);

typedef struct {
    void *lib;
    pfn_cuInit cuInit;
    pfn_cuDeviceGetCount cuDeviceGetCount;
    pfn_cuDeviceGet cuDeviceGet;
    pfn_cuDeviceGetName cuDeviceGetName;
    pfn_cuDeviceComputeCapability cuDeviceComputeCapability;
    pfn_cuCtxCreate cuCtxCreate;
    pfn_cuCtxDestroy cuCtxDestroy;
    pfn_cuCtxSetCurrent cuCtxSetCurrent;
    pfn_cuMemGetInfo cuMemGetInfo;
    pfn_cuModuleLoadData cuModuleLoadData;
    pfn_cuModuleUnload cuModuleUnload;
    pfn_cuModuleGetFunction cuModuleGetFunction;
    pfn_cuMemAlloc cuMemAlloc;
    pfn_cuMemFree cuMemFree;
    pfn_cuMemcpyDtoH cuMemcpyDtoH;
    pfn_cuLaunchKernel cuLaunchKernel;
    pfn_cuCtxSynchronize cuCtxSynchronize;
    pfn_cuEventCreate cuEventCreate;
    pfn_cuEventRecord cuEventRecord;
    pfn_cuEventSynchronize cuEventSynchronize;
    pfn_cuEventElapsedTime cuEventElapsedTime;
    pfn_cuEventDestroy cuEventDestroy;

    void *ctx;
    void *mod;
    void *fn_fma;
    void *fn_vram_init;
    void *fn_vram_stream;
    void *fn_vram_checksum;

    bool active;
    bool tensor_active;
    int cc_major;
    int cc_minor;
    uint64_t vram_total_mb;
    char dev_name[128];
} cuda_engine_t;

static void *sym_lookup(void *lib, const char *primary, const char *fallback) {
    void *p = dlsym(lib, primary);
    if (!p && fallback) p = dlsym(lib, fallback);
    return p;
}

static void cuda_release(cuda_engine_t *ce) {
    if (!ce) return;
    if (ce->mod && ce->cuModuleUnload) {
        ce->cuModuleUnload(ce->mod);
    }
    ce->mod = NULL;
    ce->fn_fma = NULL;
    ce->fn_vram_init = NULL;
    ce->fn_vram_stream = NULL;
    ce->fn_vram_checksum = NULL;
    if (ce->ctx && ce->cuCtxDestroy) {
        ce->cuCtxDestroy(ce->ctx);
    }
    ce->ctx = NULL;
    ce->active = false;
    ce->tensor_active = false;
}

static bool cuda_init(cuda_engine_t *ce, int dev_index, char *err, size_t err_sz) {
    cuda_release(ce);
    if (!ce->lib) {
        ce->lib = dlopen("libcuda.so.1", RTLD_LAZY | RTLD_LOCAL);
        if (!ce->lib) ce->lib = dlopen("libcuda.so", RTLD_LAZY | RTLD_LOCAL);
        if (!ce->lib) {
            snprintf(err, err_sz, "libcuda.so.1 not available");
            return false;
        }
        ce->cuInit = (pfn_cuInit)dlsym(ce->lib, "cuInit");
        ce->cuDeviceGetCount = (pfn_cuDeviceGetCount)dlsym(ce->lib, "cuDeviceGetCount");
        ce->cuDeviceGet = (pfn_cuDeviceGet)dlsym(ce->lib, "cuDeviceGet");
        ce->cuDeviceGetName = (pfn_cuDeviceGetName)dlsym(ce->lib, "cuDeviceGetName");
        ce->cuDeviceComputeCapability = (pfn_cuDeviceComputeCapability)dlsym(ce->lib, "cuDeviceComputeCapability");
        ce->cuCtxCreate = (pfn_cuCtxCreate)sym_lookup(ce->lib, "cuCtxCreate_v2", "cuCtxCreate");
        ce->cuCtxDestroy = (pfn_cuCtxDestroy)sym_lookup(ce->lib, "cuCtxDestroy_v2", "cuCtxDestroy");
        ce->cuCtxSetCurrent = (pfn_cuCtxSetCurrent)dlsym(ce->lib, "cuCtxSetCurrent");
        ce->cuMemGetInfo = (pfn_cuMemGetInfo)sym_lookup(ce->lib, "cuMemGetInfo_v2", "cuMemGetInfo");
        ce->cuModuleLoadData = (pfn_cuModuleLoadData)dlsym(ce->lib, "cuModuleLoadData");
        ce->cuModuleUnload = (pfn_cuModuleUnload)dlsym(ce->lib, "cuModuleUnload");
        ce->cuModuleGetFunction = (pfn_cuModuleGetFunction)dlsym(ce->lib, "cuModuleGetFunction");
        ce->cuMemAlloc = (pfn_cuMemAlloc)sym_lookup(ce->lib, "cuMemAlloc_v2", "cuMemAlloc");
        ce->cuMemFree = (pfn_cuMemFree)sym_lookup(ce->lib, "cuMemFree_v2", "cuMemFree");
        ce->cuMemcpyDtoH = (pfn_cuMemcpyDtoH)sym_lookup(ce->lib, "cuMemcpyDtoH_v2", "cuMemcpyDtoH");
        ce->cuLaunchKernel = (pfn_cuLaunchKernel)dlsym(ce->lib, "cuLaunchKernel");
        ce->cuCtxSynchronize = (pfn_cuCtxSynchronize)dlsym(ce->lib, "cuCtxSynchronize");
        ce->cuEventCreate = (pfn_cuEventCreate)dlsym(ce->lib, "cuEventCreate");
        ce->cuEventRecord = (pfn_cuEventRecord)dlsym(ce->lib, "cuEventRecord");
        ce->cuEventSynchronize = (pfn_cuEventSynchronize)dlsym(ce->lib, "cuEventSynchronize");
        ce->cuEventElapsedTime = (pfn_cuEventElapsedTime)dlsym(ce->lib, "cuEventElapsedTime");
        ce->cuEventDestroy = (pfn_cuEventDestroy)sym_lookup(ce->lib, "cuEventDestroy_v2", "cuEventDestroy");
    }
    if (!ce->cuInit || !ce->cuDeviceGet || !ce->cuCtxCreate || !ce->cuModuleLoadData ||
        !ce->cuModuleGetFunction || !ce->cuMemAlloc || !ce->cuMemFree ||
        !ce->cuMemcpyDtoH || !ce->cuLaunchKernel || !ce->cuCtxSynchronize) {
        snprintf(err, err_sz, "Required libcuda.so.1 symbols missing");
        return false;
    }

    int rc = ce->cuInit(0);
    if (rc != 0) {
        snprintf(err, err_sz, "cuInit rc=%d", rc);
        return false;
    }
    int dev = 0;
    rc = ce->cuDeviceGet(&dev, dev_index);
    if (rc != 0) {
        snprintf(err, err_sz, "cuDeviceGet(%d) rc=%d", dev_index, rc);
        return false;
    }
    if (ce->cuDeviceGetName) {
        ce->cuDeviceGetName(ce->dev_name, (int)sizeof(ce->dev_name) - 1, dev);
        ce->dev_name[sizeof(ce->dev_name) - 1] = '\0';
    }
    ce->cc_major = 0;
    ce->cc_minor = 0;
    if (ce->cuDeviceComputeCapability) {
        ce->cuDeviceComputeCapability(&ce->cc_major, &ce->cc_minor, dev);
    }

    rc = ce->cuCtxCreate(&ce->ctx, 0, dev);
    if (rc != 0 || !ce->ctx) {
        snprintf(err, err_sz, "cuCtxCreate rc=%d", rc);
        return false;
    }
    if (ce->cuMemGetInfo) {
        size_t free_b = 0, total_b = 0;
        if (ce->cuMemGetInfo(&free_b, &total_b) == 0) {
            ce->vram_total_mb = (uint64_t)(total_b / (1024ULL * 1024ULL));
        }
    }

    bool try_tensor = (ce->cc_major >= 8);
    rc = ce->cuModuleLoadData(&ce->mod, try_tensor ? PTX_SOURCE_SM80_TENSOR : PTX_SOURCE_SM75);
    if (rc == 0 && ce->mod) {
        ce->tensor_active = try_tensor;
    } else if (try_tensor) {
        ce->tensor_active = false;
        rc = ce->cuModuleLoadData(&ce->mod, PTX_SOURCE_SM75);
    }
    if (rc != 0 || !ce->mod) {
        snprintf(err, err_sz, "cuModuleLoadData rc=%d", rc);
        cuda_release(ce);
        return false;
    }
    if (ce->cuModuleGetFunction(&ce->fn_fma, ce->mod, "uv_fma_check") != 0 ||
        ce->cuModuleGetFunction(&ce->fn_vram_init, ce->mod, "uv_vram_init") != 0 ||
        ce->cuModuleGetFunction(&ce->fn_vram_stream, ce->mod, "uv_vram_stream") != 0 ||
        ce->cuModuleGetFunction(&ce->fn_vram_checksum, ce->mod, "uv_vram_checksum") != 0) {
        snprintf(err, err_sz, "cuModuleGetFunction failed");
        cuda_release(ce);
        return false;
    }
    ce->active = true;
    return true;
}

static bool cuda_run_fma_pass(cuda_engine_t *ce, uint64_t d_out, uint32_t *host_buf,
                              uint64_t *checksum_out, double *gflops_out, int *rc_out) {
    *checksum_out = 0;
    *gflops_out = 0.0;
    *rc_out = 0;
    if (!ce->active || !ce->ctx || !ce->fn_fma) {
        *rc_out = -1;
        return false;
    }
    if (ce->cuCtxSetCurrent) ce->cuCtxSetCurrent(ce->ctx);
    uint32_t iters = ce->tensor_active ? UV_FMA_ITERS_TENSOR : UV_FMA_ITERS_STD;
    uint32_t seed = UV_FMA_SEED;
    void *params[3] = { &d_out, &iters, &seed };

    double t0 = monotonic_sec();
    int rc = ce->cuLaunchKernel(ce->fn_fma, UV_FMA_BLOCKS, 1, 1, UV_FMA_THREADS, 1, 1, 0, NULL, params, NULL);
    if (rc == 0) rc = ce->cuCtxSynchronize();
    double dt = monotonic_sec() - t0;
    if (rc != 0) {
        *rc_out = rc;
        return false;
    }
    if (dt < 0.00005) dt = 0.00005;
    double flops_per = ce->tensor_active ? 160.0 : 32.0;
    double total_flops = (double)UV_FMA_BLOCKS * (double)UV_FMA_THREADS * (double)iters * flops_per;
    *gflops_out = total_flops / (dt * 1e9);

    rc = ce->cuMemcpyDtoH(host_buf, d_out, (size_t)UV_FMA_BLOCKS * sizeof(uint32_t));
    if (rc != 0) {
        *rc_out = rc;
        return false;
    }
    *checksum_out = fnv1a_64_u32(host_buf, UV_FMA_BLOCKS);
    return true;
}

/* ============================================================================
 * Engines 2, 3, 4: Vulkan 1.2 Headless 3D Raster + Hardware RT + Compute Fallback
 * Zero build-time Vulkan headers required; standard x86-64 Vulkan 1.2 C ABI.
 * ============================================================================ */

#define VK_SUCCESS 0
#define VK_TIMEOUT 2
#define VK_ERROR_DEVICE_LOST (-4)
#define VK_RT_WG_SIZE   64u
#define VK_RT_WG_COUNT_DEFAULT  256u
#define VK_RT_RAYS_PER_THREAD 32u
#define VK_3D_DIM_DEFAULT 1536u

static bool uv_env_flag(const char *name) {
    const char *v = getenv(name);
    return (v && (strcmp(v, "1") == 0 || strcmp(v, "true") == 0));
}

static uint32_t uv_vk_3d_dim(void) {
    return uv_env_flag("UV_SMALL_WORKLOAD") ? 128u : VK_3D_DIM_DEFAULT;
}

static uint32_t uv_vk_rt_wg_count(void) {
    return uv_env_flag("UV_SMALL_WORKLOAD") ? 4u : VK_RT_WG_COUNT_DEFAULT;
}

static uint32_t uv_vk_fma_blocks(void) {
    return uv_env_flag("UV_SMALL_WORKLOAD") ? 16u : UV_FMA_BLOCKS;
}

typedef struct {
    int32_t sType;
    const void *pNext;
    const char *pApplicationName;
    uint32_t applicationVersion;
    const char *pEngineName;
    uint32_t engineVersion;
    uint32_t apiVersion;
} uv_VkApplicationInfo;

typedef struct {
    int32_t sType;
    const void *pNext;
    uint32_t flags;
    const uv_VkApplicationInfo *pApplicationInfo;
    uint32_t enabledLayerCount;
    const char *const *ppEnabledLayerNames;
    uint32_t enabledExtensionCount;
    const char *const *ppEnabledExtensionNames;
} uv_VkInstanceCreateInfo;

typedef struct {
    uint32_t queueFlags;
    uint32_t queueCount;
    uint32_t timestampValidBits;
    uint32_t minImageTransferGranularity[3];
} uv_VkQueueFamilyProperties;

typedef struct {
    uint32_t propertyFlags;
    uint32_t heapIndex;
} uv_VkMemoryType;

typedef struct {
    uint64_t size;
    uint32_t flags;
} uv_VkMemoryHeap;

typedef struct {
    uint32_t memoryTypeCount;
    uv_VkMemoryType memoryTypes[32];
    uint32_t memoryHeapCount;
    uv_VkMemoryHeap memoryHeaps[16];
} uv_VkPhysicalDeviceMemoryProperties;

typedef struct {
    int32_t sType;
    const void *pNext;
    uint32_t flags;
    uint32_t queueFamilyIndex;
    uint32_t queueCount;
    const float *pQueuePriorities;
} uv_VkDeviceQueueCreateInfo;

typedef struct {
    int32_t sType;
    const void *pNext;
    uint32_t flags;
    uint32_t queueCreateInfoCount;
    const uv_VkDeviceQueueCreateInfo *pQueueCreateInfos;
    uint32_t enabledLayerCount;
    const char *const *ppEnabledLayerNames;
    uint32_t enabledExtensionCount;
    const char *const *ppEnabledExtensionNames;
    const void *pEnabledFeatures;
} uv_VkDeviceCreateInfo;

typedef struct {
    int32_t sType;
    void *pNext;
    uint32_t bufferDeviceAddress;
    uint32_t bufferDeviceAddressCaptureReplay;
    uint32_t bufferDeviceAddressMultiDevice;
} uv_VkFeatBDA;

typedef struct {
    int32_t sType;
    void *pNext;
    uint32_t accelerationStructure;
    uint32_t accelerationStructureCaptureReplay;
    uint32_t accelerationStructureIndirectBuild;
    uint32_t accelerationStructureHostCommands;
    uint32_t descriptorBindingAccelerationStructureUpdateAfterBind;
} uv_VkFeatAS;

typedef struct {
    int32_t sType;
    void *pNext;
    uint32_t rayQuery;
} uv_VkFeatRQ;

typedef struct {
    int32_t sType;
    const void *pNext;
    uint32_t flags;
    uint64_t size;
    uint32_t usage;
    int32_t sharingMode;
    uint32_t queueFamilyIndexCount;
    const uint32_t *pQueueFamilyIndices;
} uv_VkBufferCreateInfo;

typedef struct {
    uint64_t size;
    uint64_t alignment;
    uint32_t memoryTypeBits;
} uv_VkMemoryRequirements;

typedef struct {
    int32_t sType;
    const void *pNext;
    uint32_t flags;
    uint32_t deviceMask;
} uv_VkMemoryAllocateFlagsInfo;

typedef struct {
    int32_t sType;
    const void *pNext;
    uint64_t allocationSize;
    uint32_t memoryTypeIndex;
} uv_VkMemoryAllocateInfo;

typedef struct {
    int32_t sType;
    const void *pNext;
    uint64_t buffer;
} uv_VkBufferDeviceAddressInfo;

typedef struct {
    int32_t sType;
    const void *pNext;
    int32_t vertexFormat;
    uint64_t vertexData;
    uint64_t vertexStride;
    uint32_t maxVertex;
    int32_t indexType;
    uint64_t indexData;
    uint64_t transformData;
} uv_VkAsTrianglesData;

typedef struct {
    int32_t sType;
    const void *pNext;
    uint32_t arrayOfPointers;
    uint64_t data;
} uv_VkAsInstancesData;

typedef union {
    uv_VkAsTrianglesData triangles;
    uv_VkAsInstancesData instances;
    uint8_t raw[64];
} uv_VkAsGeomData;

typedef struct {
    int32_t sType;
    const void *pNext;
    int32_t geometryType;
    uv_VkAsGeomData geometry;
    uint32_t flags;
} uv_VkAsGeometry;

typedef struct {
    int32_t sType;
    const void *pNext;
    int32_t type;
    uint32_t flags;
    int32_t mode;
    uint64_t srcAccelerationStructure;
    uint64_t dstAccelerationStructure;
    uint32_t geometryCount;
    const uv_VkAsGeometry *pGeometries;
    const uv_VkAsGeometry *const *ppGeometries;
    uint64_t scratchData;
} uv_VkAsBuildGeomInfo;

typedef struct {
    uint32_t primitiveCount;
    uint32_t primitiveOffset;
    uint32_t firstVertex;
    uint32_t transformOffset;
} uv_VkAsBuildRangeInfo;

typedef struct {
    int32_t sType;
    void *pNext;
    uint64_t accelerationStructureSize;
    uint64_t updateScratchSize;
    uint64_t buildScratchSize;
} uv_VkAsBuildSizesInfo;

typedef struct {
    int32_t sType;
    const void *pNext;
    uint32_t createFlags;
    uint64_t buffer;
    uint64_t offset;
    uint64_t size;
    int32_t type;
    uint64_t deviceAddress;
} uv_VkAsCreateInfo;

typedef struct {
    int32_t sType;
    const void *pNext;
    uint64_t accelerationStructure;
} uv_VkAsDeviceAddressInfo;

typedef struct {
    float matrix[3][4];
    uint32_t instanceCustomIndexAndMask;
    uint32_t sbtOffsetAndFlags;
    uint64_t accelerationStructureReference;
} uv_VkAsInstance;

typedef struct {
    uint32_t binding;
    int32_t descriptorType;
    uint32_t descriptorCount;
    uint32_t stageFlags;
    const void *pImmutableSamplers;
} uv_VkDescriptorSetLayoutBinding;

typedef struct {
    int32_t sType;
    const void *pNext;
    uint32_t flags;
    uint32_t bindingCount;
    const uv_VkDescriptorSetLayoutBinding *pBindings;
} uv_VkDescriptorSetLayoutCreateInfo;

typedef struct {
    uint32_t stageFlags;
    uint32_t offset;
    uint32_t size;
} uv_VkPushConstantRange;

typedef struct {
    int32_t sType;
    const void *pNext;
    uint32_t flags;
    uint32_t setLayoutCount;
    const uint64_t *pSetLayouts;
    uint32_t pushConstantRangeCount;
    const uv_VkPushConstantRange *pPushConstantRanges;
} uv_VkPipelineLayoutCreateInfo;

typedef struct {
    int32_t sType;
    const void *pNext;
    uint32_t flags;
    size_t codeSize;
    const uint32_t *pCode;
} uv_VkShaderModuleCreateInfo;

typedef struct {
    int32_t sType;
    const void *pNext;
    uint32_t flags;
    uint32_t stage;
    uint64_t module;
    const char *pName;
    const void *pSpecializationInfo;
} uv_VkPipelineShaderStageCreateInfo;

typedef struct {
    int32_t sType;
    const void *pNext;
    uint32_t flags;
    uv_VkPipelineShaderStageCreateInfo stage;
    uint64_t layout;
    uint64_t basePipelineHandle;
    int32_t basePipelineIndex;
} uv_VkComputePipelineCreateInfo;

typedef struct {
    int32_t type;
    uint32_t descriptorCount;
} uv_VkDescriptorPoolSize;

typedef struct {
    int32_t sType;
    const void *pNext;
    uint32_t flags;
    uint32_t maxSets;
    uint32_t poolSizeCount;
    const uv_VkDescriptorPoolSize *pPoolSizes;
} uv_VkDescriptorPoolCreateInfo;

typedef struct {
    int32_t sType;
    const void *pNext;
    uint64_t descriptorPool;
    uint32_t descriptorSetCount;
    const uint64_t *pSetLayouts;
} uv_VkDescriptorSetAllocateInfo;

typedef struct {
    uint64_t buffer;
    uint64_t offset;
    uint64_t range;
} uv_VkDescriptorBufferInfo;

typedef struct {
    int32_t sType;
    const void *pNext;
    uint32_t accelerationStructureCount;
    const uint64_t *pAccelerationStructures;
} uv_VkWriteDescriptorSetAS;

typedef struct {
    int32_t sType;
    const void *pNext;
    uint64_t dstSet;
    uint32_t dstBinding;
    uint32_t dstArrayElement;
    uint32_t descriptorCount;
    int32_t descriptorType;
    const void *pImageInfo;
    const uv_VkDescriptorBufferInfo *pBufferInfo;
    const void *pTexelBufferView;
} uv_VkWriteDescriptorSet;

typedef struct {
    int32_t sType;
    const void *pNext;
    uint32_t flags;
    uint32_t queueFamilyIndex;
} uv_VkCommandPoolCreateInfo;

typedef struct {
    int32_t sType;
    const void *pNext;
    uint64_t commandPool;
    int32_t level;
    uint32_t commandBufferCount;
} uv_VkCommandBufferAllocateInfo;

typedef struct {
    int32_t sType;
    const void *pNext;
    uint32_t flags;
    const void *pInheritanceInfo;
} uv_VkCommandBufferBeginInfo;

typedef struct {
    int32_t sType;
    const void *pNext;
    uint32_t flags;
} uv_VkFenceCreateInfo;

typedef struct {
    int32_t sType;
    const void *pNext;
    uint32_t waitSemaphoreCount;
    const uint64_t *pWaitSemaphores;
    const uint32_t *pWaitDstStageMask;
    uint32_t commandBufferCount;
    void *const *pCommandBuffers;
    uint32_t signalSemaphoreCount;
    const uint64_t *pSignalSemaphores;
} uv_VkSubmitInfo;

/* Graphics 3D headless offscreen structs */
typedef struct {
    int32_t sType;
    const void *pNext;
    uint32_t flags;
    int32_t imageType;
    int32_t format;
    uint32_t extent[3];
    uint32_t mipLevels;
    uint32_t arrayLayers;
    uint32_t samples;
    int32_t tiling;
    uint32_t usage;
    int32_t sharingMode;
    uint32_t queueFamilyIndexCount;
    const uint32_t *pQueueFamilyIndices;
    int32_t initialLayout;
} uv_VkImageCreateInfo;

typedef struct {
    int32_t sType;
    const void *pNext;
    uint32_t flags;
    uint64_t image;
    int32_t viewType;
    int32_t format;
    int32_t components[4];
    uint32_t aspectMask;
    uint32_t baseMipLevel;
    uint32_t levelCount;
    uint32_t baseArrayLayer;
    uint32_t layerCount;
} uv_VkImageViewCreateInfo;

typedef struct {
    uint32_t flags;
    int32_t format;
    uint32_t samples;
    int32_t loadOp;
    int32_t storeOp;
    int32_t stencilLoadOp;
    int32_t stencilStoreOp;
    int32_t initialLayout;
    int32_t finalLayout;
} uv_VkAttachmentDescription;

typedef struct {
    uint32_t attachment;
    int32_t layout;
} uv_VkAttachmentReference;

typedef struct {
    uint32_t flags;
    int32_t pipelineBindPoint;
    uint32_t inputAttachmentCount;
    const uv_VkAttachmentReference *pInputAttachments;
    uint32_t colorAttachmentCount;
    const uv_VkAttachmentReference *pColorAttachments;
    const uv_VkAttachmentReference *pResolveAttachments;
    const uv_VkAttachmentReference *pDepthStencilAttachment;
    uint32_t preserveAttachmentCount;
    const uint32_t *pPreserveAttachments;
} uv_VkSubpassDescription;

typedef struct {
    int32_t sType;
    const void *pNext;
    uint32_t flags;
    uint32_t attachmentCount;
    const uv_VkAttachmentDescription *pAttachments;
    uint32_t subpassCount;
    const uv_VkSubpassDescription *pSubpasses;
    uint32_t dependencyCount;
    const void *pDependencies;
} uv_VkRenderPassCreateInfo;

typedef struct {
    int32_t sType;
    const void *pNext;
    uint32_t flags;
    uint64_t renderPass;
    uint32_t attachmentCount;
    const uint64_t *pAttachments;
    uint32_t width;
    uint32_t height;
    uint32_t layers;
} uv_VkFramebufferCreateInfo;

typedef struct {
    int32_t sType;
    const void *pNext;
    uint32_t flags;
    uint32_t vertexBindingDescriptionCount;
    const void *pVertexBindingDescriptions;
    uint32_t vertexAttributeDescriptionCount;
    const void *pVertexAttributeDescriptions;
} uv_VkPipelineVertexInputStateCreateInfo;

typedef struct {
    int32_t sType;
    const void *pNext;
    uint32_t flags;
    int32_t topology;
    uint32_t primitiveRestartEnable;
} uv_VkPipelineInputAssemblyStateCreateInfo;

typedef struct {
    float x, y, width, height, minDepth, maxDepth;
} uv_VkViewport;

typedef struct {
    int32_t offset[2];
    uint32_t extent[2];
} uv_VkRect2D;

typedef struct {
    int32_t sType;
    const void *pNext;
    uint32_t flags;
    uint32_t viewportCount;
    const uv_VkViewport *pViewports;
    uint32_t scissorCount;
    const uv_VkRect2D *pScissors;
} uv_VkPipelineViewportStateCreateInfo;

typedef struct {
    int32_t sType;
    const void *pNext;
    uint32_t flags;
    uint32_t depthClampEnable;
    uint32_t rasterizerDiscardEnable;
    int32_t polygonMode;
    uint32_t cullMode;
    int32_t frontFace;
    uint32_t depthBiasEnable;
    float depthBiasConstantFactor;
    float depthBiasClamp;
    float depthBiasSlopeFactor;
    float lineWidth;
} uv_VkPipelineRasterizationStateCreateInfo;

typedef struct {
    int32_t sType;
    const void *pNext;
    uint32_t flags;
    uint32_t rasterizationSamples;
    uint32_t sampleShadingEnable;
    float minSampleShading;
    const uint32_t *pSampleMask;
    uint32_t alphaToCoverageEnable;
    uint32_t alphaToOneEnable;
} uv_VkPipelineMultisampleStateCreateInfo;

typedef struct {
    uint32_t blendEnable;
    int32_t srcColorBlendFactor;
    int32_t dstColorBlendFactor;
    int32_t colorBlendOp;
    int32_t srcAlphaBlendFactor;
    int32_t dstAlphaBlendFactor;
    int32_t alphaBlendOp;
    uint32_t colorWriteMask;
} uv_VkPipelineColorBlendAttachmentState;

typedef struct {
    int32_t sType;
    const void *pNext;
    uint32_t flags;
    uint32_t logicOpEnable;
    int32_t logicOp;
    uint32_t attachmentCount;
    const uv_VkPipelineColorBlendAttachmentState *pAttachments;
    float blendConstants[4];
} uv_VkPipelineColorBlendStateCreateInfo;

typedef struct {
    int32_t sType;
    const void *pNext;
    uint32_t flags;
    uint32_t stageCount;
    const uv_VkPipelineShaderStageCreateInfo *pStages;
    const uv_VkPipelineVertexInputStateCreateInfo *pVertexInputState;
    const uv_VkPipelineInputAssemblyStateCreateInfo *pInputAssemblyState;
    const void *pTessellationState;
    const uv_VkPipelineViewportStateCreateInfo *pViewportState;
    const uv_VkPipelineRasterizationStateCreateInfo *pRasterizationState;
    const uv_VkPipelineMultisampleStateCreateInfo *pMultisampleState;
    const void *pDepthStencilState;
    const uv_VkPipelineColorBlendStateCreateInfo *pColorBlendState;
    const void *pDynamicState;
    uint64_t layout;
    uint64_t renderPass;
    uint32_t subpass;
    uint64_t basePipelineHandle;
    int32_t basePipelineIndex;
} uv_VkGraphicsPipelineCreateInfo;

typedef struct {
    int32_t sType;
    const void *pNext;
    uint32_t srcAccessMask;
    uint32_t dstAccessMask;
} uv_VkMemoryBarrier;

typedef struct {
    int32_t sType;
    const void *pNext;
    uint64_t renderPass;
    uint64_t framebuffer;
    uv_VkRect2D renderArea;
    uint32_t clearValueCount;
    const float *pClearValues;
} uv_VkRenderPassBeginInfo;

typedef int32_t (*pfn_vkCreateInstance)(const uv_VkInstanceCreateInfo *, const void *, void **);
typedef void (*pfn_vkDestroyInstance)(void *, const void *);
typedef int32_t (*pfn_vkEnumeratePhysicalDevices)(void *, uint32_t *, void **);
typedef void (*pfn_vkGetPhysicalDeviceProperties)(void *, void *);
typedef int32_t (*pfn_vkEnumerateDeviceExtensionProperties)(void *, const char *, uint32_t *, void *);
typedef void (*pfn_vkGetPhysicalDeviceFeatures2)(void *, void *);
typedef void (*pfn_vkGetPhysicalDeviceQueueFamilyProperties)(void *, uint32_t *, uv_VkQueueFamilyProperties *);
typedef void (*pfn_vkGetPhysicalDeviceMemoryProperties)(void *, uv_VkPhysicalDeviceMemoryProperties *);
typedef int32_t (*pfn_vkCreateDevice)(void *, const uv_VkDeviceCreateInfo *, const void *, void **);
typedef void (*pfn_vkDestroyDevice)(void *, const void *);
typedef void (*pfn_vkGetDeviceQueue)(void *, uint32_t, uint32_t, void **);
typedef void *(*pfn_vkGetDeviceProcAddr)(void *, const char *);
typedef int32_t (*pfn_vkCreateBuffer)(void *, const uv_VkBufferCreateInfo *, const void *, uint64_t *);
typedef void (*pfn_vkDestroyBuffer)(void *, uint64_t, const void *);
typedef void (*pfn_vkGetBufferMemoryRequirements)(void *, uint64_t, uv_VkMemoryRequirements *);
typedef int32_t (*pfn_vkAllocateMemory)(void *, const uv_VkMemoryAllocateInfo *, const void *, uint64_t *);
typedef void (*pfn_vkFreeMemory)(void *, uint64_t, const void *);
typedef int32_t (*pfn_vkBindBufferMemory)(void *, uint64_t, uint64_t, uint64_t);
typedef int32_t (*pfn_vkMapMemory)(void *, uint64_t, uint64_t, uint64_t, uint32_t, void **);
typedef void (*pfn_vkUnmapMemory)(void *, uint64_t);
typedef int32_t (*pfn_vkCreateImage)(void *, const uv_VkImageCreateInfo *, const void *, uint64_t *);
typedef void (*pfn_vkDestroyImage)(void *, uint64_t, const void *);
typedef void (*pfn_vkGetImageMemoryRequirements)(void *, uint64_t, uv_VkMemoryRequirements *);
typedef int32_t (*pfn_vkBindImageMemory)(void *, uint64_t, uint64_t, uint64_t);
typedef int32_t (*pfn_vkCreateImageView)(void *, const uv_VkImageViewCreateInfo *, const void *, uint64_t *);
typedef void (*pfn_vkDestroyImageView)(void *, uint64_t, const void *);
typedef int32_t (*pfn_vkCreateRenderPass)(void *, const uv_VkRenderPassCreateInfo *, const void *, uint64_t *);
typedef void (*pfn_vkDestroyRenderPass)(void *, uint64_t, const void *);
typedef int32_t (*pfn_vkCreateFramebuffer)(void *, const uv_VkFramebufferCreateInfo *, const void *, uint64_t *);
typedef void (*pfn_vkDestroyFramebuffer)(void *, uint64_t, const void *);
typedef int32_t (*pfn_vkCreateDescriptorSetLayout)(void *, const uv_VkDescriptorSetLayoutCreateInfo *, const void *, uint64_t *);
typedef void (*pfn_vkDestroyDescriptorSetLayout)(void *, uint64_t, const void *);
typedef int32_t (*pfn_vkCreatePipelineLayout)(void *, const uv_VkPipelineLayoutCreateInfo *, const void *, uint64_t *);
typedef void (*pfn_vkDestroyPipelineLayout)(void *, uint64_t, const void *);
typedef int32_t (*pfn_vkCreateShaderModule)(void *, const uv_VkShaderModuleCreateInfo *, const void *, uint64_t *);
typedef void (*pfn_vkDestroyShaderModule)(void *, uint64_t, const void *);
typedef int32_t (*pfn_vkCreateComputePipelines)(void *, uint64_t, uint32_t, const uv_VkComputePipelineCreateInfo *, const void *, uint64_t *);
typedef int32_t (*pfn_vkCreateGraphicsPipelines)(void *, uint64_t, uint32_t, const uv_VkGraphicsPipelineCreateInfo *, const void *, uint64_t *);
typedef void (*pfn_vkDestroyPipeline)(void *, uint64_t, const void *);
typedef int32_t (*pfn_vkCreateDescriptorPool)(void *, const uv_VkDescriptorPoolCreateInfo *, const void *, uint64_t *);
typedef void (*pfn_vkDestroyDescriptorPool)(void *, uint64_t, const void *);
typedef int32_t (*pfn_vkAllocateDescriptorSets)(void *, const uv_VkDescriptorSetAllocateInfo *, uint64_t *);
typedef void (*pfn_vkUpdateDescriptorSets)(void *, uint32_t, const uv_VkWriteDescriptorSet *, uint32_t, const void *);
typedef int32_t (*pfn_vkCreateCommandPool)(void *, const uv_VkCommandPoolCreateInfo *, const void *, uint64_t *);
typedef void (*pfn_vkDestroyCommandPool)(void *, uint64_t, const void *);
typedef int32_t (*pfn_vkAllocateCommandBuffers)(void *, const uv_VkCommandBufferAllocateInfo *, void **);
typedef int32_t (*pfn_vkResetCommandBuffer)(void *, uint32_t);
typedef int32_t (*pfn_vkBeginCommandBuffer)(void *, const uv_VkCommandBufferBeginInfo *);
typedef int32_t (*pfn_vkEndCommandBuffer)(void *);
typedef void (*pfn_vkCmdBindPipeline)(void *, int32_t, uint64_t);
typedef void (*pfn_vkCmdBindDescriptorSets)(void *, int32_t, uint64_t, uint32_t, uint32_t, const uint64_t *, uint32_t, const uint32_t *);
typedef void (*pfn_vkCmdPushConstants)(void *, uint64_t, uint32_t, uint32_t, uint32_t, const void *);
typedef void (*pfn_vkCmdDispatch)(void *, uint32_t, uint32_t, uint32_t);
typedef void (*pfn_vkCmdPipelineBarrier)(void *, uint32_t, uint32_t, uint32_t, uint32_t, const uv_VkMemoryBarrier *, uint32_t, const void *, uint32_t, const void *);
typedef void (*pfn_vkCmdBeginRenderPass)(void *, const uv_VkRenderPassBeginInfo *, int32_t);
typedef void (*pfn_vkCmdEndRenderPass)(void *);
typedef void (*pfn_vkCmdDraw)(void *, uint32_t, uint32_t, uint32_t, uint32_t);
typedef int32_t (*pfn_vkCreateFence)(void *, const uv_VkFenceCreateInfo *, const void *, uint64_t *);
typedef void (*pfn_vkDestroyFence)(void *, uint64_t, const void *);
typedef int32_t (*pfn_vkResetFences)(void *, uint32_t, const uint64_t *);
typedef int32_t (*pfn_vkWaitForFences)(void *, uint32_t, const uint64_t *, uint32_t, uint64_t);
typedef int32_t (*pfn_vkQueueSubmit)(void *, uint32_t, const uv_VkSubmitInfo *, uint64_t);
typedef int32_t (*pfn_vkQueueWaitIdle)(void *);
typedef int32_t (*pfn_vkDeviceWaitIdle)(void *);

typedef uint64_t (*pfn_vkGetBufferDeviceAddress)(void *, const uv_VkBufferDeviceAddressInfo *);
typedef void (*pfn_vkGetAsBuildSizesKHR)(void *, int32_t, const uv_VkAsBuildGeomInfo *, const uint32_t *, uv_VkAsBuildSizesInfo *);
typedef int32_t (*pfn_vkCreateAsKHR)(void *, const uv_VkAsCreateInfo *, const void *, uint64_t *);
typedef void (*pfn_vkDestroyAsKHR)(void *, uint64_t, const void *);
typedef uint64_t (*pfn_vkGetAsAddrKHR)(void *, const uv_VkAsDeviceAddressInfo *);
typedef void (*pfn_vkCmdBuildAsKHR)(void *, uint32_t, const uv_VkAsBuildGeomInfo *, const uv_VkAsBuildRangeInfo *const *);

typedef struct {
    void *lib;
    pfn_vkCreateInstance vkCreateInstance;
    pfn_vkDestroyInstance vkDestroyInstance;
    pfn_vkEnumeratePhysicalDevices vkEnumeratePhysicalDevices;
    pfn_vkGetPhysicalDeviceProperties vkGetPhysicalDeviceProperties;
    pfn_vkEnumerateDeviceExtensionProperties vkEnumerateDeviceExtensionProperties;
    pfn_vkGetPhysicalDeviceFeatures2 vkGetPhysicalDeviceFeatures2;
    pfn_vkGetPhysicalDeviceQueueFamilyProperties vkGetPhysicalDeviceQueueFamilyProperties;
    pfn_vkGetPhysicalDeviceMemoryProperties vkGetPhysicalDeviceMemoryProperties;
    pfn_vkCreateDevice vkCreateDevice;
    pfn_vkDestroyDevice vkDestroyDevice;
    pfn_vkGetDeviceQueue vkGetDeviceQueue;
    pfn_vkGetDeviceProcAddr vkGetDeviceProcAddr;
    pfn_vkCreateBuffer vkCreateBuffer;
    pfn_vkDestroyBuffer vkDestroyBuffer;
    pfn_vkGetBufferMemoryRequirements vkGetBufferMemoryRequirements;
    pfn_vkAllocateMemory vkAllocateMemory;
    pfn_vkFreeMemory vkFreeMemory;
    pfn_vkBindBufferMemory vkBindBufferMemory;
    pfn_vkMapMemory vkMapMemory;
    pfn_vkUnmapMemory vkUnmapMemory;
    pfn_vkCreateImage vkCreateImage;
    pfn_vkDestroyImage vkDestroyImage;
    pfn_vkGetImageMemoryRequirements vkGetImageMemoryRequirements;
    pfn_vkBindImageMemory vkBindImageMemory;
    pfn_vkCreateImageView vkCreateImageView;
    pfn_vkDestroyImageView vkDestroyImageView;
    pfn_vkCreateRenderPass vkCreateRenderPass;
    pfn_vkDestroyRenderPass vkDestroyRenderPass;
    pfn_vkCreateFramebuffer vkCreateFramebuffer;
    pfn_vkDestroyFramebuffer vkDestroyFramebuffer;
    pfn_vkCreateDescriptorSetLayout vkCreateDescriptorSetLayout;
    pfn_vkDestroyDescriptorSetLayout vkDestroyDescriptorSetLayout;
    pfn_vkCreatePipelineLayout vkCreatePipelineLayout;
    pfn_vkDestroyPipelineLayout vkDestroyPipelineLayout;
    pfn_vkCreateShaderModule vkCreateShaderModule;
    pfn_vkDestroyShaderModule vkDestroyShaderModule;
    pfn_vkCreateComputePipelines vkCreateComputePipelines;
    pfn_vkCreateGraphicsPipelines vkCreateGraphicsPipelines;
    pfn_vkDestroyPipeline vkDestroyPipeline;
    pfn_vkCreateDescriptorPool vkCreateDescriptorPool;
    pfn_vkDestroyDescriptorPool vkDestroyDescriptorPool;
    pfn_vkAllocateDescriptorSets vkAllocateDescriptorSets;
    pfn_vkUpdateDescriptorSets vkUpdateDescriptorSets;
    pfn_vkCreateCommandPool vkCreateCommandPool;
    pfn_vkDestroyCommandPool vkDestroyCommandPool;
    pfn_vkAllocateCommandBuffers vkAllocateCommandBuffers;
    pfn_vkResetCommandBuffer vkResetCommandBuffer;
    pfn_vkBeginCommandBuffer vkBeginCommandBuffer;
    pfn_vkEndCommandBuffer vkEndCommandBuffer;
    pfn_vkCmdBindPipeline vkCmdBindPipeline;
    pfn_vkCmdBindDescriptorSets vkCmdBindDescriptorSets;
    pfn_vkCmdPushConstants vkCmdPushConstants;
    pfn_vkCmdDispatch vkCmdDispatch;
    pfn_vkCmdPipelineBarrier vkCmdPipelineBarrier;
    pfn_vkCmdBeginRenderPass vkCmdBeginRenderPass;
    pfn_vkCmdEndRenderPass vkCmdEndRenderPass;
    pfn_vkCmdDraw vkCmdDraw;
    pfn_vkCreateFence vkCreateFence;
    pfn_vkDestroyFence vkDestroyFence;
    pfn_vkResetFences vkResetFences;
    pfn_vkWaitForFences vkWaitForFences;
    pfn_vkQueueSubmit vkQueueSubmit;
    pfn_vkQueueWaitIdle vkQueueWaitIdle;
    pfn_vkDeviceWaitIdle vkDeviceWaitIdle;

    pfn_vkGetBufferDeviceAddress fnBufAddr;
    pfn_vkGetAsBuildSizesKHR fnAsSizes;
    pfn_vkCreateAsKHR fnCreateAs;
    pfn_vkDestroyAsKHR fnDestroyAs;
    pfn_vkGetAsAddrKHR fnAsAddr;
    pfn_vkCmdBuildAsKHR fnCmdBuildAs;

    void *instance;
    void *device;
    void *q_gfx;
    void *q_rt;
    uint32_t q_fam;
    bool shared_queue;
    pthread_mutex_t queue_lock;
    uv_VkPhysicalDeviceMemoryProperties mem_props;

    uint32_t vendor_id;
    uint32_t device_id;
    char dev_name[256];

    /* Headless 3D Rasterizer (Vulkan equivalent of D3D11) */
    bool gfx3d_active;
    uint64_t g3d_img, g3d_mem, g3d_view, g3d_rp, g3d_fb;
    uint64_t g3d_vs, g3d_fs, g3d_pl, g3d_pipe;
    uint64_t g3d_cpool, g3d_fence;
    void *g3d_cmd;

    /* Hardware RT Core BVH Ray-Query */
    bool rt_active;
    uint64_t rt_dsl, rt_pl, rt_sm, rt_pipe, rt_dpool, rt_ds;
    uint64_t rt_cpool, rt_fence;
    void *rt_cmd;
    uint64_t rt_vbuf, rt_vmem, rt_bbuf, rt_bmem, rt_blas;
    uint64_t rt_ibuf, rt_imem, rt_tbuf, rt_tmem, rt_tlas;
    uint64_t rt_obuf, rt_omem;
    void *rt_mapped;

    /* Compute fallback (FMA + VRAM for AMD/non-CUDA) */
    bool comp_active;
    uint64_t cmp_cpool, cmp_fence;
    void *cmp_cmd;
    uint64_t fma_dsl, fma_pl, fma_sm, fma_pipe, fma_dpool, fma_ds;
    uint64_t fma_obuf, fma_omem;
    void *fma_mapped;
    uint64_t vram_dsl, vram_pl, vram_sm, vram_pipe;
    uint32_t rt_wg_count;
    uint32_t fma_blocks;
} vk_engine_t;

static bool vk_load_lib(vk_engine_t *vk, char *err, size_t err_sz) {
    if (vk->lib) return true;
    vk->lib = dlopen("libvulkan.so.1", RTLD_LAZY | RTLD_LOCAL);
    if (!vk->lib) vk->lib = dlopen("libvulkan.so", RTLD_LAZY | RTLD_LOCAL);
    if (!vk->lib) {
        snprintf(err, err_sz, "libvulkan.so.1 not available");
        return false;
    }
#define LOAD_VK(name) vk->name = (pfn_##name)dlsym(vk->lib, #name)
    LOAD_VK(vkCreateInstance);
    LOAD_VK(vkDestroyInstance);
    LOAD_VK(vkEnumeratePhysicalDevices);
    LOAD_VK(vkGetPhysicalDeviceProperties);
    LOAD_VK(vkEnumerateDeviceExtensionProperties);
    LOAD_VK(vkGetPhysicalDeviceFeatures2);
    LOAD_VK(vkGetPhysicalDeviceQueueFamilyProperties);
    LOAD_VK(vkGetPhysicalDeviceMemoryProperties);
    LOAD_VK(vkCreateDevice);
    LOAD_VK(vkDestroyDevice);
    LOAD_VK(vkGetDeviceQueue);
    LOAD_VK(vkGetDeviceProcAddr);
    LOAD_VK(vkCreateBuffer);
    LOAD_VK(vkDestroyBuffer);
    LOAD_VK(vkGetBufferMemoryRequirements);
    LOAD_VK(vkAllocateMemory);
    LOAD_VK(vkFreeMemory);
    LOAD_VK(vkBindBufferMemory);
    LOAD_VK(vkMapMemory);
    LOAD_VK(vkUnmapMemory);
    LOAD_VK(vkCreateImage);
    LOAD_VK(vkDestroyImage);
    LOAD_VK(vkGetImageMemoryRequirements);
    LOAD_VK(vkBindImageMemory);
    LOAD_VK(vkCreateImageView);
    LOAD_VK(vkDestroyImageView);
    LOAD_VK(vkCreateRenderPass);
    LOAD_VK(vkDestroyRenderPass);
    LOAD_VK(vkCreateFramebuffer);
    LOAD_VK(vkDestroyFramebuffer);
    LOAD_VK(vkCreateDescriptorSetLayout);
    LOAD_VK(vkDestroyDescriptorSetLayout);
    LOAD_VK(vkCreatePipelineLayout);
    LOAD_VK(vkDestroyPipelineLayout);
    LOAD_VK(vkCreateShaderModule);
    LOAD_VK(vkDestroyShaderModule);
    LOAD_VK(vkCreateComputePipelines);
    LOAD_VK(vkCreateGraphicsPipelines);
    LOAD_VK(vkDestroyPipeline);
    LOAD_VK(vkCreateDescriptorPool);
    LOAD_VK(vkDestroyDescriptorPool);
    LOAD_VK(vkAllocateDescriptorSets);
    LOAD_VK(vkUpdateDescriptorSets);
    LOAD_VK(vkCreateCommandPool);
    LOAD_VK(vkDestroyCommandPool);
    LOAD_VK(vkAllocateCommandBuffers);
    LOAD_VK(vkResetCommandBuffer);
    LOAD_VK(vkBeginCommandBuffer);
    LOAD_VK(vkEndCommandBuffer);
    LOAD_VK(vkCmdBindPipeline);
    LOAD_VK(vkCmdBindDescriptorSets);
    LOAD_VK(vkCmdPushConstants);
    LOAD_VK(vkCmdDispatch);
    LOAD_VK(vkCmdPipelineBarrier);
    LOAD_VK(vkCmdBeginRenderPass);
    LOAD_VK(vkCmdEndRenderPass);
    LOAD_VK(vkCmdDraw);
    LOAD_VK(vkCreateFence);
    LOAD_VK(vkDestroyFence);
    LOAD_VK(vkResetFences);
    LOAD_VK(vkWaitForFences);
    LOAD_VK(vkQueueSubmit);
    LOAD_VK(vkQueueWaitIdle);
    LOAD_VK(vkDeviceWaitIdle);
#undef LOAD_VK

    if (!vk->vkCreateInstance || !vk->vkEnumeratePhysicalDevices || !vk->vkCreateDevice ||
        !vk->vkGetDeviceProcAddr || !vk->vkCreateComputePipelines || !vk->vkCreateFence) {
        snprintf(err, err_sz, "Required Vulkan 1.2 entrypoints missing");
        return false;
    }
    return true;
}

static bool vk_find_mem_type(const uv_VkPhysicalDeviceMemoryProperties *mp, uint32_t bits, uint32_t props, uint32_t *idx_out) {
    for (uint32_t i = 0; i < mp->memoryTypeCount; i++) {
        if ((bits & (1u << i)) != 0u && (mp->memoryTypes[i].propertyFlags & props) == props) {
            *idx_out = i;
            return true;
        }
    }
    return false;
}

static bool vk_create_buf(vk_engine_t *vk, uint64_t size, uint32_t usage, uint32_t mem_props, bool bda,
                          uint64_t *buf_out, uint64_t *mem_out) {
    *buf_out = 0;
    *mem_out = 0;
    uv_VkBufferCreateInfo bci;
    memset(&bci, 0, sizeof(bci));
    bci.sType = 12;
    bci.size = size;
    bci.usage = usage;
    if (vk->vkCreateBuffer(vk->device, &bci, NULL, buf_out) != VK_SUCCESS) return false;

    uv_VkMemoryRequirements req;
    memset(&req, 0, sizeof(req));
    vk->vkGetBufferMemoryRequirements(vk->device, *buf_out, &req);

    uint32_t mtype = 0;
    if (!vk_find_mem_type(&vk->mem_props, req.memoryTypeBits, mem_props, &mtype)) {
        vk->vkDestroyBuffer(vk->device, *buf_out, NULL);
        *buf_out = 0;
        return false;
    }

    uv_VkMemoryAllocateFlagsInfo fi;
    memset(&fi, 0, sizeof(fi));
    fi.sType = 1000060000;
    fi.flags = bda ? 2u : 0u; /* VK_MEMORY_ALLOCATE_DEVICE_ADDRESS_BIT */

    uv_VkMemoryAllocateInfo ai;
    memset(&ai, 0, sizeof(ai));
    ai.sType = 5;
    ai.pNext = bda ? &fi : NULL;
    ai.allocationSize = req.size;
    ai.memoryTypeIndex = mtype;
    if (vk->vkAllocateMemory(vk->device, &ai, NULL, mem_out) != VK_SUCCESS) {
        vk->vkDestroyBuffer(vk->device, *buf_out, NULL);
        *buf_out = 0;
        return false;
    }
    if (vk->vkBindBufferMemory(vk->device, *buf_out, *mem_out, 0) != VK_SUCCESS) {
        vk->vkFreeMemory(vk->device, *mem_out, NULL);
        vk->vkDestroyBuffer(vk->device, *buf_out, NULL);
        *buf_out = 0;
        *mem_out = 0;
        return false;
    }
    return true;
}

static int32_t vk_submit_and_wait(vk_engine_t *vk, void *queue, void *cmd, uint64_t fence, uint64_t timeout_ns) {
    int32_t rc = vk->vkResetFences(vk->device, 1, &fence);
    if (rc != VK_SUCCESS) return rc;
    uv_VkSubmitInfo si;
    memset(&si, 0, sizeof(si));
    si.sType = 4;
    si.commandBufferCount = 1;
    si.pCommandBuffers = &cmd;
    /* Always serialize vkQueueSubmit across threads: vk_run_fma_pass and gfx3d_thread_fn both use q_gfx. */
    pthread_mutex_lock(&vk->queue_lock);
    rc = vk->vkQueueSubmit(queue, 1, &si, fence);
    pthread_mutex_unlock(&vk->queue_lock);
    if (rc != VK_SUCCESS) return rc;
    rc = vk->vkWaitForFences(vk->device, 1, &fence, 1, timeout_ns);
    if (rc == VK_TIMEOUT) return VK_ERROR_DEVICE_LOST;
    return rc;
}

static void vk_release(vk_engine_t *vk) {
    if (!vk) return;
    vk->gfx3d_active = false;
    vk->rt_active = false;
    vk->comp_active = false;
    if (vk->device) {
        if (vk->vkDeviceWaitIdle) vk->vkDeviceWaitIdle(vk->device);

        if (vk->rt_mapped && vk->rt_omem && vk->vkUnmapMemory) vk->vkUnmapMemory(vk->device, vk->rt_omem);
        vk->rt_mapped = NULL;
        if (vk->fma_mapped && vk->fma_omem && vk->vkUnmapMemory) vk->vkUnmapMemory(vk->device, vk->fma_omem);
        vk->fma_mapped = NULL;

#define DESTROY_OBJ(fn, h) do { if ((h) && vk->fn) { vk->fn(vk->device, (h), NULL); (h) = 0; } } while (0)
        DESTROY_OBJ(vkDestroyFence, vk->g3d_fence);
        DESTROY_OBJ(vkDestroyCommandPool, vk->g3d_cpool);
        vk->g3d_cmd = NULL;
        DESTROY_OBJ(vkDestroyPipeline, vk->g3d_pipe);
        DESTROY_OBJ(vkDestroyPipelineLayout, vk->g3d_pl);
        DESTROY_OBJ(vkDestroyShaderModule, vk->g3d_fs);
        DESTROY_OBJ(vkDestroyShaderModule, vk->g3d_vs);
        DESTROY_OBJ(vkDestroyFramebuffer, vk->g3d_fb);
        DESTROY_OBJ(vkDestroyRenderPass, vk->g3d_rp);
        DESTROY_OBJ(vkDestroyImageView, vk->g3d_view);
        DESTROY_OBJ(vkDestroyImage, vk->g3d_img);
        DESTROY_OBJ(vkFreeMemory, vk->g3d_mem);

        DESTROY_OBJ(vkDestroyFence, vk->rt_fence);
        DESTROY_OBJ(vkDestroyCommandPool, vk->rt_cpool);
        vk->rt_cmd = NULL;
        DESTROY_OBJ(vkDestroyDescriptorPool, vk->rt_dpool);
        vk->rt_ds = 0;
        DESTROY_OBJ(vkDestroyBuffer, vk->rt_obuf);
        DESTROY_OBJ(vkFreeMemory, vk->rt_omem);
        if (vk->rt_tlas && vk->fnDestroyAs) { vk->fnDestroyAs(vk->device, vk->rt_tlas, NULL); vk->rt_tlas = 0; }
        if (vk->rt_blas && vk->fnDestroyAs) { vk->fnDestroyAs(vk->device, vk->rt_blas, NULL); vk->rt_blas = 0; }
        DESTROY_OBJ(vkDestroyBuffer, vk->rt_tbuf);
        DESTROY_OBJ(vkFreeMemory, vk->rt_tmem);
        DESTROY_OBJ(vkDestroyBuffer, vk->rt_ibuf);
        DESTROY_OBJ(vkFreeMemory, vk->rt_imem);
        DESTROY_OBJ(vkDestroyBuffer, vk->rt_bbuf);
        DESTROY_OBJ(vkFreeMemory, vk->rt_bmem);
        DESTROY_OBJ(vkDestroyBuffer, vk->rt_vbuf);
        DESTROY_OBJ(vkFreeMemory, vk->rt_vmem);
        DESTROY_OBJ(vkDestroyPipeline, vk->rt_pipe);
        DESTROY_OBJ(vkDestroyShaderModule, vk->rt_sm);
        DESTROY_OBJ(vkDestroyPipelineLayout, vk->rt_pl);
        DESTROY_OBJ(vkDestroyDescriptorSetLayout, vk->rt_dsl);

        DESTROY_OBJ(vkDestroyFence, vk->cmp_fence);
        DESTROY_OBJ(vkDestroyCommandPool, vk->cmp_cpool);
        vk->cmp_cmd = NULL;
        DESTROY_OBJ(vkDestroyDescriptorPool, vk->fma_dpool);
        DESTROY_OBJ(vkDestroyBuffer, vk->fma_obuf);
        DESTROY_OBJ(vkFreeMemory, vk->fma_omem);
        DESTROY_OBJ(vkDestroyPipeline, vk->fma_pipe);
        DESTROY_OBJ(vkDestroyShaderModule, vk->fma_sm);
        DESTROY_OBJ(vkDestroyPipelineLayout, vk->fma_pl);
        DESTROY_OBJ(vkDestroyDescriptorSetLayout, vk->fma_dsl);

        DESTROY_OBJ(vkDestroyPipeline, vk->vram_pipe);
        DESTROY_OBJ(vkDestroyShaderModule, vk->vram_sm);
        DESTROY_OBJ(vkDestroyPipelineLayout, vk->vram_pl);
        DESTROY_OBJ(vkDestroyDescriptorSetLayout, vk->vram_dsl);
#undef DESTROY_OBJ

        if (vk->vkDestroyDevice) vk->vkDestroyDevice(vk->device, NULL);
        vk->device = NULL;
        vk->q_gfx = NULL;
        vk->q_rt = NULL;
    }
    if (vk->instance && vk->vkDestroyInstance) {
        vk->vkDestroyInstance(vk->instance, NULL);
        vk->instance = NULL;
    }
}

static bool vk_phys_supports_rt(vk_engine_t *vk, void *pdev) {
    uint32_t cnt = 0;
    if (vk->vkEnumerateDeviceExtensionProperties(pdev, NULL, &cnt, NULL) != VK_SUCCESS || cnt == 0) {
        return false;
    }
    uint8_t *buf = (uint8_t *)calloc(cnt, 260);
    if (!buf) return false;
    bool has_dho = false, has_as = false, has_rq = false;
    if (vk->vkEnumerateDeviceExtensionProperties(pdev, NULL, &cnt, buf) == VK_SUCCESS) {
        for (uint32_t i = 0; i < cnt; i++) {
            const char *name = (const char *)(buf + (size_t)i * 260);
            if (strcmp(name, "VK_KHR_deferred_host_operations") == 0) has_dho = true;
            else if (strcmp(name, "VK_KHR_acceleration_structure") == 0) has_as = true;
            else if (strcmp(name, "VK_KHR_ray_query") == 0) has_rq = true;
        }
    }
    free(buf);
    if (!has_dho || !has_as || !has_rq || !vk->vkGetPhysicalDeviceFeatures2) return false;

    uv_VkFeatRQ frq;
    memset(&frq, 0, sizeof(frq));
    frq.sType = 1000348013;
    uv_VkFeatAS fas;
    memset(&fas, 0, sizeof(fas));
    fas.sType = 1000150013;
    fas.pNext = &frq;
    uv_VkFeatBDA fbda;
    memset(&fbda, 0, sizeof(fbda));
    fbda.sType = 1000257000;
    fbda.pNext = &fas;

    struct {
        int32_t sType;
        void *pNext;
        uint32_t features[64];
    } f2;
    memset(&f2, 0, sizeof(f2));
    f2.sType = 1000059000;
    f2.pNext = &fbda;
    vk->vkGetPhysicalDeviceFeatures2(pdev, &f2);
    return fbda.bufferDeviceAddress != 0 && fas.accelerationStructure != 0 && frq.rayQuery != 0;
}

static bool vk_init_3d_raster(vk_engine_t *vk) {
    if (!vk->vkCreateImage || !vk->vkCreateImageView || !vk->vkCreateRenderPass ||
        !vk->vkCreateFramebuffer || !vk->vkCreateGraphicsPipelines) {
        return false;
    }

    const uint32_t dim3d = uv_vk_3d_dim();
    uv_VkImageCreateInfo ici;
    memset(&ici, 0, sizeof(ici));
    ici.sType = 14;
    ici.imageType = 1; /* 2D */
    ici.format = 37;   /* VK_FORMAT_R8G8B8A8_UNORM */
    ici.extent[0] = dim3d;
    ici.extent[1] = dim3d;
    ici.extent[2] = 1;
    ici.mipLevels = 1;
    ici.arrayLayers = 1;
    ici.samples = 1;
    ici.tiling = 0; /* OPTIMAL */
    ici.usage = 0x10u; /* COLOR_ATTACHMENT_BIT */
    if (vk->vkCreateImage(vk->device, &ici, NULL, &vk->g3d_img) != VK_SUCCESS) return false;

    uv_VkMemoryRequirements req;
    memset(&req, 0, sizeof(req));
    vk->vkGetImageMemoryRequirements(vk->device, vk->g3d_img, &req);
    uint32_t mtype = 0;
    if (!vk_find_mem_type(&vk->mem_props, req.memoryTypeBits, 0x01u, &mtype)) return false;

    uv_VkMemoryAllocateInfo ai;
    memset(&ai, 0, sizeof(ai));
    ai.sType = 5;
    ai.allocationSize = req.size;
    ai.memoryTypeIndex = mtype;
    if (vk->vkAllocateMemory(vk->device, &ai, NULL, &vk->g3d_mem) != VK_SUCCESS) return false;
    if (vk->vkBindImageMemory(vk->device, vk->g3d_img, vk->g3d_mem, 0) != VK_SUCCESS) return false;

    uv_VkImageViewCreateInfo ivci;
    memset(&ivci, 0, sizeof(ivci));
    ivci.sType = 15;
    ivci.image = vk->g3d_img;
    ivci.viewType = 1; /* 2D */
    ivci.format = 37;
    ivci.aspectMask = 1; /* COLOR */
    ivci.levelCount = 1;
    ivci.layerCount = 1;
    if (vk->vkCreateImageView(vk->device, &ivci, NULL, &vk->g3d_view) != VK_SUCCESS) return false;

    uv_VkAttachmentDescription att;
    memset(&att, 0, sizeof(att));
    att.format = 37;
    att.samples = 1;
    att.loadOp = 1; /* CLEAR */
    att.storeOp = 0; /* STORE */
    att.stencilLoadOp = 2; /* DONT_CARE */
    att.stencilStoreOp = 1; /* DONT_CARE */
    att.initialLayout = 0; /* UNDEFINED */
    att.finalLayout = 2;   /* COLOR_ATTACHMENT_OPTIMAL */

    uv_VkAttachmentReference cref = { 0, 2 };
    uv_VkSubpassDescription sub;
    memset(&sub, 0, sizeof(sub));
    sub.pipelineBindPoint = 0; /* GRAPHICS */
    sub.colorAttachmentCount = 1;
    sub.pColorAttachments = &cref;

    uv_VkRenderPassCreateInfo rpci;
    memset(&rpci, 0, sizeof(rpci));
    rpci.sType = 38;
    rpci.attachmentCount = 1;
    rpci.pAttachments = &att;
    rpci.subpassCount = 1;
    rpci.pSubpasses = &sub;
    if (vk->vkCreateRenderPass(vk->device, &rpci, NULL, &vk->g3d_rp) != VK_SUCCESS) return false;

    uv_VkFramebufferCreateInfo fbci;
    memset(&fbci, 0, sizeof(fbci));
    fbci.sType = 37;
    fbci.renderPass = vk->g3d_rp;
    fbci.attachmentCount = 1;
    fbci.pAttachments = &vk->g3d_view;
    fbci.width = dim3d;
    fbci.height = dim3d;
    fbci.layers = 1;
    if (vk->vkCreateFramebuffer(vk->device, &fbci, NULL, &vk->g3d_fb) != VK_SUCCESS) return false;

    uv_VkShaderModuleCreateInfo sm_vs;
    memset(&sm_vs, 0, sizeof(sm_vs));
    sm_vs.sType = 16;
    sm_vs.codeSize = UV_SPV_VS3D_BYTES;
    sm_vs.pCode = UV_SPV_VS3D;
    if (vk->vkCreateShaderModule(vk->device, &sm_vs, NULL, &vk->g3d_vs) != VK_SUCCESS) return false;

    uv_VkShaderModuleCreateInfo sm_fs;
    memset(&sm_fs, 0, sizeof(sm_fs));
    sm_fs.sType = 16;
    sm_fs.codeSize = UV_SPV_FS3D_BYTES;
    sm_fs.pCode = UV_SPV_FS3D;
    if (vk->vkCreateShaderModule(vk->device, &sm_fs, NULL, &vk->g3d_fs) != VK_SUCCESS) return false;

    uv_VkPipelineLayoutCreateInfo plci;
    memset(&plci, 0, sizeof(plci));
    plci.sType = 30;
    if (vk->vkCreatePipelineLayout(vk->device, &plci, NULL, &vk->g3d_pl) != VK_SUCCESS) return false;

    uv_VkPipelineShaderStageCreateInfo stages[2];
    memset(stages, 0, sizeof(stages));
    stages[0].sType = 18; stages[0].stage = 0x01u; stages[0].module = vk->g3d_vs; stages[0].pName = "main";
    stages[1].sType = 18; stages[1].stage = 0x10u; stages[1].module = vk->g3d_fs; stages[1].pName = "main";

    uv_VkPipelineVertexInputStateCreateInfo vi;
    memset(&vi, 0, sizeof(vi));
    vi.sType = 19;
    uv_VkPipelineInputAssemblyStateCreateInfo ia;
    memset(&ia, 0, sizeof(ia));
    ia.sType = 20;
    ia.topology = 3; /* TRIANGLE_LIST */

    uv_VkViewport vp = { 0.0f, 0.0f, (float)dim3d, (float)dim3d, 0.0f, 1.0f };
    uv_VkRect2D sc = { { 0, 0 }, { dim3d, dim3d } };
    uv_VkPipelineViewportStateCreateInfo vps;
    memset(&vps, 0, sizeof(vps));
    vps.sType = 22; vps.viewportCount = 1; vps.pViewports = &vp; vps.scissorCount = 1; vps.pScissors = &sc;

    uv_VkPipelineRasterizationStateCreateInfo rs;
    memset(&rs, 0, sizeof(rs));
    rs.sType = 23; rs.lineWidth = 1.0f;

    uv_VkPipelineMultisampleStateCreateInfo ms;
    memset(&ms, 0, sizeof(ms));
    ms.sType = 24; ms.rasterizationSamples = 1;

    uv_VkPipelineColorBlendAttachmentState cba;
    memset(&cba, 0, sizeof(cba));
    cba.colorWriteMask = 0x0Fu;
    uv_VkPipelineColorBlendStateCreateInfo cb;
    memset(&cb, 0, sizeof(cb));
    cb.sType = 26; cb.attachmentCount = 1; cb.pAttachments = &cba;

    uv_VkGraphicsPipelineCreateInfo gpci;
    memset(&gpci, 0, sizeof(gpci));
    gpci.sType = 28;
    gpci.stageCount = 2;
    gpci.pStages = stages;
    gpci.pVertexInputState = &vi;
    gpci.pInputAssemblyState = &ia;
    gpci.pViewportState = &vps;
    gpci.pRasterizationState = &rs;
    gpci.pMultisampleState = &ms;
    gpci.pColorBlendState = &cb;
    gpci.layout = vk->g3d_pl;
    gpci.renderPass = vk->g3d_rp;
    gpci.basePipelineIndex = -1;
    if (vk->vkCreateGraphicsPipelines(vk->device, 0, 1, &gpci, NULL, &vk->g3d_pipe) != VK_SUCCESS) return false;

    uv_VkCommandPoolCreateInfo cpci;
    memset(&cpci, 0, sizeof(cpci));
    cpci.sType = 39;
    cpci.flags = 2;
    cpci.queueFamilyIndex = vk->q_fam;
    if (vk->vkCreateCommandPool(vk->device, &cpci, NULL, &vk->g3d_cpool) != VK_SUCCESS) return false;

    uv_VkCommandBufferAllocateInfo cbai;
    memset(&cbai, 0, sizeof(cbai));
    cbai.sType = 40;
    cbai.commandPool = vk->g3d_cpool;
    cbai.commandBufferCount = 1;
    if (vk->vkAllocateCommandBuffers(vk->device, &cbai, &vk->g3d_cmd) != VK_SUCCESS) return false;

    uv_VkCommandBufferBeginInfo bi;
    memset(&bi, 0, sizeof(bi));
    bi.sType = 42;
    if (vk->vkBeginCommandBuffer(vk->g3d_cmd, &bi) != VK_SUCCESS) return false;
    float clear_rgba[4] = { 0.04f, 0.06f, 0.10f, 1.0f };
    uv_VkRenderPassBeginInfo rpbi;
    memset(&rpbi, 0, sizeof(rpbi));
    rpbi.sType = 43;
    rpbi.renderPass = vk->g3d_rp;
    rpbi.framebuffer = vk->g3d_fb;
    rpbi.renderArea.extent[0] = dim3d;
    rpbi.renderArea.extent[1] = dim3d;
    rpbi.clearValueCount = 1;
    rpbi.pClearValues = clear_rgba;
    vk->vkCmdBeginRenderPass(vk->g3d_cmd, &rpbi, 0);
    vk->vkCmdBindPipeline(vk->g3d_cmd, 0, vk->g3d_pipe);
    for (int i = 0; i < 12; i++) {
        vk->vkCmdDraw(vk->g3d_cmd, 3, 1, 0, 0);
    }
    vk->vkCmdEndRenderPass(vk->g3d_cmd);
    if (vk->vkEndCommandBuffer(vk->g3d_cmd) != VK_SUCCESS) return false;

    uv_VkFenceCreateInfo fci;
    memset(&fci, 0, sizeof(fci));
    fci.sType = 8;
    if (vk->vkCreateFence(vk->device, &fci, NULL, &vk->g3d_fence) != VK_SUCCESS) return false;

    vk->gfx3d_active = true;
    return true;
}

static bool vk_init_rt_core(vk_engine_t *vk) {
    vk->fnBufAddr = (pfn_vkGetBufferDeviceAddress)vk->vkGetDeviceProcAddr(vk->device, "vkGetBufferDeviceAddress");
    vk->fnAsSizes = (pfn_vkGetAsBuildSizesKHR)vk->vkGetDeviceProcAddr(vk->device, "vkGetAccelerationStructureBuildSizesKHR");
    vk->fnCreateAs = (pfn_vkCreateAsKHR)vk->vkGetDeviceProcAddr(vk->device, "vkCreateAccelerationStructureKHR");
    vk->fnDestroyAs = (pfn_vkDestroyAsKHR)vk->vkGetDeviceProcAddr(vk->device, "vkDestroyAccelerationStructureKHR");
    vk->fnAsAddr = (pfn_vkGetAsAddrKHR)vk->vkGetDeviceProcAddr(vk->device, "vkGetAccelerationStructureDeviceAddressKHR");
    vk->fnCmdBuildAs = (pfn_vkCmdBuildAsKHR)vk->vkGetDeviceProcAddr(vk->device, "vkCmdBuildAccelerationStructuresKHR");
    if (!vk->fnBufAddr || !vk->fnAsSizes || !vk->fnCreateAs || !vk->fnDestroyAs || !vk->fnAsAddr || !vk->fnCmdBuildAs) {
        return false;
    }

    uv_VkDescriptorSetLayoutBinding binds[2];
    memset(binds, 0, sizeof(binds));
    binds[0].binding = 0; binds[0].descriptorType = 1000150000; binds[0].descriptorCount = 1; binds[0].stageFlags = 0x20u;
    binds[1].binding = 1; binds[1].descriptorType = 7;          binds[1].descriptorCount = 1; binds[1].stageFlags = 0x20u;

    uv_VkDescriptorSetLayoutCreateInfo dslci;
    memset(&dslci, 0, sizeof(dslci));
    dslci.sType = 32; dslci.bindingCount = 2; dslci.pBindings = binds;
    if (vk->vkCreateDescriptorSetLayout(vk->device, &dslci, NULL, &vk->rt_dsl) != VK_SUCCESS) return false;

    uv_VkPipelineLayoutCreateInfo plci;
    memset(&plci, 0, sizeof(plci));
    plci.sType = 30; plci.setLayoutCount = 1; plci.pSetLayouts = &vk->rt_dsl;
    if (vk->vkCreatePipelineLayout(vk->device, &plci, NULL, &vk->rt_pl) != VK_SUCCESS) return false;

    uv_VkShaderModuleCreateInfo smci;
    memset(&smci, 0, sizeof(smci));
    smci.sType = 16; smci.codeSize = UV_SPV_RT_RAYQUERY_BYTES; smci.pCode = UV_SPV_RT_RAYQUERY;
    if (vk->vkCreateShaderModule(vk->device, &smci, NULL, &vk->rt_sm) != VK_SUCCESS) return false;

    uv_VkComputePipelineCreateInfo cpci;
    memset(&cpci, 0, sizeof(cpci));
    cpci.sType = 29;
    cpci.stage.sType = 18; cpci.stage.stage = 0x20u; cpci.stage.module = vk->rt_sm; cpci.stage.pName = "main";
    cpci.layout = vk->rt_pl;
    cpci.basePipelineIndex = -1;
    if (vk->vkCreateComputePipelines(vk->device, 0, 1, &cpci, NULL, &vk->rt_pipe) != VK_SUCCESS) return false;

    /* Build 4-layer 32x32x2 = 8,192-triangle 3D mesh for hardware BVH traversal */
    const int layers = 4, gridN = 32;
    const uint32_t tri_count = (uint32_t)(layers * gridN * gridN * 2);
    const size_t vert_bytes = (size_t)tri_count * 9 * sizeof(float);
    float *verts = (float *)malloc(vert_bytes);
    if (!verts) return false;
    size_t vi = 0;
    for (int l = 0; l < layers; l++) {
        float z = -0.25f * (float)l;
        float ox = 0.007f * (float)l;
        float oy = 0.005f * (float)l;
        for (int gy = 0; gy < gridN; gy++) {
            for (int gx = 0; gx < gridN; gx++) {
                float x0 = ox + ((float)gx / (float)gridN);
                float x1 = ox + ((float)(gx + 1) / (float)gridN);
                float y0 = oy + ((float)gy / (float)gridN);
                float y1 = oy + ((float)(gy + 1) / (float)gridN);
                verts[vi++] = x0; verts[vi++] = y0; verts[vi++] = z;
                verts[vi++] = x1; verts[vi++] = y0; verts[vi++] = z;
                verts[vi++] = x1; verts[vi++] = y1; verts[vi++] = z;
                verts[vi++] = x0; verts[vi++] = y0; verts[vi++] = z;
                verts[vi++] = x1; verts[vi++] = y1; verts[vi++] = z;
                verts[vi++] = x0; verts[vi++] = y1; verts[vi++] = z;
            }
        }
    }

    bool ok = vk_create_buf(vk, vert_bytes, 0x20000u | 0x80000u, 0x06u, true, &vk->rt_vbuf, &vk->rt_vmem);
    if (ok) {
        void *pmap = NULL;
        if (vk->vkMapMemory(vk->device, vk->rt_vmem, 0, vert_bytes, 0, &pmap) == VK_SUCCESS && pmap) {
            memcpy(pmap, verts, vert_bytes);
            vk->vkUnmapMemory(vk->device, vk->rt_vmem);
        } else {
            ok = false;
        }
    }
    free(verts);
    if (!ok) return false;

    uv_VkBufferDeviceAddressInfo bai = { 1000244001, NULL, vk->rt_vbuf };
    uint64_t vert_addr = vk->fnBufAddr(vk->device, &bai);

    uv_VkCommandPoolCreateInfo pool_ci;
    memset(&pool_ci, 0, sizeof(pool_ci));
    pool_ci.sType = 39; pool_ci.flags = 2; pool_ci.queueFamilyIndex = vk->q_fam;
    if (vk->vkCreateCommandPool(vk->device, &pool_ci, NULL, &vk->rt_cpool) != VK_SUCCESS) return false;

    uv_VkCommandBufferAllocateInfo cbai;
    memset(&cbai, 0, sizeof(cbai));
    cbai.sType = 40; cbai.commandPool = vk->rt_cpool; cbai.commandBufferCount = 1;
    void *build_cmd = NULL;
    if (vk->vkAllocateCommandBuffers(vk->device, &cbai, &build_cmd) != VK_SUCCESS) return false;

    uv_VkFenceCreateInfo fci;
    memset(&fci, 0, sizeof(fci));
    fci.sType = 8;
    if (vk->vkCreateFence(vk->device, &fci, NULL, &vk->rt_fence) != VK_SUCCESS) return false;

    /* BLAS build */
    uv_VkAsGeometry bgeom;
    memset(&bgeom, 0, sizeof(bgeom));
    bgeom.sType = 1000150006; bgeom.geometryType = 0; bgeom.flags = 1;
    bgeom.geometry.triangles.sType = 1000150005;
    bgeom.geometry.triangles.vertexFormat = 106; /* VK_FORMAT_R32G32B32_SFLOAT */
    bgeom.geometry.triangles.vertexData = vert_addr;
    bgeom.geometry.triangles.vertexStride = 12;
    bgeom.geometry.triangles.maxVertex = tri_count * 3u - 1u;
    bgeom.geometry.triangles.indexType = 1000165000; /* NONE_KHR */

    uv_VkAsBuildGeomInfo bbuild;
    memset(&bbuild, 0, sizeof(bbuild));
    bbuild.sType = 1000150000; bbuild.type = 1; bbuild.flags = 4; bbuild.geometryCount = 1; bbuild.pGeometries = &bgeom;
    uv_VkAsBuildSizesInfo bsizes;
    memset(&bsizes, 0, sizeof(bsizes));
    bsizes.sType = 1000150020;
    vk->fnAsSizes(vk->device, 1, &bbuild, &tri_count, &bsizes); /* 1 = VK_ACCELERATION_STRUCTURE_BUILD_TYPE_DEVICE_KHR */

    uint64_t bscr_buf = 0, bscr_mem = 0;
    if (!vk_create_buf(vk, bsizes.accelerationStructureSize, 0x100000u | 0x20000u, 0x01u, true, &vk->rt_bbuf, &vk->rt_bmem) ||
        !vk_create_buf(vk, bsizes.buildScratchSize + 512ULL, 0x20u | 0x20000u, 0x01u, true, &bscr_buf, &bscr_mem)) {
        if (bscr_buf) vk->vkDestroyBuffer(vk->device, bscr_buf, NULL);
        if (bscr_mem) vk->vkFreeMemory(vk->device, bscr_mem, NULL);
        return false;
    }
    bai.buffer = bscr_buf;
    bbuild.scratchData = (vk->fnBufAddr(vk->device, &bai) + 255ULL) & ~255ULL;

    uv_VkAsCreateInfo bci;
    memset(&bci, 0, sizeof(bci));
    bci.sType = 1000150017; bci.buffer = vk->rt_bbuf; bci.size = bsizes.accelerationStructureSize; bci.type = 1;
    if (vk->fnCreateAs(vk->device, &bci, NULL, &vk->rt_blas) != VK_SUCCESS) {
        vk->vkDestroyBuffer(vk->device, bscr_buf, NULL);
        vk->vkFreeMemory(vk->device, bscr_mem, NULL);
        return false;
    }
    bbuild.dstAccelerationStructure = vk->rt_blas;

    uv_VkCommandBufferBeginInfo bi_once;
    memset(&bi_once, 0, sizeof(bi_once));
    bi_once.sType = 42; bi_once.flags = 1;
    vk->vkBeginCommandBuffer(build_cmd, &bi_once);
    uv_VkAsBuildRangeInfo brng = { tri_count, 0, 0, 0 };
    const uv_VkAsBuildRangeInfo *p_brng = &brng;
    vk->fnCmdBuildAs(build_cmd, 1, &bbuild, &p_brng);
    vk->vkEndCommandBuffer(build_cmd);
    int32_t rc = vk_submit_and_wait(vk, vk->q_rt, build_cmd, vk->rt_fence, 5000000000ULL);
    vk->vkDestroyBuffer(vk->device, bscr_buf, NULL);
    vk->vkFreeMemory(vk->device, bscr_mem, NULL);
    if (rc != VK_SUCCESS) return false;

    /* TLAS build */
    uv_VkAsDeviceAddressInfo aai = { 1000150002, NULL, vk->rt_blas };
    uint64_t blas_addr = vk->fnAsAddr(vk->device, &aai);
    uv_VkAsInstance inst;
    memset(&inst, 0, sizeof(inst));
    inst.matrix[0][0] = 1.0f; inst.matrix[1][1] = 1.0f; inst.matrix[2][2] = 1.0f;
    inst.instanceCustomIndexAndMask = (0xFFu << 24);
    inst.sbtOffsetAndFlags = (1u << 24);
    inst.accelerationStructureReference = blas_addr;

    if (!vk_create_buf(vk, sizeof(inst), 0x20000u | 0x80000u, 0x06u, true, &vk->rt_ibuf, &vk->rt_imem)) return false;
    void *imap = NULL;
    if (vk->vkMapMemory(vk->device, vk->rt_imem, 0, sizeof(inst), 0, &imap) != VK_SUCCESS || !imap) return false;
    memcpy(imap, &inst, sizeof(inst));
    vk->vkUnmapMemory(vk->device, vk->rt_imem);

    bai.buffer = vk->rt_ibuf;
    uint64_t inst_addr = vk->fnBufAddr(vk->device, &bai);

    uv_VkAsGeometry tgeom;
    memset(&tgeom, 0, sizeof(tgeom));
    tgeom.sType = 1000150006; tgeom.geometryType = 2; tgeom.flags = 1;
    tgeom.geometry.instances.sType = 1000150004;
    tgeom.geometry.instances.data = inst_addr;

    uv_VkAsBuildGeomInfo tbuild;
    memset(&tbuild, 0, sizeof(tbuild));
    tbuild.sType = 1000150000; tbuild.type = 0; tbuild.flags = 4; tbuild.geometryCount = 1; tbuild.pGeometries = &tgeom;
    uint32_t one = 1;
    uv_VkAsBuildSizesInfo tsizes;
    memset(&tsizes, 0, sizeof(tsizes));
    tsizes.sType = 1000150020;
    vk->fnAsSizes(vk->device, 1, &tbuild, &one, &tsizes); /* 1 = VK_ACCELERATION_STRUCTURE_BUILD_TYPE_DEVICE_KHR */

    uint64_t tscr_buf = 0, tscr_mem = 0;
    if (!vk_create_buf(vk, tsizes.accelerationStructureSize, 0x100000u | 0x20000u, 0x01u, true, &vk->rt_tbuf, &vk->rt_tmem) ||
        !vk_create_buf(vk, tsizes.buildScratchSize + 512ULL, 0x20u | 0x20000u, 0x01u, true, &tscr_buf, &tscr_mem)) {
        if (tscr_buf) vk->vkDestroyBuffer(vk->device, tscr_buf, NULL);
        if (tscr_mem) vk->vkFreeMemory(vk->device, tscr_mem, NULL);
        return false;
    }
    bai.buffer = tscr_buf;
    tbuild.scratchData = (vk->fnBufAddr(vk->device, &bai) + 255ULL) & ~255ULL;

    uv_VkAsCreateInfo tci;
    memset(&tci, 0, sizeof(tci));
    tci.sType = 1000150017; tci.buffer = vk->rt_tbuf; tci.size = tsizes.accelerationStructureSize; tci.type = 0;
    if (vk->fnCreateAs(vk->device, &tci, NULL, &vk->rt_tlas) != VK_SUCCESS) {
        vk->vkDestroyBuffer(vk->device, tscr_buf, NULL);
        vk->vkFreeMemory(vk->device, tscr_mem, NULL);
        return false;
    }
    tbuild.dstAccelerationStructure = vk->rt_tlas;

    vk->vkBeginCommandBuffer(build_cmd, &bi_once);
    uv_VkAsBuildRangeInfo trng = { 1, 0, 0, 0 };
    const uv_VkAsBuildRangeInfo *p_trng = &trng;
    vk->fnCmdBuildAs(build_cmd, 1, &tbuild, &p_trng);
    vk->vkEndCommandBuffer(build_cmd);
    rc = vk_submit_and_wait(vk, vk->q_rt, build_cmd, vk->rt_fence, 5000000000ULL);
    vk->vkDestroyBuffer(vk->device, tscr_buf, NULL);
    vk->vkFreeMemory(vk->device, tscr_mem, NULL);
    if (rc != VK_SUCCESS) return false;

    vk->rt_wg_count = uv_vk_rt_wg_count();
    uint32_t rt_threads = vk->rt_wg_count * VK_RT_WG_SIZE;
    uint64_t out_bytes = (uint64_t)rt_threads * 4ULL;
    if (!vk_create_buf(vk, out_bytes, 0x20u, 0x06u, false, &vk->rt_obuf, &vk->rt_omem)) return false;
    if (vk->vkMapMemory(vk->device, vk->rt_omem, 0, out_bytes, 0, &vk->rt_mapped) != VK_SUCCESS || !vk->rt_mapped) return false;

    uv_VkDescriptorPoolSize psizes[2] = { { 1000150000, 1 }, { 7, 1 } };
    uv_VkDescriptorPoolCreateInfo dpci;
    memset(&dpci, 0, sizeof(dpci));
    dpci.sType = 33; dpci.maxSets = 1; dpci.poolSizeCount = 2; dpci.pPoolSizes = psizes;
    if (vk->vkCreateDescriptorPool(vk->device, &dpci, NULL, &vk->rt_dpool) != VK_SUCCESS) return false;

    uv_VkDescriptorSetAllocateInfo dsai;
    memset(&dsai, 0, sizeof(dsai));
    dsai.sType = 34; dsai.descriptorPool = vk->rt_dpool; dsai.descriptorSetCount = 1; dsai.pSetLayouts = &vk->rt_dsl;
    if (vk->vkAllocateDescriptorSets(vk->device, &dsai, &vk->rt_ds) != VK_SUCCESS) return false;

    uv_VkWriteDescriptorSetAS was = { 1000150007, NULL, 1, &vk->rt_tlas };
    uv_VkDescriptorBufferInfo dbi = { vk->rt_obuf, 0, out_bytes };
    uv_VkWriteDescriptorSet wr[2];
    memset(wr, 0, sizeof(wr));
    wr[0].sType = 35; wr[0].pNext = &was; wr[0].dstSet = vk->rt_ds; wr[0].dstBinding = 0; wr[0].descriptorCount = 1; wr[0].descriptorType = 1000150000;
    wr[1].sType = 35; wr[1].dstSet = vk->rt_ds; wr[1].dstBinding = 1; wr[1].descriptorCount = 1; wr[1].descriptorType = 7; wr[1].pBufferInfo = &dbi;
    vk->vkUpdateDescriptorSets(vk->device, 2, wr, 0, NULL);

    if (vk->vkAllocateCommandBuffers(vk->device, &cbai, &vk->rt_cmd) != VK_SUCCESS) return false;
    uv_VkCommandBufferBeginInfo bi_reuse;
    memset(&bi_reuse, 0, sizeof(bi_reuse));
    bi_reuse.sType = 42;
    if (vk->vkBeginCommandBuffer(vk->rt_cmd, &bi_reuse) != VK_SUCCESS) return false;
    vk->vkCmdBindPipeline(vk->rt_cmd, 1, vk->rt_pipe);
    vk->vkCmdBindDescriptorSets(vk->rt_cmd, 1, vk->rt_pl, 0, 1, &vk->rt_ds, 0, NULL);
    vk->vkCmdDispatch(vk->rt_cmd, vk->rt_wg_count, 1, 1);
    if (vk->vkEndCommandBuffer(vk->rt_cmd) != VK_SUCCESS) return false;

    vk->rt_active = true;
    return true;
}

static bool vk_init_compute_fallback(vk_engine_t *vk) {
    uv_VkCommandPoolCreateInfo pool_ci;
    memset(&pool_ci, 0, sizeof(pool_ci));
    pool_ci.sType = 39; pool_ci.flags = 2; pool_ci.queueFamilyIndex = vk->q_fam;
    if (vk->vkCreateCommandPool(vk->device, &pool_ci, NULL, &vk->cmp_cpool) != VK_SUCCESS) return false;
    uv_VkCommandBufferAllocateInfo cbai;
    memset(&cbai, 0, sizeof(cbai));
    cbai.sType = 40; cbai.commandPool = vk->cmp_cpool; cbai.commandBufferCount = 1;
    if (vk->vkAllocateCommandBuffers(vk->device, &cbai, &vk->cmp_cmd) != VK_SUCCESS) return false;
    uv_VkFenceCreateInfo fci;
    memset(&fci, 0, sizeof(fci));
    fci.sType = 8;
    if (vk->vkCreateFence(vk->device, &fci, NULL, &vk->cmp_fence) != VK_SUCCESS) return false;

    /* FMA compute pipeline */
    uv_VkDescriptorSetLayoutBinding b0 = { 0, 7, 1, 0x20u, NULL };
    uv_VkDescriptorSetLayoutCreateInfo dslci;
    memset(&dslci, 0, sizeof(dslci));
    dslci.sType = 32; dslci.bindingCount = 1; dslci.pBindings = &b0;
    if (vk->vkCreateDescriptorSetLayout(vk->device, &dslci, NULL, &vk->fma_dsl) != VK_SUCCESS) return false;

    uv_VkPushConstantRange pcr = { 0x20u, 0, 8 };
    uv_VkPipelineLayoutCreateInfo plci;
    memset(&plci, 0, sizeof(plci));
    plci.sType = 30; plci.setLayoutCount = 1; plci.pSetLayouts = &vk->fma_dsl;
    plci.pushConstantRangeCount = 1; plci.pPushConstantRanges = &pcr;
    if (vk->vkCreatePipelineLayout(vk->device, &plci, NULL, &vk->fma_pl) != VK_SUCCESS) return false;

    uv_VkShaderModuleCreateInfo smci;
    memset(&smci, 0, sizeof(smci));
    smci.sType = 16; smci.codeSize = UV_SPV_VK_FMA_BYTES; smci.pCode = UV_SPV_VK_FMA;
    if (vk->vkCreateShaderModule(vk->device, &smci, NULL, &vk->fma_sm) != VK_SUCCESS) return false;

    uv_VkComputePipelineCreateInfo cpci;
    memset(&cpci, 0, sizeof(cpci));
    cpci.sType = 29;
    cpci.stage.sType = 18; cpci.stage.stage = 0x20u; cpci.stage.module = vk->fma_sm; cpci.stage.pName = "main";
    cpci.layout = vk->fma_pl; cpci.basePipelineIndex = -1;
    if (vk->vkCreateComputePipelines(vk->device, 0, 1, &cpci, NULL, &vk->fma_pipe) != VK_SUCCESS) return false;

    vk->fma_blocks = uv_vk_fma_blocks();
    uint64_t fma_bytes = (uint64_t)vk->fma_blocks * 4ULL;
    if (!vk_create_buf(vk, fma_bytes, 0x20u, 0x06u, false, &vk->fma_obuf, &vk->fma_omem)) return false;
    if (vk->vkMapMemory(vk->device, vk->fma_omem, 0, fma_bytes, 0, &vk->fma_mapped) != VK_SUCCESS || !vk->fma_mapped) return false;

    uv_VkDescriptorPoolSize ps = { 7, 1 };
    uv_VkDescriptorPoolCreateInfo dpci;
    memset(&dpci, 0, sizeof(dpci));
    dpci.sType = 33; dpci.maxSets = 1; dpci.poolSizeCount = 1; dpci.pPoolSizes = &ps;
    if (vk->vkCreateDescriptorPool(vk->device, &dpci, NULL, &vk->fma_dpool) != VK_SUCCESS) return false;

    uv_VkDescriptorSetAllocateInfo dsai;
    memset(&dsai, 0, sizeof(dsai));
    dsai.sType = 34; dsai.descriptorPool = vk->fma_dpool; dsai.descriptorSetCount = 1; dsai.pSetLayouts = &vk->fma_dsl;
    if (vk->vkAllocateDescriptorSets(vk->device, &dsai, &vk->fma_ds) != VK_SUCCESS) return false;

    uv_VkDescriptorBufferInfo dbi = { vk->fma_obuf, 0, fma_bytes };
    uv_VkWriteDescriptorSet wr;
    memset(&wr, 0, sizeof(wr));
    wr.sType = 35; wr.dstSet = vk->fma_ds; wr.dstBinding = 0; wr.descriptorCount = 1; wr.descriptorType = 7; wr.pBufferInfo = &dbi;
    vk->vkUpdateDescriptorSets(vk->device, 1, &wr, 0, NULL);

    /* VRAM compute pipeline (3 storage buffers + 12B push constants) */
    uv_VkDescriptorSetLayoutBinding vb[3] = {
        { 0, 7, 1, 0x20u, NULL },
        { 1, 7, 1, 0x20u, NULL },
        { 2, 7, 1, 0x20u, NULL },
    };
    memset(&dslci, 0, sizeof(dslci));
    dslci.sType = 32; dslci.bindingCount = 3; dslci.pBindings = vb;
    if (vk->vkCreateDescriptorSetLayout(vk->device, &dslci, NULL, &vk->vram_dsl) != VK_SUCCESS) return false;

    uv_VkPushConstantRange vpcr = { 0x20u, 0, 12 };
    memset(&plci, 0, sizeof(plci));
    plci.sType = 30; plci.setLayoutCount = 1; plci.pSetLayouts = &vk->vram_dsl;
    plci.pushConstantRangeCount = 1; plci.pPushConstantRanges = &vpcr;
    if (vk->vkCreatePipelineLayout(vk->device, &plci, NULL, &vk->vram_pl) != VK_SUCCESS) return false;

    memset(&smci, 0, sizeof(smci));
    smci.sType = 16; smci.codeSize = UV_SPV_VK_VRAM_BYTES; smci.pCode = UV_SPV_VK_VRAM;
    if (vk->vkCreateShaderModule(vk->device, &smci, NULL, &vk->vram_sm) != VK_SUCCESS) return false;

    memset(&cpci, 0, sizeof(cpci));
    cpci.sType = 29;
    cpci.stage.sType = 18; cpci.stage.stage = 0x20u; cpci.stage.module = vk->vram_sm; cpci.stage.pName = "main";
    cpci.layout = vk->vram_pl; cpci.basePipelineIndex = -1;
    if (vk->vkCreateComputePipelines(vk->device, 0, 1, &cpci, NULL, &vk->vram_pipe) != VK_SUCCESS) return false;

    vk->comp_active = true;
    return true;
}

static bool vk_init(vk_engine_t *vk, int dev_index, bool need_compute_fallback, char *err, size_t err_sz) {
    vk_release(vk);
    if (!vk_load_lib(vk, err, err_sz)) return false;

    uv_VkApplicationInfo app;
    memset(&app, 0, sizeof(app));
    app.sType = 0;
    app.pApplicationName = "UndervoltyUSB";
    app.apiVersion = (1u << 22) | (2u << 12); /* Vulkan 1.2 */

    uv_VkInstanceCreateInfo ici;
    memset(&ici, 0, sizeof(ici));
    ici.sType = 1;
    ici.pApplicationInfo = &app;
    int32_t rc = vk->vkCreateInstance(&ici, NULL, &vk->instance);
    if (rc != VK_SUCCESS || !vk->instance) {
        snprintf(err, err_sz, "vkCreateInstance rc=%d", rc);
        return false;
    }

    uint32_t pcnt = 0;
    vk->vkEnumeratePhysicalDevices(vk->instance, &pcnt, NULL);
    if (pcnt == 0) {
        snprintf(err, err_sz, "No Vulkan physical devices");
        vk_release(vk);
        return false;
    }
    void **pdevs = (void **)calloc(pcnt, sizeof(void *));
    if (!pdevs) {
        vk_release(vk);
        return false;
    }
    vk->vkEnumeratePhysicalDevices(vk->instance, &pcnt, pdevs);

    /* Prefer discrete NVIDIA (0x10DE) or discrete AMD (0x1002) ahead of iGPU; allow CPU/Lavapipe ONLY if UV_ALLOW_SW_VULKAN=1 */
    const bool allow_sw = uv_env_flag("UV_ALLOW_SW_VULKAN");
    const uint32_t max_pass = allow_sw ? 4u : 3u;
    void *target = NULL;
    int discrete_seen = 0;
    uint8_t pbuf[1024];
    for (uint32_t pass = 0; pass < max_pass && !target; pass++) {
        discrete_seen = 0;
        for (uint32_t i = 0; i < pcnt; i++) {
            memset(pbuf, 0, sizeof(pbuf));
            vk->vkGetPhysicalDeviceProperties(pdevs[i], pbuf);
            uint32_t vid = 0, did = 0, dtype = 0;
            memcpy(&vid, pbuf + 8, 4);
            memcpy(&did, pbuf + 12, 4);
            memcpy(&dtype, pbuf + 16, 4);
            bool match = (pass == 0) ? (vid == 0x10DEu && dtype == 2u)
                       : (pass == 1) ? (dtype == 2u && (vid == 0x10DEu || vid == 0x1002u))
                       : (pass == 2) ? (dtype == 1u || dtype == 2u)
                                     : (dtype == 4u);
            if (match) {
                if (discrete_seen == dev_index) {
                    target = pdevs[i];
                    vk->vendor_id = vid;
                    vk->device_id = did;
                    memcpy(vk->dev_name, pbuf + 20, 255);
                    vk->dev_name[255] = '\0';
                    break;
                }
                discrete_seen++;
            }
        }
    }
    free(pdevs);
    if (!target) {
        snprintf(err, err_sz, "No matching discrete Vulkan GPU at index %d", dev_index);
        vk_release(vk);
        return false;
    }

    vk->vkGetPhysicalDeviceMemoryProperties(target, &vk->mem_props);

    uint32_t qcnt = 0;
    vk->vkGetPhysicalDeviceQueueFamilyProperties(target, &qcnt, NULL);
    uv_VkQueueFamilyProperties *qfs = (uv_VkQueueFamilyProperties *)calloc(qcnt ? qcnt : 1, sizeof(*qfs));
    if (!qfs) { vk_release(vk); return false; }
    vk->vkGetPhysicalDeviceQueueFamilyProperties(target, &qcnt, qfs);
    uint32_t qfam = UINT32_MAX;
    uint32_t qavail = 1;
    bool has_gfx = false;
    for (uint32_t i = 0; i < qcnt; i++) {
        if ((qfs[i].queueFlags & 3u) == 3u) {
            qfam = i;
            qavail = qfs[i].queueCount;
            has_gfx = true;
            break;
        }
    }
    if (qfam == UINT32_MAX) {
        for (uint32_t i = 0; i < qcnt; i++) {
            if ((qfs[i].queueFlags & 2u) != 0u) {
                qfam = i;
                qavail = qfs[i].queueCount;
                has_gfx = (qfs[i].queueFlags & 1u) != 0u;
                break;
            }
        }
    }
    free(qfs);
    if (qfam == UINT32_MAX) {
        snprintf(err, err_sz, "No compute/graphics Vulkan queue family");
        vk_release(vk);
        return false;
    }
    vk->q_fam = qfam;
    uint32_t req_queues = (qavail >= 2) ? 2 : 1;
    float prios[2] = { 1.0f, 1.0f };
    uv_VkDeviceQueueCreateInfo qci;
    memset(&qci, 0, sizeof(qci));
    qci.sType = 2;
    qci.queueFamilyIndex = qfam;
    qci.queueCount = req_queues;
    qci.pQueuePriorities = prios;

    bool can_rt = vk_phys_supports_rt(vk, target);
    const char *rt_exts[3] = {
        "VK_KHR_deferred_host_operations",
        "VK_KHR_acceleration_structure",
        "VK_KHR_ray_query",
    };
    uv_VkFeatRQ frq; memset(&frq, 0, sizeof(frq)); frq.sType = 1000348013; frq.rayQuery = 1;
    uv_VkFeatAS fas; memset(&fas, 0, sizeof(fas)); fas.sType = 1000150013; fas.pNext = &frq; fas.accelerationStructure = 1;
    uv_VkFeatBDA fbda; memset(&fbda, 0, sizeof(fbda)); fbda.sType = 1000257000; fbda.pNext = &fas; fbda.bufferDeviceAddress = 1;

    uv_VkDeviceCreateInfo dci;
    memset(&dci, 0, sizeof(dci));
    dci.sType = 3;
    dci.pNext = can_rt ? &fbda : NULL;
    dci.queueCreateInfoCount = 1;
    dci.pQueueCreateInfos = &qci;
    dci.enabledExtensionCount = can_rt ? 3 : 0;
    dci.ppEnabledExtensionNames = can_rt ? rt_exts : NULL;

    rc = vk->vkCreateDevice(target, &dci, NULL, &vk->device);
    if (rc != VK_SUCCESS || !vk->device) {
        snprintf(err, err_sz, "vkCreateDevice rc=%d", rc);
        vk_release(vk);
        return false;
    }

    vk->vkGetDeviceQueue(vk->device, qfam, 0, &vk->q_gfx);
    if (req_queues >= 2) {
        vk->vkGetDeviceQueue(vk->device, qfam, 1, &vk->q_rt);
        vk->shared_queue = false;
    } else {
        vk->q_rt = vk->q_gfx;
        vk->shared_queue = true;
    }

    if (has_gfx) {
        vk_init_3d_raster(vk);
    }
    if (can_rt) {
        vk_init_rt_core(vk);
    }
    if (need_compute_fallback) {
        vk_init_compute_fallback(vk);
    }
    if (!vk->gfx3d_active && !vk->rt_active && !vk->comp_active) {
        snprintf(err, err_sz, "Vulkan device created but no stress pipelines initialized");
        vk_release(vk);
        return false;
    }
    return true;
}

static bool vk_run_fma_pass(vk_engine_t *vk, uint64_t *hash_out, double *gflops_out, int32_t *rc_out) {
    *hash_out = 0;
    *gflops_out = 0.0;
    *rc_out = VK_SUCCESS;
    if (!vk->comp_active || !vk->fma_pipe || !vk->fma_mapped) {
        *rc_out = VK_ERROR_DEVICE_LOST;
        return false;
    }
    uint32_t blocks = vk->fma_blocks ? vk->fma_blocks : UV_FMA_BLOCKS;
    uint32_t pc[2] = { uv_env_flag("UV_SMALL_WORKLOAD") ? 20u : 8000u, UV_FMA_SEED };
    uv_VkCommandBufferBeginInfo bi;
    memset(&bi, 0, sizeof(bi));
    bi.sType = 42; bi.flags = 1;
    vk->vkResetCommandBuffer(vk->cmp_cmd, 0);
    vk->vkBeginCommandBuffer(vk->cmp_cmd, &bi);
    vk->vkCmdBindPipeline(vk->cmp_cmd, 1, vk->fma_pipe);
    vk->vkCmdBindDescriptorSets(vk->cmp_cmd, 1, vk->fma_pl, 0, 1, &vk->fma_ds, 0, NULL);
    vk->vkCmdPushConstants(vk->cmp_cmd, vk->fma_pl, 0x20u, 0, sizeof(pc), pc);
    vk->vkCmdDispatch(vk->cmp_cmd, blocks, 1, 1);
    vk->vkEndCommandBuffer(vk->cmp_cmd);

    double t0 = monotonic_sec();
    *rc_out = vk_submit_and_wait(vk, vk->q_gfx, vk->cmp_cmd, vk->cmp_fence, 8000000000ULL);
    double dt = monotonic_sec() - t0;
    if (*rc_out != VK_SUCCESS) return false;
    if (dt < 0.00005) dt = 0.00005;
    double total_flops = (double)blocks * (double)UV_FMA_THREADS * (double)pc[0] * 32.0;
    *gflops_out = total_flops / (dt * 1e9);
    *hash_out = fnv1a_64_u32((const uint32_t *)vk->fma_mapped, blocks);
    return true;
}

/* ============================================================================
 * Worker Session State + Multi-Threaded Stress Operations
 * ============================================================================ */

typedef struct {
    int device_index;
    bool simulate;
    char stop_flag[512];
    cuda_engine_t cuda;
    vk_engine_t vk;

    bool has_fma_ref;
    uint64_t fma_ref;
    bool has_vram_ref;
    uint64_t vram_ref;
    bool has_rt_ref;
    uint64_t rt_ref;
    uint32_t cuda_vram_words;
    uint32_t vk_vram_vec4;
} worker_ctx_t;

static bool stop_requested(const worker_ctx_t *w) {
    return w->stop_flag[0] != '\0' && access(w->stop_flag, F_OK) == 0;
}

typedef struct {
    vk_engine_t *vk;
    volatile int *stop_flag;
    uint64_t start_ms;
    uint64_t warmup_ms;
    bool is_steady;
    int32_t err_code;
    double total_draws;
    double total_sec;
} gfx3d_thread_arg_t;

static void *gfx3d_thread_fn(void *arg) {
    gfx3d_thread_arg_t *a = (gfx3d_thread_arg_t *)arg;
    while (!*a->stop_flag) {
        double t0 = monotonic_sec();
        int32_t rc = vk_submit_and_wait(a->vk, a->vk->q_gfx, a->vk->g3d_cmd, a->vk->g3d_fence, 8000000000ULL);
        double dt = monotonic_sec() - t0;
        if (rc != VK_SUCCESS) {
            a->err_code = rc;
            break;
        }
        if (!a->is_steady || (monotonic_ms() - a->start_ms) >= a->warmup_ms) {
            a->total_draws += 12.0;
            a->total_sec += (dt > 0.00005 ? dt : 0.00005);
        }
    }
    return NULL;
}

typedef struct {
    vk_engine_t *vk;
    volatile int *stop_flag;
    uint64_t start_ms;
    uint64_t warmup_ms;
    bool is_steady;
    bool capture_ref;
    bool has_ref;
    uint64_t ref_hash;
    int32_t err_code;
    bool mismatch;
    uint64_t expected_hash;
    uint64_t actual_hash;
    double mrays_sum;
    int batches;
} rt_thread_arg_t;

static void *rt_thread_fn(void *arg) {
    rt_thread_arg_t *a = (rt_thread_arg_t *)arg;
    const uint32_t rt_wg = a->vk->rt_wg_count ? a->vk->rt_wg_count : VK_RT_WG_COUNT_DEFAULT;
    const uint32_t rt_threads = rt_wg * VK_RT_WG_SIZE;
    const uint64_t rays_per_dispatch = (uint64_t)rt_threads * (uint64_t)VK_RT_RAYS_PER_THREAD;
    while (!*a->stop_flag) {
        double t0 = monotonic_sec();
        int32_t rc = vk_submit_and_wait(a->vk, a->vk->q_rt, a->vk->rt_cmd, a->vk->rt_fence, 5000000000ULL);
        double dt = monotonic_sec() - t0;
        if (rc != VK_SUCCESS) {
            a->err_code = rc;
            break;
        }
        if (dt < 0.00005) dt = 0.00005;
        uint64_t h = fnv1a_64_u32((const uint32_t *)a->vk->rt_mapped, rt_threads);
        if (a->capture_ref && !a->has_ref) {
            a->ref_hash = h;
            a->has_ref = true;
        } else if (a->has_ref && h != a->ref_hash) {
            a->mismatch = true;
            a->expected_hash = a->ref_hash;
            a->actual_hash = h;
            break;
        }
        if (!a->is_steady || (monotonic_ms() - a->start_ms) >= a->warmup_ms) {
            a->mrays_sum += ((double)rays_per_dispatch / (dt * 1e6));
            a->batches++;
        }
        sleep_ms(2);
    }
    return NULL;
}

typedef struct {
    bool passed;
    bool tdr_detected;
    bool math_mismatch;
    int device_removed_code;
    char failure_reason[256];
    double compute_gflops;
    double render_fps;
    double vram_gbs;
    double rt_mrays;
    int samples;
    bool tensor_active;
    bool rt_active;
    bool vk3d_active;
} stress_res_t;

static void run_combined_stress(worker_ctx_t *w, int duration_ms, bool capture_ref, stress_res_t *out) {
    memset(out, 0, sizeof(*out));
    if (w->simulate) {
        if (stop_requested(w)) {
            snprintf(out->failure_reason, sizeof(out->failure_reason), "STOP_REQUESTED");
            return;
        }
        uint64_t sim_fma = 0x5080F0A000000001ULL;
        uint64_t sim_rt = 0x5080000000000002ULL;
        if (capture_ref && !w->has_fma_ref) { w->has_fma_ref = true; w->fma_ref = sim_fma; }
        else if (w->has_fma_ref && w->fma_ref != sim_fma) {
            out->math_mismatch = true;
            snprintf(out->failure_reason, sizeof(out->failure_reason),
                     "Simulated CUDA PTX checksum mismatch (expected 0x%016" PRIX64 ", got 0x%016" PRIX64 ").",
                     w->fma_ref, sim_fma);
            return;
        }
        if (capture_ref && !w->has_rt_ref) { w->has_rt_ref = true; w->rt_ref = sim_rt; }
        out->passed = true;
        out->compute_gflops = 49200.0;
        out->render_fps = 148.5;
        out->rt_mrays = 6250.0;
        out->samples = 4;
        out->tensor_active = true;
        out->rt_active = true;
        out->vk3d_active = true;
        return;
    }

    if (!w->cuda.active && !w->vk.comp_active) {
        snprintf(out->failure_reason, sizeof(out->failure_reason), "No active CUDA or Vulkan compute engine initialized.");
        return;
    }

    out->tensor_active = w->cuda.active && w->cuda.tensor_active;
    out->rt_active = w->vk.rt_active;
    out->vk3d_active = w->vk.gfx3d_active;

    uint64_t d_out = 0;
    uint32_t *host_buf = NULL;
    if (w->cuda.active) {
        if (w->cuda.cuCtxSetCurrent) w->cuda.cuCtxSetCurrent(w->cuda.ctx);
        int rc = w->cuda.cuMemAlloc(&d_out, (size_t)UV_FMA_BLOCKS * sizeof(uint32_t));
        if (rc != 0) {
            out->tdr_detected = true;
            snprintf(out->failure_reason, sizeof(out->failure_reason), "cuMemAlloc failed (rc=%d) - GPU reset/fault.", rc);
            return;
        }
        host_buf = (uint32_t *)malloc((size_t)UV_FMA_BLOCKS * sizeof(uint32_t));
        if (!host_buf) {
            w->cuda.cuMemFree(d_out);
            snprintf(out->failure_reason, sizeof(out->failure_reason), "Host memory allocation failed.");
            return;
        }
    }

    bool is_steady = (duration_ms >= 2500);
    uint64_t warmup_ms = is_steady ? 800ULL : 0ULL;
    uint64_t start_ms = monotonic_ms();
    volatile int stop_threads = 0;

    pthread_t th_3d, th_rt;
    bool started_3d = false, started_rt = false;
    gfx3d_thread_arg_t arg_3d;
    memset(&arg_3d, 0, sizeof(arg_3d));
    if (w->vk.gfx3d_active) {
        arg_3d.vk = &w->vk;
        arg_3d.stop_flag = &stop_threads;
        arg_3d.start_ms = start_ms;
        arg_3d.warmup_ms = warmup_ms;
        arg_3d.is_steady = is_steady;
        if (pthread_create(&th_3d, NULL, gfx3d_thread_fn, &arg_3d) == 0) started_3d = true;
    }

    rt_thread_arg_t arg_rt;
    memset(&arg_rt, 0, sizeof(arg_rt));
    if (w->vk.rt_active) {
        arg_rt.vk = &w->vk;
        arg_rt.stop_flag = &stop_threads;
        arg_rt.start_ms = start_ms;
        arg_rt.warmup_ms = warmup_ms;
        arg_rt.is_steady = is_steady;
        arg_rt.capture_ref = capture_ref;
        arg_rt.has_ref = w->has_rt_ref;
        arg_rt.ref_hash = w->rt_ref;
        if (pthread_create(&th_rt, NULL, rt_thread_fn, &arg_rt) == 0) started_rt = true;
    }

    double sum_gflops = 0.0, fb_gflops = 0.0;
    int steady_passes = 0, fb_passes = 0;
    bool failed = false;

    while ((int)(monotonic_ms() - start_ms) < duration_ms) {
        if (stop_requested(w)) {
            snprintf(out->failure_reason, sizeof(out->failure_reason), "STOP_REQUESTED");
            failed = true;
            break;
        }
        uint64_t hash = 0;
        double gflops = 0.0;
        int rc = 0;
        bool ok = w->cuda.active
            ? cuda_run_fma_pass(&w->cuda, d_out, host_buf, &hash, &gflops, &rc)
            : vk_run_fma_pass(&w->vk, &hash, &gflops, &rc);
        if (!ok) {
            out->tdr_detected = true;
            out->device_removed_code = rc;
            snprintf(out->failure_reason, sizeof(out->failure_reason),
                     "%s compute execution failed (rc=%d) - GPU hang/XID fault.",
                     w->cuda.active ? "CUDA PTX" : "Vulkan Compute", rc);
            failed = true;
            break;
        }
        if (capture_ref && !w->has_fma_ref) {
            w->has_fma_ref = true;
            w->fma_ref = hash;
        } else if (w->has_fma_ref && hash != w->fma_ref) {
            out->math_mismatch = true;
            snprintf(out->failure_reason, sizeof(out->failure_reason),
                     "%s deterministic math checksum mismatch (expected 0x%016" PRIX64 ", got 0x%016" PRIX64 ").",
                     w->cuda.active ? "CUDA PTX" : "Vulkan Compute", w->fma_ref, hash);
            failed = true;
            break;
        }
        fb_gflops += gflops;
        fb_passes++;
        if (!is_steady || (monotonic_ms() - start_ms) >= warmup_ms) {
            sum_gflops += gflops;
            steady_passes++;
        }

        if (started_3d && arg_3d.err_code != 0) {
            out->tdr_detected = true;
            out->device_removed_code = arg_3d.err_code;
            snprintf(out->failure_reason, sizeof(out->failure_reason),
                     "Vulkan 3D offscreen rasterizer failed (vkResult=%d) - GPU hang/XID.", arg_3d.err_code);
            failed = true;
            break;
        }
        if (started_rt && (arg_rt.err_code != 0 || arg_rt.mismatch)) {
            if (arg_rt.err_code != 0) {
                out->tdr_detected = true;
                out->device_removed_code = arg_rt.err_code;
                snprintf(out->failure_reason, sizeof(out->failure_reason),
                         "Vulkan RT Core BVH traversal failed (vkResult=%d) - GPU hang/XID.", arg_rt.err_code);
            } else {
                out->math_mismatch = true;
                snprintf(out->failure_reason, sizeof(out->failure_reason),
                         "Hardware RT Core BVH ray-intersection checksum mismatch (expected 0x%016" PRIX64 ", got 0x%016" PRIX64 ").",
                         arg_rt.expected_hash, arg_rt.actual_hash);
            }
            failed = true;
            break;
        }
    }

    stop_threads = 1;
    if (started_3d) pthread_join(th_3d, NULL);
    if (started_rt) pthread_join(th_rt, NULL);
    if (host_buf) free(host_buf);
    if (d_out && w->cuda.active) w->cuda.cuMemFree(d_out);

    if (started_rt && arg_rt.has_ref && !w->has_rt_ref) {
        w->has_rt_ref = true;
        w->rt_ref = arg_rt.ref_hash;
    }
    if (!failed && started_3d && arg_3d.err_code != 0) {
        out->tdr_detected = true;
        out->device_removed_code = arg_3d.err_code;
        snprintf(out->failure_reason, sizeof(out->failure_reason),
                 "Vulkan 3D offscreen rasterizer failed (vkResult=%d).", arg_3d.err_code);
        failed = true;
    }
    if (!failed && started_rt && arg_rt.err_code != 0) {
        out->tdr_detected = true;
        out->device_removed_code = arg_rt.err_code;
        snprintf(out->failure_reason, sizeof(out->failure_reason),
                 "Vulkan RT Core BVH traversal failed (vkResult=%d).", arg_rt.err_code);
        failed = true;
    }
    if (!failed && started_rt && arg_rt.mismatch) {
        out->math_mismatch = true;
        snprintf(out->failure_reason, sizeof(out->failure_reason),
                 "Hardware RT Core BVH checksum mismatch (expected 0x%016" PRIX64 ", got 0x%016" PRIX64 ").",
                 arg_rt.expected_hash, arg_rt.actual_hash);
        failed = true;
    }

    if (steady_passes > 0) out->compute_gflops = sum_gflops / (double)steady_passes;
    else if (fb_passes > 0) out->compute_gflops = fb_gflops / (double)fb_passes;
    if (started_3d && arg_3d.total_sec > 0.001) out->render_fps = arg_3d.total_draws / arg_3d.total_sec;
    if (started_rt && arg_rt.batches > 0) out->rt_mrays = arg_rt.mrays_sum / (double)arg_rt.batches;
    out->samples = steady_passes > 0 ? steady_passes : fb_passes;
    out->passed = !failed;
}

static void run_transient_gate(worker_ctx_t *w, int pulses, stress_res_t *out) {
    memset(out, 0, sizeof(*out));
    if (pulses < 4) pulses = 4;
    if (w->simulate) {
        if (stop_requested(w)) {
            snprintf(out->failure_reason, sizeof(out->failure_reason), "STOP_REQUESTED");
            return;
        }
        out->passed = true;
        out->compute_gflops = 48500.0;
        out->render_fps = 144.0;
        out->rt_mrays = 6100.0;
        out->samples = pulses;
        out->tensor_active = true;
        out->rt_active = true;
        out->vk3d_active = true;
        return;
    }

    double sum_gf = 0.0, sum_fps = 0.0, sum_rt = 0.0;
    int cnt = 0;
    for (int p = 0; p < pulses; p++) {
        if (stop_requested(w)) {
            snprintf(out->failure_reason, sizeof(out->failure_reason), "STOP_REQUESTED");
            return;
        }
        /* Sharp di/dt load-drop valleys (450-650 ms) alternating with deep P-state valleys (1800 ms every 3rd pulse) */
        int idle_ms = ((p % 3) == 2) ? 1800 : (450 + ((p % 2) * 200));
        int slept = 0;
        while (slept < idle_ms) {
            if (stop_requested(w)) {
                snprintf(out->failure_reason, sizeof(out->failure_reason), "STOP_REQUESTED");
                return;
            }
            int chunk = (idle_ms - slept > 100) ? 100 : (idle_ms - slept);
            sleep_ms(chunk);
            slept += chunk;
        }
        int burst_ms = 340 + ((p % 2) * 140);
        stress_res_t burst;
        run_combined_stress(w, burst_ms, false, &burst);
        if (!burst.passed) {
            *out = burst;
            snprintf(out->failure_reason, sizeof(out->failure_reason),
                     "Transient pulse %d/%d failed: %.190s", p + 1, pulses, burst.failure_reason);
            return;
        }
        sum_gf += burst.compute_gflops;
        sum_fps += burst.render_fps;
        sum_rt += burst.rt_mrays;
        out->tensor_active = burst.tensor_active;
        out->rt_active = burst.rt_active;
        out->vk3d_active = burst.vk3d_active;
        cnt++;
    }
    out->passed = true;
    out->samples = cnt;
    if (cnt > 0) {
        out->compute_gflops = sum_gf / cnt;
        out->render_fps = sum_fps / cnt;
        out->rt_mrays = sum_rt / cnt;
    }
}

static void run_vram_cuda(worker_ctx_t *w, int passes, bool capture_ref, stress_res_t *out) {
    cuda_engine_t *ce = &w->cuda;
    if (ce->cuCtxSetCurrent) ce->cuCtxSetCurrent(ce->ctx);

    uint32_t words = w->cuda_vram_words ? w->cuda_vram_words : UV_VRAM_DEFAULT_WORDS; /* 192 MB per buffer */
    if (!w->cuda_vram_words && ce->cuMemGetInfo) {
        size_t free_b = 0, total_b = 0;
        if (ce->cuMemGetInfo(&free_b, &total_b) == 0 && free_b < 640ULL * 1024ULL * 1024ULL) {
            uint64_t safe_bytes = free_b / 4ULL;
            if (safe_bytes < 4ULL * 1024ULL * 1024ULL) safe_bytes = 4ULL * 1024ULL * 1024ULL;
            words = (uint32_t)((safe_bytes / 4ULL) & ~3ULL);
        }
    }
    w->cuda_vram_words = words;
    size_t bytes_per_buf = (size_t)words * 4ULL;
    const uint32_t hash_blocks = 256u, hash_threads = 256u;
    const uint32_t hash_total = hash_blocks * hash_threads;

    uint64_t d_src = 0, d_dst = 0, d_hashes = 0;
    int rc = ce->cuMemAlloc(&d_src, bytes_per_buf);
    if (rc == 0) rc = ce->cuMemAlloc(&d_dst, bytes_per_buf);
    if (rc == 0) rc = ce->cuMemAlloc(&d_hashes, (size_t)hash_total * 4ULL);
    if (rc != 0) {
        if (d_hashes) ce->cuMemFree(d_hashes);
        if (d_dst) ce->cuMemFree(d_dst);
        if (d_src) ce->cuMemFree(d_src);
        out->tdr_detected = true;
        snprintf(out->failure_reason, sizeof(out->failure_reason), "GDDR7 VRAM allocation failed (rc=%d).", rc);
        return;
    }

    uint32_t seed = UV_VRAM_SEED;
    uint32_t xormask = UV_VRAM_XORMASK;
    const uint32_t stream_blocks = 1024u, stream_threads = 256u;
    void *p_init[3] = { &d_src, &words, &seed };
    void *p_ab[4] = { &d_src, &d_dst, &words, &xormask };
    void *p_ba[4] = { &d_dst, &d_src, &words, &xormask };
    void *p_chk[3] = { &d_src, &d_hashes, &words };

    rc = ce->cuLaunchKernel(ce->fn_vram_init, stream_blocks, 1, 1, stream_threads, 1, 1, 0, NULL, p_init, NULL);
    if (rc == 0) rc = ce->cuCtxSynchronize();
    if (rc != 0) {
        out->tdr_detected = true;
        snprintf(out->failure_reason, sizeof(out->failure_reason), "GDDR7 VRAM init kernel failed (rc=%d).", rc);
        goto cleanup;
    }

    /* >= 180 ms sustained warmup in even ping-pong pairs so GDDR7 MCLK PLL settles cleanly */
    uint64_t warm_t0 = monotonic_ms();
    do {
        if (stop_requested(w)) {
            snprintf(out->failure_reason, sizeof(out->failure_reason), "STOP_REQUESTED");
            goto cleanup;
        }
        for (int wp = 0; wp < 4 && rc == 0; wp++) {
            rc = ce->cuLaunchKernel(ce->fn_vram_stream, stream_blocks, 1, 1, stream_threads, 1, 1, 0, NULL, p_ab, NULL);
            if (rc == 0) rc = ce->cuLaunchKernel(ce->fn_vram_stream, stream_blocks, 1, 1, stream_threads, 1, 1, 0, NULL, p_ba, NULL);
        }
        if (rc == 0) rc = ce->cuCtxSynchronize();
        if (rc != 0) {
            out->tdr_detected = true;
            snprintf(out->failure_reason, sizeof(out->failure_reason), "GDDR7 VRAM warmup failed (rc=%d).", rc);
            goto cleanup;
        }
    } while ((monotonic_ms() - warm_t0) < 180ULL);

    /* 5 GPU-event-timed bursts (>= 48 even passes = 19.3 GB/burst), 75th percentile (sorted[3]) */
    int sub_passes = passes * 2;
    if (sub_passes < 48) sub_passes = 48;
    if (sub_passes & 1) sub_passes++;
    const int burst_count = 5;
    double burst_gbs[5] = { 0, 0, 0, 0, 0 };
    double bytes_per_burst = (double)sub_passes * 2.0 * (double)bytes_per_buf;

    void *ev_start = NULL, *ev_stop = NULL;
    bool use_ev = (ce->cuEventCreate && ce->cuEventRecord && ce->cuEventSynchronize &&
                   ce->cuEventElapsedTime && ce->cuEventDestroy);
    if (use_ev) {
        if (ce->cuEventCreate(&ev_start, 0) != 0 || ce->cuEventCreate(&ev_stop, 0) != 0 || !ev_start || !ev_stop) {
            use_ev = false;
        }
    }

    for (int b = 0; b < burst_count; b++) {
        double t0 = monotonic_sec();
        if (use_ev) rc = ce->cuEventRecord(ev_start, NULL);
        for (int p = 0; p < sub_passes && rc == 0; p++) {
            if (stop_requested(w)) {
                snprintf(out->failure_reason, sizeof(out->failure_reason), "STOP_REQUESTED");
                goto cleanup_ev;
            }
            rc = ce->cuLaunchKernel(ce->fn_vram_stream, stream_blocks, 1, 1, stream_threads, 1, 1, 0, NULL,
                                    ((p & 1) == 0) ? p_ab : p_ba, NULL);
        }
        float gpu_ms = 0.0f;
        if (rc == 0) {
            if (use_ev) {
                rc = ce->cuEventRecord(ev_stop, NULL);
                if (rc == 0) rc = ce->cuEventSynchronize(ev_stop);
                if (rc == 0) rc = ce->cuEventElapsedTime(&gpu_ms, ev_start, ev_stop);
            } else {
                rc = ce->cuCtxSynchronize();
            }
        }
        double host_sec = monotonic_sec() - t0;
        if (rc != 0) {
            out->tdr_detected = true;
            snprintf(out->failure_reason, sizeof(out->failure_reason), "GDDR7 VRAM streaming failed (rc=%d).", rc);
            goto cleanup_ev;
        }
        double bsec = (use_ev && gpu_ms > 0.05f) ? ((double)gpu_ms / 1000.0) : (host_sec > 0.0005 ? host_sec : 0.0005);
        burst_gbs[b] = bytes_per_burst / (bsec * 1e9);
    }

    qsort(burst_gbs, 5, sizeof(double), cmp_double_asc);
    double p75_gbs = burst_gbs[3];

    /* Full 192 MB FNV-1a checksum */
    rc = ce->cuLaunchKernel(ce->fn_vram_checksum, hash_blocks, 1, 1, hash_threads, 1, 1, 0, NULL, p_chk, NULL);
    if (rc == 0) rc = ce->cuCtxSynchronize();
    if (rc != 0) {
        out->tdr_detected = true;
        snprintf(out->failure_reason, sizeof(out->failure_reason), "GDDR7 VRAM checksum kernel failed (rc=%d).", rc);
        goto cleanup_ev;
    }

    uint32_t *h_hashes = (uint32_t *)malloc((size_t)hash_total * sizeof(uint32_t));
    if (!h_hashes) {
        snprintf(out->failure_reason, sizeof(out->failure_reason), "Host memory allocation failed.");
        goto cleanup_ev;
    }
    rc = ce->cuMemcpyDtoH(h_hashes, d_hashes, (size_t)hash_total * sizeof(uint32_t));
    if (rc != 0) {
        free(h_hashes);
        out->tdr_detected = true;
        snprintf(out->failure_reason, sizeof(out->failure_reason), "GDDR7 VRAM checksum readback failed (rc=%d).", rc);
        goto cleanup_ev;
    }
    uint64_t final_hash = fnv1a_64_u32(h_hashes, hash_total);
    free(h_hashes);

    if (capture_ref && !w->has_vram_ref) {
        w->has_vram_ref = true;
        w->vram_ref = final_hash;
    } else if (w->has_vram_ref && final_hash != w->vram_ref) {
        out->math_mismatch = true;
        snprintf(out->failure_reason, sizeof(out->failure_reason),
                 "GDDR7 VRAM checksum mismatch (expected 0x%016" PRIX64 ", got 0x%016" PRIX64 ").",
                 w->vram_ref, final_hash);
        goto cleanup_ev;
    }

    out->passed = true;
    out->vram_gbs = p75_gbs;
    out->samples = sub_passes * burst_count;

cleanup_ev:
    if (ev_stop && ce->cuEventDestroy) ce->cuEventDestroy(ev_stop);
    if (ev_start && ce->cuEventDestroy) ce->cuEventDestroy(ev_start);
cleanup:
    ce->cuMemFree(d_hashes);
    ce->cuMemFree(d_dst);
    ce->cuMemFree(d_src);
}

static void vk_cmd_compute_barrier(vk_engine_t *vk, void *cmd) {
    if (!vk || !vk->vkCmdPipelineBarrier) return;
    uv_VkMemoryBarrier mb;
    memset(&mb, 0, sizeof(mb));
    mb.sType = 46;            /* VK_STRUCTURE_TYPE_MEMORY_BARRIER */
    mb.srcAccessMask = 0x40u; /* VK_ACCESS_SHADER_WRITE_BIT */
    mb.dstAccessMask = 0x20u; /* VK_ACCESS_SHADER_READ_BIT */
    vk->vkCmdPipelineBarrier(cmd, 0x800u, 0x800u, 0u, 1u, &mb, 0u, NULL, 0u, NULL);
}

static void run_vram_vulkan(worker_ctx_t *w, int passes, bool capture_ref, stress_res_t *out) {
    vk_engine_t *vk = &w->vk;
    if (!vk->comp_active || !vk->vram_pipe) {
        snprintf(out->failure_reason, sizeof(out->failure_reason), "No VRAM stress backend initialized.");
        return;
    }
    const bool small_wl = uv_env_flag("UV_SMALL_WORKLOAD");
    uint32_t count_vec4 = w->vk_vram_vec4;
    if (count_vec4 == 0u) {
        if (small_wl) {
            count_vec4 = 65536u; /* 1 MB per buffer for fast Lavapipe CI */
        } else {
            uint64_t dev_heap = 0;
            for (uint32_t i = 0; i < vk->mem_props.memoryHeapCount; i++) {
                if ((vk->mem_props.memoryHeaps[i].flags & 1u) != 0u &&
                    vk->mem_props.memoryHeaps[i].size > dev_heap) {
                    dev_heap = vk->mem_props.memoryHeaps[i].size;
                }
            }
            /* Default 192 MB per buffer (384 MB working set) on >=2 GB VRAM; scale safely on smaller GPUs */
            uint64_t target_bytes = 192ULL * 1024ULL * 1024ULL;
            if (dev_heap > 0 && dev_heap < 2048ULL * 1024ULL * 1024ULL) {
                uint64_t cap_b = dev_heap / 8ULL;
                if (cap_b < 8ULL * 1024ULL * 1024ULL) cap_b = 8ULL * 1024ULL * 1024ULL;
                if (cap_b < target_bytes) target_bytes = cap_b;
            }
            count_vec4 = (uint32_t)((target_bytes / 16ULL) & ~3ULL);
        }
        w->vk_vram_vec4 = count_vec4;
    }
    const uint64_t buf_bytes = (uint64_t)count_vec4 * 16ULL;
    const uint32_t stream_wg = small_wl ? 16u : 1024u;
    const uint32_t hash_wg = small_wl ? 16u : 256u;
    const uint32_t hash_threads = 256u;
    const uint32_t hash_total = hash_wg * hash_threads;
    const uint64_t hash_bytes = (uint64_t)hash_total * 4ULL;

    uint64_t b_a = 0, m_a = 0, b_b = 0, m_b = 0, b_h = 0, m_h = 0, dpool = 0, ds_ab = 0, ds_ba = 0;
    void *h_map = NULL;
    if (!vk_create_buf(vk, buf_bytes, 0x20u, 0x01u, false, &b_a, &m_a) ||
        !vk_create_buf(vk, buf_bytes, 0x20u, 0x01u, false, &b_b, &m_b) ||
        !vk_create_buf(vk, hash_bytes, 0x20u, 0x06u, false, &b_h, &m_h)) {
        out->tdr_detected = true;
        snprintf(out->failure_reason, sizeof(out->failure_reason), "Vulkan VRAM allocation failed.");
        goto vk_clean;
    }
    if (vk->vkMapMemory(vk->device, m_h, 0, hash_bytes, 0, &h_map) != VK_SUCCESS || !h_map) {
        snprintf(out->failure_reason, sizeof(out->failure_reason), "Vulkan VRAM hash map failed.");
        goto vk_clean;
    }

    uv_VkDescriptorPoolSize ps = { 7, 6 };
    uv_VkDescriptorPoolCreateInfo dpci;
    memset(&dpci, 0, sizeof(dpci));
    dpci.sType = 33; dpci.maxSets = 2; dpci.poolSizeCount = 1; dpci.pPoolSizes = &ps;
    if (vk->vkCreateDescriptorPool(vk->device, &dpci, NULL, &dpool) != VK_SUCCESS) goto vk_clean;

    uint64_t layouts[2] = { vk->vram_dsl, vk->vram_dsl };
    uint64_t sets[2] = { 0, 0 };
    uv_VkDescriptorSetAllocateInfo dsai;
    memset(&dsai, 0, sizeof(dsai));
    dsai.sType = 34; dsai.descriptorPool = dpool; dsai.descriptorSetCount = 2; dsai.pSetLayouts = layouts;
    if (vk->vkAllocateDescriptorSets(vk->device, &dsai, sets) != VK_SUCCESS) goto vk_clean;
    ds_ab = sets[0]; ds_ba = sets[1];

    uv_VkDescriptorBufferInfo info_a = { b_a, 0, buf_bytes };
    uv_VkDescriptorBufferInfo info_b = { b_b, 0, buf_bytes };
    uv_VkDescriptorBufferInfo info_h = { b_h, 0, hash_bytes };
    uv_VkWriteDescriptorSet wr[6];
    memset(wr, 0, sizeof(wr));
    wr[0].sType = 35; wr[0].dstSet = ds_ab; wr[0].dstBinding = 0; wr[0].descriptorCount = 1; wr[0].descriptorType = 7; wr[0].pBufferInfo = &info_a;
    wr[1].sType = 35; wr[1].dstSet = ds_ab; wr[1].dstBinding = 1; wr[1].descriptorCount = 1; wr[1].descriptorType = 7; wr[1].pBufferInfo = &info_b;
    wr[2].sType = 35; wr[2].dstSet = ds_ab; wr[2].dstBinding = 2; wr[2].descriptorCount = 1; wr[2].descriptorType = 7; wr[2].pBufferInfo = &info_h;
    wr[3].sType = 35; wr[3].dstSet = ds_ba; wr[3].dstBinding = 0; wr[3].descriptorCount = 1; wr[3].descriptorType = 7; wr[3].pBufferInfo = &info_b;
    wr[4].sType = 35; wr[4].dstSet = ds_ba; wr[4].dstBinding = 1; wr[4].descriptorCount = 1; wr[4].descriptorType = 7; wr[4].pBufferInfo = &info_a;
    wr[5].sType = 35; wr[5].dstSet = ds_ba; wr[5].dstBinding = 2; wr[5].descriptorCount = 1; wr[5].descriptorType = 7; wr[5].pBufferInfo = &info_h;
    vk->vkUpdateDescriptorSets(vk->device, 6, wr, 0, NULL);

    uv_VkCommandBufferBeginInfo bi;
    memset(&bi, 0, sizeof(bi));
    bi.sType = 42; bi.flags = 1;

    /* Init */
    uint32_t pc_init[3] = { 0u, count_vec4, UV_VRAM_SEED };
    vk->vkResetCommandBuffer(vk->cmp_cmd, 0);
    vk->vkBeginCommandBuffer(vk->cmp_cmd, &bi);
    vk->vkCmdBindPipeline(vk->cmp_cmd, 1, vk->vram_pipe);
    vk->vkCmdBindDescriptorSets(vk->cmp_cmd, 1, vk->vram_pl, 0, 1, &ds_ab, 0, NULL);
    vk->vkCmdPushConstants(vk->cmp_cmd, vk->vram_pl, 0x20u, 0, sizeof(pc_init), pc_init);
    vk->vkCmdDispatch(vk->cmp_cmd, stream_wg, 1, 1);
    vk->vkEndCommandBuffer(vk->cmp_cmd);
    if (vk_submit_and_wait(vk, vk->q_gfx, vk->cmp_cmd, vk->cmp_fence, 8000000000ULL) != VK_SUCCESS) {
        out->tdr_detected = true;
        snprintf(out->failure_reason, sizeof(out->failure_reason), "Vulkan VRAM init failed.");
        goto vk_clean;
    }

    uint32_t pc_str[3] = { 1u, count_vec4, UV_VRAM_XORMASK };

    /* >= 180 ms sustained warmup in even ping-pong pairs with strict COMPUTE_SHADER barriers */
    uint64_t warm_ms = small_wl ? 10ULL : 180ULL;
    uint64_t warm_t0 = monotonic_ms();
    do {
        if (stop_requested(w)) {
            snprintf(out->failure_reason, sizeof(out->failure_reason), "STOP_REQUESTED");
            goto vk_clean;
        }
        vk->vkResetCommandBuffer(vk->cmp_cmd, 0);
        vk->vkBeginCommandBuffer(vk->cmp_cmd, &bi);
        vk->vkCmdBindPipeline(vk->cmp_cmd, 1, vk->vram_pipe);
        int wp_pairs = small_wl ? 1 : 4;
        for (int wp = 0; wp < wp_pairs; wp++) {
            vk->vkCmdBindDescriptorSets(vk->cmp_cmd, 1, vk->vram_pl, 0, 1, &ds_ab, 0, NULL);
            vk->vkCmdPushConstants(vk->cmp_cmd, vk->vram_pl, 0x20u, 0, sizeof(pc_str), pc_str);
            vk->vkCmdDispatch(vk->cmp_cmd, stream_wg, 1, 1);
            vk_cmd_compute_barrier(vk, vk->cmp_cmd);
            vk->vkCmdBindDescriptorSets(vk->cmp_cmd, 1, vk->vram_pl, 0, 1, &ds_ba, 0, NULL);
            vk->vkCmdPushConstants(vk->cmp_cmd, vk->vram_pl, 0x20u, 0, sizeof(pc_str), pc_str);
            vk->vkCmdDispatch(vk->cmp_cmd, stream_wg, 1, 1);
            if (wp + 1 < wp_pairs) vk_cmd_compute_barrier(vk, vk->cmp_cmd);
        }
        vk->vkEndCommandBuffer(vk->cmp_cmd);
        if (vk_submit_and_wait(vk, vk->q_gfx, vk->cmp_cmd, vk->cmp_fence, 8000000000ULL) != VK_SUCCESS) {
            out->tdr_detected = true;
            snprintf(out->failure_reason, sizeof(out->failure_reason), "Vulkan VRAM warmup failed.");
            goto vk_clean;
        }
    } while ((monotonic_ms() - warm_t0) < warm_ms);

    int min_sub = small_wl ? 4 : 48;
    int sub_passes = passes * 2;
    if (sub_passes < min_sub) sub_passes = min_sub;
    if (sub_passes & 1) sub_passes++;
    double burst_gbs[5] = { 0, 0, 0, 0, 0 };

    for (int b = 0; b < 5; b++) {
        if (stop_requested(w)) {
            snprintf(out->failure_reason, sizeof(out->failure_reason), "STOP_REQUESTED");
            goto vk_clean;
        }
        vk->vkResetCommandBuffer(vk->cmp_cmd, 0);
        vk->vkBeginCommandBuffer(vk->cmp_cmd, &bi);
        vk->vkCmdBindPipeline(vk->cmp_cmd, 1, vk->vram_pipe);
        for (int p = 0; p < sub_passes; p++) {
            uint64_t ds = ((p & 1) == 0) ? ds_ab : ds_ba;
            vk->vkCmdBindDescriptorSets(vk->cmp_cmd, 1, vk->vram_pl, 0, 1, &ds, 0, NULL);
            vk->vkCmdPushConstants(vk->cmp_cmd, vk->vram_pl, 0x20u, 0, sizeof(pc_str), pc_str);
            vk->vkCmdDispatch(vk->cmp_cmd, stream_wg, 1, 1);
            if (p + 1 < sub_passes) {
                vk_cmd_compute_barrier(vk, vk->cmp_cmd);
            }
        }
        vk->vkEndCommandBuffer(vk->cmp_cmd);
        double t0 = monotonic_sec();
        if (vk_submit_and_wait(vk, vk->q_gfx, vk->cmp_cmd, vk->cmp_fence, 8000000000ULL) != VK_SUCCESS) {
            out->tdr_detected = true;
            snprintf(out->failure_reason, sizeof(out->failure_reason), "Vulkan VRAM streaming failed.");
            goto vk_clean;
        }
        double dt = monotonic_sec() - t0;
        if (dt < 0.0005) dt = 0.0005;
        burst_gbs[b] = ((double)sub_passes * 2.0 * (double)buf_bytes) / (dt * 1e9);
    }
    qsort(burst_gbs, 5, sizeof(double), cmp_double_asc);

    uint32_t pc_chk[3] = { 2u, count_vec4, 0u };
    vk->vkResetCommandBuffer(vk->cmp_cmd, 0);
    vk->vkBeginCommandBuffer(vk->cmp_cmd, &bi);
    vk->vkCmdBindPipeline(vk->cmp_cmd, 1, vk->vram_pipe);
    vk->vkCmdBindDescriptorSets(vk->cmp_cmd, 1, vk->vram_pl, 0, 1, &ds_ab, 0, NULL);
    vk->vkCmdPushConstants(vk->cmp_cmd, vk->vram_pl, 0x20u, 0, sizeof(pc_chk), pc_chk);
    vk->vkCmdDispatch(vk->cmp_cmd, hash_wg, 1, 1);
    vk->vkEndCommandBuffer(vk->cmp_cmd);
    if (vk_submit_and_wait(vk, vk->q_gfx, vk->cmp_cmd, vk->cmp_fence, 8000000000ULL) != VK_SUCCESS) {
        out->tdr_detected = true;
        snprintf(out->failure_reason, sizeof(out->failure_reason), "Vulkan VRAM checksum failed.");
        goto vk_clean;
    }
    uint64_t final_hash = fnv1a_64_u32((const uint32_t *)h_map, hash_total);
    if (capture_ref && !w->has_vram_ref) {
        w->has_vram_ref = true;
        w->vram_ref = final_hash;
    } else if (w->has_vram_ref && final_hash != w->vram_ref) {
        out->math_mismatch = true;
        snprintf(out->failure_reason, sizeof(out->failure_reason),
                 "Vulkan VRAM checksum mismatch (expected 0x%016" PRIX64 ", got 0x%016" PRIX64 ").",
                 w->vram_ref, final_hash);
        goto vk_clean;
    }
    out->passed = true;
    out->vram_gbs = burst_gbs[3];
    out->samples = sub_passes * 5;

vk_clean:
    if (h_map && m_h) vk->vkUnmapMemory(vk->device, m_h);
    if (dpool) vk->vkDestroyDescriptorPool(vk->device, dpool, NULL);
    if (b_h) vk->vkDestroyBuffer(vk->device, b_h, NULL);
    if (m_h) vk->vkFreeMemory(vk->device, m_h, NULL);
    if (b_b) vk->vkDestroyBuffer(vk->device, b_b, NULL);
    if (m_b) vk->vkFreeMemory(vk->device, m_b, NULL);
    if (b_a) vk->vkDestroyBuffer(vk->device, b_a, NULL);
    if (m_a) vk->vkFreeMemory(vk->device, m_a, NULL);
}

static void run_vram_check(worker_ctx_t *w, int passes, bool capture_ref, stress_res_t *out) {
    memset(out, 0, sizeof(*out));
    if (w->simulate) {
        if (stop_requested(w)) {
            snprintf(out->failure_reason, sizeof(out->failure_reason), "STOP_REQUESTED");
            return;
        }
        uint64_t sim_vram = 0x508000000000003ULL;
        if (capture_ref && !w->has_vram_ref) { w->has_vram_ref = true; w->vram_ref = sim_vram; }
        else if (w->has_vram_ref && w->vram_ref != sim_vram) {
            out->math_mismatch = true;
            snprintf(out->failure_reason, sizeof(out->failure_reason),
                     "Simulated GDDR7 checksum mismatch (expected 0x%016" PRIX64 ", got 0x%016" PRIX64 ").",
                     w->vram_ref, sim_vram);
            return;
        }
        out->passed = true;
        out->vram_gbs = 948.5;
        out->samples = (passes < 24 ? 48 : passes * 2) * 5;
        return;
    }
    if (w->cuda.active) {
        run_vram_cuda(w, passes, capture_ref, out);
    } else if (w->vk.comp_active) {
        run_vram_vulkan(w, passes, capture_ref, out);
    } else {
        snprintf(out->failure_reason, sizeof(out->failure_reason), "No CUDA or Vulkan VRAM backend available.");
    }
}

/* ============================================================================
 * Parent PID Watchdog Thread + CLI Subcommands
 * ============================================================================ */

static void *parent_watch_fn(void *arg) {
    pid_t ppid = (pid_t)(intptr_t)arg;
    while (1) {
        sleep_ms(500);
        if (kill(ppid, 0) != 0 && errno == ESRCH) {
            _exit(0);
        }
    }
    return NULL;
}

static void print_stress_json(const worker_ctx_t *w, const stress_res_t *r) {
    char esc_fail[512];
    json_escape(r->failure_reason, esc_fail, sizeof(esc_fail));
    char fma_hex[24] = "", vram_hex[24] = "", rt_hex[24] = "";
    if (w->has_fma_ref) snprintf(fma_hex, sizeof(fma_hex), "0x%016" PRIX64, w->fma_ref);
    if (w->has_vram_ref) snprintf(vram_hex, sizeof(vram_hex), "0x%016" PRIX64, w->vram_ref);
    if (w->has_rt_ref) snprintf(rt_hex, sizeof(rt_hex), "0x%016" PRIX64, w->rt_ref);

    printf("{\"ok\":true,\"workerPid\":%d,"
           "\"fmaRefHex\":\"%s\",\"vramRefHex\":\"%s\",\"rtRefHex\":\"%s\","
           "\"tensorActive\":%s,\"rtCoresActive\":%s,\"vulkan3dActive\":%s,"
           "\"result\":{"
           "\"passed\":%s,\"tdrDetected\":%s,\"mathMismatchDetected\":%s,"
           "\"deviceRemovedCode\":%d,\"failureReason\":\"%s\",\"samplesCollected\":%d,"
           "\"tensorCoresActive\":%s,\"rtCoresActive\":%s,\"vulkan3dActive\":%s,"
           "\"rtMraysPerSec\":%.1f,"
           "\"metrics\":{\"computeGflops\":%.1f,\"renderScoreFps\":%.1f,\"vramBandwidthGbs\":%.1f}"
           "}}\n",
           (int)getpid(), fma_hex, vram_hex, rt_hex,
           (w->cuda.tensor_active || w->simulate) ? "true" : "false",
           (w->vk.rt_active || w->simulate) ? "true" : "false",
           (w->vk.gfx3d_active || w->simulate) ? "true" : "false",
           r->passed ? "true" : "false",
           r->tdr_detected ? "true" : "false",
           r->math_mismatch ? "true" : "false",
           r->device_removed_code, esc_fail, r->samples,
           r->tensor_active ? "true" : "false",
           r->rt_active ? "true" : "false",
           r->vk3d_active ? "true" : "false",
           r->rt_mrays, r->compute_gflops, r->render_fps, r->vram_gbs);
    fflush(stdout);
}

static int cmd_probe(int dev_index, bool simulate) {
    if (simulate) {
        printf("{\"ok\":true,\"simulated\":true,\"cudaAvailable\":true,\"tensorCoresSupported\":true,"
               "\"computeCapability\":\"12.0\",\"vramTotalMb\":16384,"
               "\"vulkanAvailable\":true,\"vulkan3dSupported\":true,\"rtCoresSupported\":true,"
               "\"vulkanComputeFallback\":false,\"deviceName\":\"NVIDIA GeForce RTX 5080 (Simulated)\"}\n");
        return 0;
    }
    worker_ctx_t w;
    memset(&w, 0, sizeof(w));
    pthread_mutex_init(&w.vk.queue_lock, NULL);
    w.device_index = dev_index;

    char cuda_err[160] = "", vk_err[160] = "";
    bool cuda_ok = uv_env_flag("UV_DISABLE_CUDA") ? false : cuda_init(&w.cuda, dev_index, cuda_err, sizeof(cuda_err));
    bool vk_ok = vk_init(&w.vk, dev_index, !cuda_ok, vk_err, sizeof(vk_err));

    char esc_name[256], esc_ce[256], esc_ve[256];
    const char *dname = w.cuda.dev_name[0] ? w.cuda.dev_name : w.vk.dev_name;
    json_escape(dname, esc_name, sizeof(esc_name));
    json_escape(cuda_err, esc_ce, sizeof(esc_ce));
    json_escape(vk_err, esc_ve, sizeof(esc_ve));

    printf("{\"ok\":%s,\"simulated\":false,\"cudaAvailable\":%s,\"tensorCoresSupported\":%s,"
           "\"computeCapability\":\"%d.%d\",\"vramTotalMb\":%" PRIu64 ","
           "\"vulkanAvailable\":%s,\"vulkan3dSupported\":%s,\"rtCoresSupported\":%s,"
           "\"vulkanComputeFallback\":%s,\"deviceName\":\"%s\","
           "\"cudaError\":\"%s\",\"vulkanError\":\"%s\"}\n",
           (cuda_ok || vk_ok) ? "true" : "false",
           cuda_ok ? "true" : "false",
           (cuda_ok && w.cuda.tensor_active) ? "true" : "false",
           w.cuda.cc_major, w.cuda.cc_minor, w.cuda.vram_total_mb,
           vk_ok ? "true" : "false",
           w.vk.gfx3d_active ? "true" : "false",
           w.vk.rt_active ? "true" : "false",
           (!cuda_ok && w.vk.comp_active) ? "true" : "false",
           esc_name, esc_ce, esc_ve);

    vk_release(&w.vk);
    cuda_release(&w.cuda);
    return (cuda_ok || vk_ok) ? 0 : 1;
}

static int cmd_dump_spirv(const char *dir) {
    struct {
        const char *name;
        const uint32_t *words;
        size_t bytes;
    } items[5] = {
        { "vs3d.spv", UV_SPV_VS3D, UV_SPV_VS3D_BYTES },
        { "fs3d.spv", UV_SPV_FS3D, UV_SPV_FS3D_BYTES },
        { "vk_fma.spv", UV_SPV_VK_FMA, UV_SPV_VK_FMA_BYTES },
        { "vk_vram.spv", UV_SPV_VK_VRAM, UV_SPV_VK_VRAM_BYTES },
        { "rt_rayquery.spv", UV_SPV_RT_RAYQUERY, UV_SPV_RT_RAYQUERY_BYTES },
    };
    mkdir(dir, 0755);
    for (int i = 0; i < 5; i++) {
        char path[512];
        snprintf(path, sizeof(path), "%s/%s", dir, items[i].name);
        FILE *f = fopen(path, "wb");
        if (!f) return 1;
        size_t wr = fwrite(items[i].words, 1, items[i].bytes, f);
        fclose(f);
        if (wr != items[i].bytes) return 1;
    }
    printf("{\"ok\":true,\"dumped\":5}\n");
    return 0;
}

static int cmd_selftest(void) {
    worker_ctx_t w;
    memset(&w, 0, sizeof(w));
    pthread_mutex_init(&w.vk.queue_lock, NULL);
    w.simulate = true;

    stress_res_t r_comb, r_trans, r_vram, r_bad;
    run_combined_stress(&w, 20, true, &r_comb);
    run_transient_gate(&w, 4, &r_trans);
    run_vram_check(&w, 8, true, &r_vram);

    /* Verify deterministic hash mismatch detection catches corrupted results */
    uint64_t saved_fma = w.fma_ref;
    w.fma_ref = 0xDEADBEEFCAFEBABEULL;
    run_combined_stress(&w, 20, false, &r_bad);
    w.fma_ref = saved_fma;

    bool spirv_magic_ok = (UV_SPV_VS3D[0] == 0x07230203u &&
                           UV_SPV_FS3D[0] == 0x07230203u &&
                           UV_SPV_VK_FMA[0] == 0x07230203u &&
                           UV_SPV_VK_VRAM[0] == 0x07230203u &&
                           UV_SPV_RT_RAYQUERY[0] == 0x07230203u);
    bool all_ok = r_comb.passed && r_trans.passed && r_vram.passed &&
                  (!r_bad.passed && r_bad.math_mismatch) && spirv_magic_ok;

    printf("{\"ok\":%s,\"combinedPass\":%s,\"transientPass\":%s,\"vramPass\":%s,"
           "\"mismatchCaught\":%s,\"spirvMagicOk\":%s,\"shaderCount\":5,"
           "\"vramGbs\":%.1f,\"computeGflops\":%.1f,\"rtMrays\":%.1f}\n",
           all_ok ? "true" : "false",
           r_comb.passed ? "true" : "false",
           r_trans.passed ? "true" : "false",
           r_vram.passed ? "true" : "false",
           (!r_bad.passed && r_bad.math_mismatch) ? "true" : "false",
           spirv_magic_ok ? "true" : "false",
           r_vram.vram_gbs, r_comb.compute_gflops, r_comb.rt_mrays);
    return all_ok ? 0 : 1;
}

static int cmd_worker(int dev_index, int parent_pid, const char *stop_flag, bool simulate) {
    if (parent_pid > 0) {
        pthread_t pth;
        if (pthread_create(&pth, NULL, parent_watch_fn, (void *)(intptr_t)parent_pid) == 0) {
            pthread_detach(pth);
        }
    }

    worker_ctx_t w;
    memset(&w, 0, sizeof(w));
    pthread_mutex_init(&w.vk.queue_lock, NULL);
    w.device_index = dev_index;
    w.simulate = simulate;
    if (stop_flag && stop_flag[0]) {
        snprintf(w.stop_flag, sizeof(w.stop_flag), "%s", stop_flag);
    }

    char line[4096];
    while (fgets(line, sizeof(line), stdin) != NULL) {
        char op[64] = "";
        if (!json_get_str(line, "op", op, sizeof(op))) {
            printf("{\"ok\":false,\"workerPid\":%d,\"error\":\"Invalid JSON request\"}\n", (int)getpid());
            fflush(stdout);
            continue;
        }

        if (strcmp(op, "quit") == 0) {
            printf("{\"ok\":true,\"workerPid\":%d}\n", (int)getpid());
            fflush(stdout);
            break;
        }

        /* Restore Phase 0 deterministic reference hashes carried across TDR worker respawns */
        char hx[64];
        uint64_t hv = 0;
        if (json_get_str(line, "fmaRefHex", hx, sizeof(hx)) && parse_hex_u64(hx, &hv)) {
            w.has_fma_ref = true; w.fma_ref = hv;
        }
        if (json_get_str(line, "vramRefHex", hx, sizeof(hx)) && parse_hex_u64(hx, &hv)) {
            w.has_vram_ref = true; w.vram_ref = hv;
        }
        if (json_get_str(line, "rtRefHex", hx, sizeof(hx)) && parse_hex_u64(hx, &hv)) {
            w.has_rt_ref = true; w.rt_ref = hv;
        }

        if (strcmp(op, "init") == 0) {
            if (w.simulate) {
                printf("{\"ok\":true,\"workerPid\":%d,\"cudaAvailable\":true,\"tensorActive\":true,"
                       "\"rtCoresActive\":true,\"vulkan3dActive\":true,\"error\":\"\"}\n", (int)getpid());
                fflush(stdout);
                continue;
            }
            char ce[192] = "", ve[192] = "";
            bool cuda_ok = uv_env_flag("UV_DISABLE_CUDA") ? false : cuda_init(&w.cuda, w.device_index, ce, sizeof(ce));
            bool vk_ok = vk_init(&w.vk, w.device_index, !cuda_ok, ve, sizeof(ve));
            bool ok = cuda_ok || (vk_ok && w.vk.comp_active);
            char comb_err[420] = "", esc_err[512] = "";
            if (!ok) {
                snprintf(comb_err, sizeof(comb_err), "CUDA: %s; Vulkan: %s",
                         ce[0] ? ce : "ok", ve[0] ? ve : "ok");
                json_escape(comb_err, esc_err, sizeof(esc_err));
            }
            printf("{\"ok\":%s,\"workerPid\":%d,\"cudaAvailable\":%s,\"tensorActive\":%s,"
                   "\"rtCoresActive\":%s,\"vulkan3dActive\":%s,\"vulkanComputeFallback\":%s,\"error\":\"%s\"}\n",
                   ok ? "true" : "false", (int)getpid(),
                   cuda_ok ? "true" : "false",
                   (cuda_ok && w.cuda.tensor_active) ? "true" : "false",
                   w.vk.rt_active ? "true" : "false",
                   w.vk.gfx3d_active ? "true" : "false",
                   (!cuda_ok && w.vk.comp_active) ? "true" : "false",
                   esc_err);
            fflush(stdout);
        } else if (strcmp(op, "release") == 0) {
            vk_release(&w.vk);
            cuda_release(&w.cuda);
            printf("{\"ok\":true,\"workerPid\":%d}\n", (int)getpid());
            fflush(stdout);
        } else if (strcmp(op, "combined") == 0) {
            int dur_ms = json_get_int(line, "durationMs", 1000);
            bool cap_ref = json_get_bool(line, "captureRef", false);
            (void)json_get_double(line, "baselineTpPerMhz", 0.0);
            stress_res_t res;
            run_combined_stress(&w, dur_ms, cap_ref, &res);
            print_stress_json(&w, &res);
        } else if (strcmp(op, "transient") == 0) {
            int pulses = json_get_int(line, "pulses", 8);
            stress_res_t res;
            run_transient_gate(&w, pulses, &res);
            print_stress_json(&w, &res);
        } else if (strcmp(op, "vram") == 0) {
            int passes = json_get_int(line, "passes", 12);
            bool cap_ref = json_get_bool(line, "captureRef", false);
            stress_res_t res;
            run_vram_check(&w, passes, cap_ref, &res);
            print_stress_json(&w, &res);
        } else {
            char esc_op[96];
            json_escape(op, esc_op, sizeof(esc_op));
            printf("{\"ok\":false,\"workerPid\":%d,\"error\":\"Unknown op: %s\"}\n", (int)getpid(), esc_op);
            fflush(stdout);
        }
    }

    vk_release(&w.vk);
    cuda_release(&w.cuda);
    return 0;
}

static void print_usage(void) {
    printf("Usage: uv-gpustress [--probe | --worker | --selftest | --dump-spirv DIR]\n"
           "                    [--device-index N] [--parent-pid PID] [--stop-flag PATH] [--simulate]\n");
}

int main(int argc, char **argv) {
    int mode = 0; /* 1=probe, 2=worker, 3=selftest, 4=dump-spirv */
    int dev_index = 0;
    int parent_pid = 0;
    bool simulate = false;
    const char *stop_flag = "";
    const char *dump_dir = "";

    for (int i = 1; i < argc; i++) {
        if (strcmp(argv[i], "--help") == 0 || strcmp(argv[i], "-h") == 0) {
            print_usage();
            return 0;
        } else if (strcmp(argv[i], "--probe") == 0) {
            mode = 1;
        } else if (strcmp(argv[i], "--worker") == 0) {
            mode = 2;
        } else if (strcmp(argv[i], "--selftest") == 0) {
            mode = 3;
        } else if (strcmp(argv[i], "--dump-spirv") == 0 && i + 1 < argc) {
            mode = 4;
            dump_dir = argv[++i];
        } else if (strcmp(argv[i], "--device-index") == 0 && i + 1 < argc) {
            dev_index = atoi(argv[++i]);
            if (dev_index < 0) dev_index = 0;
        } else if (strcmp(argv[i], "--parent-pid") == 0 && i + 1 < argc) {
            parent_pid = atoi(argv[++i]);
        } else if (strcmp(argv[i], "--stop-flag") == 0 && i + 1 < argc) {
            stop_flag = argv[++i];
        } else if (strcmp(argv[i], "--simulate") == 0) {
            simulate = true;
        } else {
            fprintf(stderr, "Unknown argument: %s\n", argv[i]);
            return 2;
        }
    }

    if (mode == 1) return cmd_probe(dev_index, simulate);
    if (mode == 2) return cmd_worker(dev_index, parent_pid, stop_flag, simulate);
    if (mode == 3) return cmd_selftest();
    if (mode == 4) return cmd_dump_spirv(dump_dir);
    print_usage();
    return 0;
}
