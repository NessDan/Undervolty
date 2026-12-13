using System;
using System.Diagnostics;
using System.Drawing;
using System.Drawing.Imaging;
using System.Globalization;
using System.IO;
using System.IO.Pipes;
using System.Text;
using System.Threading;
using System.Windows.Forms;

namespace Undervolty.App
{
    internal static class Program
    {
        private const string SingleInstanceMutexName = @"Local\UndervoltyTrayAppMutex";

        [STAThread]
        private static int Main(string[] args)
        {
            NativeMethods.EnablePerMonitorV2Dpi();
            Application.EnableVisualStyles();
            Application.SetCompatibleTextRenderingDefault(false);

            bool selfTest = false;
            bool startTray = false;
            string screenshotPath = null;
            string exportScreenshotsDir = null;
            string generateIcoPath = null;
            string stateDirOverride = null;
            int requestedTab = -1;

            for (int i = 0; i < args.Length; i++)
            {
                string a = args[i] ?? string.Empty;
                if (string.Equals(a, "--selftest", StringComparison.OrdinalIgnoreCase))
                {
                    selfTest = true;
                }
                else if (string.Equals(a, "--tray", StringComparison.OrdinalIgnoreCase))
                {
                    startTray = true;
                }
                else if (string.Equals(a, "--open", StringComparison.OrdinalIgnoreCase))
                {
                    startTray = false;
                }
                else if (string.Equals(a, "--screenshot", StringComparison.OrdinalIgnoreCase) && i + 1 < args.Length)
                {
                    screenshotPath = args[++i];
                }
                else if (string.Equals(a, "--export-screenshots", StringComparison.OrdinalIgnoreCase) && i + 1 < args.Length)
                {
                    exportScreenshotsDir = args[++i];
                }
                else if (string.Equals(a, "--tab", StringComparison.OrdinalIgnoreCase) && i + 1 < args.Length)
                {
                    int parsedTab;
                    if (int.TryParse(args[++i], NumberStyles.Integer, CultureInfo.InvariantCulture, out parsedTab))
                    {
                        requestedTab = Math.Max(0, Math.Min(3, parsedTab));
                    }
                }
                else if (string.Equals(a, "--state-dir", StringComparison.OrdinalIgnoreCase) && i + 1 < args.Length)
                {
                    stateDirOverride = args[++i];
                }
                else if (string.Equals(a, "--generate-ico", StringComparison.OrdinalIgnoreCase) && i + 1 < args.Length)
                {
                    generateIcoPath = args[++i];
                }
            }

            if (selfTest)
            {
                NativeMethods.AttachToParentConsoleIfInteractive();
                return SelfTestRunner.Run();
            }

            if (!string.IsNullOrEmpty(generateIcoPath))
            {
                DarkTheme.SaveMultiSizeIco(generateIcoPath, DarkTheme.AccentCyan);
                return 0;
            }

            string repoRoot = StateService.ResolveRepoRoot();

            if (!string.IsNullOrEmpty(exportScreenshotsDir))
            {
                NativeMethods.AttachToParentConsoleIfInteractive();
                return RunExportShowcaseScreenshots(repoRoot, exportScreenshotsDir);
            }

            if (!string.IsNullOrEmpty(screenshotPath))
            {
                NativeMethods.AttachToParentConsoleIfInteractive();
                return RunScreenshotMode(repoRoot, stateDirOverride, screenshotPath, requestedTab >= 0 ? requestedTab : 0);
            }

            string pipeName = string.Format(
                CultureInfo.InvariantCulture,
                "UndervoltyTrayPipe_{0}",
                Process.GetCurrentProcess().SessionId);

            bool createdNew;
            using (Mutex mutex = new Mutex(true, SingleInstanceMutexName, out createdNew))
            {
                if (!createdNew)
                {
                    if (!startTray)
                    {
                        SignalExistingInstance(pipeName, requestedTab);
                    }
                    return 0;
                }

                string exePath = StateService.ResolveExePath(repoRoot);
                if (string.IsNullOrEmpty(stateDirOverride))
                {
                    StateService.EnsureAppLocatorRegistry(repoRoot, exePath);
                }

                volatileStop = false;
                using (TrayManager tray = new TrayManager(repoRoot, stateDirOverride, startTray, true, requestedTab))
                {
                    Thread pipeThread = new Thread(delegate() { PipeServerLoop(pipeName, tray); });
                    pipeThread.IsBackground = true;
                    pipeThread.Name = "UndervoltyIpcPipe";
                    pipeThread.Start();

                    try
                    {
                        Application.Run(tray);
                    }
                    finally
                    {
                        volatileStop = true;
                        SignalExistingInstance(pipeName, -1); // Unblock WaitForConnection cleanly
                    }
                }

                GC.KeepAlive(mutex);
            }

            return 0;
        }

        private static volatile bool volatileStop;

