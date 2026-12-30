using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;

namespace Undervolty.App
{
    /// <summary>
    /// Built-in zero-dependency Vulkan 1.2 Hardware Ray-Tracing (RT Core) stress & deterministic
    /// FNV-1a checksum engine using vulkan-1.dll (VK_KHR_acceleration_structure + VK_KHR_ray_query).
    /// Builds a 4-layer 3D triangle mesh (8,192 triangles) into a hardware BVH BLAS + TLAS in GPU VRAM
    /// and dispatches a SPIR-V 1.4 compute shader executing OpRayQueryProceedKHR ray-triangle traversal
    /// on physical RT Cores, hashing every committed hit type + primitive index back to the host.
    /// Pure safe C# 5 — zero external downloads, graceful fallback on non-RT GPUs.
    /// </summary>
    internal sealed class VulkanRtCoreStress : IDisposable
    {
        private const uint WorkgroupSizeX = 64u;
        private const uint WorkgroupCountX = 256u; // 256 * 64 = 16,384 threads
        private const uint TotalThreads = WorkgroupCountX * WorkgroupSizeX;
        private const uint RaysPerThread = 32u; // 16,384 * 32 = 524,288 BVH rays per dispatch
        private const ulong RaysPerDispatch = (ulong)TotalThreads * (ulong)RaysPerThread;

        private const int VkSuccess = 0;
        private const int VkTimeout = 2;
        private const int VkErrorDeviceLost = -4;

        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        private static extern IntPtr LoadLibraryW(string lpLibFileName);

        [DllImport("kernel32.dll", CharSet = CharSet.Ansi, SetLastError = true)]
        private static extern IntPtr GetProcAddress(IntPtr hModule, string procName);

        // Vulkan core & extension delegates (resolved dynamically from vulkan-1.dll / vkGetDeviceProcAddr)
        [UnmanagedFunctionPointer(CallingConvention.StdCall)] private delegate int PfnCreateInstance(ref VkInstanceCreateInfo ci, IntPtr alloc, out IntPtr inst);
        [UnmanagedFunctionPointer(CallingConvention.StdCall)] private delegate void PfnDestroyInstance(IntPtr inst, IntPtr alloc);
        [UnmanagedFunctionPointer(CallingConvention.StdCall)] private delegate int PfnEnumPhysDevs(IntPtr inst, ref uint count, IntPtr[] devs);
        [UnmanagedFunctionPointer(CallingConvention.StdCall)] private delegate void PfnGetPhysProps(IntPtr pdev, IntPtr pProps);
        [UnmanagedFunctionPointer(CallingConvention.StdCall)] private delegate int PfnEnumDevExts(IntPtr pdev, IntPtr pLayer, ref uint count, IntPtr pProps);
        [UnmanagedFunctionPointer(CallingConvention.StdCall)] private delegate void PfnGetPhysFeats2(IntPtr pdev, IntPtr pFeats2);
        [UnmanagedFunctionPointer(CallingConvention.StdCall)] private delegate void PfnGetQueueFams(IntPtr pdev, ref uint count, [Out] VkQueueFamilyProperties[] props);
        [UnmanagedFunctionPointer(CallingConvention.StdCall)] private delegate void PfnGetPhysMemProps(IntPtr pdev, out VkPhysicalDeviceMemoryProperties props);
        [UnmanagedFunctionPointer(CallingConvention.StdCall)] private delegate int PfnCreateDevice(IntPtr pdev, ref VkDeviceCreateInfo ci, IntPtr alloc, out IntPtr dev);
        [UnmanagedFunctionPointer(CallingConvention.StdCall)] private delegate void PfnDestroyDevice(IntPtr dev, IntPtr alloc);
        [UnmanagedFunctionPointer(CallingConvention.StdCall)] private delegate void PfnGetDeviceQueue(IntPtr dev, uint qf, uint qi, out IntPtr queue);
        [UnmanagedFunctionPointer(CallingConvention.StdCall)] private delegate IntPtr PfnGetDeviceProcAddr(IntPtr dev, [MarshalAs(UnmanagedType.LPStr)] string name);
        [UnmanagedFunctionPointer(CallingConvention.StdCall)] private delegate int PfnCreateBuffer(IntPtr dev, ref VkBufferCreateInfo ci, IntPtr alloc, out ulong buf);
        [UnmanagedFunctionPointer(CallingConvention.StdCall)] private delegate void PfnDestroyBuffer(IntPtr dev, ulong buf, IntPtr alloc);
        [UnmanagedFunctionPointer(CallingConvention.StdCall)] private delegate void PfnGetBufMemReqs(IntPtr dev, ulong buf, out VkMemoryRequirements req);
        [UnmanagedFunctionPointer(CallingConvention.StdCall)] private delegate int PfnAllocMem(IntPtr dev, ref VkMemoryAllocateInfo ai, IntPtr alloc, out ulong mem);
        [UnmanagedFunctionPointer(CallingConvention.StdCall)] private delegate void PfnFreeMem(IntPtr dev, ulong mem, IntPtr alloc);
        [UnmanagedFunctionPointer(CallingConvention.StdCall)] private delegate int PfnBindBufMem(IntPtr dev, ulong buf, ulong mem, ulong off);
        [UnmanagedFunctionPointer(CallingConvention.StdCall)] private delegate int PfnMapMem(IntPtr dev, ulong mem, ulong off, ulong sz, uint flags, out IntPtr ppData);
        [UnmanagedFunctionPointer(CallingConvention.StdCall)] private delegate void PfnUnmapMem(IntPtr dev, ulong mem);
        [UnmanagedFunctionPointer(CallingConvention.StdCall)] private delegate int PfnCreateDescSetLayout(IntPtr dev, ref VkDescriptorSetLayoutCreateInfo ci, IntPtr alloc, out ulong dsl);
        [UnmanagedFunctionPointer(CallingConvention.StdCall)] private delegate void PfnDestroyDescSetLayout(IntPtr dev, ulong dsl, IntPtr alloc);
        [UnmanagedFunctionPointer(CallingConvention.StdCall)] private delegate int PfnCreatePipeLayout(IntPtr dev, ref VkPipelineLayoutCreateInfo ci, IntPtr alloc, out ulong pl);
        [UnmanagedFunctionPointer(CallingConvention.StdCall)] private delegate void PfnDestroyPipeLayout(IntPtr dev, ulong pl, IntPtr alloc);
        [UnmanagedFunctionPointer(CallingConvention.StdCall)] private delegate int PfnCreateShaderMod(IntPtr dev, ref VkShaderModuleCreateInfo ci, IntPtr alloc, out ulong sm);
        [UnmanagedFunctionPointer(CallingConvention.StdCall)] private delegate void PfnDestroyShaderMod(IntPtr dev, ulong sm, IntPtr alloc);
        [UnmanagedFunctionPointer(CallingConvention.StdCall)] private delegate int PfnCreateComputePipes(IntPtr dev, ulong cache, uint cnt, ref VkComputePipelineCreateInfo ci, IntPtr alloc, out ulong pipe);
        [UnmanagedFunctionPointer(CallingConvention.StdCall)] private delegate void PfnDestroyPipe(IntPtr dev, ulong pipe, IntPtr alloc);
        [UnmanagedFunctionPointer(CallingConvention.StdCall)] private delegate int PfnCreateDescPool(IntPtr dev, ref VkDescriptorPoolCreateInfo ci, IntPtr alloc, out ulong pool);
        [UnmanagedFunctionPointer(CallingConvention.StdCall)] private delegate void PfnDestroyDescPool(IntPtr dev, ulong pool, IntPtr alloc);
        [UnmanagedFunctionPointer(CallingConvention.StdCall)] private delegate int PfnAllocDescSets(IntPtr dev, ref VkDescriptorSetAllocateInfo ai, out ulong ds);
        [UnmanagedFunctionPointer(CallingConvention.StdCall)] private delegate void PfnUpdateDescSets(IntPtr dev, uint writeCnt, [In] VkWriteDescriptorSet[] writes, uint copyCnt, IntPtr copies);
        [UnmanagedFunctionPointer(CallingConvention.StdCall)] private delegate int PfnCreateCmdPool(IntPtr dev, ref VkCommandPoolCreateInfo ci, IntPtr alloc, out ulong pool);
        [UnmanagedFunctionPointer(CallingConvention.StdCall)] private delegate void PfnDestroyCmdPool(IntPtr dev, ulong pool, IntPtr alloc);
        [UnmanagedFunctionPointer(CallingConvention.StdCall)] private delegate int PfnAllocCmdBufs(IntPtr dev, ref VkCommandBufferAllocateInfo ai, out IntPtr cmd);
        [UnmanagedFunctionPointer(CallingConvention.StdCall)] private delegate int PfnBeginCmdBuf(IntPtr cmd, ref VkCommandBufferBeginInfo bi);
        [UnmanagedFunctionPointer(CallingConvention.StdCall)] private delegate int PfnEndCmdBuf(IntPtr cmd);
        [UnmanagedFunctionPointer(CallingConvention.StdCall)] private delegate void PfnCmdBindPipe(IntPtr cmd, int bindPoint, ulong pipe);
        [UnmanagedFunctionPointer(CallingConvention.StdCall)] private delegate void PfnCmdBindDescSets(IntPtr cmd, int bindPoint, ulong layout, uint firstSet, uint setCnt, ref ulong ds, uint dynCnt, IntPtr dynOff);
        [UnmanagedFunctionPointer(CallingConvention.StdCall)] private delegate void PfnCmdDispatch(IntPtr cmd, uint gx, uint gy, uint gz);
        [UnmanagedFunctionPointer(CallingConvention.StdCall)] private delegate int PfnCreateFence(IntPtr dev, ref VkFenceCreateInfo ci, IntPtr alloc, out ulong fence);
        [UnmanagedFunctionPointer(CallingConvention.StdCall)] private delegate void PfnDestroyFence(IntPtr dev, ulong fence, IntPtr alloc);
        [UnmanagedFunctionPointer(CallingConvention.StdCall)] private delegate int PfnResetFences(IntPtr dev, uint cnt, ref ulong fence);
        [UnmanagedFunctionPointer(CallingConvention.StdCall)] private delegate int PfnWaitForFences(IntPtr dev, uint cnt, ref ulong fence, uint waitAll, ulong timeoutNs);
        [UnmanagedFunctionPointer(CallingConvention.StdCall)] private delegate int PfnQueueSubmit(IntPtr q, uint cnt, ref VkSubmitInfo si, ulong fence);
        [UnmanagedFunctionPointer(CallingConvention.StdCall)] private delegate int PfnQueueWaitIdle(IntPtr q);

