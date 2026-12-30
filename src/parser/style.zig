//! Port of usvg/src/parser/style.rs: fill, stroke and paint of a shape, and
//! the dashes of a stroke.
const std = @import("std");
const Allocator = std.mem.Allocator;
const svgtypes = @import("../svgtypes/root.zig");
const pathlib = @import("../path/root.zig");
const scalar = @import("../path/scalar.zig");
const tree = @import("../tree.zig");
const svgtree = @import("svgtree/root.zig");
const converter = @import("converter.zig");
const paint_server = @import("paint_server.zig");
const shapes = @import("shapes.zig");
const units = @import("units.zig");

const AId = svgtree.AId;
const SvgNode = svgtree.SvgNode;

const log = std.log.scoped(.zvg);

/// What `convertPaint` gives back: the paint, and the element a `context-*`
/// value came from.
const PaintResult = struct {
    paint: tree.Paint,
    context_element: ?tree.ContextElement,
};

/// The fill of a shape, or null when it has none.
pub fn resolveFill(node: SvgNode, has_bbox: bool, state: *const converter.State, cache: *converter.Cache) Allocator.Error!?tree.Fill {
    if (state.parent_clip_path != null) {
        // A `clipPath` child can be filled only with a black color.
        return .{
            .paint = .{ .color = tree.Color.black },
            .opacity = 1.0,
            .rule = node.findAttribute(tree.FillRule, .clip_rule) orelse .non_zero,
            .context_element = null,
        };
    }

    var sub_opacity: f32 = 1.0;
    var paint: tree.Paint = .{ .color = tree.Color.black };
    var context_element: ?tree.ContextElement = null;
    if (hasAttributeOnAncestors(node, .fill)) {
        const value = node.findAttribute([]const u8, .fill) orelse return null;
        const result = (try convertPaint(node, value, .fill, has_bbox, state, &sub_opacity, cache)) orelse return null;
        paint = result.paint;
        context_element = result.context_element;
    }

    const fill_opacity = findOpacity(node, .fill_opacity) orelse 1.0;

    return .{
        .paint = paint,
        .opacity = scalar.normalizedClamped(sub_opacity * fill_opacity),
        .rule = node.findAttribute(tree.FillRule, .fill_rule) orelse .non_zero,
        .context_element = context_element,
    };
}

/// The stroke of a shape, or null when it has none.
pub fn resolveStroke(node: SvgNode, has_bbox: bool, state: *const converter.State, cache: *converter.Cache) Allocator.Error!?tree.Stroke {
    if (state.parent_clip_path != null) {
        // A `clipPath` child cannot be stroked.
        return null;
    }

    var sub_opacity: f32 = 1.0;
    const value = node.findAttribute([]const u8, .stroke) orelse return null;
    const result = (try convertPaint(node, value, .stroke, has_bbox, state, &sub_opacity, cache)) orelse return null;

    const width = converter.resolveValidLength(node, .stroke_width, state, 1.0) orelse return null;

    // Must be bigger than 1.
    // Values below 1, and NaN, become 1 (`StrokeMiterlimit::new`).
    const miterlimit_raw = node.findAttribute(f32, .stroke_miterlimit) orelse 4.0;
    const miterlimit: f32 = if (!(miterlimit_raw >= 1.0)) 1.0 else miterlimit_raw;

    const stroke_opacity = findOpacity(node, .stroke_opacity) orelse 1.0;

    return .{
        .paint = result.paint,
        .dasharray = try convDasharray(cache.arena, node, state),
        .dashoffset = converter.resolveLength(node, .stroke_dashoffset, state, 0.0),
        .miterlimit = miterlimit,
        .opacity = scalar.normalizedClamped(sub_opacity * stroke_opacity),
        .width = width,
        .linecap = node.findAttribute(pathlib.LineCap, .stroke_linecap) orelse .butt,
        .linejoin = node.findAttribute(pathlib.LineJoin, .stroke_linejoin) orelse .miter,
        .context_element = result.context_element,
    };
}

/// Scales the dashes of a stroke so that the author's `pathLength` holds.
pub fn calibratePathDashes(node: SvgNode, path: *const pathlib.Path, stroke: *tree.Stroke, arena: Allocator) Allocator.Error!void {
    const dashes = stroke.dasharray orelse return;
    const author_length = shapes.authorPathLength(node) orelse return;

    const length = shapes.pathLength(path);

    if (author_length == 0.0) {
        // Every non-zero dash and gap becomes infinite, so the first one decides whether
        // the rest of each subpath is painted. A gap longer than the whole path stands in
        // for an infinite one. The offset becomes infinite as well, which leaves the dash
        // pattern undefined, so it is ignored.
        stroke.dashoffset = 0.0;
        var is_odd_first = false;
        for (dashes, 0..) |d, i| {
            if (d > 0.0) {
                is_odd_first = i % 2 == 1;
                break;
            }
        }
        if (is_odd_first) {
            const pair = try arena.alloc(f32, 2);
            pair[0] = 0.0;
            pair[1] = @floatCast(length + 1.0);
            stroke.dasharray = pair;
        } else {
            stroke.dasharray = null;
        }
        return;
    }

    const scale = length / @as(f64, author_length);
    const scaled = try arena.alloc(f32, dashes.len);
    for (dashes, 0..) |dash, i| {
        scaled[i] = @floatCast(@as(f64, dash) * scale);
    }
    stroke.dasharray = scaled;
    stroke.dashoffset = @floatCast(@as(f64, stroke.dashoffset) * scale);
}

