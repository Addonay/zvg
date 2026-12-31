//! Port of tiny-skia/src/scan/path_aa.rs: the antialiased path filler.
//!
//! The path is scanned at `SCALE` times the resolution in y and x. The
//! `SuperBlitter` turns each supersampled row into partial alphas (`AlphaRuns`)
//! and blits them through the real blitter with `blitAntiH`.

const std = @import("std");
const Allocator = std.mem.Allocator;

const path_mod = @import("../../path/root.zig");
const Path = path_mod.Path;
const Rect = path_mod.Rect;
const IntRect = path_mod.IntRect;

const painter = @import("../painter.zig");
const FillRule = painter.FillRule;

const blitter_mod = @import("../blitter.zig");
const Blitter = blitter_mod.Blitter;

const alpha_runs_mod = @import("../alpha_runs.zig");
const AlphaRuns = alpha_runs_mod.AlphaRuns;

const geom = @import("../geom.zig");
const ScreenIntRect = geom.ScreenIntRect;

const math = @import("../math.zig");
const scan_path = @import("path.zig");

/// controls how much we super-sample (when we use that scan conversion)
const SUPERSAMPLE_SHIFT = 2;

const SHIFT = SUPERSAMPLE_SHIFT;
const SCALE = 1 << SHIFT;
const MASK = SCALE - 1;

/// Fills `path` with antialiasing, clipped to `clip`.
pub const Cache = @import("coverage.zig").Cache;

pub fn fillPath(
    arena: Allocator,
    path: *const Path,
    fill_rule: FillRule,
    clip: *const ScreenIntRect,
    blitter: Blitter,
) Allocator.Error!void {
    return fillCached(arena, path, fill_rule, clip, blitter, null);
}

pub fn fillCached(
    arena: Allocator,
    path: *const Path,
    fill_rule: FillRule,
    clip: *const ScreenIntRect,
    blitter: Blitter,
    cache: ?*Cache,
) Allocator.Error!void {
    // Unlike `path.bounds.to_rect()?.round_out()`,
    // this method rounds out first and then converts into a Rect.
    const r = Rect.fromLtrb(
        @floor(path.bounds.left),
        @floor(path.bounds.top),
        @ceil(path.bounds.right),
        @ceil(path.bounds.bottom),
    ) orelse return;
    const ir = r.roundOut() orelse return;

    // TODO: remove
    // If the intersection of the path bounds and the clip bounds
    // will overflow 32767 when << by SHIFT, we can't supersample,
    // so draw without antialiasing.
    const clipped_ir = ir.intersect(clip.toIntRect()) orelse return;
    if (rectOverflowsShortShift(clipped_ir, SHIFT) != 0) {
        try scan_path.fillPath(arena, path, fill_rule, clip, blitter);
        return;
    }

    // TODO: remove
    // Our antialiasing can't handle a clip larger than 32767.
    // TODO: skia actually limits the clip to 32767
    {
        const MAX_CLIP_COORD: u32 = 32767;
        if (clip.right() > MAX_CLIP_COORD or clip.bottom() > MAX_CLIP_COORD) {
            return;
        }
    }

    // TODO: SkScanClipper
    // TODO: AAA

    try fillPathImpl(arena, path, fill_rule, ir, clip, blitter, cache);
}

// Would any of the coordinates of this rectangle not fit in a short,
// when left-shifted by shift?
fn rectOverflowsShortShift(rect: IntRect, shift: i32) i32 {
    std.debug.assert(overflowsShortShift(8191, shift) == 0);
    std.debug.assert(overflowsShortShift(8192, shift) != 0);
    std.debug.assert(overflowsShortShift(32767, 0) == 0);
    std.debug.assert(overflowsShortShift(32768, 0) != 0);

    // Since we expect these to succeed, we bit-or together
    // for a tiny extra bit of speed.
    return overflowsShortShift(rect.left(), shift) |
        overflowsShortShift(rect.top(), shift) |
        overflowsShortShift(rect.right(), shift) |
        overflowsShortShift(rect.bottom(), shift);
}

fn overflowsShortShift(value: i32, shift: i32) i32 {
    const s = 16 + shift;
    return (math.leftShift(value, s) >> @as(u5, @intCast(s))) - value;
}

fn fillPathImpl(
    arena: Allocator,
    path: *const Path,
    fill_rule: FillRule,
    bounds: IntRect,
    clip: *const ScreenIntRect,
    blitter: Blitter,
    cache: ?*Cache,
) Allocator.Error!void {
    // TODO: MaskSuperBlitter

    // TODO: 15% slower than skia, find out why
    var sb = (try SuperBlitter.init(arena, bounds, clip, blitter)) orelse return; // clipped out, nothing else to do
    // Rust drops the super blitter at the end of the function, which flushes it.

    const path_contained_in_clip = if (geom.IntRectExt.toScreenIntRect(bounds)) |b|
        clip.contains(b)
    else
        // If bounds cannot be converted into ScreenIntRect,
        // the path is out of clip.
        false;

    var prepared: ?std.ArrayList(@import("../edge.zig").Edge) = null;
    if (cache) |entry| {
        if (path_contained_in_clip and bounds.width <= 128 and bounds.height <= 128 and
            bounds.x > 0 and bounds.y > 0 and bounds.right() < 4096 and bounds.bottom() < 4096)
        {
            const builder = @import("../edge_builder.zig").BasicEdgeBuilder;
            prepared = (try builder.buildEdges(arena, path, null, SHIFT)) orelse return;
            const edges = prepared.?.items[1..];
            if (edges.len <= entry.edges.len) {
                if (entry.match(edges, bounds, fill_rule)) return entry.replay(bounds, sb.runs, blitter);
                sb.record = entry;
            }
        }
    }
    defer sb.flush();
    try scan_path.fillPathImpl(
        arena,
        path,
        fill_rule,
        clip,
        bounds.top(),
        bounds.bottom(),
        SHIFT,
        path_contained_in_clip,
        prepared,
        sb.asBlitter(),
    );
}

