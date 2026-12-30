//! Port of tiny-skia/src/pixmap.rs: owned and borrowed premultiplied RGBA
//! buffers. PNG support is left out: the rest of zvg does not use it.
//!
//! `Pixmap` owns its bytes from a `gpa`; `PixmapRef` and `PixmapMut` are views.
//! `SubPixmapMut` is a rectangle inside a bigger buffer, with its own row stride.

const std = @import("std");
const Allocator = std.mem.Allocator;
const path = @import("../path/root.zig");
const color = @import("color.zig");
const painter = @import("painter.zig");

const Color = color.Color;
const PremultipliedColorU8 = color.PremultipliedColorU8;
const IntRect = path.IntRect;
const IntSize = path.IntSize;

/// Number of bytes per pixel.
pub const BYTES_PER_PIXEL: usize = 4;

/// A container that owns premultiplied RGBA pixels.
///
/// The data is not aligned, therefore width == stride.
pub const Pixmap = struct {
    width: u32,
    height: u32,
    data: []u8,

    /// Allocates a new pixmap.
    ///
    /// A pixmap is filled with transparent black by default, aka (0, 0, 0, 0).
    ///
    /// Zero size in an error.
    ///
    /// Pixmap's width is limited by i32::MAX/4.
    pub fn init(gpa: Allocator, width: u32, height: u32) Allocator.Error!?Pixmap {
        const isz = IntSize.fromWh(width, height) orelse return null;
        const data_len = dataLenForSize(isz.width, isz.height) orelse return null;
        const data = try gpa.alloc(u8, data_len);
        @memset(data, 0);
        return .{ .width = isz.width, .height = isz.height, .data = data };
    }

    /// Creates a new pixmap by taking ownership over an image buffer
    /// (premultiplied RGBA pixels), allocated from the same `gpa` as `deinit`.
    ///
    /// The size needs to match the data provided. On failure the caller
    /// keeps the buffer.
    ///
    /// Pixmap's width is limited by i32::MAX/4.
    pub fn fromVec(data: []u8, width: u32, height: u32) ?Pixmap {
        const isz = IntSize.fromWh(width, height) orelse return null;
        const data_len = dataLenForSize(isz.width, isz.height) orelse return null;
        if (data.len != data_len) return null;
        return .{ .width = isz.width, .height = isz.height, .data = data };
    }

    /// Frees the pixel buffer. `gpa` must be the allocator given to `init`.
    pub fn deinit(self: *Pixmap, gpa: Allocator) void {
        gpa.free(self.data);
        self.* = undefined;
    }

    /// Returns a copy of the pixmap, with its own buffer from `gpa`.
    pub fn clone(self: *const Pixmap, gpa: Allocator) Allocator.Error!Pixmap {
        return .{
            .width = self.width,
            .height = self.height,
            .data = try gpa.dupe(u8, self.data),
        };
    }

    /// Returns a container that references Pixmap's data.
    pub fn asRef(self: *const Pixmap) PixmapRef {
        return .{ .size = .{ .width = self.width, .height = self.height }, .data = self.data };
    }

    /// Returns a container that references Pixmap's data.
    pub fn asMut(self: *Pixmap) PixmapMut {
        return .{ .size = .{ .width = self.width, .height = self.height }, .data = self.data };
    }

    /// Returns pixmap's size.
    pub fn size(self: *const Pixmap) IntSize {
        return .{ .width = self.width, .height = self.height };
    }

    /// Fills the entire pixmap with a specified color.
    pub fn fill(self: *Pixmap, c: Color) void {
        var m = self.asMut();
        m.fill(c);
    }

    /// Returns the internal data.
    ///
    /// Byteorder: RGBA
    pub fn getData(self: *const Pixmap) []const u8 {
        return self.data;
    }

    /// Returns the mutable internal data.
    ///
    /// Byteorder: RGBA
    pub fn dataMut(self: *Pixmap) []u8 {
        return self.data;
    }

    /// Returns a pixel color.
    ///
    /// Returns `null` when position is out of bounds.
    pub fn pixel(self: *const Pixmap, x: u32, y: u32) ?PremultipliedColorU8 {
        return self.asRef().pixel(x, y);
    }

    /// Returns a mutable slice of pixels.
    pub fn pixelsMut(self: *Pixmap) []PremultipliedColorU8 {
        return std.mem.bytesAsSlice(PremultipliedColorU8, self.data);
    }

    /// Returns a slice of pixels.
    pub fn pixels(self: *const Pixmap) []const PremultipliedColorU8 {
        return std.mem.bytesAsSlice(PremultipliedColorU8, self.data);
    }

    /// Consumes the internal data. The caller frees it with the `gpa` the pixmap used.
    ///
    /// Byteorder: RGBA
    pub fn take(self: Pixmap) []u8 {
        return self.data;
    }

    /// Consumes the pixmap and returns the internal data as demultiplied RGBA bytes.
    ///
    /// Byteorder: RGBA
    pub fn takeDemultiplied(self: Pixmap) []u8 {
        // Demultiply alpha.
        //
        // RasterPipeline is 15% faster here, but produces slightly different results
        // due to rounding. So we stick with this method for now.
        var m = self;
        for (m.pixelsMut()) |*p| {
            const c = p.demultiply();
            p.* = PremultipliedColorU8.fromRgbaUnchecked(c.r, c.g, c.b, c.a);
        }
        return m.data;
    }

    /// Returns a copy of the pixmap that intersects the `rect`.
    ///
    /// Returns `null` when `Pixmap`'s rect doesn't contain `rect`.
    pub fn cloneRect(self: *const Pixmap, gpa: Allocator, rect: IntRect) Allocator.Error!?Pixmap {
        return self.asRef().cloneRect(gpa, rect);
    }

    // Drawing operations, in painter.zig.
    pub const fillRect = painter.pixmapFillRect;
    pub const fillPath = painter.pixmapFillPath;
    pub const strokePath = painter.pixmapStrokePath;
    pub const drawPixmap = painter.pixmapDrawPixmap;
    pub const applyMask = painter.pixmapApplyMask;
};

