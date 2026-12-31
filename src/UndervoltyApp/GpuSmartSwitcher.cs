using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.Globalization;
using System.IO;
using System.Runtime.ExceptionServices;
using System.Runtime.InteropServices;
using System.Security;
using System.Security.Principal;
using System.Text;
using System.Threading;
using System.Web.Script.Serialization;
using System.Windows.Forms;

namespace Undervolty.App
{
    public static class GpuSmartTier
    {
        public const string Quiet = "Quiet";
        public const string SweetSpot = "SweetSpot";
        public const string MaxFps = "MaxFps";
        public const string Stock = "Stock";

        public static string Normalize(string raw)
        {
            if (string.IsNullOrWhiteSpace(raw)) return SweetSpot;
            string s = raw.Trim();
            if (s.Equals("Quiet", StringComparison.OrdinalIgnoreCase) ||
                s.Equals("MaxEfficiency", StringComparison.OrdinalIgnoreCase))
            {
                return Quiet;
            }
            if (s.Equals("MaxFps", StringComparison.OrdinalIgnoreCase) ||
                s.Equals("Max_Fps", StringComparison.OrdinalIgnoreCase) ||
                s.Equals("Overclock", StringComparison.OrdinalIgnoreCase))
            {
                return MaxFps;
            }
            if (s.Equals("Stock", StringComparison.OrdinalIgnoreCase))
            {
                return Stock;
            }
            return SweetSpot;
        }

        public static string GetDisplayLabel(string tier)
        {
            string n = Normalize(tier);
            if (n == Quiet) return "Quiet / Max Efficiency";
            if (n == MaxFps) return "Max FPS Overclock";
            if (n == Stock) return "Factory Stock (0 / 0)";
            return "Sweet-Spot Undervolt";
        }
    }

    public sealed class GpuAppRule
    {
        public string ExeName { get; set; }
        public string TargetTier { get; set; }

        public GpuAppRule()
        {
            ExeName = string.Empty;
            TargetTier = GpuSmartTier.SweetSpot;
        }
    }

    public sealed class GpuSmartSwitcherConfig
    {
        public int SchemaVersion { get; set; }
        public bool Enabled { get; set; }
        public bool TaskInstalled { get; set; }
        public int PollIntervalMs { get; set; }
        public string QuietProfileId { get; set; }
        public string SweetSpotProfileId { get; set; }
        public string MaxFpsProfileId { get; set; }
        public int UpshiftHoldSeconds { get; set; }
        public int DownshiftHoldSeconds { get; set; }
        public List<GpuAppRule> AppRules { get; set; }

        public GpuSmartSwitcherConfig()
        {
            SchemaVersion = 1;
            Enabled = false;
            TaskInstalled = false;
            PollIntervalMs = 2000;
            QuietProfileId = string.Empty;
            SweetSpotProfileId = string.Empty;
            MaxFpsProfileId = string.Empty;
            UpshiftHoldSeconds = 8;
            DownshiftHoldSeconds = 40;
            AppRules = new List<GpuAppRule>();
        }
    }

    public sealed class GpuSmartSwitcherStatus
    {
        public int SchemaVersion { get; set; }
        public bool DaemonAlive { get; set; }
        public int DaemonPid { get; set; }
        public string Status { get; set; }
        public string ActiveTier { get; set; }
        public string ActiveProfileId { get; set; }
        public string ActiveProfileName { get; set; }
        public string RegimeReason { get; set; }
        public string ForegroundExe { get; set; }
        public string DetectedAiExe { get; set; }
        public int GpuUtilPct { get; set; }
        public int MemUtilPct { get; set; }
        public double NormalizedGpuDemandPct { get; set; }
        public double CpuTotalPct { get; set; }
        public double CpuTop4Pct { get; set; }
        public int LiveCoreClockMhz { get; set; }
        public double LivePowerWatts { get; set; }
        public int LiveTempC { get; set; }
        public int Pstate { get; set; }
        public int SwitchCount { get; set; }
        public string LastSwitchUtc { get; set; }
        public string UpdatedUtc { get; set; }
        public List<string> RecentEvents { get; set; }

        public GpuSmartSwitcherStatus()
        {
            SchemaVersion = 1;
            Status = "DISABLED";
            ActiveTier = string.Empty;
            ActiveProfileId = string.Empty;
            ActiveProfileName = string.Empty;
            RegimeReason = "Smart Auto-Pilot is off";
            ForegroundExe = string.Empty;
            DetectedAiExe = string.Empty;
            LastSwitchUtc = string.Empty;
            UpdatedUtc = string.Empty;
            RecentEvents = new List<string>();
        }
    }

    public sealed class GpuSmartSample
    {
        public double DtSeconds { get; set; }
        public string ForegroundExe { get; set; }
        public List<string> RunningGpuExes { get; set; }
        public int GpuUtilPct { get; set; }
        public int MemUtilPct { get; set; }
        public int LiveCoreClockMhz { get; set; }
        public int MaxCeilingMhz { get; set; }
        public int QuietCapMhz { get; set; }
        public int SweetCapMhz { get; set; }
        public double PowerWatts { get; set; }
        public int TempC { get; set; }
        public int Pstate { get; set; }
        public double CpuTotalPct { get; set; }
        public double CpuTop4Pct { get; set; }

        public GpuSmartSample()
        {
            DtSeconds = 2.0;
            ForegroundExe = string.Empty;
            RunningGpuExes = new List<string>();
            MaxCeilingMhz = 3090;
            QuietCapMhz = 2535;
            SweetCapMhz = 2820;
        }
    }

    public sealed class GpuSmartDecision
    {
        public string TargetTier { get; set; }
        public string RegimeReason { get; set; }
        public string DetectedAiExe { get; set; }
        public double NormalizedGpuDemandPct { get; set; }
        public bool ChangedTier { get; set; }

        public GpuSmartDecision()
        {
            TargetTier = GpuSmartTier.Quiet;
            RegimeReason = string.Empty;
            DetectedAiExe = string.Empty;
        }
    }

    /// <summary>
    /// Out-of-band per-logical-CPU utilization sampler using ntdll!NtQuerySystemInformation(8).
    /// Measures both overall CPU utilization and Top-4 hottest thread saturation so CPU-bound
    /// games on 16-core / 32-thread CPUs (e.g. 9950X3D) are classified accurately in < 0.05 ms.
    /// </summary>
    internal sealed class CpuThreadLoadSampler
    {
        private const int SystemProcessorPerformanceInformation = 8;
        private const int EntrySizeBytes = 48;

        private bool _hasPrev;
        private long[] _prevIdle;
        private long[] _prevTotal;

        public void Sample(out double cpuTotalPct, out double cpuTop4Pct)
        {
            cpuTotalPct = 0.0;
            cpuTop4Pct = 0.0;
            int nCpu = Math.Max(1, Environment.ProcessorCount);
            int bufSize = nCpu * EntrySizeBytes;
            IntPtr buf = Marshal.AllocHGlobal(bufSize);
            try
            {
                int retLen;
                int status = NativeMethods.NtQuerySystemInformation(SystemProcessorPerformanceInformation, buf, bufSize, out retLen);
                if (status != 0 && retLen > bufSize && retLen <= 256 * EntrySizeBytes)
                {
                    Marshal.FreeHGlobal(buf);
                    bufSize = retLen;
                    buf = Marshal.AllocHGlobal(bufSize);
                    status = NativeMethods.NtQuerySystemInformation(SystemProcessorPerformanceInformation, buf, bufSize, out retLen);
                }
                if (status != 0) return;

                int actualCount = Math.Min(nCpu, retLen / EntrySizeBytes);
                if (actualCount <= 0) return;

                long[] curIdle = new long[actualCount];
                long[] curTotal = new long[actualCount];
                for (int i = 0; i < actualCount; i++)
                {
                    long idle = Marshal.ReadInt64(buf, i * EntrySizeBytes + 0);
                    long kern = Marshal.ReadInt64(buf, i * EntrySizeBytes + 8);
                    long user = Marshal.ReadInt64(buf, i * EntrySizeBytes + 16);
                    curIdle[i] = idle;
                    curTotal[i] = kern + user;
                }

                if (!_hasPrev || _prevIdle == null || _prevIdle.Length != actualCount)
                {
                    _prevIdle = curIdle;
                    _prevTotal = curTotal;
                    _hasPrev = true;
                    return;
                }

                double[] busy = new double[actualCount];
                double sumBusy = 0.0;
                for (int i = 0; i < actualCount; i++)
                {
                    long dIdle = curIdle[i] - _prevIdle[i];
                    long dTot = curTotal[i] - _prevTotal[i];
                    double pct = dTot > 0L ? (((double)(dTot - dIdle) / (double)dTot) * 100.0) : 0.0;
                    if (pct < 0.0) pct = 0.0;
                    if (pct > 100.0) pct = 100.0;
                    busy[i] = pct;
                    sumBusy += pct;
                }

                _prevIdle = curIdle;
                _prevTotal = curTotal;

                cpuTotalPct = Math.Round(sumBusy / actualCount, 1);
                Array.Sort(busy);
                Array.Reverse(busy);
                int topN = Math.Min(4, actualCount);
                double topSum = 0.0;
                for (int i = 0; i < topN; i++) topSum += busy[i];
                cpuTop4Pct = Math.Round(topSum / topN, 1);
            }
            catch
            {
            }
            finally
            {
                if (buf != IntPtr.Zero) Marshal.FreeHGlobal(buf);
            }
        }
    }

    /// <summary>
    /// Pure deterministic bottleneck classifier & asymmetric-hysteresis state machine.
    /// Prevents closed-loop profile hunting using Cap-Normalized GPU Demand and independent
    /// upshift (6-8s) vs downshift (40s mid-game / 12s desktop idle) hold windows.
    /// </summary>
    public sealed class GpuSmartClassifierEngine
    {
        private static readonly HashSet<string> ShellExes = new HashSet<string>(StringComparer.OrdinalIgnoreCase)
        {
            "explorer.exe", "dwm.exe", "shellexperiencehost.exe", "searchhost.exe",
            "searchapp.exe", "startmenuexperiencehost.exe", "applicationframehost.exe",
            "taskmgr.exe", "lockapp.exe", "textinputhost.exe", "undervolty.exe",
            "systemsettings.exe", "snippingtool.exe", "screensketch.exe"
        };

        private static readonly HashSet<string> KnownAiExes = new HashSet<string>(StringComparer.OrdinalIgnoreCase)
        {
            "ollama_llama_server.exe", "ollama.exe", "llama-server.exe", "llama-cli.exe",
            "lm studio.exe", "koboldcpp.exe", "text-generation-launcher.exe", "comfyui.exe",
            "vllm.exe", "whisper-cli.exe"
        };

        private string _currentTier;
        private double _upshiftAccumSec;
        private double _downshiftAccumSec;
        private double _idleAccumSec;
        private double _aiUpshiftAccumSec;
        private double _aiDownshiftAccumSec;

        public string CurrentTier { get { return _currentTier; } }

        public GpuSmartClassifierEngine(string initialTier)
        {
            _currentTier = GpuSmartTier.Normalize(string.IsNullOrEmpty(initialTier) ? GpuSmartTier.Quiet : initialTier);
        }

        public static bool IsDesktopShellExe(string exeLeaf)
        {
            return string.IsNullOrWhiteSpace(exeLeaf) || ShellExes.Contains(exeLeaf.Trim());
        }

        public static bool IsKnownAiExe(string exeLeaf)
        {
            return !string.IsNullOrWhiteSpace(exeLeaf) && KnownAiExes.Contains(exeLeaf.Trim());
        }

        private void ResetTimers()
        {
            _upshiftAccumSec = 0.0;
            _downshiftAccumSec = 0.0;
            _idleAccumSec = 0.0;
            _aiUpshiftAccumSec = 0.0;
            _aiDownshiftAccumSec = 0.0;
        }

