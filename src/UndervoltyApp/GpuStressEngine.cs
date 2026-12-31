using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;
using System.Web.Script.Serialization;

namespace Undervolty.App
{
    public interface IGpuStressBackend : IDisposable
    {
        bool Initialize(out string error);
        void ResetContextsAfterTdr();
        void ReleaseGpuContexts();
        GpuStressRunResult RunCombinedStress(
            IGpuHardwareBackend hw,
            int durationMs,
            double baselineThroughputPerMhz,
            bool captureReferenceHash,
            Func<bool> stopRequested);
        GpuStressRunResult RunTransientCliffGate(
            IGpuHardwareBackend hw,
            int pulseCount,
            double baselineThroughputPerMhz,
            Func<bool> stopRequested);
        GpuStressRunResult RunVramBandwidthCheck(
            IGpuHardwareBackend hw,
            int passes,
            bool captureReferenceHash,
            Func<bool> stopRequested);
    }

    /// <summary>
    /// Built-in zero-dependency Windows GPU stress & deterministic checksum engine using
    /// nvcuda.dll (PTX JIT FP32/INT32 + sm_80+ Hardware Tensor Core mma.sync + GDDR7 VRAM kernels),
    /// vulkan-1.dll (VK_KHR_ray_query Hardware RT Core BVH traversal), and
    /// d3d11.dll + dxgi.dll + d3dcompiler_47.dll (offscreen 3D raster/pixel shader load).
    /// Pure safe C# 5 — zero external downloads, zero /unsafe required.
    /// </summary>
    public sealed class LiveGpuStressBackend : IGpuStressBackend
    {
        private const string PtxVramKernels =
            "\n" +
            ".visible .entry uv_vram_init(.param .u64 dstPtr, .param .u32 countWords, .param .u32 seed) {\n" +
            "  .reg .u32 %r<10>;\n" +
            "  .reg .u64 %rd<4>;\n" +
            "  .reg .pred %p0;\n" +
            "  ld.param.u64 %rd0, [dstPtr];\n" +
            "  ld.param.u32 %r0, [countWords];\n" +
            "  ld.param.u32 %r1, [seed];\n" +
            "  mov.u32 %r2, %ctaid.x;\n" +
            "  mov.u32 %r3, %ntid.x;\n" +
            "  mov.u32 %r4, %tid.x;\n" +
            "  mad.lo.u32 %r5, %r2, %r3, %r4;\n" +
            "  mov.u32 %r6, %nctaid.x;\n" +
            "  mul.lo.u32 %r6, %r6, %r3;\n" +
            "INIT_LOOP:\n" +
            "  setp.ge.u32 %p0, %r5, %r0;\n" +
            "  @%p0 bra INIT_DONE;\n" +
            "  xor.b32 %r7, %r5, %r1;\n" +
            "  mul.lo.u32 %r7, %r7, 2654435761;\n" +
            "  xor.b32 %r7, %r7, 0xA5A55A5A;\n" +
            "  mul.wide.u32 %rd1, %r5, 4;\n" +
            "  add.u64 %rd2, %rd0, %rd1;\n" +
            "  st.global.u32 [%rd2], %r7;\n" +
            "  add.u32 %r5, %r5, %r6;\n" +
            "  bra INIT_LOOP;\n" +
            "INIT_DONE:\n" +
            "  ret;\n" +
            "}\n" +
            "\n" +
            ".visible .entry uv_vram_stream(.param .u64 srcPtr, .param .u64 dstPtr, .param .u32 countWords, .param .u32 xorMask) {\n" +
            "  .reg .u32 %r<14>;\n" +
            "  .reg .u64 %rd<6>;\n" +
            "  .reg .pred %p0;\n" +
            "  ld.param.u64 %rd0, [srcPtr];\n" +
            "  ld.param.u64 %rd1, [dstPtr];\n" +
            "  ld.param.u32 %r0, [countWords];\n" +
            "  ld.param.u32 %r1, [xorMask];\n" +
            "  shr.u32 %r0, %r0, 2;\n" +
            "  mov.u32 %r2, %ctaid.x;\n" +
            "  mov.u32 %r3, %ntid.x;\n" +
            "  mov.u32 %r4, %tid.x;\n" +
            "  mad.lo.u32 %r5, %r2, %r3, %r4;\n" +
            "  mov.u32 %r6, %nctaid.x;\n" +
            "  mul.lo.u32 %r6, %r6, %r3;\n" +
            "STR_LOOP:\n" +
            "  setp.ge.u32 %p0, %r5, %r0;\n" +
            "  @%p0 bra STR_DONE;\n" +
            "  mul.wide.u32 %rd2, %r5, 16;\n" +
            "  add.u64 %rd3, %rd0, %rd2;\n" +
            "  add.u64 %rd4, %rd1, %rd2;\n" +
            "  ld.global.v4.u32 {%r7, %r8, %r9, %r10}, [%rd3];\n" +
            "  xor.b32 %r7, %r7, %r1;\n" +
            "  xor.b32 %r8, %r8, %r1;\n" +
            "  xor.b32 %r9, %r9, %r1;\n" +
            "  xor.b32 %r10, %r10, %r1;\n" +
            "  st.global.v4.u32 [%rd4], {%r7, %r8, %r9, %r10};\n" +
            "  add.u32 %r5, %r5, %r6;\n" +
            "  bra STR_LOOP;\n" +
            "STR_DONE:\n" +
            "  ret;\n" +
            "}\n" +
            "\n" +
            ".visible .entry uv_vram_checksum(.param .u64 srcPtr, .param .u64 outHashPtr, .param .u32 countWords) {\n" +
            "  .reg .u32 %r<10>;\n" +
            "  .reg .u64 %rd<5>;\n" +
            "  .reg .pred %p0;\n" +
            "  ld.param.u64 %rd0, [srcPtr];\n" +
            "  ld.param.u64 %rd1, [outHashPtr];\n" +
            "  ld.param.u32 %r0, [countWords];\n" +
            "  mov.u32 %r2, %ctaid.x;\n" +
            "  mov.u32 %r3, %ntid.x;\n" +
            "  mov.u32 %r4, %tid.x;\n" +
            "  mad.lo.u32 %r5, %r2, %r3, %r4;\n" +
            "  mov.u32 %r8, %r5;\n" +
            "  mov.u32 %r6, %nctaid.x;\n" +
            "  mul.lo.u32 %r6, %r6, %r3;\n" +
            "  mov.u32 %r9, 2166136261;\n" +
            "CHK_LOOP:\n" +
            "  setp.ge.u32 %p0, %r5, %r0;\n" +
            "  @%p0 bra CHK_DONE;\n" +
            "  mul.wide.u32 %rd2, %r5, 4;\n" +
            "  add.u64 %rd3, %rd0, %rd2;\n" +
            "  ld.global.u32 %r7, [%rd3];\n" +
            "  xor.b32 %r9, %r9, %r7;\n" +
            "  mul.lo.u32 %r9, %r9, 16777619;\n" +
            "  add.u32 %r5, %r5, %r6;\n" +
            "  bra CHK_LOOP;\n" +
            "CHK_DONE:\n" +
            "  mul.wide.u32 %rd2, %r8, 4;\n" +
            "  add.u64 %rd3, %rd1, %rd2;\n" +
            "  st.global.u32 [%rd3], %r9;\n" +
            "  ret;\n" +
            "}\n";

        private const string PtxSourceSm75 =
            ".version 7.0\n" +
            ".target sm_75\n" +
            ".address_size 64\n" +
            "\n" +
            ".visible .entry uv_fma_check(.param .u64 outPtr, .param .u32 iters, .param .u32 seed) {\n" +
            "  .shared .u32 sdata[256];\n" +
            "  .reg .u32 %r<18>;\n" +
            "  .reg .u64 %rd<5>;\n" +
            "  .reg .f32 %f<20>;\n" +
            "  .reg .pred %p0;\n" +
            "  ld.param.u64 %rd0, [outPtr];\n" +
            "  ld.param.u32 %r0, [iters];\n" +
            "  ld.param.u32 %r1, [seed];\n" +
            "  mov.u32 %r2, %ctaid.x;\n" +
            "  mov.u32 %r3, %ntid.x;\n" +
            "  mov.u32 %r4, %tid.x;\n" +
            "  mad.lo.u32 %r5, %r2, %r3, %r4;\n" +
            "  add.u32 %r6, %r5, %r1;\n" +
            "  and.b32 %r13, %r6, 1023; cvt.rn.f32.u32 %f0, %r13; fma.rn.f32 %f0, %f0, 0f3B400000, 0fBFC00000;\n" +
            "  add.u32 %r6, %r6, 131; and.b32 %r13, %r6, 1023; cvt.rn.f32.u32 %f1, %r13; fma.rn.f32 %f1, %f1, 0f3B400000, 0fBFC00000;\n" +
            "  add.u32 %r6, %r6, 131; and.b32 %r13, %r6, 1023; cvt.rn.f32.u32 %f2, %r13; fma.rn.f32 %f2, %f2, 0f3B400000, 0fBFC00000;\n" +
            "  add.u32 %r6, %r6, 131; and.b32 %r13, %r6, 1023; cvt.rn.f32.u32 %f3, %r13; fma.rn.f32 %f3, %f3, 0f3B400000, 0fBFC00000;\n" +
            "  add.u32 %r6, %r6, 131; and.b32 %r13, %r6, 1023; cvt.rn.f32.u32 %f4, %r13; fma.rn.f32 %f4, %f4, 0f3B400000, 0fBFC00000;\n" +
            "  add.u32 %r6, %r6, 131; and.b32 %r13, %r6, 1023; cvt.rn.f32.u32 %f5, %r13; fma.rn.f32 %f5, %f5, 0f3B400000, 0fBFC00000;\n" +
            "  add.u32 %r6, %r6, 131; and.b32 %r13, %r6, 1023; cvt.rn.f32.u32 %f6, %r13; fma.rn.f32 %f6, %f6, 0f3B400000, 0fBFC00000;\n" +
            "  add.u32 %r6, %r6, 131; and.b32 %r13, %r6, 1023; cvt.rn.f32.u32 %f7, %r13; fma.rn.f32 %f7, %f7, 0f3B400000, 0fBFC00000;\n" +
            "  mov.f32 %f16, 0f3CF5C28F;\n" +
            "  mov.f32 %f17, 0f3FEE147B;\n" +
            "  mul.lo.u32 %r6, %r5, 2654435761;\n" +
            "  xor.b32 %r8, %r6, %r1;\n" +
            "  add.u32 %r13, %r1, 2654435769; xor.b32 %r9, %r6, %r13;\n" +
            "  add.u32 %r13, %r13, 2654435769; xor.b32 %r10, %r6, %r13;\n" +
            "  add.u32 %r13, %r13, 2654435769; xor.b32 %r11, %r6, %r13;\n" +
            "  mov.u32 %r7, 0;\n" +
            "FMA_LOOP:\n" +
            "  setp.ge.u32 %p0, %r7, %r0;\n" +
            "  @%p0 bra FMA_DONE;\n" +
            "  fma.rn.f32 %f8,  %f16, %f1, %f17;\n" +
            "  fma.rn.f32 %f9,  %f16, %f2, %f17;\n" +
            "  fma.rn.f32 %f10, %f16, %f3, %f17;\n" +
            "  fma.rn.f32 %f11, %f16, %f4, %f17;\n" +
            "  fma.rn.f32 %f12, %f16, %f5, %f17;\n" +
            "  fma.rn.f32 %f13, %f16, %f6, %f17;\n" +
            "  fma.rn.f32 %f14, %f16, %f7, %f17;\n" +
            "  fma.rn.f32 %f15, %f16, %f0, %f17;\n" +
            "  neg.f32 %f18, %f0; fma.rn.f32 %f0, %f18, %f0, %f8;\n" +
            "  neg.f32 %f18, %f1; fma.rn.f32 %f1, %f18, %f1, %f9;\n" +
            "  neg.f32 %f18, %f2; fma.rn.f32 %f2, %f18, %f2, %f10;\n" +
            "  neg.f32 %f18, %f3; fma.rn.f32 %f3, %f18, %f3, %f11;\n" +
            "  neg.f32 %f18, %f4; fma.rn.f32 %f4, %f18, %f4, %f12;\n" +
            "  neg.f32 %f18, %f5; fma.rn.f32 %f5, %f18, %f5, %f13;\n" +
            "  neg.f32 %f18, %f6; fma.rn.f32 %f6, %f18, %f6, %f14;\n" +
            "  neg.f32 %f18, %f7; fma.rn.f32 %f7, %f18, %f7, %f15;\n" +
            "  mad.lo.u32 %r8, %r8, 1664525, 1013904223;\n" +
            "  shr.u32 %r13, %r9, 13; xor.b32 %r9, %r9, %r13; mad.lo.u32 %r9, %r9, 2246822519, %r8;\n" +
            "  mul.lo.u32 %r10, %r10, 2654435761; xor.b32 %r10, %r10, %r9;\n" +
            "  add.u32 %r11, %r11, %r10; mul.lo.u32 %r11, %r11, 3266489917; shr.u32 %r14, %r8, 7; xor.b32 %r11, %r11, %r14;\n" +
            "  add.u32 %r7, %r7, 1;\n" +
            "  bra FMA_LOOP;\n" +
            "FMA_DONE:\n" +
            "  mov.u32 %r12, 2166136261;\n" +
            "  mov.b32 %r13, %f0; xor.b32 %r12, %r12, %r13; mul.lo.u32 %r12, %r12, 16777619;\n" +
            "  mov.b32 %r13, %f1; xor.b32 %r12, %r12, %r13; mul.lo.u32 %r12, %r12, 16777619;\n" +
            "  mov.b32 %r13, %f2; xor.b32 %r12, %r12, %r13; mul.lo.u32 %r12, %r12, 16777619;\n" +
            "  mov.b32 %r13, %f3; xor.b32 %r12, %r12, %r13; mul.lo.u32 %r12, %r12, 16777619;\n" +
            "  mov.b32 %r13, %f4; xor.b32 %r12, %r12, %r13; mul.lo.u32 %r12, %r12, 16777619;\n" +
            "  mov.b32 %r13, %f5; xor.b32 %r12, %r12, %r13; mul.lo.u32 %r12, %r12, 16777619;\n" +
            "  mov.b32 %r13, %f6; xor.b32 %r12, %r12, %r13; mul.lo.u32 %r12, %r12, 16777619;\n" +
            "  mov.b32 %r13, %f7; xor.b32 %r12, %r12, %r13; mul.lo.u32 %r12, %r12, 16777619;\n" +
            "  xor.b32 %r12, %r12, %r8;  mul.lo.u32 %r12, %r12, 16777619;\n" +
            "  xor.b32 %r12, %r12, %r9;  mul.lo.u32 %r12, %r12, 16777619;\n" +
            "  xor.b32 %r12, %r12, %r10; mul.lo.u32 %r12, %r12, 16777619;\n" +
            "  xor.b32 %r12, %r12, %r11; mul.lo.u32 %r12, %r12, 16777619;\n" +
            "  mov.u64 %rd1, sdata;\n" +
            "  mul.wide.u32 %rd2, %r4, 4;\n" +
            "  add.u64 %rd3, %rd1, %rd2;\n" +
            "  st.shared.u32 [%rd3], %r12;\n" +
            "  bar.sync 0;\n" +
            "  setp.ne.u32 %p0, %r4, 0;\n" +
            "  @%p0 bra FMA_RET;\n" +
            "  mov.u32 %r12, 2166136261;\n" +
            "  mov.u32 %r7, 0;\n" +
            "RED_LOOP:\n" +
            "  setp.ge.u32 %p0, %r7, %r3;\n" +
            "  @%p0 bra RED_DONE;\n" +
            "  mul.wide.u32 %rd2, %r7, 4;\n" +
            "  add.u64 %rd3, %rd1, %rd2;\n" +
            "  ld.shared.u32 %r13, [%rd3];\n" +
            "  xor.b32 %r12, %r12, %r13;\n" +
            "  mul.lo.u32 %r12, %r12, 16777619;\n" +
            "  add.u32 %r7, %r7, 1;\n" +
            "  bra RED_LOOP;\n" +
            "RED_DONE:\n" +
            "  mul.wide.u32 %rd2, %r2, 4;\n" +
            "  add.u64 %rd3, %rd0, %rd2;\n" +
            "  st.global.u32 [%rd3], %r12;\n" +
            "FMA_RET:\n" +
            "  ret;\n" +
            "}\n" + PtxVramKernels;

