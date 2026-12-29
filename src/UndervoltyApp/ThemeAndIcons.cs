using System;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.Drawing.Imaging;
using System.IO;
using System.Windows.Forms;

namespace Undervolty.App
{
    public static class DarkTheme
    {
        public static readonly Color BgCanvas = Color.FromArgb(11, 15, 23);       // #0B0F17
        public static readonly Color BgCard = Color.FromArgb(19, 26, 39);         // #131A27
        public static readonly Color BgCardHover = Color.FromArgb(26, 36, 54);    // #1A2436
        public static readonly Color BgElevated = Color.FromArgb(24, 34, 52);     // #182234
        public static readonly Color BgInput = Color.FromArgb(15, 23, 36);        // #0F1724
        public static readonly Color Border = Color.FromArgb(30, 41, 59);         // #1E293B
        public static readonly Color BorderBright = Color.FromArgb(51, 65, 85);   // #334155

        public static readonly Color AccentCyan = Color.FromArgb(56, 189, 248);   // #38BDF8
        public static readonly Color AccentGreen = Color.FromArgb(34, 197, 94);   // #22C55E
        public static readonly Color AccentAmber = Color.FromArgb(245, 158, 11);  // #F59E0B
        public static readonly Color AccentRed = Color.FromArgb(239, 68, 68);     // #EF4444
        public static readonly Color AccentPurple = Color.FromArgb(168, 85, 247); // #A855F7

        public static readonly Color TextPrimary = Color.FromArgb(241, 245, 249); // #F1F5F9
        public static readonly Color TextSecondary = Color.FromArgb(148, 163, 184);// #94A3B8
        public static readonly Color TextMuted = Color.FromArgb(100, 116, 139);   // #64748B

        public static readonly Font DefaultButtonFont = CreateFont(12.5f, FontStyle.Bold);

        public static Font CreateFont(float pixelSize, FontStyle style)
        {
            return new Font("Segoe UI", pixelSize, style, GraphicsUnit.Pixel);
        }

        public static Font CreateMonoFont(float pixelSize, FontStyle style)
        {
            return new Font("Consolas", pixelSize, style, GraphicsUnit.Pixel);
        }

        public static GraphicsPath CreateRoundedRect(Rectangle rect, int radius)
        {
            GraphicsPath path = new GraphicsPath();
            int r = Math.Max(1, Math.Min(radius, Math.Min(rect.Width / 2, rect.Height / 2)));
            int d = r * 2;
            path.AddArc(rect.X, rect.Y, d, d, 180, 90);
            path.AddArc(rect.Right - d, rect.Y, d, d, 270, 90);
            path.AddArc(rect.Right - d, rect.Bottom - d, d, d, 0, 90);
            path.AddArc(rect.X, rect.Bottom - d, d, d, 90, 90);
            path.CloseFigure();
            return path;
        }

        public static void FillRoundedRect(Graphics g, Brush brush, Rectangle rect, int radius)
        {
            using (GraphicsPath path = CreateRoundedRect(rect, radius))
            {
                g.FillPath(brush, path);
            }
        }

        public static void DrawRoundedRect(Graphics g, Pen pen, Rectangle rect, int radius)
        {
            using (GraphicsPath path = CreateRoundedRect(rect, radius))
            {
                g.DrawPath(pen, path);
            }
        }

        public static void DrawCenteredPillText(Graphics g, string text, Font font, Rectangle pillRect, Color color)
        {
            DrawCenteredPillText(g, text, font, pillRect, color, TextFormatFlags.Default);
        }

        public static void DrawCenteredPillText(Graphics g, string text, Font font, Rectangle pillRect, Color color, TextFormatFlags extraFlags)
        {
            TextFormatFlags flags = TextFormatFlags.HorizontalCenter | TextFormatFlags.VerticalCenter |
                                    TextFormatFlags.SingleLine | TextFormatFlags.NoPrefix |
                                    TextFormatFlags.NoPadding | extraFlags;
            TextRenderer.DrawText(g, text ?? string.Empty, font, pillRect, color, flags);
        }

        public static Color BlendColor(Color from, Color to, float amount)
        {
            float t = amount;
            if (t < 0.0f) t = 0.0f;
            if (t > 1.0f) t = 1.0f;
            int r = (int)Math.Round(from.R + ((to.R - from.R) * t));
            int g = (int)Math.Round(from.G + ((to.G - from.G) * t));
            int b = (int)Math.Round(from.B + ((to.B - from.B) * t));
            return Color.FromArgb(255, Math.Max(0, Math.Min(255, r)), Math.Max(0, Math.Min(255, g)), Math.Max(0, Math.Min(255, b)));
        }

