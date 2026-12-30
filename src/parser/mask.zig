//! Port of usvg/src/parser/mask.rs: `mask` elements, their box, their
//! luminance or alpha type, and the mask linked from them.
const std = @import("std");
const Allocator = std.mem.Allocator;
const log = std.log.scoped(.zvg);
const svgtypes = @import("../svgtypes/root.zig");
const tree = @import("../tree.zig");
const svgtree = @import("svgtree/root.zig");
const converter = @import("converter.zig");
const paint_server = @import("paint_server.zig");

const SvgNode = svgtree.SvgNode;
const Length = svgtypes.Length;
const Transform = tree.Transform;
const Units = tree.Units;
const NonZeroRect = tree.NonZeroRect;

/// Converts the `mask` element `node`. `mode` is the `mask-mode` of the
/// element that links it, if that says more than `mask-type`. Null when the
/// mask is invalid: not a `mask`, no children, or a linked mask that is invalid.
pub fn convert(
    node: SvgNode,
    state: *const converter.State,
    object_bbox: converter.ObjectBBox,
    mode: ?tree.MaskType,
    cache: *converter.Cache,
) Allocator.Error!?*tree.Mask {
    // A `mask` attribute must reference a `mask` element.
    if (node.tagName() != .mask) return null;

    const units = node.attribute(Units, .mask_units) orelse .object_bounding_box;

    const content_units = node.attribute(Units, .mask_content_units) orelse .user_space_on_use;

    const mask_type: tree.MaskType = if (node.attribute([]const u8, .mask_type)) |value|
        (if (std.mem.eql(u8, value, "alpha")) .alpha else .luminance)
    else
        .luminance;
    const kind = mode orelse mask_type;

    // Check if this element was already converted.
    //
    // Only `userSpaceOnUse` masks can be shared,
    // because `objectBoundingBox` one will be converted into user one
    // and will become node-specific.
    const cacheable = kind == mask_type and units == .user_space_on_use and content_units == .user_space_on_use;
    if (cacheable) {
        if (cache.masks.get(node.elementId())) |mask| return mask;
    }

    var rect = NonZeroRect.fromXywh(
        converter.convertLength(node, .x, units, state, Length.init(-10.0, .percent)),
        converter.convertLength(node, .y, units, state, Length.init(-10.0, .percent)),
        converter.convertLength(node, .width, units, state, Length.init(120.0, .percent)),
        converter.convertLength(node, .height, units, state, Length.init(120.0, .percent)),
    ) orelse {
        log.warn("Mask '{s}' has an invalid size. Skipped.", .{node.elementId()});
        return null;
    };

    var mask_all = false;
    if (units == .object_bounding_box) {
        if (object_bbox.get()) |bbox| {
            rect = rect.transform(Transform.fromBbox(bbox)) orelse return null;
        } else {
            // When mask units are `objectBoundingBox` and bbox is zero-sized - the whole
            // element should be masked.
            // Technically an UB, but this is what Chrome and Firefox do.
            mask_all = true;
        }
    }

    var id = node.elementId();
    if (id.len == 0) return null;
    // Generate ID only when we're parsing `objectBoundingBox` mask for the second time,
    // or when `mask-mode` changes the type, so the variant isn't cached as the mask itself.
    if (kind != mask_type or (!cacheable and cache.masks.contains(id))) id = try cache.genMaskId();
    const id_copy = id;

    if (mask_all) {
        const mask = try cache.arena.create(tree.Mask);
        mask.* = .{
            .id = id,
            .rect = rect,
            .kind = .luminance,
            .color_interpolation = .srgb,
            .mask = null,
            .root = .empty,
        };
        try cache.masks.put(cache.arena, id_copy, mask);
        return mask;
    }

    // Resolve linked mask.
    var linked: ?*tree.Mask = null;
    if (node.attribute(SvgNode, .mask)) |link| {
        linked = (try convert(link, state, object_bbox, maskMode(node), cache)) orelse return null;
    }

    var mask: tree.Mask = .{
        .id = id,
        .rect = rect,
        .kind = kind,
        .color_interpolation = paint_server.convertColorInterpolation(node),
        .mask = linked,
        .root = .empty,
    };

    // To emulate content `objectBoundingBox` units we have to put
    // mask children into a group with a transform.
    var subroot: ?tree.Group = null;
    if (content_units == .object_bounding_box) {
        const bbox = object_bbox.get() orelse {
            log.warn("Masking of zero-sized shapes is not allowed.", .{});
            return null;
        };

        var g: tree.Group = .empty;
        g.transform = Transform.fromBbox(bbox);
        // Make sure to set `abs_transform`, because it must propagate to all children.
        g.abs_transform = g.transform;

        subroot = g;
    }

    // Prefer `subroot` to `mask.root`.
    if (subroot) |*sub| {
        try converter.convertChildren(node, state, cache, sub);

        // A mask without children at this point is invalid.
        // Only masks with zero bbox and `objectBoundingBox` can be empty.
        if (!sub.hasChildren()) return null;
    } else {
        try converter.convertChildren(node, state, cache, &mask.root);

        // A mask without children at this point is invalid.
        if (!mask.root.hasChildren()) return null;
    }

    if (subroot) |sub| try converter.appendGroup(cache.arena, &mask.root, sub);

    try paint_server.updatePaintServers(&mask.root, Transform.identity, null, null, cache);

    const boxed = try cache.arena.create(tree.Mask);
    boxed.* = mask;
    try cache.masks.put(cache.arena, id_copy, boxed);
    return boxed;
}

/// The `mask-mode` of `node`: its first value, where `match-source` (or no
/// mode) gives null, and any unknown value in the list makes the whole thing
/// null.
pub fn maskMode(node: SvgNode) ?tree.MaskType {
    const value = node.attribute([]const u8, .mask_mode) orelse return null;

    var first: ?tree.MaskType = null;
    var index: usize = 0;
    var modes = std.mem.splitScalar(u8, value, ',');
    while (modes.next()) |raw| : (index += 1) {
        const mode = std.mem.trim(u8, raw, " \t\n\x0B\x0C\r");
        const parsed: ?tree.MaskType = if (std.mem.eql(u8, mode, "alpha"))
            .alpha
        else if (std.mem.eql(u8, mode, "luminance"))
            .luminance
        else if (std.mem.eql(u8, mode, "match-source"))
            null
        else
            return null;

        if (index == 0) first = parsed;
    }
    return first;
}
