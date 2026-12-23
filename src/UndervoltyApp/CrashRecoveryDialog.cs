using System;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.Drawing.Imaging;
using System.Globalization;
using System.Windows.Forms;

namespace Undervolty.App
{
    public enum CrashRecoveryAction
    {
        None,
        RaiseAllPlus2AndReApply,
        RaiseAttributedCorePlus2AndReApply,
        ReApplyPreviousUnrelated,
        StayAtStock
    }

    public sealed class CrashRecoveryDialog : Form
    {
        private readonly PostCrashAlert _alert;
        private readonly Icon _windowIcon;
        private readonly Font _badgeFont;
        private readonly Font _titleFont;
        private readonly Font _bodyFont;
        private readonly Font _monoFont;
        private readonly Font _btnFont;

        public CrashRecoveryAction SelectedAction { get; private set; }

        public CrashRecoveryDialog(PostCrashAlert alert)
        {
            _alert = alert ?? new PostCrashAlert();
            SelectedAction = CrashRecoveryAction.None;

            _badgeFont = DarkTheme.CreateFont(11f, FontStyle.Bold);
            _titleFont = DarkTheme.CreateFont(17f, FontStyle.Bold);
            _bodyFont = DarkTheme.CreateFont(12.5f, FontStyle.Regular);
            _monoFont = DarkTheme.CreateMonoFont(11.5f, FontStyle.Regular);
            _btnFont = DarkTheme.CreateFont(12.5f, FontStyle.Bold);

            Text = "Undervolty — Post-Crash Startup Protection";
            FormBorderStyle = FormBorderStyle.FixedDialog;
            MaximizeBox = false;
            MinimizeBox = false;
            StartPosition = FormStartPosition.CenterScreen;
            ShowInTaskbar = true;
            TopMost = true;
            BackColor = DarkTheme.BgCanvas;
            ForeColor = DarkTheme.TextPrimary;
            AutoScaleMode = AutoScaleMode.None;

            bool hasCore = _alert.AttributedCore >= 0;
            ClientSize = new Size(560, hasCore ? 410 : 362);

            _windowIcon = DarkTheme.CreateBoltIcon(32, DarkTheme.AccentAmber, true);
            Icon = _windowIcon;

            BuildLayout(hasCore);
        }

        protected override void OnHandleCreated(EventArgs e)
        {
            base.OnHandleCreated(e);
            NativeMethods.ApplyDarkTitleBarAndRoundedCorners(Handle);
        }

