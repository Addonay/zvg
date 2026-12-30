//! Port of usvg/src/parser/use_node.rs: `use` elements, `symbol`s and nested
//! `svg` elements, which become groups with a transform and a clip.
const std = @import("std");
const Allocator = std.mem.Allocator;
const svgtypes = @import("../svgtypes/root.zig");
const pathlib = @import("../path/root.zig");
const scalar = @import("../path/scalar.zig");
const tree = @import("../tree.zig");
const svgtree = @import("svgtree/root.zig");
const converter = @import("converter.zig");
const style = @import("style.zig");

const AId = svgtree.AId;
const EId = svgtree.EId;
const SvgNode = svgtree.SvgNode;
const Length = svgtypes.Length;
const Transform = pathlib.Transform;
const NonZeroRect = pathlib.NonZeroRect;
const Size = pathlib.Size;

/// Converts a `use` element.
pub fn convert(node: SvgNode, state: *const converter.State, cache: *converter.Cache, parent: *tree.Group) Allocator.Error!void {
    const arena = cache.arena;
    const child = node.firstChild() orelse return;

    if (state.parent_clip_path != null and child.tagName() == .symbol) {
        // Ignore `symbol` referenced by `use` inside a `clipPath`.
        // It will be ignored later anyway, but this will prevent
        // a redundant `clipPath` creation (which is required for `symbol`).
        return;
    }

    var use_state = state.*;
    var fill = try style.resolveFill(node, true, state, cache);
    if (fill) |*f| f.context_element = .use_node;
    var stroke = try style.resolveStroke(node, true, state, cache);
    if (stroke) |*s| s.context_element = .use_node;
    use_state.context_element = .{ .fill = fill, .stroke = stroke };

    // We require an original transformation to setup 'clipPath'.
    var orig_ts = converter.resolveTransform(node, .transform, state);

    const zero = Length.init(0, .none);
    const x = converter.convertUserLength(node, .x, &use_state, zero);
    const y = converter.convertUserLength(node, .y, &use_state, zero);
    var new_ts = Transform.fromTranslate(x, y);

    const linked_to_symbol = child.tagName() == .symbol;

    if (linked_to_symbol) {
        const symbol_x = converter.convertUserLength(child, .x, &use_state, zero);
        const symbol_y = converter.convertUserLength(child, .y, &use_state, zero);
        const wh = symbolSize(node, child, &use_state);
        const width = wh[0];
        const height = wh[1];

        // Relative units inside the symbol are resolved against its viewport,
        // and not the original SVG.
        // Fail silently if the rect is not valid.
        use_state.view_box = NonZeroRect.fromXywh(
            use_state.view_box.x(),
            use_state.view_box.y(),
            width,
            height,
        ) orelse use_state.view_box;

        new_ts = new_ts.preTranslate(symbol_x, symbol_y);
        if (viewboxTransform(child, width, height)) |ts| {
            new_ts = new_ts.preConcat(ts);
        }

        const clip_rect: ?NonZeroRect = if (clipsContent(child))
            NonZeroRect.fromXywh(x + symbol_x, y + symbol_y, width, height)
        else
            null;

        if (clip_rect) |rect| {
            var g = try clipElement(node, rect, orig_ts, &use_state, cache);
            g.abs_transform = parent.abs_transform;

            // Make group for `use`.
            if (try converter.convertGroup(node, &use_state, true, cache, &g, ChildrenCtx{
                .node = child,
                .transform = new_ts,
                .state = &use_state,
                .is_context_element = false,
                .parent_abs_transform = g.abs_transform,
            }, addChildrenGroup)) |g2_value| {
                var g2 = g2_value;
                // We must reset transform, because it was already set
                // to the group with clip-path.
                g.is_context_element = true;
                g2.id = ""; // Prevent ID duplication.
                g2.transform = .identity;
                try converter.appendGroup(arena, &g, g2);
            }

            if (g.children.items.len == 0) return;

            try converter.appendGroup(arena, parent, g);
            return;
        }
    }

    orig_ts = orig_ts.preConcat(new_ts);

    if (linked_to_symbol) {
        // Make group for `use`.
        if (try converter.convertGroup(node, &use_state, false, cache, parent, ChildrenCtx{
            .node = child,
            .transform = orig_ts,
            .state = &use_state,
            .is_context_element = false,
            .parent_abs_transform = parent.abs_transform,
        }, addChildrenGroup)) |g_value| {
            var g = g_value;
            g.is_context_element = true;
            g.transform = .identity;
            try converter.appendGroup(arena, parent, g);
        }
    } else {
        const linked_to_svg = child.tagName() == .svg;
        if (linked_to_svg) {
            // When a `use` element references a `svg` element,
            // we have to remember `use` element size and use it
            // instead of `svg` element size.

            const def = Length.init(100.0, .percent);
            // As per usual, the SVG spec doesn't clarify this edge case,
            // but it seems like `use` size has to be reset by each `use`.
            // Meaning if we have two nested `use` elements, where one had set `width` and
            // other set `height`, we have to ignore the first `width`.
            //
            // Example:
            // <use id="use1" xlink:href="#use2" width="100"/>
            // <use id="use2" xlink:href="#svg2" height="100"/>
            // <svg id="svg2" x="40" y="40" width="80" height="80" xmlns="http://www.w3.org/2000/svg"/>
            //
            // In this case `svg2` size is 80x100 and not 100x100.
            use_state.use_size = .{ null, null };

            // Width and height can be set independently.
            if (node.hasAttribute(.width)) {
                use_state.use_size[0] = converter.convertUserLength(node, .width, &use_state, def);
            }
            if (node.hasAttribute(.height)) {
                use_state.use_size[1] = converter.convertUserLength(node, .height, &use_state, def);
            }

            try useChildren(node, orig_ts, &use_state, cache, true, parent);
        } else {
            try useChildren(node, orig_ts, &use_state, cache, true, parent);
        }
    }
}

