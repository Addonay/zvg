//! Port of resvg/crates/svgtypes/src/path.rs.
//!
//! Rust's `kurbo` is used there for the arc-to-curve conversion. Its parts are
//! ported here too (`Arc::from_svg_arc`, `Arc::append_iter`, `sample_ellipse`).
//! `atan2` and `pow` come from Zig's `std.math`, not from the C library Rust
//! calls, so the last bit of a result may differ.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Error = @import("error.zig").Error;
const Stream = @import("stream.zig").Stream;
const number = @import("number.zig");

const PI = std.math.pi;
const FRAC_PI_2 = std.math.pi / 2.0;

/// A point and a vector, as in kurbo. Both are plain pairs here.
const Point = struct { x: f64, y: f64 };
const Vec2 = struct { x: f64, y: f64 };

/// Representation of a path segment.
///
/// If you want to change the segment type (for example `MoveTo` to `LineTo`)
/// you should create a new segment.
/// But you still can change points or make segment relative or absolute.
pub const PathSegment = union(enum) {
    move_to: struct { abs: bool, x: f64, y: f64 },
    line_to: struct { abs: bool, x: f64, y: f64 },
    horizontal_line_to: struct { abs: bool, x: f64 },
    vertical_line_to: struct { abs: bool, y: f64 },
    curve_to: struct { abs: bool, x1: f64, y1: f64, x2: f64, y2: f64, x: f64, y: f64 },
    smooth_curve_to: struct { abs: bool, x2: f64, y2: f64, x: f64, y: f64 },
    quadratic: struct { abs: bool, x1: f64, y1: f64, x: f64, y: f64 },
    smooth_quadratic: struct { abs: bool, x: f64, y: f64 },
    elliptical_arc: struct {
        abs: bool,
        rx: f64,
        ry: f64,
        x_axis_rotation: f64,
        large_arc: bool,
        sweep: bool,
        x: f64,
        y: f64,
    },
    close_path: struct { abs: bool },

    /// Returns `true` if the segment is absolute.
    pub fn isAbs(self: PathSegment) bool {
        return switch (self) {
            inline else => |seg| seg.abs,
        };
    }

    /// Returns the segment letter.
    pub fn command(self: PathSegment) u8 {
        if (self.isAbs()) {
            return switch (self) {
                .move_to => 'M',
                .line_to => 'L',
                .horizontal_line_to => 'H',
                .vertical_line_to => 'V',
                .curve_to => 'C',
                .smooth_curve_to => 'S',
                .quadratic => 'Q',
                .smooth_quadratic => 'T',
                .elliptical_arc => 'A',
                .close_path => 'Z',
            };
        } else {
            return switch (self) {
                .move_to => 'm',
                .line_to => 'l',
                .horizontal_line_to => 'h',
                .vertical_line_to => 'v',
                .curve_to => 'c',
                .smooth_curve_to => 's',
                .quadratic => 'q',
                .smooth_quadratic => 't',
                .elliptical_arc => 'a',
                .close_path => 'z',
            };
        }
    }
};

/// A pull-based [path data] parser.
///
/// Most of the `Error` types can occur.
///
/// The library does not support implicit commands, so they will be converted to an explicit one.
/// It mostly affects an implicit `MoveTo`, which will be converted, according to the spec,
/// into an explicit `LineTo`.
///
/// Example: `M 10 20 30 40 50 60` -> `M 10 20 L 30 40 L 50 60`
///
/// ```
/// use svgtypes::{PathParser, PathSegment};
///
/// let mut segments = Vec::new();
/// for segment in PathParser::from("M10-20l30.1.5.1-20z") {
///     segments.push(segment.unwrap());
/// }
///
/// assert_eq!(segments, &[
///     PathSegment::MoveTo { abs: true, x: 10.0, y: -20.0 },
///     PathSegment::LineTo { abs: false, x: 30.1, y: 0.5 },
///     PathSegment::LineTo { abs: false, x: 0.1, y: -20.0 },
///     PathSegment::ClosePath { abs: false },
/// ]);
/// ```
///
/// [path data]: https://www.w3.org/TR/SVG2/paths.html#PathData
pub const PathParser = struct {
    stream: Stream,
    prev_cmd: ?u8,

    pub fn init(text: []const u8) PathParser {
        return .{ .stream = .{ .text = text }, .prev_cmd = null };
    }

    /// Returns the next segment. After an error, the next call returns null.
    pub fn next(self: *PathParser) Error!?PathSegment {
        self.stream.skipSpaces();
        if (self.stream.atEnd()) return null;

        return parseSegment(self) catch |err| {
            self.stream.jumpToEnd();
            return err;
        };
    }
};

