//! Port of tiny-skia/src/shaders/gradient.rs: the stops and the pipeline stages
//! shared by the linear, radial and sweep gradients.
//!
//! Rust keeps the stops and the pipeline context in `Vec`s. Here they are copied
//! into the arena that the caller passes, so the shader lives as long as that arena.

const std = @import("std");
const Allocator = std.mem.Allocator;
const log = std.log.scoped(.zvg);
const tsp = @import("../../path/root.zig");
const scalar = @import("../../path/scalar.zig");
const color = @import("../color.zig");
const pipeline = @import("../pipeline/root.zig");
const root = @import("root.zig");

const Color = color.Color;
const ColorSpace = color.ColorSpace;
const Transform = tsp.Transform;
const Point = tsp.Point;
const SpreadMode = root.SpreadMode;

/// Gradients closer than this are treated as degenerate.
pub const DEGENERATE_THRESHOLD: f32 = 1.0 / @as(f32, 32768.0);

/// A colour at a position on the gradient line, in 0..=1.
pub const GradientStop = struct {
    position: f32,
    color: Color,

    /// `position` is clamped to 0..=1.
    pub fn init(position: f32, c: Color) GradientStop {
        return .{
            .position = scalar.normalizedClamped(position),
            .color = c,
        };
    }
};

/// A callback that pushes extra stages before or after the gradient stages.
/// This is Rust's `&dyn Fn(&mut RasterPipelineBuilder)`.
pub const Hook = struct {
    ctx: *const anyopaque,
    call: *const fn (ctx: *const anyopaque, p: *pipeline.RasterPipelineBuilder) void,

    pub fn run(self: Hook, p: *pipeline.RasterPipelineBuilder) void {
        self.call(self.ctx, p);
    }
};

const no_hook_data: u8 = 0;

fn noHookCall(ctx: *const anyopaque, p: *pipeline.RasterPipelineBuilder) void {
    _ = ctx;
    _ = p;
}

/// A hook that pushes nothing.
pub const no_hook: Hook = .{ .ctx = &no_hook_data, .call = noHookCall };

