#!/usr/bin/env python3
"""Bit-exact model of the FPGA pixel enhancer (pixel_enhance.v).

Same ideas as dedither.py / mlaa.py, reshaped for a streaming pipeline with
a small, fixed number of line buffers. Differences from the prototype:
  * de-dither: checkerboards only (no stripes), one parity-fill pass, and the
    hole fill looks at stage-3 members (it runs in the same stage as parity)
  * blended colours are re-quantised to 6 bit/channel codes (P plane), the
    code space of the core's own pixels, so the rest of the pipeline is 18 bit
  * MLAA: careful mode only, runs capped at MAXH (horizontal) / MAXV
    (vertical), weights in 1/128 steps, no divisions
  * pixels outside the screen never compare equal to anything

Planes (all [144, 160], -1 = outside / none):
  K   input pixel {B,G,R} 6 bit each, as produced by vid_system_top (psel)
  C   checker centre                     (stage 1)
  CF  confirmed centre                   (stage 2)
  MP  partner colour of member, or -1    (stage 3)
  P   colour code after de-dither        (stages 4+5)
  F   MLAA flags per pixel               (stage 6)
  out linear 12 bit/ch + 6 bit code      (stage 7)
"""

import os
import sys

import numpy as np

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "..", "gbc_color"))
import gen_color_lut as lut  # noqa: E402

W, H = 160, 144
MAXH = 8          # longest horizontal step that is smoothed (slope 1:8)
MAXV = 3          # longest vertical step (slope 3:1); costs line buffers
MIN_RUN = 2       # 1-px steps (45 degrees) are left alone
WSHIFT = 7        # weights in 1/128

# Pipeline geometry (must match pixel_enhance.v)
ROW_LAG = 6 + MAXV            # 9 lines
COL_LAG = 6 + MAXH            # 14 ticks


# ----------------------------------------------------------- tables ---------

def ramp_area(i, length):
    a, b = max(i, 0.0), min(i + 1.0, length)
    if b <= a:
        return 0.0
    h = lambda t: 0.5 * (1.0 - t / length)
    return (h(a) + h(b)) * 0.5 * (b - a)


def weight_table():
    """wt[L][pos][z] for L in 0..MAXH (L<2 unused), pos < L."""
    wt = np.zeros((MAXH + 1, MAXH, 2), np.int64)
    for L in range(1, MAXH + 1):
        for z in (0, 1):
            span = L / 2.0 if z else float(L)
            for pos in range(L):
                wt[L, pos, z] = int(round((1 << WSHIFT) * ramp_area(pos, span)))
    return wt


def tables(preset="balanced"):
    deg = lut.build_tables(lut.PRESETS[preset])[0]          # 64 x 12 bit
    # enc6: linear (index = lin >> 1) -> nearest 6-bit code
    idx = np.arange(2048) * 2 + 1
    enc6 = np.abs(deg[None, :63] - idx[:, None]).argmin(axis=1).astype(np.int64)
    return deg, enc6, weight_table()


# ------------------------------------------------------------ helpers -------

def shift(a, dy, dx):
    """out[y, x] = a[y+dy, x+dx], -1 outside."""
    out = np.full_like(a, -1)
    h, w = a.shape
    ys, yd = slice(max(0, -dy), h - max(0, dy)), slice(max(0, dy), h - max(0, -dy))
    xs, xd = slice(max(0, -dx), w - max(0, dx)), slice(max(0, dx), w - max(0, -dx))
    out[ys, xs] = a[yd, xd]
    return out


def eq(a, b):
    return (a == b) & (a >= 0) & (b >= 0)


def ch(k, c):
    return (k >> (6 * c)) & 63


# ------------------------------------------------------------- stages -------

def stage1_centre(K):
    n = lambda dy, dx: shift(K, dy, dx)
    B = n(0, -1)
    m = (K >= 0) & (B >= 0) & (B != K)
    for d in ((-1, 0), (1, 0), (0, 1)):
        m &= eq(n(*d), B)
    for d in ((-1, -1), (-1, 1), (1, -1), (1, 1)):
        m &= eq(n(*d), K)
    return m


def stage2_confirm(C):
    Ci = C.astype(np.int64)
    nb = np.zeros_like(C)
    for d in ((-1, 0), (1, 0), (0, -1), (0, 1)):
        nb |= shift(Ci, *d) == 1
    return C & nb


