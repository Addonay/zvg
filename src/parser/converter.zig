//! Port of usvg/src/parser/converter.rs: the state and cache of a conversion,
//! and the walk over the svgtree that builds the `tree.Tree`.
//!
//! The methods that `usvg` adds to `SvgNode` are free functions here, taking
//! the node first: `convertUserLength(node, ...)`, `resolveTransform(node, ...)`.
const std = @import("std");
const Allocator = std.mem.Allocator;
const svgtypes = @import("../svgtypes/root.zig");
const pathlib = @import("../path/root.zig");
const scalar = @import("../path/scalar.zig");
const tree = @import("../tree.zig");
const svgtree = @import("svgtree/root.zig");
const Options = @import("../options.zig").Options;
const text_cache = @import("../text/cache.zig");
const text_layout = @import("../text/layout.zig");
const units = @import("units.zig");
const shapes = @import("shapes.zig");
const style = @import("style.zig");
const marker = @import("marker.zig");
const use_node = @import("use_node.zig");
const switch_conv = @import("switch.zig");
const paint_server = @import("paint_server.zig");
const clippath_parser = @import("clippath.zig");
const mask_parser = @import("mask.zig");
const filter_parser = @import("filter.zig");
const image_parser = @import("image.zig");
const text_parser = @import("text.zig");

const AId = svgtree.AId;
const EId = svgtree.EId;
const SvgNode = svgtree.SvgNode;
const Length = svgtypes.Length;
const Transform = pathlib.Transform;
const NonZeroRect = pathlib.NonZeroRect;
const Rect = pathlib.Rect;
const Size = pathlib.Size;

const log = std.log.scoped(.zvg);

/// What `convertDoc` can fail with: `usvg::Error::InvalidSize`, or memory.
pub const ConvertError = Allocator.Error || error{InvalidSize};

/// The fill and stroke of a `use` or a path, for `context-fill` and
/// `context-stroke` in markers.
pub const ContextPaint = struct {
    fill: ?tree.Fill,
    stroke: ?tree.Stroke,
};

/// The transform and box of the path whose markers are being converted.
pub const ContextPath = struct {
    transform: Transform,
    bbox: ?NonZeroRect,
};

/// Everything a conversion step is told. It is passed down by value and
/// copied where `usvg` clones it.
pub const State = struct {
    parent_clip_path: ?SvgNode = null,
    inside_marker: bool = false,
    /// Stores the resolved fill and stroke of a use node
    /// or a path element (for markers).
    context_element: ?ContextPaint = null,
    /// The transform and bounding box of the path element whose markers
    /// are being converted.
    context_path: ?ContextPath = null,
    fe_image_link: bool = false,
    /// A viewBox of the parent SVG element.
    view_box: NonZeroRect,
    /// A size of the parent `use` element, as (width, height).
    /// Used only during nested `svg` size resolving.
    /// Width and height can be set independently.
    use_size: [2]?f32 = .{ null, null },
    opt: *const Options,
};

