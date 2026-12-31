using System;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.Text;
using System.Threading;

namespace Undervolty.App
{
    public sealed class GpuDiscoveryConfig
    {
        public string StateDir { get; set; }
        public string ProfilesDir { get; set; }
        public string LogsDir { get; set; }
        public string GoalPreset { get; set; }
        public string TuneProfile { get; set; }
        public int DeviceIndex { get; set; }
        public int SafetyMarginCoreMhz { get; set; }
        public int SafetyMarginMemMhz { get; set; }
        public int MaxCoreSweepOffsetMhz { get; set; }
        public int MaxMemSweepOffsetMhz { get; set; }

        public GpuDiscoveryConfig()
        {
            StateDir = string.Empty;
            ProfilesDir = string.Empty;
            LogsDir = string.Empty;
            GoalPreset = GpuGoalPreset.SweetSpot;
            TuneProfile = GpuTuneProfile.Standard;
            DeviceIndex = 0;
            SafetyMarginCoreMhz = -15;
            SafetyMarginMemMhz = -250;
            MaxCoreSweepOffsetMhz = 660;
            MaxMemSweepOffsetMhz = 6000;
        }
    }

    /// <summary>
    /// Automated 5-Phase Windows GPU Undervolt Finder:
    ///   Phase 0: Stock Baseline (Reset to 0/0, warm 3D + Compute + GDDR7 BW baseline)
    ///   Phase 1: Core V/F Curve Sweep ("Shift + Cap" with +45 -> +30 -> +15 MHz decelerating steps & zero-reboot TDR recovery)
    ///   Phase 2: Idle <-> Boost Transient Cliff-Drop Gate (P8 <-> P0 pulses + clock stretch detection)
    ///   Phase 3: GDDR7 Memory Bandwidth-Knee Sweep (+250 MHz steps stopping on checksum error OR ECC-retry bandwidth plateau/dip)
    ///   Phase 4: Combined Soak, Safety Margin (-15 MHz Core / -250 MHz Mem), Stock-vs-Tuned A/B & .uvgpu.json save
    /// </summary>
    public sealed class GpuDiscoveryEngine
    {
        public const string ActiveDiscoveryMutexName = "Local\\UndervoltyGpuDiscoveryActive";

        private readonly IGpuHardwareBackend _hw;
        private readonly IGpuStressBackend _stress;
        private readonly GpuDiscoveryConfig _cfg;
        private GpuDiscoveryState _state;

        public static bool IsLiveDiscoveryMutexHeld()
        {
            Mutex existing = null;
            try
            {
                if (Mutex.TryOpenExisting(ActiveDiscoveryMutexName, out existing))
                {
                    return true;
                }
                return false;
            }
            catch (UnauthorizedAccessException)
            {
                return true;
            }
            catch
            {
                return false;
            }
            finally
            {
                if (existing != null)
                {
                    try { existing.Dispose(); } catch { }
                }
            }
        }

        public GpuDiscoveryEngine(IGpuHardwareBackend hw, IGpuStressBackend stress, GpuDiscoveryConfig cfg)
        {
            _hw = hw;
            _stress = stress;
            _cfg = cfg ?? new GpuDiscoveryConfig();
        }

        private void GetProfileDurations(
            out int baselineMs,
            out int phase1StepMs,
            out int phase2Pulses,
            out int phase3VramPasses,
            out int phase4SoakMs,
            out int phase4Pulses,
            out int abVerifyMs)
        {
            if (_hw.IsSimulated)
            {
                baselineMs = 10;
                phase1StepMs = 10;
                phase2Pulses = 4;
                phase3VramPasses = 4;
                phase4SoakMs = 10;
                phase4Pulses = 4;
                abVerifyMs = 10;
                return;
            }

            string prof = GpuTuneProfile.Normalize(_cfg.TuneProfile);
            if (prof == GpuTuneProfile.Quick)
            {
                baselineMs = 8000;
                phase1StepMs = 5000;
                phase2Pulses = 10;
                phase3VramPasses = 12;
                phase4SoakMs = 35000;
                phase4Pulses = 8;
                abVerifyMs = 8000;
            }
            else if (prof == GpuTuneProfile.Overnight)
            {
                baselineMs = 20000;
                phase1StepMs = 14000;
                phase2Pulses = 30;
                phase3VramPasses = 24;
                phase4SoakMs = 1800000; // 30-min deep combined soak
                phase4Pulses = 24;
                abVerifyMs = 15000;
            }
            else
            {
                // Standard (~10-15 min)
                baselineMs = 12000;
                phase1StepMs = 8000;
                phase2Pulses = 16;
                phase3VramPasses = 16;
                phase4SoakMs = 180000; // 3-min combined soak
                phase4Pulses = 12;
                abVerifyMs = 12000;
            }
        }

        private bool IsStopped()
        {
            return GpuStateService.IsStopRequested(_cfg.StateDir);
        }

        private void LogEvent(string level, string phase, string message)
        {
            try
            {
                if (string.IsNullOrEmpty(_cfg.LogsDir)) return;
                if (!Directory.Exists(_cfg.LogsDir)) Directory.CreateDirectory(_cfg.LogsDir);
                string logPath = Path.Combine(_cfg.LogsDir, "gpu_events.jsonl");
                string line = string.Format(
                    CultureInfo.InvariantCulture,
                    "{{\"timestampUtc\":\"{0}\",\"level\":\"{1}\",\"phase\":\"{2}\",\"message\":\"{3}\"}}\n",
                    DateTime.UtcNow.ToString("O", CultureInfo.InvariantCulture),
                    (level ?? "INFO").Replace("\"", "'"),
                    (phase ?? string.Empty).Replace("\"", "'"),
                    (message ?? string.Empty).Replace("\\", "\\\\").Replace("\"", "'").Replace("\r", " ").Replace("\n", " "));
                File.AppendAllText(logPath, line, new UTF8Encoding(false));
            }
            catch
            {
            }
        }

        private void RecordStep(
            int phaseIdx,
            string phaseName,
            GpuTuningSettings s,
            string outcome,
            string detail,
            GpuMetricsSnapshot m)
        {
            GpuDiscoveryStepRecord rec = new GpuDiscoveryStepRecord();
            rec.PhaseIndex = phaseIdx;
            rec.PhaseName = phaseName;
            if (s != null)
            {
                rec.CoreOffsetMhz = s.CoreClockOffsetMhz;
                rec.MaxLockedClockMhz = s.MaxLockedClockMhz;
                rec.MemOffsetMhz = s.MemClockOffsetMhz;
                rec.PowerLimitWatts = s.PowerLimitWatts;
            }
            rec.Outcome = outcome;
            rec.Detail = detail ?? string.Empty;
            if (m != null)
            {
                rec.CoreClockMhz = m.CoreClockMhz;
                rec.VoltageMv = m.VoltageMv;
                rec.PowerWatts = m.PowerWatts;
                rec.TempC = m.TempC;
                rec.ComputeGflops = m.ComputeGflops;
                rec.RenderScoreFps = m.RenderScoreFps;
                rec.VramBandwidthGbs = m.VramBandwidthGbs;
            }
            _state.Steps.Add(rec);
            LogEvent(outcome == "PASS" ? "INFO" : "WARN", phaseName, detail);
            PersistState();
        }

