"""From outlines to masks: one glyph, and a run of them."""

from __future__ import annotations

import numpy as np

from windfoil_macos.render import glyph_mask, text_mask

SQUARE = [
    ("M", (0.0, 0.0)),
    ("L", (2.0, 0.0)),
    ("L", (2.0, 2.0)),
    ("L", (0.0, 2.0)),
    ("Z",),
]
BLACK = (0.0, 0.0, 0.0)
WHITE = (1.0, 1.0, 1.0)


def test_a_square_on_a_whole_pen_is_two_by_two_pixels() -> None:
    mask = glyph_mask(SQUARE, (1.0, 1.0), 32.0, 4, 4)

    assert mask.tolist() == [
        [0, 0, 0, 0],
        [0, 255, 255, 0],
        [0, 255, 255, 0],
        [0, 0, 0, 0],
    ]


def test_half_a_pixel_of_coverage_is_half_a_byte() -> None:
    mask = glyph_mask(SQUARE, (1.5, 1.0), 32.0, 4, 3)

    assert mask[1].tolist() == [0, 128, 255, 128]


def test_an_empty_outline_draws_nothing() -> None:
    assert not glyph_mask([], (1.0, 1.0), 32.0, 4, 4).any()


def test_a_run_keeps_the_darkest_pixel_where_glyphs_overlap() -> None:
    mask = text_mask(
        [SQUARE, SQUARE], [(0.0, 0.0), (1.0, 1.0)], 32.0, 4, 4, BLACK, False, True
    )

    assert mask.tolist() == [
        [255, 255, 0, 0],
        [255, 255, 255, 0],
        [0, 255, 255, 0],
        [0, 0, 0, 0],
    ]


def test_a_run_skips_glyphs_without_an_outline() -> None:
    mask = text_mask(
        [SQUARE, []], [(0.0, 0.0), (3.0, 3.0)], 32.0, 4, 4, BLACK, False, True
    )

    assert np.count_nonzero(mask) == 4


def test_quantization_moves_the_pen_to_core_texts_grid() -> None:
    quantized = text_mask([SQUARE], [(0.3, 0.0)], 32.0, 3, 3, BLACK, False, True)
    free = text_mask([SQUARE], [(0.3, 0.0)], 32.0, 3, 3, BLACK, False, False)

    assert np.array_equal(quantized, glyph_mask(SQUARE, (0.0, 0.0), 32.0, 3, 3))
    assert np.array_equal(free, glyph_mask(SQUARE, (38 / 128, 0.0), 32.0, 3, 3))


def test_smoothing_grows_the_outline() -> None:
    plain = text_mask([SQUARE], [(1.0, 1.0)], 20.0, 4, 4, WHITE, False, True)
    smoothed = text_mask([SQUARE], [(1.0, 1.0)], 20.0, 4, 4, WHITE, True, True)

    assert plain[1, 0] == 0
    assert 0 < smoothed[1, 0] < 128
    assert smoothed.sum() > plain.sum()