def stage3_member(K, CF):
    """Partner colour for pixels in the 3x3 of a confirmed centre."""
    CFi = CF.astype(np.int64)
    MP = np.full_like(K, -1)
    done = np.zeros(K.shape, bool)
    for dy in (-1, 0, 1):
        for dx in (-1, 0, 1):
            hit = (shift(CFi, dy, dx) == 1) & ~done
            a = shift(K, dy, dx)            # centre colour
            b = shift(K, dy, dx - 1)        # its left neighbour = partner
            MP[hit] = np.where(K[hit] == a[hit], b[hit], a[hit])
            done |= hit
    return MP


def stage4_fill(K, MP):
    """Parity fill + hole fill. Returns (pa, pb): pair per pixel or -1."""
    mem = MP >= 0
    pa = np.where(mem, K, -1)
    pb = np.where(mem, MP, -1)
    nbr = ((-1, 0), (1, 0), (0, -1), (0, 1))
    # parity: candidate pair from the first member neighbour
    ca = np.full_like(K, -1)
    cb = np.full_like(K, -1)
    for d in nbr:
        m = (shift(MP, *d) >= 0) & (ca < 0)
        ca[m] = shift(K, *d)[m]
        cb[m] = shift(MP, *d)[m]
    own = eq(K, ca) | eq(K, cb)
    other = np.where(K == ca, cb, ca)
    good = np.ones(K.shape, bool)
    cnt = np.zeros(K.shape, np.int64)
    for d in nbr:
        k = shift(K, *d)
        inp = eq(k, ca) | eq(k, cb)
        good &= ~inp | (k == other)
        cnt += inp & (k == other)
    take = ~mem & own & good & (cnt >= 2)
    pa[take], pb[take] = ca[take], cb[take]
    filled = mem | take
    # hole fill (uses stage-3 membership of the neighbours)
    for d1, d2 in (((0, -1), (0, 1)), ((-1, 0), (1, 0))):
        m1, m2 = shift(MP, *d1) >= 0, shift(MP, *d2) >= 0
        a1, b1 = shift(K, *d1), shift(MP, *d1)
        a2, b2 = shift(K, *d2), shift(MP, *d2)
        same = (np.minimum(a1, b1) == np.minimum(a2, b2)) & \
               (np.maximum(a1, b1) == np.maximum(a2, b2))
        ownh = eq(K, a1) | eq(K, b1)
        take = ~filled & m1 & m2 & same & ownh
        pa[take], pb[take] = a1[take], b1[take]
        filled |= take
    return pa, pb


def stage5_code(K, pa, pb, deg, enc6):
    P = K.copy()
    m = (pa >= 0) & (K >= 0)
    out = np.zeros_like(K)
    for c in range(3):
        lin = (deg[ch(pa, c)] + deg[ch(pb, c)]) >> 1
        out |= enc6[lin >> 1] << (6 * c)
    P[m] = out[m]
    return P


def stage6_flags(P):
    """Per pixel: (Eh, Sh, Lh, Rh, Ev, Sv, Uv, Dv, thin_v, thin_h).
    L*/R*/U*/D* are 0 none, 1 up, 2 down (chain-checked)."""
    n = lambda dy, dx: shift(P, dy, dx)
    T = P
    # horizontal boundary below (rows r | r+1)
    Bh = n(1, 0)
    Eh = (T >= 0) & (Bh >= 0) & (T != Bh)
    Sh = Eh & eq(n(0, -1), T) & eq(n(1, -1), Bh)

    def hend(s):          # s = -1 left end (column c-1), +1 right end (c+1)
        up = eq(n(0, s), Bh) & eq(n(-1, s), T) & eq(n(0, 2 * s), Bh) & eq(n(-1, 2 * s), T)
        dn = eq(n(1, s), T) & eq(n(2, s), Bh) & eq(n(1, 2 * s), T) & eq(n(2, 2 * s), Bh)
        return np.where(up, 1, np.where(dn, 2, 0)) * Eh
    Lh, Rh = hend(-1), hend(+1)
    # vertical boundary right (columns c | c+1); "up" = towards column c side
    Bv = n(0, 1)
    Ev = (T >= 0) & (Bv >= 0) & (T != Bv)
    Sv = Ev & eq(n(-1, 0), T) & eq(n(-1, 1), Bv)

    def vend(s):          # s = -1 upper end (row r-1), +1 lower end (r+1)
        up = eq(n(s, 0), Bv) & eq(n(s, -1), T) & eq(n(2 * s, 0), Bv) & eq(n(2 * s, -1), T)
        dn = eq(n(s, 1), T) & eq(n(s, 2), Bv) & eq(n(2 * s, 1), T) & eq(n(2 * s, 2), Bv)
        return np.where(up, 1, np.where(dn, 2, 0)) * Ev
    Uv, Dv = vend(-1), vend(+1)
    thin_v = (P >= 0) & ~eq(n(-1, 0), P) & ~eq(n(1, 0), P)
    thin_h = (P >= 0) & ~eq(n(0, -1), P) & ~eq(n(0, 1), P)
    return dict(Eh=Eh, Sh=Sh, Lh=Lh, Rh=Rh, Ev=Ev, Sv=Sv, Uv=Uv, Dv=Dv,
                thin_v=thin_v, thin_h=thin_h)