        private const string PtxSourceSm80Tensor =
            ".version 8.0\n" +
            ".target sm_80\n" +
            ".address_size 64\n" +
            "\n" +
            ".visible .entry uv_fma_check(.param .u64 outPtr, .param .u32 iters, .param .u32 seed) {\n" +
            "  .shared .u32 sdata[256];\n" +
            "  .reg .u32 %r<18>;\n" +
            "  .reg .b32 %hm<6>;\n" +
            "  .reg .u64 %rd<5>;\n" +
            "  .reg .f32 %f<24>;\n" +
            "  .reg .pred %p0;\n" +
            "  ld.param.u64 %rd0, [outPtr];\n" +
            "  ld.param.u32 %r0, [iters];\n" +
            "  ld.param.u32 %r1, [seed];\n" +
            "  mov.u32 %r2, %ctaid.x;\n" +
            "  mov.u32 %r3, %ntid.x;\n" +
            "  mov.u32 %r4, %tid.x;\n" +
            "  mad.lo.u32 %r5, %r2, %r3, %r4;\n" +
            "  add.u32 %r6, %r5, %r1;\n" +
            "  and.b32 %r13, %r6, 1023; cvt.rn.f32.u32 %f0, %r13; fma.rn.f32 %f0, %f0, 0f3B400000, 0fBFC00000;\n" +
            "  add.u32 %r6, %r6, 131; and.b32 %r13, %r6, 1023; cvt.rn.f32.u32 %f1, %r13; fma.rn.f32 %f1, %f1, 0f3B400000, 0fBFC00000;\n" +
            "  add.u32 %r6, %r6, 131; and.b32 %r13, %r6, 1023; cvt.rn.f32.u32 %f2, %r13; fma.rn.f32 %f2, %f2, 0f3B400000, 0fBFC00000;\n" +
            "  add.u32 %r6, %r6, 131; and.b32 %r13, %r6, 1023; cvt.rn.f32.u32 %f3, %r13; fma.rn.f32 %f3, %f3, 0f3B400000, 0fBFC00000;\n" +
            "  add.u32 %r6, %r6, 131; and.b32 %r13, %r6, 1023; cvt.rn.f32.u32 %f4, %r13; fma.rn.f32 %f4, %f4, 0f3B400000, 0fBFC00000;\n" +
            "  add.u32 %r6, %r6, 131; and.b32 %r13, %r6, 1023; cvt.rn.f32.u32 %f5, %r13; fma.rn.f32 %f5, %f5, 0f3B400000, 0fBFC00000;\n" +
            "  add.u32 %r6, %r6, 131; and.b32 %r13, %r6, 1023; cvt.rn.f32.u32 %f6, %r13; fma.rn.f32 %f6, %f6, 0f3B400000, 0fBFC00000;\n" +
            "  add.u32 %r6, %r6, 131; and.b32 %r13, %r6, 1023; cvt.rn.f32.u32 %f7, %r13; fma.rn.f32 %f7, %f7, 0f3B400000, 0fBFC00000;\n" +
            "  mov.f32 %f16, 0f3CF5C28F;\n" +
            "  mov.f32 %f17, 0f3FEE147B;\n" +
            "  mov.f32 %f20, 0f00000000; mov.f32 %f21, 0f00000000; mov.f32 %f22, 0f00000000; mov.f32 %f23, 0f00000000;\n" +
            "  mul.lo.u32 %r6, %r5, 2654435761;\n" +
            "  xor.b32 %r8, %r6, %r1;\n" +
            "  add.u32 %r13, %r1, 2654435769; xor.b32 %r9, %r6, %r13;\n" +
            "  add.u32 %r13, %r13, 2654435769; xor.b32 %r10, %r6, %r13;\n" +
            "  add.u32 %r13, %r13, 2654435769; xor.b32 %r11, %r6, %r13;\n" +
            "  mov.u32 %r7, 0;\n" +
            "FMA_LOOP:\n" +
            "  setp.ge.u32 %p0, %r7, %r0;\n" +
            "  @%p0 bra FMA_DONE;\n" +
            "  fma.rn.f32 %f8,  %f16, %f1, %f17;\n" +
            "  fma.rn.f32 %f9,  %f16, %f2, %f17;\n" +
            "  fma.rn.f32 %f10, %f16, %f3, %f17;\n" +
            "  fma.rn.f32 %f11, %f16, %f4, %f17;\n" +
            "  fma.rn.f32 %f12, %f16, %f5, %f17;\n" +
            "  fma.rn.f32 %f13, %f16, %f6, %f17;\n" +
            "  fma.rn.f32 %f14, %f16, %f7, %f17;\n" +
            "  fma.rn.f32 %f15, %f16, %f0, %f17;\n" +
            "  neg.f32 %f18, %f0; fma.rn.f32 %f0, %f18, %f0, %f8;\n" +
            "  neg.f32 %f18, %f1; fma.rn.f32 %f1, %f18, %f1, %f9;\n" +
            "  neg.f32 %f18, %f2; fma.rn.f32 %f2, %f18, %f2, %f10;\n" +
            "  neg.f32 %f18, %f3; fma.rn.f32 %f3, %f18, %f3, %f11;\n" +
            "  neg.f32 %f18, %f4; fma.rn.f32 %f4, %f18, %f4, %f12;\n" +
            "  neg.f32 %f18, %f5; fma.rn.f32 %f5, %f18, %f5, %f13;\n" +
            "  neg.f32 %f18, %f6; fma.rn.f32 %f6, %f18, %f6, %f14;\n" +
            "  neg.f32 %f18, %f7; fma.rn.f32 %f7, %f18, %f7, %f15;\n" +
            "  mul.rn.f32 %f20, %f20, 0f3F000000; mul.rn.f32 %f21, %f21, 0f3F000000;\n" +
            "  mul.rn.f32 %f22, %f22, 0f3F000000; mul.rn.f32 %f23, %f23, 0f3F000000;\n" +
            "  cvt.rn.f16x2.f32 %hm0, %f0, %f1;\n" +
            "  cvt.rn.f16x2.f32 %hm1, %f2, %f3;\n" +
            "  cvt.rn.f16x2.f32 %hm2, %f4, %f5;\n" +
            "  cvt.rn.f16x2.f32 %hm3, %f6, %f7;\n" +
            "  mma.sync.aligned.m16n8k16.row.col.f32.f16.f16.f32 {%f20, %f21, %f22, %f23}, {%hm0, %hm1, %hm2, %hm3}, {%hm0, %hm1}, {%f20, %f21, %f22, %f23};\n" +
            "  mad.lo.u32 %r8, %r8, 1664525, 1013904223;\n" +
            "  shr.u32 %r13, %r9, 13; xor.b32 %r9, %r9, %r13; mad.lo.u32 %r9, %r9, 2246822519, %r8;\n" +
            "  mul.lo.u32 %r10, %r10, 2654435761; xor.b32 %r10, %r10, %r9;\n" +
            "  add.u32 %r11, %r11, %r10; mul.lo.u32 %r11, %r11, 3266489917; shr.u32 %r14, %r8, 7; xor.b32 %r11, %r11, %r14;\n" +
            "  add.u32 %r7, %r7, 1;\n" +
            "  bra FMA_LOOP;\n" +
            "FMA_DONE:\n" +
            "  mov.u32 %r12, 2166136261;\n" +
            "  mov.b32 %r13, %f0; xor.b32 %r12, %r12, %r13; mul.lo.u32 %r12, %r12, 16777619;\n" +
            "  mov.b32 %r13, %f1; xor.b32 %r12, %r12, %r13; mul.lo.u32 %r12, %r12, 16777619;\n" +
            "  mov.b32 %r13, %f2; xor.b32 %r12, %r12, %r13; mul.lo.u32 %r12, %r12, 16777619;\n" +
            "  mov.b32 %r13, %f3; xor.b32 %r12, %r12, %r13; mul.lo.u32 %r12, %r12, 16777619;\n" +
            "  mov.b32 %r13, %f4; xor.b32 %r12, %r12, %r13; mul.lo.u32 %r12, %r12, 16777619;\n" +
            "  mov.b32 %r13, %f5; xor.b32 %r12, %r12, %r13; mul.lo.u32 %r12, %r12, 16777619;\n" +
            "  mov.b32 %r13, %f6; xor.b32 %r12, %r12, %r13; mul.lo.u32 %r12, %r12, 16777619;\n" +
            "  mov.b32 %r13, %f7; xor.b32 %r12, %r12, %r13; mul.lo.u32 %r12, %r12, 16777619;\n" +
            "  mov.b32 %r13, %f20; xor.b32 %r12, %r12, %r13; mul.lo.u32 %r12, %r12, 16777619;\n" +
            "  mov.b32 %r13, %f21; xor.b32 %r12, %r12, %r13; mul.lo.u32 %r12, %r12, 16777619;\n" +
            "  mov.b32 %r13, %f22; xor.b32 %r12, %r12, %r13; mul.lo.u32 %r12, %r12, 16777619;\n" +
            "  mov.b32 %r13, %f23; xor.b32 %r12, %r12, %r13; mul.lo.u32 %r12, %r12, 16777619;\n" +
            "  xor.b32 %r12, %r12, %r8;  mul.lo.u32 %r12, %r12, 16777619;\n" +
            "  xor.b32 %r12, %r12, %r9;  mul.lo.u32 %r12, %r12, 16777619;\n" +
            "  xor.b32 %r12, %r12, %r10; mul.lo.u32 %r12, %r12, 16777619;\n" +
            "  xor.b32 %r12, %r12, %r11; mul.lo.u32 %r12, %r12, 16777619;\n" +
            "  mov.u64 %rd1, sdata;\n" +
            "  mul.wide.u32 %rd2, %r4, 4;\n" +
            "  add.u64 %rd3, %rd1, %rd2;\n" +
            "  st.shared.u32 [%rd3], %r12;\n" +
            "  bar.sync 0;\n" +
            "  setp.ne.u32 %p0, %r4, 0;\n" +
            "  @%p0 bra FMA_RET;\n" +
            "  mov.u32 %r12, 2166136261;\n" +
            "  mov.u32 %r7, 0;\n" +
            "RED_LOOP:\n" +
            "  setp.ge.u32 %p0, %r7, %r3;\n" +
            "  @%p0 bra RED_DONE;\n" +
            "  mul.wide.u32 %rd2, %r7, 4;\n" +
            "  add.u64 %rd3, %rd1, %rd2;\n" +
            "  ld.shared.u32 %r13, [%rd3];\n" +
            "  xor.b32 %r12, %r12, %r13;\n" +
            "  mul.lo.u32 %r12, %r12, 16777619;\n" +
            "  add.u32 %r7, %r7, 1;\n" +
            "  bra RED_LOOP;\n" +
            "RED_DONE:\n" +
            "  mul.wide.u32 %rd2, %r2, 4;\n" +
            "  add.u64 %rd3, %rd0, %rd2;\n" +
            "  st.global.u32 [%rd3], %r12;\n" +
            "FMA_RET:\n" +
            "  ret;\n" +
            "}\n" + PtxVramKernels;

        private const string HlslSource =
            "struct VSOut { float4 pos : SV_POSITION; float2 uv : TEXCOORD0; };\n" +
            "VSOut VSMain(uint id : SV_VertexID) {\n" +
            "  VSOut o;\n" +
            "  o.uv = float2((id << 1) & 2, id & 2);\n" +
            "  o.pos = float4(o.uv * float2(2.0, -2.0) + float2(-1.0, 1.0), 0.0, 1.0);\n" +
            "  return o;\n" +
            "}\n" +
            "float4 PSMain(VSOut i) : SV_TARGET {\n" +
            "  float3 p = float3(i.uv * 4.0 - 2.0, 0.37);\n" +
            "  float3 acc = float3(0.0, 0.0, 0.0);\n" +
            "  [loop] for (int k = 0; k < 224; k++) {\n" +
            "    float d = max(dot(p, p), 0.125);\n" +
            "    p = abs(p) / d - float3(0.84, 0.71, 0.63);\n" +
            "    acc += sin(p * 3.1415926) * cos(p.yzx * 2.7182818);\n" +
            "    p = p.yzx * 0.995 + float3(0.01, -0.015, 0.02);\n" +
            "  }\n" +
            "  return float4(saturate(acc * 0.015 + 0.5), 1.0);\n" +
            "}\n";

        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        private static extern IntPtr LoadLibraryW(string lpLibFileName);

        [DllImport("kernel32.dll", CharSet = CharSet.Ansi, SetLastError = true)]
        private static extern IntPtr GetProcAddress(IntPtr hModule, string procName);

        [DllImport("dxgi.dll", CallingConvention = CallingConvention.StdCall)]
        private static extern int CreateDXGIFactory1(ref Guid riid, out IntPtr ppFactory);

        [DllImport("d3d11.dll", CallingConvention = CallingConvention.StdCall)]
        private static extern int D3D11CreateDevice(
            IntPtr pAdapter, int driverType, IntPtr software, uint flags,
            int[] featureLevels, uint featureLevelsCount, uint sdkVersion,
            out IntPtr ppDevice, out int pFeatureLevel, out IntPtr ppImmediateContext);

        [DllImport("d3dcompiler_47.dll", CallingConvention = CallingConvention.StdCall)]
        private static extern int D3DCompile(
            IntPtr pSrcData, UIntPtr srcDataSize,
            [MarshalAs(UnmanagedType.LPStr)] string pSourceName,
            IntPtr pDefines, IntPtr pInclude,
            [MarshalAs(UnmanagedType.LPStr)] string pEntrypoint,
            [MarshalAs(UnmanagedType.LPStr)] string pTarget,
            uint flags1, uint flags2,
            out IntPtr ppCode, out IntPtr ppErrorMsgs);

        [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
        private struct DXGI_ADAPTER_DESC1
        {
            [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 128)]
            public string Description;
            public uint VendorId;
            public uint DeviceId;
            public uint SubSysId;
            public uint Revision;
            public UIntPtr DedicatedVideoMemory;
            public UIntPtr DedicatedSystemMemory;
            public UIntPtr SharedSystemMemory;
            public uint AdapterLuidLow;
            public int AdapterLuidHigh;
            public uint Flags;
        }

        [StructLayout(LayoutKind.Sequential)]
        private struct D3D11_TEXTURE2D_DESC
        {
            public uint Width;
            public uint Height;
            public uint MipLevels;
            public uint ArraySize;
            public uint Format;
            public uint SampleCount;
            public uint SampleQuality;
            public uint Usage;
            public uint BindFlags;
            public uint CPUAccessFlags;
            public uint MiscFlags;
        }

        [StructLayout(LayoutKind.Sequential)]
        private struct D3D11_VIEWPORT
        {
            public float TopLeftX;
            public float TopLeftY;
            public float Width;
            public float Height;
            public float MinDepth;
            public float MaxDepth;
        }

        [StructLayout(LayoutKind.Sequential)]
        private struct D3D11_QUERY_DESC
        {
            public uint Query;
            public uint MiscFlags;
        }

