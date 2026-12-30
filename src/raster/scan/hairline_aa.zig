//! Port of tiny-skia/src/scan/hairline_aa.rs: antialiased hairlines.
//!
//! Each line is drawn as two rows (or columns) of partial alpha on either
//! side of its centre, with `AntiHairBlitter` choosing the blit calls for the
//! kind of line (horizontal, mostly horizontal, vertical, mostly vertical).

const std = @import("std");

const path_mod = @import("../../path/root.zig");
const Path = path_mod.Path;
const Point = path_mod.Point;
const Rect = path_mod.Rect;
const IntRect = path_mod.IntRect;

const stroker = @import("../../path/stroker.zig");
const LineCap = stroker.LineCap;

const alpha_runs_mod = @import("../alpha_runs.zig");
const AlphaRun = alpha_runs_mod.AlphaRun;
const AlphaRuns = alpha_runs_mod.AlphaRuns;

const blitter_mod = @import("../blitter.zig");
const Blitter = blitter_mod.Blitter;

const fixed_point = @import("../fixed_point.zig");
const fdot6 = fixed_point.fdot6;
const fdot8 = fixed_point.fdot8;
const fdot16 = fixed_point.fdot16;
const FDot16 = fixed_point.FDot16;
const FDot6 = fixed_point.FDot6;

const line_clipper = @import("../line_clipper.zig");
const geom = @import("../geom.zig");
const ScreenIntRect = geom.ScreenIntRect;

const hairline = @import("hairline.zig");

const FixedRect = struct {
    left: FDot16,
    top: FDot16,
    right: FDot16,
    bottom: FDot16,

    fn fromRect(src: Rect) FixedRect {
        return .{
            .left = fdot16.fromF32(src.left),
            .top = fdot16.fromF32(src.top),
            .right = fdot16.fromF32(src.right),
            .bottom = fdot16.fromF32(src.bottom),
        };
    }
};

/// Multiplies value by 0..256, and shift the result down 8
/// (i.e. return (value * alpha256) >> 8)
fn alphaMul(value: u8, alpha256: i32) u8 {
    const a: i32 = (@as(i32, value) * alpha256) >> 8;
    std.debug.assert(a >= 0 and a <= 255);
    return @truncate(@as(u32, @bitCast(a)));
}

/// Integer absolute value with Rust's `i32::abs` (panics on `i32::MIN` in debug).
fn iabs(v: i32) i32 {
    return if (v < 0) -v else v;
}

/// Fills `rect` (antialiased at its edges) into `blitter`, clipped to `clip`.
pub fn fillRect(rect_in: Rect, clip: *const ScreenIntRect, blitter: Blitter) void {
    const rect = rect_in.intersect(clip.toRect()) orelse return; // everything was clipped out

    const fr = FixedRect.fromRect(rect);
    fillFixedRect(fr, blitter);
}

fn fillFixedRect(rect: FixedRect, blitter: Blitter) void {
    fillDot8(
        fdot8.fromFdot16(rect.left),
        fdot8.fromFdot16(rect.top),
        fdot8.fromFdot16(rect.right),
        fdot8.fromFdot16(rect.bottom),
        true,
        blitter,
    );
}

fn toAlpha(a: i32) u8 {
    std.debug.assert(a >= 0 and a <= 255);
    return @truncate(@as(u32, @bitCast(a)));
}

fn toU32(v: i32) ?u32 {
    return std.math.cast(u32, v);
}

