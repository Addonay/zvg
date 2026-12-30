//! Port of filtra_kernels/src/pixmap.rs: placed premultiplied RGBA8 pixmaps that the kernels
//! read (`Source`) and write (`Target`), and the row and segment walks over them.
//! Pixels outside of a `Source` are transparent black.

const std = @import("std");
const core = @import("../core.zig");

const IntRect = core.IntRect;

fn stride(width: u32) usize {
    return @max(@as(usize, width) * 4, 1);
}

fn checkLen(len: usize, width: u32, height: u32) void {
    const pixels = std.math.mul(usize, width, height) catch
        @panic("the data length doesn't match the size");
    if (len != pixels * 4) @panic("the data length doesn't match the size");
}

fn end(start: i32, len: u32) i32 {
    const sum = @min(@as(i64, start) + @as(i64, len), std.math.maxInt(i32));
    return @intCast(sum);
}

fn extent(x: i32, y: i32, width: u32, height: u32) IntRect {
    return IntRect.init(x, y, end(x, width), end(y, height));
}

/// Where the bytes of a pixmap lie, and which part of the plane they cover.
const Layout = struct {
    stride: usize,
    /// The top-left pixel of the data, as `[x, y]`.
    origin: [2]i32,
    rect: IntRect,

    const Rows = struct { count: usize, start: usize };

    fn init(width: u32, height: u32, x: i32, y: i32) Layout {
        return .{
            .stride = stride(width),
            .origin = .{ x, y },
            .rect = extent(x, y, width, height),
        };
    }

    fn clip(self: Layout, rect: IntRect) Layout {
        var out = self;
        out.rect = self.rect.intersect(rect);
        return out;
    }

    fn index(self: Layout, x: i32, y: i32) usize {
        const dy: usize = @intCast(y - self.origin[1]);
        const dx: usize = @intCast(x - self.origin[0]);
        return dy * self.stride + dx * 4;
    }

    /// How many rows the covered part has, and the byte where its first one starts.
    fn rows(self: Layout) Rows {
        if (self.rect.isEmpty()) return .{ .count = 0, .start = 0 };
        return .{
            .count = self.rect.height(),
            .start = self.index(self.rect.x0, self.rect.y0),
        };
    }
};

/// A placed pixmap that a kernel reads. Pixels outside of it are transparent black.
pub const Source = struct {
    data: []const u8,
    layout: Layout,

    /// Places premultiplied RGBA8 data with its top-left pixel at `(x, y)`.
    /// Panics if its length doesn't match.
    pub fn init(data: []const u8, width: u32, height: u32, x: i32, y: i32) Source {
        checkLen(data.len, width, height);
        return .{ .data = data, .layout = Layout.init(width, height, x, y) };
    }

    /// The pixels the pixmap covers.
    pub fn rect(self: Source) IntRect {
        return self.layout.rect;
    }

    /// The part of the pixmap within `r`.
    pub fn clip(self: Source, r: IntRect) Source {
        return .{ .data = self.data, .layout = self.layout.clip(r) };
    }

    /// The bytes of row `y` from `x0` to `x1`, or null when they are not all covered.
    pub fn row(self: Source, y: i32, x0: i32, x1: i32) ?[]const u8 {
        const r = self.layout.rect;
        const covered = y >= r.y0 and y < r.y1 and x0 >= r.x0 and x1 <= r.x1 and x0 < x1;
        if (!covered) return null;

        const start = self.layout.index(x0, y);
        return self.data[start .. start + @as(usize, @intCast(x1 - x0)) * 4];
    }

    /// Copies row `y` from column `x0` into `out`, with transparent black outside of the pixmap.
    pub fn copyRow(self: Source, y: i64, x0: i64, out: []u8) void {
        const r = self.layout.rect;
        const x1 = x0 +| @as(i64, @intCast(out.len / 4));
        const from = @min(@max(x0, r.x0), x1);
        const to = @max(@min(x1, r.x1), from);
        const start: usize = @intCast((from - x0) * 4);
        const stop: usize = @intCast((to - x0) * 4);
        // `as i32` truncates in Rust, so the truncation is kept.
        const bytes: ?[]const u8 = if (std.math.cast(i32, y)) |yy|
            self.row(yy, @truncate(from), @truncate(to))
        else
            null;

        @memset(out[0..start], 0);
        if (bytes) |b| {
            @memcpy(out[start..stop], b);
        } else {
            @memset(out[start..stop], 0);
        }
        @memset(out[stop..], 0);
    }

    /// The pixel at `(x, y)`, or null outside of the pixmap.
    pub fn pixel(self: Source, x: i32, y: i32) ?*const [4]u8 {
        const r = self.layout.rect;
        const covered = x >= r.x0 and x < r.x1 and y >= r.y0 and y < r.y1;
        if (!covered) return null;

        const i = self.layout.index(x, y);
        if (i + 4 > self.data.len) return null;
        return self.data[i..][0..4];
    }
};