fn parseSegment(self: *PathParser) Error!PathSegment {
    const s = &self.stream;
    const c = s.peek() orelse return error.UnexpectedEnd;

    const cmd: u8 = blk: {
        if (self.prev_cmd) |prev| {
            // Coordinates after the first pair of a moveto are implicit lineto commands.
            if (prev == 'M' and s.isNumberStart()) break :blk 'L';
            if (prev == 'm' and s.isNumberStart()) break :blk 'l';
            if (s.isNumberStart() and prev != 'Z' and prev != 'z') break :blk prev;
        } else if (!(c == 'M' or c == 'm')) {
            return error.UnexpectedData;
        }
        s.advance(1);
        break :blk c;
    };

    const abs = std.ascii.isUpper(cmd);
    const segment: PathSegment = switch (std.ascii.toLower(cmd)) {
        'm' => blk: {
            const x = try number.parseListNumber(s);
            const y = try number.parseListNumber(s);
            break :blk .{ .move_to = .{ .abs = abs, .x = x, .y = y } };
        },
        'l' => blk: {
            const x = try number.parseListNumber(s);
            const y = try number.parseListNumber(s);
            break :blk .{ .line_to = .{ .abs = abs, .x = x, .y = y } };
        },
        'h' => .{ .horizontal_line_to = .{ .abs = abs, .x = try number.parseListNumber(s) } },
        'v' => .{ .vertical_line_to = .{ .abs = abs, .y = try number.parseListNumber(s) } },
        'c' => blk: {
            const x1 = try number.parseListNumber(s);
            const y1 = try number.parseListNumber(s);
            const x2 = try number.parseListNumber(s);
            const y2 = try number.parseListNumber(s);
            const x = try number.parseListNumber(s);
            const y = try number.parseListNumber(s);
            break :blk .{ .curve_to = .{ .abs = abs, .x1 = x1, .y1 = y1, .x2 = x2, .y2 = y2, .x = x, .y = y } };
        },
        's' => blk: {
            const x2 = try number.parseListNumber(s);
            const y2 = try number.parseListNumber(s);
            const x = try number.parseListNumber(s);
            const y = try number.parseListNumber(s);
            break :blk .{ .smooth_curve_to = .{ .abs = abs, .x2 = x2, .y2 = y2, .x = x, .y = y } };
        },
        'q' => blk: {
            const x1 = try number.parseListNumber(s);
            const y1 = try number.parseListNumber(s);
            const x = try number.parseListNumber(s);
            const y = try number.parseListNumber(s);
            break :blk .{ .quadratic = .{ .abs = abs, .x1 = x1, .y1 = y1, .x = x, .y = y } };
        },
        't' => blk: {
            const x = try number.parseListNumber(s);
            const y = try number.parseListNumber(s);
            break :blk .{ .smooth_quadratic = .{ .abs = abs, .x = x, .y = y } };
        },
        'a' => blk: {
            const rx = try number.parseListNumber(s);
            const ry = try number.parseListNumber(s);
            const x_axis_rotation = try number.parseListNumber(s);
            const large_arc = try parseFlag(s);
            const sweep = try parseFlag(s);
            const x = try number.parseListNumber(s);
            const y = try number.parseListNumber(s);
            break :blk .{ .elliptical_arc = .{
                .abs = abs,
                .rx = rx,
                .ry = ry,
                .x_axis_rotation = x_axis_rotation,
                .large_arc = large_arc,
                .sweep = sweep,
                .x = x,
                .y = y,
            } };
        },
        'z' => .{ .close_path = .{ .abs = abs } },
        else => return error.UnexpectedData,
    };
    self.prev_cmd = cmd;
    return segment;
}

// By the SVG spec 'large-arc' and 'sweep' must contain only one char
// and can be written without any separators, e.g.: 10 20 30 01 10 20.
fn parseFlag(s: *Stream) Error!bool {
    s.skipSpaces();
    const flag = switch (s.peek() orelse return error.UnexpectedEnd) {
        '0' => false,
        '1' => true,
        else => return error.UnexpectedData,
    };
    s.advance(1);
    s.skipSeparator();
    return flag;
}

/// Parses all of `text` into segments, for the tests.
fn expectPath(text: []const u8, expected: []const PathSegment) !void {
    var p = PathParser.init(text);
    for (expected) |seg| {
        const got = (try p.next()) orelse return error.TestExpectedSegment;
        try std.testing.expectEqualDeep(seg, got);
    }
    // Rust: `if let Some(res) = s.next() { assert!(res.is_err()) }`.
    if (p.next()) |maybe| {
        try std.testing.expect(maybe == null);
    } else |_| {}
}

