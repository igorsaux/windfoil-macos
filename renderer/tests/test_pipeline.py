"""The order of CoreGraphics' stages."""

from __future__ import annotations

from windfoil_macos.coretext import f32
from windfoil_macos.pipeline import prepare

# Quadratics whose second difference is 0.8, the square root of the flatness
# tolerance, so whether CoreGraphics splits them depends on the rounding of the
# coordinates the flatness test is made on. All three come from the fonts of
# the reference at the size they are drawn at.
S_TOP = [
    ("M", (6.2, 14.64)),
    ("Q", (7.99, 14.64), (9.205, 13.84)),
]
O_RIGHT = [
    ("M", (14.368, 4.816)),
    ("Q", (15.168000000000001, 6.208), (15.168000000000001, 8.16)),
]
O_LEFT = [
    ("M", (4.6080000000000005, 11.504)),
    ("Q", (3.8080000000000003, 10.112), (3.8080000000000003, 8.16)),
]


def lines(path: list) -> list:
    return [command for command in path if command[0] == "L"]


def test_the_y_pen_does_not_round_y_back_to_single_precision() -> None:
    # The top of the `S` of Google Sans Code at 20 px. Rounded to f32 with the
    # pen, y is 26.64 and 25.84, the difference is 0.79999924 and the curve
    # comes out flat. CoreText splits it.
    assert len(lines(prepare(S_TOP, (4.0, 12.0), 20.0))) == 2


def test_x_is_rounded_to_single_precision_with_its_subpixel_phase() -> None:
    # The right side of the `o` of Google Sans at 32 px. On a whole pen the
    # difference is 0.80000019 and the curve splits. With a phase of 15/16, x
    # rounds to 15.3055 and 16.1055, the difference becomes 0.79999924 and
    # CoreText leaves the curve flat.
    assert len(lines(prepare(O_RIGHT, (4.0, 26.0), 32.0))) == 2
    assert len(lines(prepare(O_RIGHT, (4.9375, 26.0), 32.0))) == 1


def test_the_whole_pixels_of_the_x_pen_are_added_after_flattening() -> None:
    # The left side of the same `o`. With a whole pen of 104 in the space, x
    # rounds to 108.608 and 107.808, the difference becomes 0.80000244 and the
    # curve splits. CoreText leaves it flat at any whole pen.
    assert len(lines(prepare(O_LEFT, (4.0, 26.0), 32.0))) == 1
    assert len(lines(prepare(O_LEFT, (104.0, 26.0), 32.0))) == 1


def test_the_pen_moves_the_outline() -> None:
    path = [("M", (0.0, 0.0)), ("L", (1.0, 0.0)), ("L", (1.0, 1.0)), ("Z",)]

    assert prepare(path, (7.25, 3.5), 32.0) == [
        ("M", (7.25, 3.5)),
        ("L", (8.25, 3.5)),
        ("L", (8.25, 4.5)),
        ("Z",),
    ]


def test_x_comes_out_as_single_precision_and_y_with_the_pen_added() -> None:
    path = [("M", (0.1, 0.2)), ("L", (1.3, 2.7)), ("Z",)]
    moved = prepare(path, (0.0, 5.0), 32.0)

    assert moved == [
        ("M", (f32(0.1), f32(0.2) + 5.0)),
        ("L", (f32(1.3), f32(2.7) + 5.0)),
        ("Z",),
    ]
