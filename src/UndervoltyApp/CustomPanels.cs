using System;
using System.Collections.Generic;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.Globalization;
using System.Windows.Forms;

namespace Undervolty.App
{
    public sealed class HeroMetricCard : Control
    {
        private readonly Font _labelFont;
        private readonly Font _valueFont;
        private readonly Font _subFont;

        public string LabelText { get; set; }
        public string ValueText { get; set; }
        public string SubText { get; set; }
        public Color AccentColor { get; set; }

        public HeroMetricCard()
        {
            DoubleBuffered = true;
            SetStyle(ControlStyles.AllPaintingInWmPaint | ControlStyles.OptimizedDoubleBuffer | ControlStyles.UserPaint | ControlStyles.ResizeRedraw, true);
            LabelText = string.Empty;
            ValueText = "—";
            SubText = string.Empty;
            AccentColor = DarkTheme.AccentCyan;
            _labelFont = DarkTheme.CreateFont(10.5f, FontStyle.Bold);
            _valueFont = DarkTheme.CreateFont(21f, FontStyle.Bold);
            _subFont = DarkTheme.CreateFont(11.5f, FontStyle.Regular);
        }

        protected override void OnPaint(PaintEventArgs e)
        {
            Graphics g = e.Graphics;
            g.SmoothingMode = SmoothingMode.AntiAlias;
            g.TextRenderingHint = System.Drawing.Text.TextRenderingHint.ClearTypeGridFit;

            Rectangle card = new Rectangle(0, 0, Width - 1, Height - 1);
            using (SolidBrush bg = new SolidBrush(DarkTheme.BgCard))
            using (Pen border = new Pen(DarkTheme.Border, 1))
            {
                DarkTheme.FillRoundedRect(g, bg, card, 10);
                DarkTheme.DrawRoundedRect(g, border, card, 10);
            }

            // Crisp left accent bar
            Rectangle bar = new Rectangle(1, 14, 3, Height - 28);
            using (SolidBrush ab = new SolidBrush(AccentColor))
            {
                DarkTheme.FillRoundedRect(g, ab, bar, 2);
            }

            Rectangle lblRect = new Rectangle(15, 11, Width - 24, 16);
            Rectangle valRect = new Rectangle(15, 28, Width - 24, 30);
            Rectangle subRect = new Rectangle(15, 59, Width - 24, 18);

            TextRenderer.DrawText(g, LabelText, _labelFont, lblRect, AccentColor, TextFormatFlags.Left | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.EndEllipsis | TextFormatFlags.NoPrefix);
            TextRenderer.DrawText(g, ValueText, _valueFont, valRect, DarkTheme.TextPrimary, TextFormatFlags.Left | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.EndEllipsis | TextFormatFlags.NoPrefix);
            TextRenderer.DrawText(g, SubText, _subFont, subRect, DarkTheme.TextSecondary, TextFormatFlags.Left | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.EndEllipsis | TextFormatFlags.NoPrefix);
        }

        protected override void Dispose(bool disposing)
        {
            if (disposing)
            {
                _labelFont.Dispose();
                _valueFont.Dispose();
                _subFont.Dispose();
            }
            base.Dispose(disposing);
        }
    }

    public sealed class CoreNudgeEventArgs : EventArgs
    {
        public int LogicalCore { get; private set; }
        public int Delta { get; private set; }

        public CoreNudgeEventArgs(int logicalCore, int delta)
        {
            LogicalCore = logicalCore;
            Delta = delta;
        }
    }

    /// <summary>
    /// Custom-painted dark AM5 Per-Core Curve Matrix supporting 6C-16C Single- & Dual-CCD layouts
    /// with interactive - / + per-core nudge buttons and zero white WinForms grid artifacts.
    /// </summary>
    public sealed class CoreMatrixControl : Control
    {
        private struct HitButton
        {
            public Rectangle Rect;
            public int CoreIndex;
            public int Delta;
        }

        private readonly Font _titleFont;
        private readonly Font _headerFont;
        private readonly Font _cellFont;
        private readonly Font _cellBoldFont;
        private readonly Font _monoFont;
        private readonly Font _badgeFont;
        private readonly List<HitButton> _hitButtons;

        private List<CoreRecord> _cores;
        private int _pendingSafetyAddCo;
        private Dictionary<int, int> _pendingCoreAdjust;
        private bool _isDualCcd;
        private bool _isX3d;
        private bool _stockOverridePreview;
        private int _hoverHitIndex;

        public event EventHandler<CoreNudgeEventArgs> CoreNudged;

        public CoreMatrixControl()
        {
            DoubleBuffered = true;
            SetStyle(ControlStyles.AllPaintingInWmPaint | ControlStyles.OptimizedDoubleBuffer | ControlStyles.UserPaint | ControlStyles.ResizeRedraw, true);
            _titleFont = DarkTheme.CreateFont(13.5f, FontStyle.Bold);
            _headerFont = DarkTheme.CreateFont(10.5f, FontStyle.Bold);
            _cellFont = DarkTheme.CreateFont(12f, FontStyle.Regular);
            _cellBoldFont = DarkTheme.CreateFont(12f, FontStyle.Bold);
            _monoFont = DarkTheme.CreateMonoFont(12f, FontStyle.Bold);
            _badgeFont = DarkTheme.CreateFont(10.5f, FontStyle.Bold);
            _hitButtons = new List<HitButton>();
            _cores = new List<CoreRecord>();
            _pendingCoreAdjust = new Dictionary<int, int>();
            _hoverHitIndex = -1;
        }