        // Device-level RT extension delegates
        [UnmanagedFunctionPointer(CallingConvention.StdCall)] private delegate ulong PfnGetBufAddr(IntPtr dev, ref VkBufferDeviceAddressInfo info);
        [UnmanagedFunctionPointer(CallingConvention.StdCall)] private delegate void PfnGetAsBuildSizes(IntPtr dev, int buildType, ref VkAsBuildGeometryInfo buildInfo, ref uint maxPrimCounts, ref VkAsBuildSizesInfo sizeInfo);
        [UnmanagedFunctionPointer(CallingConvention.StdCall)] private delegate int PfnCreateAs(IntPtr dev, ref VkAsCreateInfo ci, IntPtr alloc, out ulong accel);
        [UnmanagedFunctionPointer(CallingConvention.StdCall)] private delegate void PfnDestroyAs(IntPtr dev, ulong accel, IntPtr alloc);
        [UnmanagedFunctionPointer(CallingConvention.StdCall)] private delegate ulong PfnGetAsAddr(IntPtr dev, ref VkAsDeviceAddressInfo info);
        [UnmanagedFunctionPointer(CallingConvention.StdCall)] private delegate void PfnCmdBuildAs(IntPtr cmd, uint infoCount, ref VkAsBuildGeometryInfo infos, ref IntPtr ppBuildRangeInfos);

        [StructLayout(LayoutKind.Sequential)] private struct VkApplicationInfo { public int sType; public IntPtr pNext; public IntPtr pApplicationName; public uint applicationVersion; public IntPtr pEngineName; public uint engineVersion; public uint apiVersion; }
        [StructLayout(LayoutKind.Sequential)] private struct VkInstanceCreateInfo { public int sType; public IntPtr pNext; public uint flags; public IntPtr pApplicationInfo; public uint enabledLayerCount; public IntPtr ppEnabledLayerNames; public uint enabledExtensionCount; public IntPtr ppEnabledExtensionNames; }
        [StructLayout(LayoutKind.Sequential)] private struct VkQueueFamilyProperties { public uint queueFlags; public uint queueCount; public uint timestampValidBits; public uint minImgW; public uint minImgH; public uint minImgD; }
        [StructLayout(LayoutKind.Sequential)] private struct VkMemoryType { public uint propertyFlags; public uint heapIndex; }
        [StructLayout(LayoutKind.Sequential)] private struct VkMemoryHeap { public ulong size; public uint flags; public uint pad; }
        [StructLayout(LayoutKind.Sequential)] private struct VkPhysicalDeviceMemoryProperties
        {
            public uint memoryTypeCount;
            [MarshalAs(UnmanagedType.ByValArray, SizeConst = 32)] public VkMemoryType[] memoryTypes;
            public uint memoryHeapCount;
            [MarshalAs(UnmanagedType.ByValArray, SizeConst = 16)] public VkMemoryHeap[] memoryHeaps;
        }
        [StructLayout(LayoutKind.Sequential)] private struct VkDeviceQueueCreateInfo { public int sType; public IntPtr pNext; public uint flags; public uint queueFamilyIndex; public uint queueCount; public IntPtr pQueuePriorities; }
        [StructLayout(LayoutKind.Sequential)] private struct VkDeviceCreateInfo { public int sType; public IntPtr pNext; public uint flags; public uint queueCreateInfoCount; public IntPtr pQueueCreateInfos; public uint enabledLayerCount; public IntPtr ppEnabledLayerNames; public uint enabledExtensionCount; public IntPtr ppEnabledExtensionNames; public IntPtr pEnabledFeatures; }
        [StructLayout(LayoutKind.Sequential)] private struct VkFeatBufferDeviceAddress { public int sType; public IntPtr pNext; public uint bufferDeviceAddress; public uint bufferDeviceAddressCaptureReplay; public uint bufferDeviceAddressMultiDevice; }
        [StructLayout(LayoutKind.Sequential)] private struct VkFeatAccelStruct { public int sType; public IntPtr pNext; public uint accelerationStructure; public uint accelerationStructureCaptureReplay; public uint accelerationStructureIndirectBuild; public uint accelerationStructureHostCommands; public uint descriptorBindingAccelerationStructureUpdateAfterBind; }
        [StructLayout(LayoutKind.Sequential)] private struct VkFeatRayQuery { public int sType; public IntPtr pNext; public uint rayQuery; }
        [StructLayout(LayoutKind.Sequential)] private struct VkBufferCreateInfo { public int sType; public IntPtr pNext; public uint flags; public ulong size; public uint usage; public int sharingMode; public uint queueFamilyIndexCount; public IntPtr pQueueFamilyIndices; }
        [StructLayout(LayoutKind.Sequential)] private struct VkMemoryRequirements { public ulong size; public ulong alignment; public uint memoryTypeBits; }
        [StructLayout(LayoutKind.Sequential)] private struct VkMemoryAllocateFlagsInfo { public int sType; public IntPtr pNext; public uint flags; public uint deviceMask; }
        [StructLayout(LayoutKind.Sequential)] private struct VkMemoryAllocateInfo { public int sType; public IntPtr pNext; public ulong allocationSize; public uint memoryTypeIndex; }
        [StructLayout(LayoutKind.Sequential)] private struct VkBufferDeviceAddressInfo { public int sType; public IntPtr pNext; public ulong buffer; }

        [StructLayout(LayoutKind.Explicit, Size = 64)]
        private struct VkAsGeometryDataUnion
        {
            [FieldOffset(0)]  public int sType;
            [FieldOffset(8)]  public IntPtr pNext;
            [FieldOffset(16)] public int vertexFormat;
            [FieldOffset(16)] public uint arrayOfPointers;
            [FieldOffset(24)] public ulong dataAddress;
            [FieldOffset(32)] public ulong vertexStride;
            [FieldOffset(40)] public uint maxVertex;
            [FieldOffset(44)] public int indexType;
            [FieldOffset(48)] public ulong indexData;
            [FieldOffset(56)] public ulong transformData;
        }
        [StructLayout(LayoutKind.Sequential)] private struct VkAsGeometry { public int sType; public IntPtr pNext; public int geometryType; public VkAsGeometryDataUnion geometry; public uint flags; }
        [StructLayout(LayoutKind.Sequential)] private struct VkAsBuildGeometryInfo { public int sType; public IntPtr pNext; public int type; public uint flags; public int mode; public ulong srcAccelerationStructure; public ulong dstAccelerationStructure; public uint geometryCount; public IntPtr pGeometries; public IntPtr ppGeometries; public ulong scratchData; }
        [StructLayout(LayoutKind.Sequential)] private struct VkAsBuildRangeInfo { public uint primitiveCount; public uint primitiveOffset; public uint firstVertex; public uint transformOffset; }
        [StructLayout(LayoutKind.Sequential)] private struct VkAsBuildSizesInfo { public int sType; public IntPtr pNext; public ulong accelerationStructureSize; public ulong updateScratchSize; public ulong buildScratchSize; }
        [StructLayout(LayoutKind.Sequential)] private struct VkAsCreateInfo { public int sType; public IntPtr pNext; public uint createFlags; public ulong buffer; public ulong offset; public ulong size; public int type; public ulong deviceAddress; }
        [StructLayout(LayoutKind.Sequential)] private struct VkAsDeviceAddressInfo { public int sType; public IntPtr pNext; public ulong accelerationStructure; }
        [StructLayout(LayoutKind.Sequential)] private struct VkAsInstance
        {
            public float m00, m01, m02, m03;
            public float m10, m11, m12, m13;
            public float m20, m21, m22, m23;
            public uint instanceCustomIndexAndMask;
            public uint sbtOffsetAndFlags;
            public ulong accelerationStructureReference;
        }
        [StructLayout(LayoutKind.Sequential)] private struct VkDescriptorSetLayoutBinding { public uint binding; public int descriptorType; public uint descriptorCount; public uint stageFlags; public IntPtr pImmutableSamplers; }
        [StructLayout(LayoutKind.Sequential)] private struct VkDescriptorSetLayoutCreateInfo { public int sType; public IntPtr pNext; public uint flags; public uint bindingCount; public IntPtr pBindings; }
        [StructLayout(LayoutKind.Sequential)] private struct VkPipelineLayoutCreateInfo { public int sType; public IntPtr pNext; public uint flags; public uint setLayoutCount; public IntPtr pSetLayouts; public uint pushConstantRangeCount; public IntPtr pPushConstantRanges; }
        [StructLayout(LayoutKind.Sequential)] private struct VkShaderModuleCreateInfo { public int sType; public IntPtr pNext; public uint flags; public UIntPtr codeSize; public IntPtr pCode; }
        [StructLayout(LayoutKind.Sequential)] private struct VkPipelineShaderStageCreateInfo { public int sType; public IntPtr pNext; public uint flags; public uint stage; public ulong module; public IntPtr pName; public IntPtr pSpecializationInfo; }
        [StructLayout(LayoutKind.Sequential)] private struct VkComputePipelineCreateInfo { public int sType; public IntPtr pNext; public uint flags; public VkPipelineShaderStageCreateInfo stage; public ulong layout; public ulong basePipelineHandle; public int basePipelineIndex; }
        [StructLayout(LayoutKind.Sequential)] private struct VkDescriptorPoolSize { public int type; public uint descriptorCount; }
        [StructLayout(LayoutKind.Sequential)] private struct VkDescriptorPoolCreateInfo { public int sType; public IntPtr pNext; public uint flags; public uint maxSets; public uint poolSizeCount; public IntPtr pPoolSizes; }
        [StructLayout(LayoutKind.Sequential)] private struct VkDescriptorSetAllocateInfo { public int sType; public IntPtr pNext; public ulong descriptorPool; public uint descriptorSetCount; public IntPtr pSetLayouts; }
        [StructLayout(LayoutKind.Sequential)] private struct VkDescriptorBufferInfo { public ulong buffer; public ulong offset; public ulong range; }
        [StructLayout(LayoutKind.Sequential)] private struct VkWriteDescriptorSetAs { public int sType; public IntPtr pNext; public uint accelerationStructureCount; public IntPtr pAccelerationStructures; }
        [StructLayout(LayoutKind.Sequential)] private struct VkWriteDescriptorSet { public int sType; public IntPtr pNext; public ulong dstSet; public uint dstBinding; public uint dstArrayElement; public uint descriptorCount; public int descriptorType; public IntPtr pImageInfo; public IntPtr pBufferInfo; public IntPtr pTexelBufferView; }
        [StructLayout(LayoutKind.Sequential)] private struct VkCommandPoolCreateInfo { public int sType; public IntPtr pNext; public uint flags; public uint queueFamilyIndex; }
        [StructLayout(LayoutKind.Sequential)] private struct VkCommandBufferAllocateInfo { public int sType; public IntPtr pNext; public ulong commandPool; public int level; public uint commandBufferCount; }
        [StructLayout(LayoutKind.Sequential)] private struct VkCommandBufferBeginInfo { public int sType; public IntPtr pNext; public uint flags; public IntPtr pInheritanceInfo; }
        [StructLayout(LayoutKind.Sequential)] private struct VkFenceCreateInfo { public int sType; public IntPtr pNext; public uint flags; }
        [StructLayout(LayoutKind.Sequential)] private struct VkSubmitInfo { public int sType; public IntPtr pNext; public uint waitSemaphoreCount; public IntPtr pWaitSemaphores; public IntPtr pWaitDstStageMask; public uint commandBufferCount; public IntPtr pCommandBuffers; public uint signalSemaphoreCount; public IntPtr pSignalSemaphores; }

