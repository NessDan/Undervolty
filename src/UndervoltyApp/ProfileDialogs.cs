using System;
using System.Collections.Generic;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.Globalization;
using System.Threading;
using System.Windows.Forms;

namespace Undervolty.App
{
    public sealed class SaveProfileDialog : Form
    {
        private readonly Icon _windowIcon;
        private readonly Font _badgeFont;
        private readonly Font _titleFont;
        private readonly Font _labelFont;
        private readonly Font _inputFont;
        private readonly Font _smallFont;
        private readonly Font _btnFont;

        private TextBox _txtName;
        private TextBox _txtBclk;
        private TextBox _txtNotes;
        private CheckBox _chkSyncCloud;
        private Label _lblError;

        public string ProfileName { get; private set; }
        public double BclkMhz { get; private set; }
        public string Notes { get; private set; }
        public bool SyncToCloud { get; private set; }

        public SaveProfileDialog(string suggestedName, double suggestedBclk, string suggestedNotes, bool cloudConsentOptedIn)
        {
            ProfileName = string.Empty;
            BclkMhz = 100.0;
            Notes = string.Empty;
            SyncToCloud = false;

            _badgeFont = DarkTheme.CreateFont(10.5f, FontStyle.Bold);
            _titleFont = DarkTheme.CreateFont(17f, FontStyle.Bold);
            _labelFont = DarkTheme.CreateFont(12f, FontStyle.Bold);
            _inputFont = DarkTheme.CreateFont(13f, FontStyle.Regular);
            _smallFont = DarkTheme.CreateFont(11f, FontStyle.Regular);
            _btnFont = DarkTheme.CreateFont(12.5f, FontStyle.Bold);

            Text = "Save Current Tune to Profile Vault";
            FormBorderStyle = FormBorderStyle.FixedDialog;
            MaximizeBox = false;
            MinimizeBox = false;
            StartPosition = FormStartPosition.CenterParent;
            ShowInTaskbar = false;
            BackColor = DarkTheme.BgCanvas;
            ForeColor = DarkTheme.TextPrimary;
            AutoScaleMode = AutoScaleMode.None;
            ClientSize = new Size(520, 384);

            _windowIcon = DarkTheme.CreateBoltIcon(32, DarkTheme.AccentCyan, false);
            Icon = _windowIcon;

            BuildLayout(suggestedName, suggestedBclk, suggestedNotes, cloudConsentOptedIn);
        }

        protected override void OnHandleCreated(EventArgs e)
        {
            base.OnHandleCreated(e);
            NativeMethods.ApplyDarkTitleBarAndRoundedCorners(Handle);
        }

        private void BuildLayout(string suggestedName, double suggestedBclk, string suggestedNotes, bool cloudConsentOptedIn)
        {
            int y = 18;

            Label badge = new Label();
            badge.Text = "NAMED PROFILE VAULT";
            badge.Font = _badgeFont;
            badge.ForeColor = DarkTheme.AccentCyan;
            badge.Location = new Point(22, y);
            badge.Size = new Size(476, 18);
            Controls.Add(badge);
            y += 20;

            Label title = new Label();
            title.Text = "Save Active Curve Optimizer Profile";
            title.Font = _titleFont;
            title.ForeColor = DarkTheme.TextPrimary;
            title.Location = new Point(22, y);
            title.Size = new Size(476, 26);
            Controls.Add(title);
            y += 34;

            Label lblName = new Label();
            lblName.Text = "Profile Name";
            lblName.Font = _labelFont;
            lblName.ForeColor = DarkTheme.TextSecondary;
            lblName.Location = new Point(22, y);
            lblName.Size = new Size(340, 20);
            Controls.Add(lblName);

            Label lblBclk = new Label();
            lblBclk.Text = "BCLK (MHz)";
            lblBclk.Font = _labelFont;
            lblBclk.ForeColor = DarkTheme.TextSecondary;
            lblBclk.Location = new Point(378, y);
            lblBclk.Size = new Size(120, 20);
            Controls.Add(lblBclk);
            y += 22;

            _txtName = CreateDarkTextBox(22, y, 344, suggestedName ?? string.Empty);
            _txtName.MaxLength = 100;
            Controls.Add(_txtName);

            double initBclk = (suggestedBclk >= 95.0 && suggestedBclk <= 120.0) ? suggestedBclk : 100.0;
            _txtBclk = CreateDarkTextBox(378, y, 120, initBclk.ToString("F1", CultureInfo.InvariantCulture));
            _txtBclk.MaxLength = 8;
            Controls.Add(_txtBclk);
            y += 38;

            Label lblNotes = new Label();
            lblNotes.Text = "BIOS / Hardware Notes (Optional — e.g. BCLK2 = 105.5 MHz, PBO +200)";
            lblNotes.Font = _labelFont;
            lblNotes.ForeColor = DarkTheme.TextSecondary;
            lblNotes.Location = new Point(22, y);
            lblNotes.Size = new Size(476, 20);
            Controls.Add(lblNotes);
            y += 22;

            _txtNotes = CreateDarkTextBox(22, y, 476, suggestedNotes ?? string.Empty);
            _txtNotes.MaxLength = 280;
            Controls.Add(_txtNotes);
            y += 42;

            Panel cloudBox = new Panel();
            cloudBox.BackColor = DarkTheme.BgCard;
            cloudBox.Location = new Point(22, y);
            cloudBox.Size = new Size(476, 74);
            cloudBox.Paint += delegate(object sender, PaintEventArgs pe)
            {
                using (Pen p = new Pen(DarkTheme.BorderBright, 1))
                {
                    pe.Graphics.DrawRectangle(p, 0, 0, cloudBox.Width - 1, cloudBox.Height - 1);
                }
            };

            _chkSyncCloud = new CheckBox();
            _chkSyncCloud.Text = "Sync to Cloud Vault (anonymous Motherboard + CPU backup)";
            _chkSyncCloud.Font = _labelFont;
            _chkSyncCloud.ForeColor = DarkTheme.TextPrimary;
            _chkSyncCloud.BackColor = DarkTheme.BgCard;
            _chkSyncCloud.Checked = cloudConsentOptedIn;
            _chkSyncCloud.Location = new Point(12, 10);
            _chkSyncCloud.Size = new Size(452, 24);
            cloudBox.Controls.Add(_chkSyncCloud);

            Label lblCloudSub = new Label();
            lblCloudSub.Text = cloudConsentOptedIn
                ? "Cloud consent is active — survives Windows reinstalls with zero personal info."
                : "Optional opt-in: checking this enables anonymous backup keyed only to your Motherboard + CPU hash.";
            lblCloudSub.Font = _smallFont;
            lblCloudSub.ForeColor = DarkTheme.TextSecondary;
            lblCloudSub.BackColor = DarkTheme.BgCard;
            lblCloudSub.Location = new Point(30, 36);
            lblCloudSub.Size = new Size(434, 32);
            cloudBox.Controls.Add(lblCloudSub);
            Controls.Add(cloudBox);
            y += 84;

            _lblError = new Label();
            _lblError.Text = string.Empty;
            _lblError.Font = _smallFont;
            _lblError.ForeColor = DarkTheme.AccentAmber;
            _lblError.Location = new Point(22, y);
            _lblError.Size = new Size(476, 22);
            Controls.Add(_lblError);
            y += 28;

            PillButton btnCancel = new PillButton();
            btnCancel.Text = "Cancel";
            btnCancel.Font = _btnFont;
            btnCancel.AccentColor = DarkTheme.TextSecondary;
            btnCancel.Location = new Point(268, y);
            btnCancel.Size = new Size(106, 38);
            btnCancel.Click += delegate
            {
                DialogResult = DialogResult.Cancel;
                Close();
            };
            Controls.Add(btnCancel);

            PillButton btnSave = new PillButton();
            btnSave.Text = "Save Profile";
            btnSave.Font = _btnFont;
            btnSave.IsPrimary = true;
            btnSave.AccentColor = DarkTheme.AccentCyan;
            btnSave.Location = new Point(384, y);
            btnSave.Size = new Size(114, 38);
            btnSave.Click += OnSaveClicked;
            Controls.Add(btnSave);

            KeyPreview = true;
            KeyDown += delegate(object sender, KeyEventArgs e)
            {
                if (e.KeyCode == Keys.Escape)
                {
                    DialogResult = DialogResult.Cancel;
                    Close();
                }
                else if (e.KeyCode == Keys.Enter)
                {
                    OnSaveClicked(this, EventArgs.Empty);
                }
            };
        }