/// A container that references premultiplied RGBA pixels.
///
/// Can be created from `Pixmap` or from a user provided data.
///
/// The data is not aligned, therefore width == stride.
pub const PixmapRef = struct {
    size: IntSize,
    data: []const u8,

    /// Creates a new `PixmapRef` from bytes.
    ///
    /// The size must be at least `size.width() * size.height() * BYTES_PER_PIXEL`.
    /// Zero size in an error. Width is limited by i32::MAX/4.
    ///
    /// The `data` is assumed to have premultiplied RGBA pixels (byteorder: RGBA).
    pub fn fromBytes(data: []const u8, width: u32, height: u32) ?PixmapRef {
        const isz = IntSize.fromWh(width, height) orelse return null;
        const data_len = dataLenForSize(isz.width, isz.height) orelse return null;
        if (data.len < data_len) return null;
        return .{ .size = isz, .data = data };
    }

    /// Creates a new `Pixmap` from the current data.
    ///
    /// Clones the underlying data.
    pub fn toOwned(self: PixmapRef, gpa: Allocator) Allocator.Error!Pixmap {
        return .{
            .width = self.size.width,
            .height = self.size.height,
            .data = try gpa.dupe(u8, self.data),
        };
    }

    /// Returns the internal data.
    ///
    /// Byteorder: RGBA
    pub fn getData(self: PixmapRef) []const u8 {
        return self.data;
    }

    /// Returns a pixel color.
    ///
    /// Returns `null` when position is out of bounds.
    pub fn pixel(self: PixmapRef, x: u32, y: u32) ?PremultipliedColorU8 {
        const idx = std.math.add(u32, std.math.mul(u32, self.size.width, y) catch return null, x) catch return null;
        const px = self.pixels();
        if (idx >= px.len) return null;
        return px[idx];
    }

    /// Returns a slice of pixels.
    pub fn pixels(self: PixmapRef) []const PremultipliedColorU8 {
        return std.mem.bytesAsSlice(PremultipliedColorU8, self.data);
    }

    /// Returns a copy of the pixmap that intersects the `rect`.
    ///
    /// Returns `null` when `Pixmap`'s rect doesn't contain `rect`.
    pub fn cloneRect(self: PixmapRef, gpa: Allocator, rect: IntRect) Allocator.Error!?Pixmap {
        const self_rect = IntRect.fromXywh(0, 0, self.size.width, self.size.height) orelse return null;
        const r = self_rect.intersect(rect) orelse return null;
        var new = (try Pixmap.init(gpa, r.width, r.height)) orelse return null;
        {
            const old_pixels = self.pixels();
            var new_mut = new.asMut();
            const new_pixels = new_mut.pixelsMut();
            // TODO: optimize
            var y: u32 = 0;
            while (y < r.height) : (y += 1) {
                var x: u32 = 0;
                while (x < r.width) : (x += 1) {
                    const old_idx = (y + @as(u32, @intCast(r.y))) * self.size.width + (x + @as(u32, @intCast(r.x)));
                    const new_idx = y * r.width + x;
                    new_pixels[new_idx] = old_pixels[old_idx];
                }
            }
        }
        return new;
    }
};