        public GpuSmartDecision Evaluate(GpuSmartSample s, GpuSmartSwitcherConfig cfg)
        {
            GpuSmartDecision d = new GpuSmartDecision();
            if (s == null) s = new GpuSmartSample();
            if (cfg == null) cfg = new GpuSmartSwitcherConfig();

            double dt = Math.Max(0.2, Math.Min(15.0, s.DtSeconds));
            int upshiftHold = Math.Max(4, Math.Min(60, cfg.UpshiftHoldSeconds > 0 ? cfg.UpshiftHoldSeconds : 8));
            int quietToSweetHold = Math.Max(4, upshiftHold - 2);
            int downshiftHold = Math.Max(10, Math.Min(300, cfg.DownshiftHoldSeconds > 0 ? cfg.DownshiftHoldSeconds : 40));
            const double desktopIdleFastDownshiftSec = 12.0;

            string fg = GpuSmartSwitcherService.SanitizeExeLeaf(s.ForegroundExe);
            int maxCeil = Math.Max(2000, s.MaxCeilingMhz > 0 ? s.MaxCeilingMhz : 3090);
            int liveClk = Math.Max(210, s.LiveCoreClockMhz);
            double normDemand = Math.Round(Math.Min(100.0, Math.Max(0.0, ((double)s.GpuUtilPct * (double)liveClk) / (double)maxCeil)), 1);
            d.NormalizedGpuDemandPct = normDemand;

            // Priority 1: Explicit Per-App .exe Pin Rule (foreground checked first, then active GPU process list)
            if (cfg.AppRules != null && cfg.AppRules.Count > 0)
            {
                GpuAppRule matchedRule = FindMatchingRule(cfg.AppRules, fg, s.RunningGpuExes);
                if (matchedRule != null)
                {
                    string pinnedTier = GpuSmartTier.Normalize(matchedRule.TargetTier);
                    d.ChangedTier = !string.Equals(_currentTier, pinnedTier, StringComparison.OrdinalIgnoreCase);
                    _currentTier = pinnedTier;
                    ResetTimers();
                    d.TargetTier = _currentTier;
                    d.RegimeReason = string.Format(CultureInfo.InvariantCulture, "Pinned Rule: {0} -> {1}", matchedRule.ExeName, GpuSmartTier.GetDisplayLabel(_currentTier));
                    return d;
                }
            }

            // Priority 2: Local AI Inference / Diffusion Process (e.g. Ollama, llama-server, LM Studio, ComfyUI)
            string aiExe = FindActiveAiExe(fg, s.RunningGpuExes);
            d.DetectedAiExe = aiExe;
            if (!string.IsNullOrEmpty(aiExe) && (s.GpuUtilPct >= 12 || s.MemUtilPct >= 12))
            {
                _idleAccumSec = 0.0;
                _downshiftAccumSec = 0.0;
                _upshiftAccumSec = 0.0;

                if (_currentTier == GpuSmartTier.Quiet || _currentTier == GpuSmartTier.Stock)
                {
                    // Immediately jump to Sweet-Spot for max GDDR7 bandwidth (e.g. +4000 MHz / 906 GB/s @ 193W)
                    _currentTier = GpuSmartTier.SweetSpot;
                    _aiUpshiftAccumSec = 0.0;
                    _aiDownshiftAccumSec = 0.0;
                    d.ChangedTier = true;
                    d.TargetTier = _currentTier;
                    d.RegimeReason = string.Format(CultureInfo.InvariantCulture, "Local AI Bandwidth Mode: {0} (GDDR7 optimal)", aiExe);
                    return d;
                }

                if (_currentTier == GpuSmartTier.SweetSpot)
                {
                    if (s.GpuUtilPct >= 94)
                    {
                        _aiUpshiftAccumSec += dt;
                        if (_aiUpshiftAccumSec >= upshiftHold)
                        {
                            _currentTier = GpuSmartTier.MaxFps;
                            _aiUpshiftAccumSec = 0.0;
                            d.ChangedTier = true;
                            d.TargetTier = _currentTier;
                            d.RegimeReason = string.Format(CultureInfo.InvariantCulture, "Local AI Tensor Compute: {0} (SM {1}%)", aiExe, s.GpuUtilPct);
                            return d;
                        }
                    }
                    else
                    {
                        _aiUpshiftAccumSec = 0.0;
                    }
                    d.TargetTier = GpuSmartTier.SweetSpot;
                    d.RegimeReason = string.Format(CultureInfo.InvariantCulture, "Local AI Bandwidth Mode: {0} (GPU {1}% · Mem {2}%)", aiExe, s.GpuUtilPct, s.MemUtilPct);
                    return d;
                }

                if (_currentTier == GpuSmartTier.MaxFps)
                {
                    if (normDemand <= 74.0)
                    {
                        _aiDownshiftAccumSec += dt;
                        if (_aiDownshiftAccumSec >= 16.0)
                        {
                            _currentTier = GpuSmartTier.SweetSpot;
                            _aiDownshiftAccumSec = 0.0;
                            d.ChangedTier = true;
                            d.TargetTier = _currentTier;
                            d.RegimeReason = string.Format(CultureInfo.InvariantCulture, "Local AI Decode Shift: {0} -> Sweet-Spot", aiExe);
                            return d;
                        }
                    }
                    else
                    {
                        _aiDownshiftAccumSec = 0.0;
                    }
                    d.TargetTier = GpuSmartTier.MaxFps;
                    d.RegimeReason = string.Format(CultureInfo.InvariantCulture, "Local AI Tensor Compute: {0} (GPU {1}%)", aiExe, s.GpuUtilPct);
                    return d;
                }
            }
            else
            {
                _aiUpshiftAccumSec = 0.0;
                _aiDownshiftAccumSec = 0.0;
            }

            // Priority 3: Desktop Idle / Browser / Light Video Playback
            bool isIdle = (s.Pstate >= 4) || (s.GpuUtilPct < 18 && s.PowerWatts < 85.0);
            if (isIdle)
            {
                _upshiftAccumSec = 0.0;
                _downshiftAccumSec = 0.0;
                if (_currentTier == GpuSmartTier.Quiet)
                {
                    _idleAccumSec = 0.0;
                    d.TargetTier = GpuSmartTier.Quiet;
                    d.RegimeReason = string.Format(CultureInfo.InvariantCulture, "Desktop Idle (P{0} · {1:F0}W)", s.Pstate, s.PowerWatts);
                    return d;
                }

                _idleAccumSec += dt;
                if (_idleAccumSec >= desktopIdleFastDownshiftSec)
                {
                    _currentTier = GpuSmartTier.Quiet;
                    _idleAccumSec = 0.0;
                    d.ChangedTier = true;
                    d.TargetTier = GpuSmartTier.Quiet;
                    d.RegimeReason = string.Format(CultureInfo.InvariantCulture, "Desktop Idle -> Quiet (P{0} · {1:F0}W)", s.Pstate, s.PowerWatts);
                    return d;
                }

                d.TargetTier = _currentTier;
                d.RegimeReason = string.Format(CultureInfo.InvariantCulture, "Cooling down to Quiet ({0:F0}s / {1:F0}s idle)", _idleAccumSec, desktopIdleFastDownshiftSec);
                return d;
            }

            _idleAccumSec = 0.0;
            string appLabel = (!string.IsNullOrEmpty(fg) && !IsDesktopShellExe(fg)) ? fg : "3D Workload";

            // Priority 4: Active 3D Game / Graphics Workload (Asymmetric Cap-Normalized Hysteresis)
            if (_currentTier == GpuSmartTier.Stock)
            {
                _currentTier = GpuSmartTier.Quiet;
                d.ChangedTier = true;
            }

            if (_currentTier == GpuSmartTier.Quiet)
            {
                _downshiftAccumSec = 0.0;
                if (s.GpuUtilPct >= 92)
                {
                    _upshiftAccumSec += dt;
                    if (_upshiftAccumSec >= quietToSweetHold)
                    {
                        _currentTier = GpuSmartTier.SweetSpot;
                        _upshiftAccumSec = 0.0;
                        d.ChangedTier = true;
                        d.TargetTier = GpuSmartTier.SweetSpot;
                        d.RegimeReason = string.Format(CultureInfo.InvariantCulture, "Balanced 3D Load: {0} (GPU {1}% hit Quiet cap -> Sweet-Spot)", appLabel, s.GpuUtilPct);
                        return d;
                    }
                }
                else
                {
                    _upshiftAccumSec = 0.0;
                }

                d.TargetTier = GpuSmartTier.Quiet;
                if (s.CpuTop4Pct >= 55.0)
                {
                    d.RegimeReason = string.Format(CultureInfo.InvariantCulture, "CPU-Bound Game: {0} (CPU Top-4 {1:F0}% · GPU {2}%)", appLabel, s.CpuTop4Pct, s.GpuUtilPct);
                }
                else
                {
                    d.RegimeReason = string.Format(CultureInfo.InvariantCulture, "Frame-Capped / Light 3D: {0} (GPU {1}% · {2:F0}W)", appLabel, s.GpuUtilPct, s.PowerWatts);
                }
                return d;
            }

            if (_currentTier == GpuSmartTier.SweetSpot)
            {
                if (s.GpuUtilPct >= 94)
                {
                    _downshiftAccumSec = 0.0;
                    _upshiftAccumSec += dt;
                    if (_upshiftAccumSec >= upshiftHold)
                    {
                        _currentTier = GpuSmartTier.MaxFps;
                        _upshiftAccumSec = 0.0;
                        d.ChangedTier = true;
                        d.TargetTier = GpuSmartTier.MaxFps;
                        d.RegimeReason = string.Format(CultureInfo.InvariantCulture, "GPU-Bound 3D: {0} (GPU {1}% hit Sweet-Spot cap -> Max FPS)", appLabel, s.GpuUtilPct);
                        return d;
                    }
                }
                else if (normDemand <= 62.0)
                {
                    _upshiftAccumSec = 0.0;
                    _downshiftAccumSec += dt;
                    if (_downshiftAccumSec >= downshiftHold)
                    {
                        _currentTier = GpuSmartTier.Quiet;
                        _downshiftAccumSec = 0.0;
                        d.ChangedTier = true;
                        d.TargetTier = GpuSmartTier.Quiet;
                        d.RegimeReason = string.Format(CultureInfo.InvariantCulture, "Sustained Low GPU Demand: {0} ({1:F0}% norm -> Quiet)", appLabel, normDemand);
                        return d;
                    }
                }
                else
                {
                    _upshiftAccumSec = 0.0;
                    _downshiftAccumSec = 0.0;
                }

                d.TargetTier = GpuSmartTier.SweetSpot;
                d.RegimeReason = string.Format(CultureInfo.InvariantCulture, "Balanced 3D: {0} (GPU {1}% · Norm {2:F0}% · {3:F0}W)", appLabel, s.GpuUtilPct, normDemand, s.PowerWatts);
                return d;
            }

            // Current tier == MaxFps
            _upshiftAccumSec = 0.0;
            if (normDemand <= 74.0)
            {
                _downshiftAccumSec += dt;
                if (_downshiftAccumSec >= downshiftHold)
                {
                    _currentTier = GpuSmartTier.SweetSpot;
                    _downshiftAccumSec = 0.0;
                    d.ChangedTier = true;
                    d.TargetTier = GpuSmartTier.SweetSpot;
                    d.RegimeReason = string.Format(CultureInfo.InvariantCulture, "Reduced GPU Demand: {0} ({1:F0}% norm -> Sweet-Spot)", appLabel, normDemand);
                    return d;
                }
            }
            else
            {
                _downshiftAccumSec = 0.0;
            }

            d.TargetTier = GpuSmartTier.MaxFps;
            d.RegimeReason = string.Format(CultureInfo.InvariantCulture, "GPU-Bound Max FPS: {0} (GPU {1}% · {2} MHz · {3:F0}W)", appLabel, s.GpuUtilPct, liveClk, s.PowerWatts);
            return d;
        }

