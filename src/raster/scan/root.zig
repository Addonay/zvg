//! Port of tiny-skia/src/scan/mod.rs: the scan converters, and the rectangle fills.

const path_mod = @import("../../path/root.zig");
const Rect = path_mod.Rect;
const IntRect = path_mod.IntRect;

const blitter_mod = @import("../blitter.zig");
const Blitter = blitter_mod.Blitter;

const geom = @import("../geom.zig");
const ScreenIntRect = geom.ScreenIntRect;

pub const path = @import("path.zig");
pub const path_aa = @import("path_aa.zig");
pub const hairline = @import("hairline.zig");
pub const hairline_aa = @import("hairline_aa.zig");

pub fn fillRect(rect: Rect, clip: *const ScreenIntRect, blitter: Blitter) void {
    const r = rect.round() orelse return;
    fillIntRect(r, clip, blitter);
}

fn fillIntRect(rect: IntRect, clip: *const ScreenIntRect, blitter: Blitter) void {
    const r = rect.intersect(clip.toIntRect()) orelse return; // everything was clipped out

    const sr = geom.IntRectExt.toScreenIntRect(r) orelse return;

    blitter.blitRect(&sr);
}

pub fn fillRectAa(rect: Rect, clip: *const ScreenIntRect, blitter: Blitter) void {
    hairline_aa.fillRect(rect, clip, blitter);
}