        public static Color GetStateAccentColor(TrayHealthState state)
        {
            switch (state)
            {
                case TrayHealthState.ActiveStable: return AccentGreen;
                case TrayHealthState.Running: return AccentCyan;
                case TrayHealthState.PausedAtStock: return AccentAmber;
                case TrayHealthState.WarningCrashHold: return AccentRed;
                case TrayHealthState.Aborted: return AccentRed;
                case TrayHealthState.CpuChanged: return AccentAmber;
                default: return AccentCyan;
            }
        }

        /// <summary>
        /// Draws the sleek Undervolty vector bolt icon onto a bitmap.
        /// </summary>
        public static Bitmap RenderBoltBitmap(int size, Color accentColor, bool showBadgeDot)
        {
            Bitmap bmp = new Bitmap(size, size, PixelFormat.Format32bppArgb);
            using (Graphics g = Graphics.FromImage(bmp))
            {
                g.SmoothingMode = SmoothingMode.AntiAlias;
                g.PixelOffsetMode = PixelOffsetMode.HighQuality;
                g.Clear(Color.Transparent);

                int pad = Math.Max(1, size / 16);
                Rectangle bgRect = new Rectangle(pad, pad, size - pad * 2 - 1, size - pad * 2 - 1);
                int radius = Math.Max(3, size / 4);

                using (LinearGradientBrush bgBrush = new LinearGradientBrush(
                    bgRect,
                    Color.FromArgb(20, 30, 48),
                    Color.FromArgb(11, 15, 23),
                    LinearGradientMode.ForwardDiagonal))
                {
                    FillRoundedRect(g, bgBrush, bgRect, radius);
                }

                float borderWidth = size >= 32 ? Math.Max(1.5f, size / 24.0f) : 1.0f;
                using (Pen borderPen = new Pen(Color.FromArgb(190, accentColor), borderWidth))
                {
                    DrawRoundedRect(g, borderPen, bgRect, radius);
                }

                // Stylized crisp lightning bolt polygon scaled to [0..1]
                float s = size;
                PointF[] bolt = new PointF[]
                {
                    new PointF(s * 0.57f, s * 0.14f),
                    new PointF(s * 0.27f, s * 0.54f),
                    new PointF(s * 0.49f, s * 0.54f),
                    new PointF(s * 0.42f, s * 0.86f),
                    new PointF(s * 0.74f, s * 0.44f),
                    new PointF(s * 0.52f, s * 0.44f)
                };

                using (LinearGradientBrush boltBrush = new LinearGradientBrush(
                    new PointF(0, s * 0.14f),
                    new PointF(0, s * 0.86f),
                    Color.White,
                    accentColor))
                {
                    g.FillPolygon(boltBrush, bolt);
                }

                if (showBadgeDot && size >= 16)
                {
                    int dotSize = Math.Max(5, size / 4);
                    Rectangle dotRect = new Rectangle(size - dotSize - 1, size - dotSize - 1, dotSize, dotSize);
                    using (SolidBrush ring = new SolidBrush(BgCanvas))
                    using (SolidBrush dot = new SolidBrush(accentColor))
                    {
                        g.FillEllipse(ring, dotRect.X - 1, dotRect.Y - 1, dotRect.Width + 2, dotRect.Height + 2);
                        g.FillEllipse(dot, dotRect);
                    }
                }
            }
            return bmp;
        }

        /// <summary>
        /// Creates a managed Icon safely by cloning from GetHicon and immediately freeing the raw HICON via DestroyIcon.
        /// Caller owns and must dispose the returned Icon.
        /// </summary>
        public static Icon CreateBoltIcon(int size, Color accentColor, bool showBadgeDot)
        {
            using (Bitmap bmp = RenderBoltBitmap(size, accentColor, showBadgeDot))
            {
                IntPtr hIcon = bmp.GetHicon();
                try
                {
                    using (Icon temp = Icon.FromHandle(hIcon))
                    {
                        return (Icon)temp.Clone();
                    }
                }
                finally
                {
                    NativeMethods.DestroyIcon(hIcon);
                }
            }
        }

