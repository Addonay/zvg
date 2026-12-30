//! The simplified document that parsing an SVG gives: groups, paths, pictures
//! and text, with every style resolved, every unit in pixels and every
//! reference followed. A port of `usvg`'s tree.
//!
//! Everything in it lives in the tree's arena and is not changed once parsing
//! is done, so a parsed tree can be rendered from several threads.
const std = @import("std");
const Allocator = std.mem.Allocator;
const pathlib = @import("path/root.zig");
const svgtypes = @import("svgtypes/root.zig");
const text_layout = @import("text/layout.zig");

pub const filter = @import("filter/types.zig");

pub const Rect = pathlib.Rect;
pub const NonZeroRect = pathlib.NonZeroRect;
pub const Size = pathlib.Size;
pub const Transform = pathlib.Transform;

pub const Units = enum { user_space_on_use, object_bounding_box };

pub const Visibility = enum { visible, hidden, collapse };

pub const ShapeRendering = enum {
    optimize_speed,
    crisp_edges,
    geometric_precision,

    pub const default: ShapeRendering = .geometric_precision;

    pub fn useShapeAntialiasing(self: ShapeRendering) bool {
        return self == .geometric_precision;
    }

    pub fn fromStr(s: []const u8) ?ShapeRendering {
        return names.get(s);
    }
    const names: std.StaticStringMap(ShapeRendering) = .initComptime(.{ .{ "optimizeSpeed", .optimize_speed }, .{ "crispEdges", .crisp_edges }, .{ "geometricPrecision", .geometric_precision } });
};

pub const TextRendering = enum {
    optimize_speed,
    optimize_legibility,
    geometric_precision,

    pub const default: TextRendering = .optimize_legibility;

    pub fn fromStr(s: []const u8) ?TextRendering {
        return names.get(s);
    }
    const names: std.StaticStringMap(TextRendering) = .initComptime(.{ .{ "optimizeSpeed", .optimize_speed }, .{ "optimizeLegibility", .optimize_legibility }, .{ "geometricPrecision", .geometric_precision } });
};

pub const ImageRendering = enum {
    optimize_quality,
    optimize_speed,
    smooth,
    high_quality,
    crisp_edges,
    pixelated,

    pub const default: ImageRendering = .optimize_quality;

    pub fn fromStr(s: []const u8) ?ImageRendering {
        return names.get(s);
    }
    const names: std.StaticStringMap(ImageRendering) = .initComptime(.{ .{ "optimizeQuality", .optimize_quality }, .{ "optimizeSpeed", .optimize_speed }, .{ "smooth", .smooth }, .{ "high-quality", .high_quality }, .{ "crisp-edges", .crisp_edges }, .{ "pixelated", .pixelated } });
};

pub const BlendMode = enum {
    normal,
    multiply,
    screen,
    overlay,
    darken,
    lighten,
    color_dodge,
    color_burn,
    hard_light,
    soft_light,
    difference,
    exclusion,
    hue,
    saturation,
    color,
    luminosity,
    plus_lighter,

    /// The CSS name, such as `color-dodge`.
    pub fn name(self: BlendMode) []const u8 {
        return switch (self) {
            .color_dodge => "color-dodge",
            .color_burn => "color-burn",
            .hard_light => "hard-light",
            .soft_light => "soft-light",
            .plus_lighter => "plus-lighter",
            else => @tagName(self),
        };
    }

    pub fn fromStr(s: []const u8) ?BlendMode {
        for (std.enums.values(BlendMode)) |m| if (std.mem.eql(u8, m.name(), s)) return m;
        return null;
    }
};

pub const ColorInterpolation = enum { srgb, linear_rgb };

pub const SpreadMethod = enum { pad, reflect, repeat };

pub const Color = struct {
    red: u8,
    green: u8,
    blue: u8,

    pub const black: Color = .{ .red = 0, .green = 0, .blue = 0 };
    pub const white: Color = .{ .red = 255, .green = 255, .blue = 255 };

    pub fn rgb(red: u8, green: u8, blue: u8) Color {
        return .{ .red = red, .green = green, .blue = blue };
    }
};

