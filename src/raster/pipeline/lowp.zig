//! A low precision raster pipeline implementation. Port of tiny-skia/src/pipeline/lowp.rs.
//!
//! A lowp pipeline uses u16 instead of f32 for math.
//! Because of that, it doesn't implement stages that require high precision.
//! The pipeline compiler (root.zig) decides which one to use.
//!
//! The u16 maths wraps, like the Rust `wrapping_*` lane ops (`+%`, `-%`, `*%`).
//! The lowp `f32x16` values (for gradients and transforms) keep their x and y in
//! the two u16 halves, as `split` and `join` do.

const std = @import("std");

const root = @import("root.zig");
const color_mod = @import("../color.zig");
const PremultipliedColorU8 = color_mod.PremultipliedColorU8;
const pixmap_mod = @import("../pixmap.zig");
const SubPixmapMut = pixmap_mod.SubPixmapMut;
const geom = @import("../geom.zig");
const ScreenIntRect = geom.ScreenIntRect;
const highp = @import("highp.zig");

pub const STAGE_WIDTH: usize = 16;

pub const u16x16 = @Vector(16, u16);
pub const f32x16 = @Vector(16, f32);

pub const StageFn = *const fn (p: *Pipeline) void;

pub const Pipeline = struct {
    index: usize,
    functions: []const StageFn,
    pixmap: *SubPixmapMut,
    mask_ctx: root.MaskCtx,
    aa_mask_ctx: root.AAMaskCtx,
    ctx: *root.Context,
    r: u16x16,
    g: u16x16,
    b: u16x16,
    a: u16x16,
    dr: u16x16,
    dg: u16x16,
    db: u16x16,
    da: u16x16,
    tail: usize,
    dx: usize,
    dy: usize,

    fn nextStage(self: *Pipeline) void {
        const next = self.functions[self.index];
        self.index += 1;
        next(self);
    }
};

// Must be in the same order as root.Stage. `null` is a stage lowp does not have.
pub const STAGES: [root.STAGES_COUNT]?StageFn = .{
    moveSourceToDestination, // MoveSourceToDestination
    moveDestinationToSource, // MoveDestinationToSource
    null, // Clamp0
    null, // ClampA
    premultiply,
    uniformColor,
    seedShader,
    loadDst,
    store,
    loadDstU8,
    storeU8,
    null, // Gather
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
    null, // ColorBurn
    null, // ColorDodge
    darken,
    difference,
    exclusion,
    hardLight,
    lighten,
    overlay,
    null, // SoftLight
    null, // Hue
    null, // Saturation
    null, // Color
    null, // Luminosity
    sourceOverRgba,
    transform,
    null, // Reflect
    null, // Repeat
    null, // Bilinear
    null, // Bicubic
    padX1,
    reflectX1,
    repeatX1,
    gradient,
    evenlySpaced2StopGradient,
    null, // XYToUnitAngle
    xyToRadius,
    null, // XYTo2PtConicalFocalOnCircle
    null, // XYTo2PtConicalWellBehaved
    null, // XYTo2PtConicalSmaller
    null, // XYTo2PtConicalGreater
    null, // XYTo2PtConicalStrip
    null, // Mask2PtConicalNan
    null, // Mask2PtConicalDegenerates
    null, // ApplyVectorMask
    null, // Alter2PtConicalCompensateFocal
    null, // Alter2PtConicalUnswap
    null, // NegateX
    null, // ApplyConcentricScaleBias
    null, // GammaExpand2
    null, // GammaExpandDestination2
    null, // GammaCompress2
    null, // GammaExpand22
    null, // GammaExpandDestination22
    null, // GammaCompress22
    null, // GammaExpandSrgb
    null, // GammaExpandDestinationSrgb
    null, // GammaCompressSrgb
};

