#Requires -Version 7.0
Set-StrictMode -Version Latest

<#
.SYNOPSIS
    Cross-Ecosystem Windows GPU Undervolt Lab & .uvgpu.json Importer/Bridge.

.DESCRIPTION
    Provides read-only NVIDIA NVML capability probing using the official versioned
    nvmlClockOffset_v1_t (24 bytes, version = 0x01000018) API verified on RTX 5080
    Blackwell (with automatic fallback to legacy nvmlDeviceGetGpcClkVfOffset on
    Ampere/Ada), safe dry-run-by-default V/F undervolt planning (+CoreClockOffsetMHz
    + MaxLockedClockMhz cap), explicit -Live application with stock rollback on error,
    and cross-ecosystem .uvgpu.json (schemaVersion 1) import/export & comparison with
    Undervolty USB (UndervoltyUSB-Linux).
#>

if (-not ('Undervolty.Gpu.NvmlNative' -as [type])) {
    $nvmlNativeCs = @'
using System;
using System.Runtime.InteropServices;
using System.Text;

namespace Undervolty.Gpu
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

    public static class NvmlNative
    {
        public const uint ClockOffsetV1Version = 0x01000018u; // (1u << 24) | 24u
        public const uint ClockTypeGraphics = 0u;
        public const uint ClockTypeSm = 1u;
        public const uint ClockTypeMem = 2u;
        public const uint Pstate0 = 0u;
        public const uint TempSensorGpu = 0u;

        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        private static extern IntPtr LoadLibraryW(string lpLibFileName);

        [DllImport("kernel32.dll", CharSet = CharSet.Ansi, SetLastError = true)]
        private static extern IntPtr GetProcAddress(IntPtr hModule, string procName);

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool FreeLibrary(IntPtr hModule);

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
        private delegate int NvapiGetCoreVoltageFn(IntPtr hGpu, byte[] buf);

        private static readonly object SyncLock = new object();
        private static IntPtr _libHandle = IntPtr.Zero;
        private static string _loadedPath = string.Empty;
        private static IntPtr _nvapiHandle = IntPtr.Zero;
        private static NvapiQueryInterfaceFn _nvapiQuery = null;
        private static bool _nvapiInited = false;
        private static bool _nvapiAttempted = false;

        public static int StructSizeBytes
        {
            get { return Marshal.SizeOf(typeof(NvmlClockOffsetV1)); }
        }

        public static string LoadedLibraryPath
        {
            get { return _loadedPath; }
        }

        private static IntPtr EnsureLoaded()
        {
            lock (SyncLock)
            {
                if (_libHandle != IntPtr.Zero) return _libHandle;
                string sysDir = Environment.GetFolderPath(Environment.SpecialFolder.System);
                string pfDir = Environment.GetFolderPath(Environment.SpecialFolder.ProgramFiles);
                string[] candidates = new string[]
                {
                    System.IO.Path.Combine(sysDir, "nvml.dll"),
                    System.IO.Path.Combine(pfDir, "NVIDIA Corporation", "NVSMI", "nvml.dll"),
                    "nvml.dll"
                };
                for (int i = 0; i < candidates.Length; i++)
                {
                    string c = candidates[i];
                    if (string.IsNullOrEmpty(c)) continue;
                    IntPtr h = LoadLibraryW(c);
                    if (h != IntPtr.Zero)
                    {
                        _libHandle = h;
                        _loadedPath = c;
                        return _libHandle;
                    }
                }
                return IntPtr.Zero;
            }
        }

        private static T Resolve<T>(params string[] names) where T : class
        {
            IntPtr h = EnsureLoaded();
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

        public static bool IsAvailable()
        {
            return EnsureLoaded() != IntPtr.Zero;
        }

        public static int Init()
        {
            NvmlNoArgFn fn = Resolve<NvmlNoArgFn>("nvmlInit_v2", "nvmlInit");
            return fn != null ? fn() : -1;
        }

        public static int Shutdown()
        {
            NvmlNoArgFn fn = Resolve<NvmlNoArgFn>("nvmlShutdown");
            return fn != null ? fn() : -1;
        }

        public static int GetDriverVersion(out string version)
        {
            version = string.Empty;
            NvmlGetDriverVersionFn fn = Resolve<NvmlGetDriverVersionFn>("nvmlSystemGetDriverVersion");
            if (fn == null) return -1;
            StringBuilder sb = new StringBuilder(80);
            int rc = fn(sb, (uint)sb.Capacity);
            if (rc == 0) version = sb.ToString().Trim();
            return rc;
        }

        public static int GetDeviceCount(out uint count)
        {
            count = 0;
            NvmlDeviceGetCountFn fn = Resolve<NvmlDeviceGetCountFn>("nvmlDeviceGetCount_v2", "nvmlDeviceGetCount");
            return fn != null ? fn(out count) : -1;
        }

        public static int GetHandleByIndex(uint index, out IntPtr device)
        {
            device = IntPtr.Zero;
            NvmlDeviceGetHandleByIndexFn fn = Resolve<NvmlDeviceGetHandleByIndexFn>("nvmlDeviceGetHandleByIndex_v2", "nvmlDeviceGetHandleByIndex");
            return fn != null ? fn(index, out device) : -1;
        }

        public static int GetName(IntPtr device, out string name)
        {
            name = string.Empty;
            NvmlDeviceGetNameFn fn = Resolve<NvmlDeviceGetNameFn>("nvmlDeviceGetName");
            if (fn == null) return -1;
            StringBuilder sb = new StringBuilder(128);
            int rc = fn(device, sb, (uint)sb.Capacity);
            if (rc == 0) name = sb.ToString().Trim();
            return rc;
        }

        public static int GetPciInfo(IntPtr device, out NvmlPciInfoV3 pci)
        {
            pci = new NvmlPciInfoV3();
            NvmlDeviceGetPciInfoFn fn = Resolve<NvmlDeviceGetPciInfoFn>("nvmlDeviceGetPciInfo_v3", "nvmlDeviceGetPciInfo_v2", "nvmlDeviceGetPciInfo");
            return fn != null ? fn(device, out pci) : -1;
        }

        public static int GetClockInfo(IntPtr device, uint clockType, out uint mhz)
        {
            mhz = 0;
            NvmlDeviceGetUintByTypeFn fn = Resolve<NvmlDeviceGetUintByTypeFn>("nvmlDeviceGetClockInfo");
            return fn != null ? fn(device, clockType, out mhz) : -1;
        }

        public static int GetMaxClockInfo(IntPtr device, uint clockType, out uint mhz)
        {
            mhz = 0;
            NvmlDeviceGetUintByTypeFn fn = Resolve<NvmlDeviceGetUintByTypeFn>("nvmlDeviceGetMaxClockInfo");
            return fn != null ? fn(device, clockType, out mhz) : -1;
        }

        public static int GetTemperature(IntPtr device, uint sensorType, out uint tempC)
        {
            tempC = 0;
            NvmlDeviceGetUintByTypeFn fn = Resolve<NvmlDeviceGetUintByTypeFn>("nvmlDeviceGetTemperature");
            return fn != null ? fn(device, sensorType, out tempC) : -1;
        }

        public static int GetPowerUsageMw(IntPtr device, out uint mw)
        {
            mw = 0;
            NvmlDeviceGetUintFn fn = Resolve<NvmlDeviceGetUintFn>("nvmlDeviceGetPowerUsage");
            return fn != null ? fn(device, out mw) : -1;
        }

        public static int GetPowerLimitMw(IntPtr device, out uint mw)
        {
            mw = 0;
            NvmlDeviceGetUintFn fn = Resolve<NvmlDeviceGetUintFn>("nvmlDeviceGetPowerManagementLimit");
            return fn != null ? fn(device, out mw) : -1;
        }

        public static int GetPowerDefaultLimitMw(IntPtr device, out uint mw)
        {
            mw = 0;
            NvmlDeviceGetUintFn fn = Resolve<NvmlDeviceGetUintFn>("nvmlDeviceGetPowerManagementDefaultLimit");
            return fn != null ? fn(device, out mw) : -1;
        }

        public static int GetPowerLimitConstraintsMw(IntPtr device, out uint minMw, out uint maxMw)
        {
            minMw = 0;
            maxMw = 0;
            NvmlDeviceGetUintPairFn fn = Resolve<NvmlDeviceGetUintPairFn>("nvmlDeviceGetPowerManagementLimitConstraints");
            return fn != null ? fn(device, out minMw, out maxMw) : -1;
        }

        public static int GetClockOffsets(IntPtr device, uint clockType, uint pstate, out NvmlClockOffsetV1 info)
        {
            info = new NvmlClockOffsetV1();
            info.Version = ClockOffsetV1Version;
            info.Type = clockType;
            info.Pstate = pstate;
            NvmlDeviceClockOffsetsFn fn = Resolve<NvmlDeviceClockOffsetsFn>("nvmlDeviceGetClockOffsets");
            if (fn == null) return 3; // NVML_ERROR_NOT_SUPPORTED
            return fn(device, ref info);
        }

        public static int SetClockOffsets(IntPtr device, uint clockType, uint pstate, int offsetMhz)
        {
            NvmlDeviceClockOffsetsFn fn = Resolve<NvmlDeviceClockOffsetsFn>("nvmlDeviceSetClockOffsets");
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
            NvmlDeviceGetIntFn fn = Resolve<NvmlDeviceGetIntFn>("nvmlDeviceGetGpcClkVfOffset");
            return fn != null ? fn(device, out offsetMhz) : 3;
        }

        public static int SetLegacyGpcVfOffset(IntPtr device, int offsetMhz)
        {
            NvmlDeviceSetIntFn fn = Resolve<NvmlDeviceSetIntFn>("nvmlDeviceSetGpcClkVfOffset");
            return fn != null ? fn(device, offsetMhz) : 3;
        }

        public static int GetLegacyMemVfOffset(IntPtr device, out int offsetMhz)
        {
            offsetMhz = 0;
            NvmlDeviceGetIntFn fn = Resolve<NvmlDeviceGetIntFn>("nvmlDeviceGetMemClkVfOffset");
            return fn != null ? fn(device, out offsetMhz) : 3;
        }

        public static int SetLegacyMemVfOffset(IntPtr device, int offsetMhz)
        {
            NvmlDeviceSetIntFn fn = Resolve<NvmlDeviceSetIntFn>("nvmlDeviceSetMemClkVfOffset");
            return fn != null ? fn(device, offsetMhz) : 3;
        }

        public static int SetGpuLockedClocks(IntPtr device, uint minClockMhz, uint maxClockMhz)
        {
            NvmlDeviceSetLockedClocksFn fn = Resolve<NvmlDeviceSetLockedClocksFn>("nvmlDeviceSetGpuLockedClocks");
            return fn != null ? fn(device, minClockMhz, maxClockMhz) : 3;
        }

        public static int ResetGpuLockedClocks(IntPtr device)
        {
            NvmlDeviceResetFn fn = Resolve<NvmlDeviceResetFn>("nvmlDeviceResetGpuLockedClocks");
            return fn != null ? fn(device) : 3;
        }

        public static int SetPowerManagementLimitMw(IntPtr device, uint limitMw)
        {
            NvmlDeviceSetUintFn fn = Resolve<NvmlDeviceSetUintFn>("nvmlDeviceSetPowerManagementLimit");
            return fn != null ? fn(device, limitMw) : 3;
        }

        public static int GetPerformanceState(IntPtr device, out uint pstate)
        {
            pstate = 0;
            NvmlDeviceGetUintFn fn = Resolve<NvmlDeviceGetUintFn>("nvmlDeviceGetPerformanceState");
            return fn != null ? fn(device, out pstate) : -1;
        }

        public static int GetFanSpeed(IntPtr device, out uint fanPct)
        {
            fanPct = 0;
            NvmlDeviceGetUintFn fn = Resolve<NvmlDeviceGetUintFn>("nvmlDeviceGetFanSpeed");
            return fn != null ? fn(device, out fanPct) : -1;
        }

        public static bool TryGetNvapiCoreVoltageUv(int matchBus, int fallbackIndex, out int voltageUv)
        {
            voltageUv = 0;
            try
            {
                lock (SyncLock)
                {
                    if (!_nvapiInited && !_nvapiAttempted)
                    {
                        _nvapiAttempted = true;
                        string sysDir = Environment.GetFolderPath(Environment.SpecialFolder.System);
                        _nvapiHandle = LoadLibraryW(System.IO.Path.Combine(sysDir, "nvapi64.dll"));
                        if (_nvapiHandle == IntPtr.Zero) _nvapiHandle = LoadLibraryW("nvapi64.dll");
                        if (_nvapiHandle != IntPtr.Zero)
                        {
                            IntPtr pQi = GetProcAddress(_nvapiHandle, "nvapi_QueryInterface");
                            if (pQi != IntPtr.Zero)
                            {
                                _nvapiQuery = Marshal.GetDelegateForFunctionPointer(pQi, typeof(NvapiQueryInterfaceFn)) as NvapiQueryInterfaceFn;
                                if (_nvapiQuery != null)
                                {
                                    IntPtr pInit = _nvapiQuery(0x0150E828u);
                                    if (pInit != IntPtr.Zero)
                                    {
                                        NvapiNoArgFn initFn = Marshal.GetDelegateForFunctionPointer(pInit, typeof(NvapiNoArgFn)) as NvapiNoArgFn;
                                        if (initFn != null && initFn() == 0) _nvapiInited = true;
                                    }
                                }
                            }
                        }
                    }
                }
                if (!_nvapiInited || _nvapiQuery == null) return false;
                IntPtr pEnum = _nvapiQuery(0xE5AC921Fu);
                IntPtr pVolt = _nvapiQuery(0x465F9BCFu);
                if (pEnum == IntPtr.Zero || pVolt == IntPtr.Zero) return false;
                NvapiEnumPhysicalGpusFn enumFn = Marshal.GetDelegateForFunctionPointer(pEnum, typeof(NvapiEnumPhysicalGpusFn)) as NvapiEnumPhysicalGpusFn;
                NvapiGetCoreVoltageFn voltFn = Marshal.GetDelegateForFunctionPointer(pVolt, typeof(NvapiGetCoreVoltageFn)) as NvapiGetCoreVoltageFn;
                if (enumFn == null || voltFn == null) return false;
                IntPtr[] handles = new IntPtr[64];
                uint cnt = 0;
                if (enumFn(handles, out cnt) != 0 || cnt == 0) return false;
                IntPtr target = IntPtr.Zero;
                if (matchBus >= 0)
                {
                    IntPtr pBus = _nvapiQuery(0x1BE0B8E5u);
                    NvapiGetBusIdFn busFn = pBus != IntPtr.Zero ? Marshal.GetDelegateForFunctionPointer(pBus, typeof(NvapiGetBusIdFn)) as NvapiGetBusIdFn : null;
                    if (busFn != null)
                    {
                        for (uint i = 0; i < cnt && i < 64; i++)
                        {
                            uint b;
                            if (busFn(handles[i], out b) == 0 && (int)b == matchBus) { target = handles[i]; break; }
                        }
                    }
                }
                if (target == IntPtr.Zero)
                {
                    int idx = Math.Max(0, Math.Min((int)cnt - 1, fallbackIndex));
                    target = handles[idx];
                }
                byte[] buf = new byte[76];
                byte[] ver = BitConverter.GetBytes((1u << 16) | 76u);
                Buffer.BlockCopy(ver, 0, buf, 0, 4);
                if (voltFn(target, buf) != 0) return false;
                uint uv = BitConverter.ToUInt32(buf, 40);
                if (uv == 0 || uv > 2500000u) return false;
                voltageUv = (int)uv;
                return true;
            }
            catch
            {
                return false;
            }
        }
    }
}
'@
    Add-Type -TypeDefinition $nvmlNativeCs -Language CSharp -ErrorAction Stop
}

