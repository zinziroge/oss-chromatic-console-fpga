#!/usr/bin/env python3
"""Generate the Chromatic LCD colour-correction LUT (gbc_color_lut.v).

Pipeline (identical in this model and in the generated RTL):

  6-bit per channel input (0..62, odd values come from frame blending)
    -> degamma ROM      64 x 12 bit, linear light 0..4095   (in pixel_enhance)
    -> 3x3 matrix       signed Q3.10 coefficients           (gbc_color_lut)
    -> >>>10, clamp     0..4095
    -> encode ROM       4096 x 6 bit, panel code 0..63

Everything that makes a "look" (gamma, saturation, LCD emulation, white
balance, brightness) is baked into the two ROMs and the matrix, so a new look
only needs this script to be re-run; the RTL structure never changes.

Usage:
  python3 gen_color_lut.py --list
  python3 gen_color_lut.py --preset balanced   # writes gbc_color_lut.v and
                                               # pixel_enhance_tables.v
  python3 gen_color_lut.py --preview out_dir [--image screenshot.png ...]
"""

import argparse
import json
import os
import sys

import numpy as np

HERE = os.path.dirname(os.path.abspath(__file__))
RTL_OUT = os.path.normpath(
    os.path.join(HERE, "..", "..", "esp32t", "src", "rtl", "BSP", "gbc_color_lut.v"))

LIN_BITS = 12
LIN_MAX = (1 << LIN_BITS) - 1          # 4095
COEF_FRAC = 10                         # Q3.10
COEF_BITS = 14                         # signed, range [-8, 8)
IN_FULL = 62                           # input code that means 100 % (31 << 1)
OUT_MAX = 63

# Rec.709 luma weights, used for the saturation matrix.
LUMA = np.array([0.2126, 0.7152, 0.0722])

# A GBC-LCD-style crosstalk matrix (rows = output R,G,B; cols = input R,G,B).
# Same family as the common "GBC colour" emulator shaders: rows sum to 1, so
# grey stays grey; saturated primaries get pulled toward each other the way the
# original reflective LCD did. Treat the numbers as a starting point to tune.
GBC_LCD_MATRIX = np.array([
    [0.820, 0.240, -0.060],
    [0.125, 0.665,  0.210],
    [0.195, 0.075,  0.730],
])

# The stock Chromatic "LCD colour correction" (vid_system_top.sv, before this
# change) re-expressed as a gamma-space matrix, for side-by-side comparison.
# out6 = (c * in5) >> 7, so normalised coefficient = c/128 * 31/63.
_S = 31.0 / 63.0 / 128.0
STOCK_MATRIX = np.array([
    [216 * _S, 30 * _S, -25 * _S],
    [39 * _S, 137 * _S, 24 * _S],
    [21 * _S, 24 * _S, 125 * _S],
])

PRESETS = {
    "raw": dict(
        desc="無補正。5bit値を正しく0..63にフルレンジ展開するだけ（白=63）",
        in_gamma=1.0, out_gamma=1.0, lcd_mix=0.0, saturation=1.0,
        white=(1.0, 1.0, 1.0), brightness=1.0, matrix=None),
    "stock": dict(
        desc="Chromatic純正のLCD色補正の近似（比較用。ガンマ空間でのマトリクス）",
        in_gamma=1.0, out_gamma=1.0, lcd_mix=0.0, saturation=1.0,
        white=(1.0, 1.0, 1.0), brightness=1.0, matrix="stock"),
    "balanced": dict(
        desc="おすすめ。リニア光で軽くLCD風に寄せ、中間調を少し締める。白は真っ白のまま",
        in_gamma=2.4, out_gamma=2.2, lcd_mix=0.5, saturation=1.0,
        white=(1.0, 1.0, 1.0), brightness=1.0, matrix=None),
    "gbc_lcd": dict(
        desc="本物のGBC液晶っぽさ重視。色が混ざり彩度が落ち、少し暗め",
        in_gamma=2.4, out_gamma=2.2, lcd_mix=1.0, saturation=1.0,
        white=(1.0, 1.0, 1.0), brightness=0.94, matrix=None),
    "vivid": dict(
        desc="鮮やか寄り。リニア光で彩度を上げ、中間調はやや締める",
        in_gamma=2.3, out_gamma=2.2, lcd_mix=0.0, saturation=1.15,
        white=(1.0, 1.0, 1.0), brightness=1.0, matrix=None),
}