        private TextBox CreateDarkTextBox(int x, int y, int width, string initialText)
        {
            TextBox tb = new TextBox();
            tb.Location = new Point(x, y);
            tb.Size = new Size(width, 28);
            tb.Font = _inputFont;
            tb.BackColor = DarkTheme.BgInput;
            tb.ForeColor = DarkTheme.TextPrimary;
            tb.BorderStyle = BorderStyle.FixedSingle;
            tb.Text = initialText;
            return tb;
        }

        private void OnSaveClicked(object sender, EventArgs e)
        {
            string name = (_txtName.Text ?? string.Empty).Trim();
            if (name.Length == 0)
            {
                _lblError.Text = "Please enter a profile name (e.g. BCLK2 105.5 — 5.22 GHz Max).";
                _txtName.Focus();
                return;
            }

            string bclkRaw = (_txtBclk.Text ?? "100.0").Trim().Replace(',', '.');
            double parsedBclk;
            if (!double.TryParse(bclkRaw, NumberStyles.Float, CultureInfo.InvariantCulture, out parsedBclk) ||
                parsedBclk < 95.0 || parsedBclk > 120.0)
            {
                _lblError.Text = "BCLK MHz must be a valid number between 95.0 and 120.0 (e.g. 100.0 or 105.5).";
                _txtBclk.Focus();
                return;
            }

            ProfileName = name;
            BclkMhz = Math.Round(parsedBclk, 2);
            Notes = (_txtNotes.Text ?? string.Empty).Trim();
            SyncToCloud = _chkSyncCloud.Checked;
            DialogResult = DialogResult.OK;
            Close();
        }

        protected override void Dispose(bool disposing)
        {
            if (disposing)
            {
                if (_windowIcon != null) _windowIcon.Dispose();
                if (_badgeFont != null) _badgeFont.Dispose();
                if (_titleFont != null) _titleFont.Dispose();
                if (_labelFont != null) _labelFont.Dispose();
                if (_inputFont != null) _inputFont.Dispose();
                if (_smallFont != null) _smallFont.Dispose();
                if (_btnFont != null) _btnFont.Dispose();
            }
            base.Dispose(disposing);
        }
    }

    public sealed class ImportSourceDialog : Form
    {
        private readonly Icon _windowIcon;
        private readonly Font _badgeFont;
        private readonly Font _titleFont;
        private readonly Font _bodyFont;
        private readonly Font _smallFont;
        private readonly Font _btnFont;

        public string SelectedPath { get; private set; }

