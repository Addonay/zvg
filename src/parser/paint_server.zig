//! Port of usvg/src/parser/paint_server.rs: linear and radial gradients,
//! patterns, the colour a paint with one stop turns into, and the step that
//! turns `objectBoundingBox` paints into user space once the box is known.
const std = @import("std");
const Allocator = std.mem.Allocator;
const log = std.log.scoped(.zvg);
const scalar = @import("../path/scalar.zig");
const svgtypes = @import("../svgtypes/root.zig");
const tree = @import("../tree.zig");
const svgtree = @import("svgtree/root.zig");
const converter = @import("converter.zig");
const unit_conv = @import("units.zig");

const SvgNode = svgtree.SvgNode;
const AId = svgtree.AId;
const Length = svgtypes.Length;
const Cache = converter.Cache;
const Units = tree.Units;
const Transform = tree.Transform;
const Rect = tree.Rect;
const NonZeroRect = tree.NonZeroRect;
const Paint = tree.Paint;

/// What a paint server converts to: a paint, or, for a paint with one stop
/// (or a radial gradient of radius zero), a plain colour.
pub const ServerOrColor = union(enum) {
    server: Paint,
    color: struct { color: tree.Color, opacity: f32 },
};

/// Converts the paint server `node`, a gradient or a pattern. Results are
/// cached by id, so a server used twice is converted once.
pub fn convert(node: SvgNode, state: *const converter.State, cache: *Cache) Allocator.Error!?ServerOrColor {
    // Check for existing.
    if (cache.paint.get(node.elementId())) |paint| return .{ .server = paint };

    const paint: ?ServerOrColor = switch (node.tagName() orelse unreachable) {
        .linear_gradient => try convertLinear(cache.arena, node, state),
        .radial_gradient => try convertRadial(cache.arena, node, state),
        .pattern => try convertPattern(node, state, cache),
        // Only called for paint servers.
        else => unreachable,
    };

    if (paint) |p| switch (p) {
        .server => |s| try cache.paint.put(cache.arena, node.elementId(), s),
        .color => {},
    };
    return paint;
}

fn convertLinear(arena: Allocator, node: SvgNode, state: *const converter.State) Allocator.Error!?ServerOrColor {
    const id = node.elementId();
    if (id.len == 0) return null;

    const grad = findGradientWithStops(node) orelse return null;
    const stops = try convertStops(arena, grad);
    if (stops.len < 2) return stopsToColor(stops);

    const units = convertUnits(node, .gradient_units, .object_bounding_box);
    const transform = converter.resolveTransform(resolveAttr(node, Transform, .gradient_transform), .gradient_transform, state);

    const gradient = try arena.create(tree.LinearGradient);
    gradient.* = .{
        .x1 = resolveNumber(node, .x1, units, state, Length.zero),
        .y1 = resolveNumber(node, .y1, units, state, Length.zero),
        .x2 = resolveNumber(node, .x2, units, state, Length.init(100.0, .percent)),
        .y2 = resolveNumber(node, .y2, units, state, Length.zero),
        .base = .{
            .id = id,
            .units = units,
            .transform = transform,
            .spread_method = convertSpreadMethod(node),
            .color_interpolation = convertColorInterpolation(node),
            .stops = stops,
        },
    };
    return .{ .server = .{ .linear_gradient = gradient } };
}