        public void SetData(List<CoreRecord> cores, int pendingSafetyAddCo, Dictionary<int, int> pendingCoreAdjust, bool isDualCcd, bool isX3d, bool stockOverridePreview)
        {
            _cores = cores ?? new List<CoreRecord>();
            _pendingSafetyAddCo = pendingSafetyAddCo;
            _pendingCoreAdjust = pendingCoreAdjust ?? new Dictionary<int, int>();
            _isDualCcd = isDualCcd || _cores.Count > 8;
            _isX3d = isX3d;
            _stockOverridePreview = stockOverridePreview;
            _hoverHitIndex = -1;
            Invalidate();
        }

        private int GetCoreAdjust(CoreRecord cr)
        {
            int val;
            if (_pendingCoreAdjust.TryGetValue(cr.LogicalCore, out val))
            {
                return val;
            }
            return cr.UserAdjustCo;
        }

        private int GetPreviewEffectiveCo(CoreRecord cr)
        {
            if (_stockOverridePreview)
            {
                return 0;
            }
            return StateService.ResolveEffectiveCo(cr.DiscoveredFinalCo, _pendingSafetyAddCo, GetCoreAdjust(cr));
        }

        protected override void OnMouseMove(MouseEventArgs e)
        {
            int found = -1;
            for (int i = 0; i < _hitButtons.Count; i++)
            {
                if (_hitButtons[i].Rect.Contains(e.Location))
                {
                    found = i;
                    break;
                }
            }
            if (found != _hoverHitIndex)
            {
                _hoverHitIndex = found;
                Cursor = found >= 0 ? Cursors.Hand : Cursors.Default;
                Invalidate();
            }
            base.OnMouseMove(e);
        }

        protected override void OnMouseLeave(EventArgs e)
        {
            if (_hoverHitIndex != -1)
            {
                _hoverHitIndex = -1;
                Cursor = Cursors.Default;
                Invalidate();
            }
            base.OnMouseLeave(e);
        }

        protected override void OnMouseClick(MouseEventArgs e)
        {
            if (e.Button == MouseButtons.Left)
            {
                for (int i = 0; i < _hitButtons.Count; i++)
                {
                    if (_hitButtons[i].Rect.Contains(e.Location))
                    {
                        EventHandler<CoreNudgeEventArgs> handler = CoreNudged;
                        if (handler != null)
                        {
                            handler(this, new CoreNudgeEventArgs(_hitButtons[i].CoreIndex, _hitButtons[i].Delta));
                        }
                        return;
                    }
                }
            }
            base.OnMouseClick(e);
        }

        protected override void OnPaint(PaintEventArgs e)
        {
            Graphics g = e.Graphics;
            g.SmoothingMode = SmoothingMode.AntiAlias;
            g.TextRenderingHint = System.Drawing.Text.TextRenderingHint.ClearTypeGridFit;
            _hitButtons.Clear();

            Rectangle card = new Rectangle(0, 0, Width - 1, Height - 1);
            using (SolidBrush bg = new SolidBrush(DarkTheme.BgCard))
            using (Pen border = new Pen(DarkTheme.Border, 1))
            {
                DarkTheme.FillRoundedRect(g, bg, card, 10);
                DarkTheme.DrawRoundedRect(g, border, card, 10);
            }

            // Header bar inside card
            Rectangle titleRect = new Rectangle(16, 10, 260, 24);
            TextRenderer.DrawText(g, "Per-Core Curve Matrix", _titleFont, titleRect, DarkTheme.TextPrimary, TextFormatFlags.Left | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.NoPrefix);

            if (_cores.Count == 0)
            {
                Rectangle emptyRect = new Rectangle(20, 70, Width - 40, Height - 100);
                TextRenderer.DrawText(
                    g,
                    "No per-core Curve Optimizer tune saved yet.\nSwitch to 'Tune & Deepen' to run a 30-minute Express or 2.5-hour Standard discovery.",
                    _cellFont,
                    emptyRect,
                    DarkTheme.TextSecondary,
                    TextFormatFlags.HorizontalCenter | TextFormatFlags.VerticalCenter | TextFormatFlags.WordBreak | TextFormatFlags.NoPrefix);
                return;
            }

            // Summary pills next to title
            string summaryText = BuildCcdSummaryText();
            Rectangle sumRect = new Rectangle(210, 11, 520, 22);
            TextRenderer.DrawText(g, summaryText, _badgeFont, sumRect, DarkTheme.AccentCyan, TextFormatFlags.Left | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.EndEllipsis | TextFormatFlags.NoPrefix);

            Rectangle hintRect = new Rectangle(Width - 320, 11, 304, 22);
            TextRenderer.DrawText(g, "Use - / + to nudge individual cores", _cellFont, hintRect, DarkTheme.TextMuted, TextFormatFlags.Right | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.NoPrefix);

            using (Pen divPen = new Pen(DarkTheme.Border, 1))
            {
                g.DrawLine(divPen, 14, 40, Width - 14, 40);
            }

            bool splitTwoCols = _cores.Count > 8;
            if (!splitTwoCols)
            {
                DrawCoreTable(g, _cores, 0, _cores.Count, new Rectangle(14, 46, Width - 28, Height - 56), false);
            }
            else
            {
                int half = (_cores.Count + 1) / 2;
                int colW = (Width - 44) / 2;
                DrawCoreTable(g, _cores, 0, half, new Rectangle(14, 46, colW, Height - 56), true);
                DrawCoreTable(g, _cores, half, _cores.Count - half, new Rectangle(14 + colW + 16, 46, colW, Height - 56), true);
            }
        }

