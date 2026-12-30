using System;
using System.Collections.Generic;
using System.Globalization;

namespace Undervolty.App
{
    public static class GpuGoalPreset
    {
        public const string SweetSpot = "SweetSpot";
        public const string Quiet = "Quiet";
        public const string MaxFps = "MaxFps";

        public static string Normalize(string value)
        {
            if (string.IsNullOrEmpty(value)) return SweetSpot;
            string v = value.Trim();
            if (string.Equals(v, Quiet, StringComparison.OrdinalIgnoreCase) ||
                v.IndexOf("quiet", StringComparison.OrdinalIgnoreCase) >= 0 ||
                v.IndexOf("efficiency", StringComparison.OrdinalIgnoreCase) >= 0)
            {
                return Quiet;
            }
            if (string.Equals(v, MaxFps, StringComparison.OrdinalIgnoreCase) ||
                v.IndexOf("max", StringComparison.OrdinalIgnoreCase) >= 0 && v.IndexOf("fps", StringComparison.OrdinalIgnoreCase) >= 0 ||
                v.IndexOf("overclock", StringComparison.OrdinalIgnoreCase) >= 0)
            {
                return MaxFps;
            }
            return SweetSpot;
        }

        public static string GetDisplayName(string preset)
        {
            string norm = Normalize(preset);
            if (norm == Quiet) return "Quiet / Max Efficiency";
            if (norm == MaxFps) return "Max FPS Overclock";
            return "Sweet-Spot Undervolt";
        }

        public static string GetShortSubtitle(string preset)
        {
            string norm = Normalize(preset);
            if (norm == Quiet) return "~90% boost cap · 80% power · ultra-cool";
            if (norm == MaxFps) return "Max boost + power ceiling + GDDR7 knee";
            return "100% stock boost at min mV & W + GDDR7 knee";
        }

        public static int RoundTo15Mhz(double mhz)
        {
            int rounded = (int)Math.Round(mhz / 15.0) * 15;
            return Math.Max(300, rounded);
        }

        public static void ComputePresetTargets(
            string preset,
            GpuCapabilities caps,
            int stockSustainedMhz,
            out int? targetMaxLockedMhz,
            out double? targetPowerWatts,
            out double? targetPowerPct)
        {
            string norm = Normalize(preset);
            int refClock = stockSustainedMhz > 0
                ? stockSustainedMhz
                : (caps != null && caps.MaxCoreClockMhz.HasValue && caps.MaxCoreClockMhz.Value > 0
                    ? RoundTo15Mhz(caps.MaxCoreClockMhz.Value * 0.91)
                    : 2820);

            double defW = (caps != null && caps.PowerLimitDefaultW.HasValue && caps.PowerLimitDefaultW.Value > 0)
                ? caps.PowerLimitDefaultW.Value
                : 360.0;
            double minW = (caps != null && caps.PowerLimitMinW.HasValue && caps.PowerLimitMinW.Value > 0)
                ? caps.PowerLimitMinW.Value
                : Math.Round(defW * 0.65, 1);
            double maxW = (caps != null && caps.PowerLimitMaxW.HasValue && caps.PowerLimitMaxW.Value > 0)
                ? caps.PowerLimitMaxW.Value
                : defW;

            if (norm == Quiet)
            {
                int quietCap = Math.Max(1500, RoundTo15Mhz(refClock * 0.90));
                double quietW = Math.Max(minW, Math.Min(defW, Math.Round(defW * 0.80, 1)));
                targetMaxLockedMhz = quietCap;
                targetPowerWatts = quietW;
                targetPowerPct = defW > 0 ? Math.Round((quietW / defW) * 100.0, 1) : 80.0;
            }
            else if (norm == MaxFps)
            {
                // Max FPS leaves boost clock uncapped (or at GPU max) and raises power limit to hardware ceiling
                targetMaxLockedMhz = null;
                targetPowerWatts = Math.Round(maxW, 1);
                targetPowerPct = defW > 0 ? Math.Round((maxW / defW) * 100.0, 1) : 100.0;
            }
            else
            {
                // Sweet-Spot Undervolt: lock boost plateau at 100% stock sustained MHz, default 100% power limit
                targetMaxLockedMhz = RoundTo15Mhz(refClock);
                targetPowerWatts = Math.Round(defW, 1);
                targetPowerPct = 100.0;
            }
        }
    }

