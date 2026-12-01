using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Globalization;
using System.Linq;
using System.Numerics;
using System.Runtime.InteropServices;
using System.Security.Principal;
using System.Text.Json;
using System.Text.Json.Serialization;
using System.Threading;
using ZenStates.Core;
using ZenStates.Core.Drivers;
using ZenStates.Core.Hardware;
using ZenStates.Core.Hardware.Apob;
using ZenStates.Core.OHWM;

namespace UndervoltFinder.SmuCtl;

internal static class Program
{
    private static readonly JsonSerializerOptions JsonOpts = new()
    {
        WriteIndented = true,
        DefaultIgnoreCondition = JsonIgnoreCondition.WhenWritingNull,
        PropertyNamingPolicy = JsonNamingPolicy.CamelCase
    };

    [DllImport("kernel32.dll")]
    private static extern UIntPtr SetThreadAffinityMask(IntPtr hThread, UIntPtr dwThreadAffinityMask);

    [DllImport("kernel32.dll")]
    private static extern IntPtr GetCurrentThread();

    private sealed record CoreDescriptor(
        int LogicalCore,
        int PhysicalSlot,
        int Ccd,
        int Ccx,
        int[] OsThreads,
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
        if (cmd == "pulse")
            return RunPulse(opts);
        if (cmd == "bench")
            return RunMicroBench(opts);
        if (cmd == "run-pinned")
            return RunPinnedChild(args.Skip(1).ToArray());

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
                "set-co" => RunSetCo(cpu, opts),
                "isolate-co" => RunIsolateCo(cpu, opts),
                "reset-co" => RunResetCo(cpu),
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
  info                                   Full CPU, SMU, topology, CO, PBO, and memory JSON
  get-co                                 Read current signed per-core Curve Optimizer offsets
  set-co --core <L> --offset <V>         Set single logical core CO offset (with readback verify)
  set-co --map "0:-20,1:-25,..."         Set multiple logical core CO offsets
  set-co --all <V>                       Set all active cores to the same CO offset
         [--no-verify]                   Skip readback verification
  isolate-co --core <L> --offset <V>     Set core L to V and all other active cores to 0
  reset-co                               Reset all active cores to CO = 0
  set-pbo [--ppt <W>] [--slow <W>] [--stapm <W>] [--tdc <A>] [--edc <A>]
          [--tctl <C>] [--fmax <MHz>] [--scalar <1-10>]
  telemetry [--samples <N>] [--interval-ms <ms>] [--include-sensors]
  selftest [--safe-write]                Verify driver, SMU mailbox, topology, and optional safe CO roundtrip

Commands (no Administrator required):
  pulse --core <L|-1> --duration-sec <S> [--threads <1|2>] [--seed <N>]
                                         Low-load / C-state transient boost-drop stresser with checksums
  bench --core <L> [--duration-sec <S>] [--iterations <N>]
                                         Deterministic per-core micro-benchmark for clock-stretch checks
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

    private static (int min, int max) GetCoRange(Cpu cpu)
    {
        // Zen 4 (Raphael, Phoenix, HawkPoint, DragonRange, Genoa) and Zen 5 (FAMILY_1AH) support -50..+50
        bool zen4OrNewer = cpu.info.family >= Cpu.Family.FAMILY_1AH ||
            cpu.info.codeName is Cpu.CodeName.Raphael
                or Cpu.CodeName.Phoenix
                or Cpu.CodeName.Phoenix2
                or Cpu.CodeName.HawkPoint
                or Cpu.CodeName.DragonRange
                or Cpu.CodeName.Genoa
                or Cpu.CodeName.Bergamo
                or Cpu.CodeName.StormPeak;
        return zen4OrNewer ? (-50, 50) : (-30, 30);
    }

    /// <summary>
    /// Maps OS logical physical cores (0..PhysicalCoreCount-1) to hardware CCD/CCX/PhysicalSlot,
    /// skipping factory-fused disabled cores (verified on 6-core Phoenix 8400F where e.g. slots 4 and 6 are fused off).
    /// </summary>
    private static List<CoreDescriptor> GetActiveCores(Cpu cpu)
    {
        var topo = cpu.info.topology;
        int threadsPerCore = (int)Math.Max(1, topo.threadsPerCore);
        int coresPerCcx = (int)Math.Max(1, topo.coresPerCcx);
        int ccds = (int)Math.Max(1, topo.ccds);
        // topo.cores is the ACTUAL enabled core count (e.g. 6 on Ryzen 5 8400F);
        // topo.physicalCores can equal die slot count (8) when cores are factory-fused off!
        int osEnabledCores = Math.Max(1, Environment.ProcessorCount / threadsPerCore);
        int expectedEnabled = topo.cores > 0 && topo.cores <= osEnabledCores
            ? (int)topo.cores
            : osEnabledCores;
        int slotsPerCcd = (int)Math.Max(8, topo.coresPerCcx * Math.Max(1, topo.ccxs / Math.Max(1, topo.ccds)));

        var enabledSlots = new List<(int ccd, int ccx, int slot)>();

        // 1. Prefer firmware-authoritative APOB core map (when populated & matches enabled core count)
        var apobCores = cpu.info.apob?.CoreMap?.Cores;
        if (apobCores != null && apobCores.Count == expectedEnabled)
        {
            foreach (var ac in apobCores.OrderBy(x => x.LogicalIndex))
            {
                enabledSlots.Add((ac.PhysicalCcd, ac.PhysicalCcx, ac.PhysicalCore));
            }
        }

        // 2. Fallback to hardware coreDisableMap fuse bitmask
        if (enabledSlots.Count != expectedEnabled && topo.coreDisableMap != null && topo.coreDisableMap.Length > 0)
        {
            enabledSlots.Clear();
            for (int ccd = 0; ccd < topo.coreDisableMap.Length && ccd < Math.Max(ccds, 2); ccd++)
            {
                if (((topo.ccdDisableMap >> ccd) & 1) != 0)
                    continue;
                uint disableMask = topo.coreDisableMap[ccd];
                for (int slot = 0; slot < Math.Min(slotsPerCcd, 8); slot++)
                {
                    bool enabled = (((~disableMask) >> slot) & 1) == 1;
                    if (enabled)
                    {
                        int ccx = coresPerCcx > 0 ? slot / coresPerCcx : 0;
                        enabledSlots.Add((ccd, ccx, slot));
                    }
                }
            }
        }

        // 3. Hardware SMU probe: GetPsmMarginSingleCore returns non-null ONLY for physically active cores
        if (enabledSlots.Count != expectedEnabled)
        {
            var probed = new List<(int ccd, int ccx, int slot)>();
            int probeCcds = Math.Max(1, ccds);
            for (int ccd = 0; ccd < probeCcds; ccd++)
            {
                for (int slot = 0; slot < 8; slot++)
                {
                    int ccx = coresPerCcx > 0 ? slot / coresPerCcx : 0;
                    uint? m = cpu.GetPsmMarginSingleCore((uint)slot, (uint)ccd, (uint)ccx);
                    if (m.HasValue)
                        probed.Add((ccd, ccx, slot));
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
            var osThreads = new int[threadsPerCore];
            for (int t = 0; t < threadsPerCore; t++)
                osThreads[t] = logical * threadsPerCore + t;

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

            result.Add(new CoreDescriptor(logical, slot, ccd, ccx, osThreads, perfRank));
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

    private static int RunInfo(Cpu cpu)
    {
        var cores = GetActiveCores(cpu);
        var (coMin, coMax) = GetCoRange(cpu);
        var bclk = GetBclkSafe(cpu);
        var fmax = SafeCall(() => cpu.GetFMax());
        var scalar = SafeCall(() => (double)cpu.GetPBOScalar());
        var tctl = SafeCall(() => cpu.GetCpuTemperature());
        var ccd0Temp = SafeCall(() => cpu.GetSingleCcdTemperature(0));
        var fused = SafeCall(() => cpu.GetPboFusedLimits());
        var sysPwr = SafeCall(() => cpu.GetSystemPowerLimit());
        var expo = SafeCall(() => cpu.IsExpoProfileActive());
        var ocMode = SafeCall(() => cpu.GetOcMode());

        try { cpu.RefreshPowerTable(); } catch { /* ignore */ }

        var coreList = cores.Select(c => new
        {
            logicalCore = c.LogicalCore,
            physicalSlot = c.PhysicalSlot,
            ccd = c.Ccd,
            ccx = c.Ccx,
            osThreads = c.OsThreads,
            cppcPerfRank = c.CppcPerfRank,
            coOffset = ReadCoreCo(cpu, c),
            reportedClockMhz = Math.Round(cpu.GetCoreMulti(c.OsThreads[0]) * bclk, 1)
        }).ToList();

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
                mbVendor = cpu.systemInfo?.MbVendor,
                mbName = cpu.systemInfo?.MbName,
                biosVersion = cpu.systemInfo?.BiosVersion,
                agesaVersion = cpu.systemInfo?.AgesaVersion
            },
            topology = new
            {
                physicalCores = cores.Count,
                logicalThreads = (int)cpu.info.topology.logicalCores,
                threadsPerCore = (int)cpu.info.topology.threadsPerCore,
                ccds = (int)cpu.info.topology.ccds,
                ccxs = (int)cpu.info.topology.ccxs,
                coresPerCcx = (int)cpu.info.topology.coresPerCcx,
                coreDisableMap = cpu.info.topology.coreDisableMap?.Select(m => $"0x{m:X2}").ToArray()
            },
            pbo = new
            {
                coMin,
                coMax,
                fmaxMhz = fmax,
                pboScalar = scalar,
                ocMode,
                isExpoActive = expo,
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
            clocksAndPower = new
            {
                bclkMhz = Math.Round(bclk, 3),
                fclkMhz = cpu.powerTable != null ? Math.Round(cpu.powerTable.FCLK, 1) : (double?)null,
                uclkMhz = cpu.powerTable != null ? Math.Round(cpu.powerTable.UCLK, 1) : (double?)null,
                mclkMhz = cpu.powerTable != null ? Math.Round(cpu.powerTable.MCLK, 1) : (double?)null,
                vddcrSocV = cpu.powerTable != null ? Math.Round(cpu.powerTable.VDDCR_SOC, 4) : (double?)null,
                tctlC = tctl.HasValue ? Math.Round(tctl.Value, 2) : (double?)null,
                ccd0TempC = ccd0Temp.HasValue ? Math.Round(ccd0Temp.Value, 2) : (double?)null
            },
            cores = coreList
        };

        EmitJson(payload);
        return 0;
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

        EmitJson(new
        {
            ok = true,
            timestampUtc = DateTime.UtcNow.ToString("O"),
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

        return ApplyAndVerifyCoTargets(cpu, cores, targets, verify);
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

        return ApplyAndVerifyCoTargets(cpu, cores, targets, verify);
    }

    private static int RunResetCo(Cpu cpu)
    {
        var cores = GetActiveCores(cpu);
        // Try fast all-core zero first, then verify per-core
        bool allOk = cpu.SetPsmMarginAllCores(0);
        var targets = cores.ToDictionary(c => c.LogicalCore, _ => 0);

        // If any core didn't reset to 0 (or all-core msg unsupported), set individually
        bool needsPerCore = !allOk || cores.Any(c => ReadCoreCo(cpu, c) != 0);
        if (needsPerCore)
            return ApplyAndVerifyCoTargets(cpu, cores, targets, verify: true);

        EmitJson(new
        {
            ok = true,
            action = "reset-co",
            verified = true,
            offsetsByLogical = cores.ToDictionary(c => c.LogicalCore.ToString(CultureInfo.InvariantCulture), _ => 0)
        });
        return 0;
    }

    private static int ApplyAndVerifyCoTargets(Cpu cpu, List<CoreDescriptor> cores, Dictionary<int, int> targets, bool verify)
    {
        var results = new List<object>();
        bool allOk = true;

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

        EmitJson(new
        {
            ok = allOk,
            timestampUtc = DateTime.UtcNow.ToString("O"),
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

    /// <summary>
    /// Reads Windows kernel-computed hardware APERF/MPERF/TSC performance counters for each active core.
    /// % Processor Performance = 100 * dAPERF/dMPERF (active clock); % Processor Utility = 100 * dAPERF/dTSC (effective clock).
    /// Works reliably even when PawnIO restricts direct user-mode RDMSR on 0x10/0xE7/0xE8.
    /// </summary>
    private static Dictionary<int, KernelPerfSample> SampleKernelPerfCounters(List<CoreDescriptor> cores, int windowMs)
    {
        var result = new Dictionary<int, KernelPerfSample>();
        var counters = new List<(int logicalCore, PerformanceCounter perf, PerformanceCounter util, PerformanceCounter freq)>();
        try
        {
            foreach (var c in cores)
            {
                string inst = $"0,{c.OsThreads[0]}";
                var p = new PerformanceCounter("Processor Information", "% Processor Performance", inst, readOnly: true);
                var u = new PerformanceCounter("Processor Information", "% Processor Utility", inst, readOnly: true);
                var f = new PerformanceCounter("Processor Information", "Processor Frequency", inst, readOnly: true);
                // Prime baseline counter sample
                _ = p.NextValue();
                _ = u.NextValue();
                _ = f.NextValue();
                counters.Add((c.LogicalCore, p, u, f));
            }

            Thread.Sleep(Math.Clamp(windowMs, 100, 10000));

            foreach (var item in counters)
            {
                double baseMhz = item.freq.NextValue();
                if (baseMhz < 500) baseMhz = 4200.0;
                double perfPct = item.perf.NextValue();
                double utilPct = item.util.NextValue();
                result[item.logicalCore] = new KernelPerfSample(baseMhz, perfPct, utilPct);
            }
        }
        catch
        {
            // Best-effort fallback if perf counters are disabled
        }
        finally
        {
            foreach (var item in counters)
            {
                item.perf.Dispose();
                item.util.Dispose();
                item.freq.Dispose();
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
        var sampleList = new List<object>();

        for (int n = 0; n < samples; n++)
        {
            var sw = Stopwatch.StartNew();
            var perfSamples = SampleKernelPerfCounters(cores, intervalMs);
            sw.Stop();

            try { cpu.RefreshPowerTable(); } catch { /* ignore */ }
            var tctl = SafeCall(() => cpu.GetCpuTemperature());
            var ccd0 = SafeCall(() => cpu.GetSingleCcdTemperature(0));
            var hwVid = SafeCall(() => cpu.GetCurrentHwVid());
            double? vcoreVidV = hwVid > 0 ? Math.Round(1.55 - hwVid * 0.00625, 4) : null;

            var coreMetrics = new List<object>();
            foreach (var c in cores)
            {
                double reportedMhz = Math.Round(cpu.GetCoreMulti(c.OsThreads[0]) * bclk, 1);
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
        int expectedOsCores = Math.Max(1, Environment.ProcessorCount / (int)Math.Max(1, cpu.info.topology.threadsPerCore));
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
            var perCoreRoundtrips = new List<object>();
            bool allRoundtripsOk = true;

            for (int probeIdx = 0; probeIdx < cores.Count; probeIdx++)
            {
                var target = cores[probeIdx];
                int orig = initialCo[probeIdx].offset!.Value;
                int probe = orig > -49 ? orig - 1 : orig + 1;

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
    /// Low-load / C-state / boost-drop transient stresser with deterministic golden checksum verification.
    /// Catches AMD Curve Optimizer idle & load-transition instability that 100%-load stressers miss.
    /// </summary>
    private static int RunPulse(Dictionary<string, string> opts)
    {
        int targetCore = opts.TryGetValue("core", out string? cStr) && int.TryParse(cStr, out int c) ? c : 0;
        int durationSec = opts.TryGetValue("duration-sec", out string? dStr) && int.TryParse(dStr, out int d) ? Math.Clamp(d, 5, 86400) : 60;
        int threadsPerCore = opts.TryGetValue("threads", out string? tStr) && int.TryParse(tStr, out int t) ? Math.Clamp(t, 1, 2) : 1;
        int seed = opts.TryGetValue("seed", out string? sStr) && int.TryParse(sStr, out int s) ? s : 1337;

        int totalLogicalThreads = Environment.ProcessorCount;
        int physCores = Math.Max(1, totalLogicalThreads / 2);

        int[] threadIds;
        if (targetCore < 0)
        {
            // Rotate across all physical cores (one thread per core at a time, then pairs)
            threadIds = Enumerable.Range(0, physCores).Select(i => i * 2).ToArray();
        }
        else
        {
            int t0 = Math.Clamp(targetCore * 2, 0, totalLogicalThreads - 1);
            int t1 = Math.Clamp(targetCore * 2 + 1, 0, totalLogicalThreads - 1);
            threadIds = threadsPerCore == 2 && t1 != t0 ? new[] { t0, t1 } : new[] { t0 };
        }

        // Compute deterministic golden checksums for 3 heavy kernel sizes once at startup
        ulong goldenSmall = ComputeDeterministicKernel(65536, seed);
        ulong goldenMed = ComputeDeterministicKernel(262144, seed ^ 0x5A5A);
        ulong goldenLarge = ComputeDeterministicKernel(1048576, seed ^ 0xA5A5);

        var sw = Stopwatch.StartNew();
        long burstsCompleted = 0;
        long errorCount = 0;
        string? firstError = null;
        var rng = new Random(seed);

        int coreCursor = 0;
        while (sw.Elapsed.TotalSeconds < durationSec && Volatile.Read(ref errorCount) == 0)
        {
            int burstMode = rng.Next(0, 4);
            int sleepMs = burstMode switch
            {
                0 => rng.Next(15, 60),    // rapid C1/boost flicker
                1 => rng.Next(80, 250),   // medium C6 entry/exit
                2 => rng.Next(300, 750),  // deep C6 sleep -> sudden peak single-core boost
                _ => rng.Next(5, 25)      // ultra-fast load-line transient
            };

            // Pin to chosen OS thread (alternating cores when targetCore == -1)
            int activeThread = targetCore < 0
                ? threadIds[coreCursor++ % threadIds.Length]
                : threadIds[burstsCompleted % threadIds.Length];

            int reps = rng.Next(8, 35);
            int kSize = burstMode == 3 ? 1048576 : (burstMode == 1 ? 262144 : 65536);
            int kSeed = kSize == 1048576 ? (seed ^ 0xA5A5) : (kSize == 262144 ? (seed ^ 0x5A5A) : seed);
            ulong expected = kSize == 1048576 ? goldenLarge : (kSize == 262144 ? goldenMed : goldenSmall);

            SetThreadAffinityMask(GetCurrentThread(), (UIntPtr)(1UL << activeThread));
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

            Thread.Sleep(sleepMs);
        }

        sw.Stop();
        bool ok = errorCount == 0;
        EmitJson(new
        {
            ok,
            command = "pulse",
            targetCore,
            elapsedSec = Math.Round(sw.Elapsed.TotalSeconds, 2),
            burstsCompleted,
            errorCount,
            firstError
        });
        return ok ? 0 : 42;
    }

    /// <summary>
    /// Deterministic single-core SIMD + FP + Integer micro-benchmark for fast clock-stretching detection.
    /// Runs for a target duration (default 5s) or fixed iteration count and measures exact work-units/sec.
    /// </summary>
    private static int RunMicroBench(Dictionary<string, string> opts)
    {
        int targetCore = opts.TryGetValue("core", out string? cStr) && int.TryParse(cStr, out int c) ? c : 0;
        int durationSec = opts.TryGetValue("duration-sec", out string? dStr) && int.TryParse(dStr, out int d) ? Math.Clamp(d, 1, 120) : 5;
        int fixedIter = opts.TryGetValue("iterations", out string? iStr) && int.TryParse(iStr, out int it) ? Math.Clamp(it, 10, 500000) : 0;
        int osThread = Math.Clamp(targetCore * 2, 0, Environment.ProcessorCount - 1);

        SetThreadAffinityMask(GetCurrentThread(), (UIntPtr)(1UL << osThread));
        // 500ms warmup so core ramps to steady peak boost
        ulong golden = ComputeDeterministicKernel(262144, 4242);
        var warmSw = Stopwatch.StartNew();
        while (warmSw.ElapsedMilliseconds < 400)
            _ = ComputeDeterministicKernel(262144, 4242);

        var sw = Stopwatch.StartNew();
        bool valid = true;
        long completed = 0;
        if (fixedIter > 0)
        {
            for (int i = 0; i < fixedIter; i++)
            {
                if (ComputeDeterministicKernel(262144, 4242) != golden)
                {
                    valid = false;
                    break;
                }
                completed++;
            }
        }
        else
        {
            while (sw.Elapsed.TotalSeconds < durationSec)
            {
                if (ComputeDeterministicKernel(262144, 4242) != golden)
                {
                    valid = false;
                    break;
                }
                completed++;
            }
        }
        sw.Stop();

        double opsPerSec = sw.Elapsed.TotalSeconds > 0 ? completed / sw.Elapsed.TotalSeconds : 0;
        EmitJson(new
        {
            ok = valid,
            command = "bench",
            targetCore,
            osThread,
            completedUnits = completed,
            elapsedSec = Math.Round(sw.Elapsed.TotalSeconds, 4),
            scoreOpsPerSec = Math.Round(opsPerSec, 3),
            checksumValid = valid
        });
        return valid ? 0 : 42;
    }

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
        Process.GetCurrentProcess().ProcessorAffinity = (IntPtr)(long)mask;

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

        using var proc = Process.Start(psi);
        if (proc == null)
        {
            EmitError("LAUNCH_FAILED", $"Failed to start '{exePath}'.");
            return 15;
        }
        proc.WaitForExit();
        return proc.ExitCode;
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
