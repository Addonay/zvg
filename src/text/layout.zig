//! Port of usvg/src/text/layout.rs: positions the glyphs of a text as the SVG
//! rules say (x, y, dx, dy, rotate, anchors, text on a path), applies the
//! spacing and length properties, writing modes, baselines and decorations.
//! The kurbo curve maths for text on a path is at the end of this file.
const std = @import("std");
const Allocator = std.mem.Allocator;
const tree = @import("../tree.zig");
const opts = @import("../options.zig");
const pathlib = @import("../path/root.zig");
const path_scalar = @import("../path/scalar.zig");
const cache = @import("cache.zig");
const shaper = @import("shaper.zig");
const harfbuzz = @import("harfbuzz.zig");
const script = @import("script.zig");
const bidi = @import("bidi.zig");
const vo = @import("vertical_orientation.zig");
const log = std.log.scoped(.zvg);

const Transform = pathlib.Transform;
const FontCache = cache.FontCache;
const FontResolver = opts.FontResolver;
const WritingMode = tree.WritingMode;
const approxZero = struct {
    fn f(v: f32) bool {
        return path_scalar.approxZeroUlps(v, 4);
    }
}.f;

/// A glyph that has already been positioned correctly.
///
/// Note that the transform already takes the font size into consideration, so applying the
/// transform to the outline of the glyphs is all that is necessary to display it correctly.
pub const PositionedGlyph = struct {
    /// The transform of the glyph itself within the cluster. For example,
    /// for zalgo text, it contains the transform to position the glyphs above/below
    /// the main glyph.
    glyph_ts: Transform,
    /// The transform of the whole cluster that the glyph is part of.
    cluster_ts: Transform = .identity,
    /// The transform of the span that the glyph is a part of.
    span_ts: Transform = .identity,
    /// The units per em of the font the glyph belongs to.
    units_per_em: u16,
    /// The font size the glyph should be scaled to.
    font_size: f32,
    /// The ID of the glyph.
    id: u32,
    /// The text from the original string that corresponds to that glyph.
    text: []const u8,
    /// The font the glyph should be taken from. Its data is available via
    /// `Tree.fonts`.
    font: tree.FontKey,

    /// The font size for this glyph.
    pub fn fontSize(self: PositionedGlyph) f32 {
        return self.font_size;
    }

    /// The transform of glyph.
    pub fn transform(self: PositionedGlyph) Transform {
        const sx = self.font_size / @as(f32, @floatFromInt(self.units_per_em));
        return self.span_ts
            .preConcat(self.cluster_ts)
            .preConcat(self.glyph_ts)
            .preConcat(.fromScale(sx, sx));
    }

    /// The transform of glyph, assuming that an outline
    /// glyph is being used (i.e. from the `glyf` or `CFF/CFF2` table).
    pub fn outlineTransform(self: PositionedGlyph) Transform {
        // Outlines are mirrored by default.
        return self.transform().preConcat(.fromScale(1.0, -1.0));
    }

    /// The transform for the glyph, assuming that a CBDT-based raster glyph
    /// is being used.
    pub fn cbdtTransform(self: PositionedGlyph, x: f32, y: f32, pixels_per_em: f32) Transform {
        const upem: f32 = @floatFromInt(self.units_per_em);
        // Right now, the top-left corner of the image would be placed in
        // on the "text cursor", but we want the bottom-left corner to be there,
        // so we need to shift it up and also apply the x/y offset.
        return self.transform()
            .preConcat(.fromScale(upem / pixels_per_em, upem / pixels_per_em))
            .preTranslate(x, -y);
    }

    /// The transform for the glyph, assuming that a sbix-based raster glyph
    /// is being used.
    pub fn sbixTransform(self: PositionedGlyph, x: f32, y: f32, bearing_x: f32, bearing_y: f32, pixels_per_em: f32, height: f32) Transform {
        const upem: f32 = @floatFromInt(self.units_per_em);
        // Right now, the top-left corner of the image would be placed in
        // on the "text cursor", but we want the bottom-left corner to be there,
        // so we need to shift it up and also apply the x/y offset.
        return self.transform()
            .preTranslate(bearing_x, -bearing_y)
            .preConcat(.fromScale(upem / pixels_per_em, upem / pixels_per_em))
            .preTranslate(x, -height - y);
    }

    /// The transform for the glyph, assuming that an SVG glyph is being used.
    pub fn svgTransform(self: PositionedGlyph) Transform {
        return self.transform();
    }

    /// The transform for the glyph, assuming that a COLR glyph is being used.
    pub fn colrTransform(self: PositionedGlyph) Transform {
        return self.outlineTransform();
    }
};

/// A span contains a number of layouted glyphs that share the same fill, stroke, paint order and
/// visibility.
pub const Span = struct {
    /// The fill of the span.
    fill: ?tree.Fill,
    /// The stroke of the span.
    stroke: ?tree.Stroke,
    /// The paint order of the span.
    paint_order: tree.PaintOrder,
    /// The font size of the span.
    font_size: f32,
    /// Font variation settings for variable fonts.
    variations: []const tree.FontVariation,
    /// Font optical sizing mode.
    font_optical_sizing: tree.FontOpticalSizing,
    /// The visibility of the span.
    visible: bool,
    /// The glyphs that make up the span.
    positioned_glyphs: []PositionedGlyph,
    /// An underline text decoration of the span.
    /// Needs to be rendered before all glyphs.
    underline: ?*tree.Path = null,
    /// An overline text decoration of the span.
    /// Needs to be rendered before all glyphs.
    overline: ?*tree.Path = null,
    /// A line-through text decoration of the span.
    /// Needs to be rendered after all glyphs.
    line_through: ?*tree.Path = null,
};

const GlyphCluster = struct {
    char_idx: usize,
    span_idx: usize,
    codepoint: u21,
    width: f32,
    advance: f32,
    text_length_spacing: f32,
    ascent: f32,
    descent: f32,
    has_relative_shift: bool,
    glyphs: []PositionedGlyph,
    transform: Transform,
    path_transform: Transform,
    visible: bool,

    fn height(self: GlyphCluster) f32 {
        return self.ascent - self.descent;
    }

    fn fullTransform(self: GlyphCluster) Transform {
        return self.path_transform.postConcat(self.transform);
    }
};

/// A cluster on its way to its visual place in the line.
const Atom = struct {
    cluster: GlyphCluster,
    /// The cluster's text, for the line-end rule.
    text: []const u8,
    level: u8,
};

/// The metrics of a font, in font units where they are not already sizes.
pub const ResolvedFont = struct {
    key: tree.FontKey,

    units_per_em: u16,

    // All values below are in font units.
    ascent: i16,
    descent: i16,
    x_height: u16,

    underline_position: i16,
    underline_thickness: u16,

    // line-through thickness should be the the same as underline thickness
    // according to the TrueType spec:
    // https://docs.microsoft.com/en-us/typography/opentype/spec/os2#ystrikeoutsize
    line_through_position: i16,

    subscript_offset: i16,
    superscript_offset: i16,

    fn scale(self: *const ResolvedFont, font_size: f32) f32 {
        return font_size / @as(f32, @floatFromInt(self.units_per_em));
    }

    fn ascentAt(self: *const ResolvedFont, font_size: f32) f32 {
        return @as(f32, @floatFromInt(self.ascent)) * self.scale(font_size);
    }

    fn descentAt(self: *const ResolvedFont, font_size: f32) f32 {
        return @as(f32, @floatFromInt(self.descent)) * self.scale(font_size);
    }

    fn heightAt(self: *const ResolvedFont, font_size: f32) f32 {
        return self.ascentAt(font_size) - self.descentAt(font_size);
    }

    fn xHeightAt(self: *const ResolvedFont, font_size: f32) f32 {
        return @as(f32, @floatFromInt(self.x_height)) * self.scale(font_size);
    }

    fn underlinePosition(self: *const ResolvedFont, font_size: f32) f32 {
        return @as(f32, @floatFromInt(self.underline_position)) * self.scale(font_size);
    }

    fn underlineThickness(self: *const ResolvedFont, font_size: f32) f32 {
        return @as(f32, @floatFromInt(self.underline_thickness)) * self.scale(font_size);
    }

    fn lineThroughPosition(self: *const ResolvedFont, font_size: f32) f32 {
        return @as(f32, @floatFromInt(self.line_through_position)) * self.scale(font_size);
    }

    fn subscriptOffset(self: *const ResolvedFont, font_size: f32) f32 {
        return @as(f32, @floatFromInt(self.subscript_offset)) * self.scale(font_size);
    }

    fn superscriptOffset(self: *const ResolvedFont, font_size: f32) f32 {
        return @as(f32, @floatFromInt(self.superscript_offset)) * self.scale(font_size);
    }

    fn dominantBaselineShift(self: *const ResolvedFont, baseline: tree.DominantBaseline, font_size: f32) f32 {
        const alignment: tree.AlignmentBaseline = switch (baseline) {
            .auto => .auto, // unsupported
            .use_script => .auto, // unsupported
            .no_change => .auto, // already resolved
            .reset_size => .auto, // unsupported
            .ideographic => .ideographic,
            .alphabetic => .alphabetic,
            .hanging => .hanging,
            .mathematical => .mathematical,
            .central => .central,
            .middle => .middle,
            .text_after_edge => .text_after_edge,
            .text_before_edge => .text_before_edge,
        };
        return self.alignmentBaselineShift(alignment, font_size);
    }

    // The `alignment-baseline` property is a mess.
    //
    // The SVG 1.1 spec (https://www.w3.org/TR/SVG11/text.html#BaselineAlignmentProperties)
    // goes on and on about what this property suppose to do, but doesn't actually explain
    // how it should be implemented. It's just a very verbose overview.
    //
    // As of Nov 2022, only Chrome and Safari support `alignment-baseline`. Firefox isn't.
    // Same goes for basically every SVG library in existence.
    // Meaning we have no idea how exactly it should be implemented.
    //
    // And even Chrome and Safari cannot agree on how to handle `baseline`, `after-edge`,
    // `text-after-edge` and `ideographic` variants. Producing vastly different output.
    //
    // As per spec, a proper implementation should get baseline values from the font itself,
    // using `BASE` and `bsln` TrueType tables. If those tables are not present,
    // we have to synthesize them (https://drafts.csswg.org/css-inline/#baseline-synthesis-fonts).
    // And in the worst case scenario simply fallback to hardcoded values.
    //
    // Also, most fonts do not provide `BASE` and `bsln` tables to begin with.
    //
    // Again, as of Nov 2022, Chrome does only the latter:
    // https://github.com/chromium/chromium/blob/main/third_party/blink/renderer/platform/fonts/font_metrics.cc#L153
    //
    // Since baseline TrueType tables parsing and baseline synthesis are pretty hard,
    // we do what Chrome does - use hardcoded values. And it seems like Safari does the same.
    //
    //
    // But that's not all! SVG 2 and CSS Inline Layout 3 did a baseline handling overhaul,
    // and it's far more complex now. Not sure if anyone actually supports it.
    fn alignmentBaselineShift(self: *const ResolvedFont, alignment: tree.AlignmentBaseline, font_size: f32) f32 {
        return switch (alignment) {
            .auto => 0.0,
            .baseline => 0.0,
            .before_edge, .text_before_edge => self.ascentAt(font_size),
            .middle => self.xHeightAt(font_size) * 0.5,
            .central => self.ascentAt(font_size) - self.heightAt(font_size) * 0.5,
            .after_edge, .text_after_edge => self.descentAt(font_size),
            .ideographic => self.descentAt(font_size),
            .alphabetic => 0.0,
            .hanging => self.ascentAt(font_size) * 0.8,
            .mathematical => self.ascentAt(font_size) * 0.5,
        };
    }
};

