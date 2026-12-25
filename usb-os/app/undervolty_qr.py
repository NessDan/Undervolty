#!/usr/bin/env python3
"""Pure-Python ISO/IEC 18004 QR Code encoder (Versions 1-12, Byte mode)
with ANSI Unicode half-block console rendering and SVG output, plus
Undervolty /b?... Phone BIOS Cheat-Sheet URL generator.
"""

from __future__ import annotations

import urllib.parse
from typing import Iterable, List, Optional, Sequence, Tuple

# (version, total_codewords, ecc_per_block, blocks_g1, data_g1, blocks_g2, data_g2, ecc_fmt_bits, align_centers)
# ecc_fmt_bits: L = 1 (01), M = 0 (00)
_QR_SPECS = [
    (1,   26, 10, 1, 16, 0,  0, 0, ()),            # V1-M (max 14B)
    (2,   44, 16, 1, 28, 0,  0, 0, (6, 18)),       # V2-M (max 26B)
    (3,   70, 26, 1, 44, 0,  0, 0, (6, 22)),       # V3-M (max 42B)
    (4,  100, 20, 1, 80, 0,  0, 1, (6, 26)),       # V4-L (max 78B)
    (5,  134, 26, 1, 108, 0, 0, 1, (6, 30)),       # V5-L (max 106B)
    (6,  172, 18, 2, 68, 0,  0, 1, (6, 34)),       # V6-L (max 134B)
    (7,  196, 20, 2, 78, 0,  0, 1, (6, 22, 38)),   # V7-L (max 154B)
    (8,  242, 24, 2, 97, 0,  0, 1, (6, 24, 42)),   # V8-L (max 192B)
    (9,  292, 30, 2, 116, 0,  0, 1, (6, 26, 46)),   # V9-L (max 230B)
    (10, 346, 18, 2,  68, 2, 69, 1, (6, 28, 50)),   # V10-L (max 271B)
    (11, 404, 20, 4,  81, 0,  0, 1, (6, 30, 54)),   # V11-L (max 321B)
    (12, 466, 24, 2,  92, 2, 93, 1, (6, 32, 58)),   # V12-L (max 367B)
]


def _gf_mul(x: int, y: int) -> int:
    r = 0
    for i in range(7, -1, -1):
        r = (r << 1) ^ ((r >> 7) * 0x11D)
        if (y >> i) & 1:
            r ^= x
    return r & 0xFF


def _rs_ecc(data: Sequence[int], ecc_len: int) -> List[int]:
    gen = [0] * ecc_len
    gen[-1] = 1
    root = 1
    for _ in range(ecc_len):
        for j in range(ecc_len):
            gen[j] = _gf_mul(gen[j], root)
            if j + 1 < ecc_len:
                gen[j] ^= gen[j + 1]
        root = _gf_mul(root, 2)

    rem = [0] * ecc_len
    for b in data:
        factor = b ^ rem[0]
        rem = rem[1:] + [0]
        for j in range(ecc_len):
            rem[j] ^= _gf_mul(gen[j], factor)
    return rem


def _append_bits(bits: List[int], val: int, length: int) -> None:
    for i in range(length - 1, -1, -1):
        bits.append((val >> i) & 1)


def _draw_finder(mod: List[List[bool]], func: List[List[bool]], n: int, r0: int, c0: int) -> None:
    for dr in range(-1, 8):
        for dc in range(-1, 8):
            r, c = r0 + dr, c0 + dc
            if 0 <= r < n and 0 <= c < n:
                dist = max(abs(dr - 3), abs(dc - 3))
                mod[r][c] = (dist != 2 and dist != 4)
                func[r][c] = True


def _draw_alignment(mod: List[List[bool]], func: List[List[bool]], cr: int, cc: int) -> None:
    for dr in range(-2, 3):
        for dc in range(-2, 3):
            dist = max(abs(dr), abs(dc))
            mod[cr + dr][cc + dc] = (dist != 1)
            func[cr + dr][cc + dc] = True


