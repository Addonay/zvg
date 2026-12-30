//! Port of resvg/crates/svgtypes/src/angle.rs.

const std = @import("std");
const Error = @import("error.zig").Error;
const Stream = @import("stream.zig").Stream;
const number = @import("number.zig");

/// List of all SVG angle units.
pub const AngleUnit = enum {
    degrees,
    gradians,
    radians,
    turns,
};

/// Representation of the [`<angle>`] type.
///
/// [`<angle>`]: https://www.w3.org/TR/css-values-3/#angles
pub const Angle = struct {
    number: f64,
    unit: AngleUnit,

    /// Constructs a new angle.
    pub fn init(n: f64, unit: AngleUnit) Angle {
        return .{ .number = n, .unit = unit };
    }

    /// Converts angle to degrees.
    pub fn toDegrees(self: Angle) f64 {
        return switch (self.unit) {
            .degrees => self.number,
            .gradians => self.number * 180.0 / 200.0,
            // Same as Rust's `f64::to_degrees`.
            .radians => self.number * (180.0 / std.math.pi),
            .turns => self.number * 360.0,
        };
    }

    pub fn fromStr(text: []const u8) Error!Angle {
        return Stream.parseAll(Angle, text, Stream.parseAngle);
    }
};

/// Parses angle from the stream.
///
/// <https://www.w3.org/TR/SVG2/types.html#InterfaceSVGAngle>
///
/// Suffix must be lowercase, otherwise it will be an error.
pub fn parseAngle(self: *Stream) Error!Angle {
    const n = try number.parseNumber(self);
    const unit = parseAngleUnit(self) orelse .degrees;
    return Angle.init(n, unit);
}

pub fn parseAngleUnit(self: *Stream) ?AngleUnit {
    const UNITS = [_]struct { []const u8, AngleUnit }{
        .{ "deg", .degrees },
        .{ "grad", .gradians },
        .{ "rad", .radians },
        .{ "turn", .turns },
    };
    for (UNITS) |u| {
        if (self.eat(u[0])) return u[1];
    }
    return null;
}

test "angle units" {
    const cases = [_]struct { []const u8, Angle }{
        .{ "1", Angle.init(1.0, .degrees) },
        .{ "1deg", Angle.init(1.0, .degrees) },
        .{ "1grad", Angle.init(1.0, .gradians) },
        .{ "1rad", Angle.init(1.0, .radians) },
        .{ "1turn", Angle.init(1.0, .turns) },
        .{ "1turn ", Angle.init(1.0, .turns) },
    };
    for (cases) |c| {
        try std.testing.expectEqualDeep(c[1], try Angle.fromStr(c[0]));
    }
}

test "angle errors" {
    var s = Stream{ .text = "1q" };
    try std.testing.expectEqualDeep(Angle.init(1.0, .degrees), try parseAngle(&s));
    try std.testing.expectError(error.InvalidNumber, parseAngle(&s));
    try std.testing.expectError(error.UnexpectedData, Angle.fromStr("1degq"));
}
