using System;
using System.Collections.Generic;
using System.Drawing;
using System.Globalization;
using System.Text;

namespace Undervolty.App
{
    /// <summary>
    /// Zero-dependency ISO/IEC 18004 Byte-Mode ECC-L QR Code encoder (Versions 1-10, up to 271 UTF-8 bytes)
    /// plus BIOS cheat-sheet URL builder matching scripts/lib/QrCode.ps1 and usb-os/app/undervolty_qr.py.
    /// </summary>
    public static class QrMatrix
    {
        // ISO/IEC 18004 Level-L (eccFormatBits = 1, binary 01) specs for Versions 1..10:
        // { version, totalDataCw, eccPerBlock, blocksG1, dataG1, blocksG2, dataG2 }
        private static readonly int[][] LevelLSpecs = new int[][]
        {
            new int[] {  1,  19,  7, 1,  19, 0,  0 }, // V1-L  (21x21, max  17 bytes)
            new int[] {  2,  34, 10, 1,  34, 0,  0 }, // V2-L  (25x25, max  32 bytes)
            new int[] {  3,  55, 15, 1,  55, 0,  0 }, // V3-L  (29x29, max  53 bytes)
            new int[] {  4,  80, 20, 1,  80, 0,  0 }, // V4-L  (33x33, max  78 bytes)
            new int[] {  5, 108, 26, 1, 108, 0,  0 }, // V5-L  (37x37, max 106 bytes)
            new int[] {  6, 136, 18, 2,  68, 0,  0 }, // V6-L  (41x41, max 134 bytes)
            new int[] {  7, 156, 20, 2,  78, 0,  0 }, // V7-L  (45x45, max 154 bytes)
            new int[] {  8, 194, 24, 2,  97, 0,  0 }, // V8-L  (49x49, max 192 bytes)
            new int[] {  9, 232, 30, 2, 116, 0,  0 }, // V9-L  (53x53, max 230 bytes)
            new int[] { 10, 274, 18, 2,  68, 2, 69 }  // V10-L (57x57, max 271 bytes)
        };

        private static readonly int[][] AlignCoords = new int[][]
        {
            new int[0],
            new int[] { 6, 18 },
            new int[] { 6, 22 },
            new int[] { 6, 26 },
            new int[] { 6, 30 },
            new int[] { 6, 34 },
            new int[] { 6, 22, 38 },
            new int[] { 6, 24, 42 },
            new int[] { 6, 26, 46 },
            new int[] { 6, 28, 50 }
        };

        private static byte GfMul(int x, int y)
        {
            int r = 0;
            for (int i = 7; i >= 0; i--)
            {
                r = (r << 1) ^ ((r >> 7) * 0x11D);
                if (((y >> i) & 1) != 0)
                {
                    r ^= x;
                }
            }
            return (byte)r;
        }

        private static byte[] ComputeRsEcc(byte[] data, int offset, int length, int eccLen)
        {
            byte[] gen = new byte[eccLen];
            gen[eccLen - 1] = 1;
            int root = 1;
            for (int i = 0; i < eccLen; i++)
            {
                for (int j = 0; j < eccLen; j++)
                {
                    gen[j] = GfMul(gen[j], root);
                    if (j + 1 < eccLen)
                    {
                        gen[j] ^= gen[j + 1];
                    }
                }
                root = GfMul(root, 2);
            }

            byte[] rem = new byte[eccLen];
            for (int i = 0; i < length; i++)
            {
                byte factor = (byte)(data[offset + i] ^ rem[0]);
                Array.Copy(rem, 1, rem, 0, eccLen - 1);
                rem[eccLen - 1] = 0;
                for (int j = 0; j < eccLen; j++)
                {
                    rem[j] ^= GfMul(gen[j], factor);
                }
            }
            return rem;
        }

        private static void AppendBits(List<bool> bits, int val, int len)
        {
            for (int i = len - 1; i >= 0; i--)
            {
                bits.Add(((val >> i) & 1) != 0);
            }
        }

        private static void SetFunc(bool[,] mod, bool[,] isFunc, int r, int c, bool dark)
        {
            mod[r, c] = dark;
            isFunc[r, c] = true;
        }

