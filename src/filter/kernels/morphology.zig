//! Port of filtra_kernels/src/morphology.rs: `feMorphology`.
//!
//! The erode and dilate windows use van Herk/Gil-Werman: each window is a suffix of one block of
//! `2r + 1` rows combined with a prefix of the next, so the cost doesn't depend on the radius.

const std = @import("std");
const Allocator = std.mem.Allocator;
const types = @import("../types.zig");
const simd = @import("simd.zig");
const pixmap = @import("pixmap.zig");

const U8x32 = simd.U8x32;
const U32x8 = simd.U32x8;
const Source = simd.Source;
const Target = simd.Target;
const RowMut = pixmap.RowMut;

const BAND = 8;

/// `feMorphology`, with the radii in pixels.
pub fn morphology(arena: Allocator, src: Source, dst: Target, operator: types.MorphologyOperator, radius: [2]u32) Allocator.Error!void {
    const dilate = operator == .dilate;
    try morphologyInner(arena, dilate, src, dst, radius[0], radius[1]);
}

fn morphologyInner(arena: Allocator, dilate: bool, src: Source, dst: Target, rx: u32, ry: u32) Allocator.Error!void {
    const rect = dst.rect();
    const source = src.rect();
    const x0_wide = @max(@as(i64, rect.x0) - @as(i64, rx), @as(i64, source.x0));
    const x1_wide = @min(@as(i64, rect.x1) + @as(i64, rx), @as(i64, source.x1));
    const x0: i32 = @intCast(x0_wide);
    const x1: i32 = @intCast(@max(x1_wide, x0_wide));
    const width: u32 = @intCast(x1 - x0);
    const height = rect.height();

    const columns = try arena.alloc(u8, @as(usize, width) * height * 4);
    @memset(columns, 0);
    var scratch: std.ArrayList(u8) = .empty;

    const target = Target.init(columns, width, height, x0, rect.y0);
    try vertical(arena, dilate, src, target, ry, &scratch);
    const columns_src = Source.init(columns, width, height, x0, rect.y0);
    try horizontal(arena, dilate, columns_src, dst, rx, &scratch);
}

/// The rows of the source that the vertical pass reads, cut to the columns of the target.
const VerticalLines = struct {
    src: Source,
    x0: i32,
    x1: i32,

    fn line(self: VerticalLines, y: i64) []const u8 {
        return self.src.row(@truncate(y), self.x0, self.x1) orelse &.{};
    }
};

/// The columns of the transposed band, each with the bytes of its `BAND` rows.
const ColumnLines = struct {
    columns: []const u8,
    x0: i32,

    fn line(self: ColumnLines, x: i64) []const u8 {
        const from: usize = @intCast((x - @as(i64, self.x0)) * BAND * 4);
        return self.columns[from..][0 .. BAND * 4];
    }
};

fn vertical(arena: Allocator, dilate: bool, src: Source, dst: Target, r: u32, scratch: *std.ArrayList(u8)) Allocator.Error!void {
    const rect = dst.rect();
    const source = src.rect();
    const first = @as(i64, rect.y0) - @as(i64, r);
    const present = [2]i64{ source.y0, source.y1 };
    const len = @as(usize, rect.width()) * 4;
    const lines = VerticalLines{ .src = src, .x0 = rect.x0, .x1 = rect.x1 };
    var outputs = Peekable(RowSlices){ .inner = .{ .rows = dst.rowsMut() } };

    try sliding(arena, dilate, lines, present, first, r, len, scratch, &outputs);
}

fn horizontal(arena: Allocator, dilate: bool, src: Source, dst: Target, r: u32, scratch: *std.ArrayList(u8)) Allocator.Error!void {
    const rect = dst.rect();
    const source = src.rect();
    const width: usize = rect.width();
    const first = @as(i64, rect.x0) - @as(i64, r);
    const columns = try arena.alloc(u8, @as(usize, source.width()) * BAND * 4);
    @memset(columns, 0);
    const results = try arena.alloc(u8, width * BAND * 4);
    @memset(results, 0);

    var rows = dst.rowsMut();
    while (true) {
        var band: [BAND]?RowMut = undefined;
        for (&band) |*slot| slot.* = rows.next();

        const first_row = band[0] orelse return;
        const y = first_row.y;

        var inputs: [BAND]?[]const u8 = undefined;
        for (0..BAND) |k| {
            inputs[k] = if (band[k] != null)
                src.row(y + @as(i32, @intCast(k)), source.x0, source.x1)
            else
                null;
        }
        transpose(inputs, columns);

        const lines = ColumnLines{ .columns = columns, .x0 = source.x0 };
        var outputs = Peekable(ChunkSlices){ .inner = .{ .buf = results, .stride = BAND * 4 } };
        const present = [2]i64{ source.x0, source.x1 };
        try sliding(arena, dilate, lines, present, first, r, BAND * 4, scratch, &outputs);

        var out_rows: [BAND]?[]u8 = undefined;
        for (0..BAND) |k| out_rows[k] = if (band[k]) |b| b.row else null;
        untranspose(results, &out_rows);
    }
}