# ---------------------------------------------------------------- tables ----

def build_matrix(p):
    if p.get("matrix") == "stock":
        return STOCK_MATRIX.copy()
    eye = np.eye(3)
    lcd = (1 - p["lcd_mix"]) * eye + p["lcd_mix"] * GBC_LCD_MATRIX
    s = p["saturation"]
    sat = (1 - s) * np.tile(LUMA, (3, 1)) + s * eye
    wb = np.diag(p["white"]) * p["brightness"]
    return wb @ lcd @ sat


def build_tables(p):
    # Degamma ROM: input code -> linear 0..4095. Index 63 never occurs from
    # the core (max is 62) but is filled for completeness.
    x = np.minimum(np.arange(64) / IN_FULL, 1.0)
    deg = np.round(LIN_MAX * x ** p["in_gamma"]).astype(np.int64)

    m = build_matrix(p)
    coef = np.round(m * (1 << COEF_FRAC)).astype(np.int64)
    lo, hi = -(1 << (COEF_BITS - 1)), (1 << (COEF_BITS - 1)) - 1
    if coef.min() < lo or coef.max() > hi:
        sys.exit("matrix coefficient out of range for Q3.10: %s" % m)

    y = np.arange(LIN_MAX + 1) / LIN_MAX
    enc = np.round(OUT_MAX * y ** (1.0 / p["out_gamma"])).astype(np.int64)
    return deg, coef, enc


# ------------------------------------------------- bit-exact model ----------

def apply(rgb6, tables):
    """rgb6: int array [..., 3] of 6-bit codes (R,G,B). Returns 6-bit output.
    Matches the RTL bit for bit (verified by the testbench)."""
    deg, coef, enc = tables
    lin = deg[rgb6]                                   # [..., 3]
    acc = np.einsum("ij,...j->...i", coef, lin)       # exact int64
    y = np.clip(acc >> COEF_FRAC, 0, LIN_MAX)         # >> on int64 = floor
    return enc[y]


# ------------------------------------------------------------- RTL ----------