pub const Stop = struct {
    /// 0..1.
    offset: f32,
    color: Color,
    /// 0..1.
    opacity: f32,
};

/// What linear and radial gradients share.
pub const BaseGradient = struct {
    /// Never empty.
    id: []const u8,
    /// Only used while parsing.
    units: Units,
    transform: Transform,
    spread_method: SpreadMethod,
    color_interpolation: ColorInterpolation,
    stops: []const Stop,
};

pub const LinearGradient = struct {
    base: BaseGradient,
    x1: f32,
    y1: f32,
    x2: f32,
    y2: f32,
};

pub const RadialGradient = struct {
    base: BaseGradient,
    cx: f32,
    cy: f32,
    r: f32,
    fx: f32,
    fy: f32,
    fr: f32,
};

pub const Pattern = struct {
    /// Never empty.
    id: []const u8,
    /// Only used while parsing.
    units: Units,
    /// Only used while parsing.
    content_units: Units,
    transform: Transform,
    rect: NonZeroRect,
    view_box: ?ViewBox,
    root: Group,
};

pub const LineCap = pathlib.LineCap;
pub const LineJoin = pathlib.LineJoin;
pub const FillRule = enum { non_zero, even_odd };

/// Whose paint `context-fill` and `context-stroke` took.
pub const ContextElement = union(enum) {
    /// The box is needed to convert object bounding box units.
    use_node,
    path_node,
};

pub const Stroke = struct {
    paint: Paint = .{ .color = .black },
    dasharray: ?[]const f32 = null,
    dashoffset: f32 = 0,
    /// At least 1.
    miterlimit: f32 = 4,
    opacity: f32 = 1,
    /// More than 0.
    width: f32 = 1,
    linecap: LineCap = .butt,
    linejoin: LineJoin = .miter,
    context_element: ?ContextElement = null,

    /// `arena` holds the dashes.
    pub fn toPathStroke(self: Stroke, arena: Allocator) Allocator.Error!pathlib.Stroke {
        return .{
            .width = self.width,
            .miter_limit = self.miterlimit,
            .line_cap = self.linecap,
            .line_join = self.linejoin,
            .dash = if (self.dasharray) |list| try pathlib.StrokeDash.init(arena, list, self.dashoffset) else null,
        };
    }
};

pub const Fill = struct {
    paint: Paint = .{ .color = .black },
    opacity: f32 = 1,
    rule: FillRule = .non_zero,
    context_element: ?ContextElement = null,
};

pub const Paint = union(enum) {
    color: Color,
    linear_gradient: *LinearGradient,
    radial_gradient: *RadialGradient,
    pattern: *Pattern,

    /// Gradients and patterns are the same only when they are one object.
    pub fn eql(a: Paint, b: Paint) bool {
        return std.meta.eql(a, b);
    }
};

pub const ClipPath = struct {
    /// Never empty.
    id: []const u8,
    transform: Transform = .identity,
    clip_path: ?*ClipPath = null,
    root: Group = .empty,
};

pub const MaskType = enum { luminance, alpha };

pub const Mask = struct {
    /// Never empty.
    id: []const u8,
    rect: NonZeroRect,
    kind: MaskType,
    color_interpolation: ColorInterpolation,
    mask: ?*Mask,
    root: Group,
};

