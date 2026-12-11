using System;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.Globalization;
using System.IO;
using System.Runtime.InteropServices;
using System.Threading;
using System.Windows.Forms;

namespace Undervolty.Setup
{
    public sealed class SetupForm : Form
    {
        private readonly SetupOptions _opts;
        private readonly bool _isUpgrade;
        private readonly string _liveCpu;

        private TextBox _txtInstallDir;
        private Button _btnBrowse;
        private CheckBox _chkStartMenu;
        private CheckBox _chkDesktop;
        private CheckBox _chkLaunch;
        private CheckBox _chkWipeData;
        private Panel _progressTrack;
        private Panel _progressFill;
        private Label _lblStatus;
        private Button _btnPrimary;
        private Button _btnCancel;
        private bool _busy;
        private bool _finished;
        private int _progressPct;

        private static readonly Color BgCanvas = Color.FromArgb(11, 15, 23);
        private static readonly Color BgCard = Color.FromArgb(19, 26, 39);
        private static readonly Color BgInput = Color.FromArgb(15, 21, 33);
        private static readonly Color BorderCol = Color.FromArgb(36, 48, 68);
        private static readonly Color AccentCyan = Color.FromArgb(56, 189, 248);
        private static readonly Color AccentGreen = Color.FromArgb(34, 197, 94);
        private static readonly Color AccentRed = Color.FromArgb(239, 68, 68);
        private static readonly Color TextPrimary = Color.FromArgb(241, 245, 249);
        private static readonly Color TextSecondary = Color.FromArgb(148, 163, 184);

        [DllImport("dwmapi.dll")]
        private static extern int DwmSetWindowAttribute(IntPtr hwnd, int attr, ref int attrValue, int attrSize);

        public SetupForm(SetupOptions opts)
        {
            _opts = opts;
            _isUpgrade = !opts.Uninstall && SetupEngine.IsAlreadyInstalledAt(opts.InstallDir);
            _liveCpu = SetupEngine.DetectLiveCpuName();

            Text = opts.Uninstall
                ? "Uninstall Undervolty"
                : (_isUpgrade ? "Update Undervolty v" + SetupEngine.AppVersion : "Install Undervolty v" + SetupEngine.AppVersion);
            FormBorderStyle = FormBorderStyle.FixedDialog;
            MaximizeBox = false;
            MinimizeBox = true;
            StartPosition = FormStartPosition.CenterScreen;
            BackColor = BgCanvas;
            ForeColor = TextPrimary;
            Font = new Font("Segoe UI", 9.5f, FontStyle.Regular);
            ClientSize = new Size(620, opts.Uninstall ? 330 : 430);

            try
            {
                Icon assoc = Icon.ExtractAssociatedIcon(System.Reflection.Assembly.GetExecutingAssembly().Location);
                if (assoc != null) Icon = assoc;
            }
            catch
            {
            }

            BuildLayout();
            HandleCreated += delegate { ApplyDarkTitlebar(); };
        }

        private void ApplyDarkTitlebar()
        {
            try
            {
                int dark = 1;
                DwmSetWindowAttribute(Handle, 20, ref dark, sizeof(int));
                DwmSetWindowAttribute(Handle, 19, ref dark, sizeof(int));
                int corner = 2;
                DwmSetWindowAttribute(Handle, 33, ref corner, sizeof(int));
            }
            catch
            {
            }
        }

