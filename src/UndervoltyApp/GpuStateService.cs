using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.Text;
using System.Threading;
using System.Web.Script.Serialization;

namespace Undervolty.App
{
    public static class GpuStateService
    {
        public const string GpuBootTaskName = "Undervolty-ApplyGpuBootProfile";

        private static JavaScriptSerializer CreateSerializer()
        {
            JavaScriptSerializer ser = new JavaScriptSerializer();
            ser.MaxJsonLength = 16 * 1024 * 1024;
            return ser;
        }

        public static string GetGpuStateFilePath(string stateDir)
        {
            return Path.Combine(stateDir, "gpu_state.json");
        }

        public static string GetGpuStopFlagPath(string stateDir)
        {
            return Path.Combine(stateDir, "gpu_stop.flag");
        }

        public static string GetGpuPreCommitGuardPath(string stateDir)
        {
            return Path.Combine(stateDir, "gpu_precommit_guard.json");
        }

        public static string GetGpuBootMetaPath(string stateDir)
        {
            return Path.Combine(stateDir, "gpu_boot_auto_apply.json");
        }

        public static string GetGpuProfilesDir(string profilesDir)
        {
            if (string.IsNullOrEmpty(profilesDir)) return string.Empty;
            string leaf = Path.GetFileName(profilesDir.TrimEnd(Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar));
            if (string.Equals(leaf, "gpu", StringComparison.OrdinalIgnoreCase))
            {
                return profilesDir;
            }
            return Path.Combine(profilesDir, "gpu");
        }

        public static void SaveJsonWriteThrough(string path, object data)
        {
            string dir = Path.GetDirectoryName(path);
            if (!string.IsNullOrEmpty(dir) && !Directory.Exists(dir))
            {
                Directory.CreateDirectory(dir);
            }

            string json = CreateSerializer().Serialize(data);
            string tmp = path + ".tmp." + Process.GetCurrentProcess().Id.ToString(CultureInfo.InvariantCulture) + "." + Guid.NewGuid().ToString("N").Substring(0, 8);
            byte[] utf8 = new UTF8Encoding(false).GetBytes(json);

            try
            {
                using (FileStream fs = new FileStream(tmp, FileMode.Create, FileAccess.Write, FileShare.None, 4096, FileOptions.WriteThrough))
                {
                    fs.Write(utf8, 0, utf8.Length);
                    fs.Flush(true);
                }
                NativeMethods.MoveReplaceWriteThrough(tmp, path);
            }
            catch
            {
                try { if (File.Exists(tmp)) File.Delete(tmp); } catch { }
                throw;
            }
        }

        public static IDictionary<string, object> ReadJsonDictShared(string path)
        {
            if (string.IsNullOrEmpty(path) || !File.Exists(path)) return null;
            for (int attempt = 0; attempt < 3; attempt++)
            {
                try
                {
                    string raw;
                    using (FileStream fs = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete))
                    using (StreamReader sr = new StreamReader(fs, Encoding.UTF8))
                    {
                        raw = sr.ReadToEnd();
                    }
                    if (string.IsNullOrWhiteSpace(raw)) return null;
                    return CreateSerializer().DeserializeObject(raw) as IDictionary<string, object>;
                }
                catch
                {
                    if (attempt < 2) Thread.Sleep(40);
                }
            }
            return null;
        }

        private static string GetStr(IDictionary<string, object> d, string key, string fallback)
        {
            if (d == null || !d.ContainsKey(key) || d[key] == null) return fallback;
            return Convert.ToString(d[key], CultureInfo.InvariantCulture) ?? fallback;
        }

        private static bool GetBool(IDictionary<string, object> d, string key, bool fallback)
        {
            if (d == null || !d.ContainsKey(key) || d[key] == null) return fallback;
            try { return Convert.ToBoolean(d[key], CultureInfo.InvariantCulture); }
            catch { return fallback; }
        }

        private static int GetInt(IDictionary<string, object> d, string key, int fallback)
        {
            if (d == null || !d.ContainsKey(key) || d[key] == null) return fallback;
            try { return Convert.ToInt32(Math.Round(Convert.ToDouble(d[key], CultureInfo.InvariantCulture))); }
            catch { return fallback; }
        }

        private static int? GetNullableInt(IDictionary<string, object> d, string key)
        {
            if (d == null || !d.ContainsKey(key) || d[key] == null) return null;
            try { return Convert.ToInt32(Math.Round(Convert.ToDouble(d[key], CultureInfo.InvariantCulture))); }
            catch { return null; }
        }

        private static double GetDouble(IDictionary<string, object> d, string key, double fallback)
        {
            if (d == null || !d.ContainsKey(key) || d[key] == null) return fallback;
            try { return Convert.ToDouble(d[key], CultureInfo.InvariantCulture); }
            catch { return fallback; }
        }

        private static double? GetNullableDouble(IDictionary<string, object> d, string key)
        {
            if (d == null || !d.ContainsKey(key) || d[key] == null) return null;
            try { return Convert.ToDouble(d[key], CultureInfo.InvariantCulture); }
            catch { return null; }
        }

        private static IDictionary<string, object> GetDict(IDictionary<string, object> d, string key)
        {
            if (d == null || !d.ContainsKey(key)) return null;
            return d[key] as IDictionary<string, object>;
        }

        public static string MakeSlug(string name)
        {
            string s = string.IsNullOrEmpty(name) ? string.Empty : name.Trim().ToLowerInvariant();
            StringBuilder sb = new StringBuilder();
            bool prevDash = false;
            for (int i = 0; i < s.Length; i++)
            {
                char ch = s[i];
                bool ok = (ch >= 'a' && ch <= 'z') || (ch >= '0' && ch <= '9');
                if (ok)
                {
                    sb.Append(ch);
                    prevDash = false;
                }
                else if (!prevDash && sb.Length > 0)
                {
                    sb.Append('-');
                    prevDash = true;
                }
            }
            string res = sb.ToString().Trim('-');
            if (res.Length == 0) res = "gpu-profile";
            if (res.Length > 63) res = res.Substring(0, 63).TrimEnd('-');
            return res;
        }

        public static void RequestStopDiscovery(string stateDir)
        {
            if (string.IsNullOrEmpty(stateDir)) return;
            if (!Directory.Exists(stateDir)) Directory.CreateDirectory(stateDir);
            string p = GetGpuStopFlagPath(stateDir);
            File.WriteAllText(p, DateTime.UtcNow.ToString("O", CultureInfo.InvariantCulture), new UTF8Encoding(false));
        }

        public static void ClearStopFlag(string stateDir)
        {
            if (string.IsNullOrEmpty(stateDir)) return;
            string p = GetGpuStopFlagPath(stateDir);
            try { if (File.Exists(p)) File.Delete(p); } catch { }
        }

        public static bool IsStopRequested(string stateDir)
        {
            if (string.IsNullOrEmpty(stateDir)) return false;
            return File.Exists(GetGpuStopFlagPath(stateDir));
        }