const BaseSuperBlitter = struct {
    real_blitter: Blitter,

    /// Current y coordinate, in destination coordinates.
    curr_iy: i32,
    /// Widest row of region to be blitted, in destination coordinates.
    width: u32,
    /// Leftmost x coordinate in any row, in destination coordinates.
    left: u32,
    /// Leftmost x coordinate in any row, in supersampled coordinates.
    super_left: u32,

    /// Current y coordinate in supersampled coordinates.
    curr_y: i32,
    /// Initial y coordinate (top of bounds).
    top: i32,

    fn init(bounds: IntRect, clip_rect: *const ScreenIntRect, blitter: Blitter) ?BaseSuperBlitter {
        const inter = bounds.intersect(clip_rect.toIntRect()) orelse return null;
        const sect = geom.IntRectExt.toScreenIntRect(inter) orelse return null;
        return .{
            .real_blitter = blitter,
            .curr_iy = @as(i32, @bitCast(sect.y)) - 1,
            .width = sect.width,
            .left = sect.x,
            .super_left = sect.x << SHIFT,
            .curr_y = @as(i32, @bitCast(sect.y << SHIFT)) - 1,
            .top = @bitCast(sect.y),
        };
    }
};

const SuperBlitter = struct {
    base: BaseSuperBlitter,
    runs: AlphaRuns,
    offset_x: usize,
    record: ?*Cache = null,

    fn init(arena: Allocator, bounds: IntRect, clip_rect: *const ScreenIntRect, blitter: Blitter) Allocator.Error!?SuperBlitter {
        const base = BaseSuperBlitter.init(bounds, clip_rect, blitter) orelse return null;
        const runs_width = base.width;
        return .{
            .base = base,
            .runs = try AlphaRuns.init(arena, runs_width),
            .offset_x = 0,
        };
    }

    /// The `Blitter` view of this super blitter. The pointer must stay valid
    /// while the blitter is used.
    fn asBlitter(self: *SuperBlitter) Blitter {
        return .{ .ctx = self, .vtable = &super_blitter_vtable };
    }

    /// Once `runs` contains a complete supersampled row, flush() blits
    /// it out through the wrapped blitter.
    fn flush(self: *SuperBlitter) void {
        if (self.base.curr_iy >= self.base.top) {
            if (!self.runs.isEmpty()) {
                if (self.record) |entry| entry.record(self.base.curr_iy - self.base.top, self.runs);
                self.base.real_blitter.blitAntiH(
                    self.base.left,
                    @intCast(self.base.curr_iy),
                    self.runs.alpha,
                    self.runs.runs,
                );
                self.runs.reset(self.base.width);
                self.offset_x = 0;
            }

            self.base.curr_iy = self.base.top - 1;
        }
    }

    /// Blits a row of pixels, with location and width specified
    /// in supersampled coordinates.
    fn blitH(self: *SuperBlitter, x_in: u32, y: u32, width_in: u32) void {
        var x = x_in;
        var width = width_in;

        const iy: i32 = @bitCast(y >> SHIFT);
        std.debug.assert(iy >= self.base.curr_iy);

        // hack, until I figure out why my cubics (I think) go beyond the bounds
        if (x >= self.base.super_left) {
            x -= self.base.super_left;
        } else {
            width = x +% width;
            x = 0;
        }

        std.debug.assert(@as(i32, @bitCast(y)) >= self.base.curr_y);
        if (self.base.curr_y != @as(i32, @bitCast(y))) {
            self.offset_x = 0;
            self.base.curr_y = @bitCast(y);
        }

        if (iy != self.base.curr_iy) {
            // new scanline
            self.flush();
            self.base.curr_iy = iy;
        }

        const start = x;
        // Edges of huge shapes can end outside the row. (tiny-skia panics.)
        const stop = @min(x +| width, self.base.width << SHIFT);
        if (stop <= start) return;

        // integer-pixel-aligned ends of blit, rounded out
        var fb = start & MASK;
        var fe = stop & MASK;
        var n: i32 = (@as(i32, @bitCast(stop)) >> SHIFT) - (@as(i32, @bitCast(start)) >> SHIFT) - 1;

        if (n < 0) {
            fb = fe - fb;
            n = 0;
            fe = 0;
        } else {
            if (fb == 0) {
                n += 1;
            } else {
                fb = SCALE - fb;
            }
        }

        const max_value: u8 = @intCast(@as(u32, 1 << (8 - SHIFT)) - (((y & MASK) + 1) >> SHIFT));
        self.offset_x = self.runs.add(
            x >> SHIFT,
            coverageToPartialAlpha(fb),
            @intCast(n),
            coverageToPartialAlpha(fe),
            max_value,
            self.offset_x,
        );
    }
};

const super_blitter_vtable: Blitter.VTable = .{
    .blitH = superBlitterBlitH,
};

fn superBlitterBlitH(ctx: *anyopaque, x: u32, y: u32, width: u32) void {
    const self: *SuperBlitter = @ptrCast(@alignCast(ctx));
    self.blitH(x, y, width);
}

// coverage_to_partial_alpha() is being used by AlphaRuns, which
// *accumulates* SCALE pixels worth of "alpha" in [0,(256/SCALE)]
// to produce a final value in [0, 255] and handles clamping 256->255
// itself, with the same (alpha - (alpha >> 8)) correction as
// coverage_to_exact_alpha().
fn coverageToPartialAlpha(aa: u32) u8 {
    const shifted = aa << (8 - 2 * SHIFT);
    return @truncate(shifted);
}