/// Everything a conversion needs that lives for all of it: the arena the
/// tree is built in, the document, and the ids and caches of the parts.
pub const Cache = struct {
    /// Everything that ends up in the tree is allocated here.
    arena: Allocator,
    fonts: text_cache.FontCache = .{},
    shaping: text_layout.ShapingContext = .{},

    clip_paths: std.StringHashMapUnmanaged(*tree.ClipPath) = .empty,
    masks: std.StringHashMapUnmanaged(*tree.Mask) = .empty,
    filters: std.StringHashMapUnmanaged(*tree.filter.Filter) = .empty,
    paint: std.StringHashMapUnmanaged(tree.Paint) = .empty,

    /// Generated IDs must not collide with the IDs of this document's elements.
    svg_doc: *const svgtree.Document,

    // used for ID generation
    linear_gradient_index: usize = 0,
    radial_gradient_index: usize = 0,
    pattern_index: usize = 0,
    clip_path_index: usize = 0,
    text_path_index: usize = 0,
    mask_index: usize = 0,
    filter_index: usize = 0,
    image_index: usize = 0,

    pub fn init(arena: Allocator, svg_doc: *const svgtree.Document) Cache {
        return .{ .arena = arena, .svg_doc = svg_doc };
    }

    /// The first `prefix` plus a number that no element of the document has.
    fn genId(self: *Cache, comptime prefix: []const u8, index: *usize) Allocator.Error![]const u8 {
        while (true) {
            index.* += 1;
            const new_id = try std.fmt.allocPrint(self.arena, prefix ++ "{d}", .{index.*});
            if (self.svg_doc.elementById(new_id) == null) return new_id;
        }
    }

    pub fn genLinearGradientId(self: *Cache) Allocator.Error![]const u8 {
        return self.genId("linearGradient", &self.linear_gradient_index);
    }

    pub fn genRadialGradientId(self: *Cache) Allocator.Error![]const u8 {
        return self.genId("radialGradient", &self.radial_gradient_index);
    }

    pub fn genPatternId(self: *Cache) Allocator.Error![]const u8 {
        return self.genId("pattern", &self.pattern_index);
    }

    pub fn genClipPathId(self: *Cache) Allocator.Error![]const u8 {
        return self.genId("clipPath", &self.clip_path_index);
    }

    pub fn genTextPathId(self: *Cache) Allocator.Error![]const u8 {
        return self.genId("textPathPath", &self.text_path_index);
    }

    pub fn genMaskId(self: *Cache) Allocator.Error![]const u8 {
        return self.genId("mask", &self.mask_index);
    }

    pub fn genFilterId(self: *Cache) Allocator.Error![]const u8 {
        return self.genId("filter", &self.filter_index);
    }

    pub fn genImageId(self: *Cache) Allocator.Error![]const u8 {
        return self.genId("image", &self.image_index);
    }
};

/// The `isolation` property.
pub const Isolation = enum { auto, isolate };

/// The bounding box of the group being converted, as a closure would give it:
/// `usvg` calls `object_bbox()` after the group's children are in.
pub const ObjectBBox = struct {
    group: *const tree.Group,

    pub fn get(self: ObjectBBox) ?NonZeroRect {
        const r = self.group.boundingBox() orelse return null;
        return r.toNonZeroRect();
    }
};

// The methods `usvg` adds to `SvgNode`.

/// `convert_length`: the attribute, or `def` when it is missing.
pub fn convertLength(node: SvgNode, aid: AId, object_units: tree.Units, state: *const State, def: Length) f32 {
    return units.convertLength(node.attribute(Length, aid) orelse def, node, aid, object_units, state);
}

/// `convert_user_length`.
pub fn convertUserLength(node: SvgNode, aid: AId, state: *const State, def: Length) f32 {
    return convertLength(node, aid, .user_space_on_use, state, def);
}

/// `parse_viewbox`.
pub fn parseViewbox(node: SvgNode) ?NonZeroRect {
    const vb = node.attribute(svgtypes.ViewBox, .view_box) orelse return null;
    return NonZeroRect.fromXywh(@floatCast(vb.x), @floatCast(vb.y), @floatCast(vb.w), @floatCast(vb.h));
}

/// `resolve_length`: the value of the nearest ancestor that sets `aid`.
pub fn resolveLength(node: SvgNode, aid: AId, state: *const State, def: f32) f32 {
    var it = node.ancestors();
    while (it.next()) |n| {
        if (n.hasAttribute(aid)) {
            if (n.attribute(Length, aid)) |length| {
                return units.convertUserLength(length, n, aid, state);
            }
            break;
        }
    }
    return def;
}

/// `resolve_valid_length`: `resolveLength`, or null when it is not above zero.
pub fn resolveValidLength(node: SvgNode, aid: AId, state: *const State, def: f32) ?f32 {
    const n = resolveLength(node, aid, state, def);
    return scalar.nonZeroPositive(n);
}