        private readonly int _deviceIndex;
        private readonly object _syncLock = new object();

        private IntPtr _vkLib;
        private PfnCreateInstance _vkCreateInstance;
        private PfnDestroyInstance _vkDestroyInstance;
        private PfnEnumPhysDevs _vkEnumPhysDevs;
        private PfnGetPhysProps _vkGetPhysProps;
        private PfnEnumDevExts _vkEnumDevExts;
        private PfnGetPhysFeats2 _vkGetPhysFeats2;
        private PfnGetQueueFams _vkGetQueueFams;
        private PfnGetPhysMemProps _vkGetPhysMemProps;
        private PfnCreateDevice _vkCreateDevice;
        private PfnDestroyDevice _vkDestroyDevice;
        private PfnGetDeviceQueue _vkGetDeviceQueue;
        private PfnGetDeviceProcAddr _vkGetDeviceProcAddr;
        private PfnCreateBuffer _vkCreateBuffer;
        private PfnDestroyBuffer _vkDestroyBuffer;
        private PfnGetBufMemReqs _vkGetBufMemReqs;
        private PfnAllocMem _vkAllocMem;
        private PfnFreeMem _vkFreeMem;
        private PfnBindBufMem _vkBindBufMem;
        private PfnMapMem _vkMapMem;
        private PfnUnmapMem _vkUnmapMem;
        private PfnCreateDescSetLayout _vkCreateDescSetLayout;
        private PfnDestroyDescSetLayout _vkDestroyDescSetLayout;
        private PfnCreatePipeLayout _vkCreatePipeLayout;
        private PfnDestroyPipeLayout _vkDestroyPipeLayout;
        private PfnCreateShaderMod _vkCreateShaderMod;
        private PfnDestroyShaderMod _vkDestroyShaderMod;
        private PfnCreateComputePipes _vkCreateComputePipes;
        private PfnDestroyPipe _vkDestroyPipe;
        private PfnCreateDescPool _vkCreateDescPool;
        private PfnDestroyDescPool _vkDestroyDescPool;
        private PfnAllocDescSets _vkAllocDescSets;
        private PfnUpdateDescSets _vkUpdateDescSets;
        private PfnCreateCmdPool _vkCreateCmdPool;
        private PfnDestroyCmdPool _vkDestroyCmdPool;
        private PfnAllocCmdBufs _vkAllocCmdBufs;
        private PfnBeginCmdBuf _vkBeginCmdBuf;
        private PfnEndCmdBuf _vkEndCmdBuf;
        private PfnCmdBindPipe _vkCmdBindPipe;
        private PfnCmdBindDescSets _vkCmdBindDescSets;
        private PfnCmdDispatch _vkCmdDispatch;
        private PfnCreateFence _vkCreateFence;
        private PfnDestroyFence _vkDestroyFence;
        private PfnResetFences _vkResetFences;
        private PfnWaitForFences _vkWaitForFences;
        private PfnQueueSubmit _vkQueueSubmit;
        private PfnQueueWaitIdle _vkQueueWaitIdle;

        private PfnDestroyAs _fnDestroyAs;

        private IntPtr _instance;
        private IntPtr _device;
        private IntPtr _queue;
        private ulong _descSetLayout;
        private ulong _pipeLayout;
        private ulong _shaderModule;
        private ulong _pipeline;
        private ulong _descPool;
        private ulong _descSet;
        private ulong _cmdPool;
        private IntPtr _dispatchCmd;
        private ulong _fence;

        private ulong _vertBuf, _vertMem;
        private ulong _blasBuf, _blasMem, _blas;
        private ulong _instBuf, _instMem;
        private ulong _tlasBuf, _tlasMem, _tlas;
        private ulong _outBuf, _outMem;
        private IntPtr _outMappedPtr;
        private int[] _readbackWords;

        public bool IsActive { get; private set; }
        public string StatusDetail { get; private set; }

        public VulkanRtCoreStress(int deviceIndex)
        {
            _deviceIndex = Math.Max(0, deviceIndex);
            StatusDetail = "Not initialized";
        }

        private static T Resolve<T>(IntPtr lib, string name) where T : class
        {
            IntPtr p = GetProcAddress(lib, name);
            return p != IntPtr.Zero ? Marshal.GetDelegateForFunctionPointer(p, typeof(T)) as T : null;
        }

        private T ResolveDev<T>(string name) where T : class
        {
            if (_device == IntPtr.Zero || _vkGetDeviceProcAddr == null) return null;
            IntPtr p = _vkGetDeviceProcAddr(_device, name);
            return p != IntPtr.Zero ? Marshal.GetDelegateForFunctionPointer(p, typeof(T)) as T : null;
        }

        private bool LoadVulkanLibrary(out string reason)
        {
            reason = string.Empty;
            if (_vkLib != IntPtr.Zero) return true;

            string sysDir = Environment.GetFolderPath(Environment.SpecialFolder.System);
            _vkLib = LoadLibraryW(Path.Combine(sysDir, "vulkan-1.dll"));
            if (_vkLib == IntPtr.Zero) _vkLib = LoadLibraryW("vulkan-1.dll");
            if (_vkLib == IntPtr.Zero)
            {
                reason = "vulkan-1.dll not found";
                return false;
            }

            _vkCreateInstance = Resolve<PfnCreateInstance>(_vkLib, "vkCreateInstance");
            _vkDestroyInstance = Resolve<PfnDestroyInstance>(_vkLib, "vkDestroyInstance");
            _vkEnumPhysDevs = Resolve<PfnEnumPhysDevs>(_vkLib, "vkEnumeratePhysicalDevices");
            _vkGetPhysProps = Resolve<PfnGetPhysProps>(_vkLib, "vkGetPhysicalDeviceProperties");
            _vkEnumDevExts = Resolve<PfnEnumDevExts>(_vkLib, "vkEnumerateDeviceExtensionProperties");
            _vkGetPhysFeats2 = Resolve<PfnGetPhysFeats2>(_vkLib, "vkGetPhysicalDeviceFeatures2");
            _vkGetQueueFams = Resolve<PfnGetQueueFams>(_vkLib, "vkGetPhysicalDeviceQueueFamilyProperties");
            _vkGetPhysMemProps = Resolve<PfnGetPhysMemProps>(_vkLib, "vkGetPhysicalDeviceMemoryProperties");
            _vkCreateDevice = Resolve<PfnCreateDevice>(_vkLib, "vkCreateDevice");
            _vkDestroyDevice = Resolve<PfnDestroyDevice>(_vkLib, "vkDestroyDevice");
            _vkGetDeviceQueue = Resolve<PfnGetDeviceQueue>(_vkLib, "vkGetDeviceQueue");
            _vkGetDeviceProcAddr = Resolve<PfnGetDeviceProcAddr>(_vkLib, "vkGetDeviceProcAddr");
            _vkCreateBuffer = Resolve<PfnCreateBuffer>(_vkLib, "vkCreateBuffer");
            _vkDestroyBuffer = Resolve<PfnDestroyBuffer>(_vkLib, "vkDestroyBuffer");
            _vkGetBufMemReqs = Resolve<PfnGetBufMemReqs>(_vkLib, "vkGetBufferMemoryRequirements");
            _vkAllocMem = Resolve<PfnAllocMem>(_vkLib, "vkAllocateMemory");
            _vkFreeMem = Resolve<PfnFreeMem>(_vkLib, "vkFreeMemory");
            _vkBindBufMem = Resolve<PfnBindBufMem>(_vkLib, "vkBindBufferMemory");
            _vkMapMem = Resolve<PfnMapMem>(_vkLib, "vkMapMemory");
            _vkUnmapMem = Resolve<PfnUnmapMem>(_vkLib, "vkUnmapMemory");
            _vkCreateDescSetLayout = Resolve<PfnCreateDescSetLayout>(_vkLib, "vkCreateDescriptorSetLayout");
            _vkDestroyDescSetLayout = Resolve<PfnDestroyDescSetLayout>(_vkLib, "vkDestroyDescriptorSetLayout");
            _vkCreatePipeLayout = Resolve<PfnCreatePipeLayout>(_vkLib, "vkCreatePipelineLayout");
            _vkDestroyPipeLayout = Resolve<PfnDestroyPipeLayout>(_vkLib, "vkDestroyPipelineLayout");
            _vkCreateShaderMod = Resolve<PfnCreateShaderMod>(_vkLib, "vkCreateShaderModule");
            _vkDestroyShaderMod = Resolve<PfnDestroyShaderMod>(_vkLib, "vkDestroyShaderModule");
            _vkCreateComputePipes = Resolve<PfnCreateComputePipes>(_vkLib, "vkCreateComputePipelines");
            _vkDestroyPipe = Resolve<PfnDestroyPipe>(_vkLib, "vkDestroyPipeline");
            _vkCreateDescPool = Resolve<PfnCreateDescPool>(_vkLib, "vkCreateDescriptorPool");
            _vkDestroyDescPool = Resolve<PfnDestroyDescPool>(_vkLib, "vkDestroyDescriptorPool");
            _vkAllocDescSets = Resolve<PfnAllocDescSets>(_vkLib, "vkAllocateDescriptorSets");
            _vkUpdateDescSets = Resolve<PfnUpdateDescSets>(_vkLib, "vkUpdateDescriptorSets");
            _vkCreateCmdPool = Resolve<PfnCreateCmdPool>(_vkLib, "vkCreateCommandPool");
            _vkDestroyCmdPool = Resolve<PfnDestroyCmdPool>(_vkLib, "vkDestroyCommandPool");
            _vkAllocCmdBufs = Resolve<PfnAllocCmdBufs>(_vkLib, "vkAllocateCommandBuffers");
            _vkBeginCmdBuf = Resolve<PfnBeginCmdBuf>(_vkLib, "vkBeginCommandBuffer");
            _vkEndCmdBuf = Resolve<PfnEndCmdBuf>(_vkLib, "vkEndCommandBuffer");
            _vkCmdBindPipe = Resolve<PfnCmdBindPipe>(_vkLib, "vkCmdBindPipeline");
            _vkCmdBindDescSets = Resolve<PfnCmdBindDescSets>(_vkLib, "vkCmdBindDescriptorSets");
            _vkCmdDispatch = Resolve<PfnCmdDispatch>(_vkLib, "vkCmdDispatch");
            _vkCreateFence = Resolve<PfnCreateFence>(_vkLib, "vkCreateFence");
            _vkDestroyFence = Resolve<PfnDestroyFence>(_vkLib, "vkDestroyFence");
            _vkResetFences = Resolve<PfnResetFences>(_vkLib, "vkResetFences");
            _vkWaitForFences = Resolve<PfnWaitForFences>(_vkLib, "vkWaitForFences");
            _vkQueueSubmit = Resolve<PfnQueueSubmit>(_vkLib, "vkQueueSubmit");
            _vkQueueWaitIdle = Resolve<PfnQueueWaitIdle>(_vkLib, "vkQueueWaitIdle");

            if (_vkCreateInstance == null || _vkDestroyInstance == null || _vkEnumPhysDevs == null ||
                _vkGetPhysProps == null || _vkEnumDevExts == null || _vkGetPhysFeats2 == null ||
                _vkCreateDevice == null || _vkDestroyDevice == null || _vkGetDeviceProcAddr == null ||
                _vkCreateComputePipes == null || _vkCreateFence == null || _vkWaitForFences == null)
            {
                reason = "Required Vulkan 1.2 entrypoints missing";
                return false;
            }
            return true;
        }