pub const Node = union(enum) {
    group: *Group,
    path: *Path,
    image: *Image,
    text: *Text,

    pub fn id(self: Node) []const u8 {
        return switch (self) {
            inline else => |n| n.id,
        };
    }

    pub fn absTransform(self: Node) Transform {
        return switch (self) {
            inline else => |n| n.abs_transform,
        };
    }

    /// The box around the shape, without its stroke, in its own coordinates.
    pub fn boundingBox(self: Node) ?Rect {
        return switch (self) {
            .group => |g| g.boundingBox(),
            .path => |p| p.boundingBox(),
            .image => |i| i.boundingBox(),
            .text => |t| t.bounding_box,
        };
    }

    /// The same in the coordinates of the document.
    pub fn absBoundingBox(self: Node, gpa: Allocator) Allocator.Error!?Rect {
        return switch (self) {
            .group => |g| g.absBoundingBox(gpa),
            .path => |p| p.absBoundingBox(gpa),
            .image => |i| i.abs_bounding_box.toRect(),
            .text => |t| t.abs_bounding_box,
        };
    }

    /// The box around the shape and its stroke. `gpa` is only used while
    /// computing it, here and below.
    pub fn strokeBoundingBox(self: Node, gpa: Allocator) Allocator.Error!?Rect {
        return switch (self) {
            .group => |g| g.strokeBoundingBox(gpa),
            .path => |p| p.strokeBoundingBox(gpa),
            .image => |i| i.boundingBox(),
            .text => |t| t.stroke_bounding_box,
        };
    }

    pub fn absStrokeBoundingBox(self: Node, gpa: Allocator) Allocator.Error!?Rect {
        return switch (self) {
            .group => |g| g.absStrokeBoundingBox(gpa),
            .path => |p| p.absStrokeBoundingBox(gpa),
            .image => |i| i.abs_bounding_box.toRect(),
            .text => |t| t.abs_stroke_bounding_box,
        };
    }

    /// The box of what drawing the node touches, filters included.
    pub fn absLayerBoundingBox(self: Node, gpa: Allocator) Allocator.Error!?NonZeroRect {
        return switch (self) {
            .group => |g| g.absLayerBoundingBox(gpa),
            else => ((try self.absBoundingBox(gpa)) orelse return null).toNonZeroRect(),
        };
    }

    fn toParentCoordinates(self: Node, rect: Rect) Rect {
        return switch (self) {
            .group => |g| rect.transform(g.transform) orelse rect,
            else => rect,
        };
    }

    /// Calls `f(ctx, *const Group) !void` for every group this node refers to:
    /// patterns, clips, masks, filter pictures, nested SVGs and flattened text.
    pub fn subroots(self: Node, ctx: anytype, comptime f: anytype) !void {
        switch (self) {
            .group => |g| {
                if (g.clip_path) |clip| {
                    try f(ctx, &clip.root);
                    if (clip.clip_path) |sub| try f(ctx, &sub.root);
                }
                if (g.mask) |mask| {
                    try f(ctx, &mask.root);
                    if (mask.mask) |sub| try f(ctx, &sub.root);
                }
                for (g.filters) |flt| for (flt.nodes) |n| if (n.primitive == .image) try f(ctx, n.primitive.image);
            },
            .path => |p| {
                if (p.fill) |fill| if (fill.paint == .pattern) try f(ctx, &fill.paint.pattern.root);
                if (p.stroke) |stroke| if (stroke.paint == .pattern) try f(ctx, &stroke.paint.pattern.root);
            },
            .image => |i| if (i.kind == .svg) try f(ctx, &i.kind.svg.root),
            .text => |t| try f(ctx, &t.flattened),
        }
    }
};

/// A value worked out the first time it is asked for. Safe when several
/// threads ask at once: whoever comes second works it out for itself.
fn Lazy(comptime T: type) type {
    return struct {
        state: std.atomic.Value(u8) = .init(empty),
        value: T = undefined,

        const empty = 0;
        const busy = 1;
        const ready = 2;

        fn get(self: *@This()) ?T {
            return if (self.state.load(.acquire) == ready) self.value else null;
        }

        pub fn set(self: *@This(), value: T) T {
            if (self.state.cmpxchgStrong(empty, busy, .acquire, .monotonic) == null) {
                self.value = value;
                self.state.store(ready, .release);
            }
            return value;
        }
    };
}

