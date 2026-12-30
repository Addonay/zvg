//! Port of usvg/src/parser/units.rs: lengths to user units, and font sizes.
const std = @import("std");
const Allocator = std.mem.Allocator;
const svgtypes = @import("../svgtypes/root.zig");
const tree = @import("../tree.zig");
const svgtree = @import("svgtree/root.zig");
const converter = @import("converter.zig");

const AId = svgtree.AId;
const SvgNode = svgtree.SvgNode;
const Length = svgtypes.Length;
const Unit = svgtypes.LengthUnit;

const log = std.log.scoped(.zvg);

/// Converts `length` of `aid` on `node` to user units. `object_units` says
/// what a percentage is relative to when it is a paint server.
pub fn convertLength(length: Length, node: SvgNode, aid: AId, object_units: tree.Units, state: *const converter.State) f32 {
    const dpi = state.opt.dpi;
    const n: f32 = @floatCast(length.number);
    switch (length.unit) {
        .none, .px => return n,
        .em => return n * resolveFontSize(node, state),
        .ex => return n * resolveFontSize(node, state) / 2.0,
        .in => return n * dpi,
        .cm => return n * dpi / 2.54,
        .mm => return n * dpi / 25.4,
        .pt => return n * dpi / 72.0,
        .pc => return n * dpi / 6.0,
        .percent => {
            if (object_units == .object_bounding_box) return n / 100.0;

            const view_box = state.view_box;
            switch (aid) {
                .cx, .dx, .fx, .marker_width, .ref_x, .rx, .width, .x, .x1, .x2 => return convertPercent(length, view_box.width()),
                .cy, .dy, .fy, .height, .marker_height, .ref_y, .ry, .y, .y1, .y2 => return convertPercent(length, view_box.height()),
                else => {
                    var vb_len = view_box.width() * view_box.width() + view_box.height() * view_box.height();
                    vb_len = @sqrt(vb_len / 2.0);
                    return convertPercent(length, vb_len);
                },
            }
        },
    }
}

/// `convertLength` with user space units.
pub fn convertUserLength(length: Length, node: SvgNode, aid: AId, state: *const converter.State) f32 {
    return convertLength(length, node, aid, .user_space_on_use, state);
}

/// The list of lengths in `aid`, in user units. Null when the attribute is
/// missing or one of its items does not parse.
pub fn convertList(arena: Allocator, node: SvgNode, aid: AId, state: *const converter.State) Allocator.Error!?[]const f32 {
    const text = node.attribute([]const u8, aid) orelse return null;
    var list: std.ArrayList(f32) = .empty;
    var parser = svgtypes.LengthListParser.init(text);
    while (true) {
        const length = (parser.next() catch return null) orelse break;
        try list.append(arena, convertUserLength(length, node, aid, state));
    }
    return try list.toOwnedSlice(arena);
}

fn convertPercent(length: Length, base: f32) f32 {
    return base * @as(f32, @floatCast(length.number)) / 100.0;
}

/// The font size that `node` gets, from its own `font-size` and its ancestors'.
pub fn resolveFontSize(node: SvgNode, state: *const converter.State) f32 {
    // The ancestors are walked from the root down, as in `usvg`. The root
    // document node is not an element and so has no parent element here.
    var font_size = if (node.parentElement()) |parent| resolveFontSize(parent, state) else state.opt.font_size;
    if (node.tryAttribute(Length, .font_size)) |length| {
        const dpi = state.opt.dpi;
        const n: f32 = @floatCast(length.number);
        font_size = switch (length.unit) {
            .none, .px => n,
            .em => n * font_size,
            .ex => n * font_size / 2.0,
            .in => n * dpi,
            .cm => n * dpi / 2.54,
            .mm => n * dpi / 25.4,
            .pt => n * dpi / 72.0,
            .pc => n * dpi / 6.0,
            // Relative to the font size of the parent.
            .percent => @as(f32, @floatCast(length.number)) * font_size * 0.01,
        };
    } else if (node.attribute([]const u8, .font_size)) |name| {
        font_size = convertNamedFontSize(name, font_size, state.opt.font_size);
    }
    return font_size;
}

/// Resolves the keywords of `font-size`.
/// https://www.w3.org/TR/css-fonts-4/#absolute-size-mapping
fn convertNamedFontSize(name: []const u8, parent_font_size: f32, medium_font_size: f32) f32 {
    if (std.mem.eql(u8, name, "xx-small")) return medium_font_size * 3.0 / 5.0;
    if (std.mem.eql(u8, name, "x-small")) return medium_font_size * 3.0 / 4.0;
    if (std.mem.eql(u8, name, "small")) return medium_font_size * 8.0 / 9.0;
    if (std.mem.eql(u8, name, "medium")) return medium_font_size;
    if (std.mem.eql(u8, name, "large")) return medium_font_size * 6.0 / 5.0;
    if (std.mem.eql(u8, name, "x-large")) return medium_font_size * 3.0 / 2.0;
    if (std.mem.eql(u8, name, "xx-large")) return medium_font_size * 2.0;
    if (std.mem.eql(u8, name, "xxx-large")) return medium_font_size * 3.0;
    if (std.mem.eql(u8, name, "smaller")) return parent_font_size / 1.2;
    if (std.mem.eql(u8, name, "larger")) return parent_font_size * 1.2;
    log.warn("Invalid 'font-size' value: '{s}'.", .{name});
    return parent_font_size;
}
