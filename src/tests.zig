//! The whole way from a file to pixels.
const std = @import("std");
const zvg = @import("root.zig");
const a = std.testing.allocator;

fn draw(svg: []const u8, fit: zvg.Fit) !zvg.Pixmap {
    const tree = try zvg.parse(a, svg, &.{});
    defer tree.deinit();
    return zvg.renderAlloc(a, tree, fit);
}

fn pixel(p: zvg.Pixmap, x: usize, y: usize) [4]u8 {
    return p.data[(y * p.width + x) * 4 ..][0..4].*;
}

test "a rectangle lands where it should, at any scale" {
    var one = try draw(
        \\<svg xmlns="http://www.w3.org/2000/svg" width="10" height="20"><rect x="2" y="2" width="6" height="16" fill="#ff8000"/></svg>
    , .{});
    defer one.deinit(a);
    try std.testing.expectEqual(10, one.width);
    try std.testing.expectEqual(20, one.height);
    try std.testing.expectEqual([4]u8{ 0, 0, 0, 0 }, pixel(one, 0, 0));
    try std.testing.expectEqual([4]u8{ 255, 128, 0, 255 }, pixel(one, 5, 5));

    var big = try draw(
        \\<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 10 20"><rect x="2" y="2" width="6" height="16" fill="#ff8000"/></svg>
    , .{ .width = 100 });
    defer big.deinit(a);
    try std.testing.expectEqual(200, big.height);
    try std.testing.expectEqual([4]u8{ 255, 128, 0, 255 }, pixel(big, 25, 25));
    try std.testing.expectEqual([4]u8{ 0, 0, 0, 0 }, pixel(big, 15, 25));
}

test "what is not an SVG is refused" {
    for ([_][]const u8{ "", "hello", "<svg", "\xff\xfe\x00", "<html/>", "\x1f\x8b\x08" }) |bad| {
        if (zvg.parse(a, bad, &.{})) |tree| {
            tree.deinit();
            return error.TestUnexpectedResult;
        } else |_| {}
    }
}

test "the simplified document can be read" {
    const tree = try zvg.parse(a,
        \\<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24"><style>.a{stroke:red}</style>
        \\<g fill="none" stroke-width="2"><path id="p" class="a" d="M4 12h16"/></g></svg>
    , &.{});
    defer tree.deinit();
    const node = tree.nodeById("p") orelse return error.TestUnexpectedResult;
    try std.testing.expect(node.path.fill == null);
    try std.testing.expectEqual(zvg.tree.Color.rgb(255, 0, 0), node.path.stroke.?.paint.color);
    try std.testing.expectEqual(2, node.path.stroke.?.width);
}

test "a pattern tile of a billion pixels does not fill the memory" {
    var p = try draw(
        \\<svg xmlns="http://www.w3.org/2000/svg" width="40" height="40"><pattern id="p" patternUnits="userSpaceOnUse" width="20" height="99999999999">
        \\<rect width="10" height="40" fill="red"/></pattern><rect width="40" height="40" fill="url(#p)"/></svg>
    , .{});
    defer p.deinit(a);
    try std.testing.expectEqual([4]u8{ 255, 0, 0, 255 }, pixel(p, 5, 30));
    try std.testing.expectEqual([4]u8{ 0, 0, 0, 0 }, pixel(p, 15, 30));
}

test "the file's bytes may go once it is parsed" {
    const svg = try a.dupe(u8,
        \\<svg xmlns="http://www.w3.org/2000/svg" width="4" height="4"><g id="gone"><rect id="r&amp;" width="4" height="4" fill="#00f"/></g></svg>
    );
    const tree = zvg.parse(a, svg, &.{}) catch |e| {
        a.free(svg);
        return e;
    };
    defer tree.deinit();
    @memset(svg, 'x');
    a.free(svg);
    try std.testing.expect(tree.nodeById("gone") != null or tree.nodeById("r&") != null);
    var p = try zvg.renderAlloc(a, tree, .{});
    defer p.deinit(a);
    try std.testing.expectEqual([4]u8{ 0, 0, 255, 255 }, pixel(p, 2, 2));
}