        private static void EmitWord(List<uint> w, uint op, params uint[] args)
        {
            w.Add(((uint)(args.Length + 1) << 16) | op);
            for (int i = 0; i < args.Length; i++) w.Add(args[i]);
        }

        private static void EmitStr(List<uint> w, uint op, string s)
        {
            byte[] b = Encoding.ASCII.GetBytes(s);
            int n = (b.Length + 4) / 4;
            w.Add(((uint)(1 + n) << 16) | op);
            for (int i = 0; i < n; i++)
            {
                uint v = 0u;
                for (int j = 0; j < 4; j++)
                {
                    int idx = i * 4 + j;
                    if (idx < b.Length) v |= ((uint)b[idx]) << (j * 8);
                }
                w.Add(v);
            }
        }

        /// <summary>
        /// Builds the verified SPIR-V 1.4 SPV_KHR_ray_query compute shader that traces 32 rays/thread
        /// through the 4-layer 3D triangle BVH TLAS using physical hardware RT Cores and folds every
        /// committed hit type + primitive index into a per-thread 32-bit FNV-1a checksum.
        /// </summary>
        internal static uint[] BuildRayQuerySpirv()
        {
            List<uint> w = new List<uint>(256);
            // Magic, SPIR-V 1.4 (0x00010400), Generator=0, Bound=86, Schema=0
            w.Add(0x07230203u); w.Add(0x00010400u); w.Add(0u); w.Add(86u); w.Add(0u);

            // Capabilities: Shader(1), RayQueryKHR(4472)
            EmitWord(w, 17u, 1u);
            EmitWord(w, 17u, 4472u);
            EmitStr(w, 10u, "SPV_KHR_acceleration_structure");
            EmitStr(w, 10u, "SPV_KHR_ray_query");
            // MemoryModel: Logical(0), GLSL450(1)
            EmitWord(w, 14u, 0u, 1u);

            // OpEntryPoint GLCompute(5), %main=1, "main\0" (2 words), %gl_GlobalInvocationID=2, %tlas=3, %outBuf=4 (8 words total)
            w.Add((8u << 16) | 15u);
            w.Add(5u); w.Add(1u); w.Add(0x6E69616Du); w.Add(0u); w.Add(2u); w.Add(3u); w.Add(4u);

            // OpExecutionMode %main LocalSize(17) 64 1 1
            EmitWord(w, 16u, 1u, 17u, WorkgroupSizeX, 1u, 1u);

            // Decorations
            EmitWord(w, 71u, 2u, 11u, 28u);     // %2 BuiltIn GlobalInvocationId
            EmitWord(w, 71u, 3u, 34u, 0u);      // %3 DescriptorSet 0
            EmitWord(w, 71u, 3u, 33u, 0u);      // %3 Binding 0 (TLAS)
            EmitWord(w, 71u, 15u, 6u, 4u);      // %15 RuntimeArray ArrayStride 4
            EmitWord(w, 71u, 16u, 2u);          // %16 Struct Block
            EmitWord(w, 72u, 16u, 0u, 35u, 0u); // %16 member 0 Offset 0
            EmitWord(w, 71u, 4u, 34u, 0u);      // %4 DescriptorSet 0
            EmitWord(w, 71u, 4u, 33u, 1u);      // %4 Binding 1 (outBuf)

            // Types
            EmitWord(w, 19u, 6u);               // %6 = void
            EmitWord(w, 33u, 7u, 6u);           // %7 = func() -> void
            EmitWord(w, 21u, 8u, 32u, 0u);      // %8 = uint32
            EmitWord(w, 23u, 9u, 8u, 3u);       // %9 = vec3<uint32>
            EmitWord(w, 22u, 10u, 32u);         // %10 = float32
            EmitWord(w, 23u, 11u, 10u, 3u);     // %11 = vec3<float32>
            EmitWord(w, 20u, 12u);              // %12 = bool
            EmitWord(w, 5341u, 13u);            // %13 = OpTypeAccelerationStructureKHR
            EmitWord(w, 4472u, 14u);            // %14 = OpTypeRayQueryKHR
            EmitWord(w, 29u, 15u, 8u);          // %15 = RuntimeArray<uint32>
            EmitWord(w, 30u, 16u, 15u);         // %16 = Struct { %15 }
            EmitWord(w, 32u, 17u, 1u, 9u);      // %17 = ptr Input vec3<uint32>
            EmitWord(w, 32u, 18u, 1u, 8u);      // %18 = ptr Input uint32
            EmitWord(w, 32u, 19u, 0u, 13u);     // %19 = ptr UniformConstant AccelStruct
            EmitWord(w, 32u, 20u, 12u, 16u);    // %20 = ptr StorageBuffer Struct
            EmitWord(w, 32u, 21u, 12u, 8u);     // %21 = ptr StorageBuffer uint32
            EmitWord(w, 32u, 22u, 7u, 14u);     // %22 = ptr Function RayQueryKHR
            EmitWord(w, 32u, 23u, 7u, 8u);      // %23 = ptr Function uint32
            EmitWord(w, 21u, 79u, 32u, 1u);     // %79 = int32 (for OpRayQueryGetIntersectionPrimitiveIndexKHR)

            // Constants
            EmitWord(w, 43u, 8u, 24u, 0u);
            EmitWord(w, 43u, 8u, 25u, 1u);
            EmitWord(w, 43u, 8u, 26u, 255u);
            EmitWord(w, 43u, 8u, 27u, RaysPerThread); // 32 rays/thread
            EmitWord(w, 43u, 8u, 28u, 2166136261u);   // FNV-1a offset basis
            EmitWord(w, 43u, 8u, 29u, 16777619u);     // FNV-1a prime
            EmitWord(w, 43u, 10u, 30u, 0x3A83126Fu);  // 0.001f (tMin)
            EmitWord(w, 43u, 10u, 31u, 0x447A0000u);  // 1000.0f (tMax)
            EmitWord(w, 43u, 10u, 32u, 0xBF800000u);  // -1.0f (dir.z)
            EmitWord(w, 43u, 10u, 33u, 0x40000000u);  // 2.0f (origin.z)
            EmitWord(w, 43u, 10u, 34u, 0x3CA3D70Au);  // 0.02f (grid step)
            EmitWord(w, 43u, 8u, 35u, 31u);           // mask 31
            EmitWord(w, 43u, 10u, 36u, 0u);           // 0.0f
            EmitWord(w, 44u, 11u, 37u, 36u, 36u, 32u); // vec3(0.0, 0.0, -1.0)
            EmitWord(w, 43u, 79u, 81u, 0u);           // signed int 0 (struct member index)

            // Global interface variables
            EmitWord(w, 59u, 17u, 2u, 1u);
            EmitWord(w, 59u, 19u, 3u, 0u);
            EmitWord(w, 59u, 20u, 4u, 12u);

            // Function %1 (main)
            EmitWord(w, 54u, 6u, 1u, 0u, 7u);
            EmitWord(w, 248u, 38u);
            EmitWord(w, 59u, 22u, 39u, 7u); // local RayQuery %39
            EmitWord(w, 59u, 23u, 40u, 7u); // local uint %i = 40
            EmitWord(w, 59u, 23u, 41u, 7u); // local uint %hash = 41
            EmitWord(w, 65u, 18u, 42u, 2u, 24u);
            EmitWord(w, 61u, 8u, 43u, 42u); // %gid
            EmitWord(w, 62u, 40u, 24u);     // i = 0
            EmitWord(w, 62u, 41u, 28u);     // hash = FNV_OFFSET
            EmitWord(w, 249u, 44u);

            // Outer structured loop header %44 (OpULessThan = 176)
            EmitWord(w, 248u, 44u);
            EmitWord(w, 61u, 8u, 48u, 40u);
            EmitWord(w, 176u, 12u, 49u, 48u, 27u);
            EmitWord(w, 247u, 45u, 46u, 0u);
            EmitWord(w, 250u, 49u, 50u, 45u);

            // Outer body %50: deterministic ray origin spanning the multi-layer triangle grid
            EmitWord(w, 248u, 50u);
            EmitWord(w, 128u, 8u, 51u, 43u, 48u);
            EmitWord(w, 199u, 8u, 52u, 51u, 35u);
            EmitWord(w, 196u, 8u, 53u, 51u, 25u);
            EmitWord(w, 199u, 8u, 54u, 53u, 35u);
            EmitWord(w, 128u, 8u, 55u, 52u, 25u);
            EmitWord(w, 128u, 8u, 56u, 54u, 25u);
            EmitWord(w, 112u, 10u, 57u, 55u);
            EmitWord(w, 112u, 10u, 58u, 56u);
            EmitWord(w, 133u, 10u, 59u, 57u, 34u);
            EmitWord(w, 133u, 10u, 60u, 58u, 34u);
            EmitWord(w, 80u, 11u, 61u, 59u, 60u, 33u);
            EmitWord(w, 61u, 13u, 62u, 3u);
            EmitWord(w, 4473u, 39u, 62u, 24u, 26u, 61u, 30u, 37u, 31u); // OpRayQueryInitializeKHR
            EmitWord(w, 249u, 63u);

            // Inner structured BVH traversal loop %63
            EmitWord(w, 248u, 63u);
            EmitWord(w, 4477u, 12u, 66u, 39u); // OpRayQueryProceedKHR
            EmitWord(w, 247u, 65u, 64u, 0u);
            EmitWord(w, 250u, 66u, 64u, 65u);
            EmitWord(w, 248u, 64u);
            EmitWord(w, 249u, 63u);

            // Inner merge %65: hash committed intersection type (4479) + triangle primitive index (6023)
            EmitWord(w, 248u, 65u);
            EmitWord(w, 4479u, 8u, 67u, 39u, 25u);
            EmitWord(w, 6023u, 79u, 80u, 39u, 25u);
            EmitWord(w, 124u, 8u, 75u, 80u); // OpBitcast int32 -> uint32
            EmitWord(w, 61u, 8u, 68u, 41u);
            EmitWord(w, 198u, 8u, 69u, 68u, 67u);
            EmitWord(w, 132u, 8u, 71u, 69u, 29u);
            EmitWord(w, 198u, 8u, 76u, 71u, 75u);
            EmitWord(w, 132u, 8u, 77u, 76u, 29u);
            EmitWord(w, 62u, 41u, 77u);
            EmitWord(w, 249u, 46u);

            // Outer continue %46
            EmitWord(w, 248u, 46u);
            EmitWord(w, 61u, 8u, 72u, 40u);
            EmitWord(w, 128u, 8u, 73u, 72u, 25u);
            EmitWord(w, 62u, 40u, 73u);
            EmitWord(w, 249u, 44u);

            // Outer merge %45: store per-thread FNV-1a hash into outBuf.data[gid]
            EmitWord(w, 248u, 45u);
            EmitWord(w, 61u, 8u, 74u, 41u);
            EmitWord(w, 65u, 21u, 78u, 4u, 81u, 43u);
            EmitWord(w, 62u, 78u, 74u);
            EmitWord(w, 253u);
            EmitWord(w, 56u);
            return w.ToArray();
        }