/// Shaping has no state of its own here; kept so the cache has the same shape as usvg's.
pub const ShapingContext = struct {};

/// The options that are the same for all the glyphs of a span.
const ShapeOptions = struct {
    font_size: f32,
    features: []const tree.FontFeature,
    variations: []const tree.FontVariation,

    fn eql(a: ShapeOptions, b: ShapeOptions) bool {
        if (a.font_size != b.font_size) return false;
        if (a.features.len != b.features.len or a.variations.len != b.variations.len) return false;
        for (a.features, b.features) |x, y| {
            if (!std.mem.eql(u8, &x.tag, &y.tag) or x.value != y.value) return false;
        }
        for (a.variations, b.variations) |x, y| {
            if (!std.mem.eql(u8, &x.tag, &y.tag) or x.value != y.value) return false;
        }
        return true;
    }
};

const DecorationSpan = struct {
    width: f32,
    transform: Transform,
};

const Shift = struct { x: f32, y: f32 };

const PathNormal = struct {
    x: f32,
    y: f32,
    angle: f32,
};

pub const Layout = struct {
    spans: []Span,
    bbox: pathlib.NonZeroRect,
};

/// Lays out the text: positions, spans, decorations and the box around it.
/// Null if the box is empty.
pub fn layoutText(arena: Allocator, text_node: *const tree.Text, resolver: FontResolver, fonts: *FontCache, shaping: *ShapingContext) Allocator.Error!?Layout {
    for (text_node.chunks) |*chunk| {
        for (chunk.spans.items) |*span| {
            if (fonts.resolvedFor(&span.font) == null) {
                const key = resolver.selectFont(&span.font) orelse {
                    log.warn("No match for font-family.", .{});
                    continue;
                };

                if (try resolveFont(arena, key, span.font.variations, resolver, fonts)) |font| {
                    try fonts.insertResolved(arena, span.font, font);
                }
            }
        }
    }

    var spans: std.ArrayList(Span) = .empty;
    var char_offset: usize = 0;
    var last_x: f32 = 0.0;
    var last_y: f32 = 0.0;
    var bbox: tree.BBox = .default;
    for (text_node.chunks) |*chunk| {
        const x: f32, const y: f32 = switch (chunk.text_flow) {
            .linear => .{ chunk.x orelse last_x, chunk.y orelse last_y },
            .path => .{ 0.0, 0.0 },
        };

        const clusters = try processChunk(arena, chunk, resolver, fonts, shaping);
        if (clusters.len == 0) {
            char_offset += charCount(chunk.text.items);
            continue;
        }

        applyWritingMode(text_node.writing_mode, clusters);
        applyLetterSpacing(chunk, clusters);
        applyWordSpacing(chunk, clusters);

        try applyLengthAdjust(arena, chunk, clusters);
        var curr_pos = try resolveClustersPositions(arena, text_node, chunk, char_offset, text_node.writing_mode, fonts, clusters);

        var text_ts: Transform = .identity;
        if (text_node.writing_mode == .top_to_bottom) {
            if (chunk.text_flow == .linear) {
                text_ts = text_ts.preRotateAt(90.0, x, y);
            }
        }

        for (chunk.spans.items, 0..) |*span, span_idx| {
            const font = fonts.resolvedFor(&span.font) orelse continue;

            const decoration_spans = try collectDecorationSpans(arena, span_idx, clusters);

            var span_ts = text_ts;
            span_ts = span_ts.preTranslate(x, y);
            if (chunk.text_flow == .linear) {
                const shift = resolveBaseline(span, font, text_node.writing_mode);

                // In case of a horizontal flow, shift transform and not clusters,
                // because clusters can be rotated and an additional shift will lead
                // to invalid results.
                span_ts = span_ts.preTranslate(0.0, shift);
            }

            var underline: ?*tree.Path = null;
            var overline: ?*tree.Path = null;
            var line_through: ?*tree.Path = null;

            if (span.decoration.underline) |decoration| {
                // TODO: No idea what offset should be used for top-to-bottom layout.
                // There is
                // https://www.w3.org/TR/css-text-decor-3/#text-underline-position-property
                // but it doesn't go into details.
                const offset: f32 = switch (text_node.writing_mode) {
                    .left_to_right => -font.underlinePosition(span.font_size),
                    .top_to_bottom => font.heightAt(span.font_size) / 2.0,
                };

                if (try convertDecoration(arena, offset, span, font, decoration, decoration_spans, span_ts)) |path| {
                    bbox = bbox.expand(path.data.bounds);
                    underline = path;
                }
            }

            if (span.decoration.overline) |decoration| {
                const offset: f32 = switch (text_node.writing_mode) {
                    .left_to_right => -font.ascentAt(span.font_size),
                    .top_to_bottom => -font.heightAt(span.font_size) / 2.0,
                };

                if (try convertDecoration(arena, offset, span, font, decoration, decoration_spans, span_ts)) |path| {
                    bbox = bbox.expand(path.data.bounds);
                    overline = path;
                }
            }

            if (span.decoration.line_through) |decoration| {
                const offset: f32 = switch (text_node.writing_mode) {
                    .left_to_right => -font.lineThroughPosition(span.font_size),
                    .top_to_bottom => 0.0,
                };

                if (try convertDecoration(arena, offset, span, font, decoration, decoration_spans, span_ts)) |path| {
                    bbox = bbox.expand(path.data.bounds);
                    line_through = path;
                }
            }

            var fill = span.fill;
            if (fill) |*f| {
                // The `fill-rule` should be ignored.
                // https://www.w3.org/TR/SVG2/text.html#TextRenderingOrder
                //
                // 'Since the fill-rule property does not apply to SVG text elements,
                // the specific order of the subpaths within the equivalent path does not matter.'
                f.rule = .non_zero;
            }

            if (try convertSpan(arena, span_idx, clusters, span_ts)) |converted| {
                bbox = bbox.expand(converted.bbox.toRect());

                var positioned: std.ArrayList(PositionedGlyph) = .empty;
                for (converted.clusters) |gc| {
                    const cluster_ts = gc.fullTransform();
                    for (gc.glyphs) |glyph| {
                        var pg = glyph;
                        pg.cluster_ts = cluster_ts;
                        pg.span_ts = span_ts;
                        try positioned.append(arena, pg);
                    }
                }

                try spans.append(arena, .{
                    .fill = fill,
                    .stroke = span.stroke,
                    .paint_order = span.paint_order,
                    .font_size = span.font_size,
                    .variations = span.font.variations,
                    .font_optical_sizing = span.font_optical_sizing,
                    .visible = span.visible,
                    .positioned_glyphs = positioned.items,
                    .underline = underline,
                    .overline = overline,
                    .line_through = line_through,
                });
            }
        }

        char_offset += charCount(chunk.text.items);

        if (text_node.writing_mode == .top_to_bottom) {
            if (chunk.text_flow == .linear) {
                std.mem.swap(f32, &curr_pos.x, &curr_pos.y);
            }
        }

        last_x = x + curr_pos.x;
        last_y = y + curr_pos.y;
    }

    const nonzero = bbox.toNonZeroRect() orelse return null;
    return .{ .spans = spans.items, .bbox = nonzero };
}

const Converted = struct {
    clusters: []GlyphCluster,
    bbox: pathlib.NonZeroRect,
};