        public static GpuPreCommitGuard ArmPreCommitGuard(string stateDir, string context, GpuCapabilities caps, GpuTuningSettings settings)
        {
            GpuPreCommitGuard g = new GpuPreCommitGuard();
            g.Exists = true;
            g.Status = "ARMED";
            g.Context = context ?? "apply";
            g.CommittedUtc = DateTime.UtcNow.ToString("O", CultureInfo.InvariantCulture);
            g.GpuName = caps != null ? (caps.GpuName ?? string.Empty) : string.Empty;
            g.PciDeviceId = caps != null ? (caps.PciDeviceId ?? string.Empty) : string.Empty;
            if (settings != null)
            {
                g.CoreClockOffsetMhz = settings.CoreClockOffsetMhz;
                g.MaxLockedClockMhz = settings.MaxLockedClockMhz;
                g.MemClockOffsetMhz = settings.MemClockOffsetMhz;
                g.PowerLimitWatts = settings.PowerLimitWatts;
            }
            SavePreCommitGuard(stateDir, g);
            return g;
        }

        public static void ClearPreCommitGuard(string stateDir, string reason)
        {
            GpuPreCommitGuard g = LoadPreCommitGuard(stateDir);
            g.Exists = true;
            g.Status = "CLEAR";
            g.ClearedUtc = DateTime.UtcNow.ToString("O", CultureInfo.InvariantCulture);
            g.Reason = reason ?? "Verified stable";
            SavePreCommitGuard(stateDir, g);
        }

        public static void TripPreCommitGuard(string stateDir, string reason)
        {
            GpuPreCommitGuard g = LoadPreCommitGuard(stateDir);
            g.Exists = true;
            g.Status = "TRIPPED";
            g.Reason = reason ?? "Previous GPU commit was interrupted before verification.";
            SavePreCommitGuard(stateDir, g);
        }

        private static void SavePreCommitGuard(string stateDir, GpuPreCommitGuard g)
        {
            Dictionary<string, object> doc = new Dictionary<string, object>();
            doc["schemaVersion"] = 1;
            doc["status"] = g.Status;
            doc["context"] = g.Context;
            doc["committedUtc"] = g.CommittedUtc;
            doc["clearedUtc"] = g.ClearedUtc;
            doc["gpuName"] = g.GpuName;
            doc["pciDeviceId"] = g.PciDeviceId;
            doc["coreClockOffsetMhz"] = g.CoreClockOffsetMhz;
            doc["maxLockedClockMhz"] = g.MaxLockedClockMhz;
            doc["memClockOffsetMhz"] = g.MemClockOffsetMhz;
            doc["powerLimitWatts"] = g.PowerLimitWatts;
            doc["reason"] = g.Reason;
            SaveJsonWriteThrough(GetGpuPreCommitGuardPath(stateDir), doc);
        }

        public static GpuPreCommitGuard LoadPreCommitGuard(string stateDir)
        {
            GpuPreCommitGuard g = new GpuPreCommitGuard();
            if (string.IsNullOrEmpty(stateDir)) return g;
            IDictionary<string, object> d = ReadJsonDictShared(GetGpuPreCommitGuardPath(stateDir));
            if (d == null) return g;
            g.Exists = true;
            g.Status = GetStr(d, "status", "CLEAR");
            g.Context = GetStr(d, "context", string.Empty);
            g.CommittedUtc = GetStr(d, "committedUtc", string.Empty);
            g.ClearedUtc = GetStr(d, "clearedUtc", string.Empty);
            g.GpuName = GetStr(d, "gpuName", string.Empty);
            g.PciDeviceId = GetStr(d, "pciDeviceId", string.Empty);
            g.CoreClockOffsetMhz = GetInt(d, "coreClockOffsetMhz", 0);
            g.MaxLockedClockMhz = GetNullableInt(d, "maxLockedClockMhz");
            g.MemClockOffsetMhz = GetInt(d, "memClockOffsetMhz", 0);
            g.PowerLimitWatts = GetNullableDouble(d, "powerLimitWatts");
            g.Reason = GetStr(d, "reason", string.Empty);
            return g;
        }

        private static Dictionary<string, object> SerializeMetrics(GpuMetricsSnapshot m)
        {
            Dictionary<string, object> d = new Dictionary<string, object>();
            if (m == null) return d;
            d["coreClockMhz"] = m.CoreClockMhz;
            d["memClockMhz"] = m.MemClockMhz;
            d["voltageMv"] = m.VoltageMv;
            d["powerWatts"] = m.PowerWatts;
            d["tempC"] = m.TempC;
            d["fanPct"] = m.FanPct;
            d["pstate"] = m.Pstate;
            d["computeGflops"] = m.ComputeGflops;
            d["renderScoreFps"] = m.RenderScoreFps;
            d["vramBandwidthGbs"] = m.VramBandwidthGbs;
            d["throughputPerMhz"] = m.ThroughputPerMhz;
            d["clockStretchPct"] = m.ClockStretchPct;
            return d;
        }

        private static GpuMetricsSnapshot ParseMetrics(IDictionary<string, object> d)
        {
            GpuMetricsSnapshot m = new GpuMetricsSnapshot();
            if (d == null) return m;
            m.CoreClockMhz = GetInt(d, "coreClockMhz", 0);
            m.MemClockMhz = GetInt(d, "memClockMhz", 0);
            m.VoltageMv = GetDouble(d, "voltageMv", 0.0);
            m.PowerWatts = GetDouble(d, "powerWatts", GetDouble(d, "powerDrawWatts", 0.0));
            m.TempC = GetDouble(d, "tempC", GetDouble(d, "temperatureC", 0.0));
            m.FanPct = GetInt(d, "fanPct", 0);
            m.Pstate = GetInt(d, "pstate", 0);
            m.ComputeGflops = GetDouble(d, "computeGflops", 0.0);
            m.RenderScoreFps = GetDouble(d, "renderScoreFps", 0.0);
            m.VramBandwidthGbs = GetDouble(d, "vramBandwidthGbs", 0.0);
            m.ThroughputPerMhz = GetDouble(d, "throughputPerMhz", 0.0);
            m.ClockStretchPct = GetDouble(d, "clockStretchPct", 0.0);
            return m;
        }

        private static Dictionary<string, object> SerializeSettings(GpuTuningSettings s)
        {
            Dictionary<string, object> d = new Dictionary<string, object>();
            if (s == null) return d;
            d["coreClockOffsetMhz"] = s.CoreClockOffsetMhz;
            d["maxLockedClockMhz"] = s.MaxLockedClockMhz;
            d["targetVoltageMv"] = s.TargetVoltageMv;
            d["memClockOffsetMhz"] = s.MemClockOffsetMhz;
            d["powerLimitWatts"] = s.PowerLimitWatts;
            d["powerLimitPct"] = s.PowerLimitPct;
            return d;
        }

        private static GpuTuningSettings ParseSettings(IDictionary<string, object> d)
        {
            GpuTuningSettings s = new GpuTuningSettings();
            if (d == null) return s;
            s.CoreClockOffsetMhz = GetInt(d, "coreClockOffsetMhz", 0);
            s.MaxLockedClockMhz = GetNullableInt(d, "maxLockedClockMhz");
            s.TargetVoltageMv = GetNullableInt(d, "targetVoltageMv");
            s.MemClockOffsetMhz = GetInt(d, "memClockOffsetMhz", 0);
            s.PowerLimitWatts = GetNullableDouble(d, "powerLimitWatts");
            s.PowerLimitPct = GetNullableDouble(d, "powerLimitPct");
            return s;
        }