fn convertRadial(arena: Allocator, node: SvgNode, state: *const converter.State) Allocator.Error!?ServerOrColor {
    const id = node.elementId();
    if (id.len == 0) return null;

    const grad = findGradientWithStops(node) orelse return null;
    const stops = try convertStops(arena, grad);
    if (stops.len < 2) return stopsToColor(stops);

    const units = convertUnits(node, .gradient_units, .object_bounding_box);
    const r = resolveNumber(node, .r, units, state, Length.init(50.0, .percent));
    const fr = resolveNumber(node, .fr, units, state, Length.zero);

    // 'A value of zero will cause the area to be painted as a single color
    // using the color and opacity of the last gradient stop.'
    //
    // https://www.w3.org/TR/SVG11/pservers.html#RadialGradientElementRAttribute
    if (!scalar.isValidLength(r)) {
        const stop = stops[stops.len - 1];
        return .{ .color = .{ .color = stop.color, .opacity = stop.opacity } };
    }

    const spread_method = convertSpreadMethod(node);
    const cx = resolveNumber(node, .cx, units, state, Length.init(50.0, .percent));
    const cy = resolveNumber(node, .cy, units, state, Length.init(50.0, .percent));
    const fx = resolveNumber(node, .fx, units, state, Length.initNumber(cx));
    const fy = resolveNumber(node, .fy, units, state, Length.initNumber(cy));
    const transform = converter.resolveTransform(resolveAttr(node, Transform, .gradient_transform), .gradient_transform, state);

    const gradient = try arena.create(tree.RadialGradient);
    gradient.* = .{
        .cx = cx,
        .cy = cy,
        // Valid length: positive and finite, so this cannot fail.
        .r = scalar.positive(r).?,
        .fx = fx,
        .fy = fy,
        .fr = scalar.positive(fr) orelse 0,
        .base = .{
            .id = id,
            .units = units,
            .transform = transform,
            .spread_method = spread_method,
            .color_interpolation = convertColorInterpolation(node),
            .stops = stops,
        },
    };
    return .{ .server = .{ .radial_gradient = gradient } };
}

fn convertPattern(node: SvgNode, state: *const converter.State, cache: *Cache) Allocator.Error!?ServerOrColor {
    const node_with_children = findPatternWithChildren(node) orelse return null;

    const id = node.elementId();
    if (id.len == 0) return null;

    const view_box: ?tree.ViewBox = blk: {
        const n1 = resolveAttr(node, svgtypes.ViewBox, .view_box);
        const n2 = resolveAttr(node, svgtypes.AspectRatio, .preserve_aspect_ratio);
        const vb = converter.parseViewbox(n1) orelse break :blk null;
        break :blk .{
            .rect = vb,
            .aspect = n2.attribute(svgtypes.AspectRatio, .preserve_aspect_ratio) orelse svgtypes.AspectRatio.default,
        };
    };

    const units = convertUnits(node, .pattern_units, .object_bounding_box);
    const content_units = convertUnits(node, .pattern_content_units, .user_space_on_use);

    const transform = converter.resolveTransform(resolveAttr(node, Transform, .pattern_transform), .pattern_transform, state);

    const rect = NonZeroRect.fromXywh(
        resolveNumber(node, .x, units, state, Length.zero),
        resolveNumber(node, .y, units, state, Length.zero),
        resolveNumber(node, .width, units, state, Length.zero),
        resolveNumber(node, .height, units, state, Length.zero),
    ) orelse {
        log.warn("Pattern '{s}' has an invalid size. Skipped.", .{node.elementId()});
        return null;
    };

    var patt: tree.Pattern = .{
        .id = id,
        .units = units,
        .content_units = content_units,
        .transform = transform,
        .rect = rect,
        .view_box = view_box,
        .root = .empty,
    };

    // We can apply viewbox transform only for user space coordinates.
    // Otherwise we need a bounding box, which is unknown at this point.
    if (patt.view_box != null and patt.units == .user_space_on_use and patt.content_units == .user_space_on_use) {
        var g: tree.Group = .empty;
        g.transform = patt.view_box.?.toTransform(rect.size());
        g.abs_transform = g.transform;

        try converter.convertChildren(node_with_children, state, cache, &g);
        if (!g.hasChildren()) return null;

        try converter.appendGroup(cache.arena, &patt.root, g);
    } else {
        try converter.convertChildren(node_with_children, state, cache, &patt.root);
        if (!patt.root.hasChildren()) return null;
    }

    try updatePaintServers(&patt.root, Transform.identity, null, null, cache);

    const pattern = try cache.arena.create(tree.Pattern);
    pattern.* = patt;
    return .{ .server = .{ .pattern = pattern } };
}

/// `linearRGB` gives linear colour interpolation, anything else sRGB.
pub fn convertColorInterpolation(node: SvgNode) tree.ColorInterpolation {
    const value = node.findAttribute([]const u8, .color_interpolation) orelse return .srgb;
    return if (std.mem.eql(u8, value, "linearRGB")) .linear_rgb else .srgb;
}

