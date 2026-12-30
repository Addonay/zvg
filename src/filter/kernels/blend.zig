//! Port of filtra_kernels/src/blend.rs: `feBlend` and `mix-blend-mode`.
//!
//! The separable and integer modes work on 16-bit lanes with wrapping arithmetic, which is exact
//! where a term overflows. The non-separable ones run in f32 on the colors scaled by the alphas.

const types = @import("../types.zig");
const simd = @import("simd.zig");

const BlendMode = types.BlendMode;
const F32x8 = simd.F32x8;
const U16x16 = simd.U16x16;
const U32x8 = simd.U32x8;
const Source = simd.Source;
const Target = simd.Target;

/// `feBlend` and `mix-blend-mode`.
pub fn blend(src: Source, backdrop: Source, dst: Target, mode: BlendMode, composite: bool) void {
    const inputs = [2]Source{ src, backdrop };

    switch (mode) {
        .color_dodge, .color_burn, .soft_light, .hue, .saturation, .color, .luminosity => {
            float(inputs, composite, dst, mode);
        },
        else => integer(inputs, composite, dst, mode),
    }
}

fn integer(inputs: [2]Source, composite: bool, dst: Target, mode: BlendMode) void {
    const backdrop_mask: U16x16 = @splat(if (composite) 0xffff else 0);
    const alpha_mask: U16x16 = @bitCast(@as(U32x8, @splat(0xffff_0000)));

    var it: simd.PixelChunks(2) = .init(inputs, dst);
    while (it.next()) |item| {
        const s = simd.Wide.load(item.inputs[0]);
        const b = simd.Wide.load(item.inputs[1]);
        const sa = s.alpha();
        const ba = b.alpha();

        // With `αs·αb` as its mixed value, the alpha channel follows the same formula as the
        // colors.
        const odd_mixed = (integerMixed(mode, s.odd, sa, b.odd, ba) & ~alpha_mask) | ((sa *% ba) & alpha_mask);
        const even = blended(s.even, sa, b.even, ba, integerMixed(mode, s.even, sa, b.even, ba), backdrop_mask);
        const odd = blended(s.odd, sa, b.odd, ba, odd_mixed, backdrop_mask);

        (simd.Wide{ .even = even, .odd = odd }).store(item.output);
    }
}

fn blended(cs: U16x16, sa: U16x16, cb: U16x16, ba: U16x16, mixed: U16x16, backdrop: U16x16) U16x16 {
    const one: U16x16 = @splat(255);
    return simd.div255((cs *% (one -% ba)) +% mixed +% ((cb *% (one -% sa)) & backdrop));
}

fn integerMixed(mode: BlendMode, cs: U16x16, sa: U16x16, cb: U16x16, ba: U16x16) U16x16 {
    return switch (mode) {
        .multiply => cs *% cb,
        .screen => cs *% ba +% cb *% sa -% cs *% cb,
        .overlay => mixedHardLight(cb, ba, cs, sa),
        .darken => @min(cs *% ba, cb *% sa),
        .lighten => @max(cs *% ba, cb *% sa),
        .hard_light => mixedHardLight(cs, sa, cb, ba),
        .difference => blk: {
            const s = cs *% ba;
            const b = cb *% sa;
            break :blk @max(s, b) -% @min(s, b);
        },
        .exclusion => cs *% ba +% cb *% sa -% simd.shl(cs *% cb, 1),
        else => cs *% ba,
    };
}

fn float(inputs: [2]Source, composite: bool, dst: Target, mode: BlendMode) void {
    const backdrop_scale: f32 = if (composite) 1.0 else 0.0;
    const scale_255 = simd.splat(255.0);
    const scale_channel = simd.splat(1.0 / 255.0);

    var it: simd.PixelChunks(2) = .init(inputs, dst);
    while (it.next()) |item| {
        const s = simd.unpack(item.inputs[0]);
        const b = simd.unpack(item.inputs[1]);
        const mixed = floatMixed(mode, s, b);
        const both = s[3] * b[3];
        const source = scale_255 - b[3];
        const backdrop = (scale_255 - s[3]) * simd.splat(backdrop_scale);

        const channel = struct {
            fn at(sc: F32x8, bc: F32x8, mc: F32x8, both_: F32x8, source_: F32x8, backdrop_: F32x8, scale: F32x8) F32x8 {
                const m = @min(@max(mc, @as(F32x8, @splat(0.0))), both_);
                return @mulAdd(F32x8, sc, source_, @mulAdd(F32x8, bc, backdrop_, m)) * scale;
            }
        }.at;

        simd.pack(.{
            channel(s[0], b[0], mixed[0], both, source, backdrop, scale_channel),
            channel(s[1], b[1], mixed[1], both, source, backdrop, scale_channel),
            channel(s[2], b[2], mixed[2], both, source, backdrop, scale_channel),
            @mulAdd(F32x8, b[3] * backdrop, scale_channel, s[3]),
        }, item.output);
    }
}

