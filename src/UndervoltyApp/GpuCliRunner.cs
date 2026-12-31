using System;
using System.Collections.Generic;
using System.Globalization;
using System.IO;
using System.Web.Script.Serialization;

namespace Undervolty.App
{
    internal static class GpuCliRunner
    {
        private static string GetArgValue(string[] args, string flag, string fallback)
        {
            if (args == null) return fallback;
            for (int i = 0; i < args.Length - 1; i++)
            {
                if (string.Equals(args[i], flag, StringComparison.OrdinalIgnoreCase))
                {
                    return args[i + 1] ?? fallback;
                }
            }
            return fallback;
        }

        private static bool HasFlag(string[] args, string flag)
        {
            if (args == null) return false;
            for (int i = 0; i < args.Length; i++)
            {
                if (string.Equals(args[i], flag, StringComparison.OrdinalIgnoreCase))
                {
                    return true;
                }
            }
            return false;
        }

        private static int ParseIntArg(string[] args, string flag, int fallback)
        {
            string raw = GetArgValue(args, flag, string.Empty);
            int val;
            if (!string.IsNullOrEmpty(raw) && int.TryParse(raw, NumberStyles.Integer, CultureInfo.InvariantCulture, out val))
            {
                return val;
            }
            return fallback;
        }

        private static double ParseDoubleArg(string[] args, string flag, double fallback)
        {
            string raw = GetArgValue(args, flag, string.Empty);
            double val;
            if (!string.IsNullOrEmpty(raw) && double.TryParse(raw, NumberStyles.Float, CultureInfo.InvariantCulture, out val))
            {
                return val;
            }
            return fallback;
        }

        private static void ResolveDataDirs(string repoRoot, string[] args, out string stateDir, out string profilesDir, out string logsDir)
        {
            string dataRoot = StateService.ResolveDataRoot(repoRoot);
            string stateOverride = GetArgValue(args, "--state-dir", string.Empty);
            string profilesOverride = GetArgValue(args, "--profiles-dir", string.Empty);
            string logsOverride = GetArgValue(args, "--logs-dir", string.Empty);

            stateDir = !string.IsNullOrEmpty(stateOverride) ? stateOverride : Path.Combine(dataRoot, "state");
            if (!string.IsNullOrEmpty(profilesOverride))
            {
                profilesDir = profilesOverride;
            }
            else if (!string.IsNullOrEmpty(stateOverride))
            {
                string parent = Path.GetDirectoryName(stateOverride.TrimEnd(Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar));
                profilesDir = !string.IsNullOrEmpty(parent) ? Path.Combine(parent, "profiles") : Path.Combine(dataRoot, "profiles");
            }
            else
            {
                profilesDir = Path.Combine(dataRoot, "profiles");
            }

            if (!string.IsNullOrEmpty(logsOverride))
            {
                logsDir = logsOverride;
            }
            else if (!string.IsNullOrEmpty(stateOverride))
            {
                string parent = Path.GetDirectoryName(stateOverride.TrimEnd(Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar));
                logsDir = !string.IsNullOrEmpty(parent) ? Path.Combine(parent, "logs") : Path.Combine(dataRoot, "logs");
            }
            else
            {
                logsDir = Path.Combine(dataRoot, "logs");
            }
        }