/// `try_convert_length`: null when the attribute is missing.
pub fn tryConvertLength(node: SvgNode, aid: AId, object_units: tree.Units, state: *const State) ?f32 {
    const length = node.attribute(Length, aid) orelse return null;
    return units.convertLength(length, node, aid, object_units, state);
}

/// `has_valid_transform`: a transform that does not parse, or is invalid,
/// does not hide the element.
fn hasValidTransform(node: SvgNode, aid: AId) bool {
    // Do not use Node::attribute::<Transform>, because it will always
    // return a valid transform.
    const attr = node.attribute([]const u8, aid) orelse return true;

    const ts = svgtypes.Transform.fromStr(attr) catch return true;

    const t = Transform.fromRow(
        @floatCast(ts.a),
        @floatCast(ts.b),
        @floatCast(ts.c),
        @floatCast(ts.d),
        @floatCast(ts.e),
        @floatCast(ts.f),
    );
    return t.isValid();
}

/// `is_visible_element`.
pub fn isVisibleElement(node: SvgNode, opt: *const Options) bool {
    const display = node.attribute([]const u8, .display);
    const not_none = if (display) |d| !std.mem.eql(u8, d, "none") else true;
    return not_none and hasValidTransform(node, .transform) and switch_conv.isConditionPassed(node, opt);
}

/// `resolve_transform`: the transform, moved around its `transform-origin`.
pub fn resolveTransform(node: SvgNode, transform_aid: AId, state: *const State) Transform {
    var transform: Transform = node.attribute(Transform, transform_aid) orelse .identity;
    const transform_origin: ?svgtypes.TransformOrigin = node.attribute(svgtypes.TransformOrigin, .transform_origin) orelse blk: {
        // The root SVG uses the CSS initial origin; other SVG elements use (0, 0).
        if (node.tagName() == .svg and node.parentElement() == null) {
            break :blk svgtypes.TransformOrigin.init(
                Length.init(50.0, .percent),
                Length.init(50.0, .percent),
                Length.init(0.0, .none),
            );
        }
        break :blk null;
    };

    if (transform_origin) |origin| {
        const dx = units.convertLength(origin.x_offset, node, .width, .user_space_on_use, state);
        const dy = units.convertLength(origin.y_offset, node, .height, .user_space_on_use, state);
        transform = Transform.identity
            .preTranslate(dx, dy)
            .preConcat(transform)
            .preTranslate(-dx, -dy);
    }

    return transform;
}

/// `SvgColorExt::split_alpha`: the colour, and its alpha as an opacity.
pub fn splitAlpha(c: svgtypes.Color) struct { tree.Color, f32 } {
    return .{ tree.Color.rgb(c.red, c.green, c.blue), @as(f32, @floatFromInt(c.alpha)) / 255.0 };
}