test "path parser" {
    try expectPath("", &.{});
    try expectPath("q", &.{});
    try expectPath("L 20 30", &.{});
    try expectPath("M 10 20 L 30 40 L 50", &.{
        .{ .move_to = .{ .abs = true, .x = 10.0, .y = 20.0 } },
        .{ .line_to = .{ .abs = true, .x = 30.0, .y = 40.0 } },
    });
    try expectPath("M 10 20", &.{.{ .move_to = .{ .abs = true, .x = 10.0, .y = 20.0 } }});
    try expectPath("m 10 20", &.{.{ .move_to = .{ .abs = false, .x = 10.0, .y = 20.0 } }});
    try expectPath("M 10 20 30 40 50 60", &.{
        .{ .move_to = .{ .abs = true, .x = 10.0, .y = 20.0 } },
        .{ .line_to = .{ .abs = true, .x = 30.0, .y = 40.0 } },
        .{ .line_to = .{ .abs = true, .x = 50.0, .y = 60.0 } },
    });
    try expectPath("M 10 20 30 40 50 60 M 70 80 90 100 110 120", &.{
        .{ .move_to = .{ .abs = true, .x = 10.0, .y = 20.0 } },
        .{ .line_to = .{ .abs = true, .x = 30.0, .y = 40.0 } },
        .{ .line_to = .{ .abs = true, .x = 50.0, .y = 60.0 } },
        .{ .move_to = .{ .abs = true, .x = 70.0, .y = 80.0 } },
        .{ .line_to = .{ .abs = true, .x = 90.0, .y = 100.0 } },
        .{ .line_to = .{ .abs = true, .x = 110.0, .y = 120.0 } },
    });
    try expectPath("M 10 20 A 5 5 30 1 1 20 20", &.{
        .{ .move_to = .{ .abs = true, .x = 10.0, .y = 20.0 } },
        .{ .elliptical_arc = .{ .abs = true, .rx = 5.0, .ry = 5.0, .x_axis_rotation = 30.0, .large_arc = true, .sweep = true, .x = 20.0, .y = 20.0 } },
    });
    try expectPath("M 10 20 a 5 5 30 0 0 20 20", &.{
        .{ .move_to = .{ .abs = true, .x = 10.0, .y = 20.0 } },
        .{ .elliptical_arc = .{ .abs = false, .rx = 5.0, .ry = 5.0, .x_axis_rotation = 30.0, .large_arc = false, .sweep = false, .x = 20.0, .y = 20.0 } },
    });
    try expectPath("M10-20A5.5.3-4 010-.1", &.{
        .{ .move_to = .{ .abs = true, .x = 10.0, .y = -20.0 } },
        .{ .elliptical_arc = .{ .abs = true, .rx = 5.5, .ry = 0.3, .x_axis_rotation = -4.0, .large_arc = false, .sweep = true, .x = 0.0, .y = -0.1 } },
    });
    try expectPath("M 10 20 A 5 5 30 1 , 0 , 20 20", &.{
        .{ .move_to = .{ .abs = true, .x = 10.0, .y = 20.0 } },
        .{ .elliptical_arc = .{ .abs = true, .rx = 5.0, .ry = 5.0, .x_axis_rotation = 30.0, .large_arc = true, .sweep = false, .x = 20.0, .y = 20.0 } },
    });
    const curve_sep = PathSegment{ .curve_to = .{ .abs = true, .x1 = 10.0, .y1 = 20.0, .x2 = 30.0, .y2 = 40.0, .x = 50.0, .y = 60.0 } };
    const mv = PathSegment{ .move_to = .{ .abs = true, .x = 10.0, .y = 20.0 } };
    const ln = PathSegment{ .line_to = .{ .abs = true, .x = 5.0, .y = 15.0 } };
    try expectPath("M 10 20 L 5 15 C 10 20 30 40 50 60", &.{ mv, ln, curve_sep });
    try expectPath("M 10, 20 L 5, 15 C 10, 20 30, 40 50, 60", &.{ mv, ln, curve_sep });
    try expectPath("M 10,20 L 5,15 C 10,20 30,40 50,60", &.{ mv, ln, curve_sep });
    try expectPath("M10, 20 L5, 15 C10, 20 30 40 50 60", &.{ mv, ln, curve_sep });
    try expectPath("M10 20V30H40V50H60Z", &.{
        .{ .move_to = .{ .abs = true, .x = 10.0, .y = 20.0 } },
        .{ .vertical_line_to = .{ .abs = true, .y = 30.0 } },
        .{ .horizontal_line_to = .{ .abs = true, .x = 40.0 } },
        .{ .vertical_line_to = .{ .abs = true, .y = 50.0 } },
        .{ .horizontal_line_to = .{ .abs = true, .x = 60.0 } },
        .{ .close_path = .{ .abs = true } },
    });
    try expectPath(
        \\M 10 20 L 30 40 H 50 V 60 C 70 80 90 100 110 120 S 130 140 150 160
        \\Q 170 180 190 200 T 210 220 A 50 50 30 1 1 230 240 Z
    , &.{
        .{ .move_to = .{ .abs = true, .x = 10.0, .y = 20.0 } },
        .{ .line_to = .{ .abs = true, .x = 30.0, .y = 40.0 } },
        .{ .horizontal_line_to = .{ .abs = true, .x = 50.0 } },
        .{ .vertical_line_to = .{ .abs = true, .y = 60.0 } },
        .{ .curve_to = .{ .abs = true, .x1 = 70.0, .y1 = 80.0, .x2 = 90.0, .y2 = 100.0, .x = 110.0, .y = 120.0 } },
        .{ .smooth_curve_to = .{ .abs = true, .x2 = 130.0, .y2 = 140.0, .x = 150.0, .y = 160.0 } },
        .{ .quadratic = .{ .abs = true, .x1 = 170.0, .y1 = 180.0, .x = 190.0, .y = 200.0 } },
        .{ .smooth_quadratic = .{ .abs = true, .x = 210.0, .y = 220.0 } },
        .{ .elliptical_arc = .{ .abs = true, .rx = 50.0, .ry = 50.0, .x_axis_rotation = 30.0, .large_arc = true, .sweep = true, .x = 230.0, .y = 240.0 } },
        .{ .close_path = .{ .abs = true } },
    });
    try expectPath(
        \\m 10 20 l 30 40 h 50 v 60 c 70 80 90 100 110 120 s 130 140 150 160
        \\q 170 180 190 200 t 210 220 a 50 50 30 1 1 230 240 z
    , &.{
        .{ .move_to = .{ .abs = false, .x = 10.0, .y = 20.0 } },
        .{ .line_to = .{ .abs = false, .x = 30.0, .y = 40.0 } },
        .{ .horizontal_line_to = .{ .abs = false, .x = 50.0 } },
        .{ .vertical_line_to = .{ .abs = false, .y = 60.0 } },
        .{ .curve_to = .{ .abs = false, .x1 = 70.0, .y1 = 80.0, .x2 = 90.0, .y2 = 100.0, .x = 110.0, .y = 120.0 } },
        .{ .smooth_curve_to = .{ .abs = false, .x2 = 130.0, .y2 = 140.0, .x = 150.0, .y = 160.0 } },
        .{ .quadratic = .{ .abs = false, .x1 = 170.0, .y1 = 180.0, .x = 190.0, .y = 200.0 } },
        .{ .smooth_quadratic = .{ .abs = false, .x = 210.0, .y = 220.0 } },
        .{ .elliptical_arc = .{ .abs = false, .rx = 50.0, .ry = 50.0, .x_axis_rotation = 30.0, .large_arc = true, .sweep = true, .x = 230.0, .y = 240.0 } },
        .{ .close_path = .{ .abs = false } },
    });
    const ln2 = PathSegment{ .line_to = .{ .abs = true, .x = 30.0, .y = 40.0 } };
    const mv2 = PathSegment{ .move_to = .{ .abs = true, .x = 100.0, .y = 200.0 } };
    const ln3 = PathSegment{ .line_to = .{ .abs = true, .x = 300.0, .y = 400.0 } };
    const mv1 = PathSegment{ .move_to = .{ .abs = true, .x = 10.0, .y = 20.0 } };
    try expectPath("M10 20 L 30 40 ZM 100 200 L 300 400", &.{ mv1, ln2, .{ .close_path = .{ .abs = true } }, mv2, ln3 });
    try expectPath("M10 20 L 30 40 zM 100 200 L 300 400", &.{ mv1, ln2, .{ .close_path = .{ .abs = false } }, mv2, ln3 });
    try expectPath("M10 20 L 30 40 Z Z Z", &.{ mv1, ln2, .{ .close_path = .{ .abs = true } }, .{ .close_path = .{ .abs = true } }, .{ .close_path = .{ .abs = true } } });
    // first token should be EndOfStream
    try expectPath("M\t.", &.{});
    // ClosePath can't be followed by a number
    try expectPath("M 0 0 Z 2", &.{ .{ .move_to = .{ .abs = true, .x = 0.0, .y = 0.0 } }, .{ .close_path = .{ .abs = true } } });
    // ClosePath can be followed by any command
    try expectPath("M 0 0 Z H 10", &.{
        .{ .move_to = .{ .abs = true, .x = 0.0, .y = 0.0 } },
        .{ .close_path = .{ .abs = true } },
        .{ .horizontal_line_to = .{ .abs = true, .x = 10.0 } },
    });
}