fn convertSpan(arena: Allocator, span_idx: usize, clusters: []const GlyphCluster, text_ts: Transform) Allocator.Error!?Converted {
    var span_clusters: std.ArrayList(GlyphCluster) = .empty;
    var bboxes_builder: pathlib.PathBuilder = .init;

    for (clusters) |cluster| {
        if (!cluster.visible or cluster.span_idx != span_idx) continue;

        try span_clusters.append(arena, cluster);

        var advance = cluster.advance;
        if (advance <= 0.0) {
            advance = 1.0;
        }

        // We have to calculate text bbox using font metrics and not glyph shape.
        if (pathlib.NonZeroRect.fromXywh(0.0, -cluster.ascent, advance, cluster.height())) |r| {
            if (r.transform(cluster.fullTransform())) |tr| {
                try bboxes_builder.pushRect(arena, tr.toRect());
            }
        }
    }

    var bboxes = (try bboxes_builder.finish(arena)) orelse return null;
    bboxes = (try bboxes.transform(arena, text_ts)) orelse return null;
    const tight = bboxes.computeTightBounds() orelse return null;
    const bbox = tight.toNonZeroRect() orelse return null;

    return .{ .clusters = span_clusters.items, .bbox = bbox };
}

fn collectDecorationSpans(arena: Allocator, span_idx: usize, clusters: []const GlyphCluster) Allocator.Error![]DecorationSpan {
    var spans: std.ArrayList(DecorationSpan) = .empty;

    var started = false;
    var width: f32 = 0.0;
    var transform: Transform = .identity;

    for (clusters) |cluster| {
        if (cluster.span_idx == span_idx) {
            if (started and cluster.has_relative_shift) {
                started = false;
                try spans.append(arena, .{ .width = width, .transform = transform });
            }

            if (!started) {
                width = cluster.advance;
                started = true;
                transform = cluster.transform;
            } else {
                width += cluster.advance;
            }
        } else if (started) {
            try spans.append(arena, .{ .width = width, .transform = transform });
            started = false;
        }
    }

    if (started) {
        try spans.append(arena, .{ .width = width, .transform = transform });
    }

    return spans.items;
}

fn convertDecoration(
    arena: Allocator,
    dy: f32,
    span: *const tree.TextSpan,
    font: *const ResolvedFont,
    decoration: tree.TextDecorationStyle,
    decoration_spans: []const DecorationSpan,
    transform: Transform,
) Allocator.Error!?*tree.Path {
    const thickness = font.underlineThickness(span.font_size);

    var builder: pathlib.PathBuilder = .init;
    for (decoration_spans) |dec_span| {
        const rect = pathlib.NonZeroRect.fromXywh(0.0, -thickness / 2.0, dec_span.width, thickness) orelse {
            log.warn("a decoration span has a malformed bbox", .{});
            continue;
        };

        const ts = dec_span.transform.preTranslate(0.0, dy);

        const path = try pathlib.PathBuilder.fromRect(arena, rect.toRect());
        const moved = (try path.transform(arena, ts)) orelse continue;

        try builder.pushPath(arena, &moved);
    }

    const built = (try builder.finish(arena)) orelse return null;
    const path_data = (try built.transform(arena, transform)) orelse return null;

    const data = try arena.create(pathlib.Path);
    data.* = path_data;
    const path = try arena.create(tree.Path);
    path.* = .{
        .visible = span.visible,
        .fill = decoration.fill,
        .stroke = decoration.stroke,
        .paint_order = decoration.paint_order,
        .rendering_mode = .default,
        .data = data,
        .abs_transform = .identity,
    };
    return path;
}

/// Resolves clusters positions.
///
/// Mainly sets the `transform` property.
///
/// Returns the last text position. The next text chunk should start from that position.
fn resolveClustersPositions(
    arena: Allocator,
    text: *const tree.Text,
    chunk: *const tree.TextChunk,
    char_offset: usize,
    writing_mode: WritingMode,
    fonts: *const FontCache,
    clusters: []GlyphCluster,
) Allocator.Error!Pos {
    switch (chunk.text_flow) {
        .linear => return resolveClustersPositionsHorizontal(arena, text, chunk, char_offset, writing_mode, clusters),
        .path => |path| return resolveClustersPositionsPath(arena, text, chunk, char_offset, path, writing_mode, fonts, clusters),
    }
}

const Pos = struct { x: f32, y: f32 };

fn clustersLength(clusters: []const GlyphCluster) f32 {
    var w: f32 = 0.0;
    for (clusters) |cluster| w = w + cluster.advance;
    return w;
}

const RelativeShifts = struct {
    shifts: []Shift,
    logical_order: []usize,
};

fn resolveRelativeShifts(arena: Allocator, text: *const tree.Text, offset: usize, clusters: []const GlyphCluster) Allocator.Error!RelativeShifts {
    // `dx` and `dy` shift a character and all the characters after it in logical order,
    // while the clusters are in visual order, which differs in right-to-left text.
    const logical_order = try arena.alloc(usize, clusters.len);
    for (logical_order, 0..) |*slot, i| slot.* = i;
    std.sort.heap(usize, logical_order, clusters, lessByCharIdx);

    const shifts = try arena.alloc(Shift, clusters.len);
    @memset(shifts, .{ .x = 0.0, .y = 0.0 });
    var shift_x: f32 = 0.0;
    var shift_y: f32 = 0.0;
    for (logical_order) |i| {
        const cp = offset + clusters[i].char_idx;
        shift_x += if (cp < text.dx.len) text.dx[cp] else 0.0;
        shift_y += if (cp < text.dy.len) text.dy[cp] else 0.0;
        shifts[i] = .{ .x = shift_x, .y = shift_y };
    }

    return .{ .shifts = shifts, .logical_order = logical_order };
}

fn lessByCharIdx(clusters: []const GlyphCluster, a: usize, b: usize) bool {
    if (clusters[a].char_idx == clusters[b].char_idx) return a < b;
    return clusters[a].char_idx < clusters[b].char_idx;
}

fn resolveClustersPositionsHorizontal(
    arena: Allocator,
    text: *const tree.Text,
    chunk: *const tree.TextChunk,
    offset: usize,
    writing_mode: WritingMode,
    clusters: []GlyphCluster,
) Allocator.Error!Pos {
    const rel = try resolveRelativeShifts(arena, text, offset, clusters);
    const shifts = rel.shifts;
    const first = rel.logical_order[0];
    const last = rel.logical_order[rel.logical_order.len - 1];

    // Vertical text is laid out horizontally and rotated by 90 degrees afterwards.
    if (writing_mode == .top_to_bottom) {
        for (shifts) |*shift| {
            const old = shift.*;
            shift.* = .{ .x = old.y, .y = -old.x };
        }
    }

    for (1..clusters.len) |i| {
        if (shifts[i].x != shifts[i - 1].x or shifts[i].y != shifts[i - 1].y) {
            clusters[i].has_relative_shift = true;
        }
    }

    var left: f32 = std.math.inf(f32);
    var right: f32 = -std.math.inf(f32);
    var advance: f32 = 0.0;
    for (clusters, shifts) |cluster, shift| {
        const start = advance + shift.x;
        const end = start + cluster.advance - cluster.text_length_spacing;
        left = @min(@min(left, start), end);
        right = @max(@max(right, start), end);
        advance += cluster.advance;
    }

    var x = shifts[first].x - left + processAnchor(chunk.anchor, right - left);

    for (clusters, shifts) |*cluster, shift| {
        const cp = offset + cluster.char_idx;

        cluster.transform = cluster.transform.preTranslate(x + shift.x, shift.y);

        if (angleAt(text.rotate, cp)) |angle| {
            if (!approxZero(angle)) {
                cluster.transform = cluster.transform.preRotate(angle);
                cluster.has_relative_shift = true;
            }
        }

        x += cluster.advance;
    }

    return .{ .x = x + shifts[last].x, .y = shifts[last].y };
}

fn angleAt(values: []const f32, cp: usize) ?f32 {
    if (cp < values.len) return values[cp];
    return null;
}

// Baseline resolving in SVG is a mess.
// Not only it's poorly documented, but as soon as you start mixing
// `dominant-baseline` and `alignment-baseline` each application/browser will produce
// different results.
//
// For now, resvg simply tries to match Chrome's output and not the mythical SVG spec output.
//
// See `alignment_baseline_shift` method comment for more details.
fn resolveBaseline(span: *const tree.TextSpan, font: *const ResolvedFont, writing_mode: WritingMode) f32 {
    var shift = -resolveBaselineShift(span.baseline_shift, font, span.font_size);

    // TODO: support vertical layout as well
    if (writing_mode == .left_to_right) {
        if (span.alignment_baseline == .auto or span.alignment_baseline == .baseline) {
            shift += font.dominantBaselineShift(span.dominant_baseline, span.font_size);
        } else {
            shift += font.alignmentBaselineShift(span.alignment_baseline, span.font_size);
        }
    }

    return shift;
}

fn resolveBaselineShift(baselines: []const tree.BaselineShift, font: *const ResolvedFont, font_size: f32) f32 {
    var shift: f32 = 0.0;
    var i: usize = baselines.len;
    while (i > 0) {
        i -= 1;
        switch (baselines[i]) {
            .baseline => {},
            .subscript => shift -= font.subscriptOffset(font_size),
            .superscript => shift += font.superscriptOffset(font_size),
            .number => |n| shift += n,
        }
    }
    return shift;
}

