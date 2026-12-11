using System;
using System.IO;
using System.Reflection;
using System.Runtime.InteropServices;
using System.Windows.Forms;

namespace Undervolty.Setup
{
    internal static class SetupProgram
    {
        [DllImport("kernel32.dll")]
        private static extern bool AttachConsole(int dwProcessId);

        [DllImport("user32.dll")]
        private static extern bool SetProcessDpiAwarenessContext(IntPtr dpiContext);

        [DllImport("user32.dll")]
        private static extern bool SetProcessDPIAware();

        private static void EnableDpiAwareness()
        {
            try
            {
                if (SetProcessDpiAwarenessContext(new IntPtr(-4))) return;
            }
            catch
            {
            }
            try { SetProcessDPIAware(); } catch { }
        }

        [STAThread]
        private static int Main(string[] args)
        {
            EnableDpiAwareness();
            Application.EnableVisualStyles();
            Application.SetCompatibleTextRenderingDefault(false);

            SetupOptions opts = new SetupOptions();
            string selfName = Path.GetFileName(Assembly.GetExecutingAssembly().Location ?? string.Empty) ?? string.Empty;
            if (selfName.IndexOf("Uninstall", StringComparison.OrdinalIgnoreCase) >= 0)
            {
                opts.Uninstall = true;
            }

            bool customInstallDir = false;
            bool customDataDir = false;

            for (int i = 0; i < args.Length; i++)
            {
                string a = args[i] ?? string.Empty;
                if (string.Equals(a, "--selftest", StringComparison.OrdinalIgnoreCase))
                {
                    opts.SelfTest = true;
                }
                else if (string.Equals(a, "--silent", StringComparison.OrdinalIgnoreCase) || string.Equals(a, "/S", StringComparison.OrdinalIgnoreCase))
                {
                    opts.Silent = true;
                }
                else if (string.Equals(a, "--uninstall", StringComparison.OrdinalIgnoreCase))
                {
                    opts.Uninstall = true;
                }
                else if (string.Equals(a, "--wipe-data", StringComparison.OrdinalIgnoreCase))
                {
                    opts.WipeDataOnUninstall = true;
                }
                else if (string.Equals(a, "--no-launch", StringComparison.OrdinalIgnoreCase))
                {
                    opts.LaunchAfterInstall = false;
                }
                else if (string.Equals(a, "--no-desktop-shortcut", StringComparison.OrdinalIgnoreCase))
                {
                    opts.CreateDesktopShortcut = false;
                }
                else if (string.Equals(a, "--no-start-menu", StringComparison.OrdinalIgnoreCase))
                {
                    opts.CreateStartMenu = false;
                }
                else if (string.Equals(a, "--no-registry", StringComparison.OrdinalIgnoreCase))
                {
                    opts.NoRegistry = true;
                }
                else if (string.Equals(a, "--install-dir", StringComparison.OrdinalIgnoreCase) && i + 1 < args.Length)
                {
                    opts.InstallDir = args[++i];
                    customInstallDir = true;
                }
                else if (string.Equals(a, "--data-dir", StringComparison.OrdinalIgnoreCase) && i + 1 < args.Length)
                {
                    opts.DataDir = args[++i];
                    customDataDir = true;
                }
                else if (string.Equals(a, "--payload-zip", StringComparison.OrdinalIgnoreCase) && i + 1 < args.Length)
                {
                    opts.PayloadZipOverride = args[++i];
                }
            }

            if (opts.SelfTest)
            {
                try { AttachConsole(-1); } catch { }
                return SetupEngine.RunSelfTest(opts.PayloadZipOverride);
            }

            if (!customInstallDir && !customDataDir && !opts.NoRegistry)
            {
                SetupEngine.LoadExistingPathsFromRegistry(opts);
            }
            if (opts.Uninstall && !customInstallDir)
            {
                string selfDir = Path.GetDirectoryName(Assembly.GetExecutingAssembly().Location ?? string.Empty);
                if (!string.IsNullOrEmpty(selfDir) && File.Exists(Path.Combine(selfDir, "install_manifest.json")))
                {
                    opts.InstallDir = selfDir;
                    opts.DataDir = SetupEngine.ReadInstalledDataDir(selfDir, opts.DataDir);
                }
            }

            if (opts.Silent)
            {
                try { AttachConsole(-1); } catch { }
                try
                {
                    if (opts.Uninstall)
                    {
                        SetupEngine.RunUninstall(opts, null);
                    }
                    else
                    {
                        SetupEngine.RunInstall(opts, null);
                    }
                    return 0;
                }
                catch (Exception ex)
                {
                    Console.Error.WriteLine("Undervolty Setup failed: " + ex.Message);
                    return 1;
                }
            }

            using (SetupForm form = new SetupForm(opts))
            {
                Application.Run(form);
            }
            return 0;
        }
    }
}