/// Converts an input document into a tree that lives in `tree_arena`.
///
/// Errors: `InvalidSize` when the document has no usable size.
pub fn convertDoc(svg_doc: *const svgtree.Document, opt: *const Options, tree_arena: *std.heap.ArenaAllocator) ConvertError!*tree.Tree {
    const arena = tree_arena.allocator();
    const svg = svg_doc.rootElement();
    const resolved = resolveSvgSize(svg, opt);
    const size = resolved.size orelse return error.InvalidSize;
    const view_box_rect = parseViewbox(svg) orelse size.toNonZeroRect(0.0, 0.0).?;
    const view_box: tree.ViewBox = .{
        .rect = view_box_rect,
        .aspect = svg.attribute(svgtypes.AspectRatio, .preserve_aspect_ratio) orelse .{ .@"align" = .x_mid_y_mid, .slice = false },
    };

    const background_color = svg.attribute(svgtypes.Color, .background_color);

    const tree_ptr = try arena.create(tree.Tree);
    tree_ptr.* = .{
        .arena = tree_arena,
        .size = size,
        .root = .empty,
    };

    if (!isVisibleElement(svg, opt)) {
        return tree_ptr;
    }

    const state: State = .{
        .parent_clip_path = null,
        .context_element = null,
        .context_path = null,
        .inside_marker = false,
        .fe_image_link = false,
        .view_box = view_box.rect,
        .use_size = .{ null, null },
        .opt = opt,
    };

    var cache = Cache.init(arena, svg_doc);

    // The root transform wraps the viewBox mapping, so its origin is resolved
    // against the viewport rather than the viewBox.
    var root_state = state;
    root_state.view_box = size.toNonZeroRect(0.0, 0.0).?;
    const svg_ts = resolveTransform(svg, .transform, &root_state);
    const root_ts = svg_ts.preConcat(view_box.toTransform(size));
    if (root_ts.isIdentity() and background_color == null) {
        try convertChildren(svg_doc.root(), &state, &cache, &tree_ptr.root);
    } else {
        var g: tree.Group = .empty;

        if (background_color) |color| {
            if (try backgroundPath(arena, color, view_box.rect.toRect())) |path| {
                try g.children.append(arena, .{ .path = path });
            }
        }

        g.transform = root_ts;
        g.abs_transform = root_ts;
        try convertChildren(svg_doc.root(), &state, &cache, &g);
        try appendGroup(arena, &tree_ptr.root, g);
    }

    // Clear cache to make sure that all `Arc<T>` objects have a single strong reference.
    cache.clip_paths.clearRetainingCapacity();
    cache.masks.clearRetainingCapacity();
    cache.filters.clearRetainingCapacity();
    cache.paint.clearRetainingCapacity();

    try paint_server.updatePaintServers(
        &tree_ptr.root,
        Transform.identity,
        null,
        null,
        &cache,
    );
    try tree_ptr.collect();
    if (comptime @import("build_options").text) try cache.fonts.usedFonts(arena, &tree_ptr.fonts);

    if (resolved.restore_viewbox) {
        try calculateSvgBbox(arena, tree_ptr);
    }

    return tree_ptr;
}

/// A rectangle with the colour of a `background-color`.
fn backgroundPath(arena: Allocator, background_color: svgtypes.Color, area: Rect) Allocator.Error!?*tree.Path {
    const path = try pathlib.PathBuilder.fromRect(arena, area);
    const path_ptr = try arena.create(pathlib.Path);
    path_ptr.* = path;

    const rgb, const opacity = splitAlpha(background_color);
    const fill: tree.Fill = .{
        .paint = .{ .color = rgb },
        .opacity = scalar.normalized(opacity) orelse return null,
    };

    const p = try arena.create(tree.Path);
    p.* = .{ .data = path_ptr, .fill = fill };
    return p;
}

const ResolvedSize = struct {
    size: ?Size,
    restore_viewbox: bool,
};