    public static class GpuTuneProfile
    {
        public const string Quick = "Quick";
        public const string Standard = "Standard";
        public const string Overnight = "Overnight";

        public static string Normalize(string value)
        {
            if (string.IsNullOrEmpty(value)) return Standard;
            string v = value.Trim();
            if (string.Equals(v, Quick, StringComparison.OrdinalIgnoreCase)) return Quick;
            if (string.Equals(v, Overnight, StringComparison.OrdinalIgnoreCase)) return Overnight;
            return Standard;
        }

        public static string GetEtaHint(string profile)
        {
            string norm = Normalize(profile);
            if (norm == Quick) return "~4 min";
            if (norm == Overnight) return "~45 min";
            return "~12 min";
        }
    }

    public sealed class GpuCapabilities
    {
        public bool Ok { get; set; }
        public int Rc { get; set; }
        public bool Detected { get; set; }
        public int DeviceIndex { get; set; }
        public string GpuVendor { get; set; }
        public string GpuName { get; set; }
        public string PciDeviceId { get; set; }
        public string PciVendorDevice { get; set; }
        public string PciBusId { get; set; }
        public uint PciBusNumber { get; set; }
        public string DriverVersion { get; set; }
        public bool NvmlAvailable { get; set; }
        public bool NvapiAvailable { get; set; }
        public bool NvapiVoltageSupported { get; set; }
        public bool CudaAvailable { get; set; }
        public bool D3D11Available { get; set; }
        public int NvmlClockOffsetV1Size { get; set; }
        public string NvmlClockOffsetV1Version { get; set; }
        public bool NvmlClockOffsetV1Supported { get; set; }
        public bool LegacyVfOffsetSupported { get; set; }
        public bool VfUndervoltSupported { get; set; }
        public string Method { get; set; }
        public int? CurrentCoreClockMhz { get; set; }
        public int? MaxCoreClockMhz { get; set; }
        public int? CurrentMemClockMhz { get; set; }
        public int? MaxMemClockMhz { get; set; }
        public int? CoreVoltageUv { get; set; }
        public double? CoreVoltageMv { get; set; }
        public int? TemperatureC { get; set; }
        public double? PowerDrawWatts { get; set; }
        public double? PowerLimitWatts { get; set; }
        public double? PowerLimitDefaultW { get; set; }
        public double? PowerLimitMinW { get; set; }
        public double? PowerLimitMaxW { get; set; }
        public int? CoreClockOffsetMhz { get; set; }
        public int? CoreOffsetMinMhz { get; set; }
        public int? CoreOffsetMaxMhz { get; set; }
        public int? MemClockOffsetMhz { get; set; }
        public int? MemOffsetMinMhz { get; set; }
        public int? MemOffsetMaxMhz { get; set; }
        public int? PerformanceState { get; set; }
        public int? GpuUtilizationPct { get; set; }
        public int? MemUtilizationPct { get; set; }
        public int? FanSpeedPct { get; set; }
        public string Error { get; set; }

        public GpuCapabilities()
        {
            Rc = -1;
            GpuVendor = "Unknown";
            GpuName = string.Empty;
            PciDeviceId = string.Empty;
            PciVendorDevice = string.Empty;
            PciBusId = string.Empty;
            DriverVersion = string.Empty;
            NvmlClockOffsetV1Size = 24;
            NvmlClockOffsetV1Version = "0x01000018";
            Method = "probe_only";
            Error = string.Empty;
        }
    }

    public sealed class GpuMetricsSnapshot
    {
        public int CoreClockMhz { get; set; }
        public int MemClockMhz { get; set; }
        public double VoltageMv { get; set; }
        public double PowerWatts { get; set; }
        public double TempC { get; set; }
        public int FanPct { get; set; }
        public int Pstate { get; set; }
        public double ComputeGflops { get; set; }
        public double RenderScoreFps { get; set; }
        public double VramBandwidthGbs { get; set; }
        public double ThroughputPerMhz { get; set; }
        public double ClockStretchPct { get; set; }

