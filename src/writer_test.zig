//! Tests for `writer.zig`: small trees built by hand, written, and compared
//! with the text that usvg's writer gives for them.
const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const tr = @import("tree.zig");
const pathlib = @import("path/root.zig");
const writer = @import("writer.zig");

fn newTree(w: f32, h: f32) !tr.Tree {
    const arena = try testing.allocator.create(std.heap.ArenaAllocator);
    arena.* = .init(testing.allocator);
    return .{
        .arena = arena,
        .size = .{ .width = w, .height = h },
        .root = .empty,
    };
}

/// A path around the rectangle, allocated in `a`.
fn rectPath(a: Allocator, l: f32, t: f32, r: f32, b: f32) !*tr.Path {
    const rect = pathlib.Rect.fromLtrb(l, t, r, b).?;
    const data = try a.create(pathlib.Path);
    data.* = try pathlib.PathBuilder.fromRect(a, rect);
    const path = try a.create(tr.Path);
    path.* = .{ .data = data };
    return path;
}

/// Writes `t` with `opt` and checks the text against `expected`.
fn expectWritten(t: *const tr.Tree, opt: writer.WriteOptions, expected: []const u8) !void {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try writer.write(testing.allocator, t, opt, &out.writer);
    try testing.expectEqualStrings(expected, out.written());
}

test "a single filled path" {
    var t = try newTree(10, 10);
    defer t.deinit();
    const a = t.arena.allocator();

    const path = try rectPath(a, 0, 0, 10, 10);
    path.fill = .{};
    try t.root.children.append(a, .{ .path = path });

    try expectWritten(&t, .{},
        \\<svg width="10" height="10" xmlns="http://www.w3.org/2000/svg">
        \\    <path fill="#000000" stroke="none" d="M 0 0 L 10 0 L 10 10 L 0 10 Z"/>
        \\</svg>
        \\
    );
}

test "no indentation writes one line" {
    var t = try newTree(10, 10);
    defer t.deinit();
    const a = t.arena.allocator();

    const path = try rectPath(a, 0, 0, 10, 10);
    try t.root.children.append(a, .{ .path = path });

    try expectWritten(&t, .{ .indent = .none },
        \\<svg width="10" height="10" xmlns="http://www.w3.org/2000/svg"><path fill="none" stroke="none" d="M 0 0 L 10 0 L 10 10 L 0 10 Z"/></svg>
    );
}

test "groups, transforms, opacity, id prefix and quotes in ids" {
    var t = try newTree(20, 20);
    defer t.deinit();
    const a = t.arena.allocator();

    const path = try rectPath(a, 0, 0, 4, 4);
    path.id = "p\"1";
    const group = try a.create(tr.Group);
    group.* = .{
        .id = "g1",
        .opacity = 0.5,
        .transform = .fromRow(1, 0, 0, 1, 10, 20),
    };
    try group.children.append(a, .{ .path = path });
    try t.root.children.append(a, .{ .group = group });

    try expectWritten(&t, .{ .id_prefix = "pre-" },
        \\<svg width="20" height="20" xmlns="http://www.w3.org/2000/svg">
        \\    <g id="pre-g1" opacity="0.5" transform="matrix(1 0 0 1 10 20)">
        \\        <path id="pre-p&quot;1" fill="none" stroke="none" d="M 0 0 L 4 0 L 4 4 L 0 4 Z"/>
        \\    </g>
        \\</svg>
        \\
    );
}

test "numbers: fractions, rounding to the precision, and no exponent" {
    var t = try newTree(20, 20);
    defer t.deinit();
    const a = t.arena.allocator();

    // 0.5 stays, 1e-9 rounds to zero at the default precision of 8 digits.
    // 12.25 * 1e8 is not exact in f32, so it would come out as 12.249999 (usvg does the same).
    const path = try rectPath(a, 0.5, 1e-9, 12.5, 3);
    try t.root.children.append(a, .{ .path = path });

    try expectWritten(&t, .{},
        \\<svg width="20" height="20" xmlns="http://www.w3.org/2000/svg">
        \\    <path fill="none" stroke="none" d="M 0.5 0 L 12.5 0 L 12.5 3 L 0.5 3 Z"/>
        \\</svg>
        \\
    );
}

test "stroke, hidden path and a gradient in defs" {
    var t = try newTree(10, 10);
    defer t.deinit();
    const a = t.arena.allocator();

    const stops = try a.dupe(tr.Stop, &.{
        .{ .offset = 0, .color = .rgb(255, 0, 0), .opacity = 1 },
        .{ .offset = 1, .color = .rgb(0, 0, 255), .opacity = 0.5 },
    });
    const lg = try a.create(tr.LinearGradient);
    lg.* = .{
        .base = .{
            .id = "lg1",
            .units = .object_bounding_box,
            .transform = .identity,
            .spread_method = .pad,
            .color_interpolation = .srgb,
            .stops = stops,
        },
        .x1 = 0,
        .y1 = 0,
        .x2 = 1,
        .y2 = 0,
    };

    const dash = [_]f32{ 1, 2.5 };
    const path = try rectPath(a, 0, 0, 10, 10);
    path.fill = .{ .paint = .{ .linear_gradient = lg } };
    path.stroke = .{
        .paint = .{ .color = .rgb(0, 128, 255) },
        .dasharray = &dash,
        .width = 2.5,
        .linecap = .round,
        .linejoin = .bevel,
    };
    path.visible = false;
    try t.root.children.append(a, .{ .path = path });
    try t.collect();

    try expectWritten(&t, .{},
        \\<svg width="10" height="10" xmlns="http://www.w3.org/2000/svg">
        \\    <defs>
        \\        <linearGradient id="lg1" x1="0" y1="0" x2="1" y2="0">
        \\            <stop offset="0" stop-color="#ff0000"/>
        \\            <stop offset="1" stop-color="#0000ff" stop-opacity="0.5"/>
        \\        </linearGradient>
        \\    </defs>
        \\    <path fill="url(#lg1)" stroke="#0080ff" stroke-width="2.5" stroke-linecap="round" stroke-linejoin="bevel" stroke-dasharray="1 2.5" visibility="hidden" d="M 0 0 L 10 0 L 10 10 L 0 10 Z"/>
        \\</svg>
        \\
    );
}