function ConvertTo-GpuProfileSlug {
    param([string]$Name = '')
    $s = if ($null -ne $Name) { $Name.Trim().ToLowerInvariant() } else { '' }
    $s = $s -replace '[^a-z0-9]+', '-'
    $s = $s.Trim('-')
    if ([string]::IsNullOrWhiteSpace($s)) { $s = 'gpu-profile' }
    if ($s.Length -gt 63) { $s = $s.Substring(0, 63).TrimEnd('-') }
    if ([string]::IsNullOrWhiteSpace($s) -or $s -notmatch '^[a-z0-9]') { $s = "g-$s" }
    if ($s.Length -gt 63) { $s = $s.Substring(0, 63).TrimEnd('-') }
    return $s
}

function ConvertTo-SafeGpuString {
    param(
        [string]$Text = '',
        [int]$MaxLength = 240
    )
    if ([string]::IsNullOrWhiteSpace($Text)) { return '' }
    $clean = $Text.Trim()
    $clean = $clean -replace '\\\\[^\s"''<>|]+', '[path]'
    $clean = $clean -replace '[A-Za-z]:(?:\\|/)[^\s"''<>|]+', '[path]'
    $clean = $clean -replace '/(?:Users|home)/[^\s"''<>|]+', '[path]'
    if ($clean.Length -gt $MaxLength) { $clean = $clean.Substring(0, $MaxLength) }
    return $clean
}

function Normalize-GpuPciId {
    param([string]$PciDeviceId = '')
    if ([string]::IsNullOrWhiteSpace($PciDeviceId)) { return '' }
    $raw = $PciDeviceId.Trim().ToUpperInvariant()
    if ($raw -match '^0X([0-9A-F]{8})$') {
        $dev = $Matches[1].Substring(0, 4)
        $ven = $Matches[1].Substring(4, 4)
        return "${ven}:${dev}"
    }
    if ($raw -match '^([0-9A-F]{4}):([0-9A-F]{4})$') {
        return "$($Matches[1]):$($Matches[2])"
    }
    if ($raw -match 'VEN_([0-9A-F]{4})&DEV_([0-9A-F]{4})') {
        return "$($Matches[1]):$($Matches[2])"
    }
    return $raw
}

function Test-GpuElevation {
    try {
        $id = [Security.Principal.WindowsIdentity]::GetCurrent()
        $pr = [Security.Principal.WindowsPrincipal]::new($id)
        return $pr.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    } catch {
        return $false
    }
}

function Get-GpuProfilesDirectory {
    param(
        $Config = $null,
        [string]$ProfilesDirOverride = ''
    )
    if (-not [string]::IsNullOrWhiteSpace($ProfilesDirOverride)) {
        $base = $ProfilesDirOverride.Trim()
        if ((Split-Path -Path $base -Leaf) -ieq 'gpu') {
            return $base
        }
        return (Join-Path $base 'gpu')
    }
    if ($null -ne $Config) {
        $pDir = $null
        if ($Config -is [System.Collections.IDictionary] -and $Config.Contains('Paths')) {
            $pDir = $Config['Paths']['ProfilesDir']
        } elseif ($null -ne $Config.PSObject.Properties['Paths'] -and $null -ne $Config.Paths) {
            $pProp = $Config.Paths.PSObject.Properties['ProfilesDir']
            if ($null -ne $pProp) { $pDir = $pProp.Value }
            if ([string]::IsNullOrWhiteSpace([string]$pDir) -and $null -ne $Config.Paths.PSObject.Properties['DataRoot']) {
                $pDir = Join-Path ([string]$Config.Paths.DataRoot) 'profiles'
            }
        }
        if (-not [string]::IsNullOrWhiteSpace([string]$pDir)) {
            return (Join-Path ([string]$pDir) 'gpu')
        }
    }
    $dataRoot = if (Get-Command Get-DataRoot -ErrorAction SilentlyContinue) {
        Get-DataRoot
    } else {
        Join-Path $env:LOCALAPPDATA 'Undervolty'
    }
    return (Join-Path (Join-Path $dataRoot 'profiles') 'gpu')
}

function Save-GpuJsonAtomic {
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)]$Data
    )
    if (Get-Command Save-JsonAtomic -ErrorAction SilentlyContinue) {
        Save-JsonAtomic -Path $Path -Data $Data
        return
    }
    $dir = Split-Path -Path $Path -Parent
    if (-not [string]::IsNullOrWhiteSpace($dir) -and (-not (Test-Path -Path $dir))) {
        New-Item -Path $dir -ItemType Directory -Force | Out-Null
    }
    $json = $Data | ConvertTo-Json -Depth 10
    $tmp = "$Path.tmp.$PID.$([Guid]::NewGuid().ToString('N').Substring(0, 8))"
    $utf8NoBom = [System.Text.UTF8Encoding]::new($false)
    [System.IO.File]::WriteAllText($tmp, $json, $utf8NoBom)
    Move-Item -Path $tmp -Destination $Path -Force
}

