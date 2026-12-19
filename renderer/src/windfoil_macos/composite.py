"""Blending a coverage mask over a background the way CoreGraphics does.

CoreGraphics composites a glyph mask on an 8-bit sRGB canvas in 8.8 fixed
point. Each of the two terms, the ink seen through the mask and the background
seen through its complement, is scaled by 257/256 rather than 256/255 and
rounded up; the sum is truncated to 8 bits:

    x = ink * mask
    y = background * (255 - mask)
    out = (x + (x >> 8) + 1 + y + (y >> 8) + 1) >> 8

The scale is why the result leaves the exact blend, `floor((x + y) / 255)`, by
a level wherever the exact value sits 1/255 under a whole number: the scaled
terms land just above or just below that number depending on their size, and
CoreGraphics follows them. A pure black ink is composited without the ink term
at all, which moves the same pixels the other way. Both rules were measured
against CoreText's own output: every 8-bit mask against 196 pairs of colours on
path fills, and glyph masks against 256 backgrounds for eleven inks.

A 16-bit canvas keeps the scale exact and rounds each term to the nearest
16-bit value instead:

    out = round(ink16 * mask / 255) + round(background16 * (255 - mask) / 255)

CoreGraphics documents the blend itself as source-over (`CGBlendMode.normal`,
https://developer.apple.com/documentation/coregraphics/cgblendmode/normal); the
fixed-point form above is not documented anywhere and was measured.

LCD subpixel rendering never switches on for these canvases: a grey ink gives
three equal channels (`flags` probe of `generator/probe.m`).
"""

from __future__ import annotations

import math
from collections.abc import Sequence

import numpy as np


def encode8(component: float) -> int:
    """The 8-bit value CoreGraphics stores for a colour component."""
    return math.floor(255.0 * component + 0.5)


def encode16(component: float) -> int:
    """The 16-bit value CoreGraphics stores for a colour component."""
    return math.floor(65535.0 * component + 0.5)


def blend8(
    mask: np.ndarray | int, background: np.ndarray | int, ink: np.ndarray | int
) -> np.ndarray:
    """One channel of an 8-bit canvas under a coverage `mask`.

    The three arguments broadcast against each other. This is the rule for
    every ink but black; `composite8` decides which rule a canvas gets.
    """
    m = np.asarray(mask, dtype=np.int64)
    x = np.asarray(ink, dtype=np.int64) * m
    y = np.asarray(background, dtype=np.int64) * (255 - m)

    return ((x + (x >> 8) + 1 + y + (y >> 8) + 1) >> 8).astype(np.uint8)


def composite8(
    mask: np.ndarray, background: Sequence[float], ink: Sequence[float]
) -> np.ndarray:
    """An 8-bit sRGB canvas with a coverage `mask` blended over a flat colour.

    `mask` is `(height, width)` of 8-bit coverage, `background` and `ink` are
    three sRGB components in `[0, 1]`. Returns premultiplied RGBA, the layout of
    a `kCGImageAlphaPremultipliedLast` bitmap.
    """
    m = np.asarray(mask, dtype=np.int64)
    ink8 = [encode8(component) for component in ink]
    black = all(component == 0 for component in ink8)
    canvas = np.empty(m.shape + (4,), dtype=np.uint8)

    for channel in range(3):
        y = encode8(background[channel]) * (255 - m)
        total = y + (y >> 8) + 1

        if not black:
            x = ink8[channel] * m
            total = total + x + (x >> 8) + 1

        canvas[..., channel] = total >> 8

    canvas[..., 3] = 255

    return canvas


def blend16(
    mask: np.ndarray | int, background: np.ndarray | int, ink: np.ndarray | int
) -> np.ndarray:
    """One channel of a 16-bit canvas under a coverage `mask`."""
    m = np.asarray(mask, dtype=np.int64)
    x = np.asarray(ink, dtype=np.int64) * m
    y = np.asarray(background, dtype=np.int64) * (255 - m)

    return ((2 * x + 255) // 510 + (2 * y + 255) // 510).astype(np.uint16)


def composite16(
    mask: np.ndarray, background: Sequence[float], ink: Sequence[float]
) -> np.ndarray:
    """A 16-bit sRGB canvas with a coverage `mask` blended over a flat colour.

    The arguments and the layout are those of `composite8`, at 16 bits.
    """
    m = np.asarray(mask, dtype=np.int64)
    canvas = np.empty(m.shape + (4,), dtype=np.uint16)

    for channel in range(3):
        x = encode16(ink[channel]) * m
        y = encode16(background[channel]) * (255 - m)
        canvas[..., channel] = (2 * x + 255) // 510 + (2 * y + 255) // 510

    canvas[..., 3] = 65535

    return canvas