def _draw_version_bits(mod: List[List[bool]], func: List[List[bool]], ver: int, n: int) -> None:
    if ver < 7:
        return
    rem = ver
    for _ in range(12):
        rem = (rem << 1) ^ ((rem >> 11) * 0x1F25)
    bits = (ver << 12) | rem
    for i in range(18):
        bit = bool((bits >> i) & 1)
        a = n - 11 + (i % 3)
        b = i // 3
        mod[a][b] = bit
        func[a][b] = True
        mod[b][a] = bit
        func[b][a] = True


def _draw_format_bits(mod: List[List[bool]], func: List[List[bool]], n: int, ecc_fmt: int, mask: int) -> None:
    data = (ecc_fmt << 3) | mask
    rem = data
    for _ in range(10):
        rem = (rem << 1) ^ ((rem >> 9) * 0x537)
    bits = ((data << 10) | rem) ^ 0x5412

    for i in range(6):
        mod[i][8] = bool((bits >> i) & 1)
        func[i][8] = True
    mod[7][8] = bool((bits >> 6) & 1); func[7][8] = True
    mod[8][8] = bool((bits >> 7) & 1); func[8][8] = True
    mod[8][7] = bool((bits >> 8) & 1); func[8][7] = True
    for i in range(9, 15):
        mod[8][14 - i] = bool((bits >> i) & 1)
        func[8][14 - i] = True

    for i in range(8):
        mod[8][n - 1 - i] = bool((bits >> i) & 1)
        func[8][n - 1 - i] = True
    for i in range(8, 15):
        mod[n - 15 + i][8] = bool((bits >> i) & 1)
        func[n - 15 + i][8] = True
    mod[n - 8][8] = True
    func[n - 8][8] = True


