//! A high precision raster pipeline implementation. Port of tiny-skia/src/pipeline/highp.rs.
//!
//! Unlike lowp, this one implements all stages. It works on 8 pixels at a time in f32.
//!
//! The `wide` helpers below follow the x86-64 SSE2 build of tiny-skia (no SSE4.1, no AVX):
//! `max`/`min` return the second operand when the first is not greater/smaller, `round`
//! is the SSE2 magic-number emulation, `round_int` and `trunc_int` give the "integer
//! indefinite" value for NaN and out-of-range input, and `recip_fast` is an exact division.

const std = @import("std");

const root = @import("root.zig");
const color_mod = @import("../color.zig");
const PremultipliedColorU8 = color_mod.PremultipliedColorU8;
const shaders = @import("../shaders/root.zig");
const SpreadMode = shaders.SpreadMode;
const pixmap_mod = @import("../pixmap.zig");
const PixmapRef = pixmap_mod.PixmapRef;
const SubPixmapMut = pixmap_mod.SubPixmapMut;
const geom = @import("../geom.zig");
const ScreenIntRect = geom.ScreenIntRect;

pub const STAGE_WIDTH: usize = 8;

pub const f32x8 = @Vector(8, f32);
pub const i32x8 = @Vector(8, i32);
pub const u32x8 = @Vector(8, u32);

pub const StageFn = *const fn (p: *Pipeline) void;

pub const Pipeline = struct {
    index: usize,
    functions: []const StageFn,
    pixmap_src: PixmapRef,
    pixmap_dst: *SubPixmapMut,
    ctx: *root.Context,
    mask_ctx: root.MaskCtx,
    aa_mask_ctx: root.AAMaskCtx,
    r: f32x8,
    g: f32x8,
    b: f32x8,
    a: f32x8,
    dr: f32x8,
    dg: f32x8,
    db: f32x8,
    da: f32x8,
    tail: usize,
    dx: usize,
    dy: usize,

    fn nextStage(self: *Pipeline) void {
        const next = self.functions[self.index];
        self.index += 1;
        next(self);
    }
};

// Must be in the same order as root.Stage.
pub const STAGES: [root.STAGES_COUNT]StageFn = .{
    moveSourceToDestination,
    moveDestinationToSource,
    clamp0,
    clampA,
    premultiply,
    uniformColor,
    seedShader,
    loadDst,
    store,
    loadDstU8,
    storeU8,
    gather,
    loadMaskU8,
    maskU8,
    scaleU8,
    lerpU8,
    scale1Float,
    lerp1Float,
    destinationAtop,
    destinationIn,
    destinationOut,
    destinationOver,
    sourceAtop,
    sourceIn,
    sourceOut,
    sourceOver,
    clear,
    modulate,
    multiply,
    plus,
    screen,
    xor,
    colorBurn,
    colorDodge,
    darken,
    difference,
    exclusion,
    hardLight,
    lighten,
    overlay,
    softLight,
    hue,
    saturation,
    color,
    luminosity,
    sourceOverRgba,
    transform,
    reflect,
    repeat,
    bilinear,
    bicubic,
    padX1,
    reflectX1,
    repeatX1,
    gradient,
    evenlySpaced2StopGradient,
    xyToUnitAngle,
    xyToRadius,
    xyTo2ptConicalFocalOnCircle,
    xyTo2ptConicalWellBehaved,
    xyTo2ptConicalSmaller,
    xyTo2ptConicalGreater,
    xyTo2ptConicalStrip,
    mask2ptConicalNan,
    mask2ptConicalDegenerates,
    applyVectorMask,
    alter2ptConicalCompensateFocal,
    alter2ptConicalUnswap,
    negateX,
    applyConcentricScaleBias,
    gammaExpand2,
    gammaExpandDst2,
    gammaCompress2,
    gammaExpand22,
    gammaExpandDst22,
    gammaCompress22,
    gammaExpandSrgb,
    gammaExpandDstSrgb,
    gammaCompressSrgb,
};

// ---------------------------------------------------------------------------
// wide helpers (x86-64 SSE2 behaviour). They work on any f32 vector.
// ---------------------------------------------------------------------------

/// `_mm_max_ps(a, b)`: `a > b ? a : b`. A NaN in `a` gives `b`.
pub fn vmax(a: anytype, b: @TypeOf(a)) @TypeOf(a) {
    return @select(f32, a > b, a, b);
}

/// `_mm_min_ps(a, b)`: `a < b ? a : b`. A NaN in `a` gives `b`.
pub fn vmin(a: anytype, b: @TypeOf(a)) @TypeOf(a) {
    return @select(f32, a < b, a, b);
}

/// `blend(mask, t, f)`: `t` where the mask is set, else `f`.
pub fn blendV(mask: anytype, t: anytype, f: anytype) @TypeOf(t) {
    return @select(std.meta.Child(@TypeOf(t)), mask, t, f);
}

/// `f32x8::abs`: clears the sign bit.
pub fn absV(x: anytype) @TypeOf(x) {
    const T = @TypeOf(x);
    const U = @Vector(@typeInfo(T).vector.len, u32);
    const mask: U = @splat(0x7fffffff);
    return @bitCast(@as(U, @bitCast(x)) & mask);
}

/// `cvttps`: truncate toward zero. Out of range and NaN give the integer indefinite value.
fn truncLane(v: f32) i32 {
    if (v > -2147483649.0 and v < 2147483648.0) return @intFromFloat(v);
    return std.math.minInt(i32);
}

/// `_mm_cvttps_epi32`.
pub fn truncInt(x: anytype) @Vector(@typeInfo(@TypeOf(x)).vector.len, i32) {
    const n = @typeInfo(@TypeOf(x)).vector.len;
    var out: @Vector(n, i32) = undefined;
    inline for (0..n) |i| out[i] = truncLane(x[i]);
    return out;
}

/// The SSE2 `f32x4::round()` fallback: nearest, ties to even, using the 2^23 trick.
/// Values with |x| >= 2^23 are returned as they are, and NaN too.
pub fn roundLane(v: f32) f32 {
    const to_int: f32 = 8388608.0; // 1 / f32::EPSILON
    const u: u32 = @bitCast(v);
    const e: i32 = @intCast((u >> 23) & 0xff);
    const no_op_magic: i32 = 0x7f + 23;
    const zero_magic: i32 = 0x7f - 1;
    const neg_bit = @as(i32, @bitCast(u)) < 0;
    const x: f32 = if (neg_bit) -v else v;
    var y: f32 = x + to_int - to_int - x;
    y = if (y > 0.5) (y + x) - -1.0 else if (y < -0.5) (y + x) + 1.0 else y + x;
    y = if (neg_bit) -y else y;
    if (e >= no_op_magic) return v;
    if (e < zero_magic) return v * 0.0;
    return y;
}

/// `f32x8::round()` (no SSE4.1).
pub fn roundV(x: anytype) @TypeOf(x) {
    const n = @typeInfo(@TypeOf(x)).vector.len;
    var out = x;
    inline for (0..n) |i| out[i] = roundLane(x[i]);
    return out;
}

