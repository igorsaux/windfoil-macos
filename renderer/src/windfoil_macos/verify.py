"""Renders every case of the reference and reports how far it is from CoreText.

    uv run python -m windfoil_macos.verify ../reference

With font smoothing off the renderer stays within one level of CoreText on
every pixel. With smoothing on it leaves a residual at the ends of contours,
where the degenerate pieces the dilation leaves there land in other places than
CoreGraphics puts them. `LIMITS_ON` and `LIMITS_SHEETS` are that residual as
measured on the reference, with a margin; the command exits with 1 when a
limit is exceeded.
"""

from __future__ import annotations

import argparse
import sys
from collections import defaultdict
from dataclasses import dataclass

import numpy as np

from .composite import composite8
from .reference import Case, Reference
from .render import text_mask

# Pixels over one level, and the largest difference, that smoothing on may
# leave per font. Measured: code400 1198 and 43, sans400 1065 and 46, code700
# 15 and 5, sans700 12 and 6.
LIMITS_ON: dict[str, tuple[int, int]] = {
    "code400": (1260, 50),
    "sans400": (1120, 50),
    "code700": (20, 10),
    "sans700": (20, 10),
}

# The same for the composite sheets, per smoothing flag. Measured: 0 and 1
# with smoothing off, 2592 and 46 with it on.
LIMITS_SHEETS: dict[bool, tuple[int, int]] = {False: (0, 1), True: (2750, 50)}

# With smoothing off nothing is allowed over one level.
LIMITS_OFF = (0, 1)


@dataclass
class Tally:
    """What a group of cases adds up to."""

    cases: int = 0
    pixels: int = 0
    over: int = 0
    worst: int = 0
    worst_case: str = ""

    def add(self, name: str, difference: np.ndarray) -> None:
        """Adds the absolute differences of one case."""
        worst = int(difference.max())

        self.cases += 1
        self.pixels += difference.size
        self.over += int((difference > 1).sum())

        if worst > self.worst:
            self.worst = worst
            self.worst_case = name

    def within(self, limit: tuple[int, int]) -> bool:
        return self.over <= limit[0] and self.worst <= limit[1]


def render(reference: Reference, case: Case) -> np.ndarray:
    """The renderer's mask for a case, drawn the way CoreText drew it."""
    return text_mask(
        reference.outlines(case),
        case.pens,
        case.ppem,
        case.width,
        case.height,
        case.ink,
        case.smoothing,
        case.quantize,
        reference.metrics(case.font, case.ppem),
    )


def _difference(got: np.ndarray, want: np.ndarray) -> np.ndarray:
    return np.abs(got.astype(np.int64) - want.astype(np.int64))


def tally_masks(reference: Reference) -> dict[tuple[str, bool], Tally]:
    """Rendered masks against CoreText's, per font and smoothing flag."""
    groups: dict[tuple[str, bool], Tally] = defaultdict(Tally)

    for case in reference.cases:
        mask = render(reference, case)
        groups[case.font, case.smoothing].add(case.name, _difference(mask, case.mask))

    return groups


def tally_sheets(reference: Reference) -> dict[bool, Tally]:
    """Rendered masks composited over the background, per smoothing flag."""
    groups: dict[bool, Tally] = defaultdict(Tally)

    for case in reference.cases:
        if case.sheet is None:
            continue

        mask = render(reference, case)
        sheet = composite8(mask, case.background, case.ink)
        groups[case.smoothing].add(case.name, _difference(sheet, case.sheet))

    return groups


def own_sheets(reference: Reference) -> int:
    """Sheets that CoreText's own masks do not composite to byte for byte."""
    return sum(
        not np.array_equal(composite8(case.mask, case.background, case.ink), case.sheet)
        for case in reference.cases
        if case.sheet is not None
    )


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("reference", help="the directory of reference artifacts")
    args = parser.parse_args(argv)

    reference = Reference(args.reference)
    masks = tally_masks(reference)
    sheets = tally_sheets(reference)
    failed = False

    print(
        f"{'font':8} {'smoothing':9} {'cases':>5} {'pixels':>7} {'over 1':>6} "
        f"{'max':>4}  worst case"
    )

    for (font, smoothing), group in sorted(masks.items()):
        print(
            f"{font:8} {'on' if smoothing else 'off':9} {group.cases:5} {group.pixels:7} "
            f"{group.over:6} {group.worst:4}  {group.worst_case}"
        )
        limit = LIMITS_ON.get(font, (0, 0)) if smoothing else LIMITS_OFF
        failed = failed or not group.within(limit)

    sheets_total = sum(group.cases for group in sheets.values())
    print(
        f"\nsheets: CoreText's own masks composite to {sheets_total - own_sheets(reference)} "
        f"of {sheets_total} byte for byte"
    )

    for smoothing, group in sorted(sheets.items()):
        print(
            f"sheets: rendered masks, smoothing {'on' if smoothing else 'off':3}: "
            f"{group.over:5} bytes over one level, max {group.worst:3}  {group.worst_case}"
        )
        failed = failed or not group.within(LIMITS_SHEETS[smoothing])

    print("FAILED" if failed else "ok")

    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