        // CUDA Driver API delegates
        [UnmanagedFunctionPointer(CallingConvention.StdCall)] private delegate int CuInitFn(uint flags);
        [UnmanagedFunctionPointer(CallingConvention.StdCall)] private delegate int CuDeviceGetFn(out int dev, int ordinal);
        [UnmanagedFunctionPointer(CallingConvention.StdCall)] private delegate int CuDeviceComputeCapabilityFn(out int major, out int minor, int dev);
        [UnmanagedFunctionPointer(CallingConvention.StdCall)] private delegate int CuCtxCreateFn(out IntPtr ctx, uint flags, int dev);
        [UnmanagedFunctionPointer(CallingConvention.StdCall)] private delegate int CuCtxDestroyFn(IntPtr ctx);
        [UnmanagedFunctionPointer(CallingConvention.StdCall)] private delegate int CuCtxSetCurrentFn(IntPtr ctx);
        [UnmanagedFunctionPointer(CallingConvention.StdCall)] private delegate int CuModuleLoadDataFn(out IntPtr mod, IntPtr image);
        [UnmanagedFunctionPointer(CallingConvention.StdCall)] private delegate int CuModuleUnloadFn(IntPtr mod);
        [UnmanagedFunctionPointer(CallingConvention.StdCall)] private delegate int CuModuleGetFunctionFn(out IntPtr fn, IntPtr mod, string name);
        [UnmanagedFunctionPointer(CallingConvention.StdCall)] private delegate int CuMemAllocFn(out ulong dptr, UIntPtr bytesize);
        [UnmanagedFunctionPointer(CallingConvention.StdCall)] private delegate int CuMemFreeFn(ulong dptr);
        [UnmanagedFunctionPointer(CallingConvention.StdCall)] private delegate int CuMemcpyDtoHFn(IntPtr dst, ulong src, UIntPtr bytes);
        [UnmanagedFunctionPointer(CallingConvention.StdCall)] private delegate int CuLaunchKernelFn(
            IntPtr f, uint gx, uint gy, uint gz, uint bx, uint by, uint bz,
            uint sharedMem, IntPtr stream, IntPtr[] kernelParams, IntPtr extra);
        [UnmanagedFunctionPointer(CallingConvention.StdCall)] private delegate int CuCtxSyncFn();
        [UnmanagedFunctionPointer(CallingConvention.StdCall)] private delegate int CuEventCreateFn(out IntPtr phEvent, uint flags);
        [UnmanagedFunctionPointer(CallingConvention.StdCall)] private delegate int CuEventRecordFn(IntPtr hEvent, IntPtr hStream);
        [UnmanagedFunctionPointer(CallingConvention.StdCall)] private delegate int CuEventSyncFn(IntPtr hEvent);
        [UnmanagedFunctionPointer(CallingConvention.StdCall)] private delegate int CuEventElapsedTimeFn(out float pMilliseconds, IntPtr hStart, IntPtr hEnd);
        [UnmanagedFunctionPointer(CallingConvention.StdCall)] private delegate int CuEventDestroyFn(IntPtr hEvent);

        // COM vtable delegates (empirically verified on Windows x64)
        [UnmanagedFunctionPointer(CallingConvention.StdCall)] private delegate uint ReleaseFn(IntPtr self);
        [UnmanagedFunctionPointer(CallingConvention.StdCall)] private delegate int EnumAdapters1Fn(IntPtr fac, uint idx, out IntPtr adapter);
        [UnmanagedFunctionPointer(CallingConvention.StdCall)] private delegate int GetDesc1Fn(IntPtr adapter, out DXGI_ADAPTER_DESC1 desc);
        [UnmanagedFunctionPointer(CallingConvention.StdCall)] private delegate IntPtr BlobGetPtrFn(IntPtr self);
        [UnmanagedFunctionPointer(CallingConvention.StdCall)] private delegate UIntPtr BlobGetSizeFn(IntPtr self);
        [UnmanagedFunctionPointer(CallingConvention.StdCall)] private delegate int CreateTex2DFn(IntPtr dev, ref D3D11_TEXTURE2D_DESC desc, IntPtr init, out IntPtr tex);
        [UnmanagedFunctionPointer(CallingConvention.StdCall)] private delegate int CreateRtvFn(IntPtr dev, IntPtr res, IntPtr desc, out IntPtr rtv);
        [UnmanagedFunctionPointer(CallingConvention.StdCall)] private delegate int CreateVsFn(IntPtr dev, IntPtr code, UIntPtr len, IntPtr linkage, out IntPtr vs);
        [UnmanagedFunctionPointer(CallingConvention.StdCall)] private delegate int CreatePsFn(IntPtr dev, IntPtr code, UIntPtr len, IntPtr linkage, out IntPtr ps);
        [UnmanagedFunctionPointer(CallingConvention.StdCall)] private delegate int CreateQueryFn(IntPtr dev, ref D3D11_QUERY_DESC desc, out IntPtr q);
        [UnmanagedFunctionPointer(CallingConvention.StdCall)] private delegate int GetDeviceRemovedReasonFn(IntPtr dev);
        [UnmanagedFunctionPointer(CallingConvention.StdCall)] private delegate void PsSetShaderFn(IntPtr ctx, IntPtr ps, IntPtr classes, uint numClasses);
        [UnmanagedFunctionPointer(CallingConvention.StdCall)] private delegate void VsSetShaderFn(IntPtr ctx, IntPtr vs, IntPtr classes, uint numClasses);
        [UnmanagedFunctionPointer(CallingConvention.StdCall)] private delegate void DrawFn(IntPtr ctx, uint vertexCount, uint startVertex);
        [UnmanagedFunctionPointer(CallingConvention.StdCall)] private delegate void IaSetTopoFn(IntPtr ctx, uint topo);
        [UnmanagedFunctionPointer(CallingConvention.StdCall)] private delegate void EndAsyncFn(IntPtr ctx, IntPtr asyncObj);
        [UnmanagedFunctionPointer(CallingConvention.StdCall)] private delegate int GetDataAsyncFn(IntPtr ctx, IntPtr asyncObj, IntPtr data, uint size, uint flags);
        [UnmanagedFunctionPointer(CallingConvention.StdCall)] private delegate void OmSetRtFn(IntPtr ctx, uint numViews, IntPtr[] rtvs, IntPtr dsv);
        [UnmanagedFunctionPointer(CallingConvention.StdCall)] private delegate void RsSetVpFn(IntPtr ctx, uint numVps, ref D3D11_VIEWPORT vp);
        [UnmanagedFunctionPointer(CallingConvention.StdCall)] private delegate void ClearRtvFn(IntPtr ctx, IntPtr rtv, float[] rgba);
        [UnmanagedFunctionPointer(CallingConvention.StdCall)] private delegate void FlushFn(IntPtr ctx);

        private readonly int _deviceIndex;
        private IntPtr _cudaLib;
        private CuInitFn _cuInit;
        private CuDeviceGetFn _cuDevGet;
        private CuDeviceComputeCapabilityFn _cuDevComputeCap;
        private CuCtxCreateFn _cuCtxCreate;
        private CuCtxDestroyFn _cuCtxDestroy;
        private CuCtxSetCurrentFn _cuCtxSetCurrent;
        private CuModuleLoadDataFn _cuModLoad;
        private CuModuleUnloadFn _cuModUnload;
        private CuModuleGetFunctionFn _cuModGetFn;
        private CuMemAllocFn _cuMemAlloc;
        private CuMemFreeFn _cuMemFree;
        private CuMemcpyDtoHFn _cuMemcpyDtoH;
        private CuLaunchKernelFn _cuLaunch;
        private CuCtxSyncFn _cuCtxSync;
        private CuEventCreateFn _cuEventCreate;
        private CuEventRecordFn _cuEventRecord;
        private CuEventSyncFn _cuEventSync;
        private CuEventElapsedTimeFn _cuEventElapsed;
        private CuEventDestroyFn _cuEventDestroy;

        private IntPtr _cudaCtx;
        private IntPtr _cudaMod;
        private IntPtr _fnFma;
        private IntPtr _fnVramInit;
        private IntPtr _fnVramStream;
        private IntPtr _fnVramChecksum;

        private readonly object _d3dSyncLock = new object();
        private IntPtr _d3dDev;
        private IntPtr _d3dCtx;
        private IntPtr _d3dTex;
        private IntPtr _d3dRtv;
        private IntPtr _d3dVs;
        private IntPtr _d3dPs;
        private IntPtr _d3dEventQuery;

        private bool _hasFmaRefHash;
        private ulong _fmaRefHash;
        private bool _hasVramRefHash;
        private ulong _vramRefHash;
        private bool _hasRtRefHash;
        private ulong _rtRefHash;
        private int _ccMajor;
        private int _ccMinor;
        private bool _tensorCoresActive;
        private VulkanRtCoreStress _vulkanRt;

        public bool HasFmaRefHash { get { return _hasFmaRefHash; } }
        public ulong LastFmaRefHash { get { return _fmaRefHash; } }
        public bool HasVramRefHash { get { return _hasVramRefHash; } }
        public ulong LastVramRefHash { get { return _vramRefHash; } }
        public bool HasRtRefHash { get { return _hasRtRefHash; } }
        public ulong LastRtRefHash { get { return _rtRefHash; } }
        public int ComputeCapabilityMajor { get { return _ccMajor; } }
        public int ComputeCapabilityMinor { get { return _ccMinor; } }
        public bool TensorCoresActive { get { return _tensorCoresActive; } }
        public bool RtCoresActive { get { return _vulkanRt != null && _vulkanRt.IsActive; } }

        public void SetReferenceHashes(bool hasFma, ulong fma, bool hasVram, ulong vram, bool hasRt, ulong rt)
        {
            if (hasFma)
            {
                _hasFmaRefHash = true;
                _fmaRefHash = fma;
            }
            if (hasVram)
            {
                _hasVramRefHash = true;
                _vramRefHash = vram;
            }
            if (hasRt)
            {
                _hasRtRefHash = true;
                _rtRefHash = rt;
            }
        }

        private const uint FmaBlocks = 1024u;
        private const uint FmaThreads = 256u;
        private const uint FmaItersPerLaunch = 16000u;
        private const uint FmaItersPerLaunchTensor = 8000u;
        private const uint FmaSeed = 0x5080CAFEu;

        // 192 MB per buffer (384 MB combined read+write working set > RTX 5080 64 MB L2 cache)
        private const uint VramBufferWords = 48u * 1024u * 1024u; // 48M uint32 = 192 MB
        private const uint VramSeed = 0x2C0210DEu;
        private const uint VramXorMask = 0x5A3C96F0u;

        public LiveGpuStressBackend(int deviceIndex)
        {
            _deviceIndex = Math.Max(0, deviceIndex);
        }

        private static T ResolveCuda<T>(IntPtr lib, string name) where T : class
        {
            IntPtr p = GetProcAddress(lib, name);
            return p != IntPtr.Zero ? Marshal.GetDelegateForFunctionPointer(p, typeof(T)) as T : null;
        }

        private static T Vtbl<T>(IntPtr comObj, int slot) where T : class
        {
            IntPtr vtable = Marshal.ReadIntPtr(comObj);
            IntPtr fn = Marshal.ReadIntPtr(vtable, slot * IntPtr.Size);
            return Marshal.GetDelegateForFunctionPointer(fn, typeof(T)) as T;
        }

        private static void SafeRelease(ref IntPtr comObj)
        {
            if (comObj != IntPtr.Zero)
            {
                try { Vtbl<ReleaseFn>(comObj, 2)(comObj); } catch { }
                comObj = IntPtr.Zero;
            }
        }

        public bool Initialize(out string error)
        {
            error = string.Empty;
            string cudaErr;
            bool cudaOk = InitCuda(out cudaErr);
            string d3dErr;
            bool d3dOk = InitD3D11(out d3dErr);

            if (!cudaOk && !d3dOk)
            {
                error = "Neither CUDA nor D3D11 stress engine could initialize (" + cudaErr + "; " + d3dErr + ").";
                return false;
            }
            if (!cudaOk)
            {
                error = "CUDA PTX initialization failed: " + cudaErr;
                return false;
            }
            if (!d3dOk)
            {
                error = "D3D11 3D engine initialization failed: " + d3dErr;
                return false;
            }

            // Initialize hardware Vulkan RT Core engine (non-fatal graceful fallback on non-RT GPUs)
            ReleaseVulkanRt();
            _vulkanRt = new VulkanRtCoreStress(_deviceIndex);
            string rtDetail;
            if (!_vulkanRt.TryInitialize(out rtDetail))
            {
                ReleaseVulkanRt();
            }
            return true;
        }

        private void ReleaseVulkanRt()
        {
            if (_vulkanRt != null)
            {
                try { _vulkanRt.Dispose(); } catch { }
                _vulkanRt = null;
            }
        }

        private bool InitCuda(out string error)
        {
            error = string.Empty;
            try
            {
                if (_cudaLib == IntPtr.Zero)
                {
                    string sysDir = Environment.GetFolderPath(Environment.SpecialFolder.System);
                    _cudaLib = LoadLibraryW(Path.Combine(sysDir, "nvcuda.dll"));
                    if (_cudaLib == IntPtr.Zero) _cudaLib = LoadLibraryW("nvcuda.dll");
                    if (_cudaLib == IntPtr.Zero)
                    {
                        error = "nvcuda.dll not found.";
                        return false;
                    }
                    _cuInit = ResolveCuda<CuInitFn>(_cudaLib, "cuInit");
                    _cuDevGet = ResolveCuda<CuDeviceGetFn>(_cudaLib, "cuDeviceGet");
                    _cuDevComputeCap = ResolveCuda<CuDeviceComputeCapabilityFn>(_cudaLib, "cuDeviceComputeCapability");
                    _cuCtxCreate = ResolveCuda<CuCtxCreateFn>(_cudaLib, "cuCtxCreate_v2");
                    _cuCtxDestroy = ResolveCuda<CuCtxDestroyFn>(_cudaLib, "cuCtxDestroy_v2");
                    _cuCtxSetCurrent = ResolveCuda<CuCtxSetCurrentFn>(_cudaLib, "cuCtxSetCurrent");
                    _cuModLoad = ResolveCuda<CuModuleLoadDataFn>(_cudaLib, "cuModuleLoadData");
                    _cuModUnload = ResolveCuda<CuModuleUnloadFn>(_cudaLib, "cuModuleUnload");
                    _cuModGetFn = ResolveCuda<CuModuleGetFunctionFn>(_cudaLib, "cuModuleGetFunction");
                    _cuMemAlloc = ResolveCuda<CuMemAllocFn>(_cudaLib, "cuMemAlloc_v2");
                    _cuMemFree = ResolveCuda<CuMemFreeFn>(_cudaLib, "cuMemFree_v2");
                    _cuMemcpyDtoH = ResolveCuda<CuMemcpyDtoHFn>(_cudaLib, "cuMemcpyDtoH_v2");
                    _cuLaunch = ResolveCuda<CuLaunchKernelFn>(_cudaLib, "cuLaunchKernel");
                    _cuCtxSync = ResolveCuda<CuCtxSyncFn>(_cudaLib, "cuCtxSynchronize");
                    _cuEventCreate = ResolveCuda<CuEventCreateFn>(_cudaLib, "cuEventCreate");
                    _cuEventRecord = ResolveCuda<CuEventRecordFn>(_cudaLib, "cuEventRecord");
                    _cuEventSync = ResolveCuda<CuEventSyncFn>(_cudaLib, "cuEventSynchronize");
                    _cuEventElapsed = ResolveCuda<CuEventElapsedTimeFn>(_cudaLib, "cuEventElapsedTime");
                    _cuEventDestroy = ResolveCuda<CuEventDestroyFn>(_cudaLib, "cuEventDestroy_v2");
                    if (_cuEventDestroy == null) _cuEventDestroy = ResolveCuda<CuEventDestroyFn>(_cudaLib, "cuEventDestroy");
                }

                if (_cuInit == null || _cuDevGet == null || _cuCtxCreate == null || _cuModLoad == null ||
                    _cuModGetFn == null || _cuMemAlloc == null || _cuMemFree == null || _cuMemcpyDtoH == null ||
                    _cuLaunch == null || _cuCtxSync == null)
                {
                    error = "Required nvcuda.dll entrypoints missing.";
                    return false;
                }

                ReleaseCudaContext();

                int rc = _cuInit(0);
                if (rc != 0) { error = "cuInit rc=" + rc; return false; }

                int dev;
                rc = _cuDevGet(out dev, _deviceIndex);
                if (rc != 0) { error = "cuDeviceGet rc=" + rc; return false; }

                _ccMajor = 0;
                _ccMinor = 0;
                if (_cuDevComputeCap != null)
                {
                    int maj, min;
                    if (_cuDevComputeCap(out maj, out min, dev) == 0)
                    {
                        _ccMajor = maj;
                        _ccMinor = min;
                    }
                }

                rc = _cuCtxCreate(out _cudaCtx, 0, dev);
                if (rc != 0 || _cudaCtx == IntPtr.Zero) { error = "cuCtxCreate_v2 rc=" + rc; return false; }

                bool useTensor = (_ccMajor >= 8);
                string selectedPtx = useTensor ? PtxSourceSm80Tensor : PtxSourceSm75;
                _tensorCoresActive = useTensor;

                byte[] ptxBytes = Encoding.ASCII.GetBytes(selectedPtx + "\0");
                IntPtr ptxPtr = Marshal.AllocHGlobal(ptxBytes.Length);
                try
                {
                    Marshal.Copy(ptxBytes, 0, ptxPtr, ptxBytes.Length);
                    rc = _cuModLoad(out _cudaMod, ptxPtr);
                }
                finally
                {
                    Marshal.FreeHGlobal(ptxPtr);
                }
                if ((rc != 0 || _cudaMod == IntPtr.Zero) && useTensor)
                {
                    // Fallback to sm_75 PTX if older driver rejects PTX 8.0 mma.sync
                    _tensorCoresActive = false;
                    byte[] fbBytes = Encoding.ASCII.GetBytes(PtxSourceSm75 + "\0");
                    IntPtr fbPtr = Marshal.AllocHGlobal(fbBytes.Length);
                    try
                    {
                        Marshal.Copy(fbBytes, 0, fbPtr, fbBytes.Length);
                        rc = _cuModLoad(out _cudaMod, fbPtr);
                    }
                    finally
                    {
                        Marshal.FreeHGlobal(fbPtr);
                    }
                }
                if (rc != 0 || _cudaMod == IntPtr.Zero) { error = "cuModuleLoadData rc=" + rc; return false; }

                if (_cuModGetFn(out _fnFma, _cudaMod, "uv_fma_check") != 0 ||
                    _cuModGetFn(out _fnVramInit, _cudaMod, "uv_vram_init") != 0 ||
                    _cuModGetFn(out _fnVramStream, _cudaMod, "uv_vram_stream") != 0 ||
                    _cuModGetFn(out _fnVramChecksum, _cudaMod, "uv_vram_checksum") != 0)
                {
                    error = "cuModuleGetFunction failed for PTX kernels.";
                    return false;
                }

                return true;
            }
            catch (Exception ex)
            {
                error = ex.Message;
                return false;
            }
        }