/// The rows of a target, as the output slices of a pass.
const RowSlices = struct {
    rows: pixmap.RowsMut,

    fn nextSlice(self: *RowSlices) ?[]u8 {
        const next_row = self.rows.next() orelse return null;
        return next_row.row;
    }
};

/// The full chunks of a buffer, each `stride` bytes long, as the output slices of a pass.
const ChunkSlices = struct {
    buf: []u8,
    stride: usize,
    pos: usize = 0,

    fn nextSlice(self: *ChunkSlices) ?[]u8 {
        if (self.pos + self.stride > self.buf.len) return null;
        const out = self.buf[self.pos..][0..self.stride];
        self.pos += self.stride;
        return out;
    }
};

/// A walk over slices that can look at the next one before taking it, as Rust's `peekable`.
fn Peekable(comptime Inner: type) type {
    return struct {
        const Self = @This();

        inner: Inner,
        has_peek: bool = false,
        peeked: ?[]u8 = null,

        fn peek(self: *Self) ?[]u8 {
            if (!self.has_peek) {
                self.peeked = self.inner.nextSlice();
                self.has_peek = true;
            }
            return self.peeked;
        }

        fn next(self: *Self) ?[]u8 {
            if (self.has_peek) {
                self.has_peek = false;
                return self.peeked;
            }
            return self.inner.nextSlice();
        }
    };
}

/// Grows or shrinks a scratch list to `n` bytes, with zeros where it grows.
fn resizeZeroed(list: *std.ArrayList(u8), arena: Allocator, n: usize) Allocator.Error!void {
    const old = list.items.len;
    try list.resize(arena, n);
    if (n > old) @memset(list.items[old..], 0);
}

/// The van Herk/Gil-Werman pass: for each output line, the min or max of the `2r + 1` lines
/// around it, with the lines outside of `present` counted as transparent.
fn sliding(
    arena: Allocator,
    dilate: bool,
    lines: anytype,
    present: [2]i64,
    first: i64,
    r: u32,
    len: usize,
    scratch: *std.ArrayList(u8),
    outputs: anytype,
) Allocator.Error!void {
    const window: i64 = 2 * @as(i64, r) + 1;
    var block = first;

    while (outputs.peek() != null) {
        const lo = @max(block, present[0]);
        const hi = @min(block + window, present[1]);
        const stored: usize = @intCast(@max(hi - lo, 0));

        try resizeZeroed(scratch, arena, (stored + 1) * len);
        const suffixes = scratch.items[0 .. stored * len];
        const prefix = scratch.items[stored * len ..][0..len];

        var k = stored;
        while (k > 0) {
            k -= 1;
            const output = suffixes[k * len ..][0..len];
            const current = lines.line(lo + @as(i64, @intCast(k)));

            if (k + 1 < stored) {
                minMax(dilate, current, suffixes[(k + 1) * len ..][0..len], output);
            } else if (hi < block + window) {
                minMax(dilate, current, null, output);
            } else {
                @memcpy(output, current);
            }
        }

        @memset(prefix, if (dilate) 0 else 255);

        var j: i64 = 0;
        while (j < window) : (j += 1) {
            const output = outputs.next() orelse return;

            if (j > 0) {
                const i = block + window + j - 1;
                const incoming: ?[]const u8 = if (i >= present[0] and i < present[1]) lines.line(i) else null;
                accumulate(dilate, incoming, prefix);
            }

            const suffix = suffixOf(suffixes, len, block + j, lo, hi, stored, dilate);
            minMax(dilate, suffix, prefix, output);
        }

        block += window;
    }
}

/// The suffix of the block that starts at `i`, or null where it is transparent.
fn suffixOf(suffixes: []const u8, len: usize, i: i64, lo: i64, hi: i64, stored: usize, dilate: bool) ?[]const u8 {
    const transparent = i >= hi or stored == 0 or (i < lo and !dilate);
    if (transparent) return null;

    const index: usize = @intCast(@max(i, lo) - lo);
    return suffixes[index * len ..][0..len];
}

/// `output` combined with `row` (zero where `row` is null), in place.
fn accumulate(dilate: bool, row: ?[]const u8, output: []u8) void {
    var chunks: simd.ChunkIter(1) = .init(.{row}, output);
    while (chunks.next()) |item| {
        const current = item.output.*;
        item.output.* = apply(dilate, current, simd.loadBytes(item.inputs[0]));
    }
}

/// `output` is the min or max of `a` and `b`, where a null input counts as zero.
fn minMax(dilate: bool, a: ?[]const u8, b: ?[]const u8, output: []u8) void {
    var chunks: simd.ChunkIter(2) = .init(.{ a, b }, output);
    while (chunks.next()) |item| {
        item.output.* = apply(dilate, simd.loadBytes(item.inputs[0]), simd.loadBytes(item.inputs[1]));
    }
}