pub const Group = struct {
    id: []const u8 = "",
    transform: Transform = .identity,
    /// From the group's own coordinates to the document's.
    abs_transform: Transform = .identity,
    opacity: f32 = 1,
    blend_mode: BlendMode = .normal,
    isolate: bool = false,
    clip_path: ?*ClipPath = null,
    is_context_element: bool = false,
    is_marker_group: bool = false,
    mask: ?*Mask = null,
    filters: []const *filter.Filter = &.{},
    /// While parsing, append with the tree's arena.
    children: std.ArrayList(Node) = .empty,
    boxes: Boxes = .{},

    const Boxes = struct {
        own: Lazy(?Rect) = .{},
        abs: Lazy(?Rect) = .{},
        stroke: Lazy(?Rect) = .{},
        abs_stroke: Lazy(?Rect) = .{},
        layer: Lazy(?NonZeroRect) = .{},
    };

    pub const empty: Group = .{};

    pub fn hasChildren(self: *const Group) bool {
        return self.children.items.len != 0;
    }

    /// The group has to be drawn on its own and then put on what is below.
    pub fn shouldIsolate(self: *const Group) bool {
        return self.isolate or self.opacity != 1 or self.clip_path != null or self.mask != null or
            self.filters.len != 0 or self.blend_mode != .normal;
    }

    pub fn boundingBox(self: *const Group) ?Rect {
        const slot = &@constCast(self).boxes.own;
        if (slot.get()) |v| return v;
        var bbox: BBox = .default;
        for (self.children.items) |child| {
            if (isMarkers(child)) continue;
            if (child.boundingBox()) |b| bbox = bbox.expand(child.toParentCoordinates(b));
        }
        return slot.set(bbox.toRect());
    }

    pub fn absBoundingBox(self: *const Group, gpa: Allocator) Allocator.Error!?Rect {
        const slot = &@constCast(self).boxes.abs;
        if (slot.get()) |v| return v;
        var bbox: BBox = .default;
        for (self.children.items) |child| {
            if (isMarkers(child)) continue;
            if (try child.absBoundingBox(gpa)) |b| bbox = bbox.expand(b);
        }
        return slot.set(bbox.toRect());
    }

    pub fn strokeBoundingBox(self: *const Group, gpa: Allocator) Allocator.Error!?Rect {
        const slot = &@constCast(self).boxes.stroke;
        if (slot.get()) |v| return v;
        var bbox: BBox = .default;
        for (self.children.items) |child| {
            if (isMarkers(child)) continue;
            if (try child.strokeBoundingBox(gpa)) |b| bbox = bbox.expand(child.toParentCoordinates(b));
        }
        return slot.set(bbox.toRect());
    }

    pub fn absStrokeBoundingBox(self: *const Group, gpa: Allocator) Allocator.Error!?Rect {
        const slot = &@constCast(self).boxes.abs_stroke;
        if (slot.get()) |v| return v;
        var bbox: BBox = .default;
        for (self.children.items) |child| {
            if (isMarkers(child)) continue;
            if (try child.absStrokeBoundingBox(gpa)) |b| bbox = bbox.expand(b);
        }
        return slot.set(bbox.toRect());
    }

    pub fn layerBoundingBox(self: *const Group, gpa: Allocator) Allocator.Error!?NonZeroRect {
        const slot = &@constCast(self).boxes.layer;
        if (slot.get()) |v| return v;
        return slot.set(try self.calculateLayerBoundingBox(gpa));
    }

    pub fn absLayerBoundingBox(self: *const Group, gpa: Allocator) Allocator.Error!?NonZeroRect {
        const r = try self.layerBoundingBox(gpa) orelse return null;
        return r.transform(self.abs_transform);
    }

    /// The box around the regions of all its filters.
    pub fn filtersBoundingBox(self: *const Group) ?NonZeroRect {
        var full: BBox = .default;
        for (self.filters) |f| full = full.expand(f.rect().toRect());
        return full.toNonZeroRect();
    }

    fn calculateLayerBoundingBox(self: *const Group, gpa: Allocator) Allocator.Error!?NonZeroRect {
        // The filter region comes before the content.
        if (self.filtersBoundingBox()) |r| return r;
        var bbox: BBox = .default;
        for (self.children.items) |child| {
            const b: ?Rect = switch (child) {
                .group => |g| if (try g.layerBoundingBox(gpa)) |r| (if (r.transform(g.transform)) |t| t.toRect() else null) else null,
                else => try child.strokeBoundingBox(gpa),
            };
            if (b) |r| bbox = bbox.expand(r);
        }
        var layer = bbox.toRect() orelse return null;
        // Nothing outside the clip path shows. Its stroke box is used because
        // that one covers the outlines of glyphs.
        if (self.clip_path) |clip| {
            const c = (try clip.root.strokeBoundingBox(gpa)) orelse return null;
            layer = layer.intersect(c.transform(clip.transform) orelse return null) orelse return null;
        }
        return layer.toNonZeroRect();
    }

    fn isMarkers(node: Node) bool {
        return node == .group and node.group.is_marker_group;
    }
};

