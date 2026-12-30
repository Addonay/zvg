//! Port of resvg/crates/svgtypes/src/paint.rs.

const std = @import("std");
const Color = @import("color.zig").Color;
const Error = @import("error.zig").Error;
const Stream = @import("stream.zig").Stream;
const trimUnicode = @import("stream.zig").trimUnicode;
const funciri = @import("funciri.zig");

/// Representation of the fallback part of the [`<paint>`] type.
///
/// Used by the [`Paint`] type.
///
/// [`<paint>`]: https://www.w3.org/TR/SVG2/painting.html#SpecifyingPaint
pub const PaintFallback = union(enum) {
    /// The `none` value.
    none,
    /// The `currentColor` value.
    current_color,
    /// [`<color>`] value.
    ///
    /// [`<color>`]: https://www.w3.org/TR/css-color-3/
    color: Color,
};

/// Representation of the [`<paint>`] type.
///
/// Doesn't own the data. Use only for parsing.
///
/// `<icccolor>` isn't supported.
///
/// [`<paint>`]: https://www.w3.org/TR/SVG2/painting.html#SpecifyingPaint
///
/// ```
/// use svgtypes::{Paint, PaintFallback, Color};
///
/// let paint = Paint::from_str("url(#gradient) red").unwrap();
/// assert_eq!(paint, Paint::FuncIRI("gradient",
///                                  Some(PaintFallback::Color(Color::new_rgb(255, 0, 0)))));
///
/// let paint = Paint::from_str("inherit").unwrap();
/// assert_eq!(paint, Paint::Inherit);
/// ```
pub const Paint = union(enum) {
    /// The `none` value.
    none,
    /// The `inherit` value.
    inherit,
    /// The `currentColor` value.
    current_color,
    /// [`<color>`] value.
    ///
    /// [`<color>`]: https://www.w3.org/TR/css-color-3/
    color: Color,
    /// [`<FuncIRI>`] value with an optional fallback.
    ///
    /// [`<FuncIRI>`]: https://www.w3.org/TR/SVG11/types.html#DataTypeFuncIRI
    func_iri: struct { []const u8, ?PaintFallback },
    /// The `context-fill` value.
    context_fill,
    /// The `context-stroke` value.
    context_stroke,

    /// Parses a `Paint` from a string.
    pub fn fromStr(text_in: []const u8) Error!Paint {
        const text = trimUnicode(text_in);

        if (std.mem.eql(u8, text, "none")) return .none;
        if (std.mem.eql(u8, text, "inherit")) return .inherit;
        if (std.mem.eql(u8, text, "context-fill")) return .context_fill;
        if (std.mem.eql(u8, text, "context-stroke")) return .context_stroke;
        if (std.ascii.eqlIgnoreCase(text, "currentColor")) return .current_color;

        var s = Stream{ .text = text };
        if (std.mem.startsWith(u8, text, "url(")) {
            const link = funciri.parseFuncIri(&s) catch return error.InvalidValue;

            s.skipSpaces();
            // get fallback
            if (!s.atEnd()) {
                const fallback = s.rest();
                if (std.mem.eql(u8, fallback, "none")) {
                    return .{ .func_iri = .{ link, .none } };
                } else if (std.ascii.eqlIgnoreCase(fallback, "currentColor")) {
                    return .{ .func_iri = .{ link, .current_color } };
                } else {
                    const c = try Color.fromStr(fallback);
                    return .{ .func_iri = .{ link, .{ .color = c } } };
                }
            } else {
                return .{ .func_iri = .{ link, null } };
            }
        } else {
            const c = Color.fromStr(text) catch return error.InvalidValue;
            return .{ .color = c };
        }
    }
};

test "paint parse" {
    try std.testing.expectEqualDeep(Paint.none, try Paint.fromStr("none"));
    try std.testing.expectEqualDeep(Paint.none, try Paint.fromStr("  none   "));
    try std.testing.expectEqualDeep(Paint.inherit, try Paint.fromStr(" inherit "));
    try std.testing.expectEqualDeep(Paint.current_color, try Paint.fromStr(" currentColor "));
    try std.testing.expectEqualDeep(Paint{ .color = Color.initRgb(255, 0, 0) }, try Paint.fromStr(" red "));
    try std.testing.expectEqualDeep(Paint{ .func_iri = .{ "qwe", null } }, try Paint.fromStr(" url(#qwe) "));
    try std.testing.expectEqualDeep(Paint{ .func_iri = .{ "qwe", PaintFallback.none } }, try Paint.fromStr(" url(#qwe) none "));
    try std.testing.expectEqualDeep(Paint{ .func_iri = .{ "qwe", PaintFallback.current_color } }, try Paint.fromStr(" url(#qwe) currentColor "));
    try std.testing.expectEqualDeep(Paint{ .func_iri = .{ "qwe", PaintFallback{ .color = Color.initRgb(255, 0, 0) } } }, try Paint.fromStr(" url(#qwe) red "));
    try std.testing.expectEqualDeep(Paint.current_color, try Paint.fromStr("currentcolor"));
    try std.testing.expectEqualDeep(Paint{ .func_iri = .{ "qwe", PaintFallback.current_color } }, try Paint.fromStr("url(#qwe) CURRENTCOLOR"));
}

test "paint errors" {
    try std.testing.expectError(error.InvalidValue, Paint.fromStr("qwe"));
    try std.testing.expectError(error.InvalidValue, Paint.fromStr("red icc-color(acmecmyk, 0.11, 0.48, 0.83, 0.00)"));
}
