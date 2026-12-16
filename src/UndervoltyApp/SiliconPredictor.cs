using System;
using System.Collections.Generic;
using System.Globalization;
using System.IO;
using System.Text;
using System.Text.RegularExpressions;

namespace Undervolty.App
{
    public static class SiliconPredictor
    {
        private static readonly Regex TierBclkRegex = new Regex(
            @"eCLK\s+Overclock\s*\(\s*([0-9]+(?:\.[0-9]+)?)\s*MHz\s*\)",
            RegexOptions.IgnoreCase | RegexOptions.Compiled);

        private static readonly Regex CoPairRegex = new Regex(
            @"^\s*(\d+)\s*:\s*([+\-]?\d+)\s*$",
            RegexOptions.Compiled);

        /// <summary>
        /// Physics V/F demand basis function in Curve Optimizer units relative to stock 100.0 MHz BCLK.
        /// Must match PowerShell SiliconIntelligence.ps1 Get-VfDemandBasisCo 1-for-1.
        /// </summary>
        public static double VfDemandBasisCo(double bclkMhz)
        {
            double excess = Math.Max(0.0, bclkMhz - 102.5);
            return (8.0 * (bclkMhz - 100.0)) + (0.45 * Math.Pow(excess, 2.0));
        }

        public static string NormalizeCpuName(string cpuName)
        {
            if (string.IsNullOrEmpty(cpuName))
            {
                return string.Empty;
            }
            return Regex.Replace(cpuName.Trim(), @"\s+", " ");
        }

        public static string NormalizeCpuid8(string cpuid)
        {
            if (string.IsNullOrEmpty(cpuid))
            {
                return string.Empty;
            }
            string cleaned = cpuid.Trim();
            if (cleaned.StartsWith("0x", StringComparison.OrdinalIgnoreCase))
            {
                cleaned = cleaned.Substring(2);
            }
            cleaned = cleaned.Trim().ToUpperInvariant();
            if (cleaned.Length == 0)
            {
                return string.Empty;
            }
            if (cleaned.Length > 8)
            {
                cleaned = cleaned.Substring(cleaned.Length - 8);
            }
            if (cleaned.Length < 8)
            {
                cleaned = cleaned.PadLeft(8, '0');
            }
            return cleaned;
        }

        public static int RoundAwayFromZero(double value)
        {
            return (int)Math.Round(value, 0, MidpointRounding.AwayFromZero);
        }

        public static double RoundOneDecimalAwayFromZero(double value)
        {
            return Math.Round(value, 1, MidpointRounding.AwayFromZero);
        }

        public static double ClampBclk(double bclkMhz)
        {
            if (double.IsNaN(bclkMhz) || double.IsInfinity(bclkMhz))
            {
                return 100.0;
            }
            if (bclkMhz < 95.0) return 95.0;
            if (bclkMhz > 120.0) return 120.0;
            return bclkMhz;
        }

        private static double ClampDouble(double value, double minVal, double maxVal)
        {
            if (value < minVal) return minVal;
            if (value > maxVal) return maxVal;
            return value;
        }

        private static int ClampInt(int value, int minVal, int maxVal)
        {
            if (value < minVal) return minVal;
            if (value > maxVal) return maxVal;
            return value;
        }

        public static int GetProfileDepth(string profileName)
        {
            if (string.IsNullOrEmpty(profileName)) return 0;
            if (string.Equals(profileName, "FullWeek", StringComparison.OrdinalIgnoreCase)) return 4;
            if (string.Equals(profileName, "Overnight", StringComparison.OrdinalIgnoreCase)) return 3;
            if (string.Equals(profileName, "Standard", StringComparison.OrdinalIgnoreCase)) return 2;
            if (string.Equals(profileName, "Quick", StringComparison.OrdinalIgnoreCase)) return 2;
            if (string.Equals(profileName, "Express", StringComparison.OrdinalIgnoreCase)) return 1;
            return 0;
        }

        public static int DefaultSafetyBufferForProfile(string profileName)
        {
            int depth = GetProfileDepth(profileName);
            return depth >= 3 ? 1 : 2;
        }

        public static double ExtractBclkFromTierText(string siliconTier)
        {
            if (string.IsNullOrEmpty(siliconTier))
            {
                return 100.0;
            }
            Match m = TierBclkRegex.Match(siliconTier);
            if (m.Success && m.Groups.Count > 1)
            {
                double parsed;
                if (double.TryParse(m.Groups[1].Value, NumberStyles.Float, CultureInfo.InvariantCulture, out parsed))
                {
                    if (parsed >= 95.0 && parsed <= 120.0)
                    {
                        return Math.Round(parsed, 3, MidpointRounding.AwayFromZero);
                    }
                }
            }
            return 100.0;
        }

        public static bool TryParseCoMap(string coMap, int expectedCores, out int[] values)
        {
            values = null;
            if (string.IsNullOrEmpty(coMap))
            {
                return false;
            }
            Dictionary<int, int> map = new Dictionary<int, int>();
            string[] parts = coMap.Split(new char[] { ',', ';' }, StringSplitOptions.RemoveEmptyEntries);
            int maxCore = -1;
            for (int i = 0; i < parts.Length; i++)
            {
                Match m = CoPairRegex.Match(parts[i]);
                if (!m.Success) continue;
                int coreIdx;
                int coVal;
                if (int.TryParse(m.Groups[1].Value, NumberStyles.Integer, CultureInfo.InvariantCulture, out coreIdx) &&
                    int.TryParse(m.Groups[2].Value, NumberStyles.Integer, CultureInfo.InvariantCulture, out coVal))
                {
                    if (coreIdx >= 0 && coreIdx < 256)
                    {
                        map[coreIdx] = coVal;
                        if (coreIdx > maxCore) maxCore = coreIdx;
                    }
                }
            }
            int coreCount = expectedCores > 0 ? expectedCores : (maxCore + 1);
            if (coreCount <= 0 || map.Count < coreCount)
            {
                return false;
            }
            int[] arr = new int[coreCount];
            for (int i = 0; i < coreCount; i++)
            {
                int v;
                if (!map.TryGetValue(i, out v))
                {
                    return false;
                }
                arr[i] = v;
            }
            values = arr;
            return true;
        }