fn resolveClustersPositionsPath(
    arena: Allocator,
    text: *const tree.Text,
    chunk: *const tree.TextChunk,
    char_offset: usize,
    path: *tree.TextPath,
    writing_mode: WritingMode,
    fonts: *const FontCache,
    clusters: []GlyphCluster,
) Allocator.Error!Pos {
    var last_x: f32 = 0.0;
    var last_y: f32 = 0.0;

    const rel = try resolveRelativeShifts(arena, text, char_offset, clusters);

    // In the text path mode, chunk's x/y coordinates provide an additional offset along the path.
    // The X coordinate is used in a horizontal mode, and Y in vertical.
    const chunk_offset: f32 = switch (writing_mode) {
        .left_to_right => chunk.x orelse 0.0,
        .top_to_bottom => chunk.y orelse 0.0,
    };

    const start_offset = chunk_offset + path.start_offset + processAnchor(chunk.anchor, clustersLength(clusters));

    const normals = try collectNormals(arena, text, clusters, rel.shifts, path.path, start_offset);
    for (clusters, normals, rel.shifts) |*cluster, normal_opt, shift| {
        const normal = normal_opt orelse {
            // Hide clusters that are outside the text path.
            cluster.visible = false;
            continue;
        };
        const x = normal.x;
        const y = normal.y;
        const angle = normal.angle;
        const dy = shift.y;

        // We have to break a decoration line for each cluster during text-on-path.
        cluster.has_relative_shift = true;

        const orig_ts = cluster.transform;

        // Clusters should be rotated by the x-midpoint x baseline position.
        const half_width = cluster.width / 2.0;
        cluster.transform = .identity;
        cluster.transform = cluster.transform.preTranslate(x - half_width, y);
        cluster.transform = cluster.transform.preRotateAt(angle, half_width, 0.0);

        const cp = char_offset + cluster.char_idx;

        const span = &chunk.spans.items[cluster.span_idx];
        const baseline_shift: f32 = if (fonts.resolvedFor(&span.font)) |font|
            -resolveBaseline(span, font, writing_mode)
        else
            0.0;

        // Shift only by `dy` since we already applied `dx`
        // during offset along the path calculation.
        if (!approxZero(dy) or !approxZero(baseline_shift)) {
            cluster.transform = cluster.transform.preTranslate(0.0, dy - baseline_shift);
        }

        if (angleAt(text.rotate, cp)) |rot| {
            if (!approxZero(rot)) {
                cluster.transform = cluster.transform.preRotate(rot);
            }
        }

        // The possible `lengthAdjust` transform should be applied after text-on-path positioning.
        cluster.transform = cluster.transform.preConcat(orig_ts);

        last_x = x + cluster.advance;
        last_y = y;
    }

    return .{ .x = last_x, .y = last_y };
}

fn processAnchor(a: tree.TextAnchor, text_width: f32) f32 {
    return switch (a) {
        .start => 0.0, // Nothing.
        .middle => -text_width / 2.0,
        .end => -text_width,
    };
}

fn collectNormals(
    arena: Allocator,
    text: *const tree.Text,
    clusters: []const GlyphCluster,
    shifts: []const Shift,
    path: *const pathlib.Path,
    offset: f32,
) Allocator.Error![]?PathNormal {
    var offsets: std.ArrayList(f64) = .empty;
    var normals: std.ArrayList(?PathNormal) = .empty;
    {
        var advance = offset;
        for (clusters, shifts) |cluster, shift| {
            // Clusters should be rotated by the x-midpoint x baseline position.
            const half_width = cluster.width / 2.0;

            const off = advance + shift.x + half_width;

            // Clusters outside the path have no normals.
            if (off < 0.0) {
                try normals.append(arena, null);
            }

            try offsets.append(arena, @floatCast(off));
            advance += cluster.advance;
        }
    }

    if (path.points.len == 0) {
        // A path with no points has nothing to put text on.
        for (0..offsets.items.len - normals.items.len) |_| try normals.append(arena, null);
        return normals.items;
    }

    var prev_mx: f32 = path.points[0].x;
    var prev_my: f32 = path.points[0].y;
    var prev_x: f32 = prev_mx;
    var prev_y: f32 = prev_my;

    var length: f64 = 0.0;
    var it = path.segments();
    while (it.next()) |seg| {
        const curve: KCubic = switch (seg) {
            .move_to => |p| {
                prev_mx = p.x;
                prev_my = p.y;
                prev_x = p.x;
                prev_y = p.y;
                continue;
            },
            .line_to => |p| createCurveFromLine(prev_x, prev_y, p.x, p.y),
            .quad_to => |pts| (KQuad{
                .p0 = .{ .x = @floatCast(prev_x), .y = @floatCast(prev_y) },
                .p1 = .{ .x = @floatCast(pts[0].x), .y = @floatCast(pts[0].y) },
                .p2 = .{ .x = @floatCast(pts[1].x), .y = @floatCast(pts[1].y) },
            }).raise(),
            .cubic_to => |pts| KCubic{
                .p0 = .{ .x = @floatCast(prev_x), .y = @floatCast(prev_y) },
                .p1 = .{ .x = @floatCast(pts[0].x), .y = @floatCast(pts[0].y) },
                .p2 = .{ .x = @floatCast(pts[1].x), .y = @floatCast(pts[1].y) },
                .p3 = .{ .x = @floatCast(pts[2].x), .y = @floatCast(pts[2].y) },
            },
            .close => createCurveFromLine(prev_x, prev_y, prev_mx, prev_my),
        };

        // Accuracy depends on a current scale.
        // When we have a tiny path scaled by a large value,
        // we have to increase out accuracy accordingly.
        const sc = scaleOf(text.abs_transform);
        // 1.0 acts as a threshold to prevent division by 0 and/or low accuracy.
        const base_arclen_accuracy: f32 = 0.05;
        const arclen_accuracy_f32: f32 = base_arclen_accuracy / std.math.clamp(@sqrt(sc[0] * sc[1]), 1.0, 1e6);
        const arclen_accuracy: f64 = arclen_accuracy_f32;

        const curve_len = arclenCubic(curve, arclen_accuracy);

        const start = normals.items.len;
        for (offsets.items[start..]) |off| {
            if (off >= length and off <= length + curve_len) {
                var t = invArclenCubic(curve, off - length, arclen_accuracy);
                // some rounding error may occur, so we give offset a little tolerance
                t = std.math.clamp(t, 0.0, 1.0);

                const pos = evalCubic(curve, t);
                const d = evalQuad(derivCubic(curve), t);
                // tangent
                const tx = -d.y;
                const ty = d.x;
                const angle = std.math.atan2(ty, tx) * (180.0 / std.math.pi) - 90.0;

                try normals.append(arena, .{
                    .x = @floatCast(pos.x),
                    .y = @floatCast(pos.y),
                    .angle = @floatCast(angle),
                });

                if (normals.items.len == offsets.items.len) break;
            }
        }

        length += curve_len;
        prev_x = @floatCast(curve.p3.x);
        prev_y = @floatCast(curve.p3.y);
    }

    // If path ended and we still have unresolved normals - set them to `None`.
    for (0..offsets.items.len - normals.items.len) |_| try normals.append(arena, null);

    return normals.items;
}

/// The scale factors of a transform, as tiny-skia's `get_scale`.
fn scaleOf(ts: Transform) [2]f32 {
    const x_scale = @sqrt(ts.sx * ts.sx + ts.kx * ts.kx);
    const y_scale = @sqrt(ts.ky * ts.ky + ts.sy * ts.sy);
    return .{ x_scale, y_scale };
}

// ---- Shaping. ----

/// The style, font and shape options of the text, over the chunk's bytes.
fn spanShapeOptions(arena: Allocator, span: *const tree.TextSpan) Allocator.Error!ShapeOptions {
    var features: std.ArrayList(tree.FontFeature) = .empty;
    if (span.small_caps) {
        try features.append(arena, .{ .tag = "smcp".*, .value = 1 });
    }
    if (!span.apply_kerning) {
        try features.append(arena, .{ .tag = "kern".*, .value = 0 });
    }
    for (span.font_features) |f| {
        // A value that does not fit a u16 becomes the largest one, as usvg does.
        const value: u32 = std.math.cast(u16, f.value) orelse std.math.maxInt(u16);
        try features.append(arena, .{ .tag = f.tag, .value = value });
    }

    const font_size = span.font_size;
    const variations = try cache.withOpticalSizing(arena, span.font.variations, span.font_optical_sizing, font_size);

    return .{ .font_size = font_size, .features = features.items, .variations = variations };
}

/// The number of characters of a UTF-8 string.
fn charCount(s: []const u8) usize {
    var n: usize = 0;
    for (s) |b| {
        if (b & 0xC0 != 0x80) n += 1;
    }
    return n;
}

const Decoded = struct { c: u21, len: usize };

/// The character at byte `i` and its length. Bad UTF-8 reads as U+FFFD.
fn decodeChar(text: []const u8, i: usize) Decoded {
    const len = std.unicode.utf8ByteSequenceLength(text[i]) catch return .{ .c = 0xFFFD, .len = 1 };
    if (i + len > text.len) return .{ .c = 0xFFFD, .len = 1 };
    const c = std.unicode.utf8Decode(text[i .. i + len]) catch return .{ .c = 0xFFFD, .len = 1 };
    return .{ .c = c, .len = len };
}

/// Default_Ignorable_Code_Point (DerivedCoreProperties.txt): characters that
/// shape to nothing by default, so they count as covered by any font.
fn isDefaultIgnorable(c: u21) bool {
    return switch (c) {
        0x00AD, 0x034F, 0x061C, 0x115F...0x1160, 0x17B4...0x17B5, 0x180B...0x180F => true,
        0x200B...0x200F, 0x202A...0x202E, 0x2060...0x206F, 0x3164, 0xFE00...0xFE0F => true,
        0xFEFF, 0xFFA0, 0xFFF0...0xFFF8, 0x1BCA0...0x1BCA3, 0x1D173...0x1D17A => true,
        0xE0000...0xE0FFF => true,
        else => false,
    };
}

fn covers(fonts: *const FontCache, font: *const ResolvedFont, c: u21) bool {
    if (isDefaultIgnorable(c)) return true;
    const loaded = fonts.get(font.key) orelse return false;
    return loaded.font.glyphIndex(c) != null;
}

/// Whether a font without the character makes a difference: not for controls
/// and for what is invisible anyway, but for the few of those that HarfBuzz
/// takes from the font.
fn needsFont(c: u21) bool {
    return switch (c) {
        0x115F, 0x1160, 0x3164, 0xFFA0, 0x1BCA0...0x1BCA3 => true,
        0...0x1F, 0x7F...0x9F, 0x2028, 0x2029 => false,
        else => !isDefaultIgnorable(c),
    };
}

