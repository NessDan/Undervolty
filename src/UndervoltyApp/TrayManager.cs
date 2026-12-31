using System;
using System.Collections.Generic;
using System.Drawing;
using System.Globalization;
using System.IO;
using System.Threading;
using System.Windows.Forms;

namespace Undervolty.App
{
    public sealed class TrayManager : ApplicationContext
    {
        private readonly string _repoRoot;
        private readonly string _stateDirOverride;
        private readonly Control _uiMarshaler;
        private MainForm _mainForm;
        private AppSnapshot _latestSnapshot;
        private UiPreferences _uiPrefs;

        private readonly NotifyIcon _notifyIcon;
        private readonly ContextMenuStrip _menu;
        private readonly UndervoltyDarkMenuRenderer _menuRenderer;
        private readonly Font _menuFont;
        private readonly Font _menuBoldFont;

        private ToolStripMenuItem _hdrCpuItem;
        private ToolStripMenuItem _hdrCoItem;
        private ToolStripMenuItem _openItem;
        private ToolStripMenuItem _safetyMenu;
        private ToolStripMenuItem _switchProfileMenu;
        private ToolStripMenuItem _switchGpuProfileMenu;
        private string _lastAppliedTrayGpuProfileId;
        private ToolStripMenuItem[] _marginItems;
        private ToolStripMenuItem _pauseStockItem;
        private ToolStripMenuItem _startupToggleItem;
        private ToolStripMenuItem _windowBehaviorMenu;
        private ToolStripMenuItem _prefMinimizeToTrayItem;
        private ToolStripMenuItem _prefCloseAskItem;
        private ToolStripMenuItem _prefCloseExitResetItem;
        private ToolStripMenuItem _prefCloseExitKeepItem;
        private ToolStripMenuItem _prefCloseMinimizeItem;
        private ToolStripMenuItem _webItem;
        private ToolStripMenuItem _resetWindowsItem;
        private ToolStripMenuItem _exitItem;

        private Icon _currentTrayIcon;
        private TrayHealthState _lastIconState;
        private bool _hasIconState;

        public bool IsExitItemEnabled
        {
            get { return _exitItem != null && _exitItem.Enabled; }
        }

        public Color ExitItemForeColor
        {
            get { return _exitItem != null ? _exitItem.ForeColor : Color.Empty; }
        }

        public string ExitItemText
        {
            get { return _exitItem != null ? _exitItem.Text : string.Empty; }
        }

        public bool IsStartupToggleEnabled
        {
            get { return _startupToggleItem != null && _startupToggleItem.Enabled; }
        }

        public string StartupToggleText
        {
            get { return _startupToggleItem != null ? _startupToggleItem.Text : string.Empty; }
        }

        public bool IsResetWindowsItemEnabled
        {
            get { return _resetWindowsItem != null && _resetWindowsItem.Enabled; }
        }

        public string WindowBehaviorMenuTitle
        {
            get { return _windowBehaviorMenu != null ? _windowBehaviorMenu.Text : string.Empty; }
        }

        public int GpuProfileMenuItemCount
        {
            get { return _switchGpuProfileMenu != null ? _switchGpuProfileMenu.DropDownItems.Count : 0; }
        }

        public string[] GpuProfileMenuItemTexts
        {
            get
            {
                if (_switchGpuProfileMenu == null) return new string[0];
                List<string> list = new List<string>();
                for (int i = 0; i < _switchGpuProfileMenu.DropDownItems.Count; i++)
                {
                    ToolStripMenuItem mi = _switchGpuProfileMenu.DropDownItems[i] as ToolStripMenuItem;
                    if (mi != null) list.Add(mi.Text);
                }
                return list.ToArray();
            }
        }

        public string[] WindowBehaviorItemTexts
        {
            get
            {
                if (_windowBehaviorMenu == null) return new string[0];
                System.Collections.Generic.List<string> list = new System.Collections.Generic.List<string>();
                for (int i = 0; i < _windowBehaviorMenu.DropDownItems.Count; i++)
                {
                    ToolStripMenuItem mi = _windowBehaviorMenu.DropDownItems[i] as ToolStripMenuItem;
                    if (mi != null) list.Add(mi.Text);
                }
                return list.ToArray();
            }
        }

        public bool PrefMinimizeToTrayChecked
        {
            get { return _prefMinimizeToTrayItem != null && _prefMinimizeToTrayItem.Checked; }
        }

        public string PrefCloseActionChecked
        {
            get
            {
                if (_prefCloseExitResetItem != null && _prefCloseExitResetItem.Checked) return UiPreferences.CloseActionExitResetCo;
                if (_prefCloseExitKeepItem != null && _prefCloseExitKeepItem.Checked) return UiPreferences.CloseActionExitKeepCo;
                if (_prefCloseMinimizeItem != null && _prefCloseMinimizeItem.Checked) return UiPreferences.CloseActionMinimizeToTray;
                return UiPreferences.CloseActionAsk;
            }
        }

        public TrayManager(string repoRoot, string stateDirOverride, bool startHiddenInTray)
            : this(repoRoot, stateDirOverride, startHiddenInTray, true, -1)
        {
        }

        public TrayManager(string repoRoot, string stateDirOverride, bool startHiddenInTray, bool showTrayIcon)
            : this(repoRoot, stateDirOverride, startHiddenInTray, showTrayIcon, -1)
        {
        }

        public TrayManager(string repoRoot, string stateDirOverride, bool startHiddenInTray, bool showTrayIcon, int initialTab)
        {
            _repoRoot = repoRoot;
            _stateDirOverride = stateDirOverride;
            _uiPrefs = new UiPreferences();
            _uiMarshaler = new Control();
            _uiMarshaler.CreateControl();

            _menuFont = DarkTheme.CreateFont(12f, FontStyle.Regular);
            _menuBoldFont = DarkTheme.CreateFont(12f, FontStyle.Bold);
            _menuRenderer = new UndervoltyDarkMenuRenderer();

            _menu = new ContextMenuStrip();
            _menu.Renderer = _menuRenderer;
            _menu.ShowImageMargin = true;
            _menu.Font = _menuFont;
            _menu.BackColor = DarkTheme.BgCard;
            _menu.ForeColor = DarkTheme.TextPrimary;
            _menu.Opening += delegate
            {
                RefreshSnapshotLightweight();
                SyncMenuFromSnapshot(_latestSnapshot);
                UpdateTrayIcon(_latestSnapshot);
            };

            BuildTrayMenu();

            _notifyIcon = new NotifyIcon();
            _notifyIcon.ContextMenuStrip = _menu;
            _notifyIcon.Visible = showTrayIcon;
            _notifyIcon.MouseClick += delegate(object sender, MouseEventArgs e)
            {
                if (e.Button == MouseButtons.Left)
                {
                    OpenMainWindow();
                }
            };
            _notifyIcon.DoubleClick += delegate { OpenMainWindow(); };
            _notifyIcon.BalloonTipClicked += delegate { OpenMainWindow(); };

            RefreshSnapshotLightweight();
            SyncMenuFromSnapshot(_latestSnapshot);
            UpdateTrayIcon(_latestSnapshot);

            if (startHiddenInTray)
            {
                if (showTrayIcon)
                {
                    RunTrayStartupChecks();
                    NativeMethods.TrimWorkingSet();
                }
            }
            else
            {
                OpenMainWindowToTab(initialTab);
                EnsureMainForm().BeginInvoke((Action)delegate { EnsureMainForm().ShowCrashDialogIfNeeded(false); });
            }
        }

