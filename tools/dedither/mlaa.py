#!/usr/bin/env python3
"""Simplified MLAA (morphological anti-aliasing) at native 160x144.

Runs after de-dither. Smooths staircase edges between two colours by giving
the pixels next to each step a share of the colour on the other side, in
proportion to how much of the pixel the ideal straight edge would cover.

For every boundary between row y and y+1 (and, transposed, between columns):
  1. Find runs where the boundary separates the same pair of colours T/B.
  2. Classify each end of the run by whether the staircase continues
       up   : left of the run, row y has B and row y-1 has T (edge one row up)
       down : left of the run, row y+1 has T and row y+2 has B (edge one row down)
       none : anything else (a corner of a solid shape, an end of a line...)
  3. Shapes
       Z (up/down)    : the edge crosses the middle; each half ramps 0.5 -> 0
       L (step/none)  : one ramp over the whole run
       U (same/same)  : a bump or a rectangle corner -> left alone
  4. Pixels under the ramp get blend weight = area of the triangle slice.

Blending is done in linear light. Horizontal runs can be as long as the line
(a whole line is available in one buffer on the FPGA); vertical runs are
capped by MAX_RUN_V because each extra row costs a line buffer.

Options for being careful with pixel art:
  min_run=2      skip 1-px steps (45 degree lines stay as they are)
  protect_thin   never modify pixels of 1-px thick features (lines, text)
  require_chain  the next step must also be >= 2 long (rejects single
                 corners in letters and small sprites)
"""

import argparse
import os

import numpy as np

import dedither as dd
import scenes

MAX_RUN_V = 8


def ramp_area(i, length):
    """Area under h(t)=0.5*(1-t/length) for t in [i, i+1] ∩ [0, length]."""
    a, b = max(i, 0.0), min(i + 1.0, length)
    if b <= a:
        return 0.0
    h = lambda t: 0.5 * (1.0 - t / length)
    return (h(a) + h(b)) * 0.5 * (b - a)


def mlaa_rows(key, lin, max_run, min_run, protect_thin, require_chain):
    """Process horizontal boundaries. Returns (w [H,W], acc [H,W,3])."""
    h, w = key.shape
    wt = np.zeros((h, w))
    acc = np.zeros((h, w, 3))

    def thin(y, x):
        k = key[y, x]
        up = key[y - 1, x] if y > 0 else -1
        dn = key[y + 1, x] if y + 1 < h else -1
        return up != k and dn != k

    def add(y, x, weight, other):
        if weight <= 0 or (protect_thin and thin(y, x)):
            return
        wt[y, x] += weight
        acc[y, x] += weight * other

    for y in range(h - 1):
        x = 0
        while x < w:
            T, B = key[y, x], key[y + 1, x]
            if T == B:
                x += 1
                continue
            x0 = x
            while x < w and key[y, x] == T and key[y + 1, x] == B:
                x += 1
            x1 = x - 1
            L = x1 - x0 + 1
            if L < min_run or L > max_run:
                continue

            def end_kind(xe, step):
                # step = -1 for the left end, +1 for the right end. With
                # require_chain the neighbouring run must also be >= 2 long,
                # i.e. the staircase really continues (letters have 1 step).
                def ok(x2):
                    return 0 <= x2 < w
                if not ok(xe):
                    return None
                if y >= 1 and key[y, xe] == B and key[y - 1, xe] == T:
                    if not require_chain or (ok(xe + step) and key[y, xe + step] == B
                                             and key[y - 1, xe + step] == T):
                        return "up"
                if y + 2 < h and key[y + 1, xe] == T and key[y + 2, xe] == B:
                    if not require_chain or (ok(xe + step) and key[y + 1, xe + step] == T
                                             and key[y + 2, xe + step] == B):
                        return "down"
                return None

            le, re = end_kind(x0 - 1, -1), end_kind(x1 + 1, +1)
            if le is None and re is None:
                continue
            if le is not None and le == re:          # U shape
                continue
            lin_T, lin_B = lin[y, x0], lin[y + 1, x0]
            # Z: each end ramps over half the run; L: the single end over all
            span = L / 2.0 if (le and re) else float(L)
            for i in range(L):
                for kind, pos in ((le, i), (re, L - 1 - i)):
                    if kind is None:
                        continue
                    a = ramp_area(pos, span)
                    if kind == "up":
                        add(y, x0 + i, a, lin_B)        # B leaks into row y
                    else:
                        add(y + 1, x0 + i, a, lin_T)    # T leaks into row y+1
    return wt, acc


def mlaa(key, lin, min_run=1, protect_thin=False, require_chain=False,
         max_run_h=160, max_run_v=MAX_RUN_V):
    wh, ah = mlaa_rows(key, lin, max_run_h, min_run, protect_thin, require_chain)
    wv, av = mlaa_rows(key.T.copy(), lin.transpose(1, 0, 2).copy(),
                       max_run_v, min_run, protect_thin, require_chain)
    wt = wh + wv.T
    acc = ah + av.transpose(1, 0, 2)
    scale = np.where(wt > 1.0, 1.0 / np.maximum(wt, 1e-9), 1.0)
    wt *= scale
    acc *= scale[..., None]
    out = lin * (1.0 - wt[..., None]) + acc
    return out, wt > 0


