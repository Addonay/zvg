//! A font face through HarfBuzz: metrics, outlines, bitmap and colour glyphs.
//! Replaces what usvg gets from skrifa (`usvg/src/text/cache.rs`,
//! `colr.rs`). The tables are read here, with `hb_face_reference_table`; the
//! paint and outline callbacks are HarfBuzz's.
//!
//! Units: every number this file returns is in font units (the outlines, the
//! advances, the metrics), y up, like skrifa's `Size::unscaled()`.
//!
//! Lifetime: the font file bytes (`tree.FontData.data`) must outlive the font.
//! Slices returned by `svgGlyph` and the PNG data of `raster` point into those
//! bytes, not into HarfBuzz memory, so they are valid for as long as the file.
const std = @import("std");
const Allocator = std.mem.Allocator;
const tree = @import("../tree.zig");
const path = @import("../path/root.zig");
const harfbuzz = @import("harfbuzz.zig");

const log = std.log.scoped(.zvg);

/// What `font-variation-settings` and `font-optical-sizing` set. See `tree.FontVariation`.
pub const Variation = tree.FontVariation;

/// An axis of a variable font (`fvar`).
pub const VariationAxis = struct {
    tag: [4]u8,
    min: f32,
    default: f32,
    max: f32,
};

/// A line of text decoration: where it is and how thick it is.
pub const Decoration = struct {
    position: f32,
    thickness: f32,
};

/// The size and place of a subscript or superscript (`OS/2`).
pub const ScriptMetrics = struct {
    x_size: f32,
    y_size: f32,
    x_offset: f32,
    y_offset: f32,
};

/// A colour as the paints of a colour font give it: unpremultiplied.
pub const Rgba = struct {
    red: u8,
    green: u8,
    blue: u8,
    alpha: u8,
};

/// A point, for gradients.
pub const Point = struct {
    x: f32,
    y: f32,
};

/// What a gradient does outside its colour line (`hb_paint_extend_t`).
pub const Extend = enum { pad, repeat, reflect };

/// A colour stop of a gradient. The colour is the one HarfBuzz gives, with the
/// alpha of the paint applied. `is_foreground` means the text's own colour.
pub const ColorStop = struct {
    offset: f32,
    is_foreground: bool,
    color: Rgba,
};

/// How a colour layer composites onto the layers below (`hb_paint_composite_mode_t`,
/// in the same order).
pub const CompositeMode = enum {
    clear,
    src,
    dest,
    src_over,
    dest_over,
    src_in,
    dest_in,
    src_out,
    dest_out,
    src_atop,
    dest_atop,
    xor,
    plus,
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
    multiply,
    hsl_hue,
    hsl_saturation,
    hsl_color,
    hsl_luminosity,
};

/// The range of glyphs that one SVG document covers (`svgDocumentRange`).
pub const SvgRange = struct {
    start: u32,
    end: u32,
};

/// A bitmap glyph, as cache.rs reads it from a `sbix`, `CBDT` or `EBDT` strike.
/// The PNG is copied into the arena.
pub const BitmapImage = struct {
    png: []const u8,
    width: u32,
    height: u32,
    x_bearing: i32,
    y_bearing: i32,
    inner_x_bearing: i32,
    inner_y_bearing: i32,
    pixels_per_em: u16,
    is_sbix: bool,
};

// The metrics that come from variations (MVAR), in the order of `mvar_tags`.
const mvar_tags = [_]u32{
    harfbuzz.METRICS_HORIZONTAL_ASCENDER,
    harfbuzz.METRICS_HORIZONTAL_DESCENDER,
    harfbuzz.METRICS_HORIZONTAL_CLIPPING_ASCENT,
    harfbuzz.METRICS_HORIZONTAL_CLIPPING_DESCENT,
    harfbuzz.METRICS_X_HEIGHT,
    harfbuzz.METRICS_CAP_HEIGHT,
    harfbuzz.METRICS_SUBSCRIPT_EM_X_SIZE,
    harfbuzz.METRICS_SUBSCRIPT_EM_Y_SIZE,
    harfbuzz.METRICS_SUBSCRIPT_EM_X_OFFSET,
    harfbuzz.METRICS_SUBSCRIPT_EM_Y_OFFSET,
    harfbuzz.METRICS_SUPERSCRIPT_EM_X_SIZE,
    harfbuzz.METRICS_SUPERSCRIPT_EM_Y_SIZE,
    harfbuzz.METRICS_SUPERSCRIPT_EM_X_OFFSET,
    harfbuzz.METRICS_SUPERSCRIPT_EM_Y_OFFSET,
    harfbuzz.METRICS_STRIKEOUT_OFFSET,
    harfbuzz.METRICS_STRIKEOUT_SIZE,
    harfbuzz.METRICS_UNDERLINE_OFFSET,
    harfbuzz.METRICS_UNDERLINE_SIZE,
};
const MVAR_COUNT = mvar_tags.len;
const Deltas = [MVAR_COUNT]f32;
const D_HASC = 0;
const D_HDSC = 1;
const D_HCLA = 2;
const D_HCLD = 3;
const D_XHGT = 4;
const D_CPHT = 5;
const D_SBXS = 6;
const D_SBYS = 7;
const D_SBXO = 8;
const D_SBYO = 9;
const D_SPXS = 10;
const D_SPYS = 11;
const D_SPXO = 12;
const D_SPYO = 13;
const D_STRO = 14;
const D_STRS = 15;
const D_UNDO = 16;
const D_UNDS = 17;

/// The values of the tables, before variations (`head`, `hhea`, `OS/2`, `post`).
const Line = struct { ascender: f32, descender: f32, line_gap: f32 };
const ScriptRaw = struct { x_size: f32, y_size: f32, x_offset: f32, y_offset: f32 };
const Raw = struct {
    /// Whether the outlines are TrueType ones.
    glyf: bool = false,
    /// `head.unitsPerEm`; 0 without a `head` table.
    units_per_em: u16,
    hhea: ?Line,
    /// `OS/2`: typo lines, win lines, `fsSelection`, x and cap heights (version 2 and up),
    /// strikeout, sub- and superscript.
    os2: ?struct {
        typo: Line,
        use_typo_metrics: bool,
        win_ascent: f32,
        win_descent: f32,
        x_height: ?f32,
        cap_height: ?f32,
        strike_position: f32,
        strike_size: f32,
        sub: ScriptRaw,
        sup: ScriptRaw,
    },
    /// `post`: the underline.
    post: ?Decoration,
};

/// The metrics that depend on the variations. Recomputed for each instance.
const Fields = struct {
    ascent: f32,
    descent: f32,
    x_height: ?f32,
    cap_height: ?f32,
    underline: ?Decoration,
    strikeout: ?Decoration,
    subscript: ?ScriptMetrics,
    superscript: ?ScriptMetrics,
};