function Get-GpuCapabilities {
    <#
    .SYNOPSIS
        Safe, read-only GPU hardware capability probe (NVIDIA NVML v1 0x01000018 + legacy fallback).
    #>
    [CmdletBinding()]
    param(
        [int]$DeviceIndex = 0
    )

    $result = [ordered]@{
        ok                        = $false
        rc                        = -1
        detected                  = $false
        deviceIndex               = $DeviceIndex
        gpuVendor                 = 'Unknown'
        gpuName                   = ''
        pciDeviceId               = ''
        pciVendorDevice           = ''
        pciBusId                  = ''
        driverVersion             = ''
        nvmlAvailable             = [Undervolty.Gpu.NvmlNative]::IsAvailable()
        nvapiVoltageSupported     = $false
        coreVoltageUv             = $null
        coreVoltageMv             = $null
        performanceState          = $null
        fanSpeedPct               = $null
        nvmlClockOffsetV1Size     = [Undervolty.Gpu.NvmlNative]::StructSizeBytes
        nvmlClockOffsetV1Version  = ('0x{0:X8}' -f [Undervolty.Gpu.NvmlNative]::ClockOffsetV1Version)
        nvmlClockOffsetV1Supported = $false
        legacyVfOffsetSupported   = $false
        vfUndervoltSupported      = $false
        method                    = 'probe_only'
        currentCoreClockMhz       = $null
        maxCoreClockMhz           = $null
        currentMemClockMhz        = $null
        maxMemClockMhz            = $null
        temperatureC              = $null
        powerDrawWatts            = $null
        powerLimitWatts           = $null
        powerLimitDefaultW        = $null
        powerLimitMinW            = $null
        powerLimitMaxW            = $null
        powerLimitRangeW          = @()
        coreClockOffsetMhz        = $null
        coreOffsetMinMhz          = $null
        coreOffsetMaxMhz          = $null
        coreOffsetRangeMhz        = @()
        memClockOffsetMhz         = $null
        memOffsetMinMhz           = $null
        memOffsetMaxMhz           = $null
        memOffsetRangeMhz         = @()
        legacyCoreRc              = $null
        v1CoreRc                  = $null
        v1MemRc                   = $null
        error                     = ''
    }

    if (-not $result.nvmlAvailable) {
        $result.error = 'nvml.dll not found on host.'
        return [PSCustomObject]$result
    }

    $inited = $false
    try {
        $initRc = [Undervolty.Gpu.NvmlNative]::Init()
        $result.rc = $initRc
        if ($initRc -ne 0) {
            $result.error = "nvmlInit_v2 failed with rc=$initRc."
            return [PSCustomObject]$result
        }
        $inited = $true

        $drv = ''
        if ([Undervolty.Gpu.NvmlNative]::GetDriverVersion([ref]$drv) -eq 0) {
            $result.driverVersion = $drv
        }

        [uint32]$devCount = 0
        $cntRc = [Undervolty.Gpu.NvmlNative]::GetDeviceCount([ref]$devCount)
        if ($cntRc -ne 0 -or $devCount -eq 0 -or $DeviceIndex -lt 0 -or $DeviceIndex -ge [int]$devCount) {
            $result.rc = if ($cntRc -ne 0) { $cntRc } else { 6 }
            $result.error = "No NVML GPU found at DeviceIndex=$DeviceIndex (count=$devCount, rc=$cntRc)."
            return [PSCustomObject]$result
        }

        [IntPtr]$dev = [IntPtr]::Zero
        $hRc = [Undervolty.Gpu.NvmlNative]::GetHandleByIndex([uint32]$DeviceIndex, [ref]$dev)
        if ($hRc -ne 0 -or $dev -eq [IntPtr]::Zero) {
            $result.rc = $hRc
            $result.error = "nvmlDeviceGetHandleByIndex_v2 failed with rc=$hRc."
            return [PSCustomObject]$result
        }

        $result.detected = $true
        $result.gpuVendor = 'NVIDIA'

        $name = ''
        if ([Undervolty.Gpu.NvmlNative]::GetName($dev, [ref]$name) -eq 0) {
            $result.gpuName = $name
        }

        $pci = [Undervolty.Gpu.NvmlPciInfoV3]::new()
        $matchBus = -1
        if ([Undervolty.Gpu.NvmlNative]::GetPciInfo($dev, [ref]$pci) -eq 0) {
            $hexPci = ('0x{0:X8}' -f $pci.PciDeviceId)
            $result.pciDeviceId = $hexPci
            $result.pciVendorDevice = Normalize-GpuPciId -PciDeviceId $hexPci
            $result.pciBusId = if (-not [string]::IsNullOrWhiteSpace($pci.BusId)) { $pci.BusId.Trim() } else { [string]$pci.BusIdLegacy }
            $matchBus = [int]$pci.Bus
        }

        [int]$coreUv = 0
        if ([Undervolty.Gpu.NvmlNative]::TryGetNvapiCoreVoltageUv($matchBus, $DeviceIndex, [ref]$coreUv)) {
            $result.nvapiVoltageSupported = $true
            $result.coreVoltageUv = $coreUv
            $result.coreVoltageMv = [Math]::Round($coreUv / 1000.0, 1)
        }
        [uint32]$pstateVal = 0
        if ([Undervolty.Gpu.NvmlNative]::GetPerformanceState($dev, [ref]$pstateVal) -eq 0) {
            $result.performanceState = [int]$pstateVal
        }
        [uint32]$fanVal = 0
        if ([Undervolty.Gpu.NvmlNative]::GetFanSpeed($dev, [ref]$fanVal) -eq 0) {
            $result.fanSpeedPct = [int]$fanVal
        }

        [uint32]$curCore = 0
        if ([Undervolty.Gpu.NvmlNative]::GetClockInfo($dev, [Undervolty.Gpu.NvmlNative]::ClockTypeGraphics, [ref]$curCore) -eq 0) {
            $result.currentCoreClockMhz = [int]$curCore
        }
        [uint32]$maxCore = 0
        if ([Undervolty.Gpu.NvmlNative]::GetMaxClockInfo($dev, [Undervolty.Gpu.NvmlNative]::ClockTypeGraphics, [ref]$maxCore) -eq 0) {
            $result.maxCoreClockMhz = [int]$maxCore
        }
        [uint32]$curMem = 0
        if ([Undervolty.Gpu.NvmlNative]::GetClockInfo($dev, [Undervolty.Gpu.NvmlNative]::ClockTypeMem, [ref]$curMem) -eq 0) {
            $result.currentMemClockMhz = [int]$curMem
        }
        [uint32]$maxMem = 0
        if ([Undervolty.Gpu.NvmlNative]::GetMaxClockInfo($dev, [Undervolty.Gpu.NvmlNative]::ClockTypeMem, [ref]$maxMem) -eq 0) {
            $result.maxMemClockMhz = [int]$maxMem
        }
        [uint32]$tempC = 0
        if ([Undervolty.Gpu.NvmlNative]::GetTemperature($dev, [Undervolty.Gpu.NvmlNative]::TempSensorGpu, [ref]$tempC) -eq 0) {
            $result.temperatureC = [int]$tempC
        }
        [uint32]$pwrMw = 0
        if ([Undervolty.Gpu.NvmlNative]::GetPowerUsageMw($dev, [ref]$pwrMw) -eq 0) {
            $result.powerDrawWatts = [Math]::Round($pwrMw / 1000.0, 2)
        }
        [uint32]$limMw = 0
        if ([Undervolty.Gpu.NvmlNative]::GetPowerLimitMw($dev, [ref]$limMw) -eq 0) {
            $result.powerLimitWatts = [Math]::Round($limMw / 1000.0, 1)
        }
        [uint32]$defMw = 0
        if ([Undervolty.Gpu.NvmlNative]::GetPowerDefaultLimitMw($dev, [ref]$defMw) -eq 0) {
            $result.powerLimitDefaultW = [Math]::Round($defMw / 1000.0, 1)
        }
        [uint32]$minMw = 0
        [uint32]$maxMw = 0
        if ([Undervolty.Gpu.NvmlNative]::GetPowerLimitConstraintsMw($dev, [ref]$minMw, [ref]$maxMw) -eq 0) {
            $minW = [Math]::Round($minMw / 1000.0, 1)
            $maxW = [Math]::Round($maxMw / 1000.0, 1)
            $result.powerLimitMinW = $minW
            $result.powerLimitMaxW = $maxW
            $result.powerLimitRangeW = @($minW, $maxW)
        }

        # 1. Preferred official versioned Blackwell+ API: nvmlDeviceGetClockOffsets (nvmlClockOffset_v1_t, 0x01000018)
        $coreOff = [Undervolty.Gpu.NvmlClockOffsetV1]::new()
        $v1CoreRc = [Undervolty.Gpu.NvmlNative]::GetClockOffsets($dev, [Undervolty.Gpu.NvmlNative]::ClockTypeGraphics, [Undervolty.Gpu.NvmlNative]::Pstate0, [ref]$coreOff)
        $result.v1CoreRc = $v1CoreRc

        $memOff = [Undervolty.Gpu.NvmlClockOffsetV1]::new()
        $v1MemRc = [Undervolty.Gpu.NvmlNative]::GetClockOffsets($dev, [Undervolty.Gpu.NvmlNative]::ClockTypeMem, [Undervolty.Gpu.NvmlNative]::Pstate0, [ref]$memOff)
        $result.v1MemRc = $v1MemRc

        if ($v1CoreRc -eq 0) {
            $result.nvmlClockOffsetV1Supported = $true
            $result.vfUndervoltSupported = $true
            $result.method = 'nvml_clock_offset_v1_locked_cap'
            $result.coreClockOffsetMhz = [int]$coreOff.ClockOffsetMHz
            $result.coreOffsetMinMhz = [int]$coreOff.MinClockOffsetMHz
            $result.coreOffsetMaxMhz = [int]$coreOff.MaxClockOffsetMHz
            $result.coreOffsetRangeMhz = @([int]$coreOff.MinClockOffsetMHz, [int]$coreOff.MaxClockOffsetMHz)
        }
        if ($v1MemRc -eq 0) {
            $result.memClockOffsetMhz = [int]$memOff.ClockOffsetMHz
            $result.memOffsetMinMhz = [int]$memOff.MinClockOffsetMHz
            $result.memOffsetMaxMhz = [int]$memOff.MaxClockOffsetMHz
            $result.memOffsetRangeMhz = @([int]$memOff.MinClockOffsetMHz, [int]$memOff.MaxClockOffsetMHz)
        }

        # 2. Fallback to legacy Ampere/Ada nvmlDeviceGetGpcClkVfOffset when v1 is unavailable
        [int]$legCore = 0
        $legCoreRc = [Undervolty.Gpu.NvmlNative]::GetLegacyGpcVfOffset($dev, [ref]$legCore)
        $result.legacyCoreRc = $legCoreRc
        if ($legCoreRc -eq 0) {
            $result.legacyVfOffsetSupported = $true
            if (-not $result.nvmlClockOffsetV1Supported) {
                $result.vfUndervoltSupported = $true
                $result.method = 'nvml_legacy_vf_offset_locked_cap'
                $result.coreClockOffsetMhz = $legCore
                $result.coreOffsetMinMhz = -500
                $result.coreOffsetMaxMhz = 500
                $result.coreOffsetRangeMhz = @(-500, 500)
                [int]$legMem = 0
                if ([Undervolty.Gpu.NvmlNative]::GetLegacyMemVfOffset($dev, [ref]$legMem) -eq 0) {
                    $result.memClockOffsetMhz = $legMem
                }
            }
        }

        $result.ok = $true
        $result.rc = 0
        return [PSCustomObject]$result
    }
    finally {
        if ($inited) {
            try { [void][Undervolty.Gpu.NvmlNative]::Shutdown() } catch {}
        }
    }
}