pub const PaintOrder = enum { fill_and_stroke, stroke_and_fill };

pub const Path = struct {
    id: []const u8 = "",
    visible: bool = true,
    fill: ?Fill = null,
    stroke: ?Stroke = null,
    paint_order: PaintOrder = .fill_and_stroke,
    rendering_mode: ShapeRendering = .default,
    data: *const pathlib.Path,
    abs_transform: Transform = .identity,
    boxes: Boxes = .{},

    const Boxes = struct {
        own: Lazy(?Rect) = .{},
        abs: Lazy(?Rect) = .{},
        stroke: Lazy(?Rect) = .{},
        abs_stroke: Lazy(?Rect) = .{},
    };

    pub fn boundingBox(self: *const Path) ?Rect {
        const slot = &@constCast(self).boxes.own;
        return slot.get() orelse slot.set(self.data.computeTightBounds());
    }

    pub fn absBoundingBox(self: *const Path, gpa: Allocator) Allocator.Error!?Rect {
        const slot = &@constCast(self).boxes.abs;
        if (slot.get()) |v| return v;
        if (!self.abs_transform.hasSkew()) {
            const b = self.boundingBox() orelse return slot.set(null);
            return slot.set(b.transform(self.abs_transform));
        }
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const data = try self.data.transform(arena.allocator(), self.abs_transform) orelse return slot.set(null);
        return slot.set(data.computeTightBounds());
    }

    pub fn strokeBoundingBox(self: *const Path, gpa: Allocator) Allocator.Error!?Rect {
        const slot = &@constCast(self).boxes.stroke;
        if (slot.get()) |v| return v;
        return slot.set(try calculateStrokeBox(gpa, self.stroke, self.data) orelse self.boundingBox());
    }

    pub fn absStrokeBoundingBox(self: *const Path, gpa: Allocator) Allocator.Error!?Rect {
        const slot = &@constCast(self).boxes.abs_stroke;
        if (slot.get()) |v| return v;
        if (self.stroke == null) return slot.set(try self.absBoundingBox(gpa));
        if (!self.abs_transform.hasSkew()) {
            const b = try self.strokeBoundingBox(gpa) orelse return slot.set(null);
            return slot.set(b.transform(self.abs_transform));
        }
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const data = try self.data.transform(arena.allocator(), self.abs_transform) orelse return slot.set(null);
        return slot.set(try calculateStrokeBox(gpa, self.stroke, &data) orelse try self.absBoundingBox(gpa));
    }

    fn calculateStrokeBox(gpa: Allocator, stroke: ?Stroke, data: *const pathlib.Path) Allocator.Error!?Rect {
        var plain = stroke orelse return null;
        // Dashes only ever make it smaller, and cost a lot.
        plain.dasharray = null;
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const stroked = try data.stroke(a, try plain.toPathStroke(a), 1) orelse return null;
        return stroked.computeTightBounds();
    }
};

/// The bytes of a picture file, or a whole SVG.
pub const ImageKind = union(enum) {
    jpeg: []const u8,
    png: []const u8,
    gif: []const u8,
    webp: []const u8,
    svg: *Tree,
};

pub const Image = struct {
    id: []const u8 = "",
    visible: bool,
    size: Size,
    rendering_mode: ImageRendering,
    kind: ImageKind,
    abs_transform: Transform,
    abs_bounding_box: NonZeroRect,

    pub fn boundingBox(self: *const Image) Rect {
        return self.size.toRect(0, 0).?;
    }
};

