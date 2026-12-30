//! Port of tiny-skia/tests/integration/{fill,stroke,dash,skia_dash,hairline,
//! gradients,pattern,mask,pixmap,path,gamma}.rs (png.rs is left out). Each test
//! draws the same picture as the Rust test and compares it exactly with the PNG
//! in `.ref/tiny-skia/tests/images`, after premultiplying the PNG the way
//! tiny-skia's `Pixmap::load_png` does. Without that folder the tests are skipped.
const std = @import("std");
const wuffz = @import("wuffz");
const raster = @import("root.zig");
const color = @import("color.zig");

const Allocator = std.mem.Allocator;
const Pixmap = raster.Pixmap;
const PixmapRef = raster.PixmapRef;
const PixmapMut = raster.PixmapMut;
const Mask = raster.Mask;
const Paint = raster.Paint;
const Stroke = raster.Stroke;
const Transform = raster.Transform;
const Rect = raster.Rect;
const IntRect = raster.IntRect;
const Point = raster.Point;
const Path = raster.Path;
const PathSegment = raster.PathSegment;
const PathBuilder = raster.PathBuilder;
const FillRule = raster.FillRule;
const Color = raster.Color;
const ColorU8 = raster.ColorU8;
const PremultipliedColorU8 = raster.PremultipliedColorU8;
const LineCap = raster.LineCap;
const LineJoin = raster.LineJoin;
const StrokeDash = raster.StrokeDash;
const BlendMode = raster.BlendMode;
const GradientStop = raster.GradientStop;
const SpreadMode = raster.SpreadMode;
const PixmapPaint = raster.PixmapPaint;
const FilterQuality = raster.FilterQuality;
const painter = raster.painter;

const gpa = std.testing.allocator;
const images_dir = ".ref/tiny-skia/tests/images/";

/// Reads `tests/images/<name>` the way `Pixmap::load_png` does: decode to RGBA8,
/// then premultiply every colour channel by alpha with `premultiply_u8`.
fn loadPng(name: []const u8) !Pixmap {
    const bytes = try readPicture(name);
    defer gpa.free(bytes);

    var img = try wuffz.Image.decode(gpa, bytes, .rgba8);
    defer img.deinit();

    const w: usize = img.width;
    const h: usize = img.height;
    const data = try gpa.alloc(u8, w * h * 4);
    errdefer gpa.free(data);
    for (0..h) |y| {
        const src = img.row(y);
        const dst = data[y * w * 4 ..][0 .. w * 4];
        var x: usize = 0;
        while (x < w) : (x += 1) {
            const a = src[x * 4 + 3];
            dst[x * 4 + 0] = color.premultiplyU8(src[x * 4 + 0], a);
            dst[x * 4 + 1] = color.premultiplyU8(src[x * 4 + 1], a);
            dst[x * 4 + 2] = color.premultiplyU8(src[x * 4 + 2], a);
            dst[x * 4 + 3] = a;
        }
    }
    return Pixmap.fromVec(data, @intCast(w), @intCast(h)).?;
}

/// The bytes of a picture under `images_dir`. Skips the test when the folder is missing.
fn readPicture(name: []const u8) ![]u8 {
    const io = std.testing.io;
    const dir = std.Io.Dir.cwd();
    dir.access(io, images_dir, .{}) catch return error.SkipZigTest;
    var path_buf: [512]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, "{s}{s}", .{ images_dir, name });
    return dir.readFileAlloc(io, path, gpa, .unlimited);
}

/// Reads `tests/images/<name>` as a grayscale mask (`Mask::load_png`).
fn loadMaskPng(name: []const u8) !Mask {
    const bytes = try readPicture(name);
    defer gpa.free(bytes);

    var img = try wuffz.Image.decode(gpa, bytes, .gray8);
    defer img.deinit();

    const w: usize = img.width;
    const h: usize = img.height;
    const data = try gpa.alloc(u8, w * h);
    errdefer gpa.free(data);
    for (0..h) |y| {
        @memcpy(data[y * w ..][0..w], img.row(y)[0..w]);
    }
    return Mask.fromVec(data, @intCast(w), @intCast(h)).?;
}

/// Compares two byte buffers of pixels (`bpp` bytes each, `width` pixels per row)
/// and prints the picture name, the number of differing pixels, the largest
/// channel difference and the first differing pixel with both values.
fn expectSame(name: []const u8, width: usize, bpp: usize, actual: []const u8, expected: []const u8) !void {
    if (actual.len != expected.len) {
        std.debug.print("picture {s}: {d} bytes, expected {d} bytes\n", .{ name, actual.len, expected.len });
        return error.TestExpectedEqual;
    }
    var differing: usize = 0;
    var largest: u8 = 0;
    var first: ?usize = null;
    var p: usize = 0;
    while (p * bpp < actual.len) : (p += 1) {
        const a = actual[p * bpp ..][0..bpp];
        const e = expected[p * bpp ..][0..bpp];
        if (std.mem.eql(u8, a, e)) continue;
        differing += 1;
        if (first == null) first = p;
        for (a, e) |ca, ce| {
            largest = @max(largest, if (ca > ce) ca - ce else ce - ca);
        }
    }
    const fp = first orelse return;
    std.debug.print(
        "picture {s}: {d} differing pixels, largest channel difference {d}, first at ({d}, {d}): actual {any}, expected {any}\n",
        .{
            name,
            differing,
            largest,
            fp % width,
            fp / width,
            actual[fp * bpp ..][0..bpp],
            expected[fp * bpp ..][0..bpp],
        },
    );
    return error.TestExpectedEqual;
}

/// `assert_eq!(pixmap, Pixmap::load_png(name))`.
fn expectPicture(name: []const u8, actual: *const Pixmap) !void {
    var expected = try loadPng(name);
    defer expected.deinit(gpa);
    if (actual.width != expected.width or actual.height != expected.height) {
        std.debug.print("picture {s}: size {d}x{d}, expected {d}x{d}\n", .{ name, actual.width, actual.height, expected.width, expected.height });
        return error.TestExpectedEqual;
    }
    try expectSame(name, actual.width, 4, actual.data, expected.data);
}

/// `assert_eq!(mask, Mask::load_png(name))`.
fn expectMaskPicture(name: []const u8, actual: *const Mask) !void {
    var expected = try loadMaskPng(name);
    defer expected.deinit(gpa);
    if (actual.width != expected.width or actual.height != expected.height) {
        std.debug.print("picture {s}: size {d}x{d}, expected {d}x{d}\n", .{ name, actual.width, actual.height, expected.width, expected.height });
        return error.TestExpectedEqual;
    }
    try expectSame(name, actual.width, 1, actual.data, expected.data);
}

/// `pixmap.fill_rect(rect, paint, ts, mask)`.
fn fillRect(pm: *Pixmap, rect: Rect, paint: *const Paint, ts: Transform, mask: ?*const Mask) !void {
    try painter.pixmapFillRect(pm, gpa, rect, paint, ts, mask);
}

/// `pixmap.fill_path(path, paint, rule, ts, mask)`.
fn fillPath(pm: *Pixmap, path: *const Path, paint: *const Paint, rule: FillRule, ts: Transform, mask: ?*const Mask) !void {
    try painter.pixmapFillPath(pm, gpa, path, paint, rule, ts, mask);
}

/// `pixmap.stroke_path(path, paint, stroke, ts, mask)`.
fn strokePath(pm: *Pixmap, path: *const Path, paint: *const Paint, stroke: *const Stroke, ts: Transform, mask: ?*const Mask) !void {
    try painter.pixmapStrokePath(pm, gpa, path, paint, stroke, ts, mask);
}

/// `pixmap.draw_pixmap(x, y, src, paint, ts, mask)`.
fn drawPixmap(pm: *Pixmap, x: i32, y: i32, src: PixmapRef, paint: *const PixmapPaint, ts: Transform, mask: ?*const Mask) !void {
    try painter.pixmapDrawPixmap(pm, gpa, x, y, src, paint, ts, mask);
}

/// `Pixmap::new(w, h).unwrap()`.
fn newPixmap(w: u32, h: u32) !Pixmap {
    return (try Pixmap.init(gpa, w, h)).?;
}

/// `Rect::from_xywh(..).unwrap()`.
fn rectXywh(x: f32, y: f32, w: f32, h: f32) Rect {
    return Rect.fromXywh(x, y, w, h).?;
}

/// `Rect::from_ltrb(..).unwrap()`.
fn rectLtrb(l: f32, t: f32, r: f32, b: f32) Rect {
    return Rect.fromLtrb(l, t, r, b).?;
}

/// `Paint::default()` with the colour `set_color_rgba8(50, 127, 150, 200)`.
fn paintC(anti_alias: bool) Paint {
    var paint: Paint = .default;
    paint.setColorRgba8(50, 127, 150, 200);
    paint.anti_alias = anti_alias;
    return paint;
}

// ---------------------------------------------------------------- fill.rs

test "fill: horizontal_line" {
    const paint = paintC(false);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    var pb: PathBuilder = .init;
    try pb.moveTo(a, 10.0, 10.0);
    try pb.lineTo(a, 90.0, 10.0);
    const path = (try pb.finish(a)).?;

    var pixmap = try newPixmap(100, 100);
    defer pixmap.deinit(gpa);
    try fillPath(&pixmap, &path, &paint, .winding, .identity, null);

    try expectPicture("fill/empty.png", &pixmap);
}

test "fill: vertical_line" {
    const paint = paintC(false);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    var pb: PathBuilder = .init;
    try pb.moveTo(a, 10.0, 10.0);
    try pb.lineTo(a, 10.0, 90.0);
    const path = (try pb.finish(a)).?;

    var pixmap = try newPixmap(100, 100);
    defer pixmap.deinit(gpa);
    try fillPath(&pixmap, &path, &paint, .winding, .identity, null);

    try expectPicture("fill/empty.png", &pixmap);
}

test "fill: single_line" {
    const paint = paintC(false);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    var pb: PathBuilder = .init;
    try pb.moveTo(a, 10.0, 10.0);
    try pb.lineTo(a, 90.0, 90.0);
    const path = (try pb.finish(a)).?;

    var pixmap = try newPixmap(100, 100);
    defer pixmap.deinit(gpa);
    try fillPath(&pixmap, &path, &paint, .winding, .identity, null);

    try expectPicture("fill/empty.png", &pixmap);
}

test "fill: int_rect" {
    const paint = paintC(false);
    const rect = rectXywh(10.0, 15.0, 80.0, 70.0);

    var pixmap = try newPixmap(100, 100);
    defer pixmap.deinit(gpa);
    try fillRect(&pixmap, rect, &paint, .identity, null);

    try expectPicture("fill/int-rect.png", &pixmap);
}

test "fill: float_rect" {
    const paint = paintC(false);
    const rect = rectXywh(10.3, 15.4, 80.5, 70.6);

    var pixmap = try newPixmap(100, 100);
    defer pixmap.deinit(gpa);
    try fillRect(&pixmap, rect, &paint, .identity, null);

    try expectPicture("fill/float-rect.png", &pixmap);
}

test "fill: int_rect_aa" {
    const paint = paintC(true);
    const rect = rectXywh(10.0, 15.0, 80.0, 70.0);

    var pixmap = try newPixmap(100, 100);
    defer pixmap.deinit(gpa);
    try fillRect(&pixmap, rect, &paint, .identity, null);

    try expectPicture("fill/int-rect-aa.png", &pixmap);
}

test "fill: float_rect_aa" {
    const paint = paintC(true);
    const rect = rectXywh(10.3, 15.4, 80.5, 70.6);

    var pixmap = try newPixmap(100, 100);
    defer pixmap.deinit(gpa);
    try fillRect(&pixmap, rect, &paint, .identity, null);

    try expectPicture("fill/float-rect-aa.png", &pixmap);
}

test "fill: float_rect_aa_highp" {
    var paint = paintC(true);
    paint.force_hq_pipeline = true;
    const rect = rectXywh(10.3, 15.4, 80.5, 70.6);

    var pixmap = try newPixmap(100, 100);
    defer pixmap.deinit(gpa);
    try fillRect(&pixmap, rect, &paint, .identity, null);

    try expectPicture("fill/float-rect-aa-highp.png", &pixmap);
}

test "fill: tiny_float_rect" {
    const paint = paintC(false);
    const rect = rectXywh(1.3, 1.4, 0.5, 0.6);
    var pixmap = try newPixmap(3, 3);
    defer pixmap.deinit(gpa);
    try fillRect(&pixmap, rect, &paint, .identity, null);

    const t: PremultipliedColorU8 = ColorU8.fromRgba(0, 0, 0, 0).premultiply();
    const c: PremultipliedColorU8 = ColorU8.fromRgba(50, 127, 150, 200).premultiply();
    const expected = [_]PremultipliedColorU8{
        t, t, t,
        t, c, t,
        t, t, t,
    };
    try expectSame("fill: tiny_float_rect pixels", 3, 4, std.mem.sliceAsBytes(pixmap.pixels()), std.mem.sliceAsBytes(&expected));
}

test "fill: tiny_float_rect_aa" {
    const paint = paintC(true);
    const rect = rectXywh(1.3, 1.4, 0.5, 0.6);
    var pixmap = try newPixmap(3, 3);
    defer pixmap.deinit(gpa);
    try fillRect(&pixmap, rect, &paint, .identity, null);

    const t: PremultipliedColorU8 = ColorU8.fromRgba(0, 0, 0, 0).premultiply();
    const c: PremultipliedColorU8 = ColorU8.fromRgba(51, 128, 153, 60).premultiply();
    const expected = [_]PremultipliedColorU8{
        t, t, t,
        t, c, t,
        t, t, t,
    };
    try expectSame("fill: tiny_float_rect_aa pixels", 3, 4, std.mem.sliceAsBytes(pixmap.pixels()), std.mem.sliceAsBytes(&expected));
}