test "path segment helpers" {
    try std.testing.expect((PathSegment{ .move_to = .{ .abs = true, .x = 0.0, .y = 0.0 } }).isAbs());
    try std.testing.expect(!(PathSegment{ .move_to = .{ .abs = false, .x = 0.0, .y = 0.0 } }).isAbs());
    try std.testing.expectEqual(@as(u8, 'M'), (PathSegment{ .move_to = .{ .abs = true, .x = 0.0, .y = 0.0 } }).command());
}

/// Representation of a simple path segment.
pub const SimplePathSegment = union(enum) {
    move_to: struct { x: f64, y: f64 },
    line_to: struct { x: f64, y: f64 },
    curve_to: struct { x1: f64, y1: f64, x2: f64, y2: f64, x: f64, y: f64 },
    quadratic: struct { x1: f64, y1: f64, x: f64, y: f64 },
    close_path,
};

/// A simplifying Path Data parser.
///
/// A more high-level Path Data parser on top of `PathParser` that provides:
///
/// - Relative to absolute segment coordinates conversion
/// - `ArcTo` to `CurveTo`s conversion
/// - `SmoothCurveTo` and `SmoothQuadratic` conversion
/// - `HorizontalLineTo` and `VerticalLineTo` to `LineTo` conversion
/// - Implicit `MoveTo` after `ClosePath` handling
///
/// In the end, only absolute `MoveTo`, `LineTo`, `CurveTo`, `Quadratic` and `ClosePath` segments
/// will be produced.
///
/// The buffer of pending segments lives in `arena`.
pub const SimplifyingPathParser = struct {
    arena: Allocator,
    parser: PathParser,
    prev_segment: ?PathSegment,
    /// The start of the current subpath.
    start: Point,
    current: Point,
    /// The last control point of the previous curve.
    control: Point,
    /// Segments not yet returned: `buffer[head..]`. Rust's `remove(0)`, without the shifting.
    buffer: std.ArrayList(SimplePathSegment),
    head: usize,

    pub fn init(arena: Allocator, text: []const u8) SimplifyingPathParser {
        return .{
            .arena = arena,
            .parser = PathParser.init(text),
            .prev_segment = null,
            .start = .{ .x = 0.0, .y = 0.0 },
            .current = .{ .x = 0.0, .y = 0.0 },
            .control = .{ .x = 0.0, .y = 0.0 },
            .buffer = .empty,
            .head = 0,
        };
    }

    /// Returns the next simple segment. After an error, the next call returns null.
    pub fn next(self: *SimplifyingPathParser) (Error || Allocator.Error)!?SimplePathSegment {
        while (self.head == self.buffer.items.len) {
            const segment = (try self.parser.next()) orelse return null;
            try pushSegment(self, segment);
        }

        const out = self.buffer.items[self.head];
        self.head += 1;
        if (self.head == self.buffer.items.len) {
            self.buffer.clearRetainingCapacity();
            self.head = 0;
        }
        return out;
    }

    fn push(self: *SimplifyingPathParser, segment: SimplePathSegment) Allocator.Error!void {
        try self.buffer.append(self.arena, segment);
    }
};

