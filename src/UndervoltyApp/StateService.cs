using System;
using System.Collections;
using System.Collections.Generic;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.IO.Compression;
using System.Management;
using System.Net;
using System.Net.NetworkInformation;
using System.Net.Sockets;
using System.Reflection;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Security.Principal;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading;
using System.Web.Script.Serialization;
using Microsoft.Win32;

namespace Undervolty.App
{
    public static class StateService
    {
        private const string RunRegKeyPath = @"Software\Microsoft\Windows\CurrentVersion\Run";
        private const string StartupApprovedRegKeyPath = @"Software\Microsoft\Windows\CurrentVersion\Explorer\StartupApproved\Run";
        private const string AppLocatorRegKeyPath = @"Software\Undervolty";
        private const string RunValueName = "Undervolty";
        private const string CloudVaultBaseUrl = "https://undervolty-api.undervolty.workers.dev/api/v1/vault/";
        private const string TelemetryEndpointUrl = "https://undervolty-api.undervolty.workers.dev/api/v1/telemetry";
        private const int MaxCloudSaveBytes = 24576;
        private const int MaxTelemetryBytes = 32768;

        private static readonly Regex ProfileSlugRegex = new Regex("^[a-z0-9][a-z0-9\\-]{0,62}$", RegexOptions.Compiled);
        private static readonly object CpuCacheLock = new object();
        private static readonly object BoardIdCacheLock = new object();
        private static readonly object LanIpCacheLock = new object();
        private static readonly object BootTimeCacheLock = new object();
        private static readonly object WebPortCacheLock = new object();
        private static CpuIdentity _cachedLiveCpu;
        private static string _cachedBoardId;
        private static string _cachedLanIp;
        private static ulong _cachedLanIpTick;
        private static DateTime _cachedBootTimeUtc;
        private static bool _hasCachedBootTimeUtc;
        private static bool _cachedWebPort8484Open;
        private static ulong _cachedWebPort8484Tick;
        private static int _bgWebLaunchInFlight;

        private const uint ScManagerConnect = 0x0001;
        private const uint ServiceQueryStatus = 0x0004;
        private const uint PdhCstatusValidData = 0x00000000;
        private const uint PdhCstatusNewData = 0x00000001;
        private const uint PdhFmtDoubleNoCap100 = 0x00008200;

        [StructLayout(LayoutKind.Explicit, Size = 16)]
        private struct PdhFmtCounterValue
        {
            [FieldOffset(0)] public uint CStatus;
            [FieldOffset(8)] public double DoubleValue;
        }

        [DllImport("advapi32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        private static extern IntPtr OpenSCManagerW(string lpMachineName, string lpDatabaseName, uint dwDesiredAccess);

        [DllImport("advapi32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        private static extern IntPtr OpenServiceW(IntPtr hSCManager, string lpServiceName, uint dwDesiredAccess);

        [DllImport("advapi32.dll", SetLastError = true)]
        private static extern bool CloseServiceHandle(IntPtr hSCObject);

        [DllImport("pdh.dll", CharSet = CharSet.Unicode)]
        private static extern uint PdhOpenQueryW(string szDataSource, IntPtr dwUserData, out IntPtr phQuery);

        [DllImport("pdh.dll", CharSet = CharSet.Unicode)]
        private static extern uint PdhAddEnglishCounterW(IntPtr hQuery, string szFullCounterPath, IntPtr dwUserData, out IntPtr phCounter);

        [DllImport("pdh.dll")]
        private static extern uint PdhCollectQueryData(IntPtr hQuery);

        [DllImport("pdh.dll")]
        private static extern uint PdhGetFormattedCounterValue(IntPtr hCounter, uint dwFormat, out uint lpdwType, out PdhFmtCounterValue pValue);

        [DllImport("pdh.dll")]
        private static extern uint PdhCloseQuery(IntPtr hQuery);

        [DllImport("kernel32.dll")]
        private static extern IntPtr GetCurrentThread();

        [DllImport("kernel32.dll")]
        private static extern UIntPtr SetThreadAffinityMask(IntPtr hThread, UIntPtr dwThreadAffinityMask);

        public static JavaScriptSerializer CreateSerializer()
        {
            JavaScriptSerializer ser = new JavaScriptSerializer();
            ser.MaxJsonLength = 32 * 1024 * 1024;
            ser.RecursionLimit = 64;
            return ser;
        }

        public static string GetAppVersionTag()
        {
            Version v = typeof(StateService).Assembly.GetName().Version;
            if (v == null) return "v3.3.0";
            if (v.Revision > 0)
            {
                return string.Format(CultureInfo.InvariantCulture, "v{0}.{1}.{2}.{3}", v.Major, v.Minor, v.Build, v.Revision);
            }
            return string.Format(CultureInfo.InvariantCulture, "v{0}.{1}.{2}", v.Major, v.Minor, v.Build);
        }

        public static string GetAppInstallChannel(AppSnapshot snap)
        {
            if (snap == null || snap.IsInstalled || (snap.State != null && snap.State.IsSampleShowcase))
            {
                return "INSTALLED";
            }
            try
            {
                if (!string.IsNullOrEmpty(snap.RepoRoot) &&
                    (Directory.Exists(Path.Combine(snap.RepoRoot, ".git")) || File.Exists(Path.Combine(snap.RepoRoot, ".git"))))
                {
                    return "DEV";
                }
            }
            catch
            {
            }
            return "PORTABLE";
        }

        public static string GetAppHeaderBadgeText(AppSnapshot snap)
        {
            string ver = GetAppVersionTag();
            string ch = GetAppInstallChannel(snap);
            if (string.Equals(ch, "DEV", StringComparison.Ordinal))
            {
                return ver + " • DEV";
            }
            if (string.Equals(ch, "PORTABLE", StringComparison.Ordinal))
            {
                return ver + " • PORTABLE";
            }
            return ver;
        }

        public static string BuildMainWindowTitle(AppSnapshot snap)
        {
            string ver = GetAppVersionTag();
            string ch = GetAppInstallChannel(snap);
            if (string.Equals(ch, "DEV", StringComparison.Ordinal))
            {
                return string.Format(CultureInfo.InvariantCulture, "Undervolty {0} (Dev Workspace) — AMD AM5 Curve Optimizer Control Center", ver);
            }
            if (string.Equals(ch, "PORTABLE", StringComparison.Ordinal))
            {
                return string.Format(CultureInfo.InvariantCulture, "Undervolty {0} (Portable) — AMD AM5 Curve Optimizer Control Center", ver);
            }
            return string.Format(CultureInfo.InvariantCulture, "Undervolty {0} — AMD AM5 Curve Optimizer Control Center", ver);
        }

        public static int ResolveEffectiveCo(int discoveredFinalCo, int userSafetyAddCo, int userAdjustCo)
        {
            int baseCo = discoveredFinalCo;
            int delta = userSafetyAddCo + userAdjustCo;
            if (baseCo <= 0 && delta >= 0)
            {
                return Math.Min(0, Math.Max(-50, baseCo + delta));
            }
            return Math.Min(30, Math.Max(-50, baseCo + delta));
        }

        public static double ComputeEffectiveBclkMhz(double regMhz, double nominalMaxClockMhz)
        {
            if (regMhz <= 0.0 || nominalMaxClockMhz <= 0.0)
            {
                return 100.0;
            }
            double ratio = Math.Round(100.0 * (regMhz / nominalMaxClockMhz), 3);
            if (ratio < 95.0 || ratio > 120.0)
            {
                return 100.0;
            }
            if (Math.Abs(ratio - 100.0) < 0.25)
            {
                return 100.0;
            }
            return ratio;
        }

        public static double ReadLiveRegistryCpuMhz()
        {
            try
            {
                using (RegistryKey key = Registry.LocalMachine.OpenSubKey(@"HARDWARE\DESCRIPTION\System\CentralProcessor\0"))
                {
                    if (key != null)
                    {
                        object val = key.GetValue("~MHz");
                        if (val != null)
                        {
                            return Convert.ToDouble(val, CultureInfo.InvariantCulture);
                        }
                    }
                }
            }
            catch
            {
            }
            return 0.0;
        }

        public static int ClampSafetyMargin(int value)
        {
            if (value < 0) return 0;
            if (value > 15) return 15;
            return value;
        }

        public static int ClampCoreAdjust(int value)
        {
            if (value < -10) return -10;
            if (value > 15) return 15;
            return value;
        }

        public static bool IsStartupApprovedEnabled(byte[] rawBytes)
        {
            if (rawBytes == null || rawBytes.Length == 0)
            {
                return true;
            }
            return (rawBytes[0] & 1) == 0;
        }

        public static byte[] CreateEnabledStartupApprovedBytes()
        {
            return new byte[] { 2, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 };
        }

        public static string ResolveRepoRoot()
        {
            try
            {
                string baseDir = AppDomain.CurrentDomain.BaseDirectory;
                DirectoryInfo dir = new DirectoryInfo(baseDir);
                for (int i = 0; i < 6 && dir != null; i++)
                {
                    if (File.Exists(Path.Combine(dir.FullName, "config", "config.json")) &&
                        File.Exists(Path.Combine(dir.FullName, "scripts", "Install-BootOverclock.ps1")))
                    {
                        return dir.FullName.TrimEnd('\\', '/');
                    }
                    dir = dir.Parent;
                }
            }
            catch
            {
            }

            try
            {
                using (RegistryKey key = Registry.CurrentUser.OpenSubKey(AppLocatorRegKeyPath, false))
                {
                    if (key != null)
                    {
                        string regRoot = key.GetValue("RepoRoot") as string;
                        if (!string.IsNullOrEmpty(regRoot) && Directory.Exists(regRoot))
                        {
                            return regRoot.TrimEnd('\\', '/');
                        }
                    }
                }
            }
            catch
            {
            }

            return Environment.CurrentDirectory.TrimEnd('\\', '/');
        }

        public static string ResolveDataRoot(string repoRoot)
        {
            string envData = Environment.GetEnvironmentVariable("UNDERVOLTY_DATA_ROOT");
            if (!string.IsNullOrEmpty(envData))
            {
                return envData.Trim().TrimEnd('\\', '/');
            }
            if (!string.IsNullOrEmpty(repoRoot))
            {
                string manifestPath = Path.Combine(repoRoot, "install_manifest.json");
                IDictionary<string, object> manifest = ParseJsonObject(ReadTextShared(manifestPath));
                if (manifest != null)
                {
                    string dataDir = GetString(manifest, "dataDir", string.Empty).Trim();
                    if (!string.IsNullOrEmpty(dataDir))
                    {
                        if (!Path.IsPathRooted(dataDir))
                        {
                            dataDir = Path.GetFullPath(Path.Combine(repoRoot, dataDir));
                        }
                        return dataDir.TrimEnd('\\', '/');
                    }
                }
            }
            return string.IsNullOrEmpty(repoRoot)
                ? Environment.CurrentDirectory.TrimEnd('\\', '/')
                : repoRoot.TrimEnd('\\', '/');
        }

        public static bool IsTransientDownloadOrTempFolder(string repoRoot)
        {
            if (string.IsNullOrEmpty(repoRoot))
            {
                return false;
            }
            string cleanRoot = repoRoot.TrimEnd('\\', '/');
            if (File.Exists(Path.Combine(cleanRoot, "install_manifest.json")))
            {
                return false;
            }
            if (Directory.Exists(Path.Combine(cleanRoot, ".git")))
            {
                return false;
            }

            string norm = cleanRoot.ToLowerInvariant();
            string userProfile = (Environment.GetFolderPath(Environment.SpecialFolder.UserProfile) ?? string.Empty).TrimEnd('\\', '/').ToLowerInvariant();
            string tempPath = (Path.GetTempPath() ?? string.Empty).TrimEnd('\\', '/').ToLowerInvariant();
            string desktopPath = (Environment.GetFolderPath(Environment.SpecialFolder.DesktopDirectory) ?? string.Empty).TrimEnd('\\', '/').ToLowerInvariant();

            if (!string.IsNullOrEmpty(userProfile))
            {
                string dlPrefix = userProfile + "\\downloads";
                if (norm.Equals(dlPrefix) || norm.StartsWith(dlPrefix + "\\"))
                {
                    return true;
                }
            }
            if (!string.IsNullOrEmpty(tempPath) && (norm.Equals(tempPath) || norm.StartsWith(tempPath + "\\")))
            {
                return true;
            }
            if (!string.IsNullOrEmpty(desktopPath) && (norm.Equals(desktopPath) || norm.StartsWith(desktopPath + "\\")))
            {
                return true;
            }
            if (norm.IndexOf("\\downloads\\", StringComparison.OrdinalIgnoreCase) >= 0 ||
                norm.IndexOf("\\inetcache\\", StringComparison.OrdinalIgnoreCase) >= 0)
            {
                return true;
            }
            return false;
        }

        public static string ResolveExePath(string repoRoot)
        {
            try
            {
                string asmLoc = Assembly.GetExecutingAssembly().Location;
                if (!string.IsNullOrEmpty(asmLoc) && File.Exists(asmLoc))
                {
                    return asmLoc;
                }
            }
            catch
            {
            }
            return Path.Combine(repoRoot, "bin", "Undervolty", "Undervolty.exe");
        }

        public static string GetCurrentUserSid()
        {
            try
            {
                using (WindowsIdentity id = WindowsIdentity.GetCurrent())
                {
                    if (id != null && id.User != null)
                    {
                        return id.User.Value;
                    }
                }
            }
            catch
            {
            }
            return string.Empty;
        }

        public static void EnsureAppLocatorRegistry(string repoRoot, string exePath)
        {
            try
            {
                using (RegistryKey key = Registry.CurrentUser.CreateSubKey(AppLocatorRegKeyPath))
                {
                    if (key != null)
                    {
                        key.SetValue("RepoRoot", repoRoot, RegistryValueKind.String);
                        key.SetValue("ExePath", exePath, RegistryValueKind.String);
                    }
                }
            }
            catch
            {
            }
        }

        public static void GetTrayStartupStatus(out bool runRegistered, out bool approvedEnabled)
        {
            runRegistered = false;
            approvedEnabled = true;
            try
            {
                using (RegistryKey runKey = Registry.CurrentUser.OpenSubKey(RunRegKeyPath, false))
                {
                    if (runKey != null)
                    {
                        string val = runKey.GetValue(RunValueName) as string;
                        runRegistered = !string.IsNullOrEmpty(val);
                    }
                }
            }
            catch
            {
            }

            try
            {
                using (RegistryKey appKey = Registry.CurrentUser.OpenSubKey(StartupApprovedRegKeyPath, false))
                {
                    if (appKey != null)
                    {
                        byte[] raw = appKey.GetValue(RunValueName) as byte[];
                        approvedEnabled = IsStartupApprovedEnabled(raw);
                    }
                }
            }
            catch
            {
            }
        }

        public static void RegisterUserTrayStartup(string repoRoot, string exePath)
        {
            try
            {
                EnsureAppLocatorRegistry(repoRoot, exePath);
                using (RegistryKey runKey = Registry.CurrentUser.CreateSubKey(RunRegKeyPath))
                {
                    if (runKey != null)
                    {
                        string cmd = string.Format("\"{0}\" --tray", exePath);
                        runKey.SetValue(RunValueName, cmd, RegistryValueKind.String);
                    }
                }

                using (RegistryKey appKey = Registry.CurrentUser.CreateSubKey(StartupApprovedRegKeyPath))
                {
                    if (appKey != null)
                    {
                        byte[] existing = appKey.GetValue(RunValueName) as byte[];
                        if (existing != null && !IsStartupApprovedEnabled(existing))
                        {
                            appKey.SetValue(RunValueName, CreateEnabledStartupApprovedBytes(), RegistryValueKind.Binary);
                        }
                    }
                }

                CreateStartMenuShortcut(repoRoot, exePath);
            }
            catch
            {
            }
        }

        public static void UnregisterUserTrayStartup()
        {
            try
            {
                using (RegistryKey runKey = Registry.CurrentUser.OpenSubKey(RunRegKeyPath, true))
                {
                    if (runKey != null)
                    {
                        if (runKey.GetValue(RunValueName) != null)
                        {
                            runKey.DeleteValue(RunValueName, false);
                        }
                    }
                }
            }
            catch
            {
            }
        }

        [ComImport]
        [Guid("00021401-0000-0000-C000-000000000046")]
        private class ShellLinkCoClass
        {
        }

        [ComImport]
        [InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
        [Guid("000214F9-0000-0000-C000-000000000046")]
        private interface IShellLinkW
        {
            void GetPath([Out, MarshalAs(UnmanagedType.LPWStr)] StringBuilder pszFile, int cchMaxPath, IntPtr pfd, int fFlags);
            void GetIDList(out IntPtr ppidl);
            void SetIDList(IntPtr pidl);
            void GetDescription([Out, MarshalAs(UnmanagedType.LPWStr)] StringBuilder pszName, int cchMaxName);
            void SetDescription([MarshalAs(UnmanagedType.LPWStr)] string pszName);
            void GetWorkingDirectory([Out, MarshalAs(UnmanagedType.LPWStr)] StringBuilder pszDir, int cchMaxPath);
            void SetWorkingDirectory([MarshalAs(UnmanagedType.LPWStr)] string pszDir);
            void GetArguments([Out, MarshalAs(UnmanagedType.LPWStr)] StringBuilder pszArgs, int cchMaxPath);
            void SetArguments([MarshalAs(UnmanagedType.LPWStr)] string pszArgs);
            void GetHotkey(out short pwHotkey);
            void SetHotkey(short wHotkey);
            void GetShowCmd(out int piShowCmd);
            void SetShowCmd(int iShowCmd);
            void GetIconLocation([Out, MarshalAs(UnmanagedType.LPWStr)] StringBuilder pszIconPath, int cchIconPath, out int piIcon);
            void SetIconLocation([MarshalAs(UnmanagedType.LPWStr)] string pszIconPath, int iIcon);
            void SetRelativePath([MarshalAs(UnmanagedType.LPWStr)] string pszPathRel, int dwReserved);
            void Resolve(IntPtr hwnd, int fFlags);
            void SetPath([MarshalAs(UnmanagedType.LPWStr)] string pszFile);
        }

        public static bool CreateStartMenuShortcut(string repoRoot, string exePath)
        {
            IShellLinkW link = null;
            try
            {
                string appData = Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData);
                if (string.IsNullOrEmpty(appData))
                {
                    return false;
                }
                string programsDir = Path.Combine(appData, "Microsoft", "Windows", "Start Menu", "Programs");
                if (!Directory.Exists(programsDir))
                {
                    Directory.CreateDirectory(programsDir);
                }
                string lnkPath = Path.Combine(programsDir, "Undervolty.lnk");

                link = (IShellLinkW)new ShellLinkCoClass();
                link.SetPath(exePath);
                link.SetWorkingDirectory(repoRoot);
                link.SetDescription("Undervolty AMD AM5 Curve Optimizer Control Center");

                string icoPath = Path.Combine(Path.GetDirectoryName(exePath) ?? repoRoot, "Undervolty.ico");
                if (File.Exists(icoPath))
                {
                    link.SetIconLocation(icoPath, 0);
                }
                else
                {
                    link.SetIconLocation(exePath, 0);
                }

                System.Runtime.InteropServices.ComTypes.IPersistFile persist = (System.Runtime.InteropServices.ComTypes.IPersistFile)link;
                persist.Save(lnkPath, false);
                return File.Exists(lnkPath);
            }
            catch
            {
                return false;
            }
            finally
            {
                if (link != null && Marshal.IsComObject(link))
                {
                    Marshal.ReleaseComObject(link);
                }
            }
        }

        public static void InvalidateLiveCpuCache()
        {
            lock (CpuCacheLock)
            {
                _cachedLiveCpu = null;
            }
        }

        public static CpuIdentity CloneCpuIdentity(CpuIdentity src)
        {
            CpuIdentity copy = new CpuIdentity();
            if (src == null) return copy;
            copy.CpuName = src.CpuName;
            copy.Cpuid = src.Cpuid;
            copy.PhysicalCores = src.PhysicalCores;
            copy.LogicalThreads = src.LogicalThreads;
            copy.BclkMhz = src.BclkMhz;
            copy.MbVendor = src.MbVendor;
            copy.MbName = src.MbName;
            copy.BiosVersion = src.BiosVersion;
            copy.ArchGeneration = src.ArchGeneration;
            copy.IsX3d = src.IsX3d;
            copy.Ccds = src.Ccds;
            copy.DimmCount = src.DimmCount;
            copy.TotalRamGb = src.TotalRamGb;
            copy.RamSpeedMts = src.RamSpeedMts;
            copy.IsDualRankRam = src.IsDualRankRam;
            copy.ConfiguredPowerLimitW = src.ConfiguredPowerLimitW;
            copy.FusedPowerLimitW = src.FusedPowerLimitW;
            copy.InitialFmaxMhz = src.InitialFmaxMhz;
            copy.HasNonZeroInitialCo = src.HasNonZeroInitialCo;
            copy.MclkMhz = src.MclkMhz;
            copy.UclkMhz = src.UclkMhz;
            copy.FclkMhz = src.FclkMhz;
            copy.VddcrSocV = src.VddcrSocV;
            copy.UclkMode = src.UclkMode;
            copy.ExpoActive = src.ExpoActive;
            copy.CurveShaperSupported = src.CurveShaperSupported;
            copy.CurveShaperHasNonZero = src.CurveShaperHasNonZero;
            return copy;
        }

        public static DateTime GetCurrentOsBootTimeUtc()
        {
            lock (BootTimeCacheLock)
            {
                if (_hasCachedBootTimeUtc)
                {
                    return _cachedBootTimeUtc;
                }
                DateTime bootUtc = DateTime.UtcNow.AddMilliseconds(-(double)NativeMethods.GetTickCount64());
                _cachedBootTimeUtc = bootUtc;
                _hasCachedBootTimeUtc = true;
                return _cachedBootTimeUtc;
            }
        }

        public static bool LoadLiveSmuCacheIfCurrentBoot(string stateDir, CpuIdentity liveCpu, HardwareInfo targetHw)
        {
            return LoadLiveSmuCacheIfCurrentBoot(stateDir, liveCpu, targetHw, GetCurrentOsBootTimeUtc());
        }

        public static bool LoadLiveSmuCacheIfCurrentBoot(string stateDir, CpuIdentity liveCpu, HardwareInfo targetHw, DateTime currentBootUtc)
        {
            if (string.IsNullOrEmpty(stateDir))
            {
                return false;
            }
            string cachePath = Path.Combine(stateDir, "live_smu_cache.json");
            if (!File.Exists(cachePath))
            {
                return false;
            }
            IDictionary<string, object> doc = ParseJsonObject(ReadTextShared(cachePath));
            if (doc == null)
            {
                return false;
            }

            string bootStr = GetString(doc, "bootTimeUtc", string.Empty);
            DateTime cachedBootUtc;
            if (string.IsNullOrEmpty(bootStr) ||
                !DateTime.TryParse(bootStr, CultureInfo.InvariantCulture, DateTimeStyles.RoundtripKind, out cachedBootUtc))
            {
                return false;
            }
            if (cachedBootUtc.Kind == DateTimeKind.Unspecified)
            {
                cachedBootUtc = DateTime.SpecifyKind(cachedBootUtc, DateTimeKind.Utc);
            }
            else
            {
                cachedBootUtc = cachedBootUtc.ToUniversalTime();
            }

            DateTime curUtc = currentBootUtc.Kind == DateTimeKind.Unspecified
                ? DateTime.SpecifyKind(currentBootUtc, DateTimeKind.Utc)
                : currentBootUtc.ToUniversalTime();
            if (Math.Abs((cachedBootUtc - curUtc).TotalSeconds) > 180.0)
            {
                return false;
            }

            IDictionary<string, object> cpuDict = GetDict(doc, "cpu");
            if (cpuDict != null && liveCpu != null)
            {
                string cCpuid = NormalizeCpuid8(GetString(cpuDict, "cpuid", string.Empty));
                string lCpuid = NormalizeCpuid8(liveCpu.Cpuid);
                if (!string.IsNullOrEmpty(cCpuid) && !string.IsNullOrEmpty(lCpuid) &&
                    !string.Equals(cCpuid, lCpuid, StringComparison.OrdinalIgnoreCase))
                {
                    return false;
                }
                string cName = NormalizeWhitespace(GetString(cpuDict, "name", string.Empty));
                string lName = NormalizeWhitespace(liveCpu.CpuName);
                if (!string.IsNullOrEmpty(cName) && !string.IsNullOrEmpty(lName) &&
                    !string.Equals(cName, lName, StringComparison.OrdinalIgnoreCase))
                {
                    return false;
                }
            }

            return ApplySmuInfoJson(doc, targetHw, liveCpu);
        }

        public static bool TryProbePositivePboBoostMhz(CpuIdentity liveCpu, string stateDir, out int observedPeakMhz)
        {
            observedPeakMhz = 0;
            if (liveCpu == null || string.IsNullOrEmpty(liveCpu.CpuName))
            {
                return false;
            }

            bool isZen5 = HardwareAdvisor.DetectIsZen5(liveCpu.CpuName, liveCpu.ArchGeneration, string.Empty);
            if (!HardwareAdvisor.SupportsFmaxBoostOverride(liveCpu.CpuName, liveCpu.IsX3d, isZen5))
            {
                return false;
            }
            int stockCeiling;
            if (!HardwareAdvisor.TryGetStockFusedFmaxCeilingMhz(liveCpu.CpuName, out stockCeiling) || stockCeiling <= 0)
            {
                return false;
            }

            int totalThreads = Environment.ProcessorCount;
            if (totalThreads <= 0)
            {
                return false;
            }
            List<int> threadsToProbe = new List<int>();
            threadsToProbe.Add(0);
            if (liveCpu.Ccds >= 2 && totalThreads >= 4)
            {
                int ccd1First = Math.Min(totalThreads - 1, totalThreads / 2);
                if (ccd1First > 0 && ccd1First < 64)
                {
                    threadsToProbe.Add(ccd1First);
                }
            }

            IntPtr hQuery = IntPtr.Zero;
            double bestMhz = 0.0;
            try
            {
                if (PdhOpenQueryW(null, IntPtr.Zero, out hQuery) != 0 || hQuery == IntPtr.Zero)
                {
                    return false;
                }

                for (int i = 0; i < threadsToProbe.Count; i++)
                {
                    int tid = threadsToProbe[i];
                    if (tid < 0 || tid >= 63) continue;

                    IntPtr hPerf;
                    IntPtr hFreq;
                    string perfPath = string.Format(CultureInfo.InvariantCulture, "\\Processor Information(0,{0})\\% Processor Performance", tid);
                    string freqPath = string.Format(CultureInfo.InvariantCulture, "\\Processor Information(0,{0})\\Processor Frequency", tid);
                    if (PdhAddEnglishCounterW(hQuery, perfPath, IntPtr.Zero, out hPerf) != 0 || hPerf == IntPtr.Zero)
                    {
                        continue;
                    }
                    if (PdhAddEnglishCounterW(hQuery, freqPath, IntPtr.Zero, out hFreq) != 0 || hFreq == IntPtr.Zero)
                    {
                        continue;
                    }

                    int running = 1;
                    using (ManualResetEvent started = new ManualResetEvent(false))
                    {
                        int pinnedTid = tid;
                        Thread worker = new Thread(delegate()
                        {
                            Thread.BeginThreadAffinity();
                            UIntPtr prev = UIntPtr.Zero;
                            try
                            {
                                prev = SetThreadAffinityMask(GetCurrentThread(), (UIntPtr)(1UL << pinnedTid));
                                started.Set();
                                ulong x = 0x123456789ABCDEFUL;
                                while (Interlocked.CompareExchange(ref running, 1, 1) == 1)
                                {
                                    x ^= x << 13;
                                    x ^= x >> 7;
                                    x ^= x << 17;
                                }
                            }
                            catch
                            {
                            }
                            finally
                            {
                                if (prev != UIntPtr.Zero)
                                {
                                    try { SetThreadAffinityMask(GetCurrentThread(), prev); } catch { }
                                }
                                Thread.EndThreadAffinity();
                            }
                        });
                        worker.IsBackground = true;
                        worker.Start();
                        started.WaitOne(150);
                        Thread.Sleep(20);
                        PdhCollectQueryData(hQuery);
                        Thread.Sleep(80);
                        PdhCollectQueryData(hQuery);
                        Interlocked.Exchange(ref running, 0);
                        worker.Join(200);
                    }

                    uint t1;
                    uint t2;
                    PdhFmtCounterValue vp;
                    PdhFmtCounterValue vf;
                    if (PdhGetFormattedCounterValue(hPerf, PdhFmtDoubleNoCap100, out t1, out vp) == 0 &&
                        PdhGetFormattedCounterValue(hFreq, PdhFmtDoubleNoCap100, out t2, out vf) == 0 &&
                        (vp.CStatus == PdhCstatusValidData || vp.CStatus == PdhCstatusNewData) &&
                        (vf.CStatus == PdhCstatusValidData || vf.CStatus == PdhCstatusNewData) &&
                        vf.DoubleValue >= 500.0 && vp.DoubleValue > 0.0)
                    {
                        double mhz = (vf.DoubleValue * vp.DoubleValue) / 100.0;
                        if (mhz > bestMhz && mhz <= 8000.0)
                        {
                            bestMhz = mhz;
                        }
                    }
                }
            }
            catch
            {
                return false;
            }
            finally
            {
                if (hQuery != IntPtr.Zero)
                {
                    try { PdhCloseQuery(hQuery); } catch { }
                }
            }

            int roundedPeak = (int)Math.Round(bestMhz);
            if (roundedPeak < (stockCeiling + 75))
            {
                return false;
            }

            observedPeakMhz = roundedPeak;
            if (!string.IsNullOrEmpty(stateDir))
            {
                try
                {
                    string cachePath = Path.Combine(stateDir, "live_smu_cache.json");
                    bool preserveExisting = false;
                    if (File.Exists(cachePath))
                    {
                        IDictionary<string, object> existing = ParseJsonObject(ReadTextShared(cachePath));
                        if (existing != null)
                        {
                            string src = GetString(existing, "source", string.Empty);
                            string bStr = GetString(existing, "bootTimeUtc", string.Empty);
                            DateTime bDt;
                            if (!string.Equals(src, "pdh_positive_probe", StringComparison.OrdinalIgnoreCase) &&
                                DateTime.TryParse(bStr, CultureInfo.InvariantCulture, DateTimeStyles.RoundtripKind, out bDt) &&
                                Math.Abs((bDt.ToUniversalTime() - GetCurrentOsBootTimeUtc()).TotalSeconds) <= 180.0)
                            {
                                preserveExisting = true;
                            }
                        }
                    }
                    if (!preserveExisting)
                    {
                        Dictionary<string, object> cpuObj = new Dictionary<string, object>();
                        cpuObj["name"] = liveCpu.CpuName ?? string.Empty;
                        cpuObj["cpuid"] = liveCpu.Cpuid ?? string.Empty;

                        Dictionary<string, object> pboObj = new Dictionary<string, object>();
                        pboObj["fmaxMhz"] = observedPeakMhz;

                        Dictionary<string, object> doc = new Dictionary<string, object>();
                        doc["schemaVersion"] = 1;
                        doc["source"] = "pdh_positive_probe";
                        doc["bootTimeUtc"] = GetCurrentOsBootTimeUtc().ToString("O", CultureInfo.InvariantCulture);
                        doc["probedUtc"] = DateTime.UtcNow.ToString("O", CultureInfo.InvariantCulture);
                        doc["cpu"] = cpuObj;
                        doc["pbo"] = pboObj;
                        WriteTextAtomic(cachePath, CreateSerializer().Serialize(doc));
                    }
                }
                catch
                {
                }
            }
            return true;
        }

        public static CpuIdentity GetLiveCpuIdentity()
        {
            lock (CpuCacheLock)
            {
                if (_cachedLiveCpu != null)
                {
                    return _cachedLiveCpu;
                }
                CpuIdentity id = new CpuIdentity();
                double nominalMaxClock = 0.0;
                try
                {
                    using (ManagementObjectSearcher searcher = new ManagementObjectSearcher(
                        "SELECT Name, ProcessorId, NumberOfCores, NumberOfLogicalProcessors, MaxClockSpeed FROM Win32_Processor"))
                    using (ManagementObjectCollection results = searcher.Get())
                    {
                        foreach (ManagementBaseObject mo in results)
                        {
                            using (mo)
                            {
                                object nameObj = mo["Name"];
                                if (nameObj != null)
                                {
                                    id.CpuName = NormalizeWhitespace(nameObj.ToString());
                                }
                                object pidObj = mo["ProcessorId"];
                                if (pidObj != null)
                                {
                                    id.Cpuid = pidObj.ToString().Trim();
                                }
                                object coresObj = mo["NumberOfCores"];
                                if (coresObj != null)
                                {
                                    id.PhysicalCores = Convert.ToInt32(coresObj, CultureInfo.InvariantCulture);
                                }
                                object logObj = mo["NumberOfLogicalProcessors"];
                                if (logObj != null)
                                {
                                    id.LogicalThreads = Convert.ToInt32(logObj, CultureInfo.InvariantCulture);
                                }
                                object maxClkObj = mo["MaxClockSpeed"];
                                if (maxClkObj != null)
                                {
                                    nominalMaxClock = Convert.ToDouble(maxClkObj, CultureInfo.InvariantCulture);
                                }
                                break;
                            }
                        }
                    }
                }
                catch
                {
                    id.LogicalThreads = Environment.ProcessorCount;
                }
                id.BclkMhz = ComputeEffectiveBclkMhz(ReadLiveRegistryCpuMhz(), nominalMaxClock);
                PopulateLiveBoardAndMemoryMetadata(id);
                _cachedLiveCpu = id;
                return id;
            }
        }

        private static void PopulateLiveBoardAndMemoryMetadata(CpuIdentity id)
        {
            if (id == null) return;
            id.IsX3d = !string.IsNullOrEmpty(id.CpuName) &&
                       id.CpuName.IndexOf("X3D", StringComparison.OrdinalIgnoreCase) >= 0;
            id.ArchGeneration = HardwareAdvisor.DetectIsZen5(id.CpuName, string.Empty, string.Empty) ? "Zen5" : "Zen4";
            if (id.PhysicalCores >= 12 ||
                (!string.IsNullOrEmpty(id.CpuName) && Regex.IsMatch(id.CpuName, @"\b(?:7900|7950|9900|9950)", RegexOptions.IgnoreCase)))
            {
                id.Ccds = 2;
            }
            else
            {
                id.Ccds = 1;
            }
            id.CurveShaperSupported = string.Equals(id.ArchGeneration, "Zen5", StringComparison.OrdinalIgnoreCase);

            try
            {
                using (ManagementObjectSearcher bbSearcher = new ManagementObjectSearcher("SELECT Manufacturer, Product FROM Win32_BaseBoard"))
                using (ManagementObjectCollection bbResults = bbSearcher.Get())
                {
                    foreach (ManagementBaseObject mo in bbResults)
                    {
                        using (mo)
                        {
                            object mfg = mo["Manufacturer"];
                            if (mfg != null) id.MbVendor = NormalizeWhitespace(mfg.ToString());
                            object prod = mo["Product"];
                            if (prod != null) id.MbName = NormalizeWhitespace(prod.ToString());
                            break;
                        }
                    }
                }
            }
            catch
            {
            }

            try
            {
                using (ManagementObjectSearcher biosSearcher = new ManagementObjectSearcher("SELECT SMBIOSBIOSVersion FROM Win32_BIOS"))
                using (ManagementObjectCollection biosResults = biosSearcher.Get())
                {
                    foreach (ManagementBaseObject mo in biosResults)
                    {
                        using (mo)
                        {
                            object ver = mo["SMBIOSBIOSVersion"];
                            if (ver != null) id.BiosVersion = NormalizeWhitespace(ver.ToString());
                            break;
                        }
                    }
                }
            }
            catch
            {
            }

            try
            {
                using (ManagementObjectSearcher memSearcher = new ManagementObjectSearcher("SELECT Capacity, ConfiguredClockSpeed, Speed FROM Win32_PhysicalMemory"))
                using (ManagementObjectCollection memResults = memSearcher.Get())
                {
                    int dimms = 0;
                    long totalBytes = 0;
                    int maxSpeed = 0;
                    foreach (ManagementBaseObject mo in memResults)
                    {
                        using (mo)
                        {
                            dimms++;
                            object capObj = mo["Capacity"];
                            if (capObj != null)
                            {
                                totalBytes += Convert.ToInt64(capObj, CultureInfo.InvariantCulture);
                            }
                            int spd = 0;
                            object cfgSpd = mo["ConfiguredClockSpeed"];
                            if (cfgSpd != null)
                            {
                                spd = Convert.ToInt32(cfgSpd, CultureInfo.InvariantCulture);
                            }
                            if (spd <= 0)
                            {
                                object rawSpd = mo["Speed"];
                                if (rawSpd != null)
                                {
                                    spd = Convert.ToInt32(rawSpd, CultureInfo.InvariantCulture);
                                }
                            }
                            if (spd > maxSpeed)
                            {
                                maxSpeed = spd;
                            }
                        }
                    }
                    if (dimms > 0)
                    {
                        id.DimmCount = dimms;
                        int totalGb = (int)Math.Round(totalBytes / 1073741824.0);
                        id.TotalRamGb = totalGb;
                        id.RamSpeedMts = maxSpeed;
                        int perStick = (totalGb > 0) ? (int)Math.Round(totalGb / (double)dimms) : 0;
                        id.IsDualRankRam = (perStick >= 32);
                    }
                }
            }
            catch
            {
            }
        }

        public static bool ApplySmuInfoJson(string json, HardwareInfo targetHw, CpuIdentity targetCpu)
        {
            IDictionary<string, object> parsed = ParseJsonObject(json);
            return ApplySmuInfoJson(parsed, targetHw, targetCpu);
        }

        public static bool ApplySmuInfoJson(IDictionary<string, object> smuInfo, HardwareInfo targetHw, CpuIdentity targetCpu)
        {
            if (smuInfo == null)
            {
                return false;
            }
            if (targetHw == null && targetCpu == null)
            {
                return false;
            }

            IDictionary<string, object> cpu = GetDict(smuInfo, "cpu");
            if (cpu != null)
            {
                string name = NormalizeWhitespace(GetString(cpu, "name", string.Empty));
                string codeName = GetString(cpu, "codeName", string.Empty);
                string cpuid = GetString(cpu, "cpuid", string.Empty);
                string arch = GetString(cpu, "archGeneration", string.Empty);
                bool? isX3d = GetNullableBool(cpu, "isX3d");
                string mbVendor = GetString(cpu, "mbVendor", string.Empty);
                string mbName = GetString(cpu, "mbName", string.Empty);
                string biosVer = GetString(cpu, "biosVersion", string.Empty);
                string agesaVer = GetString(cpu, "agesaVersion", string.Empty);

                if (targetHw != null)
                {
                    if (!string.IsNullOrEmpty(name)) targetHw.CpuName = name;
                    if (!string.IsNullOrEmpty(codeName)) targetHw.CodeName = codeName;
                    if (!string.IsNullOrEmpty(cpuid)) targetHw.Cpuid = cpuid;
                    if (!string.IsNullOrEmpty(arch)) targetHw.ArchGeneration = arch;
                    if (isX3d.HasValue) targetHw.IsX3d = isX3d.Value;
                    if (!string.IsNullOrEmpty(mbVendor)) targetHw.MbVendor = mbVendor;
                    if (!string.IsNullOrEmpty(mbName)) targetHw.MbName = mbName;
                    if (!string.IsNullOrEmpty(biosVer)) targetHw.BiosVersion = biosVer;
                    if (!string.IsNullOrEmpty(agesaVer)) targetHw.AgesaVersion = agesaVer;
                }
                if (targetCpu != null)
                {
                    if (!string.IsNullOrEmpty(name)) targetCpu.CpuName = name;
                    if (!string.IsNullOrEmpty(cpuid)) targetCpu.Cpuid = cpuid;
                    if (!string.IsNullOrEmpty(arch)) targetCpu.ArchGeneration = arch;
                    if (isX3d.HasValue) targetCpu.IsX3d = isX3d.Value;
                    if (!string.IsNullOrEmpty(mbVendor)) targetCpu.MbVendor = mbVendor;
                    if (!string.IsNullOrEmpty(mbName)) targetCpu.MbName = mbName;
                    if (!string.IsNullOrEmpty(biosVer)) targetCpu.BiosVersion = biosVer;
                }
            }

            IDictionary<string, object> topo = GetDict(smuInfo, "topology");
            if (topo != null)
            {
                int phys = GetInt(topo, "physicalCores", 0);
                int logical = GetInt(topo, "logicalThreads", 0);
                int ccds = GetInt(topo, "ccds", 0);
                if (targetHw != null)
                {
                    if (phys > 0) targetHw.PhysicalCores = phys;
                    if (logical > 0) targetHw.LogicalThreads = logical;
                    if (ccds > 0) targetHw.Ccds = ccds;
                }
                if (targetCpu != null)
                {
                    if (phys > 0) targetCpu.PhysicalCores = phys;
                    if (logical > 0) targetCpu.LogicalThreads = logical;
                    if (ccds > 0) targetCpu.Ccds = ccds;
                }
            }

            ApplyExtendedTelemetryDicts(null, smuInfo, targetHw, targetCpu);
            return true;
        }

        private static void ApplyExtendedTelemetryDicts(
            IDictionary<string, object> hwDict,
            IDictionary<string, object> rootDict,
            HardwareInfo targetHw,
            CpuIdentity targetCpu)
        {
            IDictionary<string, object> pbo = rootDict != null ? GetDict(rootDict, "pbo") : null;
            IDictionary<string, object> memFab = null;
            if (hwDict != null) memFab = GetDict(hwDict, "memoryAndFabric");
            if (memFab == null && rootDict != null) memFab = GetDict(rootDict, "memoryAndFabric");

            IDictionary<string, object> clocks = null;
            if (hwDict != null) clocks = GetDict(hwDict, "clocksAndPower");
            if (clocks == null && rootDict != null) clocks = GetDict(rootDict, "clocksAndPower");

            IDictionary<string, object> cs = null;
            if (hwDict != null) cs = GetDict(hwDict, "curveShaper");
            if (cs == null && rootDict != null) cs = GetDict(rootDict, "curveShaper");

            int configuredPpt = 0;
            if (hwDict != null) configuredPpt = GetInt(hwDict, "configuredPowerLimitW", 0);
            if (configuredPpt <= 0 && pbo != null) configuredPpt = GetInt(pbo, "configuredPowerLimitW", 0);
            if (configuredPpt <= 0 && pbo != null)
            {
                IDictionary<string, object> sysPwr = GetDict(pbo, "systemPowerLimit");
                if (sysPwr != null) configuredPpt = GetInt(sysPwr, "powerLimit", 0);
            }
            if (configuredPpt <= 0 && rootDict != null) configuredPpt = GetInt(rootDict, "configuredPowerLimitW", 0);
            if (configuredPpt > 1000) configuredPpt = (int)Math.Round(configuredPpt / 1000.0);

            int configuredTemp = 0;
            if (hwDict != null) configuredTemp = GetInt(hwDict, "configuredTempLimitC", 0);
            if (configuredTemp <= 0 && pbo != null) configuredTemp = GetInt(pbo, "configuredTempLimitC", 0);
            if (configuredTemp <= 0 && pbo != null)
            {
                IDictionary<string, object> sysPwr = GetDict(pbo, "systemPowerLimit");
                if (sysPwr != null) configuredTemp = GetInt(sysPwr, "temperatureLimit", 0);
            }

            int fusedPpt = 0;
            if (hwDict != null) fusedPpt = GetInt(hwDict, "fusedPowerLimitW", 0);
            if (fusedPpt <= 0 && pbo != null) fusedPpt = GetInt(pbo, "fusedPowerLimitW", 0);
            if (fusedPpt <= 0 && pbo != null)
            {
                IDictionary<string, object> fused = GetDict(pbo, "fusedLimits");
                if (fused != null) fusedPpt = GetInt(fused, "powerLimit", 0);
            }
            if (fusedPpt <= 0 && rootDict != null) fusedPpt = GetInt(rootDict, "fusedPowerLimitW", 0);
            if (fusedPpt > 1000) fusedPpt = (int)Math.Round(fusedPpt / 1000.0);

            int fmaxMhz = 0;
            if (hwDict != null) fmaxMhz = GetInt(hwDict, "initialFmaxMhz", 0);
            if (fmaxMhz <= 0 && pbo != null) fmaxMhz = GetInt(pbo, "fmaxMhz", 0);
            if (fmaxMhz <= 0 && rootDict != null) fmaxMhz = GetInt(rootDict, "fmaxMhz", 0);
            if (fmaxMhz < 2000 || fmaxMhz > 8000) fmaxMhz = 0;

            bool? hasNonZeroCo = null;
            if (hwDict != null) hasNonZeroCo = GetNullableBool(hwDict, "hasNonZeroInitialCo");
            if (!hasNonZeroCo.HasValue && pbo != null) hasNonZeroCo = GetNullableBool(pbo, "hasNonZeroCo");

            double mclk = 0.0;
            double uclk = 0.0;
            double fclk = 0.0;
            double vsoc = 0.0;
            string uclkMode = string.Empty;
            bool? expoActive = null;

            if (memFab != null)
            {
                mclk = GetDouble(memFab, "mclkMhz", 0.0);
                uclk = GetDouble(memFab, "uclkMhz", 0.0);
                fclk = GetDouble(memFab, "fclkMhz", 0.0);
                vsoc = GetDouble(memFab, "vddcrSocV", 0.0);
                uclkMode = GetString(memFab, "uclkMode", string.Empty);
                expoActive = GetNullableBool(memFab, "expoActive");
            }
            if (clocks != null)
            {
                if (mclk <= 0.0) mclk = GetDouble(clocks, "mclkMhz", 0.0);
                if (uclk <= 0.0) uclk = GetDouble(clocks, "uclkMhz", 0.0);
                if (fclk <= 0.0) fclk = GetDouble(clocks, "fclkMhz", 0.0);
                if (vsoc <= 0.0) vsoc = GetDouble(clocks, "vddcrSocV", 0.0);
                double clkBclk = GetDouble(clocks, "bclkMhz", 0.0);
                if (clkBclk >= 95.0 && clkBclk <= 120.0)
                {
                    if (targetHw != null) targetHw.BclkMhz = Math.Round(clkBclk, 3);
                    if (targetCpu != null) targetCpu.BclkMhz = Math.Round(clkBclk, 3);
                }
            }
            if (hwDict != null)
            {
                if (mclk <= 0.0) mclk = GetDouble(hwDict, "mclkMhz", 0.0);
                if (uclk <= 0.0) uclk = GetDouble(hwDict, "uclkMhz", 0.0);
                if (fclk <= 0.0) fclk = GetDouble(hwDict, "fclkMhz", 0.0);
                if (vsoc <= 0.0) vsoc = GetDouble(hwDict, "vddcrSocV", 0.0);
                if (string.IsNullOrEmpty(uclkMode)) uclkMode = GetString(hwDict, "uclkMode", string.Empty);
                if (!expoActive.HasValue) expoActive = GetNullableBool(hwDict, "expoActive");
            }
            if (!expoActive.HasValue && pbo != null)
            {
                expoActive = GetNullableBool(pbo, "isExpoActive");
            }

            if (double.IsNaN(mclk) || double.IsInfinity(mclk) || mclk <= 100.0 || mclk >= 10000.0) mclk = 0.0;
            if (double.IsNaN(uclk) || double.IsInfinity(uclk) || uclk <= 100.0 || uclk >= 10000.0) uclk = 0.0;
            if (double.IsNaN(fclk) || double.IsInfinity(fclk) || fclk <= 100.0 || fclk >= 10000.0) fclk = 0.0;
            if (double.IsNaN(vsoc) || double.IsInfinity(vsoc) || vsoc <= 0.1 || vsoc >= 2.5) vsoc = 0.0;

            string normalizedUclk = HardwareAdvisor.ResolveNormalizedUclkMode(uclkMode, mclk, uclk);
            if (string.Equals(normalizedUclk, "Unknown", StringComparison.Ordinal) && string.IsNullOrEmpty(uclkMode))
            {
                normalizedUclk = string.Empty;
            }

            bool? csSupported = null;
            bool? csHasNonZero = null;
            if (cs != null)
            {
                csSupported = GetNullableBool(cs, "supported");
                csHasNonZero = GetNullableBool(cs, "hasNonZero");
            }
            if (hwDict != null)
            {
                if (!csSupported.HasValue) csSupported = GetNullableBool(hwDict, "curveShaperSupported");
                if (!csHasNonZero.HasValue) csHasNonZero = GetNullableBool(hwDict, "curveShaperHasNonZero");
            }

            int dimmCount = hwDict != null ? GetInt(hwDict, "dimmCount", 0) : 0;
            int totalRamGb = hwDict != null ? GetInt(hwDict, "totalRamGb", 0) : 0;
            int ramSpeedMts = hwDict != null ? GetInt(hwDict, "ramSpeedMts", 0) : 0;
            bool? isDualRank = hwDict != null ? GetNullableBool(hwDict, "isDualRankRam") : null;

            if (targetHw != null)
            {
                if (configuredPpt > 0) targetHw.ConfiguredPowerLimitW = configuredPpt;
                if (configuredTemp > 0) targetHw.ConfiguredTempLimitC = configuredTemp;
                if (fusedPpt > 0) targetHw.FusedPowerLimitW = fusedPpt;
                if (fmaxMhz > 0 && targetHw.InitialFmaxMhz <= 0) targetHw.InitialFmaxMhz = fmaxMhz;
                if (hasNonZeroCo.HasValue) targetHw.HasNonZeroInitialCo = hasNonZeroCo.Value;
                if (mclk > 0.0) targetHw.MclkMhz = Math.Round(mclk, 1);
                if (uclk > 0.0) targetHw.UclkMhz = Math.Round(uclk, 1);
                if (fclk > 0.0) targetHw.FclkMhz = Math.Round(fclk, 1);
                if (vsoc > 0.0) targetHw.VddcrSocV = Math.Round(vsoc, 4);
                if (!string.IsNullOrEmpty(normalizedUclk)) targetHw.UclkMode = normalizedUclk;
                if (expoActive.HasValue) targetHw.ExpoActive = expoActive.Value;
                if (csSupported.HasValue) targetHw.CurveShaperSupported = csSupported.Value;
                if (csHasNonZero.HasValue) targetHw.CurveShaperHasNonZero = csHasNonZero.Value;
                if (dimmCount > 0) targetHw.DimmCount = dimmCount;
                if (totalRamGb > 0) targetHw.TotalRamGb = totalRamGb;
                if (ramSpeedMts > 0) targetHw.RamSpeedMts = ramSpeedMts;
                if (isDualRank.HasValue) targetHw.IsDualRankRam = isDualRank.Value;
            }

            if (targetCpu != null)
            {
                if (configuredPpt > 0) targetCpu.ConfiguredPowerLimitW = configuredPpt;
                if (configuredTemp > 0) targetCpu.ConfiguredTempLimitC = configuredTemp;
                if (fusedPpt > 0) targetCpu.FusedPowerLimitW = fusedPpt;
                if (fmaxMhz > 0 && targetCpu.InitialFmaxMhz <= 0) targetCpu.InitialFmaxMhz = fmaxMhz;
                if (hasNonZeroCo.HasValue) targetCpu.HasNonZeroInitialCo = hasNonZeroCo.Value;
                if (mclk > 0.0) targetCpu.MclkMhz = Math.Round(mclk, 1);
                if (uclk > 0.0) targetCpu.UclkMhz = Math.Round(uclk, 1);
                if (fclk > 0.0) targetCpu.FclkMhz = Math.Round(fclk, 1);
                if (vsoc > 0.0) targetCpu.VddcrSocV = Math.Round(vsoc, 4);
                if (!string.IsNullOrEmpty(normalizedUclk)) targetCpu.UclkMode = normalizedUclk;
                if (expoActive.HasValue) targetCpu.ExpoActive = expoActive.Value;
                if (csSupported.HasValue) targetCpu.CurveShaperSupported = csSupported.Value;
                if (csHasNonZero.HasValue) targetCpu.CurveShaperHasNonZero = csHasNonZero.Value;
                if (dimmCount > 0) targetCpu.DimmCount = dimmCount;
                if (totalRamGb > 0) targetCpu.TotalRamGb = totalRamGb;
                if (ramSpeedMts > 0) targetCpu.RamSpeedMts = ramSpeedMts;
                if (isDualRank.HasValue) targetCpu.IsDualRankRam = isDualRank.Value;
            }
        }

        public static CpuMatchResult CompareCpuIdentity(HardwareInfo savedHw, CpuIdentity liveCpu)
        {
            CpuMatchResult res = new CpuMatchResult();
            res.Matches = true;
            if (savedHw == null || liveCpu == null)
            {
                return res;
            }
            string savedName = NormalizeWhitespace(savedHw.CpuName);
            string liveName = NormalizeWhitespace(liveCpu.CpuName);
            if (string.IsNullOrEmpty(savedName) || string.IsNullOrEmpty(liveName))
            {
                return res;
            }

            if (!string.Equals(savedName, liveName, StringComparison.OrdinalIgnoreCase))
            {
                res.Matches = false;
                res.Reason = string.Format("Saved tune is for {0}, but live CPU is {1}.", savedName, liveName);
                return res;
            }

            string sId = NormalizeHexId(savedHw.Cpuid);
            string lId = NormalizeHexId(liveCpu.Cpuid);
            if (!string.IsNullOrEmpty(sId) && !string.IsNullOrEmpty(lId))
            {
                bool idMatch = string.Equals(sId, lId, StringComparison.OrdinalIgnoreCase) ||
                               (sId.Length >= 8 && lId.Length > sId.Length && lId.EndsWith(sId, StringComparison.OrdinalIgnoreCase)) ||
                               (lId.Length >= 8 && sId.Length > lId.Length && sId.EndsWith(lId, StringComparison.OrdinalIgnoreCase));
                if (!idMatch)
                {
                    res.Matches = false;
                    res.Reason = string.Format("CPUID changed ({0} vs {1}).", savedHw.Cpuid, liveCpu.Cpuid);
                    return res;
                }
            }

            if (savedHw.PhysicalCores > 0 && liveCpu.PhysicalCores > 0)
            {
                if (liveCpu.PhysicalCores > savedHw.PhysicalCores)
                {
                    res.Matches = false;
                    res.Reason = string.Format("Live CPU has {0} cores, exceeding saved {1}-core tune.", liveCpu.PhysicalCores, savedHw.PhysicalCores);
                    return res;
                }
                if (liveCpu.PhysicalCores < savedHw.PhysicalCores)
                {
                    res.Matches = true;
                    res.IsGameModeSubset = true;
                    res.Reason = string.Format("BIOS Game Mode / Downcore active ({0} of {1} cores enabled).", liveCpu.PhysicalCores, savedHw.PhysicalCores);
                    return res;
                }
            }

            return res;
        }

        private static string NormalizeWhitespace(string s)
        {
            if (string.IsNullOrEmpty(s)) return string.Empty;
            return Regex.Replace(s.Trim(), @"\s+", " ");
        }

        private static string NormalizeHexId(string s)
        {
            if (string.IsNullOrEmpty(s)) return string.Empty;
            string cleaned = s.Trim();
            if (cleaned.StartsWith("0x", StringComparison.OrdinalIgnoreCase))
            {
                cleaned = cleaned.Substring(2);
            }
            return cleaned.Trim().ToUpperInvariant();
        }

        public static BiosGuideInfo ResolveVendorBiosGuide(string mbVendor, string mbName)
        {
            string v = (mbVendor ?? string.Empty).Trim();
            string m = (mbName ?? string.Empty).Trim();
            string detected = string.Empty;

            if (Regex.IsMatch(v, "ASUS|ASUSTEK", RegexOptions.IgnoreCase)) detected = "ASUS";
            else if (Regex.IsMatch(v, "MSI|MICRO-STAR", RegexOptions.IgnoreCase)) detected = "MSI";
            else if (Regex.IsMatch(v, "GIGABYTE", RegexOptions.IgnoreCase)) detected = "Gigabyte";
            else if (Regex.IsMatch(v, "ASROCK", RegexOptions.IgnoreCase)) detected = "ASRock";

            if (string.IsNullOrEmpty(detected))
            {
                if (Regex.IsMatch(m, @"ASUS|\bROG\b|\bTUF\b|STRIX|CROSSHAIR|PROART|\bPRIME\b", RegexOptions.IgnoreCase)) detected = "ASUS";
                else if (Regex.IsMatch(m, @"\bMSI\b|\bMPG\b|\bMAG\b|\bMEG\b|TOMAHAWK|CARBON|MORTAR|GODLIKE", RegexOptions.IgnoreCase)) detected = "MSI";
                else if (Regex.IsMatch(m, @"GIGABYTE|AORUS|\bAERO\b|\bEAGLE\b|DS3H", RegexOptions.IgnoreCase)) detected = "Gigabyte";
                else if (Regex.IsMatch(m, @"ASROCK|TAICHI|STEEL LEGEND|PHANTOM GAMING|PRO RS|RIPTIDE|LIVEMIXER|\bNOVA\b", RegexOptions.IgnoreCase)) detected = "ASRock";
                else detected = "Generic AM5";
            }

            BiosGuideInfo g = new BiosGuideInfo();
            g.Vendor = detected;
            g.SaveKey = "F10";

            if (detected == "ASUS")
            {
                g.EntryKey = "Del or F2 -> F7 (Advanced Mode)";
                g.PboPath = "Ai Tweaker -> Precision Boost Overdrive";
                g.CurveOptimizerPath = "Ai Tweaker -> Precision Boost Overdrive -> Curve Optimizer";
                g.MenuNote = "Or Advanced -> AMD Overclocking -> PBO; never set conflicting values in both menus.";
            }
            else if (detected == "MSI")
            {
                g.EntryKey = "Del -> F7 (Advanced Mode)";
                g.PboPath = "OC -> Advanced CPU Configuration -> AMD Overclocking -> PBO";
                g.CurveOptimizerPath = "OC -> Advanced CPU Configuration -> AMD Overclocking -> PBO -> Curve Optimizer";
                g.MenuNote = "Accept the AMD Overclocking disclaimer if prompted; avoid duplicating under Settings.";
            }
            else if (detected == "Gigabyte")
            {
                g.EntryKey = "Del -> F2 (Advanced Mode)";
                g.PboPath = "Tweaker -> Advanced CPU Settings -> AMD Overclocking -> PBO";
                g.CurveOptimizerPath = "Tweaker -> Advanced CPU Settings -> AMD Overclocking -> PBO -> Curve Optimizer";
                g.MenuNote = "Also under Settings -> AMD Overclocking -> PBO; configure in only one menu.";
            }
            else if (detected == "ASRock")
            {
                g.EntryKey = "F2 or Del -> F6 (Advanced Mode)";
                g.PboPath = "OC Tweaker -> AMD Overclocking -> Precision Boost Overdrive";
                g.CurveOptimizerPath = "OC Tweaker -> AMD Overclocking -> Precision Boost Overdrive -> Curve Optimizer";
                g.MenuNote = "Also under Advanced -> AMD Overclocking -> PBO; avoid configuring both menus.";
            }
            else
            {
                g.EntryKey = "Del or F2 -> Advanced Mode";
                g.PboPath = "Advanced -> AMD Overclocking -> Precision Boost Overdrive";
                g.CurveOptimizerPath = "Advanced -> AMD Overclocking -> Precision Boost Overdrive -> Curve Optimizer";
                g.MenuNote = "AMD Overclocking -> Precision Boost Overdrive is the universal AGESA BIOS path.";
            }

            return g;
        }

        public static string ReadTextShared(string path)
        {
            if (string.IsNullOrEmpty(path) || !File.Exists(path))
            {
                return null;
            }
            try
            {
                using (FileStream fs = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete))
                using (StreamReader sr = new StreamReader(fs, Encoding.UTF8, true))
                {
                    return sr.ReadToEnd();
                }
            }
            catch
            {
                return null;
            }
        }

        public static void WriteTextAtomic(string path, string content)
        {
            string dir = Path.GetDirectoryName(path);
            if (!string.IsNullOrEmpty(dir) && !Directory.Exists(dir))
            {
                Directory.CreateDirectory(dir);
            }
            string tmp = string.Format(
                CultureInfo.InvariantCulture,
                "{0}.tmp.{1}.{2}",
                path,
                Process.GetCurrentProcess().Id,
                Guid.NewGuid().ToString("N").Substring(0, 8));
            byte[] bytes = new UTF8Encoding(false).GetBytes(content ?? string.Empty);

            using (FileStream fs = new FileStream(tmp, FileMode.Create, FileAccess.Write, FileShare.None))
            {
                fs.Write(bytes, 0, bytes.Length);
                fs.Flush(true);
            }

            if (File.Exists(path))
            {
                FileAttributes existingAttr = File.GetAttributes(path);
                if ((existingAttr & FileAttributes.ReparsePoint) != 0)
                {
                    try { if (File.Exists(tmp)) File.Delete(tmp); } catch { }
                    throw new IOException("Refusing to atomically overwrite reparse point: " + path);
                }
            }

            for (int attempt = 1; attempt <= 5; attempt++)
            {
                try
                {
                    NativeMethods.MoveReplaceWriteThrough(tmp, path);
                    return;
                }
                catch
                {
                    if (attempt == 5)
                    {
                        try { if (File.Exists(tmp)) File.Delete(tmp); } catch { }
                        throw;
                    }
                    Thread.Sleep(40);
                }
            }
        }

        public static IDictionary<string, object> ParseJsonObject(string json)
        {
            if (string.IsNullOrEmpty(json))
            {
                return null;
            }
            try
            {
                object obj = CreateSerializer().DeserializeObject(json);
                return obj as IDictionary<string, object>;
            }
            catch
            {
                return null;
            }
        }

        public static object[] ParseJsonArray(string json)
        {
            if (string.IsNullOrEmpty(json))
            {
                return new object[0];
            }
            try
            {
                object obj = CreateSerializer().DeserializeObject(json);
                object[] arr = obj as object[];
                if (arr != null)
                {
                    return arr;
                }
                IDictionary<string, object> single = obj as IDictionary<string, object>;
                if (single != null)
                {
                    return new object[] { single };
                }
            }
            catch
            {
            }
            return new object[0];
        }

        public static AppSnapshot LoadSnapshot(string repoRoot, string stateDirOverride, bool allowSampleFallback)
        {
            AppSnapshot snap = new AppSnapshot();
            snap.RepoRoot = string.IsNullOrEmpty(repoRoot) ? ResolveRepoRoot() : repoRoot;
            snap.DataRoot = ResolveDataRoot(snap.RepoRoot);
            snap.IsInstalled = File.Exists(Path.Combine(snap.RepoRoot, "install_manifest.json"));
            snap.IsRunningFromTransientFolder = IsTransientDownloadOrTempFolder(snap.RepoRoot);
            snap.StateDir = string.IsNullOrEmpty(stateDirOverride)
                ? Path.Combine(snap.DataRoot, "state")
                : stateDirOverride;
            snap.ProfilesDir = ResolveProfilesDir(snap.DataRoot, stateDirOverride);
            snap.LogsDir = Path.Combine(snap.DataRoot, "logs");
            snap.ReportsDir = Path.Combine(snap.DataRoot, "reports");
            string logsDir = snap.LogsDir;
            string reportsDir = snap.ReportsDir;

            snap.LiveCpu = CloneCpuIdentity(GetLiveCpuIdentity());
            snap.TelemetryConsent = LoadTelemetryConsent(snap.StateDir);
            string liveVaultHash = ComputeCloudVaultHash();
            snap.CloudVaultHashPrefix = (!string.IsNullOrEmpty(liveVaultHash) && liveVaultHash.Length >= 8)
                ? liveVaultHash.Substring(0, 8)
                : string.Empty;

            bool runReg;
            bool approved;
            GetTrayStartupStatus(out runReg, out approved);
            snap.TrayRunRegistered = runReg;
            snap.TaskManagerStartupApproved = approved;

            string statePath = Path.Combine(snap.StateDir, "state.json");
            snap.State = LoadStateFile(statePath);
            bool stateIsCompleted = snap.State.HasState &&
                string.Equals(snap.State.Status, "COMPLETED", StringComparison.OrdinalIgnoreCase);
            snap.HasApplyScript = stateIsCompleted && File.Exists(Path.Combine(reportsDir, "Apply-FinalOverclock.ps1"));
            snap.CrashAlert = LoadPostCrashAlert(Path.Combine(snap.StateDir, "post_crash_alert.json"));
            snap.BootMeta = LoadBootMeta(Path.Combine(snap.StateDir, "boot_auto_apply.json"));
            snap.BootGuard = LoadBootGuard(Path.Combine(snap.StateDir, "boot_apply_guard.json"));
            snap.RunHistory = LoadRunHistory(Path.Combine(snap.StateDir, "run_history.json"));
            snap.RecentEvents = LoadRecentEvents(Path.Combine(logsDir, "events.jsonl"), 40);
            snap.SavedProfiles = LoadSavedProfiles(snap.ProfilesDir, snap.LiveCpu);

            // Detect active run via cross-elevation active_run.json heartbeat
            DetectActiveRun(snap);

            // If user explicitly closed the tuning console (CTRL_CLOSE_EVENT), treat stale RUNNING state as PAUSED immediately
            if (snap.State.HasState &&
                !snap.IsRunActive &&
                string.Equals(snap.State.Status, "RUNNING", StringComparison.OrdinalIgnoreCase) &&
                File.Exists(Path.Combine(snap.StateDir, "console_closed_by_user.json")))
            {
                snap.State.Status = "PAUSED";
                if (string.IsNullOrEmpty(snap.State.Progress.ActiveStageLabel))
                {
                    snap.State.Progress.ActiveStageLabel = "Paused when tuning console was closed";
                }
            }

            if (!snap.State.HasState && allowSampleFallback)
            {
                ApplySampleShowcase(snap);
            }
            else if (snap.State.HasState)
            {
                if (!snap.State.IsSimulated)
                {
                    LoadLiveSmuCacheIfCurrentBoot(snap.StateDir, snap.LiveCpu, null);
                }
                snap.CpuMatch = CompareCpuIdentity(snap.State.Hardware, snap.LiveCpu);
                if (snap.CpuMatch.Matches && !snap.State.IsSimulated)
                {
                    BackfillLiveMetadataIntoHardware(snap.State.Hardware, snap.LiveCpu);
                }
                if (IsCpuMismatchWithSavedState(snap))
                {
                    string guideVendor = !string.IsNullOrEmpty(snap.LiveCpu.MbVendor) ? snap.LiveCpu.MbVendor : snap.State.Hardware.MbVendor;
                    string guideBoard = !string.IsNullOrEmpty(snap.LiveCpu.MbName) ? snap.LiveCpu.MbName : snap.State.Hardware.MbName;
                    snap.BiosGuide = ResolveVendorBiosGuide(guideVendor, guideBoard);
                    snap.HasApplyScript = false;
                }
                else
                {
                    snap.BiosGuide = ResolveVendorBiosGuide(snap.State.Hardware.MbVendor, snap.State.Hardware.MbName);
                }
                MarkActiveSavedProfile(snap);
                EnsureCompletedStateInRunHistory(snap);
            }
            else
            {
                LoadLiveSmuCacheIfCurrentBoot(snap.StateDir, snap.LiveCpu, snap.State.Hardware);
                snap.BiosGuide = ResolveVendorBiosGuide(snap.LiveCpu.MbVendor, snap.LiveCpu.MbName);
                snap.State.Hardware.CpuName = string.IsNullOrEmpty(snap.LiveCpu.CpuName) ? "AMD Ryzen AM5" : snap.LiveCpu.CpuName;
                snap.State.Hardware.Cpuid = snap.LiveCpu.Cpuid;
                snap.State.Hardware.PhysicalCores = snap.LiveCpu.PhysicalCores;
                snap.State.Hardware.LogicalThreads = snap.LiveCpu.LogicalThreads;
                snap.State.Hardware.BclkMhz = snap.LiveCpu.BclkMhz;
                snap.State.Hardware.MbVendor = snap.LiveCpu.MbVendor;
                snap.State.Hardware.MbName = string.IsNullOrEmpty(snap.LiveCpu.MbName) ? "AM5 Motherboard" : snap.LiveCpu.MbName;
                snap.State.Hardware.BiosVersion = snap.LiveCpu.BiosVersion;
                snap.State.Hardware.ArchGeneration = snap.LiveCpu.ArchGeneration;
                snap.State.Hardware.IsX3d = snap.LiveCpu.IsX3d;
                snap.State.Hardware.Ccds = snap.LiveCpu.Ccds;
                BackfillLiveMetadataIntoHardware(snap.State.Hardware, snap.LiveCpu);
            }

            // Determine Startup Auto-Apply effective status & CPU-upgrade context
            DetectCpuUpgradeContext(snap);
            bool bootInstalled = snap.BootMeta.Installed &&
                                 !string.Equals(snap.BootMeta.Status, "DISABLED_CPU_CHANGED", StringComparison.OrdinalIgnoreCase);
            snap.StartupAutoApplyEffective = bootInstalled &&
                                             snap.TaskManagerStartupApproved &&
                                             !IsCpuMismatchWithSavedState(snap) &&
                                             !snap.IsCpuUpgradePending;

            ComputeNextRecommendedProfile(snap);
            ComputeHealthState(snap);
            PopulateSiliconModel(snap);
            UiPreferences snapPrefs = LoadUiPreferences(snap.StateDir);
            snap.AdvisorReport = HardwareAdvisor.BuildReport(snap, snapPrefs);
            return snap;
        }

        private static void BackfillLiveMetadataIntoHardware(HardwareInfo hw, CpuIdentity live)
        {
            if (hw == null || live == null) return;
            if (string.IsNullOrEmpty(hw.MbVendor) && !string.IsNullOrEmpty(live.MbVendor))
            {
                hw.MbVendor = live.MbVendor;
            }
            if ((string.IsNullOrEmpty(hw.MbName) || string.Equals(hw.MbName, "AM5 Motherboard", StringComparison.OrdinalIgnoreCase)) &&
                !string.IsNullOrEmpty(live.MbName))
            {
                hw.MbName = live.MbName;
            }
            if (string.IsNullOrEmpty(hw.BiosVersion) && !string.IsNullOrEmpty(live.BiosVersion))
            {
                hw.BiosVersion = live.BiosVersion;
            }
            if (hw.DimmCount <= 0 && live.DimmCount > 0)
            {
                hw.DimmCount = live.DimmCount;
                hw.TotalRamGb = live.TotalRamGb;
                hw.RamSpeedMts = live.RamSpeedMts;
                hw.IsDualRankRam = live.IsDualRankRam;
            }
            if (hw.ConfiguredPowerLimitW <= 0 && live.ConfiguredPowerLimitW > 0)
            {
                hw.ConfiguredPowerLimitW = live.ConfiguredPowerLimitW;
            }
            if (hw.FusedPowerLimitW <= 0 && live.FusedPowerLimitW > 0)
            {
                hw.FusedPowerLimitW = live.FusedPowerLimitW;
            }
            if (hw.InitialFmaxMhz <= 0 && live.InitialFmaxMhz > 0)
            {
                hw.InitialFmaxMhz = live.InitialFmaxMhz;
            }
            if (!hw.HasNonZeroInitialCo.HasValue && live.HasNonZeroInitialCo.HasValue)
            {
                hw.HasNonZeroInitialCo = live.HasNonZeroInitialCo.Value;
            }
            if (hw.MclkMhz <= 0.0 && live.MclkMhz > 0.0) hw.MclkMhz = live.MclkMhz;
            if (hw.UclkMhz <= 0.0 && live.UclkMhz > 0.0) hw.UclkMhz = live.UclkMhz;
            if (hw.FclkMhz <= 0.0 && live.FclkMhz > 0.0) hw.FclkMhz = live.FclkMhz;
            if (hw.VddcrSocV <= 0.0 && live.VddcrSocV > 0.0) hw.VddcrSocV = live.VddcrSocV;
            if (string.IsNullOrEmpty(hw.UclkMode) && !string.IsNullOrEmpty(live.UclkMode)) hw.UclkMode = live.UclkMode;
            if (!hw.ExpoActive.HasValue && live.ExpoActive.HasValue) hw.ExpoActive = live.ExpoActive.Value;
            if (!hw.CurveShaperSupported && live.CurveShaperSupported) hw.CurveShaperSupported = true;
            if (!hw.CurveShaperHasNonZero && live.CurveShaperHasNonZero) hw.CurveShaperHasNonZero = true;
        }

        private static void PopulateSiliconModel(AppSnapshot snap)
        {
            if (snap == null) return;

            if (snap.State != null && snap.State.IsSampleShowcase)
            {
                snap.SiliconModel = BuildShowcaseSiliconModel(snap);
                return;
            }

            CpuIdentity targetCpu = snap.LiveCpu;
            if ((targetCpu == null || string.IsNullOrEmpty(targetCpu.CpuName)) &&
                snap.State != null && snap.State.HasState && snap.State.Hardware != null)
            {
                targetCpu = new CpuIdentity();
                targetCpu.CpuName = snap.State.Hardware.CpuName;
                targetCpu.Cpuid = snap.State.Hardware.Cpuid;
                targetCpu.PhysicalCores = snap.State.Hardware.PhysicalCores;
                targetCpu.LogicalThreads = snap.State.Hardware.LogicalThreads;
                targetCpu.BclkMhz = snap.State.Hardware.BclkMhz;
            }

            double liveBclk = 100.0;
            if (snap.LiveCpu != null && snap.LiveCpu.BclkMhz >= 95.0 && snap.LiveCpu.BclkMhz <= 120.0)
            {
                liveBclk = snap.LiveCpu.BclkMhz;
            }
            else if (snap.State != null && snap.State.HasState && snap.State.Hardware != null &&
                     snap.State.Hardware.BclkMhz >= 95.0 && snap.State.Hardware.BclkMhz <= 120.0)
            {
                liveBclk = snap.State.Hardware.BclkMhz;
            }

            int coMax = (snap.State != null && snap.State.HasState && snap.State.Hardware != null && snap.State.Hardware.CoMax > 0)
                ? snap.State.Hardware.CoMax
                : 5;
            int initFmax = (snap.State != null && snap.State.HasState && snap.State.Hardware != null)
                ? snap.State.Hardware.InitialFmaxMhz
                : 0;
            bool includeSim = (snap.State != null && snap.State.IsSimulated);

            snap.SiliconModel = SiliconPredictor.BuildModelFromDataRoot(
                snap.DataRoot,
                snap.StateDir,
                snap.ProfilesDir,
                targetCpu,
                liveBclk,
                -50,
                coMax,
                initFmax,
                includeSim);
        }

        private static SiliconVfModel BuildShowcaseSiliconModel(AppSnapshot snap)
        {
            List<SiliconVfObservation> obsList = new List<SiliconVfObservation>();
            CpuIdentity targetCpu = snap.LiveCpu;
            int initFmax = (snap.State != null && snap.State.Hardware != null && snap.State.Hardware.InitialFmaxMhz > 0)
                ? snap.State.Hardware.InitialFmaxMhz
                : 4950;

            if (snap.SavedProfiles != null)
            {
                for (int i = 0; i < snap.SavedProfiles.Count; i++)
                {
                    SavedProfileEntry p = snap.SavedProfiles[i];
                    if (p == null || string.IsNullOrEmpty(p.CoSummary)) continue;
                    int pFmax = (p.FmaxMhz.HasValue && p.FmaxMhz.Value > 0 && Math.Abs(p.BclkMhz - 100.0) < 0.25)
                        ? p.FmaxMhz.Value
                        : initFmax;
                    SiliconVfObservation o = SiliconPredictor.CreateObservationFromSummary(
                        "profile",
                        p.CpuName,
                        p.Cpuid,
                        p.PhysicalCores,
                        p.BclkMhz,
                        p.TuningProfile,
                        p.CoSummary,
                        p.SavedUtc,
                        pFmax,
                        true);
                    if (o != null) obsList.Add(o);
                }
            }

            if (snap.State != null && snap.State.HasState && snap.State.Cores.Count > 0 &&
                string.Equals(snap.State.Status, "COMPLETED", StringComparison.OrdinalIgnoreCase))
            {
                string coSum = !string.IsNullOrEmpty(snap.State.CoSummary)
                    ? snap.State.CoSummary
                    : BuildCoSummaryFromCores(snap.State.Cores);
                SiliconVfObservation stObs = SiliconPredictor.CreateObservationFromSummary(
                    "state",
                    snap.State.Hardware.CpuName,
                    snap.State.Hardware.Cpuid,
                    snap.State.Hardware.PhysicalCores,
                    snap.State.Hardware.BclkMhz,
                    snap.State.ProfileName,
                    coSum,
                    snap.State.CompletedUtc,
                    initFmax,
                    true);
                if (stObs != null) obsList.Add(stObs);
            }

            double liveBclk = (snap.LiveCpu != null && snap.LiveCpu.BclkMhz >= 95.0 && snap.LiveCpu.BclkMhz <= 120.0)
                ? snap.LiveCpu.BclkMhz
                : 100.0;
            return SiliconPredictor.BuildModel(obsList, targetCpu, liveBclk, -50, 5, initFmax, true);
        }

        private static void DetectActiveRun(AppSnapshot snap)
        {
            string hbPath = Path.Combine(snap.StateDir, "active_run.json");
            IDictionary<string, object> hb = ParseJsonObject(ReadTextShared(hbPath));
            if (hb != null)
            {
                int myPid = Process.GetCurrentProcess().Id;
                int pid = GetInt(hb, "pid", 0);
                bool staleFromPrevBoot = false;
                string hbUpd = GetString(hb, "updatedUtc", string.Empty);
                DateTime hbDt;
                if (!string.IsNullOrEmpty(hbUpd) && TryParseUtcTimestamp(hbUpd, out hbDt))
                {
                    DateTime approxBoot = DateTime.UtcNow.AddMilliseconds(-(double)NativeMethods.GetTickCount64());
                    if (hbDt < approxBoot.AddSeconds(-5))
                    {
                        staleFromPrevBoot = true;
                    }
                }
                if (pid > 0 && pid != myPid && !staleFromPrevBoot)
                {
                    try
                    {
                        using (Process p = Process.GetProcessById(pid))
                        {
                            string pname = p.ProcessName ?? string.Empty;
                            if (pname.StartsWith("pwsh", StringComparison.OrdinalIgnoreCase) ||
                                pname.StartsWith("powershell", StringComparison.OrdinalIgnoreCase))
                            {
                                snap.IsRunActive = true;
                                snap.ActiveRunProfile = GetString(hb, "profileName", string.Empty);
                                snap.ActiveRunStage = GetString(hb, "stage", "Running");
                                return;
                            }
                        }
                    }
                    catch
                    {
                    }
                }
            }

            if (snap.State.HasState &&
                string.Equals(snap.State.Status, "RUNNING", StringComparison.OrdinalIgnoreCase) &&
                !File.Exists(Path.Combine(snap.StateDir, "console_closed_by_user.json")))
            {
                string stPath = Path.Combine(snap.StateDir, "state.json");
                try
                {
                    if (File.Exists(stPath))
                    {
                        double ageSec = (DateTime.UtcNow - File.GetLastWriteTimeUtc(stPath)).TotalSeconds;
                        if (ageSec < 180.0)
                        {
                            snap.IsRunActive = true;
                            snap.ActiveRunProfile = snap.State.ProfileName;
                            snap.ActiveRunStage = snap.State.Progress.ActiveStageLabel;
                        }
                    }
                }
                catch
                {
                }
            }
        }

        private static void ComputeNextRecommendedProfile(AppSnapshot snap)
        {
            snap.CanDeepenRecommended = false;
            snap.NextRecommendedProfile = "Standard";

            if (!snap.State.HasState || !snap.CpuMatch.Matches)
            {
                snap.NextRecommendedProfile = "Standard";
                snap.CanDeepenRecommended = false;
                return;
            }

            int rank = GetProfileRank(snap.State.ProfileName);
            bool eligible = string.Equals(snap.State.Status, "COMPLETED", StringComparison.OrdinalIgnoreCase) &&
                            snap.State.HasBaselineAndPbo &&
                            snap.State.Cores.Count > 0;

            if (eligible && rank == 1)
            {
                snap.NextRecommendedProfile = "Standard";
                snap.CanDeepenRecommended = true;
            }
            else if (eligible && rank == 2)
            {
                snap.NextRecommendedProfile = "Overnight";
                snap.CanDeepenRecommended = true;
            }
            else if (eligible && rank == 3)
            {
                snap.NextRecommendedProfile = "FullWeek";
                snap.CanDeepenRecommended = true;
            }
            else if (eligible && rank >= 4)
            {
                snap.NextRecommendedProfile = "FullWeek";
                snap.CanDeepenRecommended = false;
            }
        }

        public static int GetProfileRank(string profileName)
        {
            if (string.Equals(profileName, "Express", StringComparison.OrdinalIgnoreCase)) return 1;
            if (string.Equals(profileName, "Quick", StringComparison.OrdinalIgnoreCase)) return 2;
            if (string.Equals(profileName, "Standard", StringComparison.OrdinalIgnoreCase)) return 2;
            if (string.Equals(profileName, "Overnight", StringComparison.OrdinalIgnoreCase)) return 3;
            if (string.Equals(profileName, "FullWeek", StringComparison.OrdinalIgnoreCase)) return 4;
            return 0;
        }

        public static string ComputeCpuOnboardingKey(CpuIdentity cpu)
        {
            if (cpu == null)
            {
                return string.Empty;
            }
            string cpuid8 = NormalizeCpuid8(cpu.Cpuid);
            string cpuNorm = NormalizeWhitespace(cpu.CpuName).ToUpperInvariant();
            if (string.IsNullOrEmpty(cpuid8) && string.IsNullOrEmpty(cpuNorm))
            {
                return string.Empty;
            }
            return cpuid8 + "|" + cpuNorm;
        }

        public static bool IsCpuMismatchWithSavedState(AppSnapshot snap)
        {
            if (snap == null || snap.State == null || !snap.State.HasState)
            {
                return false;
            }
            return snap.CpuMatch != null && !snap.CpuMatch.Matches;
        }

        public static void DetectCpuUpgradeContext(AppSnapshot snap)
        {
            if (snap == null)
            {
                return;
            }
            snap.IsCpuUpgradePending = false;
            snap.PreviousCpuName = string.Empty;

            bool explicitMismatch = snap.State != null && snap.State.HasState && snap.CpuMatch != null && !snap.CpuMatch.Matches;
            if (snap.State != null && snap.State.IsSampleShowcase && !explicitMismatch)
            {
                return;
            }
            if (snap.IsRunActive && !explicitMismatch)
            {
                return;
            }
            if (snap.State != null && snap.State.HasState && snap.CpuMatch != null && snap.CpuMatch.Matches &&
                (string.Equals(snap.State.Status, "COMPLETED", StringComparison.OrdinalIgnoreCase) ||
                 string.Equals(snap.State.Status, "PAUSED", StringComparison.OrdinalIgnoreCase) ||
                 string.Equals(snap.State.Status, "RUNNING", StringComparison.OrdinalIgnoreCase)))
            {
                return;
            }

            if (explicitMismatch)
            {
                snap.IsCpuUpgradePending = true;
                snap.PreviousCpuName = (snap.State.Hardware != null && !string.IsNullOrEmpty(snap.State.Hardware.CpuName))
                    ? snap.State.Hardware.CpuName
                    : string.Empty;
                return;
            }

            if (snap.LiveCpu == null || string.IsNullOrEmpty(snap.LiveCpu.CpuName))
            {
                return;
            }

            if (snap.BootMeta != null && snap.BootMeta.Exists && !string.IsNullOrEmpty(snap.BootMeta.CpuName))
            {
                HardwareInfo bootHw = new HardwareInfo
                {
                    CpuName = snap.BootMeta.CpuName,
                    Cpuid = snap.BootMeta.Cpuid,
                    PhysicalCores = snap.BootMeta.PhysicalCores
                };
                if (!CompareCpuIdentity(bootHw, snap.LiveCpu).Matches)
                {
                    snap.IsCpuUpgradePending = true;
                    snap.PreviousCpuName = snap.BootMeta.CpuName;
                    return;
                }
            }

            if (snap.SavedProfiles != null && snap.SavedProfiles.Count > 0)
            {
                bool anyLiveProfile = false;
                string otherCpu = string.Empty;
                for (int i = 0; i < snap.SavedProfiles.Count; i++)
                {
                    SavedProfileEntry p = snap.SavedProfiles[i];
                    if (p == null) continue;
                    if (p.MatchesLiveCpu)
                    {
                        anyLiveProfile = true;
                        break;
                    }
                    if (string.IsNullOrEmpty(otherCpu) && !string.IsNullOrEmpty(p.CpuName))
                    {
                        otherCpu = p.CpuName;
                    }
                }
                if (!anyLiveProfile && !string.IsNullOrEmpty(otherCpu))
                {
                    snap.IsCpuUpgradePending = true;
                    snap.PreviousCpuName = otherCpu;
                    return;
                }
            }

            if (snap.RunHistory != null && snap.RunHistory.Count > 0)
            {
                bool anyLiveHist = false;
                string otherHistCpu = string.Empty;
                for (int i = 0; i < snap.RunHistory.Count; i++)
                {
                    RunHistoryEntry h = snap.RunHistory[i];
                    if (h == null || string.IsNullOrEmpty(h.CpuName)) continue;
                    HardwareInfo histHw = new HardwareInfo
                    {
                        CpuName = h.CpuName,
                        Cpuid = h.Cpuid,
                        PhysicalCores = h.PhysicalCores
                    };
                    if (CompareCpuIdentity(histHw, snap.LiveCpu).Matches)
                    {
                        anyLiveHist = true;
                        break;
                    }
                    if (string.IsNullOrEmpty(otherHistCpu))
                    {
                        otherHistCpu = h.CpuName;
                    }
                }
                if (!anyLiveHist && !string.IsNullOrEmpty(otherHistCpu))
                {
                    snap.IsCpuUpgradePending = true;
                    snap.PreviousCpuName = otherHistCpu;
                }
            }
        }

        public static bool IsCrashAlertForDifferentCpu(AppSnapshot snap)
        {
            if (snap == null)
            {
                return false;
            }
            if (IsCpuMismatchWithSavedState(snap))
            {
                return true;
            }
            if (snap.State != null && snap.State.HasState && snap.CpuMatch != null && !snap.CpuMatch.Matches)
            {
                return true;
            }
            if (snap.CrashAlert != null && snap.CrashAlert.Exists &&
                !string.IsNullOrEmpty(snap.CrashAlert.CpuName) &&
                snap.LiveCpu != null && !string.IsNullOrEmpty(snap.LiveCpu.CpuName))
            {
                HardwareInfo alertHw = new HardwareInfo { CpuName = snap.CrashAlert.CpuName };
                if (!CompareCpuIdentity(alertHw, snap.LiveCpu).Matches)
                {
                    return true;
                }
            }
            bool bootCpuChanged = (snap.BootGuard != null && string.Equals(snap.BootGuard.Status, "CPU_CHANGED", StringComparison.OrdinalIgnoreCase)) ||
                                  (snap.BootMeta != null && string.Equals(snap.BootMeta.Status, "DISABLED_CPU_CHANGED", StringComparison.OrdinalIgnoreCase));
            if (bootCpuChanged && (snap.State == null || !snap.State.HasState || (snap.CpuMatch != null && !snap.CpuMatch.Matches)))
            {
                return true;
            }
            return false;
        }

        public static bool ShouldAutoShowCrashDialog(AppSnapshot snap)
        {
            if (snap == null) return false;
            if (IsCrashAlertForDifferentCpu(snap)) return false;
            if (snap.CrashAlert != null && snap.CrashAlert.Exists)
            {
                return snap.CrashAlert.Active && !snap.CrashAlert.Acknowledged;
            }
            if (snap.BootGuard != null && snap.BootGuard.Exists)
            {
                return string.Equals(snap.BootGuard.Status, "TRIPPED", StringComparison.OrdinalIgnoreCase) ||
                       string.Equals(snap.BootGuard.Status, "POST_CRASH_HOLD", StringComparison.OrdinalIgnoreCase);
            }
            return false;
        }

        public static bool IsCrashHoldActive(AppSnapshot snap)
        {
            if (snap == null) return false;
            if (IsCrashAlertForDifferentCpu(snap)) return false;
            if (snap.CrashAlert != null && snap.CrashAlert.Active && !snap.CrashAlert.Acknowledged)
            {
                return true;
            }
            if (snap.BootGuard != null && snap.BootGuard.Exists)
            {
                return string.Equals(snap.BootGuard.Status, "TRIPPED", StringComparison.OrdinalIgnoreCase) ||
                       string.Equals(snap.BootGuard.Status, "POST_CRASH_HOLD", StringComparison.OrdinalIgnoreCase);
            }
            return false;
        }

        public static bool IsRapidCooldownStage(string stageText)
        {
            if (string.IsNullOrEmpty(stageText))
            {
                return false;
            }
            if (stageText.IndexOf("Rapid-crash cooldown", StringComparison.OrdinalIgnoreCase) >= 0)
            {
                return true;
            }
            return stageText.IndexOf("cooldown", StringComparison.OrdinalIgnoreCase) >= 0 &&
                   stageText.IndexOf("CO=0", StringComparison.OrdinalIgnoreCase) >= 0;
        }

        public static string ResolveDisplayStageLabel(AppSnapshot snap)
        {
            if (snap == null)
            {
                return string.Empty;
            }
            if (snap.IsRunActive && !string.IsNullOrEmpty(snap.ActiveRunStage))
            {
                return snap.ActiveRunStage;
            }
            if (snap.State != null && snap.State.Progress != null && !string.IsNullOrEmpty(snap.State.Progress.ActiveStageLabel))
            {
                return snap.State.Progress.ActiveStageLabel;
            }
            if (snap.State != null && !string.IsNullOrEmpty(snap.State.CurrentPhase))
            {
                return snap.State.CurrentPhase;
            }
            return "Idle";
        }

        public static void ComputeHealthState(AppSnapshot snap)
        {
            if (snap == null) return;
            bool guardTripped = string.Equals(snap.BootGuard.Status, "TRIPPED", StringComparison.OrdinalIgnoreCase) ||
                                string.Equals(snap.BootGuard.Status, "POST_CRASH_HOLD", StringComparison.OrdinalIgnoreCase);
            bool guardCpuChanged = string.Equals(snap.BootGuard.Status, "CPU_CHANGED", StringComparison.OrdinalIgnoreCase) ||
                                   string.Equals(snap.BootMeta.Status, "DISABLED_CPU_CHANGED", StringComparison.OrdinalIgnoreCase);
            bool stateCpuMismatch = snap.State != null && snap.State.HasState && snap.CpuMatch != null && !snap.CpuMatch.Matches;
            bool guardCpuChangedActive = !snap.IsRunActive && guardCpuChanged && (snap.State == null || !snap.State.HasState || stateCpuMismatch);
            bool cpuUpgradeActive = !snap.IsRunActive && (guardCpuChangedActive || stateCpuMismatch || snap.IsCpuUpgradePending);

            if (snap.IsRunActive && !stateCpuMismatch)
            {
                snap.HealthState = TrayHealthState.Running;
                if (IsRapidCooldownStage(ResolveDisplayStageLabel(snap)))
                {
                    snap.HealthBadgeText = "COOLDOWN (CO=0)";
                }
                else
                {
                    snap.HealthBadgeText = string.Format(CultureInfo.InvariantCulture, "TUNING ({0:F0}%)", snap.State.Progress.PercentComplete);
                }
            }
            else if (cpuUpgradeActive)
            {
                snap.HealthState = TrayHealthState.CpuChanged;
                snap.HealthBadgeText = "NEW CPU DETECTED";
            }
            else if (((snap.CrashAlert.Active && !snap.CrashAlert.Acknowledged) || guardTripped) && !IsCrashAlertForDifferentCpu(snap))
            {
                snap.HealthState = TrayHealthState.WarningCrashHold;
                snap.HealthBadgeText = "POST-CRASH HOLD (CO=0)";
            }
            else if (snap.IsRunActive)
            {
                snap.HealthState = TrayHealthState.Running;
                if (IsRapidCooldownStage(ResolveDisplayStageLabel(snap)))
                {
                    snap.HealthBadgeText = "COOLDOWN (CO=0)";
                }
                else
                {
                    snap.HealthBadgeText = string.Format(CultureInfo.InvariantCulture, "TUNING ({0:F0}%)", snap.State.Progress.PercentComplete);
                }
            }
            else if (snap.State.HasState && snap.State.Status.StartsWith("ABORTED", StringComparison.OrdinalIgnoreCase))
            {
                snap.HealthState = TrayHealthState.Aborted;
                if (string.Equals(snap.State.Status, "ABORTED_THERMAL_LIMIT", StringComparison.OrdinalIgnoreCase))
                {
                    snap.HealthBadgeText = "ABORTED (THERMAL)";
                }
                else if (string.Equals(snap.State.Status, "ABORTED_ERROR", StringComparison.OrdinalIgnoreCase))
                {
                    snap.HealthBadgeText = "ABORTED (ERROR)";
                }
                else
                {
                    snap.HealthBadgeText = "RUN ABORTED (CO=0)";
                }
            }
            else if (snap.BootMeta.Installed && !snap.TaskManagerStartupApproved)
            {
                snap.HealthState = TrayHealthState.PausedAtStock;
                snap.HealthBadgeText = "PAUSED IN TASK MANAGER";
            }
            else if (snap.BootMeta.Installed && string.Equals(snap.BootMeta.LastGuardStatus, "BCLK_DRIFT_HOLD", StringComparison.OrdinalIgnoreCase))
            {
                snap.HealthState = TrayHealthState.PausedAtStock;
                snap.HealthBadgeText = "HELD AT CO=0 (BCLK DRIFT)";
            }
            else if (snap.State.HasState &&
                     string.Equals(snap.State.Status, "PAUSED", StringComparison.OrdinalIgnoreCase) &&
                     string.Equals(snap.State.PauseReason, "USER_LOGGED_IN", StringComparison.OrdinalIgnoreCase))
            {
                snap.HealthState = TrayHealthState.PausedAtStock;
                snap.HealthBadgeText = "PAUSED ON LOGON";
            }
            else if (snap.State.HasState && string.Equals(snap.State.Status, "COMPLETED", StringComparison.OrdinalIgnoreCase))
            {
                if (snap.StartupAutoApplyEffective)
                {
                    snap.HealthState = TrayHealthState.ActiveStable;
                    snap.HealthBadgeText = "ACTIVE & GUARDED";
                }
                else
                {
                    snap.HealthState = TrayHealthState.ActiveStable;
                    snap.HealthBadgeText = "TUNE READY";
                }
            }
            else
            {
                snap.HealthState = TrayHealthState.Idle;
                snap.HealthBadgeText = "READY";
            }
        }

        public static UndervoltyState LoadStateFile(string statePath)
        {
            UndervoltyState st = new UndervoltyState();
            IDictionary<string, object> root = ParseJsonObject(ReadTextShared(statePath));
            if (root == null)
            {
                return st;
            }

            st.HasState = true;
            st.Status = GetString(root, "status", "IDLE");
            st.ProfileName = GetString(root, "profileName", string.Empty);
            st.UpgradedFromProfile = GetString(root, "upgradedFromProfile", string.Empty);
            st.CurrentPhase = GetString(root, "currentPhase", "Phase0_Baseline");
            st.StartedUtc = GetString(root, "startedUtc", string.Empty);
            st.UpdatedUtc = GetString(root, "updatedUtc", string.Empty);
            st.CompletedUtc = GetString(root, "completedUtc", string.Empty);
            st.AttemptStartedUtc = GetString(root, "attemptStartedUtc", string.Empty);
            st.ElapsedSeconds = Math.Max(0.0, GetDouble(root, "elapsedSeconds", 0.0));
            if (st.ElapsedSeconds <= 0.0 && !string.IsNullOrEmpty(st.StartedUtc))
            {
                string endIso = !string.IsNullOrEmpty(st.CompletedUtc) ? st.CompletedUtc : st.UpdatedUtc;
                DateTime sDt, eDt;
                if (!string.IsNullOrEmpty(endIso) &&
                    DateTime.TryParse(st.StartedUtc, CultureInfo.InvariantCulture, DateTimeStyles.RoundtripKind, out sDt) &&
                    DateTime.TryParse(endIso, CultureInfo.InvariantCulture, DateTimeStyles.RoundtripKind, out eDt))
                {
                    double diff = (eDt.ToUniversalTime() - sDt.ToUniversalTime()).TotalSeconds;
                    if (diff > 0.0) st.ElapsedSeconds = Math.Round(diff, 1);
                }
            }
            st.AbortReason = GetString(root, "abortReason", string.Empty);
            st.AbortCategory = GetString(root, "abortCategory", string.Empty);
            st.PauseReason = GetString(root, "pauseReason", string.Empty);
            st.SafetyBufferCo = GetInt(root, "safetyBufferCo", 2);
            st.UserSafetyAddCo = ClampSafetyMargin(GetInt(root, "userSafetyAddCo", 0));
            st.ActiveProfileId = GetString(root, "activeProfileId", string.Empty);
            st.ActiveProfileName = GetString(root, "activeProfileName", string.Empty);
            st.IncludeCinebench = GetBool(root, "includeCinebench", false);
            st.IsSimulated = GetBool(root, "simulated", false);

            double topBclk = GetDouble(root, "bclkMhz", 0.0);
            IDictionary<string, object> hw = GetDict(root, "hardware");
            if (hw != null)
            {
                st.Hardware.CpuName = GetString(hw, "cpuName", "AMD Ryzen AM5");
                st.Hardware.CodeName = GetString(hw, "codeName", "AM5");
                st.Hardware.Cpuid = GetString(hw, "cpuid", string.Empty);
                st.Hardware.ArchGeneration = GetString(hw, "archGeneration", string.Empty);
                st.Hardware.IsX3d = GetBool(hw, "isX3d", st.Hardware.CpuName.IndexOf("X3D", StringComparison.OrdinalIgnoreCase) >= 0);
                st.Hardware.Ccds = GetInt(hw, "ccds", 0);
                st.Hardware.PhysicalCores = GetInt(hw, "physicalCores", 0);
                st.Hardware.LogicalThreads = GetInt(hw, "logicalThreads", st.Hardware.PhysicalCores * 2);
                st.Hardware.MbVendor = GetString(hw, "mbVendor", string.Empty);
                st.Hardware.MbName = GetString(hw, "mbName", "AM5 Motherboard");
                st.Hardware.BiosVersion = GetString(hw, "biosVersion", string.Empty);
                st.Hardware.AgesaVersion = GetString(hw, "agesaVersion", string.Empty);
                double eff = GetDouble(hw, "effectiveMaxTempC", 0.0);
                if (eff <= 0.0) eff = GetDouble(hw, "recommendedMaxTempC", 92.0);
                st.Hardware.EffectiveMaxTempC = eff > 0.0 ? eff : 92.0;
                st.Hardware.CoMax = GetInt(hw, "coMax", 5);
                double hwBclk = GetDouble(hw, "bclkMhz", topBclk);
                st.Hardware.BclkMhz = (hwBclk >= 95.0 && hwBclk <= 120.0) ? Math.Round(hwBclk, 3) : 100.0;
                st.Hardware.InitialFmaxMhz = GetInt(hw, "initialFmaxMhz", 0);
                st.Hardware.TruePeakFmaxMhz = GetInt(hw, "truePeakFmaxMhz", 0);
                ApplyExtendedTelemetryDicts(hw, root, st.Hardware, null);
            }
            else if (topBclk >= 95.0 && topBclk <= 120.0)
            {
                st.Hardware.BclkMhz = Math.Round(topBclk, 3);
                ApplyExtendedTelemetryDicts(null, root, st.Hardware, null);
            }
            else
            {
                ApplyExtendedTelemetryDicts(null, root, st.Hardware, null);
            }

            IDictionary<string, object> pbo = GetDict(root, "pboEnvelope");
            IDictionary<string, object> baseline = GetDict(root, "baseline");
            st.HasBaselineAndPbo = (pbo != null && baseline != null);
            if (pbo != null)
            {
                st.PboEnvelope.Mode = GetString(pbo, "selectedName", GetString(pbo, "mode", GetString(pbo, "name", "BIOS_Current")));
                st.PboEnvelope.Ppt = GetNullableInt(pbo, "ppt");
                st.PboEnvelope.Tdc = GetNullableInt(pbo, "tdc");
                st.PboEnvelope.Edc = GetNullableInt(pbo, "edc");
                st.PboEnvelope.FmaxMhz = GetNullableInt(pbo, "fmaxMhz");
                st.PboEnvelope.FmaxSteppedDown = GetBool(pbo, "fmaxSteppedDown", false);
            }

            IDictionary<string, object> csDict = GetDict(root, "curveShaper");
            if (csDict != null)
            {
                st.CurveShaperTuned = GetBool(csDict, "tuned", false);
                st.CurveShaperSpec = GetString(csDict, "spec", string.Empty).Trim();
            }

            IDictionary<string, object> soak = GetDict(root, "soak");
            if (soak != null)
            {
                double sec = GetDouble(soak, "cleanSecondsElapsed", 0.0);
                st.SoakHours = Math.Round(sec / 3600.0, 2);
            }

            IDictionary<string, object> sl = GetDict(root, "siliconLottery");
            if (sl != null)
            {
                st.SiliconLottery.Tier = GetString(sl, "tier", string.Empty);
                st.SiliconLottery.TopPercent = GetNullableDouble(sl, "topPercent");
                st.SiliconLottery.Percentile = GetNullableDouble(sl, "percentile");
                st.SiliconLottery.YourAvgCo = GetNullableDouble(sl, "yourAvgCo");
                st.SiliconLottery.IsEclkOverclock = GetBool(sl, "isEclkOverclock", false);
                st.SiliconLottery.BclkMhz = GetNullableDouble(sl, "bclkMhz");
                st.SiliconLottery.Equiv100AvgCo = GetNullableDouble(sl, "equiv100AvgCo");
                st.SiliconLottery.CohortLabel = GetString(sl, "cohortLabel", string.Empty);
                st.SiliconLottery.CohortType = GetString(sl, "cohortType", string.Empty);
                int? sampleSz = GetNullableInt(sl, "sampleSize");
                if (!sampleSz.HasValue) sampleSz = GetNullableInt(sl, "liveSampleCount");
                st.SiliconLottery.SampleSize = sampleSz;
                st.SiliconLottery.Source = GetString(sl, "source", string.Empty);
                st.SiliconLottery.ComputedUtc = GetString(sl, "computedUtc", string.Empty);
                st.SiliconLottery.TelemetrySyncedUtc = GetString(sl, "telemetrySyncedUtc", string.Empty);
                st.SiliconLottery.Summary = GetString(sl, "summary", string.Empty);
            }
            if (!st.SiliconLottery.IsEclkOverclock &&
                st.Hardware.BclkMhz > 100.5 &&
                st.SiliconLottery.YourAvgCo.HasValue &&
                st.SiliconLottery.YourAvgCo.Value > 0.0)
            {
                st.SiliconLottery.IsEclkOverclock = true;
            }
            if (st.SiliconLottery.IsEclkOverclock &&
                (!st.SiliconLottery.BclkMhz.HasValue || st.SiliconLottery.BclkMhz.Value < 90.0))
            {
                st.SiliconLottery.BclkMhz = st.Hardware.BclkMhz;
            }

            IDictionary<string, object> fb = GetDict(root, "finalBench");
            if (fb != null)
            {
                IDictionary<string, object> acb = GetDict(fb, "allCoreBench");
                if (acb != null)
                {
                    double? ops = GetNullableDouble(acb, "totalScoreOpsPerSec");
                    if (ops.HasValue && ops.Value > 0.0) st.AllCoreOpsPerSec = ops.Value;
                    double? acTemp = GetNullableDouble(acb, "peakTempC");
                    if (acTemp.HasValue && acTemp.Value > 0.0) st.PeakTempC = acTemp.Value;
                }
                IDictionary<string, object> ycm = GetDict(fb, "ycruncherMulti");
                if (ycm != null)
                {
                    double? sec = GetNullableDouble(ycm, "computeTimeSec");
                    if (sec.HasValue && sec.Value > 0.0) st.YcMultiSec = sec.Value;
                    double? ycTemp = GetNullableDouble(ycm, "peakTempC");
                    if (ycTemp.HasValue && ycTemp.Value > 0.0) st.PeakTempC = ycTemp.Value;
                }
            }

            IDictionary<string, object> prog = GetDict(root, "progress");
            if (prog != null)
            {
                st.Progress.PhaseIndex = GetInt(prog, "phaseIndex", 0);
                st.Progress.TotalPhases = Math.Max(1, GetInt(prog, "totalPhases", 8));
                st.Progress.PercentComplete = GetDouble(prog, "percentComplete", 0.0);
                st.Progress.EstimatedRemainingMin = GetNullableDouble(prog, "estimatedRemainingMin");
                st.Progress.ActiveStageLabel = GetString(prog, "activeStageLabel", st.CurrentPhase);
                st.Progress.EtaText = FormatEta(st.Status, st.Progress.EstimatedRemainingMin);
            }
            if (string.Equals(st.Status, "COMPLETED", StringComparison.OrdinalIgnoreCase))
            {
                st.Progress.PercentComplete = 100.0;
                st.Progress.EtaText = "Completed";
            }

            IDictionary<string, object> coresDict = GetDict(root, "cores");
            if (coresDict != null)
            {
                int count = st.Hardware.PhysicalCores;
                if (count <= 0)
                {
                    count = coresDict.Count;
                    st.Hardware.PhysicalCores = count;
                }

                HashSet<int> distinctCcds = new HashSet<int>();
                for (int i = 0; i < count; i++)
                {
                    IDictionary<string, object> cd = GetDict(coresDict, i.ToString(CultureInfo.InvariantCulture));
                    if (cd != null)
                    {
                        distinctCcds.Add(GetInt(cd, "ccd", 0));
                    }
                }
                if (st.Hardware.Ccds <= 0)
                {
                    st.Hardware.Ccds = Math.Max(1, distinctCcds.Count);
                }

                bool isAbortedState = st.Status.StartsWith("ABORTED", StringComparison.OrdinalIgnoreCase);
                bool anyVerifiedCo = false;
                for (int i = 0; i < count; i++)
                {
                    IDictionary<string, object> cd = GetDict(coresDict, i.ToString(CultureInfo.InvariantCulture));
                    CoreRecord cr = new CoreRecord();
                    cr.LogicalCore = i;
                    if (cd != null)
                    {
                        cr.Ccd = GetInt(cd, "ccd", 0);
                        cr.PhysicalSlot = GetInt(cd, "physicalSlot", i);
                        cr.CppcPerfRank = GetInt(cd, "cppcPerfRank", 0);
                        cr.RoughLimit = GetNullableInt(cd, "roughLimit");
                        cr.PerfKnee = GetNullableInt(cd, "perfKnee");
                        cr.DeepIsolatedLimit = GetNullableInt(cd, "deepIsolatedLimit");
                        cr.CombinedLimit = GetNullableInt(cd, "combinedLimit");
                        cr.HardCrashes = GetInt(cd, "hardCrashes", 0);
                        cr.SoftErrors = GetInt(cd, "softErrors", 0);
                        cr.LastFailedStageIdx = GetNullableInt(cd, "lastFailedStageIdx");

                        int? discVal = GetNullableInt(cd, "discoveredFinalCo");
                        int? finRec = GetNullableInt(cd, "finalRecommendedCo");
                        int userAdj = ClampCoreAdjust(GetInt(cd, "userAdjustCo", 0));

                        if (isAbortedState)
                        {
                            cr.HasVerifiedCo = false;
                            cr.DiscoveredFinalCo = 0;
                            cr.UserAdjustCo = 0;
                            cr.FinalRecommendedCo = 0;
                        }
                        else
                        {
                            int discovered;
                            bool hasVer = true;
                            if (discVal.HasValue)
                            {
                                discovered = discVal.Value;
                            }
                            else if (finRec.HasValue)
                            {
                                discovered = finRec.Value;
                            }
                            else if (cr.CombinedLimit.HasValue)
                            {
                                discovered = Math.Min(st.Hardware.CoMax, cr.CombinedLimit.Value + st.SafetyBufferCo);
                            }
                            else if (cr.DeepIsolatedLimit.HasValue)
                            {
                                discovered = Math.Min(st.Hardware.CoMax, cr.DeepIsolatedLimit.Value + st.SafetyBufferCo);
                            }
                            else
                            {
                                discovered = 0;
                                hasVer = false;
                            }

                            cr.HasVerifiedCo = hasVer;
                            if (hasVer) anyVerifiedCo = true;
                            cr.DiscoveredFinalCo = discovered;
                            cr.UserAdjustCo = hasVer ? userAdj : 0;
                            cr.FinalRecommendedCo = hasVer ? ResolveEffectiveCo(discovered, st.UserSafetyAddCo, userAdj) : 0;
                        }
                    }

                    if (st.Hardware.Ccds > 1 && st.Hardware.IsX3d && cr.Ccd == 0)
                    {
                        cr.CcdLabel = "CCD0 V-Cache";
                    }
                    else if (st.Hardware.Ccds > 1 && st.Hardware.IsX3d)
                    {
                        cr.CcdLabel = string.Format(CultureInfo.InvariantCulture, "CCD{0} Freq", cr.Ccd);
                    }
                    else if (st.Hardware.IsX3d && cr.Ccd == 0)
                    {
                        cr.CcdLabel = "CCD0 V-Cache";
                    }
                    else
                    {
                        cr.CcdLabel = string.Format(CultureInfo.InvariantCulture, "CCD{0}", cr.Ccd);
                    }
                    st.Cores.Add(cr);
                }

                st.CoSummary = (!isAbortedState && anyVerifiedCo) ? BuildCoSummaryFromCores(st.Cores) : string.Empty;
                st.SiliconVector = BuildSiliconVectorFromCores(st.Cores);

                if (!st.SiliconLottery.IsEclkOverclock &&
                    !isAbortedState &&
                    anyVerifiedCo &&
                    st.Hardware.BclkMhz > 100.5 &&
                    st.Cores.Count > 0)
                {
                    double coSum = 0.0;
                    for (int ci = 0; ci < st.Cores.Count; ci++)
                    {
                        coSum += st.Cores[ci].FinalRecommendedCo;
                    }
                    double coAvg = coSum / st.Cores.Count;
                    if (!st.SiliconLottery.YourAvgCo.HasValue)
                    {
                        st.SiliconLottery.YourAvgCo = Math.Round(coAvg, 2);
                    }
                    if (coAvg > 0.0)
                    {
                        st.SiliconLottery.IsEclkOverclock = true;
                        if (!st.SiliconLottery.BclkMhz.HasValue || st.SiliconLottery.BclkMhz.Value < 90.0)
                        {
                            st.SiliconLottery.BclkMhz = st.Hardware.BclkMhz;
                        }
                    }
                }
            }

            int perCoreHardSum = 0;
            for (int ci = 0; ci < st.Cores.Count; ci++)
            {
                perCoreHardSum += Math.Max(0, st.Cores[ci].HardCrashes);
            }
            int histHardTotal = 0;
            int allCoreHardTotal = 0;
            object chObj;
            if (TryGetValueIgnoreCase(root, "crashHistory", out chObj) && chObj != null)
            {
                IEnumerable chEnum = chObj as IEnumerable;
                if (chEnum != null && !(chObj is string))
                {
                    foreach (object item in chEnum)
                    {
                        IDictionary<string, object> ce = item as IDictionary<string, object>;
                        if (ce == null) continue;
                        string cType = GetString(ce, "type", string.Empty);
                        if (string.Equals(cType, "HARD_CRASH", StringComparison.OrdinalIgnoreCase))
                        {
                            histHardTotal++;
                            if (!GetNullableInt(ce, "core").HasValue)
                            {
                                allCoreHardTotal++;
                            }
                        }
                    }
                }
            }
            st.AllCoreHardCrashes = allCoreHardTotal;
            st.TotalHardCrashes = Math.Max(histHardTotal, perCoreHardSum + allCoreHardTotal);

            return st;
        }

        public static PostCrashAlert LoadPostCrashAlert(string path)
        {
            PostCrashAlert alert = new PostCrashAlert();
            IDictionary<string, object> d = ParseJsonObject(ReadTextShared(path));
            if (d == null) return alert;

            alert.Exists = true;
            alert.Active = GetBool(d, "active", false);
            alert.Acknowledged = GetBool(d, "acknowledged", false);
            alert.DetectedUtc = GetString(d, "detectedUtc", string.Empty);
            alert.BootTimeUtc = GetString(d, "bootTimeUtc", string.Empty);
            alert.CpuName = GetString(d, "cpuName", string.Empty);
            alert.PreviousCoMap = GetString(d, "previousCoMap", string.Empty);
            alert.PreviousSafetyAddCo = ClampSafetyMargin(GetInt(d, "previousSafetyAddCo", 0));
            alert.RecommendedSafetyAddCo = ClampSafetyMargin(GetInt(d, "recommendedSafetyAddCo", Math.Min(15, alert.PreviousSafetyAddCo + 2)));
            alert.AttributedCore = GetInt(d, "attributedCore", -1);
            alert.HasWhea = GetBool(d, "hasWhea", false);
            alert.BugCheckCount = GetInt(d, "bugCheckCount", 0);
            alert.UnexpectedShutdownCount = GetInt(d, "unexpectedShutdownCount", 0);
            alert.Reason = GetString(d, "reason", "An unexpected OS reboot or crash occurred while Curve Optimizer offsets were active.");
            alert.ResolvedUtc = GetString(d, "resolvedUtc", string.Empty);
            return alert;
        }

        public static BootAutoApplyMeta LoadBootMeta(string path)
        {
            BootAutoApplyMeta meta = new BootAutoApplyMeta();
            IDictionary<string, object> d = ParseJsonObject(ReadTextShared(path));
            if (d == null) return meta;

            meta.Exists = true;
            meta.Installed = GetBool(d, "installed", false);
            meta.Status = GetString(d, "status", meta.Installed ? "ACTIVE" : "NOT_INSTALLED");
            meta.ProfileName = GetString(d, "profileName", string.Empty);
            meta.CpuName = GetString(d, "cpuName", string.Empty);
            meta.Cpuid = GetString(d, "cpuid", string.Empty);
            meta.PhysicalCores = GetInt(d, "physicalCores", 0);
            meta.CoMap = GetString(d, "coMap", string.Empty);
            meta.OwnerUserSid = GetString(d, "ownerUserSid", string.Empty);
            meta.TrayStartupRegistered = GetBool(d, "trayStartupRegistered", false);
            meta.UserSafetyAddCo = ClampSafetyMargin(GetInt(d, "userSafetyAddCo", 0));
            meta.LastAppliedUtc = GetString(d, "lastAppliedUtc", string.Empty);
            meta.LastVerifiedStableUtc = GetString(d, "lastVerifiedStableUtc", string.Empty);
            meta.LastGuardStatus = GetString(d, "lastGuardStatus", string.Empty);
            meta.LastHandledCrashBootUtc = GetString(d, "lastHandledCrashBootUtc", string.Empty);
            return meta;
        }

        public static BootApplyGuard LoadBootGuard(string path)
        {
            BootApplyGuard g = new BootApplyGuard();
            IDictionary<string, object> d = ParseJsonObject(ReadTextShared(path));
            if (d == null) return g;

            g.Exists = true;
            g.Status = GetString(d, "status", "CLEAR");
            g.AppliedUtc = GetString(d, "appliedUtc", string.Empty);
            g.TrippedUtc = GetString(d, "trippedUtc", string.Empty);
            g.DetectedUtc = GetString(d, "detectedUtc", string.Empty);
            g.Reason = GetString(d, "reason", string.Empty);
            return g;
        }

        public static List<RunHistoryEntry> LoadRunHistory(string path)
        {
            List<RunHistoryEntry> list = new List<RunHistoryEntry>();
            object[] arr = ParseJsonArray(ReadTextShared(path));
            foreach (object item in arr)
            {
                IDictionary<string, object> d = item as IDictionary<string, object>;
                if (d == null) continue;
                RunHistoryEntry entry = new RunHistoryEntry();
                entry.Id = GetString(d, "id", string.Empty);
                entry.CompletedUtc = GetString(d, "completedUtc", string.Empty);
                entry.ProfileName = GetString(d, "profileName", string.Empty);
                entry.UpgradedFromProfile = GetString(d, "upgradedFromProfile", string.Empty);
                entry.CpuName = GetString(d, "cpuName", "AMD Ryzen AM5");
                entry.Cpuid = GetString(d, "cpuid", string.Empty);
                entry.PhysicalCores = GetInt(d, "physicalCores", 0);
                entry.AvgFinalCo = GetDouble(d, "avgFinalCo", 0.0);
                entry.CoMap = GetString(d, "coMap", string.Empty);
                entry.SoakHours = GetDouble(d, "soakHours", 0.0);
                entry.SiliconTier = GetString(d, "siliconTier", string.Empty);
                entry.SiliconTopPercent = GetNullableDouble(d, "siliconTopPercent");
                entry.BclkMhz = GetNullableDouble(d, "bclkMhz");
                entry.TruePeakFmaxMhz = GetNullableInt(d, "truePeakFmaxMhz");
                entry.PeakTempC = GetNullableDouble(d, "peakTempC");
                entry.PboPpt = GetNullableInt(d, "pboPpt");
                list.Add(entry);
            }
            return list;
        }

        public static List<LogEventEntry> LoadRecentEvents(string eventsJsonlPath, int maxLines)
        {
            List<LogEventEntry> list = new List<LogEventEntry>();
            string raw = ReadTextShared(eventsJsonlPath);
            if (string.IsNullOrEmpty(raw))
            {
                return list;
            }
            string[] lines = raw.Split(new char[] { '\r', '\n' }, StringSplitOptions.RemoveEmptyEntries);
            int start = Math.Max(0, lines.Length - maxLines);
            for (int i = lines.Length - 1; i >= start; i--)
            {
                IDictionary<string, object> d = ParseJsonObject(lines[i]);
                if (d == null) continue;
                LogEventEntry e = new LogEventEntry();
                e.TimestampUtc = GetString(d, "timestampUtc", string.Empty);
                e.Level = GetString(d, "level", "INFO");
                e.Phase = GetString(d, "phase", string.Empty);
                e.EventType = GetString(d, "eventType", string.Empty);
                e.Message = GetString(d, "message", string.Empty);
                list.Add(e);
            }
            return list;
        }

        public static bool TryParseUtcTimestamp(string raw, out DateTime utcResult)
        {
            utcResult = DateTime.MinValue;
            if (string.IsNullOrEmpty(raw)) return false;
            string s = raw.Trim();
            DateTime parsed;
            if (DateTime.TryParse(s, CultureInfo.InvariantCulture, DateTimeStyles.RoundtripKind, out parsed))
            {
                utcResult = parsed.Kind == DateTimeKind.Unspecified
                    ? DateTime.SpecifyKind(parsed, DateTimeKind.Utc)
                    : parsed.ToUniversalTime();
                return true;
            }
            if (DateTime.TryParse(s, CultureInfo.CurrentCulture, DateTimeStyles.AssumeUniversal | DateTimeStyles.AdjustToUniversal, out parsed))
            {
                utcResult = parsed.ToUniversalTime();
                return true;
            }
            return false;
        }

        public static bool ShouldOpenFinishedRunOnTrayBoot(string stateDir, UndervoltyState state)
        {
            if (state == null || !state.HasState) return false;
            bool finished = string.Equals(state.Status, "COMPLETED", StringComparison.OrdinalIgnoreCase) ||
                            state.Status.StartsWith("ABORTED", StringComparison.OrdinalIgnoreCase);
            if (!finished) return false;

            string marker = !string.IsNullOrEmpty(state.UpdatedUtc) ? state.UpdatedUtc : state.CompletedUtc;
            if (string.IsNullOrEmpty(marker)) return false;

            DateTime markerUtc;
            bool hasMarkerDt = TryParseUtcTimestamp(marker, out markerUtc);
            if (hasMarkerDt && (DateTime.UtcNow - markerUtc).TotalHours > 24.0)
            {
                return false;
            }

            string canonicalMarker = hasMarkerDt ? markerUtc.ToString("O", CultureInfo.InvariantCulture) : marker;
            string shownFile = Path.Combine(stateDir, "last_logon_shown.txt");
            string lastShown = (ReadTextShared(shownFile) ?? string.Empty).Trim();
            if (string.Equals(lastShown, marker, StringComparison.Ordinal) ||
                string.Equals(lastShown, canonicalMarker, StringComparison.Ordinal))
            {
                return false;
            }
            DateTime lastShownUtc;
            if (hasMarkerDt && TryParseUtcTimestamp(lastShown, out lastShownUtc) &&
                Math.Abs((markerUtc - lastShownUtc).TotalSeconds) <= 2.0)
            {
                return false;
            }

            try
            {
                WriteTextAtomic(shownFile, canonicalMarker);
            }
            catch
            {
            }
            return true;
        }

        public static bool IsUserTrayStartupRegistered()
        {
            try
            {
                bool approvedEnabled = true;
                using (RegistryKey appKey = Registry.CurrentUser.OpenSubKey(StartupApprovedRegKeyPath, false))
                {
                    if (appKey != null)
                    {
                        byte[] raw = appKey.GetValue(RunValueName) as byte[];
                        approvedEnabled = IsStartupApprovedEnabled(raw);
                    }
                }
                if (!approvedEnabled)
                {
                    return false;
                }

                using (RegistryKey runKey = Registry.CurrentUser.OpenSubKey(RunRegKeyPath, false))
                {
                    if (runKey != null)
                    {
                        string val = runKey.GetValue(RunValueName) as string;
                        if (!string.IsNullOrEmpty(val))
                        {
                            string trimmed = val.Trim();
                            string exeCandidate = string.Empty;
                            if (trimmed.StartsWith("\"", StringComparison.Ordinal))
                            {
                                int endQuote = trimmed.IndexOf('"', 1);
                                if (endQuote > 1)
                                {
                                    exeCandidate = trimmed.Substring(1, endQuote - 1);
                                }
                            }
                            else
                            {
                                int spaceIdx = trimmed.IndexOfAny(new char[] { ' ', '\t' });
                                exeCandidate = spaceIdx > 0 ? trimmed.Substring(0, spaceIdx) : trimmed;
                            }
                            if (!string.IsNullOrEmpty(exeCandidate) && File.Exists(exeCandidate))
                            {
                                return true;
                            }
                        }
                    }
                }
            }
            catch
            {
            }
            return false;
        }

        private static bool IsTrayInstanceRunning()
        {
            try
            {
                Mutex existing;
                if (Mutex.TryOpenExisting(@"Local\UndervoltyTrayAppMutex", out existing))
                {
                    using (existing)
                    {
                        return true;
                    }
                }
            }
            catch
            {
            }

            try
            {
                Process current = Process.GetCurrentProcess();
                int myPid = current.Id;
                int mySession = current.SessionId;
                Process[] procs = Process.GetProcessesByName("Undervolty");
                for (int i = 0; i < procs.Length; i++)
                {
                    using (Process p = procs[i])
                    {
                        try
                        {
                            if (p.Id != myPid && p.SessionId == mySession)
                            {
                                return true;
                            }
                        }
                        catch
                        {
                        }
                    }
                }
            }
            catch
            {
            }

            return false;
        }

        private static bool LogonMarkerMatchesTimestamp(
            string savedText,
            string canonicalIso,
            string rawIso,
            bool hasCanonicalDt,
            DateTime canonicalDt)
        {
            if (string.IsNullOrEmpty(savedText)) return false;
            string trimmed = savedText.Trim();
            if (string.IsNullOrEmpty(trimmed)) return false;
            if (string.IsNullOrEmpty(canonicalIso) && string.IsNullOrEmpty(rawIso)) return false;

            if (!string.IsNullOrEmpty(canonicalIso) &&
                string.Equals(trimmed, canonicalIso.Trim(), StringComparison.OrdinalIgnoreCase))
            {
                return true;
            }
            if (!string.IsNullOrEmpty(rawIso) &&
                string.Equals(trimmed, rawIso.Trim(), StringComparison.OrdinalIgnoreCase))
            {
                return true;
            }
            DateTime savedDt;
            if (hasCanonicalDt && TryParseUtcTimestamp(trimmed, out savedDt))
            {
                return Math.Abs((canonicalDt - savedDt).TotalSeconds) <= 1.5;
            }
            return false;
        }

        public static string EvaluateLogonNotifierDecision(string dataRoot, bool trayHandlesUi)
        {
            if (string.IsNullOrEmpty(dataRoot))
            {
                return "SKIP_NO_STATE";
            }

            string stateDir = Path.Combine(dataRoot, "state");
            string statePath = Path.Combine(stateDir, "state.json");
            if (!File.Exists(statePath))
            {
                return "SKIP_NO_STATE";
            }

            IDictionary<string, object> state = ParseJsonObject(ReadTextShared(statePath));
            if (state == null)
            {
                return "SKIP_INVALID_STATE";
            }

            string status = GetString(state, "status", string.Empty).Trim();
            string updatedRaw = GetString(state, "updatedUtc", string.Empty).Trim();
            if (string.IsNullOrEmpty(updatedRaw))
            {
                updatedRaw = GetString(state, "completedUtc", string.Empty).Trim();
            }

            DateTime updatedUtcDt;
            bool hasUpdatedDt = TryParseUtcTimestamp(updatedRaw, out updatedUtcDt);
            string updatedUtcStr = hasUpdatedDt
                ? updatedUtcDt.ToString("O", CultureInfo.InvariantCulture)
                : updatedRaw;
            double ageHours = hasUpdatedDt ? (DateTime.UtcNow - updatedUtcDt).TotalHours : 999.0;

            string completedRaw = GetString(state, "completedUtc", string.Empty).Trim();
            if (string.IsNullOrEmpty(completedRaw))
            {
                completedRaw = updatedRaw;
            }
            DateTime completedDt;
            bool hasCompletedDt = TryParseUtcTimestamp(completedRaw, out completedDt);
            string completedMarker = hasCompletedDt
                ? completedDt.ToString("O", CultureInfo.InvariantCulture)
                : completedRaw;

            string shownFile = Path.Combine(stateDir, "last_logon_shown.txt");
            string lastShown = (ReadTextShared(shownFile) ?? string.Empty).Trim();
            string openedFile = Path.Combine(stateDir, "last_completion_opened.txt");
            string lastOpened = (ReadTextShared(openedFile) ?? string.Empty).Trim();

            bool alreadyShown =
                LogonMarkerMatchesTimestamp(lastShown, updatedUtcStr, updatedRaw, hasUpdatedDt, updatedUtcDt) ||
                LogonMarkerMatchesTimestamp(lastOpened, completedMarker, completedRaw, hasCompletedDt, completedDt);

            string pauseReason = GetString(state, "pauseReason", string.Empty).Trim();
            if (string.Equals(status, "RUNNING", StringComparison.OrdinalIgnoreCase) && ageHours <= 24.0)
            {
                return "OPEN_RUNNING";
            }
            if (string.Equals(status, "PAUSED", StringComparison.OrdinalIgnoreCase) &&
                string.Equals(pauseReason, "USER_LOGGED_IN", StringComparison.OrdinalIgnoreCase) &&
                ageHours <= 24.0 &&
                !alreadyShown)
            {
                return "OPEN_PAUSED_ON_LOGON";
            }

            bool isFinished =
                string.Equals(status, "COMPLETED", StringComparison.OrdinalIgnoreCase) ||
                status.StartsWith("ABORTED", StringComparison.OrdinalIgnoreCase);
            if (isFinished && ageHours <= 24.0 && !alreadyShown)
            {
                return trayHandlesUi ? "SKIP_TRAY_APP_HANDLES_UI" : "OPEN_FINISHED_ONCE";
            }

            return "SKIP_IDLE";
        }

        public static int RunSilentLogonCheck(string repoRoot)
        {
            try
            {
                string dataRoot = ResolveDataRoot(repoRoot);
                bool trayHandlesUi = IsTrayInstanceRunning() || IsUserTrayStartupRegistered();
                string decision = EvaluateLogonNotifierDecision(dataRoot, trayHandlesUi);
                if (string.IsNullOrEmpty(decision) || !decision.StartsWith("OPEN_", StringComparison.OrdinalIgnoreCase))
                {
                    return 0;
                }

                string effectiveRepoRoot = !string.IsNullOrEmpty(repoRoot) ? repoRoot : ResolveRepoRoot();
                string logonScript = Path.Combine(effectiveRepoRoot, "scripts", "Open-DashboardOnLogon.ps1");
                if (!File.Exists(logonScript))
                {
                    return 0;
                }

                string pwshPath;
                if (!TryFindInstalledPwshExecutable(out pwshPath))
                {
                    pwshPath = ResolvePwshExecutable();
                }

                StringBuilder args = new StringBuilder();
                args.AppendFormat(
                    CultureInfo.InvariantCulture,
                    "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File \"{0}\"",
                    logonScript);
                if (!trayHandlesUi)
                {
                    args.Append(" -IgnoreHostTrayCheck");
                }

                ProcessStartInfo psi = new ProcessStartInfo();
                psi.FileName = pwshPath;
                psi.Arguments = args.ToString();
                psi.WorkingDirectory = Directory.Exists(effectiveRepoRoot)
                    ? effectiveRepoRoot
                    : Environment.CurrentDirectory;
                psi.UseShellExecute = false;
                psi.CreateNoWindow = true;
                psi.WindowStyle = ProcessWindowStyle.Hidden;

                Process started = Process.Start(psi);
                if (started != null)
                {
                    started.Dispose();
                }
                return 0;
            }
            catch
            {
                return 1;
            }
        }

        public static void RequestGracefulStop(string stateDir)
        {
            string stopFile = Path.Combine(stateDir, "stop.requested");
            string payload = string.Format(CultureInfo.InvariantCulture, "RequestedUtc={0:O}\nSource=UndervoltyApp\n", DateTime.UtcNow);
            WriteTextAtomic(stopFile, payload);
        }

        private static bool IsValidNonEmptyExeFile(string candidatePath)
        {
            if (string.IsNullOrEmpty(candidatePath)) return false;
            try
            {
                if (!File.Exists(candidatePath)) return false;
                FileInfo fi = new FileInfo(candidatePath);
                return fi.Length > 0;
            }
            catch
            {
                return false;
            }
        }

        private static bool IsStoreWindowsAppsPath(string path)
        {
            return !string.IsNullOrEmpty(path) &&
                path.IndexOf("\\WindowsApps\\", StringComparison.OrdinalIgnoreCase) >= 0;
        }

        public static bool TryFindInstalledPwshExecutable(out string pwshPath)
        {
            pwshPath = string.Empty;
            List<string> candidates = new List<string>();
            string pf = Environment.GetFolderPath(Environment.SpecialFolder.ProgramFiles);
            if (!string.IsNullOrEmpty(pf))
            {
                candidates.Add(Path.Combine(pf, "PowerShell", "7", "pwsh.exe"));
                candidates.Add(Path.Combine(pf, "PowerShell", "7-preview", "pwsh.exe"));
            }
            candidates.Add(@"C:\Program Files\PowerShell\7\pwsh.exe");
            candidates.Add(@"C:\Program Files\PowerShell\7-preview\pwsh.exe");

            string localApp = Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData);
            if (!string.IsNullOrEmpty(localApp))
            {
                candidates.Add(Path.Combine(localApp, "Programs", "PowerShell", "7", "pwsh.exe"));
            }

            try
            {
                using (RegistryKey hklm = RegistryKey.OpenBaseKey(RegistryHive.LocalMachine, RegistryView.Registry64))
                using (RegistryKey instKey = hklm.OpenSubKey(@"SOFTWARE\Microsoft\PowerShellCore\InstalledVersions", false))
                {
                    if (instKey != null)
                    {
                        string[] subNames = instKey.GetSubKeyNames();
                        for (int i = 0; i < subNames.Length; i++)
                        {
                            using (RegistryKey sk = instKey.OpenSubKey(subNames[i], false))
                            {
                                if (sk == null) continue;
                                string appBase = sk.GetValue("ApplicationBase") as string;
                                if (!string.IsNullOrEmpty(appBase))
                                {
                                    candidates.Add(Path.Combine(appBase.Trim(), "pwsh.exe"));
                                }
                            }
                        }
                    }
                }
            }
            catch
            {
            }

            for (int i = 0; i < candidates.Count; i++)
            {
                string c = candidates[i];
                if (!IsStoreWindowsAppsPath(c) && IsValidNonEmptyExeFile(c))
                {
                    pwshPath = c;
                    return true;
                }
            }

            string storeFallback = string.Empty;
            try
            {
                string pathEnv = Environment.GetEnvironmentVariable("PATH") ?? string.Empty;
                string[] dirs = pathEnv.Split(new char[] { ';' }, StringSplitOptions.RemoveEmptyEntries);
                for (int i = 0; i < dirs.Length; i++)
                {
                    string dir = dirs[i].Trim().Trim('"');
                    if (string.IsNullOrEmpty(dir)) continue;
                    string cand = Path.Combine(dir, "pwsh.exe");
                    if (!IsValidNonEmptyExeFile(cand)) continue;
                    if (!IsStoreWindowsAppsPath(cand))
                    {
                        pwshPath = cand;
                        return true;
                    }
                    if (string.IsNullOrEmpty(storeFallback))
                    {
                        storeFallback = cand;
                    }
                }
            }
            catch
            {
            }

            if (!string.IsNullOrEmpty(storeFallback))
            {
                pwshPath = storeFallback;
                return true;
            }
            return false;
        }

        public static string ResolvePwshExecutable()
        {
            string found;
            if (TryFindInstalledPwshExecutable(out found))
            {
                return found;
            }
            return "pwsh.exe";
        }

        public static string ResolveWindowsPowerShell51Executable()
        {
            string sysDir = Environment.GetFolderPath(Environment.SpecialFolder.System);
            if (!string.IsNullOrEmpty(sysDir))
            {
                string c1 = Path.Combine(sysDir, "WindowsPowerShell", "v1.0", "powershell.exe");
                if (File.Exists(c1)) return c1;
            }
            const string c2 = @"C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe";
            if (File.Exists(c2)) return c2;
            return "powershell.exe";
        }

        public static bool IsUserCancelledError(string errorMsg)
        {
            if (string.IsNullOrEmpty(errorMsg)) return false;
            return errorMsg.IndexOf("cancelled by user", StringComparison.OrdinalIgnoreCase) >= 0 ||
                errorMsg.IndexOf("canceled by user", StringComparison.OrdinalIgnoreCase) >= 0;
        }

        public static bool HasCompletedVerifiedState(AppSnapshot snap)
        {
            return snap != null &&
                snap.State != null &&
                snap.State.HasState &&
                string.Equals(snap.State.Status, "COMPLETED", StringComparison.OrdinalIgnoreCase) &&
                snap.State.Cores != null &&
                snap.State.Cores.Count > 0;
        }

        public static bool IsPawnIoServiceInstalled()
        {
            IntPtr scMgr = IntPtr.Zero;
            IntPtr svc = IntPtr.Zero;
            try
            {
                scMgr = OpenSCManagerW(null, null, ScManagerConnect);
                if (scMgr != IntPtr.Zero)
                {
                    svc = OpenServiceW(scMgr, "PawnIO", ServiceQueryStatus);
                    return svc != IntPtr.Zero;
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
            return false;
        }

        public static string BuildBootstrapPowerShell51Arguments(
            string bootstrapScriptPath,
            string repoRoot,
            string fullPwshArgs,
            string targetEncodedCommand,
            bool keepOpen,
            bool quiet)
        {
            StringBuilder sb = new StringBuilder();
            sb.Append("-NoProfile -ExecutionPolicy Bypass");
            if (quiet)
            {
                sb.Append(" -WindowStyle Hidden");
            }
            sb.AppendFormat(CultureInfo.InvariantCulture, " -File \"{0}\"", bootstrapScriptPath ?? string.Empty);
            if (!string.IsNullOrEmpty(repoRoot))
            {
                sb.AppendFormat(CultureInfo.InvariantCulture, " -RepoRoot \"{0}\"", repoRoot);
            }
            if (!string.IsNullOrEmpty(targetEncodedCommand))
            {
                sb.AppendFormat(CultureInfo.InvariantCulture, " -TargetEncodedCommand \"{0}\"", targetEncodedCommand);
            }
            else if (!string.IsNullOrEmpty(fullPwshArgs))
            {
                string b64 = Convert.ToBase64String(Encoding.Unicode.GetBytes(fullPwshArgs));
                sb.AppendFormat(CultureInfo.InvariantCulture, " -FullPwshArgsB64 \"{0}\"", b64);
            }
            if (keepOpen)
            {
                sb.Append(" -KeepOpen");
            }
            if (quiet)
            {
                sb.Append(" -Quiet");
            }
            return sb.ToString();
        }

        private static bool ConfigurePwshOrBootstrapStartInfo(
            ProcessStartInfo psi,
            string repoRoot,
            string fullPwshArgs,
            string targetEncodedCommand,
            bool keepOpen,
            bool quiet,
            out string errorMsg)
        {
            errorMsg = string.Empty;
            string pwshPath;
            if (TryFindInstalledPwshExecutable(out pwshPath))
            {
                psi.FileName = pwshPath;
                if (!string.IsNullOrEmpty(targetEncodedCommand))
                {
                    psi.Arguments = "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -EncodedCommand " + targetEncodedCommand;
                }
                else
                {
                    psi.Arguments = fullPwshArgs ?? string.Empty;
                }
                psi.WindowStyle = quiet ? ProcessWindowStyle.Hidden : ProcessWindowStyle.Normal;
                return true;
            }

            string bootstrapScript = Path.Combine(repoRoot ?? string.Empty, "scripts", "Bootstrap-PowerShell7.ps1");
            if (!File.Exists(bootstrapScript))
            {
                errorMsg = "PowerShell 7 (pwsh.exe) is not installed and scripts\\Bootstrap-PowerShell7.ps1 was not found. Install PowerShell 7 via 'winget install Microsoft.PowerShell'.";
                return false;
            }

            psi.FileName = ResolveWindowsPowerShell51Executable();
            psi.Arguments = BuildBootstrapPowerShell51Arguments(
                bootstrapScript,
                repoRoot,
                fullPwshArgs,
                targetEncodedCommand,
                keepOpen,
                quiet);
            psi.WindowStyle = quiet ? ProcessWindowStyle.Hidden : ProcessWindowStyle.Normal;
            return true;
        }

        public static bool LaunchStockResetForExit(string repoRoot, AppSnapshot snap, out string errorMsg)
        {
            errorMsg = string.Empty;
            bool pawnInstalled = IsPawnIoServiceInstalled();
            bool bootInstalled = snap != null && snap.BootMeta != null && snap.BootMeta.Installed;
            if (!pawnInstalled && !bootInstalled)
            {
                return true;
            }

            string pwshPath;
            if (TryFindInstalledPwshExecutable(out pwshPath))
            {
                return LaunchElevatedBootOverclock(repoRoot, "-PauseAtStockNow", true, out errorMsg);
            }

            string smuExe = Path.Combine(repoRoot ?? string.Empty, "bin", "SmuCtl", "SmuCtl.exe");
            if (!File.Exists(smuExe))
            {
                return true;
            }
            try
            {
                string smuEsc = smuExe.Replace("'", "''");
                StringBuilder sb = new StringBuilder();
                sb.AppendLine("$ErrorActionPreference = 'Continue'");
                sb.AppendFormat(CultureInfo.InvariantCulture, "& '{0}' reset-co 2>$null | Out-Null\n", smuEsc);
                sb.AppendFormat(CultureInfo.InvariantCulture, "& '{0}' reset-cs 2>$null | Out-Null\n", smuEsc);
                sb.AppendLine("exit 0");
                string encoded = Convert.ToBase64String(Encoding.Unicode.GetBytes(sb.ToString()));

                ProcessStartInfo psi = new ProcessStartInfo();
                psi.FileName = ResolveWindowsPowerShell51Executable();
                psi.Arguments = "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -EncodedCommand " + encoded;
                psi.WorkingDirectory = string.IsNullOrEmpty(repoRoot) ? Environment.CurrentDirectory : repoRoot;
                psi.UseShellExecute = true;
                psi.Verb = "runas";
                psi.WindowStyle = ProcessWindowStyle.Hidden;

                using (Process p = Process.Start(psi))
                {
                    if (p != null)
                    {
                        p.WaitForExit(15000);
                    }
                }
                return true;
            }
            catch (System.ComponentModel.Win32Exception wex)
            {
                errorMsg = wex.NativeErrorCode == 1223 ? "Elevation was cancelled by user." : wex.Message;
                return false;
            }
            catch (Exception ex)
            {
                errorMsg = ex.Message;
                return false;
            }
        }

        public static bool LaunchElevatedSmuHardwareProbe(string repoRoot, out string errorMsg)
        {
            errorMsg = string.Empty;
            string scriptPath = Path.Combine(repoRoot ?? string.Empty, "scripts", "Invoke-SmuHardwareProbe.ps1");
            if (!File.Exists(scriptPath))
            {
                errorMsg = "Invoke-SmuHardwareProbe.ps1 was not found in scripts\\.";
                return false;
            }

            string pwshArgs = string.Format(
                CultureInfo.InvariantCulture,
                "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File \"{0}\" -Quiet",
                scriptPath);

            try
            {
                string foundPwsh;
                bool needsBootstrap = !TryFindInstalledPwshExecutable(out foundPwsh);
                ProcessStartInfo psi = new ProcessStartInfo();
                if (!ConfigurePwshOrBootstrapStartInfo(psi, repoRoot, pwshArgs, string.Empty, false, true, out errorMsg))
                {
                    return false;
                }
                psi.WorkingDirectory = repoRoot;
                psi.UseShellExecute = true;
                psi.Verb = "runas";

                int timeoutMs = needsBootstrap ? 180000 : 60000;
                using (Process p = Process.Start(psi))
                {
                    if (p != null)
                    {
                        p.WaitForExit(timeoutMs);
                        if (p.HasExited && p.ExitCode != 0)
                        {
                            errorMsg = string.Format(CultureInfo.InvariantCulture, "BIOS hardware check exited with code {0}.", p.ExitCode);
                            return false;
                        }
                    }
                }
                return true;
            }
            catch (System.ComponentModel.Win32Exception wex)
            {
                errorMsg = wex.NativeErrorCode == 1223 ? "Elevation was cancelled by user." : wex.Message;
                return false;
            }
            catch (Exception ex)
            {
                errorMsg = ex.Message;
                return false;
            }
        }

        internal static string BuildElevatedStockResetWrapperCommand(string scriptPath, string scriptArgs, string smuExe)
        {
            string scriptEsc = (scriptPath ?? string.Empty).Replace("'", "''");
            string smuEsc = (smuExe ?? string.Empty).Replace("'", "''");
            StringBuilder sb = new StringBuilder();
            sb.AppendLine("$ErrorActionPreference = 'Continue'");
            sb.AppendLine("$global:LASTEXITCODE = 0");
            if (string.IsNullOrEmpty(scriptArgs))
            {
                sb.AppendFormat(CultureInfo.InvariantCulture, "& '{0}'\n", scriptEsc);
            }
            else
            {
                sb.AppendFormat(CultureInfo.InvariantCulture, "& '{0}' {1}\n", scriptEsc, scriptArgs);
            }
            sb.AppendLine("$mainExit = if ($null -ne $LASTEXITCODE) { [int]$LASTEXITCODE } else { 0 }");
            sb.AppendFormat(CultureInfo.InvariantCulture, "if (Test-Path -Path '{0}') {{\n", smuEsc);
            sb.AppendFormat(CultureInfo.InvariantCulture, "  try {{ $global:LASTEXITCODE = 0; & '{0}' reset-cs 2>$null | Out-Null }} catch {{}}\n", smuEsc);
            sb.AppendLine("}");
            sb.AppendLine("exit $mainExit");
            return sb.ToString();
        }

        public static bool LaunchElevatedBootOverclock(string repoRoot, string scriptArgs, bool waitForExit, out string errorMsg)
        {
            errorMsg = string.Empty;
            string scriptPath = Path.Combine(repoRoot, "scripts", "Install-BootOverclock.ps1");
            if (!File.Exists(scriptPath))
            {
                errorMsg = "Install-BootOverclock.ps1 was not found in scripts\\.";
                return false;
            }

            bool includesStockReset = !string.IsNullOrEmpty(scriptArgs) &&
                (scriptArgs.IndexOf("-PauseAtStockNow", StringComparison.OrdinalIgnoreCase) >= 0 ||
                 scriptArgs.IndexOf("-Unregister", StringComparison.OrdinalIgnoreCase) >= 0);
            if (includesStockReset)
            {
                string smuExe = Path.Combine(repoRoot ?? string.Empty, "bin", "SmuCtl", "SmuCtl.exe");
                string wrapper = BuildElevatedStockResetWrapperCommand(scriptPath, scriptArgs, smuExe);
                return RunElevatedEncodedPowerShell(repoRoot, wrapper, waitForExit, 30000, out errorMsg);
            }

            try
            {
                string foundPwsh;
                bool needsBootstrap = !TryFindInstalledPwshExecutable(out foundPwsh);
                string fullPwshArgs = string.Format(
                    CultureInfo.InvariantCulture,
                    "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File \"{0}\" {1}",
                    scriptPath,
                    scriptArgs);
                ProcessStartInfo psi = new ProcessStartInfo();
                if (!ConfigurePwshOrBootstrapStartInfo(psi, repoRoot, fullPwshArgs, string.Empty, false, true, out errorMsg))
                {
                    return false;
                }
                psi.WorkingDirectory = repoRoot;
                psi.UseShellExecute = true;
                psi.Verb = "runas";

                int waitMs = needsBootstrap ? 180000 : 60000;
                using (Process p = Process.Start(psi))
                {
                    if (p != null && waitForExit)
                    {
                        p.WaitForExit(waitMs);
                        if (p.HasExited && p.ExitCode != 0)
                        {
                            errorMsg = string.Format(CultureInfo.InvariantCulture, "Elevated action exited with code {0}.", p.ExitCode);
                            return false;
                        }
                    }
                }
                return true;
            }
            catch (System.ComponentModel.Win32Exception wex)
            {
                if (wex.NativeErrorCode == 1223)
                {
                    errorMsg = "Elevation was cancelled by user.";
                }
                else
                {
                    errorMsg = wex.Message;
                }
                return false;
            }
            catch (Exception ex)
            {
                errorMsg = ex.Message;
                return false;
            }
        }

        public static bool LaunchElevatedResetWindowsDefaults(string repoRoot, string stateDir, out string errorMsg)
        {
            errorMsg = string.Empty;
            string scriptPath = Path.Combine(repoRoot, "scripts", "Restore-SystemSettings.ps1");
            if (!File.Exists(scriptPath))
            {
                errorMsg = "Restore-SystemSettings.ps1 was not found in scripts\\.";
                return false;
            }

            try
            {
                if (!string.IsNullOrEmpty(stateDir) && Directory.Exists(stateDir))
                {
                    try { RequestGracefulStop(stateDir); } catch { }
                }

                string restoreArgs = string.Format(
                    CultureInfo.InvariantCulture,
                    "-RestoreSleepTimeout -FromGui -CallerPid {0}",
                    Process.GetCurrentProcess().Id);
                string smuExe = Path.Combine(repoRoot ?? string.Empty, "bin", "SmuCtl", "SmuCtl.exe");
                string wrapper = BuildElevatedStockResetWrapperCommand(scriptPath, restoreArgs, smuExe);
                bool ok = RunElevatedEncodedPowerShell(repoRoot, wrapper, true, 45000, out errorMsg);
                if (!ok)
                {
                    return false;
                }

                try { UnregisterUserTrayStartup(); } catch { }
                return true;
            }
            catch (System.ComponentModel.Win32Exception wex)
            {
                errorMsg = wex.NativeErrorCode == 1223 ? "Elevation was cancelled by user." : wex.Message;
                return false;
            }
            catch (Exception ex)
            {
                errorMsg = ex.Message;
                return false;
            }
        }

        public static string BuildTuneLaunchArguments(
            string scriptPath,
            string profileName,
            bool deepenExisting,
            bool forceFresh,
            bool resumeExisting,
            bool includeCinebench,
            bool useSmartVfSeed)
        {
            StringBuilder args = new StringBuilder();
            args.AppendFormat("-NoProfile -ExecutionPolicy Bypass -NoExit -File \"{0}\" -Profile {1} -SkipBootGrace", scriptPath, profileName);
            if (forceFresh)
            {
                args.Append(" -Fresh");
            }
            else if (deepenExisting)
            {
                args.Append(" -UpgradeFromPrevious");
            }
            else if (resumeExisting)
            {
                args.Append(" -Resume");
            }
            if (includeCinebench)
            {
                args.Append(" -IncludeCinebench");
            }
            if (!useSmartVfSeed && !deepenExisting && !resumeExisting)
            {
                args.Append(" -IgnoreSiliconHistory");
            }
            return args.ToString();
        }

        public static bool LaunchElevatedTuningRun(
            string repoRoot,
            string profileName,
            bool deepenExisting,
            bool forceFresh,
            bool includeCinebench,
            out string errorMsg)
        {
            return LaunchElevatedTuningRun(
                repoRoot,
                profileName,
                deepenExisting,
                forceFresh,
                (!deepenExisting && !forceFresh),
                includeCinebench,
                true,
                out errorMsg);
        }

        public static bool LaunchElevatedTuningRun(
            string repoRoot,
            string profileName,
            bool deepenExisting,
            bool forceFresh,
            bool resumeExisting,
            bool includeCinebench,
            out string errorMsg)
        {
            return LaunchElevatedTuningRun(
                repoRoot,
                profileName,
                deepenExisting,
                forceFresh,
                resumeExisting,
                includeCinebench,
                true,
                out errorMsg);
        }

        public static bool LaunchElevatedTuningRun(
            string repoRoot,
            string profileName,
            bool deepenExisting,
            bool forceFresh,
            bool resumeExisting,
            bool includeCinebench,
            bool useSmartVfSeed,
            out string errorMsg)
        {
            errorMsg = string.Empty;
            string scriptPath = Path.Combine(repoRoot, "scripts", "Start-OverclockFinder.ps1");
            if (!File.Exists(scriptPath))
            {
                errorMsg = "Start-OverclockFinder.ps1 was not found in scripts\\.";
                return false;
            }
            if (GetProfileRank(profileName) <= 0)
            {
                errorMsg = "Invalid tuning profile name.";
                return false;
            }

            string argString = BuildTuneLaunchArguments(
                scriptPath,
                profileName,
                deepenExisting,
                forceFresh,
                resumeExisting,
                includeCinebench,
                useSmartVfSeed);

            try
            {
                ProcessStartInfo psi = new ProcessStartInfo();
                if (!ConfigurePwshOrBootstrapStartInfo(psi, repoRoot, argString, string.Empty, true, false, out errorMsg))
                {
                    return false;
                }
                psi.WorkingDirectory = repoRoot;
                psi.UseShellExecute = true;
                psi.Verb = "runas";
                using (Process p = Process.Start(psi))
                {
                }
                return true;
            }
            catch (System.ComponentModel.Win32Exception wex)
            {
                errorMsg = wex.NativeErrorCode == 1223 ? "Elevation was cancelled by user." : wex.Message;
                return false;
            }
            catch (Exception ex)
            {
                errorMsg = ex.Message;
                return false;
            }
        }

        public static bool LaunchElevatedAbBenchmark(string repoRoot, out string errorMsg)
        {
            errorMsg = string.Empty;
            string scriptPath = Path.Combine(repoRoot, "scripts", "Start-OverclockFinder.ps1");
            if (!File.Exists(scriptPath))
            {
                errorMsg = "Start-OverclockFinder.ps1 was not found in scripts\\.";
                return false;
            }

            string args = string.Format(
                CultureInfo.InvariantCulture,
                "-NoProfile -ExecutionPolicy Bypass -NoExit -File \"{0}\" -BenchmarkAbOnly",
                scriptPath);

            try
            {
                ProcessStartInfo psi = new ProcessStartInfo();
                if (!ConfigurePwshOrBootstrapStartInfo(psi, repoRoot, args, string.Empty, true, false, out errorMsg))
                {
                    return false;
                }
                psi.WorkingDirectory = repoRoot;
                psi.UseShellExecute = true;
                psi.Verb = "runas";
                using (Process p = Process.Start(psi))
                {
                }
                return true;
            }
            catch (System.ComponentModel.Win32Exception wex)
            {
                errorMsg = wex.NativeErrorCode == 1223 ? "Elevation was cancelled by user." : wex.Message;
                return false;
            }
            catch (Exception ex)
            {
                errorMsg = ex.Message;
                return false;
            }
        }

        public static string BuildRamImcVerifyArguments(string scriptPath, int minutes)
        {
            int clampedMin = Math.Max(1, Math.Min(60, minutes));
            return string.Format(
                CultureInfo.InvariantCulture,
                "-NoProfile -ExecutionPolicy Bypass -NoExit -File \"{0}\" -VerifyRamImcOnly -RamVerifyMinutes {1}",
                scriptPath,
                clampedMin);
        }

        public static bool LaunchElevatedRamImcVerify(string repoRoot, int minutes, out string errorMsg)
        {
            errorMsg = string.Empty;
            string scriptPath = Path.Combine(repoRoot, "scripts", "Start-OverclockFinder.ps1");
            if (!File.Exists(scriptPath))
            {
                errorMsg = "Start-OverclockFinder.ps1 was not found in scripts\\.";
                return false;
            }

            string args = BuildRamImcVerifyArguments(scriptPath, minutes);
            try
            {
                ProcessStartInfo psi = new ProcessStartInfo();
                if (!ConfigurePwshOrBootstrapStartInfo(psi, repoRoot, args, string.Empty, true, false, out errorMsg))
                {
                    return false;
                }
                psi.WorkingDirectory = repoRoot;
                psi.UseShellExecute = true;
                psi.Verb = "runas";
                using (Process p = Process.Start(psi))
                {
                }
                return true;
            }
            catch (System.ComponentModel.Win32Exception wex)
            {
                errorMsg = wex.NativeErrorCode == 1223 ? "Elevation was cancelled by user." : wex.Message;
                return false;
            }
            catch (Exception ex)
            {
                errorMsg = ex.Message;
                return false;
            }
        }

        public static void OpenWebChartsInBrowser(string repoRoot, int port)
        {
            ThreadPool.QueueUserWorkItem(delegate
            {
                try
                {
                    bool ready = IsLocalPortOpen(port, 250);
                    string pwshExe;
                    if (!ready && TryFindInstalledPwshExecutable(out pwshExe))
                    {
                        string webScript = Path.Combine(repoRoot, "scripts", "Start-WebDashboard.ps1");
                        if (File.Exists(webScript))
                        {
                            ProcessStartInfo psi = new ProcessStartInfo();
                            psi.FileName = pwshExe;
                            psi.Arguments = string.Format(
                                CultureInfo.InvariantCulture,
                                "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File \"{0}\" -Port {1} -NoBrowser",
                                webScript,
                                port);
                            psi.WorkingDirectory = repoRoot;
                            psi.UseShellExecute = false;
                            psi.CreateNoWindow = true;
                            using (Process wp = Process.Start(psi))
                            {
                            }

                            for (int i = 0; i < 12; i++)
                            {
                                Thread.Sleep(220);
                                if (IsLocalPortOpen(port, 200))
                                {
                                    ready = true;
                                    break;
                                }
                            }
                        }
                    }

                    string dataRoot = ResolveDataRoot(repoRoot);
                    string target = ready
                        ? string.Format(CultureInfo.InvariantCulture, "http://localhost:{0}/", port)
                        : Path.Combine(dataRoot, "reports", "dashboard.html");

                    if (ready || File.Exists(target))
                    {
                        ProcessStartInfo openPsi = new ProcessStartInfo();
                        openPsi.FileName = target;
                        openPsi.UseShellExecute = true;
                        using (Process op = Process.Start(openPsi))
                        {
                        }
                    }
                }
                catch
                {
                }
            });
        }

        public static string BuildLanDashboardUrl(string lanIp, int port)
        {
            if (string.IsNullOrEmpty(lanIp))
            {
                return string.Empty;
            }
            string trimmed = lanIp.Trim();
            if (trimmed.Length == 0)
            {
                return string.Empty;
            }
            return string.Format(CultureInfo.InvariantCulture, "http://{0}:{1}", trimmed, port);
        }

        private static bool IsUsableLanIPv4(string ip)
        {
            if (string.IsNullOrEmpty(ip)) return false;
            if (ip.StartsWith("127.", StringComparison.Ordinal)) return false;
            if (ip.StartsWith("169.254.", StringComparison.Ordinal)) return false;
            if (ip.StartsWith("0.", StringComparison.Ordinal)) return false;
            return true;
        }

        public static string ResolveLocalLanIPv4()
        {
            ulong now = NativeMethods.GetTickCount64();
            lock (LanIpCacheLock)
            {
                if (_cachedLanIp != null && (now - _cachedLanIpTick) < 15000UL)
                {
                    return _cachedLanIp;
                }
            }

            string resolved = string.Empty;

            // Fast pure routing-table UDP lookup (sends zero packets on the wire)
            try
            {
                using (Socket sock = new Socket(AddressFamily.InterNetwork, SocketType.Dgram, ProtocolType.Udp))
                {
                    sock.Connect("1.1.1.1", 53);
                    IPEndPoint ep = sock.LocalEndPoint as IPEndPoint;
                    if (ep != null && ep.Address != null)
                    {
                        string ip = ep.Address.ToString();
                        if (IsUsableLanIPv4(ip))
                        {
                            resolved = ip;
                        }
                    }
                }
            }
            catch
            {
            }

            // Fallback: enumerate active non-loopback/non-tunnel interfaces with an IPv4 default gateway
            if (string.IsNullOrEmpty(resolved))
            {
                try
                {
                    NetworkInterface[] nics = NetworkInterface.GetAllNetworkInterfaces();
                    for (int i = 0; i < nics.Length && string.IsNullOrEmpty(resolved); i++)
                    {
                        NetworkInterface nic = nics[i];
                        if (nic == null || nic.OperationalStatus != OperationalStatus.Up) continue;
                        if (nic.NetworkInterfaceType == NetworkInterfaceType.Loopback ||
                            nic.NetworkInterfaceType == NetworkInterfaceType.Tunnel)
                        {
                            continue;
                        }

                        IPInterfaceProperties props = nic.GetIPProperties();
                        if (props == null) continue;

                        bool hasIpv4Gateway = false;
                        GatewayIPAddressInformationCollection gateways = props.GatewayAddresses;
                        if (gateways != null)
                        {
                            for (int g = 0; g < gateways.Count; g++)
                            {
                                GatewayIPAddressInformation gw = gateways[g];
                                if (gw != null && gw.Address != null &&
                                    gw.Address.AddressFamily == AddressFamily.InterNetwork &&
                                    !IPAddress.Any.Equals(gw.Address))
                                {
                                    hasIpv4Gateway = true;
                                    break;
                                }
                            }
                        }
                        if (!hasIpv4Gateway) continue;

                        UnicastIPAddressInformationCollection unicasts = props.UnicastAddresses;
                        if (unicasts != null)
                        {
                            for (int u = 0; u < unicasts.Count; u++)
                            {
                                UnicastIPAddressInformation ua = unicasts[u];
                                if (ua != null && ua.Address != null && ua.Address.AddressFamily == AddressFamily.InterNetwork)
                                {
                                    string ip = ua.Address.ToString();
                                    if (IsUsableLanIPv4(ip))
                                    {
                                        resolved = ip;
                                        break;
                                    }
                                }
                            }
                        }
                    }
                }
                catch
                {
                }
            }

            lock (LanIpCacheLock)
            {
                _cachedLanIp = resolved;
                _cachedLanIpTick = now;
            }
            return resolved;
        }

        public static void EnsureWebDashboardRunningAsync(string repoRoot, int port)
        {
            if (string.IsNullOrEmpty(repoRoot))
            {
                return;
            }
            if (Interlocked.CompareExchange(ref _bgWebLaunchInFlight, 1, 0) != 0)
            {
                return;
            }

            ThreadPool.QueueUserWorkItem(delegate
            {
                try
                {
                    if (IsLocalPortOpen(port, 180))
                    {
                        return;
                    }
                    string pwshExe;
                    if (!TryFindInstalledPwshExecutable(out pwshExe))
                    {
                        return;
                    }
                    string webScript = Path.Combine(repoRoot, "scripts", "Start-WebDashboard.ps1");
                    if (!File.Exists(webScript))
                    {
                        return;
                    }
                    ProcessStartInfo psi = new ProcessStartInfo();
                    psi.FileName = pwshExe;
                    psi.Arguments = string.Format(
                        CultureInfo.InvariantCulture,
                        "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File \"{0}\" -Port {1} -NoBrowser",
                        webScript,
                        port);
                    psi.WorkingDirectory = repoRoot;
                    psi.UseShellExecute = false;
                    psi.CreateNoWindow = true;
                    using (Process wp = Process.Start(psi))
                    {
                    }
                }
                catch
                {
                }
                finally
                {
                    Interlocked.Exchange(ref _bgWebLaunchInFlight, 0);
                }
            });
        }

        public static bool IsLocalPortOpenCached(int port, int timeoutMs)
        {
            if (port != 8484)
            {
                return IsLocalPortOpen(port, timeoutMs);
            }
            ulong now = NativeMethods.GetTickCount64();
            lock (WebPortCacheLock)
            {
                if (_cachedWebPort8484Tick != 0UL && (now - _cachedWebPort8484Tick) < 3000UL)
                {
                    return _cachedWebPort8484Open;
                }
            }
            bool open = IsLocalPortOpen(port, timeoutMs);
            lock (WebPortCacheLock)
            {
                _cachedWebPort8484Open = open;
                _cachedWebPort8484Tick = NativeMethods.GetTickCount64();
            }
            return open;
        }

        public static bool IsLocalPortOpen(int port, int timeoutMs)
        {
            using (TcpClient tcp = new TcpClient())
            {
                try
                {
                    IAsyncResult ar = tcp.BeginConnect("127.0.0.1", port, null, null);
                    if (ar.AsyncWaitHandle.WaitOne(timeoutMs, false))
                    {
                        tcp.EndConnect(ar);
                        return true;
                    }
                    return false;
                }
                catch
                {
                    return false;
                }
            }
        }

        public static string BuildBiosCopyText(UndervoltyState state, BiosGuideInfo guide)
        {
            StringBuilder sb = new StringBuilder();
            sb.AppendFormat(CultureInfo.InvariantCulture, "Undervolty BIOS Entry Guide ({0})\r\n", guide != null ? guide.Vendor : "AM5");
            sb.AppendFormat(CultureInfo.InvariantCulture, "CPU: {0} | Profile: {1}\r\n", state.Hardware.CpuName, string.IsNullOrEmpty(state.ProfileName) ? "Custom" : state.ProfileName);
            if (guide != null)
            {
                sb.AppendFormat(CultureInfo.InvariantCulture, "Path: {0}\r\n", guide.CurveOptimizerPath);
            }
            if (state.PboEnvelope != null && state.PboEnvelope.Ppt.HasValue && state.PboEnvelope.Ppt.Value > 0)
            {
                sb.AppendFormat(CultureInfo.InvariantCulture, "PBO Limits: PPT={0}W  TDC={1}A  EDC={2}A  Thermal Cap={3:F0}C\r\n",
                    state.PboEnvelope.Ppt.Value,
                    state.PboEnvelope.Tdc.HasValue ? state.PboEnvelope.Tdc.Value : 0,
                    state.PboEnvelope.Edc.HasValue ? state.PboEnvelope.Edc.Value : 0,
                    state.Hardware.EffectiveMaxTempC);
            }
            sb.AppendLine("Per-Core Curve Optimizer:");
            for (int i = 0; i < state.Cores.Count; i++)
            {
                CoreRecord c = state.Cores[i];
                string sign = c.FinalRecommendedCo <= 0 ? "Negative" : "Positive";
                sb.AppendFormat(CultureInfo.InvariantCulture, "  Core {0,2} ({1}): {2} {3}\r\n",
                    c.LogicalCore, c.CcdLabel, sign, Math.Abs(c.FinalRecommendedCo));
            }
            return sb.ToString();
        }

        public static string FormatBiosEntry(int co)
        {
            if (co == 0) return "Stock 0";
            return string.Format(CultureInfo.InvariantCulture, "{0} {1}", co < 0 ? "Neg" : "Pos", Math.Abs(co));
        }

        public static string FormatSigned(int val)
        {
            if (val > 0) return "+" + val.ToString(CultureInfo.InvariantCulture);
            return val.ToString(CultureInfo.InvariantCulture);
        }

        public static string FormatShortUtc(string isoUtc)
        {
            if (string.IsNullOrEmpty(isoUtc)) return "—";
            DateTime dt;
            if (DateTime.TryParse(isoUtc, CultureInfo.InvariantCulture, DateTimeStyles.RoundtripKind, out dt))
            {
                return dt.ToLocalTime().ToString("yyyy-MM-dd HH:mm", CultureInfo.InvariantCulture);
            }
            return isoUtc.Length > 16 ? isoUtc.Substring(0, 16) : isoUtc;
        }

        private static string FormatEta(string status, double? minutes)
        {
            if (string.Equals(status, "COMPLETED", StringComparison.OrdinalIgnoreCase)) return "Completed";
            if (!string.IsNullOrEmpty(status) && status.StartsWith("ABORTED", StringComparison.OrdinalIgnoreCase)) return "Halted";
            if (!minutes.HasValue) return "Estimating...";
            double m = minutes.Value;
            if (m <= 0) return "< 1m";
            if (m < 60) return string.Format(CultureInfo.InvariantCulture, "~{0}m", (int)Math.Ceiling(m));
            int hrs = (int)Math.Floor(m / 60.0);
            int rem = (int)Math.Round(m - (hrs * 60.0));
            return string.Format(CultureInfo.InvariantCulture, "~{0}h {1}m", hrs, rem);
        }

        public static double EstimateWindowsProfileMinutes(
            string profileKey,
            int physicalCores,
            bool isZen5CurveShaper,
            bool skipDiscoveryPhases0To3)
        {
            int n = physicalCores > 0 ? physicalCores : 6;
            string key = (profileKey ?? "Standard").Trim();
            double discMin;
            double valMin;
            if (string.Equals(key, "Express", StringComparison.OrdinalIgnoreCase))
            {
                discMin = 1.2 + (n * 3.6);
                valMin = 5.0 + (n * 1.65) + (isZen5CurveShaper ? 0.8 : 0.0);
                return Math.Round(discMin + valMin, 1);
            }
            if (string.Equals(key, "Overnight", StringComparison.OrdinalIgnoreCase))
            {
                discMin = 3.5 + (n * 24.0);
                valMin = 212.0 + (n * 35.0) + (isZen5CurveShaper ? 3.8 : 0.0);
                return Math.Round((skipDiscoveryPhases0To3 ? 0.0 : discMin) + valMin, 1);
            }
            if (string.Equals(key, "FullWeek", StringComparison.OrdinalIgnoreCase))
            {
                discMin = 6.0 + (n * 48.0);
                valMin = 2760.0 + (n * 225.0) + (isZen5CurveShaper ? 9.0 : 0.0);
                return Math.Round((skipDiscoveryPhases0To3 ? 0.0 : discMin) + valMin, 1);
            }
            // Standard (default)
            discMin = 2.0 + (n * 7.8);
            valMin = 38.0 + (n * 7.6) + (isZen5CurveShaper ? 1.8 : 0.0);
            return Math.Round((skipDiscoveryPhases0To3 ? 0.0 : discMin) + valMin, 1);
        }

        private static string FormatCleanHalfDecimal(double val)
        {
            double half = Math.Round(val * 2.0) / 2.0;
            if (Math.Abs(half - Math.Round(half)) < 0.01)
            {
                return ((int)Math.Round(half)).ToString(CultureInfo.InvariantCulture);
            }
            return half.ToString("0.0", CultureInfo.InvariantCulture);
        }

        public static string FormatProfileDurationEstimate(
            string profileKey,
            int physicalCores,
            bool isZen5CurveShaper,
            bool skipDiscoveryPhases0To3,
            bool simpleMode)
        {
            double mins = EstimateWindowsProfileMinutes(profileKey, physicalCores, isZen5CurveShaper, skipDiscoveryPhases0To3);
            if (simpleMode)
            {
                if (mins < 55.0)
                {
                    int rounded = Math.Max(15, (int)(Math.Round(mins / 5.0) * 5.0));
                    return string.Format(CultureInfo.InvariantCulture, "~{0} min", rounded);
                }
                if (mins < 1440.0)
                {
                    double hrs = mins / 60.0;
                    if (hrs < 1.15) return "~1 hour";
                    if (hrs < 6.0)
                    {
                        return string.Format(CultureInfo.InvariantCulture, "~{0} hours", FormatCleanHalfDecimal(hrs));
                    }
                    return string.Format(CultureInfo.InvariantCulture, "~{0} hours", (int)Math.Round(hrs));
                }
                double days = mins / 1440.0;
                string dStr = FormatCleanHalfDecimal(days);
                return string.Equals(dStr, "1", StringComparison.Ordinal) ? "~1 day" : string.Format(CultureInfo.InvariantCulture, "~{0} days", dStr);
            }

            // Expert compact range (±12%)
            double lo = mins * 0.88;
            double hi = mins * 1.12;
            if (hi < 75.0)
            {
                int loM = Math.Max(15, (int)(Math.Round(lo / 5.0) * 5.0));
                int hiM = Math.Max(loM + 5, (int)(Math.Round(hi / 5.0) * 5.0));
                return string.Format(CultureInfo.InvariantCulture, "~{0}-{1} min", loM, hiM);
            }
            if (mins < 1440.0)
            {
                double loH = lo / 60.0;
                double hiH = hi / 60.0;
                if (mins < 360.0)
                {
                    return string.Format(CultureInfo.InvariantCulture, "~{0:0.0}-{1:0.0} hrs", Math.Round(loH, 1), Math.Round(hiH, 1));
                }
                int loHi = Math.Max(1, (int)Math.Floor(loH));
                int hiHi = Math.Max(loHi + 1, (int)Math.Ceiling(hiH));
                return string.Format(CultureInfo.InvariantCulture, "~{0}-{1} hrs", loHi, hiHi);
            }
            double loD = Math.Round((lo / 1440.0) * 2.0) / 2.0;
            double hiD = Math.Max(loD + 0.5, Math.Round((hi / 1440.0) * 2.0) / 2.0);
            return string.Format(CultureInfo.InvariantCulture, "~{0}-{1} days", FormatCleanHalfDecimal(loD), FormatCleanHalfDecimal(hiD));
        }

        public static string FormatElapsedShort(double totalSeconds)
        {
            if (totalSeconds <= 0.0) return string.Empty;
            int sec = (int)Math.Round(totalSeconds);
            if (sec < 60) return string.Format(CultureInfo.InvariantCulture, "{0}s", sec);
            if (sec < 3600)
            {
                int m = sec / 60;
                int s = sec % 60;
                return (m < 10 && s > 0)
                    ? string.Format(CultureInfo.InvariantCulture, "{0}m {1:00}s", m, s)
                    : string.Format(CultureInfo.InvariantCulture, "{0}m", m);
            }
            if (sec < 86400)
            {
                int h = sec / 3600;
                int m = (sec % 3600) / 60;
                return string.Format(CultureInfo.InvariantCulture, "{0}h {1:00}m", h, m);
            }
            int d = sec / 86400;
            int dh = (sec % 86400) / 3600;
            return string.Format(CultureInfo.InvariantCulture, "{0}d {1:00}h", d, dh);
        }

        public static double ResolveLiveElapsedSeconds(AppSnapshot snap)
        {
            if (snap == null || snap.State == null) return 0.0;
            UndervoltyState st = snap.State;
            double baseSec = st.ElapsedSeconds;
            if (snap.IsRunActive)
            {
                string refIso = !string.IsNullOrEmpty(st.UpdatedUtc) ? st.UpdatedUtc : (!string.IsNullOrEmpty(st.AttemptStartedUtc) ? st.AttemptStartedUtc : st.StartedUtc);
                DateTime refDt;
                if (baseSec > 0.0 && !string.IsNullOrEmpty(refIso) &&
                    DateTime.TryParse(refIso, CultureInfo.InvariantCulture, DateTimeStyles.RoundtripKind, out refDt))
                {
                    double delta = (DateTime.UtcNow - refDt.ToUniversalTime()).TotalSeconds;
                    if (delta > 0.0 && delta <= 3600.0) return baseSec + delta;
                    return baseSec;
                }
                string stIso = !string.IsNullOrEmpty(st.AttemptStartedUtc) ? st.AttemptStartedUtc : st.StartedUtc;
                DateTime stDt;
                if (!string.IsNullOrEmpty(stIso) &&
                    DateTime.TryParse(stIso, CultureInfo.InvariantCulture, DateTimeStyles.RoundtripKind, out stDt))
                {
                    double diff = (DateTime.UtcNow - stDt.ToUniversalTime()).TotalSeconds;
                    if (diff > 0.0) return diff;
                }
            }
            return baseSec;
        }

        public static string ResolveProfilesDir(string dataRoot, string stateDirOverride)
        {
            if (!string.IsNullOrEmpty(stateDirOverride))
            {
                string trimmed = stateDirOverride.TrimEnd('\\', '/');
                string leaf = Path.GetFileName(trimmed);
                if (string.Equals(leaf, "state", StringComparison.OrdinalIgnoreCase))
                {
                    string parent = Path.GetDirectoryName(trimmed);
                    if (!string.IsNullOrEmpty(parent))
                    {
                        return Path.Combine(parent, "profiles");
                    }
                }
                return Path.Combine(trimmed, "profiles");
            }
            string root = string.IsNullOrEmpty(dataRoot) ? Environment.CurrentDirectory : dataRoot;
            return Path.Combine(root.TrimEnd('\\', '/'), "profiles");
        }

        public static bool IsValidProfileSlug(string slug)
        {
            if (string.IsNullOrEmpty(slug)) return false;
            return ProfileSlugRegex.IsMatch(slug);
        }

        public static string SanitizeProfileSlug(string input)
        {
            string raw = (input ?? string.Empty).Trim().ToLowerInvariant();
            StringBuilder sb = new StringBuilder();
            bool prevDash = false;
            for (int i = 0; i < raw.Length; i++)
            {
                char ch = raw[i];
                if ((ch >= 'a' && ch <= 'z') || (ch >= '0' && ch <= '9'))
                {
                    sb.Append(ch);
                    prevDash = false;
                }
                else
                {
                    if (sb.Length > 0 && !prevDash)
                    {
                        sb.Append('-');
                        prevDash = true;
                    }
                }
            }
            string slug = sb.ToString().Trim('-');
            if (slug.Length > 63)
            {
                slug = slug.Substring(0, 63).TrimEnd('-');
            }
            if (string.IsNullOrEmpty(slug) || !IsValidProfileSlug(slug))
            {
                slug = "profile-" + DateTime.UtcNow.ToString("yyyyMMdd-HHmmss", CultureInfo.InvariantCulture);
            }
            return slug;
        }

        private static string ResolveSafeProfilePath(string profilesDir, string profileId)
        {
            if (string.IsNullOrEmpty(profilesDir) || !IsValidProfileSlug(profileId))
            {
                return null;
            }
            try
            {
                string baseDir = Path.GetFullPath(profilesDir).TrimEnd('\\', '/');
                string candidate = Path.GetFullPath(Path.Combine(baseDir, profileId + ".json"));
                string prefix = baseDir + Path.DirectorySeparatorChar;
                if (!candidate.StartsWith(prefix, StringComparison.OrdinalIgnoreCase))
                {
                    return null;
                }
                return candidate;
            }
            catch
            {
                return null;
            }
        }

        public static string BuildCoSummaryFromCores(List<CoreRecord> cores)
        {
            if (cores == null || cores.Count == 0) return string.Empty;
            StringBuilder sb = new StringBuilder();
            for (int i = 0; i < cores.Count; i++)
            {
                if (i > 0) sb.Append(',');
                sb.AppendFormat(CultureInfo.InvariantCulture, "{0}:{1}", cores[i].LogicalCore, cores[i].FinalRecommendedCo);
            }
            return sb.ToString();
        }

        public static string BuildSiliconVectorFromCores(List<CoreRecord> cores)
        {
            if (cores == null || cores.Count == 0) return string.Empty;
            bool hasCppc = false;
            for (int i = 0; i < cores.Count; i++)
            {
                if (cores[i].CppcPerfRank > 0)
                {
                    hasCppc = true;
                    break;
                }
            }
            if (!hasCppc) return string.Empty;
            StringBuilder sb = new StringBuilder();
            for (int i = 0; i < cores.Count; i++)
            {
                if (i > 0) sb.Append(',');
                sb.AppendFormat(CultureInfo.InvariantCulture, "{0}:{1}:{2}", cores[i].Ccd, cores[i].PhysicalSlot, cores[i].CppcPerfRank);
            }
            return sb.ToString();
        }

        public static bool IsInvalidBoardId(string candidate)
        {
            if (string.IsNullOrEmpty(candidate)) return true;
            string u = candidate.Trim().ToUpperInvariant();
            if (u.Length == 0) return true;
            if (u == "00000000-0000-0000-0000-000000000000") return true;
            if (u == "FFFFFFFF-FFFF-FFFF-FFFF-FFFFFFFFFFFF") return true;
            if (u == "03000200-0400-0500-0006-000700080009") return true;
            if (u.IndexOf("DEFAULT", StringComparison.Ordinal) >= 0) return true;
            if (u.IndexOf("TO BE FILLED", StringComparison.Ordinal) >= 0) return true;
            if (u.IndexOf("NONE", StringComparison.Ordinal) >= 0) return true;
            if (u.IndexOf("NOT SPECIFIED", StringComparison.Ordinal) >= 0) return true;
            return false;
        }

        public static string GetLiveBoardId()
        {
            lock (BoardIdCacheLock)
            {
                if (!string.IsNullOrEmpty(_cachedBoardId))
                {
                    return _cachedBoardId;
                }

                string resolved = string.Empty;
                try
                {
                    using (ManagementObjectSearcher searcher = new ManagementObjectSearcher("SELECT UUID FROM Win32_ComputerSystemProduct"))
                    using (ManagementObjectCollection results = searcher.Get())
                    {
                        foreach (ManagementBaseObject mo in results)
                        {
                            using (mo)
                            {
                                object uuidObj = mo["UUID"];
                                string uuid = uuidObj != null ? uuidObj.ToString().Trim().ToUpperInvariant() : string.Empty;
                                if (!IsInvalidBoardId(uuid))
                                {
                                    resolved = uuid;
                                    break;
                                }
                            }
                        }
                    }
                }
                catch
                {
                }

                if (string.IsNullOrEmpty(resolved))
                {
                    try
                    {
                        using (ManagementObjectSearcher searcher = new ManagementObjectSearcher("SELECT Manufacturer, Product, SerialNumber FROM Win32_BaseBoard"))
                        using (ManagementObjectCollection results = searcher.Get())
                        {
                            foreach (ManagementBaseObject mo in results)
                            {
                                using (mo)
                                {
                                    string mfg = mo["Manufacturer"] != null ? mo["Manufacturer"].ToString().Trim().ToUpperInvariant() : string.Empty;
                                    string prod = mo["Product"] != null ? mo["Product"].ToString().Trim().ToUpperInvariant() : string.Empty;
                                    string ser = mo["SerialNumber"] != null ? mo["SerialNumber"].ToString().Trim().ToUpperInvariant() : string.Empty;
                                    if (!string.IsNullOrEmpty(mfg) || !string.IsNullOrEmpty(prod) || !string.IsNullOrEmpty(ser))
                                    {
                                        resolved = "BB:" + mfg + ":" + prod + ":" + ser;
                                        break;
                                    }
                                }
                            }
                        }
                    }
                    catch
                    {
                    }
                }

                if (string.IsNullOrEmpty(resolved))
                {
                    try
                    {
                        using (RegistryKey hklm = RegistryKey.OpenBaseKey(RegistryHive.LocalMachine, RegistryView.Registry64))
                        using (RegistryKey key = hklm.OpenSubKey(@"SOFTWARE\Microsoft\Cryptography", false))
                        {
                            if (key != null)
                            {
                                string mg = key.GetValue("MachineGuid") as string;
                                if (!string.IsNullOrEmpty(mg))
                                {
                                    resolved = "MG:" + mg.Trim().ToUpperInvariant();
                                }
                            }
                        }
                    }
                    catch
                    {
                    }
                }

                if (string.IsNullOrEmpty(resolved))
                {
                    resolved = "MG:AM5-LOCAL-FALLBACK";
                }

                _cachedBoardId = resolved;
                return resolved;
            }
        }

        public static string NormalizeCpuid8(string cpuid)
        {
            string cleaned = NormalizeHexId(cpuid);
            if (cleaned.Length > 8)
            {
                cleaned = cleaned.Substring(cleaned.Length - 8);
            }
            return cleaned;
        }

        public static string ComputeCloudVaultHash()
        {
            CpuIdentity live = GetLiveCpuIdentity();
            return ComputeCloudVaultHash(GetLiveBoardId(), live.Cpuid, live.CpuName);
        }

        public static string ComputeCloudVaultHash(string boardId, string cpuid, string cpuName)
        {
            string boardNorm = (boardId ?? string.Empty).Trim().ToUpperInvariant();
            string cpuid8 = NormalizeCpuid8(cpuid);
            string cpuNorm = NormalizeWhitespace(cpuName).ToUpperInvariant();
            string material = "Undervolty-CloudVault-v1|" + boardNorm + "|" + cpuid8 + "|" + cpuNorm;

            using (SHA256 sha = SHA256.Create())
            {
                byte[] bytes = Encoding.UTF8.GetBytes(material);
                byte[] digest = sha.ComputeHash(bytes);
                StringBuilder sb = new StringBuilder(64);
                for (int i = 0; i < digest.Length; i++)
                {
                    sb.Append(digest[i].ToString("x2", CultureInfo.InvariantCulture));
                }
                return sb.ToString();
            }
        }

        public static TelemetryConsentInfo LoadTelemetryConsent(string stateDir)
        {
            TelemetryConsentInfo info = new TelemetryConsentInfo();
            if (string.IsNullOrEmpty(stateDir)) return info;
            string path = Path.Combine(stateDir, "telemetry_consent.json");
            IDictionary<string, object> d = ParseJsonObject(ReadTextShared(path));
            if (d == null) return info;

            info.HasDecision = true;
            info.OptedIn = GetBool(d, "optedIn", false);
            info.DecidedUtc = GetString(d, "decidedUtc", string.Empty);
            info.Source = GetString(d, "source", string.Empty);
            return info;
        }

        public static TelemetryConsentInfo SaveTelemetryConsent(string stateDir, bool optedIn, string source)
        {
            TelemetryConsentInfo info = new TelemetryConsentInfo();
            info.HasDecision = true;
            info.OptedIn = optedIn;
            info.DecidedUtc = DateTime.UtcNow.ToString("O", CultureInfo.InvariantCulture);
            info.Source = string.IsNullOrEmpty(source) ? "TrayApp" : source;

            if (!string.IsNullOrEmpty(stateDir))
            {
                Dictionary<string, object> data = new Dictionary<string, object>();
                data["optedIn"] = info.OptedIn;
                data["decidedUtc"] = info.DecidedUtc;
                data["source"] = info.Source;
                string json = CreateSerializer().Serialize(data);
                WriteTextAtomic(Path.Combine(stateDir, "telemetry_consent.json"), json);
            }
            return info;
        }

        public static string NormalizeCloseAction(string closeAction)
        {
            if (string.IsNullOrEmpty(closeAction))
            {
                return UiPreferences.CloseActionMinimizeToTray;
            }
            string trimmed = closeAction.Trim();
            if (string.Equals(trimmed, UiPreferences.CloseActionAsk, StringComparison.OrdinalIgnoreCase))
            {
                return UiPreferences.CloseActionAsk;
            }
            if (string.Equals(trimmed, UiPreferences.CloseActionExitResetCo, StringComparison.OrdinalIgnoreCase))
            {
                return UiPreferences.CloseActionExitResetCo;
            }
            if (string.Equals(trimmed, UiPreferences.CloseActionExitKeepCo, StringComparison.OrdinalIgnoreCase))
            {
                return UiPreferences.CloseActionExitKeepCo;
            }
            if (string.Equals(trimmed, UiPreferences.CloseActionMinimizeToTray, StringComparison.OrdinalIgnoreCase))
            {
                return UiPreferences.CloseActionMinimizeToTray;
            }
            return UiPreferences.CloseActionMinimizeToTray;
        }

        public static string NormalizeExperienceMode(string experienceMode)
        {
            if (string.IsNullOrEmpty(experienceMode))
            {
                return UiPreferences.ExperienceModeSimple;
            }
            string trimmed = experienceMode.Trim();
            if (string.Equals(trimmed, UiPreferences.ExperienceModeExpert, StringComparison.OrdinalIgnoreCase))
            {
                return UiPreferences.ExperienceModeExpert;
            }
            return UiPreferences.ExperienceModeSimple;
        }

        public static UiPreferences LoadUiPreferences(string stateDir)
        {
            UiPreferences prefs = new UiPreferences();
            if (string.IsNullOrEmpty(stateDir))
            {
                return prefs;
            }
            string path = Path.Combine(stateDir, "ui_preferences.json");
            IDictionary<string, object> d = ParseJsonObject(ReadTextShared(path));
            if (d == null)
            {
                return prefs;
            }

            int schemaVer = GetInt(d, "schemaVersion", 1);
            if (schemaVer >= 2)
            {
                prefs.MinimizeToTray = GetBool(d, "minimizeToTray", false);
                prefs.CloseAction = NormalizeCloseAction(GetString(d, "closeAction", UiPreferences.CloseActionMinimizeToTray));
            }
            else
            {
                // Migrate legacy pre-v2 window defaults to normal taskbar minimize + close-to-tray
                prefs.MinimizeToTray = false;
                prefs.CloseAction = UiPreferences.CloseActionMinimizeToTray;
            }
            prefs.ExperienceMode = NormalizeExperienceMode(GetString(d, "experienceMode", UiPreferences.ExperienceModeSimple));
            prefs.OnboardingDismissed = GetBool(d, "onboardingDismissed", false);
            prefs.OnboardingDismissedCpuKey = GetString(d, "onboardingDismissedCpuKey", string.Empty);
            prefs.IgnoreThermalPptCapOnApply = GetBool(d, "ignoreThermalPptCapOnApply", false);
            return prefs;
        }

        public static UiPreferences SaveUiPreferences(string stateDir, UiPreferences prefs)
        {
            UiPreferences normalized = new UiPreferences();
            if (prefs != null)
            {
                normalized.MinimizeToTray = prefs.MinimizeToTray;
                normalized.CloseAction = NormalizeCloseAction(prefs.CloseAction);
                normalized.ExperienceMode = NormalizeExperienceMode(prefs.ExperienceMode);
                normalized.OnboardingDismissed = prefs.OnboardingDismissed;
                normalized.OnboardingDismissedCpuKey = (prefs.OnboardingDismissedCpuKey ?? string.Empty).Trim();
                normalized.IgnoreThermalPptCapOnApply = prefs.IgnoreThermalPptCapOnApply;
            }

            if (!string.IsNullOrEmpty(stateDir))
            {
                Dictionary<string, object> data = new Dictionary<string, object>();
                data["schemaVersion"] = 2;
                data["minimizeToTray"] = normalized.MinimizeToTray;
                data["closeAction"] = normalized.CloseAction;
                data["experienceMode"] = normalized.ExperienceMode;
                data["onboardingDismissed"] = normalized.OnboardingDismissed;
                if (!string.IsNullOrEmpty(normalized.OnboardingDismissedCpuKey))
                {
                    data["onboardingDismissedCpuKey"] = normalized.OnboardingDismissedCpuKey;
                }
                data["ignoreThermalPptCapOnApply"] = normalized.IgnoreThermalPptCapOnApply;
                data["updatedUtc"] = DateTime.UtcNow.ToString("O", CultureInfo.InvariantCulture);
                string json = CreateSerializer().Serialize(data);
                WriteTextAtomic(Path.Combine(stateDir, "ui_preferences.json"), json);
            }
            return normalized;
        }

        private static readonly Regex ThermalBypassCommentRegex = new Regex(
            @"(?m)^[ \t]*#\s*Undervolty:\s*ThermalPptCap=[^\r\n]*(?:\r?\n)?",
            RegexOptions.IgnoreCase | RegexOptions.Compiled);

        private static readonly Regex SetPboLineRegex = new Regex(
            @"(?m)^([ \t]*&\s+\$smuCtl\s+set-pbo\b)([^\r\n]*)(?=\r?$)",
            RegexOptions.IgnoreCase | RegexOptions.Compiled);

        private static readonly Regex PptArgRegex = new Regex(
            @"(?:--ppt|-Ppt)\s+\d+",
            RegexOptions.IgnoreCase | RegexOptions.Compiled);

        public static string RewriteApplyScriptForThermalPptPreference(
            string scriptContent,
            bool ignoreThermalPptCap,
            int thermalPptCapW)
        {
            if (string.IsNullOrEmpty(scriptContent))
            {
                return scriptContent ?? string.Empty;
            }

            string newline = scriptContent.IndexOf("\r\n", StringComparison.Ordinal) >= 0 ? "\r\n" : "\n";
            string cleaned = ThermalBypassCommentRegex.Replace(scriptContent, string.Empty);

            return SetPboLineRegex.Replace(cleaned, delegate(Match m)
            {
                string prefix = m.Groups[1].Value;
                string argsPart = m.Groups[2].Value ?? string.Empty;

                if (ignoreThermalPptCap)
                {
                    string stripped = PptArgRegex.Replace(argsPart, string.Empty);
                    stripped = Regex.Replace(stripped, @"[ \t]{2,}", " ").Trim();
                    string marker = string.Format(
                        CultureInfo.InvariantCulture,
                        "# Undervolty: ThermalPptCap={0}W bypassed (Auto Motherboard PPT)",
                        thermalPptCapW > 0 ? thermalPptCapW : 0);
                    if (string.IsNullOrEmpty(stripped))
                    {
                        return marker;
                    }
                    return marker + newline + prefix + " " + stripped;
                }
                else
                {
                    if (thermalPptCapW > 0 && !PptArgRegex.IsMatch(argsPart))
                    {
                        string trimmedArgs = argsPart.Trim();
                        string pptArg = string.Format(CultureInfo.InvariantCulture, "--ppt {0}", thermalPptCapW);
                        if (string.IsNullOrEmpty(trimmedArgs))
                        {
                            return prefix + " " + pptArg;
                        }
                        return prefix + " " + pptArg + " " + trimmedArgs;
                    }
                    return m.Value;
                }
            });
        }

        public static bool SyncApplyScriptThermalPptPreference(
            string reportsDir,
            bool ignoreThermalPptCap,
            int thermalPptCapW,
            out string errorMsg)
        {
            errorMsg = string.Empty;
            if (string.IsNullOrEmpty(reportsDir))
            {
                return true;
            }
            string applyPath = Path.Combine(reportsDir, "Apply-FinalOverclock.ps1");
            if (!File.Exists(applyPath))
            {
                return true;
            }
            try
            {
                string raw = ReadTextShared(applyPath);
                if (raw == null)
                {
                    return true;
                }
                string updated = RewriteApplyScriptForThermalPptPreference(raw, ignoreThermalPptCap, thermalPptCapW);
                if (!string.Equals(raw, updated, StringComparison.Ordinal))
                {
                    WriteTextAtomic(applyPath, updated);
                }
                return true;
            }
            catch (Exception ex)
            {
                errorMsg = "Failed to update Apply-FinalOverclock.ps1: " + ex.Message;
                return false;
            }
        }

        private static bool IsPathUnderTemp(string path)
        {
            if (string.IsNullOrEmpty(path)) return false;
            try
            {
                string norm = Path.GetFullPath(path).TrimEnd('\\', '/');
                string tmp = Path.GetFullPath(Path.GetTempPath()).TrimEnd('\\', '/');
                return norm.StartsWith(tmp, StringComparison.OrdinalIgnoreCase);
            }
            catch
            {
                return false;
            }
        }

        public static bool SetIgnoreThermalPptCapAndApply(
            AppSnapshot snap,
            bool ignoreThermalPptCap,
            bool applyLiveToSilicon,
            out string errorMsg)
        {
            errorMsg = string.Empty;
            if (snap == null)
            {
                errorMsg = "No snapshot available.";
                return false;
            }
            int capW = 0;
            if (snap.AdvisorReport != null && snap.AdvisorReport.ThermalPptCapW > 0)
            {
                capW = snap.AdvisorReport.ThermalPptCapW;
            }
            else if (snap.State != null && snap.State.PboEnvelope != null)
            {
                HardwareAdvisor.TryParseThermalSteppedPptW(snap.State.PboEnvelope.Mode, snap.State.PboEnvelope.Ppt, out capW);
            }
            int effMaxTempC = (snap.State != null && snap.State.Hardware != null && snap.State.Hardware.EffectiveMaxTempC > 0.0)
                ? (int)Math.Round(snap.State.Hardware.EffectiveMaxTempC)
                : 92;
            bool isDualCcd = (snap.State != null && snap.State.Hardware != null && snap.State.Hardware.Ccds >= 2);

            return SetIgnoreThermalPptCapAndApply(
                snap.RepoRoot,
                snap.StateDir,
                snap.ReportsDir,
                ignoreThermalPptCap,
                capW,
                effMaxTempC,
                isDualCcd,
                applyLiveToSilicon,
                out errorMsg);
        }

        public static bool SetIgnoreThermalPptCapAndApply(
            string repoRoot,
            string stateDir,
            string reportsDir,
            bool ignoreThermalPptCap,
            int thermalPptCapW,
            int effMaxTempC,
            bool isDualCcd,
            bool applyLiveToSilicon,
            out string errorMsg)
        {
            errorMsg = string.Empty;
            try
            {
                UiPreferences prefs = LoadUiPreferences(stateDir);
                prefs.IgnoreThermalPptCapOnApply = ignoreThermalPptCap;
                SaveUiPreferences(stateDir, prefs);

                if (!SyncApplyScriptThermalPptPreference(reportsDir, ignoreThermalPptCap, thermalPptCapW, out errorMsg))
                {
                    return false;
                }

                if (!applyLiveToSilicon)
                {
                    return true;
                }

                string smuExe = Path.Combine(repoRoot ?? string.Empty, "bin", "SmuCtl", "SmuCtl.exe");
                string applyScript = string.IsNullOrEmpty(reportsDir) ? string.Empty : Path.Combine(reportsDir, "Apply-FinalOverclock.ps1");
                int clampedTctl = Math.Max(70, Math.Min(95, effMaxTempC > 0 ? effMaxTempC : 92));
                int fallbackRestorePpt = isDualCcd ? 250 : 180;
                bool allowProgramDataSync = !IsPathUnderTemp(reportsDir);

                string psScript = BuildElevatedThermalPptSyncCommand(
                    smuExe,
                    applyScript,
                    ignoreThermalPptCap,
                    thermalPptCapW,
                    clampedTctl,
                    fallbackRestorePpt,
                    allowProgramDataSync);

                return RunElevatedEncodedPowerShell(repoRoot, psScript, true, out errorMsg);
            }
            catch (Exception ex)
            {
                errorMsg = ex.Message;
                return false;
            }
        }

        public static bool ApplyCurveToSilicon(
            AppSnapshot snap,
            int safetyAddCo,
            string coreAdjustMap,
            bool reArmBoot,
            out string errorMsg)
        {
            errorMsg = string.Empty;
            if (snap == null)
            {
                errorMsg = "No snapshot available.";
                return false;
            }

            UiPreferences prefs = LoadUiPreferences(snap.StateDir);
            int capW = 0;
            bool hasThermalCap = snap.State != null && snap.State.PboEnvelope != null &&
                HardwareAdvisor.TryParseThermalSteppedPptW(snap.State.PboEnvelope.Mode, snap.State.PboEnvelope.Ppt, out capW);
            bool bypassThermalPpt = prefs.IgnoreThermalPptCapOnApply && hasThermalCap;

            int clampedSafety = ClampSafetyMargin(safetyAddCo);
            StringBuilder bootArgs = new StringBuilder();
            bootArgs.AppendFormat(CultureInfo.InvariantCulture, "-SetSafetyMargin {0}", clampedSafety);
            if (!string.IsNullOrEmpty(coreAdjustMap))
            {
                bootArgs.AppendFormat(CultureInfo.InvariantCulture, " -CoreAdjustMap \"{0}\"", coreAdjustMap);
            }
            if (reArmBoot)
            {
                bootArgs.Append(" -ReArmBoot");
            }

            if (!bypassThermalPpt)
            {
                return LaunchElevatedBootOverclock(snap.RepoRoot, bootArgs.ToString(), true, out errorMsg);
            }

            string installScript = Path.Combine(snap.RepoRoot ?? string.Empty, "scripts", "Install-BootOverclock.ps1");
            if (!File.Exists(installScript))
            {
                errorMsg = "Install-BootOverclock.ps1 was not found in scripts\\.";
                return false;
            }

            string smuExe = Path.Combine(snap.RepoRoot ?? string.Empty, "bin", "SmuCtl", "SmuCtl.exe");
            string applyScript = Path.Combine(snap.ReportsDir ?? string.Empty, "Apply-FinalOverclock.ps1");
            int effTctl = (snap.State.Hardware != null && snap.State.Hardware.EffectiveMaxTempC > 0.0)
                ? Math.Max(70, Math.Min(95, (int)Math.Round(snap.State.Hardware.EffectiveMaxTempC)))
                : 92;
            int fallbackRestorePpt = (snap.State.Hardware != null && snap.State.Hardware.Ccds >= 2) ? 250 : 180;
            bool allowProgramDataSync = !IsPathUnderTemp(snap.ReportsDir);

            string installEsc = installScript.Replace("'", "''");
            string applyEsc = applyScript.Replace("'", "''");
            string mapEsc = (coreAdjustMap ?? string.Empty).Replace("'", "''");

            StringBuilder sb = new StringBuilder();
            sb.AppendLine("$ErrorActionPreference = 'Stop'");
            sb.AppendFormat(CultureInfo.InvariantCulture, "$instParams = @{{ SetSafetyMargin = {0}; NoLiveApply = $true }}\n", clampedSafety);
            if (!string.IsNullOrEmpty(coreAdjustMap))
            {
                sb.AppendFormat(CultureInfo.InvariantCulture, "$instParams['CoreAdjustMap'] = '{0}'\n", mapEsc);
            }
            if (reArmBoot)
            {
                sb.AppendLine("$instParams['ReArmBoot'] = $true");
            }
            sb.AppendFormat(CultureInfo.InvariantCulture, "& '{0}' @instParams | Out-Null\n", installEsc);
            sb.AppendFormat(CultureInfo.InvariantCulture, "if (Test-Path -Path '{0}') {{\n", applyEsc);
            sb.AppendFormat(CultureInfo.InvariantCulture, "  $raw = Get-Content -Path '{0}' -Raw\n", applyEsc);
            sb.AppendLine("  $raw = [regex]::Replace($raw, '(?m)^[ \\t]*#\\s*Undervolty:\\s*ThermalPptCap=[^\\r\\n]*(?:\\r?\\n)?', '')");
            sb.AppendFormat(
                CultureInfo.InvariantCulture,
                "  $raw = [regex]::Replace($raw, '(?m)^([ \\t]*&\\s+\\$smuCtl\\s+set-pbo\\b)([^\\r\\n]*)(?=\\r?$)', {{ param($m) $a = ([regex]::Replace($m.Groups[2].Value, '(?:--ppt|-Ppt)\\s+\\d+', '', 'IgnoreCase') -replace '[ \\t]{{2,}}', ' ').Trim(); \"# Undervolty: ThermalPptCap={0}W bypassed (Auto Motherboard PPT)`r`n\" + $(if ($a) {{ $m.Groups[1].Value + ' ' + $a }} else {{ '' }}) }})\n",
                capW);
            sb.AppendFormat(CultureInfo.InvariantCulture, "  Set-Content -Path '{0}' -Value $raw -Encoding utf8NoBOM\n", applyEsc);
            sb.AppendLine("}");
            sb.AppendLine(BuildElevatedThermalPptSyncCommand(
                smuExe,
                applyScript,
                true,
                capW,
                effTctl,
                fallbackRestorePpt,
                allowProgramDataSync));

            return RunElevatedEncodedPowerShell(snap.RepoRoot, sb.ToString(), true, out errorMsg);
        }

        private static string BuildElevatedThermalPptSyncCommand(
            string smuExe,
            string applyScript,
            bool ignoreThermalPptCap,
            int thermalPptCapW,
            int clampedTctl,
            int fallbackRestorePpt,
            bool allowProgramDataSync)
        {
            string smuEsc = (smuExe ?? string.Empty).Replace("'", "''");
            string applyEsc = (applyScript ?? string.Empty).Replace("'", "''");

            StringBuilder sb = new StringBuilder();
            sb.AppendLine("$ErrorActionPreference = 'Stop'");
            if (allowProgramDataSync && !string.IsNullOrEmpty(applyScript))
            {
                sb.AppendFormat(CultureInfo.InvariantCulture, "if ((Test-Path -Path '{0}') -and $env:ProgramData) {{\n", applyEsc);
                sb.AppendLine("  $pdDir = Join-Path $env:ProgramData 'Undervolty'");
                sb.AppendFormat(CultureInfo.InvariantCulture, "  if (Test-Path -Path $pdDir) {{ Copy-Item -Path '{0}' -Destination (Join-Path $pdDir 'Apply-FinalOverclock.ps1') -Force -ErrorAction SilentlyContinue }}\n", applyEsc);
                sb.AppendLine("}");
            }

            if (ignoreThermalPptCap)
            {
                sb.AppendFormat(CultureInfo.InvariantCulture, "if (Test-Path -Path '{0}') {{\n", smuEsc);
                sb.AppendFormat(CultureInfo.InvariantCulture, "  $restoreW = {0}\n", fallbackRestorePpt);
                sb.AppendLine("  try {");
                sb.AppendFormat(CultureInfo.InvariantCulture, "    $info = (& '{0}' info 2>$null | Out-String) | ConvertFrom-Json\n", smuEsc);
                sb.AppendLine("    if ($null -ne $info -and $null -ne $info.pbo) {");
                sb.AppendLine("      $cfgW = 0");
                sb.AppendLine("      if ($info.pbo.PSObject.Properties['configuredPowerLimitW'] -and $null -ne $info.pbo.configuredPowerLimitW) { $cfgW = [int]$info.pbo.configuredPowerLimitW }");
                sb.AppendLine("      elseif ($info.pbo.PSObject.Properties['systemPowerLimit'] -and $null -ne $info.pbo.systemPowerLimit -and $null -ne $info.pbo.systemPowerLimit.powerLimit) { $cfgW = [int]$info.pbo.systemPowerLimit.powerLimit }");
                sb.AppendLine("      if ($cfgW -gt 1000) { $cfgW = [int][Math]::Round($cfgW / 1000.0) }");
                sb.AppendFormat(CultureInfo.InvariantCulture, "      if ($cfgW -gt {0} -and $cfgW -le 400) {{ $restoreW = $cfgW }}\n", thermalPptCapW);
                sb.AppendLine("    }");
                sb.AppendLine("  } catch {}");
                sb.AppendFormat(CultureInfo.InvariantCulture, "  & '{0}' set-pbo --ppt $restoreW --tctl {1} | Out-Null\n", smuEsc, clampedTctl);
                sb.AppendLine("}");
            }

            if (!string.IsNullOrEmpty(applyScript))
            {
                sb.AppendFormat(CultureInfo.InvariantCulture, "if (Test-Path -Path '{0}') {{ & '{0}' | Out-Null }}\n", applyEsc);
                if (!ignoreThermalPptCap && thermalPptCapW > 0)
                {
                    sb.AppendFormat(CultureInfo.InvariantCulture, "elseif (Test-Path -Path '{0}') {{ & '{0}' set-pbo --ppt {1} --tctl {2} | Out-Null }}\n", smuEsc, thermalPptCapW, clampedTctl);
                }
            }
            else if (!ignoreThermalPptCap && thermalPptCapW > 0)
            {
                sb.AppendFormat(CultureInfo.InvariantCulture, "if (Test-Path -Path '{0}') {{ & '{0}' set-pbo --ppt {1} --tctl {2} | Out-Null }}\n", smuEsc, thermalPptCapW, clampedTctl);
            }
            return sb.ToString();
        }

        private static bool RunElevatedEncodedPowerShell(string repoRoot, string scriptBody, bool waitForExit, out string errorMsg)
        {
            return RunElevatedEncodedPowerShell(repoRoot, scriptBody, waitForExit, 30000, out errorMsg);
        }

        private static bool RunElevatedEncodedPowerShell(string repoRoot, string scriptBody, bool waitForExit, int timeoutMs, out string errorMsg)
        {
            errorMsg = string.Empty;
            try
            {
                string encoded = Convert.ToBase64String(Encoding.Unicode.GetBytes(scriptBody ?? string.Empty));
                string foundPwsh;
                bool needsBootstrap = !TryFindInstalledPwshExecutable(out foundPwsh);
                ProcessStartInfo psi = new ProcessStartInfo();
                if (!ConfigurePwshOrBootstrapStartInfo(psi, repoRoot, string.Empty, encoded, false, true, out errorMsg))
                {
                    return false;
                }
                psi.WorkingDirectory = string.IsNullOrEmpty(repoRoot) ? Environment.CurrentDirectory : repoRoot;
                psi.UseShellExecute = true;
                psi.Verb = "runas";

                int effectiveTimeout = needsBootstrap ? Math.Max(180000, timeoutMs) : (timeoutMs > 0 ? timeoutMs : 30000);
                using (Process p = Process.Start(psi))
                {
                    if (p != null && waitForExit)
                    {
                        p.WaitForExit(effectiveTimeout);
                        if (p.HasExited && p.ExitCode != 0)
                        {
                            errorMsg = string.Format(CultureInfo.InvariantCulture, "Elevated action exited with code {0}.", p.ExitCode);
                            return false;
                        }
                    }
                }
                return true;
            }
            catch (System.ComponentModel.Win32Exception wex)
            {
                errorMsg = wex.NativeErrorCode == 1223 ? "Elevation was cancelled by user." : wex.Message;
                return false;
            }
            catch (Exception ex)
            {
                errorMsg = ex.Message;
                return false;
            }
        }

        public static List<SavedProfileEntry> LoadSavedProfiles(string profilesDir, CpuIdentity liveCpu)
        {
            List<SavedProfileEntry> list = new List<SavedProfileEntry>();
            if (string.IsNullOrEmpty(profilesDir) || !Directory.Exists(profilesDir))
            {
                return list;
            }

            try
            {
                string[] files = Directory.GetFiles(profilesDir, "*.json", SearchOption.TopDirectoryOnly);
                for (int i = 0; i < files.Length; i++)
                {
                    string file = files[i];
                    string fname = Path.GetFileName(file);
                    if (string.IsNullOrEmpty(fname) || fname.IndexOf(".tmp.", StringComparison.OrdinalIgnoreCase) >= 0)
                    {
                        continue;
                    }
                    IDictionary<string, object> d = ParseJsonObject(ReadTextShared(file));
                    if (d == null) continue;

                    SavedProfileEntry entry = ParseSavedProfileDict(d, file, liveCpu);
                    if (entry != null)
                    {
                        list.Add(entry);
                    }
                }
            }
            catch
            {
            }

            list.Sort(delegate(SavedProfileEntry a, SavedProfileEntry b)
            {
                DateTime ta;
                DateTime tb;
                bool ha = TryParseUtcTimestamp(a.SavedUtc, out ta);
                bool hb = TryParseUtcTimestamp(b.SavedUtc, out tb);
                if (ha && hb)
                {
                    int cmp = tb.CompareTo(ta);
                    if (cmp != 0) return cmp;
                }
                else if (hb) return 1;
                else if (ha) return -1;
                return string.Compare(a.Name, b.Name, StringComparison.OrdinalIgnoreCase);
            });

            return list;
        }

        private static SavedProfileEntry ParseSavedProfileDict(IDictionary<string, object> d, string filePath, CpuIdentity liveCpu)
        {
            if (d == null) return null;
            IDictionary<string, object> rawState = GetDict(d, "state");
            string id = GetString(d, "id", string.Empty);
            if (string.IsNullOrEmpty(id) && !string.IsNullOrEmpty(filePath))
            {
                id = SanitizeProfileSlug(Path.GetFileNameWithoutExtension(filePath));
            }
            if (!IsValidProfileSlug(id))
            {
                id = SanitizeProfileSlug(id);
            }

            SavedProfileEntry p = new SavedProfileEntry();
            p.SchemaVersion = GetInt(d, "schemaVersion", 1);
            p.Id = id;
            p.Name = GetString(d, "name", id);
            p.Notes = GetString(d, "notes", string.Empty);
            double bclk = GetDouble(d, "bclkMhz", 100.0);
            p.BclkMhz = (bclk >= 95.0 && bclk <= 120.0) ? Math.Round(bclk, 2) : 100.0;
            p.SavedUtc = GetString(d, "savedUtc", string.Empty);
            p.CloudSyncedUtc = GetString(d, "cloudSyncedUtc", string.Empty);
            p.CpuName = GetString(d, "cpuName", string.Empty);
            p.Cpuid = GetString(d, "cpuid", string.Empty);
            p.PhysicalCores = GetInt(d, "physicalCores", 0);
            p.Ccds = Math.Max(1, GetInt(d, "ccds", 1));
            p.IsX3d = GetBool(d, "isX3d", p.CpuName.IndexOf("X3D", StringComparison.OrdinalIgnoreCase) >= 0);
            p.SiliconVector = GetString(d, "siliconVector", string.Empty);
            p.TuningProfile = GetString(d, "tuningProfile", "Custom");
            p.AvgCo = GetDouble(d, "avgCo", 0.0);
            p.MinCo = GetInt(d, "minCo", 0);
            p.MaxCo = GetInt(d, "maxCo", 0);
            p.CoSummary = GetString(d, "coSummary", string.Empty);
            p.PboMode = GetString(d, "pboMode", "BIOS_Current");
            p.PboPpt = GetNullableInt(d, "pboPpt");
            p.PboTdc = GetNullableInt(d, "pboTdc");
            p.PboEdc = GetNullableInt(d, "pboEdc");
            p.FmaxMhz = GetNullableInt(d, "fmaxMhz");
            p.AllCoreOpsPerSec = GetNullableDouble(d, "allCoreOpsPerSec");
            p.YcMultiSec = GetNullableDouble(d, "ycMultiSec");
            p.PeakTempC = GetNullableDouble(d, "peakTempC");
            p.LotteryTier = GetString(d, "lotteryTier", string.Empty);
            p.LotteryPercentile = GetNullableInt(d, "lotteryPercentile");
            p.FilePath = filePath ?? string.Empty;
            p.RawState = rawState;

            if (string.IsNullOrEmpty(p.CpuName) && rawState != null)
            {
                IDictionary<string, object> hw = GetDict(rawState, "hardware");
                if (hw != null)
                {
                    p.CpuName = GetString(hw, "cpuName", "AMD Ryzen AM5");
                    if (string.IsNullOrEmpty(p.Cpuid)) p.Cpuid = GetString(hw, "cpuid", string.Empty);
                    if (p.PhysicalCores <= 0) p.PhysicalCores = GetInt(hw, "physicalCores", 0);
                }
            }

            HardwareInfo hwInfo = new HardwareInfo
            {
                CpuName = p.CpuName,
                Cpuid = p.Cpuid,
                PhysicalCores = p.PhysicalCores
            };
            CpuMatchResult match = CompareCpuIdentity(hwInfo, liveCpu);
            p.MatchesLiveCpu = match.Matches;
            p.CpuMatchReason = match.Reason;
            return p;
        }

        private static void MarkActiveSavedProfile(AppSnapshot snap)
        {
            if (snap == null || !snap.State.HasState || snap.SavedProfiles == null || snap.SavedProfiles.Count == 0)
            {
                return;
            }
            for (int i = 0; i < snap.SavedProfiles.Count; i++)
            {
                snap.SavedProfiles[i].IsActiveMatch = false;
            }

            SavedProfileEntry matched = null;
            if (!string.IsNullOrEmpty(snap.State.ActiveProfileId))
            {
                for (int i = 0; i < snap.SavedProfiles.Count; i++)
                {
                    SavedProfileEntry p = snap.SavedProfiles[i];
                    if (string.Equals(p.Id, snap.State.ActiveProfileId, StringComparison.OrdinalIgnoreCase) && p.MatchesLiveCpu)
                    {
                        matched = p;
                        break;
                    }
                }
            }

            if (matched == null && !string.IsNullOrEmpty(snap.State.CoSummary))
            {
                for (int i = 0; i < snap.SavedProfiles.Count; i++)
                {
                    SavedProfileEntry p = snap.SavedProfiles[i];
                    if (p.MatchesLiveCpu &&
                        string.Equals(p.CoSummary, snap.State.CoSummary, StringComparison.Ordinal) &&
                        string.Equals(p.TuningProfile, snap.State.ProfileName, StringComparison.OrdinalIgnoreCase))
                    {
                        matched = p;
                        break;
                    }
                }
            }

            if (matched == null && !string.IsNullOrEmpty(snap.State.CoSummary))
            {
                for (int i = 0; i < snap.SavedProfiles.Count; i++)
                {
                    SavedProfileEntry p = snap.SavedProfiles[i];
                    if (p.MatchesLiveCpu && string.Equals(p.CoSummary, snap.State.CoSummary, StringComparison.Ordinal))
                    {
                        matched = p;
                        break;
                    }
                }
            }

            if (matched != null)
            {
                matched.IsActiveMatch = true;
                snap.ActiveSavedProfileId = matched.Id;
                snap.ActiveSavedProfileName = matched.Name;
                snap.ActiveSavedProfileBclk = matched.BclkMhz;
            }
        }

        private static Dictionary<string, object> BuildSavedProfileDocument(
            IDictionary<string, object> rawState,
            string id,
            string name,
            string notes,
            double bclkMhz,
            string savedUtc,
            string cloudSyncedUtc)
        {
            IDictionary<string, object> hw = GetDict(rawState, "hardware");
            IDictionary<string, object> pbo = GetDict(rawState, "pboEnvelope");
            IDictionary<string, object> fb = GetDict(rawState, "finalBench");
            IDictionary<string, object> sl = GetDict(rawState, "siliconLottery");
            IDictionary<string, object> coresDict = GetDict(rawState, "cores");

            string cpuName = hw != null ? NormalizeWhitespace(GetString(hw, "cpuName", "AMD Ryzen AM5")) : "AMD Ryzen AM5";
            string cpuid = hw != null ? GetString(hw, "cpuid", string.Empty).Trim() : string.Empty;
            int physCores = hw != null ? GetInt(hw, "physicalCores", 0) : 0;
            if (physCores <= 0 && coresDict != null) physCores = coresDict.Count;
            int ccds = hw != null ? GetInt(hw, "ccds", 0) : 0;
            bool isX3d = hw != null
                ? GetBool(hw, "isX3d", cpuName.IndexOf("X3D", StringComparison.OrdinalIgnoreCase) >= 0)
                : (cpuName.IndexOf("X3D", StringComparison.OrdinalIgnoreCase) >= 0);
            int coMax = hw != null ? GetInt(hw, "coMax", 5) : 5;
            int safetyBuf = GetInt(rawState, "safetyBufferCo", 2);
            int userSafetyAdd = ClampSafetyMargin(GetInt(rawState, "userSafetyAddCo", 0));

            List<CoreRecord> coreList = new List<CoreRecord>();
            HashSet<int> ccdSet = new HashSet<int>();
            if (coresDict != null)
            {
                for (int i = 0; i < physCores; i++)
                {
                    IDictionary<string, object> cd = GetDict(coresDict, i.ToString(CultureInfo.InvariantCulture));
                    if (cd == null) continue;
                    CoreRecord cr = new CoreRecord();
                    cr.LogicalCore = i;
                    cr.Ccd = GetInt(cd, "ccd", 0);
                    cr.PhysicalSlot = GetInt(cd, "physicalSlot", i);
                    cr.CppcPerfRank = GetInt(cd, "cppcPerfRank", 0);
                    ccdSet.Add(cr.Ccd);

                    int? discVal = GetNullableInt(cd, "discoveredFinalCo");
                    int? finRec = GetNullableInt(cd, "finalRecommendedCo");
                    int? combVal = GetNullableInt(cd, "combinedLimit");
                    int? deepVal = GetNullableInt(cd, "deepIsolatedLimit");
                    int userAdj = ClampCoreAdjust(GetInt(cd, "userAdjustCo", 0));

                    int discovered;
                    if (discVal.HasValue) discovered = discVal.Value;
                    else if (finRec.HasValue) discovered = finRec.Value;
                    else if (combVal.HasValue) discovered = Math.Min(coMax, combVal.Value + safetyBuf);
                    else if (deepVal.HasValue) discovered = Math.Min(coMax, deepVal.Value + safetyBuf);
                    else discovered = 0;

                    cr.DiscoveredFinalCo = discovered;
                    cr.UserAdjustCo = userAdj;
                    cr.FinalRecommendedCo = ResolveEffectiveCo(discovered, userSafetyAdd, userAdj);
                    coreList.Add(cr);
                }
            }

            if (ccds <= 0) ccds = Math.Max(1, ccdSet.Count);
            if (physCores <= 0) physCores = coreList.Count;

            double sumCo = 0.0;
            int minCo = 0;
            int maxCo = 0;
            if (coreList.Count > 0)
            {
                minCo = coreList[0].FinalRecommendedCo;
                maxCo = coreList[0].FinalRecommendedCo;
                for (int i = 0; i < coreList.Count; i++)
                {
                    int v = coreList[i].FinalRecommendedCo;
                    sumCo += v;
                    if (v < minCo) minCo = v;
                    if (v > maxCo) maxCo = v;
                }
            }
            double avgCo = coreList.Count > 0 ? Math.Round(sumCo / coreList.Count, 2) : 0.0;

            string pboMode = pbo != null ? GetString(pbo, "selectedName", GetString(pbo, "mode", GetString(pbo, "name", "BIOS_Current"))) : "BIOS_Current";
            int? pboPpt = pbo != null ? GetNullableInt(pbo, "ppt") : null;
            int? pboTdc = pbo != null ? GetNullableInt(pbo, "tdc") : null;
            int? pboEdc = pbo != null ? GetNullableInt(pbo, "edc") : null;
            int? fmaxMhz = pbo != null ? GetNullableInt(pbo, "fmaxMhz") : null;
            if (!fmaxMhz.HasValue && hw != null)
            {
                fmaxMhz = GetNullableInt(hw, "initialFmaxMhz");
            }

            double? allCoreOps = null;
            double? ycMultiSec = null;
            double? peakTempC = null;
            if (fb != null)
            {
                IDictionary<string, object> acb = GetDict(fb, "allCoreBench");
                if (acb != null)
                {
                    double? o = GetNullableDouble(acb, "totalScoreOpsPerSec");
                    if (o.HasValue && o.Value > 0.0) allCoreOps = Math.Round(o.Value, 3);
                    double? t = GetNullableDouble(acb, "peakTempC");
                    if (t.HasValue && t.Value > 0.0) peakTempC = Math.Round(t.Value, 2);
                }
                IDictionary<string, object> ycm = GetDict(fb, "ycruncherMulti");
                if (ycm != null)
                {
                    double? s = GetNullableDouble(ycm, "computeTimeSec");
                    if (s.HasValue && s.Value > 0.0) ycMultiSec = Math.Round(s.Value, 3);
                    double? t = GetNullableDouble(ycm, "peakTempC");
                    if (t.HasValue && t.Value > 0.0) peakTempC = Math.Round(t.Value, 2);
                }
            }

            string lotteryTier = sl != null ? GetString(sl, "tier", string.Empty) : string.Empty;
            double? lotteryPctDbl = sl != null ? GetNullableDouble(sl, "percentile") : null;
            int? lotteryPercentile = lotteryPctDbl.HasValue ? (int?)Math.Max(1, Math.Min(99, (int)Math.Round(lotteryPctDbl.Value))) : null;

            double cleanBclk = (bclkMhz >= 95.0 && bclkMhz <= 120.0) ? Math.Round(bclkMhz, 2) : 100.0;
            string cleanName = (name ?? string.Empty).Trim();
            if (cleanName.Length > 100) cleanName = cleanName.Substring(0, 100).Trim();
            if (string.IsNullOrEmpty(cleanName)) cleanName = id;
            string cleanNotes = (notes ?? string.Empty).Trim();
            if (cleanNotes.Length > 300) cleanNotes = cleanNotes.Substring(0, 300).Trim();

            Dictionary<string, object> doc = new Dictionary<string, object>();
            doc["schemaVersion"] = 1;
            doc["id"] = id;
            doc["name"] = cleanName;
            doc["notes"] = cleanNotes;
            doc["bclkMhz"] = cleanBclk;
            doc["savedUtc"] = string.IsNullOrEmpty(savedUtc) ? DateTime.UtcNow.ToString("O", CultureInfo.InvariantCulture) : savedUtc;
            doc["cloudSyncedUtc"] = cloudSyncedUtc ?? string.Empty;
            doc["cpuName"] = cpuName;
            doc["cpuid"] = cpuid;
            doc["physicalCores"] = physCores;
            doc["ccds"] = ccds;
            doc["isX3d"] = isX3d;
            doc["siliconVector"] = BuildSiliconVectorFromCores(coreList);
            doc["tuningProfile"] = GetString(rawState, "profileName", "Custom");
            doc["avgCo"] = avgCo;
            doc["minCo"] = minCo;
            doc["maxCo"] = maxCo;
            doc["coSummary"] = BuildCoSummaryFromCores(coreList);
            doc["pboMode"] = pboMode;
            doc["pboPpt"] = pboPpt.HasValue ? (object)pboPpt.Value : null;
            doc["pboTdc"] = pboTdc.HasValue ? (object)pboTdc.Value : null;
            doc["pboEdc"] = pboEdc.HasValue ? (object)pboEdc.Value : null;
            doc["fmaxMhz"] = fmaxMhz.HasValue ? (object)fmaxMhz.Value : null;
            doc["allCoreOpsPerSec"] = allCoreOps.HasValue ? (object)allCoreOps.Value : null;
            doc["ycMultiSec"] = ycMultiSec.HasValue ? (object)ycMultiSec.Value : null;
            doc["peakTempC"] = peakTempC.HasValue ? (object)peakTempC.Value : null;
            doc["lotteryTier"] = lotteryTier;
            doc["lotteryPercentile"] = lotteryPercentile.HasValue ? (object)lotteryPercentile.Value : null;
            doc["state"] = rawState;
            return doc;
        }

        public static SavedProfileEntry SaveCurrentAsNamedProfile(
            string stateDir,
            string profilesDir,
            string name,
            string notes,
            double bclkMhz,
            string slugOverride,
            out string errorMsg)
        {
            errorMsg = string.Empty;
            string statePath = Path.Combine(stateDir, "state.json");
            IDictionary<string, object> rawState = ParseJsonObject(ReadTextShared(statePath));
            if (rawState == null)
            {
                errorMsg = "No active state.json found to save as a named profile.";
                return null;
            }
            string rawStatus = GetString(rawState, "status", string.Empty);
            if (!string.Equals(rawStatus, "COMPLETED", StringComparison.OrdinalIgnoreCase))
            {
                errorMsg = string.Format(
                    CultureInfo.InvariantCulture,
                    "Cannot save profile: current run status is '{0}' (only COMPLETED runs with verified CO values can be saved).",
                    string.IsNullOrEmpty(rawStatus) ? "UNKNOWN" : rawStatus);
                return null;
            }
            IDictionary<string, object> coresDict = GetDict(rawState, "cores");
            if (coresDict == null || coresDict.Count == 0)
            {
                errorMsg = "Active state.json has no per-core Curve Optimizer data to save.";
                return null;
            }

            string slug = SanitizeProfileSlug(string.IsNullOrEmpty(slugOverride) ? name : slugOverride);
            string targetPath = ResolveSafeProfilePath(profilesDir, slug);
            if (string.IsNullOrEmpty(targetPath))
            {
                errorMsg = "Invalid profile name/slug.";
                return null;
            }

            // Always reset cloudSyncedUtc on local overwrite until explicitly synced to Cloud Vault
            Dictionary<string, object> doc = BuildSavedProfileDocument(
                rawState,
                slug,
                name,
                notes,
                bclkMhz,
                DateTime.UtcNow.ToString("O", CultureInfo.InvariantCulture),
                string.Empty);

            try
            {
                WriteTextAtomic(targetPath, CreateSerializer().Serialize(doc));
                return ParseSavedProfileDict(doc, targetPath, GetLiveCpuIdentity());
            }
            catch (Exception ex)
            {
                errorMsg = "Failed to save profile: " + ex.Message;
                return null;
            }
        }

        public static bool ActivateSavedProfile(
            string repoRoot,
            string stateDir,
            string profilesDir,
            string profileId,
            int addSafetyMargin,
            bool forceCpuMismatch,
            CpuIdentity liveCpu,
            out string errorMsg)
        {
            return ActivateSavedProfile(repoRoot, stateDir, profilesDir, profileId, addSafetyMargin, forceCpuMismatch, liveCpu, true, out errorMsg);
        }

        public static bool ActivateSavedProfile(
            string repoRoot,
            string stateDir,
            string profilesDir,
            string profileId,
            int addSafetyMargin,
            bool forceCpuMismatch,
            CpuIdentity liveCpu,
            bool invokePowerShellSync,
            out string errorMsg)
        {
            errorMsg = string.Empty;
            if (!IsValidProfileSlug(profileId))
            {
                errorMsg = "Invalid profile identifier.";
                return false;
            }

            string profilePath = ResolveSafeProfilePath(profilesDir, profileId);
            if (string.IsNullOrEmpty(profilePath) || !File.Exists(profilePath))
            {
                errorMsg = "Saved profile file was not found.";
                return false;
            }

            IDictionary<string, object> profileDoc = ParseJsonObject(ReadTextShared(profilePath));
            if (profileDoc == null)
            {
                errorMsg = "Saved profile JSON could not be parsed.";
                return false;
            }

            IDictionary<string, object> rawState = GetDict(profileDoc, "state");
            IDictionary<string, object> rawCoresCheck = rawState != null ? GetDict(rawState, "cores") : null;
            if (rawState == null || rawCoresCheck == null || rawCoresCheck.Count == 0)
            {
                errorMsg = "Saved profile does not contain a valid state core map.";
                return false;
            }
            string embStatus = GetString(rawState, "status", string.Empty);
            if (embStatus.StartsWith("ABORTED", StringComparison.OrdinalIgnoreCase))
            {
                errorMsg = string.Format(CultureInfo.InvariantCulture, "Refusing to activate aborted profile (status='{0}').", embStatus);
                return false;
            }
            bool embHasVerified = false;
            foreach (KeyValuePair<string, object> kvCheck in rawCoresCheck)
            {
                IDictionary<string, object> cdCheck = kvCheck.Value as IDictionary<string, object>;
                if (cdCheck == null) continue;
                if (GetNullableInt(cdCheck, "discoveredFinalCo").HasValue ||
                    GetNullableInt(cdCheck, "finalRecommendedCo").HasValue ||
                    GetNullableInt(cdCheck, "combinedLimit").HasValue ||
                    GetNullableInt(cdCheck, "deepIsolatedLimit").HasValue)
                {
                    embHasVerified = true;
                    break;
                }
            }
            if (!embHasVerified)
            {
                errorMsg = "Refusing to activate saved profile: no verified per-core Curve Optimizer offsets found.";
                return false;
            }

            SavedProfileEntry meta = ParseSavedProfileDict(profileDoc, profilePath, liveCpu ?? GetLiveCpuIdentity());
            if (!forceCpuMismatch && meta != null && !meta.MatchesLiveCpu)
            {
                errorMsg = string.IsNullOrEmpty(meta.CpuMatchReason)
                    ? "Saved profile is for a different CPU and cannot be activated on this processor."
                    : meta.CpuMatchReason;
                return false;
            }

            int clampedMargin = Math.Max(0, Math.Min(10, addSafetyMargin));

            try
            {
                // Deep-copy state dict via serializer roundtrip before mutating
                JavaScriptSerializer ser = CreateSerializer();
                IDictionary<string, object> stateCopy = ser.DeserializeObject(ser.Serialize(rawState)) as IDictionary<string, object>;
                if (stateCopy == null)
                {
                    errorMsg = "Failed to clone profile state.";
                    return false;
                }

                int baseAdd = ClampSafetyMargin(GetInt(stateCopy, "userSafetyAddCo", 0));
                int targetMargin = ClampSafetyMargin(baseAdd + clampedMargin);
                string nowIso = DateTime.UtcNow.ToString("O", CultureInfo.InvariantCulture);

                stateCopy["status"] = "COMPLETED";
                stateCopy["userSafetyAddCo"] = targetMargin;
                stateCopy["activeProfileId"] = profileId;
                stateCopy["activeProfileName"] = meta != null ? meta.Name : profileId;
                double profBclk = meta != null ? meta.BclkMhz : 100.0;
                stateCopy["bclkMhz"] = profBclk;
                stateCopy["notes"] = meta != null ? meta.Notes : string.Empty;
                stateCopy["updatedUtc"] = nowIso;
                IDictionary<string, object> hwCopy = GetDict(stateCopy, "hardware");
                if (hwCopy != null)
                {
                    hwCopy["bclkMhz"] = profBclk;
                }
                int coMaxAct = hwCopy != null ? GetInt(hwCopy, "coMax", 5) : 5;
                int bufAct = GetInt(stateCopy, "safetyBufferCo", 2);

                IDictionary<string, object> coresDict = GetDict(stateCopy, "cores");
                if (coresDict != null)
                {
                    foreach (KeyValuePair<string, object> kv in coresDict)
                    {
                        IDictionary<string, object> cd = kv.Value as IDictionary<string, object>;
                        if (cd == null) continue;
                        int? discVal = GetNullableInt(cd, "discoveredFinalCo");
                        int? finRec = GetNullableInt(cd, "finalRecommendedCo");
                        int? combVal = GetNullableInt(cd, "combinedLimit");
                        int? deepVal = GetNullableInt(cd, "deepIsolatedLimit");
                        int discovered;
                        if (discVal.HasValue) discovered = discVal.Value;
                        else if (finRec.HasValue) discovered = finRec.Value;
                        else if (combVal.HasValue) discovered = Math.Min(coMaxAct, combVal.Value + bufAct);
                        else if (deepVal.HasValue) discovered = Math.Min(coMaxAct, deepVal.Value + bufAct);
                        else discovered = 0;
                        int userAdj = ClampCoreAdjust(GetInt(cd, "userAdjustCo", 0));
                        cd["discoveredFinalCo"] = discovered;
                        cd["userAdjustCo"] = userAdj;
                        cd["finalRecommendedCo"] = ResolveEffectiveCo(discovered, targetMargin, userAdj);
                    }
                }

                string statePath = Path.Combine(stateDir, "state.json");
                WriteTextAtomic(statePath, ser.Serialize(stateCopy));

                // Clear stale crash-hold / post-crash alert from a previous profile so tray doesn't nag after profile switch
                ClearStaleCrashHoldAfterProfileSwitch(stateDir, nowIso);

                if (invokePowerShellSync && !string.IsNullOrEmpty(repoRoot))
                {
                    TryInvokeManageProfilesLoad(repoRoot, stateDir, profileId, clampedMargin, forceCpuMismatch);
                }

                return true;
            }
            catch (Exception ex)
            {
                errorMsg = "Failed to activate profile: " + ex.Message;
                return false;
            }
        }

        private static void ClearStaleCrashHoldAfterProfileSwitch(string stateDir, string nowIso)
        {
            if (string.IsNullOrEmpty(stateDir)) return;
            try
            {
                string guardPath = Path.Combine(stateDir, "boot_apply_guard.json");
                IDictionary<string, object> g = ParseJsonObject(ReadTextShared(guardPath));
                if (g != null)
                {
                    string st = GetString(g, "status", string.Empty);
                    if (string.Equals(st, "TRIPPED", StringComparison.OrdinalIgnoreCase) ||
                        string.Equals(st, "POST_CRASH_HOLD", StringComparison.OrdinalIgnoreCase))
                    {
                        g["status"] = "CLEAR";
                        g["clearedUtc"] = nowIso;
                        g["reason"] = "Cleared after switching saved profile.";
                        WriteTextAtomic(guardPath, CreateSerializer().Serialize(g));
                    }
                }
            }
            catch
            {
            }

            try
            {
                string alertPath = Path.Combine(stateDir, "post_crash_alert.json");
                IDictionary<string, object> a = ParseJsonObject(ReadTextShared(alertPath));
                if (a != null && (GetBool(a, "active", false) || !GetBool(a, "acknowledged", false)))
                {
                    a["active"] = false;
                    a["acknowledged"] = true;
                    a["resolvedUtc"] = nowIso;
                    WriteTextAtomic(alertPath, CreateSerializer().Serialize(a));
                }
            }
            catch
            {
            }
        }

        public static void ClearLocalCloudSyncTimestampsForLiveCpu(string profilesDir, CpuIdentity liveCpu)
        {
            if (string.IsNullOrEmpty(profilesDir) || !Directory.Exists(profilesDir)) return;
            CpuIdentity targetCpu = liveCpu ?? GetLiveCpuIdentity();
            try
            {
                string[] files = Directory.GetFiles(profilesDir, "*.json", SearchOption.TopDirectoryOnly);
                JavaScriptSerializer ser = CreateSerializer();
                for (int i = 0; i < files.Length; i++)
                {
                    string file = files[i];
                    string fname = Path.GetFileName(file);
                    if (string.IsNullOrEmpty(fname) || fname.IndexOf(".tmp.", StringComparison.OrdinalIgnoreCase) >= 0) continue;

                    IDictionary<string, object> doc = ParseJsonObject(ReadTextShared(file));
                    if (doc == null) continue;
                    string syncUtc = GetString(doc, "cloudSyncedUtc", string.Empty);
                    if (string.IsNullOrEmpty(syncUtc)) continue;

                    SavedProfileEntry parsed = ParseSavedProfileDict(doc, file, targetCpu);
                    if (parsed != null && parsed.MatchesLiveCpu)
                    {
                        doc["cloudSyncedUtc"] = string.Empty;
                        WriteTextAtomic(file, ser.Serialize(doc));
                    }
                }
            }
            catch
            {
            }
        }

        private static void TryInvokeManageProfilesLoad(string repoRoot, string stateDir, string profileId, int addSafetyMargin, bool forceCpuMismatch)
        {
            if (!IsValidProfileSlug(profileId)) return;
            try
            {
                string scriptPath = Path.Combine(repoRoot, "scripts", "Manage-Profiles.ps1");
                if (!File.Exists(scriptPath)) return;

                StringBuilder args = new StringBuilder();
                args.AppendFormat(
                    CultureInfo.InvariantCulture,
                    "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File \"{0}\" -Load -Id \"{1}\" -AddSafetyMargin {2}",
                    scriptPath,
                    profileId,
                    Math.Max(0, Math.Min(10, addSafetyMargin)));

                if (forceCpuMismatch)
                {
                    args.Append(" -ForceCpuMismatch");
                }

                string runtimeRoot = ResolveRuntimeRootForStateDir(repoRoot, stateDir);
                if (!string.IsNullOrEmpty(runtimeRoot))
                {
                    args.AppendFormat(CultureInfo.InvariantCulture, " -RuntimeRootOverride \"{0}\"", runtimeRoot);
                }

                string pwshExe;
                if (!TryFindInstalledPwshExecutable(out pwshExe))
                {
                    return;
                }
                ProcessStartInfo psi = new ProcessStartInfo();
                psi.FileName = pwshExe;
                psi.Arguments = args.ToString();
                psi.WorkingDirectory = repoRoot;
                psi.UseShellExecute = false;
                psi.CreateNoWindow = true;
                psi.WindowStyle = ProcessWindowStyle.Hidden;

                using (Process p = Process.Start(psi))
                {
                    if (p != null)
                    {
                        p.WaitForExit(20000);
                    }
                }
            }
            catch
            {
            }
        }

        private static string ResolveRuntimeRootForStateDir(string repoRoot, string stateDir)
        {
            if (string.IsNullOrEmpty(stateDir)) return string.Empty;
            string trimmed = stateDir.TrimEnd('\\', '/');
            string leaf = Path.GetFileName(trimmed);
            if (string.Equals(leaf, "state", StringComparison.OrdinalIgnoreCase))
            {
                string parent = Path.GetDirectoryName(trimmed);
                if (!string.IsNullOrEmpty(parent))
                {
                    string defaultDataRoot = ResolveDataRoot(repoRoot);
                    if (!string.Equals(parent.TrimEnd('\\', '/'), defaultDataRoot.TrimEnd('\\', '/'), StringComparison.OrdinalIgnoreCase))
                    {
                        return parent.TrimEnd('\\', '/');
                    }
                }
            }
            return string.Empty;
        }

        public static bool DeleteSavedProfile(string profilesDir, string profileId, out string errorMsg)
        {
            errorMsg = string.Empty;
            string targetPath = ResolveSafeProfilePath(profilesDir, profileId);
            if (string.IsNullOrEmpty(targetPath))
            {
                errorMsg = "Invalid profile identifier.";
                return false;
            }
            if (!File.Exists(targetPath))
            {
                errorMsg = "Profile file does not exist.";
                return false;
            }
            try
            {
                File.Delete(targetPath);
                return true;
            }
            catch (Exception ex)
            {
                errorMsg = "Failed to delete profile: " + ex.Message;
                return false;
            }
        }

        public static bool ExportSavedProfile(string profilesDir, string profileId, string destinationPath, out string errorMsg)
        {
            errorMsg = string.Empty;
            string sourcePath = ResolveSafeProfilePath(profilesDir, profileId);
            if (string.IsNullOrEmpty(sourcePath) || !File.Exists(sourcePath))
            {
                errorMsg = "Saved profile not found.";
                return false;
            }
            if (string.IsNullOrEmpty(destinationPath))
            {
                errorMsg = "Destination path is required.";
                return false;
            }
            try
            {
                string raw = ReadTextShared(sourcePath);
                if (string.IsNullOrEmpty(raw))
                {
                    errorMsg = "Saved profile file is empty.";
                    return false;
                }
                WriteTextAtomic(destinationPath, raw);
                return true;
            }
            catch (Exception ex)
            {
                errorMsg = "Export failed: " + ex.Message;
                return false;
            }
        }

        public static SavedProfileEntry ImportProfileFromFileOrFolder(
            string sourcePath,
            string profilesDir,
            string customNameOverride,
            out string errorMsg)
        {
            errorMsg = string.Empty;
            if (string.IsNullOrEmpty(sourcePath))
            {
                errorMsg = "Please choose a profile file or Undervolty folder to import.";
                return null;
            }

            string resolvedFile = null;
            string folderHintName = string.Empty;

            if (Directory.Exists(sourcePath))
            {
                folderHintName = Path.GetFileName(sourcePath.TrimEnd('\\', '/')) ?? string.Empty;
                string c1 = Path.Combine(sourcePath, "state", "state.json");
                string c2 = Path.Combine(sourcePath, "state.json");
                if (File.Exists(c1)) resolvedFile = c1;
                else if (File.Exists(c2)) resolvedFile = c2;
                else
                {
                    try
                    {
                        string[] subDirs = Directory.GetDirectories(sourcePath);
                        for (int i = 0; i < subDirs.Length; i++)
                        {
                            string nested = Path.Combine(subDirs[i], "state", "state.json");
                            if (File.Exists(nested))
                            {
                                resolvedFile = nested;
                                break;
                            }
                        }
                    }
                    catch
                    {
                    }
                }
                if (string.IsNullOrEmpty(resolvedFile))
                {
                    errorMsg = "Selected folder does not contain state\\state.json.";
                    return null;
                }
            }
            else if (File.Exists(sourcePath))
            {
                resolvedFile = sourcePath;
            }
            else
            {
                errorMsg = "Selected file or folder does not exist.";
                return null;
            }

            IDictionary<string, object> parsed = ParseJsonObject(ReadTextShared(resolvedFile));
            if (parsed == null)
            {
                errorMsg = "Could not parse JSON from selected file.";
                return null;
            }

            IDictionary<string, object> rawState = GetDict(parsed, "state");
            string importedName = customNameOverride ?? string.Empty;
            string importedNotes = string.Empty;
            double importedBclk = 100.0;
            string importedSlug = string.Empty;
            string importedSavedUtc = DateTime.UtcNow.ToString("O", CultureInfo.InvariantCulture);
            string importedCloudSync = string.Empty;

            if (rawState != null && GetDict(rawState, "cores") != null)
            {
                // .uvprofile.json or saved profile file
                if (string.IsNullOrEmpty(importedName))
                {
                    importedName = GetString(parsed, "name", string.Empty);
                }
                importedNotes = GetString(parsed, "notes", string.Empty);
                importedBclk = GetDouble(parsed, "bclkMhz", 100.0);
                importedSlug = GetString(parsed, "id", string.Empty);
                string su = GetString(parsed, "savedUtc", string.Empty);
                if (!string.IsNullOrEmpty(su)) importedSavedUtc = su;
                importedCloudSync = GetString(parsed, "cloudSyncedUtc", string.Empty);
            }
            else if (GetDict(parsed, "cores") != null)
            {
                // Raw state.json
                rawState = parsed;
                string profName = GetString(rawState, "profileName", "Imported");
                if (string.IsNullOrEmpty(importedName))
                {
                    if (!string.IsNullOrEmpty(folderHintName))
                    {
                        importedName = string.Format(CultureInfo.InvariantCulture, "Imported ({0}) — {1}", folderHintName, profName);
                    }
                    else
                    {
                        importedName = string.Format(CultureInfo.InvariantCulture, "Imported Tune — {0}", profName);
                    }
                }
                importedNotes = "Imported from portable state.json";
                string upd = GetString(rawState, "completedUtc", GetString(rawState, "updatedUtc", string.Empty));
                if (!string.IsNullOrEmpty(upd)) importedSavedUtc = upd;
            }
            else
            {
                errorMsg = "File is neither a valid .uvprofile.json nor a state.json with per-core CO data.";
                return null;
            }

            IDictionary<string, object> coresCheck = GetDict(rawState, "cores");
            if (coresCheck == null || coresCheck.Count == 0)
            {
                errorMsg = "Imported state has zero cores.";
                return null;
            }

            string finalSlug = (!string.IsNullOrEmpty(customNameOverride) || !IsValidProfileSlug(importedSlug))
                ? SanitizeProfileSlug(string.IsNullOrEmpty(importedName) ? importedSlug : importedName)
                : importedSlug;

            string targetPath = ResolveSafeProfilePath(profilesDir, finalSlug);
            if (string.IsNullOrEmpty(targetPath))
            {
                errorMsg = "Could not build a safe filename for the imported profile.";
                return null;
            }

            Dictionary<string, object> doc = BuildSavedProfileDocument(
                rawState,
                finalSlug,
                importedName,
                importedNotes,
                importedBclk,
                importedSavedUtc,
                importedCloudSync);

            try
            {
                WriteTextAtomic(targetPath, CreateSerializer().Serialize(doc));
                return ParseSavedProfileDict(doc, targetPath, GetLiveCpuIdentity());
            }
            catch (Exception ex)
            {
                errorMsg = "Failed to write imported profile: " + ex.Message;
                return null;
            }
        }

        public static List<PortableFolderCandidate> DetectImportablePortableFolders(string currentDataRoot, string currentRepoRoot)
        {
            List<PortableFolderCandidate> results = new List<PortableFolderCandidate>();
            HashSet<string> seen = new HashSet<string>(StringComparer.OrdinalIgnoreCase);

            string normCurData = string.Empty;
            string normCurRepo = string.Empty;
            try { if (!string.IsNullOrEmpty(currentDataRoot)) normCurData = Path.GetFullPath(currentDataRoot).TrimEnd('\\', '/'); } catch { }
            try { if (!string.IsNullOrEmpty(currentRepoRoot)) normCurRepo = Path.GetFullPath(currentRepoRoot).TrimEnd('\\', '/'); } catch { }

            List<string> candidateDirs = new List<string>();
            try
            {
                string userProfile = Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);
                string desktop = Environment.GetFolderPath(Environment.SpecialFolder.DesktopDirectory);
                string documents = Environment.GetFolderPath(Environment.SpecialFolder.MyDocuments);
                string localAppData = Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData);

                AddMatchingSubDirs(candidateDirs, Path.Combine(userProfile, "Downloads"), "Undervolty*", true);
                AddMatchingSubDirs(candidateDirs, desktop, "Undervolty*", true);
                AddMatchingSubDirs(candidateDirs, documents, "Undervolty*", false);
                if (!string.IsNullOrEmpty(documents))
                {
                    candidateDirs.Add(Path.Combine(documents, "Code", "undervolt-finder"));
                }
                if (!string.IsNullOrEmpty(localAppData))
                {
                    candidateDirs.Add(Path.Combine(localAppData, "Undervolty"));
                }
            }
            catch
            {
            }

            for (int i = 0; i < candidateDirs.Count && results.Count < 10; i++)
            {
                string dir = candidateDirs[i];
                if (string.IsNullOrEmpty(dir) || !Directory.Exists(dir)) continue;

                string normDir;
                try { normDir = Path.GetFullPath(dir).TrimEnd('\\', '/'); }
                catch { continue; }

                if (string.Equals(normDir, normCurData, StringComparison.OrdinalIgnoreCase) ||
                    string.Equals(normDir, normCurRepo, StringComparison.OrdinalIgnoreCase))
                {
                    continue;
                }
                if (!seen.Add(normDir)) continue;

                string stPath = Path.Combine(normDir, "state", "state.json");
                if (!File.Exists(stPath)) continue;

                UndervoltyState st = LoadStateFile(stPath);
                if (!st.HasState || st.Cores.Count == 0) continue;

                double sum = 0.0;
                for (int c = 0; c < st.Cores.Count; c++) sum += st.Cores[c].FinalRecommendedCo;

                PortableFolderCandidate cand = new PortableFolderCandidate();
                cand.FolderPath = normDir;
                cand.StateFilePath = stPath;
                cand.CpuName = st.Hardware.CpuName;
                cand.ProfileName = string.IsNullOrEmpty(st.ProfileName) ? "Custom" : st.ProfileName;
                cand.AvgCo = Math.Round(sum / st.Cores.Count, 1);
                cand.UpdatedUtc = !string.IsNullOrEmpty(st.CompletedUtc) ? st.CompletedUtc : st.UpdatedUtc;
                results.Add(cand);
            }

            results.Sort(delegate(PortableFolderCandidate a, PortableFolderCandidate b)
            {
                DateTime ta;
                DateTime tb;
                bool ha = TryParseUtcTimestamp(a.UpdatedUtc, out ta);
                bool hb = TryParseUtcTimestamp(b.UpdatedUtc, out tb);
                if (ha && hb) return tb.CompareTo(ta);
                if (hb) return 1;
                if (ha) return -1;
                return string.Compare(a.FolderPath, b.FolderPath, StringComparison.OrdinalIgnoreCase);
            });

            return results;
        }

        private static void AddMatchingSubDirs(List<string> target, string parentDir, string pattern, bool checkOneNestedLevel)
        {
            if (string.IsNullOrEmpty(parentDir) || !Directory.Exists(parentDir)) return;
            try
            {
                string[] dirs = Directory.GetDirectories(parentDir, pattern, SearchOption.TopDirectoryOnly);
                for (int i = 0; i < dirs.Length; i++)
                {
                    target.Add(dirs[i]);
                    if (checkOneNestedLevel)
                    {
                        try
                        {
                            string[] nested = Directory.GetDirectories(dirs[i]);
                            for (int j = 0; j < nested.Length && j < 4; j++)
                            {
                                target.Add(nested[j]);
                            }
                        }
                        catch
                        {
                        }
                    }
                }
            }
            catch
            {
            }
        }

        public static string StripLocalPathsForCloud(string text)
        {
            if (string.IsNullOrEmpty(text)) return string.Empty;
            string cleaned = text;
            string userProfile = Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);
            if (!string.IsNullOrEmpty(userProfile) && userProfile.Length >= 4)
            {
                cleaned = Regex.Replace(cleaned, Regex.Escape(userProfile), "[path]", RegexOptions.IgnoreCase);
                string fwdProfile = userProfile.Replace('\\', '/');
                cleaned = Regex.Replace(cleaned, Regex.Escape(fwdProfile), "[path]", RegexOptions.IgnoreCase);
            }
            cleaned = Regex.Replace(cleaned, @"(?<![A-Za-z0-9_])[A-Za-z]:[\\/][^\s\""'<>|)]+", "[path]");
            cleaned = Regex.Replace(cleaned, @"(?<![A-Za-z0-9_])\\\\[^\s\""'<>|)]+", "[path]");
            cleaned = Regex.Replace(cleaned, @"(/Users/|/home/)[^\s\""'<>|)]+", "[path]");
            return cleaned.Trim();
        }

        private static void ConfigureHttpProxy(HttpWebRequest req)
        {
            try
            {
                string envProxy = Environment.GetEnvironmentVariable("HTTPS_PROXY");
                if (string.IsNullOrEmpty(envProxy)) envProxy = Environment.GetEnvironmentVariable("https_proxy");
                if (string.IsNullOrEmpty(envProxy)) envProxy = Environment.GetEnvironmentVariable("HTTP_PROXY");
                if (string.IsNullOrEmpty(envProxy)) envProxy = Environment.GetEnvironmentVariable("http_proxy");

                if (!string.IsNullOrEmpty(envProxy))
                {
                    Uri proxyUri;
                    if (Uri.TryCreate(envProxy.Trim(), UriKind.Absolute, out proxyUri))
                    {
                        req.Proxy = new WebProxy(proxyUri, true);
                        return;
                    }
                }
                IWebProxy sysProxy = WebRequest.GetSystemWebProxy();
                if (sysProxy != null)
                {
                    sysProxy.Credentials = CredentialCache.DefaultCredentials;
                    req.Proxy = sysProxy;
                }
            }
            catch
            {
            }
        }

        private static IDictionary<string, object> PostCloudVaultJson(
            string endpointSuffix,
            IDictionary<string, object> payload,
            int timeoutMs,
            out int httpStatus,
            out string errorMsg)
        {
            httpStatus = 0;
            errorMsg = string.Empty;
            try
            {
                ServicePointManager.SecurityProtocol |= (SecurityProtocolType)3072; // TLS 1.2
            }
            catch
            {
            }

            string json = CreateSerializer().Serialize(payload);
            byte[] bodyBytes = new UTF8Encoding(false).GetBytes(json);
            if ((string.Equals(endpointSuffix, "save", StringComparison.OrdinalIgnoreCase) ||
                 string.Equals(endpointSuffix, "share", StringComparison.OrdinalIgnoreCase)) &&
                bodyBytes.Length > MaxCloudSaveBytes)
            {
                errorMsg = "Profile payload exceeds 24 KB Cloud Vault limit.";
                return null;
            }

            string url = CloudVaultBaseUrl + endpointSuffix;
            try
            {
                HttpWebRequest req = (HttpWebRequest)WebRequest.Create(url);
                req.Method = "POST";
                req.ContentType = "application/json; charset=utf-8";
                req.Accept = "application/json";
                req.UserAgent = "Undervolty/3.3.0";
                req.Timeout = timeoutMs;
                req.ReadWriteTimeout = timeoutMs;
                req.ContentLength = bodyBytes.Length;
                ConfigureHttpProxy(req);

                using (Stream reqStream = req.GetRequestStream())
                {
                    reqStream.Write(bodyBytes, 0, bodyBytes.Length);
                }

                using (HttpWebResponse resp = (HttpWebResponse)req.GetResponse())
                {
                    httpStatus = (int)resp.StatusCode;
                    using (Stream respStream = resp.GetResponseStream())
                    using (StreamReader sr = new StreamReader(respStream, Encoding.UTF8))
                    {
                        string respBody = sr.ReadToEnd();
                        IDictionary<string, object> parsed = ParseJsonObject(respBody);
                        if (parsed == null)
                        {
                            errorMsg = "Unexpected response from Cloud Vault.";
                        }
                        return parsed;
                    }
                }
            }
            catch (WebException wex)
            {
                if (wex.Response != null)
                {
                    try
                    {
                        using (HttpWebResponse errResp = (HttpWebResponse)wex.Response)
                        {
                            httpStatus = (int)errResp.StatusCode;
                            using (Stream es = errResp.GetResponseStream())
                            using (StreamReader sr = new StreamReader(es, Encoding.UTF8))
                            {
                                string body = sr.ReadToEnd();
                                IDictionary<string, object> errObj = ParseJsonObject(body);
                                string srvMsg = errObj != null ? GetString(errObj, "error", string.Empty) : string.Empty;
                                errorMsg = !string.IsNullOrEmpty(srvMsg)
                                    ? string.Format(CultureInfo.InvariantCulture, "Cloud Vault HTTP {0}: {1}", httpStatus, srvMsg)
                                    : string.Format(CultureInfo.InvariantCulture, "Cloud Vault HTTP {0}.", httpStatus);
                            }
                        }
                    }
                    catch
                    {
                        errorMsg = "Cloud Vault request failed: " + wex.Message;
                    }
                }
                else
                {
                    errorMsg = "Could not reach Cloud Vault (offline or firewall): " + wex.Message;
                }
                return null;
            }
            catch (Exception ex)
            {
                errorMsg = "Cloud Vault error: " + ex.Message;
                return null;
            }
        }

        public static Dictionary<string, object> BuildCloudVaultSavePayload(SavedProfileEntry profile, string vaultHash)
        {
            Dictionary<string, object> payload = new Dictionary<string, object>();
            if (profile == null) return payload;

            IDictionary<string, object> rawState = profile.RawState;
            IDictionary<string, object> hw = rawState != null ? GetDict(rawState, "hardware") : null;
            IDictionary<string, object> coresDict = rawState != null ? GetDict(rawState, "cores") : null;

            string mbVendor = hw != null ? StripLocalPathsForCloud(GetString(hw, "mbVendor", string.Empty)) : string.Empty;
            string mbName = hw != null ? StripLocalPathsForCloud(GetString(hw, "mbName", string.Empty)) : string.Empty;
            double effMaxTemp = hw != null ? GetDouble(hw, "effectiveMaxTempC", 92.0) : 92.0;
            if (effMaxTemp < 50.0 || effMaxTemp > 115.0) effMaxTemp = 92.0;
            int userSafetyAdd = rawState != null ? ClampSafetyMargin(GetInt(rawState, "userSafetyAddCo", 0)) : 0;
            int safetyBuf = rawState != null ? Math.Max(0, Math.Min(15, GetInt(rawState, "safetyBufferCo", 2))) : 2;

            List<object> coreArr = new List<object>();
            if (coresDict != null)
            {
                int count = Math.Min(64, profile.PhysicalCores > 0 ? profile.PhysicalCores : coresDict.Count);
                for (int i = 0; i < count; i++)
                {
                    IDictionary<string, object> cd = GetDict(coresDict, i.ToString(CultureInfo.InvariantCulture));
                    if (cd == null) continue;
                    int disc = GetInt(cd, "discoveredFinalCo", GetInt(cd, "finalRecommendedCo", 0));
                    int adj = ClampCoreAdjust(GetInt(cd, "userAdjustCo", 0));
                    int fin = ResolveEffectiveCo(disc, userSafetyAdd, adj);
                    Dictionary<string, object> cObj = new Dictionary<string, object>();
                    cObj["logicalCore"] = i;
                    cObj["physicalSlot"] = GetInt(cd, "physicalSlot", i);
                    cObj["ccd"] = GetInt(cd, "ccd", 0);
                    cObj["cppcPerfRank"] = GetInt(cd, "cppcPerfRank", 0);
                    cObj["discoveredFinalCo"] = Math.Max(-50, Math.Min(30, disc));
                    cObj["userAdjustCo"] = Math.Max(-50, Math.Min(15, adj));
                    cObj["finalRecommendedCo"] = Math.Max(-50, Math.Min(30, fin));
                    coreArr.Add(cObj);
                }
            }

            payload["vaultHash"] = (vaultHash ?? string.Empty).Trim().ToLowerInvariant();
            payload["profileSlug"] = SanitizeProfileSlug(profile.Id);
            payload["profileLabel"] = StripLocalPathsForCloud(profile.Name);
            payload["notes"] = StripLocalPathsForCloud(profile.Notes);
            payload["bclkMhz"] = Math.Max(95.0, Math.Min(120.0, profile.BclkMhz > 0 ? profile.BclkMhz : 100.0));
            payload["tuningProfile"] = string.IsNullOrEmpty(profile.TuningProfile) ? "Custom" : profile.TuningProfile;
            payload["cpuName"] = StripLocalPathsForCloud(profile.CpuName);
            payload["cpuid"] = NormalizeCpuid8(profile.Cpuid);
            payload["physicalCores"] = Math.Max(2, Math.Min(64, profile.PhysicalCores > 0 ? profile.PhysicalCores : coreArr.Count));
            payload["ccds"] = Math.Max(1, Math.Min(8, profile.Ccds));
            payload["isX3d"] = profile.IsX3d;
            payload["siliconVector"] = profile.SiliconVector ?? string.Empty;
            payload["avgFinalCo"] = Math.Max(-60.0, Math.Min(30.0, profile.AvgCo));
            payload["coSummary"] = profile.CoSummary ?? string.Empty;
            payload["pboMode"] = string.IsNullOrEmpty(profile.PboMode) ? "BIOS_Current" : profile.PboMode;
            if (profile.PboPpt.HasValue) payload["pboPpt"] = Math.Max(0, Math.Min(500, profile.PboPpt.Value));
            if (profile.PboTdc.HasValue) payload["pboTdc"] = Math.Max(0, Math.Min(400, profile.PboTdc.Value));
            if (profile.PboEdc.HasValue) payload["pboEdc"] = Math.Max(0, Math.Min(500, profile.PboEdc.Value));
            if (profile.FmaxMhz.HasValue) payload["pboFmaxMhz"] = Math.Max(0, Math.Min(7500, profile.FmaxMhz.Value));
            if (profile.AllCoreOpsPerSec.HasValue) payload["allCoreOpsPerSec"] = profile.AllCoreOpsPerSec.Value;
            if (profile.PeakTempC.HasValue) payload["peakTempC"] = Math.Max(0.0, Math.Min(130.0, profile.PeakTempC.Value));
            if (!string.IsNullOrEmpty(profile.LotteryTier)) payload["lotteryTier"] = profile.LotteryTier;
            if (profile.LotteryPercentile.HasValue) payload["lotteryPercentile"] = Math.Max(1, Math.Min(99, profile.LotteryPercentile.Value));
            payload["mbVendor"] = mbVendor;
            payload["mbName"] = mbName;
            payload["effectiveMaxTempC"] = effMaxTemp;
            payload["userSafetyAddCo"] = userSafetyAdd;
            payload["safetyBufferCo"] = safetyBuf;
            string csSpecForCloud = ExtractCurveShaperSpec(profile);
            if (!string.IsNullOrEmpty(csSpecForCloud))
            {
                payload["curveShaperSpec"] = StripLocalPathsForCloud(csSpecForCloud);
            }
            payload["cores"] = coreArr.ToArray();
            return payload;
        }

        public static CloudVaultOperationResult SaveProfileToCloudVault(SavedProfileEntry profile, string vaultHash, string profilesDir)
        {
            CloudVaultOperationResult res = new CloudVaultOperationResult();
            if (profile == null)
            {
                res.Error = "No profile provided.";
                return res;
            }
            if (string.IsNullOrEmpty(vaultHash) || vaultHash.Length != 64)
            {
                res.Error = "Invalid Cloud Vault hardware hash.";
                return res;
            }

            Dictionary<string, object> payload = BuildCloudVaultSavePayload(profile, vaultHash);
            int status;
            string err;
            IDictionary<string, object> resp = PostCloudVaultJson("save", payload, 12000, out status, out err);
            if (resp == null || !GetBool(resp, "ok", false))
            {
                res.Ok = false;
                res.Error = string.IsNullOrEmpty(err) ? "Cloud Vault save failed." : err;
                return res;
            }

            res.Ok = true;
            res.UpdatedUtc = GetString(resp, "updatedUtc", DateTime.UtcNow.ToString("O", CultureInfo.InvariantCulture));
            res.AffectedCount = GetInt(resp, "totalProfiles", 1);

            // Stamp cloudSyncedUtc into local profile file atomically
            if (!string.IsNullOrEmpty(profilesDir) && IsValidProfileSlug(profile.Id))
            {
                string path = ResolveSafeProfilePath(profilesDir, profile.Id);
                if (!string.IsNullOrEmpty(path) && File.Exists(path))
                {
                    try
                    {
                        IDictionary<string, object> doc = ParseJsonObject(ReadTextShared(path));
                        if (doc != null)
                        {
                            doc["cloudSyncedUtc"] = res.UpdatedUtc;
                            WriteTextAtomic(path, CreateSerializer().Serialize(doc));
                        }
                    }
                    catch
                    {
                    }
                }
            }
            return res;
        }

        public static CloudVaultLookupResult LookupCloudVaultProfiles(string vaultHash)
        {
            CloudVaultLookupResult res = new CloudVaultLookupResult();
            if (string.IsNullOrEmpty(vaultHash) || vaultHash.Length != 64)
            {
                res.Error = "Invalid Cloud Vault hardware hash.";
                return res;
            }

            Dictionary<string, object> payload = new Dictionary<string, object>();
            payload["vaultHash"] = vaultHash.Trim().ToLowerInvariant();

            int status;
            string err;
            IDictionary<string, object> resp = PostCloudVaultJson("lookup", payload, 12000, out status, out err);
            if (resp == null || !GetBool(resp, "ok", false))
            {
                res.Ok = false;
                res.Error = string.IsNullOrEmpty(err) ? "Cloud Vault lookup failed." : err;
                return res;
            }

            res.Ok = true;
            object profilesObj;
            if (TryGetValueIgnoreCase(resp, "profiles", out profilesObj))
            {
                object[] arr = profilesObj as object[];
                if (arr != null)
                {
                    for (int i = 0; i < arr.Length; i++)
                    {
                        IDictionary<string, object> item = arr[i] as IDictionary<string, object>;
                        if (item == null) continue;
                        CloudVaultProfile cp = ParseCloudVaultProfile(item);
                        if (cp != null) res.Profiles.Add(cp);
                    }
                }
            }
            return res;
        }

        public static CloudVaultProfile ParseCloudVaultProfile(IDictionary<string, object> d)
        {
            if (d == null) return null;
            CloudVaultProfile cp = new CloudVaultProfile();
            cp.ProfileSlug = SanitizeProfileSlug(GetString(d, "profileSlug", string.Empty));
            cp.ProfileLabel = GetString(d, "profileLabel", cp.ProfileSlug);
            cp.Notes = GetString(d, "notes", string.Empty);
            cp.BclkMhz = GetNullableDouble(d, "bclkMhz");
            cp.TuningProfile = GetString(d, "tuningProfile", "Custom");
            cp.CpuName = GetString(d, "cpuName", "AMD Ryzen AM5");
            cp.Cpuid = GetString(d, "cpuid", string.Empty);
            cp.PhysicalCores = GetInt(d, "physicalCores", 0);
            cp.Ccds = Math.Max(1, GetInt(d, "ccds", 1));
            cp.IsX3d = GetBool(d, "isX3d", cp.CpuName.IndexOf("X3D", StringComparison.OrdinalIgnoreCase) >= 0);
            cp.SiliconVector = GetString(d, "siliconVector", string.Empty);
            cp.AvgFinalCo = GetDouble(d, "avgFinalCo", 0.0);
            cp.CoSummary = GetString(d, "coSummary", string.Empty);
            cp.PboMode = GetString(d, "pboMode", "BIOS_Current");
            cp.PboPpt = GetNullableInt(d, "pboPpt");
            cp.PboTdc = GetNullableInt(d, "pboTdc");
            cp.PboEdc = GetNullableInt(d, "pboEdc");
            cp.PboFmaxMhz = GetNullableInt(d, "pboFmaxMhz");
            cp.AllCoreOpsPerSec = GetNullableDouble(d, "allCoreOpsPerSec");
            cp.PeakTempC = GetNullableDouble(d, "peakTempC");
            cp.LotteryTier = GetString(d, "lotteryTier", string.Empty);
            cp.LotteryPercentile = GetNullableInt(d, "lotteryPercentile");
            cp.UpdatedUtc = GetString(d, "updatedUtc", string.Empty);
            cp.Payload = GetDict(d, "payload");
            return cp;
        }

        public static CloudVaultOperationResult DeleteCloudVaultProfiles(string vaultHash, string profileSlug, bool deleteAll)
        {
            CloudVaultOperationResult res = new CloudVaultOperationResult();
            if (string.IsNullOrEmpty(vaultHash) || vaultHash.Length != 64)
            {
                res.Error = "Invalid Cloud Vault hardware hash.";
                return res;
            }

            Dictionary<string, object> payload = new Dictionary<string, object>();
            payload["vaultHash"] = vaultHash.Trim().ToLowerInvariant();
            if (deleteAll)
            {
                payload["deleteAll"] = true;
            }
            else
            {
                if (!IsValidProfileSlug(profileSlug))
                {
                    res.Error = "Invalid profile slug for cloud deletion.";
                    return res;
                }
                payload["profileSlug"] = profileSlug;
            }

            int status;
            string err;
            IDictionary<string, object> resp = PostCloudVaultJson("delete", payload, 12000, out status, out err);
            if (resp == null || !GetBool(resp, "ok", false))
            {
                res.Ok = false;
                res.Error = string.IsNullOrEmpty(err) ? "Cloud Vault delete failed." : err;
                return res;
            }

            res.Ok = true;
            res.AffectedCount = GetInt(resp, "deleted", 0);
            return res;
        }

        public static Dictionary<string, object> ReconstructStateFromCloudVaultProfile(CloudVaultProfile cp)
        {
            IDictionary<string, object> pl = cp.Payload;
            string mbVendor = pl != null ? GetString(pl, "mbVendor", string.Empty) : string.Empty;
            string mbName = pl != null ? GetString(pl, "mbName", "AM5 Motherboard") : "AM5 Motherboard";
            double effTemp = pl != null ? GetDouble(pl, "effectiveMaxTempC", 92.0) : 92.0;
            int userSafetyAdd = pl != null ? ClampSafetyMargin(GetInt(pl, "userSafetyAddCo", 0)) : 0;
            int safetyBuf = pl != null ? Math.Max(0, Math.Min(15, GetInt(pl, "safetyBufferCo", 2))) : 2;
            string pboMode = pl != null ? GetString(pl, "pboMode", cp.PboMode) : cp.PboMode;
            int? ppt = pl != null ? (GetNullableInt(pl, "pboPpt") ?? cp.PboPpt) : cp.PboPpt;
            int? tdc = pl != null ? (GetNullableInt(pl, "pboTdc") ?? cp.PboTdc) : cp.PboTdc;
            int? edc = pl != null ? (GetNullableInt(pl, "pboEdc") ?? cp.PboEdc) : cp.PboEdc;
            int? fmax = pl != null ? (GetNullableInt(pl, "pboFmaxMhz") ?? cp.PboFmaxMhz) : cp.PboFmaxMhz;

            Dictionary<string, object> coresDict = new Dictionary<string, object>();
            object coresObj;
            if (pl != null && TryGetValueIgnoreCase(pl, "cores", out coresObj) && coresObj is object[])
            {
                object[] arr = (object[])coresObj;
                for (int i = 0; i < arr.Length; i++)
                {
                    IDictionary<string, object> cd = arr[i] as IDictionary<string, object>;
                    if (cd == null) continue;
                    int lc = GetInt(cd, "logicalCore", i);
                    int disc = GetInt(cd, "discoveredFinalCo", GetInt(cd, "finalRecommendedCo", 0));
                    int adj = ClampCoreAdjust(GetInt(cd, "userAdjustCo", 0));
                    int fin = ResolveEffectiveCo(disc, userSafetyAdd, adj);
                    Dictionary<string, object> cMap = new Dictionary<string, object>();
                    cMap["logicalCore"] = lc;
                    cMap["physicalSlot"] = GetInt(cd, "physicalSlot", lc);
                    cMap["ccd"] = GetInt(cd, "ccd", 0);
                    cMap["cppcPerfRank"] = GetInt(cd, "cppcPerfRank", 0);
                    cMap["discoveredFinalCo"] = disc;
                    cMap["userAdjustCo"] = adj;
                    cMap["finalRecommendedCo"] = fin;
                    coresDict[lc.ToString(CultureInfo.InvariantCulture)] = cMap;
                }
            }

            // Fallback: reconstruct per-core map from coSummary ("0:-36,1:-36,...") if payload.cores was empty
            if (coresDict.Count == 0 && !string.IsNullOrEmpty(cp.CoSummary))
            {
                string[] parts = cp.CoSummary.Split(',');
                int estCoresPerCcd = (cp.Ccds > 1)
                    ? (int)Math.Ceiling((cp.PhysicalCores > 0 ? cp.PhysicalCores : parts.Length) / (double)cp.Ccds)
                    : (cp.PhysicalCores > 0 ? cp.PhysicalCores : parts.Length);
                if (estCoresPerCcd <= 0) estCoresPerCcd = 8;
                for (int i = 0; i < parts.Length; i++)
                {
                    string[] kv = parts[i].Trim().Split(':');
                    if (kv.Length != 2) continue;
                    int lc;
                    int co;
                    if (int.TryParse(kv[0].Trim(), NumberStyles.Integer, CultureInfo.InvariantCulture, out lc) &&
                        int.TryParse(kv[1].Trim(), NumberStyles.Integer, CultureInfo.InvariantCulture, out co))
                    {
                        int ccdIdx = (cp.Ccds > 1 && lc >= estCoresPerCcd) ? 1 : 0;
                        int slotInCcd = (ccdIdx == 0) ? lc : (lc - estCoresPerCcd);
                        Dictionary<string, object> cMap = new Dictionary<string, object>();
                        cMap["logicalCore"] = lc;
                        cMap["physicalSlot"] = Math.Max(0, slotInCcd);
                        cMap["ccd"] = ccdIdx;
                        cMap["cppcPerfRank"] = 0;
                        cMap["discoveredFinalCo"] = co;
                        cMap["userAdjustCo"] = 0;
                        cMap["finalRecommendedCo"] = ResolveEffectiveCo(co, userSafetyAdd, 0);
                        coresDict[lc.ToString(CultureInfo.InvariantCulture)] = cMap;
                    }
                }
            }

            int physCores = cp.PhysicalCores > 0 ? cp.PhysicalCores : coresDict.Count;
            string utcStamp = string.IsNullOrEmpty(cp.UpdatedUtc)
                ? DateTime.UtcNow.ToString("O", CultureInfo.InvariantCulture)
                : cp.UpdatedUtc;

            double restoredBclk = (cp.BclkMhz.HasValue && cp.BclkMhz.Value >= 95.0 && cp.BclkMhz.Value <= 120.0)
                ? Math.Round(cp.BclkMhz.Value, 3)
                : 100.0;
            int maxRestoredCo = 0;
            foreach (KeyValuePair<string, object> kvRest in coresDict)
            {
                IDictionary<string, object> cm = kvRest.Value as IDictionary<string, object>;
                if (cm == null) continue;
                int fCo = GetInt(cm, "finalRecommendedCo", 0);
                int dCo = GetInt(cm, "discoveredFinalCo", 0);
                if (fCo > maxRestoredCo) maxRestoredCo = fCo;
                if (dCo > maxRestoredCo) maxRestoredCo = dCo;
            }
            int restoredCoMax = (restoredBclk > 100.5 || maxRestoredCo > 5)
                ? Math.Min(30, Math.Max(15, maxRestoredCo))
                : 5;

            Dictionary<string, object> hw = new Dictionary<string, object>();
            hw["cpuName"] = string.IsNullOrEmpty(cp.CpuName) ? "AMD Ryzen AM5" : cp.CpuName;
            hw["cpuid"] = cp.Cpuid ?? string.Empty;
            hw["physicalCores"] = physCores;
            hw["logicalThreads"] = physCores * 2;
            hw["ccds"] = Math.Max(1, cp.Ccds);
            hw["isX3d"] = cp.IsX3d;
            hw["bclkMhz"] = restoredBclk;
            hw["mbVendor"] = mbVendor;
            hw["mbName"] = mbName;
            hw["effectiveMaxTempC"] = effTemp;
            hw["coMax"] = restoredCoMax;

            Dictionary<string, object> pbo = new Dictionary<string, object>();
            pbo["selectedName"] = string.IsNullOrEmpty(pboMode) ? "BIOS_Current" : pboMode;
            pbo["ppt"] = ppt.HasValue ? (object)ppt.Value : null;
            pbo["tdc"] = tdc.HasValue ? (object)tdc.Value : null;
            pbo["edc"] = edc.HasValue ? (object)edc.Value : null;
            pbo["fmaxMhz"] = fmax.HasValue ? (object)fmax.Value : null;

            Dictionary<string, object> prog = new Dictionary<string, object>();
            prog["phaseIndex"] = 8;
            prog["totalPhases"] = 8;
            prog["percentComplete"] = 100.0;
            prog["activeStageLabel"] = "Restored from Cloud Vault";

            Dictionary<string, object> state = new Dictionary<string, object>();
            state["schemaVersion"] = 2;
            state["status"] = "COMPLETED";
            state["simulated"] = false;
            state["profileName"] = string.IsNullOrEmpty(cp.TuningProfile) ? "Standard" : cp.TuningProfile;
            state["currentPhase"] = "Phase7_FinalBenchmarkAndReport";
            state["completedUtc"] = utcStamp;
            state["updatedUtc"] = utcStamp;
            state["safetyBufferCo"] = safetyBuf;
            state["userSafetyAddCo"] = userSafetyAdd;
            state["activeProfileId"] = cp.ProfileSlug;
            state["activeProfileName"] = cp.ProfileLabel;
            state["hardware"] = hw;
            state["pboEnvelope"] = pbo;
            state["progress"] = prog;
            state["cores"] = coresDict;

            if (pl != null)
            {
                string csSpecRestored = StripLocalPathsForCloud(GetString(pl, "curveShaperSpec", string.Empty));
                if (!string.IsNullOrEmpty(csSpecRestored))
                {
                    Dictionary<string, object> csDict = BuildCurveShaperStateDict(csSpecRestored);
                    if (csDict != null)
                    {
                        state["curveShaper"] = csDict;
                    }
                }
            }

            if (cp.AllCoreOpsPerSec.HasValue || cp.PeakTempC.HasValue)
            {
                Dictionary<string, object> acb = new Dictionary<string, object>();
                if (cp.AllCoreOpsPerSec.HasValue) acb["totalScoreOpsPerSec"] = cp.AllCoreOpsPerSec.Value;
                if (cp.PeakTempC.HasValue) acb["peakTempC"] = cp.PeakTempC.Value;
                Dictionary<string, object> fb = new Dictionary<string, object>();
                fb["allCoreBench"] = acb;
                state["finalBench"] = fb;
            }

            if (!string.IsNullOrEmpty(cp.LotteryTier) || cp.LotteryPercentile.HasValue)
            {
                Dictionary<string, object> sl = new Dictionary<string, object>();
                sl["tier"] = cp.LotteryTier ?? string.Empty;
                if (cp.LotteryPercentile.HasValue)
                {
                    sl["percentile"] = cp.LotteryPercentile.Value;
                    sl["topPercent"] = Math.Max(1, 100 - cp.LotteryPercentile.Value);
                }
                state["siliconLottery"] = sl;
            }

            return state;
        }

        public static SavedProfileEntry RestoreCloudVaultProfile(
            CloudVaultProfile cloudProf,
            string repoRoot,
            string stateDir,
            string profilesDir,
            bool activateNow,
            int addSafetyMargin,
            CpuIdentity liveCpu,
            bool invokePowerShellSync,
            out string errorMsg)
        {
            errorMsg = string.Empty;
            if (cloudProf == null)
            {
                errorMsg = "No cloud profile selected.";
                return null;
            }

            Dictionary<string, object> stateDict = ReconstructStateFromCloudVaultProfile(cloudProf);
            IDictionary<string, object> coresDict = GetDict(stateDict, "cores");
            if (coresDict == null || coresDict.Count == 0)
            {
                errorMsg = "Cloud backup does not contain valid per-core offsets.";
                return null;
            }

            string slug = SanitizeProfileSlug(cloudProf.ProfileSlug);
            string targetPath = ResolveSafeProfilePath(profilesDir, slug);
            if (string.IsNullOrEmpty(targetPath))
            {
                errorMsg = "Invalid cloud profile slug.";
                return null;
            }

            double bclk = cloudProf.BclkMhz.HasValue ? cloudProf.BclkMhz.Value : 100.0;
            Dictionary<string, object> doc = BuildSavedProfileDocument(
                stateDict,
                slug,
                string.IsNullOrEmpty(cloudProf.ProfileLabel) ? slug : cloudProf.ProfileLabel,
                cloudProf.Notes,
                bclk,
                cloudProf.UpdatedUtc,
                cloudProf.UpdatedUtc);

            try
            {
                WriteTextAtomic(targetPath, CreateSerializer().Serialize(doc));
            }
            catch (Exception ex)
            {
                errorMsg = "Failed to save restored cloud profile locally: " + ex.Message;
                return null;
            }

            SavedProfileEntry restored = ParseSavedProfileDict(doc, targetPath, liveCpu ?? GetLiveCpuIdentity());
            if (activateNow)
            {
                string actErr;
                if (!ActivateSavedProfile(repoRoot, stateDir, profilesDir, slug, addSafetyMargin, false, liveCpu, invokePowerShellSync, out actErr))
                {
                    errorMsg = "Saved locally, but activation was blocked: " + actErr;
                    return restored;
                }
            }
            return restored;
        }

        private static string NormalizeCoMapKey(string coMap)
        {
            if (string.IsNullOrEmpty(coMap)) return string.Empty;
            StringBuilder sb = new StringBuilder(coMap.Length);
            for (int i = 0; i < coMap.Length; i++)
            {
                char ch = coMap[i];
                if (!char.IsWhiteSpace(ch))
                {
                    sb.Append(char.ToUpperInvariant(ch));
                }
            }
            return sb.ToString();
        }

        public static void EnsureCompletedStateInRunHistory(AppSnapshot snap)
        {
            if (snap == null || snap.State == null || !snap.State.HasState || snap.State.IsSampleShowcase)
            {
                return;
            }
            if (!string.Equals(snap.State.Status, "COMPLETED", StringComparison.OrdinalIgnoreCase))
            {
                return;
            }
            if (snap.CpuMatch == null || !snap.CpuMatch.Matches)
            {
                return;
            }
            if (snap.State.Cores == null || snap.State.Cores.Count == 0)
            {
                return;
            }

            if (snap.RunHistory == null)
            {
                snap.RunHistory = new List<RunHistoryEntry>();
            }

            string stateCompletedUtc = !string.IsNullOrEmpty(snap.State.CompletedUtc)
                ? snap.State.CompletedUtc
                : snap.State.UpdatedUtc;
            string stateCoMap = !string.IsNullOrEmpty(snap.State.CoSummary)
                ? snap.State.CoSummary
                : BuildCoSummaryFromCores(snap.State.Cores);
            string normStateCo = NormalizeCoMapKey(stateCoMap);

            DateTime stateDt;
            bool hasStateDt = TryParseUtcTimestamp(stateCompletedUtc, out stateDt);
            string stateCpuNorm = NormalizeWhitespace(snap.State.Hardware != null ? snap.State.Hardware.CpuName : string.Empty).ToUpperInvariant();
            string stateCpuid8 = NormalizeCpuid8(snap.State.Hardware != null ? snap.State.Hardware.Cpuid : string.Empty);

            for (int i = 0; i < snap.RunHistory.Count; i++)
            {
                RunHistoryEntry existing = snap.RunHistory[i];
                if (existing == null) continue;

                // Match 1: exact CompletedUtc (or within 2s parse tolerance)
                if (!string.IsNullOrEmpty(stateCompletedUtc) && !string.IsNullOrEmpty(existing.CompletedUtc))
                {
                    if (string.Equals(stateCompletedUtc.Trim(), existing.CompletedUtc.Trim(), StringComparison.OrdinalIgnoreCase))
                    {
                        return;
                    }
                    DateTime histDtExact;
                    if (hasStateDt && TryParseUtcTimestamp(existing.CompletedUtc, out histDtExact) &&
                        Math.Abs((stateDt - histDtExact).TotalSeconds) <= 2.0)
                    {
                        return;
                    }
                }

                // Match 2: same CPU + same CO map within 5 minutes
                string histCo = NormalizeCoMapKey(existing.CoMap);
                if (!string.IsNullOrEmpty(normStateCo) && string.Equals(normStateCo, histCo, StringComparison.Ordinal))
                {
                    string histCpuNorm = NormalizeWhitespace(existing.CpuName).ToUpperInvariant();
                    string histCpuid8 = NormalizeCpuid8(existing.Cpuid);
                    bool sameCpu = (!string.IsNullOrEmpty(stateCpuid8) && !string.IsNullOrEmpty(histCpuid8))
                        ? string.Equals(stateCpuid8, histCpuid8, StringComparison.OrdinalIgnoreCase)
                        : string.Equals(stateCpuNorm, histCpuNorm, StringComparison.OrdinalIgnoreCase);

                    if (sameCpu)
                    {
                        DateTime histDt;
                        if (hasStateDt && TryParseUtcTimestamp(existing.CompletedUtc, out histDt))
                        {
                            if (Math.Abs((stateDt - histDt).TotalMinutes) <= 5.0)
                            {
                                return;
                            }
                        }
                        else if (!hasStateDt)
                        {
                            return;
                        }
                    }
                }
            }

            double sumCo = 0.0;
            for (int i = 0; i < snap.State.Cores.Count; i++)
            {
                sumCo += snap.State.Cores[i].FinalRecommendedCo;
            }
            double avgCo = Math.Round(sumCo / snap.State.Cores.Count, 2);

            RunHistoryEntry synth = new RunHistoryEntry();
            synth.Id = "state-" + SanitizeProfileSlug(string.IsNullOrEmpty(stateCompletedUtc) ? "completed" : stateCompletedUtc);
            synth.CompletedUtc = stateCompletedUtc ?? string.Empty;
            synth.ProfileName = string.IsNullOrEmpty(snap.State.ProfileName) ? "Custom" : snap.State.ProfileName;
            synth.UpgradedFromProfile = snap.State.UpgradedFromProfile ?? string.Empty;
            synth.CpuName = (snap.State.Hardware != null && !string.IsNullOrEmpty(snap.State.Hardware.CpuName))
                ? snap.State.Hardware.CpuName
                : (snap.LiveCpu != null && !string.IsNullOrEmpty(snap.LiveCpu.CpuName) ? snap.LiveCpu.CpuName : "AMD Ryzen AM5");
            synth.Cpuid = snap.State.Hardware != null ? (snap.State.Hardware.Cpuid ?? string.Empty) : string.Empty;
            synth.PhysicalCores = (snap.State.Hardware != null && snap.State.Hardware.PhysicalCores > 0)
                ? snap.State.Hardware.PhysicalCores
                : snap.State.Cores.Count;
            synth.AvgFinalCo = avgCo;
            synth.CoMap = stateCoMap;
            synth.SoakHours = snap.State.SoakHours;
            if (snap.State.SiliconLottery != null)
            {
                synth.SiliconTier = snap.State.SiliconLottery.Tier ?? string.Empty;
                synth.SiliconTopPercent = snap.State.SiliconLottery.TopPercent;
            }
            if (snap.State.Hardware != null && snap.State.Hardware.BclkMhz >= 95.0 && snap.State.Hardware.BclkMhz <= 120.0)
            {
                synth.BclkMhz = Math.Round(snap.State.Hardware.BclkMhz, 2);
            }
            if (snap.State.Hardware != null && snap.State.Hardware.TruePeakFmaxMhz > 0)
            {
                synth.TruePeakFmaxMhz = snap.State.Hardware.TruePeakFmaxMhz;
            }
            synth.PeakTempC = snap.State.PeakTempC;
            if (snap.State.PboEnvelope != null && snap.State.PboEnvelope.Ppt.HasValue && snap.State.PboEnvelope.Ppt.Value > 0)
            {
                synth.PboPpt = snap.State.PboEnvelope.Ppt.Value;
            }

            snap.RunHistory.Insert(0, synth);
        }

        public static int[] ParseCoMapOffsets(string coMap)
        {
            if (string.IsNullOrEmpty(coMap))
            {
                return new int[0];
            }
            SortedDictionary<int, int> map = new SortedDictionary<int, int>();
            string[] parts = coMap.Split(new char[] { ',', ';', ' ', '\t', '\r', '\n' }, StringSplitOptions.RemoveEmptyEntries);
            for (int i = 0; i < parts.Length; i++)
            {
                string token = parts[i].Trim();
                int colon = token.IndexOf(':');
                if (colon <= 0 || colon >= token.Length - 1) continue;
                string keyPart = token.Substring(0, colon).Trim();
                if (keyPart.Length > 1 && (keyPart[0] == 'C' || keyPart[0] == 'c'))
                {
                    keyPart = keyPart.Substring(1);
                }
                string valPart = token.Substring(colon + 1).Trim();
                int coreIdx;
                int coVal;
                if (int.TryParse(keyPart, NumberStyles.Integer, CultureInfo.InvariantCulture, out coreIdx) &&
                    int.TryParse(valPart, NumberStyles.Integer, CultureInfo.InvariantCulture, out coVal) &&
                    coreIdx >= 0 && coreIdx < 64)
                {
                    map[coreIdx] = Math.Max(-60, Math.Min(30, coVal));
                }
            }
            if (map.Count == 0)
            {
                return new int[0];
            }
            List<int> list = new List<int>(map.Count);
            foreach (KeyValuePair<int, int> kv in map)
            {
                list.Add(kv.Value);
            }
            return list.ToArray();
        }

        public static int[] ExtractCoreOffsets(SavedProfileEntry profile)
        {
            if (profile == null) return new int[0];
            IDictionary<string, object> rawState = profile.RawState;
            if (rawState != null)
            {
                IDictionary<string, object> coresDict = GetDict(rawState, "cores");
                if (coresDict != null && coresDict.Count > 0)
                {
                    int userSafetyAdd = ClampSafetyMargin(GetInt(rawState, "userSafetyAddCo", 0));
                    SortedDictionary<int, int> ordered = new SortedDictionary<int, int>();
                    foreach (KeyValuePair<string, object> kv in coresDict)
                    {
                        IDictionary<string, object> cd = kv.Value as IDictionary<string, object>;
                        if (cd == null) continue;
                        int idx;
                        if (!int.TryParse(kv.Key, NumberStyles.Integer, CultureInfo.InvariantCulture, out idx))
                        {
                            idx = GetInt(cd, "logicalCore", -1);
                        }
                        if (idx < 0 || idx >= 64) continue;
                        int? discVal = GetNullableInt(cd, "discoveredFinalCo");
                        int? finVal = GetNullableInt(cd, "finalRecommendedCo");
                        int adj = ClampCoreAdjust(GetInt(cd, "userAdjustCo", 0));
                        int eff;
                        if (discVal.HasValue)
                        {
                            eff = ResolveEffectiveCo(discVal.Value, userSafetyAdd, adj);
                        }
                        else if (finVal.HasValue)
                        {
                            eff = finVal.Value;
                        }
                        else
                        {
                            eff = 0;
                        }
                        ordered[idx] = Math.Max(-60, Math.Min(30, eff));
                    }
                    if (ordered.Count > 0)
                    {
                        List<int> list = new List<int>(ordered.Count);
                        foreach (KeyValuePair<int, int> kv in ordered)
                        {
                            list.Add(kv.Value);
                        }
                        return list.ToArray();
                    }
                }
            }
            return ParseCoMapOffsets(profile.CoSummary);
        }

        public static string ExtractCurveShaperSpec(SavedProfileEntry profile)
        {
            if (profile == null || profile.RawState == null) return string.Empty;
            IDictionary<string, object> cs = GetDict(profile.RawState, "curveShaper");
            if (cs != null)
            {
                string spec = GetString(cs, "spec", string.Empty).Trim();
                if (!string.IsNullOrEmpty(spec) && HasNonZeroCurveShaperMargin(spec))
                {
                    return spec;
                }
            }
            string flatSpec = GetString(profile.RawState, "curveShaperSpec", string.Empty).Trim();
            if (!string.IsNullOrEmpty(flatSpec) && HasNonZeroCurveShaperMargin(flatSpec))
            {
                return flatSpec;
            }
            return string.Empty;
        }

        private static bool HasNonZeroCurveShaperMargin(string csSpec)
        {
            if (string.IsNullOrEmpty(csSpec)) return false;
            MatchCollection mc = Regex.Matches(csSpec, @"-?\d+");
            for (int i = 0; i < mc.Count; i++)
            {
                int val;
                if (int.TryParse(mc[i].Value, NumberStyles.Integer, CultureInfo.InvariantCulture, out val) && val != 0)
                {
                    return true;
                }
            }
            return false;
        }

        private static void ParseCurveShaperBands(string csSpec, out int medVal, out int highVal, out int maxVal)
        {
            medVal = 0;
            highVal = 0;
            maxVal = 0;
            if (string.IsNullOrEmpty(csSpec)) return;
            string[] entries = csSpec.Split(new char[] { ';', ' ' }, StringSplitOptions.RemoveEmptyEntries);
            for (int i = 0; i < entries.Length; i++)
            {
                string entry = entries[i].Trim();
                int colon = entry.IndexOf(':');
                if (colon <= 0 || colon >= entry.Length - 1) continue;
                string band = entry.Substring(0, colon).Trim();
                string[] nums = entry.Substring(colon + 1).Split(',');
                int bandVal = 0;
                for (int j = nums.Length - 1; j >= 0; j--)
                {
                    int n;
                    if (int.TryParse(nums[j].Trim(), NumberStyles.Integer, CultureInfo.InvariantCulture, out n) && n != 0)
                    {
                        bandVal = Math.Max(-30, Math.Min(30, n));
                        break;
                    }
                }
                if (string.Equals(band, "med", StringComparison.OrdinalIgnoreCase) ||
                    string.Equals(band, "medium", StringComparison.OrdinalIgnoreCase))
                {
                    medVal = bandVal;
                }
                else if (string.Equals(band, "high", StringComparison.OrdinalIgnoreCase))
                {
                    highVal = bandVal;
                }
                else if (string.Equals(band, "max", StringComparison.OrdinalIgnoreCase))
                {
                    maxVal = bandVal;
                }
            }
        }

        public static string FormatCompactCurveShaperQueryParam(string csSpec)
        {
            if (string.IsNullOrEmpty(csSpec)) return string.Empty;
            int medVal;
            int highVal;
            int maxVal;
            ParseCurveShaperBands(csSpec, out medVal, out highVal, out maxVal);
            List<string> parts = new List<string>();
            if (medVal != 0)
            {
                parts.Add("Med" + FormatSigned(medVal));
            }
            if (highVal != 0)
            {
                parts.Add("H" + FormatSigned(highVal));
            }
            if (maxVal != 0)
            {
                parts.Add("M" + FormatSigned(maxVal));
            }
            return string.Join(",", parts.ToArray());
        }

        public static string FormatCurveShaperDisplaySummary(string csSpec)
        {
            if (string.IsNullOrEmpty(csSpec)) return string.Empty;
            int medVal;
            int highVal;
            int maxVal;
            ParseCurveShaperBands(csSpec, out medVal, out highVal, out maxVal);
            List<string> parts = new List<string>();
            if (medVal != 0)
            {
                parts.Add(string.Format(CultureInfo.InvariantCulture, "Med Freq {0}", FormatSigned(medVal)));
            }
            if (highVal != 0)
            {
                parts.Add(string.Format(CultureInfo.InvariantCulture, "High Freq {0}", FormatSigned(highVal)));
            }
            if (maxVal != 0)
            {
                parts.Add(string.Format(CultureInfo.InvariantCulture, "Max Freq {0}", FormatSigned(maxVal)));
            }
            if (parts.Count == 0)
            {
                return csSpec;
            }
            return string.Join("  •  ", parts.ToArray());
        }

        public static Dictionary<string, object> BuildCurveShaperStateDict(string csSpec)
        {
            string clean = (csSpec ?? string.Empty).Trim();
            if (string.IsNullOrEmpty(clean) || !HasNonZeroCurveShaperMargin(clean))
            {
                return null;
            }
            int medVal;
            int highVal;
            int maxVal;
            ParseCurveShaperBands(clean, out medVal, out highVal, out maxVal);
            Dictionary<string, object> cs = new Dictionary<string, object>();
            cs["tuned"] = true;
            cs["spec"] = clean;
            cs["medFreqFinal"] = medVal;
            cs["highFreqFinal"] = highVal;
            cs["maxFreqFinal"] = maxVal;
            return cs;
        }

        public static string NormalizeBiosVendorCode(string vendorOrCode)
        {
            string v = (vendorOrCode ?? string.Empty).Trim().ToUpperInvariant();
            if (v == "A" || v.IndexOf("ASUS", StringComparison.Ordinal) >= 0) return "A";
            if (v == "M" || v.IndexOf("MSI", StringComparison.Ordinal) >= 0 || v.IndexOf("MICRO-STAR", StringComparison.Ordinal) >= 0) return "M";
            if (v == "G" || v.IndexOf("GIGABYTE", StringComparison.Ordinal) >= 0 || v.IndexOf("AORUS", StringComparison.Ordinal) >= 0) return "G";
            if (v == "R" || v.IndexOf("ASROCK", StringComparison.Ordinal) >= 0) return "R";
            return "X";
        }

        public static BiosGuideInfo ResolveVendorBiosGuideByCode(string vendorCode)
        {
            string c = NormalizeBiosVendorCode(vendorCode);
            if (c == "A") return ResolveVendorBiosGuide("ASUS", string.Empty);
            if (c == "M") return ResolveVendorBiosGuide("MSI", string.Empty);
            if (c == "G") return ResolveVendorBiosGuide("Gigabyte", string.Empty);
            if (c == "R") return ResolveVendorBiosGuide("ASRock", string.Empty);
            return ResolveVendorBiosGuide(string.Empty, string.Empty);
        }

        public static string ExtractShortCpuTag(string cpuName)
        {
            if (string.IsNullOrEmpty(cpuName)) return string.Empty;
            Match m = Regex.Match(cpuName, @"\b(\d{4}[A-Za-z0-9]{0,4})\b");
            if (m.Success)
            {
                return m.Groups[1].Value.ToUpperInvariant();
            }
            string cleaned = cpuName.Replace("AMD ", string.Empty)
                .Replace("Ryzen ", string.Empty)
                .Replace("Processor", string.Empty)
                .Trim();
            StringBuilder sb = new StringBuilder();
            for (int i = 0; i < cleaned.Length && sb.Length < 12; i++)
            {
                char ch = cleaned[i];
                if (char.IsLetterOrDigit(ch) || ch == '-' || ch == '_')
                {
                    sb.Append(ch);
                }
            }
            return sb.ToString();
        }

        public static SavedProfileEntry BuildSavedProfileFromHistoryEntry(RunHistoryEntry entry)
        {
            return BuildSavedProfileFromHistoryEntry(entry, GetLiveCpuIdentity());
        }

        public static SavedProfileEntry BuildSavedProfileFromHistoryEntry(RunHistoryEntry entry, CpuIdentity liveCpu)
        {
            if (entry == null) return null;
            int[] offsets = ParseCoMapOffsets(entry.CoMap);
            if (offsets.Length == 0)
            {
                return null;
            }

            int physCores = entry.PhysicalCores > 0 ? entry.PhysicalCores : offsets.Length;
            int ccds = physCores >= 12 ? 2 : 1;
            string cpuName = string.IsNullOrEmpty(entry.CpuName) ? "AMD Ryzen AM5" : NormalizeWhitespace(entry.CpuName);
            bool isX3d = cpuName.IndexOf("X3D", StringComparison.OrdinalIgnoreCase) >= 0;
            double bclk = (entry.BclkMhz.HasValue && entry.BclkMhz.Value >= 95.0 && entry.BclkMhz.Value <= 120.0)
                ? Math.Round(entry.BclkMhz.Value, 2)
                : 100.0;
            string tuningProf = string.IsNullOrEmpty(entry.ProfileName) ? "Custom" : entry.ProfileName.Trim();
            string utcStamp = !string.IsNullOrEmpty(entry.CompletedUtc)
                ? entry.CompletedUtc
                : DateTime.UtcNow.ToString("O", CultureInfo.InvariantCulture);

            int maxCo = offsets[0];
            int coresPerCcdEntry = (ccds > 1) ? (int)Math.Ceiling(offsets.Length / (double)ccds) : offsets.Length;
            if (coresPerCcdEntry <= 0) coresPerCcdEntry = 8;
            Dictionary<string, object> coresDict = new Dictionary<string, object>();
            for (int i = 0; i < offsets.Length; i++)
            {
                int co = offsets[i];
                if (co > maxCo) maxCo = co;

                int ccdIdx = (ccds > 1 && i >= coresPerCcdEntry) ? 1 : 0;
                int slotInCcd = (ccdIdx == 0) ? i : (i - coresPerCcdEntry);
                Dictionary<string, object> cm = new Dictionary<string, object>();
                cm["logicalCore"] = i;
                cm["physicalSlot"] = Math.Max(0, slotInCcd);
                cm["ccd"] = ccdIdx;
                cm["cppcPerfRank"] = 0;
                cm["discoveredFinalCo"] = co;
                cm["userAdjustCo"] = 0;
                cm["finalRecommendedCo"] = co;
                coresDict[i.ToString(CultureInfo.InvariantCulture)] = cm;
            }

            int coMax = (bclk > 100.5 || maxCo > 5) ? Math.Min(30, Math.Max(15, maxCo)) : 5;
            Dictionary<string, object> hw = new Dictionary<string, object>();
            hw["cpuName"] = cpuName;
            hw["cpuid"] = entry.Cpuid ?? string.Empty;
            hw["physicalCores"] = physCores;
            hw["logicalThreads"] = physCores * 2;
            hw["ccds"] = ccds;
            hw["isX3d"] = isX3d;
            hw["bclkMhz"] = bclk;
            hw["mbVendor"] = string.Empty;
            hw["mbName"] = "AM5 Motherboard";
            hw["effectiveMaxTempC"] = 92.0;
            hw["coMax"] = coMax;
            if (entry.TruePeakFmaxMhz.HasValue && entry.TruePeakFmaxMhz.Value > 0)
            {
                hw["truePeakFmaxMhz"] = entry.TruePeakFmaxMhz.Value;
                hw["initialFmaxMhz"] = entry.TruePeakFmaxMhz.Value;
            }

            Dictionary<string, object> pbo = new Dictionary<string, object>();
            pbo["selectedName"] = (entry.PboPpt.HasValue && entry.PboPpt.Value > 0)
                ? string.Format(CultureInfo.InvariantCulture, "Manual_{0}W", entry.PboPpt.Value)
                : "BIOS_Current";
            pbo["ppt"] = (entry.PboPpt.HasValue && entry.PboPpt.Value > 0) ? (object)entry.PboPpt.Value : null;
            pbo["tdc"] = null;
            pbo["edc"] = null;
            pbo["fmaxMhz"] = (entry.TruePeakFmaxMhz.HasValue && entry.TruePeakFmaxMhz.Value > 0) ? (object)entry.TruePeakFmaxMhz.Value : null;

            Dictionary<string, object> prog = new Dictionary<string, object>();
            prog["phaseIndex"] = 8;
            prog["totalPhases"] = 8;
            prog["percentComplete"] = 100.0;
            prog["activeStageLabel"] = "Archived Tune History";

            string shortTag = ExtractShortCpuTag(cpuName);
            string displayName = !string.IsNullOrEmpty(shortTag)
                ? string.Format(CultureInfo.InvariantCulture, "{0} — {1} ({2:F1} MHz)", shortTag, tuningProf, bclk)
                : string.Format(CultureInfo.InvariantCulture, "{0} ({1:F1} MHz)", tuningProf, bclk);
            string slugSeed = !string.IsNullOrEmpty(entry.Id) ? (displayName + "-" + entry.Id) : displayName;
            string slug = SanitizeProfileSlug(slugSeed);

            Dictionary<string, object> rawState = new Dictionary<string, object>();
            rawState["schemaVersion"] = 2;
            rawState["status"] = "COMPLETED";
            rawState["simulated"] = false;
            rawState["profileName"] = tuningProf;
            rawState["currentPhase"] = "Phase7_FinalBenchmarkAndReport";
            rawState["completedUtc"] = utcStamp;
            rawState["updatedUtc"] = utcStamp;
            rawState["safetyBufferCo"] = 2;
            rawState["userSafetyAddCo"] = 0;
            rawState["activeProfileId"] = slug;
            rawState["activeProfileName"] = displayName;
            rawState["hardware"] = hw;
            rawState["pboEnvelope"] = pbo;
            rawState["progress"] = prog;
            rawState["cores"] = coresDict;

            if (entry.PeakTempC.HasValue && entry.PeakTempC.Value > 0.0)
            {
                Dictionary<string, object> acb = new Dictionary<string, object>();
                acb["peakTempC"] = entry.PeakTempC.Value;
                Dictionary<string, object> fb = new Dictionary<string, object>();
                fb["allCoreBench"] = acb;
                rawState["finalBench"] = fb;
            }
            if (!string.IsNullOrEmpty(entry.SiliconTier) || entry.SiliconTopPercent.HasValue)
            {
                Dictionary<string, object> sl = new Dictionary<string, object>();
                sl["tier"] = entry.SiliconTier ?? string.Empty;
                if (entry.SiliconTopPercent.HasValue)
                {
                    sl["topPercent"] = entry.SiliconTopPercent.Value;
                    sl["percentile"] = Math.Max(1, Math.Min(99, 100 - (int)Math.Round(entry.SiliconTopPercent.Value)));
                }
                rawState["siliconLottery"] = sl;
            }

            string notes = entry.SoakHours > 0.0
                ? string.Format(CultureInfo.InvariantCulture, "From Tune History ({0} • {1:F2}h soak)", FormatShortUtc(utcStamp), entry.SoakHours)
                : string.Format(CultureInfo.InvariantCulture, "From Tune History ({0})", FormatShortUtc(utcStamp));

            Dictionary<string, object> doc = BuildSavedProfileDocument(
                rawState,
                slug,
                displayName,
                notes,
                bclk,
                utcStamp,
                string.Empty);

            return ParseSavedProfileDict(doc, string.Empty, liveCpu ?? GetLiveCpuIdentity());
        }

        private static string ResolveUniqueProfileSlug(string profilesDir, string preferredSlug)
        {
            string baseSlug = SanitizeProfileSlug(preferredSlug);
            if (string.IsNullOrEmpty(profilesDir)) return baseSlug;
            string candidatePath = ResolveSafeProfilePath(profilesDir, baseSlug);
            if (string.IsNullOrEmpty(candidatePath) || !File.Exists(candidatePath))
            {
                return baseSlug;
            }
            for (int n = 2; n <= 99; n++)
            {
                string suffix = "-" + n.ToString(CultureInfo.InvariantCulture);
                int maxBase = 63 - suffix.Length;
                string stem = baseSlug.Length > maxBase ? baseSlug.Substring(0, maxBase).TrimEnd('-') : baseSlug;
                string cand = SanitizeProfileSlug(stem + suffix);
                string p = ResolveSafeProfilePath(profilesDir, cand);
                if (!string.IsNullOrEmpty(p) && !File.Exists(p))
                {
                    return cand;
                }
            }
            return baseSlug;
        }

        private static Dictionary<string, object> EnsureRawStateForProfile(SavedProfileEntry profile)
        {
            if (profile == null) return null;
            if (profile.RawState != null && GetDict(profile.RawState, "cores") != null)
            {
                Dictionary<string, object> copy = new Dictionary<string, object>(profile.RawState);
                return copy;
            }

            int[] offsets = ExtractCoreOffsets(profile);
            if (offsets.Length == 0) return null;

            int physCores = profile.PhysicalCores > 0 ? profile.PhysicalCores : offsets.Length;
            int ccds = Math.Max(1, profile.Ccds > 0 ? profile.Ccds : (physCores >= 12 ? 2 : 1));
            double bclk = (profile.BclkMhz >= 95.0 && profile.BclkMhz <= 120.0) ? Math.Round(profile.BclkMhz, 2) : 100.0;
            int maxCo = offsets[0];
            int coresPerCcdProf = (ccds > 1) ? (int)Math.Ceiling(offsets.Length / (double)ccds) : offsets.Length;
            if (coresPerCcdProf <= 0) coresPerCcdProf = 8;
            Dictionary<string, object> coresDict = new Dictionary<string, object>();
            for (int i = 0; i < offsets.Length; i++)
            {
                int co = offsets[i];
                if (co > maxCo) maxCo = co;
                int ccdIdx = (ccds > 1 && i >= coresPerCcdProf) ? 1 : 0;
                int slotInCcd = (ccdIdx == 0) ? i : (i - coresPerCcdProf);
                Dictionary<string, object> cm = new Dictionary<string, object>();
                cm["logicalCore"] = i;
                cm["physicalSlot"] = Math.Max(0, slotInCcd);
                cm["ccd"] = ccdIdx;
                cm["cppcPerfRank"] = 0;
                cm["discoveredFinalCo"] = co;
                cm["userAdjustCo"] = 0;
                cm["finalRecommendedCo"] = co;
                coresDict[i.ToString(CultureInfo.InvariantCulture)] = cm;
            }

            Dictionary<string, object> hw = new Dictionary<string, object>();
            hw["cpuName"] = string.IsNullOrEmpty(profile.CpuName) ? "AMD Ryzen AM5" : profile.CpuName;
            hw["cpuid"] = profile.Cpuid ?? string.Empty;
            hw["physicalCores"] = physCores;
            hw["logicalThreads"] = physCores * 2;
            hw["ccds"] = ccds;
            hw["isX3d"] = profile.IsX3d;
            hw["bclkMhz"] = bclk;
            hw["mbVendor"] = string.Empty;
            hw["mbName"] = "AM5 Motherboard";
            hw["effectiveMaxTempC"] = 92.0;
            hw["coMax"] = (bclk > 100.5 || maxCo > 5) ? Math.Min(30, Math.Max(15, maxCo)) : 5;

            Dictionary<string, object> pbo = new Dictionary<string, object>();
            pbo["selectedName"] = string.IsNullOrEmpty(profile.PboMode) ? "BIOS_Current" : profile.PboMode;
            pbo["ppt"] = profile.PboPpt.HasValue ? (object)profile.PboPpt.Value : null;
            pbo["tdc"] = profile.PboTdc.HasValue ? (object)profile.PboTdc.Value : null;
            pbo["edc"] = profile.PboEdc.HasValue ? (object)profile.PboEdc.Value : null;
            pbo["fmaxMhz"] = profile.FmaxMhz.HasValue ? (object)profile.FmaxMhz.Value : null;

            string utc = string.IsNullOrEmpty(profile.SavedUtc)
                ? DateTime.UtcNow.ToString("O", CultureInfo.InvariantCulture)
                : profile.SavedUtc;

            Dictionary<string, object> state = new Dictionary<string, object>();
            state["schemaVersion"] = 2;
            state["status"] = "COMPLETED";
            state["simulated"] = false;
            state["profileName"] = string.IsNullOrEmpty(profile.TuningProfile) ? "Custom" : profile.TuningProfile;
            state["currentPhase"] = "Phase7_FinalBenchmarkAndReport";
            state["completedUtc"] = utc;
            state["updatedUtc"] = utc;
            state["safetyBufferCo"] = 2;
            state["userSafetyAddCo"] = 0;
            state["hardware"] = hw;
            state["pboEnvelope"] = pbo;
            state["cores"] = coresDict;
            return state;
        }

        public static SavedProfileEntry SaveProfileEntry(
            SavedProfileEntry profile,
            string profilesDir,
            CpuIdentity liveCpu,
            out string errorMsg)
        {
            errorMsg = string.Empty;
            if (profile == null)
            {
                errorMsg = "No profile provided to save.";
                return null;
            }
            if (string.IsNullOrEmpty(profilesDir))
            {
                errorMsg = "Profiles directory is not configured.";
                return null;
            }

            Dictionary<string, object> rawState = EnsureRawStateForProfile(profile);
            if (rawState == null)
            {
                errorMsg = "Profile does not contain valid per-core Curve Optimizer data.";
                return null;
            }

            string preferredSlug = !string.IsNullOrEmpty(profile.Id)
                ? profile.Id
                : SanitizeProfileSlug(profile.Name);
            string finalSlug = ResolveUniqueProfileSlug(profilesDir, preferredSlug);
            string targetPath = ResolveSafeProfilePath(profilesDir, finalSlug);
            if (string.IsNullOrEmpty(targetPath))
            {
                errorMsg = "Could not build a safe filename for the saved profile.";
                return null;
            }

            string savedUtc = !string.IsNullOrEmpty(profile.SavedUtc)
                ? profile.SavedUtc
                : DateTime.UtcNow.ToString("O", CultureInfo.InvariantCulture);

            Dictionary<string, object> doc = BuildSavedProfileDocument(
                rawState,
                finalSlug,
                string.IsNullOrEmpty(profile.Name) ? finalSlug : profile.Name,
                profile.Notes ?? string.Empty,
                profile.BclkMhz > 0 ? profile.BclkMhz : 100.0,
                savedUtc,
                profile.CloudSyncedUtc ?? string.Empty);

            try
            {
                WriteTextAtomic(targetPath, CreateSerializer().Serialize(doc));
                return ParseSavedProfileDict(doc, targetPath, liveCpu ?? GetLiveCpuIdentity());
            }
            catch (Exception ex)
            {
                errorMsg = "Failed to save profile: " + ex.Message;
                return null;
            }
        }

        public static SavedProfileEntry RestoreCloudProfileToVault(
            CloudVaultProfile cloudProf,
            string profilesDir,
            CpuIdentity liveCpu,
            out string errorMsg)
        {
            errorMsg = string.Empty;
            if (cloudProf == null)
            {
                errorMsg = "No cloud profile provided.";
                return null;
            }
            Dictionary<string, object> stateDict = ReconstructStateFromCloudVaultProfile(cloudProf);
            IDictionary<string, object> coresDict = GetDict(stateDict, "cores");
            if (coresDict == null || coresDict.Count == 0)
            {
                errorMsg = "Transferred cloud profile does not contain valid per-core offsets.";
                return null;
            }

            string baseSlug = !string.IsNullOrEmpty(cloudProf.ProfileSlug)
                ? cloudProf.ProfileSlug
                : SanitizeProfileSlug(cloudProf.ProfileLabel);
            double bclk = cloudProf.BclkMhz.HasValue ? cloudProf.BclkMhz.Value : 100.0;
            Dictionary<string, object> previewDoc = BuildSavedProfileDocument(
                stateDict,
                baseSlug,
                string.IsNullOrEmpty(cloudProf.ProfileLabel) ? baseSlug : cloudProf.ProfileLabel,
                cloudProf.Notes ?? string.Empty,
                bclk,
                cloudProf.UpdatedUtc,
                cloudProf.UpdatedUtc);
            SavedProfileEntry entry = ParseSavedProfileDict(previewDoc, string.Empty, liveCpu ?? GetLiveCpuIdentity());
            return SaveProfileEntry(entry, profilesDir, liveCpu ?? GetLiveCpuIdentity(), out errorMsg);
        }

        public static string BuildBiosCopyText(SavedProfileEntry profile, BiosGuideInfo guide)
        {
            if (profile == null) return string.Empty;
            BiosGuideInfo g = guide ?? ResolveVendorBiosGuide(string.Empty, string.Empty);
            int[] offsets = ExtractCoreOffsets(profile);
            double effTemp = 92.0;
            if (profile.RawState != null)
            {
                IDictionary<string, object> hw = GetDict(profile.RawState, "hardware");
                if (hw != null)
                {
                    double t = GetDouble(hw, "effectiveMaxTempC", 92.0);
                    if (t >= 60.0 && t <= 105.0) effTemp = t;
                }
            }

            StringBuilder sb = new StringBuilder();
            sb.AppendFormat(CultureInfo.InvariantCulture, "Undervolty BIOS Entry Guide ({0})\r\n", g.Vendor);
            sb.AppendFormat(CultureInfo.InvariantCulture, "Profile: {0} | CPU: {1} ({2}C)\r\n",
                string.IsNullOrEmpty(profile.Name) ? "Saved Tune" : profile.Name,
                string.IsNullOrEmpty(profile.CpuName) ? "AMD Ryzen AM5" : profile.CpuName,
                profile.PhysicalCores > 0 ? profile.PhysicalCores : offsets.Length);
            sb.AppendFormat(CultureInfo.InvariantCulture, "BCLK: {0:F1} MHz | Depth: {1} | Avg CO: {2:F1}\r\n",
                profile.BclkMhz > 0 ? profile.BclkMhz : 100.0,
                string.IsNullOrEmpty(profile.TuningProfile) ? "Custom" : profile.TuningProfile,
                profile.AvgCo);
            sb.AppendFormat(CultureInfo.InvariantCulture, "Entry Key: {0}\r\n", g.EntryKey);
            sb.AppendFormat(CultureInfo.InvariantCulture, "Curve Optimizer Path: {0}\r\n", g.CurveOptimizerPath);
            if (profile.PboPpt.HasValue && profile.PboPpt.Value > 0)
            {
                sb.AppendFormat(CultureInfo.InvariantCulture, "PBO Limits: Manual (PPT={0}W) | Thermal Cap: {1:F0}C\r\n",
                    profile.PboPpt.Value, effTemp);
            }
            else
            {
                sb.AppendFormat(CultureInfo.InvariantCulture, "PBO Limits: Motherboard / BIOS Current | Thermal Cap: {0:F0}C\r\n", effTemp);
            }
            string csSpec = ExtractCurveShaperSpec(profile);
            if (!string.IsNullOrEmpty(csSpec))
            {
                sb.AppendFormat(CultureInfo.InvariantCulture, "Zen 5 Curve Shaper: {0} ({1})\r\n",
                    FormatCurveShaperDisplaySummary(csSpec), csSpec);
            }
            sb.AppendLine("Per-Core Curve Optimizer:");
            int ccds = Math.Max(1, profile.Ccds > 0 ? profile.Ccds : (offsets.Length >= 12 ? 2 : 1));
            for (int i = 0; i < offsets.Length; i++)
            {
                int co = offsets[i];
                string sign = co <= 0 ? "Negative" : "Positive";
                int ccdIdx = (ccds > 1 && i >= (offsets.Length / ccds)) ? 1 : 0;
                sb.AppendFormat(CultureInfo.InvariantCulture, "  Core {0,2} (CCD {1}): {2} {3}\r\n",
                    i, ccdIdx, sign, Math.Abs(co));
            }
            sb.AppendFormat(CultureInfo.InvariantCulture, "Save & Exit: {0}\r\n", g.SaveKey);
            return sb.ToString();
        }

        public static string BuildAnywhereBiosQrUrl(SavedProfileEntry profile, string vendorCode)
        {
            return BuildAnywhereBiosQrUrl(profile, vendorCode, string.Empty);
        }

        public static string BuildAnywhereBiosQrUrl(SavedProfileEntry profile, string vendorCode, string shareCode)
        {
            const int maxQrBytes = 130;
            const string baseUrl = "https://undervolty-api.undervolty.workers.dev/b";
            string vCode = NormalizeBiosVendorCode(vendorCode);
            if (vCode == "X") vCode = "A";

            int[] offsets = ExtractCoreOffsets(profile);
            int count = Math.Min(32, offsets.Length);
            StringBuilder hex = new StringBuilder(count * 2);
            for (int i = 0; i < count; i++)
            {
                int clamped = Math.Max(-60, Math.Min(30, offsets[i]));
                hex.Append((clamped + 128).ToString("x2", CultureInfo.InvariantCulture));
            }

            int thermalCapC = 92;
            if (profile != null && profile.RawState != null)
            {
                IDictionary<string, object> hw = GetDict(profile.RawState, "hardware");
                if (hw != null)
                {
                    double t = GetDouble(hw, "effectiveMaxTempC", 92.0);
                    if (t >= 60.0 && t <= 105.0)
                    {
                        thermalCapC = (int)Math.Round(t);
                    }
                }
            }

            string url = string.Format(
                CultureInfo.InvariantCulture,
                "{0}?v={1}&h={2}&t={3}",
                baseUrl,
                vCode,
                hex.ToString(),
                thermalCapC);

            if (profile == null)
            {
                return url;
            }

            // Optional params added greedily while staying compact (<= 130 UTF-8 bytes; QrMatrix supports V1-V10 up to 271B)
            double bclk = (profile.BclkMhz >= 95.0 && profile.BclkMhz <= 120.0) ? Math.Round(profile.BclkMhz, 2) : 100.0;
            string bclkStr = Math.Abs(bclk - Math.Round(bclk)) < 0.01
                ? ((int)Math.Round(bclk)).ToString(CultureInfo.InvariantCulture)
                : bclk.ToString("0.##", CultureInfo.InvariantCulture);
            url = TryAppendQrQueryParam(url, "&b=" + bclkStr, maxQrBytes);

            string cpuTag = ExtractShortCpuTag(profile.CpuName);
            if (!string.IsNullOrEmpty(cpuTag))
            {
                url = TryAppendQrQueryParam(url, "&cpu=" + Uri.EscapeDataString(cpuTag), maxQrBytes);
            }

            string csCompact = FormatCompactCurveShaperQueryParam(ExtractCurveShaperSpec(profile));
            if (!string.IsNullOrEmpty(csCompact))
            {
                url = TryAppendQrQueryParam(url, "&cs=" + csCompact, maxQrBytes);
            }

            string normShare;
            if (!string.IsNullOrEmpty(shareCode) && TryNormalizeCloudShareCode(shareCode, out normShare))
            {
                url = TryAppendQrQueryParam(url, "&code=" + normShare, maxQrBytes);
            }

            if (profile.PboPpt.HasValue && profile.PboPpt.Value > 0 && profile.PboPpt.Value <= 400)
            {
                url = TryAppendQrQueryParam(url, "&p=" + profile.PboPpt.Value.ToString(CultureInfo.InvariantCulture), maxQrBytes);
            }

            string shortName = StripLocalPathsForCloud(profile.Name);
            if (!string.IsNullOrEmpty(shortName))
            {
                if (shortName.Length > 18) shortName = shortName.Substring(0, 18).Trim();
                string escName = Uri.EscapeDataString(shortName);
                url = TryAppendQrQueryParam(url, "&n=" + escName, maxQrBytes);
            }

            return url;
        }

        private static string TryAppendQrQueryParam(string currentUrl, string suffix, int maxBytes)
        {
            if (string.IsNullOrEmpty(suffix)) return currentUrl;
            string candidate = currentUrl + suffix;
            if (Encoding.UTF8.GetByteCount(candidate) <= maxBytes)
            {
                return candidate;
            }
            return currentUrl;
        }

        public static string EncodeOfflineTransferCode(SavedProfileEntry profile)
        {
            if (profile == null) return string.Empty;
            int[] offsets = ExtractCoreOffsets(profile);
            if (offsets.Length == 0) return string.Empty;

            int safetyBuf = 2;
            if (profile.RawState != null)
            {
                safetyBuf = Math.Max(0, Math.Min(15, GetInt(profile.RawState, "safetyBufferCo", 2)));
            }

            string name = StripLocalPathsForCloud(profile.Name);
            if (name.Length > 100) name = name.Substring(0, 100).Trim();
            string cpu = StripLocalPathsForCloud(profile.CpuName);
            if (cpu.Length > 100) cpu = cpu.Substring(0, 100).Trim();
            string notes = StripLocalPathsForCloud(profile.Notes);
            if (notes.Length > 280) notes = notes.Substring(0, 280).Trim();
            string csSpec = StripLocalPathsForCloud(ExtractCurveShaperSpec(profile));

            Dictionary<string, object> compact = new Dictionary<string, object>();
            compact["v"] = 1;
            compact["n"] = string.IsNullOrEmpty(name) ? "Transferred Tune" : name;
            compact["cpu"] = string.IsNullOrEmpty(cpu) ? "AMD Ryzen AM5" : cpu;
            compact["id"] = NormalizeCpuid8(profile.Cpuid);
            compact["pc"] = Math.Max(1, Math.Min(64, profile.PhysicalCores > 0 ? profile.PhysicalCores : offsets.Length));
            compact["b"] = Math.Round((profile.BclkMhz >= 95.0 && profile.BclkMhz <= 120.0) ? profile.BclkMhz : 100.0, 2);
            compact["tp"] = string.IsNullOrEmpty(profile.TuningProfile) ? "Custom" : StripLocalPathsForCloud(profile.TuningProfile);
            compact["sb"] = safetyBuf;
            compact["pm"] = string.IsNullOrEmpty(profile.PboMode) ? "BIOS_Current" : StripLocalPathsForCloud(profile.PboMode);
            compact["ppt"] = (profile.PboPpt.HasValue && profile.PboPpt.Value > 0) ? (object)Math.Min(500, profile.PboPpt.Value) : null;
            compact["fm"] = (profile.FmaxMhz.HasValue && profile.FmaxMhz.Value > 0) ? (object)Math.Min(7500, profile.FmaxMhz.Value) : null;
            compact["nt"] = notes;
            compact["cs"] = csSpec;
            compact["co"] = offsets;
            if (profile.RawState != null)
            {
                IDictionary<string, object> hwEnc = GetDict(profile.RawState, "hardware");
                if (hwEnc != null)
                {
                    double tcVal = GetDouble(hwEnc, "effectiveMaxTempC", 0.0);
                    if (tcVal >= 60.0 && tcVal <= 105.0)
                    {
                        compact["tc"] = (int)Math.Round(tcVal);
                    }
                }
            }

            string json = CreateSerializer().Serialize(compact);
            byte[] utf8 = new UTF8Encoding(false).GetBytes(json);

            byte[] deflated;
            using (MemoryStream outMs = new MemoryStream())
            {
                using (DeflateStream ds = new DeflateStream(outMs, CompressionMode.Compress, true))
                {
                    ds.Write(utf8, 0, utf8.Length);
                }
                deflated = outMs.ToArray();
            }

            string b64 = Convert.ToBase64String(deflated)
                .Replace('+', '-')
                .Replace('/', '_')
                .TrimEnd('=');
            return "UV1:" + b64;
        }

        public static bool TryDecodeOfflineTransferCode(string rawCode, out SavedProfileEntry profile, out string error)
        {
            return TryDecodeOfflineTransferCode(rawCode, GetLiveCpuIdentity(), out profile, out error);
        }

        public static bool TryDecodeOfflineTransferCode(string rawCode, CpuIdentity liveCpu, out SavedProfileEntry profile, out string error)
        {
            profile = null;
            error = string.Empty;

            if (string.IsNullOrEmpty(rawCode))
            {
                error = "Please paste a UV1:... offline transfer code.";
                return false;
            }

            StringBuilder cleaned = new StringBuilder(rawCode.Length);
            for (int i = 0; i < rawCode.Length; i++)
            {
                if (!char.IsWhiteSpace(rawCode[i]))
                {
                    cleaned.Append(rawCode[i]);
                }
            }
            string compactCode = cleaned.ToString();
            if (!compactCode.StartsWith("UV1:", StringComparison.OrdinalIgnoreCase))
            {
                error = "Offline transfer codes must start with 'UV1:'.";
                return false;
            }
            if (compactCode.Length <= 4 || compactCode.Length > 8192)
            {
                error = "Offline transfer code length is invalid.";
                return false;
            }

            string payloadB64Url = compactCode.Substring(4);
            if ((payloadB64Url.Length % 4) == 1)
            {
                error = "Offline transfer code is corrupted or truncated.";
                return false;
            }
            string stdB64 = payloadB64Url.Replace('-', '+').Replace('_', '/');
            int mod = stdB64.Length % 4;
            if (mod == 2) stdB64 += "==";
            else if (mod == 3) stdB64 += "=";

            byte[] compressed;
            try
            {
                compressed = Convert.FromBase64String(stdB64);
            }
            catch
            {
                error = "Offline transfer code contains invalid Base64 characters.";
                return false;
            }

            string json;
            try
            {
                const int maxDecompressedBytes = 65536;
                using (MemoryStream inMs = new MemoryStream(compressed))
                using (DeflateStream ds = new DeflateStream(inMs, CompressionMode.Decompress))
                using (MemoryStream outMs = new MemoryStream())
                {
                    byte[] buf = new byte[4096];
                    int total = 0;
                    int read;
                    while ((read = ds.Read(buf, 0, buf.Length)) > 0)
                    {
                        total += read;
                        if (total > maxDecompressedBytes)
                        {
                            error = "Offline transfer code payload exceeds safety size limit.";
                            return false;
                        }
                        outMs.Write(buf, 0, read);
                    }
                    json = Encoding.UTF8.GetString(outMs.ToArray());
                }
            }
            catch
            {
                error = "Could not decompress offline transfer code — make sure the entire UV1:... string was copied.";
                return false;
            }

            IDictionary<string, object> doc = ParseJsonObject(json);
            if (doc == null)
            {
                error = "Offline transfer code does not contain valid JSON.";
                return false;
            }

            int ver = GetInt(doc, "v", 0);
            if (ver != 1)
            {
                error = string.Format(CultureInfo.InvariantCulture, "Unsupported offline transfer code version ({0}).", ver);
                return false;
            }

            object coObj;
            if (!TryGetValueIgnoreCase(doc, "co", out coObj) || !(coObj is object[]))
            {
                error = "Offline transfer code is missing per-core Curve Optimizer values.";
                return false;
            }
            object[] rawCoArr = (object[])coObj;
            if (rawCoArr.Length == 0 || rawCoArr.Length > 64)
            {
                error = "Offline transfer code has an invalid core count.";
                return false;
            }

            int[] offsets = new int[rawCoArr.Length];
            for (int i = 0; i < rawCoArr.Length; i++)
            {
                try
                {
                    int val = Convert.ToInt32(rawCoArr[i], CultureInfo.InvariantCulture);
                    offsets[i] = Math.Max(-60, Math.Min(30, val));
                }
                catch
                {
                    error = "Offline transfer code contains a non-numeric CO offset.";
                    return false;
                }
            }

            string name = StripLocalPathsForCloud(GetString(doc, "n", "Transferred Tune"));
            if (string.IsNullOrEmpty(name)) name = "Transferred Tune";
            if (name.Length > 100) name = name.Substring(0, 100).Trim();

            string cpuName = StripLocalPathsForCloud(GetString(doc, "cpu", "AMD Ryzen AM5"));
            if (string.IsNullOrEmpty(cpuName)) cpuName = "AMD Ryzen AM5";
            if (cpuName.Length > 100) cpuName = cpuName.Substring(0, 100).Trim();

            string cpuid = NormalizeCpuid8(GetString(doc, "id", string.Empty));
            int physCores = Math.Max(offsets.Length, Math.Min(64, GetInt(doc, "pc", offsets.Length)));
            if (physCores != offsets.Length) physCores = offsets.Length;
            int ccds = physCores >= 12 ? 2 : 1;
            bool isX3d = cpuName.IndexOf("X3D", StringComparison.OrdinalIgnoreCase) >= 0;

            double bclkRaw = GetDouble(doc, "b", 100.0);
            double bclk = (bclkRaw >= 95.0 && bclkRaw <= 120.0) ? Math.Round(bclkRaw, 2) : 100.0;
            string tuningProf = StripLocalPathsForCloud(GetString(doc, "tp", "Custom"));
            if (string.IsNullOrEmpty(tuningProf)) tuningProf = "Custom";
            int safetyBuf = Math.Max(0, Math.Min(15, GetInt(doc, "sb", 2)));
            string pboMode = StripLocalPathsForCloud(GetString(doc, "pm", "BIOS_Current"));
            if (string.IsNullOrEmpty(pboMode)) pboMode = "BIOS_Current";

            int? ppt = GetNullableInt(doc, "ppt");
            if (ppt.HasValue && (ppt.Value <= 0 || ppt.Value > 500)) ppt = null;
            int? fmax = GetNullableInt(doc, "fm");
            if (fmax.HasValue && (fmax.Value < 1000 || fmax.Value > 7500)) fmax = null;

            string notes = StripLocalPathsForCloud(GetString(doc, "nt", string.Empty));
            if (notes.Length > 280) notes = notes.Substring(0, 280).Trim();
            string csSpec = StripLocalPathsForCloud(GetString(doc, "cs", string.Empty));

            int maxCo = offsets[0];
            int coresPerCcdUv1 = (ccds > 1) ? (int)Math.Ceiling(offsets.Length / (double)ccds) : offsets.Length;
            if (coresPerCcdUv1 <= 0) coresPerCcdUv1 = 8;
            bool isZen5Uv1 = !string.IsNullOrEmpty(csSpec)
                || cpuid.StartsWith("0x00B", StringComparison.OrdinalIgnoreCase)
                || Regex.IsMatch(cpuName, @"\b9\d{3}\b");
            bool isUsbUv1 = notes.IndexOf("Undervolty USB", StringComparison.OrdinalIgnoreCase) >= 0
                || name.IndexOf("USB", StringComparison.OrdinalIgnoreCase) >= 0;
            int? rawTcUv1 = GetNullableInt(doc, "tc");
            double effTempUv1 = (rawTcUv1.HasValue && rawTcUv1.Value >= 60 && rawTcUv1.Value <= 105)
                ? (double)rawTcUv1.Value
                : (isUsbUv1
                    ? ((isX3d && !isZen5Uv1) ? 89.0 : 95.0)
                    : (isX3d ? (isZen5Uv1 ? 90.0 : 87.0) : 92.0));

            Dictionary<string, object> coresDict = new Dictionary<string, object>();
            for (int i = 0; i < offsets.Length; i++)
            {
                int co = offsets[i];
                if (co > maxCo) maxCo = co;
                int ccdIdx = (ccds > 1 && i >= coresPerCcdUv1) ? 1 : 0;
                int slotInCcd = (ccdIdx == 0) ? i : (i - coresPerCcdUv1);
                Dictionary<string, object> cm = new Dictionary<string, object>();
                cm["logicalCore"] = i;
                cm["physicalSlot"] = Math.Max(0, slotInCcd);
                cm["ccd"] = ccdIdx;
                cm["cppcPerfRank"] = 0;
                cm["discoveredFinalCo"] = co;
                cm["userAdjustCo"] = 0;
                cm["finalRecommendedCo"] = co;
                coresDict[i.ToString(CultureInfo.InvariantCulture)] = cm;
            }

            Dictionary<string, object> hw = new Dictionary<string, object>();
            hw["cpuName"] = cpuName;
            hw["cpuid"] = cpuid;
            hw["physicalCores"] = physCores;
            hw["logicalThreads"] = physCores * 2;
            hw["ccds"] = ccds;
            hw["isX3d"] = isX3d;
            hw["archGeneration"] = isZen5Uv1 ? "Zen5" : "Zen4";
            hw["bclkMhz"] = bclk;
            hw["mbVendor"] = string.Empty;
            hw["mbName"] = "AM5 Motherboard";
            hw["effectiveMaxTempC"] = effTempUv1;
            hw["coMax"] = (bclk > 100.5 || maxCo > 5) ? Math.Min(30, Math.Max(15, maxCo)) : 5;
            if (fmax.HasValue)
            {
                hw["initialFmaxMhz"] = fmax.Value;
                hw["truePeakFmaxMhz"] = fmax.Value;
            }

            Dictionary<string, object> pbo = new Dictionary<string, object>();
            pbo["selectedName"] = pboMode;
            pbo["ppt"] = ppt.HasValue ? (object)ppt.Value : null;
            pbo["tdc"] = null;
            pbo["edc"] = null;
            pbo["fmaxMhz"] = fmax.HasValue ? (object)fmax.Value : null;

            Dictionary<string, object> prog = new Dictionary<string, object>();
            prog["phaseIndex"] = 8;
            prog["totalPhases"] = 8;
            prog["percentComplete"] = 100.0;
            prog["activeStageLabel"] = "Imported via Offline Transfer Code";

            string utcNow = DateTime.UtcNow.ToString("O", CultureInfo.InvariantCulture);
            string slug = SanitizeProfileSlug(name);

            Dictionary<string, object> rawState = new Dictionary<string, object>();
            rawState["schemaVersion"] = 2;
            rawState["status"] = "COMPLETED";
            rawState["simulated"] = false;
            rawState["profileName"] = tuningProf;
            rawState["currentPhase"] = "Phase7_FinalBenchmarkAndReport";
            rawState["completedUtc"] = utcNow;
            rawState["updatedUtc"] = utcNow;
            rawState["safetyBufferCo"] = safetyBuf;
            rawState["userSafetyAddCo"] = 0;
            rawState["activeProfileId"] = slug;
            rawState["activeProfileName"] = name;
            rawState["hardware"] = hw;
            rawState["pboEnvelope"] = pbo;
            rawState["progress"] = prog;
            rawState["cores"] = coresDict;

            Dictionary<string, object> csDict = BuildCurveShaperStateDict(csSpec);
            if (csDict != null)
            {
                rawState["curveShaper"] = csDict;
            }

            Dictionary<string, object> profDoc = BuildSavedProfileDocument(
                rawState,
                slug,
                name,
                notes,
                bclk,
                utcNow,
                string.Empty);

            profile = ParseSavedProfileDict(profDoc, string.Empty, liveCpu ?? GetLiveCpuIdentity());
            if (profile == null)
            {
                error = "Failed to build profile from offline transfer code.";
                return false;
            }
            return true;
        }

        public static bool TryNormalizeCloudShareCode(string rawCode, out string normalizedCode)
        {
            normalizedCode = string.Empty;
            if (string.IsNullOrEmpty(rawCode)) return false;

            string s = rawCode.Trim().ToUpperInvariant();
            if (s.StartsWith("UV-", StringComparison.Ordinal) ||
                s.StartsWith("UV:", StringComparison.Ordinal) ||
                s.StartsWith("UV ", StringComparison.Ordinal))
            {
                s = s.Substring(3).Trim();
            }

            StringBuilder alnum = new StringBuilder(8);
            for (int i = 0; i < s.Length; i++)
            {
                char ch = s[i];
                if (ch == '-' || ch == ' ' || ch == '\t' || ch == '\r' || ch == '\n')
                {
                    continue;
                }
                if ((ch >= 'A' && ch <= 'Z') || (ch >= '0' && ch <= '9'))
                {
                    alnum.Append(ch);
                }
                else
                {
                    return false;
                }
            }

            if (alnum.Length != 8)
            {
                return false;
            }

            string clean = alnum.ToString();
            normalizedCode = clean.Substring(0, 4) + "-" + clean.Substring(4, 4);
            return true;
        }

        public static bool ShareProfileToCloudCode(
            SavedProfileEntry profile,
            out string shareCode,
            out string expiresUtc,
            out string error)
        {
            shareCode = string.Empty;
            expiresUtc = string.Empty;
            error = string.Empty;

            if (profile == null)
            {
                error = "No profile selected to share.";
                return false;
            }

            SavedProfileEntry shareTarget = profile;
            if (shareTarget.RawState == null)
            {
                Dictionary<string, object> synthRaw = EnsureRawStateForProfile(profile);
                if (synthRaw != null)
                {
                    Dictionary<string, object> doc = BuildSavedProfileDocument(
                        synthRaw,
                        SanitizeProfileSlug(string.IsNullOrEmpty(profile.Id) ? profile.Name : profile.Id),
                        profile.Name,
                        profile.Notes,
                        profile.BclkMhz > 0 ? profile.BclkMhz : 100.0,
                        profile.SavedUtc,
                        profile.CloudSyncedUtc);
                    shareTarget = ParseSavedProfileDict(doc, profile.FilePath, GetLiveCpuIdentity());
                }
            }

            Dictionary<string, object> payload = BuildCloudVaultSavePayload(shareTarget, string.Empty);
            payload.Remove("vaultHash");
            object coresVal;
            if (!payload.TryGetValue("cores", out coresVal) || !(coresVal is object[]) || ((object[])coresVal).Length == 0)
            {
                error = "Profile does not contain valid per-core Curve Optimizer values.";
                return false;
            }

            int status;
            string reqErr;
            IDictionary<string, object> resp = PostCloudVaultJson("share", payload, 12000, out status, out reqErr);
            if (resp == null || !GetBool(resp, "ok", false))
            {
                error = string.IsNullOrEmpty(reqErr) ? "Could not generate an 8-character transfer code." : reqErr;
                return false;
            }

            shareCode = GetString(resp, "shareCode", string.Empty).Trim();
            expiresUtc = GetString(resp, "expiresUtc", string.Empty).Trim();
            if (string.IsNullOrEmpty(shareCode))
            {
                error = "Cloud service returned an empty transfer code.";
                return false;
            }
            return true;
        }

        public static bool ClaimProfileFromCloudCode(
            string rawCode,
            out CloudVaultProfile claimedProfile,
            out string normalizedCode,
            out string error)
        {
            claimedProfile = null;
            normalizedCode = string.Empty;
            error = string.Empty;

            if (!TryNormalizeCloudShareCode(rawCode, out normalizedCode))
            {
                error = "Enter an 8-character transfer code (e.g. ABCD-EFGH) or an offline UV1:... code.";
                return false;
            }

            Dictionary<string, object> payload = new Dictionary<string, object>();
            payload["shareCode"] = normalizedCode;

            int status;
            string reqErr;
            IDictionary<string, object> resp = PostCloudVaultJson("claim", payload, 12000, out status, out reqErr);
            if (resp == null || !GetBool(resp, "ok", false))
            {
                if (status == 404)
                {
                    error = string.Format(CultureInfo.InvariantCulture, "Transfer code '{0}' was not found or has expired.", normalizedCode);
                }
                else
                {
                    error = string.IsNullOrEmpty(reqErr) ? "Could not claim transfer code." : reqErr;
                }
                return false;
            }

            IDictionary<string, object> profDict = GetDict(resp, "profile");
            if (profDict == null)
            {
                error = "Transfer code response did not contain profile data.";
                return false;
            }

            claimedProfile = ParseCloudVaultProfile(profDict);
            if (claimedProfile == null)
            {
                error = "Could not parse transferred profile data.";
                return false;
            }
            return true;
        }

        public static void ApplySampleShowcase(AppSnapshot snap)
        {
            UndervoltyState st = new UndervoltyState();
            st.HasState = true;
            st.IsSampleShowcase = true;
            st.Status = "COMPLETED";
            st.ProfileName = "Overnight";
            st.UpgradedFromProfile = "Standard";
            st.CurrentPhase = "Phase7_FinalBenchmarkAndReport";
            st.CompletedUtc = DateTime.UtcNow.AddHours(-2).ToString("O", CultureInfo.InvariantCulture);
            st.UpdatedUtc = st.CompletedUtc;
            st.SafetyBufferCo = 1;
            st.UserSafetyAddCo = 1;
            st.SoakHours = 3.00;
            st.AllCoreOpsPerSec = 78420.0;
            st.PeakTempC = 86.4;
            st.ActiveProfileId = "9950x3d-overnight-vcache";
            st.ActiveProfileName = "9950X3D — Overnight V-Cache";
            st.HasBaselineAndPbo = true;

            st.Hardware.CpuName = "AMD Ryzen 9 9950X3D 16-Core Processor";
            st.Hardware.CodeName = "GraniteRidge";
            st.Hardware.Cpuid = "00B40F40";
            st.Hardware.ArchGeneration = "Zen5";
            st.Hardware.IsX3d = true;
            st.Hardware.Ccds = 2;
            st.Hardware.PhysicalCores = 16;
            st.Hardware.LogicalThreads = 32;
            st.Hardware.MbVendor = "ASUSTeK COMPUTER INC.";
            st.Hardware.MbName = "ROG STRIX X870E-E GAMING WIFI";
            st.Hardware.BiosVersion = "1203";
            st.Hardware.EffectiveMaxTempC = 90.0;
            st.Hardware.CoMax = 5;
            st.Hardware.ConfiguredPowerLimitW = 200;
            st.Hardware.FusedPowerLimitW = 170;
            st.Hardware.HasNonZeroInitialCo = false;
            st.Hardware.MclkMhz = 3000.0;
            st.Hardware.UclkMhz = 3000.0;
            st.Hardware.FclkMhz = 2000.0;
            st.Hardware.VddcrSocV = 1.21;
            st.Hardware.UclkMode = "1:1";
            st.Hardware.ExpoActive = true;
            st.Hardware.CurveShaperSupported = true;
            st.Hardware.CurveShaperHasNonZero = false;
            st.Hardware.DimmCount = 2;
            st.Hardware.TotalRamGb = 32;
            st.Hardware.RamSpeedMts = 6000;
            st.Hardware.IsDualRankRam = false;

            st.PboEnvelope.Mode = "High_200W";
            st.PboEnvelope.Ppt = 200;
            st.PboEnvelope.Tdc = 150;
            st.PboEnvelope.Edc = 210;

            st.Progress.PhaseIndex = 8;
            st.Progress.TotalPhases = 8;
            st.Progress.PercentComplete = 100.0;
            st.Progress.EtaText = "Completed";
            st.Progress.ActiveStageLabel = "Phase 7: Verified & Guarded";

            st.SiliconLottery.Tier = "Gold Silicon";
            st.SiliconLottery.TopPercent = 12.0;
            st.SiliconLottery.Percentile = 88.0;

            int[] discovered = new int[] { -28, -32, -30, -34, -29, -31, -33, -27, -24, -26, -28, -22, -25, -29, -27, -23 };
            int[] cppc = new int[] { 2, 1, 4, 3, 6, 5, 7, 8, 10, 9, 11, 14, 12, 13, 15, 16 };
            int[] adj = new int[] { 0, 0, 0, 0, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0, 0 };

            for (int i = 0; i < 16; i++)
            {
                CoreRecord cr = new CoreRecord();
                cr.LogicalCore = i;
                cr.Ccd = i < 8 ? 0 : 1;
                cr.CcdLabel = i < 8 ? "CCD0 V-Cache" : "CCD1 Freq";
                cr.PhysicalSlot = i % 8;
                cr.CppcPerfRank = cppc[i];
                cr.DiscoveredFinalCo = discovered[i];
                cr.UserAdjustCo = adj[i];
                cr.FinalRecommendedCo = ResolveEffectiveCo(discovered[i], st.UserSafetyAddCo, adj[i]);
                st.Cores.Add(cr);
            }
            st.CoSummary = BuildCoSummaryFromCores(st.Cores);
            st.SiliconVector = BuildSiliconVectorFromCores(st.Cores);

            snap.State = st;
            snap.LiveCpu = new CpuIdentity
            {
                CpuName = st.Hardware.CpuName,
                Cpuid = st.Hardware.Cpuid,
                PhysicalCores = 16,
                LogicalThreads = 32
            };
            snap.CpuMatch = new CpuMatchResult { Matches = true };
            snap.BiosGuide = ResolveVendorBiosGuide(st.Hardware.MbVendor, st.Hardware.MbName);
            snap.HasApplyScript = true;
            snap.BootMeta.Exists = true;
            snap.BootMeta.Installed = true;
            snap.BootMeta.Status = "ACTIVE";
            snap.BootMeta.ProfileName = "Overnight";
            snap.BootMeta.CpuName = st.Hardware.CpuName;
            snap.BootMeta.UserSafetyAddCo = st.UserSafetyAddCo;
            snap.BootMeta.LastVerifiedStableUtc = DateTime.UtcNow.AddMinutes(-24).ToString("O", CultureInfo.InvariantCulture);
            snap.BootMeta.LastGuardStatus = "VERIFIED_STABLE";
            snap.TrayRunRegistered = true;
            snap.TaskManagerStartupApproved = true;
            snap.StartupAutoApplyEffective = true;
            snap.ActiveSavedProfileId = "9950x3d-overnight-vcache";
            snap.ActiveSavedProfileName = "9950X3D — Overnight V-Cache";
            snap.ActiveSavedProfileBclk = 100.0;
            snap.TelemetryConsent = new TelemetryConsentInfo { HasDecision = true, OptedIn = true, Source = "Showcase" };
            snap.CloudVaultHashPrefix = "e19963d9";
            snap.IsCloudShowcaseSynced = true;

            PopulateSampleVaultProfiles(snap, false);

            snap.RunHistory = new List<RunHistoryEntry>
            {
                new RunHistoryEntry
                {
                    Id = "sample-1",
                    CompletedUtc = DateTime.UtcNow.AddHours(-2).ToString("O", CultureInfo.InvariantCulture),
                    ProfileName = "Overnight",
                    UpgradedFromProfile = "Standard",
                    CpuName = "AMD Ryzen 9 9950X3D 16-Core Processor",
                    PhysicalCores = 16,
                    AvgFinalCo = -27.1,
                    CoMap = "0:-27,1:-31,2:-29,3:-33,4:-28,5:-30,6:-32,7:-25,8:-23,9:-25,10:-27,11:-21,12:-24,13:-28,14:-26,15:-22",
                    SoakHours = 3.0,
                    SiliconTier = "Gold",
                    SiliconTopPercent = 12.0
                },
                new RunHistoryEntry
                {
                    Id = "sample-2",
                    CompletedUtc = DateTime.UtcNow.AddDays(-2).ToString("O", CultureInfo.InvariantCulture),
                    ProfileName = "Standard",
                    CpuName = "AMD Ryzen 9 9950X3D 16-Core Processor",
                    PhysicalCores = 16,
                    AvgFinalCo = -28.0,
                    CoMap = "0:-28,1:-32,2:-30,3:-34,4:-29,5:-31,6:-33,7:-27,8:-24,9:-26,10:-28,11:-22,12:-25,13:-29,14:-27,15:-23",
                    SoakHours = 0.50,
                    SiliconTier = "Gold",
                    SiliconTopPercent = 14.0
                }
            };

            snap.RecentEvents = new List<LogEventEntry>
            {
                new LogEventEntry { TimestampUtc = DateTime.UtcNow.AddHours(-2).ToString("O", CultureInfo.InvariantCulture), Level = "SUCCESS", Phase = "Phase7", Message = "Final verification passed — 0 WHEA errors across 16 cores (CCD0 V-Cache & CCD1 Freq)." },
                new LogEventEntry { TimestampUtc = DateTime.UtcNow.AddHours(-2).AddMinutes(-15).ToString("O", CultureInfo.InvariantCulture), Level = "INFO", Phase = "Phase6", Message = "3.0h idle + thermal cycle soak completed cleanly (max die 86.4C < 90.0C cap)." },
                new LogEventEntry { TimestampUtc = DateTime.UtcNow.AddHours(-3).ToString("O", CultureInfo.InvariantCulture), Level = "INFO", Phase = "Phase4", Message = "Deepened from Standard tune — skipped Phases 0-3 and preserved PBO High_200W." }
            };
            snap.AdvisorReport = HardwareAdvisor.BuildReport(snap, null, false);
        }

        /// <summary>
        /// Builds the clean, anonymized Profile Vault &amp; Cloud showcase snapshot for Tab 2 screenshots.
        /// </summary>
        public static void ApplyProfileVaultShowcase(AppSnapshot snap)
        {
            ApplySampleShowcase(snap);

            UndervoltyState st = snap.State;
            st.ProfileName = "Overnight";
            st.UserSafetyAddCo = 0;
            st.AllCoreOpsPerSec = 34547.0;
            st.PeakTempC = 61.5;
            st.Hardware.CpuName = "AMD Ryzen 5 8400F 6-Core Processor";
            st.Hardware.CodeName = "Phoenix";
            st.Hardware.Cpuid = "00A70F52";
            st.Hardware.ArchGeneration = "Zen4";
            st.Hardware.IsX3d = false;
            st.Hardware.Ccds = 1;
            st.Hardware.PhysicalCores = 6;
            st.Hardware.LogicalThreads = 12;
            st.Hardware.MbVendor = "ASUSTeK COMPUTER INC.";
            st.Hardware.MbName = "ROG STRIX B650E-E GAMING WIFI";
            st.Hardware.EffectiveMaxTempC = 92.0;
            st.Hardware.CurveShaperSupported = false;
            st.Hardware.CurveShaperHasNonZero = false;
            st.Hardware.ConfiguredPowerLimitW = 115;
            st.Hardware.FusedPowerLimitW = 88;
            st.Hardware.HasNonZeroInitialCo = false;
            st.Hardware.MclkMhz = 3000.0;
            st.Hardware.UclkMhz = 3000.0;
            st.Hardware.FclkMhz = 2000.0;
            st.Hardware.VddcrSocV = 1.19;
            st.Hardware.UclkMode = "1:1";
            st.Hardware.ExpoActive = true;
            st.Hardware.DimmCount = 2;
            st.Hardware.TotalRamGb = 32;
            st.Hardware.RamSpeedMts = 6000;
            st.Hardware.IsDualRankRam = false;
            st.SiliconLottery.Tier = "Diamond Silicon";
            st.SiliconLottery.TopPercent = 5.0;
            st.SiliconLottery.Percentile = 95.0;
            st.ActiveProfileId = "bclk2-100-0-daily-36";
            st.ActiveProfileName = "BCLK2 100.0 — Daily -36";

            st.Cores.Clear();
            for (int i = 0; i < 6; i++)
            {
                CoreRecord cr = new CoreRecord();
                cr.LogicalCore = i;
                cr.Ccd = 0;
                cr.CcdLabel = "CCD0";
                cr.PhysicalSlot = i;
                cr.CppcPerfRank = 208;
                cr.DiscoveredFinalCo = -36;
                cr.UserAdjustCo = 0;
                cr.FinalRecommendedCo = -36;
                st.Cores.Add(cr);
            }
            st.CoSummary = BuildCoSummaryFromCores(st.Cores);

            snap.LiveCpu = new CpuIdentity
            {
                CpuName = st.Hardware.CpuName,
                Cpuid = st.Hardware.Cpuid,
                PhysicalCores = 6,
                LogicalThreads = 12
            };
            snap.ActiveSavedProfileId = "bclk2-100-0-daily-36";
            snap.ActiveSavedProfileName = "BCLK2 100.0 — Daily -36";
            snap.ActiveSavedProfileBclk = 100.0;
            snap.BootMeta.CpuName = st.Hardware.CpuName;
            snap.BootMeta.ProfileName = "Overnight";
            snap.BootMeta.UserSafetyAddCo = 0;

            PopulateSampleVaultProfiles(snap, true);
            snap.SiliconModel = BuildShowcaseSiliconModel(snap);
            snap.AdvisorReport = HardwareAdvisor.BuildReport(snap, null, false);
        }

        private static void PopulateSampleVaultProfiles(AppSnapshot snap, bool bclkShowcaseActive)
        {
            string utc1 = DateTime.UtcNow.AddHours(-1).ToString("O", CultureInfo.InvariantCulture);
            string utc2 = DateTime.UtcNow.AddHours(-6).ToString("O", CultureInfo.InvariantCulture);
            string utc3 = DateTime.UtcNow.AddDays(-2).ToString("O", CultureInfo.InvariantCulture);
            string utc4 = DateTime.UtcNow.AddDays(-5).ToString("O", CultureInfo.InvariantCulture);

            SavedProfileEntry pBclk105 = new SavedProfileEntry
            {
                Id = "bclk2-105-5-5-22-ghz-max",
                Name = "BCLK2 105.5 — 5.22 GHz Max",
                Notes = "BCLK2 = 105.5 MHz, PBO +200, Scalar 1x, EXPO 6000",
                BclkMhz = 105.5,
                SavedUtc = utc1,
                CloudSyncedUtc = utc1,
                CpuName = "AMD Ryzen 5 8400F 6-Core Processor",
                Cpuid = "00A70F52",
                PhysicalCores = 6,
                Ccds = 1,
                IsX3d = false,
                TuningProfile = "Overnight",
                AvgCo = -33.5,
                MinCo = -35,
                MaxCo = -32,
                CoSummary = "0:-34,1:-35,2:-33,3:-34,4:-33,5:-32",
                PboMode = "High_160W",
                PboPpt = 160,
                PboTdc = 120,
                PboEdc = 190,
                FmaxMhz = 5220,
                AllCoreOpsPerSec = 36240.0,
                YcMultiSec = 5.712,
                PeakTempC = 64.8,
                LotteryTier = "Diamond Silicon",
                LotteryPercentile = 95,
                MatchesLiveCpu = bclkShowcaseActive,
                IsActiveMatch = false
            };

            SavedProfileEntry pBclk100 = new SavedProfileEntry
            {
                Id = "bclk2-100-0-daily-36",
                Name = "BCLK2 100.0 — Daily -36",
                Notes = "Stock 100.0 MHz BCLK, Quiet Daily Driver (3h Soak)",
                BclkMhz = 100.0,
                SavedUtc = utc2,
                CloudSyncedUtc = utc2,
                CpuName = "AMD Ryzen 5 8400F 6-Core Processor",
                Cpuid = "00A70F52",
                PhysicalCores = 6,
                Ccds = 1,
                IsX3d = false,
                TuningProfile = "Overnight",
                AvgCo = -36.0,
                MinCo = -36,
                MaxCo = -36,
                CoSummary = "0:-36,1:-36,2:-36,3:-36,4:-36,5:-36",
                PboMode = "BIOS_Current",
                FmaxMhz = 4950,
                AllCoreOpsPerSec = 34547.0,
                YcMultiSec = 6.013,
                PeakTempC = 61.5,
                LotteryTier = "Diamond Silicon",
                LotteryPercentile = 95,
                MatchesLiveCpu = bclkShowcaseActive,
                IsActiveMatch = bclkShowcaseActive
            };

            SavedProfileEntry p9950 = new SavedProfileEntry
            {
                Id = "9950x3d-overnight-vcache",
                Name = "9950X3D — Overnight V-Cache",
                Notes = "Dual-CCD X3D: CCD0 -30.5 avg, CCD1 -25.5 avg, High_200W",
                BclkMhz = 100.0,
                SavedUtc = utc3,
                CloudSyncedUtc = bclkShowcaseActive ? string.Empty : utc3,
                CpuName = "AMD Ryzen 9 9950X3D 16-Core Processor",
                Cpuid = "00B40F40",
                PhysicalCores = 16,
                Ccds = 2,
                IsX3d = true,
                TuningProfile = "Overnight",
                AvgCo = -27.1,
                MinCo = -33,
                MaxCo = -21,
                CoSummary = "0:-27,1:-31,2:-29,3:-33,4:-28,5:-30,6:-32,7:-25,8:-23,9:-25,10:-27,11:-21,12:-24,13:-28,14:-26,15:-22",
                PboMode = "High_200W",
                PboPpt = 200,
                PboTdc = 150,
                PboEdc = 210,
                AllCoreOpsPerSec = 78420.0,
                PeakTempC = 86.4,
                LotteryTier = "Gold Silicon",
                LotteryPercentile = 88,
                MatchesLiveCpu = !bclkShowcaseActive,
                IsActiveMatch = !bclkShowcaseActive
            };

            SavedProfileEntry pExpress = new SavedProfileEntry
            {
                Id = "stock-bclk-standard-baseline",
                Name = "Stock BCLK — Standard Baseline",
                Notes = "Initial 2.5h Standard run before Overnight deepening",
                BclkMhz = 100.0,
                SavedUtc = utc4,
                CloudSyncedUtc = bclkShowcaseActive ? utc4 : string.Empty,
                CpuName = "AMD Ryzen 5 8400F 6-Core Processor",
                Cpuid = "00A70F52",
                PhysicalCores = 6,
                Ccds = 1,
                IsX3d = false,
                TuningProfile = "Standard",
                AvgCo = -35.0,
                MinCo = -35,
                MaxCo = -35,
                CoSummary = "0:-35,1:-35,2:-35,3:-35,4:-35,5:-35",
                PboMode = "BIOS_Current",
                FmaxMhz = 4950,
                AllCoreOpsPerSec = 34210.0,
                PeakTempC = 60.2,
                LotteryTier = "Diamond Silicon",
                LotteryPercentile = 92,
                MatchesLiveCpu = bclkShowcaseActive,
                IsActiveMatch = false
            };

            snap.SavedProfiles = new List<SavedProfileEntry> { pBclk105, pBclk100, p9950, pExpress };

            if (bclkShowcaseActive)
            {
                snap.CloudProfiles = new List<CloudVaultProfile>
                {
                    new CloudVaultProfile
                    {
                        ProfileSlug = pBclk105.Id,
                        ProfileLabel = pBclk105.Name,
                        Notes = pBclk105.Notes,
                        BclkMhz = pBclk105.BclkMhz,
                        TuningProfile = pBclk105.TuningProfile,
                        CpuName = pBclk105.CpuName,
                        Cpuid = pBclk105.Cpuid,
                        PhysicalCores = pBclk105.PhysicalCores,
                        Ccds = pBclk105.Ccds,
                        AvgFinalCo = pBclk105.AvgCo,
                        CoSummary = pBclk105.CoSummary,
                        AllCoreOpsPerSec = pBclk105.AllCoreOpsPerSec,
                        PeakTempC = pBclk105.PeakTempC,
                        UpdatedUtc = utc1
                    },
                    new CloudVaultProfile
                    {
                        ProfileSlug = pBclk100.Id,
                        ProfileLabel = pBclk100.Name,
                        Notes = pBclk100.Notes,
                        BclkMhz = pBclk100.BclkMhz,
                        TuningProfile = pBclk100.TuningProfile,
                        CpuName = pBclk100.CpuName,
                        Cpuid = pBclk100.Cpuid,
                        PhysicalCores = pBclk100.PhysicalCores,
                        Ccds = pBclk100.Ccds,
                        AvgFinalCo = pBclk100.AvgCo,
                        CoSummary = pBclk100.CoSummary,
                        AllCoreOpsPerSec = pBclk100.AllCoreOpsPerSec,
                        PeakTempC = pBclk100.PeakTempC,
                        UpdatedUtc = utc2
                    },
                    new CloudVaultProfile
                    {
                        ProfileSlug = pExpress.Id,
                        ProfileLabel = pExpress.Name,
                        Notes = pExpress.Notes,
                        BclkMhz = pExpress.BclkMhz,
                        TuningProfile = pExpress.TuningProfile,
                        CpuName = pExpress.CpuName,
                        Cpuid = pExpress.Cpuid,
                        PhysicalCores = pExpress.PhysicalCores,
                        Ccds = pExpress.Ccds,
                        AvgFinalCo = pExpress.AvgCo,
                        CoSummary = pExpress.CoSummary,
                        AllCoreOpsPerSec = pExpress.AllCoreOpsPerSec,
                        PeakTempC = pExpress.PeakTempC,
                        UpdatedUtc = utc4
                    }
                };
            }
            else
            {
                snap.CloudProfiles = new List<CloudVaultProfile>
                {
                    new CloudVaultProfile
                    {
                        ProfileSlug = p9950.Id,
                        ProfileLabel = p9950.Name,
                        Notes = p9950.Notes,
                        BclkMhz = p9950.BclkMhz,
                        TuningProfile = p9950.TuningProfile,
                        CpuName = p9950.CpuName,
                        Cpuid = p9950.Cpuid,
                        PhysicalCores = p9950.PhysicalCores,
                        Ccds = p9950.Ccds,
                        IsX3d = true,
                        AvgFinalCo = p9950.AvgCo,
                        CoSummary = p9950.CoSummary,
                        AllCoreOpsPerSec = p9950.AllCoreOpsPerSec,
                        PeakTempC = p9950.PeakTempC,
                        UpdatedUtc = utc3
                    }
                };
            }
        }

        // Dictionary extraction helpers (case-insensitive fallback)
        private static bool TryGetValueIgnoreCase(IDictionary<string, object> dict, string key, out object value)
        {
            value = null;
            if (dict == null || string.IsNullOrEmpty(key)) return false;
            if (dict.TryGetValue(key, out value)) return true;
            foreach (KeyValuePair<string, object> kv in dict)
            {
                if (string.Equals(kv.Key, key, StringComparison.OrdinalIgnoreCase))
                {
                    value = kv.Value;
                    return true;
                }
            }
            return false;
        }

        public static string GetString(IDictionary<string, object> dict, string key, string fallback)
        {
            object val;
            if (!TryGetValueIgnoreCase(dict, key, out val) || val == null) return fallback;
            return Convert.ToString(val, CultureInfo.InvariantCulture) ?? fallback;
        }

        public static int GetInt(IDictionary<string, object> dict, string key, int fallback)
        {
            int? n = GetNullableInt(dict, key);
            return n.HasValue ? n.Value : fallback;
        }

        public static int? GetNullableInt(IDictionary<string, object> dict, string key)
        {
            object val;
            if (!TryGetValueIgnoreCase(dict, key, out val) || val == null) return null;
            try
            {
                return Convert.ToInt32(val, CultureInfo.InvariantCulture);
            }
            catch
            {
                int parsed;
                if (int.TryParse(val.ToString(), NumberStyles.Integer, CultureInfo.InvariantCulture, out parsed))
                {
                    return parsed;
                }
                return null;
            }
        }

        public static double GetDouble(IDictionary<string, object> dict, string key, double fallback)
        {
            double? n = GetNullableDouble(dict, key);
            return n.HasValue ? n.Value : fallback;
        }

        public static double? GetNullableDouble(IDictionary<string, object> dict, string key)
        {
            object val;
            if (!TryGetValueIgnoreCase(dict, key, out val) || val == null) return null;
            try
            {
                return Convert.ToDouble(val, CultureInfo.InvariantCulture);
            }
            catch
            {
                double parsed;
                if (double.TryParse(val.ToString(), NumberStyles.Float, CultureInfo.InvariantCulture, out parsed))
                {
                    return parsed;
                }
                return null;
            }
        }

        public static bool GetBool(IDictionary<string, object> dict, string key, bool fallback)
        {
            bool? parsed = GetNullableBool(dict, key);
            return parsed.HasValue ? parsed.Value : fallback;
        }

        public static bool? GetNullableBool(IDictionary<string, object> dict, string key)
        {
            object val;
            if (!TryGetValueIgnoreCase(dict, key, out val) || val == null) return null;
            if (val is bool) return (bool)val;
            bool parsed;
            if (bool.TryParse(val.ToString(), out parsed)) return parsed;
            return null;
        }

        public static IDictionary<string, object> GetDict(IDictionary<string, object> dict, string key)
        {
            object val;
            if (!TryGetValueIgnoreCase(dict, key, out val)) return null;
            return val as IDictionary<string, object>;
        }

        public static string ReadLastHandledUsbTuneKey(string stateDir)
        {
            if (string.IsNullOrEmpty(stateDir)) return string.Empty;
            string p = Path.Combine(stateDir, "last_imported_usb_tune.txt");
            return (ReadTextShared(p) ?? string.Empty).Trim();
        }

        public static void MarkUsbTuneHandled(string stateDir, string fingerprintKey)
        {
            if (string.IsNullOrEmpty(stateDir) || string.IsNullOrEmpty(fingerprintKey)) return;
            try
            {
                if (!Directory.Exists(stateDir))
                {
                    Directory.CreateDirectory(stateDir);
                }
                WriteTextAtomic(Path.Combine(stateDir, "last_imported_usb_tune.txt"), fingerprintKey.Trim());
            }
            catch
            {
            }
        }

        public static List<UsbTuneCandidate> DetectCompletedUsbTunes(
            CpuIdentity liveCpu,
            string stateDir,
            UndervoltyState currentActiveState,
            IEnumerable<string> explicitRoots)
        {
            List<UsbTuneCandidate> results = new List<UsbTuneCandidate>();
            string lastHandled = ReadLastHandledUsbTuneKey(stateDir);
            string activeCompletedUtc = (currentActiveState != null &&
                currentActiveState.HasState &&
                string.Equals(currentActiveState.Status, "COMPLETED", StringComparison.OrdinalIgnoreCase))
                ? (currentActiveState.CompletedUtc ?? string.Empty).Trim()
                : string.Empty;

            List<string> rootsToScan = new List<string>();
            if (explicitRoots != null)
            {
                foreach (string r in explicitRoots)
                {
                    if (!string.IsNullOrEmpty(r) && Directory.Exists(r))
                    {
                        rootsToScan.Add(r);
                    }
                }
            }
            else
            {
                try
                {
                    DriveInfo[] drives = DriveInfo.GetDrives();
                    for (int i = 0; i < drives.Length; i++)
                    {
                        DriveInfo d = drives[i];
                        try
                        {
                            if (!d.IsReady) continue;
                            bool isRemovable = (d.DriveType == DriveType.Removable);
                            bool isUvDataLabel = string.Equals(d.VolumeLabel ?? string.Empty, "UVDATA", StringComparison.OrdinalIgnoreCase);
                            bool isFat32FixedUsb = (d.DriveType == DriveType.Fixed &&
                                string.Equals(d.DriveFormat ?? string.Empty, "FAT32", StringComparison.OrdinalIgnoreCase) &&
                                Directory.Exists(Path.Combine(d.RootDirectory.FullName, "undervolty")));
                            if (isRemovable || isUvDataLabel || isFat32FixedUsb)
                            {
                                rootsToScan.Add(d.RootDirectory.FullName);
                            }
                        }
                        catch
                        {
                        }
                    }
                }
                catch
                {
                }
            }

            HashSet<string> seenKeys = new HashSet<string>(StringComparer.Ordinal);
            for (int i = 0; i < rootsToScan.Count; i++)
            {
                string driveRoot = rootsToScan[i];
                string usbDataRoot = Path.Combine(driveRoot, "undervolty");
                if (!Directory.Exists(usbDataRoot))
                {
                    if (explicitRoots != null &&
                        (Directory.Exists(Path.Combine(driveRoot, "profiles")) || File.Exists(Path.Combine(driveRoot, "state", "state.json"))))
                    {
                        usbDataRoot = driveRoot;
                    }
                    else
                    {
                        continue;
                    }
                }

                UsbTuneCandidate cand = TryReadUsbTuneCandidate(driveRoot, usbDataRoot, liveCpu);
                if (cand == null) continue;
                if (!string.IsNullOrEmpty(lastHandled) && string.Equals(lastHandled, cand.FingerprintKey, StringComparison.Ordinal))
                {
                    continue;
                }
                if (!string.IsNullOrEmpty(activeCompletedUtc) &&
                    !string.IsNullOrEmpty(cand.CompletedUtc) &&
                    string.Equals(activeCompletedUtc, cand.CompletedUtc, StringComparison.OrdinalIgnoreCase))
                {
                    continue;
                }
                if (seenKeys.Add(cand.FingerprintKey))
                {
                    results.Add(cand);
                }
            }

            results.Sort(delegate(UsbTuneCandidate a, UsbTuneCandidate b)
            {
                if (a.MatchesLiveCpu != b.MatchesLiveCpu)
                {
                    return a.MatchesLiveCpu ? -1 : 1;
                }
                return string.Compare(b.CompletedUtc ?? string.Empty, a.CompletedUtc ?? string.Empty, StringComparison.OrdinalIgnoreCase);
            });
            return results;
        }

        private static UsbTuneCandidate TryReadUsbTuneCandidate(string driveRoot, string usbDataRoot, CpuIdentity liveCpu)
        {
            string sourceFile = null;
            try
            {
                string profDir = Path.Combine(usbDataRoot, "profiles");
                if (Directory.Exists(profDir))
                {
                    string[] files = Directory.GetFiles(profDir, "*.uvprofile.json", SearchOption.TopDirectoryOnly);
                    DateTime newest = DateTime.MinValue;
                    for (int i = 0; i < files.Length; i++)
                    {
                        DateTime wt = File.GetLastWriteTimeUtc(files[i]);
                        if (sourceFile == null || wt > newest)
                        {
                            newest = wt;
                            sourceFile = files[i];
                        }
                    }
                }
            }
            catch
            {
            }

            if (string.IsNullOrEmpty(sourceFile))
            {
                string stPath = Path.Combine(usbDataRoot, "state", "state.json");
                if (File.Exists(stPath))
                {
                    sourceFile = stPath;
                }
            }
            if (string.IsNullOrEmpty(sourceFile) || !File.Exists(sourceFile))
            {
                return null;
            }

            IDictionary<string, object> parsed = ParseJsonObject(ReadTextShared(sourceFile));
            if (parsed == null) return null;

            IDictionary<string, object> rawState = GetDict(parsed, "state");
            bool isProfileWrapper = (rawState != null && GetDict(rawState, "cores") != null);
            if (!isProfileWrapper)
            {
                rawState = parsed;
            }

            string status = GetString(rawState, "status", string.Empty);
            if (!string.Equals(status, "COMPLETED", StringComparison.OrdinalIgnoreCase))
            {
                return null;
            }

            IDictionary<string, object> coresDict = GetDict(rawState, "cores");
            if (coresDict == null || coresDict.Count == 0)
            {
                return null;
            }

            List<int> coreKeys = new List<int>();
            foreach (string k in coresDict.Keys)
            {
                int idx;
                if (int.TryParse(k, NumberStyles.Integer, CultureInfo.InvariantCulture, out idx))
                {
                    coreKeys.Add(idx);
                }
            }
            if (coreKeys.Count == 0) return null;
            coreKeys.Sort();

            int sumCo = 0;
            int validCoCount = 0;
            StringBuilder coSumSb = new StringBuilder();
            for (int i = 0; i < coreKeys.Count; i++)
            {
                int idx = coreKeys[i];
                IDictionary<string, object> cd = coresDict[idx.ToString(CultureInfo.InvariantCulture)] as IDictionary<string, object>;
                if (cd == null) continue;
                int? fin = GetNullableInt(cd, "finalRecommendedCo");
                if (!fin.HasValue) fin = GetNullableInt(cd, "discoveredFinalCo");
                if (!fin.HasValue) fin = GetNullableInt(cd, "combinedLimit");
                if (!fin.HasValue) continue;
                sumCo += fin.Value;
                validCoCount++;
                if (coSumSb.Length > 0) coSumSb.Append(',');
                coSumSb.AppendFormat(CultureInfo.InvariantCulture, "{0}:{1}", idx, fin.Value);
            }
            if (validCoCount == 0) return null;

            IDictionary<string, object> hwDict = GetDict(rawState, "hardware");
            string cpuName = GetString(hwDict, "cpuName", GetString(parsed, "cpuName", "AMD Ryzen AM5"));
            string cpuid = GetString(hwDict, "cpuid", GetString(parsed, "cpuid", string.Empty));
            int physCores = GetInt(hwDict, "physicalCores", GetInt(parsed, "physicalCores", validCoCount));
            string profName = GetString(rawState, "profileName", GetString(parsed, "tuningProfile", "Standard"));
            string completedUtc = GetString(rawState, "completedUtc", GetString(parsed, "savedUtc", GetString(rawState, "updatedUtc", string.Empty)));
            IDictionary<string, object> csDict = GetDict(rawState, "curveShaper");
            string csSpec = (csDict != null && GetBool(csDict, "tuned", false)) ? GetString(csDict, "spec", string.Empty) : string.Empty;

            HardwareInfo savedHw = new HardwareInfo
            {
                CpuName = cpuName,
                Cpuid = cpuid,
                PhysicalCores = physCores
            };
            CpuMatchResult match = CompareCpuIdentity(savedHw, liveCpu);
            double avgCo = Math.Round((double)sumCo / validCoCount, 1);

            string shortCpu = cpuName;
            Match mRyzen = Regex.Match(cpuName ?? string.Empty, @"Ryzen\s+\d+\s+([A-Za-z0-9\-]+)", RegexOptions.IgnoreCase);
            if (mRyzen.Success)
            {
                shortCpu = mRyzen.Groups[1].Value;
            }

            string driveDisplay = driveRoot;
            if (!string.IsNullOrEmpty(driveDisplay) && driveDisplay.Length >= 2 && driveDisplay[1] == ':')
            {
                driveDisplay = driveDisplay.Substring(0, 2).ToUpperInvariant() + "\\";
            }

            IDictionary<string, object> abDict = GetDict(rawState, "abSummary");
            string abUtc = abDict != null ? GetString(abDict, "benchmarkedUtc", string.Empty) : string.Empty;
            string fp = string.Format(
                CultureInfo.InvariantCulture,
                "{0}|{1}|{2}|{3}|{4}|{5}",
                NormalizeCpuid8(cpuid),
                completedUtc,
                profName,
                coSumSb.ToString(),
                csSpec,
                abUtc);

            UsbTuneCandidate cand = new UsbTuneCandidate();
            cand.DriveRoot = driveDisplay;
            cand.UsbDataRoot = usbDataRoot;
            cand.SourceFilePath = sourceFile;
            cand.ProfileId = isProfileWrapper ? GetString(parsed, "id", string.Empty) : string.Empty;
            cand.ProfileName = profName;
            cand.DisplayName = isProfileWrapper ? GetString(parsed, "name", string.Empty) : string.Format(CultureInfo.InvariantCulture, "Undervolty USB: {0}", profName);
            cand.CpuName = cpuName;
            cand.ShortCpuName = shortCpu;
            cand.Cpuid = cpuid;
            cand.PhysicalCores = physCores;
            cand.AvgCo = avgCo;
            cand.CompletedUtc = completedUtc;
            cand.CurveShaperSpec = csSpec;
            cand.MatchesLiveCpu = match.Matches;
            cand.FingerprintKey = fp;
            return cand;
        }

        // ==============================================================================
        // NATIVE C# ANONYMOUS SILICON LOTTERY TELEMETRY & LIVE GLOBAL RANK SYNC
        // ==============================================================================

        public static string GetLocalMachineGuidRaw()
        {
            try
            {
                using (RegistryKey hklm = RegistryKey.OpenBaseKey(RegistryHive.LocalMachine, RegistryView.Registry64))
                using (RegistryKey key = hklm.OpenSubKey(@"SOFTWARE\Microsoft\Cryptography", false))
                {
                    if (key != null)
                    {
                        string val = key.GetValue("MachineGuid") as string;
                        if (!string.IsNullOrEmpty(val))
                        {
                            return val.Trim();
                        }
                    }
                }
            }
            catch
            {
            }
            return string.Empty;
        }

        public static string ComputeAnonymousChipHash(string machineGuid, string cpuid, string cpuName, bool isSimulated)
        {
            string guid = isSimulated ? "SIMULATED-MACHINE-GUID" : (machineGuid ?? string.Empty).Trim();
            if (string.IsNullOrEmpty(guid))
            {
                guid = "AM5-LOCAL-FALLBACK";
            }
            string cpuidPart = cpuid != null ? cpuid : "UNKNOWN_CPUID";
            string cpuNamePart = cpuName != null ? cpuName : "AMD Ryzen AM5";
            string material = "Undervolty-SiliconLottery-v1|" + guid + "|" + cpuidPart + "|" + cpuNamePart;

            using (SHA256 sha = SHA256.Create())
            {
                byte[] bytes = Encoding.UTF8.GetBytes(material);
                byte[] digest = sha.ComputeHash(bytes);
                StringBuilder sb = new StringBuilder(64);
                for (int i = 0; i < digest.Length; i++)
                {
                    sb.Append(digest[i].ToString("x2", CultureInfo.InvariantCulture));
                }
                return sb.ToString().Substring(0, 32);
            }
        }

        public static string ComputeAnonymousChipHash(IDictionary<string, object> rawState)
        {
            IDictionary<string, object> hw = rawState != null ? GetDict(rawState, "hardware") : null;
            string cpuid = hw != null ? GetString(hw, "cpuid", "UNKNOWN_CPUID") : "UNKNOWN_CPUID";
            string cpuName = hw != null ? GetString(hw, "cpuName", "AMD Ryzen AM5") : "AMD Ryzen AM5";
            bool isSim = rawState != null && GetBool(rawState, "simulated", false);
            return ComputeAnonymousChipHash(GetLocalMachineGuidRaw(), cpuid, cpuName, isSim);
        }

        public static string ResolveWorkloadCategory(string reason, string phase)
        {
            string r = reason ?? string.Empty;
            if (Regex.IsMatch(r, "Kagari", RegexOptions.IgnoreCase)) return "yCruncher_Kagari";
            if (Regex.IsMatch(r, "Komari|Kizuna|y-cruncher|yCruncher", RegexOptions.IgnoreCase)) return "yCruncher_Kizuna";
            if (Regex.IsMatch(r, "SSE_Huge|Prime95-SSE|SSE", RegexOptions.IgnoreCase)) return "Prime95_SSE";
            if (Regex.IsMatch(r, "AVX2_Small|Prime95-AVX2", RegexOptions.IgnoreCase)) return "Prime95_AVX2";
            if (Regex.IsMatch(r, "Blend|Prime95", RegexOptions.IgnoreCase)) return "Prime95_Blend";
            if (Regex.IsMatch(r, "Pulse|C-State|CState", RegexOptions.IgnoreCase)) return "CState_Pulse";
            if (Regex.IsMatch(r, "cool-down|idle", RegexOptions.IgnoreCase)) return "Soak_Idle";
            if (Regex.IsMatch(r, "stretch", RegexOptions.IgnoreCase)) return "ClockStretch";
            if (string.Equals(phase, "Phase0_Baseline", StringComparison.OrdinalIgnoreCase) ||
                Regex.IsMatch(r, "RAM|EXPO|Baseline", RegexOptions.IgnoreCase)) return "Baseline_RAM";
            return "Other";
        }

        public static void AssertTelemetryPayloadHasNoPii(string jsonText, string rawMachineGuid)
        {
            if (string.IsNullOrEmpty(jsonText)) return;

            List<string> forbidden = new List<string>();
            string userProfile = Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);
            if (!string.IsNullOrEmpty(userProfile) && userProfile.Length >= 4)
            {
                forbidden.Add(userProfile);
                forbidden.Add(userProfile.Replace("\\", "\\\\"));
                forbidden.Add(userProfile.Replace('\\', '/'));
            }
            string guid = string.IsNullOrEmpty(rawMachineGuid) ? GetLocalMachineGuidRaw() : rawMachineGuid.Trim();
            if (!string.IsNullOrEmpty(guid) && guid.Length >= 8)
            {
                forbidden.Add(guid);
            }

            for (int i = 0; i < forbidden.Count; i++)
            {
                if (jsonText.IndexOf(forbidden[i], StringComparison.OrdinalIgnoreCase) >= 0)
                {
                    throw new InvalidOperationException("Telemetry PII safety guard blocked payload because it contained a local machine/user identifier.");
                }
            }

            string userName = Environment.UserName;
            if (!string.IsNullOrEmpty(userName) && userName.Length >= 2)
            {
                string uEsc = Regex.Escape(userName);
                if (Regex.IsMatch(jsonText, @"(?:\\\\|/)" + uEsc + @"(?:\\\\|/)", RegexOptions.IgnoreCase))
                {
                    throw new InvalidOperationException("Telemetry PII safety guard blocked payload because it contained a local username in a filesystem path.");
                }
            }

            if (Regex.IsMatch(jsonText, @"[A-Za-z]:(?:\\\\|/)|\\\\\\\\[^\\\s""']+\\\\[^\\\s""']+|/Users/|/home/", RegexOptions.IgnoreCase))
            {
                throw new InvalidOperationException("Telemetry PII safety guard blocked payload because it contained a local filesystem path.");
            }
        }

        private static double? GetNestedPositiveDouble(IDictionary<string, object> parent, string k1, string k2)
        {
            if (parent == null) return null;
            IDictionary<string, object> sub = GetDict(parent, k1);
            if (sub == null) return null;
            double? val = GetNullableDouble(sub, k2);
            if (!val.HasValue || double.IsNaN(val.Value) || double.IsInfinity(val.Value) || val.Value <= 0.0)
            {
                return null;
            }
            return Math.Round(val.Value, 3);
        }

        private static string NormalizeAllowedTelemetryProfileName(string rawProfile)
        {
            string p = (rawProfile ?? string.Empty).Trim();
            if (string.Equals(p, "Express", StringComparison.OrdinalIgnoreCase)) return "Express";
            if (string.Equals(p, "Quick", StringComparison.OrdinalIgnoreCase)) return "Quick";
            if (string.Equals(p, "Standard", StringComparison.OrdinalIgnoreCase)) return "Standard";
            if (string.Equals(p, "Overnight", StringComparison.OrdinalIgnoreCase)) return "Overnight";
            if (string.Equals(p, "FullWeek", StringComparison.OrdinalIgnoreCase)) return "FullWeek";
            return "Standard";
        }

        public static Dictionary<string, object> BuildAnonymousTelemetryPayload(
            IDictionary<string, object> rawState,
            double bclkOverride,
            string machineGuidOverride)
        {
            if (rawState == null)
            {
                throw new ArgumentNullException("rawState");
            }

            string stStatus = GetString(rawState, "status", "COMPLETED").Trim();
            if (stStatus.StartsWith("ABORTED", StringComparison.OrdinalIgnoreCase))
            {
                throw new InvalidOperationException("Refusing to build anonymous telemetry payload for aborted state.");
            }

            IDictionary<string, object> hw = GetDict(rawState, "hardware");
            bool isSim = GetBool(rawState, "simulated", false);
            IDictionary<string, object> coresMap = GetDict(rawState, "cores");
            int physCores = hw != null ? GetInt(hw, "physicalCores", 0) : 0;
            if (physCores <= 0 && coresMap != null)
            {
                physCores = coresMap.Count;
            }
            int coMax = hw != null ? GetInt(hw, "coMax", 5) : 5;
            int buf = GetInt(rawState, "safetyBufferCo", 1);

            List<object> coreList = new List<object>();
            List<int> finalVals = new List<int>();
            List<int> ccd0Vals = new List<int>();
            List<int> ccd1Vals = new List<int>();
            int bestCppcRank = -1;
            int? bestCppcCo = null;
            int worstCppcRank = int.MaxValue;
            int? worstCppcCo = null;
            int stretchCapped = 0;
            int maxStretchGap = 0;
            int hardCrashTotal = 0;
            int softErrorTotal = 0;

            for (int i = 0; i < physCores; i++)
            {
                IDictionary<string, object> cs = coresMap != null
                    ? GetDict(coresMap, i.ToString(CultureInfo.InvariantCulture))
                    : null;
                if (cs == null) continue;

                int ccd = GetInt(cs, "ccd", 0);
                int cppc = GetInt(cs, "cppcPerfRank", 0);
                int? rough = GetNullableInt(cs, "roughLimit");
                int? knee = GetNullableInt(cs, "perfKnee");
                int? deep = GetNullableInt(cs, "deepIsolatedLimit");
                int? comb = GetNullableInt(cs, "combinedLimit");
                int? finRec = GetNullableInt(cs, "finalRecommendedCo");
                int? prevFin = GetNullableInt(cs, "previousProfileFinalCo");
                int hc = GetInt(cs, "hardCrashes", 0);
                int se = GetInt(cs, "softErrors", 0);
                hardCrashTotal += hc;
                softErrorTotal += se;

                int finCo;
                if (finRec.HasValue) finCo = finRec.Value;
                else if (comb.HasValue) finCo = Math.Min(coMax, comb.Value + buf);
                else if (deep.HasValue) finCo = Math.Min(coMax, deep.Value + buf);
                else finCo = 0;

                finalVals.Add(finCo);
                if (ccd == 0) ccd0Vals.Add(finCo);
                else if (ccd == 1) ccd1Vals.Add(finCo);

                if (cppc > 0)
                {
                    if (cppc > bestCppcRank) { bestCppcRank = cppc; bestCppcCo = finCo; }
                    if (cppc < worstCppcRank) { worstCppcRank = cppc; worstCppcCo = finCo; }
                }

                if (rough.HasValue && knee.HasValue && knee.Value > rough.Value)
                {
                    stretchCapped++;
                    int gap = knee.Value - rough.Value;
                    if (gap > maxStretchGap) maxStretchGap = gap;
                }

                Dictionary<string, object> coreObj = new Dictionary<string, object>();
                coreObj["logicalCore"] = i;
                coreObj["ccd"] = ccd;
                coreObj["cppcPerfRank"] = cppc;
                coreObj["roughLimit"] = rough.HasValue ? (object)rough.Value : null;
                coreObj["perfKnee"] = knee.HasValue ? (object)knee.Value : null;
                coreObj["deepIsolatedLimit"] = deep.HasValue ? (object)deep.Value : null;
                coreObj["combinedLimit"] = comb.HasValue ? (object)comb.Value : null;
                coreObj["finalCo"] = finCo;
                coreObj["prevFinalCo"] = prevFin.HasValue ? (object)prevFin.Value : null;
                coreObj["hardCrashes"] = hc;
                coreObj["softErrors"] = se;
                coreList.Add(coreObj);
            }

            double avgFinalCo = 0.0;
            int? minFinalCo = null;
            int? maxFinalCo = null;
            int? coSpread = null;
            if (finalVals.Count > 0)
            {
                double sum = 0.0;
                int minV = finalVals[0];
                int maxV = finalVals[0];
                for (int i = 0; i < finalVals.Count; i++)
                {
                    int v = finalVals[i];
                    sum += v;
                    if (v < minV) minV = v;
                    if (v > maxV) maxV = v;
                }
                avgFinalCo = Math.Round(sum / finalVals.Count, 2);
                minFinalCo = minV;
                maxFinalCo = maxV;
                coSpread = maxV - minV;
            }

            double? ccd0AvgCo = null;
            if (ccd0Vals.Count > 0)
            {
                double s0 = 0.0;
                for (int i = 0; i < ccd0Vals.Count; i++) s0 += ccd0Vals[i];
                ccd0AvgCo = Math.Round(s0 / ccd0Vals.Count, 2);
            }
            double? ccd1AvgCo = null;
            if (ccd1Vals.Count > 0)
            {
                double s1 = 0.0;
                for (int i = 0; i < ccd1Vals.Count; i++) s1 += ccd1Vals[i];
                ccd1AvgCo = Math.Round(s1 / ccd1Vals.Count, 2);
            }

            IDictionary<string, object> baseDict = GetDict(rawState, "baseline");
            IDictionary<string, object> finDict = GetDict(rawState, "finalBench");
            double? baseAc = GetNestedPositiveDouble(baseDict, "allCoreBench", "totalScoreOpsPerSec");
            double? finAc = GetNestedPositiveDouble(finDict, "allCoreBench", "totalScoreOpsPerSec");
            double? acGain = (baseAc.HasValue && finAc.HasValue && baseAc.Value > 0.0)
                ? (double?)Math.Round(((finAc.Value - baseAc.Value) / baseAc.Value) * 100.0, 2)
                : null;

            double? baseYc = GetNestedPositiveDouble(baseDict, "ycruncherMulti", "computeTimeSec");
            double? finYc = GetNestedPositiveDouble(finDict, "ycruncherMulti", "computeTimeSec");
            double? ycGain = (baseYc.HasValue && finYc.HasValue && baseYc.Value > 0.0)
                ? (double?)Math.Round(((baseYc.Value - finYc.Value) / baseYc.Value) * 100.0, 2)
                : null;

            double? baseCb = GetNestedPositiveDouble(baseDict, "cinebenchMulti", "avgScore");
            double? finCb = GetNestedPositiveDouble(finDict, "cinebenchMulti", "avgScore");
            double? cbGain = (baseCb.HasValue && finCb.HasValue && baseCb.Value > 0.0)
                ? (double?)Math.Round(((finCb.Value - baseCb.Value) / baseCb.Value) * 100.0, 2)
                : null;

            double? baseYcSc = GetNestedPositiveDouble(baseDict, "ycruncherSingle", "computeTimeSec");
            double? finYcSc = GetNestedPositiveDouble(finDict, "ycruncherSingle", "computeTimeSec");
            double? ycScGain = (baseYcSc.HasValue && finYcSc.HasValue && baseYcSc.Value > 0.0)
                ? (double?)Math.Round(((baseYcSc.Value - finYcSc.Value) / baseYcSc.Value) * 100.0, 2)
                : null;

            double? baseCbSc = GetNestedPositiveDouble(baseDict, "cinebenchSingle", "avgScore");
            if (!baseCbSc.HasValue) baseCbSc = GetNestedPositiveDouble(baseDict, "cinebenchSingle", "score");
            double? finCbSc = GetNestedPositiveDouble(finDict, "cinebenchSingle", "avgScore");
            if (!finCbSc.HasValue) finCbSc = GetNestedPositiveDouble(finDict, "cinebenchSingle", "score");
            double? cbScGain = (baseCbSc.HasValue && finCbSc.HasValue && baseCbSc.Value > 0.0)
                ? (double?)Math.Round(((finCbSc.Value - baseCbSc.Value) / baseCbSc.Value) * 100.0, 2)
                : null;

            double? baseTemp = GetNestedPositiveDouble(baseDict, "ycruncherMulti", "peakTempC");
            if (!baseTemp.HasValue) baseTemp = GetNestedPositiveDouble(baseDict, "allCoreBench", "peakTempC");
            double? finTemp = GetNestedPositiveDouble(finDict, "ycruncherMulti", "peakTempC");
            if (!finTemp.HasValue) finTemp = GetNestedPositiveDouble(finDict, "allCoreBench", "peakTempC");
            double? tempDelta = (baseTemp.HasValue && finTemp.HasValue)
                ? (double?)Math.Round(finTemp.Value - baseTemp.Value, 2)
                : null;

            double? runDurationMin = null;
            DateTime dtStart;
            DateTime dtEnd;
            string startStr = GetString(rawState, "startedUtc", string.Empty);
            string endStr = GetString(rawState, "completedUtc", GetString(rawState, "updatedUtc", string.Empty));
            if (TryParseUtcTimestamp(startStr, out dtStart) && TryParseUtcTimestamp(endStr, out dtEnd))
            {
                double mins = (dtEnd - dtStart).TotalMinutes;
                if (mins >= 0.0 && mins <= 50000.0)
                {
                    runDurationMin = Math.Round(mins, 1);
                }
            }
            if (!runDurationMin.HasValue)
            {
                double elapSec = GetDouble(rawState, "elapsedSeconds", 0.0);
                if (elapSec > 0.0 && (elapSec / 60.0) <= 50000.0)
                {
                    runDurationMin = Math.Round(elapSec / 60.0, 1);
                }
            }

            Dictionary<string, Dictionary<string, object>> failCounts = new Dictionary<string, Dictionary<string, object>>(StringComparer.Ordinal);
            int histHardTotal = 0;
            int histSoftTotal = 0;
            object chObj;
            if (TryGetValueIgnoreCase(rawState, "crashHistory", out chObj) && chObj != null && !(chObj is string))
            {
                IEnumerable chEnum = chObj as IEnumerable;
                if (chEnum != null)
                {
                    foreach (object item in chEnum)
                    {
                        IDictionary<string, object> ce = item as IDictionary<string, object>;
                        if (ce == null) continue;
                        string ph = StripLocalPathsForCloud(GetString(ce, "phase", "Unknown"));
                        if (string.IsNullOrEmpty(ph)) ph = "Unknown";
                        string tp = StripLocalPathsForCloud(GetString(ce, "type", "OTHER"));
                        if (string.IsNullOrEmpty(tp)) tp = "OTHER";
                        if (string.Equals(tp, "HARD_CRASH", StringComparison.OrdinalIgnoreCase)) histHardTotal++;
                        else histSoftTotal++;
                        string rs = GetString(ce, "reason", string.Empty);
                        string cat = ResolveWorkloadCategory(rs, ph);
                        string fKey = ph + "|" + cat + "|" + tp;
                        Dictionary<string, object> entry;
                        if (!failCounts.TryGetValue(fKey, out entry))
                        {
                            entry = new Dictionary<string, object>();
                            entry["phase"] = ph;
                            entry["workloadCategory"] = cat;
                            entry["errorType"] = tp;
                            entry["count"] = 0;
                            failCounts[fKey] = entry;
                        }
                        entry["count"] = Convert.ToInt32(entry["count"], CultureInfo.InvariantCulture) + 1;
                    }
                }
            }
            List<object> failureBreakdown = new List<object>();
            foreach (KeyValuePair<string, Dictionary<string, object>> kv in failCounts)
            {
                failureBreakdown.Add(kv.Value);
            }

            IDictionary<string, object> pbo = GetDict(rawState, "pboEnvelope");
            IDictionary<string, object> soakObj = GetDict(rawState, "soak");
            double soakHrs = soakObj != null
                ? Math.Round(GetDouble(soakObj, "cleanSecondsElapsed", 0.0) / 3600.0, 2)
                : 0.0;

            double hwBclkVal = 100.0;
            double? hwBclkRaw = hw != null ? GetNullableDouble(hw, "bclkMhz") : null;
            if (hwBclkRaw.HasValue && !double.IsNaN(hwBclkRaw.Value) && !double.IsInfinity(hwBclkRaw.Value) && hwBclkRaw.Value > 0.0)
            {
                hwBclkVal = Math.Round(Math.Max(90.0, Math.Min(135.0, hwBclkRaw.Value)), 2);
            }

            double bclkVal = 100.0;
            if (bclkOverride >= 90.0 && bclkOverride <= 135.0)
            {
                bclkVal = Math.Round(bclkOverride, 2);
            }
            else if (hwBclkRaw.HasValue && hwBclkRaw.Value > 0.0)
            {
                bclkVal = hwBclkVal;
            }
            else
            {
                double? stBclkRaw = GetNullableDouble(rawState, "bclkMhz");
                if (stBclkRaw.HasValue && stBclkRaw.Value > 0.0)
                {
                    bclkVal = Math.Round(Math.Max(90.0, Math.Min(135.0, stBclkRaw.Value)), 2);
                }
            }

            int? fusedFmax = null;
            double? initFmaxRaw = hw != null ? GetNullableDouble(hw, "initialFmaxMhz") : null;
            double? pboFmaxRaw = pbo != null ? GetNullableDouble(pbo, "fmaxMhz") : null;
            if (initFmaxRaw.HasValue && initFmaxRaw.Value >= 2000.0)
            {
                fusedFmax = (int)Math.Round(initFmaxRaw.Value);
            }
            else if (pboFmaxRaw.HasValue && pboFmaxRaw.Value >= 2000.0)
            {
                fusedFmax = (int)Math.Round(pboFmaxRaw.Value);
            }

            bool bclkOverrideChangedHw = (bclkOverride >= 90.0 && bclkOverride <= 135.0 && Math.Abs(bclkVal - hwBclkVal) > 0.5);
            int? truePeakFmax = null;
            double? tpfRaw = (!bclkOverrideChangedHw && hw != null) ? GetNullableDouble(hw, "truePeakFmaxMhz") : null;
            if (tpfRaw.HasValue && tpfRaw.Value > 0.0)
            {
                truePeakFmax = (int)Math.Round(tpfRaw.Value);
            }
            if (!truePeakFmax.HasValue && fusedFmax.HasValue && fusedFmax.Value >= 2000)
            {
                truePeakFmax = (int)Math.Round(fusedFmax.Value * (bclkVal / 100.0));
            }

            int? ramGb = null;
            int? ramDimms = null;
            int? ramMts = null;
            if (!isSim)
            {
                if (hw != null)
                {
                    int hGb = GetInt(hw, "totalRamGb", 0);
                    int hDimms = GetInt(hw, "dimmCount", 0);
                    int hMts = GetInt(hw, "ramSpeedMts", 0);
                    if (hGb > 0) ramGb = hGb;
                    if (hDimms > 0) ramDimms = hDimms;
                    if (hMts > 0) ramMts = hMts;
                }
                if (!ramGb.HasValue || !ramDimms.HasValue || !ramMts.HasValue)
                {
                    CpuIdentity live = GetLiveCpuIdentity();
                    if (live != null)
                    {
                        if (!ramGb.HasValue && live.TotalRamGb > 0) ramGb = live.TotalRamGb;
                        if (!ramDimms.HasValue && live.DimmCount > 0) ramDimms = live.DimmCount;
                        if (!ramMts.HasValue && live.RamSpeedMts > 0) ramMts = live.RamSpeedMts;
                    }
                }
            }

            string rawGuid = string.IsNullOrEmpty(machineGuidOverride) ? GetLocalMachineGuidRaw() : machineGuidOverride.Trim();
            string rawCpuid = hw != null ? GetString(hw, "cpuid", "UNKNOWN_CPUID") : "UNKNOWN_CPUID";
            string rawCpuName = hw != null ? GetString(hw, "cpuName", "AMD Ryzen AM5") : "AMD Ryzen AM5";
            string chipHash = ComputeAnonymousChipHash(rawGuid, rawCpuid, rawCpuName, isSim);

            string cleanCpuName = StripLocalPathsForCloud(rawCpuName);
            if (string.IsNullOrEmpty(cleanCpuName)) cleanCpuName = "AMD Ryzen AM5";
            string cleanProfile = NormalizeAllowedTelemetryProfileName(GetString(rawState, "profileName", "Standard"));
            string upgradedRaw = GetString(rawState, "upgradedFromProfile", string.Empty).Trim();
            string upgradedFrom = null;
            if (!string.IsNullOrEmpty(upgradedRaw) &&
                (string.Equals(upgradedRaw, "Express", StringComparison.OrdinalIgnoreCase) ||
                 string.Equals(upgradedRaw, "Quick", StringComparison.OrdinalIgnoreCase) ||
                 string.Equals(upgradedRaw, "Standard", StringComparison.OrdinalIgnoreCase) ||
                 string.Equals(upgradedRaw, "Overnight", StringComparison.OrdinalIgnoreCase) ||
                 string.Equals(upgradedRaw, "FullWeek", StringComparison.OrdinalIgnoreCase)))
            {
                upgradedFrom = NormalizeAllowedTelemetryProfileName(upgradedRaw);
            }

            Dictionary<string, object> payload = new Dictionary<string, object>();
            payload["chipHash"] = chipHash;
            payload["profileName"] = cleanProfile;
            payload["upgradedFrom"] = upgradedFrom;
            payload["appVersion"] = "3.4.0";
            payload["status"] = StripLocalPathsForCloud(stStatus);
            payload["simulated"] = isSim;
            payload["cpuName"] = cleanCpuName;
            payload["archGen"] = hw != null ? StripLocalPathsForCloud(GetString(hw, "archGeneration", string.Empty)) : string.Empty;
            payload["codeName"] = hw != null ? StripLocalPathsForCloud(GetString(hw, "codeName", string.Empty)) : string.Empty;
            payload["cpuid"] = hw != null ? StripLocalPathsForCloud(GetString(hw, "cpuid", string.Empty)) : string.Empty;
            payload["smuVersion"] = hw != null ? StripLocalPathsForCloud(GetString(hw, "smuVersion", string.Empty)) : string.Empty;
            payload["isX3d"] = hw != null && GetBool(hw, "isX3d", cleanCpuName.IndexOf("X3D", StringComparison.OrdinalIgnoreCase) >= 0);
            payload["bclkMhz"] = bclkVal;
            payload["fusedFmaxMhz"] = fusedFmax.HasValue ? (object)fusedFmax.Value : null;
            payload["truePeakFmaxMhz"] = truePeakFmax.HasValue ? (object)truePeakFmax.Value : null;
            payload["physicalCores"] = physCores;
            payload["logicalThreads"] = hw != null ? GetInt(hw, "logicalThreads", physCores * 2) : (physCores * 2);
            payload["ccds"] = hw != null ? Math.Max(1, GetInt(hw, "ccds", 1)) : 1;
            payload["mbVendor"] = hw != null ? StripLocalPathsForCloud(GetString(hw, "mbVendor", string.Empty)) : string.Empty;
            payload["mbName"] = hw != null ? StripLocalPathsForCloud(GetString(hw, "mbName", string.Empty)) : string.Empty;
            payload["biosVersion"] = hw != null ? StripLocalPathsForCloud(GetString(hw, "biosVersion", string.Empty)) : string.Empty;
            payload["agesaVersion"] = hw != null ? StripLocalPathsForCloud(GetString(hw, "agesaVersion", string.Empty)) : string.Empty;
            payload["ramGb"] = ramGb.HasValue ? (object)ramGb.Value : null;
            payload["ramDimms"] = ramDimms.HasValue ? (object)ramDimms.Value : null;
            payload["ramMts"] = ramMts.HasValue ? (object)ramMts.Value : null;
            payload["phase0RamGatePassed"] = !string.Equals(stStatus, "ABORTED_BASELINE_UNSTABLE", StringComparison.OrdinalIgnoreCase);
            payload["pboSelectedName"] = pbo != null ? (object)StripLocalPathsForCloud(GetString(pbo, "selectedName", GetString(pbo, "mode", string.Empty))) : null;
            payload["pboPpt"] = pbo != null ? (object)GetNullableInt(pbo, "ppt") : null;
            payload["pboTdc"] = pbo != null ? (object)GetNullableInt(pbo, "tdc") : null;
            payload["pboEdc"] = pbo != null ? (object)GetNullableInt(pbo, "edc") : null;
            payload["pboFmaxMhz"] = pbo != null ? (object)GetNullableInt(pbo, "fmaxMhz") : null;
            payload["safetyBufferCo"] = buf;
            payload["avgFinalCo"] = avgFinalCo;
            payload["minFinalCo"] = minFinalCo.HasValue ? (object)minFinalCo.Value : null;
            payload["maxFinalCo"] = maxFinalCo.HasValue ? (object)maxFinalCo.Value : null;
            payload["coSpread"] = coSpread.HasValue ? (object)coSpread.Value : null;
            payload["ccd0AvgCo"] = ccd0AvgCo.HasValue ? (object)ccd0AvgCo.Value : null;
            payload["ccd1AvgCo"] = ccd1AvgCo.HasValue ? (object)ccd1AvgCo.Value : null;
            payload["bestCppcCoreCo"] = bestCppcCo.HasValue ? (object)bestCppcCo.Value : null;
            payload["worstCppcCoreCo"] = worstCppcCo.HasValue ? (object)worstCppcCo.Value : null;
            payload["stretchKneesCapped"] = stretchCapped;
            payload["maxStretchGap"] = maxStretchGap;
            payload["hardCrashes"] = Math.Max(hardCrashTotal, histHardTotal);
            payload["softErrors"] = Math.Max(softErrorTotal, histSoftTotal);
            payload["soakHours"] = soakHrs;
            payload["runDurationMin"] = runDurationMin.HasValue ? (object)runDurationMin.Value : null;
            payload["baseAllCoreOps"] = baseAc.HasValue ? (object)baseAc.Value : null;
            payload["finalAllCoreOps"] = finAc.HasValue ? (object)finAc.Value : null;
            payload["allCoreGainPct"] = acGain.HasValue ? (object)acGain.Value : null;
            payload["baseYcMultiSec"] = baseYc.HasValue ? (object)baseYc.Value : null;
            payload["finalYcMultiSec"] = finYc.HasValue ? (object)finYc.Value : null;
            payload["ycGainPct"] = ycGain.HasValue ? (object)ycGain.Value : null;
            payload["baseCbMulti"] = baseCb.HasValue ? (object)baseCb.Value : null;
            payload["finalCbMulti"] = finCb.HasValue ? (object)finCb.Value : null;
            payload["cbGainPct"] = cbGain.HasValue ? (object)cbGain.Value : null;
            payload["baseYcSingleSec"] = baseYcSc.HasValue ? (object)baseYcSc.Value : null;
            payload["finalYcSingleSec"] = finYcSc.HasValue ? (object)finYcSc.Value : null;
            payload["ycSingleGainPct"] = ycScGain.HasValue ? (object)ycScGain.Value : null;
            payload["baseCbSingle"] = baseCbSc.HasValue ? (object)baseCbSc.Value : null;
            payload["finalCbSingle"] = finCbSc.HasValue ? (object)finCbSc.Value : null;
            payload["cbSingleGainPct"] = cbScGain.HasValue ? (object)cbScGain.Value : null;
            payload["basePeakTempC"] = baseTemp.HasValue ? (object)baseTemp.Value : null;
            payload["finalPeakTempC"] = finTemp.HasValue ? (object)finTemp.Value : null;
            payload["tempDeltaC"] = tempDelta.HasValue ? (object)tempDelta.Value : null;
            payload["phaseTemps"] = new Dictionary<string, object>();
            payload["cores"] = coreList.ToArray();
            payload["failureBreakdown"] = failureBreakdown.ToArray();

            string jsonAudit = CreateSerializer().Serialize(payload);
            AssertTelemetryPayloadHasNoPii(jsonAudit, rawGuid);
            return payload;
        }

        public static bool NeedsLiveSiliconLotterySync(UndervoltyState state)
        {
            if (state == null || !state.HasState || state.IsSampleShowcase || state.IsSimulated)
            {
                return false;
            }
            if (!string.Equals(state.Status, "COMPLETED", StringComparison.OrdinalIgnoreCase))
            {
                return false;
            }
            SiliconLotteryInfo sl = state.SiliconLottery;
            if (sl == null)
            {
                return true;
            }
            if (string.Equals(sl.Source, "offline-am5-prior", StringComparison.OrdinalIgnoreCase))
            {
                return true;
            }
            if (string.IsNullOrEmpty(sl.TelemetrySyncedUtc) &&
                !string.Equals(sl.Source, "live-d1-cohort", StringComparison.OrdinalIgnoreCase))
            {
                return true;
            }
            return false;
        }

        private static IDictionary<string, object> PostTelemetryJson(
            string endpointUrl,
            string jsonBody,
            int timeoutMs,
            out int httpStatus,
            out string errorMsg)
        {
            httpStatus = 0;
            errorMsg = string.Empty;
            try
            {
                ServicePointManager.SecurityProtocol |= (SecurityProtocolType)3072; // TLS 1.2
            }
            catch
            {
            }

            byte[] bodyBytes = new UTF8Encoding(false).GetBytes(jsonBody ?? "{}");
            if (bodyBytes.Length > MaxTelemetryBytes)
            {
                errorMsg = "Telemetry payload exceeds 32 KB limit.";
                return null;
            }

            try
            {
                HttpWebRequest req = (HttpWebRequest)WebRequest.Create(endpointUrl);
                req.Method = "POST";
                req.ContentType = "application/json; charset=utf-8";
                req.Accept = "application/json";
                req.UserAgent = "Undervolty/3.4.0";
                req.Timeout = timeoutMs;
                req.ReadWriteTimeout = timeoutMs;
                req.ContentLength = bodyBytes.Length;
                ConfigureHttpProxy(req);

                using (Stream reqStream = req.GetRequestStream())
                {
                    reqStream.Write(bodyBytes, 0, bodyBytes.Length);
                }

                using (HttpWebResponse resp = (HttpWebResponse)req.GetResponse())
                {
                    httpStatus = (int)resp.StatusCode;
                    using (Stream respStream = resp.GetResponseStream())
                    using (StreamReader sr = new StreamReader(respStream, Encoding.UTF8))
                    {
                        string respBody = sr.ReadToEnd();
                        IDictionary<string, object> parsed = ParseJsonObject(respBody);
                        if (parsed == null)
                        {
                            errorMsg = "Unexpected response from Silicon Lottery telemetry API.";
                        }
                        return parsed;
                    }
                }
            }
            catch (WebException wex)
            {
                if (wex.Response != null)
                {
                    try
                    {
                        using (HttpWebResponse errResp = (HttpWebResponse)wex.Response)
                        {
                            httpStatus = (int)errResp.StatusCode;
                            using (Stream es = errResp.GetResponseStream())
                            using (StreamReader sr = new StreamReader(es, Encoding.UTF8))
                            {
                                string body = sr.ReadToEnd();
                                IDictionary<string, object> errObj = ParseJsonObject(body);
                                string srvMsg = errObj != null ? GetString(errObj, "error", string.Empty) : string.Empty;
                                errorMsg = !string.IsNullOrEmpty(srvMsg)
                                    ? string.Format(CultureInfo.InvariantCulture, "Telemetry HTTP {0}: {1}", httpStatus, srvMsg)
                                    : string.Format(CultureInfo.InvariantCulture, "Telemetry HTTP {0}.", httpStatus);
                            }
                        }
                    }
                    catch
                    {
                        errorMsg = "Telemetry request failed: " + wex.Message;
                    }
                }
                else
                {
                    errorMsg = "Could not reach Silicon Lottery API (offline or firewall): " + wex.Message;
                }
                return null;
            }
            catch (Exception ex)
            {
                errorMsg = "Telemetry error: " + ex.Message;
                return null;
            }
        }

        private static SiliconLotteryInfo ParseSiliconLotteryDict(IDictionary<string, object> sl)
        {
            SiliconLotteryInfo info = new SiliconLotteryInfo();
            if (sl == null) return info;
            info.Tier = GetString(sl, "tier", string.Empty);
            info.TopPercent = GetNullableDouble(sl, "topPercent");
            info.Percentile = GetNullableDouble(sl, "percentile");
            info.YourAvgCo = GetNullableDouble(sl, "yourAvgCo");
            info.IsEclkOverclock = GetBool(sl, "isEclkOverclock", false);
            info.BclkMhz = GetNullableDouble(sl, "bclkMhz");
            info.Equiv100AvgCo = GetNullableDouble(sl, "equiv100AvgCo");
            info.CohortLabel = GetString(sl, "cohortLabel", string.Empty);
            info.CohortType = GetString(sl, "cohortType", string.Empty);
            int? sampleSz = GetNullableInt(sl, "sampleSize");
            if (!sampleSz.HasValue) sampleSz = GetNullableInt(sl, "liveSampleCount");
            info.SampleSize = sampleSz;
            info.Source = GetString(sl, "source", string.Empty);
            info.ComputedUtc = GetString(sl, "computedUtc", string.Empty);
            info.TelemetrySyncedUtc = GetString(sl, "telemetrySyncedUtc", string.Empty);
            info.Summary = GetString(sl, "summary", string.Empty);
            return info;
        }

        private static bool StatesMatchForTelemetryBackfill(IDictionary<string, object> a, IDictionary<string, object> b)
        {
            if (a == null || b == null) return false;
            if (!string.Equals(GetString(a, "status", string.Empty), "COMPLETED", StringComparison.OrdinalIgnoreCase))
            {
                return false;
            }
            IDictionary<string, object> hwA = GetDict(a, "hardware");
            IDictionary<string, object> hwB = GetDict(b, "hardware");
            string cpuidA = NormalizeCpuid8(hwA != null ? GetString(hwA, "cpuid", string.Empty) : string.Empty);
            string cpuidB = NormalizeCpuid8(hwB != null ? GetString(hwB, "cpuid", string.Empty) : string.Empty);
            if (!string.IsNullOrEmpty(cpuidA) && !string.IsNullOrEmpty(cpuidB) &&
                !string.Equals(cpuidA, cpuidB, StringComparison.OrdinalIgnoreCase))
            {
                return false;
            }
            string cpuA = NormalizeWhitespace(hwA != null ? GetString(hwA, "cpuName", string.Empty) : string.Empty);
            string cpuB = NormalizeWhitespace(hwB != null ? GetString(hwB, "cpuName", string.Empty) : string.Empty);
            if (!string.IsNullOrEmpty(cpuA) && !string.IsNullOrEmpty(cpuB) &&
                !string.Equals(cpuA, cpuB, StringComparison.OrdinalIgnoreCase))
            {
                return false;
            }

            string compA = GetString(a, "completedUtc", string.Empty).Trim();
            string compB = GetString(b, "completedUtc", string.Empty).Trim();
            if (!string.IsNullOrEmpty(compA) && !string.IsNullOrEmpty(compB) &&
                string.Equals(compA, compB, StringComparison.OrdinalIgnoreCase))
            {
                return true;
            }

            string profA = GetString(a, "profileName", string.Empty).Trim();
            string profB = GetString(b, "profileName", string.Empty).Trim();
            return !string.IsNullOrEmpty(profA) && string.Equals(profA, profB, StringComparison.OrdinalIgnoreCase);
        }

        public static SiliconLotterySyncResult SubmitSiliconLotteryTelemetry(
            IDictionary<string, object> rawState,
            double bclkOverride,
            string stateDir,
            string profileFilePath)
        {
            return SubmitSiliconLotteryTelemetry(rawState, bclkOverride, stateDir, profileFilePath, null);
        }

        public static SiliconLotterySyncResult SubmitSiliconLotteryTelemetry(
            IDictionary<string, object> rawState,
            double bclkOverride,
            string stateDir,
            string profileFilePath,
            string telemetryEndpointOverride)
        {
            SiliconLotterySyncResult res = new SiliconLotterySyncResult();

            TelemetryConsentInfo consent = LoadTelemetryConsent(stateDir);
            if (consent == null || !consent.OptedIn)
            {
                res.Ok = false;
                res.Sent = false;
                res.Reason = "OptedOut";
                return res;
            }

            if (rawState == null)
            {
                res.Ok = false;
                res.Sent = false;
                res.Reason = "MissingState";
                return res;
            }

            if (GetBool(rawState, "simulated", false))
            {
                res.Ok = false;
                res.Sent = false;
                res.Reason = "SimulatedRun";
                return res;
            }

            string status = GetString(rawState, "status", string.Empty).Trim();
            if (!string.Equals(status, "COMPLETED", StringComparison.OrdinalIgnoreCase))
            {
                res.Ok = false;
                res.Sent = false;
                res.Reason = "NotCompleted";
                return res;
            }

            Dictionary<string, object> payload;
            string jsonBody;
            try
            {
                payload = BuildAnonymousTelemetryPayload(rawState, bclkOverride, null);
                jsonBody = CreateSerializer().Serialize(payload);
            }
            catch (Exception ex)
            {
                res.Ok = false;
                res.Sent = false;
                res.Reason = "PayloadValidationFailed";
                res.Error = ex.Message;
                return res;
            }

            res.Payload = payload;

            // Always persist exact outgoing anonymous payload locally for 100% transparency
            if (!string.IsNullOrEmpty(stateDir))
            {
                try
                {
                    WriteTextAtomic(Path.Combine(stateDir, "telemetry_last_payload.json"), jsonBody);
                }
                catch
                {
                }
            }

            string endpoint = string.IsNullOrEmpty(telemetryEndpointOverride)
                ? TelemetryEndpointUrl
                : telemetryEndpointOverride.Trim();

            int httpStatus;
            string err;
            IDictionary<string, object> resp = PostTelemetryJson(endpoint, jsonBody, 10000, out httpStatus, out err);
            res.Sent = true;
            if (resp == null || !GetBool(resp, "ok", false))
            {
                res.Ok = false;
                res.Reason = "HttpError";
                res.Error = !string.IsNullOrEmpty(err)
                    ? err
                    : GetString(resp, "error", "Telemetry API returned an error.");
                return res;
            }

            IDictionary<string, object> slResp = GetDict(resp, "siliconLottery");
            if (slResp == null)
            {
                res.Ok = true;
                res.Reason = "SubmittedNoCohort";
                return res;
            }

            string nowIso = DateTime.UtcNow.ToString("O", CultureInfo.InvariantCulture);
            Dictionary<string, object> slPersist = new Dictionary<string, object>();
            foreach (KeyValuePair<string, object> kv in slResp)
            {
                slPersist[kv.Key] = kv.Value;
            }
            int? sampleSz = GetNullableInt(slPersist, "sampleSize");
            if (!sampleSz.HasValue) sampleSz = GetNullableInt(slPersist, "liveSampleCount");
            if (sampleSz.HasValue)
            {
                slPersist["sampleSize"] = sampleSz.Value;
                if (!slPersist.ContainsKey("liveSampleCount"))
                {
                    slPersist["liveSampleCount"] = sampleSz.Value;
                }
            }
            slPersist["source"] = "live-d1-cohort";
            slPersist["computedUtc"] = nowIso;
            slPersist["telemetrySyncedUtc"] = nowIso;

            SiliconLotteryInfo slInfo = ParseSiliconLotteryDict(slPersist);
            res.Ok = true;
            res.Reason = "Submitted";
            res.SiliconLottery = slInfo;

            string normProfilePath = string.Empty;
            if (!string.IsNullOrEmpty(profileFilePath) && File.Exists(profileFilePath))
            {
                try
                {
                    normProfilePath = Path.GetFullPath(profileFilePath);
                    IDictionary<string, object> pDoc = ParseJsonObject(ReadTextShared(normProfilePath));
                    if (pDoc != null)
                    {
                        IDictionary<string, object> embState = GetDict(pDoc, "state");
                        if (embState != null)
                        {
                            embState["siliconLottery"] = slPersist;
                            if (!string.IsNullOrEmpty(slInfo.Tier))
                            {
                                pDoc["lotteryTier"] = slInfo.Tier;
                            }
                            if (slInfo.Percentile.HasValue)
                            {
                                pDoc["lotteryPercentile"] = Math.Max(1, Math.Min(99, (int)Math.Round(slInfo.Percentile.Value)));
                            }
                        }
                        else
                        {
                            pDoc["siliconLottery"] = slPersist;
                        }
                        WriteTextAtomic(normProfilePath, CreateSerializer().Serialize(pDoc));
                        res.ProfileUpdated = true;
                    }
                }
                catch
                {
                }
            }

            if (!string.IsNullOrEmpty(stateDir))
            {
                string statePath = Path.Combine(stateDir, "state.json");
                if (File.Exists(statePath))
                {
                    try
                    {
                        string normStatePath = Path.GetFullPath(statePath);
                        if (!string.Equals(normStatePath, normProfilePath, StringComparison.OrdinalIgnoreCase))
                        {
                            IDictionary<string, object> stDoc = ParseJsonObject(ReadTextShared(normStatePath));
                            if (stDoc != null && StatesMatchForTelemetryBackfill(stDoc, rawState))
                            {
                                stDoc["siliconLottery"] = slPersist;
                                WriteTextAtomic(normStatePath, CreateSerializer().Serialize(stDoc));
                                res.StateUpdated = true;
                            }
                        }
                        else
                        {
                            res.StateUpdated = res.ProfileUpdated;
                        }
                    }
                    catch
                    {
                    }
                }
            }

            return res;
        }

        // ==============================================================================
        // CROSS-ECOSYSTEM USB GPU PROFILE (.uvgpu.json) IMPORTER
        // ==============================================================================

        public static GpuProfileImportResult ImportUsbGpuProfiles(string usbDriveRoot, string profilesDir)
        {
            GpuProfileImportResult result = new GpuProfileImportResult();
            if (string.IsNullOrEmpty(usbDriveRoot) || string.IsNullOrEmpty(profilesDir))
            {
                return result;
            }

            string targetDir = Path.Combine(profilesDir, "gpu");
            result.TargetDir = targetDir;

            List<string> candidateDirs = new List<string>();
            try
            {
                if (File.Exists(usbDriveRoot) && usbDriveRoot.EndsWith(".uvgpu.json", StringComparison.OrdinalIgnoreCase))
                {
                    string parent = Path.GetDirectoryName(usbDriveRoot);
                    if (!string.IsNullOrEmpty(parent)) candidateDirs.Add(parent);
                }
                else if (Directory.Exists(usbDriveRoot))
                {
                    string d1 = Path.Combine(usbDriveRoot, "undervolty", "profiles");
                    string d2 = Path.Combine(usbDriveRoot, "profiles");
                    if (Directory.Exists(d1)) candidateDirs.Add(d1);
                    if (Directory.Exists(d2)) candidateDirs.Add(d2);
                    candidateDirs.Add(usbDriveRoot);
                }
            }
            catch
            {
                return result;
            }

            List<string> sourceFiles = new List<string>();
            HashSet<string> seen = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
            if (File.Exists(usbDriveRoot) && usbDriveRoot.EndsWith(".uvgpu.json", StringComparison.OrdinalIgnoreCase))
            {
                if (seen.Add(Path.GetFullPath(usbDriveRoot)))
                {
                    sourceFiles.Add(Path.GetFullPath(usbDriveRoot));
                }
            }
            else
            {
                for (int i = 0; i < candidateDirs.Count; i++)
                {
                    try
                    {
                        string[] files = Directory.GetFiles(candidateDirs[i], "*.uvgpu.json", SearchOption.TopDirectoryOnly);
                        for (int j = 0; j < files.Length; j++)
                        {
                            string full = Path.GetFullPath(files[j]);
                            if (seen.Add(full))
                            {
                                sourceFiles.Add(full);
                            }
                        }
                    }
                    catch
                    {
                    }
                }
            }

            if (sourceFiles.Count == 0)
            {
                return result;
            }

            try
            {
                if (!Directory.Exists(targetDir))
                {
                    Directory.CreateDirectory(targetDir);
                }
            }
            catch (Exception ex)
            {
                result.Ok = false;
                result.Errors.Add("Could not create GPU profiles directory: " + ex.Message);
                return result;
            }

            for (int i = 0; i < sourceFiles.Count; i++)
            {
                string srcPath = sourceFiles[i];
                try
                {
                    IDictionary<string, object> parsed = ParseJsonObject(ReadTextShared(srcPath));
                    if (parsed == null)
                    {
                        result.SkippedCount++;
                        continue;
                    }
                    int schemaVer = GetInt(parsed, "schemaVersion", 0);
                    if (schemaVer != 1)
                    {
                        result.SkippedCount++;
                        result.Errors.Add("Skipped unsupported schemaVersion in " + Path.GetFileName(srcPath));
                        continue;
                    }

                    string fileStem = Path.GetFileName(srcPath);
                    if (fileStem.EndsWith(".uvgpu.json", StringComparison.OrdinalIgnoreCase))
                    {
                        fileStem = fileStem.Substring(0, fileStem.Length - ".uvgpu.json".Length);
                    }
                    string rawId = GetString(parsed, "id", fileStem);
                    string slug = SanitizeProfileSlug(string.IsNullOrEmpty(rawId) ? fileStem : rawId);
                    string rawName = StripLocalPathsForCloud(GetString(parsed, "name", slug));
                    if (string.IsNullOrEmpty(rawName)) rawName = slug;

                    Dictionary<string, object> clean = new Dictionary<string, object>();
                    clean["schemaVersion"] = 1;
                    clean["id"] = slug;
                    clean["name"] = rawName;
                    string savedUtc = GetString(parsed, "savedUtc", string.Empty).Trim();
                    clean["savedUtc"] = string.IsNullOrEmpty(savedUtc)
                        ? DateTime.UtcNow.ToString("O", CultureInfo.InvariantCulture)
                        : savedUtc;
                    clean["sourcePlatform"] = StripLocalPathsForCloud(GetString(parsed, "sourcePlatform", "UndervoltyUSB-Linux"));
                    clean["gpuVendor"] = StripLocalPathsForCloud(GetString(parsed, "gpuVendor", "Unknown"));
                    clean["gpuName"] = StripLocalPathsForCloud(GetString(parsed, "gpuName", string.Empty));
                    clean["pciDeviceId"] = StripLocalPathsForCloud(GetString(parsed, "pciDeviceId", string.Empty));
                    clean["driverVersion"] = StripLocalPathsForCloud(GetString(parsed, "driverVersion", string.Empty));
                    clean["method"] = StripLocalPathsForCloud(GetString(parsed, "method", "probe_only"));
                    clean["coreClockOffsetMhz"] = GetInt(parsed, "coreClockOffsetMhz", 0);
                    int? maxCap = GetNullableInt(parsed, "maxLockedClockMhz");
                    clean["maxLockedClockMhz"] = maxCap.HasValue ? (object)maxCap.Value : null;
                    int? tgtMv = GetNullableInt(parsed, "targetVoltageMv");
                    clean["targetVoltageMv"] = tgtMv.HasValue ? (object)tgtMv.Value : null;
                    clean["memClockOffsetMhz"] = GetInt(parsed, "memClockOffsetMhz", 0);
                    double? pwrW = GetNullableDouble(parsed, "powerLimitWatts");
                    clean["powerLimitWatts"] = pwrW.HasValue ? (object)pwrW.Value : null;
                    double? pwrPct = GetNullableDouble(parsed, "powerLimitPct");
                    clean["powerLimitPct"] = pwrPct.HasValue ? (object)pwrPct.Value : null;
                    IDictionary<string, object> capsDict = GetDict(parsed, "capabilities");
                    clean["capabilities"] = capsDict != null ? (object)capsDict : new Dictionary<string, object>();
                    IDictionary<string, object> baseDict = GetDict(parsed, "baseline");
                    clean["baseline"] = baseDict != null ? (object)baseDict : new Dictionary<string, object>();
                    IDictionary<string, object> tunedDict = GetDict(parsed, "tuned");
                    clean["tuned"] = tunedDict != null ? (object)tunedDict : new Dictionary<string, object>();
                    clean["notes"] = StripLocalPathsForCloud(GetString(parsed, "notes", string.Empty));

                    string destPath = Path.Combine(targetDir, slug + ".uvgpu.json");
                    WriteTextAtomic(destPath, CreateSerializer().Serialize(clean));
                    result.ImportedCount++;
                    result.ImportedFiles.Add(destPath);
                }
                catch (Exception ex)
                {
                    result.SkippedCount++;
                    result.Errors.Add("Failed importing " + Path.GetFileName(srcPath) + ": " + ex.Message);
                }
            }

            result.Ok = (result.Errors.Count == 0);
            return result;
        }

        public static SavedProfileEntry ImportUsbDriveProfiles(
            string usbDriveRoot,
            string profilesDir,
            out int importedGpuCount,
            out string errorMsg)
        {
            importedGpuCount = 0;
            errorMsg = string.Empty;
            if (string.IsNullOrEmpty(usbDriveRoot) || string.IsNullOrEmpty(profilesDir))
            {
                errorMsg = "USB root and profiles directory are required.";
                return null;
            }

            // 1. Always import any companion .uvgpu.json GPU profiles on the USB drive
            GpuProfileImportResult gpuRes = ImportUsbGpuProfiles(usbDriveRoot, profilesDir);
            if (gpuRes != null)
            {
                importedGpuCount = gpuRes.ImportedCount;
            }

            // 2. Locate newest CPU .uvprofile.json or state\state.json on the USB root
            string usbDataRoot = Path.Combine(usbDriveRoot, "undervolty");
            if (!Directory.Exists(usbDataRoot))
            {
                usbDataRoot = usbDriveRoot;
            }

            string cpuSource = null;
            try
            {
                string profDir = Path.Combine(usbDataRoot, "profiles");
                if (Directory.Exists(profDir))
                {
                    string[] files = Directory.GetFiles(profDir, "*.uvprofile.json", SearchOption.TopDirectoryOnly);
                    DateTime newest = DateTime.MinValue;
                    for (int i = 0; i < files.Length; i++)
                    {
                        DateTime wt = File.GetLastWriteTimeUtc(files[i]);
                        if (cpuSource == null || wt > newest)
                        {
                            newest = wt;
                            cpuSource = files[i];
                        }
                    }
                }
            }
            catch
            {
            }

            if (string.IsNullOrEmpty(cpuSource))
            {
                string stPath = Path.Combine(usbDataRoot, "state", "state.json");
                if (File.Exists(stPath))
                {
                    cpuSource = stPath;
                }
            }

            if (string.IsNullOrEmpty(cpuSource))
            {
                if (importedGpuCount > 0)
                {
                    return null;
                }
                errorMsg = "No Undervolty USB CPU or GPU profiles found at selected drive root.";
                return null;
            }

            return ImportProfileFromFileOrFolder(cpuSource, profilesDir, string.Empty, out errorMsg);
        }
    }
}
