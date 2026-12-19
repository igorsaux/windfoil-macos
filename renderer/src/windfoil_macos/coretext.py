"""What CoreText does to a glyph outline before its coverage is computed.

Each stage here is a step of CoreGraphics' glyph pipeline. The measurements
behind them are in the `generator/probe.m` probes and the reference tests.

The outline is flattened with x in f32, the subpixel phase included, and with
y in f64, the pen already added. Rounding y to f32 as well changes the
decision on a curve whose second difference sits on the tolerance: the `S` of
Google Sans Code at 20 px on a whole pen comes out flat where CoreText halves
it. Leaving x in f64 changes the decision the other way: the `o` of Google Sans
at 32 px with an x phase of 15/16 comes out halved where CoreText leaves it
flat.
"""

from __future__ import annotations

import math

import numpy as np

from .outline import Path

# CoreGraphics' flattening tolerances (`aa_create`): a piece is flat when the
# squared second difference of its control polygon is within the tolerance on
# both axes. The cubic tolerance is the quadratic one over nine, the ratio of
# the second differences of a quadratic and of its degree-elevated cubic, so
# both describe the same 0.2 px deviation from the chord.
QUAD_FLATNESS = 0.6400000000000001
CUBIC_FLATNESS = 0.07111111111111111

# Subdivision stops beyond this depth.
MAX_DEPTH = 22

# A pen less than this far under a point of the subpixel grid lands on that
# point, not on the one below it.
PEN_TOLERANCE = 0.001

# The grid the pen lands on when subpixel quantization is off.
FREE_STEPS = 128


def f32(value: float) -> float:
    """`value` rounded to single precision, as CoreGraphics stores coordinates."""
    return float(np.float32(value))


def pen_steps(ppem: float) -> int:
    """How many subpixel steps CoreText gives the x pen at `ppem` device pixels.

    Five steps up to 100/12 px, then four up to 100/9, three up to 100/6, two
    up to 100/3 and one above that. The thresholds are exact: a size of 100/9
    already gets three steps. Measured in the `pensteps` and `penthresholds`
    probes of `generator/probe.m`.
    """
    for steps in range(1, 5):
        if 3.0 * steps * ppem >= 100.0:
            return steps

    return 5


def pen_steps_y(ppem: float) -> int:
    """How many subpixel steps CoreText gives the y pen at `ppem` device pixels.

    Two at the sizes that get five x steps, one at every other size. Measured
    in the `ygrid` and `yquant` probes: the y pen lands on half pixels up to
    100/12 px and on whole pixels from there on.
    """
    return 2 if pen_steps(ppem) == 5 else 1


def _cut(value: float, steps: int) -> float:
    """The point of a `steps` grid a pen at `value` lands on.

    A pen that is less than `PEN_TOLERANCE` under a point of the grid counts
    as that point: pens add up in floating point, and a position a hair under
    a whole pixel is a whole pixel.
    """
    return math.floor((value + PEN_TOLERANCE) * steps) / steps


def quantize_pen(pen: tuple[float, float], ppem: float) -> tuple[float, float]:
    """Where CoreText really puts a glyph asked to draw at `pen`.

    With subpixel quantization on, the x pen is cut down to a multiple of
    1 / `pen_steps` and the y pen to a multiple of 1 / `pen_steps_y`. With it
    off, both pens still land on a grid, a finer one of 1 / `FREE_STEPS`.
    Measured in the `penround` and `penphase` probes.
    """
    return (
        _cut(pen[0], pen_steps(ppem)),
        _cut(pen[1], pen_steps_y(ppem)),
    )


def place_pen(
    pen: tuple[float, float], ppem: float, quantize: bool
) -> tuple[float, float]:
    """Where CoreText puts a glyph asked to draw at `pen`, quantization or not."""
    if quantize:
        return quantize_pen(pen, ppem)

    return (_cut(pen[0], FREE_STEPS), _cut(pen[1], FREE_STEPS))


def _point(p) -> tuple[float, float]:
    return (f32(p[0]), p[1])


def _lerp(a: float, b: float) -> float:
    """The midpoint of `a` and `b` the way CoreGraphics computes it (fused)."""
    return math.fma(b - a, 0.5, a)


def _midpoint(a: tuple[float, float], b: tuple[float, float]) -> tuple[float, float]:
    return (_lerp(a[0], b[0]), _lerp(a[1], b[1]))


def _flat_quad(p0, p1, p2, depth: int, out: Path) -> None:
    flat = all((p0[k] + p2[k] - 2.0 * p1[k]) ** 2 <= QUAD_FLATNESS for k in (0, 1))

    if flat or depth > MAX_DEPTH:
        out.append(("L", p2))
        return

    a = _midpoint(p0, p1)
    b = _midpoint(p1, p2)
    m = _midpoint(a, b)

    _flat_quad(p0, a, m, depth + 1, out)
    _flat_quad(m, b, p2, depth + 1, out)


def _flat_cubic(p0, p1, p2, p3, depth: int, out: Path) -> None:
    flat = all(
        (p0[k] + p2[k] - 2.0 * p1[k]) ** 2 <= CUBIC_FLATNESS
        and (p1[k] + p3[k] - 2.0 * p2[k]) ** 2 <= CUBIC_FLATNESS
        for k in (0, 1)
    )

    if flat or depth > MAX_DEPTH:
        out.append(("L", p3))
        return

    a = _midpoint(p0, p1)
    b = _midpoint(p1, p2)
    c = _midpoint(p2, p3)
    d = _midpoint(a, b)
    e = _midpoint(b, c)
    m = _midpoint(d, e)

    _flat_cubic(p0, a, d, m, depth + 1, out)
    _flat_cubic(m, e, c, p3, depth + 1, out)


def flatten(path: Path) -> Path:
    """The path as moves, lines and closes only, as CoreGraphics flattens it.

    x is rounded to f32 first, y is taken as it comes; curves are then halved
    in f64 until every piece is flat enough, and each accepted piece becomes
    the line to its endpoint. `path` is the outline in the glyph's own space
    at the size it is drawn at; add the pen offset to the result.
    """
    out: Path = []
    current = (0.0, 0.0)
    start = (0.0, 0.0)

    for command in path:
        kind = command[0]

        if kind == "M":
            current = start = _point(command[1])
            out.append(("M", current))
        elif kind == "L":
            current = _point(command[1])
            out.append(("L", current))
        elif kind == "Q":
            _flat_quad(current, _point(command[1]), _point(command[2]), 0, out)
            current = _point(command[2])
        elif kind == "C":
            _flat_cubic(
                current,
                _point(command[1]),
                _point(command[2]),
                _point(command[3]),
                0,
                out,
            )
            current = _point(command[3])
        elif kind == "Z":
            out.append(("Z",))
            current = start
        else:
            raise ValueError(f"unknown path command {kind!r}")

    return out