        private MainForm EnsureMainForm()
        {
            if (_mainForm == null || _mainForm.IsDisposed)
            {
                _mainForm = new MainForm(_repoRoot, _stateDirOverride, false, true);
                _mainForm.SnapshotRefreshed += OnSnapshotRefreshed;
                _mainForm.UiPreferencesChanged += OnMainFormUiPreferencesChanged;
                _mainForm.FormClosed += OnMainFormClosed;
            }
            return _mainForm;
        }

        private void OnMainFormUiPreferencesChanged(object sender, UiPreferences prefs)
        {
            _uiPrefs = prefs ?? new UiPreferences();
            SyncWindowBehaviorMenu();
        }

        private void RefreshSnapshotLightweight()
        {
            if (_mainForm != null && !_mainForm.IsDisposed && _mainForm.Visible)
            {
                _mainForm.RefreshData(false);
                _latestSnapshot = _mainForm.CurrentSnapshot;
            }
            else
            {
                _latestSnapshot = StateService.LoadSnapshot(_repoRoot, _stateDirOverride, false);
            }
        }

        private void BuildTrayMenu()
        {
            _hdrCpuItem = new ToolStripMenuItem("Undervolty AM5");
            _hdrCpuItem.Enabled = false;
            _hdrCpuItem.Font = _menuBoldFont;
            _hdrCpuItem.ForeColor = DarkTheme.AccentCyan;

            _hdrCoItem = new ToolStripMenuItem("Active CO: Loading...");
            _hdrCoItem.Enabled = false;
            _hdrCoItem.ForeColor = DarkTheme.TextSecondary;

            _openItem = new ToolStripMenuItem("Open Undervolty");
            _openItem.Font = _menuBoldFont;
            _openItem.ForeColor = DarkTheme.TextPrimary;
            _openItem.Click += delegate { OpenMainWindow(); };

            _safetyMenu = new ToolStripMenuItem("Safety Margin Dial");
            _safetyMenu.ForeColor = DarkTheme.TextPrimary;

            int[] margins = new int[] { 0, 1, 2, 3, 5 };
            string[] labels = new string[] { "+0 Exact (Discovered)", "+1 Safer", "+2 Safer (Recommended)", "+3 Extra Safe", "+5 Conservative" };
            _marginItems = new ToolStripMenuItem[margins.Length];
            for (int i = 0; i < margins.Length; i++)
            {
                int val = margins[i];
                ToolStripMenuItem mi = new ToolStripMenuItem(labels[i]);
                mi.ForeColor = DarkTheme.TextPrimary;
                mi.Click += delegate { ApplySafetyMarginQuick(val); };
                _marginItems[i] = mi;
                _safetyMenu.DropDownItems.Add(mi);
            }
            _safetyMenu.DropDownItems.Add(new ToolStripSeparator());

            _pauseStockItem = new ToolStripMenuItem("Pause at Stock CO = 0");
            _pauseStockItem.ForeColor = DarkTheme.AccentAmber;
            _pauseStockItem.Click += delegate { PauseAtStockQuick(); };
            _safetyMenu.DropDownItems.Add(_pauseStockItem);

            _switchProfileMenu = new ToolStripMenuItem("Switch Saved Profile");
            _switchProfileMenu.ForeColor = DarkTheme.TextPrimary;

            _switchGpuProfileMenu = new ToolStripMenuItem("Switch GPU Profile");
            _switchGpuProfileMenu.ForeColor = DarkTheme.TextPrimary;

            _startupToggleItem = new ToolStripMenuItem("Startup Auto-Apply");
            _startupToggleItem.ForeColor = DarkTheme.TextPrimary;
            _startupToggleItem.Click += delegate { ToggleStartupQuick(); };

            _windowBehaviorMenu = new ToolStripMenuItem("Window && Close Behavior");
            _windowBehaviorMenu.ForeColor = DarkTheme.TextPrimary;

            _prefMinimizeToTrayItem = new ToolStripMenuItem("Minimize [_] to System Tray");
            _prefMinimizeToTrayItem.ForeColor = DarkTheme.TextPrimary;
            _prefMinimizeToTrayItem.Click += delegate
            {
                if (_uiPrefs == null) _uiPrefs = new UiPreferences();
                _uiPrefs.MinimizeToTray = !_uiPrefs.MinimizeToTray;
                SaveAndSyncUiPreferences();
            };

            _prefCloseAskItem = new ToolStripMenuItem("Close [X]: Ask Every Time (Default)");
            _prefCloseAskItem.ForeColor = DarkTheme.TextPrimary;
            _prefCloseAskItem.Click += delegate
            {
                SetCloseActionPreference(UiPreferences.CloseActionAsk);
            };

            _prefCloseExitResetItem = new ToolStripMenuItem("Close [X]: Exit && Reset CPU to Stock (CO = 0)");
            _prefCloseExitResetItem.ForeColor = DarkTheme.AccentAmber;
            _prefCloseExitResetItem.Click += delegate
            {
                SetCloseActionPreference(UiPreferences.CloseActionExitResetCo);
            };

            _prefCloseExitKeepItem = new ToolStripMenuItem("Close [X]: Exit && Keep CO Active in Silicon");
            _prefCloseExitKeepItem.ForeColor = DarkTheme.TextPrimary;
            _prefCloseExitKeepItem.Click += delegate
            {
                SetCloseActionPreference(UiPreferences.CloseActionExitKeepCo);
            };

            _prefCloseMinimizeItem = new ToolStripMenuItem("Close [X]: Minimize to System Tray");
            _prefCloseMinimizeItem.ForeColor = DarkTheme.TextPrimary;
            _prefCloseMinimizeItem.Click += delegate
            {
                SetCloseActionPreference(UiPreferences.CloseActionMinimizeToTray);
            };

            _windowBehaviorMenu.DropDownItems.Add(_prefMinimizeToTrayItem);
            _windowBehaviorMenu.DropDownItems.Add(new ToolStripSeparator());
            _windowBehaviorMenu.DropDownItems.Add(_prefCloseAskItem);
            _windowBehaviorMenu.DropDownItems.Add(_prefCloseExitResetItem);
            _windowBehaviorMenu.DropDownItems.Add(_prefCloseExitKeepItem);
            _windowBehaviorMenu.DropDownItems.Add(_prefCloseMinimizeItem);

            _webItem = new ToolStripMenuItem("Open Web Charts && LAN QR");
            _webItem.ForeColor = DarkTheme.TextPrimary;
            _webItem.Click += delegate { StateService.OpenWebChartsInBrowser(_repoRoot, 8484); };

            _resetWindowsItem = new ToolStripMenuItem("Reset Windows && Remove Startup...");
            _resetWindowsItem.ForeColor = DarkTheme.AccentAmber;
            _resetWindowsItem.Click += delegate { ResetWindowsFromTray(); };

            _exitItem = new ToolStripMenuItem("Exit Undervolty");
            _exitItem.ForeColor = DarkTheme.TextPrimary;
            _exitItem.Click += delegate { OnExitTrayClicked(); };

            _menu.Items.Add(_hdrCpuItem);
            _menu.Items.Add(_hdrCoItem);
            _menu.Items.Add(new ToolStripSeparator());
            _menu.Items.Add(_openItem);
            _menu.Items.Add(_safetyMenu);
            _menu.Items.Add(_switchProfileMenu);
            _menu.Items.Add(_switchGpuProfileMenu);
            _menu.Items.Add(_startupToggleItem);
            _menu.Items.Add(_windowBehaviorMenu);
            _menu.Items.Add(_webItem);
            _menu.Items.Add(new ToolStripSeparator());
            _menu.Items.Add(_resetWindowsItem);
            _menu.Items.Add(_exitItem);
        }