/// A font face at a set of variations, through HarfBuzz. `deinit` releases it.
pub const Font = struct {
    /// The HarfBuzz font: the face at this instance's variations. Owned.
    hb: *harfbuzz.Font,
    /// The font file, which outlives the font.
    data: []const u8,
    index: u32,
    /// The variations applied, as given (only the ones the font has axes for are kept).
    variations: []const Variation,

    units_per_em: u16,
    ascent: f32,
    descent: f32,
    x_height: ?f32,
    cap_height: ?f32,
    underline: ?Decoration,
    strikeout: ?Decoration,
    subscript: ?ScriptMetrics,
    superscript: ?ScriptMetrics,

    raw: Raw,
    deltas: Deltas,

    /// Opens the face `data.index` of a font file. Null if it is not a font.
    pub fn init(arena: Allocator, data: tree.FontData) Allocator.Error!?Font {
        _ = arena;
        if (data.data.len == 0 or data.data.len > std.math.maxInt(c_uint)) return null;
        const blob = harfbuzz.hb_blob_create(data.data.ptr, @intCast(data.data.len), harfbuzz.MEMORY_MODE_READONLY, null, null) orelse return error.OutOfMemory;
        defer harfbuzz.hb_blob_destroy(blob);
        const face = harfbuzz.hb_face_create_or_fail(blob, data.index) orelse return null;
        defer harfbuzz.hb_face_destroy(face);
        if (harfbuzz.hb_face_get_glyph_count(face) == 0) return null;
        const hb = harfbuzz.hb_font_create(face) orelse return error.OutOfMemory;

        const raw = readRaw(face);
        var zero: Deltas = undefined;
        @memset(&zero, 0);
        const fields = computeFields(raw, zero);
        return .{
            .hb = hb,
            .data = data.data,
            .index = data.index,
            .variations = &.{},
            .units_per_em = raw.units_per_em,
            .ascent = fields.ascent,
            .descent = fields.descent,
            .x_height = fields.x_height,
            .cap_height = fields.cap_height,
            .underline = fields.underline,
            .strikeout = fields.strikeout,
            .subscript = fields.subscript,
            .superscript = fields.superscript,
            .raw = raw,
            .deltas = zero,
        };
    }

    /// Releases the HarfBuzz font.
    pub fn deinit(self: *Font) void {
        harfbuzz.hb_font_destroy(self.hb);
        self.hb = undefined;
    }

    /// The font at the variations given. Only the variations that the font has
    /// an axis for have an effect. The new font shares the file, and is freed with `deinit`.
    pub fn withVariations(self: *const Font, arena: Allocator, variations: []const Variation) Allocator.Error!Font {
        // Not a sub-font: that would ask its parent for outlines and advances,
        // which knows nothing of the variations.
        const hb = harfbuzz.hb_font_create(harfbuzz.hb_font_get_face(self.hb)) orelse return error.OutOfMemory;
        errdefer harfbuzz.hb_font_destroy(hb);

        const hb_vars = try arena.alloc(harfbuzz.Variation, variations.len);
        for (variations, hb_vars) |v, *out| {
            out.* = .{ .tag = harfbuzz.tagOfBytes(v.tag), .value = v.value };
        }
        harfbuzz.hb_font_set_variations(hb, hb_vars.ptr, @intCast(hb_vars.len));

        // The MVAR change from this font to the new one, added to what this font had.
        var deltas = self.deltas;
        for (mvar_tags, 0..) |t, i| {
            const now = hbMetric(hb, t);
            const before = hbMetric(self.hb, t);
            deltas[i] += now - before;
        }
        const fields = computeFields(self.raw, deltas);

        const kept = try arena.dupe(Variation, variations);
        return .{
            .hb = hb,
            .data = self.data,
            .index = self.index,
            .variations = kept,
            .units_per_em = self.units_per_em,
            .ascent = fields.ascent,
            .descent = fields.descent,
            .x_height = fields.x_height,
            .cap_height = fields.cap_height,
            .underline = fields.underline,
            .strikeout = fields.strikeout,
            .subscript = fields.subscript,
            .superscript = fields.superscript,
            .raw = self.raw,
            .deltas = deltas,
        };
    }

    /// Whether the font has a variation axis with this tag.
    pub fn hasVariationAxis(self: *const Font, axis_tag: [4]u8) bool {
        var info: harfbuzz.VarAxisInfo = undefined;
        return harfbuzz.hb_ot_var_find_axis_info(harfbuzz.hb_font_get_face(self.hb), harfbuzz.tagOfBytes(axis_tag), &info) != 0;
    }

    /// The axes of a variable font, in the order of `fvar`. Empty for a static one.
    pub fn variationAxes(self: *const Font, arena: Allocator) Allocator.Error![]VariationAxis {
        const face = harfbuzz.hb_font_get_face(self.hb);
        const total = harfbuzz.hb_ot_var_get_axis_count(face);
        const infos = try arena.alloc(harfbuzz.VarAxisInfo, total);
        var count: c_uint = total;
        if (total > 0) _ = harfbuzz.hb_ot_var_get_axis_infos(face, 0, &count, infos.ptr);
        const out = try arena.alloc(VariationAxis, count);
        for (infos[0..count], out) |info, *o| {
            o.* = .{
                .tag = .{ @truncate(info.tag >> 24), @truncate(info.tag >> 16), @truncate(info.tag >> 8), @truncate(info.tag) },
                .min = info.min_value,
                .default = info.default_value,
                .max = info.max_value,
            };
        }
        return out;
    }

    /// The glyph for a character, through the `cmap` table. Null if there is none.
    pub fn glyphIndex(self: *const Font, c: u21) ?u32 {
        var glyph: u32 = 0;
        if (harfbuzz.hb_font_get_nominal_glyph(self.hb, c, &glyph) == 0) return null;
        return glyph;
    }

    /// The outline of a glyph in font units, y up. Null if it has none.
    pub fn outline(self: *const Font, arena: Allocator, glyph: u32) Allocator.Error!?path.Path {
        const dfuncs = harfbuzz.hb_draw_funcs_create() orelse return error.OutOfMemory;
        defer harfbuzz.hb_draw_funcs_destroy(dfuncs);
        harfbuzz.hb_draw_funcs_set_move_to_func(dfuncs, DrawCb.moveTo, null, null);
        harfbuzz.hb_draw_funcs_set_line_to_func(dfuncs, DrawCb.lineTo, null, null);
        harfbuzz.hb_draw_funcs_set_quadratic_to_func(dfuncs, DrawCb.quadTo, null, null);
        harfbuzz.hb_draw_funcs_set_cubic_to_func(dfuncs, DrawCb.cubicTo, null, null);
        harfbuzz.hb_draw_funcs_set_close_path_func(dfuncs, DrawCb.closePath, null, null);

        var ctx: DrawCb.Ctx = .{ .arena = arena, .pb = .init };
        const ok = harfbuzz.hb_font_draw_glyph_or_fail(self.hb, glyph, dfuncs, &ctx);
        if (ctx.err) |e| return e;
        if (ok == 0) return null;
        if (self.raw.glyf) snapToUnits(&ctx.pb);
        return ctx.pb.finish(arena);
    }

    /// The SVG document of a glyph, as it is in the `SVG ` table (maybe gzipped).
    /// Null if the glyph has none.
    pub fn svgGlyph(self: *const Font, glyph: u32) ?[]const u8 {
        const blob = harfbuzz.hb_ot_color_glyph_reference_svg(harfbuzz.hb_font_get_face(self.hb), glyph) orelse return null;
        defer harfbuzz.hb_blob_destroy(blob);
        var len: c_uint = 0;
        const p = harfbuzz.hb_blob_get_data(blob, &len);
        if (len == 0) return null;
        // The blob is a piece of the font file: its bytes stay valid.
        const start = @intFromPtr(p);
        const base = @intFromPtr(self.data.ptr);
        if (start < base or start + len > base + self.data.len) {
            log.warn("SVG document of glyph {d} is not in the font file", .{glyph});
            return null;
        }
        return p[0..len];
    }

    /// The glyphs of the SVG document that holds `glyph`, from the `SVG ` table.
    pub fn svgDocumentRange(self: *const Font, glyph: u32) ?SvgRange {
        const face = harfbuzz.hb_font_get_face(self.hb);
        var index: c_uint = 0;
        if (harfbuzz.hb_ot_color_glyph_get_svg_document_index(face, glyph, &index) == 0) return null;
        var start: u32 = 0;
        var end: u32 = 0;
        if (harfbuzz.hb_ot_color_get_svg_document_glyph_range(face, index, &start, &end) == 0) return null;
        return .{ .start = start, .end = end };
    }

    /// Whether the glyph is a colour glyph of `COLR`, version 0 or 1.
    pub fn hasColr(self: *const Font, glyph: u32) bool {
        const face = harfbuzz.hb_font_get_face(self.hb);
        if (harfbuzz.hb_ot_color_glyph_has_paint(face, glyph) != 0) return true;
        var none: c_uint = 0;
        return harfbuzz.hb_ot_color_glyph_get_layers(face, glyph, 0, &none, null) > 0;
    }

    /// A colour of the first palette of `CPAL`, by index. Index 0xFFFF is not
    /// a colour: it is the text colour, which the caller supplies.
    pub fn paletteColor(self: *const Font, palette_index: u16) ?Rgba {
        const face = harfbuzz.hb_font_get_face(self.hb);
        if (harfbuzz.hb_ot_color_palette_get_count(face) == 0) return null;
        var count: c_uint = 1;
        var colors: [1]u32 = .{0};
        _ = harfbuzz.hb_ot_color_palette_get_colors(face, 0, palette_index, &count, &colors);
        if (count == 0) return null;
        const color = colors[0];
        return .{
            .red = harfbuzz.colorRed(color),
            .green = harfbuzz.colorGreen(color),
            .blue = harfbuzz.colorBlue(color),
            .alpha = harfbuzz.colorAlpha(color),
        };
    }

    /// Whether the font is Apple Color Emoji, by its PostScript name (nameID 6).
    pub fn isAppleColorEmoji(self: *const Font) bool {
        const name = nameTable(self) orelse return false;
        return postscriptNameIs(name, "AppleColorEmoji");
    }

    /// Paints a colour glyph through HarfBuzz's paint callbacks into `sink`, the
    /// way usvg's `GlyphPainter` is driven. `sink` is a pointer to a struct
    /// with these methods (each may return `Allocator.Error!void` or `void`):
    ///
    /// - `pushTransform(Matrix)`, `popTransform()`: a transform for what follows.
    /// - `pushClipGlyph(glyph: u32)`: clips to a glyph outline (font units).
    /// - `pushClipRectangle(x_min, y_min, x_max, y_max: f32)`.
    /// - `popClip()`: undoes the last clip.
    /// - `color(is_foreground: bool, color: Rgba)`: paints everywhere in the clip.
    /// - `linearGradient(stops: []const ColorStop, extend: Extend, p0: Point, p1: Point, p2: Point)`.
    /// - `radialGradient(stops, extend, c0: Point, r0: f32, c1: Point, r1: f32)`.
    /// - `sweepGradient(stops, extend, c0: Point, start_angle: f32, end_angle: f32)`.
    /// - `pushGroup()`, `popGroup(mode: CompositeMode)`: a layer, composited on pop.
    ///
    /// Matrix is `{ xx, yx, xy, yy, dx, dy: f32 }`. Returns false when the glyph
    /// has no colour paint.
    pub fn paintColr(self: *const Font, arena: Allocator, glyph: u32, sink: anytype) !bool {
        const Ctx = PaintCtx(@TypeOf(sink));
        const pf = harfbuzz.hb_paint_funcs_create() orelse return error.OutOfMemory;
        defer harfbuzz.hb_paint_funcs_destroy(pf);
        harfbuzz.hb_paint_funcs_set_push_transform_func(pf, Ctx.pushTransformCb, null, null);
        harfbuzz.hb_paint_funcs_set_pop_transform_func(pf, Ctx.popTransformCb, null, null);
        harfbuzz.hb_paint_funcs_set_push_clip_glyph_func(pf, Ctx.pushClipGlyphCb, null, null);
        harfbuzz.hb_paint_funcs_set_push_clip_rectangle_func(pf, Ctx.pushClipRectangleCb, null, null);
        harfbuzz.hb_paint_funcs_set_pop_clip_func(pf, Ctx.popClipCb, null, null);
        harfbuzz.hb_paint_funcs_set_color_func(pf, Ctx.colorCb, null, null);
        harfbuzz.hb_paint_funcs_set_linear_gradient_func(pf, Ctx.linearCb, null, null);
        harfbuzz.hb_paint_funcs_set_radial_gradient_func(pf, Ctx.radialCb, null, null);
        harfbuzz.hb_paint_funcs_set_sweep_gradient_func(pf, Ctx.sweepCb, null, null);
        harfbuzz.hb_paint_funcs_set_push_group_func(pf, Ctx.pushGroupCb, null, null);
        harfbuzz.hb_paint_funcs_set_pop_group_func(pf, Ctx.popGroupCb, null, null);

        var ctx: Ctx = .{ .arena = arena, .sink = sink };
        // Palette 0, and black as the text colour (the sink gets `is_foreground` for it).
        const black = harfbuzz.color(0, 0, 0, 255);
        const painted = harfbuzz.hb_font_paint_glyph_or_fail(self.hb, glyph, pf, &ctx, 0, black) != 0;
        if (ctx.err) |e| return e;
        return painted;
    }

    /// Reads a picture of a glyph from the first of `sbix`, `CBDT` and `EBDT`
    /// that the font has: the largest strike with a PNG for the glyph.
    /// Null if there is none, or the picture is not a PNG.
    pub fn raster(self: *const Font, arena: Allocator, glyph: u32) Allocator.Error!?BitmapImage {
        const face = harfbuzz.hb_font_get_face(self.hb);
        if (tableBytes(face, "sbix")) |sbix| {
            const pick = sbixRaster(face, sbix, glyph) orelse return null;
            return try copyPick(arena, pick, true);
        }
        const pick: ?BitmapPick = blk: {
            if (tableBytes(face, "CBLC")) |cblc| if (tableBytes(face, "CBDT")) |cbdt| {
                break :blk bdtRaster(cblc, cbdt, glyph);
            };
            if (tableBytes(face, "EBLC")) |eblc| if (tableBytes(face, "EBDT")) |ebdt| {
                break :blk bdtRaster(eblc, ebdt, glyph);
            };
            break :blk null;
        };
        return try copyPick(arena, pick orelse return null, false);
    }
};