        private static GpuAppRule FindMatchingRule(List<GpuAppRule> rules, string fgExe, List<string> runningExes)
        {
            if (!string.IsNullOrEmpty(fgExe))
            {
                for (int i = 0; i < rules.Count; i++)
                {
                    if (string.Equals(rules[i].ExeName, fgExe, StringComparison.OrdinalIgnoreCase))
                    {
                        return rules[i];
                    }
                }
            }
            if (runningExes != null)
            {
                for (int r = 0; r < runningExes.Count; r++)
                {
                    string re = runningExes[r];
                    if (string.IsNullOrEmpty(re) || IsDesktopShellExe(re)) continue;
                    for (int i = 0; i < rules.Count; i++)
                    {
                        if (string.Equals(rules[i].ExeName, re, StringComparison.OrdinalIgnoreCase))
                        {
                            return rules[i];
                        }
                    }
                }
            }
            return null;
        }

        private static string FindActiveAiExe(string fgExe, List<string> runningExes)
        {
            if (IsKnownAiExe(fgExe)) return fgExe;
            if (runningExes != null)
            {
                for (int i = 0; i < runningExes.Count; i++)
                {
                    if (IsKnownAiExe(runningExes[i])) return runningExes[i];
                }
            }
            return string.Empty;
        }
    }

    /// <summary>
    /// Warm persistent NVML session for --gpu-smart-daemon: keeps nvmlInit_v2 + device handle
    /// open so 2s telemetry polling takes < 0.3 ms and live profile switches apply in < 3 ms
    /// with zero process spawns and zero UAC prompts.
    /// </summary>
    internal sealed class PersistentNvmlSmartSession : IDisposable
    {
        private readonly int _deviceIndex;
        private bool _inited;
        private IntPtr _dev;
        private GpuCapabilities _caps;
        private DateTime _lastHealthyPollUtc = DateTime.UtcNow;
        private readonly Dictionary<uint, string> _pidExeCache = new Dictionary<uint, string>();

        public GpuCapabilities Capabilities { get { return _caps; } }
        public bool IsReady { get { return _inited && _dev != IntPtr.Zero && _caps != null && _caps.Detected; } }
        public bool FaultedNativeCall { get; private set; }

        public PersistentNvmlSmartSession(int deviceIndex)
        {
            _deviceIndex = Math.Max(0, deviceIndex);
        }

        public bool Initialize(out string error)
        {
            error = string.Empty;
            FaultedNativeCall = false;
            Dispose();
            try
            {
                LiveNvidiaGpuBackend probeBackend = new LiveNvidiaGpuBackend(_deviceIndex);
                _caps = probeBackend.ProbeCapabilities();
                if (!_caps.Detected || !_caps.VfUndervoltSupported)
                {
                    error = string.IsNullOrEmpty(_caps.Error) ? "NVML V/F control unavailable." : _caps.Error;
                    return false;
                }

                int rc = NvmlNvapiNative.NvmlInit();
                if (rc != 0)
                {
                    error = "nvmlInit_v2 rc=" + rc;
                    return false;
                }
                _inited = true;

                rc = NvmlNvapiNative.GetHandleByIndex((uint)_deviceIndex, out _dev);
                if (rc != 0 || _dev == IntPtr.Zero)
                {
                    error = "nvmlDeviceGetHandleByIndex_v2 rc=" + rc;
                    Dispose();
                    return false;
                }
                _lastHealthyPollUtc = DateTime.UtcNow;
                return true;
            }
            catch (Exception ex)
            {
                error = ex.Message;
                Dispose();
                return false;
            }
        }

        [HandleProcessCorruptedStateExceptions]
        [SecurityCritical]
        public bool PollTelemetry(
            bool includeProcesses,
            out int gpuUtilPct,
            out int memUtilPct,
            out int liveCoreMhz,
            out double powerWatts,
            out int tempC,
            out int pstate,
            out List<string> runningExes)
        {
            gpuUtilPct = 0;
            memUtilPct = 0;
            liveCoreMhz = 0;
            powerWatts = 0.0;
            tempC = 0;
            pstate = 8;
            runningExes = new List<string>();
            if (!IsReady) return false;

            try
            {
                // Detect any external WDDM TDR (Event 4101) BEFORE touching the cached _dev pointer,
                // so a game or external app TDR cleanly disposes & re-initializes NVML without AV.
                string ev4101;
                if (NvmlNvapiNative.CheckDisplayEvent4101Since(_lastHealthyPollUtc.AddSeconds(-1), out ev4101))
                {
                    Dispose();
                    return false;
                }

                NvmlUtilization util;
                int rcUtil = NvmlNvapiNative.GetUtilizationRates(_dev, out util);
                if (rcUtil != 0)
                {
                    Dispose();
                    return false;
                }
                gpuUtilPct = (int)util.Gpu;
                memUtilPct = (int)util.Memory;

                uint clk;
                if (NvmlNvapiNative.GetClockInfo(_dev, NvmlNvapiNative.ClockTypeGraphics, out clk) == 0)
                {
                    liveCoreMhz = (int)clk;
                }
                uint pwrMw;
                if (NvmlNvapiNative.GetPowerUsageMw(_dev, out pwrMw) == 0)
                {
                    powerWatts = Math.Round(pwrMw / 1000.0, 1);
                }
                uint tmp;
                if (NvmlNvapiNative.GetTemperature(_dev, NvmlNvapiNative.TempSensorGpu, out tmp) == 0)
                {
                    tempC = (int)tmp;
                }
                uint ps;
                int rcPs = NvmlNvapiNative.GetPerformanceState(_dev, out ps);
                if (rcPs != 0)
                {
                    Dispose();
                    return false;
                }
                pstate = (int)ps;

                if (includeProcesses)
                {
                    HashSet<string> seenNames = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
                    HashSet<uint> livePids = new HashSet<uint>();
                    NvmlProcessInfoV2[] procs = new NvmlProcessInfoV2[64];

                    uint gCnt = (uint)procs.Length;
                    if (NvmlNvapiNative.GetGraphicsRunningProcessesV2(_dev, ref gCnt, procs) == 0)
                    {
                        CollectProcessNames(procs, (int)Math.Min(gCnt, (uint)procs.Length), livePids, seenNames, runningExes);
                    }
                    uint cCnt = (uint)procs.Length;
                    if (NvmlNvapiNative.GetComputeRunningProcessesV2(_dev, ref cCnt, procs) == 0)
                    {
                        CollectProcessNames(procs, (int)Math.Min(cCnt, (uint)procs.Length), livePids, seenNames, runningExes);
                    }

                    // Prune exited PIDs from cache
                    if (_pidExeCache.Count > 128)
                    {
                        List<uint> stale = new List<uint>();
                        foreach (KeyValuePair<uint, string> kv in _pidExeCache)
                        {
                            if (!livePids.Contains(kv.Key)) stale.Add(kv.Key);
                        }
                        for (int i = 0; i < stale.Count; i++) _pidExeCache.Remove(stale[i]);
                    }
                }
                _lastHealthyPollUtc = DateTime.UtcNow;
                return true;
            }
            catch (Exception ex)
            {
                if (ex is AccessViolationException || ex is SEHException)
                {
                    _dev = IntPtr.Zero;
                    _inited = false;
                    FaultedNativeCall = true;
                    return false;
                }
                Dispose();
                return false;
            }
        }

        private void CollectProcessNames(
            NvmlProcessInfoV2[] arr,
            int count,
            HashSet<uint> livePids,
            HashSet<string> seenNames,
            List<string> outList)
        {
            for (int i = 0; i < count; i++)
            {
                uint pid = arr[i].Pid;
                if (pid == 0u) continue;
                livePids.Add(pid);
                string leaf;
                if (!_pidExeCache.TryGetValue(pid, out leaf))
                {
                    if (!NativeMethods.TryGetProcessExeLeafName((int)pid, out leaf))
                    {
                        leaf = string.Empty;
                    }
                    _pidExeCache[pid] = leaf;
                }
                if (!string.IsNullOrEmpty(leaf) && seenNames.Add(leaf))
                {
                    outList.Add(leaf);
                }
            }
        }

        [HandleProcessCorruptedStateExceptions]
        [SecurityCritical]
        public bool ApplySettingsFast(GpuTuningSettings settings, out string error)
        {
            error = string.Empty;
            if (!IsReady || settings == null)
            {
                error = "NVML session not ready.";
                return false;
            }

            int coreMin = _caps.CoreOffsetMinMhz.HasValue ? _caps.CoreOffsetMinMhz.Value : -1000;
            int coreMax = _caps.CoreOffsetMaxMhz.HasValue ? _caps.CoreOffsetMaxMhz.Value : 1000;
            int memMin = _caps.MemOffsetMinMhz.HasValue ? _caps.MemOffsetMinMhz.Value : -2000;
            int memMax = _caps.MemOffsetMaxMhz.HasValue ? _caps.MemOffsetMaxMhz.Value : 6000;
            int coreOff = Math.Max(coreMin, Math.Min(coreMax, settings.CoreClockOffsetMhz));
            int memOff = Math.Max(memMin, Math.Min(memMax, settings.MemClockOffsetMhz));
            bool hasCap = settings.MaxLockedClockMhz.HasValue && settings.MaxLockedClockMhz.Value > 0;

            try
            {
                // Safety order: when capping, lock ceiling FIRST before shifting V/F up;
                // when uncapping, apply lower V/F offset FIRST before releasing boost ceiling!
                if (hasCap)
                {
                    uint capMhz = (uint)Math.Max(300, settings.MaxLockedClockMhz.Value);
                    int rcCap = NvmlNvapiNative.SetGpuLockedClocks(_dev, NvmlNvapiNative.MinIdleLockedClockMhz, capMhz);
                    if (rcCap != 0)
                    {
                        error = "nvmlDeviceSetGpuLockedClocks rc=" + rcCap;
                        return false;
                    }
                }

                if (_caps.NvmlClockOffsetV1Supported)
                {
                    int rcCore = NvmlNvapiNative.SetClockOffsets(_dev, NvmlNvapiNative.ClockTypeGraphics, NvmlNvapiNative.Pstate0, coreOff);
                    if (rcCore != 0) { error = "SetClockOffsets(Core) rc=" + rcCore; return false; }
                    int rcMem = NvmlNvapiNative.SetClockOffsets(_dev, NvmlNvapiNative.ClockTypeMem, NvmlNvapiNative.Pstate0, memOff);
                    if (rcMem != 0 && rcMem != 3) { error = "SetClockOffsets(Mem) rc=" + rcMem; return false; }
                }
                else
                {
                    int rcCore = NvmlNvapiNative.SetLegacyGpcVfOffset(_dev, coreOff);
                    if (rcCore != 0) { error = "SetLegacyGpcVfOffset rc=" + rcCore; return false; }
                    int rcMem = NvmlNvapiNative.SetLegacyMemVfOffset(_dev, memOff);
                    if (rcMem != 0 && rcMem != 3) { error = "SetLegacyMemVfOffset rc=" + rcMem; return false; }
                }

                if (!hasCap)
                {
                    int rcRel = NvmlNvapiNative.ResetGpuLockedClocks(_dev);
                    if (rcRel != 0 && rcRel != 3) { error = "ResetGpuLockedClocks rc=" + rcRel; return false; }
                }

                double targetPwr = (settings.PowerLimitWatts.HasValue && settings.PowerLimitWatts.Value > 0)
                    ? settings.PowerLimitWatts.Value
                    : (_caps.PowerLimitDefaultW.HasValue ? _caps.PowerLimitDefaultW.Value : 0.0);
                if (targetPwr > 0.0)
                {
                    if (_caps.PowerLimitMinW.HasValue) targetPwr = Math.Max(_caps.PowerLimitMinW.Value, targetPwr);
                    if (_caps.PowerLimitMaxW.HasValue) targetPwr = Math.Min(_caps.PowerLimitMaxW.Value, targetPwr);
                    uint mw = (uint)Math.Round(targetPwr * 1000.0);
                    int rcPwr = NvmlNvapiNative.SetPowerManagementLimitMw(_dev, mw);
                    if (rcPwr != 0 && rcPwr != 3) { error = "SetPowerManagementLimit rc=" + rcPwr; return false; }
                }
                return true;
            }
            catch (Exception ex)
            {
                if (ex is AccessViolationException || ex is SEHException)
                {
                    _dev = IntPtr.Zero;
                    _inited = false;
                    FaultedNativeCall = true;
                }
                error = ex.Message;
                return false;
            }
        }

