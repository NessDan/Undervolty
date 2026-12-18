using System;
using System.Collections.Generic;
using System.Globalization;
using System.Runtime.InteropServices;
using System.Text;
using System.Text.RegularExpressions;
using Microsoft.Win32;

namespace Undervolty.App
{
    /// <summary>
    /// Pure deterministic C# 5 AM5 Hardware Advisor &amp; Pre-Flight BIOS Onboarding engine (&lt;1ms, zero UI deps).
    /// Covers the 5 high-impact AM5 Performance Unlocks, vendor-accurate BIOS onboarding checklist,
    /// and compact Phone BIOS Pocket-Card QR payload generation.
    /// </summary>
    public static class HardwareAdvisor
    {
        public const string UnlockIdAsyncEclk = "async_eclk";
        public const string UnlockIdDdr5Uclk = "ddr5_uclk_fclk";
        public const string UnlockIdX3dParking = "x3d_dual_ccd_parking";
        public const string UnlockIdZen5CurveShaper = "zen5_curve_shaper";
        public const string UnlockIdPboPower = "pbo_power_envelope";

        public const string StepIdRamExpo = "ram_expo";
        public const string StepIdPboBoost = "pbo_boost";
        public const string StepIdResetCo = "reset_co";
        public const string StepIdCppcDriver = "cppc_driver";

        private const uint ScManagerConnect = 0x0001;
        private const uint ServiceQueryStatus = 0x0004;
        private const uint ServiceRunning = 0x00000004;

        private static readonly Regex AsyncEclkBoardRegex = new Regex(
            @"(?:ROG\s+)?CROSSHAIR\s+.*(?:X670E|X870E)|" +
            @"(?:X670E|X870E).*CROSSHAIR|" +
            @"(?:ROG\s+)?STRIX\s+.*(?:B650E-E|X670E-E|X870E-E)|" +
            @"(?:B650E-E|X670E-E|X870E-E).*STRIX|" +
            @"\bTAICHI\b|" +
            @"AORUS\s+MASTER.*(?:X670E|X870E)|" +
            @"(?:X670E|X870E).*AORUS\s+MASTER|" +
            @"AORUS\s+TACHYON|" +
            @"MEG\s+(?:X670E|X870E)\s+(?:ACE|GODLIKE)",
            RegexOptions.IgnoreCase | RegexOptions.Compiled);

        private static readonly Regex ThermalSteppedRegex = new Regex(
            @"^ThermalStepped_(\d+)W$",
            RegexOptions.IgnoreCase | RegexOptions.Compiled);

        private static readonly Regex Ryzen7000X3dRegex = new Regex(
            @"\b7\d{3}X3D\b",
            RegexOptions.IgnoreCase | RegexOptions.Compiled);

        private static readonly Regex Ryzen9000Regex = new Regex(
            @"\b9\d{3}(?:X3D|X|F|G|GT)?\b",
            RegexOptions.IgnoreCase | RegexOptions.Compiled);

        private static readonly Regex DualCcdX3dRegex = new Regex(
            @"\b(?:7900|7950|9900|9950)X3D\b",
            RegexOptions.IgnoreCase | RegexOptions.Compiled);

        private static readonly Regex CpuModelTagRegex = new Regex(
            @"\b([5789]\d{3}(?:X3D|X|F|G|GT)?)\b",
            RegexOptions.IgnoreCase | RegexOptions.Compiled);

        [StructLayout(LayoutKind.Sequential)]
        private struct ServiceStatus
        {
            public uint DwServiceType;
            public uint DwCurrentState;
            public uint DwControlsAccepted;
            public uint DwWin32ExitCode;
            public uint DwServiceSpecificExitCode;
            public uint DwCheckPoint;
            public uint DwWaitHint;
        }

