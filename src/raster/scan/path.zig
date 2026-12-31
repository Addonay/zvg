//! Port of tiny-skia/src/scan/path.rs: the non-antialiased path filler.
//!
//! Builds the edge list of a path, then walks the scanlines: edges are kept
//! in a linked list sorted by x, and each span with winding inside the fill
//! rule is blitted as one horizontal run.

const std = @import("std");
const Allocator = std.mem.Allocator;

const path_mod = @import("../../path/root.zig");
const Path = path_mod.Path;
const Rect = path_mod.Rect;
const IntRect = path_mod.IntRect;

const painter = @import("../painter.zig");
const FillRule = painter.FillRule;

const blitter_mod = @import("../blitter.zig");
const Blitter = blitter_mod.Blitter;

const edge_mod = @import("../edge.zig");
const Edge = edge_mod.Edge;
const LineEdge = edge_mod.LineEdge;

const edge_builder = @import("../edge_builder.zig");
const BasicEdgeBuilder = edge_builder.BasicEdgeBuilder;
const ShiftedIntRect = edge_builder.ShiftedIntRect;

const fixed_point = @import("../fixed_point.zig");
const FDot16 = fixed_point.FDot16;

const geom = @import("../geom.zig");
const ScreenIntRect = geom.ScreenIntRect;

/// Fills `path` into `blitter`, clipped to `clip`.
pub fn fillPath(
    arena: Allocator,
    path: *const Path,
    fill_rule: FillRule,
    clip: *const ScreenIntRect,
    blitter: Blitter,
) Allocator.Error!void {
    const ir = conservativeRoundToInt(path.bounds) orelse return;

    const path_contained_in_clip = if (geom.IntRectExt.toScreenIntRect(ir)) |bounds|
        clip.contains(bounds)
    else
        // If bounds cannot be converted into ScreenIntRect,
        // the path is out of clip.
        false;

    // TODO: SkScanClipper

    try fillPathImpl(
        arena,
        path,
        fill_rule,
        clip,
        ir.y,
        ir.bottom(),
        0,
        path_contained_in_clip,
        null,
        blitter,
    );
}

// Conservative rounding function, which effectively nudges the int-rect to be slightly larger
// than Rect::round() might have produced. This is a safety-net for the scan-converter, which
// inspects the returned int-rect, and may disable clipping (for speed) if it thinks all of the
// edges will fit inside the clip's bounds. The scan-converter introduces slight numeric errors
// due to accumulated += of the slope, so this function is used to return a conservatively large
// int-bounds, and thus we will only disable clipping if we're sure the edges will stay in-bounds.
fn conservativeRoundToInt(src: Rect) ?IntRect {
    // We must use `from_ltrb`, otherwise rounding will be incorrect.
    return IntRect.fromLtrb(
        roundDownToInt(src.left),
        roundDownToInt(src.top),
        roundUpToInt(src.right),
        roundUpToInt(src.bottom),
    );
}

// Bias used for conservative rounding of float rects to int rects, to nudge the irects a little
// larger, so we don't "think" a path's bounds are inside a clip, when (due to numeric drift in
// the scan-converter) we might walk beyond the predicted limits.
//
// This value has been determined trial and error: pick the smallest value (after the 0.5) that
// fixes any problematic cases (e.g. crbug.com/844457)
// NOTE: cubics appear to be the main reason for needing this slop. If we could (perhaps) have a
// more accurate walker for cubics, we may be able to reduce this fudge factor.
const CONSERVATIVE_ROUND_BIAS: f64 = 0.5 + 1.5 / @as(f64, @floatFromInt(fixed_point.fdot6.ONE));

// Round the value down. This is used to round the top and left of a rectangle,
// and corresponds to the way the scan converter treats the top and left edges.
// It has a slight bias to make the "rounded" int smaller than a normal round, to create a more
// conservative int-bounds (larger) from a float rect.
fn roundDownToInt(x: f32) i32 {
    var xx: f64 = @as(f64, x);
    xx -= CONSERVATIVE_ROUND_BIAS;
    return std.math.lossyCast(i32, @ceil(xx));
}

// Round the value up. This is used to round the right and bottom of a rectangle.
// It has a slight bias to make the "rounded" int smaller than a normal round, to create a more
// conservative int-bounds (larger) from a float rect.
fn roundUpToInt(x: f32) i32 {
    var xx: f64 = @as(f64, x);
    xx += CONSERVATIVE_ROUND_BIAS;
    return std.math.lossyCast(i32, @floor(xx));
}