fn convertSpreadMethod(node: SvgNode) tree.SpreadMethod {
    const n = resolveAttr(node, tree.SpreadMethod, .spread_method);
    return n.attribute(tree.SpreadMethod, .spread_method) orelse .pad;
}

/// The units attribute `name`, found through the `href` chain.
pub fn convertUnits(node: SvgNode, name: AId, def: Units) Units {
    const n = resolveAttr(node, Units, name);
    return n.attribute(Units, name) orelse def;
}

/// The first gradient in the `href` chain that has stops. A link to anything
/// other than a gradient ends the search.
fn findGradientWithStops(node: SvgNode) ?SvgNode {
    var links = node.hrefIter();
    while (links.next()) |link| {
        const tag = link.tagName().?;
        if (!tag.isGradient()) {
            log.warn("Gradient '{s}' cannot reference '{s}' via 'xlink:href'.", .{ node.elementId(), @tagName(tag) });
            return null;
        }

        var children = link.children();
        while (children.next()) |n| {
            if (n.tagName() == .stop) return link;
        }
    }
    return null;
}

/// The first pattern in the `href` chain that has children.
fn findPatternWithChildren(node: SvgNode) ?SvgNode {
    var links = node.hrefIter();
    while (links.next()) |link| {
        const tag = link.tagName().?;
        if (tag != .pattern) {
            log.warn("Pattern '{s}' cannot reference '{s}' via 'xlink:href'.", .{ node.elementId(), @tagName(tag) });
            return null;
        }

        if (link.hasChildren()) return link;
    }
    return null;
}

/// Reads the `stop` children of a gradient, and fixes their offsets so that
/// they are strictly increasing.
fn convertStops(arena: Allocator, grad: SvgNode) Allocator.Error![]const tree.Stop {
    var stops: std.ArrayList(tree.Stop) = .empty;

    {
        var prev_offset: Length = Length.zero;
        var children = grad.children();
        while (children.next()) |stop| {
            const stop_tag = stop.tagName().?;
            if (stop_tag != .stop) {
                log.warn("Invalid gradient child: '{s}'.", .{@tagName(stop_tag)});
                continue;
            }

            // `number` can be either a number or a percentage.
            const offset_len: Length = stop.attribute(Length, .offset) orelse prev_offset;
            const offset: f64 = switch (offset_len.unit) {
                .none => offset_len.number,
                .percent => offset_len.number / 100.0,
                else => prev_offset.number,
            };
            prev_offset = Length.initNumber(offset);
            const offset32: f32 = @floatCast(offset);

            const color_value: svgtypes.Color = stop.attribute(svgtypes.Color, .stop_color) orelse svgtypes.Color.black;
            const color, const opacity = converter.splitAlpha(color_value);

            const stop_opacity: f32 = stop.attributeOpacity(.stop_opacity) orelse 1.0;
            try stops.append(arena, .{
                .offset = scalar.normalizedClamped(offset32),
                .color = color,
                .opacity = scalar.normalizedClamped(opacity * stop_opacity),
            });
        }
    }

    // Remove stops with equal offset.
    //
    // Example:
    // offset="0.5"
    // offset="0.7"
    // offset="0.7" <-- this one should be removed
    // offset="0.7"
    // offset="0.9"
    if (stops.items.len >= 3) {
        var i: usize = 0;
        while (i < stops.items.len - 2) {
            const offset1 = stops.items[i].offset;
            const offset2 = stops.items[i + 1].offset;
            const offset3 = stops.items[i + 2].offset;

            if (scalar.approxEqUlps(offset1, offset2, 4) and scalar.approxEqUlps(offset2, offset3, 4)) {
                // Remove offset in the middle.
                _ = stops.orderedRemove(i + 1);
            } else {
                i += 1;
            }
        }
    }

    // Remove zeros.
    //
    // From:
    // offset="0.0"
    // offset="0.0"
    // offset="0.7"
    //
    // To:
    // offset="0.0"
    // offset="0.00000001"
    // offset="0.7"
    if (stops.items.len >= 2) {
        var i: usize = 0;
        while (i < stops.items.len - 1) {
            const offset1 = stops.items[i].offset;
            const offset2 = stops.items[i + 1].offset;

            if (scalar.approxEqUlps(offset1, 0.0, 4) and scalar.approxEqUlps(offset2, 0.0, 4)) {
                stops.items[i + 1].offset = scalar.normalizedClamped(offset1 + std.math.floatEps(f32));
            }

            i += 1;
        }
    }

    // Shift equal offsets.
    //
    // From:
    // offset="0.5"
    // offset="0.7"
    // offset="0.7"
    //
    // To:
    // offset="0.5"
    // offset="0.699999999"
    // offset="0.7"
    {
        var i: usize = 1;
        while (i < stops.items.len) {
            const offset1 = stops.items[i - 1].offset;
            const offset2 = stops.items[i].offset;

            // Next offset must be smaller then previous.
            if (offset1 > offset2 or scalar.approxEqUlps(offset1, offset2, 4)) {
                // Make previous offset a bit smaller.
                const new_offset = offset1 - std.math.floatEps(f32);
                stops.items[i - 1].offset = scalar.normalizedClamped(new_offset);
                stops.items[i].offset = scalar.normalizedClamped(offset1);
            }

            i += 1;
        }
    }

    return stops.toOwnedSlice(arena);
}

