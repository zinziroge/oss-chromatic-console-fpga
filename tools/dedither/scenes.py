"""Synthetic 160x144 RGB555 test scenes in the style of GBC-era pixel art.

All content is drawn here procedurally (no game assets). Each scene mixes
things a de-dither filter SHOULD blend (checkerboard / stripe dithering) with
things it must NOT touch (1-px detail, thin lines, text, lattices).

Colours are 5-bit per channel, arrays are [144, 160, 3] int64.
"""

import numpy as np

W, H = 160, 144


def c(r, g, b):
    return np.array([r, g, b], dtype=np.int64)


def checker(mask_h, mask_w, a, b, phase=0):
    yy, xx = np.mgrid[0:mask_h, 0:mask_w]
    m = ((xx + yy + phase) & 1).astype(bool)
    out = np.empty((mask_h, mask_w, 3), np.int64)
    out[:] = a
    out[m] = b
    return out


# 3x5 font, enough for a HUD line.
FONT = {
    "0": "111101101101111", "1": "010110010010111", "2": "111001111100111",
    "3": "111001111001111", "4": "101101111001001", "5": "111100111001111",
    "6": "111100111101111", "7": "111001010010010", "8": "111101111101111",
    "9": "111101111001111", "S": "111100111001111", "C": "111100100100111",
    "O": "111101101101111", "R": "110101110101101", "E": "111100111100111",
    "L": "100100100100111", "V": "101101101101010", " ": "000000000000000",
    "H": "101101111101101", "P": "111101111100100", "x": "000101010101000",
}


def text(img, s, x, y, col):
    for ch in s:
        bits = FONT[ch]
        for i, bit in enumerate(bits):
            if bit == "1":
                img[y + i // 3, x + i % 3] = col
        x += 4


def scene_outdoor():
    """Sky with dithered gradient bands, sun, mountains, grass, striped water,
    a diagonal fence lattice and a HUD."""
    img = np.zeros((H, W, 3), np.int64)
    sky = [c(6, 10, 24), c(10, 16, 28), c(16, 22, 30), c(24, 26, 31), c(31, 26, 18)]
    # bands: solid 10 rows, checker transition 6 rows
    y = 0
    for i in range(len(sky)):
        img[y:y + 10] = sky[i]
        y += 10
        if i + 1 < len(sky):
            img[y:y + 6] = checker(6, W, sky[i], sky[i + 1])
            y += 6
    # sun with checker-shaded lower half
    yy, xx = np.mgrid[0:H, 0:W]
    disc = (xx - 120) ** 2 + (yy - 30) ** 2 <= 14 ** 2
    img[disc] = c(31, 31, 22)
    shade = disc & (yy > 34) & (((xx + yy) & 1) == 1)
    img[shade] = c(31, 24, 10)
    # mountains: solid with checker shading on the right flank
    for x in range(W):
        top = int(60 + 18 * abs(((x / 40.0) % 2) - 1))
        img[top:96, x] = c(9, 12, 18)
        flank = ((x // 40) % 2 == 1)
        if flank:
            for yv in range(top, 96):
                if (x + yv) & 1:
                    img[yv, x] = c(5, 7, 12)
    # grass with random 1-px tufts (must stay crisp)
    rng = np.random.default_rng(1)
    img[96:112] = c(8, 20, 6)
    for _ in range(60):
        img[rng.integers(97, 111), rng.integers(0, W)] = c(16, 28, 10)
    # water: horizontal stripe dither between two blues + sparkles
    for yv in range(112, 136):
        img[yv] = c(4, 10, 22) if yv & 1 else c(8, 16, 28)
    for _ in range(25):
        img[rng.integers(112, 136), rng.integers(0, W)] = c(31, 31, 31)
    # diagonal lattice fence (intentional pattern, should survive)
    for yv in range(84, 112):
        for x in range(8, 64):
            if (x + yv) % 6 == 0 or (x - yv) % 6 == 0:
                img[yv, x] = c(20, 14, 8)
    # power line: 1-px shallow diagonal (about 1:5) across the sky
    for x in range(0, 100):
        img[36 + x // 5, x] = c(3, 3, 6)
    # HUD
    img[136:144] = c(2, 2, 4)
    text(img, "SCORE 0123", 2, 138, c(31, 31, 31))
    text(img, "Lx3", 130, 138, c(31, 20, 20))
    return img


def scene_indoor():
    """Room: brick wall, checkerboard shadow, a sprite with dithered shading,
    a 1-px chessboard rug (ambiguous!), and a dialogue box."""
    img = np.zeros((H, W, 3), np.int64)
    # bricks with 1-px mortar
    img[0:80] = c(22, 10, 6)
    for yv in range(0, 80):
        if yv % 5 == 4:
            img[yv] = c(14, 12, 12)
        else:
            off = 0 if (yv // 5) % 2 == 0 else 6
            for x in range(W):
                if (x + off) % 12 == 11:
                    img[yv, x] = c(14, 12, 12)
    # floor with checker-dithered gradient towards the wall
    img[80:144] = c(18, 14, 8)
    img[80:88] = checker(8, W, c(18, 14, 8), c(10, 7, 4))
    # checker "transparent shadow" under a table (very common GB trick)
    img[100:112, 20:70] = checker(12, 50, c(18, 14, 8), c(0, 0, 0))
    # rug: deliberate 1-px chessboard pattern in two strong colours
    img[96:120, 96:144] = checker(24, 48, c(28, 4, 6), c(31, 28, 10))
    # sprite: 16x24 figure, outlined, checker shading on the coat
    sx, sy = 72, 56
    body = np.zeros((24, 16), bool)
    body[0:7, 4:12] = True     # head
    body[7:19, 2:14] = True    # coat
    body[19:24, 4:7] = True    # legs
    body[19:24, 9:12] = True
    for yv in range(24):
        for x in range(16):
            if not body[yv, x]:
                continue
            if yv < 7:
                col = c(31, 22, 16)
            elif yv < 19:
                col = c(6, 12, 26)
                if x >= 9 and (x + yv) & 1:          # dithered shading
                    col = c(3, 6, 14)
            else:
                col = c(10, 6, 4)
            img[sy + yv, sx + x] = col
    # outline
    edge = body & ~(np.roll(body, 1, 0) & np.roll(body, -1, 0)
                    & np.roll(body, 1, 1) & np.roll(body, -1, 1))
    img[sy:sy + 24, sx:sx + 16][edge] = c(0, 0, 0)
    img[sy + 3, sx + 6] = img[sy + 3, sx + 9] = c(0, 0, 0)   # eyes
    # dialogue box
    img[122:144, 4:156] = c(31, 31, 31)
    img[122, 4:156] = img[143, 4:156] = c(0, 0, 0)
    img[122:144, 4] = img[122:144, 155] = c(0, 0, 0)
    text(img, "HELLO 2 SPRx", 10, 128, c(0, 0, 0))
    text(img, "LEVEL 7", 10, 135, c(6, 6, 20))
    return img


SCENES = {"outdoor": scene_outdoor, "indoor": scene_indoor}