/// The part of a gradient that all gradient shaders share.
pub const Gradient = struct {
    stops: []GradientStop,
    tile_mode: SpreadMode,
    transform: Transform,
    points_to_unit: Transform,
    colors_are_opaque: bool,
    has_uniform_stops: bool,

    /// `stops` are copied. There must be at least two.
    pub fn init(
        arena: Allocator,
        stops_in: []const GradientStop,
        tile_mode: SpreadMode,
        transform: Transform,
        points_to_unit: Transform,
    ) Allocator.Error!Gradient {
        std.debug.assert(stops_in.len > 1);
        var stops: std.ArrayList(GradientStop) = .empty;
        try stops.appendSlice(arena, stops_in);

        // Note: we let the caller skip the first and/or last position.
        // i.e. pos[0] = 0.3, pos[1] = 0.7
        // In these cases, we insert dummy entries to ensure that the final data
        // will be bracketed by [0, 1].
        // i.e. our_pos[0] = 0, our_pos[1] = 0.3, our_pos[2] = 0.7, our_pos[3] = 1
        const dummy_first = stops.items[0].position != 0.0;
        const dummy_last = stops.items[stops.items.len - 1].position != 1.0;

        // Now copy over the colors, adding the dummies as needed.
        if (dummy_first) {
            try stops.insert(arena, 0, GradientStop.init(0.0, stops.items[0].color));
        }

        if (dummy_last) {
            try stops.append(arena, GradientStop.init(1.0, stops.items[stops.items.len - 1].color));
        }

        var colors_are_opaque = true;
        for (stops.items) |p| {
            if (!p.color.isOpaque()) colors_are_opaque = false;
        }

        // Pin the last value to 1.0, and make sure positions are monotonic.
        const start_index: usize = if (dummy_first) 0 else 1;
        var prev: f32 = 0.0;
        var has_uniform_stops = true;

        const uniform_step = stops.items[start_index].position - prev;
        for (start_index..stops.items.len) |i| {
            const curr = if (i + 1 == stops.items.len)
                // The last one must be zero.
                1.0
            else
                color.bound(stops.items[i].position, prev, 1.0);

            has_uniform_stops = has_uniform_stops and isNearlyEqual(uniform_step, curr - prev);
            stops.items[i].position = scalar.normalizedClamped(curr);
            prev = curr;
        }

        return .{
            .stops = stops.items,
            .tile_mode = tile_mode,
            .transform = transform,
            .points_to_unit = points_to_unit,
            .colors_are_opaque = colors_are_opaque,
            .has_uniform_stops = has_uniform_stops,
        };
    }

    /// Pushes the stages for the gradient. Returns `false` when the transform
    /// cannot be inverted: nothing is rendered then.
    pub fn pushStages(
        self: *const Gradient,
        arena: Allocator,
        p: *pipeline.RasterPipelineBuilder,
        cs: ColorSpace,
        push_stages_pre: Hook,
        push_stages_post: Hook,
    ) Allocator.Error!bool {
        p.push(.seed_shader);

        const ts_inv = self.transform.invert() orelse {
            log.warn("failed to invert a gradient transform. Nothing will be rendered", .{});
            return false;
        };

        const ts = ts_inv.postConcat(self.points_to_unit);
        p.pushTransform(ts);

        push_stages_pre.run(p);

        switch (self.tile_mode) {
            .reflect => {
                p.push(.reflect_x1);
            },
            .repeat => {
                p.push(.repeat_x1);
            },
            .pad => {
                if (self.has_uniform_stops) {
                    // We clamp only when the stops are evenly spaced.
                    // If not, there may be hard stops, and clamping ruins hard stops at 0 and/or 1.
                    // In that case, we must make sure we're using the general "gradient" stage,
                    // which is the only stage that will correctly handle unclamped t.
                    p.push(.pad_x1);
                }
            },
        }

        // The two-stop case with stops at 0 and 1.
        if (self.stops.len == 2) {
            std.debug.assert(self.has_uniform_stops);

            const c0 = cs.expandColor(self.stops[0].color);
            const c1 = cs.expandColor(self.stops[1].color);

            p.ctx.evenly_spaced_2_stop_gradient = .{
                .factor = .{
                    .r = c1.r - c0.r,
                    .g = c1.g - c0.g,
                    .b = c1.b - c0.b,
                    .a = c1.a - c0.a,
                },
                .bias = gradientColorFrom(c0),
            };

            p.push(.evenly_spaced_2_stop_gradient);
        } else {
            // Unlike Skia, we do not support the `evenly_spaced_gradient` stage.
            // In our case, there is no performance difference.
            var ctx: pipeline.GradientCtx = .{};

            // Note: In order to handle clamps in search, the search assumes
            // a stop conceptually placed at -inf.
            // Therefore, the max number of stops is `self.points.len()+1`.
            //
            // We also need at least 16 values for lowp pipeline.
            try ctx.factors.ensureTotalCapacity(arena, @max(self.stops.len + 1, 16));
            try ctx.biases.ensureTotalCapacity(arena, @max(self.stops.len + 1, 16));
            try ctx.t_values.ensureTotalCapacity(arena, self.stops.len + 1);

            // Remove the dummy stops inserted by Gradient::new
            // because they are naturally handled by the search method.
            const range: [2]usize = if (self.stops.len > 2) blk: {
                const first: usize = if (!colorEq(self.stops[0].color, self.stops[1].color)) 0 else 1;
                const len = self.stops.len;
                const last: usize = if (!colorEq(self.stops[len - 2].color, self.stops[len - 1].color)) len - 1 else len - 2;
                break :blk .{ first, last };
            } else .{ 0, 1 };
            const first_stop = range[0];
            const last_stop = range[1];

            var t_l = self.stops[first_stop].position;
            var c_l = gradientColorFrom(cs.expandColor(self.stops[first_stop].color));

            try ctx.pushConstColor(arena, c_l);
            try ctx.t_values.append(arena, 0.0);

            // N.B. lastStop is the index of the last stop, not one after.
            for (first_stop..last_stop) |i| {
                const t_r = self.stops[i + 1].position;
                const c_r = gradientColorFrom(cs.expandColor(self.stops[i + 1].color));

                std.debug.assert(t_l <= t_r);

                if (t_l < t_r) {
                    // For each stop we calculate a bias B and a scale factor F, such that
                    // for any t between stops n and n+1, the color we want is B[n] + F[n]*t.
                    const f: pipeline.GradientColor = .{
                        .r = (c_r.r - c_l.r) / (t_r - t_l),
                        .g = (c_r.g - c_l.g) / (t_r - t_l),
                        .b = (c_r.b - c_l.b) / (t_r - t_l),
                        .a = (c_r.a - c_l.a) / (t_r - t_l),
                    };
                    try ctx.factors.append(arena, f);
                    try ctx.biases.append(arena, .{
                        .r = c_l.r - f.r * t_l,
                        .g = c_l.g - f.g * t_l,
                        .b = c_l.b - f.b * t_l,
                        .a = c_l.a - f.a * t_l,
                    });
                    try ctx.t_values.append(arena, scalar.normalizedClamped(t_l));
                }

                t_l = t_r;
                c_l = c_r;
            }

            try ctx.pushConstColor(arena, c_l);
            try ctx.t_values.append(arena, scalar.normalizedClamped(t_l));

            ctx.len = ctx.factors.items.len;

            // All lists must have the same length.
            std.debug.assert(ctx.factors.items.len == ctx.t_values.items.len);
            std.debug.assert(ctx.biases.items.len == ctx.t_values.items.len);

            // Will with zeros until we have enough data to fit into F32x16.
            while (ctx.factors.items.len < 16) {
                try ctx.factors.append(arena, .{ .r = 0.0, .g = 0.0, .b = 0.0, .a = 0.0 });
                try ctx.biases.append(arena, .{ .r = 0.0, .g = 0.0, .b = 0.0, .a = 0.0 });
            }

            p.push(.gradient);
            p.ctx.gradient = ctx;
        }

        if (!self.colors_are_opaque) {
            p.push(.premultiply);
        }

        push_stages_post.run(p);

        return true;
    }

    /// Multiplies every stop's alpha by `opacity`.
    pub fn applyOpacity(self: *Gradient, opacity: f32) void {
        for (self.stops) |*stop| {
            stop.color.applyOpacity(opacity);
        }

        var all_opaque = true;
        for (self.stops) |p| {
            if (!p.color.isOpaque()) all_opaque = false;
        }
        self.colors_are_opaque = all_opaque;
    }
};