        private static uint FindMemType(VkPhysicalDeviceMemoryProperties mp, uint typeBits, uint reqProps)
        {
            for (uint i = 0u; i < mp.memoryTypeCount; i++)
            {
                if ((typeBits & (1u << (int)i)) != 0u && (mp.memoryTypes[i].propertyFlags & reqProps) == reqProps)
                {
                    return i;
                }
            }
            throw new InvalidOperationException("No matching Vulkan memory type found.");
        }

        private void CreateBuffer(VkPhysicalDeviceMemoryProperties mp, ulong size, uint usage, uint memProps, bool bda, out ulong buf, out ulong mem)
        {
            VkBufferCreateInfo bci = new VkBufferCreateInfo();
            bci.sType = 12;
            bci.size = size;
            bci.usage = usage;
            bci.sharingMode = 0;
            int rc = _vkCreateBuffer(_device, ref bci, IntPtr.Zero, out buf);
            if (rc != VkSuccess) throw new InvalidOperationException("vkCreateBuffer rc=" + rc);

            VkMemoryRequirements req;
            _vkGetBufMemReqs(_device, buf, out req);

            VkMemoryAllocateFlagsInfo fi = new VkMemoryAllocateFlagsInfo();
            fi.sType = 1000060000;
            fi.flags = bda ? 2u : 0u; // VK_MEMORY_ALLOCATE_DEVICE_ADDRESS_BIT
            GCHandle hFi = GCHandle.Alloc(fi, GCHandleType.Pinned);
            try
            {
                VkMemoryAllocateInfo ai = new VkMemoryAllocateInfo();
                ai.sType = 5;
                ai.pNext = bda ? hFi.AddrOfPinnedObject() : IntPtr.Zero;
                ai.allocationSize = req.size;
                ai.memoryTypeIndex = FindMemType(mp, req.memoryTypeBits, memProps);
                rc = _vkAllocMem(_device, ref ai, IntPtr.Zero, out mem);
                if (rc != VkSuccess) throw new InvalidOperationException("vkAllocateMemory rc=" + rc);
                rc = _vkBindBufMem(_device, buf, mem, 0UL);
                if (rc != VkSuccess) throw new InvalidOperationException("vkBindBufferMemory rc=" + rc);
            }
            finally
            {
                hFi.Free();
            }
        }

        private bool DeviceSupportsRtExtensions(IntPtr physDev)
        {
            uint count = 0u;
            if (_vkEnumDevExts(physDev, IntPtr.Zero, ref count, IntPtr.Zero) != VkSuccess || count == 0u)
            {
                return false;
            }
            // sizeof(VkExtensionProperties) = 256 (extensionName) + 4 (specVersion) = 260 bytes
            IntPtr buf = Marshal.AllocHGlobal((int)count * 260);
            try
            {
                if (_vkEnumDevExts(physDev, IntPtr.Zero, ref count, buf) != VkSuccess) return false;
                bool hasDho = false, hasAs = false, hasRq = false;
                for (int i = 0; i < (int)count; i++)
                {
                    string ext = Marshal.PtrToStringAnsi(new IntPtr(buf.ToInt64() + (long)i * 260L));
                    if (string.Equals(ext, "VK_KHR_deferred_host_operations", StringComparison.Ordinal)) hasDho = true;
                    else if (string.Equals(ext, "VK_KHR_acceleration_structure", StringComparison.Ordinal)) hasAs = true;
                    else if (string.Equals(ext, "VK_KHR_ray_query", StringComparison.Ordinal)) hasRq = true;
                }
                if (!hasDho || !hasAs || !hasRq) return false;
            }
            finally
            {
                Marshal.FreeHGlobal(buf);
            }

            // Verify actual hardware feature bits via vkGetPhysicalDeviceFeatures2
            VkFeatRayQuery fRq = new VkFeatRayQuery { sType = 1000348013 };
            GCHandle hRq = GCHandle.Alloc(fRq, GCHandleType.Pinned);
            VkFeatAccelStruct fAs = new VkFeatAccelStruct { sType = 1000150013, pNext = hRq.AddrOfPinnedObject() };
            GCHandle hAs = GCHandle.Alloc(fAs, GCHandleType.Pinned);
            VkFeatBufferDeviceAddress fBda = new VkFeatBufferDeviceAddress { sType = 1000257000, pNext = hAs.AddrOfPinnedObject() };
            GCHandle hBda = GCHandle.Alloc(fBda, GCHandleType.Pinned);
            IntPtr pFeats2 = Marshal.AllocHGlobal(256);
            try
            {
                for (int i = 0; i < 64; i++) Marshal.WriteInt32(pFeats2, i * 4, 0);
                Marshal.WriteInt32(pFeats2, 0, 1000059000); // VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_FEATURES_2
                Marshal.WriteIntPtr(pFeats2, 8, hBda.AddrOfPinnedObject());
                _vkGetPhysFeats2(physDev, pFeats2);

                VkFeatBufferDeviceAddress outBda = (VkFeatBufferDeviceAddress)Marshal.PtrToStructure(hBda.AddrOfPinnedObject(), typeof(VkFeatBufferDeviceAddress));
                VkFeatAccelStruct outAs = (VkFeatAccelStruct)Marshal.PtrToStructure(hAs.AddrOfPinnedObject(), typeof(VkFeatAccelStruct));
                VkFeatRayQuery outRq = (VkFeatRayQuery)Marshal.PtrToStructure(hRq.AddrOfPinnedObject(), typeof(VkFeatRayQuery));
                return outBda.bufferDeviceAddress != 0u && outAs.accelerationStructure != 0u && outRq.rayQuery != 0u;
            }
            finally
            {
                Marshal.FreeHGlobal(pFeats2);
                hBda.Free();
                hAs.Free();
                hRq.Free();
            }
        }

