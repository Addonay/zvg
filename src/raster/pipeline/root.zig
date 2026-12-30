//! A raster pipeline implementation. Port of tiny-skia/src/pipeline/mod.rs.
//!
//! A pipeline is a list of stage functions. Each stage calls the next one.
//! If every stage has a lowp version, the u16 lowp pipeline is used;
//! otherwise the f32 highp pipeline is used. The choice must match Rust exactly,
//! because the two round differently.

const std = @import("std");
const Allocator = std.mem.Allocator;

const color = @import("../color.zig");
const Color = color.Color;
const PremultipliedColor = color.PremultipliedColor;
const PremultipliedColorU8 = color.PremultipliedColorU8;
const shaders = @import("../shaders/root.zig");
const SpreadMode = shaders.SpreadMode;
const pixmap_mod = @import("../pixmap.zig");
const PixmapRef = pixmap_mod.PixmapRef;
const SubPixmapMut = pixmap_mod.SubPixmapMut;
const geom = @import("../geom.zig");
const ScreenIntRect = geom.ScreenIntRect;
const Transform = @import("../../path/root.zig").Transform;

pub const highp = @import("highp.zig");
pub const lowp = @import("lowp.zig");
pub const RasterPipelineBlitter = @import("blitter.zig").RasterPipelineBlitter;

pub const MAX_STAGES: usize = 32; // More than enough.

/// A fixed-capacity list, like Rust's `ArrayVec`. Pushing past `n` is a bug and panics.
pub fn Fixed(comptime T: type, comptime n: usize) type {
    return struct {
        buf: [n]T = undefined,
        len: usize = 0,

        pub fn push(self: *@This(), item: T) void {
            self.buf[self.len] = item;
            self.len += 1;
        }

        pub fn slice(self: *const @This()) []const T {
            return self.buf[0..self.len];
        }
    };
}

/// Stage order is the index into the `STAGES` tables. Keep it as in Rust.
pub const Stage = enum(u8) {
    move_source_to_destination = 0,
    move_destination_to_source,
    clamp_0,
    clamp_a,
    premultiply,
    uniform_color,
    seed_shader,
    load_destination,
    store,
    load_destination_u8,
    store_u8,
    gather,
    load_mask_u8,
    mask_u8,
    scale_u8,
    lerp_u8,
    scale_1_float,
    lerp_1_float,
    destination_atop,
    destination_in,
    destination_out,
    destination_over,
    source_atop,
    source_in,
    source_out,
    source_over,
    clear,
    modulate,
    multiply,
    plus,
    screen,
    xor,
    color_burn,
    color_dodge,
    darken,
    difference,
    exclusion,
    hard_light,
    lighten,
    overlay,
    soft_light,
    hue,
    saturation,
    color,
    luminosity,
    source_over_rgba,
    transform,
    reflect,
    repeat,
    bilinear,
    bicubic,
    pad_x1,
    reflect_x1,
    repeat_x1,
    gradient,
    evenly_spaced_2_stop_gradient,
    xy_to_unit_angle,
    xy_to_radius,
    xy_to_2pt_conical_focal_on_circle,
    xy_to_2pt_conical_well_behaved,
    xy_to_2pt_conical_smaller,
    xy_to_2pt_conical_greater,
    xy_to_2pt_conical_strip,
    mask_2pt_conical_nan,
    mask_2pt_conical_degenerates,
    apply_vector_mask,
    alter_2pt_conical_compensate_focal,
    alter_2pt_conical_unswap,
    negate_x,
    apply_concentric_scale_bias,
    gamma_expand_2,
    gamma_expand_destination_2,
    gamma_compress_2,
    gamma_expand_22,
    gamma_expand_destination_22,
    gamma_compress_22,
    gamma_expand_srgb,
    gamma_expand_destination_srgb,
    gamma_compress_srgb,
};

pub const STAGES_COUNT: usize = @backingInt(Stage.gamma_compress_srgb) + 1;

/// Gathers `index` pixels, the way `PixmapRef::gather` does in Rust.
/// Indices come from the clamped sampler, so they are in range.
pub fn gather(pixmap: PixmapRef, index: @Vector(8, u32)) [highp.STAGE_WIDTH]PremultipliedColorU8 {
    const pixels = pixmap.pixels();
    var out: [highp.STAGE_WIDTH]PremultipliedColorU8 = undefined;
    const ia: [highp.STAGE_WIDTH]u32 = index;
    for (0..highp.STAGE_WIDTH) |i| {
        out[i] = pixels[ia[i]];
    }
    return out;
}