/// How much of a grapheme cluster a font has: `covered` of `total`.
const Coverage = struct {
    covered: usize,
    total: usize,

    fn isComplete(self: Coverage) bool {
        return self.covered >= self.total;
    }

    fn betterThan(self: Coverage, other: Coverage) bool {
        if (self.isComplete() or other.isComplete()) return !other.isComplete();
        return self.covered * other.total > other.covered * self.total;
    }

    fn of(fonts: *const FontCache, font: *const ResolvedFont, cluster: []const u21) Coverage {
        var best = ofChars(fonts, font, cluster);
        if (best.isComplete()) return best;
        // The font may have the same thing composed, or in two parts.
        const unicode = harfbuzz.hb_unicode_funcs_get_default();
        var parts: [2]u32 = undefined;
        if (cluster.len == 1 and harfbuzz.hb_unicode_decompose(unicode, cluster[0], &parts[0], &parts[1]) != 0 and parts[1] != 0) {
            const other = ofChars(fonts, font, &.{ @intCast(parts[0]), @intCast(parts[1]) });
            if (other.betterThan(best)) best = other;
        }
        if (cluster.len == 2 and harfbuzz.hb_unicode_compose(unicode, cluster[0], cluster[1], &parts[0]) != 0) {
            const other = ofChars(fonts, font, &.{@intCast(parts[0])});
            if (other.betterThan(best)) best = other;
        }
        return best;
    }

    fn ofChars(fonts: *const FontCache, font: *const ResolvedFont, chars: []const u21) Coverage {
        var self: Coverage = .{ .covered = 0, .total = 0 };
        for (chars) |c| {
            if (!needsFont(c)) continue;
            self.total += 1;
            // HarfBuzz draws these with another character's glyph if it must.
            const stand_in: ?u21 = switch (c) {
                0xA0, 0x2000...0x200A, 0x202F, 0x205F => ' ',
                0x2011 => 0x2010,
                else => null,
            };
            if (covers(fonts, font, c) or (stand_in != null and covers(fonts, font, stand_in.?))) self.covered += 1;
        }
        return self;
    }
};

/// A font for `c` when the font of the span does not cover it.
fn fallback(arena: Allocator, fonts: *FontCache, resolver: FontResolver, font: *const tree.Font, primary: tree.FontKey, c: u21) Allocator.Error!?*const ResolvedFont {
    for (fonts.fallbacks.items) |*entry| {
        if (!entry.font.eql(font.*)) continue;
        if (entry.chars.get(c)) |cached| return cached;
        const found = try fallbackUncached(arena, fonts, resolver, font, primary, c);
        try entry.chars.put(arena, c, found);
        return found;
    }

    const found = try fallbackUncached(arena, fonts, resolver, font, primary, c);
    var chars: std.AutoHashMapUnmanaged(u21, ?*const ResolvedFont) = .empty;
    try chars.put(arena, c, found);
    try fonts.fallbacks.append(arena, .{ .font = font.*, .chars = chars });
    return found;
}

fn fallbackUncached(arena: Allocator, fonts: *FontCache, resolver: FontResolver, font: *const tree.Font, primary: tree.FontKey, c: u21) Allocator.Error!?*const ResolvedFont {
    const used = [_]tree.FontKey{primary};
    const key = resolver.selectFallback(c, font, &used) orelse return null;
    if (key == primary) return null;
    return resolveFont(arena, key, font.variations, resolver, fonts);
}

/// The font for a grapheme cluster: the span's own when it has all of it,
/// otherwise the one of the fallbacks for the missing characters that has most.
fn chooseFont(
    arena: Allocator,
    fonts: *FontCache,
    resolver: FontResolver,
    span: *const tree.TextSpan,
    primary_opt: ?*const ResolvedFont,
    default_font: *const ResolvedFont,
    cluster: []const u21,
) Allocator.Error!*const ResolvedFont {
    // Text whose font failed to resolve is not rendered and only contributes advances.
    const primary = primary_opt orelse return default_font;
    var best = primary;
    var best_coverage = Coverage.of(fonts, primary, cluster);
    if (best_coverage.isComplete()) return best;

    for (cluster) |c| {
        if (!needsFont(c) or covers(fonts, primary, c)) continue;
        const other = (try fallback(arena, fonts, resolver, &span.font, primary.key, c)) orelse continue;
        const coverage = Coverage.of(fonts, other, cluster);
        if (coverage.betterThan(best_coverage)) {
            best = other;
            best_coverage = coverage;
            if (coverage.isComplete()) break;
        }
    }
    return best;
}

fn roundToNonZeroU16(v: f32) ?u16 {
    const i = std.math.lossyCast(i32, @round(v));
    const u = std.math.cast(u16, i) orelse return null;
    if (u == 0) return null;
    return u;
}

/// Opens the font at `key` and works out the metrics used for layout.
fn resolveFont(arena: Allocator, key: tree.FontKey, variations: []const tree.FontVariation, resolver: FontResolver, fonts: *FontCache) Allocator.Error!?*const ResolvedFont {
    const loaded = (try fonts.load(arena, key, resolver)) orelse return null;
    const inst = try loaded.instance(arena, variations);
    const font = &inst.font;

    // Reject fonts with an out-of-range unitsPerEm, like `ttf-parser` did.
    const upem_raw = font.units_per_em;
    if (upem_raw < 16 or upem_raw > 16384) return null;
    const units_per_em: u16 = upem_raw;
    const upem_i16: i16 = @intCast(units_per_em);

    const ascent: f32 = font.ascent;
    const descent: f32 = font.descent;

    const x_height: u16 = blk: {
        if (font.x_height) |x| {
            if (x > 0.0) {
                if (roundToNonZeroU16(x)) |h| break :blk h;
            }
        }
        // If not set - fallback to height * 45%.
        // 45% is what Firefox uses.
        break :blk roundToNonZeroU16((ascent - descent) * 0.45) orelse return null;
    };

    const line_through_position: i16 = if (font.strikeout) |m|
        std.math.lossyCast(i16, @round(m.position))
    else
        @divTrunc(@as(i16, @bitCast(x_height)), 2);

    var underline_position: i16 = undefined;
    var underline_thickness: u16 = undefined;
    if (font.underline) |m| {
        underline_thickness = roundToNonZeroU16(m.thickness) orelse units_per_em / 12;
        underline_position = std.math.lossyCast(i16, @round(m.position));
    } else {
        underline_position = @divTrunc(-upem_i16, 9);
        underline_thickness = units_per_em / 12;
    }

    // The defaults from CSS Inline 3: one fifth of the font size for `sub`, one third for `super`.
    const upem_f: f32 = @floatFromInt(units_per_em);
    const subscript_offset: i16 = if (font.subscript) |m|
        std.math.lossyCast(i16, @round(m.y_offset))
    else
        std.math.lossyCast(i16, @round(upem_f / 5.0));
    const superscript_offset: i16 = if (font.superscript) |m|
        std.math.lossyCast(i16, @round(m.y_offset))
    else
        std.math.lossyCast(i16, @round(upem_f / 3.0));

    const resolved = try arena.create(ResolvedFont);
    resolved.* = .{
        .key = key,
        .units_per_em = units_per_em,
        .ascent = std.math.lossyCast(i16, @round(ascent)),
        .descent = std.math.lossyCast(i16, @round(descent)),
        .x_height = x_height,
        .underline_position = underline_position,
        .underline_thickness = underline_thickness,
        .line_through_position = line_through_position,
        .subscript_offset = subscript_offset,
        .superscript_offset = superscript_offset,
    };
    return resolved;
}

/// Shapes the chunk into clusters, in visual order, with their fonts and
/// positions relative to the start of the chunk.
fn processChunk(arena: Allocator, chunk: *const tree.TextChunk, resolver: FontResolver, fonts: *FontCache, ctx: *ShapingContext) Allocator.Error![]GlyphCluster {
    _ = ctx;
    const text = chunk.text.items;
    if (text.len == 0) return &.{};

    const span_count = chunk.spans.items.len;
    const span_resolved = try arena.alloc(?*const ResolvedFont, span_count);
    var default_font: ?*const ResolvedFont = null;
    for (chunk.spans.items, span_resolved) |*span, *slot| {
        slot.* = fonts.resolvedFor(&span.font);
        if (default_font == null) default_font = slot.*;
    }
    const fallback_font = default_font orelse return &.{};

    if (span_count > std.math.maxInt(u16)) {
        log.warn("Text chunks with more than 65536 spans are not supported.", .{});
        return &.{};
    }

    // Spans with the same options share an item, as in Parley.
    const span_options = try arena.alloc(ShapeOptions, span_count);
    for (chunk.spans.items, span_options) |*span, *slot| {
        slot.* = try spanShapeOptions(arena, span);
    }
    const span_item = try arena.alloc(usize, span_count);
    var item_count: usize = 0;
    for (span_options, 0..) |options, i| {
        if (i == 0 or !options.eql(span_options[i - 1])) item_count += 1;
        span_item[i] = item_count - 1;
    }
    const item_options = try arena.alloc(ShapeOptions, item_count);
    for (span_options, 0..) |options, i| {
        item_options[span_item[i]] = options;
    }

    // The span of each byte, and the character that starts at each byte.
    const style_at = try arena.alloc(u32, text.len);
    @memset(style_at, 0);
    for (chunk.spans.items, 0..) |span, idx| {
        if (span.start > span.end or span.end > text.len) continue;
        @memset(style_at[span.start..span.end], @intCast(idx));
    }
    const info = try shaper.analyze(arena, text, .ltr);
    const count = info.cps.len;
    const char_index = try arena.alloc(usize, text.len + 1);
    for (info.starts, 0..) |start, c| {
        const end = if (c + 1 < count) info.starts[c + 1] else text.len;
        @memset(char_index[start..end], c);
    }
    char_index[text.len] = count;
    const at = Chars{ .text = text, .info = info, .index = char_index, .style = style_at };

    // Runs: the same options, level and script, and then the same font. Direction and script come
    // from the text as a whole, so a change of font does not disturb the order.
    var atoms: std.ArrayList(Atom) = .empty;
    var run_first: usize = 0;
    var run_font: ?*const ResolvedFont = null;
    var c: usize = 0;
    while (c < count) {
        const span_idx = style_at[info.starts[c]];
        var c_end = c + 1;
        while (c_end < count and !info.graphemes[c_end] and at.sameItem(span_item, c, c_end)) c_end += 1;
        const font = try chooseFont(arena, fonts, resolver, &chunk.spans.items[span_idx], span_resolved[span_idx], fallback_font, info.cps[c..c_end]);
        if (run_font) |cur| {
            if (cur.key != font.key or !at.sameItem(span_item, run_first, c)) {
                try shapeAtoms(arena, &atoms, at, run_first, c, cur, item_options[span_item[style_at[info.starts[run_first]]]], fonts);
                run_first = c;
                run_font = font;
            }
        } else run_font = font;
        c = c_end;
    }
    if (run_font) |cur| try shapeAtoms(arena, &atoms, at, run_first, count, cur, item_options[span_item[style_at[info.starts[run_first]]]], fonts);

    // UAX #9 L1: whitespace at the end of a line takes the paragraph level.
    // The base direction is left-to-right, so the paragraph level is 0.
    const paragraph_level: u8 = 0;
    var k = atoms.items.len;
    while (k > 0) {
        k -= 1;
        if (!allResetAtLineEnd(atoms.items[k].text)) break;
        atoms.items[k].level = paragraph_level;
    }
    reorderVisually(atoms.items);

    const clusters = try arena.alloc(GlyphCluster, atoms.items.len);
    for (atoms.items, clusters) |atom, *slot| slot.* = atom.cluster;
    return clusters;
}

