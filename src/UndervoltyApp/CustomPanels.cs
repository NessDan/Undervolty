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
        private int _pressedHitIndex;
        private string _activeProfileLabel;
        private bool _simpleMode;

        public event EventHandler<CoreNudgeEventArgs> CoreNudged;

        public bool SimpleMode
        {
            get { return _simpleMode; }
            set
            {
                if (_simpleMode != value)
                {
                    _simpleMode = value;
                    Invalidate();
                }
            }
        }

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
            _pressedHitIndex = -1;
        }

        public void SetData(List<CoreRecord> cores, int pendingSafetyAddCo, Dictionary<int, int> pendingCoreAdjust, bool isDualCcd, bool isX3d, bool stockOverridePreview)
        {
            SetData(cores, pendingSafetyAddCo, pendingCoreAdjust, isDualCcd, isX3d, stockOverridePreview, string.Empty);
        }

        public void SetData(List<CoreRecord> cores, int pendingSafetyAddCo, Dictionary<int, int> pendingCoreAdjust, bool isDualCcd, bool isX3d, bool stockOverridePreview, string activeProfileLabel)
        {
            _cores = cores ?? new List<CoreRecord>();
            _pendingSafetyAddCo = pendingSafetyAddCo;
            _pendingCoreAdjust = pendingCoreAdjust ?? new Dictionary<int, int>();
            _isDualCcd = isDualCcd || _cores.Count > 8;
            _isX3d = isX3d;
            _stockOverridePreview = stockOverridePreview;
            _activeProfileLabel = activeProfileLabel ?? string.Empty;
            _hoverHitIndex = -1;
            _pressedHitIndex = -1;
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
            if (_hoverHitIndex != -1 || _pressedHitIndex != -1)
            {
                _hoverHitIndex = -1;
                _pressedHitIndex = -1;
                Cursor = Cursors.Default;
                Invalidate();
            }
            base.OnMouseLeave(e);
        }

        protected override void OnMouseDown(MouseEventArgs e)
        {
            if (e.Button == MouseButtons.Left)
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
                if (found != _pressedHitIndex)
                {
                    _pressedHitIndex = found;
                    Invalidate();
                }
            }
            base.OnMouseDown(e);
        }

        protected override void OnMouseUp(MouseEventArgs e)
        {
            if (_pressedHitIndex != -1)
            {
                _pressedHitIndex = -1;
                Invalidate();
            }
            base.OnMouseUp(e);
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
            Rectangle titleRect = new Rectangle(16, 10, 178, 24);
            TextRenderer.DrawText(g, "Per-Core Curve Matrix", _titleFont, titleRect, DarkTheme.TextPrimary, TextFormatFlags.Left | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.NoPrefix);

            if (_cores.Count == 0)
            {
                Rectangle emptyRect = new Rectangle(20, 70, Width - 40, Height - 100);
                string emptyMsg = _simpleMode
                    ? "No tune saved yet — open Setup Guide or Tune."
                    : "No per-core Curve Optimizer tune saved yet.\nRestore from Cloud Vault / Portable Folder above, or open Tune to run discovery.";
                TextRenderer.DrawText(
                    g,
                    emptyMsg,
                    _cellFont,
                    emptyRect,
                    DarkTheme.TextSecondary,
                    TextFormatFlags.HorizontalCenter | TextFormatFlags.VerticalCenter | TextFormatFlags.WordBreak | TextFormatFlags.NoPrefix);
                return;
            }

            // Summary pills next to title
            string summaryText = BuildCcdSummaryText();
            int sumWidth = string.IsNullOrEmpty(_activeProfileLabel) ? 520 : 254;
            Rectangle sumRect = new Rectangle(196, 11, sumWidth, 22);
            TextRenderer.DrawText(g, summaryText, _badgeFont, sumRect, DarkTheme.AccentCyan, TextFormatFlags.Left | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.EndEllipsis | TextFormatFlags.NoPrefix);

            if (!string.IsNullOrEmpty(_activeProfileLabel))
            {
                string pillText = "Saved: " + _activeProfileLabel;
                Size measured = TextRenderer.MeasureText(g, pillText, _badgeFont, new Size(332, 22), TextFormatFlags.NoPrefix);
                int pillW = Math.Min(336, Math.Max(120, measured.Width + 24));
                Rectangle pillRect = new Rectangle(456, 10, pillW, 24);
                using (SolidBrush pb = new SolidBrush(Color.FromArgb(30, DarkTheme.AccentGreen)))
                using (Pen pp = new Pen(Color.FromArgb(145, DarkTheme.AccentGreen), 1))
                using (SolidBrush dot = new SolidBrush(DarkTheme.AccentGreen))
                {
                    DarkTheme.FillRoundedRect(g, pb, pillRect, 12);
                    DarkTheme.DrawRoundedRect(g, pp, pillRect, 12);
                    g.FillEllipse(dot, pillRect.X + 8, pillRect.Y + 9, 6, 6);
                }
                TextRenderer.DrawText(g, pillText, _badgeFont, new Rectangle(pillRect.X + 18, pillRect.Y, pillRect.Width - 24, pillRect.Height), DarkTheme.AccentGreen, TextFormatFlags.Left | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.EndEllipsis | TextFormatFlags.NoPrefix);
            }

            Rectangle hintRect = new Rectangle(Width - 244, 11, 228, 22);
            TextRenderer.DrawText(g, "Use - / + to nudge cores", _cellFont, hintRect, DarkTheme.TextMuted, TextFormatFlags.Right | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.NoPrefix);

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
            return string.Format(CultureInfo.InvariantCulture, "{0} {1:F1}  •  {2} {3:F1}", c0Name, avg0, c1Name, avg1);
        }

        private void DrawCoreTable(Graphics g, List<CoreRecord> list, int startIndex, int count, Rectangle area, bool compact)
        {
            int headerH = 24;
            int maxRows = Math.Max(1, count);
            int rowH = Math.Min(32, Math.Max(26, (area.Height - headerH) / maxRows));

            bool showCppc = !_simpleMode;
            bool showCcd = (!_simpleMode) || _isDualCcd;

            // Column x offsets & widths
            int xCore = area.X + 4;
            int wCore = compact ? 42 : (_simpleMode ? 76 : 66);

            int xCcd = xCore + wCore;
            int wCcd = showCcd ? (compact ? (_simpleMode ? 94 : 74) : 132) : 0;

            int xCppc = xCcd + wCcd;
            int wCppc = showCppc ? (compact ? 38 : 68) : 0;

            int xDisc = xCppc + wCppc;
            int wDisc = compact ? 52 : 96;

            int xNudge = xDisc + wDisc;
            int wNudge = compact ? 86 : 126;

            int xActive = xNudge + wNudge;
            int wActive = compact ? 54 : 96;

            int xBar = xActive + wActive;
            int wBar = compact ? Math.Max(58, area.Right - xBar - 68) : Math.Max(160, area.Right - xBar - 128);

            int xBios = xBar + wBar + 6;
            int wBios = Math.Max(58, area.Right - xBios - 2);

            // Header background
            Rectangle hdrRect = new Rectangle(area.X, area.Y, area.Width, headerH);
            using (SolidBrush hb = new SolidBrush(DarkTheme.BgInput))
            {
                DarkTheme.FillRoundedRect(g, hb, hdrRect, 5);
            }

            DrawHeaderCell(g, "CORE", xCore, area.Y, wCore, headerH, TextFormatFlags.Left);
            if (showCcd)
            {
                DrawHeaderCell(g, "CCD", xCcd, area.Y, wCcd, headerH, TextFormatFlags.Left);
            }
            if (showCppc)
            {
                DrawHeaderCell(g, "CPPC", xCppc, area.Y, wCppc, headerH, TextFormatFlags.HorizontalCenter);
            }
            DrawHeaderCell(g, compact ? "BASE" : (_simpleMode ? "BASE CO" : "DISCOVERED"), xDisc, area.Y, wDisc, headerH, TextFormatFlags.HorizontalCenter);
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

                // CCD badge (shown in Expert mode, or on Dual-CCD chips in Simple mode)
                if (showCcd)
                {
                    Color ccdCol = (cr.Ccd == 0 && _isX3d) ? DarkTheme.AccentPurple : (cr.Ccd == 0 ? DarkTheme.AccentCyan : Color.FromArgb(96, 165, 250));
                    string ccdTxt;
                    if (compact)
                    {
                        if (cr.Ccd == 0 && _isX3d) ccdTxt = _simpleMode ? "CCD0 V-Cache" : "CCD0 3D";
                        else if (cr.Ccd == 1 && _isX3d) ccdTxt = "CCD1 Freq";
                        else ccdTxt = string.Format(CultureInfo.InvariantCulture, "CCD{0}", cr.Ccd);
                    }
                    else
                    {
                        ccdTxt = cr.CcdLabel;
                    }
                    Rectangle ccdPill = new Rectangle(xCcd, ry + 4, wCcd - 6, rowH - 10);
                    using (SolidBrush cb = new SolidBrush(Color.FromArgb(30, ccdCol)))
                    {
                        DarkTheme.FillRoundedRect(g, cb, ccdPill, 4);
                    }
                    DarkTheme.DrawCenteredPillText(g, ccdTxt, _badgeFont, ccdPill, ccdCol, TextFormatFlags.EndEllipsis);
                }

                // CPPC rank (Expert mode only)
                if (showCppc)
                {
                    string cppcTxt = cr.CppcPerfRank > 0
                        ? string.Format(CultureInfo.InvariantCulture, "#{0}", cr.CppcPerfRank)
                        : "—";
                    Color cppcCol = (cr.CppcPerfRank > 0 && cr.CppcPerfRank <= 2) ? DarkTheme.AccentAmber : DarkTheme.TextSecondary;
                    TextRenderer.DrawText(g, cppcTxt, _cellFont, new Rectangle(xCppc, ry, wCppc, rowH - 2), cppcCol, TextFormatFlags.HorizontalCenter | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.NoPrefix);
                }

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

                DrawMiniNudgeButton(g, minusRect, "-", _hoverHitIndex == minusHitIdx, _pressedHitIndex == minusHitIdx);
                DrawMiniNudgeButton(g, plusRect, "+", _hoverHitIndex == plusHitIdx, _pressedHitIndex == plusHitIdx);

                string adjTxt = adj == 0 ? "0" : StateService.FormatSigned(adj);
                Color adjCol = adj == 0 ? DarkTheme.TextMuted : (adj > 0 ? DarkTheme.AccentGreen : DarkTheme.AccentAmber);
                Rectangle adjRect = new Rectangle(minusRect.Right + 1, ry, plusRect.Left - minusRect.Right - 2, rowH - 2);
                TextRenderer.DrawText(g, adjTxt, _monoFont, adjRect, adjCol, TextFormatFlags.HorizontalCenter | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.NoPrefix);

                // Active CO pill
                Color effCol = eff == 0 ? DarkTheme.AccentAmber : (changed ? DarkTheme.AccentCyan : DarkTheme.AccentGreen);
                Rectangle effPill = new Rectangle(xActive + 3, ry + 3, wActive - 6, rowH - 8);
                using (SolidBrush eb = new SolidBrush(Color.FromArgb(changed ? 45 : 28, effCol)))
                {
                    DarkTheme.FillRoundedRect(g, eb, effPill, 5);
                }
                DarkTheme.DrawCenteredPillText(g, StateService.FormatSigned(eff), _monoFont, effPill, effCol);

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

        private void DrawMiniNudgeButton(Graphics g, Rectangle rect, string symbol, bool hovered, bool pressed)
        {
            Rectangle drawRect = pressed ? new Rectangle(rect.X, rect.Y + 1, rect.Width, rect.Height) : rect;
            Color bgCol = pressed
                ? DarkTheme.BlendColor(DarkTheme.AccentCyan, Color.Black, 0.22f)
                : (hovered ? DarkTheme.AccentCyan : DarkTheme.BgElevated);
            Color bdCol = (pressed || hovered) ? DarkTheme.AccentCyan : DarkTheme.BorderBright;
            using (SolidBrush bg = new SolidBrush(bgCol))
            using (Pen border = new Pen(bdCol, 1))
            {
                DarkTheme.FillRoundedRect(g, bg, drawRect, 4);
                DarkTheme.DrawRoundedRect(g, border, drawRect, 4);
            }
            DarkTheme.DrawCenteredPillText(g, symbol, _cellBoldFont, drawRect, (pressed || hovered) ? DarkTheme.BgCanvas : DarkTheme.TextPrimary);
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
        private readonly Font _simpleTitleFont;
        private readonly Font _simpleTimeFont;
        private readonly Font _simpleSubFont;
        private readonly Font _checkFont;
        private bool _hovered;
        private bool _pressed;
        private bool _selected;
        private bool _simpleMode;
        private bool _isCompletedLocked;
        private bool _isCurrentActiveTier;

        public string ProfileKey { get; set; }
        public string DisplayTitle { get; set; }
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

        public bool SimpleMode
        {
            get { return _simpleMode; }
            set
            {
                if (_simpleMode != value)
                {
                    _simpleMode = value;
                    Cursor = (_simpleMode && _isCompletedLocked) ? Cursors.Default : Cursors.Hand;
                    Invalidate();
                }
            }
        }

        public bool IsCompletedLocked
        {
            get { return _isCompletedLocked; }
            set
            {
                if (_isCompletedLocked != value)
                {
                    _isCompletedLocked = value;
                    if (_isCompletedLocked)
                    {
                        _hovered = false;
                        _pressed = false;
                    }
                    Cursor = (_simpleMode && _isCompletedLocked) ? Cursors.Default : Cursors.Hand;
                    Invalidate();
                }
            }
        }

        public bool IsCurrentActiveTier
        {
            get { return _isCurrentActiveTier; }
            set { if (_isCurrentActiveTier != value) { _isCurrentActiveTier = value; Invalidate(); } }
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
            _simpleTitleFont = DarkTheme.CreateFont(19f, FontStyle.Bold);
            _simpleTimeFont = DarkTheme.CreateFont(15f, FontStyle.Bold);
            _simpleSubFont = DarkTheme.CreateFont(12.5f, FontStyle.Regular);
            _checkFont = DarkTheme.CreateFont(11.5f, FontStyle.Bold);
        }

        protected override void OnMouseEnter(EventArgs e)
        {
            if (!(_simpleMode && _isCompletedLocked))
            {
                _hovered = true;
                Invalidate();
            }
            base.OnMouseEnter(e);
        }

        protected override void OnMouseLeave(EventArgs e)
        {
            if (_hovered || _pressed)
            {
                _hovered = false;
                _pressed = false;
                Invalidate();
            }
            base.OnMouseLeave(e);
        }

        protected override void OnMouseDown(MouseEventArgs e)
        {
            if (e.Button == MouseButtons.Left && !(_simpleMode && _isCompletedLocked))
            {
                _pressed = true;
                Invalidate();
            }
            base.OnMouseDown(e);
        }

        protected override void OnMouseUp(MouseEventArgs e)
        {
            if (_pressed)
            {
                _pressed = false;
                Invalidate();
            }
            base.OnMouseUp(e);
        }

        protected override void OnPaint(PaintEventArgs e)
        {
            Graphics g = e.Graphics;
            g.SmoothingMode = SmoothingMode.AntiAlias;
            g.TextRenderingHint = System.Drawing.Text.TextRenderingHint.ClearTypeGridFit;

            if (_simpleMode)
            {
                PaintSimpleCard(g);
                return;
            }

            int py = _pressed ? 1 : 0;
            Rectangle card = new Rectangle(1, 1 + py, Width - 3, Height - 4);
            Color bgCol;
            Color bdCol;
            float bdWidth = _selected ? 2.0f : (_hovered || _pressed ? 1.5f : 1.0f);
            if (_selected)
            {
                bgCol = _pressed ? Color.FromArgb(18, 30, 48) : (_hovered ? Color.FromArgb(32, 50, 76) : Color.FromArgb(24, 38, 58));
                bdCol = _hovered ? DarkTheme.BlendColor(DarkTheme.AccentCyan, Color.White, 0.32f) : DarkTheme.AccentCyan;
            }
            else
            {
                bgCol = _pressed ? DarkTheme.BgElevated : (_hovered ? DarkTheme.BgCardHover : DarkTheme.BgCard);
                bdCol = _pressed ? DarkTheme.AccentCyan : (_hovered ? Color.FromArgb(145, DarkTheme.AccentCyan) : DarkTheme.Border);
            }

            if (_hovered && !_pressed)
            {
                using (Pen halo = new Pen(Color.FromArgb(_selected ? 45 : 28, DarkTheme.AccentCyan), 1.0f))
                {
                    DarkTheme.DrawRoundedRect(g, halo, new Rectangle(0, 0, Width - 1, Height - 2), 11);
                }
            }

            using (SolidBrush bg = new SolidBrush(bgCol))
            using (Pen border = new Pen(bdCol, bdWidth))
            {
                DarkTheme.FillRoundedRect(g, bg, card, 10);
                DarkTheme.DrawRoundedRect(g, border, card, 10);
            }

            bool hasBuffer = !string.IsNullOrEmpty(BufferText);
            if (!string.IsNullOrEmpty(BadgeText))
            {
                Size bSz = TextRenderer.MeasureText(g, BadgeText, _badgeFont, new Size(Width - 36, 20), TextFormatFlags.NoPrefix | TextFormatFlags.NoPadding);
                int bw = Math.Min(Width - 28, Math.Max(78, bSz.Width + 16));
                Rectangle bRect = new Rectangle(14, 12 + py, bw, 20);
                using (SolidBrush bb = new SolidBrush(Color.FromArgb(34, BadgeColor)))
                {
                    DarkTheme.FillRoundedRect(g, bb, bRect, 5);
                }
                DarkTheme.DrawCenteredPillText(g, BadgeText, _badgeFont, bRect, BadgeColor, TextFormatFlags.EndEllipsis);
            }

            string shownTitle = string.IsNullOrEmpty(DisplayTitle) ? ProfileKey : DisplayTitle;
            if (hasBuffer)
            {
                TextRenderer.DrawText(g, shownTitle, _titleFont, new Rectangle(14, 34 + py, Width - 28, 25), DarkTheme.TextPrimary, TextFormatFlags.Left | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.EndEllipsis | TextFormatFlags.NoPrefix);
                TextRenderer.DrawText(g, DurationText, _timeFont, new Rectangle(14, 60 + py, Width - 28, 20), DarkTheme.AccentCyan, TextFormatFlags.Left | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.NoPrefix);
                TextRenderer.DrawText(g, BufferText, _badgeFont, new Rectangle(14, 81 + py, Width - 28, 18), DarkTheme.TextSecondary, TextFormatFlags.Left | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.NoPrefix);
                TextRenderer.DrawText(g, DescriptionText, _descFont, new Rectangle(14, 101 + py, Width - 28, Math.Max(20, Height - 110)), DarkTheme.TextMuted, TextFormatFlags.Left | TextFormatFlags.Top | TextFormatFlags.WordBreak | TextFormatFlags.NoPrefix);
            }
            else
            {
                TextRenderer.DrawText(g, shownTitle, _titleFont, new Rectangle(14, 42 + py, Width - 28, 26), DarkTheme.TextPrimary, TextFormatFlags.Left | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.EndEllipsis | TextFormatFlags.NoPrefix);
                TextRenderer.DrawText(g, DurationText, _timeFont, new Rectangle(14, 70 + py, Width - 28, 22), DarkTheme.AccentCyan, TextFormatFlags.Left | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.NoPrefix);
                TextRenderer.DrawText(g, DescriptionText, _descFont, new Rectangle(14, 98 + py, Width - 28, Math.Max(26, Height - 108)), DarkTheme.TextSecondary, TextFormatFlags.Left | TextFormatFlags.Top | TextFormatFlags.WordBreak | TextFormatFlags.NoPrefix);
            }
        }

        private void PaintSimpleCard(Graphics g)
        {
            int py = (!_isCompletedLocked && _pressed) ? 1 : 0;
            Rectangle card = new Rectangle(1, 1 + py, Width - 3, Height - 4);

            Color bgCol;
            Color bdCol;
            float bdW;
            if (_isCompletedLocked)
            {
                bgCol = _isCurrentActiveTier
                    ? DarkTheme.BlendColor(DarkTheme.BgCard, DarkTheme.AccentGreen, 0.06f)
                    : DarkTheme.BgInput;
                bdCol = _isCurrentActiveTier ? Color.FromArgb(105, DarkTheme.AccentGreen) : DarkTheme.Border;
                bdW = _isCurrentActiveTier ? 1.5f : 1.0f;
            }
            else if (_selected)
            {
                bgCol = _pressed ? Color.FromArgb(18, 30, 48) : (_hovered ? Color.FromArgb(28, 46, 70) : Color.FromArgb(20, 35, 56));
                bdCol = _hovered ? DarkTheme.BlendColor(DarkTheme.AccentCyan, Color.White, 0.25f) : DarkTheme.AccentCyan;
                bdW = 2.0f;
            }
            else
            {
                bgCol = _pressed ? DarkTheme.BgElevated : (_hovered ? DarkTheme.BgCardHover : DarkTheme.BgCard);
                bdCol = _pressed ? DarkTheme.AccentCyan : (_hovered ? Color.FromArgb(145, DarkTheme.AccentCyan) : DarkTheme.Border);
                bdW = (_hovered || _pressed) ? 1.5f : 1.0f;
            }

            if (!_isCompletedLocked && (_selected || (_hovered && !_pressed)))
            {
                using (Pen halo = new Pen(Color.FromArgb(_selected ? 40 : 24, DarkTheme.AccentCyan), 1.0f))
                {
                    DarkTheme.DrawRoundedRect(g, halo, new Rectangle(0, py, Width - 1, Height - 2), 14);
                }
            }

            using (SolidBrush bg = new SolidBrush(bgCol))
            using (Pen bd = new Pen(bdCol, bdW))
            {
                DarkTheme.FillRoundedRect(g, bg, card, 13);
                DarkTheme.DrawRoundedRect(g, bd, card, 13);
            }

            if (!string.IsNullOrEmpty(BadgeText))
            {
                Color bAccent = BadgeColor;
                int maxBadgeW = (!_isCompletedLocked && _selected) ? (Width - 52) : (Width - 28);
                Size bSz = TextRenderer.MeasureText(g, BadgeText, _badgeFont, new Size(maxBadgeW, 22), TextFormatFlags.NoPrefix | TextFormatFlags.NoPadding);
                int bw = Math.Min(maxBadgeW, Math.Max(70, bSz.Width + 18));
                Rectangle bRect = new Rectangle(14, 14 + py, bw, 22);
                using (SolidBrush bb = new SolidBrush(Color.FromArgb(30, bAccent)))
                using (Pen bp = new Pen(Color.FromArgb(135, bAccent), 1))
                {
                    DarkTheme.FillRoundedRect(g, bb, bRect, 11);
                    DarkTheme.DrawRoundedRect(g, bp, bRect, 11);
                }
                DarkTheme.DrawCenteredPillText(g, BadgeText, _badgeFont, bRect, bAccent, TextFormatFlags.EndEllipsis);
            }

            if (!_isCompletedLocked && _selected)
            {
                Rectangle chkRect = new Rectangle(Width - 36, 14 + py, 22, 22);
                using (SolidBrush cb = new SolidBrush(DarkTheme.AccentCyan))
                {
                    g.FillEllipse(cb, chkRect);
                }
                DarkTheme.DrawCenteredPillText(g, "✓", _checkFont, chkRect, DarkTheme.BgCanvas);
            }

            Color titleCol = _isCompletedLocked
                ? (_isCurrentActiveTier ? DarkTheme.TextPrimary : DarkTheme.TextSecondary)
                : DarkTheme.TextPrimary;
            Color timeCol = _isCompletedLocked
                ? (_isCurrentActiveTier ? DarkTheme.AccentGreen : DarkTheme.TextMuted)
                : DarkTheme.AccentCyan;
            Color divCol = _isCompletedLocked
                ? (_isCurrentActiveTier ? Color.FromArgb(90, DarkTheme.AccentGreen) : DarkTheme.Border)
                : (_selected ? Color.FromArgb(115, DarkTheme.AccentCyan) : DarkTheme.BorderBright);
            Color subCol = _isCompletedLocked ? DarkTheme.TextMuted : DarkTheme.TextSecondary;

            string shownTitle = string.IsNullOrEmpty(DisplayTitle) ? ProfileKey : DisplayTitle;
            int contentTop = Math.Max(56, (Height - 134) / 2 + 6);
            TextRenderer.DrawText(g, shownTitle, _simpleTitleFont, new Rectangle(12, contentTop + py, Width - 24, 28), titleCol, TextFormatFlags.HorizontalCenter | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.EndEllipsis | TextFormatFlags.NoPrefix);
            TextRenderer.DrawText(g, DurationText ?? string.Empty, _simpleTimeFont, new Rectangle(12, contentTop + 34 + py, Width - 24, 24), timeCol, TextFormatFlags.HorizontalCenter | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.NoPrefix);

            int divW = 42;
            using (Pen div = new Pen(divCol, 1.5f))
            {
                g.DrawLine(div, (Width - divW) / 2, contentTop + 70 + py, (Width + divW) / 2, contentTop + 70 + py);
            }

            TextRenderer.DrawText(g, DescriptionText ?? string.Empty, _simpleSubFont, new Rectangle(16, contentTop + 84 + py, Width - 32, Math.Max(34, Height - contentTop - 96)), subCol, TextFormatFlags.HorizontalCenter | TextFormatFlags.Top | TextFormatFlags.WordBreak | TextFormatFlags.NoPrefix);
        }

        protected override void Dispose(bool disposing)
        {
            if (disposing)
            {
                _titleFont.Dispose();
                _timeFont.Dispose();
                _descFont.Dispose();
                _badgeFont.Dispose();
                _simpleTitleFont.Dispose();
                _simpleTimeFont.Dispose();
                _simpleSubFont.Dispose();
                _checkFont.Dispose();
            }
            base.Dispose(disposing);
        }
    }

    public sealed class QrDisplayControl : Control
    {
        private bool[,] _matrix;
        private readonly Font _emptyFont;
        private string _emptyText = "Complete a tune to generate\nPhone BIOS QR Code";

        public string EmptyText
        {
            get { return _emptyText; }
            set { _emptyText = value ?? string.Empty; Invalidate(); }
        }

        public bool HasMatrix
        {
            get { return _matrix != null; }
        }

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
                TextRenderer.DrawText(g, _emptyText, _emptyFont, ClientRectangle, DarkTheme.TextMuted, TextFormatFlags.HorizontalCenter | TextFormatFlags.VerticalCenter | TextFormatFlags.WordBreak | TextFormatFlags.NoPrefix);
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
        private struct RowActionHit
        {
            public Rectangle Rect;
            public RunHistoryEntry Entry;
            public bool IsView;
        }

        private struct HistoryRowHit
        {
            public Rectangle Rect;
            public RunHistoryEntry Entry;
        }

        private readonly Font _titleFont;
        private readonly Font _headerFont;
        private readonly Font _cellFont;
        private readonly Font _monoFont;
        private readonly Font _btnFont;
        private readonly List<RowActionHit> _actionHits;
        private readonly List<HistoryRowHit> _rowHits;
        private List<RunHistoryEntry> _entries;
        private int _hoverHit;
        private int _pressedHit;

        public event EventHandler<HistoryCopyEventArgs> CopyBiosClicked;
        public event EventHandler<HistoryCopyEventArgs> ViewHistoryClicked;

        public TuneHistoryControl()
        {
            DoubleBuffered = true;
            SetStyle(ControlStyles.AllPaintingInWmPaint | ControlStyles.OptimizedDoubleBuffer | ControlStyles.UserPaint | ControlStyles.ResizeRedraw, true);
            _titleFont = DarkTheme.CreateFont(13.5f, FontStyle.Bold);
            _headerFont = DarkTheme.CreateFont(10.5f, FontStyle.Bold);
            _cellFont = DarkTheme.CreateFont(11.5f, FontStyle.Regular);
            _monoFont = DarkTheme.CreateMonoFont(11f, FontStyle.Regular);
            _btnFont = DarkTheme.CreateFont(10.5f, FontStyle.Bold);
            _actionHits = new List<RowActionHit>();
            _rowHits = new List<HistoryRowHit>();
            _entries = new List<RunHistoryEntry>();
            _hoverHit = -1;
            _pressedHit = -1;
        }

        public void SetEntries(List<RunHistoryEntry> entries)
        {
            _entries = entries ?? new List<RunHistoryEntry>();
            _hoverHit = -1;
            _pressedHit = -1;
            Invalidate();
        }

        protected override void OnMouseMove(MouseEventArgs e)
        {
            int found = -1;
            for (int i = 0; i < _actionHits.Count; i++)
            {
                if (_actionHits[i].Rect.Contains(e.Location))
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
            if (_hoverHit != -1 || _pressedHit != -1)
            {
                _hoverHit = -1;
                _pressedHit = -1;
                Cursor = Cursors.Default;
                Invalidate();
            }
            base.OnMouseLeave(e);
        }

        protected override void OnMouseDown(MouseEventArgs e)
        {
            if (e.Button == MouseButtons.Left)
            {
                int found = -1;
                for (int i = 0; i < _actionHits.Count; i++)
                {
                    if (_actionHits[i].Rect.Contains(e.Location))
                    {
                        found = i;
                        break;
                    }
                }
                if (found != _pressedHit)
                {
                    _pressedHit = found;
                    Invalidate();
                }
            }
            base.OnMouseDown(e);
        }

        protected override void OnMouseUp(MouseEventArgs e)
        {
            if (_pressedHit != -1)
            {
                _pressedHit = -1;
                Invalidate();
            }
            base.OnMouseUp(e);
        }

        protected override void OnMouseClick(MouseEventArgs e)
        {
            if (e.Button == MouseButtons.Left)
            {
                for (int i = 0; i < _actionHits.Count; i++)
                {
                    if (_actionHits[i].Rect.Contains(e.Location))
                    {
                        if (_actionHits[i].IsView)
                        {
                            EventHandler<HistoryCopyEventArgs> viewHandler = ViewHistoryClicked;
                            if (viewHandler != null)
                            {
                                viewHandler(this, new HistoryCopyEventArgs(_actionHits[i].Entry));
                            }
                        }
                        else
                        {
                            EventHandler<HistoryCopyEventArgs> copyHandler = CopyBiosClicked;
                            if (copyHandler != null)
                            {
                                copyHandler(this, new HistoryCopyEventArgs(_actionHits[i].Entry));
                            }
                        }
                        return;
                    }
                }
            }
            base.OnMouseClick(e);
        }

        protected override void OnMouseDoubleClick(MouseEventArgs e)
        {
            if (e.Button == MouseButtons.Left)
            {
                for (int i = 0; i < _rowHits.Count; i++)
                {
                    if (_rowHits[i].Rect.Contains(e.Location))
                    {
                        EventHandler<HistoryCopyEventArgs> viewHandler = ViewHistoryClicked;
                        if (viewHandler != null)
                        {
                            viewHandler(this, new HistoryCopyEventArgs(_rowHits[i].Entry));
                        }
                        return;
                    }
                }
            }
            base.OnMouseDoubleClick(e);
        }

        protected override void OnPaint(PaintEventArgs e)
        {
            Graphics g = e.Graphics;
            g.SmoothingMode = SmoothingMode.AntiAlias;
            g.TextRenderingHint = System.Drawing.Text.TextRenderingHint.ClearTypeGridFit;
            _actionHits.Clear();
            _rowHits.Clear();

            Rectangle card = new Rectangle(0, 0, Width - 1, Height - 1);
            using (SolidBrush bg = new SolidBrush(DarkTheme.BgCard))
            using (Pen border = new Pen(DarkTheme.Border, 1))
            {
                DarkTheme.FillRoundedRect(g, bg, card, 10);
                DarkTheme.DrawRoundedRect(g, border, card, 10);
            }

            string hdr = string.Format(CultureInfo.InvariantCulture, "Saved Local Tune History ({0})", _entries.Count);
            TextRenderer.DrawText(g, hdr, _titleFont, new Rectangle(16, 10, 420, 24), DarkTheme.TextPrimary, TextFormatFlags.Left | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.NoPrefix);
            TextRenderer.DrawText(g, "Click View / QR (or double-click a row) to inspect BIOS values, QR, or save to Profiles", _headerFont, new Rectangle(430, 11, Width - 446, 22), DarkTheme.TextMuted, TextFormatFlags.Right | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.EndEllipsis | TextFormatFlags.NoPrefix);

            using (Pen div = new Pen(DarkTheme.Border, 1))
            {
                g.DrawLine(div, 14, 38, Width - 14, 38);
            }

            int xDate = 16, wDate = 112;
            int xCpu = xDate + wDate, wCpu = 178;
            int xProf = xCpu + wCpu, wProf = 86;
            int xAvg = xProf + wProf, wAvg = 64;
            int xMap = xAvg + wAvg, wMap = Math.Max(130, Width - (xAvg + wAvg) - 310);
            int xSoak = xMap + wMap, wSoak = 58;
            int xRank = xSoak + wSoak, wRank = 90;
            int xAct = xRank + wRank, wAct = 148;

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
            DrawCol(g, "ACTIONS", xAct, 44, wAct, 24, _headerFont, DarkTheme.TextMuted, TextFormatFlags.HorizontalCenter);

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
                Rectangle rowBounds = new Rectangle(14, ry, Width - 28, rowH - 2);
                _rowHits.Add(new HistoryRowHit { Rect = rowBounds, Entry = item });

                if (i % 2 == 1)
                {
                    using (SolidBrush alt = new SolidBrush(Color.FromArgb(14, 255, 255, 255)))
                    {
                        DarkTheme.FillRoundedRect(g, alt, rowBounds, 4);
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

                Rectangle viewRect = new Rectangle(xAct + 2, ry + 4, 72, rowH - 10);
                DrawHistoryActionBtn(g, viewRect, "View / QR", DarkTheme.AccentCyan, item, true);

                Rectangle copyRect = new Rectangle(xAct + 78, ry + 4, 62, rowH - 10);
                DrawHistoryActionBtn(g, copyRect, "Copy", DarkTheme.TextSecondary, item, false);
            }
        }

        private void DrawHistoryActionBtn(Graphics g, Rectangle btnRect, string label, Color accent, RunHistoryEntry item, bool isView)
        {
            int hitIdx = _actionHits.Count;
            _actionHits.Add(new RowActionHit { Rect = btnRect, Entry = item, IsView = isView });
            bool hov = (_hoverHit == hitIdx);
            bool prs = (_pressedHit == hitIdx);
            Rectangle drawBtnRect = prs ? new Rectangle(btnRect.X, btnRect.Y + 1, btnRect.Width, btnRect.Height) : btnRect;
            Color btnBg = prs
                ? DarkTheme.BlendColor(accent, Color.Black, 0.22f)
                : (hov ? accent : (isView ? Color.FromArgb(24, accent) : DarkTheme.BgElevated));
            Color btnBd = (prs || hov) ? accent : (isView ? Color.FromArgb(140, accent) : DarkTheme.BorderBright);
            Color txtCol = (prs || hov) ? DarkTheme.BgCanvas : (isView ? accent : DarkTheme.TextPrimary);

            using (SolidBrush bb = new SolidBrush(btnBg))
            using (Pen bp = new Pen(btnBd, 1))
            {
                DarkTheme.FillRoundedRect(g, bb, drawBtnRect, 5);
                DarkTheme.DrawRoundedRect(g, bp, drawBtnRect, 5);
            }
            DarkTheme.DrawCenteredPillText(g, label, _btnFont, drawBtnRect, txtCol);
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

    public sealed class SavedProfileActionEventArgs : EventArgs
    {
        public SavedProfileEntry Profile { get; private set; }
        public SavedProfileRowAction Action { get; private set; }

        public SavedProfileActionEventArgs(SavedProfileEntry profile, SavedProfileRowAction action)
        {
            Profile = profile;
            Action = action;
        }
    }

    public sealed class ProfileVaultControl : Control
    {
        private struct ActionHit
        {
            public Rectangle Rect;
            public SavedProfileEntry Profile;
            public SavedProfileRowAction Action;
            public bool Enabled;
        }

        private struct RowHit
        {
            public Rectangle Rect;
            public int Index;
        }

        private readonly Font _titleFont;
        private readonly Font _headerFont;
        private readonly Font _nameFont;
        private readonly Font _subFont;
        private readonly Font _monoFont;
        private readonly Font _badgeFont;
        private readonly Font _btnFont;
        private readonly Font _simpleNameFont;
        private readonly Font _simpleMetaFont;
        private readonly Font _simpleBtnFont;

        private readonly List<ActionHit> _actionHits;
        private readonly List<RowHit> _rowHits;
        private List<SavedProfileEntry> _profiles;
        private double? _activeAllCoreOps;
        private double? _activeAvgCo;
        private int _selectedIndex;
        private int _scrollOffset;
        private int _hoverActionIndex;
        private int _pressedActionIndex;
        private int _hoverRowIndex;
        private bool _simpleMode;

        public event EventHandler<SavedProfileActionEventArgs> ProfileActionClicked;
        public event EventHandler<SavedProfileEntry> SelectedProfileChanged;

        public bool SimpleMode
        {
            get { return _simpleMode; }
            set
            {
                if (_simpleMode != value)
                {
                    _simpleMode = value;
                    _scrollOffset = 0;
                    _hoverActionIndex = -1;
                    _pressedActionIndex = -1;
                    _hoverRowIndex = -1;
                    Invalidate();
                }
            }
        }

        public SavedProfileEntry SelectedProfile
        {
            get
            {
                if (_profiles != null && _selectedIndex >= 0 && _selectedIndex < _profiles.Count)
                {
                    return _profiles[_selectedIndex];
                }
                return null;
            }
        }

        public ProfileVaultControl()
        {
            DoubleBuffered = true;
            SetStyle(ControlStyles.AllPaintingInWmPaint | ControlStyles.OptimizedDoubleBuffer | ControlStyles.UserPaint | ControlStyles.ResizeRedraw, true);
            BackColor = DarkTheme.BgCanvas;
            _titleFont = DarkTheme.CreateFont(13.5f, FontStyle.Bold);
            _headerFont = DarkTheme.CreateFont(10.5f, FontStyle.Bold);
            _nameFont = DarkTheme.CreateFont(12.5f, FontStyle.Bold);
            _subFont = DarkTheme.CreateFont(11f, FontStyle.Regular);
            _monoFont = DarkTheme.CreateMonoFont(12f, FontStyle.Bold);
            _badgeFont = DarkTheme.CreateFont(10f, FontStyle.Bold);
            _btnFont = DarkTheme.CreateFont(10.5f, FontStyle.Bold);
            _simpleNameFont = DarkTheme.CreateFont(14f, FontStyle.Bold);
            _simpleMetaFont = DarkTheme.CreateFont(12f, FontStyle.Regular);
            _simpleBtnFont = DarkTheme.CreateFont(11.5f, FontStyle.Bold);
            _actionHits = new List<ActionHit>();
            _rowHits = new List<RowHit>();
            _profiles = new List<SavedProfileEntry>();
            _selectedIndex = -1;
            _hoverActionIndex = -1;
            _pressedActionIndex = -1;
            _hoverRowIndex = -1;
        }

        public void SetProfiles(List<SavedProfileEntry> profiles, double? activeAllCoreOps, double? activeAvgCo)
        {
            string prevId = SelectedProfile != null ? SelectedProfile.Id : string.Empty;
            _profiles = profiles ?? new List<SavedProfileEntry>();
            _activeAllCoreOps = activeAllCoreOps;
            _activeAvgCo = activeAvgCo;
            _hoverActionIndex = -1;
            _pressedActionIndex = -1;
            _hoverRowIndex = -1;

            int newSel = -1;
            if (!string.IsNullOrEmpty(prevId))
            {
                for (int i = 0; i < _profiles.Count; i++)
                {
                    if (string.Equals(_profiles[i].Id, prevId, StringComparison.OrdinalIgnoreCase))
                    {
                        newSel = i;
                        break;
                    }
                }
            }
            if (newSel < 0 && _profiles.Count > 0)
            {
                newSel = 0;
            }
            _selectedIndex = newSel;

            int maxVis = GetMaxVisibleRows();
            int maxScroll = Math.Max(0, _profiles.Count - maxVis);
            if (_scrollOffset > maxScroll) _scrollOffset = maxScroll;
            if (_scrollOffset < 0) _scrollOffset = 0;

            Invalidate();
        }

        public bool SelectProfileById(string profileId)
        {
            if (string.IsNullOrEmpty(profileId) || _profiles == null) return false;
            for (int i = 0; i < _profiles.Count; i++)
            {
                if (string.Equals(_profiles[i].Id, profileId, StringComparison.OrdinalIgnoreCase))
                {
                    _selectedIndex = i;
                    int maxVis = GetMaxVisibleRows();
                    if (_selectedIndex < _scrollOffset)
                    {
                        _scrollOffset = _selectedIndex;
                    }
                    else if (_selectedIndex >= _scrollOffset + maxVis)
                    {
                        _scrollOffset = Math.Max(0, _selectedIndex - maxVis + 1);
                    }
                    Invalidate();
                    EventHandler<SavedProfileEntry> selHandler = SelectedProfileChanged;
                    if (selHandler != null)
                    {
                        selHandler(this, SelectedProfile);
                    }
                    return true;
                }
            }
            return false;
        }

        public bool HasEnabledActionForProfile(string profileId, SavedProfileRowAction action)
        {
            if (string.IsNullOrEmpty(profileId)) return false;
            for (int i = 0; i < _actionHits.Count; i++)
            {
                ActionHit h = _actionHits[i];
                if (h.Enabled && h.Action == action && h.Profile != null &&
                    string.Equals(h.Profile.Id, profileId, StringComparison.OrdinalIgnoreCase))
                {
                    return true;
                }
            }
            return false;
        }

        private int GetMaxVisibleRows()
        {
            if (_simpleMode)
            {
                int fits = Math.Max(1, (Height - 8) / 78);
                if (_profiles.Count > fits && ((fits * 78) - 10) > (Height - 24))
                {
                    return Math.Max(1, (Height - 24) / 78);
                }
                return fits;
            }
            return Math.Max(1, (Height - 76) / 48);
        }

        protected override void OnMouseWheel(MouseEventArgs e)
        {
            int maxVis = GetMaxVisibleRows();
            if (_profiles.Count > maxVis)
            {
                int delta = e.Delta > 0 ? -1 : 1;
                int next = Math.Max(0, Math.Min(_profiles.Count - maxVis, _scrollOffset + delta));
                if (next != _scrollOffset)
                {
                    _scrollOffset = next;
                    Invalidate();
                }
            }
            base.OnMouseWheel(e);
        }

        protected override void OnMouseMove(MouseEventArgs e)
        {
            int foundAction = -1;
            for (int i = 0; i < _actionHits.Count; i++)
            {
                if (_actionHits[i].Enabled && _actionHits[i].Rect.Contains(e.Location))
                {
                    foundAction = i;
                    break;
                }
            }
            int foundRow = -1;
            for (int i = 0; i < _rowHits.Count; i++)
            {
                if (_rowHits[i].Rect.Contains(e.Location))
                {
                    foundRow = _rowHits[i].Index;
                    break;
                }
            }
            if (foundAction != _hoverActionIndex || foundRow != _hoverRowIndex)
            {
                _hoverActionIndex = foundAction;
                _hoverRowIndex = foundRow;
                Cursor = (foundAction >= 0 || foundRow >= 0) ? Cursors.Hand : Cursors.Default;
                Invalidate();
            }
            base.OnMouseMove(e);
        }

        protected override void OnMouseLeave(EventArgs e)
        {
            if (_hoverActionIndex != -1 || _pressedActionIndex != -1 || _hoverRowIndex != -1)
            {
                _hoverActionIndex = -1;
                _pressedActionIndex = -1;
                _hoverRowIndex = -1;
                Cursor = Cursors.Default;
                Invalidate();
            }
            base.OnMouseLeave(e);
        }

        protected override void OnMouseDown(MouseEventArgs e)
        {
            if (e.Button == MouseButtons.Left)
            {
                int found = -1;
                for (int i = 0; i < _actionHits.Count; i++)
                {
                    if (_actionHits[i].Enabled && _actionHits[i].Rect.Contains(e.Location))
                    {
                        found = i;
                        break;
                    }
                }
                if (found != _pressedActionIndex)
                {
                    _pressedActionIndex = found;
                    Invalidate();
                }
            }
            base.OnMouseDown(e);
        }

        protected override void OnMouseUp(MouseEventArgs e)
        {
            if (_pressedActionIndex != -1)
            {
                _pressedActionIndex = -1;
                Invalidate();
            }
            base.OnMouseUp(e);
        }

        protected override void OnMouseClick(MouseEventArgs e)
        {
            if (e.Button == MouseButtons.Left)
            {
                for (int i = 0; i < _actionHits.Count; i++)
                {
                    if (_actionHits[i].Rect.Contains(e.Location))
                    {
                        if (_actionHits[i].Enabled)
                        {
                            EventHandler<SavedProfileActionEventArgs> handler = ProfileActionClicked;
                            if (handler != null)
                            {
                                handler(this, new SavedProfileActionEventArgs(_actionHits[i].Profile, _actionHits[i].Action));
                            }
                        }
                        return;
                    }
                }

                for (int i = 0; i < _rowHits.Count; i++)
                {
                    if (_rowHits[i].Rect.Contains(e.Location))
                    {
                        if (_selectedIndex != _rowHits[i].Index)
                        {
                            _selectedIndex = _rowHits[i].Index;
                            Invalidate();
                            EventHandler<SavedProfileEntry> selHandler = SelectedProfileChanged;
                            if (selHandler != null)
                            {
                                selHandler(this, SelectedProfile);
                            }
                        }
                        return;
                    }
                }
            }
            base.OnMouseClick(e);
        }

        protected override void OnMouseDoubleClick(MouseEventArgs e)
        {
            if (e.Button == MouseButtons.Left)
            {
                for (int i = 0; i < _actionHits.Count; i++)
                {
                    if (_actionHits[i].Rect.Contains(e.Location))
                    {
                        return;
                    }
                }
                for (int i = 0; i < _rowHits.Count; i++)
                {
                    if (_rowHits[i].Rect.Contains(e.Location))
                    {
                        int idx = _rowHits[i].Index;
                        if (idx >= 0 && idx < _profiles.Count)
                        {
                            _selectedIndex = idx;
                            Invalidate();
                            EventHandler<SavedProfileActionEventArgs> handler = ProfileActionClicked;
                            if (handler != null)
                            {
                                handler(this, new SavedProfileActionEventArgs(_profiles[idx], SavedProfileRowAction.View));
                            }
                        }
                        return;
                    }
                }
            }
            base.OnMouseDoubleClick(e);
        }

        protected override void OnPaint(PaintEventArgs e)
        {
            Graphics g = e.Graphics;
            g.SmoothingMode = SmoothingMode.AntiAlias;
            g.TextRenderingHint = System.Drawing.Text.TextRenderingHint.ClearTypeGridFit;
            _actionHits.Clear();
            _rowHits.Clear();

            if (_simpleMode)
            {
                PaintSimpleCards(g);
                return;
            }

            Rectangle card = new Rectangle(0, 0, Width - 1, Height - 1);
            using (SolidBrush bg = new SolidBrush(DarkTheme.BgCard))
            using (Pen border = new Pen(DarkTheme.Border, 1))
            {
                DarkTheme.FillRoundedRect(g, bg, card, 10);
                DarkTheme.DrawRoundedRect(g, border, card, 10);
            }

            string title = string.Format(CultureInfo.InvariantCulture, "Saved Profiles Vault ({0})", _profiles.Count);
            TextRenderer.DrawText(g, title, _titleFont, new Rectangle(16, 10, 210, 24), DarkTheme.TextPrimary, TextFormatFlags.Left | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.NoPrefix);

            if (_activeAllCoreOps.HasValue && _activeAllCoreOps.Value > 0.0)
            {
                string baseTxt = _activeAvgCo.HasValue
                    ? string.Format(CultureInfo.InvariantCulture, "Active Baseline: {0:N0} ops/s  •  Avg {1:F1} CO", _activeAllCoreOps.Value, _activeAvgCo.Value)
                    : string.Format(CultureInfo.InvariantCulture, "Active Baseline: {0:N0} ops/s", _activeAllCoreOps.Value);
                TextRenderer.DrawText(g, baseTxt, _badgeFont, new Rectangle(232, 11, 410, 22), DarkTheme.AccentCyan, TextFormatFlags.Left | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.EndEllipsis | TextFormatFlags.NoPrefix);
            }

            string hintTxt = _profiles.Count > GetMaxVisibleRows()
                ? string.Format(CultureInfo.InvariantCulture, "Showing {0}-{1} of {2} (scroll)  •  Double-click or View to inspect", _scrollOffset + 1, Math.Min(_profiles.Count, _scrollOffset + GetMaxVisibleRows()), _profiles.Count)
                : "Double-click or View to inspect / QR  •  Load / +2 Safe to switch";
            TextRenderer.DrawText(g, hintTxt, _subFont, new Rectangle(Width - 400, 11, 384, 22), DarkTheme.TextMuted, TextFormatFlags.Right | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.NoPrefix);

            using (Pen div = new Pen(DarkTheme.Border, 1))
            {
                g.DrawLine(div, 14, 38, Width - 14, 38);
            }

            // Column layout (total 1040px wide, usable 14..1026)
            int xProf = 18, wProf = 278;
            int xCpu = 298, wCpu = 84;
            int xDepth = 386, wDepth = 80;
            int xAvg = 470, wAvg = 64;
            int xOps = 538, wOps = 136;
            int xTemp = 678, wTemp = 56;
            int xCloud = 738, wCloud = 68;
            int xAct = 810, wAct = 216;

            Rectangle hdrBar = new Rectangle(14, 44, Width - 28, 24);
            using (SolidBrush hb = new SolidBrush(DarkTheme.BgInput))
            {
                DarkTheme.FillRoundedRect(g, hb, hdrBar, 5);
            }

            DrawCol(g, "PROFILE & BCLK / NOTES", xProf, 44, wProf, 24, _headerFont, DarkTheme.TextMuted, TextFormatFlags.Left);
            DrawCol(g, "CPU MATCH", xCpu, 44, wCpu, 24, _headerFont, DarkTheme.TextMuted, TextFormatFlags.HorizontalCenter);
            DrawCol(g, "DEPTH", xDepth, 44, wDepth, 24, _headerFont, DarkTheme.TextMuted, TextFormatFlags.Left);
            DrawCol(g, "AVG CO", xAvg, 44, wAvg, 24, _headerFont, DarkTheme.TextMuted, TextFormatFlags.HorizontalCenter);
            DrawCol(g, "ALL-CORE OPS/S", xOps, 44, wOps, 24, _headerFont, DarkTheme.TextMuted, TextFormatFlags.Left);
            DrawCol(g, "PEAK °C", xTemp, 44, wTemp, 24, _headerFont, DarkTheme.TextMuted, TextFormatFlags.HorizontalCenter);
            DrawCol(g, "CLOUD", xCloud, 44, wCloud, 24, _headerFont, DarkTheme.TextMuted, TextFormatFlags.HorizontalCenter);
            DrawCol(g, "ACTIONS", xAct, 44, wAct, 24, _headerFont, DarkTheme.TextMuted, TextFormatFlags.HorizontalCenter);

            if (_profiles.Count == 0)
            {
                TextRenderer.DrawText(
                    g,
                    "No named profiles saved yet.\nClick 'Save Current...' to snapshot your active tune with BCLK / BIOS notes, or 'Import / Code...' to bring in a transfer code or portable tune.",
                    _subFont,
                    new Rectangle(30, 86, Width - 60, Height - 100),
                    DarkTheme.TextSecondary,
                    TextFormatFlags.HorizontalCenter | TextFormatFlags.VerticalCenter | TextFormatFlags.WordBreak | TextFormatFlags.NoPrefix);
                return;
            }

            int rowH = 48;
            int maxVis = GetMaxVisibleRows();
            int endIdx = Math.Min(_profiles.Count, _scrollOffset + maxVis);

            for (int idx = _scrollOffset; idx < endIdx; idx++)
            {
                SavedProfileEntry p = _profiles[idx];
                int visRow = idx - _scrollOffset;
                int ry = 72 + (visRow * rowH);
                Rectangle rowRect = new Rectangle(14, ry, Width - 28, rowH - 3);
                _rowHits.Add(new RowHit { Rect = rowRect, Index = idx });

                bool isSelected = (idx == _selectedIndex);
                if (isSelected)
                {
                    using (SolidBrush sb = new SolidBrush(Color.FromArgb(30, DarkTheme.AccentCyan)))
                    using (Pen sp = new Pen(Color.FromArgb(120, DarkTheme.AccentCyan), 1))
                    {
                        DarkTheme.FillRoundedRect(g, sb, rowRect, 6);
                        DarkTheme.DrawRoundedRect(g, sp, rowRect, 6);
                    }
                    using (SolidBrush bar = new SolidBrush(DarkTheme.AccentCyan))
                    {
                        DarkTheme.FillRoundedRect(g, bar, new Rectangle(rowRect.X + 1, rowRect.Y + 6, 3, rowRect.Height - 12), 2);
                    }
                }
                else if (idx == _hoverRowIndex)
                {
                    using (SolidBrush hbRow = new SolidBrush(Color.FromArgb(20, DarkTheme.AccentCyan)))
                    {
                        DarkTheme.FillRoundedRect(g, hbRow, rowRect, 6);
                    }
                }
                else if (visRow % 2 == 1)
                {
                    using (SolidBrush alt = new SolidBrush(Color.FromArgb(12, 255, 255, 255)))
                    {
                        DarkTheme.FillRoundedRect(g, alt, rowRect, 5);
                    }
                }

                // Col 1: Name (top), BCLK pill + Notes (bottom), vertically centered ACTIVE badge on right
                int nameW = p.IsActiveMatch ? wProf - 60 : wProf - 6;
                DrawCol(g, p.Name, xProf + 2, ry + 3, nameW, 20, _nameFont, DarkTheme.TextPrimary, TextFormatFlags.Left);
                if (p.IsActiveMatch)
                {
                    Rectangle actBadge = new Rectangle(xProf + wProf - 54, ry + 12, 50, 22);
                    using (SolidBrush ab = new SolidBrush(Color.FromArgb(40, DarkTheme.AccentGreen)))
                    using (Pen ap = new Pen(Color.FromArgb(160, DarkTheme.AccentGreen), 1))
                    {
                        DarkTheme.FillRoundedRect(g, ab, actBadge, 5);
                        DarkTheme.DrawRoundedRect(g, ap, actBadge, 5);
                    }
                    DarkTheme.DrawCenteredPillText(g, "ACTIVE", _badgeFont, actBadge, DarkTheme.AccentGreen);
                }

                bool nonStdBclk = Math.Abs(p.BclkMhz - 100.0) >= 0.05;
                Color bclkCol = nonStdBclk ? DarkTheme.AccentPurple : DarkTheme.AccentCyan;
                string bclkTxt = string.Format(CultureInfo.InvariantCulture, "{0:F1} MHz", p.BclkMhz);
                Rectangle bclkPill = new Rectangle(xProf + 2, ry + 23, 64, 18);
                using (SolidBrush bpb = new SolidBrush(Color.FromArgb(32, bclkCol)))
                {
                    DarkTheme.FillRoundedRect(g, bpb, bclkPill, 4);
                }
                DarkTheme.DrawCenteredPillText(g, bclkTxt, _badgeFont, bclkPill, bclkCol);

                string noteLine = !string.IsNullOrEmpty(p.Notes)
                    ? p.Notes
                    : string.Format(CultureInfo.InvariantCulture, "{0} • {1}C", (p.CpuName ?? "AM5").Replace("AMD ", string.Empty).Replace(" Processor", string.Empty), p.PhysicalCores);
                int noteW = p.IsActiveMatch ? (wProf - 132) : (wProf - 76);
                DrawCol(g, noteLine, xProf + 72, ry + 23, noteW, 18, _subFont, DarkTheme.TextSecondary, TextFormatFlags.Left);

                // Col 2: CPU match badge
                Color cpuBadgeCol = p.MatchesLiveCpu ? DarkTheme.AccentGreen : DarkTheme.AccentAmber;
                string cpuBadgeTxt = p.MatchesLiveCpu ? "This CPU" : "Other CPU";
                Rectangle cpuPill = new Rectangle(xCpu + 5, ry + 12, wCpu - 10, 22);
                using (SolidBrush cpb = new SolidBrush(Color.FromArgb(30, cpuBadgeCol)))
                using (Pen cpp = new Pen(Color.FromArgb(120, cpuBadgeCol), 1))
                {
                    DarkTheme.FillRoundedRect(g, cpb, cpuPill, 5);
                    DarkTheme.DrawRoundedRect(g, cpp, cpuPill, 5);
                }
                DarkTheme.DrawCenteredPillText(g, cpuBadgeTxt, _badgeFont, cpuPill, cpuBadgeCol);

                // Col 3: Depth
                Color depthCol = string.Equals(p.TuningProfile, "Overnight", StringComparison.OrdinalIgnoreCase) || string.Equals(p.TuningProfile, "FullWeek", StringComparison.OrdinalIgnoreCase)
                    ? DarkTheme.AccentPurple
                    : DarkTheme.AccentCyan;
                DrawCol(g, string.IsNullOrEmpty(p.TuningProfile) ? "Custom" : p.TuningProfile, xDepth, ry + 6, wDepth - 4, 20, _nameFont, depthCol, TextFormatFlags.Left);
                string pboSub = !string.IsNullOrEmpty(p.PboMode) ? p.PboMode : "BIOS";
                DrawCol(g, pboSub, xDepth, ry + 24, wDepth - 4, 17, _subFont, DarkTheme.TextMuted, TextFormatFlags.Left);

                // Col 4: Avg CO
                string avgTxt = string.Format(CultureInfo.InvariantCulture, "{0:F1}", p.AvgCo);
                DrawCol(g, avgTxt, xAvg, ry + 4, wAvg, 22, _monoFont, DarkTheme.AccentGreen, TextFormatFlags.HorizontalCenter);
                string rangeTxt = string.Format(CultureInfo.InvariantCulture, "{0}..{1}", p.MinCo, p.MaxCo);
                DrawCol(g, rangeTxt, xAvg, ry + 25, wAvg, 16, _subFont, DarkTheme.TextMuted, TextFormatFlags.HorizontalCenter);

                // Col 5: All-Core ops/s + % vs Active delta
                if (p.AllCoreOpsPerSec.HasValue && p.AllCoreOpsPerSec.Value > 0.0)
                {
                    string opsTxt = string.Format(CultureInfo.InvariantCulture, "{0:N0} ops/s", p.AllCoreOpsPerSec.Value);
                    DrawCol(g, opsTxt, xOps, ry + 5, wOps - 4, 20, _monoFont, DarkTheme.TextPrimary, TextFormatFlags.Left);

                    string deltaTxt;
                    Color deltaCol;
                    if (p.IsActiveMatch)
                    {
                        deltaTxt = "Active Baseline";
                        deltaCol = DarkTheme.TextMuted;
                    }
                    else if (!p.MatchesLiveCpu)
                    {
                        deltaTxt = "Different CPU";
                        deltaCol = DarkTheme.TextMuted;
                    }
                    else if (_activeAllCoreOps.HasValue && _activeAllCoreOps.Value > 0.0)
                    {
                        double pct = ((p.AllCoreOpsPerSec.Value - _activeAllCoreOps.Value) / _activeAllCoreOps.Value) * 100.0;
                        if (pct >= 0.05)
                        {
                            deltaTxt = string.Format(CultureInfo.InvariantCulture, "+{0:F1}% vs Active", pct);
                            deltaCol = DarkTheme.AccentGreen;
                        }
                        else if (pct <= -0.05)
                        {
                            deltaTxt = string.Format(CultureInfo.InvariantCulture, "{0:F1}% vs Active", pct);
                            deltaCol = DarkTheme.AccentAmber;
                        }
                        else
                        {
                            deltaTxt = "0.0% vs Active";
                            deltaCol = DarkTheme.TextMuted;
                        }
                    }
                    else
                    {
                        deltaTxt = p.YcMultiSec.HasValue ? string.Format(CultureInfo.InvariantCulture, "yC {0:F2}s", p.YcMultiSec.Value) : "Saved bench";
                        deltaCol = DarkTheme.TextSecondary;
                    }
                    DrawCol(g, deltaTxt, xOps, ry + 24, wOps - 4, 17, _badgeFont, deltaCol, TextFormatFlags.Left);
                }
                else
                {
                    DrawCol(g, "—", xOps, ry + 12, wOps - 4, 22, _subFont, DarkTheme.TextMuted, TextFormatFlags.Left);
                }

                // Col 6: Peak Temp
                string tempTxt = p.PeakTempC.HasValue && p.PeakTempC.Value > 0.0
                    ? string.Format(CultureInfo.InvariantCulture, "{0:F1}°C", p.PeakTempC.Value)
                    : "—";
                Color tempCol = (p.PeakTempC.HasValue && p.PeakTempC.Value >= 88.0) ? DarkTheme.AccentAmber : DarkTheme.TextPrimary;
                DrawCol(g, tempTxt, xTemp, ry + 12, wTemp, 22, _subFont, tempCol, TextFormatFlags.HorizontalCenter);

                // Col 7: Cloud Sync status
                bool cloudSynced = !string.IsNullOrEmpty(p.CloudSyncedUtc);
                Color cloudCol = cloudSynced ? DarkTheme.AccentCyan : DarkTheme.TextMuted;
                Rectangle cloudPill = new Rectangle(xCloud + 5, ry + 12, wCloud - 10, 22);
                using (SolidBrush clb = new SolidBrush(Color.FromArgb(cloudSynced ? 32 : 18, cloudCol)))
                {
                    DarkTheme.FillRoundedRect(g, clb, cloudPill, 5);
                }
                DarkTheme.DrawCenteredPillText(g, cloudSynced ? "Synced" : "Local", _badgeFont, cloudPill, cloudCol);

                // Col 8: 1-click View (always enabled!), Load, +2 Safe, Del buttons
                int btnY = ry + 10;
                int btnH = 26;
                Rectangle rView = new Rectangle(xAct, btnY, 46, btnH);
                Rectangle rLoad = new Rectangle(xAct + 50, btnY, 46, btnH);
                Rectangle rSafe = new Rectangle(xAct + 100, btnY, 64, btnH);
                Rectangle rDel = new Rectangle(xAct + 168, btnY, 46, btnH);

                DrawRowButton(g, rView, "View", DarkTheme.AccentCyan, p, SavedProfileRowAction.View, true);
                DrawRowButton(g, rLoad, "Load", DarkTheme.AccentCyan, p, SavedProfileRowAction.Load, p.MatchesLiveCpu);
                DrawRowButton(g, rSafe, "+2 Safe", DarkTheme.AccentGreen, p, SavedProfileRowAction.LoadSafePlus2, p.MatchesLiveCpu);
                DrawRowButton(g, rDel, "Del", DarkTheme.AccentRed, p, SavedProfileRowAction.Delete, true);
            }
        }

        private static string FormatSimpleDepthName(string rawProfile)
        {
            if (string.Equals(rawProfile, "Express", StringComparison.OrdinalIgnoreCase)) return "Quick";
            if (string.Equals(rawProfile, "Standard", StringComparison.OrdinalIgnoreCase)) return "Standard";
            if (string.Equals(rawProfile, "Overnight", StringComparison.OrdinalIgnoreCase)) return "Overnight";
            if (string.Equals(rawProfile, "FullWeek", StringComparison.OrdinalIgnoreCase)) return "Full Week";
            return string.IsNullOrEmpty(rawProfile) ? "Saved Tune" : rawProfile;
        }

        private static string FormatSimpleCpuShort(string rawCpu)
        {
            if (string.IsNullOrEmpty(rawCpu)) return "another AMD CPU";
            string s = rawCpu.Replace("AMD ", string.Empty).Replace(" Processor", string.Empty).Trim();
            int idx = s.IndexOf("-Core", StringComparison.OrdinalIgnoreCase);
            if (idx > 2)
            {
                int sp = s.LastIndexOf(' ', idx);
                if (sp > 0) s = s.Substring(0, sp).Trim();
            }
            return s;
        }

        private void PaintSimpleCards(Graphics g)
        {
            using (SolidBrush canvas = new SolidBrush(DarkTheme.BgCanvas))
            {
                g.FillRectangle(canvas, ClientRectangle);
            }

            if (_profiles.Count == 0)
            {
                Rectangle emptyCard = new Rectangle(0, 0, Width - 1, Math.Min(Height - 1, 180));
                using (SolidBrush bg = new SolidBrush(DarkTheme.BgCard))
                using (Pen bd = new Pen(DarkTheme.Border, 1))
                {
                    DarkTheme.FillRoundedRect(g, bg, emptyCard, 12);
                    DarkTheme.DrawRoundedRect(g, bd, emptyCard, 12);
                }
                TextRenderer.DrawText(
                    g,
                    "No saved tunes yet.\nComplete a tune and click '+ Save Current Tune' above to keep a snapshot you can switch back to anytime.",
                    _simpleMetaFont,
                    new Rectangle(32, 16, emptyCard.Width - 64, emptyCard.Height - 32),
                    DarkTheme.TextSecondary,
                    TextFormatFlags.HorizontalCenter | TextFormatFlags.VerticalCenter | TextFormatFlags.WordBreak | TextFormatFlags.NoPrefix);
                return;
            }

            int maxVis = GetMaxVisibleRows();
            int endIdx = Math.Min(_profiles.Count, _scrollOffset + maxVis);
            int cardStride = 78;
            int cardH = 68;

            for (int idx = _scrollOffset; idx < endIdx; idx++)
            {
                SavedProfileEntry p = _profiles[idx];
                int visRow = idx - _scrollOffset;
                int ry = visRow * cardStride;
                Rectangle cardRect = new Rectangle(0, ry, Width - 1, cardH);
                _rowHits.Add(new RowHit { Rect = cardRect, Index = idx });

                bool isHov = (idx == _hoverRowIndex);
                Color bdCol = p.IsActiveMatch
                    ? Color.FromArgb(160, DarkTheme.AccentGreen)
                    : (isHov ? Color.FromArgb(135, DarkTheme.AccentCyan) : DarkTheme.Border);
                Color bgCol = p.IsActiveMatch
                    ? DarkTheme.BlendColor(DarkTheme.BgCard, DarkTheme.AccentGreen, 0.04f)
                    : (isHov ? DarkTheme.BgCardHover : DarkTheme.BgCard);

                using (SolidBrush bg = new SolidBrush(bgCol))
                using (Pen bd = new Pen(bdCol, p.IsActiveMatch ? 1.5f : 1.0f))
                {
                    DarkTheme.FillRoundedRect(g, bg, cardRect, 11);
                    DarkTheme.DrawRoundedRect(g, bd, cardRect, 11);
                }

                // Right action region: always includes enabled View / QR (even for Other CPU!)
                int btnY = ry + 18;
                int btnH = 32;
                Rectangle rDel = new Rectangle(Width - 82, btnY, 68, btnH);
                int rightZoneX;

                if (p.MatchesLiveCpu)
                {
                    rightZoneX = Width - 286;
                    Rectangle rView = new Rectangle(Width - 274, btnY, 88, btnH);
                    DrawSimpleOutlineButton(g, rView, "View / QR", DarkTheme.AccentCyan, p, SavedProfileRowAction.View);

                    if (p.IsActiveMatch)
                    {
                        Rectangle rInUse = new Rectangle(Width - 178, btnY, 88, btnH);
                        using (SolidBrush ub = new SolidBrush(Color.FromArgb(24, DarkTheme.AccentGreen)))
                        using (Pen up = new Pen(Color.FromArgb(100, DarkTheme.AccentGreen), 1))
                        {
                            DarkTheme.FillRoundedRect(g, ub, rInUse, 7);
                            DarkTheme.DrawRoundedRect(g, up, rInUse, 7);
                        }
                        DarkTheme.DrawCenteredPillText(g, "✓ In Use", _simpleBtnFont, rInUse, DarkTheme.AccentGreen);
                    }
                    else
                    {
                        Rectangle rUse = new Rectangle(Width - 178, btnY, 88, btnH);
                        DrawSimplePrimaryButton(g, rUse, "Use Tune", DarkTheme.AccentCyan, p, SavedProfileRowAction.Load);
                    }
                }
                else
                {
                    rightZoneX = Width - 200;
                    Rectangle rView = new Rectangle(Width - 186, btnY, 96, btnH);
                    DrawSimpleOutlineButton(g, rView, "View / QR", DarkTheme.AccentCyan, p, SavedProfileRowAction.View);
                }

                DrawSimpleMutedButton(g, rDel, "Delete", p, SavedProfileRowAction.Delete);

                // Left side: Profile Name + optional inline status pill
                int maxTitleW = Math.Max(180, rightZoneX - 130);
                string dispName = string.IsNullOrEmpty(p.Name) ? "Saved Tune" : p.Name;
                Size nameSz = TextRenderer.MeasureText(g, dispName, _simpleNameFont, new Size(maxTitleW, 24), TextFormatFlags.SingleLine | TextFormatFlags.NoPrefix | TextFormatFlags.NoPadding);
                int nameDrawW = Math.Min(maxTitleW, nameSz.Width + 6);
                TextRenderer.DrawText(
                    g,
                    dispName,
                    _simpleNameFont,
                    new Rectangle(18, ry + 11, nameDrawW, 24),
                    DarkTheme.TextPrimary,
                    TextFormatFlags.Left | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.EndEllipsis | TextFormatFlags.NoPrefix | TextFormatFlags.NoPadding);

                if (p.IsActiveMatch || !p.MatchesLiveCpu)
                {
                    string pillTxt = p.IsActiveMatch ? "✓ Active" : "Other CPU";
                    Color pillCol = p.IsActiveMatch ? DarkTheme.AccentGreen : DarkTheme.AccentAmber;
                    Size pSz = TextRenderer.MeasureText(g, pillTxt, _badgeFont, new Size(100, 20), TextFormatFlags.NoPrefix | TextFormatFlags.NoPadding);
                    int pw = Math.Max(66, pSz.Width + 16);
                    int px = 18 + nameDrawW + 8;
                    if (px + pw < rightZoneX - 6)
                    {
                        Rectangle pRect = new Rectangle(px, ry + 13, pw, 20);
                        using (SolidBrush pb = new SolidBrush(Color.FromArgb(26, pillCol)))
                        using (Pen pp = new Pen(Color.FromArgb(145, pillCol), 1))
                        {
                            DarkTheme.FillRoundedRect(g, pb, pRect, 10);
                            DarkTheme.DrawRoundedRect(g, pp, pRect, 10);
                        }
                        DarkTheme.DrawCenteredPillText(g, pillTxt, _badgeFont, pRect, pillCol);
                    }
                }

                // Bottom subtitle line: calm human summary
                string metaLine;
                if (p.MatchesLiveCpu)
                {
                    string depthTxt = FormatSimpleDepthName(p.TuningProfile);
                    string avgStr = p.AvgCo > 0.05
                        ? string.Format(CultureInfo.InvariantCulture, "+{0:F1}", p.AvgCo)
                        : string.Format(CultureInfo.InvariantCulture, "{0:F1}", p.AvgCo);
                    bool nonStdBclk = Math.Abs(p.BclkMhz - 100.0) >= 0.05;
                    metaLine = nonStdBclk
                        ? string.Format(CultureInfo.InvariantCulture, "{0}  •  Avg {1} CO  •  {2:F1} MHz", depthTxt, avgStr, p.BclkMhz)
                        : string.Format(CultureInfo.InvariantCulture, "{0}  •  Avg {1} CO", depthTxt, avgStr);
                }
                else
                {
                    string otherAvgStr = p.AvgCo > 0.05
                        ? string.Format(CultureInfo.InvariantCulture, "+{0:F1}", p.AvgCo)
                        : string.Format(CultureInfo.InvariantCulture, "{0:F1}", p.AvgCo);
                    metaLine = string.Format(
                        CultureInfo.InvariantCulture,
                        "Saved for {0}  •  Avg {1} CO  •  {2:F1} MHz",
                        FormatSimpleCpuShort(p.CpuName),
                        otherAvgStr,
                        p.BclkMhz > 0 ? p.BclkMhz : 100.0);
                }

                TextRenderer.DrawText(
                    g,
                    metaLine,
                    _simpleMetaFont,
                    new Rectangle(18, ry + 38, Math.Max(160, rightZoneX - 24), 20),
                    DarkTheme.TextSecondary,
                    TextFormatFlags.Left | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.EndEllipsis | TextFormatFlags.NoPrefix);
            }

            if (_profiles.Count > maxVis)
            {
                string scrollHint = string.Format(
                    CultureInfo.InvariantCulture,
                    "Showing {0}–{1} of {2} saved tunes (scroll to see more)",
                    _scrollOffset + 1,
                    endIdx,
                    _profiles.Count);
                TextRenderer.DrawText(
                    g,
                    scrollHint,
                    _subFont,
                    new Rectangle(0, Height - 20, Width - 6, 18),
                    DarkTheme.TextMuted,
                    TextFormatFlags.Right | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.NoPrefix);
            }
        }

        private void DrawSimpleOutlineButton(Graphics g, Rectangle rect, string label, Color accent, SavedProfileEntry profile, SavedProfileRowAction action)
        {
            int hitIdx = _actionHits.Count;
            _actionHits.Add(new ActionHit { Rect = rect, Profile = profile, Action = action, Enabled = true });
            bool hov = (_hoverActionIndex == hitIdx);
            bool prs = (_pressedActionIndex == hitIdx);
            Rectangle drawRect = prs ? new Rectangle(rect.X, rect.Y + 1, rect.Width, rect.Height) : rect;

            Color bgCol = prs
                ? DarkTheme.BlendColor(accent, Color.Black, 0.22f)
                : (hov ? Color.FromArgb(46, accent) : Color.FromArgb(20, accent));
            Color bdCol = (hov || prs) ? DarkTheme.BlendColor(accent, Color.White, 0.25f) : Color.FromArgb(165, accent);
            Color txtCol = prs ? DarkTheme.BgCanvas : (hov ? Color.White : accent);

            using (SolidBrush bb = new SolidBrush(bgCol))
            using (Pen bp = new Pen(bdCol, hov ? 1.4f : 1.0f))
            {
                DarkTheme.FillRoundedRect(g, bb, drawRect, 7);
                DarkTheme.DrawRoundedRect(g, bp, drawRect, 7);
            }
            DarkTheme.DrawCenteredPillText(g, label, _simpleBtnFont, drawRect, txtCol);
        }

        private void DrawSimplePrimaryButton(Graphics g, Rectangle rect, string label, Color accent, SavedProfileEntry profile, SavedProfileRowAction action)
        {
            int hitIdx = _actionHits.Count;
            _actionHits.Add(new ActionHit { Rect = rect, Profile = profile, Action = action, Enabled = true });
            bool hov = (_hoverActionIndex == hitIdx);
            bool prs = (_pressedActionIndex == hitIdx);
            Rectangle drawRect = prs ? new Rectangle(rect.X, rect.Y + 1, rect.Width, rect.Height) : rect;

            Color bgCol = prs
                ? DarkTheme.BlendColor(accent, Color.Black, 0.20f)
                : (hov ? DarkTheme.BlendColor(accent, Color.White, 0.18f) : accent);
            Color bdCol = hov ? DarkTheme.BlendColor(accent, Color.White, 0.40f) : accent;

            using (SolidBrush bb = new SolidBrush(bgCol))
            using (Pen bp = new Pen(bdCol, 1))
            {
                DarkTheme.FillRoundedRect(g, bb, drawRect, 7);
                DarkTheme.DrawRoundedRect(g, bp, drawRect, 7);
            }
            DarkTheme.DrawCenteredPillText(g, label, _simpleBtnFont, drawRect, DarkTheme.BgCanvas);
        }

        private void DrawSimpleMutedButton(Graphics g, Rectangle rect, string label, SavedProfileEntry profile, SavedProfileRowAction action)
        {
            int hitIdx = _actionHits.Count;
            _actionHits.Add(new ActionHit { Rect = rect, Profile = profile, Action = action, Enabled = true });
            bool hov = (_hoverActionIndex == hitIdx);
            bool prs = (_pressedActionIndex == hitIdx);
            Rectangle drawRect = prs ? new Rectangle(rect.X, rect.Y + 1, rect.Width, rect.Height) : rect;

            Color bgCol = prs
                ? Color.FromArgb(55, DarkTheme.AccentRed)
                : (hov ? Color.FromArgb(30, DarkTheme.AccentRed) : DarkTheme.BgInput);
            Color bdCol = (hov || prs) ? DarkTheme.AccentRed : DarkTheme.BorderBright;
            Color txtCol = (hov || prs) ? DarkTheme.AccentRed : DarkTheme.TextSecondary;

            using (SolidBrush bb = new SolidBrush(bgCol))
            using (Pen bp = new Pen(bdCol, 1))
            {
                DarkTheme.FillRoundedRect(g, bb, drawRect, 7);
                DarkTheme.DrawRoundedRect(g, bp, drawRect, 7);
            }
            DarkTheme.DrawCenteredPillText(g, label, _simpleBtnFont, drawRect, txtCol);
        }

        private void DrawRowButton(Graphics g, Rectangle rect, string label, Color accent, SavedProfileEntry profile, SavedProfileRowAction action, bool enabled)
        {
            int hitIdx = _actionHits.Count;
            _actionHits.Add(new ActionHit { Rect = rect, Profile = profile, Action = action, Enabled = enabled });
            bool hov = enabled && (_hoverActionIndex == hitIdx);
            bool prs = enabled && (_pressedActionIndex == hitIdx);
            Rectangle drawRect = prs ? new Rectangle(rect.X, rect.Y + 1, rect.Width, rect.Height) : rect;

            Color bgCol = !enabled
                ? Color.FromArgb(16, 22, 33)
                : (prs ? DarkTheme.BlendColor(accent, Color.Black, 0.22f) : (hov ? accent : DarkTheme.BgElevated));
            Color bdCol = !enabled
                ? DarkTheme.Border
                : ((prs || hov) ? accent : Color.FromArgb(120, accent));
            Color txtCol = !enabled
                ? DarkTheme.TextMuted
                : ((prs || hov) ? DarkTheme.BgCanvas : DarkTheme.TextPrimary);

            using (SolidBrush bb = new SolidBrush(bgCol))
            using (Pen bp = new Pen(bdCol, 1))
            {
                DarkTheme.FillRoundedRect(g, bb, drawRect, 5);
                DarkTheme.DrawRoundedRect(g, bp, drawRect, 5);
            }
            DarkTheme.DrawCenteredPillText(g, label, _btnFont, drawRect, txtCol);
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
                _nameFont.Dispose();
                _subFont.Dispose();
                _monoFont.Dispose();
                _badgeFont.Dispose();
                _btnFont.Dispose();
                _simpleNameFont.Dispose();
                _simpleMetaFont.Dispose();
                _simpleBtnFont.Dispose();
            }
            base.Dispose(disposing);
        }
    }

    public sealed class CloudRestoreEventArgs : EventArgs
    {
        public CloudVaultProfile Profile { get; private set; }
        public int AddSafetyMargin { get; private set; }

        public CloudRestoreEventArgs(CloudVaultProfile profile, int addSafetyMargin)
        {
            Profile = profile;
            AddSafetyMargin = addSafetyMargin;
        }
    }

    public sealed class CloudBackupsListControl : Control
    {
        private struct RestoreHit
        {
            public Rectangle Rect;
            public CloudVaultProfile Profile;
            public int SafetyMargin;
        }

        private readonly Font _hdrFont;
        private readonly Font _nameFont;
        private readonly Font _subFont;
        private readonly Font _btnFont;
        private readonly List<RestoreHit> _hits;
        private List<CloudVaultProfile> _profiles;
        private string _emptyText;
        private int _scrollOffset;
        private int _hoverHit;
        private int _pressedHit;
        private bool _simpleMode;

        public event EventHandler<CloudRestoreEventArgs> RestoreClicked;

        public bool SimpleMode
        {
            get { return _simpleMode; }
            set { if (_simpleMode != value) { _simpleMode = value; Invalidate(); } }
        }

        public CloudBackupsListControl()
        {
            DoubleBuffered = true;
            SetStyle(ControlStyles.AllPaintingInWmPaint | ControlStyles.OptimizedDoubleBuffer | ControlStyles.UserPaint | ControlStyles.ResizeRedraw, true);
            _hdrFont = DarkTheme.CreateFont(10.5f, FontStyle.Bold);
            _nameFont = DarkTheme.CreateFont(11.5f, FontStyle.Bold);
            _subFont = DarkTheme.CreateFont(10.5f, FontStyle.Regular);
            _btnFont = DarkTheme.CreateFont(10f, FontStyle.Bold);
            _hits = new List<RestoreHit>();
            _profiles = new List<CloudVaultProfile>();
            _emptyText = "Click 'Check / Restore Cloud Backups' to look up anonymous backups for this Motherboard + CPU.";
            _hoverHit = -1;
            _pressedHit = -1;
        }

        public void SetCloudProfiles(List<CloudVaultProfile> profiles, string emptyMessage)
        {
            _profiles = profiles ?? new List<CloudVaultProfile>();
            if (!string.IsNullOrEmpty(emptyMessage))
            {
                _emptyText = emptyMessage;
            }
            int maxScroll = Math.Max(0, _profiles.Count - GetMaxVisible());
            if (_scrollOffset > maxScroll) _scrollOffset = maxScroll;
            if (_scrollOffset < 0) _scrollOffset = 0;
            _hoverHit = -1;
            _pressedHit = -1;
            Invalidate();
        }

        private int GetMaxVisible()
        {
            return Math.Max(1, (Height - 30) / 38);
        }

        protected override void OnMouseWheel(MouseEventArgs e)
        {
            int maxVis = GetMaxVisible();
            if (_profiles.Count > maxVis)
            {
                int delta = e.Delta > 0 ? -1 : 1;
                int next = Math.Max(0, Math.Min(_profiles.Count - maxVis, _scrollOffset + delta));
                if (next != _scrollOffset)
                {
                    _scrollOffset = next;
                    Invalidate();
                }
            }
            base.OnMouseWheel(e);
        }

        protected override void OnMouseMove(MouseEventArgs e)
        {
            int found = -1;
            for (int i = 0; i < _hits.Count; i++)
            {
                if (_hits[i].Rect.Contains(e.Location))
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
            if (_hoverHit != -1 || _pressedHit != -1)
            {
                _hoverHit = -1;
                _pressedHit = -1;
                Cursor = Cursors.Default;
                Invalidate();
            }
            base.OnMouseLeave(e);
        }

        protected override void OnMouseDown(MouseEventArgs e)
        {
            if (e.Button == MouseButtons.Left)
            {
                int found = -1;
                for (int i = 0; i < _hits.Count; i++)
                {
                    if (_hits[i].Rect.Contains(e.Location))
                    {
                        found = i;
                        break;
                    }
                }
                if (found != _pressedHit)
                {
                    _pressedHit = found;
                    Invalidate();
                }
            }
            base.OnMouseDown(e);
        }

        protected override void OnMouseUp(MouseEventArgs e)
        {
            if (_pressedHit != -1)
            {
                _pressedHit = -1;
                Invalidate();
            }
            base.OnMouseUp(e);
        }

        protected override void OnMouseClick(MouseEventArgs e)
        {
            if (e.Button == MouseButtons.Left)
            {
                for (int i = 0; i < _hits.Count; i++)
                {
                    if (_hits[i].Rect.Contains(e.Location))
                    {
                        EventHandler<CloudRestoreEventArgs> handler = RestoreClicked;
                        if (handler != null)
                        {
                            handler(this, new CloudRestoreEventArgs(_hits[i].Profile, _hits[i].SafetyMargin));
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
            _hits.Clear();

            Rectangle box = new Rectangle(0, 0, Width - 1, Height - 1);
            using (SolidBrush bg = new SolidBrush(DarkTheme.BgInput))
            using (Pen bd = new Pen(DarkTheme.BorderBright, 1))
            {
                DarkTheme.FillRoundedRect(g, bg, box, 8);
                DarkTheme.DrawRoundedRect(g, bd, box, 8);
            }

            string hdr = _profiles.Count > 0
                ? string.Format(CultureInfo.InvariantCulture, "CLOUD BACKUPS FOR THIS HARDWARE ({0})", _profiles.Count)
                : "CLOUD BACKUPS FOR THIS HARDWARE";
            TextRenderer.DrawText(g, hdr, _hdrFont, new Rectangle(12, 6, Width - 24, 18), DarkTheme.AccentCyan, TextFormatFlags.Left | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.NoPrefix);

            using (Pen div = new Pen(DarkTheme.Border, 1))
            {
                g.DrawLine(div, 10, 26, Width - 10, 26);
            }

            if (_profiles.Count == 0)
            {
                TextRenderer.DrawText(
                    g,
                    _emptyText,
                    _subFont,
                    new Rectangle(16, 34, Width - 32, Height - 44),
                    DarkTheme.TextMuted,
                    TextFormatFlags.HorizontalCenter | TextFormatFlags.VerticalCenter | TextFormatFlags.WordBreak | TextFormatFlags.NoPrefix);
                return;
            }

            int rowH = 38;
            int maxVis = GetMaxVisible();
            int endIdx = Math.Min(_profiles.Count, _scrollOffset + maxVis);

            for (int i = _scrollOffset; i < endIdx; i++)
            {
                CloudVaultProfile cp = _profiles[i];
                int vr = i - _scrollOffset;
                int ry = 30 + (vr * rowH);

                if (vr % 2 == 1)
                {
                    using (SolidBrush alt = new SolidBrush(Color.FromArgb(14, 255, 255, 255)))
                    {
                        DarkTheme.FillRoundedRect(g, alt, new Rectangle(8, ry, Width - 16, rowH - 2), 4);
                    }
                }

                if (_simpleMode)
                {
                    int textW = Width - 110;
                    TextRenderer.DrawText(g, cp.ProfileLabel, _nameFont, new Rectangle(12, ry + 2, textW, 17), DarkTheme.TextPrimary, TextFormatFlags.Left | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.EndEllipsis | TextFormatFlags.NoPrefix);

                    string depthTxt = string.Equals(cp.TuningProfile, "Express", StringComparison.OrdinalIgnoreCase)
                        ? "Quick"
                        : (string.Equals(cp.TuningProfile, "FullWeek", StringComparison.OrdinalIgnoreCase)
                            ? "Full Week"
                            : (string.IsNullOrEmpty(cp.TuningProfile) ? "Saved Tune" : cp.TuningProfile));
                    string avgFmt = cp.AvgFinalCo > 0.05
                        ? string.Format(CultureInfo.InvariantCulture, "+{0:F1}", cp.AvgFinalCo)
                        : string.Format(CultureInfo.InvariantCulture, "{0:F1}", cp.AvgFinalCo);
                    bool nonStd = cp.BclkMhz.HasValue && Math.Abs(cp.BclkMhz.Value - 100.0) >= 0.05;
                    string meta = nonStd
                        ? string.Format(CultureInfo.InvariantCulture, "{0}  •  Avg {1} CO  •  {2:F1} MHz", depthTxt, avgFmt, cp.BclkMhz.Value)
                        : string.Format(CultureInfo.InvariantCulture, "{0}  •  Avg {1} CO", depthTxt, avgFmt);
                    TextRenderer.DrawText(g, meta, _subFont, new Rectangle(12, ry + 18, textW, 16), DarkTheme.TextSecondary, TextFormatFlags.Left | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.EndEllipsis | TextFormatFlags.NoPrefix);

                    Rectangle rSimple = new Rectangle(Width - 92, ry + 6, 80, 24);
                    DrawMiniBtn(g, rSimple, "Restore", DarkTheme.AccentCyan, cp, 0);
                }
                else
                {
                    int textW = Width - 154;
                    TextRenderer.DrawText(g, cp.ProfileLabel, _nameFont, new Rectangle(12, ry + 2, textW, 17), DarkTheme.TextPrimary, TextFormatFlags.Left | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.EndEllipsis | TextFormatFlags.NoPrefix);

                    string meta = string.Format(
                        CultureInfo.InvariantCulture,
                        "{0}  •  Avg {1:F1} CO  •  {2:F1} MHz",
                        cp.TuningProfile,
                        cp.AvgFinalCo,
                        cp.BclkMhz.HasValue ? cp.BclkMhz.Value : 100.0);
                    TextRenderer.DrawText(g, meta, _subFont, new Rectangle(12, ry + 18, textW, 16), DarkTheme.TextSecondary, TextFormatFlags.Left | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.EndEllipsis | TextFormatFlags.NoPrefix);

                    Rectangle r0 = new Rectangle(Width - 134, ry + 6, 58, 24);
                    Rectangle r2 = new Rectangle(Width - 70, ry + 6, 60, 24);
                    DrawMiniBtn(g, r0, "Restore", DarkTheme.AccentCyan, cp, 0);
                    DrawMiniBtn(g, r2, "+2 Safe", DarkTheme.AccentGreen, cp, 2);
                }
            }
        }

        private void DrawMiniBtn(Graphics g, Rectangle rect, string label, Color accent, CloudVaultProfile profile, int margin)
        {
            int idx = _hits.Count;
            _hits.Add(new RestoreHit { Rect = rect, Profile = profile, SafetyMargin = margin });
            bool hov = (_hoverHit == idx);
            bool prs = (_pressedHit == idx);
            Rectangle drawRect = prs ? new Rectangle(rect.X, rect.Y + 1, rect.Width, rect.Height) : rect;
            Color bgCol = prs
                ? DarkTheme.BlendColor(accent, Color.Black, 0.22f)
                : (hov ? accent : DarkTheme.BgElevated);
            Color bdCol = (prs || hov) ? accent : Color.FromArgb(130, accent);

            using (SolidBrush bb = new SolidBrush(bgCol))
            using (Pen bp = new Pen(bdCol, 1))
            {
                DarkTheme.FillRoundedRect(g, bb, drawRect, 4);
                DarkTheme.DrawRoundedRect(g, bp, drawRect, 4);
            }
            DarkTheme.DrawCenteredPillText(g, label, _btnFont, drawRect, (prs || hov) ? DarkTheme.BgCanvas : DarkTheme.TextPrimary);
        }

        protected override void Dispose(bool disposing)
        {
            if (disposing)
            {
                _hdrFont.Dispose();
                _nameFont.Dispose();
                _subFont.Dispose();
                _btnFont.Dispose();
            }
            base.Dispose(disposing);
        }
    }

    /// <summary>
    /// Crisp header segmented toggle pill switching between Simple and Expert modes.
    /// </summary>
    public sealed class ExperienceModeToggle : Control
    {
        private readonly Font _font;
        private bool _isExpert;
        private int _hoverSide; // -1 none, 0 simple, 1 expert

        public event EventHandler ModeChanged;

        public bool IsExpert
        {
            get { return _isExpert; }
            set
            {
                if (_isExpert != value)
                {
                    _isExpert = value;
                    Invalidate();
                }
            }
        }

        public ExperienceModeToggle()
        {
            DoubleBuffered = true;
            SetStyle(ControlStyles.AllPaintingInWmPaint | ControlStyles.OptimizedDoubleBuffer | ControlStyles.UserPaint | ControlStyles.ResizeRedraw, true);
            Cursor = Cursors.Hand;
            _font = DarkTheme.CreateFont(11.5f, FontStyle.Bold);
            _hoverSide = -1;
        }

        protected override void OnMouseMove(MouseEventArgs e)
        {
            int side = e.X < (Width / 2) ? 0 : 1;
            if (side != _hoverSide)
            {
                _hoverSide = side;
                Invalidate();
            }
            base.OnMouseMove(e);
        }

        protected override void OnMouseLeave(EventArgs e)
        {
            if (_hoverSide != -1)
            {
                _hoverSide = -1;
                Invalidate();
            }
            base.OnMouseLeave(e);
        }

        protected override void OnMouseClick(MouseEventArgs e)
        {
            if (e.Button == MouseButtons.Left)
            {
                bool nextExpert = e.X >= (Width / 2);
                if (nextExpert != _isExpert)
                {
                    _isExpert = nextExpert;
                    Invalidate();
                    EventHandler handler = ModeChanged;
                    if (handler != null)
                    {
                        handler(this, EventArgs.Empty);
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

            Rectangle outer = new Rectangle(0, 0, Width - 1, Height - 1);
            int radius = Math.Max(8, Height / 2);
            using (SolidBrush bg = new SolidBrush(DarkTheme.BgInput))
            using (Pen bd = new Pen(DarkTheme.BorderBright, 1))
            {
                DarkTheme.FillRoundedRect(g, bg, outer, radius);
                DarkTheme.DrawRoundedRect(g, bd, outer, radius);
            }

            int halfW = (Width - 6) / 2;
            Rectangle leftRect = new Rectangle(3, 3, halfW, Height - 6);
            Rectangle rightRect = new Rectangle(3 + halfW, 3, Width - 6 - halfW, Height - 6);
            int innerR = Math.Max(6, (Height - 6) / 2);

            if (_hoverSide == 0 && _isExpert)
            {
                using (SolidBrush hb = new SolidBrush(Color.FromArgb(26, DarkTheme.AccentCyan)))
                {
                    DarkTheme.FillRoundedRect(g, hb, leftRect, innerR);
                }
            }
            else if (_hoverSide == 1 && !_isExpert)
            {
                using (SolidBrush hb = new SolidBrush(Color.FromArgb(26, DarkTheme.AccentCyan)))
                {
                    DarkTheme.FillRoundedRect(g, hb, rightRect, innerR);
                }
            }

            Rectangle activeRect = _isExpert ? rightRect : leftRect;
            Color activeCol = _isExpert ? DarkTheme.AccentPurple : DarkTheme.AccentCyan;
            using (SolidBrush ab = new SolidBrush(activeCol))
            {
                DarkTheme.FillRoundedRect(g, ab, activeRect, innerR);
            }

            DarkTheme.DrawCenteredPillText(g, "Simple", _font, leftRect, !_isExpert ? DarkTheme.BgCanvas : DarkTheme.TextSecondary);
            DarkTheme.DrawCenteredPillText(g, "Expert", _font, rightRect, _isExpert ? DarkTheme.BgCanvas : DarkTheme.TextSecondary);
        }

        protected override void Dispose(bool disposing)
        {
            if (disposing)
            {
                _font.Dispose();
            }
            base.Dispose(disposing);
        }
    }

    /// <summary>
    /// Header Setup Guide pill button with optional amber dot badge when untuned or CPU changed.
    /// </summary>
    public sealed class SetupGuidePillButton : Control
    {
        private readonly Font _font;
        private bool _hovered;
        private bool _pressed;
        private bool _selected;
        private bool _showAlertDot;

        public bool Selected
        {
            get { return _selected; }
            set { if (_selected != value) { _selected = value; Invalidate(); } }
        }

        public bool ShowAlertDot
        {
            get { return _showAlertDot; }
            set { if (_showAlertDot != value) { _showAlertDot = value; Invalidate(); } }
        }

        public SetupGuidePillButton()
        {
            DoubleBuffered = true;
            SetStyle(ControlStyles.AllPaintingInWmPaint | ControlStyles.OptimizedDoubleBuffer | ControlStyles.UserPaint | ControlStyles.ResizeRedraw, true);
            Cursor = Cursors.Hand;
            Text = "Setup Guide";
            _font = DarkTheme.CreateFont(11.5f, FontStyle.Bold);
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
            _pressed = false;
            Invalidate();
            base.OnMouseLeave(e);
        }

        protected override void OnMouseDown(MouseEventArgs e)
        {
            if (e.Button == MouseButtons.Left)
            {
                _pressed = true;
                Invalidate();
            }
            base.OnMouseDown(e);
        }

        protected override void OnMouseUp(MouseEventArgs e)
        {
            if (_pressed)
            {
                _pressed = false;
                Invalidate();
            }
            base.OnMouseUp(e);
        }

        protected override void OnPaint(PaintEventArgs e)
        {
            Graphics g = e.Graphics;
            g.SmoothingMode = SmoothingMode.AntiAlias;
            g.TextRenderingHint = System.Drawing.Text.TextRenderingHint.ClearTypeGridFit;

            int py = _pressed ? 1 : 0;
            Rectangle rect = new Rectangle(0, py, Width - 1, Height - 2);
            int radius = Math.Max(8, rect.Height / 2);

            Color accent = _showAlertDot && !_selected ? DarkTheme.AccentAmber : DarkTheme.AccentCyan;
            Color fill;
            Color border;
            Color txtCol;
            if (_selected)
            {
                fill = Color.FromArgb(46, DarkTheme.AccentCyan);
                border = DarkTheme.AccentCyan;
                txtCol = Color.White;
            }
            else if (_hovered)
            {
                fill = DarkTheme.BlendColor(DarkTheme.BgCardHover, accent, 0.18f);
                border = accent;
                txtCol = Color.White;
            }
            else
            {
                fill = _showAlertDot ? Color.FromArgb(30, DarkTheme.AccentAmber) : DarkTheme.BgCard;
                border = _showAlertDot ? Color.FromArgb(170, DarkTheme.AccentAmber) : DarkTheme.BorderBright;
                txtCol = _showAlertDot ? DarkTheme.AccentAmber : DarkTheme.TextPrimary;
            }

            using (SolidBrush fb = new SolidBrush(fill))
            using (Pen bp = new Pen(border, _selected ? 1.5f : 1.0f))
            {
                DarkTheme.FillRoundedRect(g, fb, rect, radius);
                DarkTheme.DrawRoundedRect(g, bp, rect, radius);
            }

            if (_showAlertDot)
            {
                int dotX = rect.X + 11;
                int dotY = rect.Y + (rect.Height - 7) / 2;
                using (SolidBrush dot = new SolidBrush(DarkTheme.AccentAmber))
                {
                    g.FillEllipse(dot, dotX, dotY, 7, 7);
                }
                Rectangle txtRect = new Rectangle(rect.X + 20, rect.Y, rect.Width - 26, rect.Height);
                DarkTheme.DrawCenteredPillText(g, Text, _font, txtRect, txtCol);
            }
            else
            {
                DarkTheme.DrawCenteredPillText(g, Text, _font, rect, txtCol);
            }
        }

        protected override void Dispose(bool disposing)
        {
            if (disposing)
            {
                _font.Dispose();
            }
            base.Dispose(disposing);
        }
    }

    /// <summary>
    /// Calm, flat Hardware Pre-Check list for First-Run Wizard Step 1.
    /// Renders 3 rows (4 rows ONLY on Dual-CCD X3D) with big green check or amber ! icons,
    /// plain 2-3 word titles, and plain 4-7 word statuses — zero BIOS paths, zero acronyms.
    /// </summary>
    public sealed class GuidedSetupControl : Control
    {
        private readonly Font _iconFont;
        private readonly Font _titleFont;
        private readonly Font _statusFont;
        private readonly Font _statusBoldFont;
        private HardwareAdvisorReport _report;

        public GuidedSetupControl()
        {
            DoubleBuffered = true;
            SetStyle(ControlStyles.AllPaintingInWmPaint | ControlStyles.OptimizedDoubleBuffer | ControlStyles.UserPaint | ControlStyles.ResizeRedraw, true);
            _iconFont = DarkTheme.CreateFont(16f, FontStyle.Bold);
            _titleFont = DarkTheme.CreateFont(15.5f, FontStyle.Bold);
            _statusFont = DarkTheme.CreateFont(13.5f, FontStyle.Regular);
            _statusBoldFont = DarkTheme.CreateFont(13.5f, FontStyle.Bold);
        }

        public void SetReport(HardwareAdvisorReport report, BiosGuideInfo biosGuide)
        {
            _report = report;
            Invalidate();
        }

        protected override void OnPaint(PaintEventArgs e)
        {
            Graphics g = e.Graphics;
            g.SmoothingMode = SmoothingMode.AntiAlias;
            g.TextRenderingHint = System.Drawing.Text.TextRenderingHint.ClearTypeGridFit;

            Rectangle card = new Rectangle(0, 0, Width - 1, Height - 1);
            using (SolidBrush bg = new SolidBrush(DarkTheme.BgCard))
            using (Pen bd = new Pen(DarkTheme.Border, 1))
            {
                DarkTheme.FillRoundedRect(g, bg, card, 14);
                DarkTheme.DrawRoundedRect(g, bd, card, 14);
            }

            List<OnboardingChecklistStep> steps = (_report != null && _report.OnboardingSteps != null)
                ? _report.OnboardingSteps
                : new List<OnboardingChecklistStep>();

            int visibleCount = Math.Min(4, steps.Count);
            if (visibleCount == 0)
            {
                TextRenderer.DrawText(
                    g,
                    "Checking your PC hardware...",
                    _statusFont,
                    new Rectangle(24, 24, Width - 48, Height - 48),
                    DarkTheme.TextSecondary,
                    TextFormatFlags.HorizontalCenter | TextFormatFlags.VerticalCenter | TextFormatFlags.NoPrefix);
                return;
            }

            int padY = 12;
            int innerH = Math.Max(120, Height - (padY * 2));
            int rowH = innerH / visibleCount;

            for (int i = 0; i < visibleCount; i++)
            {
                OnboardingChecklistStep step = steps[i];
                int ry = padY + (i * rowH);

                if (i > 0)
                {
                    using (Pen div = new Pen(Color.FromArgb(26, 255, 255, 255), 1))
                    {
                        g.DrawLine(div, 28, ry, Width - 28, ry);
                    }
                }

                bool needsChange = step.NeedsBiosChange;
                Color stCol = needsChange ? DarkTheme.AccentAmber : DarkTheme.AccentGreen;
                Color statusTextCol = needsChange ? Color.FromArgb(251, 191, 36) : DarkTheme.AccentGreen;

                int circleSize = 34;
                Rectangle iconRect = new Rectangle(28, ry + (rowH - circleSize) / 2, circleSize, circleSize);
                using (SolidBrush ib = new SolidBrush(Color.FromArgb(needsChange ? 32 : 28, stCol)))
                using (Pen ip = new Pen(Color.FromArgb(165, stCol), 1.5f))
                {
                    g.FillEllipse(ib, iconRect);
                    g.DrawEllipse(ip, iconRect);
                }
                DarkTheme.DrawCenteredPillText(g, needsChange ? "!" : "✓", _iconFont, iconRect, stCol);

                string plainTitle = !string.IsNullOrEmpty(step.PlainTitle) ? step.PlainTitle : (step.Title ?? string.Empty);
                Rectangle titleRect = new Rectangle(iconRect.Right + 18, ry, 236, rowH);
                TextRenderer.DrawText(
                    g,
                    plainTitle,
                    _titleFont,
                    titleRect,
                    DarkTheme.TextPrimary,
                    TextFormatFlags.Left | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.EndEllipsis | TextFormatFlags.NoPrefix);

                string plainStatus = !string.IsNullOrEmpty(step.PlainStatusText)
                    ? step.PlainStatusText
                    : (!string.IsNullOrEmpty(step.LiveVerifyText) ? step.LiveVerifyText : (needsChange ? "Change in BIOS" : "Ready"));
                int statusX = titleRect.Right + 12;
                int statusW = Math.Max(140, Width - 28 - statusX);
                TextRenderer.DrawText(
                    g,
                    plainStatus,
                    needsChange ? _statusBoldFont : _statusFont,
                    new Rectangle(statusX, ry, statusW, rowH),
                    statusTextCol,
                    TextFormatFlags.Right | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.EndEllipsis | TextFormatFlags.NoPrefix);
            }
        }

        protected override void Dispose(bool disposing)
        {
            if (disposing)
            {
                _iconFont.Dispose();
                _titleFont.Dispose();
                _statusFont.Dispose();
                _statusBoldFont.Dispose();
            }
            base.Dispose(disposing);
        }
    }

    /// <summary>
    /// Beginner-friendly 3-step BIOS instructions card for First-Run Wizard Step 2.
    /// Shows vendor entry key, ONLY the 1-3 items where NeedsBiosChange == true with clean breadcrumbs,
    /// and F10 Save &amp; Restart.
    /// </summary>
    public sealed class WizardBiosGuideControl : Control
    {
        private readonly Font _numFont;
        private readonly Font _stepFont;
        private readonly Font _subFont;
        private readonly Font _keyFont;
        private readonly Font _itemTitleFont;
        private readonly Font _crumbFont;
        private readonly Font _targetFont;
        private readonly Font _tipTitleFont;
        private readonly Font _tipPathFont;
        private readonly Font _tipSubFont;
        private HardwareAdvisorReport _report;
        private Rectangle _watchdogCalloutBounds;
        private string _watchdogCalloutText;

        public Rectangle WatchdogCalloutBoundsForTest
        {
            get { return _watchdogCalloutBounds; }
        }

        public string WatchdogCalloutTextForTest
        {
            get { return _watchdogCalloutText ?? string.Empty; }
        }

        public WizardBiosGuideControl()
        {
            DoubleBuffered = true;
            SetStyle(ControlStyles.AllPaintingInWmPaint | ControlStyles.OptimizedDoubleBuffer | ControlStyles.UserPaint | ControlStyles.ResizeRedraw, true);
            _numFont = DarkTheme.CreateFont(12f, FontStyle.Bold);
            _stepFont = DarkTheme.CreateFont(14f, FontStyle.Bold);
            _subFont = DarkTheme.CreateFont(12f, FontStyle.Regular);
            _keyFont = DarkTheme.CreateMonoFont(11.5f, FontStyle.Bold);
            _itemTitleFont = DarkTheme.CreateFont(12.5f, FontStyle.Bold);
            _crumbFont = DarkTheme.CreateFont(10f, FontStyle.Bold);
            _targetFont = DarkTheme.CreateFont(10.5f, FontStyle.Bold);
            _tipTitleFont = DarkTheme.CreateFont(9.5f, FontStyle.Bold);
            _tipPathFont = DarkTheme.CreateFont(8.5f, FontStyle.Bold);
            _tipSubFont = DarkTheme.CreateFont(8.5f, FontStyle.Regular);
            _watchdogCalloutBounds = Rectangle.Empty;
            _watchdogCalloutText = string.Empty;
        }

        public void SetReport(HardwareAdvisorReport report)
        {
            _report = report;
            Invalidate();
        }

        protected override void OnPaint(PaintEventArgs e)
        {
            Graphics g = e.Graphics;
            g.SmoothingMode = SmoothingMode.AntiAlias;
            g.TextRenderingHint = System.Drawing.Text.TextRenderingHint.ClearTypeGridFit;

            Rectangle card = new Rectangle(0, 0, Width - 1, Height - 1);
            using (SolidBrush bg = new SolidBrush(DarkTheme.BgCard))
            using (Pen bd = new Pen(DarkTheme.Border, 1))
            {
                DarkTheme.FillRoundedRect(g, bg, card, 14);
                DarkTheme.DrawRoundedRect(g, bd, card, 14);
            }

            string vendor = (_report != null && !string.IsNullOrEmpty(_report.MbVendor)) ? _report.MbVendor : "AM5";
            string entryKey = (_report != null && !string.IsNullOrEmpty(_report.BiosEntryKey)) ? _report.BiosEntryKey : "Del or F2";
            string advHint = (_report != null && !string.IsNullOrEmpty(_report.BiosAdvancedHint)) ? _report.BiosAdvancedHint : string.Empty;
            string saveKey = (_report != null && !string.IsNullOrEmpty(_report.BiosSaveKey)) ? _report.BiosSaveKey : "F10";

            // Top Option 1 badge (left) + Vendor pill (right)
            string opt1Text = "OPTION 1  •  TAKE A PHOTO";
            Size opt1Sz = TextRenderer.MeasureText(g, opt1Text, _crumbFont, new Size(260, 22), TextFormatFlags.NoPrefix | TextFormatFlags.NoPadding);
            int opt1W = Math.Min(Width - 130, Math.Max(148, opt1Sz.Width + 20));
            Rectangle opt1Rect = new Rectangle(20, 12, opt1W, 22);
            using (SolidBrush o1b = new SolidBrush(Color.FromArgb(28, DarkTheme.AccentCyan)))
            using (Pen o1p = new Pen(Color.FromArgb(135, DarkTheme.AccentCyan), 1))
            {
                DarkTheme.FillRoundedRect(g, o1b, opt1Rect, 11);
                DarkTheme.DrawRoundedRect(g, o1p, opt1Rect, 11);
            }
            DarkTheme.DrawCenteredPillText(g, opt1Text, _crumbFont, opt1Rect, DarkTheme.AccentCyan, TextFormatFlags.EndEllipsis);

            Size vSz = TextRenderer.MeasureText(g, vendor, _crumbFont, new Size(120, 22), TextFormatFlags.NoPrefix | TextFormatFlags.NoPadding);
            int vw = Math.Min(110, Math.Max(54, vSz.Width + 18));
            Rectangle vRect = new Rectangle(Width - 20 - vw, 12, vw, 22);
            using (SolidBrush vb = new SolidBrush(DarkTheme.BgElevated))
            using (Pen vp = new Pen(DarkTheme.BorderBright, 1))
            {
                DarkTheme.FillRoundedRect(g, vb, vRect, 11);
                DarkTheme.DrawRoundedRect(g, vp, vRect, 11);
            }
            DarkTheme.DrawCenteredPillText(g, vendor, _crumbFont, vRect, DarkTheme.TextPrimary, TextFormatFlags.EndEllipsis);

            // Step 1: Enter BIOS (y = 40..84)
            DrawStepCircle(g, "1", 20, 42, DarkTheme.AccentCyan);
            int curX = 56;
            curX = DrawInlineText(g, "Restart & tap ", _stepFont, curX, 40, 24, DarkTheme.TextPrimary);
            curX = DrawKeyPill(g, entryKey, curX + 2, 41, DarkTheme.AccentCyan);
            if (!string.IsNullOrEmpty(advHint))
            {
                string step1Sub = advHint.IndexOf("F7", StringComparison.OrdinalIgnoreCase) >= 0
                    ? "As your screen turns on, then press F7 (Advanced Mode)."
                    : ("As your screen turns on, then " + advHint + ".");
                TextRenderer.DrawText(g, step1Sub, _subFont, new Rectangle(56, 65, Width - 74, 19), DarkTheme.TextSecondary, TextFormatFlags.Left | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.EndEllipsis | TextFormatFlags.NoPrefix);
            }
            else
            {
                TextRenderer.DrawText(g, "Tap it right as your screen turns on.", _subFont, new Rectangle(56, 65, Width - 74, 19), DarkTheme.TextSecondary, TextFormatFlags.Left | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.EndEllipsis | TextFormatFlags.NoPrefix);
            }

            using (Pen div = new Pen(Color.FromArgb(24, 255, 255, 255), 1))
            {
                g.DrawLine(div, 20, 89, Width - 20, 89);
                g.DrawLine(div, 20, 379, Width - 20, 379);
            }

            // Step 2: Change ONLY needed settings (y = 94..312)
            List<OnboardingChecklistStep> needed = new List<OnboardingChecklistStep>();
            if (_report != null && _report.OnboardingSteps != null)
            {
                for (int i = 0; i < _report.OnboardingSteps.Count; i++)
                {
                    if (_report.OnboardingSteps[i] != null && _report.OnboardingSteps[i].NeedsBiosChange)
                    {
                        needed.Add(_report.OnboardingSteps[i]);
                    }
                }
            }

            DrawStepCircle(g, "2", 20, 96, needed.Count > 0 ? DarkTheme.AccentAmber : DarkTheme.AccentGreen);
            if (needed.Count == 0)
            {
                TextRenderer.DrawText(g, "No BIOS changes needed!", _stepFont, new Rectangle(56, 94, Width - 74, 24), DarkTheme.AccentGreen, TextFormatFlags.Left | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.NoPrefix);
                Rectangle okBox = new Rectangle(56, 134, Width - 76, 82);
                using (SolidBrush ob = new SolidBrush(Color.FromArgb(20, DarkTheme.AccentGreen)))
                using (Pen op = new Pen(Color.FromArgb(90, DarkTheme.AccentGreen), 1))
                {
                    DarkTheme.FillRoundedRect(g, ob, okBox, 10);
                    DarkTheme.DrawRoundedRect(g, op, okBox, 10);
                }
                TextRenderer.DrawText(g, "✓ Everything already looks great.\nYou're ready to pick your undervolt!", _subFont, new Rectangle(okBox.X + 16, okBox.Y + 12, okBox.Width - 32, okBox.Height - 24), DarkTheme.TextPrimary, TextFormatFlags.Left | TextFormatFlags.VerticalCenter | TextFormatFlags.WordBreak | TextFormatFlags.NoPrefix);
            }
            else
            {
                string s2Title = needed.Count == 1 ? "Change this setting:" : "Change these settings:";
                TextRenderer.DrawText(g, s2Title, _stepFont, new Rectangle(56, 94, Width - 74, 24), DarkTheme.TextPrimary, TextFormatFlags.Left | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.NoPrefix);

                int listTop = 122;
                int listAvailH = Math.Max(90, 312 - listTop);
                int count = Math.Min(4, needed.Count);
                int gap = count >= 4 ? 4 : (count == 3 ? 6 : 8);
                int rowH = Math.Min(68, Math.Max(44, (listAvailH - (gap * (count - 1))) / count));
                int totalH = (rowH * count) + (gap * (count - 1));
                int startY = listTop + Math.Max(0, (listAvailH - totalH) / 2);

                for (int i = 0; i < count; i++)
                {
                    OnboardingChecklistStep st = needed[i];
                    bool isRamExpo = string.Equals(st.Id, HardwareAdvisor.StepIdRamExpo, StringComparison.OrdinalIgnoreCase);
                    int ry = startY + (i * (rowH + gap));
                    Rectangle rowRect = new Rectangle(56, ry, Width - 76, rowH);

                    Color rowFill = isRamExpo
                        ? DarkTheme.BlendColor(DarkTheme.BgInput, DarkTheme.AccentAmber, 0.06f)
                        : DarkTheme.BgInput;
                    Color rowBorder = isRamExpo
                        ? Color.FromArgb(145, DarkTheme.AccentAmber)
                        : DarkTheme.Border;

                    using (SolidBrush rb = new SolidBrush(rowFill))
                    using (Pen rp = new Pen(rowBorder, 1))
                    {
                        DarkTheme.FillRoundedRect(g, rb, rowRect, 8);
                        DarkTheme.DrawRoundedRect(g, rp, rowRect, 8);
                    }

                    if (isRamExpo)
                    {
                        using (SolidBrush pip = new SolidBrush(DarkTheme.AccentAmber))
                        {
                            DarkTheme.FillRoundedRect(g, pip, new Rectangle(rowRect.X + 1, rowRect.Y + 6, 3, Math.Max(14, rowRect.Height - 12)), 2);
                        }
                    }

                    int contentLeft = rowRect.X + (isRamExpo ? 12 : 10);

                    // Top row: Plain Title on left + Target Value pill on right
                    int topY = ry + (rowH <= 46 ? 3 : (rowH <= 52 ? 4 : 6));
                    int topH = rowH <= 46 ? 18 : 20;
                    string targetTxt = st.TargetValuePill ?? string.Empty;
                    int titleMaxRight = rowRect.Right - 10;
                    if (!string.IsNullOrEmpty(targetTxt))
                    {
                        Size tSz = TextRenderer.MeasureText(g, targetTxt, _targetFont, new Size(210, topH), TextFormatFlags.NoPrefix | TextFormatFlags.NoPadding);
                        int tw = Math.Min(195, Math.Max(58, tSz.Width + 16));
                        Rectangle tRect = new Rectangle(rowRect.Right - 10 - tw, topY, tw, topH);
                        using (SolidBrush tb = new SolidBrush(Color.FromArgb(30, DarkTheme.AccentAmber)))
                        using (Pen tp = new Pen(Color.FromArgb(140, DarkTheme.AccentAmber), 1))
                        {
                            DarkTheme.FillRoundedRect(g, tb, tRect, 5);
                            DarkTheme.DrawRoundedRect(g, tp, tRect, 5);
                        }
                        DarkTheme.DrawCenteredPillText(g, targetTxt, _targetFont, tRect, Color.FromArgb(254, 240, 138), TextFormatFlags.EndEllipsis);

                        Rectangle arrowRect = new Rectangle(tRect.Left - 16, topY, 14, topH);
                        DarkTheme.DrawCenteredPillText(g, "→", _targetFont, arrowRect, DarkTheme.AccentAmber);
                        titleMaxRight = arrowRect.Left - 4;
                    }

                    string itemTitle = !string.IsNullOrEmpty(st.PlainTitle) ? st.PlainTitle : (st.Title ?? string.Empty);
                    TextRenderer.DrawText(
                        g,
                        itemTitle,
                        _itemTitleFont,
                        new Rectangle(contentLeft, topY, Math.Max(80, titleMaxRight - contentLeft), topH),
                        DarkTheme.TextPrimary,
                        TextFormatFlags.Left | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.EndEllipsis | TextFormatFlags.NoPrefix);

                    // Bottom row: Clean menu breadcrumbs
                    int botY = ry + rowH - (rowH <= 46 ? 21 : (rowH <= 52 ? 22 : 25));
                    DrawBreadcrumbsInline(g, st.BreadcrumbPills, contentLeft, botY, rowRect.Right - 10);
                }
            }

            // Compact Watchdog Safety Tip Callout Banner (y = 318..374, 56px height)
            string wdPath = (_report != null && !string.IsNullOrEmpty(_report.WatchdogBiosPath))
                ? _report.WatchdogBiosPath
                : HardwareAdvisor.ResolveWatchdogTimerBiosPath(vendor);
            string wdTitle = "Recommended Unattended Safety Tip: Core Watchdog Timer (~2.68s)";
            string wdDesc = "Turns rare deep-CO hangs into automatic clean reboots during unattended tuning.";
            Rectangle tipRect = new Rectangle(20, 318, Math.Max(120, Width - 40), 56);
            _watchdogCalloutBounds = tipRect;
            _watchdogCalloutText = wdTitle + " | " + wdPath + " | " + wdDesc;

            Color tipFill = DarkTheme.BlendColor(DarkTheme.BgInput, DarkTheme.AccentCyan, 0.07f);
            using (SolidBrush tb = new SolidBrush(tipFill))
            using (Pen tp = new Pen(Color.FromArgb(120, DarkTheme.AccentCyan), 1))
            {
                DarkTheme.FillRoundedRect(g, tb, tipRect, 8);
                DarkTheme.DrawRoundedRect(g, tp, tipRect, 8);
            }
            using (SolidBrush bar = new SolidBrush(DarkTheme.AccentCyan))
            {
                DarkTheme.FillRoundedRect(g, bar, new Rectangle(tipRect.X + 1, tipRect.Y + 7, 3, Math.Max(16, tipRect.Height - 14)), 2);
            }
            int tipTextX = tipRect.X + 11;
            int tipTextW = Math.Max(80, tipRect.Width - 20);
            TextRenderer.DrawText(
                g,
                wdTitle,
                _tipTitleFont,
                new Rectangle(tipTextX, tipRect.Y + 4, tipTextW, 16),
                DarkTheme.TextPrimary,
                TextFormatFlags.Left | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.EndEllipsis | TextFormatFlags.NoPrefix);
            TextRenderer.DrawText(
                g,
                wdPath,
                _tipPathFont,
                new Rectangle(tipTextX, tipRect.Y + 21, tipTextW, 15),
                DarkTheme.AccentCyan,
                TextFormatFlags.Left | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.EndEllipsis | TextFormatFlags.NoPrefix);
            TextRenderer.DrawText(
                g,
                wdDesc,
                _tipSubFont,
                new Rectangle(tipTextX, tipRect.Y + 37, tipTextW, 15),
                DarkTheme.TextSecondary,
                TextFormatFlags.Left | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.EndEllipsis | TextFormatFlags.NoPrefix);

            // Step 3: Save & Restart (y = 384..428)
            int s3Y = 384;
            DrawStepCircle(g, "3", 20, s3Y + 1, DarkTheme.AccentGreen);
            int s3X = 56;
            s3X = DrawInlineText(g, "Press ", _stepFont, s3X, s3Y, 24, DarkTheme.TextPrimary);
            s3X = DrawKeyPill(g, saveKey, s3X + 2, s3Y + 1, DarkTheme.AccentGreen);
            DrawInlineText(g, " to Save & Restart", _stepFont, s3X + 4, s3Y, 24, DarkTheme.TextPrimary);
            TextRenderer.DrawText(g, "Open Undervolty after reboot — it re-checks automatically!", _subFont, new Rectangle(56, s3Y + 25, Width - 74, 19), DarkTheme.TextSecondary, TextFormatFlags.Left | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.EndEllipsis | TextFormatFlags.NoPrefix);
        }

        private void DrawStepCircle(Graphics g, string num, int x, int y, Color accent)
        {
            Rectangle r = new Rectangle(x, y, 24, 24);
            using (SolidBrush b = new SolidBrush(Color.FromArgb(34, accent)))
            using (Pen p = new Pen(Color.FromArgb(165, accent), 1.5f))
            {
                g.FillEllipse(b, r);
                g.DrawEllipse(p, r);
            }
            DarkTheme.DrawCenteredPillText(g, num, _numFont, r, accent);
        }

        private static int DrawInlineText(Graphics g, string text, Font font, int x, int y, int h, Color color)
        {
            Size sz = TextRenderer.MeasureText(g, text, font, new Size(400, h), TextFormatFlags.NoPrefix | TextFormatFlags.NoPadding);
            TextRenderer.DrawText(g, text, font, new Rectangle(x, y, sz.Width + 2, h), color, TextFormatFlags.Left | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.NoPrefix | TextFormatFlags.NoPadding);
            return x + sz.Width;
        }

        private int DrawKeyPill(Graphics g, string keyText, int x, int y, Color accent)
        {
            Size sz = TextRenderer.MeasureText(g, keyText, _keyFont, new Size(160, 22), TextFormatFlags.NoPrefix | TextFormatFlags.NoPadding);
            int w = Math.Max(34, sz.Width + 14);
            Rectangle r = new Rectangle(x, y, w, 22);
            using (SolidBrush b = new SolidBrush(Color.FromArgb(30, accent)))
            using (Pen p = new Pen(Color.FromArgb(150, accent), 1))
            {
                DarkTheme.FillRoundedRect(g, b, r, 5);
                DarkTheme.DrawRoundedRect(g, p, r, 5);
            }
            DarkTheme.DrawCenteredPillText(g, keyText, _keyFont, r, accent);
            return r.Right;
        }

        private void DrawBreadcrumbsInline(Graphics g, string[] crumbs, int startX, int y, int maxRight)
        {
            if (crumbs == null || crumbs.Length == 0) return;
            int cx = startX;
            int padX = crumbs.Length >= 4 ? 10 : 14;
            for (int c = 0; c < crumbs.Length; c++)
            {
                string crumb = crumbs[c] ?? string.Empty;
                if (string.IsNullOrEmpty(crumb)) continue;
                if (c > 0)
                {
                    if (cx + 12 > maxRight) break;
                    DarkTheme.DrawCenteredPillText(g, "›", _itemTitleFont, new Rectangle(cx, y, 10, 20), DarkTheme.AccentCyan);
                    cx += 11;
                }
                Size sz = TextRenderer.MeasureText(g, crumb, _crumbFont, new Size(200, 20), TextFormatFlags.NoPrefix | TextFormatFlags.NoPadding);
                int cw = Math.Min(180, Math.Max(30, sz.Width + padX));
                if (cx + cw > maxRight)
                {
                    cw = maxRight - cx;
                    if (cw < 36) break;
                }
                Rectangle cRect = new Rectangle(cx, y, cw, 20);
                using (SolidBrush cb = new SolidBrush(DarkTheme.BgElevated))
                using (Pen cp = new Pen(DarkTheme.BorderBright, 1))
                {
                    DarkTheme.FillRoundedRect(g, cb, cRect, 5);
                    DarkTheme.DrawRoundedRect(g, cp, cRect, 5);
                }
                DarkTheme.DrawCenteredPillText(g, crumb, _crumbFont, cRect, DarkTheme.TextPrimary, TextFormatFlags.EndEllipsis);
                cx += cw + 3;
            }
        }

        protected override void Dispose(bool disposing)
        {
            if (disposing)
            {
                _numFont.Dispose();
                _stepFont.Dispose();
                _subFont.Dispose();
                _keyFont.Dispose();
                _itemTitleFont.Dispose();
                _crumbFont.Dispose();
                _targetFont.Dispose();
                _tipTitleFont.Dispose();
                _tipPathFont.Dispose();
                _tipSubFont.Dispose();
            }
            base.Dispose(disposing);
        }
    }

    /// <summary>
    /// Airy, beginner-friendly time-span selector card for First-Run Wizard Step 3.
    /// Zero technical jargon: clean title, time span, optional Popular badge, and 3-5 word subtitle.
    /// </summary>
    public sealed class WizardTimeSpanCard : Control
    {
        private readonly Font _badgeFont;
        private readonly Font _titleFont;
        private readonly Font _timeFont;
        private readonly Font _subFont;
        private readonly Font _checkFont;
        private bool _hovered;
        private bool _pressed;
        private bool _selected;
        private bool _isCompletedLocked;
        private bool _isCurrentActiveTier;
        private Color _badgeAccentColor;

        public string ProfileKey { get; set; }
        public string DisplayTitle { get; set; }
        public string DurationText { get; set; }
        public string SubtitleText { get; set; }
        public string BadgeText { get; set; }

        public bool Selected
        {
            get { return _selected; }
            set { if (_selected != value) { _selected = value; Invalidate(); } }
        }

        public bool IsCompletedLocked
        {
            get { return _isCompletedLocked; }
            set
            {
                if (_isCompletedLocked != value)
                {
                    _isCompletedLocked = value;
                    if (_isCompletedLocked)
                    {
                        _hovered = false;
                        _pressed = false;
                    }
                    Cursor = _isCompletedLocked ? Cursors.Default : Cursors.Hand;
                    Invalidate();
                }
            }
        }

        public bool IsCurrentActiveTier
        {
            get { return _isCurrentActiveTier; }
            set { if (_isCurrentActiveTier != value) { _isCurrentActiveTier = value; Invalidate(); } }
        }

        public Color BadgeAccentColor
        {
            get { return _badgeAccentColor; }
            set { if (_badgeAccentColor != value) { _badgeAccentColor = value; Invalidate(); } }
        }

        public WizardTimeSpanCard()
        {
            DoubleBuffered = true;
            SetStyle(ControlStyles.AllPaintingInWmPaint | ControlStyles.OptimizedDoubleBuffer | ControlStyles.UserPaint | ControlStyles.ResizeRedraw, true);
            Cursor = Cursors.Hand;
            ProfileKey = "Standard";
            DisplayTitle = "Standard";
            DurationText = "~2 hours";
            SubtitleText = "Best for daily gaming";
            BadgeText = string.Empty;
            _badgeAccentColor = DarkTheme.AccentCyan;

            _badgeFont = DarkTheme.CreateFont(10.5f, FontStyle.Bold);
            _titleFont = DarkTheme.CreateFont(19f, FontStyle.Bold);
            _timeFont = DarkTheme.CreateFont(15.5f, FontStyle.Bold);
            _subFont = DarkTheme.CreateFont(12.5f, FontStyle.Regular);
            _checkFont = DarkTheme.CreateFont(11.5f, FontStyle.Bold);
        }

        protected override void OnMouseEnter(EventArgs e)
        {
            if (!_isCompletedLocked)
            {
                _hovered = true;
                Invalidate();
            }
            base.OnMouseEnter(e);
        }

        protected override void OnMouseLeave(EventArgs e)
        {
            if (_hovered || _pressed)
            {
                _hovered = false;
                _pressed = false;
                Invalidate();
            }
            base.OnMouseLeave(e);
        }

        protected override void OnMouseDown(MouseEventArgs e)
        {
            if (e.Button == MouseButtons.Left && !_isCompletedLocked)
            {
                _pressed = true;
                Invalidate();
            }
            base.OnMouseDown(e);
        }

        protected override void OnMouseUp(MouseEventArgs e)
        {
            if (_pressed)
            {
                _pressed = false;
                Invalidate();
            }
            base.OnMouseUp(e);
        }

        protected override void OnPaint(PaintEventArgs e)
        {
            Graphics g = e.Graphics;
            g.SmoothingMode = SmoothingMode.AntiAlias;
            g.TextRenderingHint = System.Drawing.Text.TextRenderingHint.ClearTypeGridFit;

            int py = (!_isCompletedLocked && _pressed) ? 1 : 0;
            Rectangle card = new Rectangle(1, 1 + py, Width - 3, Height - 4);

            Color bgCol;
            Color bdCol;
            float bdW;
            if (_isCompletedLocked)
            {
                bgCol = _isCurrentActiveTier
                    ? DarkTheme.BlendColor(DarkTheme.BgCard, DarkTheme.AccentGreen, 0.06f)
                    : DarkTheme.BgInput;
                bdCol = _isCurrentActiveTier ? Color.FromArgb(95, DarkTheme.AccentGreen) : DarkTheme.Border;
                bdW = _isCurrentActiveTier ? 1.5f : 1.0f;
            }
            else if (_selected)
            {
                bgCol = _pressed ? Color.FromArgb(18, 30, 48) : (_hovered ? Color.FromArgb(28, 46, 70) : Color.FromArgb(20, 35, 56));
                bdCol = _hovered ? DarkTheme.BlendColor(DarkTheme.AccentCyan, Color.White, 0.25f) : DarkTheme.AccentCyan;
                bdW = 2.0f;
            }
            else
            {
                bgCol = _pressed ? DarkTheme.BgElevated : (_hovered ? DarkTheme.BgCardHover : DarkTheme.BgCard);
                bdCol = _pressed ? DarkTheme.AccentCyan : (_hovered ? Color.FromArgb(145, DarkTheme.AccentCyan) : DarkTheme.Border);
                bdW = (_hovered || _pressed) ? 1.5f : 1.0f;
            }

            if (!_isCompletedLocked && (_selected || (_hovered && !_pressed)))
            {
                using (Pen halo = new Pen(Color.FromArgb(_selected ? 40 : 24, DarkTheme.AccentCyan), 1.0f))
                {
                    DarkTheme.DrawRoundedRect(g, halo, new Rectangle(0, py, Width - 1, Height - 2), 15);
                }
            }

            using (SolidBrush bg = new SolidBrush(bgCol))
            using (Pen bd = new Pen(bdCol, bdW))
            {
                DarkTheme.FillRoundedRect(g, bg, card, 14);
                DarkTheme.DrawRoundedRect(g, bd, card, 14);
            }

            // Optional top-left status/popular badge
            if (!string.IsNullOrEmpty(BadgeText))
            {
                Color bAccent = _badgeAccentColor;
                int maxBadgeW = (!_isCompletedLocked && _selected) ? (Width - 52) : (Width - 28);
                Size bSz = TextRenderer.MeasureText(g, BadgeText, _badgeFont, new Size(maxBadgeW, 22), TextFormatFlags.NoPrefix | TextFormatFlags.NoPadding);
                int bw = Math.Min(maxBadgeW, Math.Max(72, bSz.Width + 18));
                Rectangle bRect = new Rectangle(14, 14 + py, bw, 22);
                using (SolidBrush bb = new SolidBrush(Color.FromArgb(30, bAccent)))
                using (Pen bp = new Pen(Color.FromArgb(135, bAccent), 1))
                {
                    DarkTheme.FillRoundedRect(g, bb, bRect, 11);
                    DarkTheme.DrawRoundedRect(g, bp, bRect, 11);
                }
                DarkTheme.DrawCenteredPillText(g, BadgeText, _badgeFont, bRect, bAccent, TextFormatFlags.EndEllipsis);
            }

            // Selected check indicator (top-right)
            if (!_isCompletedLocked && _selected)
            {
                Rectangle chkRect = new Rectangle(Width - 36, 14 + py, 22, 22);
                using (SolidBrush cb = new SolidBrush(DarkTheme.AccentCyan))
                {
                    g.FillEllipse(cb, chkRect);
                }
                DarkTheme.DrawCenteredPillText(g, "✓", _checkFont, chkRect, DarkTheme.BgCanvas);
            }

            // Centered Title, Time, Divider, and Calm Subtitle
            Color titleCol = _isCompletedLocked
                ? (_isCurrentActiveTier ? DarkTheme.TextPrimary : DarkTheme.TextSecondary)
                : DarkTheme.TextPrimary;
            Color timeCol = _isCompletedLocked
                ? (_isCurrentActiveTier ? DarkTheme.AccentGreen : DarkTheme.TextMuted)
                : DarkTheme.AccentCyan;
            Color divCol = _isCompletedLocked
                ? (_isCurrentActiveTier ? Color.FromArgb(85, DarkTheme.AccentGreen) : DarkTheme.Border)
                : (_selected ? Color.FromArgb(110, DarkTheme.AccentCyan) : DarkTheme.BorderBright);
            Color subCol = _isCompletedLocked ? DarkTheme.TextMuted : DarkTheme.TextSecondary;

            TextRenderer.DrawText(g, DisplayTitle ?? ProfileKey, _titleFont, new Rectangle(12, 62 + py, Width - 24, 28), titleCol, TextFormatFlags.HorizontalCenter | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.EndEllipsis | TextFormatFlags.NoPrefix);
            TextRenderer.DrawText(g, DurationText ?? string.Empty, _timeFont, new Rectangle(12, 96 + py, Width - 24, 24), timeCol, TextFormatFlags.HorizontalCenter | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.NoPrefix);

            int divW = 42;
            using (Pen div = new Pen(divCol, 1.5f))
            {
                g.DrawLine(div, (Width - divW) / 2, 134 + py, (Width + divW) / 2, 134 + py);
            }

            TextRenderer.DrawText(g, SubtitleText ?? string.Empty, _subFont, new Rectangle(14, 148 + py, Width - 28, Math.Max(36, Height - 162)), subCol, TextFormatFlags.HorizontalCenter | TextFormatFlags.Top | TextFormatFlags.WordBreak | TextFormatFlags.NoPrefix);
        }

        protected override void Dispose(bool disposing)
        {
            if (disposing)
            {
                _badgeFont.Dispose();
                _titleFont.Dispose();
                _timeFont.Dispose();
                _subFont.Dispose();
                _checkFont.Dispose();
            }
            base.Dispose(disposing);
        }
    }

    /// <summary>
    /// Visual Vendor BIOS Breadcrumb Card for Tab 3 (BIOS Guide in Simple mode, BIOS &amp; Unlocks in Expert mode).
    /// Simple mode renders a calm 3-step Pocket Guide with visual core cards; Expert mode renders compact breadcrumbs + CO map.
    /// </summary>
    public sealed class BiosBreadcrumbCard : Control
    {
        private readonly Font _titleFont;
        private readonly Font _simpleTitleFont;
        private readonly Font _stepFont;
        private readonly Font _subFont;
        private readonly Font _crumbFont;
        private readonly Font _badgeFont;
        private readonly Font _monoFont;
        private readonly Font _monoTinyFont;
        private readonly Font _coreLabelFont;
        private readonly Font _coreLabelCompactFont;
        private readonly Font _coreLabelTinyFont;
        private BiosGuideInfo _guide;
        private HardwareAdvisorReport _report;
        private List<CoreRecord> _cores;
        private string _boardLine;
        private bool _hasVerifiedOffsets;
        private bool _simpleMode;
        private bool _simpleShowFixesMode;
        private bool _simpleFixesUserOverridden;
        private string _lastSimpleStateKey;
        private Rectangle _simpleTogglePillRect;
        private bool _simpleToggleHovered;
        private bool _simpleTogglePressed;

        public bool SimpleMode
        {
            get { return _simpleMode; }
            set
            {
                if (_simpleMode != value)
                {
                    _simpleMode = value;
                    Invalidate();
                }
            }
        }

        public bool IsShowingSimpleFixes
        {
            get { return _simpleShowFixesMode; }
        }

        public BiosBreadcrumbCard()
        {
            DoubleBuffered = true;
            SetStyle(ControlStyles.AllPaintingInWmPaint | ControlStyles.OptimizedDoubleBuffer | ControlStyles.UserPaint | ControlStyles.ResizeRedraw, true);
            _titleFont = DarkTheme.CreateFont(13.5f, FontStyle.Bold);
            _simpleTitleFont = DarkTheme.CreateFont(17.5f, FontStyle.Bold);
            _stepFont = DarkTheme.CreateFont(13.5f, FontStyle.Bold);
            _subFont = DarkTheme.CreateFont(11.5f, FontStyle.Regular);
            _crumbFont = DarkTheme.CreateFont(10.5f, FontStyle.Bold);
            _badgeFont = DarkTheme.CreateFont(10.5f, FontStyle.Bold);
            _monoFont = DarkTheme.CreateMonoFont(11.5f, FontStyle.Bold);
            _monoTinyFont = DarkTheme.CreateMonoFont(9.5f, FontStyle.Bold);
            _coreLabelFont = DarkTheme.CreateFont(12.5f, FontStyle.Bold);
            _coreLabelCompactFont = DarkTheme.CreateFont(11f, FontStyle.Bold);
            _coreLabelTinyFont = DarkTheme.CreateFont(9.5f, FontStyle.Bold);
            _cores = new List<CoreRecord>();
            _boardLine = string.Empty;
            _lastSimpleStateKey = string.Empty;
            _simpleTogglePillRect = Rectangle.Empty;
        }

        public void SetData(BiosGuideInfo guide, string boardLine, string coSummaryText, string pboSummaryText, bool hasVerifiedOffsets)
        {
            _guide = guide ?? new BiosGuideInfo();
            _boardLine = boardLine ?? string.Empty;
            _hasVerifiedOffsets = hasVerifiedOffsets;
            Invalidate();
        }

        public void SetSimpleGuideData(List<CoreRecord> cores, HardwareAdvisorReport report, bool simpleMode)
        {
            _cores = cores ?? new List<CoreRecord>();
            _report = report;
            _simpleMode = simpleMode;

            bool canShowFixes = (_report != null && _report.NeedsAnyBiosChange);
            string stateKey = string.Format(
                CultureInfo.InvariantCulture,
                "{0}|{1}|{2}|{3}",
                _report != null ? (_report.CpuName ?? string.Empty) : string.Empty,
                _report != null ? (_report.MbName ?? string.Empty) : string.Empty,
                _report != null ? _report.NeedsBiosChangeCount : 0,
                _hasVerifiedOffsets ? 1 : 0);

            if (!string.Equals(_lastSimpleStateKey, stateKey, StringComparison.Ordinal))
            {
                _lastSimpleStateKey = stateKey;
                _simpleFixesUserOverridden = false;
            }

            if (!canShowFixes)
            {
                _simpleShowFixesMode = false;
                _simpleFixesUserOverridden = false;
            }
            else if (!_simpleFixesUserOverridden)
            {
                _simpleShowFixesMode = (!_hasVerifiedOffsets && canShowFixes);
            }

            Invalidate();
        }

        protected override void OnMouseMove(MouseEventArgs e)
        {
            bool hov = _simpleMode && !_simpleTogglePillRect.IsEmpty && _simpleTogglePillRect.Contains(e.Location);
            if (hov != _simpleToggleHovered)
            {
                _simpleToggleHovered = hov;
                Cursor = hov ? Cursors.Hand : Cursors.Default;
                Invalidate();
            }
            base.OnMouseMove(e);
        }

        protected override void OnMouseLeave(EventArgs e)
        {
            if (_simpleToggleHovered || _simpleTogglePressed)
            {
                _simpleToggleHovered = false;
                _simpleTogglePressed = false;
                Cursor = Cursors.Default;
                Invalidate();
            }
            base.OnMouseLeave(e);
        }

        protected override void OnMouseDown(MouseEventArgs e)
        {
            if (e.Button == MouseButtons.Left && _simpleMode && !_simpleTogglePillRect.IsEmpty && _simpleTogglePillRect.Contains(e.Location))
            {
                _simpleTogglePressed = true;
                Invalidate();
            }
            base.OnMouseDown(e);
        }

        protected override void OnMouseUp(MouseEventArgs e)
        {
            if (_simpleTogglePressed)
            {
                _simpleTogglePressed = false;
                Invalidate();
            }
            base.OnMouseUp(e);
        }

        protected override void OnMouseClick(MouseEventArgs e)
        {
            if (e.Button == MouseButtons.Left && _simpleMode && !_simpleTogglePillRect.IsEmpty && _simpleTogglePillRect.Contains(e.Location))
            {
                _simpleShowFixesMode = !_simpleShowFixesMode;
                _simpleFixesUserOverridden = true;
                Invalidate();
                return;
            }
            base.OnMouseClick(e);
        }

        protected override void OnPaint(PaintEventArgs e)
        {
            Graphics g = e.Graphics;
            g.SmoothingMode = SmoothingMode.AntiAlias;
            g.TextRenderingHint = System.Drawing.Text.TextRenderingHint.ClearTypeGridFit;

            if (_simpleMode)
            {
                PaintSimplePocketGuide(g);
                return;
            }

            _simpleTogglePillRect = Rectangle.Empty;

            Rectangle card = new Rectangle(0, 0, Width - 1, Height - 1);
            using (SolidBrush bg = new SolidBrush(DarkTheme.BgCard))
            using (Pen bd = new Pen(DarkTheme.Border, 1))
            {
                DarkTheme.FillRoundedRect(g, bg, card, 12);
                DarkTheme.DrawRoundedRect(g, bd, card, 12);
            }

            BiosGuideInfo guide = _guide ?? new BiosGuideInfo();
            string vendorName = !string.IsNullOrEmpty(guide.Vendor) ? guide.Vendor.Replace(" AM5", string.Empty) : "AM5";
            string rawEntry = (_report != null && !string.IsNullOrEmpty(_report.BiosEntryKey))
                ? _report.BiosEntryKey
                : (guide.EntryKey ?? "Del/F2");
            int arrowPos = rawEntry.IndexOf("->", StringComparison.Ordinal);
            if (arrowPos > 0) rawEntry = rawEntry.Substring(0, arrowPos).Trim();
            string shortEntry = rawEntry.Replace(" or ", "/");
            string saveKey = (_report != null && !string.IsNullOrEmpty(_report.BiosSaveKey))
                ? _report.BiosSaveKey
                : (guide.SaveKey ?? "F10");

            TextRenderer.DrawText(g, "UEFI BIOS Entry", _titleFont, new Rectangle(14, 10, 152, 22), DarkTheme.TextPrimary, TextFormatFlags.Left | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.NoPrefix);

            string vendorPill = string.Format(
                CultureInfo.InvariantCulture,
                "{0} • {1} • {2}",
                vendorName,
                shortEntry,
                saveKey);
            Size vSz = TextRenderer.MeasureText(g, vendorPill, _badgeFont, new Size(240, 22), TextFormatFlags.NoPrefix | TextFormatFlags.NoPadding);
            int vw = Math.Min(Math.Max(120, Width - 168), Math.Max(110, vSz.Width + 16));
            Rectangle vRect = new Rectangle(Width - 14 - vw, 10, vw, 22);
            using (SolidBrush vb = new SolidBrush(Color.FromArgb(26, DarkTheme.AccentCyan)))
            using (Pen vp = new Pen(Color.FromArgb(120, DarkTheme.AccentCyan), 1))
            {
                DarkTheme.FillRoundedRect(g, vb, vRect, 11);
                DarkTheme.DrawRoundedRect(g, vp, vRect, 11);
            }
            DarkTheme.DrawCenteredPillText(g, vendorPill, _badgeFont, vRect, DarkTheme.AccentCyan, TextFormatFlags.EndEllipsis);

            string displayBoardLine = _boardLine ?? string.Empty;
            if (Width < 460 && !string.IsNullOrEmpty(displayBoardLine))
            {
                displayBoardLine = displayBoardLine.Replace("  •  ", " • ").Replace("Thermal Cap ", "Cap ");
            }
            TextRenderer.DrawText(g, displayBoardLine, _subFont, new Rectangle(14, 34, Width - 28, 17), DarkTheme.TextSecondary, TextFormatFlags.Left | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.EndEllipsis | TextFormatFlags.NoPrefix);

            // Pic-7 breadcrumb pill bar: [Ai Tweaker] › [PBO] › [Curve Optimizer] → [Per Core]
            DrawSimpleCoBreadcrumbBar(g, guide.CurveOptimizerPath, 14, 55, Width - 28);

            // Pic-7 visual core-tile grid directly on card surface (no hollow green outer box)
            Rectangle expertGridArea = ComputeExpertGridArea(Size);
            if (_hasVerifiedOffsets && _cores != null && _cores.Count > 0)
            {
                DrawSimpleCoreCardGrid(g, expertGridArea);
            }
            else
            {
                using (SolidBrush eb = new SolidBrush(DarkTheme.BgInput))
                using (Pen ep = new Pen(DarkTheme.Border, 1))
                {
                    DarkTheme.FillRoundedRect(g, eb, expertGridArea, 10);
                    DarkTheme.DrawRoundedRect(g, ep, expertGridArea, 10);
                }
                TextRenderer.DrawText(
                    g,
                    "Finish an undervolt first to see your per-core BIOS numbers here.",
                    _subFont,
                    new Rectangle(expertGridArea.X + 16, expertGridArea.Y + 12, Math.Max(40, expertGridArea.Width - 32), Math.Max(40, expertGridArea.Height - 24)),
                    DarkTheme.TextSecondary,
                    TextFormatFlags.HorizontalCenter | TextFormatFlags.VerticalCenter | TextFormatFlags.WordBreak | TextFormatFlags.NoPrefix);
            }

            int btnDivY = Math.Max(expertGridArea.Bottom + 6, Height - 60);
            using (Pen divExp = new Pen(Color.FromArgb(20, 255, 255, 255), 1))
            {
                g.DrawLine(divExp, 14, btnDivY, Width - 14, btnDivY);
            }
        }

        private void PaintSimplePocketGuide(Graphics g)
        {
            _simpleTogglePillRect = Rectangle.Empty;

            Rectangle card = new Rectangle(0, 0, Width - 1, Height - 1);
            using (SolidBrush bg = new SolidBrush(DarkTheme.BgCard))
            using (Pen bd = new Pen(DarkTheme.Border, 1))
            {
                DarkTheme.FillRoundedRect(g, bg, card, 14);
                DarkTheme.DrawRoundedRect(g, bd, card, 14);
            }

            BiosGuideInfo guide = _guide ?? new BiosGuideInfo();
            string vendor = (_report != null && !string.IsNullOrEmpty(_report.MbVendor))
                ? _report.MbVendor
                : (!string.IsNullOrEmpty(guide.Vendor) ? guide.Vendor : "AM5");
            string entryKey = (_report != null && !string.IsNullOrEmpty(_report.BiosEntryKey))
                ? _report.BiosEntryKey
                : "Del or F2";
            string advHint = (_report != null && !string.IsNullOrEmpty(_report.BiosAdvancedHint))
                ? _report.BiosAdvancedHint
                : string.Empty;
            string saveKey = (_report != null && !string.IsNullOrEmpty(_report.BiosSaveKey))
                ? _report.BiosSaveKey
                : "F10";

            // Top Pill Bar: Option 1 (left), optional toggle pill, Vendor pill (right)
            string opt1Text = "OPTION 1  •  TAKE A PHOTO";
            Size opt1Sz = TextRenderer.MeasureText(g, opt1Text, _badgeFont, new Size(240, 22), TextFormatFlags.NoPrefix | TextFormatFlags.NoPadding);
            int opt1W = Math.Min(220, Math.Max(156, opt1Sz.Width + 20));
            Rectangle opt1Rect = new Rectangle(22, 14, opt1W, 22);
            using (SolidBrush o1b = new SolidBrush(Color.FromArgb(28, DarkTheme.AccentCyan)))
            using (Pen o1p = new Pen(Color.FromArgb(135, DarkTheme.AccentCyan), 1))
            {
                DarkTheme.FillRoundedRect(g, o1b, opt1Rect, 11);
                DarkTheme.DrawRoundedRect(g, o1p, opt1Rect, 11);
            }
            DarkTheme.DrawCenteredPillText(g, opt1Text, _badgeFont, opt1Rect, DarkTheme.AccentCyan, TextFormatFlags.EndEllipsis);

            Size vSz = TextRenderer.MeasureText(g, vendor, _badgeFont, new Size(140, 22), TextFormatFlags.NoPrefix | TextFormatFlags.NoPadding);
            int vw = Math.Min(120, Math.Max(58, vSz.Width + 18));
            Rectangle vRect = new Rectangle(Width - 22 - vw, 14, vw, 22);
            using (SolidBrush vb = new SolidBrush(DarkTheme.BgElevated))
            using (Pen vp = new Pen(DarkTheme.BorderBright, 1))
            {
                DarkTheme.FillRoundedRect(g, vb, vRect, 11);
                DarkTheme.DrawRoundedRect(g, vp, vRect, 11);
            }
            DarkTheme.DrawCenteredPillText(g, vendor, _badgeFont, vRect, DarkTheme.TextPrimary, TextFormatFlags.EndEllipsis);

            bool canToggleFixes = _hasVerifiedOffsets && _report != null && _report.NeedsAnyBiosChange;
            if (canToggleFixes)
            {
                string toggleTxt = _simpleShowFixesMode
                    ? "← Back to Core Values"
                    : string.Format(CultureInfo.InvariantCulture, "⚠ Fix BIOS ({0}) →", _report.NeedsBiosChangeCount);
                Color toggleAccent = _simpleShowFixesMode ? DarkTheme.AccentCyan : DarkTheme.AccentAmber;
                Size tSz = TextRenderer.MeasureText(g, toggleTxt, _badgeFont, new Size(210, 22), TextFormatFlags.NoPrefix | TextFormatFlags.NoPadding);
                int maxToggleW = Math.Max(90, (vRect.Left - 8) - (opt1Rect.Right + 8));
                int tw = Math.Min(maxToggleW, Math.Max(118, tSz.Width + 18));
                int ty = _simpleTogglePressed ? 15 : 14;
                Rectangle tRect = new Rectangle(vRect.Left - 8 - tw, ty, tw, 22);
                _simpleTogglePillRect = new Rectangle(vRect.Left - 8 - tw, 14, tw, 22);
                Color tFill = _simpleTogglePressed
                    ? Color.FromArgb(65, toggleAccent)
                    : (_simpleToggleHovered ? Color.FromArgb(52, toggleAccent) : Color.FromArgb(30, toggleAccent));
                Color tBorder = _simpleToggleHovered ? DarkTheme.BlendColor(toggleAccent, Color.White, 0.25f) : Color.FromArgb(155, toggleAccent);
                using (SolidBrush tb = new SolidBrush(tFill))
                using (Pen tp = new Pen(tBorder, _simpleToggleHovered ? 1.3f : 1.0f))
                {
                    DarkTheme.FillRoundedRect(g, tb, tRect, 11);
                    DarkTheme.DrawRoundedRect(g, tp, tRect, 11);
                }
                DarkTheme.DrawCenteredPillText(g, toggleTxt, _badgeFont, tRect, _simpleToggleHovered ? Color.White : toggleAccent, TextFormatFlags.EndEllipsis);
            }

            bool showFixes = _simpleShowFixesMode && _report != null && _report.NeedsAnyBiosChange;
            if (showFixes)
            {
                TextRenderer.DrawText(g, "Recommended BIOS Fixes", _simpleTitleFont, new Rectangle(22, 44, Width - 44, 26), DarkTheme.TextPrimary, TextFormatFlags.Left | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.EndEllipsis | TextFormatFlags.NoPrefix);
                TextRenderer.DrawText(g, "Fix these quick settings first so your CPU & RAM run at full speed.", _subFont, new Rectangle(22, 72, Width - 44, 18), DarkTheme.TextSecondary, TextFormatFlags.Left | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.EndEllipsis | TextFormatFlags.NoPrefix);

                using (Pen div = new Pen(Color.FromArgb(24, 255, 255, 255), 1))
                {
                    g.DrawLine(div, 22, 94, Width - 22, 94);
                }

                // Step 1
                DrawSimpleStepCircle(g, "1", 22, 108, DarkTheme.AccentCyan);
                int x1 = 56;
                x1 = DrawSimpleInlineText(g, "Restart PC & tap ", _stepFont, x1, 106, 26, DarkTheme.TextPrimary);
                x1 = DrawSimpleKeyPill(g, entryKey, x1 + 2, 108, DarkTheme.AccentCyan);
                if (!string.IsNullOrEmpty(advHint) && x1 + 100 < Width - 22)
                {
                    TextRenderer.DrawText(g, "  •  " + advHint, _subFont, new Rectangle(x1 + 4, 106, Width - 22 - (x1 + 4), 26), DarkTheme.TextSecondary, TextFormatFlags.Left | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.EndEllipsis | TextFormatFlags.NoPrefix);
                }

                // Step 2: Recommended BIOS Fixes items
                List<OnboardingChecklistStep> needed = new List<OnboardingChecklistStep>();
                if (_report.OnboardingSteps != null)
                {
                    for (int i = 0; i < _report.OnboardingSteps.Count; i++)
                    {
                        if (_report.OnboardingSteps[i] != null && _report.OnboardingSteps[i].NeedsBiosChange)
                        {
                            needed.Add(_report.OnboardingSteps[i]);
                        }
                    }
                }

                DrawSimpleStepCircle(g, "2", 22, 144, DarkTheme.AccentAmber);
                string s2Hdr = needed.Count == 1 ? "Change this setting:" : "Change these settings:";
                TextRenderer.DrawText(g, s2Hdr, _stepFont, new Rectangle(56, 142, Width - 78, 26), DarkTheme.TextPrimary, TextFormatFlags.Left | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.NoPrefix);

                Rectangle fixesArea = new Rectangle(22, 174, Width - 44, 212);
                int count = Math.Min(4, needed.Count);
                if (count > 0)
                {
                    int gap = count >= 4 ? 5 : 8;
                    int rowH = Math.Min(68, Math.Max(48, (fixesArea.Height - (gap * (count - 1))) / count));
                    int totalH = (rowH * count) + (gap * (count - 1));
                    int startY = fixesArea.Y + Math.Max(0, (fixesArea.Height - totalH) / 2);

                    for (int i = 0; i < count; i++)
                    {
                        OnboardingChecklistStep st = needed[i];
                        bool isRamExpo = string.Equals(st.Id, HardwareAdvisor.StepIdRamExpo, StringComparison.OrdinalIgnoreCase);
                        int ry = startY + (i * (rowH + gap));
                        Rectangle rowRect = new Rectangle(fixesArea.X, ry, fixesArea.Width, rowH);

                        Color rowFill = isRamExpo
                            ? DarkTheme.BlendColor(DarkTheme.BgInput, DarkTheme.AccentAmber, 0.06f)
                            : DarkTheme.BgInput;
                        Color rowBorder = isRamExpo
                            ? Color.FromArgb(150, DarkTheme.AccentAmber)
                            : DarkTheme.Border;

                        using (SolidBrush rb = new SolidBrush(rowFill))
                        using (Pen rp = new Pen(rowBorder, 1))
                        {
                            DarkTheme.FillRoundedRect(g, rb, rowRect, 9);
                            DarkTheme.DrawRoundedRect(g, rp, rowRect, 9);
                        }

                        if (isRamExpo)
                        {
                            using (SolidBrush pip = new SolidBrush(DarkTheme.AccentAmber))
                            {
                                DarkTheme.FillRoundedRect(g, pip, new Rectangle(rowRect.X + 1, rowRect.Y + 7, 3, Math.Max(14, rowRect.Height - 14)), 2);
                            }
                        }

                        int leftX = rowRect.X + 14;
                        int topY = ry + (rowH <= 54 ? 4 : 6);
                        string targetTxt = st.TargetValuePill ?? string.Empty;
                        int titleMaxRight = rowRect.Right - 12;
                        if (!string.IsNullOrEmpty(targetTxt))
                        {
                            Size tSz = TextRenderer.MeasureText(g, targetTxt, _badgeFont, new Size(220, 20), TextFormatFlags.NoPrefix | TextFormatFlags.NoPadding);
                            int tw = Math.Min(210, Math.Max(64, tSz.Width + 18));
                            Rectangle tRect = new Rectangle(rowRect.Right - 12 - tw, topY, tw, 20);
                            using (SolidBrush tb = new SolidBrush(Color.FromArgb(30, DarkTheme.AccentAmber)))
                            using (Pen tp = new Pen(Color.FromArgb(145, DarkTheme.AccentAmber), 1))
                            {
                                DarkTheme.FillRoundedRect(g, tb, tRect, 6);
                                DarkTheme.DrawRoundedRect(g, tp, tRect, 6);
                            }
                            DarkTheme.DrawCenteredPillText(g, targetTxt, _badgeFont, tRect, Color.FromArgb(254, 240, 138), TextFormatFlags.EndEllipsis);

                            Rectangle arrowRect = new Rectangle(tRect.Left - 18, topY, 16, 20);
                            DarkTheme.DrawCenteredPillText(g, "→", _badgeFont, arrowRect, DarkTheme.AccentAmber);
                            titleMaxRight = arrowRect.Left - 4;
                        }

                        string itemTitle = !string.IsNullOrEmpty(st.PlainTitle) ? st.PlainTitle : (st.Title ?? string.Empty);
                        TextRenderer.DrawText(
                            g,
                            itemTitle,
                            _coreLabelFont,
                            new Rectangle(leftX, topY, Math.Max(90, titleMaxRight - leftX), 20),
                            DarkTheme.TextPrimary,
                            TextFormatFlags.Left | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.EndEllipsis | TextFormatFlags.NoPrefix);

                        int crumbY = ry + rowH - (rowH <= 54 ? 23 : 26);
                        DrawSimpleStepBreadcrumbs(g, st.BreadcrumbPills, leftX, crumbY, rowRect.Right - 12);
                    }
                }

                // Compact Watchdog Safety Tip Callout (y = 394..448)
                string simpleWdPath = !string.IsNullOrEmpty(_report.WatchdogBiosPath)
                    ? _report.WatchdogBiosPath
                    : HardwareAdvisor.ResolveWatchdogTimerBiosPath(vendor);
                Rectangle simpleTipRect = new Rectangle(22, 394, Math.Max(120, Width - 44), 54);
                using (SolidBrush stb = new SolidBrush(DarkTheme.BlendColor(DarkTheme.BgInput, DarkTheme.AccentCyan, 0.07f)))
                using (Pen stp = new Pen(Color.FromArgb(120, DarkTheme.AccentCyan), 1))
                {
                    DarkTheme.FillRoundedRect(g, stb, simpleTipRect, 8);
                    DarkTheme.DrawRoundedRect(g, stp, simpleTipRect, 8);
                }
                using (SolidBrush sbar = new SolidBrush(DarkTheme.AccentCyan))
                {
                    DarkTheme.FillRoundedRect(g, sbar, new Rectangle(simpleTipRect.X + 1, simpleTipRect.Y + 7, 3, Math.Max(16, simpleTipRect.Height - 14)), 2);
                }
                int stx = simpleTipRect.X + 12;
                int stw = Math.Max(100, simpleTipRect.Width - 22);
                TextRenderer.DrawText(g, "Recommended Unattended Safety Tip: Core Watchdog Timer (~2.68s)", _crumbFont, new Rectangle(stx, simpleTipRect.Y + 4, stw, 16), DarkTheme.TextPrimary, TextFormatFlags.Left | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.EndEllipsis | TextFormatFlags.NoPrefix);
                TextRenderer.DrawText(g, simpleWdPath, _coreLabelTinyFont, new Rectangle(stx, simpleTipRect.Y + 21, stw, 15), DarkTheme.AccentCyan, TextFormatFlags.Left | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.EndEllipsis | TextFormatFlags.NoPrefix);
                TextRenderer.DrawText(g, "Turns rare deep-CO hangs into automatic clean reboots during unattended tuning.", _subFont, new Rectangle(stx, simpleTipRect.Y + 36, stw, 15), DarkTheme.TextSecondary, TextFormatFlags.Left | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.EndEllipsis | TextFormatFlags.NoPrefix);

                // Step 3
                DrawSimpleStepCircle(g, "3", 22, 460, DarkTheme.AccentGreen);
                int x3 = 56;
                x3 = DrawSimpleInlineText(g, "Press ", _stepFont, x3, 458, 26, DarkTheme.TextPrimary);
                x3 = DrawSimpleKeyPill(g, saveKey, x3 + 2, 460, DarkTheme.AccentGreen);
                DrawSimpleInlineText(g, " to Save & Restart", _stepFont, x3 + 4, 458, 26, DarkTheme.TextPrimary);

                using (Pen div2 = new Pen(Color.FromArgb(20, 255, 255, 255), 1))
                {
                    g.DrawLine(div2, 22, 498, Width - 22, 498);
                }
                return;
            }

            // Save Permanently in BIOS (Optional)
            TextRenderer.DrawText(g, "Save Permanently in BIOS (Optional)", _simpleTitleFont, new Rectangle(22, 44, Width - 44, 26), DarkTheme.TextPrimary, TextFormatFlags.Left | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.EndEllipsis | TextFormatFlags.NoPrefix);
            TextRenderer.DrawText(g, "Undervolty already applies this on startup — BIOS entry is optional.", _subFont, new Rectangle(22, 72, Width - 44, 18), DarkTheme.TextSecondary, TextFormatFlags.Left | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.EndEllipsis | TextFormatFlags.NoPrefix);

            using (Pen divSave = new Pen(Color.FromArgb(24, 255, 255, 255), 1))
            {
                g.DrawLine(divSave, 22, 94, Width - 22, 94);
            }

            // Step 1: Restart & tap key
            DrawSimpleStepCircle(g, "1", 22, 108, DarkTheme.AccentCyan);
            int sx1 = 56;
            sx1 = DrawSimpleInlineText(g, "Restart PC & tap ", _stepFont, sx1, 106, 26, DarkTheme.TextPrimary);
            sx1 = DrawSimpleKeyPill(g, entryKey, sx1 + 2, 108, DarkTheme.AccentCyan);
            if (!string.IsNullOrEmpty(advHint) && sx1 + 100 < Width - 22)
            {
                TextRenderer.DrawText(g, "  •  " + advHint, _subFont, new Rectangle(sx1 + 4, 106, Width - 22 - (sx1 + 4), 26), DarkTheme.TextSecondary, TextFormatFlags.Left | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.EndEllipsis | TextFormatFlags.NoPrefix);
            }

            // Step 2: Breadcrumbs + Per Core + Visual Core Card Grid
            DrawSimpleStepCircle(g, "2", 22, 144, DarkTheme.AccentCyan);
            TextRenderer.DrawText(g, "Enter your per-core values:", _stepFont, new Rectangle(56, 142, Width - 78, 26), DarkTheme.TextPrimary, TextFormatFlags.Left | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.NoPrefix);

            DrawSimpleCoBreadcrumbBar(g, guide.CurveOptimizerPath, 56, 172, Width - 78);

            Rectangle gridArea = ComputeSimpleGridArea(Size);
            if (_hasVerifiedOffsets && _cores != null && _cores.Count > 0)
            {
                DrawSimpleCoreCardGrid(g, gridArea);
            }
            else
            {
                using (SolidBrush eb = new SolidBrush(DarkTheme.BgInput))
                using (Pen ep = new Pen(DarkTheme.Border, 1))
                {
                    DarkTheme.FillRoundedRect(g, eb, gridArea, 10);
                    DarkTheme.DrawRoundedRect(g, ep, gridArea, 10);
                }
                TextRenderer.DrawText(
                    g,
                    "Finish an undervolt first to see your per-core BIOS numbers here.",
                    _subFont,
                    new Rectangle(gridArea.X + 20, gridArea.Y + 20, gridArea.Width - 40, gridArea.Height - 40),
                    DarkTheme.TextSecondary,
                    TextFormatFlags.HorizontalCenter | TextFormatFlags.VerticalCenter | TextFormatFlags.WordBreak | TextFormatFlags.NoPrefix);
            }

            // Step 3: Save & Restart
            DrawSimpleStepCircle(g, "3", 22, 460, DarkTheme.AccentGreen);
            int sx3 = 56;
            sx3 = DrawSimpleInlineText(g, "Press ", _stepFont, sx3, 458, 26, DarkTheme.TextPrimary);
            sx3 = DrawSimpleKeyPill(g, saveKey, sx3 + 2, 460, DarkTheme.AccentGreen);
            DrawSimpleInlineText(g, " to Save & Restart", _stepFont, sx3 + 4, 458, 26, DarkTheme.TextPrimary);

            using (Pen divSave2 = new Pen(Color.FromArgb(20, 255, 255, 255), 1))
            {
                g.DrawLine(divSave2, 22, 498, Width - 22, 498);
            }
        }

        private void DrawSimpleStepBreadcrumbs(Graphics g, string[] crumbs, int startX, int y, int maxRight)
        {
            if (crumbs == null || crumbs.Length == 0) return;
            int cx = startX;
            int padX = crumbs.Length >= 4 ? 10 : 14;
            for (int c = 0; c < crumbs.Length; c++)
            {
                string crumb = crumbs[c] ?? string.Empty;
                if (string.IsNullOrEmpty(crumb)) continue;
                if (c > 0)
                {
                    if (cx + 12 > maxRight) break;
                    DarkTheme.DrawCenteredPillText(g, "›", _coreLabelFont, new Rectangle(cx, y, 10, 22), DarkTheme.AccentCyan);
                    cx += 11;
                }
                Size sz = TextRenderer.MeasureText(g, crumb, _crumbFont, new Size(210, 22), TextFormatFlags.NoPrefix | TextFormatFlags.NoPadding);
                int cw = Math.Min(195, Math.Max(32, sz.Width + padX));
                if (cx + cw > maxRight)
                {
                    cw = maxRight - cx;
                    if (cw < 36) break;
                }
                Rectangle cRect = new Rectangle(cx, y, cw, 22);
                using (SolidBrush cb = new SolidBrush(DarkTheme.BgElevated))
                using (Pen cp = new Pen(DarkTheme.BorderBright, 1))
                {
                    DarkTheme.FillRoundedRect(g, cb, cRect, 5);
                    DarkTheme.DrawRoundedRect(g, cp, cRect, 5);
                }
                DarkTheme.DrawCenteredPillText(g, crumb, _crumbFont, cRect, DarkTheme.TextPrimary, TextFormatFlags.EndEllipsis);
                cx += cw + 3;
            }
        }

        private void DrawSimpleStepCircle(Graphics g, string num, int x, int y, Color accent)
        {
            Rectangle r = new Rectangle(x, y, 24, 24);
            using (SolidBrush b = new SolidBrush(Color.FromArgb(34, accent)))
            using (Pen p = new Pen(Color.FromArgb(165, accent), 1.5f))
            {
                g.FillEllipse(b, r);
                g.DrawEllipse(p, r);
            }
            DarkTheme.DrawCenteredPillText(g, num, _badgeFont, r, accent);
        }

        private static int DrawSimpleInlineText(Graphics g, string text, Font font, int x, int y, int h, Color color)
        {
            Size sz = TextRenderer.MeasureText(g, text, font, new Size(420, h), TextFormatFlags.NoPrefix | TextFormatFlags.NoPadding);
            TextRenderer.DrawText(g, text, font, new Rectangle(x, y, sz.Width + 2, h), color, TextFormatFlags.Left | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.NoPrefix | TextFormatFlags.NoPadding);
            return x + sz.Width;
        }

        private int DrawSimpleKeyPill(Graphics g, string keyText, int x, int y, Color accent)
        {
            Size sz = TextRenderer.MeasureText(g, keyText, _monoFont, new Size(160, 22), TextFormatFlags.NoPrefix | TextFormatFlags.NoPadding);
            int w = Math.Max(34, sz.Width + 14);
            Rectangle r = new Rectangle(x, y, w, 22);
            using (SolidBrush b = new SolidBrush(Color.FromArgb(30, accent)))
            using (Pen p = new Pen(Color.FromArgb(150, accent), 1))
            {
                DarkTheme.FillRoundedRect(g, b, r, 5);
                DarkTheme.DrawRoundedRect(g, p, r, 5);
            }
            DarkTheme.DrawCenteredPillText(g, keyText, _monoFont, r, accent);
            return r.Right;
        }

        private void DrawSimpleCoBreadcrumbBar(Graphics g, string rawPath, int x, int y, int width)
        {
            string[] rawParts = (rawPath ?? string.Empty).Split(new string[] { "->" }, StringSplitOptions.RemoveEmptyEntries);
            List<string> crumbs = new List<string>();
            for (int i = 0; i < rawParts.Length; i++)
            {
                string trimmed = rawParts[i].Trim();
                if (!string.IsNullOrEmpty(trimmed))
                {
                    crumbs.Add(trimmed);
                }
            }

            bool narrow = width < 460;
            if (narrow)
            {
                if (crumbs.Count >= 5)
                {
                    List<string> shortened = new List<string>();
                    for (int i = 0; i < crumbs.Count; i++)
                    {
                        if (string.Equals(crumbs[i], "Advanced CPU Configuration", StringComparison.OrdinalIgnoreCase) ||
                            string.Equals(crumbs[i], "Advanced CPU Settings", StringComparison.OrdinalIgnoreCase))
                        {
                            continue;
                        }
                        shortened.Add(crumbs[i]);
                    }
                    crumbs = shortened;
                }
                for (int i = 0; i < crumbs.Count; i++)
                {
                    if (string.Equals(crumbs[i], "Precision Boost Overdrive", StringComparison.OrdinalIgnoreCase))
                    {
                        crumbs[i] = "PBO";
                    }
                    else if (string.Equals(crumbs[i], "AMD Overclocking", StringComparison.OrdinalIgnoreCase))
                    {
                        crumbs[i] = "AMD OC";
                    }
                    else if (crumbs.Count >= 4 && string.Equals(crumbs[i], "Curve Optimizer", StringComparison.OrdinalIgnoreCase))
                    {
                        crumbs[i] = "Curve Opt";
                    }
                }
            }

            int perCoreW = narrow ? 64 : 76;
            int arrowW = narrow ? 14 : 16;
            int crumbPad = narrow ? 10 : 14;
            int sepW = narrow ? 10 : 12;
            int sepStep = narrow ? 11 : 13;
            int crumbGap = narrow ? 2 : 3;
            int maxCrumbRight = x + width - perCoreW - arrowW - 4;
            int cx = x;

            for (int i = 0; i < crumbs.Count; i++)
            {
                string crumb = crumbs[i];
                if (i > 0)
                {
                    if (cx + sepStep > maxCrumbRight) break;
                    DarkTheme.DrawCenteredPillText(g, "›", _titleFont, new Rectangle(cx, y, sepW, 24), DarkTheme.AccentCyan);
                    cx += sepStep;
                }
                Size sz = TextRenderer.MeasureText(g, crumb, _crumbFont, new Size(210, 24), TextFormatFlags.NoPrefix | TextFormatFlags.NoPadding);
                int cw = Math.Min(narrow ? 132 : 195, Math.Max(narrow ? 30 : 36, sz.Width + crumbPad));
                if (cx + cw > maxCrumbRight)
                {
                    cw = maxCrumbRight - cx;
                    if (cw < (narrow ? 32 : 40)) break;
                }
                Rectangle cRect = new Rectangle(cx, y, cw, 24);
                using (SolidBrush cb = new SolidBrush(DarkTheme.BgElevated))
                using (Pen cp = new Pen(DarkTheme.BorderBright, 1))
                {
                    DarkTheme.FillRoundedRect(g, cb, cRect, 6);
                    DarkTheme.DrawRoundedRect(g, cp, cRect, 6);
                }
                DarkTheme.DrawCenteredPillText(g, crumb, _crumbFont, cRect, DarkTheme.TextPrimary, TextFormatFlags.EndEllipsis);
                cx += cw + crumbGap;
            }

            // Highlight target "→ Per Core" pill
            Rectangle arrowRect = new Rectangle(cx + 1, y, arrowW - 2, 24);
            DarkTheme.DrawCenteredPillText(g, "→", _badgeFont, arrowRect, DarkTheme.AccentGreen);
            Rectangle pcRect = new Rectangle(arrowRect.Right + 2, y, perCoreW, 24);
            using (SolidBrush pb = new SolidBrush(Color.FromArgb(30, DarkTheme.AccentGreen)))
            using (Pen pp = new Pen(Color.FromArgb(145, DarkTheme.AccentGreen), 1))
            {
                DarkTheme.FillRoundedRect(g, pb, pcRect, 6);
                DarkTheme.DrawRoundedRect(g, pp, pcRect, 6);
            }
            DarkTheme.DrawCenteredPillText(g, "Per Core", _badgeFont, pcRect, DarkTheme.AccentGreen);
        }

        private struct SimpleCoreGridLayout
        {
            public Rectangle Area;
            public int Count;
            public int Cols;
            public int Rows;
            public int ColGap;
            public int RowGap;
            public int CardW;
            public int CardH;
            public int StartX;
            public int StartY;
        }

        private static Rectangle ComputeSimpleGridArea(Size cardSize)
        {
            return new Rectangle(22, 208, Math.Max(80, cardSize.Width - 44), 236);
        }

        private static Rectangle ComputeExpertGridArea(Size cardSize)
        {
            return new Rectangle(14, 87, Math.Max(80, cardSize.Width - 28), Math.Max(108, cardSize.Height - 154));
        }

        private static SimpleCoreGridLayout ComputeSimpleCoreGridLayout(Rectangle area, int count)
        {
            SimpleCoreGridLayout lay = new SimpleCoreGridLayout();
            lay.Area = area;
            lay.Count = count;
            if (count <= 0)
            {
                return lay;
            }

            int cols;
            if (count <= 3) cols = Math.Max(2, count);
            else if (count == 4) cols = 2;
            else if (count <= 6) cols = 3;
            else if (count <= 16) cols = 4;
            else if (count <= 25) cols = 5;
            else if (count <= 36) cols = 6;
            else cols = 8;

            int rows = (count + cols - 1) / cols;
            bool narrow = area.Width < 420;
            bool shortArea = area.Height < 180;
            int colGap = narrow
                ? (cols >= 6 ? 4 : (cols >= 4 ? 6 : 8))
                : (cols >= 6 ? 6 : (cols == 5 ? 8 : 10));
            int rowGap = rows >= 7
                ? 3
                : (rows >= 5 ? (shortArea ? 3 : 5) : (rows == 4 ? (shortArea ? 5 : 7) : 8));

            int cardW = Math.Max(44, (area.Width - (colGap * (cols - 1))) / cols);
            int maxFitH = rows > 0 ? ((area.Height - 4 - (rowGap * (rows - 1))) / rows) : 36;
            int idealH = rows <= 2 ? 40 : (rows == 3 ? 38 : (rows == 4 ? 38 : (rows == 5 ? 35 : 31)));
            int minCardH = shortArea ? 20 : 22;
            int cardH = Math.Max(minCardH, Math.Min(idealH, maxFitH));
            int totalW = (cardW * cols) + (colGap * (cols - 1));
            int totalH = (cardH * rows) + (rowGap * (rows - 1));
            int startX = area.X + Math.Max(0, (area.Width - totalW) / 2);
            int startY = shortArea
                ? (area.Y + Math.Min(18, Math.Max(2, (area.Height - totalH) / 2)))
                : (area.Y + Math.Min(20, Math.Max(2, (area.Height - totalH) / 3)));

            lay.Cols = cols;
            lay.Rows = rows;
            lay.ColGap = colGap;
            lay.RowGap = rowGap;
            lay.CardW = cardW;
            lay.CardH = cardH;
            lay.StartX = startX;
            lay.StartY = startY;
            return lay;
        }

        private int ComputeFittedTileCountForArea(Rectangle area)
        {
            if (_cores == null || _cores.Count == 0)
            {
                return 0;
            }
            SimpleCoreGridLayout lay = ComputeSimpleCoreGridLayout(area, _cores.Count);
            int fitted = 0;
            for (int i = 0; i < lay.Count; i++)
            {
                int r = i / lay.Cols;
                int c = i % lay.Cols;
                int cx = lay.StartX + (c * (lay.CardW + lay.ColGap));
                int cy = lay.StartY + (r * (lay.CardH + lay.RowGap));
                if (cx + lay.CardW <= area.Right && cy + lay.CardH <= area.Bottom)
                {
                    fitted++;
                }
            }
            return fitted;
        }

        public int ComputeSimpleGridFittedTileCount(Size cardSize)
        {
            return ComputeFittedTileCountForArea(ComputeSimpleGridArea(cardSize));
        }

        public int ComputeExpertGridFittedTileCount(Size cardSize)
        {
            return ComputeFittedTileCountForArea(ComputeExpertGridArea(cardSize));
        }

        private void DrawSimpleCoreCardGrid(Graphics g, Rectangle area)
        {
            if (_cores == null || _cores.Count == 0) return;

            SimpleCoreGridLayout lay = ComputeSimpleCoreGridLayout(area, _cores.Count);
            bool compact = (lay.CardW < 96) || (lay.CardH < 32);
            bool tiny = (lay.CardH < 32) || (lay.CardW < 96);
            Font labelFont = tiny ? _coreLabelTinyFont : _coreLabelCompactFont;
            Font valFont = tiny ? _monoTinyFont : _monoFont;
            int padL = lay.CardW < 64 ? 5 : (lay.CardW < 76 ? 6 : (lay.CardW < 122 ? 9 : 11));
            int padR = lay.CardW < 64 ? 4 : padL;
            int coreW = lay.CardW < 64 ? 22 : (lay.CardW < 76 ? 24 : (compact ? 30 : (lay.CardW < 122 ? 54 : 64)));

            for (int i = 0; i < lay.Count; i++)
            {
                CoreRecord cr = _cores[i];
                int r = i / lay.Cols;
                int c = i % lay.Cols;
                int cx = lay.StartX + (c * (lay.CardW + lay.ColGap));
                int cy = lay.StartY + (r * (lay.CardH + lay.RowGap));

                Rectangle cell = new Rectangle(cx, cy, lay.CardW, lay.CardH);
                int val = cr.FinalRecommendedCo;
                Color accent = val < 0 ? DarkTheme.AccentGreen : (val > 0 ? DarkTheme.AccentAmber : DarkTheme.TextMuted);

                int cornerR = lay.CardH < 30 ? 6 : 8;
                using (SolidBrush bg = new SolidBrush(DarkTheme.BgInput))
                using (Pen bd = new Pen(DarkTheme.Border, 1))
                {
                    DarkTheme.FillRoundedRect(g, bg, cell, cornerR);
                    DarkTheme.DrawRoundedRect(g, bd, cell, cornerR);
                }

                // Crisp left accent pip scaled cleanly to cell height
                int pipH = Math.Max(10, cell.Height - 12);
                int pipY = cell.Y + Math.Max(4, (cell.Height - pipH) / 2);
                using (SolidBrush pip = new SolidBrush(Color.FromArgb(val == 0 ? 90 : 210, accent)))
                {
                    DarkTheme.FillRoundedRect(g, pip, new Rectangle(cell.X + 1, pipY, 3, pipH), 2);
                }

                string coreName = compact
                    ? string.Format(CultureInfo.InvariantCulture, "C{0}", cr.LogicalCore)
                    : string.Format(CultureInfo.InvariantCulture, "Core {0}", cr.LogicalCore);
                string biosVal;
                if (val < 0)
                {
                    biosVal = string.Format(CultureInfo.InvariantCulture, "-{0}", Math.Abs(val));
                }
                else if (val > 0)
                {
                    biosVal = string.Format(CultureInfo.InvariantCulture, "+{0}", val);
                }
                else
                {
                    biosVal = "0";
                }

                TextRenderer.DrawText(g, coreName, labelFont, new Rectangle(cell.X + padL, cell.Y, coreW, cell.Height), DarkTheme.TextPrimary, TextFormatFlags.Left | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.NoPrefix);
                int valX = cell.X + padL + coreW;
                int valW = Math.Max(22, cell.Right - padR - valX);
                TextRenderer.DrawText(g, biosVal, valFont, new Rectangle(valX, cell.Y, valW, cell.Height), accent, TextFormatFlags.Right | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.EndEllipsis | TextFormatFlags.NoPrefix);
            }
        }

        protected override void Dispose(bool disposing)
        {
            if (disposing)
            {
                _titleFont.Dispose();
                _simpleTitleFont.Dispose();
                _stepFont.Dispose();
                _subFont.Dispose();
                _crumbFont.Dispose();
                _badgeFont.Dispose();
                _monoFont.Dispose();
                _monoTinyFont.Dispose();
                _coreLabelFont.Dispose();
                _coreLabelCompactFont.Dispose();
                _coreLabelTinyFont.Dispose();
            }
            base.Dispose(disposing);
        }
    }

    public sealed class UnlockActionEventArgs : EventArgs
    {
        public string UnlockId { get; private set; }
        public string ActionKey { get; private set; }

        public UnlockActionEventArgs(string unlockId, string actionKey)
        {
            UnlockId = unlockId ?? string.Empty;
            ActionKey = actionKey ?? string.Empty;
        }
    }

    /// <summary>
    /// Displays all 5 AM5 Performance Unlocks (Async eCLK, DDR5 1:1 UCLK &amp; FCLK, Zen 5 Curve Shaper,
    /// Dual-CCD V-Cache Parking, PBO Boost &amp; Power Mode) with color-coded status pills and 1-click action buttons.
    /// </summary>
    public sealed class Am5UnlocksControl : Control
    {
        private struct ActionHitBox
        {
            public string UnlockId;
            public string ActionKey;
            public Rectangle Bounds;
        }

        private readonly Font _headerFont;
        private readonly Font _titleFont;
        private readonly Font _summaryFont;
        private readonly Font _hintFont;
        private readonly Font _badgeFont;
        private readonly Font _tipTitleFont;
        private readonly Font _tipPathFont;
        private readonly Font _tipSubFont;
        private readonly List<ActionHitBox> _actionHitBoxes;
        private HardwareAdvisorReport _report;
        private string _hoveredActionKey;
        private string _pressedActionKey;
        private Rectangle _watchdogCalloutBounds;
        private string _watchdogCalloutText;

        public event EventHandler<UnlockActionEventArgs> UnlockActionRequested;

        public int ActiveActionButtonCount
        {
            get { return _actionHitBoxes.Count; }
        }

        public Rectangle WatchdogCalloutBoundsForTest
        {
            get { return _watchdogCalloutBounds; }
        }

        public string WatchdogCalloutTextForTest
        {
            get { return _watchdogCalloutText ?? string.Empty; }
        }

        public Am5UnlocksControl()
        {
            DoubleBuffered = true;
            SetStyle(ControlStyles.AllPaintingInWmPaint | ControlStyles.OptimizedDoubleBuffer | ControlStyles.UserPaint | ControlStyles.ResizeRedraw, true);
            _headerFont = DarkTheme.CreateFont(13.5f, FontStyle.Bold);
            _titleFont = DarkTheme.CreateFont(12.5f, FontStyle.Bold);
            _summaryFont = DarkTheme.CreateFont(11.5f, FontStyle.Regular);
            _hintFont = DarkTheme.CreateFont(10.5f, FontStyle.Regular);
            _badgeFont = DarkTheme.CreateFont(10.5f, FontStyle.Bold);
            _tipTitleFont = DarkTheme.CreateFont(10f, FontStyle.Bold);
            _tipPathFont = DarkTheme.CreateFont(9.5f, FontStyle.Bold);
            _tipSubFont = DarkTheme.CreateFont(9f, FontStyle.Regular);
            _actionHitBoxes = new List<ActionHitBox>();
            _hoveredActionKey = string.Empty;
            _pressedActionKey = string.Empty;
            _watchdogCalloutBounds = Rectangle.Empty;
            _watchdogCalloutText = string.Empty;
        }

        public void SetReport(HardwareAdvisorReport report)
        {
            _report = report;
            _hoveredActionKey = string.Empty;
            _pressedActionKey = string.Empty;
            Cursor = Cursors.Default;
            Invalidate();
        }

        public bool InvokeActionForTest(string actionKey)
        {
            if (string.IsNullOrEmpty(actionKey)) return false;
            for (int i = 0; i < _actionHitBoxes.Count; i++)
            {
                if (string.Equals(_actionHitBoxes[i].ActionKey, actionKey, StringComparison.OrdinalIgnoreCase))
                {
                    RaiseUnlockAction(_actionHitBoxes[i].UnlockId, _actionHitBoxes[i].ActionKey);
                    return true;
                }
            }
            return false;
        }

        private void RaiseUnlockAction(string unlockId, string actionKey)
        {
            EventHandler<UnlockActionEventArgs> h = UnlockActionRequested;
            if (h != null)
            {
                h(this, new UnlockActionEventArgs(unlockId, actionKey));
            }
        }

        private bool HitTestAction(Point pt, out ActionHitBox hit)
        {
            for (int i = 0; i < _actionHitBoxes.Count; i++)
            {
                if (_actionHitBoxes[i].Bounds.Contains(pt))
                {
                    hit = _actionHitBoxes[i];
                    return true;
                }
            }
            hit = new ActionHitBox();
            return false;
        }

        protected override void OnMouseMove(MouseEventArgs e)
        {
            ActionHitBox hit;
            string nextHover = HitTestAction(e.Location, out hit) ? hit.ActionKey : string.Empty;
            if (!string.Equals(_hoveredActionKey, nextHover, StringComparison.Ordinal))
            {
                _hoveredActionKey = nextHover;
                Cursor = string.IsNullOrEmpty(_hoveredActionKey) ? Cursors.Default : Cursors.Hand;
                Invalidate();
            }
            base.OnMouseMove(e);
        }

        protected override void OnMouseLeave(EventArgs e)
        {
            if (!string.IsNullOrEmpty(_hoveredActionKey) || !string.IsNullOrEmpty(_pressedActionKey))
            {
                _hoveredActionKey = string.Empty;
                _pressedActionKey = string.Empty;
                Cursor = Cursors.Default;
                Invalidate();
            }
            base.OnMouseLeave(e);
        }

        protected override void OnMouseDown(MouseEventArgs e)
        {
            if (e.Button == MouseButtons.Left)
            {
                ActionHitBox hit;
                if (HitTestAction(e.Location, out hit))
                {
                    _pressedActionKey = hit.ActionKey;
                    Invalidate();
                }
            }
            base.OnMouseDown(e);
        }

        protected override void OnMouseUp(MouseEventArgs e)
        {
            if (!string.IsNullOrEmpty(_pressedActionKey))
            {
                _pressedActionKey = string.Empty;
                Invalidate();
            }
            base.OnMouseUp(e);
        }

        protected override void OnMouseClick(MouseEventArgs e)
        {
            if (e.Button == MouseButtons.Left)
            {
                ActionHitBox hit;
                if (HitTestAction(e.Location, out hit))
                {
                    RaiseUnlockAction(hit.UnlockId, hit.ActionKey);
                    return;
                }
            }
            base.OnMouseClick(e);
        }

        protected override void OnPaint(PaintEventArgs e)
        {
            _actionHitBoxes.Clear();

            Graphics g = e.Graphics;
            g.SmoothingMode = SmoothingMode.AntiAlias;
            g.TextRenderingHint = System.Drawing.Text.TextRenderingHint.ClearTypeGridFit;

            Rectangle card = new Rectangle(0, 0, Width - 1, Height - 1);
            using (SolidBrush bg = new SolidBrush(DarkTheme.BgCard))
            using (Pen bd = new Pen(DarkTheme.Border, 1))
            {
                DarkTheme.FillRoundedRect(g, bg, card, 10);
                DarkTheme.DrawRoundedRect(g, bd, card, 10);
            }

            List<AdvisorUnlockItem> items = (_report != null && _report.Unlocks != null)
                ? _report.Unlocks
                : new List<AdvisorUnlockItem>();

            List<AdvisorUnlockItem> warnItems = new List<AdvisorUnlockItem>();
            List<AdvisorUnlockItem> oppItems = new List<AdvisorUnlockItem>();
            List<AdvisorUnlockItem> goodItems = new List<AdvisorUnlockItem>();
            for (int i = 0; i < items.Count; i++)
            {
                AdvisorUnlockItem u = items[i];
                if (u == null) continue;
                if (string.Equals(u.Status, AdvisorUnlockItem.StatusWarning, StringComparison.OrdinalIgnoreCase))
                {
                    warnItems.Add(u);
                }
                else if (string.Equals(u.Status, AdvisorUnlockItem.StatusOpportunity, StringComparison.OrdinalIgnoreCase))
                {
                    oppItems.Add(u);
                }
                else
                {
                    goodItems.Add(u);
                }
            }

            // Card header (y = 10..38, divider y = 44)
            TextRenderer.DrawText(
                g,
                "AM5 Hardware Check",
                _headerFont,
                new Rectangle(16, 10, 196, 26),
                DarkTheme.TextPrimary,
                TextFormatFlags.Left | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.NoPrefix);

            int pillRight = Width - 14;
            if (goodItems.Count > 0)
            {
                string goodPill = string.Format(CultureInfo.InvariantCulture, "✓ {0} Good", goodItems.Count);
                pillRight = DrawHeaderCountPillRight(g, goodPill, pillRight, 12, DarkTheme.AccentGreen) - 6;
            }
            if (oppItems.Count > 0)
            {
                string oppPill = oppItems.Count == 1
                    ? "★ 1 Unlock"
                    : string.Format(CultureInfo.InvariantCulture, "★ {0} Unlocks", oppItems.Count);
                pillRight = DrawHeaderCountPillRight(g, oppPill, pillRight, 12, DarkTheme.AccentCyan) - 6;
            }
            if (warnItems.Count > 0)
            {
                string warnPill = string.Format(CultureInfo.InvariantCulture, "⚠ {0} Needs Attention", warnItems.Count);
                DrawHeaderCountPillRight(g, warnPill, pillRight, 12, DarkTheme.AccentAmber);
            }
            else if (items.Count > 0)
            {
                DrawHeaderCountPillRight(g, "✓ 0 Issues", pillRight, 12, DarkTheme.AccentGreen);
            }

            using (Pen div = new Pen(DarkTheme.Border, 1))
            {
                g.DrawLine(div, 14, 44, Width - 14, 44);
            }

            if (items.Count == 0)
            {
                TextRenderer.DrawText(g, "Hardware advisor will list AM5 platform unlocks once CPU/board info loads.", _summaryFont, new Rectangle(20, 60, Width - 40, Height - 80), DarkTheme.TextMuted, TextFormatFlags.HorizontalCenter | TextFormatFlags.VerticalCenter | TextFormatFlags.WordBreak | TextFormatFlags.NoPrefix);
                return;
            }

            // Body (y = 52..bodyBottom) with optional compact Core Watchdog Safety Tip callout at bottom
            _watchdogCalloutBounds = Rectangle.Empty;
            _watchdogCalloutText = string.Empty;
            string wdPath = (_report != null && !string.IsNullOrEmpty(_report.WatchdogBiosPath))
                ? _report.WatchdogBiosPath
                : string.Empty;
            bool showWatchdogBanner = !string.IsNullOrEmpty(wdPath) && Height >= 280;
            Rectangle wdRect = showWatchdogBanner
                ? new Rectangle(14, Height - 62, Math.Max(140, Width - 28), 54)
                : Rectangle.Empty;

            int bodyTop = 52;
            int bodyBottom = showWatchdogBanner ? (wdRect.Top - 8) : (Height - 10);
            int availH = Math.Max(140, bodyBottom - bodyTop);

            int groupCount = (warnItems.Count > 0 ? 1 : 0) + (oppItems.Count > 0 ? 1 : 0) + (goodItems.Count > 0 ? 1 : 0);
            int hdrH = 20;
            int cardGap = 6;
            int groupGap = 10;
            int warnH = 68;
            int oppH = 64;
            int goodH = 44;

            int totalNeeded = ComputeGroupsHeight(warnItems.Count, oppItems.Count, goodItems.Count, groupCount, hdrH, cardGap, groupGap, warnH, oppH, goodH);
            if (totalNeeded > availH)
            {
                hdrH = 18;
                cardGap = 4;
                groupGap = 6;
                totalNeeded = ComputeGroupsHeight(warnItems.Count, oppItems.Count, goodItems.Count, groupCount, hdrH, cardGap, groupGap, warnH, oppH, goodH);
            }
            if (totalNeeded > availH)
            {
                int overhead = (groupCount * hdrH) + (Math.Max(0, groupCount - 1) * groupGap) +
                    (Math.Max(0, warnItems.Count - 1) * cardGap) +
                    (Math.Max(0, oppItems.Count - 1) * cardGap) +
                    (Math.Max(0, goodItems.Count - 1) * cardGap);
                int rawCardsH = (warnItems.Count * warnH) + (oppItems.Count * oppH) + (goodItems.Count * goodH);
                int availCardsH = Math.Max(90, availH - overhead);
                if (rawCardsH > 0)
                {
                    float scale = (float)availCardsH / (float)rawCardsH;
                    warnH = Math.Max(52, (int)Math.Floor(warnH * scale));
                    oppH = Math.Max(48, (int)Math.Floor(oppH * scale));
                    goodH = Math.Max(36, (int)Math.Floor(goodH * scale));
                }
            }

            int curY = bodyTop;
            bool drewAnyGroup = false;

            if (warnItems.Count > 0)
            {
                curY = DrawCategoryGroup(g, "⚠ NEEDS ATTENTION", DarkTheme.AccentAmber, warnItems, curY, hdrH, warnH, cardGap, 0, bodyBottom);
                drewAnyGroup = true;
            }
            if (oppItems.Count > 0)
            {
                if (drewAnyGroup) curY += groupGap;
                curY = DrawCategoryGroup(g, "★ BONUS UNLOCKS", DarkTheme.AccentCyan, oppItems, curY, hdrH, oppH, cardGap, 1, bodyBottom);
                drewAnyGroup = true;
            }
            if (goodItems.Count > 0)
            {
                if (drewAnyGroup) curY += groupGap;
                DrawCategoryGroup(g, "✓ LOOKS GOOD!", DarkTheme.AccentGreen, goodItems, curY, hdrH, goodH, cardGap, 2, bodyBottom);
            }

            if (showWatchdogBanner)
            {
                string wdTitle = "Recommended Unattended Safety Tip: Core Watchdog Timer (~2.68s)";
                string wdDesc = "Turns rare deep-CO hangs into automatic clean reboots during unattended tuning.";
                _watchdogCalloutBounds = wdRect;
                _watchdogCalloutText = wdTitle + " | " + wdPath + " | " + wdDesc;

                using (SolidBrush tb = new SolidBrush(DarkTheme.BlendColor(DarkTheme.BgInput, DarkTheme.AccentCyan, 0.07f)))
                using (Pen tp = new Pen(Color.FromArgb(125, DarkTheme.AccentCyan), 1))
                {
                    DarkTheme.FillRoundedRect(g, tb, wdRect, 8);
                    DarkTheme.DrawRoundedRect(g, tp, wdRect, 8);
                }
                using (SolidBrush bar = new SolidBrush(DarkTheme.AccentCyan))
                {
                    DarkTheme.FillRoundedRect(g, bar, new Rectangle(wdRect.X + 1, wdRect.Y + 7, 3, Math.Max(16, wdRect.Height - 14)), 2);
                }
                int tx = wdRect.X + 12;
                int tw = Math.Max(100, wdRect.Width - 22);
                TextRenderer.DrawText(
                    g,
                    wdTitle,
                    _tipTitleFont,
                    new Rectangle(tx, wdRect.Y + 4, tw, 16),
                    DarkTheme.TextPrimary,
                    TextFormatFlags.Left | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.EndEllipsis | TextFormatFlags.NoPrefix);
                TextRenderer.DrawText(
                    g,
                    wdPath,
                    _tipPathFont,
                    new Rectangle(tx, wdRect.Y + 21, tw, 15),
                    DarkTheme.AccentCyan,
                    TextFormatFlags.Left | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.EndEllipsis | TextFormatFlags.NoPrefix);
                TextRenderer.DrawText(
                    g,
                    wdDesc,
                    _tipSubFont,
                    new Rectangle(tx, wdRect.Y + 36, tw, 14),
                    DarkTheme.TextSecondary,
                    TextFormatFlags.Left | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.EndEllipsis | TextFormatFlags.NoPrefix);
            }
        }

        private static int ComputeGroupsHeight(int warnCnt, int oppCnt, int goodCnt, int groupCnt, int hdrH, int cardGap, int groupGap, int warnH, int oppH, int goodH)
        {
            int h = (groupCnt * hdrH) + (Math.Max(0, groupCnt - 1) * groupGap);
            if (warnCnt > 0) h += (warnCnt * warnH) + ((warnCnt - 1) * cardGap);
            if (oppCnt > 0) h += (oppCnt * oppH) + ((oppCnt - 1) * cardGap);
            if (goodCnt > 0) h += (goodCnt * goodH) + ((goodCnt - 1) * cardGap);
            return h;
        }

        private int DrawHeaderCountPillRight(Graphics g, string text, int rightEdge, int y, Color accent)
        {
            Size sz = TextRenderer.MeasureText(g, text, _badgeFont, new Size(200, 22), TextFormatFlags.NoPrefix | TextFormatFlags.NoPadding);
            int w = Math.Min(176, Math.Max(64, sz.Width + 16));
            Rectangle r = new Rectangle(rightEdge - w, y, w, 22);
            using (SolidBrush bg = new SolidBrush(Color.FromArgb(28, accent)))
            using (Pen bd = new Pen(Color.FromArgb(135, accent), 1))
            {
                DarkTheme.FillRoundedRect(g, bg, r, 11);
                DarkTheme.DrawRoundedRect(g, bd, r, 11);
            }
            DarkTheme.DrawCenteredPillText(g, text, _badgeFont, r, accent, TextFormatFlags.EndEllipsis);
            return r.Left;
        }

        private int DrawCategoryGroup(Graphics g, string headerText, Color accent, List<AdvisorUnlockItem> list, int startY, int hdrH, int rowH, int cardGap, int kind, int maxBottom)
        {
            int y = startY;
            TextRenderer.DrawText(
                g,
                headerText,
                _badgeFont,
                new Rectangle(16, y, Width - 32, hdrH),
                accent,
                TextFormatFlags.Left | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.NoPrefix);
            y += hdrH + 2;

            for (int i = 0; i < list.Count; i++)
            {
                if (y + rowH > maxBottom + 2) break;
                AdvisorUnlockItem item = list[i];
                Rectangle rowRect = new Rectangle(14, y, Width - 28, rowH);

                if (kind == 2)
                {
                    DrawGoodUnlockRow(g, item, rowRect);
                }
                else
                {
                    DrawProminentUnlockCard(g, item, rowRect, accent, kind == 0);
                }

                y += rowH + (i < list.Count - 1 ? cardGap : 0);
            }
            return y;
        }

        private bool ResolveCardAction(AdvisorUnlockItem item, bool isWarning, out string actionKey, out string buttonText, out Color buttonAccent)
        {
            actionKey = string.Empty;
            buttonText = string.Empty;
            buttonAccent = DarkTheme.AccentCyan;
            if (item == null) return false;

            if (string.Equals(item.Id, HardwareAdvisor.UnlockIdPboPower, StringComparison.OrdinalIgnoreCase) &&
                _report != null && _report.HasThermalPptCap && !_report.ThermalPptCapBypassed)
            {
                actionKey = "unlock_thermal_ppt";
                buttonText = "Unlock Full Power";
                buttonAccent = DarkTheme.AccentCyan;
                return true;
            }
            if (isWarning &&
                string.Equals(item.Id, HardwareAdvisor.UnlockIdX3dParking, StringComparison.OrdinalIgnoreCase) &&
                _report != null && _report.WindowsGameModeEnabled.HasValue && !_report.WindowsGameModeEnabled.Value)
            {
                actionKey = "open_game_mode";
                buttonText = "Open Game Mode";
                buttonAccent = DarkTheme.AccentCyan;
                return true;
            }
            if (isWarning &&
                (string.Equals(item.Id, HardwareAdvisor.UnlockIdDdr5Uclk, StringComparison.OrdinalIgnoreCase) ||
                 string.Equals(item.Id, HardwareAdvisor.UnlockIdX3dParking, StringComparison.OrdinalIgnoreCase)))
            {
                actionKey = "open_bios_setup";
                buttonText = "Show BIOS Fix →";
                buttonAccent = DarkTheme.AccentAmber;
                return true;
            }
            return false;
        }

        private void DrawProminentUnlockCard(Graphics g, AdvisorUnlockItem item, Rectangle rowRect, Color accent, bool isWarning)
        {
            Color fillCol = isWarning
                ? DarkTheme.BlendColor(DarkTheme.BgInput, DarkTheme.AccentAmber, 0.05f)
                : DarkTheme.BgInput;
            Color borderCol = Color.FromArgb(isWarning ? 145 : 100, accent);

            using (SolidBrush rb = new SolidBrush(fillCol))
            using (Pen rp = new Pen(borderCol, 1))
            {
                DarkTheme.FillRoundedRect(g, rb, rowRect, 8);
                DarkTheme.DrawRoundedRect(g, rp, rowRect, 8);
            }

            using (SolidBrush bar = new SolidBrush(accent))
            {
                DarkTheme.FillRoundedRect(g, bar, new Rectangle(rowRect.X + 1, rowRect.Y + 7, 3, Math.Max(16, rowRect.Height - 14)), 2);
            }

            int leftX = rowRect.X + 12;
            int topY = rowRect.Y + (rowRect.Height <= 54 ? 4 : 6);
            string badgeTxt = !string.IsNullOrEmpty(item.BadgeText) ? item.BadgeText : item.Status;
            Size bSz = TextRenderer.MeasureText(g, badgeTxt, _badgeFont, new Size(160, 20), TextFormatFlags.NoPrefix | TextFormatFlags.NoPadding);
            int bw = Math.Min(156, Math.Max(74, bSz.Width + 16));
            Rectangle badgeRect = new Rectangle(rowRect.Right - 10 - bw, topY, bw, 20);
            using (SolidBrush pb = new SolidBrush(Color.FromArgb(30, accent)))
            using (Pen pp = new Pen(Color.FromArgb(145, accent), 1))
            {
                DarkTheme.FillRoundedRect(g, pb, badgeRect, 10);
                DarkTheme.DrawRoundedRect(g, pp, badgeRect, 10);
            }
            DarkTheme.DrawCenteredPillText(g, badgeTxt, _badgeFont, badgeRect, accent, TextFormatFlags.EndEllipsis);

            int titleW = Math.Max(100, badgeRect.Left - 8 - leftX);
            TextRenderer.DrawText(
                g,
                item.Title ?? string.Empty,
                _titleFont,
                new Rectangle(leftX, topY, titleW, 20),
                DarkTheme.TextPrimary,
                TextFormatFlags.Left | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.EndEllipsis | TextFormatFlags.NoPrefix);

            string actionKey;
            string btnText;
            Color btnAccent;
            bool hasAction = ResolveCardAction(item, isWarning, out actionKey, out btnText, out btnAccent);
            int textW = Math.Max(140, rowRect.Right - 12 - leftX);

            if (hasAction)
            {
                Size aSz = TextRenderer.MeasureText(g, btnText, _badgeFont, new Size(170, 22), TextFormatFlags.NoPrefix | TextFormatFlags.NoPadding);
                int btnW = Math.Min(164, Math.Max(118, aSz.Width + 22));
                int btnH = Math.Min(24, Math.Max(20, rowRect.Height - 36));
                Rectangle hitRect = new Rectangle(rowRect.Right - 10 - btnW, rowRect.Bottom - 6 - btnH, btnW, btnH);

                ActionHitBox hb = new ActionHitBox();
                hb.UnlockId = item.Id ?? string.Empty;
                hb.ActionKey = actionKey;
                hb.Bounds = hitRect;
                _actionHitBoxes.Add(hb);

                bool isHovered = string.Equals(_hoveredActionKey, actionKey, StringComparison.Ordinal);
                bool isPressed = string.Equals(_pressedActionKey, actionKey, StringComparison.Ordinal);
                Rectangle drawRect = new Rectangle(hitRect.X, hitRect.Y + (isPressed ? 1 : 0), hitRect.Width, hitRect.Height);

                Color btnFill = isPressed
                    ? Color.FromArgb(66, btnAccent)
                    : (isHovered ? Color.FromArgb(52, btnAccent) : Color.FromArgb(30, btnAccent));
                Color btnBorder = isHovered
                    ? DarkTheme.BlendColor(btnAccent, Color.White, 0.25f)
                    : Color.FromArgb(165, btnAccent);
                Color btnTextCol = isHovered ? Color.White : btnAccent;

                using (SolidBrush ab = new SolidBrush(btnFill))
                using (Pen ap = new Pen(btnBorder, isHovered ? 1.4f : 1.0f))
                {
                    DarkTheme.FillRoundedRect(g, ab, drawRect, 6);
                    DarkTheme.DrawRoundedRect(g, ap, drawRect, 6);
                }
                DarkTheme.DrawCenteredPillText(g, btnText, _badgeFont, drawRect, btnTextCol, TextFormatFlags.EndEllipsis);

                textW = Math.Max(140, hitRect.Left - 12 - leftX);
            }

            int sumY = topY + 21;
            int sumH = rowRect.Height <= 56 ? 15 : 17;
            TextRenderer.DrawText(
                g,
                item.ShortSummary ?? string.Empty,
                _summaryFont,
                new Rectangle(leftX, sumY, textW, sumH),
                isWarning ? DarkTheme.TextPrimary : DarkTheme.TextSecondary,
                TextFormatFlags.Left | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.EndEllipsis | TextFormatFlags.NoPrefix);

            string hintLine = !string.IsNullOrEmpty(item.ActionHint)
                ? item.ActionHint
                : (item.BiosPath ?? string.Empty);
            int hintY = sumY + sumH + (rowRect.Height <= 56 ? 0 : 1);
            int hintH = Math.Max(14, rowRect.Bottom - 5 - hintY);
            Color hintCol = isWarning ? Color.FromArgb(251, 191, 36) : Color.FromArgb(125, 211, 252);
            TextRenderer.DrawText(
                g,
                hintLine,
                _hintFont,
                new Rectangle(leftX, hintY, textW, hintH),
                hintCol,
                TextFormatFlags.Left | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.EndEllipsis | TextFormatFlags.NoPrefix);
        }

        private void DrawGoodUnlockRow(Graphics g, AdvisorUnlockItem item, Rectangle rowRect)
        {
            bool isActive = string.Equals(item.Status, AdvisorUnlockItem.StatusActive, StringComparison.OrdinalIgnoreCase);
            Color pillCol = isActive ? DarkTheme.AccentGreen : DarkTheme.TextSecondary;
            Color rowBorder = isActive ? Color.FromArgb(68, DarkTheme.AccentGreen) : DarkTheme.Border;

            using (SolidBrush rb = new SolidBrush(DarkTheme.BgInput))
            using (Pen rp = new Pen(rowBorder, 1))
            {
                DarkTheme.FillRoundedRect(g, rb, rowRect, 7);
                DarkTheme.DrawRoundedRect(g, rp, rowRect, 7);
            }

            string badgeTxt = !string.IsNullOrEmpty(item.BadgeText) ? item.BadgeText : (isActive ? "✓ Active" : "Info");
            Size bSz = TextRenderer.MeasureText(g, badgeTxt, _badgeFont, new Size(134, 22), TextFormatFlags.NoPrefix | TextFormatFlags.NoPadding);
            int bw = Math.Min(126, Math.Max(78, bSz.Width + 16));
            int pillH = Math.Min(22, rowRect.Height - 10);
            Rectangle pillRect = new Rectangle(rowRect.X + 10, rowRect.Y + (rowRect.Height - pillH) / 2, bw, pillH);
            using (SolidBrush pb = new SolidBrush(Color.FromArgb(26, pillCol)))
            using (Pen pp = new Pen(Color.FromArgb(125, pillCol), 1))
            {
                DarkTheme.FillRoundedRect(g, pb, pillRect, pillH / 2);
                DarkTheme.DrawRoundedRect(g, pp, pillRect, pillH / 2);
            }
            DarkTheme.DrawCenteredPillText(g, badgeTxt, _badgeFont, pillRect, pillCol, TextFormatFlags.EndEllipsis);

            string titleTxt = item.Title ?? string.Empty;
            Size tSz = TextRenderer.MeasureText(g, titleTxt, _titleFont, new Size(230, rowRect.Height), TextFormatFlags.NoPrefix);
            int titleW = Math.Min(215, Math.Max(110, tSz.Width + 6));
            Rectangle titleRect = new Rectangle(pillRect.Right + 10, rowRect.Y, titleW, rowRect.Height);
            TextRenderer.DrawText(
                g,
                titleTxt,
                _titleFont,
                titleRect,
                DarkTheme.TextPrimary,
                TextFormatFlags.Left | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.EndEllipsis | TextFormatFlags.NoPrefix);

            int sumX = titleRect.Right + 8;
            int sumW = Math.Max(80, rowRect.Right - 12 - sumX);
            TextRenderer.DrawText(
                g,
                item.ShortSummary ?? string.Empty,
                _summaryFont,
                new Rectangle(sumX, rowRect.Y, sumW, rowRect.Height),
                DarkTheme.TextSecondary,
                TextFormatFlags.Left | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.EndEllipsis | TextFormatFlags.NoPrefix);
        }

        protected override void Dispose(bool disposing)
        {
            if (disposing)
            {
                _headerFont.Dispose();
                _titleFont.Dispose();
                _summaryFont.Dispose();
                _hintFont.Dispose();
                _badgeFont.Dispose();
                _tipTitleFont.Dispose();
                _tipPathFont.Dispose();
                _tipSubFont.Dispose();
            }
            base.Dispose(disposing);
        }
    }
}
