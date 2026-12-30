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
zig fetch --save git+https://github.com/Addonay/zvg.git#v0.1.1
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