        [DllImport("advapi32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        private static extern IntPtr OpenSCManagerW(string lpMachineName, string lpDatabaseName, uint dwDesiredAccess);

        [DllImport("advapi32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        private static extern IntPtr OpenServiceW(IntPtr hSCManager, string lpServiceName, uint dwDesiredAccess);

        [DllImport("advapi32.dll", SetLastError = true)]
        private static extern bool QueryServiceStatus(IntPtr hService, out ServiceStatus lpServiceStatus);

        [DllImport("advapi32.dll", SetLastError = true)]
        private static extern bool CloseServiceHandle(IntPtr hSCObject);

        public static HardwareAdvisorReport BuildReport(AppSnapshot snap, UiPreferences prefs)
        {
            bool allowLive = ShouldProbeLiveOs(snap);
            return BuildReport(snap, prefs, allowLive);
        }

        public static HardwareAdvisorReport BuildReport(AppSnapshot snap, UiPreferences prefs, bool allowLiveOsProbes)
        {
            HardwareAdvisorReport report = new HardwareAdvisorReport();
            UndervoltyState state = (snap != null && snap.State != null) ? snap.State : new UndervoltyState();
            HardwareInfo hw = state.Hardware ?? new HardwareInfo();
            CpuIdentity live = (snap != null && snap.LiveCpu != null) ? snap.LiveCpu : new CpuIdentity();
            PboEnvelopeInfo pbo = state.PboEnvelope ?? new PboEnvelopeInfo();
            UiPreferences effPrefs = prefs ?? new UiPreferences();

            // 1. Resolve CPU / Board / Vendor / Generation
            string cpuName = !string.IsNullOrEmpty(hw.CpuName) && !string.Equals(hw.CpuName, "AMD Ryzen AM5", StringComparison.OrdinalIgnoreCase)
                ? hw.CpuName
                : (!string.IsNullOrEmpty(live.CpuName) ? live.CpuName : hw.CpuName);
            if (string.IsNullOrEmpty(cpuName))
            {
                cpuName = "AMD Ryzen AM5";
            }

            string mbVendorRaw = !string.IsNullOrEmpty(hw.MbVendor) ? hw.MbVendor : live.MbVendor;
            string mbNameRaw = !string.IsNullOrEmpty(hw.MbName) && !string.Equals(hw.MbName, "AM5 Motherboard", StringComparison.OrdinalIgnoreCase)
                ? hw.MbName
                : (!string.IsNullOrEmpty(live.MbName) ? live.MbName : hw.MbName);
            if (string.IsNullOrEmpty(mbNameRaw))
            {
                mbNameRaw = "AM5 Motherboard";
            }

            BiosGuideInfo guide = (snap != null && snap.BiosGuide != null &&
                                   !string.IsNullOrEmpty(snap.BiosGuide.Vendor) &&
                                   !string.Equals(snap.BiosGuide.Vendor, "Generic AM5", StringComparison.OrdinalIgnoreCase))
                ? snap.BiosGuide
                : StateService.ResolveVendorBiosGuide(mbVendorRaw, mbNameRaw);
            string vendor = (guide != null && !string.IsNullOrEmpty(guide.Vendor)) ? guide.Vendor : "Generic AM5";

            string archGen = !string.IsNullOrEmpty(hw.ArchGeneration) ? hw.ArchGeneration : live.ArchGeneration;
            string codeName = hw.CodeName ?? string.Empty;
            bool isZen5 = DetectIsZen5(cpuName, archGen, codeName);
            if (string.IsNullOrEmpty(archGen))
            {
                archGen = isZen5 ? "Zen5" : "Zen4";
            }

            bool isX3d = hw.IsX3d || live.IsX3d || (cpuName.IndexOf("X3D", StringComparison.OrdinalIgnoreCase) >= 0);
            int physCores = hw.PhysicalCores > 0 ? hw.PhysicalCores : live.PhysicalCores;
            int ccds = Math.Max(hw.Ccds, live.Ccds);
            if (ccds <= 1 && (physCores >= 12 || DualCcdX3dRegex.IsMatch(cpuName)))
            {
                ccds = 2;
            }
            bool isDualCcdX3d = isX3d && (ccds >= 2 || DualCcdX3dRegex.IsMatch(cpuName));
            bool supportsFmaxBoost = SupportsFmaxBoostOverride(cpuName, isX3d, isZen5);

            double liveBclk = ResolveEffectiveBclk(hw.BclkMhz, live.BclkMhz);
            bool hasAsyncEclk = DetectAsyncEclkBoard(mbNameRaw, liveBclk);
            bool isEclkActive = liveBclk >= 101.0;

            // 2. Resolve Memory, Fabric & Curve Shaper telemetry
            double mclkMhz = hw.MclkMhz > 0.0 ? hw.MclkMhz : live.MclkMhz;
            double uclkMhz = hw.UclkMhz > 0.0 ? hw.UclkMhz : live.UclkMhz;
            double fclkMhz = hw.FclkMhz > 0.0 ? hw.FclkMhz : live.FclkMhz;
            double vddcrSocV = hw.VddcrSocV > 0.0 ? hw.VddcrSocV : live.VddcrSocV;
            string explicitUclk = !string.IsNullOrEmpty(hw.UclkMode) ? hw.UclkMode : live.UclkMode;
            string uclkMode = ResolveNormalizedUclkMode(explicitUclk, mclkMhz, uclkMhz);

            int dimmCount = hw.DimmCount > 0 ? hw.DimmCount : live.DimmCount;
            int totalRamGb = hw.TotalRamGb > 0 ? hw.TotalRamGb : live.TotalRamGb;
            int ramSpeedMts = hw.RamSpeedMts > 0 ? hw.RamSpeedMts : live.RamSpeedMts;
            if (ramSpeedMts <= 0 && mclkMhz >= 1500.0)
            {
                ramSpeedMts = (int)Math.Round(mclkMhz * 2.0);
            }
            bool isDualRank = hw.IsDualRankRam || live.IsDualRankRam ||
                              (dimmCount > 0 && totalRamGb > 0 && (totalRamGb / dimmCount) >= 32);

            bool hasUclkPenalty = string.Equals(uclkMode, "1:2", StringComparison.Ordinal);
            bool hasHighVsoc = vddcrSocV > 1.28;

            bool csSupported = hw.CurveShaperSupported || live.CurveShaperSupported || isZen5;
            bool csHasNonZero = hw.CurveShaperHasNonZero || live.CurveShaperHasNonZero;

            bool? hasNonZeroInitialCo = hw.HasNonZeroInitialCo.HasValue
                ? hw.HasNonZeroInitialCo
                : live.HasNonZeroInitialCo;

            int configuredPptW = hw.ConfiguredPowerLimitW > 0 ? hw.ConfiguredPowerLimitW : live.ConfiguredPowerLimitW;
            int fusedPptW = hw.FusedPowerLimitW > 0 ? hw.FusedPowerLimitW : live.FusedPowerLimitW;

            int thermalCapW;
            bool hasThermalPptCap = TryParseThermalSteppedPptW(pbo.Mode, pbo.Ppt, out thermalCapW);
            bool thermalCapBypassed = hasThermalPptCap && effPrefs.IgnoreThermalPptCapOnApply;

            // 3. Optional live OS check for Dual-CCD 3D V-Cache parking
            bool vCacheProbed = false;
            bool vCacheInstalled = false;
            bool vCacheRunning = false;
            bool? gameModeEnabled = null;
            if (isDualCcdX3d && allowLiveOsProbes)
            {
                vCacheProbed = true;
                ProbeVCacheParkingLive(out vCacheInstalled, out vCacheRunning, out gameModeEnabled);
            }

            // Populate top-level report summary fields
            report.CpuName = cpuName;
            report.MbVendor = vendor;
            report.MbName = mbNameRaw;
            report.ArchGeneration = archGen;
            report.IsZen5 = isZen5;
            report.IsX3d = isX3d;
            report.IsDualCcdX3d = isDualCcdX3d;
            report.SupportsFmaxBoostOverride = supportsFmaxBoost;
            report.HasAsyncEclk = hasAsyncEclk;
            report.IsEclkActive = isEclkActive;
            report.LiveBclkMhz = liveBclk;
            report.DimmCount = dimmCount;
            report.TotalRamGb = totalRamGb;
            report.RamSpeedMts = ramSpeedMts;
            report.IsDualRankRam = isDualRank;
            report.UclkMode = uclkMode;
            report.MclkMhz = mclkMhz;
            report.UclkMhz = uclkMhz;
            report.FclkMhz = fclkMhz;
            report.VddcrSocV = vddcrSocV;
            report.HasUclkPenalty = hasUclkPenalty;
            report.HasHighVsoc = hasHighVsoc;
            report.VCacheServiceProbed = vCacheProbed;
            report.VCacheServiceInstalled = vCacheInstalled;
            report.VCacheServiceRunning = vCacheRunning;
            report.WindowsGameModeEnabled = gameModeEnabled;
            report.CurveShaperSupported = csSupported;
            report.CurveShaperHasNonZero = csHasNonZero;
            report.HasThermalPptCap = hasThermalPptCap;
            report.ThermalPptCapW = thermalCapW;
            report.ThermalPptCapBypassed = thermalCapBypassed;

            // 4. Build the 5 AM5 Performance Unlocks
            report.Unlocks.Add(BuildAsyncEclkUnlock(vendor, hasAsyncEclk, isEclkActive, liveBclk));
            report.Unlocks.Add(BuildDdr5FabricUnlock(vendor, uclkMode, mclkMhz, uclkMhz, fclkMhz, vddcrSocV, dimmCount, ramSpeedMts, isDualRank, hasUclkPenalty, hasHighVsoc));
            report.Unlocks.Add(BuildX3dParkingUnlock(vendor, isDualCcdX3d, vCacheProbed, vCacheRunning, gameModeEnabled));
            report.Unlocks.Add(BuildZen5CurveShaperUnlock(vendor, guide, csSupported, csHasNonZero));
            report.Unlocks.Add(BuildPboPowerUnlock(guide, pbo, hw.EffectiveMaxTempC, supportsFmaxBoost, configuredPptW, hasThermalPptCap, thermalCapW, thermalCapBypassed));

            // 5. Build Board- & CPU-Specific Pre-Flight BIOS Onboarding Checklist (3-4 steps)
            BuildOnboardingSteps(
                report,
                vendor,
                state,
                configuredPptW,
                fusedPptW,
                hasNonZeroInitialCo);

            // 6. Compute readiness summary & default offline Pocket-Card QR payload
            int readyCount = 0;
            int actionCount = 0;
            for (int i = 0; i < report.OnboardingSteps.Count; i++)
            {
                string st = report.OnboardingSteps[i].LiveVerifyStatus;
                if (string.Equals(st, OnboardingChecklistStep.VerifyVerified, StringComparison.OrdinalIgnoreCase))
                {
                    readyCount++;
                }
                else if (string.Equals(st, OnboardingChecklistStep.VerifyActionNeeded, StringComparison.OrdinalIgnoreCase))
                {
                    actionCount++;
                }
            }
            report.ReadyStepCount = readyCount;
            report.ActionNeededStepCount = actionCount;
            report.TotalStepCount = report.OnboardingSteps.Count;

            if (report.TotalStepCount > 0 && readyCount == report.TotalStepCount)
            {
                report.ReadinessBadgeText = "✓ Ready";
            }
            else if (actionCount > 0)
            {
                report.ReadinessBadgeText = string.Format(
                    CultureInfo.InvariantCulture,
                    "{0}/{1} Ready",
                    readyCount,
                    report.TotalStepCount);
            }
            else if (readyCount > 0)
            {
                report.ReadinessBadgeText = string.Format(
                    CultureInfo.InvariantCulture,
                    "{0}/{1} Ready",
                    readyCount,
                    report.TotalStepCount);
            }
            else
            {
                report.ReadinessBadgeText = string.Format(
                    CultureInfo.InvariantCulture,
                    "{0} Quick BIOS Steps",
                    report.TotalStepCount);
            }

            report.BiosPocketQrPayload = BuildBiosPocketQrPayload(snap, report, null);
            return report;
        }

        public static bool DetectAsyncEclkBoard(string mbName, double bclkMhz)
        {
            if (bclkMhz >= 101.0)
            {
                return true;
            }
            if (string.IsNullOrEmpty(mbName))
            {
                return false;
            }
            return AsyncEclkBoardRegex.IsMatch(mbName);
        }

        public static bool DetectIsZen5(string cpuName, string archGen, string codeName)
        {
            if (!string.IsNullOrEmpty(archGen) &&
                archGen.IndexOf("Zen5", StringComparison.OrdinalIgnoreCase) >= 0)
            {
                return true;
            }
            if (!string.IsNullOrEmpty(codeName) &&
                (string.Equals(codeName, "GraniteRidge", StringComparison.OrdinalIgnoreCase) ||
                 string.Equals(codeName, "StrixPoint", StringComparison.OrdinalIgnoreCase) ||
                 string.Equals(codeName, "FireRange", StringComparison.OrdinalIgnoreCase) ||
                 string.Equals(codeName, "KrackanPoint", StringComparison.OrdinalIgnoreCase)))
            {
                return true;
            }
            if (!string.IsNullOrEmpty(cpuName) && Ryzen9000Regex.IsMatch(cpuName))
            {
                return true;
            }
            return false;
        }

        public static bool SupportsFmaxBoostOverride(string cpuName, bool isX3d, bool isZen5)
        {
            string name = cpuName ?? string.Empty;
            if (Ryzen7000X3dRegex.IsMatch(name))
            {
                return false;
            }
            if (isX3d && !isZen5 && !Ryzen9000Regex.IsMatch(name))
            {
                return false;
            }
            return true;
        }

        public static bool TryParseThermalSteppedPptW(string pboMode, int? pboPpt, out int capW)
        {
            capW = 0;
            if (string.IsNullOrEmpty(pboMode))
            {
                return false;
            }
            Match m = ThermalSteppedRegex.Match(pboMode.Trim());
            if (m.Success)
            {
                int parsed;
                if (int.TryParse(m.Groups[1].Value, NumberStyles.Integer, CultureInfo.InvariantCulture, out parsed) && parsed > 0)
                {
                    capW = parsed;
                    return true;
                }
            }
            if (pboMode.StartsWith("ThermalStepped_", StringComparison.OrdinalIgnoreCase) &&
                pboPpt.HasValue && pboPpt.Value > 0)
            {
                capW = pboPpt.Value;
                return true;
            }
            return false;
        }

        public static string ResolveNormalizedUclkMode(string explicitMode, double mclkMhz, double uclkMhz)
        {
            if (!string.IsNullOrEmpty(explicitMode))
            {
                string trimmed = explicitMode.Trim();
                if (string.Equals(trimmed, "1:1", StringComparison.Ordinal))
                {
                    return "1:1";
                }
                if (string.Equals(trimmed, "1:2", StringComparison.Ordinal))
                {
                    return "1:2";
                }
            }
            if (mclkMhz >= 1500.0 && uclkMhz >= 700.0)
            {
                double ratio = uclkMhz / mclkMhz;
                if (ratio >= 0.90)
                {
                    return "1:1";
                }
                if (ratio <= 0.60)
                {
                    return "1:2";
                }
            }
            return "Unknown";
        }

        public static string BuildBiosPocketQrPayload(AppSnapshot snap, HardwareAdvisorReport report, string lanBaseUrl)
        {
            if (!string.IsNullOrEmpty(lanBaseUrl))
            {
                string cleanBase = lanBaseUrl.Trim().TrimEnd('/');
                if (cleanBase.Length > 0)
                {
                    string url = cleanBase + "/?view=bios";
                    if (Encoding.UTF8.GetByteCount(url) <= 130)
                    {
                        return url;
                    }
                }
            }

            HardwareAdvisorReport rep = report ?? BuildReport(snap, null, false);
            string vendor = string.IsNullOrEmpty(rep.MbVendor) ? "AM5" : rep.MbVendor.Replace(" AM5", string.Empty).Trim();
            string cpuTag = ExtractShortCpuTag(rep.CpuName);

            string step1;
            if (rep.DimmCount >= 4)
            {
                step1 = "1)EXPO 5200-5400";
            }
            else if (rep.IsDualRankRam)
            {
                step1 = "1)EXPO 5400-6000";
            }
            else
            {
                step1 = "1)EXPO 6000 1:1";
            }

            string step2 = rep.SupportsFmaxBoostOverride
                ? "2)PBO +200"
                : "2)PBO Board(No+200)";

            string step3 = "3)CO=0";
            string step4 = rep.IsDualCcdX3d ? " 4)CPPC=Driver" : string.Empty;

            string text = string.Format(
                CultureInfo.InvariantCulture,
                "{0} BIOS [{1}]: {2} {3} {4}{5}",
                vendor,
                cpuTag,
                step1,
                step2,
                step3,
                step4);

            return ClampUtf8Bytes(text, 130);
        }

        public static void ProbeVCacheParkingLive(out bool serviceInstalled, out bool serviceRunning, out bool? gameModeEnabled)
        {
            serviceInstalled = false;
            serviceRunning = false;
            gameModeEnabled = null;

            IntPtr scMgr = IntPtr.Zero;
            IntPtr svc = IntPtr.Zero;
            try
            {
                scMgr = OpenSCManagerW(null, null, ScManagerConnect);
                if (scMgr != IntPtr.Zero)
                {
                    svc = OpenServiceW(scMgr, "amd3dvcacheSvc", ServiceQueryStatus);
                    if (svc != IntPtr.Zero)
                    {
                        serviceInstalled = true;
                        ServiceStatus status;
                        if (QueryServiceStatus(svc, out status))
                        {
                            serviceRunning = (status.DwCurrentState == ServiceRunning);
                        }
                    }
                }
            }
            catch
            {
            }
            finally
            {
                if (svc != IntPtr.Zero)
                {
                    try { CloseServiceHandle(svc); } catch { }
                }
                if (scMgr != IntPtr.Zero)
                {
                    try { CloseServiceHandle(scMgr); } catch { }
                }
            }

            try
            {
                using (RegistryKey key = Registry.CurrentUser.OpenSubKey(@"Software\Microsoft\GameBar", false))
                {
                    if (key != null)
                    {
                        object val = key.GetValue("AutoGameModeEnabled");
                        if (val != null)
                        {
                            int num = Convert.ToInt32(val, CultureInfo.InvariantCulture);
                            gameModeEnabled = (num != 0);
                        }
                        else
                        {
                            gameModeEnabled = true;
                        }
                    }
                    else
                    {
                        gameModeEnabled = true;
                    }
                }
            }
            catch
            {
                gameModeEnabled = null;
            }
        }

        private static bool ShouldProbeLiveOs(AppSnapshot snap)
        {
            if (snap == null || snap.State == null)
            {
                return false;
            }
            if (snap.State.IsSampleShowcase || snap.State.IsSimulated)
            {
                return false;
            }
            if (snap.CpuMatch != null && !snap.CpuMatch.Matches)
            {
                return false;
            }

            // Only query host Windows services/registry if the snapshot CPU matches this actual host CPU
            CpuIdentity hostCpu = StateService.GetLiveCpuIdentity();
            if (hostCpu == null || string.IsNullOrEmpty(hostCpu.CpuName))
            {
                return false;
            }
            string snapCpuName = (snap.State.Hardware != null && !string.IsNullOrEmpty(snap.State.Hardware.CpuName) &&
                                  !string.Equals(snap.State.Hardware.CpuName, "AMD Ryzen AM5", StringComparison.OrdinalIgnoreCase))
                ? snap.State.Hardware.CpuName
                : (snap.LiveCpu != null ? snap.LiveCpu.CpuName : string.Empty);

            if (string.IsNullOrEmpty(snapCpuName))
            {
                return true;
            }
            return string.Equals(snapCpuName.Trim(), hostCpu.CpuName.Trim(), StringComparison.OrdinalIgnoreCase);
        }

        private static double ResolveEffectiveBclk(double hwBclk, double liveBclk)
        {
            if (hwBclk >= 95.0 && hwBclk <= 120.0 && Math.Abs(hwBclk - 100.0) >= 0.25)
            {
                return Math.Round(hwBclk, 2);
            }
            if (liveBclk >= 95.0 && liveBclk <= 120.0 && Math.Abs(liveBclk - 100.0) >= 0.25)
            {
                return Math.Round(liveBclk, 2);
            }
            return 100.0;
        }

        private static AdvisorUnlockItem BuildAsyncEclkUnlock(
            string vendor,
            bool hasAsyncEclk,
            bool isEclkActive,
            double liveBclkMhz)
        {
            AdvisorUnlockItem item = new AdvisorUnlockItem();
            item.Id = UnlockIdAsyncEclk;
            item.Title = "Async eCLK / BCLK2";
            item.BiosPath = ResolveEclkBiosPath(vendor);

            if (isEclkActive)
            {
                item.Status = AdvisorUnlockItem.StatusActive;
                item.BadgeText = string.Format(CultureInfo.InvariantCulture, "✓ {0:F1} MHz", liveBclkMhz);
                item.ShortSummary = string.Format(
                    CultureInfo.InvariantCulture,
                    "Active at {0:F1} MHz — PCIe and NVMe stay at 100 MHz.",
                    liveBclkMhz);
                item.ActionHint = "Save per-BCLK profiles so curves never mix across speeds.";
            }
            else if (hasAsyncEclk)
            {
                item.Status = AdvisorUnlockItem.StatusOpportunity;
                item.BadgeText = "★ Free Boost";
                item.ShortSummary = "External clock gen detected — safe +3-5% boost without touching PCIe.";
                item.ActionHint = "Try Asynchronous eCLK 102-104 MHz after baseline tune.";
            }
            else if (liveBclkMhz > 100.25)
            {
                item.Status = AdvisorUnlockItem.StatusWarning;
                item.BadgeText = "⚠ Sync BCLK";
                item.ShortSummary = "Sync clock board above 100 MHz — reset BCLK to protect NVMe.";
                item.ActionHint = "Return BCLK to 100.0 MHz; tune via Curve Optimizer instead.";
            }
            else
            {
                item.Status = AdvisorUnlockItem.StatusSafeInfo;
                item.BadgeText = "Sync 100 MHz";
                item.ShortSummary = "Sync clock board — keep BCLK at 100 MHz to protect NVMe.";
                item.ActionHint = "Board lacks external clock gen; use Curve Optimizer for gains.";
            }
            return item;
        }

        private static AdvisorUnlockItem BuildDdr5FabricUnlock(
            string vendor,
            string uclkMode,
            double mclkMhz,
            double uclkMhz,
            double fclkMhz,
            double vddcrSocV,
            int dimmCount,
            int ramSpeedMts,
            bool isDualRank,
            bool hasUclkPenalty,
            bool hasHighVsoc)
        {
            AdvisorUnlockItem item = new AdvisorUnlockItem();
            item.Id = UnlockIdDdr5Uclk;
            item.Title = "DDR5 1:1 UCLK & FCLK";
            item.BiosPath = ResolveExpoBiosPath(vendor);

            if (hasHighVsoc)
            {
                item.Status = AdvisorUnlockItem.StatusWarning;
                item.BadgeText = string.Format(CultureInfo.InvariantCulture, "⚠ VSOC {0:F2}V", vddcrSocV);
                item.ShortSummary = string.Format(
                    CultureInfo.InvariantCulture,
                    "VSOC is {0:F2}V (>1.28V) — cap at 1.25V for safer memory thermals.",
                    vddcrSocV);
                item.ActionHint = "Lower CPU SOC Voltage to 1.20-1.25V in BIOS.";
            }
            else if (hasUclkPenalty)
            {
                item.Status = AdvisorUnlockItem.StatusWarning;
                item.BadgeText = "⚠ 1:2 Penalty";
                item.ShortSummary = "Memory is in 1:2 gear — set 1:1 mode for lower latency.";
                item.ActionHint = "Set UCLK DIV1 MODE = UCLK=MEMCLK at DDR5-6000.";
            }
            else if (dimmCount >= 4 && ramSpeedMts >= 5600)
            {
                item.Status = AdvisorUnlockItem.StatusWarning;
                item.BadgeText = "⚠ 4-DIMM Load";
                item.ShortSummary = string.Format(
                    CultureInfo.InvariantCulture,
                    "4 sticks at {0} MT/s — drop to 5200-5400 if unstable.",
                    ramSpeedMts);
                item.ActionHint = "Keep EXPO on and manually lower DRAM speed to 5200-5400.";
            }
            else if (ramSpeedMts > 0 && ramSpeedMts <= 4800)
            {
                item.Status = AdvisorUnlockItem.StatusOpportunity;
                item.BadgeText = "★ Enable EXPO";
                item.ShortSummary = string.Format(
                    CultureInfo.InvariantCulture,
                    "RAM at stock {0} MT/s — enable EXPO before CPU tuning.",
                    ramSpeedMts);
                item.ActionHint = isDualRank
                    ? "Enable EXPO (5400-6000 MT/s for 2x32GB Dual-Rank)."
                    : "Enable EXPO 6000 MT/s (1:1) before undervolting.";
            }
            else if (string.Equals(uclkMode, "1:1", StringComparison.Ordinal))
            {
                item.Status = AdvisorUnlockItem.StatusActive;
                item.BadgeText = isDualRank ? "✓ 1:1 Dual-Rank" : "✓ 1:1 Optimal";
                if (isDualRank && ramSpeedMts >= 6000)
                {
                    item.ShortSummary = string.Format(
                        CultureInfo.InvariantCulture,
                        "Dual-Rank {0} MT/s in 1:1 — drop to 5600 if unstable.",
                        ramSpeedMts);
                }
                else if (fclkMhz >= 1600.0 && uclkMhz >= 1500.0)
                {
                    item.ShortSummary = string.Format(
                        CultureInfo.InvariantCulture,
                        "1:1 memory clock ({0:F0} MHz) and FCLK {1:F0} MHz — ideal latency.",
                        uclkMhz,
                        fclkMhz);
                }
                else
                {
                    item.ShortSummary = "1:1 UCLK=MEMCLK active — optimal AM5 memory latency.";
                }
                item.ActionHint = (vddcrSocV > 0.5)
                    ? string.Format(CultureInfo.InvariantCulture, "VSOC {0:F2}V is safely within AM5 daily limits.", vddcrSocV)
                    : "Keep VSOC at or below 1.25V for daily longevity.";
            }
            else if (isDualRank && ramSpeedMts >= 6000)
            {
                item.Status = AdvisorUnlockItem.StatusSafeInfo;
                item.BadgeText = "Dual-Rank";
                item.ShortSummary = string.Format(
                    CultureInfo.InvariantCulture,
                    "Dual-Rank {0} MT/s — drop to 5600 if memory stress fails.",
                    ramSpeedMts);
                item.ActionHint = "Confirm UCLK=MEMCLK (1:1) and keep VSOC <= 1.25V.";
            }
            else if (ramSpeedMts > 4800)
            {
                item.Status = AdvisorUnlockItem.StatusActive;
                item.BadgeText = string.Format(CultureInfo.InvariantCulture, "✓ {0} MT/s", ramSpeedMts);
                item.ShortSummary = string.Format(
                    CultureInfo.InvariantCulture,
                    "DDR5-{0} active — confirm 1:1 memory ratio and FCLK 2000 MHz.",
                    ramSpeedMts);
                item.ActionHint = "Verify UCLK DIV1 MODE = UCLK=MEMCLK in BIOS.";
            }
            else
            {
                item.Status = AdvisorUnlockItem.StatusSafeInfo;
                item.BadgeText = "Check 1:1";
                item.ShortSummary = "Target DDR5-6000 with 1:1 memory ratio and FCLK 2000 MHz.";
                item.ActionHint = isDualRank
                    ? "For 2x32GB Dual-Rank kits, target 5400-6000 MT/s at 1:1."
                    : "Enable EXPO and confirm UCLK=MEMCLK (1:1) in BIOS.";
            }
            return item;
        }

        private static AdvisorUnlockItem BuildX3dParkingUnlock(
            string vendor,
            bool isDualCcdX3d,
            bool vCacheProbed,
            bool vCacheRunning,
            bool? gameModeEnabled)
        {
            AdvisorUnlockItem item = new AdvisorUnlockItem();
            item.Id = UnlockIdX3dParking;
            item.Title = "Dual-CCD 3D V-Cache Parking";
            item.BiosPath = ResolveCppcBiosPath(vendor);

            if (!isDualCcdX3d)
            {
                item.Status = AdvisorUnlockItem.StatusSafeInfo;
                item.BadgeText = "1-CCD • N/A";
                item.ShortSummary = "Single-CCD chip — games never need cross-CCD core parking.";
                item.ActionHint = "No extra X3D core-parking setup needed on this CPU.";
                return item;
            }

            if (vCacheProbed && !vCacheRunning)
            {
                item.Status = AdvisorUnlockItem.StatusWarning;
                item.BadgeText = "⚠ Fix Parking";
                item.ShortSummary = "AMD 3D V-Cache service stopped — games may miss V-Cache cores.";
                item.ActionHint = "Install AMD Chipset Drivers and set BIOS CPPC = Driver.";
            }
            else if (vCacheProbed && gameModeEnabled.HasValue && !gameModeEnabled.Value)
            {
                item.Status = AdvisorUnlockItem.StatusWarning;
                item.BadgeText = "⚠ Game Mode Off";
                item.ShortSummary = "Windows Game Mode is off — turn on for V-Cache parking.";
                item.ActionHint = "Enable Windows Game Mode and set BIOS CPPC = Driver.";
            }
            else if (vCacheProbed && vCacheRunning)
            {
                item.Status = AdvisorUnlockItem.StatusActive;
                item.BadgeText = "✓ Active";
                item.ShortSummary = "3D V-Cache service running — confirm BIOS CPPC = Driver.";
                item.ActionHint = "Keep Windows Game Mode On and Xbox Game Bar enabled.";
            }
            else
            {
                item.Status = AdvisorUnlockItem.StatusOpportunity;
                item.BadgeText = "★ X3D Parking";
                item.ShortSummary = "Set BIOS CPPC = Driver so games stay on V-Cache cores.";
                item.ActionHint = "Requires AMD Chipset Driver and Windows Game Mode On.";
            }
            return item;
        }

        private static AdvisorUnlockItem BuildZen5CurveShaperUnlock(
            string vendor,
            BiosGuideInfo guide,
            bool csSupported,
            bool csHasNonZero)
        {
            AdvisorUnlockItem item = new AdvisorUnlockItem();
            item.Id = UnlockIdZen5CurveShaper;
            item.Title = "Zen 5 Curve Shaper";
            item.BiosPath = csSupported ? ResolveCurveShaperBiosPath(vendor) : (guide != null ? guide.CurveOptimizerPath : "Advanced -> AMD Overclocking -> PBO");

            if (csSupported && csHasNonZero)
            {
                item.Status = AdvisorUnlockItem.StatusActive;
                item.BadgeText = "✓ Active";
                item.ShortSummary = "Zen 5 Curve Shaper active — fine-tunes voltage by speed and temp.";
                item.ActionHint = "Recipe: Min/Low = 0, Med/High = -5 to -15, Max = 0 to +5.";
            }
            else if (csSupported)
            {
                item.Status = AdvisorUnlockItem.StatusOpportunity;
                item.BadgeText = "★ Zen 5 Ready";
                item.ShortSummary = "Zen 5 bonus: add Curve Shaper after CO for extra headroom.";
                item.ActionHint = "Recipe: Low = 0 (idle safe), High/Max Freq = -5 to -10.";
            }
            else
            {
                item.Status = AdvisorUnlockItem.StatusSafeInfo;
                item.BadgeText = "Zen 5 Only";
                item.ShortSummary = "Curve Shaper needs Ryzen 9000 — Curve Optimizer covers this CPU.";
                item.ActionHint = "Use per-core Curve Optimizer as your primary tuning lever.";
            }
            return item;
        }

        private static AdvisorUnlockItem BuildPboPowerUnlock(
            BiosGuideInfo guide,
            PboEnvelopeInfo pbo,
            double effMaxTempC,
            bool supportsFmaxBoost,
            int configuredPptW,
            bool hasThermalPptCap,
            int thermalCapW,
            bool thermalCapBypassed)
        {
            AdvisorUnlockItem item = new AdvisorUnlockItem();
            item.Id = UnlockIdPboPower;
            item.Title = "PBO Boost & Power Mode";
            item.BiosPath = guide != null ? guide.PboPath : "Advanced -> AMD Overclocking -> PBO";

            if (hasThermalPptCap && !thermalCapBypassed)
            {
                item.Status = AdvisorUnlockItem.StatusWarning;
                item.BadgeText = string.Format(CultureInfo.InvariantCulture, "⚠ {0}W Cap", thermalCapW);
                item.ShortSummary = string.Format(
                    CultureInfo.InvariantCulture,
                    "Power capped at {0}W from stress heat — unlock Auto for speed.",
                    thermalCapW);
                item.ActionHint = "Click Unlock Auto on My Curve to restore full motherboard power.";
            }
            else if (hasThermalPptCap && thermalCapBypassed)
            {
                item.Status = AdvisorUnlockItem.StatusActive;
                item.BadgeText = "✓ Auto PPT";
                item.ShortSummary = string.Format(
                    CultureInfo.InvariantCulture,
                    "Full motherboard power active ({0}W stress cap safely bypassed).",
                    thermalCapW);
                item.ActionHint = string.Format(
                    CultureInfo.InvariantCulture,
                    "Thermal cap ({0:F0}C) still protects your CPU automatically.",
                    effMaxTempC > 0.0 ? effMaxTempC : 92.0);
            }
            else if (!supportsFmaxBoost)
            {
                item.Status = AdvisorUnlockItem.StatusSafeInfo;
                item.BadgeText = "Locked FMax";
                item.ShortSummary = "7000X3D locks +200 MHz boost — use Motherboard limits plus CO.";
                item.ActionHint = "Keep Boost Override Auto; Curve Optimizer unlocks peak boost.";
            }
            else if (configuredPptW > 0 || (pbo != null && !string.IsNullOrEmpty(pbo.Mode) && !string.Equals(pbo.Mode, "BIOS_Current", StringComparison.OrdinalIgnoreCase)))
            {
                item.Status = AdvisorUnlockItem.StatusActive;
                item.BadgeText = "✓ +200 Ready";
                item.ShortSummary = "Supports PBO +200 MHz boost with full motherboard power limits.";
                item.ActionHint = "PBO Limits = Motherboard, Max Boost = +200 MHz.";
            }
            else
            {
                item.Status = AdvisorUnlockItem.StatusOpportunity;
                item.BadgeText = "★ +200 MHz";
                item.ShortSummary = "Enable PBO +200 MHz boost in BIOS for free peak clocks.";
                item.ActionHint = "Set PBO Limits = Motherboard and Max Boost = +200 MHz.";
            }
            return item;
        }

        private static void BuildOnboardingSteps(
            HardwareAdvisorReport report,
            string vendor,
            UndervoltyState state,
            int configuredPptW,
            int fusedPptW,
            bool? hasNonZeroInitialCo)
        {
            // Step 1: RAM / EXPO
            OnboardingChecklistStep s1 = new OnboardingChecklistStep();
            s1.StepNumber = 1;
            s1.Id = StepIdRamExpo;
            s1.Title = "Enable EXPO / RAM Speed";
            s1.BreadcrumbPills = ResolveExpoBreadcrumbs(vendor);
            if (report.DimmCount >= 4)
            {
                s1.TargetValuePill = "EXPO • 5200-5400";
                s1.WhyShort = "Stabilize 4 sticks before tuning CPU voltage.";
            }
            else if (report.IsDualRankRam)
            {
                s1.TargetValuePill = "EXPO • 5400-6000";
                s1.WhyShort = "Set daily Dual-Rank speed before tuning CPU.";
            }
            else
            {
                s1.TargetValuePill = "EXPO • 6000 (1:1)";
                s1.WhyShort = "Set final RAM speed before tuning CPU.";
            }

            if (report.HasUclkPenalty)
            {
                s1.LiveVerifyStatus = OnboardingChecklistStep.VerifyActionNeeded;
                s1.LiveVerifyText = "1:2 gear — set 1:1";
            }
            else if (report.HasHighVsoc)
            {
                s1.LiveVerifyStatus = OnboardingChecklistStep.VerifyActionNeeded;
                s1.LiveVerifyText = string.Format(CultureInfo.InvariantCulture, "VSOC {0:F2}V — cap 1.25V", report.VddcrSocV);
            }
            else if (report.DimmCount >= 4 && report.RamSpeedMts >= 5600)
            {
                s1.LiveVerifyStatus = OnboardingChecklistStep.VerifyActionNeeded;
                s1.LiveVerifyText = string.Format(CultureInfo.InvariantCulture, "4-DIMM @ {0} — lower", report.RamSpeedMts);
            }
            else if (report.RamSpeedMts > 0 && report.RamSpeedMts <= 4800)
            {
                s1.LiveVerifyStatus = OnboardingChecklistStep.VerifyActionNeeded;
                s1.LiveVerifyText = string.Format(CultureInfo.InvariantCulture, "Stock {0} — set EXPO", report.RamSpeedMts);
            }
            else if (string.Equals(report.UclkMode, "1:1", StringComparison.Ordinal))
            {
                s1.LiveVerifyStatus = OnboardingChecklistStep.VerifyVerified;
                s1.LiveVerifyText = report.RamSpeedMts > 0
                    ? string.Format(CultureInfo.InvariantCulture, "✓ {0} MT/s • 1:1", report.RamSpeedMts)
                    : "✓ 1:1 Active";
            }
            else if (report.RamSpeedMts > 4800)
            {
                s1.LiveVerifyStatus = OnboardingChecklistStep.VerifyVerified;
                s1.LiveVerifyText = string.Format(CultureInfo.InvariantCulture, "✓ {0} MT/s", report.RamSpeedMts);
            }
            else
            {
                s1.LiveVerifyStatus = OnboardingChecklistStep.VerifyInfo;
                s1.LiveVerifyText = "Set in BIOS";
            }
            report.OnboardingSteps.Add(s1);

            // Step 2: PBO & Boost (omits +200 MHz on locked 7000X3D!)
            OnboardingChecklistStep s2 = new OnboardingChecklistStep();
            s2.StepNumber = 2;
            s2.Id = StepIdPboBoost;
            s2.Title = report.SupportsFmaxBoostOverride ? "Enable PBO & Boost" : "Enable PBO (Motherboard)";
            s2.BreadcrumbPills = ResolvePboBreadcrumbs(vendor);
            if (report.SupportsFmaxBoostOverride)
            {
                s2.TargetValuePill = "Enabled • +200 MHz";
                s2.WhyShort = "Unlocks full boost headroom before undervolting.";
            }
            else
            {
                s2.TargetValuePill = "Motherboard Limits";
                s2.WhyShort = "7000X3D locks boost; board limits maximize clocks.";
            }

            if (report.HasThermalPptCap && !report.ThermalPptCapBypassed)
            {
                s2.LiveVerifyStatus = OnboardingChecklistStep.VerifyActionNeeded;
                s2.LiveVerifyText = string.Format(CultureInfo.InvariantCulture, "{0}W cap — unlock Auto", report.ThermalPptCapW);
            }
            else if (configuredPptW > 0 && fusedPptW > 0 && configuredPptW > fusedPptW)
            {
                s2.LiveVerifyStatus = OnboardingChecklistStep.VerifyVerified;
                s2.LiveVerifyText = string.Format(CultureInfo.InvariantCulture, "✓ PBO ({0}W)", configuredPptW);
            }
            else if (state != null && state.HasState && string.Equals(state.Status, "COMPLETED", StringComparison.OrdinalIgnoreCase))
            {
                s2.LiveVerifyStatus = OnboardingChecklistStep.VerifyVerified;
                s2.LiveVerifyText = "✓ PBO Ready";
            }
            else
            {
                s2.LiveVerifyStatus = OnboardingChecklistStep.VerifyInfo;
                s2.LiveVerifyText = report.SupportsFmaxBoostOverride ? "Set in BIOS" : "Auto Boost";
            }
            report.OnboardingSteps.Add(s2);

            // Step 3: Reset BIOS Curve Optimizer to 0 (live verified from SMU HasNonZeroInitialCo)
            OnboardingChecklistStep s3 = new OnboardingChecklistStep();
            s3.StepNumber = 3;
            s3.Id = StepIdResetCo;
            s3.Title = "Reset Curve Optimizer to 0";
            s3.BreadcrumbPills = ResolveCoBreadcrumbs(vendor);
            s3.TargetValuePill = "Disabled / 0";
            s3.WhyShort = "Starts clean so Undervolty tests every core accurately.";
            if (hasNonZeroInitialCo.HasValue && hasNonZeroInitialCo.Value)
            {
                s3.LiveVerifyStatus = OnboardingChecklistStep.VerifyActionNeeded;
                s3.LiveVerifyText = "Non-zero CO — reset";
            }
            else if (hasNonZeroInitialCo.HasValue && !hasNonZeroInitialCo.Value)
            {
                s3.LiveVerifyStatus = OnboardingChecklistStep.VerifyVerified;
                s3.LiveVerifyText = "✓ Verified CO = 0";
            }
            else
            {
                s3.LiveVerifyStatus = OnboardingChecklistStep.VerifyInfo;
                s3.LiveVerifyText = "Keep CO = 0";
            }
            report.OnboardingSteps.Add(s3);

            // Step 4: Dual-CCD X3D ONLY (9950X3D / 7950X3D / 9900X3D / 7900X3D)
            if (report.IsDualCcdX3d)
            {
                OnboardingChecklistStep s4 = new OnboardingChecklistStep();
                s4.StepNumber = 4;
                s4.Id = StepIdCppcDriver;
                s4.Title = "3D V-Cache Game Parking";
                s4.BreadcrumbPills = ResolveCppcBreadcrumbs(vendor);
                s4.TargetValuePill = "Driver";
                s4.WhyShort = "Keeps games on fast 3D V-Cache cores.";

                if (report.VCacheServiceProbed && !report.VCacheServiceRunning)
                {
                    s4.LiveVerifyStatus = OnboardingChecklistStep.VerifyActionNeeded;
                    s4.LiveVerifyText = "Install Chipset Driver";
                }
                else if (report.VCacheServiceProbed && report.WindowsGameModeEnabled.HasValue && !report.WindowsGameModeEnabled.Value)
                {
                    s4.LiveVerifyStatus = OnboardingChecklistStep.VerifyActionNeeded;
                    s4.LiveVerifyText = "Enable Game Mode";
                }
                else if (report.VCacheServiceProbed && report.VCacheServiceRunning)
                {
                    s4.LiveVerifyStatus = OnboardingChecklistStep.VerifyVerified;
                    s4.LiveVerifyText = "✓ V-Cache Active";
                }
                else
                {
                    s4.LiveVerifyStatus = OnboardingChecklistStep.VerifyInfo;
                    s4.LiveVerifyText = "Set in BIOS";
                }
                report.OnboardingSteps.Add(s4);
            }
        }

        private static string[] ResolveExpoBreadcrumbs(string vendor)
        {
            if (vendor == "ASUS") return new string[] { "Ai Tweaker", "Ai Overclock Tuner" };
            if (vendor == "MSI") return new string[] { "OC", "EXPO / A-XMP" };
            if (vendor == "Gigabyte") return new string[] { "Tweaker", "Extreme Memory Profile" };
            if (vendor == "ASRock") return new string[] { "OC Tweaker", "DRAM Profile" };
            return new string[] { "BIOS Memory", "EXPO / XMP" };
        }

        private static string[] ResolvePboBreadcrumbs(string vendor)
        {
            if (vendor == "ASUS") return new string[] { "Ai Tweaker", "Precision Boost Overdrive" };
            if (vendor == "MSI") return new string[] { "OC", "AMD Overclocking", "PBO" };
            if (vendor == "Gigabyte") return new string[] { "Tweaker", "AMD Overclocking", "PBO" };
            if (vendor == "ASRock") return new string[] { "OC Tweaker", "AMD Overclocking", "PBO" };
            return new string[] { "Advanced", "AMD Overclocking", "PBO" };
        }

        private static string[] ResolveCoBreadcrumbs(string vendor)
        {
            if (vendor == "ASUS") return new string[] { "Ai Tweaker", "PBO", "Curve Optimizer" };
            if (vendor == "MSI") return new string[] { "OC", "AMD Overclocking", "Curve Optimizer" };
            if (vendor == "Gigabyte") return new string[] { "Tweaker", "AMD Overclocking", "Curve Optimizer" };
            if (vendor == "ASRock") return new string[] { "OC Tweaker", "AMD Overclocking", "Curve Optimizer" };
            return new string[] { "Advanced", "PBO", "Curve Optimizer" };
        }

        private static string[] ResolveCppcBreadcrumbs(string vendor)
        {
            if (vendor == "ASUS") return new string[] { "Advanced", "AMD CBS", "SMU", "CPPC Preferred Cores" };
            if (vendor == "MSI") return new string[] { "OC", "AMD CBS", "SMU", "CPPC Preferred Cores" };
            if (vendor == "Gigabyte") return new string[] { "Settings", "AMD CBS", "SMU", "CPPC Preferred Cores" };
            if (vendor == "ASRock") return new string[] { "Advanced", "AMD CBS", "SMU", "CPPC Preferred Cores" };
            return new string[] { "Advanced", "AMD CBS", "SMU", "CPPC Preferred Cores" };
        }

        private static string ResolveEclkBiosPath(string vendor)
        {
            if (vendor == "ASUS") return "Ai Tweaker -> eCLK Mode (Asynchronous) -> BCLK2 Frequency";
            if (vendor == "MSI") return "OC -> External Clock Gen -> CPU Base Clock (BCLK2)";
            if (vendor == "Gigabyte") return "Tweaker -> CPU Clock Control (Async External Clock)";
            if (vendor == "ASRock") return "OC Tweaker -> External Clock Generator -> BCLK2";
            return "BIOS Overclocking -> External Clock Generator (Async eCLK / BCLK2)";
        }

        private static string ResolveExpoBiosPath(string vendor)
        {
            if (vendor == "ASUS") return "Ai Tweaker -> Ai Overclock Tuner (EXPO) & UCLK DIV1 MODE";
            if (vendor == "MSI") return "OC -> EXPO / A-XMP & UCLK DIV1 MODE (UCLK=MEMCLK)";
            if (vendor == "Gigabyte") return "Tweaker -> Extreme Memory Profile & UCLK DIV1 MODE";
            if (vendor == "ASRock") return "OC Tweaker -> DRAM Profile Configuration & UCLK=MEMCLK";
            return "BIOS Memory -> EXPO / XMP & UCLK DIV1 MODE (UCLK=MEMCLK)";
        }

        private static string ResolveCppcBiosPath(string vendor)
        {
            if (vendor == "MSI") return "OC -> AMD CBS -> SMU Common Options -> CPPC Dynamic Preferred Cores = Driver";
            if (vendor == "Gigabyte") return "Settings -> AMD CBS -> SMU Common Options -> CPPC Dynamic Preferred Cores = Driver";
            return "Advanced -> AMD CBS -> SMU Common Options -> CPPC Dynamic Preferred Cores = Driver";
        }

        private static string ResolveCurveShaperBiosPath(string vendor)
        {
            if (vendor == "ASUS") return "Ai Tweaker -> Precision Boost Overdrive -> Curve Shaper";
            if (vendor == "MSI") return "OC -> AMD Overclocking -> PBO -> Curve Shaper";
            if (vendor == "Gigabyte") return "Tweaker -> AMD Overclocking -> PBO -> Curve Shaper";
            if (vendor == "ASRock") return "OC Tweaker -> AMD Overclocking -> PBO -> Curve Shaper";
            return "Advanced -> AMD Overclocking -> PBO -> Curve Shaper";
        }

        private static string ExtractShortCpuTag(string cpuName)
        {
            if (!string.IsNullOrEmpty(cpuName))
            {
                Match m = CpuModelTagRegex.Match(cpuName);
                if (m.Success)
                {
                    return m.Groups[1].Value.ToUpperInvariant();
                }
            }
            return "AM5";
        }

        private static string ClampUtf8Bytes(string input, int maxBytes)
        {
            if (string.IsNullOrEmpty(input))
            {
                return string.Empty;
            }
            if (Encoding.UTF8.GetByteCount(input) <= maxBytes)
            {
                return input;
            }
            char[] chars = input.ToCharArray();
            StringBuilder sb = new StringBuilder(chars.Length);
            int bytes = 0;
            for (int i = 0; i < chars.Length; i++)
            {
                int charBytes = Encoding.UTF8.GetByteCount(chars, i, 1);
                if (bytes + charBytes > maxBytes)
                {
                    break;
                }
                sb.Append(chars[i]);
                bytes += charBytes;
            }
            return sb.ToString();
        }
    }
}
