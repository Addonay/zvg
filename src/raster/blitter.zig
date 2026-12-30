//! Port of tiny-skia/src/blitter.rs.
//!
//! A `Blitter` writes pixels into memory. It is a type-erased context pointer
//! plus a vtable of the `blit*` functions. Each blitter sets the functions it
//! has; the others keep the default, which is `unreachable`, as in Rust. The
//! coordinates passed to the blit calls are in destination pixel space.

const geom = @import("geom.zig");
const alpha_runs = @import("alpha_runs.zig");

pub const ScreenIntRect = geom.ScreenIntRect;
pub const AlphaRun = alpha_runs.AlphaRun;

/// Mask is used to describe alpha bitmaps.
pub const Mask = struct {
    image: [2]u8,
    bounds: ScreenIntRect,
    row_bytes: u32,
};

/// The type-erased blitter: `ctx` is the blitter's own state.
pub const Blitter = struct {
    ctx: *anyopaque,
    vtable: *const VTable,

    /// The functions a blitter provides. The defaults are the Rust default
    /// methods, which panic when called.
    pub const VTable = struct {
        blitH: *const fn (ctx: *anyopaque, x: u32, y: u32, width: u32) void = unreachableBlitH,
        blitAntiH: *const fn (ctx: *anyopaque, x: u32, y: u32, antialias: []u8, runs: []AlphaRun) void = unreachableBlitAntiH,
        blitV: *const fn (ctx: *anyopaque, x: u32, y: u32, height: u32, alpha: u8) void = unreachableBlitV,
        blitAntiH2: *const fn (ctx: *anyopaque, x: u32, y: u32, alpha0: u8, alpha1: u8) void = unreachableBlitAntiH2,
        blitAntiV2: *const fn (ctx: *anyopaque, x: u32, y: u32, alpha0: u8, alpha1: u8) void = unreachableBlitAntiV2,
        blitRect: *const fn (ctx: *anyopaque, rect: *const ScreenIntRect) void = unreachableBlitRect,
        blitMask: *const fn (ctx: *anyopaque, mask: *const Mask, clip: *const ScreenIntRect) void = unreachableBlitMask,
    };

    /// Blits a horizontal run of one or more pixels.
    pub fn blitH(self: Blitter, x: u32, y: u32, width: u32) void {
        self.vtable.blitH(self.ctx, x, y, width);
    }

    /// Blits a horizontal run of antialiased pixels.
    ///
    /// runs[] is a *sparse* zero-terminated run-length encoding of spans of constant alpha values.
    /// The runs[] and antialias[] work together to represent long runs of pixels with the same
    /// alphas. The runs[] contains the number of pixels with the same alpha, and antialias[]
    /// contain the coverage value for that number of pixels. The runs array is zero terminated,
    /// and has enough entries for each pixel plus one. An entry in the runs array holds the
    /// number of pixels (np) that have the same alpha; the next np is found np entries away.
    /// The runs and antialias arrays are coupled by index.
    pub fn blitAntiH(self: Blitter, x: u32, y: u32, antialias: []u8, runs: []AlphaRun) void {
        self.vtable.blitAntiH(self.ctx, x, y, antialias, runs);
    }

    /// Blits a vertical run of pixels with a constant alpha value.
    pub fn blitV(self: Blitter, x: u32, y: u32, height: u32, alpha: u8) void {
        self.vtable.blitV(self.ctx, x, y, height, alpha);
    }

    pub fn blitAntiH2(self: Blitter, x: u32, y: u32, alpha0: u8, alpha1: u8) void {
        self.vtable.blitAntiH2(self.ctx, x, y, alpha0, alpha1);
    }

    pub fn blitAntiV2(self: Blitter, x: u32, y: u32, alpha0: u8, alpha1: u8) void {
        self.vtable.blitAntiV2(self.ctx, x, y, alpha0, alpha1);
    }

    /// Blits a solid rectangle one or more pixels wide.
    pub fn blitRect(self: Blitter, rect: *const ScreenIntRect) void {
        self.vtable.blitRect(self.ctx, rect);
    }

    /// Blits a pattern of pixels defined by a rectangle-clipped mask.
    pub fn blitMask(self: Blitter, mask: *const Mask, clip: *const ScreenIntRect) void {
        self.vtable.blitMask(self.ctx, mask, clip);
    }
};

fn unreachableBlitH(ctx: *anyopaque, x: u32, y: u32, width: u32) void {
    _ = ctx;
    _ = x;
    _ = y;
    _ = width;
    unreachable;
}

fn unreachableBlitAntiH(ctx: *anyopaque, x: u32, y: u32, antialias: []u8, runs: []AlphaRun) void {
    _ = ctx;
    _ = x;
    _ = y;
    _ = antialias;
    _ = runs;
    unreachable;
}

fn unreachableBlitV(ctx: *anyopaque, x: u32, y: u32, height: u32, alpha: u8) void {
    _ = ctx;
    _ = x;
    _ = y;
    _ = height;
    _ = alpha;
    unreachable;
}

fn unreachableBlitAntiH2(ctx: *anyopaque, x: u32, y: u32, alpha0: u8, alpha1: u8) void {
    _ = ctx;
    _ = x;
    _ = y;
    _ = alpha0;
    _ = alpha1;
    unreachable;
}

fn unreachableBlitAntiV2(ctx: *anyopaque, x: u32, y: u32, alpha0: u8, alpha1: u8) void {
    _ = ctx;
    _ = x;
    _ = y;
    _ = alpha0;
    _ = alpha1;
    unreachable;
}

fn unreachableBlitRect(ctx: *anyopaque, rect: *const ScreenIntRect) void {
    _ = ctx;
    _ = rect;
    unreachable;
}

fn unreachableBlitMask(ctx: *anyopaque, mask: *const Mask, clip: *const ScreenIntRect) void {
    _ = ctx;
    _ = mask;
    _ = clip;
    unreachable;
}