        /// <summary>
        /// Writes a crisp multi-size PNG-encoded Windows .ico file (16, 24, 32, 48, 256).
        /// </summary>
        public static void SaveMultiSizeIco(string outputPath, Color accentColor)
        {
            int[] sizes = new int[] { 16, 24, 32, 48, 256 };
            byte[][] pngData = new byte[sizes.Length][];

            for (int i = 0; i < sizes.Length; i++)
            {
                using (Bitmap bmp = RenderBoltBitmap(sizes[i], accentColor, false))
                using (MemoryStream ms = new MemoryStream())
                {
                    bmp.Save(ms, ImageFormat.Png);
                    pngData[i] = ms.ToArray();
                }
            }

            string dir = Path.GetDirectoryName(outputPath);
            if (!string.IsNullOrEmpty(dir) && !Directory.Exists(dir))
            {
                Directory.CreateDirectory(dir);
            }

            using (FileStream fs = new FileStream(outputPath, FileMode.Create, FileAccess.Write, FileShare.None))
            using (BinaryWriter bw = new BinaryWriter(fs))
            {
                bw.Write((ushort)0); // Reserved
                bw.Write((ushort)1); // Icon type
                bw.Write((ushort)sizes.Length);

                int offset = 6 + (16 * sizes.Length);
                for (int i = 0; i < sizes.Length; i++)
                {
                    byte dim = sizes[i] >= 256 ? (byte)0 : (byte)sizes[i];
                    bw.Write(dim);              // Width
                    bw.Write(dim);              // Height
                    bw.Write((byte)0);          // Colors
                    bw.Write((byte)0);          // Reserved
                    bw.Write((ushort)1);        // Planes
                    bw.Write((ushort)32);       // BPP
                    bw.Write((uint)pngData[i].Length);
                    bw.Write((uint)offset);
                    offset += pngData[i].Length;
                }

                for (int i = 0; i < sizes.Length; i++)
                {
                    bw.Write(pngData[i]);
                }
            }
        }
    }

    public sealed class UndervoltyDarkColorTable : ProfessionalColorTable
    {
        public override Color MenuBorder { get { return DarkTheme.BorderBright; } }
        public override Color MenuItemBorder { get { return Color.FromArgb(60, DarkTheme.AccentCyan); } }
        public override Color MenuItemSelected { get { return DarkTheme.BgCardHover; } }
        public override Color MenuItemSelectedGradientBegin { get { return DarkTheme.BgCardHover; } }
        public override Color MenuItemSelectedGradientEnd { get { return DarkTheme.BgCardHover; } }
        public override Color MenuItemPressedGradientBegin { get { return DarkTheme.BgElevated; } }
        public override Color MenuItemPressedGradientEnd { get { return DarkTheme.BgElevated; } }
        public override Color ToolStripDropDownBackground { get { return DarkTheme.BgCard; } }
        public override Color ImageMarginGradientBegin { get { return DarkTheme.BgCard; } }
        public override Color ImageMarginGradientMiddle { get { return DarkTheme.BgCard; } }
        public override Color ImageMarginGradientEnd { get { return DarkTheme.BgCard; } }
        public override Color SeparatorDark { get { return DarkTheme.Border; } }
        public override Color SeparatorLight { get { return DarkTheme.BgCard; } }
        public override Color CheckBackground { get { return Color.FromArgb(40, DarkTheme.AccentCyan); } }
        public override Color CheckSelectedBackground { get { return Color.FromArgb(64, DarkTheme.AccentCyan); } }
    }

    public sealed class UndervoltyDarkMenuRenderer : ToolStripProfessionalRenderer
    {
        public UndervoltyDarkMenuRenderer()
            : base(new UndervoltyDarkColorTable())
        {
            RoundedEdges = false;
        }

        protected override void OnRenderToolStripBackground(ToolStripRenderEventArgs e)
        {
            using (SolidBrush b = new SolidBrush(DarkTheme.BgCard))
            {
                e.Graphics.FillRectangle(b, e.AffectedBounds);
            }
        }

        protected override void OnRenderToolStripBorder(ToolStripRenderEventArgs e)
        {
            Rectangle r = new Rectangle(0, 0, e.AffectedBounds.Width - 1, e.AffectedBounds.Height - 1);
            using (Pen p = new Pen(DarkTheme.BorderBright, 1))
            {
                e.Graphics.DrawRectangle(p, r);
            }
        }