        private static double ResolveObservationBclk(double? explicitBclk, double? stateBclk, double? hwBclk)
        {
            bool hasExp = explicitBclk.HasValue && explicitBclk.Value >= 95.0 && explicitBclk.Value <= 120.0;
            bool hasSt = stateBclk.HasValue && stateBclk.Value >= 95.0 && stateBclk.Value <= 120.0;
            bool hasHw = hwBclk.HasValue && hwBclk.Value >= 95.0 && hwBclk.Value <= 120.0;

            double resolved = 100.0;
            if (hasExp)
            {
                resolved = explicitBclk.Value;
                if (Math.Abs(resolved - 100.0) < 0.05)
                {
                    if (hasSt && Math.Abs(stateBclk.Value - 100.0) >= 0.05)
                    {
                        resolved = stateBclk.Value;
                    }
                    else if (hasHw && Math.Abs(hwBclk.Value - 100.0) >= 0.05)
                    {
                        resolved = hwBclk.Value;
                    }
                }
            }
            else if (hasSt)
            {
                resolved = stateBclk.Value;
            }
            else if (hasHw)
            {
                resolved = hwBclk.Value;
            }
            return Math.Round(resolved, 3, MidpointRounding.AwayFromZero);
        }

        public static bool IsHardwareStrictMatch(
            string obsCpuName,
            string obsCpuid,
            int obsPhysicalCores,
            CpuIdentity targetCpu)
        {
            if (targetCpu == null)
            {
                return false;
            }
            string normTargetCpu = NormalizeCpuName(targetCpu.CpuName);
            string normObsCpu = NormalizeCpuName(obsCpuName);
            if (string.IsNullOrEmpty(normTargetCpu) || string.IsNullOrEmpty(normObsCpu))
            {
                return false;
            }
            if (!string.Equals(normTargetCpu, normObsCpu, StringComparison.OrdinalIgnoreCase))
            {
                return false;
            }

            string normTargetId = NormalizeCpuid8(targetCpu.Cpuid);
            string normObsId = NormalizeCpuid8(obsCpuid);
            if (!string.IsNullOrEmpty(normTargetId) && !string.IsNullOrEmpty(normObsId))
            {
                if (!string.Equals(normTargetId, normObsId, StringComparison.OrdinalIgnoreCase))
                {
                    return false;
                }
            }

            if (obsPhysicalCores <= 0)
            {
                return false;
            }
            if (targetCpu.PhysicalCores > 0 && obsPhysicalCores != targetCpu.PhysicalCores)
            {
                return false;
            }
            return true;
        }

        public static SiliconVfObservation ParseObservationFromStateDict(
            IDictionary<string, object> stateDict,
            string source,
            double? explicitBclk,
            string fallbackProfileName,
            string fallbackCpuName,
            string fallbackCpuid,
            int fallbackPhysicalCores,
            string fallbackCoSummary,
            string fallbackTimestampUtc,
            int fallbackFmaxMhz)
        {
            if (stateDict == null)
            {
                return null;
            }
            string status = StateService.GetString(stateDict, "status", string.Empty);
            if (!string.Equals(status, "COMPLETED", StringComparison.OrdinalIgnoreCase))
            {
                return null;
            }

            IDictionary<string, object> hw = StateService.GetDict(stateDict, "hardware");
            IDictionary<string, object> pbo = StateService.GetDict(stateDict, "pboEnvelope");
            IDictionary<string, object> coresDict = StateService.GetDict(stateDict, "cores");

            string cpuName = hw != null ? StateService.GetString(hw, "cpuName", fallbackCpuName) : fallbackCpuName;
            string cpuid = hw != null ? StateService.GetString(hw, "cpuid", fallbackCpuid) : fallbackCpuid;
            int physCores = hw != null ? StateService.GetInt(hw, "physicalCores", fallbackPhysicalCores) : fallbackPhysicalCores;
            if (physCores <= 0 && coresDict != null)
            {
                physCores = coresDict.Count;
            }
            if (physCores <= 0)
            {
                return null;
            }

            string profileName = StateService.GetString(stateDict, "profileName", fallbackProfileName);
            int buf = StateService.GetInt(stateDict, "safetyBufferCo", DefaultSafetyBufferForProfile(profileName));
            if (buf < 0) buf = 0;

            double? stBclk = StateService.GetNullableDouble(stateDict, "bclkMhz");
            double? hwBclk = hw != null ? StateService.GetNullableDouble(hw, "bclkMhz") : null;
            double bclk = ResolveObservationBclk(explicitBclk, stBclk, hwBclk);

            bool simulated = StateService.GetBool(stateDict, "simulated", false);
            string ts = StateService.GetString(stateDict, "completedUtc", string.Empty);
            if (string.IsNullOrEmpty(ts)) ts = StateService.GetString(stateDict, "updatedUtc", string.Empty);
            if (string.IsNullOrEmpty(ts)) ts = fallbackTimestampUtc ?? string.Empty;

            int initFmax = hw != null ? StateService.GetInt(hw, "initialFmaxMhz", 0) : 0;
            if (initFmax <= 0 && pbo != null)
            {
                initFmax = StateService.GetInt(pbo, "fmaxMhz", 0);
            }
            if (initFmax <= 0 && fallbackFmaxMhz > 0 && Math.Abs(bclk - 100.0) < 0.25)
            {
                initFmax = fallbackFmaxMhz;
            }
            int truePeakFmax = hw != null ? StateService.GetInt(hw, "truePeakFmaxMhz", 0) : 0;
            if (initFmax <= 0 && truePeakFmax > 0 && bclk >= 95.0)
            {
                initFmax = RoundAwayFromZero(truePeakFmax / (bclk / 100.0));
            }

            int[] fallbackCoArr = null;
            if (!string.IsNullOrEmpty(fallbackCoSummary))
            {
                TryParseCoMap(fallbackCoSummary, physCores, out fallbackCoArr);
            }

            List<SiliconCoreObservation> coreObsList = new List<SiliconCoreObservation>(physCores);
            bool hasFullStage = false;
            double finalSum = 0.0;

            for (int i = 0; i < physCores; i++)
            {
                IDictionary<string, object> cd = coresDict != null
                    ? StateService.GetDict(coresDict, i.ToString(CultureInfo.InvariantCulture))
                    : null;

                int? discVal = cd != null ? StateService.GetNullableInt(cd, "discoveredFinalCo") : null;
                int? finRec = cd != null ? StateService.GetNullableInt(cd, "finalRecommendedCo") : null;
                int? roughLim = cd != null ? StateService.GetNullableInt(cd, "roughLimit") : null;
                int? deepLim = cd != null ? StateService.GetNullableInt(cd, "deepIsolatedLimit") : null;
                int? combLim = cd != null ? StateService.GetNullableInt(cd, "combinedLimit") : null;
                int? failIdx = cd != null ? StateService.GetNullableInt(cd, "lastFailedStageIdx") : null;

                int finalCo;
                if (discVal.HasValue)
                {
                    finalCo = discVal.Value;
                }
                else if (finRec.HasValue)
                {
                    finalCo = finRec.Value;
                }
                else if (fallbackCoArr != null && i < fallbackCoArr.Length)
                {
                    finalCo = fallbackCoArr[i];
                }
                else
                {
                    return null;
                }

                if (roughLim.HasValue || deepLim.HasValue || combLim.HasValue)
                {
                    hasFullStage = true;
                }

                int combCo = combLim.HasValue ? combLim.Value : (finalCo - buf);
                int deepCo = deepLim.HasValue ? deepLim.Value : combCo;
                int roughCo = roughLim.HasValue ? roughLim.Value : Math.Min(deepCo, combCo - 3);
                int killer = (failIdx.HasValue && failIdx.Value >= 0 && failIdx.Value <= 4) ? failIdx.Value : -1;

                SiliconCoreObservation co = new SiliconCoreObservation();
                co.LogicalCore = i;
                co.FinalCo = finalCo;
                co.CombCo = combCo;
                co.DeepCo = deepCo;
                co.RoughCo = roughCo;
                co.LastFailedStageIdx = killer;
                coreObsList.Add(co);
                finalSum += finalCo;
            }

            SiliconVfObservation obs = new SiliconVfObservation();
            obs.Source = source ?? string.Empty;
            obs.CpuName = NormalizeCpuName(cpuName);
            obs.Cpuid = NormalizeCpuid8(cpuid);
            obs.PhysicalCores = physCores;
            obs.BclkMhz = bclk;
            obs.ProfileName = profileName ?? string.Empty;
            obs.ProfileDepth = GetProfileDepth(profileName);
            obs.SafetyBufferCo = buf;
            obs.HasFullStageData = hasFullStage;
            obs.Simulated = simulated;
            obs.TimestampUtc = ts;
            obs.InitialFmaxMhz = initFmax;
            obs.TruePeakFmaxMhz = truePeakFmax;
            obs.Cores = coreObsList;
            obs.AvgFinalCo = finalSum / physCores;
            return obs;
        }

