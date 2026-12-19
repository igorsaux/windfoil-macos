"""Outlines as command lists, and their conversion to quadratic segments.

A path is a list of commands, y up:

    ("M", (x, y))
    ("L", (x, y))
    ("Q", (cx, cy), (x, y))
    ("C", (c1x, c1y), (c2x, c2y), (x, y))
    ("Z",)

Windfoil's integral is defined on quadratic segments, so `quads` turns a path
into a flat `(n, 3, 2)` array of `(p0, control, p1)` triples. Straight segments
become quads whose control point is the midpoint, exactly as in `src/font.js`
of https://github.com/texel-org/windfoil-algorithm, so one code path covers
lines and curves.
"""

from __future__ import annotations

import numpy as np

Path = list


def from_elements(elements) -> Path:
    """Parses the element lists the generator dumps (coordinates as strings)."""
    path: Path = []

    for element in elements:
        kind = element[0]

        if kind == "Z":
            path.append(("Z",))
            continue

        values = [float(value) for value in element[1:]]
        points = [(values[i], values[i + 1]) for i in range(0, len(values), 2)]

        path.append((kind, *points))

    return path


def transform(path: Path, fn) -> Path:
    """Applies `fn((x, y)) -> (x, y)` to every point of the path."""
    return [(command[0], *[fn(point) for point in command[1:]]) for command in path]


def translate(path: Path, dx: float, dy: float) -> Path:
    """Moves the path by `(dx, dy)`."""
    return transform(path, lambda point: (point[0] + dx, point[1] + dy))


def scale(path: Path, sx: float, sy: float | None = None) -> Path:
    """Scales the path about the origin, by `sx` on both axes unless `sy` is given."""
    sy = sx if sy is None else sy

    return transform(path, lambda point: (point[0] * sx, point[1] * sy))


def _midpoint(a: np.ndarray, b: np.ndarray) -> np.ndarray:
    return (a + b) / 2.0


def _cubic_to_quads(p0, c1, c2, p3) -> list:
    """Two quadratics through the cubic's midpoint (windfoil `font.js`)."""
    p0, c1, c2, p3 = (np.asarray(p, dtype=np.float64) for p in (p0, c1, c2, p3))
    b = _midpoint(c2, p3)
    d = _midpoint(p0, c2)
    m = _midpoint(d, b)

    return [
        (p0, 1.5 * d - 0.25 * (p0 + m), m),
        (m, 1.5 * b - 0.25 * (m + p3), p3),
    ]


def quads(path: Path) -> np.ndarray:
    """The path's segments as an `(n, 3, 2)` array of quadratic triples."""
    segments = []
    current = None
    start = None

    for command in path:
        kind = command[0]

        if kind == "M":
            current = start = np.asarray(command[1], dtype=np.float64)
        elif kind == "L":
            point = np.asarray(command[1], dtype=np.float64)
            segments.append((current, _midpoint(current, point), point))
            current = point
        elif kind == "Q":
            control, point = (np.asarray(v, dtype=np.float64) for v in command[1:3])
            segments.append((current, control, point))
            current = point
        elif kind == "C":
            control1, control2, point = (
                np.asarray(v, dtype=np.float64) for v in command[1:4]
            )
            segments.extend(_cubic_to_quads(current, control1, control2, point))
            current = point
        elif kind == "Z":
            if current is not None and start is not None and (current != start).any():
                segments.append((current, _midpoint(current, start), start))

            current = start
        else:
            raise ValueError(f"unknown path command {kind!r}")

    if not segments:
        return np.zeros((0, 3, 2))

    return np.asarray(segments, dtype=np.float64)