        protected override void OnRenderMenuItemBackground(ToolStripItemRenderEventArgs e)
        {
            Rectangle r = new Rectangle(4, 1, e.Item.Width - 8, e.Item.Height - 2);
            if (e.Item.Selected && e.Item.Enabled)
            {
                using (SolidBrush b = new SolidBrush(DarkTheme.BgCardHover))
                {
                    DarkTheme.FillRoundedRect(e.Graphics, b, r, 5);
                }
            }
        }

        protected override void OnRenderItemText(ToolStripItemTextRenderEventArgs e)
        {
            if (!e.Item.Enabled)
            {
                e.TextColor = DarkTheme.TextMuted;
            }
            else if (e.Item.ForeColor != Color.Empty && e.Item.ForeColor != SystemColors.ControlText)
            {
                e.TextColor = e.Item.ForeColor;
            }
            else
            {
                e.TextColor = DarkTheme.TextPrimary;
            }
            base.OnRenderItemText(e);
        }

        protected override void OnRenderSeparator(ToolStripSeparatorRenderEventArgs e)
        {
            int y = e.Item.Height / 2;
            using (Pen p = new Pen(DarkTheme.Border, 1))
            {
                e.Graphics.DrawLine(p, 10, y, e.Item.Width - 10, y);
            }
        }

        protected override void OnRenderArrow(ToolStripArrowRenderEventArgs e)
        {
            e.ArrowColor = e.Item.Enabled ? DarkTheme.TextSecondary : DarkTheme.TextMuted;
            base.OnRenderArrow(e);
        }

        protected override void OnRenderItemCheck(ToolStripItemImageRenderEventArgs e)
        {
            Rectangle r = new Rectangle(e.ImageRectangle.X + 2, e.ImageRectangle.Y + 2, e.ImageRectangle.Width - 4, e.ImageRectangle.Height - 4);
            e.Graphics.SmoothingMode = SmoothingMode.AntiAlias;
            using (SolidBrush bg = new SolidBrush(Color.FromArgb(35, DarkTheme.AccentCyan)))
            using (Pen checkPen = new Pen(DarkTheme.AccentCyan, 2.0f))
            {
                DarkTheme.FillRoundedRect(e.Graphics, bg, r, 4);
                e.Graphics.DrawLines(checkPen, new Point[]
                {
                    new Point(r.X + 3, r.Y + r.Height / 2),
                    new Point(r.X + r.Width / 2 - 1, r.Bottom - 4),
                    new Point(r.Right - 3, r.Y + 4)
                });
            }
        }
    }

    public class DoubleBufferedPanel : Panel
    {
        internal int PaintCount { get; private set; }
        internal Rectangle PaintedClipUnion { get; private set; }

        public DoubleBufferedPanel()
        {
            DoubleBuffered = true;
            SetStyle(ControlStyles.AllPaintingInWmPaint | ControlStyles.OptimizedDoubleBuffer | ControlStyles.UserPaint | ControlStyles.ResizeRedraw, true);
            BackColor = DarkTheme.BgCanvas;
        }

        internal void ResetPaintTracking()
        {
            PaintCount = 0;
            PaintedClipUnion = Rectangle.Empty;
        }

        protected override void OnPaint(PaintEventArgs e)
        {
            PaintCount++;
            PaintedClipUnion = PaintedClipUnion.IsEmpty
                ? e.ClipRectangle
                : Rectangle.Union(PaintedClipUnion, e.ClipRectangle);
            base.OnPaint(e);
        }

        protected override void OnLocationChanged(EventArgs e)
        {
            base.OnLocationChanged(e);
            if (IsHandleCreated)
            {
                Invalidate(true);
                if (Parent != null && Parent.IsHandleCreated)
                {
                    Parent.Invalidate(false);
                }
                NativeMethods.ForceRedrawTree(Handle, false);
            }
        }
    }

    public sealed class PillButton : Control
    {
        private bool _hovered;
        private bool _pressed;
        private bool _selected;
        private Color _accentColor;
        private bool _isPrimary;
        private bool _isMutedGated;
        private bool _isConfirmedLocked;
        private bool _showToggleSwitch;
        private int _cornerRadius;
        private string _transientText;
        private Color _transientAccent;
        private bool _hasTransient;
        private DateTime _transientUntilUtc;
        private int _pulseTicksRemaining;
        private System.Windows.Forms.Timer _effectTimer;

        public bool Selected
        {
            get { return _selected; }
            set { if (_selected != value) { _selected = value; Invalidate(); } }
        }

