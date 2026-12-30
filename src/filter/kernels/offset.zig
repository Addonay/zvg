//! Port of filtra_kernels/src/offset.rs: `feOffset`, by whole pixels.

const pixmap = @import("pixmap.zig");

const Source = pixmap.Source;
const Target = pixmap.Target;

/// `feOffset`, by whole pixels.
pub fn offset(src: Source, dst: Target, off: [2]i64) void {
    const dx = off[0];
    const dy = off[1];
    const x = @as(i64, dst.rect().x0) -| dx;

    var rows = dst.rowsMut();
    while (rows.next()) |r| {
        src.copyRow(@as(i64, r.y) -| dy, x, r.row);
    }
}