        private void BuildLayout()
        {
            // Header banner
            Panel header = new Panel();
            header.Location = new Point(0, 0);
            header.Size = new Size(ClientSize.Width, 78);
            header.BackColor = Color.FromArgb(14, 20, 32);
            header.Paint += delegate(object s, PaintEventArgs e)
            {
                Graphics g = e.Graphics;
                g.SmoothingMode = SmoothingMode.AntiAlias;
                using (Pen p = new Pen(BorderCol, 1))
                {
                    g.DrawLine(p, 0, header.Height - 1, header.Width, header.Height - 1);
                }
                using (SolidBrush br = new SolidBrush(Color.FromArgb(35, _opts.Uninstall ? AccentRed : AccentCyan)))
                {
                    g.FillEllipse(br, 22, 18, 40, 40);
                }
                Point[] bolt = new Point[] {
                    new Point(45, 24), new Point(35, 39), new Point(42, 39),
                    new Point(39, 52), new Point(50, 36), new Point(43, 36)
                };
                using (SolidBrush bb = new SolidBrush(_opts.Uninstall ? AccentRed : AccentCyan))
                {
                    g.FillPolygon(bb, bolt);
                }
            };
            Controls.Add(header);

            Label lblTitle = new Label();
            lblTitle.Text = _opts.Uninstall
                ? "Uninstall Undervolty"
                : (_isUpgrade ? "Update Undervolty v" + SetupEngine.AppVersion : "Install Undervolty v" + SetupEngine.AppVersion);
            lblTitle.Font = new Font("Segoe UI", 14f, FontStyle.Bold);
            lblTitle.ForeColor = TextPrimary;
            lblTitle.BackColor = Color.Transparent;
            lblTitle.Location = new Point(74, 15);
            lblTitle.Size = new Size(520, 28);
            header.Controls.Add(lblTitle);

            Label lblSub = new Label();
            lblSub.Text = _opts.Uninstall
                ? "Removes the Undervolty app, shortcuts, and Windows Installed Apps entry."
                : ("Detected CPU: " + _liveCpu + "  |  Zero .NET downloads required");
            lblSub.Font = new Font("Segoe UI", 8.8f, FontStyle.Regular);
            lblSub.ForeColor = TextSecondary;
            lblSub.BackColor = Color.Transparent;
            lblSub.Location = new Point(75, 45);
            lblSub.Size = new Size(525, 20);
            header.Controls.Add(lblSub);

            if (_opts.Uninstall)
            {
                BuildUninstallBody();
            }
            else
            {
                BuildInstallBody();
            }
        }

        private void BuildInstallBody()
        {
            // Card: Install Folder + Persistent Profile Folder
            Panel card = CreateCard(22, 94, 576, 132);
            Controls.Add(card);

            Label lblApp = new Label();
            lblApp.Text = "Application Install Folder (per-user, zero UAC):";
            lblApp.Font = new Font("Segoe UI", 9f, FontStyle.Bold);
            lblApp.ForeColor = TextPrimary;
            lblApp.Location = new Point(16, 14);
            lblApp.Size = new Size(460, 20);
            card.Controls.Add(lblApp);

            _txtInstallDir = new TextBox();
            _txtInstallDir.Text = _opts.InstallDir;
            _txtInstallDir.BackColor = BgInput;
            _txtInstallDir.ForeColor = TextPrimary;
            _txtInstallDir.BorderStyle = BorderStyle.FixedSingle;
            _txtInstallDir.Font = new Font("Consolas", 9f, FontStyle.Regular);
            _txtInstallDir.Location = new Point(16, 38);
            _txtInstallDir.Size = new Size(454, 24);
            card.Controls.Add(_txtInstallDir);

            _btnBrowse = CreateStyledButton("Browse...", 478, 36, 82, 28, BgInput, BorderCol, TextPrimary);
            _btnBrowse.Click += delegate
            {
                using (FolderBrowserDialog fbd = new FolderBrowserDialog())
                {
                    fbd.SelectedPath = _txtInstallDir.Text;
                    fbd.Description = "Choose where to install Undervolty:";
                    if (fbd.ShowDialog(this) == DialogResult.OK && !string.IsNullOrEmpty(fbd.SelectedPath))
                    {
                        _txtInstallDir.Text = fbd.SelectedPath;
                    }
                }
            };
            card.Controls.Add(_btnBrowse);

            Label lblData = new Label();
            lblData.Text = "Saved CO Profiles & Tune History (preserved across updates & Downloads cleanup):";
            lblData.Font = new Font("Segoe UI", 8.5f, FontStyle.Bold);
            lblData.ForeColor = AccentGreen;
            lblData.Location = new Point(16, 74);
            lblData.Size = new Size(544, 18);
            card.Controls.Add(lblData);

            Label lblDataPath = new Label();
            lblDataPath.Text = _opts.DataDir;
            lblDataPath.Font = new Font("Consolas", 8.8f, FontStyle.Regular);
            lblDataPath.ForeColor = TextSecondary;
            lblDataPath.Location = new Point(16, 95);
            lblDataPath.Size = new Size(544, 22);
            lblDataPath.AutoEllipsis = true;
            card.Controls.Add(lblDataPath);

            // Options
            Panel optCard = CreateCard(22, 238, 576, 98);
            Controls.Add(optCard);

            _chkStartMenu = CreateCheck("Add Undervolty to Windows Start Menu (recommended)", 16, 12, _opts.CreateStartMenu);
            _chkDesktop = CreateCheck("Create Desktop shortcut", 16, 40, _opts.CreateDesktopShortcut);
            _chkLaunch = CreateCheck("Launch Undervolty Control Center when setup finishes", 16, 68, _opts.LaunchAfterInstall);
            optCard.Controls.Add(_chkStartMenu);
            optCard.Controls.Add(_chkDesktop);
            optCard.Controls.Add(_chkLaunch);

            BuildFooter(348, _isUpgrade ? "Update Undervolty" : "Install Undervolty", AccentCyan, Color.FromArgb(9, 14, 22));
        }

