"""macOS font smoothing: the dilation CoreText applies before it covers a glyph.

With font smoothing on — the macOS default — CoreGraphics grows every glyph
outline before rasterizing it, which is what makes light text on a dark
background look heavier. The radius depends on the size and on the ink's
luminance; the geometry is not a true offset but a shift of each monotone piece
of the outline along the axis it runs on, joined by straight bevels.

The radius and the bucket were measured in the `smoothing` probe of
`generator/probe.m`; the geometry follows the same probe. The mixed f32/f64
arithmetic is CoreGraphics' own: it decides how the shifted pieces land, so it
is kept as measured.
"""

from __future__ import annotations

import math
from collections.abc import Iterator, Sequence

from .coretext import f32
from .outline import Path

# The radius never exceeds this, the f32 literal 0.3 widened to f64.
MAX_RADIUS = 0.30000001192092896

Point = tuple[float, float]
Cubic = tuple[Point, Point, Point, Point]


def luminance_bucket(linear_rgb: tuple[float, float, float]) -> int:
    """The dilation bucket of an ink colour: linear luminance in quarters.

    Rec. 709 weights on linear sRGB, times four, rounded half up and clamped
    to 0..4. Alpha and the background take no part.
    """
    r, g, b = linear_rgb
    y = math.fma(b, 0.0722, math.fma(r, 0.2126, g * 0.7152))

    return int(min(4.0, max(0.0, math.floor(y * 4.0 + 0.5))))


def radius(ppem: float, bucket: int) -> float:
    """How far a glyph grows at `ppem` pixels when drawn in an ink of `bucket`."""
    growth = math.fma(min(bucket, 4) * 0.25, 0.010000000000000002, 0.0058)

    return min(growth * ppem, MAX_RADIUS)


def srgb_to_linear(value: float) -> float:
    """The linear light level an sRGB-encoded component stands for."""
    return value / 12.92 if value <= 0.04045 else ((value + 0.055) / 1.055) ** 2.4


def ink_radius(ink: Sequence[float], ppem: float) -> float:
    """How far glyphs of `ppem` pixels grow when drawn in an sRGB `ink`."""
    linear = tuple(srgb_to_linear(component) for component in ink)

    return radius(ppem, luminance_bucket(linear))


def _lerp(a: Point, b: Point, t: float) -> Point:
    return (math.fma(b[0] - a[0], t, a[0]), math.fma(b[1] - a[1], t, a[1]))


def _split(p: Cubic, t: float) -> tuple[Cubic, Cubic]:
    """De Casteljau at `t`, fused as CoreGraphics does it."""
    a = _lerp(p[0], p[1], t)
    b = _lerp(p[1], p[2], t)
    c = _lerp(p[2], p[3], t)
    d = _lerp(a, b, t)
    e = _lerp(b, c, t)
    f = _lerp(d, e, t)

    return (p[0], a, d, f), (f, e, c, p[3])


def _roots(p: Cubic, axis: int) -> tuple[float | None, float | None]:
    """Where a cubic turns along `axis`, as CoreGraphics computes it.

    The second root divides the y delta of the first control leg whatever the
    axis; CoreGraphics does the same, and the x split inherits it.
    """
    valid = lambda t: t if math.isfinite(t) and 1e-10 <= t <= 0.9999999999 else None
    p0, p1, p2, p3 = (v[axis] for v in p)
    a = math.fma(p1 - p2, 3.0, p3 - p0)
    b = math.fma(p1, -2.0, p0 + p2)
    disc = math.fma(p0 - p1, p3, math.fma(p2, p2 - p0, (p1 - p2) * p1))

    if disc < 0.0:
        return (None, None)

    if a == 0.0:
        if b == 0.0:
            return (None, None)

        return (valid((p0 - p1) * 0.5 / b), None)

    if b == 0.0 and disc == 0.0:
        return (None, None)

    q = -math.fma(-1.0 if b < 0.0 else 1.0, math.sqrt(disc), b)
    first = valid(q / a)
    second = valid((p[1][1] - p[0][1]) / q)

    if first is None and second is None:
        return (None, None)

    if first is None or second is None:
        return (first if first is not None else second, None)

    low, high = (second, first) if first > second else (first, second)

    return (low, None) if abs(high - low) < 1e-12 else (low, high)


def _monotone_parts(p: Cubic, axis: int) -> Iterator[Cubic]:
    """The pieces of `p` that run one way along `axis`."""
    prev = 0.0
    rest = p

    for t in _roots(p, axis):
        if t is None:
            continue

        head, rest = _split(rest, (t - prev) / (1.0 - prev))
        prev = t

        yield head

    yield rest


def _curve_area(p: Cubic) -> float:
    """The signed area a cubic sweeps, in its exact polynomial form."""
    a = [[0.0, 0.0] for _ in range(4)]

    for k in (0, 1):
        a[0][k] = p[0][k]
        a[1][k] = 3.0 * (p[1][k] - p[0][k])
        a[2][k] = 3.0 * (p[0][k] - 2.0 * p[1][k] + p[2][k])
        a[3][k] = -p[0][k] + 3.0 * p[1][k] - 3.0 * p[2][k] + p[3][k]

    area = 0.0

    for i in range(4):
        for j in range(1, 4):
            area += (a[i][0] * a[j][1] - a[i][1] * a[j][0]) * j / (i + j)

    return area