pub const FontKey = enum(u64) { _ };

/// A font file and which of the fonts in it. `data` has to outlive the tree.
pub const FontData = struct {
    data: []const u8,
    index: u32 = 0,
};

pub const Tree = struct {
    /// Holds everything below. A nested SVG shares its parent's.
    arena: *std.heap.ArenaAllocator,
    size: Size,
    root: Group,
    linear_gradients: std.ArrayList(*LinearGradient) = .empty,
    radial_gradients: std.ArrayList(*RadialGradient) = .empty,
    patterns: std.ArrayList(*Pattern) = .empty,
    clip_paths: std.ArrayList(*ClipPath) = .empty,
    masks: std.ArrayList(*Mask) = .empty,
    filters: std.ArrayList(*filter.Filter) = .empty,
    /// The fonts its text was laid out with.
    fonts: std.AutoArrayHashMapUnmanaged(FontKey, FontData) = .empty,

    pub fn deinit(self: *Tree) void {
        const arena = self.arena;
        const gpa = arena.child_allocator;
        arena.deinit();
        gpa.destroy(arena);
    }

    pub fn nodeById(self: *const Tree, id: []const u8) ?Node {
        return if (id.len == 0) null else findNode(&self.root, id);
    }

    fn findNode(parent: *const Group, id: []const u8) ?Node {
        for (parent.children.items) |child| {
            if (std.mem.eql(u8, child.id(), id)) return child;
            if (child == .group) if (findNode(child.group, id)) |found| return found;
        }
        return null;
    }

    pub fn hasTextNodes(self: *const Tree) bool {
        return hasText(&self.root);
    }

    fn hasText(root: *const Group) bool {
        for (root.children.items) |node| {
            switch (node) {
                .text => return true,
                .group => |g| if (hasText(g)) return true,
                .image => |i| if (i.kind == .svg and hasText(&i.kind.svg.root)) return true,
                .path => {},
            }
            var found = false;
            node.subroots(&found, struct {
                fn f(out: *bool, g: *const Group) error{}!void {
                    out.* = out.* or hasText(g);
                }
            }.f) catch unreachable;
            if (found) return true;
        }
        return false;
    }

    pub fn hasDefsNodes(self: *const Tree) bool {
        return self.linear_gradients.items.len + self.radial_gradients.items.len + self.patterns.items.len +
            self.filters.items.len + self.clip_paths.items.len + self.masks.items.len != 0;
    }

    /// Fill the lists of gradients, patterns, clips, masks and filters from
    /// what the nodes use. Called once, at the end of parsing.
    pub fn collect(self: *Tree) Allocator.Error!void {
        try collectPaints(self, &self.root);
        try collectClips(self, &self.root);
        try collectMasks(self, &self.root);
        try collectFilters(self, &self.root);
    }

    fn add(self: *Tree, list: anytype, item: anytype) Allocator.Error!void {
        for (list.items) |other| if (other == item) return;
        try list.append(self.arena.allocator(), item);
    }

    fn addPaint(self: *Tree, paint: Paint) Allocator.Error!void {
        switch (paint) {
            .color => {},
            .linear_gradient => |g| try self.add(&self.linear_gradients, g),
            .radial_gradient => |g| try self.add(&self.radial_gradients, g),
            .pattern => |p| try self.add(&self.patterns, p),
        }
    }

    fn collectPaints(self: *Tree, parent: *const Group) Allocator.Error!void {
        for (parent.children.items) |node| {
            switch (node) {
                .group => |g| try collectPaints(self, g),
                .path => |p| {
                    if (p.fill) |f| try self.addPaint(f.paint);
                    if (p.stroke) |s| try self.addPaint(s.paint);
                },
                .image, .text => {},
            }
            try node.subroots(self, collectPaints);
        }
    }

    fn collectClips(self: *Tree, parent: *const Group) Allocator.Error!void {
        for (parent.children.items) |node| {
            if (node == .group) if (node.group.clip_path) |clip| {
                try self.add(&self.clip_paths, clip);
                if (clip.clip_path) |sub| try self.add(&self.clip_paths, sub);
            };
            try node.subroots(self, collectClips);
            if (node == .group) try collectClips(self, node.group);
        }
    }

    fn collectMasks(self: *Tree, parent: *const Group) Allocator.Error!void {
        for (parent.children.items) |node| {
            if (node == .group) if (node.group.mask) |mask| {
                try self.add(&self.masks, mask);
                if (mask.mask) |sub| try self.add(&self.masks, sub);
            };
            try node.subroots(self, collectMasks);
            if (node == .group) try collectMasks(self, node.group);
        }
    }

    fn collectFilters(self: *Tree, parent: *const Group) Allocator.Error!void {
        for (parent.children.items) |node| {
            if (node == .group) for (node.group.filters) |f| try self.add(&self.filters, f);
            try node.subroots(self, collectFilters);
            if (node == .group) try collectFilters(self, node.group);
        }
    }
};