        private string ResolveStateDirForPrefs()
        {
            if (_latestSnapshot != null && !string.IsNullOrEmpty(_latestSnapshot.StateDir))
            {
                return _latestSnapshot.StateDir;
            }
            return _stateDirOverride ?? string.Empty;
        }

        private void SetCloseActionPreference(string action)
        {
            if (_uiPrefs == null) _uiPrefs = new UiPreferences();
            _uiPrefs.CloseAction = StateService.NormalizeCloseAction(action);
            SaveAndSyncUiPreferences();
        }

        private void SaveAndSyncUiPreferences()
        {
            string stateDir = ResolveStateDirForPrefs();
            if (!string.IsNullOrEmpty(stateDir))
            {
                try
                {
                    _uiPrefs = StateService.SaveUiPreferences(stateDir, _uiPrefs);
                }
                catch
                {
                }
            }
            SyncWindowBehaviorMenu();
            if (_mainForm != null && !_mainForm.IsDisposed)
            {
                _mainForm.ReloadUiPreferences();
            }
        }

        private void SyncWindowBehaviorMenu()
        {
            if (_uiPrefs == null) _uiPrefs = new UiPreferences();
            string act = StateService.NormalizeCloseAction(_uiPrefs.CloseAction);
            if (_prefMinimizeToTrayItem != null) _prefMinimizeToTrayItem.Checked = _uiPrefs.MinimizeToTray;
            if (_prefCloseAskItem != null) _prefCloseAskItem.Checked = string.Equals(act, UiPreferences.CloseActionAsk, StringComparison.OrdinalIgnoreCase);
            if (_prefCloseExitResetItem != null) _prefCloseExitResetItem.Checked = string.Equals(act, UiPreferences.CloseActionExitResetCo, StringComparison.OrdinalIgnoreCase);
            if (_prefCloseExitKeepItem != null) _prefCloseExitKeepItem.Checked = string.Equals(act, UiPreferences.CloseActionExitKeepCo, StringComparison.OrdinalIgnoreCase);
            if (_prefCloseMinimizeItem != null) _prefCloseMinimizeItem.Checked = string.Equals(act, UiPreferences.CloseActionMinimizeToTray, StringComparison.OrdinalIgnoreCase);
        }

        private void OnExitTrayClicked()
        {
            RefreshSnapshotLightweight();
            if (_latestSnapshot != null && _latestSnapshot.IsRunActive)
            {
                DialogResult choice = MessageBox.Show(
                    "A Curve Optimizer stress test is currently running.\n\n" +
                    "• Click YES to STOP & PAUSE the stress test (resets CO = 0 and disables auto-resume on reboot) before exiting.\n" +
                    "• Click NO to exit the tray icon only and let the tuning run continue.\n" +
                    "• Click CANCEL to stay open.",
                    "Undervolty — Tuning Run Active",
                    MessageBoxButtons.YesNoCancel,
                    MessageBoxIcon.Question);
                if (choice == DialogResult.Cancel)
                {
                    return;
                }
                if (choice == DialogResult.Yes)
                {
                    try
                    {
                        StateService.RequestGracefulStop(_latestSnapshot.StateDir);
                        Thread.Sleep(250);
                    }
                    catch
                    {
                    }
                }
            }
            else
            {
                string stateDir = ResolveStateDirForPrefs();
                _uiPrefs = StateService.LoadUiPreferences(stateDir);
                SyncWindowBehaviorMenu();

                string action = StateService.NormalizeCloseAction(_uiPrefs.CloseAction);
                bool hasCompletedTune = _latestSnapshot != null && _latestSnapshot.State != null && _latestSnapshot.State.HasState &&
                    string.Equals(_latestSnapshot.State.Status, "COMPLETED", StringComparison.OrdinalIgnoreCase);
                bool hasBootAutoApply = _latestSnapshot != null && _latestSnapshot.StartupAutoApplyEffective;

                if (string.Equals(action, UiPreferences.CloseActionAsk, StringComparison.OrdinalIgnoreCase) ||
                    string.Equals(action, UiPreferences.CloseActionMinimizeToTray, StringComparison.OrdinalIgnoreCase))
                {
                    if (hasCompletedTune || hasBootAutoApply)
                    {
                        bool hasVisibleForm = (_mainForm != null && !_mainForm.IsDisposed && _mainForm.Visible);
                        using (CloseUndervoltyDialog dlg = new CloseUndervoltyDialog(_latestSnapshot, !hasVisibleForm))
                        {
                            dlg.ShowDialog(hasVisibleForm ? (IWin32Window)_mainForm : null);
                            if (dlg.Choice == CloseDialogChoice.Cancel)
                            {
                                return;
                            }
                            string chosenAction = CloseUndervoltyDialog.ChoiceToActionString(dlg.Choice);
                            if (dlg.RememberChoice && !string.IsNullOrEmpty(stateDir))
                            {
                                _uiPrefs.CloseAction = chosenAction;
                                SaveAndSyncUiPreferences();
                            }
                            if (dlg.Choice == CloseDialogChoice.MinimizeToTray)
                            {
                                if (hasVisibleForm)
                                {
                                    _mainForm.HideToSystemTray();
                                }
                                return;
                            }
                            action = chosenAction;
                        }
                    }
                    else
                    {
                        action = UiPreferences.CloseActionExitKeepCo;
                    }
                }

                if (string.Equals(action, UiPreferences.CloseActionExitResetCo, StringComparison.OrdinalIgnoreCase))
                {
                    string err;
                    bool ok = StateService.LaunchStockResetForExit(_repoRoot, _latestSnapshot, out err);
                    if (!ok)
                    {
                        bool wasCancelled = StateService.IsUserCancelledError(err);
                        try
                        {
                            _notifyIcon.ShowBalloonTip(
                                4500,
                                wasCancelled ? "Undervolty — Exit Cancelled" : "Undervolty — Stock Reset Failed",
                                wasCancelled
                                    ? "Reset to Stock CO = 0 was cancelled; Undervolty stayed active."
                                    : ("Reset to Stock CO = 0 failed: " + (string.IsNullOrEmpty(err) ? "Unknown error." : err)),
                                wasCancelled ? ToolTipIcon.Warning : ToolTipIcon.Error);
                        }
                        catch
                        {
                        }
                        return;
                    }
                }
            }

            if (_mainForm != null && !_mainForm.IsDisposed)
            {
                _mainForm.ForceExit();
            }
            ExitThread();
        }