fn roundIntLane(v: f32) i32 {
    if (v > -2147483649.0 and v < 2147483648.0) return @intFromFloat(roundLane(v));
    return std.math.minInt(i32);
}

/// `round_int()`: `_mm_cvtps_epi32`, nearest ties-to-even.
pub fn roundIntV(x: anytype) @Vector(@typeInfo(@TypeOf(x)).vector.len, i32) {
    const n = @typeInfo(@TypeOf(x)).vector.len;
    var out: @Vector(n, i32) = undefined;
    inline for (0..n) |i| out[i] = roundIntLane(x[i]);
    return out;
}

/// `floor()` as the SSE2 build does it: truncate, then subtract 1 if that went up.
pub fn floorV(x: anytype) @TypeOf(x) {
    const T = @TypeOf(x);
    const rt: T = @floatFromInt(truncInt(x));
    return rt - blendV(rt > x, @as(T, @splat(1.0)), @as(T, @splat(0.0)));
}

/// `normalize()`: clamp to [0, 1].
pub fn normalizeV(x: anytype) @TypeOf(x) {
    const T = @TypeOf(x);
    return vmin(vmax(x, @as(T, @splat(0.0))), @as(T, @splat(1.0)));
}

/// `recip_fast()`. The SSE2 build uses `_mm_rcp_ps`, but the Rust fallback is an exact
/// division, and that is what we use.
pub fn recipFastV(x: anytype) @TypeOf(x) {
    const T = @TypeOf(x);
    return @as(T, @splat(1.0)) / x;
}

/// `powf(exp)`: the approximation from `wide`, with the same constants and order.
pub fn powfV(x: f32x8, exp: f32) f32x8 {
    // We assume sign(x) is positive so we can use vectorized i32->f32 conversions.
    const bits: i32x8 = @bitCast(x);
    const e: f32x8 = @as(f32x8, @floatFromInt(bits)) * @as(f32x8, @splat(@as(f32, 1.0) / @as(f32, 8388608.0)));
    const mant: u32x8 = @bitCast(x);
    const m: f32x8 = @bitCast((mant & @as(u32x8, @splat(0x007fffff))) | @as(u32x8, @splat(0x3f000000)));

    const log2_x = e - @as(f32x8, @splat(124.225514990)) - @as(f32x8, @splat(1.498030302)) * m -
        @as(f32x8, @splat(1.725879990)) / (@as(f32x8, @splat(0.3520887068)) + m);

    const xe = log2_x * @as(f32x8, @splat(exp));

    const f = xe - floorV(xe);

    var a = xe + @as(f32x8, @splat(121.274057500));
    a = a - f * @as(f32x8, @splat(1.490129070));
    a = a + @as(f32x8, @splat(27.728023300)) / (@as(f32x8, @splat(4.84252568)) - f);
    a = a * @as(f32x8, @splat(8388608.0));

    const inf_bits: f32x8 = @splat(@as(f32, @floatFromInt(@as(u32, 0x7f800000))));

    const xr: f32x8 = @bitCast(roundIntV(vmin(vmax(a, @as(f32x8, @splat(0.0))), inf_bits)));

    const skip = (x == @as(f32x8, @splat(0.0))) | (x == @as(f32x8, @splat(1.0)));
    return blendV(skip, x, xr);
}

// ---------------------------------------------------------------------------
// Pipeline helpers
// ---------------------------------------------------------------------------

fn inv(v: f32x8) f32x8 {
    return @as(f32x8, @splat(1.0)) - v;
}

fn two(v: f32x8) f32x8 {
    return v + v;
}

fn mad(f: f32x8, m: f32x8, a: f32x8) f32x8 {
    return f * m + a;
}

fn lerp(from: f32x8, to: f32x8, t: f32x8) f32x8 {
    return mad(to - from, t, from);
}

const zero: f32x8 = @splat(0.0);
const one: f32x8 = @splat(1.0);

const Rgba = struct {
    r: f32x8,
    g: f32x8,
    b: f32x8,
    a: f32x8,
};

fn ulpSub(v: f32) f32 {
    return @bitCast(@as(u32, @bitCast(v)) -% 1);
}

/// `gather_ix`: the clamped pixel index for each lane.
fn gatherIx(pixmap: PixmapRef, x_in: f32x8, y_in: f32x8) u32x8 {
    // Exclusive -> inclusive.
    const w = ulpSub(@as(f32, @floatFromInt(pixmap.size.width)));
    const h = ulpSub(@as(f32, @floatFromInt(pixmap.size.height)));
    const x = vmin(vmax(x_in, zero), @as(f32x8, @splat(w)));
    const y = vmin(vmax(y_in, zero), @as(f32x8, @splat(h)));

    const width_i: i32 = @bitCast(pixmap.size.width);
    const ix: i32x8 = truncInt(y) *% @as(i32x8, @splat(width_i)) +% truncInt(x);
    return @bitCast(ix);
}

/// Runs the pipeline over `rect`, 8 pixels at a time, then the tail.
pub fn start(
    functions: []const StageFn,
    functions_tail: []const StageFn,
    rect: ScreenIntRect,
    aa_mask_ctx: root.AAMaskCtx,
    mask_ctx: root.MaskCtx,
    ctx: *root.Context,
    pixmap_src: PixmapRef,
    pixmap_dst: *SubPixmapMut,
) void {
    var p: Pipeline = .{
        .index = 0,
        .functions = &.{},
        .pixmap_src = pixmap_src,
        .pixmap_dst = pixmap_dst,
        .mask_ctx = mask_ctx,
        .aa_mask_ctx = aa_mask_ctx,
        .ctx = ctx,
        .r = zero,
        .g = zero,
        .b = zero,
        .a = zero,
        .dr = zero,
        .dg = zero,
        .db = zero,
        .da = zero,
        .tail = 0,
        .dx = 0,
        .dy = 0,
    };

    var y: u32 = rect.y;
    while (y < rect.bottom()) : (y += 1) {
        var x: usize = rect.x;
        const end: usize = rect.right();

        p.functions = functions;
        while (x + STAGE_WIDTH <= end) {
            p.index = 0;
            p.dx = x;
            p.dy = y;
            p.tail = STAGE_WIDTH;
            p.nextStage();
            x += STAGE_WIDTH;
        }

        if (x != end) {
            p.index = 0;
            p.functions = functions_tail;
            p.dx = x;
            p.dy = y;
            p.tail = end - x;
            p.nextStage();
        }
    }
}

// ---------------------------------------------------------------------------
// Stages
// ---------------------------------------------------------------------------

fn moveSourceToDestination(p: *Pipeline) void {
    p.dr = p.r;
    p.dg = p.g;
    p.db = p.b;
    p.da = p.a;

    p.nextStage();
}

fn premultiply(p: *Pipeline) void {
    p.r *= p.a;
    p.g *= p.a;
    p.b *= p.a;

    p.nextStage();
}

fn moveDestinationToSource(p: *Pipeline) void {
    p.r = p.dr;
    p.g = p.dg;
    p.b = p.db;
    p.a = p.da;

    p.nextStage();
}