/// Runs the pipeline over `rect`, 16 pixels at a time, then the tail.
pub fn start(
    functions: []const StageFn,
    functions_tail: []const StageFn,
    rect: ScreenIntRect,
    aa_mask_ctx: root.AAMaskCtx,
    mask_ctx: root.MaskCtx,
    ctx: *root.Context,
    pixmap: *SubPixmapMut,
) void {
    const zero: u16x16 = @splat(0);
    var p: Pipeline = .{
        .index = 0,
        .functions = &.{},
        .pixmap = pixmap,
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
// Helpers
// ---------------------------------------------------------------------------

fn splat16(v: u16) u16x16 {
    return @splat(v);
}

/// `div255`: `(v + 255) >> 8`. Skia's NEON rounding is not used, to keep results the same.
fn div255(v: u16x16) u16x16 {
    const shift: @Vector(16, u4) = @splat(8);
    return (v +% splat16(255)) >> shift;
}

fn inv(v: u16x16) u16x16 {
    return splat16(255) -% v;
}

fn lerp(from: u16x16, to: u16x16, t: u16x16) u16x16 {
    return div255(from *% inv(t) +% to *% t);
}

fn fromFloat(f: f32) u16x16 {
    return splat16(std.math.lossyCast(u16, f * 255.0 + 0.5));
}

fn mad(f: f32x16, m: f32x16, a: f32x16) f32x16 {
    return f * m + a;
}

/// Splits an f32x16 into two u16x16: the bytes of the first 8 floats and of the last 8.
fn split(v: f32x16, lo: *u16x16, hi: *u16x16) void {
    const data: @Vector(32, u16) = @bitCast(v);
    lo.* = std.simd.extract(data, 0, 16);
    hi.* = std.simd.extract(data, 16, 16);
}

/// Joins two u16x16 back into the f32x16 that `split` took apart.
fn join(lo: u16x16, hi: u16x16) f32x16 {
    return @bitCast(std.simd.join(lo, hi));
}

/// `f32x16::floor` in Rust: uses `round()`, unlike the f32x8 one.
fn floor16(x: f32x16) f32x16 {
    const roundtrip = highp.roundV(x);
    return roundtrip - @select(f32, roundtrip > x, @as(f32x16, @splat(1.0)), @as(f32x16, @splat(0.0)));
}

fn normalize16(x: f32x16) f32x16 {
    return highp.vmin(highp.vmax(x, @as(f32x16, @splat(0.0))), @as(f32x16, @splat(1.0)));
}

/// `save_to_u16x16`: each lane is cast with a saturating `as u16`.
fn saveToU16x16(v: f32x16) u16x16 {
    // vmax maps NaN to zero, matching lossyCast before vector conversion.
    return @intFromFloat(highp.vmin(highp.vmax(v, @splat(0)), @splat(65535)));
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

fn moveDestinationToSource(p: *Pipeline) void {
    p.r = p.dr;
    p.g = p.dg;
    p.b = p.db;
    p.a = p.da;

    p.nextStage();
}

fn premultiply(p: *Pipeline) void {
    p.r = div255(p.r *% p.a);
    p.g = div255(p.g *% p.a);
    p.b = div255(p.b *% p.a);

    p.nextStage();
}

fn uniformColor(p: *Pipeline) void {
    const ctx = &p.ctx.uniform_color;
    p.r = splat16(ctx.rgba[0]);
    p.g = splat16(ctx.rgba[1]);
    p.b = splat16(ctx.rgba[2]);
    p.a = splat16(ctx.rgba[3]);

    p.nextStage();
}

fn seedShader(p: *Pipeline) void {
    const iota: f32x16 = .{ 0.5, 1.5, 2.5, 3.5, 4.5, 5.5, 6.5, 7.5, 8.5, 9.5, 10.5, 11.5, 12.5, 13.5, 14.5, 15.5 };

    const x = @as(f32x16, @splat(@as(f32, @floatFromInt(p.dx)))) + iota;
    const y: f32x16 = @splat(@as(f32, @floatFromInt(p.dy)) + 0.5);
    split(x, &p.r, &p.g);
    split(y, &p.b, &p.a);

    p.nextStage();
}

pub fn loadDst(p: *Pipeline) void {
    load8888(root.slice16AtXy(p.pixmap, p.dx, p.dy), &p.dr, &p.dg, &p.db, &p.da);
    p.nextStage();
}

pub fn loadDstTail(p: *Pipeline) void {
    load8888Tail(p.tail, root.sliceAtXy(p.pixmap, p.dx, p.dy), &p.dr, &p.dg, &p.db, &p.da);
    p.nextStage();
}

pub fn store(p: *Pipeline) void {
    store8888(p.r, p.g, p.b, p.a, root.slice16AtXy(p.pixmap, p.dx, p.dy));
    p.nextStage();
}

pub fn storeTail(p: *Pipeline) void {
    store8888Tail(p.r, p.g, p.b, p.a, p.tail, root.sliceAtXy(p.pixmap, p.dx, p.dy));
    p.nextStage();
}

pub fn loadDstU8(p: *Pipeline) void {
    load8(root.slice16MaskAtXy(p.pixmap, p.dx, p.dy), &p.da);
    p.nextStage();
}

pub fn loadDstU8Tail(p: *Pipeline) void {
    // Fill a dummy array with `tail` values. `tail` is always in a 1..STAGE_WIDTH-1 range.
    // This way we can reuse the `load8` method and remove any branches.
    const data = root.sliceMaskAtXy(p.pixmap, p.dx, p.dy);
    var tmp: [STAGE_WIDTH]u8 = undefined;
    @memset(&tmp, 0);
    @memcpy(tmp[0..p.tail], data[0..p.tail]);
    load8(&tmp, &p.da);

    p.nextStage();
}

pub fn storeU8(p: *Pipeline) void {
    const data = root.slice16MaskAtXy(p.pixmap, p.dx, p.dy);
    const a: [16]u16 = p.a;

    for (0..STAGE_WIDTH) |i| {
        data[i] = @truncate(a[i]);
    }

    p.nextStage();
}

pub fn storeU8Tail(p: *Pipeline) void {
    const data = root.sliceMaskAtXy(p.pixmap, p.dx, p.dy);
    const a: [16]u16 = p.a;

    // This is better than `for i in 0..tail`, because this way the compiler
    // knows that we have only 16 steps and slices access is guarantee to be valid.
    for (0..STAGE_WIDTH) |i| {
        data[i] = @truncate(a[i]);

        if (i + 1 == p.tail) break;
    }

    p.nextStage();
}

// Similar to mask_u8, but only loads the mask values without actually masking the pipeline.
fn loadMaskU8(p: *Pipeline) void {
    const offset = p.mask_ctx.offset(p.dx, p.dy);

    var c: [STAGE_WIDTH]u16 = undefined;
    @memset(&c, 0);
    for (0..p.tail) |i| {
        c[i] = p.mask_ctx.data[offset + i];
    }

    p.r = splat16(0);
    p.g = splat16(0);
    p.b = splat16(0);
    p.a = c;

    p.nextStage();
}

fn maskU8(p: *Pipeline) void {
    const offset = p.mask_ctx.offset(p.dx, p.dy);

    var c: [STAGE_WIDTH]u16 = undefined;
    @memset(&c, 0);
    for (0..p.tail) |i| {
        c[i] = p.mask_ctx.data[offset + i];
    }
    const cv: u16x16 = c;

    if (@reduce(.And, cv == splat16(0))) return;

    p.r = div255(p.r *% cv);
    p.g = div255(p.g *% cv);
    p.b = div255(p.b *% cv);
    p.a = div255(p.a *% cv);

    p.nextStage();
}

fn scaleU8(p: *Pipeline) void {
    // Load u8xTail and cast it to u16x16.
    const data = p.aa_mask_ctx.copyAtXy(p.dx, p.dy, p.tail);
    var c: u16x16 = @splat(0);
    c[0] = data[0];
    c[1] = data[1];

    p.r = div255(p.r *% c);
    p.g = div255(p.g *% c);
    p.b = div255(p.b *% c);
    p.a = div255(p.a *% c);

    p.nextStage();
}

fn lerpU8(p: *Pipeline) void {
    // Load u8xTail and cast it to u16x16.
    const data = p.aa_mask_ctx.copyAtXy(p.dx, p.dy, p.tail);
    var c: u16x16 = @splat(0);
    c[0] = data[0];
    c[1] = data[1];

    p.r = lerp(p.dr, p.r, c);
    p.g = lerp(p.dg, p.g, c);
    p.b = lerp(p.db, p.b, c);
    p.a = lerp(p.da, p.a, c);

    p.nextStage();
}

fn scale1Float(p: *Pipeline) void {
    const c = fromFloat(p.ctx.current_coverage);
    p.r = div255(p.r *% c);
    p.g = div255(p.g *% c);
    p.b = div255(p.b *% c);
    p.a = div255(p.a *% c);

    p.nextStage();
}

fn lerp1Float(p: *Pipeline) void {
    const c = fromFloat(p.ctx.current_coverage);
    p.r = lerp(p.dr, p.r, c);
    p.g = lerp(p.dg, p.g, c);
    p.b = lerp(p.db, p.b, c);
    p.a = lerp(p.da, p.a, c);

    p.nextStage();
}

/// `blend_fn!`: the same formula for all four channels.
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

/// `blend_fn2!`: `f` gives the colour channels, and alpha is source_over.
fn blendStage2(comptime f: anytype) StageFn {
    return struct {
        fn stage(p: *Pipeline) void {
            // The same logic applied to color, and source_over for alpha.
            p.r = f(p.r, p.dr, p.a, p.da);
            p.g = f(p.g, p.dg, p.a, p.da);
            p.b = f(p.b, p.db, p.a, p.da);
            p.a = p.a +% div255(p.da *% inv(p.a));

            p.nextStage();
        }
    }.stage;
}

fn opClear(_: u16x16, _: u16x16, _: u16x16, _: u16x16) u16x16 {
    return splat16(0);
}
fn opSourceAtop(s: u16x16, d: u16x16, sa: u16x16, da: u16x16) u16x16 {
    return div255(s *% da +% d *% inv(sa));
}
fn opDestinationAtop(s: u16x16, d: u16x16, sa: u16x16, da: u16x16) u16x16 {
    return div255(d *% sa +% s *% inv(da));
}
fn opSourceIn(s: u16x16, _: u16x16, _: u16x16, da: u16x16) u16x16 {
    return div255(s *% da);
}
fn opDestinationIn(_: u16x16, d: u16x16, sa: u16x16, _: u16x16) u16x16 {
    return div255(d *% sa);
}
fn opSourceOut(s: u16x16, _: u16x16, _: u16x16, da: u16x16) u16x16 {
    return div255(s *% inv(da));
}
fn opDestinationOut(_: u16x16, d: u16x16, sa: u16x16, _: u16x16) u16x16 {
    return div255(d *% inv(sa));
}
fn opSourceOver(s: u16x16, d: u16x16, sa: u16x16, _: u16x16) u16x16 {
    return s +% div255(d *% inv(sa));
}
fn opDestinationOver(s: u16x16, d: u16x16, _: u16x16, da: u16x16) u16x16 {
    return d +% div255(s *% inv(da));
}
fn opModulate(s: u16x16, d: u16x16, _: u16x16, _: u16x16) u16x16 {
    return div255(s *% d);
}
fn opMultiply(s: u16x16, d: u16x16, sa: u16x16, da: u16x16) u16x16 {
    return div255(s *% inv(da) +% d *% inv(sa) +% s *% d);
}
fn opScreen(s: u16x16, d: u16x16, _: u16x16, _: u16x16) u16x16 {
    return s +% d -% div255(s *% d);
}
fn opXor(s: u16x16, d: u16x16, sa: u16x16, da: u16x16) u16x16 {
    return div255(s *% inv(da) +% d *% inv(sa));
}
// Wants a type for some reason.
fn opPlus(s: u16x16, d: u16x16, _: u16x16, _: u16x16) u16x16 {
    return @min(s +% d, splat16(255));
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

fn opDarken(s: u16x16, d: u16x16, sa: u16x16, da: u16x16) u16x16 {
    return s +% d -% div255(@max(s *% da, d *% sa));
}
fn opLighten(s: u16x16, d: u16x16, sa: u16x16, da: u16x16) u16x16 {
    return s +% d -% div255(@min(s *% da, d *% sa));
}
fn opExclusion(s: u16x16, d: u16x16, _: u16x16, _: u16x16) u16x16 {
    return s +% d -% splat16(2) *% div255(s *% d);
}
fn opDifference(s: u16x16, d: u16x16, sa: u16x16, da: u16x16) u16x16 {
    return s +% d -% splat16(2) *% div255(@min(s *% da, d *% sa));
}
fn opHardLight(s: u16x16, d: u16x16, sa: u16x16, da: u16x16) u16x16 {
    return div255(s *% inv(da) +% d *% inv(sa) +% @select(
        u16,
        (s +% s) <= sa,
        splat16(2) *% s *% d,
        sa *% da -% splat16(2) *% (sa -% s) *% (da -% d),
    ));
}
fn opOverlay(s: u16x16, d: u16x16, sa: u16x16, da: u16x16) u16x16 {
    return div255(s *% inv(da) +% d *% inv(sa) +% @select(
        u16,
        (d +% d) <= da,
        splat16(2) *% s *% d,
        sa *% da -% splat16(2) *% (sa -% s) *% (da -% d),
    ));
}

const darken = blendStage2(opDarken);
const lighten = blendStage2(opLighten);
const exclusion = blendStage2(opExclusion);
const difference = blendStage2(opDifference);
const hardLight = blendStage2(opHardLight);
const overlay = blendStage2(opOverlay);

pub fn sourceOverRgba(p: *Pipeline) void {
    const pixels = root.slice16AtXy(p.pixmap, p.dx, p.dy);
    load8888(pixels, &p.dr, &p.dg, &p.db, &p.da);
    p.r = p.r +% div255(p.dr *% inv(p.a));
    p.g = p.g +% div255(p.dg *% inv(p.a));
    p.b = p.b +% div255(p.db *% inv(p.a));
    p.a = p.a +% div255(p.da *% inv(p.a));
    store8888(p.r, p.g, p.b, p.a, pixels);

    p.nextStage();
}

pub fn sourceOverRgbaTail(p: *Pipeline) void {
    const pixels = root.sliceAtXy(p.pixmap, p.dx, p.dy);
    load8888Tail(p.tail, pixels, &p.dr, &p.dg, &p.db, &p.da);
    p.r = p.r +% div255(p.dr *% inv(p.a));
    p.g = p.g +% div255(p.dg *% inv(p.a));
    p.b = p.b +% div255(p.db *% inv(p.a));
    p.a = p.a +% div255(p.da *% inv(p.a));
    store8888Tail(p.r, p.g, p.b, p.a, p.tail, pixels);

    p.nextStage();
}

fn transform(p: *Pipeline) void {
    const ts = &p.ctx.transform;

    const x = join(p.r, p.g);
    const y = join(p.b, p.a);

    const nx = mad(x, @splat(ts.sx), mad(y, @splat(ts.kx), @splat(ts.tx)));
    const ny = mad(x, @splat(ts.ky), mad(y, @splat(ts.sy), @splat(ts.ty)));

    split(nx, &p.r, &p.g);
    split(ny, &p.b, &p.a);

    p.nextStage();
}

fn padX1(p: *Pipeline) void {
    const x = join(p.r, p.g);
    const xn = normalize16(x);
    split(xn, &p.r, &p.g);

    p.nextStage();
}

fn reflectX1(p: *Pipeline) void {
    const x = join(p.r, p.g);
    const one: f32x16 = @splat(1.0);
    const xm1 = x - one;
    const twice = floor16(xm1 * @as(f32x16, @splat(0.5)));
    const xr = normalize16(highp.absV((xm1 - (twice + twice)) - one));
    split(xr, &p.r, &p.g);

    p.nextStage();
}

fn repeatX1(p: *Pipeline) void {
    const x = join(p.r, p.g);
    const xr = normalize16(x - floor16(x));
    split(xr, &p.r, &p.g);

    p.nextStage();
}

fn gradient(p: *Pipeline) void {
    const ctx = &p.ctx.gradient;

    // N.B. The loop starts at 1 because idx 0 is the color to use before the first stop.
    const t = join(p.r, p.g);
    var idx: u16x16 = @splat(0);
    var i: usize = 1;
    while (i < ctx.len) : (i += 1) {
        const tt = ctx.t_values.items[i];
        idx +%= @select(u16, t >= @as(f32x16, @splat(tt)), splat16(1), splat16(0));
    }
    gradientLookup(ctx, idx, t, &p.r, &p.g, &p.b, &p.a);

    p.nextStage();
}

fn evenlySpaced2StopGradient(p: *Pipeline) void {
    const ctx = &p.ctx.evenly_spaced_2_stop_gradient;

    const t = join(p.r, p.g);
    roundF32ToU16(
        mad(t, @splat(ctx.factor.r), @splat(ctx.bias.r)),
        mad(t, @splat(ctx.factor.g), @splat(ctx.bias.g)),
        mad(t, @splat(ctx.factor.b), @splat(ctx.bias.b)),
        mad(t, @splat(ctx.factor.a), @splat(ctx.bias.a)),
        &p.r,
        &p.g,
        &p.b,
        &p.a,
    );

    p.nextStage();
}

fn xyToRadius(p: *Pipeline) void {
    var x = join(p.r, p.g);
    const y = join(p.b, p.a);
    x = @sqrt(x * x + y * y);
    split(x, &p.r, &p.g);
    split(y, &p.b, &p.a);

    p.nextStage();
}

// We are using u16 for index, not u32 as Skia, to simplify the code a bit.
// The gradient creation code will not allow that many stops anyway.
fn gradientLookup(
    ctx: *const root.GradientCtx,
    idx: u16x16,
    t: f32x16,
    r: *u16x16,
    g: *u16x16,
    b: *u16x16,
    a: *u16x16,
) void {
    // Most adjacent pixels share one interval. Broadcast its coefficients
    // and reserve the per-lane gather for blocks crossing a stop.
    if (@reduce(.And, idx == @as(u16x16, @splat(idx[0])))) {
        const f = ctx.factors.items[idx[0]];
        const bi = ctx.biases.items[idx[0]];
        roundF32ToU16(mad(t, @splat(f.r), @splat(bi.r)), mad(t, @splat(f.g), @splat(bi.g)), mad(t, @splat(f.b), @splat(bi.b)), mad(t, @splat(f.a), @splat(bi.a)), r, g, b, a);
        return;
    }
    var fr: f32x16 = undefined;
    var fg: f32x16 = undefined;
    var fb: f32x16 = undefined;
    var fa: f32x16 = undefined;
    var br: f32x16 = undefined;
    var bg: f32x16 = undefined;
    var bb: f32x16 = undefined;
    var ba: f32x16 = undefined;
    inline for (0..16) |k| {
        // Surprisingly, but bound checking doesn't affect the performance.
        // And since `idx` can contain any number, we should leave it in place.
        const f = ctx.factors.items[idx[k]];
        fr[k] = f.r;
        fg[k] = f.g;
        fb[k] = f.b;
        fa[k] = f.a;

        const bi = ctx.biases.items[idx[k]];
        br[k] = bi.r;
        bg[k] = bi.g;
        bb[k] = bi.b;
        ba[k] = bi.a;
    }

    roundF32ToU16(
        mad(t, fr, br),
        mad(t, fg, bg),
        mad(t, fb, bb),
        mad(t, fa, ba),
        r,
        g,
        b,
        a,
    );
}

fn roundF32ToU16(
    rf_in: f32x16,
    gf_in: f32x16,
    bf_in: f32x16,
    af_in: f32x16,
    r: *u16x16,
    g: *u16x16,
    b: *u16x16,
    a: *u16x16,
) void {
    // TODO: may produce a slightly different result to Skia
    //       affects the two_stops_linear_mirror test

    const k255: f32x16 = @splat(255.0);
    const k05: f32x16 = @splat(0.5);
    const rf = normalize16(rf_in) * k255 + k05;
    const gf = normalize16(gf_in) * k255 + k05;
    const bf = normalize16(bf_in) * k255 + k05;
    const af = af_in * k255 + k05;

    r.* = @intFromFloat(rf);
    g.* = @intFromFloat(gf);
    b.* = @intFromFloat(bf);
    a.* = saveToU16x16(af);
}

pub fn justReturn(_: *Pipeline) void {
    // Ends the loop.
}

// ---------------------------------------------------------------------------
// Load and store
// ---------------------------------------------------------------------------

fn load8888(data: *const [STAGE_WIDTH]PremultipliedColorU8, r: *u16x16, g: *u16x16, b: *u16x16, a: *u16x16) void {
    var rv: u16x16 = undefined;
    var gv: u16x16 = undefined;
    var bv: u16x16 = undefined;
    var av: u16x16 = undefined;
    inline for (0..STAGE_WIDTH) |i| {
        rv[i] = data[i].r;
        gv[i] = data[i].g;
        bv[i] = data[i].b;
        av[i] = data[i].a;
    }
    r.* = rv;
    g.* = gv;
    b.* = bv;
    a.* = av;
}

fn load8888Tail(tail: usize, data: []const PremultipliedColorU8, r: *u16x16, g: *u16x16, b: *u16x16, a: *u16x16) void {
    // Fill a dummy array with `tail` values. `tail` is always in a 1..STAGE_WIDTH-1 range.
    // This way we can reuse the `load8888` method and remove any branches.
    var tmp: [STAGE_WIDTH]PremultipliedColorU8 = undefined;
    @memset(&tmp, PremultipliedColorU8.TRANSPARENT);
    @memcpy(tmp[0..tail], data[0..tail]);
    load8888(&tmp, r, g, b, a);
}

fn store8888(r: u16x16, g: u16x16, b: u16x16, a: u16x16, data: *[STAGE_WIDTH]PremultipliedColorU8) void {
    // Interleave bytes in two shuffle levels, independent of host endianness.
    const Bytes = @Vector(16, u8);
    const pairs = comptime blk: {
        var mask: [32]i32 = undefined;
        for (0..16) |i| {
            mask[i * 2] = @intCast(i);
            mask[i * 2 + 1] = ~@as(i32, @intCast(i));
        }
        break :blk @as(@Vector(32, i32), mask);
    };
    const rg = @shuffle(u8, @as(Bytes, @truncate(r)), @as(Bytes, @truncate(g)), pairs);
    const ba = @shuffle(u8, @as(Bytes, @truncate(b)), @as(Bytes, @truncate(a)), pairs);
    const rgba = @shuffle(u16, @as(u16x16, @bitCast(rg)), @as(u16x16, @bitCast(ba)), pairs);
    std.mem.asBytes(data).* = @as(@Vector(64, u8), @bitCast(rgba));
}

fn store8888Tail(r: u16x16, g: u16x16, b: u16x16, a: u16x16, tail: usize, data: []PremultipliedColorU8) void {
    const ra: [16]u16 = r;
    const ga: [16]u16 = g;
    const ba: [16]u16 = b;
    const aa: [16]u16 = a;

    // This is better than `for i in 0..tail`, because this way the compiler
    // knows that we have only 16 steps and slices access is guarantee to be valid.
    for (0..STAGE_WIDTH) |i| {
        data[i] = PremultipliedColorU8.fromRgbaUnchecked(
            @truncate(ra[i]),
            @truncate(ga[i]),
            @truncate(ba[i]),
            @truncate(aa[i]),
        );

        if (i + 1 == tail) break;
    }
}

fn load8(data: *const [STAGE_WIDTH]u8, a: *u16x16) void {
    var av: u16x16 = undefined;
    inline for (0..STAGE_WIDTH) |i| {
        av[i] = data[i];
    }
    a.* = av;
}
