using System;
using System.Collections;
using System.Collections.Generic;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.Management;
using System.Net.Sockets;
using System.Reflection;
using System.Runtime.InteropServices;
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

        private static readonly object CpuCacheLock = new object();
        private static CpuIdentity _cachedLiveCpu;

        public static JavaScriptSerializer CreateSerializer()
        {
            JavaScriptSerializer ser = new JavaScriptSerializer();
            ser.MaxJsonLength = 32 * 1024 * 1024;
            ser.RecursionLimit = 64;
            return ser;
        }

        public static int ResolveEffectiveCo(int discoveredFinalCo, int userSafetyAddCo, int userAdjustCo)
        {
            int baseCo = discoveredFinalCo;
            int delta = userSafetyAddCo + userAdjustCo;
            if (baseCo <= 0 && delta >= 0)
            {
                return Math.Min(0, Math.Max(-50, baseCo + delta));
            }
            return Math.Min(10, Math.Max(-50, baseCo + delta));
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

        public static bool InstallAppToLocalPrograms(string sourceRepoRoot, out string installedExePath, out string errorMessage)
        {
            installedExePath = string.Empty;
            errorMessage = string.Empty;
            try
            {
                string localApp = Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData);
                if (string.IsNullOrEmpty(localApp))
                {
                    errorMessage = "Could not resolve LocalAppData directory.";
                    return false;
                }

                string appDir = Path.Combine(Path.Combine(localApp, "Programs"), "Undervolty");
                string dataDir = Path.Combine(localApp, "Undervolty");
                Directory.CreateDirectory(appDir);
                Directory.CreateDirectory(dataDir);
                Directory.CreateDirectory(Path.Combine(dataDir, "state"));
                Directory.CreateDirectory(Path.Combine(dataDir, "reports"));
                Directory.CreateDirectory(Path.Combine(dataDir, "logs"));
                Directory.CreateDirectory(Path.Combine(dataDir, "work"));
                Directory.CreateDirectory(Path.Combine(dataDir, "vendor"));

                string[] copyDirs = new string[] { "bin", "scripts", "config", "docs" };
                for (int i = 0; i < copyDirs.Length; i++)
                {
                    string srcSub = Path.Combine(sourceRepoRoot, copyDirs[i]);
                    if (Directory.Exists(srcSub))
                    {
                        CopyDirectoryRecursive(srcSub, Path.Combine(appDir, copyDirs[i]), true);
                    }
                }

                string[] copyFiles = new string[] { "Undervolty.bat", "Run-Undervolty.bat", "README.md", "LICENSE", "Undervolty-Uninstall.exe" };
                for (int i = 0; i < copyFiles.Length; i++)
                {
                    string srcFile = Path.Combine(sourceRepoRoot, copyFiles[i]);
                    if (File.Exists(srcFile))
                    {
                        File.Copy(srcFile, Path.Combine(appDir, copyFiles[i]), true);
                    }
                }

                // Non-destructively migrate any existing tunes/reports/vendor tools into persistent DataDir
                string[] dataDirs = new string[] { "state", "reports", "vendor" };
                for (int i = 0; i < dataDirs.Length; i++)
                {
                    string srcData = Path.Combine(sourceRepoRoot, dataDirs[i]);
                    if (Directory.Exists(srcData))
                    {
                        CopyDirectoryRecursive(srcData, Path.Combine(dataDir, dataDirs[i]), false);
                    }
                }

                installedExePath = Path.Combine(Path.Combine(appDir, "bin"), Path.Combine("Undervolty", "Undervolty.exe"));
                if (!File.Exists(installedExePath))
                {
                    errorMessage = "Installed Undervolty.exe was not found after copying files.";
                    return false;
                }

                Dictionary<string, object> manifest = new Dictionary<string, object>();
                manifest["installMode"] = "installed";
                manifest["version"] = "2.4.0";
                manifest["appDir"] = appDir;
                manifest["dataDir"] = dataDir;
                manifest["installedUtc"] = DateTime.UtcNow.ToString("O", CultureInfo.InvariantCulture);
                WriteTextAtomic(Path.Combine(appDir, "install_manifest.json"), CreateSerializer().Serialize(manifest));

                EnsureAppLocatorRegistry(appDir, installedExePath);
                try
                {
                    using (RegistryKey key = Registry.CurrentUser.CreateSubKey(AppLocatorRegKeyPath))
                    {
                        if (key != null)
                        {
                            key.SetValue("DataRoot", dataDir, RegistryValueKind.String);
                        }
                    }
                }
                catch
                {
                }

                CreateStartMenuShortcut(appDir, installedExePath);

                // Register in Windows Settings -> Installed Apps (Add/Remove Programs)
                try
                {
                    using (RegistryKey uKey = Registry.CurrentUser.CreateSubKey(@"Software\Microsoft\Windows\CurrentVersion\Uninstall\Undervolty"))
                    {
                        if (uKey != null)
                        {
                            string icoPath = Path.Combine(Path.GetDirectoryName(installedExePath) ?? appDir, "Undervolty.ico");
                            string uninstallExe = Path.Combine(appDir, "Undervolty-Uninstall.exe");
                            string uninstallTarget = File.Exists(uninstallExe) ? uninstallExe : installedExePath;
                            uKey.SetValue("DisplayName", "Undervolty - AMD Ryzen AM5 Curve Optimizer", RegistryValueKind.String);
                            uKey.SetValue("DisplayVersion", "2.4.0", RegistryValueKind.String);
                            uKey.SetValue("Publisher", "Undervolty Open Source", RegistryValueKind.String);
                            uKey.SetValue("DisplayIcon", File.Exists(icoPath) ? icoPath : (installedExePath + ",0"), RegistryValueKind.String);
                            uKey.SetValue("InstallLocation", appDir, RegistryValueKind.String);
                            uKey.SetValue("UninstallString", string.Format("\"{0}\" --uninstall", uninstallTarget), RegistryValueKind.String);
                            uKey.SetValue("QuietUninstallString", string.Format("\"{0}\" --uninstall --silent", uninstallTarget), RegistryValueKind.String);
                            uKey.SetValue("NoModify", 1, RegistryValueKind.DWord);
                            uKey.SetValue("NoRepair", 1, RegistryValueKind.DWord);
                        }
                    }
                }
                catch
                {
                }

                // If HKCU\...\Run\Undervolty is already registered, retarget it to the installed path
                bool runReg;
                bool approved;
                GetTrayStartupStatus(out runReg, out approved);
                if (runReg)
                {
                    RegisterUserTrayStartup(appDir, installedExePath);
                }

                return true;
            }
            catch (Exception ex)
            {
                errorMessage = ex.Message;
                return false;
            }
        }

        private static void CopyDirectoryRecursive(string sourceDir, string destDir, bool overwriteExisting)
        {
            Directory.CreateDirectory(destDir);
            string[] files = Directory.GetFiles(sourceDir);
            for (int i = 0; i < files.Length; i++)
            {
                string name = Path.GetFileName(files[i]);
                if (string.IsNullOrEmpty(name)) continue;
                string dst = Path.Combine(destDir, name);
                if (overwriteExisting || !File.Exists(dst))
                {
                    File.Copy(files[i], dst, overwriteExisting);
                }
            }
            string[] subDirs = Directory.GetDirectories(sourceDir);
            for (int i = 0; i < subDirs.Length; i++)
            {
                string name = Path.GetFileName(subDirs[i]);
                if (string.IsNullOrEmpty(name)) continue;
                CopyDirectoryRecursive(subDirs[i], Path.Combine(destDir, name), overwriteExisting);
            }
        }

        public static int RunSelfUninstall(string repoRoot, bool silent, bool wipeData)
        {
            string dataRoot = ResolveDataRoot(repoRoot);
            if (!silent)
            {
                System.Windows.Forms.DialogResult dr = System.Windows.Forms.MessageBox.Show(
                    string.Format(
                        CultureInfo.InvariantCulture,
                        "Uninstall Undervolty from:\n{0}\n\nYour saved Curve Optimizer profiles in:\n{1}\nwill be preserved unless you delete that folder manually.",
                        repoRoot,
                        dataRoot),
                    "Uninstall Undervolty",
                    System.Windows.Forms.MessageBoxButtons.YesNo,
                    System.Windows.Forms.MessageBoxIcon.Question);
                if (dr != System.Windows.Forms.DialogResult.Yes)
                {
                    return 0;
                }
            }

            try { UnregisterUserTrayStartup(); } catch { }
            try { Registry.CurrentUser.DeleteSubKeyTree(@"Software\Microsoft\Windows\CurrentVersion\Uninstall\Undervolty", false); } catch { }
            try { Registry.CurrentUser.DeleteSubKeyTree(AppLocatorRegKeyPath, false); } catch { }

            try
            {
                string appData = Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData);
                string startLnk = Path.Combine(appData, "Microsoft", "Windows", "Start Menu", "Programs", "Undervolty.lnk");
                if (File.Exists(startLnk)) File.Delete(startLnk);
            }
            catch { }

            try
            {
                string desktop = Environment.GetFolderPath(Environment.SpecialFolder.DesktopDirectory);
                string deskLnk = Path.Combine(desktop, "Undervolty.lnk");
                if (File.Exists(deskLnk)) File.Delete(deskLnk);
            }
            catch { }

            if (wipeData && !string.IsNullOrEmpty(dataRoot) &&
                !string.Equals(dataRoot.TrimEnd('\\'), repoRoot.TrimEnd('\\'), StringComparison.OrdinalIgnoreCase) &&
                Directory.Exists(dataRoot))
            {
                try { Directory.Delete(dataRoot, true); } catch { }
            }

            if (File.Exists(Path.Combine(repoRoot, "install_manifest.json")))
            {
                try
                {
                    ProcessStartInfo psi = new ProcessStartInfo();
                    psi.FileName = "cmd.exe";
                    psi.Arguments = string.Format("/c ping -n 2 127.0.0.1 >nul & rmdir /s /q \"{0}\"", repoRoot.TrimEnd('\\'));
                    psi.CreateNoWindow = true;
                    psi.UseShellExecute = false;
                    psi.WindowStyle = ProcessWindowStyle.Hidden;
                    Process.Start(psi);
                }
                catch { }
            }

            return 0;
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

        public static bool CreateStartMenuShortcut(string repoRoot, string exePath)
        {
            object shell = null;
            object shortcut = null;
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

                Type shellType = Type.GetTypeFromProgID("WScript.Shell");
                if (shellType == null)
                {
                    return false;
                }
                shell = Activator.CreateInstance(shellType);
                shortcut = shellType.InvokeMember(
                    "CreateShortcut",
                    BindingFlags.InvokeMethod,
                    null,
                    shell,
                    new object[] { lnkPath });

                Type scType = shortcut.GetType();
                scType.InvokeMember("TargetPath", BindingFlags.SetProperty, null, shortcut, new object[] { exePath });
                scType.InvokeMember("WorkingDirectory", BindingFlags.SetProperty, null, shortcut, new object[] { repoRoot });
                scType.InvokeMember("Description", BindingFlags.SetProperty, null, shortcut, new object[] { "Undervolty AMD AM5 Curve Optimizer Control Center" });

                string icoPath = Path.Combine(Path.GetDirectoryName(exePath) ?? repoRoot, "Undervolty.ico");
                string iconLoc = File.Exists(icoPath) ? icoPath : (exePath + ",0");
                scType.InvokeMember("IconLocation", BindingFlags.SetProperty, null, shortcut, new object[] { iconLoc });
                scType.InvokeMember("Save", BindingFlags.InvokeMethod, null, shortcut, null);
                return File.Exists(lnkPath);
            }
            catch
            {
                return false;
            }
            finally
            {
                if (shortcut != null && Marshal.IsComObject(shortcut))
                {
                    Marshal.ReleaseComObject(shortcut);
                }
                if (shell != null && Marshal.IsComObject(shell))
                {
                    Marshal.ReleaseComObject(shell);
                }
            }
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
                try
                {
                    using (ManagementObjectSearcher searcher = new ManagementObjectSearcher(
                        "SELECT Name, ProcessorId, NumberOfCores, NumberOfLogicalProcessors FROM Win32_Processor"))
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
                                break;
                            }
                        }
                    }
                }
                catch
                {
                    id.LogicalThreads = Environment.ProcessorCount;
                }
                _cachedLiveCpu = id;
                return id;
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
            string tmp = string.Format("{0}.tmp.{1}", path, Process.GetCurrentProcess().Id);
            byte[] bytes = new UTF8Encoding(false).GetBytes(content ?? string.Empty);

            using (FileStream fs = new FileStream(tmp, FileMode.Create, FileAccess.Write, FileShare.None))
            {
                fs.Write(bytes, 0, bytes.Length);
                fs.Flush(true);
            }

            for (int attempt = 1; attempt <= 5; attempt++)
            {
                try
                {
                    if (File.Exists(path))
                    {
                        File.Replace(tmp, path, null, true);
                    }
                    else
                    {
                        File.Move(tmp, path);
                    }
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
            snap.LogsDir = Path.Combine(snap.DataRoot, "logs");
            snap.ReportsDir = Path.Combine(snap.DataRoot, "reports");
            string logsDir = snap.LogsDir;
            string reportsDir = snap.ReportsDir;

            snap.LiveCpu = GetLiveCpuIdentity();
            snap.HasApplyScript = File.Exists(Path.Combine(reportsDir, "Apply-FinalOverclock.ps1"));

            bool runReg;
            bool approved;
            GetTrayStartupStatus(out runReg, out approved);
            snap.TrayRunRegistered = runReg;
            snap.TaskManagerStartupApproved = approved;

            string statePath = Path.Combine(snap.StateDir, "state.json");
            snap.State = LoadStateFile(statePath);
            snap.CrashAlert = LoadPostCrashAlert(Path.Combine(snap.StateDir, "post_crash_alert.json"));
            snap.BootMeta = LoadBootMeta(Path.Combine(snap.StateDir, "boot_auto_apply.json"));
            snap.BootGuard = LoadBootGuard(Path.Combine(snap.StateDir, "boot_apply_guard.json"));
            snap.RunHistory = LoadRunHistory(Path.Combine(snap.StateDir, "run_history.json"));
            snap.RecentEvents = LoadRecentEvents(Path.Combine(logsDir, "events.jsonl"), 40);

            // Detect active run via cross-elevation active_run.json heartbeat
            DetectActiveRun(snap);

            if (!snap.State.HasState && allowSampleFallback)
            {
                ApplySampleShowcase(snap);
            }
            else if (snap.State.HasState)
            {
                snap.CpuMatch = CompareCpuIdentity(snap.State.Hardware, snap.LiveCpu);
                snap.BiosGuide = ResolveVendorBiosGuide(snap.State.Hardware.MbVendor, snap.State.Hardware.MbName);
            }
            else
            {
                snap.BiosGuide = ResolveVendorBiosGuide(string.Empty, string.Empty);
                snap.State.Hardware.CpuName = string.IsNullOrEmpty(snap.LiveCpu.CpuName) ? "AMD Ryzen AM5" : snap.LiveCpu.CpuName;
                snap.State.Hardware.PhysicalCores = snap.LiveCpu.PhysicalCores;
                snap.State.Hardware.LogicalThreads = snap.LiveCpu.LogicalThreads;
            }

            // Determine Startup Auto-Apply effective status & overall tray health state
            bool bootInstalled = snap.BootMeta.Installed &&
                                 !string.Equals(snap.BootMeta.Status, "DISABLED_CPU_CHANGED", StringComparison.OrdinalIgnoreCase);
            snap.StartupAutoApplyEffective = bootInstalled && snap.TaskManagerStartupApproved;

            ComputeNextRecommendedProfile(snap);
            ComputeHealthState(snap);
            return snap;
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
                    DateTime approxBoot = DateTime.UtcNow.AddMilliseconds(-(Environment.TickCount & Int32.MaxValue));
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

            if (snap.State.HasState && string.Equals(snap.State.Status, "RUNNING", StringComparison.OrdinalIgnoreCase))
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

        public static bool ShouldAutoShowCrashDialog(AppSnapshot snap)
        {
            if (snap == null) return false;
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

        private static void ComputeHealthState(AppSnapshot snap)
        {
            bool guardTripped = string.Equals(snap.BootGuard.Status, "TRIPPED", StringComparison.OrdinalIgnoreCase) ||
                                string.Equals(snap.BootGuard.Status, "POST_CRASH_HOLD", StringComparison.OrdinalIgnoreCase);
            bool guardCpuChanged = string.Equals(snap.BootGuard.Status, "CPU_CHANGED", StringComparison.OrdinalIgnoreCase) ||
                                   string.Equals(snap.BootMeta.Status, "DISABLED_CPU_CHANGED", StringComparison.OrdinalIgnoreCase);

            if ((snap.CrashAlert.Active && !snap.CrashAlert.Acknowledged) || guardTripped)
            {
                snap.HealthState = TrayHealthState.WarningCrashHold;
                snap.HealthBadgeText = "POST-CRASH HOLD (CO=0)";
            }
            else if (guardCpuChanged || (snap.State.HasState && !snap.CpuMatch.Matches))
            {
                snap.HealthState = TrayHealthState.CpuChanged;
                snap.HealthBadgeText = "NEW CPU DETECTED";
            }
            else if (snap.IsRunActive)
            {
                snap.HealthState = TrayHealthState.Running;
                snap.HealthBadgeText = string.Format("TUNING ({0:F0}%)", snap.State.Progress.PercentComplete);
            }
            else if (snap.BootMeta.Installed && !snap.TaskManagerStartupApproved)
            {
                snap.HealthState = TrayHealthState.PausedAtStock;
                snap.HealthBadgeText = "PAUSED IN TASK MANAGER";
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
            st.AbortReason = GetString(root, "abortReason", string.Empty);
            st.SafetyBufferCo = GetInt(root, "safetyBufferCo", 2);
            st.UserSafetyAddCo = ClampSafetyMargin(GetInt(root, "userSafetyAddCo", 0));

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

                        int? discVal = GetNullableInt(cd, "discoveredFinalCo");
                        int? finRec = GetNullableInt(cd, "finalRecommendedCo");
                        int userAdj = ClampCoreAdjust(GetInt(cd, "userAdjustCo", 0));

                        int discovered;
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
                        else if (cr.RoughLimit.HasValue)
                        {
                            discovered = cr.RoughLimit.Value;
                        }
                        else
                        {
                            discovered = 0;
                        }

                        cr.DiscoveredFinalCo = discovered;
                        cr.UserAdjustCo = userAdj;
                        cr.FinalRecommendedCo = ResolveEffectiveCo(discovered, st.UserSafetyAddCo, userAdj);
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
            }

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

        public static void RequestGracefulStop(string stateDir)
        {
            string stopFile = Path.Combine(stateDir, "stop.requested");
            string payload = string.Format(CultureInfo.InvariantCulture, "RequestedUtc={0:O}\nSource=UndervoltyApp\n", DateTime.UtcNow);
            WriteTextAtomic(stopFile, payload);
        }

        public static string ResolvePwshExecutable()
        {
            string pf = Environment.GetFolderPath(Environment.SpecialFolder.ProgramFiles);
            string[] candidates = new string[]
            {
                Path.Combine(pf, "PowerShell", "7", "pwsh.exe"),
                @"C:\Program Files\PowerShell\7\pwsh.exe",
                Path.Combine(pf, "PowerShell", "7-preview", "pwsh.exe")
            };
            for (int i = 0; i < candidates.Length; i++)
            {
                if (File.Exists(candidates[i]))
                {
                    return candidates[i];
                }
            }
            return "pwsh.exe";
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

            try
            {
                ProcessStartInfo psi = new ProcessStartInfo();
                psi.FileName = ResolvePwshExecutable();
                psi.Arguments = string.Format("-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File \"{0}\" {1}", scriptPath, scriptArgs);
                psi.WorkingDirectory = repoRoot;
                psi.UseShellExecute = true;
                psi.Verb = "runas";
                psi.WindowStyle = ProcessWindowStyle.Hidden;

                using (Process p = Process.Start(psi))
                {
                    if (p != null && waitForExit)
                    {
                        p.WaitForExit(30000);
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

        public static bool LaunchElevatedTuningRun(
            string repoRoot,
            string profileName,
            bool deepenExisting,
            bool forceFresh,
            bool includeCinebench,
            out string errorMsg)
        {
            errorMsg = string.Empty;
            string scriptPath = Path.Combine(repoRoot, "scripts", "Start-OverclockFinder.ps1");
            if (!File.Exists(scriptPath))
            {
                errorMsg = "Start-OverclockFinder.ps1 was not found in scripts\\.";
                return false;
            }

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
            if (includeCinebench)
            {
                args.Append(" -IncludeCinebench");
            }

            try
            {
                ProcessStartInfo psi = new ProcessStartInfo();
                psi.FileName = ResolvePwshExecutable();
                psi.Arguments = args.ToString();
                psi.WorkingDirectory = repoRoot;
                psi.UseShellExecute = true;
                psi.Verb = "runas";
                psi.WindowStyle = ProcessWindowStyle.Normal;
                Process.Start(psi);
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
                    if (!ready)
                    {
                        string webScript = Path.Combine(repoRoot, "scripts", "Start-WebDashboard.ps1");
                        if (File.Exists(webScript))
                        {
                            ProcessStartInfo psi = new ProcessStartInfo();
                            psi.FileName = ResolvePwshExecutable();
                            psi.Arguments = string.Format(
                                CultureInfo.InvariantCulture,
                                "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File \"{0}\" -Port {1} -NoBrowser",
                                webScript,
                                port);
                            psi.WorkingDirectory = repoRoot;
                            psi.UseShellExecute = false;
                            psi.CreateNoWindow = true;
                            Process.Start(psi);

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
                        Process.Start(openPsi);
                    }
                }
                catch
                {
                }
            });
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

        public static void ApplySampleShowcase(AppSnapshot snap)
        {
            UndervoltyState st = new UndervoltyState();
            st.HasState = true;
            st.IsSampleShowcase = true;
            st.Status = "COMPLETED";
            st.ProfileName = "Standard";
            st.UpgradedFromProfile = "Express";
            st.CurrentPhase = "Phase7_FinalBenchmarkAndReport";
            st.CompletedUtc = DateTime.UtcNow.AddHours(-2).ToString("O");
            st.UpdatedUtc = st.CompletedUtc;
            st.SafetyBufferCo = 2;
            st.UserSafetyAddCo = 1;
            st.SoakHours = 0.50;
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

            st.PboEnvelope.Mode = "High_200W";
            st.PboEnvelope.Ppt = 200;
            st.PboEnvelope.Tdc = 150;
            st.PboEnvelope.Edc = 210;

            st.Progress.PhaseIndex = 7;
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
            snap.BootMeta.ProfileName = "Standard";
            snap.BootMeta.CpuName = st.Hardware.CpuName;
            snap.BootMeta.UserSafetyAddCo = st.UserSafetyAddCo;
            snap.BootMeta.LastVerifiedStableUtc = DateTime.UtcNow.AddMinutes(-24).ToString("O");
            snap.BootMeta.LastGuardStatus = "VERIFIED_STABLE";
            snap.TrayRunRegistered = true;
            snap.TaskManagerStartupApproved = true;
            snap.StartupAutoApplyEffective = true;

            snap.RunHistory = new List<RunHistoryEntry>
            {
                new RunHistoryEntry
                {
                    Id = "sample-1",
                    CompletedUtc = DateTime.UtcNow.AddHours(-2).ToString("O"),
                    ProfileName = "Standard",
                    UpgradedFromProfile = "Express",
                    CpuName = "AMD Ryzen 9 9950X3D 16-Core Processor",
                    PhysicalCores = 16,
                    AvgFinalCo = -27.1,
                    CoMap = "0:-27,1:-31,2:-29,3:-33,4:-28,5:-30,6:-32,7:-25,8:-23,9:-25,10:-27,11:-21,12:-24,13:-28,14:-26,15:-22",
                    SoakHours = 0.5,
                    SiliconTier = "Gold",
                    SiliconTopPercent = 12.0
                },
                new RunHistoryEntry
                {
                    Id = "sample-2",
                    CompletedUtc = DateTime.UtcNow.AddDays(-2).ToString("O"),
                    ProfileName = "Express",
                    CpuName = "AMD Ryzen 9 9950X3D 16-Core Processor",
                    PhysicalCores = 16,
                    AvgFinalCo = -28.0,
                    CoMap = "0:-28,1:-32,2:-30,3:-34,4:-29,5:-31,6:-33,7:-27,8:-24,9:-26,10:-28,11:-22,12:-25,13:-29,14:-27,15:-23",
                    SoakHours = 0.08,
                    SiliconTier = "Gold",
                    SiliconTopPercent = 14.0
                }
            };

            snap.RecentEvents = new List<LogEventEntry>
            {
                new LogEventEntry { TimestampUtc = DateTime.UtcNow.AddHours(-2).ToString("O"), Level = "SUCCESS", Phase = "Phase7", Message = "Final verification passed — 0 WHEA errors across 16 cores (CCD0 V-Cache & CCD1 Freq)." },
                new LogEventEntry { TimestampUtc = DateTime.UtcNow.AddHours(-2).AddMinutes(-15).ToString("O"), Level = "INFO", Phase = "Phase6", Message = "30m idle + thermal cycle soak completed cleanly (max die 86.4C < 90.0C cap)." },
                new LogEventEntry { TimestampUtc = DateTime.UtcNow.AddHours(-3).ToString("O"), Level = "INFO", Phase = "Phase4", Message = "Deepened from Express tune — skipped Phases 0-3 and preserved PBO High_200W." }
            };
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
            object val;
            if (!TryGetValueIgnoreCase(dict, key, out val) || val == null) return fallback;
            if (val is bool) return (bool)val;
            bool parsed;
            if (bool.TryParse(val.ToString(), out parsed)) return parsed;
            return fallback;
        }

        public static IDictionary<string, object> GetDict(IDictionary<string, object> dict, string key)
        {
            object val;
            if (!TryGetValueIgnoreCase(dict, key, out val)) return null;
            return val as IDictionary<string, object>;
        }
    }
}