        private string BuildCcdSummaryText()
        {
            if (_cores.Count == 0) return string.Empty;
            if (!_isDualCcd)
            {
                double sum = 0;
                for (int i = 0; i < _cores.Count; i++) sum += GetPreviewEffectiveCo(_cores[i]);
                return string.Format(CultureInfo.InvariantCulture, "{0} Cores  •  Avg {1:F1} CO", _cores.Count, sum / _cores.Count);
            }

            double sum0 = 0, sum1 = 0;
            int cnt0 = 0, cnt1 = 0;
            for (int i = 0; i < _cores.Count; i++)
            {
                int val = GetPreviewEffectiveCo(_cores[i]);
                if (_cores[i].Ccd == 0) { sum0 += val; cnt0++; }
                else { sum1 += val; cnt1++; }
            }
            string c0Name = _isX3d ? "CCD0 V-Cache" : "CCD0";
            string c1Name = _isX3d ? "CCD1 Freq" : "CCD1";
            double avg0 = cnt0 > 0 ? sum0 / cnt0 : 0.0;
            double avg1 = cnt1 > 0 ? sum1 / cnt1 : 0.0;
            return string.Format(CultureInfo.InvariantCulture, "{0} avg {1:F1}   |   {2} avg {3:F1}", c0Name, avg0, c1Name, avg1);
        }

