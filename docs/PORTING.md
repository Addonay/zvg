# Porting rules

zvg is a Zig 0.17.1 port of resvg (`usvg`, `svgtypes`, `resvg`), `tiny-skia`,
`roxmltree`, `simplecss` and `filtra`. The Rust is in `.ref/`. Port it **line by
line, with the same maths, the same order of operations, the same f32/f64 and
the same constants**: the result is compared with resvg's pictures, and one
different rounding shows. Do not simplify, do not invent, do not leave out a
branch, no TODOs, no stubs. If Rust does something odd, do it too.

## Names

- Types keep their name. Functions and methods go from `snake_case` to
  `camelCase`: `pre_concat` -> `preConcat`. Fields, enum tags and variables stay
  `snake_case`: `LineCap::MiterClip` -> `.miter_clip`, `XMidYMid` -> `.x_mid_y_mid`.
- `Foo::new(..)`/`Foo::default()`: a decl literal `init(..)` / `pub const default`.
  `from_xywh` -> `fromXywh`, `Transform::identity()` -> `.identity`.
- Enums with data are `union(enum)`.
- Getters of plain fields (`fn width(&self)`) are dropped: the field is public.
  A getter that computes stays a method. EXCEPTION, because the fields are left,
  top, right, bottom: `Rect`, `NonZeroRect`, `IntRect` have `x() y() width() height()`
  methods, and fields `left top right bottom` (`IntRect`: fields `x y width height`
  as in Rust, methods `left() top() right() bottom()`). `Size`/`IntSize`: fields `width height`.
- Two functions that would clash after conversion: keep both, add a word.

## Types

- `strict-num` types (`NormalizedF32`, `PositiveF32`, `NonZeroPositiveF32`,
  `FiniteF32`) are plain `f32`. Where Rust validates (`new` -> Option) or clamps
  (`new_clamped`), do that with the helpers in `src/path/scalar.zig`:
  `normalized(f32) ?f32`, `normalizedClamped(f32) f32` (NaN -> 0), `nonZeroPositive(f32) ?f32`,
  `approxEqUlps(a, b, ulps) bool`, `approxZeroUlps(a, ulps) bool`, `isValidLength(f32) bool`.
- `Arc<T>`, `Box<T>`, `Rc<T>` -> `*T` in the arena. `Arc::ptr_eq` -> `==`.
- `Vec<T>` that is done growing -> `[]const T`; growing -> `std.ArrayList(T)`.
- `String`/`&str` -> `[]const u8`. `char` -> `u21`. `NonEmptyString` -> `[]const u8`.
- `Option<T>` -> `?T`. `HashMap<String, V>` -> `std.StringHashMapUnmanaged(V)`.
- `log::warn!` -> `log.warn` with `const log = std.log.scoped(.zvg);`

## Memory and errors

- **Allocators are arenas.** Never write `free`, `deinit` or `errdefer` for
  things allocated from the allocator you were given; the caller drops the lot.
  Parameter name `arena: Allocator`, first parameter (after `self`).
  Exceptions: `Pixmap` and `Mask` own memory from a `gpa` and have `deinit(gpa)`.
- Everything that allocates returns `Allocator.Error!T`. "Nothing" (Rust `Option`)
  is `Allocator.Error!?T`. Never `catch unreachable` an allocation, never `catch {}`.
- Overflowing integer maths panics in Zig. `wrapping_*` -> `+% -% *%`,
  `saturating_*` -> `+| -| *|`, `checked_*` -> `std.math.add(..) catch return null`.
  Rust `as` from float to int saturates and maps NaN to 0: use
  `std.math.lossyCast(T, x)`. Never `@intFromFloat` on a value from a file.
- Input is hostile: no `.?`, `unreachable`, or unchecked index on something the
  file decides. Rust `.unwrap()` that is provably fine may be `.?`.
- Rust slices panic on bad ranges, `get()` does not: check before indexing.

## Zig 0.17.1 (newer than you know: look in ~/.zvm/0.17.1/lib/std when unsure)

- `var list: std.ArrayList(T) = .empty; try list.append(a, x); list.items; try list.toOwnedSlice(a)`.
- `std.StringHashMapUnmanaged(V) = .empty`, `map.put(a, k, v)`, `map.get(k)`.
- `std.StaticStringMap(V).initComptime(.{ .{ "a", .x }, ... })`.
- `@backingInt(e)` is the new `@intFromEnum(e)`; `@fromBackingInt(i)` the new `@enumFromInt(i)`.
- Files: `std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(n))` with an `io: std.Io`.
- No `usingnamespace`, no `async`. `@"align"`, `@"error"` for keyword names.
- Unused parameters: `_ = x;`. Unused locals and `var` never changed are errors.
- `@min/@max/@abs/@sqrt/@floor/@ceil/@round/@trunc/@mulAdd` are builtins. f32 `.powi(2)` is `x * x`.
  Rust `f32::min/max` ignore NaN like `@min/@max`.
