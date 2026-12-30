//! Port of resvg/crates/svgtypes/src/length.rs.

const std = @import("std");
const Error = @import("error.zig").Error;
const Stream = @import("stream.zig").Stream;
const number = @import("number.zig");

/// List of all SVG length units.
pub const LengthUnit = enum {
    none,
    em,
    ex,
    px,
    in,
    cm,
    mm,
    pt,
    pc,
    percent,
};

const UNITS = [_]struct { []const u8, LengthUnit }{
    .{ "em", .em },
    .{ "ex", .ex },
    .{ "px", .px },
    .{ "in", .in },
    .{ "cm", .cm },
    .{ "mm", .mm },
    .{ "pt", .pt },
    .{ "pc", .pc },
    .{ "%", .percent },
};

/// Representation of the [`<length>`] type.
///
/// [`<length>`]: https://www.w3.org/TR/SVG2/types.html#InterfaceSVGLength
pub const Length = struct {
    number: f64,
    unit: LengthUnit,

    /// Constructs a new length.
    pub fn init(n: f64, unit: LengthUnit) Length {
        return .{ .number = n, .unit = unit };
    }

    /// Constructs a new length with `LengthUnit::None`.
    pub fn initNumber(n: f64) Length {
        return .{ .number = n, .unit = .none };
    }

    /// Constructs a new length with a zero number.
    ///
    /// Shorthand for: `Length::new(0.0, Unit::None)`.
    pub const zero: Length = .{ .number = 0.0, .unit = .none };

    pub const default: Length = zero;

    pub fn fromStr(text: []const u8) Error!Length {
        return Stream.parseAll(Length, text, Stream.parseLength);
    }
};

/// Parses length from the stream.
///
/// <https://www.w3.org/TR/SVG2/types.html#InterfaceSVGLength>
///
/// Suffix must be lowercase, otherwise it will be an error.
pub fn parseLength(self: *Stream) Error!Length {
    const n = try number.parseNumber(self);
    var unit: LengthUnit = .none;
    for (UNITS) |u| {
        if (self.eat(u[0])) {
            unit = u[1];
            break;
        }
    }
    return Length.init(n, unit);
}

/// Parses length from a list of lengths.
pub fn parseListLength(self: *Stream) Error!Length {
    if (self.atEnd()) return error.UnexpectedEnd;

    const l = try parseLength(self);
    self.skipSeparator();
    return l;
}

/// A pull-based [`<list-of-length>`] parser.
///
/// ```
/// use svgtypes::{Length, LengthUnit, LengthListParser};
///
/// let mut p = LengthListParser::from("10px 20% 50mm");
/// assert_eq!(p.next().unwrap().unwrap(), Length::new(10.0, LengthUnit::Px));
/// assert_eq!(p.next().unwrap().unwrap(), Length::new(20.0, LengthUnit::Percent));
/// assert_eq!(p.next().unwrap().unwrap(), Length::new(50.0, LengthUnit::Mm));
/// assert_eq!(p.next().is_none(), true);
/// ```
///
/// [`<list-of-length>`]: https://www.w3.org/TR/SVG2/types.html#InterfaceSVGLengthList
pub const LengthListParser = struct {
    s: Stream,

    pub fn init(text: []const u8) LengthListParser {
        return .{ .s = .{ .text = text } };
    }

    /// Returns the next length. After an error, the next call returns null.
    pub fn next(self: *LengthListParser) Error!?Length {
        if (self.s.atEnd()) return null;

        return parseListLength(&self.s) catch |err| {
            self.s.jumpToEnd();
            return err;
        };
    }
};

test "length units" {
    const cases = [_]struct { []const u8, Length }{
        .{ "1", Length.init(1.0, .none) },
        .{ "1em", Length.init(1.0, .em) },
        .{ "1ex", Length.init(1.0, .ex) },
        .{ "1px", Length.init(1.0, .px) },
        .{ "1in", Length.init(1.0, .in) },
        .{ "1cm", Length.init(1.0, .cm) },
        .{ "1mm", Length.init(1.0, .mm) },
        .{ "1pt", Length.init(1.0, .pt) },
        .{ "1pc", Length.init(1.0, .pc) },
        .{ "1%", Length.init(1.0, .percent) },
        .{ "1e0", Length.init(1.0, .none) },
        .{ "1.0e0", Length.init(1.0, .none) },
        .{ "1.0e0em", Length.init(1.0, .em) },
        .{ "50px ", Length.init(50.0, .px) },
    };
    for (cases) |c| {
        try std.testing.expectEqualDeep(c[1], try Length.fromStr(c[0]));
    }
}

test "parseLength stops at separators" {
    var s = Stream{ .text = "1," };
    try std.testing.expectEqualDeep(Length.init(1.0, .none), try parseLength(&s));
    var s2 = Stream{ .text = "1 ," };
    try std.testing.expectEqualDeep(Length.init(1.0, .none), try parseLength(&s2));
    var s3 = Stream{ .text = "1 1" };
    try std.testing.expectEqualDeep(Length.init(1.0, .none), try parseLength(&s3));
}

test "parseLength errors" {
    var s = Stream{ .text = "1q" };
    try std.testing.expectEqualDeep(Length.init(1.0, .none), try parseLength(&s));
    try std.testing.expectError(error.InvalidNumber, parseLength(&s));
    try std.testing.expectError(error.UnexpectedData, Length.fromStr("1mmx"));
}