def stage_dedither(img5, tables, on=True):
    """Returns (key, lin): key identifies colours (blends get their own id)."""
    deg = tables[0]
    key5 = img5[..., 0] | (img5[..., 1] << 5) | (img5[..., 2] << 10)
    if not on:
        return key5, deg[img5 << 1].astype(np.float64)
    a, b, mem = dd.dedither(img5, dd.TYPES)
    a6, b6 = dd.unpack(a) << 1, dd.unpack(b) << 1
    lin = np.where(mem[..., None], (deg[a6].astype(np.float64) + deg[b6]) / 2,
                   deg[img5 << 1])
    key = np.where(mem, (1 << 30) + np.minimum(a, b) * 32768 + np.maximum(a, b), key5)
    return key, lin


def finish(lin, tables):
    """Linear light -> rest of the colour LUT pipeline -> 8-bit sRGB-ish."""
    _, coef, enc = tables
    acc = np.einsum("ij,...j->...i", coef, np.floor(lin).astype(np.int64))
    y = np.clip(acc >> dd.lut.COEF_FRAC, 0, dd.lut.LIN_MAX)
    return dd.lut.panel_to_srgb8(enc[y]).astype(np.uint8)


VARIANTS = [
    ("original", dict(dedither=False, mlaa=None)),
    ("de-dither", dict(dedither=True, mlaa=None)),
    ("de-dither + MLAA", dict(dedither=True, mlaa=dict())),
    ("de-dither + MLAA (careful)", dict(dedither=True,
                                         mlaa=dict(min_run=2, protect_thin=True,
                                                   require_chain=True))),
]


def run_variants(img5, tables):
    res = []
    for label, v in VARIANTS:
        key, lin = stage_dedither(img5, tables, v["dedither"])
        changed = np.zeros(key.shape, bool)
        if v["mlaa"] is not None:
            lin, changed = mlaa(key, lin, **v["mlaa"])
        im8 = finish(lin, tables)
        res.append((label, im8, changed))
    return res


def sheet(name, img5, tables, out_dir, crops):
    from PIL import Image, ImageDraw
    res = run_variants(img5, tables)
    for label, im8, ch in res:
        n = dd.count_colours(im8)
        print("  %-28s colours: %4d   MLAA-touched px: %5d" % (label, n, int(ch.sum())))

    def grid(tiles, w, h, cols, path):
        pad, top = 8, 18
        rows = (len(tiles) + cols - 1) // cols
        out = Image.new("RGB", (cols * w + (cols + 1) * pad, rows * (h + top + pad) + pad),
                        (32, 32, 32))
        d = ImageDraw.Draw(out)
        for i, (label, im) in enumerate(tiles):
            x = pad + (i % cols) * (w + pad)
            yv = pad + (i // cols) * (h + top + pad)
            d.text((x, yv), label, fill=(230, 230, 230))
            out.paste(im.resize((w, h), Image.NEAREST), (x, yv + top))
        out.save(path)
        print("wrote", path)

    tiles = [("%s (%d colours)" % (l, dd.count_colours(im)), Image.fromarray(im))
             for l, im, _ in res]
    base = res[1][1].astype(np.float64) * 0.35
    base[res[2][2]] = [255, 60, 60]
    tiles.append(("MLAA-touched pixels (red)", Image.fromarray(base.astype(np.uint8))))
    grid(tiles, 480, 432, 3, os.path.join(out_dir, "mlaa_%s.png" % name))

    for cname, (x0, y0, cw, chh) in crops.items():
        zt = [(l, Image.fromarray(im[y0:y0 + chh, x0:x0 + cw])) for l, im, _ in res]
        grid(zt, cw * 8, chh * 8, 2, os.path.join(out_dir, "mlaa_%s_zoom_%s.png" % (name, cname)))


CROPS = {
    "outdoor": {"ridge": (20, 30, 60, 40), "hud": (0, 128, 60, 16)},
    "indoor": {"sprite": (64, 50, 36, 34)},
}


def main():
    ap = argparse.ArgumentParser(description=__doc__,
                                 formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("out_dir")
    ap.add_argument("--image", action="append", default=[])
    ap.add_argument("--preset", default="balanced")
    a = ap.parse_args()
    os.makedirs(a.out_dir, exist_ok=True)
    tables = dd.lut.build_tables(dd.lut.PRESETS[a.preset])
    srcs = [(n, f()) for n, f in scenes.SCENES.items()]
    srcs += [(os.path.splitext(os.path.basename(p))[0], dd.lut.load_image_5bit(p))
             for p in a.image]
    for n, img5 in srcs:
        print(n)
        sheet(n, img5, tables, a.out_dir, CROPS.get(n, {}))


if __name__ == "__main__":
    main()