/// `convertLength` of the attribute, found through the `href` chain.
pub fn resolveNumber(node: SvgNode, name: AId, units: Units, state: *const converter.State, def: Length) f32 {
    return converter.convertLength(resolveAttr(node, Length, name), name, units, state, def);
}

// An attribute with an invalid value counts as not specified, so it is resolved
// from the template instead.
fn resolveAttr(node: SvgNode, comptime T: type, name: AId) SvgNode {
    if (node.tryAttribute(T, name) != null) return node;

    return switch (node.tagName().?) {
        .linear_gradient => resolveLgAttr(node, T, name),
        .radial_gradient => resolveRgAttr(node, T, name),
        .pattern => resolvePatternAttr(node, T, name),
        .filter => resolveFilterAttr(node, T, name),
        else => node,
    };
}

fn resolveLgAttr(node: SvgNode, comptime T: type, name: AId) SvgNode {
    var links = node.hrefIter();
    while (links.next()) |link| {
        const tag = link.tagName() orelse return node;

        const allowed = switch (name) {
            // Coordinates can be resolved only from
            // ref element with the same type.
            .x1, .y1, .x2, .y2 => tag == .linear_gradient,
            // Other attributes can be resolved
            // from any kind of gradient.
            .gradient_units, .spread_method, .gradient_transform => tag == .linear_gradient or tag == .radial_gradient,
            else => false,
        };
        if (!allowed) break;

        if (link.tryAttribute(T, name) != null) return link;
    }
    return node;
}

fn resolveRgAttr(node: SvgNode, comptime T: type, name: AId) SvgNode {
    var links = node.hrefIter();
    while (links.next()) |link| {
        const tag = link.tagName() orelse return node;

        const allowed = switch (name) {
            // Coordinates can be resolved only from
            // ref element with the same type.
            .cx, .cy, .r, .fx, .fy, .fr => tag == .radial_gradient,
            // Other attributes can be resolved
            // from any kind of gradient.
            .gradient_units, .spread_method, .gradient_transform => tag == .linear_gradient or tag == .radial_gradient,
            else => false,
        };
        if (!allowed) break;

        if (link.tryAttribute(T, name) != null) return link;
    }
    return node;
}

fn resolvePatternAttr(node: SvgNode, comptime T: type, name: AId) SvgNode {
    var links = node.hrefIter();
    while (links.next()) |link| {
        const tag = link.tagName() orelse return node;

        if (tag != .pattern) break;

        if (link.tryAttribute(T, name) != null) return link;
    }
    return node;
}

fn resolveFilterAttr(node: SvgNode, comptime T: type, aid: AId) SvgNode {
    var links = node.hrefIter();
    while (links.next()) |link| {
        const tag = link.tagName() orelse return node;

        if (tag != .filter) break;

        if (link.tryAttribute(T, aid) != null) return link;
    }
    return node;
}

