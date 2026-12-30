//! Port of tiny-skia/src/mask.rs: 8-bit alpha masks and the views onto them.

const std = @import("std");
const Allocator = std.mem.Allocator;
const log = std.log.scoped(.zvg);
const tsp = @import("../path/root.zig");
const color = @import("color.zig");
const geom = @import("geom.zig");
const pipeline = @import("pipeline/root.zig");
const pixmap_mod = @import("pixmap.zig");
const painter = @import("painter.zig");
const scan = @import("scan/root.zig");

const Transform = tsp.Transform;
const IntRect = tsp.IntRect;
const IntSize = tsp.IntSize;
const Path = tsp.Path;
const PixmapRef = pixmap_mod.PixmapRef;
const SubPixmapMut = pixmap_mod.SubPixmapMut;
const FillRule = painter.FillRule;

/// Mask type.
pub const MaskType = enum {
    alpha,
    luminance,
};

/// A container that owns a mask: one byte of coverage per pixel.
pub const Mask = struct {
    width: u32,
    height: u32,
    data: []u8,

    /// Allocates a new mask.
    ///
    /// A mask is filled with zeros. Zero size is an error.
    pub fn init(gpa: Allocator, width: u32, height: u32) Allocator.Error!?Mask {
        const isz = IntSize.fromWh(width, height) orelse return null;
        const data = try gpa.alloc(u8, @as(usize, width) * @as(usize, height));
        @memset(data, 0);
        return .{ .width = isz.width, .height = isz.height, .data = data };
    }

    /// Creates a mask from a pixmap: the alpha channel, or the luminance.
    pub fn fromPixmap(gpa: Allocator, pixmap: PixmapRef, mask_type: MaskType) Allocator.Error!Mask {
        const data_len = @as(usize, pixmap.size.width) * @as(usize, pixmap.size.height);
        const mask = Mask{
            .width = pixmap.size.width,
            .height = pixmap.size.height,
            .data = try gpa.alloc(u8, data_len),
        };
        @memset(mask.data, 0);

        switch (mask_type) {
            .alpha => {
                for (pixmap.pixels(), mask.data) |p, *a| {
                    a.* = p.a;
                }
            },
            .luminance => {
                for (pixmap.pixels(), mask.data) |p, *ma| {
                    var r: f32 = @as(f32, @floatFromInt(p.r)) / 255.0;
                    var g: f32 = @as(f32, @floatFromInt(p.g)) / 255.0;
                    var b: f32 = @as(f32, @floatFromInt(p.b)) / 255.0;
                    const a: f32 = @as(f32, @floatFromInt(p.a)) / 255.0;
                    if (p.a != 0) {
                        r /= a;
                        g /= a;
                        b /= a;
                    }
                    const luma = r * 0.2126 + g * 0.7152 + b * 0.0722;
                    ma.* = std.math.lossyCast(u8, @ceil(std.math.clamp((luma * a) * 255.0, 0.0, 255.0)));
                }
            },
        }
        return mask;
    }

    /// Creates a new mask by taking ownership over an image buffer.
    ///
    /// The size needs to match the data provided. On failure the caller
    /// keeps the buffer.
    pub fn fromVec(data: []u8, width: u32, height: u32) ?Mask {
        const isz = IntSize.fromWh(width, height) orelse return null;
        const data_len = @as(usize, width) * @as(usize, height);
        if (data.len != data_len) return null;
        return .{ .width = isz.width, .height = isz.height, .data = data };
    }

    /// Frees the buffer. `gpa` must be the allocator the mask was made with.
    pub fn deinit(self: *Mask, gpa: Allocator) void {
        gpa.free(self.data);
        self.* = undefined;
    }

    /// Returns a copy of the mask, with its own buffer from `gpa`.
    pub fn clone(self: *const Mask, gpa: Allocator) Allocator.Error!Mask {
        return .{
            .width = self.width,
            .height = self.height,
            .data = try gpa.dupe(u8, self.data),
        };
    }

    /// Returns mask's size.
    pub fn size(self: *const Mask) IntSize {
        return .{ .width = self.width, .height = self.height };
    }

    /// Consumes the mask and returns its bytes. The caller frees them with the
    /// `gpa` the mask was made with.
    pub fn take(self: Mask) []u8 {
        return self.data;
    }

    /// Returns a view of the whole mask.
    pub fn asSubmask(self: *const Mask) SubMaskRef {
        return .{
            .size = .{ .width = self.width, .height = self.height },
            .real_width = self.width,
            .data = self.data,
        };
    }

    /// Returns a view of the part of the mask that intersects `rect`.
    pub fn submask(self: *const Mask, rect: IntRect) ?SubMaskRef {
        const self_rect = IntRect.fromXywh(0, 0, self.width, self.height) orelse return null;
        const r = self_rect.intersect(rect) orelse return null;
        const row_bytes = @as(usize, self.width);
        const offset = @as(usize, @intCast(r.top())) * row_bytes + @as(usize, @intCast(r.left()));
        return .{
            .size = .{ .width = r.width, .height = r.height },
            .real_width = self.width,
            .data = self.data[offset..],
        };
    }

    /// Returns a `SubPixmapMut` over the whole mask, one byte per pixel.
    pub fn asSubpixmap(self: *Mask) SubPixmapMut {
        return .{
            .data = self.data,
            .size = .{ .width = self.width, .height = self.height },
            .real_width = self.width,
        };
    }

    /// Returns a `SubPixmapMut` over the part of the mask that intersects `rect`.
    pub fn subpixmap(self: *Mask, rect: IntRect) ?SubPixmapMut {
        const self_rect = IntRect.fromXywh(0, 0, self.width, self.height) orelse return null;
        const r = self_rect.intersect(rect) orelse return null;
        const row_bytes = @as(usize, self.width);
        const offset = @as(usize, @intCast(r.top())) * row_bytes + @as(usize, @intCast(r.left()));
        return .{
            .data = self.data[offset..],
            .size = .{ .width = r.width, .height = r.height },
            .real_width = self.width,
        };
    }

    /// Fills the mask with the coverage of `path`. Temporary memory comes from a
    /// short arena over `gpa`.
    pub fn fillPath(
        self: *Mask,
        gpa: Allocator,
        path: *const Path,
        fill_rule: FillRule,
        anti_alias: bool,
        transform: Transform,
    ) Allocator.Error!void {
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        try self.fillPathIn(arena.allocator(), path, fill_rule, anti_alias, transform);
    }

    fn fillPathIn(
        self: *Mask,
        arena: Allocator,
        path: *const Path,
        fill_rule: FillRule,
        anti_alias: bool,
        transform: Transform,
    ) Allocator.Error!void {
        if (transform.isIdentity()) {
            const path_bounds = path.bounds;
            if (painter.isNearlyZero(path_bounds.width()) or painter.isNearlyZero(path_bounds.height())) {
                log.warn("empty paths and horizontal/vertical lines cannot be filled", .{});
                return;
            }
            if (painter.isTooBigForMath(path)) {
                log.warn("path coordinates are too big", .{});
                return;
            }
            if (painter.DrawTiler.init(self.width, self.height)) |tiler_init| {
                var tiler = tiler_init;
                var cur: Path = path.*; // TODO: avoid cloning
                while (tiler.next()) |tile| {
                    const ts = Transform.fromTranslate(-@as(f32, @floatFromInt(tile.x)), -@as(f32, @floatFromInt(tile.y)));
                    cur = (try cur.transform(arena, ts)) orelse {
                        log.warn("path transformation failed", .{});
                        return;
                    };
                    const clip_rect = geom.IntSizeExt.toScreenIntRect(tile.size(), 0, 0);
                    var subpix = self.subpixmap(tile.toIntRect()) orelse continue; // technically unreachable
                    var blitter_impl = pipeline.RasterPipelineBlitter.initMask(&subpix) orelse continue; // nothing to do, all good
                    const blitter = blitter_impl.asBlitter();
                    if (anti_alias) {
                        try scan.path_aa.fillPath(arena, &cur, fill_rule, &clip_rect, blitter);
                    } else {
                        try scan.path.fillPath(arena, &cur, fill_rule, &clip_rect, blitter);
                    }
                    const ts2 = Transform.fromTranslate(@as(f32, @floatFromInt(tile.x)), @as(f32, @floatFromInt(tile.y)));
                    cur = (try cur.transform(arena, ts2)) orelse return; // technically unreachable
                }
            } else {
                const clip_rect = geom.IntSizeExt.toScreenIntRect(self.size(), 0, 0);
                var subpix = self.asSubpixmap();
                var blitter_impl = pipeline.RasterPipelineBlitter.initMask(&subpix) orelse return; // nothing to do, all good
                const blitter = blitter_impl.asBlitter();
                if (anti_alias) {
                    try scan.path_aa.fillPath(arena, path, fill_rule, &clip_rect, blitter);
                } else {
                    try scan.path.fillPath(arena, path, fill_rule, &clip_rect, blitter);
                }
            }
        } else {
            const tp = (try path.transform(arena, transform)) orelse {
                log.warn("path transformation failed", .{});
                return;
            };
            try self.fillPathIn(arena, &tp, fill_rule, anti_alias, Transform.identity);
        }
    }

    /// Intersects the mask with the coverage of `path`.
    pub fn intersectPath(
        self: *Mask,
        gpa: Allocator,
        path: *const Path,
        fill_rule: FillRule,
        anti_alias: bool,
        transform: Transform,
    ) Allocator.Error!void {
        var sub_mask = (try Mask.init(gpa, self.width, self.height)).?;
        defer sub_mask.deinit(gpa);
        try sub_mask.fillPath(gpa, path, fill_rule, anti_alias, transform);
        for (self.data, sub_mask.data) |*a, b| {
            a.* = color.premultiplyU8(a.*, b);
        }
    }

    /// Inverts every value of the mask.
    pub fn invert(self: *Mask) void {
        for (self.data) |*a| {
            a.* = 255 - a.*;
        }
    }

    /// Sets every value of the mask to zero.
    pub fn clear(self: *Mask) void {
        @memset(self.data, 0);
    }
};

/// A borrowed rectangle of a mask, with the row stride of its parent mask.
pub const SubMaskRef = struct {
    data: []const u8,
    size: IntSize,
    real_width: u32,

    pub fn maskCtx(self: SubMaskRef) pipeline.MaskCtx {
        return .{
            .data = self.data,
            .real_width = self.real_width,
        };
    }
};

test "mask from pixmap alpha" {
    const testing = std.testing;
    var buf = [_]u8{ 0, 0, 0, 10, 0, 0, 0, 200 };
    const pm = PixmapRef.fromBytes(&buf, 2, 1).?;
    var m = try Mask.fromPixmap(testing.allocator, pm, .alpha);
    defer m.deinit(testing.allocator);
    try testing.expectEqualSlices(u8, &.{ 10, 200 }, m.data);
}