fn fillDot8(l: i32, t: i32, r: i32, b: i32, fill_inner: bool, blitter: Blitter) void {
    // check for empty now that we're in our reduced precision space
    if (l >= r or t >= b) {
        return;
    }

    var top = t >> 8;
    if (top == ((b - 1) >> 8)) {
        // just one scanline high
        doScanline(l, top, r, toAlpha(b - t - 1), blitter);
        return;
    }

    if (t & 0xFF != 0) {
        doScanline(l, top, r, toAlpha(256 - (t & 0xFF)), blitter);
        top += 1;
    }

    const bottom = b >> 8;
    const height = bottom - top;
    if (height > 0) {
        const h: u32 = @intCast(height);
        var left = l >> 8;
        if (left == ((r - 1) >> 8)) {
            // just 1-pixel wide
            // (a failed conversion is a debug assertion in Rust; it is skipped here)
            if (toU32(left)) |lu| {
                if (toU32(top)) |tu| {
                    blitter.blitV(lu, tu, h, toAlpha(r - l - 1));
                }
            }
        } else {
            if (l & 0xFF != 0) {
                if (toU32(left)) |lu| {
                    if (toU32(top)) |tu| {
                        blitter.blitV(lu, tu, h, toAlpha(256 - (l & 0xFF)));
                    }
                }

                left += 1;
            }

            const right = r >> 8;
            const width = right - left;
            if (fill_inner) {
                if (width > 0) {
                    if (toU32(left)) |lu| {
                        if (toU32(top)) |tu| {
                            const rect: ScreenIntRect = .{
                                .x = lu,
                                .y = tu,
                                .width = @intCast(width),
                                .height = h,
                            };
                            blitter.blitRect(&rect);
                        }
                    }
                }
            }

            if (r & 0xFF != 0) {
                if (toU32(right)) |ru| {
                    if (toU32(top)) |tu| {
                        blitter.blitV(ru, tu, h, toAlpha(r & 0xFF));
                    }
                }
            }
        }
    }

    if (b & 0xFF != 0) {
        doScanline(l, bottom, r, toAlpha(b & 0xFF), blitter);
    }
}

fn doScanline(l: i32, top_i: i32, r: i32, alpha: u8, blitter: Blitter) void {
    std.debug.assert(l < r);

    const top = toU32(top_i) orelse return;

    if ((l >> 8) == ((r - 1) >> 8)) {
        // 1x1 pixel
        if (toU32(l >> 8)) |left| {
            blitter.blitV(left, top, 1, alphaMul(alpha, r - l));
        }

        return;
    }

    var left = l >> 8;

    if (l & 0xFF != 0) {
        if (toU32(l >> 8)) |lu| {
            blitter.blitV(lu, top, 1, alphaMul(alpha, 256 - (l & 0xFF)));
        }

        left += 1;
    }

    const right = r >> 8;
    const width = right - left;
    if (width > 0) {
        if (toU32(left)) |lu| {
            callHlineBlitter(lu, top, @intCast(width), alpha, blitter);
        }
    }

    if (r & 0xFF != 0) {
        if (toU32(right)) |ru| {
            blitter.blitV(ru, top, 1, alphaMul(alpha, r & 0xFF));
        }
    }
}

fn callHlineBlitter(x_in: u32, y: ?u32, count_in: u32, alpha: u8, blitter: Blitter) void {
    const HLINE_STACK_BUFFER = 100;

    var runs: [HLINE_STACK_BUFFER + 1]AlphaRun = undefined;
    @memset(&runs, null);
    var aa: [HLINE_STACK_BUFFER]u8 = undefined;
    @memset(&aa, 0);

    var x = x_in;
    var count = count_in;
    while (true) {
        // In theory, we should be able to just do this once (outside of the loop),
        // since aa[] and runs[] are supposed" to be const when we call the blitter.
        // In reality, some wrapper-blitters (e.g. RgnClipBlitter) cast away that
        // constness, and modify the buffers in-place. Hence the need to be defensive
        // here and reseed the aa value.
        aa[0] = alpha;

        var n = count;
        if (n > HLINE_STACK_BUFFER) {
            n = HLINE_STACK_BUFFER;
        }

        runs[0] = if (n == 0) null else @as(u16, @intCast(n));
        runs[n] = null;
        if (y) |yy| {
            blitter.blitAntiH(x, yy, &aa, &runs);
        }
        x += n;

        if (n >= count or count == 0) {
            break;
        }

        count -= n;
    }
}