/// A `viewBox` with its `preserveAspectRatio`.
pub const ViewBox = struct {
    rect: NonZeroRect,
    aspect: svgtypes.AspectRatio,

    pub fn toTransform(self: ViewBox, img_size: Size) Transform {
        const vr = self.rect;
        var sx = img_size.width / vr.width();
        var sy = img_size.height / vr.height();
        if (self.aspect.@"align" != .none) {
            const s = if (self.aspect.slice) (if (sx < sy) sy else sx) else (if (sx > sy) sy else sx);
            sx = s;
            sy = s;
        }
        const pos = alignedPos(
            self.aspect.@"align",
            -vr.x() * sx,
            -vr.y() * sy,
            img_size.width - vr.width() * sx,
            img_size.height - vr.height() * sy,
        );
        return .fromRow(sx, 0, 0, sy, pos[0], pos[1]);
    }
};

pub fn alignedPos(a: svgtypes.Align, x: f32, y: f32, w: f32, h: f32) [2]f32 {
    return switch (a) {
        .none, .x_min_y_min => .{ x, y },
        .x_mid_y_min => .{ x + w / 2, y },
        .x_max_y_min => .{ x + w, y },
        .x_min_y_mid => .{ x, y + h / 2 },
        .x_mid_y_mid => .{ x + w / 2, y + h / 2 },
        .x_max_y_mid => .{ x + w, y + h / 2 },
        .x_min_y_max => .{ x, y + h },
        .x_mid_y_max => .{ x + w / 2, y + h },
        .x_max_y_max => .{ x + w, y + h },
    };
}

/// A box that grows. Unlike `Rect` it can be empty.
pub const BBox = struct {
    left: f32,
    top: f32,
    right: f32,
    bottom: f32,

    const max = std.math.floatMax(f32);
    pub const default: BBox = .{ .left = max, .top = max, .right = -max, .bottom = -max };

    pub fn from(r: Rect) BBox {
        return .{ .left = r.left, .top = r.top, .right = r.right, .bottom = r.bottom };
    }

    pub fn expand(self: BBox, r: Rect) BBox {
        return self.expandBox(.from(r));
    }

    pub fn expandBox(self: BBox, r: BBox) BBox {
        return .{ .left = @min(self.left, r.left), .top = @min(self.top, r.top), .right = @max(self.right, r.right), .bottom = @max(self.bottom, r.bottom) };
    }

    pub fn toRect(self: BBox) ?Rect {
        if (std.meta.eql(self, default)) return null;
        return .fromLtrb(self.left, self.top, self.right, self.bottom);
    }

    pub fn toNonZeroRect(self: BBox) ?NonZeroRect {
        if (std.meta.eql(self, default)) return null;
        return .fromLtrb(self.left, self.top, self.right, self.bottom);
    }
};

// Text.

pub const FontFamily = svgtypes.FontFamily;
pub const FontFeature = svgtypes.FontFeature;

/// In the order of `font-stretch`, narrow to wide.
pub const FontStretch = enum { ultra_condensed, extra_condensed, condensed, semi_condensed, normal, semi_expanded, expanded, extra_expanded, ultra_expanded };

