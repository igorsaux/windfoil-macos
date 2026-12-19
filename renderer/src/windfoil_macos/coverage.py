"""Windfoil's box-filtered winding integral, on the CPU.

For every pixel this evaluates

    F = 1/(sx*sy) * sum over pieces of
        integral of (clamp(x(t), x_lo, x_hi) - x_lo) * y'(t) dt

over the part of each xy-monotone piece inside the pixel's box, then folds the
pixel-averaged winding number to coverage (`min(|F|, 1)` for nonzero). The
integral is exact: no supersampling, no flattening. The derivation is in
`docs/ALGORITHM.md` of https://github.com/texel-org/windfoil-algorithm; the
code here follows `integrate_piece` / `integrate_inside` / `mono_root` in its
`src/windfoil.wgsl`, in f64 and without the row-band gather (bands only bound
the per-pixel loop, and the sum over pieces is the same without them).

Coordinates are device pixels, y up; pixel `(i, j)` covers
`[i, i+1) x [j, j+1)`. `coverage` returns `mask[y, x]`.
"""

from __future__ import annotations

import numpy as np


def _mono_root(
    a2: float, a1: float, a0: np.ndarray, e1: np.ndarray, v, rising: bool
) -> np.ndarray:
    """Solves `a2*t^2 + a1*t + a0 = v` for `t` in [0, 1] on a monotone piece.

    Saturates to 0 or 1 when the piece starts past or never reaches `v`;
    otherwise takes the root whose derivative sign matches `rising`. With a
    monotone component there is exactly one such root.
    """
    c = a0 - v

    with np.errstate(divide="ignore", invalid="ignore"):
        if abs(a2) < 1e-12 * max(abs(a1), 1.0):
            sol = np.clip(-c / a1, 0.0, 1.0)
        else:
            disc = np.maximum(a1 * a1 - 4.0 * a2 * c, 0.0)
            sq = np.sqrt(disc)
            qq = -0.5 * (a1 + (sq if a1 >= 0.0 else -sq))

            # The root qq/a2 has derivative -sign(a1)*sq, which picks the branch.
            if (a1 < 0.0) == rising:
                sol = qq / a2
            else:
                sol = c / qq

            sol = np.clip(sol, 0.0, 1.0)

    if rising:
        sat = np.where(a0 >= v, 0.0, np.where(e1 <= v, 1.0, np.nan))
    else:
        sat = np.where(a0 <= v, 0.0, np.where(e1 >= v, 1.0, np.nan))

    return np.where(np.isnan(sat), sol, sat)


def _inside(
    a2: np.ndarray, a1: np.ndarray, x0: np.ndarray, ta, tb, hx: float
) -> np.ndarray:
    """Exact integral of `(x(t) + hx) * y'(t)` over `[ta, tb]`.

    The integrand is a cubic; on a symmetric interval the odd powers cancel,
    so the midpoint rule is exact.
    """
    tm = 0.5 * (ta + tb)
    d = 0.5 * (tb - ta)
    x_mid = (a2[0] * tm + a1[0]) * tm + x0 + hx
    dx = 2.0 * a2[0] * tm + a1[0]
    dy = 2.0 * a2[1] * tm + a1[1]
    value = 2.0 * d * x_mid * dy + (2.0 * d * d * d / 3.0) * (
        a2[0] * dy + 2.0 * a2[1] * dx
    )

    return np.where(tb > ta, value, 0.0)


