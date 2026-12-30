//! Port of tiny-skia/src/geom.rs: `ScreenIntRect` and the two extension
//! traits for `IntSize` and `IntRect`.
//!
//! `LengthU32` (a non-zero u32 in Rust) is a plain u32 here; the constructors
//! keep the width and height above zero.

const std = @import("std");
const path = @import("../path/root.zig");

const IntSize = path.IntSize;
const IntRect = path.IntRect;
const Rect = path.Rect;

/// A screen `IntRect`.
///
/// # Guarantees
///
/// - X and Y are in 0..=i32::MAX range.
/// - Width and height are in 1..=i32::MAX range.
/// - x+width and y+height does not overflow.
pub const ScreenIntRect = struct {
    x: u32,
    y: u32,
    width: u32,
    height: u32,

    /// Creates a new `ScreenIntRect`.
    pub fn fromXywh(x: u32, y: u32, width: u32, height: u32) ?ScreenIntRect {
        _ = std.math.cast(i32, x) orelse return null;
        _ = std.math.cast(i32, y) orelse return null;
        _ = std.math.cast(i32, width) orelse return null;
        _ = std.math.cast(i32, height) orelse return null;

        _ = std.math.add(u32, x, width) catch return null;
        _ = std.math.add(u32, y, height) catch return null;

        if (width == 0) return null;
        if (height == 0) return null;

        return .{
            .x = x,
            .y = y,
            .width = width,
            .height = height,
        };
    }

    /// Creates a new `ScreenIntRect` from a width and height the caller
    /// already knows are above zero.
    pub fn fromXywhSafe(x: u32, y: u32, width: u32, height: u32) ScreenIntRect {
        return .{
            .x = x,
            .y = y,
            .width = width,
            .height = height,
        };
    }

    /// Returns rect's right edge.
    ///
    /// The right edge is at least 1.
    pub fn right(self: ScreenIntRect) u32 {
        // No overflow is guaranteed by constructors.
        return self.x + self.width;
    }

    /// Returns rect's bottom edge.
    ///
    /// The bottom edge is at least 1.
    pub fn bottom(self: ScreenIntRect) u32 {
        // No overflow is guaranteed by constructors.
        return self.y + self.height;
    }

    /// Returns rect's size.
    pub fn size(self: ScreenIntRect) IntSize {
        return IntSize.fromWh(self.width, self.height).?;
    }

    /// Checks that the rect is completely includes `other` Rect.
    pub fn contains(self: ScreenIntRect, other: ScreenIntRect) bool {
        return self.x <= other.x and
            self.y <= other.y and
            self.right() >= other.right() and
            self.bottom() >= other.bottom();
    }

    /// Converts into a `IntRect`.
    pub fn toIntRect(self: ScreenIntRect) IntRect {
        // Everything is already checked by constructors.
        return IntRect.fromXywh(
            @intCast(self.x),
            @intCast(self.y),
            self.width,
            self.height,
        ).?;
    }

    /// Converts into a `Rect`.
    pub fn toRect(self: ScreenIntRect) Rect {
        // Can't fail, because `ScreenIntRect` is always valid.
        // And u32 always fits into f32.
        return Rect.fromLtrb(
            @floatFromInt(self.x),
            @floatFromInt(self.y),
            @as(f32, @floatFromInt(self.x)) + @as(f32, @floatFromInt(self.width)),
            @as(f32, @floatFromInt(self.y)) + @as(f32, @floatFromInt(self.height)),
        ).?;
    }
};

/// Extension of `IntSize`: `IntSizeExt.toScreenIntRect(size, x, y)`.
pub const IntSizeExt = struct {
    /// Converts the current size into a `IntRect` at a provided position.
    pub fn toScreenIntRect(size: IntSize, x: u32, y: u32) ScreenIntRect {
        return ScreenIntRect.fromXywh(x, y, size.width, size.height).?;
    }
};

/// Extension of `IntRect`: `IntRectExt.toScreenIntRect(rect)`.
pub const IntRectExt = struct {
    /// Converts into `ScreenIntRect`.
    ///
    /// # Checks
    ///
    /// - x >= 0
    /// - y >= 0
    pub fn toScreenIntRect(rect: IntRect) ?ScreenIntRect {
        const x = std.math.cast(u32, rect.x) orelse return null;
        const y = std.math.cast(u32, rect.y) orelse return null;
        return ScreenIntRect.fromXywh(x, y, rect.width, rect.height);
    }
};

test "ScreenIntRect from_xywh" {
    try std.testing.expectEqual(@as(?ScreenIntRect, null), ScreenIntRect.fromXywh(0, 0, 0, 0));
    try std.testing.expectEqual(@as(?ScreenIntRect, null), ScreenIntRect.fromXywh(0, 0, 1, 0));
    try std.testing.expectEqual(@as(?ScreenIntRect, null), ScreenIntRect.fromXywh(0, 0, 0, 1));

    try std.testing.expectEqual(@as(?ScreenIntRect, null), ScreenIntRect.fromXywh(0, 0, std.math.maxInt(u32), std.math.maxInt(u32)));
    try std.testing.expectEqual(@as(?ScreenIntRect, null), ScreenIntRect.fromXywh(0, 0, 1, std.math.maxInt(u32)));
    try std.testing.expectEqual(@as(?ScreenIntRect, null), ScreenIntRect.fromXywh(0, 0, std.math.maxInt(u32), 1));

    try std.testing.expectEqual(@as(?ScreenIntRect, null), ScreenIntRect.fromXywh(std.math.maxInt(u32), 0, 1, 1));
    try std.testing.expectEqual(@as(?ScreenIntRect, null), ScreenIntRect.fromXywh(0, std.math.maxInt(u32), 1, 1));

    try std.testing.expectEqual(@as(?ScreenIntRect, null), ScreenIntRect.fromXywh(std.math.maxInt(u32), std.math.maxInt(u32), std.math.maxInt(u32), std.math.maxInt(u32)));

    const r = ScreenIntRect.fromXywh(1, 2, 3, 4).?;
    try std.testing.expectEqual(@as(u32, 1), r.x);
    try std.testing.expectEqual(@as(u32, 2), r.y);
    try std.testing.expectEqual(@as(u32, 3), r.width);
    try std.testing.expectEqual(@as(u32, 4), r.height);
    try std.testing.expectEqual(@as(u32, 4), r.right());
    try std.testing.expectEqual(@as(u32, 6), r.bottom());
}