        [HandleProcessCorruptedStateExceptions]
        [SecurityCritical]
        public void ResetStockFast()
        {
            if (!IsReady) return;
            try
            {
                if (_caps.NvmlClockOffsetV1Supported)
                {
                    NvmlNvapiNative.SetClockOffsets(_dev, NvmlNvapiNative.ClockTypeGraphics, NvmlNvapiNative.Pstate0, 0);
                    NvmlNvapiNative.SetClockOffsets(_dev, NvmlNvapiNative.ClockTypeMem, NvmlNvapiNative.Pstate0, 0);
                }
                else
                {
                    NvmlNvapiNative.SetLegacyGpcVfOffset(_dev, 0);
                    NvmlNvapiNative.SetLegacyMemVfOffset(_dev, 0);
                }
                NvmlNvapiNative.ResetGpuLockedClocks(_dev);
                if (_caps.PowerLimitDefaultW.HasValue && _caps.PowerLimitDefaultW.Value > 0)
                {
                    NvmlNvapiNative.SetPowerManagementLimitMw(_dev, (uint)Math.Round(_caps.PowerLimitDefaultW.Value * 1000.0));
                }
            }
            catch (Exception ex)
            {
                if (ex is AccessViolationException || ex is SEHException)
                {
                    _dev = IntPtr.Zero;
                    _inited = false;
                    FaultedNativeCall = true;
                }
            }
        }

        [HandleProcessCorruptedStateExceptions]
        [SecurityCritical]
        public void Dispose()
        {
            _dev = IntPtr.Zero;
            if (_inited)
            {
                _inited = false;
                try { NvmlNvapiNative.NvmlShutdown(); } catch { }
            }
        }
    }

    public static class GpuSmartSwitcherService
    {
        public const string SmartTaskName = "Undervolty-GpuSmartSwitcher";
        private const string DaemonMutexName = "Local\\UndervoltyGpuSmartDaemon";

        public static string GetConfigPath(string stateDir)
        {
            return Path.Combine(stateDir ?? string.Empty, "gpu_smart_switcher_config.json");
        }

        public static string GetStatusPath(string stateDir)
        {
            return Path.Combine(stateDir ?? string.Empty, "gpu_smart_switcher_status.json");
        }

        /// <summary>
        /// Strictly validates and normalizes an executable rule name to a clean leaf filename
        /// (e.g. "cs2.exe"), rejecting any path separators, drive letters, or traversal tokens.
        /// </summary>
        public static string SanitizeExeLeaf(string raw)
        {
            if (string.IsNullOrWhiteSpace(raw)) return string.Empty;
            string s = raw.Trim();
            if (s.IndexOf('\\') >= 0 || s.IndexOf('/') >= 0 || s.IndexOf(':') >= 0 || s.IndexOf("..", StringComparison.Ordinal) >= 0)
            {
                return string.Empty;
            }
            if (s.Length > 96) s = s.Substring(0, 96);
            for (int i = 0; i < s.Length; i++)
            {
                char c = s[i];
                bool ok = (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') ||
                    (c >= '0' && c <= '9') || c == '.' || c == '_' || c == '-' || c == ' ' || c == '(' || c == ')';
                if (!ok) return string.Empty;
            }
            if (!s.EndsWith(".exe", StringComparison.OrdinalIgnoreCase))
            {
                return string.Empty;
            }
            return s;
        }

        private static IDictionary<string, object> ReadJsonShared(string path)
        {
            try
            {
                if (string.IsNullOrEmpty(path) || !File.Exists(path)) return null;
                string raw;
                using (FileStream fs = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete))
                using (StreamReader sr = new StreamReader(fs, Encoding.UTF8))
                {
                    raw = sr.ReadToEnd();
                }
                if (string.IsNullOrWhiteSpace(raw)) return null;
                JavaScriptSerializer ser = new JavaScriptSerializer();
                ser.MaxJsonLength = 4 * 1024 * 1024;
                return ser.DeserializeObject(raw) as IDictionary<string, object>;
            }
            catch
            {
                return null;
            }
        }

        private static void WriteJsonWriteThrough(string path, object payload)
        {
            string dir = Path.GetDirectoryName(path);
            if (!string.IsNullOrEmpty(dir) && !Directory.Exists(dir))
            {
                Directory.CreateDirectory(dir);
            }
            JavaScriptSerializer ser = new JavaScriptSerializer();
            ser.MaxJsonLength = 4 * 1024 * 1024;
            string json = ser.Serialize(payload);
            string tmp = path + ".tmp." + Process.GetCurrentProcess().Id.ToString(CultureInfo.InvariantCulture) + "." + Guid.NewGuid().ToString("N").Substring(0, 6);
            try
            {
                byte[] bytes = new UTF8Encoding(false).GetBytes(json);
                using (FileStream fs = new FileStream(tmp, FileMode.Create, FileAccess.Write, FileShare.None, 4096, FileOptions.WriteThrough))
                {
                    fs.Write(bytes, 0, bytes.Length);
                    fs.Flush(true);
                }
                NativeMethods.MoveReplaceWriteThrough(tmp, path);
            }
            finally
            {
                try { if (File.Exists(tmp)) File.Delete(tmp); } catch { }
            }
        }

        public static GpuSmartSwitcherConfig LoadConfig(string stateDir)
        {
            GpuSmartSwitcherConfig cfg = new GpuSmartSwitcherConfig();
            if (string.IsNullOrEmpty(stateDir)) return cfg;
            IDictionary<string, object> d = ReadJsonShared(GetConfigPath(stateDir));
            if (d == null) return cfg;

            cfg.SchemaVersion = GpuStressWorkerCodec.GetInt(d, "schemaVersion", 1);
            cfg.Enabled = GpuStressWorkerCodec.GetBool(d, "enabled", false);
            cfg.TaskInstalled = GpuStressWorkerCodec.GetBool(d, "taskInstalled", false);
            cfg.PollIntervalMs = Math.Max(1000, Math.Min(10000, GpuStressWorkerCodec.GetInt(d, "pollIntervalMs", 2000)));
            cfg.QuietProfileId = GpuStressWorkerCodec.GetStr(d, "quietProfileId", string.Empty);
            cfg.SweetSpotProfileId = GpuStressWorkerCodec.GetStr(d, "sweetSpotProfileId", string.Empty);
            cfg.MaxFpsProfileId = GpuStressWorkerCodec.GetStr(d, "maxFpsProfileId", string.Empty);
            cfg.UpshiftHoldSeconds = Math.Max(4, Math.Min(60, GpuStressWorkerCodec.GetInt(d, "upshiftHoldSeconds", 8)));
            cfg.DownshiftHoldSeconds = Math.Max(10, Math.Min(300, GpuStressWorkerCodec.GetInt(d, "downshiftHoldSeconds", 40)));

            object rawRules;
            if (d.TryGetValue("appRules", out rawRules) && rawRules is object[])
            {
                object[] arr = (object[])rawRules;
                HashSet<string> seen = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
                for (int i = 0; i < arr.Length && cfg.AppRules.Count < 48; i++)
                {
                    IDictionary<string, object> rd = arr[i] as IDictionary<string, object>;
                    if (rd == null) continue;
                    string exe = SanitizeExeLeaf(GpuStressWorkerCodec.GetStr(rd, "exeName", string.Empty));
                    if (string.IsNullOrEmpty(exe) || !seen.Add(exe)) continue;
                    cfg.AppRules.Add(new GpuAppRule
                    {
                        ExeName = exe,
                        TargetTier = GpuSmartTier.Normalize(GpuStressWorkerCodec.GetStr(rd, "targetTier", GpuSmartTier.SweetSpot))
                    });
                }
            }
            return cfg;
        }

        public static void SaveConfig(string stateDir, GpuSmartSwitcherConfig cfg)
        {
            if (string.IsNullOrEmpty(stateDir) || cfg == null) return;
            List<Dictionary<string, object>> rules = new List<Dictionary<string, object>>();
            if (cfg.AppRules != null)
            {
                HashSet<string> seen = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
                for (int i = 0; i < cfg.AppRules.Count && rules.Count < 48; i++)
                {
                    string exe = SanitizeExeLeaf(cfg.AppRules[i].ExeName);
                    if (string.IsNullOrEmpty(exe) || !seen.Add(exe)) continue;
                    Dictionary<string, object> rd = new Dictionary<string, object>();
                    rd["exeName"] = exe;
                    rd["targetTier"] = GpuSmartTier.Normalize(cfg.AppRules[i].TargetTier);
                    rules.Add(rd);
                }
            }
            Dictionary<string, object> doc = new Dictionary<string, object>();
            doc["schemaVersion"] = 1;
            doc["enabled"] = cfg.Enabled;
            doc["taskInstalled"] = cfg.TaskInstalled;
            doc["pollIntervalMs"] = Math.Max(1000, Math.Min(10000, cfg.PollIntervalMs));
            doc["quietProfileId"] = cfg.QuietProfileId ?? string.Empty;
            doc["sweetSpotProfileId"] = cfg.SweetSpotProfileId ?? string.Empty;
            doc["maxFpsProfileId"] = cfg.MaxFpsProfileId ?? string.Empty;
            doc["upshiftHoldSeconds"] = Math.Max(4, Math.Min(60, cfg.UpshiftHoldSeconds));
            doc["downshiftHoldSeconds"] = Math.Max(10, Math.Min(300, cfg.DownshiftHoldSeconds));
            doc["appRules"] = rules;
            WriteJsonWriteThrough(GetConfigPath(stateDir), doc);
        }

        public static GpuSmartSwitcherStatus LoadStatus(string stateDir)
        {
            GpuSmartSwitcherStatus st = new GpuSmartSwitcherStatus();
            if (string.IsNullOrEmpty(stateDir)) return st;
            IDictionary<string, object> d = ReadJsonShared(GetStatusPath(stateDir));
            if (d == null) return st;

            st.SchemaVersion = GpuStressWorkerCodec.GetInt(d, "schemaVersion", 1);
            st.DaemonPid = GpuStressWorkerCodec.GetInt(d, "daemonPid", 0);
            st.Status = GpuStressWorkerCodec.GetStr(d, "status", "DISABLED");
            st.ActiveTier = GpuStressWorkerCodec.GetStr(d, "activeTier", string.Empty);
            st.ActiveProfileId = GpuStressWorkerCodec.GetStr(d, "activeProfileId", string.Empty);
            st.ActiveProfileName = GpuStressWorkerCodec.GetStr(d, "activeProfileName", string.Empty);
            st.RegimeReason = GpuStressWorkerCodec.GetStr(d, "regimeReason", string.Empty);
            st.ForegroundExe = SanitizeExeLeaf(GpuStressWorkerCodec.GetStr(d, "foregroundExe", string.Empty));
            st.DetectedAiExe = SanitizeExeLeaf(GpuStressWorkerCodec.GetStr(d, "detectedAiExe", string.Empty));
            st.GpuUtilPct = GpuStressWorkerCodec.GetInt(d, "gpuUtilPct", 0);
            st.MemUtilPct = GpuStressWorkerCodec.GetInt(d, "memUtilPct", 0);
            st.NormalizedGpuDemandPct = GpuStressWorkerCodec.GetDouble(d, "normalizedGpuDemandPct", 0.0);
            st.CpuTotalPct = GpuStressWorkerCodec.GetDouble(d, "cpuTotalPct", 0.0);
            st.CpuTop4Pct = GpuStressWorkerCodec.GetDouble(d, "cpuTop4Pct", 0.0);
            st.LiveCoreClockMhz = GpuStressWorkerCodec.GetInt(d, "liveCoreClockMhz", 0);
            st.LivePowerWatts = GpuStressWorkerCodec.GetDouble(d, "livePowerWatts", 0.0);
            st.LiveTempC = GpuStressWorkerCodec.GetInt(d, "liveTempC", 0);
            st.Pstate = GpuStressWorkerCodec.GetInt(d, "pstate", 8);
            st.SwitchCount = GpuStressWorkerCodec.GetInt(d, "switchCount", 0);
            st.LastSwitchUtc = GpuStressWorkerCodec.GetStr(d, "lastSwitchUtc", string.Empty);
            st.UpdatedUtc = GpuStressWorkerCodec.GetStr(d, "updatedUtc", string.Empty);

            object rawEv;
            if (d.TryGetValue("recentEvents", out rawEv) && rawEv is object[])
            {
                object[] arr = (object[])rawEv;
                for (int i = 0; i < arr.Length && st.RecentEvents.Count < 8; i++)
                {
                    string s = Convert.ToString(arr[i], CultureInfo.InvariantCulture);
                    if (!string.IsNullOrWhiteSpace(s)) st.RecentEvents.Add(s);
                }
            }

            st.DaemonAlive = st.DaemonPid > 0 && NativeMethods.IsUndervoltyProcessAlive(st.DaemonPid);
            if (!st.DaemonAlive &&
                (string.Equals(st.Status, "ACTIVE", StringComparison.OrdinalIgnoreCase) ||
                 string.Equals(st.Status, "PAUSED_DISCOVERY", StringComparison.OrdinalIgnoreCase)))
            {
                GpuSmartSwitcherConfig cfg = LoadConfig(stateDir);
                st.Status = cfg.Enabled ? "STANDBY" : "DISABLED";
            }
            return st;
        }