test "fill: tiny_rect_aa" {
    var paint: Paint = .default;
    paint.setColorRgba8(0, 0, 0, 0);
    paint.anti_alias = true;
    const rect = rectXywh(0.7, 0.0, 1.0, 2.0);
    var pixmap = try newPixmap(10, 10);
    defer pixmap.deinit(gpa);
    try fillRect(&pixmap, rect, &paint, .identity, null);
}

test "fill: float_rect_clip_top_left_aa" {
    const paint = paintC(true);
    const rect = rectXywh(-10.3, -20.4, 100.5, 70.2);

    var pixmap = try newPixmap(100, 100);
    defer pixmap.deinit(gpa);
    try fillRect(&pixmap, rect, &paint, .identity, null);

    try expectPicture("fill/float-rect-clip-top-left-aa.png", &pixmap);
}

test "fill: float_rect_clip_top_right_aa" {
    const paint = paintC(true);
    const rect = rectXywh(60.3, -20.4, 100.5, 70.2);

    var pixmap = try newPixmap(100, 100);
    defer pixmap.deinit(gpa);
    try fillRect(&pixmap, rect, &paint, .identity, null);

    try expectPicture("fill/float-rect-clip-top-right-aa.png", &pixmap);
}

test "fill: float_rect_clip_bottom_right_aa" {
    const paint = paintC(true);
    const rect = rectXywh(60.3, 40.4, 100.5, 70.2);

    var pixmap = try newPixmap(100, 100);
    defer pixmap.deinit(gpa);
    try fillRect(&pixmap, rect, &paint, .identity, null);

    try expectPicture("fill/float-rect-clip-bottom-right-aa.png", &pixmap);
}

test "fill: int_rect_with_ts_clip_right" {
    const paint = paintC(false);
    const rect = rectXywh(0.0, 0.0, 100.0, 100.0);

    var pixmap = try newPixmap(100, 100);
    defer pixmap.deinit(gpa);
    try fillRect(&pixmap, rect, &paint, Transform.fromRow(1.0, 0.0, 0.0, 1.0, 0.5, 0.5), null);

    try expectPicture("fill/int-rect-with-ts-clip-right.png", &pixmap);
}

test "fill: open_polygon" {
    const paint = paintC(false);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    var pb: PathBuilder = .init;
    try pb.moveTo(a, 75.160671, 88.756136);
    try pb.lineTo(a, 24.797274, 88.734053);
    try pb.lineTo(a, 9.255130, 40.828792);
    try pb.lineTo(a, 50.012955, 11.243795);
    try pb.lineTo(a, 90.744819, 40.864522);
    const path = (try pb.finish(a)).?;

    var pixmap = try newPixmap(100, 100);
    defer pixmap.deinit(gpa);
    try fillPath(&pixmap, &path, &paint, .winding, .identity, null);

    try expectPicture("fill/polygon.png", &pixmap);
}

// Must be the same a open.
test "fill: closed_polygon" {
    const paint = paintC(false);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    var pb: PathBuilder = .init;
    try pb.moveTo(a, 75.160671, 88.756136);
    try pb.lineTo(a, 24.797274, 88.734053);
    try pb.lineTo(a, 9.255130, 40.828792);
    try pb.lineTo(a, 50.012955, 11.243795);
    try pb.lineTo(a, 90.744819, 40.864522);
    try pb.close(a); // the only difference
    const path = (try pb.finish(a)).?;

    var pixmap = try newPixmap(100, 100);
    defer pixmap.deinit(gpa);
    try fillPath(&pixmap, &path, &paint, .winding, .identity, null);

    try expectPicture("fill/polygon.png", &pixmap);
}

test "fill: winding_star" {
    const paint = paintC(false);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    var pb: PathBuilder = .init;
    try pb.moveTo(a, 50.0, 7.5);
    try pb.lineTo(a, 75.0, 87.5);
    try pb.lineTo(a, 10.0, 37.5);
    try pb.lineTo(a, 90.0, 37.5);
    try pb.lineTo(a, 25.0, 87.5);
    const path = (try pb.finish(a)).?;

    var pixmap = try newPixmap(100, 100);
    defer pixmap.deinit(gpa);
    try fillPath(&pixmap, &path, &paint, .winding, .identity, null);

    try expectPicture("fill/winding-star.png", &pixmap);
}

test "fill: even_odd_star" {
    const paint = paintC(false);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    var pb: PathBuilder = .init;
    try pb.moveTo(a, 50.0, 7.5);
    try pb.lineTo(a, 75.0, 87.5);
    try pb.lineTo(a, 10.0, 37.5);
    try pb.lineTo(a, 90.0, 37.5);
    try pb.lineTo(a, 25.0, 87.5);
    const path = (try pb.finish(a)).?;

    var pixmap = try newPixmap(100, 100);
    defer pixmap.deinit(gpa);
    try fillPath(&pixmap, &path, &paint, .even_odd, .identity, null);

    try expectPicture("fill/even-odd-star.png", &pixmap);
}

test "fill: quad_curve" {
    const paint = paintC(false);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    var pb: PathBuilder = .init;
    try pb.moveTo(a, 10.0, 15.0);
    try pb.quadTo(a, 95.0, 35.0, 75.0, 90.0);
    const path = (try pb.finish(a)).?;

    var pixmap = try newPixmap(100, 100);
    defer pixmap.deinit(gpa);
    try fillPath(&pixmap, &path, &paint, .even_odd, .identity, null);

    try expectPicture("fill/quad.png", &pixmap);
}

test "fill: cubic_curve" {
    const paint = paintC(false);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    var pb: PathBuilder = .init;
    try pb.moveTo(a, 10.0, 15.0);
    try pb.cubicTo(a, 95.0, 35.0, 0.0, 75.0, 75.0, 90.0);
    const path = (try pb.finish(a)).?;

    var pixmap = try newPixmap(100, 100);
    defer pixmap.deinit(gpa);
    try fillPath(&pixmap, &path, &paint, .even_odd, .identity, null);

    try expectPicture("fill/cubic.png", &pixmap);
}

test "fill: memset2d" {
    var paint: Paint = .default;
    paint.setColorRgba8(50, 127, 150, 255); // Must be opaque to trigger memset2d.
    paint.anti_alias = false;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    const path = try PathBuilder.fromRect(a, rectLtrb(10.0, 10.0, 90.0, 90.0));

    var pixmap = try newPixmap(100, 100);
    defer pixmap.deinit(gpa);
    try fillPath(&pixmap, &path, &paint, .winding, .identity, null);

    try expectPicture("fill/memset2d.png", &pixmap);
}

// Make sure we do not write past pixmap memory.
test "fill: memset2d_out_of_bounds" {
    var paint: Paint = .default;
    paint.setColorRgba8(50, 127, 150, 255); // Must be opaque to trigger memset2d.
    paint.anti_alias = false;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    const path = try PathBuilder.fromRect(a, rectLtrb(50.0, 50.0, 120.0, 120.0));

    var pixmap = try newPixmap(100, 100);
    defer pixmap.deinit(gpa);
    try fillPath(&pixmap, &path, &paint, .winding, .identity, null);

    try expectPicture("fill/memset2d-2.png", &pixmap);
}

// Not sure how to properly test anti-aliasing,
// so for now simply check that it actually applied.
test "fill: fill_aa" {
    const paint = paintC(true);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    var pb: PathBuilder = .init;
    try pb.moveTo(a, 50.0, 7.5);
    try pb.lineTo(a, 75.0, 87.5);
    try pb.lineTo(a, 10.0, 37.5);
    try pb.lineTo(a, 90.0, 37.5);
    try pb.lineTo(a, 25.0, 87.5);
    const path = (try pb.finish(a)).?;

    var pixmap = try newPixmap(100, 100);
    defer pixmap.deinit(gpa);
    try fillPath(&pixmap, &path, &paint, .even_odd, .identity, null);

    try expectPicture("fill/star-aa.png", &pixmap);
}

test "fill: overflow_in_walk_edges_1" {
    const paint = paintC(false);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    var pb: PathBuilder = .init;
    try pb.moveTo(a, 10.0, 20.0);
    try pb.cubicTo(a, 39.0, 163.0, 117.0, 61.0, 130.0, 70.0);
    const path = (try pb.finish(a)).?;

    // Must not panic.
    var pixmap = try newPixmap(100, 100);
    defer pixmap.deinit(gpa);
    try fillPath(&pixmap, &path, &paint, .winding, .identity, null);
}

test "fill: clip_line_1" {
    const paint = paintC(false);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    var pb: PathBuilder = .init;
    try pb.moveTo(a, 50.0, -15.0);
    try pb.lineTo(a, -15.0, 50.0);
    try pb.lineTo(a, 50.0, 115.0);
    try pb.lineTo(a, 115.0, 50.0);
    try pb.close(a);
    const path = (try pb.finish(a)).?;

    var pixmap = try newPixmap(100, 100);
    defer pixmap.deinit(gpa);
    try fillPath(&pixmap, &path, &paint, .winding, .identity, null);

    try expectPicture("fill/clip-line-1.png", &pixmap);
}

test "fill: clip_line_2" {
    const paint = paintC(false);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    // This strange path forces `line_clipper::clip` to return an empty array.
    // And we're checking that this case is handled correctly.
    var pb: PathBuilder = .init;
    try pb.moveTo(a, 0.0, -1.0);
    try pb.lineTo(a, 50.0, 0.0);
    try pb.lineTo(a, 0.0, 50.0);
    try pb.close(a);
    const path = (try pb.finish(a)).?;

    var pixmap = try newPixmap(100, 100);
    defer pixmap.deinit(gpa);
    try fillPath(&pixmap, &path, &paint, .winding, .identity, null);

    try expectPicture("fill/clip-line-2.png", &pixmap);
}

test "fill: clip_quad" {
    const paint = paintC(false);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    var pb: PathBuilder = .init;
    try pb.moveTo(a, 10.0, 85.0);
    try pb.quadTo(a, 150.0, 150.0, 85.0, 15.0);
    const path = (try pb.finish(a)).?;

    var pixmap = try newPixmap(100, 100);
    defer pixmap.deinit(gpa);
    try fillPath(&pixmap, &path, &paint, .winding, .identity, null);

    try expectPicture("fill/clip-quad.png", &pixmap);
}

test "fill: clip_cubic_1" {
    const paint = paintC(false);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    // `line_clipper::clip` produces 2 points for this path.
    var pb: PathBuilder = .init;
    try pb.moveTo(a, 10.0, 50.0);
    try pb.cubicTo(a, 0.0, 175.0, 195.0, 70.0, 75.0, 20.0);
    const path = (try pb.finish(a)).?;

    var pixmap = try newPixmap(100, 100);
    defer pixmap.deinit(gpa);
    try fillPath(&pixmap, &path, &paint, .winding, .identity, null);

    try expectPicture("fill/clip-cubic-1.png", &pixmap);
}

test "fill: clip_cubic_2" {
    const paint = paintC(false);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    // `line_clipper::clip` produces 3 points for this path.
    var pb: PathBuilder = .init;
    try pb.moveTo(a, 10.0, 50.0);
    try pb.cubicTo(a, 10.0, 40.0, 90.0, 120.0, 125.0, 20.0);
    const path = (try pb.finish(a)).?;

    var pixmap = try newPixmap(100, 100);
    defer pixmap.deinit(gpa);
    try fillPath(&pixmap, &path, &paint, .winding, .identity, null);

    try expectPicture("fill/clip-cubic-2.png", &pixmap);
}

test "fill: aa_endless_loop" {
    var paint: Paint = .default;
    paint.anti_alias = true;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    // This path was causing an endless loop before.
    var pb: PathBuilder = .init;
    try pb.moveTo(a, 2.1537175, 11.560721);
    try pb.quadTo(a, 1.9999998, 10.787931, 2.0, 10.0);
    const path = (try pb.finish(a)).?;

    // Must not loop.
    var pixmap = try newPixmap(100, 100);
    defer pixmap.deinit(gpa);
    try fillPath(&pixmap, &path, &paint, .winding, .identity, null);
}

test "fill: clear_aa" {
    // Make sure that Clear with AA doesn't fallback to memset.
    var paint: Paint = .default;
    paint.anti_alias = true;
    paint.blend_mode = .clear;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    var pixmap = try newPixmap(100, 100);
    defer pixmap.deinit(gpa);
    pixmap.fill(Color.fromRgba8(50, 127, 150, 200));
    const circle = (try PathBuilder.fromCircle(a, 50.0, 50.0, 40.0)).?;
    try fillPath(&pixmap, &circle, &paint, .winding, .identity, null);

    try expectPicture("fill/clear-aa.png", &pixmap);
}

test "fill: line_curve" {
    var paint: Paint = .default;
    paint.anti_alias = true;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    var pb: PathBuilder = .init;
    try pb.moveTo(a, 100.0, 20.0);
    try pb.cubicTo(a, 100.0, 40.0, 100.0, 160.0, 100.0, 180.0); // Just a line.
    const path = (try pb.finish(a)).?;

    var pixmap = try newPixmap(200, 200);
    defer pixmap.deinit(gpa);
    try fillPath(&pixmap, &path, &paint, .winding, .identity, null);

    // Must not panic.
}

