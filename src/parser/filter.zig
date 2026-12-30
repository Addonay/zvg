//! Port of usvg/src/parser/filter.rs: the `filter` element and the filter
//! functions of the `filter` property, with their primitives, turned into the
//! filter graphs of `filter/types.zig`.
//!
//! A `null` result is the Rust `Err(())`: the element is invalid and nothing is
//! drawn for it. Allocation failures are `Allocator.Error`.
const std = @import("std");
const Allocator = std.mem.Allocator;
const svgtypes = @import("../svgtypes/root.zig");
const svgtree = @import("svgtree/root.zig");
const converter = @import("converter.zig");
const paint_server = @import("paint_server.zig");
const units_mod = @import("units.zig");
const image_mod = @import("image.zig");
const tree = @import("../tree.zig");
const pathlib = @import("../path/root.zig");
const types = @import("../filter/types.zig");

const log = std.log.scoped(.zvg);

const SvgNode = svgtree.SvgNode;
const AId = svgtree.AId;
const EId = svgtree.EId;
const Units = tree.Units;
const NonZeroRect = pathlib.NonZeroRect;
const Transform = pathlib.Transform;
const Size = pathlib.Size;
const Length = svgtypes.Length;
const Input = types.Input;
const Node = types.Node;
const Primitive = types.Primitive;

/// The `results` of the primitives so far: the `result` attribute of each, if it has one.
const Results = []const ?[]const u8;

/// Converts the `filter` property of `node`. Filter functions become filters with a region of
/// their own; a `url()` names a `filter` element.
pub fn convert(
    node: SvgNode,
    state: *const converter.State,
    object_bbox: ?NonZeroRect,
    cache: *converter.Cache,
) Allocator.Error!?[]const *types.Filter {
    const functions = node.attribute([]const svgtypes.FilterValue, .filter) orelse return &.{};

    var has_invalid_filters = false;
    var filters: std.ArrayList(*types.Filter) = .empty;

    for (functions) |func| {
        const function: types.FilterFunction = switch (func) {
            .blur => |std_dev| .{ .blur = units_mod.convertUserLength(std_dev, node, .dx, state) },
            .drop_shadow => |s| .{ .drop_shadow = .{
                .dx = units_mod.convertUserLength(s.dx, node, .dx, state),
                .dy = units_mod.convertUserLength(s.dy, node, .dy, state),
                .std_dev = units_mod.convertUserLength(s.std_dev, node, .dx, state),
                .color = convertColor(s.color orelse node.currentColor()),
            } },
            .brightness => |amount| .{ .brightness = @floatCast(amount) },
            .contrast => |amount| .{ .contrast = @floatCast(amount) },
            .grayscale => |amount| .{ .grayscale = @floatCast(amount) },
            .hue_rotate => |angle| .{ .hue_rotate = @floatCast(angle.toDegrees()) },
            .invert => |amount| .{ .invert = @floatCast(amount) },
            .opacity => |amount| .{ .opacity = @floatCast(amount) },
            .sepia => |amount| .{ .sepia = @floatCast(amount) },
            .saturate => |amount| .{ .saturate = @floatCast(amount) },
            .url => |url| {
                const link = node.document().elementById(url) orelse return &.{};
                if (link.tagName() != .filter) return &.{};
                if (try convertUrl(link, state, cache, object_bbox)) |filter| {
                    try filters.append(cache.arena, filter);
                } else {
                    has_invalid_filters = true;
                }

                continue;
            },
        };

        // Filter functions, unlike `filter` elements, do not have a filter region.
        // Instead of the one `from_functions` derives from the content, we currently use a fairly
        // large one. This is far from ideal, but good for now.
        // TODO: Should be fixed eventually.
        const base: NonZeroRect = switch (function) {
            .drop_shadow, .blur => NonZeroRect.fromXywh(-0.5, -0.5, 2.0, 2.0).?,
            else => NonZeroRect.fromXywh(-0.1, -0.1, 1.2, 1.2).?,
        };
        const region_nz = if (object_bbox) |bbox| base.transform(Transform.fromBbox(bbox)) else null;
        const region_rect = region_nz orelse {
            log.warn("Filter '{s}' has an invalid region. Skipped.", .{node.elementId()});
            continue;
        };
        const region = convertRect(region_rect);

        var built = try types.Filter.fromFunctions(cache.arena, &.{function}, region);
        built.region = region;
        built.id = try cache.genFilterId();

        const ptr = try cache.arena.create(types.Filter);
        ptr.* = built;
        try filters.append(cache.arena, ptr);
    }

    if (filters.items.len == 0 and has_invalid_filters) return null;

    return try filters.toOwnedSlice(cache.arena);
}