        public ImportSourceDialog(List<PortableFolderCandidate> detectedCandidates)
        {
            SelectedPath = string.Empty;

            _badgeFont = DarkTheme.CreateFont(10.5f, FontStyle.Bold);
            _titleFont = DarkTheme.CreateFont(16.5f, FontStyle.Bold);
            _bodyFont = DarkTheme.CreateFont(12f, FontStyle.Regular);
            _smallFont = DarkTheme.CreateFont(11f, FontStyle.Regular);
            _btnFont = DarkTheme.CreateFont(12f, FontStyle.Bold);

            int candCount = detectedCandidates != null ? Math.Min(3, detectedCandidates.Count) : 0;
            int height = 228 + (candCount > 0 ? (candCount * 54 + 28) : 0);

            Text = "Import Saved Profile or Portable Folder";
            FormBorderStyle = FormBorderStyle.FixedDialog;
            MaximizeBox = false;
            MinimizeBox = false;
            StartPosition = FormStartPosition.CenterParent;
            ShowInTaskbar = false;
            BackColor = DarkTheme.BgCanvas;
            ForeColor = DarkTheme.TextPrimary;
            AutoScaleMode = AutoScaleMode.None;
            ClientSize = new Size(560, height);

            _windowIcon = DarkTheme.CreateBoltIcon(32, DarkTheme.AccentGreen, false);
            Icon = _windowIcon;

            BuildLayout(detectedCandidates, candCount);
        }

        protected override void OnHandleCreated(EventArgs e)
        {
            base.OnHandleCreated(e);
            NativeMethods.ApplyDarkTitleBarAndRoundedCorners(Handle);
        }

        private void BuildLayout(List<PortableFolderCandidate> candidates, int candCount)
        {
            int y = 18;

            Label badge = new Label();
            badge.Text = "PORTABLE TUNE & PROFILE IMPORTER";
            badge.Font = _badgeFont;
            badge.ForeColor = DarkTheme.AccentGreen;
            badge.Location = new Point(22, y);
            badge.Size = new Size(516, 18);
            Controls.Add(badge);
            y += 20;

            Label title = new Label();
            title.Text = "Import a Profile (.uvprofile.json) or Portable Folder";
            title.Font = _titleFont;
            title.ForeColor = DarkTheme.TextPrimary;
            title.Location = new Point(22, y);
            title.Size = new Size(516, 26);
            Controls.Add(title);
            y += 30;

            Label desc = new Label();
            desc.Text = "Select a detected portable Undervolty folder below, or browse for any .uvprofile.json, state.json, or portable folder.";
            desc.Font = _bodyFont;
            desc.ForeColor = DarkTheme.TextSecondary;
            desc.Location = new Point(22, y);
            desc.Size = new Size(516, 36);
            Controls.Add(desc);
            y += 42;

            if (candCount > 0)
            {
                Label detHdr = new Label();
                detHdr.Text = "DETECTED PORTABLE FOLDERS ON THIS PC";
                detHdr.Font = _badgeFont;
                detHdr.ForeColor = DarkTheme.AccentCyan;
                detHdr.Location = new Point(22, y);
                detHdr.Size = new Size(516, 18);
                Controls.Add(detHdr);
                y += 22;

                for (int i = 0; i < candCount; i++)
                {
                    PortableFolderCandidate cand = candidates[i];
                    Panel row = new Panel();
                    row.BackColor = DarkTheme.BgCard;
                    row.Location = new Point(22, y);
                    row.Size = new Size(516, 46);
                    row.Paint += delegate(object s, PaintEventArgs pe)
                    {
                        using (Pen p = new Pen(DarkTheme.BorderBright, 1))
                        {
                            pe.Graphics.DrawRectangle(p, 0, 0, row.Width - 1, row.Height - 1);
                        }
                    };

                    string shortCpu = (cand.CpuName ?? "AMD Ryzen AM5").Replace("AMD ", string.Empty).Replace(" Processor", string.Empty);
                    Label lTop = new Label();
                    lTop.UseMnemonic = false;
                    lTop.Text = string.Format(CultureInfo.InvariantCulture, "{0}  •  {1} (Avg {2:F1} CO)", shortCpu, cand.ProfileName, cand.AvgCo);
                    lTop.Font = _btnFont;
                    lTop.ForeColor = DarkTheme.TextPrimary;
                    lTop.BackColor = DarkTheme.BgCard;
                    lTop.AutoEllipsis = true;
                    lTop.Location = new Point(10, 5);
                    lTop.Size = new Size(406, 18);
                    row.Controls.Add(lTop);

                    Label lPath = new Label();
                    lPath.UseMnemonic = false;
                    lPath.Text = cand.FolderPath;
                    lPath.Font = _smallFont;
                    lPath.ForeColor = DarkTheme.TextSecondary;
                    lPath.BackColor = DarkTheme.BgCard;
                    lPath.AutoEllipsis = true;
                    lPath.Location = new Point(10, 24);
                    lPath.Size = new Size(406, 17);
                    row.Controls.Add(lPath);

                    string targetFolder = cand.FolderPath;
                    PillButton btnUse = new PillButton();
                    btnUse.Text = "Import";
                    btnUse.Font = _smallFont;
                    btnUse.IsPrimary = true;
                    btnUse.AccentColor = DarkTheme.AccentGreen;
                    btnUse.Location = new Point(424, 9);
                    btnUse.Size = new Size(82, 28);
                    btnUse.Click += delegate
                    {
                        SelectedPath = targetFolder;
                        DialogResult = DialogResult.OK;
                        Close();
                    };
                    row.Controls.Add(btnUse);

                    Controls.Add(row);
                    y += 54;
                }
                y += 6;
            }

            PillButton btnBrowseFile = new PillButton();
            btnBrowseFile.Text = "Browse File (.uvprofile.json / state.json)...";
            btnBrowseFile.Font = _btnFont;
            btnBrowseFile.IsPrimary = true;
            btnBrowseFile.AccentColor = DarkTheme.AccentCyan;
            btnBrowseFile.Location = new Point(22, y);
            btnBrowseFile.Size = new Size(280, 40);
            btnBrowseFile.Click += delegate
            {
                using (OpenFileDialog ofd = new OpenFileDialog())
                {
                    ofd.Title = "Select Undervolty Profile or state.json";
                    ofd.Filter = "Undervolty Profiles & State (*.uvprofile.json;*.json)|*.uvprofile.json;*.json|All Files (*.*)|*.*";
                    ofd.CheckFileExists = true;
                    if (ofd.ShowDialog(this) == DialogResult.OK && !string.IsNullOrEmpty(ofd.FileName))
                    {
                        SelectedPath = ofd.FileName;
                        DialogResult = DialogResult.OK;
                        Close();
                    }
                }
            };
            Controls.Add(btnBrowseFile);

            PillButton btnBrowseFolder = new PillButton();
            btnBrowseFolder.Text = "Browse Folder...";
            btnBrowseFolder.Font = _btnFont;
            btnBrowseFolder.AccentColor = DarkTheme.AccentGreen;
            btnBrowseFolder.Location = new Point(312, y);
            btnBrowseFolder.Size = new Size(134, 40);
            btnBrowseFolder.Click += delegate
            {
                using (FolderBrowserDialog fbd = new FolderBrowserDialog())
                {
                    fbd.Description = "Select a portable Undervolty folder containing state\\state.json";
                    fbd.ShowNewFolderButton = false;
                    if (fbd.ShowDialog(this) == DialogResult.OK && !string.IsNullOrEmpty(fbd.SelectedPath))
                    {
                        SelectedPath = fbd.SelectedPath;
                        DialogResult = DialogResult.OK;
                        Close();
                    }
                }
            };
            Controls.Add(btnBrowseFolder);

            PillButton btnCancel = new PillButton();
            btnCancel.Text = "Cancel";
            btnCancel.Font = _btnFont;
            btnCancel.AccentColor = DarkTheme.TextSecondary;
            btnCancel.Location = new Point(456, y);
            btnCancel.Size = new Size(82, 40);
            btnCancel.Click += delegate
            {
                DialogResult = DialogResult.Cancel;
                Close();
            };
            Controls.Add(btnCancel);
        }

