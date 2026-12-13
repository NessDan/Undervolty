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
        public DoubleBufferedPanel()
        {
            DoubleBuffered = true;
            SetStyle(ControlStyles.AllPaintingInWmPaint | ControlStyles.OptimizedDoubleBuffer | ControlStyles.UserPaint | ControlStyles.ResizeRedraw, true);
            BackColor = DarkTheme.BgCanvas;
        }
    }

    public sealed class PillButton : Control
    {
        private bool _hovered;
        private bool _pressed;
        private bool _selected;
        private Color _accentColor;
        private bool _isPrimary;
        private int _cornerRadius;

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

        public int CornerRadius
        {
            get { return _cornerRadius; }
            set { _cornerRadius = value; Invalidate(); }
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
            _pressed = false;
            Invalidate();
            base.OnMouseUp(e);
        }

        protected override void OnPaint(PaintEventArgs e)
        {
            Graphics g = e.Graphics;
            g.SmoothingMode = SmoothingMode.AntiAlias;
            g.TextRenderingHint = System.Drawing.Text.TextRenderingHint.ClearTypeGridFit;

            Rectangle r = new Rectangle(1, 1, Width - 3, Height - 3);
            Color fill;
            Color border;
            Color textCol;

            if (!Enabled)
            {
                fill = Color.FromArgb(16, 22, 33);
                border = DarkTheme.Border;
                textCol = DarkTheme.TextMuted;
            }
            else if (_isPrimary)
            {
                fill = _pressed
                    ? Color.FromArgb(220, _accentColor)
                    : (_hovered ? ControlPaint.Light(_accentColor, 0.12f) : _accentColor);
                border = fill;
                textCol = DarkTheme.BgCanvas;
            }
            else if (_selected)
            {
                fill = Color.FromArgb(42, _accentColor);
                border = _accentColor;
                textCol = Color.White;
            }
            else
            {
                fill = _pressed ? DarkTheme.BgElevated : (_hovered ? DarkTheme.BgCardHover : DarkTheme.BgCard);
                border = _hovered ? Color.FromArgb(160, _accentColor) : DarkTheme.BorderBright;
                textCol = ForeColor;
            }

            using (SolidBrush fb = new SolidBrush(fill))
            using (Pen bp = new Pen(border, _selected ? 1.5f : 1.0f))
            {
                DarkTheme.FillRoundedRect(g, fb, r, _cornerRadius);
                DarkTheme.DrawRoundedRect(g, bp, r, _cornerRadius);
            }

            TextRenderer.DrawText(
                g,
                Text,
                Font,
                r,
                textCol,
                TextFormatFlags.HorizontalCenter | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.EndEllipsis | TextFormatFlags.NoPrefix);
        }
    }
}