        private static int RunExportShowcaseScreenshots(string repoRoot, string outputDir)
        {
            string tempEmptyDir = Path.Combine(Path.GetTempPath(), "undervolty_showcase_" + Guid.NewGuid().ToString("N"));
            try
            {
                string fullOutDir = Path.GetFullPath(outputDir);
                if (!Directory.Exists(fullOutDir))
                {
                    Directory.CreateDirectory(fullOutDir);
                }
                Directory.CreateDirectory(tempEmptyDir);

                string shot0Path = Path.Combine(fullOutDir, "native-tray-app.png");
                string shot2Path = Path.Combine(fullOutDir, "profile-vault-and-cloud.png");

                using (MainForm form = new MainForm(repoRoot, tempEmptyDir, true, true))
                {
                    form.SelectTab(0);
                    using (Bitmap bmp0 = form.RenderFullScreenshotBitmap())
                    {
                        bmp0.Save(shot0Path, ImageFormat.Png);
                    }

                    form.ApplyProfileVaultShowcaseForScreenshot();
                    using (Bitmap bmp2 = form.RenderFullScreenshotBitmap())
                    {
                        bmp2.Save(shot2Path, ImageFormat.Png);
                    }
                }

                Console.WriteLine(string.Format(CultureInfo.InvariantCulture, "Saved screenshot: {0}", shot0Path));
                Console.WriteLine(string.Format(CultureInfo.InvariantCulture, "Saved screenshot: {0}", shot2Path));
                return 0;
            }
            catch (Exception ex)
            {
                Console.Error.WriteLine("Showcase screenshot export failed: " + ex.Message);
                return 1;
            }
            finally
            {
                try
                {
                    if (Directory.Exists(tempEmptyDir))
                    {
                        Directory.Delete(tempEmptyDir, true);
                    }
                }
                catch
                {
                }
            }
        }

        private static int RunScreenshotMode(string repoRoot, string stateDirOverride, string pngPath, int tabIndex)
        {
            try
            {
                string dir = Path.GetDirectoryName(Path.GetFullPath(pngPath));
                if (!string.IsNullOrEmpty(dir) && !Directory.Exists(dir))
                {
                    Directory.CreateDirectory(dir);
                }

                using (MainForm form = new MainForm(repoRoot, stateDirOverride, true, true))
                {
                    form.SelectTab(tabIndex);
                    using (Bitmap bmp = form.RenderFullScreenshotBitmap())
                    {
                        bmp.Save(pngPath, ImageFormat.Png);
                    }
                }
                Console.WriteLine(string.Format(CultureInfo.InvariantCulture, "Saved screenshot: {0}", pngPath));
                return 0;
            }
            catch (Exception ex)
            {
                Console.Error.WriteLine("Screenshot failed: " + ex.Message);
                return 1;
            }
        }

        internal static string FormatIpcOpenCommand(int requestedTab)
        {
            if (requestedTab >= 0 && requestedTab <= 3)
            {
                return string.Format(CultureInfo.InvariantCulture, "OPEN:{0}", requestedTab);
            }
            return "OPEN";
        }

        internal static bool TryParseIpcOpenCommand(string command, out int tabIndex)
        {
            tabIndex = -1;
            string trimmed = (command ?? string.Empty).Trim();
            if (string.Equals(trimmed, "OPEN", StringComparison.OrdinalIgnoreCase))
            {
                return true;
            }
            if (trimmed.StartsWith("OPEN:", StringComparison.OrdinalIgnoreCase))
            {
                int parsed;
                if (int.TryParse(trimmed.Substring(5).Trim(), NumberStyles.Integer, CultureInfo.InvariantCulture, out parsed))
                {
                    tabIndex = Math.Max(0, Math.Min(3, parsed));
                    return true;
                }
            }
            return false;
        }

        internal static void SignalExistingInstance(string pipeName, int requestedTab)
        {
            try
            {
                using (NamedPipeClientStream client = new NamedPipeClientStream(".", pipeName, PipeDirection.Out))
                {
                    client.Connect(1500);
                    byte[] payload = Encoding.UTF8.GetBytes(FormatIpcOpenCommand(requestedTab) + "\n");
                    client.Write(payload, 0, payload.Length);
                    client.Flush();
                }
            }
            catch
            {
            }
        }

        private static void PipeServerLoop(string pipeName, TrayManager tray)
        {
            while (!volatileStop)
            {
                try
                {
                    using (NamedPipeServerStream server = new NamedPipeServerStream(pipeName, PipeDirection.In, 1))
                    {
                        server.WaitForConnection();
                        if (volatileStop)
                        {
                            return;
                        }
                        using (StreamReader sr = new StreamReader(server, Encoding.UTF8))
                        {
                            string cmd = (sr.ReadLine() ?? string.Empty).Trim();
                            int parsedTab;
                            if (TryParseIpcOpenCommand(cmd, out parsedTab))
                            {
                                tray.OpenMainWindowToTab(parsedTab);
                            }
                        }
                    }
                }
                catch
                {
                    if (volatileStop)
                    {
                        return;
                    }
                    Thread.Sleep(250);
                }
            }
        }
    }
}
