using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.Linq;
using System.Numerics;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using System.Runtime.Intrinsics.X86;
using System.Security.Principal;
using System.Text.Json;
using System.Text.Json.Serialization;
using System.Threading;
using ZenStates.Core;
using ZenStates.Core.Drivers;
using ZenStates.Core.Hardware;
using ZenStates.Core.Hardware.Apob;
using ZenStates.Core.OHWM;
using ZenStates.Core.PawnIo;

namespace Undervolty.SmuCtl;

internal static class Program
{
    private static readonly JsonSerializerOptions JsonOpts = new()
    {
        WriteIndented = true,
        DefaultIgnoreCondition = JsonIgnoreCondition.Never,
        PropertyNamingPolicy = JsonNamingPolicy.CamelCase
    };

    [DllImport("kernel32.dll")]
    private static extern UIntPtr SetThreadAffinityMask(IntPtr hThread, UIntPtr dwThreadAffinityMask);

    [DllImport("kernel32.dll")]
    private static extern IntPtr GetCurrentThread();

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool QueryThreadCycleTime(IntPtr ThreadHandle, out ulong CycleTime);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool GetLogicalProcessorInformationEx(
        int relationshipType,
        IntPtr buffer,
        ref uint returnedLength);

    [DllImport("kernel32.dll")]
    private static extern ushort GetActiveProcessorGroupCount();

    [DllImport("kernel32.dll")]
    private static extern uint GetActiveProcessorCount(ushort groupNumber);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool SetThreadGroupAffinity(
        IntPtr hThread,
        ref GROUP_AFFINITY groupAffinity,
        out GROUP_AFFINITY previousGroupAffinity);

    [StructLayout(LayoutKind.Sequential)]
    private struct GROUP_AFFINITY
    {
        public UIntPtr Mask;
        public ushort Group;
        public ushort Reserved0;
        public ushort Reserved1;
        public ushort Reserved2;
    }

    private const int JobObjectExtendedLimitInformation = 9;
    private const uint JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE = 0x00002000;

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern IntPtr CreateJobObject(IntPtr lpJobAttributes, string? lpName);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool SetInformationJobObject(
        IntPtr hJob,
        int jobObjectInfoClass,
        ref JOBOBJECT_EXTENDED_LIMIT_INFORMATION lpJobObjectInfo,
        uint cbJobObjectInfoLength);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool AssignProcessToJobObject(IntPtr hJob, IntPtr hProcess);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool CloseHandle(IntPtr hObject);

    private const uint PROCESS_SYNCHRONIZE = 0x00100000;
    private const uint WAIT_OBJECT_0 = 0x00000000;

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern IntPtr OpenProcess(uint dwDesiredAccess, bool bInheritHandle, int dwProcessId);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern uint WaitForSingleObject(IntPtr hHandle, uint dwMilliseconds);