// Zig only runs the tests of files that a test names.
test {
    _ = @import("css.zig");
    _ = @import("css/selector.zig");
    _ = @import("css/stream.zig");
    _ = @import("filter/buffers.zig");
    _ = @import("filter/core.zig");
    _ = @import("filter/kernels/convolve_matrix.zig");
    _ = @import("filter/kernels/morphology.zig");
    _ = @import("filter/kernels/pixmap.zig");
    _ = @import("filter/kernels/simd.zig");
    _ = @import("filter/planner.zig");
    _ = @import("filter/root.zig");
    _ = @import("filter/types.zig");
    _ = @import("parser/data_url.zig");
    _ = @import("parser/image_size.zig");
    _ = @import("parser/root.zig");
    _ = @import("parser/svgtree/root.zig");
    _ = @import("parser/svgtree/text.zig");
    _ = @import("parser/svgtree/values.zig");
    _ = @import("path/dash.zig");
    _ = @import("path/path_geometry.zig");
    _ = @import("path/rect.zig");
    _ = @import("path/root.zig");
    _ = @import("path/scalar.zig");
    _ = @import("path/size.zig");
    _ = @import("path/stroker.zig");
    _ = @import("path/transform.zig");
    _ = @import("raster/color.zig");
    _ = @import("raster/fixed_point.zig");
    _ = @import("raster/geom.zig");
    _ = @import("raster/mask.zig");
    _ = @import("raster/math.zig");
    _ = @import("raster/painter.zig");
    _ = @import("raster/path64/mod.zig");
    _ = @import("raster/path64/quad64.zig");
    _ = @import("raster/path_geometry.zig");
    _ = @import("raster/pipeline/root.zig");
    _ = @import("raster/pixmap.zig");
    _ = @import("raster/shaders/gradient.zig");
    _ = @import("raster/shaders/linear_gradient.zig");
    _ = @import("raster/shaders/radial_gradient.zig");
    _ = @import("raster/shaders/root.zig");
    _ = @import("render/mask.zig");
    _ = @import("render/png.zig");
    _ = @import("render/root.zig");
    _ = @import("svgtypes/angle.zig");
    _ = @import("svgtypes/aspect_ratio.zig");
    _ = @import("svgtypes/color.zig");
    _ = @import("svgtypes/colors.zig");
    _ = @import("svgtypes/directional_position.zig");
    _ = @import("svgtypes/filter_functions.zig");
    _ = @import("svgtypes/font.zig");
    _ = @import("svgtypes/funciri.zig");
    _ = @import("svgtypes/length.zig");
    _ = @import("svgtypes/number.zig");
    _ = @import("svgtypes/paint.zig");
    _ = @import("svgtypes/paint_order.zig");
    _ = @import("svgtypes/path.zig");
    _ = @import("svgtypes/points.zig");
    _ = @import("svgtypes/root.zig");
    _ = @import("svgtypes/stream.zig");
    _ = @import("svgtypes/transform.zig");
    _ = @import("svgtypes/transform_origin.zig");
    _ = @import("svgtypes/url.zig");
    _ = @import("svgtypes/viewbox.zig");
    _ = @import("writer_test.zig");
    _ = @import("xml.zig");
    _ = @import("xml/parse.zig");
    _ = @import("xml/tokenizer.zig");
    _ = @import("xml/tokenizer_tests.zig");
    if (@import("build_options").images) _ = @import("raster/reference_tests.zig");
    if (@import("build_options").text) {
        _ = @import("text/bidi.zig");
        _ = @import("text/font.zig");
        _ = @import("text/fontdb.zig");
        _ = @import("text/grapheme.zig");
        _ = @import("text/script.zig");
        _ = @import("text/shaper.zig");
        _ = @import("text/vertical_orientation.zig");
    }
}