test "fill: vertical_lines_merging_bug" {
    // This path must not trigger edge_builder::combine_vertical,
    // otherwise AlphaRuns::add will crash later.
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    var pb: PathBuilder = .init;
    try pb.moveTo(a, 765.56, 158.56);
    try pb.lineTo(a, 754.4, 168.28);
    try pb.cubicTo(a, 754.4, 168.28, 754.4, 168.24, 754.4, 168.17);
    try pb.cubicTo(a, 754.4, 168.09, 754.4, 168.02, 754.4, 167.95);
    try pb.lineTo(a, 754.4, 168.06);
    const path = (try pb.finish(a)).?;

    const paint = paintC(true);

    // Must not panic.
    var pixmap = try newPixmap(100, 100);
    defer pixmap.deinit(gpa);
    try fillPath(&pixmap, &path, &paint, .winding, Transform.fromRow(5.4, 0.0, 0.0, 5.4, -4050.0, -840.0), null);

    try expectPicture("fill/vertical-lines-merging-bug.png", &pixmap);
}

test "fill: fill_rect" {
    const paint = paintC(true);

    var pixmap = try newPixmap(100, 100);
    defer pixmap.deinit(gpa);
    try fillRect(
        &pixmap,
        rectXywh(20.3, 10.4, 50.5, 30.2),
        &paint,
        Transform.fromRow(1.2, 0.3, -0.7, 0.8, 12.0, 15.3),
        null,
    );

    try expectPicture("canvas/fill-rect.png", &pixmap);
}

// ---------------------------------------------------------------- dash.rs

test "dash: line" {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    var pb: PathBuilder = .init;
    try pb.moveTo(a, 10.0, 20.0);
    try pb.lineTo(a, 90.0, 80.0);
    const path = (try pb.finish(a)).?;

    const paint = paintC(false);

    var stroke: Stroke = .default;
    stroke.dash = try StrokeDash.init(a, &[_]f32{ 5.0, 10.0 }, 0.0);
    stroke.width = 2.0;

    var pixmap = try newPixmap(100, 100);
    defer pixmap.deinit(gpa);
    try strokePath(&pixmap, &path, &paint, &stroke, .identity, null);

    try expectPicture("dash/line.png", &pixmap);
}

test "dash: quad" {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    var pb: PathBuilder = .init;
    try pb.moveTo(a, 10.0, 20.0);
    try pb.quadTo(a, 35.0, 75.0, 90.0, 80.0);
    const path = (try pb.finish(a)).?;

    const paint = paintC(false);

    var stroke: Stroke = .default;
    stroke.dash = try StrokeDash.init(a, &[_]f32{ 5.0, 10.0 }, 0.0);
    stroke.width = 2.0;

    var pixmap = try newPixmap(100, 100);
    defer pixmap.deinit(gpa);
    try strokePath(&pixmap, &path, &paint, &stroke, .identity, null);

    try expectPicture("dash/quad.png", &pixmap);
}

test "dash: cubic" {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    var pb: PathBuilder = .init;
    try pb.moveTo(a, 10.0, 20.0);
    try pb.cubicTo(a, 95.0, 35.0, 0.0, 75.0, 75.0, 90.0);
    const path = (try pb.finish(a)).?;

    const paint = paintC(false);

    var stroke: Stroke = .default;
    stroke.dash = try StrokeDash.init(a, &[_]f32{ 5.0, 10.0 }, 0.0);
    stroke.width = 2.0;

    var pixmap = try newPixmap(100, 100);
    defer pixmap.deinit(gpa);
    try strokePath(&pixmap, &path, &paint, &stroke, .identity, null);

    try expectPicture("dash/cubic.png", &pixmap);
}

test "dash: hairline" {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    var pb: PathBuilder = .init;
    try pb.moveTo(a, 10.0, 20.0);
    try pb.cubicTo(a, 95.0, 35.0, 0.0, 75.0, 75.0, 90.0);
    const path = (try pb.finish(a)).?;

    const paint = paintC(true);

    var stroke: Stroke = .default;
    stroke.dash = try StrokeDash.init(a, &[_]f32{ 5.0, 10.0 }, 0.0);
    stroke.width = 0.5;

    var pixmap = try newPixmap(100, 100);
    defer pixmap.deinit(gpa);
    try strokePath(&pixmap, &path, &paint, &stroke, .identity, null);

    try expectPicture("dash/hairline.png", &pixmap);
}

test "dash: complex" {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    var pb: PathBuilder = .init;
    try pb.moveTo(a, 28.7, 23.9);
    try pb.lineTo(a, 177.4, 35.2);
    try pb.lineTo(a, 177.4, 68.0);
    try pb.lineTo(a, 129.7, 68.0);
    try pb.cubicTo(a, 81.6, 59.3, 41.8, 63.3, 33.4, 115.2);
    try pb.cubicTo(a, 56.8, 128.7, 77.3, 143.8, 53.3, 183.8);
    try pb.cubicTo(a, 113.8, 185.7, 91.0, 109.7, 167.3, 111.8);
    try pb.cubicTo(a, -56.2, 90.3, 177.3, 68.0, 110.2, 95.5);
    const path = (try pb.finish(a)).?;

    const paint = paintC(true);

    var stroke: Stroke = .default;
    stroke.dash = try StrokeDash.init(a, &[_]f32{ 10.0, 5.0 }, 2.0);
    stroke.width = 2.0;

    var pixmap = try newPixmap(200, 200);
    defer pixmap.deinit(gpa);
    try strokePath(&pixmap, &path, &paint, &stroke, .identity, null);

    try expectPicture("dash/complex.png", &pixmap);
}

test "dash: multi_subpaths" {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    var pb: PathBuilder = .init;
    try pb.moveTo(a, 49.0, 76.0);
    try pb.cubicTo(a, 22.0, 150.0, 11.0, 213.0, 186.0, 151.0);
    try pb.cubicTo(a, 194.0, 106.0, 195.0, 64.0, 169.0, 26.0);
    try pb.moveTo(a, 124.0, 41.0);
    try pb.lineTo(a, 162.0, 105.0);
    try pb.cubicTo(a, 135.0, 175.0, 97.0, 166.0, 53.0, 128.0);
    try pb.lineTo(a, 93.0, 71.0);
    try pb.moveTo(a, 24.0, 52.0);
    try pb.lineTo(a, 108.0, 20.0);
    const path = (try pb.finish(a)).?;

    const paint = paintC(true);

    var stroke: Stroke = .default;
    stroke.dash = try StrokeDash.init(a, &[_]f32{ 10.0, 5.0 }, 2.0);
    stroke.width = 2.0;

    var pixmap = try newPixmap(200, 200);
    defer pixmap.deinit(gpa);
    try strokePath(&pixmap, &path, &paint, &stroke, .identity, null);

    try expectPicture("dash/multi_subpaths.png", &pixmap);
}

test "dash: closed" {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    var pb: PathBuilder = .init;
    try pb.moveTo(a, 22.0, 22.0);
    try pb.cubicTo(a, 63.0, 16.0, 82.0, 24.0, 84.0, 46.0);
    try pb.cubicTo(a, 86.0, 73.0, 15.0, 58.0, 16.0, 89.0);
    try pb.close(a);
    const path = (try pb.finish(a)).?;

    const paint = paintC(true);

    var stroke: Stroke = .default;
    stroke.dash = try StrokeDash.init(a, &[_]f32{ 10.0, 5.0 }, 2.0);
    stroke.width = 2.0;

    var pixmap = try newPixmap(100, 100);
    defer pixmap.deinit(gpa);
    try strokePath(&pixmap, &path, &paint, &stroke, .identity, null);

    try expectPicture("dash/closed.png", &pixmap);
}

// ---------------------------------------------------------------- skia_dash.rs

test "skia_dash: crbug_140642" {
    // We used to see this construct, and due to rounding as we accumulated
    // our length, the loop where we apply the phase would run off the end of
    // the array. Now the code explicitly checks for walking off the end.
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    const dash = try StrokeDash.init(a, &[_]f32{ 27734.0, 35660.0, 2157846850.0, 247.0 }, -248.135982067);
    try std.testing.expect(dash != null);
}

test "skia_dash: crbug_124652" {
    // http://code.google.com/p/chromium/issues/detail?id=124652
    // This particular test/bug only applies to the float case, where
    // large values can "swamp" small ones.
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    const dash = try StrokeDash.init(a, &[_]f32{ 837099584.0, 33450.0 }, -10.0);
    try std.testing.expect(dash != null);
}

// Extremely large path_length/dash_length ratios may cause infinite looping
// due to single precision rounding.
test "skia_dash: infinite_dash" {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    var pb: PathBuilder = .init;
    try pb.moveTo(a, 0.0, 5.0);
    try pb.lineTo(a, 5000000.0, 5.0);
    const path = (try pb.finish(a)).?;

    const paint = paintC(true);

    var stroke: Stroke = .default;
    stroke.dash = try StrokeDash.init(a, &[_]f32{ 0.2, 0.2 }, 0.0);

    var pixmap = try newPixmap(100, 100);
    defer pixmap.deinit(gpa);
    try strokePath(&pixmap, &path, &paint, &stroke, .identity, null); // Doesn't draw anything.
}

// ---------------------------------------------------------------- stroke.rs

test "stroke: round_caps_and_large_scale" {
    const paint = paintC(true);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    var pb: PathBuilder = .init;
    try pb.moveTo(a, 60.0 / 16.0, 100.0 / 16.0);
    try pb.lineTo(a, 140.0 / 16.0, 100.0 / 16.0);
    const path = (try pb.finish(a)).?;

    var stroke: Stroke = .default;
    stroke.width = 6.0;
    stroke.line_cap = .round;

    const transform = Transform.fromScale(16.0, 16.0);

    var pixmap = try newPixmap(200, 200);
    defer pixmap.deinit(gpa);
    try strokePath(&pixmap, &path, &paint, &stroke, transform, null);

    try expectPicture("stroke/round-caps-and-large-scale.png", &pixmap);
}

test "stroke: circle" {
    const paint = paintC(true);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    const path = (try PathBuilder.fromCircle(a, 100.0, 100.0, 50.0)).?;
    var stroke: Stroke = .default;
    stroke.width = 2.0;

    var pixmap = try newPixmap(200, 200);
    defer pixmap.deinit(gpa);
    try strokePath(&pixmap, &path, &paint, &stroke, .identity, null);

    try expectPicture("stroke/circle.png", &pixmap);
}

test "stroke: zero_len_subpath_butt_cap" {
    const paint = paintC(true);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    var pb: PathBuilder = .init;
    try pb.moveTo(a, 50.0, 50.0);
    try pb.lineTo(a, 50.0, 50.0);
    const path = (try pb.finish(a)).?;

    var stroke: Stroke = .default;
    stroke.width = 20.0;
    stroke.line_cap = .butt;

    var pixmap = try newPixmap(100, 100);
    defer pixmap.deinit(gpa);
    try strokePath(&pixmap, &path, &paint, &stroke, .identity, null);

    try expectPicture("stroke/zero-len-subpath-butt-cap.png", &pixmap);
}

test "stroke: zero_len_subpath_round_cap" {
    const paint = paintC(true);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    var pb: PathBuilder = .init;
    try pb.moveTo(a, 50.0, 50.0);
    try pb.lineTo(a, 50.0, 50.0);
    const path = (try pb.finish(a)).?;

    var stroke: Stroke = .default;
    stroke.width = 20.0;
    stroke.line_cap = .round;

    var pixmap = try newPixmap(100, 100);
    defer pixmap.deinit(gpa);
    try strokePath(&pixmap, &path, &paint, &stroke, .identity, null);

    try expectPicture("stroke/zero-len-subpath-round-cap.png", &pixmap);
}

test "stroke: zero_len_subpath_square_cap" {
    const paint = paintC(true);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    var pb: PathBuilder = .init;
    try pb.moveTo(a, 50.0, 50.0);
    try pb.lineTo(a, 50.0, 50.0);
    const path = (try pb.finish(a)).?;

    var stroke: Stroke = .default;
    stroke.width = 20.0;
    stroke.line_cap = .square;

    var pixmap = try newPixmap(100, 100);
    defer pixmap.deinit(gpa);
    try strokePath(&pixmap, &path, &paint, &stroke, .identity, null);

    try expectPicture("stroke/zero-len-subpath-square-cap.png", &pixmap);
}

test "stroke: round_cap_join" {
    const paint = paintC(true);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    var pb: PathBuilder = .init;
    try pb.moveTo(a, 170.0, 30.0);
    try pb.lineTo(a, 30.553378, 99.048418);
    try pb.cubicTo(a, 30.563658, 99.066835, 30.546308, 99.280724, 30.557592, 99.305282);
    const path = (try pb.finish(a)).?;

    var stroke: Stroke = .default;
    stroke.width = 30.0;
    stroke.line_cap = .round;
    stroke.line_join = .round;

    var pixmap = try newPixmap(200, 200);
    defer pixmap.deinit(gpa);
    try strokePath(&pixmap, &path, &paint, &stroke, .identity, null);

    try expectPicture("stroke/round-cap-join.png", &pixmap);
}

// ---------------------------------------------------------------- hairline.rs

