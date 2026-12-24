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
        private readonly Font _monoFont;
        private readonly Font _btnFont;

        private TextBox _txtTransferCode;
        private Label _lblCodeError;

        public string SelectedPath { get; private set; }
        public string TransferCodeText { get; private set; }

        public ImportSourceDialog(List<PortableFolderCandidate> detectedCandidates)
        {
            SelectedPath = string.Empty;
            TransferCodeText = string.Empty;

            _badgeFont = DarkTheme.CreateFont(10.5f, FontStyle.Bold);
            _titleFont = DarkTheme.CreateFont(16.5f, FontStyle.Bold);
            _bodyFont = DarkTheme.CreateFont(12f, FontStyle.Regular);
            _smallFont = DarkTheme.CreateFont(11f, FontStyle.Regular);
            _monoFont = DarkTheme.CreateMonoFont(12.5f, FontStyle.Regular);
            _btnFont = DarkTheme.CreateFont(12f, FontStyle.Bold);

            int candCount = detectedCandidates != null ? Math.Min(3, detectedCandidates.Count) : 0;
            int height = 326 + (candCount > 0 ? (candCount * 54 + 28) : 0);

            Text = "Import Transfer Code, Saved Profile, or Portable Folder";
            FormBorderStyle = FormBorderStyle.FixedDialog;
            MaximizeBox = false;
            MinimizeBox = false;
            StartPosition = FormStartPosition.CenterParent;
            ShowInTaskbar = false;
            BackColor = DarkTheme.BgCanvas;
            ForeColor = DarkTheme.TextPrimary;
            AutoScaleMode = AutoScaleMode.None;
            ClientSize = new Size(580, height);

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
            int y = 16;

            Label badge = new Label();
            badge.UseMnemonic = false;
            badge.Text = "CROSS-PC TRANSFER & PROFILE IMPORTER";
            badge.Font = _badgeFont;
            badge.ForeColor = DarkTheme.AccentGreen;
            badge.Location = new Point(22, y);
            badge.Size = new Size(536, 18);
            Controls.Add(badge);
            y += 20;

            Label title = new Label();
            title.UseMnemonic = false;
            title.Text = "Import via Transfer Code, File, or Portable Folder";
            title.Font = _titleFont;
            title.ForeColor = DarkTheme.TextPrimary;
            title.Location = new Point(22, y);
            title.Size = new Size(536, 26);
            Controls.Add(title);
            y += 32;

            // Prominent Cross-PC / New Motherboard Transfer Code card
            DoubleBufferedPanel codeCard = new DoubleBufferedPanel();
            codeCard.BackColor = DarkTheme.BgCard;
            codeCard.Location = new Point(22, y);
            codeCard.Size = new Size(536, 114);
            codeCard.Paint += delegate(object s, PaintEventArgs pe)
            {
                Graphics g = pe.Graphics;
                g.SmoothingMode = SmoothingMode.AntiAlias;
                Rectangle r = new Rectangle(0, 0, codeCard.Width - 1, codeCard.Height - 1);
                using (SolidBrush bg = new SolidBrush(DarkTheme.BgCard))
                using (Pen bd = new Pen(Color.FromArgb(135, DarkTheme.AccentCyan), 1))
                {
                    DarkTheme.FillRoundedRect(g, bg, r, 8);
                    DarkTheme.DrawRoundedRect(g, bd, r, 8);
                }
                using (SolidBrush bar = new SolidBrush(DarkTheme.AccentCyan))
                {
                    DarkTheme.FillRoundedRect(g, bar, new Rectangle(1, 10, 3, codeCard.Height - 20), 2);
                }
            };

            Label lblCodeHdr = new Label();
            lblCodeHdr.UseMnemonic = false;
            lblCodeHdr.Text = "TRANSFER CODE FROM ANOTHER PC / NEW MOTHERBOARD";
            lblCodeHdr.Font = _badgeFont;
            lblCodeHdr.ForeColor = DarkTheme.AccentCyan;
            lblCodeHdr.BackColor = Color.Transparent;
            lblCodeHdr.Location = new Point(14, 10);
            lblCodeHdr.Size = new Size(508, 16);
            codeCard.Controls.Add(lblCodeHdr);

            Label lblCodeSub = new Label();
            lblCodeSub.UseMnemonic = false;
            lblCodeSub.Text = "Paste an 8-char Cloud Code (e.g. ABCD-EFGH) or an Offline UV1:... code:";
            lblCodeSub.Font = _smallFont;
            lblCodeSub.ForeColor = DarkTheme.TextSecondary;
            lblCodeSub.BackColor = Color.Transparent;
            lblCodeSub.Location = new Point(14, 28);
            lblCodeSub.Size = new Size(508, 18);
            codeCard.Controls.Add(lblCodeSub);

            _txtTransferCode = new TextBox();
            _txtTransferCode.Location = new Point(14, 52);
            _txtTransferCode.Size = new Size(388, 28);
            _txtTransferCode.Font = _monoFont;
            _txtTransferCode.BackColor = DarkTheme.BgInput;
            _txtTransferCode.ForeColor = DarkTheme.TextPrimary;
            _txtTransferCode.BorderStyle = BorderStyle.FixedSingle;
            _txtTransferCode.MaxLength = 4096;
            _txtTransferCode.KeyDown += delegate(object s, KeyEventArgs ke)
            {
                if (ke.KeyCode == Keys.Enter)
                {
                    ke.SuppressKeyPress = true;
                    OnImportCodeClicked(this, EventArgs.Empty);
                }
            };
            codeCard.Controls.Add(_txtTransferCode);

            PillButton btnImportCode = new PillButton();
            btnImportCode.Text = "Import Code";
            btnImportCode.Font = _btnFont;
            btnImportCode.IsPrimary = true;
            btnImportCode.AccentColor = DarkTheme.AccentCyan;
            btnImportCode.Location = new Point(410, 49);
            btnImportCode.Size = new Size(112, 32);
            btnImportCode.Click += OnImportCodeClicked;
            codeCard.Controls.Add(btnImportCode);

            _lblCodeError = new Label();
            _lblCodeError.UseMnemonic = false;
            _lblCodeError.AutoEllipsis = true;
            _lblCodeError.Text = "Works across motherboards & fresh Windows installs — zero account needed.";
            _lblCodeError.Font = _smallFont;
            _lblCodeError.ForeColor = DarkTheme.TextMuted;
            _lblCodeError.BackColor = Color.Transparent;
            _lblCodeError.Location = new Point(14, 86);
            _lblCodeError.Size = new Size(508, 18);
            codeCard.Controls.Add(_lblCodeError);

            Controls.Add(codeCard);
            y += 126;

            Label desc = new Label();
            desc.UseMnemonic = false;
            desc.Text = "Or import a local .uvprofile.json, state.json, or portable Undervolty folder:";
            desc.Font = _bodyFont;
            desc.ForeColor = DarkTheme.TextSecondary;
            desc.Location = new Point(22, y);
            desc.Size = new Size(536, 22);
            Controls.Add(desc);
            y += 28;

            if (candCount > 0)
            {
                Label detHdr = new Label();
                detHdr.UseMnemonic = false;
                detHdr.Text = "DETECTED PORTABLE FOLDERS ON THIS PC";
                detHdr.Font = _badgeFont;
                detHdr.ForeColor = DarkTheme.AccentCyan;
                detHdr.Location = new Point(22, y);
                detHdr.Size = new Size(536, 18);
                Controls.Add(detHdr);
                y += 22;

                for (int i = 0; i < candCount; i++)
                {
                    PortableFolderCandidate cand = candidates[i];
                    Panel row = new Panel();
                    row.BackColor = DarkTheme.BgCard;
                    row.Location = new Point(22, y);
                    row.Size = new Size(536, 46);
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
                    lTop.Size = new Size(426, 18);
                    row.Controls.Add(lTop);

                    Label lPath = new Label();
                    lPath.UseMnemonic = false;
                    lPath.Text = cand.FolderPath;
                    lPath.Font = _smallFont;
                    lPath.ForeColor = DarkTheme.TextSecondary;
                    lPath.BackColor = DarkTheme.BgCard;
                    lPath.AutoEllipsis = true;
                    lPath.Location = new Point(10, 24);
                    lPath.Size = new Size(426, 17);
                    row.Controls.Add(lPath);

                    string targetFolder = cand.FolderPath;
                    PillButton btnUse = new PillButton();
                    btnUse.Text = "Import";
                    btnUse.Font = _smallFont;
                    btnUse.IsPrimary = true;
                    btnUse.AccentColor = DarkTheme.AccentGreen;
                    btnUse.Location = new Point(444, 9);
                    btnUse.Size = new Size(82, 28);
                    btnUse.Click += delegate
                    {
                        SelectedPath = targetFolder;
                        TransferCodeText = string.Empty;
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
            btnBrowseFile.IsPrimary = false;
            btnBrowseFile.AccentColor = DarkTheme.AccentCyan;
            btnBrowseFile.Location = new Point(22, y);
            btnBrowseFile.Size = new Size(292, 40);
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
                        TransferCodeText = string.Empty;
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
            btnBrowseFolder.Location = new Point(324, y);
            btnBrowseFolder.Size = new Size(138, 40);
            btnBrowseFolder.Click += delegate
            {
                using (FolderBrowserDialog fbd = new FolderBrowserDialog())
                {
                    fbd.Description = "Select a portable Undervolty folder containing state\\state.json";
                    fbd.ShowNewFolderButton = false;
                    if (fbd.ShowDialog(this) == DialogResult.OK && !string.IsNullOrEmpty(fbd.SelectedPath))
                    {
                        SelectedPath = fbd.SelectedPath;
                        TransferCodeText = string.Empty;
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
            btnCancel.Location = new Point(472, y);
            btnCancel.Size = new Size(86, 40);
            btnCancel.Click += delegate
            {
                DialogResult = DialogResult.Cancel;
                Close();
            };
            Controls.Add(btnCancel);

            KeyPreview = true;
            KeyDown += delegate(object sender, KeyEventArgs e)
            {
                if (e.KeyCode == Keys.Escape)
                {
                    DialogResult = DialogResult.Cancel;
                    Close();
                }
            };
        }

        private void OnImportCodeClicked(object sender, EventArgs e)
        {
            string raw = _txtTransferCode != null ? (_txtTransferCode.Text ?? string.Empty).Trim() : string.Empty;
            if (raw.Length == 0)
            {
                _lblCodeError.Text = "Paste an 8-char Cloud Code (e.g. ABCD-EFGH) or an Offline UV1:... code first.";
                _lblCodeError.ForeColor = DarkTheme.AccentAmber;
                if (_txtTransferCode != null) _txtTransferCode.Focus();
                return;
            }

            string compact = raw.Replace("\r", string.Empty).Replace("\n", string.Empty).Trim();
            string normCloud;
            bool isOffline = compact.StartsWith("UV1:", StringComparison.OrdinalIgnoreCase);
            bool isCloud = !isOffline && StateService.TryNormalizeCloudShareCode(compact, out normCloud);

            if (!isOffline && !isCloud)
            {
                _lblCodeError.Text = "Not recognized — enter an 8-char code (XXXX-XXXX) or an offline UV1:... code.";
                _lblCodeError.ForeColor = DarkTheme.AccentAmber;
                if (_txtTransferCode != null) _txtTransferCode.Focus();
                return;
            }

            TransferCodeText = compact;
            SelectedPath = string.Empty;
            DialogResult = DialogResult.OK;
            Close();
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

    public sealed class ProfileInspectorDialog : Form
    {
        private readonly SavedProfileEntry _profile;
        private readonly int[] _coreOffsets;
        private readonly string _curveShaperSpec;
        private readonly double _thermalCapC;
        private readonly bool _allowSaveToProfiles;
        private readonly Func<SavedProfileEntry, string> _onSaveToProfiles;

        private readonly Icon _windowIcon;
        private readonly Font _badgeFont;
        private readonly Font _titleFont;
        private readonly Font _sectionFont;
        private readonly Font _bodyFont;
        private readonly Font _smallFont;
        private readonly Font _monoFont;
        private readonly Font _monoBoldFont;
        private readonly Font _tileValFont;
        private readonly Font _codeBigFont;
        private readonly Font _btnFont;

        private string _selectedVendorCode;
        private BiosGuideInfo _currentGuide;
        private string _currentQrUrl;
        private string _generatedShareCode;
        private string _shareStatusMessage;
        private Color _shareStatusColor;
        private bool _shareBusy;

        private DoubleBufferedPanel _vendorCard;
        private PillButton _btnVendorAsus;
        private PillButton _btnVendorMsi;
        private PillButton _btnVendorGigabyte;
        private PillButton _btnVendorAsrock;
        private DoubleBufferedPanel _coreGridCard;
        private DoubleBufferedPanel _qrTransferCard;
        private QrDisplayControl _qrDisplay;
        private PillButton _btnGetCloudCode;
        private PillButton _btnCopyBios;
        private PillButton _btnCopyOfflineCode;
        private PillButton _btnSaveToProfiles;

        public string SelectedVendorCode { get { return _selectedVendorCode; } }
        public string CurrentQrUrl { get { return _currentQrUrl; } }
        public bool SavedToProfiles { get; private set; }

        public ProfileInspectorDialog(SavedProfileEntry profile, string initialVendor)
            : this(profile, initialVendor, false, null)
        {
        }

        public ProfileInspectorDialog(
            SavedProfileEntry profile,
            string initialVendor,
            bool allowSaveToProfiles,
            Func<SavedProfileEntry, string> onSaveToProfiles)
        {
            _profile = profile ?? new SavedProfileEntry();
            _coreOffsets = StateService.ExtractCoreOffsets(_profile);
            _curveShaperSpec = StateService.ExtractCurveShaperSpec(_profile);
            _thermalCapC = ResolveThermalCapC(_profile);
            _allowSaveToProfiles = allowSaveToProfiles;
            _onSaveToProfiles = onSaveToProfiles;

            string normVendor = StateService.NormalizeBiosVendorCode(initialVendor);
            _selectedVendorCode = (normVendor == "A" || normVendor == "M" || normVendor == "G" || normVendor == "R") ? normVendor : "A";
            _currentGuide = StateService.ResolveVendorBiosGuideByCode(_selectedVendorCode);
            _generatedShareCode = string.Empty;
            _shareStatusMessage = "Scan on phone (works on cellular data) or click below for an 8-char PC code.";
            _shareStatusColor = DarkTheme.TextSecondary;

            _badgeFont = DarkTheme.CreateFont(10.5f, FontStyle.Bold);
            _titleFont = DarkTheme.CreateFont(16.5f, FontStyle.Bold);
            _sectionFont = DarkTheme.CreateFont(11f, FontStyle.Bold);
            _bodyFont = DarkTheme.CreateFont(12f, FontStyle.Regular);
            _smallFont = DarkTheme.CreateFont(11f, FontStyle.Regular);
            _monoFont = DarkTheme.CreateMonoFont(11.5f, FontStyle.Regular);
            _monoBoldFont = DarkTheme.CreateMonoFont(12.5f, FontStyle.Bold);
            _tileValFont = DarkTheme.CreateMonoFont(14f, FontStyle.Bold);
            _codeBigFont = DarkTheme.CreateMonoFont(16f, FontStyle.Bold);
            _btnFont = DarkTheme.CreateFont(12f, FontStyle.Bold);

            string titleName = string.IsNullOrEmpty(_profile.Name) ? "Saved Profile" : _profile.Name;
            Text = "Profile Inspector & BIOS QR — " + titleName;
            FormBorderStyle = FormBorderStyle.FixedDialog;
            MaximizeBox = false;
            MinimizeBox = false;
            StartPosition = FormStartPosition.CenterParent;
            ShowInTaskbar = false;
            BackColor = DarkTheme.BgCanvas;
            ForeColor = DarkTheme.TextPrimary;
            AutoScaleMode = AutoScaleMode.None;
            ClientSize = new Size(780, 524);

            _windowIcon = DarkTheme.CreateBoltIcon(32, DarkTheme.AccentCyan, false);
            Icon = _windowIcon;

            BuildLayout();
            ApplyVendorSelection(_selectedVendorCode);
        }

        protected override void OnHandleCreated(EventArgs e)
        {
            base.OnHandleCreated(e);
            NativeMethods.ApplyDarkTitleBarAndRoundedCorners(Handle);
        }

        private static double ResolveThermalCapC(SavedProfileEntry p)
        {
            if (p != null && p.RawState != null)
            {
                IDictionary<string, object> hw = StateService.GetDict(p.RawState, "hardware");
                if (hw != null)
                {
                    double t = StateService.GetDouble(hw, "effectiveMaxTempC", 92.0);
                    if (t >= 60.0 && t <= 105.0) return t;
                }
            }
            return 92.0;
        }

        private void BuildLayout()
        {
            // 1. Top Info Header Card (y = 14..94)
            DoubleBufferedPanel headerCard = new DoubleBufferedPanel();
            headerCard.BackColor = DarkTheme.BgCard;
            headerCard.Location = new Point(20, 14);
            headerCard.Size = new Size(740, 80);
            headerCard.Paint += PaintHeaderCard;
            Controls.Add(headerCard);

            // 2. Interactive Motherboard Vendor Switcher Strip (y = 102..170)
            _vendorCard = new DoubleBufferedPanel();
            _vendorCard.BackColor = DarkTheme.BgCard;
            _vendorCard.Location = new Point(20, 102);
            _vendorCard.Size = new Size(740, 68);
            _vendorCard.Paint += PaintVendorCard;
            Controls.Add(_vendorCard);

            _btnVendorAsus = CreateVendorPill("ASUS", "A", 142, 8, 84);
            _btnVendorMsi = CreateVendorPill("MSI", "M", 232, 8, 76);
            _btnVendorGigabyte = CreateVendorPill("Gigabyte", "G", 314, 8, 96);
            _btnVendorAsrock = CreateVendorPill("ASRock", "R", 416, 8, 86);
            _vendorCard.Controls.Add(_btnVendorAsus);
            _vendorCard.Controls.Add(_btnVendorMsi);
            _vendorCard.Controls.Add(_btnVendorGigabyte);
            _vendorCard.Controls.Add(_btnVendorAsrock);

            // 3. Left Card: Photo-Ready Per-Core BIOS Grid (y = 178..464, w = 442)
            _coreGridCard = new DoubleBufferedPanel();
            _coreGridCard.BackColor = DarkTheme.BgCard;
            _coreGridCard.Location = new Point(20, 178);
            _coreGridCard.Size = new Size(442, 286);
            _coreGridCard.Paint += PaintCoreGridCard;
            Controls.Add(_coreGridCard);

            // 4. Right Card: Anywhere Phone QR & 8-Char Cloud Transfer Code (y = 178..464, w = 286)
            _qrTransferCard = new DoubleBufferedPanel();
            _qrTransferCard.BackColor = DarkTheme.BgCard;
            _qrTransferCard.Location = new Point(474, 178);
            _qrTransferCard.Size = new Size(286, 286);
            _qrTransferCard.Paint += PaintQrTransferCard;
            Controls.Add(_qrTransferCard);

            _qrDisplay = new QrDisplayControl();
            _qrDisplay.Location = new Point(68, 44);
            _qrDisplay.Size = new Size(150, 150);
            _qrDisplay.EmptyText = "No CO offsets\nto encode";
            _qrTransferCard.Controls.Add(_qrDisplay);

            _btnGetCloudCode = new PillButton();
            _btnGetCloudCode.Text = "Get 8-Char PC Code";
            _btnGetCloudCode.Font = _btnFont;
            _btnGetCloudCode.IsPrimary = true;
            _btnGetCloudCode.AccentColor = DarkTheme.AccentCyan;
            _btnGetCloudCode.Location = new Point(12, 244);
            _btnGetCloudCode.Size = new Size(262, 32);
            _btnGetCloudCode.Enabled = (_coreOffsets.Length > 0);
            _btnGetCloudCode.Click += OnGetCloudCodeClicked;
            _qrTransferCard.Controls.Add(_btnGetCloudCode);

            // 5. Bottom Action Footer (y = 474..508)
            _btnCopyBios = new PillButton();
            _btnCopyBios.Text = "Copy BIOS Text";
            _btnCopyBios.Font = _btnFont;
            _btnCopyBios.AccentColor = DarkTheme.AccentCyan;
            _btnCopyBios.Location = new Point(20, 474);
            _btnCopyBios.Size = new Size(138, 34);
            _btnCopyBios.Click += OnCopyBiosClicked;
            Controls.Add(_btnCopyBios);

            _btnCopyOfflineCode = new PillButton();
            _btnCopyOfflineCode.Text = "Copy Offline Code";
            _btnCopyOfflineCode.Font = _btnFont;
            _btnCopyOfflineCode.AccentColor = DarkTheme.AccentPurple;
            _btnCopyOfflineCode.Location = new Point(166, 474);
            _btnCopyOfflineCode.Size = new Size(154, 34);
            _btnCopyOfflineCode.Enabled = (_coreOffsets.Length > 0);
            _btnCopyOfflineCode.Click += OnCopyOfflineCodeClicked;
            Controls.Add(_btnCopyOfflineCode);

            if (_allowSaveToProfiles)
            {
                _btnSaveToProfiles = new PillButton();
                _btnSaveToProfiles.Text = "Save to Profiles";
                _btnSaveToProfiles.Font = _btnFont;
                _btnSaveToProfiles.IsPrimary = true;
                _btnSaveToProfiles.AccentColor = DarkTheme.AccentGreen;
                _btnSaveToProfiles.Location = new Point(328, 474);
                _btnSaveToProfiles.Size = new Size(148, 34);
                _btnSaveToProfiles.Click += OnSaveToProfilesClicked;
                Controls.Add(_btnSaveToProfiles);
            }

            PillButton btnClose = new PillButton();
            btnClose.Text = "Close";
            btnClose.Font = _btnFont;
            btnClose.AccentColor = DarkTheme.TextSecondary;
            btnClose.Location = new Point(664, 474);
            btnClose.Size = new Size(96, 34);
            btnClose.Click += delegate
            {
                DialogResult = SavedToProfiles ? DialogResult.OK : DialogResult.Cancel;
                Close();
            };
            Controls.Add(btnClose);

            KeyPreview = true;
            KeyDown += delegate(object sender, KeyEventArgs e)
            {
                if (e.KeyCode == Keys.Escape)
                {
                    DialogResult = SavedToProfiles ? DialogResult.OK : DialogResult.Cancel;
                    Close();
                }
            };
        }

        private PillButton CreateVendorPill(string label, string vendorCode, int x, int y, int w)
        {
            PillButton btn = new PillButton();
            btn.Text = label;
            btn.Font = _badgeFont;
            btn.AccentColor = DarkTheme.AccentCyan;
            btn.Location = new Point(x, y);
            btn.Size = new Size(w, 26);
            string code = vendorCode;
            btn.Click += delegate { ApplyVendorSelection(code); };
            return btn;
        }

        public void SelectVendorForTest(string vendorCode)
        {
            ApplyVendorSelection(vendorCode);
        }

        private void ApplyVendorSelection(string vendorCode)
        {
            string norm = StateService.NormalizeBiosVendorCode(vendorCode);
            if (norm != "A" && norm != "M" && norm != "G" && norm != "R") norm = "A";
            _selectedVendorCode = norm;
            _currentGuide = StateService.ResolveVendorBiosGuideByCode(_selectedVendorCode);

            if (_btnVendorAsus != null) _btnVendorAsus.Selected = (_selectedVendorCode == "A");
            if (_btnVendorMsi != null) _btnVendorMsi.Selected = (_selectedVendorCode == "M");
            if (_btnVendorGigabyte != null) _btnVendorGigabyte.Selected = (_selectedVendorCode == "G");
            if (_btnVendorAsrock != null) _btnVendorAsrock.Selected = (_selectedVendorCode == "R");

            _currentQrUrl = _coreOffsets.Length > 0
                ? StateService.BuildAnywhereBiosQrUrl(_profile, _selectedVendorCode, _generatedShareCode)
                : string.Empty;
            if (_qrDisplay != null)
            {
                _qrDisplay.SetPayload(_currentQrUrl);
            }
            if (_vendorCard != null) _vendorCard.Invalidate();
            if (_qrTransferCard != null) _qrTransferCard.Invalidate();
        }

        private void PaintHeaderCard(object sender, PaintEventArgs e)
        {
            Graphics g = e.Graphics;
            g.SmoothingMode = SmoothingMode.AntiAlias;
            g.TextRenderingHint = System.Drawing.Text.TextRenderingHint.ClearTypeGridFit;

            Control c = (Control)sender;
            Rectangle r = new Rectangle(0, 0, c.Width - 1, c.Height - 1);
            using (SolidBrush bg = new SolidBrush(DarkTheme.BgCard))
            using (Pen bd = new Pen(DarkTheme.BorderBright, 1))
            {
                DarkTheme.FillRoundedRect(g, bg, r, 9);
                DarkTheme.DrawRoundedRect(g, bd, r, 9);
            }

            Color stripeCol = _profile.MatchesLiveCpu ? DarkTheme.AccentCyan : DarkTheme.AccentAmber;
            using (SolidBrush stripe = new SolidBrush(stripeCol))
            {
                DarkTheme.FillRoundedRect(g, stripe, new Rectangle(1, 10, 3, c.Height - 20), 2);
            }

            // Right-aligned CPU match pill
            string matchPillTxt = _profile.MatchesLiveCpu ? "✓ This CPU" : "Other CPU (View & Transfer Only)";
            Color matchPillCol = _profile.MatchesLiveCpu ? DarkTheme.AccentGreen : DarkTheme.AccentAmber;
            Size pillSz = TextRenderer.MeasureText(g, matchPillTxt, _badgeFont, new Size(260, 22), TextFormatFlags.NoPrefix | TextFormatFlags.NoPadding);
            int pillW = Math.Max(88, pillSz.Width + 20);
            Rectangle pillRect = new Rectangle(c.Width - pillW - 14, 10, pillW, 22);
            using (SolidBrush pb = new SolidBrush(Color.FromArgb(30, matchPillCol)))
            using (Pen pp = new Pen(Color.FromArgb(145, matchPillCol), 1))
            {
                DarkTheme.FillRoundedRect(g, pb, pillRect, 11);
                DarkTheme.DrawRoundedRect(g, pp, pillRect, 11);
            }
            DarkTheme.DrawCenteredPillText(g, matchPillTxt, _badgeFont, pillRect, matchPillCol);

            // Profile Name
            string dispName = string.IsNullOrEmpty(_profile.Name) ? "Saved Profile" : _profile.Name;
            TextRenderer.DrawText(
                g,
                dispName,
                _titleFont,
                new Rectangle(16, 7, Math.Max(200, pillRect.X - 24), 26),
                DarkTheme.TextPrimary,
                TextFormatFlags.Left | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.EndEllipsis | TextFormatFlags.NoPrefix);

            // Metadata chips line
            string shortCpu = string.IsNullOrEmpty(_profile.CpuName)
                ? "AMD Ryzen AM5"
                : _profile.CpuName.Replace("AMD ", string.Empty).Replace(" Processor", string.Empty).Trim();
            int coreSuffixIdx = shortCpu.IndexOf("-Core", StringComparison.OrdinalIgnoreCase);
            if (coreSuffixIdx > 2)
            {
                int spIdx = shortCpu.LastIndexOf(' ', coreSuffixIdx);
                if (spIdx > 0)
                {
                    shortCpu = shortCpu.Substring(0, spIdx).Trim();
                }
            }
            int coreCnt = _profile.PhysicalCores > 0 ? _profile.PhysicalCores : _coreOffsets.Length;
            double bclk = (_profile.BclkMhz >= 95.0 && _profile.BclkMhz <= 120.0) ? _profile.BclkMhz : 100.0;
            string depth = string.IsNullOrEmpty(_profile.TuningProfile) ? "Custom" : _profile.TuningProfile;
            string avgStr = _profile.AvgCo > 0.05
                ? string.Format(CultureInfo.InvariantCulture, "+{0:F1}", _profile.AvgCo)
                : string.Format(CultureInfo.InvariantCulture, "{0:F1}", _profile.AvgCo);

            string meta = string.Format(
                CultureInfo.InvariantCulture,
                "{0} • {1}C   |   BCLK {2:F1} MHz   |   {3}   |   Avg {4} CO",
                shortCpu,
                coreCnt,
                bclk,
                depth,
                avgStr);
            if (!string.IsNullOrEmpty(_curveShaperSpec))
            {
                string csShort = StateService.FormatCompactCurveShaperQueryParam(_curveShaperSpec);
                if (!string.IsNullOrEmpty(csShort))
                {
                    meta += "   |   CS " + csShort;
                }
            }
            TextRenderer.DrawText(
                g,
                meta,
                _bodyFont,
                new Rectangle(16, 36, c.Width - 32, 20),
                DarkTheme.AccentCyan,
                TextFormatFlags.Left | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.EndEllipsis | TextFormatFlags.NoPrefix);

            string notesLine = !string.IsNullOrEmpty(_profile.Notes)
                ? "Notes: " + _profile.Notes
                : "Read-only UEFI BIOS & transfer inspection — zero live hardware/SMU side effects.";
            TextRenderer.DrawText(
                g,
                notesLine,
                _smallFont,
                new Rectangle(16, 56, c.Width - 32, 18),
                DarkTheme.TextSecondary,
                TextFormatFlags.Left | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.EndEllipsis | TextFormatFlags.NoPrefix);
        }

        private void PaintVendorCard(object sender, PaintEventArgs e)
        {
            Graphics g = e.Graphics;
            g.SmoothingMode = SmoothingMode.AntiAlias;
            g.TextRenderingHint = System.Drawing.Text.TextRenderingHint.ClearTypeGridFit;

            Control c = (Control)sender;
            Rectangle r = new Rectangle(0, 0, c.Width - 1, c.Height - 1);
            using (SolidBrush bg = new SolidBrush(DarkTheme.BgCard))
            using (Pen bd = new Pen(DarkTheme.Border, 1))
            {
                DarkTheme.FillRoundedRect(g, bg, r, 9);
                DarkTheme.DrawRoundedRect(g, bd, r, 9);
            }

            TextRenderer.DrawText(
                g,
                "TARGET BIOS VENDOR:",
                _badgeFont,
                new Rectangle(14, 10, 126, 22),
                DarkTheme.TextSecondary,
                TextFormatFlags.Left | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.NoPrefix);

            string saveChip = string.Format(CultureInfo.InvariantCulture, "Save & Exit: {0}", _currentGuide != null ? _currentGuide.SaveKey : "F10");
            Rectangle saveRect = new Rectangle(c.Width - 118, 10, 104, 22);
            using (SolidBrush sb = new SolidBrush(Color.FromArgb(24, DarkTheme.AccentGreen)))
            using (Pen sp = new Pen(Color.FromArgb(115, DarkTheme.AccentGreen), 1))
            {
                DarkTheme.FillRoundedRect(g, sb, saveRect, 6);
                DarkTheme.DrawRoundedRect(g, sp, saveRect, 6);
            }
            DarkTheme.DrawCenteredPillText(g, saveChip, _badgeFont, saveRect, DarkTheme.AccentGreen);

            string entryStr = _currentGuide != null ? _currentGuide.EntryKey : "Del / F2 -> Advanced Mode";
            string pathStr = _currentGuide != null ? _currentGuide.CurveOptimizerPath : "Advanced -> AMD Overclocking -> PBO -> Curve Optimizer";
            string navLine = string.Format(CultureInfo.InvariantCulture, "Keys: {0}   •   {1}", entryStr, pathStr);
            TextRenderer.DrawText(
                g,
                navLine,
                _smallFont,
                new Rectangle(14, 41, c.Width - 28, 20),
                DarkTheme.TextPrimary,
                TextFormatFlags.Left | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.EndEllipsis | TextFormatFlags.NoPrefix);
        }

        private void PaintCoreGridCard(object sender, PaintEventArgs e)
        {
            Graphics g = e.Graphics;
            g.SmoothingMode = SmoothingMode.AntiAlias;
            g.TextRenderingHint = System.Drawing.Text.TextRenderingHint.ClearTypeGridFit;

            Control c = (Control)sender;
            Rectangle r = new Rectangle(0, 0, c.Width - 1, c.Height - 1);
            using (SolidBrush bg = new SolidBrush(DarkTheme.BgCard))
            using (Pen bd = new Pen(DarkTheme.Border, 1))
            {
                DarkTheme.FillRoundedRect(g, bg, r, 9);
                DarkTheme.DrawRoundedRect(g, bd, r, 9);
            }

            TextRenderer.DrawText(
                g,
                "UEFI BIOS PER-CORE CURVE OPTIMIZER",
                _sectionFont,
                new Rectangle(14, 10, 240, 20),
                DarkTheme.TextPrimary,
                TextFormatFlags.Left | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.NoPrefix);

            string pboChip = (_profile.PboPpt.HasValue && _profile.PboPpt.Value > 0)
                ? string.Format(CultureInfo.InvariantCulture, "PPT {0}W • Cap {1:F0}°C", _profile.PboPpt.Value, _thermalCapC)
                : string.Format(CultureInfo.InvariantCulture, "PBO Board • Cap {0:F0}°C", _thermalCapC);
            TextRenderer.DrawText(
                g,
                pboChip,
                _badgeFont,
                new Rectangle(252, 10, c.Width - 266, 20),
                DarkTheme.AccentGreen,
                TextFormatFlags.Right | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.EndEllipsis | TextFormatFlags.NoPrefix);

            using (Pen div = new Pen(DarkTheme.Border, 1))
            {
                g.DrawLine(div, 14, 34, c.Width - 14, 34);
            }

            if (_coreOffsets.Length == 0)
            {
                TextRenderer.DrawText(
                    g,
                    "No per-core Curve Optimizer values found in this profile.",
                    _bodyFont,
                    new Rectangle(20, 48, c.Width - 40, c.Height - 64),
                    DarkTheme.TextMuted,
                    TextFormatFlags.HorizontalCenter | TextFormatFlags.VerticalCenter | TextFormatFlags.WordBreak | TextFormatFlags.NoPrefix);
                return;
            }

            bool hasCs = !string.IsNullOrEmpty(_curveShaperSpec);
            int gridTop = 44;
            int gridBottom = hasCs ? (c.Height - 46) : (c.Height - 14);
            int availH = Math.Max(80, gridBottom - gridTop);
            int gridLeft = 14;
            int availW = c.Width - 28;

            int n = _coreOffsets.Length;
            int cols = (n <= 8) ? 2 : 4;
            int rows = (int)Math.Ceiling((double)n / cols);
            int gapX = (cols == 2) ? 10 : 7;
            int gapY = (rows <= 4) ? 8 : 5;
            int tileW = (availW - (gapX * (cols - 1))) / cols;
            int tileH = Math.Max(22, Math.Min(cols == 2 ? 52 : 46, (availH - (gapY * (rows - 1))) / rows));
            int ccds = Math.Max(1, _profile.Ccds > 0 ? _profile.Ccds : (n >= 12 ? 2 : 1));

            for (int i = 0; i < n; i++)
            {
                int col = i % cols;
                int row = i / cols;
                int tx = gridLeft + col * (tileW + gapX);
                int ty = gridTop + row * (tileH + gapY);
                Rectangle tileRect = new Rectangle(tx, ty, tileW, tileH);

                int co = _coreOffsets[i];
                bool isCcd1 = (ccds > 1 && i >= (n / ccds));
                Color accent = co < 0 ? (isCcd1 ? DarkTheme.AccentPurple : DarkTheme.AccentGreen) : (co > 0 ? DarkTheme.AccentAmber : DarkTheme.TextSecondary);

                using (SolidBrush tb = new SolidBrush(DarkTheme.BgInput))
                using (Pen tp = new Pen(Color.FromArgb(95, accent), 1))
                {
                    DarkTheme.FillRoundedRect(g, tb, tileRect, 6);
                    DarkTheme.DrawRoundedRect(g, tp, tileRect, 6);
                }

                string coreLbl = string.Format(CultureInfo.InvariantCulture, "C{0}", i);
                string signedStr = StateService.FormatSigned(co);

                if (cols == 2)
                {
                    // Spacious 6C/8C photo-ready tile: C0 | Negative 36 | [-36]
                    TextRenderer.DrawText(g, coreLbl, _monoBoldFont, new Rectangle(tx + 10, ty, 34, tileH), DarkTheme.TextSecondary, TextFormatFlags.Left | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.NoPrefix);
                    string biosStr = StateService.FormatBiosEntry(co);
                    TextRenderer.DrawText(g, biosStr, _bodyFont, new Rectangle(tx + 46, ty, tileW - 110, tileH), DarkTheme.TextPrimary, TextFormatFlags.Left | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.NoPrefix);

                    Rectangle valPill = new Rectangle(tx + tileW - 56, ty + (tileH - 24) / 2, 46, 24);
                    using (SolidBrush vpb = new SolidBrush(Color.FromArgb(30, accent)))
                    {
                        DarkTheme.FillRoundedRect(g, vpb, valPill, 5);
                    }
                    DarkTheme.DrawCenteredPillText(g, signedStr, _tileValFont, valPill, accent);
                }
                else
                {
                    // Clean 12C/16C/24C/32C 4-column tile
                    Font valFont = rows <= 4 ? _monoBoldFont : _monoFont;
                    TextRenderer.DrawText(g, coreLbl, _badgeFont, new Rectangle(tx + 7, ty, 32, tileH), isCcd1 ? DarkTheme.AccentPurple : DarkTheme.TextSecondary, TextFormatFlags.Left | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.NoPrefix);
                    TextRenderer.DrawText(g, signedStr, valFont, new Rectangle(tx + 34, ty, tileW - 42, tileH), accent, TextFormatFlags.Right | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.NoPrefix);
                }
            }

            if (hasCs)
            {
                Rectangle csBar = new Rectangle(14, c.Height - 36, c.Width - 28, 24);
                using (SolidBrush csBg = new SolidBrush(Color.FromArgb(26, DarkTheme.AccentPurple)))
                using (Pen csBd = new Pen(Color.FromArgb(120, DarkTheme.AccentPurple), 1))
                {
                    DarkTheme.FillRoundedRect(g, csBg, csBar, 6);
                    DarkTheme.DrawRoundedRect(g, csBd, csBar, 6);
                }
                string csText = "Zen 5 Curve Shaper:  " + StateService.FormatCurveShaperDisplaySummary(_curveShaperSpec);
                TextRenderer.DrawText(
                    g,
                    csText,
                    _badgeFont,
                    new Rectangle(csBar.X + 10, csBar.Y, csBar.Width - 20, csBar.Height),
                    DarkTheme.AccentPurple,
                    TextFormatFlags.Left | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.EndEllipsis | TextFormatFlags.NoPrefix);
            }
        }

        private void PaintQrTransferCard(object sender, PaintEventArgs e)
        {
            Graphics g = e.Graphics;
            g.SmoothingMode = SmoothingMode.AntiAlias;
            g.TextRenderingHint = System.Drawing.Text.TextRenderingHint.ClearTypeGridFit;

            Control c = (Control)sender;
            Rectangle r = new Rectangle(0, 0, c.Width - 1, c.Height - 1);
            using (SolidBrush bg = new SolidBrush(DarkTheme.BgCard))
            using (Pen bd = new Pen(DarkTheme.Border, 1))
            {
                DarkTheme.FillRoundedRect(g, bg, r, 9);
                DarkTheme.DrawRoundedRect(g, bd, r, 9);
            }

            TextRenderer.DrawText(
                g,
                "ANYWHERE PHONE BIOS QR",
                _sectionFont,
                new Rectangle(12, 8, c.Width - 24, 18),
                DarkTheme.AccentCyan,
                TextFormatFlags.HorizontalCenter | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.NoPrefix);

            TextRenderer.DrawText(
                g,
                "Works on cellular data — no LAN needed",
                _smallFont,
                new Rectangle(12, 24, c.Width - 24, 16),
                DarkTheme.TextSecondary,
                TextFormatFlags.HorizontalCenter | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.NoPrefix);

            Rectangle statusBox = new Rectangle(12, 200, c.Width - 24, 38);
            if (!string.IsNullOrEmpty(_generatedShareCode))
            {
                using (SolidBrush sb = new SolidBrush(Color.FromArgb(24, DarkTheme.AccentGreen)))
                using (Pen sp = new Pen(Color.FromArgb(150, DarkTheme.AccentGreen), 1))
                {
                    DarkTheme.FillRoundedRect(g, sb, statusBox, 7);
                    DarkTheme.DrawRoundedRect(g, sp, statusBox, 7);
                }
                TextRenderer.DrawText(
                    g,
                    _generatedShareCode,
                    _codeBigFont,
                    new Rectangle(statusBox.X + 4, statusBox.Y + 1, statusBox.Width - 8, 22),
                    DarkTheme.AccentGreen,
                    TextFormatFlags.HorizontalCenter | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.NoPrefix);
                TextRenderer.DrawText(
                    g,
                    "Copied! Paste on new PC (valid 90d)",
                    _smallFont,
                    new Rectangle(statusBox.X + 4, statusBox.Y + 21, statusBox.Width - 8, 16),
                    DarkTheme.TextSecondary,
                    TextFormatFlags.HorizontalCenter | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.NoPrefix);
            }
            else
            {
                using (SolidBrush sb = new SolidBrush(DarkTheme.BgInput))
                using (Pen sp = new Pen(DarkTheme.Border, 1))
                {
                    DarkTheme.FillRoundedRect(g, sb, statusBox, 7);
                    DarkTheme.DrawRoundedRect(g, sp, statusBox, 7);
                }
                TextRenderer.DrawText(
                    g,
                    _shareStatusMessage ?? string.Empty,
                    _smallFont,
                    new Rectangle(statusBox.X + 8, statusBox.Y + 3, statusBox.Width - 16, statusBox.Height - 6),
                    _shareStatusColor,
                    TextFormatFlags.HorizontalCenter | TextFormatFlags.VerticalCenter | TextFormatFlags.WordBreak | TextFormatFlags.NoPrefix);
            }
        }

        private void OnGetCloudCodeClicked(object sender, EventArgs e)
        {
            if (_shareBusy || _coreOffsets.Length == 0) return;

            _shareBusy = true;
            _btnGetCloudCode.Enabled = false;
            _btnGetCloudCode.Text = "Generating Code...";
            _shareStatusMessage = "Creating anonymous 8-char PC transfer code...";
            _shareStatusColor = DarkTheme.AccentCyan;
            _qrTransferCard.Invalidate();

            ThreadPool.QueueUserWorkItem(delegate
            {
                string code;
                string expires;
                string err;
                bool ok = StateService.ShareProfileToCloudCode(_profile, out code, out expires, out err);
                try
                {
                    if (!IsDisposed && IsHandleCreated)
                    {
                        BeginInvoke((Action)delegate
                        {
                            if (IsDisposed) return;
                            _shareBusy = false;
                            _btnGetCloudCode.Enabled = true;
                            _btnGetCloudCode.Text = "Get 8-Char PC Code";

                            if (ok && !string.IsNullOrEmpty(code))
                            {
                                _generatedShareCode = code;
                                CopyTextSafe(code);
                                ApplyVendorSelection(_selectedVendorCode);
                                _btnGetCloudCode.ShowTransientFeedback("✓ Copied " + code, DarkTheme.AccentGreen, 2200);
                            }
                            else
                            {
                                _generatedShareCode = string.Empty;
                                _shareStatusMessage = string.IsNullOrEmpty(err)
                                    ? "Offline — use 'Copy Offline Code' (UV1:...) instead."
                                    : err;
                                _shareStatusColor = DarkTheme.AccentAmber;
                            }
                            _qrTransferCard.Invalidate();
                        });
                    }
                }
                catch
                {
                }
            });
        }

        private void OnCopyBiosClicked(object sender, EventArgs e)
        {
            string text = StateService.BuildBiosCopyText(_profile, _currentGuide);
            CopyTextSafe(text);
            _btnCopyBios.ShowTransientFeedback("✓ Copied BIOS!", DarkTheme.AccentGreen, 1600);
        }

        private void OnCopyOfflineCodeClicked(object sender, EventArgs e)
        {
            string code = StateService.EncodeOfflineTransferCode(_profile);
            if (string.IsNullOrEmpty(code))
            {
                _shareStatusMessage = "Cannot encode offline code: profile has no CO offsets.";
                _shareStatusColor = DarkTheme.AccentAmber;
                _qrTransferCard.Invalidate();
                return;
            }
            CopyTextSafe(code);
            _btnCopyOfflineCode.ShowTransientFeedback("✓ Copied UV1 Code!", DarkTheme.AccentGreen, 1800);
            if (string.IsNullOrEmpty(_generatedShareCode))
            {
                _shareStatusMessage = "Copied offline UV1:... code! Paste in Import / Code on any PC (zero internet needed).";
                _shareStatusColor = DarkTheme.AccentGreen;
                _qrTransferCard.Invalidate();
            }
        }

        private void OnSaveToProfilesClicked(object sender, EventArgs e)
        {
            if (_onSaveToProfiles == null || _btnSaveToProfiles == null) return;
            string err = _onSaveToProfiles(_profile);
            if (string.IsNullOrEmpty(err))
            {
                SavedToProfiles = true;
                _btnSaveToProfiles.Enabled = false;
                _btnSaveToProfiles.Text = "✓ Saved to Profiles";
                _shareStatusMessage = "Saved into your local Profile Vault!";
                _shareStatusColor = DarkTheme.AccentGreen;
                _qrTransferCard.Invalidate();
            }
            else
            {
                _shareStatusMessage = err;
                _shareStatusColor = DarkTheme.AccentAmber;
                _qrTransferCard.Invalidate();
            }
        }

        private static void CopyTextSafe(string text)
        {
            try
            {
                if (!string.IsNullOrEmpty(text))
                {
                    Clipboard.SetText(text);
                }
            }
            catch
            {
            }
        }

        public Bitmap RenderDialogBitmap()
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
                if (_sectionFont != null) _sectionFont.Dispose();
                if (_bodyFont != null) _bodyFont.Dispose();
                if (_smallFont != null) _smallFont.Dispose();
                if (_monoFont != null) _monoFont.Dispose();
                if (_monoBoldFont != null) _monoBoldFont.Dispose();
                if (_tileValFont != null) _tileValFont.Dispose();
                if (_codeBigFont != null) _codeBigFont.Dispose();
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