/// Converts a nested `svg` element, the same way as `use`.
pub fn convertSvg(node: SvgNode, state: *const converter.State, cache: *converter.Cache, parent: *tree.Group) Allocator.Error!void {
    const arena = cache.arena;
    // We require original transformation to setup 'clipPath'.
    var orig_ts = converter.resolveTransform(node, .transform, state);

    const zero = Length.init(0, .none);
    const x = converter.convertUserLength(node, .x, state, zero);
    const y = converter.convertUserLength(node, .y, state, zero);
    const wh = svgSize(node, state);
    const w = wh[0];
    const h = wh[1];

    var new_ts = Transform.fromTranslate(x, y);
    if (viewboxTransform(node, w, h)) |ts| {
        new_ts = new_ts.preConcat(ts);
    }

    // We have to create a new state which would have its viewBox set to the current SVG element.
    // Note that we're not updating State::size - it's a completely different property.
    var new_state = state.*;
    new_state.view_box = if (converter.parseViewbox(node)) |vb|
        vb
    else
        // No `viewBox` attribute? Then use `x`, `y`, `width` and `height` instead.
        NonZeroRect.fromXywh(x, y, w, h) orelse state.view_box;

    if (getClipRect(node, x, y, w, h, state)) |clip_rect| {
        var g = try clipElement(node, clip_rect, orig_ts, state, cache);
        g.abs_transform = parent.abs_transform.preConcat(orig_ts);
        try useChildren(node, new_ts, &new_state, cache, false, &g);
        try converter.appendGroup(arena, parent, g);
    } else {
        orig_ts = orig_ts.preConcat(new_ts);
        try useChildren(node, orig_ts, &new_state, cache, false, parent);
    }
}

/// A group that clips to `clip_rect`, the viewport of a `use` or `svg`.
fn clipElement(
    node: SvgNode,
    clip_rect: NonZeroRect,
    transform: Transform,
    state: *const converter.State,
    cache: *converter.Cache,
) Allocator.Error!tree.Group {
    const arena = cache.arena;
    // We can't set `clip-path` on the element itself,
    // because it will be affected by a possible transform.
    // So we have to create an additional group.

    // Emulate a new viewport via clipPath.
    //
    // From:
    // <defs/>
    // <elem/>
    //
    // To:
    // <defs>
    //   <clipPath id="clipPath1">
    //     <rect/>
    //   </clipPath>
    // </defs>
    // <g clip-path="ulr(#clipPath1)">
    //   <elem/>
    // </g>

    const clip_path = try arena.create(tree.ClipPath);
    clip_path.* = .{ .id = try cache.genClipPathId() };

    const rect_path = try arena.create(pathlib.Path);
    rect_path.* = try pathlib.PathBuilder.fromRect(arena, clip_rect.toRect());
    const path = try arena.create(tree.Path);
    path.* = .{ .data = rect_path, .fill = .{} };
    try clip_path.root.children.append(arena, .{ .path = path });

    // Nodes generated by markers must not have an ID. Otherwise we would have duplicates.
    const id: []const u8 = if (!state.inside_marker) node.elementId() else "";

    return .{
        .id = id,
        .transform = transform,
        .clip_path = clip_path,
    };
}