/// `From<Color> for GradientColor`.
pub fn gradientColorFrom(c: Color) pipeline.GradientColor {
    return pipeline.GradientColor.fromColor(c);
}

/// Derived `PartialEq` on `Color`.
fn colorEq(a: Color, b: Color) bool {
    return a.r == b.r and a.g == b.g and a.b == b.b and a.a == b.a;
}

/// `Scalar::is_nearly_equal`.
pub fn isNearlyEqual(a: f32, b: f32) bool {
    return @abs(a - b) <= scalar_nearly_zero;
}

/// `Scalar::is_nearly_equal_within_tolerance`.
pub fn isNearlyEqualWithin(a: f32, b: f32, tolerance: f32) bool {
    return @abs(a - b) <= tolerance;
}

/// `Scalar::is_nearly_zero`.
pub fn isNearlyZero(a: f32) bool {
    return @abs(a) <= scalar_nearly_zero;
}

/// `Scalar::is_nearly_zero_within_tolerance`.
pub fn isNearlyZeroWithin(a: f32, tolerance: f32) bool {
    return @abs(a) <= tolerance;
}

const scalar_nearly_zero: f32 = tsp.SCALAR_NEARLY_ZERO;

/// `Point - Point`.
pub fn pointSub(a: Point, b: Point) Point {
    return .{ .x = a.x - b.x, .y = a.y - b.y };
}

/// `Point::length`.
pub fn pointLength(p: Point) f32 {
    const mag2 = p.x * p.x + p.y * p.y;
    if (std.math.isFinite(mag2)) {
        return @sqrt(mag2);
    } else {
        const xx: f64 = @floatCast(p.x);
        const yy: f64 = @floatCast(p.y);
        return @floatCast(@sqrt(xx * xx + yy * yy));
    }
}

test "gradient stops are bracketed by 0 and 1" {
    const testing = std.testing;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const stops = [_]GradientStop{
        GradientStop.init(0.3, Color.BLACK),
        GradientStop.init(0.7, Color.WHITE),
    };
    const g = try Gradient.init(arena, &stops, .pad, Transform.identity, Transform.identity);
    try testing.expectEqual(@as(usize, 4), g.stops.len);
    try testing.expectEqual(@as(f32, 0.0), g.stops[0].position);
    try testing.expectEqual(@as(f32, 1.0), g.stops[3].position);
}