function Export-GpuProfile {
    <#
    .SYNOPSIS
        Exports a cross-ecosystem .uvgpu.json (schemaVersion 1) GPU undervolt profile.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Name,
        [string]$DestinationPath = '',
        [string]$Id = '',
        [ValidateRange(-1000, 1000)][int]$CoreClockOffsetMhz = 0,
        [Nullable[int]]$MaxLockedClockMhz = $null,
        [Nullable[int]]$TargetVoltageMv = $null,
        [ValidateRange(-2000, 6000)][int]$MemClockOffsetMhz = 0,
        [Nullable[double]]$PowerLimitWatts = $null,
        [Nullable[double]]$PowerLimitPct = $null,
        [string]$Method = '',
        [string]$SourcePlatform = 'Undervolty-Windows',
        [string]$GoalPreset = 'SweetSpot',
        [int]$SafetyMarginCoreMhz = -15,
        [int]$SafetyMarginMemMhz = -250,
        [string]$Notes = '',
        $Capabilities = $null,
        $Baseline = $null,
        $Tuned = $null,
        $Config = $null,
        [string]$ProfilesDirOverride = ''
    )

    $caps = if ($null -ne $Capabilities) { $Capabilities } else { Get-GpuCapabilities }
    $slug = if (-not [string]::IsNullOrWhiteSpace($Id)) { ConvertTo-GpuProfileSlug -Name $Id } else { ConvertTo-GpuProfileSlug -Name $Name }

    $resolvedMethod = if (-not [string]::IsNullOrWhiteSpace($Method)) {
        $Method.Trim()
    } elseif ($null -ne $caps -and $caps.method) {
        [string]$caps.method
    } else {
        'probe_only'
    }

    $pwrDefault = if ($null -ne $caps) { $caps.powerLimitDefaultW } else { $null }
    $resolvedPwrW = $PowerLimitWatts
    $resolvedPwrPct = $PowerLimitPct
    if ($null -eq $resolvedPwrW -and $null -ne $resolvedPwrPct -and $null -ne $pwrDefault -and [double]$pwrDefault -gt 0) {
        $resolvedPwrW = [Math]::Round(([double]$pwrDefault * ([double]$resolvedPwrPct / 100.0)), 1)
    } elseif ($null -eq $resolvedPwrPct -and $null -ne $resolvedPwrW -and $null -ne $pwrDefault -and [double]$pwrDefault -gt 0) {
        $resolvedPwrPct = [Math]::Round((([double]$resolvedPwrW / [double]$pwrDefault) * 100.0), 1)
    }

    $capSummary = [ordered]@{
        nvmlClockOffsetV1Supported = [bool]($null -ne $caps -and $caps.nvmlClockOffsetV1Supported)
        legacyVfOffsetSupported    = [bool]($null -ne $caps -and $caps.legacyVfOffsetSupported)
        vfUndervoltSupported       = [bool]($null -ne $caps -and $caps.vfUndervoltSupported)
        coreOffsetMinMhz           = if ($null -ne $caps) { $caps.coreOffsetMinMhz } else { $null }
        coreOffsetMaxMhz           = if ($null -ne $caps) { $caps.coreOffsetMaxMhz } else { $null }
        memOffsetMinMhz            = if ($null -ne $caps) { $caps.memOffsetMinMhz } else { $null }
        memOffsetMaxMhz            = if ($null -ne $caps) { $caps.memOffsetMaxMhz } else { $null }
        powerLimitMinW             = if ($null -ne $caps) { $caps.powerLimitMinW } else { $null }
        powerLimitMaxW             = if ($null -ne $caps) { $caps.powerLimitMaxW } else { $null }
        powerLimitDefaultW         = $pwrDefault
    }

    $baseObj = if ($null -ne $Baseline) {
        $Baseline
    } else {
        [ordered]@{
            coreClockMhz    = if ($null -ne $caps) { $caps.currentCoreClockMhz } else { $null }
            maxCoreClockMhz = if ($null -ne $caps) { $caps.maxCoreClockMhz } else { $null }
            memClockMhz     = if ($null -ne $caps) { $caps.currentMemClockMhz } else { $null }
            temperatureC    = if ($null -ne $caps) { $caps.temperatureC } else { $null }
            powerDrawWatts  = if ($null -ne $caps) { $caps.powerDrawWatts } else { $null }
        }
    }

    $doc = [ordered]@{
        schemaVersion      = 1
        id                 = $slug
        name               = ConvertTo-SafeGpuString -Text $Name -MaxLength 96
        savedUtc           = [DateTime]::UtcNow.ToString('O')
        sourcePlatform      = ConvertTo-SafeGpuString -Text $SourcePlatform -MaxLength 48
        goalPreset          = ConvertTo-SafeGpuString -Text $GoalPreset -MaxLength 32
        gpuVendor           = if ($null -ne $caps -and $caps.gpuVendor) { ConvertTo-SafeGpuString -Text ([string]$caps.gpuVendor) -MaxLength 32 } else { 'Unknown' }
        gpuName             = if ($null -ne $caps -and $caps.gpuName) { ConvertTo-SafeGpuString -Text ([string]$caps.gpuName) -MaxLength 120 } else { '' }
        pciDeviceId         = if ($null -ne $caps -and $caps.pciDeviceId) { ConvertTo-SafeGpuString -Text ([string]$caps.pciDeviceId) -MaxLength 32 } else { '' }
        driverVersion       = if ($null -ne $caps -and $caps.driverVersion) { ConvertTo-SafeGpuString -Text ([string]$caps.driverVersion) -MaxLength 48 } else { '' }
        method              = $resolvedMethod
        coreClockOffsetMhz  = [int]$CoreClockOffsetMhz
        maxLockedClockMhz   = $MaxLockedClockMhz
        targetVoltageMv     = $TargetVoltageMv
        memClockOffsetMhz   = [int]$MemClockOffsetMhz
        powerLimitWatts     = $resolvedPwrW
        powerLimitPct       = $resolvedPwrPct
        safetyMarginCoreMhz = [int]$SafetyMarginCoreMhz
        safetyMarginMemMhz  = [int]$SafetyMarginMemMhz
        capabilities       = $capSummary
        baseline           = $baseObj
        tuned              = if ($null -ne $Tuned) { $Tuned } else { [ordered]@{} }
        notes              = ConvertTo-SafeGpuString -Text $Notes -MaxLength 240
    }

    $outPath = $DestinationPath
    if ([string]::IsNullOrWhiteSpace($outPath)) {
        $gpuDir = Get-GpuProfilesDirectory -Config $Config -ProfilesDirOverride $ProfilesDirOverride
        $outPath = Join-Path $gpuDir "$slug.uvgpu.json"
    } elseif (Test-Path -Path $outPath -PathType Container) {
        $outPath = Join-Path $outPath "$slug.uvgpu.json"
    } elseif (-not $outPath.EndsWith('.uvgpu.json', [System.StringComparison]::OrdinalIgnoreCase)) {
        $outPath = "$outPath.uvgpu.json"
    }

    Save-GpuJsonAtomic -Path $outPath -Data $doc
    return [PSCustomObject]@{
        Ok      = $true
        Id      = $slug
        Path    = [System.IO.Path]::GetFullPath($outPath)
        Profile = $doc
    }
}