/// Fills the rows `start_y..stop_y` of `path`; `shift_edges_up` is the
/// supersampling shift applied to the edges.
pub fn fillPathImpl(
    arena: Allocator,
    path: *const Path,
    fill_rule: FillRule,
    clip_rect: *const ScreenIntRect,
    start_y_in: i32,
    stop_y_in: i32,
    shift_edges_up: i32,
    path_contained_in_clip: bool,
    prepared: ?std.ArrayList(Edge),
    blitter: Blitter,
) Allocator.Error!void {
    var start_y = start_y_in;
    var stop_y = stop_y_in;

    const shifted_clip = ShiftedIntRect.init(clip_rect.*, shift_edges_up) orelse return;

    const clip: ?*const ShiftedIntRect = if (path_contained_in_clip)
        null
    else
        &shifted_clip;
    var edges = prepared orelse (try BasicEdgeBuilder.buildEdges(arena, path, clip, shift_edges_up)) orelse return; // no edges to render, just return
    const interior = edges.items[1..];
    try @import("../../stable_sort.zig").sort(arena, Edge, interior, edgeLessThan);
    for (interior, 0..) |*edge, i| {
        // 0 will be set later, so start with 1.
        edge.asLineMut().prev = @as(u32, @intCast(i)) + 0;
        edge.asLineMut().next = @as(u32, @intCast(i)) + 2;
    }

    const EDGE_HEAD_Y: i32 = std.math.minInt(i32);
    const EDGE_TAIL_Y: i32 = std.math.maxInt(i32);

    edges.items[0] = .{ .line = .{
        .prev = null,
        .next = 1,
        .x = std.math.minInt(i32),
        .dx = 0,
        .first_y = EDGE_HEAD_Y,
        .last_y = 0,
        .winding = 0,
    } };

    try edges.append(arena, .{ .line = .{
        .prev = @as(u32, @intCast(edges.items.len - 1)),
        .next = null,
        .x = 0,
        .dx = 0,
        .first_y = EDGE_TAIL_Y,
        .last_y = 0,
        .winding = 0,
    } });

    // Saturating: huge shapes have rows at the ends of i32. (tiny-skia wraps round and panics.)
    start_y = start_y <<| @as(u5, @intCast(shift_edges_up));
    stop_y = stop_y <<| @as(u5, @intCast(shift_edges_up));

    const top: i32 = @intCast(shifted_clip.shifted.y);
    if (!path_contained_in_clip and start_y < top) {
        start_y = top;
    }

    const bottom: i32 = @intCast(shifted_clip.shifted.bottom());
    if (!path_contained_in_clip and stop_y > bottom) {
        stop_y = bottom;
    }

    const start_y_u = std.math.cast(u32, start_y) orelse return;
    const stop_y_u = std.math.cast(u32, stop_y) orelse return;

    // TODO: walk_simple_edges

    walkEdges(
        fill_rule,
        start_y_u,
        stop_y_u,
        shifted_clip.shifted.right(),
        edges.items,
        blitter,
    );
}

fn edgeLessThan(_: void, a: Edge, b: Edge) bool {
    var value_a = a.asLine().first_y;
    var value_b = b.asLine().first_y;

    if (value_a == value_b) {
        value_a = a.asLine().x;
        value_b = b.asLine().x;
    }

    return value_a < value_b;
}

// TODO: simplify!
fn walkEdges(
    fill_rule: FillRule,
    start_y: u32,
    stop_y: u32,
    right_clip: u32,
    edges: []Edge,
    blitter: Blitter,
) void {
    var curr_y: u32 = start_y;
    const winding_mask: i32 = if (fill_rule == .even_odd) 1 else -1;

    while (true) {
        var w: i32 = 0;
        var left: u32 = 0;
        var prev_x: i32 = edges[0].asLine().x;

        var curr_idx: usize = edges[0].asLine().next.?;
        while (edges[curr_idx].asLine().first_y <= @as(i32, @intCast(curr_y))) {
            std.debug.assert(edges[curr_idx].asLine().last_y >= @as(i32, @intCast(curr_y)));

            const x: u32 = @bitCast(fixed_point.fdot16.roundToI32(edges[curr_idx].asLine().x)); // TODO: check

            if ((w & winding_mask) == 0) {
                // we're starting interval
                left = x;
            }

            w += @as(i32, edges[curr_idx].asLine().winding);

            if ((w & winding_mask) == 0) {
                // we finished an interval
                if (@as(i32, @bitCast(x)) > @as(i32, @bitCast(left))) {
                    blitter.blitH(left, curr_y, x -% left);
                }
            }

            const next_idx: u32 = edges[curr_idx].asLine().next.?;

            if (edges[curr_idx].asLine().last_y == @as(i32, @intCast(curr_y))) {
                // are we done with this edge?
                switch (edges[curr_idx]) {
                    .line => {
                        removeEdge(curr_idx, edges);
                    },
                    .quadratic => |*quad| {
                        if (quad.curve_count > 0 and quad.update()) {
                            const new_x = quad.line.x;

                            if (new_x < prev_x) {
                                // ripple current edge backwards until it is x-sorted
                                backwardInsertEdgeBasedOnX(curr_idx, edges);
                            } else {
                                prev_x = new_x;
                            }
                        } else {
                            removeEdge(curr_idx, edges);
                        }
                    },
                    .cubic => |*cubic| {
                        if (cubic.curve_count < 0 and cubic.update()) {
                            std.debug.assert(cubic.line.first_y == @as(i32, @intCast(curr_y)) + 1);

                            const new_x = cubic.line.x;

                            if (new_x < prev_x) {
                                // ripple current edge backwards until it is x-sorted
                                backwardInsertEdgeBasedOnX(curr_idx, edges);
                            } else {
                                prev_x = new_x;
                            }
                        } else {
                            removeEdge(curr_idx, edges);
                        }
                    },
                }
            } else {
                std.debug.assert(edges[curr_idx].asLine().last_y > @as(i32, @intCast(curr_y)));
                const new_x = edges[curr_idx].asLine().x + edges[curr_idx].asLine().dx;
                edges[curr_idx].asLineMut().x = new_x;

                if (new_x < prev_x) {
                    // ripple current edge backwards until it is x-sorted
                    backwardInsertEdgeBasedOnX(curr_idx, edges);
                } else {
                    prev_x = new_x;
                }
            }

            curr_idx = next_idx;
        }

        if ((w & winding_mask) != 0) {
            // was our right-edge culled away?
            if (@as(i64, right_clip) > @as(i32, @bitCast(left))) {
                blitter.blitH(left, curr_y, right_clip -% left);
            }
        }

        curr_y += 1;
        if (curr_y >= stop_y) {
            break;
        }

        // now current edge points to the first edge with a Yint larger than curr_y
        insertNewEdges(curr_idx, @as(i32, @intCast(curr_y)), edges);
    }
}