/// The paint of `value` (a `fill` or `stroke` value). `opacity` gets the
/// alpha the paint brings with it.
fn convertPaint(
    node: SvgNode,
    value: []const u8,
    aid: AId,
    has_bbox: bool,
    state: *const converter.State,
    opacity: *f32,
    cache: *converter.Cache,
) Allocator.Error!?PaintResult {
    const paint: svgtypes.Paint = svgtypes.Paint.fromStr(value) catch blk: {
        if (aid == .fill) {
            log.warn("Failed to parse fill value: '{s}'. Fallback to black.", .{value});
            break :blk svgtypes.Paint{ .color = .{ .red = 0, .green = 0, .blue = 0, .alpha = 255 } };
        } else if (aid == .stroke) {
            log.warn("Failed to parse stroke value: '{s}'. Fallback to no stroke.", .{value});
            return null;
        } else {
            return null;
        }
    };

    const color: svgtypes.Color = switch (paint) {
        .none => return null,
        .inherit => return null, // already resolved by svgtree
        .context_fill => {
            const ctx = state.context_element orelse return null;
            const fill = ctx.fill orelse return null;
            return .{ .paint = fill.paint, .context_element = fill.context_element };
        },
        .context_stroke => {
            const ctx = state.context_element orelse return null;
            const stroke = ctx.stroke orelse return null;
            return .{ .paint = stroke.paint, .context_element = stroke.context_element };
        },
        .current_color => node.currentColor(),
        .color => |c| c,
        .func_iri => |link_paint| func: {
            if (node.doc.elementById(link_paint[0])) |link| {
                const tag_name = link.tagName().?;

                if (!tag_name.isPaintServer()) {
                    log.warn("'{s}' cannot be used to {s} a shape.", .{ @tagName(tag_name), @tagName(aid) });
                    return null;
                }

                if (try paint_server.convert(link, state, cache)) |server_or_color| {
                    switch (server_or_color) {
                        // We can use a paint server node with ObjectBoundingBox units
                        // for painting only when the shape itself has a bbox.
                        //
                        // See SVG spec 7.11 for details.
                        .server => |server_paint| {
                            if (has_bbox or paintUnits(server_paint) != .object_bounding_box) {
                                return .{ .paint = server_paint, .context_element = null };
                            }
                        },
                        .color => |c| {
                            opacity.* = c.opacity;
                            return .{ .paint = .{ .color = c.color }, .context_element = null };
                        },
                    }
                }
            }

            const fallback = link_paint[1] orelse return null;
            break :func switch (fallback) {
                .none => return null,
                .current_color => node.currentColor(),
                .color => |c| c,
            };
        },
    };

    const alpha = color.alpha;
    opacity.* = @as(f32, @floatFromInt(alpha)) / 255.0;
    return .{ .paint = .{ .color = tree.Color.rgb(color.red, color.green, color.blue) }, .context_element = null };
}

/// The units of a paint server; a plain colour has no units of its own.
fn paintUnits(paint: tree.Paint) tree.Units {
    return switch (paint) {
        .color => .user_space_on_use,
        .linear_gradient => |lg| lg.base.units,
        .radial_gradient => |rg| rg.base.units,
        .pattern => |p| p.units,
    };
}

/// The dash array of a stroke, as the author wrote it.
/// https://www.w3.org/TR/SVG11/painting.html#StrokeDasharrayProperty
fn convDasharray(arena: Allocator, node: SvgNode, state: *const converter.State) Allocator.Error!?[]const f32 {
    var found: ?SvgNode = null;
    var it = node.ancestors();
    while (it.next()) |n| {
        if (n.hasAttribute(.stroke_dasharray)) {
            found = n;
            break;
        }
    }
    const dash_node = found orelse return null;
    const list = (try units.convertList(arena, dash_node, .stroke_dasharray, state)) orelse return null;

    // `A negative value is an error`
    for (list) |n| {
        if (n < 0.0) return null;
    }

    // `If the sum of the values is zero, then the stroke is rendered
    // as if a value of none were specified.`
    var sum: f32 = 0.0;
    for (list) |n| sum += n;
    if (scalar.approxEqUlps(sum, 0.0, 4)) return null;

    // `If an odd number of values is provided, then the list of values
    // is repeated to yield an even number of values.`
    if (list.len % 2 != 0) {
        const doubled = try arena.alloc(f32, list.len * 2);
        @memcpy(doubled[0..list.len], list);
        @memcpy(doubled[list.len..], list);
        return doubled;
    }

    return list;
}

/// Whether `aid` is set on `node` or on one of its ancestors.
fn hasAttributeOnAncestors(node: SvgNode, aid: AId) bool {
    var it = node.ancestors();
    while (it.next()) |n| {
        if (n.hasAttribute(aid)) return true;
    }
    return false;
}

/// `find_attribute::<Opacity>`: the opacity of the nearest element that sets
/// it. `fill-opacity` and `stroke-opacity` are inherited, so every ancestor counts.
fn findOpacity(node: SvgNode, aid: AId) ?f32 {
    if (node.hasCircularReference(aid)) return null;
    var it = node.ancestors();
    while (it.next()) |n| {
        if (n.hasAttribute(aid)) return n.attributeOpacity(aid);
    }
    return null;
}