def _mask_cond(mask: int, r: int, c: int) -> bool:
    if mask == 0: return ((r + c) % 2) == 0
    if mask == 1: return (r % 2) == 0
    if mask == 2: return (c % 3) == 0
    if mask == 3: return ((r + c) % 3) == 0
    if mask == 4: return (((r // 2) + (c // 3)) % 2) == 0
    if mask == 5: return (((r * c) % 2) + ((r * c) % 3)) == 0
    if mask == 6: return ((((r * c) % 2) + ((r * c) % 3)) % 2) == 0
    return ((((r + c) % 2) + ((r * c) % 3)) % 2) == 0


def _penalty(mod: List[List[bool]], n: int) -> int:
    score = 0
    for r in range(n):
        run = 1
        for c in range(1, n):
            if mod[r][c] == mod[r][c - 1]:
                run += 1
                if run == 5: score += 3
                elif run > 5: score += 1
            else:
                run = 1
    for c in range(n):
        run = 1
        for r in range(1, n):
            if mod[r][c] == mod[r - 1][c]:
                run += 1
                if run == 5: score += 3
                elif run > 5: score += 1
            else:
                run = 1
    for r in range(n - 1):
        for c in range(n - 1):
            v = mod[r][c]
            if v == mod[r][c + 1] == mod[r + 1][c] == mod[r + 1][c + 1]:
                score += 3
    dark = sum(1 for r in range(n) for c in range(n) if mod[r][c])
    k = abs(dark * 20 - n * n * 10) // (n * n)
    score += k * 10
    return score


def encode_qr(text: str) -> List[List[bool]]:
    """Encode UTF-8 text into a boolean QR module matrix (True = dark)."""
    payload = (text or "").encode("utf-8")
    chosen = None
    for spec in _QR_SPECS:
        ver, _tot, _ecc, b1, d1, b2, d2, _efmt, _align = spec
        data_cap = b1 * d1 + b2 * d2
        cc_bits = 8 if ver <= 9 else 16
        if (4 + cc_bits + len(payload) * 8) <= data_cap * 8:
            chosen = spec
            break
    if chosen is None:
        raise ValueError(f"QR payload too long for Versions 1-12 ({len(payload)} bytes)")

    ver, _tot, ecc_len, b1, d1, b2, d2, ecc_fmt, align_pts = chosen
    data_cap = b1 * d1 + b2 * d2
    cc_bits = 8 if ver <= 9 else 16
    n = 17 + 4 * ver

    bits: List[int] = []
    _append_bits(bits, 0x4, 4)  # Byte mode
    _append_bits(bits, len(payload), cc_bits)
    for b in payload:
        _append_bits(bits, b, 8)
    _append_bits(bits, 0, min(4, data_cap * 8 - len(bits)))
    while len(bits) % 8 != 0:
        bits.append(0)

    data_bytes = [0] * data_cap
    nbytes = len(bits) // 8
    for i in range(nbytes):
        val = 0
        for j in range(8):
            val = (val << 1) | bits[i * 8 + j]
        data_bytes[i] = val
    for i in range(nbytes, data_cap):
        data_bytes[i] = 0xEC if ((i - nbytes) % 2 == 0) else 0x11

    # Split into RS blocks & interleave
    data_blocks: List[List[int]] = []
    ecc_blocks: List[List[int]] = []
    pos = 0
    for count, blen in ((b1, d1), (b2, d2)):
        for _ in range(count):
            blk = data_bytes[pos : pos + blen]
            pos += blen
            data_blocks.append(blk)
            ecc_blocks.append(_rs_ecc(blk, ecc_len))

    all_cw: List[int] = []
    max_d = max(len(b) for b in data_blocks)
    for i in range(max_d):
        for blk in data_blocks:
            if i < len(blk):
                all_cw.append(blk[i])
    for i in range(ecc_len):
        for eblk in ecc_blocks:
            all_cw.append(eblk[i])

    base = [[False] * n for _ in range(n)]
    func = [[False] * n for _ in range(n)]

    for i in range(n):
        base[6][i] = (i % 2) == 0; func[6][i] = True
        base[i][6] = (i % 2) == 0; func[i][6] = True

    _draw_finder(base, func, n, 0, 0)
    _draw_finder(base, func, n, 0, n - 7)
    _draw_finder(base, func, n, n - 7, 0)

    for r in align_pts:
        for c in align_pts:
            if (r == 6 and c == 6) or (r == 6 and c == n - 7) or (r == n - 7 and c == 6):
                continue
            _draw_alignment(base, func, r, c)

    _draw_format_bits(base, func, n, ecc_fmt, 0)
    _draw_version_bits(base, func, ver, n)

    bit_idx = 0
    total_bits = len(all_cw) * 8
    right = n - 1
    while right >= 1:
        if right == 6:
            right = 5
        for vert in range(n):
            for j in range(2):
                c = right - j
                upward = ((right + 1) & 2) == 0
                r = (n - 1 - vert) if upward else vert
                if not func[r][c] and bit_idx < total_bits:
                    bit = bool((all_cw[bit_idx >> 3] >> (7 - (bit_idx & 7))) & 1)
                    base[r][c] = bit
                    bit_idx += 1
        right -= 2

    best_mat = None
    best_pen = 10**9
    for m in range(8):
        cand = [row[:] for row in base]
        for r in range(n):
            for c in range(n):
                if not func[r][c] and _mask_cond(m, r, c):
                    cand[r][c] = not cand[r][c]
        _draw_format_bits(cand, [[False] * n for _ in range(n)], n, ecc_fmt, m)
        p = _penalty(cand, n)
        if p < best_pen:
            best_pen = p
            best_mat = cand

    return best_mat  # type: ignore[return-value]


def render_ansi_halfblock(matrix: List[List[bool]], quiet: int = 2) -> List[str]:
    """Render QR code as compact Unicode half-block lines (white background, black modules)."""
    n = len(matrix)
    full_w = n + 2 * quiet
    padded = [[False] * full_w for _ in range(quiet)]
    for row in matrix:
        padded.append([False] * quiet + row + [False] * quiet)
    padded.extend([[False] * full_w for _ in range(quiet)])

    lines: List[str] = []
    # Foreground = black (30), background = bright white (107)
    for r in range(0, len(padded), 2):
        top = padded[r]
        bot = padded[r + 1] if (r + 1) < len(padded) else [False] * full_w
        chars = []
        for t, b in zip(top, bot):
            if t and b:
                chars.append("█")
            elif t and not b:
                chars.append("▀")
            elif not t and b:
                chars.append("▄")
            else:
                chars.append(" ")
        lines.append("\x1b[30;107m" + "".join(chars) + "\x1b[0m")
    return lines


def render_svg(matrix: List[List[bool]], quiet: int = 2, cell_px: int = 5) -> str:
    """Render QR code as crisp standalone SVG."""
    n = len(matrix)
    dim = (n + 2 * quiet) * cell_px
    rects = []
    for r, row in enumerate(matrix):
        for c, dark in enumerate(row):
            if dark:
                x = (c + quiet) * cell_px
                y = (r + quiet) * cell_px
                rects.append(f'<rect x="{x}" y="{y}" width="{cell_px}" height="{cell_px}"/>')
    return (
        f'<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 {dim} {dim}" '
        f'width="{dim}" height="{dim}" shape-rendering="crispEdges">'
        f'<rect width="100%" height="100%" fill="#ffffff"/>'
        f'<g fill="#0b1020">{"".join(rects)}</g></svg>'
    )


def build_bios_cheat_url(
    core_offsets: Iterable[int],
    mb_vendor: str = "",
    thermal_cap_c: int = 92,
    pbo_ppt: Optional[int] = None,
    bclk_mhz: Optional[float] = None,
    cpu_name: str = "",
    curve_shaper_spec: str = "",
    profile_label: str = "",
    share_code: str = "",
    origin: str = "https://undervolty-api.undervolty.workers.dev",
) -> str:
    """Build stateless /b?... URL matching cloud/undervolty-telemetry/src/biosPage.mjs."""
    params: List[Tuple[str, str]] = []
    v_up = (mb_vendor or "").upper()
    v_code = ""
    if "ASUS" in v_up:
        v_code = "A"
    elif "MSI" in v_up or "MICRO-STAR" in v_up:
        v_code = "M"
    elif "GIGABYTE" in v_up or "AORUS" in v_up:
        v_code = "G"
    elif "ASROCK" in v_up:
        v_code = "R"
    if v_code:
        params.append(("v", v_code))

    offsets = [max(-60, min(30, int(round(x)))) for x in core_offsets]
    if offsets:
        hex_str = "".join(f"{(v + 128):02x}" for v in offsets)
        params.append(("h", hex_str))

    cap = max(60, min(105, int(round(thermal_cap_c or 92))))
    params.append(("t", str(cap)))
    if pbo_ppt and 0 < int(pbo_ppt) <= 500:
        params.append(("p", str(int(pbo_ppt))))
    if bclk_mhz and 90.0 <= float(bclk_mhz) <= 135.0 and abs(float(bclk_mhz) - 100.0) >= 0.25:
        params.append(("b", f"{float(bclk_mhz):.2f}".rstrip("0").rstrip(".")))

    if cpu_name:
        import re
        m = re.search(r"\b(\d{4}X3D|\d{4}X|\d{4}F|\d{4}G|\d{4})\b", cpu_name, re.I)
        short_cpu = m.group(1).upper() if m else cpu_name[:24].strip()
        if short_cpu:
            params.append(("cpu", short_cpu))

    if curve_shaper_spec:
        params.append(("cs", curve_shaper_spec[:40]))
    if profile_label:
        params.append(("n", profile_label[:48]))
    if share_code:
        params.append(("code", share_code))

    return f"{origin.rstrip('/')}/b?{urllib.parse.urlencode(params)}"