fn stopsToColor(stops: []const tree.Stop) ?ServerOrColor {
    if (stops.len == 0) return null;
    return .{ .color = .{ .color = stops[0].color, .opacity = stops[0].opacity } };
}

/// Update paints servers by doing the following:
/// 1. Replace context fills/strokes that are linked to
/// a use node with their actual values.
/// 2. Convert all object units to UserSpaceOnUse
pub fn updatePaintServers(group: *tree.Group, context_transform: Transform, context_bbox: ?Rect, text_bbox: ?Rect, cache: *Cache) Allocator.Error!void {
    // Set context transform and bbox if applicable if the
    // current group is a use node.
    var ctx_transform = context_transform;
    var ctx_bbox = context_bbox;
    if (group.is_context_element) {
        ctx_transform = group.abs_transform;
        ctx_bbox = if (usesContextBbox(group)) group.boundingBox() else null;
    }

    for (group.children.items) |*child| {
        try nodeToUserCoordinates(child, ctx_transform, ctx_bbox, text_bbox, cache);
    }
}

fn usesContextBbox(group: *const tree.Group) bool {
    for (group.children.items) |node| {
        switch (node) {
            // A nested `use` element is the context element of its own children.
            .group => |g| if (!g.is_context_element and usesContextBbox(g)) return true,
            .path => |path| if (fillUses(path.fill) or strokeUses(path.stroke)) return true,
            .image => |image| switch (image.kind) {
                .svg => |t| if (usesContextBbox(&t.root)) return true,
                else => {},
            },
            .text => |text| {
                for (text.chunks) |chunk| {
                    for (chunk.spans.items) |span| {
                        if (fillUses(span.fill) or strokeUses(span.stroke) or
                            decorationUses(span.decoration.underline) or
                            decorationUses(span.decoration.overline) or
                            decorationUses(span.decoration.line_through)) return true;
                    }
                }
            },
        }
    }
    return false;
}

fn fillUses(fill: ?tree.Fill) bool {
    const f = fill orelse return false;
    return contextUsesBbox(f.paint, f.context_element);
}

fn strokeUses(stroke: ?tree.Stroke) bool {
    const s = stroke orelse return false;
    return contextUsesBbox(s.paint, s.context_element);
}

fn decorationUses(style: ?tree.TextDecorationStyle) bool {
    const s = style orelse return false;
    return fillUses(s.fill) or strokeUses(s.stroke);
}

fn contextUsesBbox(paint: Paint, context_element: ?tree.ContextElement) bool {
    return isUseNode(context_element) and usesObjectBoundingBox(paint);
}

fn fillUsesBbox(fill: ?tree.Fill) bool {
    const f = fill orelse return false;
    return pathUsesBbox(f.paint, f.context_element);
}

fn strokeUsesBbox(stroke: ?tree.Stroke) bool {
    const s = stroke orelse return false;
    return pathUsesBbox(s.paint, s.context_element);
}

fn pathUsesBbox(paint: Paint, context_element: ?tree.ContextElement) bool {
    return !isUseNode(context_element) and usesObjectBoundingBox(paint);
}

fn isUseNode(context_element: ?tree.ContextElement) bool {
    const c = context_element orelse return false;
    return switch (c) {
        .use_node => true,
        .path_node => false,
    };
}

