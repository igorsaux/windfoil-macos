"""The small-size autohinter."""

from __future__ import annotations

import math

import pytest

from windfoil_macos.hinting import Metrics, autohint, eligible

# Google Sans below 18 px, where CoreGraphics clamps the optical size to 17.
SANS = Metrics(upem=1000.0, x_height=542.0, cap_height=716.0, max_y=1263.0)


@pytest.mark.parametrize(
    ("ppem", "hinted"),
    [
        (6.0, False),
        (7.0, True),
        (7.5, False),
        (12.0, True),
        (18.0, True),
        (19.0, False),
    ],
)
def test_only_whole_sizes_from_7_to_18_are_hinted(ppem: float, hinted: bool) -> None:
    assert eligible(ppem) is hinted
    assert (autohint(SANS, ppem, 0.0) is not None) is hinted


def test_a_font_without_two_heights_is_left_alone() -> None:
    flat = Metrics(upem=1000.0, x_height=716.0, cap_height=716.0, max_y=1263.0)

    assert autohint(flat, 12.0, 0.0) is None


@pytest.mark.parametrize(
    "ppem", [7.0, 8.0, 9.0, 10.0, 11.0, 12.0, 13.0, 14.0, 15.0, 16.0, 17.0, 18.0]
)
def test_the_x_height_lands_on_a_whole_pixel(ppem: float) -> None:
    transform = autohint(SANS, ppem, 0.0)
    assert transform is not None
    hinted = transform.apply(SANS.x_height * ppem / SANS.upem)

    assert hinted == pytest.approx(round(hinted), abs=1e-9)


@pytest.mark.parametrize(
    "ppem", [7.0, 8.0, 9.0, 10.0, 11.0, 12.0, 13.0, 14.0, 15.0, 16.0, 17.0, 18.0]
)
def test_the_cap_height_lands_on_a_whole_pixel_or_stays(ppem: float) -> None:
    transform = autohint(SANS, ppem, 0.0)
    assert transform is not None
    plain = SANS.cap_height * ppem / SANS.upem
    hinted = transform.apply(plain)

    # A cap height that would squash the band under it is left where it is.
    assert hinted == pytest.approx(round(hinted), abs=1e-9) or hinted == pytest.approx(
        plain, abs=1e-9
    )


@pytest.mark.parametrize("ppem", [7.0, 8.0, 10.0, 12.0, 15.0, 18.0])
@pytest.mark.parametrize("radius", [0.0, 0.07, 0.15, 0.3])
def test_the_map_is_continuous_and_never_falls(ppem: float, radius: float) -> None:
    transform = autohint(SANS, ppem, radius)
    assert transform is not None
    top = SANS.max_y * ppem / SANS.upem + radius
    samples = [
        -2.0,
        0.0,
        transform.lo,
        transform.x,
        transform.middle,
        transform.cap,
        top,
    ]
    heights = [transform.apply(y) for y in samples]

    assert heights == sorted(heights)

    for knot in (transform.lo, transform.x, transform.middle, transform.cap):
        below = transform.apply(math.nextafter(knot, -math.inf))
        above = transform.apply(math.nextafter(knot, math.inf))
        assert below == pytest.approx(above, abs=1e-9)


def test_points_below_the_stem_keep_their_height() -> None:
    transform = autohint(SANS, 12.0, 0.0)
    assert transform is not None

    for y in (-3.0, 0.0, transform.lo - 1e-6):
        assert transform.apply(y) == y


def test_the_grown_outline_is_measured_from_its_own_edge() -> None:
    radius = 0.1
    transform = autohint(SANS, 12.0, radius)
    assert transform is not None
    scale = 12.0 / SANS.upem

    # A dilated outline's x-height sits `radius` higher, and still lands on the
    # pixel the undilated height was aimed at.
    assert transform.apply(SANS.x_height * scale + radius) == pytest.approx(
        transform.xt, abs=1e-9
    )