        protected override void Dispose(bool disposing)
        {
            if (disposing)
            {
                if (_windowIcon != null) _windowIcon.Dispose();
                if (_badgeFont != null) _badgeFont.Dispose();
                if (_titleFont != null) _titleFont.Dispose();
                if (_bodyFont != null) _bodyFont.Dispose();
                if (_smallFont != null) _smallFont.Dispose();
                if (_btnFont != null) _btnFont.Dispose();
            }
            base.Dispose(disposing);
        }
    }

    public enum CloseDialogChoice
    {
        Cancel,
        ExitResetCo,
        ExitKeepCo,
        MinimizeToTray
    }

    public sealed class CloseUndervoltyDialog : Form
    {
        private readonly Icon _windowIcon;
        private readonly Font _badgeFont;
        private readonly Font _titleFont;
        private readonly Font _bodyFont;
        private readonly Font _smallFont;
        private readonly Font _monoFont;
        private readonly Font _btnFont;

        private CheckBox _chkRemember;

        public CloseDialogChoice Choice { get; private set; }
        public bool RememberChoice { get; private set; }

        public CloseUndervoltyDialog(AppSnapshot snapshot)
            : this(snapshot, false)
        {
        }

        public CloseUndervoltyDialog(AppSnapshot snapshot, bool centerScreen)
        {
            Choice = CloseDialogChoice.Cancel;
            RememberChoice = false;

            _badgeFont = DarkTheme.CreateFont(10.5f, FontStyle.Bold);
            _titleFont = DarkTheme.CreateFont(17f, FontStyle.Bold);
            _bodyFont = DarkTheme.CreateFont(12f, FontStyle.Regular);
            _smallFont = DarkTheme.CreateFont(11f, FontStyle.Regular);
            _monoFont = DarkTheme.CreateMonoFont(11.5f, FontStyle.Regular);
            _btnFont = DarkTheme.CreateFont(12.5f, FontStyle.Bold);

            Text = "Close Undervolty";
            FormBorderStyle = FormBorderStyle.FixedDialog;
            MaximizeBox = false;
            MinimizeBox = false;
            StartPosition = centerScreen ? FormStartPosition.CenterScreen : FormStartPosition.CenterParent;
            ShowInTaskbar = centerScreen;
            BackColor = DarkTheme.BgCanvas;
            ForeColor = DarkTheme.TextPrimary;
            AutoScaleMode = AutoScaleMode.None;
            ClientSize = new Size(560, 476);

            _windowIcon = DarkTheme.CreateBoltIcon(32, DarkTheme.AccentCyan, false);
            Icon = _windowIcon;

            BuildLayout(snapshot);
        }

        protected override void OnHandleCreated(EventArgs e)
        {
            base.OnHandleCreated(e);
            NativeMethods.ApplyDarkTitleBarAndRoundedCorners(Handle);
        }