const ChildrenCtx = struct {
    node: SvgNode,
    transform: Transform,
    state: *const converter.State,
    is_context_element: bool,
    parent_abs_transform: Transform,
};

fn collectChildren(ctx: ChildrenCtx, cache: *converter.Cache, g: *tree.Group) Allocator.Error!void {
    // Make sure they are correct before converting children.
    g.transform = ctx.transform;
    g.abs_transform = ctx.parent_abs_transform.preConcat(ctx.transform);
    g.is_context_element = ctx.is_context_element;

    if (ctx.state.parent_clip_path != null) {
        try converter.convertClipPathElements(ctx.node, ctx.state, cache, g);
    } else {
        try converter.convertChildren(ctx.node, ctx.state, cache, g);
    }
}

/// Adds the children as a group of their own inside `g`, which keeps `g`'s
/// transform free for the caller to change.
fn addChildrenGroup(ctx: ChildrenCtx, cache: *converter.Cache, g: *tree.Group) Allocator.Error!void {
    return useChildren(ctx.node, ctx.transform, ctx.state, cache, ctx.is_context_element, g);
}

/// Converts the children of `node` into a group with `transform`, when the
/// group is needed (a transform, or a group property on `node`).
fn useChildren(
    node: SvgNode,
    transform: Transform,
    state: *const converter.State,
    cache: *converter.Cache,
    is_context_element: bool,
    parent: *tree.Group,
) Allocator.Error!void {
    // Cache the parent absolute transform.
    const parent_abs_transform = parent.abs_transform;

    const required = !transform.isIdentity();

    const ctx: ChildrenCtx = .{
        .node = node,
        .transform = transform,
        .state = state,
        .is_context_element = is_context_element,
        .parent_abs_transform = parent_abs_transform,
    };
    const g = (try converter.convertGroup(node, state, required, cache, parent, ctx, collectChildren)) orelse return;

    try converter.appendGroup(cache.arena, parent, g);
}

fn getClipRect(node: SvgNode, x: f32, y: f32, w: f32, h: f32, state: *const converter.State) ?NonZeroRect {
    if (!clipsContent(node)) return null;

    // A nested `svg` with only the `viewBox` attribute and no "rectangle" (x, y, width, height)
    // should not be clipped.
    // Nested `svg` referenced by `use` still should be clipped, but by `use` bounds.
    if (state.use_size[0] == null and state.use_size[1] == null and
        !(node.hasAttribute(.width) and node.hasAttribute(.height)))
    {
        return null;
    }

    if (!scalar.isValidLength(w) or !scalar.isValidLength(h)) return null;

    return NonZeroRect.fromXywh(x, y, w, h);
}

fn clipsContent(node: SvgNode) bool {
    const overflow = node.attribute([]const u8, .overflow) orelse return true;
    return !(std.mem.eql(u8, overflow, "visible") or std.mem.eql(u8, overflow, "auto"));
}

fn svgSize(node: SvgNode, state: *const converter.State) [2]f32 {
    const def = Length.init(100.0, .percent);
    const w = converter.convertUserLength(node, .width, state, def);
    const h = converter.convertUserLength(node, .height, state, def);

    // If attributes `width` and/or `height` are provided on the `use` element,
    // then these values will override the corresponding attributes
    // on the `svg` in the generated tree.
    return .{ state.use_size[0] orelse w, state.use_size[1] orelse h };
}

fn symbolSize(use_node_el: SvgNode, symbol: SvgNode, state: *const converter.State) [2]f32 {
    const def = Length.init(100.0, .percent);
    const length = struct {
        fn get(use_el: SvgNode, sym: SvgNode, aid: AId, st: *const converter.State, d: Length) f32 {
            const n = if (use_el.hasAttribute(aid)) use_el else sym;
            return converter.convertUserLength(n, aid, st, d);
        }
    }.get;
    return .{ length(use_node_el, symbol, .width, state, def), length(use_node_el, symbol, .height, state, def) };
}

fn viewboxTransform(node: SvgNode, w: f32, h: f32) ?Transform {
    const size = Size.fromWh(w, h) orelse return null;
    const rect = converter.parseViewbox(node) orelse return null;
    const aspect: svgtypes.AspectRatio = node.attribute(svgtypes.AspectRatio, .preserve_aspect_ratio) orelse .{ .@"align" = .x_mid_y_mid, .slice = false };
    const view_box: tree.ViewBox = .{ .rect = rect, .aspect = aspect };

    return view_box.toTransform(size);
}