def write_rtl(name, p, tables, path):
    deg, coef, enc = tables

    def rom(modname, data, aw, dw):
        lines = [
            "module %s (" % modname,
            "    input              clk,",
            "    input      [%d:0]  addr," % (aw - 1),
            "    output reg [%d:0]  q" % (dw - 1),
            ");",
            "    reg [%d:0] mem [0:%d] /* synthesis syn_romstyle = \"block_rom\" */;"
            % (dw - 1, (1 << aw) - 1),
            "    initial begin",
        ]
        lines += ["        mem[%d] = %d'd%d;" % (i, dw, v) for i, v in enumerate(data)]
        lines += [
            "    end",
            "    always @(posedge clk) q <= mem[addr];",
            "endmodule",
            "",
        ]
        return "\n".join(lines)

    c = ["%d'sd%d" % (COEF_BITS, v) if v >= 0 else "-%d'sd%d" % (COEF_BITS, -v)
         for v in coef.flatten()]
    params = json.dumps({k: v for k, v in p.items() if k != "desc"}, ensure_ascii=True)

    top = f"""// ---------------------------------------------------------------------------
// GENERATED by tools/gbc_color/gen_color_lut.py -- do not edit by hand.
// preset : {name}
// params : {params}
//
// 12-bit linear RGB in (from pixel_enhance, whose degamma ROM is generated
// from the same preset) -> 3x3 matrix (Q3.10) -> clamp -> encode ROM.
// One encode ROM is shared by the three channels (R, G, B in successive
// clocks), so valid_in pulses must be at least 4 clocks apart.
// Latency: valid_out is high exactly 7 clocks after valid_in.
// Bit layout: lin_in = {{B,G,R}} 12 bit each, rgb_out = {{B,G,R}} 6 bit each.
// ---------------------------------------------------------------------------
module gbc_color_lut (
    input             clk,
    input             valid_in,
    input      [35:0] lin_in,
    output reg        valid_out,
    output reg [17:0] rgb_out
);
    localparam signed [{COEF_BITS-1}:0] M00 = {c[0]}, M01 = {c[1]}, M02 = {c[2]};
    localparam signed [{COEF_BITS-1}:0] M10 = {c[3]}, M11 = {c[4]}, M12 = {c[5]};
    localparam signed [{COEF_BITS-1}:0] M20 = {c[6]}, M21 = {c[7]}, M22 = {c[8]};

    reg [5:0] v;                              // v[k]: stage k+1 holds a pixel
    always @(posedge clk) v <= {{v[4:0], valid_in}};

    // stage 1: input register
    reg [{LIN_BITS-1}:0] lr, lg, lb;
    always @(posedge clk) if (valid_in) {{lb, lg, lr}} <= lin_in;

    // stage 2: 3x3 matrix in linear light
    wire signed [{LIN_BITS}:0] sr = {{1'b0, lr}};
    wire signed [{LIN_BITS}:0] sg = {{1'b0, lg}};
    wire signed [{LIN_BITS}:0] sb = {{1'b0, lb}};
    reg  signed [29:0] acc_r, acc_g, acc_b;
    always @(posedge clk) begin
        acc_r <= sr * M00 + sg * M01 + sb * M02;
        acc_g <= sr * M10 + sg * M11 + sb * M12;
        acc_b <= sr * M20 + sg * M21 + sb * M22;
    end

    // stage 3: back to integer linear, clamp to 0..{LIN_MAX}
    function [{LIN_BITS-1}:0] clamp_lin(input signed [29:0] a);
        reg signed [29:0] s;
        begin
            s = a >>> {COEF_FRAC};
            if (s < 0)                clamp_lin = {LIN_BITS}'d0;
            else if (s > {LIN_MAX})   clamp_lin = {LIN_BITS}'d{LIN_MAX};
            else                      clamp_lin = s[{LIN_BITS-1}:0];
        end
    endfunction
    reg [{LIN_BITS-1}:0] yr, yg, yb;
    always @(posedge clk) begin
        yr <= clamp_lin(acc_r);
        yg <= clamp_lin(acc_g);
        yb <= clamp_lin(acc_b);
    end

    // stages 4-6: one encode ROM, R then G then B
    wire [{LIN_BITS-1}:0] addr = v[2] ? yr : v[3] ? yg : yb;
    wire [5:0] q;
    gbc_color_encode_rom u_enc (.clk(clk), .addr(addr), .q(q));
    reg [5:0] o_r, o_g;
    always @(posedge clk) begin
        if (v[3]) o_r <= q;
        if (v[4]) o_g <= q;
        valid_out <= v[5];
        if (v[5]) rgb_out <= {{q, o_g, o_r}};
    end
endmodule

"""
    text = top + rom("gbc_color_encode_rom", enc, LIN_BITS, 6)
    with open(path, "w") as f:
        f.write(text)
    # Reference vectors for the testbench: every possible 18-bit input.
    return text


def apply_lin(lin, tables):
    """Same as apply() but starting from 12-bit linear input (what the
    pixel enhancer delivers)."""
    _, coef, enc = tables
    acc = np.einsum("ij,...j->...i", coef, lin)
    y = np.clip(acc >> COEF_FRAC, 0, LIN_MAX)
    return enc[y]


def write_vectors(tables, path):
    v = np.arange(1 << 18)
    rgb6 = np.stack([v & 63, (v >> 6) & 63, (v >> 12) & 63], axis=-1)
    out = apply_lin(tables[0][rgb6], tables)
    packed = out[:, 0] | (out[:, 1] << 6) | (out[:, 2] << 12)
    with open(path, "w") as f:
        f.write("\n".join("%05x" % x for x in packed))
        f.write("\n")


# --------------------------------------------------------- previews ---------

def panel_to_srgb8(out6):
    # Panel code -> 8-bit for viewing on a PC. Assumes the panel and the PC
    # monitor have similar gamma, which is only roughly true.
    return (out6 * 255 + 31) // 63


