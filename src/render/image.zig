//! Port of resvg/crates/resvg/src/image.rs: pictures (JPEG, PNG, GIF, WebP,
//! decoded here) and nested SVGs, drawn with the transform and quality the
//! document asks for.
const std = @import("std");
const Allocator = std.mem.Allocator;
const build_options = @import("build_options");
const raster = @import("../raster/root.zig");
const pathlib = @import("../path/root.zig");
const tree = @import("../tree.zig");
const root = @import("root.zig");
const wuffz = if (build_options.images) @import("wuffz") else struct {};

const log = std.log.scoped(.zvg);

pub fn render(gpa: Allocator, image: *const tree.Image, transform: pathlib.Transform, pixmap: *raster.PixmapMut) Allocator.Error!void {
    if (!image.visible) return;

    try renderInner(gpa, image.kind, transform, image.rendering_mode, pixmap);
}

fn renderInner(gpa: Allocator, image_kind: tree.ImageKind, transform: pathlib.Transform, rendering_mode: tree.ImageRendering, pixmap: *raster.PixmapMut) Allocator.Error!void {
    switch (image_kind) {
        .svg => |svg| {
            _ = try renderVector(gpa, svg, transform, pixmap);
        },
        else => {
            if (comptime build_options.images) {
                _ = try renderRaster(gpa, image_kind, transform, rendering_mode, pixmap);
            } else {
                log.warn("Images decoding was disabled by a build feature.", .{});
            }
        },
    }
}

fn renderVector(gpa: Allocator, svg: *const tree.Tree, transform: pathlib.Transform, pixmap: *raster.PixmapMut) Allocator.Error!?void {
    const size = pixmap.size;
    var sub_pixmap = (try raster.Pixmap.init(gpa, size.width, size.height)).?;
    defer sub_pixmap.deinit(gpa);

    {
        var sub_mut = sub_pixmap.asMut();
        try root.render(gpa, svg, transform, &sub_mut);
    }
    const paint: raster.PixmapPaint = .default;
    try pixmap.drawPixmap(gpa, 0, 0, sub_pixmap.asRef(), &paint, .identity, null);

    return {};
}

/// Decodes a picture to premultiplied RGBA8. Null when it cannot be decoded.
fn decodeRaster(gpa: Allocator, image: tree.ImageKind) Allocator.Error!?raster.Pixmap {
    if (comptime !build_options.images) return null;

    const Picture = struct { data: []const u8, name: []const u8 };
    const picture: Picture = switch (image) {
        .svg => return null,
        .jpeg => |d| .{ .data = d, .name = "JPEG" },
        .png => |d| .{ .data = d, .name = "PNG" },
        .gif => |d| .{ .data = d, .name = "GIF" },
        .webp => |d| .{ .data = d, .name = "WebP" },
    };

    var decoded = wuffz.Image.decodeWithOptions(gpa, picture.data, .{ .format = .rgba8, .max_pixel_bytes = 1 << 29 }) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        log.warn("Failed to decode a {s} image.", .{picture.name});
        return null;
    };
    defer decoded.deinit();

    var pixmap = (try raster.Pixmap.init(gpa, decoded.width, decoded.height)) orelse return null;
    const row_bytes: usize = @as(usize, decoded.width) * 4;
    const dst = pixmap.dataMut();
    for (0..decoded.height) |y| {
        const src_start = y * decoded.stride;
        const row = dst[y * row_bytes ..][0..row_bytes];
        @memcpy(row, decoded.pixels[src_start..][0..row_bytes]);
        // tiny-skia's rounding, so that pixels come out as in resvg.
        var x: usize = 0;
        while (x < row.len) : (x += 4) {
            if (row[x + 3] == 255) continue;
            for (row[x..][0..3]) |*v| v.* = @import("../raster/color.zig").premultiplyU8(v.*, row[x + 3]);
        }
    }
    return pixmap;
}

fn renderRaster(gpa: Allocator, image: tree.ImageKind, transform: pathlib.Transform, rendering_mode: tree.ImageRendering, pixmap: *raster.PixmapMut) Allocator.Error!?void {
    var picture = (try decodeRaster(gpa, image)) orelse return null;
    defer picture.deinit(gpa);

    const picture_size = picture.size();
    const size = pathlib.Size.fromWh(@floatFromInt(picture_size.width), @floatFromInt(picture_size.height)) orelse return null;
    const rect = size.toRect(0.0, 0.0) orelse return null;

    const quality: raster.FilterQuality = switch (rendering_mode) {
        .optimize_quality => .bicubic,
        .optimize_speed => .nearest,
        .smooth => .bilinear,
        .high_quality => .bicubic,
        .crisp_edges => .nearest,
        .pixelated => .nearest,
    };

    var paint = raster.Paint.default;
    paint.shader = raster.Pattern.init(
        picture.asRef(),
        .pad,
        quality,
        1.0,
        .identity,
    );

    try pixmap.fillRect(gpa, rect, &paint, transform, null);

    return {};
}