/// `SubPixmapMut::offset`.
pub fn subOffset(pm: *const SubPixmapMut, dx: usize, dy: usize) usize {
    return pm.real_width * dy + dx;
}

/// `SubPixmapMut::slice_at_xy`: the pixels from (dx, dy) to the end of the buffer.
pub fn sliceAtXy(pm: *SubPixmapMut, dx: usize, dy: usize) []PremultipliedColorU8 {
    const offset = subOffset(pm, dx, dy);
    return pm.pixelsMut()[offset..];
}

/// `SubPixmapMut::slice_mask_at_xy`: the raw bytes from (dx, dy) to the end.
pub fn sliceMaskAtXy(pm: *SubPixmapMut, dx: usize, dy: usize) []u8 {
    const offset = subOffset(pm, dx, dy);
    return pm.data[offset..];
}

/// `SubPixmapMut::slice4_at_xy`: exactly `highp.STAGE_WIDTH` pixels at (dx, dy).
pub fn slice4AtXy(pm: *SubPixmapMut, dx: usize, dy: usize) *[highp.STAGE_WIDTH]PremultipliedColorU8 {
    const offset = subOffset(pm, dx, dy);
    return pm.pixelsMut()[offset..][0..highp.STAGE_WIDTH];
}

/// `SubPixmapMut::slice16_at_xy`: exactly `lowp.STAGE_WIDTH` pixels at (dx, dy).
pub fn slice16AtXy(pm: *SubPixmapMut, dx: usize, dy: usize) *[lowp.STAGE_WIDTH]PremultipliedColorU8 {
    const offset = subOffset(pm, dx, dy);
    return pm.pixelsMut()[offset..][0..lowp.STAGE_WIDTH];
}

/// `SubPixmapMut::slice16_mask_at_xy`: exactly `lowp.STAGE_WIDTH` mask bytes at (dx, dy).
pub fn slice16MaskAtXy(pm: *SubPixmapMut, dx: usize, dy: usize) *[lowp.STAGE_WIDTH]u8 {
    const offset = subOffset(pm, dx, dy);
    return pm.data[offset..][0..lowp.STAGE_WIDTH];
}

/// Anti-aliasing mask data for the current span. Port of `AAMaskCtx`.
pub const AAMaskCtx = struct {
    pixels: [2]u8 = .{ 0, 0 },
    stride: u32 = 0, // can be zero
    shift: usize = 0, // mask offset/position in pixmap coordinates

    pub fn copyAtXy(self: AAMaskCtx, dx: usize, dy: usize, tail: usize) [2]u8 {
        // Wrapping, like a release build of the Rust code.
        const offset = (@as(usize, self.stride) * dy + dx) -% self.shift;
        // We have only 3 variants, so unroll them.
        if (offset == 0 and tail == 1) return .{ self.pixels[0], 0 };
        if (offset == 0 and tail == 2) return .{ self.pixels[0], self.pixels[1] };
        if (offset == 1 and tail == 1) return .{ self.pixels[1], 0 };
        return .{ 0, 0 }; // unreachable
    }
};

/// A coverage mask for the whole pixmap. Port of `MaskCtx`.
pub const MaskCtx = struct {
    data: []const u8 = &.{},
    real_width: u32 = 0,

    pub fn offset(self: MaskCtx, dx: usize, dy: usize) usize {
        return @as(usize, self.real_width) * dy + dx;
    }
};

pub const SamplerCtx = struct {
    spread_mode: SpreadMode = .pad,
    inv_width: f32 = 0,
    inv_height: f32 = 0,
};

pub const UniformColorCtx = struct {
    r: f32 = 0,
    g: f32 = 0,
    b: f32 = 0,
    a: f32 = 0,
    rgba: [4]u16 = .{ 0, 0, 0, 0 }, // [0,255] in a 16-bit lane.
};

/// A gradient color is an unpremultiplied RGBA not in a 0..1 range.
/// It basically can have any float value.
pub const GradientColor = struct {
    r: f32 = 0,
    g: f32 = 0,
    b: f32 = 0,
    a: f32 = 0,

    pub fn init(r: f32, g: f32, b: f32, a: f32) GradientColor {
        return .{ .r = r, .g = g, .b = b, .a = a };
    }

    /// `From<Color>`.
    pub fn fromColor(c: Color) GradientColor {
        return .{ .r = c.r, .g = c.g, .b = c.b, .a = c.a };
    }
};

