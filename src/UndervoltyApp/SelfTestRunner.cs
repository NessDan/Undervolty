using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Drawing;
using System.Globalization;
using System.IO;
using System.IO.Pipes;
using System.Net;
using System.Net.Sockets;
using System.Security.Cryptography;
using System.Text;
using System.Threading;
using System.Web.Script.Serialization;
using System.Windows.Forms;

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
                check(StateService.ResolveEffectiveCo(5, 10, 0) == 15, "co_positive_eclk_not_truncated_at_10");
                check(StateService.ResolveEffectiveCo(20, 15, 0) == 30, "co_clamp_pos30");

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

                // 7. Offscreen MainForm layout render across all 4 tabs + paused timer check + CrashRecoveryDialog
                string emptyStateDir = Path.Combine(tempRoot, "empty_state");
                Directory.CreateDirectory(emptyStateDir);
                using (MainForm form = new MainForm(StateService.ResolveRepoRoot(), emptyStateDir, true, true))
                {
                    check(!form.IsRefreshTimerRunning(), "timer_paused_when_hidden");
                    for (int t = 0; t < 4; t++)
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

                    form.ApplyProfileVaultShowcaseForScreenshot();
                    using (Bitmap vaultShot = form.RenderFullScreenshotBitmap())
                    {
                        check(vaultShot.Width == 1080 && vaultShot.Height == 720, "offscreen_profile_vault_showcase");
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

                // 8. Deterministic CloudVaultHash mandatory test vectors & BoardId placeholder rejection
                const string expectedVaultHash = "e19963d9c0087aa4fedbcd0519e06e37e13c52f92fd2d0349cdf707074231c4c";
                string hWmi = StateService.ComputeCloudVaultHash("11223344-5566-7788-99aa-bbccddeeff00", "178BFBFF00A70F52", "  AMD Ryzen 5   8400F 6-Core Processor ");
                string hHex = StateService.ComputeCloudVaultHash("11223344-5566-7788-99aa-bbccddeeff00", "0x00A70F52", "  AMD Ryzen 5   8400F 6-Core Processor ");
                check(string.Equals(hWmi, expectedVaultHash, StringComparison.Ordinal), "cloud_vault_hash_vector_wmi16");
                check(string.Equals(hHex, expectedVaultHash, StringComparison.Ordinal), "cloud_vault_hash_vector_hex0x");
                check(
                    StateService.IsInvalidBoardId("") &&
                    StateService.IsInvalidBoardId("00000000-0000-0000-0000-000000000000") &&
                    StateService.IsInvalidBoardId("FFFFFFFF-FFFF-FFFF-FFFF-FFFFFFFFFFFF") &&
                    StateService.IsInvalidBoardId("03000200-0400-0500-0006-000700080009") &&
                    StateService.IsInvalidBoardId("Default string") &&
                    StateService.IsInvalidBoardId("To Be Filled By O.E.M.") &&
                    StateService.IsInvalidBoardId("None") &&
                    StateService.IsInvalidBoardId("Not Specified") &&
                    !StateService.IsInvalidBoardId("11223344-5566-7788-99AA-BBCCDDEEFF00"),
                    "cloud_vault_invalid_board_ids");

                // 9. Profile slug sanitization & path traversal defense
                string slug1 = StateService.SanitizeProfileSlug("BCLK2 105.5 — 5.22 GHz Max!");
                check(StateService.IsValidProfileSlug(slug1) && slug1 == "bclk2-105-5-5-22-ghz-max", "profile_slug_sanitize");
                string travErr;
                check(
                    !StateService.IsValidProfileSlug("../evil") &&
                    !StateService.IsValidProfileSlug("a\\b") &&
                    !StateService.DeleteSavedProfile(tempRoot, "../evil", out travErr),
                    "profile_slug_path_traversal_blocked");

                // 10. Local Profile Vault full lifecycle (save, load+corrupt skip, activate +2, CPU mismatch guard, export, import file/state/folder, delete)
                string vaultStateDir = Path.Combine(tempRoot, "vault_test", "state");
                string vaultProfilesDir = Path.Combine(tempRoot, "vault_test", "profiles");
                Directory.CreateDirectory(vaultStateDir);
                Directory.CreateDirectory(vaultProfilesDir);

                string richStateJson =
                    "{\"status\":\"COMPLETED\",\"profileName\":\"Overnight\",\"safetyBufferCo\":1,\"userSafetyAddCo\":0," +
                    "\"pboEnvelope\":{\"selectedName\":\"High_160W\",\"ppt\":160,\"tdc\":120,\"edc\":190,\"fmaxMhz\":5220}," +
                    "\"hardware\":{\"cpuName\":\"AMD Ryzen 5 8400F 6-Core Processor\",\"cpuid\":\"00A70F52\",\"physicalCores\":2,\"ccds\":1,\"isX3d\":false,\"mbVendor\":\"ASUS\",\"mbName\":\"ROG B650E\",\"effectiveMaxTempC\":92}," +
                    "\"finalBench\":{\"allCoreBench\":{\"totalScoreOpsPerSec\":36240.5,\"peakTempC\":64.8},\"ycruncherMulti\":{\"computeTimeSec\":5.712,\"peakTempC\":64.8}}," +
                    "\"siliconLottery\":{\"tier\":\"Diamond Silicon\",\"percentile\":95,\"topPercent\":5}," +
                    "\"cores\":{\"0\":{\"logicalCore\":0,\"physicalSlot\":0,\"ccd\":0,\"cppcPerfRank\":208,\"discoveredFinalCo\":-34,\"userAdjustCo\":0,\"finalRecommendedCo\":-34}," +
                    "\"1\":{\"logicalCore\":1,\"physicalSlot\":1,\"ccd\":0,\"cppcPerfRank\":208,\"discoveredFinalCo\":-1,\"userAdjustCo\":0,\"finalRecommendedCo\":-1}}}";
                StateService.WriteTextAtomic(Path.Combine(vaultStateDir, "state.json"), richStateJson);

                string pvErr;
                SavedProfileEntry savedProf = StateService.SaveCurrentAsNamedProfile(
                    vaultStateDir,
                    vaultProfilesDir,
                    "BCLK2 105.5 — 5.22 GHz Max",
                    "BCLK2 = 105.5 MHz, PBO +200",
                    105.5,
                    null,
                    out pvErr);
                check(
                    savedProf != null &&
                    savedProf.SchemaVersion == 1 &&
                    Math.Abs(savedProf.BclkMhz - 105.5) < 0.01 &&
                    savedProf.CoSummary == "0:-34,1:-1" &&
                    savedProf.SiliconVector == "0:0:208,0:1:208" &&
                    savedProf.AllCoreOpsPerSec.HasValue && Math.Abs(savedProf.AllCoreOpsPerSec.Value - 36240.5) < 0.1 &&
                    savedProf.PeakTempC.HasValue && Math.Abs(savedProf.PeakTempC.Value - 64.8) < 0.1 &&
                    savedProf.LotteryPercentile == 95,
                    "profile_vault_save_schema");

                // Write a corrupt JSON file beside valid profile to ensure LoadSavedProfiles skips it cleanly
                StateService.WriteTextAtomic(Path.Combine(vaultProfilesDir, "corrupt.json"), "{broken json!!!");
                CpuIdentity matchCpu8400 = new CpuIdentity { CpuName = "AMD Ryzen 5 8400F 6-Core Processor", Cpuid = "178BFBFF00A70F52", PhysicalCores = 2 };
                CpuIdentity wrongCpu9950 = new CpuIdentity { CpuName = "AMD Ryzen 9 9950X3D 16-Core Processor", Cpuid = "178BFBFF00B40F40", PhysicalCores = 16 };
                List<SavedProfileEntry> loadedProfs = StateService.LoadSavedProfiles(vaultProfilesDir, matchCpu8400);
                check(loadedProfs.Count == 1 && loadedProfs[0].MatchesLiveCpu, "profile_vault_load_and_corrupt_skip");

                // Activate with +2 safety margin on top of saved margin (verifies additive margin, -34 -> -32, -1 -> 0 clamping, and clearing stale crash hold!)
                StateService.WriteTextAtomic(Path.Combine(vaultStateDir, "boot_apply_guard.json"), "{\"status\":\"POST_CRASH_HOLD\",\"reason\":\"old\"}");
                StateService.WriteTextAtomic(Path.Combine(vaultStateDir, "post_crash_alert.json"), "{\"active\":true,\"acknowledged\":false,\"reason\":\"old\"}");
                bool actOk = StateService.ActivateSavedProfile(string.Empty, vaultStateDir, vaultProfilesDir, savedProf.Id, 2, false, matchCpu8400, false, out pvErr);
                UndervoltyState actState = StateService.LoadStateFile(Path.Combine(vaultStateDir, "state.json"));
                BootApplyGuard clearedGuard = StateService.LoadBootGuard(Path.Combine(vaultStateDir, "boot_apply_guard.json"));
                PostCrashAlert clearedAlert = StateService.LoadPostCrashAlert(Path.Combine(vaultStateDir, "post_crash_alert.json"));
                check(
                    actOk &&
                    actState.UserSafetyAddCo == 2 &&
                    actState.Cores.Count == 2 &&
                    actState.Cores[0].FinalRecommendedCo == -32 &&
                    actState.Cores[1].FinalRecommendedCo == 0 &&
                    string.Equals(clearedGuard.Status, "CLEAR", StringComparison.OrdinalIgnoreCase) &&
                    !clearedAlert.Active && clearedAlert.Acknowledged,
                    "profile_vault_activate_plus2");

                // Save active (+2) profile and activate again with +2 => additive (+4) preserved cleanly
                SavedProfileEntry savedMargin2 = StateService.SaveCurrentAsNamedProfile(vaultStateDir, vaultProfilesDir, "Margin Two Base", "Notes", 100.0, null, out pvErr);
                bool addOk = StateService.ActivateSavedProfile(string.Empty, vaultStateDir, vaultProfilesDir, savedMargin2.Id, 2, false, matchCpu8400, false, out pvErr);
                UndervoltyState addState = StateService.LoadStateFile(Path.Combine(vaultStateDir, "state.json"));
                check(addOk && addState.UserSafetyAddCo == 4 && addState.Cores[0].FinalRecommendedCo == -30, "profile_vault_activate_additive_margin");
                StateService.DeleteSavedProfile(vaultProfilesDir, savedMargin2.Id, out pvErr);

                // Activate with wrong CPU must be blocked
                bool mismatchAct = StateService.ActivateSavedProfile(string.Empty, vaultStateDir, vaultProfilesDir, savedProf.Id, 0, false, wrongCpu9950, false, out pvErr);
                check(!mismatchAct && !string.IsNullOrEmpty(pvErr), "profile_vault_activate_cpu_mismatch_blocked");

                // Export .uvprofile.json + Import from .uvprofile.json, raw state.json, and portable folder
                string exportPath = Path.Combine(tempRoot, "exported.uvprofile.json");
                bool expOk = StateService.ExportSavedProfile(vaultProfilesDir, savedProf.Id, exportPath, out pvErr);
                string importVaultDir = Path.Combine(tempRoot, "import_vault");
                Directory.CreateDirectory(importVaultDir);
                SavedProfileEntry imp1 = StateService.ImportProfileFromFileOrFolder(exportPath, importVaultDir, "From Export File", out pvErr);
                SavedProfileEntry imp2 = StateService.ImportProfileFromFileOrFolder(Path.Combine(vaultStateDir, "state.json"), importVaultDir, "From Raw State", out pvErr);
                SavedProfileEntry imp3 = StateService.ImportProfileFromFileOrFolder(Path.Combine(tempRoot, "vault_test"), importVaultDir, "From Portable Folder", out pvErr);
                check(expOk && imp1 != null && imp2 != null && imp3 != null, "profile_vault_export_and_import_all_formats");

                bool delOk = StateService.DeleteSavedProfile(vaultProfilesDir, savedProf.Id, out pvErr);
                check(delOk && !File.Exists(savedProf.FilePath), "profile_vault_delete");

                // 11. Telemetry Consent, Cloud PII Stripping, Save Payload Contract & Cloud Restore Reconstruction
                TelemetryConsentInfo defConsent = StateService.LoadTelemetryConsent(vaultStateDir);
                StateService.SaveTelemetryConsent(vaultStateDir, true, "SelfTest");
                TelemetryConsentInfo savedConsent = StateService.LoadTelemetryConsent(vaultStateDir);
                check(!defConsent.OptedIn && savedConsent.HasDecision && savedConsent.OptedIn, "telemetry_consent_roundtrip");

                string redacted = StateService.StripLocalPathsForCloud("MAG B650 TOMAHAWK 5.22 GHz Max from C:\\Users\\Alice\\Undervolty, D:/Temp/run, \\\\srv\\share\\f, and /home/alice/test");
                check(
                    redacted.IndexOf("MAG B650 TOMAHAWK 5.22 GHz Max", StringComparison.Ordinal) >= 0 &&
                    redacted.IndexOf("C:\\Users", StringComparison.OrdinalIgnoreCase) < 0 &&
                    redacted.IndexOf("D:/Temp", StringComparison.OrdinalIgnoreCase) < 0 &&
                    redacted.IndexOf("\\\\srv\\share", StringComparison.OrdinalIgnoreCase) < 0 &&
                    redacted.IndexOf("/home/", StringComparison.OrdinalIgnoreCase) < 0,
                    "cloud_pii_path_stripping");

                // Verify userAdjustCo = +14 is preserved (not clipped at +10) in Cloud Vault payload
                Dictionary<string, object> c0raw = StateService.GetDict(StateService.GetDict(savedProf.RawState, "cores"), "0") as Dictionary<string, object>;
                if (c0raw != null) c0raw["userAdjustCo"] = 14;
                Dictionary<string, object> cloudSavePl = StateService.BuildCloudVaultSavePayload(savedProf, expectedVaultHash);
                object[] plCores = cloudSavePl["cores"] as object[];
                IDictionary<string, object> plCore0 = (plCores != null && plCores.Length > 0) ? plCores[0] as IDictionary<string, object> : null;
                check(
                    StateService.GetString(cloudSavePl, "vaultHash", string.Empty) == expectedVaultHash &&
                    StateService.GetString(cloudSavePl, "profileSlug", string.Empty) == savedProf.Id &&
                    plCore0 != null && StateService.GetInt(plCore0, "userAdjustCo", 0) == 14,
                    "cloud_vault_save_payload_contract");

                // Verify ClearLocalCloudSyncTimestampsForLiveCpu clears only matching-CPU profiles
                string clearDir = Path.Combine(tempRoot, "clear_sync_test");
                Directory.CreateDirectory(clearDir);
                StateService.WriteTextAtomic(Path.Combine(clearDir, "p1.json"), "{\"id\":\"p1\",\"name\":\"P1\",\"cpuName\":\"AMD Ryzen 5 8400F 6-Core Processor\",\"cpuid\":\"00A70F52\",\"physicalCores\":2,\"cloudSyncedUtc\":\"2026-12-12T00:00:00Z\"}");
                StateService.WriteTextAtomic(Path.Combine(clearDir, "p2.json"), "{\"id\":\"p2\",\"name\":\"P2\",\"cpuName\":\"AMD Ryzen 9 9950X3D 16-Core Processor\",\"cpuid\":\"00B40F40\",\"physicalCores\":16,\"cloudSyncedUtc\":\"2026-12-12T00:00:00Z\"}");
                StateService.ClearLocalCloudSyncTimestampsForLiveCpu(clearDir, matchCpu8400);
                List<SavedProfileEntry> afterClear = StateService.LoadSavedProfiles(clearDir, matchCpu8400);
                bool p1Cleared = false, p2Kept = false;
                for (int i = 0; i < afterClear.Count; i++)
                {
                    if (afterClear[i].Id == "p1") p1Cleared = string.IsNullOrEmpty(afterClear[i].CloudSyncedUtc);
                    if (afterClear[i].Id == "p2") p2Kept = !string.IsNullOrEmpty(afterClear[i].CloudSyncedUtc);
                }
                check(p1Cleared && p2Kept, "cloud_delete_clears_matching_cpu_sync_stamp_only");

                // Simulate Cloudflare lookup JSON -> parse -> RestoreCloudVaultProfile (+2 Safe)
                string simulatedLookupItem =
                    "{\"profileSlug\":\"bclk2-105-5-cloud\",\"profileLabel\":\"BCLK2 105.5 — Cloud\",\"notes\":\"BCLK2=105.5\",\"bclkMhz\":105.5," +
                    "\"tuningProfile\":\"Overnight\",\"cpuName\":\"AMD Ryzen 5 8400F 6-Core Processor\",\"cpuid\":\"00A70F52\",\"physicalCores\":2,\"ccds\":1,\"isX3d\":false," +
                    "\"avgFinalCo\":-35.0,\"coSummary\":\"0:-36,1:-34\",\"pboMode\":\"High_160W\",\"allCoreOpsPerSec\":36240,\"peakTempC\":64.8," +
                    "\"lotteryTier\":\"Diamond Silicon\",\"lotteryPercentile\":95,\"updatedUtc\":\"2026-12-12T08:00:00Z\"," +
                    "\"payload\":{\"mbVendor\":\"ASUS\",\"mbName\":\"ROG B650E\",\"effectiveMaxTempC\":92,\"userSafetyAddCo\":0,\"safetyBufferCo\":1," +
                    "\"cores\":[{\"logicalCore\":0,\"physicalSlot\":0,\"ccd\":0,\"cppcPerfRank\":208,\"discoveredFinalCo\":-36,\"userAdjustCo\":0,\"finalRecommendedCo\":-36}," +
                    "{\"logicalCore\":1,\"physicalSlot\":1,\"ccd\":0,\"cppcPerfRank\":208,\"discoveredFinalCo\":-34,\"userAdjustCo\":0,\"finalRecommendedCo\":-34}]}}";
                CloudVaultProfile parsedCloudProf = StateService.ParseCloudVaultProfile(StateService.ParseJsonObject(simulatedLookupItem));
                string restoreStateDir = Path.Combine(tempRoot, "restore_test", "state");
                string restoreProfilesDir = Path.Combine(tempRoot, "restore_test", "profiles");
                Directory.CreateDirectory(restoreStateDir);
                Directory.CreateDirectory(restoreProfilesDir);
                SavedProfileEntry restoredProf = StateService.RestoreCloudVaultProfile(parsedCloudProf, string.Empty, restoreStateDir, restoreProfilesDir, true, 2, matchCpu8400, false, out pvErr);
                UndervoltyState restoredState = StateService.LoadStateFile(Path.Combine(restoreStateDir, "state.json"));
                check(
                    restoredProf != null &&
                    string.IsNullOrEmpty(pvErr) &&
                    restoredState.HasState &&
                    restoredState.UserSafetyAddCo == 2 &&
                    restoredState.Cores.Count == 2 &&
                    restoredState.Cores[0].FinalRecommendedCo == -34 &&
                    restoredState.Cores[1].FinalRecommendedCo == -32,
                    "cloud_vault_restore_reconstruct");

                // 12. Dark Profile Dialogs construct & dispose cleanly
                using (SaveProfileDialog spDlg = new SaveProfileDialog("Test Profile", 105.5, "Notes", false))
                using (ImportSourceDialog impDlg = new ImportSourceDialog(new List<PortableFolderCandidate>()))
                {
                    spDlg.CreateControl();
                    impDlg.CreateControl();
                    check(spDlg.Controls.Count >= 6 && impDlg.Controls.Count >= 4, "profile_dialogs_construct");
                }

                // 13. Tune & Deepen Phone Live Monitor LAN QR URL & Tab 1 Render
                check(
                    string.Equals(StateService.BuildLanDashboardUrl("192.168.1.66", 8484), "http://192.168.1.66:8484", StringComparison.Ordinal) &&
                    string.Equals(StateService.BuildLanDashboardUrl("  ", 8484), string.Empty, StringComparison.Ordinal) &&
                    string.Equals(StateService.BuildLanDashboardUrl(null, 8484), string.Empty, StringComparison.Ordinal),
                    "lan_dashboard_url_builder");

                bool[,] lanQrMod = QrMatrix.Encode("http://192.168.1.66:8484");
                check(lanQrMod != null && lanQrMod.GetLength(0) == 25 && lanQrMod.GetLength(1) == 25, "lan_dashboard_qr_v2_matrix");

                using (MainForm tab1Form = new MainForm(tempRoot, Path.Combine(tempRoot, "empty_tab1_state"), true, true))
                {
                    tab1Form.SelectTab(1);
                    using (Bitmap tab1Bmp = tab1Form.RenderFullScreenshotBitmap())
                    {
                        check(tab1Form.HasLanQrMatrix && tab1Bmp != null && tab1Bmp.Width >= 1040 && tab1Bmp.Height >= 680, "tab1_phone_monitor_qr_renders");
                    }

                    // 14. Tab 1 Run A/B Bench replaces pre-run Cinebench toggle and stays enabled on showcase across profile switches
                    tab1Form.SelectTuneProfileByKey("Standard");
                    bool abTextOk = string.Equals(tab1Form.RunAbBenchButtonText, "Run A/B Bench", StringComparison.Ordinal);
                    bool abOnStandard = tab1Form.IsRunAbBenchEnabled;
                    tab1Form.SelectTuneProfileByKey("Overnight");
                    bool abOnOvernight = tab1Form.IsRunAbBenchEnabled;
                    tab1Form.SelectTuneProfileByKey("Express");
                    bool abOnExpress = tab1Form.IsRunAbBenchEnabled;
                    check(abTextOk && abOnStandard && abOnOvernight && abOnExpress, "tab1_ab_bench_replaces_cinebench_toggle");
                }

                // 15. ABORTED_ERROR state matching live CPU defaults to Resume Interrupted Run mode and disables Run A/B Bench
                CpuIdentity liveCpuNow = StateService.GetLiveCpuIdentity();
                string errStateDir = Path.Combine(tempRoot, "aborted_err_resume");
                Directory.CreateDirectory(errStateDir);
                string escapedCpu = (liveCpuNow.CpuName ?? "AMD Ryzen 5 8400F 6-Core Processor").Replace("\\", "\\\\").Replace("\"", "\\\"");
                string errStateJson = string.Format(
                    CultureInfo.InvariantCulture,
                    "{{\"status\":\"ABORTED_ERROR\",\"profileName\":\"Overnight\",\"currentPhase\":\"Phase2_BinarySearch\",\"hardware\":{{\"cpuName\":\"{0}\",\"cpuid\":\"{1}\",\"physicalCores\":{2},\"ccds\":1,\"isX3d\":false}},\"progress\":{{\"percentComplete\":1.2,\"activeStageLabel\":\"Phase 2: Core 0 Binary Search (CO=-5)\"}},\"cores\":{{\"0\":{{\"logicalCore\":0,\"physicalSlot\":0,\"ccd\":0,\"cppcPerfRank\":208,\"finalRecommendedCo\":0}}}}}}",
                    escapedCpu,
                    liveCpuNow.Cpuid ?? string.Empty,
                    liveCpuNow.PhysicalCores > 0 ? liveCpuNow.PhysicalCores : 6);
                File.WriteAllText(Path.Combine(errStateDir, "state.json"), errStateJson, Encoding.UTF8);
                using (MainForm resumeForm = new MainForm(tempRoot, errStateDir, false, true))
                {
                    check(resumeForm.IsResumeInterruptedSelected && !resumeForm.IsRunAbBenchEnabled, "interrupted_aborted_error_defaults_to_resume_mode");
                }

                // 16. Tray menu Exit item is bright primary (never muted grey), Reset Windows is enabled, and Startup Auto-Apply is gated before a tune finishes
                string emptyTrayStateDir = Path.Combine(tempRoot, "empty_tray_state");
                Directory.CreateDirectory(emptyTrayStateDir);
                using (TrayManager tm = new TrayManager(tempRoot, emptyTrayStateDir, true, false))
                {
                    check(
                        tm.IsExitItemEnabled &&
                        tm.ExitItemForeColor == DarkTheme.TextPrimary &&
                        !tm.IsStartupToggleEnabled &&
                        tm.StartupToggleText.IndexOf("Finish a Tune First", StringComparison.OrdinalIgnoreCase) >= 0 &&
                        tm.IsResetWindowsItemEnabled,
                        "tray_menu_exit_bright_and_startup_gated");
                }

                // 17. Tab 0 Apply on Startup switch is gated OFF before completion, and Reset to Stock... is always enabled
                using (MainForm emptyForm = new MainForm(tempRoot, emptyTrayStateDir, false, true))
                {
                    Control resetBtn = FindChildByText(emptyForm, "Reset to Stock...");
                    check(
                        !emptyForm.IsStartupButtonEnabled &&
                        string.Equals(emptyForm.StartupButtonText, "Apply on Startup", StringComparison.Ordinal) &&
                        !emptyForm.IsStartupSwitchOn &&
                        emptyForm.IsResetWindowsButtonEnabled &&
                        resetBtn != null &&
                        emptyForm.FooterStatusText.IndexOf("Complete a tune first", StringComparison.OrdinalIgnoreCase) >= 0,
                        "tab0_startup_gated_and_reset_windows_enabled");
                }

                // 18. Closing console window (console_closed_by_user.json) marks stale RUNNING state as PAUSED so Resume Interrupted Run activates cleanly
                string closedStateDir = Path.Combine(tempRoot, "closed_console_state");
                Directory.CreateDirectory(closedStateDir);
                string runningStateJson = string.Format(
                    CultureInfo.InvariantCulture,
                    "{{\"status\":\"RUNNING\",\"profileName\":\"Standard\",\"currentPhase\":\"Phase2_BinarySearch\",\"hardware\":{{\"cpuName\":\"{0}\",\"cpuid\":\"{1}\",\"physicalCores\":{2},\"ccds\":1,\"isX3d\":false}},\"progress\":{{\"percentComplete\":10.0,\"activeStageLabel\":\"Phase 2: Core 0\"}}}}",
                    escapedCpu,
                    liveCpuNow.Cpuid ?? string.Empty,
                    liveCpuNow.PhysicalCores > 0 ? liveCpuNow.PhysicalCores : 6);
                File.WriteAllText(Path.Combine(closedStateDir, "state.json"), runningStateJson, Encoding.UTF8);
                File.WriteAllText(Path.Combine(closedStateDir, "console_closed_by_user.json"), "{\"closedUtc\":\"2026-12-12T20:00:00Z\",\"ctrlType\":2}", Encoding.UTF8);
                AppSnapshot closedSnap = StateService.LoadSnapshot(tempRoot, closedStateDir, false);
                check(
                    closedSnap != null &&
                    !closedSnap.IsRunActive &&
                    string.Equals(closedSnap.State.Status, "PAUSED", StringComparison.OrdinalIgnoreCase),
                    "console_close_marker_marks_running_as_paused");

                // 19. Live BCLK ratio math & spread-spectrum normalization
                check(
                    Math.Abs(StateService.ComputeEffectiveBclkMhz(4431.0, 4200.0) - 105.5) < 0.001 &&
                    Math.Abs(StateService.ComputeEffectiveBclkMhz(4192.0, 4200.0) - 100.0) < 0.001 &&
                    Math.Abs(StateService.ComputeEffectiveBclkMhz(0.0, 4200.0) - 100.0) < 0.001,
                    "bclk_effective_ratio_and_normalization");

                // 20. ABORTED_BASELINE_UNSTABLE safety: Aborted health state, NO roughLimit fallback, HasApplyScript=false,
                //     SaveCurrentAsNamedProfile & ActivateSavedProfile reject aborted states, and MainForm disables Apply/Save + shows banner
                string abortedRoot = Path.Combine(tempRoot, "aborted_safety_root");
                string abortedStateDir = Path.Combine(abortedRoot, "state");
                string abortedReportsDir = Path.Combine(abortedRoot, "reports");
                string abortedProfilesDir = Path.Combine(abortedRoot, "profiles");
                Directory.CreateDirectory(abortedStateDir);
                Directory.CreateDirectory(abortedReportsDir);
                Directory.CreateDirectory(abortedProfilesDir);
                // Plant a stale Apply-FinalOverclock.ps1 from an older run to prove Undervolty ignores it while ABORTED
                File.WriteAllText(Path.Combine(abortedReportsDir, "Apply-FinalOverclock.ps1"), "# STALE -36 SCRIPT", Encoding.UTF8);
                int hostCoresAbort = liveCpuNow.PhysicalCores > 0 ? liveCpuNow.PhysicalCores : 6;
                StringBuilder abortCoresJson = new StringBuilder();
                abortCoresJson.Append("{");
                for (int ci = 0; ci < hostCoresAbort; ci++)
                {
                    if (ci > 0) abortCoresJson.Append(",");
                    abortCoresJson.AppendFormat(
                        CultureInfo.InvariantCulture,
                        "\"{0}\":{{\"logicalCore\":{0},\"physicalSlot\":{0},\"ccd\":0,\"cppcPerfRank\":208,\"roughLimit\":-8,\"perfKnee\":-8,\"deepCandidate\":5,\"deepIsolatedLimit\":null,\"combinedLimit\":null,\"finalRecommendedCo\":null}}",
                        ci);
                }
                abortCoresJson.Append("}");
                string abortedStateJson = string.Format(
                    CultureInfo.InvariantCulture,
                    "{{\"status\":\"ABORTED_BASELINE_UNSTABLE\",\"abortCategory\":\"ECLK_FREQUENCY_CEILING\",\"abortReason\":\"Core 0 hit CO=+5 at 5222 MHz\",\"profileName\":\"Overnight\",\"currentPhase\":\"Phase4_DeepIsolated\",\"bclkMhz\":105.5,\"hardware\":{{\"cpuName\":\"{0}\",\"cpuid\":\"{1}\",\"physicalCores\":{2},\"ccds\":1,\"isX3d\":false,\"coMax\":5,\"bclkMhz\":105.5,\"truePeakFmaxMhz\":5222}},\"cores\":{3}}}",
                    escapedCpu,
                    liveCpuNow.Cpuid ?? string.Empty,
                    hostCoresAbort,
                    abortCoresJson.ToString());
                File.WriteAllText(Path.Combine(abortedStateDir, "state.json"), abortedStateJson, Encoding.UTF8);
                AppSnapshot abortedSnap = StateService.LoadSnapshot(abortedRoot, abortedStateDir, false);
                string saveAbortErr;
                SavedProfileEntry abortSaved = StateService.SaveCurrentAsNamedProfile(abortedStateDir, abortedProfilesDir, "Bad Abort", "", 105.5, null, out saveAbortErr);
                // Also test ActivateSavedProfile rejecting a manually crafted aborted profile file
                string badProfJson = "{\"schemaVersion\":1,\"id\":\"bad-abort\",\"name\":\"Bad Abort\",\"bclkMhz\":105.5,\"cpuName\":\"" + escapedCpu + "\",\"cpuid\":\"" + (liveCpuNow.Cpuid ?? string.Empty) + "\",\"physicalCores\":" + hostCoresAbort.ToString(CultureInfo.InvariantCulture) + ",\"state\":" + abortedStateJson + "}";
                File.WriteAllText(Path.Combine(abortedProfilesDir, "bad-abort.json"), badProfJson, Encoding.UTF8);
                string actAbortErr;
                bool actAbortOk = StateService.ActivateSavedProfile(abortedRoot, abortedStateDir, abortedProfilesDir, "bad-abort", 0, true, liveCpuNow, false, out actAbortErr);
                bool formAbortSafe = false;
                using (MainForm abortedForm = new MainForm(abortedRoot, abortedStateDir, false, true))
                {
                    formAbortSafe = abortedForm.IsAbortedBannerVisible &&
                        !abortedForm.IsApplyCurveEnabled &&
                        !abortedForm.IsQuickSaveProfileEnabled &&
                        !abortedForm.IsVaultSaveCurrentEnabled;
                }
                check(
                    abortedSnap != null &&
                    abortedSnap.HealthState == TrayHealthState.Aborted &&
                    !abortedSnap.HasApplyScript &&
                    abortedSnap.State.Cores.Count == hostCoresAbort &&
                    !abortedSnap.State.Cores[0].HasVerifiedCo &&
                    abortedSnap.State.Cores[0].FinalRecommendedCo == 0 &&
                    string.IsNullOrEmpty(abortedSnap.State.CoSummary) &&
                    abortSaved == null &&
                    !string.IsNullOrEmpty(saveAbortErr) &&
                    !actAbortOk &&
                    !string.IsNullOrEmpty(actAbortErr) &&
                    formAbortSafe,
                    "aborted_state_safety_blocks_roughlimit_stale_apply_and_save");

                // 21. IPC --tab OPEN command formatting, parsing, AND real NamedPipe roundtrip
                int parsedTab0, parsedTab1, parsedTabClamped;
                bool pOpen = Program.TryParseIpcOpenCommand("OPEN", out parsedTab0);
                bool pOpen1 = Program.TryParseIpcOpenCommand("OPEN:1", out parsedTab1);
                bool pOpenClamp = Program.TryParseIpcOpenCommand("OPEN:99", out parsedTabClamped);
                string testPipe = "UndervoltySelfTestPipe_" + Guid.NewGuid().ToString("N");
                int receivedPipeTab = -99;
                bool receivedPipeOk = false;
                ManualResetEvent pipeReady = new ManualResetEvent(false);
                ManualResetEvent pipeDone = new ManualResetEvent(false);
                Thread srvThread = new Thread(delegate()
                {
                    try
                    {
                        using (NamedPipeServerStream srv = new NamedPipeServerStream(testPipe, PipeDirection.In, 1))
                        {
                            pipeReady.Set();
                            srv.WaitForConnection();
                            using (StreamReader srPipe = new StreamReader(srv, Encoding.UTF8))
                            {
                                string line = (srPipe.ReadLine() ?? string.Empty).Trim();
                                receivedPipeOk = Program.TryParseIpcOpenCommand(line, out receivedPipeTab);
                            }
                        }
                    }
                    catch
                    {
                        pipeReady.Set();
                    }
                    finally
                    {
                        pipeDone.Set();
                    }
                });
                srvThread.IsBackground = true;
                srvThread.Start();
                pipeReady.WaitOne(2000);
                Program.SignalExistingInstance(testPipe, 1);
                bool pipeJoined = pipeDone.WaitOne(3000);
                pipeReady.Dispose();
                pipeDone.Dispose();
                check(
                    Program.FormatIpcOpenCommand(-1) == "OPEN" &&
                    Program.FormatIpcOpenCommand(1) == "OPEN:1" &&
                    pOpen && parsedTab0 == -1 &&
                    pOpen1 && parsedTab1 == 1 &&
                    pOpenClamp && parsedTabClamped == 3 &&
                    pipeJoined && receivedPipeOk && receivedPipeTab == 1,
                    "ipc_open_tab_command_parsing_and_named_pipe_roundtrip");

                // 22. Cloud Vault positive eCLK CO (+15/+18) roundtrip without +10/+15 truncation + hw.bclkMhz/coMax preservation
                Dictionary<string, object> eclkRawCores = new Dictionary<string, object>();
                Dictionary<string, object> ec0 = new Dictionary<string, object>();
                ec0["logicalCore"] = 0; ec0["physicalSlot"] = 0; ec0["ccd"] = 0; ec0["cppcPerfRank"] = 208;
                ec0["discoveredFinalCo"] = 15; ec0["userAdjustCo"] = 3; ec0["finalRecommendedCo"] = 18;
                eclkRawCores["0"] = ec0;
                Dictionary<string, object> ec1 = new Dictionary<string, object>();
                ec1["logicalCore"] = 1; ec1["physicalSlot"] = 1; ec1["ccd"] = 0; ec1["cppcPerfRank"] = 196;
                ec1["discoveredFinalCo"] = 14; ec1["userAdjustCo"] = 0; ec1["finalRecommendedCo"] = 14;
                eclkRawCores["1"] = ec1;
                Dictionary<string, object> eclkRawState = new Dictionary<string, object>();
                eclkRawState["status"] = "COMPLETED";
                eclkRawState["safetyBufferCo"] = 1;
                eclkRawState["userSafetyAddCo"] = 0;
                eclkRawState["bclkMhz"] = 105.5;
                eclkRawState["cores"] = eclkRawCores;
                SavedProfileEntry eclkProf = new SavedProfileEntry();
                eclkProf.Id = "eclk-105-pos";
                eclkProf.Name = "BCLK2 105.5 Positive";
                eclkProf.BclkMhz = 105.5;
                eclkProf.CpuName = "AMD Ryzen 5 8400F";
                eclkProf.Cpuid = "0x00A70F52";
                eclkProf.PhysicalCores = 2;
                eclkProf.Ccds = 1;
                eclkProf.AvgCo = 16.0;
                eclkProf.CoSummary = "0:18,1:14";
                eclkProf.RawState = eclkRawState;
                Dictionary<string, object> eclkCloudPayload = StateService.BuildCloudVaultSavePayload(eclkProf, new string('a', 64));
                object[] eclkPayloadCores = eclkCloudPayload.ContainsKey("cores") ? eclkCloudPayload["cores"] as object[] : null;
                IDictionary<string, object> eclkC0 = (eclkPayloadCores != null && eclkPayloadCores.Length > 0) ? eclkPayloadCores[0] as IDictionary<string, object> : null;
                CloudVaultProfile eclkRestInput = new CloudVaultProfile();
                eclkRestInput.ProfileSlug = "eclk-105-pos";
                eclkRestInput.ProfileLabel = "BCLK2 105.5 Positive";
                eclkRestInput.BclkMhz = 105.5;
                eclkRestInput.CpuName = "AMD Ryzen 5 8400F";
                eclkRestInput.Cpuid = "0x00A70F52";
                eclkRestInput.PhysicalCores = 2;
                eclkRestInput.Ccds = 1;
                eclkRestInput.Payload = eclkCloudPayload;
                Dictionary<string, object> eclkRestState = StateService.ReconstructStateFromCloudVaultProfile(eclkRestInput);
                IDictionary<string, object> eclkRestHw = eclkRestState["hardware"] as IDictionary<string, object>;
                string eclkQrUrl = QrMatrix.BuildBiosCheatSheetUrl("ASUS", new int[] { 25, -10 }, 105, 92);
                check(
                    eclkC0 != null &&
                    Convert.ToInt32(eclkC0["discoveredFinalCo"], CultureInfo.InvariantCulture) == 15 &&
                    Convert.ToInt32(eclkC0["finalRecommendedCo"], CultureInfo.InvariantCulture) == 18 &&
                    Math.Abs(Convert.ToDouble(eclkCloudPayload["avgFinalCo"], CultureInfo.InvariantCulture) - 16.0) < 0.01 &&
                    eclkRestHw != null &&
                    Math.Abs(Convert.ToDouble(eclkRestHw["bclkMhz"], CultureInfo.InvariantCulture) - 105.5) < 0.01 &&
                    Convert.ToInt32(eclkRestHw["coMax"], CultureInfo.InvariantCulture) >= 18 &&
                    eclkQrUrl.IndexOf("h=9976", StringComparison.OrdinalIgnoreCase) >= 0,
                    "cloud_vault_and_qr_positive_eclk_co_roundtrip_no_pos10_clamp");

                // 23. Health state distinguishes PAUSED+USER_LOGGED_IN and BCLK_DRIFT_HOLD from READY/ACTIVE
                string pausedRoot = Path.Combine(tempRoot, "paused_health_root");
                string pausedStateDir = Path.Combine(pausedRoot, "state");
                Directory.CreateDirectory(pausedStateDir);
                File.WriteAllText(
                    Path.Combine(pausedStateDir, "state.json"),
                    string.Format(
                        CultureInfo.InvariantCulture,
                        "{{\"status\":\"PAUSED\",\"pauseReason\":\"USER_LOGGED_IN\",\"profileName\":\"Overnight\",\"currentPhase\":\"Phase4_DeepIsolated\",\"hardware\":{{\"cpuName\":\"{0}\",\"cpuid\":\"{1}\",\"physicalCores\":{2},\"ccds\":1,\"isX3d\":false,\"coMax\":15,\"bclkMhz\":105.5}},\"cores\":{3}}}",
                        escapedCpu,
                        liveCpuNow.Cpuid ?? string.Empty,
                        hostCoresAbort,
                        abortCoresJson.ToString()),
                    Encoding.UTF8);
                AppSnapshot pausedSnap = StateService.LoadSnapshot(pausedRoot, pausedStateDir, false);

                string bclkHoldRoot = Path.Combine(tempRoot, "bclk_hold_root");
                string bclkHoldStateDir = Path.Combine(bclkHoldRoot, "state");
                Directory.CreateDirectory(bclkHoldStateDir);
                File.WriteAllText(
                    Path.Combine(bclkHoldStateDir, "state.json"),
                    string.Format(
                        CultureInfo.InvariantCulture,
                        "{{\"status\":\"COMPLETED\",\"profileName\":\"Overnight\",\"hardware\":{{\"cpuName\":\"{0}\",\"cpuid\":\"{1}\",\"physicalCores\":{2},\"ccds\":1,\"isX3d\":false,\"coMax\":5,\"bclkMhz\":100.0}},\"cores\":{{\"0\":{{\"logicalCore\":0,\"physicalSlot\":0,\"ccd\":0,\"cppcPerfRank\":208,\"discoveredFinalCo\":-36,\"finalRecommendedCo\":-36}}}}}}",
                        escapedCpu,
                        liveCpuNow.Cpuid ?? string.Empty,
                        hostCoresAbort),
                    Encoding.UTF8);
                File.WriteAllText(
                    Path.Combine(bclkHoldStateDir, "boot_auto_apply.json"),
                    "{\"installed\":true,\"status\":\"ACTIVE\",\"lastGuardStatus\":\"BCLK_DRIFT_HOLD\",\"bclkMhz\":100.0}",
                    Encoding.UTF8);
                AppSnapshot bclkHoldSnap = StateService.LoadSnapshot(bclkHoldRoot, bclkHoldStateDir, false);
                check(
                    pausedSnap != null &&
                    pausedSnap.HealthState == TrayHealthState.PausedAtStock &&
                    string.Equals(pausedSnap.HealthBadgeText, "PAUSED ON LOGON", StringComparison.Ordinal) &&
                    bclkHoldSnap != null &&
                    bclkHoldSnap.HealthState == TrayHealthState.PausedAtStock &&
                    bclkHoldSnap.HealthBadgeText.IndexOf("BCLK DRIFT", StringComparison.OrdinalIgnoreCase) >= 0,
                    "health_state_paused_on_logon_and_bclk_drift_hold");

                // 24. v2.6.0 IsRapidCooldownStage & ResolveDisplayStageLabel (heartbeat precedence over stale state.json)
                AppSnapshot hbCooldownSnap = new AppSnapshot();
                hbCooldownSnap.IsRunActive = true;
                hbCooldownSnap.ActiveRunProfile = "Overnight";
                hbCooldownSnap.ActiveRunStage = "Rapid-crash cooldown (75s left) — CO=0 safe";
                hbCooldownSnap.State.HasState = true;
                hbCooldownSnap.State.Status = "RUNNING";
                hbCooldownSnap.State.ProfileName = "Overnight";
                hbCooldownSnap.State.Progress.PercentComplete = 18.0;
                hbCooldownSnap.State.Progress.ActiveStageLabel = "Phase 2: Core 0 Binary Search (CO=-10)";

                AppSnapshot hbKagariSnap = new AppSnapshot();
                hbKagariSnap.IsRunActive = true;
                hbKagariSnap.ActiveRunProfile = "Standard";
                hbKagariSnap.ActiveRunStage = "Phase2_BinarySearch - yCruncher-Kagari(VT3,BBP,N63)";
                hbKagariSnap.State.HasState = true;
                hbKagariSnap.State.Status = "RUNNING";
                hbKagariSnap.State.Progress.ActiveStageLabel = "Phase 2: Core 0 CO=0 Sanity Anchor";

                AppSnapshot inactiveStageSnap = new AppSnapshot();
                inactiveStageSnap.IsRunActive = false;
                inactiveStageSnap.ActiveRunStage = "Rapid-crash cooldown (75s left) — CO=0 safe";
                inactiveStageSnap.State.HasState = true;
                inactiveStageSnap.State.Progress.ActiveStageLabel = "Phase 2: Core 0 CO=0 Sanity Anchor";

                check(
                    StateService.IsRapidCooldownStage("Rapid-crash cooldown (85s left) — CO=0 safe") &&
                    StateService.IsRapidCooldownStage("rapid-crash cooldown (10s left)") &&
                    StateService.IsRapidCooldownStage("Safe Cooldown hold (CO=0)") &&
                    !StateService.IsRapidCooldownStage("Phase 2: Core 0 CO=0 Sanity Anchor") &&
                    !StateService.IsRapidCooldownStage("Phase2_BinarySearch - yCruncher-Kagari(VT3,BBP)") &&
                    !StateService.IsRapidCooldownStage("Boot settle (20s left) — CO=0 safe") &&
                    !StateService.IsRapidCooldownStage(null) &&
                    !StateService.IsRapidCooldownStage(string.Empty) &&
                    string.Equals(StateService.ResolveDisplayStageLabel(hbCooldownSnap), "Rapid-crash cooldown (75s left) — CO=0 safe", StringComparison.Ordinal) &&
                    string.Equals(StateService.ResolveDisplayStageLabel(hbKagariSnap), "Phase2_BinarySearch - yCruncher-Kagari(VT3,BBP,N63)", StringComparison.Ordinal) &&
                    string.Equals(StateService.ResolveDisplayStageLabel(inactiveStageSnap), "Phase 2: Core 0 CO=0 Sanity Anchor", StringComparison.Ordinal),
                    "v260_rapid_cooldown_stage_and_display_label_resolution");

                // 25. v2.6.0 ComputeHealthState & LoadSnapshot rapid-crash cooldown badge vs normal Phase 2 tuning badge
                StateService.ComputeHealthState(hbCooldownSnap);
                string cooldownRoot = Path.Combine(tempRoot, "cooldown_health_root");
                string cooldownStateDir = Path.Combine(cooldownRoot, "state");
                Directory.CreateDirectory(cooldownStateDir);
                File.WriteAllText(
                    Path.Combine(cooldownStateDir, "state.json"),
                    string.Format(
                        CultureInfo.InvariantCulture,
                        "{{\"status\":\"RUNNING\",\"profileName\":\"Overnight\",\"currentPhase\":\"Phase2_BinarySearch\",\"hardware\":{{\"cpuName\":\"{0}\",\"cpuid\":\"{1}\",\"physicalCores\":{2},\"ccds\":1,\"isX3d\":false}},\"progress\":{{\"percentComplete\":22.0,\"estimatedRemainingMin\":420.0,\"activeStageLabel\":\"Rapid-crash cooldown (85s left) — CO=0 safe\"}}}}",
                        escapedCpu,
                        liveCpuNow.Cpuid ?? string.Empty,
                        hostCoresAbort),
                    Encoding.UTF8);
                AppSnapshot cooldownDiskSnap = StateService.LoadSnapshot(cooldownRoot, cooldownStateDir, false);

                string p2Root = Path.Combine(tempRoot, "p2_anchor_root");
                string p2StateDir = Path.Combine(p2Root, "state");
                Directory.CreateDirectory(p2StateDir);
                File.WriteAllText(
                    Path.Combine(p2StateDir, "state.json"),
                    string.Format(
                        CultureInfo.InvariantCulture,
                        "{{\"status\":\"RUNNING\",\"profileName\":\"Overnight\",\"currentPhase\":\"Phase2_BinarySearch\",\"hardware\":{{\"cpuName\":\"{0}\",\"cpuid\":\"{1}\",\"physicalCores\":{2},\"ccds\":1,\"isX3d\":false}},\"progress\":{{\"percentComplete\":15.0,\"estimatedRemainingMin\":460.0,\"activeStageLabel\":\"Phase 2: Core 0 CO=0 Sanity Anchor — Phase2_BinarySearch - yCruncher-Kagari(VT3,BBP,N63)\"}}}}",
                        escapedCpu,
                        liveCpuNow.Cpuid ?? string.Empty,
                        hostCoresAbort),
                    Encoding.UTF8);
                AppSnapshot p2DiskSnap = StateService.LoadSnapshot(p2Root, p2StateDir, false);
                check(
                    hbCooldownSnap.HealthState == TrayHealthState.Running &&
                    string.Equals(hbCooldownSnap.HealthBadgeText, "COOLDOWN (CO=0)", StringComparison.Ordinal) &&
                    cooldownDiskSnap != null &&
                    cooldownDiskSnap.IsRunActive &&
                    cooldownDiskSnap.HealthState == TrayHealthState.Running &&
                    string.Equals(cooldownDiskSnap.HealthBadgeText, "COOLDOWN (CO=0)", StringComparison.Ordinal) &&
                    p2DiskSnap != null &&
                    p2DiskSnap.IsRunActive &&
                    p2DiskSnap.HealthState == TrayHealthState.Running &&
                    string.Equals(p2DiskSnap.HealthBadgeText, "TUNING (15%)", StringComparison.Ordinal),
                    "v260_health_state_rapid_crash_cooldown_and_tuning_badges");

                // 26. v2.6.0 Offscreen Tab 1 render with long Phase 2 Kagari/CO=0 anchor and rapid-crash cooldown banner (0 GDI leaks)
                string resolvedRepo = StateService.ResolveRepoRoot();
                uint gdiTab1Before = NativeMethods.GetGuiResources(procHandle, NativeMethods.GR_GDIOBJECTS);
                bool cooldownRenderOk = false;
                bool p2RenderOk = false;
                using (MainForm cdForm = new MainForm(resolvedRepo, cooldownStateDir, false, true))
                {
                    cdForm.SelectTab(1);
                    using (Bitmap cdBmp = cdForm.RenderFullScreenshotBitmap())
                    {
                        cooldownRenderOk =
                            cdBmp != null &&
                            cdBmp.Width == 1080 &&
                            cdBmp.Height == 720 &&
                            cdForm.TuneBannerText.IndexOf("SAFE COOLDOWN AT CO=0", StringComparison.Ordinal) >= 0 &&
                            cdForm.TuneBannerText.IndexOf("Rapid-crash cooldown (85s left)", StringComparison.Ordinal) >= 0 &&
                            cdForm.TuneBannerForeColor == DarkTheme.AccentAmber;
                    }
                }
                using (MainForm p2Form = new MainForm(resolvedRepo, p2StateDir, false, true))
                {
                    p2Form.SelectTab(1);
                    using (Bitmap p2Bmp = p2Form.RenderFullScreenshotBitmap())
                    {
                        p2RenderOk =
                            p2Bmp != null &&
                            p2Bmp.Width == 1080 &&
                            p2Bmp.Height == 720 &&
                            p2Form.TuneBannerText.IndexOf("ACTIVE RUN IN PROGRESS", StringComparison.Ordinal) >= 0 &&
                            p2Form.TuneBannerText.IndexOf("CO=0 Sanity Anchor", StringComparison.Ordinal) >= 0 &&
                            p2Form.TuneBannerText.IndexOf("yCruncher-Kagari", StringComparison.Ordinal) >= 0 &&
                            p2Form.TuneBannerForeColor == DarkTheme.AccentCyan;
                    }
                }
                uint gdiTab1After = NativeMethods.GetGuiResources(procHandle, NativeMethods.GR_GDIOBJECTS);
                int gdiTab1Delta = (int)gdiTab1After - (int)gdiTab1Before;
                check(cooldownRenderOk && p2RenderOk, "v260_tab1_offscreen_kagari_and_cooldown_render");
                check(gdiTab1Delta <= 2, "v260_tab1_offscreen_render_no_gdi_leak");

                // 27. v2.8.1 AssemblyVersion, version tag, and Installed vs Dev/Portable GUI badge checks
                Version asmVer = typeof(SelfTestRunner).Assembly.GetName().Version;
                string verTagNow = StateService.GetAppVersionTag();
                AppSnapshot instSnap = new AppSnapshot();
                instSnap.IsInstalled = true;
                instSnap.RepoRoot = tempRoot;
                string fakeGitRepo = Path.Combine(tempRoot, "fake_git_repo");
                Directory.CreateDirectory(Path.Combine(fakeGitRepo, ".git"));
                AppSnapshot devSnap = new AppSnapshot();
                devSnap.IsInstalled = false;
                devSnap.RepoRoot = fakeGitRepo;
                AppSnapshot portSnap = new AppSnapshot();
                portSnap.IsInstalled = false;
                portSnap.RepoRoot = tempRoot;
                bool titleHasVer = false;
                using (MainForm verForm = new MainForm(tempRoot, Path.Combine(tempRoot, "ver_empty_state"), false, true))
                {
                    titleHasVer = verForm.Text.IndexOf(verTagNow, StringComparison.Ordinal) >= 0;
                }
                check(
                    asmVer != null &&
                    string.Equals(asmVer.ToString(), "3.3.0.0", StringComparison.Ordinal) &&
                    string.Equals(verTagNow, "v3.3.0", StringComparison.Ordinal) &&
                    string.Equals(StateService.GetAppHeaderBadgeText(instSnap), "v3.3.0", StringComparison.Ordinal) &&
                    string.Equals(StateService.GetAppHeaderBadgeText(devSnap), "v3.3.0 • DEV", StringComparison.Ordinal) &&
                    string.Equals(StateService.GetAppHeaderBadgeText(portSnap), "v3.3.0 • PORTABLE", StringComparison.Ordinal) &&
                    StateService.BuildMainWindowTitle(instSnap).IndexOf("v3.3.0", StringComparison.Ordinal) >= 0 &&
                    StateService.BuildMainWindowTitle(devSnap).IndexOf("Dev Workspace", StringComparison.Ordinal) >= 0 &&
                    titleHasVer,
                    "v281_version_badge_and_channel_detection");

                // 28. v2.6.2 Dynamic Resume CTA label + Selected PillButton hover/press visual feedback + zero GDI leak
                bool resumeCtaOk = false;
                using (MainForm resumeCtaForm = new MainForm(tempRoot, errStateDir, false, true))
                {
                    bool initResume = resumeCtaForm.IsResumeInterruptedSelected &&
                        string.Equals(resumeCtaForm.LaunchButtonText, "▶ Resume Overnight", StringComparison.Ordinal);
                    resumeCtaForm.SelectStartFreshMode();
                    bool afterFresh = !resumeCtaForm.IsResumeInterruptedSelected &&
                        string.Equals(resumeCtaForm.LaunchButtonText, "▶ Start Overnight", StringComparison.Ordinal);
                    resumeCtaOk = initResume && afterFresh;
                }

                uint gdiBtnBefore = NativeMethods.GetGuiResources(procHandle, NativeMethods.GR_GDIOBJECTS);
                bool tactileHoverPressOk = false;
                using (PillButton testBtn = new PillButton())
                {
                    testBtn.Size = new Size(180, 38);
                    testBtn.Text = "● Resume Interrupted Run";
                    testBtn.AccentColor = DarkTheme.AccentGreen;
                    testBtn.Selected = true;

                    Color cIdle;
                    Color cHover;
                    Color cPress;
                    using (Bitmap bIdle = new Bitmap(180, 38))
                    using (Bitmap bHover = new Bitmap(180, 38))
                    using (Bitmap bPress = new Bitmap(180, 38))
                    {
                        testBtn.SimulateMouseStateForTest(false, false);
                        testBtn.DrawToBitmap(bIdle, new Rectangle(0, 0, 180, 38));
                        cIdle = bIdle.GetPixel(10, 10);

                        testBtn.SimulateMouseStateForTest(true, false);
                        testBtn.DrawToBitmap(bHover, new Rectangle(0, 0, 180, 38));
                        cHover = bHover.GetPixel(10, 10);

                        testBtn.SimulateMouseStateForTest(true, true);
                        testBtn.DrawToBitmap(bPress, new Rectangle(0, 0, 180, 38));
                        cPress = bPress.GetPixel(10, 10);
                    }
                    testBtn.ShowTransientFeedback("✓ Resumed!", DarkTheme.AccentGreen, 1200);
                    testBtn.ClearTransientFeedback();
                    testBtn.Enabled = false;
                    bool disabledCursorOk = (testBtn.Cursor == System.Windows.Forms.Cursors.Default);
                    tactileHoverPressOk = (cIdle != cHover) && (cHover != cPress) && (cIdle != cPress) && disabledCursorOk;
                }
                uint gdiBtnAfter = NativeMethods.GetGuiResources(procHandle, NativeMethods.GR_GDIOBJECTS);
                int gdiBtnDelta = (int)gdiBtnAfter - (int)gdiBtnBefore;
                check(resumeCtaOk && tactileHoverPressOk && gdiBtnDelta <= 2, "v262_resume_cta_and_selected_button_hover_press_feedback");

                // 29. v2.7.0 UiPreferences roundtrip, Run A/B Bench gating, eCLK 105.5 MHz Hero Card 4, CloseUndervoltyDialog & TrayManager submenu
                string prefsDir = Path.Combine(tempRoot, "v270_prefs_state");
                Directory.CreateDirectory(prefsDir);
                UiPreferences defPrefs = StateService.LoadUiPreferences(prefsDir);

                // Legacy pre-v2 ui_preferences.json (missing schemaVersion) migrates window defaults to normal minimize + close-to-tray
                // while preserving ExperienceMode, OnboardingDismissed, and IgnoreThermalPptCapOnApply
                StateService.WriteTextAtomic(
                    Path.Combine(prefsDir, "ui_preferences.json"),
                    "{\"minimizeToTray\":true,\"closeAction\":\"ExitResetCo\",\"experienceMode\":\"Expert\",\"onboardingDismissed\":true,\"ignoreThermalPptCapOnApply\":true}");
                UiPreferences migratedLegacyPrefs = StateService.LoadUiPreferences(prefsDir);

                UiPreferences customPrefs = new UiPreferences();
                customPrefs.MinimizeToTray = true;
                customPrefs.CloseAction = UiPreferences.CloseActionExitResetCo;
                StateService.SaveUiPreferences(prefsDir, customPrefs);
                UiPreferences loadedPrefs = StateService.LoadUiPreferences(prefsDir);

                UiPreferences askPrefs = new UiPreferences();
                askPrefs.MinimizeToTray = false;
                askPrefs.CloseAction = UiPreferences.CloseActionAsk;
                StateService.SaveUiPreferences(prefsDir, askPrefs);
                UiPreferences loadedAskPrefs = StateService.LoadUiPreferences(prefsDir);

                UiPreferences badPrefs = new UiPreferences();
                badPrefs.MinimizeToTray = true;
                badPrefs.CloseAction = "InvalidActionValue";
                StateService.SaveUiPreferences(prefsDir, badPrefs);
                UiPreferences normPrefs = StateService.LoadUiPreferences(prefsDir);

                UiPreferences trayCheckPrefs = new UiPreferences();
                trayCheckPrefs.MinimizeToTray = false;
                trayCheckPrefs.CloseAction = UiPreferences.CloseActionExitKeepCo;
                StateService.SaveUiPreferences(prefsDir, trayCheckPrefs);

                bool uiPrefsRoundtripOk =
                    !defPrefs.MinimizeToTray &&
                    string.Equals(defPrefs.CloseAction, "MinimizeToTray", StringComparison.Ordinal) &&
                    !migratedLegacyPrefs.MinimizeToTray &&
                    string.Equals(migratedLegacyPrefs.CloseAction, "MinimizeToTray", StringComparison.Ordinal) &&
                    string.Equals(migratedLegacyPrefs.ExperienceMode, UiPreferences.ExperienceModeExpert, StringComparison.Ordinal) &&
                    migratedLegacyPrefs.OnboardingDismissed &&
                    migratedLegacyPrefs.IgnoreThermalPptCapOnApply &&
                    File.Exists(Path.Combine(prefsDir, "ui_preferences.json")) &&
                    loadedPrefs.MinimizeToTray &&
                    string.Equals(loadedPrefs.CloseAction, "ExitResetCo", StringComparison.Ordinal) &&
                    !loadedAskPrefs.MinimizeToTray &&
                    string.Equals(loadedAskPrefs.CloseAction, "Ask", StringComparison.Ordinal) &&
                    normPrefs.MinimizeToTray &&
                    string.Equals(normPrefs.CloseAction, "MinimizeToTray", StringComparison.Ordinal);

                // eCLK 105.5 MHz (+14.3 CO) legacy state.json (with stale "Bronze Silicon" / "Top 99%") + new v2.7.0 explicit fields
                string eclkCompDir = Path.Combine(tempRoot, "v270_eclk_completed");
                Directory.CreateDirectory(eclkCompDir);
                string eclkLegacyJson = string.Format(
                    CultureInfo.InvariantCulture,
                    "{{\"status\":\"COMPLETED\",\"profileName\":\"Overnight\",\"safetyBufferCo\":1,\"userSafetyAddCo\":0,\"bclkMhz\":105.5," +
                    "\"soak\":{{\"cleanSecondsElapsed\":10800}}," +
                    "\"hardware\":{{\"cpuName\":\"{0}\",\"cpuid\":\"{1}\",\"physicalCores\":{2},\"ccds\":1,\"isX3d\":false,\"coMax\":15,\"bclkMhz\":105.5,\"truePeakFmaxMhz\":5222,\"effectiveMaxTempC\":92}}," +
                    "\"siliconLottery\":{{\"tier\":\"Bronze Silicon\",\"percentile\":1,\"topPercent\":99,\"yourAvgCo\":14.33}}," +
                    "\"cores\":{{\"0\":{{\"logicalCore\":0,\"physicalSlot\":0,\"ccd\":0,\"cppcPerfRank\":208,\"discoveredFinalCo\":15,\"userAdjustCo\":0,\"finalRecommendedCo\":15}}," +
                    "\"1\":{{\"logicalCore\":1,\"physicalSlot\":1,\"ccd\":0,\"cppcPerfRank\":196,\"discoveredFinalCo\":14,\"userAdjustCo\":0,\"finalRecommendedCo\":14}}}}}}",
                    escapedCpu,
                    liveCpuNow.Cpuid ?? string.Empty,
                    Math.Max(2, liveCpuNow.PhysicalCores));
                StateService.WriteTextAtomic(Path.Combine(eclkCompDir, "state.json"), eclkLegacyJson);
                UndervoltyState parsedEclkLegacy = StateService.LoadStateFile(Path.Combine(eclkCompDir, "state.json"));

                string eclkExplicitPath = Path.Combine(tempRoot, "v270_eclk_explicit.json");
                string eclkExplicitJson =
                    "{\"status\":\"COMPLETED\",\"profileName\":\"Overnight\",\"bclkMhz\":105.5," +
                    "\"hardware\":{\"cpuName\":\"AMD Ryzen 5 8400F\",\"physicalCores\":2,\"bclkMhz\":105.5,\"truePeakFmaxMhz\":5222}," +
                    "\"siliconLottery\":{\"tier\":\"eCLK Overclock (105.5 MHz)\",\"isEclkOverclock\":true,\"bclkMhz\":105.5,\"equiv100AvgCo\":-32.42,\"yourAvgCo\":14.33}}";
                StateService.WriteTextAtomic(eclkExplicitPath, eclkExplicitJson);
                UndervoltyState parsedEclkExplicit = StateService.LoadStateFile(eclkExplicitPath);

                bool eclkParseOk =
                    parsedEclkLegacy.SiliconLottery.IsEclkOverclock &&
                    parsedEclkLegacy.SiliconLottery.BclkMhz.HasValue && Math.Abs(parsedEclkLegacy.SiliconLottery.BclkMhz.Value - 105.5) < 0.01 &&
                    parsedEclkExplicit.SiliconLottery.IsEclkOverclock &&
                    parsedEclkExplicit.SiliconLottery.Equiv100AvgCo.HasValue && Math.Abs(parsedEclkExplicit.SiliconLottery.Equiv100AvgCo.Value - (-32.42)) < 0.01;

                bool abEmptyDisabled = false;
                bool abPausedDisabled = false;
                bool abCompletedEnabled = false;
                bool eclkHeroOk = false;
                AppSnapshot eclkSnapForDialog = null;

                using (MainForm abEmptyForm = new MainForm(tempRoot, emptyTrayStateDir, false, true))
                {
                    abEmptyDisabled = !abEmptyForm.IsRunAbBenchEnabled;
                }
                using (MainForm abPausedForm = new MainForm(tempRoot, pausedStateDir, false, true))
                {
                    abPausedDisabled = !abPausedForm.IsRunAbBenchEnabled;
                }
                using (MainForm eclkForm = new MainForm(tempRoot, eclkCompDir, false, true))
                {
                    abCompletedEnabled = eclkForm.IsRunAbBenchEnabled &&
                        string.Equals(eclkForm.RunAbBenchButtonText, "Run A/B Bench", StringComparison.Ordinal);
                    string heroSub = eclkForm.HeroProfileSubText ?? string.Empty;
                    eclkHeroOk =
                        heroSub.IndexOf("eCLK 105.5 MHz", StringComparison.Ordinal) >= 0 &&
                        heroSub.IndexOf("5222 MHz", StringComparison.Ordinal) >= 0 &&
                        heroSub.IndexOf("3.00h", StringComparison.Ordinal) >= 0 &&
                        heroSub.IndexOf("Bronze", StringComparison.OrdinalIgnoreCase) < 0 &&
                        heroSub.IndexOf("Top 99%", StringComparison.OrdinalIgnoreCase) < 0;
                    eclkSnapForDialog = eclkForm.CurrentSnapshot;
                }

                // CloseUndervoltyDialog offscreen DrawToBitmap + TrayManager Window & Close submenu + GDI leak check
                uint gdiV270Before = NativeMethods.GetGuiResources(procHandle, NativeMethods.GR_GDIOBJECTS);
                bool closeDlgOk = false;
                bool traySubmenuOk = false;
                using (CloseUndervoltyDialog closeDlg = new CloseUndervoltyDialog(eclkSnapForDialog, false))
                {
                    using (Bitmap dlgBmp = closeDlg.RenderOffscreenBitmap())
                    {
                        int nonBg = 0;
                        int cyanPixels = 0;
                        for (int dy = 48; dy < dlgBmp.Height - 24; dy += 12)
                        {
                            for (int dx = 28; dx < dlgBmp.Width - 28; dx += 16)
                            {
                                Color px = dlgBmp.GetPixel(dx, dy);
                                if (px.R > 40 || px.G > 50 || px.B > 70) nonBg++;
                                if (px.B > 200 && px.G > 150 && px.R < 90) cyanPixels++;
                            }
                        }
                        closeDlgOk =
                            closeDlg.Choice == CloseDialogChoice.Cancel &&
                            !closeDlg.RememberChoice &&
                            closeDlg.Controls.Count >= 9 &&
                            dlgBmp.Width >= 540 && dlgBmp.Height >= 450 &&
                            nonBg > 40 &&
                            cyanPixels > 10;
                    }
                }
                using (TrayManager tmPrefs = new TrayManager(tempRoot, prefsDir, true, false))
                {
                    string[] subItems = tmPrefs.WindowBehaviorItemTexts;
                    traySubmenuOk =
                        string.Equals(tmPrefs.WindowBehaviorMenuTitle, "Window && Close Behavior", StringComparison.Ordinal) &&
                        subItems.Length == 5 &&
                        string.Equals(subItems[0], "Minimize [_] to System Tray", StringComparison.Ordinal) &&
                        string.Equals(subItems[1], "Close [X]: Ask Every Time", StringComparison.Ordinal) &&
                        string.Equals(subItems[2], "Close [X]: Exit && Reset CPU to Stock (CO = 0)", StringComparison.Ordinal) &&
                        string.Equals(subItems[3], "Close [X]: Exit && Keep CO Active in Silicon", StringComparison.Ordinal) &&
                        string.Equals(subItems[4], "Close [X]: Minimize to System Tray (Default)", StringComparison.Ordinal) &&
                        !tmPrefs.PrefMinimizeToTrayChecked &&
                        string.Equals(tmPrefs.PrefCloseActionChecked, UiPreferences.CloseActionExitKeepCo, StringComparison.Ordinal);
                }
                uint gdiV270After = NativeMethods.GetGuiResources(procHandle, NativeMethods.GR_GDIOBJECTS);
                int gdiV270Delta = (int)gdiV270After - (int)gdiV270Before;

                check(
                    uiPrefsRoundtripOk &&
                    eclkParseOk &&
                    abEmptyDisabled &&
                    abPausedDisabled &&
                    abCompletedEnabled &&
                    eclkHeroOk &&
                    closeDlgOk &&
                    traySubmenuOk &&
                    gdiV270Delta <= 2,
                    "v270_close_prefs_ab_bench_and_eclk_badge");

                // 30. v2.7.2 ACTIVE badge row vertical centering + internal pill centering & Startup Auto-Apply button clarity
                uint gdiV272Before = NativeMethods.GetGuiResources(procHandle, NativeMethods.GR_GDIOBJECTS);
                bool activeBadgeCenteredOk = false;
                using (Bitmap badgeBmp = new Bitmap(70, 46, System.Drawing.Imaging.PixelFormat.Format32bppArgb))
                using (Graphics bg = Graphics.FromImage(badgeBmp))
                using (Font badgeTestFont = DarkTheme.CreateFont(10f, FontStyle.Bold))
                using (SolidBrush abFill = new SolidBrush(Color.FromArgb(40, DarkTheme.AccentGreen)))
                using (Pen abPen = new Pen(Color.FromArgb(160, DarkTheme.AccentGreen), 1))
                {
                    bg.SmoothingMode = System.Drawing.Drawing2D.SmoothingMode.AntiAlias;
                    bg.TextRenderingHint = System.Drawing.Text.TextRenderingHint.ClearTypeGridFit;
                    bg.Clear(DarkTheme.BgCard);
                    Rectangle actRect = new Rectangle(10, 12, 50, 22);
                    DarkTheme.FillRoundedRect(bg, abFill, actRect, 5);
                    DarkTheme.DrawRoundedRect(bg, abPen, actRect, 5);
                    DarkTheme.DrawCenteredPillText(bg, "ACTIVE", badgeTestFont, actRect, DarkTheme.AccentGreen);

                    int minX = 9999;
                    int maxX = -1;
                    int minY = 9999;
                    int maxY = -1;
                    for (int by = actRect.Y + 3; by <= actRect.Bottom - 3; by++)
                    {
                        for (int bx = actRect.X + 3; bx <= actRect.Right - 3; bx++)
                        {
                            Color px = badgeBmp.GetPixel(bx, by);
                            if (px.G > 95)
                            {
                                if (bx < minX) minX = bx;
                                if (bx > maxX) maxX = bx;
                                if (by < minY) minY = by;
                                if (by > maxY) maxY = by;
                            }
                        }
                    }
                    int gapL = minX - (actRect.X + 1);
                    int gapR = (actRect.Right - 1) - maxX;
                    int gapT = minY - (actRect.Y + 1);
                    int gapB = (actRect.Bottom - 1) - maxY;
                    bool rowGeoCentered = Math.Abs((actRect.Top - 0) - (45 - actRect.Bottom)) <= 1;
                    activeBadgeCenteredOk =
                        rowGeoCentered &&
                        minX < maxX &&
                        minY < maxY &&
                        Math.Abs(gapL - gapR) <= 1 &&
                        Math.Abs(gapT - gapB) <= 1;
                }

                bool vaultRowActiveCenteredOk = false;
                using (ProfileVaultControl testVault = new ProfileVaultControl())
                {
                    testVault.Size = new Size(1040, 140);
                    List<SavedProfileEntry> oneProf = new List<SavedProfileEntry>();
                    SavedProfileEntry activeProf = new SavedProfileEntry();
                    activeProf.Id = "test-active";
                    activeProf.Name = "BCLK 105.5 — Overnight (14.3)";
                    activeProf.CpuName = "AMD Ryzen 5 8400F 6-Core Processor";
                    activeProf.PhysicalCores = 6;
                    activeProf.BclkMhz = 105.5;
                    activeProf.TuningProfile = "Overnight";
                    activeProf.AvgCo = 14.3;
                    activeProf.MinCo = 11;
                    activeProf.MaxCo = 15;
                    activeProf.IsActiveMatch = true;
                    activeProf.MatchesLiveCpu = true;
                    oneProf.Add(activeProf);
                    testVault.SetProfiles(oneProf, 35042.0, 14.3);

                    using (Bitmap vaultBmp = new Bitmap(1040, 140, System.Drawing.Imaging.PixelFormat.Format32bppArgb))
                    {
                        testVault.DrawToBitmap(vaultBmp, new Rectangle(0, 0, 1040, 140));
                        int minBadgeY = 9999;
                        int maxBadgeY = -1;
                        for (int vy = 73; vy <= 116; vy++)
                        {
                            for (int vx = 250; vx <= 284; vx++)
                            {
                                Color px = vaultBmp.GetPixel(vx, vy);
                                if (px.G > px.B && (px.G - px.R) > 35)
                                {
                                    if (vy < minBadgeY) minBadgeY = vy;
                                    if (vy > maxBadgeY) maxBadgeY = vy;
                                }
                            }
                        }
                        double badgeCenterY = (minBadgeY + maxBadgeY) / 2.0;
                        vaultRowActiveCenteredOk =
                            minBadgeY < maxBadgeY &&
                            Math.Abs(badgeCenterY - 94.5) <= 1.5;
                    }
                }

                string v271OffRoot = Path.Combine(tempRoot, "v271_boot_off_root");
                Directory.CreateDirectory(Path.Combine(v271OffRoot, "state"));
                Directory.CreateDirectory(Path.Combine(v271OffRoot, "reports"));
                StateService.WriteTextAtomic(Path.Combine(v271OffRoot, "state", "state.json"), eclkLegacyJson);
                StateService.WriteTextAtomic(Path.Combine(v271OffRoot, "reports", "Apply-FinalOverclock.ps1"), "# dummy apply script\n");

                bool bootOffButtonsOk = false;
                using (MainForm offForm = new MainForm(v271OffRoot, Path.Combine(v271OffRoot, "state"), false, true))
                {
                    Control offResetBtn = FindChildByText(offForm, "Reset to Stock...");
                    Control offPlus2Btn = FindChildByText(offForm, "+2 Safer");
                    bool initialOffOk =
                        offForm.CurrentSnapshot != null &&
                        !offForm.CurrentSnapshot.StartupAutoApplyEffective &&
                        string.Equals(offForm.ApplyCurveButtonText, "Apply Undervolt", StringComparison.Ordinal) &&
                        !offForm.IsApplyCurveConfirmedLocked &&
                        string.Equals(offForm.StartupButtonText, "Apply on Startup", StringComparison.Ordinal) &&
                        !offForm.IsStartupSwitchOn &&
                        offResetBtn != null &&
                        offForm.FooterStatusText.IndexOf("Apply on Startup", StringComparison.Ordinal) >= 0;
                    InvokeControlClick(offPlus2Btn);
                    bool pendingOffOk =
                        string.Equals(offForm.ApplyCurveButtonText, "Apply Changes", StringComparison.Ordinal) &&
                        !offForm.IsApplyCurveConfirmedLocked &&
                        offForm.FooterStatusText.IndexOf("Apply Changes", StringComparison.Ordinal) >= 0;
                    bootOffButtonsOk = initialOffOk && pendingOffOk;
                }

                string v271OnRoot = Path.Combine(tempRoot, "v271_boot_on_root");
                Directory.CreateDirectory(Path.Combine(v271OnRoot, "state"));
                Directory.CreateDirectory(Path.Combine(v271OnRoot, "reports"));
                StateService.WriteTextAtomic(Path.Combine(v271OnRoot, "state", "state.json"), eclkLegacyJson);
                StateService.WriteTextAtomic(Path.Combine(v271OnRoot, "reports", "Apply-FinalOverclock.ps1"), "# dummy apply script\n");
                StateService.WriteTextAtomic(
                    Path.Combine(v271OnRoot, "state", "boot_auto_apply.json"),
                    "{\"installed\":true,\"status\":\"ACTIVE\",\"lastGuardStatus\":\"VERIFIED_STABLE\"}");

                bool bootOnButtonsOk = false;
                using (MainForm onForm = new MainForm(v271OnRoot, Path.Combine(v271OnRoot, "state"), false, true))
                {
                    Control onPlus2Btn = FindChildByText(onForm, "+2 Safer");
                    if (onForm.CurrentSnapshot != null && onForm.CurrentSnapshot.TaskManagerStartupApproved)
                    {
                        bool initialOnOk =
                            onForm.CurrentSnapshot.StartupAutoApplyEffective &&
                            string.Equals(onForm.ApplyCurveButtonText, "✓ Applied", StringComparison.Ordinal) &&
                            onForm.IsApplyCurveConfirmedLocked &&
                            string.Equals(onForm.StartupButtonText, "Apply on Startup", StringComparison.Ordinal) &&
                            onForm.IsStartupSwitchOn;
                        InvokeControlClick(onPlus2Btn);
                        bool pendingOnOk =
                            string.Equals(onForm.ApplyCurveButtonText, "Apply Changes", StringComparison.Ordinal) &&
                            !onForm.IsApplyCurveConfirmedLocked;
                        bootOnButtonsOk = initialOnOk && pendingOnOk;
                    }
                    else
                    {
                        bootOnButtonsOk =
                            onForm.CurrentSnapshot != null &&
                            !onForm.CurrentSnapshot.StartupAutoApplyEffective &&
                            string.Equals(onForm.ApplyCurveButtonText, "Apply Undervolt", StringComparison.Ordinal) &&
                            !onForm.IsApplyCurveConfirmedLocked &&
                            string.Equals(onForm.StartupButtonText, "Apply on Startup", StringComparison.Ordinal) &&
                            !onForm.IsStartupSwitchOn;
                    }
                }

                bool lockedClickBlockedAndSwitchRenderOk = false;
                using (PillButton lockedBtn = new PillButton())
                using (PillButton swBtn = new PillButton())
                {
                    int lockedClicks = 0;
                    lockedBtn.Size = new Size(196, 42);
                    lockedBtn.Text = "✓ Applied";
                    lockedBtn.IsConfirmedLocked = true;
                    lockedBtn.Click += delegate { lockedClicks++; };
                    InvokeControlClick(lockedBtn);

                    swBtn.Size = new Size(204, 42);
                    swBtn.Text = "Apply on Startup";
                    swBtn.ShowToggleSwitch = true;
                    Color pxOff;
                    Color pxOn;
                    using (Bitmap bmpOff = new Bitmap(204, 42))
                    using (Bitmap bmpOn = new Bitmap(204, 42))
                    {
                        swBtn.Selected = false;
                        swBtn.DrawToBitmap(bmpOff, new Rectangle(0, 0, 204, 42));
                        pxOff = bmpOff.GetPixel(170, 20);
                        swBtn.Selected = true;
                        swBtn.DrawToBitmap(bmpOn, new Rectangle(0, 0, 204, 42));
                        pxOn = bmpOn.GetPixel(170, 20);
                    }
                    lockedClickBlockedAndSwitchRenderOk =
                        lockedClicks == 0 &&
                        lockedBtn.Cursor == Cursors.Default &&
                        pxOff != pxOn;
                }

                uint gdiV272After = NativeMethods.GetGuiResources(procHandle, NativeMethods.GR_GDIOBJECTS);
                int gdiV272Delta = (int)gdiV272After - (int)gdiV272Before;
                check(
                    activeBadgeCenteredOk &&
                    vaultRowActiveCenteredOk &&
                    bootOffButtonsOk &&
                    bootOnButtonsOk &&
                    lockedClickBlockedAndSwitchRenderOk &&
                    gdiV272Delta <= 2,
                    "v272_active_badge_row_and_text_centering_and_startup_buttons");

                // 31. v2.8.0 SiliconPredictor: 0-run cold start, 1-run physics projection, 3-run multi-BCLK + sweet spot + ceiling + CPU-swap rejection
                CpuIdentity cpu8400 = new CpuIdentity
                {
                    CpuName = "AMD Ryzen 5 8400F 6-Core Processor",
                    Cpuid = "178BFBFF00A70F52",
                    PhysicalCores = 6,
                    LogicalThreads = 12,
                    BclkMhz = 103.5
                };
                CpuIdentity cpu9950Swap = new CpuIdentity
                {
                    CpuName = "AMD Ryzen 9 9950X3D 16-Core Processor",
                    Cpuid = "178BFBFF00B40F40",
                    PhysicalCores = 16,
                    LogicalThreads = 32,
                    BclkMhz = 100.0
                };
                CpuIdentity cpu8400DiffId = new CpuIdentity
                {
                    CpuName = "AMD Ryzen 5 8400F 6-Core Processor",
                    Cpuid = "178BFBFF00B40F99",
                    PhysicalCores = 6,
                    LogicalThreads = 12,
                    BclkMhz = 100.0
                };

                string vfColdRoot = Path.Combine(tempRoot, "vf_cold");
                Directory.CreateDirectory(Path.Combine(vfColdRoot, "state"));
                Directory.CreateDirectory(Path.Combine(vfColdRoot, "profiles"));
                SiliconVfModel coldModel = SiliconPredictor.BuildModelFromDataRoot(vfColdRoot, null, null, cpu8400, 100.0, -50, 5, 4950, false);
                SiliconVfPrediction coldPred = SiliconPredictor.PredictAtBclk(coldModel, 104.0);
                check(!coldModel.HasHistory && coldModel.KnotCount == 0 && !coldPred.HasHistory, "v280_vf_cold_start");

                // 1-run physics projection (100.0 -> 103.5 within +/-1 CO of -8)
                string vfOneRoot = Path.Combine(tempRoot, "vf_one");
                Directory.CreateDirectory(Path.Combine(vfOneRoot, "state"));
                Directory.CreateDirectory(Path.Combine(vfOneRoot, "profiles"));
                string oneKnotProfileJson =
                    "{\"schemaVersion\":1,\"id\":\"bclk-100\",\"name\":\"BCLK 100\",\"bclkMhz\":100.0,\"savedUtc\":\"2026-12-11T04:33:53Z\"," +
                    "\"cpuName\":\"AMD Ryzen 5 8400F 6-Core Processor\",\"cpuid\":\"0x00A70F52\",\"physicalCores\":6,\"tuningProfile\":\"Overnight\"," +
                    "\"state\":{\"status\":\"COMPLETED\",\"profileName\":\"Overnight\",\"safetyBufferCo\":1,\"completedUtc\":\"2026-12-11T04:33:52Z\"," +
                    "\"hardware\":{\"cpuName\":\"AMD Ryzen 5 8400F 6-Core Processor\",\"cpuid\":\"0x00A70F52\",\"physicalCores\":6,\"initialFmaxMhz\":4950}," +
                    "\"cores\":{\"0\":{\"roughLimit\":-37,\"deepIsolatedLimit\":-37,\"combinedLimit\":-37,\"discoveredFinalCo\":-36,\"finalRecommendedCo\":-36,\"lastFailedStageIdx\":-1}," +
                    "\"1\":{\"roughLimit\":-37,\"deepIsolatedLimit\":-37,\"combinedLimit\":-37,\"discoveredFinalCo\":-36,\"finalRecommendedCo\":-36,\"lastFailedStageIdx\":-1}," +
                    "\"2\":{\"roughLimit\":-37,\"deepIsolatedLimit\":-37,\"combinedLimit\":-37,\"discoveredFinalCo\":-36,\"finalRecommendedCo\":-36,\"lastFailedStageIdx\":-1}," +
                    "\"3\":{\"roughLimit\":-37,\"deepIsolatedLimit\":-37,\"combinedLimit\":-37,\"discoveredFinalCo\":-36,\"finalRecommendedCo\":-36,\"lastFailedStageIdx\":-1}," +
                    "\"4\":{\"roughLimit\":-37,\"deepIsolatedLimit\":-37,\"combinedLimit\":-37,\"discoveredFinalCo\":-36,\"finalRecommendedCo\":-36,\"lastFailedStageIdx\":-1}," +
                    "\"5\":{\"roughLimit\":-37,\"deepIsolatedLimit\":-37,\"combinedLimit\":-37,\"discoveredFinalCo\":-36,\"finalRecommendedCo\":-36,\"lastFailedStageIdx\":-1}}}}";
                StateService.WriteTextAtomic(Path.Combine(vfOneRoot, "profiles", "bclk-100.json"), oneKnotProfileJson);
                SiliconVfModel oneModel = SiliconPredictor.BuildModelFromDataRoot(vfOneRoot, null, null, cpu8400, 103.5, -50, 5, 0, false);
                SiliconVfPrediction onePred1035 = SiliconPredictor.PredictAtBclk(oneModel, 103.5);
                SiliconVfPrediction onePred1000 = SiliconPredictor.PredictAtBclk(oneModel, 100.0);
                check(
                    oneModel.HasHistory &&
                    oneModel.KnotCount == 1 &&
                    onePred1035.HasHistory &&
                    onePred1035.PredictedCores.Count == 6 &&
                    Math.Abs(onePred1035.PredictedCores[0].PredFinal - (-8)) <= 1 &&
                    string.Equals(onePred1035.Confidence, "Medium", StringComparison.Ordinal) &&
                    onePred1035.UncertaintyCo == 4 &&
                    string.Equals(onePred1000.Confidence, "High", StringComparison.Ordinal) &&
                    onePred1000.UncertaintyCo == 2,
                    "v280_vf_single_run_physics_projection");

                // 3-run multi-BCLK (100.0 / 103.5 / 105.5 -> 104.0 MHz exact vector, sweet spots, ceiling, filtering)
                string vfThreeRoot = Path.Combine(tempRoot, "vf_three");
                Directory.CreateDirectory(Path.Combine(vfThreeRoot, "state"));
                Directory.CreateDirectory(Path.Combine(vfThreeRoot, "profiles"));
                StateService.WriteTextAtomic(Path.Combine(vfThreeRoot, "profiles", "bclk-100.json"), oneKnotProfileJson);
                string knot1035Json =
                    "{\"schemaVersion\":1,\"id\":\"bclk-103-5\",\"name\":\"BCLK 103.5\",\"bclkMhz\":103.5,\"savedUtc\":\"2026-12-16T20:45:39Z\"," +
                    "\"cpuName\":\"AMD Ryzen 5 8400F 6-Core Processor\",\"cpuid\":\"0x00A70F52\",\"physicalCores\":6,\"tuningProfile\":\"Overnight\"," +
                    "\"state\":{\"status\":\"COMPLETED\",\"profileName\":\"Overnight\",\"safetyBufferCo\":1,\"bclkMhz\":103.5,\"completedUtc\":\"2026-12-16T16:57:18Z\"," +
                    "\"hardware\":{\"cpuName\":\"AMD Ryzen 5 8400F 6-Core Processor\",\"cpuid\":\"0x00A70F52\",\"physicalCores\":6,\"bclkMhz\":103.5,\"initialFmaxMhz\":4950,\"truePeakFmaxMhz\":5123}," +
                    "\"cores\":{\"0\":{\"roughLimit\":-23,\"deepIsolatedLimit\":-6,\"combinedLimit\":-6,\"discoveredFinalCo\":-5,\"finalRecommendedCo\":-5,\"lastFailedStageIdx\":3}," +
                    "\"1\":{\"roughLimit\":-27,\"deepIsolatedLimit\":-20,\"combinedLimit\":-11,\"discoveredFinalCo\":-10,\"finalRecommendedCo\":-10,\"lastFailedStageIdx\":3}," +
                    "\"2\":{\"roughLimit\":-27,\"deepIsolatedLimit\":-19,\"combinedLimit\":-9,\"discoveredFinalCo\":-8,\"finalRecommendedCo\":-8,\"lastFailedStageIdx\":3}," +
                    "\"3\":{\"roughLimit\":-23,\"deepIsolatedLimit\":-16,\"combinedLimit\":-11,\"discoveredFinalCo\":-10,\"finalRecommendedCo\":-10,\"lastFailedStageIdx\":3}," +
                    "\"4\":{\"roughLimit\":-23,\"deepIsolatedLimit\":-18,\"combinedLimit\":-10,\"discoveredFinalCo\":-9,\"finalRecommendedCo\":-9,\"lastFailedStageIdx\":3}," +
                    "\"5\":{\"roughLimit\":-23,\"deepIsolatedLimit\":-8,\"combinedLimit\":-8,\"discoveredFinalCo\":-7,\"finalRecommendedCo\":-7,\"lastFailedStageIdx\":3}}}}";
                string knot1055Json =
                    "{\"schemaVersion\":1,\"id\":\"bclk-105-5\",\"name\":\"BCLK 105.5\",\"bclkMhz\":105.5,\"savedUtc\":\"2026-12-15T04:45:28Z\"," +
                    "\"cpuName\":\"AMD Ryzen 5 8400F 6-Core Processor\",\"cpuid\":\"0x00A70F52\",\"physicalCores\":6,\"tuningProfile\":\"Overnight\"," +
                    "\"state\":{\"status\":\"COMPLETED\",\"profileName\":\"Overnight\",\"safetyBufferCo\":1,\"bclkMhz\":105.5,\"completedUtc\":\"2026-12-14T22:51:18Z\"," +
                    "\"hardware\":{\"cpuName\":\"AMD Ryzen 5 8400F 6-Core Processor\",\"cpuid\":\"0x00A70F52\",\"physicalCores\":6,\"bclkMhz\":105.5,\"initialFmaxMhz\":4950,\"truePeakFmaxMhz\":5222}," +
                    "\"cores\":{\"0\":{\"roughLimit\":-4,\"deepIsolatedLimit\":14,\"combinedLimit\":14,\"discoveredFinalCo\":15,\"finalRecommendedCo\":15,\"lastFailedStageIdx\":0}," +
                    "\"1\":{\"roughLimit\":-20,\"deepIsolatedLimit\":14,\"combinedLimit\":14,\"discoveredFinalCo\":15,\"finalRecommendedCo\":15,\"lastFailedStageIdx\":0}," +
                    "\"2\":{\"roughLimit\":-12,\"deepIsolatedLimit\":15,\"combinedLimit\":15,\"discoveredFinalCo\":15,\"finalRecommendedCo\":15,\"lastFailedStageIdx\":0}," +
                    "\"3\":{\"roughLimit\":-14,\"deepIsolatedLimit\":14,\"combinedLimit\":14,\"discoveredFinalCo\":15,\"finalRecommendedCo\":15,\"lastFailedStageIdx\":3}," +
                    "\"4\":{\"roughLimit\":-15,\"deepIsolatedLimit\":10,\"combinedLimit\":10,\"discoveredFinalCo\":11,\"finalRecommendedCo\":11,\"lastFailedStageIdx\":3}," +
                    "\"5\":{\"roughLimit\":-10,\"deepIsolatedLimit\":15,\"combinedLimit\":15,\"discoveredFinalCo\":15,\"finalRecommendedCo\":15,\"lastFailedStageIdx\":3}}}}";
                // Plant simulated & aborted noise to prove they are excluded
                string simNoiseJson =
                    "{\"schemaVersion\":1,\"id\":\"sim-noise\",\"name\":\"Sim\",\"bclkMhz\":104.0,\"savedUtc\":\"2026-12-16T21:00:00Z\"," +
                    "\"cpuName\":\"AMD Ryzen 5 8400F 6-Core Processor\",\"cpuid\":\"0x00A70F52\",\"physicalCores\":6,\"tuningProfile\":\"FullWeek\"," +
                    "\"state\":{\"status\":\"COMPLETED\",\"simulated\":true,\"profileName\":\"FullWeek\",\"bclkMhz\":104.0," +
                    "\"hardware\":{\"cpuName\":\"AMD Ryzen 5 8400F 6-Core Processor\",\"cpuid\":\"0x00A70F52\",\"physicalCores\":6}," +
                    "\"cores\":{\"0\":{\"discoveredFinalCo\":-50},\"1\":{\"discoveredFinalCo\":-50},\"2\":{\"discoveredFinalCo\":-50},\"3\":{\"discoveredFinalCo\":-50},\"4\":{\"discoveredFinalCo\":-50},\"5\":{\"discoveredFinalCo\":-50}}}}";
                string abortNoiseJson =
                    "{\"status\":\"ABORTED_BASELINE_UNSTABLE\",\"profileName\":\"Overnight\",\"bclkMhz\":104.5," +
                    "\"hardware\":{\"cpuName\":\"AMD Ryzen 5 8400F 6-Core Processor\",\"cpuid\":\"0x00A70F52\",\"physicalCores\":6}," +
                    "\"cores\":{\"0\":{\"discoveredFinalCo\":5},\"1\":{\"discoveredFinalCo\":5},\"2\":{\"discoveredFinalCo\":5},\"3\":{\"discoveredFinalCo\":5},\"4\":{\"discoveredFinalCo\":5},\"5\":{\"discoveredFinalCo\":5}}}";
                StateService.WriteTextAtomic(Path.Combine(vfThreeRoot, "profiles", "bclk-103-5.json"), knot1035Json);
                StateService.WriteTextAtomic(Path.Combine(vfThreeRoot, "profiles", "bclk-105-5.json"), knot1055Json);
                StateService.WriteTextAtomic(Path.Combine(vfThreeRoot, "profiles", "sim-noise.json"), simNoiseJson);
                StateService.WriteTextAtomic(Path.Combine(vfThreeRoot, "state", "state.json"), abortNoiseJson);
                StateService.WriteTextAtomic(
                    Path.Combine(vfThreeRoot, "state", "run_history.json"),
                    "[{\"id\":\"h-dup-1035\",\"completedUtc\":\"2026-12-16T16:57:18Z\",\"profileName\":\"Overnight\",\"cpuName\":\"AMD Ryzen 5 8400F 6-Core Processor\",\"cpuid\":\"0x00A70F52\",\"physicalCores\":6,\"coMap\":\"0:-5,1:-10,2:-8,3:-10,4:-9,5:-7\",\"siliconTier\":\"eCLK Overclock (103.5 MHz)\"}," +
                    "{\"id\":\"h1\",\"completedUtc\":\"2026-12-10T11:49:14Z\",\"profileName\":\"Express\",\"cpuName\":\"AMD Ryzen 5 8400F 6-Core Processor\",\"cpuid\":\"0x00A70F52\",\"physicalCores\":6,\"coMap\":\"0:-35,1:-35,2:-35,3:-35,4:-35,5:-35\",\"siliconTier\":\"Diamond Silicon\"}]");

                SiliconVfModel threeModel = SiliconPredictor.BuildModelFromDataRoot(vfThreeRoot, null, null, cpu8400, 103.5, -50, 5, 0, false);
                SiliconVfPrediction pred1040 = SiliconPredictor.PredictAtBclk(threeModel, 104.0);
                SiliconVfPrediction pred1060 = SiliconPredictor.PredictAtBclk(threeModel, 106.0);
                SiliconVfModel swapModel = SiliconPredictor.BuildModelFromDataRoot(vfThreeRoot, null, null, cpu9950Swap, 100.0, -50, 5, 0, false);
                SiliconVfModel diffIdModel = SiliconPredictor.BuildModelFromDataRoot(vfThreeRoot, null, null, cpu8400DiffId, 100.0, -50, 5, 0, false);

                bool vec1040Ok = pred1040.HasHistory && pred1040.PredictedCores.Count == 6 &&
                    pred1040.PredictedCores[0].PredFinal == 0 &&
                    pred1040.PredictedCores[1].PredFinal == -4 &&
                    pred1040.PredictedCores[2].PredFinal == -3 &&
                    pred1040.PredictedCores[3].PredFinal == -4 &&
                    pred1040.PredictedCores[4].PredFinal == -4 &&
                    pred1040.PredictedCores[5].PredFinal == -2 &&
                    pred1040.PredictedCores[0].KillerStageIdx == 3 &&
                    pred1040.PredictedCores[1].KillerStageIdx == 3 &&
                    pred1040.PredictedCores[2].KillerStageIdx == 3 &&
                    pred1040.PredictedPeakFmaxMhz == 5148 &&
                    pred1040.ExceedsCeilingCores == 0 &&
                    string.Equals(pred1040.Confidence, "High", StringComparison.Ordinal);

                check(
                    threeModel.HasHistory &&
                    threeModel.KnotCount == 3 &&
                    threeModel.RunCount == 4 &&
                    threeModel.InitialFmaxMhz == 4950 &&
                    vec1040Ok &&
                    Math.Abs(threeModel.SweetSpotZeroWeakestBclk - 104.0) < 0.01 &&
                    threeModel.SweetSpotZeroMeanBclk >= 104.2 && threeModel.SweetSpotZeroMeanBclk <= 104.3 &&
                    Math.Abs(threeModel.CeilingLimitBclk - 105.6) < 0.01 &&
                    threeModel.StrongestCores.Contains(4) &&
                    threeModel.BottleneckCores.Contains(0) &&
                    pred1060.ExceedsCeilingCores > 0 &&
                    !swapModel.HasHistory &&
                    !diffIdModel.HasHistory,
                    "v280_vf_multi_bclk_sweet_spot_ceiling_and_cpu_swap_rejection");

                // 32. v2.8.0 Tab 1 Silicon V/F Memory offscreen render (normal + ceiling warning) & zero GDI leak
                string vfGuiRoot = Path.Combine(tempRoot, "vf_gui_live");
                string vfGuiStateDir = Path.Combine(vfGuiRoot, "state");
                string vfGuiProfilesDir = Path.Combine(vfGuiRoot, "profiles");
                Directory.CreateDirectory(vfGuiStateDir);
                Directory.CreateDirectory(vfGuiProfilesDir);
                int liveN = liveCpuNow.PhysicalCores > 0 ? liveCpuNow.PhysicalCores : 6;
                StringBuilder guiC100 = new StringBuilder();
                StringBuilder guiC1035 = new StringBuilder();
                StringBuilder guiC1055 = new StringBuilder();
                guiC100.Append("{"); guiC1035.Append("{"); guiC1055.Append("{");
                for (int ci = 0; ci < liveN; ci++)
                {
                    if (ci > 0) { guiC100.Append(","); guiC1035.Append(","); guiC1055.Append(","); }
                    int c1035 = (ci == 0) ? -5 : ((ci % 2 == 1) ? -10 : -8);
                    int c1055 = (ci == liveN - 1) ? 11 : 15;
                    guiC100.AppendFormat(CultureInfo.InvariantCulture, "\"{0}\":{{\"roughLimit\":-37,\"deepIsolatedLimit\":-37,\"combinedLimit\":-37,\"discoveredFinalCo\":-36,\"finalRecommendedCo\":-36}}", ci);
                    guiC1035.AppendFormat(CultureInfo.InvariantCulture, "\"{0}\":{{\"roughLimit\":-23,\"deepIsolatedLimit\":-10,\"combinedLimit\":{1},\"discoveredFinalCo\":{2},\"finalRecommendedCo\":{2}}}", ci, c1035 - 1, c1035);
                    guiC1055.AppendFormat(CultureInfo.InvariantCulture, "\"{0}\":{{\"roughLimit\":-10,\"deepIsolatedLimit\":{1},\"combinedLimit\":{1},\"discoveredFinalCo\":{2},\"finalRecommendedCo\":{2}}}", ci, c1055 - 1, c1055);
                }
                guiC100.Append("}"); guiC1035.Append("}"); guiC1055.Append("}");

                string liveCpuidEsc = liveCpuNow.Cpuid ?? string.Empty;
                StateService.WriteTextAtomic(
                    Path.Combine(vfGuiProfilesDir, "p100.json"),
                    string.Format(CultureInfo.InvariantCulture, "{{\"schemaVersion\":1,\"id\":\"p100\",\"name\":\"100\",\"bclkMhz\":100.0,\"cpuName\":\"{0}\",\"cpuid\":\"{1}\",\"physicalCores\":{2},\"state\":{{\"status\":\"COMPLETED\",\"profileName\":\"Overnight\",\"safetyBufferCo\":1,\"bclkMhz\":100.0,\"hardware\":{{\"cpuName\":\"{0}\",\"cpuid\":\"{1}\",\"physicalCores\":{2},\"initialFmaxMhz\":4950}},\"cores\":{3}}}}}", escapedCpu, liveCpuidEsc, liveN, guiC100.ToString()));
                StateService.WriteTextAtomic(
                    Path.Combine(vfGuiProfilesDir, "p1035.json"),
                    string.Format(CultureInfo.InvariantCulture, "{{\"schemaVersion\":1,\"id\":\"p1035\",\"name\":\"103.5\",\"bclkMhz\":103.5,\"cpuName\":\"{0}\",\"cpuid\":\"{1}\",\"physicalCores\":{2},\"state\":{{\"status\":\"COMPLETED\",\"profileName\":\"Overnight\",\"safetyBufferCo\":1,\"bclkMhz\":103.5,\"hardware\":{{\"cpuName\":\"{0}\",\"cpuid\":\"{1}\",\"physicalCores\":{2},\"initialFmaxMhz\":4950}},\"cores\":{3}}}}}", escapedCpu, liveCpuidEsc, liveN, guiC1035.ToString()));
                StateService.WriteTextAtomic(
                    Path.Combine(vfGuiProfilesDir, "p1055.json"),
                    string.Format(CultureInfo.InvariantCulture, "{{\"schemaVersion\":1,\"id\":\"p1055\",\"name\":\"105.5\",\"bclkMhz\":105.5,\"cpuName\":\"{0}\",\"cpuid\":\"{1}\",\"physicalCores\":{2},\"state\":{{\"status\":\"COMPLETED\",\"profileName\":\"Overnight\",\"safetyBufferCo\":1,\"bclkMhz\":105.5,\"hardware\":{{\"cpuName\":\"{0}\",\"cpuid\":\"{1}\",\"physicalCores\":{2},\"initialFmaxMhz\":4950}},\"cores\":{3}}}}}", escapedCpu, liveCpuidEsc, liveN, guiC1055.ToString()));
                StateService.WriteTextAtomic(
                    Path.Combine(vfGuiStateDir, "state.json"),
                    string.Format(CultureInfo.InvariantCulture, "{{\"status\":\"COMPLETED\",\"profileName\":\"Overnight\",\"safetyBufferCo\":1,\"bclkMhz\":103.5,\"hardware\":{{\"cpuName\":\"{0}\",\"cpuid\":\"{1}\",\"physicalCores\":{2},\"initialFmaxMhz\":4950,\"bclkMhz\":103.5}},\"cores\":{3}}}", escapedCpu, liveCpuidEsc, liveN, guiC1035.ToString()));

                uint gdiVfBefore = NativeMethods.GetGuiResources(procHandle, NativeMethods.GR_GDIOBJECTS);
                bool vfTab1RenderOk = false;
                bool vfToggleUiOk = false;
                using (MainForm vfForm = new MainForm(resolvedRepo, vfGuiStateDir, false, true))
                {
                    vfForm.SelectTab(1);
                    bool simpleHidesVf = !vfForm.IsSiliconVfCardVisible;
                    vfForm.SetExperienceMode(UiPreferences.ExperienceModeExpert);
                    vfForm.SelectTab(1);
                    vfForm.JumpToSweetSpotForTest();
                    bool jumpOk = vfForm.CurrentSnapshot != null &&
                        vfForm.CurrentSnapshot.SiliconModel != null &&
                        vfForm.CurrentSnapshot.SiliconModel.HasHistory &&
                        vfForm.CurrentSnapshot.SiliconModel.KnotCount == 3 &&
                        Math.Abs(vfForm.PreviewBclkMhz - vfForm.CurrentSnapshot.SiliconModel.SweetSpotZeroWeakestBclk) < 0.05;

                    using (Bitmap vfShot1 = vfForm.RenderFullScreenshotBitmap())
                    {
                        vfForm.SetPreviewBclkForTest(106.0);
                        using (Bitmap vfShot2 = vfForm.RenderFullScreenshotBitmap())
                        {
                            int vfCardBrightPx = 0;
                            for (int vy = 345; vy < 412; vy += 4)
                            {
                                for (int vx = 30; vx < 1030; vx += 12)
                                {
                                    Color p = vfShot1.GetPixel(vx, vy);
                                    if (p.R > 60 || p.G > 80 || p.B > 100) vfCardBrightPx++;
                                }
                            }
                            vfTab1RenderOk = simpleHidesVf &&
                                vfForm.IsSiliconVfCardVisible &&
                                jumpOk &&
                                vfCardBrightPx > 15 &&
                                vfShot1 != null && vfShot1.Width == 1080 && vfShot1.Height == 720 &&
                                vfShot2 != null && vfShot2.Width == 1080 && vfShot2.Height == 720;
                        }
                    }

                    bool initSeedOn = vfForm.UseSmartVfSeed &&
                        vfForm.SmartSeedToggleText.IndexOf("Smart V/F Seed: ON", StringComparison.Ordinal) >= 0;
                    vfForm.ToggleSmartVfSeedForTest();
                    bool toggledSeedOff = !vfForm.UseSmartVfSeed &&
                        vfForm.SmartSeedToggleText.IndexOf("-IgnoreSiliconHistory", StringComparison.Ordinal) >= 0;
                    vfToggleUiOk = initSeedOn && toggledSeedOff;
                }
                uint gdiVfAfter = NativeMethods.GetGuiResources(procHandle, NativeMethods.GR_GDIOBJECTS);
                int gdiVfDelta = (int)gdiVfAfter - (int)gdiVfBefore;
                check(vfTab1RenderOk && gdiVfDelta <= 2, "v280_tab1_silicon_vf_card_render_and_no_gdi_leak");

                // 33. v2.8.0 -IgnoreSiliconHistory launch argument toggling
                string argFreshSmartOn = StateService.BuildTuneLaunchArguments("C:\\Undervolty\\Start-OverclockFinder.ps1", "Overnight", false, true, false, false, true);
                string argFreshSmartOff = StateService.BuildTuneLaunchArguments("C:\\Undervolty\\Start-OverclockFinder.ps1", "Overnight", false, true, false, false, false);
                string argResumeSmartOff = StateService.BuildTuneLaunchArguments("C:\\Undervolty\\Start-OverclockFinder.ps1", "Overnight", false, false, true, false, false);
                string argDeepenSmartOff = StateService.BuildTuneLaunchArguments("C:\\Undervolty\\Start-OverclockFinder.ps1", "Overnight", true, false, false, false, false);
                check(
                    vfToggleUiOk &&
                    argFreshSmartOn.IndexOf("-Fresh", StringComparison.Ordinal) >= 0 &&
                    argFreshSmartOn.IndexOf("-IgnoreSiliconHistory", StringComparison.Ordinal) < 0 &&
                    argFreshSmartOff.IndexOf("-Fresh", StringComparison.Ordinal) >= 0 &&
                    argFreshSmartOff.IndexOf("-IgnoreSiliconHistory", StringComparison.Ordinal) >= 0 &&
                    argResumeSmartOff.IndexOf("-Resume", StringComparison.Ordinal) >= 0 &&
                    argResumeSmartOff.IndexOf("-IgnoreSiliconHistory", StringComparison.Ordinal) < 0 &&
                    argDeepenSmartOff.IndexOf("-UpgradeFromPrevious", StringComparison.Ordinal) >= 0 &&
                    argDeepenSmartOff.IndexOf("-IgnoreSiliconHistory", StringComparison.Ordinal) < 0,
                    "v280_ignore_silicon_history_launch_arg_toggle");

                // 34. v3.1 HardwareAdvisor Blissful Ignorance across 4 distinct AM5 profiles (7800X3D+MSI, 9800X3D+Gigabyte, 8400F+ASUS X870E-E, 9950X3D+ASUS X870E-E)
                // 34a. 7800X3D + MSI MAG B650 TOMAHAWK (sync board, Zen 4, 1-CCD -> ONLY 2 unlocks; omits async_eclk, zen5_curve_shaper, x3d_dual_ccd_parking)
                AppSnapshot snap7800Stock = BuildAdvisorTestSnapshot(
                    "AMD Ryzen 7 7800X3D 8-Core Processor", "Zen4", true, 1, 8,
                    "Micro-Star International Co., Ltd.", "MAG B650 TOMAHAWK WIFI",
                    100.0, "1:1", 3000.0, 3000.0, 2000.0, 1.21, 2, 32, 6000, false, false, false,
                    "BIOS_Current", null, 87.0);
                HardwareAdvisorReport rep7800Stock = HardwareAdvisor.BuildReport(snap7800Stock, new UiPreferences(), false);
                AdvisorUnlockItem u7800Eclk = rep7800Stock.FindUnlock(HardwareAdvisor.UnlockIdAsyncEclk);
                AdvisorUnlockItem u7800Ddr = rep7800Stock.FindUnlock(HardwareAdvisor.UnlockIdDdr5Uclk);
                AdvisorUnlockItem u7800Pbo = rep7800Stock.FindUnlock(HardwareAdvisor.UnlockIdPboPower);
                AdvisorUnlockItem u7800Cs = rep7800Stock.FindUnlock(HardwareAdvisor.UnlockIdZen5CurveShaper);
                AdvisorUnlockItem u7800X3d = rep7800Stock.FindUnlock(HardwareAdvisor.UnlockIdX3dParking);
                OnboardingChecklistStep s7800Pbo = FindOnboardingStep(rep7800Stock, HardwareAdvisor.StepIdPboBoost);
                string qr7800Offline = HardwareAdvisor.BuildBiosPocketQrPayload(snap7800Stock, rep7800Stock, null);
                bool[,] qr7800Mat = QrMatrix.Encode(qr7800Offline);

                bool no7800BclkOrNvmeText = true;
                for (int ui = 0; ui < rep7800Stock.Unlocks.Count; ui++)
                {
                    AdvisorUnlockItem u = rep7800Stock.Unlocks[ui];
                    string combined = (u.Title ?? string.Empty) + " " + (u.ShortSummary ?? string.Empty) + " " + (u.ActionHint ?? string.Empty);
                    if (combined.IndexOf("NVMe", StringComparison.OrdinalIgnoreCase) >= 0 ||
                        combined.IndexOf("BCLK", StringComparison.OrdinalIgnoreCase) >= 0 ||
                        combined.IndexOf("Curve Shaper", StringComparison.OrdinalIgnoreCase) >= 0)
                    {
                        no7800BclkOrNvmeText = false;
                    }
                }

                check(
                    !rep7800Stock.SupportsFmaxBoostOverride &&
                    !rep7800Stock.IsZen5 &&
                    !rep7800Stock.IsDualCcdX3d &&
                    !rep7800Stock.HasAsyncEclk &&
                    string.Equals(rep7800Stock.MbVendor, "MSI", StringComparison.Ordinal) &&
                    string.Equals(rep7800Stock.BiosEntryKey, "Del", StringComparison.Ordinal) &&
                    string.Equals(rep7800Stock.BiosAdvancedHint, "Press F7 for Advanced Mode", StringComparison.Ordinal) &&
                    string.Equals(rep7800Stock.BiosSaveKey, "F10", StringComparison.Ordinal) &&
                    !rep7800Stock.NeedsAnyBiosChange &&
                    rep7800Stock.NeedsBiosChangeCount == 0 &&
                    rep7800Stock.Unlocks.Count == 2 &&
                    u7800Eclk == null &&
                    u7800Cs == null &&
                    u7800X3d == null &&
                    u7800Ddr != null && !u7800Ddr.IsActionable &&
                    u7800Pbo != null && !u7800Pbo.IsActionable && string.Equals(u7800Pbo.BadgeText, "Locked FMax", StringComparison.Ordinal) &&
                    no7800BclkOrNvmeText &&
                    rep7800Stock.OnboardingSteps.Count == 3 &&
                    s7800Pbo != null &&
                    string.Equals(s7800Pbo.PlainTitle, "AMD Boost", StringComparison.Ordinal) &&
                    !s7800Pbo.NeedsBiosChange &&
                    s7800Pbo.TargetValuePill.IndexOf("+200", StringComparison.Ordinal) < 0 &&
                    s7800Pbo.BreadcrumbPills.Length > 0 && string.Equals(s7800Pbo.BreadcrumbPills[0], "OC", StringComparison.Ordinal) &&
                    qr7800Offline.IndexOf("No+200", StringComparison.Ordinal) >= 0 &&
                    qr7800Mat != null && qr7800Mat.GetLength(0) <= 41,
                    "v3_advisor_7800x3d_msi_blissful_ignorance_2_unlocks_and_locked_fmax");

                // 34b. 9800X3D + Gigabyte (sync board, Zen 5, 1-CCD -> 3 unlocks: ddr5 + zen5_curve_shaper + pbo; omits async_eclk & x3d_dual_ccd_parking)
                AppSnapshot snap9800Gb = BuildAdvisorTestSnapshot(
                    "AMD Ryzen 7 9800X3D 8-Core Processor", "Zen5", true, 1, 8,
                    "Gigabyte Technology Co., Ltd.", "B650E AORUS ELITE AX ICE",
                    100.0, "1:2", 3200.0, 1600.0, 2000.0, 1.24, 2, 32, 6400, false, true, false,
                    "BIOS_Current", null, 90.0);
                HardwareAdvisorReport rep9800Gb = HardwareAdvisor.BuildReport(snap9800Gb, new UiPreferences(), false);
                AdvisorUnlockItem u9800Eclk = rep9800Gb.FindUnlock(HardwareAdvisor.UnlockIdAsyncEclk);
                AdvisorUnlockItem u9800Ram = rep9800Gb.FindUnlock(HardwareAdvisor.UnlockIdDdr5Uclk);
                AdvisorUnlockItem u9800Cs = rep9800Gb.FindUnlock(HardwareAdvisor.UnlockIdZen5CurveShaper);
                AdvisorUnlockItem u9800X3d = rep9800Gb.FindUnlock(HardwareAdvisor.UnlockIdX3dParking);
                OnboardingChecklistStep s9800Ram = FindOnboardingStep(rep9800Gb, HardwareAdvisor.StepIdRamExpo);
                OnboardingChecklistStep s9800Pbo = FindOnboardingStep(rep9800Gb, HardwareAdvisor.StepIdPboBoost);
                check(
                    rep9800Gb.IsZen5 &&
                    rep9800Gb.IsX3d &&
                    !rep9800Gb.IsDualCcdX3d &&
                    !rep9800Gb.HasAsyncEclk &&
                    rep9800Gb.SupportsFmaxBoostOverride &&
                    rep9800Gb.HasUclkPenalty &&
                    string.Equals(rep9800Gb.UclkMode, "1:2", StringComparison.Ordinal) &&
                    string.Equals(rep9800Gb.MbVendor, "Gigabyte", StringComparison.Ordinal) &&
                    string.Equals(rep9800Gb.BiosEntryKey, "Del", StringComparison.Ordinal) &&
                    string.IsNullOrEmpty(rep9800Gb.BiosAdvancedHint) &&
                    rep9800Gb.NeedsAnyBiosChange &&
                    rep9800Gb.CurveShaperSupported &&
                    rep9800Gb.Unlocks.Count == 3 &&
                    u9800Eclk == null &&
                    u9800X3d == null &&
                    rep9800Gb.OnboardingSteps.Count == 3 &&
                    u9800Ram != null && u9800Ram.IsActionable && string.Equals(u9800Ram.Status, AdvisorUnlockItem.StatusWarning, StringComparison.Ordinal) &&
                    u9800Ram.BadgeText.IndexOf("1:2", StringComparison.Ordinal) >= 0 &&
                    u9800Cs != null && u9800Cs.IsActionable && string.Equals(u9800Cs.Status, AdvisorUnlockItem.StatusOpportunity, StringComparison.Ordinal) &&
                    s9800Ram != null && s9800Ram.NeedsBiosChange && string.Equals(s9800Ram.LiveVerifyStatus, OnboardingChecklistStep.VerifyActionNeeded, StringComparison.Ordinal) &&
                    s9800Ram.BreadcrumbPills.Length > 0 && string.Equals(s9800Ram.BreadcrumbPills[0], "Tweaker", StringComparison.Ordinal) &&
                    s9800Pbo != null && s9800Pbo.TargetValuePill.IndexOf("+200 MHz", StringComparison.Ordinal) >= 0,
                    "v3_advisor_9800x3d_gigabyte_blissful_ignorance_3_unlocks_and_zen5_curve_shaper");

                // 34c. 8400F + ASUS X870E-E (async board, Zen 4, 1-CCD -> 3 unlocks: async_eclk + ddr5 + pbo; omits zen5_curve_shaper & x3d_dual_ccd_parking)
                //      + 73W thermal PPT uncap toggle + Apply-FinalOverclock.ps1 rewrite + Expert-only UI button
                string pptTestRoot = Path.Combine(tempRoot, "v3_ppt_uncap_8400f");
                string pptStateDir = Path.Combine(pptTestRoot, "state");
                string pptReportsDir = Path.Combine(pptTestRoot, "reports");
                Directory.CreateDirectory(pptStateDir);
                Directory.CreateDirectory(pptReportsDir);
                string pptApplyPath = Path.Combine(pptReportsDir, "Apply-FinalOverclock.ps1");
                StateService.WriteTextAtomic(
                    pptApplyPath,
                    "& $smuCtl set-pbo --ppt 73 --tctl 92\r\n" +
                    "& $smuCtl set-co --map \"0:-1,1:-5,2:-4,3:-5,4:-4,5:-2\"\r\n");

                AppSnapshot snap8400Asus = BuildAdvisorTestSnapshot(
                    "AMD Ryzen 5 8400F 6-Core Processor", "Zen4", false, 1, 6,
                    "ASUSTeK COMPUTER INC.", "ROG STRIX X870E-E GAMING WIFI",
                    104.0, "1:1", 2700.0, 2700.0, 2000.0, 1.20, 2, 64, 5400, false, false, false,
                    "ThermalStepped_73W", 73, 92.0);
                snap8400Asus.DataRoot = pptTestRoot;
                snap8400Asus.StateDir = pptStateDir;
                snap8400Asus.ReportsDir = pptReportsDir;
                snap8400Asus.State.HasState = true;
                snap8400Asus.State.Status = "COMPLETED";
                snap8400Asus.State.Cores.Add(new CoreRecord { LogicalCore = 0, DiscoveredFinalCo = -1, FinalRecommendedCo = -1, HasVerifiedCo = true });
                snap8400Asus.State.Cores.Add(new CoreRecord { LogicalCore = 1, DiscoveredFinalCo = -5, FinalRecommendedCo = -5, HasVerifiedCo = true });
                UiPreferences pptPrefsSimple = new UiPreferences();
                pptPrefsSimple.ExperienceMode = UiPreferences.ExperienceModeSimple;
                pptPrefsSimple.IgnoreThermalPptCapOnApply = false;
                UiPreferences pptPrefsExpertOff = new UiPreferences();
                pptPrefsExpertOff.ExperienceMode = UiPreferences.ExperienceModeExpert;
                pptPrefsExpertOff.IgnoreThermalPptCapOnApply = false;
                HardwareAdvisorReport rep8400Capped = HardwareAdvisor.BuildReport(snap8400Asus, pptPrefsExpertOff, false);
                snap8400Asus.AdvisorReport = rep8400Capped;
                AdvisorUnlockItem u8400Eclk = rep8400Capped.FindUnlock(HardwareAdvisor.UnlockIdAsyncEclk);
                AdvisorUnlockItem u8400Cs = rep8400Capped.FindUnlock(HardwareAdvisor.UnlockIdZen5CurveShaper);
                AdvisorUnlockItem u8400X3d = rep8400Capped.FindUnlock(HardwareAdvisor.UnlockIdX3dParking);
                AdvisorUnlockItem u8400PboCapped = rep8400Capped.FindUnlock(HardwareAdvisor.UnlockIdPboPower);
                OnboardingChecklistStep s8400PboCapped = FindOnboardingStep(rep8400Capped, HardwareAdvisor.StepIdPboBoost);

                string pptErr;
                bool uncapOk = StateService.SetIgnoreThermalPptCapAndApply(snap8400Asus, true, false, out pptErr);
                string scriptUncapped = File.ReadAllText(pptApplyPath, Encoding.UTF8);
                UiPreferences pptPrefsAfterUncap = StateService.LoadUiPreferences(pptStateDir);
                UiPreferences pptPrefsExpertUncap = new UiPreferences();
                pptPrefsExpertUncap.ExperienceMode = UiPreferences.ExperienceModeExpert;
                pptPrefsExpertUncap.IgnoreThermalPptCapOnApply = pptPrefsAfterUncap.IgnoreThermalPptCapOnApply;
                HardwareAdvisorReport rep8400Uncapped = HardwareAdvisor.BuildReport(snap8400Asus, pptPrefsExpertUncap, false);
                AdvisorUnlockItem u8400PboUncapped = rep8400Uncapped.FindUnlock(HardwareAdvisor.UnlockIdPboPower);

                bool recapOk = StateService.SetIgnoreThermalPptCapAndApply(snap8400Asus, false, false, out pptErr);
                string scriptRecapped = File.ReadAllText(pptApplyPath, Encoding.UTF8);

                bool pptUiSimpleHidesBtnOk = false;
                bool pptUiBtnCappedOk = false;
                bool pptUiBtnUncappedOk = false;
                using (MainForm pptForm = new MainForm(resolvedRepo, pptStateDir, true, true))
                {
                    pptForm.ApplyCustomSnapshotForPreview(snap8400Asus, pptPrefsSimple);
                    pptForm.SelectTab(0);
                    RunOffscreenFormAction(pptForm, delegate()
                    {
                        pptUiSimpleHidesBtnOk = !pptForm.IsThermalPptUnlockButtonVisible && !pptForm.IsHeroThermalVisible;
                    });

                    pptForm.ApplyCustomSnapshotForPreview(snap8400Asus, pptPrefsExpertOff);
                    pptForm.SelectTab(0);
                    RunOffscreenFormAction(pptForm, delegate()
                    {
                        pptUiBtnCappedOk = pptForm.IsThermalPptUnlockButtonVisible &&
                            pptForm.IsHeroThermalVisible &&
                            pptForm.ThermalPptUnlockButtonText.IndexOf("73W Cap", StringComparison.Ordinal) >= 0 &&
                            pptForm.ThermalPptUnlockButtonText.IndexOf("Unlock Auto", StringComparison.Ordinal) >= 0;
                    });

                    snap8400Asus.AdvisorReport = rep8400Uncapped;
                    pptForm.ApplyCustomSnapshotForPreview(snap8400Asus, pptPrefsExpertUncap);
                    pptForm.SelectTab(0);
                    RunOffscreenFormAction(pptForm, delegate()
                    {
                        pptUiBtnUncappedOk = pptForm.IsThermalPptUnlockButtonVisible &&
                            pptForm.ThermalPptUnlockButtonText.IndexOf("Auto (Full Board)", StringComparison.Ordinal) >= 0;
                    });
                }

                check(
                    rep8400Capped.HasAsyncEclk &&
                    rep8400Capped.IsEclkActive &&
                    !rep8400Capped.IsZen5 &&
                    !rep8400Capped.IsDualCcdX3d &&
                    rep8400Capped.Unlocks.Count == 3 &&
                    u8400Eclk != null && !u8400Eclk.IsActionable && string.Equals(u8400Eclk.Status, AdvisorUnlockItem.StatusActive, StringComparison.Ordinal) &&
                    u8400Cs == null &&
                    u8400X3d == null &&
                    rep8400Capped.HasThermalPptCap &&
                    rep8400Capped.ThermalPptCapW == 73 &&
                    !rep8400Capped.ThermalPptCapBypassed &&
                    !rep8400Capped.NeedsAnyBiosChange &&
                    s8400PboCapped != null && !s8400PboCapped.NeedsBiosChange && string.Equals(s8400PboCapped.LiveVerifyStatus, OnboardingChecklistStep.VerifyVerified, StringComparison.Ordinal) &&
                    u8400PboCapped != null && u8400PboCapped.IsActionable && string.Equals(u8400PboCapped.Status, AdvisorUnlockItem.StatusWarning, StringComparison.Ordinal) &&
                    uncapOk &&
                    pptPrefsAfterUncap.IgnoreThermalPptCapOnApply &&
                    scriptUncapped.IndexOf("--ppt 73", StringComparison.OrdinalIgnoreCase) < 0 &&
                    scriptUncapped.IndexOf("--tctl 92", StringComparison.OrdinalIgnoreCase) >= 0 &&
                    rep8400Uncapped.ThermalPptCapBypassed &&
                    u8400PboUncapped != null && !u8400PboUncapped.IsActionable && string.Equals(u8400PboUncapped.Status, AdvisorUnlockItem.StatusActive, StringComparison.Ordinal) &&
                    recapOk &&
                    scriptRecapped.IndexOf("--ppt 73", StringComparison.OrdinalIgnoreCase) >= 0 &&
                    pptUiSimpleHidesBtnOk &&
                    pptUiBtnCappedOk &&
                    pptUiBtnUncappedOk,
                    "v3_advisor_8400f_asus_x870ee_blissful_ignorance_3_unlocks_and_73w_ppt_toggle");

                // 34d. 9950X3D + ASUS X870E-E (async board, Zen 5, Dual-CCD X3D -> all 5 unlocks + 4-step checklist + beginner 4800 RAM pre-check)
                AppSnapshot snap9950Asus = BuildAdvisorTestSnapshot(
                    "AMD Ryzen 9 9950X3D 16-Core Processor", "Zen5", true, 2, 16,
                    "ASUSTeK COMPUTER INC.", "ROG STRIX X870E-E GAMING WIFI",
                    100.0, "1:1", 3000.0, 3000.0, 2000.0, 1.22, 2, 64, 6000, false, true, false,
                    "BIOS_Current", null, 90.0);
                HardwareAdvisorReport rep9950 = HardwareAdvisor.BuildReport(snap9950Asus, new UiPreferences(), false);
                AdvisorUnlockItem u9950Eclk = rep9950.FindUnlock(HardwareAdvisor.UnlockIdAsyncEclk);
                AdvisorUnlockItem u9950X3d = rep9950.FindUnlock(HardwareAdvisor.UnlockIdX3dParking);
                AdvisorUnlockItem u9950Cs = rep9950.FindUnlock(HardwareAdvisor.UnlockIdZen5CurveShaper);
                OnboardingChecklistStep s9950Cppc = FindOnboardingStep(rep9950, HardwareAdvisor.StepIdCppcDriver);
                string qr9950Lan = HardwareAdvisor.BuildBiosPocketQrPayload(snap9950Asus, rep9950, "http://192.168.1.66:8484");
                string qr9950Off = HardwareAdvisor.BuildBiosPocketQrPayload(snap9950Asus, rep9950, null);
                bool[,] qr9950OffMat = QrMatrix.Encode(qr9950Off);

                // Beginner 9950X3D (slow 4800 RAM / EXPO off + PBO off + CO=0) -> 3/4 need BIOS change, Starting Curve clean!
                AppSnapshot snap9950Beginner = BuildAdvisorTestSnapshot(
                    "AMD Ryzen 9 9950X3D 16-Core Processor", "Zen5", true, 2, 16,
                    "ASUSTeK COMPUTER INC.", "ROG STRIX X870E-E GAMING WIFI",
                    100.0, "1:1", 2400.0, 2400.0, 1800.0, 1.05, 2, 64, 4800, false, true, false,
                    "BIOS_Current", null, 90.0);
                snap9950Beginner.LiveCpu.ExpoActive = false;
                snap9950Beginner.State.Hardware.ExpoActive = false;
                HardwareAdvisorReport rep9950Beg = HardwareAdvisor.BuildReport(snap9950Beginner, new UiPreferences(), false);
                OnboardingChecklistStep begRam = FindOnboardingStep(rep9950Beg, HardwareAdvisor.StepIdRamExpo);
                OnboardingChecklistStep begPbo = FindOnboardingStep(rep9950Beg, HardwareAdvisor.StepIdPboBoost);
                OnboardingChecklistStep begCo = FindOnboardingStep(rep9950Beg, HardwareAdvisor.StepIdResetCo);

                check(
                    rep9950.IsZen5 &&
                    rep9950.IsX3d &&
                    rep9950.IsDualCcdX3d &&
                    rep9950.SupportsFmaxBoostOverride &&
                    rep9950.HasAsyncEclk &&
                    !rep9950.IsEclkActive &&
                    rep9950.CurveShaperSupported &&
                    string.Equals(rep9950.BiosEntryKey, "Del or F2", StringComparison.Ordinal) &&
                    string.Equals(rep9950.BiosAdvancedHint, "Press F7 for Advanced Mode", StringComparison.Ordinal) &&
                    string.Equals(rep9950.BiosSaveKey, "F10", StringComparison.Ordinal) &&
                    rep9950.Unlocks.Count == 5 &&
                    rep9950.OnboardingSteps.Count == 4 &&
                    u9950Eclk != null && u9950Eclk.IsActionable && string.Equals(u9950Eclk.Status, AdvisorUnlockItem.StatusOpportunity, StringComparison.Ordinal) &&
                    u9950X3d != null && u9950X3d.IsActionable && string.Equals(u9950X3d.Status, AdvisorUnlockItem.StatusOpportunity, StringComparison.Ordinal) &&
                    u9950Cs != null && u9950Cs.IsActionable && string.Equals(u9950Cs.Status, AdvisorUnlockItem.StatusOpportunity, StringComparison.Ordinal) &&
                    s9950Cppc != null &&
                    s9950Cppc.StepNumber == 4 &&
                    string.Equals(s9950Cppc.TargetValuePill, "Auto / Driver", StringComparison.Ordinal) &&
                    s9950Cppc.BreadcrumbPills.Length >= 3 &&
                    string.Equals(qr9950Lan, "http://192.168.1.66:8484/?view=bios", StringComparison.Ordinal) &&
                    Encoding.UTF8.GetByteCount(qr9950Off) <= 130 &&
                    qr9950Off.IndexOf("4)CPPC=Driver", StringComparison.Ordinal) >= 0 &&
                    qr9950OffMat != null && qr9950OffMat.GetLength(0) <= 41 &&
                    rep9950Beg.NeedsAnyBiosChange &&
                    rep9950Beg.NeedsBiosChangeCount == 2 &&
                    begRam != null && begRam.NeedsBiosChange && begRam.PlainStatusText.IndexOf("4800", StringComparison.Ordinal) >= 0 &&
                    begPbo != null && begPbo.NeedsBiosChange &&
                    begCo != null && !begCo.NeedsBiosChange && begCo.PlainStatusText.IndexOf("Clean", StringComparison.OrdinalIgnoreCase) >= 0,
                    "v3_advisor_9950x3d_asus_all_5_unlocks_and_beginner_precheck");

                // 35. v3 Untuned snapshot auto-opens Setup Guide; completed snapshot opens My Curve; dismissed stays on My Curve
                string v3UntunedDir = Path.Combine(tempRoot, "v3_auto_untuned");
                Directory.CreateDirectory(v3UntunedDir);
                bool untunedOpensGuide = false;
                using (MainForm fUntuned = new MainForm(resolvedRepo, v3UntunedDir, false, true))
                {
                    untunedOpensGuide = fUntuned.IsGuidedSetupVisible;
                }

                string v3CompletedDir = Path.Combine(tempRoot, "v3_auto_completed");
                Directory.CreateDirectory(v3CompletedDir);
                string compLiveJson = string.Format(
                    CultureInfo.InvariantCulture,
                    "{{\"status\":\"COMPLETED\",\"profileName\":\"Standard\",\"safetyBufferCo\":2,\"userSafetyAddCo\":0,\"hardware\":{{\"cpuName\":\"{0}\",\"cpuid\":\"{1}\",\"physicalCores\":{2},\"ccds\":1,\"isX3d\":false,\"effectiveMaxTempC\":92}},\"cores\":{{\"0\":{{\"logicalCore\":0,\"physicalSlot\":0,\"ccd\":0,\"discoveredFinalCo\":-20,\"finalRecommendedCo\":-20}}}}}}",
                    escapedCpu,
                    liveCpuNow.Cpuid ?? string.Empty,
                    liveCpuNow.PhysicalCores > 0 ? liveCpuNow.PhysicalCores : 6);
                StateService.WriteTextAtomic(Path.Combine(v3CompletedDir, "state.json"), compLiveJson);
                bool completedOpensCurve = false;
                using (MainForm fComp = new MainForm(resolvedRepo, v3CompletedDir, false, true))
                {
                    completedOpensCurve = !fComp.IsGuidedSetupVisible;
                }

                UiPreferences dismissedPrefs = new UiPreferences();
                dismissedPrefs.OnboardingDismissed = true;
                StateService.SaveUiPreferences(v3UntunedDir, dismissedPrefs);
                bool dismissedOpensCurve = false;
                using (MainForm fDismissed = new MainForm(resolvedRepo, v3UntunedDir, false, true))
                {
                    dismissedOpensCurve = !fDismissed.IsGuidedSetupVisible;
                }
                check(untunedOpensGuide && completedOpensCurve && dismissedOpensCurve, "v3_untuned_opens_setup_guide_and_completed_opens_my_curve");

                // 36. v3.1 Simple vs Expert mode toggle persists to ui_preferences.json (all 4 time spans visible in both; Run A/B Bench, Thermal hero & BIOS Unlocks gated to Expert)
                string v3ModeDir = Path.Combine(tempRoot, "v3_mode_toggle");
                Directory.CreateDirectory(v3ModeDir);
                StateService.WriteTextAtomic(Path.Combine(v3ModeDir, "state.json"), compLiveJson);
                bool modeDefaultSimple = false;
                bool simpleHidesExpertControls = false;
                bool expertShowsControlsAndPersists = false;
                bool relaunchRestoresExpert = false;
                bool switchBackToSimplePersists = false;

                using (MainForm fMode = new MainForm(resolvedRepo, v3ModeDir, false, true))
                {
                    modeDefaultSimple = string.Equals(fMode.CurrentExperienceMode, UiPreferences.ExperienceModeSimple, StringComparison.Ordinal);
                    fMode.SelectTab(1);
                    RunOffscreenFormAction(fMode, delegate()
                    {
                        Control abBtn = FindChildByText(fMode, "Run A/B Bench");
                        SpeedProfileCard fwCard = FindSpeedCardByProfileKey(fMode, "FullWeek");
                        simpleHidesExpertControls = (abBtn != null && !abBtn.Visible) &&
                            (fwCard != null && fwCard.Visible) &&
                            fMode.VisibleSpeedCardCount == 4 &&
                            !fMode.IsHeroThermalVisible &&
                            fMode.IsBiosSimplePocketLayout;
                    });

                    fMode.SetExperienceMode(UiPreferences.ExperienceModeExpert);
                    UiPreferences persistedExp = StateService.LoadUiPreferences(v3ModeDir);
                    RunOffscreenFormAction(fMode, delegate()
                    {
                        Control abBtn = FindChildByText(fMode, "Run A/B Bench");
                        SpeedProfileCard fwCard = FindSpeedCardByProfileKey(fMode, "FullWeek");
                        expertShowsControlsAndPersists =
                            string.Equals(fMode.CurrentExperienceMode, UiPreferences.ExperienceModeExpert, StringComparison.Ordinal) &&
                            string.Equals(persistedExp.ExperienceMode, UiPreferences.ExperienceModeExpert, StringComparison.Ordinal) &&
                            (abBtn != null && abBtn.Visible) &&
                            (fwCard != null && fwCard.Visible) &&
                            fMode.VisibleSpeedCardCount == 4 &&
                            !fMode.IsBiosSimplePocketLayout;
                    });
                }

                using (MainForm fModeReopen = new MainForm(resolvedRepo, v3ModeDir, false, true))
                {
                    relaunchRestoresExpert = string.Equals(fModeReopen.CurrentExperienceMode, UiPreferences.ExperienceModeExpert, StringComparison.Ordinal);
                    fModeReopen.SelectTab(1);
                    fModeReopen.SetExperienceMode(UiPreferences.ExperienceModeSimple);
                    UiPreferences persistedSimple = StateService.LoadUiPreferences(v3ModeDir);
                    RunOffscreenFormAction(fModeReopen, delegate()
                    {
                        Control abBtn = FindChildByText(fModeReopen, "Run A/B Bench");
                        SpeedProfileCard fwCard = FindSpeedCardByProfileKey(fModeReopen, "FullWeek");
                        switchBackToSimplePersists =
                            string.Equals(fModeReopen.CurrentExperienceMode, UiPreferences.ExperienceModeSimple, StringComparison.Ordinal) &&
                            string.Equals(persistedSimple.ExperienceMode, UiPreferences.ExperienceModeSimple, StringComparison.Ordinal) &&
                            (abBtn != null && !abBtn.Visible) &&
                            (fwCard != null && fwCard.Visible) &&
                            fModeReopen.VisibleSpeedCardCount == 4 &&
                            fModeReopen.IsBiosSimplePocketLayout;
                    });
                }
                check(
                    modeDefaultSimple &&
                    simpleHidesExpertControls &&
                    expertShowsControlsAndPersists &&
                    relaunchRestoresExpert &&
                    switchBackToSimplePersists,
                    "v3_simple_vs_expert_mode_persistence_and_visibility");

                // 37. v3.1 All 3 Wizard steps (SetWizardStep 1/2/3), tab-bar hidden during Wizard, all-green Step 1 CTA, and BIOS Guide Pocket-Guide layout in Simple mode
                string v3WizDir = Path.Combine(tempRoot, "v31_wizard_steps");
                Directory.CreateDirectory(v3WizDir);
                UiPreferences v3SimplePrefs = new UiPreferences { ExperienceMode = UiPreferences.ExperienceModeSimple };
                UiPreferences v3ExpertPrefs = new UiPreferences { ExperienceMode = UiPreferences.ExperienceModeExpert };
                snap9950Beginner.State.IsSampleShowcase = true;
                snap9950Beginner.AdvisorReport = rep9950Beg;
                snap7800Stock.State.IsSampleShowcase = true;
                snap7800Stock.AdvisorReport = rep7800Stock;

                bool wizStep1Ok = false;
                bool wizStep2Ok = false;
                bool wizStep3Ok = false;
                bool wizAllGreenStep1Ok = false;
                bool wizExitTabBarOk = false;
                bool biosSimplePocketOk = false;
                bool biosExpertUnlocksOk = false;

                using (MainForm wizForm = new MainForm(resolvedRepo, v3WizDir, true, true))
                {
                    wizForm.ApplyCustomSnapshotForPreview(snap9950Beginner, v3SimplePrefs);
                    wizForm.SetWizardStep(1);
                    RunOffscreenFormAction(wizForm, delegate()
                    {
                        wizStep1Ok = wizForm.IsGuidedSetupVisible &&
                            wizForm.CurrentWizardStep == 1 &&
                            !wizForm.IsTabBarVisible &&
                            !wizForm.IsExperienceToggleVisible &&
                            wizForm.WizardPrimaryCtaText.IndexOf("BIOS", StringComparison.OrdinalIgnoreCase) >= 0;
                    });

                    wizForm.SetWizardStep(2);
                    RunOffscreenFormAction(wizForm, delegate()
                    {
                        wizStep2Ok = wizForm.IsGuidedSetupVisible &&
                            wizForm.CurrentWizardStep == 2 &&
                            !wizForm.IsTabBarVisible &&
                            !wizForm.IsExperienceToggleVisible &&
                            string.Equals(wizForm.WizardPrimaryCtaText, "Skip BIOS Setup...", StringComparison.Ordinal);
                    });

                    wizForm.SetWizardStep(3);
                    RunOffscreenFormAction(wizForm, delegate()
                    {
                        wizStep3Ok = wizForm.IsGuidedSetupVisible &&
                            wizForm.CurrentWizardStep == 3 &&
                            !wizForm.IsTabBarVisible &&
                            !wizForm.IsExperienceToggleVisible &&
                            wizForm.WizardPrimaryCtaText.IndexOf("Let It Rip", StringComparison.OrdinalIgnoreCase) >= 0;
                    });

                    wizForm.ApplyCustomSnapshotForPreview(snap7800Stock, v3SimplePrefs);
                    wizForm.SetWizardStep(1);
                    RunOffscreenFormAction(wizForm, delegate()
                    {
                        wizAllGreenStep1Ok = wizForm.IsGuidedSetupVisible &&
                            wizForm.CurrentWizardStep == 1 &&
                            !wizForm.IsTabBarVisible &&
                            string.Equals(wizForm.WizardPrimaryCtaText, "Pick Your Undervolt →", StringComparison.Ordinal);
                    });

                    snap9950Asus.State.IsSampleShowcase = true;
                    snap9950Asus.State.HasState = true;
                    snap9950Asus.State.Status = "COMPLETED";
                    snap9950Asus.State.Cores.Add(new CoreRecord { LogicalCore = 0, Ccd = 0, CcdLabel = "CCD 0 (V-Cache)", DiscoveredFinalCo = -24, FinalRecommendedCo = -24, HasVerifiedCo = true });
                    snap9950Asus.State.Cores.Add(new CoreRecord { LogicalCore = 8, Ccd = 1, CcdLabel = "CCD 1 (Freq)", DiscoveredFinalCo = -18, FinalRecommendedCo = -18, HasVerifiedCo = true });
                    snap9950Asus.AdvisorReport = HardwareAdvisor.BuildReport(snap9950Asus, v3SimplePrefs, false);

                    wizForm.ApplyCustomSnapshotForPreview(snap9950Asus, v3SimplePrefs);
                    wizForm.SelectTab(0);
                    RunOffscreenFormAction(wizForm, delegate()
                    {
                        wizExitTabBarOk = !wizForm.IsGuidedSetupVisible &&
                            wizForm.IsTabBarVisible &&
                            wizForm.IsExperienceToggleVisible &&
                            !wizForm.IsHeroThermalVisible;
                    });

                    wizForm.SelectTab(3);
                    RunOffscreenFormAction(wizForm, delegate()
                    {
                        biosSimplePocketOk = wizForm.IsTabBarVisible && wizForm.IsBiosSimplePocketLayout;
                    });

                    wizForm.ApplyCustomSnapshotForPreview(snap9950Asus, v3ExpertPrefs);
                    wizForm.SelectTab(3);
                    RunOffscreenFormAction(wizForm, delegate()
                    {
                        biosExpertUnlocksOk = wizForm.IsTabBarVisible && !wizForm.IsBiosSimplePocketLayout;
                    });
                }

                check(
                    wizStep1Ok &&
                    wizStep2Ok &&
                    wizStep3Ok &&
                    wizAllGreenStep1Ok &&
                    wizExitTabBarOk &&
                    biosSimplePocketOk &&
                    biosExpertUnlocksOk,
                    "v31_wizard_3steps_tabbar_hidden_and_simple_bios_pocket_layout");

                // 38. v3.1 Offscreen render of all 3 Wizard steps, Simple My Curve/Tune/BIOS Guide, Expert BIOS & Unlocks + Win11 dark chrome frame leaks <= 2 GDI handles
                string v3RenderDir = Path.Combine(tempRoot, "v3_render_gdi");
                Directory.CreateDirectory(v3RenderDir);

                // Warm up one offscreen render across all wizard & tab layouts before measuring GDI delta
                using (MainForm warmForm = new MainForm(resolvedRepo, v3RenderDir, true, true))
                {
                    warmForm.ApplyCustomSnapshotForPreview(snap9950Beginner, v3SimplePrefs);
                    for (int ws = 1; ws <= 3; ws++)
                    {
                        warmForm.SetWizardStep(ws);
                        using (Bitmap warmBmp = warmForm.RenderFullScreenshotBitmap())
                        using (Bitmap warmFrame = Program.RenderWin11DarkChromeFrame(warmBmp, warmForm.Text, DarkTheme.AccentCyan))
                        {
                            if (warmFrame.Width < 1140 || warmFrame.Height < 760)
                            {
                                throw new InvalidOperationException("Framed preview below 1140x760.");
                            }
                        }
                    }
                    warmForm.ApplyCustomSnapshotForPreview(snap9950Asus, v3SimplePrefs);
                    warmForm.SelectTab(3);
                    using (Bitmap warmBios = warmForm.RenderFullScreenshotBitmap()) { if (warmBios.Width != 1080) throw new InvalidOperationException("Unexpected width."); }
                    warmForm.ApplyCustomSnapshotForPreview(snap9950Asus, v3ExpertPrefs);
                    warmForm.SelectTab(3);
                    using (Bitmap warmExpBios = warmForm.RenderFullScreenshotBitmap()) { if (warmExpBios.Width != 1080) throw new InvalidOperationException("Unexpected width."); }
                }

                uint gdiV3Before = NativeMethods.GetGuiResources(procHandle, NativeMethods.GR_GDIOBJECTS);
                bool v3Wiz1RenderOk = false;
                bool v3Wiz2RenderOk = false;
                bool v3Wiz3RenderOk = false;
                bool v3SimpleRenderOk = false;
                bool v3BiosSimpleRenderOk = false;
                bool v3ExpertRenderOk = false;
                bool v3FramedRenderOk = false;
                using (MainForm v3Form = new MainForm(resolvedRepo, v3RenderDir, true, true))
                {
                    v3Form.ApplyCustomSnapshotForPreview(snap9950Beginner, v3SimplePrefs);
                    v3Form.SetWizardStep(1);
                    using (Bitmap bW1 = v3Form.RenderFullScreenshotBitmap())
                    using (Bitmap bW1Frame = Program.RenderWin11DarkChromeFrame(bW1, v3Form.Text, DarkTheme.AccentCyan))
                    {
                        v3Wiz1RenderOk = HasRenderedUiContent(bW1);
                        v3FramedRenderOk = bW1Frame.Width == 1140 && bW1Frame.Height == 802;
                    }

                    v3Form.SetWizardStep(2);
                    using (Bitmap bW2 = v3Form.RenderFullScreenshotBitmap())
                    {
                        v3Wiz2RenderOk = HasRenderedUiContent(bW2);
                    }

                    v3Form.SetWizardStep(3);
                    using (Bitmap bW3 = v3Form.RenderFullScreenshotBitmap())
                    {
                        v3Wiz3RenderOk = HasRenderedUiContent(bW3);
                    }

                    v3Form.ApplyCustomSnapshotForPreview(snap9950Asus, v3SimplePrefs);
                    v3Form.SelectTab(0);
                    using (Bitmap bSimpleTab0 = v3Form.RenderFullScreenshotBitmap())
                    {
                        v3Form.SelectTab(1);
                        using (Bitmap bSimpleTab1 = v3Form.RenderFullScreenshotBitmap())
                        {
                            v3SimpleRenderOk = HasRenderedUiContent(bSimpleTab0) && HasRenderedUiContent(bSimpleTab1);
                        }
                    }

                    v3Form.SelectTab(3);
                    using (Bitmap bBiosSimple = v3Form.RenderFullScreenshotBitmap())
                    {
                        v3BiosSimpleRenderOk = HasRenderedUiContent(bBiosSimple);
                    }

                    v3Form.ApplyCustomSnapshotForPreview(snap9950Asus, v3ExpertPrefs);
                    v3Form.SelectTab(3);
                    using (Bitmap bExpertTab3 = v3Form.RenderFullScreenshotBitmap())
                    {
                        v3Form.SelectTab(1);
                        using (Bitmap bExpertTab1 = v3Form.RenderFullScreenshotBitmap())
                        {
                            v3ExpertRenderOk = HasRenderedUiContent(bExpertTab3) && HasRenderedUiContent(bExpertTab1);
                        }
                    }
                }
                uint gdiV3After = NativeMethods.GetGuiResources(procHandle, NativeMethods.GR_GDIOBJECTS);
                int gdiV3Delta = (int)gdiV3After - (int)gdiV3Before;
                check(
                    v3Wiz1RenderOk &&
                    v3Wiz2RenderOk &&
                    v3Wiz3RenderOk &&
                    v3SimpleRenderOk &&
                    v3BiosSimpleRenderOk &&
                    v3ExpertRenderOk &&
                    v3FramedRenderOk &&
                    gdiV3Delta <= 2,
                    "v3_offscreen_render_wizard_simple_expert_bios_no_gdi_leak");

                // 39. v3.2 BIOS skip gate muted button, BiosSkipWarningDialog (RAM vs non-RAM + GDI), post-skip Simple fixes nudge,
                //     and redesigned 2-column Expert Tab 3 (3 unlock categories + Platform & BIOS / Tune History renders + GDI)
                string v32TestDir = Path.Combine(tempRoot, "v32_ux_checks");
                Directory.CreateDirectory(v32TestDir);

                bool v32Step2MutedGateOk = false;
                bool v32PostSkipNudgeOk = false;
                UiPreferences v32PostSkipPrefs = new UiPreferences();
                v32PostSkipPrefs.ExperienceMode = UiPreferences.ExperienceModeSimple;
                v32PostSkipPrefs.OnboardingDismissed = true;

                using (MainForm v32Form = new MainForm(resolvedRepo, v32TestDir, true, true))
                {
                    bool begStep2Muted = false;
                    v32Form.ApplyCustomSnapshotForPreview(snap9950Beginner, v3SimplePrefs);
                    v32Form.SetWizardStep(2);
                    RunOffscreenFormAction(v32Form, delegate()
                    {
                        begStep2Muted = v32Form.IsWizardNextMutedGated &&
                            v32Form.WizardPrimaryCtaText.IndexOf("Skip BIOS Setup", StringComparison.Ordinal) >= 0;
                    });

                    bool greenStep2Bright = false;
                    v32Form.ApplyCustomSnapshotForPreview(snap7800Stock, v3SimplePrefs);
                    v32Form.SetWizardStep(2);
                    RunOffscreenFormAction(v32Form, delegate()
                    {
                        greenStep2Bright = !v32Form.IsWizardNextMutedGated &&
                            v32Form.WizardPrimaryCtaText.IndexOf("Pick Your Undervolt", StringComparison.Ordinal) >= 0;
                    });
                    v32Step2MutedGateOk = begStep2Muted && greenStep2Bright;

                    // Post-skip untuned 9950X3D on Tab 3 Simple mode -> "Fix RAM in BIOS" + Recommended BIOS Fixes mode auto-shown
                    v32Form.ApplyCustomSnapshotForPreview(snap9950Beginner, v32PostSkipPrefs);
                    v32Form.SelectTab(3);
                    RunOffscreenFormAction(v32Form, delegate()
                    {
                        Control tab3AttnBtn = FindChildByText(v32Form, "BIOS Guide  !");
                        v32PostSkipNudgeOk = !v32Form.IsGuidedSetupVisible &&
                            string.Equals(v32Form.SetupGuideButtonText, "Fix RAM in BIOS", StringComparison.Ordinal) &&
                            v32Form.IsBiosShowingSimpleFixes &&
                            tab3AttnBtn != null;
                    });
                }

                // 39b. BiosSkipWarningDialog.BuildGateInfo (unfixed RAM vs non-RAM BIOS steps) & RenderDialogBitmap GDI discipline
                BiosSkipGateInfo gateRam = BiosSkipWarningDialog.BuildGateInfo(rep9950Beg, false);
                BiosSkipGateInfo gateRamLaunch = BiosSkipWarningDialog.BuildGateInfo(rep9950Beg, true);
                BiosSkipGateInfo gateNonRam = BiosSkipWarningDialog.BuildGateInfo(rep9950, false);
                BiosSkipGateInfo gateAllGreen = BiosSkipWarningDialog.BuildGateInfo(rep7800Stock, false);

                bool v32GateInfoOk =
                    gateRam.ShouldWarn &&
                    gateRam.IsRamUnfixed &&
                    string.Equals(gateRam.BadgeText, "⚠ MEMORY SPEED (EXPO) NOT SET", StringComparison.Ordinal) &&
                    string.Equals(gateRam.TitleText, "Your RAM is still running slow!", StringComparison.Ordinal) &&
                    string.Equals(gateRam.Bullet1, "You'll have to re-do your tune later.", StringComparison.Ordinal) &&
                    string.IsNullOrEmpty(gateRam.Bullet2) &&
                    gateRamLaunch.ShouldWarn &&
                    gateRamLaunch.IsRamUnfixed &&
                    gateRamLaunch.SkipButtonText.IndexOf("Start Tune", StringComparison.OrdinalIgnoreCase) >= 0 &&
                    gateNonRam.ShouldWarn &&
                    !gateNonRam.IsRamUnfixed &&
                    string.Equals(gateNonRam.BadgeText, "⚠ QUICK BIOS SETTINGS WAITING", StringComparison.Ordinal) &&
                    string.Equals(gateNonRam.TitleText, "Quick BIOS boost still turned off!", StringComparison.Ordinal) &&
                    string.Equals(gateNonRam.Bullet1, "Restarting takes 1 minute and gives you better results.", StringComparison.Ordinal) &&
                    string.IsNullOrEmpty(gateNonRam.Bullet2) &&
                    !gateAllGreen.ShouldWarn &&
                    !gateAllGreen.IsRamUnfixed;

                // Warm up dialog offscreen render before measuring GDI handle delta
                using (BiosSkipWarningDialog warmDlg = new BiosSkipWarningDialog(rep9950Beg, false))
                using (Bitmap warmDlgBmp = warmDlg.RenderDialogBitmap())
                {
                    if (warmDlgBmp == null || warmDlgBmp.Width != 496 || warmDlgBmp.Height != 214)
                    {
                        throw new InvalidOperationException("Unexpected BiosSkipWarningDialog bitmap size.");
                    }
                }
                uint gdiSkipDlgBefore = NativeMethods.GetGuiResources(procHandle, NativeMethods.GR_GDIOBJECTS);
                bool v32SkipDlgRenderOk = false;
                using (BiosSkipWarningDialog ramDlg = new BiosSkipWarningDialog(rep9950Beg, false))
                using (Bitmap ramDlgBmp = ramDlg.RenderDialogBitmap())
                using (BiosSkipWarningDialog nonRamDlg = new BiosSkipWarningDialog(rep9950, true))
                using (Bitmap nonRamDlgBmp = nonRamDlg.RenderDialogBitmap())
                {
                    v32SkipDlgRenderOk = !ramDlg.SkipConfirmed &&
                        HasDialogRenderedContent(ramDlgBmp, 496, 214) &&
                        HasDialogRenderedContent(nonRamDlgBmp, 496, 214);
                }
                uint gdiSkipDlgAfter = NativeMethods.GetGuiResources(procHandle, NativeMethods.GR_GDIOBJECTS);
                int gdiSkipDlgDelta = (int)gdiSkipDlgAfter - (int)gdiSkipDlgBefore;

                // 39d. Redesigned 2-column Expert Tab 3 (1:2 RAM warning + 3 bonus unlocks + 1 good) in Platform & BIOS + Tune History modes
                AppSnapshot snap9950Expert3Cat = BuildAdvisorTestSnapshot(
                    "AMD Ryzen 9 9950X3D 16-Core Processor", "Zen5", true, 2, 16,
                    "ASUSTeK COMPUTER INC.", "ROG STRIX X870E-E GAMING WIFI",
                    100.0, "1:2", 3200.0, 1600.0, 2000.0, 1.22, 2, 64, 6400, false, true, false,
                    "Motherboard (Auto)", null, 90.0);
                snap9950Expert3Cat.LiveCpu.FusedPowerLimitW = 200;
                snap9950Expert3Cat.LiveCpu.ConfiguredPowerLimitW = 230;
                snap9950Expert3Cat.LiveCpu.ExpoActive = true;
                snap9950Expert3Cat.State.Hardware.FusedPowerLimitW = 200;
                snap9950Expert3Cat.State.Hardware.ConfiguredPowerLimitW = 230;
                snap9950Expert3Cat.State.Hardware.ExpoActive = true;
                snap9950Expert3Cat.State.IsSampleShowcase = true;
                snap9950Expert3Cat.State.HasState = true;
                snap9950Expert3Cat.State.Status = "COMPLETED";
                snap9950Expert3Cat.State.ProfileName = "Overnight";
                snap9950Expert3Cat.CpuMatch = new CpuMatchResult { Matches = true, Reason = string.Empty };
                for (int ci = 0; ci < 16; ci++)
                {
                    int coVal = -24 + (ci % 7);
                    snap9950Expert3Cat.State.Cores.Add(new CoreRecord
                    {
                        LogicalCore = ci,
                        Ccd = ci < 8 ? 0 : 1,
                        CcdLabel = ci < 8 ? "CCD 0 (V-Cache)" : "CCD 1 (Freq)",
                        DiscoveredFinalCo = coVal,
                        FinalRecommendedCo = coVal,
                        HasVerifiedCo = true
                    });
                }
                snap9950Expert3Cat.RunHistory.Add(new RunHistoryEntry
                {
                    Id = "v32-9950-overnight",
                    CompletedUtc = "2026-12-18T02:15:00Z",
                    ProfileName = "Overnight",
                    CpuName = snap9950Expert3Cat.State.Hardware.CpuName,
                    PhysicalCores = 16,
                    AvgFinalCo = -21.5,
                    CoMap = "0:-24,1:-23",
                    SoakHours = 3.0,
                    SiliconTier = "Platinum Silicon",
                    BclkMhz = 100.0,
                    TruePeakFmaxMhz = 5950,
                    PeakTempC = 82.4
                });
                snap9950Expert3Cat.RunHistory.Add(new RunHistoryEntry
                {
                    Id = "v32-9950-standard",
                    CompletedUtc = "2026-12-16T21:10:00Z",
                    ProfileName = "Standard",
                    CpuName = snap9950Expert3Cat.State.Hardware.CpuName,
                    PhysicalCores = 16,
                    AvgFinalCo = -19.0,
                    CoMap = "0:-21,1:-20",
                    SoakHours = 0.75,
                    SiliconTier = "Gold Silicon",
                    BclkMhz = 100.0,
                    TruePeakFmaxMhz = 5950,
                    PeakTempC = 84.1
                });
                snap9950Expert3Cat.AdvisorReport = HardwareAdvisor.BuildReport(snap9950Expert3Cat, v3ExpertPrefs, false);

                int exp3WarnCount = 0;
                int exp3OppCount = 0;
                int exp3GoodCount = 0;
                for (int ui = 0; ui < snap9950Expert3Cat.AdvisorReport.Unlocks.Count; ui++)
                {
                    string uSt = snap9950Expert3Cat.AdvisorReport.Unlocks[ui].Status;
                    if (string.Equals(uSt, AdvisorUnlockItem.StatusWarning, StringComparison.OrdinalIgnoreCase)) exp3WarnCount++;
                    else if (string.Equals(uSt, AdvisorUnlockItem.StatusOpportunity, StringComparison.OrdinalIgnoreCase)) exp3OppCount++;
                    else exp3GoodCount++;
                }
                bool v32Expert3CatsOk = (exp3WarnCount == 1 && exp3OppCount == 3 && exp3GoodCount == 1);

                // Warm up Expert Tab 3 both modes before measuring GDI handle delta
                using (MainForm warmExp3 = new MainForm(resolvedRepo, v32TestDir, true, true))
                {
                    warmExp3.ApplyCustomSnapshotForPreview(snap9950Expert3Cat, v3ExpertPrefs);
                    warmExp3.SelectTab(3);
                    using (Bitmap wb1 = warmExp3.RenderFullScreenshotBitmap()) { if (wb1.Width != 1080) throw new InvalidOperationException("Unexpected Expert Tab 3 width."); }
                    InvokeControlClick(FindChildByText(warmExp3, "Tune History (2)"));
                    using (Bitmap wb2 = warmExp3.RenderFullScreenshotBitmap()) { if (wb2.Width != 1080) throw new InvalidOperationException("Unexpected Expert Tab 3 history width."); }
                }

                uint gdiExp3Before = NativeMethods.GetGuiResources(procHandle, NativeMethods.GR_GDIOBJECTS);
                bool v32ExpertTab3RenderOk = false;
                using (MainForm exp3Form = new MainForm(resolvedRepo, v32TestDir, true, true))
                {
                    exp3Form.ApplyCustomSnapshotForPreview(snap9950Expert3Cat, v3ExpertPrefs);
                    exp3Form.SelectTab(3);
                    Control histBtn = FindChildByText(exp3Form, "Tune History (2)");
                    Control unlocksBtn = FindChildByText(exp3Form, "Platform & BIOS");
                    bool titlePlatformOk = FindChildByText(exp3Form, "Platform Health & BIOS") != null;

                    using (Bitmap bmpPlatform = exp3Form.RenderFullScreenshotBitmap())
                    {
                        InvokeControlClick(histBtn);
                        bool titleHistoryOk = FindChildByText(exp3Form, "Completed Tune History") != null;
                        using (Bitmap bmpHistory = exp3Form.RenderFullScreenshotBitmap())
                        {
                            InvokeControlClick(unlocksBtn);
                            bool titleRestoredOk = FindChildByText(exp3Form, "Platform Health & BIOS") != null;
                            int diffPixels = 0;
                            for (int py = 180; py < 660; py += 16)
                            {
                                for (int px = 40; px < 1040; px += 24)
                                {
                                    if (bmpPlatform.GetPixel(px, py) != bmpHistory.GetPixel(px, py)) diffPixels++;
                                }
                            }
                            v32ExpertTab3RenderOk =
                                histBtn != null &&
                                unlocksBtn != null &&
                                titlePlatformOk &&
                                titleHistoryOk &&
                                titleRestoredOk &&
                                HasRenderedUiContent(bmpPlatform) &&
                                HasRenderedUiContent(bmpHistory) &&
                                diffPixels > 15;
                        }
                    }
                }
                uint gdiExp3After = NativeMethods.GetGuiResources(procHandle, NativeMethods.GR_GDIOBJECTS);
                int gdiExp3Delta = (int)gdiExp3After - (int)gdiExp3Before;

                check(
                    v32Step2MutedGateOk &&
                    v32GateInfoOk &&
                    v32SkipDlgRenderOk &&
                    gdiSkipDlgDelta <= 2 &&
                    v32PostSkipNudgeOk &&
                    v32Expert3CatsOk &&
                    v32ExpertTab3RenderOk &&
                    gdiExp3Delta <= 2,
                    "v32_bios_skip_gate_dialog_post_skip_nudge_and_expert_categories");

                // 40. v3.4 Simple BIOS Guide 6C/16C/24C/32C core grid fit & GDI, SmuCtl fusedLimits mW normalization & stock reset-cs,
                //     smart VSOC sweet-spot / Zen 5 auto Curve Shaper copy, and Expert-only Test RAM & IMC (5m) button
                BiosGuideInfo v34AsusGuide = StateService.ResolveVendorBiosGuide("ASUS", "ROG STRIX X870E-E GAMING WIFI");
                HardwareAdvisorReport v34CleanRep = new HardwareAdvisorReport();
                v34CleanRep.MbVendor = "ASUS";
                v34CleanRep.BiosEntryKey = "Del or F2";
                v34CleanRep.BiosAdvancedHint = "Press F7 for Advanced Mode";
                v34CleanRep.BiosSaveKey = "F10";
                v34CleanRep.NeedsAnyBiosChange = false;

                // Warm up BiosBreadcrumbCard offscreen render before measuring GDI handle delta
                using (BiosBreadcrumbCard warmBiosCard = new BiosBreadcrumbCard())
                using (Bitmap warmBiosBmp = new Bitmap(604, 514))
                {
                    warmBiosCard.Size = new Size(604, 514);
                    List<CoreRecord> warmCores = new List<CoreRecord>();
                    for (int ci = 0; ci < 16; ci++)
                    {
                        warmCores.Add(new CoreRecord { LogicalCore = ci, FinalRecommendedCo = -20 - (ci % 8), HasVerifiedCo = true });
                    }
                    warmBiosCard.SetData(v34AsusGuide, "ROG STRIX X870E-E", string.Empty, "PBO: Motherboard", true);
                    warmBiosCard.SetSimpleGuideData(warmCores, v34CleanRep, true);
                    warmBiosCard.DrawToBitmap(warmBiosBmp, new Rectangle(0, 0, 604, 514));
                }

                uint gdiV34GridBefore = NativeMethods.GetGuiResources(procHandle, NativeMethods.GR_GDIOBJECTS);
                int[] v34CoreCounts = new int[] { 6, 16, 24, 32 };
                bool v34AllGridsFitAndRender = true;
                for (int gi = 0; gi < v34CoreCounts.Length; gi++)
                {
                    int coreCnt = v34CoreCounts[gi];
                    List<CoreRecord> testCores = new List<CoreRecord>();
                    for (int ci = 0; ci < coreCnt; ci++)
                    {
                        testCores.Add(new CoreRecord
                        {
                            LogicalCore = ci,
                            FinalRecommendedCo = -14 - (ci % 16),
                            HasVerifiedCo = true
                        });
                    }
                    using (BiosBreadcrumbCard gridCard = new BiosBreadcrumbCard())
                    using (Bitmap gridBmp = new Bitmap(604, 514))
                    {
                        gridCard.Size = new Size(604, 514);
                        gridCard.SetData(v34AsusGuide, "ROG STRIX X870E-E", string.Empty, "PBO: Motherboard", true);
                        gridCard.SetSimpleGuideData(testCores, v34CleanRep, true);
                        int fitted514 = gridCard.ComputeSimpleGridFittedTileCount(new Size(604, 514));
                        int fitted576 = gridCard.ComputeSimpleGridFittedTileCount(new Size(604, 576));
                        gridCard.DrawToBitmap(gridBmp, new Rectangle(0, 0, 604, 514));
                        if (fitted514 != coreCnt || fitted576 != coreCnt || !HasDialogRenderedContent(gridBmp, 604, 514))
                        {
                            v34AllGridsFitAndRender = false;
                        }
                    }
                }
                uint gdiV34GridAfter = NativeMethods.GetGuiResources(procHandle, NativeMethods.GR_GDIOBJECTS);
                int gdiV34GridDelta = (int)gdiV34GridAfter - (int)gdiV34GridBefore;
                check(v34AllGridsFitAndRender && gdiV34GridDelta <= 2, "v34_simple_bios_grid_6_16_24_32_cores_fit_and_gdi");

                // 40b. StateService SmuCtl info parser normalizes fusedLimits.powerLimit = 87800 mW -> 88W + stock reset invokes reset-cs
                HardwareInfo hw8400Mw = new HardwareInfo();
                CpuIdentity cpu8400Mw = new CpuIdentity();
                string smu8400MwJson =
                    "{\"cpu\":{\"name\":\"AMD Ryzen 5 8400F 6-Core Processor\"}," +
                    "\"pbo\":{\"configuredPowerLimitW\":120,\"fusedLimits\":{\"powerLimit\":87800}}}";
                bool smu8400Ok = StateService.ApplySmuInfoJson(smu8400MwJson, hw8400Mw, cpu8400Mw);

                HardwareInfo hwDirectPpt = new HardwareInfo();
                CpuIdentity cpuDirectPpt = new CpuIdentity();
                string smuDirectJson =
                    "{\"pbo\":{\"fusedPowerLimitW\":88,\"systemPowerLimit\":{\"powerLimit\":142000}}}";
                bool smuDirectOk = StateService.ApplySmuInfoJson(smuDirectJson, hwDirectPpt, cpuDirectPpt);

                string stockResetCmd = StateService.BuildElevatedStockResetWrapperCommand(
                    "C:\\Undervolty\\scripts\\Install-BootOverclock.ps1",
                    "-PauseAtStockNow",
                    "C:\\Undervolty\\bin\\SmuCtl\\SmuCtl.exe");
                string ramVerifyArgs = StateService.BuildRamImcVerifyArguments(
                    "C:\\Undervolty\\scripts\\Start-OverclockFinder.ps1",
                    5);
                check(
                    smu8400Ok &&
                    hw8400Mw.FusedPowerLimitW == 88 &&
                    cpu8400Mw.FusedPowerLimitW == 88 &&
                    hw8400Mw.ConfiguredPowerLimitW == 120 &&
                    smuDirectOk &&
                    hwDirectPpt.FusedPowerLimitW == 88 &&
                    hwDirectPpt.ConfiguredPowerLimitW == 142 &&
                    stockResetCmd.IndexOf("reset-cs", StringComparison.Ordinal) >= 0 &&
                    ramVerifyArgs.IndexOf("-VerifyRamImcOnly -RamVerifyMinutes 5", StringComparison.Ordinal) >= 0,
                    "v34_smuctl_fused_power_limit_mw_normalization_and_stock_reset_cs");

                // 40c. Smart VSOC sweet-spot copy + Zen 5 auto Curve Shaper copy + Expert-only Tab 3 Test RAM & IMC (5m) button
                AppSnapshot snapVsocSweet = BuildAdvisorTestSnapshot(
                    "AMD Ryzen 5 8400F 6-Core Processor", "Zen4", false, 1, 6,
                    "ASUSTeK COMPUTER INC.", "ROG STRIX X870E-E GAMING WIFI",
                    104.0, "1:1", 3000.0, 3000.0, 2000.0, 1.215, 2, 32, 6000, false, false, false,
                    "Motherboard (Auto)", null, 92.0);
                AppSnapshot snapVsocMid = BuildAdvisorTestSnapshot(
                    "AMD Ryzen 5 8400F 6-Core Processor", "Zen4", false, 1, 6,
                    "ASUSTeK COMPUTER INC.", "ROG STRIX X870E-E GAMING WIFI",
                    100.0, "1:1", 3000.0, 3000.0, 2000.0, 1.255, 2, 32, 6000, false, false, false,
                    "Motherboard (Auto)", null, 92.0);
                AppSnapshot snapVsocHigh = BuildAdvisorTestSnapshot(
                    "AMD Ryzen 5 8400F 6-Core Processor", "Zen4", false, 1, 6,
                    "ASUSTeK COMPUTER INC.", "ROG STRIX X870E-E GAMING WIFI",
                    100.0, "1:1", 3000.0, 3000.0, 2000.0, 1.27, 2, 32, 6000, false, false, false,
                    "Motherboard (Auto)", null, 92.0);
                AdvisorUnlockItem uVsocSweet = HardwareAdvisor.BuildReport(snapVsocSweet, v3ExpertPrefs, false).FindUnlock(HardwareAdvisor.UnlockIdDdr5Uclk);
                AdvisorUnlockItem uVsocMid = HardwareAdvisor.BuildReport(snapVsocMid, v3ExpertPrefs, false).FindUnlock(HardwareAdvisor.UnlockIdDdr5Uclk);
                AdvisorUnlockItem uVsocHigh = HardwareAdvisor.BuildReport(snapVsocHigh, v3ExpertPrefs, false).FindUnlock(HardwareAdvisor.UnlockIdDdr5Uclk);
                AdvisorUnlockItem uZen5CsCopy = rep9950.FindUnlock(HardwareAdvisor.UnlockIdZen5CurveShaper);
                AppSnapshot snap9950CsActive = BuildAdvisorTestSnapshot(
                    "AMD Ryzen 9 9950X3D 16-Core Processor", "Zen5", true, 2, 16,
                    "ASUSTeK COMPUTER INC.", "ROG STRIX X870E-E GAMING WIFI",
                    100.0, "1:1", 3000.0, 3000.0, 2000.0, 1.215, 2, 64, 6000, false, true, true,
                    "Motherboard (Auto)", null, 90.0);
                AdvisorUnlockItem uZen5CsActive = HardwareAdvisor.BuildReport(snap9950CsActive, v3ExpertPrefs, false).FindUnlock(HardwareAdvisor.UnlockIdZen5CurveShaper);

                bool ramBtnExpertVisible = false;
                bool ramBtnSimpleHidden = false;
                using (MainForm ramBtnForm = new MainForm(resolvedRepo, v32TestDir, true, true))
                {
                    ramBtnForm.ApplyCustomSnapshotForPreview(snap9950Expert3Cat, v3ExpertPrefs);
                    ramBtnForm.SelectTab(3);
                    RunOffscreenFormAction(ramBtnForm, delegate()
                    {
                        Control ramBtn = FindChildByText(ramBtnForm, "Test RAM & IMC (5m)");
                        ramBtnExpertVisible = ramBtn != null && ramBtn.Visible && ramBtnForm.IsVerifyRamImcButtonVisible;
                    });

                    ramBtnForm.ApplyCustomSnapshotForPreview(snap9950Expert3Cat, v32PostSkipPrefs);
                    ramBtnForm.SelectTab(3);
                    RunOffscreenFormAction(ramBtnForm, delegate()
                    {
                        Control ramBtn = FindChildByText(ramBtnForm, "Test RAM & IMC (5m)");
                        ramBtnSimpleHidden = ramBtn != null && !ramBtn.Visible && !ramBtnForm.IsVerifyRamImcButtonVisible;
                    });
                }

                check(
                    uVsocSweet != null && !uVsocSweet.IsActionable &&
                    string.Equals(uVsocSweet.Status, AdvisorUnlockItem.StatusActive, StringComparison.Ordinal) &&
                    uVsocSweet.ActionHint.IndexOf("sweet spot", StringComparison.OrdinalIgnoreCase) >= 0 &&
                    uVsocMid != null && !uVsocMid.IsActionable &&
                    string.Equals(uVsocMid.Status, AdvisorUnlockItem.StatusActive, StringComparison.Ordinal) &&
                    uVsocMid.ActionHint.IndexOf("saves ~5W", StringComparison.OrdinalIgnoreCase) >= 0 &&
                    uVsocHigh != null && uVsocHigh.IsActionable &&
                    string.Equals(uVsocHigh.Status, AdvisorUnlockItem.StatusWarning, StringComparison.Ordinal) &&
                    uVsocHigh.BadgeText.IndexOf("VSOC 1.27V", StringComparison.Ordinal) >= 0 &&
                    uZen5CsCopy != null &&
                    uZen5CsCopy.ShortSummary.IndexOf("Windows", StringComparison.OrdinalIgnoreCase) >= 0 &&
                    uZen5CsCopy.ShortSummary.IndexOf("Med/High/Max", StringComparison.OrdinalIgnoreCase) >= 0 &&
                    uZen5CsActive != null &&
                    string.Equals(uZen5CsActive.Status, AdvisorUnlockItem.StatusActive, StringComparison.Ordinal) &&
                    uZen5CsActive.ActionHint.IndexOf("Med/High/Max bands", StringComparison.OrdinalIgnoreCase) >= 0 &&
                    ramBtnExpertVisible &&
                    ramBtnSimpleHidden,
                    "v34_smart_vsoc_zen5_cs_copy_and_expert_ram_imc_btn");

                // 41. v3.0.1 Existing-tune Setup Guide (Deepen vs Start Fresh & FullWeek max depth),
                //     clickable AM5 Hardware Check Unlock Full Power button, and Expert Pic-7 UEFI BIOS tile grid (6/8/16/24/32C + GDI)
                string v301Dir = Path.Combine(tempRoot, "v301_ux_checks");
                Directory.CreateDirectory(v301Dir);

                AppSnapshot snap8400Existing = BuildAdvisorTestSnapshot(
                    "AMD Ryzen 5 8400F 6-Core Processor", "Zen4", false, 1, 6,
                    "ASUSTeK COMPUTER INC.", "ROG STRIX X870E-E GAMING WIFI",
                    104.0, "1:1", 2700.0, 2700.0, 2200.0, 1.215, 2, 64, 5400, true, false, false,
                    "ThermalStepped_73W", 73, 92.0);
                snap8400Existing.State.IsSampleShowcase = true;
                snap8400Existing.State.HasState = true;
                snap8400Existing.State.Status = "COMPLETED";
                snap8400Existing.State.ProfileName = "Overnight";
                snap8400Existing.State.HasBaselineAndPbo = true;
                snap8400Existing.State.CompletedUtc = "2026-12-18T12:00:00Z";
                snap8400Existing.CpuMatch = new CpuMatchResult { Matches = true, Reason = string.Empty };
                int[] v301Offsets = new int[] { -1, -4, -3, -5, -5, -3 };
                for (int ci = 0; ci < v301Offsets.Length; ci++)
                {
                    snap8400Existing.State.Cores.Add(new CoreRecord
                    {
                        LogicalCore = ci,
                        Ccd = 0,
                        CcdLabel = "CCD 0",
                        DiscoveredFinalCo = v301Offsets[ci],
                        FinalRecommendedCo = v301Offsets[ci],
                        HasVerifiedCo = true
                    });
                }
                UiPreferences v301ExpPrefs = new UiPreferences
                {
                    ExperienceMode = UiPreferences.ExperienceModeExpert,
                    IgnoreThermalPptCapOnApply = false,
                    OnboardingDismissed = true
                };
                snap8400Existing.AdvisorReport = HardwareAdvisor.BuildReport(snap8400Existing, v301ExpPrefs, false);

                bool v301WizExistingOk = false;
                bool v301UnlockClickOk = false;
                using (MainForm f301 = new MainForm(resolvedRepo, v301Dir, true, true))
                {
                    f301.ApplyCustomSnapshotForPreview(snap8400Existing, v301ExpPrefs);
                    f301.ShowGuidedSetup();
                    bool step1ExistingOk =
                        f301.IsWizardExistingTuneMode &&
                        !f301.IsWizardStartFreshSelected &&
                        string.Equals(f301.WizardPrimaryCtaText, "Next: Deepen or Start Fresh →", StringComparison.Ordinal) &&
                        FindChildByText(f301, "Back to App →") != null;

                    f301.SetWizardStep(3);
                    WizardTimeSpanCard stdWizCard = FindWizardCardByProfileKey(f301, "Standard");
                    bool step3DeepenOk =
                        string.Equals(f301.OnboardingSelectedProfile, "FullWeek", StringComparison.Ordinal) &&
                        string.Equals(f301.WizardPrimaryCtaText, "▶ Deepen to Full Week", StringComparison.Ordinal) &&
                        stdWizCard != null &&
                        stdWizCard.IsCompletedLocked;

                    // Clicking locked Standard card in Deepen mode must NOT overwrite FullWeek selection
                    InvokeControlClick(stdWizCard);
                    bool lockedBlockedOk = string.Equals(f301.OnboardingSelectedProfile, "FullWeek", StringComparison.Ordinal);

                    // Switching to Start Fresh unlocks all 4 cards and lets Standard be chosen cleanly
                    f301.SetWizardStartFreshForTest(true);
                    bool freshUnlockedOk = f301.IsWizardStartFreshSelected && stdWizCard != null && !stdWizCard.IsCompletedLocked;
                    InvokeControlClick(stdWizCard);
                    bool freshStandardOk =
                        string.Equals(f301.OnboardingSelectedProfile, "Standard", StringComparison.Ordinal) &&
                        string.Equals(f301.WizardPrimaryCtaText, "▶ Start Fresh — Standard", StringComparison.Ordinal);

                    // Completed FullWeek tune defaults to Keep Full Week Tune
                    snap8400Existing.State.ProfileName = "FullWeek";
                    snap8400Existing.State.CompletedUtc = "2026-12-18T18:00:00Z";
                    f301.ApplyCustomSnapshotForPreview(snap8400Existing, v301ExpPrefs);
                    f301.ShowGuidedSetup();
                    f301.SetWizardStep(3);
                    bool maxDepthOk =
                        !f301.IsWizardStartFreshSelected &&
                        string.Equals(f301.WizardPrimaryCtaText, "✓ Keep Full Week Tune", StringComparison.Ordinal);

                    v301WizExistingOk = step1ExistingOk && step3DeepenOk && lockedBlockedOk && freshUnlockedOk && freshStandardOk && maxDepthOk;

                    // Restore Overnight + 73W Cap on Expert Tab 3 and verify clicking "Unlock Full Power" directly on AM5 Hardware Check!
                    snap8400Existing.State.ProfileName = "Overnight";
                    snap8400Existing.State.CompletedUtc = "2026-12-18T12:00:00Z";
                    snap8400Existing.AdvisorReport = HardwareAdvisor.BuildReport(snap8400Existing, v301ExpPrefs, false);
                    f301.ApplyCustomSnapshotForPreview(snap8400Existing, v301ExpPrefs);
                    f301.SelectTab(3);

                    bool beforeUnlockOk = false;
                    bool actionInvoked = false;
                    bool afterUnlockOk = false;
                    using (Bitmap bmpBeforeUnlock = f301.RenderFullScreenshotBitmap())
                    {
                        beforeUnlockOk =
                            HasRenderedUiContent(bmpBeforeUnlock) &&
                            f301.Am5ActiveActionButtonCount >= 1 &&
                            f301.Tab3ButtonText.IndexOf("!", StringComparison.Ordinal) >= 0;
                        actionInvoked = f301.InvokeAm5UnlockActionForTest("unlock_thermal_ppt");
                    }
                    using (Bitmap bmpAfterUnlock = f301.RenderFullScreenshotBitmap())
                    {
                        AdvisorUnlockItem pboAfter = (f301.CurrentSnapshot != null && f301.CurrentSnapshot.AdvisorReport != null)
                            ? f301.CurrentSnapshot.AdvisorReport.FindUnlock(HardwareAdvisor.UnlockIdPboPower)
                            : null;
                        afterUnlockOk =
                            HasRenderedUiContent(bmpAfterUnlock) &&
                            pboAfter != null &&
                            string.Equals(pboAfter.Status, AdvisorUnlockItem.StatusActive, StringComparison.Ordinal) &&
                            f301.Am5ActiveActionButtonCount == 0 &&
                            f301.Tab3ButtonText.IndexOf("!", StringComparison.Ordinal) < 0;
                    }
                    v301UnlockClickOk = beforeUnlockOk && actionInvoked && afterUnlockOk;
                }
                check(v301WizExistingOk, "v301_setup_guide_existing_tune_deepen_vs_fresh_and_max_depth");

                // Warm up Expert BiosBreadcrumbCard (376x304) before measuring GDI delta
                using (BiosBreadcrumbCard warmExpCard = new BiosBreadcrumbCard())
                using (Bitmap warmExpBmp = new Bitmap(376, 304))
                {
                    warmExpCard.Size = new Size(376, 304);
                    List<CoreRecord> warmExpCores = new List<CoreRecord>();
                    for (int ci = 0; ci < 16; ci++)
                    {
                        warmExpCores.Add(new CoreRecord { LogicalCore = ci, FinalRecommendedCo = -18 - (ci % 9), HasVerifiedCo = true });
                    }
                    warmExpCard.SetData(v34AsusGuide, "ROG STRIX X870E-E GAMING WIFI • BIOS 2604 • Cap 92°C", string.Empty, string.Empty, true);
                    warmExpCard.SetSimpleGuideData(warmExpCores, v34CleanRep, false);
                    warmExpCard.DrawToBitmap(warmExpBmp, new Rectangle(0, 0, 376, 304));
                }

                uint gdiV301Before = NativeMethods.GetGuiResources(procHandle, NativeMethods.GR_GDIOBJECTS);
                int[] v301CoreCounts = new int[] { 6, 8, 16, 24, 32 };
                bool v301ExpertGridFitOk = true;
                for (int gi = 0; gi < v301CoreCounts.Length; gi++)
                {
                    int coreCnt = v301CoreCounts[gi];
                    List<CoreRecord> testCores = new List<CoreRecord>();
                    for (int ci = 0; ci < coreCnt; ci++)
                    {
                        testCores.Add(new CoreRecord
                        {
                            LogicalCore = ci,
                            FinalRecommendedCo = -12 - (ci % 18),
                            HasVerifiedCo = true
                        });
                    }
                    using (BiosBreadcrumbCard expCard = new BiosBreadcrumbCard())
                    using (Bitmap expBmp = new Bitmap(376, 304))
                    {
                        expCard.Size = new Size(376, 304);
                        expCard.SetData(v34AsusGuide, "ROG STRIX X870E-E GAMING WIFI • BIOS 2604 • Cap 92°C", string.Empty, string.Empty, true);
                        expCard.SetSimpleGuideData(testCores, v34CleanRep, false);
                        int fittedExp = expCard.ComputeExpertGridFittedTileCount(new Size(376, 304));
                        expCard.DrawToBitmap(expBmp, new Rectangle(0, 0, 376, 304));
                        if (fittedExp != coreCnt || !HasDialogRenderedContent(expBmp, 376, 304))
                        {
                            v301ExpertGridFitOk = false;
                        }
                    }
                }
                uint gdiV301After = NativeMethods.GetGuiResources(procHandle, NativeMethods.GR_GDIOBJECTS);
                int gdiV301Delta = (int)gdiV301After - (int)gdiV301Before;
                check(
                    v301UnlockClickOk &&
                    v301ExpertGridFitOk &&
                    gdiV301Delta <= 2,
                    "v301_am5_unlocks_clickable_ppt_unlock_and_expert_pic7_bios_grid");

                // 42. v3.1.0 Simple Mode Tune (Idle + Running Live) & Simple Mode Profiles (Cards + Auto Cloud Backup Bar + CloudRestoreDialog + GDI)
                string v310Dir = Path.Combine(tempRoot, "v310_simple_tune_profiles");
                Directory.CreateDirectory(v310Dir);

                UiPreferences v310SimplePrefs = new UiPreferences
                {
                    ExperienceMode = UiPreferences.ExperienceModeSimple,
                    IgnoreThermalPptCapOnApply = false,
                    OnboardingDismissed = true
                };
                UiPreferences v310ExpertPrefs = new UiPreferences
                {
                    ExperienceMode = UiPreferences.ExperienceModeExpert,
                    IgnoreThermalPptCapOnApply = false,
                    OnboardingDismissed = true
                };

                AppSnapshot snapV310Idle = BuildAdvisorTestSnapshot(
                    "AMD Ryzen 5 8400F 6-Core Processor", "Zen4", false, 1, 6,
                    "ASUSTeK COMPUTER INC.", "ROG STRIX X870E-E GAMING WIFI",
                    104.0, "1:1", 2700.0, 2700.0, 2200.0, 1.215, 2, 64, 5400, false, false, false,
                    "BIOS_Current", null, 92.0);
                snapV310Idle.State.IsSampleShowcase = true;
                snapV310Idle.State.HasState = true;
                snapV310Idle.State.Status = "COMPLETED";
                snapV310Idle.State.ProfileName = "Overnight";
                snapV310Idle.State.HasBaselineAndPbo = true;
                snapV310Idle.State.CompletedUtc = "2026-12-18T12:00:00Z";
                snapV310Idle.CpuMatch = new CpuMatchResult { Matches = true, Reason = string.Empty };
                snapV310Idle.CanDeepenRecommended = true;
                snapV310Idle.NextRecommendedProfile = "FullWeek";
                snapV310Idle.TelemetryConsent.HasDecision = true;
                snapV310Idle.TelemetryConsent.OptedIn = true;
                for (int ci = 0; ci < 6; ci++)
                {
                    snapV310Idle.State.Cores.Add(new CoreRecord
                    {
                        LogicalCore = ci,
                        Ccd = 0,
                        DiscoveredFinalCo = -3 - (ci % 3),
                        FinalRecommendedCo = -3 - (ci % 3),
                        HasVerifiedCo = true
                    });
                }
                snapV310Idle.SavedProfiles.Add(new SavedProfileEntry
                {
                    Id = "overnight-104",
                    Name = "Overnight Tune",
                    TuningProfile = "Overnight",
                    CpuName = snapV310Idle.LiveCpu.CpuName,
                    PhysicalCores = 6,
                    BclkMhz = 104.0,
                    AvgCo = -3.5,
                    MinCo = -5,
                    MaxCo = -1,
                    MatchesLiveCpu = true,
                    IsActiveMatch = true,
                    CloudSyncedUtc = "2026-12-18T12:01:00Z"
                });
                snapV310Idle.SavedProfiles.Add(new SavedProfileEntry
                {
                    Id = "stock-100",
                    Name = "Stock Clock Baseline",
                    TuningProfile = "Overnight",
                    CpuName = snapV310Idle.LiveCpu.CpuName,
                    PhysicalCores = 6,
                    BclkMhz = 100.0,
                    AvgCo = -36.0,
                    MinCo = -36,
                    MaxCo = -36,
                    MatchesLiveCpu = true,
                    IsActiveMatch = false,
                    CloudSyncedUtc = "2026-12-11T04:35:00Z"
                });
                snapV310Idle.SavedProfiles.Add(new SavedProfileEntry
                {
                    Id = "other-9950x3d",
                    Name = "9950X3D — Gaming",
                    TuningProfile = "Standard",
                    CpuName = "AMD Ryzen 9 9950X3D 16-Core Processor",
                    PhysicalCores = 16,
                    BclkMhz = 100.0,
                    AvgCo = -22.5,
                    MinCo = -28,
                    MaxCo = -16,
                    MatchesLiveCpu = false,
                    IsActiveMatch = false
                });
                snapV310Idle.CloudProfiles.Add(new CloudVaultProfile
                {
                    ProfileSlug = "overnight-104",
                    ProfileLabel = "Overnight Tune (104.0 MHz)",
                    TuningProfile = "Overnight",
                    CpuName = snapV310Idle.LiveCpu.CpuName,
                    BclkMhz = 104.0,
                    AvgFinalCo = -3.5
                });
                snapV310Idle.IsCloudShowcaseSynced = true;
                snapV310Idle.AdvisorReport = HardwareAdvisor.BuildReport(snapV310Idle, v310SimplePrefs, false);

                AppSnapshot snapV310Running = BuildAdvisorTestSnapshot(
                    "AMD Ryzen 5 8400F 6-Core Processor", "Zen4", false, 1, 6,
                    "ASUSTeK COMPUTER INC.", "ROG STRIX X870E-E GAMING WIFI",
                    104.0, "1:1", 2700.0, 2700.0, 2200.0, 1.215, 2, 64, 5400, false, false, false,
                    "BIOS_Current", null, 92.0);
                snapV310Running.State.IsSampleShowcase = true;
                snapV310Running.State.HasState = true;
                snapV310Running.State.Status = "RUNNING";
                snapV310Running.State.ProfileName = "Overnight";
                snapV310Running.State.CurrentPhase = "Phase4_DeepIsolated";
                snapV310Running.State.Progress.PercentComplete = 42.0;
                snapV310Running.State.Progress.EtaText = "~3h 40m";
                snapV310Running.State.Progress.ActiveStageLabel = "Phase 4: Core 3 Deep Gauntlet";
                snapV310Running.IsRunActive = true;
                snapV310Running.ActiveRunProfile = "Overnight";
                snapV310Running.CpuMatch = new CpuMatchResult { Matches = true, Reason = string.Empty };
                snapV310Running.RecentEvents.Add(new LogEventEntry
                {
                    TimestampUtc = "2026-12-20T14:22:10Z",
                    Level = "SUCCESS",
                    Phase = "Phase4_DeepIsolated",
                    Message = "Core 3 passed stability check — moving to Core 4."
                });
                snapV310Running.AdvisorReport = HardwareAdvisor.BuildReport(snapV310Running, v310SimplePrefs, false);

                // Warm up Simple Tune Idle/Running, Simple Profiles, and CloudRestoreDialog before measuring GDI delta
                using (MainForm warmV310 = new MainForm(resolvedRepo, v310Dir, true, true))
                {
                    warmV310.ApplyCustomSnapshotForPreview(snapV310Idle, v310SimplePrefs);
                    warmV310.SelectTab(1);
                    using (Bitmap w1 = warmV310.RenderFullScreenshotBitmap()) { if (w1.Width != 1080) throw new InvalidOperationException("Unexpected Tab 1 Simple Idle width."); }
                    warmV310.SelectTab(2);
                    using (Bitmap w2 = warmV310.RenderFullScreenshotBitmap()) { if (w2.Width != 1080) throw new InvalidOperationException("Unexpected Tab 2 Simple Profiles width."); }
                    warmV310.ApplyCustomSnapshotForPreview(snapV310Running, v310SimplePrefs);
                    warmV310.SelectTab(1);
                    using (Bitmap w3 = warmV310.RenderFullScreenshotBitmap()) { if (w3.Width != 1080) throw new InvalidOperationException("Unexpected Tab 1 Simple Running width."); }
                }
                using (CloudRestoreDialog warmCloudDlg = new CloudRestoreDialog(snapV310Idle.CloudProfiles, true, true))
                using (Bitmap wDlgBmp = warmCloudDlg.RenderOffscreenBitmap())
                {
                    if (wDlgBmp == null || wDlgBmp.Width < 500) throw new InvalidOperationException("Unexpected CloudRestoreDialog width.");
                }

                uint gdiV310Before = NativeMethods.GetGuiResources(procHandle, NativeMethods.GR_GDIOBJECTS);
                bool v310SimpleIdleOk = false;
                bool v310SimpleRunningOk = false;
                bool v310SimpleProfilesOk = false;
                bool v310CloudDlgOk = false;

                using (MainForm f310 = new MainForm(resolvedRepo, v310Dir, true, true))
                {
                    // Simple Tab 1 Idle: locked completed tiers in Deepen mode, Start Fresh unlocks all 4
                    f310.ApplyCustomSnapshotForPreview(snapV310Idle, v310SimplePrefs);
                    f310.SelectTab(1);
                    using (Bitmap bmpIdle = f310.RenderFullScreenshotBitmap())
                    {
                        SpeedProfileCard stdCard = FindSpeedCardByProfileKey(f310, "Standard");
                        bool deepenInitOk =
                            f310.IsSimpleTuneIdleLayout &&
                            f310.VisibleSpeedCardCount == 4 &&
                            stdCard != null &&
                            stdCard.SimpleMode &&
                            stdCard.IsCompletedLocked &&
                            string.Equals(f310.LaunchButtonText, "▶ Deepen to Full Week", StringComparison.Ordinal);

                        // Clicking locked Standard card in Deepen mode must NOT change CTA away from Full Week
                        InvokeControlClick(stdCard);
                        bool lockedIgnoredOk = string.Equals(f310.LaunchButtonText, "▶ Deepen to Full Week", StringComparison.Ordinal);

                        // Switch to Start Fresh -> unlocks Standard card -> selecting Standard updates CTA
                        f310.SetSimpleTuneModeForTest(true);
                        bool freshUnlocked = stdCard != null && !stdCard.IsCompletedLocked;
                        InvokeControlClick(stdCard);
                        bool freshCtaOk = string.Equals(f310.LaunchButtonText, "▶ Start Fresh — Standard", StringComparison.Ordinal);

                        // Clicking a HIGHER-tier card (Full Week) while in Start Fresh MUST stay in Start Fresh (never silently hijack back to Deepen!)
                        SpeedProfileCard fwCard = FindSpeedCardByProfileKey(f310, "FullWeek");
                        InvokeControlClick(fwCard);
                        bool freshHigherTierOk =
                            fwCard != null &&
                            !stdCard.IsCompletedLocked &&
                            f310.SimpleFreshButtonSelected &&
                            !f310.SimpleDeepenButtonSelected &&
                            string.Equals(f310.LaunchButtonText, "▶ Start Fresh — Full Week", StringComparison.Ordinal);

                        v310SimpleIdleOk = deepenInitOk && lockedIgnoredOk && freshUnlocked && freshCtaOk && freshHigherTierOk && HasRenderedUiContent(bmpIdle);
                    }

                    // Simple Tab 1 Running Live: calm progress + phone QR focus, no raw log box
                    f310.ApplyCustomSnapshotForPreview(snapV310Running, v310SimplePrefs);
                    f310.SelectTab(1);
                    using (Bitmap bmpRunning = f310.RenderFullScreenshotBitmap())
                    {
                        RunOffscreenFormAction(f310, delegate()
                        {
                            Control stopSimple = FindChildByText(f310, "■ Pause & Reset to Safe Stock");
                            v310SimpleRunningOk =
                                f310.IsSimpleTuneRunningLayout &&
                                stopSimple != null &&
                                stopSimple.Visible &&
                                HasRenderedUiContent(bmpRunning);
                        });
                    }

                    // Simple Tab 2 Profiles: clean cards + slim Auto Backup bar; Expert restores full toolbar & side list
                    f310.ApplyCustomSnapshotForPreview(snapV310Idle, v310SimplePrefs);
                    f310.SelectTab(2);
                    using (Bitmap bmpProfSimple = f310.RenderFullScreenshotBitmap())
                    {
                        bool simplePartOk = false;
                        RunOffscreenFormAction(f310, delegate()
                        {
                            Control saveBtn = FindChildByText(f310, "+ Save Current Tune");
                            Control importSimpleBtn = FindChildByText(f310, "Import / Code...");
                            Control restoreBtn = FindChildByText(f310, "Restore...");
                            Control autoToggle = FindChildByText(f310, "Auto Backup");
                            simplePartOk =
                                f310.IsSimpleProfilesLayout &&
                                saveBtn != null && saveBtn.Visible &&
                                importSimpleBtn != null && importSimpleBtn.Visible &&
                                restoreBtn != null && restoreBtn.Visible &&
                                autoToggle != null && autoToggle.Visible &&
                                HasRenderedUiContent(bmpProfSimple);
                        });

                        f310.SetExperienceMode(UiPreferences.ExperienceModeExpert);
                        using (Bitmap bmpProfExpert = f310.RenderFullScreenshotBitmap())
                        {
                            bool expertPartOk = false;
                            RunOffscreenFormAction(f310, delegate()
                            {
                                Control importBtn = FindChildByText(f310, "Import / Code...");
                                Control viewBtn = FindChildByText(f310, "View / QR...");
                                Control syncAllBtn = FindChildByText(f310, "Sync Profiles to Cloud");
                                expertPartOk =
                                    !f310.IsSimpleProfilesLayout &&
                                    importBtn != null && importBtn.Visible &&
                                    viewBtn != null && viewBtn.Visible &&
                                    syncAllBtn != null && syncAllBtn.Visible &&
                                    HasRenderedUiContent(bmpProfExpert);
                            });
                            v310SimpleProfilesOk = simplePartOk && expertPartOk;
                        }
                    }
                }

                using (CloudRestoreDialog cloudDlg = new CloudRestoreDialog(snapV310Idle.CloudProfiles, true, true))
                using (Bitmap cloudDlgBmp = cloudDlg.RenderOffscreenBitmap())
                {
                    v310CloudDlgOk = cloudDlgBmp != null && HasDialogRenderedContent(cloudDlgBmp, cloudDlgBmp.Width, cloudDlgBmp.Height);
                }

                uint gdiV310After = NativeMethods.GetGuiResources(procHandle, NativeMethods.GR_GDIOBJECTS);
                int gdiV310Delta = (int)gdiV310After - (int)gdiV310Before;
                check(
                    v310SimpleIdleOk &&
                    v310SimpleRunningOk &&
                    v310SimpleProfilesOk &&
                    v310CloudDlgOk &&
                    gdiV310Delta <= 2,
                    "v310_simple_tune_idle_running_profiles_cards_and_cloud_restore_dialog_gdi");

                // 43. v3.1.1 Simple Mode Edge Cases: FullWeek max-depth lock persistence, Paused Start Fresh non-hijack, and BIOS banner priority
                bool v311MaxDepthOk = false;
                bool v311PausedFreshOk = false;
                bool v311BiosBannerOk = false;
                using (MainForm f311 = new MainForm(resolvedRepo, v310Dir, true, true))
                {
                    // (a) Completed FullWeek max-depth: stays locked with Keep Full Week Tune across repeated BindTab1 calls; Start Fresh unlocks cleanly
                    AppSnapshot snapFw = BuildAdvisorTestSnapshot(
                        "AMD Ryzen 5 8400F 6-Core Processor", "Zen4", false, 1, 6,
                        "ASUSTeK COMPUTER INC.", "ROG STRIX X870E-E GAMING WIFI",
                        104.0, "1:1", 2700.0, 2700.0, 2200.0, 1.215, 2, 64, 5400, false, false, false,
                        "BIOS_Current", null, 92.0);
                    snapFw.State.IsSampleShowcase = true;
                    snapFw.State.HasState = true;
                    snapFw.State.Status = "COMPLETED";
                    snapFw.State.ProfileName = "FullWeek";
                    snapFw.State.HasBaselineAndPbo = true;
                    snapFw.CpuMatch = new CpuMatchResult { Matches = true, Reason = string.Empty };
                    snapFw.CanDeepenRecommended = false;
                    snapFw.NextRecommendedProfile = "FullWeek";
                    for (int ci = 0; ci < 6; ci++)
                    {
                        snapFw.State.Cores.Add(new CoreRecord { LogicalCore = ci, Ccd = 0, DiscoveredFinalCo = -4, FinalRecommendedCo = -4, HasVerifiedCo = true });
                    }
                    snapFw.AdvisorReport = HardwareAdvisor.BuildReport(snapFw, v310SimplePrefs, false);

                    f311.ApplyCustomSnapshotForPreview(snapFw, v310SimplePrefs);
                    f311.SelectTab(1);
                    SpeedProfileCard fwCard1 = FindSpeedCardByProfileKey(f311, "FullWeek");
                    SpeedProfileCard ovCard1 = FindSpeedCardByProfileKey(f311, "Overnight");
                    bool initMaxLock =
                        fwCard1 != null && ovCard1 != null &&
                        fwCard1.IsCompletedLocked && fwCard1.IsCurrentActiveTier &&
                        ovCard1.IsCompletedLocked &&
                        f311.SimpleDeepenButtonSelected && !f311.SimpleFreshButtonSelected &&
                        string.Equals(f311.LaunchButtonText, "✓ Keep Full Week Tune", StringComparison.Ordinal);

                    // Re-apply mode (simulating another BindTab1 tick) -> must NOT drop back to Start Fresh!
                    f311.SetSimpleTuneModeForTest(false);
                    bool stillLockedAfterRetick =
                        fwCard1.IsCompletedLocked &&
                        f311.SimpleDeepenButtonSelected &&
                        string.Equals(f311.LaunchButtonText, "✓ Keep Full Week Tune", StringComparison.Ordinal);

                    // Escape hatch: Start Fresh unlocks all 4 cards
                    f311.SetSimpleTuneModeForTest(true);
                    bool freshEscapeOk =
                        !fwCard1.IsCompletedLocked &&
                        !ovCard1.IsCompletedLocked &&
                        f311.SimpleFreshButtonSelected &&
                        string.Equals(f311.LaunchButtonText, "▶ Start Fresh — Full Week", StringComparison.Ordinal);

                    v311MaxDepthOk = initMaxLock && stillLockedAfterRetick && freshEscapeOk;

                    // (b) Paused Overnight -> Start Fresh -> clicking Overnight must NOT silently flip back to Resume
                    AppSnapshot snapPaused = BuildAdvisorTestSnapshot(
                        "AMD Ryzen 5 8400F 6-Core Processor", "Zen4", false, 1, 6,
                        "ASUSTeK COMPUTER INC.", "ROG STRIX X870E-E GAMING WIFI",
                        100.0, "1:1", 2700.0, 2700.0, 2200.0, 1.20, 2, 64, 5400, false, false, false,
                        "BIOS_Current", null, 92.0);
                    snapPaused.State.IsSampleShowcase = true;
                    snapPaused.State.HasState = true;
                    snapPaused.State.Status = "PAUSED";
                    snapPaused.State.ProfileName = "Overnight";
                    snapPaused.State.Progress.PercentComplete = 55.0;
                    snapPaused.CpuMatch = new CpuMatchResult { Matches = true, Reason = string.Empty };
                    snapPaused.AdvisorReport = HardwareAdvisor.BuildReport(snapPaused, v310SimplePrefs, false);

                    f311.ApplyCustomSnapshotForPreview(snapPaused, v310SimplePrefs);
                    f311.SelectTab(1);
                    bool pausedInitResume =
                        f311.IsResumeInterruptedSelected &&
                        f311.SimpleDeepenButtonSelected &&
                        string.Equals(f311.LaunchButtonText, "▶ Resume Overnight", StringComparison.Ordinal);

                    f311.SetSimpleTuneModeForTest(true);
                    SpeedProfileCard ovPaused = FindSpeedCardByProfileKey(f311, "Overnight");
                    InvokeControlClick(ovPaused);
                    bool pausedFreshStaysFresh =
                        !f311.IsResumeInterruptedSelected &&
                        f311.SimpleFreshButtonSelected &&
                        string.Equals(f311.LaunchButtonText, "▶ Start Overnight", StringComparison.Ordinal);

                    v311PausedFreshOk = pausedInitResume && pausedFreshStaysFresh;

                    // (c) Completed Overnight + NeedsAnyBiosChange in Simple Mode -> banner shows BIOS warning, NOT stale "switch to Expert for FullWeek"
                    AppSnapshot snapBiosWarn = BuildAdvisorTestSnapshot(
                        "AMD Ryzen 5 8400F 6-Core Processor", "Zen4", false, 1, 6,
                        "ASUSTeK COMPUTER INC.", "ROG STRIX X870E-E GAMING WIFI",
                        100.0, "1:1", 2400.0, 2400.0, 2000.0, 1.15, 2, 32, 4800, false, false, false,
                        "BIOS_Current", null, 92.0);
                    snapBiosWarn.State.IsSampleShowcase = true;
                    snapBiosWarn.State.HasState = true;
                    snapBiosWarn.State.Status = "COMPLETED";
                    snapBiosWarn.State.ProfileName = "Overnight";
                    snapBiosWarn.State.HasBaselineAndPbo = true;
                    snapBiosWarn.CpuMatch = new CpuMatchResult { Matches = true, Reason = string.Empty };
                    snapBiosWarn.CanDeepenRecommended = true;
                    snapBiosWarn.NextRecommendedProfile = "FullWeek";
                    for (int ci = 0; ci < 6; ci++)
                    {
                        snapBiosWarn.State.Cores.Add(new CoreRecord { LogicalCore = ci, Ccd = 0, DiscoveredFinalCo = -36, FinalRecommendedCo = -36, HasVerifiedCo = true });
                    }
                    snapBiosWarn.AdvisorReport = HardwareAdvisor.BuildReport(snapBiosWarn, v310SimplePrefs, false);

                    f311.ApplyCustomSnapshotForPreview(snapBiosWarn, v310SimplePrefs);
                    f311.SelectTab(1);
                    string bannerTxt = f311.TuneBannerText ?? string.Empty;
                    v311BiosBannerOk =
                        snapBiosWarn.AdvisorReport.NeedsAnyBiosChange &&
                        bannerTxt.IndexOf("BIOS", StringComparison.OrdinalIgnoreCase) >= 0 &&
                        bannerTxt.IndexOf("switch to Expert", StringComparison.OrdinalIgnoreCase) < 0 &&
                        bannerTxt.IndexOf("Daily Driver", StringComparison.OrdinalIgnoreCase) < 0;
                }
                check(v311MaxDepthOk, "v311_simple_tune_fullweek_max_depth_lock_persistence");
                check(v311PausedFreshOk, "v311_simple_tune_paused_start_fresh_non_hijack");
                check(v311BiosBannerOk, "v311_simple_tune_bios_banner_priority_over_stale_deepen");

                // 44. v3.1.2 New CPU Upgrade Wizard Flow, Hard Skip Gate, Live-CPU Advisor, Stale Crash Suppression & Tab 0 Safety
                string v312Dir = Path.Combine(tempRoot, "v312_cpu_upgrade");
                Directory.CreateDirectory(Path.Combine(v312Dir, "state"));
                string syntheticOldStateJson =
                    "{\n" +
                    "  \"schemaVersion\": 2,\n" +
                    "  \"status\": \"COMPLETED\",\n" +
                    "  \"profileName\": \"Overnight\",\n" +
                    "  \"bclkMhz\": 104.0,\n" +
                    "  \"completedUtc\": \"2026-12-20T05:00:00Z\",\n" +
                    "  \"hardware\": {\n" +
                    "    \"cpuName\": \"AMD Ryzen 5 7500F Synthetic-Old-CPU\",\n" +
                    "    \"cpuid\": \"0x00A60F12\",\n" +
                    "    \"physicalCores\": 6,\n" +
                    "    \"logicalThreads\": 12,\n" +
                    "    \"ccds\": 1,\n" +
                    "    \"isX3d\": false,\n" +
                    "    \"archGeneration\": \"Zen4\",\n" +
                    "    \"effectiveMaxTempC\": 92,\n" +
                    "    \"mbVendor\": \"ASUSTeK COMPUTER INC.\",\n" +
                    "    \"mbName\": \"ROG STRIX X870E-E GAMING WIFI\"\n" +
                    "  },\n" +
                    "  \"cores\": {\n" +
                    "    \"0\": { \"logicalCore\": 0, \"ccd\": 0, \"discoveredFinalCo\": -10, \"finalRecommendedCo\": -10 },\n" +
                    "    \"1\": { \"logicalCore\": 1, \"ccd\": 0, \"discoveredFinalCo\": -12, \"finalRecommendedCo\": -12 }\n" +
                    "  }\n" +
                    "}";
                File.WriteAllText(Path.Combine(v312Dir, "state", "state.json"), syntheticOldStateJson, new UTF8Encoding(false));
                File.WriteAllText(
                    Path.Combine(v312Dir, "state", "ui_preferences.json"),
                    "{\"schemaVersion\":1,\"minimizeToTray\":true,\"closeAction\":\"exit\",\"experienceMode\":\"expert\",\"onboardingDismissed\":true,\"onboardingDismissedCpuKey\":\"\",\"ignoreThermalPptCapOnApply\":false}",
                    new UTF8Encoding(false));
                File.WriteAllText(
                    Path.Combine(v312Dir, "state", "post_crash_alert.json"),
                    "{\"active\":true,\"acknowledged\":false,\"cpuName\":\"AMD Ryzen 5 7500F Synthetic-Old-CPU\",\"previousCoMap\":\"0:-10,1:-12\",\"bootTimeUtc\":\"2026-12-22T05:00:00Z\",\"hasWhea\":false,\"unexpectedShutdownCount\":1}",
                    new UTF8Encoding(false));

                // 44a. Synthetic 8400F -> 9950X3D snapshot: CPU-swap detection, crash suppression, live-CPU Health & HardwareAdvisor
                AppSnapshot snapCpuSwap = BuildAdvisorTestSnapshot(
                    "AMD Ryzen 9 9950X3D 16-Core Processor", "Zen5", true, 2, 16,
                    "ASUSTeK COMPUTER INC.", "ROG STRIX X870E-E GAMING WIFI",
                    100.0, "1:1", 2400.0, 2400.0, 2000.0, 1.15, 2, 64, 4800, false, true, false,
                    "BIOS_Current", null, 90.0);
                snapCpuSwap.LiveCpu.Cpuid = "0x00B40F40";
                snapCpuSwap.LiveCpu.ExpoActive = false;
                snapCpuSwap.State.HasState = true;
                snapCpuSwap.State.Status = "COMPLETED";
                snapCpuSwap.State.ProfileName = "Overnight";
                snapCpuSwap.State.HasBaselineAndPbo = true;
                snapCpuSwap.State.Hardware.CpuName = "AMD Ryzen 5 8400F 6-Core Processor";
                snapCpuSwap.State.Hardware.Cpuid = "0x00A70F52";
                snapCpuSwap.State.Hardware.ArchGeneration = "Zen4";
                snapCpuSwap.State.Hardware.IsX3d = false;
                snapCpuSwap.State.Hardware.Ccds = 1;
                snapCpuSwap.State.Hardware.PhysicalCores = 6;
                snapCpuSwap.State.Hardware.EffectiveMaxTempC = 92.0;
                for (int ci = 0; ci < 6; ci++)
                {
                    snapCpuSwap.State.Cores.Add(new CoreRecord { LogicalCore = ci, Ccd = 0, DiscoveredFinalCo = -3, FinalRecommendedCo = -3, HasVerifiedCo = true });
                }
                snapCpuSwap.CpuMatch = new CpuMatchResult { Matches = false, Reason = "Saved tune is for AMD Ryzen 5 8400F 6-Core Processor; this PC has AMD Ryzen 9 9950X3D 16-Core Processor." };
                snapCpuSwap.CrashAlert = new PostCrashAlert
                {
                    Exists = true,
                    Active = true,
                    Acknowledged = false,
                    CpuName = "AMD Ryzen 5 8400F 6-Core Processor",
                    PreviousCoMap = "0:-3,1:-3,2:-3,3:-3,4:-3,5:-3",
                    UnexpectedShutdownCount = 1,
                    Reason = "Unexpected reboot on previous CPU"
                };
                snapCpuSwap.BootMeta = new BootAutoApplyMeta
                {
                    Installed = true,
                    Status = "ACTIVE",
                    CpuName = "AMD Ryzen 5 8400F 6-Core Processor",
                    Cpuid = "0x00A70F52",
                    PhysicalCores = 6
                };
                StateService.DetectCpuUpgradeContext(snapCpuSwap);
                snapCpuSwap.HasApplyScript = false;
                snapCpuSwap.StartupAutoApplyEffective = false;
                StateService.ComputeHealthState(snapCpuSwap);
                snapCpuSwap.AdvisorReport = HardwareAdvisor.BuildReport(snapCpuSwap, v310SimplePrefs, false);

                bool v312SwapModelOk =
                    StateService.IsCpuMismatchWithSavedState(snapCpuSwap) &&
                    snapCpuSwap.IsCpuUpgradePending &&
                    snapCpuSwap.PreviousCpuName.IndexOf("8400F", StringComparison.OrdinalIgnoreCase) >= 0 &&
                    StateService.IsCrashAlertForDifferentCpu(snapCpuSwap) &&
                    !StateService.ShouldAutoShowCrashDialog(snapCpuSwap) &&
                    !StateService.IsCrashHoldActive(snapCpuSwap) &&
                    snapCpuSwap.HealthState == TrayHealthState.CpuChanged &&
                    string.Equals(snapCpuSwap.HealthBadgeText, "NEW CPU DETECTED", StringComparison.Ordinal) &&
                    snapCpuSwap.AdvisorReport != null &&
                    snapCpuSwap.AdvisorReport.CpuName.IndexOf("9950X3D", StringComparison.OrdinalIgnoreCase) >= 0 &&
                    snapCpuSwap.AdvisorReport.IsDualCcdX3d &&
                    snapCpuSwap.AdvisorReport.TotalStepCount == 4 &&
                    snapCpuSwap.AdvisorReport.NeedsAnyBiosChange;

                // 44b. Real disk state dir with old CPU + legacy onboardingDismissed=true -> auto-opens New CPU Wizard Step 1 + suppresses stale crash alert
                string v312StateDir = Path.Combine(v312Dir, "state");
                bool v312DiskAutoOpenOk = false;
                using (MainForm f312Disk = new MainForm(resolvedRepo, v312StateDir, false, true))
                {
                    v312DiskAutoOpenOk =
                        f312Disk.IsGuidedSetupVisible &&
                        f312Disk.IsCpuUpgradeWizardActive &&
                        f312Disk.CurrentWizardStep == 1;
                }

                // 44c. BiosSkipWarningDialog.BuildCpuUpgradeGateInfo (3 variants) + GDI discipline
                HardwareAdvisorReport rep9950AllGreen = HardwareAdvisor.BuildReport(
                    BuildAdvisorTestSnapshot(
                        "AMD Ryzen 9 9950X3D 16-Core Processor", "Zen5", true, 2, 16,
                        "ASUSTeK COMPUTER INC.", "ROG STRIX X870E-E GAMING WIFI",
                        100.0, "1:1", 3000.0, 3000.0, 2100.0, 1.20, 2, 64, 6000, false, true, false,
                        "Motherboard (Auto)", null, 90.0),
                    v310SimplePrefs, false);
                rep9950AllGreen.NeedsAnyBiosChange = false;
                rep9950AllGreen.NeedsBiosChangeCount = 0;
                for (int si = 0; si < rep9950AllGreen.OnboardingSteps.Count; si++)
                {
                    rep9950AllGreen.OnboardingSteps[si].NeedsBiosChange = false;
                }

                BiosSkipGateInfo upgGateRam = BiosSkipWarningDialog.BuildCpuUpgradeGateInfo(snapCpuSwap.AdvisorReport, false, "Ryzen 5 8400F", "Ryzen 9 9950X3D");
                BiosSkipGateInfo upgGateNonRam = BiosSkipWarningDialog.BuildCpuUpgradeGateInfo(rep9950, false, "Ryzen 5 8400F", "Ryzen 9 9950X3D");
                BiosSkipGateInfo upgGateClean = BiosSkipWarningDialog.BuildCpuUpgradeGateInfo(rep9950AllGreen, false, "Ryzen 5 8400F", "Ryzen 9 9950X3D");

                uint gdiUpgDlgBefore = NativeMethods.GetGuiResources(procHandle, NativeMethods.GR_GDIOBJECTS);
                bool v312UpgDlgRenderOk = false;
                using (BiosSkipWarningDialog dUpg1 = new BiosSkipWarningDialog(snapCpuSwap.AdvisorReport, false, true, "Ryzen 5 8400F", "Ryzen 9 9950X3D"))
                using (Bitmap bUpg1 = dUpg1.RenderDialogBitmap())
                using (BiosSkipWarningDialog dUpg2 = new BiosSkipWarningDialog(rep9950AllGreen, false, true, "Ryzen 5 8400F", "Ryzen 9 9950X3D"))
                using (Bitmap bUpg2 = dUpg2.RenderDialogBitmap())
                {
                    v312UpgDlgRenderOk = !dUpg1.SkipConfirmed &&
                        HasDialogRenderedContent(bUpg1, 496, 214) &&
                        HasDialogRenderedContent(bUpg2, 496, 214);
                }
                uint gdiUpgDlgAfter = NativeMethods.GetGuiResources(procHandle, NativeMethods.GR_GDIOBJECTS);
                int gdiUpgDlgDelta = (int)gdiUpgDlgAfter - (int)gdiUpgDlgBefore;

                bool v312SkipGateOk =
                    upgGateRam.ShouldWarn && upgGateRam.IsCpuUpgrade && upgGateRam.IsRamUnfixed &&
                    upgGateNonRam.ShouldWarn && upgGateNonRam.IsCpuUpgrade && !upgGateNonRam.IsRamUnfixed &&
                    upgGateClean.ShouldWarn && upgGateClean.IsCpuUpgrade && !upgGateClean.IsRamUnfixed &&
                    upgGateClean.TitleText.IndexOf("isn't tuned", StringComparison.OrdinalIgnoreCase) >= 0 &&
                    upgGateClean.Bullet1.IndexOf("8400F", StringComparison.OrdinalIgnoreCase) >= 0 &&
                    v312UpgDlgRenderOk &&
                    gdiUpgDlgDelta <= 2;

                // 44d. MainForm New CPU Wizard Steps 1-3 + Post-skip Tab 0 safety & re-open button + GDI check
                bool v312WizardAndTab0Ok = false;
                uint gdiUpgFormBefore = NativeMethods.GetGuiResources(procHandle, NativeMethods.GR_GDIOBJECTS);
                using (MainForm f312 = new MainForm(resolvedRepo, v312StateDir, true, true))
                {
                    UiPreferences oldDismissedPrefs = new UiPreferences
                    {
                        ExperienceMode = UiPreferences.ExperienceModeExpert,
                        OnboardingDismissed = true,
                        OnboardingDismissedCpuKey = "AMD Ryzen 5 8400F 6-Core Processor|0x00A70F52|6"
                    };
                    f312.ApplyCustomSnapshotForPreview(snapCpuSwap, oldDismissedPrefs);
                    f312.ShowGuidedSetup();
                    bool wiz1Ok = f312.IsGuidedSetupVisible && f312.IsCpuUpgradeWizardActive && f312.CurrentWizardStep == 1;
                    f312.SetWizardStep(2);
                    bool wiz2Ok = f312.CurrentWizardStep == 2 && f312.IsWizardNextMutedGated;
                    f312.SetWizardStep(3);
                    bool wiz3Ok = f312.CurrentWizardStep == 3 && !f312.IsWizardExistingTuneMode;

                    // Post-skip Tab 0 safety: live 9950X3D header, CO apply/startup disabled, amber Setup Guide pill, Run New CPU Setup re-opens wizard!
                    f312.SelectTab(0);
                    string hdrCpu = f312.HeaderDisplayedCpuSummary ?? string.Empty;
                    Control runSetupBtn = FindChildByText(f312, "▶ Run New CPU Setup");
                    bool tab0SafeOk =
                        !f312.IsGuidedSetupVisible &&
                        hdrCpu.IndexOf("9950X3D", StringComparison.OrdinalIgnoreCase) >= 0 &&
                        hdrCpu.IndexOf("16C", StringComparison.OrdinalIgnoreCase) >= 0 &&
                        f312.SetupGuideButtonText.IndexOf("New CPU Setup", StringComparison.OrdinalIgnoreCase) >= 0 &&
                        !f312.IsApplyCurveEnabled &&
                        !f312.IsApplyCurveConfirmedLocked &&
                        !f312.IsStartupButtonEnabled &&
                        !f312.IsStartupSwitchOn &&
                        runSetupBtn != null;

                    bool reopenOk = false;
                    if (runSetupBtn != null)
                    {
                        InvokeControlClick(runSetupBtn);
                        reopenOk = f312.IsGuidedSetupVisible && f312.IsCpuUpgradeWizardActive && f312.CurrentWizardStep == 1;
                    }

                    v312WizardAndTab0Ok = wiz1Ok && wiz2Ok && wiz3Ok && tab0SafeOk && reopenOk;
                }
                uint gdiUpgFormAfter = NativeMethods.GetGuiResources(procHandle, NativeMethods.GR_GDIOBJECTS);
                int gdiUpgFormDelta = (int)gdiUpgFormAfter - (int)gdiUpgFormBefore;

                check(v312SwapModelOk, "v312_cpu_upgrade_model_advisor_and_crash_suppression");
                check(v312DiskAutoOpenOk, "v312_cpu_upgrade_disk_auto_open_overrides_legacy_dismiss");
                check(v312SkipGateOk, "v312_cpu_upgrade_skip_gate_dialog_and_gdi");
                check(v312WizardAndTab0Ok && gdiUpgFormDelta <= 4, "v312_cpu_upgrade_wizard_steps_and_tab0_safety");

                // 45. v3.1.4 Live SMU FMax PBO +200 MHz detection, 4800 RAM / non-zero CO warning parity, & 1:1 Expert Tab 3 badge invariant
                int stock9950Ceil;
                int stock8400Ceil;
                int stock9800Ceil;
                bool fmaxHelperOk =
                    HardwareAdvisor.IsPboFmaxBoostOverrideActive("AMD Ryzen 9 9950X3D 16-Core Processor", true, 5950, out stock9950Ceil) &&
                    stock9950Ceil == 5750 &&
                    !HardwareAdvisor.IsPboFmaxBoostOverrideActive("AMD Ryzen 9 9950X3D 16-Core Processor", true, 5750, out stock9950Ceil) &&
                    HardwareAdvisor.IsPboFmaxBoostOverrideActive("AMD Ryzen 5 8400F 6-Core Processor", true, 4950, out stock8400Ceil) &&
                    stock8400Ceil == 4750 &&
                    !HardwareAdvisor.IsPboFmaxBoostOverrideActive("AMD Ryzen 5 8400F 6-Core Processor", true, 4750, out stock8400Ceil) &&
                    HardwareAdvisor.IsPboFmaxBoostOverrideActive("AMD Ryzen 7 9800X3D 8-Core Processor", true, 5450, out stock9800Ceil) &&
                    stock9800Ceil == 5250;

                // 45a. Paused 9950X3D with live FMax 5950 (+200) despite configuredPpt=170 <= fusedPpt=225
                AppSnapshot snap9950PausedBoost = BuildAdvisorTestSnapshot(
                    "AMD Ryzen 9 9950X3D 16-Core Processor", "Zen5", true, 2, 16,
                    "ASUSTeK COMPUTER INC.", "ROG STRIX X870E-E GAMING WIFI",
                    100.0, "1:1", 3000.0, 3000.0, 2100.0, 1.20, 2, 64, 6000, false, true, false,
                    "BIOS_Current", null, 90.0);
                snap9950PausedBoost.State.HasState = true;
                snap9950PausedBoost.State.Status = "PAUSED";
                snap9950PausedBoost.State.Hardware.InitialFmaxMhz = 5950;
                snap9950PausedBoost.State.Hardware.FusedPowerLimitW = 225;
                snap9950PausedBoost.State.Hardware.ConfiguredPowerLimitW = 170;
                snap9950PausedBoost.LiveCpu.InitialFmaxMhz = 5950;
                snap9950PausedBoost.LiveCpu.FusedPowerLimitW = 225;
                snap9950PausedBoost.LiveCpu.ConfiguredPowerLimitW = 170;
                snap9950PausedBoost.State.PboEnvelope.FmaxMhz = 5950;
                HardwareAdvisorReport rep9950PausedBoost = HardwareAdvisor.BuildReport(snap9950PausedBoost, v3ExpertPrefs, false);
                OnboardingChecklistStep s9950PausedPbo = FindOnboardingStep(rep9950PausedBoost, HardwareAdvisor.StepIdPboBoost);
                AdvisorUnlockItem u9950PausedPbo = rep9950PausedBoost.FindUnlock(HardwareAdvisor.UnlockIdPboPower);

                // 45b. Paused 9800X3D with live FMax 5450 (+200) -> 0 BIOS fixes needed, Setup Guide calm, Expert Tab 3 clean
                AppSnapshot snap9800PausedBoost = BuildAdvisorTestSnapshot(
                    "AMD Ryzen 7 9800X3D 8-Core Processor", "Zen5", true, 1, 8,
                    "ASUSTeK COMPUTER INC.", "ROG STRIX X870E-E GAMING WIFI",
                    100.0, "1:1", 3000.0, 3000.0, 2000.0, 1.20, 2, 32, 6000, false, true, false,
                    "BIOS_Current", null, 90.0);
                snap9800PausedBoost.State.HasState = true;
                snap9800PausedBoost.State.Status = "PAUSED";
                snap9800PausedBoost.State.Hardware.InitialFmaxMhz = 5450;
                snap9800PausedBoost.State.Hardware.FusedPowerLimitW = 162;
                snap9800PausedBoost.State.Hardware.ConfiguredPowerLimitW = 120;
                snap9800PausedBoost.LiveCpu.InitialFmaxMhz = 5450;
                snap9800PausedBoost.LiveCpu.FusedPowerLimitW = 162;
                snap9800PausedBoost.LiveCpu.ConfiguredPowerLimitW = 120;
                snap9800PausedBoost.AdvisorReport = HardwareAdvisor.BuildReport(snap9800PausedBoost, v3ExpertPrefs, false);

                // 45c. Stock 5750 MHz 9950X3D (NeedsAnyBiosChange=true from optional opportunities, 0 StatusWarning unlocks)
                AppSnapshot snap9950StockNoWarn = BuildAdvisorTestSnapshot(
                    "AMD Ryzen 9 9950X3D 16-Core Processor", "Zen5", true, 2, 16,
                    "ASUSTeK COMPUTER INC.", "ROG STRIX X870E-E GAMING WIFI",
                    100.0, "1:1", 3000.0, 3000.0, 2100.0, 1.20, 2, 64, 6000, false, true, false,
                    "BIOS_Current", null, 90.0);
                snap9950StockNoWarn.State.Hardware.InitialFmaxMhz = 5750;
                snap9950StockNoWarn.LiveCpu.InitialFmaxMhz = 5750;
                snap9950StockNoWarn.AdvisorReport = HardwareAdvisor.BuildReport(snap9950StockNoWarn, v3ExpertPrefs, false);

                // 45d. Slow 4800 RAM (EXPO off) -> StatusWarning + BIOS & Unlocks !
                AdvisorUnlockItem uBegRamWarn = rep9950Beg.FindUnlock(HardwareAdvisor.UnlockIdDdr5Uclk);

                // 45e. Non-zero initial BIOS CO before tuning -> bios_co_nonzero StatusWarning + BIOS & Unlocks !
                AppSnapshot snapNonZeroCo = BuildAdvisorTestSnapshot(
                    "AMD Ryzen 7 9800X3D 8-Core Processor", "Zen5", true, 1, 8,
                    "ASUSTeK COMPUTER INC.", "ROG STRIX X870E-E GAMING WIFI",
                    100.0, "1:1", 3000.0, 3000.0, 2000.0, 1.20, 2, 32, 6000, true, true, false,
                    "BIOS_Current", null, 90.0);
                snapNonZeroCo.State.Hardware.InitialFmaxMhz = 5450;
                snapNonZeroCo.LiveCpu.InitialFmaxMhz = 5450;
                snapNonZeroCo.AdvisorReport = HardwareAdvisor.BuildReport(snapNonZeroCo, v3ExpertPrefs, false);
                AdvisorUnlockItem uNonZeroCo = snapNonZeroCo.AdvisorReport.FindUnlock(HardwareAdvisor.UnlockIdBiosCoNonZero);

                bool v314BadgeUiOk = false;
                string v314Dir = Path.Combine(tempRoot, "v314_tab3_badge");
                Directory.CreateDirectory(v314Dir);
                UiPreferences v314ExpPrefs = new UiPreferences { ExperienceMode = UiPreferences.ExperienceModeExpert, OnboardingDismissed = true };
                UiPreferences v314SimpPrefs = new UiPreferences { ExperienceMode = UiPreferences.ExperienceModeSimple, OnboardingDismissed = true };
                using (MainForm f314 = new MainForm(resolvedRepo, v314Dir, true, true))
                {
                    // Boosted 9800X3D -> Setup Guide (not Fix BIOS) + clean BIOS & Unlocks
                    f314.ApplyCustomSnapshotForPreview(snap9800PausedBoost, v314ExpPrefs);
                    f314.SelectTab(3);
                    bool boostedCleanOk =
                        string.Equals(f314.SetupGuideButtonText, "Setup Guide", StringComparison.Ordinal) &&
                        FindChildByText(f314, "BIOS & Unlocks") != null &&
                        FindChildByText(f314, "BIOS & Unlocks  !") == null;

                    // Stock 5750 9950X3D (0 StatusWarning unlocks, NeedsAnyBiosChange=true):
                    // Expert Tab 3 MUST be clean "BIOS & Unlocks" (matching 0 Issues), while Simple Tab 3 is "BIOS Guide  !"
                    f314.ApplyCustomSnapshotForPreview(snap9950StockNoWarn, v314ExpPrefs);
                    f314.SelectTab(3);
                    bool expertNoPhantomOk =
                        FindChildByText(f314, "BIOS & Unlocks") != null &&
                        FindChildByText(f314, "BIOS & Unlocks  !") == null;

                    f314.ApplyCustomSnapshotForPreview(snap9950StockNoWarn, v314SimpPrefs);
                    f314.SelectTab(3);
                    bool simpleShowsGuideAttnOk =
                        FindChildByText(f314, "BIOS Guide  !") != null;

                    // 4800 RAM (EXPO off) -> Expert Tab 3 shows "BIOS & Unlocks  !" matching Warning card
                    snap9950Beginner.AdvisorReport = rep9950Beg;
                    f314.ApplyCustomSnapshotForPreview(snap9950Beginner, v314ExpPrefs);
                    f314.SelectTab(3);
                    bool slowRamShowsAttnOk =
                        FindChildByText(f314, "BIOS & Unlocks  !") != null;

                    // Non-zero BIOS CO -> Expert Tab 3 shows "BIOS & Unlocks  !" matching bios_co_nonzero Warning card
                    f314.ApplyCustomSnapshotForPreview(snapNonZeroCo, v314ExpPrefs);
                    f314.SelectTab(3);
                    bool nonZeroCoShowsAttnOk =
                        FindChildByText(f314, "BIOS & Unlocks  !") != null;

                    v314BadgeUiOk = boostedCleanOk && expertNoPhantomOk && simpleShowsGuideAttnOk && slowRamShowsAttnOk && nonZeroCoShowsAttnOk;
                }

                check(
                    fmaxHelperOk &&
                    s9950PausedPbo != null && !s9950PausedPbo.NeedsBiosChange &&
                    string.Equals(s9950PausedPbo.LiveVerifyStatus, OnboardingChecklistStep.VerifyVerified, StringComparison.Ordinal) &&
                    s9950PausedPbo.LiveVerifyText.IndexOf("5950", StringComparison.Ordinal) >= 0 &&
                    u9950PausedPbo != null && !u9950PausedPbo.IsActionable &&
                    string.Equals(u9950PausedPbo.Status, AdvisorUnlockItem.StatusActive, StringComparison.Ordinal) &&
                    u9950PausedPbo.BadgeText.IndexOf("5950", StringComparison.Ordinal) >= 0 &&
                    !snap9800PausedBoost.AdvisorReport.NeedsAnyBiosChange &&
                    snap9800PausedBoost.AdvisorReport.NeedsBiosChangeCount == 0 &&
                    snap9950StockNoWarn.AdvisorReport.NeedsAnyBiosChange &&
                    uBegRamWarn != null && string.Equals(uBegRamWarn.Status, AdvisorUnlockItem.StatusWarning, StringComparison.Ordinal) &&
                    uBegRamWarn.BadgeText.IndexOf("Turn On EXPO", StringComparison.Ordinal) >= 0 &&
                    uNonZeroCo != null && string.Equals(uNonZeroCo.Status, AdvisorUnlockItem.StatusWarning, StringComparison.Ordinal) &&
                    uNonZeroCo.BadgeText.IndexOf("Reset CO = 0", StringComparison.Ordinal) >= 0 &&
                    v314BadgeUiOk,
                    "v314_fmax_pbo_detection_warning_parity_and_expert_tab3_badge_invariant");

                // 46. v3.2.0 Cross-PC Offline UV1:... Transfer Code Codec, Cloud Code Normalization, Anywhere Phone QR URL,
                //     In-Memory Completed-Run History Backfill, History-to-Profile Conversion, ProfileInspectorDialog,
                //     Upgraded ImportSourceDialog, & Other-CPU View/QR Enablement + Zero GDI Leaks
                RunHistoryEntry hist8400 = new RunHistoryEntry
                {
                    Id = "hist-8400f-100",
                    CompletedUtc = "2026-12-11T04:35:00Z",
                    ProfileName = "Overnight",
                    CpuName = "AMD Ryzen 5 8400F 6-Core Processor",
                    Cpuid = "00A70F52",
                    PhysicalCores = 6,
                    AvgFinalCo = -36.0,
                    CoMap = "0:-36,1:-36,2:-35,3:-37,4:-36,5:-36",
                    SoakHours = 4.25,
                    SiliconTier = "Platinum",
                    SiliconTopPercent = 5.0,
                    BclkMhz = 100.0,
                    TruePeakFmaxMhz = 4950,
                    PeakTempC = 64.2
                };
                CpuIdentity fakeLive9950 = new CpuIdentity
                {
                    CpuName = "AMD Ryzen 9 9950X3D 16-Core Processor",
                    Cpuid = "00B40F40",
                    PhysicalCores = 16,
                    LogicalThreads = 32,
                    Ccds = 2,
                    IsX3d = true,
                    BclkMhz = 100.0,
                    MbVendor = "ASUSTeK COMPUTER INC.",
                    MbName = "ROG STRIX X870E-E GAMING WIFI"
                };

                SavedProfileEntry prof8400Other = StateService.BuildSavedProfileFromHistoryEntry(hist8400, fakeLive9950);
                if (prof8400Other != null)
                {
                    prof8400Other.Notes = @"Exported from C:\Users\Daniel\Desktop\old-8400f.json on B650M";
                }
                string uv1_6c = StateService.EncodeOfflineTransferCode(prof8400Other);
                SavedProfileEntry dec6c;
                string dec6cErr;
                bool dec6cOk = StateService.TryDecodeOfflineTransferCode(uv1_6c, fakeLive9950, out dec6c, out dec6cErr);
                int[] dec6cCos = StateService.ExtractCoreOffsets(dec6c);

                // 16C 9950X3D + Zen 5 Curve Shaper roundtrip
                Dictionary<string, object> raw16State = new Dictionary<string, object>();
                Dictionary<string, object> raw16Hw = new Dictionary<string, object>();
                raw16Hw["cpuName"] = "AMD Ryzen 9 9950X3D 16-Core Processor";
                raw16Hw["cpuid"] = "00B40F40";
                raw16Hw["physicalCores"] = 16;
                raw16Hw["ccds"] = 2;
                raw16Hw["isX3d"] = true;
                raw16Hw["bclkMhz"] = 100.0;
                raw16Hw["effectiveMaxTempC"] = 90.0;
                Dictionary<string, object> raw16Cores = new Dictionary<string, object>();
                for (int ci16 = 0; ci16 < 16; ci16++)
                {
                    int co16 = -27 + (ci16 % 5);
                    Dictionary<string, object> cm16 = new Dictionary<string, object>();
                    cm16["logicalCore"] = ci16;
                    cm16["physicalSlot"] = ci16;
                    cm16["ccd"] = ci16 >= 8 ? 1 : 0;
                    cm16["discoveredFinalCo"] = co16;
                    cm16["userAdjustCo"] = 0;
                    cm16["finalRecommendedCo"] = co16;
                    raw16Cores[ci16.ToString(CultureInfo.InvariantCulture)] = cm16;
                }
                raw16State["status"] = "COMPLETED";
                raw16State["profileName"] = "Overnight";
                raw16State["safetyBufferCo"] = 3;
                raw16State["hardware"] = raw16Hw;
                raw16State["cores"] = raw16Cores;
                raw16State["curveShaper"] = StateService.BuildCurveShaperStateDict("high:0,-9,-9;max:0,-6,-6");
                SavedProfileEntry prof16Cs = new SavedProfileEntry
                {
                    Id = "9950x3d-cs",
                    Name = "9950X3D — Daily + Curve Shaper",
                    CpuName = "AMD Ryzen 9 9950X3D 16-Core Processor",
                    Cpuid = "00B40F40",
                    PhysicalCores = 16,
                    Ccds = 2,
                    IsX3d = true,
                    BclkMhz = 100.0,
                    TuningProfile = "Overnight",
                    PboMode = "BIOS_Current",
                    PboPpt = 200,
                    FmaxMhz = 5950,
                    Notes = "PBO Motherboard + Zen 5 CS",
                    AvgCo = -25.1,
                    MinCo = -27,
                    MaxCo = -23,
                    MatchesLiveCpu = true,
                    RawState = raw16State
                };
                string uv1_16c = StateService.EncodeOfflineTransferCode(prof16Cs);
                SavedProfileEntry dec16c;
                string dec16cErr;
                bool dec16cOk = StateService.TryDecodeOfflineTransferCode(uv1_16c, fakeLive9950, out dec16c, out dec16cErr);
                int[] dec16cCos = StateService.ExtractCoreOffsets(dec16c);
                string dec16CsSpec = StateService.ExtractCurveShaperSpec(dec16c);

                // Corrupt UV1 rejection
                SavedProfileEntry badProf;
                string badErr1;
                string badErr2;
                string badErr3;
                bool rejectBad1 = !StateService.TryDecodeOfflineTransferCode("NOTUV1:abc", fakeLive9950, out badProf, out badErr1) && !string.IsNullOrEmpty(badErr1);
                bool rejectBad2 = !StateService.TryDecodeOfflineTransferCode("UV1:!!!corrupt***", fakeLive9950, out badProf, out badErr2) && !string.IsNullOrEmpty(badErr2);
                bool rejectBad3 = !StateService.TryDecodeOfflineTransferCode("UV1:AAAA", fakeLive9950, out badProf, out badErr3) && !string.IsNullOrEmpty(badErr3);

                // 8-char cloud code normalization
                string nc1;
                string nc2;
                string nc3;
                string ncBad;
                bool cloudNormOk =
                    StateService.TryNormalizeCloudShareCode(" abcd efgh ", out nc1) && string.Equals(nc1, "ABCD-EFGH", StringComparison.Ordinal) &&
                    StateService.TryNormalizeCloudShareCode("uv-2345-6789", out nc2) && string.Equals(nc2, "2345-6789", StringComparison.Ordinal) &&
                    StateService.TryNormalizeCloudShareCode("UV:a2b3c4d5", out nc3) && string.Equals(nc3, "A2B3-C4D5", StringComparison.Ordinal) &&
                    !StateService.TryNormalizeCloudShareCode("short", out ncBad) &&
                    !StateService.TryNormalizeCloudShareCode("ABCD-EFG!", out ncBad);

                check(
                    prof8400Other != null &&
                    !prof8400Other.MatchesLiveCpu &&
                    uv1_6c.StartsWith("UV1:", StringComparison.Ordinal) &&
                    dec6cOk && string.IsNullOrEmpty(dec6cErr) &&
                    dec6c != null &&
                    dec6cCos.Length == 6 && dec6cCos[0] == -36 && dec6cCos[2] == -35 && dec6cCos[3] == -37 &&
                    dec6c.Notes.IndexOf(@"C:\Users\", StringComparison.OrdinalIgnoreCase) < 0 &&
                    dec6c.Notes.IndexOf("[path]", StringComparison.Ordinal) >= 0 &&
                    uv1_16c.StartsWith("UV1:", StringComparison.Ordinal) &&
                    dec16cOk && string.IsNullOrEmpty(dec16cErr) &&
                    dec16c != null && dec16cCos.Length == 16 && dec16cCos[0] == -27 && dec16cCos[15] == -27 &&
                    string.Equals(dec16CsSpec, "high:0,-9,-9;max:0,-6,-6", StringComparison.Ordinal) &&
                    dec16c.PboPpt.HasValue && dec16c.PboPpt.Value == 200 &&
                    dec16c.FmaxMhz.HasValue && dec16c.FmaxMhz.Value == 5950 &&
                    rejectBad1 && rejectBad2 && rejectBad3 &&
                    cloudNormOk,
                    "v320_offline_uv1_transfer_codec_and_cloud_code_normalization");

                // 46b. BuildAnywhereBiosQrUrl (6C, 16C + Curve Shaper, 32C worst-case <= 130 UTF-8 bytes + valid QrMatrix + vendor switching)
                StringBuilder co32Summary = new StringBuilder();
                for (int c32 = 0; c32 < 32; c32++)
                {
                    if (c32 > 0) co32Summary.Append(',');
                    co32Summary.AppendFormat(CultureInfo.InvariantCulture, "{0}:{1}", c32, -30 + (c32 % 11));
                }
                SavedProfileEntry prof32Worst = new SavedProfileEntry
                {
                    Id = "tr-32c-extreme",
                    Name = "Very Long 32-Core Stress Profile With Lots Of Extra Words",
                    CpuName = "AMD Ryzen Threadripper 9970X 32-Core Processor",
                    PhysicalCores = 32,
                    Ccds = 4,
                    BclkMhz = 102.5,
                    CoSummary = co32Summary.ToString()
                };

                string qrUrl6A = StateService.BuildAnywhereBiosQrUrl(prof8400Other, "A");
                string qrUrl6M = StateService.BuildAnywhereBiosQrUrl(prof8400Other, "M");
                string qrUrl6G = StateService.BuildAnywhereBiosQrUrl(prof8400Other, "G");
                string qrUrl6R = StateService.BuildAnywhereBiosQrUrl(prof8400Other, "R");
                string qrUrl16 = StateService.BuildAnywhereBiosQrUrl(prof16Cs, "A");
                string qrUrl32 = StateService.BuildAnywhereBiosQrUrl(prof32Worst, "G");

                bool[,] qrMat6 = QrMatrix.Encode(qrUrl6A);
                bool[,] qrMat16 = QrMatrix.Encode(qrUrl16);
                bool[,] qrMat32 = QrMatrix.Encode(qrUrl32);

                check(
                    qrUrl6A.StartsWith("https://undervolty-api.undervolty.workers.dev/b?v=A&h=", StringComparison.Ordinal) &&
                    qrUrl6M.IndexOf("?v=M&", StringComparison.Ordinal) > 0 &&
                    qrUrl6G.IndexOf("?v=G&", StringComparison.Ordinal) > 0 &&
                    qrUrl6R.IndexOf("?v=R&", StringComparison.Ordinal) > 0 &&
                    qrUrl6A.IndexOf("&b=100", StringComparison.Ordinal) > 0 &&
                    qrUrl6A.IndexOf("&cpu=8400F", StringComparison.Ordinal) > 0 &&
                    Encoding.UTF8.GetByteCount(qrUrl6A) <= 130 &&
                    qrUrl16.IndexOf("&cs=H-9,M-6", StringComparison.Ordinal) > 0 &&
                    Encoding.UTF8.GetByteCount(qrUrl16) <= 130 &&
                    qrUrl32.StartsWith("https://undervolty-api.undervolty.workers.dev/b?v=G&h=", StringComparison.Ordinal) &&
                    Encoding.UTF8.GetByteCount(qrUrl32) <= 130 &&
                    qrMat6 != null && qrMat6.GetLength(0) >= 21 &&
                    qrMat16 != null && qrMat16.GetLength(0) >= 21 &&
                    qrMat32 != null && qrMat32.GetLength(0) >= 21,
                    "v320_anywhere_bios_qr_url_6c_16c_cs_32c_and_vendor_switch");

                // 46c. In-memory completed-run history backfill (without mutating disk) + History -> SaveProfileEntry
                string v320HistRoot = Path.Combine(tempRoot, "v320_hist_backfill");
                string v320HistStateDir = Path.Combine(v320HistRoot, "state");
                string v320HistProfDir = Path.Combine(v320HistRoot, "profiles");
                Directory.CreateDirectory(v320HistStateDir);
                Directory.CreateDirectory(v320HistProfDir);
                CpuIdentity realLiveCpu = StateService.GetLiveCpuIdentity();
                string liveCpuSafe = string.IsNullOrEmpty(realLiveCpu.CpuName) ? "AMD Ryzen 5 8400F 6-Core Processor" : realLiveCpu.CpuName;
                int liveCoresSafe = realLiveCpu.PhysicalCores > 0 ? realLiveCpu.PhysicalCores : 6;
                StringBuilder liveCoresJson = new StringBuilder();
                for (int lcIdx = 0; lcIdx < liveCoresSafe; lcIdx++)
                {
                    if (lcIdx > 0) liveCoresJson.Append(',');
                    liveCoresJson.AppendFormat(
                        CultureInfo.InvariantCulture,
                        "\"{0}\":{{\"logicalCore\":{0},\"ccd\":0,\"discoveredFinalCo\":-24,\"userAdjustCo\":0,\"finalRecommendedCo\":-24}}",
                        lcIdx);
                }
                string backfillStateJson = string.Format(
                    CultureInfo.InvariantCulture,
                    "{{\"schemaVersion\":2,\"status\":\"COMPLETED\",\"profileName\":\"Express\",\"completedUtc\":\"2026-12-23T18:30:00Z\",\"updatedUtc\":\"2026-12-23T18:30:00Z\",\"safetyBufferCo\":2,\"hardware\":{{\"cpuName\":{0},\"cpuid\":{1},\"physicalCores\":{2},\"bclkMhz\":100.0,\"effectiveMaxTempC\":92.0}},\"cores\":{{{3}}}}}",
                    StateService.CreateSerializer().Serialize(liveCpuSafe),
                    StateService.CreateSerializer().Serialize(realLiveCpu.Cpuid ?? string.Empty),
                    liveCoresSafe,
                    liveCoresJson.ToString());
                StateService.WriteTextAtomic(Path.Combine(v320HistStateDir, "state.json"), backfillStateJson);

                string histFilePath = Path.Combine(v320HistStateDir, "run_history.json");
                AppSnapshot bfSnap = StateService.LoadSnapshot(v320HistRoot, v320HistStateDir, false);
                bool bfInsertedNoDiskWrite =
                    bfSnap.RunHistory != null &&
                    bfSnap.RunHistory.Count == 1 &&
                    string.Equals(bfSnap.RunHistory[0].CompletedUtc, "2026-12-23T18:30:00Z", StringComparison.Ordinal) &&
                    !File.Exists(histFilePath);

                // Calling EnsureCompletedStateInRunHistory again does NOT duplicate (within 5 min / same CompletedUtc)
                StateService.EnsureCompletedStateInRunHistory(bfSnap);
                bool bfIdempotent = bfSnap.RunHistory != null && bfSnap.RunHistory.Count == 1;

                // Save History-converted 8400F profile into profiles\ via SaveProfileEntry
                string saveHistErr;
                SavedProfileEntry savedHistProf = StateService.SaveProfileEntry(prof8400Other, v320HistProfDir, fakeLive9950, out saveHistErr);
                List<SavedProfileEntry> reloadedHistProfs = StateService.LoadSavedProfiles(v320HistProfDir, fakeLive9950);

                check(
                    bfInsertedNoDiskWrite &&
                    bfIdempotent &&
                    savedHistProf != null &&
                    string.IsNullOrEmpty(saveHistErr) &&
                    reloadedHistProfs.Count == 1 &&
                    reloadedHistProfs[0].PhysicalCores == 6 &&
                    !reloadedHistProfs[0].MatchesLiveCpu,
                    "v320_in_memory_history_backfill_and_history_to_profile_save");

                // 46d. Offscreen render + GDI leak check (<= 2 handles) for ProfileInspectorDialog (8400F Other CPU + 16C CS),
                //      upgraded ImportSourceDialog, ProfileVaultControl Simple/Expert (View / QR enabled on Other CPU!), and TuneHistoryControl
                // Warm up GDI fonts/caches once before measuring delta
                using (ProfileInspectorDialog warmInsp = new ProfileInspectorDialog(prof8400Other, "ASUS", true, null))
                using (Bitmap wInspBmp = warmInsp.RenderDialogBitmap())
                {
                    if (wInspBmp == null || wInspBmp.Width < 700) throw new InvalidOperationException("Unexpected ProfileInspectorDialog width.");
                }
                using (ImportSourceDialog warmImp = new ImportSourceDialog(new List<PortableFolderCandidate>()))
                using (Bitmap wImpBmp = warmImp.RenderOffscreenBitmap())
                {
                    if (wImpBmp == null || wImpBmp.Width < 500) throw new InvalidOperationException("Unexpected ImportSourceDialog width.");
                }

                uint gdiV320Before = NativeMethods.GetGuiResources(procHandle, NativeMethods.GR_GDIOBJECTS);
                bool v320InspectorOk = false;
                bool v320ImportDlgOk = false;
                bool v320VaultOtherCpuOk = false;
                bool v320HistoryCtrlOk = false;

                using (ProfileInspectorDialog insp8400 = new ProfileInspectorDialog(prof8400Other, "ASUS", false, null))
                {
                    string initUrl = insp8400.CurrentQrUrl;
                    insp8400.SelectVendorForTest("M");
                    string msiUrl = insp8400.CurrentQrUrl;
                    insp8400.SelectVendorForTest("G");
                    string gigUrl = insp8400.CurrentQrUrl;
                    insp8400.SelectVendorForTest("R");
                    string asrUrl = insp8400.CurrentQrUrl;
                    insp8400.SelectVendorForTest("A");
                    using (Bitmap bmpInsp8400 = insp8400.RenderDialogBitmap())
                    using (ProfileInspectorDialog insp16 = new ProfileInspectorDialog(prof16Cs, "MSI", true, null))
                    using (Bitmap bmpInsp16 = insp16.RenderDialogBitmap())
                    {
                        v320InspectorOk =
                            initUrl.IndexOf("?v=A&", StringComparison.Ordinal) > 0 &&
                            msiUrl.IndexOf("?v=M&", StringComparison.Ordinal) > 0 &&
                            gigUrl.IndexOf("?v=G&", StringComparison.Ordinal) > 0 &&
                            asrUrl.IndexOf("?v=R&", StringComparison.Ordinal) > 0 &&
                            HasDialogRenderedContent(bmpInsp8400, bmpInsp8400.Width, bmpInsp8400.Height) &&
                            HasDialogRenderedContent(bmpInsp16, bmpInsp16.Width, bmpInsp16.Height);
                    }
                }

                using (ImportSourceDialog impV320 = new ImportSourceDialog(new List<PortableFolderCandidate>()))
                using (Bitmap bmpImpV320 = impV320.RenderOffscreenBitmap())
                {
                    v320ImportDlgOk = bmpImpV320 != null && HasDialogRenderedContent(bmpImpV320, bmpImpV320.Width, bmpImpV320.Height);
                }

                using (ProfileVaultControl pvV320 = new ProfileVaultControl())
                {
                    pvV320.Size = new Size(1040, 320);
                    List<SavedProfileEntry> mixedProfs = new List<SavedProfileEntry> { prof16Cs, prof8400Other };
                    pvV320.SetProfiles(mixedProfs, 74200.0, -25.1);

                    pvV320.SimpleMode = true;
                    using (Bitmap bmpSimpleV = new Bitmap(1040, 320, System.Drawing.Imaging.PixelFormat.Format32bppArgb))
                    {
                        pvV320.DrawToBitmap(bmpSimpleV, new Rectangle(0, 0, 1040, 320));
                        bool simpleViewOtherEnabled = pvV320.HasEnabledActionForProfile(prof8400Other.Id, SavedProfileRowAction.View);
                        bool simpleLoadOtherDisabled = !pvV320.HasEnabledActionForProfile(prof8400Other.Id, SavedProfileRowAction.Load);
                        bool simpleViewMatchEnabled = pvV320.HasEnabledActionForProfile(prof16Cs.Id, SavedProfileRowAction.View);

                        pvV320.SimpleMode = false;
                        using (Bitmap bmpExpertV = new Bitmap(1040, 320, System.Drawing.Imaging.PixelFormat.Format32bppArgb))
                        {
                            pvV320.DrawToBitmap(bmpExpertV, new Rectangle(0, 0, 1040, 320));
                            bool expViewOtherEnabled = pvV320.HasEnabledActionForProfile(prof8400Other.Id, SavedProfileRowAction.View);
                            bool expLoadOtherDisabled = !pvV320.HasEnabledActionForProfile(prof8400Other.Id, SavedProfileRowAction.Load);
                            bool expDelOtherEnabled = pvV320.HasEnabledActionForProfile(prof8400Other.Id, SavedProfileRowAction.Delete);
                            v320VaultOtherCpuOk =
                                simpleViewOtherEnabled && simpleLoadOtherDisabled && simpleViewMatchEnabled &&
                                expViewOtherEnabled && expLoadOtherDisabled && expDelOtherEnabled &&
                                HasDialogRenderedContent(bmpSimpleV, 1040, 320) &&
                                HasDialogRenderedContent(bmpExpertV, 1040, 320);
                        }
                    }
                }

                using (TuneHistoryControl thV320 = new TuneHistoryControl())
                {
                    thV320.Size = new Size(1040, 220);
                    thV320.SetEntries(new List<RunHistoryEntry> { hist8400 });
                    using (Bitmap bmpHist = new Bitmap(1040, 220, System.Drawing.Imaging.PixelFormat.Format32bppArgb))
                    {
                        thV320.DrawToBitmap(bmpHist, new Rectangle(0, 0, 1040, 220));
                        v320HistoryCtrlOk = HasDialogRenderedContent(bmpHist, 1040, 220);
                    }
                }

                uint gdiV320After = NativeMethods.GetGuiResources(procHandle, NativeMethods.GR_GDIOBJECTS);
                int gdiV320Delta = (int)gdiV320After - (int)gdiV320Before;
                check(
                    v320InspectorOk &&
                    v320ImportDlgOk &&
                    v320VaultOtherCpuOk &&
                    v320HistoryCtrlOk &&
                    gdiV320Delta <= 2,
                    "v320_profile_inspector_import_dialog_other_cpu_view_qr_and_gdi");

                // 46e. v3.2.0 5-State Dual-CCD X3D CPPC Auto/Driver vs Windows Chipset Driver check
                AppSnapshot snapCppc9950 = BuildAdvisorTestSnapshot(
                    "AMD Ryzen 9 9950X3D 16-Core Processor", "Zen5", true, 2, 16,
                    "ASUSTeK COMPUTER INC.", "ROG STRIX X870E-E GAMING WIFI",
                    100.0, "1:1", 3000.0, 3000.0, 2000.0, 1.22, 2, 64, 6000, true, true, false,
                    "BIOS_Current", null, 92.0);
                HardwareAdvisorReport repCppcMissing = HardwareAdvisor.BuildReport(snapCppc9950, null, false, true, false, false, true);
                HardwareAdvisorReport repCppcStopped = HardwareAdvisor.BuildReport(snapCppc9950, null, false, true, true, false, true);
                HardwareAdvisorReport repCppcGmOff = HardwareAdvisor.BuildReport(snapCppc9950, null, false, true, true, true, false);
                HardwareAdvisorReport repCppcActive = HardwareAdvisor.BuildReport(snapCppc9950, null, false, true, true, true, true);
                HardwareAdvisorReport repCppcUnprobed = HardwareAdvisor.BuildReport(snapCppc9950, null, false, false, false, false, null);

                AdvisorUnlockItem uCppcMissing = repCppcMissing.FindUnlock(HardwareAdvisor.UnlockIdX3dParking);
                OnboardingChecklistStep sCppcMissing = FindOnboardingStep(repCppcMissing, HardwareAdvisor.StepIdCppcDriver);
                AdvisorUnlockItem uCppcStopped = repCppcStopped.FindUnlock(HardwareAdvisor.UnlockIdX3dParking);
                OnboardingChecklistStep sCppcStopped = FindOnboardingStep(repCppcStopped, HardwareAdvisor.StepIdCppcDriver);
                AdvisorUnlockItem uCppcGmOff = repCppcGmOff.FindUnlock(HardwareAdvisor.UnlockIdX3dParking);
                OnboardingChecklistStep sCppcGmOff = FindOnboardingStep(repCppcGmOff, HardwareAdvisor.StepIdCppcDriver);
                AdvisorUnlockItem uCppcActive = repCppcActive.FindUnlock(HardwareAdvisor.UnlockIdX3dParking);
                OnboardingChecklistStep sCppcActive = FindOnboardingStep(repCppcActive, HardwareAdvisor.StepIdCppcDriver);
                AdvisorUnlockItem uCppcUnprobed = repCppcUnprobed.FindUnlock(HardwareAdvisor.UnlockIdX3dParking);
                OnboardingChecklistStep sCppcUnprobed = FindOnboardingStep(repCppcUnprobed, HardwareAdvisor.StepIdCppcDriver);

                check(
                    uCppcMissing != null && sCppcMissing != null &&
                    string.Equals(uCppcMissing.Status, AdvisorUnlockItem.StatusWarning, StringComparison.Ordinal) &&
                    string.Equals(uCppcMissing.BadgeText, "⚠ Install AMD Driver", StringComparison.Ordinal) &&
                    !sCppcMissing.NeedsBiosChange &&
                    uCppcStopped != null && sCppcStopped != null &&
                    string.Equals(uCppcStopped.Status, AdvisorUnlockItem.StatusWarning, StringComparison.Ordinal) &&
                    sCppcStopped.NeedsBiosChange &&
                    string.Equals(sCppcStopped.TargetValuePill, "Auto (or Driver)", StringComparison.Ordinal) &&
                    uCppcGmOff != null && sCppcGmOff != null &&
                    string.Equals(uCppcGmOff.Status, AdvisorUnlockItem.StatusWarning, StringComparison.Ordinal) &&
                    !sCppcGmOff.NeedsBiosChange &&
                    uCppcActive != null && sCppcActive != null &&
                    string.Equals(uCppcActive.Status, AdvisorUnlockItem.StatusActive, StringComparison.Ordinal) &&
                    !sCppcActive.NeedsBiosChange &&
                    uCppcUnprobed != null && sCppcUnprobed != null &&
                    string.Equals(uCppcUnprobed.Status, AdvisorUnlockItem.StatusOpportunity, StringComparison.Ordinal) &&
                    !sCppcUnprobed.NeedsBiosChange &&
                    string.Equals(sCppcUnprobed.TargetValuePill, "Auto / Driver", StringComparison.Ordinal),
                    "v320_cppc_5state_driver_vs_bios");

                // 47. v3.2.1 Fresh Windows 11 Bootstrapper, Cancel vs Launch Error Classification,
                //     Boot-Bound live_smu_cache.json (8400F + ASRock +200 MHz), & Anywhere Setup BIOS QR URL
                // 47a. BuildBootstrapPowerShell51Arguments UTF-16LE Base64 roundtrip & Windows PowerShell 5.1 resolution
                string repoRootV321 = StateService.ResolveRepoRoot();
                string bootScriptSample = Path.Combine(repoRootV321, "scripts", "Bootstrap-PowerShell7.ps1");
                string rawPwshArgs = "-NoProfile -ExecutionPolicy Bypass -NoExit -File \"C:\\Program Files\\Undervolty\\scripts\\Start-OverclockFinder.ps1\" -Profile Standard -SkipBootGrace";
                string ps51Args = StateService.BuildBootstrapPowerShell51Arguments(bootScriptSample, repoRootV321, rawPwshArgs, string.Empty, true, false);
                string expectedB64 = Convert.ToBase64String(Encoding.Unicode.GetBytes(rawPwshArgs));
                string ps51HiddenArgs = StateService.BuildBootstrapPowerShell51Arguments(bootScriptSample, repoRootV321, string.Empty, "QUJD", false, true);
                string ps51Exe = StateService.ResolveWindowsPowerShell51Executable();
                check(
                    !string.IsNullOrEmpty(ps51Exe) &&
                    ps51Exe.EndsWith("powershell.exe", StringComparison.OrdinalIgnoreCase) &&
                    ps51Args.IndexOf("-FullPwshArgsB64 \"" + expectedB64 + "\"", StringComparison.Ordinal) > 0 &&
                    ps51Args.IndexOf("-KeepOpen", StringComparison.Ordinal) > 0 &&
                    ps51Args.IndexOf("-WindowStyle Hidden", StringComparison.Ordinal) < 0 &&
                    ps51HiddenArgs.IndexOf("-WindowStyle Hidden", StringComparison.Ordinal) > 0 &&
                    ps51HiddenArgs.IndexOf("-TargetEncodedCommand \"QUJD\"", StringComparison.Ordinal) > 0 &&
                    ps51HiddenArgs.IndexOf("-Quiet", StringComparison.Ordinal) > 0,
                    "v321_bootstrap_ps51_args_and_roundtrip");

                // 47b. IsUserCancelledError classification (prevents launch errors from masquerading as "Cancelled")
                check(
                    StateService.IsUserCancelledError("Elevation was cancelled by user.") &&
                    StateService.IsUserCancelledError("Operation canceled by user") &&
                    !StateService.IsUserCancelledError("The system cannot find the file specified") &&
                    !StateService.IsUserCancelledError("Elevated action exited with code 1.") &&
                    !StateService.IsUserCancelledError(string.Empty),
                    "v321_cancel_vs_launch_error_classification");

                // 47c. Boot-bound live_smu_cache.json loading for fresh ASRock + 8400F (65W TDP <= 88W fused, FMax = 4950 MHz)
                //      AND stale bootTimeUtc rejection across reboots
                string v321SmuDir = Path.Combine(tempRoot, "v321_smu_cache");
                Directory.CreateDirectory(v321SmuDir);
                DateTime testBootUtc = new DateTime(2026, 12, 24, 10, 0, 0, DateTimeKind.Utc);
                string smuCacheJson =
                    "{\"schemaVersion\":1,\"source\":\"smu_probe\",\"bootTimeUtc\":\"" + testBootUtc.ToString("O", CultureInfo.InvariantCulture) + "\"," +
                    "\"cpu\":{\"name\":\"AMD Ryzen 5 8400F 6-Core Processor\",\"cpuid\":\"0x00A70F52\",\"archGeneration\":\"Zen4\",\"isX3d\":false,\"mbVendor\":\"ASRock\",\"mbName\":\"B650M-HDV/M.2\"}," +
                    "\"topology\":{\"physicalCores\":6,\"logicalThreads\":12,\"ccds\":1}," +
                    "\"pbo\":{\"fmaxMhz\":4950,\"configuredPowerLimitW\":65,\"fusedPowerLimitW\":88,\"hasNonZeroCo\":false}," +
                    "\"memoryAndFabric\":{\"mclkMhz\":3000,\"uclkMhz\":3000,\"fclkMhz\":2000,\"vddcrSocV\":1.21,\"uclkMode\":\"1:1\",\"expoActive\":true}}";
                File.WriteAllText(Path.Combine(v321SmuDir, "live_smu_cache.json"), smuCacheJson, new UTF8Encoding(false));

                CpuIdentity fresh8400Live = new CpuIdentity();
                fresh8400Live.CpuName = "AMD Ryzen 5 8400F 6-Core Processor";
                fresh8400Live.Cpuid = "0x00A70F52";
                fresh8400Live.PhysicalCores = 6;
                fresh8400Live.LogicalThreads = 12;
                fresh8400Live.Ccds = 1;
                fresh8400Live.MbVendor = "ASRock";
                fresh8400Live.MbName = "B650M-HDV/M.2";
                fresh8400Live.DimmCount = 1;
                fresh8400Live.TotalRamGb = 16;
                fresh8400Live.RamSpeedMts = 6000;
                HardwareInfo fresh8400Hw = new HardwareInfo();
                fresh8400Hw.CpuName = fresh8400Live.CpuName;
                fresh8400Hw.MbVendor = fresh8400Live.MbVendor;
                fresh8400Hw.MbName = fresh8400Live.MbName;

                bool loadedSameBoot = StateService.LoadLiveSmuCacheIfCurrentBoot(v321SmuDir, fresh8400Live, fresh8400Hw, testBootUtc.AddSeconds(45));
                AppSnapshot fresh8400Snap = new AppSnapshot();
                fresh8400Snap.LiveCpu = fresh8400Live;
                fresh8400Snap.State.Hardware = fresh8400Hw;
                fresh8400Snap.BiosGuide = StateService.ResolveVendorBiosGuide("ASRock", "B650M-HDV/M.2");
                HardwareAdvisorReport repFresh8400 = HardwareAdvisor.BuildReport(fresh8400Snap, null, false);
                OnboardingChecklistStep pboStep8400 = FindOnboardingStep(repFresh8400, HardwareAdvisor.StepIdPboBoost);

                // Stale boot (10 minutes later = new boot session) MUST be rejected!
                CpuIdentity stale8400Live = StateService.CloneCpuIdentity(fresh8400Live);
                stale8400Live.InitialFmaxMhz = 0;
                stale8400Live.ConfiguredPowerLimitW = 0;
                stale8400Live.FusedPowerLimitW = 0;
                bool loadedStaleBoot = StateService.LoadLiveSmuCacheIfCurrentBoot(v321SmuDir, stale8400Live, null, testBootUtc.AddMinutes(10));

                // Mismatched CPUID MUST be rejected!
                CpuIdentity swapped9950Live = new CpuIdentity();
                swapped9950Live.CpuName = "AMD Ryzen 9 9950X3D 16-Core Processor";
                swapped9950Live.Cpuid = "0x00B40F40";
                bool loadedWrongCpu = StateService.LoadLiveSmuCacheIfCurrentBoot(v321SmuDir, swapped9950Live, null, testBootUtc.AddSeconds(10));

                check(
                    loadedSameBoot &&
                    fresh8400Live.InitialFmaxMhz == 4950 &&
                    fresh8400Live.ConfiguredPowerLimitW == 65 &&
                    fresh8400Live.FusedPowerLimitW == 88 &&
                    pboStep8400 != null &&
                    !pboStep8400.NeedsBiosChange &&
                    pboStep8400.LiveVerifyText.IndexOf("4950", StringComparison.Ordinal) >= 0 &&
                    !repFresh8400.NeedsAnyBiosChange &&
                    !loadedStaleBoot &&
                    stale8400Live.InitialFmaxMhz == 0 &&
                    !loadedWrongCpu &&
                    swapped9950Live.InitialFmaxMhz == 0,
                    "v321_live_smu_cache_boot_bound_and_asrock_8400f_pbo_verified");

                // 47d. BuildAnywhereBiosSetupQrUrl for ASRock 8400F, 9950X3D Dual-CCD, and locked 7800X3D + 4 DIMMs
                string setupUrl8400 = HardwareAdvisor.BuildAnywhereBiosSetupQrUrl(repFresh8400);
                string setupUrl9950 = HardwareAdvisor.BuildAnywhereBiosSetupQrUrl(repCppcActive);
                HardwareAdvisorReport rep7800D4 = new HardwareAdvisorReport();
                rep7800D4.MbVendor = "MSI";
                rep7800D4.CpuName = "AMD Ryzen 7 7800X3D 8-Core Processor";
                rep7800D4.DimmCount = 4;
                rep7800D4.SupportsFmaxBoostOverride = false;
                rep7800D4.IsDualCcdX3d = false;
                string setupUrl7800 = HardwareAdvisor.BuildAnywhereBiosSetupQrUrl(rep7800D4);

                bool[,] qrSetup8400 = QrMatrix.Encode(setupUrl8400);
                bool[,] qrSetup9950 = QrMatrix.Encode(setupUrl9950);
                bool[,] qrSetup7800 = QrMatrix.Encode(setupUrl7800);
                check(
                    setupUrl8400.StartsWith("https://undervolty-api.undervolty.workers.dev/b?v=R&cpu=8400F&m=setup", StringComparison.Ordinal) &&
                    Encoding.UTF8.GetByteCount(setupUrl8400) <= 130 &&
                    setupUrl9950.IndexOf("v=A&cpu=9950X3D&m=setup", StringComparison.Ordinal) > 0 &&
                    setupUrl9950.IndexOf("&x3d=2", StringComparison.Ordinal) > 0 &&
                    Encoding.UTF8.GetByteCount(setupUrl9950) <= 130 &&
                    setupUrl7800.IndexOf("v=M&cpu=7800X3D&m=setup", StringComparison.Ordinal) > 0 &&
                    setupUrl7800.IndexOf("&d=4", StringComparison.Ordinal) > 0 &&
                    setupUrl7800.IndexOf("&fmax=0", StringComparison.Ordinal) > 0 &&
                    Encoding.UTF8.GetByteCount(setupUrl7800) <= 130 &&
                    qrSetup8400 != null && qrSetup8400.GetLength(0) >= 21 &&
                    qrSetup9950 != null && qrSetup9950.GetLength(0) >= 21 &&
                    qrSetup7800 != null && qrSetup7800.GetLength(0) >= 21,
                    "v321_anywhere_bios_setup_qr_url_and_matrix");

                // 47. v3.3.0 MoveFileExW(MOVEFILE_WRITE_THROUGH) atomic write, Med-Freq Curve Shaper formatting, & BIOS Watchdog guidance
                string wtPath = Path.Combine(tempRoot, "v330_wt_atomic.json");
                StateService.WriteTextAtomic(wtPath, "{\"step\":1}");
                string wtFirst = StateService.ReadTextShared(wtPath);
                StateService.WriteTextAtomic(wtPath, "{\"step\":2,\"durable\":true}");
                string wtSecond = StateService.ReadTextShared(wtPath);

                string medSpec = "med:0,-6,-6;high:0,-3,-3;max:0,-3,-3";
                string medCompact = StateService.FormatCompactCurveShaperQueryParam(medSpec);
                string medSummary = StateService.FormatCurveShaperDisplaySummary(medSpec);
                Dictionary<string, object> medDict = StateService.BuildCurveShaperStateDict(medSpec);
                string medOnlyCompact = StateService.FormatCompactCurveShaperQueryParam("med:0,-9,-9");

                check(
                    string.Equals(wtFirst, "{\"step\":1}", StringComparison.Ordinal) &&
                    string.Equals(wtSecond, "{\"step\":2,\"durable\":true}", StringComparison.Ordinal) &&
                    string.Equals(medCompact, "Med-6,H-3,M-3", StringComparison.Ordinal) &&
                    string.Equals(medOnlyCompact, "Med-9", StringComparison.Ordinal) &&
                    medSummary.IndexOf("Med Freq -6", StringComparison.Ordinal) >= 0 &&
                    medSummary.IndexOf("High Freq -3", StringComparison.Ordinal) >= 0 &&
                    medSummary.IndexOf("Max Freq -3", StringComparison.Ordinal) >= 0 &&
                    medDict != null &&
                    medDict.ContainsKey("medFreqFinal") &&
                    Convert.ToInt32(medDict["medFreqFinal"], CultureInfo.InvariantCulture) == -6 &&
                    !string.IsNullOrEmpty(repCppcActive.WatchdogBiosPath) &&
                    repCppcActive.WatchdogBiosPath.IndexOf("Core Watchdog Timer", StringComparison.Ordinal) >= 0 &&
                    !string.IsNullOrEmpty(repCppcActive.WatchdogTimerTip) &&
                    rep9950.Unlocks.Count == 5 &&
                    rep9950.OnboardingSteps.Count == 4,
                    "v330_write_through_atomic_med_curve_shaper_and_watchdog_guidance");

                // 34. Undervolty USB auto-detect, dedup, CPU matching, and 1-click banner layout
                string usbTestStateDir = Path.Combine(tempRoot, "usb_detect_state");
                string mockUsbGood = Path.Combine(tempRoot, "mock_usb_good");
                string mockUsbRunning = Path.Combine(tempRoot, "mock_usb_running");
                Directory.CreateDirectory(usbTestStateDir);
                Directory.CreateDirectory(Path.Combine(mockUsbGood, "undervolty", "profiles"));
                Directory.CreateDirectory(Path.Combine(mockUsbRunning, "undervolty", "state"));

                string goodUsbProfJson =
                    "{\"schemaVersion\":1,\"id\":\"usb-standard-9950\",\"name\":\"Undervolty USB: Standard (Avg CO -28.0)\"," +
                    "\"savedUtc\":\"2026-12-26T04:15:00Z\",\"cpuName\":\"AMD Ryzen 9 9950X3D 16-Core Processor\",\"cpuid\":\"0x00B40F40\",\"physicalCores\":2," +
                    "\"tuningProfile\":\"Standard\",\"avgCo\":-28.0," +
                    "\"state\":{\"status\":\"COMPLETED\",\"profileName\":\"Standard\",\"completedUtc\":\"2026-12-26T04:15:00Z\"," +
                    "\"hardware\":{\"cpuName\":\"AMD Ryzen 9 9950X3D 16-Core Processor\",\"cpuid\":\"0x00B40F40\",\"physicalCores\":2,\"ccds\":2,\"isX3d\":true}," +
                    "\"curveShaper\":{\"tuned\":true,\"spec\":\"med:0,-6,-6\"}," +
                    "\"cores\":{\"0\":{\"logicalCore\":0,\"finalRecommendedCo\":-30},\"1\":{\"logicalCore\":1,\"finalRecommendedCo\":-26}}}}";
                File.WriteAllText(Path.Combine(mockUsbGood, "undervolty", "profiles", "usb-standard-9950.uvprofile.json"), goodUsbProfJson, Encoding.UTF8);

                string runningUsbStateJson =
                    "{\"status\":\"RUNNING\",\"profileName\":\"Overnight\"," +
                    "\"hardware\":{\"cpuName\":\"AMD Ryzen 9 9950X3D 16-Core Processor\",\"cpuid\":\"0x00B40F40\",\"physicalCores\":2}," +
                    "\"cores\":{\"0\":{\"logicalCore\":0,\"finalRecommendedCo\":-20}}}";
                File.WriteAllText(Path.Combine(mockUsbRunning, "undervolty", "state", "state.json"), runningUsbStateJson, Encoding.UTF8);

                CpuIdentity cpu9950Match = new CpuIdentity { CpuName = "AMD Ryzen 9 9950X3D 16-Core Processor", Cpuid = "178BFBFF00B40F40", PhysicalCores = 2 };
                CpuIdentity cpu8400Mismatch = new CpuIdentity { CpuName = "AMD Ryzen 5 8400F 6-Core Processor", Cpuid = "178BFBFF00A70F52", PhysicalCores = 6 };
                string[] usbRoots = new string[] { mockUsbGood, mockUsbRunning };

                List<UsbTuneCandidate> detectedMatch = StateService.DetectCompletedUsbTunes(cpu9950Match, usbTestStateDir, null, usbRoots);
                List<UsbTuneCandidate> detectedWrong = StateService.DetectCompletedUsbTunes(cpu8400Mismatch, usbTestStateDir, null, usbRoots);
                bool usbMatchOk = detectedMatch.Count == 1 &&
                    detectedMatch[0].MatchesLiveCpu &&
                    Math.Abs(detectedMatch[0].AvgCo - (-28.0)) < 0.05 &&
                    string.Equals(detectedMatch[0].ShortCpuName, "9950X3D", StringComparison.Ordinal) &&
                    string.Equals(detectedMatch[0].CurveShaperSpec, "med:0,-6,-6", StringComparison.Ordinal);
                bool usbWrongOk = detectedWrong.Count == 1 && !detectedWrong[0].MatchesLiveCpu;

                bool usbBannerOk = false;
                bool usbGapCleanOk = false;
                bool usbCsHeroOk = false;
                if (detectedMatch.Count == 1)
                {
                    uint gdiUsbBefore = NativeMethods.GetGuiResources(procHandle, NativeMethods.GR_GDIOBJECTS);
                    using (MainForm usbForm = new MainForm(tempRoot, usbTestStateDir, true, true))
                    {
                        usbForm.SetExperienceMode(UiPreferences.ExperienceModeExpert);
                        usbForm.SelectTab(0);
                        bool beforeHidden = !usbForm.IsUsbImportBannerVisible && usbForm.ClientSize.Height == 720;

                        usbForm.SetDetectedUsbTuneForTest(detectedMatch[0]);
                        bool shownOk = false;
                        using (Bitmap shotShown = usbForm.RenderFullScreenshotBitmap())
                        {
                            shownOk = usbForm.IsUsbImportBannerVisible &&
                                usbForm.ClientSize.Height == 768 &&
                                shotShown.Width == 1080 &&
                                shotShown.Height == 768 &&
                                usbForm.UsbBannerText.IndexOf("9950X3D", StringComparison.Ordinal) >= 0 &&
                                usbForm.UsbBannerText.IndexOf("-28.0", StringComparison.Ordinal) >= 0;
                        }

                        // Show offscreen at Opacity=0 so Win32 executes real synchronous RedrawWindow(RDW_UPDATENOW)
                        // on _tab0Panel when collapsing the USB banner (170 -> 122), proving WM_PAINT covers the y=84..95 gap!
                        usbForm.StartPosition = FormStartPosition.Manual;
                        usbForm.Location = new Point(-32000, -32000);
                        usbForm.ShowInTaskbar = false;
                        usbForm.Opacity = 0.0;
                        usbForm.Show();
                        Application.DoEvents();
                        usbForm.ResetTab0PaintTrackingForTest();
                        usbForm.SetDetectedUsbTuneForTest(null);
                        bool afterHidden = !usbForm.IsUsbImportBannerVisible && usbForm.ClientSize.Height == 720;
                        int tab0PaintsAfter = usbForm.Tab0PaintCountForTest;
                        Rectangle tab0Clip = usbForm.Tab0PaintedClipUnionForTest;
                        bool win32RepaintOk = (tab0PaintsAfter > 0) &&
                            tab0Clip.Top <= 84 &&
                            tab0Clip.Bottom >= 96;
                        usbForm.Hide();

                        using (Bitmap shotAfter = usbForm.RenderFullScreenshotBitmap())
                        {
                            Color bg = DarkTheme.BgCanvas;
                            Color cardPx = shotAfter.GetPixel(50, 150);
                            bool nonBlank = (shotAfter.Width == 1080 && shotAfter.Height == 720) &&
                                (cardPx.R != 0 || cardPx.G != 0 || cardPx.B != 0);
                            bool gapAllBg = true;
                            for (int gy = 208; gy <= 215 && gapAllBg; gy++)
                            {
                                for (int gx = 40; gx <= 1020; gx += 12)
                                {
                                    Color p = shotAfter.GetPixel(gx, gy);
                                    if (Math.Abs(p.R - bg.R) > 3 || Math.Abs(p.G - bg.G) > 3 || Math.Abs(p.B - bg.B) > 3)
                                    {
                                        gapAllBg = false;
                                        break;
                                    }
                                }
                            }
                            usbGapCleanOk = win32RepaintOk && nonBlank && gapAllBg;
                        }

                        usbBannerOk = beforeHidden && shownOk && afterHidden;
                    }

                    // Verify completed state with Zen 5 Curve Shaper surfaces +CS in Hero Card 1 SubText on any host CPU
                    string csTestDir = Path.Combine(tempRoot, "v340_cs_hero_state");
                    Directory.CreateDirectory(csTestDir);
                    CpuIdentity hostCpuNow = StateService.GetLiveCpuIdentity();
                    int hostCores = Math.Max(1, hostCpuNow.PhysicalCores > 0 ? hostCpuNow.PhysicalCores : 6);
                    StringBuilder csCoresJson = new StringBuilder();
                    for (int ci = 0; ci < hostCores; ci++)
                    {
                        if (ci > 0) csCoresJson.Append(',');
                        csCoresJson.AppendFormat(
                            CultureInfo.InvariantCulture,
                            "\"{0}\":{{\"logicalCore\":{0},\"ccd\":{1},\"discoveredFinalCo\":-30,\"finalRecommendedCo\":-30,\"userAdjustCo\":0}}",
                            ci,
                            ci / 8);
                    }
                    string csHostStateJson = string.Format(
                        CultureInfo.InvariantCulture,
                        "{{\"status\":\"COMPLETED\",\"profileName\":\"Standard\",\"completedUtc\":\"2026-12-28T22:23:15Z\"," +
                        "\"hardware\":{{\"cpuName\":\"{0}\",\"cpuid\":\"{1}\",\"physicalCores\":{2},\"ccds\":{3},\"archGeneration\":\"Zen5\",\"isX3d\":true,\"effectiveMaxTempC\":95.0}}," +
                        "\"curveShaper\":{{\"supported\":true,\"tuned\":true,\"spec\":\"med:0,-3,-3\"}}," +
                        "\"cores\":{{{4}}}}}",
                        (hostCpuNow.CpuName ?? "AMD Ryzen").Replace("\\", "\\\\").Replace("\"", "\\\""),
                        (hostCpuNow.Cpuid ?? string.Empty).Replace("\\", "\\\\").Replace("\"", "\\\""),
                        hostCores,
                        hostCores > 8 ? 2 : 1,
                        csCoresJson.ToString());
                    File.WriteAllText(Path.Combine(csTestDir, "state.json"), csHostStateJson, Encoding.UTF8);
                    using (MainForm csHeroForm = new MainForm(tempRoot, csTestDir, false, true))
                    {
                        csHeroForm.SetExperienceMode(UiPreferences.ExperienceModeExpert);
                        csHeroForm.SelectTab(0);
                        usbCsHeroOk = (csHeroForm.HeroCoAvgSubText ?? string.Empty).IndexOf("+CS", StringComparison.Ordinal) >= 0;
                    }

                    NativeMethods.TrimWorkingSet();
                    uint gdiUsbAfter = NativeMethods.GetGuiResources(procHandle, NativeMethods.GR_GDIOBJECTS);
                    if (((int)gdiUsbAfter - (int)gdiUsbBefore) > 4)
                    {
                        usbGapCleanOk = false;
                    }

                    StateService.MarkUsbTuneHandled(usbTestStateDir, detectedMatch[0].FingerprintKey);
                }
                List<UsbTuneCandidate> detectedAfterDedup = StateService.DetectCompletedUsbTunes(cpu9950Match, usbTestStateDir, null, usbRoots);
                check(usbMatchOk && usbWrongOk && usbBannerOk && usbGapCleanOk && usbCsHeroOk && detectedAfterDedup.Count == 0, "usb_tune_auto_detect_dedup_and_banner");

                // 35. Core-count-aware Windows profile estimates, Deepen skip discount, & elapsed/all-core crash parsing
                double winExp6 = StateService.EstimateWindowsProfileMinutes("Express", 6, false, false);
                double winExp8 = StateService.EstimateWindowsProfileMinutes("Express", 8, true, false);
                double winExp12 = StateService.EstimateWindowsProfileMinutes("Express", 12, true, false);
                double winExp16 = StateService.EstimateWindowsProfileMinutes("Express", 16, true, false);
                double winStd6 = StateService.EstimateWindowsProfileMinutes("Standard", 6, false, false);
                double winStd16Fresh = StateService.EstimateWindowsProfileMinutes("Standard", 16, true, false);
                double winStd16Deepen = StateService.EstimateWindowsProfileMinutes("Standard", 16, true, true);
                string lblExp6Simple = StateService.FormatProfileDurationEstimate("Express", 6, false, false, true);
                string lblExp16Simple = StateService.FormatProfileDurationEstimate("Express", 16, true, false, true);
                string lblStd16Expert = StateService.FormatProfileDurationEstimate("Standard", 16, true, false, false);
                string elapFmt = StateService.FormatElapsedShort(3909.0);

                string allCoreCrashStatePath = Path.Combine(tempRoot, "allcore_crash_state.json");
                File.WriteAllText(
                    allCoreCrashStatePath,
                    "{\"status\":\"COMPLETED\",\"profileName\":\"Express\",\"startedUtc\":\"2026-12-26T04:35:18Z\",\"completedUtc\":\"2026-12-26T05:40:27Z\"," +
                    "\"hardware\":{\"cpuName\":\"AMD Ryzen 9 9950X3D\",\"physicalCores\":2}," +
                    "\"cores\":{\"0\":{\"finalRecommendedCo\":-35,\"hardCrashes\":0},\"1\":{\"finalRecommendedCo\":-35,\"hardCrashes\":0}}," +
                    "\"crashHistory\":[{\"type\":\"HARD_CRASH\",\"phase\":\"Phase5_CombinedValidation\",\"core\":null,\"workload\":\"combined_all_core\"}]}",
                    Encoding.UTF8);
                UndervoltyState parsedAllCore = StateService.LoadStateFile(allCoreCrashStatePath);
                check(
                    winExp6 < winExp8 && winExp8 < winExp12 && winExp12 < winExp16 &&
                    winStd16Fresh > winStd6 * 1.8 &&
                    winStd16Deepen < winStd16Fresh * 0.7 &&
                    lblExp6Simple.IndexOf("min", StringComparison.OrdinalIgnoreCase) >= 0 &&
                    lblExp16Simple.IndexOf("hour", StringComparison.OrdinalIgnoreCase) >= 0 &&
                    lblStd16Expert.IndexOf("hrs", StringComparison.OrdinalIgnoreCase) >= 0 &&
                    string.Equals(elapFmt, "1h 05m", StringComparison.Ordinal) &&
                    parsedAllCore.ElapsedSeconds >= 3900.0 &&
                    parsedAllCore.TotalHardCrashes == 1 &&
                    parsedAllCore.AllCoreHardCrashes == 1,
                    "core_aware_profile_estimates_deepen_discount_and_allcore_crash_parse");

                // 36. v3.4.0 Silent --logon-check decision matrix (0 ms GUI-subsystem logon notifier parity with Open-DashboardOnLogon.ps1)
                string logonCheckRoot = Path.Combine(tempRoot, "v340_logon_check");
                string logonCheckStateDir = Path.Combine(logonCheckRoot, "state");
                string logonCheckStateFile = Path.Combine(logonCheckStateDir, "state.json");
                string logonShownFile = Path.Combine(logonCheckStateDir, "last_logon_shown.txt");
                string logonOpenedFile = Path.Combine(logonCheckStateDir, "last_completion_opened.txt");
                Directory.CreateDirectory(logonCheckStateDir);

                string decNoState = StateService.EvaluateLogonNotifierDecision(logonCheckRoot, false);

                StateService.WriteTextAtomic(logonCheckStateFile, "{invalid json");
                string decInvalidState = StateService.EvaluateLogonNotifierDecision(logonCheckRoot, false);

                string freshUtcIso = DateTime.UtcNow.AddMinutes(-5).ToString("O", CultureInfo.InvariantCulture);
                string staleUtcIso = DateTime.UtcNow.AddHours(-30).ToString("O", CultureInfo.InvariantCulture);

                StateService.WriteTextAtomic(
                    logonCheckStateFile,
                    "{\"status\":\"RUNNING\",\"updatedUtc\":\"" + freshUtcIso + "\"}");
                string decRunning = StateService.EvaluateLogonNotifierDecision(logonCheckRoot, true);

                StateService.WriteTextAtomic(
                    logonCheckStateFile,
                    "{\"status\":\"PAUSED\",\"pauseReason\":\"USER_LOGGED_IN\",\"updatedUtc\":\"" + freshUtcIso + "\"}");
                string decPausedOnLogon = StateService.EvaluateLogonNotifierDecision(logonCheckRoot, true);

                StateService.WriteTextAtomic(
                    logonCheckStateFile,
                    "{\"status\":\"COMPLETED\",\"updatedUtc\":\"" + freshUtcIso + "\",\"completedUtc\":\"" + freshUtcIso + "\"}");
                string decCompletedTray = StateService.EvaluateLogonNotifierDecision(logonCheckRoot, true);
                string decCompletedNoTray = StateService.EvaluateLogonNotifierDecision(logonCheckRoot, false);

                StateService.WriteTextAtomic(logonShownFile, freshUtcIso);
                string decAlreadyShown = StateService.EvaluateLogonNotifierDecision(logonCheckRoot, false);

                File.Delete(logonShownFile);
                StateService.WriteTextAtomic(logonOpenedFile, freshUtcIso);
                string decAlreadyOpened = StateService.EvaluateLogonNotifierDecision(logonCheckRoot, false);

                File.Delete(logonOpenedFile);
                StateService.WriteTextAtomic(
                    logonCheckStateFile,
                    "{\"status\":\"COMPLETED\",\"updatedUtc\":\"" + staleUtcIso + "\",\"completedUtc\":\"" + staleUtcIso + "\"}");
                string decStaleIdle = StateService.EvaluateLogonNotifierDecision(logonCheckRoot, false);

                StateService.WriteTextAtomic(
                    logonCheckStateFile,
                    "{\"status\":\"ABORTED_THERMAL\",\"updatedUtc\":\"" + freshUtcIso + "\"}");
                string decAbortedTray = StateService.EvaluateLogonNotifierDecision(logonCheckRoot, true);
                string decAbortedNoTray = StateService.EvaluateLogonNotifierDecision(logonCheckRoot, false);

                check(
                    string.Equals(decNoState, "SKIP_NO_STATE", StringComparison.Ordinal) &&
                    string.Equals(decInvalidState, "SKIP_INVALID_STATE", StringComparison.Ordinal) &&
                    string.Equals(decRunning, "OPEN_RUNNING", StringComparison.Ordinal) &&
                    string.Equals(decPausedOnLogon, "OPEN_PAUSED_ON_LOGON", StringComparison.Ordinal) &&
                    string.Equals(decCompletedTray, "SKIP_TRAY_APP_HANDLES_UI", StringComparison.Ordinal) &&
                    string.Equals(decCompletedNoTray, "OPEN_FINISHED_ONCE", StringComparison.Ordinal) &&
                    string.Equals(decAlreadyShown, "SKIP_IDLE", StringComparison.Ordinal) &&
                    string.Equals(decAlreadyOpened, "SKIP_IDLE", StringComparison.Ordinal) &&
                    string.Equals(decStaleIdle, "SKIP_IDLE", StringComparison.Ordinal) &&
                    string.Equals(decAbortedTray, "SKIP_TRAY_APP_HANDLES_UI", StringComparison.Ordinal) &&
                    string.Equals(decAbortedNoTray, "OPEN_FINISHED_ONCE", StringComparison.Ordinal),
                    "v340_silent_logon_check_decision");

                // 37. v3.4.0 Native C# SubmitSiliconLotteryTelemetry: chipHash determinism, PII guard, Komari workload map, & live loopback D1 sync
                string testGuid = "11111111-2222-3333-4444-555555555555";
                string testCpuid = "0x00B40F40";
                string testCpuName = "AMD Ryzen 9 9950X3D 16-Core Processor";
                string chipHashA = StateService.ComputeAnonymousChipHash(testGuid, testCpuid, testCpuName, false);
                string chipHashB = StateService.ComputeAnonymousChipHash(testGuid, testCpuid, testCpuName, false);
                string expectedHashMaterial = "Undervolty-SiliconLottery-v1|" + testGuid + "|" + testCpuid + "|" + testCpuName;
                string expectedChipHash;
                using (SHA256 shaTest = SHA256.Create())
                {
                    byte[] dig = shaTest.ComputeHash(Encoding.UTF8.GetBytes(expectedHashMaterial));
                    StringBuilder hsb = new StringBuilder(64);
                    for (int hi = 0; hi < dig.Length; hi++) hsb.Append(dig[hi].ToString("x2", CultureInfo.InvariantCulture));
                    expectedChipHash = hsb.ToString().Substring(0, 32);
                }

                bool komariMapOk = string.Equals(
                    StateService.ResolveWorkloadCategory("24-ZN5 ~ Komari failed VT3 on core 4", "Phase4_DeepIsolated"),
                    "yCruncher_Kizuna",
                    StringComparison.Ordinal);

                string syncTestRoot = Path.Combine(tempRoot, "v340_telemetry_sync");
                string syncStateDir = Path.Combine(syncTestRoot, "state");
                string syncProfilesDir = Path.Combine(syncTestRoot, "profiles");
                Directory.CreateDirectory(syncStateDir);
                Directory.CreateDirectory(syncProfilesDir);

                string origUpdatedUtc = "2026-12-29T10:00:00.0000000Z";
                string offlineStateJson =
                    "{\"status\":\"COMPLETED\",\"profileName\":\"Overnight\",\"upgradedFromProfile\":\"Standard\"," +
                    "\"startedUtc\":\"2026-12-29T02:00:00Z\",\"completedUtc\":\"2026-12-29T09:55:00Z\",\"updatedUtc\":\"" + origUpdatedUtc + "\"," +
                    "\"safetyBufferCo\":2,\"simulated\":false," +
                    "\"hardware\":{\"cpuName\":\"AMD Ryzen 9 9950X3D 16-Core Processor\",\"cpuid\":\"0x00B40F40\",\"archGeneration\":\"Zen5\",\"isX3d\":true,\"physicalCores\":2,\"logicalThreads\":4,\"ccds\":2,\"bclkMhz\":100.0,\"initialFmaxMhz\":5750,\"mbVendor\":\"ASUS\",\"mbName\":\"ROG CROSSHAIR X870E HERO C:\\\\Users\\\\Secret\\\\path\"}," +
                    "\"pboEnvelope\":{\"selectedName\":\"Motherboard\",\"ppt\":200,\"tdc\":160,\"edc\":225,\"fmaxMhz\":5750}," +
                    "\"soak\":{\"cleanSecondsElapsed\":21600}," +
                    "\"siliconLottery\":{\"tier\":\"Gold Silicon\",\"percentile\":82,\"topPercent\":18,\"source\":\"offline-am5-prior\"}," +
                    "\"crashHistory\":[{\"phase\":\"Phase4_DeepIsolated\",\"type\":\"CALC_ERROR\",\"reason\":\"24-ZN5 ~ Komari VT3 error\"}]," +
                    "\"cores\":{\"0\":{\"logicalCore\":0,\"ccd\":0,\"cppcPerfRank\":220,\"roughLimit\":-34,\"perfKnee\":-32,\"deepIsolatedLimit\":-30,\"combinedLimit\":-30,\"finalRecommendedCo\":-28,\"hardCrashes\":0,\"softErrors\":1}," +
                    "\"1\":{\"logicalCore\":1,\"ccd\":1,\"cppcPerfRank\":190,\"roughLimit\":-30,\"perfKnee\":-30,\"deepIsolatedLimit\":-28,\"combinedLimit\":-28,\"finalRecommendedCo\":-26,\"hardCrashes\":0,\"softErrors\":0}}}";
                string syncStatePath = Path.Combine(syncStateDir, "state.json");
                File.WriteAllText(syncStatePath, offlineStateJson, Encoding.UTF8);

                IDictionary<string, object> syncRawState = StateService.ParseJsonObject(offlineStateJson);
                Dictionary<string, object> syncPayload = StateService.BuildAnonymousTelemetryPayload(syncRawState, 100.0, testGuid);
                string syncPayloadJson = StateService.CreateSerializer().Serialize(syncPayload);

                bool payloadStructOk =
                    string.Equals(StateService.GetString(syncPayload, "chipHash", string.Empty), expectedChipHash, StringComparison.Ordinal) &&
                    string.Equals(StateService.GetString(syncPayload, "appVersion", string.Empty), "3.4.0", StringComparison.Ordinal) &&
                    StateService.GetString(syncPayload, "mbName", string.Empty).IndexOf("C:\\Users", StringComparison.OrdinalIgnoreCase) < 0 &&
                    syncPayloadJson.IndexOf(testGuid, StringComparison.OrdinalIgnoreCase) < 0 &&
                    syncPayloadJson.IndexOf("yCruncher_Kizuna", StringComparison.Ordinal) >= 0;

                bool piiBlocksGuid = false;
                bool piiBlocksPath = false;
                try { StateService.AssertTelemetryPayloadHasNoPii("{\"x\":\"" + testGuid + "\"}", testGuid); } catch (InvalidOperationException) { piiBlocksGuid = true; }
                try { StateService.AssertTelemetryPayloadHasNoPii("{\"x\":\"C:\\\\Users\\\\Alice\\\\secret.txt\"}", testGuid); } catch (InvalidOperationException) { piiBlocksPath = true; }

                // Opted-out guard must not transmit
                SiliconLotterySyncResult optedOutRes = StateService.SubmitSiliconLotteryTelemetry(syncRawState, 100.0, syncStateDir, null, "http://127.0.0.1:1/api/v1/telemetry");
                bool optOutGuardOk = !optedOutRes.Ok && !optedOutRes.Sent && string.Equals(optedOutRes.Reason, "OptedOut", StringComparison.Ordinal);

                // Enable opt-in consent and test simulated & non-completed guards + live loopback D1 sync
                StateService.SaveTelemetryConsent(syncStateDir, true, "SelfTest");
                Dictionary<string, object> simState = new Dictionary<string, object>(syncRawState);
                simState["simulated"] = true;
                SiliconLotterySyncResult simRes = StateService.SubmitSiliconLotteryTelemetry(simState, 100.0, syncStateDir, null, "http://127.0.0.1:1/api/v1/telemetry");
                Dictionary<string, object> runState = new Dictionary<string, object>(syncRawState);
                runState["status"] = "RUNNING";
                SiliconLotterySyncResult runRes = StateService.SubmitSiliconLotteryTelemetry(runState, 100.0, syncStateDir, null, "http://127.0.0.1:1/api/v1/telemetry");
                bool stateGuardsOk =
                    !simRes.Sent && string.Equals(simRes.Reason, "SimulatedRun", StringComparison.Ordinal) &&
                    !runRes.Sent && string.Equals(runRes.Reason, "NotCompleted", StringComparison.Ordinal);

                // Save a matching .uvprofile.json so SubmitSiliconLotteryTelemetry updates BOTH state.json and profile file
                string saveProfErr;
                SavedProfileEntry syncProf = StateService.SaveCurrentAsNamedProfile(syncStateDir, syncProfilesDir, "9950X3D Overnight", "Sync test", 100.0, "sync-test-9950", out saveProfErr);
                bool beforeNeedsSync = StateService.NeedsLiveSiliconLotterySync(StateService.LoadStateFile(syncStatePath));

                bool liveSyncRoundtripOk = false;
                string receivedRequestBody = string.Empty;
                TcpListener mockD1Listener = new TcpListener(IPAddress.Loopback, 0);
                mockD1Listener.Start();
                int mockPort = ((IPEndPoint)mockD1Listener.LocalEndpoint).Port;
                ManualResetEvent serverDone = new ManualResetEvent(false);
                ThreadPool.QueueUserWorkItem(delegate
                {
                    try
                    {
                        using (TcpClient client = mockD1Listener.AcceptTcpClient())
                        using (NetworkStream ns = client.GetStream())
                        {
                            client.ReceiveTimeout = 4000;
                            byte[] buf = new byte[16384];
                            int total = 0;
                            int headerEnd = -1;
                            int contentLen = 0;
                            while (total < buf.Length)
                            {
                                int n = ns.Read(buf, total, buf.Length - total);
                                if (n <= 0) break;
                                total += n;
                                string soFar = Encoding.UTF8.GetString(buf, 0, total);
                                if (headerEnd < 0)
                                {
                                    int idx = soFar.IndexOf("\r\n\r\n", StringComparison.Ordinal);
                                    if (idx >= 0)
                                    {
                                        headerEnd = idx + 4;
                                        string hdrs = soFar.Substring(0, idx);
                                        string[] lines = hdrs.Split(new string[] { "\r\n" }, StringSplitOptions.RemoveEmptyEntries);
                                        for (int li = 0; li < lines.Length; li++)
                                        {
                                            if (lines[li].StartsWith("Content-Length:", StringComparison.OrdinalIgnoreCase))
                                            {
                                                int.TryParse(lines[li].Substring("Content-Length:".Length).Trim(), NumberStyles.Integer, CultureInfo.InvariantCulture, out contentLen);
                                            }
                                        }
                                    }
                                }
                                if (headerEnd >= 0 && total >= headerEnd + contentLen)
                                {
                                    receivedRequestBody = Encoding.UTF8.GetString(buf, headerEnd, Math.Max(0, total - headerEnd));
                                    break;
                                }
                            }
                            string respJson =
                                "{\"ok\":true,\"siliconLottery\":{\"percentile\":94,\"topPercent\":6,\"tier\":\"Diamond Silicon\"," +
                                "\"cohortLabel\":\"AMD Ryzen 9 9950X3D 16-Core Processor\",\"cohortType\":\"exact_cpu\",\"liveSampleCount\":42," +
                                "\"summary\":\"Top 6% among 42 verified chips.\"}}";
                            byte[] respBodyBytes = Encoding.UTF8.GetBytes(respJson);
                            string httpResp = "HTTP/1.1 200 OK\r\nContent-Type: application/json; charset=utf-8\r\nContent-Length: " +
                                respBodyBytes.Length.ToString(CultureInfo.InvariantCulture) + "\r\nConnection: close\r\n\r\n";
                            byte[] hdrBytes = Encoding.ASCII.GetBytes(httpResp);
                            ns.Write(hdrBytes, 0, hdrBytes.Length);
                            ns.Write(respBodyBytes, 0, respBodyBytes.Length);
                            ns.Flush();
                        }
                    }
                    catch
                    {
                    }
                    finally
                    {
                        try { mockD1Listener.Stop(); } catch { }
                        serverDone.Set();
                    }
                });

                string mockUrl = string.Format(CultureInfo.InvariantCulture, "http://127.0.0.1:{0}/api/v1/telemetry", mockPort);
                SiliconLotterySyncResult liveRes = StateService.SubmitSiliconLotteryTelemetry(
                    syncRawState,
                    100.0,
                    syncStateDir,
                    syncProf != null ? syncProf.FilePath : null,
                    mockUrl);
                serverDone.WaitOne(3000);
                serverDone.Dispose();

                UndervoltyState reloadedSyncState = StateService.LoadStateFile(syncStatePath);
                string lastPayloadFile = Path.Combine(syncStateDir, "telemetry_last_payload.json");
                IDictionary<string, object> reloadedProfDoc = (syncProf != null && File.Exists(syncProf.FilePath))
                    ? StateService.ParseJsonObject(StateService.ReadTextShared(syncProf.FilePath))
                    : null;
                IDictionary<string, object> reloadedProfState = reloadedProfDoc != null ? StateService.GetDict(reloadedProfDoc, "state") : null;
                IDictionary<string, object> reloadedProfSl = reloadedProfState != null ? StateService.GetDict(reloadedProfState, "siliconLottery") : null;

                // Verify Hero Card 4 displays Live Global Cohort vs Offline AM5 Prior cleanly
                bool heroLiveCohortOk = false;
                bool heroOfflinePriorOk = false;
                CpuIdentity liveHostForHero = StateService.GetLiveCpuIdentity();
                int hcHero = Math.Max(2, liveHostForHero.PhysicalCores > 0 ? liveHostForHero.PhysicalCores : 6);
                StringBuilder heroCoresSb = new StringBuilder();
                for (int ci = 0; ci < hcHero; ci++)
                {
                    if (ci > 0) heroCoresSb.Append(',');
                    heroCoresSb.AppendFormat(CultureInfo.InvariantCulture, "\"{0}\":{{\"logicalCore\":{0},\"ccd\":0,\"finalRecommendedCo\":-28}}", ci);
                }
                string heroLiveDir = Path.Combine(tempRoot, "v340_hero_live_cohort");
                string heroOffDir = Path.Combine(tempRoot, "v340_hero_offline_prior");
                Directory.CreateDirectory(heroLiveDir);
                Directory.CreateDirectory(heroOffDir);
                string heroCpuEsc = (liveHostForHero.CpuName ?? "AMD Ryzen AM5").Replace("\\", "\\\\").Replace("\"", "\\\"");
                string heroCpuidEsc = (liveHostForHero.Cpuid ?? string.Empty).Replace("\\", "\\\\").Replace("\"", "\\\"");
                File.WriteAllText(
                    Path.Combine(heroLiveDir, "state.json"),
                    "{\"status\":\"COMPLETED\",\"profileName\":\"Standard\",\"hardware\":{\"cpuName\":\"" + heroCpuEsc + "\",\"cpuid\":\"" + heroCpuidEsc + "\",\"physicalCores\":" + hcHero + ",\"bclkMhz\":100.0}," +
                    "\"siliconLottery\":{\"tier\":\"Diamond Silicon\",\"percentile\":94,\"topPercent\":6,\"sampleSize\":42,\"source\":\"live-d1-cohort\",\"telemetrySyncedUtc\":\"2026-12-29T10:05:00Z\"}," +
                    "\"cores\":{" + heroCoresSb.ToString() + "}}",
                    Encoding.UTF8);
                File.WriteAllText(
                    Path.Combine(heroOffDir, "state.json"),
                    "{\"status\":\"COMPLETED\",\"profileName\":\"Standard\",\"hardware\":{\"cpuName\":\"" + heroCpuEsc + "\",\"cpuid\":\"" + heroCpuidEsc + "\",\"physicalCores\":" + hcHero + ",\"bclkMhz\":100.0}," +
                    "\"siliconLottery\":{\"tier\":\"Gold Silicon\",\"percentile\":82,\"topPercent\":18,\"source\":\"offline-am5-prior\"}," +
                    "\"cores\":{" + heroCoresSb.ToString() + "}}",
                    Encoding.UTF8);
                using (MainForm fLive = new MainForm(tempRoot, heroLiveDir, false, true))
                {
                    heroLiveCohortOk = (fLive.HeroProfileSubText ?? string.Empty).IndexOf("Live Global Cohort", StringComparison.Ordinal) >= 0;
                }
                using (MainForm fOff = new MainForm(tempRoot, heroOffDir, false, true))
                {
                    heroOfflinePriorOk = (fOff.HeroProfileSubText ?? string.Empty).IndexOf("Offline AM5 Prior", StringComparison.Ordinal) >= 0;
                }

                liveSyncRoundtripOk =
                    liveRes.Ok &&
                    liveRes.Sent &&
                    liveRes.StateUpdated &&
                    liveRes.ProfileUpdated &&
                    File.Exists(lastPayloadFile) &&
                    !string.IsNullOrEmpty(receivedRequestBody) &&
                    receivedRequestBody.IndexOf("\"appVersion\":\"3.4.0\"", StringComparison.Ordinal) >= 0 &&
                    beforeNeedsSync &&
                    !StateService.NeedsLiveSiliconLotterySync(reloadedSyncState) &&
                    string.Equals(reloadedSyncState.UpdatedUtc, origUpdatedUtc, StringComparison.Ordinal) &&
                    string.Equals(reloadedSyncState.SiliconLottery.Source, "live-d1-cohort", StringComparison.Ordinal) &&
                    reloadedSyncState.SiliconLottery.SampleSize.HasValue && reloadedSyncState.SiliconLottery.SampleSize.Value == 42 &&
                    reloadedSyncState.SiliconLottery.Percentile.HasValue && Math.Abs(reloadedSyncState.SiliconLottery.Percentile.Value - 94.0) < 0.01 &&
                    reloadedSyncState.SiliconLottery.TopPercent.HasValue && Math.Abs(reloadedSyncState.SiliconLottery.TopPercent.Value - 6.0) < 0.01 &&
                    string.Equals(reloadedSyncState.SiliconLottery.Tier, "Diamond Silicon", StringComparison.Ordinal) &&
                    !string.IsNullOrEmpty(reloadedSyncState.SiliconLottery.TelemetrySyncedUtc) &&
                    reloadedProfDoc != null &&
                    string.Equals(StateService.GetString(reloadedProfDoc, "lotteryTier", string.Empty), "Diamond Silicon", StringComparison.Ordinal) &&
                    StateService.GetInt(reloadedProfDoc, "lotteryPercentile", 0) == 94 &&
                    reloadedProfSl != null &&
                    string.Equals(StateService.GetString(reloadedProfSl, "source", string.Empty), "live-d1-cohort", StringComparison.Ordinal);

                check(
                    string.Equals(chipHashA, chipHashB, StringComparison.Ordinal) &&
                    string.Equals(chipHashA, expectedChipHash, StringComparison.Ordinal) &&
                    komariMapOk &&
                    payloadStructOk &&
                    piiBlocksGuid &&
                    piiBlocksPath &&
                    optOutGuardOk &&
                    stateGuardsOk &&
                    liveSyncRoundtripOk &&
                    heroLiveCohortOk &&
                    heroOfflinePriorOk,
                    "v340_native_silicon_lottery_telemetry_sync_pii_and_cohort_ui");

                // 38. v3.4.0 UEFI Core Watchdog Timer (~2.68s) Callout on WizardBiosGuideControl (0/2/4 items) & Tab 3 Am5UnlocksControl
                bool watchdogInvariantCountsOk =
                    rep9950.Unlocks.Count == 5 &&
                    rep9950.OnboardingSteps.Count == 4 &&
                    rep9950.WatchdogBiosPath.IndexOf("Core Watchdog Timer", StringComparison.Ordinal) >= 0 &&
                    rep9950.WatchdogBiosPath.IndexOf("2.68s", StringComparison.Ordinal) >= 0;

                // Warm up WizardBiosGuideControl & Am5UnlocksControl before GDI delta check
                using (WizardBiosGuideControl warmWz = new WizardBiosGuideControl())
                using (Bitmap wbWz = new Bitmap(496, 434))
                {
                    warmWz.Size = new Size(496, 434);
                    warmWz.SetReport(rep9950);
                    warmWz.DrawToBitmap(wbWz, new Rectangle(0, 0, 496, 434));
                }
                using (Am5UnlocksControl warmUnl = new Am5UnlocksControl())
                using (Bitmap wbUnl = new Bitmap(648, 534))
                {
                    warmUnl.Size = new Size(648, 534);
                    warmUnl.SetReport(rep9950);
                    warmUnl.DrawToBitmap(wbUnl, new Rectangle(0, 0, 648, 534));
                }

                uint gdiWdBefore = NativeMethods.GetGuiResources(procHandle, NativeMethods.GR_GDIOBJECTS);
                bool wizardWdRenderOk = true;
                int[] wdNeedCounts = new int[] { 0, 2, 4 };
                for (int wi = 0; wi < wdNeedCounts.Length; wi++)
                {
                    HardwareAdvisorReport repCase = new HardwareAdvisorReport();
                    repCase.MbVendor = "ASUS";
                    repCase.BiosEntryKey = "Del or F2";
                    repCase.BiosAdvancedHint = "Press F7 for Advanced Mode";
                    repCase.BiosSaveKey = "F10";
                    repCase.WatchdogBiosPath = rep9950.WatchdogBiosPath;
                    repCase.WatchdogTimerTip = rep9950.WatchdogTimerTip;
                    for (int si = 0; si < rep9950.OnboardingSteps.Count; si++)
                    {
                        OnboardingChecklistStep srcStep = rep9950.OnboardingSteps[si];
                        OnboardingChecklistStep cloneStep = new OnboardingChecklistStep();
                        cloneStep.StepNumber = srcStep.StepNumber;
                        cloneStep.Id = srcStep.Id;
                        cloneStep.Title = srcStep.Title;
                        cloneStep.PlainTitle = srcStep.PlainTitle;
                        cloneStep.NeedsBiosChange = (si < wdNeedCounts[wi]);
                        cloneStep.BreadcrumbPills = srcStep.BreadcrumbPills;
                        cloneStep.TargetValuePill = srcStep.TargetValuePill;
                        repCase.OnboardingSteps.Add(cloneStep);
                    }

                    using (WizardBiosGuideControl wzCtrl = new WizardBiosGuideControl())
                    using (Bitmap wzBmp = new Bitmap(496, 434))
                    {
                        wzCtrl.Size = new Size(496, 434);
                        wzCtrl.SetReport(repCase);
                        wzCtrl.DrawToBitmap(wzBmp, new Rectangle(0, 0, 496, 434));
                        Rectangle wdBounds = wzCtrl.WatchdogCalloutBoundsForTest;
                        string wdText = wzCtrl.WatchdogCalloutTextForTest;
                        bool inBounds = !wdBounds.IsEmpty && wdBounds.Left >= 10 && wdBounds.Right <= 486 && wdBounds.Top >= 312 && wdBounds.Bottom <= 378;
                        bool textOk = wdText.IndexOf("Core Watchdog Timer (~2.68s)", StringComparison.Ordinal) >= 0 &&
                            wdText.IndexOf(rep9950.WatchdogBiosPath, StringComparison.Ordinal) >= 0 &&
                            wdText.IndexOf("automatic clean reboots", StringComparison.OrdinalIgnoreCase) >= 0;
                        bool hasPixels = HasDialogRenderedContent(wzBmp, 496, 434);
                        if (!inBounds || !textOk || !hasPixels) wizardWdRenderOk = false;
                    }
                }

                bool tab3WdRenderOk = false;
                using (Am5UnlocksControl unlCtrl = new Am5UnlocksControl())
                using (Bitmap unlBmp = new Bitmap(648, 534))
                {
                    unlCtrl.Size = new Size(648, 534);
                    unlCtrl.SetReport(rep9950);
                    unlCtrl.DrawToBitmap(unlBmp, new Rectangle(0, 0, 648, 534));
                    Rectangle uBounds = unlCtrl.WatchdogCalloutBoundsForTest;
                    string uText = unlCtrl.WatchdogCalloutTextForTest;
                    tab3WdRenderOk =
                        !uBounds.IsEmpty &&
                        uBounds.Left >= 10 && uBounds.Right <= 638 &&
                        uBounds.Top >= 450 && uBounds.Bottom <= 530 &&
                        uText.IndexOf("Core Watchdog Timer (~2.68s)", StringComparison.Ordinal) >= 0 &&
                        uText.IndexOf(rep9950.WatchdogBiosPath, StringComparison.Ordinal) >= 0 &&
                        HasDialogRenderedContent(unlBmp, 648, 534);
                }
                uint gdiWdAfter = NativeMethods.GetGuiResources(procHandle, NativeMethods.GR_GDIOBJECTS);
                int gdiWdDelta = (int)gdiWdAfter - (int)gdiWdBefore;

                check(
                    watchdogInvariantCountsOk &&
                    wizardWdRenderOk &&
                    tab3WdRenderOk &&
                    gdiWdDelta <= 2,
                    "v340_watchdog_callout_wizard_and_tab3_preserving_5_unlocks_4_checklist");

                // 39. v3.4.0 Cross-Ecosystem .uvgpu.json USB-to-Windows Import Roundtrip (ImportUsbGpuProfiles & ImportUsbDriveProfiles)
                string mockGpuUsbRoot = Path.Combine(tempRoot, "v340_mock_usb_gpu");
                string mockGpuUsbProfDir = Path.Combine(mockGpuUsbRoot, "undervolty", "profiles");
                string winGpuImportProfilesDir = Path.Combine(tempRoot, "v340_win_profiles");
                Directory.CreateDirectory(mockGpuUsbProfDir);
                Directory.CreateDirectory(winGpuImportProfilesDir);

                string gpuUsbJson =
                    "{\"schemaVersion\":1,\"id\":\"rtx5080-blackwell-quiet\",\"name\":\"RTX 5080 Quiet UV\"," +
                    "\"savedUtc\":\"2026-12-29T12:00:00Z\",\"sourcePlatform\":\"UndervoltyUSB-Linux\"," +
                    "\"gpuVendor\":\"NVIDIA\",\"gpuName\":\"NVIDIA GeForce RTX 5080\",\"pciDeviceId\":\"0x2C0210DE\"," +
                    "\"driverVersion\":\"616.56\",\"method\":\"nvml_clock_offset_v1_locked_cap\"," +
                    "\"coreClockOffsetMhz\":250,\"maxLockedClockMhz\":2800,\"targetVoltageMv\":925," +
                    "\"memClockOffsetMhz\":500,\"powerLimitWatts\":320,\"powerLimitPct\":88.9," +
                    "\"capabilities\":{\"nvmlClockOffsetV1Supported\":true,\"vfUndervoltSupported\":true}," +
                    "\"baseline\":{\"coreClockMhz\":2700,\"powerDrawWatts\":360},\"tuned\":{\"coreClockMhz\":2800,\"powerDrawWatts\":295}," +
                    "\"notes\":\"Crafted on USB from C:\\\\Users\\\\Leak\\\\secret.txt\"}";
                File.WriteAllText(Path.Combine(mockGpuUsbProfDir, "rtx5080-blackwell-quiet.uvgpu.json"), gpuUsbJson, Encoding.UTF8);
                File.WriteAllText(Path.Combine(mockGpuUsbProfDir, "bad-schema.uvgpu.json"), "{\"schemaVersion\":99,\"id\":\"bad\"}", Encoding.UTF8);
                File.WriteAllText(Path.Combine(mockGpuUsbProfDir, "usb-standard-9950.uvprofile.json"), goodUsbProfJson, Encoding.UTF8);

                int importedGpuCount;
                string usbDriveErr;
                SavedProfileEntry usbCpuImp = StateService.ImportUsbDriveProfiles(mockGpuUsbRoot, winGpuImportProfilesDir, out importedGpuCount, out usbDriveErr);
                string expectedGpuDest = Path.Combine(winGpuImportProfilesDir, "gpu", "rtx5080-blackwell-quiet.uvgpu.json");
                IDictionary<string, object> impGpuDoc = File.Exists(expectedGpuDest)
                    ? StateService.ParseJsonObject(StateService.ReadTextShared(expectedGpuDest))
                    : null;

                check(
                    usbCpuImp != null &&
                    importedGpuCount == 1 &&
                    impGpuDoc != null &&
                    StateService.GetInt(impGpuDoc, "schemaVersion", 0) == 1 &&
                    string.Equals(StateService.GetString(impGpuDoc, "gpuName", string.Empty), "NVIDIA GeForce RTX 5080", StringComparison.Ordinal) &&
                    string.Equals(StateService.GetString(impGpuDoc, "pciDeviceId", string.Empty), "0x2C0210DE", StringComparison.Ordinal) &&
                    string.Equals(StateService.GetString(impGpuDoc, "method", string.Empty), "nvml_clock_offset_v1_locked_cap", StringComparison.Ordinal) &&
                    StateService.GetInt(impGpuDoc, "coreClockOffsetMhz", 0) == 250 &&
                    StateService.GetInt(impGpuDoc, "maxLockedClockMhz", 0) == 2800 &&
                    StateService.GetInt(impGpuDoc, "memClockOffsetMhz", 0) == 500 &&
                    Math.Abs(StateService.GetDouble(impGpuDoc, "powerLimitWatts", 0.0) - 320.0) < 0.05 &&
                    StateService.GetString(impGpuDoc, "notes", string.Empty).IndexOf("C:\\Users", StringComparison.OrdinalIgnoreCase) < 0 &&
                    !File.Exists(Path.Combine(winGpuImportProfilesDir, "gpu", "bad-schema.uvgpu.json")),
                    "v340_usb_uvgpu_json_import_roundtrip");

                // 39. Automated Windows GPU Undervolt Finder — ABI, 5-Phase Engine, Goal Presets, TDR/Knee/Guard, & Tab 4 UI
                string gpuRepoRoot = StateService.ResolveRepoRoot();
                bool gpuAbiOk =
                    NvmlNvapiNative.ClockOffsetV1StructSize == 24 &&
                    NvmlNvapiNative.ClockOffsetV1Version == 0x01000018u &&
                    NvmlNvapiNative.NvapiVoltageStructSize == 76 &&
                    NvmlNvapiNative.NvapiVoltageV1Version == 0x0001004Cu &&
                    NvmlNvapiNative.NvapiVoltageUvOffset == 40 &&
                    NvmlNvapiNative.NvapiGetCoreVoltageId == 0x465F9BCFu;
                check(gpuAbiOk, "gpu_abi_nvml_v1_and_nvapi_voltage_constants");

                // 39a. Full 5-Phase Sweet-Spot Undervolt simulation (Phase 0 Stock -> Phase 1 +45/+30/+15 TDR recovery -> Phase 2 transient backoff -> Phase 3 GDDR7 knee -> Phase 4 -15/-250 margin + A/B + .uvgpu.json)
                string gpuSimRoot = Path.Combine(tempRoot, "gpu_sim_sweetspot");
                string gpuSimStateDir = Path.Combine(gpuSimRoot, "state");
                string gpuSimProfilesDir = Path.Combine(gpuSimRoot, "profiles");
                string gpuSimLogsDir = Path.Combine(gpuSimRoot, "logs");
                SimulatedGpuBackend simSweetHw = new SimulatedGpuBackend();
                simSweetHw.CoreSteadyFailOffsetMhz = 315;
                simSweetHw.CoreTransientFailOffsetMhz = 285;
                simSweetHw.MemBandwidthKneePeakMhz = 1750;
                GpuDiscoveryConfig sweetCfg = new GpuDiscoveryConfig();
                sweetCfg.StateDir = gpuSimStateDir;
                sweetCfg.ProfilesDir = gpuSimProfilesDir;
                sweetCfg.LogsDir = gpuSimLogsDir;
                sweetCfg.GoalPreset = GpuGoalPreset.SweetSpot;
                sweetCfg.TuneProfile = GpuTuneProfile.Standard;
                GpuDiscoveryState sweetSt;
                using (SimulatedGpuStressBackend simSweetStress = new SimulatedGpuStressBackend(simSweetHw))
                {
                    GpuDiscoveryEngine eng = new GpuDiscoveryEngine(simSweetHw, simSweetStress, sweetCfg);
                    sweetSt = eng.Run();
                }
                bool hasKneeStep = false;
                bool hasTdrStep = false;
                for (int si = 0; si < sweetSt.Steps.Count; si++)
                {
                    if (string.Equals(sweetSt.Steps[si].Outcome, "KNEE_DETECTED", StringComparison.Ordinal)) hasKneeStep = true;
                    if (string.Equals(sweetSt.Steps[si].Outcome, "TDR_RECOVERED", StringComparison.Ordinal)) hasTdrStep = true;
                }
                GpuPreCommitGuard sweetGuard = GpuStateService.LoadPreCommitGuard(gpuSimStateDir);
                check(
                    string.Equals(sweetSt.Status, "COMPLETED", StringComparison.Ordinal) &&
                    sweetSt.Discovered.CoreClockOffsetMhz == 270 &&
                    sweetSt.Recommended.CoreClockOffsetMhz == 255 &&
                    sweetSt.Recommended.MaxLockedClockMhz == 2820 &&
                    sweetSt.Discovered.MemClockOffsetMhz == 1750 &&
                    sweetSt.Recommended.MemClockOffsetMhz == 1500 &&
                    sweetSt.Delta.VoltageDeltaMv < -80.0 &&
                    sweetSt.Delta.PowerDeltaWatts < -40.0 &&
                    sweetSt.TdrRecoveryCount >= 2 &&
                    hasTdrStep &&
                    hasKneeStep &&
                    string.Equals(sweetGuard.Status, "CLEAR", StringComparison.Ordinal) &&
                    !string.IsNullOrEmpty(sweetSt.ActiveProfilePath) &&
                    File.Exists(sweetSt.ActiveProfilePath),
                    "gpu_discovery_5phase_sweetspot_tdr_transient_gddr7_knee_and_margin");

                // 39b. Quiet / Max Efficiency vs Max FPS Overclock Goal Presets
                SimulatedGpuBackend simQuietHw = new SimulatedGpuBackend();
                GpuDiscoveryConfig quietCfg = new GpuDiscoveryConfig();
                quietCfg.StateDir = Path.Combine(tempRoot, "gpu_sim_quiet", "state");
                quietCfg.ProfilesDir = Path.Combine(tempRoot, "gpu_sim_quiet", "profiles");
                quietCfg.LogsDir = Path.Combine(tempRoot, "gpu_sim_quiet", "logs");
                quietCfg.GoalPreset = GpuGoalPreset.Quiet;
                quietCfg.TuneProfile = GpuTuneProfile.Quick;
                GpuDiscoveryState quietSt;
                using (SimulatedGpuStressBackend simQuietStress = new SimulatedGpuStressBackend(simQuietHw))
                {
                    quietSt = new GpuDiscoveryEngine(simQuietHw, simQuietStress, quietCfg).Run();
                }

                SimulatedGpuBackend simMaxHw = new SimulatedGpuBackend();
                GpuDiscoveryConfig maxCfg = new GpuDiscoveryConfig();
                maxCfg.StateDir = Path.Combine(tempRoot, "gpu_sim_maxfps", "state");
                maxCfg.ProfilesDir = Path.Combine(tempRoot, "gpu_sim_maxfps", "profiles");
                maxCfg.LogsDir = Path.Combine(tempRoot, "gpu_sim_maxfps", "logs");
                maxCfg.GoalPreset = GpuGoalPreset.MaxFps;
                maxCfg.TuneProfile = GpuTuneProfile.Overnight;
                GpuDiscoveryState maxSt;
                using (SimulatedGpuStressBackend simMaxStress = new SimulatedGpuStressBackend(simMaxHw))
                {
                    maxSt = new GpuDiscoveryEngine(simMaxHw, simMaxStress, maxCfg).Run();
                }

                check(
                    string.Equals(quietSt.Status, "COMPLETED", StringComparison.Ordinal) &&
                    quietSt.Recommended.MaxLockedClockMhz.HasValue && quietSt.Recommended.MaxLockedClockMhz.Value < 2600 &&
                    quietSt.Recommended.PowerLimitWatts.HasValue && quietSt.Recommended.PowerLimitWatts.Value <= 290.0 &&
                    quietSt.Tuned.PowerWatts < sweetSt.Tuned.PowerWatts &&
                    string.Equals(maxSt.Status, "COMPLETED", StringComparison.Ordinal) &&
                    !maxSt.Recommended.MaxLockedClockMhz.HasValue &&
                    maxSt.Recommended.PowerLimitWatts.HasValue && maxSt.Recommended.PowerLimitWatts.Value >= 399.0 &&
                    maxSt.Tuned.CoreClockMhz > sweetSt.Tuned.CoreClockMhz &&
                    maxSt.Delta.PerfDeltaPct > sweetSt.Delta.PerfDeltaPct,
                    "gpu_discovery_goal_presets_quiet_and_maxfps");

                // 39c. Edge cases: near-zero safety clamp (never negative overvolt/underclock) & graceful stop flag reset to stock
                SimulatedGpuBackend simEdgeHw = new SimulatedGpuBackend();
                simEdgeHw.CoreSteadyFailOffsetMhz = 15; // Fails immediately at +45/+30/+15 -> bestCore=0
                simEdgeHw.MemHardFailOffsetMhz = 250;   // Fails at +250 -> bestMem=0
                GpuDiscoveryConfig edgeCfg = new GpuDiscoveryConfig();
                edgeCfg.StateDir = Path.Combine(tempRoot, "gpu_sim_edge", "state");
                edgeCfg.ProfilesDir = Path.Combine(tempRoot, "gpu_sim_edge", "profiles");
                edgeCfg.LogsDir = Path.Combine(tempRoot, "gpu_sim_edge", "logs");
                GpuDiscoveryState edgeSt;
                using (SimulatedGpuStressBackend simEdgeStress = new SimulatedGpuStressBackend(simEdgeHw))
                {
                    edgeSt = new GpuDiscoveryEngine(simEdgeHw, simEdgeStress, edgeCfg).Run();
                }

                string stopStateDir = Path.Combine(tempRoot, "gpu_sim_stop", "state");
                Directory.CreateDirectory(stopStateDir);
                SimulatedGpuBackend simStopHw = new SimulatedGpuBackend();
                GpuDiscoveryConfig stopCfg = new GpuDiscoveryConfig();
                stopCfg.StateDir = stopStateDir;
                stopCfg.ProfilesDir = Path.Combine(tempRoot, "gpu_sim_stop", "profiles");
                stopCfg.LogsDir = Path.Combine(tempRoot, "gpu_sim_stop", "logs");
                GpuDiscoveryState stopSt;
                bool sawNonZeroBeforeStop = false;
                using (SimulatedGpuStressBackend simStopStress = new SimulatedGpuStressBackend(simStopHw))
                {
                    simStopStress.OnCombinedStressCalled = delegate
                    {
                        if (simStopHw.CurrentCoreOffsetMhz > 0)
                        {
                            sawNonZeroBeforeStop = true;
                            GpuStateService.RequestStopDiscovery(stopStateDir);
                        }
                    };
                    stopSt = new GpuDiscoveryEngine(simStopHw, simStopStress, stopCfg).Run();
                }
                GpuPreCommitGuard stopGuard = GpuStateService.LoadPreCommitGuard(stopStateDir);
                check(
                    string.Equals(edgeSt.Status, "COMPLETED", StringComparison.Ordinal) &&
                    edgeSt.Recommended.CoreClockOffsetMhz == 0 &&
                    edgeSt.Recommended.MemClockOffsetMhz == 0 &&
                    sawNonZeroBeforeStop &&
                    string.Equals(stopSt.Status, "STOPPED", StringComparison.Ordinal) &&
                    simStopHw.CurrentCoreOffsetMhz == 0 &&
                    simStopHw.ResetCount >= 2 &&
                    string.Equals(stopGuard.Status, "CLEAR", StringComparison.Ordinal) &&
                    !GpuStateService.IsStopRequested(stopStateDir),
                    "gpu_discovery_near_zero_clamp_and_stop_flag_abort");

                // 39d. GPU Startup Auto-Apply: happy path, ARMED pre-commit crash hold, PCI hardware swap guard, & Display Event 4101 rollback
                string gpuBootDir = Path.Combine(tempRoot, "gpu_boot_guard", "state");
                Directory.CreateDirectory(gpuBootDir);
                SimulatedGpuBackend bootHw = new SimulatedGpuBackend();
                GpuCapabilities bootCaps = bootHw.ProbeCapabilities();
                GpuTuningSettings bootTarget = new GpuTuningSettings
                {
                    CoreClockOffsetMhz = 240,
                    MaxLockedClockMhz = 2820,
                    MemClockOffsetMhz = 1250,
                    PowerLimitWatts = 360.0
                };
                string bootErr;
                bool bootInstOk = GpuStateService.InstallGpuStartupAutoApply(
                    gpuRepoRoot, gpuBootDir, bootCaps, bootTarget, GpuGoalPreset.SweetSpot,
                    sweetSt.ActiveProfilePath, "RTX 5080 Startup Test", true, out bootErr);
                string bootSummary;
                bool bootApplyOk = GpuStateService.RunGpuBootAutoApply(gpuBootDir, bootHw, false, 0, out bootSummary);
                bool bootHappyOk = bootInstOk && bootApplyOk &&
                    bootHw.CurrentCoreOffsetMhz == 240 &&
                    bootHw.CurrentMaxLockedClockMhz == 2820 &&
                    bootHw.CurrentMemOffsetMhz == 1250 &&
                    string.Equals(GpuStateService.LoadPreCommitGuard(gpuBootDir).Status, "CLEAR", StringComparison.Ordinal);

                // Interrupted boot crash guard test (pre-commit marker left ARMED)
                bootHw.ResetToStock(out bootErr);
                GpuStateService.ArmPreCommitGuard(gpuBootDir, "boot_auto_apply", bootCaps, bootTarget);
                string crashHoldSummary;
                bool crashHoldBlocked = !GpuStateService.RunGpuBootAutoApply(gpuBootDir, bootHw, false, 0, out crashHoldSummary);
                bool crashHoldOk = crashHoldBlocked &&
                    bootHw.CurrentCoreOffsetMhz == 0 &&
                    string.Equals(GpuStateService.LoadPreCommitGuard(gpuBootDir).Status, "TRIPPED", StringComparison.Ordinal) &&
                    string.Equals(GpuStateService.LoadGpuBootMeta(gpuBootDir).Status, "CRASH_HOLD", StringComparison.Ordinal);

                // Re-arm and test PCI GPU swap rejection
                GpuStateService.InstallGpuStartupAutoApply(
                    gpuRepoRoot, gpuBootDir, bootCaps, bootTarget, GpuGoalPreset.SweetSpot,
                    sweetSt.ActiveProfilePath, "RTX 5080 Startup Test", true, out bootErr);
                bootHw.PciDeviceId = "0x268410DE"; // RTX 4090 swapped in
                string swapSummary;
                bool swapBlocked = !GpuStateService.RunGpuBootAutoApply(gpuBootDir, bootHw, false, 0, out swapSummary);
                bool swapGuardOk = swapBlocked &&
                    bootHw.CurrentCoreOffsetMhz == 0 &&
                    string.Equals(GpuStateService.LoadGpuBootMeta(gpuBootDir).Status, "GPU_MISMATCH", StringComparison.Ordinal);

                // Restore RTX 5080 PCI ID & test Event 4101 immediately after apply triggers rollback + CRASH_HOLD
                bootHw.PciDeviceId = "0x2C0210DE";
                GpuStateService.InstallGpuStartupAutoApply(
                    gpuRepoRoot, gpuBootDir, bootCaps, bootTarget, GpuGoalPreset.SweetSpot,
                    sweetSt.ActiveProfilePath, "RTX 5080 Startup Test", true, out bootErr);
                bootHw.LastFailWasEvent4101 = true;
                string ev4101Summary;
                bool ev4101RolledBack = !GpuStateService.RunGpuBootAutoApply(gpuBootDir, bootHw, false, 0, out ev4101Summary);
                bool ev4101Ok = ev4101RolledBack &&
                    bootHw.CurrentCoreOffsetMhz == 0 &&
                    string.Equals(GpuStateService.LoadGpuBootMeta(gpuBootDir).Status, "CRASH_HOLD", StringComparison.Ordinal);

                check(
                    bootHappyOk && crashHoldOk && swapGuardOk && ev4101Ok,
                    "gpu_boot_auto_apply_precommit_guard_crash_hold_pci_swap_and_4101");

                // 39e. .uvgpu.json schemaVersion 1 round-trip
                GpuProfileEntry loadedGpuProf = GpuStateService.LoadGpuProfile(sweetSt.ActiveProfilePath);
                List<GpuProfileEntry> listedGpuProfs = GpuStateService.ListGpuProfiles(gpuSimProfilesDir);
                check(
                    loadedGpuProf != null &&
                    loadedGpuProf.SchemaVersion == 1 &&
                    loadedGpuProf.CoreClockOffsetMhz == 255 &&
                    loadedGpuProf.MaxLockedClockMhz == 2820 &&
                    loadedGpuProf.MemClockOffsetMhz == 1500 &&
                    string.Equals(loadedGpuProf.GoalPreset, GpuGoalPreset.SweetSpot, StringComparison.Ordinal) &&
                    listedGpuProfs.Count == 1,
                    "gpu_uvgpu_json_schema_v1_roundtrip");

                // 39f. MainForm 5th top-bar navigation tab ("GPU") visual order (My Curve | Tune | GPU | Profiles | BIOS & Unlocks), presets, margins & GDI clean render
                uint gdiBeforeGpuTab = NativeMethods.GetGuiResources(Process.GetCurrentProcess().Handle, NativeMethods.GR_GDIOBJECTS);
                bool gpuTabOrderOk = false;
                bool gpuTabPresetsOk = false;
                bool gpuTabRenderOk = false;
                using (MainForm gpuUiForm = new MainForm(gpuRepoRoot, gpuSimStateDir, true, true))
                {
                    gpuUiForm.SelectTab(4);
                    Rectangle[] navRects = gpuUiForm.NavTabBoundsInVisualOrderForTest;
                    gpuTabOrderOk = navRects != null && navRects.Length == 5 &&
                        navRects[0].Right < navRects[1].Left &&
                        navRects[1].Right < navRects[2].Left &&
                        navRects[2].Right < navRects[3].Left &&
                        navRects[3].Right < navRects[4].Left;

                    GpuTabControl gpuTab = gpuUiForm.GpuTabForTest;
                    if (gpuTab != null)
                    {
                        gpuTab.ApplySimulatedPreviewForTest(simSweetHw.ProbeCapabilities(), sweetSt, GpuStateService.LoadGpuBootMeta(gpuBootDir));
                        bool sweetHeroOk = gpuTab.HeroCoreValue.IndexOf("255", StringComparison.Ordinal) >= 0 &&
                            gpuTab.HeroMemoryValue.IndexOf("1500", StringComparison.Ordinal) >= 0;
                        gpuTab.SelectGoalPreset(GpuGoalPreset.Quiet);
                        bool quietSetOk = gpuTab.SelectedGoalPreset == GpuGoalPreset.Quiet && gpuTab.ManualPowerLimitWatts <= 290.0;
                        gpuTab.SelectGoalPreset(GpuGoalPreset.MaxFps);
                        bool maxSetOk = gpuTab.SelectedGoalPreset == GpuGoalPreset.MaxFps && !gpuTab.ManualMaxLockedClockMhz.HasValue;
                        gpuTab.SelectSafetyMargin(-30, false);
                        bool margin30Ok = gpuTab.SelectedSafetyMarginCoreMhz == -30 && gpuTab.ManualCoreOffsetMhz == 240;
                        gpuTab.SelectSafetyMargin(0, true);
                        bool stockPauseOk = gpuTab.PreviewStockZero && gpuTab.GetEffectivePendingSettings().CoreClockOffsetMhz == 0;
                        gpuTab.SelectGoalPreset(GpuGoalPreset.SweetSpot);
                        gpuTab.SelectSafetyMargin(-15, false);
                        gpuTabPresetsOk = sweetHeroOk && quietSetOk && maxSetOk && margin30Ok && stockPauseOk;
                    }

                    using (Bitmap gpuShot = gpuUiForm.RenderFullScreenshotBitmap())
                    {
                        gpuTabRenderOk = HasRenderedUiContent(gpuShot);
                    }
                }
                uint gdiAfterGpuTab = NativeMethods.GetGuiResources(Process.GetCurrentProcess().Handle, NativeMethods.GR_GDIOBJECTS);
                int gpuTabGdiDelta = (int)gdiAfterGpuTab - (int)gdiBeforeGpuTab;
                check(
                    gpuTabOrderOk && gpuTabPresetsOk && gpuTabRenderOk && gpuTabGdiDelta <= 8,
                    "gpu_tab4_nav_placement_presets_margins_and_offscreen_render_gdi");

                // 39g. Regression tests: Phase 4 soak exhaustion must ABORT cleanly (never save unverified COMPLETED),
                //      NVML permission-denied (rc=4) must ABORT immediately with 0 fake TDR recoveries,
                //      and GpuTabControl preset/profile/margin selection must survive periodic RefreshFromDiskAndHardwareAsync polling!
                SimulatedGpuBackend simP4FailHw = new SimulatedGpuBackend();
                string p4FailRoot = Path.Combine(tempRoot, "gpu_p4_soak_fail");
                GpuDiscoveryConfig p4FailCfg = new GpuDiscoveryConfig();
                p4FailCfg.StateDir = Path.Combine(p4FailRoot, "state");
                p4FailCfg.ProfilesDir = Path.Combine(p4FailRoot, "profiles");
                p4FailCfg.LogsDir = Path.Combine(p4FailRoot, "logs");
                GpuDiscoveryState p4FailSt;
                using (SimulatedGpuStressBackend simP4FailStress = new SimulatedGpuStressBackend(simP4FailHw))
                {
                    simP4FailStress.OnCombinedStressCalled = delegate
                    {
                        if (simP4FailHw.CurrentMemOffsetMhz > 0 && simP4FailHw.CurrentCoreOffsetMhz > 0)
                        {
                            // Force every combined Phase 4 soak attempt to fail
                            simP4FailHw.CoreSteadyFailOffsetMhz = 1;
                            simP4FailHw.MemHardFailOffsetMhz = 1;
                        }
                    };
                    p4FailSt = new GpuDiscoveryEngine(simP4FailHw, simP4FailStress, p4FailCfg).Run();
                }
                bool p4FailAbortedOk = string.Equals(p4FailSt.Status, "ABORTED", StringComparison.Ordinal) &&
                    !string.IsNullOrEmpty(p4FailSt.AbortReason) &&
                    string.IsNullOrEmpty(p4FailSt.ActiveProfilePath) &&
                    GpuStateService.ListGpuProfiles(p4FailCfg.ProfilesDir).Count == 0 &&
                    simP4FailHw.CurrentCoreOffsetMhz == 0 &&
                    simP4FailHw.CurrentMemOffsetMhz == 0;

                SimulatedGpuBackend simPermHw = new SimulatedGpuBackend();
                simPermHw.SimulatePermissionDenied = true;
                string permRoot = Path.Combine(tempRoot, "gpu_perm_denied");
                GpuDiscoveryConfig permCfg = new GpuDiscoveryConfig();
                permCfg.StateDir = Path.Combine(permRoot, "state");
                permCfg.ProfilesDir = Path.Combine(permRoot, "profiles");
                permCfg.LogsDir = Path.Combine(permRoot, "logs");
                GpuDiscoveryState permSt;
                using (SimulatedGpuStressBackend simPermStress = new SimulatedGpuStressBackend(simPermHw))
                {
                    permSt = new GpuDiscoveryEngine(simPermHw, simPermStress, permCfg).Run();
                }
                bool permAbortOk = string.Equals(permSt.Status, "ABORTED", StringComparison.Ordinal) &&
                    permSt.TdrRecoveryCount == 0 &&
                    permSt.AbortReason.IndexOf("Administrator", StringComparison.OrdinalIgnoreCase) >= 0;

                bool presetSurvivesPollOk = false;
                using (GpuTabControl pollTab = new GpuTabControl(gpuRepoRoot, gpuSimStateDir, true))
                {
                    pollTab.RefreshFromDiskAndHardwareAsync(false);
                    pollTab.SelectGoalPreset(GpuGoalPreset.Quiet);
                    pollTab.SelectTuneProfile(GpuTuneProfile.Quick);
                    pollTab.SelectSafetyMargin(-30, false);
                    // Simulate repeated periodic MainForm timer ticks reading the same COMPLETED SweetSpot/Standard state
                    pollTab.RefreshFromDiskAndHardwareAsync(false);
                    pollTab.RefreshFromDiskAndHardwareAsync(false);
                    presetSurvivesPollOk = pollTab.SelectedGoalPreset == GpuGoalPreset.Quiet &&
                        pollTab.SelectedTuneProfile == GpuTuneProfile.Quick &&
                        pollTab.SelectedSafetyMarginCoreMhz == -30;
                }
                check(
                    p4FailAbortedOk && permAbortOk && presetSurvivesPollOk,
                    "gpu_regressions_phase4_soak_abort_permission_denied_and_preset_poll_persistence");

                // 39h. Regression tests: Stock 0 (Pause) safety parity (blocks Save and Startup-enable while keeping
                //      Startup-disable enabled if ON), plus Simple-mode GPU tab accessibility without nav-bar overlap
                string szRoot = Path.Combine(tempRoot, "gpu_stockzero_guard");
                string szStateDir = Path.Combine(szRoot, "state");
                string szProfilesDir = Path.Combine(szRoot, "profiles");
                string szLogsDir = Path.Combine(szRoot, "logs");
                Directory.CreateDirectory(szStateDir);
                Directory.CreateDirectory(szProfilesDir);
                Directory.CreateDirectory(szLogsDir);

                bool szOffGuardsOk = false;
                bool szPauseAndResetGuardOk = false;
                bool szOnAllowsDisableOk = false;
                bool szReenableOk = false;
                using (GpuTabControl szTab = new GpuTabControl(gpuRepoRoot, szStateDir, true))
                {
                    szTab.SetDataDirs(szStateDir, szProfilesDir, szLogsDir);
                    GpuBootAutoApplyMeta bootOffMeta = new GpuBootAutoApplyMeta { Enabled = false, Status = "DISABLED" };
                    GpuBootAutoApplyMeta bootOnMeta = new GpuBootAutoApplyMeta { Enabled = true, Status = "ARMED" };

                    szTab.ApplySimulatedPreviewForTest(simSweetHw.ProbeCapabilities(), sweetSt, bootOffMeta);
                    bool initEnabledOk = szTab.IsSaveProfileButtonEnabled && szTab.IsStartupButtonEnabled &&
                        szTab.IsApplyButtonEnabled && szTab.IsResetButtonEnabled;
                    int tunedCore = szTab.ManualCoreOffsetMhz;
                    int tunedMem = szTab.ManualMemOffsetMhz;

                    szTab.SelectSafetyMargin(0, true);
                    bool disabledOnStockZero = !szTab.IsSaveProfileButtonEnabled && !szTab.IsStartupButtonEnabled &&
                        szTab.IsApplyButtonEnabled && szTab.IsResetButtonEnabled;
                    // Defensive handler guards: programmatic click cannot write a 0 MHz .uvgpu.json or invoke startup install
                    Control saveBtnCtrl = FindChildByText(szTab, "Save .uvgpu.json");
                    Control startupBtnCtrl = FindChildByText(szTab, "Apply GPU on Startup");
                    InvokeControlClick(saveBtnCtrl);
                    bool saveGuardBlocked = GpuStateService.ListGpuProfiles(szProfilesDir).Count == 0 &&
                        szTab.FooterStatusText.IndexOf("tuned margin", StringComparison.OrdinalIgnoreCase) >= 0;
                    InvokeControlClick(startupBtnCtrl);
                    bool startupGuardBlocked = szTab.FooterStatusText.IndexOf("Startup", StringComparison.OrdinalIgnoreCase) >= 0;
                    szOffGuardsOk = initEnabledOk && disabledOnStockZero && saveGuardBlocked && startupGuardBlocked;

                    // Stock 0 -> Apply (pause): keeps _previewStockZero=true + tuned offsets + Save/Startup guarded
                    szTab.ApplyResetCompletedUiStateForTest(true);
                    bool pauseKeptOk = szTab.PreviewStockZero &&
                        szTab.ManualCoreOffsetMhz == tunedCore &&
                        szTab.ManualMemOffsetMhz == tunedMem &&
                        !szTab.IsSaveProfileButtonEnabled &&
                        !szTab.IsStartupButtonEnabled;

                    // Explicit Reset to Stock under Quiet preset: zeroes manual offsets AND keeps Stock 0 guard armed;
                    // returning to -15 MHz Safer restores Quiet cap/power + discovered offsets cleanly
                    szTab.SelectGoalPreset(GpuGoalPreset.Quiet);
                    int? quietCap = szTab.ManualMaxLockedClockMhz;
                    double quietPower = szTab.ManualPowerLimitWatts;
                    szTab.ApplyResetCompletedUiStateForTest(false);
                    bool resetKeptGuardOk = szTab.PreviewStockZero &&
                        szTab.ManualCoreOffsetMhz == 0 &&
                        !szTab.ManualMaxLockedClockMhz.HasValue &&
                        szTab.ManualMemOffsetMhz == 0 &&
                        !szTab.IsSaveProfileButtonEnabled &&
                        !szTab.IsStartupButtonEnabled;
                    szTab.SelectSafetyMargin(-15, false);
                    bool quietRestoredOk = !szTab.PreviewStockZero &&
                        szTab.ManualCoreOffsetMhz == tunedCore &&
                        szTab.ManualMemOffsetMhz == tunedMem &&
                        szTab.ManualMaxLockedClockMhz == quietCap &&
                        Math.Abs(szTab.ManualPowerLimitWatts - quietPower) < 0.5;
                    szPauseAndResetGuardOk = pauseKeptOk && resetKeptGuardOk && quietRestoredOk;

                    // When Startup is currently ON, Stock 0 still disables Save but keeps Startup toggle enabled so user can turn it OFF
                    szTab.ApplySimulatedPreviewForTest(simSweetHw.ProbeCapabilities(), sweetSt, bootOnMeta);
                    szTab.SelectSafetyMargin(0, true);
                    szOnAllowsDisableOk = !szTab.IsSaveProfileButtonEnabled &&
                        szTab.IsStartupButtonEnabled &&
                        szTab.IsStartupSwitchOn &&
                        szTab.IsApplyButtonEnabled &&
                        szTab.IsResetButtonEnabled;

                    // Returning to a tuned margin (-15 MHz Safer) re-enables Save and Startup cleanly
                    szTab.SelectSafetyMargin(-15, false);
                    szReenableOk = !szTab.PreviewStockZero && szTab.IsSaveProfileButtonEnabled && szTab.IsStartupButtonEnabled;
                }

                bool simpleModeGpuNavOk = false;
                bool expertModeGpuNavOk = false;
                using (MainForm modeGpuForm = new MainForm(gpuRepoRoot, gpuSimStateDir, true, true))
                {
                    modeGpuForm.SetExperienceMode(UiPreferences.ExperienceModeSimple);
                    modeGpuForm.SelectTab(4);
                    bool simpleVisAndBoundsOk = false;
                    RunOffscreenFormAction(modeGpuForm, delegate()
                    {
                        Rectangle[] sRects = modeGpuForm.NavTabBoundsInVisualOrderForTest;
                        simpleVisAndBoundsOk = modeGpuForm.IsGpuNavTabVisibleForTest &&
                            modeGpuForm.IsGpuPanelVisibleForTest &&
                            sRects != null && sRects.Length == 5 &&
                            sRects[0].Right < sRects[1].Left &&
                            sRects[1].Right < sRects[2].Left &&
                            sRects[2].Right < sRects[3].Left &&
                            sRects[3].Right < sRects[4].Left;
                    });
                    using (Bitmap simpleGpuShot = modeGpuForm.RenderFullScreenshotBitmap())
                    {
                        simpleModeGpuNavOk = simpleVisAndBoundsOk && HasRenderedUiContent(simpleGpuShot);
                    }

                    // Switch Experience mode while already on Tab 4 (GPU) — GPU panel must stay visible without overlap
                    modeGpuForm.SetExperienceMode(UiPreferences.ExperienceModeExpert);
                    RunOffscreenFormAction(modeGpuForm, delegate()
                    {
                        Rectangle[] eRects = modeGpuForm.NavTabBoundsInVisualOrderForTest;
                        Rectangle ctxRect = modeGpuForm.NavContextBoundsForTest;
                        expertModeGpuNavOk = modeGpuForm.IsGpuNavTabVisibleForTest &&
                            modeGpuForm.IsGpuPanelVisibleForTest &&
                            eRects != null && eRects.Length == 5 &&
                            eRects[0].Right < eRects[1].Left &&
                            eRects[1].Right < eRects[2].Left &&
                            eRects[2].Right < eRects[3].Left &&
                            eRects[3].Right < eRects[4].Left &&
                            eRects[4].Right < ctxRect.Left;
                    });
                }

                check(
                    szOffGuardsOk && szPauseAndResetGuardOk && szOnAllowsDisableOk && szReenableOk && simpleModeGpuNavOk && expertModeGpuNavOk,
                    "gpu_stock_zero_save_startup_guard_and_simple_mode_nav");

                // 39i. Out-of-process --gpu-stress-worker respawn across ResetContextsAfterTdr() + post-TDR stock re-init abort guard
                string oopStateDir = Path.Combine(tempRoot, "gpu_oop_worker");
                Directory.CreateDirectory(oopStateDir);
                string selfExePath = Process.GetCurrentProcess().MainModule.FileName;
                bool oopRespawnOk = false;
                using (OutOfProcessGpuStressBackend oop = new OutOfProcessGpuStressBackend(selfExePath, 0, oopStateDir, true))
                {
                    SimulatedGpuBackend oopDummyHw = new SimulatedGpuBackend();
                    string oopInitErr;
                    bool init1 = oop.Initialize(out oopInitErr);
                    int pid1 = oop.CurrentWorkerPid;
                    GpuStressRunResult r1 = oop.RunCombinedStress(oopDummyHw, 10, 0.0, true, null);
                    oop.ResetContextsAfterTdr();
                    int pidAfterKill = oop.CurrentWorkerPid;
                    bool init2 = oop.Initialize(out oopInitErr);
                    int pid2 = oop.CurrentWorkerPid;
                    GpuStressRunResult r2 = oop.RunCombinedStress(oopDummyHw, 10, 0.0, false, null);
                    GpuStressRunResult v2 = oop.RunVramBandwidthCheck(oopDummyHw, 4, true, null);
                    oopRespawnOk = init1 && init2 && pid1 > 0 && pidAfterKill == 0 && pid2 > 0 && pid2 != pid1 && r1.Passed && r2.Passed && v2.Passed;
                }

                // Persistent post-TDR CUDA init failure at Stock (0/0) must abort cleanly after 1st TDR instead of cascading -15 MHz backoffs
                string postTdrFailDir = Path.Combine(tempRoot, "gpu_post_tdr_reinit_fail");
                SimulatedGpuBackend simPostTdrHw = new SimulatedGpuBackend();
                simPostTdrHw.CoreSteadyFailOffsetMhz = 135;
                bool postTdrAbortCleanOk = false;
                using (SimulatedGpuStressBackend simPostTdrStress = new SimulatedGpuStressBackend(simPostTdrHw))
                {
                    simPostTdrStress.FailInitializeAfterReset = true;
                    GpuDiscoveryConfig ptCfg = new GpuDiscoveryConfig();
                    ptCfg.StateDir = Path.Combine(postTdrFailDir, "state");
                    ptCfg.ProfilesDir = Path.Combine(postTdrFailDir, "profiles");
                    ptCfg.LogsDir = Path.Combine(postTdrFailDir, "logs");
                    ptCfg.GoalPreset = GpuGoalPreset.MaxFps;
                    ptCfg.TuneProfile = GpuTuneProfile.Quick;
                    GpuDiscoveryEngine ptEng = new GpuDiscoveryEngine(simPostTdrHw, simPostTdrStress, ptCfg);
                    GpuDiscoveryState ptSt = ptEng.Run();
                    postTdrAbortCleanOk =
                        ptSt != null &&
                        string.Equals(ptSt.Status, "ABORTED", StringComparison.OrdinalIgnoreCase) &&
                        ptSt.TdrRecoveryCount == 1 &&
                        ptCfg.MaxCoreSweepOffsetMhz == 660 &&
                        simPostTdrHw.CurrentCoreOffsetMhz == 0;
                }

                check(
                    oopRespawnOk && postTdrAbortCleanOk,
                    "gpu_out_of_process_worker_tdr_respawn_and_stock_reinit_abort");

                // 39j. Cross-UAC process liveness (PROCESS_QUERY_LIMITED_INFORMATION), active GPU tuning badge,
                //      +6,000 MHz GDDR7 sweep range, Tray GPU Profile switcher, and Tensor+RT stress codec/SPIR-V
                int selfPid = Process.GetCurrentProcess().Id;
                bool livenessOk =
                    NativeMethods.IsUndervoltyProcessAlive(selfPid) &&
                    !NativeMethods.IsUndervoltyProcessAlive(0) &&
                    !NativeMethods.IsUndervoltyProcessAlive(-1) &&
                    !NativeMethods.IsUndervoltyProcessAlive(9999999);

                string badgeDir = Path.Combine(tempRoot, "gpu_live_badge");
                Directory.CreateDirectory(badgeDir);
                GpuDiscoveryState runningSt = new GpuDiscoveryState();
                runningSt.Status = "RUNNING";
                runningSt.IsSimulated = false;
                runningSt.WorkerPid = selfPid;
                runningSt.PercentComplete = 42.4;
                runningSt.StageLabel = "Phase 2/4: Transient pulses";
                GpuStateService.SaveDiscoveryState(badgeDir, runningSt);
                double badgePct;
                string badgeTxt;
                bool badgeActiveOk =
                    GpuStateService.TryGetActiveGpuRunBadge(badgeDir, out badgePct, out badgeTxt) &&
                    Math.Abs(badgePct - 42.4) < 0.01 &&
                    string.Equals(badgeTxt, "GPU TUNING 42%", StringComparison.Ordinal);

                // +6,000 MHz GDDR7 sweep range + uncapped MaxFps baseline floor
                string highMemDir = Path.Combine(tempRoot, "gpu_high_mem_sweep");
                SimulatedGpuBackend simHighMemHw = new SimulatedGpuBackend();
                simHighMemHw.CoreSteadyFailOffsetMhz = 180;
                simHighMemHw.CoreTransientFailOffsetMhz = 180;
                simHighMemHw.MemBandwidthKneePeakMhz = 4750;
                simHighMemHw.MemHardFailOffsetMhz = 5500;
                bool highMemSweepOk = false;
                using (SimulatedGpuStressBackend simHighMemStress = new SimulatedGpuStressBackend(simHighMemHw))
                {
                    GpuDiscoveryConfig hmCfg = new GpuDiscoveryConfig();
                    hmCfg.StateDir = Path.Combine(highMemDir, "state");
                    hmCfg.ProfilesDir = Path.Combine(highMemDir, "profiles");
                    hmCfg.LogsDir = Path.Combine(highMemDir, "logs");
                    hmCfg.GoalPreset = GpuGoalPreset.MaxFps;
                    hmCfg.TuneProfile = GpuTuneProfile.Quick;
                    GpuDiscoveryEngine hmEng = new GpuDiscoveryEngine(simHighMemHw, simHighMemStress, hmCfg);
                    GpuDiscoveryState hmSt = hmEng.Run();
                    highMemSweepOk =
                        hmCfg.MaxMemSweepOffsetMhz == 6000 &&
                        hmSt != null &&
                        string.Equals(hmSt.Status, "COMPLETED", StringComparison.OrdinalIgnoreCase) &&
                        hmSt.Discovered != null && hmSt.Discovered.MemClockOffsetMhz == 4750 &&
                        hmSt.Recommended != null && hmSt.Recommended.MemClockOffsetMhz == 4500;
                }

                // TrayManager 1-click GPU Profile switcher submenu
                string trayGpuRoot = Path.Combine(tempRoot, "gpu_tray_switcher");
                string trayGpuState = Path.Combine(trayGpuRoot, "state");
                string trayGpuProfs = Path.Combine(trayGpuRoot, "profiles");
                Directory.CreateDirectory(trayGpuState);
                Directory.CreateDirectory(trayGpuProfs);
                GpuTuningSettings trayGpuSet = new GpuTuningSettings { CoreClockOffsetMhz = 435, MemClockOffsetMhz = 2750, PowerLimitWatts = 400.0 };
                GpuStateService.SaveGpuProfile(
                    trayGpuProfs,
                    "RTX 5080 Max FPS",
                    GpuGoalPreset.MaxFps,
                    simHighMemHw.ProbeCapabilities(),
                    trayGpuSet,
                    new GpuMetricsSnapshot { CoreClockMhz = 2807, PowerWatts = 321.0 },
                    new GpuMetricsSnapshot { CoreClockMhz = 3217, PowerWatts = 369.0 },
                    -15,
                    -250,
                    "Tray switcher test",
                    string.Empty);
                bool trayGpuMenuOk = false;
                using (TrayManager trayGpuMgr = new TrayManager(gpuRepoRoot, trayGpuState, true, false))
                {
                    string[] gItems = trayGpuMgr.GpuProfileMenuItemTexts;
                    bool hasSaved = false, hasStock = false, hasOpen = false;
                    for (int gi = 0; gi < gItems.Length; gi++)
                    {
                        if (gItems[gi].IndexOf("RTX 5080 Max FPS", StringComparison.OrdinalIgnoreCase) >= 0) hasSaved = true;
                        if (gItems[gi].IndexOf("Reset GPU to Stock", StringComparison.OrdinalIgnoreCase) >= 0) hasStock = true;
                        if (gItems[gi].IndexOf("Open GPU Undervolt Tab", StringComparison.OrdinalIgnoreCase) >= 0) hasOpen = true;
                    }
                    trayGpuMenuOk = trayGpuMgr.GpuProfileMenuItemCount >= 3 && hasSaved && hasStock && hasOpen;
                }

                // Worker codec Tensor + RT round-trip + SPIR-V 1.4 RayQuery binary sanity
                GpuStressRunResult rtCodecSrc = new GpuStressRunResult();
                rtCodecSrc.Passed = true;
                rtCodecSrc.TensorCoresActive = true;
                rtCodecSrc.RtCoresActive = true;
                rtCodecSrc.RtMraysPerSec = 412.5;
                GpuStressRunResult rtCodecDst = GpuStressWorkerCodec.DeserializeStressResult(GpuStressWorkerCodec.SerializeStressResult(rtCodecSrc));
                ulong parsedRtHash;
                bool rtHashRoundTrip = GpuStressWorkerCodec.TryParseHashHex(
                    GpuStressWorkerCodec.FormatHashHex(true, 0x98DAD04CBCA9F125UL),
                    out parsedRtHash) && parsedRtHash == 0x98DAD04CBCA9F125UL;
                uint[] spvWords = VulkanRtCoreStress.BuildRayQuerySpirv();
                bool hasRqCap = false, hasPrimIdxOp = false;
                for (int wi = 5; wi < spvWords.Length; wi++)
                {
                    if ((spvWords[wi] & 0xFFFFu) == 17u && wi + 1 < spvWords.Length && spvWords[wi + 1] == 4472u) hasRqCap = true;
                    if ((spvWords[wi] & 0xFFFFu) == 6023u) hasPrimIdxOp = true;
                }
                bool tensorRtCodecOk =
                    rtCodecDst.TensorCoresActive &&
                    rtCodecDst.RtCoresActive &&
                    Math.Abs(rtCodecDst.RtMraysPerSec - 412.5) < 0.01 &&
                    rtHashRoundTrip &&
                    spvWords.Length > 100 &&
                    spvWords[0] == 0x07230203u &&
                    spvWords[1] == 0x00010400u &&
                    hasRqCap &&
                    hasPrimIdxOp;

                check(
                    livenessOk && badgeActiveOk && highMemSweepOk && trayGpuMenuOk && tensorRtCodecOk,
                    "gpu_v2_cross_uac_badge_6000mhz_tray_switcher_and_tensor_rt_codec");

                // 39k. GPU Smart Switcher ("Auto-Pilot"): bottleneck classifier + anti-hunting proof,
                //      config/status atomic round-trip + path-traversal guard, Phase 3 transient GDDR7 dip
                //      re-probe confirmation, and Desktop UI / Tray / GDI leak verification
                GpuSmartSwitcherConfig smartTestCfg = new GpuSmartSwitcherConfig();
                smartTestCfg.UpshiftHoldSeconds = 8;
                smartTestCfg.DownshiftHoldSeconds = 40;
                GpuSmartClassifierEngine clf = new GpuSmartClassifierEngine(GpuSmartTier.Quiet);

                // (1) Desktop idle -> holds Quiet
                GpuSmartDecision dIdle = clf.Evaluate(new GpuSmartSample
                {
                    DtSeconds = 2.0, ForegroundExe = "explorer.exe", GpuUtilPct = 3, MemUtilPct = 4,
                    LiveCoreClockMhz = 210, MaxCeilingMhz = 3217, PowerWatts = 26.0, TempC = 25, Pstate = 8,
                    CpuTotalPct = 4.0, CpuTop4Pct = 12.0
                }, smartTestCfg);
                bool idleQuietOk = dIdle.TargetTier == GpuSmartTier.Quiet && !dIdle.ChangedTier;

                // (2) CPU-bound game (cs2.exe, Top-4 CPU 84%, GPU 68%) -> stays Quiet
                GpuSmartDecision dCpuBound = clf.Evaluate(new GpuSmartSample
                {
                    DtSeconds = 2.0, ForegroundExe = "cs2.exe", GpuUtilPct = 68, MemUtilPct = 35,
                    LiveCoreClockMhz = 2512, MaxCeilingMhz = 3217, PowerWatts = 148.0, TempC = 41, Pstate = 0,
                    CpuTotalPct = 28.0, CpuTop4Pct = 84.0
                }, smartTestCfg);
                bool cpuBoundQuietOk = dCpuBound.TargetTier == GpuSmartTier.Quiet &&
                    dCpuBound.RegimeReason.IndexOf("CPU-Bound", StringComparison.OrdinalIgnoreCase) >= 0;

                // (3) Balanced 3D game hits Quiet cap (94% @ 2512 MHz for 6s) -> promotes to SweetSpot
                GpuSmartDecision dPromSweet = null;
                for (int ti = 0; ti < 3; ti++)
                {
                    dPromSweet = clf.Evaluate(new GpuSmartSample
                    {
                        DtSeconds = 2.0, ForegroundExe = "eldenring.exe", GpuUtilPct = 94, MemUtilPct = 55,
                        LiveCoreClockMhz = 2512, MaxCeilingMhz = 3217, PowerWatts = 161.0, TempC = 42, Pstate = 0,
                        CpuTotalPct = 18.0, CpuTop4Pct = 42.0
                    }, smartTestCfg);
                }
                bool promoteSweetOk = dPromSweet != null && dPromSweet.TargetTier == GpuSmartTier.SweetSpot && dPromSweet.ChangedTier;

                // (4) Closed-loop ANTI-HUNTING proof: on SweetSpot (2805 MHz), raw GPU util drops to 81%
                //     (normDemand = 81 * 2805 / 3217 = 70.6% > 62% downshift floor) -> MUST hold SweetSpot for 120s with 0 oscillations
                int huntOscillations = 0;
                for (int ti = 0; ti < 60; ti++)
                {
                    GpuSmartDecision dh = clf.Evaluate(new GpuSmartSample
                    {
                        DtSeconds = 2.0, ForegroundExe = "eldenring.exe", GpuUtilPct = 81, MemUtilPct = 55,
                        LiveCoreClockMhz = 2805, MaxCeilingMhz = 3217, PowerWatts = 192.0, TempC = 46, Pstate = 0,
                        CpuTotalPct = 18.0, CpuTop4Pct = 42.0
                    }, smartTestCfg);
                    if (dh.ChangedTier || dh.TargetTier != GpuSmartTier.SweetSpot) huntOscillations++;
                }
                bool antiHuntOk = (huntOscillations == 0);

                // (5) 4K RT game (98% @ 2805 MHz for 8s) -> promotes to MaxFps; survives 20s menu dip; exits to desktop in 12s -> Quiet
                GpuSmartDecision dPromMax = null;
                for (int ti = 0; ti < 4; ti++)
                {
                    dPromMax = clf.Evaluate(new GpuSmartSample
                    {
                        DtSeconds = 2.0, ForegroundExe = "Cyberpunk2077.exe", GpuUtilPct = 98, MemUtilPct = 82,
                        LiveCoreClockMhz = 2805, MaxCeilingMhz = 3217, PowerWatts = 200.0, TempC = 48, Pstate = 0,
                        CpuTotalPct = 24.0, CpuTop4Pct = 54.0
                    }, smartTestCfg);
                }
                bool promMaxOk = dPromMax != null && dPromMax.TargetTier == GpuSmartTier.MaxFps && dPromMax.ChangedTier;

                bool survivedMenuDipOk = true;
                for (int ti = 0; ti < 10; ti++)
                {
                    GpuSmartDecision dDip = clf.Evaluate(new GpuSmartSample
                    {
                        DtSeconds = 2.0, ForegroundExe = "Cyberpunk2077.exe", GpuUtilPct = 35, MemUtilPct = 40,
                        LiveCoreClockMhz = 3100, MaxCeilingMhz = 3217, PowerWatts = 120.0, TempC = 45, Pstate = 0,
                        CpuTotalPct = 15.0, CpuTop4Pct = 30.0
                    }, smartTestCfg);
                    if (dDip.TargetTier != GpuSmartTier.MaxFps) survivedMenuDipOk = false;
                }
                GpuSmartDecision dExitDesktop = null;
                for (int ti = 0; ti < 6; ti++)
                {
                    dExitDesktop = clf.Evaluate(new GpuSmartSample
                    {
                        DtSeconds = 2.0, ForegroundExe = "explorer.exe", GpuUtilPct = 2, MemUtilPct = 4,
                        LiveCoreClockMhz = 210, MaxCeilingMhz = 3217, PowerWatts = 26.0, TempC = 28, Pstate = 8,
                        CpuTotalPct = 4.0, CpuTop4Pct = 10.0
                    }, smartTestCfg);
                }
                bool fastIdleDownshiftOk = dExitDesktop != null && dExitDesktop.TargetTier == GpuSmartTier.Quiet && dExitDesktop.ChangedTier;

                // (6) Local AI (ollama_llama_server.exe) -> immediate jump Quiet -> SweetSpot for 906 GB/s GDDR7, promotes on sustained 96% SM
                GpuSmartDecision dAiSweet = clf.Evaluate(new GpuSmartSample
                {
                    DtSeconds = 2.0, ForegroundExe = "chrome.exe",
                    RunningGpuExes = new List<string> { "ollama_llama_server.exe" },
                    GpuUtilPct = 58, MemUtilPct = 86,
                    LiveCoreClockMhz = 2512, MaxCeilingMhz = 3217, PowerWatts = 155.0, TempC = 42, Pstate = 0,
                    CpuTotalPct = 8.0, CpuTop4Pct = 22.0
                }, smartTestCfg);
                GpuSmartDecision dAiMax = null;
                for (int ti = 0; ti < 4; ti++)
                {
                    dAiMax = clf.Evaluate(new GpuSmartSample
                    {
                        DtSeconds = 2.0, ForegroundExe = "chrome.exe",
                        RunningGpuExes = new List<string> { "ollama_llama_server.exe" },
                        GpuUtilPct = 96, MemUtilPct = 90,
                        LiveCoreClockMhz = 2805, MaxCeilingMhz = 3217, PowerWatts = 205.0, TempC = 47, Pstate = 0,
                        CpuTotalPct = 10.0, CpuTop4Pct = 25.0
                    }, smartTestCfg);
                }
                bool aiModeOk = dAiSweet.TargetTier == GpuSmartTier.SweetSpot && dAiSweet.ChangedTier &&
                    dAiMax != null && dAiMax.TargetTier == GpuSmartTier.MaxFps && dAiMax.ChangedTier;

                // (7) Per-App .exe pin rule overrides immediately
                smartTestCfg.AppRules.Add(new GpuAppRule { ExeName = "cs2.exe", TargetTier = GpuSmartTier.Quiet });
                GpuSmartDecision dPin = clf.Evaluate(new GpuSmartSample
                {
                    DtSeconds = 2.0, ForegroundExe = "cs2.exe", GpuUtilPct = 98, MemUtilPct = 70,
                    LiveCoreClockMhz = 3217, MaxCeilingMhz = 3217, PowerWatts = 340.0, TempC = 64, Pstate = 0,
                    CpuTotalPct = 35.0, CpuTop4Pct = 78.0
                }, smartTestCfg);
                bool pinOverrideOk = dPin.TargetTier == GpuSmartTier.Quiet && dPin.ChangedTier &&
                    dPin.RegimeReason.IndexOf("Pinned Rule", StringComparison.OrdinalIgnoreCase) >= 0;

                // (8) Service JSON round-trip, SanitizeExeLeaf path-traversal guard, ResolveTierProfiles + PCI mismatch filter, PauseIfEnabledForManualOverride
                string smartSvcDir = Path.Combine(tempRoot, "gpu_smart_svc");
                string smartStateDir = Path.Combine(smartSvcDir, "state");
                string smartProfsDir = Path.Combine(smartSvcDir, "profiles");
                Directory.CreateDirectory(smartStateDir);
                Directory.CreateDirectory(smartProfsDir);

                bool sanitizeOk =
                    string.Equals(GpuSmartSwitcherService.SanitizeExeLeaf("cs2.exe"), "cs2.exe", StringComparison.Ordinal) &&
                    string.Equals(GpuSmartSwitcherService.SanitizeExeLeaf("LM Studio.exe"), "LM Studio.exe", StringComparison.Ordinal) &&
                    string.IsNullOrEmpty(GpuSmartSwitcherService.SanitizeExeLeaf(@"C:\Games\cs2.exe")) &&
                    string.IsNullOrEmpty(GpuSmartSwitcherService.SanitizeExeLeaf("../evil.exe")) &&
                    string.IsNullOrEmpty(GpuSmartSwitcherService.SanitizeExeLeaf("notepad.txt"));

                GpuSmartSwitcherConfig roundCfg = new GpuSmartSwitcherConfig();
                roundCfg.Enabled = true;
                roundCfg.TaskInstalled = true;
                roundCfg.QuietProfileId = "q-1";
                roundCfg.SweetSpotProfileId = "s-1";
                roundCfg.MaxFpsProfileId = "m-1";
                roundCfg.AppRules.Add(new GpuAppRule { ExeName = "cs2.exe", TargetTier = GpuSmartTier.Quiet });
                roundCfg.AppRules.Add(new GpuAppRule { ExeName = @"C:\bad\evil.exe", TargetTier = GpuSmartTier.MaxFps });
                GpuSmartSwitcherService.SaveConfig(smartStateDir, roundCfg);
                GpuSmartSwitcherConfig loadedCfg = GpuSmartSwitcherService.LoadConfig(smartStateDir);
                bool cfgRoundTripOk = loadedCfg.Enabled && loadedCfg.QuietProfileId == "q-1" &&
                    loadedCfg.AppRules.Count == 1 && loadedCfg.AppRules[0].ExeName == "cs2.exe";

                GpuSmartSwitcherStatus roundSt = new GpuSmartSwitcherStatus();
                roundSt.DaemonPid = selfPid;
                roundSt.Status = "ACTIVE";
                roundSt.ActiveTier = GpuSmartTier.SweetSpot;
                roundSt.RegimeReason = "Local AI Bandwidth Mode: ollama_llama_server.exe";
                roundSt.GpuUtilPct = 66;
                roundSt.CpuTop4Pct = 34.5;
                roundSt.SwitchCount = 3;
                GpuSmartSwitcherService.SaveStatus(smartStateDir, roundSt);
                GpuSmartSwitcherStatus loadedSt = GpuSmartSwitcherService.LoadStatus(smartStateDir);
                bool stRoundTripOk = loadedSt.DaemonAlive && loadedSt.Status == "ACTIVE" && loadedSt.ActiveTier == GpuSmartTier.SweetSpot && loadedSt.SwitchCount == 3;

                // ResolveTierProfiles auto-maps matching PCI profiles and excludes different-GPU profiles
                List<GpuProfileEntry> tierCandidates = new List<GpuProfileEntry>
                {
                    new GpuProfileEntry { Id = "p-other-gpu", Name = "RTX 4090 Quiet", GoalPreset = GpuGoalPreset.Quiet, PciDeviceId = "0x268410DE" },
                    new GpuProfileEntry { Id = "p-quiet", Name = "RTX 5080 Quiet", GoalPreset = GpuGoalPreset.Quiet, PciDeviceId = "0x2C0210DE" },
                    new GpuProfileEntry { Id = "p-sweet", Name = "RTX 5080 Sweet", GoalPreset = GpuGoalPreset.SweetSpot, PciDeviceId = "0x2C0210DE" },
                    new GpuProfileEntry { Id = "p-max", Name = "RTX 5080 Max", GoalPreset = GpuGoalPreset.MaxFps, PciDeviceId = "0x2C0210DE" }
                };
                Dictionary<string, GpuProfileEntry> resolvedMap = GpuSmartSwitcherService.ResolveTierProfiles(tierCandidates, new GpuSmartSwitcherConfig(), "0x2C0210DE");
                bool resolveTiersOk =
                    resolvedMap.ContainsKey(GpuSmartTier.Quiet) && resolvedMap[GpuSmartTier.Quiet].Id == "p-quiet" &&
                    resolvedMap.ContainsKey(GpuSmartTier.SweetSpot) && resolvedMap[GpuSmartTier.SweetSpot].Id == "p-sweet" &&
                    resolvedMap.ContainsKey(GpuSmartTier.MaxFps) && resolvedMap[GpuSmartTier.MaxFps].Id == "p-max";

                // PauseIfEnabledForManualOverride cleanly disables Auto-Pilot when user applies a manual profile
                GpuSmartSwitcherService.PauseIfEnabledForManualOverride(smartStateDir);
                bool manualPauseOk = !GpuSmartSwitcherService.LoadConfig(smartStateDir).Enabled &&
                    GpuSmartSwitcherService.LoadStatus(smartStateDir).Status == "DISABLED";

                // (9) Phase 3 single-sample transient GDDR7 dip MUST be re-probed before stopping at +500 MHz
                string dipDir = Path.Combine(tempRoot, "gpu_phase3_transient_dip");
                SimulatedGpuBackend simDipHw = new SimulatedGpuBackend();
                simDipHw.CoreSteadyFailOffsetMhz = 180;
                simDipHw.CoreTransientFailOffsetMhz = 180;
                simDipHw.MemBandwidthKneePeakMhz = 4750;
                simDipHw.MemHardFailOffsetMhz = 5500;
                bool dipConfirmOk = false;
                using (SimulatedGpuStressBackend innerStress = new SimulatedGpuStressBackend(simDipHw))
                using (TransientDipStressWrapper dipStress = new TransientDipStressWrapper(innerStress, simDipHw, 750))
                {
                    GpuDiscoveryConfig dipCfg = new GpuDiscoveryConfig();
                    dipCfg.StateDir = Path.Combine(dipDir, "state");
                    dipCfg.ProfilesDir = Path.Combine(dipDir, "profiles");
                    dipCfg.LogsDir = Path.Combine(dipDir, "logs");
                    dipCfg.GoalPreset = GpuGoalPreset.Quiet;
                    dipCfg.TuneProfile = GpuTuneProfile.Quick;
                    GpuDiscoveryEngine dipEng = new GpuDiscoveryEngine(simDipHw, dipStress, dipCfg);
                    GpuDiscoveryState dipSt = dipEng.Run();
                    dipConfirmOk =
                        dipStress.InjectedDipCount == 1 &&
                        dipSt != null &&
                        string.Equals(dipSt.Status, "COMPLETED", StringComparison.OrdinalIgnoreCase) &&
                        dipSt.Discovered != null && dipSt.Discovered.MemClockOffsetMhz == 4750 &&
                        dipSt.Recommended != null && dipSt.Recommended.MemClockOffsetMhz == 4500;
                }

                // (10) UI / Tray / Dialog GDI check for Smart Auto-Pilot controls
                roundCfg.Enabled = true;
                GpuSmartSwitcherService.SaveConfig(smartStateDir, roundCfg);
                GpuSmartSwitcherService.SaveStatus(smartStateDir, roundSt);
                bool smartTabAndTrayOk = false;
                using (GpuTabControl smartTab = new GpuTabControl(gpuRepoRoot, smartStateDir, true))
                {
                    smartTab.SetDataDirs(smartStateDir, smartProfsDir, Path.Combine(smartSvcDir, "logs"));
                    smartTab.RefreshFromDiskAndHardwareAsync(false);
                    smartTabAndTrayOk =
                        smartTab.IsSmartAutoPilotOn &&
                        smartTab.IsSmartRulesButtonEnabled &&
                        string.Equals(smartTab.SmartAutoPilotButtonText, "Smart Auto-Pilot", StringComparison.Ordinal) &&
                        smartTab.FooterStatusText.IndexOf("Auto-Pilot:", StringComparison.OrdinalIgnoreCase) >= 0;
                }
                bool smartTrayItemsOk = false;
                using (TrayManager smartTray = new TrayManager(gpuRepoRoot, smartStateDir, true, false))
                {
                    string[] sItems = smartTray.GpuProfileMenuItemTexts;
                    bool hasAutoToggle = false, hasAutoRules = false;
                    for (int si = 0; si < sItems.Length; si++)
                    {
                        if (sItems[si].IndexOf("Smart Auto-Pilot: ON", StringComparison.OrdinalIgnoreCase) >= 0) hasAutoToggle = true;
                        if (sItems[si].IndexOf("Auto-Pilot Rules", StringComparison.OrdinalIgnoreCase) >= 0) hasAutoRules = true;
                    }
                    smartTrayItemsOk = hasAutoToggle && hasAutoRules;
                }

                // Warm up GpuSmartSwitcherDialog and assert clean render + zero GDI leak
                using (GpuSmartSwitcherDialog warmDlg = new GpuSmartSwitcherDialog(smartStateDir, smartProfsDir, tierCandidates))
                using (Bitmap wBmp = new Bitmap(warmDlg.ClientSize.Width, warmDlg.ClientSize.Height))
                {
                    warmDlg.DrawToBitmap(wBmp, new Rectangle(0, 0, wBmp.Width, wBmp.Height));
                }
                uint gdiSmartBefore = NativeMethods.GetGuiResources(procHandle, NativeMethods.GR_GDIOBJECTS);
                bool smartDialogOk = false;
                using (GpuSmartSwitcherDialog sDlg = new GpuSmartSwitcherDialog(smartStateDir, smartProfsDir, tierCandidates))
                using (Bitmap sBmp = new Bitmap(sDlg.ClientSize.Width, sDlg.ClientSize.Height))
                {
                    sDlg.DrawToBitmap(sBmp, new Rectangle(0, 0, sBmp.Width, sBmp.Height));
                    smartDialogOk = HasDialogRenderedContent(sBmp, sBmp.Width, sBmp.Height);
                }
                uint gdiSmartAfter = NativeMethods.GetGuiResources(procHandle, NativeMethods.GR_GDIOBJECTS);
                int gdiSmartDelta = (int)gdiSmartAfter - (int)gdiSmartBefore;

                // Verify PersistentNvmlSmartSession starts unready and handles idempotent Dispose() safely
                // across PAUSED_DISCOVERY and WDDM TDR teardowns.
                bool nvmlLifecycleOk = false;
                using (PersistentNvmlSmartSession nvmlTest = new PersistentNvmlSmartSession(0))
                {
                    bool initFalse = !nvmlTest.IsReady;
                    nvmlTest.Dispose();
                    nvmlTest.Dispose();
                    nvmlLifecycleOk = initFalse && !nvmlTest.IsReady;
                }

                check(
                    idleQuietOk && cpuBoundQuietOk && promoteSweetOk && antiHuntOk &&
                    promMaxOk && survivedMenuDipOk && fastIdleDownshiftOk && aiModeOk && pinOverrideOk,
                    "gpu_smart_switcher_classifier_all_regimes_and_anti_hunting_proof");
                check(
                    sanitizeOk && cfgRoundTripOk && stRoundTripOk && resolveTiersOk && manualPauseOk && dipConfirmOk,
                    "gpu_smart_switcher_persistence_pci_guard_and_phase3_dip_reprobe");
                check(
                    smartTabAndTrayOk && smartTrayItemsOk && smartDialogOk && gdiSmartDelta <= 2,
                    "gpu_smart_switcher_ui_tray_dialog_and_gdi_clean");
                check(
                    nvmlLifecycleOk,
                    "gpu_smart_switcher_nvml_session_dispose_lifecycle");

                // Phase 4 pure Core PTX checksum mismatch must back off Core (-15 MHz) without penalizing GDDR7 Mem
                string p4CoreOnlyDir = Path.Combine(tempRoot, "gpu_p4_core_only_backoff");
                SimulatedGpuBackend simP4CoreOnlyHw = new SimulatedGpuBackend();
                simP4CoreOnlyHw.CoreSteadyFailOffsetMhz = 180;
                simP4CoreOnlyHw.CoreTransientFailOffsetMhz = 180;
                simP4CoreOnlyHw.MemBandwidthKneePeakMhz = 4750;
                simP4CoreOnlyHw.MemHardFailOffsetMhz = 5500;
                bool p4CoreOnlyPreservesMemOk = false;
                using (SimulatedGpuStressBackend innerP4Core = new SimulatedGpuStressBackend(simP4CoreOnlyHw))
                using (Phase4CoreChecksumOnceWrapper p4CoreWrap = new Phase4CoreChecksumOnceWrapper(innerP4Core, simP4CoreOnlyHw))
                {
                    GpuDiscoveryConfig p4CoreCfg = new GpuDiscoveryConfig();
                    p4CoreCfg.StateDir = Path.Combine(p4CoreOnlyDir, "state");
                    p4CoreCfg.ProfilesDir = Path.Combine(p4CoreOnlyDir, "profiles");
                    p4CoreCfg.LogsDir = Path.Combine(p4CoreOnlyDir, "logs");
                    p4CoreCfg.GoalPreset = GpuGoalPreset.SweetSpot;
                    p4CoreCfg.TuneProfile = GpuTuneProfile.Quick;
                    p4CoreCfg.SafetyMarginCoreMhz = 0;
                    p4CoreCfg.SafetyMarginMemMhz = 0;
                    GpuDiscoveryEngine p4CoreEng = new GpuDiscoveryEngine(simP4CoreOnlyHw, p4CoreWrap, p4CoreCfg);
                    GpuDiscoveryState p4CoreSt = p4CoreEng.Run();
                    p4CoreOnlyPreservesMemOk =
                        p4CoreWrap.InjectedCount == 1 &&
                        p4CoreSt != null &&
                        string.Equals(p4CoreSt.Status, "COMPLETED", StringComparison.OrdinalIgnoreCase) &&
                        p4CoreSt.Discovered != null && p4CoreSt.Recommended != null &&
                        p4CoreSt.Recommended.CoreClockOffsetMhz == (p4CoreSt.Discovered.CoreClockOffsetMhz - 15) &&
                        p4CoreSt.Discovered.MemClockOffsetMhz == 4750 &&
                        p4CoreSt.Recommended.MemClockOffsetMhz == 4750;
                }
                check(
                    p4CoreOnlyPreservesMemOk,
                    "gpu_phase4_pure_core_checksum_backoff_preserves_gddr7");

                // Phase 3 probes GDDR7 bandwidth knee at uncapped stock core (Core=0, Cap=null) while
                // combining Phase 1/2 Core+Cap with Phase 3 Mem in Discovered/Recommended, and live
                // discovery mutex lifecycle works cleanly across threads/processes.
                bool p3StockCoreOk = false;
                string p3StockCoreDir = Path.Combine(tempRoot, "gpu_p3_stock_core");
                SimulatedGpuBackend simP3Hw = new SimulatedGpuBackend();
                simP3Hw.CoreSteadyFailOffsetMhz = 180;
                simP3Hw.CoreTransientFailOffsetMhz = 180;
                simP3Hw.MemBandwidthKneePeakMhz = 1000;
                simP3Hw.MemHardFailOffsetMhz = 1500;
                using (SimulatedGpuStressBackend simP3Stress = new SimulatedGpuStressBackend(simP3Hw))
                using (TransientDipStressWrapper multiDipWrap = new TransientDipStressWrapper(simP3Stress, simP3Hw, 500, 2))
                {
                    GpuDiscoveryConfig p3Cfg = new GpuDiscoveryConfig();
                    p3Cfg.StateDir = Path.Combine(p3StockCoreDir, "state");
                    p3Cfg.ProfilesDir = Path.Combine(p3StockCoreDir, "profiles");
                    p3Cfg.LogsDir = Path.Combine(p3StockCoreDir, "logs");
                    p3Cfg.GoalPreset = GpuGoalPreset.Quiet;
                    p3Cfg.TuneProfile = GpuTuneProfile.Quick;
                    p3Cfg.SafetyMarginCoreMhz = 0;
                    p3Cfg.SafetyMarginMemMhz = 0;
                    GpuDiscoveryEngine p3Eng = new GpuDiscoveryEngine(simP3Hw, multiDipWrap, p3Cfg);
                    GpuDiscoveryState p3St = p3Eng.Run();

                    int p3StepCount = 0;
                    bool allP3UncappedStockCore = true;
                    if (p3St != null && p3St.Steps != null)
                    {
                        for (int si = 0; si < p3St.Steps.Count; si++)
                        {
                            GpuDiscoveryStepRecord sr = p3St.Steps[si];
                            if (sr.PhaseIndex == 3)
                            {
                                p3StepCount++;
                                if (sr.CoreOffsetMhz != 0 || sr.MaxLockedClockMhz.HasValue)
                                {
                                    allP3UncappedStockCore = false;
                                }
                            }
                        }
                    }

                    bool beforeHeld = GpuDiscoveryEngine.IsLiveDiscoveryMutexHeld();
                    bool duringHeld = false;
                    using (Mutex testDiscMtx = new Mutex(false, GpuDiscoveryEngine.ActiveDiscoveryMutexName))
                    {
                        duringHeld = GpuDiscoveryEngine.IsLiveDiscoveryMutexHeld();
                        GC.KeepAlive(testDiscMtx);
                    }
                    bool afterHeld = GpuDiscoveryEngine.IsLiveDiscoveryMutexHeld();

                    p3StockCoreOk =
                        p3St != null &&
                        string.Equals(p3St.Status, "COMPLETED", StringComparison.OrdinalIgnoreCase) &&
                        p3StepCount >= 4 &&
                        allP3UncappedStockCore &&
                        multiDipWrap.InjectedDipCount == 2 &&
                        simP3Stress.ReleaseContextsCount >= 1 &&
                        p3St.Discovered != null && p3St.Recommended != null &&
                        p3St.Discovered.CoreClockOffsetMhz > 0 &&
                        p3St.Discovered.MaxLockedClockMhz.HasValue &&
                        p3St.Discovered.MemClockOffsetMhz == 1000 &&
                        p3St.Recommended.CoreClockOffsetMhz == p3St.Discovered.CoreClockOffsetMhz &&
                        p3St.Recommended.MaxLockedClockMhz == p3St.Discovered.MaxLockedClockMhz &&
                        p3St.Recommended.MemClockOffsetMhz == 1000 &&
                        !beforeHeld && duringHeld && !afterHeld;
                }
                check(
                    p3StockCoreOk,
                    "gpu_phase3_uncapped_stock_core_probe_and_discovery_mutex_lifecycle");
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

        private static AppSnapshot BuildAdvisorTestSnapshot(
            string cpuName,
            string archGen,
            bool isX3d,
            int ccds,
            int physCores,
            string mbVendor,
            string mbName,
            double bclkMhz,
            string uclkMode,
            double mclkMhz,
            double uclkMhz,
            double fclkMhz,
            double vddcrSocV,
            int dimmCount,
            int totalRamGb,
            int ramSpeedMts,
            bool? hasNonZeroCo,
            bool curveShaperSupported,
            bool curveShaperHasNonZero,
            string pboMode,
            int? pboPpt,
            double effMaxTempC)
        {
            AppSnapshot snap = new AppSnapshot();
            snap.LiveCpu.CpuName = cpuName;
            snap.LiveCpu.ArchGeneration = archGen;
            snap.LiveCpu.IsX3d = isX3d;
            snap.LiveCpu.Ccds = ccds;
            snap.LiveCpu.PhysicalCores = physCores;
            snap.LiveCpu.LogicalThreads = physCores * 2;
            snap.LiveCpu.MbVendor = mbVendor;
            snap.LiveCpu.MbName = mbName;
            snap.LiveCpu.BclkMhz = bclkMhz;
            snap.LiveCpu.UclkMode = uclkMode;
            snap.LiveCpu.MclkMhz = mclkMhz;
            snap.LiveCpu.UclkMhz = uclkMhz;
            snap.LiveCpu.FclkMhz = fclkMhz;
            snap.LiveCpu.VddcrSocV = vddcrSocV;
            snap.LiveCpu.DimmCount = dimmCount;
            snap.LiveCpu.TotalRamGb = totalRamGb;
            snap.LiveCpu.RamSpeedMts = ramSpeedMts;
            snap.LiveCpu.HasNonZeroInitialCo = hasNonZeroCo;
            snap.LiveCpu.CurveShaperSupported = curveShaperSupported;
            snap.LiveCpu.CurveShaperHasNonZero = curveShaperHasNonZero;

            snap.State.Hardware.CpuName = cpuName;
            snap.State.Hardware.ArchGeneration = archGen;
            snap.State.Hardware.IsX3d = isX3d;
            snap.State.Hardware.Ccds = ccds;
            snap.State.Hardware.PhysicalCores = physCores;
            snap.State.Hardware.LogicalThreads = physCores * 2;
            snap.State.Hardware.MbVendor = mbVendor;
            snap.State.Hardware.MbName = mbName;
            snap.State.Hardware.BclkMhz = bclkMhz;
            snap.State.Hardware.UclkMode = uclkMode;
            snap.State.Hardware.MclkMhz = mclkMhz;
            snap.State.Hardware.UclkMhz = uclkMhz;
            snap.State.Hardware.FclkMhz = fclkMhz;
            snap.State.Hardware.VddcrSocV = vddcrSocV;
            snap.State.Hardware.DimmCount = dimmCount;
            snap.State.Hardware.TotalRamGb = totalRamGb;
            snap.State.Hardware.RamSpeedMts = ramSpeedMts;
            snap.State.Hardware.HasNonZeroInitialCo = hasNonZeroCo;
            snap.State.Hardware.CurveShaperSupported = curveShaperSupported;
            snap.State.Hardware.CurveShaperHasNonZero = curveShaperHasNonZero;
            snap.State.Hardware.EffectiveMaxTempC = effMaxTempC;

            snap.State.PboEnvelope.Mode = pboMode ?? "BIOS_Current";
            snap.State.PboEnvelope.Ppt = pboPpt;
            snap.BiosGuide = StateService.ResolveVendorBiosGuide(mbVendor, mbName);
            return snap;
        }

        private static OnboardingChecklistStep FindOnboardingStep(HardwareAdvisorReport report, string stepId)
        {
            if (report == null || report.OnboardingSteps == null) return null;
            for (int i = 0; i < report.OnboardingSteps.Count; i++)
            {
                if (string.Equals(report.OnboardingSteps[i].Id, stepId, StringComparison.OrdinalIgnoreCase))
                {
                    return report.OnboardingSteps[i];
                }
            }
            return null;
        }

        private static void RunOffscreenFormAction(Form form, Action action)
        {
            bool wasVisible = form.Visible;
            FormStartPosition prevStart = form.StartPosition;
            Point prevLoc = form.Location;
            bool prevTaskbar = form.ShowInTaskbar;
            double prevOpacity = form.Opacity;
            try
            {
                if (!wasVisible)
                {
                    form.StartPosition = FormStartPosition.Manual;
                    form.Location = new Point(-32000, -32000);
                    form.ShowInTaskbar = false;
                    form.Opacity = 0.0;
                    form.Show();
                    Application.DoEvents();
                }
                action();
            }
            finally
            {
                if (!wasVisible)
                {
                    form.Hide();
                    form.Opacity = prevOpacity;
                    form.ShowInTaskbar = prevTaskbar;
                    form.StartPosition = prevStart;
                    form.Location = prevLoc;
                }
            }
        }

        private static Control FindChildByText(Control root, string exactText)
        {
            if (root == null) return null;
            for (int i = 0; i < root.Controls.Count; i++)
            {
                Control c = root.Controls[i];
                if (string.Equals(c.Text, exactText, StringComparison.Ordinal))
                {
                    return c;
                }
                Control nested = FindChildByText(c, exactText);
                if (nested != null) return nested;
            }
            return null;
        }

        private static WizardTimeSpanCard FindWizardCardByProfileKey(Control root, string profileKey)
        {
            if (root == null) return null;
            for (int i = 0; i < root.Controls.Count; i++)
            {
                Control c = root.Controls[i];
                WizardTimeSpanCard wc = c as WizardTimeSpanCard;
                if (wc != null && string.Equals(wc.ProfileKey, profileKey, StringComparison.OrdinalIgnoreCase))
                {
                    return wc;
                }
                WizardTimeSpanCard nested = FindWizardCardByProfileKey(c, profileKey);
                if (nested != null) return nested;
            }
            return null;
        }

        private static SpeedProfileCard FindSpeedCardByProfileKey(Control root, string profileKey)
        {
            if (root == null) return null;
            for (int i = 0; i < root.Controls.Count; i++)
            {
                Control c = root.Controls[i];
                SpeedProfileCard sc = c as SpeedProfileCard;
                if (sc != null && string.Equals(sc.ProfileKey, profileKey, StringComparison.OrdinalIgnoreCase))
                {
                    return sc;
                }
                SpeedProfileCard nested = FindSpeedCardByProfileKey(c, profileKey);
                if (nested != null) return nested;
            }
            return null;
        }

        private static bool HasRenderedUiContent(Bitmap shot)
        {
            if (shot == null || shot.Width != 1080 || shot.Height != 720) return false;
            int nonBgPixels = 0;
            for (int y = 20; y < shot.Height; y += 18)
            {
                for (int x = 20; x < shot.Width; x += 24)
                {
                    Color p = shot.GetPixel(x, y);
                    if (p.R > 40 || p.G > 50 || p.B > 70) nonBgPixels++;
                }
            }
            return nonBgPixels > 25;
        }

        private static bool HasDialogRenderedContent(Bitmap shot, int expectedWidth, int expectedHeight)
        {
            if (shot == null || shot.Width != expectedWidth || shot.Height != expectedHeight) return false;
            int nonBgPixels = 0;
            for (int y = 16; y < shot.Height - 12; y += 10)
            {
                for (int x = 16; x < shot.Width - 12; x += 14)
                {
                    Color p = shot.GetPixel(x, y);
                    if (p.R > 40 || p.G > 50 || p.B > 70) nonBgPixels++;
                }
            }
            return nonBgPixels > 25;
        }

        private sealed class TransientDipStressWrapper : IGpuStressBackend
        {
            private readonly IGpuStressBackend _inner;
            private readonly SimulatedGpuBackend _simHw;
            private readonly int _dipAtMemMhz;
            private readonly int _dipProbeCount;
            public int InjectedDipCount { get; private set; }

            public TransientDipStressWrapper(IGpuStressBackend inner, SimulatedGpuBackend simHw, int dipAtMemMhz)
                : this(inner, simHw, dipAtMemMhz, 1)
            {
            }

            public TransientDipStressWrapper(IGpuStressBackend inner, SimulatedGpuBackend simHw, int dipAtMemMhz, int dipProbeCount)
            {
                _inner = inner;
                _simHw = simHw;
                _dipAtMemMhz = dipAtMemMhz;
                _dipProbeCount = Math.Max(1, dipProbeCount);
            }

            public bool Initialize(out string error) { return _inner.Initialize(out error); }
            public void ResetContextsAfterTdr() { _inner.ResetContextsAfterTdr(); }
            public void ReleaseGpuContexts() { _inner.ReleaseGpuContexts(); }

            public GpuStressRunResult RunCombinedStress(IGpuHardwareBackend hw, int durationMs, double baselineThroughputPerMhz, bool captureReferenceHash, Func<bool> stopRequested)
            {
                return _inner.RunCombinedStress(hw, durationMs, baselineThroughputPerMhz, captureReferenceHash, stopRequested);
            }

            public GpuStressRunResult RunTransientCliffGate(IGpuHardwareBackend hw, int pulseCount, double baselineThroughputPerMhz, Func<bool> stopRequested)
            {
                return _inner.RunTransientCliffGate(hw, pulseCount, baselineThroughputPerMhz, stopRequested);
            }

            public GpuStressRunResult RunVramBandwidthCheck(IGpuHardwareBackend hw, int passes, bool captureReferenceHash, Func<bool> stopRequested)
            {
                GpuStressRunResult res = _inner.RunVramBandwidthCheck(hw, passes, captureReferenceHash, stopRequested);
                if (!captureReferenceHash && InjectedDipCount < _dipProbeCount && _simHw.CurrentMemOffsetMhz == _dipAtMemMhz && res.Passed)
                {
                    InjectedDipCount++;
                    res.Metrics.VramBandwidthGbs = Math.Round(res.Metrics.VramBandwidthGbs * 0.88, 1);
                }
                return res;
            }

            public void Dispose() { }
        }

        private sealed class Phase4CoreChecksumOnceWrapper : IGpuStressBackend
        {
            private readonly IGpuStressBackend _inner;
            private readonly SimulatedGpuBackend _simHw;
            public int InjectedCount { get; private set; }

            public Phase4CoreChecksumOnceWrapper(IGpuStressBackend inner, SimulatedGpuBackend simHw)
            {
                _inner = inner;
                _simHw = simHw;
            }

            public bool Initialize(out string error) { return _inner.Initialize(out error); }
            public void ResetContextsAfterTdr() { _inner.ResetContextsAfterTdr(); }
            public void ReleaseGpuContexts() { _inner.ReleaseGpuContexts(); }

            public GpuStressRunResult RunCombinedStress(IGpuHardwareBackend hw, int durationMs, double baselineThroughputPerMhz, bool captureReferenceHash, Func<bool> stopRequested)
            {
                if (!captureReferenceHash && InjectedCount == 0 && _simHw.CurrentMemOffsetMhz > 0 && _simHw.CurrentCoreOffsetMhz > 0)
                {
                    InjectedCount++;
                    GpuStressRunResult fail = new GpuStressRunResult();
                    fail.Passed = false;
                    fail.MathMismatchDetected = true;
                    fail.TdrDetected = false;
                    fail.FailureReason = "CUDA PTX deterministic math checksum mismatch (expected 0xFE9FB4C0A4492E12, got 0x75DED075117B534C).";
                    fail.Metrics = _simHw.ComputeMetricsForCurrentState();
                    return fail;
                }
                return _inner.RunCombinedStress(hw, durationMs, baselineThroughputPerMhz, captureReferenceHash, stopRequested);
            }

            public GpuStressRunResult RunTransientCliffGate(IGpuHardwareBackend hw, int pulseCount, double baselineThroughputPerMhz, Func<bool> stopRequested)
            {
                return _inner.RunTransientCliffGate(hw, pulseCount, baselineThroughputPerMhz, stopRequested);
            }

            public GpuStressRunResult RunVramBandwidthCheck(IGpuHardwareBackend hw, int passes, bool captureReferenceHash, Func<bool> stopRequested)
            {
                return _inner.RunVramBandwidthCheck(hw, passes, captureReferenceHash, stopRequested);
            }

            public void Dispose() { }
        }

        private static void InvokeControlClick(Control ctrl)
        {
            if (ctrl == null) return;
            System.Reflection.MethodInfo mi = typeof(Control).GetMethod(
                "OnClick",
                System.Reflection.BindingFlags.Instance | System.Reflection.BindingFlags.NonPublic);
            if (mi != null)
            {
                mi.Invoke(ctrl, new object[] { EventArgs.Empty });
            }
        }
    }
}