    private sealed class NativeNonOwningWaitHandle : WaitHandle
    {
        public NativeNonOwningWaitHandle(IntPtr nativeHandle)
        {
            SafeWaitHandle = new Microsoft.Win32.SafeHandles.SafeWaitHandle(nativeHandle, ownsHandle: false);
        }
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct JOBOBJECT_BASIC_LIMIT_INFORMATION
    {
        public long PerProcessUserTimeLimit;
        public long PerJobUserTimeLimit;
        public uint LimitFlags;
        public UIntPtr MinimumWorkingSetSize;
        public UIntPtr MaximumWorkingSetSize;
        public uint ActiveProcessLimit;
        public UIntPtr Affinity;
        public uint PriorityClass;
        public uint SchedulingClass;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct IO_COUNTERS
    {
        public ulong ReadOperationCount;
        public ulong WriteOperationCount;
        public ulong OtherOperationCount;
        public ulong ReadTransferCount;
        public ulong WriteTransferCount;
        public ulong OtherTransferCount;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct JOBOBJECT_EXTENDED_LIMIT_INFORMATION
    {
        public JOBOBJECT_BASIC_LIMIT_INFORMATION BasicLimitInformation;
        public IO_COUNTERS IoInfo;
        public UIntPtr ProcessMemoryLimit;
        public UIntPtr JobMemoryLimit;
        public UIntPtr PeakProcessMemoryUsed;
        public UIntPtr PeakJobMemoryUsed;
    }

    private const uint ERROR_SUCCESS = 0x00000000;
    private const uint PDH_CSTATUS_VALID_DATA = 0x00000000;
    private const uint PDH_CSTATUS_NEW_DATA = 0x00000001;
    private const uint PDH_FMT_DOUBLE = 0x00000200;
    private const uint PDH_FMT_NOCAP100 = 0x00008000;

    [StructLayout(LayoutKind.Explicit, Size = 16)]
    private struct PDH_FMT_COUNTERVALUE
    {
        [FieldOffset(0)] public uint CStatus;
        [FieldOffset(8)] public double DoubleValue;
    }

    [DllImport("pdh.dll", CharSet = CharSet.Unicode)]
    private static extern uint PdhOpenQueryW(
        string? szDataSource,
        IntPtr dwUserData,
        out IntPtr phQuery);

    [DllImport("pdh.dll", CharSet = CharSet.Unicode)]
    private static extern uint PdhAddEnglishCounterW(
        IntPtr hQuery,
        string szFullCounterPath,
        IntPtr dwUserData,
        out IntPtr phCounter);

    [DllImport("pdh.dll")]
    private static extern uint PdhCollectQueryData(IntPtr hQuery);

    [DllImport("pdh.dll")]
    private static extern uint PdhGetFormattedCounterValue(
        IntPtr hCounter,
        uint dwFormat,
        out uint lpdwType,
        out PDH_FMT_COUNTERVALUE pValue);

    [DllImport("pdh.dll")]
    private static extern uint PdhCloseQuery(IntPtr hQuery);

    private sealed record CoreDescriptor(
        int LogicalCore,
        int PhysicalSlot,
        int Ccd,
        int Ccx,
        int[] OsThreads,
        int[] ApicIds,
        uint CppcPerfRank
    );

    public static int Main(string[] args)
    {
        if (args.Length == 0 || args[0] is "-h" or "--help" or "help")
        {
            PrintUsage();
            return 0;
        }

        string cmd = args[0].Trim().ToLowerInvariant();
        var opts = ParseOptions(args.Skip(1).ToArray());

        // Commands that do NOT need PawnIO / Administrator privileges
        if (cmd is "pulse" or "bench" or "run-pinned" or "hold-c0")
        {
            try
            {
                return cmd switch
                {
                    "pulse" => RunPulse(opts),
                    "bench" => RunMicroBench(opts),
                    "run-pinned" => RunPinnedChild(args.Skip(1).ToArray()),
                    "hold-c0" => RunHoldC0(opts),
                    _ => UnknownCommand(cmd)
                };
            }
            catch (Exception ex)
            {
                EmitError("EXCEPTION", $"{ex.GetType().Name}: {ex.Message}", new { stackTrace = ex.StackTrace });
                return 12;
            }
        }

        if (!IsAdministrator())
        {
            EmitError("ELEVATION_REQUIRED", "SmuCtl hardware commands require Administrator privileges and the PawnIO kernel driver.");
            return 10;
        }

        Cpu? cpu = null;
        try
        {
            var coreOpts = new CoreOptions
            {
                IoModule = new CoreOptions.ModuleSettings { Enabled = false }
            };
            cpu = new Cpu(coreOpts);
            if (cpu.Status == IODriver.LibStatus.INITIALIZE_ERROR)
            {
                EmitError("SMU_INIT_FAILED", $"ZenStates-Core initialized with status {cpu.Status}. LastError: {cpu.LastError?.Message}");
                return 11;
            }

            return cmd switch
            {
                "info" => RunInfo(cpu),
                "get-co" => RunGetCo(cpu),
                "get-cs" => RunGetCs(cpu),
                "set-cs" => RunSetCs(cpu, opts),
                "reset-cs" => RunResetCs(cpu),
                "set-co" => RunSetCo(cpu, opts),
                "isolate-co" => RunIsolateCo(cpu, opts),
                "reset-co" => RunResetCo(cpu, opts),
                "set-pbo" => RunSetPbo(cpu, opts),
                "telemetry" => RunTelemetry(cpu, opts),
                "selftest" => RunSelfTest(cpu, opts),
                _ => UnknownCommand(cmd)
            };
        }
        catch (Exception ex)
        {
            EmitError("EXCEPTION", $"{ex.GetType().Name}: {ex.Message}", new { stackTrace = ex.StackTrace });
            return 12;
        }
        finally
        {
            try { cpu?.Dispose(); } catch { /* ignore */ }
        }
    }

    private static int UnknownCommand(string cmd)
    {
        EmitError("UNKNOWN_COMMAND", $"Unknown command '{cmd}'. Run with --help for usage.");
        return 2;
    }

    private static void PrintUsage()
    {
        Console.WriteLine(
"""
SmuCtl - AMD Ryzen SMU Control, Telemetry & Transient Pulse Stress CLI (ZenStates-Core + PawnIO)

Commands (require Administrator + PawnIO driver):
  info                                   Full CPU, SMU, topology, CO, PBO, memory/fabric, and Curve Shaper JSON
  get-co                                 Read current signed per-core Curve Optimizer offsets
  get-cs                                 Read Zen 5 Curve Shaper 5x3 margins JSON (clean unsupported on Zen 4)
  set-cs --spec "high:0,-6,-6;max:0,-3,-3"
                                         Set Zen 5 Curve Shaper tier margins (with readback verify)
  set-cs --tier <min|low|med|high|max|0..4> [--low <V>] [--med <V>] [--high <V>] [--no-verify]
                                         Set a single Zen 5 Curve Shaper frequency tier
  reset-cs                               Reset all Zen 5 Curve Shaper margins to 0 (safe skip on Zen 4)
  set-co --core <L> --offset <V>         Set single logical core CO offset (with readback verify)
  set-co --map "0:-20,1:-25,..."         Set multiple logical core CO offsets
  set-co --all <V>                       Set all active cores to the same CO offset
         [--no-verify] [--clamp-fmax <MHz>] [--restore-fmax <MHz>] [--keep-clamped] [--force-fmax-clamp]
                                         Skip verify / apply volatile FMax soft-landing clamp around CO write
  isolate-co --core <L> --offset <V> [--clamp-fmax <MHz>] [--restore-fmax <MHz>] [--keep-clamped] [--force-fmax-clamp]
                                         Set core L to V and all other active cores to 0
  reset-co [--clamp-fmax <MHz>] [--restore-fmax <MHz>] [--force-fmax-clamp]
                                         Reset all active cores to CO = 0
  set-pbo [--ppt <W>] [--slow <W>] [--stapm <W>] [--tdc <A>] [--edc <A>]
          [--tctl <C>] [--fmax <MHz>] [--scalar <1-10>]
  telemetry [--samples <N>] [--interval-ms <ms>] [--include-sensors]
  selftest [--safe-write]                Verify driver, SMU mailbox, topology, and optional safe CO roundtrip

Commands (no Administrator required):
  pulse --core <L|-1> --duration-sec <S> [--threads <1|2>] [--threads-per-core <1|2>] [--seed <N>]
        [--mode <mixed|cliff>] [--sync-drop]
                                         Low-load / C-state transient & rapid load-drop cliff stresser with checksums
  bench --core <L> [--duration-sec <S>] [--iterations <N>] [--windows <1-5>] [--threads-per-core <1|2>]
        [--hold-event <name>]
                                         Deterministic per-core micro-benchmark with PDH ops_per_APERF clock-stretch checks
  bench --all-cores [--duration-sec <S>] [--threads-per-core <1|2>] [--hold-event <name>]
                                         Simultaneous multi-core deterministic benchmark across all physical cores
  hold-c0 --cores <0|0,1,...|all> [--event <name>] [--stop-file <path>] [--exit-event <name>] [--ready-event <name>]
          [--parent-pid <pid>] [--max-sec <0|1..600>] [--threads-per-core <1|2>]
                                         Pinned user-mode C0 warm-handoff bridge preventing C6 VRM cliffs across transitions (0 = unlimited)
  run-pinned --mask <decOrHex> --exe <path> [--cwd <dir>] [-- <child args...>]
                                         Launch child process inheriting exact CPU affinity from instruction 0
""");
    }

    private static Dictionary<string, string> ParseOptions(string[] args)
    {
        var dict = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
        for (int i = 0; i < args.Length; i++)
        {
            string token = args[i];
            if (!token.StartsWith("--", StringComparison.Ordinal))
                continue;
            string key = token[2..];
            if (i + 1 < args.Length && !args[i + 1].StartsWith("--", StringComparison.Ordinal))
            {
                dict[key] = args[i + 1];
                i++;
            }
            else
            {
                dict[key] = "true";
            }
        }
        return dict;
    }

    private static bool IsAdministrator()
    {
        using var id = WindowsIdentity.GetCurrent();
        return new WindowsPrincipal(id).IsInRole(WindowsBuiltInRole.Administrator);
    }

    private static bool IsApuType(SMU smu) =>
        smu.SMU_TYPE >= SMU.SmuType.TYPE_APU0 && smu.SMU_TYPE <= SMU.SmuType.TYPE_APU2;

    private static bool IsZen4CodeName(Cpu.CodeName codeName) =>
        codeName is Cpu.CodeName.Raphael
            or Cpu.CodeName.Phoenix
            or Cpu.CodeName.Phoenix2
            or Cpu.CodeName.HawkPoint
            or Cpu.CodeName.DragonRange
            or Cpu.CodeName.Genoa
            or Cpu.CodeName.Bergamo
            or Cpu.CodeName.StormPeak;

    private static string GetArchGeneration(Cpu cpu)
    {
        if (cpu.info.family >= Cpu.Family.FAMILY_1AH)
            return "Zen5";
        if (cpu.info.family == Cpu.Family.FAMILY_19H)
        {
            bool isZen3 = cpu.smu.SMU_TYPE is SMU.SmuType.TYPE_CPU3 or SMU.SmuType.TYPE_APU1 ||
                cpu.info.codeName is Cpu.CodeName.Vermeer
                    or Cpu.CodeName.Cezanne
                    or Cpu.CodeName.Chagall
                    or Cpu.CodeName.Milan
                    or Cpu.CodeName.Rembrandt;
            if (isZen3)
                return "Zen3";
            bool isZen4 = IsZen4CodeName(cpu.info.codeName) ||
                cpu.smu.SMU_TYPE is SMU.SmuType.TYPE_CPU4 or SMU.SmuType.TYPE_APU2;
            return isZen4 ? "Zen4" : "Zen3";
        }
        return cpu.info.family == Cpu.Family.FAMILY_17H ? "Zen2" : "Zen";
    }

    private static (int min, int max) GetCoRange(Cpu cpu)
    {
        // Zen 4 (Raphael, Phoenix, HawkPoint, DragonRange, Genoa) and Zen 5 (FAMILY_1AH) support -50..+50
        bool zen4OrNewer = cpu.info.family >= Cpu.Family.FAMILY_1AH || IsZen4CodeName(cpu.info.codeName);
        return zen4OrNewer ? (-50, 50) : (-30, 30);
    }

    private static int[] GetProcessorGroupBases()
    {
        int groupCount = 1;
        try { groupCount = Math.Max(1, (int)GetActiveProcessorGroupCount()); } catch { groupCount = 1; }
        var bases = new int[groupCount];
        int running = 0;
        for (int g = 0; g < groupCount; g++)
        {
            bases[g] = running;
            int cnt = 64;
            try { cnt = (int)GetActiveProcessorCount((ushort)g); } catch { cnt = 64; }
            if (cnt <= 0) cnt = 64;
            running += cnt;
        }
        return bases;
    }

    private static (ushort Group, int BitIndex) GetProcessorGroupAndIndex(int logicalProcessorId)
    {
        int id = Math.Max(0, logicalProcessorId);
        var bases = GetProcessorGroupBases();
        for (int g = 0; g < bases.Length; g++)
        {
            int nextBase = g + 1 < bases.Length ? bases[g + 1] : bases[g] + 64;
            if (id >= bases[g] && id < nextBase)
                return ((ushort)g, id - bases[g]);
        }
        return ((ushort)(id / 64), id % 64);
    }

    private static GROUP_AFFINITY? PinCurrentThreadToLogicalProcessor(int logicalProcessorId)
    {
        var (group, bitIndex) = GetProcessorGroupAndIndex(logicalProcessorId);
        if (bitIndex < 0 || bitIndex >= 64)
            return null;

        ulong mask = 1UL << bitIndex;
        var target = new GROUP_AFFINITY
        {
            Mask = (UIntPtr)mask,
            Group = group
        };

        IntPtr thread = GetCurrentThread();
        try
        {
            if (SetThreadGroupAffinity(thread, ref target, out GROUP_AFFINITY previous))
                return previous;
        }
        catch (EntryPointNotFoundException)
        {
            // Fallback below for pre-Win7 environments
        }

        if (group == 0)
        {
            UIntPtr prevMask = SetThreadAffinityMask(thread, (UIntPtr)mask);
            if (prevMask != UIntPtr.Zero)
            {
                return new GROUP_AFFINITY
                {
                    Mask = prevMask,
                    Group = 0
                };
            }
        }

        return null;
    }

    private static void RestoreThreadAffinity(GROUP_AFFINITY previous)
    {
        IntPtr thread = GetCurrentThread();
        try
        {
            if (SetThreadGroupAffinity(thread, ref previous, out _))
                return;
        }
        catch (EntryPointNotFoundException)
        {
            // Fallback below
        }

        if (previous.Group == 0 && previous.Mask != UIntPtr.Zero)
            SetThreadAffinityMask(thread, previous.Mask);
    }

    private static bool IsAmdCpu()
    {
        if (!X86Base.IsSupported)
            return false;

        try
        {
            var (_, ebx, ecx, edx) = X86Base.CpuId(0x00000000, 0);
            string vendor =
                Utils.IntToStr(unchecked((uint)ebx)) +
                Utils.IntToStr(unchecked((uint)edx)) +
                Utils.IntToStr(unchecked((uint)ecx));
            return vendor == "AuthenticAMD" || vendor == "HygonGenuine";
        }
        catch
        {
            return false;
        }
    }

    private static int DetectCpuIdThreadsPerCoreFallback(int totalLogical)
    {
        if (X86Base.IsSupported && IsAmdCpu())
        {
            try
            {
                var (maxExt, _, _, _) = X86Base.CpuId(unchecked((int)0x80000000), 0);
                if (unchecked((uint)maxExt) >= 0x8000001E)
                {
                    var (_, ebx, _, _) = X86Base.CpuId(unchecked((int)0x8000001E), 0);
                    int tpc = (int)((unchecked((uint)ebx) >> 8) & 0xFF) + 1;
                    if (tpc >= 1 && tpc <= 2 && totalLogical % tpc == 0)
                        return tpc;
                }
            }
            catch { /* fallback below */ }
        }
        return 1;
    }

    /// <summary>
    /// Maps each OS physical core index (0..N-1) to its exact OS logical processor ID(s) without requiring
    /// Administrator privileges, using Win32 GetLogicalProcessorInformationEx(RelationProcessorCore).
    /// Supports SMT Enabled (2T/core), SMT Disabled (1T/core), 6C-16C+ Dual-CCD CPUs, 64-bit masks,
    /// and an optional explicit --threads-per-core override for testing.
    /// </summary>
    private static (List<int[]> Cores, int ThreadsPerCore) GetOsPhysicalCoreMap(int? threadsPerCoreOverride)
    {
        int totalLogical = Math.Max(1, Environment.ProcessorCount);

        if (threadsPerCoreOverride.HasValue)
        {
            int tpc = Math.Clamp(threadsPerCoreOverride.Value, 1, 2);
            int coreCount = Math.Max(1, totalLogical / tpc);
            var synthetic = new List<int[]>(coreCount);
            for (int c = 0; c < coreCount; c++)
            {
                int first = c * tpc;
                int count = Math.Min(tpc, totalLogical - first);
                if (count <= 0) break;
                var arr = new int[count];
                for (int t = 0; t < count; t++)
                    arr[t] = first + t;
                synthetic.Add(arr);
            }
            return (synthetic, tpc);
        }

        const int RelationProcessorCore = 0;
        var cores = new List<int[]>();
        try
        {
            uint len = 0;
            GetLogicalProcessorInformationEx(RelationProcessorCore, IntPtr.Zero, ref len);
            if (len > 0)
            {
                var groupBases = GetProcessorGroupBases();
                IntPtr buffer = Marshal.AllocHGlobal((int)len);
                try
                {
                    if (GetLogicalProcessorInformationEx(RelationProcessorCore, buffer, ref len))
                    {
                        long offset = 0;
                        while (offset + 32 <= len)
                        {
                            int relationship = Marshal.ReadInt32(buffer, (int)offset);
                            int size = Marshal.ReadInt32(buffer, (int)offset + 4);
                            if (size < 32 || offset + size > len)
                                break;

                            if (relationship == RelationProcessorCore)
                            {
                                // SYSTEM_LOGICAL_PROCESSOR_INFORMATION_EX x64 layout:
                                // [0..3] Relationship, [4..7] Size,
                                // [8] Flags, [9] EfficiencyClass, [10..29] Reserved[20],
                                // [30..31] GroupCount, [32..] GROUP_AFFINITY[GroupCount] (16 bytes each)
                                ushort groupCount = unchecked((ushort)Marshal.ReadInt16(buffer, (int)offset + 30));
                                var threadList = new List<int>(2);
                                for (int g = 0; g < groupCount; g++)
                                {
                                    int gaOffset = (int)offset + 32 + g * 16;
                                    if (gaOffset + 16 > offset + size)
                                        break;
                                    ulong mask = unchecked((ulong)Marshal.ReadInt64(buffer, gaOffset));
                                    ushort group = unchecked((ushort)Marshal.ReadInt16(buffer, gaOffset + 8));
                                    int baseIdx = group < groupBases.Length ? groupBases[group] : group * 64;
                                    while (mask != 0)
                                    {
                                        int bit = BitOperations.TrailingZeroCount(mask);
                                        threadList.Add(baseIdx + bit);
                                        mask &= mask - 1;
                                    }
                                }
                                if (threadList.Count > 0)
                                {
                                    threadList.Sort();
                                    cores.Add(threadList.ToArray());
                                }
                            }
                            offset += size;
                        }
                    }
                }
                finally
                {
                    Marshal.FreeHGlobal(buffer);
                }
            }
        }
        catch
        {
            cores.Clear();
        }

        if (cores.Count > 0)
        {
            cores.Sort((a, b) => a[0].CompareTo(b[0]));
            int detectedTpc = Math.Max(1, cores.Max(c => c.Length));
            return (cores, detectedTpc);
        }

        // Safe fallback if Win32 API fails
        int fallbackTpc = DetectCpuIdThreadsPerCoreFallback(totalLogical);
        int fallbackCoreCount = Math.Max(1, totalLogical / fallbackTpc);
        var fallback = new List<int[]>(fallbackCoreCount);
        for (int c = 0; c < fallbackCoreCount; c++)
        {
            int first = c * fallbackTpc;
            int count = Math.Min(fallbackTpc, totalLogical - first);
            var arr = new int[count];
            for (int t = 0; t < count; t++)
                arr[t] = first + t;
            fallback.Add(arr);
        }
        return (fallback, fallbackTpc);
    }

    private static bool TryParseThreadsPerCoreOverride(Dictionary<string, string> opts, out int? threadsPerCoreOverride)
    {
        threadsPerCoreOverride = null;
        if (!opts.TryGetValue("threads-per-core", out string? tpcStr))
            return true;

        if (!int.TryParse(tpcStr, out int tpc) || (tpc != 1 && tpc != 2))
        {
            EmitError("INVALID_ARG", $"Invalid --threads-per-core value '{tpcStr}'. Expected 1 or 2.");
            return false;
        }
        threadsPerCoreOverride = tpc;
        return true;
    }

    /// <summary>
    /// Queries the true hardware Initial/Extended x2APIC ID for an OS logical processor by pinning
    /// the current thread and invoking CPUID (leaf 0x1F -> leaf 0x0B -> AMD leaf 0x8000001E -> leaf 0x01 EBX[31:24]).
    /// Correctly handles Dual-CCD AM5 CPUs (e.g. 7900X/9900X where CCD1 APIC IDs jump to 16..27) and SMT-off packing.
    /// </summary>
    private static int QueryHardwareApicId(int osThread)
    {
        if (!X86Base.IsSupported)
            return osThread;

        Thread.BeginThreadAffinity();
        GROUP_AFFINITY? previousAffinity = null;
        try
        {
            previousAffinity = PinCurrentThreadToLogicalProcessor(osThread);
            if (!previousAffinity.HasValue)
                return osThread;

            var (maxStd, _, _, _) = X86Base.CpuId(0x00000000, 0);
            uint maxStdLeaf = unchecked((uint)maxStd);

            // 1. Leaf 0x1F (V2 Extended Topology Enumeration) -> EDX = 32-bit x2APIC ID
            if (maxStdLeaf >= 0x1F)
            {
                var (_, ebx1f, ecx1f, edx1f) = X86Base.CpuId(0x0000001F, 0);
                if ((ebx1f & 0xFFFF) != 0 || ((ecx1f >> 8) & 0xFF) != 0)
                    return edx1f;
            }

            // 2. Leaf 0x0B (Extended Topology Enumeration) -> EDX = 32-bit x2APIC ID
            if (maxStdLeaf >= 0x0B)
            {
                var (_, ebx0b, ecx0b, edx0b) = X86Base.CpuId(0x0000000B, 0);
                if ((ebx0b & 0xFFFF) != 0 || ((ecx0b >> 8) & 0xFF) != 0)
                    return edx0b;
            }

            // 3. AMD Extended Leaf 0x8000001E -> EAX = 32-bit Extended APIC ID
            if (IsAmdCpu())
            {
                var (maxExt, _, _, _) = X86Base.CpuId(unchecked((int)0x80000000), 0);
                if (unchecked((uint)maxExt) >= 0x8000001E)
                {
                    var (eax1e, _, _, _) = X86Base.CpuId(unchecked((int)0x8000001E), 0);
                    return eax1e;
                }
            }

            // 4. Fallback Leaf 0x01 -> EBX[31:24] = 8-bit Initial APIC ID
            var (_, ebx01, _, _) = X86Base.CpuId(0x00000001, 0);
            return (int)((unchecked((uint)ebx01) >> 24) & 0xFF);
        }
        catch
        {
            return osThread;
        }
        finally
        {
            if (previousAffinity.HasValue)
                RestoreThreadAffinity(previousAffinity.Value);
            Thread.EndThreadAffinity();
        }
    }

    // AMD SMN die-harvesting fuse registers (Zen 4 Raphael, Zen 5 Granite Ridge, Phoenix monolithic APU)
    private const uint SmnCcdFuse1Zen45 = 0x0005D3BCu;
    private const uint SmnCcdFuse2Zen45 = 0x0005D3C0u;
    private const uint SmnCoreFuseZen4 = 0x30081CD0u;
    private const uint SmnCoreFuseZen4Stride = 1u << 23;
    private const uint SmnCoreFuseZen5 = 0x304A03DCu;
    private const uint SmnCoreFuseZen5Stride = 1u << 25;
    private const uint SmnCoreFusePhoenix = 0x0005D528u;
    private const int SmnCoreFusePhoenixShift = 7;

    /// <summary>
    /// Reads AMD SMN die-harvesting fuses (0x5D3BC/0x5D3C0 CCD present/down masks, 0x30081CD0 Zen 4 core disable
    /// with 1&lt;&lt;23 stride [with 1&lt;&lt;25 fallback], 0x304A03DC Zen 5 core disable with 1&lt;&lt;25 stride, and 0x5D528 Phoenix
    /// monolithic core disable) via PawnIO/WinRing0 SMN reads to supplement x2APIC topology with exact physical wafer slots.
    /// Falls back cleanly when SMN reads fail or do not match OS enabled core count.
    /// </summary>
    private static bool TryReadSmnFuseTopology(
        Cpu cpu,
        int expectedEnabled,
        int coresPerCcx,
        out List<(int ccd, int ccx, int slot)> slotsOut,
        out uint[]? coreDisableMapOut)
    {
        slotsOut = new List<(int ccd, int ccx, int slot)>();
        coreDisableMapOut = null;
        if (expectedEnabled <= 0)
            return false;

        try
        {
            string archGen = GetArchGeneration(cpu);
            bool isApu = IsApuType(cpu.smu);
            bool isPhoenixMonolithic = isApu && (
                cpu.info.codeName is Cpu.CodeName.Phoenix or Cpu.CodeName.HawkPoint ||
                (string.Equals(archGen, "Zen4", StringComparison.OrdinalIgnoreCase) && expectedEnabled <= 8));

            if (isPhoenixMonolithic)
            {
                uint fuseVal = 0;
                if (!cpu.ReadDwordEx(SmnCoreFusePhoenix, ref fuseVal) || fuseVal == 0xFFFFFFFFu)
                    return false;

                uint disMask = (fuseVal >> SmnCoreFusePhoenixShift) & 0xFFu;
                var probed = new List<(int ccd, int ccx, int slot)>();
                for (int slot = 0; slot < 8; slot++)
                {
                    if ((((~disMask) >> slot) & 1u) == 1u)
                    {
                        int ccx = coresPerCcx > 0 ? slot / coresPerCcx : 0;
                        probed.Add((0, ccx, slot));
                    }
                }
                if (probed.Count == expectedEnabled)
                {
                    slotsOut = probed;
                    coreDisableMapOut = new[] { disMask };
                    return true;
                }
                return false;
            }

            if (!isApu && (string.Equals(archGen, "Zen4", StringComparison.OrdinalIgnoreCase) ||
                           string.Equals(archGen, "Zen5", StringComparison.OrdinalIgnoreCase)))
            {
                uint ccdsPresent = 0;
                uint ccdsDown = 0;
                if (!cpu.ReadDwordEx(SmnCcdFuse1Zen45, ref ccdsPresent) ||
                    !cpu.ReadDwordEx(SmnCcdFuse2Zen45, ref ccdsDown) ||
                    ccdsPresent == 0u || ccdsPresent == 0xFFFFFFFFu)
                {
                    return false;
                }

                uint down = ((ccdsPresent >> 30) & 0x3u) | ((ccdsDown & 0x3Fu) << 2);
                uint ccdEnableMap = ((ccdsPresent >> 22) & 0x3u) & ~down;
                if (ccdEnableMap == 0u)
                    return false;

                bool isZen5 = string.Equals(archGen, "Zen5", StringComparison.OrdinalIgnoreCase);
                uint coreFuseBase = isZen5 ? SmnCoreFuseZen5 : SmnCoreFuseZen4;
                uint[] candidateStrides = isZen5
                    ? new[] { SmnCoreFuseZen5Stride }
                    : new[] { SmnCoreFuseZen4Stride, SmnCoreFuseZen5Stride };

                foreach (uint stride in candidateStrides)
                {
                    var probed = new List<(int ccd, int ccx, int slot)>();
                    var masks = new List<uint>();
                    bool readOk = true;

                    for (int physCcd = 0; physCcd < 8; physCcd++)
                    {
                        if ((ccdEnableMap & (1u << physCcd)) == 0u)
                            continue;

                        uint fuseAddr = unchecked(coreFuseBase + ((uint)physCcd * stride));
                        uint fuseVal = 0;
                        if (!cpu.ReadDwordEx(fuseAddr, ref fuseVal) || fuseVal == 0xFFFFFFFFu)
                        {
                            readOk = false;
                            break;
                        }

                        uint disMask = fuseVal & 0xFFu;
                        masks.Add(disMask);
                        for (int slot = 0; slot < 8; slot++)
                        {
                            if ((((~disMask) >> slot) & 1u) == 1u)
                            {
                                int ccx = coresPerCcx > 0 ? slot / coresPerCcx : 0;
                                probed.Add((physCcd, ccx, slot));
                            }
                        }
                    }

                    if (readOk && probed.Count == expectedEnabled)
                    {
                        slotsOut = probed;
                        coreDisableMapOut = masks.ToArray();
                        return true;
                    }
                }
            }
        }
        catch
        {
            // Graceful fallback to APOB / x2APIC when SMN reads aren't available
        }

        return false;
    }

    /// <summary>
    /// Maps OS logical physical cores (0..PhysicalCoreCount-1) to hardware CCD/CCX/PhysicalSlot,
    /// skipping factory-fused disabled cores (verified on 6-core Phoenix 8400F where e.g. slots 4 and 6 are fused off)
    /// and accurately handling Dual-CCD Zen 4/5 CPUs and SMT-disabled configurations.
    /// </summary>
    private static List<CoreDescriptor> GetActiveCores(Cpu cpu, bool queryApicIds = false)
    {
        return GetActiveCores(cpu, queryApicIds, out _, out _);
    }

    private static List<CoreDescriptor> GetActiveCores(
        Cpu cpu,
        bool queryApicIds,
        out string topologySource,
        out uint[]? smnCoreDisableMap)
    {
        topologySource = "x2apic";
        smnCoreDisableMap = null;
        var topo = cpu.info.topology;
        var (osCoreMap, osTpc) = GetOsPhysicalCoreMap(null);
        int threadsPerCore = topo.threadsPerCore > 0 ? (int)topo.threadsPerCore : osTpc;
        int coresPerCcx = (int)Math.Max(1, topo.coresPerCcx);
        int ccds = (int)Math.Max(1, topo.ccds);
        // topo.cores is the ACTUAL enabled core count (e.g. 6 on Ryzen 5 8400F);
        // topo.physicalCores can equal die slot count (8) when cores are factory-fused off!
        int osEnabledCores = osCoreMap.Count;
        int expectedEnabled = topo.cores > 0 && topo.cores <= osEnabledCores
            ? (int)topo.cores
            : osEnabledCores;
        int slotsPerCcd = (int)Math.Max(8, topo.coresPerCcx * Math.Max(1, topo.ccxs / Math.Max(1, topo.ccds)));

        var enabledSlots = new List<(int ccd, int ccx, int slot)>();

        // 0. Direct AMD SMN die-harvesting fuses (0x5D3BC/0x5D3C0 + 0x30081CD0/0x304A03DC/0x5D528)
        if (TryReadSmnFuseTopology(cpu, expectedEnabled, coresPerCcx, out var smnSlots, out var smnMasks))
        {
            enabledSlots = smnSlots;
            smnCoreDisableMap = smnMasks;
            topologySource = "smn_fuses+x2apic";
        }

        // 1. Firmware-authoritative APOB core map (when populated & matches enabled core count)
        if (enabledSlots.Count != expectedEnabled)
        {
            var apobCores = cpu.info.apob?.CoreMap?.Cores;
            if (apobCores != null && apobCores.Count == expectedEnabled)
            {
                foreach (var ac in apobCores.OrderBy(x => x.LogicalIndex))
                {
                    enabledSlots.Add((ac.PhysicalCcd, ac.PhysicalCcx, ac.PhysicalCore));
                }
                if (topo.coreDisableMap != null && topo.coreDisableMap.Length > 0)
                    topologySource = "smn_fuses+x2apic";
            }
        }

        // 2. Fallback to ZenStates-Core coreDisableMap fuse bitmask (indexed by logical CCD, mapped to physical CCD via ccdEnableMap)
        if (enabledSlots.Count != expectedEnabled && topo.coreDisableMap != null && topo.coreDisableMap.Length > 0)
        {
            enabledSlots.Clear();
            uint enableMap = topo.ccdEnableMap != 0
                ? topo.ccdEnableMap
                : ((~topo.ccdDisableMap) & ((1u << Math.Max(ccds, topo.coreDisableMap.Length)) - 1u));
            if (enableMap == 0)
                enableMap = (1u << topo.coreDisableMap.Length) - 1u;

            int logicalCcd = 0;
            for (int physicalCcd = 0; physicalCcd < 8 && logicalCcd < topo.coreDisableMap.Length; physicalCcd++)
            {
                if ((enableMap & (1u << physicalCcd)) == 0)
                    continue;

                uint disableMask = topo.coreDisableMap[logicalCcd];
                for (int slot = 0; slot < Math.Min(slotsPerCcd, 8); slot++)
                {
                    bool enabled = (((~disableMask) >> slot) & 1) == 1;
                    if (enabled)
                    {
                        int ccx = coresPerCcx > 0 ? slot / coresPerCcx : 0;
                        enabledSlots.Add((physicalCcd, ccx, slot));
                    }
                }
                logicalCcd++;
            }
            if (enabledSlots.Count == expectedEnabled)
                topologySource = "smn_fuses+x2apic";
        }

        // 3. Hardware SMU probe: GetPsmMarginSingleCore returns non-null ONLY for physically active cores
        if (enabledSlots.Count != expectedEnabled)
        {
            var probed = new List<(int ccd, int ccx, int slot)>();
            uint probeEnableMap = topo.ccdEnableMap != 0
                ? topo.ccdEnableMap
                : ((1u << Math.Max(ccds, 2)) - 1u);
            for (int physicalCcd = 0; physicalCcd < 8 && probed.Count < expectedEnabled; physicalCcd++)
            {
                if ((probeEnableMap & (1u << physicalCcd)) == 0)
                    continue;
                for (int slot = 0; slot < 8; slot++)
                {
                    int ccx = coresPerCcx > 0 ? slot / coresPerCcx : 0;
                    uint? m = cpu.GetPsmMarginSingleCore((uint)slot, (uint)physicalCcd, (uint)ccx);
                    if (m.HasValue)
                        probed.Add((physicalCcd, ccx, slot));
                }
            }
            if (probed.Count == expectedEnabled)
                enabledSlots = probed;
        }

        // 4. Final deterministic fallback: 0..expectedEnabled-1
        if (enabledSlots.Count != expectedEnabled)
        {
            enabledSlots.Clear();
            int perCcd = Math.Max(1, expectedEnabled / ccds);
            for (int i = 0; i < expectedEnabled; i++)
            {
                int ccd = i / perCcd;
                int slot = i % perCcd;
                int ccx = coresPerCcx > 0 ? slot / coresPerCcx : 0;
                enabledSlots.Add((ccd, ccx, slot));
            }
        }

        var result = new List<CoreDescriptor>(enabledSlots.Count);
        for (int logical = 0; logical < enabledSlots.Count; logical++)
        {
            var (ccd, ccx, slot) = enabledSlots[logical];
            int[] osThreads;
            if (osCoreMap.Count == enabledSlots.Count && logical < osCoreMap.Count)
            {
                osThreads = osCoreMap[logical];
            }
            else
            {
                osThreads = new int[threadsPerCore];
                for (int t = 0; t < threadsPerCore; t++)
                    osThreads[t] = Math.Clamp(logical * threadsPerCore + t, 0, Math.Max(0, Environment.ProcessorCount - 1));
            }

            int[] apicIds = queryApicIds
                ? osThreads.Select(QueryHardwareApicId).ToArray()
                : Array.Empty<int>();

            uint perfRank = 0;
            if (topo.performanceOfCore != null && logical < topo.performanceOfCore.Length)
                perfRank = topo.performanceOfCore[logical];
            else
            {
                try
                {
                    int pd = cpu.GetCorePerformanceData((uint)logical);
                    if (pd > 0) perfRank = (uint)pd;
                }
                catch { /* optional */ }
            }

            result.Add(new CoreDescriptor(logical, slot, ccd, ccx, osThreads, apicIds, perfRank));
        }

        return result;
    }

    private static int? ReadCoreCo(Cpu cpu, CoreDescriptor c)
    {
        uint? raw = cpu.GetPsmMarginSingleCore((uint)c.PhysicalSlot, (uint)c.Ccd, (uint)c.Ccx);
        if (raw == null)
            return null;
        // Sign-extend 16-bit or 32-bit negative SMU return value safely
        int val = unchecked((int)raw.Value);
        if (val > 32767 && val <= 65535)
            val -= 65536;
        return val;
    }

    private static bool WriteCoreCo(Cpu cpu, CoreDescriptor c, int offset)
    {
        return cpu.SetPsmMarginSingleCore((uint)c.PhysicalSlot, (uint)c.Ccd, (uint)c.Ccx, offset);
    }

    private static double GetBclkSafe(Cpu cpu)
    {
        try
        {
            double? b = cpu.GetBclk();
            if (b.HasValue && b.Value > 80.0 && b.Value < 150.0)
                return b.Value;
        }
        catch { /* fallback */ }
        return 100.0;
    }

    private sealed record CurveShaperTier(string Tier, int Low, int Med, int High);
    private sealed record CurveShaperSnapshot(bool Supported, bool HasNonZero, CurveShaperTier[] Tiers);

    private static double? CleanFreqMhz(float raw) =>
        !float.IsNaN(raw) && !float.IsInfinity(raw) && raw > 100f && raw < 10000f
            ? Math.Round((double)raw, 1)
            : (double?)null;

    private static double? CleanVoltageV(float raw) =>
        !float.IsNaN(raw) && !float.IsInfinity(raw) && raw > 0.1f && raw < 2.5f
            ? Math.Round((double)raw, 4)
            : (double?)null;

    private static string ComputeUclkMode(double? uclkMhz, double? mclkMhz)
    {
        if (!uclkMhz.HasValue || !mclkMhz.HasValue || mclkMhz.Value <= 0.0)
            return "Unknown";

        double ratio = uclkMhz.Value / mclkMhz.Value;
        if (ratio >= 0.90 && ratio <= 1.10)
            return "1:1";
        if (ratio >= 0.42 && ratio <= 0.58)
            return "1:2";
        return "Unknown";
    }

    private static CurveShaperSnapshot ReadCurveShaperSafe(Cpu cpu, string archGeneration)
    {
        if (!string.Equals(archGeneration, "Zen5", StringComparison.OrdinalIgnoreCase))
            return new CurveShaperSnapshot(false, false, Array.Empty<CurveShaperTier>());

        try
        {
            if (cpu.smu == null || cpu.smu.Rsmu == null || cpu.smu.Rsmu.SMU_MSG_GetCurveShaperMargin == 0)
                return new CurveShaperSnapshot(false, false, Array.Empty<CurveShaperTier>());

            uint[]? raw = cpu.GetAllCurveShaperMargins();
            if (raw == null || raw.Length < 5)
                return new CurveShaperSnapshot(false, false, Array.Empty<CurveShaperTier>());

            bool allOnes = true;
            for (int i = 0; i < 5; i++)
            {
                if (raw[i] != 0xFFFFFFFFu)
                {
                    allOnes = false;
                    break;
                }
            }
            if (allOnes)
                return new CurveShaperSnapshot(false, false, Array.Empty<CurveShaperTier>());

            string[] tierNames = { "Min", "Low", "Med", "High", "Max" };
            var tiers = new CurveShaperTier[5];
            bool hasNonZero = false;
            for (int i = 0; i < 5; i++)
            {
                uint word = raw[i];
                int low = unchecked((sbyte)((word >> 8) & 0xFF));
                int med = unchecked((sbyte)((word >> 16) & 0xFF));
                int high = unchecked((sbyte)((word >> 24) & 0xFF));
                if (low != 0 || med != 0 || high != 0)
                    hasNonZero = true;
                tiers[i] = new CurveShaperTier(tierNames[i], low, med, high);
            }

            return new CurveShaperSnapshot(true, hasNonZero, tiers);
        }
        catch
        {
            return new CurveShaperSnapshot(false, false, Array.Empty<CurveShaperTier>());
        }
    }

    private static int RunInfo(Cpu cpu)
    {
        var cores = GetActiveCores(cpu, queryApicIds: true, out string topologySource, out uint[]? smnCoreDisableMap);
        var (coMin, coMax) = GetCoRange(cpu);
        var bclk = GetBclkSafe(cpu);
        var fmax = SafeCall(() => cpu.GetFMax());
        var scalar = SafeCall(() => (double)cpu.GetPBOScalar());
        var tctl = SafeCall(() => cpu.GetCpuTemperature());
        int ccdsCount = cores.Count > 0
            ? cores.Select(c => c.Ccd).Distinct().Count()
            : (int)Math.Max(1, cpu.info.topology.ccds);
        bool hasCcd1 = ccdsCount > 1 || cores.Any(c => c.Ccd == 1);
        var ccd0Temp = SafeCall(() => cpu.GetSingleCcdTemperature(0));
        float? ccd1Temp = hasCcd1 ? SafeCall(() => cpu.GetSingleCcdTemperature(1)) : null;
        var fused = SafeCall(() => cpu.GetPboFusedLimits());
        var sysPwr = SafeCall(() => cpu.GetSystemPowerLimit());
        var expo = SafeCall(() => cpu.IsExpoProfileActive());
        var ocMode = SafeCall(() => cpu.GetOcMode());

        int? fusedPowerLimitW = null;
        try
        {
            if (fused.HasValue && fused.Value.PowerLimit > 0)
            {
                fusedPowerLimitW = fused.Value.PowerLimit > 1000
                    ? (int)Math.Round(fused.Value.PowerLimit / 1000.0)
                    : (int)fused.Value.PowerLimit;
            }
        }
        catch { /* non-fatal */ }

        int? configuredPowerLimitW = null;
        int? configuredTempLimitC = null;
        try
        {
            if (sysPwr.HasValue)
            {
                if (sysPwr.Value.PowerLimit > 0)
                {
                    configuredPowerLimitW = sysPwr.Value.PowerLimit > 1000
                        ? (int)Math.Round(sysPwr.Value.PowerLimit / 1000.0)
                        : sysPwr.Value.PowerLimit;
                }
                if (sysPwr.Value.TemperatureLimit > 0)
                {
                    configuredTempLimitC = sysPwr.Value.TemperatureLimit;
                }
            }
        }
        catch { /* non-fatal */ }

        double? mfFclkMhz = null;
        double? mfUclkMhz = null;
        double? mfMclkMhz = null;
        double? mfVddcrSocV = null;
        try
        {
            if (cpu.powerTable != null)
            {
                // Cpu constructor already refreshes PowerTable once; only refresh again if clocks are still unpopulated
                if (cpu.powerTable.MCLK <= 0f && cpu.powerTable.FCLK <= 0f && cpu.powerTable.UCLK <= 0f)
                {
                    try { cpu.RefreshPowerTable(); } catch { /* non-fatal */ }
                }
                mfFclkMhz = CleanFreqMhz(cpu.powerTable.FCLK);
                mfUclkMhz = CleanFreqMhz(cpu.powerTable.UCLK);
                mfMclkMhz = CleanFreqMhz(cpu.powerTable.MCLK);
                mfVddcrSocV = CleanVoltageV(cpu.powerTable.VDDCR_SOC) ?? CleanVoltageV(cpu.powerTable.VDDCR_SOC_VOLTAGE);
            }
        }
        catch { /* non-fatal */ }

        string uclkMode = ComputeUclkMode(mfUclkMhz, mfMclkMhz);
        bool? memConfigExpo = SafeCall<bool?>(() => cpu.memoryConfig != null ? cpu.memoryConfig.IsExpoProfileActive : (bool?)null);
        bool? expoActive = (memConfigExpo == true || expo == true) ? true : (expo ?? memConfigExpo);

        string cpuNameTrimmed = cpu.info.cpuName?.Trim() ?? string.Empty;
        bool isX3d = cpuNameTrimmed.Contains("X3D", StringComparison.OrdinalIgnoreCase);
        bool isZen5OrNewer = cpu.info.family >= Cpu.Family.FAMILY_1AH;
        string archGeneration = GetArchGeneration(cpu);
        double recommendedMaxTempC = isX3d
            ? (isZen5OrNewer ? 90.0 : 87.0)
            : 92.0;

        var curveShaperInfo = ReadCurveShaperSafe(cpu, archGeneration);

        var coreList = cores.Select(c => new
        {
            logicalCore = c.LogicalCore,
            physicalSlot = c.PhysicalSlot,
            ccd = c.Ccd,
            ccx = c.Ccx,
            osThreads = c.OsThreads,
            apicIds = c.ApicIds,
            cppcPerfRank = c.CppcPerfRank,
            coOffset = ReadCoreCo(cpu, c),
            reportedClockMhz = Math.Round(cpu.GetCoreMulti(c.LogicalCore) * bclk, 1)
        }).ToList();

        bool hasNonZeroCo = coreList.Any(c => c.coOffset.HasValue && c.coOffset.Value != 0);

        var payload = new
        {
            ok = true,
            timestampUtc = DateTime.UtcNow.ToString("O"),
            cpu = new
            {
                name = cpu.info.cpuName?.Trim(),
                vendor = cpu.info.vendor?.Trim(),
                codeName = cpu.info.codeName.ToString(),
                cpuid = $"0x{cpu.info.cpuid:X8}",
                family = cpu.info.family.ToString(),
                model = $"0x{cpu.info.model:X2}",
                stepping = cpu.info.stepping,
                patchLevel = $"0x{cpu.info.patchLevel:X}",
                smuVersion = cpu.systemInfo != null ? cpu.systemInfo.SmuVersion.ToString() : $"0x{cpu.GetSmuVersion():X}",
                smuType = cpu.smu.SMU_TYPE.ToString(),
                isApuSmu = IsApuType(cpu.smu),
                isX3d,
                archGeneration,
                recommendedMaxTempC,
                mbVendor = cpu.systemInfo?.MbVendor,
                mbName = cpu.systemInfo?.MbName,
                biosVersion = cpu.systemInfo?.BiosVersion,
                agesaVersion = cpu.systemInfo?.AgesaVersion
            },
            topology = new
            {
                physicalCores = cores.Count,
                logicalThreads = cpu.info.topology.logicalCores > 0 ? (int)cpu.info.topology.logicalCores : Environment.ProcessorCount,
                threadsPerCore = cores.Count > 0 ? cores.Max(c => c.OsThreads.Length) : (int)Math.Max(1, cpu.info.topology.threadsPerCore),
                ccds = ccdsCount,
                ccxs = (int)Math.Max(1, cpu.info.topology.ccxs),
                coresPerCcx = (int)Math.Max(1, cpu.info.topology.coresPerCcx),
                topologySource,
                coreDisableMap = (smnCoreDisableMap ?? cpu.info.topology.coreDisableMap)?.Select(m => $"0x{m:X2}").ToArray()
            },
            pbo = new
            {
                coMin,
                coMax,
                hasNonZeroCo,
                fmaxMhz = fmax,
                pboScalar = scalar,
                ocMode,
                isExpoActive = expoActive,
                fusedPowerLimitW,
                configuredPowerLimitW,
                configuredTempLimitC,
                fusedLimits = fused == null ? null : new
                {
                    powerLimit = fused.Value.PowerLimit,
                    slowLimit = fused.Value.SlowLimit,
                    fastLimit = fused.Value.FastLimit,
                    apuSlowLimit = fused.Value.ApuSlowLimit,
                    vrmVddTdcCurrent = fused.Value.VrmVddTdcCurrent,
                    vrmSocTdcCurrent = fused.Value.VrmSocTdcCurrent
                },
                systemPowerLimit = sysPwr == null ? null : new
                {
                    powerLimit = sysPwr.Value.PowerLimit,
                    temperatureLimit = sysPwr.Value.TemperatureLimit
                }
            },
            memoryAndFabric = new
            {
                fclkMhz = mfFclkMhz,
                uclkMhz = mfUclkMhz,
                mclkMhz = mfMclkMhz,
                vddcrSocV = mfVddcrSocV,
                uclkMode,
                expoActive
            },
            curveShaper = new
            {
                supported = curveShaperInfo.Supported,
                hasNonZero = curveShaperInfo.HasNonZero,
                tiers = curveShaperInfo.Tiers
            },
            clocksAndPower = new
            {
                bclkMhz = Math.Round(bclk, 3),
                fclkMhz = cpu.powerTable != null ? Math.Round(cpu.powerTable.FCLK, 1) : (double?)null,
                uclkMhz = cpu.powerTable != null ? Math.Round(cpu.powerTable.UCLK, 1) : (double?)null,
                mclkMhz = cpu.powerTable != null ? Math.Round(cpu.powerTable.MCLK, 1) : (double?)null,
                vddcrSocV = cpu.powerTable != null ? Math.Round(cpu.powerTable.VDDCR_SOC, 4) : (double?)null,
                tctlC = tctl.HasValue ? Math.Round(tctl.Value, 2) : (double?)null,
                ccd0TempC = ccd0Temp.HasValue ? Math.Round(ccd0Temp.Value, 2) : (double?)null,
                ccd1TempC = ccd1Temp.HasValue ? Math.Round(ccd1Temp.Value, 2) : (double?)null
            },
            cores = coreList
        };

        EmitJson(payload);
        return 0;
    }

    private static bool TryParseCurveShaperTierIndex(string raw, out int tierIdx)
    {
        tierIdx = -1;
        if (string.IsNullOrWhiteSpace(raw))
            return false;

        switch (raw.Trim().ToLowerInvariant())
        {
            case "0":
            case "min":
            case "minimum":
                tierIdx = 0;
                return true;
            case "1":
            case "low":
                tierIdx = 1;
                return true;
            case "2":
            case "med":
            case "medium":
                tierIdx = 2;
                return true;
            case "3":
            case "high":
                tierIdx = 3;
                return true;
            case "4":
            case "max":
            case "maximum":
                tierIdx = 4;
                return true;
            default:
                return false;
        }
    }

    private static int RunGetCs(Cpu cpu)
    {
        string archGen = GetArchGeneration(cpu);
        var cs = ReadCurveShaperSafe(cpu, archGen);
        EmitJson(new
        {
            ok = true,
            timestampUtc = DateTime.UtcNow.ToString("O"),
            archGeneration = archGen,
            codeName = cpu.info.codeName.ToString(),
            supported = cs.Supported,
            hasNonZero = cs.HasNonZero,
            tiers = cs.Tiers,
            message = cs.Supported
                ? (cs.HasNonZero ? "Zen 5 Curve Shaper active with non-zero margins." : "Zen 5 Curve Shaper supported (all margins currently 0).")
                : $"Curve Shaper is not supported on {archGen} ({cpu.info.codeName}); requires AMD Zen 5 (Ryzen 9000+)."
        });
        return 0;
    }

    private static int RunSetCs(Cpu cpu, Dictionary<string, string> opts)
    {
        string archGen = GetArchGeneration(cpu);
        bool csSupported = string.Equals(archGen, "Zen5", StringComparison.OrdinalIgnoreCase) &&
            cpu.smu?.Rsmu != null &&
            cpu.smu.Rsmu.SMU_MSG_SetCurveShaperMargin != 0 &&
            cpu.smu.Rsmu.SMU_MSG_GetCurveShaperMargin != 0;

        if (!csSupported)
        {
            EmitJson(new
            {
                ok = false,
                supported = false,
                error = "CURVE_SHAPER_UNSUPPORTED",
                message = $"Curve Shaper write is not supported on {archGen} ({cpu.info.codeName}); requires AMD Zen 5 (Ryzen 9000+)."
            });
            return 22;
        }

        bool verify = !opts.ContainsKey("no-verify");
        var targets = new Dictionary<int, (int low, int med, int high)>();

        if (opts.TryGetValue("spec", out string? specStr))
        {
            var entries = specStr.Split(';', StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries);
            if (entries.Length == 0)
            {
                EmitError("INVALID_ARG", "Empty --spec value. Expected semicolon-separated '<tier>:<low>,<med>,<high>'.");
                return 3;
            }
            foreach (string entry in entries)
            {
                var kv = entry.Split(':');
                if (kv.Length != 2 || !TryParseCurveShaperTierIndex(kv[0], out int tierIdx))
                {
                    EmitError("INVALID_ARG", $"Invalid Curve Shaper spec entry '{entry}'. Expected '<tier>:<low>,<med>,<high>'.");
                    return 3;
                }
                var bands = kv[1].Split(',', StringSplitOptions.TrimEntries);
                if (bands.Length != 3 ||
                    !int.TryParse(bands[0], NumberStyles.Integer, CultureInfo.InvariantCulture, out int lowVal) ||
                    !int.TryParse(bands[1], NumberStyles.Integer, CultureInfo.InvariantCulture, out int medVal) ||
                    !int.TryParse(bands[2], NumberStyles.Integer, CultureInfo.InvariantCulture, out int highVal))
                {
                    EmitError("INVALID_ARG", $"Invalid Curve Shaper margins in '{entry}'. Expected '<low>,<med>,<high>' integers.");
                    return 3;
                }
                targets[tierIdx] = (
                    Math.Clamp(lowVal, -50, 30),
                    Math.Clamp(medVal, -50, 30),
                    Math.Clamp(highVal, -50, 30));
            }
        }
        else if (opts.TryGetValue("tier", out string? tierStr))
        {
            if (!TryParseCurveShaperTierIndex(tierStr, out int tierIdx))
            {
                EmitError("INVALID_ARG", $"Invalid --tier '{tierStr}'. Expected 0..4 or min|low|med|high|max.");
                return 3;
            }

            var curSnap = ReadCurveShaperSafe(cpu, archGen);
            int curLow = curSnap.Supported && tierIdx < curSnap.Tiers.Length ? curSnap.Tiers[tierIdx].Low : 0;
            int curMed = curSnap.Supported && tierIdx < curSnap.Tiers.Length ? curSnap.Tiers[tierIdx].Med : 0;
            int curHigh = curSnap.Supported && tierIdx < curSnap.Tiers.Length ? curSnap.Tiers[tierIdx].High : 0;

            if (opts.TryGetValue("low", out string? lowStr))
            {
                if (!int.TryParse(lowStr, NumberStyles.Integer, CultureInfo.InvariantCulture, out int lv))
                {
                    EmitError("INVALID_ARG", $"Invalid --low value '{lowStr}'.");
                    return 3;
                }
                curLow = Math.Clamp(lv, -50, 30);
            }
            if (opts.TryGetValue("med", out string? medStr))
            {
                if (!int.TryParse(medStr, NumberStyles.Integer, CultureInfo.InvariantCulture, out int mv))
                {
                    EmitError("INVALID_ARG", $"Invalid --med value '{medStr}'.");
                    return 3;
                }
                curMed = Math.Clamp(mv, -50, 30);
            }
            if (opts.TryGetValue("high", out string? highStr))
            {
                if (!int.TryParse(highStr, NumberStyles.Integer, CultureInfo.InvariantCulture, out int hv))
                {
                    EmitError("INVALID_ARG", $"Invalid --high value '{highStr}'.");
                    return 3;
                }
                curHigh = Math.Clamp(hv, -50, 30);
            }

            targets[tierIdx] = (curLow, curMed, curHigh);
        }
        else
        {
            EmitError("MISSING_ARG", "Specify --spec \"high:0,-6,-6;max:0,-3,-3\" or --tier <min|low|med|high|max|0..4> [--low <V>] [--med <V>] [--high <V>].");
            return 3;
        }

        SMU.Status lastStatus = SMU.Status.OK;
        foreach (var kv in targets.OrderBy(k => k.Key))
        {
            int tierIdx = kv.Key;
            var (low, med, high) = kv.Value;
            // CRITICAL ARGUMENT ORDER in ZenStates-Core SetCurveShaperMargin: (marginHigh, marginMedium, marginLow, frequencyTier)
            SMU.Status st = cpu.SetCurveShaperMargin(high, med, low, tierIdx);
            if (st != SMU.Status.OK)
            {
                lastStatus = st;
                Thread.Sleep(10);
                var errReadback = ReadCurveShaperSafe(cpu, archGen);
                EmitJson(new
                {
                    ok = false,
                    error = "CURVE_SHAPER_WRITE_REJECTED",
                    status = st.ToString(),
                    tiers = errReadback.Tiers
                });
                return 23;
            }
        }

        Thread.Sleep(10);
        var readback = ReadCurveShaperSafe(cpu, archGen);
        if (verify)
        {
            bool allMatched = readback.Supported && readback.Tiers.Length >= 5;
            if (allMatched)
            {
                foreach (var kv in targets)
                {
                    var rt = readback.Tiers[kv.Key];
                    if (rt.Low != kv.Value.low || rt.Med != kv.Value.med || rt.High != kv.Value.high)
                    {
                        allMatched = false;
                        break;
                    }
                }
            }

            if (!allMatched)
            {
                EmitJson(new
                {
                    ok = false,
                    error = "CURVE_SHAPER_WRITE_REJECTED",
                    status = lastStatus.ToString(),
                    tiers = readback.Tiers
                });
                return 23;
            }
        }

        EmitJson(new
        {
            ok = true,
            action = "set-cs",
            verified = verify,
            tiers = readback.Tiers
        });
        return 0;
    }

    private static int RunResetCs(Cpu cpu)
    {
        string archGen = GetArchGeneration(cpu);
        bool csSupported = string.Equals(archGen, "Zen5", StringComparison.OrdinalIgnoreCase) &&
            cpu.smu?.Rsmu != null &&
            cpu.smu.Rsmu.SMU_MSG_SetCurveShaperMargin != 0;

        if (!csSupported)
        {
            EmitJson(new
            {
                ok = true,
                action = "reset-cs",
                supported = false,
                skipped = true
            });
            return 0;
        }

        bool allWriteOk = true;
        for (int tierIdx = 0; tierIdx < 5; tierIdx++)
        {
            SMU.Status st = cpu.SetCurveShaperMargin(0, 0, 0, tierIdx);
            if (st != SMU.Status.OK)
                allWriteOk = false;
        }

        Thread.Sleep(10);
        var readback = ReadCurveShaperSafe(cpu, archGen);
        bool allZero = allWriteOk &&
            readback.Supported &&
            readback.Tiers.Length >= 5 &&
            readback.Tiers.All(t => t.Low == 0 && t.Med == 0 && t.High == 0);

        EmitJson(new
        {
            ok = allZero,
            action = "reset-cs",
            supported = true,
            verified = allZero,
            tiers = readback.Tiers
        });
        return allZero ? 0 : 23;
    }

    private static int RunGetCo(Cpu cpu)
    {
        var cores = GetActiveCores(cpu);
        var byLogical = new Dictionary<string, int?>();
        var detail = new List<object>();

        foreach (var c in cores)
        {
            int? offset = ReadCoreCo(cpu, c);
            byLogical[c.LogicalCore.ToString(CultureInfo.InvariantCulture)] = offset;
            detail.Add(new
            {
                logicalCore = c.LogicalCore,
                physicalSlot = c.PhysicalSlot,
                ccd = c.Ccd,
                ccx = c.Ccx,
                offset
            });
        }

        bool hasNonZeroCo = byLogical.Values.Any(v => v.HasValue && v.Value != 0);

        EmitJson(new
        {
            ok = true,
            timestampUtc = DateTime.UtcNow.ToString("O"),
            hasNonZeroCo,
            offsetsByLogical = byLogical,
            cores = detail
        });
        return 0;
    }

    private static int RunSetCo(Cpu cpu, Dictionary<string, string> opts)
    {
        var cores = GetActiveCores(cpu);
        var (coMin, coMax) = GetCoRange(cpu);
        bool verify = !opts.ContainsKey("no-verify");

        var targets = new Dictionary<int, int>();

        if (opts.TryGetValue("all", out string? allStr))
        {
            if (!int.TryParse(allStr, out int allVal))
            {
                EmitError("INVALID_ARG", $"Invalid --all value '{allStr}'.");
                return 3;
            }
            if (allVal < coMin || allVal > coMax)
            {
                EmitError("OUT_OF_RANGE", $"CO offset {allVal} outside valid range [{coMin}, {coMax}].");
                return 4;
            }
            foreach (var c in cores)
                targets[c.LogicalCore] = allVal;
        }
        else if (opts.TryGetValue("map", out string? mapStr))
        {
            var parts = mapStr.Split(',', StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries);
            for (int i = 0; i < parts.Length; i++)
            {
                int logicalIdx;
                int offsetVal;
                if (parts[i].Contains(':'))
                {
                    var kv = parts[i].Split(':');
                    if (kv.Length != 2 || !int.TryParse(kv[0], out logicalIdx) || !int.TryParse(kv[1], out offsetVal))
                    {
                        EmitError("INVALID_ARG", $"Invalid map entry '{parts[i]}'. Expected '<core>:<offset>'.");
                        return 3;
                    }
                }
                else
                {
                    logicalIdx = i;
                    if (!int.TryParse(parts[i], out offsetVal))
                    {
                        EmitError("INVALID_ARG", $"Invalid offset entry '{parts[i]}'.");
                        return 3;
                    }
                }

                if (logicalIdx < 0 || logicalIdx >= cores.Count)
                {
                    EmitError("INVALID_CORE", $"Logical core {logicalIdx} out of range [0..{cores.Count - 1}].");
                    return 4;
                }
                if (offsetVal < coMin || offsetVal > coMax)
                {
                    EmitError("OUT_OF_RANGE", $"CO offset {offsetVal} for core {logicalIdx} outside [{coMin}, {coMax}].");
                    return 4;
                }
                targets[logicalIdx] = offsetVal;
            }
        }
        else if (opts.TryGetValue("core", out string? coreStr) && opts.TryGetValue("offset", out string? offStr))
        {
            if (!int.TryParse(coreStr, out int logicalIdx) || !int.TryParse(offStr, out int offsetVal))
            {
                EmitError("INVALID_ARG", "Expected integer values for --core and --offset.");
                return 3;
            }
            if (logicalIdx < 0 || logicalIdx >= cores.Count)
            {
                EmitError("INVALID_CORE", $"Logical core {logicalIdx} out of range [0..{cores.Count - 1}].");
                return 4;
            }
            if (offsetVal < coMin || offsetVal > coMax)
            {
                EmitError("OUT_OF_RANGE", $"CO offset {offsetVal} outside valid range [{coMin}, {coMax}].");
                return 4;
            }
            targets[logicalIdx] = offsetVal;
        }
        else
        {
            EmitError("MISSING_ARG", "Specify --all <V>, --map \"0:-20,...\", or --core <L> --offset <V>.");
            return 3;
        }

        return ApplyAndVerifyCoTargets(cpu, cores, targets, verify, opts);
    }

    private static int RunIsolateCo(Cpu cpu, Dictionary<string, string> opts)
    {
        var cores = GetActiveCores(cpu);
        var (coMin, coMax) = GetCoRange(cpu);
        bool verify = !opts.ContainsKey("no-verify");

        if (!opts.TryGetValue("core", out string? coreStr) || !opts.TryGetValue("offset", out string? offStr) ||
            !int.TryParse(coreStr, out int targetCore) || !int.TryParse(offStr, out int offsetVal))
        {
            EmitError("INVALID_ARG", "isolate-co requires --core <L> --offset <V>.");
            return 3;
        }
        if (targetCore < 0 || targetCore >= cores.Count)
        {
            EmitError("INVALID_CORE", $"Logical core {targetCore} out of range [0..{cores.Count - 1}].");
            return 4;
        }
        if (offsetVal < coMin || offsetVal > coMax)
        {
            EmitError("OUT_OF_RANGE", $"CO offset {offsetVal} outside [{coMin}, {coMax}].");
            return 4;
        }

        var targets = new Dictionary<int, int>();
        foreach (var c in cores)
            targets[c.LogicalCore] = c.LogicalCore == targetCore ? offsetVal : 0;

        return ApplyAndVerifyCoTargets(cpu, cores, targets, verify, opts);
    }

    private static bool IsFmaxClampAllowedOnCpu(Cpu cpu, List<CoreDescriptor>? cores, Dictionary<string, string>? opts, out string skipNote)
    {
        string cpuName = cpu.info.cpuName?.Trim() ?? string.Empty;
        bool isX3d = cpuName.Contains("X3D", StringComparison.OrdinalIgnoreCase);
        bool isZen5OrNewer = cpu.info.family >= Cpu.Family.FAMILY_1AH;

        // Zen 4 7000X3D (7800X3D/7900X3D/7950X3D) locks FMax SMU mailbox unconditionally
        if (isX3d && !isZen5OrNewer)
        {
            skipNote = "skipped_locked_7000x3d";
            return false;
        }

        bool forceClamp = opts != null && opts.TryGetValue("force-fmax-clamp", out string? fc) &&
            !string.Equals(fc, "false", StringComparison.OrdinalIgnoreCase);

        int activeCcds = (cores != null && cores.Count > 0)
            ? cores.Select(c => c.Ccd).Distinct().Count()
            : (int)Math.Max(1u, cpu.info.topology.ccds);
        int activeCoreCount = (cores != null && cores.Count > 0)
            ? cores.Count
            : (int)Math.Max(1u, cpu.info.topology.cores);

        // Dual-CCD X3D (9900X3D/9950X3D) has asymmetric CCD0/CCD1 boost ceilings; global SetFMax can flatten
        // CCD ceilings or clobber BIOS +200 MHz PBO override unless explicitly forced via --force-fmax-clamp.
        if (isX3d && (activeCcds >= 2 || activeCoreCount > 8) && !forceClamp)
        {
            skipNote = "skipped_dual_ccd_x3d";
            return false;
        }

        skipNote = string.Empty;
        return true;
    }

    private sealed class FmaxClampScope : IDisposable
    {
        private readonly Cpu _cpu;
        private readonly bool _keepClamped;
        private bool _disposed;
        public uint RequestedClampMhz { get; }
        public uint OriginalFmaxMhz { get; }
        public uint RestoreTargetMhz { get; }
        public bool Applied { get; }
        public bool Restored { get; private set; }
        public uint RestoreReadbackMhz { get; private set; }
        public bool RestoreMismatch { get; private set; }
        public string Note { get; }

        public FmaxClampScope(Cpu cpu, Dictionary<string, string>? opts, List<CoreDescriptor>? cores = null)
        {
            _cpu = cpu;
            _keepClamped = opts != null && opts.TryGetValue("keep-clamped", out string? kc) &&
                !string.Equals(kc, "false", StringComparison.OrdinalIgnoreCase);

            uint reqClamp = 0;
            if (opts != null && opts.TryGetValue("clamp-fmax", out string? clampStr) &&
                uint.TryParse(clampStr, NumberStyles.Integer, CultureInfo.InvariantCulture, out uint parsedClamp) &&
                parsedClamp > 0)
            {
                reqClamp = Math.Clamp(parsedClamp, 2500u, 6500u);
            }
            RequestedClampMhz = reqClamp;

            uint explicitRestore = 0;
            if (opts != null && opts.TryGetValue("restore-fmax", out string? restStr) &&
                uint.TryParse(restStr, NumberStyles.Integer, CultureInfo.InvariantCulture, out uint parsedRest) &&
                parsedRest >= 3000u && parsedRest <= 8000u)
            {
                explicitRestore = parsedRest;
            }

            if (reqClamp == 0 && explicitRestore == 0)
            {
                Note = "disabled";
                return;
            }

            if (!IsFmaxClampAllowedOnCpu(cpu, cores, opts, out string skipNote))
            {
                Note = skipNote;
                return;
            }

            OriginalFmaxMhz = SafeCall(() => cpu.GetFMax());
            RestoreTargetMhz = explicitRestore > 0 ? explicitRestore : OriginalFmaxMhz;

            if (reqClamp > 0 && OriginalFmaxMhz > reqClamp && OriginalFmaxMhz <= 8000u)
            {
                bool ok = SafeCall(() => cpu.SetFMax(reqClamp));
                if (ok)
                {
                    Applied = true;
                    Note = _keepClamped ? "clamped_held" : "clamped";
                    Thread.Sleep(10);
                }
                else
                {
                    Note = "smu_rejected";
                }
            }
            else if (reqClamp > 0 && OriginalFmaxMhz > 0 && OriginalFmaxMhz <= reqClamp)
            {
                Note = "already_clamped";
            }
            else if (explicitRestore > 0)
            {
                Note = "restore_only";
            }
            else
            {
                Note = "unavailable";
            }
        }

        public void Dispose()
        {
            if (_disposed)
                return;
            _disposed = true;
            if (_keepClamped)
                return;
            if ((Applied || RestoreTargetMhz > OriginalFmaxMhz) && RestoreTargetMhz >= 3000u && RestoreTargetMhz <= 8000u)
            {
                bool ok = SafeCall(() => _cpu.SetFMax(RestoreTargetMhz));
                if (ok)
                    Thread.Sleep(5);
                uint rb = SafeCall(() => _cpu.GetFMax());
                if ((!ok) || (rb > 0u && rb + 25u < RestoreTargetMhz))
                {
                    // Retry once in case SMU mailbox was momentarily busy; verify readback so +200 MHz boost is never silently lost
                    Thread.Sleep(10);
                    ok = SafeCall(() => _cpu.SetFMax(RestoreTargetMhz));
                    if (ok)
                        Thread.Sleep(5);
                    rb = SafeCall(() => _cpu.GetFMax());
                }
                RestoreReadbackMhz = rb;
                RestoreMismatch = (!ok) || (rb > 0u && rb + 25u < RestoreTargetMhz);
                Restored = ok && !RestoreMismatch;
            }
        }

        public object? ToSummaryOrNull()
        {
            if (RequestedClampMhz == 0 && RestoreTargetMhz == 0 && (string.IsNullOrEmpty(Note) || Note == "disabled"))
                return null;
            return new
            {
                requestedMhz = RequestedClampMhz,
                originalFmaxMhz = OriginalFmaxMhz,
                restoreTargetMhz = RestoreTargetMhz,
                restoreReadbackMhz = RestoreReadbackMhz,
                restoreMismatch = RestoreMismatch,
                applied = Applied,
                restored = Restored,
                keptClamped = _keepClamped,
                note = Note
            };
        }
    }

    private static int RunResetCo(Cpu cpu, Dictionary<string, string> opts)
    {
        var cores = GetActiveCores(cpu);
        using var clampScope = new FmaxClampScope(cpu, opts, cores);

        // Try fast all-core zero first, then verify per-core
        bool allOk = cpu.SetPsmMarginAllCores(0);
        var targets = cores.ToDictionary(c => c.LogicalCore, _ => 0);

        // If any core didn't reset to 0 (or all-core msg unsupported), set individually under the same clamp scope
        bool needsPerCore = !allOk || cores.Any(c => ReadCoreCo(cpu, c) != 0);
        if (needsPerCore)
            return ApplyAndVerifyCoTargets(cpu, cores, targets, verify: true, opts: opts, existingClampScope: clampScope);

        clampScope.Dispose();
        EmitJson(new
        {
            ok = true,
            action = "reset-co",
            verified = true,
            fmaxClamp = clampScope.ToSummaryOrNull(),
            offsetsByLogical = cores.ToDictionary(c => c.LogicalCore.ToString(CultureInfo.InvariantCulture), _ => 0)
        });
        return 0;
    }

    private static int ApplyAndVerifyCoTargets(
        Cpu cpu,
        List<CoreDescriptor> cores,
        Dictionary<int, int> targets,
        bool verify,
        Dictionary<string, string>? opts = null,
        FmaxClampScope? existingClampScope = null)
    {
        var results = new List<object>();
        bool allOk = true;
        FmaxClampScope? ownedClamp = existingClampScope == null ? new FmaxClampScope(cpu, opts, cores) : null;
        FmaxClampScope activeClamp = existingClampScope ?? ownedClamp!;

        try
        {
            foreach (var kv in targets.OrderBy(k => k.Key))
            {
                var c = cores[kv.Key];
                bool writeOk = WriteCoreCo(cpu, c, kv.Value);
                Thread.Sleep(5);
                int? readBack = verify ? ReadCoreCo(cpu, c) : null;
                bool match = !verify || (readBack.HasValue && readBack.Value == kv.Value);
                if (!writeOk || !match)
                    allOk = false;

                results.Add(new
                {
                    logicalCore = c.LogicalCore,
                    physicalSlot = c.PhysicalSlot,
                    requested = kv.Value,
                    writeOk,
                    readBack,
                    verified = match
                });
            }
        }
        finally
        {
            activeClamp.Dispose();
        }

        EmitJson(new
        {
            ok = allOk,
            timestampUtc = DateTime.UtcNow.ToString("O"),
            fmaxClamp = activeClamp.ToSummaryOrNull(),
            results
        });

        return allOk ? 0 : 20;
    }

    private static int RunSetPbo(Cpu cpu, Dictionary<string, string> opts)
    {
        var applied = new List<object>();
        bool allOk = true;
        bool isApu = IsApuType(cpu.smu);

        void Record(string name, object requested, bool ok, string status)
        {
            if (!ok) allOk = false;
            applied.Add(new { parameter = name, requested, ok, status });
        }

        if (opts.TryGetValue("ppt", out string? pptStr) && uint.TryParse(pptStr, out uint ppt))
        {
            var st = cpu.SetPPTLimit(ppt);
            Record("ppt_w", ppt, st == SMU.Status.OK, st.ToString());
            // On Phoenix/APU2, align SlowLimit & StapmLimit with PPT unless explicitly set separately
            if (isApu && !opts.ContainsKey("slow"))
            {
                var stSlow = cpu.SetSlowLimit(ppt);
                Record("slow_limit_w", ppt, stSlow == SMU.Status.OK, stSlow.ToString());
            }
            if (isApu && !opts.ContainsKey("stapm"))
            {
                var stStapm = cpu.SetStapmLimit(ppt);
                Record("stapm_limit_w", ppt, stStapm == SMU.Status.OK, stStapm.ToString());
            }
        }
        if (opts.TryGetValue("slow", out string? slowStr) && uint.TryParse(slowStr, out uint slow))
        {
            var st = cpu.SetSlowLimit(slow);
            Record("slow_limit_w", slow, st == SMU.Status.OK, st.ToString());
        }
        if (opts.TryGetValue("stapm", out string? stapmStr) && uint.TryParse(stapmStr, out uint stapm))
        {
            var st = cpu.SetStapmLimit(stapm);
            Record("stapm_limit_w", stapm, st == SMU.Status.OK, st.ToString());
        }
        if (opts.TryGetValue("tdc", out string? tdcStr) && uint.TryParse(tdcStr, out uint tdc))
        {
            var st = cpu.SetTDCVDDLimit(tdc);
            Record("tdc_a", tdc, st == SMU.Status.OK, st.ToString());
        }
        if (opts.TryGetValue("edc", out string? edcStr) && uint.TryParse(edcStr, out uint edc))
        {
            var st = cpu.SetEDCVDDLimit(edc);
            Record("edc_a", edc, st == SMU.Status.OK, st.ToString());
        }
        if (opts.TryGetValue("tctl", out string? tctlStr) && uint.TryParse(tctlStr, out uint tctl))
        {
            var st = cpu.SetTctlMax(tctl);
            Record("tctl_max_c", tctl, st == SMU.Status.OK, st.ToString());
        }
        if (opts.TryGetValue("fmax", out string? fmaxStr) && uint.TryParse(fmaxStr, out uint fmax))
        {
            bool ok = cpu.SetFMax(fmax);
            uint readFmax = SafeCall(() => cpu.GetFMax());
            Record("fmax_mhz", fmax, ok, ok ? $"OK (readback={readFmax})" : "FAILED");
        }
        if (opts.TryGetValue("scalar", out string? scalarStr) && uint.TryParse(scalarStr, out uint scalar))
        {
            scalar = Math.Clamp(scalar, 1u, 10u);
            var st = cpu.SetPBOScalar(scalar);
            Record("pbo_scalar", scalar, st == SMU.Status.OK, st.ToString());
        }

        if (applied.Count == 0)
        {
            EmitError("MISSING_ARG", "Specify at least one PBO option: --ppt, --slow, --stapm, --tdc, --edc, --tctl, --fmax, --scalar.");
            return 3;
        }

        EmitJson(new
        {
            ok = allOk,
            timestampUtc = DateTime.UtcNow.ToString("O"),
            applied
        });
        return allOk ? 0 : 21;
    }

    private sealed record KernelPerfSample(double BaseMhz, double PerfPct, double UtilPct)
    {
        public double ActiveClockMhz => BaseMhz * (PerfPct / 100.0);
        public double EffectiveClockMhz => BaseMhz * (UtilPct / 100.0);
        public double C0ResidencyPct => PerfPct > 0.1 ? Math.Clamp((UtilPct / PerfPct) * 100.0, 0.0, 100.0) : 0.0;
    }

    private static bool TryReadPdhDouble(IntPtr hCounter, out double value)
    {
        value = 0.0;
        if (hCounter == IntPtr.Zero)
            return false;

        uint status = PdhGetFormattedCounterValue(
            hCounter,
            PDH_FMT_DOUBLE | PDH_FMT_NOCAP100,
            out _,
            out PDH_FMT_COUNTERVALUE fmtVal);

        if (status != ERROR_SUCCESS)
            return false;
        if (fmtVal.CStatus != PDH_CSTATUS_VALID_DATA && fmtVal.CStatus != PDH_CSTATUS_NEW_DATA)
            return false;
        if (double.IsNaN(fmtVal.DoubleValue) || double.IsInfinity(fmtVal.DoubleValue))
            return false;

        value = fmtVal.DoubleValue;
        return true;
    }

    /// <summary>
    /// Reads Windows kernel-computed hardware APERF/MPERF/TSC performance counters for each active core
    /// using locale-independent Win32 PDH English counter names (PdhAddEnglishCounterW).
    /// % Processor Performance = 100 * dAPERF/dMPERF (active clock); % Processor Utility = 100 * dAPERF/dTSC (effective clock).
    /// Works reliably on all Windows UI languages and even when PawnIO restricts direct user-mode RDMSR on 0x10/0xE7/0xE8.
    /// </summary>
    private static Dictionary<int, KernelPerfSample> SampleKernelPerfCounters(List<CoreDescriptor> cores, int windowMs)
    {
        var result = new Dictionary<int, KernelPerfSample>();
        if (cores == null || cores.Count == 0)
            return result;

        IntPtr hQuery = IntPtr.Zero;
        try
        {
            if (PdhOpenQueryW(null, IntPtr.Zero, out hQuery) != ERROR_SUCCESS || hQuery == IntPtr.Zero)
            {
                hQuery = IntPtr.Zero;
                return result;
            }

            var counters = new List<(int logicalCore, IntPtr hPerf, IntPtr hUtil, IntPtr hFreq)>(cores.Count);
            foreach (var c in cores)
            {
                if (c.OsThreads == null || c.OsThreads.Length == 0)
                    continue;

                var (group, bitIndex) = GetProcessorGroupAndIndex(c.OsThreads[0]);
                string inst = string.Create(CultureInfo.InvariantCulture, $"{group},{bitIndex}");

                string perfPath = $@"\Processor Information({inst})\% Processor Performance";
                string utilPath = $@"\Processor Information({inst})\% Processor Utility";
                string freqPath = $@"\Processor Information({inst})\Processor Frequency";

                if (PdhAddEnglishCounterW(hQuery, perfPath, IntPtr.Zero, out IntPtr hPerf) != ERROR_SUCCESS || hPerf == IntPtr.Zero)
                    continue;
                if (PdhAddEnglishCounterW(hQuery, utilPath, IntPtr.Zero, out IntPtr hUtil) != ERROR_SUCCESS || hUtil == IntPtr.Zero)
                    continue;

                IntPtr hFreq = IntPtr.Zero;
                if (PdhAddEnglishCounterW(hQuery, freqPath, IntPtr.Zero, out IntPtr freqHandle) == ERROR_SUCCESS)
                    hFreq = freqHandle;

                counters.Add((c.LogicalCore, hPerf, hUtil, hFreq));
            }

            if (counters.Count == 0)
                return result;

            // Prime baseline counter sample
            if (PdhCollectQueryData(hQuery) != ERROR_SUCCESS)
                return result;

            Thread.Sleep(Math.Clamp(windowMs, 100, 10000));

            // Collect delta counter sample
            if (PdhCollectQueryData(hQuery) != ERROR_SUCCESS)
                return result;

            foreach (var item in counters)
            {
                if (!TryReadPdhDouble(item.hPerf, out double perfPct))
                    continue;
                if (!TryReadPdhDouble(item.hUtil, out double utilPct))
                    continue;

                double baseMhz = TryReadPdhDouble(item.hFreq, out double freqVal) && freqVal >= 500.0
                    ? freqVal
                    : 4200.0;

                result[item.logicalCore] = new KernelPerfSample(baseMhz, perfPct, utilPct);
            }
        }
        catch
        {
            // Best-effort fallback if PDH / perf counters are disabled
        }
        finally
        {
            if (hQuery != IntPtr.Zero)
            {
                try { _ = PdhCloseQuery(hQuery); } catch { /* ignore */ }
            }
        }
        return result;
    }

    private static int RunTelemetry(Cpu cpu, Dictionary<string, string> opts)
    {
        int samples = opts.TryGetValue("samples", out string? sStr) && int.TryParse(sStr, out int s) ? Math.Clamp(s, 1, 120) : 1;
        int intervalMs = opts.TryGetValue("interval-ms", out string? iStr) && int.TryParse(iStr, out int ms) ? Math.Clamp(ms, 100, 10000) : 250;
        bool includeSensors = opts.ContainsKey("include-sensors");

        var cores = GetActiveCores(cpu);
        var bclk = GetBclkSafe(cpu);
        int ccdsCount = cores.Count > 0
            ? cores.Select(c => c.Ccd).Distinct().Count()
            : (int)Math.Max(1, cpu.info.topology.ccds);
        bool hasCcd1 = ccdsCount > 1 || cores.Any(c => c.Ccd == 1);
        var sampleList = new List<object>();

        for (int n = 0; n < samples; n++)
        {
            var sw = Stopwatch.StartNew();
            var perfSamples = SampleKernelPerfCounters(cores, intervalMs);
            sw.Stop();

            try { cpu.RefreshPowerTable(); } catch { /* ignore */ }
            var tctl = SafeCall(() => cpu.GetCpuTemperature());
            var ccd0 = SafeCall(() => cpu.GetSingleCcdTemperature(0));
            float? ccd1 = hasCcd1 ? SafeCall(() => cpu.GetSingleCcdTemperature(1)) : null;
            var hwVid = SafeCall(() => cpu.GetCurrentHwVid());
            bool isSvi3 = cpu.smu.SMU_TYPE == SMU.SmuType.TYPE_APU2 ||
                (cpu.info.family > Cpu.Family.FAMILY_17H &&
                 cpu.smu.SMU_TYPE > SMU.SmuType.TYPE_CPU3 &&
                 cpu.smu.SMU_TYPE != SMU.SmuType.TYPE_APU0 &&
                 cpu.smu.SMU_TYPE != SMU.SmuType.TYPE_APU1);
            double? vcoreVidV = hwVid > 0
                ? (isSvi3
                    ? Utils.VidToVoltageSVI3((uint)hwVid)
                    : Math.Round(Utils.VidToVoltage((uint)hwVid), 4))
                : null;

            var coreMetrics = new List<object>();
            foreach (var c in cores)
            {
                double reportedMhz = Math.Round(cpu.GetCoreMulti(c.LogicalCore) * bclk, 1);
                double? effectiveMhz = null;
                double? activeClockMhz = null;
                double? c0Pct = null;
                double? stretchRatio = null;

                if (perfSamples.TryGetValue(c.LogicalCore, out var ps) && ps.PerfPct > 0)
                {
                    c0Pct = Math.Round(ps.C0ResidencyPct, 1);
                    effectiveMhz = Math.Round(ps.EffectiveClockMhz, 1);
                    activeClockMhz = Math.Round(ps.ActiveClockMhz, 1);
                    if (reportedMhz > 500 && ps.C0ResidencyPct >= 80.0)
                        stretchRatio = Math.Round(ps.ActiveClockMhz / reportedMhz, 4);
                }

                coreMetrics.Add(new
                {
                    logicalCore = c.LogicalCore,
                    physicalSlot = c.PhysicalSlot,
                    reportedClockMhz = reportedMhz,
                    effectiveClockMhz = effectiveMhz,
                    activeClockMhz = activeClockMhz,
                    c0ResidencyPct = c0Pct,
                    stretchRatio = stretchRatio,
                    coOffset = ReadCoreCo(cpu, c)
                });
            }

            List<object>? sensorsOut = null;
            if (includeSensors && cpu.systemInfo != null)
            {
                try
                {
                    cpu.systemInfo.UpdateSensors();
                    sensorsOut = new List<object>();
                    foreach (var grp in cpu.systemInfo.SensorGroups)
                    {
                        foreach (var sen in grp.Sensors)
                        {
                            if (sen.Value.HasValue)
                            {
                                sensorsOut.Add(new
                                {
                                    chip = grp.Name,
                                    name = sen.Name,
                                    type = sen.SensorType.ToString(),
                                    value = Math.Round(sen.Value.Value, 3)
                                });
                            }
                        }
                    }
                }
                catch { /* sensors are best-effort */ }
            }

            sampleList.Add(new
            {
                timestampUtc = DateTime.UtcNow.ToString("O"),
                windowMs = Math.Round(sw.Elapsed.TotalMilliseconds, 1),
                tctlC = tctl.HasValue ? Math.Round(tctl.Value, 2) : (double?)null,
                ccd0TempC = ccd0.HasValue ? Math.Round(ccd0.Value, 2) : (double?)null,
                ccd1TempC = ccd1.HasValue ? Math.Round(ccd1.Value, 2) : (double?)null,
                bclkMhz = Math.Round(bclk, 3),
                fclkMhz = cpu.powerTable != null ? Math.Round(cpu.powerTable.FCLK, 1) : (double?)null,
                uclkMhz = cpu.powerTable != null ? Math.Round(cpu.powerTable.UCLK, 1) : (double?)null,
                mclkMhz = cpu.powerTable != null ? Math.Round(cpu.powerTable.MCLK, 1) : (double?)null,
                vddcrSocV = cpu.powerTable != null ? Math.Round(cpu.powerTable.VDDCR_SOC, 4) : (double?)null,
                vcoreVidApproxV = vcoreVidV,
                cores = coreMetrics,
                sensors = sensorsOut
            });
        }

        EmitJson(new
        {
            ok = true,
            sampleCount = sampleList.Count,
            latest = sampleList[^1],
            samples = samples > 1 ? sampleList : null
        });
        return 0;
    }

    private static int RunSelfTest(Cpu cpu, Dictionary<string, string> opts)
    {
        bool safeWrite = opts.ContainsKey("safe-write");
        var checks = new List<object>();
        bool allOk = true;

        void AddCheck(string name, bool passed, object? detail = null)
        {
            if (!passed) allOk = false;
            checks.Add(new { name, passed, detail });
        }

        // 1. SMU test message
        bool smuPing = SafeCall(() => cpu.SendTestMessage(1, cpu.smu.Rsmu)) ||
                       SafeCall(() => cpu.SendTestMessage(1, cpu.smu.Mp1Smu));
        AddCheck("smu_mailbox_ping", smuPing, new { smuType = cpu.smu.SMU_TYPE.ToString(), codeName = cpu.info.codeName.ToString() });

        // 2. Topology (must match actual OS enabled physical cores)
        var cores = GetActiveCores(cpu);
        var (osCoreMap, _) = GetOsPhysicalCoreMap(null);
        int expectedOsCores = osCoreMap.Count;
        AddCheck("core_topology", cores.Count == expectedOsCores, new
        {
            activeCores = cores.Count,
            expectedOsCores,
            physicalSlots = cores.Select(c => c.PhysicalSlot).ToArray()
        });

        // 3. Temperature sensor
        var temp = SafeCall(() => cpu.GetCpuTemperature());
        AddCheck("temperature_read", temp.HasValue && temp.Value > 5 && temp.Value < 115, new { tctlC = temp });

        // 4. Kernel APERF/MPERF effective clock counter check
        var perfSamples = cores.Count > 0 ? SampleKernelPerfCounters(new List<CoreDescriptor> { cores[0] }, 250) : new Dictionary<int, KernelPerfSample>();
        bool perfOk = perfSamples.TryGetValue(0, out var ps0) && ps0.BaseMhz > 500 && ps0.PerfPct > 0;
        AddCheck("effective_clock_counters", perfOk, ps0 == null ? null : new
        {
            baseMhz = Math.Round(ps0.BaseMhz, 1),
            activeClockMhz = Math.Round(ps0.ActiveClockMhz, 1),
            effectiveClockMhz = Math.Round(ps0.EffectiveClockMhz, 1),
            c0ResidencyPct = Math.Round(ps0.C0ResidencyPct, 1)
        });

        // 5. CO Readback across all active cores
        var initialCo = cores.Select(c => new { c.LogicalCore, c.PhysicalSlot, offset = ReadCoreCo(cpu, c) }).ToList();
        bool coReadOk = initialCo.All(x => x.offset.HasValue);
        AddCheck("co_read_all_cores", coReadOk, initialCo);

        // 6. Optional non-destructive CO write/readback/restore roundtrip across EVERY active core
        // Proves bitmask routing works accurately across fused-slot gaps (e.g. slots 0,1,3,4,5,6 on 8400F)!
        if (safeWrite && coReadOk && cores.Count > 0)
        {
            var (coMin, _) = GetCoRange(cpu);
            var perCoreRoundtrips = new List<object>();
            bool allRoundtripsOk = true;

            for (int probeIdx = 0; probeIdx < cores.Count; probeIdx++)
            {
                var target = cores[probeIdx];
                int orig = initialCo[probeIdx].offset!.Value;
                int probe = orig > coMin ? orig - 1 : orig + 1;

                bool w1 = WriteCoreCo(cpu, target, probe);
                Thread.Sleep(15);
                var afterWrite = cores.Select(c => ReadCoreCo(cpu, c)).ToArray();
                bool isolated = afterWrite[probeIdx] == probe &&
                    Enumerable.Range(0, cores.Count).Where(i => i != probeIdx).All(i => afterWrite[i] == initialCo[i].offset);

                bool w2 = WriteCoreCo(cpu, target, orig);
                Thread.Sleep(15);
                int? restored = ReadCoreCo(cpu, target);
                bool restoreOk = w2 && restored == orig;

                bool stepOk = w1 && isolated && restoreOk;
                if (!stepOk) allRoundtripsOk = false;

                perCoreRoundtrips.Add(new
                {
                    logicalCore = probeIdx,
                    physicalSlot = target.PhysicalSlot,
                    writeOk = w1,
                    isolatedToTargetOnly = isolated,
                    restoreOk,
                    readAfterWrite = afterWrite
                });
            }

            AddCheck("co_safe_write_all_cores_roundtrip", allRoundtripsOk, perCoreRoundtrips);
        }

        EmitJson(new
        {
            ok = allOk,
            timestampUtc = DateTime.UtcNow.ToString("O"),
            cpuName = cpu.info.cpuName?.Trim(),
            libStatus = cpu.Status.ToString(),
            initErrors = cpu.InitErrors?.Select(e => e.ToString()).ToArray(),
            checks
        });
        return allOk ? 0 : 30;
    }

    /// <summary>
    /// Low-load / C-state / boost-drop and rapid load-to-idle cliff-drop transient stresser with deterministic golden checksum verification.
    /// Catches AMD Curve Optimizer idle, load-transition, and sudden dI/dt voltage-spike instability that 100%-load stressers miss.
    /// </summary>
    private static int RunPulse(Dictionary<string, string> opts)
    {
        if (!TryParseThreadsPerCoreOverride(opts, out int? threadsPerCoreOverride))
            return 3;

        int targetCore = 0;
        if (opts.TryGetValue("core", out string? cStr))
        {
            if (!int.TryParse(cStr, out targetCore))
            {
                EmitError("INVALID_ARG", $"Invalid --core value '{cStr}'. Expected integer core index or -1.");
                return 3;
            }
        }
        int durationSec = opts.TryGetValue("duration-sec", out string? dStr) && int.TryParse(dStr, out int d) ? Math.Clamp(d, 1, 86400) : 60;
        int requestedThreads = opts.TryGetValue("threads", out string? tStr) && int.TryParse(tStr, out int t) ? Math.Clamp(t, 1, 2) : 1;
        int seed = opts.TryGetValue("seed", out string? sStr) && int.TryParse(sStr, out int s) ? s : 1337;

        string mode = "mixed";
        if (opts.TryGetValue("mode", out string? modeRaw))
        {
            string mNorm = modeRaw.Trim().ToLowerInvariant();
            if (mNorm is not ("mixed" or "cliff"))
            {
                EmitError("INVALID_ARG", $"Invalid --mode value '{modeRaw}'. Expected 'mixed' or 'cliff'.");
                return 3;
            }
            mode = mNorm;
        }
        bool syncDrop = opts.TryGetValue("sync-drop", out string? sdVal) &&
            !string.Equals(sdVal, "false", StringComparison.OrdinalIgnoreCase);

        var (coreMap, detectedTpc) = GetOsPhysicalCoreMap(threadsPerCoreOverride);
        int physCores = coreMap.Count;

        if (targetCore < -1 || targetCore >= physCores)
        {
            EmitError("INVALID_CORE", $"Logical core {targetCore} out of range [-1, 0..{physCores - 1}].");
            return 4;
        }

        // Compute deterministic golden checksum for cliff-drop kernel once at startup
        ulong goldenCliff = ComputeCliffBurstKernel(seed ^ 0xC11F);

        var sw = Stopwatch.StartNew();
        long burstsCompleted = 0;
        long cliffDropsCompleted = 0;
        long errorCount = 0;
        string? firstError = null;
        int[] threadIds;

        if (mode == "cliff")
        {
            bool allCoreSync = (targetCore < 0) || syncDrop;
            if (allCoreSync)
            {
                var list = new List<int>(physCores);
                for (int i = 0; i < physCores; i++)
                    list.Add(coreMap[i][0]);
                threadIds = list.ToArray();
            }
            else
            {
                int[] coreThreads = coreMap[targetCore];
                int count = Math.Min(requestedThreads, coreThreads.Length);
                threadIds = new int[count];
                for (int i = 0; i < count; i++)
                    threadIds[i] = coreThreads[i];
            }

            int workerCount = threadIds.Length;
            int minBurstMs = allCoreSync ? 60 : 65;
            int maxBurstMs = allCoreSync ? 110 : 115;
            double durationMs = durationSec * 1000.0;
            double ticksPerMs = Stopwatch.Frequency / 1000.0;
            long currentBurstEndTicks = 0;
            int currentSleepMs = 0;
            int actualSleepMs = 0;
            int stopFlag = 0;
            var cliffRng = new Random(seed ^ 0x51F7);

            using var cts = new CancellationTokenSource();
            cts.CancelAfter(TimeSpan.FromSeconds(durationSec + 8));

            using var startBarrier = new Barrier(workerCount, _ =>
            {
                if (Volatile.Read(ref errorCount) > 0 || sw.Elapsed.TotalMilliseconds >= durationMs)
                {
                    Volatile.Write(ref stopFlag, 1);
                    return;
                }
                int burstMs = cliffRng.Next(minBurstMs, maxBurstMs + 1);
                int sleepMs = cliffRng.Next(40, 86);
                double remMs = durationMs - sw.Elapsed.TotalMilliseconds;
                double cappedBurstMs = Math.Max(1.0, Math.Min(burstMs, remMs));
                long endTicks = sw.ElapsedTicks + (long)(cappedBurstMs * ticksPerMs);
                Volatile.Write(ref currentBurstEndTicks, endTicks);
                Volatile.Write(ref currentSleepMs, sleepMs);
            });

            using var dropBarrier = new Barrier(workerCount, _ =>
            {
                Interlocked.Increment(ref burstsCompleted);
                Interlocked.Increment(ref cliffDropsCompleted);
                int remMs = (int)Math.Floor(durationMs - sw.Elapsed.TotalMilliseconds);
                if (remMs <= 0 || Volatile.Read(ref errorCount) > 0)
                {
                    Volatile.Write(ref actualSleepMs, 0);
                    Volatile.Write(ref stopFlag, 1);
                }
                else
                {
                    Volatile.Write(ref actualSleepMs, Math.Min(Volatile.Read(ref currentSleepMs), remMs));
                }
            });

            var workers = new Thread[workerCount];
            for (int i = 0; i < workerCount; i++)
            {
                int osThread = threadIds[i];
                int workerIdx = i;
                workers[i] = new Thread(() =>
                {
                    Thread.BeginThreadAffinity();
                    GROUP_AFFINITY? prevAff = null;
                    try
                    {
                        prevAff = PinCurrentThreadToLogicalProcessor(osThread);
                        while (!cts.IsCancellationRequested)
                        {
                            startBarrier.SignalAndWait(cts.Token);
                            if (Volatile.Read(ref stopFlag) != 0 || cts.IsCancellationRequested)
                                break;

                            long endTicks = Volatile.Read(ref currentBurstEndTicks);
                            do
                            {
                                ulong actual = ComputeCliffBurstKernel(seed ^ 0xC11F);
                                if (actual != goldenCliff)
                                {
                                    Interlocked.Increment(ref errorCount);
                                    Interlocked.CompareExchange(
                                        ref firstError,
                                        $"Cliff-drop checksum mismatch on OS thread {osThread} (burst {Volatile.Read(ref burstsCompleted)}): expected 0x{goldenCliff:X16}, got 0x{actual:X16}",
                                        null);
                                    try { cts.Cancel(); } catch { /* ignore */ }
                                    break;
                                }
                            } while (sw.ElapsedTicks < endTicks && !cts.IsCancellationRequested);

                            if (cts.IsCancellationRequested)
                                break;

                            dropBarrier.SignalAndWait(cts.Token);

                            int slp = Volatile.Read(ref actualSleepMs);
                            if (slp > 0 && !cts.IsCancellationRequested)
                            {
                                Thread.Sleep(slp);
                            }

                            if (Volatile.Read(ref stopFlag) != 0)
                                break;
                        }
                    }
                    catch (OperationCanceledException)
                    {
                        // Clean exit on peer error or timeout cancellation
                    }
                    catch (Exception ex)
                    {
                        Interlocked.Increment(ref errorCount);
                        Interlocked.CompareExchange(ref firstError, $"Cliff worker {workerIdx} (OS thread {osThread}) exception: {ex.Message}", null);
                        try { cts.Cancel(); } catch { /* ignore */ }
                    }
                    finally
                    {
                        if (prevAff.HasValue)
                            RestoreThreadAffinity(prevAff.Value);
                        Thread.EndThreadAffinity();
                    }
                })
                {
                    IsBackground = true,
                    Name = $"SmuCtl-PulseCliff-{workerIdx}"
                };
                workers[i].Start();
            }

            int joinTimeoutMs = Math.Max(5000, (durationSec + 10) * 1000);
            var joinSw = Stopwatch.StartNew();
            for (int i = 0; i < workerCount; i++)
            {
                int remJoin = Math.Max(100, joinTimeoutMs - (int)joinSw.ElapsedMilliseconds);
                if (!workers[i].Join(remJoin))
                {
                    try { cts.Cancel(); } catch { /* ignore */ }
                    workers[i].Join(1000);
                }
            }
        }
        else
        {
            if (targetCore < 0)
            {
                // Rotate across all physical cores (primary thread of every core, then SMT sibling if present & requested)
                var list = new List<int>(physCores * Math.Min(requestedThreads, detectedTpc));
                for (int i = 0; i < physCores; i++)
                    list.Add(coreMap[i][0]);
                if (requestedThreads >= 2)
                {
                    for (int i = 0; i < physCores; i++)
                    {
                        if (coreMap[i].Length >= 2)
                            list.Add(coreMap[i][1]);
                    }
                }
                threadIds = list.ToArray();
            }
            else
            {
                int[] coreThreads = coreMap[targetCore];
                threadIds = requestedThreads == 2 && coreThreads.Length >= 2
                    ? new[] { coreThreads[0], coreThreads[1] }
                    : new[] { coreThreads[0] };
            }

            // Compute deterministic golden checksums for 3 heavy kernel sizes once at startup
            ulong goldenSmall = ComputeDeterministicKernel(65536, seed);
            ulong goldenMed = ComputeDeterministicKernel(262144, seed ^ 0x5A5A);
            ulong goldenLarge = ComputeDeterministicKernel(1048576, seed ^ 0xA5A5);

            var rng = new Random(seed);
            int coreCursor = 0;
            Thread.BeginThreadAffinity();
            GROUP_AFFINITY? initialAffinity = null;
            try
            {
                while (sw.Elapsed.TotalSeconds < durationSec && Volatile.Read(ref errorCount) == 0)
                {
                    int burstMode = rng.Next(0, 5);
                    int activeThread = targetCore < 0
                        ? threadIds[coreCursor++ % threadIds.Length]
                        : threadIds[burstsCompleted % threadIds.Length];

                    var prev = PinCurrentThreadToLogicalProcessor(activeThread);
                    if (!initialAffinity.HasValue && prev.HasValue)
                        initialAffinity = prev;

                    if (burstMode == 4)
                    {
                        // Sharp 80-120ms continuous high-current SIMD/L2 burst -> immediate 45-90ms deep cliff drop
                        int burstMs = rng.Next(80, 121);
                        int sleepMs = rng.Next(45, 91);
                        double remBurstMs = durationSec * 1000.0 - sw.Elapsed.TotalMilliseconds;
                        double targetBurstMs = Math.Max(1.0, Math.Min(burstMs, remBurstMs));
                        var burstSw = Stopwatch.StartNew();
                        do
                        {
                            ulong actual = ComputeCliffBurstKernel(seed ^ 0xC11F);
                            if (actual != goldenCliff)
                            {
                                Interlocked.Increment(ref errorCount);
                                firstError = $"Cliff-drop checksum mismatch on OS thread {activeThread} (burst {burstsCompleted}): expected 0x{goldenCliff:X16}, got 0x{actual:X16}";
                                break;
                            }
                        } while (burstSw.Elapsed.TotalMilliseconds < targetBurstMs && sw.Elapsed.TotalSeconds < durationSec);

                        burstsCompleted++;
                        cliffDropsCompleted++;
                        if (Volatile.Read(ref errorCount) > 0)
                            break;

                        int remainingMs = (int)Math.Floor(durationSec * 1000.0 - sw.Elapsed.TotalMilliseconds);
                        if (remainingMs > 0)
                            Thread.Sleep(Math.Min(sleepMs, remainingMs));
                    }
                    else
                    {
                        int sleepMs = burstMode switch
                        {
                            0 => rng.Next(15, 60),    // rapid C1/boost flicker
                            1 => rng.Next(80, 250),   // medium C6 entry/exit
                            2 => rng.Next(300, 750),  // deep C6 sleep -> sudden peak single-core boost
                            _ => rng.Next(5, 25)      // ultra-fast load-line transient
                        };

                        int reps = rng.Next(8, 35);
                        int kSize = burstMode == 3 ? 1048576 : (burstMode == 1 ? 262144 : 65536);
                        int kSeed = kSize == 1048576 ? (seed ^ 0xA5A5) : (kSize == 262144 ? (seed ^ 0x5A5A) : seed);
                        ulong expected = kSize == 1048576 ? goldenLarge : (kSize == 262144 ? goldenMed : goldenSmall);

                        for (int r = 0; r < reps; r++)
                        {
                            ulong actual = ComputeDeterministicKernel(kSize, kSeed);
                            if (actual != expected)
                            {
                                Interlocked.Increment(ref errorCount);
                                firstError = $"Checksum mismatch on OS thread {activeThread} (burst {burstsCompleted}, size {kSize}): expected 0x{expected:X16}, got 0x{actual:X16}";
                                break;
                            }
                        }

                        burstsCompleted++;
                        if (Volatile.Read(ref errorCount) > 0)
                            break;

                        int remainingMs = (int)Math.Floor(durationSec * 1000.0 - sw.Elapsed.TotalMilliseconds);
                        if (remainingMs > 0)
                            Thread.Sleep(Math.Min(sleepMs, remainingMs));
                    }
                }
            }
            finally
            {
                if (initialAffinity.HasValue)
                    RestoreThreadAffinity(initialAffinity.Value);
                Thread.EndThreadAffinity();
            }
        }

        sw.Stop();
        bool ok = errorCount == 0;
        EmitJson(new
        {
            ok,
            command = "pulse",
            mode,
            targetCore,
            threadsPerCore = detectedTpc,
            threadIds,
            elapsedSec = Math.Round(sw.Elapsed.TotalSeconds, 2),
            burstsCompleted,
            cliffDropsCompleted,
            errorCount,
            firstError
        });
        return ok ? 0 : 42;
    }

    private static uint GetAmdSvi3VidSmnAddress()
    {
        if (!X86Base.IsSupported || !IsAmdCpu())
            return 0u;
        try
        {
            var (eax, _, _, _) = X86Base.CpuId(0x00000001, 0);
            uint u = unchecked((uint)eax);
            uint baseFam = (u >> 8) & 0xFu;
            uint extFam = (u >> 20) & 0xFFu;
            uint family = baseFam == 0xFu ? (baseFam + extFam) : baseFam;
            uint baseMod = (u >> 4) & 0xFu;
            uint extMod = (u >> 16) & 0xFu;
            uint model = (baseFam == 0x6u || baseFam == 0xFu) ? ((extMod << 4) | baseMod) : baseMod;

            if (family == 0x19u && (model is 0x74u or 0x75u or 0x78u or 0x7Cu))
                return 0x6F05Cu; // Phoenix / Hawk Point APU
            if (family == 0x1Au && (model is 0x20u or 0x24u or 0x60u or 0x68u or 0x70u))
                return 0x6F05Cu; // Strix Point / Krackan / Strix Halo APU
            if (family >= 0x19u)
                return 0x73014u; // Zen 4 / Zen 5 desktop/HEDT/EPYC SVI3 telemetry register
        }
        catch { /* ignore */ }
        return 0u;
    }

    private static RyzenSmu? TryOpenLightweightSvi3Reader(out uint vidSmnAddr)
    {
        vidSmnAddr = 0u;
        if (!IsAdministrator())
            return null;
        uint addr = GetAmdSvi3VidSmnAddress();
        if (addr == 0u)
            return null;
        try
        {
            if (!PawnIo.IsInstalled)
                return null;
            var smu = new RyzenSmu();
            if (!smu.IsLoaded)
            {
                smu.Dispose();
                return null;
            }
            vidSmnAddr = addr;
            return smu;
        }
        catch
        {
            return null;
        }
    }

    private static double? TrySampleSvi3LoadVidV(RyzenSmu? smu, uint vidSmnAddr)
    {
        if (smu == null || vidSmnAddr == 0u)
            return null;
        try
        {
            if (!smu.SmuReadReg(vidSmnAddr, out uint rawReg) || rawReg == 0xFFFFFFFFu)
                return null;
            uint vidRaw = (rawReg >> 6) & 0x1FFu;
            if (vidRaw < 51u || vidRaw > 281u)
                return null;
            double v = Utils.VidToVoltageSVI3(vidRaw);
            return (v >= 0.50 && v <= 1.65) ? Math.Round(v, 3) : null;
        }
        catch
        {
            return null;
        }
    }

    [MethodImpl(MethodImplOptions.AggressiveOptimization | MethodImplOptions.NoInlining)]
    private static ulong ComputeScalarPeakBurst(ulong seed, int iters)
    {
        ulong a = seed ^ 0x9E3779B97F4A7C15UL;
        ulong b = unchecked(seed * 0xBF58476D1CE4E5B9UL + 1UL);
        for (int i = 0; i < iters; i++)
        {
            a = unchecked((a ^ (b >> 13)) * 0x2545F4914F6CDD1DUL + (ulong)i);
            b = unchecked((b + a) ^ (a << 7));
        }
        return a ^ b;
    }

    /// <summary>
    /// Deterministic single-core or simultaneous all-core SIMD + FP64 + Int64 micro-benchmark.
    /// Single-core (--core L) detects per-core clock stretching, captures cool 3x20ms scalar peakEffectiveMhz,
    /// and samples SVI3 loadVidV; --all-cores benchmarks full multi-core throughput in seconds.
    /// </summary>
    private static int RunMicroBench(Dictionary<string, string> opts)
    {
        if (!TryParseThreadsPerCoreOverride(opts, out int? threadsPerCoreOverride))
            return 3;

        var (coreMap, detectedTpc) = GetOsPhysicalCoreMap(threadsPerCoreOverride);
        bool allCores = opts.TryGetValue("all-cores", out string? acVal) &&
                        !string.Equals(acVal, "false", StringComparison.OrdinalIgnoreCase);

        if (allCores)
            return RunAllCoreMicroBench(opts, coreMap, detectedTpc);

        int targetCore = 0;
        if (opts.TryGetValue("core", out string? cStr))
        {
            if (!int.TryParse(cStr, out targetCore))
            {
                EmitError("INVALID_ARG", $"Invalid --core value '{cStr}'. Expected integer core index.");
                return 3;
            }
        }
        int durationSec = opts.TryGetValue("duration-sec", out string? dStr) && int.TryParse(dStr, out int d) ? Math.Clamp(d, 1, 120) : 5;
        int fixedIter = opts.TryGetValue("iterations", out string? iStr) && int.TryParse(iStr, out int it) ? Math.Clamp(it, 10, 500000) : 0;
        int windowCount = opts.TryGetValue("windows", out string? wStr) && int.TryParse(wStr, out int wParsed) ? Math.Clamp(wParsed, 1, 5) : 1;

        if (targetCore < 0 || targetCore >= coreMap.Count)
        {
            EmitError("INVALID_CORE", $"Logical core {targetCore} out of range [0..{coreMap.Count - 1}].");
            return 4;
        }

        int osThread = coreMap[targetCore][0];
        int smtSiblingThread = coreMap[targetCore].Length > 1 ? coreMap[targetCore][1] : -1;

        IntPtr hPdhQuery = IntPtr.Zero;
        IntPtr hPerfCounter = IntPtr.Zero;
        IntPtr hFreqCounter = IntPtr.Zero;
        IntPtr hSibUtilCounter = IntPtr.Zero;
        bool pdhReady = false;
        try
        {
            if (PdhOpenQueryW(null, IntPtr.Zero, out hPdhQuery) == ERROR_SUCCESS && hPdhQuery != IntPtr.Zero)
            {
                var (group, bitIndex) = GetProcessorGroupAndIndex(osThread);
                string inst = string.Create(CultureInfo.InvariantCulture, $"{group},{bitIndex}");
                string perfPath = $@"\Processor Information({inst})\% Processor Performance";
                string freqPath = $@"\Processor Information({inst})\Processor Frequency";
                if (PdhAddEnglishCounterW(hPdhQuery, perfPath, IntPtr.Zero, out hPerfCounter) == ERROR_SUCCESS && hPerfCounter != IntPtr.Zero)
                {
                    _ = PdhAddEnglishCounterW(hPdhQuery, freqPath, IntPtr.Zero, out hFreqCounter);
                    if (smtSiblingThread >= 0)
                    {
                        var (sibGroup, sibBit) = GetProcessorGroupAndIndex(smtSiblingThread);
                        string sibInst = string.Create(CultureInfo.InvariantCulture, $"{sibGroup},{sibBit}");
                        string sibUtilPath = $@"\Processor Information({sibInst})\% Processor Utility";
                        _ = PdhAddEnglishCounterW(hPdhQuery, sibUtilPath, IntPtr.Zero, out hSibUtilCounter);
                    }
                    pdhReady = true;
                }
            }
        }
        catch
        {
            pdhReady = false;
        }

        using EventWaitHandle? holdEvent = TryOpenOptionalEvent(opts, "hold-event");
        bool holdSuspended = false;
        using RyzenSmu? svi3Smu = TryOpenLightweightSvi3Reader(out uint vidSmnAddr);

        Stopwatch sw;
        bool valid = true;
        long completed = 0;
        var windowMetrics = new List<object>(windowCount);
        var validAperfMhzList = new List<double>(windowCount);
        var validOpsPerAperfList = new List<double>(windowCount);
        var allAperfMhzList = new List<double>(windowCount);
        var allOpsPerAperfList = new List<double>(windowCount);
        int contendedWindows = 0;
        double peakEffectiveMhz = 0.0;
        double? loadVidV = null;

        Thread.BeginThreadAffinity();
        GROUP_AFFINITY? previousAffinity = null;
        ThreadPriority previousPriority = Thread.CurrentThread.Priority;
        try
        {
            previousAffinity = PinCurrentThreadToLogicalProcessor(osThread);
            try { Thread.CurrentThread.Priority = ThreadPriority.AboveNormal; } catch { /* best-effort */ }
            // Initial ~25ms handoff warmup while hold-c0 may still be active, then suspend hold-c0 so warmup & measurement run at 0% interference
            ulong golden = ComputeDeterministicKernel(262144, 4242);
            if (holdEvent != null)
            {
                var handoffSw = Stopwatch.StartNew();
                while (handoffSw.ElapsedMilliseconds < 25)
                    _ = ComputeDeterministicKernel(262144, 4242);
                try { holdEvent.Reset(); holdSuspended = true; } catch { /* best-effort */ }
            }

            // Cool 3-probe scalar peakEffectiveMhz burst (3 x 20ms BEFORE the hot FMA loop so 1T boost hits true cool FMax)
            if (pdhReady)
            {
                ulong scalarSink = 0x55AA3311UL;
                for (int p = 0; p < 3; p++)
                {
                    if (p > 0)
                        Thread.Sleep(5);
                    if (PdhCollectQueryData(hPdhQuery) != ERROR_SUCCESS)
                        break;
                    var pkSw = Stopwatch.StartNew();
                    while (pkSw.ElapsedMilliseconds < 20)
                        scalarSink ^= ComputeScalarPeakBurst(scalarSink ^ (ulong)(p + 1), 2048);
                    if (PdhCollectQueryData(hPdhQuery) == ERROR_SUCCESS &&
                        TryReadPdhDouble(hPerfCounter, out double pkPerfPct) && pkPerfPct > 0.0)
                    {
                        double pkBaseMhz = TryReadPdhDouble(hFreqCounter, out double pkFreqVal) && pkFreqVal >= 500.0
                            ? pkFreqVal
                            : 4200.0;
                        double pkEffMhz = Math.Round(pkBaseMhz * (pkPerfPct / 100.0), 1);
                        if (pkEffMhz > peakEffectiveMhz)
                            peakEffectiveMhz = pkEffMhz;
                    }
                }
                if (scalarSink == 0xFFFFFFFFFFFFFFFFUL)
                    GC.KeepAlive(scalarSink);
            }

            // Clean post-handoff warmup so core ramps to steady peak boost and JIT is completely hot with hold-c0 sleeping at 0% CPU
            int warmupMs = Math.Min(400, durationSec * 200);
            var warmSw = Stopwatch.StartNew();
            while (warmSw.ElapsedMilliseconds < warmupMs)
                _ = ComputeDeterministicKernel(262144, 4242);

            if (pdhReady)
            {
                if (PdhCollectQueryData(hPdhQuery) != ERROR_SUCCESS)
                    pdhReady = false;
            }

            IntPtr curThreadHandle = GetCurrentThread();
            sw = Stopwatch.StartNew();
            double windowTargetSec = (double)durationSec / windowCount;
            int baseWinIter = fixedIter > 0 ? Math.Max(1, fixedIter / windowCount) : 0;

            for (int w = 0; w < windowCount && valid; w++)
            {
                bool hasStartCycles = QueryThreadCycleTime(curThreadHandle, out ulong cycStart);
                var winSw = Stopwatch.StartNew();
                long winCompleted = 0;

                if (fixedIter > 0)
                {
                    int targetThisWin = (w == windowCount - 1) ? Math.Max(1, fixedIter - (int)completed) : baseWinIter;
                    for (int i = 0; i < targetThisWin; i++)
                    {
                        if (ComputeDeterministicKernel(262144, 4242) != golden)
                        {
                            valid = false;
                            break;
                        }
                        winCompleted++;
                        completed++;
                    }
                }
                else
                {
                    double winEndTotal = (w == windowCount - 1) ? durationSec : windowTargetSec * (w + 1);
                    while (sw.Elapsed.TotalSeconds < winEndTotal)
                    {
                        if (ComputeDeterministicKernel(262144, 4242) != golden)
                        {
                            valid = false;
                            break;
                        }
                        winCompleted++;
                        completed++;
                    }
                }

                winSw.Stop();
                ulong cycEnd = 0;
                bool hasEndCycles = hasStartCycles && QueryThreadCycleTime(curThreadHandle, out cycEnd) && cycEnd >= cycStart;
                double winElapsed = winSw.Elapsed.TotalSeconds;
                double winOpsPerSec = winElapsed > 0.0 ? winCompleted / winElapsed : 0.0;
                double winAperfMhz = 0.0;
                double winOpsPerAperf = 0.0;
                double sibUtilPct = 0.0;
                double baseMhzUsed = 4200.0;

                if (pdhReady && PdhCollectQueryData(hPdhQuery) == ERROR_SUCCESS)
                {
                    if (hSibUtilCounter != IntPtr.Zero && TryReadPdhDouble(hSibUtilCounter, out double sibVal) && sibVal >= 0.0)
                    {
                        sibUtilPct = Math.Round(sibVal, 1);
                    }
                    if (TryReadPdhDouble(hPerfCounter, out double perfPct) && perfPct > 0.0)
                    {
                        baseMhzUsed = TryReadPdhDouble(hFreqCounter, out double freqVal) && freqVal >= 500.0
                            ? freqVal
                            : 4200.0;
                        winAperfMhz = Math.Round(baseMhzUsed * (perfPct / 100.0), 1);
                    }
                }

                // Hardware cycle-accurate thread residency via QueryThreadCycleTime (excludes preemption & ISR/DPC without 15.6ms tick quantization)
                double threadCpuRatio = 1.0;
                if (hasEndCycles && winElapsed > 0.0 && baseMhzUsed >= 500.0)
                {
                    double expectedTscCycles = winElapsed * baseMhzUsed * 1_000_000.0;
                    if (expectedTscCycles > 0.0)
                    {
                        threadCpuRatio = Math.Clamp((cycEnd - cycStart) / expectedTscCycles, 0.0, 1.0);
                    }
                }

                // Compensate mild preemption (< 15%) using cycle-accurate thread residency, and flag heavy contention (>= 15% lost or SMT sibling active)
                bool contended = (threadCpuRatio < 0.85) || (sibUtilPct > 15.0);
                double effectiveOpsPerSec = (threadCpuRatio >= 0.85 && threadCpuRatio < 0.995)
                    ? (winOpsPerSec / threadCpuRatio)
                    : winOpsPerSec;

                if (winAperfMhz > 500.0 && effectiveOpsPerSec > 0.0)
                {
                    winOpsPerAperf = Math.Round((effectiveOpsPerSec * 1000.0) / winAperfMhz, 4);
                }

                if (contended)
                    contendedWindows++;

                if (winAperfMhz > 500.0 && winOpsPerAperf > 0.0)
                {
                    allAperfMhzList.Add(winAperfMhz);
                    allOpsPerAperfList.Add(winOpsPerAperf);
                    if (!contended)
                    {
                        validAperfMhzList.Add(winAperfMhz);
                        validOpsPerAperfList.Add(winOpsPerAperf);
                    }
                }

                windowMetrics.Add(new
                {
                    windowIdx = w,
                    completedUnits = winCompleted,
                    elapsedSec = Math.Round(winElapsed, 4),
                    threadCpuRatio = Math.Round(threadCpuRatio, 4),
                    siblingUtilPct = sibUtilPct,
                    contended,
                    scoreOpsPerSec = Math.Round(winOpsPerSec, 3),
                    aperfClockMhz = winAperfMhz,
                    opsPerAperf = winOpsPerAperf
                });
            }
            // Sample SVI3 loadVidV while core is still actively hot under load before exiting FMA path
            if (svi3Smu != null)
            {
                _ = ComputeDeterministicKernel(32768, 4242);
                loadVidV = TrySampleSvi3LoadVidV(svi3Smu, vidSmnAddr);
            }
            sw.Stop();
        }
        finally
        {
            if (holdEvent != null && holdSuspended)
            {
                try { holdEvent.Set(); } catch { /* ignore */ }
                // Brief 5ms overlap spin so hold-c0 wakes and owns C0 before bench unpins/exits
                var wakeSw = Stopwatch.StartNew();
                while (wakeSw.ElapsedMilliseconds < 5)
                    _ = ComputeDeterministicKernel(16384, 4242);
            }
            try { Thread.CurrentThread.Priority = previousPriority; } catch { /* ignore */ }
            if (previousAffinity.HasValue)
                RestoreThreadAffinity(previousAffinity.Value);
            Thread.EndThreadAffinity();
            if (hPdhQuery != IntPtr.Zero)
            {
                try { _ = PdhCloseQuery(hPdhQuery); } catch { /* ignore */ }
            }
        }

        double ComputeMedian(List<double> vals)
        {
            if (vals.Count == 0) return 0.0;
            vals.Sort();
            int mid = vals.Count / 2;
            return (vals.Count % 2 == 1) ? vals[mid] : Math.Round((vals[mid - 1] + vals[mid]) / 2.0, 4);
        }

        bool allWindowsContended = allOpsPerAperfList.Count > 0 && validOpsPerAperfList.Count == 0;
        var aperfSummaryList = validAperfMhzList.Count > 0 ? validAperfMhzList : allAperfMhzList;
        var opaSummaryList = validOpsPerAperfList.Count > 0 ? validOpsPerAperfList : allOpsPerAperfList;
        double opsPerSec = sw.Elapsed.TotalSeconds > 0 ? completed / sw.Elapsed.TotalSeconds : 0;
        double medianAperfMhz = Math.Round(ComputeMedian(aperfSummaryList), 1);
        double maxSustainedAperfMhz = aperfSummaryList.Count > 0 ? aperfSummaryList.Max() : 0.0;
        peakEffectiveMhz = Math.Round(Math.Max(peakEffectiveMhz, Math.Max(medianAperfMhz, maxSustainedAperfMhz)), 1);
        double medianOpsPerAperf = Math.Round(ComputeMedian(opaSummaryList), 4);
        EmitJson(new
        {
            ok = valid,
            command = "bench",
            allCores = false,
            targetCore,
            osThread,
            threadsPerCore = detectedTpc,
            completedUnits = completed,
            elapsedSec = Math.Round(sw.Elapsed.TotalSeconds, 4),
            scoreOpsPerSec = Math.Round(opsPerSec, 3),
            aperfClockMhz = medianAperfMhz,
            peakEffectiveMhz,
            loadVidV,
            opsPerAperf = medianOpsPerAperf,
            windowCount,
            contendedWindows,
            allWindowsContended,
            windowMetrics,
            holdEventHandedOff = holdSuspended,
            checksumValid = valid
        });
        return valid ? 0 : 42;
    }

    private static int RunAllCoreMicroBench(Dictionary<string, string> opts, List<int[]> coreMap, int detectedTpc)
    {
        int durationSec = opts.TryGetValue("duration-sec", out string? dStr) && int.TryParse(dStr, out int d) ? Math.Clamp(d, 1, 120) : 5;
        int coreCount = coreMap.Count;
        int warmupMs = Math.Min(350, durationSec * 150);
        using EventWaitHandle? holdEvent = TryOpenOptionalEvent(opts, "hold-event");
        using RyzenSmu? svi3Smu = TryOpenLightweightSvi3Reader(out uint vidSmnAddr);
        double? loadVidV = null;
        int holdSuspendedFlag = 0;
        int holdReArmedFlag = 0;

        // Compute deterministic golden checksum once on the coordinator thread
        ulong golden = ComputeDeterministicKernel(262144, 4242);

        var completedUnits = new long[coreCount];
        var workerValid = new bool[coreCount];
        var osThreads = new int[coreCount];
        for (int i = 0; i < coreCount; i++)
        {
            osThreads[i] = coreMap[i][0];
            workerValid[i] = true;
        }

        using var handoffReady = new CountdownEvent(coreCount);
        using var readyEvent = new CountdownEvent(coreCount);
        using var startGate = new ManualResetEventSlim(false);
        var sw = new Stopwatch();
        var threads = new Thread[coreCount];

        for (int i = 0; i < coreCount; i++)
        {
            int idx = i;
            int threadId = osThreads[i];
            threads[i] = new Thread(() =>
            {
                bool handoffSignaled = false;
                bool signaled = false;
                Thread.BeginThreadAffinity();
                GROUP_AFFINITY? previousAffinity = null;
                try
                {
                    previousAffinity = PinCurrentThreadToLogicalProcessor(threadId);

                    // Initial ~25ms handoff warmup so all cores own C0 before hold-c0 is suspended
                    if (holdEvent != null)
                    {
                        var hSw = Stopwatch.StartNew();
                        while (hSw.ElapsedMilliseconds < 25)
                            _ = ComputeDeterministicKernel(262144, 4242);
                    }
                    handoffReady.Signal();
                    handoffSignaled = true;

                    // Brief warmup to bring all cores up to sustained all-core boost with hold-c0 asleep at 0% CPU
                    var warmSw = Stopwatch.StartNew();
                    while (warmSw.ElapsedMilliseconds < warmupMs)
                        _ = ComputeDeterministicKernel(262144, 4242);

                    readyEvent.Signal();
                    signaled = true;
                    startGate.Wait();

                    long localCompleted = 0;
                    bool localValid = true;
                    while (sw.Elapsed.TotalSeconds < durationSec)
                    {
                        if (ComputeDeterministicKernel(262144, 4242) != golden)
                        {
                            localValid = false;
                            break;
                        }
                        localCompleted++;
                    }

                    completedUnits[idx] = localCompleted;
                    workerValid[idx] = localValid;
                }
                catch
                {
                    workerValid[idx] = false;
                }
                finally
                {
                    if (holdEvent != null && Volatile.Read(ref holdSuspendedFlag) == 1)
                    {
                        if (Interlocked.Exchange(ref holdReArmedFlag, 1) == 0)
                        {
                            try { holdEvent.Set(); } catch { /* ignore */ }
                        }
                        var wakeSw = Stopwatch.StartNew();
                        while (wakeSw.ElapsedMilliseconds < 5)
                            _ = ComputeDeterministicKernel(16384, 4242);
                    }
                    if (previousAffinity.HasValue)
                        RestoreThreadAffinity(previousAffinity.Value);
                    Thread.EndThreadAffinity();
                    if (!handoffSignaled)
                        handoffReady.Signal();
                    if (!signaled)
                        readyEvent.Signal();
                }
            })
            {
                IsBackground = false,
                Name = $"SmuCtl-BenchCore-{idx}"
            };
            threads[i].Start();
        }

        try
        {
            handoffReady.Wait();
            if (holdEvent != null)
            {
                try
                {
                    holdEvent.Reset();
                    Volatile.Write(ref holdSuspendedFlag, 1);
                }
                catch { /* best-effort */ }
            }

            readyEvent.Wait();
            sw.Start();
            startGate.Set();

            if (svi3Smu != null)
            {
                int vidDelayMs = Math.Clamp(durationSec * 400, 150, 1200);
                Thread.Sleep(vidDelayMs);
                loadVidV = TrySampleSvi3LoadVidV(svi3Smu, vidSmnAddr);
            }

            for (int i = 0; i < coreCount; i++)
                threads[i].Join();
        }
        finally
        {
            if (holdEvent != null && Volatile.Read(ref holdSuspendedFlag) == 1 && Interlocked.Exchange(ref holdReArmedFlag, 1) == 0)
            {
                try { holdEvent.Set(); } catch { /* ignore */ }
            }
        }

        sw.Stop();

        double elapsedSec = sw.Elapsed.TotalSeconds;
        bool checksumValid = workerValid.All(v => v);
        long totalUnits = completedUnits.Sum();
        var perCoreOpsPerSec = new double[coreCount];
        for (int i = 0; i < coreCount; i++)
            perCoreOpsPerSec[i] = elapsedSec > 0 ? Math.Round(completedUnits[i] / elapsedSec, 3) : 0.0;

        double totalScoreOpsPerSec = elapsedSec > 0 ? Math.Round(totalUnits / elapsedSec, 3) : 0.0;

        EmitJson(new
        {
            ok = checksumValid,
            command = "bench",
            allCores = true,
            coreCount,
            threadsPerCore = detectedTpc,
            osThreads,
            completedUnits = totalUnits,
            elapsedSec = Math.Round(elapsedSec, 4),
            totalScoreOpsPerSec,
            perCoreOpsPerSec,
            loadVidV,
            holdEventHandedOff = (Volatile.Read(ref holdSuspendedFlag) == 1),
            checksumValid
        });
        return checksumValid ? 0 : 42;
    }

    private static EventWaitHandle? TryOpenOptionalEvent(Dictionary<string, string> opts, string optName)
    {
        if (!opts.TryGetValue(optName, out string? evName) || string.IsNullOrWhiteSpace(evName))
            return null;
        try
        {
            return EventWaitHandle.OpenExisting(evName.Trim());
        }
        catch
        {
            return null;
        }
    }

    private static bool IsParentProcessDead(IntPtr hParent, int parentPid)
    {
        if (parentPid <= 0)
            return false;
        if (hParent != IntPtr.Zero)
            return WaitForSingleObject(hParent, 0) == WAIT_OBJECT_0;
        try
        {
            using var p = Process.GetProcessById(parentPid);
            try
            {
                return p.HasExited;
            }
            catch (System.ComponentModel.Win32Exception)
            {
                // Process exists in the OS table (GetProcessById succeeded) but is higher-integrity/protected
                return false;
            }
            catch (InvalidOperationException)
            {
                return true;
            }
        }
        catch (ArgumentException)
        {
            return true;
        }
        catch
        {
            return false;
        }
    }

    /// <summary>
    /// Non-elevated pinned user-mode C0 warm-handoff spin bridge.
    /// Keeps target physical core(s) awake in C0 with a light register-only ALU loop while --event is signaled
    /// (preventing C6 sleep and VRM voltage cliffs across SMU CO writes and stress-worker transitions),
    /// and sleeps at 0.000% CPU via WaitHandle.WaitAny while --event is reset.
    /// </summary>
    private static int RunHoldC0(Dictionary<string, string> opts)
    {
        if (!TryParseThreadsPerCoreOverride(opts, out int? threadsPerCoreOverride))
            return 3;

        if (!opts.TryGetValue("cores", out string? coresSpec) || string.IsNullOrWhiteSpace(coresSpec))
        {
            EmitError("INVALID_ARG", "hold-c0 requires --cores <0|0,1,...|all>.");
            return 3;
        }
        opts.TryGetValue("event", out string? eventName);
        opts.TryGetValue("stop-file", out string? stopFilePath);
        string? trimmedEventName = string.IsNullOrWhiteSpace(eventName) ? null : eventName.Trim();
        string? trimmedStopFile = string.IsNullOrWhiteSpace(stopFilePath) ? null : stopFilePath.Trim();
        if (trimmedEventName == null && trimmedStopFile == null)
        {
            EmitError("INVALID_ARG", "hold-c0 requires --event <name> (or --stop-file <path>).");
            return 3;
        }

        var (coreMap, detectedTpc) = GetOsPhysicalCoreMap(threadsPerCoreOverride);
        var targetCores = new List<int>();
        string trimmedCores = coresSpec.Trim();
        if (string.Equals(trimmedCores, "all", StringComparison.OrdinalIgnoreCase))
        {
            for (int c = 0; c < coreMap.Count; c++)
                targetCores.Add(c);
        }
        else
        {
            var seen = new HashSet<int>();
            foreach (string tok in trimmedCores.Split(',', StringSplitOptions.RemoveEmptyEntries))
            {
                if (!int.TryParse(tok.Trim(), NumberStyles.Integer, CultureInfo.InvariantCulture, out int cIdx))
                {
                    EmitError("INVALID_ARG", $"Invalid core index '{tok}' in --cores '{coresSpec}'.");
                    return 3;
                }
                if (cIdx < 0 || cIdx >= coreMap.Count)
                {
                    EmitError("INVALID_CORE", $"Core index {cIdx} out of range [0..{coreMap.Count - 1}].");
                    return 4;
                }
                if (seen.Add(cIdx))
                    targetCores.Add(cIdx);
            }
            targetCores.Sort();
        }

        if (targetCores.Count == 0)
        {
            EmitError("INVALID_ARG", "hold-c0 resolved zero target cores.");
            return 3;
        }

        // --max-sec 0 means unlimited duration until --stop-file, --exit-event, or --parent-pid exits;
        // positive values remain clamped to [1..600] seconds.
        int maxSec = 0;
        if (opts.TryGetValue("max-sec", out string? maxStr) &&
            int.TryParse(maxStr, NumberStyles.Integer, CultureInfo.InvariantCulture, out int parsedMax))
        {
            maxSec = parsedMax <= 0 ? 0 : Math.Clamp(parsedMax, 1, 600);
        }

        int parentPid = 0;
        if (opts.TryGetValue("parent-pid", out string? ppStr) && !string.IsNullOrWhiteSpace(ppStr))
        {
            if (!int.TryParse(ppStr.Trim(), NumberStyles.Integer, CultureInfo.InvariantCulture, out parentPid) || parentPid <= 0)
            {
                EmitError("INVALID_ARG", $"Invalid --parent-pid value '{ppStr}'.");
                return 3;
            }
        }

        EventWaitHandle? holdEvent = null;
        if (trimmedEventName != null)
        {
            try
            {
                holdEvent = EventWaitHandle.OpenExisting(trimmedEventName);
            }
            catch (Exception ex)
            {
                EmitError("EVENT_OPEN_FAILED", $"Could not open --event '{trimmedEventName}': {ex.Message}");
                return 5;
            }
        }

        EventWaitHandle? exitEvent = null;
        EventWaitHandle? readyEvent = null;
        IntPtr hParent = IntPtr.Zero;
        NativeNonOwningWaitHandle? parentWaitHandle = null;

        try
        {
            if (opts.TryGetValue("exit-event", out string? exitEvName) && !string.IsNullOrWhiteSpace(exitEvName))
            {
                try
                {
                    exitEvent = EventWaitHandle.OpenExisting(exitEvName.Trim());
                }
                catch (Exception ex)
                {
                    EmitError("EVENT_OPEN_FAILED", $"Could not open --exit-event '{exitEvName}': {ex.Message}");
                    return 5;
                }
            }

            if (opts.TryGetValue("ready-event", out string? readyEvName) && !string.IsNullOrWhiteSpace(readyEvName))
            {
                try
                {
                    readyEvent = EventWaitHandle.OpenExisting(readyEvName.Trim());
                }
                catch (Exception ex)
                {
                    EmitError("EVENT_OPEN_FAILED", $"Could not open --ready-event '{readyEvName}': {ex.Message}");
                    return 5;
                }
            }

            if (trimmedStopFile != null && File.Exists(trimmedStopFile))
            {
                EmitJson(new
                {
                    ok = true,
                    command = "hold-c0",
                    cores = targetCores,
                    threadsPerCore = detectedTpc,
                    maxSec,
                    exitReason = "stop_file",
                    elapsedSec = 0.0
                });
                return 0;
            }

            if (parentPid > 0)
            {
                hParent = OpenProcess(PROCESS_SYNCHRONIZE, false, parentPid);
                if (hParent == IntPtr.Zero)
                {
                    int winErr = Marshal.GetLastWin32Error();
                    if (winErr == 87 || IsParentProcessDead(IntPtr.Zero, parentPid))
                    {
                        EmitJson(new
                        {
                            ok = true,
                            command = "hold-c0",
                            cores = targetCores,
                            threadsPerCore = detectedTpc,
                            exitReason = "parent_already_exited",
                            elapsedSec = 0.0
                        });
                        return 0;
                    }
                }
                else
                {
                    if (WaitForSingleObject(hParent, 0) == WAIT_OBJECT_0)
                    {
                        EmitJson(new
                        {
                            ok = true,
                            command = "hold-c0",
                            cores = targetCores,
                            threadsPerCore = detectedTpc,
                            exitReason = "parent_already_exited",
                            elapsedSec = 0.0
                        });
                        return 0;
                    }
                    parentWaitHandle = new NativeNonOwningWaitHandle(hParent);
                }
            }

            var waitList = new List<WaitHandle>(3);
            int exitHandleIdx = -1;
            int parentHandleIdx = -1;
            if (exitEvent != null)
            {
                exitHandleIdx = waitList.Count;
                waitList.Add(exitEvent);
            }
            if (parentWaitHandle != null)
            {
                parentHandleIdx = waitList.Count;
                waitList.Add(parentWaitHandle);
            }
            if (holdEvent != null)
                waitList.Add(holdEvent);
            WaitHandle[] waitHandles = waitList.ToArray();

            int workerCount = targetCores.Count;
            var osThreads = new int[workerCount];
            var sinks = new ulong[workerCount];
            for (int i = 0; i < workerCount; i++)
                osThreads[i] = coreMap[targetCores[i]][0];

            using var pinnedReady = new CountdownEvent(workerCount);
            var totalSw = Stopwatch.StartNew();
            long checkIntervalTicks = Math.Max(1L, Stopwatch.Frequency / 500L); // ~2ms
            int stopAll = 0;
            string exitReason = "exit_event";
            object reasonLock = new();

            void SignalStop(string reason)
            {
                if (Interlocked.Exchange(ref stopAll, 1) == 0)
                {
                    lock (reasonLock)
                    {
                        exitReason = reason;
                    }
                }
            }

            var threads = new Thread[workerCount];
            for (int i = 0; i < workerCount; i++)
            {
                int idx = i;
                int osTid = osThreads[i];
                threads[i] = new Thread(() =>
                {
                    bool signaledPinned = false;
                    Thread.BeginThreadAffinity();
                    GROUP_AFFINITY? prevAff = null;
                    ThreadPriority prevPrio = Thread.CurrentThread.Priority;
                    ulong acc = 0x9E3779B97F4A7C15UL ^ unchecked((ulong)(uint)(idx + 1));
                    ulong sink = 0;
                    try
                    {
                        prevAff = PinCurrentThreadToLogicalProcessor(osTid);
                        try { Thread.CurrentThread.Priority = ThreadPriority.BelowNormal; } catch { /* best-effort */ }
                        pinnedReady.Signal();
                        signaledPinned = true;

                        while (Volatile.Read(ref stopAll) == 0)
                        {
                            if (trimmedStopFile != null && File.Exists(trimmedStopFile))
                            {
                                SignalStop("stop_file");
                                break;
                            }
                            if (exitEvent != null && exitEvent.WaitOne(0))
                            {
                                SignalStop("exit_event");
                                break;
                            }
                            if (IsParentProcessDead(hParent, parentPid))
                            {
                                SignalStop("parent_exited");
                                break;
                            }
                            if (maxSec > 0 && totalSw.Elapsed.TotalSeconds >= maxSec)
                            {
                                SignalStop("max_sec");
                                break;
                            }

                            if (holdEvent == null || holdEvent.WaitOne(0))
                            {
                                long nextCheck = Stopwatch.GetTimestamp() + checkIntervalTicks;
                                while (Volatile.Read(ref stopAll) == 0)
                                {
                                    // Pure register-only integer ALU C0 keep-awake loop (no FP/AVX current spike)
                                    for (int k = 0; k < 4096; k++)
                                    {
                                        acc ^= acc << 13;
                                        acc ^= acc >> 7;
                                        acc ^= acc << 17;
                                        acc = unchecked(acc + 0x9E3779B97F4A7C15UL);
                                    }
                                    sink ^= acc;

                                    if (Stopwatch.GetTimestamp() >= nextCheck)
                                    {
                                        if (trimmedStopFile != null && File.Exists(trimmedStopFile))
                                        {
                                            SignalStop("stop_file");
                                            break;
                                        }
                                        if (exitEvent != null && exitEvent.WaitOne(0))
                                        {
                                            SignalStop("exit_event");
                                            break;
                                        }
                                        if (IsParentProcessDead(hParent, parentPid))
                                        {
                                            SignalStop("parent_exited");
                                            break;
                                        }
                                        if (maxSec > 0 && totalSw.Elapsed.TotalSeconds >= maxSec)
                                        {
                                            SignalStop("max_sec");
                                            break;
                                        }
                                        if (holdEvent != null && !holdEvent.WaitOne(0))
                                            break;
                                        nextCheck = Stopwatch.GetTimestamp() + checkIntervalTicks;
                                    }
                                }
                            }
                            else
                            {
                                // Suspended: block at 0.000% CPU in 50ms slices, waking instantly on exit/parent-death/resume
                                int signaled = WaitHandle.WaitAny(waitHandles, 50);
                                if (signaled == exitHandleIdx && exitHandleIdx >= 0)
                                {
                                    SignalStop("exit_event");
                                    break;
                                }
                                if (signaled == parentHandleIdx && parentHandleIdx >= 0)
                                {
                                    SignalStop("parent_exited");
                                    break;
                                }
                                if (trimmedStopFile != null && File.Exists(trimmedStopFile))
                                {
                                    SignalStop("stop_file");
                                    break;
                                }
                            }
                        }
                    }
                    catch
                    {
                        SignalStop("worker_error");
                    }
                    finally
                    {
                        Volatile.Write(ref sinks[idx], sink);
                        try { Thread.CurrentThread.Priority = prevPrio; } catch { /* ignore */ }
                        if (prevAff.HasValue)
                            RestoreThreadAffinity(prevAff.Value);
                        Thread.EndThreadAffinity();
                        if (!signaledPinned)
                            pinnedReady.Signal();
                    }
                })
                {
                    IsBackground = false,
                    Name = $"SmuCtl-HoldC0-{idx}"
                };
                threads[i].Start();
            }

            pinnedReady.Wait();
            try { readyEvent?.Set(); } catch { /* ignore */ }

            for (int i = 0; i < workerCount; i++)
                threads[i].Join();

            totalSw.Stop();
            ulong combinedSink = 0;
            for (int i = 0; i < workerCount; i++)
                combinedSink ^= Volatile.Read(ref sinks[i]);

            EmitJson(new
            {
                ok = true,
                command = "hold-c0",
                cores = targetCores,
                osThreads,
                threadsPerCore = detectedTpc,
                maxSec,
                exitReason,
                elapsedSec = Math.Round(totalSw.Elapsed.TotalSeconds, 4),
                sinkNonZero = (combinedSink != 0UL)
            });
            return 0;
        }
        finally
        {
            try { parentWaitHandle?.Dispose(); } catch { /* ignore */ }
            if (hParent != IntPtr.Zero)
            {
                try { CloseHandle(hParent); } catch { /* ignore */ }
            }
            try { readyEvent?.Dispose(); } catch { /* ignore */ }
            try { exitEvent?.Dispose(); } catch { /* ignore */ }
            try { holdEvent?.Dispose(); } catch { /* ignore */ }
        }
    }

    [MethodImpl(MethodImplOptions.AggressiveOptimization)]
    private static ulong ComputeDeterministicKernel(int length, int seed)
    {
        // Mixes SIMD FP64 FMA-like math, trigonometric transcendental ops, and 64-bit integer avalanche
        int vecLen = Vector<double>.Count;
        var acc = new Vector<double>(1.0000001 + (seed & 0xFF) * 1e-6);
        var mul = new Vector<double>(1.0000003);
        var add = new Vector<double>(0.0000007);
        var sub = new Vector<double>(0.9999999);

        ulong intHash = 0x9E3779B97F4A7C15UL ^ (ulong)(uint)seed;

        int steps = Math.Max(vecLen, length / vecLen);
        for (int i = 0; i < steps; i++)
        {
            acc = acc * mul + add;
            acc = acc * sub - add;
            intHash ^= (ulong)i * 0xBF58476D1CE4E5B9UL;
            intHash = BitOperations.RotateLeft(intHash, 27) * 0x94D049BB133111EBUL;
            if ((i & 63) == 0)
            {
                // Keep mantissa bounded & exercise transcendental unit
                double s = Math.Sin(acc[0] + (i & 15) * 0.01);
                acc = new Vector<double>(1.0 + s * 0.125);
            }
        }

        ulong fpHash = 0;
        for (int k = 0; k < vecLen; k++)
            fpHash ^= (ulong)BitConverter.DoubleToInt64Bits(acc[k]) + (ulong)k * 0x517CC1B727220A95UL;

        return intHash ^ BitOperations.RotateLeft(fpHash, 13);
    }

    [ThreadStatic]
    private static ulong[]? _cliffScratch;

    private static ulong ComputeCliffBurstKernel(int seed)
    {
        // High-current SIMD Vector<double> FMA + 64 KB local L1/L2 scratch array xor-fold
        ulong[] scratch = _cliffScratch ??= new ulong[8192];
        ulong state = 0x9E3779B97F4A7C15UL ^ unchecked((ulong)(uint)seed);
        int vecLen = Vector<double>.Count;
        var vAcc0 = new Vector<double>(1.0000003 + (seed & 0xFF) * 1e-6);
        var vAcc1 = new Vector<double>(0.9999997 - ((seed >> 8) & 0xFF) * 1e-6);
        var vMul = new Vector<double>(1.0000007);
        var vSub = new Vector<double>(0.9999993);
        var vAdd = new Vector<double>(0.0000005);

        for (int i = 0; i < scratch.Length; i++)
        {
            state ^= state >> 12;
            state ^= state << 25;
            state ^= state >> 27;
            ulong mixed = state * 0x2545F4914F6CDD1DUL;
            scratch[i] = mixed ^ ((ulong)i * 0xBF58476D1CE4E5B9UL);

            if ((i & 7) == 0)
            {
                vAcc0 = vAcc0 * vMul + vAdd;
                vAcc1 = vAcc1 * vSub - vAdd;
                vAcc0 = vAcc0 * vSub + vAdd;
                vAcc1 = vAcc1 * vMul - vAdd;
            }
            if ((i & 255) == 255)
            {
                double s = Math.Sin(vAcc0[0] + vAcc1[0]);
                vAcc0 = new Vector<double>(1.0 + s * 0.125);
                vAcc1 = new Vector<double>(1.0 - s * 0.125);
            }
        }

        ulong fold = 0xD6E8FEB86659FD93UL ^ unchecked((ulong)(uint)seed);
        for (int i = 0; i < scratch.Length; i++)
        {
            int idx = (i * 37) & (scratch.Length - 1);
            ulong val = scratch[idx] ^ BitOperations.RotateLeft(scratch[(idx + 513) & (scratch.Length - 1)], 17);
            scratch[idx] = val;
            fold ^= val;
            fold = BitOperations.RotateLeft(fold, 19) * 0x94D049BB133111EBUL;
        }

        ulong fpHash = 0;
        for (int k = 0; k < vecLen; k++)
        {
            fpHash ^= unchecked((ulong)BitConverter.DoubleToInt64Bits(vAcc0[k])) + (ulong)k * 0x517CC1B727220A95UL;
            fpHash ^= BitOperations.RotateLeft(unchecked((ulong)BitConverter.DoubleToInt64Bits(vAcc1[k])), 7);
        }

        return fold ^ BitOperations.RotateLeft(fpHash, 11);
    }

    /// <summary>
    /// Launches a child process after setting our own process affinity mask so the child
    /// inherits exact CPU affinity before its first user-mode instruction (prevents thread oversubscription in y-cruncher/Prime95).
    /// </summary>
    private static int RunPinnedChild(string[] rawArgs)
    {
        int sepIdx = Array.FindIndex(rawArgs, a => a == "--pass" || a == "--");
        string[] ownArgs = sepIdx >= 0 ? rawArgs[..sepIdx] : rawArgs;
        string[] childArgs = sepIdx >= 0 ? rawArgs[(sepIdx + 1)..] : Array.Empty<string>();
        var opts = ParseOptions(ownArgs);

        if (!opts.TryGetValue("mask", out string? maskStr) || !opts.TryGetValue("exe", out string? exePath))
        {
            EmitError("INVALID_ARG", "run-pinned requires --mask <decOr0xHex> --exe <path> [--cwd <dir>] --pass <args...>");
            return 3;
        }

        ulong mask;
        if (maskStr.StartsWith("0x", StringComparison.OrdinalIgnoreCase))
        {
            if (!ulong.TryParse(maskStr[2..], NumberStyles.HexNumber, CultureInfo.InvariantCulture, out mask) || mask == 0)
            {
                EmitError("INVALID_ARG", $"Invalid hex affinity mask '{maskStr}'.");
                return 3;
            }
        }
        else if (!ulong.TryParse(maskStr, NumberStyles.Integer, CultureInfo.InvariantCulture, out mask) || mask == 0)
        {
            EmitError("INVALID_ARG", $"Invalid affinity mask '{maskStr}'.");
            return 3;
        }

        // Apply affinity to self BEFORE CreateProcess so child inherits it atomically
        Process.GetCurrentProcess().ProcessorAffinity = (IntPtr)unchecked((long)mask);

        var psi = new ProcessStartInfo
        {
            FileName = exePath,
            UseShellExecute = false,
            WorkingDirectory = opts.TryGetValue("cwd", out string? cwd) && !string.IsNullOrWhiteSpace(cwd)
                ? cwd
                : (System.IO.Path.GetDirectoryName(exePath) ?? Environment.CurrentDirectory)
        };
        foreach (string a in childArgs)
            psi.ArgumentList.Add(a);

        IntPtr jobHandle = CreateKillOnCloseJob();
        try
        {
            using var proc = Process.Start(psi);
            if (proc == null)
            {
                EmitError("LAUNCH_FAILED", $"Failed to start '{exePath}'.");
                return 15;
            }
            if (jobHandle != IntPtr.Zero)
            {
                try { AssignProcessToJobObject(jobHandle, proc.Handle); }
                catch { /* best-effort if child exited immediately */ }
            }
            proc.WaitForExit();
            return proc.ExitCode;
        }
        finally
        {
            if (jobHandle != IntPtr.Zero)
                CloseHandle(jobHandle);
        }
    }

    private static IntPtr CreateKillOnCloseJob()
    {
        IntPtr job = CreateJobObject(IntPtr.Zero, null);
        if (job == IntPtr.Zero)
            return IntPtr.Zero;

        var info = new JOBOBJECT_EXTENDED_LIMIT_INFORMATION
        {
            BasicLimitInformation = new JOBOBJECT_BASIC_LIMIT_INFORMATION
            {
                LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE
            }
        };

        if (!SetInformationJobObject(job, JobObjectExtendedLimitInformation, ref info, (uint)Marshal.SizeOf<JOBOBJECT_EXTENDED_LIMIT_INFORMATION>()))
        {
            CloseHandle(job);
            return IntPtr.Zero;
        }

        return job;
    }

    private static T SafeCall<T>(Func<T> fn)
    {
        try { return fn(); } catch { return default!; }
    }

    private static void EmitError(string code, string message, object? extra = null)
    {
        EmitJson(new
        {
            ok = false,
            error = code,
            message,
            extra
        });
    }

    private static void EmitJson(object obj)
    {
        Console.WriteLine(JsonSerializer.Serialize(obj, JsonOpts));
    }
}
