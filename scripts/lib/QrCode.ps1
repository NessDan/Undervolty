#Requires -Version 7.0
Set-StrictMode -Version Latest

if (-not ('Undervolty.QrEncoder' -as [type])) {
    Add-Type -TypeDefinition @"
using System;
using System.Collections.Generic;
using System.Text;

namespace Undervolty {
    public static class QrEncoder {
        // Single-block ISO/IEC 18004 Byte-mode specs: (version, dataCodewords, eccCodewords, eccFormatBits, alignCenter)
        // eccFormatBits: M = 0 (00), L = 1 (01)
        private static readonly int[][] Specs = new int[][] {
            new[] { 1, 16, 10, 0,  0 }, // V1-M (21x21, max 14 bytes)
            new[] { 2, 28, 16, 0, 18 }, // V2-M (25x25, max 26 bytes)
            new[] { 3, 44, 26, 0, 22 }, // V3-M (29x29, max 42 bytes)
            new[] { 4, 80, 20, 1, 26 }, // V4-L (33x33, max 78 bytes)
            new[] { 5, 108, 26, 1, 30 } // V5-L (37x37, max 106 bytes)
        };

        private static byte GfMul(int x, int y) {
            int r = 0;
            for (int i = 7; i >= 0; i--) {
                r = (r << 1) ^ ((r >> 7) * 0x11D);
                if (((y >> i) & 1) != 0) r ^= x;
            }
            return (byte)r;
        }

        private static byte[] ComputeRsEcc(byte[] data, int eccLen) {
            byte[] gen = new byte[eccLen];
            gen[eccLen - 1] = 1;
            int root = 1;
            for (int i = 0; i < eccLen; i++) {
                for (int j = 0; j < eccLen; j++) {
                    gen[j] = GfMul(gen[j], root);
                    if (j + 1 < eccLen) gen[j] ^= gen[j + 1];
                }
                root = GfMul(root, 2);
            }

            byte[] rem = new byte[eccLen];
            foreach (byte b in data) {
                byte factor = (byte)(b ^ rem[0]);
                Array.Copy(rem, 1, rem, 0, eccLen - 1);
                rem[eccLen - 1] = 0;
                for (int j = 0; j < eccLen; j++) {
                    rem[j] ^= GfMul(gen[j], factor);
                }
            }
            return rem;
        }

        private static void AppendBits(List<bool> bits, int val, int len) {
            for (int i = len - 1; i >= 0; i--) {
                bits.Add(((val >> i) & 1) != 0);
            }
        }

        private static void SetFunc(bool[,] mod, bool[,] isFunc, int r, int c, bool dark) {
            mod[r, c] = dark;
            isFunc[r, c] = true;
        }

        private static void DrawFinder(bool[,] mod, bool[,] isFunc, int n, int r0, int c0) {
            for (int dr = -1; dr <= 7; dr++) {
                for (int dc = -1; dc <= 7; dc++) {
                    int r = r0 + dr, c = c0 + dc;
                    if (r < 0 || r >= n || c < 0 || c >= n) continue;
                    int dist = Math.Max(Math.Abs(dr - 3), Math.Abs(dc - 3));
                    bool dark = (dist != 2 && dist != 4);
                    SetFunc(mod, isFunc, r, c, dark);
                }
            }
        }

        private static void DrawAlignment(bool[,] mod, bool[,] isFunc, int cr, int cc) {
            for (int dr = -2; dr <= 2; dr++) {
                for (int dc = -2; dc <= 2; dc++) {
                    int dist = Math.Max(Math.Abs(dr), Math.Abs(dc));
                    SetFunc(mod, isFunc, cr + dr, cc + dc, dist != 1);
                }
            }
        }

        private static void DrawFormat(bool[,] mod, bool[,] isFunc, int n, int eccFmtBits, int mask) {
            int data = (eccFmtBits << 3) | mask;
            int rem = data;
            for (int i = 0; i < 10; i++) {
                rem = (rem << 1) ^ ((rem >> 9) * 0x537);
            }
            int bits = ((data << 10) | rem) ^ 0x5412;

            // Around top-left finder
            for (int i = 0; i <= 5; i++) SetFunc(mod, isFunc, i, 8, ((bits >> i) & 1) != 0);
            SetFunc(mod, isFunc, 7, 8, ((bits >> 6) & 1) != 0);
            SetFunc(mod, isFunc, 8, 8, ((bits >> 7) & 1) != 0);
            SetFunc(mod, isFunc, 8, 7, ((bits >> 8) & 1) != 0);
            for (int i = 9; i < 15; i++) SetFunc(mod, isFunc, 8, 14 - i, ((bits >> i) & 1) != 0);

            // Top-right & bottom-left split copy
            for (int i = 0; i < 8; i++) SetFunc(mod, isFunc, 8, n - 1 - i, ((bits >> i) & 1) != 0);
            for (int i = 8; i < 15; i++) SetFunc(mod, isFunc, n - 15 + i, 8, ((bits >> i) & 1) != 0);
            // Fixed dark module
            SetFunc(mod, isFunc, n - 8, 8, true);
        }

        private static bool MaskBit(int mask, int r, int c) {
            switch (mask) {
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

        private static int PenaltyScore(bool[,] mod, int n) {
            int score = 0;
            // Rule 1: adjacent runs >= 5
            for (int r = 0; r < n; r++) {
                int run = 1;
                for (int c = 1; c < n; c++) {
                    if (mod[r, c] == mod[r, c - 1]) {
                        run++;
                        if (run == 5) score += 3;
                        else if (run > 5) score += 1;
                    } else run = 1;
                }
            }
            for (int c = 0; c < n; c++) {
                int run = 1;
                for (int r = 1; r < n; r++) {
                    if (mod[r, c] == mod[r - 1, c]) {
                        run++;
                        if (run == 5) score += 3;
                        else if (run > 5) score += 1;
                    } else run = 1;
                }
            }
            // Rule 2: 2x2 blocks
            for (int r = 0; r < n - 1; r++) {
                for (int c = 0; c < n - 1; c++) {
                    bool v = mod[r, c];
                    if (v == mod[r, c + 1] && v == mod[r + 1, c] && v == mod[r + 1, c + 1]) score += 3;
                }
            }
            // Rule 4: dark ratio balance
            int dark = 0;
            for (int r = 0; r < n; r++)
                for (int c = 0; c < n; c++)
                    if (mod[r, c]) dark++;
            int k = Math.Abs(dark * 20 - n * n * 10) / (n * n);
            score += k * 10;
            return score;
        }

        public static bool[][] Encode(string text) {
            byte[] payload = Encoding.UTF8.GetBytes(text ?? string.Empty);
            int[] spec = null;
            foreach (var s in Specs) {
                // Byte mode overhead: 4-bit mode + 8-bit length = 12 bits; total <= dataCodewords * 8
                if ((12 + payload.Length * 8) <= s[1] * 8) {
                    spec = s;
                    break;
                }
            }
            if (spec == null) {
                throw new ArgumentException("QR payload too long for Versions 1-5 (" + payload.Length + " bytes).");
            }

            int ver = spec[0];
            int dataCw = spec[1];
            int eccCw = spec[2];
            int eccFmt = spec[3];
            int alignPos = spec[4];
            int n = 17 + 4 * ver;

            // 1. Build data codewords
            var bits = new List<bool>(dataCw * 8);
            AppendBits(bits, 0x4, 4);               // Byte mode
            AppendBits(bits, payload.Length, 8);    // Char count (V1-V9)
            foreach (byte b in payload) AppendBits(bits, b, 8);
            int termLen = Math.Min(4, dataCw * 8 - bits.Count);
            AppendBits(bits, 0, termLen);
            while (bits.Count % 8 != 0) bits.Add(false);

            byte[] dataBytes = new byte[dataCw];
            int byteCount = bits.Count / 8;
            for (int i = 0; i < byteCount; i++) {
                int v = 0;
                for (int b = 0; b < 8; b++) v = (v << 1) | (bits[i * 8 + b] ? 1 : 0);
                dataBytes[i] = (byte)v;
            }
            for (int i = byteCount; i < dataCw; i++) {
                dataBytes[i] = ((i - byteCount) % 2 == 0) ? (byte)0xEC : (byte)0x11;
            }

            // 2. Compute Reed-Solomon ECC codewords & assemble final bitstream
            byte[] eccBytes = ComputeRsEcc(dataBytes, eccCw);
            byte[] allCw = new byte[dataCw + eccCw];
            Array.Copy(dataBytes, 0, allCw, 0, dataCw);
            Array.Copy(eccBytes, 0, allCw, dataCw, eccCw);

            // 3. Draw function patterns
            bool[,] baseMod = new bool[n, n];
            bool[,] isFunc = new bool[n, n];

            // Timing patterns
            for (int i = 0; i < n; i++) {
                SetFunc(baseMod, isFunc, 6, i, (i % 2) == 0);
                SetFunc(baseMod, isFunc, i, 6, (i % 2) == 0);
            }
            // Finders + separators
            DrawFinder(baseMod, isFunc, n, 0, 0);
            DrawFinder(baseMod, isFunc, n, 0, n - 7);
            DrawFinder(baseMod, isFunc, n, n - 7, 0);
            // Alignment pattern (V2..V5 have single alignment at (alignPos, alignPos))
            if (alignPos > 0) {
                DrawAlignment(baseMod, isFunc, alignPos, alignPos);
            }
            // Reserve format areas with dummy pattern
            DrawFormat(baseMod, isFunc, n, eccFmt, 0);

            // 4. Place data + ECC bits in zig-zag order
            int bitIdx = 0;
            int totalBits = allCw.Length * 8;
            for (int right = n - 1; right >= 1; right -= 2) {
                if (right == 6) right = 5;
                for (int vert = 0; vert < n; vert++) {
                    for (int j = 0; j < 2; j++) {
                        int c = right - j;
                        bool upward = (((right + 1) & 2) == 0);
                        int r = upward ? (n - 1 - vert) : vert;
                        if (!isFunc[r, c] && bitIdx < totalBits) {
                            bool bit = ((allCw[bitIdx >> 3] >> (7 - (bitIdx & 7))) & 1) != 0;
                            baseMod[r, c] = bit;
                            bitIdx++;
                        }
                    }
                }
            }

            // 5. Try all 8 masks and pick lowest penalty
            int bestMask = 0;
            int bestPenalty = int.MaxValue;
            bool[,] bestMod = null;

            for (int m = 0; m < 8; m++) {
                bool[,] cand = (bool[,])baseMod.Clone();
                for (int r = 0; r < n; r++) {
                    for (int c = 0; c < n; c++) {
                        if (!isFunc[r, c] && MaskBit(m, r, c)) {
                            cand[r, c] = !cand[r, c];
                        }
                    }
                }
                DrawFormat(cand, isFunc, n, eccFmt, m);
                int pen = PenaltyScore(cand, n);
                if (pen < bestPenalty) {
                    bestPenalty = pen;
                    bestMask = m;
                    bestMod = cand;
                }
            }

            // Convert to jagged bool[][] for clean PowerShell interop
            bool[][] result = new bool[n][];
            for (int r = 0; r < n; r++) {
                result[r] = new bool[n];
                for (int c = 0; c < n; c++) result[r][c] = bestMod[r, c];
            }
            return result;
        }
    }
}
"@ -ErrorAction Stop
}

function Get-QrCodeMatrix {
    param([Parameter(Mandatory)][string]$Text)
    return ,([Undervolty.QrEncoder]::Encode($Text))
}

function Get-TerminalQrCodeLines {
    param(
        [Parameter(Mandatory)][string]$Text,
        [string]$Indent = '  ',
        [int]$QuietZone = 2
    )
    $mat = [Undervolty.QrEncoder]::Encode($Text)
    $n = $mat.Length
    $size = $n + ($QuietZone * 2)

    $esc = [char]27
    # High-contrast Black foreground (30) on Bright White background (107) -> scans instantly on every phone camera!
    $fgBg = "$esc[30;107m"
    $reset = "$esc[0m"

    $upperHalf = [char]0x2580 # ▀
    $lowerHalf = [char]0x2584 # ▄
    $fullBlock = [char]0x2588 # █

    $lines = [System.Collections.Generic.List[string]]::new()
    for ($r = 0; $r -lt $size; $r += 2) {
        $sb = [System.Text.StringBuilder]::new()
        [void]$sb.Append($Indent)
        [void]$sb.Append($fgBg)
        for ($c = 0; $c -lt $size; $c++) {
            $mr1 = $r - $QuietZone
            $mr2 = ($r + 1) - $QuietZone
            $mc  = $c - $QuietZone
            $topDark = ($mr1 -ge 0 -and $mr1 -lt $n -and $mc -ge 0 -and $mc -lt $n -and $mat[$mr1][$mc])
            $botDark = ($mr2 -ge 0 -and $mr2 -lt $n -and $mc -ge 0 -and $mc -lt $n -and $mat[$mr2][$mc])

            if ($topDark -and $botDark) {
                [void]$sb.Append($fullBlock)
            }
            elseif ($topDark -and (-not $botDark)) {
                [void]$sb.Append($upperHalf)
            }
            elseif ((-not $topDark) -and $botDark) {
                [void]$sb.Append($lowerHalf)
            }
            else {
                [void]$sb.Append(' ')
            }
        }
        [void]$sb.Append($reset)
        $lines.Add($sb.ToString())
    }
    return $lines.ToArray()
}

function Write-TerminalQrCode {
    param(
        [Parameter(Mandatory)][string]$Text,
        [string]$Indent = '  ',
        [int]$QuietZone = 2
    )
    try {
        [Console]::OutputEncoding = [System.Text.UTF8Encoding]::new($false)
    } catch {}
    foreach ($ln in (Get-TerminalQrCodeLines -Text $Text -Indent $Indent -QuietZone $QuietZone)) {
        Write-Host $ln
    }
}

function Get-QrCodeSvg {
    param(
        [Parameter(Mandatory)][string]$Text,
        [int]$QuietZone = 2
    )
    $mat = [Undervolty.QrEncoder]::Encode($Text)
    $n = $mat.Length
    $size = $n + ($QuietZone * 2)
    $path = [System.Text.StringBuilder]::new()
    for ($r = 0; $r -lt $n; $r++) {
        $c = 0
        while ($c -lt $n) {
            if ($mat[$r][$c]) {
                $runStart = $c
                while ($c -lt $n -and $mat[$r][$c]) { $c++ }
                $runLen = $c - $runStart
                [void]$path.Append("M$($runStart + $QuietZone),$($r + $QuietZone)h${runLen}v1h-${runLen}z")
            }
            else {
                $c++
            }
        }
    }
    return "<svg xmlns=`"http://www.w3.org/2000/svg`" viewBox=`"0 0 $size $size`" shape-rendering=`"crispEdges`" role=`"img`" aria-label=`"BIOS Cheat Sheet QR Code`"><rect width=`"100%`" height=`"100%`" fill=`"#ffffff`"/><path d=`"$($path.ToString())`" fill=`"#000000`"/></svg>"
}

function Get-BiosCheatSheetQrPayload {
    param(
        [string]$Vendor = 'AM5',
        [Parameter(Mandatory)][int[]]$CoreOffsets,
        $PboPpt = $null,
        [int]$ThermalCapC = 92
    )
    $vTag = if ([string]::IsNullOrWhiteSpace($Vendor)) { 'AM5' } else { ($Vendor -replace '\s+AM5$', '').Trim() }
    $pboTag = if ($null -ne $PboPpt -and [int]$PboPpt -gt 0) { "${PboPpt}W" } else { 'Board' }
    $n = $CoreOffsets.Count
    $fmtOff = { param([int]$v) if ($v -gt 0) { "+$v" } else { "$v" } }

    $text = if ($n -le 8) {
        $vals = ($CoreOffsets | ForEach-Object { & $fmtOff $_ }) -join ','
        "UNDERVOLTY $vTag BIOS | CO C0-$($n - 1): $vals | PBO:$pboTag | Cap:${ThermalCapC}C"
    }
    else {
        $c0 = ($CoreOffsets[0..7] | ForEach-Object { & $fmtOff $_ }) -join ','
        $c1 = ($CoreOffsets[8..($n - 1)] | ForEach-Object { & $fmtOff $_ }) -join ','
        "$vTag CO C0-7:$c0 C8-$($n - 1):$c1 PBO:$pboTag Cap:${ThermalCapC}C"
    }

    # Guarantee payload fits inside QR Versions 1-5 (max 106 UTF-8 bytes)
    if ([System.Text.Encoding]::UTF8.GetByteCount($text) -gt 104) {
        $valsCompact = ($CoreOffsets | ForEach-Object { & $fmtOff $_ }) -join ','
        $text = "$vTag CO:$valsCompact PBO:$pboTag Cap:${ThermalCapC}C"
    }
    if ([System.Text.Encoding]::UTF8.GetByteCount($text) -gt 104) {
        $text = $text.Substring(0, [Math]::Min($text.Length, 104))
    }
    return $text
}

function Get-BiosCheatSheetQrUrl {
    param(
        [string]$Vendor = 'AM5',
        [Parameter(Mandatory)][int[]]$CoreOffsets,
        $PboPpt = $null,
        [int]$ThermalCapC = 92,
        [string]$BaseUrl = 'https://undervolty-api.undervolty.workers.dev/b'
    )
    $vCode = switch -Regex ($Vendor) {
        'ASUS'     { 'A'; break }
        'MSI'      { 'M'; break }
        'Gigabyte' { 'G'; break }
        'ASRock'   { 'R'; break }
        default    { 'X' }
    }
    $n = $CoreOffsets.Count
    $distinct = @($CoreOffsets | Select-Object -Unique)
    $coParam = if ($n -gt 0 -and $distinct.Count -eq 1) {
        "c=$($CoreOffsets[0])x$n"
    } else {
        $hexPairs = ($CoreOffsets | ForEach-Object {
            $clamped = [Math]::Max(-60, [Math]::Min(20, [int]$_))
            ([int]($clamped + 128)).ToString('x2')
        }) -join ''
        "h=$hexPairs"
    }
    $pPart = if ($null -ne $PboPpt -and [int]$PboPpt -gt 0) { "&p=$([int]$PboPpt)" } else { '' }
    $url = "${BaseUrl}?v=${vCode}&t=${ThermalCapC}${pPart}&${coParam}"
    if ([System.Text.Encoding]::UTF8.GetByteCount($url) -le 104) {
        return $url
    }
    return (Get-BiosCheatSheetQrPayload -Vendor $Vendor -CoreOffsets $CoreOffsets -PboPpt $PboPpt -ThermalCapC $ThermalCapC)
}
