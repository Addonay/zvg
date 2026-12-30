//! Port of resvg/crates/svgtypes/src/transform.rs.

const std = @import("std");
const Error = @import("error.zig").Error;
const Stream = @import("stream.zig").Stream;
const number = @import("number.zig");

/// Representation of the [`<transform>`] type.
///
/// [`<transform>`]: https://www.w3.org/TR/SVG2/coords.html#InterfaceSVGTransform
pub const Transform = struct {
    a: f64,
    b: f64,
    c: f64,
    d: f64,
    e: f64,
    f: f64,

    /// Constructs a new transform.
    pub fn init(a: f64, b: f64, c: f64, d: f64, e: f64, f: f64) Transform {
        return .{ .a = a, .b = b, .c = c, .d = d, .e = e, .f = f };
    }

    /// The identity transform, which is also the Rust `Default`.
    pub const default: Transform = init(1.0, 0.0, 0.0, 1.0, 0.0, 0.0);

    pub fn fromStr(text: []const u8) Error!Transform {
        var tokens = TransformListParser.init(text);
        var ts = Transform.default;
        while (try tokens.next()) |token| {
            switch (token) {
                .matrix => |m| {
                    ts = multiply(&ts, &init(m.a, m.b, m.c, m.d, m.e, m.f));
                },
                .translate => |t| {
                    ts = multiply(&ts, &init(1.0, 0.0, 0.0, 1.0, t.tx, t.ty));
                },
                .scale => |s| {
                    ts = multiply(&ts, &init(s.sx, 0.0, 0.0, s.sy, 0.0, 0.0));
                },
                .rotate => |r| {
                    const v = r.angle * (std.math.pi / 180.0);
                    const a = @cos(v);
                    const b = @sin(v);
                    const c = -b;
                    const d = a;
                    ts = multiply(&ts, &init(a, b, c, d, 0.0, 0.0));
                },
                .skew_x => |s| {
                    const c = @tan(s.angle * (std.math.pi / 180.0));
                    ts = multiply(&ts, &init(1.0, 0.0, c, 1.0, 0.0, 0.0));
                },
                .skew_y => |s| {
                    const b = @tan(s.angle * (std.math.pi / 180.0));
                    ts = multiply(&ts, &init(1.0, b, 0.0, 1.0, 0.0, 0.0));
                },
            }
        }
        return ts;
    }
};

/// Transform list token.
pub const TransformListToken = union(enum) {
    matrix: struct { a: f64, b: f64, c: f64, d: f64, e: f64, f: f64 },
    translate: struct { tx: f64, ty: f64 },
    scale: struct { sx: f64, sy: f64 },
    rotate: struct { angle: f64 },
    skew_x: struct { angle: f64 },
    skew_y: struct { angle: f64 },
};

/// A pull-based [`<transform-list>`] parser.
///
/// Most of the `Error` types can occur.
///
/// There are no separate `rotate(<rotate-angle> <cx> <cy>)` type.
/// It will be automatically split into three `Transform` tokens:
/// `translate(<cx> <cy>) rotate(<rotate-angle>) translate(-<cx> -<cy>)`.
/// Just like the spec is stated.
///
/// ```
/// use svgtypes::{TransformListParser, TransformListToken};
///
/// let mut p = TransformListParser::from("scale(2) translate(10, -20)");
/// assert_eq!(p.next().unwrap().unwrap(), TransformListToken::Scale { sx: 2.0, sy: 2.0 } );
/// assert_eq!(p.next().unwrap().unwrap(), TransformListToken::Translate { tx: 10.0, ty: -20.0 } );
/// assert_eq!(p.next().is_none(), true);
/// ```
///
/// [`<transform-list>`]: https://www.w3.org/TR/SVG11/shapes.html#PointsBNF
pub const TransformListParser = struct {
    stream: Stream,
    rotate_ts: ?struct { f64, f64 },
    last_angle: ?f64,

    pub fn init(text: []const u8) TransformListParser {
        return .{
            .stream = .{ .text = text },
            .rotate_ts = null,
            .last_angle = null,
        };
    }

    /// Returns the next token. After an error, the next call returns null.
    pub fn next(self: *TransformListParser) Error!?TransformListToken {
        if (self.last_angle) |a| {
            self.last_angle = null;
            return .{ .rotate = .{ .angle = a } };
        }

        if (self.rotate_ts) |ts| {
            self.rotate_ts = null;
            return .{ .translate = .{ .tx = -ts[0], .ty = -ts[1] } };
        }

        self.stream.skipSpaces();
        // empty attribute is still a valid value
        if (self.stream.atEnd()) return null;

        return parseNext(self) catch |err| {
            self.stream.jumpToEnd();
            return err;
        };
    }
};