        public Color AccentColor
        {
            get { return _accentColor; }
            set { _accentColor = value; Invalidate(); }
        }

        public bool IsPrimary
        {
            get { return _isPrimary; }
            set { _isPrimary = value; Invalidate(); }
        }

        public bool IsMutedGated
        {
            get { return _isMutedGated; }
            set { if (_isMutedGated != value) { _isMutedGated = value; Invalidate(); } }
        }

        public bool IsConfirmedLocked
        {
            get { return _isConfirmedLocked; }
            set
            {
                if (_isConfirmedLocked != value)
                {
                    _isConfirmedLocked = value;
                    if (_isConfirmedLocked)
                    {
                        _hovered = false;
                        _pressed = false;
                    }
                    Cursor = (Enabled && !_isConfirmedLocked) ? Cursors.Hand : Cursors.Default;
                    Invalidate();
                }
            }
        }

        public bool ShowToggleSwitch
        {
            get { return _showToggleSwitch; }
            set { if (_showToggleSwitch != value) { _showToggleSwitch = value; Invalidate(); } }
        }

        public int CornerRadius
        {
            get { return _cornerRadius; }
            set { _cornerRadius = value; Invalidate(); }
        }

        public bool IsHovered
        {
            get { return _hovered; }
        }

        public bool IsPressed
        {
            get { return _pressed; }
        }

        public PillButton()
        {
            DoubleBuffered = true;
            SetStyle(ControlStyles.AllPaintingInWmPaint | ControlStyles.OptimizedDoubleBuffer | ControlStyles.UserPaint | ControlStyles.ResizeRedraw | ControlStyles.SupportsTransparentBackColor, true);
            Cursor = Cursors.Hand;
            _accentColor = DarkTheme.AccentCyan;
            _cornerRadius = 7;
            BackColor = Color.Transparent;
            ForeColor = DarkTheme.TextPrimary;
            Font = DarkTheme.DefaultButtonFont;
        }

        public void SimulateMouseStateForTest(bool hovered, bool pressed)
        {
            _hovered = hovered;
            _pressed = pressed;
            Invalidate();
        }

        public void ShowTransientFeedback(string text, Color accent, int durationMs)
        {
            _transientText = text;
            _transientAccent = accent;
            _hasTransient = true;
            _transientUntilUtc = DateTime.UtcNow.AddMilliseconds(Math.Max(150, durationMs));
            EnsureEffectTimerRunning();
            Invalidate();
        }

        public void ClearTransientFeedback()
        {
            _hasTransient = false;
            _transientText = null;
            _pulseTicksRemaining = 0;
            StopAndDisposeEffectTimer();
            Invalidate();
        }

        public void PulseAttention()
        {
            _pulseTicksRemaining = 4;
            EnsureEffectTimerRunning();
            Invalidate();
        }

        private void EnsureEffectTimerRunning()
        {
            if (IsDisposed) return;
            if (_effectTimer == null)
            {
                _effectTimer = new System.Windows.Forms.Timer();
                _effectTimer.Tick += OnEffectTimerTick;
            }
            int intervalMs;
            if (_pulseTicksRemaining > 0)
            {
                intervalMs = 115;
            }
            else if (_hasTransient)
            {
                int remaining = (int)Math.Ceiling((_transientUntilUtc - DateTime.UtcNow).TotalMilliseconds);
                intervalMs = Math.Max(120, Math.Min(10000, remaining));
            }
            else
            {
                StopAndDisposeEffectTimer();
                return;
            }
            _effectTimer.Stop();
            _effectTimer.Interval = intervalMs;
            _effectTimer.Start();
        }

        private void OnEffectTimerTick(object sender, EventArgs e)
        {
            if (_pulseTicksRemaining > 0)
            {
                _pulseTicksRemaining--;
            }
            if (_hasTransient && DateTime.UtcNow >= _transientUntilUtc)
            {
                _hasTransient = false;
                _transientText = null;
            }
            if (_pulseTicksRemaining <= 0 && !_hasTransient)
            {
                StopAndDisposeEffectTimer();
            }
            else if (_pulseTicksRemaining <= 0 && _hasTransient && _effectTimer != null)
            {
                int remaining = (int)Math.Ceiling((_transientUntilUtc - DateTime.UtcNow).TotalMilliseconds);
                if (remaining <= 20)
                {
                    _hasTransient = false;
                    _transientText = null;
                    StopAndDisposeEffectTimer();
                }
                else
                {
                    _effectTimer.Interval = Math.Max(100, Math.Min(10000, remaining));
                }
            }
            Invalidate();
        }

