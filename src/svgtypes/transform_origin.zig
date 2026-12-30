//! Port of resvg/crates/svgtypes/src/transform_origin.rs.

const std = @import("std");
const DirectionalPosition = @import("directional_position.zig").DirectionalPosition;
const Stream = @import("stream.zig").Stream;
const Error = @import("error.zig").Error;
const Length = @import("length.zig").Length;
const LengthUnit = @import("length.zig").LengthUnit;

/// Representation of the [`<transform-origin>`] type.
///
/// [`<transform-origin>`]: https://drafts.csswg.org/css-transforms/#transform-origin-property
pub const TransformOrigin = struct {
    /// The x offset of the transform origin.
    x_offset: Length,
    /// The y offset of the transform origin.
    y_offset: Length,
    /// The z offset of the transform origin.
    z_offset: Length,

    /// Constructs a new transform origin.
    pub fn init(x_offset: Length, y_offset: Length, z_offset: Length) TransformOrigin {
        return .{ .x_offset = x_offset, .y_offset = y_offset, .z_offset = z_offset };
    }

    pub fn fromStr(text: []const u8) Error!TransformOrigin {
        return Stream.parseAll(TransformOrigin, text, parseTransformOrigin);
    }
};

/// One of the two positions: a length, or a keyword.
const Position = union(enum) {
    length: Length,
    directional_position: DirectionalPosition,

    fn isVertical(self: Position) bool {
        return switch (self) {
            .length => true,
            .directional_position => |dp| dp.isVertical(),
        };
    }

    fn isHorizontal(self: Position) bool {
        return switch (self) {
            .length => true,
            .directional_position => |dp| dp.isHorizontal(),
        };
    }

    /// The Rust `From<Position> for Length` conversion.
    fn toLength(self: Position) Length {
        return switch (self) {
            .length => |l| l,
            .directional_position => |dp| dp.toLength(),
        };
    }
};

fn parseTransformOrigin(s: *Stream) Error!TransformOrigin {
    const p1 = try parsePosition(s);
    s.skipSpaces();
    const p2: Position = if (s.atEnd())
        .{ .directional_position = .center }
    else
        try parsePosition(s);
    s.skipSpaces();

    const z_offset = if (s.atEnd())
        Length.init(0.0, .px)
    else
        try s.parseLength();

    if (z_offset.unit == .percent) return error.InvalidValue;

    if (p1.isHorizontal() and p2.isVertical()) {
        return TransformOrigin.init(p1.toLength(), p2.toLength(), z_offset);
    }

    // Only keywords can be in the other order.
    if (p1 == .directional_position and p2 == .directional_position) {
        const y = p1.directional_position;
        const x = p2.directional_position;
        if (x.isHorizontal() and y.isVertical()) {
            return TransformOrigin.init(x.toLength(), y.toLength(), z_offset);
        }
    }

    return error.InvalidValue;
}

fn parsePosition(s: *Stream) Error!Position {
    if (s.isNumberStart()) {
        return .{ .length = try s.parseLength() };
    } else {
        return .{ .directional_position = try s.parseDirectionalPosition() };
    }
}

test "transform origin" {
    const zero_px = Length.init(0.0, .px);
    const center = Length.init(50.0, .percent);
    try std.testing.expectEqualDeep(TransformOrigin.init(Length.init(50.0, .percent), Length.init(50.0, .percent), zero_px), try TransformOrigin.fromStr("center"));
    try std.testing.expectEqualDeep(TransformOrigin.init(Length.init(0.0, .percent), center, zero_px), try TransformOrigin.fromStr("left"));
    try std.testing.expectEqualDeep(TransformOrigin.init(Length.init(100.0, .percent), center, zero_px), try TransformOrigin.fromStr("right"));
    try std.testing.expectEqualDeep(TransformOrigin.init(center, Length.init(0.0, .percent), zero_px), try TransformOrigin.fromStr("top"));
    try std.testing.expectEqualDeep(TransformOrigin.init(center, Length.init(100.0, .percent), zero_px), try TransformOrigin.fromStr("bottom"));
    try std.testing.expectEqualDeep(TransformOrigin.init(Length.init(30.0, .px), center, zero_px), try TransformOrigin.fromStr("30px"));
    try std.testing.expectEqualDeep(TransformOrigin.init(Length.init(0.0, .percent), center, zero_px), try TransformOrigin.fromStr("center left"));
    try std.testing.expectEqualDeep(TransformOrigin.init(Length.init(0.0, .percent), center, zero_px), try TransformOrigin.fromStr("left center"));
    try std.testing.expectEqualDeep(TransformOrigin.init(center, Length.init(100.0, .percent), zero_px), try TransformOrigin.fromStr("center bottom"));
    try std.testing.expectEqualDeep(TransformOrigin.init(center, Length.init(100.0, .percent), zero_px), try TransformOrigin.fromStr("bottom center"));
    try std.testing.expectEqualDeep(TransformOrigin.init(Length.init(30.0, .percent), center, zero_px), try TransformOrigin.fromStr("30% center"));
    try std.testing.expectEqualDeep(TransformOrigin.init(center, Length.init(30.0, .percent), zero_px), try TransformOrigin.fromStr(" center 30%"));
    try std.testing.expectEqualDeep(TransformOrigin.init(Length.init(0.0, .percent), Length.init(0.0, .percent), zero_px), try TransformOrigin.fromStr("left top"));
    try std.testing.expectEqualDeep(try TransformOrigin.fromStr("center"), try TransformOrigin.fromStr("center "));
    try std.testing.expectEqualDeep(try TransformOrigin.fromStr("left top"), try TransformOrigin.fromStr("left top "));
    try std.testing.expectEqualDeep(TransformOrigin.init(Length.init(100.0, .percent), center, Length.init(3.0, .px)), try TransformOrigin.fromStr("center right 3px"));
}

test "transform origin errors" {
    try std.testing.expectError(error.InvalidValue, TransformOrigin.fromStr(""));
    try std.testing.expectError(error.InvalidValue, TransformOrigin.fromStr("some"));
    try std.testing.expectError(error.InvalidValue, TransformOrigin.fromStr("center some"));
    try std.testing.expectError(error.InvalidValue, TransformOrigin.fromStr("left right"));
    try std.testing.expectError(error.InvalidValue, TransformOrigin.fromStr("left top 3%"));
    try std.testing.expectError(error.InvalidValue, TransformOrigin.fromStr(" "));
    try std.testing.expectError(error.InvalidNumber, TransformOrigin.fromStr("-"));
    try std.testing.expectError(error.InvalidValue, TransformOrigin.fromStr("10px left"));
    try std.testing.expectError(error.InvalidValue, TransformOrigin.fromStr("top 10px"));
    try std.testing.expectError(error.InvalidValue, TransformOrigin.fromStr("30%, center"));
    try std.testing.expectError(error.UnexpectedData, TransformOrigin.fromStr("left top 3px 4px"));
    try std.testing.expectError(error.InvalidValue, TransformOrigin.fromStr("lefttop"));
}