        private void DrawCoreTable(Graphics g, List<CoreRecord> list, int startIndex, int count, Rectangle area, bool compact)
        {
            int headerH = 24;
            int maxRows = Math.Max(1, count);
            int rowH = Math.Min(32, Math.Max(26, (area.Height - headerH) / maxRows));

            // Column x offsets & widths
            int xCore = area.X + 4;
            int wCore = compact ? 38 : 66;

            int xCcd = xCore + wCore;
            int wCcd = compact ? 74 : 132;

            int xCppc = xCcd + wCcd;
            int wCppc = compact ? 38 : 68;

            int xDisc = xCppc + wCppc;
            int wDisc = compact ? 48 : 90;

            int xNudge = xDisc + wDisc;
            int wNudge = compact ? 84 : 122;

            int xActive = xNudge + wNudge;
            int wActive = compact ? 52 : 92;

            int xBar = xActive + wActive;
            int wBar = compact ? Math.Max(60, area.Right - xBar - 66) : Math.Max(140, area.Right - xBar - 122);

            int xBios = xBar + wBar + 6;
            int wBios = Math.Max(56, area.Right - xBios - 2);

            // Header background
            Rectangle hdrRect = new Rectangle(area.X, area.Y, area.Width, headerH);
            using (SolidBrush hb = new SolidBrush(DarkTheme.BgInput))
            {
                DarkTheme.FillRoundedRect(g, hb, hdrRect, 5);
            }

            DrawHeaderCell(g, "CORE", xCore, area.Y, wCore, headerH, TextFormatFlags.Left);
            DrawHeaderCell(g, "CCD", xCcd, area.Y, wCcd, headerH, TextFormatFlags.Left);
            DrawHeaderCell(g, "CPPC", xCppc, area.Y, wCppc, headerH, TextFormatFlags.HorizontalCenter);
            DrawHeaderCell(g, compact ? "DISC." : "DISCOVERED", xDisc, area.Y, wDisc, headerH, TextFormatFlags.HorizontalCenter);
            DrawHeaderCell(g, "NUDGE", xNudge, area.Y, wNudge, headerH, TextFormatFlags.HorizontalCenter);
            DrawHeaderCell(g, "ACTIVE", xActive, area.Y, wActive, headerH, TextFormatFlags.HorizontalCenter);
            DrawHeaderCell(g, "CURVE DEPTH", xBar, area.Y, wBar, headerH, TextFormatFlags.Left);
            DrawHeaderCell(g, "BIOS", xBios, area.Y, wBios, headerH, TextFormatFlags.Right);

            for (int r = 0; r < count; r++)
            {
                int idx = startIndex + r;
                if (idx >= list.Count) break;
                CoreRecord cr = list[idx];
                int ry = area.Y + headerH + (r * rowH) + 2;
                if (ry + rowH > area.Bottom + 4) break;

                if (r % 2 == 1)
                {
                    using (SolidBrush alt = new SolidBrush(Color.FromArgb(14, 255, 255, 255)))
                    {
                        DarkTheme.FillRoundedRect(g, alt, new Rectangle(area.X, ry, area.Width, rowH - 2), 4);
                    }
                }

                int adj = GetCoreAdjust(cr);
                int eff = GetPreviewEffectiveCo(cr);
                bool changed = eff != cr.FinalRecommendedCo;

                // Core label
                string coreTxt = compact
                    ? string.Format(CultureInfo.InvariantCulture, "C{0}", cr.LogicalCore)
                    : string.Format(CultureInfo.InvariantCulture, "Core {0}", cr.LogicalCore);
                TextRenderer.DrawText(g, coreTxt, _cellBoldFont, new Rectangle(xCore, ry, wCore, rowH - 2), DarkTheme.TextPrimary, TextFormatFlags.Left | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.NoPrefix);

                // CCD badge
                Color ccdCol = (cr.Ccd == 0 && _isX3d) ? DarkTheme.AccentPurple : (cr.Ccd == 0 ? DarkTheme.AccentCyan : Color.FromArgb(96, 165, 250));
                string ccdTxt = compact
                    ? (cr.Ccd == 0 && _isX3d ? "CCD0 3D" : (cr.Ccd == 1 && _isX3d ? "CCD1 Freq" : string.Format(CultureInfo.InvariantCulture, "CCD{0}", cr.Ccd)))
                    : cr.CcdLabel;
                Rectangle ccdPill = new Rectangle(xCcd, ry + 4, wCcd - 6, rowH - 10);
                using (SolidBrush cb = new SolidBrush(Color.FromArgb(30, ccdCol)))
                {
                    DarkTheme.FillRoundedRect(g, cb, ccdPill, 4);
                }
                TextRenderer.DrawText(g, ccdTxt, _badgeFont, ccdPill, ccdCol, TextFormatFlags.HorizontalCenter | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.NoPrefix);

                // CPPC rank
                string cppcTxt = cr.CppcPerfRank > 0
                    ? string.Format(CultureInfo.InvariantCulture, "#{0}", cr.CppcPerfRank)
                    : "—";
                Color cppcCol = (cr.CppcPerfRank > 0 && cr.CppcPerfRank <= 2) ? DarkTheme.AccentAmber : DarkTheme.TextSecondary;
                TextRenderer.DrawText(g, cppcTxt, _cellFont, new Rectangle(xCppc, ry, wCppc, rowH - 2), cppcCol, TextFormatFlags.HorizontalCenter | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.NoPrefix);

                // Discovered CO
                TextRenderer.DrawText(g, StateService.FormatSigned(cr.DiscoveredFinalCo), _monoFont, new Rectangle(xDisc, ry, wDisc, rowH - 2), DarkTheme.TextSecondary, TextFormatFlags.HorizontalCenter | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.NoPrefix);

                // Interactive - / + nudge buttons
                int btnSize = Math.Min(21, rowH - 7);
                int btnY = ry + (rowH - 2 - btnSize) / 2;
                int minusX = xNudge + 2;
                int plusX = xNudge + wNudge - btnSize - 4;
                Rectangle minusRect = new Rectangle(minusX, btnY, btnSize, btnSize);
                Rectangle plusRect = new Rectangle(plusX, btnY, btnSize, btnSize);

                int minusHitIdx = _hitButtons.Count;
                _hitButtons.Add(new HitButton { Rect = minusRect, CoreIndex = cr.LogicalCore, Delta = -1 });
                int plusHitIdx = _hitButtons.Count;
                _hitButtons.Add(new HitButton { Rect = plusRect, CoreIndex = cr.LogicalCore, Delta = 1 });

                DrawMiniNudgeButton(g, minusRect, "-", _hoverHitIndex == minusHitIdx);
                DrawMiniNudgeButton(g, plusRect, "+", _hoverHitIndex == plusHitIdx);

                string adjTxt = adj == 0 ? "0" : StateService.FormatSigned(adj);
                Color adjCol = adj == 0 ? DarkTheme.TextMuted : (adj > 0 ? DarkTheme.AccentGreen : DarkTheme.AccentAmber);
                Rectangle adjRect = new Rectangle(minusRect.Right + 1, ry, plusRect.Left - minusRect.Right - 2, rowH - 2);
                TextRenderer.DrawText(g, adjTxt, _monoFont, adjRect, adjCol, TextFormatFlags.HorizontalCenter | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.NoPrefix);

                // Active CO pill
                Color effCol = eff == 0 ? DarkTheme.AccentAmber : (changed ? DarkTheme.AccentCyan : DarkTheme.AccentGreen);
                Rectangle effPill = new Rectangle(xActive + 2, ry + 3, wActive - 6, rowH - 8);
                using (SolidBrush eb = new SolidBrush(Color.FromArgb(changed ? 45 : 28, effCol)))
                {
                    DarkTheme.FillRoundedRect(g, eb, effPill, 5);
                }
                TextRenderer.DrawText(g, StateService.FormatSigned(eff), _monoFont, effPill, effCol, TextFormatFlags.HorizontalCenter | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.NoPrefix);

                // Visual undervolt bar (scaled against -40 max)
                int barH = 8;
                int barY = ry + (rowH - 2 - barH) / 2;
                Rectangle trackRect = new Rectangle(xBar + 2, barY, wBar - 6, barH);
                using (SolidBrush tb = new SolidBrush(DarkTheme.BgInput))
                {
                    DarkTheme.FillRoundedRect(g, tb, trackRect, 4);
                }
                float ratio = Math.Min(1.0f, Math.Abs(eff) / 40.0f);
                int fillW = (int)Math.Round(trackRect.Width * ratio);
                if (fillW > 2)
                {
                    Rectangle fillRect = new Rectangle(trackRect.X, trackRect.Y, fillW, trackRect.Height);
                    using (SolidBrush fb = new SolidBrush(eff < 0 ? effCol : DarkTheme.AccentAmber))
                    {
                        DarkTheme.FillRoundedRect(g, fb, fillRect, 4);
                    }
                }

                // BIOS Entry text
                string biosTxt = StateService.FormatBiosEntry(eff);
                TextRenderer.DrawText(g, biosTxt, _cellFont, new Rectangle(xBios, ry, wBios, rowH - 2), DarkTheme.TextSecondary, TextFormatFlags.Right | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.NoPrefix);
            }
        }

