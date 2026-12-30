//! Port of resvg/crates/svgtypes/src/points.rs.

const std = @import("std");
const Stream = @import("stream.zig").Stream;
const number = @import("number.zig");

/// A pull-based [`<list-of-points>`] parser.
///
/// Use it for the `points` attribute of the `polygon` and `polyline` elements.
///
/// Stops on a first invalid character. Follows the same rules as paths parser.
///
/// If data contains an odd number of coordinates - the last one will be ignored.
/// As SVG spec states.
/// It doesn't validate that there are more than two coordinate pairs,
/// which is required by the SVG spec.
///
/// ```
/// use svgtypes::PointsParser;
///
/// let mut p = PointsParser::from("10 20 30 40");
/// assert_eq!(p.next(), Some((10.0, 20.0)));
/// assert_eq!(p.next(), Some((30.0, 40.0)));
/// assert_eq!(p.next(), None);
/// ```
///
/// [`<list-of-points>`]: https://www.w3.org/TR/SVG11/shapes.html#PointsBNF
pub const PointsParser = struct {
    s: Stream,

    pub fn init(text: []const u8) PointsParser {
        return .{ .s = .{ .text = text } };
    }

    /// Returns the next `(x, y)` pair, or null at the end or on an error.
    pub fn next(self: *PointsParser) ?struct { f64, f64 } {
        if (self.s.atEnd()) return null;

        const x = number.parseListNumber(&self.s) catch return null;
        const y = number.parseListNumber(&self.s) catch return null;
        return .{ x, y };
    }
};

test "points" {
    var parser = PointsParser.init("10 20 30 40");
    const first = parser.next().?;
    try std.testing.expectEqual(@as(f64, 10.0), first[0]);
    try std.testing.expectEqual(@as(f64, 20.0), first[1]);
    const second = parser.next().?;
    try std.testing.expectEqual(@as(f64, 30.0), second[0]);
    try std.testing.expectEqual(@as(f64, 40.0), second[1]);
    try std.testing.expect(parser.next() == null);
}

test "points odd count" {
    var parser = PointsParser.init("10 20 30 40 50");
    _ = parser.next().?;
    _ = parser.next().?;
    try std.testing.expect(parser.next() == null);
}