function Import-UsbGpuProfiles {
    <#
    .SYNOPSIS
        Imports UVDATA:\undervolty\profiles\*.uvgpu.json files into <DataRoot>\profiles\gpu\.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$UsbPath,
        $Config = $null,
        [string]$ProfilesDirOverride = ''
    )

    $imported = [System.Collections.Generic.List[object]]::new()
    $errors = [System.Collections.Generic.List[string]]::new()
    $skipped = 0

    if ([string]::IsNullOrWhiteSpace($UsbPath) -or (-not (Test-Path -Path $UsbPath))) {
        return [PSCustomObject]@{
            Ok            = $true
            ImportedCount = 0
            SkippedCount  = 0
            TargetDir     = (Get-GpuProfilesDirectory -Config $Config -ProfilesDirOverride $ProfilesDirOverride)
            Profiles      = @()
            Errors        = @()
        }
    }

    $searchDirs = [System.Collections.Generic.List[string]]::new()
    $resolvedRoot = (Resolve-Path -Path $UsbPath).Path
    foreach ($cand in @(
        (Join-Path $resolvedRoot 'undervolty\profiles'),
        (Join-Path $resolvedRoot 'profiles'),
        $resolvedRoot
    )) {
        if ((Test-Path -Path $cand -PathType Container) -and (-not ($searchDirs -contains $cand))) {
            $searchDirs.Add($cand)
        }
    }

    $sourceFiles = [System.Collections.Generic.List[System.IO.FileInfo]]::new()
    $seenPaths = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($dir in $searchDirs) {
        foreach ($f in @(Get-ChildItem -Path $dir -Filter '*.uvgpu.json' -File -ErrorAction SilentlyContinue | Sort-Object LastWriteTimeUtc -Descending)) {
            if ($seenPaths.Add($f.FullName)) {
                $sourceFiles.Add($f)
            }
        }
    }

    $targetDir = Get-GpuProfilesDirectory -Config $Config -ProfilesDirOverride $ProfilesDirOverride
    if ($sourceFiles.Count -gt 0 -and (-not (Test-Path -Path $targetDir))) {
        New-Item -Path $targetDir -ItemType Directory -Force | Out-Null
    }

    foreach ($sf in $sourceFiles) {
        try {
            $raw = Get-Content -Path $sf.FullName -Raw -ErrorAction Stop
            if ([string]::IsNullOrWhiteSpace($raw)) { $skipped++; continue }
            $parsed = $raw | ConvertFrom-Json -AsHashtable -ErrorAction Stop
            if ($null -eq $parsed -or (-not ($parsed -is [System.Collections.IDictionary]))) {
                $skipped++
                continue
            }

            $schemaVer = if ($parsed.Contains('schemaVersion') -and $null -ne $parsed['schemaVersion']) { [int]$parsed['schemaVersion'] } else { 0 }
            if ($schemaVer -ne 1) {
                $errors.Add("Skipped '$($sf.Name)': unsupported schemaVersion=$schemaVer (expected 1).")
                $skipped++
                continue
            }

            $rawId = if ($parsed.Contains('id') -and $null -ne $parsed['id']) { [string]$parsed['id'] } else { [System.IO.Path]::GetFileNameWithoutExtension($sf.Name) -replace '\.uvgpu$', '' }
            $rawName = if ($parsed.Contains('name') -and $null -ne $parsed['name']) { [string]$parsed['name'] } else { $rawId }
            $slug = ConvertTo-GpuProfileSlug -Name $rawId

            $clean = [ordered]@{
                schemaVersion      = 1
                id                 = $slug
                name               = ConvertTo-SafeGpuString -Text $rawName -MaxLength 96
                savedUtc           = if ($parsed.Contains('savedUtc') -and (-not [string]::IsNullOrWhiteSpace([string]$parsed['savedUtc']))) { [string]$parsed['savedUtc'] } else { [DateTime]::UtcNow.ToString('O') }
                sourcePlatform     = ConvertTo-SafeGpuString -Text ([string]($parsed['sourcePlatform'] ?? 'UndervoltyUSB-Linux')) -MaxLength 48
                goalPreset         = ConvertTo-SafeGpuString -Text ([string]($parsed['goalPreset'] ?? 'SweetSpot')) -MaxLength 32
                gpuVendor          = ConvertTo-SafeGpuString -Text ([string]($parsed['gpuVendor'] ?? 'Unknown')) -MaxLength 32
                gpuName            = ConvertTo-SafeGpuString -Text ([string]($parsed['gpuName'] ?? '')) -MaxLength 120
                pciDeviceId        = ConvertTo-SafeGpuString -Text ([string]($parsed['pciDeviceId'] ?? '')) -MaxLength 32
                driverVersion      = ConvertTo-SafeGpuString -Text ([string]($parsed['driverVersion'] ?? '')) -MaxLength 48
                method             = ConvertTo-SafeGpuString -Text ([string]($parsed['method'] ?? 'probe_only')) -MaxLength 48
                coreClockOffsetMhz = if ($parsed.Contains('coreClockOffsetMhz') -and $null -ne $parsed['coreClockOffsetMhz']) { [int]$parsed['coreClockOffsetMhz'] } else { 0 }
                maxLockedClockMhz  = if ($parsed.Contains('maxLockedClockMhz') -and $null -ne $parsed['maxLockedClockMhz']) { [int]$parsed['maxLockedClockMhz'] } else { $null }
                targetVoltageMv    = if ($parsed.Contains('targetVoltageMv') -and $null -ne $parsed['targetVoltageMv']) { [int]$parsed['targetVoltageMv'] } else { $null }
                memClockOffsetMhz  = if ($parsed.Contains('memClockOffsetMhz') -and $null -ne $parsed['memClockOffsetMhz']) { [int]$parsed['memClockOffsetMhz'] } else { 0 }
                powerLimitWatts    = if ($parsed.Contains('powerLimitWatts') -and $null -ne $parsed['powerLimitWatts']) { [double]$parsed['powerLimitWatts'] } else { $null }
                powerLimitPct      = if ($parsed.Contains('powerLimitPct') -and $null -ne $parsed['powerLimitPct']) { [double]$parsed['powerLimitPct'] } else { $null }
                safetyMarginCoreMhz = if ($parsed.Contains('safetyMarginCoreMhz') -and $null -ne $parsed['safetyMarginCoreMhz']) { [int]$parsed['safetyMarginCoreMhz'] } else { -15 }
                safetyMarginMemMhz  = if ($parsed.Contains('safetyMarginMemMhz') -and $null -ne $parsed['safetyMarginMemMhz']) { [int]$parsed['safetyMarginMemMhz'] } else { -250 }
                capabilities       = if ($parsed.Contains('capabilities') -and $null -ne $parsed['capabilities']) { $parsed['capabilities'] } else { [ordered]@{} }
                baseline           = if ($parsed.Contains('baseline') -and $null -ne $parsed['baseline']) { $parsed['baseline'] } else { [ordered]@{} }
                tuned              = if ($parsed.Contains('tuned') -and $null -ne $parsed['tuned']) { $parsed['tuned'] } else { [ordered]@{} }
                notes              = ConvertTo-SafeGpuString -Text ([string]($parsed['notes'] ?? '')) -MaxLength 240
            }

            $destPath = Join-Path $targetDir "$slug.uvgpu.json"
            Save-GpuJsonAtomic -Path $destPath -Data $clean
            $imported.Add([PSCustomObject]@{
                id                 = $slug
                name               = $clean.name
                sourcePlatform     = $clean.sourcePlatform
                gpuVendor          = $clean.gpuVendor
                gpuName            = $clean.gpuName
                pciDeviceId        = $clean.pciDeviceId
                method             = $clean.method
                coreClockOffsetMhz = $clean.coreClockOffsetMhz
                maxLockedClockMhz  = $clean.maxLockedClockMhz
                memClockOffsetMhz  = $clean.memClockOffsetMhz
                powerLimitWatts    = $clean.powerLimitWatts
                destinationPath    = $destPath
            })
        }
        catch {
            $errors.Add("Failed importing '$($sf.Name)': $($_.Exception.Message)")
            $skipped++
        }
    }

    return [PSCustomObject]@{
        Ok            = ($errors.Count -eq 0)
        ImportedCount = $imported.Count
        SkippedCount  = $skipped
        TargetDir     = $targetDir
        Profiles      = @($imported)
        Errors        = @($errors)
    }
}

function Compare-GpuProfileWithHost {
    <#
    .SYNOPSIS
        Side-by-side comparison of a .uvgpu.json profile (path or hashtable/PSCustomObject) vs live Windows GPU capabilities.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]$Profile,
        $HostCapabilities = $null
    )

    $profObj = $Profile
    if ($Profile -is [string]) {
        if (-not (Test-Path -Path $Profile -PathType Leaf)) {
            throw "GPU profile file not found: '$Profile'"
        }
        $profObj = Get-Content -Path $Profile -Raw | ConvertFrom-Json -AsHashtable
    }

    $hostCaps = if ($null -ne $HostCapabilities) { $HostCapabilities } else { Get-GpuCapabilities }

    $getVal = {
        param($obj, [string]$k, $def = $null)
        if ($null -eq $obj) { return $def }
        if ($obj -is [System.Collections.IDictionary]) {
            if ($obj.Contains($k) -and $null -ne $obj[$k]) { return $obj[$k] }
            return $def
        }
        $p = $obj.PSObject.Properties[$k]
        if ($null -ne $p -and $null -ne $p.Value) { return $p.Value }
        return $def
    }

    $profPciNorm = Normalize-GpuPciId -PciDeviceId ([string](& $getVal $profObj 'pciDeviceId' ''))
    $hostPciNorm = Normalize-GpuPciId -PciDeviceId ([string](& $getVal $hostCaps 'pciDeviceId' ''))
    $profVendor = [string](& $getVal $profObj 'gpuVendor' '')
    $hostVendor = [string](& $getVal $hostCaps 'gpuVendor' '')
    $profName = [string](& $getVal $profObj 'gpuName' '')
    $hostName = [string](& $getVal $hostCaps 'gpuName' '')

    $pciMatches = (-not [string]::IsNullOrWhiteSpace($profPciNorm)) -and (-not [string]::IsNullOrWhiteSpace($hostPciNorm)) -and ($profPciNorm -ieq $hostPciNorm)
    $vendorMatches = (-not [string]::IsNullOrWhiteSpace($profVendor)) -and ($profVendor -ieq $hostVendor)
    $nameMatches = (-not [string]::IsNullOrWhiteSpace($profName)) -and ($profName -ieq $hostName)
    $gpuMatches = $pciMatches -or ($vendorMatches -and $nameMatches)

    $warnings = [System.Collections.Generic.List[string]]::new()
    if (-not $hostCaps.detected) {
        $warnings.Add('No live NVML GPU detected on Windows host.')
    } elseif (-not $gpuMatches) {
        $warnings.Add("GPU mismatch: profile targets '$profName' ($profPciNorm) while host has '$hostName' ($hostPciNorm).")
    }

    $reqCore = [int](& $getVal $profObj 'coreClockOffsetMhz' 0)
    $reqMem = [int](& $getVal $profObj 'memClockOffsetMhz' 0)
    $reqCap = & $getVal $profObj 'maxLockedClockMhz' $null
    $reqPwrW = & $getVal $profObj 'powerLimitWatts' $null

    $coreInRange = $true
    if ($null -ne $hostCaps.coreOffsetMinMhz -and $null -ne $hostCaps.coreOffsetMaxMhz) {
        if ($reqCore -lt [int]$hostCaps.coreOffsetMinMhz -or $reqCore -gt [int]$hostCaps.coreOffsetMaxMhz) {
            $coreInRange = $false
            $warnings.Add("Requested coreClockOffsetMhz ($reqCore) is outside host range [$($hostCaps.coreOffsetMinMhz)..$($hostCaps.coreOffsetMaxMhz)].")
        }
    }

    $memInRange = $true
    if ($null -ne $hostCaps.memOffsetMinMhz -and $null -ne $hostCaps.memOffsetMaxMhz) {
        if ($reqMem -lt [int]$hostCaps.memOffsetMinMhz -or $reqMem -gt [int]$hostCaps.memOffsetMaxMhz) {
            $memInRange = $false
            $warnings.Add("Requested memClockOffsetMhz ($reqMem) is outside host range [$($hostCaps.memOffsetMinMhz)..$($hostCaps.memOffsetMaxMhz)].")
        }
    }

    $powerInRange = $true
    if ($null -ne $reqPwrW -and $null -ne $hostCaps.powerLimitMinW -and $null -ne $hostCaps.powerLimitMaxW) {
        if ([double]$reqPwrW -lt [double]$hostCaps.powerLimitMinW -or [double]$reqPwrW -gt [double]$hostCaps.powerLimitMaxW) {
            $powerInRange = $false
            $warnings.Add("Requested powerLimitWatts ($reqPwrW W) is outside host range [$($hostCaps.powerLimitMinW)..$($hostCaps.powerLimitMaxW) W].")
        }
    }

    $compatible = [bool]($hostCaps.detected -and $gpuMatches -and $hostCaps.vfUndervoltSupported -and $coreInRange -and $memInRange -and $powerInRange)

    return [PSCustomObject]@{
        Compatible         = $compatible
        GpuMatches         = $gpuMatches
        PciMatches         = $pciMatches
        CoreOffsetInRange  = $coreInRange
        MemOffsetInRange   = $memInRange
        PowerLimitInRange  = $powerInRange
        ProfileSummary     = [ordered]@{
            id                 = [string](& $getVal $profObj 'id' '')
            name               = [string](& $getVal $profObj 'name' '')
            sourcePlatform     = [string](& $getVal $profObj 'sourcePlatform' '')
            gpuName            = $profName
            pciVendorDevice    = $profPciNorm
            method             = [string](& $getVal $profObj 'method' '')
            coreClockOffsetMhz = $reqCore
            maxLockedClockMhz  = $reqCap
            memClockOffsetMhz  = $reqMem
            powerLimitWatts    = $reqPwrW
        }
        HostSummary        = [ordered]@{
            detected                   = [bool]$hostCaps.detected
            gpuName                    = $hostName
            pciVendorDevice            = $hostPciNorm
            driverVersion              = [string]$hostCaps.driverVersion
            method                     = [string]$hostCaps.method
            vfUndervoltSupported       = [bool]$hostCaps.vfUndervoltSupported
            coreOffsetRangeMhz         = $hostCaps.coreOffsetRangeMhz
            memOffsetRangeMhz          = $hostCaps.memOffsetRangeMhz
            powerLimitRangeW           = $hostCaps.powerLimitRangeW
            powerLimitDefaultW         = $hostCaps.powerLimitDefaultW
            currentCoreClockOffsetMhz  = $hostCaps.coreClockOffsetMhz
            currentMemClockOffsetMhz   = $hostCaps.memClockOffsetMhz
            currentPowerLimitW         = $hostCaps.powerLimitWatts
        }
        Warnings           = @($warnings)
    }
}