        private void DrawHeaderCell(Graphics g, string text, int x, int y, int w, int h, TextFormatFlags align)
        {
            TextRenderer.DrawText(g, text, _headerFont, new Rectangle(x, y, w, h), DarkTheme.TextMuted, align | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.NoPrefix);
        }

        private void DrawMiniNudgeButton(Graphics g, Rectangle rect, string symbol, bool hovered)
        {
            using (SolidBrush bg = new SolidBrush(hovered ? DarkTheme.AccentCyan : DarkTheme.BgElevated))
            using (Pen border = new Pen(hovered ? DarkTheme.AccentCyan : DarkTheme.BorderBright, 1))
            {
                DarkTheme.FillRoundedRect(g, bg, rect, 4);
                DarkTheme.DrawRoundedRect(g, border, rect, 4);
            }
            TextRenderer.DrawText(g, symbol, _cellBoldFont, rect, hovered ? DarkTheme.BgCanvas : DarkTheme.TextPrimary, TextFormatFlags.HorizontalCenter | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.NoPrefix);
        }

        protected override void Dispose(bool disposing)
        {
            if (disposing)
            {
                _titleFont.Dispose();
                _headerFont.Dispose();
                _cellFont.Dispose();
                _cellBoldFont.Dispose();
                _monoFont.Dispose();
                _badgeFont.Dispose();
            }
            base.Dispose(disposing);
        }
    }

    public sealed class SpeedProfileCard : Control
    {
        private readonly Font _titleFont;
        private readonly Font _timeFont;
        private readonly Font _descFont;
        private readonly Font _badgeFont;
        private bool _hovered;
        private bool _selected;

        public string ProfileKey { get; set; }
        public string DurationText { get; set; }
        public string BufferText { get; set; }
        public string DescriptionText { get; set; }
        public string BadgeText { get; set; }
        public Color BadgeColor { get; set; }

        public bool Selected
        {
            get { return _selected; }
            set { if (_selected != value) { _selected = value; Invalidate(); } }
        }

        public SpeedProfileCard()
        {
            DoubleBuffered = true;
            SetStyle(ControlStyles.AllPaintingInWmPaint | ControlStyles.OptimizedDoubleBuffer | ControlStyles.UserPaint | ControlStyles.ResizeRedraw, true);
            Cursor = Cursors.Hand;
            ProfileKey = "Standard";
            DurationText = "~2.5 hrs";
            BufferText = "+2 CO Buffer";
            DescriptionText = string.Empty;
            BadgeText = string.Empty;
            BadgeColor = DarkTheme.AccentGreen;

            _titleFont = DarkTheme.CreateFont(17f, FontStyle.Bold);
            _timeFont = DarkTheme.CreateFont(13f, FontStyle.Bold);
            _descFont = DarkTheme.CreateFont(11.5f, FontStyle.Regular);
            _badgeFont = DarkTheme.CreateFont(10f, FontStyle.Bold);
        }

        protected override void OnMouseEnter(EventArgs e)
        {
            _hovered = true;
            Invalidate();
            base.OnMouseEnter(e);
        }

        protected override void OnMouseLeave(EventArgs e)
        {
            _hovered = false;
            Invalidate();
            base.OnMouseLeave(e);
        }