        private void UpdateProgress(int phaseIdx, string phaseName, double pct, string label)
        {
            _state.PhaseIndex = phaseIdx;
            _state.CurrentPhase = phaseName;
            _state.PercentComplete = Math.Max(0.0, Math.Min(100.0, Math.Round(pct, 1)));
            _state.StageLabel = label;
            PersistState();
        }

        private void PersistState()
        {
            if (!string.IsNullOrEmpty(_cfg.StateDir))
            {
                GpuStateService.SaveDiscoveryState(_cfg.StateDir, _state);
            }
        }

        private bool CommitSettingsWithGuard(string context, GpuCapabilities caps, GpuTuningSettings settings, out string error)
        {
            if (!string.IsNullOrEmpty(_cfg.StateDir))
            {
                GpuStateService.ArmPreCommitGuard(_cfg.StateDir, context, caps, settings);
            }
            return _hw.ApplySettings(settings, out error);
        }

        private bool RecoverFromFailure(string phaseName, string reason)
        {
            _state.TdrRecoveryCount++;
            LogEvent("WARN", phaseName, "Instability/TDR caught (" + reason + ") — resetting GPU to stock & recovering driver...");
            string resetErr;
            _hw.ResetToStock(out resetErr);
            if (!string.IsNullOrEmpty(_cfg.StateDir))
            {
                GpuStateService.ClearPreCommitGuard(_cfg.StateDir, "Reset to stock during zero-reboot TDR recovery: " + reason);
            }

            // Kill poisoned CUDA/D3D11 stress worker process immediately before waiting for WDDM recovery
            // so the display driver can release all old KMD context handles cleanly.
            _stress.ResetContextsAfterTdr();

            string recDetail;
            bool recovered = _hw.WaitForDriverRecovery(15000, out recDetail);
            LogEvent(recovered ? "INFO" : "ERROR", phaseName, recDetail);
            if (!recovered)
            {
                return false;
            }

            // Verify a fresh CUDA + D3D11 context initializes cleanly at Stock (0 / 0) BEFORE probing
            // the next offset — retries briefly while WDDM finishes rebuilding the compute adapter after NVML
            // wakes up, and aborts cleanly instead of cascading fake -15 MHz backoffs if init stays broken.
            string reinitErr = string.Empty;
            int maxAttempts = _hw.IsSimulated ? 1 : 4;
            for (int attempt = 1; attempt <= maxAttempts; attempt++)
            {
                if (IsStopped()) return false;
                if (_stress.Initialize(out reinitErr))
                {
                    if (attempt > 1)
                    {
                        LogEvent("INFO", phaseName, "Fresh GPU stress worker re-initialized cleanly at stock on attempt " + attempt.ToString(CultureInfo.InvariantCulture) + ".");
                    }
                    return true;
                }
                _stress.ResetContextsAfterTdr();
                if (attempt < maxAttempts)
                {
                    LogEvent("WARN", phaseName, "Post-TDR stress worker init attempt " + attempt.ToString(CultureInfo.InvariantCulture) + " waiting on WDDM (" + reinitErr + ")...");
                    Thread.Sleep(1000);
                }
            }

            LogEvent("ERROR", phaseName, "Post-TDR CUDA/D3D11 re-initialization failed at stock (0/0): " + reinitErr);
            return false;
        }

        private GpuDiscoveryState HandleUserStop()
        {
            string resetErr;
            _hw.ResetToStock(out resetErr);
            if (!string.IsNullOrEmpty(_cfg.StateDir))
            {
                GpuStateService.ClearPreCommitGuard(_cfg.StateDir, "Stopped by user — GPU reset to stock.");
                GpuStateService.ClearStopFlag(_cfg.StateDir);
            }
            _state.Status = "STOPPED";
            _state.StageLabel = "Stopped by user — GPU safely reset to stock (0 / 0).";
            LogEvent("WARN", _state.CurrentPhase, _state.StageLabel);
            PersistState();
            return _state;
        }

