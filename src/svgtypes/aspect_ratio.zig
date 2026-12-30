//! Port of resvg/crates/svgtypes/src/aspect_ratio.rs.

const std = @import("std");
const Error = @import("error.zig").Error;
const Stream = @import("stream.zig").Stream;

/// Representation of the `align` value of the [`preserveAspectRatio`] attribute.
///
/// [`preserveAspectRatio`]: https://www.w3.org/TR/SVG2/coords.html#PreserveAspectRatioAttribute
pub const Align = enum {
    none,
    x_min_y_min,
    x_mid_y_min,
    x_max_y_min,
    x_min_y_mid,
    x_mid_y_mid,
    x_max_y_mid,
    x_min_y_max,
    x_mid_y_max,
    x_max_y_max,
};

/// Representation of the [`preserveAspectRatio`] attribute.
///
/// [`preserveAspectRatio`]: https://www.w3.org/TR/SVG2/coords.html#PreserveAspectRatioAttribute
pub const AspectRatio = struct {
    /// `<align>` value.
    @"align": Align,
    /// `<meetOrSlice>` value.
    ///
    /// - Set to `true` when `slice` value is present.
    /// - Set to `false` when `meet` value is present or value is not set at all.
    slice: bool,

    pub const default: AspectRatio = .{ .@"align" = .x_mid_y_mid, .slice = false };

    pub fn fromStr(text: []const u8) Error!AspectRatio {
        return Stream.parseAll(AspectRatio, text, parseAspectRatio);
    }
};

fn parseAspectRatio(s: *Stream) Error!AspectRatio {
    const @"align": Align = blk: {
        const ident = s.consumeAsciiIdent();
        if (std.mem.eql(u8, ident, "none")) break :blk .none;
        if (std.mem.eql(u8, ident, "xMinYMin")) break :blk .x_min_y_min;
        if (std.mem.eql(u8, ident, "xMidYMin")) break :blk .x_mid_y_min;
        if (std.mem.eql(u8, ident, "xMaxYMin")) break :blk .x_max_y_min;
        if (std.mem.eql(u8, ident, "xMinYMid")) break :blk .x_min_y_mid;
        if (std.mem.eql(u8, ident, "xMidYMid")) break :blk .x_mid_y_mid;
        if (std.mem.eql(u8, ident, "xMaxYMid")) break :blk .x_max_y_mid;
        if (std.mem.eql(u8, ident, "xMinYMax")) break :blk .x_min_y_max;
        if (std.mem.eql(u8, ident, "xMidYMax")) break :blk .x_mid_y_max;
        if (std.mem.eql(u8, ident, "xMaxYMax")) break :blk .x_max_y_max;
        return error.UnexpectedData;
    };

    s.skipSpaces();

    const ident = s.consumeAsciiIdent();
    const slice = if (ident.len == 0 or std.mem.eql(u8, ident, "meet"))
        false
    else if (std.mem.eql(u8, ident, "slice"))
        true
    else
        return error.UnexpectedData;

    return .{ .@"align" = @"align", .slice = slice };
}

test "aspect ratio" {
    try std.testing.expectEqualDeep(AspectRatio{ .@"align" = .none, .slice = false }, try AspectRatio.fromStr("none"));
    try std.testing.expectEqualDeep(AspectRatio{ .@"align" = .x_min_y_mid, .slice = false }, try AspectRatio.fromStr("xMinYMid"));
    try std.testing.expectEqualDeep(AspectRatio{ .@"align" = .x_min_y_mid, .slice = true }, try AspectRatio.fromStr("xMinYMid slice"));
    try std.testing.expectEqualDeep(AspectRatio{ .@"align" = .x_min_y_mid, .slice = false }, try AspectRatio.fromStr("xMinYMid meet"));
}

test "aspect ratio trailing data" {
    try std.testing.expectError(error.UnexpectedData, AspectRatio.fromStr("xMinYMid slice foo"));
    try std.testing.expectError(error.UnexpectedData, AspectRatio.fromStr("xMinYMid , slice"));
}