// --- Tables -----------------------------------------------------------------

/// The bytes of a table, or null. They are a piece of the font file.
fn tableBytes(face: ?*harfbuzz.Face, comptime name: *const [4]u8) ?[]const u8 {
    const blob = harfbuzz.hb_face_reference_table(face, harfbuzz.tag(name)) orelse return null;
    defer harfbuzz.hb_blob_destroy(blob);
    var len: c_uint = 0;
    const p = harfbuzz.hb_blob_get_data(blob, &len);
    if (len == 0) return null;
    return p[0..len];
}

fn u8At(b: []const u8, off: usize) ?u8 {
    if (off >= b.len) return null;
    return b[off];
}

fn i8At(b: []const u8, off: usize) ?i8 {
    const v = u8At(b, off) orelse return null;
    return @bitCast(v);
}

fn u16At(b: []const u8, off: usize) ?u16 {
    if (off > b.len or b.len - off < 2) return null;
    return std.mem.readInt(u16, b[off..][0..2], .big);
}

fn i16At(b: []const u8, off: usize) ?i16 {
    const v = u16At(b, off) orelse return null;
    return @bitCast(v);
}

fn u32At(b: []const u8, off: usize) ?u32 {
    if (off > b.len or b.len - off < 4) return null;
    return std.mem.readInt(u32, b[off..][0..4], .big);
}

