//! Port of resvg/crates/svgtypes/src/directional_position.rs.

const std = @import("std");
const Error = @import("error.zig").Error;
const Stream = @import("stream.zig").Stream;
const Length = @import("length.zig").Length;
const LengthUnit = @import("length.zig").LengthUnit;

/// List of all SVG directional positions.
pub const DirectionalPosition = enum {
    /// The `top` position.
    top,
    /// The `center` position.
    center,
    /// The `bottom` position.
    bottom,
    /// The `right` position.
    right,
    /// The `left` position.
    left,

    /// Checks whether the value can be a horizontal position.
    pub fn isHorizontal(self: DirectionalPosition) bool {
        return self == .center or self == .left or self == .right;
    }

    /// Checks whether the value can be a vertical position.
    pub fn isVertical(self: DirectionalPosition) bool {
        return self == .center or self == .top or self == .bottom;
    }

    /// The Rust `From<DirectionalPosition> for Length` conversion.
    pub fn toLength(self: DirectionalPosition) Length {
        return switch (self) {
            .left, .top => Length.init(0.0, .percent),
            .right, .bottom => Length.init(100.0, .percent),
            .center => Length.init(50.0, .percent),
        };
    }

    pub fn fromStr(text: []const u8) Error!DirectionalPosition {
        return Stream.parseAll(DirectionalPosition, text, Stream.parseDirectionalPosition);
    }
};

/// Parses a directional position [`left`, `center`, `right`, `bottom`, `top`] from the stream.
pub fn parseDirectionalPosition(self: *Stream) Error!DirectionalPosition {
    self.skipSpaces();
    const ident = self.consumeAsciiIdent();
    if (std.mem.eql(u8, ident, "left")) return .left;
    if (std.mem.eql(u8, ident, "right")) return .right;
    if (std.mem.eql(u8, ident, "top")) return .top;
    if (std.mem.eql(u8, ident, "bottom")) return .bottom;
    if (std.mem.eql(u8, ident, "center")) return .center;
    return error.InvalidValue;
}

test "directional position" {
    try std.testing.expectEqual(DirectionalPosition.left, try DirectionalPosition.fromStr("left"));
    try std.testing.expectEqual(DirectionalPosition.right, try DirectionalPosition.fromStr("right"));
    try std.testing.expectEqual(DirectionalPosition.center, try DirectionalPosition.fromStr("center"));
    try std.testing.expectEqual(DirectionalPosition.top, try DirectionalPosition.fromStr("top"));
    try std.testing.expectEqual(DirectionalPosition.bottom, try DirectionalPosition.fromStr("bottom"));
    try std.testing.expectEqual(DirectionalPosition.bottom, try DirectionalPosition.fromStr("bottom "));

    var s1 = Stream{ .text = "left," };
    try std.testing.expectEqual(DirectionalPosition.left, try parseDirectionalPosition(&s1));
    var s2 = Stream{ .text = "left ," };
    try std.testing.expectEqual(DirectionalPosition.left, try parseDirectionalPosition(&s2));
    var s3 = Stream{ .text = "left center" };
    try std.testing.expectEqual(DirectionalPosition.left, try parseDirectionalPosition(&s3));
    var s4 = Stream{ .text = "something" };
    try std.testing.expectError(error.InvalidValue, parseDirectionalPosition(&s4));
}