        private void BuildLayout(bool hasAttributedCore)
        {
            int y = 20;

            Label badge = new Label();
            badge.Text = "POST-CRASH HOLD  •  BOOTED SAFELY AT STOCK CO = 0";
            badge.Font = _badgeFont;
            badge.ForeColor = DarkTheme.AccentAmber;
            badge.Location = new Point(22, y);
            badge.Size = new Size(516, 20);
            Controls.Add(badge);
            y += 24;

            Label title = new Label();
            title.Text = "Unexpected Crash Detected on Previous Boot";
            title.Font = _titleFont;
            title.ForeColor = DarkTheme.TextPrimary;
            title.Location = new Point(22, y);
            title.Size = new Size(516, 28);
            Controls.Add(title);
            y += 34;

            string cpuLabel = string.IsNullOrEmpty(_alert.CpuName) ? "AMD Ryzen AM5" : _alert.CpuName;
            string detailText = string.Format(
                CultureInfo.InvariantCulture,
                "Undervolty held Curve Optimizer at stock CO=0 on this startup to prevent a crash loop.\nCPU: {0}\nForensics: {1} (WHEA={2}, BugCheck={3}, UnexpectedShutdown={4})",
                cpuLabel,
                string.IsNullOrEmpty(_alert.Reason) ? "Unexpected OS crash while offsets were active." : _alert.Reason,
                _alert.HasWhea ? "Yes" : "No",
                _alert.BugCheckCount,
                _alert.UnexpectedShutdownCount);

            Panel infoBox = new Panel();
            infoBox.BackColor = DarkTheme.BgCard;
            infoBox.Location = new Point(22, y);
            infoBox.Size = new Size(516, 108);
            infoBox.Paint += delegate(object sender, PaintEventArgs pe)
            {
                using (Pen p = new Pen(DarkTheme.BorderBright, 1))
                {
                    pe.Graphics.DrawRectangle(p, 0, 0, infoBox.Width - 1, infoBox.Height - 1);
                }
            };

            Label detail = new Label();
            detail.Text = detailText;
            detail.Font = _bodyFont;
            detail.ForeColor = DarkTheme.TextSecondary;
            detail.Location = new Point(12, 10);
            detail.Size = new Size(492, 66);
            infoBox.Controls.Add(detail);

            if (!string.IsNullOrEmpty(_alert.PreviousCoMap))
            {
                Label prevMap = new Label();
                prevMap.Text = "Prev CO: " + _alert.PreviousCoMap;
                prevMap.Font = _monoFont;
                prevMap.ForeColor = DarkTheme.AccentCyan;
                prevMap.Location = new Point(12, 80);
                prevMap.Size = new Size(492, 20);
                prevMap.AutoEllipsis = true;
                infoBox.Controls.Add(prevMap);
            }

            Controls.Add(infoBox);
            y += 124;

            int newMargin = Math.Min(15, Math.Max(_alert.RecommendedSafetyAddCo, _alert.PreviousSafetyAddCo + 2));
            PillButton btnAllPlus2 = new PillButton();
            btnAllPlus2.Text = string.Format(CultureInfo.InvariantCulture, "Take All Cores Up +2 (Margin +{0}) & Re-Apply", newMargin);
            btnAllPlus2.Font = _btnFont;
            btnAllPlus2.IsPrimary = true;
            btnAllPlus2.AccentColor = DarkTheme.AccentGreen;
            btnAllPlus2.Location = new Point(22, y);
            btnAllPlus2.Size = new Size(516, 40);
            btnAllPlus2.Click += delegate
            {
                SelectedAction = CrashRecoveryAction.RaiseAllPlus2AndReApply;
                DialogResult = DialogResult.OK;
                Close();
            };
            Controls.Add(btnAllPlus2);
            y += 48;

            if (hasAttributedCore)
            {
                PillButton btnCorePlus2 = new PillButton();
                btnCorePlus2.Text = string.Format(CultureInfo.InvariantCulture, "Take Core {0} Up +2 Only & Re-Apply", _alert.AttributedCore);
                btnCorePlus2.Font = _btnFont;
                btnCorePlus2.AccentColor = DarkTheme.AccentCyan;
                btnCorePlus2.Location = new Point(22, y);
                btnCorePlus2.Size = new Size(516, 40);
                btnCorePlus2.Click += delegate
                {
                    SelectedAction = CrashRecoveryAction.RaiseAttributedCorePlus2AndReApply;
                    DialogResult = DialogResult.OK;
                    Close();
                };
                Controls.Add(btnCorePlus2);
                y += 48;
            }

            PillButton btnReapplyPrev = new PillButton();
            btnReapplyPrev.Text = "Re-Apply Previous CO (Unrelated Crash / Power Loss)";
            btnReapplyPrev.Font = _btnFont;
            btnReapplyPrev.AccentColor = DarkTheme.AccentCyan;
            btnReapplyPrev.Location = new Point(22, y);
            btnReapplyPrev.Size = new Size(516, 38);
            btnReapplyPrev.Click += delegate
            {
                SelectedAction = CrashRecoveryAction.ReApplyPreviousUnrelated;
                DialogResult = DialogResult.OK;
                Close();
            };
            Controls.Add(btnReapplyPrev);
            y += 46;

            PillButton btnStayStock = new PillButton();
            btnStayStock.Text = "Stay at Stock CO = 0 (Dismiss Alert)";
            btnStayStock.Font = _btnFont;
            btnStayStock.AccentColor = DarkTheme.AccentAmber;
            btnStayStock.Location = new Point(22, y);
            btnStayStock.Size = new Size(516, 38);
            btnStayStock.Click += delegate
            {
                SelectedAction = CrashRecoveryAction.StayAtStock;
                DialogResult = DialogResult.Cancel;
                Close();
            };
            Controls.Add(btnStayStock);
        }

        protected override void Dispose(bool disposing)
        {
            if (disposing)
            {
                if (_windowIcon != null) _windowIcon.Dispose();
                if (_badgeFont != null) _badgeFont.Dispose();
                if (_titleFont != null) _titleFont.Dispose();
                if (_bodyFont != null) _bodyFont.Dispose();
                if (_monoFont != null) _monoFont.Dispose();
                if (_btnFont != null) _btnFont.Dispose();
            }
            base.Dispose(disposing);
        }
    }

