"""CoreGraphics' autohinter for small sizes: a piecewise-linear map of y.

CoreGraphics does not run a font's TrueType instructions. At whole sizes 7 to
18 px, with an upright em matrix and a baseline on a whole pixel, it maps every
point's y through a piecewise-linear transform that lands the x-height and the
cap height on whole pixels. Everything between them is scaled or shifted to
join the two, and points below the stem and above the font's bounding box keep
their distance. The transform runs after font smoothing and before flattening.

The shape of the transform and its constants follow Rune's port of it
(https://github.com/anomalyco/rune, `crates/rune-text-raster/src/raster/macos/hint.rs`,
MIT), which measured CoreGraphics on macOS 15.3. The `sizes` probe of
`generator/probe.m` and the reference's whole-size cases check the result
against CoreText's own masks on this machine.
"""

from __future__ import annotations

import math
from dataclasses import dataclass

from . import outline
from .outline import Path

# Whole sizes in this range are hinted, and only those.
MIN_PPEM = 7.0
MAX_PPEM = 18.0

# The targets are picked at a radius that does not depend on the ink.
REFERENCE_GROWTH = 0.015125
REFERENCE_LIMIT = 0.3


@dataclass(frozen=True)
class Metrics:
    """What the hinter reads from a font, in font units.

    `x_height` and `cap_height` are the tops of the 'o' and 'X' outlines at the
    variation the glyphs are drawn with, not the OS/2 fields; `max_y` is the top
    of the font bounding box (`head.yMax`); `stem_height` is the stem height
    CoreGraphics' font descriptor reports, which is zero for most faces.
    """

    upem: float
    x_height: float
    cap_height: float
    max_y: float
    stem_height: float = 0.0


@dataclass(frozen=True)
class Transform:
    """The map of y: four knots, their images and three slopes.

    Below `lo` a point keeps its y. From `lo` to `x` (the x-height) y grows by
    `s1` to reach `xt`; from `x` to `middle` it grows by `s2` to reach `mt`;
    from `middle` to `cap` it is shifted, landing on `ct` at the cap height; and
    above the cap height it grows by `s3`.
    """

    lo: float
    x: float
    xt: float
    middle: float
    mt: float
    cap: float
    ct: float
    s1: float
    s2: float
    s3: float

    def apply(self, y: float) -> float:
        """The hinted y of a point at `y`."""
        if y < self.lo:
            return y

        if y <= self.x:
            return math.fma(y - self.lo, self.s1, self.lo)

        if y <= self.middle:
            return math.fma(y - self.x, self.s2, self.xt)

        if y <= self.cap:
            return y + (self.mt - self.middle)

        return math.fma(y - self.cap, self.s3, self.ct)


def eligible(ppem: float) -> bool:
    """Whether CoreGraphics hints glyphs of `ppem` device pixels."""
    return MIN_PPEM <= ppem <= MAX_PPEM and ppem.is_integer()


def _slope(a: float, b: float) -> float:
    return 0.0 if b == 0.0 else a / b


def _round_half_up(value: float) -> float:
    return math.trunc(value + 0.5)


def _eval(
    metrics: Metrics, scale: float, d: float, x_target: float, cap_target: float
) -> Transform:
    """The transform that lands the x-height on `x_target` and the cap on `cap_target`.

    `d` is the smoothing radius the outline has already grown by, which the
    knots are measured from: the hinter sees the grown outline.
    """
    stem = (
        min(
            metrics.cap_height if metrics.stem_height == 0.0 else metrics.stem_height,
            metrics.x_height * 0.333,
            (metrics.cap_height - metrics.x_height) * 0.5,
        )
        * scale
    )
    lo = stem + d
    x = math.fma(metrics.x_height, scale, d)
    xt = x_target - d
    cap = math.fma(metrics.cap_height, scale, d)
    ct = cap_target - d
    middle = metrics.cap_height * scale - stem - d
    mt = math.fma(-2.0, d, ct - stem)
    top = math.fma(metrics.max_y, scale, d)
    s1 = _slope(xt - lo, x - lo)
    s2 = _slope(mt - xt, middle - x)
    s3 = _slope(top - ct, top - cap)

    # A cap height that would squash the band between the x-height and the
    # stem is left where it is.
    if s2 < 0.75 or s2 - s1 > 0.3:
        ct = cap
        mt = math.fma(-2.0, d, cap - stem)
        s2 = _slope(mt - xt, middle - x)
        s3 = 1.0

    return Transform(
        lo=lo,
        x=x,
        xt=xt,
        middle=middle,
        mt=mt,
        cap=cap,
        ct=ct,
        s1=s1,
        s2=s2,
        s3=s3,
    )


def _cost(
    metrics: Metrics, scale: float, reference: float, x_target: float, cap_target: float
) -> float:
    """How far a pair of targets bends the two lower bands away from a plain shift."""
    total = 0.0

    for d in (reference, 0.0):
        candidate = _eval(metrics, scale, d, x_target, cap_target)
        total += abs(candidate.s1 - 1.0) + abs(candidate.s2 - 1.0)

    return total


def autohint(metrics: Metrics, ppem: float, d: float) -> Transform | None:
    """The transform for smoothing radius `d` at `ppem`, or None when there is none.

    A size outside the hinted range, a font without distinct x-height and cap
    height, and a pair of heights that would need a band squeezed to nothing
    all leave the outline alone.
    """
    if not eligible(ppem) or metrics.x_height == metrics.cap_height:
        return None

    scale = ppem / metrics.upem
    reference = min(ppem * REFERENCE_GROWTH, REFERENCE_LIMIT)
    x_target = _round_half_up(math.fma(metrics.x_height, scale, 2.0 * reference))
    cap_target = _round_half_up(math.fma(metrics.cap_height, scale, 2.0 * reference))
    plain_x = _round_half_up(metrics.x_height * scale)
    plain_cap = _round_half_up(metrics.cap_height * scale)

    # Rounding with the radius's help can land a height a pixel off; that is
    # kept only while it bends the outline less than the plain rounding does.
    if plain_x != x_target and _cost(
        metrics, scale, reference, x_target, cap_target
    ) > (_cost(metrics, scale, reference, plain_x, plain_cap)):
        x_target, cap_target = plain_x, plain_cap

    transform = _eval(metrics, scale, d, x_target, cap_target)

    if metrics.x_height / metrics.cap_height > 0.85 and transform.s2 < 0.33:
        return None

    return transform


def apply(path: Path, transform: Transform) -> Path:
    """The path with every point's y moved through `transform`."""
    return outline.transform(path, lambda point: (point[0], transform.apply(point[1])))