        public static SiliconVfObservation ParseObservationFromRunHistoryDict(IDictionary<string, object> d)
        {
            if (d == null)
            {
                return null;
            }
            string status = StateService.GetString(d, "status", "COMPLETED");
            if (!string.Equals(status, "COMPLETED", StringComparison.OrdinalIgnoreCase))
            {
                return null;
            }

            string cpuName = StateService.GetString(d, "cpuName", string.Empty);
            string cpuid = StateService.GetString(d, "cpuid", string.Empty);
            int physCores = StateService.GetInt(d, "physicalCores", 0);
            string coMap = StateService.GetString(d, "coMap", string.Empty);

            int[] coVals;
            if (!TryParseCoMap(coMap, physCores, out coVals))
            {
                return null;
            }
            if (physCores <= 0)
            {
                physCores = coVals.Length;
            }
            if (physCores <= 0 || coVals.Length != physCores)
            {
                return null;
            }

            string profileName = StateService.GetString(d, "profileName", string.Empty);
            int buf = DefaultSafetyBufferForProfile(profileName);
            bool simulated = StateService.GetBool(d, "simulated", false);
            string tier = StateService.GetString(d, "siliconTier", string.Empty);

            double? explicitBclk = StateService.GetNullableDouble(d, "bclkMhz");
            double bclk = (explicitBclk.HasValue && explicitBclk.Value >= 95.0 && explicitBclk.Value <= 120.0)
                ? Math.Round(explicitBclk.Value, 3, MidpointRounding.AwayFromZero)
                : ExtractBclkFromTierText(tier);

            int truePeakFmax = StateService.GetInt(d, "truePeakFmaxMhz", 0);
            int initFmax = (truePeakFmax > 0 && bclk >= 95.0)
                ? RoundAwayFromZero(truePeakFmax / (bclk / 100.0))
                : 0;

            List<SiliconCoreObservation> coreObsList = new List<SiliconCoreObservation>(physCores);
            double finalSum = 0.0;
            for (int i = 0; i < physCores; i++)
            {
                int finalCo = coVals[i];
                int combCo = finalCo - buf;
                int deepCo = combCo;
                int roughCo = Math.Min(deepCo, combCo - 3);
                SiliconCoreObservation co = new SiliconCoreObservation();
                co.LogicalCore = i;
                co.FinalCo = finalCo;
                co.CombCo = combCo;
                co.DeepCo = deepCo;
                co.RoughCo = roughCo;
                co.LastFailedStageIdx = -1;
                coreObsList.Add(co);
                finalSum += finalCo;
            }

            SiliconVfObservation obs = new SiliconVfObservation();
            obs.Source = "history";
            obs.CpuName = NormalizeCpuName(cpuName);
            obs.Cpuid = NormalizeCpuid8(cpuid);
            obs.PhysicalCores = physCores;
            obs.BclkMhz = bclk;
            obs.ProfileName = profileName;
            obs.ProfileDepth = GetProfileDepth(profileName);
            obs.SafetyBufferCo = buf;
            obs.HasFullStageData = false;
            obs.Simulated = simulated;
            obs.TimestampUtc = StateService.GetString(d, "completedUtc", string.Empty);
            obs.InitialFmaxMhz = initFmax;
            obs.TruePeakFmaxMhz = truePeakFmax;
            obs.Cores = coreObsList;
            obs.AvgFinalCo = finalSum / physCores;
            return obs;
        }