        private static void DrawFinder(bool[,] mod, bool[,] isFunc, int n, int r0, int c0)
        {
            for (int dr = -1; dr <= 7; dr++)
            {
                for (int dc = -1; dc <= 7; dc++)
                {
                    int r = r0 + dr;
                    int c = c0 + dc;
                    if (r < 0 || r >= n || c < 0 || c >= n) continue;
                    int dist = Math.Max(Math.Abs(dr - 3), Math.Abs(dc - 3));
                    bool dark = (dist != 2 && dist != 4);
                    SetFunc(mod, isFunc, r, c, dark);
                }
            }
        }

        private static void DrawAlignment(bool[,] mod, bool[,] isFunc, int cr, int cc)
        {
            for (int dr = -2; dr <= 2; dr++)
            {
                for (int dc = -2; dc <= 2; dc++)
                {
                    int dist = Math.Max(Math.Abs(dr), Math.Abs(dc));
                    SetFunc(mod, isFunc, cr + dr, cc + dc, dist != 1);
                }
            }
        }

        private static void DrawVersionBits(bool[,] mod, bool[,] isFunc, int ver, int n)
        {
            if (ver < 7) return;
            int rem = ver;
            for (int i = 0; i < 12; i++)
            {
                rem = (rem << 1) ^ ((rem >> 11) * 0x1F25);
            }
            int bits = (ver << 12) | rem;
            for (int i = 0; i < 18; i++)
            {
                bool bit = ((bits >> i) & 1) != 0;
                int a = n - 11 + (i % 3);
                int b = i / 3;
                SetFunc(mod, isFunc, a, b, bit);
                SetFunc(mod, isFunc, b, a, bit);
            }
        }

        private static void DrawFormat(bool[,] mod, bool[,] isFunc, int n, int eccFmtBits, int mask)
        {
            int data = (eccFmtBits << 3) | mask;
            int rem = data;
            for (int i = 0; i < 10; i++)
            {
                rem = (rem << 1) ^ ((rem >> 9) * 0x537);
            }
            int bits = ((data << 10) | rem) ^ 0x5412;

            for (int i = 0; i <= 5; i++) SetFunc(mod, isFunc, i, 8, ((bits >> i) & 1) != 0);
            SetFunc(mod, isFunc, 7, 8, ((bits >> 6) & 1) != 0);
            SetFunc(mod, isFunc, 8, 8, ((bits >> 7) & 1) != 0);
            SetFunc(mod, isFunc, 8, 7, ((bits >> 8) & 1) != 0);
            for (int i = 9; i < 15; i++) SetFunc(mod, isFunc, 8, 14 - i, ((bits >> i) & 1) != 0);

            for (int i = 0; i < 8; i++) SetFunc(mod, isFunc, 8, n - 1 - i, ((bits >> i) & 1) != 0);
            for (int i = 8; i < 15; i++) SetFunc(mod, isFunc, n - 15 + i, 8, ((bits >> i) & 1) != 0);
            SetFunc(mod, isFunc, n - 8, 8, true);
        }

        private static bool MaskBit(int mask, int r, int c)
        {
            switch (mask)
            {
                case 0: return ((r + c) % 2) == 0;
                case 1: return (r % 2) == 0;
                case 2: return (c % 3) == 0;
                case 3: return ((r + c) % 3) == 0;
                case 4: return (((r / 2) + (c / 3)) % 2) == 0;
                case 5: return (((r * c) % 2) + ((r * c) % 3)) == 0;
                case 6: return ((((r * c) % 2) + ((r * c) % 3)) % 2) == 0;
                case 7: return ((((r + c) % 2) + ((r * c) % 3)) % 2) == 0;
                default: return false;
            }
        }

