//! Port of usvg/src/text/mod.rs: turns a text into its layout, then into its
//! paths and pictures. The folder's public types are re-exported here.
const tree = @import("../tree.zig");
const opts = @import("../options.zig");
const converter = @import("../parser/converter.zig");
const cache = @import("cache.zig");
const layout = @import("layout.zig");
const flatten = @import("flatten.zig");

pub const colr = @import("colr.zig");
pub const FontCache = cache.FontCache;
pub const FontFile = cache.FontFile;
pub const BitmapImage = cache.BitmapImage;
pub const ShapingContext = layout.ShapingContext;
pub const PositionedGlyph = layout.PositionedGlyph;
pub const Span = layout.Span;
pub const withOpticalSizing = cache.withOpticalSizing;

/// Convert a text into its paths. This is done in two steps:
/// 1. We convert the text into glyphs and position them according to the rules specified
///    in the SVG specification. While doing so, we also calculate the text bbox (which
///    is not based on the outlines of a glyph, but instead the glyph metrics as well
///    as decoration spans).
/// 2. We convert all of the positioned glyphs into outlines.
///
/// Null when the text could not be laid out.
pub fn convert(text: *tree.Text, resolver: opts.FontResolver, cc: *converter.Cache) !?void {
    const laid = (try layout.layoutText(cc.arena, text, resolver, &cc.fonts, &cc.shaping)) orelse return null;
    for (laid.spans) |span| {
        for (span.positioned_glyphs) |glyph| {
            try cc.fonts.markUsed(cc.arena, glyph.font);
        }
    }
    text.layouted = laid.spans;
    text.bounding_box = laid.bbox.toRect();
    text.abs_bounding_box = ((laid.bbox.transform(text.abs_transform)) orelse return null).toRect();

    const flat = (try flatten.flatten(cc.arena, text, &cc.fonts)) orelse return null;
    text.flattened = flat.group;
    text.stroke_bounding_box = flat.stroke_bbox.toRect();
    text.abs_stroke_bounding_box = ((flat.stroke_bbox.transform(text.abs_transform)) orelse return null).toRect();
}