fn pushSegment(self: *SimplifyingPathParser, segment: PathSegment) Allocator.Error!void {
    const current = self.current;
    const reflected_control = addPointVec(current, subPoints(current, self.control));
    const base: Vec2 = if (segment.isAbs())
        .{ .x = 0.0, .y = 0.0 }
    else
        .{ .x = current.x, .y = current.y };

    const is_closed = if (self.prev_segment) |prev| std.meta.activeTag(prev) == .close_path else false;

    // If a ClosePath segment is followed by any command other than MoveTo or ClosePath
    // then MoveTo is implicit.
    const tag = std.meta.activeTag(segment);
    if (is_closed and tag != .move_to and tag != .close_path) {
        try self.push(moveTo(self.start));
    }

    self.current = switch (segment) {
        .move_to => |s| blk: {
            self.start = point(s.x, s.y, base);
            try self.push(moveTo(self.start));
            break :blk self.start;
        },
        .line_to => |s| blk: {
            try self.push(lineTo(point(s.x, s.y, base)));
            break :blk point(s.x, s.y, base);
        },
        .horizontal_line_to => |s| blk: {
            const p = Point{ .x = s.x + base.x, .y = current.y };
            try self.push(lineTo(p));
            break :blk p;
        },
        .vertical_line_to => |s| blk: {
            const p = Point{ .x = current.x, .y = s.y + base.y };
            try self.push(lineTo(p));
            break :blk p;
        },
        .curve_to => |s| blk: {
            self.control = point(s.x2, s.y2, base);
            try self.push(curveTo(point(s.x1, s.y1, base), self.control, point(s.x, s.y, base)));
            break :blk point(s.x, s.y, base);
        },
        .smooth_curve_to => |s| blk: {
            const p1 = if (self.prev_segment) |prev|
                switch (prev) {
                    .curve_to, .smooth_curve_to => reflected_control,
                    else => current,
                }
            else
                current;
            self.control = point(s.x2, s.y2, base);
            try self.push(curveTo(p1, self.control, point(s.x, s.y, base)));
            break :blk point(s.x, s.y, base);
        },
        .quadratic => |s| blk: {
            self.control = point(s.x1, s.y1, base);
            try self.push(quadTo(self.control, point(s.x, s.y, base)));
            break :blk point(s.x, s.y, base);
        },
        .smooth_quadratic => |s| blk: {
            self.control = if (self.prev_segment) |prev|
                switch (prev) {
                    .quadratic, .smooth_quadratic => reflected_control,
                    else => current,
                }
            else
                current;
            try self.push(quadTo(self.control, point(s.x, s.y, base)));
            break :blk point(s.x, s.y, base);
        },
        .elliptical_arc => |s| blk: {
            const arc = SvgArc{
                .from = current,
                .to = point(s.x, s.y, base),
                .radii = .{ .x = s.rx, .y = s.ry },
                .x_rotation = s.x_axis_rotation * (PI / 180.0),
                .large_arc = s.large_arc,
                .sweep = s.sweep,
            };
            // An arc with identical end points is omitted. The conversion treats points as
            // identical if their squared distance underflows.
            if (distanceSquared(current, arc.to) > 1e-100) {
                if (arcFromSvgArc(arc)) |k| {
                    // The number of curves grows with the ratio of radius and tolerance.
                    const tolerance = @max(hypot(k.radii) * 1e-9, 0.1);
                    try arcToCubicBeziers(self, k, tolerance);
                } else {
                    try self.push(lineTo(arc.to));
                }
            }
            break :blk arc.to;
        },
        .close_path => blk: {
            // Repeated ClosePath segments would break the rendering of markers.
            if (!is_closed) try self.push(.close_path);
            break :blk self.start;
        },
    };
    self.prev_segment = segment;
}

fn point(x: f64, y: f64, base: Vec2) Point {
    // Point::new(x, y) + base
    return .{ .x = x + base.x, .y = y + base.y };
}

fn moveTo(p: Point) SimplePathSegment {
    return .{ .move_to = .{ .x = p.x, .y = p.y } };
}

fn lineTo(p: Point) SimplePathSegment {
    return .{ .line_to = .{ .x = p.x, .y = p.y } };
}

fn quadTo(p1: Point, p: Point) SimplePathSegment {
    return .{ .quadratic = .{ .x1 = p1.x, .y1 = p1.y, .x = p.x, .y = p.y } };
}

fn curveTo(p1: Point, p2: Point, p: Point) SimplePathSegment {
    return .{ .curve_to = .{ .x1 = p1.x, .y1 = p1.y, .x2 = p2.x, .y2 = p2.y, .x = p.x, .y = p.y } };
}

fn subPoints(a: Point, b: Point) Vec2 {
    return .{ .x = a.x - b.x, .y = a.y - b.y };
}

fn addPointVec(p: Point, v: Vec2) Point {
    return .{ .x = p.x + v.x, .y = p.y + v.y };
}

fn distanceSquared(a: Point, b: Point) f64 {
    const d = subPoints(a, b);
    return d.x * d.x + d.y * d.y;
}

fn hypot(v: Vec2) f64 {
    // kurbo: `self.hypot2().sqrt()`, with `hypot2` = `dot(self, self)`.
    return std.math.sqrt(v.x * v.x + v.y * v.y);
}

/// An SVG elliptical arc, as in kurbo's `SvgArc`.
const SvgArc = struct {
    from: Point,
    to: Point,
    radii: Vec2,
    x_rotation: f64,
    large_arc: bool,
    sweep: bool,

    fn isStraightLine(self: SvgArc) bool {
        return @abs(self.radii.x) <= 1e-5 or @abs(self.radii.y) <= 1e-5 or
            (self.from.x == self.to.x and self.from.y == self.to.y);
    }
};

/// kurbo's `Arc`: centre, radii, start angle, sweep and rotation.
const Arc = struct {
    center: Point,
    radii: Vec2,
    start_angle: f64,
    sweep_angle: f64,
    x_rotation: f64,
};