fn hbMetric(font: ?*harfbuzz.Font, metrics_tag: u32) f32 {
    var pos: i32 = 0;
    if (harfbuzz.hb_ot_metrics_get_position(font, metrics_tag, &pos) == 0) return 0;
    return @floatFromInt(pos);
}

/// Puts the points of a TrueType outline on whole font units, as FreeType and
/// skrifa do after variations and component transforms. HarfBuzz keeps
/// fractions, which moves edges a little.
fn snapToUnits(pb: *path.PathBuilder) void {
    const pts = pb.points.items;
    var at: usize = 0;
    var v: usize = 0;
    const verbs = pb.verbs.items;
    while (v < verbs.len) {
        // One contour: its first point, then each segment's.
        const first = at;
        const first_verb = v;
        while (v < verbs.len and (v == first_verb or verbs[v] != .move)) : (v += 1) {
            at += switch (verbs[v]) {
                .move, .line => 1,
                .quad => 2,
                .cubic => 3,
                .close => 0,
            };
        }
        var i = first;
        const closed = at > first + 1 and pts[first].x == pts[at - 1].x and pts[first].y == pts[at - 1].y;
        var last_control: ?path.Point = null;
        const end_verbs = verbs[first_verb..v];
        // The start may lie between the last control point and the first.
        const last_quad = lastSegment(end_verbs) == .quad;
        const start_control: ?path.Point = if (closed and last_quad) pts[at - 2] else null;
        const first_control: ?path.Point = if (end_verbs.len > 1 and end_verbs[1] == .quad) pts[first + 1] else null;
        for (end_verbs, 0..) |verb, k| {
            const next_control: ?path.Point = if (k + 1 < end_verbs.len and end_verbs[k + 1] == .quad) switch (verb) {
                .move, .line => pts[i + 1],
                .quad => pts[i + 2],
                else => null,
            } else null;
            switch (verb) {
                .move => {
                    pts[i] = snapped(pts[i], start_control, first_control);
                    last_control = null;
                    i += 1;
                },
                .line => {
                    pts[i] = snapped(pts[i], null, null);
                    last_control = null;
                    i += 1;
                },
                .quad => {
                    last_control = pts[i];
                    pts[i] = snapped(pts[i], null, null);
                    const after = if (i + 2 == at and closed) first_control else next_control;
                    pts[i + 1] = snapped(pts[i + 1], last_control, after);
                    i += 2;
                },
                .cubic => i += 3,
                .close => {},
            }
        }
    }
}

fn lastSegment(verbs: []const path.PathVerb) path.PathVerb {
    var k = verbs.len;
    while (k > 0) {
        k -= 1;
        if (verbs[k] != .close) return verbs[k];
    }
    return .close;
}

/// The point rounded; or, when it was only the middle of two control points,
/// the middle of those rounded.
fn snapped(p: path.Point, before: ?path.Point, after: ?path.Point) path.Point {
    if (before) |a| if (after) |b| {
        if (@abs((a.x + b.x) / 2 - p.x) < 1e-2 and @abs((a.y + b.y) / 2 - p.y) < 1e-2) {
            return .{ .x = (roundUnit(a.x) + roundUnit(b.x)) / 2, .y = (roundUnit(a.y) + roundUnit(b.y)) / 2 };
        }
    };
    return .{ .x = roundUnit(p.x), .y = roundUnit(p.y) };
}

fn roundUnit(v: f32) f32 {
    return @floor(v + 0.5);
}

fn readRaw(face: ?*harfbuzz.Face) Raw {
    var raw: Raw = .{ .units_per_em = 0, .hhea = null, .os2 = null, .post = null };
    raw.glyf = tableBytes(face, "glyf") != null;
    if (tableBytes(face, "head")) |head| {
        raw.units_per_em = u16At(head, 18) orelse 0;
    }
    if (tableBytes(face, "hhea")) |hhea| {
        if (hhea.len >= 10) raw.hhea = .{
            .ascender = @floatFromInt(i16At(hhea, 4) orelse 0),
            .descender = @floatFromInt(i16At(hhea, 6) orelse 0),
            .line_gap = @floatFromInt(i16At(hhea, 8) orelse 0),
        };
    }
    if (tableBytes(face, "OS/2")) |os2| {
        if (os2.len >= 78) {
            const version = u16At(os2, 0) orelse 0;
            const selection = u16At(os2, 62) orelse 0;
            // sxHeight and sCapHeight are from version 2 on.
            const has_heights = version >= 2 and os2.len >= 90;
            raw.os2 = .{
                .typo = .{
                    .ascender = @floatFromInt(i16At(os2, 68) orelse 0),
                    .descender = @floatFromInt(i16At(os2, 70) orelse 0),
                    .line_gap = @floatFromInt(i16At(os2, 72) orelse 0),
                },
                .use_typo_metrics = selection & 0x80 != 0,
                .win_ascent = @floatFromInt(u16At(os2, 74) orelse 0),
                .win_descent = @floatFromInt(u16At(os2, 76) orelse 0),
                .x_height = if (has_heights) @floatFromInt(i16At(os2, 86) orelse 0) else null,
                .cap_height = if (has_heights) @floatFromInt(i16At(os2, 88) orelse 0) else null,
                .strike_position = @floatFromInt(i16At(os2, 28) orelse 0),
                .strike_size = @floatFromInt(i16At(os2, 26) orelse 0),
                .sub = .{
                    .x_size = @floatFromInt(i16At(os2, 10) orelse 0),
                    .y_size = @floatFromInt(i16At(os2, 12) orelse 0),
                    .x_offset = @floatFromInt(i16At(os2, 14) orelse 0),
                    .y_offset = @floatFromInt(i16At(os2, 16) orelse 0),
                },
                .sup = .{
                    .x_size = @floatFromInt(i16At(os2, 18) orelse 0),
                    .y_size = @floatFromInt(i16At(os2, 20) orelse 0),
                    .x_offset = @floatFromInt(i16At(os2, 22) orelse 0),
                    .y_offset = @floatFromInt(i16At(os2, 24) orelse 0),
                },
            };
        }
    }
    if (tableBytes(face, "post")) |post| {
        if (post.len >= 12) raw.post = .{
            .position = @floatFromInt(i16At(post, 8) orelse 0),
            .thickness = @floatFromInt(i16At(post, 10) orelse 0),
        };
    }
    return raw;
}

