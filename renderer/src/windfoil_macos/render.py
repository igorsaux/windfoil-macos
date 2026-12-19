"""From CoreText's outlines to pixels: one text run through the whole pipeline."""

from __future__ import annotations

from collections.abc import Sequence

import numpy as np

from . import geometry, outline, pipeline
from .coretext import place_pen
from .coverage import coverage
from .hinting import Metrics
from .mask import to_bytes
from .outline import Path
from .smoothing import ink_radius

Colour = tuple[float, float, float]


def glyph_mask(
    path: Path,
    pen: tuple[float, float],
    ppem: float,
    width: int,
    height: int,
    radius: float = 0.0,
    metrics: Metrics | None = None,
) -> np.ndarray:
    """The 8-bit coverage mask of one glyph drawn at `pen`.

    `path` is the glyph's outline at `ppem` pixels, `pen` is where CoreText
    puts it, `radius` the font smoothing radius and `metrics` the hinter's
    metrics, None for a font the hinter leaves alone.
    """
    flat = pipeline.prepare(path, pen, ppem, radius, metrics)
    pieces = geometry.monotone_pieces(outline.quads(flat))

    return to_bytes(coverage(pieces, width, height))


def text_mask(
    outlines: Sequence[Path],
    pens: Sequence[tuple[float, float]],
    ppem: float,
    width: int,
    height: int,
    ink: Colour,
    smoothing: bool,
    quantize: bool,
    metrics: Metrics | None = None,
) -> np.ndarray:
    """The mask of a run of glyphs on a `width` by `height` canvas.

    `outlines` and `pens` hold one entry per glyph, and an empty outline draws
    nothing. Each glyph is drawn on its own and the darkest pixel is kept,
    which is what CoreText's glyph cache does as long as glyphs do not
    overlap. `pens` are the pens asked for: `quantize` says whether CoreText
    cuts them down to its own subpixel grid first.
    """
    radius = ink_radius(ink, ppem) if smoothing else 0.0
    mask = np.zeros((height, width), dtype=np.uint8)

    for path, pen in zip(outlines, pens, strict=True):
        if not path:
            continue

        placed = place_pen(pen, ppem, quantize)
        glyph = glyph_mask(path, placed, ppem, width, height, radius, metrics)
        np.maximum(mask, glyph, out=mask)

    return mask