        private void ResetWindowsFromTray()
        {
            if (_mainForm != null && !_mainForm.IsDisposed && _mainForm.Visible)
            {
                _mainForm.BringToFrontAndFocus();
                _mainForm.PromptAndResetWindowsDefaults();
                return;
            }

            RefreshSnapshotLightweight();
            DialogResult confirm = MessageBox.Show(
                "Revert all Undervolty Windows & startup changes back to stock defaults?\n\n" +
                "This will:\n" +
                "  • Stop any active tuning run and reset live CPU Curve Optimizer to CO = 0\n" +
                "  • Remove Undervolty from Windows Startup (Tray & Boot Auto-Apply)\n" +
                "  • Remove crash-recovery tasks (Undervolty-Resume & Undervolty-UI) and legacy AutoLogon\n" +
                "  • Restore original Windows power, sleep, and Windows Update settings\n\n" +
                "(Your saved profiles and tuning reports are kept safely unless you uninstall Undervolty.)",
                "Undervolty — Reset Windows & Remove Startup",
                MessageBoxButtons.YesNo,
                MessageBoxIcon.Warning);
            if (confirm != DialogResult.Yes)
            {
                return;
            }

            string stateDir = _latestSnapshot != null ? _latestSnapshot.StateDir : string.Empty;
            ThreadPool.QueueUserWorkItem(delegate
            {
                string err;
                bool ok = StateService.LaunchElevatedResetWindowsDefaults(_repoRoot, stateDir, out err);
                try
                {
                    if (!_uiMarshaler.IsDisposed && _uiMarshaler.IsHandleCreated)
                    {
                        _uiMarshaler.BeginInvoke((Action)delegate
                        {
                            RefreshSnapshotLightweight();
                            SyncMenuFromSnapshot(_latestSnapshot);
                            UpdateTrayIcon(_latestSnapshot);
                            try
                            {
                                _notifyIcon.ShowBalloonTip(
                                    5500,
                                    ok ? "Undervolty — Windows Defaults Restored" : "Undervolty — Reset Incomplete",
                                    ok
                                        ? "CO reset to 0 and all Undervolty startup & auto-resume tasks removed."
                                        : (string.IsNullOrEmpty(err) ? "Reset did not complete." : err),
                                    ok ? ToolTipIcon.Info : ToolTipIcon.Warning);
                            }
                            catch
                            {
                            }
                        });
                    }
                }
                catch
                {
                }
            });
        }

        private void ApplySafetyMarginQuick(int margin)
        {
            if (_mainForm != null && !_mainForm.IsDisposed)
            {
                _mainForm.ApplySafetyMarginFromTray(margin);
                return;
            }
            string args = string.Format(CultureInfo.InvariantCulture, "-SetSafetyMargin {0} -ReArmBoot", StateService.ClampSafetyMargin(margin));
            RunQuickElevated(args);
        }

        private void PauseAtStockQuick()
        {
            if (_mainForm != null && !_mainForm.IsDisposed)
            {
                _mainForm.PauseAtStockFromTray();
                return;
            }
            RunQuickElevated("-PauseAtStockNow");
        }

        private void ToggleStartupQuick()
        {
            if (_mainForm != null && !_mainForm.IsDisposed)
            {
                _mainForm.ToggleStartupAutoApply();
                return;
            }
            RefreshSnapshotLightweight();
            if (_latestSnapshot != null && _latestSnapshot.StartupAutoApplyEffective)
            {
                RunQuickElevated(
                    "-Uninstall -RemoveTrayStartup",
                    delegate { StateService.UnregisterUserTrayStartup(); });
            }
            else
            {
                string exePath = StateService.ResolveExePath(_repoRoot);
                string sid = StateService.GetCurrentUserSid();
                string sidArg = string.IsNullOrEmpty(sid) ? string.Empty : string.Format(" -OwnerUserSid \"{0}\"", sid);
                RunQuickElevated(
                    "-Install" + sidArg + " -RegisterTrayStartup -ApplyImmediately",
                    delegate { StateService.RegisterUserTrayStartup(_repoRoot, exePath); });
            }
        }

        private void RunQuickElevated(string args)
        {
            RunQuickElevated(args, null);
        }

        private void RunQuickElevated(string args, Action onElevatedSuccess)
        {
            ThreadPool.QueueUserWorkItem(delegate
            {
                string err;
                bool ok = StateService.LaunchElevatedBootOverclock(_repoRoot, args, true, out err);
                if (ok && onElevatedSuccess != null)
                {
                    try { onElevatedSuccess(); } catch { }
                }
                try
                {
                    if (!_uiMarshaler.IsDisposed && _uiMarshaler.IsHandleCreated)
                    {
                        _uiMarshaler.BeginInvoke((Action)delegate
                        {
                            RefreshSnapshotLightweight();
                            SyncMenuFromSnapshot(_latestSnapshot);
                            UpdateTrayIcon(_latestSnapshot);
                        });
                    }
                }
                catch
                {
                }
            });
        }

        private void RunTrayStartupChecks()
        {
            AppSnapshot snap = _latestSnapshot;
            if (snap == null) return;

            bool cpuUpgradeActive = (StateService.IsCpuMismatchWithSavedState(snap) || snap.IsCpuUpgradePending) && !snap.IsRunActive;
            if (cpuUpgradeActive)
            {
                UiPreferences trayPrefs = StateService.LoadUiPreferences(snap.StateDir);
                string liveCpuKey = StateService.ComputeCpuOnboardingKey(snap.LiveCpu);
                bool dismissedForNewCpu = trayPrefs != null &&
                    trayPrefs.OnboardingDismissed &&
                    !string.IsNullOrEmpty(trayPrefs.OnboardingDismissedCpuKey) &&
                    !string.IsNullOrEmpty(liveCpuKey) &&
                    string.Equals(trayPrefs.OnboardingDismissedCpuKey, liveCpuKey, StringComparison.OrdinalIgnoreCase);
                if (!dismissedForNewCpu)
                {
                    try
                    {
                        string shortNewCpu = (snap.LiveCpu != null && !string.IsNullOrEmpty(snap.LiveCpu.CpuName))
                            ? snap.LiveCpu.CpuName.Replace("AMD ", string.Empty).Replace(" Processor", string.Empty)
                            : "New AM5 CPU";
                        _notifyIcon.ShowBalloonTip(
                            8000,
                            "Undervolty — New CPU Detected",
                            string.Format(
                                CultureInfo.InvariantCulture,
                                "{0} detected! Previous CPU tune paused safely at CO = 0. Guided Setup opened for your new processor.",
                                shortNewCpu),
                            ToolTipIcon.Info);
                    }
                    catch
                    {
                    }
                    OpenMainWindow();
                    return;
                }
            }

            if (StateService.ShouldAutoShowCrashDialog(snap))
            {
                try
                {
                    _notifyIcon.ShowBalloonTip(
                        8000,
                        "Undervolty Post-Crash Protection",
                        "Previous boot crashed while CO was active. Holding safely at stock CO=0 until you choose a recovery action.",
                        ToolTipIcon.Warning);
                }
                catch
                {
                }
                EnsureMainForm().ShowCrashDialogIfNeeded(true);
                return;
            }

            if (StateService.ShouldOpenFinishedRunOnTrayBoot(snap.StateDir, snap.State))
            {
                OpenMainWindow();
            }
        }