fn clamp0(p: *Pipeline) void {
    p.r = vmax(p.r, zero);
    p.g = vmax(p.g, zero);
    p.b = vmax(p.b, zero);
    p.a = vmax(p.a, zero);

    p.nextStage();
}

fn clampA(p: *Pipeline) void {
    p.r = vmin(p.r, one);
    p.g = vmin(p.g, one);
    p.b = vmin(p.b, one);
    p.a = vmin(p.a, one);

    p.nextStage();
}

fn uniformColor(p: *Pipeline) void {
    const ctx = &p.ctx.uniform_color;
    p.r = @splat(ctx.r);
    p.g = @splat(ctx.g);
    p.b = @splat(ctx.b);
    p.a = @splat(ctx.a);

    p.nextStage();
}

fn seedShader(p: *Pipeline) void {
    const iota: f32x8 = .{ 0.5, 1.5, 2.5, 3.5, 4.5, 5.5, 6.5, 7.5 };

    p.r = @as(f32x8, @splat(@as(f32, @floatFromInt(p.dx)))) + iota;
    p.g = @splat(@as(f32, @floatFromInt(p.dy)) + 0.5);
    p.b = one;
    p.a = zero;

    p.dr = zero;
    p.dg = zero;
    p.db = zero;
    p.da = zero;

    p.nextStage();
}

pub fn loadDst(p: *Pipeline) void {
    load8888(root.slice4AtXy(p.pixmap_dst, p.dx, p.dy), &p.dr, &p.dg, &p.db, &p.da);
    p.nextStage();
}

pub fn loadDstTail(p: *Pipeline) void {
    load8888Tail(p.tail, root.sliceAtXy(p.pixmap_dst, p.dx, p.dy), &p.dr, &p.dg, &p.db, &p.da);
    p.nextStage();
}

pub fn store(p: *Pipeline) void {
    store8888(p.r, p.g, p.b, p.a, root.slice4AtXy(p.pixmap_dst, p.dx, p.dy));
    p.nextStage();
}

pub fn storeTail(p: *Pipeline) void {
    store8888Tail(p.r, p.g, p.b, p.a, p.tail, root.sliceAtXy(p.pixmap_dst, p.dx, p.dy));
    p.nextStage();
}

// Currently, all mask/A8 pixmaps are handled by lowp.
pub fn loadDstU8(_: *Pipeline) void {
    // unreachable
}

pub fn loadDstU8Tail(_: *Pipeline) void {
    // unreachable
}

pub fn storeU8(_: *Pipeline) void {
    // unreachable
}

pub fn storeU8Tail(_: *Pipeline) void {
    // unreachable
}

fn gather(p: *Pipeline) void {
    const ix = gatherIx(p.pixmap_src, p.r, p.g);
    const px = root.gather(p.pixmap_src, ix);
    load8888(&px, &p.r, &p.g, &p.b, &p.a);

    p.nextStage();
}

fn loadMaskU8(_: *Pipeline) void {
    // unreachable
}

fn maskU8(p: *Pipeline) void {
    const offset = p.mask_ctx.offset(p.dx, p.dy);
    var c: [8]f32 = undefined;
    @memset(&c, 0);
    for (0..p.tail) |i| {
        c[i] = @floatFromInt(p.mask_ctx.data[offset + i]);
    }
    const cv = @as(f32x8, c) / @as(f32x8, @splat(255.0));

    if (@reduce(.And, cv == zero)) return;

    p.r *= cv;
    p.g *= cv;
    p.b *= cv;
    p.a *= cv;

    p.nextStage();
}

fn scaleU8(p: *Pipeline) void {
    // Load u8xTail and cast it to f32x8.
    const data = p.aa_mask_ctx.copyAtXy(p.dx, p.dy, p.tail);
    var c: f32x8 = zero;
    c[0] = @floatFromInt(data[0]);
    c[1] = @floatFromInt(data[1]);
    c = c / @as(f32x8, @splat(255.0));

    p.r *= c;
    p.g *= c;
    p.b *= c;
    p.a *= c;

    p.nextStage();
}

fn lerpU8(p: *Pipeline) void {
    // Load u8xTail and cast it to f32x8.
    const data = p.aa_mask_ctx.copyAtXy(p.dx, p.dy, p.tail);
    var c: f32x8 = zero;
    c[0] = @floatFromInt(data[0]);
    c[1] = @floatFromInt(data[1]);
    c = c / @as(f32x8, @splat(255.0));

    p.r = lerp(p.dr, p.r, c);
    p.g = lerp(p.dg, p.g, c);
    p.b = lerp(p.db, p.b, c);
    p.a = lerp(p.da, p.a, c);

    p.nextStage();
}

fn scale1Float(p: *Pipeline) void {
    const c: f32x8 = @splat(p.ctx.current_coverage);
    p.r *= c;
    p.g *= c;
    p.b *= c;
    p.a *= c;

    p.nextStage();
}

fn lerp1Float(p: *Pipeline) void {
    const c: f32x8 = @splat(p.ctx.current_coverage);
    p.r = lerp(p.dr, p.r, c);
    p.g = lerp(p.dg, p.g, c);
    p.b = lerp(p.db, p.b, c);
    p.a = lerp(p.da, p.a, c);

    p.nextStage();
}

/// Porter-Duff and simple blend modes. `f(s, d, sa, da)` gives one channel.
/// The alpha channel is computed by the same formula, as in Rust's `blend_fn!`.
fn blendStage(comptime f: anytype) StageFn {
    return struct {
        fn stage(p: *Pipeline) void {
            p.r = f(p.r, p.dr, p.a, p.da);
            p.g = f(p.g, p.dg, p.a, p.da);
            p.b = f(p.b, p.db, p.a, p.da);
            p.a = f(p.a, p.da, p.a, p.da);

            p.nextStage();
        }
    }.stage;
}

/// Modes whose alpha is `source_over`. `f` gives the colour channels, as in Rust's `blend_fn2!`.
fn blendStage2(comptime f: anytype) StageFn {
    return struct {
        fn stage(p: *Pipeline) void {
            // The same logic applied to color, and source_over for alpha.
            p.r = f(p.r, p.dr, p.a, p.da);
            p.g = f(p.g, p.dg, p.a, p.da);
            p.b = f(p.b, p.db, p.a, p.da);
            p.a = mad(p.da, inv(p.a), p.a);

            p.nextStage();
        }
    }.stage;
}