/// `draw_line` of hairline.rs: a 100x100 pixmap with one stroked line.
fn drawLine(x0: f32, y0: f32, x1: f32, y1: f32, anti_alias: bool, width: f32, line_cap: LineCap) !Pixmap {
    var pixmap = try newPixmap(100, 100);
    errdefer pixmap.deinit(gpa);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    var pb: PathBuilder = .init;
    try pb.moveTo(a, x0, y0);
    try pb.lineTo(a, x1, y1);
    const path = (try pb.finish(a)).?;

    const paint = paintC(anti_alias);

    var stroke: Stroke = .default;
    stroke.width = width;
    stroke.line_cap = line_cap;
    try strokePath(&pixmap, &path, &paint, &stroke, .identity, null);

    return pixmap;
}

test "hairline: hline_05" {
    var pm = try drawLine(10.0, 10.0, 90.0, 10.0, false, 0.5, .butt);
    defer pm.deinit(gpa);
    try expectPicture("hairline/hline-05.png", &pm);
}

test "hairline: hline_05_aa" {
    var pm = try drawLine(10.0, 10.0, 90.0, 10.0, true, 0.5, .butt);
    defer pm.deinit(gpa);
    try expectPicture("hairline/hline-05-aa.png", &pm);
}

test "hairline: hline_05_aa_round" {
    var pm = try drawLine(10.0, 10.0, 90.0, 10.0, true, 0.5, .round);
    defer pm.deinit(gpa);
    try expectPicture("hairline/hline-05-aa-round.png", &pm);
}

test "hairline: vline_05" {
    var pm = try drawLine(10.0, 10.0, 10.0, 90.0, false, 0.5, .butt);
    defer pm.deinit(gpa);
    try expectPicture("hairline/vline-05.png", &pm);
}

test "hairline: vline_05_aa" {
    var pm = try drawLine(10.0, 10.0, 10.0, 90.0, true, 0.5, .butt);
    defer pm.deinit(gpa);
    try expectPicture("hairline/vline-05-aa.png", &pm);
}

test "hairline: vline_05_aa_round" {
    var pm = try drawLine(10.0, 10.0, 10.0, 90.0, true, 0.5, .round);
    defer pm.deinit(gpa);
    try expectPicture("hairline/vline-05-aa-round.png", &pm);
}

test "hairline: horish_05_aa" {
    var pm = try drawLine(10.0, 10.0, 90.0, 70.0, true, 0.5, .butt);
    defer pm.deinit(gpa);
    try expectPicture("hairline/horish-05-aa.png", &pm);
}

test "hairline: vertish_05_aa" {
    var pm = try drawLine(10.0, 10.0, 70.0, 90.0, true, 0.5, .butt);
    defer pm.deinit(gpa);
    try expectPicture("hairline/vertish-05-aa.png", &pm);
}

test "hairline: clip_line_05_aa" {
    var pm = try drawLine(-10.0, 10.0, 110.0, 70.0, true, 0.5, .butt);
    defer pm.deinit(gpa);
    try expectPicture("hairline/clip-line-05-aa.png", &pm);
}

test "hairline: clip_line_00" {
    var pm = try drawLine(-10.0, 10.0, 110.0, 70.0, false, 0.0, .butt);
    defer pm.deinit(gpa);
    try expectPicture("hairline/clip-line-00.png", &pm);
}

test "hairline: clip_line_00_v2" {
    var pixmap = try newPixmap(512, 512);
    defer pixmap.deinit(gpa);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    const paint = paintC(false);

    var stroke: Stroke = .default;
    stroke.width = 0.0;

    var builder: PathBuilder = .default;
    try builder.moveTo(a, 369.26462, 577.8069);
    try builder.lineTo(a, 488.0846, 471.04388);
    const path = (try builder.finish(a)).?;
    try strokePath(&pixmap, &path, &paint, &stroke, .identity, null);

    try expectPicture("hairline/clip-line-00-v2.png", &pixmap);
}

test "hairline: clip_hline_top_aa" {
    var pm = try drawLine(-1.0, 0.0, 101.0, 0.0, true, 1.0, .butt);
    defer pm.deinit(gpa);
    try expectPicture("hairline/clip-hline-top-aa.png", &pm);
}

test "hairline: clip_hline_bottom_aa" {
    var pm = try drawLine(-1.0, 100.0, 101.0, 100.0, true, 1.0, .butt);
    defer pm.deinit(gpa);
    try expectPicture("hairline/clip-hline-bottom-aa.png", &pm);
}

test "hairline: clip_vline_left_aa" {
    var pm = try drawLine(0.0, -1.0, 0.0, 101.0, true, 1.0, .butt);
    defer pm.deinit(gpa);
    try expectPicture("hairline/clip-vline-left-aa.png", &pm);
}

test "hairline: clip_vline_right_aa" {
    var pm = try drawLine(100.0, -1.0, 100.0, 101.0, true, 1.0, .butt);
    defer pm.deinit(gpa);
    try expectPicture("hairline/clip-vline-right-aa.png", &pm);
}

/// `draw_quad` of hairline.rs.
fn drawQuad(anti_alias: bool, width: f32, line_cap: LineCap) !Pixmap {
    var pixmap = try newPixmap(200, 100);
    errdefer pixmap.deinit(gpa);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    var pb: PathBuilder = .init;
    try pb.moveTo(a, 25.0, 80.0);
    try pb.quadTo(a, 155.0, 75.0, 175.0, 20.0);
    const path = (try pb.finish(a)).?;

    const paint = paintC(anti_alias);

    var stroke: Stroke = .default;
    stroke.width = width;
    stroke.line_cap = line_cap;
    try strokePath(&pixmap, &path, &paint, &stroke, .identity, null);

    return pixmap;
}

test "hairline: quad_width_05_aa" {
    var pm = try drawQuad(true, 0.5, .butt);
    defer pm.deinit(gpa);
    try expectPicture("hairline/quad-width-05-aa.png", &pm);
}

test "hairline: quad_width_05_aa_round" {
    var pm = try drawQuad(true, 0.5, .round);
    defer pm.deinit(gpa);
    try expectPicture("hairline/quad-width-05-aa-round.png", &pm);
}

test "hairline: quad_width_00" {
    var pm = try drawQuad(false, 0.0, .butt);
    defer pm.deinit(gpa);
    try expectPicture("hairline/quad-width-00.png", &pm);
}

/// `draw_cubic` of hairline.rs.
fn drawCubic(points: *const [8]f32, anti_alias: bool, width: f32, line_cap: LineCap) !Pixmap {
    var pixmap = try newPixmap(200, 100);
    errdefer pixmap.deinit(gpa);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    var pb: PathBuilder = .init;
    try pb.moveTo(a, points[0], points[1]);
    try pb.cubicTo(a, points[2], points[3], points[4], points[5], points[6], points[7]);
    const path = (try pb.finish(a)).?;

    const paint = paintC(anti_alias);

    var stroke: Stroke = .default;
    stroke.width = width;
    stroke.line_cap = line_cap;
    try strokePath(&pixmap, &path, &paint, &stroke, .identity, null);

    return pixmap;
}

const cubic_default = [8]f32{ 25.0, 80.0, 55.0, 25.0, 155.0, 75.0, 175.0, 20.0 };

test "hairline: cubic_width_10_aa" {
    var pm = try drawCubic(&cubic_default, true, 1.0, .butt);
    defer pm.deinit(gpa);
    try expectPicture("hairline/cubic-width-10-aa.png", &pm);
}

test "hairline: cubic_width_05_aa" {
    var pm = try drawCubic(&cubic_default, true, 0.5, .butt);
    defer pm.deinit(gpa);
    try expectPicture("hairline/cubic-width-05-aa.png", &pm);
}

test "hairline: cubic_width_00_aa" {
    var pm = try drawCubic(&cubic_default, true, 0.0, .butt);
    defer pm.deinit(gpa);
    try expectPicture("hairline/cubic-width-00-aa.png", &pm);
}

test "hairline: cubic_width_00" {
    var pm = try drawCubic(&cubic_default, false, 0.0, .butt);
    defer pm.deinit(gpa);
    try expectPicture("hairline/cubic-width-00.png", &pm);
}

test "hairline: cubic_width_05_aa_round" {
    var pm = try drawCubic(&cubic_default, true, 0.5, .round);
    defer pm.deinit(gpa);
    try expectPicture("hairline/cubic-width-05-aa-round.png", &pm);
}

test "hairline: cubic_width_00_round" {
    var pm = try drawCubic(&cubic_default, false, 0.0, .round);
    defer pm.deinit(gpa);
    try expectPicture("hairline/cubic-width-00-round.png", &pm);
}

test "hairline: chop_cubic_01" {
    // This curve will invoke `path_geometry::chop_cubic_at_max_curvature` branch of `hair_cubic`.
    const points = [8]f32{ 57.0, 13.0, 17.0, 15.0, 55.0, 97.0, 89.0, 62.0 };
    var pm = try drawCubic(&points, true, 0.5, .butt);
    defer pm.deinit(gpa);
    try expectPicture("hairline/chop-cubic-01.png", &pm);
}

test "hairline: clip_cubic_05_aa" {
    const points = [8]f32{ -25.0, 80.0, 55.0, 25.0, 155.0, 75.0, 175.0, 20.0 };
    var pm = try drawCubic(&points, true, 0.5, .butt);
    defer pm.deinit(gpa);
    try expectPicture("hairline/clip-cubic-05-aa.png", &pm);
}

test "hairline: clip_cubic_00" {
    const points = [8]f32{ -25.0, 80.0, 55.0, 25.0, 155.0, 75.0, 175.0, 20.0 };
    var pm = try drawCubic(&points, false, 0.0, .butt);
    defer pm.deinit(gpa);
    try expectPicture("hairline/clip-cubic-00.png", &pm);
}

test "hairline: clipped_circle_aa" {
    var pixmap = try newPixmap(100, 100);
    defer pixmap.deinit(gpa);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    const paint = paintC(true);

    var stroke: Stroke = .default;
    stroke.width = 0.5;

    const path = (try PathBuilder.fromCircle(a, 50.0, 50.0, 55.0)).?;
    try strokePath(&pixmap, &path, &paint, &stroke, .identity, null);

    try expectPicture("hairline/clipped-circle-aa.png", &pixmap);
}

// ---------------------------------------------------------------- gradients.rs

/// `GradientStop::new(p, Color::from_rgba8(r, g, b, a))`.
fn stop(position: f32, r: u8, g: u8, b: u8, a: u8) GradientStop {
    return GradientStop.init(position, Color.fromRgba8(r, g, b, a));
}

test "gradients: two_stops_linear_pad_lq" {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    var paint: Paint = .default;
    paint.anti_alias = false;
    const stops = [_]GradientStop{ stop(0.0, 50, 127, 150, 200), stop(1.0, 220, 140, 75, 180) };
    paint.shader = (try raster.LinearGradient.init(a, .{ .x = 10.0, .y = 10.0 }, .{ .x = 190.0, .y = 190.0 }, &stops, .pad, .identity)).?;

    const path = try PathBuilder.fromRect(a, rectLtrb(10.0, 10.0, 190.0, 190.0));

    var pixmap = try newPixmap(200, 200);
    defer pixmap.deinit(gpa);
    try fillPath(&pixmap, &path, &paint, .winding, .identity, null);

    try expectPicture("gradients/two-stops-linear-pad-lq.png", &pixmap);
}

test "gradients: two_stops_linear_repeat_lq" {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    var paint: Paint = .default;
    paint.anti_alias = false;
    const stops = [_]GradientStop{ stop(0.0, 50, 127, 150, 200), stop(1.0, 220, 140, 75, 180) };
    paint.shader = (try raster.LinearGradient.init(a, .{ .x = 10.0, .y = 10.0 }, .{ .x = 100.0, .y = 100.0 }, &stops, .repeat, .identity)).?;

    const path = try PathBuilder.fromRect(a, rectLtrb(10.0, 10.0, 190.0, 190.0));

    var pixmap = try newPixmap(200, 200);
    defer pixmap.deinit(gpa);
    try fillPath(&pixmap, &path, &paint, .winding, .identity, null);

    try expectPicture("gradients/two-stops-linear-repeat-lq.png", &pixmap);
}

test "gradients: two_stops_linear_reflect_lq" {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    var paint: Paint = .default;
    paint.anti_alias = false;
    const stops = [_]GradientStop{ stop(0.0, 50, 127, 150, 200), stop(1.0, 220, 140, 75, 180) };
    paint.shader = (try raster.LinearGradient.init(a, .{ .x = 10.0, .y = 10.0 }, .{ .x = 100.0, .y = 100.0 }, &stops, .reflect, .identity)).?;

    const path = try PathBuilder.fromRect(a, rectLtrb(10.0, 10.0, 190.0, 190.0));

    var pixmap = try newPixmap(200, 200);
    defer pixmap.deinit(gpa);
    try fillPath(&pixmap, &path, &paint, .winding, .identity, null);

    try expectPicture("gradients/two-stops-linear-reflect-lq.png", &pixmap);
}

test "gradients: three_stops_evenly_spaced_lq" {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    var paint: Paint = .default;
    paint.anti_alias = false;
    // No need to check other modes. "Two stops" tests will cover them.
    const stops = [_]GradientStop{ stop(0.25, 50, 127, 150, 200), stop(0.50, 220, 140, 75, 180), stop(0.75, 40, 180, 55, 160) };
    paint.shader = (try raster.LinearGradient.init(a, .{ .x = 10.0, .y = 10.0 }, .{ .x = 190.0, .y = 190.0 }, &stops, .pad, .identity)).?;

    const path = try PathBuilder.fromRect(a, rectLtrb(10.0, 10.0, 190.0, 190.0));

    var pixmap = try newPixmap(200, 200);
    defer pixmap.deinit(gpa);
    try fillPath(&pixmap, &path, &paint, .winding, .identity, null);

    try expectPicture("gradients/three-stops-evenly-spaced-lq.png", &pixmap);
}