def test_chart():
    """Synthetic chart made only of RGB555 colours (no game assets)."""
    rows = []
    # 1) hue sweep at several saturations/values, 5-bit quantised
    import colorsys
    for s, v in [(1.0, 1.0), (0.6, 1.0), (1.0, 0.6), (0.35, 0.85)]:
        row = []
        for i in range(32):
            r, g, b = colorsys.hsv_to_rgb(i / 32, s, v)
            row.append([round(r * 31), round(g * 31), round(b * 31)])
        rows.append(row)
    # 2) grey ramp and pure-channel ramps
    rows.append([[i, i, i] for i in range(32)])
    rows.append([[i, 0, 0] for i in range(32)])
    rows.append([[0, i, 0] for i in range(32)])
    rows.append([[0, 0, i] for i in range(32)])
    # 3) colours typical of GBC-era art: skin, grass, sky, water, wood, stone
    typical = [[31, 25, 19], [28, 19, 13], [20, 12, 8], [12, 26, 8], [5, 18, 4],
               [2, 9, 2], [17, 25, 31], [8, 16, 29], [3, 6, 20], [26, 21, 12],
               [18, 12, 6], [9, 6, 3], [22, 22, 24], [14, 14, 17], [31, 31, 20],
               [31, 14, 10]]
    rows.append((typical * 2)[:32])
    return np.array(rows, dtype=np.int64)  # 5-bit codes


def load_image_5bit(path):
    from PIL import Image
    im = np.asarray(Image.open(path).convert("RGB")).astype(np.int64)
    return (im * 31 + 127) // 255


def render(img5, tables, scale):
    from PIL import Image
    rgb6 = img5 << 1                              # what the core feeds us
    out = panel_to_srgb8(apply(rgb6, tables))
    im = Image.fromarray(out.astype(np.uint8), "RGB")
    return im.resize((im.width * scale, im.height * scale), Image.NEAREST)


def preview(out_dir, images, presets):
    from PIL import Image, ImageDraw
    os.makedirs(out_dir, exist_ok=True)
    sources = [("chart", test_chart(), 12)]
    for p in images:
        sources.append((os.path.splitext(os.path.basename(p))[0], load_image_5bit(p), 3))
    for sname, img5, scale in sources:
        tiles = [(n, render(img5, build_tables(PRESETS[n]), scale)) for n in presets]
        w, h = tiles[0][1].size
        sheet = Image.new("RGB", (w * len(tiles) + 10 * (len(tiles) - 1), h + 24), (40, 40, 40))
        d = ImageDraw.Draw(sheet)
        for i, (n, t) in enumerate(tiles):
            x = i * (w + 10)
            sheet.paste(t, (x, 24))
            d.text((x + 4, 6), n, fill=(255, 255, 255))
        dst = os.path.join(out_dir, "preview_%s.png" % sname)
        sheet.save(dst)
        print("wrote", dst)


# ------------------------------------------------------------- main ---------

def main():
    ap = argparse.ArgumentParser(description=__doc__,
                                 formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--list", action="store_true", help="list presets")
    ap.add_argument("--preset", help="write RTL for this preset")
    ap.add_argument("--out", default=RTL_OUT, help="RTL output path")
    ap.add_argument("--vectors", help="also write reference vectors (testbench)")
    ap.add_argument("--preview", metavar="DIR", help="write comparison PNGs")
    ap.add_argument("--image", action="append", default=[],
                    help="extra PNG screenshot(s) to preview (160x144 recommended)")
    ap.add_argument("--compare", default="raw,stock,balanced,gbc_lcd,vivid",
                    help="presets shown in previews")
    a = ap.parse_args()

    if a.list:
        for k, v in PRESETS.items():
            print("%-9s %s" % (k, v["desc"]))
        return
    if a.preset:
        p = PRESETS[a.preset]
        t = build_tables(p)
        write_rtl(a.preset, p, t, a.out)
        print("wrote", a.out)
        sys.path.insert(0, os.path.join(HERE, "..", "dedither"))
        import hwmodel
        pe_path = os.path.join(os.path.dirname(a.out), "pixel_enhance_tables.v")
        hwmodel.write_tables_v(pe_path, a.preset)
        print("wrote", pe_path)
        print("matrix (Q3.10):\n", t[1])
        if a.vectors:
            write_vectors(t, a.vectors)
            print("wrote", a.vectors)
    if a.preview:
        preview(a.preview, a.image, a.compare.split(","))
    if not (a.list or a.preset or a.preview):
        ap.print_help()


if __name__ == "__main__":
    main()