fn opClear(_: f32x8, _: f32x8, _: f32x8, _: f32x8) f32x8 {
    return zero;
}
fn opSourceAtop(s: f32x8, d: f32x8, sa: f32x8, da: f32x8) f32x8 {
    return s * da + d * inv(sa);
}
fn opDestinationAtop(s: f32x8, d: f32x8, sa: f32x8, da: f32x8) f32x8 {
    return d * sa + s * inv(da);
}
fn opSourceIn(s: f32x8, _: f32x8, _: f32x8, da: f32x8) f32x8 {
    return s * da;
}
fn opDestinationIn(_: f32x8, d: f32x8, sa: f32x8, _: f32x8) f32x8 {
    return d * sa;
}
fn opSourceOut(s: f32x8, _: f32x8, _: f32x8, da: f32x8) f32x8 {
    return s * inv(da);
}
fn opDestinationOut(_: f32x8, d: f32x8, sa: f32x8, _: f32x8) f32x8 {
    return d * inv(sa);
}
fn opSourceOver(s: f32x8, d: f32x8, sa: f32x8, _: f32x8) f32x8 {
    return mad(d, inv(sa), s);
}
fn opDestinationOver(s: f32x8, d: f32x8, _: f32x8, da: f32x8) f32x8 {
    return mad(s, inv(da), d);
}
fn opModulate(s: f32x8, d: f32x8, _: f32x8, _: f32x8) f32x8 {
    return s * d;
}
fn opMultiply(s: f32x8, d: f32x8, sa: f32x8, da: f32x8) f32x8 {
    return s * inv(da) + d * inv(sa) + s * d;
}
fn opScreen(s: f32x8, d: f32x8, _: f32x8, _: f32x8) f32x8 {
    return s + d - s * d;
}
fn opXor(s: f32x8, d: f32x8, sa: f32x8, da: f32x8) f32x8 {
    return s * inv(da) + d * inv(sa);
}
// Wants a type for some reason.
fn opPlus(s: f32x8, d: f32x8, _: f32x8, _: f32x8) f32x8 {
    return vmin(s + d, @as(f32x8, @splat(1.0)));
}

const clear = blendStage(opClear);
const sourceAtop = blendStage(opSourceAtop);
const destinationAtop = blendStage(opDestinationAtop);
const sourceIn = blendStage(opSourceIn);
const destinationIn = blendStage(opDestinationIn);
const sourceOut = blendStage(opSourceOut);
const destinationOut = blendStage(opDestinationOut);
const sourceOver = blendStage(opSourceOver);
const destinationOver = blendStage(opDestinationOver);
const modulate = blendStage(opModulate);
const multiply = blendStage(opMultiply);
const screen = blendStage(opScreen);
const xor = blendStage(opXor);
const plus = blendStage(opPlus);

fn opDarken(s: f32x8, d: f32x8, sa: f32x8, da: f32x8) f32x8 {
    return s + d - vmax(s * da, d * sa);
}
fn opLighten(s: f32x8, d: f32x8, sa: f32x8, da: f32x8) f32x8 {
    return s + d - vmin(s * da, d * sa);
}
fn opDifference(s: f32x8, d: f32x8, sa: f32x8, da: f32x8) f32x8 {
    return s + d - two(vmin(s * da, d * sa));
}
fn opExclusion(s: f32x8, d: f32x8, _: f32x8, _: f32x8) f32x8 {
    return s + d - two(s * d);
}
fn opColorBurn(s: f32x8, d: f32x8, sa: f32x8, da: f32x8) f32x8 {
    return blendV(
        d == da,
        d + s * inv(da),
        blendV(
            s == zero,
            d * inv(sa),
            sa * (da - vmin(da, (da - d) * sa * recipFastV(s))) + s * inv(da) + d * inv(sa),
        ),
    );
}
fn opColorDodge(s: f32x8, d: f32x8, sa: f32x8, da: f32x8) f32x8 {
    return blendV(
        d == zero,
        s * inv(da),
        blendV(
            s == sa,
            s + d * inv(sa),
            sa * vmin(da, (d * sa) * recipFastV(sa - s)) + s * inv(da) + d * inv(sa),
        ),
    );
}
fn opHardLight(s: f32x8, d: f32x8, sa: f32x8, da: f32x8) f32x8 {
    return s * inv(da) + d * inv(sa) + blendV(
        two(s) <= sa,
        two(s * d),
        sa * da - two((da - d) * (sa - s)),
    );
}
fn opOverlay(s: f32x8, d: f32x8, sa: f32x8, da: f32x8) f32x8 {
    return s * inv(da) + d * inv(sa) + blendV(
        two(d) <= da,
        two(s * d),
        sa * da - two((da - d) * (sa - s)),
    );
}
fn opSoftLight(s: f32x8, d: f32x8, sa: f32x8, da: f32x8) f32x8 {
    const m = blendV(da > zero, d / da, zero);
    const s2 = two(s);
    const m4 = two(two(m));

    // The logic forks three ways:
    //    1. dark src?
    //    2. light src, dark dst?
    //    3. light src, light dst?
    const dark_src = d * (sa + (s2 - sa) * (one - m));
    const dark_dst = (m4 * m4 + m4) * (m - one) + @as(f32x8, @splat(7.0)) * m;
    const lite_dst = @sqrt(m) - m;
    const lite_src = d * sa + da * (s2 - sa) * blendV(two(two(d)) <= da, dark_dst, lite_dst); // 2 or 3?

    return s * inv(da) + d * inv(sa) + blendV(s2 <= sa, dark_src, lite_src); // 1 or (2 or 3)?
}

const darken = blendStage2(opDarken);
const lighten = blendStage2(opLighten);
const difference = blendStage2(opDifference);
const exclusion = blendStage2(opExclusion);
const colorBurn = blendStage2(opColorBurn);
const colorDodge = blendStage2(opColorDodge);
const hardLight = blendStage2(opHardLight);
const overlay = blendStage2(opOverlay);
const softLight = blendStage2(opSoftLight);

// We're basing our implementation of non-separable blend modes on
//   https://www.w3.org/TR/compositing-1/#blendingnonseparable.
// and
//   https://www.khronos.org/registry/OpenGL/specs/es/3.2/es_spec_3.2.pdf
// They're equivalent, but ES' math has been better simplified.
//
// Anything extra we add beyond that is to make the math work with premul inputs.

const Quad = struct {
    r: f32x8,
    g: f32x8,
    b: f32x8,
    a: f32x8,
};

/// Non-separable blend modes. `f` returns all four channels.
fn blendStage3(comptime f: anytype) StageFn {
    return struct {
        fn stage(p: *Pipeline) void {
            const q = f(p.r, p.g, p.b, p.a, p.dr, p.dg, p.db, p.da);
            p.r = q.r;
            p.g = q.g;
            p.b = q.b;
            p.a = q.a;

            p.nextStage();
        }
    }.stage;
}

fn sat(r: f32x8, g: f32x8, b: f32x8) f32x8 {
    return vmax(r, vmax(g, b)) - vmin(r, vmin(g, b));
}

fn lum(r: f32x8, g: f32x8, b: f32x8) f32x8 {
    return r * @as(f32x8, @splat(0.30)) + g * @as(f32x8, @splat(0.59)) + b * @as(f32x8, @splat(0.11));
}

fn setSat(r: *f32x8, g: *f32x8, b: *f32x8, s: f32x8) void {
    const mn = vmin(r.*, vmin(g.*, b.*));
    const mx = vmax(r.*, vmax(g.*, b.*));
    const sat_v = mx - mn;

    // Map min channel to 0, max channel to s, and scale the middle proportionally.
    const scale = struct {
        fn f(c: f32x8, mn_v: f32x8, sat_x: f32x8, s_v: f32x8) f32x8 {
            return blendV(sat_x == zero, zero, (c - mn_v) * s_v / sat_x);
        }
    }.f;

    r.* = scale(r.*, mn, sat_v, s);
    g.* = scale(g.*, mn, sat_v, s);
    b.* = scale(b.*, mn, sat_v, s);
}