def piece_integral(
    q: np.ndarray,
    cx: np.ndarray,
    cy: np.ndarray,
    hx: float = 0.5,
    hy: float = 0.5,
) -> np.ndarray:
    """One xy-monotone piece's contribution to the winding integral of the boxes.

    `q` is `(p0, control, p1)` in device pixels; `cx` and `cy` are the pixel
    centres, broadcast against each other. The box is
    `[cx - hx, cx + hx] x [cy - hy, cy + hy]`.
    """
    q1, q2, q3 = (np.asarray(p, dtype=np.float64) for p in q)
    a2 = q1 - 2.0 * q2 + q3
    a1 = 2.0 * (q2 - q1)
    y_rising = q3[1] >= q1[1]
    x_rising = q3[0] >= q1[0]

    x1 = q1[0] - cx
    y1 = q1[1] - cy
    x3 = q3[0] - cx
    y3 = q3[1] - cy

    # The y-window: the part of the piece inside [cy - hy, cy + hy].
    t_lo = _mono_root(a2[1], a1[1], y1, y3, -hy if y_rising else hy, y_rising)
    t_hi = _mono_root(a2[1], a1[1], y1, y3, hy if y_rising else -hy, y_rising)

    # The x-zones: LEFT contributes nothing, RIGHT the full box width times dy,
    # INSIDE the exact integral. Zone order follows the x direction.
    tc_lo = np.clip(_mono_root(a2[0], a1[0], x1, x3, -hx, x_rising), t_lo, t_hi)
    tc_hi = np.clip(_mono_root(a2[0], a1[0], x1, x3, hx, x_rising), t_lo, t_hi)

    if x_rising:
        t_in0, t_in1 = tc_lo, np.maximum(tc_hi, tc_lo)
        r0, r1 = t_in1, t_hi
    else:
        t_in0, t_in1 = tc_hi, np.maximum(tc_lo, tc_hi)
        r0, r1 = t_lo, t_in0

    acc = _inside(a2, a1, x1, t_in0, t_in1, hx)
    d = np.maximum(r1 - r0, 0.0)
    tm = 0.5 * (r0 + r1)
    acc = acc + d * (2.0 * a2[1] * tm + a1[1]) * (2.0 * hx)

    # A piece entirely right of the box adds the full width times its clipped
    # y-span; one entirely left adds nothing. Those are the general formula's
    # limit cases, done directly so a constant x never reaches a root solve.
    clipped_dy = np.clip(y3, -hy, hy) - np.clip(y1, -hy, hy)
    right = np.minimum(x1, x3) >= hx
    acc = np.where(right, 2.0 * hx * clipped_dy, acc)
    left = np.maximum(x1, x3) <= -hx
    acc = np.where(left, 0.0, acc)

    return np.where(t_hi > t_lo, acc, 0.0)


def _tri_wave(t: np.ndarray) -> np.ndarray:
    return 1.0 - np.abs(1.0 - (t - 2.0 * np.floor(t * 0.5)))


def coverage(
    quads: np.ndarray, width: int, height: int, fill_rule: str = "nonzero"
) -> np.ndarray:
    """Exact box-filtered coverage of a shape, `mask[y, x]` in [0, 1].

    `quads` is an `(n, 3, 2)` array of quadratic segments in device pixels, y
    up. Every piece is integrated against every pixel it can touch, and against
    every pixel wholly to its left: such a pixel has the piece's clipped y-span
    as winding, which is what closes contours that leave the canvas. Those
    left-hand contributions are kept as a per-row difference array and summed
    once at the end.
    """
    hx = hy = 0.5
    acc = np.zeros((height, width), dtype=np.float64)
    left = np.zeros((height, width + 1), dtype=np.float64)

    for q in np.asarray(quads, dtype=np.float64).reshape(-1, 3, 2):
        if q[0, 1] == q[2, 1]:
            continue  # a horizontal piece encloses no area

        x_lo = int(np.floor(q[:, 0].min() - hx))
        x_hi = int(np.ceil(q[:, 0].max() + hx)) - 1
        y_lo = int(np.floor(q[:, 1].min() - hy))
        y_hi = int(np.ceil(q[:, 1].max() + hy)) - 1
        py0, py1 = max(y_lo, 0), min(y_hi, height - 1)

        if py1 < py0:
            continue

        # Columns left of x_lo see the whole piece as right of their box.
        if x_lo > 0:
            cy = np.arange(py0, py1 + 1) + 0.5
            span = (
                2.0
                * hx
                * (np.clip(q[2, 1] - cy, -hy, hy) - np.clip(q[0, 1] - cy, -hy, hy))
            )
            left[py0 : py1 + 1, 0] += span
            left[py0 : py1 + 1, min(x_lo, width)] -= span

        px0, px1 = max(x_lo, 0), min(x_hi, width - 1)

        if px1 < px0:
            continue

        cx = (np.arange(px0, px1 + 1) + 0.5)[None, :]
        cy = (np.arange(py0, py1 + 1) + 0.5)[:, None]
        acc[py0 : py1 + 1, px0 : px1 + 1] += piece_integral(q, cx, cy, hx, hy)

    acc += np.cumsum(left, axis=1)[:, :width]
    f = acc / (4.0 * hx * hy)

    if fill_rule == "nonzero":
        return np.minimum(np.abs(f), 1.0)

    if fill_rule == "evenodd":
        return _tri_wave(f)

    raise ValueError(f"unknown fill rule {fill_rule!r}")