/// Strokes `path` as antialiased hairlines into `blitter`, clipped to `clip`.
pub fn strokePath(
    path: *const Path,
    line_cap: LineCap,
    clip: *const ScreenIntRect,
    blitter: Blitter,
) void {
    hairline.strokePathImpl(path, line_cap, clip, antiHairLineRgn, blitter);
}

fn antiHairLineRgn(points: []const Point, clip: ?*const ScreenIntRect, blitter: Blitter) void {
    const max: f32 = 32767.0;
    const fixed_bounds = Rect.fromLtrb(-max, -max, max, max).?;

    const clip_bounds: ?Rect = if (clip) |c| blk: {
        // We perform integral clipping later on, but we do a scalar clip first
        // to ensure that our coordinates are expressible in fixed/integers.
        //
        // antialiased hairlines can draw up to 1/2 of a pixel outside of
        // their bounds, so we need to outset the clip before calling the
        // clipper. To make the numerics safer, we outset by a whole pixel,
        // since the 1/2 pixel boundary is important to the antihair blitter,
        // we don't want to risk numerical fate by chopping on that edge.
        break :blk c.toRect().outset(1.0, 1.0);
    } else null;

    for (0..points.len - 1) |i| {
        var pts: [2]Point = .{ .{ .x = 0, .y = 0 }, .{ .x = 0, .y = 0 } };

        // We have to pre-clip the line to fit in a Fixed, so we just chop the line.
        if (!line_clipper.intersect(&.{ points[i], points[i + 1] }, &fixed_bounds, &pts)) {
            continue;
        }

        if (clip_bounds) |*cb| {
            const tmp = pts;
            if (!line_clipper.intersect(&tmp, cb, &pts)) {
                continue;
            }
        }

        const x0 = fdot6.fromF32(pts[0].x);
        const y0 = fdot6.fromF32(pts[0].y);
        const x1 = fdot6.fromF32(pts[1].x);
        const y1 = fdot6.fromF32(pts[1].y);

        if (clip) |c| {
            const left = @min(x0, x1);
            const top = @min(y0, y1);
            const right = @max(x0, x1);
            const bottom = @max(y0, y1);

            const ir = IntRect.fromLtrb(
                fdot6.floor(left) - 1,
                fdot6.floor(top) - 1,
                fdot6.ceil(right) + 1,
                fdot6.ceil(bottom) + 1,
            ) orelse return;

            if (c.toIntRect().intersect(ir) == null) {
                continue;
            }

            if (!c.toIntRect().contains(ir)) {
                const subclip: ?ScreenIntRect = if (ir.intersect(c.toIntRect())) |r| geom.IntRectExt.toScreenIntRect(r) else null;

                if (subclip) |sc| {
                    doAntiHairline(x0, y0, x1, y1, sc, blitter);
                }

                continue;
            }

            // fall through to no-clip case
        }

        doAntiHairline(x0, y0, x1, y1, null, blitter);
    }
}

const BlitterKind = enum {
    h_line,
    horish,
    v_line,
    vertish,
};

/// One of the four anti-hairline blitters. Each draws the cap and the body of
/// a line, `pos` being the x (or y) of the first pixel along the line.
const AntiHairBlitter = struct {
    kind: BlitterKind,
    blitter: Blitter,

    fn drawCap(self: AntiHairBlitter, pos: u32, f: FDot16, d: FDot16, mod64: i32) FDot16 {
        return switch (self.kind) {
            .h_line => hLineDrawCap(self.blitter, pos, f, mod64),
            .horish => horishDrawCap(self.blitter, pos, f, d, mod64),
            .v_line => vLineDrawCap(self.blitter, pos, f, d, mod64),
            .vertish => vertishDrawCap(self.blitter, pos, f, d, mod64),
        };
    }

    fn drawLine(self: AntiHairBlitter, pos: u32, stop: u32, f: FDot16, d: FDot16) FDot16 {
        return switch (self.kind) {
            .h_line => hLineDrawLine(self.blitter, pos, stop, f),
            .horish => horishDrawLine(self.blitter, pos, stop, f, d),
            .v_line => vLineDrawLine(self.blitter, pos, stop, f, d),
            .vertish => vertishDrawLine(self.blitter, pos, stop, f, d),
        };
    }
};