fn apply(dilate: bool, a: U8x32, b: U8x32) U8x32 {
    return if (dilate) @max(a, b) else @min(a, b);
}

/// Copies `rows` into `columns`, where column `x` holds the `BAND` bytes of pixel `x` in the rows.
fn transpose(rows: [BAND]?[]const u8, columns: []u8) void {
    const width = columns.len / (BAND * 4);
    const full = width / BAND * BAND;

    var x: usize = 0;
    while (x < full) : (x += BAND) {
        var vectors = std.mem.zeroes([BAND]U32x8);
        for (&vectors, rows) |*vector, row| {
            if (row) |bytes| {
                const chunk: [32]u8 = bytes[x * 4 ..][0..32].*;
                vector.* = @bitCast(@as(U8x32, chunk));
            }
        }

        const transposed = transpose8(vectors);
        for (transposed, 0..) |vector, k| {
            const column = columns[(x + k) * BAND * 4 ..][0..32];
            column.* = @as(U8x32, @bitCast(vector));
        }
    }

    for (full..width) |px| {
        for (rows, 0..) |row, k| {
            const pixel = columns[(px * BAND + k) * 4 ..][0..4];
            assign(if (row) |bytes| bytes[px * 4 ..][0..4] else null, pixel);
        }
    }
}

/// The inverse of `transpose`, into the rows that exist.
fn untranspose(columns: []const u8, rows: *[BAND]?[]u8) void {
    const width = columns.len / (BAND * 4);
    const full = width / BAND * BAND;

    var x: usize = 0;
    while (x < full) : (x += BAND) {
        var vectors = std.mem.zeroes([BAND]U32x8);
        for (&vectors, 0..) |*vector, k| {
            const chunk: [32]u8 = columns[(x + k) * BAND * 4 ..][0..32].*;
            vector.* = @bitCast(@as(U8x32, chunk));
        }

        const transposed = transpose8(vectors);
        for (rows, transposed) |row, vector| {
            if (row) |bytes| {
                bytes[x * 4 ..][0..32].* = @as(U8x32, @bitCast(vector));
            }
        }
    }

    for (full..width) |px| {
        for (rows, 0..) |row, k| {
            if (row) |bytes| {
                @memcpy(bytes[px * 4 ..][0..4], columns[(px * BAND + k) * 4 ..][0..4]);
            }
        }
    }
}

/// Copies `source` into `pixel`, or clears `pixel` where there is no source.
fn assign(source: ?[]const u8, pixel: []u8) void {
    if (source) |bytes| {
        @memcpy(pixel, bytes);
    } else {
        @memset(pixel, 0);
    }
}

/// Transposes an 8×8 matrix of 32-bit lanes. Each round rotates the 6 bits of (vector, lane) by
/// one, so three rounds swap them.
fn transpose8(vectors_in: [8]U32x8) [8]U32x8 {
    var vectors = vectors_in;

    for (0..3) |_| {
        var next = vectors;

        for (0..4) |i| {
            const pair = interleave(vectors[i], vectors[i + 4]);
            next[2 * i] = pair[0];
            next[2 * i + 1] = pair[1];
        }

        vectors = next;
    }

    return vectors;
}

/// The two halves of `a` and `b` interleaved: `a0 b0 a1 b1 a2 b2 a3 b3` and then the rest.
fn interleave(a: U32x8, b: U32x8) [2]U32x8 {
    const joined = std.simd.interlace(.{ a, b });
    return .{ std.simd.extract(joined, 0, 8), std.simd.extract(joined, 8, 8) };
}

test "transpose8 swaps rows and columns" {
    var vectors: [8]U32x8 = undefined;
    for (0..8) |row| {
        inline for (0..8) |lane| vectors[row][lane] = @intCast(row * 8 + lane);
    }

    const out = transpose8(vectors);
    for (0..8) |row| {
        inline for (0..8) |lane| {
            try std.testing.expectEqual(@as(u32, @intCast(lane * 8 + row)), out[row][lane]);
        }
    }
}

test "morphology erodes and dilates a row" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // A row of four pixels, with one opaque red pixel at x = 1.
    const data = [_]u8{ 0, 0, 0, 0, 255, 0, 0, 255, 0, 0, 0, 0, 0, 0, 0, 0 };
    const src = Source.init(&data, 4, 1, 0, 0);

    var out_dilate = std.mem.zeroes([16]u8);
    try morphology(arena, src, Target.init(&out_dilate, 4, 1, 0, 0), .dilate, .{ 1, 0 });
    try std.testing.expectEqualSlices(u8, &[_]u8{ 255, 0, 0, 255, 255, 0, 0, 255, 255, 0, 0, 255, 0, 0, 0, 0 }, out_dilate[0..16]);

    var out_erode = std.mem.zeroes([16]u8);
    try morphology(arena, src, Target.init(&out_erode, 4, 1, 0, 0), .erode, .{ 1, 0 });
    try std.testing.expectEqualSlices(u8, &std.mem.zeroes([16]u8), &out_erode);
}