        private void BuildLayout(AppSnapshot snap)
        {
            int y = 18;

            Label badge = new Label();
            badge.UseMnemonic = false;
            badge.Text = "EXIT & SILICON CURVE STATE";
            badge.Font = _badgeFont;
            badge.ForeColor = DarkTheme.AccentCyan;
            badge.Location = new Point(22, y);
            badge.Size = new Size(516, 18);
            Controls.Add(badge);
            y += 20;

            Label title = new Label();
            title.UseMnemonic = false;
            title.Text = "How would you like to close Undervolty?";
            title.Font = _titleFont;
            title.ForeColor = DarkTheme.TextPrimary;
            title.Location = new Point(22, y);
            title.Size = new Size(516, 26);
            Controls.Add(title);
            y += 34;

            // Active profile + hardware SMU explanation card
            DoubleBufferedPanel infoCard = new DoubleBufferedPanel();
            infoCard.BackColor = DarkTheme.BgCard;
            infoCard.Location = new Point(22, y);
            infoCard.Size = new Size(516, 116);
            infoCard.Paint += delegate(object s, PaintEventArgs pe)
            {
                Graphics g = pe.Graphics;
                g.SmoothingMode = SmoothingMode.AntiAlias;
                Rectangle r = new Rectangle(0, 0, infoCard.Width - 1, infoCard.Height - 1);
                using (SolidBrush bg = new SolidBrush(DarkTheme.BgCard))
                using (Pen bd = new Pen(DarkTheme.BorderBright, 1))
                {
                    DarkTheme.FillRoundedRect(g, bg, r, 8);
                    DarkTheme.DrawRoundedRect(g, bd, r, 8);
                }
                using (SolidBrush bar = new SolidBrush(DarkTheme.AccentCyan))
                {
                    DarkTheme.FillRoundedRect(g, bar, new Rectangle(1, 12, 3, infoCard.Height - 24), 2);
                }
            };

            string summaryLine = BuildProfileSummaryLine(snap);
            Label lblSummary = new Label();
            lblSummary.UseMnemonic = false;
            lblSummary.AutoEllipsis = true;
            lblSummary.Text = summaryLine;
            lblSummary.Font = _monoFont;
            lblSummary.ForeColor = DarkTheme.AccentCyan;
            lblSummary.BackColor = Color.Transparent;
            lblSummary.Location = new Point(16, 10);
            lblSummary.Size = new Size(486, 20);
            infoCard.Controls.Add(lblSummary);

            bool bootActive = snap != null && snap.StartupAutoApplyEffective;
            bool bootPausedTm = snap != null && snap.BootMeta != null && snap.BootMeta.Installed && !snap.TaskManagerStartupApproved;
            string bootLine = bootActive
                ? "Boot Auto-Apply: Active (auto-reapplies Curve Optimizer on Windows startup)"
                : (bootPausedTm
                    ? "Boot Auto-Apply: Paused in Windows Task Manager"
                    : "Boot Auto-Apply: Off (hardware CO remains active only until next reboot)");
            Label lblBoot = new Label();
            lblBoot.UseMnemonic = false;
            lblBoot.AutoEllipsis = true;
            lblBoot.Text = bootLine;
            lblBoot.Font = _smallFont;
            lblBoot.ForeColor = bootActive ? DarkTheme.AccentGreen : (bootPausedTm ? DarkTheme.AccentAmber : DarkTheme.TextSecondary);
            lblBoot.BackColor = Color.Transparent;
            lblBoot.Location = new Point(16, 33);
            lblBoot.Size = new Size(486, 19);
            infoCard.Controls.Add(lblBoot);

            Label lblExplain = new Label();
            lblExplain.UseMnemonic = false;
            lblExplain.Text = "Ryzen SMU holds Curve Optimizer offsets directly in CPU hardware even after Undervolty closes. Closing stops this app (0 MB RAM) without changing live offsets unless you reset to stock below.";
            lblExplain.Font = _bodyFont;
            lblExplain.ForeColor = DarkTheme.TextSecondary;
            lblExplain.BackColor = Color.Transparent;
            lblExplain.Location = new Point(16, 56);
            lblExplain.Size = new Size(486, 52);
            infoCard.Controls.Add(lblExplain);

            Controls.Add(infoCard);
            y += 130;

            PillButton btnResetStock = new PillButton();
            btnResetStock.Text = "Exit & Reset CPU to Stock (CO = 0)";
            btnResetStock.Font = _btnFont;
            btnResetStock.AccentColor = DarkTheme.AccentAmber;
            btnResetStock.Location = new Point(22, y);
            btnResetStock.Size = new Size(516, 38);
            btnResetStock.Click += delegate { CommitChoice(CloseDialogChoice.ExitResetCo); };
            Controls.Add(btnResetStock);
            y += 40;

            Label lblResetHint = new Label();
            lblResetHint.UseMnemonic = false;
            lblResetHint.Text = "Disables live undervolt now (CO = 0 via UAC) and exits Undervolty completely.";
            lblResetHint.Font = _smallFont;
            lblResetHint.ForeColor = DarkTheme.TextMuted;
            lblResetHint.Location = new Point(26, y);
            lblResetHint.Size = new Size(508, 16);
            Controls.Add(lblResetHint);
            y += 22;

            PillButton btnKeepCo = new PillButton();
            btnKeepCo.Text = "Exit & Keep CO Active in Silicon";
            btnKeepCo.Font = _btnFont;
            btnKeepCo.IsPrimary = true;
            btnKeepCo.AccentColor = DarkTheme.AccentCyan;
            btnKeepCo.Location = new Point(22, y);
            btnKeepCo.Size = new Size(516, 40);
            btnKeepCo.Click += delegate { CommitChoice(CloseDialogChoice.ExitKeepCo); };
            Controls.Add(btnKeepCo);
            y += 42;

            Label lblKeepHint = new Label();
            lblKeepHint.UseMnemonic = false;
            lblKeepHint.Text = "Exits completely (0 MB RAM); Ryzen SMU keeps your CO active in hardware until reboot.";
            lblKeepHint.Font = _smallFont;
            lblKeepHint.ForeColor = DarkTheme.TextMuted;
            lblKeepHint.Location = new Point(26, y);
            lblKeepHint.Size = new Size(508, 16);
            Controls.Add(lblKeepHint);
            y += 22;

            PillButton btnMinimizeTray = new PillButton();
            btnMinimizeTray.Text = "Minimize to System Tray";
            btnMinimizeTray.Font = _btnFont;
            btnMinimizeTray.AccentColor = DarkTheme.AccentGreen;
            btnMinimizeTray.Location = new Point(22, y);
            btnMinimizeTray.Size = new Size(516, 38);
            btnMinimizeTray.Click += delegate { CommitChoice(CloseDialogChoice.MinimizeToTray); };
            Controls.Add(btnMinimizeTray);
            y += 40;

            Label lblTrayHint = new Label();
            lblTrayHint.UseMnemonic = false;
            lblTrayHint.Text = "Hides this window and keeps lightweight (~2.3 MB) system tray controls active.";
            lblTrayHint.Font = _smallFont;
            lblTrayHint.ForeColor = DarkTheme.TextMuted;
            lblTrayHint.Location = new Point(26, y);
            lblTrayHint.Size = new Size(508, 16);
            Controls.Add(lblTrayHint);
            y += 28;

            _chkRemember = new CheckBox();
            _chkRemember.UseMnemonic = false;
            _chkRemember.Text = "Remember my choice for Close [X] (changeable in Tray menu)";
            _chkRemember.Font = _smallFont;
            _chkRemember.ForeColor = DarkTheme.TextPrimary;
            _chkRemember.BackColor = DarkTheme.BgCanvas;
            _chkRemember.Location = new Point(24, y);
            _chkRemember.Size = new Size(512, 22);
            Controls.Add(_chkRemember);
            y += 30;

            PillButton btnCancel = new PillButton();
            btnCancel.Text = "Cancel";
            btnCancel.Font = _btnFont;
            btnCancel.AccentColor = DarkTheme.TextSecondary;
            btnCancel.Location = new Point(426, y);
            btnCancel.Size = new Size(112, 34);
            btnCancel.Click += delegate
            {
                Choice = CloseDialogChoice.Cancel;
                RememberChoice = false;
                DialogResult = DialogResult.Cancel;
                Close();
            };
            Controls.Add(btnCancel);

            KeyPreview = true;
            KeyDown += delegate(object sender, KeyEventArgs e)
            {
                if (e.KeyCode == Keys.Escape)
                {
                    Choice = CloseDialogChoice.Cancel;
                    RememberChoice = false;
                    DialogResult = DialogResult.Cancel;
                    Close();
                }
            };
        }