- `@Vector(8, f32)` for tiny-skia's `wide` types (`f32x8`): plain operators, `@splat`, `@select`, `@reduce`.
  A Rust "mask" vector used as a number becomes `@Vector(8, bool)`.
- Decl literals: `const t: Transform = .identity;`, `.fromRow(...)`.
- Numbers parse with `std.fmt.parseFloat`.

## Style

A short `//!` on top saying what the file does and which Rust file it is from
(`Port of usvg/src/parser/style.rs.`). `///` on public things, saying why or
what for, not repeating the name. Comments in plain, short English. Port the
Rust `#[cfg(test)]` tests that are there as Zig `test` blocks in the same file.

## Checking your work

- `tools/check-one.sh path/stroker.zig` compiles and tests files by path in
  `src/`, every public declaration included. It takes seconds. Use only this and
  `zig fmt`. Do **not** run `zig build`, `zig build test`, the suite, cargo,
  benchmarks or git.
- Write **all** your code first, then check. If a file you import is another
  agent's and is not there yet, write against the names these rules give. When
  you are done and it is still missing, wait with `sleep 60` a few times, then
  finish and say what was not compiled. **Never create or edit another agent's
  files, `src/tree.zig`, `src/options.zig` or `build.zig`**; if one has to
  change, say so in your report.
- Files over about 1200 lines cannot be written in one go: write them in parts.

## Who writes what

Rust file -> Zig file. Imports are relative. `root.zig` re-exports the folder's
public types under their own names.

| Agent | Rust | Zig (in `src/`) |
|---|---|---|
| path | `tiny-skia/path/src/*` but stroker, dash; `strict-num` helpers | `path/{root,scalar,rect,size,transform,path,path_builder,path_geometry}.zig` (`f32x2/f32x4` are `@Vector`). `Point` is re-exported by root. `Path{verbs,points,bounds}` with `stroke(arena, Stroke, res_scale) !?Path`, `dash(arena, StrokeDash, res_scale) !?Path`, `transform(arena, Transform) !?Path`, `computeTightBounds() ?Rect`, `segments() PathSegmentsIter`. `PathBuilder` methods take `arena` and return errors; `finish(arena) !?Path`; `fromRect(arena, Rect) !Path` |
| stroke | `tiny-skia/path/src/{stroker,dash}.rs` | `path/{stroker,dash}.zig`: `Stroke, LineCap, LineJoin, PathStroker`, `StrokeDash{array,offset,interval_len,first_len,first_index}` with `init(arena, []const f32, f32) !?StrokeDash` |
| edges | `tiny-skia/src/{fixed_point,math,edge,edge_builder,edge_clipper,line_clipper,path_geometry,geom}.rs, path64/*` | `raster/{fixed_point,math,edge,edge_builder,edge_clipper,line_clipper,path_geometry,geom}.zig, raster/path64/*.zig` |
| scan | `tiny-skia/src/{alpha_runs,blitter}.rs, scan/*` | `raster/{alpha_runs,blitter}.zig, raster/scan/{root,path,path_aa,hairline,hairline_aa}.zig`. `Blitter` is `{ ctx: *anyopaque, vtable: *const VTable }` with methods `blitH blitAntiH blitV blitAntiH2 blitAntiV2 blitRect blitMask` |
| painter | `tiny-skia/src/{mask,pixmap,painter,color,blend_mode}.rs, shaders/*` | `raster/{root,mask,pixmap,painter,color,blend_mode}.zig, raster/shaders/{root,gradient,linear_gradient,radial_gradient,sweep_gradient,pattern}.zig`. `Shader` is a `union(enum)`. No PNG in pixmap |
| pipeline | `tiny-skia/src/{pipeline,wide}/*` | `raster/pipeline/{root,highp,lowp,blitter}.zig` |
| svgtypes | `resvg/crates/svgtypes/src/*` | `svgtypes/*.zig`, same file names. Parsers are plain functions/iterators over `[]const u8`; errors are one `Error` set |
| xml | `roxmltree`, `simplecss` (see also `zig-xml`, `nektro-xml`) | `xml.zig`, `css.zig` |
| svgtree | `usvg/src/parser/svgtree/*` | `parser/svgtree/{root,names,parse,text}.zig` (`AId`, `EId` are enums with tags in snake_case, `fromStr`, `toStr`) |
| convert | `usvg/src/parser/{mod,converter,style,shapes,switch,use_node,units,marker,options}.rs` | `parser/{root,converter,style,shapes,switch,use_node,units,marker}.zig` |
| paint | `usvg/src/parser/{paint_server,clippath,mask,image}.rs`, `data-url`, `imagesize` | `parser/{paint_server,clippath,mask,image,data_url,image_size}.zig` |
| render | `resvg/src/{render,path,clip,mask,image,geom,lib}.rs` | `render/{root,path,clip,mask,image,geom}.zig` |
| filter | `usvg/src/parser/filter.rs`, `usvg/src/tree/filter.rs`, `filtra-repo/{filtra_types,filtra_core,filtra}`, `resvg/src/filter.rs` | `parser/filter.zig`, `filter/{types,root,core,plan,planner,buffers,executor}.zig`, `render/filter.zig`. `filter/types.zig`: `Filter{ id, region, nodes: []const Node }` with `rect() NonZeroRect`; `Primitive.image: *tree.Group` |
| kernels | `filtra-repo/filtra_kernels/src/*` | `filter/kernels/*.zig`, same file names, `root.zig` for `lib.rs` |
| text | `usvg/src/text/{mod,cache,layout,flatten,colr}.rs` | `text/{root,cache,layout,flatten,colr}.zig` |
| textparse | `usvg/src/parser/text.rs`, `usvg/src/text/fontdb.rs`, `unicode-vo`, `crates/fontdb` | `parser/text.zig`, `text/{fontdb,vertical_orientation}.zig` |
| shape | what `usvg/src/text` takes from `parley_engine` and `skrifa` | `text/{harfbuzz,font,shaper,bidi,script}.zig` |
| writer | `usvg/src/writer.rs`, `xmlwriter` | `writer.zig` |