        private bool InitD3D11(out string error)
        {
            error = string.Empty;
            IntPtr fac = IntPtr.Zero;
            IntPtr adapter = IntPtr.Zero;
            IntPtr vsBlob = IntPtr.Zero;
            IntPtr psBlob = IntPtr.Zero;
            IntPtr errBlob = IntPtr.Zero;
            lock (_d3dSyncLock)
            {
            try
            {
                ReleaseD3D11Unsafe();

                Guid iidFactory1 = new Guid("770aae78-f26f-4dba-a829-253c83d1b387");
                int hr = CreateDXGIFactory1(ref iidFactory1, out fac);
                if (hr == 0 && fac != IntPtr.Zero)
                {
                    int nvidiaSeen = 0;
                    for (uint i = 0; i < 12; i++)
                    {
                        IntPtr adp;
                        if (Vtbl<EnumAdapters1Fn>(fac, 12)(fac, i, out adp) != 0) break;
                        DXGI_ADAPTER_DESC1 desc;
                        if (Vtbl<GetDesc1Fn>(adp, 10)(adp, out desc) == 0 && desc.VendorId == 0x10DEu)
                        {
                            if (nvidiaSeen == _deviceIndex)
                            {
                                adapter = adp;
                                break;
                            }
                            nvidiaSeen++;
                        }
                        SafeRelease(ref adp);
                    }
                }

                int[] featureLevels = new int[] { 0xB100, 0xB000 };
                int outFl;
                // driverType = 0 (UNKNOWN) when explicit adapter provided; 1 (HARDWARE) otherwise
                hr = D3D11CreateDevice(
                    adapter,
                    adapter != IntPtr.Zero ? 0 : 1,
                    IntPtr.Zero,
                    0u,
                    featureLevels,
                    (uint)featureLevels.Length,
                    7u,
                    out _d3dDev,
                    out outFl,
                    out _d3dCtx);
                if (hr != 0 || _d3dDev == IntPtr.Zero || _d3dCtx == IntPtr.Zero)
                {
                    error = string.Format(CultureInfo.InvariantCulture, "D3D11CreateDevice failed (hr=0x{0:X8}).", hr);
                    return false;
                }

                byte[] hlslBytes = Encoding.ASCII.GetBytes(HlslSource);
                IntPtr pSrc = Marshal.AllocHGlobal(hlslBytes.Length);
                int hrVs, hrPs;
                try
                {
                    Marshal.Copy(hlslBytes, 0, pSrc, hlslBytes.Length);
                    hrVs = D3DCompile(pSrc, (UIntPtr)hlslBytes.Length, "uv3d.hlsl", IntPtr.Zero, IntPtr.Zero, "VSMain", "vs_5_0", 0u, 0u, out vsBlob, out errBlob);
                    SafeRelease(ref errBlob);
                    hrPs = D3DCompile(pSrc, (UIntPtr)hlslBytes.Length, "uv3d.hlsl", IntPtr.Zero, IntPtr.Zero, "PSMain", "ps_5_0", 0u, 0u, out psBlob, out errBlob);
                    SafeRelease(ref errBlob);
                }
                finally
                {
                    Marshal.FreeHGlobal(pSrc);
                }

                if (hrVs != 0 || hrPs != 0 || vsBlob == IntPtr.Zero || psBlob == IntPtr.Zero)
                {
                    error = string.Format(CultureInfo.InvariantCulture, "D3DCompile failed (vs=0x{0:X8}, ps=0x{1:X8}).", hrVs, hrPs);
                    return false;
                }

                D3D11_TEXTURE2D_DESC td = new D3D11_TEXTURE2D_DESC();
                td.Width = 1536u;
                td.Height = 1536u;
                td.MipLevels = 1u;
                td.ArraySize = 1u;
                td.Format = 28u; // DXGI_FORMAT_R8G8B8A8_UNORM
                td.SampleCount = 1u;
                td.SampleQuality = 0u;
                td.Usage = 0u;
                td.BindFlags = 0x20u; // D3D11_BIND_RENDER_TARGET
                hr = Vtbl<CreateTex2DFn>(_d3dDev, 5)(_d3dDev, ref td, IntPtr.Zero, out _d3dTex);
                if (hr != 0) { error = string.Format(CultureInfo.InvariantCulture, "CreateTexture2D failed (hr=0x{0:X8}).", hr); return false; }

                hr = Vtbl<CreateRtvFn>(_d3dDev, 9)(_d3dDev, _d3dTex, IntPtr.Zero, out _d3dRtv);
                if (hr != 0) { error = string.Format(CultureInfo.InvariantCulture, "CreateRenderTargetView failed (hr=0x{0:X8}).", hr); return false; }

                IntPtr vsPtr = Vtbl<BlobGetPtrFn>(vsBlob, 3)(vsBlob);
                UIntPtr vsSz = Vtbl<BlobGetSizeFn>(vsBlob, 4)(vsBlob);
                hr = Vtbl<CreateVsFn>(_d3dDev, 12)(_d3dDev, vsPtr, vsSz, IntPtr.Zero, out _d3dVs);
                if (hr != 0) { error = string.Format(CultureInfo.InvariantCulture, "CreateVertexShader failed (hr=0x{0:X8}).", hr); return false; }

                IntPtr psPtr = Vtbl<BlobGetPtrFn>(psBlob, 3)(psBlob);
                UIntPtr psSz = Vtbl<BlobGetSizeFn>(psBlob, 4)(psBlob);
                hr = Vtbl<CreatePsFn>(_d3dDev, 15)(_d3dDev, psPtr, psSz, IntPtr.Zero, out _d3dPs);
                if (hr != 0) { error = string.Format(CultureInfo.InvariantCulture, "CreatePixelShader failed (hr=0x{0:X8}).", hr); return false; }

                D3D11_QUERY_DESC qd = new D3D11_QUERY_DESC();
                qd.Query = 0u; // D3D11_QUERY_EVENT
                qd.MiscFlags = 0u;
                hr = Vtbl<CreateQueryFn>(_d3dDev, 24)(_d3dDev, ref qd, out _d3dEventQuery);
                if (hr != 0) { error = string.Format(CultureInfo.InvariantCulture, "CreateQuery failed (hr=0x{0:X8}).", hr); return false; }

                Vtbl<OmSetRtFn>(_d3dCtx, 33)(_d3dCtx, 1u, new IntPtr[] { _d3dRtv }, IntPtr.Zero);
                D3D11_VIEWPORT vp = new D3D11_VIEWPORT();
                vp.TopLeftX = 0f;
                vp.TopLeftY = 0f;
                vp.Width = 1536f;
                vp.Height = 1536f;
                vp.MinDepth = 0f;
                vp.MaxDepth = 1f;
                Vtbl<RsSetVpFn>(_d3dCtx, 44)(_d3dCtx, 1u, ref vp);
                Vtbl<IaSetTopoFn>(_d3dCtx, 24)(_d3dCtx, 4u); // TRIANGLELIST
                Vtbl<VsSetShaderFn>(_d3dCtx, 11)(_d3dCtx, _d3dVs, IntPtr.Zero, 0u);
                Vtbl<PsSetShaderFn>(_d3dCtx, 9)(_d3dCtx, _d3dPs, IntPtr.Zero, 0u);

                return true;
            }
            catch (Exception ex)
            {
                error = ex.Message;
                return false;
            }
            finally
            {
                SafeRelease(ref errBlob);
                SafeRelease(ref psBlob);
                SafeRelease(ref vsBlob);
                SafeRelease(ref adapter);
                SafeRelease(ref fac);
            }
            }
        }

        public void ResetContextsAfterTdr()
        {
            ReleaseVulkanRt();
            ReleaseD3D11();
            ReleaseCudaContext();
            string ignored;
            Initialize(out ignored);
        }

        private void ReleaseCudaContext()
        {
            try
            {
                if (_cudaMod != IntPtr.Zero && _cuModUnload != null)
                {
                    _cuModUnload(_cudaMod);
                }
            }
            catch { }
            _cudaMod = IntPtr.Zero;
            _fnFma = IntPtr.Zero;
            _fnVramInit = IntPtr.Zero;
            _fnVramStream = IntPtr.Zero;
            _fnVramChecksum = IntPtr.Zero;

            try
            {
                if (_cudaCtx != IntPtr.Zero && _cuCtxDestroy != null)
                {
                    _cuCtxDestroy(_cudaCtx);
                }
            }
            catch { }
            _cudaCtx = IntPtr.Zero;
        }

        private void ReleaseD3D11Unsafe()
        {
            SafeRelease(ref _d3dEventQuery);
            SafeRelease(ref _d3dPs);
            SafeRelease(ref _d3dVs);
            SafeRelease(ref _d3dRtv);
            SafeRelease(ref _d3dTex);
            SafeRelease(ref _d3dCtx);
            SafeRelease(ref _d3dDev);
        }

        private void ReleaseD3D11()
        {
            lock (_d3dSyncLock)
            {
                ReleaseD3D11Unsafe();
            }
        }

        private bool RunD3D11RenderBatch(int drawCount, ref int stopFlag, out int deviceRemovedHr, out double elapsedSec)
        {
            deviceRemovedHr = 0;
            elapsedSec = 0.0;
            lock (_d3dSyncLock)
            {
                if (_d3dDev == IntPtr.Zero || _d3dCtx == IntPtr.Zero || _d3dEventQuery == IntPtr.Zero)
                {
                    deviceRemovedHr = unchecked((int)0x887A0005);
                    return false;
                }

                Stopwatch sw = Stopwatch.StartNew();
                float[] clearColor = new float[] { 0.04f, 0.06f, 0.10f, 1.0f };
                Vtbl<ClearRtvFn>(_d3dCtx, 50)(_d3dCtx, _d3dRtv, clearColor);
                DrawFn drawFn = Vtbl<DrawFn>(_d3dCtx, 13);
                for (int i = 0; i < drawCount; i++)
                {
                    drawFn(_d3dCtx, 3u, 0u);
                }
                Vtbl<EndAsyncFn>(_d3dCtx, 28)(_d3dCtx, _d3dEventQuery);
                Vtbl<FlushFn>(_d3dCtx, 111)(_d3dCtx);

                GetDataAsyncFn getData = Vtbl<GetDataAsyncFn>(_d3dCtx, 29);
                Stopwatch waitSw = Stopwatch.StartNew();
                bool queryComplete = false;
                while (waitSw.ElapsedMilliseconds < 8000)
                {
                    int hr = getData(_d3dCtx, _d3dEventQuery, IntPtr.Zero, 0u, 0u);
                    if (hr == 0)
                    {
                        queryComplete = true;
                        break;
                    }
                    if (hr < 0)
                    {
                        deviceRemovedHr = Vtbl<GetDeviceRemovedReasonFn>(_d3dDev, 39)(_d3dDev);
                        if (deviceRemovedHr == 0) deviceRemovedHr = hr;
                        return false;
                    }
                    if (Thread.VolatileRead(ref stopFlag) != 0)
                    {
                        // Caller requested shutdown — check device health and exit cleanly without spinning 8s
                        deviceRemovedHr = Vtbl<GetDeviceRemovedReasonFn>(_d3dDev, 39)(_d3dDev);
                        return deviceRemovedHr == 0;
                    }
                    Thread.Sleep(1);
                }
                sw.Stop();
                elapsedSec = Math.Max(0.0001, sw.Elapsed.TotalSeconds);

                deviceRemovedHr = Vtbl<GetDeviceRemovedReasonFn>(_d3dDev, 39)(_d3dDev);
                if (deviceRemovedHr != 0) return false;
                if (!queryComplete)
                {
                    // Explicit timeout without D3D11_QUERY_EVENT completing -> GPU hung!
                    deviceRemovedHr = unchecked((int)0x887A0006); // DXGI_ERROR_DEVICE_HUNG
                    return false;
                }
                return true;
            }
        }

        private bool RunCudaFmaPass(ulong dOut, uint[] hostBuf, out ulong checksum, out double gflops, out int cudaRc)
        {
            checksum = 0;
            gflops = 0.0;
            cudaRc = 0;
            if (_cudaCtx == IntPtr.Zero || _fnFma == IntPtr.Zero)
            {
                cudaRc = -1;
                return false;
            }
            if (_cuCtxSetCurrent != null) _cuCtxSetCurrent(_cudaCtx);

            uint iters = _tensorCoresActive ? FmaItersPerLaunchTensor : FmaItersPerLaunch;
            uint seed = FmaSeed;
            GCHandle hOut = GCHandle.Alloc(dOut, GCHandleType.Pinned);
            GCHandle hIters = GCHandle.Alloc(iters, GCHandleType.Pinned);
            GCHandle hSeed = GCHandle.Alloc(seed, GCHandleType.Pinned);
            try
            {
                IntPtr[] kParams = new IntPtr[]
                {
                    hOut.AddrOfPinnedObject(),
                    hIters.AddrOfPinnedObject(),
                    hSeed.AddrOfPinnedObject()
                };

                Stopwatch sw = Stopwatch.StartNew();
                cudaRc = _cuLaunch(_fnFma, FmaBlocks, 1u, 1u, FmaThreads, 1u, 1u, 0u, IntPtr.Zero, kParams, IntPtr.Zero);
                if (cudaRc != 0) return false;
                cudaRc = _cuCtxSync();
                sw.Stop();
                if (cudaRc != 0) return false;

                double sec = Math.Max(0.00005, sw.Elapsed.TotalSeconds);
                // 32 FP32 FLOPs/thread/iter (+ 128 Tensor Core HMMA FLOPs/thread/iter when sm_80+ Tensor active)
                double flopsPerThreadIter = _tensorCoresActive ? 160.0 : 32.0;
                double totalFlops = (double)FmaBlocks * (double)FmaThreads * (double)iters * flopsPerThreadIter;
                gflops = totalFlops / (sec * 1e9);
            }
            finally
            {
                hOut.Free();
                hIters.Free();
                hSeed.Free();
            }

            GCHandle hHost = GCHandle.Alloc(hostBuf, GCHandleType.Pinned);
            try
            {
                cudaRc = _cuMemcpyDtoH(hHost.AddrOfPinnedObject(), dOut, (UIntPtr)(hostBuf.Length * 4));
                if (cudaRc != 0) return false;
            }
            finally
            {
                hHost.Free();
            }

            ulong hash = 0xCBF29CE484222325UL;
            for (int i = 0; i < hostBuf.Length; i++)
            {
                hash ^= hostBuf[i];
                hash *= 0x100000001B3UL;
            }
            checksum = hash;
            return true;
        }