        public static void SaveStatus(string stateDir, GpuSmartSwitcherStatus st)
        {
            if (string.IsNullOrEmpty(stateDir) || st == null) return;
            st.UpdatedUtc = DateTime.UtcNow.ToString("O", CultureInfo.InvariantCulture);
            Dictionary<string, object> doc = new Dictionary<string, object>();
            doc["schemaVersion"] = 1;
            doc["daemonPid"] = st.DaemonPid;
            doc["status"] = st.Status ?? "DISABLED";
            doc["activeTier"] = st.ActiveTier ?? string.Empty;
            doc["activeProfileId"] = st.ActiveProfileId ?? string.Empty;
            doc["activeProfileName"] = st.ActiveProfileName ?? string.Empty;
            doc["regimeReason"] = st.RegimeReason ?? string.Empty;
            doc["foregroundExe"] = SanitizeExeLeaf(st.ForegroundExe);
            doc["detectedAiExe"] = SanitizeExeLeaf(st.DetectedAiExe);
            doc["gpuUtilPct"] = st.GpuUtilPct;
            doc["memUtilPct"] = st.MemUtilPct;
            doc["normalizedGpuDemandPct"] = st.NormalizedGpuDemandPct;
            doc["cpuTotalPct"] = st.CpuTotalPct;
            doc["cpuTop4Pct"] = st.CpuTop4Pct;
            doc["liveCoreClockMhz"] = st.LiveCoreClockMhz;
            doc["livePowerWatts"] = st.LivePowerWatts;
            doc["liveTempC"] = st.LiveTempC;
            doc["pstate"] = st.Pstate;
            doc["switchCount"] = st.SwitchCount;
            doc["lastSwitchUtc"] = st.LastSwitchUtc ?? string.Empty;
            doc["updatedUtc"] = st.UpdatedUtc;
            doc["recentEvents"] = st.RecentEvents ?? new List<string>();
            WriteJsonWriteThrough(GetStatusPath(stateDir), doc);
        }

        public static Dictionary<string, GpuProfileEntry> ResolveTierProfiles(
            List<GpuProfileEntry> allProfiles,
            GpuSmartSwitcherConfig cfg,
            string livePciDeviceId)
        {
            Dictionary<string, GpuProfileEntry> map = new Dictionary<string, GpuProfileEntry>(StringComparer.OrdinalIgnoreCase);
            if (allProfiles == null || allProfiles.Count == 0) return map;

            string normLivePci = NvmlNvapiNative.NormalizePciIdString(livePciDeviceId);
            List<GpuProfileEntry> matching = new List<GpuProfileEntry>();
            for (int i = 0; i < allProfiles.Count; i++)
            {
                GpuProfileEntry p = allProfiles[i];
                if (p == null) continue;
                if (!string.IsNullOrEmpty(normLivePci) && !string.IsNullOrEmpty(p.PciDeviceId))
                {
                    string pPci = NvmlNvapiNative.NormalizePciIdString(p.PciDeviceId);
                    if (!string.IsNullOrEmpty(pPci) && !string.Equals(pPci, normLivePci, StringComparison.OrdinalIgnoreCase))
                    {
                        continue;
                    }
                }
                matching.Add(p);
            }
            if (matching.Count == 0) return map;

            GpuProfileEntry quietP = FindProfileById(matching, cfg != null ? cfg.QuietProfileId : string.Empty)
                ?? FindNewestByGoal(matching, GpuGoalPreset.Quiet);
            GpuProfileEntry sweetP = FindProfileById(matching, cfg != null ? cfg.SweetSpotProfileId : string.Empty)
                ?? FindNewestByGoal(matching, GpuGoalPreset.SweetSpot);
            GpuProfileEntry maxP = FindProfileById(matching, cfg != null ? cfg.MaxFpsProfileId : string.Empty)
                ?? FindNewestByGoal(matching, GpuGoalPreset.MaxFps);

            // Graceful fallback when fewer than 3 tiers have been discovered
            if (sweetP == null) sweetP = quietP ?? maxP ?? matching[0];
            if (quietP == null) quietP = sweetP;
            if (maxP == null) maxP = sweetP;

            if (quietP != null) map[GpuSmartTier.Quiet] = quietP;
            if (sweetP != null) map[GpuSmartTier.SweetSpot] = sweetP;
            if (maxP != null) map[GpuSmartTier.MaxFps] = maxP;
            return map;
        }

        private static GpuProfileEntry FindProfileById(List<GpuProfileEntry> list, string id)
        {
            if (string.IsNullOrWhiteSpace(id)) return null;
            for (int i = 0; i < list.Count; i++)
            {
                if (string.Equals(list[i].Id, id.Trim(), StringComparison.OrdinalIgnoreCase))
                {
                    return list[i];
                }
            }
            return null;
        }

        private static GpuProfileEntry FindNewestByGoal(List<GpuProfileEntry> list, string goalPreset)
        {
            for (int i = 0; i < list.Count; i++)
            {
                if (string.Equals(GpuGoalPreset.Normalize(list[i].GoalPreset), goalPreset, StringComparison.OrdinalIgnoreCase))
                {
                    return list[i];
                }
            }
            return null;
        }