        private void BuildUninstallBody()
        {
            Panel card = CreateCard(22, 94, 576, 140);
            Controls.Add(card);

            Label lblLoc = new Label();
            lblLoc.Text = "App Folder to Remove:\r\n" + _opts.InstallDir;
            lblLoc.Font = new Font("Segoe UI", 9f, FontStyle.Regular);
            lblLoc.ForeColor = TextPrimary;
            lblLoc.Location = new Point(16, 14);
            lblLoc.Size = new Size(544, 42);
            card.Controls.Add(lblLoc);

            Label lblKeep = new Label();
            lblKeep.Text = "Saved CO Profiles Folder:\r\n" + _opts.DataDir;
            lblKeep.Font = new Font("Segoe UI", 8.8f, FontStyle.Regular);
            lblKeep.ForeColor = TextSecondary;
            lblKeep.Location = new Point(16, 60);
            lblKeep.Size = new Size(544, 38);
            card.Controls.Add(lblKeep);

            _chkWipeData = CreateCheck("Also delete my saved Curve Optimizer profiles & tune history", 16, 104, _opts.WipeDataOnUninstall);
            _chkWipeData.ForeColor = Color.FromArgb(252, 165, 165);
            card.Controls.Add(_chkWipeData);

            BuildFooter(248, "Uninstall Undervolty", AccentRed, Color.White);
        }

        private void BuildFooter(int topY, string primaryText, Color primaryBg, Color primaryFg)
        {
            _progressTrack = new Panel();
            _progressTrack.Location = new Point(22, topY);
            _progressTrack.Size = new Size(576, 8);
            _progressTrack.BackColor = BgInput;
            Controls.Add(_progressTrack);

            _progressFill = new Panel();
            _progressFill.Location = new Point(0, 0);
            _progressFill.Size = new Size(0, 8);
            _progressFill.BackColor = primaryBg;
            _progressTrack.Controls.Add(_progressFill);

            _lblStatus = new Label();
            _lblStatus.Text = _opts.Uninstall
                ? "Ready to uninstall. Your saved CO values are kept unless checked above."
                : "Ready to install. Includes System Tray, Safety Dial, and prebuilt SmuCtl.";
            _lblStatus.Font = new Font("Segoe UI", 8.8f, FontStyle.Regular);
            _lblStatus.ForeColor = TextSecondary;
            _lblStatus.Location = new Point(22, topY + 14);
            _lblStatus.Size = new Size(576, 20);
            Controls.Add(_lblStatus);

            _btnPrimary = CreateStyledButton(primaryText, 316, topY + 40, 174, 36, primaryBg, primaryBg, primaryFg);
            _btnPrimary.Font = new Font("Segoe UI", 9.5f, FontStyle.Bold);
            _btnPrimary.Click += OnPrimaryClicked;
            Controls.Add(_btnPrimary);

            _btnCancel = CreateStyledButton("Cancel", 500, topY + 40, 98, 36, BgCard, BorderCol, TextPrimary);
            _btnCancel.Click += delegate { if (!_busy) Close(); };
            Controls.Add(_btnCancel);
        }

        private Panel CreateCard(int x, int y, int w, int h)
        {
            Panel p = new Panel();
            p.Location = new Point(x, y);
            p.Size = new Size(w, h);
            p.BackColor = BgCard;
            p.Paint += delegate(object s, PaintEventArgs e)
            {
                using (Pen pen = new Pen(BorderCol, 1))
                {
                    e.Graphics.DrawRectangle(pen, 0, 0, p.Width - 1, p.Height - 1);
                }
            };
            return p;
        }