def _signed_area(path: Path) -> float:
    area = 0.0
    prev = (0.0, 0.0)
    first = prev

    for command in path:
        kind = command[0]

        if kind == "M":
            prev = first = command[1]
        elif kind == "L":
            area += prev[0] * command[1][1] - command[1][0] * prev[1]
            prev = command[1]
        elif kind == "Q":
            control, to = command[1], command[2]
            area += _curve_area(
                (
                    prev,
                    _lerp(prev, control, 2.0 / 3.0),
                    _lerp(to, control, 2.0 / 3.0),
                    to,
                )
            )
            prev = to
        elif kind == "C":
            area += _curve_area((prev, command[1], command[2], command[3]))
            prev = command[3]
        elif kind == "Z":
            area += prev[0] * first[1] - first[0] * prev[1]
            prev = first

    return area


def _reverse_contours(path: Path) -> Path:
    """Every contour walked backwards, so the path has positive signed area."""
    out: Path = []
    segments: list[tuple[Point, tuple]] = []
    start = cur = (0.0, 0.0)

    def flush(end: Point) -> None:
        if not segments:
            return

        out.append(("M", end))

        for begin, command in reversed(segments):
            if command[0] == "Q":
                out.append(("Q", command[1], begin))
            elif command[0] == "C":
                out.append(("C", command[2], command[1], begin))
            else:
                out.append(("L", begin))

        out.append(("Z",))
        segments.clear()

    for command in path:
        kind = command[0]

        if kind == "M":
            flush(cur)
            start = cur = command[1]
        elif kind == "Z":
            flush(cur)
            cur = start
        else:
            segments.append((cur, command))
            cur = command[-1]

    flush(cur)

    return out


class _Dilator:
    """Shifts each monotone piece along the axis it runs on and bevels the joints."""

    def __init__(self, dx: float, dy: float) -> None:
        self.out: Path = []
        self.cur: Point = (0.0, 0.0)
        self.first: Point = (0.0, 0.0)
        self.started = False
        self.dx = f32(dx)
        self.dy = f32(dy)

    def emit(self, to: Point, controls: tuple[Point, Point] | None) -> None:
        def sign(value: float) -> float:
            return 1.0 if value > 0.0 else (-1.0 if value < 0.0 else 0.0)

        delta_x = f32(to[0] - self.cur[0])
        delta_y = f32(to[1] - self.cur[1])
        sx = f32(sign(delta_y) * self.dx)
        sy = f32(-sign(delta_x) * self.dy)

        # Sides move by the radius, tops by twice it, bottoms stay, and the
        # whole glyph gains `dy` in y.
        start = (
            f32(f32(f32(self.cur[0]) + sx) + 0.0),
            f32(f32(f32(self.cur[1]) + sy) + self.dy),
        )
        self.out.append(("L", start) if self.started else ("M", start))
        self.started = True

        def shift(point: Point) -> Point:
            return (sx + point[0] + 0.0, sy + point[1] + self.dy)

        if controls is None:
            self.out.append(("L", shift(to)))
        else:
            self.out.append(("C", shift(controls[0]), shift(controls[1]), shift(to)))

        self.cur = (f32(to[0]), f32(to[1]))

    def close(self) -> None:
        if not self.started:
            return

        self.emit(self.first, None)
        self.out.append(("Z",))
        self.started = False

    def cubic(self, p: Cubic) -> None:
        for x_part in _monotone_parts(p, 0):
            for part in _monotone_parts(x_part, 1):
                self.emit(part[3], (part[1], part[2]))


def dilate(path: Path, dx: float, dy: float) -> Path:
    """The outline grown by radii `dx` and `dy`, as CoreGraphics grows it.

    Quadratics become cubics, cubics are cut at their x and then y extrema,
    and every monotone piece is shifted by the sign of its direction. Pieces
    are joined by straight bevels, which can overlap at concave corners.
    """
    if _signed_area(path) < 0.0:
        path = _reverse_contours(path)

    dilator = _Dilator(dx, dy)

    for command in path:
        kind = command[0]

        if kind == "M":
            dilator.close()
            dilator.cur = dilator.first = (f32(command[1][0]), f32(command[1][1]))
        elif kind == "L":
            dilator.emit(command[1], None)
        elif kind == "Q":
            control, to = command[1], command[2]
            scaled = (f32(2.0 * control[0] / 3.0), f32(2.0 * control[1] / 3.0))
            cur = dilator.cur
            first = (
                f32(f32(cur[0]) / 3.0 + scaled[0]),
                f32(f32(cur[1]) / 3.0 + scaled[1]),
            )
            second = (to[0] / 3.0 + scaled[0], to[1] / 3.0 + scaled[1])
            dilator.cubic((cur, first, second, to))
        elif kind == "C":
            dilator.cubic((dilator.cur, command[1], command[2], command[3]))
        elif kind == "Z":
            dilator.close()

    dilator.close()

    return dilator.out