        private static bool RunEncodedPowerShell(string script, int timeoutMs, out string error)
        {
            error = string.Empty;
            try
            {
                string encoded = Convert.ToBase64String(Encoding.Unicode.GetBytes(script));
                string pwsh = StateService.ResolvePwshExecutable();
                ProcessStartInfo psi = new ProcessStartInfo();
                psi.FileName = pwsh;
                psi.Arguments = "-NoProfile -ExecutionPolicy Bypass -EncodedCommand " + encoded;
                psi.UseShellExecute = false;
                psi.CreateNoWindow = true;
                psi.RedirectStandardError = true;
                psi.RedirectStandardOutput = true;

                StringBuilder errSb = new StringBuilder();
                using (Process p = new Process())
                {
                    p.StartInfo = psi;
                    p.OutputDataReceived += delegate(object s, DataReceivedEventArgs ev) { };
                    p.ErrorDataReceived += delegate(object s, DataReceivedEventArgs ev)
                    {
                        if (!string.IsNullOrEmpty(ev.Data))
                        {
                            lock (errSb)
                            {
                                if (errSb.Length > 0) errSb.Append(' ');
                                errSb.Append(ev.Data);
                            }
                        }
                    };
                    p.Start();
                    p.BeginOutputReadLine();
                    p.BeginErrorReadLine();
                    if (!p.WaitForExit(Math.Max(3000, timeoutMs)))
                    {
                        try { p.Kill(); } catch { }
                        error = "Scheduled task command timed out.";
                        return false;
                    }
                    p.WaitForExit();
                    if (p.ExitCode != 0)
                    {
                        lock (errSb) { error = errSb.ToString().Trim(); }
                        if (string.IsNullOrEmpty(error)) error = "Task scheduler exited with code " + p.ExitCode;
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
        }

        public static bool EnableSmartSwitcher(
            string repoRoot,
            string stateDir,
            string profilesDir,
            bool skipSchedulerForTest,
            out string error)
        {
            error = string.Empty;
            if (string.IsNullOrEmpty(stateDir))
            {
                error = "Missing state directory.";
                return false;
            }

            GpuSmartSwitcherConfig cfg = LoadConfig(stateDir);
            cfg.Enabled = true;

            if (!skipSchedulerForTest)
            {
                string exePath = StateService.ResolveExePath(repoRoot);
                if (string.IsNullOrEmpty(exePath) || !File.Exists(exePath))
                {
                    try { exePath = Process.GetCurrentProcess().MainModule.FileName; } catch { }
                }
                if (string.IsNullOrEmpty(exePath) || !File.Exists(exePath))
                {
                    error = "Undervolty.exe not found for Smart Switcher task registration.";
                    return false;
                }

                string cleanState = stateDir.TrimEnd('\\', '/');
                string cleanProfs = (profilesDir ?? string.Empty).TrimEnd('\\', '/');
                string daemonArgs = string.Format(
                    CultureInfo.InvariantCulture,
                    "--gpu-smart-daemon --state-dir \"{0}\" --profiles-dir \"{1}\"",
                    cleanState,
                    cleanProfs);

                string currentUser = string.Empty;
                try { currentUser = WindowsIdentity.GetCurrent().Name; } catch { }
                if (string.IsNullOrEmpty(currentUser))
                {
                    currentUser = Environment.UserDomainName + "\\" + Environment.UserName;
                }

                string escExe = exePath.Replace("'", "''");
                string escArgs = daemonArgs.Replace("'", "''");
                string escUser = currentUser.Replace("'", "''");
                string psCmd =
                    "$ErrorActionPreference = 'Stop'; " +
                    "$act = New-ScheduledTaskAction -Execute '" + escExe + "' -Argument '" + escArgs + "'; " +
                    "$trig = New-ScheduledTaskTrigger -AtLogOn -User '" + escUser + "'; " +
                    "$trig.Delay = 'PT15S'; " +
                    "$princ = New-ScheduledTaskPrincipal -UserId '" + escUser + "' -LogonType Interactive -RunLevel Highest; " +
                    "$set = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit (New-TimeSpan -Seconds 0) -MultipleInstances IgnoreNew -RestartCount 3 -RestartInterval (New-TimeSpan -Minutes 1); " +
                    "Register-ScheduledTask -TaskName '" + SmartTaskName + "' -Action $act -Trigger $trig -Principal $princ -Settings $set -Force | Out-Null";

                if (!RunEncodedPowerShell(psCmd, 15000, out error))
                {
                    return false;
                }

                cfg.TaskInstalled = true;
                SaveConfig(stateDir, cfg);

                // Launch daemon immediately in current elevated interactive session (single-instance mutex prevents duplicates)
                try
                {
                    ProcessStartInfo psi = new ProcessStartInfo();
                    psi.FileName = exePath;
                    psi.Arguments = daemonArgs;
                    psi.WorkingDirectory = Path.GetDirectoryName(exePath);
                    psi.UseShellExecute = false;
                    psi.CreateNoWindow = true;
                    Process.Start(psi);
                }
                catch
                {
                    string startErr;
                    RunEncodedPowerShell("Start-ScheduledTask -TaskName '" + SmartTaskName + "'", 8000, out startErr);
                }
            }
            else
            {
                cfg.TaskInstalled = true;
                SaveConfig(stateDir, cfg);
            }

            return true;
        }

        public static bool DisableSmartSwitcher(string stateDir, bool skipSchedulerForTest, out string error)
        {
            error = string.Empty;
            if (string.IsNullOrEmpty(stateDir))
            {
                error = "Missing state directory.";
                return false;
            }

            GpuSmartSwitcherConfig cfg = LoadConfig(stateDir);
            cfg.Enabled = false;
            cfg.TaskInstalled = false;
            SaveConfig(stateDir, cfg);

            GpuSmartSwitcherStatus st = LoadStatus(stateDir);
            st.Status = "DISABLED";
            st.DaemonAlive = false;
            st.RegimeReason = "Smart Auto-Pilot is off";
            SaveStatus(stateDir, st);

            if (!skipSchedulerForTest)
            {
                string psCmd =
                    "$ErrorActionPreference = 'Stop'; " +
                    "$t = Get-ScheduledTask -TaskName '" + SmartTaskName + "' -ErrorAction SilentlyContinue; " +
                    "if ($null -ne $t) { Unregister-ScheduledTask -TaskName '" + SmartTaskName + "' -Confirm:$false }";
                RunEncodedPowerShell(psCmd, 15000, out error);
            }
            return true;
        }

        public static void PauseIfEnabledForManualOverride(string stateDir)
        {
            try
            {
                if (string.IsNullOrEmpty(stateDir)) return;
                GpuSmartSwitcherConfig cfg = LoadConfig(stateDir);
                if (!cfg.Enabled) return;
                cfg.Enabled = false;
                SaveConfig(stateDir, cfg);
                GpuSmartSwitcherStatus st = LoadStatus(stateDir);
                st.Status = "DISABLED";
                st.RegimeReason = "Paused after manual GPU profile apply/reset";
                SaveStatus(stateDir, st);
            }
            catch
            {
            }
        }

        public static int RunDaemonLoop(string stateDir, string profilesDir, int deviceIndex)
        {
            bool needRespawn = false;
            bool createdNew;
            using (Mutex singleInst = new Mutex(true, DaemonMutexName, out createdNew))
            {
                if (!createdNew)
                {
                    return 0; // Another daemon instance is already running
                }

                int myPid = Process.GetCurrentProcess().Id;
                GpuSmartSwitcherConfig cfg = LoadConfig(stateDir);
                if (!cfg.Enabled)
                {
                    return 0;
                }

                using (PersistentNvmlSmartSession nvml = new PersistentNvmlSmartSession(deviceIndex))
                {
                    CpuThreadLoadSampler cpuSampler = new CpuThreadLoadSampler();
                    GpuSmartClassifierEngine engine = new GpuSmartClassifierEngine(GpuSmartTier.Quiet);
                    GpuSmartSwitcherStatus status = LoadStatus(stateDir);
                    status.DaemonPid = myPid;
                    status.Status = "ACTIVE";
                    if (status.RecentEvents == null) status.RecentEvents = new List<string>();

                    string appliedProfileId = string.Empty;
                    string appliedTier = string.Empty;
                    bool wasPausedForDiscovery = false;
                    bool everInitialized = false;
                    int initFailCount = 0;
                    DateTime lastCfgMtime = DateTime.MinValue;
                    DateTime lastProfScanUtc = DateTime.MinValue;
                    DateTime lastStatusWriteUtc = DateTime.MinValue;
                    List<GpuProfileEntry> cachedProfiles = new List<GpuProfileEntry>();
                    Dictionary<string, GpuProfileEntry> tierMap = new Dictionary<string, GpuProfileEntry>(StringComparer.OrdinalIgnoreCase);

                    // Prime CPU sampler baseline
                    double dummyTot, dummyTop4;
                    cpuSampler.Sample(out dummyTot, out dummyTop4);

                    int tick = 0;
                    Stopwatch tickSw = Stopwatch.StartNew();
                    while (true)
                    {
                        // Reload config if modified on disk
                        string cfgPath = GetConfigPath(stateDir);
                        DateTime curMtime = File.Exists(cfgPath) ? File.GetLastWriteTimeUtc(cfgPath) : DateTime.MinValue;
                        if (curMtime != lastCfgMtime)
                        {
                            cfg = LoadConfig(stateDir);
                            lastCfgMtime = curMtime;
                            lastProfScanUtc = DateTime.MinValue; // Force profile re-resolution
                        }
                        if (!cfg.Enabled)
                        {
                            status.Status = "DISABLED";
                            status.DaemonPid = 0;
                            status.RegimeReason = "Smart Auto-Pilot stopped";
                            SaveStatus(stateDir, status);
                            return 0;
                        }

                        // Pause cleanly while 5-phase GPU discovery is running (even against a different --state-dir),
                        // releasing NVML handles immediately so WDDM TDR resets during stress sweeps never invalidate _dev.
                        double discPct;
                        string discBadge;
                        if (GpuStateService.TryGetActiveGpuRunBadge(stateDir, out discPct, out discBadge) ||
                            GpuDiscoveryEngine.IsLiveDiscoveryMutexHeld())
                        {
                            nvml.Dispose();
                            wasPausedForDiscovery = true;
                            appliedProfileId = string.Empty;
                            appliedTier = string.Empty;
                            if (!string.Equals(status.Status, "PAUSED_DISCOVERY", StringComparison.OrdinalIgnoreCase))
                            {
                                status.DaemonPid = myPid;
                                status.Status = "PAUSED_DISCOVERY";
                                status.RegimeReason = "Paused while 5-phase GPU Finder is running";
                                SaveStatus(stateDir, status);
                            }
                            Thread.Sleep(2000);
                            tickSw.Restart();
                            continue;
                        }

                        // Respect tripped pre-commit crash guard
                        GpuPreCommitGuard guard = GpuStateService.LoadPreCommitGuard(stateDir);
                        if (guard.Exists && string.Equals(guard.Status, "TRIPPED", StringComparison.OrdinalIgnoreCase))
                        {
                            nvml.Dispose();
                            appliedProfileId = string.Empty;
                            appliedTier = string.Empty;
                            status.DaemonPid = myPid;
                            status.Status = "SAFE_HOLD";
                            status.RegimeReason = "Pre-commit guard tripped - holding GPU safe at stock";
                            SaveStatus(stateDir, status);
                            Thread.Sleep(5000);
                            tickSw.Restart();
                            continue;
                        }

                        // Lazily initialize (or re-initialize post-TDR / post-discovery) a fresh NVML session
                        if (!nvml.IsReady)
                        {
                            if (wasPausedForDiscovery)
                            {
                                Thread.Sleep(1500); // Let WDDM/NVML settle after discovery worker exits
                                wasPausedForDiscovery = false;
                                lastProfScanUtc = DateTime.MinValue; // Pick up newly discovered .uvgpu.json right away
                            }

                            string reinitErr;
                            if (!nvml.Initialize(out reinitErr))
                            {
                                initFailCount++;
                                status.DaemonPid = myPid;
                                if (!everInitialized && initFailCount >= 3)
                                {
                                    status.Status = "SAFE_HOLD";
                                    status.RegimeReason = "Smart Switcher could not initialize NVML: " + reinitErr;
                                    SaveStatus(stateDir, status);
                                    return 1;
                                }
                                status.Status = "STANDBY";
                                status.RegimeReason = "Waiting for NVIDIA NVML driver readiness: " + reinitErr;
                                if ((DateTime.UtcNow - lastStatusWriteUtc).TotalSeconds >= 4.0)
                                {
                                    SaveStatus(stateDir, status);
                                    lastStatusWriteUtc = DateTime.UtcNow;
                                }
                                Thread.Sleep(3000);
                                tickSw.Restart();
                                continue;
                            }
                            everInitialized = true;
                            initFailCount = 0;
                        }

                        // Refresh saved .uvgpu.json profile list every 15s (or on config change)
                        if ((DateTime.UtcNow - lastProfScanUtc).TotalSeconds >= 15.0)
                        {
                            cachedProfiles = GpuStateService.ListGpuProfiles(profilesDir);
                            tierMap = ResolveTierProfiles(cachedProfiles, cfg, nvml.Capabilities.PciDeviceId);
                            lastProfScanUtc = DateTime.UtcNow;
                        }

                        double dtSec = Math.Max(0.5, tickSw.Elapsed.TotalSeconds);
                        tickSw.Restart();

                        int gpuUtil, memUtil, liveClk, tempC, pstate;
                        double pwrW;
                        List<string> runningExes;
                        bool pollProcs = ((tick % 2) == 0);
                        if (!nvml.PollTelemetry(pollProcs, out gpuUtil, out memUtil, out liveClk, out pwrW, out tempC, out pstate, out runningExes))
                        {
                            if (nvml.FaultedNativeCall)
                            {
                                status.Status = "STANDBY";
                                status.RegimeReason = "NVML session refreshed after GPU driver reset — respawning clean daemon...";
                                SaveStatus(stateDir, status);
                                needRespawn = true;
                                break;
                            }
                            nvml.Dispose();
                            wasPausedForDiscovery = true;
                            appliedProfileId = string.Empty;
                            appliedTier = string.Empty;
                            Thread.Sleep(2000);
                            tickSw.Restart();
                            continue;
                        }

                        int fgPid;
                        string fgExe;
                        NativeMethods.TryGetForegroundExeLeafName(out fgPid, out fgExe);

                        double cpuTot, cpuTop4;
                        cpuSampler.Sample(out cpuTot, out cpuTop4);

                        GpuProfileEntry maxProf = tierMap.ContainsKey(GpuSmartTier.MaxFps) ? tierMap[GpuSmartTier.MaxFps] : null;
                        GpuProfileEntry quietProf = tierMap.ContainsKey(GpuSmartTier.Quiet) ? tierMap[GpuSmartTier.Quiet] : null;
                        GpuProfileEntry sweetProf = tierMap.ContainsKey(GpuSmartTier.SweetSpot) ? tierMap[GpuSmartTier.SweetSpot] : null;

                        int maxCeil = (maxProf != null && maxProf.Tuned != null && maxProf.Tuned.CoreClockMhz > 0)
                            ? maxProf.Tuned.CoreClockMhz
                            : (nvml.Capabilities.MaxCoreClockMhz.HasValue && nvml.Capabilities.MaxCoreClockMhz.Value > 0 ? nvml.Capabilities.MaxCoreClockMhz.Value : 3090);
                        int quietCap = (quietProf != null && quietProf.MaxLockedClockMhz.HasValue) ? quietProf.MaxLockedClockMhz.Value : 2535;
                        int sweetCap = (sweetProf != null && sweetProf.MaxLockedClockMhz.HasValue) ? sweetProf.MaxLockedClockMhz.Value : 2820;

                        GpuSmartSample sample = new GpuSmartSample();
                        sample.DtSeconds = dtSec;
                        sample.ForegroundExe = fgExe;
                        sample.RunningGpuExes = runningExes;
                        sample.GpuUtilPct = gpuUtil;
                        sample.MemUtilPct = memUtil;
                        sample.LiveCoreClockMhz = liveClk;
                        sample.MaxCeilingMhz = maxCeil;
                        sample.QuietCapMhz = quietCap;
                        sample.SweetCapMhz = sweetCap;
                        sample.PowerWatts = pwrW;
                        sample.TempC = tempC;
                        sample.Pstate = pstate;
                        sample.CpuTotalPct = cpuTot;
                        sample.CpuTop4Pct = cpuTop4;

                        GpuSmartDecision dec = engine.Evaluate(sample, cfg);

                        // Resolve concrete profile settings for the chosen tier
                        string desiredTier = dec.TargetTier;
                        string desiredProfileId = "__STOCK__";
                        string desiredProfileName = "Factory Stock (0 / 0)";
                        GpuTuningSettings desiredSettings = new GpuTuningSettings();
                        desiredSettings.CoreClockOffsetMhz = 0;
                        desiredSettings.MaxLockedClockMhz = null;
                        desiredSettings.MemClockOffsetMhz = 0;
                        desiredSettings.PowerLimitWatts = nvml.Capabilities.PowerLimitDefaultW;

                        if (!string.Equals(desiredTier, GpuSmartTier.Stock, StringComparison.OrdinalIgnoreCase) &&
                            tierMap.ContainsKey(desiredTier))
                        {
                            GpuProfileEntry tp = tierMap[desiredTier];
                            desiredProfileId = tp.Id;
                            desiredProfileName = tp.Name;
                            desiredSettings.CoreClockOffsetMhz = tp.CoreClockOffsetMhz;
                            desiredSettings.MaxLockedClockMhz = tp.MaxLockedClockMhz;
                            desiredSettings.MemClockOffsetMhz = tp.MemClockOffsetMhz;
                            desiredSettings.PowerLimitWatts = tp.PowerLimitWatts;
                        }

                        bool switchedNow = false;
                        if (!string.Equals(desiredProfileId, appliedProfileId, StringComparison.OrdinalIgnoreCase))
                        {
                            DateTime applyStart = DateTime.UtcNow;
                            GpuStateService.ArmPreCommitGuard(stateDir, "smart_switcher", nvml.Capabilities, desiredSettings);
                            string applyErr = string.Empty;
                            bool appliedOk = true;
                            if (string.Equals(desiredProfileId, "__STOCK__", StringComparison.Ordinal))
                            {
                                nvml.ResetStockFast();
                            }
                            else
                            {
                                appliedOk = nvml.ApplySettingsFast(desiredSettings, out applyErr);
                            }

                            if (!appliedOk && nvml.FaultedNativeCall)
                            {
                                GpuStateService.ClearPreCommitGuard(stateDir, "Smart Switch deferred across GPU driver reset.");
                                status.Status = "STANDBY";
                                status.RegimeReason = "NVML session refreshed after GPU driver reset — respawning clean daemon...";
                                SaveStatus(stateDir, status);
                                needRespawn = true;
                                break;
                            }

                            string ev4101 = string.Empty;
                            bool hit4101 = appliedOk && NvmlNvapiNative.CheckDisplayEvent4101Since(applyStart, out ev4101);
                            if (!appliedOk || hit4101)
                            {
                                nvml.ResetStockFast();
                                string tripMsg = hit4101
                                    ? ("Display Event 4101 during Smart Switch: " + ev4101)
                                    : ("NVML Smart Switch error: " + applyErr);
                                GpuStateService.TripPreCommitGuard(stateDir, tripMsg);
                                status.Status = "SAFE_HOLD";
                                status.RegimeReason = tripMsg;
                                SaveStatus(stateDir, status);
                                Thread.Sleep(5000);
                                continue;
                            }

                            GpuStateService.ClearPreCommitGuard(stateDir, "Smart Switch verified: " + desiredProfileName);
                            string prevTierLabel = string.IsNullOrEmpty(appliedTier) ? "Init" : appliedTier;
                            appliedProfileId = desiredProfileId;
                            appliedTier = desiredTier;
                            switchedNow = true;
                            status.SwitchCount++;
                            status.LastSwitchUtc = DateTime.UtcNow.ToString("O", CultureInfo.InvariantCulture);

                            string evLine = string.Format(
                                CultureInfo.InvariantCulture,
                                "[{0}] {1} -> {2} ({3})",
                                DateTime.Now.ToString("HH:mm:ss", CultureInfo.InvariantCulture),
                                prevTierLabel,
                                desiredTier,
                                dec.RegimeReason);
                            status.RecentEvents.Add(evLine);
                            while (status.RecentEvents.Count > 8) status.RecentEvents.RemoveAt(0);
                        }

                        status.Status = "ACTIVE";
                        status.DaemonPid = myPid;
                        status.ActiveTier = appliedTier;
                        status.ActiveProfileId = appliedProfileId;
                        status.ActiveProfileName = desiredProfileName;
                        status.RegimeReason = dec.RegimeReason;
                        status.ForegroundExe = fgExe;
                        status.DetectedAiExe = dec.DetectedAiExe;
                        status.GpuUtilPct = gpuUtil;
                        status.MemUtilPct = memUtil;
                        status.NormalizedGpuDemandPct = dec.NormalizedGpuDemandPct;
                        status.CpuTotalPct = cpuTot;
                        status.CpuTop4Pct = cpuTop4;
                        status.LiveCoreClockMhz = liveClk;
                        status.LivePowerWatts = pwrW;
                        status.LiveTempC = tempC;
                        status.Pstate = pstate;

                        if (switchedNow || (DateTime.UtcNow - lastStatusWriteUtc).TotalSeconds >= 4.0)
                        {
                            SaveStatus(stateDir, status);
                            lastStatusWriteUtc = DateTime.UtcNow;
                        }

                        tick++;
                        int sleepMs = Math.Max(1000, Math.Min(10000, cfg.PollIntervalMs));
                        Thread.Sleep(sleepMs);
                    }
                }
            }

            if (needRespawn)
            {
                Thread.Sleep(2000);
                try
                {
                    string selfExe = Process.GetCurrentProcess().MainModule.FileName;
                    if (!string.IsNullOrEmpty(selfExe) && File.Exists(selfExe))
                    {
                        string cleanState = (stateDir ?? string.Empty).TrimEnd('\\', '/');
                        string cleanProfs = (profilesDir ?? string.Empty).TrimEnd('\\', '/');
                        ProcessStartInfo psi = new ProcessStartInfo();
                        psi.FileName = selfExe;
                        psi.Arguments = string.Format(
                            CultureInfo.InvariantCulture,
                            "--gpu-smart-daemon --device {0} --state-dir \"{1}\" --profiles-dir \"{2}\"",
                            deviceIndex,
                            cleanState,
                            cleanProfs);
                        psi.WorkingDirectory = Path.GetDirectoryName(selfExe);
                        psi.UseShellExecute = false;
                        psi.CreateNoWindow = true;
                        Process.Start(psi);
                    }
                }
                catch
                {
                }
            }
            return 0;
        }
    }

    /// <summary>
    /// Dark modal configuration & live telemetry dialog for GPU Smart Auto-Pilot.
    /// Allows configuring tier-to-profile mappings and per-app .exe pin rules with ZERO UAC prompts.
    /// </summary>
    public sealed class GpuSmartSwitcherDialog : Form
    {
        private sealed class ProfileChoiceItem
        {
            public string Id;
            public string Label;
            public override string ToString() { return Label; }
        }

        private readonly string _stateDir;
        private readonly string _profilesDir;
        private readonly List<GpuProfileEntry> _profiles;
        private readonly GpuSmartSwitcherConfig _config;
        private readonly Icon _windowIcon;
        private readonly Font _badgeFont;
        private readonly Font _titleFont;
        private readonly Font _labelFont;
        private readonly Font _bodyFont;
        private readonly Font _smallFont;
        private readonly Font _monoFont;
        private readonly Font _btnFont;
        private readonly System.Windows.Forms.Timer _refreshTimer;

        private Label _lblLiveState;
        private Label _lblLiveMetrics;
        private ComboBox _cmbQuiet;
        private ComboBox _cmbSweet;
        private ComboBox _cmbMaxFps;
        private ListBox _lstRules;
        private TextBox _txtExe;
        private ComboBox _cmbRuleTier;
        private Label _lblRuleMsg;

        public GpuSmartSwitcherDialog(string stateDir, string profilesDir, List<GpuProfileEntry> profiles)
        {
            _stateDir = stateDir ?? string.Empty;
            _profilesDir = profilesDir ?? string.Empty;
            _profiles = profiles ?? GpuStateService.ListGpuProfiles(_profilesDir);
            _config = GpuSmartSwitcherService.LoadConfig(_stateDir);

            _badgeFont = DarkTheme.CreateFont(10f, FontStyle.Bold);
            _titleFont = DarkTheme.CreateFont(16f, FontStyle.Bold);
            _labelFont = DarkTheme.CreateFont(11.5f, FontStyle.Bold);
            _bodyFont = DarkTheme.CreateFont(11.5f, FontStyle.Regular);
            _smallFont = DarkTheme.CreateFont(10.5f, FontStyle.Regular);
            _monoFont = DarkTheme.CreateMonoFont(10.5f, FontStyle.Regular);
            _btnFont = DarkTheme.CreateFont(11.5f, FontStyle.Bold);

            Text = "GPU Smart Auto-Pilot — Live Telemetry & App Rules";
            FormBorderStyle = FormBorderStyle.FixedDialog;
            MaximizeBox = false;
            MinimizeBox = false;
            StartPosition = FormStartPosition.CenterParent;
            ShowInTaskbar = false;
            BackColor = DarkTheme.BgCanvas;
            ForeColor = DarkTheme.TextPrimary;
            AutoScaleMode = AutoScaleMode.None;
            ClientSize = new Size(580, 504);

            _windowIcon = DarkTheme.CreateBoltIcon(32, DarkTheme.AccentCyan, false);
            Icon = _windowIcon;

            BuildLayout();
            RefreshLiveStatus();

            _refreshTimer = new System.Windows.Forms.Timer();
            _refreshTimer.Interval = 2000;
            _refreshTimer.Tick += delegate { RefreshLiveStatus(); };
            _refreshTimer.Start();
        }

        protected override void OnHandleCreated(EventArgs e)
        {
            base.OnHandleCreated(e);
            NativeMethods.ApplyDarkTitleBarAndRoundedCorners(Handle);
        }

        private void BuildLayout()
        {
            int y = 14;
            Label badge = new Label();
            badge.Text = "ANTI-CHEAT-SAFE OUT-OF-BAND TELEMETRY  •  ZERO DLL INJECTION";
            badge.Font = _badgeFont;
            badge.ForeColor = DarkTheme.AccentCyan;
            badge.Location = new Point(20, y);
            badge.Size = new Size(540, 18);
            Controls.Add(badge);
            y += 20;

            Label title = new Label();
            title.Text = "GPU Smart Auto-Pilot Rules & Tier Mapping";
            title.Font = _titleFont;
            title.ForeColor = DarkTheme.TextPrimary;
            title.Location = new Point(20, y);
            title.Size = new Size(540, 26);
            Controls.Add(title);
            y += 32;

            // Live status card
            Panel liveCard = new Panel();
            liveCard.Location = new Point(20, y);
            liveCard.Size = new Size(540, 62);
            liveCard.BackColor = DarkTheme.BgCard;
            Controls.Add(liveCard);

            _lblLiveState = new Label();
            _lblLiveState.Font = _labelFont;
            _lblLiveState.ForeColor = DarkTheme.AccentGreen;
            _lblLiveState.Location = new Point(12, 8);
            _lblLiveState.Size = new Size(516, 22);
            _lblLiveState.AutoEllipsis = true;
            liveCard.Controls.Add(_lblLiveState);

            _lblLiveMetrics = new Label();
            _lblLiveMetrics.Font = _monoFont;
            _lblLiveMetrics.ForeColor = DarkTheme.TextSecondary;
            _lblLiveMetrics.Location = new Point(12, 34);
            _lblLiveMetrics.Size = new Size(516, 20);
            _lblLiveMetrics.AutoEllipsis = true;
            liveCard.Controls.Add(_lblLiveMetrics);
            y += 74;

            // Tier profile mappings
            _cmbQuiet = AddTierRow("Idle & CPU-Bound Games:", y, "Auto (Best Quiet / Max Efficiency)", _config.QuietProfileId);
            y += 34;
            _cmbSweet = AddTierRow("Balanced & Local AI:", y, "Auto (Best Sweet-Spot Undervolt)", _config.SweetSpotProfileId);
            y += 34;
            _cmbMaxFps = AddTierRow("GPU-Bound 4K / RT:", y, "Auto (Best Max FPS Overclock)", _config.MaxFpsProfileId);
            y += 42;

            Label lblRules = new Label();
            lblRules.Text = "Per-App .exe Pin Overrides (Optional — Overrides Telemetry)";
            lblRules.Font = _labelFont;
            lblRules.ForeColor = DarkTheme.TextPrimary;
            lblRules.Location = new Point(20, y);
            lblRules.Size = new Size(540, 20);
            Controls.Add(lblRules);
            y += 24;

            _lstRules = new ListBox();
            _lstRules.Location = new Point(20, y);
            _lstRules.Size = new Size(540, 108);
            _lstRules.BackColor = DarkTheme.BgCard;
            _lstRules.ForeColor = DarkTheme.TextPrimary;
            _lstRules.Font = _monoFont;
            _lstRules.BorderStyle = BorderStyle.FixedSingle;
            Controls.Add(_lstRules);
            y += 116;

            _txtExe = new TextBox();
            _txtExe.Location = new Point(20, y + 2);
            _txtExe.Size = new Size(196, 26);
            _txtExe.BackColor = DarkTheme.BgCard;
            _txtExe.ForeColor = DarkTheme.TextPrimary;
            _txtExe.Font = _bodyFont;
            _txtExe.Text = "cs2.exe";
            Controls.Add(_txtExe);

            _cmbRuleTier = new ComboBox();
            _cmbRuleTier.DropDownStyle = ComboBoxStyle.DropDownList;
            _cmbRuleTier.Location = new Point(224, y + 2);
            _cmbRuleTier.Size = new Size(156, 26);
            _cmbRuleTier.BackColor = DarkTheme.BgCard;
            _cmbRuleTier.ForeColor = DarkTheme.TextPrimary;
            _cmbRuleTier.Font = _smallFont;
            _cmbRuleTier.Items.Add(GpuSmartTier.Quiet);
            _cmbRuleTier.Items.Add(GpuSmartTier.SweetSpot);
            _cmbRuleTier.Items.Add(GpuSmartTier.MaxFps);
            _cmbRuleTier.Items.Add(GpuSmartTier.Stock);
            _cmbRuleTier.SelectedIndex = 0;
            Controls.Add(_cmbRuleTier);

            PillButton btnAdd = new PillButton();
            btnAdd.Text = "Add / Pin";
            btnAdd.Font = _smallFont;
            btnAdd.AccentColor = DarkTheme.AccentCyan;
            btnAdd.Location = new Point(388, y);
            btnAdd.Size = new Size(84, 28);
            btnAdd.Click += OnAddRuleClicked;
            Controls.Add(btnAdd);

            PillButton btnRemove = new PillButton();
            btnRemove.Text = "Remove";
            btnRemove.Font = _smallFont;
            btnRemove.AccentColor = DarkTheme.AccentAmber;
            btnRemove.Location = new Point(478, y);
            btnRemove.Size = new Size(82, 28);
            btnRemove.Click += OnRemoveRuleClicked;
            Controls.Add(btnRemove);
            y += 34;

            _lblRuleMsg = new Label();
            _lblRuleMsg.Font = _smallFont;
            _lblRuleMsg.ForeColor = DarkTheme.TextSecondary;
            _lblRuleMsg.Location = new Point(20, y);
            _lblRuleMsg.Size = new Size(540, 20);
            _lblRuleMsg.Text = "Changes save immediately without UAC; running Smart Auto-Pilot picks them up in 2s.";
            Controls.Add(_lblRuleMsg);
            y += 28;

            PillButton btnSave = new PillButton();
            btnSave.Text = "Save Rules & Mappings";
            btnSave.Font = _btnFont;
            btnSave.IsPrimary = true;
            btnSave.AccentColor = DarkTheme.AccentCyan;
            btnSave.Location = new Point(20, y);
            btnSave.Size = new Size(204, 36);
            btnSave.Click += OnSaveClicked;
            Controls.Add(btnSave);

            PillButton btnClose = new PillButton();
            btnClose.Text = "Close";
            btnClose.Font = _btnFont;
            btnClose.AccentColor = DarkTheme.TextSecondary;
            btnClose.Location = new Point(458, y);
            btnClose.Size = new Size(102, 36);
            btnClose.Click += delegate { DialogResult = DialogResult.Cancel; Close(); };
            Controls.Add(btnClose);

            RebuildRuleList();
        }

        private ComboBox AddTierRow(string labelText, int y, string autoLabel, string selectedId)
        {
            Label lbl = new Label();
            lbl.Text = labelText;
            lbl.Font = _bodyFont;
            lbl.ForeColor = DarkTheme.TextSecondary;
            lbl.Location = new Point(20, y + 4);
            lbl.Size = new Size(192, 22);
            Controls.Add(lbl);

            ComboBox cmb = new ComboBox();
            cmb.DropDownStyle = ComboBoxStyle.DropDownList;
            cmb.Location = new Point(216, y);
            cmb.Size = new Size(344, 26);
            cmb.BackColor = DarkTheme.BgCard;
            cmb.ForeColor = DarkTheme.TextPrimary;
            cmb.Font = _smallFont;

            cmb.Items.Add(new ProfileChoiceItem { Id = string.Empty, Label = autoLabel });
            int selectIdx = 0;
            for (int i = 0; i < _profiles.Count; i++)
            {
                GpuProfileEntry p = _profiles[i];
                string capStr = p.MaxLockedClockMhz.HasValue ? ("@" + p.MaxLockedClockMhz.Value) : "Unlocked";
                string text = string.Format(
                    CultureInfo.InvariantCulture,
                    "{0} ({1:+#;-#;0} Core {2}, {3:+#;-#;0} Mem)",
                    p.Name, p.CoreClockOffsetMhz, capStr, p.MemClockOffsetMhz);
                cmb.Items.Add(new ProfileChoiceItem { Id = p.Id, Label = text });
                if (!string.IsNullOrEmpty(selectedId) && string.Equals(p.Id, selectedId, StringComparison.OrdinalIgnoreCase))
                {
                    selectIdx = cmb.Items.Count - 1;
                }
            }
            cmb.SelectedIndex = selectIdx;
            Controls.Add(cmb);
            return cmb;
        }

        private void RebuildRuleList()
        {
            _lstRules.Items.Clear();
            if (_config.AppRules == null || _config.AppRules.Count == 0)
            {
                _lstRules.Items.Add("(No pinned .exe rules yet — automatic bottleneck telemetry handles all games & AI)");
                return;
            }
            for (int i = 0; i < _config.AppRules.Count; i++)
            {
                GpuAppRule r = _config.AppRules[i];
                _lstRules.Items.Add(string.Format(CultureInfo.InvariantCulture, "{0,-34} -> {1}", r.ExeName, GpuSmartTier.GetDisplayLabel(r.TargetTier)));
            }
        }

        private void OnAddRuleClicked(object sender, EventArgs e)
        {
            string exe = GpuSmartSwitcherService.SanitizeExeLeaf(_txtExe.Text);
            if (string.IsNullOrEmpty(exe))
            {
                _lblRuleMsg.ForeColor = DarkTheme.AccentAmber;
                _lblRuleMsg.Text = "Enter a clean .exe filename only (e.g. cs2.exe or Cyberpunk2077.exe, no folders).";
                return;
            }
            string tier = _cmbRuleTier.SelectedItem != null ? _cmbRuleTier.SelectedItem.ToString() : GpuSmartTier.SweetSpot;
            if (_config.AppRules == null) _config.AppRules = new List<GpuAppRule>();
            bool updated = false;
            for (int i = 0; i < _config.AppRules.Count; i++)
            {
                if (string.Equals(_config.AppRules[i].ExeName, exe, StringComparison.OrdinalIgnoreCase))
                {
                    _config.AppRules[i].TargetTier = GpuSmartTier.Normalize(tier);
                    updated = true;
                    break;
                }
            }
            if (!updated)
            {
                _config.AppRules.Add(new GpuAppRule { ExeName = exe, TargetTier = GpuSmartTier.Normalize(tier) });
            }
            RebuildRuleList();
            _lblRuleMsg.ForeColor = DarkTheme.AccentGreen;
            _lblRuleMsg.Text = string.Format(CultureInfo.InvariantCulture, "Pinned {0} -> {1}. Click Save Rules & Mappings to apply.", exe, tier);
        }

        private void OnRemoveRuleClicked(object sender, EventArgs e)
        {
            int idx = _lstRules.SelectedIndex;
            if (_config.AppRules == null || idx < 0 || idx >= _config.AppRules.Count) return;
            string removed = _config.AppRules[idx].ExeName;
            _config.AppRules.RemoveAt(idx);
            RebuildRuleList();
            _lblRuleMsg.ForeColor = DarkTheme.TextSecondary;
            _lblRuleMsg.Text = "Removed pin rule for " + removed + ".";
        }

        private void OnSaveClicked(object sender, EventArgs e)
        {
            ProfileChoiceItem q = _cmbQuiet.SelectedItem as ProfileChoiceItem;
            ProfileChoiceItem s = _cmbSweet.SelectedItem as ProfileChoiceItem;
            ProfileChoiceItem m = _cmbMaxFps.SelectedItem as ProfileChoiceItem;
            GpuSmartSwitcherConfig liveCfg = GpuSmartSwitcherService.LoadConfig(_stateDir);
            liveCfg.QuietProfileId = q != null ? q.Id : string.Empty;
            liveCfg.SweetSpotProfileId = s != null ? s.Id : string.Empty;
            liveCfg.MaxFpsProfileId = m != null ? m.Id : string.Empty;
            liveCfg.AppRules = _config.AppRules ?? new List<GpuAppRule>();
            GpuSmartSwitcherService.SaveConfig(_stateDir, liveCfg);
            DialogResult = DialogResult.OK;
            Close();
        }

        private void RefreshLiveStatus()
        {
            GpuSmartSwitcherStatus st = GpuSmartSwitcherService.LoadStatus(_stateDir);
            bool active = st.DaemonAlive && string.Equals(st.Status, "ACTIVE", StringComparison.OrdinalIgnoreCase);
            _lblLiveState.ForeColor = active ? DarkTheme.AccentGreen : (string.Equals(st.Status, "SAFE_HOLD", StringComparison.OrdinalIgnoreCase) ? DarkTheme.AccentRed : DarkTheme.TextSecondary);
            _lblLiveState.Text = active
                ? string.Format(CultureInfo.InvariantCulture, "LIVE: {0}  •  {1}", string.IsNullOrEmpty(st.ActiveTier) ? "Active" : st.ActiveTier, st.RegimeReason)
                : string.Format(CultureInfo.InvariantCulture, "STATUS: {0}  •  {1}", st.Status, st.RegimeReason);
            _lblLiveMetrics.Text = string.Format(
                CultureInfo.InvariantCulture,
                "GPU {0}% (Norm {1:F0}%) · CPU Top-4 {2:F0}% · {3} MHz · {4:F0}W · {5}°C · Switches: {6}",
                st.GpuUtilPct, st.NormalizedGpuDemandPct, st.CpuTop4Pct, st.LiveCoreClockMhz, st.LivePowerWatts, st.LiveTempC, st.SwitchCount);
        }

        protected override void Dispose(bool disposing)
        {
            if (disposing)
            {
                if (_refreshTimer != null)
                {
                    _refreshTimer.Stop();
                    _refreshTimer.Dispose();
                }
                if (_windowIcon != null) _windowIcon.Dispose();
                if (_badgeFont != null) _badgeFont.Dispose();
                if (_titleFont != null) _titleFont.Dispose();
                if (_labelFont != null) _labelFont.Dispose();
                if (_bodyFont != null) _bodyFont.Dispose();
                if (_smallFont != null) _smallFont.Dispose();
                if (_monoFont != null) _monoFont.Dispose();
                if (_btnFont != null) _btnFont.Dispose();
            }
            base.Dispose(disposing);
        }
    }
}