fn doAntiHairline(
    x0_in: FDot6,
    y0_in: FDot6,
    x1_in: FDot6,
    y1_in: FDot6,
    clip_opt_in: ?ScreenIntRect,
    blitter_in: Blitter,
) void {
    var x0 = x0_in;
    var y0 = y0_in;
    var x1 = x1_in;
    var y1 = y1_in;
    var clip_opt = clip_opt_in;

    // check for integer NaN (0x80000000) which we can't handle (can't negate it)
    // It appears typically from a huge float (inf or nan) being converted to int.
    // If we see it, just don't draw.
    if (anyBadInts(x0, y0, x1, y1) != 0) {
        return;
    }

    // The caller must clip the line to [-32767.0 ... 32767.0] ahead of time  (in dot6 format)
    std.debug.assert(fdot6.canConvertToFdot16(x0));
    std.debug.assert(fdot6.canConvertToFdot16(y0));
    std.debug.assert(fdot6.canConvertToFdot16(x1));
    std.debug.assert(fdot6.canConvertToFdot16(y1));

    if (iabs(x1 - x0) > fdot6.fromI32(511) or iabs(y1 - y0) > fdot6.fromI32(511)) {
        // instead of (x0 + x1) >> 1, we shift each separately. This is less
        // precise, but avoids overflowing the intermediate result if the
        // values are huge. A better fix might be to clip the original pts
        // directly (i.e. do the divide), so we don't spend time subdividing
        // huge lines at all.
        const hx = (x0 >> 1) + (x1 >> 1);
        const hy = (y0 >> 1) + (y1 >> 1);
        doAntiHairline(x0, y0, hx, hy, clip_opt, blitter_in);
        doAntiHairline(hx, hy, x1, y1, clip_opt, blitter_in);
        return; // we're done
    }

    var scale_start: i32 = undefined;
    var scale_stop: i32 = undefined;
    var istart: i32 = undefined;
    var istop: i32 = undefined;
    var fstart: FDot16 = undefined;
    var slope: FDot16 = undefined;
    var blitter_kind: ?BlitterKind = null;

    if (iabs(x1 - x0) > iabs(y1 - y0)) {
        // mostly horizontal

        if (x0 > x1) {
            // we want to go left-to-right
            std.mem.swap(i32, &x0, &x1);
            std.mem.swap(i32, &y0, &y1);
        }

        istart = fdot6.floor(x0);
        istop = fdot6.ceil(x1);
        fstart = fdot6.toFdot16(y0);
        if (y0 == y1) {
            // completely horizontal, take fast case
            slope = 0;
            blitter_kind = .h_line;
        } else {
            slope = fdot16.fastDiv(y1 - y0, x1 - x0);
            std.debug.assert(slope >= -fdot16.ONE and slope <= fdot16.ONE);
            fstart += (slope * (32 - (x0 & 63)) + 32) >> 6;
            blitter_kind = .horish;
        }

        std.debug.assert(istop > istart);
        if (istop - istart == 1) {
            // we are within a single pixel
            scale_start = x1 - x0;
            std.debug.assert(scale_start >= 0 and scale_start <= 64);
            scale_stop = 0;
        } else {
            scale_start = 64 - (x0 & 63);
            scale_stop = x1 & 63;
        }

        if (clip_opt) |clip0| {
            const clip = clip0.toIntRect();

            if (istart >= clip.right() or istop <= clip.left()) {
                return; // we're done
            }

            if (istart < clip.left()) {
                fstart += slope * (clip.left() - istart);
                istart = clip.left();
                scale_start = 64;
                if (istop - istart == 1) {
                    // we are within a single pixel
                    scale_start = contribution64(x1);
                    scale_stop = 0;
                }
            }

            if (istop > clip.right()) {
                istop = clip.right();
                scale_stop = 0; // so we don't draw this last column
            }

            std.debug.assert(istart <= istop);
            if (istart == istop) {
                return; // we're done
            }

            // now test if our Y values are completely inside the clip
            var top: i32 = undefined;
            var bottom: i32 = undefined;
            if (slope >= 0) {
                // T2B
                top = fdot16.floorToI32(fstart - fdot16.HALF);
                bottom = fdot16.ceilToI32(fstart + (istop - istart - 1) * slope + fdot16.HALF);
            } else {
                // B2T
                bottom = fdot16.ceilToI32(fstart + fdot16.HALF);
                top = fdot16.floorToI32(fstart + (istop - istart - 1) * slope - fdot16.HALF);
            }

            top -= 1;
            bottom += 1;

            if (top >= clip.bottom() or bottom <= clip.top()) {
                return; // we're done
            }

            if (clip.top() <= top and clip.bottom() >= bottom) {
                clip_opt = null;
            }
        }
    } else {
        // mostly vertical

        if (y0 > y1) {
            // we want to go top-to-bottom
            std.mem.swap(i32, &x0, &x1);
            std.mem.swap(i32, &y0, &y1);
        }

        istart = fdot6.floor(y0);
        istop = fdot6.ceil(y1);
        fstart = fdot6.toFdot16(x0);
        if (x0 == x1) {
            if (y0 == y1) {
                // are we zero length? nothing to do
                return; // we're done
            }

            slope = 0;
            blitter_kind = .v_line;
        } else {
            slope = fdot16.fastDiv(x1 - x0, y1 - y0);
            std.debug.assert(slope <= fdot16.ONE and slope >= -fdot16.ONE);
            fstart += ((slope * (32 - (y0 & 63)) + 32) >> 6);
            blitter_kind = .vertish;
        }

        std.debug.assert(istop > istart);
        if (istop - istart == 1) {
            // we are within a single pixel
            scale_start = y1 - y0;
            std.debug.assert(scale_start >= 0 and scale_start <= 64);
            scale_stop = 0;
        } else {
            scale_start = 64 - (y0 & 63);
            scale_stop = y1 & 63;
        }

        if (clip_opt) |clip0| {
            const clip = clip0.toIntRect();

            if (istart >= clip.bottom() or istop <= clip.top()) {
                return; // we're done
            }

            if (istart < clip.top()) {
                fstart += slope * (clip.top() - istart);
                istart = clip.top();
                scale_start = 64;
                if (istop - istart == 1) {
                    // we are within a single pixel
                    scale_start = contribution64(y1);
                    scale_stop = 0;
                }
            }
            if (istop > clip.bottom()) {
                istop = clip.bottom();
                scale_stop = 0; // so we don't draw this last row
            }

            std.debug.assert(istart <= istop);
            if (istart == istop) {
                return; // we're done
            }

            // now test if our X values are completely inside the clip
            var left: i32 = undefined;
            var right: i32 = undefined;
            if (slope >= 0) {
                // L2R
                left = fdot16.floorToI32(fstart - fdot16.HALF);
                right = fdot16.ceilToI32(fstart + (istop - istart - 1) * slope + fdot16.HALF);
            } else {
                // R2L
                right = fdot16.ceilToI32(fstart + fdot16.HALF);
                left = fdot16.floorToI32(fstart + (istop - istart - 1) * slope - fdot16.HALF);
            }

            left -= 1;
            right += 1;

            if (left >= clip.right() or right <= clip.left()) {
                return; // we're done
            }

            if (clip.left() <= left and clip.right() >= right) {
                clip_opt = null;
            }
        }
    }

    var clip_storage: RectClipBlitter = undefined;
    const blitter: Blitter = if (clip_opt) |clip| blk: {
        clip_storage = .{ .blitter = blitter_in, .clip = clip };
        break :blk clip_storage.asBlitter();
    } else blitter_in;

    const kind = blitter_kind orelse return;

    const hair_blitter: AntiHairBlitter = .{ .kind = kind, .blitter = blitter };

    std.debug.assert(istart >= 0);
    var istart_u: u32 = @bitCast(istart);

    std.debug.assert(istop >= 0);
    const istop_u: u32 = @bitCast(istop);

    fstart = hair_blitter.drawCap(istart_u, fstart, slope, scale_start);
    istart_u += 1;
    const full_spans = istop_u - istart_u - @intFromBool(scale_stop > 0);
    if (full_spans > 0) {
        fstart = hair_blitter.drawLine(istart_u, istart_u + full_spans, fstart, slope);
    }

    if (scale_stop > 0) {
        _ = hair_blitter.drawCap(istop_u - 1, fstart, slope, scale_stop);
    }
}