fn parseNext(self: *TransformListParser) Error!TransformListToken {
    const s = &self.stream;
    const name = s.consumeAsciiIdent();
    s.skipSpaces();
    try s.expect("(");

    const t: TransformListToken = if (std.mem.eql(u8, name, "matrix")) blk: {
        const a = try number.parseListNumber(s);
        const b = try number.parseListNumber(s);
        const c = try number.parseListNumber(s);
        const d = try number.parseListNumber(s);
        const e = try number.parseListNumber(s);
        const f = try number.parseListNumber(s);
        break :blk .{ .matrix = .{ .a = a, .b = b, .c = c, .d = d, .e = e, .f = f } };
    } else if (std.mem.eql(u8, name, "translate")) blk: {
        const x = try number.parseListNumber(s);
        s.skipSpaces();
        // 'If <ty> is not provided, it is assumed to be zero.'
        const y: f64 = if (s.peek() == ')') 0.0 else try number.parseListNumber(s);
        break :blk .{ .translate = .{ .tx = x, .ty = y } };
    } else if (std.mem.eql(u8, name, "scale")) blk: {
        const x = try number.parseListNumber(s);
        s.skipSpaces();
        // 'If <sy> is not provided, it is assumed to be equal to <sx>.'
        const y: f64 = if (s.peek() == ')') x else try number.parseListNumber(s);
        break :blk .{ .scale = .{ .sx = x, .sy = y } };
    } else if (std.mem.eql(u8, name, "rotate")) blk: {
        const a = try number.parseListNumber(s);
        s.skipSpaces();
        if (s.peek() != ')') {
            // 'If optional parameters <cx> and <cy> are supplied, the rotate is about the
            // point (cx, cy). The operation represents the equivalent of the following
            // specification:
            // translate(<cx>, <cy>) rotate(<rotate-angle>) translate(-<cx>, -<cy>).'
            const cx = try number.parseListNumber(s);
            const cy = try number.parseListNumber(s);
            self.rotate_ts = .{ cx, cy };
            self.last_angle = a;
            break :blk .{ .translate = .{ .tx = cx, .ty = cy } };
        } else {
            break :blk .{ .rotate = .{ .angle = a } };
        }
    } else if (std.mem.eql(u8, name, "skewX")) blk: {
        break :blk .{ .skew_x = .{ .angle = try number.parseListNumber(s) } };
    } else if (std.mem.eql(u8, name, "skewY")) blk: {
        break :blk .{ .skew_y = .{ .angle = try number.parseListNumber(s) } };
    } else {
        return error.UnexpectedData;
    };

    s.skipSpaces();
    try s.expect(")");
    s.skipSeparator();
    return t;
}

// Kept out of line in Rust (`#[inline(never)]`); plain Zig does the same job.
fn multiply(ts1: *const Transform, ts2: *const Transform) Transform {
    return .{
        .a = ts1.a * ts2.a + ts1.c * ts2.b,
        .b = ts1.b * ts2.a + ts1.d * ts2.b,
        .c = ts1.a * ts2.c + ts1.c * ts2.d,
        .d = ts1.b * ts2.c + ts1.d * ts2.d,
        .e = ts1.a * ts2.e + ts1.c * ts2.f + ts1.e,
        .f = ts1.b * ts2.e + ts1.d * ts2.f + ts1.f,
    };
}

fn expectTransform(expected: [6]f64, ts: Transform) !void {
    try std.testing.expectEqualSlices(f64, &expected, &[6]f64{ ts.a, ts.b, ts.c, ts.d, ts.e, ts.f });
}

test "transform parse" {
    try expectTransform(.{ 1, 0, 0, 1, 10, 20 }, try Transform.fromStr("matrix(1 0 0 1 10 20)"));
    try expectTransform(.{ 1, 0, 0, 1, 10, 20 }, try Transform.fromStr("translate(10 20)"));
    try expectTransform(.{ 2, 0, 0, 3, 0, 0 }, try Transform.fromStr("scale(2 3)"));
    try expectTransform(.{ 0.8660254037844387, 0.49999999999999994, -0.49999999999999994, 0.8660254037844387, 0, 0 }, try Transform.fromStr("rotate(30)"));
    try expectTransform(.{ 0.8660254037844387, 0.49999999999999994, -0.49999999999999994, 0.8660254037844387, 11.339745962155611, -2.3205080756887746 }, try Transform.fromStr("rotate(30 10 20)"));
    try expectTransform(.{ 1, 0, 0, 1, 10, 20 }, try Transform.fromStr("translate(10 15) translate(0 5)"));
    try expectTransform(.{ 2, 0, 0, 2, 10, 0 }, try Transform.fromStr("translate(10) scale(2)"));
    try expectTransform(.{ 2, 0, 1.9999999999999998, 2, 25, 215 }, try Transform.fromStr("translate(25 215) scale(2) skewX(45)"));
    try expectTransform(.{ 1, 0, 0.9999999999999999, 1, 0, 0 }, try Transform.fromStr("skewX(45)"));
}

test "transform errors" {
    try std.testing.expectError(error.UnexpectedEnd, Transform.fromStr("text"));
    var ts = TransformListParser.init("scale(2) text");
    _ = (try ts.next()).?;
    try std.testing.expectError(error.UnexpectedEnd, ts.next());
    try std.testing.expectError(error.UnexpectedData, Transform.fromStr("???G"));
    var blank = TransformListParser.init(" ");
    try std.testing.expect((try blank.next()) == null);
    var ctrl = TransformListParser.init("\x01");
    try std.testing.expectError(error.UnexpectedData, ctrl.next());
    try std.testing.expectError(error.UnexpectedData, Transform.fromStr("rect()"));
    try std.testing.expectError(error.UnexpectedData, Transform.fromStr("scale(2) rect()"));
}