        public bool TryInitialize(out string detail)
        {
            detail = string.Empty;
            lock (_syncLock)
            {
                ReleaseUnsafe();
                try
                {
                    if (!LoadVulkanLibrary(out detail))
                    {
                        StatusDetail = detail;
                        return false;
                    }

                    VkApplicationInfo app = new VkApplicationInfo();
                    app.sType = 0;
                    app.apiVersion = (1u << 22) | (2u << 12); // Vulkan 1.2
                    GCHandle hApp = GCHandle.Alloc(app, GCHandleType.Pinned);
                    int rc;
                    try
                    {
                        VkInstanceCreateInfo ici = new VkInstanceCreateInfo();
                        ici.sType = 1;
                        ici.pApplicationInfo = hApp.AddrOfPinnedObject();
                        rc = _vkCreateInstance(ref ici, IntPtr.Zero, out _instance);
                    }
                    finally
                    {
                        hApp.Free();
                    }
                    if (rc != VkSuccess || _instance == IntPtr.Zero)
                    {
                        detail = "vkCreateInstance rc=" + rc;
                        StatusDetail = detail;
                        ReleaseUnsafe();
                        return false;
                    }

                    uint pCount = 0u;
                    _vkEnumPhysDevs(_instance, ref pCount, null);
                    if (pCount == 0u)
                    {
                        detail = "No Vulkan physical devices detected";
                        StatusDetail = detail;
                        ReleaseUnsafe();
                        return false;
                    }
                    IntPtr[] pDevs = new IntPtr[pCount];
                    _vkEnumPhysDevs(_instance, ref pCount, pDevs);

                    // Select matching NVIDIA GPU (vendorID == 0x10DE) by ordinal so AM5 iGPUs are skipped
                    IntPtr targetPhys = IntPtr.Zero;
                    int nvOrdinal = 0;
                    IntPtr pProps = Marshal.AllocHGlobal(1024);
                    try
                    {
                        for (int i = 0; i < (int)pCount; i++)
                        {
                            _vkGetPhysProps(pDevs[i], pProps);
                            uint vendorId = (uint)Marshal.ReadInt32(pProps, 8);
                            if (vendorId == 0x10DEu)
                            {
                                if (nvOrdinal == _deviceIndex)
                                {
                                    targetPhys = pDevs[i];
                                    break;
                                }
                                nvOrdinal++;
                            }
                        }
                    }
                    finally
                    {
                        Marshal.FreeHGlobal(pProps);
                    }

                    if (targetPhys == IntPtr.Zero || !DeviceSupportsRtExtensions(targetPhys))
                    {
                        detail = "NVIDIA Vulkan RT Core extensions (VK_KHR_ray_query) not supported on target device";
                        StatusDetail = detail;
                        ReleaseUnsafe();
                        return false;
                    }

                    VkPhysicalDeviceMemoryProperties mp;
                    _vkGetPhysMemProps(targetPhys, out mp);

                    uint qfCnt = 0u;
                    _vkGetQueueFams(targetPhys, ref qfCnt, null);
                    VkQueueFamilyProperties[] qfs = new VkQueueFamilyProperties[qfCnt];
                    _vkGetQueueFams(targetPhys, ref qfCnt, qfs);
                    uint qFam = 0u;
                    bool foundQ = false;
                    for (uint i = 0u; i < qfCnt; i++)
                    {
                        if ((qfs[i].queueFlags & 3u) == 3u) { qFam = i; foundQ = true; break; }
                    }
                    if (!foundQ)
                    {
                        for (uint i = 0u; i < qfCnt; i++)
                        {
                            if ((qfs[i].queueFlags & 2u) != 0u) { qFam = i; foundQ = true; break; }
                        }
                    }
                    if (!foundQ)
                    {
                        detail = "No compute-capable Vulkan queue family found";
                        StatusDetail = detail;
                        ReleaseUnsafe();
                        return false;
                    }

                    float prio = 1.0f;
                    GCHandle hPrio = GCHandle.Alloc(prio, GCHandleType.Pinned);
                    VkDeviceQueueCreateInfo qci = new VkDeviceQueueCreateInfo { sType = 2, queueFamilyIndex = qFam, queueCount = 1u, pQueuePriorities = hPrio.AddrOfPinnedObject() };
                    GCHandle hQci = GCHandle.Alloc(qci, GCHandleType.Pinned);
                    VkFeatRayQuery fRq = new VkFeatRayQuery { sType = 1000348013, rayQuery = 1u };
                    GCHandle hRq = GCHandle.Alloc(fRq, GCHandleType.Pinned);
                    VkFeatAccelStruct fAs = new VkFeatAccelStruct { sType = 1000150013, pNext = hRq.AddrOfPinnedObject(), accelerationStructure = 1u };
                    GCHandle hAs = GCHandle.Alloc(fAs, GCHandleType.Pinned);
                    VkFeatBufferDeviceAddress fBda = new VkFeatBufferDeviceAddress { sType = 1000257000, pNext = hAs.AddrOfPinnedObject(), bufferDeviceAddress = 1u };
                    GCHandle hBda = GCHandle.Alloc(fBda, GCHandleType.Pinned);

                    IntPtr[] extPtrs = new IntPtr[]
                    {
                        Marshal.StringToHGlobalAnsi("VK_KHR_deferred_host_operations"),
                        Marshal.StringToHGlobalAnsi("VK_KHR_acceleration_structure"),
                        Marshal.StringToHGlobalAnsi("VK_KHR_ray_query")
                    };
                    GCHandle hExts = GCHandle.Alloc(extPtrs, GCHandleType.Pinned);
                    try
                    {
                        VkDeviceCreateInfo dci = new VkDeviceCreateInfo();
                        dci.sType = 3;
                        dci.pNext = hBda.AddrOfPinnedObject();
                        dci.queueCreateInfoCount = 1u;
                        dci.pQueueCreateInfos = hQci.AddrOfPinnedObject();
                        dci.enabledExtensionCount = (uint)extPtrs.Length;
                        dci.ppEnabledExtensionNames = hExts.AddrOfPinnedObject();
                        rc = _vkCreateDevice(targetPhys, ref dci, IntPtr.Zero, out _device);
                    }
                    finally
                    {
                        hExts.Free();
                        for (int i = 0; i < extPtrs.Length; i++) Marshal.FreeHGlobal(extPtrs[i]);
                        hBda.Free();
                        hAs.Free();
                        hRq.Free();
                        hQci.Free();
                        hPrio.Free();
                    }
                    if (rc != VkSuccess || _device == IntPtr.Zero)
                    {
                        detail = "vkCreateDevice rc=" + rc;
                        StatusDetail = detail;
                        ReleaseUnsafe();
                        return false;
                    }

                    _vkGetDeviceQueue(_device, qFam, 0u, out _queue);

                    PfnGetBufAddr fnBufAddr = ResolveDev<PfnGetBufAddr>("vkGetBufferDeviceAddress");
                    PfnGetAsBuildSizes fnAsSizes = ResolveDev<PfnGetAsBuildSizes>("vkGetAccelerationStructureBuildSizesKHR");
                    PfnCreateAs fnCreateAs = ResolveDev<PfnCreateAs>("vkCreateAccelerationStructureKHR");
                    _fnDestroyAs = ResolveDev<PfnDestroyAs>("vkDestroyAccelerationStructureKHR");
                    PfnGetAsAddr fnAsAddr = ResolveDev<PfnGetAsAddr>("vkGetAccelerationStructureDeviceAddressKHR");
                    PfnCmdBuildAs fnCmdBuildAs = ResolveDev<PfnCmdBuildAs>("vkCmdBuildAccelerationStructuresKHR");

                    if (fnBufAddr == null || fnAsSizes == null || fnCreateAs == null ||
                        _fnDestroyAs == null || fnAsAddr == null || fnCmdBuildAs == null)
                    {
                        detail = "Vulkan RT device extension functions missing";
                        StatusDetail = detail;
                        ReleaseUnsafe();
                        return false;
                    }

                    // Descriptor set layout + pipeline layout + SPIR-V 1.4 RayQuery compute pipeline
                    VkDescriptorSetLayoutBinding[] bindings = new VkDescriptorSetLayoutBinding[]
                    {
                        new VkDescriptorSetLayoutBinding { binding = 0u, descriptorType = 1000150000, descriptorCount = 1u, stageFlags = 0x20u },
                        new VkDescriptorSetLayoutBinding { binding = 1u, descriptorType = 7, descriptorCount = 1u, stageFlags = 0x20u }
                    };
                    GCHandle hBind = GCHandle.Alloc(bindings, GCHandleType.Pinned);
                    try
                    {
                        VkDescriptorSetLayoutCreateInfo dslCi = new VkDescriptorSetLayoutCreateInfo { sType = 32, bindingCount = 2u, pBindings = hBind.AddrOfPinnedObject() };
                        rc = _vkCreateDescSetLayout(_device, ref dslCi, IntPtr.Zero, out _descSetLayout);
                    }
                    finally { hBind.Free(); }
                    if (rc != VkSuccess) throw new InvalidOperationException("vkCreateDescriptorSetLayout rc=" + rc);

                    GCHandle hDsl = GCHandle.Alloc(_descSetLayout, GCHandleType.Pinned);
                    try
                    {
                        VkPipelineLayoutCreateInfo plCi = new VkPipelineLayoutCreateInfo { sType = 30, setLayoutCount = 1u, pSetLayouts = hDsl.AddrOfPinnedObject() };
                        rc = _vkCreatePipeLayout(_device, ref plCi, IntPtr.Zero, out _pipeLayout);
                    }
                    finally { hDsl.Free(); }
                    if (rc != VkSuccess) throw new InvalidOperationException("vkCreatePipelineLayout rc=" + rc);

                    uint[] spv = BuildRayQuerySpirv();
                    GCHandle hSpv = GCHandle.Alloc(spv, GCHandleType.Pinned);
                    try
                    {
                        VkShaderModuleCreateInfo smCi = new VkShaderModuleCreateInfo { sType = 16, codeSize = (UIntPtr)(spv.Length * 4), pCode = hSpv.AddrOfPinnedObject() };
                        rc = _vkCreateShaderMod(_device, ref smCi, IntPtr.Zero, out _shaderModule);
                    }
                    finally { hSpv.Free(); }
                    if (rc != VkSuccess) throw new InvalidOperationException("vkCreateShaderModule rc=" + rc);

                    IntPtr pMain = Marshal.StringToHGlobalAnsi("main");
                    try
                    {
                        VkComputePipelineCreateInfo cpCi = new VkComputePipelineCreateInfo
                        {
                            sType = 29,
                            stage = new VkPipelineShaderStageCreateInfo { sType = 18, stage = 0x20u, module = _shaderModule, pName = pMain },
                            layout = _pipeLayout,
                            basePipelineIndex = -1
                        };
                        rc = _vkCreateComputePipes(_device, 0UL, 1u, ref cpCi, IntPtr.Zero, out _pipeline);
                    }
                    finally { Marshal.FreeHGlobal(pMain); }
                    if (rc != VkSuccess) throw new InvalidOperationException("vkCreateComputePipelines rc=" + rc);

                    // Build 4-layer 32x32x2 = 8,192-triangle 3D mesh for deep BVH RT Core traversal
                    int layers = 4;
                    int gridN = 32;
                    int triCount = layers * gridN * gridN * 2;
                    float[] verts = new float[triCount * 9];
                    int vi = 0;
                    for (int layer = 0; layer < layers; layer++)
                    {
                        float z = -0.25f * layer;
                        float ox = 0.007f * layer;
                        float oy = 0.005f * layer;
                        for (int gy = 0; gy < gridN; gy++)
                        {
                            for (int gx = 0; gx < gridN; gx++)
                            {
                                float x0 = ox + (gx / (float)gridN);
                                float x1 = ox + ((gx + 1) / (float)gridN);
                                float y0 = oy + (gy / (float)gridN);
                                float y1 = oy + ((gy + 1) / (float)gridN);
                                verts[vi++] = x0; verts[vi++] = y0; verts[vi++] = z;
                                verts[vi++] = x1; verts[vi++] = y0; verts[vi++] = z;
                                verts[vi++] = x1; verts[vi++] = y1; verts[vi++] = z;
                                verts[vi++] = x0; verts[vi++] = y0; verts[vi++] = z;
                                verts[vi++] = x1; verts[vi++] = y1; verts[vi++] = z;
                                verts[vi++] = x0; verts[vi++] = y1; verts[vi++] = z;
                            }
                        }
                    }

                    ulong vertBytes = (ulong)(verts.Length * 4);
                    CreateBuffer(mp, vertBytes, 0x20000u | 0x80000u, 0x06u, true, out _vertBuf, out _vertMem);
                    IntPtr pMap;
                    rc = _vkMapMem(_device, _vertMem, 0UL, vertBytes, 0u, out pMap);
                    if (rc != VkSuccess) throw new InvalidOperationException("vkMapMemory(verts) rc=" + rc);
                    Marshal.Copy(verts, 0, pMap, verts.Length);
                    _vkUnmapMem(_device, _vertMem);

                    VkBufferDeviceAddressInfo bai = new VkBufferDeviceAddressInfo { sType = 1000244001, buffer = _vertBuf };
                    ulong vertAddr = fnBufAddr(_device, ref bai);

                    // Command pool & temporary build command buffer
                    VkCommandPoolCreateInfo cmdPoolCi = new VkCommandPoolCreateInfo { sType = 39, flags = 2u, queueFamilyIndex = qFam };
                    rc = _vkCreateCmdPool(_device, ref cmdPoolCi, IntPtr.Zero, out _cmdPool);
                    if (rc != VkSuccess) throw new InvalidOperationException("vkCreateCommandPool rc=" + rc);

                    VkCommandBufferAllocateInfo cbAi = new VkCommandBufferAllocateInfo { sType = 40, commandPool = _cmdPool, level = 0, commandBufferCount = 1u };
                    IntPtr buildCmd;
                    rc = _vkAllocCmdBufs(_device, ref cbAi, out buildCmd);
                    if (rc != VkSuccess) throw new InvalidOperationException("vkAllocateCommandBuffers(build) rc=" + rc);

                    // Build Hardware BLAS
                    VkAsGeometry blasGeom = new VkAsGeometry
                    {
                        sType = 1000150006,
                        geometryType = 0,
                        flags = 1u,
                        geometry = new VkAsGeometryDataUnion
                        {
                            sType = 1000150005,
                            vertexFormat = 100, // VK_FORMAT_R32G32B32_SFLOAT
                            dataAddress = vertAddr,
                            vertexStride = 12UL,
                            maxVertex = (uint)(triCount * 3 - 1),
                            indexType = 1000165000 // VK_INDEX_TYPE_NONE_KHR
                        }
                    };
                    GCHandle hBlasGeom = GCHandle.Alloc(blasGeom, GCHandleType.Pinned);
                    ulong blasScratchBuf = 0UL, blasScratchMem = 0UL;
                    try
                    {
                        VkAsBuildGeometryInfo blasBuild = new VkAsBuildGeometryInfo
                        {
                            sType = 1000150000,
                            type = 1, // BOTTOM_LEVEL
                            flags = 4u, // PREFER_FAST_TRACE
                            mode = 0,
                            geometryCount = 1u,
                            pGeometries = hBlasGeom.AddrOfPinnedObject()
                        };
                        uint maxPrims = (uint)triCount;
                        VkAsBuildSizesInfo blasSizes = new VkAsBuildSizesInfo { sType = 1000150020 };
                        fnAsSizes(_device, 0, ref blasBuild, ref maxPrims, ref blasSizes);

                        CreateBuffer(mp, blasSizes.accelerationStructureSize, 0x100000u | 0x20000u, 0x01u, true, out _blasBuf, out _blasMem);
                        CreateBuffer(mp, blasSizes.buildScratchSize + 512UL, 0x20u | 0x20000u, 0x01u, true, out blasScratchBuf, out blasScratchMem);
                        bai.buffer = blasScratchBuf;
                        blasBuild.scratchData = (fnBufAddr(_device, ref bai) + 255UL) & ~255UL;

                        VkAsCreateInfo blasCi = new VkAsCreateInfo { sType = 1000150017, buffer = _blasBuf, size = blasSizes.accelerationStructureSize, type = 1 };
                        rc = fnCreateAs(_device, ref blasCi, IntPtr.Zero, out _blas);
                        if (rc != VkSuccess) throw new InvalidOperationException("vkCreateAccelerationStructureKHR(BLAS) rc=" + rc);
                        blasBuild.dstAccelerationStructure = _blas;

                        VkCommandBufferBeginInfo biOnce = new VkCommandBufferBeginInfo { sType = 42, flags = 1u };
                        _vkBeginCmdBuf(buildCmd, ref biOnce);
                        VkAsBuildRangeInfo blasRange = new VkAsBuildRangeInfo { primitiveCount = (uint)triCount };
                        GCHandle hBlasRange = GCHandle.Alloc(blasRange, GCHandleType.Pinned);
                        try
                        {
                            IntPtr pRange = hBlasRange.AddrOfPinnedObject();
                            fnCmdBuildAs(buildCmd, 1u, ref blasBuild, ref pRange);
                        }
                        finally { hBlasRange.Free(); }
                        _vkEndCmdBuf(buildCmd);

                        GCHandle hCmd = GCHandle.Alloc(buildCmd, GCHandleType.Pinned);
                        try
                        {
                            VkSubmitInfo si = new VkSubmitInfo { sType = 4, commandBufferCount = 1u, pCommandBuffers = hCmd.AddrOfPinnedObject() };
                            rc = _vkQueueSubmit(_queue, 1u, ref si, 0UL);
                            if (rc == VkSuccess) rc = _vkQueueWaitIdle(_queue);
                        }
                        finally { hCmd.Free(); }
                        if (rc != VkSuccess) throw new InvalidOperationException("BLAS build submit rc=" + rc);
                    }
                    finally
                    {
                        hBlasGeom.Free();
                        if (blasScratchBuf != 0UL) _vkDestroyBuffer(_device, blasScratchBuf, IntPtr.Zero);
                        if (blasScratchMem != 0UL) _vkFreeMem(_device, blasScratchMem, IntPtr.Zero);
                    }

                    // Build Hardware TLAS referencing BLAS
                    VkAsDeviceAddressInfo asAddrInfo = new VkAsDeviceAddressInfo { sType = 1000150002, accelerationStructure = _blas };
                    ulong blasDevAddr = fnAsAddr(_device, ref asAddrInfo);

                    VkAsInstance instData = new VkAsInstance
                    {
                        m00 = 1.0f, m11 = 1.0f, m22 = 1.0f,
                        instanceCustomIndexAndMask = (0xFFu << 24),
                        sbtOffsetAndFlags = (1u << 24), // TRIANGLE_FACING_CULL_DISABLE
                        accelerationStructureReference = blasDevAddr
                    };
                    CreateBuffer(mp, 64UL, 0x20000u | 0x80000u, 0x06u, true, out _instBuf, out _instMem);
                    rc = _vkMapMem(_device, _instMem, 0UL, 64UL, 0u, out pMap);
                    if (rc != VkSuccess) throw new InvalidOperationException("vkMapMemory(inst) rc=" + rc);
                    Marshal.StructureToPtr(instData, pMap, false);
                    _vkUnmapMem(_device, _instMem);

                    bai.buffer = _instBuf;
                    ulong instAddr = fnBufAddr(_device, ref bai);

                    VkAsGeometry tlasGeom = new VkAsGeometry
                    {
                        sType = 1000150006,
                        geometryType = 2, // INSTANCES
                        flags = 1u,
                        geometry = new VkAsGeometryDataUnion { sType = 1000150004, arrayOfPointers = 0u, dataAddress = instAddr }
                    };
                    GCHandle hTlasGeom = GCHandle.Alloc(tlasGeom, GCHandleType.Pinned);
                    ulong tlasScratchBuf = 0UL, tlasScratchMem = 0UL;
                    try
                    {
                        VkAsBuildGeometryInfo tlasBuild = new VkAsBuildGeometryInfo
                        {
                            sType = 1000150000,
                            type = 0, // TOP_LEVEL
                            flags = 4u,
                            mode = 0,
                            geometryCount = 1u,
                            pGeometries = hTlasGeom.AddrOfPinnedObject()
                        };
                        uint oneInst = 1u;
                        VkAsBuildSizesInfo tlasSizes = new VkAsBuildSizesInfo { sType = 1000150020 };
                        fnAsSizes(_device, 0, ref tlasBuild, ref oneInst, ref tlasSizes);

                        CreateBuffer(mp, tlasSizes.accelerationStructureSize, 0x100000u | 0x20000u, 0x01u, true, out _tlasBuf, out _tlasMem);
                        CreateBuffer(mp, tlasSizes.buildScratchSize + 512UL, 0x20u | 0x20000u, 0x01u, true, out tlasScratchBuf, out tlasScratchMem);
                        bai.buffer = tlasScratchBuf;
                        tlasBuild.scratchData = (fnBufAddr(_device, ref bai) + 255UL) & ~255UL;

                        VkAsCreateInfo tlasCi = new VkAsCreateInfo { sType = 1000150017, buffer = _tlasBuf, size = tlasSizes.accelerationStructureSize, type = 0 };
                        rc = fnCreateAs(_device, ref tlasCi, IntPtr.Zero, out _tlas);
                        if (rc != VkSuccess) throw new InvalidOperationException("vkCreateAccelerationStructureKHR(TLAS) rc=" + rc);
                        tlasBuild.dstAccelerationStructure = _tlas;

                        VkCommandBufferBeginInfo biOnce = new VkCommandBufferBeginInfo { sType = 42, flags = 1u };
                        _vkBeginCmdBuf(buildCmd, ref biOnce);
                        VkAsBuildRangeInfo tlasRange = new VkAsBuildRangeInfo { primitiveCount = 1u };
                        GCHandle hTlasRange = GCHandle.Alloc(tlasRange, GCHandleType.Pinned);
                        try
                        {
                            IntPtr pRange = hTlasRange.AddrOfPinnedObject();
                            fnCmdBuildAs(buildCmd, 1u, ref tlasBuild, ref pRange);
                        }
                        finally { hTlasRange.Free(); }
                        _vkEndCmdBuf(buildCmd);

                        GCHandle hCmd = GCHandle.Alloc(buildCmd, GCHandleType.Pinned);
                        try
                        {
                            VkSubmitInfo si = new VkSubmitInfo { sType = 4, commandBufferCount = 1u, pCommandBuffers = hCmd.AddrOfPinnedObject() };
                            rc = _vkQueueSubmit(_queue, 1u, ref si, 0UL);
                            if (rc == VkSuccess) rc = _vkQueueWaitIdle(_queue);
                        }
                        finally { hCmd.Free(); }
                        if (rc != VkSuccess) throw new InvalidOperationException("TLAS build submit rc=" + rc);
                    }
                    finally
                    {
                        hTlasGeom.Free();
                        if (tlasScratchBuf != 0UL) _vkDestroyBuffer(_device, tlasScratchBuf, IntPtr.Zero);
                        if (tlasScratchMem != 0UL) _vkFreeMem(_device, tlasScratchMem, IntPtr.Zero);
                    }

                    // Host-visible coherent output buffer (persistently mapped for fast readback)
                    ulong outBytes = (ulong)TotalThreads * 4UL;
                    CreateBuffer(mp, outBytes, 0x20u, 0x06u, false, out _outBuf, out _outMem);
                    rc = _vkMapMem(_device, _outMem, 0UL, outBytes, 0u, out _outMappedPtr);
                    if (rc != VkSuccess || _outMappedPtr == IntPtr.Zero) throw new InvalidOperationException("vkMapMemory(out) rc=" + rc);
                    _readbackWords = new int[TotalThreads];

                    // Descriptor pool + descriptor set
                    VkDescriptorPoolSize[] poolSizes = new VkDescriptorPoolSize[]
                    {
                        new VkDescriptorPoolSize { type = 1000150000, descriptorCount = 1u },
                        new VkDescriptorPoolSize { type = 7, descriptorCount = 1u }
                    };
                    GCHandle hPs = GCHandle.Alloc(poolSizes, GCHandleType.Pinned);
                    try
                    {
                        VkDescriptorPoolCreateInfo dpCi = new VkDescriptorPoolCreateInfo { sType = 33, maxSets = 1u, poolSizeCount = 2u, pPoolSizes = hPs.AddrOfPinnedObject() };
                        rc = _vkCreateDescPool(_device, ref dpCi, IntPtr.Zero, out _descPool);
                    }
                    finally { hPs.Free(); }
                    if (rc != VkSuccess) throw new InvalidOperationException("vkCreateDescriptorPool rc=" + rc);

                    GCHandle hDsl2 = GCHandle.Alloc(_descSetLayout, GCHandleType.Pinned);
                    try
                    {
                        VkDescriptorSetAllocateInfo dsAi = new VkDescriptorSetAllocateInfo { sType = 34, descriptorPool = _descPool, descriptorSetCount = 1u, pSetLayouts = hDsl2.AddrOfPinnedObject() };
                        rc = _vkAllocDescSets(_device, ref dsAi, out _descSet);
                    }
                    finally { hDsl2.Free(); }
                    if (rc != VkSuccess) throw new InvalidOperationException("vkAllocateDescriptorSets rc=" + rc);

                    GCHandle hTlasHandle = GCHandle.Alloc(_tlas, GCHandleType.Pinned);
                    VkWriteDescriptorSetAs wAs = new VkWriteDescriptorSetAs { sType = 1000150007, accelerationStructureCount = 1u, pAccelerationStructures = hTlasHandle.AddrOfPinnedObject() };
                    GCHandle hWAs = GCHandle.Alloc(wAs, GCHandleType.Pinned);
                    VkDescriptorBufferInfo dbi = new VkDescriptorBufferInfo { buffer = _outBuf, offset = 0UL, range = outBytes };
                    GCHandle hDbi = GCHandle.Alloc(dbi, GCHandleType.Pinned);
                    try
                    {
                        VkWriteDescriptorSet[] writes = new VkWriteDescriptorSet[]
                        {
                            new VkWriteDescriptorSet { sType = 35, pNext = hWAs.AddrOfPinnedObject(), dstSet = _descSet, dstBinding = 0u, descriptorCount = 1u, descriptorType = 1000150000 },
                            new VkWriteDescriptorSet { sType = 35, dstSet = _descSet, dstBinding = 1u, descriptorCount = 1u, descriptorType = 7, pBufferInfo = hDbi.AddrOfPinnedObject() }
                        };
                        _vkUpdateDescSets(_device, 2u, writes, 0u, IntPtr.Zero);
                    }
                    finally
                    {
                        hDbi.Free();
                        hWAs.Free();
                        hTlasHandle.Free();
                    }

                    // Pre-record reusable RT compute dispatch command buffer + fence
                    rc = _vkAllocCmdBufs(_device, ref cbAi, out _dispatchCmd);
                    if (rc != VkSuccess) throw new InvalidOperationException("vkAllocateCommandBuffers(dispatch) rc=" + rc);

                    VkCommandBufferBeginInfo biReuse = new VkCommandBufferBeginInfo { sType = 42, flags = 0u };
                    rc = _vkBeginCmdBuf(_dispatchCmd, ref biReuse);
                    if (rc != VkSuccess) throw new InvalidOperationException("vkBeginCommandBuffer(dispatch) rc=" + rc);
                    _vkCmdBindPipe(_dispatchCmd, 1, _pipeline);
                    _vkCmdBindDescSets(_dispatchCmd, 1, _pipeLayout, 0u, 1u, ref _descSet, 0u, IntPtr.Zero);
                    _vkCmdDispatch(_dispatchCmd, WorkgroupCountX, 1u, 1u);
                    rc = _vkEndCmdBuf(_dispatchCmd);
                    if (rc != VkSuccess) throw new InvalidOperationException("vkEndCommandBuffer(dispatch) rc=" + rc);

                    VkFenceCreateInfo fCi = new VkFenceCreateInfo { sType = 8, flags = 0u };
                    rc = _vkCreateFence(_device, ref fCi, IntPtr.Zero, out _fence);
                    if (rc != VkSuccess) throw new InvalidOperationException("vkCreateFence rc=" + rc);

                    IsActive = true;
                    detail = "Vulkan 1.2 VK_KHR_ray_query active (8,192 triangles, 524K rays/dispatch)";
                    StatusDetail = detail;
                    return true;
                }
                catch (Exception ex)
                {
                    detail = "Vulkan RT init skipped: " + ex.Message;
                    StatusDetail = detail;
                    ReleaseUnsafe();
                    return false;
                }
            }
        }