/// kurbo's `Arc::from_svg_arc`. Returns null if `arc` is actually a straight line.
fn arcFromSvgArc(arc: SvgArc) ?Arc {
    // Have to check this first, otherwise `sum_of_sq` will be 0.
    if (arc.isStraightLine()) return null;

    var rx = @abs(arc.radii.x);
    var ry = @abs(arc.radii.y);

    const xr = @rem(arc.x_rotation, 2.0 * PI);
    const sin_phi = @sin(xr);
    const cos_phi = @cos(xr);
    const hd_x = (arc.from.x - arc.to.x) * 0.5;
    const hd_y = (arc.from.y - arc.to.y) * 0.5;
    const hs_x = (arc.from.x + arc.to.x) * 0.5;
    const hs_y = (arc.from.y + arc.to.y) * 0.5;

    // F6.5.1
    const p = Vec2{
        .x = cos_phi * hd_x + sin_phi * hd_y,
        .y = -sin_phi * hd_x + cos_phi * hd_y,
    };

    // Sanitize the radii.
    // If rf > 1 it means the radii are too small for the arc to
    // possibly connect the end points. In this situation we scale
    // them up according to the formula provided by the SVG spec.

    // F6.6.2
    const rf = p.x * p.x / (rx * rx) + p.y * p.y / (ry * ry);
    if (rf > 1.0) {
        const scale = @sqrt(rf);
        rx *= scale;
        ry *= scale;
    }

    const rxry = rx * ry;
    const rxpy = rx * p.y;
    const rypx = ry * p.x;
    const sum_of_sq = rxpy * rxpy + rypx * rypx;

    // F6.5.2
    const sign_coe: f64 = if (arc.large_arc == arc.sweep) -1.0 else 1.0;
    const coe = sign_coe * @sqrt(@abs((rxry * rxry - sum_of_sq) / sum_of_sq));
    const transformed_cx = coe * rxpy / ry;
    const transformed_cy = -coe * rypx / rx;

    // F6.5.3
    const center = Point{
        .x = cos_phi * transformed_cx - sin_phi * transformed_cy + hs_x,
        .y = sin_phi * transformed_cx + cos_phi * transformed_cy + hs_y,
    };

    const start_v = Vec2{ .x = (p.x - transformed_cx) / rx, .y = (p.y - transformed_cy) / ry };
    const end_v = Vec2{ .x = (-p.x - transformed_cx) / rx, .y = (-p.y - transformed_cy) / ry };

    const start_angle = std.math.atan2(start_v.y, start_v.x);

    var sweep_angle = @rem(std.math.atan2(end_v.y, end_v.x) - start_angle, 2.0 * PI);

    if (arc.sweep and sweep_angle < 0.0) {
        sweep_angle += 2.0 * PI;
    } else if (!arc.sweep and sweep_angle > 0.0) {
        sweep_angle -= 2.0 * PI;
    }

    return Arc{
        .center = center,
        .radii = .{ .x = rx, .y = ry },
        .start_angle = start_angle,
        .sweep_angle = sweep_angle,
        .x_rotation = arc.x_rotation,
    };
}

/// Rust's `f64::signum`: NaN stays NaN, and zero keeps its sign.
fn signum(x: f64) f64 {
    if (std.math.isNan(x)) return x;
    return if (std.math.signbit(x)) -1.0 else 1.0;
}

/// kurbo's `Arc::to_cubic_beziers`: appends one `CurveTo` per piece of the arc.
fn arcToCubicBeziers(self: *SimplifyingPathParser, arc: Arc, tolerance: f64) Allocator.Error!void {
    // kurbo's `Arc::append_iter`.
    const sign = signum(arc.sweep_angle);
    const scaled_err = @max(arc.radii.x, arc.radii.y) / tolerance;
    // Number of subdivisions per ellipse based on error tolerance.
    // Note: this may slightly underestimate the error for quadrants.
    const n_err = @max(std.math.pow(f64, 1.1163 * scaled_err, 1.0 / 6.0), 3.999_999);
    const n_f = @ceil(n_err * @abs(arc.sweep_angle) * (1.0 / (2.0 * PI)));
    const n = std.math.lossyCast(usize, n_f);
    const angle_step = arc.sweep_angle / n_f;
    const arm_len = (4.0 / 3.0) * @abs(@tan(0.25 * angle_step)) * sign;

    var angle0 = arc.start_angle;
    var p0 = sampleEllipse(arc.radii, arc.x_rotation, angle0);

    // kurbo's `ArcAppendIter::next`.
    var idx: usize = 0;
    while (idx < n) : (idx += 1) {
        const angle1 = angle0 + angle_step;
        const p1 = addVec(p0, scaleVec(arm_len, sampleEllipse(arc.radii, arc.x_rotation, angle0 + FRAC_PI_2)));
        const p3 = sampleEllipse(arc.radii, arc.x_rotation, angle1);
        const p2 = subVec(p3, scaleVec(arm_len, sampleEllipse(arc.radii, arc.x_rotation, angle1 + FRAC_PI_2)));
        angle0 = angle1;
        p0 = .{ .x = p3.x, .y = p3.y };
        try self.push(curveTo(
            addPointVec(arc.center, p1),
            addPointVec(arc.center, p2),
            addPointVec(arc.center, p3),
        ));
    }
}

fn addVec(a: Vec2, b: Vec2) Vec2 {
    return .{ .x = a.x + b.x, .y = a.y + b.y };
}

fn subVec(a: Vec2, b: Vec2) Vec2 {
    return .{ .x = a.x - b.x, .y = a.y - b.y };
}

fn scaleVec(s: f64, v: Vec2) Vec2 {
    return .{ .x = v.x * s, .y = v.y * s };
}