// When parsing clipPaths, masks and filters we already know group's bounding box.
// But with gradients and patterns we don't, because we have to know text bounding box
// before we even parsed it. Which is impossible.
// Therefore our only choice is to parse gradients and patterns preserving their units
// and then replace them with `userSpaceOnUse` after the whole tree parsing is finished.
// So while gradients and patterns do still store their units,
// they are not exposed in the public API and for the caller they are always `userSpaceOnUse`.
fn nodeToUserCoordinates(node: *tree.Node, context_transform: Transform, context_bbox: ?Rect, text_bbox: ?Rect, cache: *Cache) Allocator.Error!void {
    switch (node.*) {
        .group => |g| try updatePaintServers(g, context_transform, context_bbox, text_bbox, cache),
        .path => |path| {
            // Paths inside `Text::flattened` are special and must use text's bounding box
            // instead of their own.
            const bbox: ?Rect = if (fillUsesBbox(path.fill) or strokeUsesBbox(path.stroke))
                (text_bbox orelse path.boundingBox())
            else
                null;

            try processFill(&path.fill, path.abs_transform, context_transform, context_bbox, bbox, cache);
            try processStroke(&path.stroke, path.abs_transform, context_transform, context_bbox, bbox, cache);
        },
        .image => |image| switch (image.kind) {
            .svg => |t| try updatePaintServers(&t.root, context_transform, context_bbox, null, cache),
            else => {},
        },
        .text => |text| {
            // By the SVG spec, `tspan` doesn't have a bbox and uses the parent `text` bbox.
            // Therefore we have to use text's bbox when converting tspan and flatted text
            // paint servers.
            const bbox: ?Rect = text.bounding_box;

            // We need to update three things:
            // 1. The fills/strokes of the original elements in the usvg tree.
            // 2. The fills/strokes of the layouted elements of the text.
            // 3. The fills/strokes of the outlined text.

            // 1. The chunks are changed in place, which the tree allows while it is parsed.
            for (@constCast(text.chunks)) |*chunk| {
                for (chunk.spans.items) |*span| {
                    try processFill(&span.fill, text.abs_transform, context_transform, context_bbox, bbox, cache);
                    try processStroke(&span.stroke, text.abs_transform, context_transform, context_bbox, bbox, cache);
                    try processTextDecoration(&span.decoration.underline, bbox, cache);
                    try processTextDecoration(&span.decoration.overline, bbox, cache);
                    try processTextDecoration(&span.decoration.line_through, bbox, cache);
                }
            }

            // 2.
            for (@constCast(text.layouted)) |*span| {
                try processFill(&span.fill, text.abs_transform, context_transform, context_bbox, bbox, cache);
                try processStroke(&span.stroke, text.abs_transform, context_transform, context_bbox, bbox, cache);

                if (span.overline) |path| try processDecoration(path, text.abs_transform, context_transform, context_bbox, bbox, cache);
                if (span.underline) |path| try processDecoration(path, text.abs_transform, context_transform, context_bbox, bbox, cache);
                if (span.line_through) |path| try processDecoration(path, text.abs_transform, context_transform, context_bbox, bbox, cache);
            }

            // 3.
            try updatePaintServers(&text.flattened, context_transform, context_bbox, bbox, cache);
        },
    }
}

fn processDecoration(path: *tree.Path, path_transform: Transform, context_transform: Transform, context_bbox: ?Rect, bbox: ?Rect, cache: *Cache) Allocator.Error!void {
    try processFill(&path.fill, path_transform, context_transform, context_bbox, bbox, cache);
    try processStroke(&path.stroke, path_transform, context_transform, context_bbox, bbox, cache);
}

fn processFill(fill: *?tree.Fill, path_transform: Transform, context_transform: Transform, context_bbox: ?Rect, bbox: ?Rect, cache: *Cache) Allocator.Error!void {
    var ok = false;
    if (fill.*) |*f| {
        // Path context elements (i.e. for  markers) have already been resolved,
        // so we only care about use nodes.
        ok = try processPaint(&f.paint, isUseNode(f.context_element), context_transform, context_bbox, path_transform, bbox, cache);
    }
    if (!ok) fill.* = null;
}

fn processStroke(stroke: *?tree.Stroke, path_transform: Transform, context_transform: Transform, context_bbox: ?Rect, bbox: ?Rect, cache: *Cache) Allocator.Error!void {
    var ok = false;
    if (stroke.*) |*s| {
        // Path context elements (i.e. for  markers) have already been resolved,
        // so we only care about use nodes.
        ok = try processPaint(&s.paint, isUseNode(s.context_element), context_transform, context_bbox, path_transform, bbox, cache);
    }
    if (!ok) stroke.* = null;
}

