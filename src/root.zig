//! zvg reads SVG files and draws them.
//!
//! ```zig
//! var tree = try zvg.parse(gpa, svg_bytes, &.{});
//! defer tree.deinit();
//! var pixmap = try zvg.renderAlloc(gpa, tree, .{ .width = 256 });
//! defer pixmap.deinit(gpa);
//! ```
//!
//! `parse` turns the file into a `Tree`: only groups, paths, pictures and
//! text, with styles, units and references already worked out. `render` draws
//! that on the CPU. A program with a renderer of its own can walk the tree.
const std = @import("std");
const Allocator = std.mem.Allocator;
const build_options = @import("build_options");

/// The document, simplified. See `Tree`, `Group`, `Path`, `Image`, `Text`.
pub const tree = @import("tree.zig");
pub const Tree = tree.Tree;
pub const Node = tree.Node;
pub const Group = tree.Group;

const options_mod = @import("options.zig");
pub const Options = options_mod.Options;
pub const FontResolver = options_mod.FontResolver;
pub const ImageHrefResolver = options_mod.ImageHrefResolver;

/// Paths, rectangles and transforms.
pub const path = @import("path/root.zig");
pub const Transform = path.Transform;
pub const Rect = path.Rect;
pub const Size = path.Size;

/// The CPU rasteriser: pictures, brushes, filling and stroking paths.
pub const raster = @import("raster/root.zig");
pub const Pixmap = raster.Pixmap;
pub const PixmapMut = raster.PixmapMut;
pub const PixmapRef = raster.PixmapRef;

/// Parsers for the values in SVG attributes: colours, lengths, path data.
pub const svgtypes = @import("svgtypes/root.zig");
pub const xml = @import("xml.zig");
pub const css = @import("css.zig");

const parser = @import("parser/root.zig");
pub const ParseError = parser.Error;

/// Reads picture files next to an SVG. Only for documents you trust.
pub const FileImages = @import("parser/image.zig").FileImages;

/// Finds fonts on the system or in memory, for `Options.fonts`.
pub const FontDb = if (build_options.text) @import("text/fontdb.zig").FontDb else void;

const renderer = @import("render/root.zig");
pub const png = @import("render/png.zig");
pub const writer = @import("writer.zig");

/// Read an SVG, or a gzipped one (`.svgz`). The tree keeps nothing of `data`.
/// Free it with `Tree.deinit`.
pub fn parse(gpa: Allocator, data: []const u8, options: *const Options) ParseError!*Tree {
    return parser.parse(gpa, data, options);
}

/// Draw `document` on `pixmap`, on top of what is there. `transform` places
/// and scales it; `.identity` draws it at its own size. `gpa` is only used
/// while drawing.
pub fn render(gpa: Allocator, document: *const Tree, transform: Transform, pixmap: *PixmapMut) Allocator.Error!void {
    return renderer.render(gpa, document, transform, pixmap);
}

/// Draw one node so that its box (`Node.absLayerBoundingBox`) starts at the
/// top left corner. Null when it has no size.
pub fn renderNode(gpa: Allocator, node: Node, transform: Transform, pixmap: *PixmapMut) Allocator.Error!?void {
    return renderer.renderNode(gpa, node, transform, pixmap);
}

/// The size of a picture in pixels. With one side given the other follows the
/// document's shape; with none it has the document's own size.
pub const Fit = struct {
    width: ?u32 = null,
    height: ?u32 = null,
    /// Multiplies the document's own size when no side is given.
    scale: f32 = 1,
};

/// Draw `document` on a new transparent picture.
pub fn renderAlloc(gpa: Allocator, document: *const Tree, fit: Fit) error{ OutOfMemory, InvalidSize }!Pixmap {
    const own = document.size;
    const w: f32, const h: f32 = if (fit.width) |fw| blk: {
        const width: f32 = @floatFromInt(fw);
        break :blk .{ width, if (fit.height) |fh| @floatFromInt(fh) else @ceil(own.height * width / own.width) };
    } else if (fit.height) |fh| blk: {
        const height: f32 = @floatFromInt(fh);
        break :blk .{ @ceil(own.width * height / own.height), height };
    } else .{ @ceil(own.width * fit.scale), @ceil(own.height * fit.scale) };
    if (!(w >= 1 and h >= 1 and w <= 1 << 16 and h <= 1 << 16)) return error.InvalidSize;

    var pixmap = try Pixmap.init(gpa, @trunc(w), @trunc(h)) orelse return error.InvalidSize;
    errdefer pixmap.deinit(gpa);
    var view = pixmap.asMut();
    try render(gpa, document, .fromScale(w / own.width, h / own.height), &view);
    return pixmap;
}

test {
    std.testing.refAllDecls(@This());
    _ = @import("tests.zig");
}