        public void OpenMainWindow()
        {
            OpenMainWindowToTab(-1);
        }

        public void OpenMainWindowToTab(int tabIndex)
        {
            if (_uiMarshaler.IsDisposed) return;
            if (_uiMarshaler.InvokeRequired)
            {
                _uiMarshaler.BeginInvoke((Action)delegate { OpenMainWindowToTab(tabIndex); });
                return;
            }
            MainForm form = EnsureMainForm();
            if (tabIndex >= 0 && tabIndex <= 4)
            {
                form.SelectTab(tabIndex);
            }
            form.BringToFrontAndFocus();
        }

        private void SwitchSavedProfileQuick(string profileId, string profileName)
        {
            AppSnapshot snap = _latestSnapshot ?? StateService.LoadSnapshot(_repoRoot, _stateDirOverride, false);
            string stateDir = snap.StateDir;
            string profilesDir = snap.ProfilesDir;
            CpuIdentity liveCpu = snap.LiveCpu;

            ThreadPool.QueueUserWorkItem(delegate
            {
                string err;
                bool loaded = StateService.ActivateSavedProfile(_repoRoot, stateDir, profilesDir, profileId, 0, false, liveCpu, true, out err);
                bool applied = false;
                string uacErr = string.Empty;
                if (loaded)
                {
                    UndervoltyState loadedSt = StateService.LoadStateFile(System.IO.Path.Combine(stateDir, "state.json"));
                    int effectiveMargin = StateService.ClampSafetyMargin(loadedSt.UserSafetyAddCo);
                    string bootArgs = string.Format(CultureInfo.InvariantCulture, "-SetSafetyMargin {0} -ReArmBoot", effectiveMargin);
                    applied = StateService.LaunchElevatedBootOverclock(_repoRoot, bootArgs, true, out uacErr);
                }

                try
                {
                    if (!_uiMarshaler.IsDisposed && _uiMarshaler.IsHandleCreated)
                    {
                        _uiMarshaler.BeginInvoke((Action)delegate
                        {
                            if (_mainForm != null && !_mainForm.IsDisposed)
                            {
                                _mainForm.RefreshData(true);
                                _latestSnapshot = _mainForm.CurrentSnapshot;
                            }
                            else
                            {
                                RefreshSnapshotLightweight();
                            }
                            SyncMenuFromSnapshot(_latestSnapshot);
                            UpdateTrayIcon(_latestSnapshot);

                            try
                            {
                                if (loaded && applied)
                                {
                                    _notifyIcon.ShowBalloonTip(
                                        4500,
                                        "Undervolty Profile Switched",
                                        string.Format(CultureInfo.InvariantCulture, "Activated and applied '{0}' to Ryzen SMU & Startup Guard.", profileName),
                                        ToolTipIcon.Info);
                                }
                                else if (loaded)
                                {
                                    _notifyIcon.ShowBalloonTip(
                                        5000,
                                        "Undervolty Profile Loaded",
                                        string.Format(CultureInfo.InvariantCulture, "Loaded '{0}' into state & reports (hardware apply skipped: {1}).", profileName, string.IsNullOrEmpty(uacErr) ? "cancelled" : uacErr),
                                        ToolTipIcon.Info);
                                }
                                else
                                {
                                    _notifyIcon.ShowBalloonTip(
                                        5500,
                                        "Undervolty Profile Switch Blocked",
                                        string.IsNullOrEmpty(err) ? "Could not activate profile." : err,
                                        ToolTipIcon.Warning);
                                }
                            }
                            catch
                            {
                            }
                        });
                    }
                }
                catch
                {
                }
            });
        }

        private void RebuildSwitchProfileSubmenu(AppSnapshot snap)
        {
            if (_switchProfileMenu == null) return;
            while (_switchProfileMenu.DropDownItems.Count > 0)
            {
                ToolStripItem old = _switchProfileMenu.DropDownItems[0];
                _switchProfileMenu.DropDownItems.RemoveAt(0);
                old.Dispose();
            }

            int added = 0;
            if (snap != null && snap.SavedProfiles != null)
            {
                for (int i = 0; i < snap.SavedProfiles.Count && added < 15; i++)
                {
                    SavedProfileEntry p = snap.SavedProfiles[i];
                    if (!p.MatchesLiveCpu) continue;

                    string displayName = p.Name ?? p.Id;
                    if (displayName.Length > 32) displayName = displayName.Substring(0, 29) + "...";
                    string label = string.Format(
                        CultureInfo.InvariantCulture,
                        "{0}  ({1:F1} CO, {2:F1} MHz)",
                        displayName.Replace("&", "&&"),
                        p.AvgCo,
                        p.BclkMhz);

                    string capturedId = p.Id;
                    string capturedName = p.Name ?? p.Id;
                    ToolStripMenuItem item = new ToolStripMenuItem(label);
                    item.ForeColor = p.IsActiveMatch ? DarkTheme.AccentGreen : DarkTheme.TextPrimary;
                    item.Checked = p.IsActiveMatch;
                    item.Click += delegate { SwitchSavedProfileQuick(capturedId, capturedName); };
                    _switchProfileMenu.DropDownItems.Add(item);
                    added++;
                }
            }

            if (added == 0)
            {
                ToolStripMenuItem emptyItem = new ToolStripMenuItem("No saved profiles for this CPU yet");
                emptyItem.Enabled = false;
                emptyItem.ForeColor = DarkTheme.TextMuted;
                _switchProfileMenu.DropDownItems.Add(emptyItem);
            }

            _switchProfileMenu.DropDownItems.Add(new ToolStripSeparator());
            ToolStripMenuItem manageItem = new ToolStripMenuItem("Manage Profiles && Cloud...");
            manageItem.ForeColor = DarkTheme.AccentCyan;
            manageItem.Click += delegate { OpenMainWindowToTab(2); };
            _switchProfileMenu.DropDownItems.Add(manageItem);
        }

