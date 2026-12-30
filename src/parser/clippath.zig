//! Port of usvg/src/parser/clippath.rs: `clipPath` elements, with their
//! transform, a linked clip path and the children they clip with.
const std = @import("std");
const Allocator = std.mem.Allocator;
const log = std.log.scoped(.zvg);
const svgtypes = @import("../svgtypes/root.zig");
const tree = @import("../tree.zig");
const svgtree = @import("svgtree/root.zig");
const converter = @import("converter.zig");

const SvgNode = svgtree.SvgNode;
const Transform = tree.Transform;

/// Converts the `clipPath` element `node`. Null when it is invalid: no
/// children, an invalid transform, or a box that is needed and is empty.
pub fn convert(node: SvgNode, state: *const converter.State, object_bbox: converter.ObjectBBox, cache: *converter.Cache) Allocator.Error!?*tree.ClipPath {
    // The whole clip path should be ignored when a transform is invalid.
    var transform = resolveClipPathTransform(node, state) orelse return null;

    const units = node.attribute(tree.Units, .clip_path_units) orelse .user_space_on_use;

    // Check if this element was already converted.
    //
    // Only `userSpaceOnUse` clipPaths can be shared,
    // because `objectBoundingBox` one will be converted into user one
    // and will become node-specific.
    const cacheable = units == .user_space_on_use;
    if (cacheable) {
        if (cache.clip_paths.get(node.elementId())) |clip| return clip;
    }

    if (units == .object_bounding_box) {
        const bbox = object_bbox.get() orelse {
            log.warn("Clipping of zero-sized shapes is not allowed.", .{});
            return null;
        };

        transform = transform.preConcat(Transform.fromBbox(bbox));
    }

    // Resolve linked clip path.
    var clip_path: ?*tree.ClipPath = null;
    if (node.attribute(SvgNode, .clip_path)) |link| {
        if (link.tagName() == .clip_path) {
            clip_path = (try convert(link, state, object_bbox, cache)) orelse return null;
        }
    }

    var id = node.elementId();
    if (id.len == 0) return null;
    // Generate ID only when we're parsing `objectBoundingBox` clip for the second time.
    if (!cacheable and cache.clip_paths.contains(id)) id = try cache.genClipPathId();
    const id_copy = id;

    var clip: tree.ClipPath = .{
        .id = id,
        .transform = transform,
        .clip_path = clip_path,
        .root = .empty,
    };

    var clip_state = state.*;
    clip_state.parent_clip_path = node;
    try converter.convertClipPathElements(node, &clip_state, cache, &clip.root);

    if (clip.root.hasChildren()) {
        const boxed = try cache.arena.create(tree.ClipPath);
        boxed.* = clip;
        try cache.clip_paths.put(cache.arena, id_copy, boxed);
        return boxed;
    }

    // A clip path without children is invalid.
    return null;
}

fn resolveClipPathTransform(node: SvgNode, state: *const converter.State) ?Transform {
    // Do not use Node::attribute::<Transform>, because it will always
    // return a valid transform.
    const value = node.attribute([]const u8, .transform) orelse return Transform.identity;

    const ts = svgtypes.Transform.fromStr(value) catch {
        log.warn("Failed to parse transform value: '{s}'.", .{value});
        return null;
    };

    const transform = Transform.fromRow(
        @floatCast(ts.a),
        @floatCast(ts.b),
        @floatCast(ts.c),
        @floatCast(ts.d),
        @floatCast(ts.e),
        @floatCast(ts.f),
    );

    if (transform.isValid()) {
        return converter.resolveTransform(node, .transform, state);
    }
    return null;
}