test "gradients: two_stops_unevenly_spaced_lq" {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    var paint: Paint = .default;
    paint.anti_alias = false;
    // No need to check other modes. "Two stops" tests will cover them.
    const stops = [_]GradientStop{ stop(0.25, 50, 127, 150, 200), stop(0.75, 220, 140, 75, 180) };
    paint.shader = (try raster.LinearGradient.init(a, .{ .x = 10.0, .y = 10.0 }, .{ .x = 190.0, .y = 190.0 }, &stops, .pad, .identity)).?;

    const path = try PathBuilder.fromRect(a, rectLtrb(10.0, 10.0, 190.0, 190.0));

    var pixmap = try newPixmap(200, 200);
    defer pixmap.deinit(gpa);
    try fillPath(&pixmap, &path, &paint, .winding, .identity, null);

    try expectPicture("gradients/two-stops-unevenly-spaced-lq.png", &pixmap);
}

test "gradients: two_stops_linear_pad_hq" {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    var paint: Paint = .default;
    paint.force_hq_pipeline = true;
    paint.anti_alias = false;
    const stops = [_]GradientStop{ stop(0.0, 50, 127, 150, 200), stop(1.0, 220, 140, 75, 180) };
    paint.shader = (try raster.LinearGradient.init(a, .{ .x = 10.0, .y = 10.0 }, .{ .x = 190.0, .y = 190.0 }, &stops, .pad, .identity)).?;

    const path = try PathBuilder.fromRect(a, rectLtrb(10.0, 10.0, 190.0, 190.0));

    var pixmap = try newPixmap(200, 200);
    defer pixmap.deinit(gpa);
    try fillPath(&pixmap, &path, &paint, .winding, .identity, null);

    try expectPicture("gradients/two-stops-linear-pad-hq.png", &pixmap);
}

test "gradients: two_stops_linear_repeat_hq" {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    var paint: Paint = .default;
    paint.force_hq_pipeline = true;
    paint.anti_alias = false;
    const stops = [_]GradientStop{ stop(0.0, 50, 127, 150, 200), stop(1.0, 220, 140, 75, 180) };
    paint.shader = (try raster.LinearGradient.init(a, .{ .x = 10.0, .y = 10.0 }, .{ .x = 100.0, .y = 100.0 }, &stops, .repeat, .identity)).?;

    const path = try PathBuilder.fromRect(a, rectLtrb(10.0, 10.0, 190.0, 190.0));

    var pixmap = try newPixmap(200, 200);
    defer pixmap.deinit(gpa);
    try fillPath(&pixmap, &path, &paint, .winding, .identity, null);

    try expectPicture("gradients/two-stops-linear-repeat-hq.png", &pixmap);
}

test "gradients: two_stops_linear_reflect_hq" {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    var paint: Paint = .default;
    paint.force_hq_pipeline = true;
    paint.anti_alias = false;
    const stops = [_]GradientStop{ stop(0.0, 50, 127, 150, 200), stop(1.0, 220, 140, 75, 180) };
    paint.shader = (try raster.LinearGradient.init(a, .{ .x = 10.0, .y = 10.0 }, .{ .x = 100.0, .y = 100.0 }, &stops, .reflect, .identity)).?;

    const path = try PathBuilder.fromRect(a, rectLtrb(10.0, 10.0, 190.0, 190.0));

    var pixmap = try newPixmap(200, 200);
    defer pixmap.deinit(gpa);
    try fillPath(&pixmap, &path, &paint, .winding, .identity, null);

    try expectPicture("gradients/two-stops-linear-reflect-hq.png", &pixmap);
}

test "gradients: three_stops_evenly_spaced_hq" {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    var paint: Paint = .default;
    paint.force_hq_pipeline = true;
    paint.anti_alias = false;
    // No need to check other modes. "Two stops" tests will cover them.
    const stops = [_]GradientStop{ stop(0.25, 50, 127, 150, 200), stop(0.50, 220, 140, 75, 180), stop(0.75, 40, 180, 55, 160) };
    paint.shader = (try raster.LinearGradient.init(a, .{ .x = 10.0, .y = 10.0 }, .{ .x = 190.0, .y = 190.0 }, &stops, .pad, .identity)).?;

    const path = try PathBuilder.fromRect(a, rectLtrb(10.0, 10.0, 190.0, 190.0));

    var pixmap = try newPixmap(200, 200);
    defer pixmap.deinit(gpa);
    try fillPath(&pixmap, &path, &paint, .winding, .identity, null);

    try expectPicture("gradients/three-stops-evenly-spaced-hq.png", &pixmap);
}

test "gradients: two_stops_unevenly_spaced_hq" {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    var paint: Paint = .default;
    paint.force_hq_pipeline = true;
    paint.anti_alias = false;
    // No need to check other modes. "Two stops" tests will cover them.
    const stops = [_]GradientStop{ stop(0.25, 50, 127, 150, 200), stop(0.75, 220, 140, 75, 180) };
    paint.shader = (try raster.LinearGradient.init(a, .{ .x = 10.0, .y = 10.0 }, .{ .x = 190.0, .y = 190.0 }, &stops, .pad, .identity)).?;

    const path = try PathBuilder.fromRect(a, rectLtrb(10.0, 10.0, 190.0, 190.0));

    var pixmap = try newPixmap(200, 200);
    defer pixmap.deinit(gpa);
    try fillPath(&pixmap, &path, &paint, .winding, .identity, null);

    try expectPicture("gradients/two-stops-unevenly-spaced-hq.png", &pixmap);
}

// The radial gradient is only supported by the high quality pipeline.
// Therefore we do not have a lq/hq split.

test "gradients: well_behaved_radial" {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    var paint: Paint = .default;
    paint.anti_alias = false;
    const stops = [_]GradientStop{ stop(0.25, 50, 127, 150, 200), stop(0.75, 220, 140, 75, 180) };
    paint.shader = (try raster.RadialGradient.init(a, .{ .x = 100.0, .y = 100.0 }, 0.0, .{ .x = 120.0, .y = 80.0 }, 100.0, &stops, .pad, .identity)).?;

    const path = try PathBuilder.fromRect(a, rectLtrb(10.0, 10.0, 190.0, 190.0));

    var pixmap = try newPixmap(200, 200);
    defer pixmap.deinit(gpa);
    try fillPath(&pixmap, &path, &paint, .winding, .identity, null);

    try expectPicture("gradients/well-behaved-radial.png", &pixmap);
}

test "gradients: focal_on_circle_radial" {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    var paint: Paint = .default;
    paint.anti_alias = false;
    const stops = [_]GradientStop{ stop(0.25, 50, 127, 150, 200), stop(0.75, 220, 140, 75, 180) };
    // This radius forces the required pipeline stage.
    paint.shader = (try raster.RadialGradient.init(a, .{ .x = 100.0, .y = 100.0 }, 0.0, .{ .x = 120.0, .y = 80.0 }, 28.29, &stops, .pad, .identity)).?;

    const path = try PathBuilder.fromRect(a, rectLtrb(10.0, 10.0, 190.0, 190.0));

    var pixmap = try newPixmap(200, 200);
    defer pixmap.deinit(gpa);
    try fillPath(&pixmap, &path, &paint, .winding, .identity, null);

    try expectPicture("gradients/focal-on-circle-radial.png", &pixmap);
}

test "gradients: conical_greater_radial" {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    var paint: Paint = .default;
    paint.anti_alias = false;
    const stops = [_]GradientStop{ stop(0.25, 50, 127, 150, 200), stop(0.75, 220, 140, 75, 180) };
    // This radius forces the required pipeline stage.
    paint.shader = (try raster.RadialGradient.init(a, .{ .x = 100.0, .y = 100.0 }, 0.0, .{ .x = 120.0, .y = 80.0 }, 10.0, &stops, .pad, .identity)).?;

    const path = try PathBuilder.fromRect(a, rectLtrb(10.0, 10.0, 190.0, 190.0));

    var pixmap = try newPixmap(200, 200);
    defer pixmap.deinit(gpa);
    try fillPath(&pixmap, &path, &paint, .winding, .identity, null);

    try expectPicture("gradients/conical-greater-radial.png", &pixmap);
}

test "gradients: simple_radial_lq" {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    var paint: Paint = .default;
    paint.anti_alias = false;
    const stops = [_]GradientStop{ stop(0.25, 50, 127, 150, 200), stop(1.00, 220, 140, 75, 180) };
    paint.shader = (try raster.RadialGradient.init(a, .{ .x = 100.0, .y = 100.0 }, 0.0, .{ .x = 100.0, .y = 100.0 }, 100.0, &stops, .pad, .identity)).?;

    const path = try PathBuilder.fromRect(a, rectLtrb(10.0, 10.0, 190.0, 190.0));

    var pixmap = try newPixmap(200, 200);
    defer pixmap.deinit(gpa);
    try fillPath(&pixmap, &path, &paint, .winding, .identity, null);

    try expectPicture("gradients/simple-radial-lq.png", &pixmap);
}

test "gradients: simple_radial_hq" {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    var paint: Paint = .default;
    paint.force_hq_pipeline = true;
    paint.anti_alias = false;
    const stops = [_]GradientStop{ stop(0.25, 50, 127, 150, 200), stop(1.00, 220, 140, 75, 180) };
    paint.shader = (try raster.RadialGradient.init(a, .{ .x = 100.0, .y = 100.0 }, 0.0, .{ .x = 100.0, .y = 100.0 }, 100.0, &stops, .pad, .identity)).?;

    const path = try PathBuilder.fromRect(a, rectLtrb(10.0, 10.0, 190.0, 190.0));

    var pixmap = try newPixmap(200, 200);
    defer pixmap.deinit(gpa);
    try fillPath(&pixmap, &path, &paint, .winding, .identity, null);

    try expectPicture("gradients/simple-radial-hq.png", &pixmap);
}

test "gradients: simple_radial_with_ts_hq" {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    var paint: Paint = .default;
    paint.force_hq_pipeline = true;
    paint.anti_alias = false;
    const stops = [_]GradientStop{ stop(0.25, 50, 127, 150, 200), stop(1.00, 220, 140, 75, 180) };
    paint.shader = (try raster.RadialGradient.init(a, .{ .x = 100.0, .y = 100.0 }, 0.0, .{ .x = 100.0, .y = 100.0 }, 100.0, &stops, .pad, Transform.fromRow(2.0, 0.3, -0.7, 1.2, 10.5, -12.3))).?;

    const path = try PathBuilder.fromRect(a, rectLtrb(10.0, 10.0, 190.0, 190.0));

    var pixmap = try newPixmap(200, 200);
    defer pixmap.deinit(gpa);
    try fillPath(&pixmap, &path, &paint, .winding, .identity, null);

    try expectPicture("gradients/simple-radial-with-ts-hq.png", &pixmap);
}

// Gradient doesn't add the Premultiply stage when all stops are opaque.
// But it checks colors only on creation, so we have to recheck them after calling `apply_opacity`.
test "gradients: global_opacity" {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    var paint: Paint = .default;
    paint.anti_alias = false;
    const stops = [_]GradientStop{
        stop(0.25, 50, 127, 150, 255), // no opacity here
        stop(1.00, 220, 140, 75, 255), // no opacity here
    };
    paint.shader = (try raster.RadialGradient.init(a, .{ .x = 100.0, .y = 100.0 }, 0.0, .{ .x = 100.0, .y = 100.0 }, 100.0, &stops, .pad, .identity)).?;
    paint.shader.applyOpacity(0.5);

    const path = try PathBuilder.fromRect(a, rectLtrb(10.0, 10.0, 190.0, 190.0));

    var pixmap = try newPixmap(200, 200);
    defer pixmap.deinit(gpa);
    try fillPath(&pixmap, &path, &paint, .winding, .identity, null);

    try expectPicture("gradients/global-opacity.png", &pixmap);
}

test "gradients: strip_gradient" {
    // Equal radii, different centers creates a Strip gradient
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    var paint: Paint = .default;
    paint.anti_alias = false;
    const stops = [_]GradientStop{ stop(0.0, 50, 127, 150, 200), stop(1.0, 220, 140, 75, 180) };
    paint.shader = (try raster.RadialGradient.init(a, .{ .x = 50.0, .y = 100.0 }, 50.0, .{ .x = 150.0, .y = 100.0 }, 50.0, &stops, .pad, .identity)).?;

    const path = try PathBuilder.fromRect(a, rectLtrb(10.0, 10.0, 190.0, 190.0));

    var pixmap = try newPixmap(200, 200);
    defer pixmap.deinit(gpa);
    try fillPath(&pixmap, &path, &paint, .winding, .identity, null);

    try expectPicture("gradients/strip-gradient.png", &pixmap);
}

test "gradients: concentric_radial" {
    // Same center, non-zero start radius (concentric gradient)
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    var paint: Paint = .default;
    paint.anti_alias = false;
    const stops = [_]GradientStop{ stop(0.0, 50, 127, 150, 200), stop(1.0, 220, 140, 75, 180) };
    paint.shader = (try raster.RadialGradient.init(a, .{ .x = 100.0, .y = 100.0 }, 30.0, .{ .x = 100.0, .y = 100.0 }, 90.0, &stops, .pad, .identity)).?;

    const path = try PathBuilder.fromRect(a, rectLtrb(10.0, 10.0, 190.0, 190.0));

    var pixmap = try newPixmap(200, 200);
    defer pixmap.deinit(gpa);
    try fillPath(&pixmap, &path, &paint, .winding, .identity, null);

    try expectPicture("gradients/concentric-radial.png", &pixmap);
}