        private static Dictionary<string, object> SerializeCaps(GpuCapabilities c)
        {
            Dictionary<string, object> d = new Dictionary<string, object>();
            if (c == null) return d;
            d["ok"] = c.Ok;
            d["detected"] = c.Detected;
            d["gpuVendor"] = c.GpuVendor;
            d["gpuName"] = c.GpuName;
            d["pciDeviceId"] = c.PciDeviceId;
            d["pciVendorDevice"] = c.PciVendorDevice;
            d["pciBusId"] = c.PciBusId;
            d["driverVersion"] = c.DriverVersion;
            d["nvmlClockOffsetV1Supported"] = c.NvmlClockOffsetV1Supported;
            d["legacyVfOffsetSupported"] = c.LegacyVfOffsetSupported;
            d["vfUndervoltSupported"] = c.VfUndervoltSupported;
            d["nvapiVoltageSupported"] = c.NvapiVoltageSupported;
            d["method"] = c.Method;
            d["currentCoreClockMhz"] = c.CurrentCoreClockMhz;
            d["maxCoreClockMhz"] = c.MaxCoreClockMhz;
            d["currentMemClockMhz"] = c.CurrentMemClockMhz;
            d["maxMemClockMhz"] = c.MaxMemClockMhz;
            d["coreVoltageMv"] = c.CoreVoltageMv;
            d["coreVoltageUv"] = c.CoreVoltageUv;
            d["temperatureC"] = c.TemperatureC;
            d["powerDrawWatts"] = c.PowerDrawWatts;
            d["powerLimitWatts"] = c.PowerLimitWatts;
            d["powerLimitDefaultW"] = c.PowerLimitDefaultW;
            d["powerLimitMinW"] = c.PowerLimitMinW;
            d["powerLimitMaxW"] = c.PowerLimitMaxW;
            d["coreClockOffsetMhz"] = c.CoreClockOffsetMhz;
            d["coreOffsetMinMhz"] = c.CoreOffsetMinMhz;
            d["coreOffsetMaxMhz"] = c.CoreOffsetMaxMhz;
            d["memClockOffsetMhz"] = c.MemClockOffsetMhz;
            d["memOffsetMinMhz"] = c.MemOffsetMinMhz;
            d["memOffsetMaxMhz"] = c.MemOffsetMaxMhz;
            d["performanceState"] = c.PerformanceState;
            d["gpuUtilizationPct"] = c.GpuUtilizationPct;
            d["fanSpeedPct"] = c.FanSpeedPct;
            return d;
        }

        private static GpuCapabilities ParseCaps(IDictionary<string, object> d)
        {
            GpuCapabilities c = new GpuCapabilities();
            if (d == null) return c;
            c.Ok = GetBool(d, "ok", false);
            c.Detected = GetBool(d, "detected", false);
            c.GpuVendor = GetStr(d, "gpuVendor", "Unknown");
            c.GpuName = GetStr(d, "gpuName", string.Empty);
            c.PciDeviceId = GetStr(d, "pciDeviceId", string.Empty);
            c.PciVendorDevice = GetStr(d, "pciVendorDevice", NvmlNvapiNative.NormalizePciIdString(c.PciDeviceId));
            c.PciBusId = GetStr(d, "pciBusId", string.Empty);
            c.DriverVersion = GetStr(d, "driverVersion", string.Empty);
            c.NvmlClockOffsetV1Supported = GetBool(d, "nvmlClockOffsetV1Supported", false);
            c.LegacyVfOffsetSupported = GetBool(d, "legacyVfOffsetSupported", false);
            c.VfUndervoltSupported = GetBool(d, "vfUndervoltSupported", false);
            c.NvapiVoltageSupported = GetBool(d, "nvapiVoltageSupported", false);
            c.Method = GetStr(d, "method", "probe_only");
            c.CurrentCoreClockMhz = GetNullableInt(d, "currentCoreClockMhz");
            c.MaxCoreClockMhz = GetNullableInt(d, "maxCoreClockMhz");
            c.CurrentMemClockMhz = GetNullableInt(d, "currentMemClockMhz");
            c.MaxMemClockMhz = GetNullableInt(d, "maxMemClockMhz");
            c.CoreVoltageMv = GetNullableDouble(d, "coreVoltageMv");
            c.CoreVoltageUv = GetNullableInt(d, "coreVoltageUv");
            c.TemperatureC = GetNullableInt(d, "temperatureC");
            c.PowerDrawWatts = GetNullableDouble(d, "powerDrawWatts");
            c.PowerLimitWatts = GetNullableDouble(d, "powerLimitWatts");
            c.PowerLimitDefaultW = GetNullableDouble(d, "powerLimitDefaultW");
            c.PowerLimitMinW = GetNullableDouble(d, "powerLimitMinW");
            c.PowerLimitMaxW = GetNullableDouble(d, "powerLimitMaxW");
            c.CoreClockOffsetMhz = GetNullableInt(d, "coreClockOffsetMhz");
            c.CoreOffsetMinMhz = GetNullableInt(d, "coreOffsetMinMhz");
            c.CoreOffsetMaxMhz = GetNullableInt(d, "coreOffsetMaxMhz");
            c.MemClockOffsetMhz = GetNullableInt(d, "memClockOffsetMhz");
            c.MemOffsetMinMhz = GetNullableInt(d, "memOffsetMinMhz");
            c.MemOffsetMaxMhz = GetNullableInt(d, "memOffsetMaxMhz");
            c.PerformanceState = GetNullableInt(d, "performanceState");
            c.GpuUtilizationPct = GetNullableInt(d, "gpuUtilizationPct");
            c.FanSpeedPct = GetNullableInt(d, "fanSpeedPct");
            return c;
        }

