"""Split quadratic segments into pieces monotone in both x and y.

Windfoil's closed form needs each piece to cross every pixel-box edge at most
once, so a quadratic is split at its interior x and y extrema (at most one per
axis), giving one to three pieces. This is the algorithm of `src/geometry.js`
in https://github.com/texel-org/windfoil-algorithm, in f64.
"""

from __future__ import annotations

import numpy as np


def _extremum(p0: float, p1: float, p2: float) -> float | None:
    """Parameter of the interior extremum of one component, if it has one."""
    a = p0 - 2.0 * p1 + p2

    if a == 0.0:
        return None

    t = (p0 - p1) / a

    return t if 0.0 < t < 1.0 else None


def _subdivide(q: np.ndarray, t: float) -> tuple[np.ndarray, np.ndarray]:
    """de Casteljau split at `t`.

    The shared midpoint is the same float on both sides, so consecutive pieces
    chain with no gap.
    """

    def lerp(a: float, b: float) -> float:
        return a + (b - a) * t

    x01, y01 = lerp(q[0, 0], q[1, 0]), lerp(q[0, 1], q[1, 1])
    x12, y12 = lerp(q[1, 0], q[2, 0]), lerp(q[1, 1], q[2, 1])
    xm, ym = lerp(x01, x12), lerp(y01, y12)

    return (
        np.array([[q[0, 0], q[0, 1]], [x01, y01], [xm, ym]]),
        np.array([[xm, ym], [x12, y12], [q[2, 0], q[2, 1]]]),
    )


def monotone_pieces(quads: np.ndarray) -> np.ndarray:
    """`(n, 3, 2)` quads in, `(m, 3, 2)` xy-monotone pieces out, in curve order."""
    pieces = []

    for q in np.asarray(quads, dtype=np.float64).reshape(-1, 3, 2):
        tx = _extremum(q[0, 0], q[1, 0], q[2, 0])
        ty = _extremum(q[0, 1], q[1, 1], q[2, 1])

        if tx is not None and ty is not None:
            first, second = min(tx, ty), max(tx, ty)
        else:
            first, second = (tx if tx is not None else ty), None

        rest = q
        consumed = 0.0

        for t in (first, second):
            if t is None:
                continue

            # The split parameter is global; re-map it into the piece that is left.
            denom = 1.0 - consumed
            local = (t - consumed) / denom if denom > 0.0 else 1.0

            if not (0.0 < local < 1.0):
                continue

            left, rest = _subdivide(rest, local)
            pieces.append(left)
            consumed = t

        pieces.append(rest)

    return np.asarray(pieces, dtype=np.float64).reshape(-1, 3, 2)