function Reset-GpuToStock {
    <#
    .SYNOPSIS
        Resets NVIDIA GPU core/memory clock offsets, locked clocks, and power limit to factory defaults.
        Defaults to safe dry-run unless -Live is explicitly passed.
    #>
    [CmdletBinding()]
    param(
        [int]$DeviceIndex = 0,
        [switch]$Live
    )

    $caps = Get-GpuCapabilities -DeviceIndex $DeviceIndex
    $steps = [System.Collections.Generic.List[string]]::new()
    $steps.Add('Reset core clock offset to 0 MHz')
    $steps.Add('Reset memory clock offset to 0 MHz')
    $steps.Add('Reset GPU locked clocks (nvmlDeviceResetGpuLockedClocks)')
    if ($null -ne $caps.powerLimitDefaultW) {
        $steps.Add("Restore default power limit ($($caps.powerLimitDefaultW) W)")
    }

    if (-not $Live) {
        return [PSCustomObject]@{
            Ok      = $true
            DryRun  = $true
            Applied = $false
            GpuName = $caps.gpuName
            Steps   = @($steps)
        }
    }

    if (-not (Test-GpuElevation)) {
        throw 'Reset-GpuToStock -Live requires an elevated Administrator PowerShell session.'
    }
    if (-not $caps.detected) {
        throw "Cannot reset GPU: $($caps.error)"
    }

    $inited = $false
    $errors = [System.Collections.Generic.List[string]]::new()
    try {
        $initRc = [Undervolty.Gpu.NvmlNative]::Init()
        if ($initRc -ne 0) { throw "nvmlInit_v2 failed (rc=$initRc)." }
        $inited = $true

        [IntPtr]$dev = [IntPtr]::Zero
        $hRc = [Undervolty.Gpu.NvmlNative]::GetHandleByIndex([uint32]$DeviceIndex, [ref]$dev)
        if ($hRc -ne 0 -or $dev -eq [IntPtr]::Zero) { throw "nvmlDeviceGetHandleByIndex_v2 failed (rc=$hRc)." }

        # Safety ordering on reset: ALWAYS zero Core & Mem V/F offsets BEFORE unlocking
        # boost clocks so the GPU never momentarily spikes uncapped at a high +MHz offset!
        if ($caps.nvmlClockOffsetV1Supported) {
            $rcCore = [Undervolty.Gpu.NvmlNative]::SetClockOffsets($dev, [Undervolty.Gpu.NvmlNative]::ClockTypeGraphics, [Undervolty.Gpu.NvmlNative]::Pstate0, 0)
            if ($rcCore -ne 0) { $errors.Add("SetClockOffsets(Core, 0) rc=$rcCore") }
            $rcMem = [Undervolty.Gpu.NvmlNative]::SetClockOffsets($dev, [Undervolty.Gpu.NvmlNative]::ClockTypeMem, [Undervolty.Gpu.NvmlNative]::Pstate0, 0)
            if ($rcMem -ne 0 -and $rcMem -ne 3) { $errors.Add("SetClockOffsets(Mem, 0) rc=$rcMem") }
        } elseif ($caps.legacyVfOffsetSupported) {
            $rcCore = [Undervolty.Gpu.NvmlNative]::SetLegacyGpcVfOffset($dev, 0)
            if ($rcCore -ne 0) { $errors.Add("SetLegacyGpcVfOffset(0) rc=$rcCore") }
            $rcMem = [Undervolty.Gpu.NvmlNative]::SetLegacyMemVfOffset($dev, 0)
            if ($rcMem -ne 0 -and $rcMem -ne 3) { $errors.Add("SetLegacyMemVfOffset(0) rc=$rcMem") }
        }

        $rcResetLock = [Undervolty.Gpu.NvmlNative]::ResetGpuLockedClocks($dev)
        if ($rcResetLock -ne 0 -and $rcResetLock -ne 3) { $errors.Add("ResetGpuLockedClocks rc=$rcResetLock") }

        if ($null -ne $caps.powerLimitDefaultW -and [double]$caps.powerLimitDefaultW -gt 0) {
            [uint32]$defMw = [uint32][Math]::Round([double]$caps.powerLimitDefaultW * 1000.0)
            $rcPwr = [Undervolty.Gpu.NvmlNative]::SetPowerManagementLimitMw($dev, $defMw)
            if ($rcPwr -ne 0 -and $rcPwr -ne 3) { $errors.Add("SetPowerManagementLimit($defMw mW) rc=$rcPwr") }
        }

        return [PSCustomObject]@{
            Ok      = ($errors.Count -eq 0)
            DryRun  = $false
            Applied = ($errors.Count -eq 0)
            GpuName = $caps.gpuName
            Steps   = @($steps)
            Errors  = @($errors)
        }
    }
    finally {
        if ($inited) {
            try { [void][Undervolty.Gpu.NvmlNative]::Shutdown() } catch {}
        }
    }
}

