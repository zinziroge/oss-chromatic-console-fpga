#!/usr/bin/env python3
"""Bit-exact model of the FPGA de-dither (pixel_enhance.v).

Same ideas as dedither.py, reshaped for a streaming pipeline with a small,
fixed number of line buffers. Differences from the prototype:
  * checkerboards only (no stripes), one parity-fill pass, and the hole fill
    looks at stage-3 members (it runs in the same stage as parity)
  * pixels outside the screen never compare equal to anything

MLAA (mlaa.py) is not in the hardware: with it, the design did not route on
the GW5A-25.

Planes (all [144, 160], -1 = outside / none):
  K   input pixel {B,G,R} 6 bit each, as produced by vid_system_top (psel)
  C   checker centre                     (stage 1)
  CF  confirmed centre                   (stage 2)
  MP  partner colour of member, or -1    (stage 3)
  out linear 12 bit/ch + 6 bit code      (stages 4+5)
"""

import os
import sys

import numpy as np

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "..", "gbc_color"))
import gen_color_lut as lut  # noqa: E402

W, H = 160, 144

# Pipeline geometry (must match pixel_enhance.v)
ROW_LAG = 4
COL_LAG = 8


# ----------------------------------------------------------- tables ---------

def tables(preset="balanced"):
    deg = lut.build_tables(lut.PRESETS[preset])[0]          # 64 x 12 bit
    # enc6: linear (index = lin >> 1) -> nearest 6-bit code
    idx = np.arange(2048) * 2 + 1
    enc6 = np.abs(deg[None, :63] - idx[:, None]).argmin(axis=1).astype(np.int64)
    return deg, enc6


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


def stage5_blend(K, pa, pb, deg, enc6):
    """Average each pair in linear light. Returns (lin [..,3], code6)."""
    m = pa >= 0
    lin = np.zeros(K.shape + (3,), np.int64)
    code = np.zeros_like(K)
    for c in range(3):
        a, b = np.where(m, pa, K), np.where(m, pb, K)
        lin[..., c] = (deg[ch(a, c)] + deg[ch(b, c)]) >> 1
        code |= enc6[lin[..., c] >> 1] << (6 * c)
    return lin, np.where(m, code, K)        # unpaired pixels keep their code


def enhance(K, deg, enc6, enable=True):
    """K: [144,160] packed {B,G,R}. Returns (lin [..,3], code6 packed)."""
    if enable:
        MP = stage3_member(K, stage2_confirm(stage1_centre(K)))
        pa, pb = stage4_fill(K, MP)
    else:
        pa = pb = np.full_like(K, -1)
    return stage5_blend(K, pa, pb, deg, enc6)


# ------------------------------------------------------- RTL tables ---------

def write_tables_v(path, preset="balanced"):
    """pixel_enhance_tables.v: the ROMs used by pixel_enhance.v."""
    deg, enc6 = tables(preset)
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
    L.append("// linear (index = lin >> 1) -> nearest 6-bit code")
    L.append("module pe_enc6_rom (input clk, input [10:0] addr, output reg [5:0] q);")
    L.append('    reg [5:0] mem [0:2047] /* synthesis syn_romstyle = "block_rom" */;')
    L.append("    initial begin")
    for i, v in enumerate(enc6):
        L.append("        mem[%d] = 6'd%d;" % (i, v))
    L.append("    end")
    L.append("    always @(posedge clk) q <= mem[addr];")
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
    deg, enc6 = tables()
    out_dir = os.path.join(HERE, "preview")
    os.makedirs(out_dir, exist_ok=True)
    for name, f in scenes.SCENES.items():
        K = from_img5(f())
        tiles = []
        for label, en in (("original", False), ("hw de-dither", True)):
            lin, _ = enhance(K, deg, enc6, en)
            im = lin_to_srgb8(lin)
            n = len(np.unique(im.reshape(-1, 3), axis=0))
            print("%-8s %-20s colours %d" % (name, label, n))
            tiles.append(Image.fromarray(im).resize((480, 432), Image.NEAREST))
        sheet = Image.new("RGB", (480 * 2 + 8, 432), (32, 32, 32))
        for i, t in enumerate(tiles):
            sheet.paste(t, (i * 488, 0))
        sheet.save(os.path.join(out_dir, "hwmodel_%s.png" % name))