/// Take the ellipse radii, how the radii are rotated, and the sweep angle, and return a point on
/// the ellipse.
fn sampleEllipse(radii: Vec2, x_rotation: f64, angle: f64) Vec2 {
    const angle_sin = @sin(angle);
    const angle_cos = @cos(angle);
    const u = radii.x * angle_cos;
    const v = radii.y * angle_sin;
    return rotatePt(.{ .x = u, .y = v }, x_rotation);
}

/// Rotate `pt` about the origin by `angle` radians.
fn rotatePt(pt: Vec2, angle: f64) Vec2 {
    const angle_sin = @sin(angle);
    const angle_cos = @cos(angle);
    return .{
        .x = pt.x * angle_cos - pt.y * angle_sin,
        .y = pt.x * angle_sin + pt.y * angle_cos,
    };
}

fn expectSimple(text: []const u8, expected: []const SimplePathSegment) !void {
    var arena_impl = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_impl.deinit();
    var s = SimplifyingPathParser.init(arena_impl.allocator(), text);
    for (expected) |seg| {
        const got = (try s.next()) orelse return error.TestExpectedSegment;
        try std.testing.expectEqualDeep(seg, got);
    }
    // Rust: `if let Some(res) = s.next() { assert!(res.is_err()) }`.
    if (s.next()) |maybe| {
        try std.testing.expect(maybe == null);
    } else |_| {}
}

test "simplifying path parser" {
    try expectSimple("M 10 20 L 30 40 Z Z Z Z", &.{
        .{ .move_to = .{ .x = 10.0, .y = 20.0 } },
        .{ .line_to = .{ .x = 30.0, .y = 40.0 } },
        .close_path,
    });

    {
        var arena_impl = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena_impl.deinit();
        var buf: [16 + 100_000]u8 = undefined;
        const head = "M 10 20 L 30 40 ";
        @memcpy(buf[0..head.len], head);
        @memset(buf[head.len..], 'Z');
        var s = SimplifyingPathParser.init(arena_impl.allocator(), &buf);
        var count: usize = 0;
        while (try s.next()) |_| count += 1;
        try std.testing.expectEqual(@as(usize, 3), count);
    }

    {
        var arena_impl = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena_impl.deinit();
        var s = SimplifyingPathParser.init(arena_impl.allocator(), "M 0 0 A 1 1 0 0 1 1e60 0");
        var count: usize = 0;
        while (try s.next()) |_| count += 1;
        try std.testing.expect(count < 50);
    }

    try expectSimple("m 30 40 110 120 -20 -130", &.{
        .{ .move_to = .{ .x = 30.0, .y = 40.0 } },
        .{ .line_to = .{ .x = 140.0, .y = 160.0 } },
        .{ .line_to = .{ .x = 120.0, .y = 30.0 } },
    });
    try expectSimple("M 30 40 S 171 45 180 155", &.{
        .{ .move_to = .{ .x = 30.0, .y = 40.0 } },
        .{ .curve_to = .{ .x1 = 30.0, .y1 = 40.0, .x2 = 171.0, .y2 = 45.0, .x = 180.0, .y = 155.0 } },
    });
    try expectSimple("M 30 40 C 16 137 171 45 100 90 S 171 45 180 155", &.{
        .{ .move_to = .{ .x = 30.0, .y = 40.0 } },
        .{ .curve_to = .{ .x1 = 16.0, .y1 = 137.0, .x2 = 171.0, .y2 = 45.0, .x = 100.0, .y = 90.0 } },
        .{ .curve_to = .{ .x1 = 29.0, .y1 = 135.0, .x2 = 171.0, .y2 = 45.0, .x = 180.0, .y = 155.0 } },
    });
    try expectSimple("M 1 5 A 5 5 0 0 1 3 1 s 3 2 8 2", &.{
        .{ .move_to = .{ .x = 1.0, .y = 5.0 } },
        .{ .curve_to = .{ .x1 = 1.0, .y1 = 3.4262134833347355, .x2 = 1.7409707866677877, .y2 = 1.9442719099991592, .x = 2.9999999999999996, .y = 1.0000000000000004 } },
        .{ .curve_to = .{ .x1 = 3.0, .y1 = 1.0, .x2 = 6.0, .y2 = 3.0, .x = 11.0, .y = 3.0 } },
    });
    try expectSimple("M 30 40 T 180 155", &.{
        .{ .move_to = .{ .x = 30.0, .y = 40.0 } },
        .{ .quadratic = .{ .x1 = 30.0, .y1 = 40.0, .x = 180.0, .y = 155.0 } },
    });
    try expectSimple("M 30 40 Q 171 45 100 90 T 160 180", &.{
        .{ .move_to = .{ .x = 30.0, .y = 40.0 } },
        .{ .quadratic = .{ .x1 = 171.0, .y1 = 45.0, .x = 100.0, .y = 90.0 } },
        .{ .quadratic = .{ .x1 = 29.0, .y1 = 135.0, .x = 160.0, .y = 180.0 } },
    });
    try expectSimple("M 30 40 Q 171 45 100 90 t 60 80", &.{
        .{ .move_to = .{ .x = 30.0, .y = 40.0 } },
        .{ .quadratic = .{ .x1 = 171.0, .y1 = 45.0, .x = 100.0, .y = 90.0 } },
        .{ .quadratic = .{ .x1 = 29.0, .y1 = 135.0, .x = 160.0, .y = 170.0 } },
    });
    try expectSimple("M 30 40 q 171 45 50 40 t 60 80", &.{
        .{ .move_to = .{ .x = 30.0, .y = 40.0 } },
        .{ .quadratic = .{ .x1 = 201.0, .y1 = 85.0, .x = 80.0, .y = 80.0 } },
        .{ .quadratic = .{ .x1 = -41.0, .y1 = 75.0, .x = 140.0, .y = 160.0 } },
    });
    try expectSimple("M 30 30 T 40 140 T 170 30", &.{
        .{ .move_to = .{ .x = 30.0, .y = 30.0 } },
        .{ .quadratic = .{ .x1 = 30.0, .y1 = 30.0, .x = 40.0, .y = 140.0 } },
        .{ .quadratic = .{ .x1 = 50.0, .y1 = 250.0, .x = 170.0, .y = 30.0 } },
    });
    try expectSimple("M 30 30 T 40 140 t 100 -30", &.{
        .{ .move_to = .{ .x = 30.0, .y = 30.0 } },
        .{ .quadratic = .{ .x1 = 30.0, .y1 = 30.0, .x = 40.0, .y = 140.0 } },
        .{ .quadratic = .{ .x1 = 50.0, .y1 = 250.0, .x = 140.0, .y = 110.0 } },
    });
    try expectSimple("M 30 30 T 40 140 q 30 100 120 -30", &.{
        .{ .move_to = .{ .x = 30.0, .y = 30.0 } },
        .{ .quadratic = .{ .x1 = 30.0, .y1 = 30.0, .x = 40.0, .y = 140.0 } },
        .{ .quadratic = .{ .x1 = 70.0, .y1 = 240.0, .x = 160.0, .y = 110.0 } },
    });
    try expectSimple("M 30 30 T 40 170 s 90 -20 90 -90", &.{
        .{ .move_to = .{ .x = 30.0, .y = 30.0 } },
        .{ .quadratic = .{ .x1 = 30.0, .y1 = 30.0, .x = 40.0, .y = 170.0 } },
        .{ .curve_to = .{ .x1 = 40.0, .y1 = 170.0, .x2 = 130.0, .y2 = 150.0, .x = 130.0, .y = 80.0 } },
    });
    try expectSimple("M 30 30 T 40 140 Q 80 180 170 30", &.{
        .{ .move_to = .{ .x = 30.0, .y = 30.0 } },
        .{ .quadratic = .{ .x1 = 30.0, .y1 = 30.0, .x = 40.0, .y = 140.0 } },
        .{ .quadratic = .{ .x1 = 80.0, .y1 = 180.0, .x = 170.0, .y = 30.0 } },
    });
    try expectSimple("M 1 5 A 5 5 0 0 1 3 1 t 8 2", &.{
        .{ .move_to = .{ .x = 1.0, .y = 5.0 } },
        .{ .curve_to = .{ .x1 = 1.0, .y1 = 3.4262134833347355, .x2 = 1.7409707866677877, .y2 = 1.9442719099991592, .x = 2.9999999999999996, .y = 1.0000000000000004 } },
        .{ .quadratic = .{ .x1 = 3.0, .y1 = 1.0, .x = 11.0, .y = 3.0 } },
    });
    try expectSimple("M 10 20e", &.{.{ .move_to = .{ .x = 10.0, .y = 20.0 } }});
    try expectSimple("M 10 20 L 30 40 Z L 50 60", &.{
        .{ .move_to = .{ .x = 10.0, .y = 20.0 } },
        .{ .line_to = .{ .x = 30.0, .y = 40.0 } },
        .close_path,
        .{ .move_to = .{ .x = 10.0, .y = 20.0 } },
        .{ .line_to = .{ .x = 50.0, .y = 60.0 } },
    });
    try expectSimple("M 10 20 A 5 5 0 0 1 10 20 h 5", &.{
        .{ .move_to = .{ .x = 10.0, .y = 20.0 } },
        .{ .line_to = .{ .x = 15.0, .y = 20.0 } },
    });
    try expectSimple("M 0 0 A 1 1 0 0 1 1e-200 0", &.{.{ .move_to = .{ .x = 0.0, .y = 0.0 } }});
}