/// The metrics as skrifa reads them: the line from `OS/2` typo when USE_TYPO_METRICS
/// is set, else `hhea` when it has an extent, else typo when it has one, else the win
/// metrics; with MVAR changes added.
fn computeFields(raw: Raw, d: Deltas) Fields {
    const Box = struct { ascender: f32, descender: f32 };
    var hhea_line: ?Box = null;
    if (raw.hhea) |h| hhea_line = .{ .ascender = h.ascender + d[D_HASC], .descender = h.descender + d[D_HDSC] };
    var typo_line: ?Box = null;
    var win: ?Box = null;
    var use_typo = false;
    var x_height: ?f32 = null;
    var cap_height: ?f32 = null;
    var strikeout: ?Decoration = null;
    var subscript: ?ScriptMetrics = null;
    var superscript: ?ScriptMetrics = null;
    if (raw.os2) |o| {
        typo_line = .{ .ascender = o.typo.ascender + d[D_HASC], .descender = o.typo.descender + d[D_HDSC] };
        win = .{ .ascender = o.win_ascent + d[D_HCLA], .descender = -(o.win_descent + d[D_HCLD]) };
        use_typo = o.use_typo_metrics;
        x_height = if (o.x_height) |x| x + d[D_XHGT] else null;
        cap_height = if (o.cap_height) |c| c + d[D_CPHT] else null;
        strikeout = .{ .position = o.strike_position + d[D_STRO], .thickness = o.strike_size + d[D_STRS] };
        subscript = .{
            .x_size = o.sub.x_size + d[D_SBXS],
            .y_size = o.sub.y_size + d[D_SBYS],
            .x_offset = o.sub.x_offset + d[D_SBXO],
            .y_offset = o.sub.y_offset + d[D_SBYO],
        };
        superscript = .{
            .x_size = o.sup.x_size + d[D_SPXS],
            .y_size = o.sup.y_size + d[D_SPYS],
            .x_offset = o.sup.x_offset + d[D_SPXO],
            .y_offset = o.sup.y_offset + d[D_SPYO],
        };
    }
    const underline: ?Decoration = if (raw.post) |p| .{
        .position = p.position + d[D_UNDO],
        .thickness = p.thickness + d[D_UNDS],
    } else null;

    // skrifa's `h_line`.
    const line: Box = blk: {
        if (typo_line) |t| if (use_typo) break :blk t;
        if (hhea_line) |h| if (h.ascender != 0 or h.descender != 0) break :blk h;
        if (typo_line) |t| if (t.ascender != 0 or t.descender != 0) break :blk t;
        if (win) |w| break :blk w;
        break :blk hhea_line orelse Box{ .ascender = 0, .descender = 0 };
    };
    return .{
        .ascent = line.ascender,
        .descent = line.descender,
        .x_height = x_height,
        .cap_height = cap_height,
        .underline = underline,
        .strikeout = strikeout,
        .subscript = subscript,
        .superscript = superscript,
    };
}

// The `name` table: whether nameID 6 is the given name.

fn nameTable(self: *const Font) ?[]const u8 {
    return tableBytes(harfbuzz.hb_font_get_face(self.hb), "name");
}

fn postscriptNameIs(name: []const u8, want: []const u8) bool {
    const count = u16At(name, 2) orelse return false;
    const string_offset = u16At(name, 4) orelse return false;
    var i: usize = 0;
    while (i < count) : (i += 1) {
        const rec = 6 + i * 12;
        const platform = u16At(name, rec) orelse return false;
        const name_id = u16At(name, rec + 6) orelse return false;
        const length = u16At(name, rec + 8) orelse return false;
        const offset = u16At(name, rec + 10) orelse return false;
        if (name_id != 6) continue;
        const start = @as(usize, string_offset) + offset;
        if (start + length > name.len) continue;
        const bytes = name[start..][0..length];
        if (platform == 0 or platform == 3) {
            // UTF-16BE.
            if (bytes.len % 2 != 0 or bytes.len / 2 != want.len) continue;
            var same = true;
            for (want, 0..) |c, k| {
                const unit = std.mem.readInt(u16, bytes[k * 2 ..][0..2], .big);
                if (unit != c) {
                    same = false;
                    break;
                }
            }
            if (same) return true;
        } else if (std.mem.eql(u8, bytes, want)) {
            // Macintosh Roman, where ASCII is ASCII.
            return true;
        }
    }
    return false;
}

// --- Outlines ---------------------------------------------------------------

const DrawCb = struct {
    const Ctx = struct {
        arena: Allocator,
        pb: path.PathBuilder,
        err: ?Allocator.Error = null,
    };

    fn ctxOf(data: ?*anyopaque) *Ctx {
        return @ptrCast(@alignCast(data.?));
    }

    fn moveTo(_: ?*harfbuzz.DrawFuncs, data: ?*anyopaque, _: ?*anyopaque, x: f32, y: f32, _: ?*anyopaque) callconv(.c) void {
        const c = ctxOf(data);
        if (c.err != null) return;
        c.pb.moveTo(c.arena, x, y) catch |e| {
            c.err = e;
        };
    }

    fn lineTo(_: ?*harfbuzz.DrawFuncs, data: ?*anyopaque, _: ?*anyopaque, x: f32, y: f32, _: ?*anyopaque) callconv(.c) void {
        const c = ctxOf(data);
        if (c.err != null) return;
        c.pb.lineTo(c.arena, x, y) catch |e| {
            c.err = e;
        };
    }

    fn quadTo(_: ?*harfbuzz.DrawFuncs, data: ?*anyopaque, _: ?*anyopaque, cx: f32, cy: f32, x: f32, y: f32, _: ?*anyopaque) callconv(.c) void {
        const c = ctxOf(data);
        if (c.err != null) return;
        c.pb.quadTo(c.arena, cx, cy, x, y) catch |e| {
            c.err = e;
        };
    }

    fn cubicTo(_: ?*harfbuzz.DrawFuncs, data: ?*anyopaque, _: ?*anyopaque, c1x: f32, c1y: f32, c2x: f32, c2y: f32, x: f32, y: f32, _: ?*anyopaque) callconv(.c) void {
        const c = ctxOf(data);
        if (c.err != null) return;
        c.pb.cubicTo(c.arena, c1x, c1y, c2x, c2y, x, y) catch |e| {
            c.err = e;
        };
    }

    fn closePath(_: ?*harfbuzz.DrawFuncs, data: ?*anyopaque, _: ?*anyopaque, _: ?*anyopaque) callconv(.c) void {
        const c = ctxOf(data);
        if (c.err != null) return;
        c.pb.close(c.arena) catch |e| {
            c.err = e;
        };
    }
};

// --- Colour paint -----------------------------------------------------------