        public GpuMetricsSnapshot Clone()
        {
            GpuMetricsSnapshot c = new GpuMetricsSnapshot();
            c.CoreClockMhz = CoreClockMhz;
            c.MemClockMhz = MemClockMhz;
            c.VoltageMv = VoltageMv;
            c.PowerWatts = PowerWatts;
            c.TempC = TempC;
            c.FanPct = FanPct;
            c.Pstate = Pstate;
            c.ComputeGflops = ComputeGflops;
            c.RenderScoreFps = RenderScoreFps;
            c.VramBandwidthGbs = VramBandwidthGbs;
            c.ThroughputPerMhz = ThroughputPerMhz;
            c.ClockStretchPct = ClockStretchPct;
            return c;
        }
    }

    public sealed class GpuTuningSettings
    {
        public int CoreClockOffsetMhz { get; set; }
        public int? MaxLockedClockMhz { get; set; }
        public int? TargetVoltageMv { get; set; }
        public int MemClockOffsetMhz { get; set; }
        public double? PowerLimitWatts { get; set; }
        public double? PowerLimitPct { get; set; }

        public GpuTuningSettings Clone()
        {
            GpuTuningSettings s = new GpuTuningSettings();
            s.CoreClockOffsetMhz = CoreClockOffsetMhz;
            s.MaxLockedClockMhz = MaxLockedClockMhz;
            s.TargetVoltageMv = TargetVoltageMv;
            s.MemClockOffsetMhz = MemClockOffsetMhz;
            s.PowerLimitWatts = PowerLimitWatts;
            s.PowerLimitPct = PowerLimitPct;
            return s;
        }
    }

    public sealed class GpuDeltaSummary
    {
        public double VoltageDeltaMv { get; set; }
        public double PowerDeltaWatts { get; set; }
        public double PowerDeltaPct { get; set; }
        public double TempDeltaC { get; set; }
        public double PerfDeltaPct { get; set; }
        public int ClockDeltaMhz { get; set; }
        public double VramBandwidthDeltaPct { get; set; }

        public static GpuDeltaSummary Compute(GpuMetricsSnapshot stock, GpuMetricsSnapshot tuned)
        {
            GpuDeltaSummary d = new GpuDeltaSummary();
            if (stock == null || tuned == null) return d;

            d.VoltageDeltaMv = Math.Round(tuned.VoltageMv - stock.VoltageMv, 1);
            d.PowerDeltaWatts = Math.Round(tuned.PowerWatts - stock.PowerWatts, 1);
            d.PowerDeltaPct = stock.PowerWatts > 0.1
                ? Math.Round(((tuned.PowerWatts - stock.PowerWatts) / stock.PowerWatts) * 100.0, 1)
                : 0.0;
            d.TempDeltaC = Math.Round(tuned.TempC - stock.TempC, 1);
            d.ClockDeltaMhz = tuned.CoreClockMhz - stock.CoreClockMhz;

            double perfSum = 0.0;
            int perfWeight = 0;
            if (stock.ComputeGflops > 0.1 && tuned.ComputeGflops > 0.1)
            {
                perfSum += ((tuned.ComputeGflops - stock.ComputeGflops) / stock.ComputeGflops) * 100.0;
                perfWeight++;
            }
            if (stock.RenderScoreFps > 0.1 && tuned.RenderScoreFps > 0.1)
            {
                perfSum += ((tuned.RenderScoreFps - stock.RenderScoreFps) / stock.RenderScoreFps) * 100.0;
                perfWeight++;
            }
            if (perfWeight > 0)
            {
                d.PerfDeltaPct = Math.Round(perfSum / perfWeight, 2);
            }

            if (stock.VramBandwidthGbs > 0.1 && tuned.VramBandwidthGbs > 0.1)
            {
                d.VramBandwidthDeltaPct = Math.Round(((tuned.VramBandwidthGbs - stock.VramBandwidthGbs) / stock.VramBandwidthGbs) * 100.0, 2);
            }
            return d;
        }
    }

