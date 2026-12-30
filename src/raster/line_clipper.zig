//! Port of tiny-skia/src/line_clipper.rs: clips a line to a rect, in Y and
//! then in X, chopping it into up to three pieces.

const std = @import("std");
const tiny_path = @import("../path/root.zig");
const Point = tiny_path.Point;
const Rect = tiny_path.Rect;
const scalar = tiny_path.scalar;

pub const MAX_POINTS: usize = 4;

/// Clips the line `src` to `clip_rect`. The result is written into `points`
/// and a slice of it is returned; it is empty when the line is out of the clip.
pub fn clip(
    src: *const [2]Point,
    clip_rect: *const Rect,
    can_cull_to_the_right: bool,
    points: *[MAX_POINTS]Point,
) []const Point {
    var index0: usize = undefined;
    var index1: usize = undefined;
    if (src[0].y < src[1].y) {
        index0 = 0;
        index1 = 1;
    } else {
        index0 = 1;
        index1 = 0;
    }

    // Check if we're completely clipped out in Y (above or below)

    if (src[index1].y <= clip_rect.top) {
        // we're above the clip
        return &.{};
    }

    if (src[index0].y >= clip_rect.bottom) {
        // we're below the clip
        return &.{};
    }

    // Chop in Y to produce a single segment, stored in tmp[0..1]

    var tmp = src.*;

    // now compute intersections
    if (src[index0].y < clip_rect.top) {
        tmp[index0] = Point.fromXy(sectWithHorizontal(src, clip_rect.top), clip_rect.top);
        std.debug.assert(isBetweenUnsorted(tmp[index0].x, src[0].x, src[1].x));
    }

    if (tmp[index1].y > clip_rect.bottom) {
        tmp[index1] = Point.fromXy(sectWithHorizontal(src, clip_rect.bottom), clip_rect.bottom);
        std.debug.assert(isBetweenUnsorted(tmp[index1].x, src[0].x, src[1].x));
    }

    // Chop it into 1..3 segments that are wholly within the clip in X.

    // temp storage for up to 3 segments
    var result_storage: [MAX_POINTS]Point = @splat(Point.zero);
    var line_count: usize = 1;
    var reverse: bool = undefined;

    if (src[0].x < src[1].x) {
        index0 = 0;
        index1 = 1;
        reverse = false;
    } else {
        index0 = 1;
        index1 = 0;
        reverse = true;
    }

    var result: []const Point = undefined;
    if (tmp[index1].x <= clip_rect.left) {
        // wholly to the left
        tmp[0].x = clip_rect.left;
        tmp[1].x = clip_rect.left;
        reverse = false;
        result = &tmp;
    } else if (tmp[index0].x >= clip_rect.right) {
        // wholly to the right
        if (can_cull_to_the_right) {
            return &.{};
        }

        tmp[0].x = clip_rect.right;
        tmp[1].x = clip_rect.right;
        reverse = false;
        result = &tmp;
    } else {
        var offset: usize = 0;

        if (tmp[index0].x < clip_rect.left) {
            result_storage[offset] = Point.fromXy(clip_rect.left, tmp[index0].y);
            offset += 1;
            result_storage[offset] =
                Point.fromXy(clip_rect.left, sectClampWithVertical(&tmp, clip_rect.left));
            std.debug.assert(isBetweenUnsorted(
                result_storage[offset].y,
                tmp[0].y,
                tmp[1].y,
            ));
        } else {
            result_storage[offset] = tmp[index0];
        }
        offset += 1;

        if (tmp[index1].x > clip_rect.right) {
            result_storage[offset] =
                Point.fromXy(clip_rect.right, sectClampWithVertical(&tmp, clip_rect.right));
            std.debug.assert(isBetweenUnsorted(
                result_storage[offset].y,
                tmp[0].y,
                tmp[1].y,
            ));
            offset += 1;
            result_storage[offset] = Point.fromXy(clip_rect.right, tmp[index1].y);
        } else {
            result_storage[offset] = tmp[index1];
        }

        line_count = offset;
        result = &result_storage;
    }

    // Now copy the results into the caller's lines[] parameter
    if (reverse) {
        // copy the pts in reverse order to maintain winding order
        for (0..line_count + 1) |i| {
            points[line_count - i] = result[i];
        }
    } else {
        const len = line_count + 1;
        @memcpy(points[0..len], result[0..len]);
    }

    return points[0 .. line_count + 1];
}

fn sectWithHorizontal(src: *const [2]Point, y: f32) f32 {
    const dy = src[1].y - src[0].y;
    if (scalar.isNearlyZero(dy)) {
        return scalar.ave(src[0].x, src[1].x);
    } else {
        // need the extra precision so we don't compute a value that exceeds
        // our original limits
        const x0: f64 = @as(f64, src[0].x);
        const y0: f64 = @as(f64, src[0].y);
        const x1: f64 = @as(f64, src[1].x);
        const y1: f64 = @as(f64, src[1].y);
        const result = x0 + (@as(f64, y) - y0) * (x1 - x0) / (y1 - y0);

        // The computed X value might still exceed [X0..X1] due to quantum flux
        // when the doubles were added and subtracted, so we have to pin the
        // answer :(
        return @floatCast(pinUnsortedF64(result, x0, x1));
    }
}

