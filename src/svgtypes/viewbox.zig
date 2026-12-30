//! Port of resvg/crates/svgtypes/src/viewbox.rs.

const std = @import("std");
const Error = @import("error.zig").Error;
const Stream = @import("stream.zig").Stream;
const number = @import("number.zig");

/// Representation of the [`<viewBox>`] type.
///
/// [`<viewBox>`]: https://www.w3.org/TR/SVG2/coords.html#ViewBoxAttribute
pub const ViewBox = struct {
    x: f64,
    y: f64,
    w: f64,
    h: f64,

    /// Creates a new `ViewBox`.
    pub fn init(x: f64, y: f64, w: f64, h: f64) ViewBox {
        return .{ .x = x, .y = y, .w = w, .h = h };
    }

    pub fn fromStr(text: []const u8) Error!ViewBox {
        return Stream.parseAll(ViewBox, text, parseViewBox);
    }
};

fn parseViewBox(s: *Stream) Error!ViewBox {
    const x = try number.parseListNumber(s);
    const y = try number.parseListNumber(s);
    const w = try number.parseListNumber(s);
    const h = try number.parseNumber(s);
    if (w <= 0.0 or h <= 0.0) return error.InvalidValue;
    return ViewBox.init(x, y, w, h);
}

test "viewbox" {
    try std.testing.expectEqualDeep(ViewBox.init(-20.0, 30.0, 100.0, 500.0), try ViewBox.fromStr("-20 30 100 500"));
}

test "viewbox errors" {
    try std.testing.expectError(error.InvalidNumber, ViewBox.fromStr("qwe"));
    try std.testing.expectError(error.InvalidValue, ViewBox.fromStr("10 20 30 0"));
    try std.testing.expectError(error.InvalidValue, ViewBox.fromStr("10 20 0 40"));
    try std.testing.expectError(error.InvalidValue, ViewBox.fromStr("10 20 0 0"));
    try std.testing.expectError(error.InvalidValue, ViewBox.fromStr("10 20 -30 0"));
    try std.testing.expectError(error.InvalidValue, ViewBox.fromStr("10 20 30 -40"));
    try std.testing.expectError(error.InvalidValue, ViewBox.fromStr("10 20 -30 -40"));
    try std.testing.expectError(error.UnexpectedData, ViewBox.fromStr("10 20 30 40 50"));
    try std.testing.expectError(error.UnexpectedData, ViewBox.fromStr("10 20 30 40,"));
}
