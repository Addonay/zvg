//! Port of filtra/src/lib.rs (`apply`, `Plan`, `Transform`) and
//! filtra/src/cpu/pixmap.rs (`PixmapMut`), the entry points of the filter code.
//!
//! `apply` filters a target in place. The target holds the `SourceGraphic`, as a
//! premultiplied sRGB RGBA8 pixmap. Afterwards it holds the result, and every
//! pixel outside the filter region is transparent.
//!
//! The `Transform` maps the user space of the filter to the pixels of the
//! target; a negative scale flips an axis. Rotations and skews are left to the
//! caller.
const std = @import("std");
const Allocator = std.mem.Allocator;
const core = @import("core.zig");
const types = @import("types.zig");
const plan_mod = @import("plan.zig");
const buffers_mod = @import("buffers.zig");
const planner = @import("planner.zig");
const executor = @import("executor.zig");
const kernels = @import("kernels/root.zig");
const tree = @import("../tree.zig");

pub const IntRect = core.IntRect;
pub const BufferPool = executor.BufferPool;

/// A scale and translation that maps user space to pixels.
pub const Transform = struct {
    /// The horizontal scale.
    sx: f32,
    /// The vertical scale.
    sy: f32,
    /// The horizontal translation in pixels.
    tx: f32,
    /// The vertical translation in pixels.
    ty: f32,

    /// Creates a transform from its scales and translations.
    pub fn init(sx: f32, sy: f32, tx: f32, ty: f32) Transform {
        return .{ .sx = sx, .sy = sy, .tx = tx, .ty = ty };
    }
};

/// Premultiplied RGBA8 pixels borrowed from elsewhere, stored row by row.
pub const PixmapMut = struct {
    width: u32,
    height: u32,
    data: []u8,

    /// Borrows premultiplied RGBA8 data as a pixmap. The length has to match the size.
    pub fn fromData(data: []u8, width: u32, height: u32) PixmapMut {
        const len = @as(usize, width) * @as(usize, height) * 4;
        std.debug.assert(data.len == len); // the data length doesn't match the size
        return .{ .width = width, .height = height, .data = data };
    }

    pub fn size(self: *const PixmapMut) [2]u32 {
        return .{ self.width, self.height };
    }

    pub fn source(self: *const PixmapMut) kernels.Source {
        return kernels.Source.init(self.data, self.width, self.height, 0, 0);
    }

    pub fn target(self: *PixmapMut) kernels.Target {
        return kernels.Target.init(self.data, self.width, self.height, 0, 0);
    }
};

/// A filter planned for a target of a given size.
pub const Plan = struct {
    filter: *const types.Filter,
    size: [2]u32,
    steps: plan_mod.Steps,
    buffers: buffers_mod.Buffers,
    /// The filter primitive subregion of each node.
    subregions: []const types.Rect,

    /// Plans `filter` for a target of `width` × `height` pixels, with `transform` mapping user space
    /// to its pixels. The plan lives in `arena`.
    pub fn init(arena: Allocator, filter: *const types.Filter, transform: Transform, width: u32, height: u32) Allocator.Error!Plan {
        const bounds: IntRect = .init(
            0,
            0,
            @intCast(@min(width, std.math.maxInt(i32))),
            @intCast(@min(height, std.math.maxInt(i32))),
        );
        const steps = try planner.plan(arena, filter, transform, bounds);
        const assignment = try buffers_mod.assignBuffers(arena, steps.steps, steps.rects, steps.output);

        return .{
            .filter = filter,
            .size = .{ width, height },
            .steps = steps,
            .buffers = assignment,
            .subregions = try filter.subregions(arena),
        };
    }

    /// The number of buffers for intermediate images.
    pub fn bufferCount(self: *const Plan) usize {
        return self.buffers.sizes.len;
    }

    /// The number of pixels of the largest buffer for intermediate images.
    pub fn bufferSize(self: *const Plan) u64 {
        var largest: u64 = 0;
        for (self.buffers.sizes) |size| largest = @max(largest, size);
        return largest;
    }

    /// Applies the filter to `target` in place. `renderer.render(node, rect, data)` draws the
    /// content of each `feImage` node into `data`.
    pub fn apply(self: *const Plan, gpa: Allocator, pool: *BufferPool, target: PixmapMut, renderer: anytype) Allocator.Error!void {
        const target_size = target.size();
        std.debug.assert(std.mem.eql(u32, &target_size, &self.size)); // the target has a different size

        try executor.execute(pool, gpa, self.steps, self.buffers, target, renderer);
    }
};

/// Applies `filter` to `target` in place, with `transform` mapping user space to its pixels.
/// For each `feImage` node, `renderImage(ctx, image, subregion, rect, data)` renders its content
/// into `data`, a transparent buffer of the pixels of `rect`.
pub fn apply(
    gpa: Allocator,
    filter: *const types.Filter,
    target: PixmapMut,
    transform: Transform,
    ctx: anytype,
    comptime renderImage: anytype,
) Allocator.Error!void {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const target_size = target.size();
    const plan = try Plan.init(arena, filter, transform, target_size[0], target_size[1]);
    var pool: BufferPool = .init(0);
    defer pool.deinit(gpa);

    const renderer: ImageRenderer(@TypeOf(ctx), renderImage) = .{
        .ctx = ctx,
        .filter = filter,
        .subregions = plan.subregions,
    };
    try plan.apply(gpa, &pool, target, renderer);
}

/// Hands the content of each `feImage` node to the caller.
fn ImageRenderer(comptime Ctx: type, comptime renderImage: anytype) type {
    return struct {
        ctx: Ctx,
        filter: *const types.Filter,
        subregions: []const types.Rect,

        pub fn render(self: @This(), node: usize, rect: IntRect, data: []u8) Allocator.Error!void {
            switch (self.filter.nodes[node].primitive) {
                .image => |image| try renderImage(self.ctx, image, self.subregions[node], rect, data),
                else => {},
            }
        }
    };
}

test "a filter without primitives makes the pixmap transparent" {
    var pixels = [_]u8{ 255, 0, 0, 255, 255, 0, 0, 255, 255, 0, 0, 255, 255, 0, 0, 255 };
    const pixmap: PixmapMut = .fromData(&pixels, 2, 2);
    const filter: types.Filter = .{ .region = .init(0, 0, 2, 2), .nodes = &.{} };

    const Noop = struct {
        fn render(_: void, _: *tree.Group, _: types.Rect, _: IntRect, _: []u8) Allocator.Error!void {}
    };
    try apply(std.testing.allocator, &filter, pixmap, .init(1, 1, 0, 0), {}, Noop.render);
    for (pixels) |byte| try std.testing.expectEqual(@as(u8, 0), byte);
}