        public bool RunBatch(out ulong checksum, out double mraysPerSec, out int vkError)
        {
            checksum = 0UL;
            mraysPerSec = 0.0;
            vkError = VkSuccess;

            lock (_syncLock)
            {
                if (!IsActive || _device == IntPtr.Zero || _queue == IntPtr.Zero || _dispatchCmd == IntPtr.Zero || _outMappedPtr == IntPtr.Zero)
                {
                    vkError = VkErrorDeviceLost;
                    return false;
                }

                vkError = _vkResetFences(_device, 1u, ref _fence);
                if (vkError != VkSuccess) return false;

                Stopwatch sw = Stopwatch.StartNew();
                GCHandle hCmd = GCHandle.Alloc(_dispatchCmd, GCHandleType.Pinned);
                try
                {
                    VkSubmitInfo si = new VkSubmitInfo { sType = 4, commandBufferCount = 1u, pCommandBuffers = hCmd.AddrOfPinnedObject() };
                    vkError = _vkQueueSubmit(_queue, 1u, ref si, _fence);
                }
                finally
                {
                    hCmd.Free();
                }
                if (vkError != VkSuccess) return false;

                // 5-second bounded fence wait so a hung RT Core / WDDM TDR returns promptly
                vkError = _vkWaitForFences(_device, 1u, ref _fence, 1u, 5000000000UL);
                sw.Stop();
                if (vkError != VkSuccess)
                {
                    if (vkError == VkTimeout) vkError = VkErrorDeviceLost;
                    return false;
                }

                double sec = Math.Max(0.00005, sw.Elapsed.TotalSeconds);
                mraysPerSec = (double)RaysPerDispatch / (sec * 1e6);

                Marshal.Copy(_outMappedPtr, _readbackWords, 0, _readbackWords.Length);
                ulong h = 0xCBF29CE484222325UL;
                for (int i = 0; i < _readbackWords.Length; i++)
                {
                    h ^= (uint)_readbackWords[i];
                    h *= 0x100000001B3UL;
                }
                checksum = h;
                return true;
            }
        }

