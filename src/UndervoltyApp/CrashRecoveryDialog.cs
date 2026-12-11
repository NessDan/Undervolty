using System;
using System.Drawing;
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
}
