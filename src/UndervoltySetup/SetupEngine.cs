using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.IO.Compression;
using System.Management;
using System.Reflection;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;
using System.Web.Script.Serialization;
using Microsoft.Win32;

namespace Undervolty.Setup
{
    public sealed class SetupOptions
    {
        public string InstallDir { get; set; }
        public string DataDir { get; set; }
        public string PayloadZipOverride { get; set; }
        public bool CreateStartMenu { get; set; }
        public bool CreateDesktopShortcut { get; set; }
        public bool LaunchAfterInstall { get; set; }
        public bool Silent { get; set; }
        public bool Uninstall { get; set; }
        public bool WipeDataOnUninstall { get; set; }
        public bool NoRegistry { get; set; }
        public bool SelfTest { get; set; }

        public SetupOptions()
        {
            string localApp = Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData);
            if (string.IsNullOrEmpty(localApp))
            {
                localApp = Path.GetTempPath();
            }
            InstallDir = Path.Combine(Path.Combine(localApp, "Programs"), "Undervolty");
            DataDir = Path.Combine(localApp, "Undervolty");
            PayloadZipOverride = string.Empty;
            CreateStartMenu = true;
            CreateDesktopShortcut = true;
            LaunchAfterInstall = true;
        }
    }

    public static class SetupEngine
    {
        public const string AppVersion = "2.4.0";
        public const string PayloadResourceName = "Undervolty.Setup.payload.zip";
        private const string UninstallRegPath = @"Software\Microsoft\Windows\CurrentVersion\Uninstall\Undervolty";
        private const string AppLocatorRegPath = @"Software\Undervolty";
        private const string RunRegPath = @"Software\Microsoft\Windows\CurrentVersion\Run";
        private const string RunValueName = "Undervolty";

        public static JavaScriptSerializer CreateSerializer()
        {
            JavaScriptSerializer ser = new JavaScriptSerializer();
            ser.MaxJsonLength = 16 * 1024 * 1024;
            return ser;
        }

        public static string DetectLiveCpuName()
        {
            try
            {
                using (ManagementObjectSearcher searcher = new ManagementObjectSearcher("SELECT Name FROM Win32_Processor"))
                using (ManagementObjectCollection results = searcher.Get())
                {
                    foreach (ManagementBaseObject obj in results)
                    {
                        object val = obj["Name"];
                        if (val != null)
                        {
                            string s = val.ToString().Trim();
                            if (!string.IsNullOrEmpty(s))
                            {
                                return s;
                            }
                        }
                    }
                }
            }
            catch
            {
            }
            return "AMD Ryzen AM5 Processor";
        }

        public static bool HasEmbeddedPayload()
        {
            using (Stream s = Assembly.GetExecutingAssembly().GetManifestResourceStream(PayloadResourceName))
            {
                return s != null && s.Length > 100;
            }
        }

        public static bool IsAlreadyInstalledAt(string appDir)
        {
            if (string.IsNullOrEmpty(appDir)) return false;
            return File.Exists(Path.Combine(appDir, "install_manifest.json"));
        }

        public static string ReadInstalledDataDir(string appDir, string fallbackDataDir)
        {
            try
            {
                string manifestPath = Path.Combine(appDir, "install_manifest.json");
                if (File.Exists(manifestPath))
                {
                    string raw = File.ReadAllText(manifestPath, Encoding.UTF8);
                    IDictionary<string, object> dict = CreateSerializer().DeserializeObject(raw) as IDictionary<string, object>;
                    if (dict != null && dict.ContainsKey("dataDir") && dict["dataDir"] != null)
                    {
                        string val = dict["dataDir"].ToString().Trim();
                        if (!string.IsNullOrEmpty(val))
                        {
                            return val.TrimEnd('\\', '/');
                        }
                    }
                }
            }
            catch
            {
            }
            return fallbackDataDir;
        }

        public static void LoadExistingPathsFromRegistry(SetupOptions opts)
        {
            if (opts == null || opts.NoRegistry) return;
            try
            {
                using (RegistryKey uKey = Registry.CurrentUser.OpenSubKey(UninstallRegPath, false))
                {
                    if (uKey != null)
                    {
                        string loc = uKey.GetValue("InstallLocation") as string;
                        if (!string.IsNullOrEmpty(loc))
                        {
                            opts.InstallDir = loc.Trim().TrimEnd('\\', '/');
                        }
                    }
                }
            }
            catch
            {
            }

            try
            {
                using (RegistryKey aKey = Registry.CurrentUser.OpenSubKey(AppLocatorRegPath, false))
                {
                    if (aKey != null)
                    {
                        string data = aKey.GetValue("DataRoot") as string;
                        if (!string.IsNullOrEmpty(data))
                        {
                            opts.DataDir = data.Trim().TrimEnd('\\', '/');
                        }
                    }
                }
            }
            catch
            {
            }

            opts.DataDir = ReadInstalledDataDir(opts.InstallDir, opts.DataDir);
        }

        public static void RunInstall(SetupOptions opts, Action<int, string> reportProgress)
        {
            if (opts == null) throw new ArgumentNullException("opts");
            if (string.IsNullOrWhiteSpace(opts.InstallDir)) throw new InvalidOperationException("Install directory cannot be empty.");
            if (string.IsNullOrWhiteSpace(opts.DataDir)) throw new InvalidOperationException("Data directory cannot be empty.");

            string appDir = Path.GetFullPath(opts.InstallDir.Trim()).TrimEnd('\\', '/');
            string dataDir = Path.GetFullPath(opts.DataDir.Trim()).TrimEnd('\\', '/');

            Report(reportProgress, 5, "Checking running Undervolty instances...");
            StopRunningUndervoltyInDir(appDir);

            Report(reportProgress, 15, "Preparing install and persistent profile folders...");
            Directory.CreateDirectory(appDir);
            Directory.CreateDirectory(dataDir);
            Directory.CreateDirectory(Path.Combine(dataDir, "state"));
            Directory.CreateDirectory(Path.Combine(dataDir, "reports"));
            Directory.CreateDirectory(Path.Combine(dataDir, "logs"));
            Directory.CreateDirectory(Path.Combine(dataDir, "work"));
            Directory.CreateDirectory(Path.Combine(dataDir, "vendor"));

            Report(reportProgress, 25, "Extracting Undervolty app, scripts, and SmuCtl...");
            long extractedBytes = ExtractPayloadToDirectory(opts.PayloadZipOverride, appDir, reportProgress);

            Report(reportProgress, 72, "Preserving any existing saved CO profiles...");
            if (!opts.NoRegistry)
            {
                TryMigratePriorPortableState(appDir, dataDir);
            }

            Report(reportProgress, 80, "Writing persistent data manifest...");
            Dictionary<string, object> manifest = new Dictionary<string, object>();
            manifest["installMode"] = "installed";
            manifest["version"] = AppVersion;
            manifest["appDir"] = appDir;
            manifest["dataDir"] = dataDir;
            manifest["installedUtc"] = DateTime.UtcNow.ToString("O", CultureInfo.InvariantCulture);
            WriteUtf8NoBom(Path.Combine(appDir, "install_manifest.json"), CreateSerializer().Serialize(manifest));

            Report(reportProgress, 86, "Installing Windows uninstaller...");
            string selfExe = Assembly.GetExecutingAssembly().Location;
            string uninstallExe = Path.Combine(appDir, "Undervolty-Uninstall.exe");
            if (!string.IsNullOrEmpty(selfExe) && File.Exists(selfExe) &&
                !string.Equals(Path.GetFullPath(selfExe), Path.GetFullPath(uninstallExe), StringComparison.OrdinalIgnoreCase))
            {
                File.Copy(selfExe, uninstallExe, true);
            }

            string mainExe = Path.Combine(Path.Combine(appDir, "bin"), Path.Combine("Undervolty", "Undervolty.exe"));
            string mainIco = Path.Combine(Path.Combine(appDir, "bin"), Path.Combine("Undervolty", "Undervolty.ico"));

            if (!opts.NoRegistry)
            {
                Report(reportProgress, 92, "Registering Start Menu, Installed Apps & shortcuts...");
                RegisterInstallMetadata(appDir, dataDir, mainExe, mainIco, uninstallExe, extractedBytes);
                if (opts.CreateStartMenu)
                {
                    string appData = Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData);
                    if (!string.IsNullOrEmpty(appData))
                    {
                        string startDir = Path.Combine(appData, "Microsoft", "Windows", "Start Menu", "Programs");
                        Directory.CreateDirectory(startDir);
                        CreateShortcut(Path.Combine(startDir, "Undervolty.lnk"), mainExe, appDir, mainIco, "Undervolty AMD AM5 Curve Optimizer Control Center");
                    }
                }
                if (opts.CreateDesktopShortcut)
                {
                    string desktop = Environment.GetFolderPath(Environment.SpecialFolder.DesktopDirectory);
                    if (!string.IsNullOrEmpty(desktop) && Directory.Exists(desktop))
                    {
                        CreateShortcut(Path.Combine(desktop, "Undervolty.lnk"), mainExe, appDir, mainIco, "Undervolty AMD AM5 Curve Optimizer Control Center");
                    }
                }
            }

            Report(reportProgress, 100, "Undervolty v" + AppVersion + " installed successfully!");

            if (opts.LaunchAfterInstall && File.Exists(mainExe))
            {
                try
                {
                    ProcessStartInfo psi = new ProcessStartInfo();
                    psi.FileName = mainExe;
                    psi.Arguments = "--open";
                    psi.WorkingDirectory = appDir;
                    psi.UseShellExecute = true;
                    Process.Start(psi);
                }
                catch
                {
                }
            }
        }

        public static void RunUninstall(SetupOptions opts, Action<int, string> reportProgress)
        {
            if (opts == null) throw new ArgumentNullException("opts");
            string appDir = Path.GetFullPath(opts.InstallDir.Trim()).TrimEnd('\\', '/');
            string dataDir = ReadInstalledDataDir(appDir, opts.DataDir);
            if (!string.IsNullOrEmpty(dataDir))
            {
                dataDir = Path.GetFullPath(dataDir.Trim()).TrimEnd('\\', '/');
            }

            Report(reportProgress, 15, "Stopping Undervolty tray app...");
            StopRunningUndervoltyInDir(appDir);

            if (!opts.NoRegistry)
            {
                Report(reportProgress, 35, "Removing startup & Installed Apps entries...");
                try
                {
                    using (RegistryKey runKey = Registry.CurrentUser.OpenSubKey(RunRegPath, true))
                    {
                        if (runKey != null && runKey.GetValue(RunValueName) != null)
                        {
                            runKey.DeleteValue(RunValueName, false);
                        }
                    }
                }
                catch { }

                try { Registry.CurrentUser.DeleteSubKeyTree(UninstallRegPath, false); } catch { }
                try { Registry.CurrentUser.DeleteSubKeyTree(AppLocatorRegPath, false); } catch { }

                Report(reportProgress, 55, "Removing Start Menu & Desktop shortcuts...");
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
            }

            if (opts.WipeDataOnUninstall && !string.IsNullOrEmpty(dataDir) &&
                !string.Equals(dataDir, appDir, StringComparison.OrdinalIgnoreCase) &&
                Directory.Exists(dataDir))
            {
                Report(reportProgress, 72, "Removing saved Curve Optimizer profiles...");
                try { Directory.Delete(dataDir, true); } catch { }
            }

            Report(reportProgress, 85, "Removing Undervolty application files...");
            string selfExe = Assembly.GetExecutingAssembly().Location ?? string.Empty;
            bool runningInsideAppDir = !string.IsNullOrEmpty(selfExe) &&
                Path.GetFullPath(selfExe).StartsWith(appDir + "\\", StringComparison.OrdinalIgnoreCase);

            if (Directory.Exists(appDir))
            {
                if (runningInsideAppDir)
                {
                    // Remove everything we can right now, then schedule final folder removal after exit
                    DeleteDirectoryBestEffort(appDir, Path.GetFullPath(selfExe));
                    SchedulePostExitDelete(appDir);
                }
                else
                {
                    Directory.Delete(appDir, true);
                }
            }

            Report(reportProgress, 100, "Undervolty has been uninstalled.");
        }

        private static long ExtractPayloadToDirectory(string payloadOverridePath, string destDir, Action<int, string> reportProgress)
        {
            Stream rawStream = null;
            bool ownsStream = true;
            try
            {
                if (!string.IsNullOrEmpty(payloadOverridePath) && File.Exists(payloadOverridePath))
                {
                    rawStream = File.OpenRead(payloadOverridePath);
                }
                else
                {
                    rawStream = Assembly.GetExecutingAssembly().GetManifestResourceStream(PayloadResourceName);
                }

                if (rawStream == null)
                {
                    throw new InvalidOperationException("Embedded payload archive '" + PayloadResourceName + "' was not found in this installer.");
                }

                long totalBytes = 0;
                string fullDestPrefix = Path.GetFullPath(destDir).TrimEnd('\\', '/') + Path.DirectorySeparatorChar;
                using (ZipArchive archive = new ZipArchive(rawStream, ZipArchiveMode.Read, false))
                {
                    ownsStream = false;
                    int total = Math.Max(1, archive.Entries.Count);
                    int idx = 0;
                    foreach (ZipArchiveEntry entry in archive.Entries)
                    {
                        idx++;
                        string rel = entry.FullName.Replace('/', Path.DirectorySeparatorChar).TrimStart(Path.DirectorySeparatorChar);
                        if (string.IsNullOrEmpty(rel)) continue;

                        string targetPath = Path.GetFullPath(Path.Combine(destDir, rel));
                        if (!targetPath.StartsWith(fullDestPrefix, StringComparison.OrdinalIgnoreCase))
                        {
                            throw new InvalidOperationException("Blocked unsafe archive entry path: " + entry.FullName);
                        }

                        if (entry.FullName.EndsWith("/", StringComparison.Ordinal) || entry.FullName.EndsWith("\\", StringComparison.Ordinal))
                        {
                            Directory.CreateDirectory(targetPath);
                            continue;
                        }

                        string parent = Path.GetDirectoryName(targetPath);
                        if (!string.IsNullOrEmpty(parent) && !Directory.Exists(parent))
                        {
                            Directory.CreateDirectory(parent);
                        }

                        using (Stream inStream = entry.Open())
                        using (FileStream outStream = new FileStream(targetPath, FileMode.Create, FileAccess.Write, FileShare.None))
                        {
                            inStream.CopyTo(outStream);
                            totalBytes += entry.Length;
                        }

                        if (idx % 6 == 0 || idx == total)
                        {
                            int pct = 25 + (int)((idx * 45.0) / total);
                            Report(reportProgress, pct, "Installing files (" + idx.ToString(CultureInfo.InvariantCulture) + "/" + total.ToString(CultureInfo.InvariantCulture) + ")...");
                        }
                    }
                }
                return totalBytes;
            }
            finally
            {
                if (ownsStream && rawStream != null)
                {
                    rawStream.Dispose();
                }
            }
        }

        private static void TryMigratePriorPortableState(string newAppDir, string newDataDir)
        {
            try
            {
                string destStateFile = Path.Combine(Path.Combine(newDataDir, "state"), "state.json");
                if (File.Exists(destStateFile)) return;

                string prevRepo = string.Empty;
                using (RegistryKey key = Registry.CurrentUser.OpenSubKey(AppLocatorRegPath, false))
                {
                    if (key != null)
                    {
                        prevRepo = (key.GetValue("RepoRoot") as string) ?? string.Empty;
                    }
                }
                if (string.IsNullOrEmpty(prevRepo) || !Directory.Exists(prevRepo)) return;
                if (string.Equals(Path.GetFullPath(prevRepo).TrimEnd('\\'), newAppDir, StringComparison.OrdinalIgnoreCase)) return;

                // Do not auto-migrate from a git development checkout unless it lacks .git
                if (Directory.Exists(Path.Combine(prevRepo, ".git"))) return;

                string[] subDirs = new string[] { "state", "reports", "vendor" };
                for (int i = 0; i < subDirs.Length; i++)
                {
                    string src = Path.Combine(prevRepo, subDirs[i]);
                    if (Directory.Exists(src))
                    {
                        CopyDirNonDestructive(src, Path.Combine(newDataDir, subDirs[i]));
                    }
                }
            }
            catch
            {
            }
        }

        private static void CopyDirNonDestructive(string srcDir, string dstDir)
        {
            Directory.CreateDirectory(dstDir);
            string[] files = Directory.GetFiles(srcDir);
            for (int i = 0; i < files.Length; i++)
            {
                string name = Path.GetFileName(files[i]);
                if (string.IsNullOrEmpty(name)) continue;
                string dst = Path.Combine(dstDir, name);
                if (!File.Exists(dst))
                {
                    File.Copy(files[i], dst, false);
                }
            }
            string[] dirs = Directory.GetDirectories(srcDir);
            for (int i = 0; i < dirs.Length; i++)
            {
                string name = Path.GetFileName(dirs[i]);
                if (string.IsNullOrEmpty(name)) continue;
                CopyDirNonDestructive(dirs[i], Path.Combine(dstDir, name));
            }
        }

        private static void RegisterInstallMetadata(string appDir, string dataDir, string mainExe, string mainIco, string uninstallExe, long extractedBytes)
        {
            using (RegistryKey key = Registry.CurrentUser.CreateSubKey(AppLocatorRegPath))
            {
                if (key != null)
                {
                    key.SetValue("RepoRoot", appDir, RegistryValueKind.String);
                    key.SetValue("DataRoot", dataDir, RegistryValueKind.String);
                    key.SetValue("ExePath", mainExe, RegistryValueKind.String);
                    key.SetValue("Version", AppVersion, RegistryValueKind.String);
                }
            }

            using (RegistryKey uKey = Registry.CurrentUser.CreateSubKey(UninstallRegPath))
            {
                if (uKey != null)
                {
                    string uninstTarget = File.Exists(uninstallExe) ? uninstallExe : mainExe;
                    int estKb = (int)Math.Max(512, extractedBytes / 1024);
                    uKey.SetValue("DisplayName", "Undervolty - AMD Ryzen AM5 Curve Optimizer", RegistryValueKind.String);
                    uKey.SetValue("DisplayVersion", AppVersion, RegistryValueKind.String);
                    uKey.SetValue("Publisher", "Undervolty Open Source", RegistryValueKind.String);
                    uKey.SetValue("URLInfoAbout", "https://github.com/NessDan/Undervolty", RegistryValueKind.String);
                    uKey.SetValue("DisplayIcon", File.Exists(mainIco) ? mainIco : (mainExe + ",0"), RegistryValueKind.String);
                    uKey.SetValue("InstallLocation", appDir, RegistryValueKind.String);
                    uKey.SetValue("UninstallString", string.Format("\"{0}\" --uninstall", uninstTarget), RegistryValueKind.String);
                    uKey.SetValue("QuietUninstallString", string.Format("\"{0}\" --uninstall --silent", uninstTarget), RegistryValueKind.String);
                    uKey.SetValue("EstimatedSize", estKb, RegistryValueKind.DWord);
                    uKey.SetValue("NoModify", 1, RegistryValueKind.DWord);
                    uKey.SetValue("NoRepair", 1, RegistryValueKind.DWord);
                }
            }

            // If user already had Undervolty in HKCU Run, update it to the installed path cleanly
            try
            {
                using (RegistryKey runKey = Registry.CurrentUser.OpenSubKey(RunRegPath, true))
                {
                    if (runKey != null)
                    {
                        string existing = runKey.GetValue(RunValueName) as string;
                        if (!string.IsNullOrEmpty(existing))
                        {
                            runKey.SetValue(RunValueName, string.Format("\"{0}\" --tray", mainExe), RegistryValueKind.String);
                        }
                    }
                }
            }
            catch
            {
            }
        }

        private static void StopRunningUndervoltyInDir(string appDir)
        {
            try
            {
                string normPrefix = Path.GetFullPath(appDir).TrimEnd('\\', '/') + "\\";
                Process[] procs = Process.GetProcessesByName("Undervolty");
                bool stoppedAny = false;
                for (int i = 0; i < procs.Length; i++)
                {
                    try
                    {
                        string pPath = procs[i].MainModule != null ? procs[i].MainModule.FileName : string.Empty;
                        if (!string.IsNullOrEmpty(pPath) && Path.GetFullPath(pPath).StartsWith(normPrefix, StringComparison.OrdinalIgnoreCase))
                        {
                            procs[i].Kill();
                            procs[i].WaitForExit(3000);
                            stoppedAny = true;
                        }
                    }
                    catch
                    {
                    }
                    finally
                    {
                        procs[i].Dispose();
                    }
                }
                if (stoppedAny)
                {
                    Thread.Sleep(300);
                }
            }
            catch
            {
            }
        }

        private static void DeleteDirectoryBestEffort(string dir, string skipFileFullPath)
        {
            try
            {
                string[] files = Directory.GetFiles(dir);
                for (int i = 0; i < files.Length; i++)
                {
                    if (string.Equals(Path.GetFullPath(files[i]), skipFileFullPath, StringComparison.OrdinalIgnoreCase)) continue;
                    try { File.Delete(files[i]); } catch { }
                }
                string[] subs = Directory.GetDirectories(dir);
                for (int i = 0; i < subs.Length; i++)
                {
                    DeleteDirectoryBestEffort(subs[i], skipFileFullPath);
                    try { Directory.Delete(subs[i], false); } catch { }
                }
            }
            catch
            {
            }
        }

        private static void SchedulePostExitDelete(string appDir)
        {
            try
            {
                ProcessStartInfo psi = new ProcessStartInfo();
                psi.FileName = "cmd.exe";
                psi.Arguments = string.Format("/c ping -n 2 127.0.0.1 >nul & rmdir /s /q \"{0}\"", appDir.TrimEnd('\\'));
                psi.CreateNoWindow = true;
                psi.UseShellExecute = false;
                psi.WindowStyle = ProcessWindowStyle.Hidden;
                Process.Start(psi);
            }
            catch
            {
            }
        }

        private static void CreateShortcut(string lnkPath, string targetPath, string workingDir, string iconPath, string description)
        {
            object shell = null;
            object sc = null;
            try
            {
                Type shellType = Type.GetTypeFromProgID("WScript.Shell");
                if (shellType == null) return;
                shell = Activator.CreateInstance(shellType);
                sc = shellType.InvokeMember("CreateShortcut", BindingFlags.InvokeMethod, null, shell, new object[] { lnkPath });
                Type scType = sc.GetType();
                scType.InvokeMember("TargetPath", BindingFlags.SetProperty, null, sc, new object[] { targetPath });
                scType.InvokeMember("WorkingDirectory", BindingFlags.SetProperty, null, sc, new object[] { workingDir });
                scType.InvokeMember("Description", BindingFlags.SetProperty, null, sc, new object[] { description });
                string iconLoc = (!string.IsNullOrEmpty(iconPath) && File.Exists(iconPath)) ? iconPath : (targetPath + ",0");
                scType.InvokeMember("IconLocation", BindingFlags.SetProperty, null, sc, new object[] { iconLoc });
                scType.InvokeMember("Save", BindingFlags.InvokeMethod, null, sc, null);
            }
            catch
            {
            }
            finally
            {
                if (sc != null && Marshal.IsComObject(sc)) Marshal.ReleaseComObject(sc);
                if (shell != null && Marshal.IsComObject(shell)) Marshal.ReleaseComObject(shell);
            }
        }

        private static void WriteUtf8NoBom(string path, string content)
        {
            byte[] bytes = new UTF8Encoding(false).GetBytes(content);
            File.WriteAllBytes(path, bytes);
        }

        private static void Report(Action<int, string> cb, int pct, string msg)
        {
            if (cb != null)
            {
                cb(pct, msg);
            }
        }

        public static int RunSelfTest(string payloadOverride)
        {
            List<string> passed = new List<string>();
            List<string> failed = new List<string>();
            Action<bool, string> check = delegate(bool cond, string name)
            {
                if (cond) passed.Add(name);
                else failed.Add(name);
            };

            string tempRoot = Path.Combine(Path.GetTempPath(), "undervolty-setup-selftest-" + Guid.NewGuid().ToString("N").Substring(0, 8));
            string appDir = Path.Combine(tempRoot, "App");
            string dataDir = Path.Combine(tempRoot, "Data");

            try
            {
                bool hasPayload = HasEmbeddedPayload() || (!string.IsNullOrEmpty(payloadOverride) && File.Exists(payloadOverride));
                check(hasPayload, "payload_archive_present");

                SetupOptions instOpts = new SetupOptions();
                instOpts.InstallDir = appDir;
                instOpts.DataDir = dataDir;
                instOpts.PayloadZipOverride = payloadOverride ?? string.Empty;
                instOpts.Silent = true;
                instOpts.LaunchAfterInstall = false;
                instOpts.CreateStartMenu = false;
                instOpts.CreateDesktopShortcut = false;
                instOpts.NoRegistry = true;

                RunInstall(instOpts, null);

                string instExe = Path.Combine(appDir, "bin", "Undervolty", "Undervolty.exe");
                string instSmu = Path.Combine(appDir, "bin", "SmuCtl", "SmuCtl.exe");
                string instScript = Path.Combine(appDir, "scripts", "Start-OverclockFinder.ps1");
                string instCfg = Path.Combine(appDir, "config", "config.json");
                string manifestPath = Path.Combine(appDir, "install_manifest.json");
                string uninstExe = Path.Combine(appDir, "Undervolty-Uninstall.exe");

                check(File.Exists(instExe), "installed_undervolty_exe");
                check(File.Exists(instSmu), "installed_smuctl_exe");
                check(File.Exists(instScript), "installed_orchestrator_script");
                check(File.Exists(instCfg), "installed_config_json");
                check(File.Exists(manifestPath), "installed_manifest_json");
                check(File.Exists(uninstExe), "installed_uninstaller_exe");
                check(string.Equals(ReadInstalledDataDir(appDir, ""), dataDir, StringComparison.OrdinalIgnoreCase), "manifest_data_dir_matches");

                // Write a persistent user tune into DataDir, then run an upgrade install and verify tune survives untouched
                string sentinelState = Path.Combine(dataDir, "state", "state.json");
                string sentinelPayload = "{\"status\":\"COMPLETED\",\"profileName\":\"Overnight\",\"sentinel\":true}";
                WriteUtf8NoBom(sentinelState, sentinelPayload);
                RunInstall(instOpts, null);
                check(File.Exists(sentinelState) && File.ReadAllText(sentinelState, Encoding.UTF8).IndexOf("\"sentinel\":true", StringComparison.Ordinal) >= 0, "upgrade_preserves_user_state");

                // Execute installed Undervolty.exe --selftest
                ProcessStartInfo psi = new ProcessStartInfo();
                psi.FileName = instExe;
                psi.Arguments = "--selftest";
                psi.WorkingDirectory = appDir;
                psi.UseShellExecute = false;
                psi.RedirectStandardOutput = true;
                psi.CreateNoWindow = true;
                using (Process p = Process.Start(psi))
                {
                    string output = p.StandardOutput.ReadToEnd();
                    p.WaitForExit(20000);
                    check(p.ExitCode == 0 && output.IndexOf("\"ok\":true", StringComparison.OrdinalIgnoreCase) >= 0, "installed_app_selftest_ok");
                }

                // Silent uninstall WITHOUT wipe-data must remove appDir while keeping DataDir\state\state.json intact!
                SetupOptions uninstOpts = new SetupOptions();
                uninstOpts.InstallDir = appDir;
                uninstOpts.DataDir = dataDir;
                uninstOpts.Uninstall = true;
                uninstOpts.Silent = true;
                uninstOpts.WipeDataOnUninstall = false;
                uninstOpts.NoRegistry = true;
                RunUninstall(uninstOpts, null);

                check(!Directory.Exists(appDir), "uninstall_removes_app_dir");
                check(File.Exists(sentinelState), "uninstall_preserves_saved_profiles_by_default");
            }
            catch (Exception ex)
            {
                failed.Add("exception:" + ex.GetType().Name + ":" + ex.Message);
            }
            finally
            {
                try
                {
                    if (Directory.Exists(tempRoot))
                    {
                        Directory.Delete(tempRoot, true);
                    }
                }
                catch
                {
                }
            }

            bool ok = (failed.Count == 0 && passed.Count > 0);
            Dictionary<string, object> res = new Dictionary<string, object>();
            res["ok"] = ok;
            res["version"] = AppVersion;
            res["testsPassed"] = passed.Count;
            res["testsFailed"] = failed.Count;
            res["checks"] = passed.ToArray();
            if (failed.Count > 0) res["failures"] = failed.ToArray();
            Console.WriteLine(CreateSerializer().Serialize(res));
            return ok ? 0 : 1;
        }
    }
}
