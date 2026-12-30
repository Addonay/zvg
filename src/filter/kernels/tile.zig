//! Port of filtra_kernels/src/tile.rs: `feTile`.

const core = @import("../core.zig");
const pixmap = @import("pixmap.zig");
const flood_kernel = @import("flood.zig");

const IntRect = core.IntRect;
const Source = pixmap.Source;
const Target = pixmap.Target;

/// `feTile`.
pub fn tile(src: Source, dst: Target, cell: IntRect) void {
    const rect = dst.rect();

    if (cell.isEmpty()) return flood_kernel.flood(dst, [4]u8{ 0, 0, 0, 0 });

    const cell_width: usize = cell.width();
    const period = cell_width *| 4;
    const first = wrap(rect.x0, cell.x0, cell.width());

    var rows = dst.rowsMut();
    var taken: usize = 0;
    while (taken < cell.height()) : (taken += 1) {
        const r = rows.next() orelse break;

        const source_y = wrap(r.y, cell.y0, cell.height());
        const filled = @min(period, r.row.len);
        const head_wide = (@as(i64, cell.x1) - @as(i64, first)) * 4;
        const head: usize = @intCast(@min(head_wide, @as(i64, @intCast(filled))));

        src.copyRow(source_y, first, r.row[0..head]);
        src.copyRow(source_y, cell.x0, r.row[head..filled]);
        repeat(r.row, filled);
    }

    dst.repeatRows(cell.height());
}

/// The column (or row) of the cell that repeats at `x`.
fn wrap(x: i32, start: i32, len: u32) i32 {
    const offset = @mod(@as(i64, x) - @as(i64, start), @as(i64, len));
    return @intCast(@as(i64, start) + offset);
}

/// Copies the first `filled` bytes over the rest of `data`, again and again.
fn repeat(data: []u8, filled_in: usize) void {
    var filled = filled_in;
    while (filled < data.len) {
        const len = @min(filled, data.len - filled);
        @memcpy(data[filled..][0..len], data[0..len]);
        filled += len;
    }
}