fn convertUrl(
    node: SvgNode,
    state: *const converter.State,
    cache: *converter.Cache,
    object_bbox: ?NonZeroRect,
) Allocator.Error!?*types.Filter {
    const units = paint_server.convertUnits(node, .filter_units, .object_bounding_box);
    const primitive_units = paint_server.convertUnits(node, .primitive_units, .user_space_on_use);

    // Check if this element was already converted.
    //
    // Only `userSpaceOnUse` clipPaths can be shared,
    // because `objectBoundingBox` one will be converted into user one
    // and will become node-specific.
    const cacheable = units == .user_space_on_use and primitive_units == .user_space_on_use;
    if (cacheable) {
        if (cache.filters.get(node.elementId())) |filter| return filter;
    }

    const rect_opt = NonZeroRect.fromXywh(
        paint_server.resolveNumber(node, .x, units, state, Length{ .number = -10.0, .unit = .percent }),
        paint_server.resolveNumber(node, .y, units, state, Length{ .number = -10.0, .unit = .percent }),
        paint_server.resolveNumber(node, .width, units, state, Length{ .number = 120.0, .unit = .percent }),
        paint_server.resolveNumber(node, .height, units, state, Length{ .number = 120.0, .unit = .percent }),
    );

    var rect = rect_opt orelse {
        log.warn("Filter '{s}' has an invalid region. Skipped.", .{node.elementId()});
        return null;
    };

    if (units == .object_bounding_box) {
        if (object_bbox) |bbox| {
            rect = rect.transform(Transform.fromBbox(bbox)) orelse return null;
        } else {
            log.warn("Filters on zero-sized shapes are not allowed.", .{});
            return null;
        }
    }

    const node_with_primitives = findFilterWithPrimitives(node) orelse return null;
    const built = try collectChildren(
        node_with_primitives,
        primitive_units,
        state,
        cache,
        object_bbox,
        rect,
    );
    if (built.nodes.len == 0) return null;

    if (node.elementId().len == 0) return null;
    var id: []const u8 = node.elementId();
    // Generate ID only when we're parsing `objectBoundingBox` filter for the second time.
    if (!cacheable and cache.filters.contains(id)) {
        id = try cache.genFilterId();
    }

    var filter = built;
    filter.id = id;
    const ptr = try cache.arena.create(types.Filter);
    ptr.* = filter;

    try cache.filters.put(cache.arena, id, ptr);

    return ptr;
}

fn findFilterWithPrimitives(node: SvgNode) ?SvgNode {
    var links = node.hrefIter();
    while (links.next()) |link| {
        if (link.tagName() != .filter) {
            log.warn("Filter '{s}' cannot reference a non-filter element via 'xlink:href'.", .{node.elementId()});
            return null;
        }

        if (link.hasChildren()) return link;
    }

    return null;
}