fn setLum(r: *f32x8, g: *f32x8, b: *f32x8, l: f32x8) void {
    const diff = l - lum(r.*, g.*, b.*);
    r.* += diff;
    g.* += diff;
    b.* += diff;
}

fn clipColor(r: *f32x8, g: *f32x8, b: *f32x8, a: f32x8) void {
    const mn = vmin(r.*, vmin(g.*, b.*));
    const mx = vmax(r.*, vmax(g.*, b.*));
    const l = lum(r.*, g.*, b.*);

    const clip = struct {
        fn f(c_in: f32x8, mn_v: f32x8, mx_v: f32x8, l_v: f32x8, a_v: f32x8) f32x8 {
            var c = c_in;
            c = blendV(mx_v >= zero, c, l_v + (c - l_v) * l_v / (l_v - mn_v));
            c = blendV(mx_v > a_v, l_v + (c - l_v) * (a_v - l_v) / (mx_v - l_v), c);
            c = vmax(c, zero); // Sometimes without this we may dip just a little negative.
            return c;
        }
    }.f;

    r.* = clip(r.*, mn, mx, l, a);
    g.* = clip(g.*, mn, mx, l, a);
    b.* = clip(b.*, mn, mx, l, a);
}

fn tailK(r: f32x8, g: f32x8, b: f32x8, a: f32x8, dr: f32x8, dg: f32x8, db: f32x8, da: f32x8, rr: f32x8, gg: f32x8, bb: f32x8) Quad {
    return .{
        .r = r * inv(da) + dr * inv(a) + rr,
        .g = g * inv(da) + dg * inv(a) + gg,
        .b = b * inv(da) + db * inv(a) + bb,
        .a = a + da - a * da,
    };
}

fn hueK(r: f32x8, g: f32x8, b: f32x8, a: f32x8, dr: f32x8, dg: f32x8, db: f32x8, da: f32x8) Quad {
    var rr = r * a;
    var gg = g * a;
    var bb = b * a;

    setSat(&rr, &gg, &bb, sat(dr, dg, db) * a);
    setLum(&rr, &gg, &bb, lum(dr, dg, db) * a);
    clipColor(&rr, &gg, &bb, a * da);

    return tailK(r, g, b, a, dr, dg, db, da, rr, gg, bb);
}

fn saturationK(r: f32x8, g: f32x8, b: f32x8, a: f32x8, dr: f32x8, dg: f32x8, db: f32x8, da: f32x8) Quad {
    var rr = dr * a;
    var gg = dg * a;
    var bb = db * a;

    setSat(&rr, &gg, &bb, sat(r, g, b) * da);
    setLum(&rr, &gg, &bb, lum(dr, dg, db) * a); // (This is not redundant.)
    clipColor(&rr, &gg, &bb, a * da);

    return tailK(r, g, b, a, dr, dg, db, da, rr, gg, bb);
}

fn colorK(r: f32x8, g: f32x8, b: f32x8, a: f32x8, dr: f32x8, dg: f32x8, db: f32x8, da: f32x8) Quad {
    var rr = r * da;
    var gg = g * da;
    var bb = b * da;

    setLum(&rr, &gg, &bb, lum(dr, dg, db) * a);
    clipColor(&rr, &gg, &bb, a * da);

    return tailK(r, g, b, a, dr, dg, db, da, rr, gg, bb);
}

fn luminosityK(r: f32x8, g: f32x8, b: f32x8, a: f32x8, dr: f32x8, dg: f32x8, db: f32x8, da: f32x8) Quad {
    var rr = dr * a;
    var gg = dg * a;
    var bb = db * a;

    setLum(&rr, &gg, &bb, lum(r, g, b) * da);
    clipColor(&rr, &gg, &bb, a * da);

    return tailK(r, g, b, a, dr, dg, db, da, rr, gg, bb);
}

const hue = blendStage3(hueK);
const saturation = blendStage3(saturationK);
const color = blendStage3(colorK);
const luminosity = blendStage3(luminosityK);

pub fn sourceOverRgba(p: *Pipeline) void {
    const pixels = root.slice4AtXy(p.pixmap_dst, p.dx, p.dy);
    load8888(pixels, &p.dr, &p.dg, &p.db, &p.da);
    p.r = mad(p.dr, inv(p.a), p.r);
    p.g = mad(p.dg, inv(p.a), p.g);
    p.b = mad(p.db, inv(p.a), p.b);
    p.a = mad(p.da, inv(p.a), p.a);
    store8888(p.r, p.g, p.b, p.a, pixels);

    p.nextStage();
}

pub fn sourceOverRgbaTail(p: *Pipeline) void {
    const pixels = root.sliceAtXy(p.pixmap_dst, p.dx, p.dy);
    load8888Tail(p.tail, pixels, &p.dr, &p.dg, &p.db, &p.da);
    p.r = mad(p.dr, inv(p.a), p.r);
    p.g = mad(p.dg, inv(p.a), p.g);
    p.b = mad(p.db, inv(p.a), p.b);
    p.a = mad(p.da, inv(p.a), p.a);
    store8888Tail(p.r, p.g, p.b, p.a, p.tail, pixels);

    p.nextStage();
}

fn transform(p: *Pipeline) void {
    const ts = &p.ctx.transform;

    const tr = mad(p.r, @splat(ts.sx), mad(p.g, @splat(ts.kx), @splat(ts.tx)));
    const tg = mad(p.r, @splat(ts.ky), mad(p.g, @splat(ts.sy), @splat(ts.ty)));
    p.r = tr;
    p.g = tg;

    p.nextStage();
}

// Tile x or y to [0,limit) == [0,limit - 1 ulp] (think, sampling from images).
// The gather stages will hard clamp the output of these stages to [0,limit)...
// we just need to do the basic repeat or mirroring.

fn reflect(p: *Pipeline) void {
    const ctx_x = &p.ctx.limit_x;
    p.r = exclusiveReflect(p.r, ctx_x.scale, ctx_x.inv_scale);

    const ctx_y = &p.ctx.limit_y;
    p.g = exclusiveReflect(p.g, ctx_y.scale, ctx_y.inv_scale);

    p.nextStage();
}

fn exclusiveReflect(v: f32x8, limit: f32, inv_limit: f32) f32x8 {
    const lim: f32x8 = @splat(limit);
    const inv_lim: f32x8 = @splat(inv_limit);
    return absV(((v - lim) - (lim + lim) * floorV((v - lim) * (inv_lim * @as(f32x8, @splat(0.5))))) - lim);
}

fn repeat(p: *Pipeline) void {
    const ctx_x = &p.ctx.limit_x;
    p.r = exclusiveRepeat(p.r, ctx_x.scale, ctx_x.inv_scale);

    const ctx_y = &p.ctx.limit_y;
    p.g = exclusiveRepeat(p.g, ctx_y.scale, ctx_y.inv_scale);

    p.nextStage();
}