        protected override void OnPaint(PaintEventArgs e)
        {
            Graphics g = e.Graphics;
            g.SmoothingMode = SmoothingMode.AntiAlias;
            g.TextRenderingHint = System.Drawing.Text.TextRenderingHint.ClearTypeGridFit;

            Rectangle card = new Rectangle(1, 1, Width - 3, Height - 3);
            Color bgCol = _selected ? Color.FromArgb(24, 38, 58) : (_hovered ? DarkTheme.BgCardHover : DarkTheme.BgCard);
            Color bdCol = _selected ? DarkTheme.AccentCyan : (_hovered ? DarkTheme.BorderBright : DarkTheme.Border);

            using (SolidBrush bg = new SolidBrush(bgCol))
            using (Pen border = new Pen(bdCol, _selected ? 2.0f : 1.0f))
            {
                DarkTheme.FillRoundedRect(g, bg, card, 10);
                DarkTheme.DrawRoundedRect(g, border, card, 10);
            }

            if (!string.IsNullOrEmpty(BadgeText))
            {
                Rectangle badgeRect = new Rectangle(14, 12, Width - 28, 20);
                using (SolidBrush bb = new SolidBrush(Color.FromArgb(34, BadgeColor)))
                {
                    DarkTheme.FillRoundedRect(g, bb, new Rectangle(14, 12, Math.Min(Width - 28, 146), 20), 5);
                }
                TextRenderer.DrawText(g, BadgeText, _badgeFont, new Rectangle(18, 12, Math.Min(Width - 36, 140), 20), BadgeColor, TextFormatFlags.Left | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.NoPrefix);
            }

            TextRenderer.DrawText(g, ProfileKey, _titleFont, new Rectangle(14, 38, Width - 28, 26), DarkTheme.TextPrimary, TextFormatFlags.Left | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.NoPrefix);
            TextRenderer.DrawText(g, DurationText, _timeFont, new Rectangle(14, 66, Width - 28, 22), DarkTheme.AccentCyan, TextFormatFlags.Left | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.NoPrefix);
            TextRenderer.DrawText(g, BufferText, _badgeFont, new Rectangle(14, 88, Width - 28, 18), DarkTheme.TextSecondary, TextFormatFlags.Left | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.NoPrefix);
            TextRenderer.DrawText(g, DescriptionText, _descFont, new Rectangle(14, 110, Width - 28, Height - 120), DarkTheme.TextMuted, TextFormatFlags.Left | TextFormatFlags.Top | TextFormatFlags.WordBreak | TextFormatFlags.NoPrefix);
        }

        protected override void Dispose(bool disposing)
        {
            if (disposing)
            {
                _titleFont.Dispose();
                _timeFont.Dispose();
                _descFont.Dispose();
                _badgeFont.Dispose();
            }
            base.Dispose(disposing);
        }
    }

    public sealed class QrDisplayControl : Control
    {
        private bool[,] _matrix;
        private readonly Font _emptyFont;

        public QrDisplayControl()
        {
            DoubleBuffered = true;
            SetStyle(ControlStyles.AllPaintingInWmPaint | ControlStyles.OptimizedDoubleBuffer | ControlStyles.UserPaint | ControlStyles.ResizeRedraw, true);
            _emptyFont = DarkTheme.CreateFont(11.5f, FontStyle.Regular);
        }

        public void SetPayload(string payload)
        {
            if (string.IsNullOrEmpty(payload))
            {
                _matrix = null;
            }
            else
            {
                try
                {
                    _matrix = QrMatrix.Encode(payload);
                }
                catch
                {
                    _matrix = null;
                }
            }
            Invalidate();
        }

        protected override void OnPaint(PaintEventArgs e)
        {
            Graphics g = e.Graphics;
            g.Clear(DarkTheme.BgCard);
            if (_matrix == null)
            {
                using (SolidBrush b = new SolidBrush(DarkTheme.BgInput))
                using (Pen p = new Pen(DarkTheme.Border, 1))
                {
                    Rectangle r = new Rectangle(2, 2, Width - 5, Height - 5);
                    DarkTheme.FillRoundedRect(g, b, r, 8);
                    DarkTheme.DrawRoundedRect(g, p, r, 8);
                }
                TextRenderer.DrawText(g, "Complete a tune to generate\nPhone BIOS QR Code", _emptyFont, ClientRectangle, DarkTheme.TextMuted, TextFormatFlags.HorizontalCenter | TextFormatFlags.VerticalCenter | TextFormatFlags.WordBreak | TextFormatFlags.NoPrefix);
                return;
            }

            Rectangle frame = new Rectangle(0, 0, Width - 1, Height - 1);
            using (SolidBrush white = new SolidBrush(Color.White))
            {
                DarkTheme.FillRoundedRect(g, white, frame, 8);
            }
            QrMatrix.RenderToGraphics(g, new Rectangle(6, 6, Width - 12, Height - 12), _matrix, 2);
        }

        protected override void Dispose(bool disposing)
        {
            if (disposing)
            {
                _emptyFont.Dispose();
            }
            base.Dispose(disposing);
        }
    }

    public sealed class HistoryCopyEventArgs : EventArgs
    {
        public RunHistoryEntry Entry { get; private set; }

        public HistoryCopyEventArgs(RunHistoryEntry entry)
        {
            Entry = entry;
        }
    }

    public sealed class TuneHistoryControl : Control
    {
        private struct RowCopyHit
        {
            public Rectangle Rect;
            public RunHistoryEntry Entry;
        }

        private readonly Font _titleFont;
        private readonly Font _headerFont;
        private readonly Font _cellFont;
        private readonly Font _monoFont;
        private readonly Font _btnFont;
        private readonly List<RowCopyHit> _copyHits;
        private List<RunHistoryEntry> _entries;
        private int _hoverHit;

        public event EventHandler<HistoryCopyEventArgs> CopyBiosClicked;