function Apply-GpuUndervoltProfile {
    <#
    .SYNOPSIS
        Plans or applies a GPU V/F undervolt profile (+CoreClockOffsetMHz + MaxLockedClockMhz cap + optional Mem/Power).
        Defaults to a safe read-only DRY-RUN plan; requires explicit -Live switch AND Administrator elevation to touch hardware.
        Automatically rolls back to stock on any NVML error.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]$Profile,
        [int]$DeviceIndex = 0,
        [switch]$Live,
        [switch]$ForceGpuMismatch
    )

    $profObj = $Profile
    if ($Profile -is [string]) {
        if (-not (Test-Path -Path $Profile -PathType Leaf)) {
            throw "GPU profile file not found: '$Profile'"
        }
        $profObj = Get-Content -Path $Profile -Raw | ConvertFrom-Json -AsHashtable
    }

    $caps = Get-GpuCapabilities -DeviceIndex $DeviceIndex
    $cmp = Compare-GpuProfileWithHost -Profile $profObj -HostCapabilities $caps

    $reqCore = [int]$cmp.ProfileSummary.coreClockOffsetMhz
    $reqMem = [int]$cmp.ProfileSummary.memClockOffsetMhz
    $reqCap = $cmp.ProfileSummary.maxLockedClockMhz
    $reqPwrW = $cmp.ProfileSummary.powerLimitWatts

    $plan = [System.Collections.Generic.List[string]]::new()
    if ($caps.nvmlClockOffsetV1Supported) {
        $plan.Add("nvmlDeviceSetClockOffsets(v1 0x01000018, Graphics, P0, offset=${reqCore} MHz)")
        if ($reqMem -ne 0) {
            $plan.Add("nvmlDeviceSetClockOffsets(v1 0x01000018, Memory, P0, offset=${reqMem} MHz)")
        }
    } elseif ($caps.legacyVfOffsetSupported) {
        $plan.Add("nvmlDeviceSetGpcClkVfOffset(offset=${reqCore} MHz)")
        if ($reqMem -ne 0) {
            $plan.Add("nvmlDeviceSetMemClkVfOffset(offset=${reqMem} MHz)")
        }
    } else {
        $plan.Add("Probe-only GPU: cannot apply NVML V/F offset on this host.")
    }

    if ($null -ne $reqCap -and [int]$reqCap -gt 0) {
        $plan.Add("nvmlDeviceSetGpuLockedClocks(min=210 MHz, max=${reqCap} MHz) [V/F undervolt ceiling cap]")
    } else {
        $plan.Add("nvmlDeviceResetGpuLockedClocks() [no ceiling cap]")
    }

    if ($null -ne $reqPwrW -and [double]$reqPwrW -gt 0) {
        $mw = [int][Math]::Round([double]$reqPwrW * 1000.0)
        $plan.Add("nvmlDeviceSetPowerManagementLimit(${mw} mW / ${reqPwrW} W)")
    }

    if (-not $Live) {
        return [PSCustomObject]@{
            Ok         = ($cmp.Compatible -or $ForceGpuMismatch)
            DryRun     = $true
            Applied    = $false
            RolledBack = $false
            Method     = $caps.method
            Plan       = @($plan)
            Comparison = $cmp
            Warnings   = $cmp.Warnings
        }
    }

    if (-not (Test-GpuElevation)) {
        throw 'Apply-GpuUndervoltProfile -Live requires an elevated Administrator PowerShell session.'
    }
    if (-not $caps.detected -or (-not $caps.vfUndervoltSupported)) {
        throw "Live GPU undervolt unsupported on this host (detected=$($caps.detected), vfUndervoltSupported=$($caps.vfUndervoltSupported))."
    }
    if ((-not $cmp.GpuMatches) -and (-not $ForceGpuMismatch)) {
        throw "Refusing to apply GPU profile to mismatched hardware ($($cmp.Warnings -join '; ')). Pass -ForceGpuMismatch to override."
    }
    if ((-not $cmp.CoreOffsetInRange) -or (-not $cmp.MemOffsetInRange) -or (-not $cmp.PowerLimitInRange)) {
        throw "Refusing to apply out-of-range GPU profile parameters: $($cmp.Warnings -join '; ')"
    }

    $inited = $false
    $rolledBack = $false
    try {
        $initRc = [Undervolty.Gpu.NvmlNative]::Init()
        if ($initRc -ne 0) { throw "nvmlInit_v2 failed (rc=$initRc)." }
        $inited = $true

        [IntPtr]$dev = [IntPtr]::Zero
        $hRc = [Undervolty.Gpu.NvmlNative]::GetHandleByIndex([uint32]$DeviceIndex, [ref]$dev)
        if ($hRc -ne 0 -or $dev -eq [IntPtr]::Zero) { throw "nvmlDeviceGetHandleByIndex_v2 failed (rc=$hRc)." }

        # Safety ordering:
        #   - When CAPPING ($reqCap > 0): apply ceiling cap BEFORE shifting V/F curve up so peak boost never overshoots.
        #   - When UNCAPPING: write new Core/Mem offsets FIRST so any prior high V/F offset is cleared BEFORE unlocking clocks!
        $hasCap = ($null -ne $reqCap -and [int]$reqCap -gt 0)
        if ($hasCap) {
            $rcCap = [Undervolty.Gpu.NvmlNative]::SetGpuLockedClocks($dev, 210u, [uint32]$reqCap)
            if ($rcCap -ne 0) { throw "nvmlDeviceSetGpuLockedClocks(210, $reqCap) failed (rc=$rcCap)." }
        }

        if ($caps.nvmlClockOffsetV1Supported) {
            $rcCore = [Undervolty.Gpu.NvmlNative]::SetClockOffsets($dev, [Undervolty.Gpu.NvmlNative]::ClockTypeGraphics, [Undervolty.Gpu.NvmlNative]::Pstate0, $reqCore)
            if ($rcCore -ne 0) { throw "nvmlDeviceSetClockOffsets(Core, $reqCore) failed (rc=$rcCore)." }
            $rcMem = [Undervolty.Gpu.NvmlNative]::SetClockOffsets($dev, [Undervolty.Gpu.NvmlNative]::ClockTypeMem, [Undervolty.Gpu.NvmlNative]::Pstate0, $reqMem)
            if ($rcMem -ne 0 -and $rcMem -ne 3) { throw "nvmlDeviceSetClockOffsets(Mem, $reqMem) failed (rc=$rcMem)." }
        } else {
            $rcCore = [Undervolty.Gpu.NvmlNative]::SetLegacyGpcVfOffset($dev, $reqCore)
            if ($rcCore -ne 0) { throw "nvmlDeviceSetGpcClkVfOffset($reqCore) failed (rc=$rcCore)." }
            $rcMem = [Undervolty.Gpu.NvmlNative]::SetLegacyMemVfOffset($dev, $reqMem)
            if ($rcMem -ne 0 -and $rcMem -ne 3) { throw "nvmlDeviceSetMemClkVfOffset($reqMem) failed (rc=$rcMem)." }
        }

        if (-not $hasCap) {
            $rcUnlock = [Undervolty.Gpu.NvmlNative]::ResetGpuLockedClocks($dev)
            if ($rcUnlock -ne 0 -and $rcUnlock -ne 3) { throw "nvmlDeviceResetGpuLockedClocks() failed (rc=$rcUnlock)." }
        }

        if ($null -ne $reqPwrW -and [double]$reqPwrW -gt 0) {
            [uint32]$mw = [uint32][Math]::Round([double]$reqPwrW * 1000.0)
            $rcPwr = [Undervolty.Gpu.NvmlNative]::SetPowerManagementLimitMw($dev, $mw)
            if ($rcPwr -ne 0) { throw "nvmlDeviceSetPowerManagementLimit($mw mW) failed (rc=$rcPwr)." }
        }

        return [PSCustomObject]@{
            Ok         = $true
            DryRun     = $false
            Applied    = $true
            RolledBack = $false
            Method     = $caps.method
            Plan       = @($plan)
            Comparison = $cmp
            Warnings   = @()
        }
    }
    catch {
        $origErr = $_.Exception.Message
        if ($inited) {
            try { [void][Undervolty.Gpu.NvmlNative]::Shutdown(); $inited = $false } catch {}
        }
        try {
            $rb = Reset-GpuToStock -DeviceIndex $DeviceIndex -Live
            $rolledBack = [bool]$rb.Applied
        } catch {}
        throw "Live GPU undervolt failed ($origErr); stock rollback attempted (rolledBack=$rolledBack)."
    }
    finally {
        if ($inited) {
            try { [void][Undervolty.Gpu.NvmlNative]::Shutdown() } catch {}
        }
    }
}

function Resolve-UndervoltyGpuExePath {
    param([string]$RepoRoot = '')
    $roots = [System.Collections.Generic.List[string]]::new()
    if (-not [string]::IsNullOrWhiteSpace($RepoRoot)) { $roots.Add($RepoRoot) }
    try {
        $parentRoot = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
        if (-not ($roots -contains $parentRoot)) { $roots.Add($parentRoot) }
    } catch {}
    foreach ($r in $roots) {
        foreach ($rel in @('bin\Undervolty\Undervolty.exe', 'src\UndervoltyApp\bin\Release\net48\Undervolty.exe')) {
            $cand = Join-Path $r $rel
            if (Test-Path -Path $cand -PathType Leaf) { return $cand }
        }
    }
    return ''
}

function Read-GpuJsonShared {
    param([Parameter(Mandatory)][string]$Path)
    if ([string]::IsNullOrWhiteSpace($Path) -or (-not (Test-Path -Path $Path -PathType Leaf))) { return $null }
    if (Get-Command Read-JsonShared -ErrorAction SilentlyContinue) {
        return (Read-JsonShared -Path $Path -AsHashtable)
    }
    try {
        $raw = Get-Content -Path $Path -Raw -ErrorAction Stop
        if ([string]::IsNullOrWhiteSpace($raw)) { return $null }
        return ($raw | ConvertFrom-Json -AsHashtable -ErrorAction Stop)
    } catch {
        return $null
    }
}

function Get-GpuDiscoveryState {
    param(
        $Config = $null,
        [string]$StateDirOverride = ''
    )
    $stateDir = if (-not [string]::IsNullOrWhiteSpace($StateDirOverride)) {
        $StateDirOverride
    } elseif ($null -ne $Config -and $null -ne $Config.Paths -and (-not [string]::IsNullOrWhiteSpace([string]$Config.Paths.StateDir))) {
        [string]$Config.Paths.StateDir
    } else {
        $dr = if (Get-Command Get-DataRoot -ErrorAction SilentlyContinue) { Get-DataRoot } else { Join-Path $env:LOCALAPPDATA 'Undervolty' }
        Join-Path $dr 'state'
    }
    $path = Join-Path $stateDir 'gpu_state.json'
    $st = Read-GpuJsonShared -Path $path
    if ($null -eq $st -or (-not ($st -is [System.Collections.IDictionary]))) {
        return [ordered]@{
            schemaVersion       = 1
            status              = 'IDLE'
            isSimulated         = $false
            goalPreset          = 'SweetSpot'
            tuneProfile         = 'Standard'
            phaseIndex          = 0
            totalPhases         = 5
            currentPhase        = 'Idle'
            percentComplete     = 0.0
            stageLabel          = 'Ready — select goal preset and click Start GPU Finder'
            tdrRecoveryCount    = 0
            safetyMarginCoreMhz = -15
            safetyMarginMemMhz  = -250
            baseline            = [ordered]@{}
            tuned               = [ordered]@{}
            discovered          = [ordered]@{ coreClockOffsetMhz = 0; maxLockedClockMhz = $null; memClockOffsetMhz = 0; powerLimitWatts = $null }
            recommended         = [ordered]@{ coreClockOffsetMhz = 0; maxLockedClockMhz = $null; memClockOffsetMhz = 0; powerLimitWatts = $null }
            delta               = [ordered]@{ voltageDeltaMv = 0.0; powerDeltaWatts = 0.0; powerDeltaPct = 0.0; tempDeltaC = 0.0; perfDeltaPct = 0.0; clockDeltaMhz = 0; vramBandwidthDeltaPct = 0.0 }
            steps               = @()
        }
    }
    # Reconcile dead/reused worker PID cleanly (verify process name == Undervolty to avoid Windows PID reuse false positives)
    if (([string]$st['status']) -ieq 'RUNNING' -and (-not [bool]$st['isSimulated'])) {
        $alive = $false
        [int]$wpid = 0
        if ($null -ne $st['workerPid'] -and [int]::TryParse([string]$st['workerPid'], [ref]$wpid) -and ($wpid -gt 0)) {
            $proc = Get-Process -Id $wpid -ErrorAction SilentlyContinue
            if ($null -ne $proc -and ($proc.ProcessName -ieq 'Undervolty')) {
                $alive = $true
            }
        }
        if (-not $alive) {
            $guard = Read-GpuJsonShared -Path (Join-Path $stateDir 'gpu_precommit_guard.json')
            if ($null -ne $guard -and ($guard -is [System.Collections.IDictionary]) -and ([string]$guard['status']) -ieq 'ARMED') {
                $st['status'] = 'ABORTED'
                $st['abortReason'] = 'Previous GPU discovery ended abruptly while a V/F commit guard was armed — GPU safe at stock.'
                $st['stageLabel'] = $st['abortReason']
            } else {
                $st['status'] = 'STOPPED'
                $st['stageLabel'] = 'Previous GPU discovery worker exited — GPU safe.'
            }
        }
    }
    return $st
}

