//! Port of filtra_kernels/src/flood.rs: `feFlood`.

const pixmap = @import("pixmap.zig");

const Target = pixmap.Target;

/// `feFlood`.
pub fn flood(dst: Target, color: [4]u8) void {
    var rows = dst.rowsMut();
    while (rows.next()) |r| {
        var i: usize = 0;
        while (i + 4 <= r.row.len) : (i += 4) {
            r.row[i..][0..4].* = color;
        }
    }
}
