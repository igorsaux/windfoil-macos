"""CoreText's mask conversion."""

from __future__ import annotations

import numpy as np

from windfoil_macos.mask import to_bytes


def test_mask_truncates_at_256_steps() -> None:
    coverage = np.array([0.0, 1 / 512, 1 / 256, 0.5, 255 / 256, 1.0])
    got = to_bytes(coverage)

    assert got.tolist() == [0, 0, 1, 128, 255, 255]


def test_mask_stays_inside_one_byte() -> None:
    coverage = np.array([-1e-9, 1.0, 1.0 + 1e-9])
    got = to_bytes(coverage)

    assert got.tolist() == [0, 255, 255]