// returns high-bit set if x == 0x8000
fn badInt(x: i32) i32 {
    return x & -%x;
}

fn anyBadInts(a: i32, b: i32, c: i32, d: i32) i32 {
    return (badInt(a) | badInt(b) | badInt(c) | badInt(d)) >> 31;
}

// We want the fractional part of ordinate, but we want multiples of 64 to
// return 64, not 0, so we can't just say (ordinate & 63).
// We basically want to compute those bits, and if they're 0, return 64.
// We can do that w/o a branch with an extra sub and add.
fn contribution64(ordinate: FDot6) i32 {
    const result = ((ordinate - 1) & 63) + 1;
    std.debug.assert(result > 0 and result <= 64);
    return result;
}

fn hLineDrawCap(b: Blitter, x: u32, fy_in: FDot16, mod64: i32) FDot16 {
    var fy = fy_in;
    fy += fdot16.ONE / 2;
    fy = @max(fy, 0);

    const y: u32 = @intCast(fy >> 16);
    const a = i32ToAlpha(fy >> 8);

    // lower line
    var ma = fdot6.smallScale(a, mod64);
    if (ma != 0) {
        callHlineBlitter(x, y, 1, ma, b);
    }

    // upper line
    ma = fdot6.smallScale(255 - a, mod64);
    if (ma != 0) {
        callHlineBlitter(x, checkedSubOne(y), 1, ma, b);
    }

    return fy - fdot16.ONE / 2;
}