fn collectChildren(
    filter_node: SvgNode,
    units: Units,
    state: *const converter.State,
    cache: *converter.Cache,
    object_bbox: ?NonZeroRect,
    filter_region: NonZeroRect,
) Allocator.Error!types.Filter {
    var builder: types.FilterBuilder = .init(convertRect(filter_region));
    var results: std.ArrayList(?[]const u8) = .empty;

    const bbox: ?NonZeroRect = switch (units) {
        // No need to warn. Already checked.
        .object_bounding_box => object_bbox orelse return try builder.finish(cache.arena, ""),
        .user_space_on_use => null,
    };
    const scale: Size = if (bbox) |b| b.size() else Size.fromWh(1.0, 1.0).?;

    var children = filter_node.children();
    while (children.next()) |child| {
        const tag_name = child.tagName() orelse continue;

        const subregion = convertSubregion(child, units, state, bbox);
        var node: Node = switch (tag_name) {
            .fe_drop_shadow => try convertDropShadow(cache.arena, child, scale, results.items),
            .fe_gaussian_blur => try convertGaussianBlur(cache.arena, child, scale, results.items),
            .fe_offset => try convertOffset(cache.arena, child, scale, results.items),
            .fe_blend => try convertBlend(cache.arena, child, results.items),
            .fe_flood => try Node.new(cache.arena, .{ .flood = convertFlood(child) }, &.{}),
            .fe_composite => try convertComposite(cache.arena, child, results.items),
            .fe_merge => try convertMerge(cache.arena, child, results.items),
            .fe_tile => try convertTile(cache.arena, child, results.items),
            .fe_image => try convertImage(cache, child, subregion, filter_region, state),
            .fe_component_transfer => try convertComponentTransfer(cache.arena, child, results.items),
            .fe_color_matrix => try convertColorMatrix(cache.arena, child, results.items),
            .fe_convolve_matrix => try convertConvolveMatrix(cache.arena, child, results.items),
            .fe_morphology => try convertMorphology(cache.arena, child, scale, results.items),
            .fe_displacement_map => try convertDisplacementMap(cache.arena, child, scale, results.items),
            .fe_turbulence => try convertTurbulence(cache.arena, child),
            .fe_diffuse_lighting => (try convertDiffuseLighting(cache.arena, child, results.items)) orelse try transparentBlack(cache.arena, child, results.items),
            .fe_specular_lighting => (try convertSpecularLighting(cache.arena, child, results.items)) orelse try transparentBlack(cache.arena, child, results.items),
            else => {
                log.warn("'{s}' is not a valid filter primitive. Skipped.", .{@tagName(tag_name)});
                continue;
            },
        };

        node.subregion = subregion;
        node.color_interpolation = colorInterpolationOf(child) orelse .default;

        _ = try builder.push(cache.arena, node);
        try results.append(cache.arena, child.attribute([]const u8, .result));
    }

    return builder.finish(cache.arena, "");
}

fn convertRect(rect: NonZeroRect) types.Rect {
    return types.Rect.fromLtrb(rect.left, rect.top, rect.right, rect.bottom);
}

fn convertSubregion(
    fe: SvgNode,
    units: Units,
    state: *const converter.State,
    bbox: ?NonZeroRect,
) types.Subregion {
    var subregion: types.Subregion = .{
        .x = converter.tryConvertLength(fe, .x, units, state),
        .y = converter.tryConvertLength(fe, .y, units, state),
        .width = converter.tryConvertLength(fe, .width, units, state),
        .height = converter.tryConvertLength(fe, .height, units, state),
    };

    if (bbox) |b| {
        if (subregion.x) |x| subregion.x = b.x() + x * b.width();
        if (subregion.y) |y| subregion.y = b.y() + y * b.height();
        if (subregion.width) |width| subregion.width = width * b.width();
        if (subregion.height) |height| subregion.height = height * b.height();
    }

    return subregion;
}

// A malformed filter primitive produces transparent black. Unlike a transparent `feFlood`, a zero
// color matrix keeps the input that the default subregion is derived from.
fn transparentBlack(arena: Allocator, fe: SvgNode, results: Results) Allocator.Error!Node {
    const input = resolveInput(fe, .in, results);
    return Node.new(arena, .{ .color_matrix = .{ .matrix = std.mem.zeroes([20]f32) } }, &.{input});
}

fn resolveInput(node: SvgNode, aid: AId, results: Results) Input {
    // Without `in`, or with an `in` that references an unknown `result`, the input is the result
    // of the previous primitive, or `SourceGraphic` for the first one.
    const previous: Input = if (results.len == 0) .source_graphic else .{ .result = results.len - 1 };

    const value = node.attribute([]const u8, aid) orelse return previous;

    if (std.mem.eql(u8, value, "SourceGraphic")) return .source_graphic;
    if (std.mem.eql(u8, value, "SourceAlpha")) return .source_alpha;
    if (std.mem.eql(u8, value, "BackgroundImage") or
        std.mem.eql(u8, value, "BackgroundAlpha") or
        std.mem.eql(u8, value, "FillPaint") or
        std.mem.eql(u8, value, "StrokePaint"))
    {
        log.warn("{s} filter input isn't supported and not planed.", .{value});
        return .source_graphic;
    }

    // The last result with that name.
    var index = results.len;
    while (index > 0) {
        index -= 1;
        if (results[index]) |result| {
            if (std.mem.eql(u8, result, value)) return .{ .result = index };
        }
    }

    return previous;
}

