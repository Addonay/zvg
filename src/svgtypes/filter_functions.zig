//! Port of resvg/crates/svgtypes/src/filter_functions.rs.

const std = @import("std");
const Error = @import("error.zig").Error;
const Stream = @import("stream.zig").Stream;
const trimUnicode = @import("stream.zig").trimUnicode;
const Length = @import("length.zig").Length;
const LengthUnit = @import("length.zig").LengthUnit;
const Angle = @import("angle.zig").Angle;
const AngleUnit = @import("angle.zig").AngleUnit;
const Color = @import("color.zig").Color;
const length = @import("length.zig");
const number = @import("number.zig");
const funciri = @import("funciri.zig");

/// Representation of the [`<filter-function>`] | [`<url>`] type.
///
/// Note that [`Length`] values in this union do not contain % values.
/// They are disallowed by the spec.
///
/// [`<filter-function>`]: https://www.w3.org/TR/filter-effects-1/#filter-functions
/// [`<url>`]: https://www.w3.org/TR/filter-effects-1/#typedef-filter-url
pub const FilterValue = union(enum) {
    /// Cannot be negative and/or have a percentage units.
    blur: Length,
    drop_shadow: struct {
        /// `currentColor` will be resolved as `None`,
        /// because it should be processed in the same way.
        color: ?Color,
        /// Cannot have a percentage units.
        dx: Length,
        /// Cannot have a percentage units.
        dy: Length,
        /// Cannot be negative and/or have a percentage units.
        std_dev: Length,
    },
    /// Normalized value. Cannot be negative.
    brightness: f64,
    /// Normalized value. Cannot be negative.
    contrast: f64,
    /// Normalized value. Cannot be negative.
    grayscale: f64,
    hue_rotate: Angle,
    /// Normalized value. Cannot be negative.
    invert: f64,
    /// Normalized value. Cannot be negative.
    opacity: f64,
    /// Normalized value. Cannot be negative.
    sepia: f64,
    /// Normalized value. Cannot be negative.
    saturate: f64,
    /// Cannot be empty.
    url: []const u8,
};

/// A pull-based [`<filter-value-list>`] parser.
///
/// When value is set to `none`, the parser will return `None` immediately.
/// Meaning that an empty string and `none` will produce the same results.
///
/// [`<filter-value-list>`]: https://www.w3.org/TR/filter-effects-1/#typedef-filter-value-list
pub const FilterValueListParser = struct {
    stream: Stream,

    pub fn init(text: []const u8) FilterValueListParser {
        const t = if (std.mem.eql(u8, trimUnicode(text), "none")) "" else text;
        return .{ .stream = .{ .text = t } };
    }

    /// Returns the next value. After an error, the next call returns null.
    pub fn next(self: *FilterValueListParser) Error!?FilterValue {
        self.stream.skipSpaces();
        if (self.stream.atEnd()) return null;

        return parseFilterValue(&self.stream) catch |err| {
            self.stream.jumpToEnd();
            return err;
        };
    }
};

fn parseFilterValue(self: *Stream) Error!FilterValue {
    if (std.mem.startsWith(u8, self.rest(), "url(")) {
        return .{ .url = try funciri.parseFuncIri(self) };
    }

    const name = self.consumeAsciiIdent();
    try self.expect("(");
    self.skipSpaces();
    const is_empty = self.peek() == ')';

    const value: FilterValue = if (std.mem.eql(u8, name, "blur"))
        if (is_empty) .{ .blur = Length.zero } else .{ .blur = try parseFilterPositiveLength(self) }
    else if (std.mem.eql(u8, name, "drop-shadow"))
        try parseDropShadowFunc(self)
    else if (std.mem.eql(u8, name, "hue-rotate"))
        if (is_empty) .{ .hue_rotate = Angle.init(0.0, .degrees) } else .{ .hue_rotate = try parseFilterAngle(self) }
    else if (std.mem.eql(u8, name, "brightness"))
        .{ .brightness = try parseGenericColorFunc(self) }
    else if (std.mem.eql(u8, name, "contrast"))
        .{ .contrast = try parseGenericColorFunc(self) }
    else if (std.mem.eql(u8, name, "grayscale"))
        .{ .grayscale = try parseGenericColorFunc(self) }
    else if (std.mem.eql(u8, name, "invert"))
        .{ .invert = try parseGenericColorFunc(self) }
    else if (std.mem.eql(u8, name, "opacity"))
        .{ .opacity = try parseGenericColorFunc(self) }
    else if (std.mem.eql(u8, name, "saturate"))
        .{ .saturate = try parseGenericColorFunc(self) }
    else if (std.mem.eql(u8, name, "sepia"))
        .{ .sepia = try parseGenericColorFunc(self) }
    else
        return error.UnexpectedData;

    self.skipSpaces();
    try self.expect(")");
    return value;
}