fn exclusiveRepeat(v: f32x8, limit: f32, inv_limit: f32) f32x8 {
    return v - floorV(v * @as(f32x8, @splat(inv_limit))) * @as(f32x8, @splat(limit));
}

fn bilinear(p: *Pipeline) void {
    const x = p.r;
    const fx = fract(x + @as(f32x8, @splat(0.5)));
    const y = p.g;
    const fy = fract(y + @as(f32x8, @splat(0.5)));
    const wx = [2]f32x8{ one - fx, fx };
    const wy = [2]f32x8{ one - fy, fy };

    const s = sampler2x2(p.pixmap_src, &p.ctx.sampler, x, y, wx, wy);
    p.r = s.r;
    p.g = s.g;
    p.b = s.b;
    p.a = s.a;

    p.nextStage();
}

fn bicubic(p: *Pipeline) void {
    const x = p.r;
    const fx = fract(x + @as(f32x8, @splat(0.5)));
    const y = p.g;
    const fy = fract(y + @as(f32x8, @splat(0.5)));
    const wx = [4]f32x8{ bicubicFar(one - fx), bicubicNear(one - fx), bicubicNear(fx), bicubicFar(fx) };
    const wy = [4]f32x8{ bicubicFar(one - fy), bicubicNear(one - fy), bicubicNear(fy), bicubicFar(fy) };

    const s = sampler4x4(p.pixmap_src, &p.ctx.sampler, x, y, wx, wy);
    p.r = s.r;
    p.g = s.g;
    p.b = s.b;
    p.a = s.a;

    p.nextStage();
}

fn fract(x: f32x8) f32x8 {
    return x - floorV(x);
}

// In bicubic interpolation, the 16 pixels and +/- 0.5 and +/- 1.5 offsets from the sample
// pixel center are combined with a non-uniform cubic filter, with higher values near the center.
//
// We break this function into two parts, one for near 0.5 offsets and one for far 1.5 offsets.

// Constants are computed in f32, as Rust does for `f32x8::splat(-21.0/18.0)`.
const bc_near_a: f32 = @as(f32, -21.0) / @as(f32, 18.0);
const bc_near_b: f32 = @as(f32, 27.0) / @as(f32, 18.0);
const bc_near_c: f32 = @as(f32, 9.0) / @as(f32, 18.0);
const bc_near_d: f32 = @as(f32, 1.0) / @as(f32, 18.0);
const bc_far_a: f32 = @as(f32, 7.0) / @as(f32, 18.0);
const bc_far_b: f32 = @as(f32, -6.0) / @as(f32, 18.0);

fn bicubicNear(t: f32x8) f32x8 {
    // 1/18 + 9/18t + 27/18t^2 - 21/18t^3 == t ( t ( -21/18t + 27/18) + 9/18) + 1/18
    return mad(
        t,
        mad(t, mad(@splat(bc_near_a), t, @splat(bc_near_b)), @splat(bc_near_c)),
        @splat(bc_near_d),
    );
}

fn bicubicFar(t: f32x8) f32x8 {
    // 0/18 + 0/18*t - 6/18t^2 + 7/18t^3 == t^2 (7/18t - 6/18)
    return (t * t) * mad(@splat(bc_far_a), t, @splat(bc_far_b));
}

fn sampler2x2(
    pixmap: PixmapRef,
    ctx: *const root.SamplerCtx,
    cx: f32x8,
    cy: f32x8,
    wx: [2]f32x8,
    wy: [2]f32x8,
) Rgba {
    var out: Rgba = .{ .r = zero, .g = zero, .b = zero, .a = zero };

    const start_off: f32 = -0.5;
    var y = cy + @as(f32x8, @splat(start_off));
    for (0..2) |j| {
        var x = cx + @as(f32x8, @splat(start_off));
        for (0..2) |i| {
            const s = sample(pixmap, ctx, x, y);

            const w = wx[i] * wy[j];
            out.r = mad(w, s.r, out.r);
            out.g = mad(w, s.g, out.g);
            out.b = mad(w, s.b, out.b);
            out.a = mad(w, s.a, out.a);

            x += one;
        }

        y += one;
    }
    return out;
}

fn sampler4x4(
    pixmap: PixmapRef,
    ctx: *const root.SamplerCtx,
    cx: f32x8,
    cy: f32x8,
    wx: [4]f32x8,
    wy: [4]f32x8,
) Rgba {
    var out: Rgba = .{ .r = zero, .g = zero, .b = zero, .a = zero };

    const start_off: f32 = -1.5;
    var y = cy + @as(f32x8, @splat(start_off));
    for (0..4) |j| {
        var x = cx + @as(f32x8, @splat(start_off));
        for (0..4) |i| {
            const s = sample(pixmap, ctx, x, y);

            const w = wx[i] * wy[j];
            out.r = mad(w, s.r, out.r);
            out.g = mad(w, s.g, out.g);
            out.b = mad(w, s.b, out.b);
            out.a = mad(w, s.a, out.a);

            x += one;
        }

        y += one;
    }
    return out;
}

fn sample(pixmap: PixmapRef, ctx: *const root.SamplerCtx, x_in: f32x8, y_in: f32x8) Rgba {
    const x = tile(x_in, ctx.spread_mode, @as(f32, @floatFromInt(pixmap.size.width)), ctx.inv_width);
    const y = tile(y_in, ctx.spread_mode, @as(f32, @floatFromInt(pixmap.size.height)), ctx.inv_height);

    const ix = gatherIx(pixmap, x, y);
    const px = root.gather(pixmap, ix);
    var out: Rgba = undefined;
    load8888(&px, &out.r, &out.g, &out.b, &out.a);
    return out;
}

fn tile(v: f32x8, mode: SpreadMode, limit: f32, inv_limit: f32) f32x8 {
    return switch (mode) {
        .pad => v,
        .repeat => exclusiveRepeat(v, limit, inv_limit),
        .reflect => exclusiveReflect(v, limit, inv_limit),
    };
}

fn padX1(p: *Pipeline) void {
    p.r = normalizeV(p.r);

    p.nextStage();
}

fn reflectX1(p: *Pipeline) void {
    const one_v: f32x8 = one;
    const rm1 = p.r - one_v;
    p.r = absV((rm1 - two(floorV(rm1 * @as(f32x8, @splat(0.5))))) - one_v);
    p.r = normalizeV(p.r);

    p.nextStage();
}

fn repeatX1(p: *Pipeline) void {
    p.r = normalizeV(p.r - floorV(p.r));

    p.nextStage();
}

fn gradient(p: *Pipeline) void {
    const ctx = &p.ctx.gradient;

    // N.B. The loop starts at 1 because idx 0 is the color to use before the first stop.
    const t: [8]f32 = p.r;
    var idx: u32x8 = @splat(0);
    var i: usize = 1;
    while (i < ctx.len) : (i += 1) {
        const tt = ctx.t_values.items[i];
        var n: u32x8 = undefined;
        inline for (0..8) |k| {
            n[k] = @intFromBool(t[k] >= tt);
        }
        idx +%= n;
    }
    gradientLookup(ctx, idx, p.r, &p.r, &p.g, &p.b, &p.a);

    p.nextStage();
}