        public static bool TryHandleCli(string[] args, out int exitCode)
        {
            exitCode = 0;
            if (args == null || args.Length == 0) return false;

            bool isProbe = HasFlag(args, "--gpu-probe");
            bool isApply = HasFlag(args, "--gpu-apply");
            bool isReset = HasFlag(args, "--gpu-reset");
            bool isFinder = HasFlag(args, "--gpu-finder");
            bool isBootApply = HasFlag(args, "--gpu-boot-apply");
            bool isStartupInstall = HasFlag(args, "--gpu-startup-install");
            bool isStartupUninstall = HasFlag(args, "--gpu-startup-uninstall");
            bool isStressCheck = HasFlag(args, "--gpu-stress-selfcheck");
            bool isStressWorker = HasFlag(args, "--gpu-stress-worker");
            bool isSmartDaemon = HasFlag(args, "--gpu-smart-daemon");
            bool isSmartEnable = HasFlag(args, "--gpu-smart-enable");
            bool isSmartDisable = HasFlag(args, "--gpu-smart-disable");

            if (!isProbe && !isApply && !isReset && !isFinder && !isBootApply && !isStartupInstall && !isStartupUninstall && !isStressCheck && !isStressWorker && !isSmartDaemon && !isSmartEnable && !isSmartDisable)
            {
                return false;
            }

            string repoRoot = StateService.ResolveRepoRoot();
            string stateDir, profilesDir, logsDir;
            ResolveDataDirs(repoRoot, args, out stateDir, out profilesDir, out logsDir);
            int deviceIndex = ParseIntArg(args, "--device", 0);
            bool simulate = HasFlag(args, "--simulate");

            if (isStressWorker)
            {
                // Keep Console.In / Console.Out strictly bound to parent-redirected pipes (do NOT attach console!)
                int parentPid = ParseIntArg(args, "--parent-pid", 0);
                exitCode = GpuStressWorkerServer.RunLoop(deviceIndex, stateDir, parentPid, simulate);
                return true;
            }

            if (isSmartDaemon)
            {
                exitCode = GpuSmartSwitcherService.RunDaemonLoop(stateDir, profilesDir, deviceIndex);
                return true;
            }

            if (isSmartEnable)
            {
                string err;
                bool ok = GpuSmartSwitcherService.EnableSmartSwitcher(repoRoot, stateDir, profilesDir, simulate, out err);
                if (!ok)
                {
                    NativeMethods.AttachToParentConsoleIfInteractive();
                    Console.Error.WriteLine("Enable GPU Smart Auto-Pilot failed: " + err);
                    exitCode = 1;
                }
                return true;
            }

            if (isSmartDisable)
            {
                string err;
                bool ok = GpuSmartSwitcherService.DisableSmartSwitcher(stateDir, simulate, out err);
                if (!ok)
                {
                    NativeMethods.AttachToParentConsoleIfInteractive();
                    Console.Error.WriteLine("Disable GPU Smart Auto-Pilot failed: " + err);
                    exitCode = 1;
                }
                return true;
            }

            JavaScriptSerializer ser = new JavaScriptSerializer();
            ser.MaxJsonLength = 8 * 1024 * 1024;

            if (isProbe)
            {
                NativeMethods.AttachToParentConsoleIfInteractive();
                IGpuHardwareBackend hw = simulate ? (IGpuHardwareBackend)new SimulatedGpuBackend() : new LiveNvidiaGpuBackend(deviceIndex);
                GpuCapabilities caps = hw.ProbeCapabilities();
                Console.WriteLine(ser.Serialize(caps));
                exitCode = caps.Ok ? 0 : 1;
                return true;
            }

            if (isReset)
            {
                if (!HasFlag(args, "--from-smart-daemon") && !string.IsNullOrEmpty(stateDir))
                {
                    GpuSmartSwitcherService.PauseIfEnabledForManualOverride(stateDir);
                }
                IGpuHardwareBackend hw = simulate ? (IGpuHardwareBackend)new SimulatedGpuBackend() : new LiveNvidiaGpuBackend(deviceIndex);
                string err;
                bool ok = hw.ResetToStock(out err);
                if (ok && !string.IsNullOrEmpty(stateDir))
                {
                    GpuStateService.ClearPreCommitGuard(stateDir, "Manual GPU reset to stock.");
                }
                if (!ok)
                {
                    NativeMethods.AttachToParentConsoleIfInteractive();
                    Console.Error.WriteLine("GPU reset failed: " + err);
                    exitCode = 1;
                }
                return true;
            }

            if (isApply)
            {
                if (!HasFlag(args, "--from-smart-daemon") && !string.IsNullOrEmpty(stateDir))
                {
                    GpuSmartSwitcherService.PauseIfEnabledForManualOverride(stateDir);
                }
                IGpuHardwareBackend hw = simulate ? (IGpuHardwareBackend)new SimulatedGpuBackend() : new LiveNvidiaGpuBackend(deviceIndex);
                GpuCapabilities caps = hw.ProbeCapabilities();
                int core = ParseIntArg(args, "--core", 0);
                int cap = ParseIntArg(args, "--cap", 0);
                int mem = ParseIntArg(args, "--mem", 0);
                double pwr = ParseDoubleArg(args, "--power", 0.0);

                GpuTuningSettings s = new GpuTuningSettings();
                s.CoreClockOffsetMhz = core;
                s.MaxLockedClockMhz = cap > 0 ? (int?)cap : null;
                s.MemClockOffsetMhz = mem;
                s.PowerLimitWatts = pwr > 0.0 ? (double?)pwr : null;

                DateTime startUtc = DateTime.UtcNow;
                if (!string.IsNullOrEmpty(stateDir))
                {
                    GpuStateService.ArmPreCommitGuard(stateDir, "manual_apply", caps, s);
                }

                string err;
                bool ok = hw.ApplySettings(s, out err);
                if (!ok)
                {
                    string rbErr;
                    hw.ResetToStock(out rbErr);
                    if (!string.IsNullOrEmpty(stateDir))
                    {
                        GpuStateService.ClearPreCommitGuard(stateDir, "Manual apply failed & rolled back: " + err);
                    }
                    NativeMethods.AttachToParentConsoleIfInteractive();
                    Console.Error.WriteLine("GPU apply failed: " + err);
                    exitCode = 1;
                    return true;
                }

                string ev4101;
                if (hw.HasDisplayEvent4101Since(startUtc, out ev4101))
                {
                    string rbErr;
                    hw.ResetToStock(out rbErr);
                    if (!string.IsNullOrEmpty(stateDir))
                    {
                        GpuStateService.TripPreCommitGuard(stateDir, "Display Event 4101 on manual apply: " + ev4101);
                    }
                    exitCode = 2;
                    return true;
                }

                if (!string.IsNullOrEmpty(stateDir))
                {
                    GpuStateService.ClearPreCommitGuard(stateDir, "Manual GPU apply verified.");
                    if (HasFlag(args, "--update-boot-if-enabled"))
                    {
                        GpuBootAutoApplyMeta existingBoot = GpuStateService.LoadGpuBootMeta(stateDir);
                        if (existingBoot.Exists && existingBoot.Enabled)
                        {
                            string goal = GpuGoalPreset.Normalize(GetArgValue(args, "--goal", existingBoot.GoalPreset));
                            string profName = GetArgValue(args, "--name", existingBoot.ProfileName);
                            string profPath = GetArgValue(args, "--profile-path", existingBoot.ProfilePath);
                            string bootErr;
                            GpuStateService.InstallGpuStartupAutoApply(repoRoot, stateDir, caps, s, goal, profPath, profName, simulate, out bootErr);
                        }
                    }
                }
                exitCode = 0;
                return true;
            }

            if (isBootApply)
            {
                bool dryRun = HasFlag(args, "--dry-run");
                IGpuHardwareBackend hw = simulate ? (IGpuHardwareBackend)new SimulatedGpuBackend() : new LiveNvidiaGpuBackend(deviceIndex);
                string summary;
                bool ok = GpuStateService.RunGpuBootAutoApply(stateDir, hw, dryRun, simulate ? 0 : 1200, out summary);
                try
                {
                    if (!Directory.Exists(logsDir)) Directory.CreateDirectory(logsDir);
                    string logLine = string.Format(
                        CultureInfo.InvariantCulture,
                        "[{0}] {1}: {2}{3}",
                        DateTime.UtcNow.ToString("O", CultureInfo.InvariantCulture),
                        ok ? "OK" : "HOLD",
                        summary,
                        Environment.NewLine);
                    File.AppendAllText(Path.Combine(logsDir, "gpu_boot_apply.log"), logLine);
                }
                catch { }
                exitCode = ok ? 0 : 1;
                return true;
            }

            if (isStartupInstall)
            {
                IGpuHardwareBackend hw = simulate ? (IGpuHardwareBackend)new SimulatedGpuBackend() : new LiveNvidiaGpuBackend(deviceIndex);
                GpuCapabilities caps = hw.ProbeCapabilities();
                int core = ParseIntArg(args, "--core", 0);
                int cap = ParseIntArg(args, "--cap", 0);
                int mem = ParseIntArg(args, "--mem", 0);
                double pwr = ParseDoubleArg(args, "--power", 0.0);
                string goal = GpuGoalPreset.Normalize(GetArgValue(args, "--goal", GpuGoalPreset.SweetSpot));
                string profName = GetArgValue(args, "--name", GpuGoalPreset.GetDisplayName(goal));
                string profPath = GetArgValue(args, "--profile-path", string.Empty);

                GpuTuningSettings s = new GpuTuningSettings();
                s.CoreClockOffsetMhz = core;
                s.MaxLockedClockMhz = cap > 0 ? (int?)cap : null;
                s.MemClockOffsetMhz = mem;
                s.PowerLimitWatts = pwr > 0.0 ? (double?)pwr : null;

                string err;
                bool ok = GpuStateService.InstallGpuStartupAutoApply(repoRoot, stateDir, caps, s, goal, profPath, profName, simulate, out err);
                if (!ok)
                {
                    NativeMethods.AttachToParentConsoleIfInteractive();
                    Console.Error.WriteLine("Install GPU startup failed: " + err);
                    exitCode = 1;
                }
                return true;
            }

            if (isStartupUninstall)
            {
                string err;
                bool ok = GpuStateService.UninstallGpuStartupAutoApply(stateDir, simulate, out err);
                exitCode = ok ? 0 : 1;
                return true;
            }

            if (isStressCheck)
            {
                NativeMethods.AttachToParentConsoleIfInteractive();
                string selfExe = ResolveCurrentExePath(repoRoot);
                IGpuHardwareBackend hw = simulate ? (IGpuHardwareBackend)new SimulatedGpuBackend() : new LiveNvidiaGpuBackend(deviceIndex);
                using (OutOfProcessGpuStressBackend stress = new OutOfProcessGpuStressBackend(selfExe, deviceIndex, stateDir, simulate))
                {
                    string initErr;
                    if (!stress.Initialize(out initErr))
                    {
                        Console.WriteLine(ser.Serialize(new Dictionary<string, object> { { "ok", false }, { "error", initErr } }));
                        exitCode = 1;
                        return true;
                    }
                    int pidBefore = stress.CurrentWorkerPid;
                    GpuStressRunResult comb = stress.RunCombinedStress(hw, simulate ? 10 : 1200, 0.0, true, null);

                    // Exercise real out-of-process TDR worker kill & fresh process respawn while verifying
                    // Phase 0 64-bit FMA reference hash continuity across worker PIDs!
                    stress.ResetContextsAfterTdr();
                    string reinitErr = string.Empty;
                    bool reinitOk = comb.Passed && stress.Initialize(out reinitErr);
                    int pidAfter = stress.CurrentWorkerPid;
                    GpuStressRunResult combAfterRespawn = reinitOk
                        ? stress.RunCombinedStress(hw, simulate ? 10 : 600, 0.0, false, null)
                        : new GpuStressRunResult { Passed = false, FailureReason = reinitErr };
                    GpuStressRunResult vram = (reinitOk && combAfterRespawn.Passed)
                        ? stress.RunVramBandwidthCheck(hw, simulate ? 4 : 6, true, null)
                        : new GpuStressRunResult();

                    bool respawnOk = reinitOk && pidBefore > 0 && pidAfter > 0 && pidAfter != pidBefore && combAfterRespawn.Passed;
                    bool allOk = comb.Passed && respawnOk && vram.Passed;
                    Console.WriteLine(ser.Serialize(new Dictionary<string, object>
                    {
                        { "ok", allOk },
                        { "combinedPassed", comb.Passed },
                        { "respawnPassed", respawnOk },
                        { "workerPidBefore", pidBefore },
                        { "workerPidAfter", pidAfter },
                        { "vramPassed", vram.Passed },
                        { "failureReason", !comb.Passed ? comb.FailureReason : (!respawnOk ? (string.IsNullOrEmpty(combAfterRespawn.FailureReason) ? reinitErr : combAfterRespawn.FailureReason) : vram.FailureReason) },
                        { "coreClockMhz", comb.Metrics.CoreClockMhz },
                        { "voltageMv", comb.Metrics.VoltageMv },
                        { "powerWatts", comb.Metrics.PowerWatts },
                        { "tempC", comb.Metrics.TempC },
                        { "computeGflops", comb.Metrics.ComputeGflops },
                        { "renderScoreFps", comb.Metrics.RenderScoreFps },
                        { "vramBandwidthGbs", vram.Metrics.VramBandwidthGbs },
                        { "tensorActive", comb.TensorCoresActive || stress.TensorCoresActive },
                        { "rtCoresActive", comb.RtCoresActive || stress.RtCoresActive },
                        { "rtMraysPerSec", comb.RtMraysPerSec }
                    }));
                    exitCode = allOk ? 0 : 1;
                    return true;
                }
            }

            if (isFinder)
            {
                NativeMethods.AttachToParentConsoleIfInteractive();
                string goal = GpuGoalPreset.Normalize(GetArgValue(args, "--goal", GpuGoalPreset.SweetSpot));
                string prof = GpuTuneProfile.Normalize(GetArgValue(args, "--profile", GpuTuneProfile.Standard));
                int safetyCore = ParseIntArg(args, "--safety-core", -15);
                int safetyMem = ParseIntArg(args, "--safety-mem", -250);

                GpuDiscoveryConfig cfg = new GpuDiscoveryConfig();
                cfg.StateDir = stateDir;
                cfg.ProfilesDir = profilesDir;
                cfg.LogsDir = logsDir;
                cfg.GoalPreset = goal;
                cfg.TuneProfile = prof;
                cfg.DeviceIndex = deviceIndex;
                cfg.SafetyMarginCoreMhz = safetyCore;
                cfg.SafetyMarginMemMhz = safetyMem;

                GpuDiscoveryState st;
                if (simulate)
                {
                    SimulatedGpuBackend simHw = new SimulatedGpuBackend();
                    using (SimulatedGpuStressBackend simStress = new SimulatedGpuStressBackend(simHw))
                    {
                        GpuDiscoveryEngine eng = new GpuDiscoveryEngine(simHw, simStress, cfg);
                        st = eng.Run();
                    }
                }
                else
                {
                    string selfExe = ResolveCurrentExePath(repoRoot);
                    LiveNvidiaGpuBackend liveHw = new LiveNvidiaGpuBackend(deviceIndex);
                    using (OutOfProcessGpuStressBackend liveStress = new OutOfProcessGpuStressBackend(selfExe, deviceIndex, stateDir, false))
                    {
                        GpuDiscoveryEngine eng = new GpuDiscoveryEngine(liveHw, liveStress, cfg);
                        st = eng.Run();
                    }
                }
                bool completed = st != null && string.Equals(st.Status, "COMPLETED", StringComparison.OrdinalIgnoreCase);
                Console.WriteLine(ser.Serialize(new Dictionary<string, object>
                {
                    { "ok", completed },
                    { "status", st != null ? st.Status : "ABORTED" },
                    { "abortReason", st != null ? (st.AbortReason ?? string.Empty) : "Unknown error" },
                    { "stageLabel", st != null ? (st.StageLabel ?? string.Empty) : string.Empty },
                    { "goalPreset", st != null ? st.GoalPreset : goal },
                    { "tuneProfile", st != null ? st.TuneProfile : prof },
                    { "coreOffsetMhz", st != null && st.Recommended != null ? st.Recommended.CoreClockOffsetMhz : 0 },
                    { "maxLockedClockMhz", st != null && st.Recommended != null ? st.Recommended.MaxLockedClockMhz : (int?)null },
                    { "memOffsetMhz", st != null && st.Recommended != null ? st.Recommended.MemClockOffsetMhz : 0 },
                    { "powerLimitWatts", st != null && st.Recommended != null ? st.Recommended.PowerLimitWatts : (double?)null },
                    { "voltageDeltaMv", st != null && st.Delta != null ? st.Delta.VoltageDeltaMv : 0.0 },
                    { "powerDeltaWatts", st != null && st.Delta != null ? st.Delta.PowerDeltaWatts : 0.0 },
                    { "perfDeltaPct", st != null && st.Delta != null ? st.Delta.PerfDeltaPct : 0.0 },
                    { "tdrRecoveryCount", st != null ? st.TdrRecoveryCount : 0 },
                    { "profilePath", st != null ? (st.ActiveProfilePath ?? string.Empty) : string.Empty }
                }));
                exitCode = completed ? 0 : 1;
                return true;
            }

            return false;
        }

        private static string ResolveCurrentExePath(string repoRoot)
        {
            try
            {
                string procPath = System.Diagnostics.Process.GetCurrentProcess().MainModule.FileName;
                if (!string.IsNullOrEmpty(procPath) && File.Exists(procPath))
                {
                    return procPath;
                }
            }
            catch
            {
            }
            return StateService.ResolveExePath(repoRoot);
        }
    }
}
