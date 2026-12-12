# De-dither prototype

The spatial counterpart of frame blending (which handles flicker). It detects 2-color dithering (checkerboards and stripes) and replaces it with the blended intermediate color, so the screen shows colors that are not in the game's palette.

```sh
python3 tools/dedither/dedither.py tools/dedither/preview [--image shot.png ...]
```

- Test images: `scenes.py` draws them procedurally (no game assets). They mix patterns that should be blended with patterns that must not be touched: text, a lattice, 1-px detail, a deliberate chessboard rug.
- Output: for each scene, it writes original / checker (gamma blend) / checker (linear blend) / checker+stripes, plus a map of changed pixels. The images go through the color LUT (`tools/gbc_color`).
- Algorithm: only equality tests on RGB555 values inside a 7x7 window. See the docstring in `dedither.py` for details.

## Current results and open issues

- Checker detection: it blends dithered gradients, shading, and checkerboard "transparent shadows". Text, lattices and 1-px detail survive.
- It cannot tell a deliberately drawn 1-px chessboard (the rug) from dithering. Telling them apart in principle needs per-game data.
- Stripe detection requires 4+ alternating lines (7 rows) to avoid false hits on text. As a result, the 2 rows at each edge of a striped area stay unblended.
- The linear blend looks closer to how the eye mixes dithering than the gamma blend does, which is what frame blend uses.

## FPGA implementation

See "Hardware (pixel_enhance)" at the end of this file.

# MLAA prototype (diagonal smoothing)

```sh
python3 tools/dedither/mlaa.py tools/dedither/preview [--image shot.png ...]
```

`mlaa.py` runs after de-dither. It is a simplified MLAA that blends the pixels at each step of a staircase edge with the color on the other side of the edge, weighted by the area the ideal straight edge would cover there. It works at native 160x144 and blends in linear light. Besides the full-screen sheets, it writes enlarged crops (`*_zoom_*.png`).

- full: smooths every Z and L shaped step. Text and small sprites get blurry.
- careful (`min_run=2, protect_thin=True, require_chain=True`):
  - It does not touch 45° lines, pixels of 1-px lines or text, or single steps that are not part of a continuing staircase.
  - Diagonals of filled shapes and shallow thin lines are smoothed; text and sprites stay as they are.
- On the test scenes, careful mode gives 19 → 106 colors on the outdoor screen and 13 → 17 on the indoor screen.

## Open issues
- Where a foreign object (such as a thin line) crosses a dithered area, small patches of dithering remain next to it (de-dither side).
- Small dither patches remain at sharp peaks, such as the mountain top.

# Hardware (pixel_enhance)

`esp32t/src/rtl/BSP/pixel_enhance.v` runs the checkerboard de-dither in the FPGA, between the frame blend (`psel`) and the color LUT:

```
GB core -> psel (frame blend) -> OSD overlay -> pixel_enhance -> gbc_color_lut -> ST7785 panel
```

- `hwmodel.py` is the bit-exact Python model of the RTL. Its stages follow the RTL one to one. Running it writes `preview/hwmodel_*.png`.
- The enhancer is switched on and off with the LCD color-correction menu item, the same bit as the color LUT. When it is off, pixels pass through unchanged (with the same delay).
- Output is delayed by 4 GB lines (about 0.4 ms). The sync signals are regenerated with the same delay, so the panel timing just shifts by 4 lines. The last 4 lines are flushed during vblank.
- Blending is done in linear light. The pixel goes to the color LUT as a linear value, so blended colors are not rounded to RGB666 before the LUT.
- Differences from the prototype:
  - Stripe dither is not detected; only the checker type is.
  - MLAA is not included. A version with it (commit c1e52e9) used 98% of the logic and all 56 BSRAM blocks, and did not route.
- The OSD (menu, battery, timer) now passes through the enhancer and the color LUT, so its colors are color-corrected too.

## Verification

```sh
python3 tools/dedither/verify_pe.py           # RTL vs hwmodel, 7 frames
python3 tools/dedither/verify_integration.py  # pixel_enhance -> color_correction -> panel master
```

- `verify_pe.py` drives GB-like timing with random stalls and compares every output pixel with `hwmodel.py`. All 7 frames (scenes, random, noise, disabled) are bit-exact.
- `verify_integration.py` checks the pixel the panel master actually reads out for each panel position, against `hwmodel` + the LUT. All checked frames match. The first frame after power-up is not checked: until its first vsync the stock panel scan free-runs, so that frame is read out of phase (as in the stock design).
- Requires iverilog and numpy. The design has not been tested on hardware yet.

## Resources (Gowin EDA V1.9.12.04, after place and route)

| | stock v18.14 | with de-dither + color LUT |
|---|---|---|
| Logic | 16,234 (71%) | 18,073 (79%) |
| Register | 8,525 (37%) | 10,046 (43%) |
| CLS | 88% | 90% |
| BSRAM | 44 / 56 | 52 / 56 |
| DSP | 11.5 / 28 | 15 / 28 |
| hclk Fmax (needs 16.777 MHz) | 22.9 MHz | 22.0 MHz |

Both builds route and meet timing on every clock.

Notes for changing the RTL:

- Routing is the limit. A variant at 85% logic / 95% CLS failed to route.
- The GW5A-25 has no LUTRAM: `syn_ramstyle = "distributed_ram"` silently becomes registers plus a large mux. Pack small buffers into a shared BSRAM instead.
- GW5A dual-port BSRAM does not support read-before-write.
- Short delay lines may be turned into BSRAM; `syn_srlstyle = "registers"` prevents it.