def run_weight(E, S, Lend, Rend, pos_axis, maxrun, kind, wt):
    """Weights for one family of boundaries.

    E, S, Lend, Rend: 2-D flag planes for the boundary family, with the run
    direction along pos_axis (1 = along x, 0 = along y). kind: 1 = this pixel
    is the 'top' side (takes up-ends), 2 = 'bottom' side (takes down-ends).
    Returns the weight plane (0..64)."""
    if pos_axis == 0:
        E, S, Lend, Rend = E.T, S.T, Lend.T, Rend.T
    h, w = E.shape
    out = np.zeros((h, w), np.int64)
    for y in range(h):
        for x in range(w):
            if not E[y, x]:
                continue
            i = 0                                  # columns to run start
            while i < maxrun and x - i >= 0 and S[y, x - i]:
                i += 1
            j = 0
            while j < maxrun and x + j + 1 < w and S[y, x + j + 1]:
                j += 1
            L = i + j + 1
            if L > maxrun or L < MIN_RUN:
                continue
            le, re = Lend[y, x - i], Rend[y, x + j]
            if le == 0 and re == 0:
                continue
            if le == re:
                continue
            z = 1 if (le and re) else 0
            if le == kind:
                out[y, x] = wt[L, i, z]
            elif re == kind:
                out[y, x] = wt[L, L - 1 - i, z]
    return out.T if pos_axis == 0 else out


def stage7_mlaa(P, F, deg, enc6, wt):
    # 4 contributions: from boundary below (pixel is top, takes up-ends),
    # above (pixel is bottom: flags of row y-1), right, left.
    w_dn_side = run_weight(F["Eh"], F["Sh"], F["Lh"], F["Rh"], 1, MAXH, 1, wt)
    w_up_side = shift(run_weight(F["Eh"], F["Sh"], F["Lh"], F["Rh"], 1, MAXH, 2, wt), -1, 0)
    w_rt_side = run_weight(F["Ev"], F["Sv"], F["Uv"], F["Dv"], 0, MAXV, 1, wt)
    w_lt_side = shift(run_weight(F["Ev"], F["Sv"], F["Uv"], F["Dv"], 0, MAXV, 2, wt), 0, -1)
    w_up_side = np.maximum(w_up_side, 0)
    w_lt_side = np.maximum(w_lt_side, 0)
    w_dn_side[F["thin_v"]] = 0
    w_up_side[F["thin_v"]] = 0
    w_rt_side[F["thin_h"]] = 0
    w_lt_side[F["thin_h"]] = 0
    ws = [w_dn_side, w_up_side, w_rt_side, w_lt_side]
    nbs = [shift(P, 1, 0), shift(P, -1, 0), shift(P, 0, 1), shift(P, 0, -1)]
    tot = sum(ws)
    half = tot > (1 << WSHIFT)
    ws = [np.where(half, w >> 1, w) for w in ws]
    lin_out = np.zeros(P.shape + (3,), np.int64)
    code = np.zeros_like(P)
    for c in range(3):
        cen = deg[ch(P, c)]
        acc = cen << WSHIFT
        for w, nb in zip(ws, nbs):
            nbl = deg[ch(np.maximum(nb, 0), c)]
            acc += np.where(w > 0, w * (nbl - cen), 0)
        v = np.clip(acc >> WSHIFT, 0, 4095)
        lin_out[..., c] = v
        code |= enc6[v >> 1] << (6 * c)
    # untouched pixels keep their exact code
    code = np.where(sum(ws) == 0, P, code)
    return lin_out, code