fn gradientLookup(
    ctx: *const root.GradientCtx,
    idx: u32x8,
    t: f32x8,
    r: *f32x8,
    g: *f32x8,
    b: *f32x8,
    a: *f32x8,
) void {
    const ix: [8]u32 = idx;

    var fr: f32x8 = undefined;
    var fg: f32x8 = undefined;
    var fb: f32x8 = undefined;
    var fa: f32x8 = undefined;
    var br: f32x8 = undefined;
    var bg: f32x8 = undefined;
    var bb: f32x8 = undefined;
    var ba: f32x8 = undefined;
    // Surprisingly, but bound checking doesn't affect the performance.
    // And since `idx` can contain any number, we should leave it in place.
    inline for (0..8) |k| {
        const f = ctx.factors.items[ix[k]];
        fr[k] = f.r;
        fg[k] = f.g;
        fb[k] = f.b;
        fa[k] = f.a;

        const bi = ctx.biases.items[ix[k]];
        br[k] = bi.r;
        bg[k] = bi.g;
        bb[k] = bi.b;
        ba[k] = bi.a;
    }

    r.* = mad(t, fr, br);
    g.* = mad(t, fg, bg);
    b.* = mad(t, fb, bb);
    a.* = mad(t, fa, ba);
}

fn evenlySpaced2StopGradient(p: *Pipeline) void {
    const ctx = &p.ctx.evenly_spaced_2_stop_gradient;

    const t = p.r;
    p.r = mad(t, @splat(ctx.factor.r), @splat(ctx.bias.r));
    p.g = mad(t, @splat(ctx.factor.g), @splat(ctx.bias.g));
    p.b = mad(t, @splat(ctx.factor.b), @splat(ctx.bias.b));
    p.a = mad(t, @splat(ctx.factor.a), @splat(ctx.bias.a));

    p.nextStage();
}

fn xyToUnitAngle(p: *Pipeline) void {
    const x = p.r;
    const y = p.g;
    const x_abs = absV(x);
    const y_abs = absV(y);
    const slope = vmin(x_abs, y_abs) / vmax(x_abs, y_abs);
    const s = slope * slope;
    // Use a 7th degree polynomial to approximate atan.
    // This was generated using sollya.gforge.inria.fr.
    // A float optimized polynomial was generated using the following command.
    // P1 = fpminimax((1/(2*Pi))*atan(x),[|1,3,5,7|],[|24...|],[2^(-40),1],relative);
    var phi = slope *
        (@as(f32x8, @splat(0.15912117063999176025390625)) +
            s * (@as(f32x8, @splat(-5.185396969318389892578125e-2)) +
                s * (@as(f32x8, @splat(2.476101927459239959716796875e-2)) +
                    s * @as(f32x8, @splat(-7.0547382347285747528076171875e-3)))));
    phi = blendV(x_abs < y_abs, @as(f32x8, @splat(0.25)) - phi, phi);
    phi = blendV(x < zero, @as(f32x8, @splat(0.5)) - phi, phi);
    phi = blendV(y < zero, @as(f32x8, @splat(1.0)) - phi, phi);
    phi = blendV(phi != phi, zero, phi);
    p.r = phi;
    p.nextStage();
}

fn xyToRadius(p: *Pipeline) void {
    const x2 = p.r * p.r;
    const y2 = p.g * p.g;
    p.r = @sqrt(x2 + y2);

    p.nextStage();
}

fn xyTo2ptConicalFocalOnCircle(p: *Pipeline) void {
    const x = p.r;
    const y = p.g;
    p.r = x + y * y / x;

    p.nextStage();
}

fn xyTo2ptConicalWellBehaved(p: *Pipeline) void {
    const ctx = &p.ctx.two_point_conical_gradient;

    const x = p.r;
    const y = p.g;
    p.r = @sqrt(x * x + y * y) - x * @as(f32x8, @splat(ctx.p0));

    p.nextStage();
}

fn xyTo2ptConicalGreater(p: *Pipeline) void {
    const ctx = &p.ctx.two_point_conical_gradient;

    const x = p.r;
    const y = p.g;
    p.r = @sqrt(x * x - y * y) - x * @as(f32x8, @splat(ctx.p0));

    p.nextStage();
}

fn xyTo2ptConicalSmaller(p: *Pipeline) void {
    const ctx = &p.ctx.two_point_conical_gradient;

    const x = p.r;
    const y = p.g;
    p.r = -@sqrt(x * x - y * y) - x * @as(f32x8, @splat(ctx.p0));

    p.nextStage();
}

fn xyTo2ptConicalStrip(p: *Pipeline) void {
    const ctx = &p.ctx.two_point_conical_gradient;

    const x = p.r;
    const y = p.g;
    p.r = x + @sqrt(@as(f32x8, @splat(ctx.p0)) - y * y);

    p.nextStage();
}

/// `cond_to_mask`: all ones where `cond` is set, else zero.
fn condToMask(cond: @Vector(8, bool)) u32x8 {
    return @select(u32, cond, @as(u32x8, @splat(0xFFFFFFFF)), @as(u32x8, @splat(0)));
}

fn mask2ptConicalNan(p: *Pipeline) void {
    const ctx = &p.ctx.two_point_conical_gradient;

    const t = p.r;
    const is_degenerate = t != t;
    p.r = blendV(is_degenerate, zero, t);
    ctx.mask = condToMask(!is_degenerate);

    p.nextStage();
}

fn mask2ptConicalDegenerates(p: *Pipeline) void {
    const ctx = &p.ctx.two_point_conical_gradient;

    const t = p.r;
    const is_degenerate = (t <= zero) | (t != t);
    p.r = blendV(is_degenerate, zero, t);
    ctx.mask = condToMask(!is_degenerate);

    p.nextStage();
}

fn applyVectorMask(p: *Pipeline) void {
    const ctx = &p.ctx.two_point_conical_gradient;

    p.r = @bitCast(@as(u32x8, @bitCast(p.r)) & ctx.mask);
    p.g = @bitCast(@as(u32x8, @bitCast(p.g)) & ctx.mask);
    p.b = @bitCast(@as(u32x8, @bitCast(p.b)) & ctx.mask);
    p.a = @bitCast(@as(u32x8, @bitCast(p.a)) & ctx.mask);

    p.nextStage();
}

fn alter2ptConicalCompensateFocal(p: *Pipeline) void {
    const ctx = &p.ctx.two_point_conical_gradient;

    p.r = p.r + @as(f32x8, @splat(ctx.p1));

    p.nextStage();
}

fn alter2ptConicalUnswap(p: *Pipeline) void {
    p.r = one - p.r;

    p.nextStage();
}

fn negateX(p: *Pipeline) void {
    p.r = -p.r;

    p.nextStage();
}

fn applyConcentricScaleBias(p: *Pipeline) void {
    const ctx = &p.ctx.two_point_conical_gradient;

    // Apply t = t * scale + bias for concentric gradients
    const x = p.r;
    p.r = x * @as(f32x8, @splat(ctx.p0)) + @as(f32x8, @splat(ctx.p1));

    p.nextStage();
}