fn processContextPaint(paint: *Paint, context_transform: Transform, path_transform: Transform, cache: *Cache) Allocator.Error!?void {
    // The idea is the following: We have a certain context element that has
    // a transform A, and further below in the tree we have for example a path
    // whose paint has a transform C. In order to get from A to C, there is some
    // transformation matrix B such that A x B = C. We now need to figure out
    // a way to get from C back to A, so that the transformation of the paint
    // matches the one from the context element, even if B was applied. How
    // do we do that? We calculate CxB^(-1), which will overall then have
    // the same effect as A. How do we calculate B^(-1)?
    // --> (A^(-1)xC)^(-1)
    const inverted = context_transform.invert() orelse return null;
    const rev_transform = (inverted.preConcat(path_transform).invert()) orelse return null;

    switch (paint.*) {
        .color => {},
        .linear_gradient => |lg| {
            const transform = lg.base.transform.postConcat(rev_transform);
            const new = try cache.arena.create(tree.LinearGradient);
            new.* = .{
                .x1 = lg.x1,
                .y1 = lg.y1,
                .x2 = lg.x2,
                .y2 = lg.y2,
                .base = .{
                    .id = try cache.genLinearGradientId(),
                    .units = lg.base.units,
                    .transform = transform,
                    .spread_method = lg.base.spread_method,
                    .color_interpolation = lg.base.color_interpolation,
                    .stops = lg.base.stops,
                },
            };
            paint.* = .{ .linear_gradient = new };
        },
        .radial_gradient => |rg| {
            const transform = rg.base.transform.postConcat(rev_transform);
            const new = try cache.arena.create(tree.RadialGradient);
            new.* = .{
                .cx = rg.cx,
                .cy = rg.cy,
                .r = rg.r,
                .fx = rg.fx,
                .fy = rg.fy,
                .fr = rg.fr,
                .base = .{
                    .id = try cache.genRadialGradientId(),
                    .units = rg.base.units,
                    .transform = transform,
                    .spread_method = rg.base.spread_method,
                    .color_interpolation = rg.base.color_interpolation,
                    .stops = rg.base.stops,
                },
            };
            paint.* = .{ .radial_gradient = new };
        },
        .pattern => |pat| {
            const transform = pat.transform.postConcat(rev_transform);
            const root = try cloneGroup(cache.arena, &pat.root);
            const new = try cache.arena.create(tree.Pattern);
            new.* = .{
                .id = try cache.genPatternId(),
                .units = pat.units,
                .content_units = pat.content_units,
                .transform = transform,
                .rect = pat.rect,
                .view_box = pat.view_box,
                .root = root,
            };
            paint.* = .{ .pattern = new };
        },
    }

    return {};
}

/// Makes `paint` user space, and for paths under a `use` element, fixes it to
/// the context element. False when the paint cannot be used: the shape has no
/// box to take units from, or the box is empty.
pub fn processPaint(paint: *Paint, has_context: bool, context_transform: Transform, context_bbox: ?Rect, path_transform: Transform, bbox: ?Rect, cache: *Cache) Allocator.Error!bool {
    if (usesObjectBoundingBox(paint.*)) {
        const b = (if (has_context) context_bbox else bbox) orelse return false;

        if ((try paintToUserCoordinates(paint, b, cache)) == null) return false;
    }

    if (has_context) {
        _ = try processContextPaint(paint, context_transform, path_transform, cache);
    }

    return true;
}

fn usesObjectBoundingBox(paint: Paint) bool {
    return paintUnits(paint) == .object_bounding_box or paintContentUnits(paint) == .object_bounding_box;
}

fn processTextDecoration(style: *?tree.TextDecorationStyle, bbox: ?Rect, cache: *Cache) Allocator.Error!void {
    if (style.*) |*s| {
        try processFill(&s.fill, Transform.identity, Transform.identity, null, bbox, cache);
        try processStroke(&s.stroke, Transform.identity, Transform.identity, null, bbox, cache);
    }
}