fn hLineDrawLine(b: Blitter, x: u32, stop_x: u32, fy_in: FDot16) FDot16 {
    const count = stop_x - x;
    if (count == 0) {
        return fy_in;
    }

    var fy = fy_in;
    fy += fdot16.ONE / 2;
    fy = @max(fy, 0);

    const y: u32 = @intCast(fy >> 16);
    var a = i32ToAlpha(fy >> 8);

    // lower line
    if (a != 0) {
        callHlineBlitter(x, y, count, a, b);
    }

    // upper line
    a = 255 - a;
    if (a != 0) {
        callHlineBlitter(x, checkedSubOne(y), count, a, b);
    }

    return fy - fdot16.ONE / 2;
}

fn horishDrawCap(b: Blitter, x: u32, fy_in: FDot16, dy: FDot16, mod64: i32) FDot16 {
    var fy = fy_in;
    fy += fdot16.ONE / 2;
    fy = @max(fy, 0);

    const lower_y: u32 = @intCast(fy >> 16);
    const a = i32ToAlpha(fy >> 8);
    const a0 = fdot6.smallScale(255 - a, mod64);
    const a1 = fdot6.smallScale(a, mod64);
    b.blitAntiV2(x, @max(lower_y, 1) - 1, a0, a1);

    return fy + dy - fdot16.ONE / 2;
}

fn horishDrawLine(b: Blitter, x_in: u32, stop_x: u32, fy_in: FDot16, dy: FDot16) FDot16 {
    var x = x_in;
    std.debug.assert(x < stop_x);

    var fy = fy_in;
    fy += fdot16.ONE / 2;
    while (true) {
        fy = @max(fy, 0);
        const lower_y: u32 = @intCast(fy >> 16);
        const a = i32ToAlpha(fy >> 8);
        b.blitAntiV2(x, @max(lower_y, 1) - 1, 255 - a, a);
        fy += dy;

        x += 1;
        if (x >= stop_x) {
            break;
        }
    }

    return fy - fdot16.ONE / 2;
}

