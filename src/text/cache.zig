//! Port of usvg/src/text/cache.rs: the fonts that a tree's text uses, and the
//! outlines, colour glyphs, SVG documents and bitmaps of their glyphs. Each
//! font is loaded once per tree, and each variation instance is made once.
const std = @import("std");
const Allocator = std.mem.Allocator;
const tree = @import("../tree.zig");
const opts = @import("../options.zig");
const pathlib = @import("../path/root.zig");
const fontmod = @import("font.zig");
const layout = @import("layout.zig");
const colr = @import("colr.zig");

/// A font face opened from its file bytes.
pub const FontFile = fontmod.Font;

/// A picture for one glyph: a PNG from a bitmap strike.
pub const BitmapImage = struct {
    image: tree.Image,
    x: i16,
    y: i16,
    pixels_per_em: u16,
    bearing_x: f32,
    bearing_y: f32,
    is_sbix: bool,
};

/// One instance of a font: the font with a set of variations applied, and
/// the outlines and colour trees made from it.
pub const Instance = struct {
    key: []const tree.FontVariation,
    font: FontFile,
    outlines: std.AutoHashMapUnmanaged(u32, ?pathlib.Path) = .empty,
    colr: std.AutoHashMapUnmanaged(u32, ?*const tree.Tree) = .empty,
};

/// A font that was opened, with the instances made of it so far.
pub const LoadedFont = struct {
    data: tree.FontData,
    font: FontFile,
    instances: std.ArrayList(*Instance) = .empty,
    svg: std.AutoHashMapUnmanaged(u32, ?tree.Node) = .empty,
    raster: std.AutoHashMapUnmanaged(u32, ?BitmapImage) = .empty,

    /// The instance with `variations` applied. Only the variations that the
    /// font has an axis for count, in the order given.
    pub fn instance(self: *LoadedFont, arena: Allocator, variations: []const tree.FontVariation) Allocator.Error!*Instance {
        var key: std.ArrayList(tree.FontVariation) = .empty;
        for (variations) |v| {
            if (self.font.hasVariationAxis(v.tag)) try key.append(arena, v);
        }
        for (self.instances.items) |inst| {
            if (sameVariations(inst.key, key.items)) return inst;
        }
        const font = if (key.items.len == 0)
            self.font
        else
            try self.font.withVariations(arena, key.items);
        const inst = try arena.create(Instance);
        inst.* = .{ .key = key.items, .font = font };
        try self.instances.append(arena, inst);
        return inst;
    }
};

fn sameVariations(a: []const tree.FontVariation, b: []const tree.FontVariation) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| {
        if (!std.mem.eql(u8, &x.tag, &y.tag)) return false;
        if (@as(u32, @bitCast(x.value)) != @as(u32, @bitCast(y.value))) return false;
    }
    return true;
}

/// Adds the `opsz` value that `font-optical-sizing: auto` implies, like browsers do.
/// It comes first, so that an `opsz` in `variations` overrides it.
pub fn withOpticalSizing(arena: Allocator, variations: []const tree.FontVariation, optical_sizing: tree.FontOpticalSizing, font_size: f32) Allocator.Error![]const tree.FontVariation {
    var list: std.ArrayList(tree.FontVariation) = .empty;
    if (optical_sizing == .auto) try list.append(arena, .{ .tag = "opsz".*, .value = font_size });
    try list.appendSlice(arena, variations);
    return list.items;
}