/// Parley's `is_reset_at_line_end`: the bidi classes that UAX #9 L1 resets
/// to the paragraph level at the end of a line.
fn resetsAtLineEnd(c: u21) bool {
    return switch (bidi.classOf(c)) {
        .LRI, .RLI, .FSI, .PDI, .WS, .S, .B, .LRE, .LRO, .RLE, .RLO, .PDF, .BN => true,
        else => false,
    };
}

fn allResetAtLineEnd(text: []const u8) bool {
    var i: usize = 0;
    while (i < text.len) {
        const d = decodeChar(text, i);
        if (!resetsAtLineEnd(d.c)) return false;
        i += d.len;
    }
    return true;
}

/// A chunk's text and what is known of its characters.
const Chars = struct {
    text: []const u8,
    info: shaper.Analysis,
    /// The character each byte belongs to.
    index: []const usize,
    /// The span each byte belongs to.
    style: []const u32,

    fn byte(self: Chars, char: usize) usize {
        return if (char < self.info.starts.len) self.info.starts[char] else self.text.len;
    }

    fn sameItem(self: Chars, span_item: []const usize, a: usize, b: usize) bool {
        return self.info.levels[a] == self.info.levels[b] and self.info.scripts[a] == self.info.scripts[b] and
            span_item[self.style[self.byte(a)]] == span_item[self.style[self.byte(b)]];
    }
};

/// Shapes the characters from `first` to `end` and adds them to `atoms` in
/// logical order. An atom is the least that can be placed on its own: it
/// starts where both a grapheme cluster and a cluster of the shaper do.
fn shapeAtoms(
    arena: Allocator,
    atoms: *std.ArrayList(Atom),
    at: Chars,
    first: usize,
    end: usize,
    font: *const ResolvedFont,
    options: ShapeOptions,
    fonts: *FontCache,
) Allocator.Error!void {
    const loaded = fonts.get(font.key) orelse return;
    const inst = try loaded.instance(arena, options.variations);
    const level = at.info.levels[first];
    const run = try shaper.shapeOne(arena, at.text, at.byte(first), at.byte(end), level, at.info.scripts[first], .{
        .font = &inst.font,
        .features = options.features,
    });
    // Shaper advances and offsets are in font units.
    const scale = options.font_size / @as(f32, @floatFromInt(font.units_per_em));

    // Where the shaper's clusters start.
    const shaped = try arena.alloc(bool, end - first);
    @memset(shaped, false);
    for (run.glyphs) |glyph| shaped[at.index[glyph.cluster] - first] = true;

    // Glyphs come from left to right, so those of right-to-left text start with the last cluster.
    var next: usize = if (run.rtl) run.glyphs.len else 0;
    var a = first;
    while (a < end) {
        var b = a + 1;
        while (b < end and !(at.info.graphemes[b] and shaped[b - first])) b += 1;
        const byte_end = at.byte(b);
        var from = next;
        var to = next;
        if (run.rtl) {
            while (from > 0 and run.glyphs[from - 1].cluster < byte_end) from -= 1;
            next = from;
        } else {
            while (to < run.glyphs.len and run.glyphs[to].cluster < byte_end) to += 1;
            next = to;
        }
        if (from < to) {
            const start = at.byte(a);
            try atoms.append(arena, .{
                .cluster = try formGlyphCluster(arena, run.glyphs[from..to], font, at, shaped, first, b, a, at.style[start], options.font_size, scale),
                .text = at.text[start..byte_end],
                .level = level,
            });
        }
        a = b;
    }
}

/// One cluster of the characters from `char_idx` to `end`, in a run that
/// starts at `run_first`.
fn formGlyphCluster(
    arena: Allocator,
    glyphs: []const shaper.Glyph,
    font: *const ResolvedFont,
    at: Chars,
    shaped: []const bool,
    run_first: usize,
    end: usize,
    char_idx: usize,
    span_idx: usize,
    font_size: f32,
    scale: f32,
) Allocator.Error!GlyphCluster {
    var x: f32 = 0.0;
    var width: f32 = 0.0;
    var advance: f32 = 0.0;

    const positioned = try arena.alloc(PositionedGlyph, glyphs.len);
    var missing = false;
    for (glyphs, positioned, 0..) |glyph, *pg, gi| {
        const glyph_advance = glyph.x_advance * scale;
        if (glyph.id == 0) missing = true;

        // The first glyph of each of the shaper's clusters carries its text.
        var text: []const u8 = "";
        if (gi == 0 or glyphs[gi - 1].cluster != glyph.cluster) {
            var stop = at.index[glyph.cluster] + 1;
            while (stop < end and !shaped[stop - run_first]) stop += 1;
            text = at.text[glyph.cluster..at.byte(stop)];
        }

        pg.* = .{
            // Fonts count upwards, and the picture downwards.
            .glyph_ts = .fromTranslate(x + glyph.x_offset * scale, -glyph.y_offset * scale),
            .units_per_em = font.units_per_em,
            .font_size = font_size,
            .font = font.key,
            .text = text,
            .id = glyph.id,
        };

        x += glyph_advance;
        advance += glyph_advance;
        width = @max(width, glyph_advance);
    }
    if (missing) {
        log.warn("No fonts with glyphs for '{s}' were found.", .{at.text[at.byte(char_idx)..at.byte(end)]});
    }

    return .{
        .char_idx = char_idx,
        .span_idx = span_idx,
        .codepoint = at.info.cps[char_idx],
        .width = width,
        .advance = advance,
        .text_length_spacing = 0.0,
        .ascent = font.ascentAt(font_size),
        .descent = font.descentAt(font_size),
        .has_relative_shift = false,
        .transform = .identity,
        .path_transform = .identity,
        .glyphs = positioned,
        .visible = true,
    };
}

/// UAX #9 L2: https://www.unicode.org/reports/tr9/#L2
fn reorderVisually(items: []Atom) void {
    if (items.len == 0) return;
    var highest: u8 = 0;
    var lowest_odd: ?u8 = null;
    for (items) |item| {
        highest = @max(highest, item.level);
        if (item.level % 2 == 1) {
            lowest_odd = if (lowest_odd) |v| @min(v, item.level) else item.level;
        }
    }
    const low = lowest_odd orelse return;

    var min_level: i32 = highest;
    while (min_level >= low) : (min_level -= 1) {
        var i: usize = 0;
        while (i < items.len) {
            if (@as(i32, items[i].level) < min_level) {
                i += 1;
                continue;
            }

            const start = i;
            while (i < items.len and @as(i32, items[i].level) >= min_level) {
                i += 1;
            }
            std.mem.reverse(Atom, items[start..i]);
        }
    }
}

// ---- Clusters after shaping. ----

fn applyLengthAdjust(arena: Allocator, chunk: *const tree.TextChunk, clusters: []GlyphCluster) Allocator.Error!void {
    const is_horizontal = chunk.text_flow == .linear;

    for (chunk.spans.items, 0..) |span, span_idx| {
        const target_width = span.text_length orelse continue;

        var width: f32 = 0.0;
        var cluster_indexes: std.ArrayList(usize) = .empty;
        for (clusters, 0..) |cluster, i| {
            if (cluster.span_idx == span_idx) try cluster_indexes.append(arena, i);
        }

        for (cluster_indexes.items) |i| {
            // Use the original cluster `width` and not `advance`.
            // This method essentially discards any `word-spacing` and `letter-spacing`.
            width += clusters[i].width;
        }

        if (cluster_indexes.items.len == 0) continue;

        if (span.length_adjust == .spacing) {
            const factor: f32 = if (cluster_indexes.items.len > 1)
                (target_width - width) / @as(f32, @floatFromInt(cluster_indexes.items.len - 1))
            else
                0.0;

            for (cluster_indexes.items) |i| {
                clusters[i].advance = clusters[i].width + factor;
                clusters[i].text_length_spacing = factor;
            }
        } else {
            const factor = target_width / width;
            // Prevent multiplying by zero.
            if (factor < 0.001) continue;

            for (cluster_indexes.items) |i| {
                clusters[i].transform = clusters[i].transform.preScale(factor, 1.0);

                // Technically just a hack to support the current text-on-path algorithm.
                if (!is_horizontal) {
                    clusters[i].advance *= factor;
                    clusters[i].width *= factor;
                }
            }
        }
    }
}

