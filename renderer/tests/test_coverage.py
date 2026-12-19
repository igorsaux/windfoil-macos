"""The CPU port of Windfoil's integral against independent references."""

from __future__ import annotations

import numpy as np

from windfoil_macos.coverage import coverage
from windfoil_macos.geometry import monotone_pieces
from windfoil_macos.outline import quads


def _clip(poly: list, axis: int, bound: float, keep_greater: bool) -> list:
    """Sutherland-Hodgman against one axis-aligned half-plane."""
    out = []

    for i in range(len(poly)):
        a, b = poly[i], poly[(i + 1) % len(poly)]
        ina = (a[axis] >= bound) if keep_greater else (a[axis] <= bound)
        inb = (b[axis] >= bound) if keep_greater else (b[axis] <= bound)

        if ina:
            out.append(a)

        if ina != inb:
            t = (bound - a[axis]) / (b[axis] - a[axis])
            out.append(a + t * (b - a))

    return out


def _area(poly: list) -> float:
    if len(poly) < 3:
        return 0.0

    p = np.asarray(poly)
    x, y = p[:, 0], p[:, 1]

    return 0.5 * abs(np.dot(x, np.roll(y, -1)) - np.dot(y, np.roll(x, -1)))


def polygon_coverage(poly: np.ndarray, width: int, height: int) -> np.ndarray:
    """Exact coverage of a simple polygon: clip it to every pixel, take the area."""
    out = np.zeros((height, width))

    for y in range(height):
        for x in range(width):
            p = _clip(poly, 0, x, True)
            p = _clip(p, 0, x + 1, False)
            p = _clip(p, 1, y, True)
            p = _clip(p, 1, y + 1, False)
            out[y, x] = _area(p)

    return out


def star_polygon(rng, cx: float, cy: float, r: float, n: int) -> np.ndarray:
    """A simple polygon: `n` vertices at sorted angles with random radii."""
    angles = np.sort(rng.uniform(0, 2 * np.pi, n))
    radii = r * rng.uniform(0.3, 1.0, n)

    return np.stack([cx + radii * np.cos(angles), cy + radii * np.sin(angles)], axis=1)


def _polygon_path(poly: np.ndarray) -> list:
    return [("M", tuple(poly[0]))] + [("L", tuple(p)) for p in poly[1:]] + [("Z",)]


def test_polygon_matches_clipped_area() -> None:
    rng = np.random.default_rng(7)

    for _ in range(6):
        poly = star_polygon(rng, 8.3, 7.6, 6.0, 9)
        got = coverage(monotone_pieces(quads(_polygon_path(poly))), 16, 16)
        want = polygon_coverage(poly, 16, 16)

        assert np.abs(got - want).max() < 1e-9


def test_shape_clipped_by_the_canvas() -> None:
    poly = np.array([[-4.0, 2.0], [20.0, 2.0], [20.0, 9.0], [-4.0, 9.0]])
    got = coverage(monotone_pieces(quads(_polygon_path(poly))), 12, 12)
    want = polygon_coverage(poly, 12, 12)

    assert np.abs(got - want).max() < 1e-9


def _point_coverage(
    qs: np.ndarray, width: int, height: int, samples: int
) -> np.ndarray:
    """Box filter by point sampling the nonzero winding of flattened quads."""
    segs = []

    for q in qs:
        t = np.linspace(0, 1, 65)[:, None]
        pts = (1 - t) ** 2 * q[0] + 2 * t * (1 - t) * q[1] + t**2 * q[2]
        segs.append(np.stack([pts[:-1], pts[1:]], axis=1))

    segs = np.concatenate(segs)
    offs = (np.arange(samples) + 0.5) / samples
    xs = (np.arange(width)[:, None] + offs[None, :]).ravel()
    ys = (np.arange(height)[:, None] + offs[None, :]).ravel()
    px, py = np.meshgrid(xs, ys)
    px, py = px.ravel(), py.ravel()
    winding = np.zeros(px.shape, dtype=np.int32)

    for a, b in segs:
        lo, hi = min(a[1], b[1]), max(a[1], b[1])
        cross = (py >= lo) & (py < hi)

        if not cross.any():
            continue

        t = (py[cross] - a[1]) / (b[1] - a[1])
        x = a[0] + t * (b[0] - a[0])
        winding[cross] += np.where(x > px[cross], 1 if b[1] > a[1] else -1, 0)

    inside = (winding != 0).reshape(height, samples, width, samples)

    return inside.mean(axis=(1, 3))


def test_quads_match_point_sampling() -> None:
    cx, cy, r = 8.2, 8.7, 6.4
    k = np.arange(8) * (np.pi / 4)
    pts = np.stack([cx + r * np.cos(k), cy + r * np.sin(k)], axis=1)
    path = [("M", tuple(pts[0]))]

    for i in range(8):
        a, b = pts[i], pts[(i + 1) % 8]
        mid = (a + b) / 2
        ctrl = mid + (mid - np.array([cx, cy])) * 0.4
        path.append(("Q", tuple(ctrl), tuple(b)))

    path.append(("Z",))
    qs = monotone_pieces(quads(path))
    got = coverage(qs, 16, 16)
    want = _point_coverage(qs, 16, 16, 48)

    assert np.abs(got - want).max() < 0.02
    assert np.abs(got - want).mean() < 0.002