        public static void SaveDiscoveryState(string stateDir, GpuDiscoveryState state)
        {
            if (string.IsNullOrEmpty(stateDir) || state == null) return;
            state.UpdatedUtc = DateTime.UtcNow.ToString("O", CultureInfo.InvariantCulture);

            List<object> stepList = new List<object>();
            int startIdx = Math.Max(0, state.Steps.Count - 40);
            for (int i = startIdx; i < state.Steps.Count; i++)
            {
                GpuDiscoveryStepRecord st = state.Steps[i];
                Dictionary<string, object> sd = new Dictionary<string, object>();
                sd["timestampUtc"] = st.TimestampUtc;
                sd["phaseIndex"] = st.PhaseIndex;
                sd["phaseName"] = st.PhaseName;
                sd["coreOffsetMhz"] = st.CoreOffsetMhz;
                sd["maxLockedClockMhz"] = st.MaxLockedClockMhz;
                sd["memOffsetMhz"] = st.MemOffsetMhz;
                sd["powerLimitWatts"] = st.PowerLimitWatts;
                sd["outcome"] = st.Outcome;
                sd["detail"] = st.Detail;
                sd["coreClockMhz"] = st.CoreClockMhz;
                sd["voltageMv"] = st.VoltageMv;
                sd["powerWatts"] = st.PowerWatts;
                sd["tempC"] = st.TempC;
                sd["computeGflops"] = st.ComputeGflops;
                sd["renderScoreFps"] = st.RenderScoreFps;
                sd["vramBandwidthGbs"] = st.VramBandwidthGbs;
                stepList.Add(sd);
            }

            Dictionary<string, object> deltaDoc = new Dictionary<string, object>();
            if (state.Delta != null)
            {
                deltaDoc["voltageDeltaMv"] = state.Delta.VoltageDeltaMv;
                deltaDoc["powerDeltaWatts"] = state.Delta.PowerDeltaWatts;
                deltaDoc["powerDeltaPct"] = state.Delta.PowerDeltaPct;
                deltaDoc["tempDeltaC"] = state.Delta.TempDeltaC;
                deltaDoc["perfDeltaPct"] = state.Delta.PerfDeltaPct;
                deltaDoc["clockDeltaMhz"] = state.Delta.ClockDeltaMhz;
                deltaDoc["vramBandwidthDeltaPct"] = state.Delta.VramBandwidthDeltaPct;
            }

            Dictionary<string, object> doc = new Dictionary<string, object>();
            doc["schemaVersion"] = state.SchemaVersion;
            doc["status"] = state.Status;
            doc["isSimulated"] = state.IsSimulated;
            doc["goalPreset"] = state.GoalPreset;
            doc["tuneProfile"] = state.TuneProfile;
            doc["phaseIndex"] = state.PhaseIndex;
            doc["totalPhases"] = state.TotalPhases;
            doc["currentPhase"] = state.CurrentPhase;
            doc["percentComplete"] = state.PercentComplete;
            doc["stageLabel"] = state.StageLabel;
            doc["startedUtc"] = state.StartedUtc;
            doc["updatedUtc"] = state.UpdatedUtc;
            doc["completedUtc"] = state.CompletedUtc;
            doc["workerPid"] = state.WorkerPid;
            doc["abortReason"] = state.AbortReason;
            doc["tdrRecoveryCount"] = state.TdrRecoveryCount;
            doc["safetyMarginCoreMhz"] = state.SafetyMarginCoreMhz;
            doc["safetyMarginMemMhz"] = state.SafetyMarginMemMhz;
            doc["hardware"] = SerializeCaps(state.Hardware);
            doc["baseline"] = SerializeMetrics(state.Baseline);
            doc["tuned"] = SerializeMetrics(state.Tuned);
            doc["discovered"] = SerializeSettings(state.Discovered);
            doc["recommended"] = SerializeSettings(state.Recommended);
            doc["delta"] = deltaDoc;
            doc["activeProfileId"] = state.ActiveProfileId;
            doc["activeProfileName"] = state.ActiveProfileName;
            doc["activeProfilePath"] = state.ActiveProfilePath;
            doc["steps"] = stepList;

            SaveJsonWriteThrough(GetGpuStateFilePath(stateDir), doc);
        }

        public static GpuDiscoveryState LoadDiscoveryState(string stateDir)
        {
            GpuDiscoveryState st = new GpuDiscoveryState();
            if (string.IsNullOrEmpty(stateDir)) return st;
            IDictionary<string, object> d = ReadJsonDictShared(GetGpuStateFilePath(stateDir));
            if (d == null) return st;

            st.SchemaVersion = GetInt(d, "schemaVersion", 1);
            st.Status = GetStr(d, "status", "IDLE");
            st.IsSimulated = GetBool(d, "isSimulated", false);
            st.GoalPreset = GpuGoalPreset.Normalize(GetStr(d, "goalPreset", GpuGoalPreset.SweetSpot));
            st.TuneProfile = GpuTuneProfile.Normalize(GetStr(d, "tuneProfile", GpuTuneProfile.Standard));
            st.PhaseIndex = GetInt(d, "phaseIndex", 0);
            st.TotalPhases = GetInt(d, "totalPhases", 5);
            st.CurrentPhase = GetStr(d, "currentPhase", "Idle");
            st.PercentComplete = GetDouble(d, "percentComplete", 0.0);
            st.StageLabel = GetStr(d, "stageLabel", st.StageLabel);
            st.StartedUtc = GetStr(d, "startedUtc", string.Empty);
            st.UpdatedUtc = GetStr(d, "updatedUtc", string.Empty);
            st.CompletedUtc = GetStr(d, "completedUtc", string.Empty);
            st.WorkerPid = GetInt(d, "workerPid", 0);
            st.AbortReason = GetStr(d, "abortReason", string.Empty);
            st.TdrRecoveryCount = GetInt(d, "tdrRecoveryCount", 0);
            st.SafetyMarginCoreMhz = GetInt(d, "safetyMarginCoreMhz", -15);
            st.SafetyMarginMemMhz = GetInt(d, "safetyMarginMemMhz", -250);
            st.Hardware = ParseCaps(GetDict(d, "hardware"));
            st.Baseline = ParseMetrics(GetDict(d, "baseline"));
            st.Tuned = ParseMetrics(GetDict(d, "tuned"));
            st.Discovered = ParseSettings(GetDict(d, "discovered"));
            st.Recommended = ParseSettings(GetDict(d, "recommended"));
            st.ActiveProfileId = GetStr(d, "activeProfileId", string.Empty);
            st.ActiveProfileName = GetStr(d, "activeProfileName", string.Empty);
            st.ActiveProfilePath = GetStr(d, "activeProfilePath", string.Empty);

            IDictionary<string, object> dd = GetDict(d, "delta");
            if (dd != null)
            {
                st.Delta.VoltageDeltaMv = GetDouble(dd, "voltageDeltaMv", 0.0);
                st.Delta.PowerDeltaWatts = GetDouble(dd, "powerDeltaWatts", 0.0);
                st.Delta.PowerDeltaPct = GetDouble(dd, "powerDeltaPct", 0.0);
                st.Delta.TempDeltaC = GetDouble(dd, "tempDeltaC", 0.0);
                st.Delta.PerfDeltaPct = GetDouble(dd, "perfDeltaPct", 0.0);
                st.Delta.ClockDeltaMhz = GetInt(dd, "clockDeltaMhz", 0);
                st.Delta.VramBandwidthDeltaPct = GetDouble(dd, "vramBandwidthDeltaPct", 0.0);
            }
            else if (st.Baseline.CoreClockMhz > 0 && st.Tuned.CoreClockMhz > 0)
            {
                st.Delta = GpuDeltaSummary.Compute(st.Baseline, st.Tuned);
            }

            object rawSteps;
            if (d.TryGetValue("steps", out rawSteps) && rawSteps is object[])
            {
                object[] arr = (object[])rawSteps;
                for (int i = 0; i < arr.Length; i++)
                {
                    IDictionary<string, object> sd = arr[i] as IDictionary<string, object>;
                    if (sd == null) continue;
                    GpuDiscoveryStepRecord rec = new GpuDiscoveryStepRecord();
                    rec.TimestampUtc = GetStr(sd, "timestampUtc", string.Empty);
                    rec.PhaseIndex = GetInt(sd, "phaseIndex", 0);
                    rec.PhaseName = GetStr(sd, "phaseName", string.Empty);
                    rec.CoreOffsetMhz = GetInt(sd, "coreOffsetMhz", 0);
                    rec.MaxLockedClockMhz = GetNullableInt(sd, "maxLockedClockMhz");
                    rec.MemOffsetMhz = GetInt(sd, "memOffsetMhz", 0);
                    rec.PowerLimitWatts = GetNullableDouble(sd, "powerLimitWatts");
                    rec.Outcome = GetStr(sd, "outcome", "PASS");
                    rec.Detail = GetStr(sd, "detail", string.Empty);
                    rec.CoreClockMhz = GetInt(sd, "coreClockMhz", 0);
                    rec.VoltageMv = GetDouble(sd, "voltageMv", 0.0);
                    rec.PowerWatts = GetDouble(sd, "powerWatts", 0.0);
                    rec.TempC = GetDouble(sd, "tempC", 0.0);
                    rec.ComputeGflops = GetDouble(sd, "computeGflops", 0.0);
                    rec.RenderScoreFps = GetDouble(sd, "renderScoreFps", 0.0);
                    rec.VramBandwidthGbs = GetDouble(sd, "vramBandwidthGbs", 0.0);
                    st.Steps.Add(rec);
                }
            }

            // Reconcile orphaned RUNNING state if worker PID is missing or no longer an Undervolty process.
            // Use OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION) so non-elevated UI accurately detects
            // UAC-elevated --gpu-finder workers without hitting Access Denied on Process.HasExited.
            if (string.Equals(st.Status, "RUNNING", StringComparison.OrdinalIgnoreCase) && !st.IsSimulated)
            {
                bool alive = st.WorkerPid > 0 && NativeMethods.IsUndervoltyProcessAlive(st.WorkerPid);
                if (!alive)
                {
                    GpuPreCommitGuard guard = LoadPreCommitGuard(stateDir);
                    if (guard.Exists && string.Equals(guard.Status, "ARMED", StringComparison.OrdinalIgnoreCase))
                    {
                        st.Status = "ABORTED";
                        st.AbortReason = "Previous GPU discovery ended abruptly while a V/F commit guard was armed - GPU safe at stock.";
                        st.StageLabel = st.AbortReason;
                    }
                    else
                    {
                        st.Status = "STOPPED";
                        st.StageLabel = "Previous GPU discovery worker exited - GPU safe.";
                    }
                }
            }

            return st;
        }

