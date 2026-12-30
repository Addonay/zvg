//! What parsing can be told: sizes, defaults, and where fonts and pictures
//! come from.
const std = @import("std");
const Allocator = std.mem.Allocator;
const tree = @import("tree.zig");

/// A decoded picture: four bytes each, red, green, blue and alpha, with the
/// colours multiplied by alpha, row by row from the top.
pub const Pixels = struct {
    width: u32,
    height: u32,
    data: []u8,
};

/// Finds fonts. `FontDb` in `text/fontdb.zig` is one; an app with fonts of its
/// own can bring another.
pub const FontResolver = struct {
    ctx: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        selectFont: *const fn (*anyopaque, font: *const tree.Font) ?tree.FontKey,
        /// A font for a character that none of `used` has.
        selectFallback: *const fn (*anyopaque, c: u21, font: *const tree.Font, used: []const tree.FontKey) ?tree.FontKey,
        load: *const fn (*anyopaque, key: tree.FontKey) ?tree.FontData,
    };

    pub fn selectFont(self: FontResolver, font: *const tree.Font) ?tree.FontKey {
        return self.vtable.selectFont(self.ctx, font);
    }
    pub fn selectFallback(self: FontResolver, c: u21, font: *const tree.Font, used: []const tree.FontKey) ?tree.FontKey {
        return self.vtable.selectFallback(self.ctx, c, font, used);
    }
    pub fn load(self: FontResolver, key: tree.FontKey) ?tree.FontData {
        return self.vtable.load(self.ctx, key);
    }
};

/// Gives the bytes behind an `href` that is not a `data:` URL, allocated with
/// `arena`, or null to leave the picture out.
pub const ImageHrefResolver = struct {
    ctx: ?*anyopaque = null,
    resolve: *const fn (ctx: ?*anyopaque, arena: Allocator, href: []const u8, options: *const Options) ?[]const u8,
};

pub const Options = struct {
    /// Dots per inch, for units such as `cm` and `pt`.
    dpi: f32 = 96,
    /// For text that names no family.
    font_family: []const u8 = "Times New Roman",
    font_size: f32 = 12,
    /// The user's languages, best first, for `systemLanguage`.
    languages: []const []const u8 = &.{"en"},
    shape_rendering: tree.ShapeRendering = .default,
    text_rendering: tree.TextRendering = .default,
    image_rendering: tree.ImageRendering = .default,
    /// The size of an SVG that says nothing about its own.
    default_size: tree.Size = .{ .width = 100, .height = 100 },
    /// CSS applied after the document's own.
    style_sheet: ?[]const u8 = null,
    /// How deep elements may be nested, references included.
    max_depth: u32 = 1024,
    /// Without one, text is left out.
    fonts: ?FontResolver = null,
    /// Without one, pictures outside the document are left out. An SVG from
    /// a stranger should not be given files: see `FileImages`.
    images: ?ImageHrefResolver = null,
};
