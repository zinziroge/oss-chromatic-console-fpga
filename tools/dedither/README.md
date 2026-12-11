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

## Notes for an FPGA implementation (not built yet)

- About 8 line buffers of 160 x 15 bit (~19 Kbit) plus comparators.
- The output is delayed by about 4 lines. The sync signals to the panel and the alignment with the previous frame used by frame blend (in PSRAM) must be redesigned to match.
- Doing the linear blend means feeding it into stage 1 or 2 of `gbc_color_lut` (degamma twice, then average).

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
- FPGA: horizontal runs can be found within one line buffer, but vertical runs are capped at `MAX_RUN_V` (8 rows) because each row costs a line buffer.