pub const EvenlySpaced2StopGradientCtx = struct {
    factor: GradientColor = .{},
    bias: GradientColor = .{},
};

pub const GradientCtx = struct {
    /// This value stores the actual colors count.
    /// `factors` and `biases` must store at least 16 values,
    /// since this is the length of a lowp pipeline stage.
    /// So any value past `len` is just zeros.
    len: usize = 0,
    factors: std.ArrayList(GradientColor) = .empty,
    biases: std.ArrayList(GradientColor) = .empty,
    t_values: std.ArrayList(f32) = .empty,

    pub fn pushConstColor(self: *GradientCtx, arena: Allocator, c: GradientColor) Allocator.Error!void {
        try self.factors.append(arena, GradientColor.init(0.0, 0.0, 0.0, 0.0));
        try self.biases.append(arena, c);
    }
};

pub const TwoPointConicalGradientCtx = struct {
    // This context is used only in highp, where we use Tx4.
    mask: @Vector(8, u32) = @splat(0),
    p0: f32 = 0,
    p1: f32 = 0,
};

pub const TileCtx = struct {
    scale: f32 = 0,
    inv_scale: f32 = 0, // cache of 1/scale
};

pub const Context = struct {
    current_coverage: f32 = 0,
    sampler: SamplerCtx = .{},
    uniform_color: UniformColorCtx = .{},
    evenly_spaced_2_stop_gradient: EvenlySpaced2StopGradientCtx = .{},
    gradient: GradientCtx = .{},
    two_point_conical_gradient: TwoPointConicalGradientCtx = .{},
    limit_x: TileCtx = .{},
    limit_y: TileCtx = .{},
    transform: Transform = .identity,
};

pub const RasterPipelineBuilder = struct {
    stages: Fixed(Stage, MAX_STAGES) = .{},
    force_hq_pipeline: bool = false,
    ctx: Context = .{},

    pub fn init() RasterPipelineBuilder {
        return .{};
    }

    pub fn setForceHqPipeline(self: *RasterPipelineBuilder, hq: bool) void {
        self.force_hq_pipeline = hq;
    }

    pub fn push(self: *RasterPipelineBuilder, stage: Stage) void {
        self.stages.push(stage);
    }

    pub fn pushTransform(self: *RasterPipelineBuilder, ts: Transform) void {
        if (ts.isFinite() and !ts.isIdentity()) {
            self.stages.push(.transform);
            self.ctx.transform = ts;
        }
    }

    pub fn pushUniformColor(self: *RasterPipelineBuilder, c: PremultipliedColor) void {
        const r = c.r;
        const g = c.g;
        const b = c.b;
        const a = c.a;
        const rgba = [4]u16{
            std.math.lossyCast(u16, r * 255.0 + 0.5),
            std.math.lossyCast(u16, g * 255.0 + 0.5),
            std.math.lossyCast(u16, b * 255.0 + 0.5),
            std.math.lossyCast(u16, a * 255.0 + 0.5),
        };

        const ctx: UniformColorCtx = .{ .r = r, .g = g, .b = b, .a = a, .rgba = rgba };

        self.stages.push(.uniform_color);
        self.ctx.uniform_color = ctx;
    }

    pub fn compile(self: RasterPipelineBuilder) RasterPipeline {
        if (self.stages.len == 0) {
            return .{
                .kind = .{ .high = .{ .functions = .{}, .tail_functions = .{} } },
                .ctx = .{},
            };
        }

        var is_lowp_compatible = true;
        for (self.stages.slice()) |stage| {
            if (lowp.STAGES[@backingInt(stage)] == null) {
                is_lowp_compatible = false;
            }
        }

        if (self.force_hq_pipeline or !is_lowp_compatible) {
            var functions: Fixed(highp.StageFn, MAX_STAGES) = .{};
            for (self.stages.slice()) |stage| {
                functions.push(highp.STAGES[@backingInt(stage)]);
            }
            functions.push(highp.justReturn);

            // I wasn't able to reproduce Skia's load_8888_/store_8888_ performance.
            // In Rust, any branching in load/store code drastically affects the performance.
            // So instead, we use two "programs": one for "full stages" and one for "tail stages".
            // The only difference is the load/store functions.
            var tail_functions = functions;
            const load_dst: highp.StageFn = highp.loadDst;
            const store: highp.StageFn = highp.store;
            const load_dst_u8: highp.StageFn = highp.loadDstU8;
            const store_u8: highp.StageFn = highp.storeU8;
            const source_over_rgba: highp.StageFn = highp.sourceOverRgba;
            for (tail_functions.buf[0..tail_functions.len]) |*fun| {
                if (fun.* == load_dst) {
                    fun.* = highp.loadDstTail;
                } else if (fun.* == store) {
                    fun.* = highp.storeTail;
                } else if (fun.* == load_dst_u8) {
                    fun.* = highp.loadDstU8Tail;
                } else if (fun.* == store_u8) {
                    fun.* = highp.storeU8Tail;
                } else if (fun.* == source_over_rgba) {
                    // SourceOverRgba calls load/store manually, without the pipeline,
                    // therefore we have to switch it too.
                    fun.* = highp.sourceOverRgbaTail;
                }
            }

            return .{
                .kind = .{ .high = .{ .functions = functions, .tail_functions = tail_functions } },
                .ctx = self.ctx,
            };
        } else {
            var functions: Fixed(lowp.StageFn, MAX_STAGES) = .{};
            for (self.stages.slice()) |stage| {
                functions.push(lowp.STAGES[@backingInt(stage)].?);
            }
            functions.push(lowp.justReturn);

            // See above.
            var tail_functions = functions;
            const load_dst: lowp.StageFn = lowp.loadDst;
            const store: lowp.StageFn = lowp.store;
            const load_dst_u8: lowp.StageFn = lowp.loadDstU8;
            const store_u8: lowp.StageFn = lowp.storeU8;
            const source_over_rgba: lowp.StageFn = lowp.sourceOverRgba;
            for (tail_functions.buf[0..tail_functions.len]) |*fun| {
                if (fun.* == load_dst) {
                    fun.* = lowp.loadDstTail;
                } else if (fun.* == store) {
                    fun.* = lowp.storeTail;
                } else if (fun.* == load_dst_u8) {
                    fun.* = lowp.loadDstU8Tail;
                } else if (fun.* == store_u8) {
                    fun.* = lowp.storeU8Tail;
                } else if (fun.* == source_over_rgba) {
                    fun.* = lowp.sourceOverRgbaTail;
                }
            }

            return .{
                .kind = .{ .low = .{ .functions = functions, .tail_functions = tail_functions } },
                .ctx = self.ctx,
            };
        }
    }
};