        public static SiliconVfObservation CreateObservationFromSummary(
            string source,
            string cpuName,
            string cpuid,
            int physicalCores,
            double bclkMhz,
            string profileName,
            string coSummary,
            string timestampUtc,
            int initialFmaxMhz,
            bool simulated)
        {
            int[] coVals;
            if (!TryParseCoMap(coSummary, physicalCores, out coVals))
            {
                return null;
            }
            int count = physicalCores > 0 ? physicalCores : coVals.Length;
            if (count <= 0 || coVals.Length != count)
            {
                return null;
            }
            int buf = DefaultSafetyBufferForProfile(profileName);
            double bclk = Math.Round(ClampBclk(bclkMhz), 3, MidpointRounding.AwayFromZero);

            List<SiliconCoreObservation> coreObsList = new List<SiliconCoreObservation>(count);
            double sum = 0.0;
            for (int i = 0; i < count; i++)
            {
                int f = coVals[i];
                int c = f - buf;
                int d = c;
                int r = Math.Min(d, c - 3);
                SiliconCoreObservation co = new SiliconCoreObservation();
                co.LogicalCore = i;
                co.FinalCo = f;
                co.CombCo = c;
                co.DeepCo = d;
                co.RoughCo = r;
                co.LastFailedStageIdx = -1;
                coreObsList.Add(co);
                sum += f;
            }

            SiliconVfObservation obs = new SiliconVfObservation();
            obs.Source = source ?? string.Empty;
            obs.CpuName = NormalizeCpuName(cpuName);
            obs.Cpuid = NormalizeCpuid8(cpuid);
            obs.PhysicalCores = count;
            obs.BclkMhz = bclk;
            obs.ProfileName = profileName ?? string.Empty;
            obs.ProfileDepth = GetProfileDepth(profileName);
            obs.SafetyBufferCo = buf;
            obs.HasFullStageData = false;
            obs.Simulated = simulated;
            obs.TimestampUtc = timestampUtc ?? string.Empty;
            obs.InitialFmaxMhz = initialFmaxMhz;
            obs.Cores = coreObsList;
            obs.AvgFinalCo = sum / count;
            return obs;
        }

        public static List<SiliconVfObservation> HarvestObservations(
            string dataRoot,
            string stateDirOverride,
            string profilesDirOverride,
            CpuIdentity targetCpu,
            bool includeSimulated)
        {
            List<SiliconVfObservation> results = new List<SiliconVfObservation>();
            if (targetCpu == null)
            {
                return results;
            }

            string stateDir = !string.IsNullOrEmpty(stateDirOverride)
                ? stateDirOverride
                : (!string.IsNullOrEmpty(dataRoot) ? Path.Combine(dataRoot, "state") : string.Empty);

            string profilesDir = !string.IsNullOrEmpty(profilesDirOverride)
                ? profilesDirOverride
                : StateService.ResolveProfilesDir(dataRoot, stateDirOverride);

            // (a) Saved profiles (profiles\*.json where embedded state status == COMPLETED)
            if (!string.IsNullOrEmpty(profilesDir) && Directory.Exists(profilesDir))
            {
                try
                {
                    string[] files = Directory.GetFiles(profilesDir, "*.json", SearchOption.TopDirectoryOnly);
                    Array.Sort(files, StringComparer.OrdinalIgnoreCase);
                    for (int i = 0; i < files.Length; i++)
                    {
                        string file = files[i];
                        string fname = Path.GetFileName(file);
                        if (string.IsNullOrEmpty(fname) || fname.IndexOf(".tmp.", StringComparison.OrdinalIgnoreCase) >= 0)
                        {
                            continue;
                        }
                        IDictionary<string, object> doc = StateService.ParseJsonObject(StateService.ReadTextShared(file));
                        if (doc == null) continue;

                        IDictionary<string, object> rawState = StateService.GetDict(doc, "state");
                        if (rawState == null) continue;

                        SiliconVfObservation obs = ParseObservationFromStateDict(
                            rawState,
                            "profile",
                            StateService.GetNullableDouble(doc, "bclkMhz"),
                            StateService.GetString(doc, "tuningProfile", string.Empty),
                            StateService.GetString(doc, "cpuName", string.Empty),
                            StateService.GetString(doc, "cpuid", string.Empty),
                            StateService.GetInt(doc, "physicalCores", 0),
                            StateService.GetString(doc, "coSummary", string.Empty),
                            StateService.GetString(doc, "savedUtc", string.Empty),
                            StateService.GetInt(doc, "fmaxMhz", 0));

                        if (obs == null) continue;
                        if (obs.Simulated && !includeSimulated) continue;
                        if (!IsHardwareStrictMatch(obs.CpuName, obs.Cpuid, obs.PhysicalCores, targetCpu)) continue;
                        results.Add(obs);
                    }
                }
                catch
                {
                }
            }

            // (b) Run history (state\run_history.json)
            if (!string.IsNullOrEmpty(stateDir))
            {
                string histPath = Path.Combine(stateDir, "run_history.json");
                if (File.Exists(histPath))
                {
                    try
                    {
                        object[] arr = StateService.ParseJsonArray(StateService.ReadTextShared(histPath));
                        for (int i = 0; i < arr.Length; i++)
                        {
                            IDictionary<string, object> item = arr[i] as IDictionary<string, object>;
                            if (item == null) continue;
                            SiliconVfObservation obs = ParseObservationFromRunHistoryDict(item);
                            if (obs == null) continue;
                            if (obs.Simulated && !includeSimulated) continue;
                            if (!IsHardwareStrictMatch(obs.CpuName, obs.Cpuid, obs.PhysicalCores, targetCpu)) continue;
                            results.Add(obs);
                        }
                    }
                    catch
                    {
                    }
                }

                // (c) Current state (state\state.json if COMPLETED)
                string statePath = Path.Combine(stateDir, "state.json");
                if (File.Exists(statePath))
                {
                    try
                    {
                        IDictionary<string, object> stDoc = StateService.ParseJsonObject(StateService.ReadTextShared(statePath));
                        if (stDoc != null)
                        {
                            SiliconVfObservation obs = ParseObservationFromStateDict(
                                stDoc,
                                "state",
                                null,
                                string.Empty,
                                string.Empty,
                                string.Empty,
                                0,
                                string.Empty,
                                string.Empty,
                                0);
                            if (obs != null && (!obs.Simulated || includeSimulated) &&
                                IsHardwareStrictMatch(obs.CpuName, obs.Cpuid, obs.PhysicalCores, targetCpu))
                            {
                                results.Add(obs);
                            }
                        }
                    }
                    catch
                    {
                    }
                }
            }

            return results;
        }