/// Everything the text layout caches between fonts, lookups and glyphs.
pub const FontCache = struct {
    /// The metrics of each font as it was selected for a span.
    resolved: std.ArrayList(Resolved) = .empty,
    /// Fallback faces, per span font and character. A null value means none was found.
    fallbacks: std.ArrayList(Fallbacks) = .empty,
    /// Null marks faces that failed to load, so they are not asked for again.
    loaded: std.AutoHashMapUnmanaged(tree.FontKey, ?*LoadedFont) = .empty,
    used: std.AutoArrayHashMapUnmanaged(tree.FontKey, void) = .empty,

    pub const Resolved = struct {
        font: tree.Font,
        value: *const layout.ResolvedFont,
    };

    pub const Fallbacks = struct {
        font: tree.Font,
        chars: std.AutoHashMapUnmanaged(u21, ?*const layout.ResolvedFont) = .empty,
    };

    /// The metrics that `resolved` holds for `font`, if any.
    pub fn resolvedFor(self: *const FontCache, font: *const tree.Font) ?*const layout.ResolvedFont {
        for (self.resolved.items) |entry| {
            if (entry.font.eql(font.*)) return entry.value;
        }
        return null;
    }

    pub fn insertResolved(self: *FontCache, arena: Allocator, font: tree.Font, value: *const layout.ResolvedFont) Allocator.Error!void {
        try self.resolved.append(arena, .{ .font = font, .value = value });
    }

    /// Opens the face `key` the first time it is asked for.
    pub fn load(self: *FontCache, arena: Allocator, key: tree.FontKey, resolver: opts.FontResolver) Allocator.Error!?*LoadedFont {
        const gop = try self.loaded.getOrPut(arena, key);
        if (!gop.found_existing) {
            gop.value_ptr.* = null;
            const data = resolver.load(key) orelse return null;
            if (try FontFile.init(arena, data)) |face| {
                const loaded = try arena.create(LoadedFont);
                loaded.* = .{ .data = data, .font = face };
                gop.value_ptr.* = loaded;
            }
        }
        return gop.value_ptr.*;
    }

    /// An already opened face, or null if it is not open or failed to load.
    pub fn get(self: *const FontCache, key: tree.FontKey) ?*LoadedFont {
        if (self.loaded.get(key)) |v| return v;
        return null;
    }

    pub fn markUsed(self: *FontCache, arena: Allocator, key: tree.FontKey) Allocator.Error!void {
        try self.used.put(arena, key, {});
    }

    /// Rust `into_used_fonts`: the data of every face that was marked used and opened.
    pub fn usedFonts(self: *const FontCache, arena: Allocator, out: *std.AutoArrayHashMapUnmanaged(tree.FontKey, tree.FontData)) Allocator.Error!void {
        for (self.used.keys()) |key| {
            const loaded = (self.loaded.get(key) orelse continue) orelse continue;
            try out.put(arena, key, loaded.data);
        }
    }

    pub fn outline(self: *FontCache, arena: Allocator, key: tree.FontKey, glyph: u32, variations: []const tree.FontVariation) Allocator.Error!?pathlib.Path {
        const loaded = self.get(key) orelse return null;
        const inst = try loaded.instance(arena, variations);
        if (inst.outlines.get(glyph)) |v| return v;
        const v = try inst.font.outline(arena, glyph);
        try inst.outlines.put(arena, glyph, v);
        return v;
    }

    pub fn colrTree(self: *FontCache, arena: Allocator, key: tree.FontKey, glyph: u32, variations: []const tree.FontVariation) Allocator.Error!?*const tree.Tree {
        const loaded = self.get(key) orelse return null;
        if (!loaded.font.hasColr(glyph)) return null;
        const inst = try loaded.instance(arena, variations);
        if (inst.colr.get(glyph)) |v| return v;
        const v = try colr.colrTree(arena, &inst.font, glyph);
        try inst.colr.put(arena, glyph, v);
        return v;
    }

    pub fn svg(self: *FontCache, arena: Allocator, key: tree.FontKey, glyph: u32) Allocator.Error!?tree.Node {
        const loaded = self.get(key) orelse return null;
        if (loaded.svg.get(glyph)) |v| return v;
        const v = try svgNode(arena, &loaded.font, glyph);
        try loaded.svg.put(arena, glyph, v);
        return v;
    }

    pub fn raster(self: *FontCache, arena: Allocator, key: tree.FontKey, glyph: u32) Allocator.Error!?BitmapImage {
        const loaded = self.get(key) orelse return null;
        if (loaded.raster.get(glyph)) |v| return v;
        const v = try rasterImage(arena, &loaded.font, glyph);
        try loaded.raster.put(arena, glyph, v);
        return v;
    }
};

/// Parses an SVG document with the default options, as `Tree::from_data`.
/// Null if it does not parse.
pub fn parseDocument(arena: Allocator, data: []const u8) Allocator.Error!?*tree.Tree {
    const options: opts.Options = .{};
    return @import("../parser/root.zig").parse(arena, data, &options) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => null,
    };
}

fn svgNode(arena: Allocator, font: *const FontFile, glyph: u32) Allocator.Error!?tree.Node {
    // SEE: https://docs.rs/read-fonts/latest/read_fonts/tables/svg/type.Svg.html

    // TODO: Technically not 100% accurate because the SVG format in a OTF font
    // is actually a subset/superset of a normal SVG, but it seems to work fine
    // for Twitter Color Emoji, so might as well use what we already have.

    // TODO: Glyph records can contain the data for multiple glyphs. We should
    // add a cache so we don't need to reparse the data every time.
    const image_data = font.svgGlyph(glyph) orelse return null;
    const doc = (try parseDocument(arena, image_data)) orelse return null;

    // Twitter Color Emoji seems to always have one SVG record per glyph,
    // while Noto Color Emoji sometimes contains multiple ones. It's kind of hacky,
    // but the best we have for now.
    const record = font.svgDocumentRange(glyph) orelse return null;
    if (record.start == record.end) {
        const root = try arena.create(tree.Group);
        root.* = doc.root;
        return .{ .group = root };
    }
    const id = try std.fmt.allocPrint(arena, "glyph{d}", .{glyph});
    const node = doc.nodeById(id) orelse {
        std.log.scoped(.zvg).warn("Failed to find SVG glyph node for glyph {d}", .{glyph});
        return null;
    };
    return node;
}

fn rasterImage(arena: Allocator, font: *const FontFile, glyph: u32) Allocator.Error!?BitmapImage {
    // No size selects the largest image available.
    const raw = (try font.raster(arena, glyph)) orelse return null;
    if (raw.width == 0 or raw.height == 0) return null;
    const width: f32 = @floatFromInt(raw.width);
    const height: f32 = @floatFromInt(raw.height);

    // Follows vello:
    // https://github.com/linebender/vello/blob/717a485dabd16249fae739a755a3da3ea4a8f69a/glifo/src/glyph.rs#L1322-L1367
    const bearing_x: f32, const bearing_y: f32 = if (font.isAppleColorEmoji())
        .{ 0.0, -@as(f32, @floatFromInt(font.units_per_em)) / 8.0 }
    else
        .{ @floatFromInt(raw.x_bearing), @floatFromInt(raw.y_bearing) };

    const size = tree.Size{ .width = width, .height = height };
    const bbox = pathlib.NonZeroRect.fromXywh(0.0, 0.0, width, height) orelse return null;
    return .{
        .image = .{
            .id = "",
            .visible = true,
            .size = size,
            .rendering_mode = .optimize_quality,
            .kind = .{ .png = raw.png },
            .abs_transform = .identity,
            .abs_bounding_box = bbox,
        },
        .x = @truncate(raw.inner_x_bearing),
        .y = @truncate(raw.inner_y_bearing),
        .pixels_per_em = raw.pixels_per_em,
        .bearing_x = bearing_x,
        .bearing_y = bearing_y,
        .is_sbix = raw.is_sbix,
    };
}