## Shared shapes the table does not say

- Parser functions take `(node: svgtree.SvgNode, state: *const converter.State, cache: *converter.Cache, ...)`.
  `State`: fields as in Rust, plus `opt: *const Options` (from `../options.zig`; the resolvers are in it).
  `Cache`: as in Rust, plus `arena: Allocator` for everything that ends up in the tree. Functions that get
  the cache allocate from `cache.arena` and take no other allocator.
- `SvgNode` is a small value: `{ doc: *const Document, id: NodeId, d: *const NodeData }`.
  `node.attribute(T, .fill) ?T` is `node.attribute::<T>(AId::Fill)`; it goes through
  `T.parseAttribute(node: SvgNode, aid: AId, value: []const u8) ?T` when `T` has it, and a `switch (T)` in
  `svgtree/root.zig` for `f32, []const u8, Transform, svgtypes.*, tree enums, units.Units`. Enums from
  `tree.zig` parse there too (`impl FromValue`/`EnumFromStr` in style.rs, text.rs ...: all in one place,
  `parser/svgtree/values.zig`, by the svgtree agent).
- `parser/root.zig`: `parse(gpa, data: []const u8, options: *const Options) Error!*tree.Tree`, gzip included
  (`std.compress.flate`). `Error = error{ NotUtf8, MalformedGzip, ElementsLimitReached, InvalidSize, ParsingFailed, OutOfMemory }`.
- Text goes in through `text.convert(text: *tree.Text, resolver: FontResolver, cache: *converter.Cache) !?void`
  (null: could not be laid out); `build_options.text == false` leaves text out.
- Rendering: `render/root.zig`: `render(gpa, tree: *const Tree, ts: Transform, pixmap: *raster.PixmapMut) Allocator.Error!void`,
  `renderNode(gpa, node, ts, pixmap) !?void`. A `Context{ gpa, max_bbox, needed_bbox }` is passed along. Per path, a
  short-lived arena over `gpa`; layers are `Pixmap`s freed as soon as they are drawn.
- Picture files: `render/image.zig` decodes with the `wuffz` module (`wuffz.Image.decodeWithOptions(gpa, bytes, .{ .format = .rgba8_premultiplied })`
  -> `.pixels .width .height`), only when `build_options.images`.
- HarfBuzz is linked in when `build_options.text`; `text/harfbuzz.zig` declares the C functions by hand (`extern fn hb_...`).
  Headers: `~/.cache/zig/p/N-V-__8AAJ5J4QV1Qw46kP_V9eNRdRVk9Cp65YNLuECHurpK.tar.gz`, unpacked in `.ref/harfbuzz`.