fn vLineDrawCap(b: Blitter, y: u32, fx_in: FDot16, dx: FDot16, mod64: i32) FDot16 {
    std.debug.assert(dx == 0);
    var fx = fx_in;
    fx += fdot16.ONE / 2;
    fx = @max(fx, 0);

    const x: u32 = @intCast(fx >> 16);
    const a = i32ToAlpha(fx >> 8);

    var ma = fdot6.smallScale(a, mod64);
    if (ma != 0) {
        b.blitV(x, y, 1, ma);
    }

    ma = fdot6.smallScale(255 - a, mod64);
    if (ma != 0) {
        b.blitV(@max(x, 1) - 1, y, 1, ma);
    }

    return fx - fdot16.ONE / 2;
}

fn vLineDrawLine(b: Blitter, y: u32, stop_y: u32, fx_in: FDot16, dx: FDot16) FDot16 {
    std.debug.assert(dx == 0);
    const height = stop_y - y;
    if (height == 0) {
        return fx_in;
    }

    var fx = fx_in;
    fx += fdot16.ONE / 2;
    fx = @max(fx, 0);

    const x: u32 = @intCast(fx >> 16);
    var a = i32ToAlpha(fx >> 8);

    if (a != 0) {
        b.blitV(x, y, height, a);
    }

    a = 255 - a;
    if (a != 0) {
        b.blitV(@max(x, 1) - 1, y, height, a);
    }

    return fx - fdot16.ONE / 2;
}

fn vertishDrawCap(b: Blitter, y: u32, fx_in: FDot16, dx: FDot16, mod64: i32) FDot16 {
    var fx = fx_in;
    fx += fdot16.ONE / 2;
    fx = @max(fx, 0);

    const x: u32 = @intCast(fx >> 16);
    const a = i32ToAlpha(fx >> 8);
    b.blitAntiH2(
        @max(x, 1) - 1,
        y,
        fdot6.smallScale(255 - a, mod64),
        fdot6.smallScale(a, mod64),
    );

    return fx + dx - fdot16.ONE / 2;
}

fn vertishDrawLine(b: Blitter, y_in: u32, stop_y: u32, fx_in: FDot16, dx: FDot16) FDot16 {
    var y = y_in;
    std.debug.assert(y < stop_y);

    var fx = fx_in;
    fx += fdot16.ONE / 2;
    while (true) {
        fx = @max(fx, 0);
        const x: u32 = @intCast(fx >> 16);
        const a = i32ToAlpha(fx >> 8);
        b.blitAntiH2(@max(x, 1) - 1, y, 255 - a, a);
        fx += dx;

        y += 1;
        if (y >= stop_y) {
            break;
        }
    }

    return fx - fdot16.ONE / 2;
}

/// Rust `y.checked_sub(1)`.
fn checkedSubOne(y: u32) ?u32 {
    return if (y == 0) null else y - 1;
}

fn i32ToAlpha(a: i32) u8 {
    return @truncate(@as(u32, @bitCast(a)));
}

