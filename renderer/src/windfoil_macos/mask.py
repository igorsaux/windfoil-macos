"""CoreText's coverage mask: what happens to exact area coverage before it is drawn."""

from __future__ import annotations

import numpy as np


def to_bytes(coverage: np.ndarray) -> np.ndarray:
    """The 8-bit mask CoreText draws glyphs with, from exact area `coverage`.

    CoreGraphics truncates: a pixel of coverage `c` gets `floor(256 * c)`, and
    the 256 that full coverage would give is clamped to 255. Measured against
    CoreText's own masks in the `coverage` probe of `generator/probe.m`.
    CoreText's own coverage is off by a few hundredths of a level, so 4.3% of
    the partly covered pixels of the reference come out one level apart. Path
    fills round differently, `round(256 * c) - 1`, so a filled outline and the
    glyph drawn from it differ by a level here and there.
    """
    return np.clip(np.floor(256.0 * coverage), 0, 255).astype(np.uint8)