    public sealed class GpuDiscoveryStepRecord
    {
        public string TimestampUtc { get; set; }
        public int PhaseIndex { get; set; }
        public string PhaseName { get; set; }
        public int CoreOffsetMhz { get; set; }
        public int? MaxLockedClockMhz { get; set; }
        public int MemOffsetMhz { get; set; }
        public double? PowerLimitWatts { get; set; }
        public string Outcome { get; set; }
        public string Detail { get; set; }
        public int CoreClockMhz { get; set; }
        public double VoltageMv { get; set; }
        public double PowerWatts { get; set; }
        public double TempC { get; set; }
        public double ComputeGflops { get; set; }
        public double RenderScoreFps { get; set; }
        public double VramBandwidthGbs { get; set; }

        public GpuDiscoveryStepRecord()
        {
            TimestampUtc = DateTime.UtcNow.ToString("O", CultureInfo.InvariantCulture);
            PhaseName = string.Empty;
            Outcome = "PASS";
            Detail = string.Empty;
        }
    }

    public sealed class GpuDiscoveryState
    {
        public int SchemaVersion { get; set; }
        public string Status { get; set; }
        public bool IsSimulated { get; set; }
        public string GoalPreset { get; set; }
        public string TuneProfile { get; set; }
        public int PhaseIndex { get; set; }
        public int TotalPhases { get; set; }
        public string CurrentPhase { get; set; }
        public double PercentComplete { get; set; }
        public string StageLabel { get; set; }
        public string StartedUtc { get; set; }
        public string UpdatedUtc { get; set; }
        public string CompletedUtc { get; set; }
        public int WorkerPid { get; set; }
        public string AbortReason { get; set; }
        public int TdrRecoveryCount { get; set; }
        public int SafetyMarginCoreMhz { get; set; }
        public int SafetyMarginMemMhz { get; set; }
        public GpuCapabilities Hardware { get; set; }
        public GpuMetricsSnapshot Baseline { get; set; }
        public GpuMetricsSnapshot Tuned { get; set; }
        public GpuTuningSettings Discovered { get; set; }
        public GpuTuningSettings Recommended { get; set; }
        public GpuDeltaSummary Delta { get; set; }
        public string ActiveProfileId { get; set; }
        public string ActiveProfileName { get; set; }
        public string ActiveProfilePath { get; set; }
        public List<GpuDiscoveryStepRecord> Steps { get; set; }

        public GpuDiscoveryState()
        {
            SchemaVersion = 1;
            Status = "IDLE";
            GoalPreset = GpuGoalPreset.SweetSpot;
            TuneProfile = GpuTuneProfile.Standard;
            PhaseIndex = 0;
            TotalPhases = 5;
            CurrentPhase = "Idle";
            StageLabel = "Ready — select goal preset and click Start GPU Undervolt Finder";
            StartedUtc = string.Empty;
            UpdatedUtc = string.Empty;
            CompletedUtc = string.Empty;
            AbortReason = string.Empty;
            SafetyMarginCoreMhz = -15;
            SafetyMarginMemMhz = -250;
            Hardware = new GpuCapabilities();
            Baseline = new GpuMetricsSnapshot();
            Tuned = new GpuMetricsSnapshot();
            Discovered = new GpuTuningSettings();
            Recommended = new GpuTuningSettings();
            Delta = new GpuDeltaSummary();
            ActiveProfileId = string.Empty;
            ActiveProfileName = string.Empty;
            ActiveProfilePath = string.Empty;
            Steps = new List<GpuDiscoveryStepRecord>();
        }
    }

    public sealed class GpuProfileEntry
    {
        public int SchemaVersion { get; set; }
        public string Id { get; set; }
        public string Name { get; set; }
        public string SavedUtc { get; set; }
        public string SourcePlatform { get; set; }
        public string GoalPreset { get; set; }
        public string GpuVendor { get; set; }
        public string GpuName { get; set; }
        public string PciDeviceId { get; set; }
        public string DriverVersion { get; set; }
        public string Method { get; set; }
        public int CoreClockOffsetMhz { get; set; }
        public int? MaxLockedClockMhz { get; set; }
        public int? TargetVoltageMv { get; set; }
        public int MemClockOffsetMhz { get; set; }
        public double? PowerLimitWatts { get; set; }
        public double? PowerLimitPct { get; set; }
        public int SafetyMarginCoreMhz { get; set; }
        public int SafetyMarginMemMhz { get; set; }
        public GpuMetricsSnapshot Baseline { get; set; }
        public GpuMetricsSnapshot Tuned { get; set; }
        public string Notes { get; set; }
        public string FilePath { get; set; }

