# windfoil-macos

A CPU text renderer that draws through [windfoil](https://github.com/texel-org/windfoil-algorithm) and matches CoreText on macOS, font smoothing included. `generator/reference.m` renders the reference artifacts in `reference/`, and `renderer/` reproduces them in Python: run `uv run python -m windfoil_macos.verify ../reference` there to see how far it is from CoreText.

![The pangram drawn by CoreText and by this renderer, with their difference amplified](assets/example.png)