/// Eats `currentColor` if it is next. Otherwise leaves the stream as it is.
fn eatCurrentColor(s: *Stream) bool {
    const start = s.*;
    const is_current_color = std.ascii.eqlIgnoreCase(s.consumeAsciiIdent(), "currentColor");
    if (!is_current_color) s.* = start;
    return is_current_color;
}

fn parseDropShadowFunc(s: *Stream) Error!FilterValue {
    // Color can be set before and after lengths.
    var color: ?Color = null;
    var is_current_color = false;
    if (s.tryParseColor()) |c| {
        color = c;
        s.skipSpaces();
    } else if (eatCurrentColor(s)) {
        is_current_color = true;
        s.skipSpaces();
    }

    // Offset is the only mandatory value.
    const dx = try parseFilterLength(s);
    s.skipSpaces();
    const dy = try parseFilterLength(s);
    s.skipSpaces();

    // std_dev is optional
    var std_dev = Length.zero;
    if (s.isNumberStart()) {
        std_dev = try parseFilterPositiveLength(s);
        s.skipSpaces();
    }

    // Try to parse a color after length, if it wasn't set before.
    if (color == null and !is_current_color) {
        if (s.tryParseColor()) |c| {
            color = c;
            s.skipSpaces();
        } else {
            _ = eatCurrentColor(s);
        }
    }

    return .{ .drop_shadow = .{
        .color = color,
        .dx = dx,
        .dy = dy,
        .std_dev = std_dev,
    } };
}

fn parseGenericColorFunc(s: *Stream) Error!f64 {
    if (s.peek() == ')') return 1.0;

    const value = try s.parseNumberOrPercent();
    if (value < 0.0) return error.InvalidValue;
    return value;
}

fn parseFilterLength(s: *Stream) Error!Length {
    const value = try length.parseLength(s);
    if (value.unit == .percent) return error.InvalidValue;
    return value;
}

fn parseFilterPositiveLength(s: *Stream) Error!Length {
    const value = try parseFilterLength(s);
    if (value.number < 0.0) return error.InvalidValue;
    return value;
}

/// Just like a normal angle, but units are mandatory.
fn parseFilterAngle(s: *Stream) Error!Angle {
    const n = try number.parseNumber(s);
    const unit: AngleUnit = if (s.parseAngleUnit()) |u|
        u
    else if (n == 0.0)
        // Only zero value allowed to be unit-less.
        .degrees
    else
        return error.InvalidValue;
    return Angle.init(n, unit);
}

fn expectFilter(text: []const u8, expected: FilterValue) !void {
    var p = FilterValueListParser.init(text);
    const got = (try p.next()) orelse return error.TestExpectedValue;
    try std.testing.expectEqualDeep(expected, got);
    try std.testing.expect((try p.next()) == null);
}

fn expectFilterErr(text: []const u8, err: Error) !void {
    var p = FilterValueListParser.init(text);
    try std.testing.expectError(err, p.next());
    try std.testing.expect((try p.next()) == null);
}