        public GpuStressRunResult RunCombinedStress(
            IGpuHardwareBackend hw,
            int durationMs,
            double baselineThroughputPerMhz,
            bool captureReferenceHash,
            Func<bool> stopRequested)
        {
            return RunCombinedStressInternal(hw, durationMs, baselineThroughputPerMhz, captureReferenceHash, true, stopRequested);
        }

        private GpuStressRunResult RunCombinedStressInternal(
            IGpuHardwareBackend hw,
            int durationMs,
            double baselineThroughputPerMhz,
            bool captureReferenceHash,
            bool checkEvent4101,
            Func<bool> stopRequested)
        {
            GpuStressRunResult res = new GpuStressRunResult();
            DateTime startUtc = DateTime.UtcNow;

            if (_cudaCtx == IntPtr.Zero || _d3dDev == IntPtr.Zero)
            {
                string initErr;
                if (!Initialize(out initErr))
                {
                    res.Passed = false;
                    res.FailureReason = initErr;
                    return res;
                }
            }

            if (_cuCtxSetCurrent != null) _cuCtxSetCurrent(_cudaCtx);

            uint[] hostBuf = new uint[FmaBlocks];
            ulong dOut = 0;
            int allocRc = _cuMemAlloc(out dOut, (UIntPtr)(FmaBlocks * 4u));
            if (allocRc != 0)
            {
                res.Passed = false;
                res.TdrDetected = true;
                res.FailureReason = "cuMemAlloc_v2 failed (rc=" + allocRc + ") - possible GPU reset.";
                return res;
            }

            res.TensorCoresActive = _tensorCoresActive;
            bool rtActive = (_vulkanRt != null && _vulkanRt.IsActive);
            res.RtCoresActive = rtActive;

            int stop3d = 0;
            int d3dRemovedHr = 0;
            double d3dTotalDraws = 0.0;
            double d3dTotalSec = 0.0;
            object d3dLock = new object();

            int rtFailedTdrRc = 0;
            bool rtMismatch = false;
            ulong rtMismatchExpected = 0UL;
            ulong rtMismatchActual = 0UL;
            double rtMraysSum = 0.0;
            int rtBatches = 0;
            object rtLock = new object();

            bool isSteadyWindow = (durationMs >= 2500);
            int warmupMs = isSteadyWindow ? 800 : 0;
            Stopwatch sw = Stopwatch.StartNew();

            Thread d3dThread = new Thread(delegate()
            {
                while (Thread.VolatileRead(ref stop3d) == 0)
                {
                    int hr;
                    double sec;
                    if (!RunD3D11RenderBatch(12, ref stop3d, out hr, out sec))
                    {
                        lock (d3dLock)
                        {
                            d3dRemovedHr = hr != 0 ? hr : unchecked((int)0x887A0005);
                        }
                        break;
                    }
                    if (!isSteadyWindow || sw.ElapsedMilliseconds >= warmupMs)
                    {
                        lock (d3dLock)
                        {
                            d3dTotalDraws += 12.0;
                            d3dTotalSec += sec;
                        }
                    }
                }
            });
            d3dThread.IsBackground = true;
            d3dThread.Start();

            Thread rtThread = null;
            if (rtActive)
            {
                VulkanRtCoreStress rtRef = _vulkanRt;
                rtThread = new Thread(delegate()
                {
                    while (Thread.VolatileRead(ref stop3d) == 0)
                    {
                        ulong rtHash;
                        double mrays;
                        int vkErr;
                        if (!rtRef.RunBatch(out rtHash, out mrays, out vkErr))
                        {
                            lock (rtLock)
                            {
                                rtFailedTdrRc = vkErr != 0 ? vkErr : -4;
                            }
                            break;
                        }
                        bool mismatchHit = false;
                        lock (rtLock)
                        {
                            if (captureReferenceHash && !_hasRtRefHash)
                            {
                                _rtRefHash = rtHash;
                                _hasRtRefHash = true;
                            }
                            else if (_hasRtRefHash && rtHash != _rtRefHash)
                            {
                                rtMismatch = true;
                                rtMismatchExpected = _rtRefHash;
                                rtMismatchActual = rtHash;
                                mismatchHit = true;
                            }
                            if (!isSteadyWindow || sw.ElapsedMilliseconds >= warmupMs)
                            {
                                rtMraysSum += mrays;
                                rtBatches++;
                            }
                        }
                        if (mismatchHit) break;
                        Thread.Sleep(2); // Keep WDDM queue responsive for concurrent CUDA+Tensor and D3D11
                    }
                });
                rtThread.IsBackground = true;
                rtThread.Start();
            }

            double sumClock = 0.0, sumMemClock = 0.0, sumMv = 0.0, sumW = 0.0, sumTemp = 0.0, sumFan = 0.0;
            double sumGflops = 0.0;
            double fallbackGflops = 0.0;
            int fallbackPasses = 0;
            int teleSamples = 0;
            int cudaPasses = 0;
            Stopwatch sampleSw = Stopwatch.StartNew();
            bool failed = false;

            try
            {
                while (sw.ElapsedMilliseconds < durationMs)
                {
                    if (stopRequested != null && stopRequested())
                    {
                        res.Passed = false;
                        res.FailureReason = "STOP_REQUESTED";
                        failed = true;
                        break;
                    }

                    ulong hash;
                    double gflops;
                    int cudaRc;
                    if (!RunCudaFmaPass(dOut, hostBuf, out hash, out gflops, out cudaRc))
                    {
                        res.Passed = false;
                        res.TdrDetected = true;
                        res.FailureReason = string.Format(CultureInfo.InvariantCulture, "CUDA PTX execution failed (rc={0}) - GPU hang/TDR.", cudaRc);
                        failed = true;
                        break;
                    }

                    if (captureReferenceHash && !_hasFmaRefHash)
                    {
                        _fmaRefHash = hash;
                        _hasFmaRefHash = true;
                    }
                    else if (_hasFmaRefHash && hash != _fmaRefHash)
                    {
                        res.Passed = false;
                        res.MathMismatchDetected = true;
                        res.FailureReason = string.Format(
                            CultureInfo.InvariantCulture,
                            "CUDA PTX deterministic math checksum mismatch (expected 0x{0:X16}, got 0x{1:X16}).",
                            _fmaRefHash,
                            hash);
                        failed = true;
                        break;
                    }

                    fallbackGflops += gflops;
                    fallbackPasses++;
                    if (!isSteadyWindow || sw.ElapsedMilliseconds >= warmupMs)
                    {
                        sumGflops += gflops;
                        cudaPasses++;
                    }

                    int curD3dHr;
                    lock (d3dLock) { curD3dHr = d3dRemovedHr; }
                    if (curD3dHr != 0)
                    {
                        res.Passed = false;
                        res.TdrDetected = true;
                        res.DeviceRemovedHresult = curD3dHr;
                        res.FailureReason = string.Format(CultureInfo.InvariantCulture, "D3D11 DXGI_ERROR_DEVICE_REMOVED (0x{0:X8}).", curD3dHr);
                        failed = true;
                        break;
                    }

                    if (rtActive)
                    {
                        int curRtRc;
                        bool curRtMis;
                        ulong curRtExp, curRtAct;
                        lock (rtLock)
                        {
                            curRtRc = rtFailedTdrRc;
                            curRtMis = rtMismatch;
                            curRtExp = rtMismatchExpected;
                            curRtAct = rtMismatchActual;
                        }
                        if (curRtRc != 0)
                        {
                            res.Passed = false;
                            res.TdrDetected = true;
                            res.FailureReason = string.Format(CultureInfo.InvariantCulture, "Vulkan RT Core BVH traversal failed (vkResult={0}) - GPU hang/TDR.", curRtRc);
                            failed = true;
                            break;
                        }
                        if (curRtMis)
                        {
                            res.Passed = false;
                            res.MathMismatchDetected = true;
                            res.FailureReason = string.Format(
                                CultureInfo.InvariantCulture,
                                "Hardware RT Core BVH ray-intersection checksum mismatch (expected 0x{0:X16}, got 0x{1:X16}).",
                                curRtExp,
                                curRtAct);
                            failed = true;
                            break;
                        }
                    }

                    bool pastWarmup = (!isSteadyWindow) || (sw.ElapsedMilliseconds >= warmupMs);
                    if (pastWarmup && (sampleSw.ElapsedMilliseconds >= 300 || (teleSamples == 0 && (!isSteadyWindow || sw.ElapsedMilliseconds >= warmupMs))))
                    {
                        sampleSw.Restart();
                        GpuCapabilities snap = hw.ProbeCapabilities();
                        if (snap.Detected)
                        {
                            if (snap.CurrentCoreClockMhz.HasValue) sumClock += snap.CurrentCoreClockMhz.Value;
                            if (snap.CurrentMemClockMhz.HasValue) sumMemClock += snap.CurrentMemClockMhz.Value;
                            if (snap.CoreVoltageMv.HasValue) sumMv += snap.CoreVoltageMv.Value;
                            if (snap.PowerDrawWatts.HasValue) sumW += snap.PowerDrawWatts.Value;
                            if (snap.TemperatureC.HasValue) sumTemp += snap.TemperatureC.Value;
                            if (snap.FanSpeedPct.HasValue) sumFan += snap.FanSpeedPct.Value;
                            teleSamples++;
                        }
                    }
                }
            }
            finally
            {
                Interlocked.Exchange(ref stop3d, 1);
                d3dThread.Join(9000);
                if (rtThread != null)
                {
                    rtThread.Join(6000);
                }
                try { _cuMemFree(dOut); } catch { }
            }

            if (!failed && rtActive)
            {
                int finalRtRc;
                bool finalRtMis;
                ulong finalRtExp, finalRtAct;
                lock (rtLock)
                {
                    finalRtRc = rtFailedTdrRc;
                    finalRtMis = rtMismatch;
                    finalRtExp = rtMismatchExpected;
                    finalRtAct = rtMismatchActual;
                }
                if (finalRtRc != 0)
                {
                    res.Passed = false;
                    res.TdrDetected = true;
                    res.FailureReason = string.Format(CultureInfo.InvariantCulture, "Vulkan RT Core BVH traversal failed (vkResult={0}) - GPU hang/TDR.", finalRtRc);
                    failed = true;
                }
                else if (finalRtMis)
                {
                    res.Passed = false;
                    res.MathMismatchDetected = true;
                    res.FailureReason = string.Format(
                        CultureInfo.InvariantCulture,
                        "Hardware RT Core BVH ray-intersection checksum mismatch (expected 0x{0:X16}, got 0x{1:X16}).",
                        finalRtExp,
                        finalRtAct);
                    failed = true;
                }
            }
            lock (rtLock)
            {
                if (rtBatches > 0)
                {
                    res.RtMraysPerSec = Math.Round(rtMraysSum / rtBatches, 1);
                }
            }

            if (!failed && checkEvent4101)
            {
                string ev4101Detail;
                if (hw.HasDisplayEvent4101Since(startUtc, out ev4101Detail))
                {
                    res.Passed = false;
                    res.TdrDetected = true;
                    res.DisplayEvent4101Detected = true;
                    res.FailureReason = ev4101Detail;
                    failed = true;
                }
            }

            GpuMetricsSnapshot m = new GpuMetricsSnapshot();
            if (teleSamples > 0)
            {
                m.CoreClockMhz = (int)Math.Round(sumClock / teleSamples);
                m.MemClockMhz = (int)Math.Round(sumMemClock / teleSamples);
                m.VoltageMv = Math.Round(sumMv / teleSamples, 1);
                m.PowerWatts = Math.Round(sumW / teleSamples, 1);
                m.TempC = Math.Round(sumTemp / teleSamples, 1);
                m.FanPct = (int)Math.Round(sumFan / teleSamples);
            }
            if (cudaPasses > 0)
            {
                m.ComputeGflops = Math.Round(sumGflops / cudaPasses, 1);
            }
            else if (fallbackPasses > 0)
            {
                m.ComputeGflops = Math.Round(fallbackGflops / fallbackPasses, 1);
            }
            lock (d3dLock)
            {
                if (d3dTotalSec > 0.001)
                {
                    m.RenderScoreFps = Math.Round(d3dTotalDraws / d3dTotalSec, 1);
                }
            }
            if (m.CoreClockMhz > 0 && m.ComputeGflops > 0.1)
            {
                m.ThroughputPerMhz = Math.Round(m.ComputeGflops / m.CoreClockMhz, 4);
                // Only gate clock-stretching on warm steady-state runs (>=2.5s) where CUDA+D3D11
                // scheduling has settled; short wakeup bursts have transient ramp-up variance.
                if (isSteadyWindow && baselineThroughputPerMhz > 0.01)
                {
                    double dropPct = ((baselineThroughputPerMhz - m.ThroughputPerMhz) / baselineThroughputPerMhz) * 100.0;
                    m.ClockStretchPct = Math.Round(Math.Max(0.0, dropPct), 2);
                    if (!failed && dropPct > 10.0)
                    {
                        res.Passed = false;
                        res.ClockStretchDetected = true;
                        res.FailureReason = string.Format(
                            CultureInfo.InvariantCulture,
                            "Clock stretching detected ({0:F1}% throughput/MHz drop below steady baseline).",
                            dropPct);
                        failed = true;
                    }
                }
            }

            res.Metrics = m;
            res.SamplesCollected = teleSamples;
            if (!failed)
            {
                res.Passed = true;
            }
            return res;
        }