fn convertBlend(arena: Allocator, fe: SvgNode, results: Results) Allocator.Error!Node {
    const svg_mode = fe.attribute(tree.BlendMode, .mode) orelse .normal;
    const mode: types.BlendMode = switch (svg_mode) {
        .normal, .plus_lighter => .normal,
        .multiply => .multiply,
        .screen => .screen,
        .overlay => .overlay,
        .darken => .darken,
        .lighten => .lighten,
        .color_dodge => .color_dodge,
        .color_burn => .color_burn,
        .hard_light => .hard_light,
        .soft_light => .soft_light,
        .difference => .difference,
        .exclusion => .exclusion,
        .hue => .hue,
        .saturation => .saturation,
        .color => .color,
        .luminosity => .luminosity,
    };
    const input1 = resolveInput(fe, .in, results);
    const input2 = resolveInput(fe, .in2, results);
    const blend: types.Blend = .{ .mode = mode, .no_composite = false };
    return Node.new(arena, .{ .blend = blend }, &.{ input1, input2 });
}

fn convertColorMatrix(arena: Allocator, fe: SvgNode, results: Results) Allocator.Error!Node {
    const matrix = convertColorMatrixKind(fe) orelse types.ColorMatrix.default;
    const input = resolveInput(fe, .in, results);
    return Node.new(arena, .{ .color_matrix = matrix }, &.{input});
}

fn convertColorMatrixKind(fe: SvgNode) ?types.ColorMatrix {
    if (fe.attribute([]const u8, .type)) |kind| {
        if (std.mem.eql(u8, kind, "saturate")) {
            const list = fe.attribute([]const f32, .values) orelse return null;
            return .{ .saturate = if (list.len != 0) list[0] else 1.0 };
        }
        if (std.mem.eql(u8, kind, "hueRotate")) {
            const list = fe.attribute([]const f32, .values) orelse return null;
            return .{ .hue_rotate = if (list.len != 0) list[0] else 0.0 };
        }
        if (std.mem.eql(u8, kind, "luminanceToAlpha")) {
            return .luminance_to_alpha;
        }
    }

    // Fallback to `matrix`.
    if (fe.attribute([]const f32, .values)) |list| {
        if (list.len == 20) return .{ .matrix = list[0..20].* };
    }

    return null;
}

fn convertComponentTransfer(arena: Allocator, fe: SvgNode, results: Results) Allocator.Error!Node {
    var transfer: types.ComponentTransfer = .{};

    var children = fe.children();
    while (children.next()) |child| {
        if (!child.isElement()) continue;
        if (convertTransferFunction(child)) |func| {
            switch (child.tagName().?) {
                .fe_func_r => transfer.red = func,
                .fe_func_g => transfer.green = func,
                .fe_func_b => transfer.blue = func,
                .fe_func_a => transfer.alpha = func,
                else => {},
            }
        }
    }

    const input = resolveInput(fe, .in, results);
    return Node.new(arena, .{ .component_transfer = transfer }, &.{input});
}

fn convertTransferFunction(node: SvgNode) ?types.TransferFunction {
    const kind = node.attribute([]const u8, .type) orelse return null;

    if (std.mem.eql(u8, kind, "identity")) return .identity;
    if (std.mem.eql(u8, kind, "table")) {
        const values = node.attribute([]const f32, .table_values) orelse &.{};
        return .{ .table = values };
    }
    if (std.mem.eql(u8, kind, "discrete")) {
        const values = node.attribute([]const f32, .table_values) orelse &.{};
        return .{ .discrete = values };
    }
    if (std.mem.eql(u8, kind, "linear")) {
        return .{ .linear = .{
            .slope = node.attribute(f32, .slope) orelse 1.0,
            .intercept = node.attribute(f32, .intercept) orelse 0.0,
        } };
    }
    if (std.mem.eql(u8, kind, "gamma")) {
        return .{ .gamma = .{
            .amplitude = node.attribute(f32, .amplitude) orelse 1.0,
            .exponent = node.attribute(f32, .exponent) orelse 1.0,
            .offset = node.attribute(f32, .offset) orelse 0.0,
        } };
    }

    return null;
}