/// The size of the document: from `width`, `height` and `viewBox`.
fn resolveSvgSize(svg: SvgNode, opt: *const Options) ResolvedSize {
    var state: State = .{
        .parent_clip_path = null,
        .context_element = null,
        .context_path = null,
        .inside_marker = false,
        .fe_image_link = false,
        .view_box = NonZeroRect.fromXywh(0.0, 0.0, 100.0, 100.0).?,
        .use_size = .{ null, null },
        .opt = opt,
    };

    const def = Length.init(100.0, .percent);
    var width: Length = svg.attribute(Length, .width) orelse def;
    var height: Length = svg.attribute(Length, .height) orelse def;

    const view_box = parseViewbox(svg);

    const restore_viewbox = if ((width.unit == .percent or height.unit == .percent) and view_box == null) blk: {
        // Apply the percentages to the fallback size.
        if (width.unit == .percent) {
            width = Length.init((width.number / 100.0) * @as(f64, opt.default_size.width), .none);
        }

        if (height.unit == .percent) {
            height = Length.init((height.number / 100.0) * @as(f64, opt.default_size.height), .none);
        }

        break :blk true;
    } else false;

    const size: ?Size = if (view_box) |vbox| blk: {
        state.view_box = vbox;

        const w: f32 = if (width.unit == .percent)
            vbox.width() * (@as(f32, @floatCast(width.number)) / 100.0)
        else
            convertUserLength(svg, .width, &state, def);

        const h: f32 = if (height.unit == .percent)
            vbox.height() * (@as(f32, @floatCast(height.number)) / 100.0)
        else
            convertUserLength(svg, .height, &state, def);

        // If exactly one of width and height is specified, compute the missing
        // dimension from the specified one and the viewBox aspect ratio.
        const has_width = svg.attribute(Length, .width) != null;
        const has_height = svg.attribute(Length, .height) != null;
        if (has_width and !has_height) {
            break :blk Size.fromWh(w, vbox.height() * w / vbox.width());
        } else if (!has_width and has_height) {
            break :blk Size.fromWh(vbox.width() * h / vbox.height(), h);
        }
        break :blk Size.fromWh(w, h);
    } else Size.fromWh(
        units.convertUserLength(width, svg, .width, &state),
        units.convertUserLength(height, svg, .height, &state),
    );

    return .{ .size = size, .restore_viewbox = restore_viewbox };
}

/// Sets the size of the tree to the box of its content, for documents that
/// have no size of their own.
fn calculateSvgBbox(arena: Allocator, tree_ptr: *tree.Tree) Allocator.Error!void {
    const bbox = (try tree_ptr.root.absBoundingBox(arena)) orelse return;
    if (Size.fromWh(bbox.right, bbox.bottom)) |size| {
        tree_ptr.size = size;
    }
}

/// Appends a group to the children of `parent`, in the arena.
pub fn appendGroup(arena: Allocator, parent: *tree.Group, g: tree.Group) Allocator.Error!void {
    const ptr = try arena.create(tree.Group);
    ptr.* = g;
    try parent.children.append(arena, .{ .group = ptr });
}

/// Converts all children of `parent_node` into `parent`.
pub fn convertChildren(parent_node: SvgNode, state: *const State, cache: *Cache, parent: *tree.Group) Allocator.Error!void {
    var it = parent_node.children();
    while (it.next()) |node| {
        try convertElement(node, state, cache, parent);
    }
}

const ElementCtx = struct {
    node: SvgNode,
    tag_name: EId,
    state: *const State,
};

fn collectElement(ctx: ElementCtx, cache: *Cache, g: *tree.Group) Allocator.Error!void {
    try convertElementImpl(ctx.tag_name, ctx.node, ctx.state, cache, g);
}

/// Converts one element of the document into `parent`.
pub fn convertElement(node: SvgNode, state: *const State, cache: *Cache, parent: *tree.Group) Allocator.Error!void {
    const tag_name = node.tagName() orelse return;

    if (!tag_name.isGraphic() and !(tag_name == .g or tag_name == .@"switch" or tag_name == .svg)) return;

    if (!isVisibleElement(node, state.opt)) return;

    if (tag_name == .use) {
        try use_node.convert(node, state, cache, parent);
        return;
    }

    if (tag_name == .@"switch") {
        try switch_conv.convert(node, state, cache, parent);
        return;
    }

    // A nested `svg` is handled just like `use`: it must not be wrapped in an
    // additional `convert_group`, otherwise its `transform` (and other group
    // properties) would be applied twice, since `convert_svg`
    // already creates its own group. The outermost `svg` (no parent element)
    // is intentionally not handled here - it's processed directly in
    // `convert_doc`.
    if (tag_name == .svg and node.parentElement() != null) {
        try use_node.convertSvg(node, state, cache, parent);
        return;
    }

    if (try convertGroup(node, state, false, cache, parent, ElementCtx{ .node = node, .tag_name = tag_name, .state = state }, collectElement)) |g| {
        try appendGroup(cache.arena, parent, g);
    }
}

