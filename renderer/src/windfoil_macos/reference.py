"""CoreText's own renders, and the input the renderer needs to reproduce them.

`generator/reference.m` writes a directory with `manifest.jsonl`, one record
per line, and the pixel files the records name:

    generator  what produced the directory
    font       a font file at one variation, with `head.unitsPerEm` and `head.yMax`
    outline    one glyph's outline at one size, as element lists
    metrics    the glyphs the hinter measures the x-height and cap height from
    case       one render: text, pens, flags, colours, canvas size and files

Fractions are kept as decimal strings, which read back exactly. Pixels are
tightly packed, rows top-down; `Case.mask` and `Case.sheet` come back y up,
the way `coverage` returns them.
"""

from __future__ import annotations

import json
import pathlib
from collections.abc import Iterator
from dataclasses import dataclass

import numpy as np

from .hinting import Metrics
from .outline import Path, from_elements

Colour = tuple[float, float, float]


@dataclass(frozen=True)
class Font:
    """A font file at one variation location."""

    id: str
    file: str
    variation: dict[str, float]
    upem: float
    max_y: float


@dataclass(frozen=True)
class Case:
    """One render of the reference: what CoreText was asked to draw, and what it drew."""

    name: str
    font: str
    text: str
    ppem: float
    pens: tuple[tuple[float, float], ...]
    smoothing: bool
    quantize: bool
    ink: Colour
    background: Colour | None
    width: int
    height: int
    mask: np.ndarray
    sheet: np.ndarray | None


class Reference:
    """A directory of reference artifacts."""

    def __init__(self, directory: str | pathlib.Path) -> None:
        self.directory = pathlib.Path(directory)
        self.generator: dict = {}
        self.fonts: dict[str, Font] = {}
        self.cases: list[Case] = []
        self._outlines: dict[tuple[str, float, str], Path] = {}
        self._metric_glyphs: dict[tuple[str, float], tuple[str, str]] = {}

        for record in self._records():
            kind = record["kind"]

            if kind == "case":
                self.cases.append(self._case(record))
            elif kind == "font":
                self.fonts[record["id"]] = Font(
                    id=record["id"],
                    file=record["file"],
                    variation=record["variation"],
                    upem=float(record["upem"]),
                    max_y=float(record["yMax"]),
                )
            elif kind == "outline":
                key = (record["font"], float(record["ppem"]), record["char"])
                self._outlines[key] = from_elements(record["elements"])
            elif kind == "metrics":
                key = (record["font"], float(record["ppem"]))
                self._metric_glyphs[key] = (record["x"], record["cap"])
            elif kind == "generator":
                self.generator = record
            else:
                raise ValueError(f"unknown record kind {kind!r}")

    def _records(self) -> Iterator[dict]:
        with open(self.directory / "manifest.jsonl", encoding="utf-8") as handle:
            for line in handle:
                if line.strip():
                    yield json.loads(line)

    def _case(self, record: dict) -> Case:
        width, height = record["width"], record["height"]
        background = record["background"]
        sheet = record["sheet"]

        return Case(
            name=record["name"],
            font=record["font"],
            text=record["text"],
            ppem=float(record["ppem"]),
            pens=tuple((float(x), float(y)) for x, y in record["pens"]),
            smoothing=record["smoothing"],
            quantize=record["quantize"],
            ink=tuple(float(component) for component in record["ink"]),
            background=(
                None
                if background is None
                else tuple(float(component) for component in background)
            ),
            width=width,
            height=height,
            mask=self._pixels(record["mask"], width, height, 1)[..., 0],
            sheet=None if sheet is None else self._pixels(sheet, width, height, 4),
        )

    def _pixels(self, name: str, width: int, height: int, channels: int) -> np.ndarray:
        raw = np.fromfile(self.directory / name, dtype=np.uint8)

        return raw.reshape(height, width, channels)[::-1]

    def outline(self, font: str, char: str, ppem: float) -> Path:
        """The outline of `char` at `ppem` pixels, as CoreText scaled it."""
        return self._outlines[(font, ppem, char)]

    def outlines(self, case: Case) -> list[Path]:
        """The outlines of a case's glyphs, in text order."""
        return [self.outline(case.font, char, case.ppem) for char in case.text]

    def metrics(self, font: str, ppem: float) -> Metrics:
        """What the hinter works from at this size: the tops of two glyphs, in font units.

        CoreGraphics clamps the optical-size axis below 18 px and the x-height
        moves with it, so the heights are those of the glyphs at the size that
        is drawn, not the font's own.
        """
        x_glyph, cap_glyph = self._metric_glyphs[(font, ppem)]
        face = self.fonts[font]

        return Metrics(
            upem=face.upem,
            x_height=_top(self.outline(font, x_glyph, ppem), ppem, face.upem),
            cap_height=_top(self.outline(font, cap_glyph, ppem), ppem, face.upem),
            max_y=face.max_y,
        )


def _top(path: Path, ppem: float, upem: float) -> float:
    """The highest point of an outline drawn at `ppem`, in font units."""
    heights = [point[1] for command in path for point in command[1:]]

    return max(heights) / ppem * upem
