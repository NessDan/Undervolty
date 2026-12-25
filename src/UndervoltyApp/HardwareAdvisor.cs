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
        public const string UnlockIdBiosCoNonZero = "bios_co_nonzero";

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
            return BuildReport(snap, prefs, allowLive, null, false, false, null);
        }

        public static HardwareAdvisorReport BuildReport(AppSnapshot snap, UiPreferences prefs, bool allowLiveOsProbes)
        {
            return BuildReport(snap, prefs, allowLiveOsProbes, null, false, false, null);
        }

        public static HardwareAdvisorReport BuildReport(
            AppSnapshot snap,
            UiPreferences prefs,
            bool allowLiveOsProbes,
            bool? mockVcacheProbed,
            bool mockVcacheInstalled,
            bool mockVcacheRunning,
            bool? mockGameModeEnabled)
        {
            HardwareAdvisorReport report = new HardwareAdvisorReport();
            UndervoltyState state = (snap != null && snap.State != null) ? snap.State : new UndervoltyState();
            CpuIdentity live = (snap != null && snap.LiveCpu != null) ? snap.LiveCpu : new CpuIdentity();
            bool cpuMismatch = (snap != null && state.HasState && snap.CpuMatch != null && !snap.CpuMatch.Matches);
            HardwareInfo rawHw = state.Hardware ?? new HardwareInfo();
            HardwareInfo hw;
            PboEnvelopeInfo pbo;
            if (cpuMismatch)
            {
                hw = new HardwareInfo();
                hw.CpuName = string.Empty;
                hw.CodeName = string.Empty;
                hw.MbVendor = string.IsNullOrEmpty(live.MbVendor) ? rawHw.MbVendor : live.MbVendor;
                hw.MbName = string.IsNullOrEmpty(live.MbName) ? rawHw.MbName : live.MbName;
                hw.EffectiveMaxTempC = live.IsX3d ? 90.0 : 92.0;
                pbo = new PboEnvelopeInfo();
            }
            else
            {
                hw = rawHw;
                pbo = state.PboEnvelope ?? new PboEnvelopeInfo();
            }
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
            bool hasHighVsoc = vddcrSocV > 1.265;
            bool? expoActive = hw.ExpoActive.HasValue ? hw.ExpoActive : live.ExpoActive;

            bool csSupported = hw.CurveShaperSupported || live.CurveShaperSupported || isZen5;
            bool csHasNonZero = hw.CurveShaperHasNonZero || live.CurveShaperHasNonZero;

            bool? hasNonZeroInitialCo = hw.HasNonZeroInitialCo.HasValue
                ? hw.HasNonZeroInitialCo
                : live.HasNonZeroInitialCo;

            int configuredPptW = hw.ConfiguredPowerLimitW > 0 ? hw.ConfiguredPowerLimitW : live.ConfiguredPowerLimitW;
            int fusedPptW = hw.FusedPowerLimitW > 0 ? hw.FusedPowerLimitW : live.FusedPowerLimitW;
            int liveFmaxMhz = cpuMismatch
                ? live.InitialFmaxMhz
                : (hw.InitialFmaxMhz > 0
                    ? hw.InitialFmaxMhz
                    : ((pbo != null && pbo.FmaxMhz.HasValue && pbo.FmaxMhz.Value > 0) ? pbo.FmaxMhz.Value : live.InitialFmaxMhz));
            int stockFmaxCeilingMhz;
            bool pboFmaxBoosted = IsPboFmaxBoostOverrideActive(cpuName, supportsFmaxBoost, liveFmaxMhz, out stockFmaxCeilingMhz);

            int thermalCapW;
            bool hasThermalPptCap = TryParseThermalSteppedPptW(pbo.Mode, pbo.Ppt, out thermalCapW);
            bool thermalCapBypassed = hasThermalPptCap && effPrefs.IgnoreThermalPptCapOnApply;
            bool stateCompleted = !cpuMismatch && state != null && state.HasState &&
                string.Equals(state.Status, "COMPLETED", StringComparison.OrdinalIgnoreCase);

            // 3. Optional live OS check for Dual-CCD 3D V-Cache parking
            bool vCacheProbed = false;
            bool vCacheInstalled = false;
            bool vCacheRunning = false;
            bool? gameModeEnabled = null;
            if (isDualCcdX3d)
            {
                if (mockVcacheProbed.HasValue)
                {
                    vCacheProbed = mockVcacheProbed.Value;
                    if (vCacheProbed)
                    {
                        vCacheInstalled = mockVcacheInstalled || mockVcacheRunning;
                        vCacheRunning = mockVcacheRunning;
                        gameModeEnabled = mockGameModeEnabled;
                    }
                }
                else if (allowLiveOsProbes)
                {
                    vCacheProbed = true;
                    ProbeVCacheParkingLive(out vCacheInstalled, out vCacheRunning, out gameModeEnabled);
                }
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

            string biosEntryKey;
            string biosAdvHint;
            string biosSaveKey;
            ResolveBiosEntryHelpers(vendor, out biosEntryKey, out biosAdvHint, out biosSaveKey);
            report.BiosEntryKey = biosEntryKey;
            report.BiosAdvancedHint = biosAdvHint;
            report.BiosSaveKey = biosSaveKey;

            // 4. Build Applicable AM5 Performance Unlocks (Blissful Ignorance filtering)
            if (hasAsyncEclk)
            {
                report.Unlocks.Add(BuildAsyncEclkUnlock(vendor, isEclkActive, liveBclk));
            }
            report.Unlocks.Add(BuildDdr5FabricUnlock(vendor, uclkMode, vddcrSocV, dimmCount, ramSpeedMts, isDualRank, expoActive, hasUclkPenalty, hasHighVsoc));
            if (isDualCcdX3d)
            {
                report.Unlocks.Add(BuildX3dParkingUnlock(vendor, vCacheProbed, vCacheInstalled, vCacheRunning, gameModeEnabled));
            }
            if (isZen5)
            {
                report.Unlocks.Add(BuildZen5CurveShaperUnlock(vendor, csHasNonZero));
            }
            report.Unlocks.Add(BuildPboPowerUnlock(guide, pbo, hw.EffectiveMaxTempC, supportsFmaxBoost, configuredPptW, fusedPptW, pboFmaxBoosted, liveFmaxMhz, stateCompleted, hasThermalPptCap, thermalCapW, thermalCapBypassed));
            if (!stateCompleted && hasNonZeroInitialCo.HasValue && hasNonZeroInitialCo.Value)
            {
                report.Unlocks.Add(BuildBiosCoNonZeroUnlock(guide));
            }

            // 5. Build Board- & CPU-Specific Pre-Flight BIOS Onboarding Checklist (3-4 steps)
            BuildOnboardingSteps(
                report,
                vendor,
                stateCompleted,
                expoActive,
                configuredPptW,
                fusedPptW,
                pboFmaxBoosted,
                liveFmaxMhz,
                stockFmaxCeilingMhz,
                hasNonZeroInitialCo);

            // 6. Compute readiness summary, NeedsBiosChange counts & default offline Pocket-Card QR payload
            int readyCount = 0;
            int actionCount = 0;
            int needsBiosCount = 0;
            for (int i = 0; i < report.OnboardingSteps.Count; i++)
            {
                OnboardingChecklistStep stepItem = report.OnboardingSteps[i];
                if (stepItem.NeedsBiosChange)
                {
                    needsBiosCount++;
                }
                string st = stepItem.LiveVerifyStatus;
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
            report.NeedsBiosChangeCount = needsBiosCount;
            report.NeedsAnyBiosChange = (needsBiosCount > 0);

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
            report.WatchdogBiosPath = ResolveWatchdogTimerBiosPath(vendor);
            report.WatchdogTimerTip = "Optional unattended crash-recovery tip: enable Core Watchdog Timer (~1.3s-2.7s) & DF Watchdog Timer Interval in BIOS AMD CBS so hard hangs auto-reboot into Undervolty-Resume.";
            return report;
        }

        public static string ResolveWatchdogTimerBiosPath(string vendor)
        {
            if (string.Equals(vendor, "ASUS", StringComparison.OrdinalIgnoreCase))
            {
                return "Advanced -> AMD CBS -> CPU Common Options -> Core Watchdog Timer Enable (and DF Common Options -> DF Watchdog Timer Interval)";
            }
            if (string.Equals(vendor, "MSI", StringComparison.OrdinalIgnoreCase))
            {
                return "OC -> Advanced CPU Configuration -> AMD CBS -> CPU Common Options -> Core Watchdog Timer Enable (and DF Common Options -> DF Watchdog Timer Interval)";
            }
            if (string.Equals(vendor, "Gigabyte", StringComparison.OrdinalIgnoreCase))
            {
                return "Settings -> AMD CBS -> CPU Common Options -> Core Watchdog Timer Enable (and DF Common Options -> DF Watchdog Timer Interval)";
            }
            if (string.Equals(vendor, "ASRock", StringComparison.OrdinalIgnoreCase))
            {
                return "Advanced -> AMD CBS -> CPU Common Options -> Core Watchdog Timer Enable (and DF Common Options -> DF Watchdog Timer Interval)";
            }
            return "Advanced -> AMD CBS -> CPU Common Options -> Core Watchdog Timer Enable (and DF Common Options -> DF Watchdog Timer Interval)";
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

        public static bool TryGetStockFusedFmaxCeilingMhz(string cpuName, out int stockCeilingMhz)
        {
            stockCeilingMhz = 0;
            if (string.IsNullOrEmpty(cpuName))
            {
                return false;
            }
            Match m = CpuModelTagRegex.Match(cpuName);
            if (!m.Success)
            {
                return false;
            }
            string tag = m.Groups[1].Value.ToUpperInvariant();
            switch (tag)
            {
                case "9950X3D":
                case "9950X":
                    stockCeilingMhz = 5750;
                    return true;
                case "9900X":
                    stockCeilingMhz = 5650;
                    return true;
                case "9900X3D":
                case "9700X":
                case "7700X":
                    stockCeilingMhz = 5550;
                    return true;
                case "9600X":
                case "7600X":
                    stockCeilingMhz = 5450;
                    return true;
                case "9800X3D":
                case "9600":
                    stockCeilingMhz = 5250;
                    return true;
                case "9500F":
                case "7500F":
                case "8700F":
                case "8600G":
                case "8500G":
                    stockCeilingMhz = 5050;
                    return true;
                case "7950X":
                    stockCeilingMhz = 5850;
                    return true;
                case "7900X":
                    stockCeilingMhz = 5700;
                    return true;
                case "7900":
                    stockCeilingMhz = 5500;
                    return true;
                case "7700":
                    stockCeilingMhz = 5350;
                    return true;
                case "7600":
                case "8700G":
                    stockCeilingMhz = 5150;
                    return true;
                case "8300G":
                    stockCeilingMhz = 4950;
                    return true;
                case "8400F":
                    stockCeilingMhz = 4750;
                    return true;
                default:
                    return false;
            }
        }

        public static bool IsPboFmaxBoostOverrideActive(string cpuName, bool supportsFmaxBoost, int fmaxMhz, out int stockCeilingMhz)
        {
            stockCeilingMhz = 0;
            if (!supportsFmaxBoost || fmaxMhz <= 0)
            {
                return false;
            }
            if (!TryGetStockFusedFmaxCeilingMhz(cpuName, out stockCeilingMhz) || stockCeilingMhz <= 0)
            {
                return false;
            }
            return fmaxMhz >= (stockCeilingMhz + 75);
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

        public static string BuildAnywhereBiosSetupQrUrl(HardwareAdvisorReport report)
        {
            const string baseUrl = "https://undervolty-api.undervolty.workers.dev/b";
            string vendorName = (report != null && !string.IsNullOrEmpty(report.MbVendor)) ? report.MbVendor : string.Empty;
            string vCode = StateService.NormalizeBiosVendorCode(vendorName);
            if (string.Equals(vCode, "X", StringComparison.Ordinal))
            {
                vCode = "A";
            }

            string cpuTag = ExtractShortCpuTag(report != null ? report.CpuName : string.Empty);
            StringBuilder url = new StringBuilder(96);
            url.Append(baseUrl);
            url.Append("?v=");
            url.Append(vCode);
            if (!string.IsNullOrEmpty(cpuTag) && !string.Equals(cpuTag, "AM5", StringComparison.OrdinalIgnoreCase))
            {
                url.Append("&cpu=");
                url.Append(Uri.EscapeDataString(cpuTag));
            }
            url.Append("&m=setup");
            if (report != null && report.DimmCount >= 4)
            {
                url.Append("&d=4");
            }
            if (report != null && !report.SupportsFmaxBoostOverride)
            {
                url.Append("&fmax=0");
            }
            if (report != null && report.IsDualCcdX3d)
            {
                url.Append("&x3d=2");
            }

            string result = url.ToString();
            if (Encoding.UTF8.GetByteCount(result) <= 130)
            {
                return result;
            }
            return string.Format(CultureInfo.InvariantCulture, "{0}?v={1}&m=setup", baseUrl, vCode);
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
                        if (val == null)
                        {
                            val = key.GetValue("AllowAutoGameMode");
                        }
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
            bool cpuMismatch = (snap.State.HasState && snap.CpuMatch != null && !snap.CpuMatch.Matches);

            // Only query host Windows services/registry if the snapshot CPU matches this actual host CPU
            CpuIdentity hostCpu = StateService.GetLiveCpuIdentity();
            if (hostCpu == null || string.IsNullOrEmpty(hostCpu.CpuName))
            {
                return false;
            }
            string snapCpuName = (!cpuMismatch && snap.State.Hardware != null && !string.IsNullOrEmpty(snap.State.Hardware.CpuName) &&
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

        public static void ResolveBiosEntryHelpers(string vendor, out string entryKey, out string advancedHint, out string saveKey)
        {
            saveKey = "F10";
            if (string.Equals(vendor, "ASUS", StringComparison.OrdinalIgnoreCase))
            {
                entryKey = "Del or F2";
                advancedHint = "Press F7 for Advanced Mode";
                return;
            }
            if (string.Equals(vendor, "MSI", StringComparison.OrdinalIgnoreCase))
            {
                entryKey = "Del";
                advancedHint = "Press F7 for Advanced Mode";
                return;
            }
            if (string.Equals(vendor, "Gigabyte", StringComparison.OrdinalIgnoreCase))
            {
                entryKey = "Del";
                advancedHint = string.Empty;
                return;
            }
            if (string.Equals(vendor, "ASRock", StringComparison.OrdinalIgnoreCase))
            {
                entryKey = "F2";
                advancedHint = string.Empty;
                return;
            }
            entryKey = "Del or F2";
            advancedHint = string.Empty;
        }

        private static AdvisorUnlockItem BuildAsyncEclkUnlock(
            string vendor,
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
                item.IsActionable = false;
                item.BadgeText = string.Format(CultureInfo.InvariantCulture, "✓ {0:F1} MHz", liveBclkMhz);
                item.ShortSummary = string.Format(
                    CultureInfo.InvariantCulture,
                    "Active at {0:F1} MHz; storage stays safe.",
                    liveBclkMhz);
                item.ActionHint = "Save separate profiles for each clock speed.";
            }
            else
            {
                item.Status = AdvisorUnlockItem.StatusOpportunity;
                item.IsActionable = true;
                item.BadgeText = "★ Free Boost";
                item.ShortSummary = "External clock chip enables safe +3-5% boost.";
                item.ActionHint = "Try Async eCLK 102-104 MHz after tuning.";
            }
            return item;
        }

        private static AdvisorUnlockItem BuildDdr5FabricUnlock(
            string vendor,
            string uclkMode,
            double vddcrSocV,
            int dimmCount,
            int ramSpeedMts,
            bool isDualRank,
            bool? expoActive,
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
                item.IsActionable = true;
                item.BadgeText = string.Format(CultureInfo.InvariantCulture, "⚠ VSOC {0:F2}V", vddcrSocV);
                item.ShortSummary = string.Format(
                    CultureInfo.InvariantCulture,
                    "Memory voltage is high ({0:F2}V); cap at 1.25V.",
                    vddcrSocV);
                item.ActionHint = "Lower CPU SOC Voltage to 1.20-1.25V in BIOS.";
            }
            else if (hasUclkPenalty)
            {
                item.Status = AdvisorUnlockItem.StatusWarning;
                item.IsActionable = true;
                item.BadgeText = "⚠ 1:2 Slow Mode";
                item.ShortSummary = "Memory runs in slow 1:2 mode; hurts gaming.";
                item.ActionHint = "Switch to 1:1 mode at 6000 in BIOS.";
            }
            else if (dimmCount >= 4 && ramSpeedMts >= 5600)
            {
                item.Status = AdvisorUnlockItem.StatusWarning;
                item.IsActionable = true;
                item.BadgeText = "⚠ 4-Stick Load";
                item.ShortSummary = string.Format(
                    CultureInfo.InvariantCulture,
                    "4 sticks at {0} can cause crashes.",
                    ramSpeedMts);
                item.ActionHint = "Lower RAM speed to 5200-5400 if unstable.";
            }
            else if ((ramSpeedMts > 0 && ramSpeedMts <= 4800) || (expoActive.HasValue && !expoActive.Value && ramSpeedMts <= 4800))
            {
                item.Status = AdvisorUnlockItem.StatusWarning;
                item.IsActionable = true;
                item.BadgeText = "⚠ Turn On EXPO";
                item.ShortSummary = ramSpeedMts > 0
                    ? string.Format(CultureInfo.InvariantCulture, "RAM stuck at slow {0}; turn on EXPO.", ramSpeedMts)
                    : "RAM at slow stock speed; turn on EXPO.";
                item.ActionHint = isDualRank
                    ? "Turn on EXPO (5400-6000) in BIOS first."
                    : "Turn on EXPO in BIOS for free speed.";
            }
            else if (string.Equals(uclkMode, "1:1", StringComparison.Ordinal))
            {
                item.Status = AdvisorUnlockItem.StatusActive;
                item.IsActionable = false;
                item.BadgeText = isDualRank ? "✓ 1:1 Dual-Rank" : "✓ 1:1 Fast";
                item.ShortSummary = ramSpeedMts > 0
                    ? string.Format(CultureInfo.InvariantCulture, "Running fast at {0} in ideal 1:1 mode.", ramSpeedMts)
                    : "Memory running fast in ideal 1:1 mode.";
                if (vddcrSocV > 1.245 && vddcrSocV <= 1.265)
                {
                    item.ActionHint = string.Format(
                        CultureInfo.InvariantCulture,
                        "Safe ({0:F2}V); 1.18-1.22V saves ~5W if IMC passes.",
                        vddcrSocV);
                }
                else if (vddcrSocV > 0.5 && vddcrSocV <= 1.245)
                {
                    item.ActionHint = string.Format(
                        CultureInfo.InvariantCulture,
                        "VSOC {0:F2}V is in the cool 1.18-1.24V sweet spot.",
                        vddcrSocV);
                }
                else
                {
                    item.ActionHint = "Already optimal; no BIOS memory change needed.";
                }
            }
            else if (isDualRank && ramSpeedMts >= 6000)
            {
                item.Status = AdvisorUnlockItem.StatusSafeInfo;
                item.IsActionable = false;
                item.BadgeText = "Dual-Rank";
                item.ShortSummary = string.Format(
                    CultureInfo.InvariantCulture,
                    "Dual-Rank {0} active; lower to 5600 if unstable.",
                    ramSpeedMts);
                item.ActionHint = "Confirm 1:1 mode and keep SOC <= 1.25V.";
            }
            else if (ramSpeedMts > 4800 || (expoActive.HasValue && expoActive.Value))
            {
                item.Status = AdvisorUnlockItem.StatusActive;
                item.IsActionable = false;
                item.BadgeText = ramSpeedMts > 0
                    ? string.Format(CultureInfo.InvariantCulture, "✓ {0} MT/s", ramSpeedMts)
                    : "✓ EXPO Active";
                item.ShortSummary = ramSpeedMts > 0
                    ? string.Format(CultureInfo.InvariantCulture, "Fast {0} RAM active and ready to tune.", ramSpeedMts)
                    : "Fast EXPO memory active and ready to tune.";
                item.ActionHint = "No changes needed unless stability tests fail.";
            }
            else
            {
                item.Status = AdvisorUnlockItem.StatusSafeInfo;
                item.IsActionable = false;
                item.BadgeText = "Check EXPO";
                item.ShortSummary = "Turn on EXPO in BIOS for full speed.";
                item.ActionHint = "Target 6000 in 1:1 mode before tuning.";
            }
            return item;
        }

        private static AdvisorUnlockItem BuildX3dParkingUnlock(
            string vendor,
            bool vCacheProbed,
            bool vCacheInstalled,
            bool vCacheRunning,
            bool? gameModeEnabled)
        {
            AdvisorUnlockItem item = new AdvisorUnlockItem();
            item.Id = UnlockIdX3dParking;
            item.Title = "Dual-CCD 3D V-Cache Parking";
            item.BiosPath = ResolveCppcBiosPath(vendor);

            if (vCacheProbed && !vCacheInstalled)
            {
                item.Status = AdvisorUnlockItem.StatusWarning;
                item.IsActionable = true;
                item.BadgeText = "⚠ Install AMD Driver";
                item.ShortSummary = "AMD 3D V-Cache driver missing in Windows (BIOS Auto is fine).";
                item.ActionHint = "Install AMD Chipset Driver in Windows — no BIOS edit needed.";
            }
            else if (vCacheProbed && vCacheInstalled && !vCacheRunning)
            {
                item.Status = AdvisorUnlockItem.StatusWarning;
                item.IsActionable = true;
                item.BadgeText = "⚠ Check CPPC Auto";
                item.ShortSummary = "3D V-Cache service is installed but stopped.";
                item.ActionHint = "Keep BIOS CPPC Preferred Cores on Auto (or Driver) and reboot.";
            }
            else if (vCacheProbed && vCacheRunning && gameModeEnabled.HasValue && !gameModeEnabled.Value)
            {
                item.Status = AdvisorUnlockItem.StatusWarning;
                item.IsActionable = true;
                item.BadgeText = "⚠ Game Mode Off";
                item.ShortSummary = "Windows Game Mode is off; turn it on for core parking.";
                item.ActionHint = "Enable Windows Settings -> Gaming -> Game Mode (no BIOS edit).";
            }
            else if (vCacheProbed && vCacheRunning)
            {
                item.Status = AdvisorUnlockItem.StatusActive;
                item.IsActionable = false;
                item.BadgeText = "✓ Active";
                item.ShortSummary = "3D V-Cache gaming service active (BIOS Auto = Driver).";
                item.ActionHint = "Keep Windows Game Mode and Balanced power on.";
            }
            else
            {
                item.Status = AdvisorUnlockItem.StatusOpportunity;
                item.IsActionable = true;
                item.BadgeText = "★ X3D Parking";
                item.ShortSummary = "Keep BIOS CPPC on Auto (or Driver) + AMD Chipset Driver.";
                item.ActionHint = "BIOS Auto works automatically once AMD Chipset Driver is installed.";
            }
            return item;
        }

        private static AdvisorUnlockItem BuildZen5CurveShaperUnlock(
            string vendor,
            bool csHasNonZero)
        {
            AdvisorUnlockItem item = new AdvisorUnlockItem();
            item.Id = UnlockIdZen5CurveShaper;
            item.Title = "Zen 5 Curve Shaper";
            item.BiosPath = ResolveCurveShaperBiosPath(vendor);

            if (csHasNonZero)
            {
                item.Status = AdvisorUnlockItem.StatusActive;
                item.IsActionable = false;
                item.BadgeText = "✓ Active";
                item.ShortSummary = "Zen 5 Curve Shaper active (auto-applied live in Windows).";
                item.ActionHint = "Undervolty auto-tunes Med/High/Max bands; Low stays at 0.";
            }
            else
            {
                item.Status = AdvisorUnlockItem.StatusOpportunity;
                item.IsActionable = true;
                item.BadgeText = "★ Zen 5 Bonus";
                item.ShortSummary = "Auto-tuned & applied live from Windows (Med/High/Max bands).";
                item.ActionHint = "Runs automatically after per-core CO — no BIOS edits needed.";
            }
            return item;
        }

        private static AdvisorUnlockItem BuildPboPowerUnlock(
            BiosGuideInfo guide,
            PboEnvelopeInfo pbo,
            double effMaxTempC,
            bool supportsFmaxBoost,
            int configuredPptW,
            int fusedPptW,
            bool pboFmaxBoosted,
            int liveFmaxMhz,
            bool stateCompleted,
            bool hasThermalPptCap,
            int thermalCapW,
            bool thermalCapBypassed)
        {
            AdvisorUnlockItem item = new AdvisorUnlockItem();
            item.Id = UnlockIdPboPower;
            item.Title = "PBO Boost & Power Mode";
            item.BiosPath = guide != null ? guide.PboPath : "Advanced -> AMD Overclocking -> PBO";

            bool pboExplicitMode = pbo != null && !string.IsNullOrEmpty(pbo.Mode) &&
                !string.Equals(pbo.Mode, "BIOS_Current", StringComparison.OrdinalIgnoreCase);
            bool pboPptBoosted = configuredPptW > 0 && (fusedPptW <= 0 || configuredPptW > fusedPptW);

            if (hasThermalPptCap && !thermalCapBypassed)
            {
                item.Status = AdvisorUnlockItem.StatusWarning;
                item.IsActionable = true;
                item.BadgeText = string.Format(CultureInfo.InvariantCulture, "⚠ {0}W Cap", thermalCapW);
                item.ShortSummary = string.Format(
                    CultureInfo.InvariantCulture,
                    "Power capped at {0}W; unlock for full speed.",
                    thermalCapW);
                item.ActionHint = "Click Unlock Full Power to remove the cap.";
            }
            else if (hasThermalPptCap && thermalCapBypassed)
            {
                item.Status = AdvisorUnlockItem.StatusActive;
                item.IsActionable = false;
                item.BadgeText = "✓ Auto Power";
                item.ShortSummary = string.Format(
                    CultureInfo.InvariantCulture,
                    "Full board power active ({0}W cap bypassed).",
                    thermalCapW);
                item.ActionHint = string.Format(
                    CultureInfo.InvariantCulture,
                    "Built-in {0:F0}C thermal limit keeps CPU safe.",
                    effMaxTempC > 0.0 ? effMaxTempC : 92.0);
            }
            else if (!supportsFmaxBoost)
            {
                item.Status = AdvisorUnlockItem.StatusSafeInfo;
                item.IsActionable = false;
                item.BadgeText = "Locked FMax";
                item.ShortSummary = "7000X3D locks boost; undervolting still adds speed.";
                item.ActionHint = "Keep Boost Auto; let Undervolty tune cores.";
            }
            else if (pboPptBoosted || pboFmaxBoosted || pboExplicitMode || stateCompleted)
            {
                item.Status = AdvisorUnlockItem.StatusActive;
                item.IsActionable = false;
                if (pboFmaxBoosted)
                {
                    item.BadgeText = string.Format(CultureInfo.InvariantCulture, "✓ {0} MHz", liveFmaxMhz);
                    item.ShortSummary = string.Format(CultureInfo.InvariantCulture, "AMD PBO boost active ({0} MHz ceiling).", liveFmaxMhz);
                }
                else
                {
                    item.BadgeText = "✓ +200 Ready";
                    item.ShortSummary = "AMD boost and board power limits active.";
                }
                item.ActionHint = "Ready for tuning; no BIOS change needed.";
            }
            else
            {
                item.Status = AdvisorUnlockItem.StatusOpportunity;
                item.IsActionable = true;
                item.BadgeText = "★ +200 MHz";
                item.ShortSummary = "Turn on AMD Boost for extra speed.";
                item.ActionHint = "Set PBO Motherboard and +200 MHz Boost.";
            }
            return item;
        }

        private static AdvisorUnlockItem BuildBiosCoNonZeroUnlock(BiosGuideInfo guide)
        {
            AdvisorUnlockItem item = new AdvisorUnlockItem();
            item.Id = UnlockIdBiosCoNonZero;
            item.Title = "BIOS Curve Optimizer Active";
            item.BiosPath = guide != null && !string.IsNullOrEmpty(guide.CurveOptimizerPath)
                ? guide.CurveOptimizerPath
                : "Advanced -> AMD Overclocking -> PBO -> Curve Optimizer";
            item.Status = AdvisorUnlockItem.StatusWarning;
            item.IsActionable = true;
            item.BadgeText = "⚠ Reset CO = 0";
            item.ShortSummary = "Existing BIOS undervolt detected before tuning.";
            item.ActionHint = "Reset BIOS Curve Optimizer to 0 so every core tests cleanly.";
            return item;
        }

        private static void BuildOnboardingSteps(
            HardwareAdvisorReport report,
            string vendor,
            bool stateCompleted,
            bool? expoActive,
            int configuredPptW,
            int fusedPptW,
            bool pboFmaxBoosted,
            int liveFmaxMhz,
            int stockFmaxCeilingMhz,
            bool? hasNonZeroInitialCo)
        {
            // Step 1: RAM / EXPO
            OnboardingChecklistStep s1 = new OnboardingChecklistStep();
            s1.StepNumber = 1;
            s1.Id = StepIdRamExpo;
            s1.Title = "Enable EXPO / RAM Speed";
            s1.PlainTitle = "Memory Speed";
            s1.BreadcrumbPills = ResolveExpoBreadcrumbs(vendor);
            if (report.HasUclkPenalty)
            {
                s1.TargetValuePill = "UCLK=MEMCLK (1:1)";
                s1.WhyShort = "Switch memory to fast mode before tuning.";
            }
            else if (report.HasHighVsoc)
            {
                s1.TargetValuePill = "SOC <= 1.25V";
                s1.WhyShort = "Keep memory voltage cool and safe daily.";
            }
            else if (report.DimmCount >= 4)
            {
                s1.TargetValuePill = "EXPO • 5200-5400";
                s1.WhyShort = "Keep 4 memory sticks stable before tuning.";
            }
            else if (report.IsDualRankRam)
            {
                s1.TargetValuePill = "EXPO I • 5600-6000";
                s1.WhyShort = "Set your fast RAM profile before tuning.";
            }
            else
            {
                s1.TargetValuePill = "EXPO I";
                s1.WhyShort = "Turn on full RAM speed before tuning.";
            }

            if (report.HasUclkPenalty)
            {
                s1.LiveVerifyStatus = OnboardingChecklistStep.VerifyActionNeeded;
                s1.LiveVerifyText = "1:2 gear — set 1:1";
                s1.PlainStatusText = "Running in slow mode — fix in BIOS";
                s1.NeedsBiosChange = true;
            }
            else if (report.HasHighVsoc)
            {
                s1.LiveVerifyStatus = OnboardingChecklistStep.VerifyActionNeeded;
                s1.LiveVerifyText = string.Format(CultureInfo.InvariantCulture, "VSOC {0:F2}V — cap 1.25V", report.VddcrSocV);
                s1.PlainStatusText = "Memory voltage high — lower in BIOS";
                s1.NeedsBiosChange = true;
            }
            else if (report.DimmCount >= 4 && report.RamSpeedMts >= 5600)
            {
                s1.LiveVerifyStatus = OnboardingChecklistStep.VerifyActionNeeded;
                s1.LiveVerifyText = string.Format(CultureInfo.InvariantCulture, "4-DIMM @ {0} — lower", report.RamSpeedMts);
                s1.PlainStatusText = "4 memory sticks — lower speed slightly";
                s1.NeedsBiosChange = true;
            }
            else if ((report.RamSpeedMts > 0 && report.RamSpeedMts <= 4800) || (expoActive.HasValue && !expoActive.Value && report.RamSpeedMts <= 4800))
            {
                s1.LiveVerifyStatus = OnboardingChecklistStep.VerifyActionNeeded;
                s1.LiveVerifyText = report.RamSpeedMts > 0
                    ? string.Format(CultureInfo.InvariantCulture, "Stock {0} — set EXPO", report.RamSpeedMts)
                    : "EXPO off — enable";
                s1.PlainStatusText = report.RamSpeedMts > 0
                    ? string.Format(CultureInfo.InvariantCulture, "Running slow ({0}) — turn on EXPO", report.RamSpeedMts)
                    : "Running slow — turn on EXPO";
                s1.NeedsBiosChange = true;
            }
            else if (string.Equals(report.UclkMode, "1:1", StringComparison.Ordinal) || report.RamSpeedMts > 4800 || (expoActive.HasValue && expoActive.Value))
            {
                s1.LiveVerifyStatus = OnboardingChecklistStep.VerifyVerified;
                if (string.Equals(report.UclkMode, "1:1", StringComparison.Ordinal))
                {
                    s1.LiveVerifyText = report.RamSpeedMts > 0
                        ? string.Format(CultureInfo.InvariantCulture, "✓ {0} MT/s • 1:1", report.RamSpeedMts)
                        : "✓ 1:1 Active";
                }
                else
                {
                    s1.LiveVerifyText = report.RamSpeedMts > 0
                        ? string.Format(CultureInfo.InvariantCulture, "✓ {0} MT/s", report.RamSpeedMts)
                        : "✓ EXPO Active";
                }
                s1.PlainStatusText = report.RamSpeedMts > 0
                    ? string.Format(CultureInfo.InvariantCulture, "Full speed active ({0})", report.RamSpeedMts)
                    : "Full speed active";
                s1.NeedsBiosChange = false;
            }
            else
            {
                s1.LiveVerifyStatus = OnboardingChecklistStep.VerifyInfo;
                s1.LiveVerifyText = "Set in BIOS";
                s1.PlainStatusText = "Turn on EXPO in BIOS";
                s1.NeedsBiosChange = true;
            }
            report.OnboardingSteps.Add(s1);

            // Step 2: PBO & Boost (omits +200 MHz on locked 7000X3D!)
            OnboardingChecklistStep s2 = new OnboardingChecklistStep();
            s2.StepNumber = 2;
            s2.Id = StepIdPboBoost;
            s2.Title = report.SupportsFmaxBoostOverride ? "Enable PBO & Boost" : "Enable PBO (Motherboard)";
            s2.PlainTitle = "AMD Boost";
            s2.BreadcrumbPills = ResolvePboBreadcrumbs(vendor);
            if (report.SupportsFmaxBoostOverride)
            {
                s2.TargetValuePill = "Enabled • +200 MHz";
                s2.WhyShort = "Lets your CPU boost higher before undervolting.";
            }
            else
            {
                s2.TargetValuePill = "Motherboard Limits";
                s2.WhyShort = "7000X3D locks max boost; undervolting still helps.";
            }

            if (configuredPptW > 0 && fusedPptW > 0 && configuredPptW > fusedPptW)
            {
                s2.LiveVerifyStatus = OnboardingChecklistStep.VerifyVerified;
                s2.LiveVerifyText = string.Format(CultureInfo.InvariantCulture, "✓ PBO ({0}W)", configuredPptW);
                s2.PlainStatusText = "Ready";
                s2.NeedsBiosChange = false;
            }
            else if (pboFmaxBoosted)
            {
                s2.LiveVerifyStatus = OnboardingChecklistStep.VerifyVerified;
                s2.LiveVerifyText = string.Format(CultureInfo.InvariantCulture, "✓ {0} MHz (+{1})", liveFmaxMhz, liveFmaxMhz - stockFmaxCeilingMhz);
                s2.PlainStatusText = "Ready";
                s2.NeedsBiosChange = false;
            }
            else if (stateCompleted)
            {
                s2.LiveVerifyStatus = OnboardingChecklistStep.VerifyVerified;
                s2.LiveVerifyText = "✓ PBO Ready";
                s2.PlainStatusText = "Ready";
                s2.NeedsBiosChange = false;
            }
            else if (!report.SupportsFmaxBoostOverride)
            {
                s2.LiveVerifyStatus = OnboardingChecklistStep.VerifyVerified;
                s2.LiveVerifyText = "✓ Auto Boost";
                s2.PlainStatusText = "Ready (auto boost active)";
                s2.NeedsBiosChange = false;
            }
            else
            {
                s2.LiveVerifyStatus = OnboardingChecklistStep.VerifyActionNeeded;
                s2.LiveVerifyText = "Enable in BIOS";
                s2.PlainStatusText = "Turn on in BIOS for extra boost";
                s2.NeedsBiosChange = true;
            }
            report.OnboardingSteps.Add(s2);

            // Step 3: Reset BIOS Curve Optimizer to 0 (live verified from SMU HasNonZeroInitialCo)
            OnboardingChecklistStep s3 = new OnboardingChecklistStep();
            s3.StepNumber = 3;
            s3.Id = StepIdResetCo;
            s3.Title = "Reset Curve Optimizer to 0";
            s3.PlainTitle = "Starting Curve";
            s3.BreadcrumbPills = ResolveCoBreadcrumbs(vendor);
            s3.TargetValuePill = "Disabled / 0";
            s3.WhyShort = "Starts from zero so each core tests cleanly.";
            if (stateCompleted)
            {
                s3.LiveVerifyStatus = OnboardingChecklistStep.VerifyVerified;
                s3.LiveVerifyText = "✓ Active Curve";
                s3.PlainStatusText = "Managed by Undervolty";
                s3.NeedsBiosChange = false;
            }
            else if (hasNonZeroInitialCo.HasValue && hasNonZeroInitialCo.Value)
            {
                s3.LiveVerifyStatus = OnboardingChecklistStep.VerifyActionNeeded;
                s3.LiveVerifyText = "Non-zero CO — reset";
                s3.PlainStatusText = "Reset old undervolt to 0 first";
                s3.NeedsBiosChange = true;
            }
            else if (hasNonZeroInitialCo.HasValue && !hasNonZeroInitialCo.Value)
            {
                s3.LiveVerifyStatus = OnboardingChecklistStep.VerifyVerified;
                s3.LiveVerifyText = "✓ Verified CO = 0";
                s3.PlainStatusText = "Clean (at stock 0)";
                s3.NeedsBiosChange = false;
            }
            else
            {
                s3.LiveVerifyStatus = OnboardingChecklistStep.VerifyInfo;
                s3.LiveVerifyText = "Keep CO = 0";
                s3.PlainStatusText = "Clean (stock default)";
                s3.NeedsBiosChange = false;
            }
            report.OnboardingSteps.Add(s3);

            // Step 4: Dual-CCD X3D ONLY (9950X3D / 7950X3D / 9900X3D / 7900X3D)
            if (report.IsDualCcdX3d)
            {
                OnboardingChecklistStep s4 = new OnboardingChecklistStep();
                s4.StepNumber = 4;
                s4.Id = StepIdCppcDriver;
                s4.Title = "3D V-Cache Game Parking";
                s4.PlainTitle = "3D V-Cache Gaming";
                s4.BreadcrumbPills = ResolveCppcBreadcrumbs(vendor);
                s4.TargetValuePill = "Auto / Driver";
                s4.WhyShort = "Keeps games running on your fast V-Cache cores.";

                if (report.VCacheServiceProbed && !report.VCacheServiceInstalled)
                {
                    s4.Title = "3D V-Cache Chipset Driver";
                    s4.PlainTitle = "3D V-Cache Gaming";
                    s4.BreadcrumbPills = new string[] { "Windows", "AMD Chipset Driver" };
                    s4.TargetValuePill = "AMD Chipset Driver";
                    s4.WhyShort = "Installs AMD 3D V-Cache service (BIOS Auto works automatically).";
                    s4.LiveVerifyStatus = OnboardingChecklistStep.VerifyInfo;
                    s4.LiveVerifyText = "Install in Windows";
                    s4.PlainStatusText = "Install AMD Chipset Driver in Windows";
                    s4.NeedsBiosChange = false;
                }
                else if (report.VCacheServiceProbed && report.VCacheServiceInstalled && !report.VCacheServiceRunning)
                {
                    s4.Title = "3D V-Cache Game Parking";
                    s4.TargetValuePill = "Auto (or Driver)";
                    s4.LiveVerifyStatus = OnboardingChecklistStep.VerifyActionNeeded;
                    s4.LiveVerifyText = "Set Auto / Driver";
                    s4.PlainStatusText = "Set CPPC to Auto (or Driver) in BIOS";
                    s4.NeedsBiosChange = true;
                }
                else if (report.VCacheServiceProbed && report.VCacheServiceRunning && report.WindowsGameModeEnabled.HasValue && !report.WindowsGameModeEnabled.Value)
                {
                    s4.BreadcrumbPills = new string[] { "Windows Settings", "Gaming", "Game Mode" };
                    s4.TargetValuePill = "Game Mode On";
                    s4.LiveVerifyStatus = OnboardingChecklistStep.VerifyInfo;
                    s4.LiveVerifyText = "Enable Game Mode";
                    s4.PlainStatusText = "Turn on Windows Game Mode";
                    s4.NeedsBiosChange = false;
                }
                else if (report.VCacheServiceProbed && report.VCacheServiceRunning)
                {
                    s4.TargetValuePill = "Auto / Driver";
                    s4.LiveVerifyStatus = OnboardingChecklistStep.VerifyVerified;
                    s4.LiveVerifyText = "✓ V-Cache Active";
                    s4.PlainStatusText = "Active";
                    s4.NeedsBiosChange = false;
                }
                else
                {
                    s4.TargetValuePill = "Auto / Driver";
                    s4.LiveVerifyStatus = stateCompleted ? OnboardingChecklistStep.VerifyVerified : OnboardingChecklistStep.VerifyInfo;
                    s4.LiveVerifyText = stateCompleted ? "✓ V-Cache Ready" : "Auto + AMD Driver";
                    s4.PlainStatusText = stateCompleted ? "Active" : "Keep BIOS Auto + AMD Chipset Driver";
                    s4.NeedsBiosChange = false;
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
            if (vendor == "MSI") return "OC -> AMD CBS -> SMU Common Options -> CPPC Dynamic Preferred Cores = Auto (or Driver)";
            if (vendor == "Gigabyte") return "Settings -> AMD CBS -> SMU Common Options -> CPPC Dynamic Preferred Cores = Auto (or Driver)";
            return "Advanced -> AMD CBS -> SMU Common Options -> CPPC Dynamic Preferred Cores = Auto (or Driver)";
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