fn convertElementImpl(tag_name: EId, node: SvgNode, state: *const State, cache: *Cache, parent: *tree.Group) Allocator.Error!void {
    switch (tag_name) {
        .rect, .circle, .ellipse, .line, .polyline, .polygon, .path => {
            if (try shapes.convert(node, state, cache)) |path| {
                try convertPath(node, path, state, cache, parent);
            }
        },
        .image => {
            _ = try image_parser.convert(node, state, cache, parent);
        },
        .text => {
            try text_parser.convert(node, state, cache, parent);
        },
        // Only the outermost `svg` reaches this point; nested `svg` elements are
        // handled earlier in `convertElement`. The root `svg` itself is
        // skipped and only its children are converted.
        .svg, .g => try convertChildren(node, state, cache, parent),
        else => {},
    }
}

/// `clipPath` can have only shape and `text` children.
///
/// `line` doesn't impact rendering because stroke is always disabled
/// for `clipPath` children.
pub fn convertClipPathElements(clip_node: SvgNode, state: *const State, cache: *Cache, parent: *tree.Group) Allocator.Error!void {
    var it = clip_node.children();
    while (it.next()) |node| {
        const tag_name = node.tagName() orelse continue;

        if (!tag_name.isGraphic()) continue;

        if (!isVisibleElement(node, state.opt)) continue;

        if (tag_name == .use) {
            try use_node.convert(node, state, cache, parent);
            continue;
        }

        if (try convertGroup(node, state, false, cache, parent, ElementCtx{ .node = node, .tag_name = tag_name, .state = state }, collectClipPathElement)) |g| {
            try appendGroup(cache.arena, parent, g);
        }
    }
}

fn collectClipPathElement(ctx: ElementCtx, cache: *Cache, g: *tree.Group) Allocator.Error!void {
    try convertClipPathElementsImpl(ctx.tag_name, ctx.node, ctx.state, cache, g);
}

fn convertClipPathElementsImpl(tag_name: EId, node: SvgNode, state: *const State, cache: *Cache, parent: *tree.Group) Allocator.Error!void {
    switch (tag_name) {
        .rect, .circle, .ellipse, .polyline, .polygon, .path => {
            if (try shapes.convert(node, state, cache)) |path| {
                try convertPath(node, path, state, cache, parent);
            }
        },
        .text => {
            try text_parser.convert(node, state, cache, parent);
        },
        else => {
            log.warn("'{s}' is no a valid 'clip-path' child.", .{@tagName(tag_name)});
        },
    }
}