test "simplifying arc to" {
    var arena_impl = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_impl.deinit();
    var s = SimplifyingPathParser.init(arena_impl.allocator(), "M 30 40 A 40 30 20 1 1 150 100");
    const mv = (try s.next()).?;
    try std.testing.expectEqualDeep(SimplePathSegment{ .move_to = .{ .x = 30.0, .y = 40.0 } }, mv);
    const curve1 = (try s.next()).?.curve_to;
    const curve2 = (try s.next()).?.curve_to;
    if (s.next()) |maybe| {
        try std.testing.expect(maybe == null);
    } else |_| {}

    try std.testing.expectEqual(@as(f64, 45.0), @round(curve1.x1));
    try std.testing.expectEqual(@as(f64, 16.0), @round(curve1.y1));
    try std.testing.expectEqual(@as(f64, 84.0), @round(curve1.x2));
    try std.testing.expectEqual(@as(f64, 10.0), @round(curve1.y2));
    try std.testing.expectEqual(@as(f64, 117.0), @round(curve1.x));
    try std.testing.expectEqual(@as(f64, 27.0), @round(curve1.y));

    try std.testing.expectEqual(@as(f64, 150.0), @round(curve2.x1));
    try std.testing.expectEqual(@as(f64, 43.0), @round(curve2.y1));
    try std.testing.expectEqual(@as(f64, 165.0), @round(curve2.x2));
    try std.testing.expectEqual(@as(f64, 76.0), @round(curve2.y2));
    try std.testing.expectEqual(@as(f64, 150.0), @round(curve2.x));
    try std.testing.expectEqual(@as(f64, 100.0), @round(curve2.y));
}