fn removeEdge(curr_idx: usize, edges: []Edge) void {
    const prev = edges[curr_idx].asLine().prev.?;
    const next = edges[curr_idx].asLine().next.?;

    edges[@as(usize, prev)].asLineMut().next = next;
    edges[@as(usize, next)].asLineMut().prev = prev;
}

fn backwardInsertEdgeBasedOnX(curr_idx: usize, edges: []Edge) void {
    const x = edges[curr_idx].asLine().x;
    var prev_idx: usize = edges[curr_idx].asLine().prev.?;
    while (prev_idx != 0) {
        if (edges[prev_idx].asLine().x > x) {
            prev_idx = edges[prev_idx].asLine().prev.?;
        } else {
            break;
        }
    }

    const next_idx: usize = edges[prev_idx].asLine().next.?;
    if (next_idx != curr_idx) {
        removeEdge(curr_idx, edges);
        insertEdgeAfter(curr_idx, prev_idx, edges);
    }
}

fn insertEdgeAfter(curr_idx: usize, after_idx: usize, edges: []Edge) void {
    edges[curr_idx].asLineMut().prev = @as(u32, @intCast(after_idx));
    edges[curr_idx].asLineMut().next = edges[after_idx].asLine().next;

    const after_next_idx: usize = edges[after_idx].asLine().next.?;
    edges[after_next_idx].asLineMut().prev = @as(u32, @intCast(curr_idx));
    edges[after_idx].asLineMut().next = @as(u32, @intCast(curr_idx));
}

// Start from the right side, searching backwards for the point to begin the new edge list
// insertion, marching forwards from here. The implementation could have started from the left
// of the prior insertion, and search to the right, or with some additional caching, binary
// search the starting point. More work could be done to determine optimal new edge insertion.
fn backwardInsertStart(prev_idx_in: usize, x: FDot16, edges: []Edge) usize {
    var prev_idx = prev_idx_in;
    while (edges[prev_idx].asLine().prev) |prev| {
        prev_idx = @as(usize, prev);
        if (edges[prev_idx].asLine().x <= x) {
            break;
        }
    }

    return prev_idx;
}

fn insertNewEdges(new_idx_in: usize, curr_y: i32, edges: []Edge) void {
    var new_idx = new_idx_in;
    if (edges[new_idx].asLine().first_y != curr_y) {
        return;
    }

    const prev_idx: usize = edges[new_idx].asLine().prev.?;
    if (edges[prev_idx].asLine().x <= edges[new_idx].asLine().x) {
        return;
    }

    // find first x pos to insert
    var start_idx = backwardInsertStart(prev_idx, edges[new_idx].asLine().x, edges);
    // insert the lot, fixing up the links as we go
    while (true) {
        const next_idx: usize = edges[new_idx].asLine().next.?;
        var keep_edge = false;
        while (true) {
            const after_idx: usize = edges[start_idx].asLine().next.?;
            if (after_idx == new_idx) {
                keep_edge = true;
                break;
            }

            if (edges[after_idx].asLine().x >= edges[new_idx].asLine().x) {
                break;
            }

            start_idx = after_idx;
        }

        if (!keep_edge) {
            removeEdge(new_idx, edges);
            insertEdgeAfter(new_idx, start_idx, edges);
        }

        start_idx = new_idx;
        new_idx = next_idx;

        if (edges[new_idx].asLine().first_y != curr_y) {
            break;
        }
    }
}