fn convertComposite(arena: Allocator, fe: SvgNode, results: Results) Allocator.Error!Node {
    const operator_name = fe.attribute([]const u8, .operator) orelse "over";
    const operator: types.CompositeOperator = if (std.mem.eql(u8, operator_name, "in"))
        .in
    else if (std.mem.eql(u8, operator_name, "out"))
        .out
    else if (std.mem.eql(u8, operator_name, "atop"))
        .atop
    else if (std.mem.eql(u8, operator_name, "xor"))
        .xor
    else if (std.mem.eql(u8, operator_name, "lighter"))
        .lighter
    else if (std.mem.eql(u8, operator_name, "arithmetic"))
        .{ .arithmetic = .{
            .k1 = fe.attribute(f32, .k1) orelse 0.0,
            .k2 = fe.attribute(f32, .k2) orelse 0.0,
            .k3 = fe.attribute(f32, .k3) orelse 0.0,
            .k4 = fe.attribute(f32, .k4) orelse 0.0,
        } }
    else
        .over;

    const input1 = resolveInput(fe, .in, results);
    const input2 = resolveInput(fe, .in2, results);
    return Node.new(arena, .{ .composite = .{ .operator = operator } }, &.{ input1, input2 });
}

fn convertConvolveMatrix(arena: Allocator, fe: SvgNode, results: Results) Allocator.Error!Node {
    const order: [2]u32 = if (convertNumberOptionalNumber(fe, .order)) |xy|
        if (xy[0] >= 1.0 and xy[1] >= 1.0)
            .{ std.math.lossyCast(u32, xy[0]), std.math.lossyCast(u32, xy[1]) }
        else
            .{ 3, 3 }
    else
        .{ 3, 3 };

    const edge_name = fe.attribute([]const u8, .edge_mode) orelse "duplicate";
    const edge_mode: types.EdgeMode = if (std.mem.eql(u8, edge_name, "none"))
        .none
    else if (std.mem.eql(u8, edge_name, "wrap"))
        .wrap
    else if (std.mem.eql(u8, edge_name, "mirror"))
        .mirror
    else
        .duplicate;

    const preserve_alpha = if (fe.attribute([]const u8, .preserve_alpha)) |value|
        std.mem.eql(u8, value, "true")
    else
        false;

    const convolve: types.ConvolveMatrix = .{
        .order_x = order[0],
        .order_y = order[1],
        .kernel = fe.attribute([]const f32, .kernel_matrix) orelse &.{},
        .divisor = fe.attribute(f32, .divisor),
        .bias = fe.attribute(f32, .bias) orelse 0.0,
        .target_x = if (fe.attribute(f32, .target_x)) |target| std.math.lossyCast(i32, target) else null,
        .target_y = if (fe.attribute(f32, .target_y)) |target| std.math.lossyCast(i32, target) else null,
        .edge_mode = edge_mode,
        .kernel_unit_length = null,
        .preserve_alpha = preserve_alpha,
    };
    const input = resolveInput(fe, .in, results);
    return Node.new(arena, .{ .convolve_matrix = convolve }, &.{input});
}

fn convertDisplacementMap(arena: Allocator, fe: SvgNode, scale_size: Size, results: Results) Allocator.Error!Node {
    // TODO: should probably split scale to scale_x and scale_y
    //       to handle `primitiveUnits=objectBoundingBox` with a non-square bbox.
    const scale = (scale_size.width + scale_size.height) / 2.0;

    const map: types.DisplacementMap = .{
        .scale = (fe.attribute(f32, .scale) orelse 0.0) * scale,
        .x_channel = parseChannel(fe, .x_channel_selector),
        .y_channel = parseChannel(fe, .y_channel_selector),
    };
    const input1 = resolveInput(fe, .in, results);
    const input2 = resolveInput(fe, .in2, results);
    return Node.new(arena, .{ .displacement_map = map }, &.{ input1, input2 });
}