        private void StopAndDisposeEffectTimer()
        {
            if (_effectTimer != null)
            {
                _effectTimer.Stop();
                _effectTimer.Tick -= OnEffectTimerTick;
                _effectTimer.Dispose();
                _effectTimer = null;
            }
        }

        protected override void OnEnabledChanged(EventArgs e)
        {
            Cursor = (Enabled && !_isConfirmedLocked) ? Cursors.Hand : Cursors.Default;
            if (!Enabled)
            {
                _hovered = false;
                _pressed = false;
            }
            Invalidate();
            base.OnEnabledChanged(e);
        }

        protected override void OnClick(EventArgs e)
        {
            if (_isConfirmedLocked)
            {
                return;
            }
            base.OnClick(e);
        }

        protected override void OnMouseEnter(EventArgs e)
        {
            if (Enabled && !_isConfirmedLocked)
            {
                _hovered = true;
                Invalidate();
            }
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
            if (Enabled && !_isConfirmedLocked && e.Button == MouseButtons.Left)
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

            Color effAccent = _hasTransient ? _transientAccent : _accentColor;
            string drawText = (_hasTransient && !string.IsNullOrEmpty(_transientText)) ? _transientText : Text;
            bool pulseOn = Enabled && !_isConfirmedLocked && (_pulseTicksRemaining % 2 == 1);
            int pressOffsetY = (Enabled && !_isConfirmedLocked && _pressed) ? 1 : 0;

            Rectangle r = new Rectangle(1, 1 + pressOffsetY, Math.Max(4, Width - 3), Math.Max(4, Height - 4));

            if (_showToggleSwitch && !_hasTransient)
            {
                Color swFill = !Enabled
                    ? Color.FromArgb(16, 22, 33)
                    : (_pressed ? DarkTheme.BgElevated : (_hovered ? DarkTheme.BgCardHover : DarkTheme.BgCard));
                Color swBorder = !Enabled
                    ? DarkTheme.Border
                    : (_hovered ? Color.FromArgb(170, effAccent) : DarkTheme.BorderBright);

                using (SolidBrush fbSw = new SolidBrush(swFill))
                using (Pen bpSw = new Pen(swBorder, 1.0f))
                {
                    DarkTheme.FillRoundedRect(g, fbSw, r, _cornerRadius);
                    DarkTheme.DrawRoundedRect(g, bpSw, r, _cornerRadius);
                }

                TextRenderer.DrawText(
                    g,
                    drawText ?? string.Empty,
                    Font,
                    new Rectangle(r.X + 14, r.Y, Math.Max(40, r.Width - 68), r.Height),
                    Enabled ? DarkTheme.TextPrimary : DarkTheme.TextMuted,
                    TextFormatFlags.Left | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.EndEllipsis | TextFormatFlags.NoPrefix);

                Rectangle track = new Rectangle(r.Right - 50, r.Y + (r.Height - 20) / 2, 38, 20);
                Color trackFill = !Enabled
                    ? DarkTheme.BgInput
                    : (_selected ? DarkTheme.AccentGreen : Color.FromArgb(30, 41, 59));
                Color trackBorder = !Enabled
                    ? DarkTheme.Border
                    : (_selected ? DarkTheme.AccentGreen : DarkTheme.BorderBright);
                using (SolidBrush tb = new SolidBrush(trackFill))
                using (Pen tp = new Pen(trackBorder, 1.0f))
                {
                    DarkTheme.FillRoundedRect(g, tb, track, 10);
                    DarkTheme.DrawRoundedRect(g, tp, track, 10);
                }

                Rectangle thumb = _selected
                    ? new Rectangle(track.Right - 17, track.Y + 3, 14, 14)
                    : new Rectangle(track.X + 3, track.Y + 3, 14, 14);
                Color thumbCol = _selected
                    ? Color.White
                    : (Enabled ? DarkTheme.TextSecondary : DarkTheme.TextMuted);
                using (SolidBrush thb = new SolidBrush(thumbCol))
                {
                    g.FillEllipse(thb, thumb);
                }
                return;
            }

            Color fill;
            Color border;
            Color textCol;
            float penWidth = 1.0f;

            if (!Enabled)
            {
                fill = Color.FromArgb(16, 22, 33);
                border = DarkTheme.Border;
                textCol = DarkTheme.TextMuted;
            }
            else if (_hasTransient)
            {
                fill = Color.FromArgb(62, effAccent);
                border = DarkTheme.BlendColor(effAccent, Color.White, 0.25f);
                textCol = Color.White;
                penWidth = 1.6f;
            }
            else if (_isConfirmedLocked)
            {
                fill = Color.FromArgb(16, 38, 29);
                border = Color.FromArgb(105, DarkTheme.AccentGreen);
                textCol = DarkTheme.AccentGreen;
                penWidth = 1.0f;
            }
            else if (_isMutedGated)
            {
                if (_hovered || _pressed)
                {
                    fill = Color.FromArgb(30, 26, 20);
                    border = Color.FromArgb(155, DarkTheme.AccentAmber);
                    textCol = DarkTheme.TextSecondary;
                    penWidth = 1.2f;
                }
                else
                {
                    fill = Color.FromArgb(16, 22, 33);
                    border = DarkTheme.BorderBright;
                    textCol = DarkTheme.TextMuted;
                    penWidth = 1.0f;
                }
            }
            else if (_isPrimary)
            {
                if (_pressed)
                {
                    fill = DarkTheme.BlendColor(effAccent, Color.Black, 0.22f);
                    border = effAccent;
                    penWidth = 1.2f;
                }
                else if (_hovered)
                {
                    fill = DarkTheme.BlendColor(effAccent, Color.White, 0.20f);
                    border = DarkTheme.BlendColor(effAccent, Color.White, 0.48f);
                    penWidth = 1.5f;
                }
                else
                {
                    fill = effAccent;
                    border = DarkTheme.BlendColor(effAccent, Color.White, 0.14f);
                    penWidth = 1.0f;
                }
                textCol = DarkTheme.BgCanvas;
            }
            else if (_selected)
            {
                if (_pressed)
                {
                    fill = Color.FromArgb(116, effAccent);
                    border = DarkTheme.BlendColor(effAccent, Color.White, 0.45f);
                    penWidth = 1.8f;
                }
                else if (_hovered)
                {
                    fill = Color.FromArgb(78, effAccent);
                    border = DarkTheme.BlendColor(effAccent, Color.White, 0.30f);
                    penWidth = 1.7f;
                }
                else
                {
                    fill = Color.FromArgb(44, effAccent);
                    border = effAccent;
                    penWidth = 1.5f;
                }
                textCol = Color.White;
            }
            else
            {
                if (_pressed)
                {
                    fill = Color.FromArgb(58, effAccent);
                    border = effAccent;
                    penWidth = 1.5f;
                    textCol = Color.White;
                }
                else if (_hovered)
                {
                    fill = DarkTheme.BlendColor(DarkTheme.BgCardHover, effAccent, 0.16f);
                    border = Color.FromArgb(215, effAccent);
                    penWidth = 1.4f;
                    textCol = Color.White;
                }
                else
                {
                    fill = DarkTheme.BgCard;
                    border = DarkTheme.BorderBright;
                    penWidth = 1.0f;
                    textCol = ForeColor;
                }
            }

            if (pulseOn)
            {
                border = Color.White;
                penWidth = 2.0f;
            }

            if (Enabled && !_isMutedGated && !_isConfirmedLocked && !_pressed && (_hovered || pulseOn))
            {
                Rectangle haloRect = new Rectangle(0, 0, Math.Max(4, Width - 1), Math.Max(4, Height - 2));
                using (Pen halo = new Pen(Color.FromArgb(_isPrimary ? 60 : 38, effAccent), 1.0f))
                {
                    DarkTheme.DrawRoundedRect(g, halo, haloRect, _cornerRadius + 1);
                }
            }

            using (SolidBrush fb = new SolidBrush(fill))
            using (Pen bp = new Pen(border, penWidth))
            {
                DarkTheme.FillRoundedRect(g, fb, r, _cornerRadius);
                DarkTheme.DrawRoundedRect(g, bp, r, _cornerRadius);
            }

            DarkTheme.DrawCenteredPillText(g, drawText, Font, r, textCol, TextFormatFlags.EndEllipsis);
        }

        protected override void Dispose(bool disposing)
        {
            if (disposing)
            {
                StopAndDisposeEffectTimer();
            }
            base.Dispose(disposing);
        }
    }
}