test "gradients: conical_smaller_radial" {
    // Configuration that triggers XYTo2PtConicalSmaller stage
    // r0=60, r1=30, distance=50
    // r0_norm=1.2, r1_norm=0.6, focal_x = 1.2/0.6 = 2.0 > 1.0
    // self.r1 = 0.6 / |1.0 - 2.0| = 0.6, so is_well_behaved() = false
    // (1.0 - focal_x) < 0.0 is true, triggering XYTo2PtConicalSmaller
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    var paint: Paint = .default;
    paint.anti_alias = false;
    const stops = [_]GradientStop{ stop(0.0, 50, 127, 150, 200), stop(1.0, 220, 140, 75, 180) };
    paint.shader = (try raster.RadialGradient.init(a, .{ .x = 100.0, .y = 100.0 }, 60.0, .{ .x = 150.0, .y = 100.0 }, 30.0, &stops, .pad, .identity)).?;

    const path = try PathBuilder.fromRect(a, rectLtrb(10.0, 10.0, 190.0, 190.0));

    var pixmap = try newPixmap(200, 200);
    defer pixmap.deinit(gpa);
    try fillPath(&pixmap, &path, &paint, .winding, .identity, null);

    try expectPicture("gradients/conical-smaller-radial.png", &pixmap);
}

test "gradients: sweep_gradient" {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    var paint: Paint = .default;
    paint.anti_alias = false;
    const stops = [_]GradientStop{ stop(0.0, 50, 127, 150, 200), stop(1.0, 220, 140, 75, 180) };
    paint.shader = (try raster.SweepGradient.init(a, .{ .x = 100.0, .y = 100.0 }, 135.0, 225.0, &stops, .pad, .identity)).?;

    const path = try PathBuilder.fromRect(a, rectLtrb(10.0, 10.0, 190.0, 190.0));

    var pixmap = try newPixmap(200, 200);
    defer pixmap.deinit(gpa);
    try fillPath(&pixmap, &path, &paint, .winding, .identity, null);

    try expectPicture("gradients/sweep-gradient.png", &pixmap);
}

test "gradients: sweep_gradient_full" {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    var paint: Paint = .default;
    paint.anti_alias = false;
    const stops = [_]GradientStop{ stop(0.0, 50, 127, 150, 200), stop(1.0, 220, 140, 75, 180) };
    paint.shader = (try raster.SweepGradient.init(a, .{ .x = 100.0, .y = 100.0 }, 0.0, 360.0, &stops, .pad, .identity)).?;

    const path = try PathBuilder.fromRect(a, rectLtrb(10.0, 10.0, 190.0, 190.0));

    var pixmap = try newPixmap(200, 200);
    defer pixmap.deinit(gpa);
    try fillPath(&pixmap, &path, &paint, .winding, .identity, null);

    try expectPicture("gradients/sweep-gradient-full.png", &pixmap);
}

// ---------------------------------------------------------------- pattern.rs

/// `crate_triangle` of pattern.rs: a 20x20 pixmap with an anti-aliased triangle.
fn crateTriangle() !Pixmap {
    const paint = paintC(true);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    var pb: PathBuilder = .init;
    try pb.moveTo(a, 0.0, 20.0);
    try pb.lineTo(a, 20.0, 20.0);
    try pb.lineTo(a, 10.0, 0.0);
    try pb.close(a);
    const path = (try pb.finish(a)).?;

    var pixmap = try newPixmap(20, 20);
    errdefer pixmap.deinit(gpa);
    try fillPath(&pixmap, &path, &paint, .winding, .identity, null);
    return pixmap;
}

test "pattern: pad_nearest" {
    var triangle = try crateTriangle();
    defer triangle.deinit(gpa);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    var paint: Paint = .default;
    paint.anti_alias = false;
    paint.shader = raster.Pattern.init(triangle.asRef(), .pad, .nearest, 1.0, .identity);

    const path = try PathBuilder.fromRect(a, rectLtrb(10.0, 10.0, 190.0, 190.0));

    var pixmap = try newPixmap(200, 200);
    defer pixmap.deinit(gpa);
    try fillPath(&pixmap, &path, &paint, .winding, .identity, null);

    try expectPicture("pattern/pad-nearest.png", &pixmap);
}

test "pattern: repeat_nearest" {
    var triangle = try crateTriangle();
    defer triangle.deinit(gpa);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    var paint: Paint = .default;
    paint.anti_alias = false;
    paint.shader = raster.Pattern.init(triangle.asRef(), .repeat, .nearest, 1.0, .identity);

    const path = try PathBuilder.fromRect(a, rectLtrb(10.0, 10.0, 190.0, 190.0));

    var pixmap = try newPixmap(200, 200);
    defer pixmap.deinit(gpa);
    try fillPath(&pixmap, &path, &paint, .winding, .identity, null);

    try expectPicture("pattern/repeat-nearest.png", &pixmap);
}

test "pattern: reflect_nearest" {
    var triangle = try crateTriangle();
    defer triangle.deinit(gpa);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    var paint: Paint = .default;
    paint.anti_alias = false;
    paint.shader = raster.Pattern.init(triangle.asRef(), .reflect, .nearest, 1.0, .identity);

    const path = try PathBuilder.fromRect(a, rectLtrb(10.0, 10.0, 190.0, 190.0));

    var pixmap = try newPixmap(200, 200);
    defer pixmap.deinit(gpa);
    try fillPath(&pixmap, &path, &paint, .winding, .identity, null);

    try expectPicture("pattern/reflect-nearest.png", &pixmap);
}

// We have to test tile mode for bilinear/bicubic separately,
// because they're using a different algorithm from nearest.
test "pattern: pad_bicubic" {
    var triangle = try crateTriangle();
    defer triangle.deinit(gpa);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    var paint: Paint = .default;
    paint.anti_alias = false;
    // Transform must be set, otherwise we will fallback to Nearest.
    paint.shader = raster.Pattern.init(triangle.asRef(), .pad, .bicubic, 1.0, Transform.fromRow(1.1, 0.3, 0.0, 1.4, 0.0, 0.0));

    const path = try PathBuilder.fromRect(a, rectLtrb(10.0, 10.0, 190.0, 190.0));

    var pixmap = try newPixmap(200, 200);
    defer pixmap.deinit(gpa);
    try fillPath(&pixmap, &path, &paint, .winding, .identity, null);

    try expectPicture("pattern/pad-bicubic.png", &pixmap);
}

test "pattern: repeat_bicubic" {
    var triangle = try crateTriangle();
    defer triangle.deinit(gpa);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    var paint: Paint = .default;
    paint.anti_alias = false;
    // Transform must be set, otherwise we will fallback to Nearest.
    paint.shader = raster.Pattern.init(triangle.asRef(), .repeat, .bicubic, 1.0, Transform.fromRow(1.1, 0.3, 0.0, 1.4, 0.0, 0.0));

    const path = try PathBuilder.fromRect(a, rectLtrb(10.0, 10.0, 190.0, 190.0));

    var pixmap = try newPixmap(200, 200);
    defer pixmap.deinit(gpa);
    try fillPath(&pixmap, &path, &paint, .winding, .identity, null);

    try expectPicture("pattern/repeat-bicubic.png", &pixmap);
}

test "pattern: reflect_bicubic" {
    var triangle = try crateTriangle();
    defer triangle.deinit(gpa);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    var paint: Paint = .default;
    paint.anti_alias = false;
    // Transform must be set, otherwise we will fallback to Nearest.
    paint.shader = raster.Pattern.init(triangle.asRef(), .reflect, .bicubic, 1.0, Transform.fromRow(1.1, 0.3, 0.0, 1.4, 0.0, 0.0));

    const path = try PathBuilder.fromRect(a, rectLtrb(10.0, 10.0, 190.0, 190.0));

    var pixmap = try newPixmap(200, 200);
    defer pixmap.deinit(gpa);
    try fillPath(&pixmap, &path, &paint, .winding, .identity, null);

    try expectPicture("pattern/reflect-bicubic.png", &pixmap);
}

test "pattern: filter_nearest_no_ts" {
    var triangle = try crateTriangle();
    defer triangle.deinit(gpa);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    var paint: Paint = .default;
    paint.anti_alias = false;
    paint.shader = raster.Pattern.init(triangle.asRef(), .repeat, .nearest, 1.0, .identity);

    const path = try PathBuilder.fromRect(a, rectLtrb(10.0, 10.0, 190.0, 190.0));

    var pixmap = try newPixmap(200, 200);
    defer pixmap.deinit(gpa);
    try fillPath(&pixmap, &path, &paint, .winding, .identity, null);

    try expectPicture("pattern/filter-nearest-no-ts.png", &pixmap);
}

test "pattern: filter_nearest" {
    var triangle = try crateTriangle();
    defer triangle.deinit(gpa);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    var paint: Paint = .default;
    paint.anti_alias = false;
    paint.shader = raster.Pattern.init(triangle.asRef(), .repeat, .nearest, 1.0, Transform.fromRow(1.5, 0.0, -0.4, -0.8, 5.0, 1.0));

    const path = try PathBuilder.fromRect(a, rectLtrb(10.0, 10.0, 190.0, 190.0));

    var pixmap = try newPixmap(200, 200);
    defer pixmap.deinit(gpa);
    try fillPath(&pixmap, &path, &paint, .winding, .identity, null);

    try expectPicture("pattern/filter-nearest.png", &pixmap);
}

test "pattern: filter_bilinear" {
    var triangle = try crateTriangle();
    defer triangle.deinit(gpa);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    var paint: Paint = .default;
    paint.anti_alias = false;
    paint.shader = raster.Pattern.init(triangle.asRef(), .repeat, .bilinear, 1.0, Transform.fromRow(1.5, 0.0, -0.4, -0.8, 5.0, 1.0));

    const path = try PathBuilder.fromRect(a, rectLtrb(10.0, 10.0, 190.0, 190.0));

    var pixmap = try newPixmap(200, 200);
    defer pixmap.deinit(gpa);
    try fillPath(&pixmap, &path, &paint, .winding, .identity, null);

    try expectPicture("pattern/filter-bilinear.png", &pixmap);
}

test "pattern: filter_bicubic" {
    var triangle = try crateTriangle();
    defer triangle.deinit(gpa);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    var paint: Paint = .default;
    paint.anti_alias = false;
    paint.shader = raster.Pattern.init(triangle.asRef(), .repeat, .bicubic, 1.0, Transform.fromRow(1.5, 0.0, -0.4, -0.8, 5.0, 1.0));

    const path = try PathBuilder.fromRect(a, rectLtrb(10.0, 10.0, 190.0, 190.0));

    var pixmap = try newPixmap(200, 200);
    defer pixmap.deinit(gpa);
    try fillPath(&pixmap, &path, &paint, .winding, .identity, null);

    try expectPicture("pattern/filter-bicubic.png", &pixmap);
}

// ---------------------------------------------------------------- gamma.rs

test "gamma: gamma" {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    var paint: Paint = .default;
    const stroke: Stroke = .default;
    var wide: Stroke = .default;
    wide.width = 3.0;

    const solid = raster.Shader{ .solid_color = Color.fromRgba8(255, 100, 20, 255) };
    const grad2_stops = [_]GradientStop{ stop(0.0, 255, 0, 0, 255), stop(1.0, 0, 255, 0, 255) };
    const grad2 = (try raster.LinearGradient.init(a, .{ .x = 50.0, .y = 2.0 }, .{ .x = 450.0, .y = 2.0 }, &grad2_stops, .pad, .identity)).?;

    const grad3_stops = [_]GradientStop{ stop(0.0, 255, 0, 0, 255), stop(0.5, 0, 0, 255, 255), stop(1.0, 128, 128, 128, 128) };
    const grad3 = (try raster.LinearGradient.init(a, .{ .x = 50.0, .y = 2.0 }, .{ .x = 450.0, .y = 2.0 }, &grad3_stops, .pad, .identity)).?;

    var pixmap = try newPixmap(500, 60);
    defer pixmap.deinit(gpa);
    pixmap.fill(Color.BLACK);

    var pb: PathBuilder = .init;
    try pb.moveTo(a, 20.0, 2.0);
    try pb.lineTo(a, 480.0, 3.0);
    const path = (try pb.finish(a)).?;

    const colors = [_]raster.ColorSpace{ .linear, .gamma2, .simple_srgb, .full_srgb_gamma };

    for (colors, 0..) |color_space, i| {
        const fi: f32 = @floatFromInt(i);
        const xf = Transform.fromTranslate(0.0, 4.0 * fi);

        paint.colorspace = color_space;
        paint.shader = solid;
        try strokePath(&pixmap, &path, &paint, &stroke, xf, null);

        const xf2 = Transform.fromTranslate(0.0, 20.0 + 10.0 * fi);
        paint.shader = grad2;
        try strokePath(&pixmap, &path, &paint, &wide, xf2, null);

        const xf3 = Transform.fromTranslate(0.0, 22.5 + 10.0 * fi);
        paint.shader = grad3;
        try strokePath(&pixmap, &path, &paint, &wide, xf3, null);
    }

    // pixmap.save_png("tests/images/gamma.png").unwrap();
    try expectPicture("gamma.png", &pixmap);
}