fn gammaExpand2(p: *Pipeline) void {
    p.r = p.r * p.r;
    p.g = p.g * p.g;
    p.b = p.b * p.b;

    p.nextStage();
}

fn gammaExpandDst2(p: *Pipeline) void {
    p.dr = p.dr * p.dr;
    p.dg = p.dg * p.dg;
    p.db = p.db * p.db;

    p.nextStage();
}

fn gammaCompress2(p: *Pipeline) void {
    p.r = @sqrt(p.r);
    p.g = @sqrt(p.g);
    p.b = @sqrt(p.b);

    p.nextStage();
}

fn gammaExpand22(p: *Pipeline) void {
    p.r = powfV(p.r, 2.2);
    p.g = powfV(p.g, 2.2);
    p.b = powfV(p.b, 2.2);

    p.nextStage();
}

fn gammaExpandDst22(p: *Pipeline) void {
    p.dr = powfV(p.dr, 2.2);
    p.dg = powfV(p.dg, 2.2);
    p.db = powfV(p.db, 2.2);

    p.nextStage();
}

fn gammaCompress22(p: *Pipeline) void {
    p.r = powfV(p.r, 0.45454545);
    p.g = powfV(p.g, 0.45454545);
    p.b = powfV(p.b, 0.45454545);

    p.nextStage();
}

fn srgbExpand(x: f32x8) f32x8 {
    const small = x <= @as(f32x8, @splat(0.04045));
    const linear = x / @as(f32x8, @splat(12.92));
    const exp = powfV((x + @as(f32x8, @splat(0.055))) / @as(f32x8, @splat(1.055)), 2.4);
    return blendV(small, linear, exp);
}

fn srgbCompress(x: f32x8) f32x8 {
    const small = x <= @as(f32x8, @splat(0.0031308));
    const linear = x * @as(f32x8, @splat(12.92));
    const exp = powfV(x, 0.416666666) * @as(f32x8, @splat(1.055)) - @as(f32x8, @splat(0.055));
    return blendV(small, linear, exp);
}

fn gammaExpandSrgb(p: *Pipeline) void {
    p.r = srgbExpand(p.r);
    p.g = srgbExpand(p.g);
    p.b = srgbExpand(p.b);

    p.nextStage();
}

fn gammaExpandDstSrgb(p: *Pipeline) void {
    p.dr = srgbExpand(p.dr);
    p.dg = srgbExpand(p.dg);
    p.db = srgbExpand(p.db);

    p.nextStage();
}

fn gammaCompressSrgb(p: *Pipeline) void {
    p.r = srgbCompress(p.r);
    p.g = srgbCompress(p.g);
    p.b = srgbCompress(p.b);

    p.nextStage();
}

pub fn justReturn(_: *Pipeline) void {
    // Ends the loop.
}

// ---------------------------------------------------------------------------
// Load and store
// ---------------------------------------------------------------------------

/// `FACTOR` is computed in f32, as in Rust.
const FACTOR: f32 = @as(f32, 1.0) / @as(f32, 255.0);

fn load8888(data: *const [STAGE_WIDTH]PremultipliedColorU8, r: *f32x8, g: *f32x8, b: *f32x8, a: *f32x8) void {
    // Surprisingly, `f32 * FACTOR` is way faster than `f32x8 * f32x8::splat(FACTOR)`.
    var rv: f32x8 = undefined;
    var gv: f32x8 = undefined;
    var bv: f32x8 = undefined;
    var av: f32x8 = undefined;
    inline for (0..STAGE_WIDTH) |i| {
        rv[i] = @as(f32, @floatFromInt(data[i].r)) * FACTOR;
        gv[i] = @as(f32, @floatFromInt(data[i].g)) * FACTOR;
        bv[i] = @as(f32, @floatFromInt(data[i].b)) * FACTOR;
        av[i] = @as(f32, @floatFromInt(data[i].a)) * FACTOR;
    }
    r.* = rv;
    g.* = gv;
    b.* = bv;
    a.* = av;
}

fn load8888Tail(tail: usize, data: []const PremultipliedColorU8, r: *f32x8, g: *f32x8, b: *f32x8, a: *f32x8) void {
    // Fill a dummy array with `tail` values. `tail` is always in a 1..STAGE_WIDTH-1 range.
    // This way we can reuse the `load8888` method and remove any branches.
    var tmp: [STAGE_WIDTH]PremultipliedColorU8 = undefined;
    @memset(&tmp, PremultipliedColorU8.TRANSPARENT);
    @memcpy(tmp[0..tail], data[0..tail]);
    load8888(&tmp, r, g, b, a);
}

/// `unnorm`: clamp to [0, 1], scale to [0, 255], round.
fn unnorm(v: f32x8) i32x8 {
    // At 2^23 the spacing between f32 values is one. Adding this bias
    // rounds bounded channels to nearest-even without scalar range checks.
    const bias: f32x8 = @splat(8388608);
    const scaled = vmin(vmax(v, zero), one) * @as(f32x8, @splat(255.0));
    return @intFromFloat((scaled + bias) - bias);
}

fn store8888(r: f32x8, g: f32x8, b: f32x8, a: f32x8, data: *[STAGE_WIDTH]PremultipliedColorU8) void {
    const ri: [8]i32 = unnorm(r);
    const gi: [8]i32 = unnorm(g);
    const bi: [8]i32 = unnorm(b);
    const ai: [8]i32 = unnorm(a);

    for (0..STAGE_WIDTH) |i| {
        data[i] = PremultipliedColorU8.fromRgbaUnchecked(
            @truncate(@as(u32, @bitCast(ri[i]))),
            @truncate(@as(u32, @bitCast(gi[i]))),
            @truncate(@as(u32, @bitCast(bi[i]))),
            @truncate(@as(u32, @bitCast(ai[i]))),
        );
    }
}

fn store8888Tail(r: f32x8, g: f32x8, b: f32x8, a: f32x8, tail: usize, data: []PremultipliedColorU8) void {
    const ri: [8]i32 = unnorm(r);
    const gi: [8]i32 = unnorm(g);
    const bi: [8]i32 = unnorm(b);
    const ai: [8]i32 = unnorm(a);

    for (0..STAGE_WIDTH) |i| {
        data[i] = PremultipliedColorU8.fromRgbaUnchecked(
            @truncate(@as(u32, @bitCast(ri[i]))),
            @truncate(@as(u32, @bitCast(gi[i]))),
            @truncate(@as(u32, @bitCast(bi[i]))),
            @truncate(@as(u32, @bitCast(ai[i]))),
        );

        if (i + 1 == tail) break;
    }
}

test "vector unnorm matches the original rounding at every half step" {
    for (0..255) |i| {
        const half = (@as(f32, @floatFromInt(i)) + 0.5) / 255;
        const eps = std.math.floatEps(f32);
        const v: f32x8 = .{ half - eps, half, half + eps, -1, 2, std.math.nan(f32), std.math.inf(f32), 0 };
        const reference = roundIntV(vmin(vmax(v, zero), one) * @as(f32x8, @splat(255)));
        try std.testing.expectEqual(reference, unnorm(v));
    }
}