        private static string BuildProfileSummaryLine(AppSnapshot snap)
        {
            if (snap == null || snap.State == null || !snap.State.HasState)
            {
                return "Active Curve: No completed profile saved";
            }
            UndervoltyState st = snap.State;
            bool isCompleted = string.Equals(st.Status, "COMPLETED", StringComparison.OrdinalIgnoreCase);
            string profName = !string.IsNullOrEmpty(snap.ActiveSavedProfileName)
                ? snap.ActiveSavedProfileName
                : (string.IsNullOrEmpty(st.ProfileName) ? "Custom" : st.ProfileName);

            if (isCompleted && st.Cores != null && st.Cores.Count > 0)
            {
                double sum = 0.0;
                for (int i = 0; i < st.Cores.Count; i++)
                {
                    sum += st.Cores[i].FinalRecommendedCo;
                }
                double avg = sum / st.Cores.Count;
                string avgText = avg > 0.0
                    ? string.Format(CultureInfo.InvariantCulture, "+{0:F1}", avg)
                    : string.Format(CultureInfo.InvariantCulture, "{0:F1}", avg);
                if (st.Hardware != null && st.Hardware.BclkMhz > 100.5)
                {
                    return string.Format(
                        CultureInfo.InvariantCulture,
                        "Active: {0}  •  Avg CO {1}  •  eCLK {2:F1} MHz",
                        profName,
                        avgText,
                        st.Hardware.BclkMhz);
                }
                return string.Format(
                    CultureInfo.InvariantCulture,
                    "Active: {0}  •  Avg CO {1} (Safety +{2})",
                    profName,
                    avgText,
                    st.UserSafetyAddCo);
            }

            return string.Format(CultureInfo.InvariantCulture, "Active Profile: {0}  •  Status: {1}", profName, st.Status);
        }

        private void CommitChoice(CloseDialogChoice choice)
        {
            Choice = choice;
            RememberChoice = (_chkRemember != null && _chkRemember.Checked);
            DialogResult = DialogResult.OK;
            Close();
        }

        public static string ChoiceToActionString(CloseDialogChoice choice)
        {
            switch (choice)
            {
                case CloseDialogChoice.ExitResetCo: return UiPreferences.CloseActionExitResetCo;
                case CloseDialogChoice.ExitKeepCo: return UiPreferences.CloseActionExitKeepCo;
                case CloseDialogChoice.MinimizeToTray: return UiPreferences.CloseActionMinimizeToTray;
                default: return UiPreferences.CloseActionAsk;
            }
        }

        public Bitmap RenderOffscreenBitmap()
        {
            bool wasVisible = Visible;
            FormStartPosition prevStart = StartPosition;
            Point prevLoc = Location;
            bool prevTaskbar = ShowInTaskbar;
            double prevOpacity = Opacity;

            try
            {
                if (!wasVisible)
                {
                    StartPosition = FormStartPosition.Manual;
                    Location = new Point(-32000, -32000);
                    ShowInTaskbar = false;
                    Opacity = 0.0;
                    Show();
                    Application.DoEvents();
                }

                PerformLayout();
                Bitmap bmp = new Bitmap(Width, Height, System.Drawing.Imaging.PixelFormat.Format32bppArgb);
                DrawToBitmap(bmp, new Rectangle(0, 0, bmp.Width, bmp.Height));
                return bmp;
            }
            finally
            {
                if (!wasVisible)
                {
                    Hide();
                    Opacity = prevOpacity;
                    ShowInTaskbar = prevTaskbar;
                    StartPosition = prevStart;
                    Location = prevLoc;
                }
            }
        }