        private void ReleaseUnsafe()
        {
            IsActive = false;
            try
            {
                if (_device != IntPtr.Zero)
                {
                    try { if (_queue != IntPtr.Zero && _vkQueueWaitIdle != null) _vkQueueWaitIdle(_queue); } catch { }
                    if (_outMappedPtr != IntPtr.Zero && _outMem != 0UL && _vkUnmapMem != null)
                    {
                        try { _vkUnmapMem(_device, _outMem); } catch { }
                    }
                    _outMappedPtr = IntPtr.Zero;

                    if (_fence != 0UL && _vkDestroyFence != null) { try { _vkDestroyFence(_device, _fence, IntPtr.Zero); } catch { } _fence = 0UL; }
                    if (_cmdPool != 0UL && _vkDestroyCmdPool != null) { try { _vkDestroyCmdPool(_device, _cmdPool, IntPtr.Zero); } catch { } _cmdPool = 0UL; }
                    _dispatchCmd = IntPtr.Zero;
                    if (_descPool != 0UL && _vkDestroyDescPool != null) { try { _vkDestroyDescPool(_device, _descPool, IntPtr.Zero); } catch { } _descPool = 0UL; }
                    _descSet = 0UL;

                    if (_outBuf != 0UL && _vkDestroyBuffer != null) { try { _vkDestroyBuffer(_device, _outBuf, IntPtr.Zero); } catch { } _outBuf = 0UL; }
                    if (_outMem != 0UL && _vkFreeMem != null) { try { _vkFreeMem(_device, _outMem, IntPtr.Zero); } catch { } _outMem = 0UL; }

                    if (_tlas != 0UL && _fnDestroyAs != null) { try { _fnDestroyAs(_device, _tlas, IntPtr.Zero); } catch { } _tlas = 0UL; }
                    if (_blas != 0UL && _fnDestroyAs != null) { try { _fnDestroyAs(_device, _blas, IntPtr.Zero); } catch { } _blas = 0UL; }

                    if (_tlasBuf != 0UL && _vkDestroyBuffer != null) { try { _vkDestroyBuffer(_device, _tlasBuf, IntPtr.Zero); } catch { } _tlasBuf = 0UL; }
                    if (_tlasMem != 0UL && _vkFreeMem != null) { try { _vkFreeMem(_device, _tlasMem, IntPtr.Zero); } catch { } _tlasMem = 0UL; }
                    if (_instBuf != 0UL && _vkDestroyBuffer != null) { try { _vkDestroyBuffer(_device, _instBuf, IntPtr.Zero); } catch { } _instBuf = 0UL; }
                    if (_instMem != 0UL && _vkFreeMem != null) { try { _vkFreeMem(_device, _instMem, IntPtr.Zero); } catch { } _instMem = 0UL; }
                    if (_blasBuf != 0UL && _vkDestroyBuffer != null) { try { _vkDestroyBuffer(_device, _blasBuf, IntPtr.Zero); } catch { } _blasBuf = 0UL; }
                    if (_blasMem != 0UL && _vkFreeMem != null) { try { _vkFreeMem(_device, _blasMem, IntPtr.Zero); } catch { } _blasMem = 0UL; }
                    if (_vertBuf != 0UL && _vkDestroyBuffer != null) { try { _vkDestroyBuffer(_device, _vertBuf, IntPtr.Zero); } catch { } _vertBuf = 0UL; }
                    if (_vertMem != 0UL && _vkFreeMem != null) { try { _vkFreeMem(_device, _vertMem, IntPtr.Zero); } catch { } _vertMem = 0UL; }

                    if (_pipeline != 0UL && _vkDestroyPipe != null) { try { _vkDestroyPipe(_device, _pipeline, IntPtr.Zero); } catch { } _pipeline = 0UL; }
                    if (_shaderModule != 0UL && _vkDestroyShaderMod != null) { try { _vkDestroyShaderMod(_device, _shaderModule, IntPtr.Zero); } catch { } _shaderModule = 0UL; }
                    if (_pipeLayout != 0UL && _vkDestroyPipeLayout != null) { try { _vkDestroyPipeLayout(_device, _pipeLayout, IntPtr.Zero); } catch { } _pipeLayout = 0UL; }
                    if (_descSetLayout != 0UL && _vkDestroyDescSetLayout != null) { try { _vkDestroyDescSetLayout(_device, _descSetLayout, IntPtr.Zero); } catch { } _descSetLayout = 0UL; }

                    if (_vkDestroyDevice != null) { try { _vkDestroyDevice(_device, IntPtr.Zero); } catch { } }
                    _device = IntPtr.Zero;
                    _queue = IntPtr.Zero;
                }

                if (_instance != IntPtr.Zero)
                {
                    if (_vkDestroyInstance != null) { try { _vkDestroyInstance(_instance, IntPtr.Zero); } catch { } }
                    _instance = IntPtr.Zero;
                }
            }
            catch
            {
                _device = IntPtr.Zero;
                _instance = IntPtr.Zero;
            }
        }

        public void Dispose()
        {
            lock (_syncLock)
            {
                ReleaseUnsafe();
            }
        }
    }
}