/// A placed pixmap that a kernel writes completely.
pub const Target = struct {
    data: []u8,
    layout: Layout,

    /// Places premultiplied RGBA8 data with its top-left pixel at `(x, y)`.
    /// Panics if its length doesn't match.
    pub fn init(data: []u8, width: u32, height: u32, x: i32, y: i32) Target {
        checkLen(data.len, width, height);
        return .{ .data = data, .layout = Layout.init(width, height, x, y) };
    }

    /// The pixels the pixmap covers.
    pub fn rect(self: Target) IntRect {
        return self.layout.rect;
    }

    /// The part of the pixmap within `r`.
    pub fn clip(self: Target, r: IntRect) Target {
        return .{ .data = self.data, .layout = self.layout.clip(r) };
    }

    /// Walks the rows of the covered part, each cut to its pixels.
    pub fn rowsMut(self: Target) RowsMut {
        const r = self.layout.rows();
        return .{
            .data = self.data,
            .pos = r.start,
            .stride = self.layout.stride,
            .width = @as(usize, self.layout.rect.width()) * 4,
            .remaining = r.count,
            .y = self.layout.rect.y0,
        };
    }

    /// Copies the first `period` rows over the rows below them, until the covered part is full.
    pub fn repeatRows(self: Target, period: usize) void {
        const r = self.layout.rows();
        const width = @as(usize, self.layout.rect.width()) * 4;
        const row_stride = self.layout.stride;

        var row = period;
        while (row < r.count) : (row += 1) {
            const from = r.start + (row - period) * row_stride;
            const to = r.start + row * row_stride;
            std.mem.copyForwards(u8, self.data[to..][0..width], self.data[from..][0..width]);
        }
    }
};

/// A row of a `Target`, with its `y`.
pub const RowMut = struct { y: i32, row: []u8 };

/// The rows of a `Target`, from the top.
pub const RowsMut = struct {
    data: []u8,
    pos: usize,
    stride: usize,
    width: usize,
    remaining: usize,
    y: i32,

    pub fn next(self: *RowsMut) ?RowMut {
        if (self.remaining == 0) return null;

        const row = self.data[self.pos..][0..self.width];
        const y = self.y;
        self.pos += self.stride;
        self.remaining -= 1;
        self.y += 1;
        return .{ .y = y, .row = row };
    }
};

/// The end of the run that starts at `x`, cut where any rectangle starts or ends, before `x1`.
pub fn segmentEnd(x: i32, x1: i32, rects: []const IntRect) i32 {
    var segment_end = x1;

    for (rects) |rect| {
        if (rect.isEmpty()) continue;

        for ([2]i32{ rect.x0, rect.x1 }) |edge| {
            if (edge > x and edge < segment_end) segment_end = edge;
        }
    }

    return segment_end;
}

/// One run of columns in a row of a target, that every input covers or doesn't cover as a whole.
pub const Segment = struct {
    y: i32,
    x0: i32,
    x1: i32,
    output: []u8,
};

/// The segments of a `Target`, row by row.
pub const Segments = struct {
    rows: RowsMut,
    rect_x0: i32,
    rect_x1: i32,
    rects: []const IntRect,
    y: i32 = 0,
    row: []u8 = &.{},
    /// The next column to start a segment at; past the end of the row when none is left.
    x: i32,

    pub fn init(dst: Target, rects: []const IntRect) Segments {
        const r = dst.rect();
        return .{
            .rows = dst.rowsMut(),
            .rect_x0 = r.x0,
            .rect_x1 = r.x1,
            .rects = rects,
            .x = r.x1,
        };
    }

    pub fn next(self: *Segments) ?Segment {
        while (true) {
            if (self.x < self.rect_x1) {
                const x0 = self.x;
                const x1 = segmentEnd(x0, self.rect_x1, self.rects);
                self.x = x1;

                const from: usize = @intCast((x0 - self.rect_x0) * 4);
                const to: usize = @intCast((x1 - self.rect_x0) * 4);
                return .{
                    .y = self.y,
                    .x0 = x0,
                    .x1 = x1,
                    .output = self.row[from..to],
                };
            }

            const next_row = self.rows.next() orelse return null;
            self.y = next_row.y;
            self.row = next_row.row;
            self.x = self.rect_x0;
        }
    }
};

test "a source reads transparent black outside of itself" {
    const data = [_]u8{ 1, 2, 3, 4, 5, 6, 7, 8 };
    const src = Source.init(&data, 2, 1, 1, 0);

    try std.testing.expect(src.row(0, 0, 1) == null);
    try std.testing.expectEqualSlices(u8, data[0..4], src.row(0, 1, 2).?);

    var out: [12]u8 = undefined;
    @memset(&out, 0xff);
    src.copyRow(0, 0, &out);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0, 0, 0, 0, 1, 2, 3, 4, 5, 6, 7, 8 }, &out);
}

test "a target walks its rows and repeats them" {
    var data = std.mem.zeroes([32]u8);
    const dst = Target.init(&data, 2, 4, 0, 0);

    var rows = dst.rowsMut();
    var count: usize = 0;
    while (rows.next()) |r| : (count += 1) {
        try std.testing.expectEqual(@as(i32, @intCast(count)), r.y);
        try std.testing.expectEqual(@as(usize, 8), r.row.len);
    }
    try std.testing.expectEqual(@as(usize, 4), count);

    data[0] = 9;
    dst.repeatRows(1);
    try std.testing.expectEqual(@as(u8, 9), data[24]);
}

test "segments cut a row where a rectangle starts or ends" {
    var data = std.mem.zeroes([16]u8);
    const dst = Target.init(&data, 4, 1, 0, 0);
    const rects = [_]IntRect{IntRect.init(1, 0, 3, 1)};

    var segments = Segments.init(dst, &rects);
    const first = segments.next().?;
    try std.testing.expectEqual(@as(i32, 0), first.x0);
    try std.testing.expectEqual(@as(i32, 1), first.x1);
    try std.testing.expectEqual(@as(usize, 4), first.output.len);
    try std.testing.expectEqual(@as(i32, 1), segments.next().?.x0);
    try std.testing.expectEqual(@as(i32, 3), segments.next().?.x0);
    try std.testing.expect(segments.next() == null);
}