        protected override void Dispose(bool disposing)
        {
            if (disposing)
            {
                if (_windowIcon != null) _windowIcon.Dispose();
                if (_badgeFont != null) _badgeFont.Dispose();
                if (_titleFont != null) _titleFont.Dispose();
                if (_bodyFont != null) _bodyFont.Dispose();
                if (_smallFont != null) _smallFont.Dispose();
                if (_monoFont != null) _monoFont.Dispose();
                if (_btnFont != null) _btnFont.Dispose();
            }
            base.Dispose(disposing);
        }
    }

    public sealed class CloudRestoreDialog : Form
    {
        private readonly Icon _windowIcon;
        private readonly Font _badgeFont;
        private readonly Font _titleFont;
        private readonly Font _bodyFont;
        private readonly Font _smallFont;
        private readonly Font _btnFont;
        private readonly bool _isSampleShowcase;

        private CloudBackupsListControl _listControl;
        private Label _lblStatus;
        private PillButton _btnCheckNow;
        private bool _busy;

        public CloudVaultProfile SelectedProfile { get; private set; }
        public int SelectedSafetyMargin { get; private set; }
        public List<CloudVaultProfile> LatestFetchedProfiles { get; private set; }
        public bool DidQueryCloud { get; private set; }

        public CloudRestoreDialog(List<CloudVaultProfile> initialProfiles, bool hasQueried, bool isSampleShowcase)
        {
            _isSampleShowcase = isSampleShowcase;
            LatestFetchedProfiles = initialProfiles != null
                ? new List<CloudVaultProfile>(initialProfiles)
                : new List<CloudVaultProfile>();
            DidQueryCloud = hasQueried;
            SelectedSafetyMargin = 0;

            _badgeFont = DarkTheme.CreateFont(10.5f, FontStyle.Bold);
            _titleFont = DarkTheme.CreateFont(17f, FontStyle.Bold);
            _bodyFont = DarkTheme.CreateFont(12f, FontStyle.Regular);
            _smallFont = DarkTheme.CreateFont(11f, FontStyle.Regular);
            _btnFont = DarkTheme.CreateFont(12f, FontStyle.Bold);

            Text = "Restore Saved Tune From Cloud";
            FormBorderStyle = FormBorderStyle.FixedDialog;
            MaximizeBox = false;
            MinimizeBox = false;
            StartPosition = FormStartPosition.CenterParent;
            ShowInTaskbar = false;
            BackColor = DarkTheme.BgCanvas;
            ForeColor = DarkTheme.TextPrimary;
            AutoScaleMode = AutoScaleMode.None;
            ClientSize = new Size(560, 412);

            _windowIcon = DarkTheme.CreateBoltIcon(32, DarkTheme.AccentCyan, false);
            Icon = _windowIcon;

            BuildLayout();
            Shown += delegate
            {
                if (!DidQueryCloud && !_isSampleShowcase)
                {
                    TriggerLookupAsync();
                }
            };
        }

        protected override void OnHandleCreated(EventArgs e)
        {
            base.OnHandleCreated(e);
            NativeMethods.ApplyDarkTitleBarAndRoundedCorners(Handle);
        }

        private void BuildLayout()
        {
            int y = 18;

            Label badge = new Label();
            badge.UseMnemonic = false;
            badge.Text = "AUTOMATIC CLOUD BACKUP";
            badge.Font = _badgeFont;
            badge.ForeColor = DarkTheme.AccentCyan;
            badge.Location = new Point(22, y);
            badge.Size = new Size(516, 18);
            Controls.Add(badge);
            y += 20;

            Label title = new Label();
            title.UseMnemonic = false;
            title.Text = "Restore a Saved Tune";
            title.Font = _titleFont;
            title.ForeColor = DarkTheme.TextPrimary;
            title.Location = new Point(22, y);
            title.Size = new Size(516, 26);
            Controls.Add(title);
            y += 28;

            Label desc = new Label();
            desc.UseMnemonic = false;
            desc.Text = "Anonymous cloud backups tied to your CPU & motherboard. Click Restore to bring a tune back to this PC.";
            desc.Font = _bodyFont;
            desc.ForeColor = DarkTheme.TextSecondary;
            desc.Location = new Point(22, y);
            desc.Size = new Size(516, 36);
            Controls.Add(desc);
            y += 42;

            _listControl = new CloudBackupsListControl();
            _listControl.SimpleMode = true;
            _listControl.Location = new Point(22, y);
            _listControl.Size = new Size(516, 214);
            _listControl.RestoreClicked += delegate(object sender, CloudRestoreEventArgs e)
            {
                if (e != null && e.Profile != null)
                {
                    SelectedProfile = e.Profile;
                    SelectedSafetyMargin = e.AddSafetyMargin;
                    DialogResult = DialogResult.OK;
                    Close();
                }
            };
            Controls.Add(_listControl);
            y += 224;

            _lblStatus = new Label();
            _lblStatus.UseMnemonic = false;
            _lblStatus.AutoEllipsis = true;
            _lblStatus.Font = _smallFont;
            _lblStatus.ForeColor = DarkTheme.TextSecondary;
            _lblStatus.Location = new Point(22, y);
            _lblStatus.Size = new Size(516, 20);
            Controls.Add(_lblStatus);
            y += 26;

            _btnCheckNow = new PillButton();
            _btnCheckNow.Text = "Check Cloud Now";
            _btnCheckNow.Font = _btnFont;
            _btnCheckNow.IsPrimary = true;
            _btnCheckNow.AccentColor = DarkTheme.AccentCyan;
            _btnCheckNow.Location = new Point(22, y);
            _btnCheckNow.Size = new Size(166, 36);
            _btnCheckNow.Click += delegate { TriggerLookupAsync(); };
            Controls.Add(_btnCheckNow);

            PillButton btnClose = new PillButton();
            btnClose.Text = "Close";
            btnClose.Font = _btnFont;
            btnClose.AccentColor = DarkTheme.TextSecondary;
            btnClose.Location = new Point(436, y);
            btnClose.Size = new Size(102, 36);
            btnClose.Click += delegate
            {
                DialogResult = DialogResult.Cancel;
                Close();
            };
            Controls.Add(btnClose);

            KeyPreview = true;
            KeyDown += delegate(object sender, KeyEventArgs e)
            {
                if (e.KeyCode == Keys.Escape)
                {
                    DialogResult = DialogResult.Cancel;
                    Close();
                }
            };

            RefreshListDisplay();
        }

