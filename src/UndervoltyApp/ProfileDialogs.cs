using System;
using System.Collections.Generic;
using System.Drawing;
using System.Globalization;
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
}