pub const RasterPipelineKind = union(enum) {
    high: struct {
        functions: Fixed(highp.StageFn, MAX_STAGES),
        tail_functions: Fixed(highp.StageFn, MAX_STAGES),
    },
    low: struct {
        functions: Fixed(lowp.StageFn, MAX_STAGES),
        tail_functions: Fixed(lowp.StageFn, MAX_STAGES),
    },
};

pub const RasterPipeline = struct {
    kind: RasterPipelineKind,
    ctx: Context,

    pub fn run(
        self: *RasterPipeline,
        rect: ScreenIntRect,
        aa_mask_ctx: AAMaskCtx,
        mask_ctx: MaskCtx,
        pixmap_src: PixmapRef,
        pixmap_dst: *SubPixmapMut,
    ) void {
        switch (self.kind) {
            .high => |*k| {
                highp.start(
                    k.functions.slice(),
                    k.tail_functions.slice(),
                    rect,
                    aa_mask_ctx,
                    mask_ctx,
                    &self.ctx,
                    pixmap_src,
                    pixmap_dst,
                );
            },
            .low => |*k| {
                // lowp doesn't support pattern, so no `pixmap_src` for it.
                lowp.start(
                    k.functions.slice(),
                    k.tail_functions.slice(),
                    rect,
                    aa_mask_ctx,
                    mask_ctx,
                    &self.ctx,
                    pixmap_dst,
                );
            },
        }
    }
};

// Port of the `blend_tests` module in tiny-skia/src/pipeline/mod.rs.
//
// Skia has two kinds of a raster pipeline: high and low precision.
// "High" uses f32 and "low" uses u16.
// And for basic operations we don't need f32 and u16 simply faster.
// But those modes are not identical. They can produce slightly different results
// due rounding.

const testing = std.testing;
const BlendMode = @import("../blend_mode.zig").BlendMode;