        public GpuProfileEntry()
        {
            SchemaVersion = 1;
            Id = string.Empty;
            Name = string.Empty;
            SavedUtc = string.Empty;
            SourcePlatform = "Undervolty-Windows";
            GoalPreset = GpuGoalPreset.SweetSpot;
            GpuVendor = "NVIDIA";
            GpuName = string.Empty;
            PciDeviceId = string.Empty;
            DriverVersion = string.Empty;
            Method = "nvml_clock_offset_v1_locked_cap";
            SafetyMarginCoreMhz = -15;
            SafetyMarginMemMhz = -250;
            Baseline = new GpuMetricsSnapshot();
            Tuned = new GpuMetricsSnapshot();
            Notes = string.Empty;
            FilePath = string.Empty;
        }
    }

    public sealed class GpuBootAutoApplyMeta
    {
        public bool Exists { get; set; }
        public bool Enabled { get; set; }
        public bool TaskInstalled { get; set; }
        public string Status { get; set; }
        public string ProfileId { get; set; }
        public string ProfileName { get; set; }
        public string ProfilePath { get; set; }
        public string GoalPreset { get; set; }
        public string GpuName { get; set; }
        public string PciDeviceId { get; set; }
        public int CoreClockOffsetMhz { get; set; }
        public int? MaxLockedClockMhz { get; set; }
        public int MemClockOffsetMhz { get; set; }
        public double? PowerLimitWatts { get; set; }
        public string LastAppliedUtc { get; set; }
        public string LastVerifiedStableUtc { get; set; }
        public string LastGuardStatus { get; set; }
        public string AbortReason { get; set; }

        public GpuBootAutoApplyMeta()
        {
            Status = "NOT_INSTALLED";
            ProfileId = string.Empty;
            ProfileName = string.Empty;
            ProfilePath = string.Empty;
            GoalPreset = GpuGoalPreset.SweetSpot;
            GpuName = string.Empty;
            PciDeviceId = string.Empty;
            LastAppliedUtc = string.Empty;
            LastVerifiedStableUtc = string.Empty;
            LastGuardStatus = "CLEAR";
            AbortReason = string.Empty;
        }
    }

    public sealed class GpuPreCommitGuard
    {
        public bool Exists { get; set; }
        public string Status { get; set; }
        public string Context { get; set; }
        public string CommittedUtc { get; set; }
        public string ClearedUtc { get; set; }
        public string GpuName { get; set; }
        public string PciDeviceId { get; set; }
        public int CoreClockOffsetMhz { get; set; }
        public int? MaxLockedClockMhz { get; set; }
        public int MemClockOffsetMhz { get; set; }
        public double? PowerLimitWatts { get; set; }
        public string Reason { get; set; }

        public GpuPreCommitGuard()
        {
            Status = "CLEAR";
            Context = string.Empty;
            CommittedUtc = string.Empty;
            ClearedUtc = string.Empty;
            GpuName = string.Empty;
            PciDeviceId = string.Empty;
            Reason = string.Empty;
        }
    }

    public sealed class GpuStressRunResult
    {
        public bool Passed { get; set; }
        public bool TdrDetected { get; set; }
        public bool MathMismatchDetected { get; set; }
        public bool ClockStretchDetected { get; set; }
        public bool DisplayEvent4101Detected { get; set; }
        public int DeviceRemovedHresult { get; set; }
        public string FailureReason { get; set; }
        public GpuMetricsSnapshot Metrics { get; set; }
        public int SamplesCollected { get; set; }
        public bool TensorCoresActive { get; set; }
        public bool RtCoresActive { get; set; }
        public double RtMraysPerSec { get; set; }

        public GpuStressRunResult()
        {
            FailureReason = string.Empty;
            Metrics = new GpuMetricsSnapshot();
        }
    }
}