/// Rotates clusters according to
/// [Unicode Vertical_Orientation Property](https://www.unicode.org/reports/tr50/tr50-19.html).
fn applyWritingMode(writing_mode: WritingMode, clusters: []GlyphCluster) void {
    if (writing_mode != .top_to_bottom) return;

    for (clusters) |*cluster| {
        const orientation = vo.charOrientation(cluster.codepoint);
        if (orientation == .upright) {
            var ts: Transform = .identity;
            // Position glyph in the center of vertical axis.
            ts = ts.preTranslate(0.0, (cluster.ascent + cluster.descent) / 2.0);
            // Rotate by 90 degrees in the center.
            ts = ts.preRotateAt(
                -90.0,
                cluster.width / 2.0,
                -(cluster.ascent + cluster.descent) / 2.0,
            );

            cluster.path_transform = ts;

            // Move "baseline" to the middle and make height equal to width.
            cluster.ascent = cluster.width / 2.0;
            cluster.descent = -cluster.width / 2.0;
        } else {
            // Could not find a spec that explains this,
            // but this is how other applications are shifting the "rotated" characters
            // in the top-to-bottom mode.
            cluster.transform = cluster.transform.preTranslate(0.0, (cluster.ascent + cluster.descent) / 2.0);
        }
    }
}

/// Applies the `letter-spacing` property to a text chunk clusters.
///
/// [In the CSS spec](https://www.w3.org/TR/css-text-3/#letter-spacing-property).
fn applyLetterSpacing(chunk: *const tree.TextChunk, clusters: []GlyphCluster) void {
    // At least one span should have a non-zero spacing.
    var any = false;
    for (chunk.spans.items) |span| {
        if (!approxZero(span.letter_spacing)) any = true;
    }
    if (!any) return;

    const num_clusters = clusters.len;
    for (clusters, 0..) |*cluster, i| {
        // Spacing must be applied only to characters that belongs to the script
        // that supports spacing.
        // We are checking only the first code point, since it should be enough.
        // https://www.w3.org/TR/css-text-3/#cursive-tracking
        const s = script.scriptOf(cluster.codepoint);
        if (scriptSupportsLetterSpacing(s)) {
            const span = &chunk.spans.items[cluster.span_idx];
            // A space after the last cluster should be ignored,
            // since it affects the bbox and text alignment.
            if (i != num_clusters - 1) {
                cluster.advance += span.letter_spacing;
            }

            // If the cluster advance became negative - clear it.
            // This is an UB so we can do whatever we want, and we mimic Chrome's behavior.
            if (!path_scalar.isValidLength(cluster.advance)) {
                cluster.width = 0.0;
                cluster.advance = 0.0;
                cluster.glyphs = &.{};
            }
        }
    }
}

/// Applies the `word-spacing` property to a text chunk clusters.
///
/// [In the CSS spec](https://www.w3.org/TR/css-text-3/#propdef-word-spacing).
fn applyWordSpacing(chunk: *const tree.TextChunk, clusters: []GlyphCluster) void {
    // At least one span should have a non-zero spacing.
    var any = false;
    for (chunk.spans.items) |span| {
        if (!approxZero(span.word_spacing)) any = true;
    }
    if (!any) return;

    for (clusters) |*cluster| {
        if (isWordSeparatorCharacter(cluster.codepoint)) {
            // Technically, word spacing 'should be applied half on each
            // side of the character', but it doesn't affect us in any way,
            // so we are ignoring this.
            cluster.advance += chunk.spans.items[cluster.span_idx].word_spacing;

            // After word spacing, `advance` can be negative.
        }
    }
}

/// Checks that selected script supports letter spacing.
///
/// [In the CSS spec](https://www.w3.org/TR/css-text-3/#cursive-tracking).
///
/// The list itself is from: https://github.com/harfbuzz/harfbuzz/issues/64
/// A four-letter OpenType tag as the number `script.Script` holds.
fn tagOf(comptime t: *const [4]u8) script.Script {
    return (@as(u32, t[0]) << 24) | (@as(u32, t[1]) << 16) | (@as(u32, t[2]) << 8) | @as(u32, t[3]);
}

fn scriptSupportsLetterSpacing(s: script.Script) bool {
    // The scripts of the list, as the OpenType tags that `script.scriptOf` gives.
    const no_spacing = [_]script.Script{
        tagOf("Arab"), // Arabic
        tagOf("Syrc"), // Syriac
        tagOf("Nkoo"), // Nko
        tagOf("Mani"), // Manichaean
        tagOf("Phlp"), // Psalter_Pahlavi
        tagOf("Mand"), // Mandaic
        tagOf("Mong"), // Mongolian
        tagOf("Phag"), // Phags_Pa
        tagOf("Deva"), // Devanagari
        tagOf("Beng"), // Bengali
        tagOf("Guru"), // Gurmukhi
        tagOf("Modi"), // Modi
        tagOf("Shrd"), // Sharada
        tagOf("Sylo"), // Syloti_Nagri
        tagOf("Tirh"), // Tirhuta
        tagOf("Ogam"), // Ogham
    };
    for (no_spacing) |t| {
        if (s == t) return false;
    }
    return true;
}

/// Checks that the selected character is a word separator.
///
/// According to: https://www.w3.org/TR/css-text-3/#word-separator
fn isWordSeparatorCharacter(c: u21) bool {
    return switch (c) {
        0x0020, 0x00A0, 0x1361, 0x010100, 0x010101, 0x01039F, 0x01091F => true,
        else => false,
    };
}

// ---- Kurbo, as far as text on a path needs it. ----
//
// Port of kurbo's `CubicBez`, `QuadBez`, `Line` and their arc length and
// inverse arc length, in f64 like kurbo.

const KPoint = struct {
    x: f64,
    y: f64,

    fn add(a: KPoint, b: KPoint) KPoint {
        return .{ .x = a.x + b.x, .y = a.y + b.y };
    }

    fn sub(a: KPoint, b: KPoint) KPoint {
        return .{ .x = a.x - b.x, .y = a.y - b.y };
    }

    fn scale(a: KPoint, s: f64) KPoint {
        return .{ .x = a.x * s, .y = a.y * s };
    }

    fn dot(a: KPoint, b: KPoint) f64 {
        return a.x * b.x + a.y * b.y;
    }

    fn hypot2(a: KPoint) f64 {
        return a.dot(a);
    }

    fn hypot(a: KPoint) f64 {
        return @sqrt(a.hypot2());
    }

    fn lerp(a: KPoint, b: KPoint, t: f64) KPoint {
        return a.add(b.sub(a).scale(t));
    }
};

const KCubic = struct {
    p0: KPoint,
    p1: KPoint,
    p2: KPoint,
    p3: KPoint,
};

const KQuad = struct {
    p0: KPoint,
    p1: KPoint,
    p2: KPoint,

    /// Raise the order by 1.
    fn raise(self: KQuad) KCubic {
        return .{
            .p0 = self.p0,
            .p1 = self.p0.add(self.p1.sub(self.p0).scale(2.0 / 3.0)),
            .p2 = self.p2.add(self.p1.sub(self.p2).scale(2.0 / 3.0)),
            .p3 = self.p2,
        };
    }
};

fn createCurveFromLine(px: f32, py: f32, x: f32, y: f32) KCubic {
    const p0: KPoint = .{ .x = @floatCast(px), .y = @floatCast(py) };
    const p3: KPoint = .{ .x = @floatCast(x), .y = @floatCast(y) };
    return .{
        .p0 = p0,
        .p1 = p0.lerp(p3, 0.33),
        .p2 = p0.lerp(p3, 0.66),
        .p3 = p3,
    };
}

fn evalCubic(c: KCubic, t: f64) KPoint {
    const mt = 1.0 - t;
    const a = c.p0.scale(mt * mt * mt);
    const inner = c.p2.scale(mt * 3.0).add(c.p3.scale(t));
    const b = c.p1.scale(mt * mt * 3.0).add(inner.scale(t));
    return a.add(b.scale(t));
}

fn evalQuad(q: KQuad, t: f64) KPoint {
    const mt = 1.0 - t;
    const a = q.p0.scale(mt * mt);
    const b = q.p1.scale(mt * 2.0).add(q.p2.scale(t)).scale(t);
    return a.add(b);
}

fn derivCubic(c: KCubic) KQuad {
    return .{
        .p0 = c.p1.sub(c.p0).scale(3.0),
        .p1 = c.p2.sub(c.p1).scale(3.0),
        .p2 = c.p3.sub(c.p2).scale(3.0),
    };
}

fn subsegmentCubic(c: KCubic, t0: f64, t1: f64) KCubic {
    const p0 = evalCubic(c, t0);
    const p3 = evalCubic(c, t1);
    const d = derivCubic(c);
    const scl = (t1 - t0) * (1.0 / 3.0);
    const p1 = p0.add(evalQuad(d, t0).scale(scl));
    const p2 = p3.sub(evalQuad(d, t1).scale(scl));
    return .{ .p0 = p0, .p1 = p1, .p2 = p2, .p3 = p3 };
}