        public GpuStressRunResult RunTransientCliffGate(
            IGpuHardwareBackend hw,
            int pulseCount,
            double baselineThroughputPerMhz,
            Func<bool> stopRequested)
        {
            GpuStressRunResult agg = new GpuStressRunResult();
            DateTime gateStartUtc = DateTime.UtcNow;
            int pulses = Math.Max(4, pulseCount);
            double sumClock = 0.0, sumMv = 0.0, sumW = 0.0, sumTemp = 0.0, sumGflops = 0.0, sumFps = 0.0;
            int counted = 0;

            for (int p = 0; p < pulses; p++)
            {
                if (stopRequested != null && stopRequested())
                {
                    agg.Passed = false;
                    agg.FailureReason = "STOP_REQUESTED";
                    return agg;
                }

                // Alternate sharp di/dt VRM load-drop valleys (450-650ms) with deep P-state voltage drop
                // valleys (1800ms every 3rd pulse so Blackwell steps down through P3/P8 before 100% slam).
                int idleMs = ((p % 3) == 2) ? 1800 : (450 + ((p % 2) * 200));
                int slept = 0;
                while (slept < idleMs)
                {
                    if (stopRequested != null && stopRequested())
                    {
                        agg.Passed = false;
                        agg.FailureReason = "STOP_REQUESTED";
                        return agg;
                    }
                    int chunk = Math.Min(100, idleMs - slept);
                    Thread.Sleep(chunk);
                    slept += chunk;
                }

                // Sudden P0 100% 3D + Compute cliff-jump burst (pass baselineThroughputPerMhz=0 so
                // wakeup latency never false-positives steady-state clock-stretch gating; check Event 4101 once after loop)
                int burstMs = 340 + ((p % 2) * 140);
                GpuStressRunResult burst = RunCombinedStressInternal(hw, burstMs, 0.0, false, false, stopRequested);
                if (!burst.Passed)
                {
                    burst.FailureReason = string.Format(
                        CultureInfo.InvariantCulture,
                        "Transient pulse {0}/{1} failed: {2}",
                        p + 1,
                        pulses,
                        burst.FailureReason);
                    return burst;
                }

                sumClock += burst.Metrics.CoreClockMhz;
                sumMv += burst.Metrics.VoltageMv;
                sumW += burst.Metrics.PowerWatts;
                sumTemp += burst.Metrics.TempC;
                sumGflops += burst.Metrics.ComputeGflops;
                sumFps += burst.Metrics.RenderScoreFps;
                counted++;
            }

            string ev4101;
            if (hw.HasDisplayEvent4101Since(gateStartUtc, out ev4101))
            {
                agg.Passed = false;
                agg.TdrDetected = true;
                agg.DisplayEvent4101Detected = true;
                agg.FailureReason = ev4101;
                return agg;
            }

            agg.Passed = true;
            agg.SamplesCollected = counted;
            if (counted > 0)
            {
                agg.Metrics.CoreClockMhz = (int)Math.Round(sumClock / counted);
                agg.Metrics.VoltageMv = Math.Round(sumMv / counted, 1);
                agg.Metrics.PowerWatts = Math.Round(sumW / counted, 1);
                agg.Metrics.TempC = Math.Round(sumTemp / counted, 1);
                agg.Metrics.ComputeGflops = Math.Round(sumGflops / counted, 1);
                agg.Metrics.RenderScoreFps = Math.Round(sumFps / counted, 1);
                if (agg.Metrics.CoreClockMhz > 0)
                {
                    agg.Metrics.ThroughputPerMhz = Math.Round(agg.Metrics.ComputeGflops / agg.Metrics.CoreClockMhz, 4);
                }
            }
            return agg;
        }

        public GpuStressRunResult RunVramBandwidthCheck(
            IGpuHardwareBackend hw,
            int passes,
            bool captureReferenceHash,
            Func<bool> stopRequested)
        {
            GpuStressRunResult res = new GpuStressRunResult();
            DateTime startUtc = DateTime.UtcNow;

            if (_cudaCtx == IntPtr.Zero || _fnVramInit == IntPtr.Zero)
            {
                string initErr;
                if (!InitCuda(out initErr))
                {
                    res.Passed = false;
                    res.FailureReason = "CUDA PTX initialization failed: " + initErr;
                    return res;
                }
            }
            if (_cuCtxSetCurrent != null) _cuCtxSetCurrent(_cudaCtx);

            uint words = VramBufferWords;
            ulong bytesPerBuf = (ulong)words * 4UL;
            uint hashBlocks = 256u;
            uint hashThreads = 256u;
            uint hashTotal = hashBlocks * hashThreads;

            ulong dSrc = 0, dDst = 0, dHashes = 0;
            int rc = _cuMemAlloc(out dSrc, (UIntPtr)bytesPerBuf);
            if (rc == 0) rc = _cuMemAlloc(out dDst, (UIntPtr)bytesPerBuf);
            if (rc == 0) rc = _cuMemAlloc(out dHashes, (UIntPtr)(hashTotal * 4u));
            if (rc != 0)
            {
                if (dHashes != 0) try { _cuMemFree(dHashes); } catch { }
                if (dDst != 0) try { _cuMemFree(dDst); } catch { }
                if (dSrc != 0) try { _cuMemFree(dSrc); } catch { }
                res.Passed = false;
                res.TdrDetected = true;
                res.FailureReason = "GDDR7 VRAM allocation failed (rc=" + rc + ").";
                return res;
            }

            try
            {
                uint seed = VramSeed;
                uint xorMask = VramXorMask;
                uint streamBlocks = 1024u;
                uint streamThreads = 256u;

                GCHandle hSrc = GCHandle.Alloc(dSrc, GCHandleType.Pinned);
                GCHandle hDst = GCHandle.Alloc(dDst, GCHandleType.Pinned);
                GCHandle hHashPtr = GCHandle.Alloc(dHashes, GCHandleType.Pinned);
                GCHandle hWords = GCHandle.Alloc(words, GCHandleType.Pinned);
                GCHandle hSeed = GCHandle.Alloc(seed, GCHandleType.Pinned);
                GCHandle hXor = GCHandle.Alloc(xorMask, GCHandleType.Pinned);

                try
                {
                    // 1. Initialize deterministic pattern in VRAM
                    IntPtr[] initParams = new IntPtr[] { hSrc.AddrOfPinnedObject(), hWords.AddrOfPinnedObject(), hSeed.AddrOfPinnedObject() };
                    rc = _cuLaunch(_fnVramInit, streamBlocks, 1u, 1u, streamThreads, 1u, 1u, 0u, IntPtr.Zero, initParams, IntPtr.Zero);
                    if (rc == 0) rc = _cuCtxSync();
                    if (rc != 0)
                    {
                        res.Passed = false;
                        res.TdrDetected = true;
                        res.FailureReason = "GDDR7 VRAM init kernel failed (rc=" + rc + ").";
                        return res;
                    }

                    // 2. Sustained >=180 ms P0/P1 warmup (even ping-pong pairs preserve exact dSrc XOR state)
                    // so GDDR7 MCLK PLL and PMU clock lock settle firmly before timing starts.
                    IntPtr[] pAtoB = new IntPtr[] { hSrc.AddrOfPinnedObject(), hDst.AddrOfPinnedObject(), hWords.AddrOfPinnedObject(), hXor.AddrOfPinnedObject() };
                    IntPtr[] pBtoA = new IntPtr[] { hDst.AddrOfPinnedObject(), hSrc.AddrOfPinnedObject(), hWords.AddrOfPinnedObject(), hXor.AddrOfPinnedObject() };

                    Stopwatch warmSw = Stopwatch.StartNew();
                    do
                    {
                        if (stopRequested != null && stopRequested())
                        {
                            res.Passed = false;
                            res.FailureReason = "STOP_REQUESTED";
                            return res;
                        }
                        for (int wp = 0; wp < 4; wp++)
                        {
                            rc = _cuLaunch(_fnVramStream, streamBlocks, 1u, 1u, streamThreads, 1u, 1u, 0u, IntPtr.Zero, pAtoB, IntPtr.Zero);
                            if (rc == 0) rc = _cuLaunch(_fnVramStream, streamBlocks, 1u, 1u, streamThreads, 1u, 1u, 0u, IntPtr.Zero, pBtoA, IntPtr.Zero);
                            if (rc != 0) break;
                        }
                        if (rc == 0) rc = _cuCtxSync();
                        if (rc != 0)
                        {
                            res.Passed = false;
                            res.TdrDetected = true;
                            res.FailureReason = "GDDR7 VRAM warmup kernel failed (rc=" + rc + ").";
                            return res;
                        }
                    } while (warmSw.ElapsedMilliseconds < 180);

                    // 3. Timed ping-pong streaming across 5 GPU-event-timed bursts (>=48 even passes / 19.3 GB per burst).
                    // Selecting burstGbs[3] (75th percentile / 2nd highest of 5) rejects WDDM/DWM scheduling preemptions
                    // (which can only slow down bursts) while immediately reflecting uniform hardware GDDR7 ECC retries.
                    int subPasses = Math.Max(48, passes * 2);
                    if ((subPasses & 1) == 1) subPasses++;
                    const int burstCount = 5;
                    int totalEffectivePasses = subPasses * burstCount;
                    double[] burstGbs = new double[burstCount];
                    double bytesPerBurst = (double)subPasses * 2.0 * (double)bytesPerBuf;

                    IntPtr evStart = IntPtr.Zero;
                    IntPtr evStop = IntPtr.Zero;
                    bool useGpuEvents = (_cuEventCreate != null && _cuEventRecord != null &&
                        _cuEventSync != null && _cuEventElapsed != null && _cuEventDestroy != null);
                    if (useGpuEvents)
                    {
                        if (_cuEventCreate(out evStart, 0u) != 0 || _cuEventCreate(out evStop, 0u) != 0 ||
                            evStart == IntPtr.Zero || evStop == IntPtr.Zero)
                        {
                            useGpuEvents = false;
                        }
                    }

                    try
                    {
                        for (int b = 0; b < burstCount; b++)
                        {
                            Stopwatch sw = Stopwatch.StartNew();
                            if (useGpuEvents)
                            {
                                rc = _cuEventRecord(evStart, IntPtr.Zero);
                            }
                            if (rc == 0)
                            {
                                for (int p = 0; p < subPasses; p++)
                                {
                                    if (stopRequested != null && stopRequested())
                                    {
                                        res.Passed = false;
                                        res.FailureReason = "STOP_REQUESTED";
                                        return res;
                                    }
                                    IntPtr[] prm = ((p & 1) == 0) ? pAtoB : pBtoA;
                                    rc = _cuLaunch(_fnVramStream, streamBlocks, 1u, 1u, streamThreads, 1u, 1u, 0u, IntPtr.Zero, prm, IntPtr.Zero);
                                    if (rc != 0) break;
                                }
                            }
                            float gpuMs = 0f;
                            if (rc == 0)
                            {
                                if (useGpuEvents)
                                {
                                    rc = _cuEventRecord(evStop, IntPtr.Zero);
                                    if (rc == 0) rc = _cuEventSync(evStop);
                                    if (rc == 0) rc = _cuEventElapsed(out gpuMs, evStart, evStop);
                                }
                                else
                                {
                                    rc = _cuCtxSync();
                                }
                            }
                            sw.Stop();
                            if (rc != 0)
                            {
                                res.Passed = false;
                                res.TdrDetected = true;
                                res.FailureReason = "GDDR7 VRAM streaming kernel failed (rc=" + rc + ").";
                                return res;
                            }
                            double burstSec = (useGpuEvents && gpuMs > 0.05f)
                                ? ((double)gpuMs / 1000.0)
                                : Math.Max(0.0005, sw.Elapsed.TotalSeconds);
                            burstGbs[b] = bytesPerBurst / (burstSec * 1e9);
                        }
                    }
                    finally
                    {
                        if (evStop != IntPtr.Zero && _cuEventDestroy != null) { try { _cuEventDestroy(evStop); } catch { } }
                        if (evStart != IntPtr.Zero && _cuEventDestroy != null) { try { _cuEventDestroy(evStart); } catch { } }
                    }

                    Array.Sort(burstGbs);
                    double gbs = burstGbs[3]; // 75th percentile (2nd highest of 5 settled 19.3 GB bursts)

                    // 4. Checksum entire 192 MB buffer to catch any silent GDDR7 bitflip
                    IntPtr[] chkParams = new IntPtr[] { hSrc.AddrOfPinnedObject(), hHashPtr.AddrOfPinnedObject(), hWords.AddrOfPinnedObject() };
                    rc = _cuLaunch(_fnVramChecksum, hashBlocks, 1u, 1u, hashThreads, 1u, 1u, 0u, IntPtr.Zero, chkParams, IntPtr.Zero);
                    if (rc == 0) rc = _cuCtxSync();
                    if (rc != 0)
                    {
                        res.Passed = false;
                        res.TdrDetected = true;
                        res.FailureReason = "GDDR7 VRAM checksum kernel failed (rc=" + rc + ").";
                        return res;
                    }

                    uint[] hostHashes = new uint[hashTotal];
                    GCHandle hHost = GCHandle.Alloc(hostHashes, GCHandleType.Pinned);
                    try
                    {
                        rc = _cuMemcpyDtoH(hHost.AddrOfPinnedObject(), dHashes, (UIntPtr)(hashTotal * 4u));
                    }
                    finally
                    {
                        hHost.Free();
                    }
                    if (rc != 0)
                    {
                        res.Passed = false;
                        res.TdrDetected = true;
                        res.FailureReason = "GDDR7 VRAM checksum copy failed (rc=" + rc + ").";
                        return res;
                    }

                    ulong finalHash = 0xCBF29CE484222325UL;
                    for (int i = 0; i < hostHashes.Length; i++)
                    {
                        finalHash ^= hostHashes[i];
                        finalHash *= 0x100000001B3UL;
                    }

                    if (captureReferenceHash && !_hasVramRefHash)
                    {
                        _vramRefHash = finalHash;
                        _hasVramRefHash = true;
                    }
                    else if (_hasVramRefHash && finalHash != _vramRefHash)
                    {
                        res.Passed = false;
                        res.MathMismatchDetected = true;
                        res.FailureReason = string.Format(
                            CultureInfo.InvariantCulture,
                            "GDDR7 VRAM checksum mismatch (expected 0x{0:X16}, got 0x{1:X16}).",
                            _vramRefHash,
                            finalHash);
                        return res;
                    }

                    string ev4101;
                    if (hw.HasDisplayEvent4101Since(startUtc, out ev4101))
                    {
                        res.Passed = false;
                        res.TdrDetected = true;
                        res.DisplayEvent4101Detected = true;
                        res.FailureReason = ev4101;
                        return res;
                    }

                    GpuCapabilities snap = hw.ProbeCapabilities();
                    res.Metrics.VramBandwidthGbs = Math.Round(gbs, 1);
                    if (snap.CurrentCoreClockMhz.HasValue) res.Metrics.CoreClockMhz = snap.CurrentCoreClockMhz.Value;
                    if (snap.CurrentMemClockMhz.HasValue) res.Metrics.MemClockMhz = snap.CurrentMemClockMhz.Value;
                    if (snap.CoreVoltageMv.HasValue) res.Metrics.VoltageMv = snap.CoreVoltageMv.Value;
                    if (snap.PowerDrawWatts.HasValue) res.Metrics.PowerWatts = snap.PowerDrawWatts.Value;
                    if (snap.TemperatureC.HasValue) res.Metrics.TempC = snap.TemperatureC.Value;
                    res.Passed = true;
                    res.SamplesCollected = totalEffectivePasses;
                    return res;
                }
                finally
                {
                    hSrc.Free();
                    hDst.Free();
                    hHashPtr.Free();
                    hWords.Free();
                    hSeed.Free();
                    hXor.Free();
                }
            }
            finally
            {
                try { _cuMemFree(dHashes); } catch { }
                try { _cuMemFree(dDst); } catch { }
                try { _cuMemFree(dSrc); } catch { }
            }
        }

        public void ReleaseGpuContexts()
        {
            Dispose();
        }

        public void Dispose()
        {
            ReleaseVulkanRt();
            ReleaseD3D11();
            ReleaseCudaContext();
        }
    }

    public sealed class SimulatedGpuStressBackend : IGpuStressBackend
    {
        private readonly SimulatedGpuBackend _sim;
        private bool _tdrResetOccurred;
        public int ReleaseContextsCount { get; private set; }
        public Action OnCombinedStressCalled { get; set; }
        public bool FailInitializeAfterReset { get; set; }

        public SimulatedGpuStressBackend(SimulatedGpuBackend sim)
        {
            _sim = sim;
        }

        public bool Initialize(out string error)
        {
            if (FailInitializeAfterReset && _tdrResetOccurred)
            {
                error = "CUDA PTX initialization failed: cuCtxCreate_v2 rc=999";
                return false;
            }
            error = string.Empty;
            return true;
        }

        public void ResetContextsAfterTdr()
        {
            _tdrResetOccurred = true;
        }

        public void ReleaseGpuContexts()
        {
            ReleaseContextsCount++;
        }

