using System;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;

namespace Undervolty.App
{
    [StructLayout(LayoutKind.Sequential)]
    public struct NvmlClockOffsetV1
    {
        public uint Version;
        public uint Type;
        public uint Pstate;
        public int ClockOffsetMHz;
        public int MinClockOffsetMHz;
        public int MaxClockOffsetMHz;
    }

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Ansi)]
    public struct NvmlPciInfoV3
    {
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 16)]
        public string BusIdLegacy;
        public uint Domain;
        public uint Bus;
        public uint Device;
        public uint PciDeviceId;
        public uint PciSubSystemId;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 32)]
        public string BusId;
    }

    [StructLayout(LayoutKind.Sequential)]
    public struct NvmlUtilization
    {
        public uint Gpu;
        public uint Memory;
    }

    [StructLayout(LayoutKind.Sequential)]
    public struct NvmlProcessInfoV2
    {
        public uint Pid;
        public ulong UsedGpuMemory;
        public uint GpuInstanceId;
        public uint ComputeInstanceId;
    }

    public static class NvmlNvapiNative
    {
        public const uint ClockOffsetV1Version = 0x01000018u; // (1u << 24) | 24u
        public const uint ClockTypeGraphics = 0u;
        public const uint ClockTypeSm = 1u;
        public const uint ClockTypeMem = 2u;
        public const uint Pstate0 = 0u;
        public const uint TempSensorGpu = 0u;
        public const uint MinIdleLockedClockMhz = 210u;

        public const uint NvapiInitId = 0x0150E828u;
        public const uint NvapiUnloadId = 0xD22BDD7Eu;
        public const uint NvapiEnumPhysicalGpusId = 0xE5AC921Fu;
        public const uint NvapiGetBusId = 0x1BE0B8E5u;
        public const uint NvapiGetCoreVoltageId = 0x465F9BCFu;
        public const int NvapiVoltageStructSize = 76;
        public const uint NvapiVoltageV1Version = 0x0001004Cu; // (1u << 16) | 76u
        public const int NvapiVoltageUvOffset = 40;

        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        private static extern IntPtr LoadLibraryW(string lpLibFileName);

        [DllImport("kernel32.dll", CharSet = CharSet.Ansi, SetLastError = true)]
        private static extern IntPtr GetProcAddress(IntPtr hModule, string procName);

        [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
        private delegate int NvmlNoArgFn();

        [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
        private delegate int NvmlGetDriverVersionFn(StringBuilder version, uint length);

        [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
        private delegate int NvmlDeviceGetCountFn(out uint count);

        [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
        private delegate int NvmlDeviceGetHandleByIndexFn(uint index, out IntPtr device);

        [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
        private delegate int NvmlDeviceGetNameFn(IntPtr device, StringBuilder name, uint length);

        [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
        private delegate int NvmlDeviceGetPciInfoFn(IntPtr device, out NvmlPciInfoV3 pci);

        [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
        private delegate int NvmlDeviceGetUintByTypeFn(IntPtr device, uint type, out uint val);

        [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
        private delegate int NvmlDeviceGetUintFn(IntPtr device, out uint val);

        [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
        private delegate int NvmlDeviceGetUintPairFn(IntPtr device, out uint minVal, out uint maxVal);

        [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
        private delegate int NvmlDeviceGetUtilFn(IntPtr device, out NvmlUtilization util);

        [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
        private delegate int NvmlDeviceGetProcsV2Fn(IntPtr device, ref uint count, [In, Out] NvmlProcessInfoV2[] infos);

        [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
        private delegate int NvmlDeviceClockOffsetsFn(IntPtr device, ref NvmlClockOffsetV1 info);

        [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
        private delegate int NvmlDeviceGetIntFn(IntPtr device, out int val);

        [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
        private delegate int NvmlDeviceSetIntFn(IntPtr device, int val);

        [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
        private delegate int NvmlDeviceSetUintFn(IntPtr device, uint val);

        [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
        private delegate int NvmlDeviceSetLockedClocksFn(IntPtr device, uint minClockMHz, uint maxClockMHz);

        [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
        private delegate int NvmlDeviceResetFn(IntPtr device);

        [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
        private delegate IntPtr NvapiQueryInterfaceFn(uint id);

        [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
        private delegate int NvapiNoArgFn();

        [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
        private delegate int NvapiEnumPhysicalGpusFn([Out] IntPtr[] handles, out uint count);

        [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
        private delegate int NvapiGetBusIdFn(IntPtr hGpu, out uint busId);

        [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
        private delegate int NvapiGetCoreVoltageFn(IntPtr hGpu, byte[] buffer);

        private static readonly object SyncLock = new object();
        private static IntPtr _nvmlHandle = IntPtr.Zero;
        private static IntPtr _nvapiHandle = IntPtr.Zero;
        private static NvapiQueryInterfaceFn _nvapiQuery;
        private static bool _nvapiInitialized;
        private static bool _nvapiLoadAttempted;
        private static bool _cudaAvailableChecked;
        private static bool _cudaAvailable;
        private static bool _d3d11AvailableChecked;
        private static bool _d3d11Available;

        public static int ClockOffsetV1StructSize
        {
            get { return Marshal.SizeOf(typeof(NvmlClockOffsetV1)); }
        }

        private static IntPtr EnsureNvmlLoaded()
        {
            lock (SyncLock)
            {
                if (_nvmlHandle != IntPtr.Zero) return _nvmlHandle;
                string sysDir = Environment.GetFolderPath(Environment.SpecialFolder.System);
                string pfDir = Environment.GetFolderPath(Environment.SpecialFolder.ProgramFiles);
                string[] candidates = new string[]
                {
                    Path.Combine(sysDir, "nvml.dll"),
                    Path.Combine(pfDir, "NVIDIA Corporation", "NVSMI", "nvml.dll"),
                    "nvml.dll"
                };
                for (int i = 0; i < candidates.Length; i++)
                {
                    string c = candidates[i];
                    if (string.IsNullOrEmpty(c)) continue;
                    IntPtr h = LoadLibraryW(c);
                    if (h != IntPtr.Zero)
                    {
                        _nvmlHandle = h;
                        return _nvmlHandle;
                    }
                }
                return IntPtr.Zero;
            }
        }

        private static T ResolveNvml<T>(params string[] names) where T : class
        {
            IntPtr h = EnsureNvmlLoaded();
            if (h == IntPtr.Zero) return null;
            for (int i = 0; i < names.Length; i++)
            {
                IntPtr proc = GetProcAddress(h, names[i]);
                if (proc != IntPtr.Zero)
                {
                    return Marshal.GetDelegateForFunctionPointer(proc, typeof(T)) as T;
                }
            }
            return null;
        }

        private static bool EnsureNvapiInitialized()
        {
            lock (SyncLock)
            {
                if (_nvapiInitialized) return true;
                if (_nvapiLoadAttempted && _nvapiHandle == IntPtr.Zero) return false;
                _nvapiLoadAttempted = true;

                if (_nvapiHandle == IntPtr.Zero)
                {
                    string sysDir = Environment.GetFolderPath(Environment.SpecialFolder.System);
                    string[] candidates = new string[]
                    {
                        Path.Combine(sysDir, "nvapi64.dll"),
                        "nvapi64.dll"
                    };
                    for (int i = 0; i < candidates.Length; i++)
                    {
                        IntPtr h = LoadLibraryW(candidates[i]);
                        if (h != IntPtr.Zero)
                        {
                            _nvapiHandle = h;
                            break;
                        }
                    }
                }
                if (_nvapiHandle == IntPtr.Zero) return false;

                if (_nvapiQuery == null)
                {
                    IntPtr pQi = GetProcAddress(_nvapiHandle, "nvapi_QueryInterface");
                    if (pQi == IntPtr.Zero) return false;
                    _nvapiQuery = Marshal.GetDelegateForFunctionPointer(pQi, typeof(NvapiQueryInterfaceFn)) as NvapiQueryInterfaceFn;
                    if (_nvapiQuery == null) return false;
                }

                IntPtr pInit = _nvapiQuery(NvapiInitId);
                if (pInit == IntPtr.Zero) return false;
                NvapiNoArgFn initFn = Marshal.GetDelegateForFunctionPointer(pInit, typeof(NvapiNoArgFn)) as NvapiNoArgFn;
                if (initFn == null) return false;

                int rc = initFn();
                _nvapiInitialized = (rc == 0);
                return _nvapiInitialized;
            }
        }

        public static bool IsPermissionDeniedError(string error)
        {
            if (string.IsNullOrEmpty(error)) return false;
            return error.IndexOf("rc=4", StringComparison.OrdinalIgnoreCase) >= 0 ||
                error.IndexOf("NO_PERMISSION", StringComparison.OrdinalIgnoreCase) >= 0 ||
                error.IndexOf("Administrator", StringComparison.OrdinalIgnoreCase) >= 0;
        }

        public static bool IsNvmlAvailable()
        {
            return EnsureNvmlLoaded() != IntPtr.Zero;
        }

        public static bool IsNvapiAvailable()
        {
            return EnsureNvapiInitialized();
        }

        public static bool IsCudaAvailable()
        {
            if (!_cudaAvailableChecked)
            {
                string sysDir = Environment.GetFolderPath(Environment.SpecialFolder.System);
                _cudaAvailable = File.Exists(Path.Combine(sysDir, "nvcuda.dll"));
                _cudaAvailableChecked = true;
            }
            return _cudaAvailable;
        }

        public static bool IsD3D11Available()
        {
            if (!_d3d11AvailableChecked)
            {
                string sysDir = Environment.GetFolderPath(Environment.SpecialFolder.System);
                _d3d11Available = File.Exists(Path.Combine(sysDir, "d3d11.dll")) &&
                    File.Exists(Path.Combine(sysDir, "d3dcompiler_47.dll"));
                _d3d11AvailableChecked = true;
            }
            return _d3d11Available;
        }

        public static bool TryReadNvapiCoreVoltageUv(uint? matchPciBusNumber, int fallbackIndex, out int voltageUv)
        {
            voltageUv = 0;
            try
            {
                if (!EnsureNvapiInitialized() || _nvapiQuery == null) return false;

                IntPtr pEnum = _nvapiQuery(NvapiEnumPhysicalGpusId);
                IntPtr pVolt = _nvapiQuery(NvapiGetCoreVoltageId);
                if (pEnum == IntPtr.Zero || pVolt == IntPtr.Zero) return false;

                NvapiEnumPhysicalGpusFn enumFn = Marshal.GetDelegateForFunctionPointer(pEnum, typeof(NvapiEnumPhysicalGpusFn)) as NvapiEnumPhysicalGpusFn;
                NvapiGetCoreVoltageFn voltFn = Marshal.GetDelegateForFunctionPointer(pVolt, typeof(NvapiGetCoreVoltageFn)) as NvapiGetCoreVoltageFn;
                if (enumFn == null || voltFn == null) return false;

                IntPtr[] handles = new IntPtr[64];
                uint count = 0;
                if (enumFn(handles, out count) != 0 || count == 0) return false;

                IntPtr target = IntPtr.Zero;
                if (matchPciBusNumber.HasValue)
                {
                    IntPtr pBus = _nvapiQuery(NvapiGetBusId);
                    NvapiGetBusIdFn busFn = pBus != IntPtr.Zero
                        ? Marshal.GetDelegateForFunctionPointer(pBus, typeof(NvapiGetBusIdFn)) as NvapiGetBusIdFn
                        : null;
                    if (busFn != null)
                    {
                        for (uint i = 0; i < count && i < 64; i++)
                        {
                            uint busId;
                            if (busFn(handles[i], out busId) == 0 && busId == matchPciBusNumber.Value)
                            {
                                target = handles[i];
                                break;
                            }
                        }
                    }
                }
                if (target == IntPtr.Zero)
                {
                    int idx = Math.Max(0, Math.Min((int)count - 1, fallbackIndex));
                    target = handles[idx];
                }
                if (target == IntPtr.Zero) return false;

                byte[] buf = new byte[NvapiVoltageStructSize];
                byte[] verBytes = BitConverter.GetBytes(NvapiVoltageV1Version);
                Buffer.BlockCopy(verBytes, 0, buf, 0, 4);
                int rc = voltFn(target, buf);
                if (rc != 0) return false;

                uint rawUv = BitConverter.ToUInt32(buf, NvapiVoltageUvOffset);
                if (rawUv == 0 || rawUv > 2500000u) return false;
                voltageUv = (int)rawUv;
                return true;
            }
            catch
            {
                return false;
            }
        }

        public static int NvmlInit()
        {
            NvmlNoArgFn fn = ResolveNvml<NvmlNoArgFn>("nvmlInit_v2", "nvmlInit");
            return fn != null ? fn() : -1;
        }

        public static int NvmlShutdown()
        {
            NvmlNoArgFn fn = ResolveNvml<NvmlNoArgFn>("nvmlShutdown");
            return fn != null ? fn() : -1;
        }

        public static int GetDriverVersion(out string version)
        {
            version = string.Empty;
            NvmlGetDriverVersionFn fn = ResolveNvml<NvmlGetDriverVersionFn>("nvmlSystemGetDriverVersion");
            if (fn == null) return -1;
            StringBuilder sb = new StringBuilder(80);
            int rc = fn(sb, (uint)sb.Capacity);
            if (rc == 0) version = sb.ToString().Trim();
            return rc;
        }

        public static int GetDeviceCount(out uint count)
        {
            count = 0;
            NvmlDeviceGetCountFn fn = ResolveNvml<NvmlDeviceGetCountFn>("nvmlDeviceGetCount_v2", "nvmlDeviceGetCount");
            return fn != null ? fn(out count) : -1;
        }

        public static int GetHandleByIndex(uint index, out IntPtr device)
        {
            device = IntPtr.Zero;
            NvmlDeviceGetHandleByIndexFn fn = ResolveNvml<NvmlDeviceGetHandleByIndexFn>("nvmlDeviceGetHandleByIndex_v2", "nvmlDeviceGetHandleByIndex");
            return fn != null ? fn(index, out device) : -1;
        }

        public static int GetName(IntPtr device, out string name)
        {
            name = string.Empty;
            NvmlDeviceGetNameFn fn = ResolveNvml<NvmlDeviceGetNameFn>("nvmlDeviceGetName");
            if (fn == null) return -1;
            StringBuilder sb = new StringBuilder(128);
            int rc = fn(device, sb, (uint)sb.Capacity);
            if (rc == 0) name = sb.ToString().Trim();
            return rc;
        }

        public static int GetPciInfo(IntPtr device, out NvmlPciInfoV3 pci)
        {
            pci = new NvmlPciInfoV3();
            NvmlDeviceGetPciInfoFn fn = ResolveNvml<NvmlDeviceGetPciInfoFn>("nvmlDeviceGetPciInfo_v3", "nvmlDeviceGetPciInfo_v2", "nvmlDeviceGetPciInfo");
            return fn != null ? fn(device, out pci) : -1;
        }

        public static int GetClockInfo(IntPtr device, uint clockType, out uint mhz)
        {
            mhz = 0;
            NvmlDeviceGetUintByTypeFn fn = ResolveNvml<NvmlDeviceGetUintByTypeFn>("nvmlDeviceGetClockInfo");
            return fn != null ? fn(device, clockType, out mhz) : -1;
        }

        public static int GetMaxClockInfo(IntPtr device, uint clockType, out uint mhz)
        {
            mhz = 0;
            NvmlDeviceGetUintByTypeFn fn = ResolveNvml<NvmlDeviceGetUintByTypeFn>("nvmlDeviceGetMaxClockInfo");
            return fn != null ? fn(device, clockType, out mhz) : -1;
        }

        public static int GetTemperature(IntPtr device, uint sensorType, out uint tempC)
        {
            tempC = 0;
            NvmlDeviceGetUintByTypeFn fn = ResolveNvml<NvmlDeviceGetUintByTypeFn>("nvmlDeviceGetTemperature");
            return fn != null ? fn(device, sensorType, out tempC) : -1;
        }

        public static int GetPowerUsageMw(IntPtr device, out uint mw)
        {
            mw = 0;
            NvmlDeviceGetUintFn fn = ResolveNvml<NvmlDeviceGetUintFn>("nvmlDeviceGetPowerUsage");
            return fn != null ? fn(device, out mw) : -1;
        }

        public static int GetPowerLimitMw(IntPtr device, out uint mw)
        {
            mw = 0;
            NvmlDeviceGetUintFn fn = ResolveNvml<NvmlDeviceGetUintFn>("nvmlDeviceGetPowerManagementLimit");
            return fn != null ? fn(device, out mw) : -1;
        }

        public static int GetPowerDefaultLimitMw(IntPtr device, out uint mw)
        {
            mw = 0;
            NvmlDeviceGetUintFn fn = ResolveNvml<NvmlDeviceGetUintFn>("nvmlDeviceGetPowerManagementDefaultLimit");
            return fn != null ? fn(device, out mw) : -1;
        }

        public static int GetPowerLimitConstraintsMw(IntPtr device, out uint minMw, out uint maxMw)
        {
            minMw = 0;
            maxMw = 0;
            NvmlDeviceGetUintPairFn fn = ResolveNvml<NvmlDeviceGetUintPairFn>("nvmlDeviceGetPowerManagementLimitConstraints");
            return fn != null ? fn(device, out minMw, out maxMw) : -1;
        }

        public static int GetPerformanceState(IntPtr device, out uint pstate)
        {
            pstate = 0;
            NvmlDeviceGetUintFn fn = ResolveNvml<NvmlDeviceGetUintFn>("nvmlDeviceGetPerformanceState");
            return fn != null ? fn(device, out pstate) : -1;
        }

        public static int GetUtilizationRates(IntPtr device, out NvmlUtilization util)
        {
            util = new NvmlUtilization();
            NvmlDeviceGetUtilFn fn = ResolveNvml<NvmlDeviceGetUtilFn>("nvmlDeviceGetUtilizationRates");
            return fn != null ? fn(device, out util) : -1;
        }

        public static int GetGraphicsRunningProcessesV2(IntPtr device, ref uint count, NvmlProcessInfoV2[] infos)
        {
            NvmlDeviceGetProcsV2Fn fn = ResolveNvml<NvmlDeviceGetProcsV2Fn>(
                "nvmlDeviceGetGraphicsRunningProcesses_v2",
                "nvmlDeviceGetGraphicsRunningProcesses_v3");
            return fn != null ? fn(device, ref count, infos) : -1;
        }

        public static int GetComputeRunningProcessesV2(IntPtr device, ref uint count, NvmlProcessInfoV2[] infos)
        {
            NvmlDeviceGetProcsV2Fn fn = ResolveNvml<NvmlDeviceGetProcsV2Fn>(
                "nvmlDeviceGetComputeRunningProcesses_v2",
                "nvmlDeviceGetComputeRunningProcesses_v3");
            return fn != null ? fn(device, ref count, infos) : -1;
        }

        public static int GetFanSpeed(IntPtr device, out uint fanPct)
        {
            fanPct = 0;
            NvmlDeviceGetUintFn fn = ResolveNvml<NvmlDeviceGetUintFn>("nvmlDeviceGetFanSpeed");
            return fn != null ? fn(device, out fanPct) : -1;
        }

        public static int GetClockOffsets(IntPtr device, uint clockType, uint pstate, out NvmlClockOffsetV1 info)
        {
            info = new NvmlClockOffsetV1();
            info.Version = ClockOffsetV1Version;
            info.Type = clockType;
            info.Pstate = pstate;
            NvmlDeviceClockOffsetsFn fn = ResolveNvml<NvmlDeviceClockOffsetsFn>("nvmlDeviceGetClockOffsets");
            if (fn == null) return 3;
            return fn(device, ref info);
        }

        public static int SetClockOffsets(IntPtr device, uint clockType, uint pstate, int offsetMhz)
        {
            NvmlDeviceClockOffsetsFn fn = ResolveNvml<NvmlDeviceClockOffsetsFn>("nvmlDeviceSetClockOffsets");
            if (fn == null) return 3;
            NvmlClockOffsetV1 info = new NvmlClockOffsetV1();
            info.Version = ClockOffsetV1Version;
            info.Type = clockType;
            info.Pstate = pstate;
            info.ClockOffsetMHz = offsetMhz;
            return fn(device, ref info);
        }

        public static int GetLegacyGpcVfOffset(IntPtr device, out int offsetMhz)
        {
            offsetMhz = 0;
            NvmlDeviceGetIntFn fn = ResolveNvml<NvmlDeviceGetIntFn>("nvmlDeviceGetGpcClkVfOffset");
            return fn != null ? fn(device, out offsetMhz) : 3;
        }

        public static int SetLegacyGpcVfOffset(IntPtr device, int offsetMhz)
        {
            NvmlDeviceSetIntFn fn = ResolveNvml<NvmlDeviceSetIntFn>("nvmlDeviceSetGpcClkVfOffset");
            return fn != null ? fn(device, offsetMhz) : 3;
        }

        public static int GetLegacyMemVfOffset(IntPtr device, out int offsetMhz)
        {
            offsetMhz = 0;
            NvmlDeviceGetIntFn fn = ResolveNvml<NvmlDeviceGetIntFn>("nvmlDeviceGetMemClkVfOffset");
            return fn != null ? fn(device, out offsetMhz) : 3;
        }

        public static int SetLegacyMemVfOffset(IntPtr device, int offsetMhz)
        {
            NvmlDeviceSetIntFn fn = ResolveNvml<NvmlDeviceSetIntFn>("nvmlDeviceSetMemClkVfOffset");
            return fn != null ? fn(device, offsetMhz) : 3;
        }

        public static int SetGpuLockedClocks(IntPtr device, uint minClockMhz, uint maxClockMhz)
        {
            NvmlDeviceSetLockedClocksFn fn = ResolveNvml<NvmlDeviceSetLockedClocksFn>("nvmlDeviceSetGpuLockedClocks");
            return fn != null ? fn(device, minClockMhz, maxClockMhz) : 3;
        }

        public static int ResetGpuLockedClocks(IntPtr device)
        {
            NvmlDeviceResetFn fn = ResolveNvml<NvmlDeviceResetFn>("nvmlDeviceResetGpuLockedClocks");
            return fn != null ? fn(device) : 3;
        }

        public static int SetPowerManagementLimitMw(IntPtr device, uint limitMw)
        {
            NvmlDeviceSetUintFn fn = ResolveNvml<NvmlDeviceSetUintFn>("nvmlDeviceSetPowerManagementLimit");
            return fn != null ? fn(device, limitMw) : 3;
        }

        public static string NormalizePciVendorDevice(uint pciDeviceId)
        {
            uint ven = pciDeviceId & 0xFFFFu;
            uint dev = (pciDeviceId >> 16) & 0xFFFFu;
            return string.Format(CultureInfo.InvariantCulture, "{0:X4}:{1:X4}", ven, dev);
        }

        public static string NormalizePciIdString(string raw)
        {
            if (string.IsNullOrEmpty(raw)) return string.Empty;
            string s = raw.Trim().ToUpperInvariant();
            if (s.StartsWith("0X", StringComparison.Ordinal) && s.Length == 10)
            {
                uint parsed;
                if (uint.TryParse(s.Substring(2), NumberStyles.HexNumber, CultureInfo.InvariantCulture, out parsed))
                {
                    return NormalizePciVendorDevice(parsed);
                }
            }
            return s;
        }

        public static bool CheckDisplayEvent4101Since(DateTime sinceUtc, out string detail)
        {
            detail = string.Empty;
            try
            {
                DateTime sinceLocal = sinceUtc.ToLocalTime();
                using (EventLog log = new EventLog("System"))
                {
                    int total = log.Entries.Count;
                    int scanned = 0;
                    for (int i = total - 1; i >= 0 && scanned < 250; i--, scanned++)
                    {
                        EventLogEntry entry = log.Entries[i];
                        if (entry.TimeGenerated < sinceLocal.AddSeconds(-1))
                        {
                            break;
                        }
                        long eid = entry.InstanceId & 0xFFFFL;
                        if (eid == 4101L)
                        {
                            string src = entry.Source ?? string.Empty;
                            if (string.Equals(src, "Display", StringComparison.OrdinalIgnoreCase) ||
                                src.IndexOf("nvlddmkm", StringComparison.OrdinalIgnoreCase) >= 0)
                            {
                                detail = string.Format(
                                    CultureInfo.InvariantCulture,
                                    "Windows Display TDR Event 4101 ({0}) at {1:HH:mm:ss}",
                                    src,
                                    entry.TimeGenerated);
                                return true;
                            }
                        }
                    }
                }
            }
            catch
            {
            }
            return false;
        }
    }

    public interface IGpuHardwareBackend
    {
        bool IsSimulated { get; }
        GpuCapabilities ProbeCapabilities();
        bool ApplySettings(GpuTuningSettings settings, out string error);
        bool ResetToStock(out string error);
        bool WaitForDriverRecovery(int maxWaitMs, out string detail);
        bool HasDisplayEvent4101Since(DateTime sinceUtc, out string detail);
    }

    public sealed class LiveNvidiaGpuBackend : IGpuHardwareBackend
    {
        private readonly int _deviceIndex;

        public LiveNvidiaGpuBackend(int deviceIndex)
        {
            _deviceIndex = Math.Max(0, deviceIndex);
        }

        public bool IsSimulated
        {
            get { return false; }
        }

        public GpuCapabilities ProbeCapabilities()
        {
            GpuCapabilities res = new GpuCapabilities();
            res.DeviceIndex = _deviceIndex;
            res.NvmlAvailable = NvmlNvapiNative.IsNvmlAvailable();
            res.NvapiAvailable = NvmlNvapiNative.IsNvapiAvailable();
            res.CudaAvailable = NvmlNvapiNative.IsCudaAvailable();
            res.D3D11Available = NvmlNvapiNative.IsD3D11Available();
            res.NvmlClockOffsetV1Size = NvmlNvapiNative.ClockOffsetV1StructSize;
            res.NvmlClockOffsetV1Version = string.Format(CultureInfo.InvariantCulture, "0x{0:X8}", NvmlNvapiNative.ClockOffsetV1Version);

            if (!res.NvmlAvailable)
            {
                res.Error = "nvml.dll not found on host.";
                return res;
            }

            bool inited = false;
            try
            {
                int initRc = NvmlNvapiNative.NvmlInit();
                res.Rc = initRc;
                if (initRc != 0)
                {
                    res.Error = string.Format(CultureInfo.InvariantCulture, "nvmlInit_v2 failed (rc={0}).", initRc);
                    return res;
                }
                inited = true;

                string drv;
                if (NvmlNvapiNative.GetDriverVersion(out drv) == 0) res.DriverVersion = drv;

                uint count;
                int cntRc = NvmlNvapiNative.GetDeviceCount(out count);
                if (cntRc != 0 || count == 0 || _deviceIndex >= (int)count)
                {
                    res.Rc = cntRc != 0 ? cntRc : 6;
                    res.Error = string.Format(CultureInfo.InvariantCulture, "No NVML GPU found at index {0} (count={1}).", _deviceIndex, count);
                    return res;
                }

                IntPtr dev;
                int hRc = NvmlNvapiNative.GetHandleByIndex((uint)_deviceIndex, out dev);
                if (hRc != 0 || dev == IntPtr.Zero)
                {
                    res.Rc = hRc;
                    res.Error = string.Format(CultureInfo.InvariantCulture, "nvmlDeviceGetHandleByIndex_v2 failed (rc={0}).", hRc);
                    return res;
                }

                res.Detected = true;
                res.GpuVendor = "NVIDIA";

                string name;
                if (NvmlNvapiNative.GetName(dev, out name) == 0) res.GpuName = name;

                NvmlPciInfoV3 pci;
                uint? busNum = null;
                if (NvmlNvapiNative.GetPciInfo(dev, out pci) == 0)
                {
                    res.PciDeviceId = string.Format(CultureInfo.InvariantCulture, "0x{0:X8}", pci.PciDeviceId);
                    res.PciVendorDevice = NvmlNvapiNative.NormalizePciVendorDevice(pci.PciDeviceId);
                    res.PciBusId = !string.IsNullOrEmpty(pci.BusId) ? pci.BusId.Trim() : (pci.BusIdLegacy ?? string.Empty).Trim();
                    res.PciBusNumber = pci.Bus;
                    busNum = pci.Bus;
                }

                uint uval;
                if (NvmlNvapiNative.GetClockInfo(dev, NvmlNvapiNative.ClockTypeGraphics, out uval) == 0) res.CurrentCoreClockMhz = (int)uval;
                if (NvmlNvapiNative.GetMaxClockInfo(dev, NvmlNvapiNative.ClockTypeGraphics, out uval) == 0) res.MaxCoreClockMhz = (int)uval;
                if (NvmlNvapiNative.GetClockInfo(dev, NvmlNvapiNative.ClockTypeMem, out uval) == 0) res.CurrentMemClockMhz = (int)uval;
                if (NvmlNvapiNative.GetMaxClockInfo(dev, NvmlNvapiNative.ClockTypeMem, out uval) == 0) res.MaxMemClockMhz = (int)uval;
                if (NvmlNvapiNative.GetTemperature(dev, NvmlNvapiNative.TempSensorGpu, out uval) == 0) res.TemperatureC = (int)uval;
                if (NvmlNvapiNative.GetPowerUsageMw(dev, out uval) == 0) res.PowerDrawWatts = Math.Round(uval / 1000.0, 2);
                if (NvmlNvapiNative.GetPowerLimitMw(dev, out uval) == 0) res.PowerLimitWatts = Math.Round(uval / 1000.0, 1);
                if (NvmlNvapiNative.GetPowerDefaultLimitMw(dev, out uval) == 0) res.PowerLimitDefaultW = Math.Round(uval / 1000.0, 1);

                uint minMw, maxMw;
                if (NvmlNvapiNative.GetPowerLimitConstraintsMw(dev, out minMw, out maxMw) == 0)
                {
                    res.PowerLimitMinW = Math.Round(minMw / 1000.0, 1);
                    res.PowerLimitMaxW = Math.Round(maxMw / 1000.0, 1);
                }

                if (NvmlNvapiNative.GetPerformanceState(dev, out uval) == 0) res.PerformanceState = (int)uval;
                if (NvmlNvapiNative.GetFanSpeed(dev, out uval) == 0) res.FanSpeedPct = (int)uval;

                NvmlUtilization util;
                if (NvmlNvapiNative.GetUtilizationRates(dev, out util) == 0)
                {
                    res.GpuUtilizationPct = (int)util.Gpu;
                    res.MemUtilizationPct = (int)util.Memory;
                }

                int uv;
                if (NvmlNvapiNative.TryReadNvapiCoreVoltageUv(busNum, _deviceIndex, out uv))
                {
                    res.NvapiVoltageSupported = true;
                    res.CoreVoltageUv = uv;
                    res.CoreVoltageMv = Math.Round(uv / 1000.0, 1);
                }

                NvmlClockOffsetV1 coreOff;
                int v1CoreRc = NvmlNvapiNative.GetClockOffsets(dev, NvmlNvapiNative.ClockTypeGraphics, NvmlNvapiNative.Pstate0, out coreOff);
                NvmlClockOffsetV1 memOff;
                int v1MemRc = NvmlNvapiNative.GetClockOffsets(dev, NvmlNvapiNative.ClockTypeMem, NvmlNvapiNative.Pstate0, out memOff);

                if (v1CoreRc == 0)
                {
                    res.NvmlClockOffsetV1Supported = true;
                    res.VfUndervoltSupported = true;
                    res.Method = "nvml_clock_offset_v1_locked_cap";
                    res.CoreClockOffsetMhz = coreOff.ClockOffsetMHz;
                    res.CoreOffsetMinMhz = coreOff.MinClockOffsetMHz;
                    res.CoreOffsetMaxMhz = coreOff.MaxClockOffsetMHz;
                }
                if (v1MemRc == 0)
                {
                    res.MemClockOffsetMhz = memOff.ClockOffsetMHz;
                    res.MemOffsetMinMhz = memOff.MinClockOffsetMHz;
                    res.MemOffsetMaxMhz = memOff.MaxClockOffsetMHz;
                }

                int legCore;
                if (NvmlNvapiNative.GetLegacyGpcVfOffset(dev, out legCore) == 0)
                {
                    res.LegacyVfOffsetSupported = true;
                    if (!res.NvmlClockOffsetV1Supported)
                    {
                        res.VfUndervoltSupported = true;
                        res.Method = "nvml_legacy_vf_offset_locked_cap";
                        res.CoreClockOffsetMhz = legCore;
                        res.CoreOffsetMinMhz = -500;
                        res.CoreOffsetMaxMhz = 500;
                        int legMem;
                        if (NvmlNvapiNative.GetLegacyMemVfOffset(dev, out legMem) == 0)
                        {
                            res.MemClockOffsetMhz = legMem;
                        }
                    }
                }

                res.Ok = true;
                res.Rc = 0;
                return res;
            }
            catch (Exception ex)
            {
                res.Error = ex.Message;
                return res;
            }
            finally
            {
                if (inited)
                {
                    try { NvmlNvapiNative.NvmlShutdown(); } catch { }
                }
            }
        }

        public bool ApplySettings(GpuTuningSettings settings, out string error)
        {
            error = string.Empty;
            if (settings == null)
            {
                error = "GPU settings object is null.";
                return false;
            }

            GpuCapabilities caps = ProbeCapabilities();
            if (!caps.Detected || !caps.VfUndervoltSupported)
            {
                error = string.IsNullOrEmpty(caps.Error)
                    ? "NVML V/F undervolting is unsupported on this GPU."
                    : caps.Error;
                return false;
            }

            int coreMin = caps.CoreOffsetMinMhz.HasValue ? caps.CoreOffsetMinMhz.Value : -1000;
            int coreMax = caps.CoreOffsetMaxMhz.HasValue ? caps.CoreOffsetMaxMhz.Value : 1000;
            int memMin = caps.MemOffsetMinMhz.HasValue ? caps.MemOffsetMinMhz.Value : -2000;
            int memMax = caps.MemOffsetMaxMhz.HasValue ? caps.MemOffsetMaxMhz.Value : 6000;

            int coreOff = Math.Max(coreMin, Math.Min(coreMax, settings.CoreClockOffsetMhz));
            int memOff = Math.Max(memMin, Math.Min(memMax, settings.MemClockOffsetMhz));

            bool inited = false;
            bool mutated = false;
            try
            {
                int rc = NvmlNvapiNative.NvmlInit();
                if (rc != 0)
                {
                    error = "nvmlInit_v2 failed (rc=" + rc.ToString(CultureInfo.InvariantCulture) + ").";
                    return false;
                }
                inited = true;

                IntPtr dev;
                rc = NvmlNvapiNative.GetHandleByIndex((uint)_deviceIndex, out dev);
                if (rc != 0 || dev == IntPtr.Zero)
                {
                    error = "nvmlDeviceGetHandleByIndex_v2 failed (rc=" + rc.ToString(CultureInfo.InvariantCulture) + ").";
                    return false;
                }

                bool hasCap = settings.MaxLockedClockMhz.HasValue && settings.MaxLockedClockMhz.Value > 0;

                // Safety ordering:
                //   - When CAPPING (MaxLockedClockMhz > 0): apply ceiling cap FIRST (keeping P8 idle at 210 MHz)
                //     BEFORE shifting the V/F curve up, so peak boost never overshoots target voltage.
                //   - When UNCAPPING (MaxLockedClockMhz == null): apply new Core/Mem offsets FIRST so any
                //     prior high V/F offset is cleared/adjusted BEFORE unlocking the boost ceiling.
                if (hasCap)
                {
                    uint capMhz = (uint)Math.Max(300, settings.MaxLockedClockMhz.Value);
                    rc = NvmlNvapiNative.SetGpuLockedClocks(dev, NvmlNvapiNative.MinIdleLockedClockMhz, capMhz);
                    if (rc != 0)
                    {
                        error = string.Format(CultureInfo.InvariantCulture, "nvmlDeviceSetGpuLockedClocks(210, {0}) failed (rc={1}).", capMhz, rc);
                        return false;
                    }
                    mutated = true;
                }

                if (caps.NvmlClockOffsetV1Supported)
                {
                    rc = NvmlNvapiNative.SetClockOffsets(dev, NvmlNvapiNative.ClockTypeGraphics, NvmlNvapiNative.Pstate0, coreOff);
                    if (rc != 0)
                    {
                        error = string.Format(CultureInfo.InvariantCulture, "nvmlDeviceSetClockOffsets(Core, {0}) failed (rc={1}).", coreOff, rc);
                        if (mutated) RollbackDeviceInSession(dev, caps);
                        return false;
                    }
                    mutated = true;
                    rc = NvmlNvapiNative.SetClockOffsets(dev, NvmlNvapiNative.ClockTypeMem, NvmlNvapiNative.Pstate0, memOff);
                    if (rc != 0 && rc != 3)
                    {
                        error = string.Format(CultureInfo.InvariantCulture, "nvmlDeviceSetClockOffsets(Mem, {0}) failed (rc={1}).", memOff, rc);
                        RollbackDeviceInSession(dev, caps);
                        return false;
                    }
                }
                else
                {
                    rc = NvmlNvapiNative.SetLegacyGpcVfOffset(dev, coreOff);
                    if (rc != 0)
                    {
                        error = string.Format(CultureInfo.InvariantCulture, "nvmlDeviceSetGpcClkVfOffset({0}) failed (rc={1}).", coreOff, rc);
                        if (mutated) RollbackDeviceInSession(dev, caps);
                        return false;
                    }
                    mutated = true;
                    rc = NvmlNvapiNative.SetLegacyMemVfOffset(dev, memOff);
                    if (rc != 0 && rc != 3)
                    {
                        error = string.Format(CultureInfo.InvariantCulture, "nvmlDeviceSetMemClkVfOffset({0}) failed (rc={1}).", memOff, rc);
                        RollbackDeviceInSession(dev, caps);
                        return false;
                    }
                }

                if (!hasCap)
                {
                    rc = NvmlNvapiNative.ResetGpuLockedClocks(dev);
                    if (rc != 0 && rc != 3)
                    {
                        error = string.Format(CultureInfo.InvariantCulture, "nvmlDeviceResetGpuLockedClocks() failed (rc={0}).", rc);
                        RollbackDeviceInSession(dev, caps);
                        return false;
                    }
                }

                if (settings.PowerLimitWatts.HasValue && settings.PowerLimitWatts.Value > 0)
                {
                    double pwrW = settings.PowerLimitWatts.Value;
                    if (caps.PowerLimitMinW.HasValue) pwrW = Math.Max(caps.PowerLimitMinW.Value, pwrW);
                    if (caps.PowerLimitMaxW.HasValue) pwrW = Math.Min(caps.PowerLimitMaxW.Value, pwrW);
                    uint mw = (uint)Math.Round(pwrW * 1000.0);
                    rc = NvmlNvapiNative.SetPowerManagementLimitMw(dev, mw);
                    if (rc != 0 && rc != 3)
                    {
                        error = string.Format(CultureInfo.InvariantCulture, "nvmlDeviceSetPowerManagementLimit({0} mW) failed (rc={1}).", mw, rc);
                        RollbackDeviceInSession(dev, caps);
                        return false;
                    }
                }

                return true;
            }
            catch (Exception ex)
            {
                error = ex.Message;
                return false;
            }
            finally
            {
                if (inited)
                {
                    try { NvmlNvapiNative.NvmlShutdown(); } catch { }
                }
            }
        }

        private static void RollbackDeviceInSession(IntPtr dev, GpuCapabilities caps)
        {
            try
            {
                // Reverse safety order: zero V/F offsets BEFORE unlocking boost ceiling!
                if (caps != null && caps.NvmlClockOffsetV1Supported)
                {
                    NvmlNvapiNative.SetClockOffsets(dev, NvmlNvapiNative.ClockTypeGraphics, NvmlNvapiNative.Pstate0, 0);
                    NvmlNvapiNative.SetClockOffsets(dev, NvmlNvapiNative.ClockTypeMem, NvmlNvapiNative.Pstate0, 0);
                }
                else if (caps != null && caps.LegacyVfOffsetSupported)
                {
                    NvmlNvapiNative.SetLegacyGpcVfOffset(dev, 0);
                    NvmlNvapiNative.SetLegacyMemVfOffset(dev, 0);
                }
                NvmlNvapiNative.ResetGpuLockedClocks(dev);
                if (caps != null && caps.PowerLimitDefaultW.HasValue && caps.PowerLimitDefaultW.Value > 0)
                {
                    uint defMw = (uint)Math.Round(caps.PowerLimitDefaultW.Value * 1000.0);
                    NvmlNvapiNative.SetPowerManagementLimitMw(dev, defMw);
                }
            }
            catch
            {
            }
        }

        public bool ResetToStock(out string error)
        {
            error = string.Empty;
            GpuCapabilities caps = ProbeCapabilities();
            if (!caps.Detected)
            {
                error = string.IsNullOrEmpty(caps.Error) ? "No NVIDIA GPU detected." : caps.Error;
                return false;
            }

            bool inited = false;
            StringBuilder errs = new StringBuilder();
            try
            {
                int rc = NvmlNvapiNative.NvmlInit();
                if (rc != 0)
                {
                    error = "nvmlInit_v2 failed (rc=" + rc.ToString(CultureInfo.InvariantCulture) + ").";
                    return false;
                }
                inited = true;

                IntPtr dev;
                rc = NvmlNvapiNative.GetHandleByIndex((uint)_deviceIndex, out dev);
                if (rc != 0 || dev == IntPtr.Zero)
                {
                    error = "nvmlDeviceGetHandleByIndex_v2 failed (rc=" + rc.ToString(CultureInfo.InvariantCulture) + ").";
                    return false;
                }

                // Safety ordering on reset: ALWAYS zero Core & Mem V/F offsets BEFORE unlocking
                // the boost ceiling so the GPU never momentarily spikes uncapped at a high +MHz offset!
                if (caps.NvmlClockOffsetV1Supported)
                {
                    int rcCore = NvmlNvapiNative.SetClockOffsets(dev, NvmlNvapiNative.ClockTypeGraphics, NvmlNvapiNative.Pstate0, 0);
                    if (rcCore != 0) errs.Append("SetClockOffsets(Core,0) rc=" + rcCore + "; ");
                    int rcMem = NvmlNvapiNative.SetClockOffsets(dev, NvmlNvapiNative.ClockTypeMem, NvmlNvapiNative.Pstate0, 0);
                    if (rcMem != 0 && rcMem != 3) errs.Append("SetClockOffsets(Mem,0) rc=" + rcMem + "; ");
                }
                else if (caps.LegacyVfOffsetSupported)
                {
                    int rcCore = NvmlNvapiNative.SetLegacyGpcVfOffset(dev, 0);
                    if (rcCore != 0) errs.Append("SetLegacyGpcVfOffset(0) rc=" + rcCore + "; ");
                    int rcMem = NvmlNvapiNative.SetLegacyMemVfOffset(dev, 0);
                    if (rcMem != 0 && rcMem != 3) errs.Append("SetLegacyMemVfOffset(0) rc=" + rcMem + "; ");
                }

                int rcLock = NvmlNvapiNative.ResetGpuLockedClocks(dev);
                if (rcLock != 0 && rcLock != 3) errs.Append("ResetGpuLockedClocks rc=" + rcLock + "; ");

                if (caps.PowerLimitDefaultW.HasValue && caps.PowerLimitDefaultW.Value > 0)
                {
                    uint defMw = (uint)Math.Round(caps.PowerLimitDefaultW.Value * 1000.0);
                    int rcPwr = NvmlNvapiNative.SetPowerManagementLimitMw(dev, defMw);
                    if (rcPwr != 0 && rcPwr != 3) errs.Append("SetPowerLimitDefault rc=" + rcPwr + "; ");
                }

                error = errs.ToString().Trim();
                return error.Length == 0;
            }
            catch (Exception ex)
            {
                error = ex.Message;
                return false;
            }
            finally
            {
                if (inited)
                {
                    try { NvmlNvapiNative.NvmlShutdown(); } catch { }
                }
            }
        }

        public bool WaitForDriverRecovery(int maxWaitMs, out string detail)
        {
            detail = string.Empty;
            int waitMs = Math.Max(1000, maxWaitMs);
            Stopwatch sw = Stopwatch.StartNew();
            Thread.Sleep(1500); // Allow WDDM TDR display adapter reset to complete cleanly
            while (sw.ElapsedMilliseconds < waitMs)
            {
                GpuCapabilities caps = ProbeCapabilities();
                if (caps.Ok && caps.Detected && caps.CurrentCoreClockMhz.HasValue && caps.CurrentCoreClockMhz.Value > 0)
                {
                    string resetErr;
                    ResetToStock(out resetErr);
                    detail = string.Format(
                        CultureInfo.InvariantCulture,
                        "GPU driver recovered cleanly in {0} ms ({1}).",
                        sw.ElapsedMilliseconds,
                        caps.GpuName);
                    return true;
                }
                Thread.Sleep(500);
            }
            detail = "Timed out waiting for NVIDIA GPU driver recovery after TDR.";
            return false;
        }

        public bool HasDisplayEvent4101Since(DateTime sinceUtc, out string detail)
        {
            return NvmlNvapiNative.CheckDisplayEvent4101Since(sinceUtc, out detail);
        }
    }

    /// <summary>
    /// Deterministic Blackwell RTX 5080 silicon physics simulator for fast, isolated unit testing
    /// without mutating real host GPU clocks.
    /// </summary>
    public sealed class SimulatedGpuBackend : IGpuHardwareBackend
    {
        public string GpuName { get; set; }
        public string PciDeviceId { get; set; }
        public string DriverVersion { get; set; }
        public int StockSustainedMhz { get; set; }
        public int MaxBoostMhz { get; set; }
        public double StockVoltageMv { get; set; }
        public double StockPowerWatts { get; set; }
        public double DefaultPowerLimitW { get; set; }
        public double MinPowerLimitW { get; set; }
        public double MaxPowerLimitW { get; set; }
        public double StockTempC { get; set; }

        // Configurable silicon instability cliffs for testing
        public int CoreSteadyFailOffsetMhz { get; set; }
        public int CoreTransientFailOffsetMhz { get; set; }
        public int MemBandwidthKneePeakMhz { get; set; }
        public int MemHardFailOffsetMhz { get; set; }
        public bool TriggerEvent4101OnFail { get; set; }

        public int CurrentCoreOffsetMhz { get; private set; }
        public int? CurrentMaxLockedClockMhz { get; private set; }
        public int CurrentMemOffsetMhz { get; private set; }
        public double CurrentPowerLimitW { get; private set; }
        public int ResetCount { get; private set; }
        public int ApplyCount { get; private set; }
        public bool LastFailWasEvent4101 { get; set; }
        public bool SimulatePermissionDenied { get; set; }
        public bool SimulateRecoveryFailure { get; set; }

        public SimulatedGpuBackend()
        {
            GpuName = "NVIDIA GeForce RTX 5080";
            PciDeviceId = "0x2C0210DE";
            DriverVersion = "616.56";
            StockSustainedMhz = 2820;
            MaxBoostMhz = 3090;
            StockVoltageMv = 1025.0;
            StockPowerWatts = 348.0;
            DefaultPowerLimitW = 360.0;
            MinPowerLimitW = 250.0;
            MaxPowerLimitW = 400.0;
            StockTempC = 64.0;

            CoreSteadyFailOffsetMhz = 315;
            CoreTransientFailOffsetMhz = 285;
            MemBandwidthKneePeakMhz = 1750;
            MemHardFailOffsetMhz = 3250;
            TriggerEvent4101OnFail = true;

            CurrentPowerLimitW = DefaultPowerLimitW;
        }

        public bool IsSimulated
        {
            get { return true; }
        }

        public GpuCapabilities ProbeCapabilities()
        {
            GpuCapabilities c = new GpuCapabilities();
            c.Ok = true;
            c.Rc = 0;
            c.Detected = true;
            c.DeviceIndex = 0;
            c.GpuVendor = "NVIDIA";
            c.GpuName = GpuName;
            c.PciDeviceId = PciDeviceId;
            c.PciVendorDevice = NvmlNvapiNative.NormalizePciIdString(PciDeviceId);
            c.PciBusId = "00000000:01:00.0";
            c.PciBusNumber = 1;
            c.DriverVersion = DriverVersion;
            c.NvmlAvailable = true;
            c.NvapiAvailable = true;
            c.NvapiVoltageSupported = true;
            c.CudaAvailable = true;
            c.D3D11Available = true;
            c.NvmlClockOffsetV1Size = NvmlNvapiNative.ClockOffsetV1StructSize;
            c.NvmlClockOffsetV1Version = "0x01000018";
            c.NvmlClockOffsetV1Supported = true;
            c.LegacyVfOffsetSupported = false;
            c.VfUndervoltSupported = true;
            c.Method = "nvml_clock_offset_v1_locked_cap";

            GpuMetricsSnapshot m = ComputeMetricsForCurrentState();
            c.CurrentCoreClockMhz = m.CoreClockMhz;
            c.MaxCoreClockMhz = MaxBoostMhz;
            c.CurrentMemClockMhz = m.MemClockMhz;
            c.MaxMemClockMhz = 15001;
            c.CoreVoltageMv = m.VoltageMv;
            c.CoreVoltageUv = (int)Math.Round(m.VoltageMv * 1000.0);
            c.TemperatureC = (int)Math.Round(m.TempC);
            c.PowerDrawWatts = m.PowerWatts;
            c.PowerLimitWatts = CurrentPowerLimitW;
            c.PowerLimitDefaultW = DefaultPowerLimitW;
            c.PowerLimitMinW = MinPowerLimitW;
            c.PowerLimitMaxW = MaxPowerLimitW;
            c.CoreClockOffsetMhz = CurrentCoreOffsetMhz;
            c.CoreOffsetMinMhz = -1000;
            c.CoreOffsetMaxMhz = 1000;
            c.MemClockOffsetMhz = CurrentMemOffsetMhz;
            c.MemOffsetMinMhz = -2000;
            c.MemOffsetMaxMhz = 6000;
            c.PerformanceState = 0;
            c.GpuUtilizationPct = 98;
            c.MemUtilizationPct = 85;
            c.FanSpeedPct = m.FanPct;
            return c;
        }

        public GpuMetricsSnapshot ComputeMetricsForCurrentState()
        {
            int uncappedClock = Math.Min(MaxBoostMhz + 180, StockSustainedMhz + (int)Math.Round(CurrentCoreOffsetMhz * 0.55));
            if (CurrentPowerLimitW > DefaultPowerLimitW)
            {
                uncappedClock += (int)Math.Round((CurrentPowerLimitW - DefaultPowerLimitW) * 1.1);
            }
            else if (CurrentPowerLimitW < DefaultPowerLimitW)
            {
                uncappedClock -= (int)Math.Round((DefaultPowerLimitW - CurrentPowerLimitW) * 1.8);
            }

            int effClock = CurrentMaxLockedClockMhz.HasValue && CurrentMaxLockedClockMhz.Value > 0
                ? Math.Min(uncappedClock, CurrentMaxLockedClockMhz.Value)
                : uncappedClock;

            // V/F physics: every +1 MHz of offset shifts voltage down ~0.41 mV at fixed clock;
            // capping below stock further reduces voltage along the V/F slope (~0.32 mV/MHz).
            double clockDeltaFromStock = effClock - StockSustainedMhz;
            double mv = StockVoltageMv + (clockDeltaFromStock * 0.34) - (CurrentCoreOffsetMhz * 0.42);
            mv = Math.Max(740.0, Math.Min(1110.0, Math.Round(mv, 1)));

            // Dynamic power scales ~ V^2 * f plus memory overhead
            double vRatio = mv / StockVoltageMv;
            double fRatio = (double)effClock / (double)StockSustainedMhz;
            double rawPower = StockPowerWatts * (vRatio * vRatio) * fRatio + (CurrentMemOffsetMhz * 0.004);
            double watts = Math.Min(CurrentPowerLimitW, Math.Max(95.0, Math.Round(rawPower, 1)));
            double tempC = Math.Max(36.0, Math.Round(StockTempC + ((watts - StockPowerWatts) * 0.095), 1));

            double computeGflops = Math.Round(48500.0 * ((double)effClock / (double)StockSustainedMhz), 1);
            double renderFps = Math.Round(240.0 * ((double)effClock / (double)StockSustainedMhz) * (1.0 + Math.Min(CurrentMemOffsetMhz, MemBandwidthKneePeakMhz) * 0.000018), 1);

            // GDDR7 bandwidth model: scales smoothly up to MemBandwidthKneePeakMhz, then ECC retries cause plateau & dip
            double baseGbs = 860.0;
            double memGbs;
            if (CurrentMemOffsetMhz <= MemBandwidthKneePeakMhz)
            {
                memGbs = baseGbs * (1.0 + (CurrentMemOffsetMhz / 15000.0) * 0.86);
            }
            else
            {
                double peakGbs = baseGbs * (1.0 + (MemBandwidthKneePeakMhz / 15000.0) * 0.86);
                double overshoot = CurrentMemOffsetMhz - MemBandwidthKneePeakMhz;
                memGbs = peakGbs * (1.0 - (overshoot / 250.0) * 0.022);
            }
            memGbs = Math.Round(memGbs, 1);

            GpuMetricsSnapshot m = new GpuMetricsSnapshot();
            m.CoreClockMhz = effClock;
            m.MemClockMhz = 15001 + (CurrentMemOffsetMhz / 2);
            m.VoltageMv = mv;
            m.PowerWatts = watts;
            m.TempC = tempC;
            m.FanPct = (int)Math.Max(30, Math.Min(90, Math.Round(30 + (tempC - 35) * 1.1)));
            m.Pstate = 0;
            m.ComputeGflops = computeGflops;
            m.RenderScoreFps = renderFps;
            m.VramBandwidthGbs = memGbs;
            m.ThroughputPerMhz = effClock > 0 ? Math.Round(computeGflops / effClock, 4) : 0.0;
            m.ClockStretchPct = 0.0;
            return m;
        }

        public bool ApplySettings(GpuTuningSettings settings, out string error)
        {
            error = string.Empty;
            if (SimulatePermissionDenied)
            {
                error = "nvmlDeviceSetClockOffsets(Core, 0) failed (rc=4 NVML_ERROR_NO_PERMISSION — Administrator required).";
                return false;
            }
            if (settings == null)
            {
                error = "Null GPU settings.";
                return false;
            }
            if (settings.CoreClockOffsetMhz < -1000 || settings.CoreClockOffsetMhz > 1000)
            {
                error = "Core offset out of range [-1000..+1000].";
                return false;
            }
            if (settings.MemClockOffsetMhz < -2000 || settings.MemClockOffsetMhz > 6000)
            {
                error = "Memory offset out of range [-2000..+6000].";
                return false;
            }
            CurrentMaxLockedClockMhz = (settings.MaxLockedClockMhz.HasValue && settings.MaxLockedClockMhz.Value > 0)
                ? settings.MaxLockedClockMhz
                : null;
            CurrentCoreOffsetMhz = settings.CoreClockOffsetMhz;
            CurrentMemOffsetMhz = settings.MemClockOffsetMhz;
            if (settings.PowerLimitWatts.HasValue && settings.PowerLimitWatts.Value > 0)
            {
                CurrentPowerLimitW = Math.Max(MinPowerLimitW, Math.Min(MaxPowerLimitW, settings.PowerLimitWatts.Value));
            }
            ApplyCount++;
            return true;
        }

        public bool ResetToStock(out string error)
        {
            error = string.Empty;
            if (SimulatePermissionDenied)
            {
                error = "SetClockOffsets(Core,0) rc=4 (NVML_ERROR_NO_PERMISSION — Administrator required).";
                return false;
            }
            CurrentCoreOffsetMhz = 0;
            CurrentMaxLockedClockMhz = null;
            CurrentMemOffsetMhz = 0;
            CurrentPowerLimitW = DefaultPowerLimitW;
            ResetCount++;
            return true;
        }

        public bool WaitForDriverRecovery(int maxWaitMs, out string detail)
        {
            if (SimulateRecoveryFailure)
            {
                detail = "Simulated GPU driver recovery timeout.";
                return false;
            }
            string resetErr;
            ResetToStock(out resetErr);
            detail = "Simulated GPU driver recovered cleanly after stock reset.";
            return true;
        }

        public bool HasDisplayEvent4101Since(DateTime sinceUtc, out string detail)
        {
            if (LastFailWasEvent4101)
            {
                detail = "Simulated Windows Display TDR Event 4101 (nvlddmkm)";
                LastFailWasEvent4101 = false;
                return true;
            }
            detail = string.Empty;
            return false;
        }
    }
}