        private static int CompareObservationPriority(SiliconVfObservation a, SiliconVfObservation b)
        {
            if (a.HasFullStageData != b.HasFullStageData)
            {
                return a.HasFullStageData ? -1 : 1;
            }
            if (a.ProfileDepth != b.ProfileDepth)
            {
                return b.ProfileDepth.CompareTo(a.ProfileDepth);
            }
            DateTime ta;
            DateTime tb;
            bool ha = StateService.TryParseUtcTimestamp(a.TimestampUtc, out ta);
            bool hb = StateService.TryParseUtcTimestamp(b.TimestampUtc, out tb);
            if (ha && hb)
            {
                int cmp = tb.CompareTo(ta);
                if (cmp != 0) return cmp;
            }
            else if (ha != hb)
            {
                return ha ? -1 : 1;
            }
            int srcA = SourceRank(a.Source);
            int srcB = SourceRank(b.Source);
            if (srcA != srcB)
            {
                return srcB.CompareTo(srcA);
            }
            return a.BclkMhz.CompareTo(b.BclkMhz);
        }

        private static int SourceRank(string source)
        {
            if (string.Equals(source, "profile", StringComparison.OrdinalIgnoreCase)) return 3;
            if (string.Equals(source, "state", StringComparison.OrdinalIgnoreCase)) return 2;
            if (string.Equals(source, "history", StringComparison.OrdinalIgnoreCase)) return 1;
            return 0;
        }

        public static SiliconVfModel BuildModelFromDataRoot(
            string dataRoot,
            string stateDirOverride,
            string profilesDirOverride,
            CpuIdentity targetCpu,
            double liveBclkMhz,
            int coMin,
            int coMax,
            int initialFmaxMhz,
            bool includeSimulated)
        {
            List<SiliconVfObservation> obs = HarvestObservations(
                dataRoot,
                stateDirOverride,
                profilesDirOverride,
                targetCpu,
                includeSimulated);

            return BuildModel(obs, targetCpu, liveBclkMhz, coMin, coMax, initialFmaxMhz, includeSimulated);
        }

        private static string BuildObservationDedupKey(SiliconVfObservation o)
        {
            string tsKey = string.Empty;
            if (!string.IsNullOrEmpty(o.TimestampUtc))
            {
                DateTime dt;
                if (StateService.TryParseUtcTimestamp(o.TimestampUtc, out dt))
                {
                    tsKey = dt.ToString("yyyy-MM-ddTHH:mm:ss", CultureInfo.InvariantCulture);
                }
                else
                {
                    string trimmed = o.TimestampUtc.Trim();
                    tsKey = trimmed.Length >= 19 ? trimmed.Substring(0, 19) : trimmed;
                }
            }
            StringBuilder coSig = new StringBuilder();
            if (o.Cores != null)
            {
                for (int i = 0; i < o.Cores.Count; i++)
                {
                    if (i > 0) coSig.Append(',');
                    coSig.AppendFormat(CultureInfo.InvariantCulture, "{0}:{1}", o.Cores[i].LogicalCore, o.Cores[i].FinalCo);
                }
            }
            return string.Format(
                CultureInfo.InvariantCulture,
                "{0:F2}|{1}|{2}|{3}",
                o.BclkMhz,
                (o.ProfileName ?? string.Empty).Trim().ToUpperInvariant(),
                tsKey,
                coSig.ToString());
        }