/// A container that references mutable premultiplied RGBA pixels.
///
/// Can be created from `Pixmap` or from a user provided data.
///
/// The data is not aligned, therefore width == stride.
pub const PixmapMut = struct {
    size: IntSize,
    data: []u8,

    /// Creates a new `PixmapMut` from bytes.
    ///
    /// The size must be at least `size.width() * size.height() * BYTES_PER_PIXEL`.
    /// Zero size in an error. Width is limited by i32::MAX/4.
    ///
    /// The `data` is assumed to have premultiplied RGBA pixels (byteorder: RGBA).
    pub fn fromBytes(data: []u8, width: u32, height: u32) ?PixmapMut {
        const isz = IntSize.fromWh(width, height) orelse return null;
        const data_len = dataLenForSize(isz.width, isz.height) orelse return null;
        if (data.len < data_len) return null;
        return .{ .size = isz, .data = data };
    }

    /// Creates a new `Pixmap` from the current data.
    ///
    /// Clones the underlying data.
    pub fn toOwned(self: PixmapMut, gpa: Allocator) Allocator.Error!Pixmap {
        return .{
            .width = self.size.width,
            .height = self.size.height,
            .data = try gpa.dupe(u8, self.data),
        };
    }

    /// Returns a container that references Pixmap's data.
    pub fn asRef(self: *const PixmapMut) PixmapRef {
        return .{ .size = self.size, .data = self.data };
    }

    /// Fills the entire pixmap with a specified color.
    pub fn fill(self: *PixmapMut, c: Color) void {
        const pc = c.premultiply().toColorU8();
        for (self.pixelsMut()) |*p| {
            p.* = pc;
        }
    }

    /// Returns the mutable internal data.
    ///
    /// Byteorder: RGBA
    pub fn dataMut(self: *PixmapMut) []u8 {
        return self.data;
    }

    /// Returns a mutable slice of pixels.
    pub fn pixelsMut(self: *PixmapMut) []PremultipliedColorU8 {
        return std.mem.bytesAsSlice(PremultipliedColorU8, self.data);
    }

    /// Creates `SubPixmapMut` that contains the whole `PixmapMut`.
    pub fn asSubpixmap(self: *PixmapMut) SubPixmapMut {
        return .{
            .size = self.size,
            .real_width = self.size.width,
            .data = self.data,
        };
    }

    // Drawing operations, in painter.zig.
    pub const fillRect = painter.mutFillRect;
    pub const fillPath = painter.mutFillPath;
    pub const strokePath = painter.mutStrokePath;
    pub const drawPixmap = painter.mutDrawPixmap;
    pub const applyMask = painter.mutApplyMask;

    /// Returns a mutable reference to the pixmap region that intersects the `rect`.
    ///
    /// Returns `null` when `Pixmap`'s rect doesn't contain `rect`.
    pub fn subpixmap(self: *PixmapMut, rect: IntRect) ?SubPixmapMut {
        const self_rect = IntRect.fromXywh(0, 0, self.size.width, self.size.height) orelse return null;
        const r = self_rect.intersect(rect) orelse return null;
        const row_bytes = @as(usize, self.size.width) * BYTES_PER_PIXEL;
        const offset = @as(usize, @intCast(r.top())) * row_bytes + @as(usize, @intCast(r.left())) * BYTES_PER_PIXEL;
        return .{
            .size = .{ .width = r.width, .height = r.height },
            .real_width = self.size.width,
            .data = self.data[offset..],
        };
    }
};

/// A `PixmapMut` subregion.
///
/// Unlike `PixmapMut`, contains `real_width` which references the parent `PixmapMut` width.
/// This way we can operate on a `PixmapMut` subregion without reallocations.
/// Primarily required because of `DrawTiler`.
///
/// We cannot implement it in `PixmapMut` directly, because it will brake `fill`, `data_mut`
/// `pixels_mut` and other similar methods.
/// This is because `SubPixmapMut.data` references more "data" than it actually allowed to access.
/// On the other hand, `PixmapMut.data` can access all it's data and it's stored linearly.
pub const SubPixmapMut = struct {
    data: []u8,
    size: IntSize,
    real_width: usize,

    /// Returns a mutable slice of pixels.
    pub fn pixelsMut(self: *SubPixmapMut) []PremultipliedColorU8 {
        return std.mem.bytesAsSlice(PremultipliedColorU8, self.data);
    }
};

/// Returns storage size required by pixel array, or `null` when the size
/// does not fit. Pixmap's maximum row bytes must fit in 31 bits.
fn dataLenForSize(width: u32, height: u32) ?usize {
    // min_row_bytes
    const w_i32 = std.math.cast(i32, width) orelse return null;
    const row_bytes_i32 = std.math.mul(i32, w_i32, @intCast(BYTES_PER_PIXEL)) catch return null;
    const row_bytes: usize = @intCast(row_bytes_i32);
    if (row_bytes == 0) return null;
    // compute_data_len
    const h = std.math.sub(u32, height, 1) catch return null;
    const h_bytes = std.math.mul(usize, @as(usize, h), row_bytes) catch return null;
    const w_bytes = std.math.mul(usize, @as(usize, width), BYTES_PER_PIXEL) catch return null;
    return std.math.add(usize, h_bytes, w_bytes) catch null;
}

test "pixmap data length" {
    try std.testing.expectEqual(@as(?usize, 16), dataLenForSize(2, 2));
    try std.testing.expectEqual(@as(?usize, null), dataLenForSize(0x7FFF_FFFF, 1));
}