        private void RebuildSwitchGpuProfileSubmenu(AppSnapshot snap)
        {
            if (_switchGpuProfileMenu == null) return;
            while (_switchGpuProfileMenu.DropDownItems.Count > 0)
            {
                ToolStripItem old = _switchGpuProfileMenu.DropDownItems[0];
                _switchGpuProfileMenu.DropDownItems.RemoveAt(0);
                old.Dispose();
            }

            string dataRoot = StateService.ResolveDataRoot(_repoRoot);
            string stateDir = (snap != null && !string.IsNullOrEmpty(snap.StateDir))
                ? snap.StateDir
                : (!string.IsNullOrEmpty(_stateDirOverride) ? _stateDirOverride : Path.Combine(dataRoot, "state"));
            string profilesDir = (snap != null && !string.IsNullOrEmpty(snap.ProfilesDir))
                ? snap.ProfilesDir
                : Path.Combine(dataRoot, "profiles");

            List<GpuProfileEntry> gpuProfiles = GpuStateService.ListGpuProfiles(profilesDir);
            GpuBootAutoApplyMeta gpuBoot = GpuStateService.LoadGpuBootMeta(stateDir);
            GpuDiscoveryState gpuDisc = GpuStateService.LoadDiscoveryState(stateDir);
            GpuSmartSwitcherConfig smartCfg = GpuSmartSwitcherService.LoadConfig(stateDir);
            GpuSmartSwitcherStatus smartSt = GpuSmartSwitcherService.LoadStatus(stateDir);

            bool smartOn = smartCfg != null && smartCfg.Enabled;
            string smartLabel = smartOn
                ? string.Format(
                    CultureInfo.InvariantCulture,
                    "Smart Auto-Pilot: ON ({0})",
                    (smartSt != null && !string.IsNullOrEmpty(smartSt.ActiveTier)) ? smartSt.ActiveTier : "Active")
                : "Smart Auto-Pilot: Off (Click to Enable)";
            ToolStripMenuItem smartToggleItem = new ToolStripMenuItem(smartLabel);
            smartToggleItem.Checked = smartOn;
            smartToggleItem.ForeColor = smartOn ? DarkTheme.AccentGreen : DarkTheme.AccentCyan;
            bool capturedSmartOn = smartOn;
            smartToggleItem.Click += delegate { ToggleGpuSmartAutoPilotQuick(!capturedSmartOn); };
            _switchGpuProfileMenu.DropDownItems.Add(smartToggleItem);

            ToolStripMenuItem smartRulesItem = new ToolStripMenuItem("Auto-Pilot Rules && Live Status...");
            smartRulesItem.ForeColor = DarkTheme.TextPrimary;
            smartRulesItem.Click += delegate { OpenGpuSmartRulesFromTrayMenu(); };
            _switchGpuProfileMenu.DropDownItems.Add(smartRulesItem);

            _switchGpuProfileMenu.DropDownItems.Add(new ToolStripSeparator());

            string activePathNorm = string.Empty;
            if (gpuDisc != null && !string.IsNullOrEmpty(gpuDisc.ActiveProfilePath))
            {
                try { activePathNorm = Path.GetFullPath(gpuDisc.ActiveProfilePath); } catch { activePathNorm = gpuDisc.ActiveProfilePath; }
            }

            int added = 0;
            for (int i = 0; i < gpuProfiles.Count && added < 15; i++)
            {
                GpuProfileEntry p = gpuProfiles[i];
                string dispName = !string.IsNullOrEmpty(p.Name) ? p.Name : p.Id;
                if (dispName.Length > 26) dispName = dispName.Substring(0, 23) + "...";

                string spec;
                if (p.MaxLockedClockMhz.HasValue && p.MaxLockedClockMhz.Value > 0)
                {
                    spec = string.Format(
                        CultureInfo.InvariantCulture,
                        "{0:+#;-#;0} @ {1} Cap, {2:+#;-#;0} Mem",
                        p.CoreClockOffsetMhz,
                        p.MaxLockedClockMhz.Value,
                        p.MemClockOffsetMhz);
                }
                else
                {
                    spec = string.Format(
                        CultureInfo.InvariantCulture,
                        "{0:+#;-#;0} / {1:+#;-#;0} MHz{2}",
                        p.CoreClockOffsetMhz,
                        p.MemClockOffsetMhz,
                        p.PowerLimitWatts.HasValue ? string.Format(CultureInfo.InvariantCulture, ", {0:F0}W", p.PowerLimitWatts.Value) : string.Empty);
                }

                string label = string.Format(CultureInfo.InvariantCulture, "{0}  ({1})", dispName.Replace("&", "&&"), spec);
                bool isMatch = false;
                if (!string.IsNullOrEmpty(_lastAppliedTrayGpuProfileId))
                {
                    isMatch = string.Equals(_lastAppliedTrayGpuProfileId, p.Id, StringComparison.OrdinalIgnoreCase);
                }
                else if (gpuBoot.Exists && gpuBoot.Enabled && !string.IsNullOrEmpty(gpuBoot.ProfileId))
                {
                    isMatch = string.Equals(gpuBoot.ProfileId, p.Id, StringComparison.OrdinalIgnoreCase);
                }
                else if (!string.IsNullOrEmpty(activePathNorm) && !string.IsNullOrEmpty(p.FilePath))
                {
                    try
                    {
                        isMatch = string.Equals(Path.GetFullPath(p.FilePath), activePathNorm, StringComparison.OrdinalIgnoreCase);
                    }
                    catch
                    {
                        isMatch = string.Equals(p.FilePath, activePathNorm, StringComparison.OrdinalIgnoreCase);
                    }
                }

                GpuProfileEntry captured = p;
                ToolStripMenuItem item = new ToolStripMenuItem(label);
                item.ForeColor = isMatch ? DarkTheme.AccentGreen : DarkTheme.TextPrimary;
                item.Checked = isMatch;
                item.Click += delegate { SwitchGpuProfileQuick(captured); };
                _switchGpuProfileMenu.DropDownItems.Add(item);
                added++;
            }

            if (added == 0)
            {
                ToolStripMenuItem emptyItem = new ToolStripMenuItem("No saved GPU profiles (.uvgpu.json) yet");
                emptyItem.Enabled = false;
                emptyItem.ForeColor = DarkTheme.TextMuted;
                _switchGpuProfileMenu.DropDownItems.Add(emptyItem);
            }

            _switchGpuProfileMenu.DropDownItems.Add(new ToolStripSeparator());

            ToolStripMenuItem stockItem = new ToolStripMenuItem("Reset GPU to Stock (0 / 0)");
            stockItem.ForeColor = DarkTheme.AccentAmber;
            stockItem.Checked = string.Equals(_lastAppliedTrayGpuProfileId, "__STOCK__", StringComparison.Ordinal);
            stockItem.Click += delegate { ResetGpuToStockQuick(); };
            _switchGpuProfileMenu.DropDownItems.Add(stockItem);

            ToolStripMenuItem openGpuItem = new ToolStripMenuItem("Open GPU Undervolt Tab...");
            openGpuItem.ForeColor = DarkTheme.AccentCyan;
            openGpuItem.Click += delegate { OpenMainWindowToTab(4); };
            _switchGpuProfileMenu.DropDownItems.Add(openGpuItem);
        }

        private void OpenGpuSmartRulesFromTrayMenu()
        {
            if (_uiMarshaler.IsDisposed) return;
            if (_uiMarshaler.InvokeRequired)
            {
                _uiMarshaler.BeginInvoke((Action)delegate { OpenGpuSmartRulesFromTrayMenu(); });
                return;
            }
            MainForm form = EnsureMainForm();
            form.SelectTab(4);
            form.BringToFrontAndFocus();
            form.BeginInvoke((Action)delegate { form.OpenGpuSmartRulesFromTray(); });
        }