/// The HarfBuzz paint callbacks for one sink type. Each one passes its event on
/// to the sink. Allocation errors stop the painting and are returned.
fn PaintCtx(comptime S: type) type {
    return struct {
        const Self = @This();

        arena: Allocator,
        sink: S,
        err: ?Allocator.Error = null,

        fn of(data: ?*anyopaque) *Self {
            return @ptrCast(@alignCast(data.?));
        }

        /// Keeps the error of a sink method that can fail.
        fn note(self: *Self, result: anytype) void {
            if (@typeInfo(@TypeOf(result)) == .error_union) {
                _ = result catch |e| {
                    if (self.err == null) self.err = e;
                };
            }
        }

        fn active(self: *const Self) bool {
            return self.err == null;
        }

        fn pushTransformCb(_: ?*harfbuzz.PaintFuncs, data: ?*anyopaque, xx: f32, yx: f32, xy: f32, yy: f32, dx: f32, dy: f32, _: ?*anyopaque) callconv(.c) void {
            const self = of(data);
            if (!self.active()) return;
            self.note(self.sink.pushTransform(.{ .xx = xx, .yx = yx, .xy = xy, .yy = yy, .dx = dx, .dy = dy }));
        }

        fn popTransformCb(_: ?*harfbuzz.PaintFuncs, data: ?*anyopaque, _: ?*anyopaque) callconv(.c) void {
            const self = of(data);
            if (!self.active()) return;
            self.note(self.sink.popTransform());
        }

        fn pushClipGlyphCb(_: ?*harfbuzz.PaintFuncs, data: ?*anyopaque, glyph: u32, _: ?*harfbuzz.Font, _: ?*anyopaque) callconv(.c) void {
            const self = of(data);
            if (!self.active()) return;
            self.note(self.sink.pushClipGlyph(glyph));
        }

        fn pushClipRectangleCb(_: ?*harfbuzz.PaintFuncs, data: ?*anyopaque, x_min: f32, y_min: f32, x_max: f32, y_max: f32, _: ?*anyopaque) callconv(.c) void {
            const self = of(data);
            if (!self.active()) return;
            self.note(self.sink.pushClipRectangle(x_min, y_min, x_max, y_max));
        }

        fn popClipCb(_: ?*harfbuzz.PaintFuncs, data: ?*anyopaque, _: ?*anyopaque) callconv(.c) void {
            const self = of(data);
            if (!self.active()) return;
            self.note(self.sink.popClip());
        }

        fn colorCb(_: ?*harfbuzz.PaintFuncs, data: ?*anyopaque, is_foreground: c_int, color: u32, _: ?*anyopaque) callconv(.c) void {
            const self = of(data);
            if (!self.active()) return;
            self.note(self.sink.color(is_foreground != 0, .{
                .red = harfbuzz.colorRed(color),
                .green = harfbuzz.colorGreen(color),
                .blue = harfbuzz.colorBlue(color),
                .alpha = harfbuzz.colorAlpha(color),
            }));
        }

        /// The stops and extend of a colour line, in the arena.
        fn line(self: *Self, color_line: ?*harfbuzz.ColorLine) Allocator.Error!struct { stops: []ColorStop, extend: Extend } {
            var none: c_uint = 0;
            const total = harfbuzz.hb_color_line_get_color_stops(color_line, 0, &none, null);
            const raw = try self.arena.alloc(harfbuzz.ColorStop, total);
            var count: c_uint = total;
            if (total > 0) _ = harfbuzz.hb_color_line_get_color_stops(color_line, 0, &count, raw.ptr);
            const stops = try self.arena.alloc(ColorStop, count);
            for (raw[0..count], stops) |s, *o| {
                o.* = .{
                    .offset = s.offset,
                    .is_foreground = s.is_foreground != 0,
                    .color = .{
                        .red = harfbuzz.colorRed(s.color),
                        .green = harfbuzz.colorGreen(s.color),
                        .blue = harfbuzz.colorBlue(s.color),
                        .alpha = harfbuzz.colorAlpha(s.color),
                    },
                };
            }
            const extend: Extend = switch (harfbuzz.hb_color_line_get_extend(color_line)) {
                harfbuzz.EXTEND_REPEAT => .repeat,
                harfbuzz.EXTEND_REFLECT => .reflect,
                else => .pad,
            };
            return .{ .stops = stops, .extend = extend };
        }

        fn linearCb(_: ?*harfbuzz.PaintFuncs, data: ?*anyopaque, color_line: ?*harfbuzz.ColorLine, x0: f32, y0: f32, x1: f32, y1: f32, x2: f32, y2: f32, _: ?*anyopaque) callconv(.c) void {
            const self = of(data);
            if (!self.active()) return;
            const l = self.line(color_line) catch |e| {
                self.err = e;
                return;
            };
            self.note(self.sink.linearGradient(l.stops, l.extend, .{ .x = x0, .y = y0 }, .{ .x = x1, .y = y1 }, .{ .x = x2, .y = y2 }));
        }

        fn radialCb(_: ?*harfbuzz.PaintFuncs, data: ?*anyopaque, color_line: ?*harfbuzz.ColorLine, x0: f32, y0: f32, r0: f32, x1: f32, y1: f32, r1: f32, _: ?*anyopaque) callconv(.c) void {
            const self = of(data);
            if (!self.active()) return;
            const l = self.line(color_line) catch |e| {
                self.err = e;
                return;
            };
            self.note(self.sink.radialGradient(l.stops, l.extend, .{ .x = x0, .y = y0 }, r0, .{ .x = x1, .y = y1 }, r1));
        }

        fn sweepCb(_: ?*harfbuzz.PaintFuncs, data: ?*anyopaque, color_line: ?*harfbuzz.ColorLine, x0: f32, y0: f32, start: f32, end: f32, _: ?*anyopaque) callconv(.c) void {
            const self = of(data);
            if (!self.active()) return;
            const l = self.line(color_line) catch |e| {
                self.err = e;
                return;
            };
            self.note(self.sink.sweepGradient(l.stops, l.extend, .{ .x = x0, .y = y0 }, start, end));
        }

        fn pushGroupCb(_: ?*harfbuzz.PaintFuncs, data: ?*anyopaque, _: ?*anyopaque) callconv(.c) void {
            const self = of(data);
            if (!self.active()) return;
            self.note(self.sink.pushGroup());
        }

        fn popGroupCb(_: ?*harfbuzz.PaintFuncs, data: ?*anyopaque, mode: c_uint, _: ?*anyopaque) callconv(.c) void {
            const self = of(data);
            if (!self.active()) return;
            const m: CompositeMode = std.enums.fromInt(CompositeMode, mode) orelse .src_over;
            self.note(self.sink.popGroup(m));
        }
    };
}

// --- Bitmaps ----------------------------------------------------------------

/// A PNG picked from a strike, before it is copied.
const BitmapPick = struct {
    png: []const u8,
    width: u32,
    height: u32,
    x_bearing: i32,
    y_bearing: i32,
    inner_x_bearing: i32,
    inner_y_bearing: i32,
    ppem: u16,
};

fn copyPick(arena: Allocator, pick: BitmapPick, is_sbix: bool) Allocator.Error!BitmapImage {
    return .{
        .png = try arena.dupe(u8, pick.png),
        .width = pick.width,
        .height = pick.height,
        .x_bearing = pick.x_bearing,
        .y_bearing = pick.y_bearing,
        .inner_x_bearing = pick.inner_x_bearing,
        .inner_y_bearing = pick.inner_y_bearing,
        .pixels_per_em = pick.ppem,
        .is_sbix = is_sbix,
    };
}

const png_signature = [8]u8{ 0x89, 'P', 'N', 'G', 0x0D, 0x0A, 0x1A, 0x0A };
const max_sbix_dupes = 8;

/// The sbix strikes: the largest one with a PNG for the glyph (`sbix_glyph`).
fn sbixRaster(face: ?*harfbuzz.Face, sbix: []const u8, glyph: u32) ?BitmapPick {
    const num_strikes = u32At(sbix, 4) orelse return null;
    var best: ?BitmapPick = null;
    var best_ppem: u16 = 0;
    var i: u32 = 0;
    while (i < num_strikes) : (i += 1) {
        const strike_off = u32At(sbix, 8 + 4 * @as(usize, i)) orelse break;
        const ppem = u16At(sbix, strike_off) orelse continue;
        // The strike is taken if it is the first, or larger than the best.
        if (best != null and !(ppem > best_ppem)) continue;
        if (ppem == 0) continue;
        if (sbixGlyph(face, sbix, strike_off, ppem, glyph)) |pick| {
            best = pick;
            best_ppem = ppem;
        }
    }
    return best;
}

fn sbixGlyph(face: ?*harfbuzz.Face, sbix: []const u8, strike_off: usize, ppem: u16, requested: u32) ?BitmapPick {
    const glyph_count = harfbuzz.hb_face_get_glyph_count(face);
    if (requested >= glyph_count) return null;
    var g = requested;
    var attempt: usize = 0;
    while (attempt <= max_sbix_dupes) : (attempt += 1) {
        if (g >= glyph_count) return null;
        const start = u32At(sbix, strike_off + 4 + 4 * @as(usize, g)) orelse return null;
        const end = u32At(sbix, strike_off + 4 + 4 * (@as(usize, g) + 1)) orelse return null;
        if (start == end or end < start) return null;
        const abs_start = strike_off + start;
        const abs_end = strike_off + end;
        if (abs_end > sbix.len or abs_end - abs_start < 8) return null;
        const entry = sbix[abs_start..abs_end];
        const graphic = entry[4..8];
        if (std.mem.eql(u8, graphic, "dupe")) {
            g = u16At(entry, 8) orelse return null;
            continue;
        }
        if (!std.mem.eql(u8, graphic, "png ")) return null;
        const origin_x = i16At(entry, 0) orelse return null;
        const origin_y = i16At(entry, 2) orelse return null;
        const data = entry[8..];
        if (data.len < 24 or !std.mem.eql(u8, data[0..8], &png_signature)) return null;
        const width = u32At(data, 16) orelse return null;
        const height = u32At(data, 20) orelse return null;
        // HarfBuzz refuses sizes that would not fit an i32 of pixels once scaled.
        if (width >= 1 << 16 or height >= 1 << 16) return null;
        const bearings = sbixBearings(face, requested);
        return .{
            .png = data,
            .width = width,
            .height = height,
            .x_bearing = bearings.x,
            .y_bearing = bearings.y,
            .inner_x_bearing = origin_x,
            .inner_y_bearing = origin_y,
            .ppem = ppem,
        };
    }
    return null;
}