/// Wraps what `collect` puts in a group into a group of its own when the
/// node needs one (opacity, clip, mask, filter, transform, blend, ...).
/// Returns null when the children were moved to `parent` instead.
pub fn convertGroup(
    node: SvgNode,
    state: *const State,
    force: bool,
    cache: *Cache,
    parent: *tree.Group,
    ctx: anytype,
    comptime collect: fn (@TypeOf(ctx), *Cache, *tree.Group) Allocator.Error!void,
) Allocator.Error!?tree.Group {
    const arena = cache.arena;

    // A `clipPath` child cannot have an opacity.
    const opacity: f32 = if (state.parent_clip_path == null)
        node.attributeOpacity(.opacity) orelse 1.0
    else
        1.0;

    const tag_name = node.tagName();
    const is_root_svg = tag_name == .svg and node.parentElement() == null;
    const transform: Transform = if (is_root_svg)
        // Already applied outside the viewBox mapping in `convert_doc`.
        .identity
    else
        resolveTransform(node, .transform, state);
    const blend_mode: tree.BlendMode = node.attribute(tree.BlendMode, .mix_blend_mode) orelse .normal;
    const isolate = (node.attribute(Isolation, .isolation) orelse .auto) == .isolate;

    // Nodes generated by markers must not have an ID. Otherwise we would have duplicates.
    const is_g_or_use = tag_name == .g or tag_name == .use;
    const id: []const u8 = if (is_g_or_use and !state.inside_marker) node.elementId() else "";

    const abs_transform = parent.abs_transform.preConcat(transform);
    var g: tree.Group = .{
        .id = id,
        .transform = transform,
        .abs_transform = abs_transform,
        .opacity = opacity,
        .blend_mode = blend_mode,
        .isolate = isolate,
        .clip_path = null,
        .mask = null,
        .filters = &.{},
        .is_context_element = false,
    };
    try collect(ctx, cache, &g);

    const object_bbox: ObjectBBox = .{ .group = &g };

    // `mask` and `filter` cannot be set on `clipPath` children.
    // But `clip-path` can.

    var clip_path: ?*tree.ClipPath = null;
    if (node.attribute(SvgNode, .clip_path)) |link| {
        if (link.tagName() == .clip_path) {
            clip_path = (try clippath_parser.convert(link, state, object_bbox, cache)) orelse return null;
        }
    }

    var mask: ?*tree.Mask = null;
    if (state.parent_clip_path == null) {
        if (node.attribute(SvgNode, .mask)) |link| {
            const mode = mask_parser.maskMode(node);
            mask = (try mask_parser.convert(link, state, object_bbox, mode, cache)) orelse return null;
        }
    }

    var filters: []const *tree.filter.Filter = &.{};
    if (state.parent_clip_path == null) {
        const filter_value = node.attribute([]const u8, .filter);
        if (filter_value != null and std.mem.eql(u8, filter_value.?, "none")) {
            // Do nothing.
        } else if (node.hasAttribute(.filter)) {
            filters = (try filter_parser.convert(node, state, object_bbox.get(), cache)) orelse return null;
        }
    }

    const required = !scalar.approxEqUlps(opacity, 1.0, 4) or
        clip_path != null or
        mask != null or
        filters.len != 0 or
        !transform.isIdentity() or
        blend_mode != .normal or
        isolate or
        is_g_or_use or
        force;

    if (!required) {
        try parent.children.appendSlice(arena, g.children.items);
        return null;
    }

    g.clip_path = clip_path;
    g.mask = mask;
    g.filters = filters;

    return g;
}

/// Appends `path` to `parent`: a copy of it in the arena.
fn appendPath(arena: Allocator, parent: *tree.Group, path: tree.Path) Allocator.Error!void {
    const ptr = try arena.create(tree.Path);
    ptr.* = path;
    try parent.children.append(arena, .{ .path = ptr });
}