        public static bool TryGetActiveGpuRunBadge(string stateDir, out double pctComplete, out string badgeText)
        {
            pctComplete = 0.0;
            badgeText = string.Empty;
            if (string.IsNullOrEmpty(stateDir)) return false;
            try
            {
                string path = GetGpuStateFilePath(stateDir);
                if (!File.Exists(path)) return false;
                GpuDiscoveryState st = LoadDiscoveryState(stateDir);
                if (st != null && string.Equals(st.Status, "RUNNING", StringComparison.OrdinalIgnoreCase))
                {
                    pctComplete = Math.Max(0.0, Math.Min(100.0, st.PercentComplete));
                    badgeText = string.Format(CultureInfo.InvariantCulture, "GPU TUNING {0:F0}%", pctComplete);
                    return true;
                }
            }
            catch
            {
            }
            return false;
        }

        public static GpuProfileEntry SaveGpuProfile(
            string profilesDir,
            string profileName,
            string goalPreset,
            GpuCapabilities caps,
            GpuTuningSettings settings,
            GpuMetricsSnapshot baseline,
            GpuMetricsSnapshot tuned,
            int safetyMarginCoreMhz,
            int safetyMarginMemMhz,
            string notes,
            string explicitFilePath)
        {
            string gpuDir = GetGpuProfilesDir(profilesDir);
            if (!string.IsNullOrEmpty(gpuDir) && !Directory.Exists(gpuDir))
            {
                Directory.CreateDirectory(gpuDir);
            }

            string cleanName = string.IsNullOrWhiteSpace(profileName) ? "GPU Undervolt" : profileName.Trim();
            string slug = MakeSlug(cleanName);
            string outPath;
            if (!string.IsNullOrEmpty(explicitFilePath))
            {
                outPath = explicitFilePath;
                if (!outPath.EndsWith(".uvgpu.json", StringComparison.OrdinalIgnoreCase))
                {
                    outPath = outPath + ".uvgpu.json";
                }
            }
            else
            {
                outPath = Path.Combine(gpuDir, slug + ".uvgpu.json");
            }

            double? pwrPct = settings != null ? settings.PowerLimitPct : null;
            if (!pwrPct.HasValue && settings != null && settings.PowerLimitWatts.HasValue &&
                caps != null && caps.PowerLimitDefaultW.HasValue && caps.PowerLimitDefaultW.Value > 0)
            {
                pwrPct = Math.Round((settings.PowerLimitWatts.Value / caps.PowerLimitDefaultW.Value) * 100.0, 1);
            }

            Dictionary<string, object> doc = new Dictionary<string, object>();
            doc["schemaVersion"] = 1;
            doc["id"] = slug;
            doc["name"] = cleanName;
            doc["savedUtc"] = DateTime.UtcNow.ToString("O", CultureInfo.InvariantCulture);
            doc["sourcePlatform"] = "Undervolty-Windows";
            doc["goalPreset"] = GpuGoalPreset.Normalize(goalPreset);
            doc["gpuVendor"] = caps != null && !string.IsNullOrEmpty(caps.GpuVendor) ? caps.GpuVendor : "NVIDIA";
            doc["gpuName"] = caps != null ? (caps.GpuName ?? string.Empty) : string.Empty;
            doc["pciDeviceId"] = caps != null ? (caps.PciDeviceId ?? string.Empty) : string.Empty;
            doc["driverVersion"] = caps != null ? (caps.DriverVersion ?? string.Empty) : string.Empty;
            doc["method"] = caps != null && !string.IsNullOrEmpty(caps.Method) ? caps.Method : "nvml_clock_offset_v1_locked_cap";
            doc["coreClockOffsetMhz"] = settings != null ? settings.CoreClockOffsetMhz : 0;
            doc["maxLockedClockMhz"] = settings != null ? settings.MaxLockedClockMhz : null;
            doc["targetVoltageMv"] = settings != null ? settings.TargetVoltageMv : (tuned != null && tuned.VoltageMv > 0 ? (int?)((int)Math.Round(tuned.VoltageMv)) : null);
            doc["memClockOffsetMhz"] = settings != null ? settings.MemClockOffsetMhz : 0;
            doc["powerLimitWatts"] = settings != null ? settings.PowerLimitWatts : null;
            doc["powerLimitPct"] = pwrPct;
            doc["safetyMarginCoreMhz"] = safetyMarginCoreMhz;
            doc["safetyMarginMemMhz"] = safetyMarginMemMhz;
            doc["capabilities"] = SerializeCaps(caps);
            doc["baseline"] = SerializeMetrics(baseline);
            doc["tuned"] = SerializeMetrics(tuned);
            doc["notes"] = notes ?? string.Empty;

            SaveJsonWriteThrough(outPath, doc);

            GpuProfileEntry entry = ParseGpuProfile(doc, outPath);
            return entry;
        }