        public static SiliconVfModel BuildModel(
            List<SiliconVfObservation> rawObservations,
            CpuIdentity targetCpu,
            double liveBclkMhz,
            int coMin,
            int coMax,
            int initialFmaxMhz,
            bool includeSimulated)
        {
            SiliconVfModel model = new SiliconVfModel();
            model.LiveBclkMhz = Math.Round(ClampBclk(liveBclkMhz), 3, MidpointRounding.AwayFromZero);
            model.CoMin = coMin;
            model.CoMax = coMax;
            model.InitialFmaxMhz = initialFmaxMhz;
            if (targetCpu != null)
            {
                model.CpuName = NormalizeCpuName(targetCpu.CpuName);
                model.Cpuid = NormalizeCpuid8(targetCpu.Cpuid);
                model.PhysicalCores = targetCpu.PhysicalCores;
            }

            List<SiliconVfObservation> filtered = new List<SiliconVfObservation>();
            if (rawObservations != null)
            {
                for (int i = 0; i < rawObservations.Count; i++)
                {
                    SiliconVfObservation o = rawObservations[i];
                    if (o == null || o.Cores == null || o.Cores.Count == 0) continue;
                    if (o.Simulated && !includeSimulated) continue;
                    if (targetCpu != null && !IsHardwareStrictMatch(o.CpuName, o.Cpuid, o.PhysicalCores, targetCpu)) continue;
                    if (o.Cores.Count != o.PhysicalCores) continue;
                    filtered.Add(o);
                }
            }

            if (filtered.Count == 0)
            {
                model.RunCount = 0;
                model.HasHistory = false;
                model.LivePrediction = PredictAtBclk(model, model.LiveBclkMhz, coMin, coMax, initialFmaxMhz);
                return model;
            }

            // Determine physical core count if targetCpu had 0
            if (model.PhysicalCores <= 0)
            {
                model.PhysicalCores = filtered[0].PhysicalCores;
            }

            // Sort candidates by priority (full stage data > profile depth > newest timestamp)
            filtered.Sort(CompareObservationPriority);

            // Deduplicate identical runs across state.json, profiles\*.json, and run_history.json
            List<SiliconVfObservation> deduped = new List<SiliconVfObservation>(filtered.Count);
            HashSet<string> seenRunKeys = new HashSet<string>(StringComparer.Ordinal);
            for (int i = 0; i < filtered.Count; i++)
            {
                SiliconVfObservation cand = filtered[i];
                if (cand.PhysicalCores != model.PhysicalCores) continue;
                string dedupKey = BuildObservationDedupKey(cand);
                if (seenRunKeys.Add(dedupKey))
                {
                    deduped.Add(cand);
                }
            }

            model.RunCount = deduped.Count;

            // Consolidate knots within |Δbclk| <= 0.12 MHz
            List<SiliconVfObservation> knots = new List<SiliconVfObservation>();
            for (int i = 0; i < deduped.Count; i++)
            {
                SiliconVfObservation cand = deduped[i];
                bool merged = false;
                for (int k = 0; k < knots.Count; k++)
                {
                    if (Math.Abs(knots[k].BclkMhz - cand.BclkMhz) <= 0.12)
                    {
                        merged = true;
                        break;
                    }
                }
                if (!merged)
                {
                    knots.Add(cand);
                }
            }

            if (knots.Count == 0)
            {
                model.HasHistory = false;
                model.LivePrediction = PredictAtBclk(model, model.LiveBclkMhz, coMin, coMax, initialFmaxMhz);
                return model;
            }

            // Infer InitialFmaxMhz if caller passed 0
            if (model.InitialFmaxMhz <= 0)
            {
                for (int i = 0; i < knots.Count; i++)
                {
                    if (knots[i].InitialFmaxMhz > 0)
                    {
                        model.InitialFmaxMhz = knots[i].InitialFmaxMhz;
                        break;
                    }
                }
            }

            // Sort knots ascending by bclkMhz
            knots.Sort(delegate(SiliconVfObservation a, SiliconVfObservation b)
            {
                return a.BclkMhz.CompareTo(b.BclkMhz);
            });

            model.HasHistory = true;
            model.Knots = knots;
            model.KnotCount = knots.Count;
            model.SourceBclks = new List<double>(knots.Count);
            for (int m = 0; m < knots.Count; m++)
            {
                model.SourceBclks.Add(knots[m].BclkMhz);
            }

            int nCores = model.PhysicalCores;

            // Pre-parse knot UTC timestamps once for killer-stage tie-breaking
            long[] knotTicks = new long[knots.Count];
            for (int m = 0; m < knots.Count; m++)
            {
                DateTime dt;
                knotTicks[m] = StateService.TryParseUtcTimestamp(knots[m].TimestampUtc, out dt) ? dt.Ticks : 0L;
            }

            // Per-core relative strength ranking: coreRelDelta[i] = avg_m(finalCo[m,i] - avgFinal[m])
            // and killerStage[i]: most frequent valid lastFailedStageIdx in 0..4 across knots (tie-break: newest UTC timestamp)
            for (int i = 0; i < nCores; i++)
            {
                double relSum = 0.0;
                int[] stageCounts = new int[5];
                long[] stageLatestTicks = new long[5];
                for (int s = 0; s < 5; s++) stageLatestTicks[s] = long.MinValue;

                for (int m = 0; m < knots.Count; m++)
                {
                    SiliconCoreObservation cObs = knots[m].Cores[i];
                    relSum += (cObs.FinalCo - knots[m].AvgFinalCo);
                    int fIdx = cObs.LastFailedStageIdx;
                    if (fIdx >= 0 && fIdx <= 4)
                    {
                        stageCounts[fIdx]++;
                        if (knotTicks[m] > stageLatestTicks[fIdx])
                        {
                            stageLatestTicks[fIdx] = knotTicks[m];
                        }
                    }
                }

                model.CoreRelDelta[i] = relSum / knots.Count;

                int bestStage = -1;
                int bestCount = 0;
                long bestTicks = long.MinValue;
                for (int s = 0; s < 5; s++)
                {
                    if (stageCounts[s] > bestCount ||
                        (stageCounts[s] > 0 && stageCounts[s] == bestCount && stageLatestTicks[s] > bestTicks))
                    {
                        bestCount = stageCounts[s];
                        bestTicks = stageLatestTicks[s];
                        bestStage = s;
                    }
                }
                model.CoreKillerStageIdx[i] = bestStage;
            }

            ComputeCoreRankings(model);
            SolveSweetSpots(model);
            model.LivePrediction = PredictAtBclk(model, model.LiveBclkMhz, model.CoMin, model.CoMax, model.InitialFmaxMhz);
            return model;
        }