        private CheckBox CreateCheck(string text, int x, int y, bool isChecked)
        {
            CheckBox cb = new CheckBox();
            cb.Text = text;
            cb.Checked = isChecked;
            cb.ForeColor = TextPrimary;
            cb.BackColor = Color.Transparent;
            cb.Font = new Font("Segoe UI", 9f, FontStyle.Regular);
            cb.Location = new Point(x, y);
            cb.Size = new Size(540, 24);
            return cb;
        }

        private Button CreateStyledButton(string text, int x, int y, int w, int h, Color bg, Color border, Color fg)
        {
            Button b = new Button();
            b.Text = text;
            b.Location = new Point(x, y);
            b.Size = new Size(w, h);
            b.FlatStyle = FlatStyle.Flat;
            b.FlatAppearance.BorderColor = border;
            b.FlatAppearance.BorderSize = 1;
            b.BackColor = bg;
            b.ForeColor = fg;
            b.Cursor = Cursors.Hand;
            return b;
        }

        private void OnPrimaryClicked(object sender, EventArgs e)
        {
            if (_finished)
            {
                Close();
                return;
            }
            if (_busy) return;

            if (!_opts.Uninstall)
            {
                _opts.InstallDir = _txtInstallDir.Text.Trim();
                _opts.CreateStartMenu = _chkStartMenu.Checked;
                _opts.CreateDesktopShortcut = _chkDesktop.Checked;
                _opts.LaunchAfterInstall = _chkLaunch.Checked;
            }
            else
            {
                _opts.WipeDataOnUninstall = _chkWipeData.Checked;
            }

            _busy = true;
            _btnPrimary.Enabled = false;
            _btnCancel.Enabled = false;
            if (_btnBrowse != null) _btnBrowse.Enabled = false;
            if (_txtInstallDir != null) _txtInstallDir.Enabled = false;

            ThreadPool.QueueUserWorkItem(delegate
            {
                try
                {
                    Action<int, string> progress = delegate(int pct, string msg)
                    {
                        UpdateProgressSafe(pct, msg, false);
                    };

                    if (_opts.Uninstall)
                    {
                        SetupEngine.RunUninstall(_opts, progress);
                    }
                    else
                    {
                        SetupEngine.RunInstall(_opts, progress);
                    }

                    BeginInvoke((MethodInvoker)delegate
                    {
                        _busy = false;
                        _finished = true;
                        _progressFill.BackColor = AccentGreen;
                        _lblStatus.ForeColor = AccentGreen;
                        _btnPrimary.Text = "Finish";
                        _btnPrimary.BackColor = AccentGreen;
                        _btnPrimary.FlatAppearance.BorderColor = AccentGreen;
                        _btnPrimary.ForeColor = Color.FromArgb(9, 14, 22);
                        _btnPrimary.Enabled = true;
                        _btnCancel.Visible = false;
                        if (!_opts.Uninstall && _opts.LaunchAfterInstall)
                        {
                            Close();
                        }
                    });
                }
                catch (Exception ex)
                {
                    UpdateProgressSafe(_progressPct, "Error: " + ex.Message, true);
                    BeginInvoke((MethodInvoker)delegate
                    {
                        _busy = false;
                        _btnPrimary.Enabled = true;
                        _btnCancel.Enabled = true;
                        if (_btnBrowse != null) _btnBrowse.Enabled = true;
                        if (_txtInstallDir != null) _txtInstallDir.Enabled = true;
                        MessageBox.Show(this, ex.Message, "Undervolty Setup Error", MessageBoxButtons.OK, MessageBoxIcon.Error);
                    });
                }
            });
        }

        private void UpdateProgressSafe(int pct, string msg, bool isErr)
        {
            _progressPct = Math.Max(0, Math.Min(100, pct));
            if (IsDisposed || !IsHandleCreated) return;
            try
            {
                BeginInvoke((MethodInvoker)delegate
                {
                    _progressFill.Width = (int)Math.Round((_progressTrack.Width * _progressPct) / 100.0);
                    _lblStatus.Text = msg;
                    _lblStatus.ForeColor = isErr ? AccentRed : TextSecondary;
                });
            }
            catch
            {
            }
        }
    }
}