        public static GpuProfileEntry LoadGpuProfile(string filePath)
        {
            IDictionary<string, object> d = ReadJsonDictShared(filePath);
            if (d == null) return null;
            return ParseGpuProfile(d, filePath);
        }

        private static GpuProfileEntry ParseGpuProfile(IDictionary<string, object> d, string filePath)
        {
            GpuProfileEntry p = new GpuProfileEntry();
            p.SchemaVersion = GetInt(d, "schemaVersion", 1);
            p.Id = GetStr(d, "id", MakeSlug(Path.GetFileNameWithoutExtension(filePath)));
            p.Name = GetStr(d, "name", p.Id);
            p.SavedUtc = GetStr(d, "savedUtc", string.Empty);
            p.SourcePlatform = GetStr(d, "sourcePlatform", "Undervolty-Windows");
            p.GoalPreset = GpuGoalPreset.Normalize(GetStr(d, "goalPreset", GpuGoalPreset.SweetSpot));
            p.GpuVendor = GetStr(d, "gpuVendor", "NVIDIA");
            p.GpuName = GetStr(d, "gpuName", string.Empty);
            p.PciDeviceId = GetStr(d, "pciDeviceId", string.Empty);
            p.DriverVersion = GetStr(d, "driverVersion", string.Empty);
            p.Method = GetStr(d, "method", "nvml_clock_offset_v1_locked_cap");
            p.CoreClockOffsetMhz = GetInt(d, "coreClockOffsetMhz", 0);
            p.MaxLockedClockMhz = GetNullableInt(d, "maxLockedClockMhz");
            p.TargetVoltageMv = GetNullableInt(d, "targetVoltageMv");
            p.MemClockOffsetMhz = GetInt(d, "memClockOffsetMhz", 0);
            p.PowerLimitWatts = GetNullableDouble(d, "powerLimitWatts");
            p.PowerLimitPct = GetNullableDouble(d, "powerLimitPct");
            p.SafetyMarginCoreMhz = GetInt(d, "safetyMarginCoreMhz", -15);
            p.SafetyMarginMemMhz = GetInt(d, "safetyMarginMemMhz", -250);
            p.Baseline = ParseMetrics(GetDict(d, "baseline"));
            p.Tuned = ParseMetrics(GetDict(d, "tuned"));
            p.Notes = GetStr(d, "notes", string.Empty);
            p.FilePath = filePath ?? string.Empty;
            return p;
        }

        public static List<GpuProfileEntry> ListGpuProfiles(string profilesDir)
        {
            List<GpuProfileEntry> list = new List<GpuProfileEntry>();
            string gpuDir = GetGpuProfilesDir(profilesDir);
            if (string.IsNullOrEmpty(gpuDir) || !Directory.Exists(gpuDir)) return list;

            try
            {
                string[] files = Directory.GetFiles(gpuDir, "*.uvgpu.json", SearchOption.TopDirectoryOnly);
                Array.Sort(files, delegate(string a, string b)
                {
                    DateTime ta = File.GetLastWriteTimeUtc(a);
                    DateTime tb = File.GetLastWriteTimeUtc(b);
                    return tb.CompareTo(ta);
                });
                for (int i = 0; i < files.Length; i++)
                {
                    GpuProfileEntry entry = LoadGpuProfile(files[i]);
                    if (entry != null && entry.SchemaVersion == 1)
                    {
                        list.Add(entry);
                    }
                }
            }
            catch
            {
            }
            return list;
        }

        public static GpuBootAutoApplyMeta LoadGpuBootMeta(string stateDir)
        {
            GpuBootAutoApplyMeta meta = new GpuBootAutoApplyMeta();
            if (string.IsNullOrEmpty(stateDir)) return meta;
            IDictionary<string, object> d = ReadJsonDictShared(GetGpuBootMetaPath(stateDir));
            if (d == null) return meta;
            meta.Exists = true;
            meta.Enabled = GetBool(d, "enabled", false);
            meta.TaskInstalled = GetBool(d, "taskInstalled", false);
            meta.Status = GetStr(d, "status", meta.Enabled ? "ACTIVE" : "DISABLED");
            meta.ProfileId = GetStr(d, "profileId", string.Empty);
            meta.ProfileName = GetStr(d, "profileName", string.Empty);
            meta.ProfilePath = GetStr(d, "profilePath", string.Empty);
            meta.GoalPreset = GpuGoalPreset.Normalize(GetStr(d, "goalPreset", GpuGoalPreset.SweetSpot));
            meta.GpuName = GetStr(d, "gpuName", string.Empty);
            meta.PciDeviceId = GetStr(d, "pciDeviceId", string.Empty);
            meta.CoreClockOffsetMhz = GetInt(d, "coreClockOffsetMhz", 0);
            meta.MaxLockedClockMhz = GetNullableInt(d, "maxLockedClockMhz");
            meta.MemClockOffsetMhz = GetInt(d, "memClockOffsetMhz", 0);
            meta.PowerLimitWatts = GetNullableDouble(d, "powerLimitWatts");
            meta.LastAppliedUtc = GetStr(d, "lastAppliedUtc", string.Empty);
            meta.LastVerifiedStableUtc = GetStr(d, "lastVerifiedStableUtc", string.Empty);
            meta.LastGuardStatus = GetStr(d, "lastGuardStatus", "CLEAR");
            meta.AbortReason = GetStr(d, "abortReason", string.Empty);
            return meta;
        }

        public static void SaveGpuBootMeta(string stateDir, GpuBootAutoApplyMeta meta)
        {
            if (string.IsNullOrEmpty(stateDir) || meta == null) return;
            Dictionary<string, object> doc = new Dictionary<string, object>();
            doc["schemaVersion"] = 1;
            doc["enabled"] = meta.Enabled;
            doc["taskInstalled"] = meta.TaskInstalled;
            doc["status"] = meta.Status;
            doc["profileId"] = meta.ProfileId;
            doc["profileName"] = meta.ProfileName;
            doc["profilePath"] = meta.ProfilePath;
            doc["goalPreset"] = meta.GoalPreset;
            doc["gpuName"] = meta.GpuName;
            doc["pciDeviceId"] = meta.PciDeviceId;
            doc["coreClockOffsetMhz"] = meta.CoreClockOffsetMhz;
            doc["maxLockedClockMhz"] = meta.MaxLockedClockMhz;
            doc["memClockOffsetMhz"] = meta.MemClockOffsetMhz;
            doc["powerLimitWatts"] = meta.PowerLimitWatts;
            doc["lastAppliedUtc"] = meta.LastAppliedUtc;
            doc["lastVerifiedStableUtc"] = meta.LastVerifiedStableUtc;
            doc["lastGuardStatus"] = meta.LastGuardStatus;
            doc["abortReason"] = meta.AbortReason;
            SaveJsonWriteThrough(GetGpuBootMetaPath(stateDir), doc);
        }