        private void ToggleGpuSmartAutoPilotQuick(bool enable)
        {
            string stateDir = ResolveStateDirForPrefs();
            if (string.IsNullOrEmpty(stateDir))
            {
                stateDir = Path.Combine(StateService.ResolveDataRoot(_repoRoot), "state");
            }
            string profilesDir = (_latestSnapshot != null && !string.IsNullOrEmpty(_latestSnapshot.ProfilesDir))
                ? _latestSnapshot.ProfilesDir
                : Path.Combine(StateService.ResolveDataRoot(_repoRoot), "profiles");

            string args = enable
                ? string.Format(
                    CultureInfo.InvariantCulture,
                    "--gpu-smart-enable --state-dir \"{0}\" --profiles-dir \"{1}\"",
                    stateDir.TrimEnd('\\', '/'),
                    profilesDir.TrimEnd('\\', '/'))
                : string.Format(
                    CultureInfo.InvariantCulture,
                    "--gpu-smart-disable --state-dir \"{0}\"",
                    stateDir.TrimEnd('\\', '/'));

            ThreadPool.QueueUserWorkItem(delegate
            {
                int exitCode;
                string err;
                bool ok = GpuStateService.LaunchElevatedGpuCommand(_repoRoot, args, true, out exitCode, out err);
                bool done = ok && exitCode == 0;
                try
                {
                    if (!_uiMarshaler.IsDisposed && _uiMarshaler.IsHandleCreated)
                    {
                        _uiMarshaler.BeginInvoke((Action)delegate
                        {
                            if (_mainForm != null && !_mainForm.IsDisposed)
                            {
                                _mainForm.RefreshGpuTabFromTray();
                            }
                            RefreshSnapshotLightweight();
                            SyncMenuFromSnapshot(_latestSnapshot);
                            UpdateTrayIcon(_latestSnapshot);
                            try
                            {
                                _notifyIcon.ShowBalloonTip(
                                    4500,
                                    done
                                        ? (enable ? "Undervolty Smart Auto-Pilot Enabled" : "Undervolty Smart Auto-Pilot Disabled")
                                        : "Undervolty Smart Auto-Pilot Skipped",
                                    done
                                        ? (enable
                                            ? "Dynamic GPU profile switching is active (Quiet / Sweet-Spot / Max FPS with zero UAC popups)."
                                            : "Smart Auto-Pilot stopped; manual GPU profiles are active.")
                                        : (string.IsNullOrEmpty(err) ? "Elevated Smart Auto-Pilot toggle did not complete." : err),
                                    done ? ToolTipIcon.Info : ToolTipIcon.Warning);
                            }
                            catch
                            {
                            }
                        });
                    }
                }
                catch
                {
                }
            });
        }

        private void SwitchGpuProfileQuick(GpuProfileEntry profile)
        {
            if (profile == null) return;
            string stateDir = ResolveStateDirForPrefs();
            if (string.IsNullOrEmpty(stateDir))
            {
                stateDir = Path.Combine(StateService.ResolveDataRoot(_repoRoot), "state");
            }
            bool wasSmartOn = GpuSmartSwitcherService.LoadConfig(stateDir).Enabled;
            string cleanStateDir = stateDir.TrimEnd('\\', '/');
            string cleanName = (profile.Name ?? profile.Id ?? "GPU Profile").Replace("\"", "'");
            string cleanPath = (profile.FilePath ?? string.Empty).Replace("\"", string.Empty);

            string args = string.Format(
                CultureInfo.InvariantCulture,
                "--gpu-apply --core {0} --cap {1} --mem {2} --power {3:F1} --state-dir \"{4}\" --update-boot-if-enabled --goal {5} --name \"{6}\" --profile-path \"{7}\"",
                profile.CoreClockOffsetMhz,
                profile.MaxLockedClockMhz.HasValue ? profile.MaxLockedClockMhz.Value : 0,
                profile.MemClockOffsetMhz,
                profile.PowerLimitWatts.HasValue ? profile.PowerLimitWatts.Value : 0.0,
                cleanStateDir,
                GpuGoalPreset.Normalize(profile.GoalPreset),
                cleanName,
                cleanPath);

            ThreadPool.QueueUserWorkItem(delegate
            {
                int exitCode;
                string err;
                bool ok = GpuStateService.LaunchElevatedGpuCommand(_repoRoot, args, true, out exitCode, out err);
                bool applied = ok && exitCode == 0;
                try
                {
                    if (!_uiMarshaler.IsDisposed && _uiMarshaler.IsHandleCreated)
                    {
                        _uiMarshaler.BeginInvoke((Action)delegate
                        {
                            if (applied)
                            {
                                _lastAppliedTrayGpuProfileId = profile.Id;
                            }
                            if (_mainForm != null && !_mainForm.IsDisposed)
                            {
                                _mainForm.RefreshGpuTabFromTray();
                            }
                            RefreshSnapshotLightweight();
                            SyncMenuFromSnapshot(_latestSnapshot);
                            UpdateTrayIcon(_latestSnapshot);
                            try
                            {
                                _notifyIcon.ShowBalloonTip(
                                    4500,
                                    applied ? "Undervolty GPU Profile Applied" : "Undervolty GPU Switch Skipped",
                                    applied
                                        ? string.Format(
                                            CultureInfo.InvariantCulture,
                                            "Applied '{0}' ({1:+#;-#;0} MHz Core / {2:+#;-#;0} MHz Mem).{3}",
                                            profile.Name ?? profile.Id,
                                            profile.CoreClockOffsetMhz,
                                            profile.MemClockOffsetMhz,
                                            wasSmartOn ? " (Smart Auto-Pilot paused)" : string.Empty)
                                        : (string.IsNullOrEmpty(err) ? "Elevated GPU apply did not complete." : err),
                                    applied ? ToolTipIcon.Info : ToolTipIcon.Warning);
                            }
                            catch
                            {
                            }
                        });
                    }
                }
                catch
                {
                }
            });
        }

        private void ResetGpuToStockQuick()
        {
            string stateDir = ResolveStateDirForPrefs();
            if (string.IsNullOrEmpty(stateDir))
            {
                stateDir = Path.Combine(StateService.ResolveDataRoot(_repoRoot), "state");
            }
            string args = string.Format(
                CultureInfo.InvariantCulture,
                "--gpu-reset --state-dir \"{0}\"",
                stateDir.TrimEnd('\\', '/'));

            ThreadPool.QueueUserWorkItem(delegate
            {
                int exitCode;
                string err;
                bool ok = GpuStateService.LaunchElevatedGpuCommand(_repoRoot, args, true, out exitCode, out err);
                bool done = ok && exitCode == 0;
                try
                {
                    if (!_uiMarshaler.IsDisposed && _uiMarshaler.IsHandleCreated)
                    {
                        _uiMarshaler.BeginInvoke((Action)delegate
                        {
                            if (done)
                            {
                                _lastAppliedTrayGpuProfileId = "__STOCK__";
                            }
                            if (_mainForm != null && !_mainForm.IsDisposed)
                            {
                                _mainForm.RefreshGpuTabFromTray();
                            }
                            RefreshSnapshotLightweight();
                            SyncMenuFromSnapshot(_latestSnapshot);
                            UpdateTrayIcon(_latestSnapshot);
                            try
                            {
                                _notifyIcon.ShowBalloonTip(
                                    4500,
                                    done ? "Undervolty GPU Reset to Stock" : "Undervolty GPU Reset Skipped",
                                    done
                                        ? "GPU restored to factory stock V/F curve, memory clock, and power limit."
                                        : (string.IsNullOrEmpty(err) ? "Elevated GPU reset did not complete." : err),
                                    done ? ToolTipIcon.Info : ToolTipIcon.Warning);
                            }
                            catch
                            {
                            }
                        });
                    }
                }
                catch
                {
                }
            });
        }