function Get-GpuBootAutoApplyStatus {
    param(
        $Config = $null,
        [string]$StateDirOverride = ''
    )
    $stateDir = if (-not [string]::IsNullOrWhiteSpace($StateDirOverride)) {
        $StateDirOverride
    } elseif ($null -ne $Config -and $null -ne $Config.Paths -and (-not [string]::IsNullOrWhiteSpace([string]$Config.Paths.StateDir))) {
        [string]$Config.Paths.StateDir
    } else {
        $dr = if (Get-Command Get-DataRoot -ErrorAction SilentlyContinue) { Get-DataRoot } else { Join-Path $env:LOCALAPPDATA 'Undervolty' }
        Join-Path $dr 'state'
    }
    $meta = Read-GpuJsonShared -Path (Join-Path $stateDir 'gpu_boot_auto_apply.json')
    $guard = Read-GpuJsonShared -Path (Join-Path $stateDir 'gpu_precommit_guard.json')
    $guardIsDict = ($null -ne $guard -and ($guard -is [System.Collections.IDictionary]))
    if ($null -eq $meta -or (-not ($meta -is [System.Collections.IDictionary]))) {
        return [ordered]@{
            exists             = $false
            enabled            = $false
            status             = 'NOT_INSTALLED'
            profileName        = ''
            goalPreset         = 'SweetSpot'
            coreClockOffsetMhz = 0
            maxLockedClockMhz  = $null
            memClockOffsetMhz  = 0
            powerLimitWatts    = $null
            guardStatus        = if ($guardIsDict) { [string]$guard['status'] } else { 'CLEAR' }
            abortReason        = ''
        }
    }
    $meta['exists'] = $true
    $meta['guardStatus'] = if ($guardIsDict) { [string]$guard['status'] } else { [string]($meta['lastGuardStatus'] ?? 'CLEAR') }
    return $meta
}

function Get-SavedGpuProfiles {
    param(
        $Config = $null,
        [string]$ProfilesDirOverride = ''
    )
    $dir = Get-GpuProfilesDirectory -Config $Config -ProfilesDirOverride $ProfilesDirOverride
    if ([string]::IsNullOrWhiteSpace($dir) -or (-not (Test-Path -Path $dir -PathType Container))) { return @() }
    $items = [System.Collections.Generic.List[object]]::new()
    foreach ($f in @(Get-ChildItem -Path $dir -Filter '*.uvgpu.json' -File -ErrorAction SilentlyContinue | Sort-Object LastWriteTimeUtc -Descending)) {
        $p = Read-GpuJsonShared -Path $f.FullName
        [int]$sv = 0
        if ($null -ne $p -and ($p -is [System.Collections.IDictionary]) -and $null -ne $p['schemaVersion'] -and [int]::TryParse([string]$p['schemaVersion'], [ref]$sv) -and $sv -eq 1) {
            $p['filePath'] = $f.FullName
            $items.Add($p)
        }
    }
    return @($items)
}

function Get-GpuSmartSwitcherState {
    param(
        $Config = $null,
        [string]$StateDirOverride = ''
    )
    $stateDir = if (-not [string]::IsNullOrWhiteSpace($StateDirOverride)) {
        $StateDirOverride
    } elseif ($null -ne $Config -and $null -ne $Config.Paths -and (-not [string]::IsNullOrWhiteSpace([string]$Config.Paths.StateDir))) {
        [string]$Config.Paths.StateDir
    } else {
        $dr = if (Get-Command Get-DataRoot -ErrorAction SilentlyContinue) { Get-DataRoot } else { Join-Path $env:LOCALAPPDATA 'Undervolty' }
        Join-Path $dr 'state'
    }

    $cfgRaw = Read-GpuJsonShared -Path (Join-Path $stateDir 'gpu_smart_switcher_config.json')
    $stRaw = Read-GpuJsonShared -Path (Join-Path $stateDir 'gpu_smart_switcher_status.json')
    $cfgOk = ($null -ne $cfgRaw -and ($cfgRaw -is [System.Collections.IDictionary]))
    $stOk = ($null -ne $stRaw -and ($stRaw -is [System.Collections.IDictionary]))

    $enabled = if ($cfgOk -and $null -ne $cfgRaw['enabled']) { [bool]$cfgRaw['enabled'] } else { $false }
    $taskInstalled = if ($cfgOk -and $null -ne $cfgRaw['taskInstalled']) { [bool]$cfgRaw['taskInstalled'] } else { $false }
    $quietId = if ($cfgOk -and $null -ne $cfgRaw['quietProfileId']) { [string]$cfgRaw['quietProfileId'] } else { '' }
    $sweetId = if ($cfgOk -and $null -ne $cfgRaw['sweetSpotProfileId']) { [string]$cfgRaw['sweetSpotProfileId'] } else { '' }
    $maxId = if ($cfgOk -and $null -ne $cfgRaw['maxFpsProfileId']) { [string]$cfgRaw['maxFpsProfileId'] } else { '' }
    $upHold = if ($cfgOk -and $null -ne $cfgRaw['upshiftHoldSeconds']) { [int]$cfgRaw['upshiftHoldSeconds'] } else { 8 }
    $downHold = if ($cfgOk -and $null -ne $cfgRaw['downshiftHoldSeconds']) { [int]$cfgRaw['downshiftHoldSeconds'] } else { 40 }

    $rules = [System.Collections.Generic.List[object]]::new()
    if ($cfgOk -and $null -ne $cfgRaw['appRules'] -and ($cfgRaw['appRules'] -is [System.Collections.IEnumerable]) -and (-not ($cfgRaw['appRules'] -is [string]))) {
        foreach ($r in $cfgRaw['appRules']) {
            if ($r -is [System.Collections.IDictionary]) {
                $exe = ([string]($r['exeName'] ?? '')).Trim()
                if ($exe -match '^[A-Za-z0-9._\- ()]{1,80}\.exe$' -and $exe -notmatch '\.\.') {
                    $tier = [string]($r['targetTier'] ?? 'SweetSpot')
                    if (@('Quiet', 'SweetSpot', 'MaxFps', 'Stock') -notcontains $tier) { $tier = 'SweetSpot' }
                    $rules.Add([ordered]@{ exeName = $exe; targetTier = $tier })
                }
            }
        }
    }

    $daemonPid = 0
    $daemonAlive = $false
    if ($stOk -and $null -ne $stRaw['daemonPid'] -and [int]::TryParse([string]$stRaw['daemonPid'], [ref]$daemonPid) -and $daemonPid -gt 0) {
        $proc = Get-Process -Id $daemonPid -ErrorAction SilentlyContinue
        if ($null -ne $proc -and ($proc.ProcessName -ieq 'Undervolty')) {
            $daemonAlive = $true
        }
    }

    $statusStr = if ($stOk -and (-not [string]::IsNullOrWhiteSpace([string]$stRaw['status']))) { [string]$stRaw['status'] } else { if ($enabled) { 'STANDBY' } else { 'DISABLED' } }
    if (-not $daemonAlive -and ($statusStr -ieq 'ACTIVE' -or $statusStr -ieq 'PAUSED_DISCOVERY')) {
        $statusStr = if ($enabled) { 'STANDBY' } else { 'DISABLED' }
    }

    $events = [System.Collections.Generic.List[string]]::new()
    if ($stOk -and $null -ne $stRaw['recentEvents'] -and ($stRaw['recentEvents'] -is [System.Collections.IEnumerable]) -and (-not ($stRaw['recentEvents'] -is [string]))) {
        foreach ($ev in $stRaw['recentEvents']) {
            $s = [string]$ev
            if (-not [string]::IsNullOrWhiteSpace($s)) { $events.Add($s) }
        }
    }

    return [ordered]@{
        schemaVersion          = 1
        enabled                = $enabled
        taskInstalled          = $taskInstalled
        daemonAlive            = $daemonAlive
        status                 = $statusStr
        activeTier             = if ($stOk -and $null -ne $stRaw['activeTier']) { [string]$stRaw['activeTier'] } else { '' }
        activeProfileId        = if ($stOk -and $null -ne $stRaw['activeProfileId']) { [string]$stRaw['activeProfileId'] } else { '' }
        activeProfileName      = if ($stOk -and $null -ne $stRaw['activeProfileName']) { [string]$stRaw['activeProfileName'] } else { '' }
        regimeReason           = if ($stOk -and (-not [string]::IsNullOrWhiteSpace([string]$stRaw['regimeReason']))) { [string]$stRaw['regimeReason'] } else { 'Smart Auto-Pilot is off' }
        foregroundExe          = if ($stOk -and $null -ne $stRaw['foregroundExe']) { [string]$stRaw['foregroundExe'] } else { '' }
        detectedAiExe          = if ($stOk -and $null -ne $stRaw['detectedAiExe']) { [string]$stRaw['detectedAiExe'] } else { '' }
        gpuUtilPct             = if ($stOk -and $null -ne $stRaw['gpuUtilPct']) { [int]$stRaw['gpuUtilPct'] } else { 0 }
        memUtilPct             = if ($stOk -and $null -ne $stRaw['memUtilPct']) { [int]$stRaw['memUtilPct'] } else { 0 }
        normalizedGpuDemandPct = if ($stOk -and $null -ne $stRaw['normalizedGpuDemandPct']) { [double]$stRaw['normalizedGpuDemandPct'] } else { 0.0 }
        cpuTotalPct            = if ($stOk -and $null -ne $stRaw['cpuTotalPct']) { [double]$stRaw['cpuTotalPct'] } else { 0.0 }
        cpuTop4Pct             = if ($stOk -and $null -ne $stRaw['cpuTop4Pct']) { [double]$stRaw['cpuTop4Pct'] } else { 0.0 }
        liveCoreClockMhz       = if ($stOk -and $null -ne $stRaw['liveCoreClockMhz']) { [int]$stRaw['liveCoreClockMhz'] } else { 0 }
        livePowerWatts         = if ($stOk -and $null -ne $stRaw['livePowerWatts']) { [double]$stRaw['livePowerWatts'] } else { 0.0 }
        liveTempC              = if ($stOk -and $null -ne $stRaw['liveTempC']) { [int]$stRaw['liveTempC'] } else { 0 }
        pstate                 = if ($stOk -and $null -ne $stRaw['pstate']) { [int]$stRaw['pstate'] } else { 8 }
        switchCount            = if ($stOk -and $null -ne $stRaw['switchCount']) { [int]$stRaw['switchCount'] } else { 0 }
        quietProfileId         = $quietId
        sweetSpotProfileId     = $sweetId
        maxFpsProfileId        = $maxId
        upshiftHoldSeconds     = $upHold
        downshiftHoldSeconds   = $downHold
        appRules               = $rules.ToArray()
        recentEvents           = $events.ToArray()
        lastSwitchUtc          = if ($stOk -and $null -ne $stRaw['lastSwitchUtc']) { [string]$stRaw['lastSwitchUtc'] } else { '' }
        updatedUtc             = if ($stOk -and $null -ne $stRaw['updatedUtc']) { [string]$stRaw['updatedUtc'] } else { '' }
    }
}