        private static void ComputeCoreRankings(SiliconVfModel model)
        {
            model.StrongestCores.Clear();
            model.BottleneckCores.Clear();

            int nCores = model.PhysicalCores;
            if (nCores <= 0 || model.CoreRelDelta.Count == 0)
            {
                return;
            }

            List<int> coreIndices = new List<int>(nCores);
            double minRel = double.MaxValue;
            double maxRel = double.MinValue;
            for (int i = 0; i < nCores; i++)
            {
                double r;
                if (!model.CoreRelDelta.TryGetValue(i, out r)) r = 0.0;
                if (r < minRel) minRel = r;
                if (r > maxRel) maxRel = r;
                coreIndices.Add(i);
            }

            if ((maxRel - minRel) < 0.5)
            {
                return;
            }

            int maxPick = Math.Min(2, Math.Max(1, nCores / 2));

            // Strongest: lowest coreRelDelta ascending (tie-break logicalCore asc), within 0.35 of min
            List<int> asc = new List<int>(coreIndices);
            asc.Sort(delegate(int a, int b)
            {
                double ra = model.CoreRelDelta[a];
                double rb = model.CoreRelDelta[b];
                int cmp = ra.CompareTo(rb);
                return cmp != 0 ? cmp : a.CompareTo(b);
            });
            for (int i = 0; i < asc.Count && model.StrongestCores.Count < maxPick; i++)
            {
                int idx = asc[i];
                if ((model.CoreRelDelta[idx] - minRel) <= 0.3500001)
                {
                    model.StrongestCores.Add(idx);
                }
            }

            // Bottleneck: highest coreRelDelta descending (tie-break logicalCore asc), within 0.35 of max
            List<int> desc = new List<int>(coreIndices);
            desc.Sort(delegate(int a, int b)
            {
                double ra = model.CoreRelDelta[a];
                double rb = model.CoreRelDelta[b];
                int cmp = rb.CompareTo(ra);
                return cmp != 0 ? cmp : a.CompareTo(b);
            });
            for (int i = 0; i < desc.Count && model.BottleneckCores.Count < maxPick; i++)
            {
                int idx = desc[i];
                if ((maxRel - model.CoreRelDelta[idx]) <= 0.3500001)
                {
                    model.BottleneckCores.Add(idx);
                }
            }
        }

        private static void EvaluateContinuousAtBclk(
            SiliconVfModel model,
            double targetBclk,
            out double[] roughDbl,
            out double[] deepDbl,
            out double[] combDbl,
            out double[] finalDbl,
            out string confidence,
            out int uncertaintyCo)
        {
            int nCores = model.PhysicalCores;
            roughDbl = new double[nCores];
            deepDbl = new double[nCores];
            combDbl = new double[nCores];
            finalDbl = new double[nCores];

            int mCount = model.Knots.Count;
            double phiTarget = VfDemandBasisCo(targetBclk);

            if (mCount == 1)
            {
                SiliconVfObservation k0 = model.Knots[0];
                double dPhi = phiTarget - VfDemandBasisCo(k0.BclkMhz);
                for (int i = 0; i < nCores; i++)
                {
                    SiliconCoreObservation c0 = k0.Cores[i];
                    roughDbl[i] = c0.RoughCo + dPhi;
                    deepDbl[i] = c0.DeepCo + dPhi;
                    combDbl[i] = c0.CombCo + dPhi;
                    finalDbl[i] = c0.FinalCo + dPhi;
                }
                double dist = Math.Abs(targetBclk - k0.BclkMhz);
                confidence = (dist <= 0.15) ? "High" : "Medium";
                uncertaintyCo = (dist <= 0.15) ? 2 : 4;
                return;
            }

            double bFirst = model.Knots[0].BclkMhz;
            double bLast = model.Knots[mCount - 1].BclkMhz;

            if (targetBclk >= bFirst && targetBclk <= bLast)
            {
                int k = 0;
                for (int idx = 0; idx < mCount - 1; idx++)
                {
                    if (targetBclk >= model.Knots[idx].BclkMhz && targetBclk <= model.Knots[idx + 1].BclkMhz)
                    {
                        k = idx;
                        break;
                    }
                }
                SiliconVfObservation kLow = model.Knots[k];
                SiliconVfObservation kHigh = model.Knots[k + 1];
                double phiLow = VfDemandBasisCo(kLow.BclkMhz);
                double phiHigh = VfDemandBasisCo(kHigh.BclkMhz);
                double t = (phiTarget - phiLow) / Math.Max(0.01, phiHigh - phiLow);

                for (int i = 0; i < nCores; i++)
                {
                    SiliconCoreObservation cLow = kLow.Cores[i];
                    SiliconCoreObservation cHigh = kHigh.Cores[i];
                    roughDbl[i] = cLow.RoughCo + (t * (cHigh.RoughCo - cLow.RoughCo));
                    deepDbl[i] = cLow.DeepCo + (t * (cHigh.DeepCo - cLow.DeepCo));
                    combDbl[i] = cLow.CombCo + (t * (cHigh.CombCo - cLow.CombCo));
                    finalDbl[i] = cLow.FinalCo + (t * (cHigh.FinalCo - cLow.FinalCo));
                }
                confidence = "High";
                uncertaintyCo = 2;
                return;
            }

            // Extrapolation outside [bFirst, bLast]
            double phiFirst = VfDemandBasisCo(bFirst);
            double phiLast = VfDemandBasisCo(bLast);
            double rawAlpha = (model.Knots[mCount - 1].AvgFinalCo - model.Knots[0].AvgFinalCo) / Math.Max(1.0, phiLast - phiFirst);
            double chipAlpha = ClampDouble(rawAlpha, 0.65, 1.45);

            int edge = (targetBclk < bFirst) ? 0 : (mCount - 1);
            SiliconVfObservation kEdge = model.Knots[edge];
            double dPhiEdge = phiTarget - VfDemandBasisCo(kEdge.BclkMhz);

            for (int i = 0; i < nCores; i++)
            {
                SiliconCoreObservation cEdge = kEdge.Cores[i];
                roughDbl[i] = cEdge.RoughCo + (chipAlpha * dPhiEdge);
                deepDbl[i] = cEdge.DeepCo + (chipAlpha * dPhiEdge);
                combDbl[i] = cEdge.CombCo + (chipAlpha * dPhiEdge);
                finalDbl[i] = cEdge.FinalCo + (chipAlpha * dPhiEdge);
            }

            double edgeDist = Math.Abs(targetBclk - kEdge.BclkMhz);
            confidence = (edgeDist <= 1.5) ? "Medium-High" : "Medium";
            uncertaintyCo = (edgeDist <= 1.5) ? 3 : 4;
        }