fn parseChannel(fe: SvgNode, aid: AId) types.ColorChannel {
    const value = fe.attribute([]const u8, aid) orelse "A";
    if (std.mem.eql(u8, value, "R")) return .r;
    if (std.mem.eql(u8, value, "G")) return .g;
    if (std.mem.eql(u8, value, "B")) return .b;
    return .a;
}

fn convertDropShadow(arena: Allocator, fe: SvgNode, scale: Size, results: Results) Allocator.Error!Node {
    const std_dev = convertStdDevAttr(fe, scale, 2.0);
    const flood = convertFlood(fe);
    const shadow: types.DropShadow = .{
        .dx = (fe.attribute(f32, .dx) orelse 2.0) * scale.width,
        .dy = (fe.attribute(f32, .dy) orelse 2.0) * scale.height,
        .std_dev_x = std_dev[0],
        .std_dev_y = std_dev[1],
        .color = flood.color,
        .opacity = flood.opacity,
    };
    const input = resolveInput(fe, .in, results);
    return Node.new(arena, .{ .drop_shadow = shadow }, &.{input});
}

fn convertFlood(fe: SvgNode) types.Flood {
    const color = fe.attribute(svgtypes.Color, .flood_color) orelse svgtypes.Color.black;
    const opacity = fe.attributeOpacity(.flood_opacity) orelse 1.0;

    return .{
        .color = convertColor(color),
        .opacity = opacity,
    };
}

fn convertGaussianBlur(arena: Allocator, fe: SvgNode, scale: Size, results: Results) Allocator.Error!Node {
    const std_dev = convertStdDevAttr(fe, scale, 0.0);
    const blur: types.GaussianBlur = .{
        .std_dev_x = std_dev[0],
        .std_dev_y = std_dev[1],
        .edge_mode = .none,
    };
    const input = resolveInput(fe, .in, results);
    return Node.new(arena, .{ .gaussian_blur = blur }, &.{input});
}

fn convertStdDevAttr(fe: SvgNode, scale: Size, default: f32) [2]f32 {
    const xy = convertNumberOptionalNumber(fe, .std_deviation) orelse .{ default, default };
    return .{ xy[0] * scale.width, xy[1] * scale.height };
}

fn convertNumberOptionalNumber(fe: SvgNode, aid: AId) ?[2]f32 {
    const list = fe.attribute([]const f32, aid) orelse return null;
    return switch (list.len) {
        1 => .{ list[0], list[0] },
        2 => .{ list[0], list[1] },
        else => null,
    };
}

fn convertImage(
    cache: *converter.Cache,
    fe: SvgNode,
    subregion: types.Subregion,
    filter_region: NonZeroRect,
    state: *const converter.State,
) Allocator.Error!Node {
    const arena = cache.arena;
    if (try convertImageInner(cache, fe, subregion, filter_region, state)) |root| {
        const ptr = try arena.create(tree.Group);
        ptr.* = root;
        return Node.new(arena, .{ .image = ptr }, &.{});
    }

    const flood: types.Flood = .{ .color = types.Color.transparent };
    return Node.new(arena, .{ .flood = flood }, &.{});
}