test "filter functions" {
    var empty = FilterValueListParser.init("");
    try std.testing.expect((try empty.next()) == null);
    var none = FilterValueListParser.init("none");
    try std.testing.expect((try none.next()) == null);

    try expectFilter("blur()", .{ .blur = Length.zero });
    try expectFilter("blur(2)", .{ .blur = Length.init(2.0, .none) });
    try expectFilter("blur(2mm)", .{ .blur = Length.init(2.0, .mm) });
    try expectFilterErr("blur(2%)", error.InvalidValue);
    try expectFilterErr("blur(-1)", error.InvalidValue);
    {
        var p = FilterValueListParser.init("blur(1 2)");
        try std.testing.expectError(error.UnexpectedData, p.next());
        try std.testing.expect((try p.next()) == null);
    }
    try expectFilter("brightness()", .{ .brightness = 1.0 });
    try expectFilter("brightness(2)", .{ .brightness = 2.0 });
    try expectFilter("brightness(50%)", .{ .brightness = 0.5 });
    try expectFilterErr("brightness(-1)", error.InvalidValue);
    try expectFilterErr("brightness(2mm)", error.UnexpectedData);
    try expectFilterErr("drop-shadow()", error.InvalidNumber);
    try expectFilter("drop-shadow(2 3)", .{ .drop_shadow = .{
        .color = null,
        .dx = Length.initNumber(2.0),
        .dy = Length.initNumber(3.0),
        .std_dev = Length.zero,
    } });
    try expectFilter("drop-shadow(red 2 3)", .{ .drop_shadow = .{
        .color = Color.initRgb(255, 0, 0),
        .dx = Length.initNumber(2.0),
        .dy = Length.initNumber(3.0),
        .std_dev = Length.zero,
    } });
    try expectFilter("drop-shadow(2 3 red)", .{ .drop_shadow = .{
        .color = Color.initRgb(255, 0, 0),
        .dx = Length.initNumber(2.0),
        .dy = Length.initNumber(3.0),
        .std_dev = Length.zero,
    } });
    try expectFilter("drop-shadow(currentcolor 2 3)", .{ .drop_shadow = .{
        .color = null,
        .dx = Length.initNumber(2.0),
        .dy = Length.initNumber(3.0),
        .std_dev = Length.zero,
    } });
    try expectFilter("drop-shadow(2 3 currentColor)", .{ .drop_shadow = .{
        .color = null,
        .dx = Length.initNumber(2.0),
        .dy = Length.initNumber(3.0),
        .std_dev = Length.zero,
    } });
    try expectFilter("drop-shadow(red 2 3 4)", .{ .drop_shadow = .{
        .color = Color.initRgb(255, 0, 0),
        .dx = Length.initNumber(2.0),
        .dy = Length.initNumber(3.0),
        .std_dev = Length.initNumber(4.0),
    } });
    try expectFilterErr("drop-shadow(red 2 3 4 red)", error.UnexpectedData);
    try expectFilterErr("drop-shadow(currentColor 2 3 4 currentColor)", error.UnexpectedData);
    try expectFilterErr("drop-shadow(2% 3% 4%)", error.InvalidValue);
    try expectFilter("drop-shadow(-1 -2 3)", .{ .drop_shadow = .{
        .color = null,
        .dx = Length.initNumber(-1.0),
        .dy = Length.initNumber(-2.0),
        .std_dev = Length.initNumber(3.0),
    } });
    try expectFilterErr("hue-rotate(45)", error.InvalidValue);
    try expectFilter("url(#qwe)", .{ .url = "qwe" });
    {
        var p = FilterValueListParser.init("blur() blur()");
        try std.testing.expectEqualDeep(FilterValue{ .blur = Length.zero }, (try p.next()).?);
        try std.testing.expectEqualDeep(FilterValue{ .blur = Length.zero }, (try p.next()).?);
    }
    {
        var p = FilterValueListParser.init("blur() contrast(1)");
        try std.testing.expectEqualDeep(FilterValue{ .blur = Length.zero }, (try p.next()).?);
        try std.testing.expectEqualDeep(FilterValue{ .contrast = 1.0 }, (try p.next()).?);
    }
    {
        var p = FilterValueListParser.init("blur() none");
        try std.testing.expectEqualDeep(FilterValue{ .blur = Length.zero }, (try p.next()).?);
        try std.testing.expectError(error.UnexpectedEnd, p.next());
    }
    try expectFilter("blur(-0)", .{ .blur = Length.zero });
    try expectFilterErr("drop-shadow(1 2 -3)", error.InvalidValue);
    {
        var p = FilterValueListParser.init("url('#a') blur() url( \"#b\" )");
        try std.testing.expectEqualDeep(FilterValue{ .url = "a" }, (try p.next()).?);
        try std.testing.expectEqualDeep(FilterValue{ .blur = Length.zero }, (try p.next()).?);
        try std.testing.expectEqualDeep(FilterValue{ .url = "b" }, (try p.next()).?);
    }
}
