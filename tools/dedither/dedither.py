#!/usr/bin/env python3
"""De-dither prototype for the Chromatic (spatial counterpart of frame blend).

Finds 2-colour dither patterns and replaces every pixel that belongs to one
with the blend of the two colours, creating colours that are not in the
game's palette. Uses only equality tests on RGB555 values inside a 7x7
window (+ spread/fill), so it maps to ~8 line buffers + comparators on the FPGA.

Algorithm (per pattern type T in {checker, hstripe, vstripe}):
  1. centre(p): 3x3 around p matches T exactly with two colours A=p, B!=A.
       checker : 4 orthogonal = B, 4 diagonal = A
       hstripe : 3x7 window, rows alternate B,A,B,A,B,A,B (so a lone 1-px
                 line or two strokes of a letter are not taken for stripes)
       vstripe : same, transposed
  2. confirmed(p): centre(p) and at least one 4-neighbour is also a centre
     of the same type (rejects isolated "x" shapes, line crossings, text).
  3. member(q): some confirmed centre lies in the 3x3 around q.
     member pixels output blend(A, B) of that centre.
  4. parity fill: pixels next to a foreign object crossing a checker area
     join if all their in-pair neighbours have the opposite colour.
  5. hole fill: a pixel between two members of the same pair, whose colour
     is A or B, also becomes a member (repairs gaps around 1-px outliers).

Blend modes:
  gamma  : (a + b) in 6-bit, exactly what the existing frame blend does
  linear : average in linear light (inside the colour LUT's linear stage)

usage:
  python3 dedither.py OUT_DIR [--image shot.png ...]
"""

import argparse
import os
import sys

import numpy as np

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "..", "gbc_color"))
import gen_color_lut as lut  # noqa: E402
import scenes  # noqa: E402

TYPES = ("checker", "hstripe", "vstripe")


def _shift(a, dy, dx):
    """a[y+dy, x+dx] with edge pixels marked invalid (-1)."""
    h, w = a.shape
    out = np.full_like(a, -1)
    ys = slice(max(0, -dy), h - max(0, dy))
    xs = slice(max(0, -dx), w - max(0, dx))
    yd = slice(max(0, dy), h - max(0, -dy) if dy < 0 else h)
    xd = slice(max(0, dx), w - max(0, -dx) if dx < 0 else w)
    out[ys, xs] = a[yd, xd]
    return out


def find_centres(key, kind):
    """key: [H,W] int, packed RGB555. Returns (centre mask, partner colour B)."""
    n = {(dy, dx): _shift(key, dy, dx) for dy in range(-3, 4) for dx in range(-3, 4)}
    A = key
    if kind == "checker":
        b_pos = [(-1, 0), (1, 0), (0, -1), (0, 1)]
        a_pos = [(-1, -1), (-1, 1), (1, -1), (1, 1)]
    elif kind == "hstripe":
        # 7 rows B,A,B,A,B,A,B around the centre row A: a lone 1-px line or
        # two strokes of a letter ("V", "O", "H") must not match.
        b_pos = [(dy, dx) for dy in (-3, -1, 1, 3) for dx in (-1, 0, 1)]
        a_pos = [(0, -1), (0, 1)] + [(dy, dx) for dy in (-2, 2) for dx in (-1, 0, 1)]
    else:  # vstripe
        b_pos = [(dy, dx) for dx in (-3, -1, 1, 3) for dy in (-1, 0, 1)]
        a_pos = [(-1, 0), (1, 0)] + [(dy, dx) for dx in (-2, 2) for dy in (-1, 0, 1)]
    B = n[b_pos[0]]
    m = (B >= 0) & (B != A)
    for p in b_pos[1:]:
        m &= n[p] == B
    for p in a_pos:
        m &= n[p] == A
    return m, B


def dedither(img5, kinds=("checker",), confirm=True, fill_holes=True, fill_parity=True):
    """Returns (a_key, b_key, member mask). Pixels with member=True should be
    shown as blend(a, b); others unchanged."""
    key = img5[..., 0] | (img5[..., 1] << 5) | (img5[..., 2] << 10)
    h, w = key.shape
    member = np.zeros((h, w), bool)
    a_out = key.copy()
    b_out = key.copy()
    for kind in kinds:
        cen, B = find_centres(key, kind)
        if confirm:
            nb = np.zeros_like(cen)
            for dy, dx in ((-1, 0), (1, 0), (0, -1), (0, 1)):
                nb |= _shift(cen.astype(np.int64), dy, dx) == 1
            cen &= nb
        # spread to 3x3, first hit wins (raster order, like hardware priority)
        for dy in (-1, 0, 1):
            for dx in (-1, 0, 1):
                src = _shift(cen.astype(np.int64), dy, dx) == 1
                take = src & ~member
                a_out[take] = _shift(key, dy, dx)[take]
                b_out[take] = _shift(B, dy, dx)[take]
                member |= take
    if fill_parity:
        # A foreign object (a 1-px line, a sprite) crossing a checker area
        # breaks every 3x3 centre next to it, so a 1-2 px band around it stays
        # dithered. Take a non-member pixel in if each 4-neighbour is either
        # foreign or the OTHER colour of a neighbouring member's pair (correct
        # checker parity), with at least two such neighbours. Solid areas next
        # to a dithered area fail this (their neighbours have the same colour).
        for _ in range(2):
            nbr = [(-1, 0), (1, 0), (0, -1), (0, 1)]
            mem_i = member.astype(np.int64)
            cand_a = np.full_like(key, -1)
            cand_b = np.full_like(key, -1)
            for d in nbr:                       # pair from any member neighbour
                m = (_shift(mem_i, *d) == 1) & (cand_a < 0)
                cand_a[m] = _shift(a_out, *d)[m]
                cand_b[m] = _shift(b_out, *d)[m]
            own = (cand_a >= 0) & ((key == cand_a) | (key == cand_b))
            other = np.where(key == cand_a, cand_b, cand_a)
            good = np.ones_like(member)
            count = np.zeros(key.shape, np.int64)
            for d in nbr:
                k = _shift(key, *d)
                in_pair = (k == cand_a) | (k == cand_b)
                good &= ~in_pair | (k == other)
                count += in_pair & (k == other)
            take = ~member & own & good & (count >= 2)
            a_out[take] = cand_a[take]
            b_out[take] = cand_b[take]
            member |= take
    if fill_holes:
        # A 1-px outlier (sparkle, highlight) breaks the pattern around it and
        # leaves its unbroken neighbours un-blended. Fill a pixel whose two
        # opposite neighbours (left/right or up/down) are members of the same
        # pair, provided its own colour is one of that pair. The outlier
        # itself has another colour and is kept.
        for (d1, d2) in (((0, -1), (0, 1)), ((-1, 0), (1, 0))):
            m1 = _shift(member.astype(np.int64), *d1) == 1
            m2 = _shift(member.astype(np.int64), *d2) == 1
            a1, b1 = _shift(a_out, *d1), _shift(b_out, *d1)
            a2, b2 = _shift(a_out, *d2), _shift(b_out, *d2)
            same = (np.minimum(a1, b1) == np.minimum(a2, b2)) & \
                   (np.maximum(a1, b1) == np.maximum(a2, b2))
            own = (key == a1) | (key == b1)
            take = ~member & m1 & m2 & same & own
            a_out[take] = a1[take]
            b_out[take] = b1[take]
            member |= take
    return a_out, b_out, member


