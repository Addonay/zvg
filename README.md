# zvg

Reads SVG files and draws them, in Zig. A port of [resvg](https://github.com/linebender/resvg), and
scored against its test pictures.

```zig
const zvg = @import("zvg");

const tree = try zvg.parse(gpa, svg_bytes, &.{});
defer tree.deinit();

var pixmap = try zvg.renderAlloc(gpa, tree, .{ .width = 256 });
defer pixmap.deinit(gpa);
// pixmap.data: four bytes a pixel (red, green, blue, alpha), colours multiplied by alpha.
```

## Install

Needs Zig 0.17.1.

```sh
zig fetch --save git+https://github.com/Addonay/zvg.git#v0.1.2
```

```zig
const zvg = b.dependency("zvg", .{ .target = target, .optimize = optimize });
exe.root_module.addImport("zvg", zvg.module("zvg"));
```

| Build option | Default | |
|---|---|---|
| `-Dtext` | on | Text, with a bundled HarfBuzz. Off, zvg has no C or C++ in it and leaves text out |
| `-Dimages` | on | PNG, JPEG, GIF and WebP pictures inside SVGs, with [wuffz](https://github.com/Addonay/wuffz) |

## What it does

1,858 of resvg's 1,870 test pictures come out the same: no pixel off by more than 1 in 255. The other
12 are listed in [tests/expected-failures.txt](tests/expected-failures.txt) and are not visible: nine
use a JPEG, which zvg decodes to the same pixels as libjpeg and resvg does not (up to 36 pixels, a few
levels), and three have one pixel off on the edge of a letter of a variable font.

- Shapes, paths, strokes, dashes and markers; gradients and patterns; clips, masks, opacity and
  blending; all seventeen filter primitives; nested SVGs, `use`, `symbol` and `switch`; CSS in
  `style` elements; gzipped files (`.svgz`).
- Text with fallback fonts, both directions and vertical, on paths, with colour glyphs.
- Not animations, scripts, events or `foreignObject`: it draws a still picture, as resvg does.

## Fonts and files

An SVG gets no fonts and no files unless the program gives it some.

```zig
var fonts: zvg.FontDb = .init(gpa);
defer fonts.deinit();
try fonts.loadSystemFonts(io); // or loadFontData, loadFontFile, loadFontsDir

var files: zvg.FileImages = .{ .io = io, .folder = "icons" };
const tree = try zvg.parse(gpa, svg_bytes, &.{ .fonts = fonts.resolver(), .images = files.resolver() });
```

`data:` pictures always work. Leave `images` out for SVGs from strangers. Keep the fonts until the
tree is freed. Loading system fonts reads every font file (about 2 seconds for a big
collection), so do it once and share the `FontDb`.

## The document

`zvg.parse` gives a [`Tree`](src/tree.zig) with only four kinds of node: groups, paths, pictures and
text. Styles, units and references are worked out, so a program with a renderer of its own (on a GPU,
say) can walk `tree.root.children` and draw it, or recolour it first. `zvg.writer.write` turns a tree
back into a plain SVG. A parsed tree can be drawn from several threads at once.

## Command line

```sh
zig build run -- drawing.svg drawing.png --width 512
```

## Working on it

```sh
zig build check                 # compile everything
zig build test                  # unit tests
tools/fetch-reference.sh        # once: resvg and its test files
zig build suite -Doptimize=ReleaseSafe && tests/suite.py  # the score, and what no longer matches
tests/suite.py --damage 1 60    # spoil every test file at random: nothing may crash, hang or leak
```

[docs/PORTING.md](docs/PORTING.md) says how the Rust maps to the Zig. Credits are in
[NOTICE.md](NOTICE.md).

### Measure parsing and rendering

```sh
zig build bench -Doptimize=ReleaseFast
python3 tools/bench-scenes.py /tmp/zvg-scenes
zig-out/bin/zvg-bench /tmp/zvg-scenes/*.svg
```

You can also pass your own self-contained SVGs. The benchmark uses default options
without external fonts or image files. It prints a hash of the premultiplied RGBA
bytes and the median time per operation across seven batches of at least 10 ms.
Rendering reuses the parsed tree and includes pixel allocation and cleanup.
File reads, hashing and PNG encoding are outside the timings. Compare the same
files with the same Zig version, CPU target and build mode.

### Compare CPU renderers on Linux

Use the resvg checkout from `tools/fetch-reference.sh` and ThorVG 1.2.0
(revision `75f0860`) in `.ref/thorvg`. With Cargo, Meson, Ninja and a C++
compiler installed, run the following after building the benchmark and generating
the scenes above.

```sh
sh tools/compare/build.sh
taskset -c 2 python3 tools/compare/run.py /tmp/zvg-scenes/*.svg .ref/thorvg/test/res/test0.svg
```

Choose an available CPU in place of 2. The harness builds native release binaries
and sets ThorVG to zero worker threads with partial rendering disabled. Each
sample starts with SVG bytes in memory, constructs a fresh document, renders
into a new transparent RGBA buffer and frees it. Engine startup, file I/O and
the first warm-up are excluded. The filter tables stay warm between iterations.
Use self-contained SVGs with integer dimensions, no text and no embedded images.
The harness checks dimensions and reports the mean absolute difference per
premultiplied channel (0–255) against ZVG. Inspect differences before treating
timings as equivalent work. The engines can implement different SVG features.

GNU time (`/usr/bin/time`) measures peak resident memory in MiB per process,
including startup, allocator retention, warm-up and the output buffer. The
warm-up image is released before timing. Set `ROUNDS=3` for medians across
three fresh processes per engine. A zero error reported as `exact` means every
output byte matched. The comparison uses the SVG loader alone in ThorVG. ZVG
retains the default text and image support.

The scenes include controls for optimizations that depend on the artwork.
Compare `gradient` (four opaque layers) with `single-gradient`, `edges`
(repeated geometry) with `varied`, and `layers` (uniform background) with
`overlap`. Include your own artwork before extrapolating from these cases.

For a size-oriented CLI build with the default features, use
`zig build -Doptimize=ReleaseSmall --prefix zig-out/small`. Measure that
artifact separately from the ReleaseFast benchmark.

[Measured timings, memory, size and output differences](docs/BENCHMARKS.md) · [Next rasterizer target](docs/BENCHMARKS.md#next-target-varied-geometry)