// ---------------------------------------------------------------- mask.rs

test "mask: rect" {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    const clip_path = try PathBuilder.fromRect(a, rectXywh(10.0, 10.0, 80.0, 80.0));
    var mask = (try Mask.init(gpa, 100, 100)).?;
    defer mask.deinit(gpa);
    try mask.fillPath(gpa, &clip_path, .winding, false, .identity);

    const paint = paintC(false);

    var pixmap = try newPixmap(100, 100);
    defer pixmap.deinit(gpa);
    const rect = rectXywh(0.0, 0.0, 100.0, 100.0);
    try fillRect(&pixmap, rect, &paint, .identity, &mask);

    try expectPicture("mask/rect.png", &pixmap);
}

test "mask: rect_aa" {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    const clip_path = try PathBuilder.fromRect(a, rectXywh(10.5, 10.0, 80.0, 80.5));
    var mask = (try Mask.init(gpa, 100, 100)).?;
    defer mask.deinit(gpa);
    try mask.fillPath(gpa, &clip_path, .winding, true, .identity);

    const paint = paintC(false);

    var pixmap = try newPixmap(100, 100);
    defer pixmap.deinit(gpa);
    const rect = rectXywh(0.0, 0.0, 100.0, 100.0);
    try fillRect(&pixmap, rect, &paint, .identity, &mask);

    try expectPicture("mask/rect-aa.png", &pixmap);
}

test "mask: rect_ts" {
    var pixmap = try newPixmap(100, 100);
    defer pixmap.deinit(gpa);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    const base = try PathBuilder.fromRect(a, rectXywh(10.0, 10.0, 80.0, 80.0));
    const clip_path = (try base.transform(a, Transform.fromRow(1.0, -0.3, 0.0, 1.0, 0.0, 15.0))).?;

    var mask = (try Mask.init(gpa, 100, 100)).?;
    defer mask.deinit(gpa);
    try mask.fillPath(gpa, &clip_path, .winding, false, .identity);

    const paint = paintC(false);

    const rect = rectXywh(0.0, 0.0, 100.0, 100.0);
    try fillRect(&pixmap, rect, &paint, .identity, &mask);

    try expectPicture("mask/rect-ts.png", &pixmap);
}

test "mask: circle_bottom_right_aa" {
    var pixmap = try newPixmap(100, 100);
    defer pixmap.deinit(gpa);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    const clip_path = (try PathBuilder.fromCircle(a, 100.0, 100.0, 50.0)).?;
    var mask = (try Mask.init(gpa, 100, 100)).?;
    defer mask.deinit(gpa);
    try mask.fillPath(gpa, &clip_path, .winding, true, .identity);

    const paint = paintC(false);

    const rect = rectXywh(0.0, 0.0, 100.0, 100.0);
    try fillRect(&pixmap, rect, &paint, .identity, &mask);

    try expectPicture("mask/circle-bottom-right-aa.png", &pixmap);
}

test "mask: stroke" {
    var pixmap = try newPixmap(100, 100);
    defer pixmap.deinit(gpa);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    const clip_path = try PathBuilder.fromRect(a, rectXywh(10.0, 10.0, 80.0, 80.0));
    var mask = (try Mask.init(gpa, 100, 100)).?;
    defer mask.deinit(gpa);
    try mask.fillPath(gpa, &clip_path, .winding, false, .identity);

    const paint = paintC(false);

    var stroke: Stroke = .default;
    stroke.width = 10.0;

    const path = try PathBuilder.fromRect(a, rectXywh(10.0, 10.0, 80.0, 80.0));
    try strokePath(&pixmap, &path, &paint, &stroke, .identity, &mask);

    try expectPicture("mask/stroke.png", &pixmap);
}

// Make sure we're clipping only source and not source and destination
test "mask: skip_dest" {
    var pixmap = try newPixmap(100, 100);
    defer pixmap.deinit(gpa);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    const paint = paintC(false);

    const path1 = try PathBuilder.fromRect(a, rectXywh(5.0, 5.0, 60.0, 60.0));
    try fillPath(&pixmap, &path1, &paint, .winding, .identity, null);

    var pixmap2 = try newPixmap(200, 200);
    defer pixmap2.deinit(gpa);
    var m2 = pixmap2.asMut();
    const path2 = try PathBuilder.fromRect(a, rectXywh(35.0, 35.0, 60.0, 60.0));
    try painter.mutFillPath(&m2, gpa, &path2, &paint, .winding, .identity, null);

    const clip_path = try PathBuilder.fromRect(a, rectXywh(40.0, 40.0, 40.0, 40.0));
    var mask = (try Mask.init(gpa, 100, 100)).?;
    defer mask.deinit(gpa);
    try mask.fillPath(gpa, &clip_path, .winding, true, .identity);

    const pp: PixmapPaint = .default;
    try drawPixmap(&pixmap, 0, 0, pixmap2.asRef(), &pp, .identity, &mask);

    try expectPicture("mask/skip-dest.png", &pixmap);
}

test "mask: intersect_aa" {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    const circle1 = (try PathBuilder.fromCircle(a, 75.0, 75.0, 50.0)).?;
    const circle2 = (try PathBuilder.fromCircle(a, 125.0, 125.0, 50.0)).?;

    var mask = (try Mask.init(gpa, 200, 200)).?;
    defer mask.deinit(gpa);
    try mask.fillPath(gpa, &circle1, .winding, true, .identity);
    try mask.intersectPath(gpa, &circle2, .winding, true, .identity);

    const paint = paintC(false);

    var pixmap = try newPixmap(200, 200);
    defer pixmap.deinit(gpa);
    try fillRect(&pixmap, rectXywh(0.0, 0.0, 200.0, 200.0), &paint, .identity, &mask);

    try expectPicture("mask/intersect-aa.png", &pixmap);
}

test "mask: ignore_memset" {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    const clip_path = try PathBuilder.fromRect(a, rectXywh(10.0, 10.0, 80.0, 80.0));

    var mask = (try Mask.init(gpa, 100, 100)).?;
    defer mask.deinit(gpa);
    try mask.fillPath(gpa, &clip_path, .winding, false, .identity);

    const paint = paintC(false);
    var paint2 = paint;
    paint2.setColorRgba8(50, 127, 150, 255);

    var pixmap = try newPixmap(100, 100);
    defer pixmap.deinit(gpa);
    try fillRect(&pixmap, rectXywh(0.0, 0.0, 100.0, 100.0), &paint2, .identity, &mask);

    try expectPicture("mask/ignore-memset.png", &pixmap);
}

test "mask: ignore_source" {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    const clip_path = try PathBuilder.fromRect(a, rectXywh(10.0, 10.0, 80.0, 80.0));

    var mask = (try Mask.init(gpa, 100, 100)).?;
    defer mask.deinit(gpa);
    try mask.fillPath(gpa, &clip_path, .winding, false, .identity);

    var paint: Paint = .default;
    paint.setColorRgba8(50, 127, 150, 255); // Must be opaque.
    paint.blend_mode = .source_over;
    paint.anti_alias = false;

    var pixmap = try newPixmap(100, 100);
    defer pixmap.deinit(gpa);
    pixmap.fill(Color.WHITE);
    try fillRect(&pixmap, rectXywh(0.0, 0.0, 100.0, 100.0), &paint, .identity, &mask);

    try expectPicture("mask/ignore-source.png", &pixmap);
}

test "mask: apply_mask" {
    var pixmap = try newPixmap(100, 100);
    defer pixmap.deinit(gpa);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    const clip_path = (try PathBuilder.fromCircle(a, 100.0, 100.0, 50.0)).?;
    var mask = (try Mask.init(gpa, 100, 100)).?;
    defer mask.deinit(gpa);
    try mask.fillPath(gpa, &clip_path, .winding, true, .identity);

    const paint = paintC(false);

    const rect = rectXywh(0.0, 0.0, 100.0, 100.0);
    try fillRect(&pixmap, rect, &paint, .identity, null);
    painter.pixmapApplyMask(&pixmap, &mask);

    try expectPicture("mask/apply-mask.png", &pixmap);
}

test "mask: mask_from_alpha" {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    const path = (try PathBuilder.fromCircle(a, 100.0, 100.0, 50.0)).?;

    const paint = paintC(true);

    var pixmap = try newPixmap(100, 100);
    defer pixmap.deinit(gpa);
    try fillPath(&pixmap, &path, &paint, .winding, .identity, null);

    var mask = try Mask.fromPixmap(gpa, pixmap.asRef(), .alpha);
    defer mask.deinit(gpa);

    try expectMaskPicture("mask/mask-from-alpha.png", &mask);
}

test "mask: mask_from_luma" {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    const path = (try PathBuilder.fromCircle(a, 100.0, 100.0, 50.0)).?;

    const paint = paintC(true);

    var pixmap = try newPixmap(100, 100);
    defer pixmap.deinit(gpa);
    try fillPath(&pixmap, &path, &paint, .winding, .identity, null);

    var mask = try Mask.fromPixmap(gpa, pixmap.asRef(), .luminance);
    defer mask.deinit(gpa);

    try expectMaskPicture("mask/mask-from-luma.png", &mask);
}

// ---------------------------------------------------------------- pixmap.rs

/// Fills a 200x200 pixmap with the anti-aliased circle of radius 80 used by the clone_rect tests.
fn circlePixmap() !Pixmap {
    var pixmap = try newPixmap(200, 200);
    errdefer pixmap.deinit(gpa);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    const paint = paintC(true);
    const circle = (try PathBuilder.fromCircle(a, 100.0, 100.0, 80.0)).?;
    try fillPath(&pixmap, &circle, &paint, .winding, .identity, null);
    return pixmap;
}

test "pixmap: clone_rect_1" {
    var pixmap = try circlePixmap();
    defer pixmap.deinit(gpa);

    var part = (try pixmap.asRef().cloneRect(gpa, IntRect.fromXywh(10, 15, 80, 90).?)).?;
    defer part.deinit(gpa);

    try expectPicture("pixmap/clone-rect-1.png", &part);
}

test "pixmap: clone_rect_2" {
    var pixmap = try circlePixmap();
    defer pixmap.deinit(gpa);

    var part = (try pixmap.asRef().cloneRect(gpa, IntRect.fromXywh(130, 120, 80, 90).?)).?;
    defer part.deinit(gpa);

    try expectPicture("pixmap/clone-rect-2.png", &part);
}

test "pixmap: clone_rect_out_of_bound" {
    var pixmap = try circlePixmap();
    defer pixmap.deinit(gpa);

    try std.testing.expect((try pixmap.asRef().cloneRect(gpa, IntRect.fromXywh(250, 15, 80, 90).?)) == null);
    try std.testing.expect((try pixmap.asRef().cloneRect(gpa, IntRect.fromXywh(10, 250, 80, 90).?)) == null);
    try std.testing.expect((try pixmap.asRef().cloneRect(gpa, IntRect.fromXywh(10, -250, 80, 90).?)) == null);
}

test "pixmap: fill" {
    const c = Color.fromRgba8(50, 100, 150, 200);
    var pixmap = try newPixmap(10, 10);
    defer pixmap.deinit(gpa);
    pixmap.fill(c);
    try std.testing.expectEqual(c.premultiply().toColorU8(), pixmap.pixel(1, 1).?);
}

test "pixmap: draw_pixmap" {
    // Tests that painting algorithm will switch `Bicubic`/`Bilinear` to `Nearest`.
    // Otherwise we will get a blurry image.

    // A pixmap with the bottom half filled with solid color.
    var sub_pixmap = try newPixmap(100, 100);
    defer sub_pixmap.deinit(gpa);
    {
        const paint = paintC(false);
        const rect = rectXywh(0.0, 50.0, 100.0, 50.0);
        try fillRect(&sub_pixmap, rect, &paint, .identity, null);
    }

    var paint: PixmapPaint = .default;
    paint.quality = .bicubic;

    var pixmap = try newPixmap(200, 200);
    defer pixmap.deinit(gpa);
    try drawPixmap(&pixmap, 20, 20, sub_pixmap.asRef(), &paint, .identity, null);

    try expectPicture("canvas/draw-pixmap.png", &pixmap);
}

/// The triangle of the draw_pixmap_ts and draw_pixmap_opacity tests.
fn trianglePixmap() !Pixmap {
    var pixmap = try newPixmap(100, 100);
    errdefer pixmap.deinit(gpa);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    const paint = paintC(true);

    var pb: PathBuilder = .init;
    try pb.moveTo(a, 0.0, 100.0);
    try pb.lineTo(a, 100.0, 100.0);
    try pb.lineTo(a, 50.0, 0.0);
    try pb.close(a);
    const path = (try pb.finish(a)).?;

    try fillPath(&pixmap, &path, &paint, .winding, .identity, null);
    return pixmap;
}

test "pixmap: draw_pixmap_ts" {
    var triangle = try trianglePixmap();
    defer triangle.deinit(gpa);

    var paint: PixmapPaint = .default;
    paint.quality = .bicubic;

    var pixmap = try newPixmap(200, 200);
    defer pixmap.deinit(gpa);
    try drawPixmap(&pixmap, 5, 10, triangle.asRef(), &paint, Transform.fromRow(1.2, 0.5, 0.5, 1.2, 0.0, 0.0), null);

    try expectPicture("canvas/draw-pixmap-ts.png", &pixmap);
}