fn convertImageInner(
    cache: *converter.Cache,
    fe: SvgNode,
    subregion: types.Subregion,
    filter_region: NonZeroRect,
    state: *const converter.State,
) Allocator.Error!?tree.Group {
    const rendering_mode = fe.findAttribute(tree.ImageRendering, .image_rendering) orelse state.opt.image_rendering;

    if (fe.attribute(SvgNode, .href)) |node| {
        var linked_state = state.*;
        linked_state.fe_image_link = true;
        var root: tree.Group = .empty;
        try converter.convertElement(node, &linked_state, cache, &root);
        if (!root.hasChildren()) return null;

        try paint_server.updatePaintServers(&root, .identity, null, null, cache);
        // Transfer node id from group's child to the group itself if needed.
        if (root.children.items.len != 0) switch (root.children.items[0]) {
            .group => |g| {
                if (g.children.items.len != 0) {
                    const child2 = &g.children.items[0];
                    g.id = child2.id();
                    switch (child2.*) {
                        .group => |g2| g2.id = "",
                        .path => |path| path.id = "",
                        .image => |image| image.id = "",
                        .text => |text| text.id = "",
                    }
                }
            },
            else => {},
        };

        return root;
    }

    const href = fe.attribute([]const u8, .href) orelse {
        log.warn("The 'feImage' element lacks the 'xlink:href' attribute. Skipped.", .{});
        return null;
    };
    const img_data = (try image_mod.getHrefData(cache.arena, href, state.opt)) orelse return null;
    const actual_size = image_mod.actualSize(img_data) orelse return null;

    const aspect: svgtypes.AspectRatio = fe.attribute(svgtypes.AspectRatio, .preserve_aspect_ratio) orelse svgtypes.AspectRatio.default;
    // The default subregion of `feImage`, which has no inputs, is the filter region.
    const size = Size.fromWh(
        subregion.width orelse filter_region.width(),
        subregion.height orelse filter_region.height(),
    ) orelse return null;

    var root: tree.Group = .empty;
    _ = try image_mod.convertInner(
        img_data,
        try cache.genImageId(),
        true,
        rendering_mode,
        aspect,
        actual_size,
        // A valid size makes a valid rect at the origin.
        size.toNonZeroRect(0.0, 0.0).?,
        cache,
        &root,
    );

    return root;
}

fn convertDiffuseLighting(arena: Allocator, fe: SvgNode, results: Results) Allocator.Error!?Node {
    const light_source = convertLightSource(fe) orelse return null;
    const lighting: types.DiffuseLighting = .{
        .surface_scale = fe.attribute(f32, .surface_scale) orelse 1.0,
        .diffuse_constant = fe.attribute(f32, .diffuse_constant) orelse 1.0,
        .kernel_unit_length = null,
        .lighting_color = convertLightingColor(fe),
        .light_source = light_source,
    };
    const input = resolveInput(fe, .in, results);
    return try Node.new(arena, .{ .diffuse_lighting = lighting }, &.{input});
}

fn convertSpecularLighting(arena: Allocator, fe: SvgNode, results: Results) Allocator.Error!?Node {
    const light_source = convertLightSource(fe) orelse return null;

    const lighting: types.SpecularLighting = .{
        .surface_scale = fe.attribute(f32, .surface_scale) orelse 1.0,
        .specular_constant = fe.attribute(f32, .specular_constant) orelse 1.0,
        .specular_exponent = fe.attribute(f32, .specular_exponent) orelse 1.0,
        .kernel_unit_length = null,
        .lighting_color = convertLightingColor(fe),
        .light_source = light_source,
    };
    const input = resolveInput(fe, .in, results);
    return try Node.new(arena, .{ .specular_lighting = lighting }, &.{input});
}

fn convertLightingColor(node: SvgNode) types.Color {
    return convertColor(node.attribute(svgtypes.Color, .lighting_color) orelse svgtypes.Color.white);
}

fn convertColor(color: svgtypes.Color) types.Color {
    const r: f32 = @as(f32, @floatFromInt(color.red)) / 255.0;
    const g: f32 = @as(f32, @floatFromInt(color.green)) / 255.0;
    const b: f32 = @as(f32, @floatFromInt(color.blue)) / 255.0;
    const a: f32 = @as(f32, @floatFromInt(color.alpha)) / 255.0;
    return types.Color.init(r, g, b, a);
}