fn floatMixed(mode: BlendMode, s: [4]F32x8, b: [4]F32x8) [3]F32x8 {
    switch (mode) {
        .color_dodge => return .{
            dodge(s[0], s[3], b[0], b[3]),
            dodge(s[1], s[3], b[1], b[3]),
            dodge(s[2], s[3], b[2], b[3]),
        },
        .color_burn => return .{
            burn(s[0], s[3], b[0], b[3]),
            burn(s[1], s[3], b[1], b[3]),
            burn(s[2], s[3], b[2], b[3]),
        },
        .soft_light => {
            const both = s[3] * b[3];
            const su = simd.unpremultiply(s);
            const bu = simd.unpremultiply(b);
            return .{
                soft(su[0], bu[0]) * both,
                soft(su[1], bu[1]) * both,
                soft(su[2], bu[2]) * both,
            };
        },
        .hue => {
            const sc = scaled(s, b);
            return setLum(setSat(sc.s, sat(sc.b)), lum(sc.b), sc.bound);
        },
        .saturation => {
            const sc = scaled(s, b);
            return setLum(setSat(sc.b, sat(sc.s)), lum(sc.b), sc.bound);
        },
        .color => {
            const sc = scaled(s, b);
            return setLum(sc.s, lum(sc.b), sc.bound);
        },
        else => {
            const sc = scaled(s, b);
            return setLum(sc.b, lum(sc.s), sc.bound);
        },
    }
}

/// `αs·αb·HardLight(Cb, Cs)` in units of 255².
fn mixedHardLight(cs: U16x16, sa: U16x16, cb: U16x16, ba: U16x16) U16x16 {
    const multiply = simd.shl(cs *% cb, 1);
    const screen = sa *% ba -% simd.shl((ba -% cb) *% (sa -% cs), 1);
    const use_multiply = simd.shl(cs, 1) <= sa;

    return @select(u16, use_multiply, multiply, screen);
}

const Scaled = struct {
    s: [3]F32x8,
    b: [3]F32x8,
    bound: F32x8,
};

/// The colors scaled by the other alpha, which the non-separable functions can run on, since they
/// scale with their input when the range of colors scales with it.
fn scaled(s: [4]F32x8, b: [4]F32x8) Scaled {
    return .{
        .s = .{ s[0] * b[3], s[1] * b[3], s[2] * b[3] },
        .b = .{ b[0] * s[3], b[1] * s[3], b[2] * s[3] },
        .bound = s[3] * b[3],
    };
}

fn dodge(cs: F32x8, sa: F32x8, cb: F32x8, ba: F32x8) F32x8 {
    const both = sa * ba;
    const mixed = @select(f32, cs >= sa, both, @min(cb * sa * sa / (sa - cs), both));

    return @select(f32, cb <= simd.splat(0.0), simd.splat(0.0), mixed);
}

fn burn(cs: F32x8, sa: F32x8, cb: F32x8, ba: F32x8) F32x8 {
    const both = sa * ba;
    const raw = both - @min((ba - cb) * sa * sa / cs, both);
    const mixed = @select(f32, cs <= simd.splat(0.0), simd.splat(0.0), raw);

    return @select(f32, cb >= ba, both, mixed);
}

fn soft(s: F32x8, b: F32x8) F32x8 {
    const one = simd.splat(1.0);
    const two = simd.splat(2.0);
    const d = @select(
        f32,
        b <= simd.splat(0.25),
        @mulAdd(F32x8, @mulAdd(F32x8, b, simd.splat(16.0), simd.splat(-12.0)), b, simd.splat(4.0)) * b,
        @sqrt(b),
    );
    const darken = b - (one - two * s) * b * (one - b);
    const lighten = @mulAdd(F32x8, two * s - one, d - b, b);

    return @select(f32, s <= simd.splat(0.5), darken, lighten);
}

fn lum(c: [3]F32x8) F32x8 {
    return @mulAdd(F32x8, c[0], simd.splat(0.3), @mulAdd(F32x8, c[1], simd.splat(0.59), c[2] * simd.splat(0.11)));
}

fn sat(c: [3]F32x8) F32x8 {
    return @max(@max(c[0], c[1]), c[2]) - @min(@min(c[0], c[1]), c[2]);
}

fn setLum(color: [3]F32x8, l: F32x8, bound: F32x8) [3]F32x8 {
    const d = l - lum(color);
    const r = color[0] + d;
    const g = color[1] + d;
    const b = color[2] + d;
    const n = @min(@min(r, g), b);
    const x = @max(@max(r, g), b);
    // Both steps of `ClipColor` scale the color around `l` by a factor that is the same for every
    // component, so they combine into one scale per pixel.
    const one = simd.splat(1.0);
    const low_scale = @select(f32, n < simd.splat(0.0), l / (l - n), one);
    const high_scale = @select(f32, x > bound, (bound - l) / (x - l), one);
    const scale = low_scale * high_scale;

    return .{
        @mulAdd(F32x8, r - l, scale, l),
        @mulAdd(F32x8, g - l, scale, l),
        @mulAdd(F32x8, b - l, scale, l),
    };
}

fn setSat(color: [3]F32x8, s: F32x8) [3]F32x8 {
    const r = color[0];
    const g = color[1];
    const b = color[2];
    const n = @min(@min(r, g), b);
    const x = @max(@max(r, g), b);
    // Moving the minimum to 0 and scaling by `s / (max − min)` sets the maximum to `s` and the
    // middle component as `SetSat` does, without sorting the components.
    const scale = s / (x - n);
    const saturated = x > n;
    const zero = simd.splat(0.0);

    return .{
        @select(f32, saturated, (r - n) * scale, zero),
        @select(f32, saturated, (g - n) * scale, zero),
        @select(f32, saturated, (b - n) * scale, zero),
    };
}
