//! Port of resvg/crates/svgtypes/src/number.rs.

const std = @import("std");
const Error = @import("error.zig").Error;
const Stream = @import("stream.zig").Stream;

/// An [SVG number](https://www.w3.org/TR/SVG2/types.html#InterfaceSVGNumber).
/// Rust's tuple field `.0` is `value` here.
pub const Number = struct {
    value: f64,

    pub fn fromStr(text: []const u8) Error!Number {
        return .{ .value = try Stream.parseAll(f64, text, Stream.parseNumber) };
    }
};

/// Parses a number or a percentage, with `100%` being 1.
pub fn parseNumberOrPercent(text: []const u8) Error!f64 {
    return Stream.parseAll(f64, text, Stream.parseNumberOrPercent);
}

fn skipSign(s: *Stream) void {
    if (s.peek()) |c| {
        if (c == '+' or c == '-') s.advance(1);
    }
}

fn skipDigits(s: *Stream) []const u8 {
    return s.takeWhile(isDigit);
}

fn isDigit(c: u8) bool {
    return c >= '0' and c <= '9';
}

/// Parses number from the stream.
///
/// This method will detect a number length and then
/// will pass a substring to the `f64::from_str` method.
///
/// <https://www.w3.org/TR/SVG2/types.html#InterfaceSVGNumber>
///
/// Returns only `InvalidNumber`.
/// Stream method `parseNumber` (see stream.zig).
pub fn parseNumber(self: *Stream) Error!f64 {
    self.skipSpaces();

    const start = self.pos;
    skipSign(self);
    _ = skipDigits(self);

    if (self.eat(".")) {
        _ = skipDigits(self);
    }

    // Without digits, `e` belongs to a unit like `em`.
    var exponent = self.*;
    if (exponent.eat("e") or exponent.eat("E")) {
        skipSign(&exponent);

        if (skipDigits(&exponent).len != 0) {
            self.* = exponent;
        }
    }

    const n = std.fmt.parseFloat(f64, self.sliceBack(start)) catch return error.InvalidNumber;
    if (!std.math.isFinite(n)) return error.InvalidNumber;
    return n;
}

/// Parses number from a list of numbers.
pub fn parseListNumber(self: *Stream) Error!f64 {
    if (self.atEnd()) return error.UnexpectedEnd;

    const n = try parseNumber(self);
    self.skipSeparator();
    return n;
}

/// A pull-based [`<list-of-numbers>`] parser.
///
/// ```
/// use svgtypes::NumberListParser;
///
/// let mut p = NumberListParser::from("10, 20 -50");
/// assert_eq!(p.next().unwrap().unwrap(), 10.0);
/// assert_eq!(p.next().unwrap().unwrap(), 20.0);
/// assert_eq!(p.next().unwrap().unwrap(), -50.0);
/// assert_eq!(p.next().is_none(), true);
/// ```
///
/// [`<list-of-numbers>`]: https://www.w3.org/TR/SVG2/types.html#InterfaceSVGNumberList
pub const NumberListParser = struct {
    s: Stream,

    pub fn init(text: []const u8) NumberListParser {
        return .{ .s = .{ .text = text } };
    }

    /// Returns the next number. After an error, the next call returns null.
    pub fn next(self: *NumberListParser) Error!?f64 {
        if (self.s.atEnd()) return null;

        return parseListNumber(&self.s) catch |err| {
            self.s.jumpToEnd();
            return err;
        };
    }
};

test "parseNumber" {
    const cases = [_]struct { text: []const u8, result: f64 }{
        .{ .text = "0", .result = 0.0 },
        .{ .text = "1", .result = 1.0 },
        .{ .text = "-1", .result = -1.0 },
        .{ .text = " -1 ", .result = -1.0 },
        .{ .text = "  1  ", .result = 1.0 },
        .{ .text = ".4", .result = 0.4 },
        .{ .text = "-.4", .result = -0.4 },
        .{ .text = "-.4text", .result = -0.4 },
        .{ .text = "-.01 text", .result = -0.01 },
        .{ .text = "-.01 4", .result = -0.01 },
        .{ .text = ".0000000000008", .result = 0.0000000000008 },
        .{ .text = "1000000000000", .result = 1000000000000.0 },
        .{ .text = "123456.123456", .result = 123456.123456 },
        .{ .text = "+10", .result = 10.0 },
        .{ .text = "1e2", .result = 100.0 },
        .{ .text = "1e+2", .result = 100.0 },
        .{ .text = "1E2", .result = 100.0 },
        .{ .text = "1e-2", .result = 0.01 },
        .{ .text = "1ex", .result = 1.0 },
        .{ .text = "1em", .result = 1.0 },
        .{ .text = "12345678901234567890", .result = 12345678901234567000.0 },
        .{ .text = "0.", .result = 0.0 },
        .{ .text = "1.3e-2", .result = 0.013 },
        .{ .text = "1e", .result = 1.0 },
        .{ .text = "1e+", .result = 1.0 },
        .{ .text = "1Em", .result = 1.0 },
    };
    for (cases) |c| {
        var s = Stream{ .text = c.text };
        try std.testing.expectEqual(c.result, try parseNumber(&s));
    }
}

test "number or percent" {
    try std.testing.expectEqual(@as(f64, 0.5), try parseNumberOrPercent("0.5"));
    try std.testing.expectEqual(@as(f64, 0.5), try parseNumberOrPercent(" 50% "));
    try std.testing.expectError(error.UnexpectedData, parseNumberOrPercent("50px"));
}

test "parseNumber errors" {
    const bad = [_][]const u8{ "q", "", "-", "+", "-q", ".", "99999999e99999999", "-99999999e99999999" };
    for (bad) |text| {
        var s = Stream{ .text = text };
        try std.testing.expectError(error.InvalidNumber, parseNumber(&s));
    }
}

test "NumberListParser" {
    var p = NumberListParser.init("10, 20 -50");
    try std.testing.expectEqual(@as(f64, 10.0), (try p.next()).?);
    try std.testing.expectEqual(@as(f64, 20.0), (try p.next()).?);
    try std.testing.expectEqual(@as(f64, -50.0), (try p.next()).?);
    try std.testing.expect((try p.next()) == null);
}