fn isBetweenUnsorted(value: f32, limit0: f32, limit1: f32) bool {
    if (limit0 < limit1) {
        return limit0 <= value and value <= limit1;
    } else {
        return limit1 <= value and value <= limit0;
    }
}

fn sectClampWithVertical(src: *const [2]Point, x: f32) f32 {
    const y = sectWithVertical(src, x);
    // Our caller expects y to be between src[0].y and src[1].y (unsorted), but due to the
    // numerics of floats/doubles, we might have computed a value slightly outside of that,
    // so we have to manually clamp afterwards.
    // See skbug.com/7491
    return pinUnsortedF32(y, src[0].y, src[1].y);
}

fn sectWithVertical(src: *const [2]Point, x: f32) f32 {
    const dx = src[1].x - src[0].x;
    if (scalar.isNearlyZero(dx)) {
        return scalar.ave(src[0].y, src[1].y);
    } else {
        // need the extra precision so we don't compute a value that exceeds
        // our original limits
        const x0: f64 = @as(f64, src[0].x);
        const y0: f64 = @as(f64, src[0].y);
        const x1: f64 = @as(f64, src[1].x);
        const y1: f64 = @as(f64, src[1].y);
        const result = y0 + (@as(f64, x) - x0) * (y1 - y0) / (x1 - x0);
        return @floatCast(result);
    }
}

fn pinUnsortedF32(value: f32, limit0_in: f32, limit1_in: f32) f32 {
    var limit0 = limit0_in;
    var limit1 = limit1_in;
    if (limit1 < limit0) {
        std.mem.swap(f32, &limit0, &limit1);
    }
    // now the limits are sorted
    std.debug.assert(limit0 <= limit1);

    if (value < limit0) {
        return limit0;
    } else if (value > limit1) {
        return limit1;
    } else {
        return value;
    }
}

fn pinUnsortedF64(value: f64, limit0_in: f64, limit1_in: f64) f64 {
    var limit0 = limit0_in;
    var limit1 = limit1_in;
    if (limit1 < limit0) {
        std.mem.swap(f64, &limit0, &limit1);
    }
    // now the limits are sorted
    std.debug.assert(limit0 <= limit1);

    if (value < limit0) {
        return limit0;
    } else if (value > limit1) {
        return limit1;
    } else {
        return value;
    }
}

pub fn intersect(src: *const [2]Point, clip_rect: *const Rect, dst: *[2]Point) bool {
    const bounds_opt = Rect.fromLtrb(
        @min(src[0].x, src[1].x),
        @min(src[0].y, src[1].y),
        @max(src[0].x, src[1].x),
        @max(src[0].y, src[1].y),
    );

    if (bounds_opt) |bounds| {
        if (containsNoEmptyCheck(clip_rect, &bounds)) {
            dst.* = src.*;
            return true;
        }

        // check for no overlap, and only permit coincident edges if the line
        // and the edge are collinear
        if (nestedLt(bounds.right, clip_rect.left, bounds.width()) or
            nestedLt(clip_rect.right, bounds.left, bounds.width()) or
            nestedLt(bounds.bottom, clip_rect.top, bounds.height()) or
            nestedLt(clip_rect.bottom, bounds.top, bounds.height()))
        {
            return false;
        }
    }

    var index0: usize = undefined;
    var index1: usize = undefined;
    if (src[0].y < src[1].y) {
        index0 = 0;
        index1 = 1;
    } else {
        index0 = 1;
        index1 = 0;
    }

    var tmp = src.*;

    // now compute Y intersections
    if (tmp[index0].y < clip_rect.top) {
        tmp[index0] = Point.fromXy(sectWithHorizontal(src, clip_rect.top), clip_rect.top);
    }

    if (tmp[index1].y > clip_rect.bottom) {
        tmp[index1] = Point.fromXy(sectWithHorizontal(src, clip_rect.bottom), clip_rect.bottom);
    }

    if (tmp[0].x < tmp[1].x) {
        index0 = 0;
        index1 = 1;
    } else {
        index0 = 1;
        index1 = 0;
    }

    // check for quick-reject in X again, now that we may have been chopped
    if (tmp[index1].x <= clip_rect.left or tmp[index0].x >= clip_rect.right) {
        // usually we will return false, but we don't if the line is vertical and coincident
        // with the clip.
        if (tmp[0].x != tmp[1].x or tmp[0].x < clip_rect.left or tmp[0].x > clip_rect.right) {
            return false;
        }
    }

    if (tmp[index0].x < clip_rect.left) {
        tmp[index0] = Point.fromXy(clip_rect.left, sectWithVertical(src, clip_rect.left));
    }

    if (tmp[index1].x > clip_rect.right) {
        tmp[index1] = Point.fromXy(clip_rect.right, sectWithVertical(src, clip_rect.right));
    }

    dst.* = tmp;
    return true;
}

fn nestedLt(a: f32, b: f32, dim: f32) bool {
    return a <= b and (a < b or dim > 0.0);
}

fn containsNoEmptyCheck(outer: *const Rect, inner: *const Rect) bool {
    return outer.left <= inner.left and
        outer.top <= inner.top and
        outer.right >= inner.right and
        outer.bottom >= inner.bottom;
}
