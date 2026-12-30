//! Port of tiny-skia/path/src/size.rs: `IntSize` and `Size`.
const std = @import("std");
const scalar = @import("scalar.zig");
const root = @import("root.zig");
const Rect = @import("rect.zig").Rect;
const NonZeroRect = @import("rect.zig").NonZeroRect;
const IntRect = @import("rect.zig").IntRect;

/// An integer size. Width and height are positive and non-zero.
pub const IntSize = struct {
    width: u32,
    height: u32,

    /// Creates a new `IntSize` from width and height.
    pub fn fromWh(width: u32, height: u32) ?IntSize {
        if (width == 0 or height == 0) return null;
        return .{ .width = width, .height = height };
    }

    /// Creates a new `IntSize` from values that are already known to be non-zero.
    pub fn fromWhSafe(width: u32, height: u32) IntSize {
        return .{ .width = width, .height = height };
    }

    /// Returns width and height as a tuple.
    pub fn dimensions(self: IntSize) struct { u32, u32 } {
        return .{ self.width, self.height };
    }

    /// Scales the current size by the specified factor.
    pub fn scaleBy(self: IntSize, factor: f32) ?IntSize {
        return IntSize.fromWh(
            std.math.lossyCast(u32, @round(@as(f32, @floatFromInt(self.width)) * factor)),
            std.math.lossyCast(u32, @round(@as(f32, @floatFromInt(self.height)) * factor)),
        );
    }

    /// Scales the current size to the specified size.
    pub fn scaleTo(self: IntSize, to: IntSize) IntSize {
        return sizeScale(self, to, false);
    }

    /// Scales the current size to the specified width.
    pub fn scaleToWidth(self: IntSize, new_width: u32) ?IntSize {
        const new_height = @ceil(@as(f32, @floatFromInt(new_width)) * @as(f32, @floatFromInt(self.height)) / @as(f32, @floatFromInt(self.width)));
        return IntSize.fromWh(new_width, std.math.lossyCast(u32, new_height));
    }

    /// Scales the current size to the specified height.
    pub fn scaleToHeight(self: IntSize, new_height: u32) ?IntSize {
        const new_width = @ceil(@as(f32, @floatFromInt(new_height)) * @as(f32, @floatFromInt(self.width)) / @as(f32, @floatFromInt(self.height)));
        return IntSize.fromWh(std.math.lossyCast(u32, new_width), new_height);
    }

    /// Converts into `Size`.
    pub fn toSize(self: IntSize) Size {
        return Size.fromWh(@floatFromInt(self.width), @floatFromInt(self.height)).?;
    }

    /// Converts into `IntRect` at the provided position.
    pub fn toIntRect(self: IntSize, x: i32, y: i32) ?IntRect {
        return IntRect.fromXywh(x, y, self.width, self.height);
    }
};

fn sizeScale(s1: IntSize, s2: IntSize, expand: bool) IntSize {
    const rw = std.math.lossyCast(u32, @ceil(@as(f32, @floatFromInt(s2.height)) * @as(f32, @floatFromInt(s1.width)) / @as(f32, @floatFromInt(s1.height))));
    const with_h = if (expand) rw <= s2.width else rw >= s2.width;

    if (!with_h) {
        return IntSize.fromWh(rw, s2.height).?;
    } else {
        const h = std.math.lossyCast(u32, @ceil(@as(f32, @floatFromInt(s2.width)) * @as(f32, @floatFromInt(s1.height)) / @as(f32, @floatFromInt(s1.width))));
        return IntSize.fromWh(s2.width, h).?;
    }
}

/// A size. Width and height are positive, non-zero and finite.
pub const Size = struct {
    width: f32,
    height: f32,

    /// Creates a new `Size` from width and height.
    pub fn fromWh(width: f32, height: f32) ?Size {
        return .{
            .width = scalar.nonZeroPositive(width) orelse return null,
            .height = scalar.nonZeroPositive(height) orelse return null,
        };
    }

    /// Scales the current size to the specified size.
    pub fn scaleTo(self: Size, to: Size) ?Size {
        return sizeScaleF32(self, to, false);
    }

    /// Expands the current size to the specified size.
    pub fn expandTo(self: Size, to: Size) ?Size {
        return sizeScaleF32(self, to, true);
    }

    /// Scales the current size by the specified factor.
    pub fn scaleBy(self: Size, factor: f32) ?Size {
        return Size.fromWh(self.width * factor, self.height * factor);
    }

    /// Scales the current size to the specified width.
    pub fn scaleToWidth(self: Size, new_width: f32) ?Size {
        const new_height = new_width * self.height / self.width;
        return Size.fromWh(new_width, new_height);
    }

    /// Scales the current size to the specified height.
    pub fn scaleToHeight(self: Size, new_height: f32) ?Size {
        const new_width = new_height * self.width / self.height;
        return Size.fromWh(new_width, new_height);
    }

    /// Converts into `IntSize`. Width and height are at least 1.
    pub fn toIntSize(self: Size) IntSize {
        return IntSize.fromWh(
            @max(1, std.math.lossyCast(u32, @round(self.width))),
            @max(1, std.math.lossyCast(u32, @round(self.height))),
        ).?;
    }

    /// Converts the current size to `Rect` at the provided position.
    pub fn toRect(self: Size, x: f32, y: f32) ?Rect {
        return Rect.fromXywh(x, y, self.width, self.height);
    }

    /// Converts the current size to `NonZeroRect` at the provided position.
    pub fn toNonZeroRect(self: Size, x: f32, y: f32) ?NonZeroRect {
        return NonZeroRect.fromXywh(x, y, self.width, self.height);
    }
};

/// Can fail when the products overflow, as the Rust `unwrap` would.
fn sizeScaleF32(s1: Size, s2: Size, expand: bool) ?Size {
    const rw = s2.height * s1.width / s1.height;
    const with_h = if (expand) rw <= s2.width else rw >= s2.width;
    if (!with_h) {
        return Size.fromWh(rw, s2.height);
    } else {
        const h = s2.width * s1.height / s1.width;
        return Size.fromWh(s2.width, h);
    }
}

test "IntSize" {
    try std.testing.expectEqual(@as(?IntSize, null), IntSize.fromWh(0, 0));
    try std.testing.expectEqual(@as(?IntSize, null), IntSize.fromWh(1, 0));
    try std.testing.expectEqual(@as(?IntSize, null), IntSize.fromWh(0, 1));
    const size = IntSize.fromWh(3, 4).?;
    try std.testing.expectEqual(IntRect.fromXywh(1, 2, 3, 4), size.toIntRect(1, 2));
}