        public GpuStressRunResult RunCombinedStress(
            IGpuHardwareBackend hw,
            int durationMs,
            double baselineThroughputPerMhz,
            bool captureReferenceHash,
            Func<bool> stopRequested)
        {
            if (OnCombinedStressCalled != null)
            {
                OnCombinedStressCalled();
            }
            GpuStressRunResult res = new GpuStressRunResult();
            if (stopRequested != null && stopRequested())
            {
                res.Passed = false;
                res.FailureReason = "STOP_REQUESTED";
                return res;
            }

            if (_sim.CurrentCoreOffsetMhz >= _sim.CoreSteadyFailOffsetMhz)
            {
                res.Passed = false;
                res.TdrDetected = true;
                res.DeviceRemovedHresult = unchecked((int)0x887A0005);
                if (_sim.TriggerEvent4101OnFail)
                {
                    _sim.LastFailWasEvent4101 = true;
                    res.DisplayEvent4101Detected = true;
                    res.FailureReason = string.Format(
                        CultureInfo.InvariantCulture,
                        "Simulated DXGI_ERROR_DEVICE_REMOVED (0x887A0005) + Display Event 4101 at +{0} MHz core offset.",
                        _sim.CurrentCoreOffsetMhz);
                }
                else
                {
                    res.MathMismatchDetected = true;
                    res.FailureReason = string.Format(
                        CultureInfo.InvariantCulture,
                        "Simulated CUDA PTX math mismatch at +{0} MHz core offset.",
                        _sim.CurrentCoreOffsetMhz);
                }
                return res;
            }

            if (_sim.CurrentMemOffsetMhz >= _sim.MemHardFailOffsetMhz)
            {
                res.Passed = false;
                res.MathMismatchDetected = true;
                res.FailureReason = string.Format(
                    CultureInfo.InvariantCulture,
                    "Simulated GDDR7 checksum error at +{0} MHz memory offset.",
                    _sim.CurrentMemOffsetMhz);
                return res;
            }

            res.Passed = true;
            res.Metrics = _sim.ComputeMetricsForCurrentState();
            res.SamplesCollected = 4;
            return res;
        }

        public GpuStressRunResult RunTransientCliffGate(
            IGpuHardwareBackend hw,
            int pulseCount,
            double baselineThroughputPerMhz,
            Func<bool> stopRequested)
        {
            GpuStressRunResult res = new GpuStressRunResult();
            if (stopRequested != null && stopRequested())
            {
                res.Passed = false;
                res.FailureReason = "STOP_REQUESTED";
                return res;
            }

            if (_sim.CurrentCoreOffsetMhz >= _sim.CoreTransientFailOffsetMhz)
            {
                res.Passed = false;
                res.MathMismatchDetected = true;
                res.FailureReason = string.Format(
                    CultureInfo.InvariantCulture,
                    "Simulated P8<->P0 transient Vdroop mismatch at +{0} MHz core offset.",
                    _sim.CurrentCoreOffsetMhz);
                return res;
            }

            res.Passed = true;
            res.Metrics = _sim.ComputeMetricsForCurrentState();
            res.SamplesCollected = Math.Max(4, pulseCount);
            return res;
        }

        public GpuStressRunResult RunVramBandwidthCheck(
            IGpuHardwareBackend hw,
            int passes,
            bool captureReferenceHash,
            Func<bool> stopRequested)
        {
            GpuStressRunResult res = new GpuStressRunResult();
            if (stopRequested != null && stopRequested())
            {
                res.Passed = false;
                res.FailureReason = "STOP_REQUESTED";
                return res;
            }

            if (_sim.CurrentMemOffsetMhz >= _sim.MemHardFailOffsetMhz)
            {
                res.Passed = false;
                res.MathMismatchDetected = true;
                res.FailureReason = string.Format(
                    CultureInfo.InvariantCulture,
                    "Simulated GDDR7 checksum mismatch at +{0} MHz memory offset.",
                    _sim.CurrentMemOffsetMhz);
                return res;
            }

            res.Passed = true;
            res.Metrics = _sim.ComputeMetricsForCurrentState();
            res.SamplesCollected = Math.Max(4, passes);
            return res;
        }

        public void Dispose()
        {
        }
    }

    internal static class GpuStressWorkerCodec
    {
        public static string FormatHashHex(bool hasHash, ulong hash)
        {
            return hasHash ? ("0x" + hash.ToString("X16", CultureInfo.InvariantCulture)) : string.Empty;
        }

        public static bool TryParseHashHex(string hex, out ulong hash)
        {
            hash = 0UL;
            if (string.IsNullOrWhiteSpace(hex)) return false;
            string s = hex.Trim();
            if (s.StartsWith("0x", StringComparison.OrdinalIgnoreCase))
            {
                s = s.Substring(2);
            }
            return ulong.TryParse(s, NumberStyles.HexNumber, CultureInfo.InvariantCulture, out hash);
        }

        public static Dictionary<string, object> SerializeStressResult(GpuStressRunResult res)
        {
            Dictionary<string, object> d = new Dictionary<string, object>();
            if (res == null) res = new GpuStressRunResult();
            GpuMetricsSnapshot m = res.Metrics ?? new GpuMetricsSnapshot();

            d["passed"] = res.Passed;
            d["tdrDetected"] = res.TdrDetected;
            d["mathMismatchDetected"] = res.MathMismatchDetected;
            d["clockStretchDetected"] = res.ClockStretchDetected;
            d["displayEvent4101Detected"] = res.DisplayEvent4101Detected;
            d["deviceRemovedHresult"] = res.DeviceRemovedHresult;
            d["failureReason"] = res.FailureReason ?? string.Empty;
            d["samplesCollected"] = res.SamplesCollected;
            d["tensorCoresActive"] = res.TensorCoresActive;
            d["rtCoresActive"] = res.RtCoresActive;
            d["rtMraysPerSec"] = res.RtMraysPerSec;

            Dictionary<string, object> md = new Dictionary<string, object>();
            md["coreClockMhz"] = m.CoreClockMhz;
            md["memClockMhz"] = m.MemClockMhz;
            md["voltageMv"] = m.VoltageMv;
            md["powerWatts"] = m.PowerWatts;
            md["tempC"] = m.TempC;
            md["fanPct"] = m.FanPct;
            md["pstate"] = m.Pstate;
            md["computeGflops"] = m.ComputeGflops;
            md["renderScoreFps"] = m.RenderScoreFps;
            md["vramBandwidthGbs"] = m.VramBandwidthGbs;
            md["throughputPerMhz"] = m.ThroughputPerMhz;
            md["clockStretchPct"] = m.ClockStretchPct;
            d["metrics"] = md;
            return d;
        }

        public static GpuStressRunResult DeserializeStressResult(IDictionary<string, object> d)
        {
            GpuStressRunResult res = new GpuStressRunResult();
            if (d == null) return res;
            res.Passed = GetBool(d, "passed", false);
            res.TdrDetected = GetBool(d, "tdrDetected", false);
            res.MathMismatchDetected = GetBool(d, "mathMismatchDetected", false);
            res.ClockStretchDetected = GetBool(d, "clockStretchDetected", false);
            res.DisplayEvent4101Detected = GetBool(d, "displayEvent4101Detected", false);
            res.DeviceRemovedHresult = GetInt(d, "deviceRemovedHresult", 0);
            res.FailureReason = GetStr(d, "failureReason", string.Empty);
            res.SamplesCollected = GetInt(d, "samplesCollected", 0);
            res.TensorCoresActive = GetBool(d, "tensorCoresActive", false);
            res.RtCoresActive = GetBool(d, "rtCoresActive", false);
            res.RtMraysPerSec = GetDouble(d, "rtMraysPerSec", 0.0);

            IDictionary<string, object> md = d.ContainsKey("metrics") ? (d["metrics"] as IDictionary<string, object>) : null;
            if (md != null)
            {
                GpuMetricsSnapshot m = new GpuMetricsSnapshot();
                m.CoreClockMhz = GetInt(md, "coreClockMhz", 0);
                m.MemClockMhz = GetInt(md, "memClockMhz", 0);
                m.VoltageMv = GetDouble(md, "voltageMv", 0.0);
                m.PowerWatts = GetDouble(md, "powerWatts", 0.0);
                m.TempC = GetDouble(md, "tempC", 0.0);
                m.FanPct = GetInt(md, "fanPct", 0);
                m.Pstate = GetInt(md, "pstate", 0);
                m.ComputeGflops = GetDouble(md, "computeGflops", 0.0);
                m.RenderScoreFps = GetDouble(md, "renderScoreFps", 0.0);
                m.VramBandwidthGbs = GetDouble(md, "vramBandwidthGbs", 0.0);
                m.ThroughputPerMhz = GetDouble(md, "throughputPerMhz", 0.0);
                m.ClockStretchPct = GetDouble(md, "clockStretchPct", 0.0);
                res.Metrics = m;
            }
            return res;
        }

        public static string GetStr(IDictionary<string, object> d, string key, string fallback)
        {
            if (d == null || !d.ContainsKey(key) || d[key] == null) return fallback;
            return Convert.ToString(d[key], CultureInfo.InvariantCulture) ?? fallback;
        }

        public static bool GetBool(IDictionary<string, object> d, string key, bool fallback)
        {
            if (d == null || !d.ContainsKey(key) || d[key] == null) return fallback;
            try { return Convert.ToBoolean(d[key], CultureInfo.InvariantCulture); }
            catch { return fallback; }
        }

        public static int GetInt(IDictionary<string, object> d, string key, int fallback)
        {
            if (d == null || !d.ContainsKey(key) || d[key] == null) return fallback;
            try { return Convert.ToInt32(Math.Round(Convert.ToDouble(d[key], CultureInfo.InvariantCulture))); }
            catch { return fallback; }
        }

        public static double GetDouble(IDictionary<string, object> d, string key, double fallback)
        {
            if (d == null || !d.ContainsKey(key) || d[key] == null) return fallback;
            try { return Convert.ToDouble(d[key], CultureInfo.InvariantCulture); }
            catch { return fallback; }
        }
    }

    /// <summary>
    /// Isolated child-process worker loop (--gpu-stress-worker) that hosts nvcuda.dll + D3D11.
    /// On Windows WDDM, a GPU TDR permanently poisons nvcuda.dll inside the OS process that saw the TDR
    /// (cuCtxCreate_v2 returns rc=999 forever in that PID). Isolating CUDA/D3D11 here lets the parent
    /// GpuDiscoveryEngine kill the poisoned worker PID and spawn a clean process after TDR recovery.
    /// </summary>
    internal static class GpuStressWorkerServer
    {
        public static int RunLoop(int deviceIndex, string stateDir, int parentPid, bool simulate)
        {
            try
            {
                Console.InputEncoding = new UTF8Encoding(false);
                Console.OutputEncoding = new UTF8Encoding(false);
            }
            catch
            {
            }

            if (parentPid > 0)
            {
                Thread parentWatch = new Thread(delegate()
                {
                    while (true)
                    {
                        Thread.Sleep(1000);
                        try
                        {
                            using (Process p = Process.GetProcessById(parentPid))
                            {
                                if (p.HasExited)
                                {
                                    Environment.Exit(0);
                                }
                            }
                        }
                        catch
                        {
                            Environment.Exit(0);
                        }
                    }
                });
                parentWatch.IsBackground = true;
                parentWatch.Start();
            }

            JavaScriptSerializer ser = new JavaScriptSerializer();
            ser.MaxJsonLength = 8 * 1024 * 1024;
            int myPid = Process.GetCurrentProcess().Id;

            IGpuHardwareBackend hw = simulate
                ? (IGpuHardwareBackend)new SimulatedGpuBackend()
                : new LiveNvidiaGpuBackend(deviceIndex);
            IGpuStressBackend inner = simulate
                ? (IGpuStressBackend)new SimulatedGpuStressBackend((SimulatedGpuBackend)hw)
                : new LiveGpuStressBackend(deviceIndex);

            Func<bool> stopFn = delegate()
            {
                return !string.IsNullOrEmpty(stateDir) && GpuStateService.IsStopRequested(stateDir);
            };

            try
            {
                string line;
                while ((line = Console.In.ReadLine()) != null)
                {
                    if (string.IsNullOrWhiteSpace(line)) continue;

                    IDictionary<string, object> req;
                    try
                    {
                        req = ser.DeserializeObject(line) as IDictionary<string, object>;
                    }
                    catch
                    {
                        Dictionary<string, object> bad = new Dictionary<string, object>();
                        bad["ok"] = false;
                        bad["workerPid"] = myPid;
                        bad["error"] = "Invalid JSON request.";
                        Console.Out.WriteLine(ser.Serialize(bad));
                        Console.Out.Flush();
                        continue;
                    }

                    string op = GpuStressWorkerCodec.GetStr(req, "op", string.Empty);
                    if (string.Equals(op, "quit", StringComparison.OrdinalIgnoreCase))
                    {
                        Dictionary<string, object> bye = new Dictionary<string, object>();
                        bye["ok"] = true;
                        bye["workerPid"] = myPid;
                        Console.Out.WriteLine(ser.Serialize(bye));
                        Console.Out.Flush();
                        break;
                    }

                    LiveGpuStressBackend liveInner = inner as LiveGpuStressBackend;
                    if (liveInner != null)
                    {
                        ulong reqFma, reqVram, reqRt;
                        bool hasReqFma = GpuStressWorkerCodec.TryParseHashHex(GpuStressWorkerCodec.GetStr(req, "fmaRefHex", string.Empty), out reqFma);
                        bool hasReqVram = GpuStressWorkerCodec.TryParseHashHex(GpuStressWorkerCodec.GetStr(req, "vramRefHex", string.Empty), out reqVram);
                        bool hasReqRt = GpuStressWorkerCodec.TryParseHashHex(GpuStressWorkerCodec.GetStr(req, "rtRefHex", string.Empty), out reqRt);
                        if (hasReqFma || hasReqVram || hasReqRt)
                        {
                            liveInner.SetReferenceHashes(hasReqFma, reqFma, hasReqVram, reqVram, hasReqRt, reqRt);
                        }
                    }

                    Dictionary<string, object> resp = new Dictionary<string, object>();
                    resp["workerPid"] = myPid;

                    if (string.Equals(op, "init", StringComparison.OrdinalIgnoreCase))
                    {
                        string initErr;
                        bool okInit = inner.Initialize(out initErr);
                        resp["ok"] = okInit;
                        resp["error"] = initErr ?? string.Empty;
                    }
                    else if (string.Equals(op, "combined", StringComparison.OrdinalIgnoreCase))
                    {
                        int durationMs = GpuStressWorkerCodec.GetInt(req, "durationMs", 1000);
                        double baseTp = GpuStressWorkerCodec.GetDouble(req, "baselineTpPerMhz", 0.0);
                        bool captureRef = GpuStressWorkerCodec.GetBool(req, "captureRef", false);
                        GpuStressRunResult r = inner.RunCombinedStress(hw, durationMs, baseTp, captureRef, stopFn);
                        resp["ok"] = true;
                        resp["result"] = GpuStressWorkerCodec.SerializeStressResult(r);
                    }
                    else if (string.Equals(op, "transient", StringComparison.OrdinalIgnoreCase))
                    {
                        int pulses = GpuStressWorkerCodec.GetInt(req, "pulses", 6);
                        double baseTp = GpuStressWorkerCodec.GetDouble(req, "baselineTpPerMhz", 0.0);
                        GpuStressRunResult r = inner.RunTransientCliffGate(hw, pulses, baseTp, stopFn);
                        resp["ok"] = true;
                        resp["result"] = GpuStressWorkerCodec.SerializeStressResult(r);
                    }
                    else if (string.Equals(op, "vram", StringComparison.OrdinalIgnoreCase))
                    {
                        int passes = GpuStressWorkerCodec.GetInt(req, "passes", 12);
                        bool captureRef = GpuStressWorkerCodec.GetBool(req, "captureRef", false);
                        GpuStressRunResult r = inner.RunVramBandwidthCheck(hw, passes, captureRef, stopFn);
                        resp["ok"] = true;
                        resp["result"] = GpuStressWorkerCodec.SerializeStressResult(r);
                    }
                    else if (string.Equals(op, "release", StringComparison.OrdinalIgnoreCase))
                    {
                        inner.ReleaseGpuContexts();
                        resp["ok"] = true;
                    }
                    else
                    {
                        resp["ok"] = false;
                        resp["error"] = "Unknown worker op: " + op;
                    }

                    if (liveInner != null)
                    {
                        resp["fmaRefHex"] = GpuStressWorkerCodec.FormatHashHex(liveInner.HasFmaRefHash, liveInner.LastFmaRefHash);
                        resp["vramRefHex"] = GpuStressWorkerCodec.FormatHashHex(liveInner.HasVramRefHash, liveInner.LastVramRefHash);
                        resp["rtRefHex"] = GpuStressWorkerCodec.FormatHashHex(liveInner.HasRtRefHash, liveInner.LastRtRefHash);
                        resp["tensorActive"] = liveInner.TensorCoresActive;
                        resp["rtCoresActive"] = liveInner.RtCoresActive;
                    }

                    Console.Out.WriteLine(ser.Serialize(resp));
                    Console.Out.Flush();
                }
            }
            finally
            {
                try { inner.Dispose(); } catch { }
            }
            return 0;
        }
    }

