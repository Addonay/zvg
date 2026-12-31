# ZVG 0.1.2 CPU rendering measurements

ZVG recorded the lowest median time on 4 of 11 inputs in this run. The largest gains came from skipping hidden work and combining uniform backgrounds. On varied circles ThorVG still took about 58% of ZVG's time. These cases exercise a subset of SVG.

## What changed

- The rasterizer blends solid spans directly and uses Zig vectors to process RGBA channels. Adjacent gradient samples within one stop interval share the same coefficients.
- The renderer skips siblings hidden by an opaque cover. It combines uniform background paints and streams eligible isolated fills directly into the destination while retaining the intermediate color rounding.
- A render-local cache stores coverage for one small shape. It compares fixed-point edge states after removing whole-pixel translation. Color changes can reuse coverage. Changes to subpixel position, fill rule or geometry require fresh coverage.
- XML and SVG indexes are released after conversion. Strings needed by the final tree remain owned by it. Eligible multipass blurs reuse the image buffer, and two color conversion tables occupy up to 128 KiB across renders.

## Setup

AMD Ryzen 5 5625U, Linux, one logical CPU (2). Zig 0.17.1 ReleaseFast with the default features, resvg 0.51.0 at `d41a95d` with native Rust release code, ThorVG 1.2.0 at `75f0860` with AVX2, SVG loader, no partial rendering and zero worker threads. See [build instructions](../README.md#compare-cpu-renderers-on-linux). The last two inputs below come from the local ThorVG and roxmltree checkouts.

```sh
zig build bench -Doptimize=ReleaseFast
python3 tools/bench-scenes.py /tmp/zvg-scenes
sh tools/compare/build.sh
ROUNDS=3 taskset -c 2 python3 tools/compare/run.py /tmp/zvg-scenes/*.svg .ref/thorvg/test/res/test0.svg .ref/roxmltree/benches/medium.svg
```

Each process does a warm-up, then seven batches of at least 10 ms each. Entries are medians of three process medians. Timings in milliseconds cover parsing in-memory bytes, rendering into a new buffer, and cleanup. Startup, reading, writing, output comparison and PNG encoding are excluded. Process peak RSS in MiB includes warm-up and shared library pages. Small differences can be noise. A lower peak RSS does not establish lower allocator usage across machines or workloads.

## Fresh parse and render

| Input | Size | ZVG ms | resvg ms | ThorVG ms | ZVG MiB | resvg MiB | ThorVG MiB | resvg MAE | ThorVG MAE |
|---|---|---:|---:|---:|---:|---:|---:|---:|---:|
| blur | 1024x768 | 19.795 | 51.141 | 17.640 | 17.34 | 26.15 | 19.80 | exact | 5.18848 |
| edges | 1024x768 | 7.587 | 33.253 | 5.863 | 9.39 | 8.84 | 11.86 | 6.67572e-06 | 0.573903 |
| fills | 1024x768 | 0.397 | 38.345 | 2.806 | 7.97 | 7.51 | 8.11 | exact | 0.25 |
| gradient | 1024x768 | 2.040 | 23.130 | 9.514 | 7.85 | 7.58 | 8.02 | exact | 0.368509 |
| layers | 1024x768 | 0.382 | 97.934 | 2.593 | 7.74 | 13.50 | 7.99 | exact | exact |
| opaque | 1024x768 | 6.446 | 16.719 | 6.765 | 9.03 | 8.55 | 11.77 | exact | 0.451842 |
| overlap | 1024x768 | 2.974 | 50.499 | 1.909 | 7.85 | 8.99 | 8.06 | exact | 0.125762 |
| single-gradient | 1024x768 | 2.006 | 5.519 | 1.758 | 7.88 | 10.62 | 7.95 | exact | 0.368509 |
| varied | 1024x768 | 11.564 | 34.121 | 6.762 | 9.26 | 8.85 | 12.46 | exact | 0.405516 |
| test0 | 900x900 | 9.662 | 13.656 | 7.653 | 8.68 | 8.29 | 11.85 | exact | 0.412852 |
| medium | 256x256 | 4.821 | 5.020 | 3.820 | 6.11 | 5.99 | 7.21 | exact | 1.12 |

MAE is mean absolute error against ZVG over premultiplied RGBA channels in byte units (0–255). Exact means identical bytes. ThorVG's blur result differs appreciably. The two renderers can perform different work for the same input.

## Rendering a previously parsed tree

The baseline was the local build immediately before the final optimization pass of 0.1.2. It already included the first two passes, so these speedups describe only the final pass. No timings here compare against the 0.1.1 tag. Both binaries used the same Zig version and build mode. Runs alternated between binaries on CPU 2 with three measurements per binary, except one apiece for gigantic. Each measurement used the seven-batch median. All raw pixel hashes agreed. The large roxmltree input uses unsupported BackgroundImage filter input, so its result only measures the same ZVG fallback in both builds.

| Input | Previous ms | Current ms | Speedup |
|---|---:|---:|---:|
| blur | 27.659 | 17.084 | 1.62× |
| edges | 8.701 | 5.531 | 1.57× |
| fills | 4.551 | 0.35 | 13.00× |
| gradient | 8.279 | 1.937 | 4.27× |
| layers | 4.297 | 0.332 | 12.93× |
| opaque | 6.186 | 4.088 | 1.51× |
| overlap | 5.175 | 2.938 | 1.76× |
| single-gradient | 2.099 | 1.933 | 1.09× |
| varied | 10.047 | 8.455 | 1.19× |
| test0 | 8.179 | 8.211 | 1.00× |
| medium | 2.52 | 2.548 | 0.99× |
| gigantic | 755.86 | 722.251 | 1.05× |

The two smaller external examples were effectively unchanged in this comparison. The repeated shapes and backgrounds benefit more than unrelated paths. The gradient stack can skip three fully obscured fills, while the single gradient still has to shade every pixel.

## Size and correctness

The stripped ReleaseFast benchmark executable went from 5,002,200 to 4,801,032 bytes. This includes the harness. The separate ReleaseSmall CLI with text and image decoding enabled was 3,431,544 bytes. ThorVG's SVG-only shared library was 554,688 bytes, with a different feature set and linkage.

All 1,870 reference PNGs matched the prior ZVG build byte for byte. The resvg suite scored 1,858 matches under its one-channel-unit tolerance. Nine image and three variable-font cases remain outside that tolerance. The suite does not establish full SVG compliance. The unit suite passed 527 tests and `tests/suite.py --damage 1 2` completed all 3,740 damaged inputs.

## Next target: varied geometry

Start with the CPU rasterizer on paths that cannot reuse coverage. On the same 1024×768 canvas, changing circle radii and subpixel positions raised ZVG's parse-and-render time from 7.59 to 11.56 ms. ThorVG went from 5.86 to 6.76 ms. The varied scene leaves a 4.80 ms gap. Both the geometry and the placement change, so isolate their costs before choosing an implementation.

1. Profile parsing and rendering separately. Use `edges` and `varied` plus controls that change only radius or only subpixel position. Check the findings against ThorVG's `test0.svg` and roxmltree's `medium.svg`.
2. Measure curve splitting and edge construction in `src/raster/edge_builder.zig`, active-edge walking in `src/raster/scan/path.zig`, and coverage accumulation in `src/raster/scan/path_aa.zig` and `src/raster/alpha_runs.zig`. Count cache hits and time spent on misses. Test a simpler scanline path for rows with one filled interval if coverage accumulation dominates.
3. Compare candidate changes with this tag and ThorVG on all 11 inputs. Report time, peak RSS, stripped size and pixel differences. Check whether gains carry over to external artwork. Track the single-gradient and overlapping-rectangle cases separately because their bottlenecks may differ.

Keep the 1,870 reference PNGs byte-identical for performance-only changes. Run unit tests, damaged-input tests, and cached versus uncached comparisons covering clipping, fractional translation, self-intersections and both fill rules. Investigate any rendering correction separately with a focused fixture and a reference for the expected behavior.