def enhance(K, deg, enc6, wt, dedither=True, mlaa=True):
    """K: [144,160] packed {B,G,R}. Returns (lin [..,3], code6 packed)."""
    P = K
    if dedither:
        C = stage1_centre(K)
        CF = stage2_confirm(C)
        MP = stage3_member(K, CF)
        pa, pb = stage4_fill(K, MP)
        P = stage5_code(K, pa, pb, deg, enc6)
    if mlaa:
        F = stage6_flags(P)
        return stage7_mlaa(P, F, deg, enc6, wt)
    lin = np.stack([deg[ch(P, c)] for c in range(3)], -1)
    return lin, P


# ------------------------------------------------------- RTL tables ---------

def write_tables_v(path, preset="balanced"):
    """pixel_enhance_tables.v: the ROMs used by pixel_enhance.v."""
    deg, enc6, wt = tables(preset)
    L = []
    L.append("// GENERATED by tools/dedither/hwmodel.py (preset %s) -- do not edit." % preset)
    L.append("// degamma: 6-bit code -> 12-bit linear (same table as gbc_color_lut)")
    L.append("module pe_deg64 (input [5:0] a, output reg [11:0] q);")
    L.append("    always @* case (a)")
    for i, v in enumerate(deg):
        L.append("        6'd%d: q = 12'd%d;" % (i, v))
    L.append("    endcase")
    L.append("endmodule")
    L.append("")
    L.append("// MLAA ramp weights (1/128): L = run length, pos = index from the end")
    L.append("module pe_wt (input [3:0] L, input [2:0] pos, input z, output reg [6:0] w);")
    L.append("    always @* begin")
    L.append("        w = 7'd0;")
    L.append("        case ({L, pos, z})")
    for l in range(2, MAXH + 1):
        for pos in range(l):
            for z in (0, 1):
                v = int(wt[l, pos, z])
                if v:
                    L.append("            {4'd%d, 3'd%d, 1'b%d}: w = 7'd%d;" % (l, pos, z, v))
    L.append("            default: w = 7'd0;")
    L.append("        endcase")
    L.append("    end")
    L.append("endmodule")
    L.append("")
    L.append("// linear (index = lin >> 1) -> nearest 6-bit code; dual-port ROM")
    L.append("module pe_enc6_rom (input clk, input [10:0] addr_a, output reg [5:0] q_a,")
    L.append("                    input [10:0] addr_b, output reg [5:0] q_b);")
    L.append('    reg [5:0] mem [0:2047] /* synthesis syn_romstyle = "block_rom" */;')
    L.append("    initial begin")
    for i, v in enumerate(enc6):
        L.append("        mem[%d] = 6'd%d;" % (i, v))
    L.append("    end")
    L.append("    always @(posedge clk) q_a <= mem[addr_a];")
    L.append("    always @(posedge clk) q_b <= mem[addr_b];")
    L.append("endmodule")
    with open(path, "w") as f:
        f.write("\n".join(L) + "\n")


# -------------------------------------------------------- conversions -------

def from_img5(img5):
    """scenes.py image (5-bit RGB) -> K as the core delivers it (6 bit, <<1)."""
    r, g, b = img5[..., 0] << 1, img5[..., 1] << 1, img5[..., 2] << 1
    return r | (g << 6) | (b << 12)


def lin_to_srgb8(lin, preset="balanced"):
    """Run linear output through the colour LUT matrix + encode (as the LCD)."""
    _, coef, enc = lut.build_tables(lut.PRESETS[preset])
    acc = np.einsum("ij,...j->...i", coef, lin)
    y = np.clip(acc >> lut.COEF_FRAC, 0, lut.LIN_MAX)
    return lut.panel_to_srgb8(enc[y]).astype(np.uint8)


if __name__ == "__main__":
    import scenes
    from PIL import Image
    deg, enc6, wt = tables()
    out_dir = os.path.join(HERE, "preview")
    os.makedirs(out_dir, exist_ok=True)
    for name, f in scenes.SCENES.items():
        K = from_img5(f())
        tiles = []
        for label, dd, ml in (("original", False, False), ("hw de-dither", True, False),
                              ("hw de-dither+MLAA", True, True)):
            lin, _ = enhance(K, deg, enc6, wt, dd, ml)
            im = lin_to_srgb8(lin)
            n = len(np.unique(im.reshape(-1, 3), axis=0))
            print("%-8s %-20s colours %d" % (name, label, n))
            tiles.append(Image.fromarray(im).resize((480, 432), Image.NEAREST))
        sheet = Image.new("RGB", (480 * 3 + 16, 432), (32, 32, 32))
        for i, t in enumerate(tiles):
            sheet.paste(t, (i * 488, 0))
        sheet.save(os.path.join(out_dir, "hwmodel_%s.png" % name))