pub const FontVariation = struct {
    tag: [4]u8,
    value: f32,
};

pub const FontStyle = enum { normal, italic, oblique };

/// What a text asks for. Which font it gets is up to the `FontResolver`.
pub const Font = struct {
    families: []const FontFamily,
    style: FontStyle = .normal,
    stretch: FontStretch = .normal,
    weight: u16 = 400,
    variations: []const FontVariation = &.{},

    pub fn eql(a: Font, b: Font) bool {
        if (a.style != b.style or a.stretch != b.stretch or a.weight != b.weight) return false;
        if (a.families.len != b.families.len or a.variations.len != b.variations.len) return false;
        for (a.families, b.families) |x, y| if (!x.eql(y)) return false;
        for (a.variations, b.variations) |x, y| if (!std.mem.eql(u8, &x.tag, &y.tag) or @as(u32, @bitCast(x.value)) != @as(u32, @bitCast(y.value))) return false;
        return true;
    }
};

pub const DominantBaseline = enum { auto, use_script, no_change, reset_size, ideographic, alphabetic, hanging, mathematical, central, middle, text_after_edge, text_before_edge };

pub const AlignmentBaseline = enum { auto, baseline, before_edge, text_before_edge, middle, central, after_edge, text_after_edge, ideographic, alphabetic, hanging, mathematical };

pub const BaselineShift = union(enum) { baseline, subscript, superscript, number: f32 };

pub const LengthAdjust = enum { spacing, spacing_and_glyphs };

pub const FontOpticalSizing = enum { auto, none };

pub const TextDecorationStyle = struct {
    fill: ?Fill,
    stroke: ?Stroke,
    paint_order: PaintOrder,
};

pub const TextDecoration = struct {
    underline: ?TextDecorationStyle = null,
    overline: ?TextDecorationStyle = null,
    line_through: ?TextDecorationStyle = null,
};

/// A stretch of a chunk with one style.
pub const TextSpan = struct {
    /// Byte offsets into the chunk's text.
    start: usize,
    end: usize,
    fill: ?Fill,
    stroke: ?Stroke,
    paint_order: PaintOrder,
    font: Font,
    font_size: f32,
    small_caps: bool,
    apply_kerning: bool,
    font_features: []const FontFeature,
    font_optical_sizing: FontOpticalSizing,
    decoration: TextDecoration,
    dominant_baseline: DominantBaseline,
    alignment_baseline: AlignmentBaseline,
    baseline_shift: []const BaselineShift,
    visible: bool,
    letter_spacing: f32,
    word_spacing: f32,
    text_length: ?f32,
    length_adjust: LengthAdjust,
};

pub const TextAnchor = enum { start, middle, end };

pub const TextPath = struct {
    /// Never empty.
    id: []const u8,
    start_offset: f32,
    path: *const pathlib.Path,
};

pub const TextFlow = union(enum) { linear, path: *TextPath };

/// A piece of text with a position of its own.
pub const TextChunk = struct {
    x: ?f32,
    y: ?f32,
    anchor: TextAnchor,
    /// While parsing, append with the tree's arena.
    spans: std.ArrayList(TextSpan) = .empty,
    text_flow: TextFlow,
    /// UTF-8.
    text: std.ArrayList(u8) = .empty,
};

pub const WritingMode = enum { left_to_right, top_to_bottom };

pub const Text = struct {
    id: []const u8 = "",
    rendering_mode: TextRendering,
    dx: []const f32,
    dy: []const f32,
    rotate: []const f32,
    writing_mode: WritingMode,
    chunks: []const TextChunk,
    abs_transform: Transform,
    /// The boxes and the two below are filled in by laying the text out.
    bounding_box: Rect,
    abs_bounding_box: Rect,
    stroke_bounding_box: Rect,
    abs_stroke_bounding_box: Rect,
    /// The text turned into paths and pictures.
    flattened: Group = .empty,
    layouted: []const text_layout.Span = &.{},
};