    public sealed class BiosSkipGateInfo
    {
        public bool ShouldWarn { get; set; }
        public bool IsRamUnfixed { get; set; }
        public bool IsCpuUpgrade { get; set; }
        public string BadgeText { get; set; }
        public string TitleText { get; set; }
        public string Bullet1 { get; set; }
        public string Bullet2 { get; set; }
        public string StayButtonText { get; set; }
        public string SkipButtonText { get; set; }

        public BiosSkipGateInfo()
        {
            BadgeText = string.Empty;
            TitleText = string.Empty;
            Bullet1 = string.Empty;
            Bullet2 = string.Empty;
            StayButtonText = string.Empty;
            SkipButtonText = string.Empty;
        }
    }

    public sealed class BiosSkipWarningDialog : Form
    {
        private readonly BiosSkipGateInfo _gateInfo;
        private readonly Icon _windowIcon;
        private readonly Font _badgeFont;
        private readonly Font _titleFont;
        private readonly Font _bulletFont;
        private readonly Font _btnFont;
        private readonly DoubleBufferedPanel _rootPanel;

        public bool SkipConfirmed { get; private set; }

        public BiosSkipGateInfo GateInfo
        {
            get { return _gateInfo; }
        }

        public BiosSkipWarningDialog(HardwareAdvisorReport report)
            : this(report, false, false, string.Empty, string.Empty)
        {
        }

        public BiosSkipWarningDialog(HardwareAdvisorReport report, bool isLaunchingTune)
            : this(report, isLaunchingTune, false, string.Empty, string.Empty)
        {
        }

        public BiosSkipWarningDialog(
            HardwareAdvisorReport report,
            bool isLaunchingTune,
            bool isCpuUpgrade,
            string previousCpuShort,
            string newCpuShort)
        {
            _gateInfo = isCpuUpgrade
                ? BuildCpuUpgradeGateInfo(report, isLaunchingTune, previousCpuShort, newCpuShort)
                : BuildGateInfo(report, isLaunchingTune);
            SkipConfirmed = false;

            _badgeFont = DarkTheme.CreateFont(10.5f, FontStyle.Bold);
            _titleFont = DarkTheme.CreateFont(20f, FontStyle.Bold);
            _bulletFont = DarkTheme.CreateFont(13.5f, FontStyle.Regular);
            _btnFont = DarkTheme.CreateFont(12.5f, FontStyle.Bold);

            Text = isCpuUpgrade ? "Undervolty — New CPU Setup" : "Undervolty — Recommended BIOS Setup";
            FormBorderStyle = FormBorderStyle.FixedDialog;
            MaximizeBox = false;
            MinimizeBox = false;
            StartPosition = FormStartPosition.CenterParent;
            ShowInTaskbar = false;
            BackColor = DarkTheme.BgCanvas;
            ForeColor = DarkTheme.TextPrimary;
            AutoScaleMode = AutoScaleMode.None;
            ClientSize = new Size(496, 214);

            _windowIcon = DarkTheme.CreateBoltIcon(32, DarkTheme.AccentAmber, true);
            Icon = _windowIcon;

            _rootPanel = new DoubleBufferedPanel();
            _rootPanel.Location = new Point(0, 0);
            _rootPanel.Size = new Size(496, 214);
            _rootPanel.BackColor = DarkTheme.BgCanvas;
            _rootPanel.Paint += PaintRootPanel;
            Controls.Add(_rootPanel);

            PillButton btnSkip = new PillButton();
            btnSkip.Text = _gateInfo.SkipButtonText;
            btnSkip.Font = _btnFont;
            btnSkip.IsMutedGated = true;
            btnSkip.CornerRadius = 9;
            btnSkip.Location = new Point(28, 150);
            btnSkip.Size = new Size(140, 40);
            btnSkip.Click += delegate
            {
                SkipConfirmed = true;
                DialogResult = DialogResult.OK;
                Close();
            };
            _rootPanel.Controls.Add(btnSkip);

            PillButton btnStay = new PillButton();
            btnStay.Text = _gateInfo.StayButtonText;
            btnStay.Font = _btnFont;
            btnStay.IsPrimary = true;
            btnStay.AccentColor = DarkTheme.AccentCyan;
            btnStay.CornerRadius = 9;
            btnStay.Location = new Point(180, 150);
            btnStay.Size = new Size(288, 40);
            btnStay.Click += delegate
            {
                SkipConfirmed = false;
                DialogResult = DialogResult.Cancel;
                Close();
            };
            _rootPanel.Controls.Add(btnStay);

            KeyPreview = true;
            KeyDown += delegate(object sender, KeyEventArgs e)
            {
                if (e.KeyCode == Keys.Escape)
                {
                    SkipConfirmed = false;
                    DialogResult = DialogResult.Cancel;
                    Close();
                }
            };
        }