        private void RefreshListDisplay()
        {
            string emptyMsg = _busy
                ? "Checking your anonymous Cloud Backup..."
                : (DidQueryCloud
                    ? "No cloud backups found yet for this CPU & motherboard. Turn on Auto Backup and save a tune first."
                    : "Click 'Check Cloud Now' to look up backups saved for this CPU & motherboard.");
            _listControl.SetCloudProfiles(LatestFetchedProfiles, emptyMsg);
            if (_btnCheckNow != null)
            {
                _btnCheckNow.Enabled = !_busy;
            }
            if (_lblStatus != null && string.IsNullOrEmpty(_lblStatus.Text))
            {
                _lblStatus.Text = LatestFetchedProfiles.Count > 0
                    ? string.Format(CultureInfo.InvariantCulture, "Found {0} backup{1} ready to restore.", LatestFetchedProfiles.Count, LatestFetchedProfiles.Count == 1 ? string.Empty : "s")
                    : "Zero personal info or IP addresses are stored.";
            }
        }

        private void TriggerLookupAsync()
        {
            if (_busy) return;
            if (_isSampleShowcase)
            {
                DidQueryCloud = true;
                _lblStatus.Text = "Preview mode — showing sample cloud backups.";
                _lblStatus.ForeColor = DarkTheme.AccentCyan;
                RefreshListDisplay();
                return;
            }

            _busy = true;
            _lblStatus.Text = "Checking Cloud Backup for this CPU & motherboard...";
            _lblStatus.ForeColor = DarkTheme.AccentCyan;
            RefreshListDisplay();

            ThreadPool.QueueUserWorkItem(delegate
            {
                CloudVaultLookupResult lookup = null;
                string unexpectedErr = null;
                try
                {
                    string hash = StateService.ComputeCloudVaultHash();
                    lookup = StateService.LookupCloudVaultProfiles(hash);
                }
                catch (Exception ex)
                {
                    unexpectedErr = string.IsNullOrEmpty(ex.Message) ? "Could not reach Cloud Backup right now." : ex.Message;
                }
                try
                {
                    if (!IsDisposed && IsHandleCreated)
                    {
                        BeginInvoke((Action)delegate
                        {
                            if (IsDisposed) return;
                            _busy = false;
                            DidQueryCloud = true;
                            if (lookup != null && lookup.Ok)
                            {
                                LatestFetchedProfiles = lookup.Profiles ?? new List<CloudVaultProfile>();
                                _lblStatus.Text = LatestFetchedProfiles.Count > 0
                                    ? string.Format(CultureInfo.InvariantCulture, "Found {0} cloud backup{1} for this PC!", LatestFetchedProfiles.Count, LatestFetchedProfiles.Count == 1 ? string.Empty : "s")
                                    : "No cloud backups found yet for this PC.";
                                _lblStatus.ForeColor = LatestFetchedProfiles.Count > 0 ? DarkTheme.AccentGreen : DarkTheme.TextSecondary;
                            }
                            else
                            {
                                string errText = !string.IsNullOrEmpty(unexpectedErr)
                                    ? unexpectedErr
                                    : (lookup != null && !string.IsNullOrEmpty(lookup.Error) ? lookup.Error : "Could not reach Cloud Backup right now.");
                                _lblStatus.Text = errText;
                                _lblStatus.ForeColor = DarkTheme.AccentAmber;
                            }
                            RefreshListDisplay();
                        });
                    }
                }
                catch
                {
                }
            });
        }

        public Bitmap RenderOffscreenBitmap()
        {
            bool wasVisible = Visible;
            FormStartPosition prevStart = StartPosition;
            Point prevLoc = Location;
            bool prevTaskbar = ShowInTaskbar;
            double prevOpacity = Opacity;
            try
            {
                if (!wasVisible)
                {
                    StartPosition = FormStartPosition.Manual;
                    Location = new Point(-32000, -32000);
                    ShowInTaskbar = false;
                    Opacity = 0.0;
                    Show();
                    Application.DoEvents();
                }
                PerformLayout();
                Bitmap bmp = new Bitmap(Width, Height, System.Drawing.Imaging.PixelFormat.Format32bppArgb);
                DrawToBitmap(bmp, new Rectangle(0, 0, bmp.Width, bmp.Height));
                return bmp;
            }
            finally
            {
                if (!wasVisible)
                {
                    Hide();
                    Opacity = prevOpacity;
                    ShowInTaskbar = prevTaskbar;
                    StartPosition = prevStart;
                    Location = prevLoc;
                }
            }
        }

        protected override void Dispose(bool disposing)
        {
            if (disposing)
            {
                if (_windowIcon != null) _windowIcon.Dispose();
                if (_badgeFont != null) _badgeFont.Dispose();
                if (_titleFont != null) _titleFont.Dispose();
                if (_bodyFont != null) _bodyFont.Dispose();
                if (_smallFont != null) _smallFont.Dispose();
                if (_btnFont != null) _btnFont.Dispose();
            }
            base.Dispose(disposing);
        }
    }
}