fn subdivideCubic(c: KCubic) struct { KCubic, KCubic } {
    const pm = evalCubic(c, 0.5);
    const a: KCubic = .{
        .p0 = c.p0,
        .p1 = .{ .x = 0.5 * (c.p0.x + c.p1.x), .y = 0.5 * (c.p0.y + c.p1.y) },
        .p2 = c.p0.add(c.p1.scale(2.0)).add(c.p2).scale(0.25),
        .p3 = pm,
    };
    const b: KCubic = .{
        .p0 = pm,
        .p1 = c.p1.add(c.p2.scale(2.0)).add(c.p3).scale(0.25),
        .p2 = .{ .x = 0.5 * (c.p2.x + c.p3.x), .y = 0.5 * (c.p2.y + c.p3.y) },
        .p3 = c.p3,
    };
    return .{ a, b };
}

/// `powi` as compiler-rt computes it, which is what Rust's `powi` calls.
fn powi(x: f64, n: i32) f64 {
    var a = x;
    var b = n;
    var r: f64 = 1.0;
    while (true) {
        if (b & 1 != 0) r *= a;
        b = @divTrunc(b, 2);
        if (b == 0) break;
        a *= a;
    }
    return if (n < 0) 1.0 / r else r;
}

const Coeff = struct { f64, f64 };

const gauss8: [8]Coeff = .{
    .{ 0.3626837833783620, -0.1834346424956498 },
    .{ 0.3626837833783620, 0.1834346424956498 },
    .{ 0.3137066458778873, -0.5255324099163290 },
    .{ 0.3137066458778873, 0.5255324099163290 },
    .{ 0.2223810344533745, -0.7966664774136267 },
    .{ 0.2223810344533745, 0.7966664774136267 },
    .{ 0.1012285362903763, -0.9602898564975363 },
    .{ 0.1012285362903763, 0.9602898564975363 },
};

const gauss8_half: [4]Coeff = .{
    .{ 0.3626837833783620, 0.1834346424956498 },
    .{ 0.3137066458778873, 0.5255324099163290 },
    .{ 0.2223810344533745, 0.7966664774136267 },
    .{ 0.1012285362903763, 0.9602898564975363 },
};

const gauss16_half: [8]Coeff = .{
    .{ 0.1894506104550685, 0.0950125098376374 },
    .{ 0.1826034150449236, 0.2816035507792589 },
    .{ 0.1691565193950025, 0.4580167776572274 },
    .{ 0.1495959888165767, 0.6178762444026438 },
    .{ 0.1246289712555339, 0.7554044083550030 },
    .{ 0.0951585116824928, 0.8656312023878318 },
    .{ 0.0622535239386479, 0.9445750230732326 },
    .{ 0.0271524594117541, 0.9894009349916499 },
};

const gauss24_half: [12]Coeff = .{
    .{ 0.1279381953467522, 0.0640568928626056 },
    .{ 0.1258374563468283, 0.1911188674736163 },
    .{ 0.1216704729278034, 0.3150426796961634 },
    .{ 0.1155056680537256, 0.4337935076260451 },
    .{ 0.1074442701159656, 0.5454214713888396 },
    .{ 0.0976186521041139, 0.6480936519369755 },
    .{ 0.0861901615319533, 0.7401241915785544 },
    .{ 0.0733464814110803, 0.8200019859739029 },
    .{ 0.0592985849154368, 0.8864155270044011 },
    .{ 0.0442774388174198, 0.9382745520027328 },
    .{ 0.0285313886289337, 0.9747285559713095 },
    .{ 0.0123412297999872, 0.9951872199970213 },
};

fn quadratureCore(comptime coeffs: []const Coeff, dm: KPoint, dm1: KPoint, dm2: KPoint) f64 {
    var sum: f64 = 0.0;
    for (coeffs) |c| {
        const wi = c[0];
        const xi = c[1];
        const d = dm.add(dm2.scale(xi * xi));
        const dpx = d.add(dm1.scale(xi)).hypot();
        const dmx = d.sub(dm1.scale(xi)).hypot();
        sum += (@sqrt(2.25) * wi) * (dpx + dmx);
    }
    return sum;
}

fn arclenRec(c: KCubic, accuracy: f64, depth: usize) f64 {
    const d03 = c.p3.sub(c.p0);
    const d01 = c.p1.sub(c.p0);
    const d12 = c.p2.sub(c.p1);
    const d23 = c.p3.sub(c.p2);
    const lp_lc = d01.hypot() + d12.hypot() + d23.hypot() - d03.hypot();
    const dd1 = d12.sub(d01);
    const dd2 = d23.sub(d12);
    // The following values don't have the factor of 3 for first deriv
    const dm = d01.add(d23).scale(0.25).add(d12.scale(0.5)); // first derivative at midpoint
    const dm1 = dd2.add(dd1).scale(0.5); // second derivative at midpoint
    const dm2 = dd2.sub(dd1).scale(0.25); // 0.5 * (third derivative at midpoint)

    var est: f64 = 0.0;
    for (gauss8) |c8| {
        const wi = c8[0];
        const xi = c8[1];
        const d_norm2 = dm.add(dm1.scale(xi)).add(dm2.scale(xi * xi)).hypot2();
        const dd_norm2 = dm1.add(dm2.scale(2.0 * xi)).hypot2();
        est += wi * (dd_norm2 / d_norm2);
    }
    const est_gauss8_error = @min(powi(est, 3) * 2.5e-6, 3e-2) * lp_lc;
    if (est_gauss8_error < accuracy) {
        return quadratureCore(&gauss8_half, dm, dm1, dm2);
    }
    const est_gauss16_error = @min(powi(est, 6) * 1.5e-11, 9e-3) * lp_lc;
    if (est_gauss16_error < accuracy) {
        return quadratureCore(&gauss16_half, dm, dm1, dm2);
    }
    const est_gauss24_error = @min(powi(est, 9) * 3.5e-16, 3.5e-3) * lp_lc;
    if (est_gauss24_error < accuracy or depth >= 20) {
        return quadratureCore(&gauss24_half, dm, dm1, dm2);
    }
    const halves = subdivideCubic(c);
    return arclenRec(halves[0], accuracy * 0.5, depth + 1) + arclenRec(halves[1], accuracy * 0.5, depth + 1);
}

fn arclenCubic(c: KCubic, accuracy: f64) f64 {
    return arclenRec(c, accuracy, 0);
}

/// The state of the inverse arc length search: arc lengths of the pieces it
/// has already measured.
const InvState = struct {
    curve: KCubic,
    arclen_target: f64,
    inner_accuracy: f64,
    t_last: f64 = 0.0,
    arclen_last: f64 = 0.0,

    fn f(self: *InvState, t: f64) f64 {
        const range_start: f64 = if (t > self.t_last) self.t_last else t;
        const range_end: f64 = if (t > self.t_last) t else self.t_last;
        const dir: f64 = if (t > self.t_last) 1.0 else -1.0;
        const arc = arclenCubic(subsegmentCubic(self.curve, range_start, range_end), self.inner_accuracy);
        self.arclen_last += arc * dir;
        self.t_last = t;
        return self.arclen_last - self.arclen_target;
    }
};

/// Solve for the parameter that has the given arc length from the start.
/// Port of kurbo's `ParamCurveArclen::inv_arclen` with `common::solve_itp`.
fn invArclenCubic(c: KCubic, arclen: f64, accuracy: f64) f64 {
    if (arclen <= 0.0) {
        return 0.0;
    }
    const total_arclen = arclenCubic(c, accuracy);
    if (arclen >= total_arclen) {
        return 1.0;
    }
    const epsilon = @max(accuracy / total_arclen, std.math.floatEps(f64));
    const n = 1.0 - @min(@ceil(@log2(epsilon)), 0.0);
    var state: InvState = .{
        .curve = c,
        .arclen_target = arclen,
        .inner_accuracy = accuracy / n,
    };
    return solveItp(&state, 0.0, 1.0, epsilon, 1, 0.2, -arclen, total_arclen - arclen);
}

/// kurbo's `solve_itp_fallible`, with an infallible function, and the
/// midpoint of the bracket that `solve_itp` returns.
fn solveItp(state: *InvState, a0: f64, b0: f64, epsilon0: f64, n0: usize, k1: f64, ya0: f64, yb0: f64) f64 {
    var a = a0;
    var b = b0;
    var ya = ya0;
    var yb = yb0;

    // Protect against unreasonably small (unattainable) epsilon values.
    const magnitude = @max(@abs(a), @abs(b));
    const epsilon = @max(@max(epsilon0, std.math.floatEps(f64) * magnitude), @as(f64, @bitCast(@as(u64, 1))));
    const n1_2: usize = std.math.lossyCast(usize, @max(@ceil(@log2((b - a) / epsilon)) - 1.0, 0.0));
    const nmax = n0 + n1_2;
    var scaled_epsilon = epsilon * std.math.pow(f64, 2.0, @floatFromInt(nmax));
    while (b - a > 2.0 * epsilon) {
        const x1_2 = 0.5 * (a + b);
        // r could become negative because of floating point precision issues.
        const r = @max(scaled_epsilon - 0.5 * (b - a), 0.0);
        const xf = (yb * a - ya * b) / (yb - ya);
        const sigma = x1_2 - xf;
        // This has k2 = 2 hardwired for efficiency.
        const delta = k1 * powi(b - a, 2);
        const xt = if (delta <= @abs(x1_2 - xf))
            xf + std.math.copysign(delta, sigma)
        else
            x1_2;
        const xitp = if (@abs(xt - x1_2) <= r)
            xt
        else
            x1_2 - std.math.copysign(r, sigma);
        const yitp = state.f(xitp);
        if (yitp > 0.0) {
            b = xitp;
            yb = yitp;
        } else if (yitp < 0.0) {
            a = xitp;
            ya = yitp;
        } else {
            return xitp;
        }
        scaled_epsilon *= 0.5;
    }
    return 0.5 * (a + b);
}