        private static void SolveSweetSpots(SiliconVfModel model)
        {
            if (model == null || !model.HasHistory || model.Knots.Count == 0 || model.PhysicalCores <= 0)
            {
                return;
            }

            bool foundZeroWeakest = false;
            double bestZeroWeakestB = 100.0;

            double bestZeroMeanAbs = double.MaxValue;
            double bestZeroMeanB = 100.0;

            bool foundCeiling = false;
            double ceilingB = 0.0;

            int nCores = model.PhysicalCores;
            for (int step = 0; step <= 140; step++)
            {
                double b = Math.Round(100.0 + (step * 0.05), 2, MidpointRounding.AwayFromZero);
                double[] rDbl;
                double[] dDbl;
                double[] cDbl;
                double[] fDbl;
                string conf;
                int unc;
                EvaluateContinuousAtBclk(model, b, out rDbl, out dDbl, out cDbl, out fDbl, out conf, out unc);

                double maxFinal = double.MinValue;
                double sumFinal = 0.0;
                for (int i = 0; i < nCores; i++)
                {
                    double fv = fDbl[i];
                    if (fv > maxFinal) maxFinal = fv;
                    sumFinal += fv;
                }
                double avgFinal = sumFinal / nCores;

                if (maxFinal <= 0.0)
                {
                    foundZeroWeakest = true;
                    bestZeroWeakestB = b;
                }

                double absAvg = Math.Abs(avgFinal);
                if (absAvg < bestZeroMeanAbs)
                {
                    bestZeroMeanAbs = absAvg;
                    bestZeroMeanB = b;
                }

                if (!foundCeiling && maxFinal > 15.0)
                {
                    foundCeiling = true;
                    ceilingB = b;
                }
            }

            double weakestRounded = foundZeroWeakest ? RoundOneDecimalAwayFromZero(bestZeroWeakestB) : 100.0;
            if (weakestRounded < 100.0) weakestRounded = 100.0;
            model.SweetSpotZeroWeakestBclk = weakestRounded;
            model.SweetSpotZeroMeanBclk = RoundOneDecimalAwayFromZero(bestZeroMeanB);
            model.CeilingLimitBclk = foundCeiling ? RoundOneDecimalAwayFromZero(ceilingB) : 0.0;
        }

        public static SiliconVfPrediction PredictAtBclk(SiliconVfModel model, double targetBclkMhz)
        {
            if (model == null)
            {
                return new SiliconVfPrediction();
            }
            return PredictAtBclk(model, targetBclkMhz, model.CoMin, model.CoMax, model.InitialFmaxMhz);
        }

        public static SiliconVfPrediction PredictAtBclk(
            SiliconVfModel model,
            double targetBclkMhz,
            int coMin,
            int coMax,
            int initialFmaxMhz)
        {
            double clampedBclk = Math.Round(ClampBclk(targetBclkMhz), 3, MidpointRounding.AwayFromZero);
            int effCoMax = (clampedBclk > 100.5) ? Math.Max(coMax, 15) : coMax;

            SiliconVfPrediction pred = new SiliconVfPrediction();
            pred.TargetBclkMhz = clampedBclk;
            pred.EffectiveCoMax = effCoMax;
            pred.PredictedPeakFmaxMhz = (initialFmaxMhz > 0)
                ? RoundAwayFromZero(initialFmaxMhz * (clampedBclk / 100.0))
                : 0;

            if (model == null || !model.HasHistory || model.Knots.Count == 0 || model.PhysicalCores <= 0)
            {
                pred.HasHistory = false;
                pred.Confidence = "None";
                return pred;
            }

            double[] roughDbl;
            double[] deepDbl;
            double[] combDbl;
            double[] finalDbl;
            string confidence;
            int uncertaintyCo;

            EvaluateContinuousAtBclk(
                model,
                clampedBclk,
                out roughDbl,
                out deepDbl,
                out combDbl,
                out finalDbl,
                out confidence,
                out uncertaintyCo);

            int nCores = model.PhysicalCores;
            int exceedsCeiling = 0;
            double predFinalSum = 0.0;

            for (int i = 0; i < nCores; i++)
            {
                int uRough = RoundAwayFromZero(roughDbl[i]);
                int uDeep = RoundAwayFromZero(deepDbl[i]);
                int uComb = RoundAwayFromZero(combDbl[i]);
                int uFinal = RoundAwayFromZero(finalDbl[i]);

                int pRough = ClampInt(uRough, coMin, effCoMax);
                int pDeep = ClampInt(uDeep, coMin, effCoMax);
                int pComb = ClampInt(uComb, coMin, effCoMax);
                int pFinal = ClampInt(uFinal, coMin, effCoMax);

                if (uFinal > effCoMax)
                {
                    exceedsCeiling++;
                }

                double relDelta;
                if (!model.CoreRelDelta.TryGetValue(i, out relDelta)) relDelta = 0.0;
                int killer;
                if (!model.CoreKillerStageIdx.TryGetValue(i, out killer)) killer = -1;

                SiliconCorePrediction cp = new SiliconCorePrediction();
                cp.LogicalCore = i;
                cp.UnclampedRough = uRough;
                cp.UnclampedDeep = uDeep;
                cp.UnclampedComb = uComb;
                cp.UnclampedFinal = uFinal;
                cp.PredRough = pRough;
                cp.PredDeep = pDeep;
                cp.PredComb = pComb;
                cp.PredFinal = pFinal;
                cp.RelDelta = Math.Round(relDelta, 2, MidpointRounding.AwayFromZero);
                cp.KillerStageIdx = killer;
                pred.PredictedCores.Add(cp);
                predFinalSum += pFinal;
            }

            pred.HasHistory = true;
            pred.Confidence = confidence;
            pred.UncertaintyCo = uncertaintyCo;
            pred.ExceedsCeilingCores = exceedsCeiling;
            pred.PredictedAvgFinalCo = Math.Round(predFinalSum / nCores, 2, MidpointRounding.AwayFromZero);
            return pred;
        }
    }
}
