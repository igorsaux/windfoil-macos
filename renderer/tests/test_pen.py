"""Where CoreText puts the pen."""

from __future__ import annotations

import pytest

from windfoil_macos.coretext import pen_steps, place_pen, quantize_pen


@pytest.mark.parametrize(
    ("ppem", "steps"),
    [
        (6.0, 5),
        (8.25, 5),
        (100 / 12, 4),
        (11.0, 4),
        (100 / 9, 3),
        (16.5, 3),
        (100 / 6, 2),
        (33.25, 2),
        (100 / 3, 1),
        (64.0, 1),
    ],
)
def test_pen_steps(ppem: float, steps: int) -> None:
    assert pen_steps(ppem) == steps


def test_pen_is_cut_down_to_its_grid() -> None:
    assert quantize_pen((4.3, 26.7), 32) == (4.0, 26.0)
    assert quantize_pen((4.5, 26.0), 32) == (4.5, 26.0)
    assert quantize_pen((4.24, -0.5), 12.5) == (4.0, -1.0)


def test_y_pen_lands_on_half_pixels_at_five_step_sizes() -> None:
    assert quantize_pen((4.5, 12.5), 6) == (4.4, 12.5)
    assert quantize_pen((4.7, 12.2), 6) == (4.6, 12.0)
    assert quantize_pen((4.5, 12.5), 100 / 12) == (4.5, 12.0)


def test_a_pen_a_hair_under_a_grid_point_lands_on_it() -> None:
    assert quantize_pen((4.9999, 26.9999), 32) == (5.0, 27.0)
    assert quantize_pen((4.9989, 26.9989), 32) == (4.5, 26.0)


def test_without_quantization_the_pen_lands_on_a_grid_of_128() -> None:
    assert place_pen((4.7, 12.25), 20, False) == (4.6953125, 12.25)
    assert place_pen((6.2, 6.5), 8, False) == (6.1953125, 6.5)
    assert place_pen((6.203125 - 0.0005, 6.0), 8, False) == (6.203125, 6.0)
    assert place_pen((6.203125 - 0.002, 6.0), 8, False) == (6.1953125, 6.0)


def test_quantization_cuts_the_pen_to_the_grid_of_its_size() -> None:
    assert place_pen((4.7, 12.25), 20, True) == (4.5, 12.0)
