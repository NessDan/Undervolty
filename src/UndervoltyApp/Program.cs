using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Drawing;
using System.Drawing.Drawing2D;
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
            if (args != null)
            {
                for (int i = 0; i < args.Length; i++)
                {
                    if (string.Equals(args[i], "--logon-check", StringComparison.OrdinalIgnoreCase))
                    {
                        return StateService.RunSilentLogonCheck(StateService.ResolveRepoRoot());
                    }
                }

                int gpuCliExit;
                if (GpuCliRunner.TryHandleCli(args, out gpuCliExit))
                {
                    return gpuCliExit;
                }
            }

            NativeMethods.EnablePerMonitorV2Dpi();
            Application.EnableVisualStyles();
            Application.SetCompatibleTextRenderingDefault(false);

            bool selfTest = false;
            bool startTray = false;
            string screenshotPath = null;
            string exportScreenshotsDir = null;
            string exportPreviewsDir = null;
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
                else if (string.Equals(a, "--export-previews", StringComparison.OrdinalIgnoreCase) && i + 1 < args.Length)
                {
                    exportPreviewsDir = args[++i];
                }
                else if (string.Equals(a, "--tab", StringComparison.OrdinalIgnoreCase) && i + 1 < args.Length)
                {
                    string tabArg = args[++i] ?? string.Empty;
                    int parsedTab;
                    if (string.Equals(tabArg, "gpu", StringComparison.OrdinalIgnoreCase))
                    {
                        requestedTab = 4;
                    }
                    else if (int.TryParse(tabArg, NumberStyles.Integer, CultureInfo.InvariantCulture, out parsedTab))
                    {
                        requestedTab = Math.Max(0, Math.Min(4, parsedTab));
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

            if (!string.IsNullOrEmpty(exportPreviewsDir))
            {
                NativeMethods.AttachToParentConsoleIfInteractive();
                return RunExportPreviews(repoRoot, exportPreviewsDir);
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

        private static int RunExportPreviews(string repoRoot, string outputDir)
        {
            string tempRoot = Path.Combine(Path.GetTempPath(), "undervolty_previews_" + Guid.NewGuid().ToString("N"));
            try
            {
                string fullOutDir = Path.GetFullPath(outputDir);
                if (!Directory.Exists(fullOutDir))
                {
                    Directory.CreateDirectory(fullOutDir);
                }

                string tempStateDir = Path.Combine(tempRoot, "state");
                string tempProfilesDir = Path.Combine(tempRoot, "profiles");
                string tempReportsDir = Path.Combine(tempRoot, "reports");
                string tempLogsDir = Path.Combine(tempRoot, "logs");
                Directory.CreateDirectory(tempStateDir);
                Directory.CreateDirectory(tempProfilesDir);
                Directory.CreateDirectory(tempReportsDir);
                Directory.CreateDirectory(tempLogsDir);

                UiPreferences simplePrefs = new UiPreferences();
                simplePrefs.ExperienceMode = UiPreferences.ExperienceModeSimple;
                simplePrefs.IgnoreThermalPptCapOnApply = false;
                simplePrefs.OnboardingDismissed = false;

                UiPreferences postSkipSimplePrefs = new UiPreferences();
                postSkipSimplePrefs.ExperienceMode = UiPreferences.ExperienceModeSimple;
                postSkipSimplePrefs.IgnoreThermalPptCapOnApply = false;
                postSkipSimplePrefs.OnboardingDismissed = true;

                UiPreferences expertPrefs = new UiPreferences();
                expertPrefs.ExperienceMode = UiPreferences.ExperienceModeExpert;
                expertPrefs.IgnoreThermalPptCapOnApply = false;
                expertPrefs.OnboardingDismissed = true;

                AppSnapshot snap9950FirstRun = BuildPreview9950X3dSnapshot(repoRoot, tempRoot, false, simplePrefs);
                AppSnapshot snap8400Eclk = BuildPreview8400FEclkSnapshot(repoRoot, tempRoot, simplePrefs);
                AppSnapshot snap9950Completed = BuildPreview9950X3dSnapshot(repoRoot, tempRoot, true, expertPrefs);
                AppSnapshot snap9950PostSkip = BuildPreview9950X3dSnapshot(repoRoot, tempRoot, false, postSkipSimplePrefs);
                AppSnapshot snap9950Simple16 = BuildPreview9950X3dSnapshot(repoRoot, tempRoot, true, postSkipSimplePrefs);
                snap9950Simple16.LiveCpu.UclkMode = "1:1";
                snap9950Simple16.LiveCpu.MclkMhz = 3000.0;
                snap9950Simple16.LiveCpu.UclkMhz = 3000.0;
                snap9950Simple16.LiveCpu.RamSpeedMts = 6000;
                snap9950Simple16.LiveCpu.VddcrSocV = 1.22;
                snap9950Simple16.State.Hardware.UclkMode = "1:1";
                snap9950Simple16.State.Hardware.MclkMhz = 3000.0;
                snap9950Simple16.State.Hardware.UclkMhz = 3000.0;
                snap9950Simple16.State.Hardware.RamSpeedMts = 6000;
                snap9950Simple16.State.Hardware.VddcrSocV = 1.22;
                snap9950Simple16.AdvisorReport = HardwareAdvisor.BuildReport(snap9950Simple16, postSkipSimplePrefs, false);

                string p1 = Path.Combine(fullOutDir, "01_wizard_step1_check.png");
                string p2 = Path.Combine(fullOutDir, "02_wizard_step2_bios_qr.png");
                string p3 = Path.Combine(fullOutDir, "03_wizard_step3_pick_tune.png");
                string p4 = Path.Combine(fullOutDir, "04_my_curve_simple.png");
                string p5 = Path.Combine(fullOutDir, "05_bios_guide_simple.png");
                string p6 = Path.Combine(fullOutDir, "06_expert_bios_unlocks.png");
                string p7 = Path.Combine(fullOutDir, "07_wizard_skip_warning_modal.png");
                string p8 = Path.Combine(fullOutDir, "08_post_skip_bios_attention.png");
                string p9 = Path.Combine(fullOutDir, "09_bios_guide_simple_16core.png");
                string p10 = Path.Combine(fullOutDir, "10_simple_tune_idle_deepen.png");
                string p11 = Path.Combine(fullOutDir, "11_simple_tune_idle_fresh.png");
                string p12 = Path.Combine(fullOutDir, "12_simple_tune_running_live.png");
                string p13 = Path.Combine(fullOutDir, "13_simple_profiles_cards.png");
                string p14 = Path.Combine(fullOutDir, "14_simple_cloud_restore_dialog.png");
                string p15 = Path.Combine(fullOutDir, "15_expert_tune.png");
                string p16 = Path.Combine(fullOutDir, "16_expert_profiles.png");

                using (MainForm form = new MainForm(repoRoot, tempStateDir, true, true))
                {
                    // 1) Wizard Step 1: Hardware Pre-Check (9950X3D + ASUS X870E-E, single CTA, amber readiness summary pill)
                    form.ApplyCustomSnapshotForPreview(snap9950FirstRun, simplePrefs);
                    form.SetWizardStep(1);
                    SaveFramedPreview(form, p1, DarkTheme.AccentCyan);

                    // 2) Wizard Step 2: Option 1 (Take a Photo) — OR — Option 2 (Phone Checklist) + green restart callout + muted-gated Skip BIOS Setup...
                    form.SetWizardStep(2);
                    SaveFramedPreview(form, p2, DarkTheme.AccentCyan);

                    // 3) Wizard Step 3: Pick Your Time Span (What Kind of Undervolt Would You Like? + 4 time spans + Let It Rip)
                    form.SetWizardStep(3);
                    SaveFramedPreview(form, p3, DarkTheme.AccentCyan);

                    // 4) Simple Mode My Curve (8400F @ 104.0 MHz -3.5 CO: Active on CPU + Run at Startup: ON + Save Profile + Reset to Stock...)
                    form.ApplyCustomSnapshotForPreview(snap8400Eclk, simplePrefs);
                    form.SelectTab(0);
                    SaveFramedPreview(form, p4, DarkTheme.AccentGreen);

                    // 5) Simple Mode BIOS Guide (8400F: Option 1 — OR — Option 2 + Core 0..5 visual cards)
                    form.SelectTab(3);
                    SaveFramedPreview(form, p5, DarkTheme.AccentCyan);

                    // 6) Redesigned 2-Column Expert Platform Health & BIOS (9950X3D + DDR5-6400 1:2 showcasing all 3 unlock categories + right QR/UEFI dock)
                    form.ApplyCustomSnapshotForPreview(snap9950Completed, expertPrefs);
                    form.SelectTab(3);
                    SaveFramedPreview(form, p6, DarkTheme.AccentCyan);

                    // 7) Wizard Step 2 Skip Warning Modal composited over dark scrim on Step 2
                    form.ApplyCustomSnapshotForPreview(snap9950FirstRun, simplePrefs);
                    form.SetWizardStep(2);
                    SaveFramedSkipWarningModalPreview(form, snap9950FirstRun.AdvisorReport, p7, DarkTheme.AccentCyan);

                    // 8) Post-Skip Simple Mode BIOS Guide Attention (amber Fix RAM in BIOS pill + BIOS Guide ! tab + Recommended BIOS Fixes)
                    form.ApplyCustomSnapshotForPreview(snap9950PostSkip, postSkipSimplePrefs);
                    form.SelectTab(3);
                    SaveFramedPreview(form, p8, DarkTheme.AccentCyan);

                    // 9) Simple Mode BIOS Guide 16-Core 9950X3D (all 16 cores in crisp 4x4 grid)
                    form.ApplyCustomSnapshotForPreview(snap9950Simple16, postSkipSimplePrefs);
                    form.SelectTab(3);
                    SaveFramedPreview(form, p9, DarkTheme.AccentCyan);

                    // 10) v3.1.0 Simple Mode Tune — Idle (Deepen Current Tune: Quick/Standard/Overnight locked, Full Week ★ Next Step)
                    AppSnapshot snap8400SimpleTune = BuildPreview8400FEclkSnapshot(repoRoot, tempRoot, postSkipSimplePrefs);
                    form.ApplyCustomSnapshotForPreview(snap8400SimpleTune, postSkipSimplePrefs);
                    form.SelectTab(1);
                    form.SetSimpleTuneModeForTest(false);
                    SaveFramedPreview(form, p10, DarkTheme.AccentCyan);

                    // 11) v3.1.0 Simple Mode Tune — Idle (Start Fresh: all 4 tiers unlocked)
                    form.SetSimpleTuneModeForTest(true);
                    SaveFramedPreview(form, p11, DarkTheme.AccentCyan);

                    // 12) v3.1.0 Simple Mode Tune — Running Live (Calm 2-column progress + large Phone Monitor QR)
                    AppSnapshot snap8400Running = BuildPreview8400FEclkSnapshot(repoRoot, tempRoot, postSkipSimplePrefs);
                    snap8400Running.State.Status = "RUNNING";
                    snap8400Running.State.CurrentPhase = "Phase4_DeepIsolated";
                    snap8400Running.State.Progress.PhaseIndex = 4;
                    snap8400Running.State.Progress.TotalPhases = 8;
                    snap8400Running.State.Progress.PercentComplete = 42.0;
                    snap8400Running.State.Progress.EtaText = "~4h 50m left";
                    snap8400Running.State.Progress.ActiveStageLabel = "Checking each CPU core one by one (Core 2 of 6)";
                    snap8400Running.IsRunActive = true;
                    snap8400Running.HealthState = TrayHealthState.Running;
                    snap8400Running.ActiveRunProfile = "Overnight";
                    snap8400Running.ActiveRunStage = "Core 2 isolated stability pass";
                    snap8400Running.RecentEvents.Clear();
                    snap8400Running.RecentEvents.Add(new LogEventEntry
                    {
                        TimestampUtc = "2026-12-20T14:22:18Z",
                        Level = "INFO",
                        Phase = "Phase4_DeepIsolated",
                        Message = "Core 2 verified stable at -5 CO on y-cruncher VT3"
                    });
                    form.ApplyCustomSnapshotForPreview(snap8400Running, postSkipSimplePrefs);
                    form.SelectTab(1);
                    SaveFramedPreview(form, p12, DarkTheme.AccentCyan);

                    // 13) v3.1.0 Simple Mode Profiles — Saved-Tune Cards + Slim Automatic Cloud Backup Bar
                    form.ApplyCustomSnapshotForPreview(snap8400SimpleTune, postSkipSimplePrefs);
                    form.ApplyProfileVaultShowcaseForScreenshot();
                    form.SetExperienceMode(UiPreferences.ExperienceModeSimple);
                    form.SelectTab(2);
                    SaveFramedPreview(form, p13, DarkTheme.AccentCyan);

                    // 14) v3.1.0 Simple Mode Cloud Restore Dialog composited over Simple Profiles
                    SaveFramedCloudRestoreModalPreview(form, form.CurrentSnapshot != null ? form.CurrentSnapshot.CloudProfiles : null, p14, DarkTheme.AccentCyan);

                    // 15) v3.1.0 Expert Mode Tune — Verify full Expert controls & Silicon V/F card preserved
                    AppSnapshot snap8400ExpertTune = BuildPreview8400FEclkSnapshot(repoRoot, tempRoot, expertPrefs);
                    form.ApplyCustomSnapshotForPreview(snap8400ExpertTune, expertPrefs);
                    form.SelectTab(1);
                    SaveFramedPreview(form, p15, DarkTheme.AccentCyan);

                    // 16) v3.1.0 Expert Mode Profiles — Verify full 8-column table & Cloud Vault panel preserved
                    form.ApplyProfileVaultShowcaseForScreenshot();
                    form.SetExperienceMode(UiPreferences.ExperienceModeExpert);
                    form.SelectTab(2);
                    SaveFramedPreview(form, p16, DarkTheme.AccentCyan);
                }

                Console.WriteLine(string.Format(CultureInfo.InvariantCulture, "Saved preview: {0}", p1));
                Console.WriteLine(string.Format(CultureInfo.InvariantCulture, "Saved preview: {0}", p2));
                Console.WriteLine(string.Format(CultureInfo.InvariantCulture, "Saved preview: {0}", p3));
                Console.WriteLine(string.Format(CultureInfo.InvariantCulture, "Saved preview: {0}", p4));
                Console.WriteLine(string.Format(CultureInfo.InvariantCulture, "Saved preview: {0}", p5));
                Console.WriteLine(string.Format(CultureInfo.InvariantCulture, "Saved preview: {0}", p6));
                Console.WriteLine(string.Format(CultureInfo.InvariantCulture, "Saved preview: {0}", p7));
                Console.WriteLine(string.Format(CultureInfo.InvariantCulture, "Saved preview: {0}", p8));
                Console.WriteLine(string.Format(CultureInfo.InvariantCulture, "Saved preview: {0}", p9));
                Console.WriteLine(string.Format(CultureInfo.InvariantCulture, "Saved preview: {0}", p10));
                Console.WriteLine(string.Format(CultureInfo.InvariantCulture, "Saved preview: {0}", p11));
                Console.WriteLine(string.Format(CultureInfo.InvariantCulture, "Saved preview: {0}", p12));
                Console.WriteLine(string.Format(CultureInfo.InvariantCulture, "Saved preview: {0}", p13));
                Console.WriteLine(string.Format(CultureInfo.InvariantCulture, "Saved preview: {0}", p14));
                Console.WriteLine(string.Format(CultureInfo.InvariantCulture, "Saved preview: {0}", p15));
                Console.WriteLine(string.Format(CultureInfo.InvariantCulture, "Saved preview: {0}", p16));
                return 0;
            }
            catch (Exception ex)
            {
                Console.Error.WriteLine("Preview export failed: " + ex.Message);
                return 1;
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
        }

        private static void SaveFramedPreview(MainForm form, string outPath, Color titleIconAccent)
        {
            using (Bitmap clientBmp = form.RenderFullScreenshotBitmap())
            using (Bitmap framedBmp = RenderWin11DarkChromeFrame(clientBmp, form.Text, titleIconAccent))
            {
                framedBmp.Save(outPath, ImageFormat.Png);
            }
        }

        private static void SaveFramedSkipWarningModalPreview(MainForm form, HardwareAdvisorReport report, string outPath, Color titleIconAccent)
        {
            using (Bitmap clientBmp = form.RenderFullScreenshotBitmap())
            using (BiosSkipWarningDialog dlg = new BiosSkipWarningDialog(report, false))
            using (Bitmap dlgBmp = dlg.RenderDialogBitmap())
            {
                using (Graphics g = Graphics.FromImage(clientBmp))
                {
                    g.SmoothingMode = SmoothingMode.AntiAlias;
                    g.PixelOffsetMode = PixelOffsetMode.HighQuality;
                    g.InterpolationMode = InterpolationMode.HighQualityBicubic;

                    using (SolidBrush scrim = new SolidBrush(Color.FromArgb(145, 6, 10, 18)))
                    {
                        g.FillRectangle(scrim, 0, 0, clientBmp.Width, clientBmp.Height);
                    }

                    int dx = (clientBmp.Width - dlgBmp.Width) / 2;
                    int dy = (clientBmp.Height - dlgBmp.Height) / 2;

                    int[] shadowSpreads = new int[] { 14, 9, 5, 2 };
                    int[] shadowAlphas = new int[] { 20, 32, 46, 62 };
                    for (int i = 0; i < shadowSpreads.Length; i++)
                    {
                        int sp = shadowSpreads[i];
                        Rectangle sRect = new Rectangle(dx - sp, dy - (sp / 2) + 6, dlgBmp.Width + (sp * 2), dlgBmp.Height + (sp * 2));
                        using (SolidBrush sb = new SolidBrush(Color.FromArgb(shadowAlphas[i], 0, 0, 0)))
                        {
                            DarkTheme.FillRoundedRect(g, sb, sRect, 12 + (sp / 2));
                        }
                    }

                    Rectangle modalRect = new Rectangle(dx, dy, dlgBmp.Width, dlgBmp.Height);
                    GraphicsState prevState = g.Save();
                    using (GraphicsPath modalClip = DarkTheme.CreateRoundedRect(modalRect, 10))
                    {
                        g.SetClip(modalClip);
                        g.DrawImageUnscaled(dlgBmp, dx, dy);
                    }
                    g.Restore(prevState);

                    using (Pen modalEdge = new Pen(Color.FromArgb(88, 104, 132), 1.0f))
                    {
                        DarkTheme.DrawRoundedRect(g, modalEdge, new Rectangle(dx, dy, dlgBmp.Width - 1, dlgBmp.Height - 1), 10);
                    }
                }

                using (Bitmap framedBmp = RenderWin11DarkChromeFrame(clientBmp, form.Text, titleIconAccent))
                {
                    framedBmp.Save(outPath, ImageFormat.Png);
                }
            }
        }

        private static void SaveFramedCloudRestoreModalPreview(MainForm form, List<CloudVaultProfile> profiles, string outPath, Color titleIconAccent)
        {
            using (Bitmap clientBmp = form.RenderFullScreenshotBitmap())
            using (CloudRestoreDialog dlg = new CloudRestoreDialog(profiles, true, true))
            using (Bitmap dlgBmp = dlg.RenderOffscreenBitmap())
            {
                using (Graphics g = Graphics.FromImage(clientBmp))
                {
                    g.SmoothingMode = SmoothingMode.AntiAlias;
                    g.PixelOffsetMode = PixelOffsetMode.HighQuality;
                    g.InterpolationMode = InterpolationMode.HighQualityBicubic;

                    using (SolidBrush scrim = new SolidBrush(Color.FromArgb(145, 6, 10, 18)))
                    {
                        g.FillRectangle(scrim, 0, 0, clientBmp.Width, clientBmp.Height);
                    }

                    int dx = (clientBmp.Width - dlgBmp.Width) / 2;
                    int dy = (clientBmp.Height - dlgBmp.Height) / 2;

                    int[] shadowSpreads = new int[] { 14, 9, 5, 2 };
                    int[] shadowAlphas = new int[] { 20, 32, 46, 62 };
                    for (int i = 0; i < shadowSpreads.Length; i++)
                    {
                        int sp = shadowSpreads[i];
                        Rectangle sRect = new Rectangle(dx - sp, dy - (sp / 2) + 6, dlgBmp.Width + (sp * 2), dlgBmp.Height + (sp * 2));
                        using (SolidBrush sb = new SolidBrush(Color.FromArgb(shadowAlphas[i], 0, 0, 0)))
                        {
                            DarkTheme.FillRoundedRect(g, sb, sRect, 12 + (sp / 2));
                        }
                    }

                    Rectangle modalRect = new Rectangle(dx, dy, dlgBmp.Width, dlgBmp.Height);
                    GraphicsState prevState = g.Save();
                    using (GraphicsPath modalClip = DarkTheme.CreateRoundedRect(modalRect, 10))
                    {
                        g.SetClip(modalClip);
                        g.DrawImageUnscaled(dlgBmp, dx, dy);
                    }
                    g.Restore(prevState);

                    using (Pen modalEdge = new Pen(Color.FromArgb(88, 104, 132), 1.0f))
                    {
                        DarkTheme.DrawRoundedRect(g, modalEdge, new Rectangle(dx, dy, dlgBmp.Width - 1, dlgBmp.Height - 1), 10);
                    }
                }

                using (Bitmap framedBmp = RenderWin11DarkChromeFrame(clientBmp, form.Text, titleIconAccent))
                {
                    framedBmp.Save(outPath, ImageFormat.Png);
                }
            }
        }

        internal static Bitmap RenderWin11DarkChromeFrame(Bitmap clientBmp, string windowTitle, Color iconAccent)
        {
            const int titleBarH = 36;
            const int padX = 29;
            const int padTop = 20;
            const int padBottom = 24;
            const int cornerRadius = 9;

            int winW = clientBmp.Width + 2;
            int winH = titleBarH + clientBmp.Height + 2;
            int canvasW = Math.Max(1140, winW + (padX * 2));
            int canvasH = Math.Max(760, winH + padTop + padBottom);
            int winX = (canvasW - winW) / 2;
            int winY = padTop;

            Bitmap framed = new Bitmap(canvasW, canvasH, PixelFormat.Format32bppArgb);
            using (Graphics g = Graphics.FromImage(framed))
            {
                g.SmoothingMode = SmoothingMode.AntiAlias;
                g.PixelOffsetMode = PixelOffsetMode.HighQuality;
                g.InterpolationMode = InterpolationMode.HighQualityBicubic;
                g.TextRenderingHint = System.Drawing.Text.TextRenderingHint.ClearTypeGridFit;

                // Subtle dark ambient desktop canvas behind the framed desktop window
                using (LinearGradientBrush bgBrush = new LinearGradientBrush(
                    new Rectangle(0, 0, canvasW, canvasH),
                    Color.FromArgb(7, 10, 16),
                    Color.FromArgb(14, 21, 34),
                    LinearGradientMode.ForwardDiagonal))
                {
                    g.FillRectangle(bgBrush, 0, 0, canvasW, canvasH);
                }

                // Multi-layer soft window drop shadow
                int[] shadowSpreads = new int[] { 12, 8, 5, 2 };
                int[] shadowAlphas = new int[] { 16, 24, 34, 48 };
                for (int i = 0; i < shadowSpreads.Length; i++)
                {
                    int sp = shadowSpreads[i];
                    Rectangle sRect = new Rectangle(winX - sp, winY - (sp / 2) + 5, winW + (sp * 2), winH + (sp * 2));
                    using (SolidBrush sb = new SolidBrush(Color.FromArgb(shadowAlphas[i], 0, 0, 0)))
                    {
                        DarkTheme.FillRoundedRect(g, sb, sRect, cornerRadius + (sp / 2));
                    }
                }

                Rectangle winRect = new Rectangle(winX, winY, winW, winH);
                GraphicsState prevState = g.Save();
                using (GraphicsPath clipPath = DarkTheme.CreateRoundedRect(winRect, cornerRadius))
                {
                    g.SetClip(clipPath);

                    // Windows 11 dark title bar background
                    Rectangle titleRect = new Rectangle(winX, winY, winW, titleBarH + 1);
                    using (LinearGradientBrush tbBrush = new LinearGradientBrush(
                        titleRect,
                        Color.FromArgb(17, 24, 39),
                        Color.FromArgb(13, 19, 31),
                        LinearGradientMode.Vertical))
                    {
                        g.FillRectangle(tbBrush, titleRect);
                    }

                    // Crisp 1px separator beneath title bar
                    using (Pen tbDiv = new Pen(DarkTheme.Border, 1.0f))
                    {
                        g.DrawLine(tbDiv, winX, winY + titleBarH, winX + winW, winY + titleBarH);
                    }

                    // App bolt icon on left of title bar
                    using (Bitmap iconBmp = DarkTheme.RenderBoltBitmap(18, iconAccent, false))
                    {
                        g.DrawImage(iconBmp, winX + 13, winY + 9, 18, 18);
                    }

                    // Window caption text
                    string titleText = string.IsNullOrEmpty(windowTitle)
                        ? ("Undervolty " + StateService.GetAppVersionTag() + " — AMD AM5 Curve Optimizer Control Center")
                        : windowTitle;
                    Rectangle captionRect = new Rectangle(winX + 40, winY + 1, winW - 200, titleBarH - 1);
                    using (Font titleFont = DarkTheme.CreateFont(12f, FontStyle.Regular))
                    {
                        TextRenderer.DrawText(
                            g,
                            titleText,
                            titleFont,
                            captionRect,
                            Color.FromArgb(226, 232, 240),
                            TextFormatFlags.Left | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.EndEllipsis | TextFormatFlags.NoPrefix);
                    }

                    // Windows 11 dark caption glyphs (Minimize, Maximize [disabled], Close)
                    int btnW = 46;
                    int closeLeft = winX + winW - btnW;
                    int maxLeft = closeLeft - btnW;
                    int minLeft = maxLeft - btnW;
                    int midY = winY + (titleBarH / 2);

                    using (Pen minPen = new Pen(Color.FromArgb(180, 196, 214), 1.15f))
                    using (Pen maxPen = new Pen(Color.FromArgb(94, 110, 134), 1.15f))
                    using (Pen closePen = new Pen(Color.FromArgb(203, 213, 225), 1.25f))
                    {
                        // Minimize glyph
                        int minCx = minLeft + (btnW / 2);
                        g.DrawLine(minPen, minCx - 5, midY, minCx + 5, midY);

                        // Maximize glyph (subtle muted because MainForm has MaximizeBox = false)
                        int maxCx = maxLeft + (btnW / 2);
                        g.DrawRectangle(maxPen, maxCx - 4, midY - 4, 9, 9);

                        // Close glyph
                        int closeCx = closeLeft + (btnW / 2);
                        g.DrawLine(closePen, closeCx - 4.5f, midY - 4.5f, closeCx + 4.5f, midY + 4.5f);
                        g.DrawLine(closePen, closeCx + 4.5f, midY - 4.5f, closeCx - 4.5f, midY + 4.5f);
                    }

                    // Draw exact 1:1 client bitmap cleanly below title bar
                    g.DrawImageUnscaled(clientBmp, winX + 1, winY + 1 + titleBarH);
                }
                g.Restore(prevState);

                // Crisp Windows 11 dark outer frame stroke + subtle top rim highlight
                using (Pen outerBorder = new Pen(Color.FromArgb(64, 82, 108), 1.0f))
                {
                    DarkTheme.DrawRoundedRect(g, outerBorder, new Rectangle(winX, winY, winW - 1, winH - 1), cornerRadius);
                }
                using (Pen topShine = new Pen(Color.FromArgb(32, 255, 255, 255), 1.0f))
                {
                    g.DrawLine(topShine, winX + cornerRadius, winY + 1, winX + winW - cornerRadius, winY + 1);
                }
            }

            return framed;
        }

        private static AppSnapshot BuildPreview9950X3dSnapshot(string repoRoot, string tempRoot, bool completedTune, UiPreferences prefs)
        {
            AppSnapshot snap = new AppSnapshot();
            snap.RepoRoot = repoRoot;
            snap.DataRoot = tempRoot;
            snap.StateDir = Path.Combine(tempRoot, "state");
            snap.ProfilesDir = Path.Combine(tempRoot, "profiles");
            snap.ReportsDir = Path.Combine(tempRoot, "reports");
            snap.LogsDir = Path.Combine(tempRoot, "logs");
            snap.IsInstalled = true;
            snap.IsRunningFromTransientFolder = false;
            snap.TaskManagerStartupApproved = true;

            CpuIdentity live = new CpuIdentity();
            live.CpuName = "AMD Ryzen 9 9950X3D 16-Core Processor";
            live.Cpuid = "178BFBFF00B40F40";
            live.PhysicalCores = 16;
            live.LogicalThreads = 32;
            live.BclkMhz = 100.0;
            live.MbVendor = "ASUSTeK COMPUTER INC.";
            live.MbName = "ROG STRIX X870E-E GAMING WIFI";
            live.BiosVersion = "1203";
            live.ArchGeneration = "Zen5";
            live.IsX3d = true;
            live.Ccds = 2;
            live.FusedPowerLimitW = 200;
            live.ConfiguredPowerLimitW = completedTune ? 230 : 200;
            live.HasNonZeroInitialCo = false;
            live.MclkMhz = completedTune ? 3200.0 : 2400.0;
            live.UclkMhz = completedTune ? 1600.0 : 2400.0;
            live.FclkMhz = completedTune ? 2000.0 : 1800.0;
            live.VddcrSocV = completedTune ? 1.22 : 1.05;
            live.UclkMode = completedTune ? "1:2" : "1:1";
            live.ExpoActive = completedTune;
            live.CurveShaperSupported = true;
            live.CurveShaperHasNonZero = false;
            live.DimmCount = 2;
            live.TotalRamGb = 64;
            live.RamSpeedMts = completedTune ? 6400 : 4800;
            live.IsDualRankRam = true;
            snap.LiveCpu = live;

            HardwareInfo hw = new HardwareInfo();
            hw.CpuName = live.CpuName;
            hw.CodeName = "GraniteRidge";
            hw.Cpuid = "00B40F40";
            hw.ArchGeneration = "Zen5";
            hw.IsX3d = true;
            hw.Ccds = 2;
            hw.PhysicalCores = 16;
            hw.LogicalThreads = 32;
            hw.MbVendor = live.MbVendor;
            hw.MbName = live.MbName;
            hw.BiosVersion = live.BiosVersion;
            hw.EffectiveMaxTempC = 90.0;
            hw.CoMax = 5;
            hw.BclkMhz = 100.0;
            hw.InitialFmaxMhz = 5750;
            hw.TruePeakFmaxMhz = 5950;
            hw.FusedPowerLimitW = 200;
            hw.ConfiguredPowerLimitW = live.ConfiguredPowerLimitW;
            hw.HasNonZeroInitialCo = false;
            hw.MclkMhz = live.MclkMhz;
            hw.UclkMhz = live.UclkMhz;
            hw.FclkMhz = live.FclkMhz;
            hw.VddcrSocV = live.VddcrSocV;
            hw.UclkMode = live.UclkMode;
            hw.ExpoActive = live.ExpoActive;
            hw.CurveShaperSupported = true;
            hw.CurveShaperHasNonZero = false;
            hw.DimmCount = 2;
            hw.TotalRamGb = 64;
            hw.RamSpeedMts = live.RamSpeedMts;
            hw.IsDualRankRam = true;

            snap.State.Hardware = hw;
            snap.State.IsSampleShowcase = true;
            snap.BiosGuide = StateService.ResolveVendorBiosGuide(hw.MbVendor, hw.MbName);
            snap.CpuMatch = new CpuMatchResult { Matches = true, Reason = string.Empty };

            if (!completedTune)
            {
                snap.State.HasState = false;
                snap.State.Status = "IDLE";
                snap.HealthState = TrayHealthState.Idle;
                snap.HealthBadgeText = "FIRST RUN";
                snap.StartupAutoApplyEffective = false;
                snap.HasApplyScript = false;
            }
            else
            {
                snap.State.HasState = true;
                snap.State.Status = "COMPLETED";
                snap.State.ProfileName = "Overnight";
                snap.State.CurrentPhase = "Phase7_FinalBenchmarkAndReport";
                snap.State.SafetyBufferCo = 1;
                snap.State.UserSafetyAddCo = 0;
                snap.State.SoakHours = 3.0;
                snap.State.CompletedUtc = "2026-12-18T02:15:00Z";
                snap.State.UpdatedUtc = "2026-12-18T02:15:00Z";
                snap.State.PboEnvelope.Mode = "Motherboard (Auto)";
                snap.State.PboEnvelope.Ppt = null;
                snap.State.PboEnvelope.Tdc = null;
                snap.State.PboEnvelope.Edc = null;
                snap.State.PboEnvelope.FmaxMhz = 5950;
                StateService.WriteTextAtomic(Path.Combine(snap.ReportsDir, "dashboard.html"), "<!doctype html><title>Undervolty</title>");
                snap.State.SiliconLottery.Tier = "Platinum Silicon";
                snap.State.SiliconLottery.Percentile = 91;
                snap.State.SiliconLottery.TopPercent = 9;
                snap.State.SiliconLottery.YourAvgCo = -23.5;

                int[] cos = new int[] { -24, -28, -26, -30, -25, -27, -29, -23, -18, -22, -20, -24, -19, -21, -23, -17 };
                StringBuilder coSum = new StringBuilder();
                for (int i = 0; i < cos.Length; i++)
                {
                    int ccd = i < 8 ? 0 : 1;
                    CoreRecord cr = new CoreRecord();
                    cr.LogicalCore = i;
                    cr.Ccd = ccd;
                    cr.CcdLabel = ccd == 0 ? "CCD 0 (V-Cache)" : "CCD 1 (Freq)";
                    cr.PhysicalSlot = i % 8;
                    cr.CppcPerfRank = 212 - (i * 2);
                    cr.RoughLimit = cos[i] - 4;
                    cr.PerfKnee = cos[i] - 2;
                    cr.DeepIsolatedLimit = cos[i] - 1;
                    cr.CombinedLimit = cos[i] - 1;
                    cr.DiscoveredFinalCo = cos[i];
                    cr.UserAdjustCo = 0;
                    cr.FinalRecommendedCo = cos[i];
                    cr.HasVerifiedCo = true;
                    snap.State.Cores.Add(cr);
                    if (i > 0) coSum.Append(",");
                    coSum.AppendFormat(CultureInfo.InvariantCulture, "{0}:{1}", i, cos[i]);
                }
                snap.State.CoSummary = coSum.ToString();

                snap.RunHistory.Add(new RunHistoryEntry
                {
                    Id = "9950x3d-overnight",
                    CompletedUtc = "2026-12-18T02:15:00Z",
                    ProfileName = "Overnight",
                    CpuName = hw.CpuName,
                    Cpuid = hw.Cpuid,
                    PhysicalCores = 16,
                    AvgFinalCo = -23.5,
                    CoMap = snap.State.CoSummary,
                    SoakHours = 3.0,
                    SiliconTier = "Platinum Silicon",
                    SiliconTopPercent = 9.0,
                    BclkMhz = 100.0,
                    TruePeakFmaxMhz = 5950,
                    PeakTempC = 82.4
                });
                snap.RunHistory.Add(new RunHistoryEntry
                {
                    Id = "9950x3d-standard",
                    CompletedUtc = "2026-12-16T21:10:00Z",
                    ProfileName = "Standard",
                    CpuName = hw.CpuName,
                    Cpuid = hw.Cpuid,
                    PhysicalCores = 16,
                    AvgFinalCo = -21.0,
                    CoMap = snap.State.CoSummary,
                    SoakHours = 0.75,
                    SiliconTier = "Gold Silicon",
                    SiliconTopPercent = 18.0,
                    BclkMhz = 100.0,
                    TruePeakFmaxMhz = 5950,
                    PeakTempC = 84.1
                });

                snap.StartupAutoApplyEffective = true;
                snap.HasApplyScript = true;
                snap.BootMeta.Exists = true;
                snap.BootMeta.Installed = true;
                snap.BootMeta.Status = "ACTIVE";
                snap.BootMeta.LastGuardStatus = "VERIFIED_STABLE";
                snap.BootMeta.LastVerifiedStableUtc = "2026-12-18T02:20:00Z";
                snap.HealthState = TrayHealthState.ActiveStable;
                snap.HealthBadgeText = "ACTIVE • -23.5 CO";
            }

            snap.AdvisorReport = HardwareAdvisor.BuildReport(snap, prefs, false);
            return snap;
        }

        private static AppSnapshot BuildPreview8400FEclkSnapshot(string repoRoot, string tempRoot, UiPreferences prefs)
        {
            string vfRoot = Path.Combine(tempRoot, "vf_8400f");
            string vfStateDir = Path.Combine(vfRoot, "state");
            string vfProfilesDir = Path.Combine(vfRoot, "profiles");
            Directory.CreateDirectory(vfStateDir);
            Directory.CreateDirectory(vfProfilesDir);

            // Seed 3 isolated BCLK knots (100.0, 103.5, 105.5 MHz) so Silicon V/F Memory renders live predictions!
            StateService.WriteTextAtomic(
                Path.Combine(vfProfilesDir, "bclk-100.json"),
                "{\"schemaVersion\":1,\"id\":\"bclk-100\",\"name\":\"BCLK 100\",\"bclkMhz\":100.0,\"savedUtc\":\"2026-12-11T04:33:53Z\"," +
                "\"cpuName\":\"AMD Ryzen 5 8400F 6-Core Processor\",\"cpuid\":\"0x00A70F52\",\"physicalCores\":6,\"tuningProfile\":\"Overnight\"," +
                "\"state\":{\"status\":\"COMPLETED\",\"profileName\":\"Overnight\",\"safetyBufferCo\":1,\"bclkMhz\":100.0,\"completedUtc\":\"2026-12-11T04:33:52Z\"," +
                "\"hardware\":{\"cpuName\":\"AMD Ryzen 5 8400F 6-Core Processor\",\"cpuid\":\"0x00A70F52\",\"physicalCores\":6,\"initialFmaxMhz\":4950}," +
                "\"cores\":{\"0\":{\"roughLimit\":-37,\"deepIsolatedLimit\":-37,\"combinedLimit\":-37,\"discoveredFinalCo\":-36,\"finalRecommendedCo\":-36,\"lastFailedStageIdx\":-1}," +
                "\"1\":{\"roughLimit\":-37,\"deepIsolatedLimit\":-37,\"combinedLimit\":-37,\"discoveredFinalCo\":-36,\"finalRecommendedCo\":-36,\"lastFailedStageIdx\":-1}," +
                "\"2\":{\"roughLimit\":-37,\"deepIsolatedLimit\":-37,\"combinedLimit\":-37,\"discoveredFinalCo\":-36,\"finalRecommendedCo\":-36,\"lastFailedStageIdx\":-1}," +
                "\"3\":{\"roughLimit\":-37,\"deepIsolatedLimit\":-37,\"combinedLimit\":-37,\"discoveredFinalCo\":-36,\"finalRecommendedCo\":-36,\"lastFailedStageIdx\":-1}," +
                "\"4\":{\"roughLimit\":-37,\"deepIsolatedLimit\":-37,\"combinedLimit\":-37,\"discoveredFinalCo\":-36,\"finalRecommendedCo\":-36,\"lastFailedStageIdx\":-1}," +
                "\"5\":{\"roughLimit\":-37,\"deepIsolatedLimit\":-37,\"combinedLimit\":-37,\"discoveredFinalCo\":-36,\"finalRecommendedCo\":-36,\"lastFailedStageIdx\":-1}}}}");

            StateService.WriteTextAtomic(
                Path.Combine(vfProfilesDir, "bclk-103-5.json"),
                "{\"schemaVersion\":1,\"id\":\"bclk-103-5\",\"name\":\"BCLK 103.5\",\"bclkMhz\":103.5,\"savedUtc\":\"2026-12-16T20:45:39Z\"," +
                "\"cpuName\":\"AMD Ryzen 5 8400F 6-Core Processor\",\"cpuid\":\"0x00A70F52\",\"physicalCores\":6,\"tuningProfile\":\"Overnight\"," +
                "\"state\":{\"status\":\"COMPLETED\",\"profileName\":\"Overnight\",\"safetyBufferCo\":1,\"bclkMhz\":103.5,\"completedUtc\":\"2026-12-16T16:57:18Z\"," +
                "\"hardware\":{\"cpuName\":\"AMD Ryzen 5 8400F 6-Core Processor\",\"cpuid\":\"0x00A70F52\",\"physicalCores\":6,\"bclkMhz\":103.5,\"initialFmaxMhz\":4950,\"truePeakFmaxMhz\":5123}," +
                "\"cores\":{\"0\":{\"roughLimit\":-23,\"deepIsolatedLimit\":-6,\"combinedLimit\":-6,\"discoveredFinalCo\":-5,\"finalRecommendedCo\":-5,\"lastFailedStageIdx\":3}," +
                "\"1\":{\"roughLimit\":-27,\"deepIsolatedLimit\":-20,\"combinedLimit\":-11,\"discoveredFinalCo\":-10,\"finalRecommendedCo\":-10,\"lastFailedStageIdx\":3}," +
                "\"2\":{\"roughLimit\":-27,\"deepIsolatedLimit\":-19,\"combinedLimit\":-9,\"discoveredFinalCo\":-8,\"finalRecommendedCo\":-8,\"lastFailedStageIdx\":3}," +
                "\"3\":{\"roughLimit\":-23,\"deepIsolatedLimit\":-16,\"combinedLimit\":-11,\"discoveredFinalCo\":-10,\"finalRecommendedCo\":-10,\"lastFailedStageIdx\":3}," +
                "\"4\":{\"roughLimit\":-23,\"deepIsolatedLimit\":-18,\"combinedLimit\":-10,\"discoveredFinalCo\":-9,\"finalRecommendedCo\":-9,\"lastFailedStageIdx\":3}," +
                "\"5\":{\"roughLimit\":-23,\"deepIsolatedLimit\":-8,\"combinedLimit\":-8,\"discoveredFinalCo\":-7,\"finalRecommendedCo\":-7,\"lastFailedStageIdx\":3}}}}");

            StateService.WriteTextAtomic(
                Path.Combine(vfProfilesDir, "bclk-105-5.json"),
                "{\"schemaVersion\":1,\"id\":\"bclk-105-5\",\"name\":\"BCLK 105.5\",\"bclkMhz\":105.5,\"savedUtc\":\"2026-12-15T04:45:28Z\"," +
                "\"cpuName\":\"AMD Ryzen 5 8400F 6-Core Processor\",\"cpuid\":\"0x00A70F52\",\"physicalCores\":6,\"tuningProfile\":\"Overnight\"," +
                "\"state\":{\"status\":\"COMPLETED\",\"profileName\":\"Overnight\",\"safetyBufferCo\":1,\"bclkMhz\":105.5,\"completedUtc\":\"2026-12-14T22:51:18Z\"," +
                "\"hardware\":{\"cpuName\":\"AMD Ryzen 5 8400F 6-Core Processor\",\"cpuid\":\"0x00A70F52\",\"physicalCores\":6,\"bclkMhz\":105.5,\"initialFmaxMhz\":4950,\"truePeakFmaxMhz\":5222}," +
                "\"cores\":{\"0\":{\"roughLimit\":-4,\"deepIsolatedLimit\":14,\"combinedLimit\":14,\"discoveredFinalCo\":15,\"finalRecommendedCo\":15,\"lastFailedStageIdx\":0}," +
                "\"1\":{\"roughLimit\":-20,\"deepIsolatedLimit\":14,\"combinedLimit\":14,\"discoveredFinalCo\":15,\"finalRecommendedCo\":15,\"lastFailedStageIdx\":0}," +
                "\"2\":{\"roughLimit\":-12,\"deepIsolatedLimit\":15,\"combinedLimit\":15,\"discoveredFinalCo\":15,\"finalRecommendedCo\":15,\"lastFailedStageIdx\":0}," +
                "\"3\":{\"roughLimit\":-14,\"deepIsolatedLimit\":14,\"combinedLimit\":14,\"discoveredFinalCo\":15,\"finalRecommendedCo\":15,\"lastFailedStageIdx\":3}," +
                "\"4\":{\"roughLimit\":-15,\"deepIsolatedLimit\":10,\"combinedLimit\":10,\"discoveredFinalCo\":11,\"finalRecommendedCo\":11,\"lastFailedStageIdx\":3}," +
                "\"5\":{\"roughLimit\":-10,\"deepIsolatedLimit\":15,\"combinedLimit\":15,\"discoveredFinalCo\":15,\"finalRecommendedCo\":15,\"lastFailedStageIdx\":3}}}}");

            AppSnapshot snap = new AppSnapshot();
            snap.RepoRoot = repoRoot;
            snap.DataRoot = vfRoot;
            snap.StateDir = vfStateDir;
            snap.ProfilesDir = vfProfilesDir;
            snap.ReportsDir = Path.Combine(tempRoot, "reports");
            snap.LogsDir = Path.Combine(tempRoot, "logs");
            snap.IsInstalled = true;
            snap.IsRunningFromTransientFolder = false;
            snap.TaskManagerStartupApproved = true;

            CpuIdentity live = new CpuIdentity();
            live.CpuName = "AMD Ryzen 5 8400F 6-Core Processor";
            live.Cpuid = "178BFBFF00A70F52";
            live.PhysicalCores = 6;
            live.LogicalThreads = 12;
            live.BclkMhz = 104.0;
            live.MbVendor = "ASUSTeK COMPUTER INC.";
            live.MbName = "ROG STRIX X870E-E GAMING WIFI";
            live.BiosVersion = "1203";
            live.ArchGeneration = "Zen4";
            live.IsX3d = false;
            live.Ccds = 1;
            live.FusedPowerLimitW = 88;
            live.ConfiguredPowerLimitW = 125;
            live.HasNonZeroInitialCo = false;
            live.MclkMhz = 2700.0;
            live.UclkMhz = 2700.0;
            live.FclkMhz = 2000.0;
            live.VddcrSocV = 1.20;
            live.UclkMode = "1:1";
            live.ExpoActive = true;
            live.CurveShaperSupported = false;
            live.CurveShaperHasNonZero = false;
            live.DimmCount = 2;
            live.TotalRamGb = 64;
            live.RamSpeedMts = 5400;
            live.IsDualRankRam = true;
            snap.LiveCpu = live;

            HardwareInfo hw = new HardwareInfo();
            hw.CpuName = live.CpuName;
            hw.CodeName = "Phoenix";
            hw.Cpuid = "00A70F52";
            hw.ArchGeneration = "Zen4";
            hw.IsX3d = false;
            hw.Ccds = 1;
            hw.PhysicalCores = 6;
            hw.LogicalThreads = 12;
            hw.MbVendor = live.MbVendor;
            hw.MbName = live.MbName;
            hw.BiosVersion = live.BiosVersion;
            hw.EffectiveMaxTempC = 92.0;
            hw.CoMax = 15;
            hw.BclkMhz = 104.0;
            hw.InitialFmaxMhz = 4950;
            hw.TruePeakFmaxMhz = 5148;
            hw.FusedPowerLimitW = 88;
            hw.ConfiguredPowerLimitW = 125;
            hw.HasNonZeroInitialCo = false;
            hw.MclkMhz = 2700.0;
            hw.UclkMhz = 2700.0;
            hw.FclkMhz = 2000.0;
            hw.VddcrSocV = 1.20;
            hw.UclkMode = "1:1";
            hw.ExpoActive = true;
            hw.CurveShaperSupported = false;
            hw.CurveShaperHasNonZero = false;
            hw.DimmCount = 2;
            hw.TotalRamGb = 64;
            hw.RamSpeedMts = 5400;
            hw.IsDualRankRam = true;

            snap.State.HasState = true;
            snap.State.HasBaselineAndPbo = true;
            snap.State.IsSampleShowcase = true;
            snap.State.Status = "COMPLETED";
            snap.State.ProfileName = "Overnight";
            snap.State.CurrentPhase = "Phase7_FinalBenchmarkAndReport";
            snap.State.SafetyBufferCo = 1;
            snap.State.UserSafetyAddCo = 0;
            snap.State.SoakHours = 3.0;
            snap.State.AllCoreOpsPerSec = 37120.0;
            snap.State.PeakTempC = 74.2;
            snap.State.CompletedUtc = "2026-12-18T01:42:00Z";
            snap.State.UpdatedUtc = "2026-12-18T01:42:00Z";
            snap.State.Hardware = hw;
            snap.State.PboEnvelope.Mode = "ThermalStepped_73W";
            snap.State.PboEnvelope.Ppt = 73;
            snap.State.PboEnvelope.Tdc = null;
            snap.State.PboEnvelope.Edc = null;
            snap.State.PboEnvelope.FmaxMhz = 4950;
            snap.State.Progress.PhaseIndex = 7;
            snap.State.Progress.TotalPhases = 8;
            snap.State.Progress.PercentComplete = 100.0;
            snap.State.Progress.EtaText = "Completed";
            snap.State.Progress.ActiveStageLabel = "104.0 MHz • -3.5 CO Verified";
            snap.State.SiliconLottery.IsEclkOverclock = true;
            snap.State.SiliconLottery.BclkMhz = 104.0;
            snap.State.SiliconLottery.Equiv100AvgCo = -36.0;
            snap.State.SiliconLottery.Percentile = 92;
            snap.State.SiliconLottery.TopPercent = 8;
            snap.State.SiliconLottery.YourAvgCo = -3.5;
            snap.State.SiliconLottery.Tier = "eCLK Overclock (104.0 MHz)";

            // 6 cores averaging exactly -3.5 CO: (-1 -5 -4 -5 -4 -2) = -21 / 6 = -3.5
            int[] finalCos = new int[] { -1, -5, -4, -5, -4, -2 };
            int[] roughCos = new int[] { -14, -22, -20, -21, -22, -16 };
            int[] deepCos = new int[] { -2, -7, -6, -7, -6, -3 };
            int[] combCos = new int[] { -2, -6, -5, -6, -5, -3 };
            int[] ranks = new int[] { 208, 204, 196, 200, 192, 188 };
            StringBuilder coSum = new StringBuilder();
            for (int i = 0; i < finalCos.Length; i++)
            {
                CoreRecord cr = new CoreRecord();
                cr.LogicalCore = i;
                cr.Ccd = 0;
                cr.CcdLabel = "CCD 0";
                cr.PhysicalSlot = i;
                cr.CppcPerfRank = ranks[i];
                cr.RoughLimit = roughCos[i];
                cr.PerfKnee = deepCos[i];
                cr.DeepIsolatedLimit = deepCos[i];
                cr.CombinedLimit = combCos[i];
                cr.DiscoveredFinalCo = finalCos[i];
                cr.UserAdjustCo = 0;
                cr.FinalRecommendedCo = finalCos[i];
                cr.HasVerifiedCo = true;
                snap.State.Cores.Add(cr);
                if (i > 0) coSum.Append(",");
                coSum.AppendFormat(CultureInfo.InvariantCulture, "{0}:{1}", i, finalCos[i]);
            }
            snap.State.CoSummary = coSum.ToString();

            snap.BiosGuide = StateService.ResolveVendorBiosGuide(hw.MbVendor, hw.MbName);
            snap.CpuMatch = new CpuMatchResult { Matches = true, Reason = string.Empty };
            snap.StartupAutoApplyEffective = true;
            snap.HasApplyScript = true;
            snap.CanDeepenRecommended = true;
            snap.NextRecommendedProfile = "FullWeek";
            snap.BootMeta.Exists = true;
            snap.BootMeta.Installed = true;
            snap.BootMeta.Status = "ACTIVE";
            snap.BootMeta.LastGuardStatus = "VERIFIED_STABLE";
            snap.BootMeta.LastVerifiedStableUtc = "2026-12-18T01:45:00Z";
            snap.HealthState = TrayHealthState.ActiveStable;
            snap.HealthBadgeText = "ACTIVE • -3.5 CO";

            snap.SiliconModel = SiliconPredictor.BuildModelFromDataRoot(
                vfRoot,
                vfStateDir,
                vfProfilesDir,
                live,
                104.0,
                -50,
                15,
                4950,
                false);

            snap.RecentEvents.Add(new LogEventEntry
            {
                TimestampUtc = "2026-12-18T01:42:00Z",
                Level = "SUCCESS",
                Phase = "Phase7",
                Message = "Overnight complete @ 104.0 MHz (-3.5 CO avg, 0 WHEA)."
            });
            snap.RecentEvents.Add(new LogEventEntry
            {
                TimestampUtc = "2026-12-18T01:40:12Z",
                Level = "INFO",
                Phase = "Phase7",
                Message = "All-Core Bench +6.5% (34,850 -> 37,120 ops/s, 74.2C)."
            });
            snap.RecentEvents.Add(new LogEventEntry
            {
                TimestampUtc = "2026-12-18T01:38:05Z",
                Level = "SUCCESS",
                Phase = "Phase6",
                Message = "3.00h mixed idle/transient/AVX2 soak passed cleanly."
            });
            snap.RecentEvents.Add(new LogEventEntry
            {
                TimestampUtc = "2026-12-17T22:37:50Z",
                Level = "INFO",
                Phase = "Phase5",
                Message = "Combined stability passed: 0:-1 1:-5 2:-4 3:-5 4:-4 5:-2."
            });
            snap.RecentEvents.Add(new LogEventEntry
            {
                TimestampUtc = "2026-12-17T21:14:22Z",
                Level = "INFO",
                Phase = "Phase4",
                Message = "Silicon Memory seeded 6 cores from 3 speeds (0 crashes)."
            });

            snap.AdvisorReport = HardwareAdvisor.BuildReport(snap, prefs, false);
            return snap;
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
                    if (tabIndex == 4 && form.GpuTabForTest != null)
                    {
                        form.GpuTabForTest.ProbeLiveHardwareSynchronously();
                    }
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