fn convertPath(
    node: SvgNode,
    path: *const pathlib.Path,
    state: *const State,
    cache: *Cache,
    parent: *tree.Group,
) Allocator.Error!void {
    const arena = cache.arena;
    if (path.verbs.len < 2) return;

    const visibility = node.findAttribute(tree.Visibility, .visibility) orelse .visible;
    if (state.parent_clip_path != null and visibility != .visible) return;

    const has_bbox = path.bounds.width() > 0.0 and path.bounds.height() > 0.0;
    var fill = try style.resolveFill(node, has_bbox, state, cache);
    var stroke = try style.resolveStroke(node, has_bbox, state, cache);
    var visible = visibility == .visible;
    const rendering_mode = node.findAttribute(tree.ShapeRendering, .shape_rendering) orelse state.opt.shape_rendering;

    // TODO: handle `markers` before `stroke`
    const raw_paint_order: svgtypes.PaintOrder = node.findAttribute(svgtypes.PaintOrder, .paint_order) orelse svgtypes.PaintOrder.default;
    const paint_order = svgPaintOrderToUsvg(raw_paint_order);
    const path_transform = parent.abs_transform;

    // If a path doesn't have a fill or a stroke then it's invisible.
    // By setting `visibility` to `hidden` we are disabling rendering of this path.
    if (fill == null and stroke == null) {
        visible = false;
    }

    if (fill) |*f| {
        if (f.context_element) |ce| {
            if (std.meta.activeTag(ce) == .path_node) {
                if (state.context_path) |cp| {
                    _ = try paint_server.processPaint(
                        &f.paint,
                        true,
                        cp.transform,
                        if (cp.bbox) |r| r.toRect() else null,
                        path_transform,
                        path.bounds,
                        cache,
                    );
                    f.context_element = null;
                }
            }
        }
    }

    if (stroke) |*s| {
        try style.calibratePathDashes(node, path, s, arena);
        if (s.context_element) |ce| {
            if (std.meta.activeTag(ce) == .path_node) {
                if (state.context_path) |cp| {
                    _ = try paint_server.processPaint(
                        &s.paint,
                        true,
                        cp.transform,
                        if (cp.bbox) |r| r.toRect() else null,
                        path_transform,
                        path.bounds,
                        cache,
                    );
                    s.context_element = null;
                }
            }
        }
    }

    var markers_group: ?tree.Group = null;
    if (marker.isValid(node) and visibility == .visible) {
        var marker_group: tree.Group = .{
            .is_marker_group = true,
            .abs_transform = parent.abs_transform,
        };

        var marker_state = state.*;

        const bbox: ?NonZeroRect = if (path.computeTightBounds()) |r| r.toNonZeroRect() else null;

        var fill_for_context = fill;
        if (fill_for_context) |*f| f.context_element = .path_node;

        var stroke_for_context = stroke;
        if (stroke_for_context) |*s| s.context_element = .path_node;

        marker_state.context_element = .{ .fill = fill_for_context, .stroke = stroke_for_context };
        marker_state.context_path = .{ .transform = path_transform, .bbox = bbox };

        try marker.convert(node, path, &marker_state, cache, &marker_group);
        markers_group = marker_group;
    }

    // Nodes generated by markers must not have an ID. Otherwise we would have duplicates.
    const id: []const u8 = if (!state.inside_marker) node.elementId() else "";

    const tree_path: tree.Path = .{
        .id = id,
        .visible = visible,
        .fill = fill,
        .stroke = stroke,
        .paint_order = paint_order,
        .rendering_mode = rendering_mode,
        .data = path,
        .abs_transform = path_transform,
    };

    const order = raw_paint_order.order;
    if (markers_group) |markers_node| {
        if (order[0] == .markers) {
            try appendGroup(arena, parent, markers_node);
            try appendPath(arena, parent, tree_path);
            return;
        }
        if (order[1] == .markers) {
            try appendSinglePaintPath(arena, order[0], tree_path, parent);
            try appendGroup(arena, parent, markers_node);
            try appendSinglePaintPath(arena, order[2], tree_path, parent);
            return;
        }
        if (order[2] == .markers) {
            try appendPath(arena, parent, tree_path);
            try appendGroup(arena, parent, markers_node);
            return;
        }
    }
    try appendPath(arena, parent, tree_path);
}

fn appendSinglePaintPath(arena: Allocator, paint_order_kind: svgtypes.PaintOrderKind, path: tree.Path, parent: *tree.Group) Allocator.Error!void {
    switch (paint_order_kind) {
        .fill => {
            if (path.fill != null) {
                var fill_path = path;
                fill_path.stroke = null;
                fill_path.id = "";
                try appendPath(arena, parent, fill_path);
            }
        },
        .stroke => {
            if (path.stroke != null) {
                var stroke_path = path;
                stroke_path.fill = null;
                stroke_path.id = "";
                try appendPath(arena, parent, stroke_path);
            }
        },
        .markers => {},
    }
}

/// The paint order of `paint-order`, in the two forms `usvg` knows.
pub fn svgPaintOrderToUsvg(order: svgtypes.PaintOrder) tree.PaintOrder {
    if (order.order[0] == .stroke) return .stroke_and_fill;
    if (order.order[0] == .markers and order.order[1] == .stroke) return .stroke_and_fill;
    return .fill_and_stroke;
}
