//! Port of filtra_kernels/src/color_space.rs: the conversion between sRGB and linear RGB.

const std = @import("std");
const Allocator = std.mem.Allocator;
const core = @import("../core.zig");
const pixmap = @import("pixmap.zig");

const Source = pixmap.Source;
const Target = pixmap.Target;

/// In f64, so that the result is the nearest f32, as the C library's is.
fn powf(x: f32, y: f32) f32 {
    return @floatCast(std.math.pow(f64, x, y));
}

/// The conversion between the color spaces of `color-interpolation-filters`.
pub fn convert(arena: Allocator, src: Source, dst: Target, from: core.ColorSpace, to: core.ColorSpace) Allocator.Error!void {
    const table: ?*const [256][256]u8 = if (from != to) try buildTable(arena, to == .linear_rgb) else null;

    const rects = [_]core.IntRect{src.rect()};
    var segments = pixmap.Segments.init(dst, &rects);
    while (segments.next()) |segment| {
        const source = src.row(segment.y, segment.x0, segment.x1);
        const output = segment.output;

        if (source == null) {
            @memset(output, 0);
        } else if (table == null) {
            @memcpy(output, source.?);
        } else {
            const results_of = table.?;
            var i: usize = 0;
            while (i + 4 <= output.len) : (i += 4) {
                const pixel = source.?[i..][0..4];
                const results = &results_of[pixel[3]];
                output[i..][0..4].* = .{
                    results[pixel[0]],
                    results[pixel[1]],
                    results[pixel[2]],
                    pixel[3],
                };
            }
        }
    }
}

const Table = [256][256]u8;
const Cache = struct {
    const State = enum(u8) { empty, building, ready };
    state: std.atomic.Value(State) = .init(.empty),
    table: Table = undefined,
};

// One immutable table per transfer direction. A concurrent first caller can
// use its own arena instead of waiting for another thread to finish.
var tables: [2]Cache = .{ .{}, .{} };

fn buildTable(arena: Allocator, to_linear: bool) Allocator.Error!*const Table {
    const cache = &tables[@intFromBool(to_linear)];
    if (cache.state.load(.acquire) == .ready) return &cache.table;
    if (cache.state.cmpxchgStrong(.empty, .building, .monotonic, .monotonic) == null) {
        fillTable(&cache.table, to_linear);
        cache.state.store(.ready, .release);
        return &cache.table;
    }
    const local = try arena.create(Table);
    fillTable(local, to_linear);
    return local;
}

fn fillTable(table: *Table, to_linear: bool) void {
    @memset(&table[0], 0);
    for (table[1..], 1..) |*row, alpha_index| {
        const alpha: f32 = @floatFromInt(alpha_index);

        for (0..alpha_index) |color_index| {
            const color: f32 = @as(f32, @floatFromInt(color_index)) / alpha;
            const converted = if (to_linear) srgbToLinear(color) else linearToSrgb(color);
            row[color_index] = std.math.lossyCast(u8, converted * alpha + 0.5);
        }

        @memset(row[alpha_index..], @intCast(alpha_index));
    }
}

fn srgbToLinear(c: f32) f32 {
    if (c <= 0.04045) {
        return c / 12.92;
    } else {
        const base: f32 = (c + 0.055) / 1.055;
        return powf(base, 2.4);
    }
}

fn linearToSrgb(c: f32) f32 {
    if (c <= 0.0031308) {
        return c * 12.92;
    } else {
        const exponent: f32 = @as(f32, 1.0) / @as(f32, 2.4);
        return 1.055 * powf(c, exponent) - 0.055;
    }
}

test "both transfer directions reuse exact tables without arena allocations" {
    for ([_]bool{ false, true }) |linear| {
        const cached = try buildTable(std.testing.failing_allocator, linear);
        try std.testing.expect(cached == try buildTable(std.testing.failing_allocator, linear));
        var expected: Table = undefined;
        fillTable(&expected, linear);
        try std.testing.expectEqualSlices(u8, std.mem.asBytes(&expected), std.mem.asBytes(cached));
    }
}
