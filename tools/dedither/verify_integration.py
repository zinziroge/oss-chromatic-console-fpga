#!/usr/bin/env python3
"""End-to-end check: pixel_enhance -> color_correction -> ST7785 panel master.
Compares what the panel master reads out (after the 9-line delay and its ring
buffer) with hwmodel + colour LUT model, for frames with the feature on/off.
"""
import os
import shutil
import subprocess
import sys
import tempfile

import numpy as np

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
sys.path.insert(0, os.path.join(HERE, "..", "gbc_color"))
import gen_color_lut as lut  # noqa: E402
import hwmodel as hw  # noqa: E402
import scenes  # noqa: E402
from verify_pe import rand_frame, RTL  # noqa: E402


def main():
    deg, enc6, wt = hw.tables()
    lt = lut.build_tables(lut.PRESETS["balanced"])
    # frame 0 only warms up the panel master: before its first vsync the
    # stock panel scan free-runs, so the first frame is read out of phase.
    frames = [("warm-up", rand_frame(1), 1),
              ("outdoor", hw.from_img5(scenes.scene_outdoor()), 1),
              ("random0", rand_frame(0), 1),
              ("indoor-disabled", hw.from_img5(scenes.scene_indoor()), 0)]
    work = tempfile.mkdtemp()
    with open(os.path.join(work, "frames.hex"), "w") as f:
        for _, K, _ in frames:
            f.write("\n".join("%05x" % v for v in K.flatten()) + "\n")
    with open(os.path.join(work, "en.hex"), "w") as f:
        f.write("\n".join(str(e) for _, _, e in frames) + "\n")
    cc = os.path.join(work, "cc.v")
    src = open(os.path.join(RTL, "vid_system_top.sv")).read()
    open(cc, "w").write(src[src.index("module color_correction("):])
    subprocess.run(["iverilog", "-g2012", "-o", os.path.join(work, "sim"),
                    "-P", "tb_integration.NF=%d" % len(frames),
                    os.path.join(HERE, "sim", "tb_integration.v"), cc,
                    os.path.join(RTL, "pixel_enhance.v"),
                    os.path.join(RTL, "pixel_enhance_tables.v"),
                    os.path.join(RTL, "gbc_color_lut.v"),
                    os.path.join(RTL, "ST7785_panel_master.v")], check=True)
    subprocess.run(["vvp", "-n", "sim"], cwd=work, check=True, stdout=subprocess.DEVNULL)
    got, cur = [], None
    for ln in open(os.path.join(work, "panel.txt")):
        t = ln.split()
        if t[0] == "F":
            cur = {}
            got.append(cur)
        elif cur is not None:
            cur.setdefault((int(t[1]), int(t[2])), -2 if "x" in t[3] else int(t[3], 16))
    ok = True
    # the panel shows frame k during the scan that starts at the k-th delayed vsync
    for i, (name, K, en) in enumerate(frames):
        if i == 0:
            continue
        lin, code = hw.enhance(K, deg, enc6, wt, bool(en), bool(en))
        if en:
            o = lut.apply_lin(lin, lt)
            exp = o[..., 0] | (o[..., 1] << 6) | (o[..., 2] << 12)
        else:
            exp = code
        g = got[i] if i < len(got) else {}
        arr = np.full((144, 160), -1, np.int64)
        for (r, c), v in g.items():
            if 0 <= r < 144 and 0 <= c < 160:
                arr[r, c] = v
        missing = int((arr == -1).sum())
        undef = int((arr == -2).sum())
        bad = int(((arr != exp) & (arr >= 0)).sum())
        if undef:
            rows = sorted(set(np.nonzero(arr == -2)[0].tolist()))
            print("     %s: %d undefined pixels in rows %s" % (name, undef, rows[:10]))
            ok = False
        if missing or bad or undef:
            ok = False
            ys, xs = np.nonzero(arr != exp)
            print("FAIL %-16s missing %d, wrong %d, first at %s" %
                  (name, missing, bad, list(zip(ys[:3].tolist(), xs[:3].tolist()))))
        else:
            print("PASS %-16s all 23040 panel pixels as expected" % name)
    if ok: shutil.rmtree(work)
    else: print('kept', work)
    print("ALL PASS" if ok else "FAILED")
    sys.exit(0 if ok else 1)


if __name__ == "__main__":
    main()