/// The left side bearing and the bottom of the glyph outline (`sbix_bearings`).
fn sbixBearings(face: ?*harfbuzz.Face, glyph: u32) Bearings {
    const glyf = tableBytes(face, "glyf") orelse return .{ .x = 0, .y = 0 };
    const loca = tableBytes(face, "loca") orelse return .{ .x = 0, .y = 0 };
    const head = tableBytes(face, "head") orelse return .{ .x = 0, .y = 0 };
    const long_loca = (i16At(head, 50) orelse return .{ .x = 0, .y = 0 }) != 0;
    const g: usize = glyph;
    var start: usize = 0;
    var end: usize = 0;
    if (long_loca) {
        start = u32At(loca, 4 * g) orelse return .{ .x = 0, .y = 0 };
        end = u32At(loca, 4 * (g + 1)) orelse return .{ .x = 0, .y = 0 };
    } else {
        start = @as(usize, u16At(loca, 2 * g) orelse return .{ .x = 0, .y = 0 }) * 2;
        end = @as(usize, u16At(loca, 2 * (g + 1)) orelse return .{ .x = 0, .y = 0 }) * 2;
    }
    if (end <= start or end > glyf.len) return .{ .x = 0, .y = 0 };
    // The outline is empty if it has no contours.
    if ((i16At(glyf, start) orelse return .{ .x = 0, .y = 0 }) == 0) return .{ .x = 0, .y = 0 };
    const y_min: i32 = i16At(glyf, start + 4) orelse return .{ .x = 0, .y = 0 };

    const hhea = tableBytes(face, "hhea") orelse return .{ .x = 0, .y = 0 };
    const hmtx = tableBytes(face, "hmtx") orelse return .{ .x = 0, .y = 0 };
    const num_h_metrics: usize = u16At(hhea, 34) orelse return .{ .x = 0, .y = 0 };
    const lsb_off: usize = if (g < num_h_metrics) 4 * g + 2 else 4 * num_h_metrics + 2 * (g - num_h_metrics);
    const lsb: i32 = i16At(hmtx, lsb_off) orelse 0;
    return .{ .x = lsb, .y = y_min };
}

const Bearings = struct { x: i32, y: i32 };

/// A bitmap glyph of a `CBDT`/`EBDT` strike, or a bitmap that is not a PNG.
const BdtKind = union(enum) {
    none,
    other,
    png: BitmapPick,
};

/// The CBLC/CBDT (or EBLC/EBDT) strikes: the largest one that has the glyph
/// (`select_bitmap` with no size).
fn bdtRaster(cblc: []const u8, cbdt: []const u8, glyph: u32) ?BitmapPick {
    const num_sizes = u32At(cblc, 4) orelse return null;
    var best: BdtKind = .none;
    var best_ppem: u16 = 0;
    var i: usize = 0;
    while (i < num_sizes) : (i += 1) {
        const so = 8 + 48 * i;
        const ppem_x: u16 = u8At(cblc, so + 44) orelse break;
        const ppem_y: u16 = u8At(cblc, so + 45) orelse break;
        const bit_depth = u8At(cblc, so + 46) orelse break;
        const first = u16At(cblc, so + 40) orelse break;
        const last = u16At(cblc, so + 42) orelse break;
        const strike_ppem = @max(ppem_x, ppem_y);
        if (best != .none and !(strike_ppem > best_ppem)) continue;
        if (ppem_x == 0 or ppem_y == 0) continue;
        if (glyph < first or glyph > last) continue;
        const kind = bdtGlyph(cblc, cbdt, so, glyph, ppem_x, bit_depth);
        if (kind == .none) continue;
        best = kind;
        best_ppem = strike_ppem;
    }
    return switch (best) {
        .png => |p| p,
        else => null,
    };
}

const BdtLocation = struct {
    format: u16,
    data_offset: usize,
    data_size: usize,
    /// Big metrics from the index subtable, for formats 2 and 5 (and image format 19).
    metrics: ?[]const u8,
};

/// The eight bytes of big metrics at `off`, if they are there.
fn bigMetricsAt(b: []const u8, off: usize) ?[]const u8 {
    if (off > b.len or b.len - off < 8) return null;
    return b[off..][0..8];
}

/// The location of a glyph's bitmap in the strike at `size_off` of `cblc`.
fn bdtLocation(cblc: []const u8, size_off: usize, glyph: u32) ?BdtLocation {
    const array_off = u32At(cblc, size_off) orelse return null;
    const count = u32At(cblc, size_off + 8) orelse return null;
    var r: usize = 0;
    while (r < count) : (r += 1) {
        const rec = @as(usize, array_off) + 8 * r;
        const first = u16At(cblc, rec) orelse return null;
        const last = u16At(cblc, rec + 2) orelse return null;
        const sub_off = u32At(cblc, rec + 4) orelse return null;
        if (glyph < first or glyph > last) continue;
        const st = @as(usize, array_off) + sub_off;
        const index_format = u16At(cblc, st) orelse return null;
        const image_format = u16At(cblc, st + 2) orelse return null;
        const image_data_offset: usize = u32At(cblc, st + 4) orelse return null;
        const ix: usize = glyph - first;
        switch (index_format) {
            1, 3 => {
                // Offsets to each glyph's data, 32 bits in format 1 and 16 in format 3.
                const wide = index_format == 1;
                const width: usize = if (wide) 4 else 2;
                const a_off = st + 8 + width * ix;
                const start_rel: usize, const end_rel: usize = if (wide) .{
                    u32At(cblc, a_off) orelse return null,
                    u32At(cblc, a_off + 4) orelse return null,
                } else .{
                    u16At(cblc, a_off) orelse return null,
                    u16At(cblc, a_off + 2) orelse return null,
                };
                if (end_rel < start_rel) return null;
                return .{
                    .format = image_format,
                    .data_offset = image_data_offset + start_rel,
                    .data_size = end_rel - start_rel,
                    .metrics = null,
                };
            },
            2 => {
                const image_size: usize = u32At(cblc, st + 8) orelse return null;
                const big = bigMetricsAt(cblc, st + 12);
                return .{
                    .format = image_format,
                    .data_offset = image_data_offset + ix * image_size,
                    .data_size = image_size,
                    .metrics = big,
                };
            },
            4 => {
                const num = u32At(cblc, st + 8) orelse return null;
                // Binary search for the glyph among the (glyph, offset) pairs.
                var lo: usize = 0;
                var hi: usize = num;
                var found: ?usize = null;
                while (lo < hi) {
                    const mid = lo + (hi - lo) / 2;
                    const gid = u16At(cblc, st + 12 + 4 * mid) orelse return null;
                    if (gid == glyph) {
                        found = mid;
                        break;
                    } else if (gid < glyph) {
                        lo = mid + 1;
                    } else {
                        hi = mid;
                    }
                }
                const pair = found orelse return null;
                const start_rel = u16At(cblc, st + 12 + 4 * pair + 2) orelse return null;
                const end_rel = u16At(cblc, st + 12 + 4 * (pair + 1) + 2) orelse return null;
                if (end_rel < start_rel) return null;
                return .{
                    .format = image_format,
                    .data_offset = image_data_offset + start_rel,
                    .data_size = end_rel - start_rel,
                    .metrics = null,
                };
            },
            5 => {
                const image_size: usize = u32At(cblc, st + 8) orelse return null;
                const big = bigMetricsAt(cblc, st + 12);
                const num = u32At(cblc, st + 20) orelse return null;
                var lo: usize = 0;
                var hi: usize = num;
                var found: ?usize = null;
                while (lo < hi) {
                    const mid = lo + (hi - lo) / 2;
                    const gid = u16At(cblc, st + 24 + 2 * mid) orelse return null;
                    if (gid == glyph) {
                        found = mid;
                        break;
                    } else if (gid < glyph) {
                        lo = mid + 1;
                    } else {
                        hi = mid;
                    }
                }
                const pos = found orelse return null;
                return .{
                    .format = image_format,
                    .data_offset = image_data_offset + pos * image_size,
                    .data_size = image_size,
                    .metrics = big,
                };
            },
            else => return null,
        }
    }
    return null;
}

