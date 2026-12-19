"""The renderer against CoreText's own renders."""

from __future__ import annotations

import pathlib

import numpy as np
import pytest

from windfoil_macos.composite import composite8
from windfoil_macos.reference import Reference
from windfoil_macos.verify import LIMITS_ON, LIMITS_SHEETS, render

REFERENCE = pathlib.Path(__file__).resolve().parents[2] / "reference"


@pytest.fixture(scope="module")
def reference() -> Reference:
    if not (REFERENCE / "manifest.jsonl").exists():
        pytest.skip("render the artifacts with generator/reference first")

    return Reference(REFERENCE)


def _difference(reference: Reference, case) -> np.ndarray:
    mask = render(reference, case)

    return np.abs(mask.astype(np.int64) - case.mask.astype(np.int64))


def test_the_reference_has_both_profiles(reference: Reference) -> None:
    flags = {(case.smoothing, case.quantize) for case in reference.cases}

    assert flags == {(False, True), (True, True), (False, False), (True, False)}


def test_smoothing_off_stays_within_one_level(reference: Reference) -> None:
    for case in reference.cases:
        if not case.smoothing:
            assert _difference(reference, case).max() <= 1, case.name


@pytest.mark.parametrize("font", sorted(LIMITS_ON))
def test_smoothing_on_stays_within_its_residual(
    reference: Reference, font: str
) -> None:
    over = 0
    worst = 0

    for case in reference.cases:
        if case.smoothing and case.font == font:
            difference = _difference(reference, case)
            over += int((difference > 1).sum())
            worst = max(worst, int(difference.max()))

    assert over <= LIMITS_ON[font][0], f"{over} pixels over one level in {font}"
    assert worst <= LIMITS_ON[font][1], f"a difference of {worst} levels in {font}"


def test_core_text_masks_composite_to_the_sheets(reference: Reference) -> None:
    for case in reference.cases:
        if case.sheet is not None:
            sheet = composite8(case.mask, case.background, case.ink)

            assert np.array_equal(sheet, case.sheet), case.name


@pytest.mark.parametrize("smoothing", [False, True])
def test_rendered_sheets_stay_close(reference: Reference, smoothing: bool) -> None:
    over = 0
    worst = 0

    for case in reference.cases:
        if case.sheet is None or case.smoothing != smoothing:
            continue

        sheet = composite8(render(reference, case), case.background, case.ink)
        difference = np.abs(sheet.astype(np.int64) - case.sheet.astype(np.int64))
        over += int((difference > 1).sum())
        worst = max(worst, int(difference.max()))

    assert over <= LIMITS_SHEETS[smoothing][0], f"{over} bytes over one level"
    assert worst <= LIMITS_SHEETS[smoothing][1], f"a difference of {worst} levels"
