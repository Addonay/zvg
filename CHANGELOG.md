# Changelog

## 0.1.2

- Faster CPU rendering with SIMD blending and gradient evaluation, fewer temporary layers, and reuse of antialiasing coverage for translated shapes.
- Lower memory use from releasing parser indexes early, building edges in place and reusing the image buffer for eligible Gaussian blurs.
- New benchmarks compare time, peak resident memory and output pixels with resvg and ThorVG. In the documented single-core run, ZVG was fastest on 4 of 11 scenes and used less peak process memory than ThorVG on all 11. Several memory differences were small.
- All 1,870 reference PNGs were byte-identical to the previous optimization pass. The resvg score remains 1,858 of 1,870, with 12 known differences in JPEG and variable-font cases.

[Benchmark results and next rasterizer target](docs/BENCHMARKS.md)

## 0.1.1

- A tree keeps its own copy of the file, so the bytes given to `parse` can be freed right after.
- `FontDb` maps font files instead of reading them whole: finding the system's fonts is many times faster.

## 0.1.0

First version: parsing, drawing, text, filters and writing, ported from resvg 0.51.
It matches 1,858 of resvg's 1,870 test pictures. Not optimised yet: that comes next.