        private static int PenaltyScore(bool[,] mod, int n)
        {
            int score = 0;
            for (int r = 0; r < n; r++)
            {
                int run = 1;
                for (int c = 1; c < n; c++)
                {
                    if (mod[r, c] == mod[r, c - 1])
                    {
                        run++;
                        if (run == 5) score += 3;
                        else if (run > 5) score += 1;
                    }
                    else
                    {
                        run = 1;
                    }
                }
            }
            for (int c = 0; c < n; c++)
            {
                int run = 1;
                for (int r = 1; r < n; r++)
                {
                    if (mod[r, c] == mod[r - 1, c])
                    {
                        run++;
                        if (run == 5) score += 3;
                        else if (run > 5) score += 1;
                    }
                    else
                    {
                        run = 1;
                    }
                }
            }
            for (int r = 0; r < n - 1; r++)
            {
                for (int c = 0; c < n - 1; c++)
                {
                    bool v = mod[r, c];
                    if (v == mod[r, c + 1] && v == mod[r + 1, c] && v == mod[r + 1, c + 1])
                    {
                        score += 3;
                    }
                }
            }
            int dark = 0;
            for (int r = 0; r < n; r++)
            {
                for (int c = 0; c < n; c++)
                {
                    if (mod[r, c]) dark++;
                }
            }
            int k = Math.Abs(dark * 20 - n * n * 10) / (n * n);
            score += k * 10;
            return score;
        }