fn checkBlend(is_highp: bool, mode: BlendMode, expected: [4]u8) !void {
    var pixmap = (try pixmap_mod.Pixmap.init(testing.allocator, 1, 1)).?;
    defer pixmap.deinit(testing.allocator);
    pixmap.fill(color.Color.fromRgba8(50, 127, 150, 200));

    const pixmap_src = PixmapRef.fromBytes(&.{ 0, 0, 0, 0 }, 1, 1).?;

    var p = RasterPipelineBuilder.init();
    p.setForceHqPipeline(is_highp);
    p.pushUniformColor(color.Color.fromRgba8(220, 140, 75, 180).premultiply());
    p.push(.load_destination);
    p.push(mode.toStage().?);
    p.push(.store);
    var rp = p.compile();
    const rect = ScreenIntRect.fromXywhSafe(0, 0, 1, 1);
    var m = pixmap.asMut();
    var sub = m.asSubpixmap();
    rp.run(rect, .{}, .{}, pixmap_src, &sub);

    const got = pixmap.pixel(0, 0).?;
    const want = PremultipliedColorU8.fromRgba(expected[0], expected[1], expected[2], expected[3]).?;
    try testing.expectEqual(want, got);
}

fn testBlendLowp(mode: BlendMode, expected: [4]u8) !void {
    try checkBlend(false, mode, expected);
}

fn testBlendHighp(mode: BlendMode, expected: [4]u8) !void {
    try checkBlend(true, mode, expected);
}

test "clear lowp" {
    try testBlendLowp(.clear, .{ 0, 0, 0, 0 });
}
// Source is a no-op
test "destination lowp" {
    try testBlendLowp(.destination, .{ 39, 100, 118, 200 });
}
test "source over lowp" {
    try testBlendLowp(.source_over, .{ 167, 129, 88, 239 });
}
test "destination over lowp" {
    try testBlendLowp(.destination_over, .{ 73, 122, 130, 239 });
}
test "source in lowp" {
    try testBlendLowp(.source_in, .{ 122, 78, 42, 141 });
}
test "destination in lowp" {
    try testBlendLowp(.destination_in, .{ 28, 71, 83, 141 });
}
test "source out lowp" {
    try testBlendLowp(.source_out, .{ 34, 22, 12, 39 });
}
test "destination out lowp" {
    try testBlendLowp(.destination_out, .{ 12, 30, 35, 59 });
}
test "source atop lowp" {
    try testBlendLowp(.source_atop, .{ 133, 107, 76, 200 });
}
test "destination atop lowp" {
    try testBlendLowp(.destination_atop, .{ 61, 92, 95, 180 });
}
test "xor lowp" {
    try testBlendLowp(.xor, .{ 45, 51, 46, 98 });
}
test "plus lowp" {
    try testBlendLowp(.plus, .{ 194, 199, 171, 255 });
}
test "modulate lowp" {
    try testBlendLowp(.modulate, .{ 24, 39, 25, 141 });
}
test "screen lowp" {
    try testBlendLowp(.screen, .{ 170, 160, 146, 239 });
}
test "overlay lowp" {
    try testBlendLowp(.overlay, .{ 92, 128, 106, 239 });
}
test "darken lowp" {
    try testBlendLowp(.darken, .{ 72, 121, 88, 239 });
}
test "lighten lowp" {
    try testBlendLowp(.lighten, .{ 166, 128, 129, 239 });
}
// ColorDodge in not available for lowp.
// ColorBurn in not available for lowp.
test "hard light lowp" {
    try testBlendLowp(.hard_light, .{ 154, 128, 95, 239 });
}
// SoftLight in not available for lowp.
test "difference lowp" {
    try testBlendLowp(.difference, .{ 138, 57, 87, 239 });
}
test "exclusion lowp" {
    try testBlendLowp(.exclusion, .{ 146, 121, 121, 239 });
}
test "multiply lowp" {
    try testBlendLowp(.multiply, .{ 69, 90, 71, 238 });
}
// Hue, Saturation, Color, Luminosity are not available for lowp.