        public TuneHistoryControl()
        {
            DoubleBuffered = true;
            SetStyle(ControlStyles.AllPaintingInWmPaint | ControlStyles.OptimizedDoubleBuffer | ControlStyles.UserPaint | ControlStyles.ResizeRedraw, true);
            _titleFont = DarkTheme.CreateFont(13.5f, FontStyle.Bold);
            _headerFont = DarkTheme.CreateFont(10.5f, FontStyle.Bold);
            _cellFont = DarkTheme.CreateFont(11.5f, FontStyle.Regular);
            _monoFont = DarkTheme.CreateMonoFont(11f, FontStyle.Regular);
            _btnFont = DarkTheme.CreateFont(10.5f, FontStyle.Bold);
            _copyHits = new List<RowCopyHit>();
            _entries = new List<RunHistoryEntry>();
            _hoverHit = -1;
        }

        public void SetEntries(List<RunHistoryEntry> entries)
        {
            _entries = entries ?? new List<RunHistoryEntry>();
            _hoverHit = -1;
            Invalidate();
        }

        protected override void OnMouseMove(MouseEventArgs e)
        {
            int found = -1;
            for (int i = 0; i < _copyHits.Count; i++)
            {
                if (_copyHits[i].Rect.Contains(e.Location))
                {
                    found = i;
                    break;
                }
            }
            if (found != _hoverHit)
            {
                _hoverHit = found;
                Cursor = found >= 0 ? Cursors.Hand : Cursors.Default;
                Invalidate();
            }
            base.OnMouseMove(e);
        }

        protected override void OnMouseLeave(EventArgs e)
        {
            if (_hoverHit != -1)
            {
                _hoverHit = -1;
                Cursor = Cursors.Default;
                Invalidate();
            }
            base.OnMouseLeave(e);
        }

        protected override void OnMouseClick(MouseEventArgs e)
        {
            if (e.Button == MouseButtons.Left)
            {
                for (int i = 0; i < _copyHits.Count; i++)
                {
                    if (_copyHits[i].Rect.Contains(e.Location))
                    {
                        EventHandler<HistoryCopyEventArgs> handler = CopyBiosClicked;
                        if (handler != null)
                        {
                            handler(this, new HistoryCopyEventArgs(_copyHits[i].Entry));
                        }
                        return;
                    }
                }
            }
            base.OnMouseClick(e);
        }