        public static bool InstallGpuStartupAutoApply(
            string repoRoot,
            string stateDir,
            GpuCapabilities caps,
            GpuTuningSettings settings,
            string goalPreset,
            string profilePath,
            string profileName,
            bool skipSchedulerForTest,
            out string error)
        {
            error = string.Empty;
            if (string.IsNullOrEmpty(stateDir) || settings == null)
            {
                error = "Missing state directory or GPU settings.";
                return false;
            }

            bool taskOk = true;
            if (!skipSchedulerForTest)
            {
                string exePath = StateService.ResolveExePath(repoRoot);
                if (string.IsNullOrEmpty(exePath) || !File.Exists(exePath))
                {
                    error = "Undervolty.exe not found for startup task registration.";
                    return false;
                }
                string cleanStateDir = stateDir.TrimEnd('\\', '/');
                string taskArgs = string.Format(
                    CultureInfo.InvariantCulture,
                    "--gpu-boot-apply --state-dir \"{0}\"",
                    cleanStateDir);
                taskOk = RegisterGpuBootScheduledTask(exePath, taskArgs, out error);
                if (!taskOk)
                {
                    return false;
                }
            }

            GpuBootAutoApplyMeta meta = new GpuBootAutoApplyMeta();
            meta.Exists = true;
            meta.Enabled = true;
            meta.TaskInstalled = taskOk;
            meta.Status = "ACTIVE";
            meta.ProfileId = MakeSlug(profileName);
            meta.ProfileName = string.IsNullOrEmpty(profileName) ? GpuGoalPreset.GetDisplayName(goalPreset) : profileName;
            meta.ProfilePath = profilePath ?? string.Empty;
            meta.GoalPreset = GpuGoalPreset.Normalize(goalPreset);
            meta.GpuName = caps != null ? (caps.GpuName ?? string.Empty) : string.Empty;
            meta.PciDeviceId = caps != null ? (caps.PciDeviceId ?? string.Empty) : string.Empty;
            meta.CoreClockOffsetMhz = settings.CoreClockOffsetMhz;
            meta.MaxLockedClockMhz = settings.MaxLockedClockMhz;
            meta.MemClockOffsetMhz = settings.MemClockOffsetMhz;
            meta.PowerLimitWatts = settings.PowerLimitWatts;
            meta.LastAppliedUtc = DateTime.UtcNow.ToString("O", CultureInfo.InvariantCulture);
            meta.LastGuardStatus = "CLEAR";
            meta.AbortReason = string.Empty;
            SaveGpuBootMeta(stateDir, meta);

            // Ensure any stale tripped guard is cleared when the user explicitly installs/re-arms GPU startup
            ClearPreCommitGuard(stateDir, "Armed via GPU Startup Auto-Apply install");
            return true;
        }

