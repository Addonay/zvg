//! Port of resvg/crates/resvg/src/geom.rs.
const pathlib = @import("../path/root.zig");

/// Fits the current rect into the specified bounds.
pub fn fitToRect(r: pathlib.IntRect, bounds: pathlib.IntRect) ?pathlib.IntRect {
    var left = r.left();
    if (left < bounds.left()) {
        left = bounds.left();
    }

    var top = r.top();
    if (top < bounds.top()) {
        top = bounds.top();
    }

    var right = r.right();
    if (right > bounds.right()) {
        right = bounds.right();
    }

    var bottom = r.bottom();
    if (bottom > bounds.bottom()) {
        bottom = bounds.bottom();
    }

    return pathlib.IntRect.fromLtrb(left, top, right, bottom);
}