        protected override void OnPaint(PaintEventArgs e)
        {
            Graphics g = e.Graphics;
            g.SmoothingMode = SmoothingMode.AntiAlias;
            g.TextRenderingHint = System.Drawing.Text.TextRenderingHint.ClearTypeGridFit;
            _copyHits.Clear();

            Rectangle card = new Rectangle(0, 0, Width - 1, Height - 1);
            using (SolidBrush bg = new SolidBrush(DarkTheme.BgCard))
            using (Pen border = new Pen(DarkTheme.Border, 1))
            {
                DarkTheme.FillRoundedRect(g, bg, card, 10);
                DarkTheme.DrawRoundedRect(g, border, card, 10);
            }

            string hdr = string.Format(CultureInfo.InvariantCulture, "Saved Local Tune History ({0})", _entries.Count);
            TextRenderer.DrawText(g, hdr, _titleFont, new Rectangle(16, 10, 420, 24), DarkTheme.TextPrimary, TextFormatFlags.Left | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.NoPrefix);

            using (Pen div = new Pen(DarkTheme.Border, 1))
            {
                g.DrawLine(div, 14, 38, Width - 14, 38);
            }

            int xDate = 16, wDate = 114;
            int xCpu = xDate + wDate, wCpu = 186;
            int xProf = xCpu + wCpu, wProf = 90;
            int xAvg = xProf + wProf, wAvg = 68;
            int xMap = xAvg + wAvg, wMap = Math.Max(180, Width - (xAvg + wAvg) - 246);
            int xSoak = xMap + wMap, wSoak = 64;
            int xRank = xSoak + wSoak, wRank = 92;
            int xAct = xRank + wRank, wAct = 78;

            Rectangle hdrBar = new Rectangle(14, 44, Width - 28, 24);
            using (SolidBrush hb = new SolidBrush(DarkTheme.BgInput))
            {
                DarkTheme.FillRoundedRect(g, hb, hdrBar, 5);
            }

            DrawCol(g, "DATE", xDate, 44, wDate, 24, _headerFont, DarkTheme.TextMuted, TextFormatFlags.Left);
            DrawCol(g, "CPU", xCpu, 44, wCpu, 24, _headerFont, DarkTheme.TextMuted, TextFormatFlags.Left);
            DrawCol(g, "PROFILE", xProf, 44, wProf, 24, _headerFont, DarkTheme.TextMuted, TextFormatFlags.Left);
            DrawCol(g, "AVG CO", xAvg, 44, wAvg, 24, _headerFont, DarkTheme.TextMuted, TextFormatFlags.HorizontalCenter);
            DrawCol(g, "PER-CORE MAP", xMap, 44, wMap, 24, _headerFont, DarkTheme.TextMuted, TextFormatFlags.Left);
            DrawCol(g, "SOAK", xSoak, 44, wSoak, 24, _headerFont, DarkTheme.TextMuted, TextFormatFlags.HorizontalCenter);
            DrawCol(g, "RANK", xRank, 44, wRank, 24, _headerFont, DarkTheme.TextMuted, TextFormatFlags.Left);
            DrawCol(g, "BIOS", xAct, 44, wAct, 24, _headerFont, DarkTheme.TextMuted, TextFormatFlags.HorizontalCenter);

            if (_entries.Count == 0)
            {
                TextRenderer.DrawText(
                    g,
                    "No completed local runs archived yet. Completed Express / Standard / Overnight / FullWeek runs appear here automatically.",
                    _cellFont,
                    new Rectangle(20, 82, Width - 40, Height - 96),
                    DarkTheme.TextMuted,
                    TextFormatFlags.HorizontalCenter | TextFormatFlags.VerticalCenter | TextFormatFlags.WordBreak | TextFormatFlags.NoPrefix);
                return;
            }

            int rowH = 32;
            int maxVisible = Math.Min(_entries.Count, Math.Max(1, (Height - 76) / rowH));
            for (int i = 0; i < maxVisible; i++)
            {
                RunHistoryEntry item = _entries[i];
                int ry = 72 + (i * rowH);
                if (i % 2 == 1)
                {
                    using (SolidBrush alt = new SolidBrush(Color.FromArgb(14, 255, 255, 255)))
                    {
                        DarkTheme.FillRoundedRect(g, alt, new Rectangle(14, ry, Width - 28, rowH - 2), 4);
                    }
                }

                string shortCpu = (item.CpuName ?? "AMD Ryzen AM5").Replace("AMD ", string.Empty).Replace(" Processor", string.Empty);
                string profTxt = string.IsNullOrEmpty(item.UpgradedFromProfile)
                    ? item.ProfileName
                    : string.Format(CultureInfo.InvariantCulture, "{0} (+)", item.ProfileName);
                string avgTxt = string.Format(CultureInfo.InvariantCulture, "{0:F1}", item.AvgFinalCo);
                string soakTxt = string.Format(CultureInfo.InvariantCulture, "{0:F2}h", item.SoakHours);
                string rankTxt = !string.IsNullOrEmpty(item.SiliconTier) && item.SiliconTopPercent.HasValue
                    ? string.Format(CultureInfo.InvariantCulture, "{0} {1:F0}%", item.SiliconTier, item.SiliconTopPercent.Value)
                    : (!string.IsNullOrEmpty(item.SiliconTier) ? item.SiliconTier : "—");

                DrawCol(g, StateService.FormatShortUtc(item.CompletedUtc), xDate, ry, wDate, rowH - 2, _cellFont, DarkTheme.TextSecondary, TextFormatFlags.Left);
                DrawCol(g, shortCpu, xCpu, ry, wCpu - 4, rowH - 2, _cellFont, DarkTheme.TextPrimary, TextFormatFlags.Left);
                DrawCol(g, profTxt, xProf, ry, wProf - 4, rowH - 2, _cellFont, DarkTheme.AccentCyan, TextFormatFlags.Left);
                DrawCol(g, avgTxt, xAvg, ry, wAvg, rowH - 2, _monoFont, DarkTheme.AccentGreen, TextFormatFlags.HorizontalCenter);
                DrawCol(g, item.CoMap, xMap, ry, wMap - 6, rowH - 2, _monoFont, DarkTheme.TextSecondary, TextFormatFlags.Left);
                DrawCol(g, soakTxt, xSoak, ry, wSoak, rowH - 2, _cellFont, DarkTheme.TextSecondary, TextFormatFlags.HorizontalCenter);
                DrawCol(g, rankTxt, xRank, ry, wRank - 4, rowH - 2, _cellFont, DarkTheme.AccentPurple, TextFormatFlags.Left);

                Rectangle btnRect = new Rectangle(xAct + 4, ry + 4, wAct - 10, rowH - 10);
                int hitIdx = _copyHits.Count;
                _copyHits.Add(new RowCopyHit { Rect = btnRect, Entry = item });
                bool hov = (_hoverHit == hitIdx);

                using (SolidBrush bb = new SolidBrush(hov ? DarkTheme.AccentCyan : DarkTheme.BgElevated))
                using (Pen bp = new Pen(hov ? DarkTheme.AccentCyan : DarkTheme.BorderBright, 1))
                {
                    DarkTheme.FillRoundedRect(g, bb, btnRect, 5);
                    DarkTheme.DrawRoundedRect(g, bp, btnRect, 5);
                }
                TextRenderer.DrawText(g, "Copy BIOS", _btnFont, btnRect, hov ? DarkTheme.BgCanvas : DarkTheme.TextPrimary, TextFormatFlags.HorizontalCenter | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.NoPrefix);
            }
        }

        private static void DrawCol(Graphics g, string text, int x, int y, int w, int h, Font font, Color color, TextFormatFlags align)
        {
            TextRenderer.DrawText(g, text ?? string.Empty, font, new Rectangle(x, y, w, h), color, align | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.EndEllipsis | TextFormatFlags.NoPrefix);
        }

        protected override void Dispose(bool disposing)
        {
            if (disposing)
            {
                _titleFont.Dispose();
                _headerFont.Dispose();
                _cellFont.Dispose();
                _monoFont.Dispose();
                _btnFont.Dispose();
            }
            base.Dispose(disposing);
        }
    }
}