def unpack(k):
    return np.stack([k & 31, (k >> 5) & 31, (k >> 10) & 31], -1)


def render(img5, mode, kinds, tables):
    """Full display path: (optional de-dither) -> colour LUT -> 8-bit."""
    deg, coef, enc = tables
    if mode is None:
        a_k, b_k, mem = None, None, np.zeros(img5.shape[:2], bool)
        rgb6 = img5 << 1
        lin = deg[rgb6].astype(np.float64)
    else:
        a_k, b_k, mem = dedither(img5, kinds)
        a6, b6 = unpack(a_k) << 1, unpack(b_k) << 1
        if mode == "gamma":
            rgb6 = np.where(mem[..., None], (a6 + b6) >> 1, img5 << 1)
            # (a+b)>>1 on 6-bit == a5+b5 : same as frame blend's sum[6:1]
            lin = deg[rgb6].astype(np.float64)
        else:  # linear
            lin = np.where(mem[..., None],
                           (deg[a6].astype(np.float64) + deg[b6]) / 2,
                           deg[img5 << 1])
    lin = np.floor(lin)
    acc = np.einsum("ij,...j->...i", coef, lin.astype(np.int64))
    y = np.clip(acc >> lut.COEF_FRAC, 0, lut.LIN_MAX)
    out6 = enc[y]
    return lut.panel_to_srgb8(out6).astype(np.uint8), mem


def count_colours(img8):
    return len(np.unique(img8.reshape(-1, 3), axis=0))


def sheet(name, img5, tables, out_dir, scale=3):
    from PIL import Image, ImageDraw
    variants = [
        ("original", None, ()),
        ("checker / gamma blend", "gamma", ("checker",)),
        ("checker / linear blend", "linear", ("checker",)),
        ("checker+stripes / linear", "linear", TYPES),
    ]
    tiles = []
    mask_all = None
    for label, mode, kinds in variants:
        im8, mem = render(img5, mode, kinds, tables)
        n = count_colours(im8)
        tiles.append(("%s  (%d colours)" % (label, n), im8))
        if kinds == TYPES:
            mask_all = mem
        print("  %-28s colours on screen: %3d  changed px: %5d"
              % (label, n, int(mem.sum())))
    # changed-pixel map on top of the darkened original
    base = tiles[0][1].astype(np.float64) * 0.35
    base[mask_all] = [255, 60, 60]
    tiles.append(("changed pixels (red)", base.astype(np.uint8)))

    cols = 3
    w, h = 160 * scale, 144 * scale
    rows = (len(tiles) + cols - 1) // cols
    pad, top = 8, 18
    out = Image.new("RGB", (cols * w + (cols + 1) * pad, rows * (h + top + pad) + pad), (32, 32, 32))
    d = ImageDraw.Draw(out)
    for i, (label, im8) in enumerate(tiles):
        x = pad + (i % cols) * (w + pad)
        yv = pad + (i // cols) * (h + top + pad)
        d.text((x, yv), label, fill=(230, 230, 230))
        out.paste(Image.fromarray(im8).resize((w, h), Image.NEAREST), (x, yv + top))
    dst = os.path.join(out_dir, "dedither_%s.png" % name)
    out.save(dst)
    print("wrote", dst)


def main():
    ap = argparse.ArgumentParser(description=__doc__,
                                 formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("out_dir")
    ap.add_argument("--image", action="append", default=[],
                    help="160x144 screenshot(s), quantised to RGB555")
    ap.add_argument("--preset", default="balanced", help="colour LUT preset")
    a = ap.parse_args()
    os.makedirs(a.out_dir, exist_ok=True)
    tables = lut.build_tables(lut.PRESETS[a.preset])
    srcs = [(n, f()) for n, f in scenes.SCENES.items()]
    srcs += [(os.path.splitext(os.path.basename(p))[0], lut.load_image_5bit(p)) for p in a.image]
    for n, img5 in srcs:
        print(n)
        sheet(n, img5, tables, a.out_dir)


if __name__ == "__main__":
    main()