fn convertLightSource(parent: SvgNode) ?types.LightSource {
    var children = parent.children();
    const child = while (children.next()) |n| {
        const tag = n.tagName() orelse continue;
        if (tag == .fe_distant_light or tag == .fe_point_light or tag == .fe_spot_light) break n;
    } else return null;

    return switch (child.tagName().?) {
        .fe_distant_light => .{ .distant = .{
            .azimuth = child.attribute(f32, .azimuth) orelse 0.0,
            .elevation = child.attribute(f32, .elevation) orelse 0.0,
        } },
        .fe_point_light => .{ .point = .{
            .x = child.attribute(f32, .x) orelse 0.0,
            .y = child.attribute(f32, .y) orelse 0.0,
            .z = child.attribute(f32, .z) orelse 0.0,
        } },
        .fe_spot_light => .{ .spot = .{
            .x = child.attribute(f32, .x) orelse 0.0,
            .y = child.attribute(f32, .y) orelse 0.0,
            .z = child.attribute(f32, .z) orelse 0.0,
            .points_at_x = child.attribute(f32, .points_at_x) orelse 0.0,
            .points_at_y = child.attribute(f32, .points_at_y) orelse 0.0,
            .points_at_z = child.attribute(f32, .points_at_z) orelse 0.0,
            .specular_exponent = child.attribute(f32, .specular_exponent) orelse 1.0,
            .limiting_cone_angle = child.attribute(f32, .limiting_cone_angle),
        } },
        else => null,
    };
}

fn convertMerge(arena: Allocator, fe: SvgNode, results: Results) Allocator.Error!Node {
    var inputs: std.ArrayList(Input) = .empty;
    var children = fe.children();
    while (children.next()) |child| {
        try inputs.append(arena, resolveInput(child, .in, results));
    }
    return Node.new(arena, .{ .merge = .{} }, inputs.items);
}

fn convertMorphology(arena: Allocator, fe: SvgNode, scale: Size, results: Results) Allocator.Error!Node {
    const operator: types.MorphologyOperator = if (std.mem.eql(u8, fe.attribute([]const u8, .operator) orelse "erode", "dilate"))
        .dilate
    else
        .erode;

    const radius = convertNumberOptionalNumber(fe, .radius) orelse .{ 0.0, 0.0 };

    const morphology: types.Morphology = .{
        .operator = operator,
        .radius_x = radius[0] * scale.width,
        .radius_y = radius[1] * scale.height,
    };
    const input = resolveInput(fe, .in, results);
    return Node.new(arena, .{ .morphology = morphology }, &.{input});
}

fn convertOffset(arena: Allocator, fe: SvgNode, scale: Size, results: Results) Allocator.Error!Node {
    const offset: types.Offset = .{
        .dx = (fe.attribute(f32, .dx) orelse 0.0) * scale.width,
        .dy = (fe.attribute(f32, .dy) orelse 0.0) * scale.height,
    };
    const input = resolveInput(fe, .in, results);
    return Node.new(arena, .{ .offset = offset }, &.{input});
}

fn convertTile(arena: Allocator, fe: SvgNode, results: Results) Allocator.Error!Node {
    const input = resolveInput(fe, .in, results);
    return Node.new(arena, .{ .tile = .{} }, &.{input});
}

fn convertTurbulence(arena: Allocator, fe: SvgNode) Allocator.Error!Node {
    const kind: types.TurbulenceType = if (std.mem.eql(u8, fe.attribute([]const u8, .type) orelse "turbulence", "fractalNoise"))
        .fractal_noise
    else
        .turbulence;

    const base_frequency = convertNumberOptionalNumber(fe, .base_frequency) orelse .{ 0.0, 0.0 };

    const turbulence: types.Turbulence = .{
        .base_frequency_x = base_frequency[0],
        .base_frequency_y = base_frequency[1],
        .num_octaves = std.math.lossyCast(i32, @round(fe.attribute(f32, .num_octaves) orelse 1.0)),
        .seed = fe.attribute(f32, .seed) orelse 0.0,
        .stitch_tiles = if (fe.attribute([]const u8, .stitch_tiles)) |value| std.mem.eql(u8, value, "stitch") else false,
        .kind = kind,
    };
    return Node.new(arena, .{ .turbulence = turbulence }, &.{});
}

/// The `color-interpolation-filters` of the nearest element that sets it. An unknown value is
/// the same as not setting it.
fn colorInterpolationOf(node: SvgNode) ?types.ColorInterpolation {
    const value = node.findAttribute([]const u8, .color_interpolation_filters) orelse return null;
    if (std.mem.eql(u8, value, "sRGB")) return .srgb;
    if (std.mem.eql(u8, value, "linearRGB")) return .linear_rgb;
    return null;
}