        public static bool[,] Encode(string text)
        {
            byte[] payload = Encoding.UTF8.GetBytes(text ?? string.Empty);
            int[] spec = null;
            int specIdx = -1;
            for (int i = 0; i < LevelLSpecs.Length; i++)
            {
                int[] cand = LevelLSpecs[i];
                int ccBitsCand = (cand[0] <= 9) ? 8 : 16;
                if ((4 + ccBitsCand + payload.Length * 8) <= cand[1] * 8)
                {
                    spec = cand;
                    specIdx = i;
                    break;
                }
            }
            if (spec == null)
            {
                throw new ArgumentException(string.Format(
                    CultureInfo.InvariantCulture,
                    "QR payload too long for Versions 1-10 ECC-L ({0} bytes).",
                    payload.Length));
            }

            int ver = spec[0];
            int totalDataCw = spec[1];
            int eccPerBlock = spec[2];
            int b1 = spec[3];
            int d1 = spec[4];
            int b2 = spec[5];
            int d2 = spec[6];
            int ccBits = (ver <= 9) ? 8 : 16;
            int eccFmt = 1; // Level L = 01
            int n = 17 + 4 * ver;

            // 1. Build data codewords
            List<bool> bits = new List<bool>(totalDataCw * 8);
            AppendBits(bits, 0x4, 4);                // Byte mode
            AppendBits(bits, payload.Length, ccBits);
            for (int i = 0; i < payload.Length; i++)
            {
                AppendBits(bits, payload[i], 8);
            }
            int termLen = Math.Min(4, totalDataCw * 8 - bits.Count);
            AppendBits(bits, 0, termLen);
            while (bits.Count % 8 != 0)
            {
                bits.Add(false);
            }

            byte[] dataBytes = new byte[totalDataCw];
            int byteCount = bits.Count / 8;
            for (int i = 0; i < byteCount; i++)
            {
                int v = 0;
                for (int b = 0; b < 8; b++)
                {
                    v = (v << 1) | (bits[i * 8 + b] ? 1 : 0);
                }
                dataBytes[i] = (byte)v;
            }
            for (int i = byteCount; i < totalDataCw; i++)
            {
                dataBytes[i] = ((i - byteCount) % 2 == 0) ? (byte)0xEC : (byte)0x11;
            }

            // 2. Compute RS ECC blocks and interleave (supports 1/2/4-block V1..V10-L)
            int totalBlocks = b1 + b2;
            byte[][] dataBlocks = new byte[totalBlocks][];
            byte[][] eccBlocks = new byte[totalBlocks][];
            int srcPos = 0;
            int blkIdx = 0;
            for (int b = 0; b < b1; b++)
            {
                byte[] blk = new byte[d1];
                Array.Copy(dataBytes, srcPos, blk, 0, d1);
                srcPos += d1;
                dataBlocks[blkIdx] = blk;
                eccBlocks[blkIdx] = ComputeRsEcc(blk, 0, d1, eccPerBlock);
                blkIdx++;
            }
            for (int b = 0; b < b2; b++)
            {
                byte[] blk = new byte[d2];
                Array.Copy(dataBytes, srcPos, blk, 0, d2);
                srcPos += d2;
                dataBlocks[blkIdx] = blk;
                eccBlocks[blkIdx] = ComputeRsEcc(blk, 0, d2, eccPerBlock);
                blkIdx++;
            }

            byte[] allCw = new byte[totalDataCw + (totalBlocks * eccPerBlock)];
            int pos = 0;
            int maxDataLen = Math.Max(d1, d2);
            for (int i = 0; i < maxDataLen; i++)
            {
                for (int b = 0; b < totalBlocks; b++)
                {
                    if (i < dataBlocks[b].Length)
                    {
                        allCw[pos++] = dataBlocks[b][i];
                    }
                }
            }
            for (int i = 0; i < eccPerBlock; i++)
            {
                for (int b = 0; b < totalBlocks; b++)
                {
                    allCw[pos++] = eccBlocks[b][i];
                }
            }

            // 3. Draw function patterns
            bool[,] baseMod = new bool[n, n];
            bool[,] isFunc = new bool[n, n];
            for (int i = 0; i < n; i++)
            {
                SetFunc(baseMod, isFunc, 6, i, (i % 2) == 0);
                SetFunc(baseMod, isFunc, i, 6, (i % 2) == 0);
            }
            DrawFinder(baseMod, isFunc, n, 0, 0);
            DrawFinder(baseMod, isFunc, n, 0, n - 7);
            DrawFinder(baseMod, isFunc, n, n - 7, 0);
            int[] alignPts = AlignCoords[specIdx];
            for (int ai = 0; ai < alignPts.Length; ai++)
            {
                for (int aj = 0; aj < alignPts.Length; aj++)
                {
                    int ar = alignPts[ai];
                    int ac = alignPts[aj];
                    if ((ar == 6 && ac == 6) || (ar == 6 && ac == n - 7) || (ar == n - 7 && ac == 6))
                    {
                        continue;
                    }
                    DrawAlignment(baseMod, isFunc, ar, ac);
                }
            }
            DrawFormat(baseMod, isFunc, n, eccFmt, 0);
            DrawVersionBits(baseMod, isFunc, ver, n);

            // 4. Zig-zag data + ECC placement
            int bitIdx = 0;
            int totalBits = allCw.Length * 8;
            for (int right = n - 1; right >= 1; right -= 2)
            {
                if (right == 6) right = 5;
                for (int vert = 0; vert < n; vert++)
                {
                    for (int j = 0; j < 2; j++)
                    {
                        int c = right - j;
                        bool upward = (((right + 1) & 2) == 0);
                        int r = upward ? (n - 1 - vert) : vert;
                        if (!isFunc[r, c] && bitIdx < totalBits)
                        {
                            bool bit = ((allCw[bitIdx >> 3] >> (7 - (bitIdx & 7))) & 1) != 0;
                            baseMod[r, c] = bit;
                            bitIdx++;
                        }
                    }
                }
            }

            // 5. Evaluate all 8 masks and choose lowest penalty
            int bestPenalty = int.MaxValue;
            bool[,] bestMod = baseMod;
            for (int m = 0; m < 8; m++)
            {
                bool[,] cand = (bool[,])baseMod.Clone();
                for (int r = 0; r < n; r++)
                {
                    for (int c = 0; c < n; c++)
                    {
                        if (!isFunc[r, c] && MaskBit(m, r, c))
                        {
                            cand[r, c] = !cand[r, c];
                        }
                    }
                }
                DrawFormat(cand, isFunc, n, eccFmt, m);
                int pen = PenaltyScore(cand, n);
                if (pen < bestPenalty)
                {
                    bestPenalty = pen;
                    bestMod = cand;
                }
            }

            return bestMod;
        }