test "clear highp" {
    try testBlendHighp(.clear, .{ 0, 0, 0, 0 });
}
// Source is a no-op
test "destination highp" {
    try testBlendHighp(.destination, .{ 39, 100, 118, 200 });
}
test "source over highp" {
    try testBlendHighp(.source_over, .{ 167, 128, 88, 239 });
}
test "destination over highp" {
    try testBlendHighp(.destination_over, .{ 72, 121, 129, 239 });
}
test "source in highp" {
    try testBlendHighp(.source_in, .{ 122, 78, 42, 141 });
}
test "destination in highp" {
    try testBlendHighp(.destination_in, .{ 28, 71, 83, 141 });
}
test "source out highp" {
    try testBlendHighp(.source_out, .{ 33, 21, 11, 39 });
}
test "destination out highp" {
    try testBlendHighp(.destination_out, .{ 11, 29, 35, 59 });
}
test "source atop highp" {
    try testBlendHighp(.source_atop, .{ 133, 107, 76, 200 });
}
test "destination atop highp" {
    try testBlendHighp(.destination_atop, .{ 61, 92, 95, 180 });
}
test "xor highp" {
    try testBlendHighp(.xor, .{ 45, 51, 46, 98 });
}
test "plus highp" {
    try testBlendHighp(.plus, .{ 194, 199, 171, 255 });
}
test "modulate highp" {
    try testBlendHighp(.modulate, .{ 24, 39, 24, 141 });
}
test "screen highp" {
    try testBlendHighp(.screen, .{ 171, 160, 146, 239 });
}
test "overlay highp" {
    try testBlendHighp(.overlay, .{ 92, 128, 106, 239 });
}
test "darken highp" {
    try testBlendHighp(.darken, .{ 72, 121, 88, 239 });
}
test "lighten highp" {
    try testBlendHighp(.lighten, .{ 167, 128, 129, 239 });
}
test "color dodge highp" {
    try testBlendHighp(.color_dodge, .{ 186, 192, 164, 239 });
}
test "color burn highp" {
    try testBlendHighp(.color_burn, .{ 54, 63, 46, 239 });
}
test "hard light highp" {
    try testBlendHighp(.hard_light, .{ 155, 128, 95, 239 });
}
test "soft light highp" {
    try testBlendHighp(.soft_light, .{ 98, 124, 115, 239 });
}
test "difference highp" {
    try testBlendHighp(.difference, .{ 139, 58, 88, 239 });
}
test "exclusion highp" {
    try testBlendHighp(.exclusion, .{ 147, 121, 122, 239 });
}
test "multiply highp" {
    try testBlendHighp(.multiply, .{ 69, 89, 71, 239 });
}
test "hue highp" {
    try testBlendHighp(.hue, .{ 128, 103, 74, 239 });
}
test "saturation highp" {
    try testBlendHighp(.saturation, .{ 59, 126, 140, 239 });
}
test "color highp" {
    try testBlendHighp(.color, .{ 139, 100, 60, 239 });
}
test "luminosity highp" {
    try testBlendHighp(.luminosity, .{ 100, 149, 157, 239 });
}

test "overlay and hard light lowp no debug overflow" {
    const cases = [_]struct { src: color.Color, dst: color.Color, expected: PremultipliedColorU8 }{
        // `2 * s * d` overflows u16 in the discarded branch.
        .{
            .src = color.Color.fromRgba8(255, 255, 255, 255),
            .dst = color.Color.fromRgba8(255, 255, 255, 255),
            .expected = PremultipliedColorU8.fromRgba(255, 255, 255, 255).?,
        },
        // `2 * (sa - s) * (da - d)` overflows u16 in the discarded branch.
        .{
            .src = color.Color.fromRgba8(0, 0, 0, 255),
            .dst = color.Color.fromRgba8(0, 0, 0, 255),
            .expected = PremultipliedColorU8.fromRgba(0, 0, 0, 255).?,
        },
        // `sa * da - 2 * (sa - s) * (da - d)` underflows u16 in the discarded branch.
        .{
            .src = color.Color.fromRgba8(0, 0, 0, 180),
            .dst = color.Color.fromRgba8(0, 0, 0, 180),
            .expected = PremultipliedColorU8.fromRgba(0, 0, 0, 233).?,
        },
    };

    for ([_]BlendMode{ .overlay, .hard_light }) |mode| {
        for (cases) |case| {
            var pixmap = (try pixmap_mod.Pixmap.init(testing.allocator, 1, 1)).?;
            defer pixmap.deinit(testing.allocator);
            pixmap.fill(case.dst);

            const pixmap_src = PixmapRef.fromBytes(&.{ 0, 0, 0, 0 }, 1, 1).?;
            var p = RasterPipelineBuilder.init();
            p.setForceHqPipeline(false);
            p.pushUniformColor(case.src.premultiply());
            p.push(.load_destination);
            p.push(mode.toStage().?);
            p.push(.store);
            var rp = p.compile();
            const rect = ScreenIntRect.fromXywhSafe(0, 0, 1, 1);
            var m = pixmap.asMut();
            var sub = m.asSubpixmap();
            rp.run(rect, .{}, .{}, pixmap_src, &sub);

            try testing.expectEqual(case.expected, pixmap.pixel(0, 0).?);
        }
    }
}
