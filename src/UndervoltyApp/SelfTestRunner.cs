using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Drawing;
using System.Globalization;
using System.IO;
using System.Text;
using System.Web.Script.Serialization;

namespace Undervolty.App
{
    public static class SelfTestRunner
    {
        public static int Run()
        {
            List<string> passed = new List<string>();
            List<string> failed = new List<string>();
            int gdiDelta = 0;

            Action<bool, string> check = delegate(bool cond, string name)
            {
                if (cond) passed.Add(name);
                else failed.Add(name);
            };

            string tempRoot = Path.Combine(Path.GetTempPath(), "undervolty_app_selftest_" + Guid.NewGuid().ToString("N"));
            try
            {
                Directory.CreateDirectory(tempRoot);

                // 1. ResolveEffectiveCo math & 0-clamping contract
                check(StateService.ResolveEffectiveCo(-36, 0, 0) == -36, "co_exact");
                check(StateService.ResolveEffectiveCo(-36, 2, 0) == -34, "co_safety_plus2");
                check(StateService.ResolveEffectiveCo(-2, 5, 0) == 0, "co_clamp_zero_from_negative");
                check(StateService.ResolveEffectiveCo(-3, 2, 5) == 0, "co_clamp_zero_combined_delta");
                check(StateService.ResolveEffectiveCo(-45, 0, -10) == -50, "co_clamp_neg50");
                check(StateService.ResolveEffectiveCo(2, 2, 0) == 4, "co_positive_base_allowed");
                check(StateService.ResolveEffectiveCo(5, 10, 0) == 10, "co_clamp_pos10");

                // 2. JSON parser/writer atomic roundtrip + state/post_crash_alert/boot_auto_apply parsing
                string stateFile = Path.Combine(tempRoot, "state.json");
                string sampleStateJson =
                    "{\"status\":\"COMPLETED\",\"profileName\":\"Standard\",\"safetyBufferCo\":2,\"userSafetyAddCo\":2," +
                    "\"pboEnvelope\":{\"selectedName\":\"High_200W\",\"ppt\":200,\"tdc\":150,\"edc\":210}," +
                    "\"hardware\":{\"cpuName\":\"AMD Ryzen 9 9950X3D\",\"cpuid\":\"00B40F40\",\"physicalCores\":2,\"ccds\":2,\"isX3d\":true,\"mbVendor\":\"ASUS\",\"effectiveMaxTempC\":90}," +
                    "\"cores\":{\"0\":{\"ccd\":0,\"cppcPerfRank\":1,\"discoveredFinalCo\":-30,\"userAdjustCo\":1,\"finalRecommendedCo\":-27}," +
                    "\"1\":{\"ccd\":1,\"cppcPerfRank\":2,\"finalRecommendedCo\":-1}}}";
                StateService.WriteTextAtomic(stateFile, sampleStateJson);
                UndervoltyState parsedState = StateService.LoadStateFile(stateFile);
                check(
                    parsedState.HasState &&
                    parsedState.UserSafetyAddCo == 2 &&
                    parsedState.PboEnvelope.Mode == "High_200W" &&
                    parsedState.Cores.Count == 2 &&
                    parsedState.Cores[0].DiscoveredFinalCo == -30 &&
                    parsedState.Cores[0].FinalRecommendedCo == -27 &&
                    parsedState.Cores[1].DiscoveredFinalCo == -1 &&
                    parsedState.Cores[1].FinalRecommendedCo == 0,
                    "json_state_roundtrip_and_backfill");

                string alertFile = Path.Combine(tempRoot, "post_crash_alert.json");
                string sampleAlertJson =
                    "{\"active\":true,\"acknowledged\":false,\"detectedUtc\":\"2026-12-11T04:00:00Z\",\"bootTimeUtc\":\"2026-12-11T03:59:00Z\"," +
                    "\"cpuName\":\"AMD Ryzen 9 9950X3D\",\"previousCoMap\":\"0:-30,1:-28\",\"previousSafetyAddCo\":0,\"recommendedSafetyAddCo\":2," +
                    "\"attributedCore\":1,\"hasWhea\":true,\"bugCheckCount\":1,\"unexpectedShutdownCount\":1,\"reason\":\"WHEA Event 18\"}";
                StateService.WriteTextAtomic(alertFile, sampleAlertJson);
                PostCrashAlert parsedAlert = StateService.LoadPostCrashAlert(alertFile);
                check(
                    parsedAlert.Exists &&
                    parsedAlert.Active &&
                    !parsedAlert.Acknowledged &&
                    parsedAlert.AttributedCore == 1 &&
                    parsedAlert.HasWhea &&
                    parsedAlert.RecommendedSafetyAddCo == 2,
                    "json_post_crash_alert_parse");

                // 2b. Auto-popup suppression after acknowledged Stay-at-Stock while POST_CRASH_HOLD persists
                AppSnapshot activeHoldSnap = new AppSnapshot
                {
                    CrashAlert = new PostCrashAlert { Exists = true, Active = true, Acknowledged = false },
                    BootGuard = new BootApplyGuard { Exists = true, Status = "POST_CRASH_HOLD" }
                };
                AppSnapshot ackHoldSnap = new AppSnapshot
                {
                    CrashAlert = new PostCrashAlert { Exists = true, Active = false, Acknowledged = true },
                    BootGuard = new BootApplyGuard { Exists = true, Status = "POST_CRASH_HOLD" }
                };
                AppSnapshot guardOnlySnap = new AppSnapshot
                {
                    CrashAlert = new PostCrashAlert { Exists = false },
                    BootGuard = new BootApplyGuard { Exists = true, Status = "TRIPPED" }
                };
                check(
                    StateService.ShouldAutoShowCrashDialog(activeHoldSnap) &&
                    !StateService.ShouldAutoShowCrashDialog(ackHoldSnap) &&
                    StateService.IsCrashHoldActive(ackHoldSnap) &&
                    StateService.ShouldAutoShowCrashDialog(guardOnlySnap),
                    "crash_alert_ack_suppression");

                // 3. StartupApproved\Run odd-byte decoder
                check(StateService.IsStartupApprovedEnabled(null), "startup_approved_null_enabled");
                check(StateService.IsStartupApprovedEnabled(new byte[0]), "startup_approved_empty_enabled");
                check(StateService.IsStartupApprovedEnabled(StateService.CreateEnabledStartupApprovedBytes()), "startup_approved_0x02_enabled");
                check(!StateService.IsStartupApprovedEnabled(new byte[] { 3, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 }), "startup_approved_0x03_disabled");
                check(StateService.IsStartupApprovedEnabled(new byte[] { 6, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 }), "startup_approved_0x06_enabled");
                check(!StateService.IsStartupApprovedEnabled(new byte[] { 7, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 }), "startup_approved_0x07_disabled");

                // 4. CPU mismatch detection (exact, WMI 16-hex suffix, name change, Game Mode subset, core increase)
                HardwareInfo savedHw = new HardwareInfo
                {
                    CpuName = "AMD Ryzen 9 9950X3D 16-Core Processor",
                    Cpuid = "00B40F40",
                    PhysicalCores = 16
                };
                CpuIdentity sameWmi = new CpuIdentity
                {
                    CpuName = "AMD Ryzen 9 9950X3D 16-Core Processor",
                    Cpuid = "178BFBFF00B40F40",
                    PhysicalCores = 16
                };
                CpuIdentity diffCpu = new CpuIdentity
                {
                    CpuName = "AMD Ryzen 5 8400F 6-Core Processor",
                    Cpuid = "178BFBFF00A70F80",
                    PhysicalCores = 6
                };
                CpuIdentity gameMode = new CpuIdentity
                {
                    CpuName = "AMD Ryzen 9 9950X3D 16-Core Processor",
                    Cpuid = "178BFBFF00B40F40",
                    PhysicalCores = 8
                };
                CpuIdentity moreCores = new CpuIdentity
                {
                    CpuName = "AMD Ryzen 9 9950X3D 16-Core Processor",
                    Cpuid = "178BFBFF00B40F40",
                    PhysicalCores = 24
                };
                check(StateService.CompareCpuIdentity(savedHw, sameWmi).Matches, "cpu_match_wmi_suffix");
                check(!StateService.CompareCpuIdentity(savedHw, diffCpu).Matches, "cpu_mismatch_detected");
                CpuMatchResult gmRes = StateService.CompareCpuIdentity(savedHw, gameMode);
                check(gmRes.Matches && gmRes.IsGameModeSubset, "cpu_gamemode_subset_allowed");
                check(!StateService.CompareCpuIdentity(savedHw, moreCores).Matches, "cpu_more_cores_rejected");

                // 5. QR Matrix encoder (V1-V6 ECC-L + 16-core BIOS cheat-sheet URL + GDI+ render)
                int[] offsets16 = new int[] { -28, -32, -30, -34, -29, -31, -33, -27, -24, -26, -28, -22, -25, -29, -27, -23 };
                string qrUrl = QrMatrix.BuildBiosCheatSheetUrl("ASUS", offsets16, 200, 90);
                bool[,] qr16 = QrMatrix.Encode(qrUrl);
                bool[,] qrShort = QrMatrix.Encode("https://undervolty.dev");
                bool[,] qrV6 = QrMatrix.Encode(new string('A', 120));
                check(
                    qrUrl.StartsWith("https://undervolty-api.undervolty.workers.dev/b?v=A&t=90&p=200&h=", StringComparison.Ordinal) &&
                    qr16.GetLength(0) >= 33 &&
                    qr16[0, 0] && qr16[6, 6] && !qr16[1, 1] &&
                    qrShort.GetLength(0) == 25 &&
                    qrV6.GetLength(0) == 41,
                    "qr_matrix_v1_to_v6_valid");

                using (Bitmap qrBmp = new Bitmap(180, 180))
                using (Graphics qg = Graphics.FromImage(qrBmp))
                {
                    QrMatrix.RenderToGraphics(qg, new Rectangle(0, 0, 180, 180), qr16, 2);
                    check(qrBmp.GetPixel(90, 90).A == 255, "qr_gdi_render");
                }

                // 6. GDI Icon creation + DestroyIcon leak discipline & multi-size ICO writer
                using (Icon warmup = DarkTheme.CreateBoltIcon(32, DarkTheme.AccentCyan, false))
                {
                    check(warmup.Width == 32 && warmup.Height == 32, "icon_create_warmup");
                }
                IntPtr procHandle = Process.GetCurrentProcess().Handle;
                uint gdiBefore = NativeMethods.GetGuiResources(procHandle, NativeMethods.GR_GDIOBJECTS);
                for (int i = 0; i < 20; i++)
                {
                    using (Icon ic = DarkTheme.CreateBoltIcon(32, i % 2 == 0 ? DarkTheme.AccentGreen : DarkTheme.AccentAmber, i % 2 == 1))
                    {
                        if (ic.Handle == IntPtr.Zero) throw new InvalidOperationException("Invalid icon handle.");
                    }
                }
                uint gdiAfter = NativeMethods.GetGuiResources(procHandle, NativeMethods.GR_GDIOBJECTS);
                gdiDelta = (int)gdiAfter - (int)gdiBefore;
                check(gdiDelta <= 2, "gdi_icon_destroyicon_no_leak");

                string icoPath = Path.Combine(tempRoot, "test.ico");
                DarkTheme.SaveMultiSizeIco(icoPath, DarkTheme.AccentCyan);
                byte[] icoBytes = File.ReadAllBytes(icoPath);
                check(icoBytes.Length > 2048 && icoBytes[0] == 0 && icoBytes[2] == 1 && icoBytes[4] == 5, "multisize_ico_writer");

                // 7. Offscreen MainForm layout render across all 3 tabs + paused timer check + CrashRecoveryDialog
                string emptyStateDir = Path.Combine(tempRoot, "empty_state");
                Directory.CreateDirectory(emptyStateDir);
                using (MainForm form = new MainForm(StateService.ResolveRepoRoot(), emptyStateDir, true, true))
                {
                    check(!form.IsRefreshTimerRunning(), "timer_paused_when_hidden");
                    for (int t = 0; t < 3; t++)
                    {
                        form.SelectTab(t);
                        using (Bitmap shot = form.RenderFullScreenshotBitmap())
                        {
                            Color corner = shot.GetPixel(4, 4);
                            int nonBgPixels = 0;
                            for (int y = 20; y < shot.Height; y += 18)
                            {
                                for (int x = 20; x < shot.Width; x += 24)
                                {
                                    Color p = shot.GetPixel(x, y);
                                    if (p.R > 40 || p.G > 50 || p.B > 70) nonBgPixels++;
                                }
                            }
                            check(
                                shot.Width == 1080 &&
                                shot.Height == 720 &&
                                corner.R < 30 && corner.G < 35 && corner.B < 50 &&
                                nonBgPixels > 20,
                                "offscreen_mainform_tab" + t.ToString(CultureInfo.InvariantCulture));
                        }
                    }
                }

                // Verify legacy last_logon_shown.txt DateTime tolerance match
                string logonDir = Path.Combine(tempRoot, "logon_test");
                Directory.CreateDirectory(logonDir);
                StateService.WriteTextAtomic(Path.Combine(logonDir, "last_logon_shown.txt"), "12/11/2026 04:33:53");
                UndervoltyState legacySt = new UndervoltyState
                {
                    HasState = true,
                    Status = "COMPLETED",
                    UpdatedUtc = "2026-12-11T04:33:53.5730544Z"
                };
                check(!StateService.ShouldOpenFinishedRunOnTrayBoot(logonDir, legacySt), "legacy_logon_shown_dedup");

                using (CrashRecoveryDialog dlg = new CrashRecoveryDialog(parsedAlert))
                {
                    dlg.CreateControl();
                    check(dlg.Controls.Count >= 6, "crash_recovery_dialog_construct");
                }

                // Verify install_manifest.json DataRoot separation & transient Downloads detection
                string instAppDir = Path.Combine(tempRoot, "installed_app");
                string instDataDir = Path.Combine(tempRoot, "installed_data");
                Directory.CreateDirectory(instAppDir);
                Directory.CreateDirectory(instDataDir);
                string manifestJson = string.Format(
                    CultureInfo.InvariantCulture,
                    "{{\"installMode\":\"installed\",\"version\":\"2.4.0\",\"appDir\":\"{0}\",\"dataDir\":\"{1}\"}}",
                    instAppDir.Replace("\\", "\\\\"),
                    instDataDir.Replace("\\", "\\\\"));
                StateService.WriteTextAtomic(Path.Combine(instAppDir, "install_manifest.json"), manifestJson);
                check(string.Equals(StateService.ResolveDataRoot(instAppDir), instDataDir, StringComparison.OrdinalIgnoreCase), "install_manifest_data_root");
                check(!StateService.IsTransientDownloadOrTempFolder(instAppDir), "installed_app_not_transient");

                // Verify relative dataDir ("..\..\Undervolty") used by per-user MSI install_manifest.json
                string msiSimApp = Path.Combine(Path.Combine(tempRoot, "LocalApp"), Path.Combine("Programs", "Undervolty"));
                string msiSimExpectedData = Path.Combine(Path.Combine(tempRoot, "LocalApp"), "Undervolty");
                Directory.CreateDirectory(msiSimApp);
                StateService.WriteTextAtomic(
                    Path.Combine(msiSimApp, "install_manifest.json"),
                    "{\"installMode\":\"msi-peruser\",\"version\":\"2.4.1\",\"dataDir\":\"..\\\\..\\\\Undervolty\"}");
                check(string.Equals(StateService.ResolveDataRoot(msiSimApp), msiSimExpectedData, StringComparison.OrdinalIgnoreCase), "install_manifest_relative_data_root");

                string tempUninstalledDir = Path.Combine(tempRoot, "extracted_uninstalled");
                Directory.CreateDirectory(tempUninstalledDir);
                check(StateService.IsTransientDownloadOrTempFolder(tempUninstalledDir), "temp_folder_detected_transient");
                Directory.CreateDirectory(Path.Combine(tempUninstalledDir, ".git"));
                check(!StateService.IsTransientDownloadOrTempFolder(tempUninstalledDir), "git_repo_not_transient");
            }
            catch (Exception ex)
            {
                failed.Add("unhandled_exception:" + ex.GetType().Name + ":" + ex.Message);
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

            NativeMethods.TrimWorkingSet();
            double wsMb = Math.Round(Process.GetCurrentProcess().WorkingSet64 / (1024.0 * 1024.0), 2);
            bool ok = (failed.Count == 0 && passed.Count > 0);
            Dictionary<string, object> result = new Dictionary<string, object>();
            result["ok"] = ok;
            result["testsPassed"] = passed.Count;
            result["testsFailed"] = failed.Count;
            result["workingSetMb"] = wsMb;
            result["gdiDelta"] = gdiDelta;
            result["checks"] = passed.ToArray();
            if (failed.Count > 0)
            {
                result["failures"] = failed.ToArray();
            }

            string json = StateService.CreateSerializer().Serialize(result);
            Console.WriteLine(json);
            return ok ? 0 : 1;
        }
    }
}