        public static string BuildBiosCheatSheetUrl(string vendor, int[] coreOffsets, int? pboPpt, int thermalCapC)
        {
            string baseUrl = "https://undervolty-api.undervolty.workers.dev/b";
            string v = vendor ?? string.Empty;
            string vCode = "X";
            if (v.IndexOf("ASUS", StringComparison.OrdinalIgnoreCase) >= 0) vCode = "A";
            else if (v.IndexOf("MSI", StringComparison.OrdinalIgnoreCase) >= 0) vCode = "M";
            else if (v.IndexOf("Gigabyte", StringComparison.OrdinalIgnoreCase) >= 0) vCode = "G";
            else if (v.IndexOf("ASRock", StringComparison.OrdinalIgnoreCase) >= 0) vCode = "R";

            int n = coreOffsets != null ? coreOffsets.Length : 0;
            bool allSame = n > 0;
            for (int i = 1; i < n; i++)
            {
                if (coreOffsets[i] != coreOffsets[0])
                {
                    allSame = false;
                    break;
                }
            }

            string coParam;
            if (n > 0 && allSame)
            {
                coParam = string.Format(CultureInfo.InvariantCulture, "c={0}x{1}", coreOffsets[0], n);
            }
            else
            {
                StringBuilder hex = new StringBuilder(n * 2);
                for (int i = 0; i < n; i++)
                {
                    int clamped = Math.Max(-60, Math.Min(30, coreOffsets[i]));
                    hex.Append((clamped + 128).ToString("x2", CultureInfo.InvariantCulture));
                }
                coParam = "h=" + hex.ToString();
            }

            string pPart = (pboPpt.HasValue && pboPpt.Value > 0)
                ? string.Format(CultureInfo.InvariantCulture, "&p={0}", pboPpt.Value)
                : string.Empty;

            string url = string.Format(CultureInfo.InvariantCulture, "{0}?v={1}&t={2}{3}&{4}", baseUrl, vCode, thermalCapC, pPart, coParam);
            if (Encoding.UTF8.GetByteCount(url) <= 130)
            {
                return url;
            }
            return BuildBiosCheatSheetFallbackText(vendor, coreOffsets, pboPpt, thermalCapC);
        }

        public static string BuildBiosCheatSheetFallbackText(string vendor, int[] coreOffsets, int? pboPpt, int thermalCapC)
        {
            string vTag = string.IsNullOrEmpty(vendor) ? "AM5" : vendor.Replace(" AM5", string.Empty).Trim();
            string pboTag = (pboPpt.HasValue && pboPpt.Value > 0)
                ? string.Format(CultureInfo.InvariantCulture, "{0}W", pboPpt.Value)
                : "Board";
            StringBuilder vals = new StringBuilder();
            int n = coreOffsets != null ? coreOffsets.Length : 0;
            for (int i = 0; i < n; i++)
            {
                if (i > 0) vals.Append(',');
                vals.Append(StateService.FormatSigned(coreOffsets[i]));
            }
            string text = string.Format(CultureInfo.InvariantCulture, "{0} CO:{1} PBO:{2} Cap:{3}C", vTag, vals.ToString(), pboTag, thermalCapC);
            if (text.Length > 130)
            {
                text = text.Substring(0, 130);
            }
            return text;
        }

        public static void RenderToGraphics(Graphics g, Rectangle bounds, bool[,] matrix, int quietZone)
        {
            if (g == null || matrix == null) return;
            int n = matrix.GetLength(0);
            int total = n + (quietZone * 2);
            int minSide = Math.Min(bounds.Width, bounds.Height);
            int cell = Math.Max(1, minSide / total);
            int drawSize = cell * total;
            int ox = bounds.X + (bounds.Width - drawSize) / 2;
            int oy = bounds.Y + (bounds.Height - drawSize) / 2;

            using (SolidBrush white = new SolidBrush(Color.White))
            using (SolidBrush black = new SolidBrush(Color.FromArgb(11, 15, 23)))
            {
                g.FillRectangle(white, ox, oy, drawSize, drawSize);
                for (int r = 0; r < n; r++)
                {
                    for (int c = 0; c < n; c++)
                    {
                        if (matrix[r, c])
                        {
                            g.FillRectangle(black, ox + (c + quietZone) * cell, oy + (r + quietZone) * cell, cell, cell);
                        }
                    }
                }
            }
        }
    }
}
