"""Blending a mask over a background."""

from __future__ import annotations

import numpy as np
import pytest

from windfoil_macos.composite import (
    blend8,
    blend16,
    composite8,
    composite16,
    encode8,
    encode16,
)

# (background, ink, mask, channel value), all measured with CoreText on an
# 8-bit canvas whose ink is not black.
MEASURED = [
    (1, 0, 1, 1),
    (1, 255, 1, 1),
    (128, 0, 2, 127),
    (128, 64, 4, 127),
    (153, 26, 253, 27),
    (102, 179, 202, 163),
    (254, 255, 254, 254),
    (255, 254, 1, 254),
    (2, 153, 179, 107),
    (0, 254, 1, 1),
    (255, 1, 254, 1),
    (64, 255, 4, 66),
]

# (background, mask, channel value), measured with a black ink.
MEASURED_BLACK = [
    (128, 2, 126),
    (1, 1, 0),
    (255, 2, 253),
    (0, 255, 0),
]


def test_encode8_rounds_to_the_nearest_byte() -> None:
    assert [encode8(v) for v in (0.0, 0.4 / 255, 0.5 / 255, 1 / 255, 0.5, 1.0)] == [
        0,
        0,
        1,
        1,
        128,
        255,
    ]


def test_encode16_rounds_to_the_nearest_word() -> None:
    assert [encode16(v) for v in (0.0, 0.1, 0.5, 0.7, 1.0)] == [
        0,
        6554,
        32768,
        45875,
        65535,
    ]


def test_blend8_keeps_the_background_under_an_empty_mask() -> None:
    background, ink = np.meshgrid(np.arange(256), np.arange(256))

    assert (blend8(0, background, ink) == background).all()


def test_blend8_reaches_the_ink_under_a_full_mask() -> None:
    background, ink = np.meshgrid(np.arange(256), np.arange(256))

    assert (blend8(255, background, ink) == ink).all()


def test_blend8_keeps_a_flat_colour() -> None:
    mask, value = np.meshgrid(np.arange(256), np.arange(256))

    assert (blend8(mask, value, value) == value).all()


def test_blend8_stays_between_the_two_colours() -> None:
    background, ink, mask = np.meshgrid(
        np.arange(0, 256, 3), np.arange(0, 256, 3), np.arange(256), indexing="ij"
    )
    got = blend8(mask, background, ink)

    assert (got >= np.minimum(background, ink)).all()
    assert (got <= np.maximum(background, ink)).all()


@pytest.mark.parametrize(("background", "ink", "mask", "want"), MEASURED)
def test_blend8_matches_core_graphics(
    background: int, ink: int, mask: int, want: int
) -> None:
    assert int(blend8(mask, background, ink)) == want


def test_blend8_leaves_the_exact_blend_where_the_scale_bites() -> None:
    background, ink, mask = 128, 0, 2

    exact = (background * (255 - mask) + ink * mask) // 255
    assert exact == 126
    assert int(blend8(mask, background, ink)) == 127


@pytest.mark.parametrize(("background", "mask", "want"), MEASURED_BLACK)
def test_composite8_drops_the_ink_term_for_a_black_ink(
    background: int, mask: int, want: int
) -> None:
    got = composite8(np.array([[mask]]), (background / 255,) * 3, (0.0, 0.0, 0.0))

    assert got[0, 0].tolist() == [want, want, want, 255]


def test_composite8_keeps_the_ink_term_when_one_component_is_black() -> None:
    got = composite8(np.array([[2]]), (128 / 255,) * 3, (0.0, 0.0, 1 / 255))

    assert got[0, 0].tolist() == [127, 127, 127, 255]


def test_composite8_keeps_the_alpha_opaque() -> None:
    mask = np.array([[0, 1, 128, 255]])

    assert (composite8(mask, (0.2, 0.4, 0.6), (0.8, 0.7, 0.1))[..., 3] == 255).all()


def test_blend16_keeps_the_endpoints() -> None:
    background, ink = np.meshgrid(np.arange(0, 65536, 257), np.arange(0, 65536, 257))

    assert (blend16(0, background, ink) == background).all()
    assert (blend16(255, background, ink) == ink).all()


def test_blend16_rounds_each_term_to_the_nearest_word() -> None:
    # 257 * 128 * 253 / 255 = 32637.992, which rounds to 32638.
    assert int(blend16(2, 257 * 128, 0)) == 32638
    # 257 * 64 * 4 / 255 = 257.996, which rounds to 258.
    assert int(blend16(4, 0, 257 * 64)) == 258


def test_composite16_blends_a_black_ink_over_grey() -> None:
    mask = np.array([[0, 64, 255]])
    got = composite16(mask, (0.5, 0.5, 0.5), (0.0, 0.0, 0.0))

    assert got[..., 0].tolist() == [[32768, 24544, 0]]
    assert got[..., 3].tolist() == [[65535, 65535, 65535]]