        public GpuDiscoveryState Run()
        {
            _state = new GpuDiscoveryState();
            _state.Status = "RUNNING";
            _state.IsSimulated = _hw.IsSimulated;
            _state.GoalPreset = GpuGoalPreset.Normalize(_cfg.GoalPreset);
            _state.TuneProfile = GpuTuneProfile.Normalize(_cfg.TuneProfile);
            _state.StartedUtc = DateTime.UtcNow.ToString("O", CultureInfo.InvariantCulture);
            _state.WorkerPid = Process.GetCurrentProcess().Id;
            _state.SafetyMarginCoreMhz = _cfg.SafetyMarginCoreMhz;
            _state.SafetyMarginMemMhz = _cfg.SafetyMarginMemMhz;

            if (!string.IsNullOrEmpty(_cfg.StateDir))
            {
                GpuStateService.ClearStopFlag(_cfg.StateDir);
            }

            GpuCapabilities caps = _hw.ProbeCapabilities();
            _state.Hardware = caps;
            if (!caps.Detected || !caps.VfUndervoltSupported)
            {
                _state.Status = "ABORTED";
                _state.AbortReason = string.IsNullOrEmpty(caps.Error)
                    ? "NVML V/F undervolting is unavailable on this GPU."
                    : caps.Error;
                _state.StageLabel = "Aborted: " + _state.AbortReason;
                PersistState();
                return _state;
            }

            string stressInitErr;
            if (!_stress.Initialize(out stressInitErr))
            {
                _state.Status = "ABORTED";
                _state.AbortReason = "Stress engine initialization failed: " + stressInitErr;
                _state.StageLabel = _state.AbortReason;
                PersistState();
                return _state;
            }

            int baselineMs, phase1StepMs, phase2Pulses, phase3VramPasses, phase4SoakMs, phase4Pulses, abVerifyMs;
            GetProfileDurations(out baselineMs, out phase1StepMs, out phase2Pulses, out phase3VramPasses, out phase4SoakMs, out phase4Pulses, out abVerifyMs);

            Mutex liveDiscMutex = null;
            if (!_hw.IsSimulated)
            {
                try
                {
                    liveDiscMutex = new Mutex(false, ActiveDiscoveryMutexName);
                }
                catch
                {
                    liveDiscMutex = null;
                }
            }

            try
            {
                // =========================================================================
                // PHASE 0 — Stock Baseline (0 / 0, unlocked clocks, 100% power)
                // =========================================================================
                UpdateProgress(0, "Phase0_StockBaseline", 4.0, "Phase 0/4: Resetting GPU to stock & measuring warm 3D + Compute + GDDR7 baseline...");
                string resetErr;
                if (!_hw.ResetToStock(out resetErr))
                {
                    _state.Status = "ABORTED";
                    _state.AbortReason = NvmlNvapiNative.IsPermissionDeniedError(resetErr)
                        ? "Administrator privileges are required to modify NVIDIA GPU clocks via NVML (" + resetErr + ")."
                        : "Failed to reset GPU to stock before Phase 0 baseline: " + resetErr;
                    _state.StageLabel = "Aborted: " + _state.AbortReason;
                    LogEvent("ERROR", "Phase0_StockBaseline", _state.AbortReason);
                    PersistState();
                    return _state;
                }

                if (IsStopped()) return HandleUserStop();

                GpuStressRunResult baseStress = _stress.RunCombinedStress(_hw, baselineMs, 0.0, true, IsStopped);
                if (IsStopped()) return HandleUserStop();
                if (!baseStress.Passed)
                {
                    _state.Status = "ABORTED";
                    _state.AbortReason = "Stock baseline unstable at 0/0: " + baseStress.FailureReason;
                    _state.StageLabel = _state.AbortReason;
                    PersistState();
                    return _state;
                }

                GpuStressRunResult baseVram = _stress.RunVramBandwidthCheck(_hw, phase3VramPasses, true, IsStopped);
                if (IsStopped()) return HandleUserStop();
                if (!baseVram.Passed)
                {
                    _state.Status = "ABORTED";
                    _state.AbortReason = "Stock GDDR7 baseline unstable: " + baseVram.FailureReason;
                    _state.StageLabel = _state.AbortReason;
                    PersistState();
                    return _state;
                }

                GpuMetricsSnapshot baseline = baseStress.Metrics.Clone();
                baseline.VramBandwidthGbs = baseVram.Metrics.VramBandwidthGbs;
                _state.Baseline = baseline;
                double baseThroughputPerMhz = baseline.ThroughputPerMhz;

                // Determine Goal Preset target boost cap & power ceiling from measured stock sustained clock
                int? targetCapMhz;
                double? targetPowerW;
                double? targetPowerPct;
                GpuGoalPreset.ComputePresetTargets(_state.GoalPreset, caps, baseline.CoreClockMhz, out targetCapMhz, out targetPowerW, out targetPowerPct);

                RecordStep(
                    0,
                    "Phase0_StockBaseline",
                    new GpuTuningSettings { CoreClockOffsetMhz = 0, MaxLockedClockMhz = null, MemClockOffsetMhz = 0, PowerLimitWatts = caps.PowerLimitDefaultW },
                    "PASS",
                    string.Format(
                        CultureInfo.InvariantCulture,
                        "Stock Baseline: {0} MHz @ {1:F0} mV · {2:F0} W · {3:F0}°C · {4:F0} GFLOPS · {5:F0} GB/s | Target ({6}): Cap {7}, Power {8:F0} W",
                        baseline.CoreClockMhz, baseline.VoltageMv, baseline.PowerWatts, baseline.TempC,
                        baseline.ComputeGflops, baseline.VramBandwidthGbs,
                        GpuGoalPreset.GetDisplayName(_state.GoalPreset),
                        targetCapMhz.HasValue ? targetCapMhz.Value.ToString(CultureInfo.InvariantCulture) + " MHz" : "Unlocked",
                        targetPowerW.HasValue ? targetPowerW.Value : 0.0),
                    baseline);

                // =========================================================================
                // PHASE 1 — Core V/F Curve Sweep ("Shift + Cap")
                // Decelerating step schedule: +45 -> +30 -> +15 MHz with zero-reboot TDR recovery
                // =========================================================================
                int maxCoreLimit = Math.Min(
                    _cfg.MaxCoreSweepOffsetMhz,
                    caps.CoreOffsetMaxMhz.HasValue ? caps.CoreOffsetMaxMhz.Value : 1000);
                int[] stepSchedule = new int[] { 45, 30, 15 };
                int bestCoreOffset = 0;
                int lowestFailedCoreOffset = maxCoreLimit + 1;
                GpuMetricsSnapshot bestCoreMetrics = baseline.Clone();
                int stepIdx = 0;

                UpdateProgress(1, "Phase1_CoreVfSweep", 18.0, "Phase 1/4: Sweeping Core V/F curve (+45 -> +30 -> +15 MHz) under 3D + CUDA checksums...");

                while (stepIdx < stepSchedule.Length)
                {
                    if (IsStopped()) return HandleUserStop();
                    int delta = stepSchedule[stepIdx];
                    int candidate = bestCoreOffset + delta;
                    if (candidate > maxCoreLimit || candidate >= lowestFailedCoreOffset)
                    {
                        stepIdx++;
                        continue;
                    }

                    double phase1Pct = 18.0 + Math.Min(32.0, ((double)candidate / Math.Max(1.0, (double)maxCoreLimit)) * 32.0);
                    UpdateProgress(
                        1,
                        "Phase1_CoreVfSweep",
                        phase1Pct,
                        string.Format(
                            CultureInfo.InvariantCulture,
                            "Phase 1/4: Testing Core +{0} MHz (step +{1} MHz, Cap {2})...",
                            candidate,
                            delta,
                            targetCapMhz.HasValue ? targetCapMhz.Value + " MHz" : "Unlocked"));

                    GpuTuningSettings candSettings = new GpuTuningSettings();
                    candSettings.CoreClockOffsetMhz = candidate;
                    candSettings.MaxLockedClockMhz = targetCapMhz;
                    candSettings.MemClockOffsetMhz = 0;
                    candSettings.PowerLimitWatts = targetPowerW;
                    candSettings.PowerLimitPct = targetPowerPct;

                    string applyErr;
                    if (!CommitSettingsWithGuard("phase1_core_sweep", caps, candSettings, out applyErr))
                    {
                        if (NvmlNvapiNative.IsPermissionDeniedError(applyErr))
                        {
                            if (!string.IsNullOrEmpty(_cfg.StateDir))
                            {
                                GpuStateService.ClearPreCommitGuard(_cfg.StateDir, "Aborted due to missing Administrator privileges.");
                            }
                            _state.Status = "ABORTED";
                            _state.AbortReason = "Administrator privileges are required for NVML V/F offset writes (" + applyErr + ").";
                            _state.StageLabel = "Aborted: " + _state.AbortReason;
                            LogEvent("ERROR", "Phase1_CoreVfSweep", _state.AbortReason);
                            PersistState();
                            return _state;
                        }
                        lowestFailedCoreOffset = Math.Min(lowestFailedCoreOffset, candidate);
                        RecordStep(1, "Phase1_CoreVfSweep", candSettings, "FAIL", "NVML apply rejected: " + applyErr, null);
                        if (!RecoverFromFailure("Phase1_CoreVfSweep", applyErr))
                        {
                            _state.Status = "ABORTED";
                            _state.AbortReason = "Driver failed to recover after NVML error: " + applyErr;
                            _state.StageLabel = "Aborted: " + _state.AbortReason;
                            PersistState();
                            return _state;
                        }
                        stepIdx++;
                        continue;
                    }

                    GpuStressRunResult stepRes = _stress.RunCombinedStress(_hw, phase1StepMs, baseThroughputPerMhz, false, IsStopped);
                    if (IsStopped()) return HandleUserStop();

                    if (stepRes.Passed)
                    {
                        bestCoreOffset = candidate;
                        bestCoreMetrics = stepRes.Metrics.Clone();
                        RecordStep(
                            1,
                            "Phase1_CoreVfSweep",
                            candSettings,
                            "PASS",
                            string.Format(
                                CultureInfo.InvariantCulture,
                                "Core +{0} MHz PASS: {1} MHz @ {2:F0} mV ({3:+0.0;-0.0;0.0} mV) · {4:F0} W · {5:F0}°C",
                                candidate,
                                stepRes.Metrics.CoreClockMhz,
                                stepRes.Metrics.VoltageMv,
                                stepRes.Metrics.VoltageMv - baseline.VoltageMv,
                                stepRes.Metrics.PowerWatts,
                                stepRes.Metrics.TempC),
                            stepRes.Metrics);
                    }
                    else
                    {
                        lowestFailedCoreOffset = Math.Min(lowestFailedCoreOffset, candidate);
                        string outcomeTag = stepRes.TdrDetected ? "TDR_RECOVERED" : (stepRes.ClockStretchDetected ? "STRETCH" : "FAIL");
                        RecordStep(
                            1,
                            "Phase1_CoreVfSweep",
                            candSettings,
                            outcomeTag,
                            string.Format(CultureInfo.InvariantCulture, "Core +{0} MHz {1}: {2}", candidate, outcomeTag, stepRes.FailureReason),
                            stepRes.Metrics);

                        if (!RecoverFromFailure("Phase1_CoreVfSweep", stepRes.FailureReason))
                        {
                            _state.Status = "ABORTED";
                            _state.AbortReason = "GPU driver did not recover after TDR at +" + candidate + " MHz.";
                            PersistState();
                            return _state;
                        }

                        // Narrow step size (+45 -> +30 -> +15 MHz)
                        stepIdx++;
                    }
                }

                // =========================================================================
                // PHASE 2 — Idle <-> Boost Transient Cliff-Drop Gate
                // =========================================================================
                UpdateProgress(2, "Phase2_TransientCliffGate", 54.0, "Phase 2/4: Running P8 Idle <-> P0 100% transient cliff-drop gate...");
                while (true)
                {
                    if (IsStopped()) return HandleUserStop();

                    GpuTuningSettings transSettings = new GpuTuningSettings();
                    transSettings.CoreClockOffsetMhz = bestCoreOffset;
                    transSettings.MaxLockedClockMhz = targetCapMhz;
                    transSettings.MemClockOffsetMhz = 0;
                    transSettings.PowerLimitWatts = targetPowerW;
                    transSettings.PowerLimitPct = targetPowerPct;

                    string applyErr;
                    if (!CommitSettingsWithGuard("phase2_transient_gate", caps, transSettings, out applyErr))
                    {
                        if (!RecoverFromFailure("Phase2_TransientCliffGate", applyErr))
                        {
                            _state.Status = "ABORTED";
                            _state.AbortReason = "Driver failed to recover during Phase 2 NVML apply (" + applyErr + ").";
                            _state.StageLabel = "Aborted: " + _state.AbortReason;
                            PersistState();
                            return _state;
                        }
                        if (bestCoreOffset <= 0) break;
                        bestCoreOffset = Math.Max(0, bestCoreOffset - 15);
                        continue;
                    }

                    GpuStressRunResult transRes = _stress.RunTransientCliffGate(_hw, phase2Pulses, baseThroughputPerMhz, IsStopped);
                    if (IsStopped()) return HandleUserStop();

                    if (transRes.Passed)
                    {
                        bestCoreMetrics = transRes.Metrics.Clone();
                        RecordStep(
                            2,
                            "Phase2_TransientCliffGate",
                            transSettings,
                            "PASS",
                            string.Format(
                                CultureInfo.InvariantCulture,
                                "Transient Cliff Gate PASS ({0} pulses) at Core +{1} MHz @ {2:F0} mV",
                                transRes.SamplesCollected,
                                bestCoreOffset,
                                transRes.Metrics.VoltageMv),
                            transRes.Metrics);
                        break;
                    }
                    else
                    {
                        RecordStep(
                            2,
                            "Phase2_TransientCliffGate",
                            transSettings,
                            "BACKOFF",
                            string.Format(
                                CultureInfo.InvariantCulture,
                                "Transient failure at Core +{0} MHz ({1}) — backing off -15 MHz.",
                                bestCoreOffset,
                                transRes.FailureReason),
                            transRes.Metrics);

                        if (!RecoverFromFailure("Phase2_TransientCliffGate", transRes.FailureReason))
                        {
                            _state.Status = "ABORTED";
                            _state.AbortReason = "Driver failed to recover during Phase 2 transient gate.";
                            PersistState();
                            return _state;
                        }

                        if (bestCoreOffset <= 0) break;
                        bestCoreOffset = Math.Max(0, bestCoreOffset - 15);
                    }
                }

                // =========================================================================
                // PHASE 3 — GDDR7 Memory Bandwidth-Knee Sweep (+250 MHz increments)
                // Stops on checksum error OR ECC-retry bandwidth plateau/dip!
                // =========================================================================
                UpdateProgress(3, "Phase3_Gddr7BandwidthKnee", 68.0, "Phase 3/4: Sweeping GDDR7 memory (+250 MHz steps) for peak bandwidth knee...");
                int maxMemLimit = Math.Min(
                    _cfg.MaxMemSweepOffsetMhz,
                    caps.MemOffsetMaxMhz.HasValue ? caps.MemOffsetMaxMhz.Value : 6000);
                int bestMemOffset = 0;
                double peakVramGbs = baseline.VramBandwidthGbs;
                int plateauStreak = 0;

                // Probe GDDR7 memory-chip bandwidth knee at uncapped stock Core (0 MHz, default power)
                // — apples-to-apples with Phase 0's stock GDDR7 baseline — so NVML locked boost caps at low Vmin
                // never trigger Blackwell's 25/28 crossbar divider step-down mid-sweep. Phase 4 then applies and
                // soak-verifies Core + Cap + Power + GDDR7 together.
                for (int memCand = 250; memCand <= maxMemLimit; memCand += 250)
                {
                    if (IsStopped()) return HandleUserStop();

                    double phase3Pct = 68.0 + Math.Min(16.0, ((double)memCand / Math.Max(1.0, (double)maxMemLimit)) * 16.0);
                    UpdateProgress(
                        3,
                        "Phase3_Gddr7BandwidthKnee",
                        phase3Pct,
                        string.Format(CultureInfo.InvariantCulture, "Phase 3/4: Testing GDDR7 +{0} MHz (peak so far {1:F1} GB/s)...", memCand, peakVramGbs));

                    GpuTuningSettings memSettings = new GpuTuningSettings();
                    memSettings.CoreClockOffsetMhz = 0;
                    memSettings.MaxLockedClockMhz = null;
                    memSettings.MemClockOffsetMhz = memCand;
                    memSettings.PowerLimitWatts = caps.PowerLimitDefaultW;
                    memSettings.PowerLimitPct = 100.0;

                    string applyErr;
                    if (!CommitSettingsWithGuard("phase3_gddr7_knee", caps, memSettings, out applyErr))
                    {
                        RecordStep(3, "Phase3_Gddr7BandwidthKnee", memSettings, "FAIL", "NVML mem offset rejected: " + applyErr, null);
                        if (!RecoverFromFailure("Phase3_Gddr7BandwidthKnee", applyErr))
                        {
                            _state.Status = "ABORTED";
                            _state.AbortReason = "Driver failed to recover during Phase 3 GDDR7 apply (" + applyErr + ").";
                            _state.StageLabel = "Aborted: " + _state.AbortReason;
                            PersistState();
                            return _state;
                        }
                        break;
                    }

                    GpuStressRunResult memRes = _stress.RunVramBandwidthCheck(_hw, phase3VramPasses, false, IsStopped);
                    if (IsStopped()) return HandleUserStop();

                    if (!memRes.Passed)
                    {
                        RecordStep(
                            3,
                            "Phase3_Gddr7BandwidthKnee",
                            memSettings,
                            "FAIL",
                            string.Format(CultureInfo.InvariantCulture, "GDDR7 +{0} MHz error ({1}) — locking prior clean +{2} MHz.", memCand, memRes.FailureReason, bestMemOffset),
                            memRes.Metrics);
                        if (!RecoverFromFailure("Phase3_Gddr7BandwidthKnee", memRes.FailureReason))
                        {
                            _state.Status = "ABORTED";
                            _state.AbortReason = "Driver failed to recover during Phase 3 GDDR7 sweep (" + memRes.FailureReason + ").";
                            _state.StageLabel = "Aborted: " + _state.AbortReason;
                            PersistState();
                            return _state;
                        }
                        break;
                    }

                    double curGbs = memRes.Metrics.VramBandwidthGbs;
                    double gainPct = peakVramGbs > 0.1 ? ((curGbs - peakVramGbs) / peakVramGbs) * 100.0 : 0.0;

                    // GDDR7 ECC-retry dip detection: >= 1.5% drop below peak means error correction is silently throttling bandwidth.
                    // Confirm across up to 3 spaced probes (900 ms apart -> ~3.8s window) so transient ~1.5-2.2s desktop/WDDM GPU
                    // contention bursts clear cleanly, whereas time-invariant hardware GDDR7 ECC throttling stays depressed on all probes.
                    if (peakVramGbs > 0.1 && curGbs < peakVramGbs * 0.985)
                    {
                        double confirmedGbs = curGbs;
                        GpuMetricsSnapshot lastConfirmMetrics = memRes.Metrics;
                        bool dipRecovered = false;
                        bool dipHardFailed = false;
                        for (int retry = 0; retry < 3; retry++)
                        {
                            if (!_hw.IsSimulated) Thread.Sleep(900);
                            if (IsStopped()) return HandleUserStop();
                            GpuStressRunResult confirmMem = _stress.RunVramBandwidthCheck(_hw, phase3VramPasses, false, IsStopped);
                            if (IsStopped()) return HandleUserStop();
                            if (!confirmMem.Passed)
                            {
                                RecordStep(
                                    3,
                                    "Phase3_Gddr7BandwidthKnee",
                                    memSettings,
                                    "FAIL",
                                    string.Format(CultureInfo.InvariantCulture, "GDDR7 +{0} MHz confirm error ({1}) - locking prior clean +{2} MHz.", memCand, confirmMem.FailureReason, bestMemOffset),
                                    confirmMem.Metrics);
                                if (!RecoverFromFailure("Phase3_Gddr7BandwidthKnee", confirmMem.FailureReason))
                                {
                                    _state.Status = "ABORTED";
                                    _state.AbortReason = "Driver failed to recover during Phase 3 GDDR7 sweep (" + confirmMem.FailureReason + ").";
                                    _state.StageLabel = "Aborted: " + _state.AbortReason;
                                    PersistState();
                                    return _state;
                                }
                                dipHardFailed = true;
                                break;
                            }
                            lastConfirmMetrics = confirmMem.Metrics;
                            if (confirmMem.Metrics.VramBandwidthGbs > confirmedGbs)
                            {
                                confirmedGbs = confirmMem.Metrics.VramBandwidthGbs;
                            }
                            if (confirmMem.Metrics.VramBandwidthGbs >= peakVramGbs * 0.985)
                            {
                                memRes = confirmMem;
                                curGbs = confirmMem.Metrics.VramBandwidthGbs;
                                gainPct = ((curGbs - peakVramGbs) / peakVramGbs) * 100.0;
                                dipRecovered = true;
                                break;
                            }
                        }
                        if (dipHardFailed) break;
                        if (!dipRecovered)
                        {
                            RecordStep(
                                3,
                                "Phase3_Gddr7BandwidthKnee",
                                memSettings,
                                "KNEE_DETECTED",
                                string.Format(
                                    CultureInfo.InvariantCulture,
                                    "GDDR7 ECC-retry bandwidth dip confirmed at +{0} MHz ({1:F1} GB/s vs peak {2:F1} GB/s · Core {3} / Mem {4} MHz) - stopping at +{5} MHz knee.",
                                    memCand, confirmedGbs, peakVramGbs, lastConfirmMetrics.CoreClockMhz, lastConfirmMetrics.MemClockMhz, bestMemOffset),
                                lastConfirmMetrics);
                            break;
                        }
                    }

                    if (curGbs > peakVramGbs * 1.0035)
                    {
                        peakVramGbs = curGbs;
                        bestMemOffset = memCand;
                        plateauStreak = 0;
                        RecordStep(
                            3,
                            "Phase3_Gddr7BandwidthKnee",
                            memSettings,
                            "PASS",
                            string.Format(
                                CultureInfo.InvariantCulture,
                                "GDDR7 +{0} MHz PASS: {1:F1} GB/s ({2:+0.0;-0.0;0.0}% vs prior peak · Core {3} / Mem {4} MHz)",
                                memCand, curGbs, gainPct, memRes.Metrics.CoreClockMhz, memRes.Metrics.MemClockMhz),
                            memRes.Metrics);
                    }
                    else
                    {
                        plateauStreak++;
                        if (memCand >= 750 && plateauStreak >= 2)
                        {
                            bool platRecovered = false;
                            bool platHardFailed = false;
                            for (int retry = 0; retry < 3; retry++)
                            {
                                if (!_hw.IsSimulated) Thread.Sleep(900);
                                if (IsStopped()) return HandleUserStop();
                                GpuStressRunResult confirmPlat = _stress.RunVramBandwidthCheck(_hw, phase3VramPasses, false, IsStopped);
                                if (IsStopped()) return HandleUserStop();
                                if (!confirmPlat.Passed)
                                {
                                    RecordStep(
                                        3,
                                        "Phase3_Gddr7BandwidthKnee",
                                        memSettings,
                                        "FAIL",
                                        string.Format(CultureInfo.InvariantCulture, "GDDR7 +{0} MHz plateau confirm error ({1}) - locking prior clean +{2} MHz.", memCand, confirmPlat.FailureReason, bestMemOffset),
                                        confirmPlat.Metrics);
                                    if (!RecoverFromFailure("Phase3_Gddr7BandwidthKnee", confirmPlat.FailureReason))
                                    {
                                        _state.Status = "ABORTED";
                                        _state.AbortReason = "Driver failed to recover during Phase 3 GDDR7 sweep (" + confirmPlat.FailureReason + ").";
                                        _state.StageLabel = "Aborted: " + _state.AbortReason;
                                        PersistState();
                                        return _state;
                                    }
                                    platHardFailed = true;
                                    break;
                                }
                                if (confirmPlat.Metrics.VramBandwidthGbs > curGbs)
                                {
                                    curGbs = confirmPlat.Metrics.VramBandwidthGbs;
                                }
                                if (confirmPlat.Metrics.VramBandwidthGbs > peakVramGbs * 1.0035)
                                {
                                    double platGainPct = peakVramGbs > 0.1 ? ((confirmPlat.Metrics.VramBandwidthGbs - peakVramGbs) / peakVramGbs) * 100.0 : 0.0;
                                    peakVramGbs = confirmPlat.Metrics.VramBandwidthGbs;
                                    bestMemOffset = memCand;
                                    plateauStreak = 0;
                                    RecordStep(
                                        3,
                                        "Phase3_Gddr7BandwidthKnee",
                                        memSettings,
                                        "PASS",
                                        string.Format(
                                            CultureInfo.InvariantCulture,
                                            "GDDR7 +{0} MHz PASS (settled re-probe): {1:F1} GB/s ({2:+0.0;-0.0;0.0}% vs prior peak · Core {3} / Mem {4} MHz)",
                                            memCand, peakVramGbs, platGainPct, confirmPlat.Metrics.CoreClockMhz, confirmPlat.Metrics.MemClockMhz),
                                        confirmPlat.Metrics);
                                    platRecovered = true;
                                    break;
                                }
                            }
                            if (platHardFailed) break;
                            if (platRecovered) continue;
                        }
                        RecordStep(
                            3,
                            "Phase3_Gddr7BandwidthKnee",
                            memSettings,
                            "PLATEAU",
                            string.Format(
                                CultureInfo.InvariantCulture,
                                "GDDR7 +{0} MHz plateau: {1:F1} GB/s (peak {2:F1} GB/s at +{3} MHz · Core {4} / Mem {5} MHz, streak {6}/2)",
                                memCand, curGbs, peakVramGbs, bestMemOffset, memRes.Metrics.CoreClockMhz, memRes.Metrics.MemClockMhz, plateauStreak),
                            memRes.Metrics);
                        if (memCand >= 750 && plateauStreak >= 2)
                        {
                            break;
                        }
                    }
                }

                // Store raw discovered peak before safety margin
                _state.Discovered = new GpuTuningSettings();
                _state.Discovered.CoreClockOffsetMhz = bestCoreOffset;
                _state.Discovered.MaxLockedClockMhz = targetCapMhz;
                _state.Discovered.MemClockOffsetMhz = bestMemOffset;
                _state.Discovered.PowerLimitWatts = targetPowerW;
                _state.Discovered.PowerLimitPct = targetPowerPct;
                _state.Discovered.TargetVoltageMv = bestCoreMetrics.VoltageMv > 0 ? (int?)((int)Math.Round(bestCoreMetrics.VoltageMv)) : null;

                // =========================================================================
                // PHASE 4 — Safety Margin (-15 MHz Core / -250 MHz Mem), Combined Soak & A/B
                // =========================================================================
                int coreMargin = _cfg.SafetyMarginCoreMhz <= 0 ? _cfg.SafetyMarginCoreMhz : -Math.Abs(_cfg.SafetyMarginCoreMhz);
                int memMargin = _cfg.SafetyMarginMemMhz <= 0 ? _cfg.SafetyMarginMemMhz : -Math.Abs(_cfg.SafetyMarginMemMhz);

                int finalCore = Math.Max(0, bestCoreOffset + coreMargin);
                int finalMem = Math.Max(0, bestMemOffset + memMargin);

                UpdateProgress(
                    4,
                    "Phase4_CombinedSoakAndAB",
                    86.0,
                    string.Format(
                        CultureInfo.InvariantCulture,
                        "Phase 4/4: Applying safety margin (Core +{0} MHz, Mem +{1} MHz) & running combined 3D + Compute + Transient soak...",
                        finalCore,
                        finalMem));

                GpuTuningSettings finalSettings = null;
                GpuMetricsSnapshot finalTunedMetrics = null;
                bool soakPassed = false;
                string lastSoakFailure = string.Empty;
                int coreOnlyBackoffs = 0;

                for (int soakAttempt = 0; soakAttempt < 5; soakAttempt++)
                {
                    if (IsStopped()) return HandleUserStop();

                    finalSettings = new GpuTuningSettings();
                    finalSettings.CoreClockOffsetMhz = finalCore;
                    finalSettings.MaxLockedClockMhz = targetCapMhz;
                    finalSettings.MemClockOffsetMhz = finalMem;
                    finalSettings.PowerLimitWatts = targetPowerW;
                    finalSettings.PowerLimitPct = targetPowerPct;

                    _stress.ReleaseGpuContexts();
                    if (!_hw.IsSimulated) Thread.Sleep(50);

                    string applyErr;
                    if (!CommitSettingsWithGuard("phase4_combined_soak", caps, finalSettings, out applyErr))
                    {
                        lastSoakFailure = "NVML apply failed: " + applyErr;
                        if (!RecoverFromFailure("Phase4_CombinedSoakAndAB", applyErr))
                        {
                            _state.Status = "ABORTED";
                            _state.AbortReason = "Driver failed to recover during Phase 4 apply (" + applyErr + ").";
                            _state.StageLabel = "Aborted: " + _state.AbortReason;
                            PersistState();
                            return _state;
                        }
                        if (finalCore == 0 && finalMem == 0) break;
                        finalCore = Math.Max(0, finalCore - 15);
                        finalMem = Math.Max(0, finalMem - 250);
                        continue;
                    }

                    // Spawn a clean post-apply stress worker context after locking Phase 4's combined
                    // Core + Cap + GDDR7 settings in NVML so CUDA/D3D11/Vulkan initialize cleanly
                    // against the target V/F and memory state (preventing stale pre-apply crossbar state).
                    if (!_hw.IsSimulated)
                    {
                        _stress.ResetContextsAfterTdr();
                        string p4InitErr;
                        if (!_stress.Initialize(out p4InitErr))
                        {
                            lastSoakFailure = "Phase 4 worker context refresh failed: " + p4InitErr;
                            if (!RecoverFromFailure("Phase4_CombinedSoakAndAB", lastSoakFailure))
                            {
                                _state.Status = "ABORTED";
                                _state.AbortReason = "Driver failed to recover during Phase 4 worker refresh (" + p4InitErr + ").";
                                _state.StageLabel = "Aborted: " + _state.AbortReason;
                                PersistState();
                                return _state;
                            }
                            if (finalCore == 0 && finalMem == 0) break;
                            finalCore = Math.Max(0, finalCore - 15);
                            finalMem = Math.Max(0, finalMem - 250);
                            continue;
                        }
                    }

                    GpuStressRunResult soakSteady = _stress.RunCombinedStress(_hw, phase4SoakMs, baseThroughputPerMhz, false, IsStopped);
                    if (IsStopped()) return HandleUserStop();

                    GpuStressRunResult soakTrans = soakSteady.Passed
                        ? _stress.RunTransientCliffGate(_hw, phase4Pulses, baseThroughputPerMhz, IsStopped)
                        : soakSteady;
                    if (IsStopped()) return HandleUserStop();

                    GpuStressRunResult soakVram = (soakSteady.Passed && soakTrans.Passed)
                        ? _stress.RunVramBandwidthCheck(_hw, phase3VramPasses, false, IsStopped)
                        : soakTrans;
                    if (IsStopped()) return HandleUserStop();

                    // Guard final recorded GDDR7 bandwidth against a coincidental ~1.8s desktop/WDDM GPU burst
                    // while strictly requiring checksum verification to pass on any follow-up probe too.
                    if (soakSteady.Passed && soakTrans.Passed && soakVram.Passed && !_hw.IsSimulated &&
                        finalMem > 0 && bestMemOffset > 0 && peakVramGbs > baseline.VramBandwidthGbs + 5.0)
                    {
                        double expectedVramFloor = baseline.VramBandwidthGbs +
                            ((peakVramGbs - baseline.VramBandwidthGbs) * ((double)finalMem / (double)bestMemOffset) * 0.65);
                        if (soakVram.Metrics.VramBandwidthGbs < expectedVramFloor)
                        {
                            Thread.Sleep(1000);
                            if (IsStopped()) return HandleUserStop();
                            GpuStressRunResult soakVram2 = _stress.RunVramBandwidthCheck(_hw, phase3VramPasses, false, IsStopped);
                            if (IsStopped()) return HandleUserStop();
                            if (!soakVram2.Passed)
                            {
                                soakVram = soakVram2;
                            }
                            else if (soakVram2.Metrics.VramBandwidthGbs > soakVram.Metrics.VramBandwidthGbs)
                            {
                                soakVram = soakVram2;
                            }
                        }
                    }

                    GpuStressRunResult abRun = null;
                    if (soakSteady.Passed && soakTrans.Passed && soakVram.Passed)
                    {
                        // Final Stock-vs-Tuned A/B steady measurement — MUST also pass cleanly!
                        UpdateProgress(4, "Phase4_CombinedSoakAndAB", 95.0, "Phase 4/4: Running final Stock-vs-Tuned A/B validation...");
                        abRun = _stress.RunCombinedStress(_hw, abVerifyMs, baseThroughputPerMhz, false, IsStopped);
                        if (IsStopped()) return HandleUserStop();
                    }

                    if (soakSteady.Passed && soakTrans.Passed && soakVram.Passed && abRun != null && abRun.Passed)
                    {
                        soakPassed = true;
                        finalTunedMetrics = abRun.Metrics.Clone();
                        finalTunedMetrics.VramBandwidthGbs = soakVram.Metrics.VramBandwidthGbs;
                        finalSettings.TargetVoltageMv = finalTunedMetrics.VoltageMv > 0
                            ? (int?)((int)Math.Round(finalTunedMetrics.VoltageMv))
                            : null;

                        RecordStep(
                            4,
                            "Phase4_CombinedSoakAndAB",
                            finalSettings,
                            "PASS",
                            string.Format(
                                CultureInfo.InvariantCulture,
                                "Combined Soak & A/B PASS: {0} MHz @ {1:F0} mV · {2:F0} W · {3:F0}°C · {4:F1} GB/s",
                                finalTunedMetrics.CoreClockMhz,
                                finalTunedMetrics.VoltageMv,
                                finalTunedMetrics.PowerWatts,
                                finalTunedMetrics.TempC,
                                finalTunedMetrics.VramBandwidthGbs),
                            finalTunedMetrics);
                        break;
                    }
                    else
                    {
                        GpuStressRunResult failingRun = !soakSteady.Passed
                            ? soakSteady
                            : (!soakTrans.Passed
                                ? soakTrans
                                : (!soakVram.Passed ? soakVram : abRun));
                        string failMsg = !soakSteady.Passed
                            ? soakSteady.FailureReason
                            : (!soakTrans.Passed
                                ? soakTrans.FailureReason
                                : (!soakVram.Passed ? soakVram.FailureReason : (abRun != null ? abRun.FailureReason : "Final A/B failed.")));
                        lastSoakFailure = failMsg;

                        bool vramOnlyFail = soakSteady.Passed && soakTrans.Passed && !soakVram.Passed;
                        bool pureCoreMathOrStretch = !vramOnlyFail &&
                            failingRun != null &&
                            !failingRun.TdrDetected &&
                            !failingRun.DisplayEvent4101Detected &&
                            (failingRun.MathMismatchDetected || failingRun.ClockStretchDetected) &&
                            (failingRun.FailureReason == null || failingRun.FailureReason.IndexOf("GDDR7", StringComparison.OrdinalIgnoreCase) < 0) &&
                            finalCore > 0 &&
                            coreOnlyBackoffs < 2;

                        bool backOffCore;
                        bool backOffMem;
                        if (vramOnlyFail && finalMem > 0)
                        {
                            backOffCore = false;
                            backOffMem = true;
                        }
                        else if (pureCoreMathOrStretch)
                        {
                            backOffCore = true;
                            backOffMem = false;
                            coreOnlyBackoffs++;
                        }
                        else
                        {
                            backOffCore = (finalCore > 0);
                            backOffMem = (finalMem > 0);
                        }

                        string backoffDesc = (backOffCore && backOffMem)
                            ? "-15 MHz Core / -250 MHz Mem"
                            : (backOffCore ? "-15 MHz Core" : "-250 MHz Mem");
                        RecordStep(
                            4,
                            "Phase4_CombinedSoakAndAB",
                            finalSettings,
                            "BACKOFF",
                            string.Format(CultureInfo.InvariantCulture, "Phase 4 soak failure ({0}) — backing off {1}.", failMsg, backoffDesc),
                            soakSteady.Metrics);
                        if (!RecoverFromFailure("Phase4_CombinedSoakAndAB", failMsg))
                        {
                            _state.Status = "ABORTED";
                            _state.AbortReason = "Driver failed to recover during Phase 4 soak.";
                            _state.StageLabel = "Aborted: " + _state.AbortReason;
                            PersistState();
                            return _state;
                        }
                        if (finalCore == 0 && finalMem == 0) break;
                        if (backOffCore) finalCore = Math.Max(0, finalCore - 15);
                        if (backOffMem) finalMem = Math.Max(0, finalMem - 250);
                    }
                }

                if (!soakPassed || finalSettings == null || finalTunedMetrics == null)
                {
                    // NEVER save or declare COMPLETED on unverified settings! Reset to stock and ABORT honestly.
                    string rbErr;
                    _hw.ResetToStock(out rbErr);
                    if (!string.IsNullOrEmpty(_cfg.StateDir))
                    {
                        GpuStateService.ClearPreCommitGuard(_cfg.StateDir, "Phase 4 soak did not verify stable — GPU reset to stock.");
                    }
                    _state.Recommended = new GpuTuningSettings();
                    _state.Status = "ABORTED";
                    _state.AbortReason = "Phase 4 combined soak failed after safety backoffs (GPU safely reset to stock): " + lastSoakFailure;
                    _state.StageLabel = "Aborted (GPU reset to stock): " + _state.AbortReason;
                    LogEvent("ERROR", "Phase4_CombinedSoakAndAB", _state.AbortReason);
                    PersistState();
                    return _state;
                }

                _state.Recommended = finalSettings;
                _state.Tuned = finalTunedMetrics;
                _state.Delta = GpuDeltaSummary.Compute(baseline, finalTunedMetrics);

                // Save cross-ecosystem .uvgpu.json (schemaVersion 1)
                string profileLabel = string.Format(
                    CultureInfo.InvariantCulture,
                    "{0} {1} ({2:+#;-#;0}MHz)",
                    ShortenGpuName(caps.GpuName),
                    GpuGoalPreset.GetDisplayName(_state.GoalPreset),
                    finalSettings.CoreClockOffsetMhz);

                if (!string.IsNullOrEmpty(_cfg.ProfilesDir))
                {
                    string notes = string.Format(
                        CultureInfo.InvariantCulture,
                        "Automated 5-phase {0} ({1}) tune. Delta: {2:+0.0;-0.0;0.0} mV, {3:+0.0;-0.0;0.0} W, {4:+0.0;-0.0;0.0}°C, {5:+0.0;-0.0;0.0}% perf. TDR recoveries: {6}.",
                        GpuGoalPreset.GetDisplayName(_state.GoalPreset),
                        _state.TuneProfile,
                        _state.Delta.VoltageDeltaMv,
                        _state.Delta.PowerDeltaWatts,
                        _state.Delta.TempDeltaC,
                        _state.Delta.PerfDeltaPct,
                        _state.TdrRecoveryCount);
                    GpuProfileEntry saved = GpuStateService.SaveGpuProfile(
                        _cfg.ProfilesDir,
                        profileLabel,
                        _state.GoalPreset,
                        caps,
                        finalSettings,
                        baseline,
                        finalTunedMetrics,
                        coreMargin,
                        memMargin,
                        notes,
                        string.Empty);
                    if (saved != null)
                    {
                        _state.ActiveProfileId = saved.Id;
                        _state.ActiveProfileName = saved.Name;
                        _state.ActiveProfilePath = saved.FilePath;
                    }
                }

                // Clear pre-commit guard cleanly now that final tuned profile is verified stable!
                if (!string.IsNullOrEmpty(_cfg.StateDir))
                {
                    GpuStateService.ClearPreCommitGuard(_cfg.StateDir, "Phase 4 combined soak & A/B verified stable.");
                }

                _state.Status = "COMPLETED";
                _state.CompletedUtc = DateTime.UtcNow.ToString("O", CultureInfo.InvariantCulture);
                UpdateProgress(
                    4,
                    "Phase4_CombinedSoakAndAB",
                    100.0,
                    string.Format(
                        CultureInfo.InvariantCulture,
                        "Complete — Core {0:+#;-#;0} MHz · Cap {1} · Mem {2:+#;-#;0} MHz · {3:+0.0;-0.0;0.0} mV · {4:+0.0;-0.0;0.0} W · {5:+0.0;-0.0;0.0}% Perf",
                        finalSettings.CoreClockOffsetMhz,
                        finalSettings.MaxLockedClockMhz.HasValue ? finalSettings.MaxLockedClockMhz.Value + " MHz" : "Unlocked",
                        finalSettings.MemClockOffsetMhz,
                        _state.Delta.VoltageDeltaMv,
                        _state.Delta.PowerDeltaWatts,
                        _state.Delta.PerfDeltaPct));
                return _state;
            }
            catch (Exception ex)
            {
                string rbErr;
                _hw.ResetToStock(out rbErr);
                if (!string.IsNullOrEmpty(_cfg.StateDir))
                {
                    GpuStateService.ClearPreCommitGuard(_cfg.StateDir, "Unhandled exception reset GPU to stock: " + ex.Message);
                }
                _state.Status = "ABORTED";
                _state.AbortReason = ex.Message;
                _state.StageLabel = "Aborted (GPU reset to stock): " + ex.Message;
                LogEvent("ERROR", _state.CurrentPhase, _state.StageLabel);
                PersistState();
                return _state;
            }
            finally
            {
                if (liveDiscMutex != null)
                {
                    try { liveDiscMutex.Dispose(); } catch { }
                    liveDiscMutex = null;
                }
            }
        }

        private static string ShortenGpuName(string name)
        {
            if (string.IsNullOrEmpty(name)) return "GPU";
            string s = name.Replace("NVIDIA GeForce ", string.Empty).Replace("NVIDIA ", string.Empty).Trim();
            return s.Length > 0 ? s : "GPU";
        }
    }
}