/// The picture of a glyph in one strike (`BitmapGlyph::from_bdt`). `.none` when
/// the glyph has none that can be read; `.other` for a bitmap that is not a PNG.
fn bdtGlyph(cblc: []const u8, cbdt: []const u8, size_off: usize, glyph: u32, ppem: u16, bit_depth: u8) BdtKind {
    const loc = bdtLocation(cblc, size_off, glyph) orelse return .none;
    if (loc.data_offset > cbdt.len or loc.data_size > cbdt.len - loc.data_offset) return .none;
    const data = cbdt[loc.data_offset..][0..loc.data_size];
    switch (loc.format) {
        1, 2, 5, 6, 7 => {
            // Byte-aligned 32-bit colour is BGRA, and 1-8 bit masks; neither is a PNG.
            const byte_aligned = loc.format == 1 or loc.format == 6;
            const ok = (bit_depth == 1 or bit_depth == 2 or bit_depth == 4 or bit_depth == 8) or (bit_depth == 32 and byte_aligned);
            return if (ok) .other else .none;
        },
        17, 18, 19 => {
            var width: u32 = 0;
            var height: u32 = 0;
            var bearing_x: i32 = 0;
            var bearing_y: i32 = 0;
            var payload: []const u8 = undefined;
            switch (loc.format) {
                17 => {
                    if (data.len < 9) return .none;
                    height = data[0];
                    width = data[1];
                    bearing_x = @as(i8, @bitCast(data[2]));
                    bearing_y = @as(i8, @bitCast(data[3]));
                    const len = u32At(data, 5) orelse return .none;
                    if (len > data.len - 9) return .none;
                    payload = data[9..][0..len];
                },
                18 => {
                    if (data.len < 12) return .none;
                    height = data[0];
                    width = data[1];
                    bearing_x = @as(i8, @bitCast(data[2]));
                    bearing_y = @as(i8, @bitCast(data[3]));
                    const len = u32At(data, 8) orelse return .none;
                    if (len > data.len - 12) return .none;
                    payload = data[12..][0..len];
                },
                else => {
                    const big = loc.metrics orelse return .none;
                    if (big.len < 8 or data.len < 4) return .none;
                    height = big[0];
                    width = big[1];
                    bearing_x = @as(i8, @bitCast(big[2]));
                    bearing_y = @as(i8, @bitCast(big[3]));
                    const len = u32At(data, 0) orelse return .none;
                    if (len > data.len - 4) return .none;
                    payload = data[4..][0..len];
                },
            }
            // Only 32-bit PNG strikes are pictures.
            if (bit_depth != 32) return .none;
            return .{ .png = .{
                .png = payload,
                .width = width,
                .height = height,
                .x_bearing = 0,
                .y_bearing = 0,
                .inner_x_bearing = bearing_x,
                .inner_y_bearing = bearing_y,
                .ppem = ppem,
            } };
        },
        else => return .none,
    }
}

test "font units and metrics are read from a font file" {
    const io = std.testing.io;
    const dir = std.Io.Dir.cwd();
    const bytes = dir.readFileAlloc(io, ".ref/resvg/crates/resvg/tests/fonts/NotoSans-Regular.ttf", std.testing.allocator, .limited(64 << 20)) catch return error.SkipZigTest;
    defer std.testing.allocator.free(bytes);

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var font = (try Font.init(arena, .{ .data = bytes })) orelse return error.TestUnexpectedResult;
    defer font.deinit();
    try std.testing.expectEqual(@as(u16, 1000), font.units_per_em);
    try std.testing.expect(font.ascent > 0);
    try std.testing.expect(font.descent < 0);
    try std.testing.expect(font.glyphIndex('A') != null);
    try std.testing.expect(font.glyphIndex(0x10FFFF) == null);
    const a = font.glyphIndex('A').?;
    const outline = (try font.outline(arena, a)) orelse return error.TestUnexpectedResult;
    try std.testing.expect(outline.verbs.len > 0);
    try std.testing.expect(!font.hasColr(a));
    try std.testing.expect(font.svgGlyph(a) == null);
    try std.testing.expect((try font.raster(arena, a)) == null);
}

test "a file that is not a font is not opened" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const junk = "this is not a font file at all, just text";
    try std.testing.expect((try Font.init(arena, .{ .data = junk })) == null);
}

test "emoji fonts give colour glyphs and bitmaps" {
    const io = std.testing.io;
    const dir = std.Io.Dir.cwd();
    const bytes = dir.readFileAlloc(io, ".ref/resvg/crates/resvg/tests/fonts/NotoColorEmojiCBDT.subset.ttf", std.testing.allocator, .limited(64 << 20)) catch return error.SkipZigTest;
    defer std.testing.allocator.free(bytes);

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var font = (try Font.init(arena, .{ .data = bytes })) orelse return error.TestUnexpectedResult;
    defer font.deinit();
    const glyph = font.glyphIndex(0x1F600) orelse return error.SkipZigTest;
    const image = (try font.raster(arena, glyph)) orelse return error.TestUnexpectedResult;
    try std.testing.expect(image.png.len > 8);
    try std.testing.expectEqualSlices(u8, &png_signature, image.png[0..8]);
    try std.testing.expect(image.width > 0 and image.height > 0);
    try std.testing.expect(!image.is_sbix);
}

test "variations give an instance that shares the file" {
    const io = std.testing.io;
    const dir = std.Io.Dir.cwd();
    const bytes = dir.readFileAlloc(io, ".ref/resvg/crates/resvg/tests/fonts/RobotoFlex.subset.ttf", std.testing.allocator, .limited(64 << 20)) catch return error.SkipZigTest;
    defer std.testing.allocator.free(bytes);

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var font = (try Font.init(arena, .{ .data = bytes })) orelse return error.TestUnexpectedResult;
    defer font.deinit();
    const axes = try font.variationAxes(arena);
    try std.testing.expect(axes.len > 0);
    const wght = [4]u8{ 'w', 'g', 'h', 't' };
    try std.testing.expect(font.hasVariationAxis(wght));
    var inst = try font.withVariations(arena, &.{.{ .tag = wght, .value = 900 }});
    defer inst.deinit();
    try std.testing.expectEqual(font.units_per_em, inst.units_per_em);
    try std.testing.expectEqual(@as(usize, 1), inst.variations.len);
}