test "pixmap: draw_pixmap_opacity" {
    var triangle = try trianglePixmap();
    defer triangle.deinit(gpa);

    var paint: PixmapPaint = .default;
    paint.quality = .bicubic;
    paint.opacity = 0.5;

    var pixmap = try newPixmap(200, 200);
    defer pixmap.deinit(gpa);
    try drawPixmap(&pixmap, 5, 10, triangle.asRef(), &paint, Transform.fromRow(1.2, 0.5, 0.5, 1.2, 0.0, 0.0), null);

    try expectPicture("canvas/draw-pixmap-opacity.png", &pixmap);
}

// ---------------------------------------------------------------- path.rs

/// `PathSegment::MoveTo(Point::from_xy(x, y))`.
fn mv(x: f32, y: f32) PathSegment {
    return .{ .move_to = .{ .x = x, .y = y } };
}

/// `PathSegment::LineTo(Point::from_xy(x, y))`.
fn ln(x: f32, y: f32) PathSegment {
    return .{ .line_to = .{ .x = x, .y = y } };
}

fn pt(x: f32, y: f32) Point {
    return .{ .x = x, .y = y };
}

/// `path.segments().collect::<Vec<_>>()` is equal to `expected`.
fn expectSegments(path: *const Path, expected: []const PathSegment) !void {
    var list: std.ArrayList(PathSegment) = .empty;
    defer list.deinit(gpa);
    var it = path.segments();
    while (it.next()) |seg| try list.append(gpa, seg);
    try std.testing.expectEqualDeep(expected, list.items);
}

test "path: empty" {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    const pb: PathBuilder = .init;
    try std.testing.expect((try pb.finish(a)) == null);
}

test "path: line" {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    var pb: PathBuilder = .init;
    try pb.moveTo(a, 10.0, 20.0);
    try pb.lineTo(a, 30.0, 40.0);
    const path = (try pb.finish(a)).?;

    try std.testing.expectEqualDeep(rectLtrb(10.0, 20.0, 30.0, 40.0), path.bounds);
    try expectSegments(&path, &[_]PathSegment{ mv(10.0, 20.0), ln(30.0, 40.0) });

    // Rust's `{:?}` writes the segments as text; Zig has no Debug text, so compare the same text here.
    const text = try debugSegments(&path);
    defer gpa.free(text);
    try std.testing.expectEqualStrings("M 10 20 L 30 40", text);
}

test "path: no_move_before_line" {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    var pb: PathBuilder = .init;
    try pb.lineTo(a, 30.0, 40.0);
    const path = (try pb.finish(a)).?;

    try std.testing.expectEqualDeep(rectLtrb(0.0, 0.0, 30.0, 40.0), path.bounds);
    try expectSegments(&path, &[_]PathSegment{ mv(0.0, 0.0), ln(30.0, 40.0) });
}

test "path: no_move_before_quad" {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    var pb: PathBuilder = .init;
    try pb.quadTo(a, 40.0, 30.0, 60.0, 75.0);
    const path = (try pb.finish(a)).?;

    try std.testing.expectEqualDeep(rectLtrb(0.0, 0.0, 60.0, 75.0), path.bounds);
    try expectSegments(&path, &[_]PathSegment{
        mv(0.0, 0.0),
        .{ .quad_to = .{ pt(40.0, 30.0), pt(60.0, 75.0) } },
    });
}

test "path: no_move_before_cubic" {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    var pb: PathBuilder = .init;
    try pb.cubicTo(a, 40.0, 30.0, 60.0, 75.0, 33.0, 66.0);
    const path = (try pb.finish(a)).?;

    try std.testing.expectEqualDeep(rectLtrb(0.0, 0.0, 60.0, 75.0), path.bounds);
    try expectSegments(&path, &[_]PathSegment{
        mv(0.0, 0.0),
        .{ .cubic_to = .{ pt(40.0, 30.0), pt(60.0, 75.0), pt(33.0, 66.0) } },
    });
}

test "path: no_move_before_close" {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    var pb: PathBuilder = .init;
    try pb.close(a);
    try std.testing.expect((try pb.finish(a)) == null);
}

test "path: double_close" {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    var pb: PathBuilder = .init;
    try pb.moveTo(a, 10.0, 10.0);
    try pb.lineTo(a, 20.0, 10.0);
    try pb.lineTo(a, 20.0, 20.0);
    try pb.close(a);
    try pb.close(a);
    const path = (try pb.finish(a)).?;

    try std.testing.expectEqualDeep(rectLtrb(10.0, 10.0, 20.0, 20.0), path.bounds);
    try expectSegments(&path, &[_]PathSegment{ mv(10.0, 10.0), ln(20.0, 10.0), ln(20.0, 20.0), .close });
}

test "path: double_move_to_1" {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    var pb: PathBuilder = .init;
    try pb.moveTo(a, 10.0, 20.0);
    try pb.moveTo(a, 30.0, 40.0);
    try std.testing.expect((try pb.finish(a)) == null);
}

test "path: double_move_to_2" {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    var pb: PathBuilder = .init;
    try pb.moveTo(a, 10.0, 20.0);
    try pb.moveTo(a, 20.0, 10.0);
    try pb.lineTo(a, 30.0, 40.0);
    const path = (try pb.finish(a)).?;

    try std.testing.expectEqualDeep(rectLtrb(20.0, 10.0, 30.0, 40.0), path.bounds);
    try expectSegments(&path, &[_]PathSegment{ mv(20.0, 10.0), ln(30.0, 40.0) });
}

test "path: two_contours" {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    var pb: PathBuilder = .init;
    try pb.moveTo(a, 10.0, 20.0);
    try pb.lineTo(a, 30.0, 40.0);
    try pb.moveTo(a, 100.0, 200.0);
    try pb.lineTo(a, 300.0, 400.0);
    const path = (try pb.finish(a)).?;

    try std.testing.expectEqualDeep(rectLtrb(10.0, 20.0, 300.0, 400.0), path.bounds);
    try expectSegments(&path, &[_]PathSegment{ mv(10.0, 20.0), ln(30.0, 40.0), mv(100.0, 200.0), ln(300.0, 400.0) });
}

test "path: two_closed_contours" {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    var pb: PathBuilder = .init;
    try pb.moveTo(a, 10.0, 20.0);
    try pb.lineTo(a, 30.0, 40.0);
    try pb.close(a);
    try pb.moveTo(a, 100.0, 200.0);
    try pb.lineTo(a, 300.0, 400.0);
    try pb.close(a);
    const path = (try pb.finish(a)).?;

    try std.testing.expectEqualDeep(rectLtrb(10.0, 20.0, 300.0, 400.0), path.bounds);
    try expectSegments(&path, &[_]PathSegment{
        mv(10.0, 20.0),   ln(30.0, 40.0),   .close,
        mv(100.0, 200.0), ln(300.0, 400.0), .close,
    });
}

test "path: line_after_close" {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    var pb: PathBuilder = .init;
    try pb.moveTo(a, 10.0, 20.0);
    try pb.lineTo(a, 30.0, 40.0);
    try pb.close(a);
    try pb.lineTo(a, 20.0, 20.0);
    const path = (try pb.finish(a)).?;

    try std.testing.expectEqualDeep(rectLtrb(10.0, 20.0, 30.0, 40.0), path.bounds);
    try expectSegments(&path, &[_]PathSegment{
        mv(10.0, 20.0), ln(30.0, 40.0), .close,
        mv(10.0, 20.0), ln(20.0, 20.0),
    });
}

test "path: hor_line" {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    var pb: PathBuilder = .init;
    try pb.moveTo(a, 10.0, 10.0);
    try pb.lineTo(a, 20.0, 10.0);
    const path = (try pb.finish(a)).?;

    try std.testing.expectEqualDeep(rectLtrb(10.0, 10.0, 20.0, 10.0), path.bounds);
    try expectSegments(&path, &[_]PathSegment{ mv(10.0, 10.0), ln(20.0, 10.0) });
}

test "path: ver_line" {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    var pb: PathBuilder = .init;
    try pb.moveTo(a, 10.0, 10.0);
    try pb.lineTo(a, 10.0, 20.0);
    const path = (try pb.finish(a)).?;

    try std.testing.expectEqualDeep(rectLtrb(10.0, 10.0, 10.0, 20.0), path.bounds);
    try expectSegments(&path, &[_]PathSegment{ mv(10.0, 10.0), ln(10.0, 20.0) });
}

test "path: translate" {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    var pb: PathBuilder = .init;
    try pb.moveTo(a, 10.0, 20.0);
    try pb.lineTo(a, 30.0, 40.0);
    var path = (try pb.finish(a)).?;

    path = (try path.transform(a, Transform.fromTranslate(10.0, 20.0))).?;

    try expectSegments(&path, &[_]PathSegment{ mv(20.0, 40.0), ln(40.0, 60.0) });
}

test "path: scale" {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    var pb: PathBuilder = .init;
    try pb.moveTo(a, 10.0, 20.0);
    try pb.lineTo(a, 30.0, 40.0);
    var path = (try pb.finish(a)).?;

    path = (try path.transform(a, Transform.fromScale(2.0, 0.5))).?;

    try expectSegments(&path, &[_]PathSegment{ mv(20.0, 10.0), ln(60.0, 20.0) });
}

test "path: transform" {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    var pb: PathBuilder = .init;
    try pb.moveTo(a, 10.0, 20.0);
    try pb.lineTo(a, 30.0, 40.0);
    var path = (try pb.finish(a)).?;

    path = (try path.transform(a, Transform.fromRow(2.0, 0.7, -0.3, 0.5, 10.0, 20.0))).?;

    try expectSegments(&path, &[_]PathSegment{ mv(24.0, 37.0), ln(58.0, 61.0) });
}

test "path: invalid_transform" {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    var pb: PathBuilder = .init;
    try pb.moveTo(a, 10.0, 20.0);
    try pb.lineTo(a, 30.0, 40.0);
    const path = (try pb.finish(a)).?;

    // will produce infinity
    try std.testing.expect((try path.transform(a, Transform.fromScale(std.math.floatMax(f32), std.math.floatMax(f32)))) == null);
}

test "path: circle" {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    // Must not panic.
    try std.testing.expect((try PathBuilder.fromCircle(a, 250.0, 250.0, 300.0)) != null);
}

test "path: large_circle" {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    // Must not panic.
    try std.testing.expect((try PathBuilder.fromCircle(a, 250.0, 250.0, 2000.0)) != null);
}

test "path: tight_bounds_1" {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    var pb: PathBuilder = .init;
    try pb.moveTo(a, 50.0, 85.0);
    try pb.lineTo(a, 65.0, 135.0);
    try pb.lineTo(a, 150.0, 135.0);
    try pb.lineTo(a, 85.0, 135.0);
    try pb.quadTo(a, 100.0, 45.0, 50.0, 85.0);
    const path = (try pb.finish(a)).?;
    const tight_bounds = path.computeTightBounds().?;
    try std.testing.expectEqualDeep(rectXywh(50.0, 45.0, 100.0, 90.0), path.bounds);
    try std.testing.expectEqualDeep(rectXywh(50.0, 72.692307, 100.0, 62.307693), tight_bounds);
}

test "path: tight_bounds_2" {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    var pb: PathBuilder = .init;
    try pb.moveTo(a, -19.309214, 72.11173);
    try pb.cubicTo(a, -24.832062, 67.477516, -20.490944, 62.16584, -9.61306, 60.247776);
    try pb.cubicTo(a, 1.2648277, 58.329712, 14.560249, 60.53159, 20.083096, 65.16581);
    try pb.cubicTo(a, 14.560249, 60.53159, 18.901363, 55.219913, 29.779247, 53.30185);
    try pb.cubicTo(a, 40.65713, 51.383785, 53.952557, 53.585663, 59.475407, 58.21988);
    try pb.quadTo(a, 74.4754, 70.80637, 50.083096, 90.3388);
    try pb.quadTo(a, -4.3092155, 84.69823, -19.309214, 72.11173);
    try pb.close(a);
    const path = (try pb.finish(a)).?;
    const tight_bounds = path.computeTightBounds().?;
    try std.testing.expectEqualDeep(rectXywh(-21.707121, 52.609154, 86.894302, 37.729645), tight_bounds);
}

/// The segments of `path` as Rust's `Debug` writes them: "M 10 20 L 30 40".
fn debugSegments(path: *const Path) ![]u8 {
    var text: []u8 = try gpa.alloc(u8, 0);
    errdefer gpa.free(text);
    var it = path.segments();
    while (it.next()) |seg| {
        const part = switch (seg) {
            .move_to => |p| try std.fmt.allocPrint(gpa, "M {d} {d} ", .{ p.x, p.y }),
            .line_to => |p| try std.fmt.allocPrint(gpa, "L {d} {d} ", .{ p.x, p.y }),
            .quad_to => |q| try std.fmt.allocPrint(gpa, "Q {d} {d} {d} {d} ", .{ q[0].x, q[0].y, q[1].x, q[1].y }),
            .cubic_to => |c| try std.fmt.allocPrint(gpa, "C {d} {d} {d} {d} {d} {d} ", .{ c[0].x, c[0].y, c[1].x, c[1].y, c[2].x, c[2].y }),
            .close => try std.fmt.allocPrint(gpa, "Z ", .{}),
        };
        defer gpa.free(part);
        const joined = try std.fmt.allocPrint(gpa, "{s}{s}", .{ text, part });
        gpa.free(text);
        text = joined;
    }
    const trimmed = try gpa.dupe(u8, std.mem.trimEnd(u8, text, " "));
    gpa.free(text);
    return trimmed;
}
