"""The stages CoreGraphics runs a glyph outline through, in the order it runs them.

A glyph drawn at a pen that is not on a whole pixel goes through six stages:

1. the outline is rounded to f32 and moved by the fractional part of the x pen;
2. font smoothing grows it (`smoothing.dilate`);
3. the autohinter maps y at whole sizes 7 to 18 px (`hinting.autohint`);
4. the whole y pen is added;
5. curves are flattened (`coretext.flatten`);
6. the whole-pixel part of the x pen is added.

Each stage rounds differently, so the order decides the pixels. On the 1536
smoothing-on masks of the `smoothscan` probe in `generator/probe.m` this order
leaves 730 pixels over one level; adding the y pen before the dilation leaves
1894, splitting the y pen around the flattening 1067, and adding the whole x
pen before the flattening 2747. Flattening sees x in f32 with the subpixel
phase in it and y in f64 with the pen added, which is what makes its halving
decisions match CoreText's on curves that sit on the tolerance
(`coretext.flatten`). The dilation sees y without the pen. The hinter needs a
baseline on a whole pixel, so a glyph at a fractional y pen is drawn as if it
had no hinter.

What is left with smoothing on is at the ends of contours: the dilation leaves
degenerate pieces there that CoreGraphics lands in other places than this port
does. On the reference that is 2290 pixels over one level in 469 of the 854
smoothing-on cases, 46 levels at most; `windfoil_macos.verify` measures it.
"""

from __future__ import annotations

import math

from . import hinting, outline, smoothing
from .coretext import f32, flatten
from .hinting import Metrics
from .outline import Path


def prepare(
    path: Path,
    pen: tuple[float, float],
    ppem: float,
    radius: float = 0.0,
    metrics: Metrics | None = None,
) -> Path:
    """The flattened outline of a glyph drawn at `pen`, in device pixels.

    `path` is the glyph's outline at the size it is drawn at, in the glyph's own
    space; `pen` is where CoreText puts it after subpixel quantization; `ppem`
    is that size in device pixels; `radius` the smoothing radius, zero when font
    smoothing is off; and `metrics` the font's hinter metrics, None for a font
    the hinter leaves alone.
    """
    origin_x = math.floor(pen[0])
    phase = pen[0] - origin_x

    # CoreGraphics keeps the outline in f32 and adds the phase in f64, so the sum
    # is not rounded back: rounding it here moves the degenerate pieces the
    # dilation leaves at a contour's ends (927 pixels over one level instead of
    # 730 on the `smoothscan` probe). Flattening rounds x again.
    shifted = outline.transform(
        path, lambda point: (f32(point[0]) + phase, f32(point[1]))
    )

    if radius > 0.0:
        shifted = smoothing.dilate(shifted, radius, radius)

    if metrics is not None and pen[1] == math.floor(pen[1]):
        transform = hinting.autohint(metrics, ppem, radius)

        if transform is not None:
            shifted = hinting.apply(shifted, transform)

    shifted = outline.transform(shifted, lambda point: (point[0], point[1] + pen[1]))

    return outline.translate(flatten(shifted), origin_x, 0.0)