/// Clips every blit to a rectangle before passing it on.
const RectClipBlitter = struct {
    blitter: Blitter,
    clip: ScreenIntRect,

    fn asBlitter(self: *RectClipBlitter) Blitter {
        return .{ .ctx = self, .vtable = &rect_clip_vtable };
    }

    fn blitAntiH(self: *RectClipBlitter, x_in: u32, y: u32, antialias_in: []u8, runs_in: []AlphaRun) void {
        var antialias = antialias_in;
        var runs = runs_in;

        // (y - top) wraps on purpose: a y above the clip gives a large value, which fails the test.
        if (!yInRect(y, self.clip) or x_in >= self.clip.x + self.clip.width) {
            return;
        }

        var x0 = x_in;
        var x1 = x_in + computeAntiWidth(runs);

        if (x1 <= self.clip.x) {
            return;
        }

        std.debug.assert(x0 < x1);
        if (x0 < self.clip.x) {
            const dx = self.clip.x - x0;
            AlphaRuns.breakAt(antialias, runs, @intCast(dx));
            antialias = antialias[dx..];
            runs = runs[dx..];
            x0 = self.clip.x;
        }

        std.debug.assert(x0 < x1 and runs[x1 - x0] == null);
        if (x1 > self.clip.x + self.clip.width) {
            x1 = self.clip.x + self.clip.width;
            AlphaRuns.breakAt(antialias, runs, @intCast(x1 - x0));
            runs[x1 - x0] = null;
        }

        std.debug.assert(x0 < x1 and runs[x1 - x0] == null);
        std.debug.assert(computeAntiWidth(runs) == x1 - x0);

        self.blitter.blitAntiH(x0, y, antialias, runs);
    }

    fn blitV(self: *RectClipBlitter, x: u32, y: u32, height: u32, alpha: u8) void {
        // (x - left) wraps on purpose, as in blitAntiH.
        if (!xInRect(x, self.clip)) {
            return;
        }

        var y0 = y;
        var y1 = y + height;

        if (y0 < self.clip.y) {
            y0 = self.clip.y;
        }

        if (y1 > self.clip.y + self.clip.height) {
            y1 = self.clip.y + self.clip.height;
        }

        if (y0 < y1) {
            self.blitter.blitV(x, y0, y1 - y0, alpha);
        }
    }

    fn blitAntiH2(self: *RectClipBlitter, x: u32, y: u32, alpha0: u8, alpha1: u8) void {
        var a = [_]u8{ alpha0, alpha1 };
        var r = [_]AlphaRun{ 1, 1, null };
        self.blitAntiH(x, y, &a, &r);
    }

    fn blitAntiV2(self: *RectClipBlitter, x: u32, y: u32, alpha0: u8, alpha1: u8) void {
        var a0 = [_]u8{alpha0};
        var r0 = [_]AlphaRun{ 1, null };
        self.blitAntiH(x, y, &a0, &r0);

        var a1 = [_]u8{alpha1};
        var r1 = [_]AlphaRun{ 1, null };
        self.blitAntiH(x, y + 1, &a1, &r1);
    }
};

const rect_clip_vtable: Blitter.VTable = .{
    .blitAntiH = rectClipBlitAntiH,
    .blitV = rectClipBlitV,
    .blitAntiH2 = rectClipBlitAntiH2,
    .blitAntiV2 = rectClipBlitAntiV2,
};

fn rectClipBlitAntiH(ctx: *anyopaque, x: u32, y: u32, antialias: []u8, runs: []AlphaRun) void {
    const self: *RectClipBlitter = @ptrCast(@alignCast(ctx));
    self.blitAntiH(x, y, antialias, runs);
}

fn rectClipBlitV(ctx: *anyopaque, x: u32, y: u32, height: u32, alpha: u8) void {
    const self: *RectClipBlitter = @ptrCast(@alignCast(ctx));
    self.blitV(x, y, height, alpha);
}

fn rectClipBlitAntiH2(ctx: *anyopaque, x: u32, y: u32, alpha0: u8, alpha1: u8) void {
    const self: *RectClipBlitter = @ptrCast(@alignCast(ctx));
    self.blitAntiH2(x, y, alpha0, alpha1);
}

fn rectClipBlitAntiV2(ctx: *anyopaque, x: u32, y: u32, alpha0: u8, alpha1: u8) void {
    const self: *RectClipBlitter = @ptrCast(@alignCast(ctx));
    self.blitAntiV2(x, y, alpha0, alpha1);
}

fn yInRect(y: u32, rect: ScreenIntRect) bool {
    return (y -% rect.y) < rect.height;
}

fn xInRect(x: u32, rect: ScreenIntRect) bool {
    return (x -% rect.x) < rect.width;
}

fn computeAntiWidth(runs: []const AlphaRun) u32 {
    var i: usize = 0;
    var width: u32 = 0;
    while (runs[i]) |count| {
        width += count;
        i += count;
    }

    return width;
}