        public static bool UninstallGpuStartupAutoApply(string stateDir, bool skipSchedulerForTest, out string error)
        {
            error = string.Empty;
            if (!skipSchedulerForTest)
            {
                if (!UnregisterGpuBootScheduledTask(out error))
                {
                    return false;
                }
            }
            GpuBootAutoApplyMeta meta = LoadGpuBootMeta(stateDir);
            meta.Exists = true;
            meta.Enabled = false;
            meta.TaskInstalled = false;
            meta.Status = "DISABLED";
            meta.AbortReason = string.Empty;
            SaveGpuBootMeta(stateDir, meta);
            return true;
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
                        error = "PowerShell task scheduler command timed out.";
                        return false;
                    }
                    p.WaitForExit(); // Flush async stdout/stderr handlers
                    if (p.ExitCode != 0)
                    {
                        string stderr;
                        lock (errSb) { stderr = errSb.ToString().Trim(); }
                        error = string.IsNullOrWhiteSpace(stderr)
                            ? "Task scheduler command exited with code " + p.ExitCode.ToString(CultureInfo.InvariantCulture)
                            : stderr;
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

        private static bool RegisterGpuBootScheduledTask(string exePath, string arguments, out string error)
        {
            string escapedExe = exePath.Replace("'", "''");
            string escapedArgs = arguments.Replace("'", "''");
            string psCmd =
                "$ErrorActionPreference = 'Stop'; " +
                "$act = New-ScheduledTaskAction -Execute '" + escapedExe + "' -Argument '" + escapedArgs + "'; " +
                "$trig = New-ScheduledTaskTrigger -AtStartup; " +
                "$trig.Delay = 'PT25S'; " +
                "$princ = New-ScheduledTaskPrincipal -UserId 'NT AUTHORITY\\SYSTEM' -LogonType ServiceAccount -RunLevel Highest; " +
                "$set = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit (New-TimeSpan -Minutes 5); " +
                "Register-ScheduledTask -TaskName '" + GpuBootTaskName + "' -Action $act -Trigger $trig -Principal $princ -Settings $set -Force | Out-Null";
            return RunEncodedPowerShell(psCmd, 15000, out error);
        }

        private static bool UnregisterGpuBootScheduledTask(out string error)
        {
            string psCmd =
                "$ErrorActionPreference = 'Stop'; " +
                "$t = Get-ScheduledTask -TaskName '" + GpuBootTaskName + "' -ErrorAction SilentlyContinue; " +
                "if ($null -ne $t) { Unregister-ScheduledTask -TaskName '" + GpuBootTaskName + "' -Confirm:$false }";
            return RunEncodedPowerShell(psCmd, 15000, out error);
        }

        /// <summary>
        /// Silent boot/startup GPU profile applier with write-through pre-commit crash guard,
        /// GPU PCI identity verification, Display Event 4101 check, and automatic stock rollback.
        /// Never touches CPU boot state.
        /// </summary>
        public static bool RunGpuBootAutoApply(
            string stateDir,
            IGpuHardwareBackend hw,
            bool dryRun,
            int verifyWaitMs,
            out string summary)
        {
            summary = string.Empty;
            GpuBootAutoApplyMeta meta = LoadGpuBootMeta(stateDir);
            if (!meta.Exists || !meta.Enabled)
            {
                summary = "GPU Startup Auto-Apply is disabled.";
                return true;
            }

            // 1. Pre-commit crash guard check: if an ARMED guard survived from an interrupted boot,
            // refuse to re-apply and safely hold at stock!
            GpuPreCommitGuard guard = LoadPreCommitGuard(stateDir);
            if (guard.Exists && string.Equals(guard.Status, "ARMED", StringComparison.OrdinalIgnoreCase))
            {
                string tripMsg = "Pre-commit crash guard tripped: previous GPU startup apply (" +
                    guard.CoreClockOffsetMhz.ToString("+#;-#;0", CultureInfo.InvariantCulture) + " MHz core, " +
                    guard.MemClockOffsetMhz.ToString("+#;-#;0", CultureInfo.InvariantCulture) + " MHz mem) was interrupted before verification. Holding GPU safely at stock.";
                TripPreCommitGuard(stateDir, tripMsg);
                meta.Status = "CRASH_HOLD";
                meta.LastGuardStatus = "TRIPPED";
                meta.AbortReason = tripMsg;
                SaveGpuBootMeta(stateDir, meta);
                if (!dryRun && hw != null)
                {
                    string resetErr;
                    hw.ResetToStock(out resetErr);
                }
                summary = tripMsg;
                return false;
            }

            if (guard.Exists && string.Equals(guard.Status, "TRIPPED", StringComparison.OrdinalIgnoreCase))
            {
                summary = "GPU Startup Auto-Apply is in CRASH_HOLD until user reviews and re-arms.";
                return false;
            }

            // 2. Live GPU hardware identity check (PCI vendor:device)
            GpuCapabilities caps = hw != null ? hw.ProbeCapabilities() : new GpuCapabilities();
            if (!caps.Detected || !caps.VfUndervoltSupported)
            {
                meta.Status = "UNSUPPORTED_GPU";
                meta.AbortReason = string.IsNullOrEmpty(caps.Error) ? "No NVML V/F-capable GPU detected." : caps.Error;
                SaveGpuBootMeta(stateDir, meta);
                summary = meta.AbortReason;
                return false;
            }

            string expectedPci = NvmlNvapiNative.NormalizePciIdString(meta.PciDeviceId);
            string livePci = NvmlNvapiNative.NormalizePciIdString(caps.PciDeviceId);
            if (!string.IsNullOrEmpty(expectedPci) && !string.IsNullOrEmpty(livePci) &&
                !string.Equals(expectedPci, livePci, StringComparison.OrdinalIgnoreCase))
            {
                string misMsg = string.Format(
                    CultureInfo.InvariantCulture,
                    "GPU swap detected: startup profile targets {0} ({1}), live GPU is {2} ({3}). Refusing to apply.",
                    meta.GpuName, expectedPci, caps.GpuName, livePci);
                meta.Status = "GPU_MISMATCH";
                meta.AbortReason = misMsg;
                SaveGpuBootMeta(stateDir, meta);
                summary = misMsg;
                return false;
            }

            GpuTuningSettings target = new GpuTuningSettings();
            target.CoreClockOffsetMhz = meta.CoreClockOffsetMhz;
            target.MaxLockedClockMhz = meta.MaxLockedClockMhz;
            target.MemClockOffsetMhz = meta.MemClockOffsetMhz;
            target.PowerLimitWatts = meta.PowerLimitWatts;

            if (dryRun)
            {
                summary = string.Format(
                    CultureInfo.InvariantCulture,
                    "DRY-RUN GPU startup apply ready: Core {0:+#;-#;0} MHz, Cap {1}, Mem {2:+#;-#;0} MHz.",
                    target.CoreClockOffsetMhz,
                    target.MaxLockedClockMhz.HasValue ? target.MaxLockedClockMhz.Value.ToString(CultureInfo.InvariantCulture) + " MHz" : "Unlocked",
                    target.MemClockOffsetMhz);
                return true;
            }

            // 3. Arm write-through pre-commit guard BEFORE touching NVML registers
            DateTime applyStartUtc = DateTime.UtcNow;
            ArmPreCommitGuard(stateDir, "boot_auto_apply", caps, target);

            string applyErr;
            bool ok = hw.ApplySettings(target, out applyErr);
            if (!ok)
            {
                string rbErr;
                hw.ResetToStock(out rbErr);
                TripPreCommitGuard(stateDir, "NVML boot apply failed: " + applyErr);
                meta.Status = "APPLY_FAILED";
                meta.LastGuardStatus = "TRIPPED";
                meta.AbortReason = applyErr;
                SaveGpuBootMeta(stateDir, meta);
                summary = "GPU boot apply failed (" + applyErr + "); rolled back to stock.";
                return false;
            }

            if (verifyWaitMs > 0)
            {
                Thread.Sleep(verifyWaitMs);
            }

            // 4. Verify zero Display Event 4101 TDR occurred right after commit
            string ev4101;
            if (hw.HasDisplayEvent4101Since(applyStartUtc, out ev4101))
            {
                string rbErr;
                hw.ResetToStock(out rbErr);
                TripPreCommitGuard(stateDir, "Display TDR Event 4101 right after boot apply: " + ev4101);
                meta.Status = "CRASH_HOLD";
                meta.LastGuardStatus = "TRIPPED";
                meta.AbortReason = ev4101;
                SaveGpuBootMeta(stateDir, meta);
                summary = "TDR Event 4101 after GPU boot apply; rolled back to stock and engaged CRASH_HOLD.";
                return false;
            }

            // 5. Verified clean -> clear pre-commit guard and mark active
            ClearPreCommitGuard(stateDir, "GPU startup profile verified healthy.");
            meta.Status = "ACTIVE";
            meta.LastAppliedUtc = DateTime.UtcNow.ToString("O", CultureInfo.InvariantCulture);
            meta.LastVerifiedStableUtc = meta.LastAppliedUtc;
            meta.LastGuardStatus = "CLEAR";
            meta.AbortReason = string.Empty;
            SaveGpuBootMeta(stateDir, meta);

            summary = string.Format(
                CultureInfo.InvariantCulture,
                "Applied GPU startup profile '{0}' (Core {1:+#;-#;0} MHz, Cap {2}, Mem {3:+#;-#;0} MHz).",
                meta.ProfileName,
                target.CoreClockOffsetMhz,
                target.MaxLockedClockMhz.HasValue ? target.MaxLockedClockMhz.Value.ToString(CultureInfo.InvariantCulture) + " MHz" : "Unlocked",
                target.MemClockOffsetMhz);
            return true;
        }

        public static bool LaunchElevatedGpuCommand(
            string repoRoot,
            string arguments,
            bool waitForExit,
            out int exitCode,
            out string error)
        {
            exitCode = -1;
            error = string.Empty;
            try
            {
                string exePath = StateService.ResolveExePath(repoRoot);
                if (string.IsNullOrEmpty(exePath) || !File.Exists(exePath))
                {
                    error = "Undervolty.exe binary was not found.";
                    return false;
                }

                ProcessStartInfo psi = new ProcessStartInfo();
                psi.FileName = exePath;
                psi.Arguments = arguments;
                psi.WorkingDirectory = repoRoot;
                psi.UseShellExecute = true;
                psi.Verb = "runas";
                psi.WindowStyle = ProcessWindowStyle.Hidden;

                using (Process p = Process.Start(psi))
                {
                    if (p == null)
                    {
                        error = "Failed to start elevated Undervolty GPU helper.";
                        return false;
                    }
                    if (!waitForExit)
                    {
                        exitCode = 0;
                        return true;
                    }
                    if (!p.WaitForExit(60000))
                    {
                        error = "Elevated GPU command timed out after 60 seconds.";
                        return false;
                    }
                    exitCode = p.ExitCode;
                    if (exitCode != 0)
                    {
                        error = "Elevated GPU helper exited with code " + exitCode.ToString(CultureInfo.InvariantCulture) + ".";
                        return false;
                    }
                    return true;
                }
            }
            catch (System.ComponentModel.Win32Exception wex)
            {
                if (wex.NativeErrorCode == 1223)
                {
                    error = "Administrator elevation cancelled by user.";
                    return false;
                }
                error = wex.Message;
                return false;
            }
            catch (Exception ex)
            {
                error = ex.Message;
                return false;
            }
        }
    }
}