        public static BiosSkipGateInfo BuildGateInfo(HardwareAdvisorReport report, bool isLaunchingTune)
        {
            BiosSkipGateInfo info = new BiosSkipGateInfo();
            OnboardingChecklistStep ramStep = null;
            if (report != null && report.OnboardingSteps != null)
            {
                for (int i = 0; i < report.OnboardingSteps.Count; i++)
                {
                    OnboardingChecklistStep st = report.OnboardingSteps[i];
                    if (st != null && string.Equals(st.Id, HardwareAdvisor.StepIdRamExpo, StringComparison.OrdinalIgnoreCase))
                    {
                        ramStep = st;
                        break;
                    }
                }
            }

            bool ramUnfixed = (ramStep != null && ramStep.NeedsBiosChange);
            info.ShouldWarn = (report != null && report.NeedsAnyBiosChange);
            info.IsRamUnfixed = ramUnfixed;

            if (ramUnfixed)
            {
                info.BadgeText = "⚠ MEMORY SPEED (EXPO) NOT SET";
                info.TitleText = "Your RAM is still running slow!";
                info.Bullet1 = "You'll have to re-do your tune later.";
                info.Bullet2 = string.Empty;
            }
            else
            {
                info.BadgeText = "⚠ QUICK BIOS SETTINGS WAITING";
                info.TitleText = "Quick BIOS boost still turned off!";
                info.Bullet1 = "Restarting takes 1 minute and gives you better results.";
                info.Bullet2 = string.Empty;
            }

            info.StayButtonText = isLaunchingTune
                ? "← Show Me How to Fix in BIOS"
                : "← Stay & Fix in BIOS (Recommended)";
            info.SkipButtonText = isLaunchingTune
                ? "Start Tune Anyway"
                : "Skip Anyway";
            return info;
        }

        public static BiosSkipGateInfo BuildCpuUpgradeGateInfo(
            HardwareAdvisorReport report,
            bool isLaunchingTune,
            string previousCpuShort,
            string newCpuShort)
        {
            BiosSkipGateInfo info = new BiosSkipGateInfo();
            OnboardingChecklistStep ramStep = null;
            if (report != null && report.OnboardingSteps != null)
            {
                for (int i = 0; i < report.OnboardingSteps.Count; i++)
                {
                    OnboardingChecklistStep st = report.OnboardingSteps[i];
                    if (st != null && string.Equals(st.Id, HardwareAdvisor.StepIdRamExpo, StringComparison.OrdinalIgnoreCase))
                    {
                        ramStep = st;
                        break;
                    }
                }
            }

            bool ramUnfixed = (ramStep != null && ramStep.NeedsBiosChange);
            bool needsAnyBios = (report != null && report.NeedsAnyBiosChange);
            info.ShouldWarn = true;
            info.IsRamUnfixed = ramUnfixed;
            info.IsCpuUpgrade = true;

            if (ramUnfixed)
            {
                info.BadgeText = "⚠ NEW CPU  •  MEMORY SPEED RESET";
                info.TitleText = "Your RAM is still running slow!";
                info.Bullet1 = "Swapping CPUs resets BIOS — turn on EXPO first.";
                info.Bullet2 = string.Empty;
                info.StayButtonText = "← Fix in BIOS First (Recommended)";
            }
            else if (needsAnyBios)
            {
                info.BadgeText = "⚠ NEW CPU  •  QUICK BIOS CHECK";
                info.TitleText = "Finish BIOS setup for your new CPU!";
                info.Bullet1 = "Takes 1 minute and unlocks full boost before tuning.";
                info.Bullet2 = string.Empty;
                info.StayButtonText = "← Show BIOS Steps (Recommended)";
            }
            else
            {
                info.BadgeText = "⚡ NEW CPU DETECTED  •  UNTUNED";
                info.TitleText = "Your new CPU isn't tuned yet!";
                info.Bullet1 = !string.IsNullOrEmpty(previousCpuShort)
                    ? string.Format(CultureInfo.InvariantCulture, "Your old {0} curve won't carry over.", previousCpuShort)
                    : "Every chip is unique — pick a quick tune first.";
                info.Bullet2 = string.Empty;
                info.StayButtonText = "← Pick Tune for New CPU";
            }

            info.SkipButtonText = isLaunchingTune
                ? "Start Tune Anyway"
                : "Skip Anyway";
            return info;
        }

