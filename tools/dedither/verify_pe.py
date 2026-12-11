#!/usr/bin/env python3
"""Run pixel_enhance.v in iverilog under GB timing and compare every output
pixel (6-bit code and 12-bit linear per channel) with hwmodel.py.

usage: python3 tools/dedither/verify_pe.py [--keep DIR]
"""
import argparse
import os
import shutil
import subprocess
import sys
import tempfile

import numpy as np

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import hwmodel as hw  # noqa: E402
import scenes  # noqa: E402

RTL = os.path.normpath(os.path.join(HERE, "..", "..", "esp32t", "src", "rtl", "BSP"))


def rand_frame(seed):
    """Random test frame dense in the patterns the filters react to."""
    rng = np.random.default_rng(seed)
    pal = rng.integers(0, 32, (8, 3)) * 2                  # 6-bit, even
    pal[0] = [rng.integers(0, 64) for _ in range(3)]       # one odd colour
    def pk(c):
        return int(c[0]) | (int(c[1]) << 6) | (int(c[2]) << 12)
    P = [pk(c) for c in pal]
    img = np.full((144, 160), P[0], np.int64)
    yy, xx = np.mgrid[0:144, 0:160]
    for _ in range(12):                                     # solid blocks
        y0, x0 = rng.integers(0, 140), rng.integers(0, 156)
        img[y0:y0 + rng.integers(3, 40), x0:x0 + rng.integers(3, 60)] = P[rng.integers(0, 8)]
    for _ in range(10):                                     # checker patches
        y0, x0 = rng.integers(0, 140), rng.integers(0, 156)
        h, w = rng.integers(2, 30), rng.integers(2, 40)
        a, b = P[rng.integers(0, 8)], P[rng.integers(0, 8)]
        sub = ((yy[y0:y0 + h, x0:x0 + w] + xx[y0:y0 + h, x0:x0 + w]) & 1).astype(bool)
        img[y0:y0 + h, x0:x0 + w] = np.where(sub, a, b)
    for _ in range(10):                                     # half-planes: steps
        cy, cx = rng.integers(0, 144), rng.integers(0, 160)
        ang = rng.uniform(0, np.pi)
        m = ((yy - cy) * np.cos(ang) - (xx - cx) * np.sin(ang)) > 0
        m &= (abs(yy - cy) < rng.integers(5, 40)) & (abs(xx - cx) < rng.integers(5, 60))
        img[m] = P[rng.integers(0, 8)]
    for _ in range(8):                                      # 1-px lines
        x0, y0 = rng.integers(0, 160), rng.integers(0, 144)
        dxl, dyl = rng.integers(-60, 60), rng.integers(-30, 30)
        col = P[rng.integers(0, 8)]
        for t in np.linspace(0, 1, 200):
            y, x = int(y0 + t * dyl), int(x0 + t * dxl)
            if 0 <= y < 144 and 0 <= x < 160:
                img[y, x] = col
    for _ in range(300):                                    # specks
        img[rng.integers(0, 144), rng.integers(0, 160)] = P[rng.integers(0, 8)]
    return img


def build_frames():
    frames = []
    for name, f in scenes.SCENES.items():
        frames.append((name, hw.from_img5(f()), 1))
    for s in range(3):
        frames.append(("random%d" % s, rand_frame(s), 1))
    rng = np.random.default_rng(99)
    frames.append(("noise", rng.integers(0, 1 << 18, (144, 160)), 1))
    frames.append(("outdoor-disabled", hw.from_img5(scenes.scene_outdoor()), 0))
    return frames


def parse(path):
    out, cur, row = [], None, []
    for ln in open(path):
        t = ln.split()
        if not t:
            continue
        if t[0] == "F":
            cur = []
            out.append(cur)
        elif t[0] == "L":
            if cur is not None and row:
                cur.append(row)
            row = []
        elif t[0] == "P":
            row.append((int(t[1], 16), int(t[2], 16)))
    return out


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--keep", help="keep the simulation directory here")
    a = ap.parse_args()
    deg, enc6, wt = hw.tables()
    frames = build_frames()
    work = a.keep or tempfile.mkdtemp()
    os.makedirs(work, exist_ok=True)
    with open(os.path.join(work, "frames.hex"), "w") as f:
        for _, K, _ in frames:
            f.write("\n".join("%05x" % v for v in K.flatten()) + "\n")
    with open(os.path.join(work, "en.hex"), "w") as f:
        f.write("\n".join(str(e) for _, _, e in frames) + "\n")
    subprocess.run(["iverilog", "-g2012", "-o", os.path.join(work, "sim"),
                    "-P", "tb_pixel_enhance.NF=%d" % len(frames),
                    os.path.join(HERE, "sim", "tb_pixel_enhance.v"),
                    os.path.join(RTL, "pixel_enhance.v"),
                    os.path.join(RTL, "pixel_enhance_tables.v")], check=True)
    subprocess.run(["vvp", "-n", "sim"], cwd=work, check=True, stdout=subprocess.DEVNULL)
    got = parse(os.path.join(work, "out.txt"))
    ok = True
    if len(got) != len(frames):
        print("FAIL: %d output frames, expected %d" % (len(got), len(frames)))
        ok = False
    for (name, K, en), g in zip(frames, got):
        lin, code = hw.enhance(K, deg, enc6, wt, bool(en), bool(en))
        shape_ok = len(g) == 144 and all(len(r) == 160 for r in g)
        if not shape_ok:
            print("FAIL %-16s output shape: %d lines, lengths %s" %
                  (name, len(g), sorted(set(len(r) for r in g))))
            ok = False
            continue
        gp = np.array([[p for p, _ in r] for r in g])
        gl = np.array([[l for _, l in r] for r in g])
        el = lin[..., 0] | (lin[..., 1] << 12) | (lin[..., 2] << 24)
        bad = (gp != code) | (gl != el)
        if bad.any():
            ok = False
            ys, xs = np.nonzero(bad)
            print("FAIL %-16s %d mismatching pixels, first at" % (name, bad.sum()),
                  [(int(y), int(x)) for y, x in zip(ys[:5], xs[:5])])
            y, x = ys[0], xs[0]
            print("     got code %05x lin %09x, expected code %05x lin %09x" %
                  (gp[y, x], gl[y, x], code[y, x], el[y, x]))
        else:
            changed = int((code != K).sum())
            print("PASS %-16s 23040 pixels match the model (%d changed by the filter)"
                  % (name, changed))
    if not a.keep:
        shutil.rmtree(work)
    print("ALL PASS" if ok else "FAILED")
    sys.exit(0 if ok else 1)


if __name__ == "__main__":
    main()
