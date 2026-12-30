//! Port of resvg/crates/svgtypes/src/paint_order.rs.

const std = @import("std");
const Error = @import("error.zig").Error;
const trimUnicode = @import("stream.zig").trimUnicode;

/// [`paint-order`] property variants.
///
/// [`paint-order`]: https://www.w3.org/TR/SVG2/painting.html#PaintOrder
pub const PaintOrderKind = enum {
    fill,
    stroke,
    markers,
};

/// Representation of the [`paint-order`] property.
///
/// [`paint-order`]: https://www.w3.org/TR/SVG2/painting.html#PaintOrder
pub const PaintOrder = struct {
    /// The order.
    ///
    /// Guarantee to not have duplicates.
    order: [3]PaintOrderKind,

    pub const default: PaintOrder = .{ .order = .{ .fill, .stroke, .markers } };

    /// Same as the Rust `From<[PaintOrderKind; 3]>` conversion.
    pub fn init(order: [3]PaintOrderKind) PaintOrder {
        return .{ .order = order };
    }

    pub fn fromStr(text: []const u8) Error!PaintOrder {
        var order = PaintOrder.default.order;
        const trimmed = trimUnicode(text);
        if (std.mem.eql(u8, trimmed, "normal")) return .{ .order = order };
        if (trimmed.len == 0) return error.InvalidValue;

        var it = std.mem.tokenizeAny(u8, text, " \t\n\r\x0c");
        var i: usize = 0;
        while (it.next()) |keyword| : (i += 1) {
            const kind: PaintOrderKind = if (std.mem.eql(u8, keyword, "fill"))
                .fill
            else if (std.mem.eql(u8, keyword, "stroke"))
                .stroke
            else if (std.mem.eql(u8, keyword, "markers"))
                .markers
            else
                return error.InvalidValue;

            var index: usize = i;
            while (index < 3 and order[index] != kind) index += 1;
            if (index >= 3) return error.InvalidValue;

            // Rotate `order[i..=index]` right by one.
            var j = index;
            while (j > i) : (j -= 1) order[j] = order[j - 1];
            order[i] = kind;
        }

        return .{ .order = order };
    }
};

test "paint order" {
    try std.testing.expectEqualDeep(PaintOrder.default, try PaintOrder.fromStr("normal"));
    try std.testing.expectError(error.InvalidValue, PaintOrder.fromStr("qwe"));
    try std.testing.expectError(error.InvalidValue, PaintOrder.fromStr(""));
    try std.testing.expectError(error.InvalidValue, PaintOrder.fromStr("stroke qwe"));
    try std.testing.expectError(error.InvalidValue, PaintOrder.fromStr("stroke stroke"));
    try std.testing.expectEqualDeep(PaintOrder.init(.{ .stroke, .fill, .markers }), try PaintOrder.fromStr("stroke"));
    try std.testing.expectEqualDeep(PaintOrder.init(.{ .stroke, .markers, .fill }), try PaintOrder.fromStr("stroke markers"));
    try std.testing.expectEqualDeep(PaintOrder.init(.{ .stroke, .markers, .fill }), try PaintOrder.fromStr("stroke markers fill"));
    try std.testing.expectEqualDeep(PaintOrder.init(.{ .markers, .fill, .stroke }), try PaintOrder.fromStr("markers"));
    try std.testing.expectEqualDeep(PaintOrder.init(.{ .stroke, .fill, .markers }), try PaintOrder.fromStr("  stroke\n"));
    try std.testing.expectError(error.InvalidValue, PaintOrder.fromStr("stroke stroke stroke stroke"));
    try std.testing.expectError(error.InvalidValue, PaintOrder.fromStr("stroke stroke markers"));
}

test "all paint order combinations" {
    const cases = [_]struct { []const u8, [3]PaintOrderKind }{
        .{ "fill stroke markers", .{ .fill, .stroke, .markers } },
        .{ "fill markers stroke", .{ .fill, .markers, .stroke } },
        .{ "stroke fill markers", .{ .stroke, .fill, .markers } },
        .{ "stroke markers fill", .{ .stroke, .markers, .fill } },
        .{ "markers fill stroke", .{ .markers, .fill, .stroke } },
        .{ "markers stroke fill", .{ .markers, .stroke, .fill } },
    };
    for (cases) |c| {
        try std.testing.expectEqualDeep(PaintOrder.init(c[1]), try PaintOrder.fromStr(c[0]));
    }
}