        protected override void OnHandleCreated(EventArgs e)
        {
            base.OnHandleCreated(e);
            NativeMethods.ApplyDarkTitleBarAndRoundedCorners(Handle);
        }

        private void PaintRootPanel(object sender, PaintEventArgs e)
        {
            Graphics g = e.Graphics;
            g.SmoothingMode = SmoothingMode.AntiAlias;
            g.TextRenderingHint = System.Drawing.Text.TextRenderingHint.ClearTypeGridFit;

            Rectangle card = new Rectangle(16, 14, 464, 186);
            using (SolidBrush bg = new SolidBrush(DarkTheme.BgCard))
            using (Pen bd = new Pen(Color.FromArgb(165, DarkTheme.AccentAmber), 1.5f))
            {
                DarkTheme.FillRoundedRect(g, bg, card, 12);
                DarkTheme.DrawRoundedRect(g, bd, card, 12);
            }

            Size badgeSz = TextRenderer.MeasureText(g, _gateInfo.BadgeText, _badgeFont, new Size(436, 22), TextFormatFlags.NoPrefix | TextFormatFlags.NoPadding);
            int badgeW = Math.Min(436, Math.Max(140, badgeSz.Width + 22));
            Rectangle badgeRect = new Rectangle(30, 28, badgeW, 24);
            using (SolidBrush bb = new SolidBrush(Color.FromArgb(34, DarkTheme.AccentAmber)))
            using (Pen bp = new Pen(Color.FromArgb(150, DarkTheme.AccentAmber), 1.0f))
            {
                DarkTheme.FillRoundedRect(g, bb, badgeRect, 12);
                DarkTheme.DrawRoundedRect(g, bp, badgeRect, 12);
            }
            DarkTheme.DrawCenteredPillText(g, _gateInfo.BadgeText, _badgeFont, badgeRect, DarkTheme.AccentAmber, TextFormatFlags.EndEllipsis);

            TextRenderer.DrawText(
                g,
                _gateInfo.TitleText,
                _titleFont,
                new Rectangle(30, 62, 436, 30),
                DarkTheme.TextPrimary,
                TextFormatFlags.Left | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.EndEllipsis | TextFormatFlags.NoPrefix);

            TextRenderer.DrawText(
                g,
                _gateInfo.Bullet1,
                _bulletFont,
                new Rectangle(30, 96, 436, 28),
                DarkTheme.TextSecondary,
                TextFormatFlags.Left | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.EndEllipsis | TextFormatFlags.NoPrefix);

            if (!string.IsNullOrEmpty(_gateInfo.Bullet2))
            {
                TextRenderer.DrawText(
                    g,
                    _gateInfo.Bullet2,
                    _bulletFont,
                    new Rectangle(30, 122, 436, 16),
                    DarkTheme.TextSecondary,
                    TextFormatFlags.Left | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.EndEllipsis | TextFormatFlags.NoPrefix);
            }

            using (Pen div = new Pen(Color.FromArgb(26, 255, 255, 255), 1.0f))
            {
                g.DrawLine(div, 28, 138, 468, 138);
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

                _rootPanel.PerformLayout();
                Bitmap bmp = new Bitmap(_rootPanel.Width, _rootPanel.Height, PixelFormat.Format32bppArgb);
                _rootPanel.DrawToBitmap(bmp, new Rectangle(0, 0, _rootPanel.Width, _rootPanel.Height));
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
                if (_bulletFont != null) _bulletFont.Dispose();
                if (_btnFont != null) _btnFont.Dispose();
            }
            base.Dispose(disposing);
        }
    }
}
