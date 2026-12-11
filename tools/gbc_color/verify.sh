#!/bin/sh
# Regenerate the RTL for a preset and check it bit-exactly against the model.
# usage: tools/gbc_color/verify.sh [preset]   (default: balanced)
set -e
HERE=$(cd "$(dirname "$0")" && pwd)
PRESET=${1:-balanced}
WORK=$(mktemp -d)
python3 "$HERE/gen_color_lut.py" --preset "$PRESET" --vectors "$WORK/vectors.hex"
iverilog -g2012 -o "$WORK/sim" "$HERE/tb_gbc_color_lut.v" \
    "$HERE/../../esp32t/src/rtl/BSP/gbc_color_lut.v" \
    "$HERE/../../esp32t/src/rtl/BSP/pixel_enhance_tables.v"
(cd "$WORK" && vvp -n sim)
rm -rf "$WORK"