/// Turns an `objectBoundingBox` paint into user space for the box `bbox`.
/// A gradient or a pattern is copied, not changed: the paint is shared
/// through the cache, so the copy gets its own id. Null when the box is
/// empty, or the pattern's rectangle cannot be moved.
fn paintToUserCoordinates(paint: *Paint, bbox: Rect, cache: *Cache) Allocator.Error!?void {
    const name: []const u8 = switch (paint.*) {
        .pattern => "Pattern",
        else => "Gradient",
    };
    const bb = bbox.toNonZeroRect() orelse {
        log.warn("{s} on zero-sized shapes is not allowed.", .{name});
        return null;
    };

    // Rust reuses the paint in place when nothing else holds it (`Arc::get_mut`).
    // That never happens here: the cache holds a second reference to every
    // paint server it converted, so the copy below is always what Rust does.
    switch (paint.*) {
        .color => {}, // unreachable
        .linear_gradient => |lg| {
            const transform = lg.base.transform.postConcat(Transform.fromBbox(bb));
            const new = try cache.arena.create(tree.LinearGradient);
            new.* = .{
                .x1 = lg.x1,
                .y1 = lg.y1,
                .x2 = lg.x2,
                .y2 = lg.y2,
                .base = .{
                    .id = try cache.genLinearGradientId(),
                    .units = .user_space_on_use,
                    .transform = transform,
                    .spread_method = lg.base.spread_method,
                    .color_interpolation = lg.base.color_interpolation,
                    .stops = lg.base.stops,
                },
            };
            paint.* = .{ .linear_gradient = new };
        },
        .radial_gradient => |rg| {
            const transform = rg.base.transform.postConcat(Transform.fromBbox(bb));
            const new = try cache.arena.create(tree.RadialGradient);
            new.* = .{
                .cx = rg.cx,
                .cy = rg.cy,
                .r = rg.r,
                .fx = rg.fx,
                .fy = rg.fy,
                .fr = rg.fr,
                .base = .{
                    .id = try cache.genRadialGradientId(),
                    .units = .user_space_on_use,
                    .transform = transform,
                    .spread_method = rg.base.spread_method,
                    .color_interpolation = rg.base.color_interpolation,
                    .stops = rg.base.stops,
                },
            };
            paint.* = .{ .radial_gradient = new };
        },
        .pattern => |patt| {
            const rect: NonZeroRect = if (patt.units == .object_bounding_box)
                (patt.rect.transform(Transform.fromBbox(bb)) orelse return null)
            else
                patt.rect;

            var root = if (patt.content_units == .object_bounding_box and patt.view_box == null) blk: {
                // No need to shift patterns.
                const ts = Transform.fromScale(bb.width(), bb.height());

                var g = try cloneGroup(cache.arena, &patt.root);
                try pushPatternTransform(cache.arena, &g, ts);
                break :blk g;
            } else try cloneGroup(cache.arena, &patt.root);

            if (patt.view_box) |view_box| {
                try pushPatternTransform(cache.arena, &root, view_box.toTransform(rect.size()));
            }

            const new = try cache.arena.create(tree.Pattern);
            new.* = .{
                .id = try cache.genPatternId(),
                .units = .user_space_on_use,
                .content_units = .user_space_on_use,
                .transform = patt.transform,
                .rect = rect,
                .view_box = patt.view_box,
                .root = root,
            };
            paint.* = .{ .pattern = new };
        },
    }

    return {};
}

/// Moves the children of `root` into a new group that has `transform`, and
/// makes that group the only child of `root`.
fn pushPatternTransform(arena: Allocator, root: *tree.Group, transform: Transform) Allocator.Error!void {
    // Only the abs_transform of this group is set: like Rust, the descendants keep theirs.
    var g = root.*;
    root.* = .empty;
    g.transform = transform;
    g.abs_transform = transform;

    try converter.appendGroup(arena, root, g);
}

/// Copies `src` with its own list of children. The children themselves are
/// shared, which is safe: nothing changes them after this.
fn cloneGroup(arena: Allocator, src: *const tree.Group) Allocator.Error!tree.Group {
    var g = src.*;
    g.children = .empty;
    try g.children.appendSlice(arena, src.children.items);
    return g;
}

fn paintUnits(paint: Paint) Units {
    return switch (paint) {
        .color => .user_space_on_use,
        .linear_gradient => |lg| lg.base.units,
        .radial_gradient => |rg| rg.base.units,
        .pattern => |patt| patt.units,
    };
}

fn paintContentUnits(paint: Paint) Units {
    return switch (paint) {
        .pattern => |patt| patt.content_units,
        else => .user_space_on_use,
    };
}