        private void OnSnapshotRefreshed(object sender, AppSnapshot snap)
        {
            _latestSnapshot = snap;
            SyncMenuFromSnapshot(snap);
            UpdateTrayIcon(snap);
        }

        private void SyncMenuFromSnapshot(AppSnapshot snap)
        {
            if (snap == null) return;
            bool isCpuMismatch = StateService.IsCpuMismatchWithSavedState(snap);
            string cpu = (!isCpuMismatch && snap.State.HasState) ? snap.State.Hardware.CpuName : snap.LiveCpu.CpuName;
            if (string.IsNullOrEmpty(cpu)) cpu = "AMD Ryzen AM5";
            cpu = cpu.Replace(" Processor", string.Empty);
            if (cpu.Length > 28) cpu = cpu.Substring(0, 28);
            string verTag = StateService.GetAppVersionTag();
            _hdrCpuItem.Text = string.Format(CultureInfo.InvariantCulture, "{0}  •  {1}", verTag, cpu);

            bool isCompleted = !isCpuMismatch && snap.State.HasState && string.Equals(snap.State.Status, "COMPLETED", StringComparison.OrdinalIgnoreCase);
            bool isAborted = !isCpuMismatch && snap.State.HasState && snap.State.Status.StartsWith("ABORTED", StringComparison.OrdinalIgnoreCase);

            if (isCpuMismatch || snap.HealthState == TrayHealthState.CpuChanged)
            {
                _hdrCoItem.Text = "Status: NEW CPU DETECTED (CO=0 Safe)";
            }
            else if (isCompleted && snap.State.Cores.Count > 0)
            {
                double sum = 0.0;
                for (int i = 0; i < snap.State.Cores.Count; i++) sum += snap.State.Cores[i].FinalRecommendedCo;
                double avg = sum / snap.State.Cores.Count;
                _hdrCoItem.Text = string.Format(
                    CultureInfo.InvariantCulture,
                    "Active CO: {0:F1} avg (Safety +{1})  •  {2}",
                    avg,
                    snap.State.UserSafetyAddCo,
                    snap.HealthBadgeText);
            }
            else if (isAborted)
            {
                _hdrCoItem.Text = "Status: " + snap.HealthBadgeText + " (no verified CO)";
            }
            else
            {
                _hdrCoItem.Text = "Status: " + snap.HealthBadgeText;
            }

            int[] margins = new int[] { 0, 1, 2, 3, 5 };
            for (int i = 0; i < margins.Length; i++)
            {
                _marginItems[i].Checked = (isCompleted && snap.State.UserSafetyAddCo == margins[i]);
                _marginItems[i].Enabled = isCompleted;
            }
            _pauseStockItem.Enabled = !isCpuMismatch && snap.State.HasState;
            RebuildSwitchProfileSubmenu(snap);
            RebuildSwitchGpuProfileSubmenu(snap);

            _uiPrefs = StateService.LoadUiPreferences(snap.StateDir);
            SyncWindowBehaviorMenu();

            bool canToggleStartup = !isCpuMismatch && (snap.HasApplyScript || snap.StartupAutoApplyEffective || StateService.HasCompletedVerifiedState(snap));
            _startupToggleItem.Enabled = canToggleStartup;
            _startupToggleItem.Checked = snap.StartupAutoApplyEffective;
            _startupToggleItem.Text = snap.StartupAutoApplyEffective
                ? "Boot Auto-Apply: Enabled"
                : (snap.BootMeta.Installed && !snap.TaskManagerStartupApproved
                    ? "Boot Auto-Apply: Paused in Task Manager"
                    : (canToggleStartup
                        ? "Boot Auto-Apply: Off (Click to Enable)"
                        : "Boot Auto-Apply (Finish a Tune First)"));

            _exitItem.Text = snap.IsRunActive ? "Stop Run / Exit Undervolty..." : "Exit Undervolty";
            _exitItem.ForeColor = DarkTheme.TextPrimary;

            double gpuRunPct;
            string gpuRunBadge;
            bool isGpuRunning = GpuStateService.TryGetActiveGpuRunBadge(snap.StateDir, out gpuRunPct, out gpuRunBadge);
            string tip = (!snap.IsRunActive && isGpuRunning && !string.IsNullOrEmpty(gpuRunBadge))
                ? string.Format(CultureInfo.InvariantCulture, "Undervolty {0} • {1}", verTag, gpuRunBadge)
                : string.Format(CultureInfo.InvariantCulture, "Undervolty {0} • {1}", verTag, snap.HealthBadgeText);
            if (tip.Length > 63) tip = tip.Substring(0, 63);
            _notifyIcon.Text = tip;
        }

        private void UpdateTrayIcon(AppSnapshot snap)
        {
            TrayHealthState state = snap != null ? snap.HealthState : TrayHealthState.Idle;
            if (snap != null && !snap.IsRunActive)
            {
                double gpuPct;
                string gpuBadge;
                if (GpuStateService.TryGetActiveGpuRunBadge(snap.StateDir, out gpuPct, out gpuBadge))
                {
                    state = TrayHealthState.Running;
                }
            }
            if (_hasIconState && _lastIconState == state)
            {
                return;
            }
            _lastIconState = state;
            _hasIconState = true;

            Color accent = DarkTheme.GetStateAccentColor(state);
            bool showDot = (state == TrayHealthState.WarningCrashHold || state == TrayHealthState.Aborted || state == TrayHealthState.CpuChanged || state == TrayHealthState.Running);
            Icon nextIcon = DarkTheme.CreateBoltIcon(32, accent, showDot);
            Icon oldIcon = _currentTrayIcon;
            _currentTrayIcon = nextIcon;
            _notifyIcon.Icon = nextIcon;
            if (oldIcon != null)
            {
                oldIcon.Dispose();
            }
        }

        private void OnMainFormClosed(object sender, FormClosedEventArgs e)
        {
            ExitThread();
        }

        protected override void Dispose(bool disposing)
        {
            if (disposing)
            {
                if (_notifyIcon != null)
                {
                    _notifyIcon.Visible = false;
                    _notifyIcon.Icon = null;
                    _notifyIcon.Dispose();
                }
                if (_currentTrayIcon != null)
                {
                    _currentTrayIcon.Dispose();
                    _currentTrayIcon = null;
                }
                if (_menu != null) _menu.Dispose();
                if (_menuFont != null) _menuFont.Dispose();
                if (_menuBoldFont != null) _menuBoldFont.Dispose();
                if (_mainForm != null && !_mainForm.IsDisposed) _mainForm.Dispose();
                if (_uiMarshaler != null && !_uiMarshaler.IsDisposed) _uiMarshaler.Dispose();
            }
            base.Dispose(disposing);
        }
    }
}