    /// <summary>
    /// Parent-side IGpuStressBackend proxy that runs CUDA PTX + D3D11 inside a warm child worker process
    /// (Undervolty.exe --gpu-stress-worker). Survives WDDM TDR poisoning cleanly by killing the poisoned
    /// worker PID on ResetContextsAfterTdr() and spawning a fresh OS process while carrying Phase 0's
    /// 64-bit deterministic FMA & VRAM reference hashes across respawns.
    /// </summary>
    public sealed class OutOfProcessGpuStressBackend : IGpuStressBackend
    {
        private readonly string _exePath;
        private readonly int _deviceIndex;
        private readonly string _stateDir;
        private readonly bool _simulate;
        private readonly JavaScriptSerializer _ser;

        private Process _worker;
        private StreamWriter _workerIn;
        private StreamReader _workerOut;
        private int _currentWorkerPid;
        private bool _hasFmaRefHash;
        private ulong _fmaRefHash;
        private bool _hasVramRefHash;
        private ulong _vramRefHash;
        private bool _hasRtRefHash;
        private ulong _rtRefHash;
        private bool _tensorCoresActive;
        private bool _rtCoresActive;

        public int CurrentWorkerPid { get { return _currentWorkerPid; } }
        public bool HasFmaRefHash { get { return _hasFmaRefHash; } }
        public ulong LastFmaRefHash { get { return _fmaRefHash; } }
        public bool HasVramRefHash { get { return _hasVramRefHash; } }
        public ulong LastVramRefHash { get { return _vramRefHash; } }
        public bool HasRtRefHash { get { return _hasRtRefHash; } }
        public ulong LastRtRefHash { get { return _rtRefHash; } }
        public bool TensorCoresActive { get { return _tensorCoresActive; } }
        public bool RtCoresActive { get { return _rtCoresActive; } }

        public OutOfProcessGpuStressBackend(string exePath, int deviceIndex, string stateDir, bool simulate)
        {
            _exePath = exePath ?? string.Empty;
            _deviceIndex = Math.Max(0, deviceIndex);
            _stateDir = stateDir ?? string.Empty;
            _simulate = simulate;
            _ser = new JavaScriptSerializer();
            _ser.MaxJsonLength = 8 * 1024 * 1024;
        }

        private bool EnsureWorkerStarted(out string error)
        {
            error = string.Empty;
            if (_worker != null)
            {
                try
                {
                    if (!_worker.HasExited && _workerIn != null && _workerOut != null)
                    {
                        return true;
                    }
                }
                catch
                {
                }
                KillWorkerProcess();
            }

            if (string.IsNullOrEmpty(_exePath) || !File.Exists(_exePath))
            {
                error = "Undervolty.exe executable not found for GPU stress worker.";
                return false;
            }

            try
            {
                string cleanStateDir = (_stateDir ?? string.Empty).TrimEnd('\\', '/');
                StringBuilder argSb = new StringBuilder();
                argSb.AppendFormat(
                    CultureInfo.InvariantCulture,
                    "--gpu-stress-worker --device {0} --parent-pid {1}",
                    _deviceIndex,
                    Process.GetCurrentProcess().Id);
                if (!string.IsNullOrEmpty(cleanStateDir))
                {
                    argSb.AppendFormat(CultureInfo.InvariantCulture, " --state-dir \"{0}\"", cleanStateDir);
                }
                if (_simulate)
                {
                    argSb.Append(" --simulate");
                }

                ProcessStartInfo psi = new ProcessStartInfo();
                psi.FileName = _exePath;
                psi.Arguments = argSb.ToString();
                psi.UseShellExecute = false;
                psi.CreateNoWindow = true;
                psi.RedirectStandardInput = true;
                psi.RedirectStandardOutput = true;
                psi.RedirectStandardError = true;
                psi.StandardOutputEncoding = new UTF8Encoding(false);
                psi.StandardErrorEncoding = new UTF8Encoding(false);

                Process p = new Process();
                p.StartInfo = psi;
                p.ErrorDataReceived += delegate(object s, DataReceivedEventArgs ev) { };
                if (!p.Start())
                {
                    p.Dispose();
                    error = "Failed to spawn Undervolty GPU stress worker process.";
                    return false;
                }
                p.BeginErrorReadLine();

                _worker = p;
                _workerIn = new StreamWriter(p.StandardInput.BaseStream, new UTF8Encoding(false));
                _workerIn.AutoFlush = true;
                _workerOut = p.StandardOutput;
                _currentWorkerPid = p.Id;
                return true;
            }
            catch (Exception ex)
            {
                KillWorkerProcess();
                error = "Could not start GPU stress worker: " + ex.Message;
                return false;
            }
        }

        private void KillWorkerProcess()
        {
            try
            {
                if (_workerIn != null)
                {
                    try { _workerIn.Dispose(); } catch { }
                    _workerIn = null;
                }
                _workerOut = null;
                if (_worker != null)
                {
                    try
                    {
                        if (!_worker.HasExited)
                        {
                            _worker.Kill();
                            _worker.WaitForExit(3000);
                        }
                    }
                    catch
                    {
                    }
                    try { _worker.Dispose(); } catch { }
                    _worker = null;
                }
            }
            catch
            {
                _worker = null;
                _workerIn = null;
                _workerOut = null;
            }
            _currentWorkerPid = 0;
        }

        private IDictionary<string, object> SendCommand(
            Dictionary<string, object> payload,
            int timeoutMs,
            Func<bool> stopRequested,
            out bool timedOut,
            out bool workerCrashed,
            out bool stoppedByUser,
            out string transportError)
        {
            timedOut = false;
            workerCrashed = false;
            stoppedByUser = false;
            transportError = string.Empty;

            if (!EnsureWorkerStarted(out transportError))
            {
                workerCrashed = true;
                return null;
            }

            if (_hasFmaRefHash)
            {
                payload["fmaRefHex"] = GpuStressWorkerCodec.FormatHashHex(true, _fmaRefHash);
            }
            if (_hasVramRefHash)
            {
                payload["vramRefHex"] = GpuStressWorkerCodec.FormatHashHex(true, _vramRefHash);
            }
            if (_hasRtRefHash)
            {
                payload["rtRefHex"] = GpuStressWorkerCodec.FormatHashHex(true, _rtRefHash);
            }

            try
            {
                _workerIn.WriteLine(_ser.Serialize(payload));
                _workerIn.Flush();
            }
            catch (Exception ex)
            {
                transportError = "GPU stress worker stdin write failed: " + ex.Message;
                workerCrashed = true;
                KillWorkerProcess();
                return null;
            }

            StreamReader readerRef = _workerOut;
            string replyLine = null;
            Exception readEx = null;
            ManualResetEventSlim readDone = new ManualResetEventSlim(false);

            Thread readerThread = new Thread(delegate()
            {
                try
                {
                    replyLine = readerRef.ReadLine();
                }
                catch (Exception ex)
                {
                    readEx = ex;
                }
                finally
                {
                    readDone.Set();
                }
            });
            readerThread.IsBackground = true;
            readerThread.Start();

            Stopwatch sw = Stopwatch.StartNew();
            int deadlineMs = Math.Max(5000, timeoutMs);
            while (!readDone.Wait(100))
            {
                if (stopRequested != null && stopRequested())
                {
                    stoppedByUser = true;
                    KillWorkerProcess();
                    readDone.Wait(500);
                    readDone.Dispose();
                    return null;
                }
                if (sw.ElapsedMilliseconds >= deadlineMs)
                {
                    timedOut = true;
                    transportError = "GPU stress worker timed out (" + deadlineMs.ToString(CultureInfo.InvariantCulture) + " ms) - hung CUDA/Tensor/RT/D3D11 call terminated.";
                    KillWorkerProcess();
                    readDone.Wait(500);
                    readDone.Dispose();
                    return null;
                }
            }
            readDone.Dispose();

            if (readEx != null || replyLine == null)
            {
                workerCrashed = true;
                transportError = readEx != null
                    ? ("GPU stress worker read failed: " + readEx.Message)
                    : "GPU stress worker exited unexpectedly (possible hard TDR/driver reset).";
                KillWorkerProcess();
                return null;
            }

            try
            {
                IDictionary<string, object> resp = _ser.DeserializeObject(replyLine) as IDictionary<string, object>;
                if (resp == null)
                {
                    workerCrashed = true;
                    transportError = "Malformed JSON response from GPU stress worker.";
                    KillWorkerProcess();
                    return null;
                }

                int wPid = GpuStressWorkerCodec.GetInt(resp, "workerPid", 0);
                if (wPid > 0) _currentWorkerPid = wPid;

                ulong fmaH;
                if (GpuStressWorkerCodec.TryParseHashHex(GpuStressWorkerCodec.GetStr(resp, "fmaRefHex", string.Empty), out fmaH))
                {
                    _hasFmaRefHash = true;
                    _fmaRefHash = fmaH;
                }
                ulong vramH;
                if (GpuStressWorkerCodec.TryParseHashHex(GpuStressWorkerCodec.GetStr(resp, "vramRefHex", string.Empty), out vramH))
                {
                    _hasVramRefHash = true;
                    _vramRefHash = vramH;
                }
                ulong rtH;
                if (GpuStressWorkerCodec.TryParseHashHex(GpuStressWorkerCodec.GetStr(resp, "rtRefHex", string.Empty), out rtH))
                {
                    _hasRtRefHash = true;
                    _rtRefHash = rtH;
                }
                if (resp.ContainsKey("tensorActive"))
                {
                    _tensorCoresActive = GpuStressWorkerCodec.GetBool(resp, "tensorActive", _tensorCoresActive);
                }
                if (resp.ContainsKey("rtCoresActive"))
                {
                    _rtCoresActive = GpuStressWorkerCodec.GetBool(resp, "rtCoresActive", _rtCoresActive);
                }
                return resp;
            }
            catch (Exception ex)
            {
                workerCrashed = true;
                transportError = "Failed parsing GPU stress worker response: " + ex.Message;
                KillWorkerProcess();
                return null;
            }
        }

        public bool Initialize(out string error)
        {
            error = string.Empty;
            Dictionary<string, object> req = new Dictionary<string, object>();
            req["op"] = "init";
            bool timedOut, crashed, stopped;
            string txErr;
            IDictionary<string, object> resp = SendCommand(req, 20000, null, out timedOut, out crashed, out stopped, out txErr);
            if (resp == null)
            {
                error = !string.IsNullOrEmpty(txErr) ? txErr : "GPU stress worker failed during init.";
                return false;
            }
            bool ok = GpuStressWorkerCodec.GetBool(resp, "ok", false);
            if (!ok)
            {
                error = GpuStressWorkerCodec.GetStr(resp, "error", "GPU stress worker init returned false.");
                KillWorkerProcess();
            }
            return ok;
        }

        public void ResetContextsAfterTdr()
        {
            // Terminate the poisoned child OS process so the next Initialize()/stress call spawns
            // a brand-new process with clean nvcuda.dll + D3D11 KMD handles.
            KillWorkerProcess();
        }

        public void ReleaseGpuContexts()
        {
            if (_worker == null) return;
            try
            {
                if (_worker.HasExited)
                {
                    KillWorkerProcess();
                    return;
                }
            }
            catch
            {
                KillWorkerProcess();
                return;
            }

            Dictionary<string, object> req = new Dictionary<string, object>();
            req["op"] = "release";
            bool timedOut, crashed, stopped;
            string txErr;
            IDictionary<string, object> resp = SendCommand(req, 10000, null, out timedOut, out crashed, out stopped, out txErr);
            if (resp == null)
            {
                KillWorkerProcess();
            }
        }

        private GpuStressRunResult ExecuteStressOp(Dictionary<string, object> req, int timeoutMs, Func<bool> stopRequested)
        {
            bool timedOut, crashed, stopped;
            string txErr;
            IDictionary<string, object> resp = SendCommand(req, timeoutMs, stopRequested, out timedOut, out crashed, out stopped, out txErr);
            if (stopped)
            {
                GpuStressRunResult stopRes = new GpuStressRunResult();
                stopRes.Passed = false;
                stopRes.FailureReason = "STOP_REQUESTED";
                return stopRes;
            }
            if (resp == null)
            {
                GpuStressRunResult failRes = new GpuStressRunResult();
                failRes.Passed = false;
                failRes.TdrDetected = true;
                failRes.FailureReason = !string.IsNullOrEmpty(txErr) ? txErr : "GPU stress worker crashed during execution.";
                return failRes;
            }

            IDictionary<string, object> resDict = resp.ContainsKey("result") ? (resp["result"] as IDictionary<string, object>) : null;
            if (resDict == null)
            {
                GpuStressRunResult badRes = new GpuStressRunResult();
                badRes.Passed = false;
                badRes.TdrDetected = true;
                badRes.FailureReason = GpuStressWorkerCodec.GetStr(resp, "error", "Missing stress result payload from worker.");
                return badRes;
            }
            return GpuStressWorkerCodec.DeserializeStressResult(resDict);
        }

        public GpuStressRunResult RunCombinedStress(
            IGpuHardwareBackend hw,
            int durationMs,
            double baselineThroughputPerMhz,
            bool captureReferenceHash,
            Func<bool> stopRequested)
        {
            Dictionary<string, object> req = new Dictionary<string, object>();
            req["op"] = "combined";
            req["durationMs"] = durationMs;
            req["baselineTpPerMhz"] = baselineThroughputPerMhz;
            req["captureRef"] = captureReferenceHash;
            return ExecuteStressOp(req, Math.Max(30000, durationMs + 30000), stopRequested);
        }

        public GpuStressRunResult RunTransientCliffGate(
            IGpuHardwareBackend hw,
            int pulseCount,
            double baselineThroughputPerMhz,
            Func<bool> stopRequested)
        {
            Dictionary<string, object> req = new Dictionary<string, object>();
            req["op"] = "transient";
            req["pulses"] = pulseCount;
            req["baselineTpPerMhz"] = baselineThroughputPerMhz;
            int estMs = Math.Max(4, pulseCount) * 2600;
            return ExecuteStressOp(req, Math.Max(45000, estMs + 30000), stopRequested);
        }

        public GpuStressRunResult RunVramBandwidthCheck(
            IGpuHardwareBackend hw,
            int passes,
            bool captureReferenceHash,
            Func<bool> stopRequested)
        {
            Dictionary<string, object> req = new Dictionary<string, object>();
            req["op"] = "vram";
            req["passes"] = passes;
            req["captureRef"] = captureReferenceHash;
            return ExecuteStressOp(req, 45000, stopRequested);
        }

        public void Dispose()
        {
            try
            {
                if (_worker != null && !_worker.HasExited && _workerIn != null)
                {
                    Dictionary<string, object> bye = new Dictionary<string, object>();
                    bye["op"] = "quit";
                    _workerIn.WriteLine(_ser.Serialize(bye));
                    _workerIn.Flush();
                    _worker.WaitForExit(1500);
                }
            }
            catch
            {
            }
            KillWorkerProcess();
        }
    }
}
