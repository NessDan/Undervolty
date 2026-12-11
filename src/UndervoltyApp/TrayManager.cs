using System;
using System.Drawing;
using System.Globalization;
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

        private readonly NotifyIcon _notifyIcon;
        private readonly ContextMenuStrip _menu;
        private readonly UndervoltyDarkMenuRenderer _menuRenderer;
        private readonly Font _menuFont;
        private readonly Font _menuBoldFont;

        private ToolStripMenuItem _hdrCpuItem;
        private ToolStripMenuItem _hdrCoItem;
        private ToolStripMenuItem _openItem;
        private ToolStripMenuItem _safetyMenu;
        private ToolStripMenuItem[] _marginItems;
        private ToolStripMenuItem _pauseStockItem;
        private ToolStripMenuItem _startupToggleItem;
        private ToolStripMenuItem _webItem;
        private ToolStripMenuItem _exitItem;

        private Icon _currentTrayIcon;
        private TrayHealthState _lastIconState;
        private bool _hasIconState;

        public TrayManager(string repoRoot, string stateDirOverride, bool startHiddenInTray)
        {
            _repoRoot = repoRoot;
            _stateDirOverride = stateDirOverride;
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
            _notifyIcon.Visible = true;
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
                RunTrayStartupChecks();
                NativeMethods.TrimWorkingSet();
            }
            else
            {
                OpenMainWindow();
                EnsureMainForm().BeginInvoke((Action)delegate { EnsureMainForm().ShowCrashDialogIfNeeded(false); });
            }
        }

        private MainForm EnsureMainForm()
        {
            if (_mainForm == null || _mainForm.IsDisposed)
            {
                _mainForm = new MainForm(_repoRoot, _stateDirOverride, false, true);
                _mainForm.SnapshotRefreshed += OnSnapshotRefreshed;
                _mainForm.FormClosed += OnMainFormClosed;
            }
            return _mainForm;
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

            _startupToggleItem = new ToolStripMenuItem("Startup Auto-Apply");
            _startupToggleItem.ForeColor = DarkTheme.TextPrimary;
            _startupToggleItem.Click += delegate { ToggleStartupQuick(); };

            _webItem = new ToolStripMenuItem("Open Web Charts && LAN QR");
            _webItem.ForeColor = DarkTheme.TextPrimary;
            _webItem.Click += delegate { StateService.OpenWebChartsInBrowser(_repoRoot, 8484); };

            _exitItem = new ToolStripMenuItem("Exit Tray");
            _exitItem.ForeColor = DarkTheme.TextSecondary;
            _exitItem.Click += delegate
            {
                if (_mainForm != null && !_mainForm.IsDisposed)
                {
                    _mainForm.ForceExit();
                }
                ExitThread();
            };

            _menu.Items.Add(_hdrCpuItem);
            _menu.Items.Add(_hdrCoItem);
            _menu.Items.Add(new ToolStripSeparator());
            _menu.Items.Add(_openItem);
            _menu.Items.Add(_safetyMenu);
            _menu.Items.Add(_startupToggleItem);
            _menu.Items.Add(_webItem);
            _menu.Items.Add(new ToolStripSeparator());
            _menu.Items.Add(_exitItem);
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

            bool crashHold = (snap.CrashAlert.Active && !snap.CrashAlert.Acknowledged) ||
                             string.Equals(snap.BootGuard.Status, "TRIPPED", StringComparison.OrdinalIgnoreCase) ||
                             string.Equals(snap.BootGuard.Status, "POST_CRASH_HOLD", StringComparison.OrdinalIgnoreCase);

            if (crashHold)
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
            if (_uiMarshaler.IsDisposed) return;
            if (_uiMarshaler.InvokeRequired)
            {
                _uiMarshaler.BeginInvoke((Action)OpenMainWindow);
                return;
            }
            EnsureMainForm().BringToFrontAndFocus();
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
            string cpu = snap.State.HasState ? snap.State.Hardware.CpuName : snap.LiveCpu.CpuName;
            if (string.IsNullOrEmpty(cpu)) cpu = "AMD Ryzen AM5";
            cpu = cpu.Replace(" Processor", string.Empty);
            if (cpu.Length > 34) cpu = cpu.Substring(0, 34);
            _hdrCpuItem.Text = cpu;

            if (snap.State.Cores.Count > 0)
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
            else
            {
                _hdrCoItem.Text = "Status: " + snap.HealthBadgeText;
            }

            int[] margins = new int[] { 0, 1, 2, 3, 5 };
            for (int i = 0; i < margins.Length; i++)
            {
                _marginItems[i].Checked = (snap.State.HasState && snap.State.UserSafetyAddCo == margins[i]);
                _marginItems[i].Enabled = snap.State.HasState;
            }
            _pauseStockItem.Enabled = snap.State.HasState;

            _startupToggleItem.Checked = snap.StartupAutoApplyEffective;
            _startupToggleItem.Text = snap.StartupAutoApplyEffective
                ? "Startup Auto-Apply: Enabled"
                : (snap.BootMeta.Installed && !snap.TaskManagerStartupApproved
                    ? "Startup Auto-Apply: Paused in Task Manager"
                    : "Startup Auto-Apply: Disabled");

            string tip = string.Format(CultureInfo.InvariantCulture, "Undervolty • {0}", snap.HealthBadgeText);
            if (tip.Length > 63) tip = tip.Substring(0, 63);
            _notifyIcon.Text = tip;
        }

        private void UpdateTrayIcon(AppSnapshot snap)
        {
            TrayHealthState state = snap != null ? snap.HealthState : TrayHealthState.Idle;
            if (_hasIconState && _lastIconState == state)
            {
                return;
            }
            _lastIconState = state;
            _hasIconState = true;

            Color accent = DarkTheme.GetStateAccentColor(state);
            bool showDot = (state == TrayHealthState.WarningCrashHold || state == TrayHealthState.CpuChanged || state == TrayHealthState.Running);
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
