//! The HarfBuzz C functions used by the text code, declared by hand. The
//! library is built from `harfbuzz.cc` in `build.zig`; the headers in
//! `.ref/harfbuzz/src` are the reference for every signature here.
//!
//! Nothing here owns memory. The callers in `font.zig` and `shaper.zig`
//! destroy what they create.

const std = @import("std");

// Opaque handles.
pub const Face = opaque {};
pub const Font = opaque {};
pub const Blob = opaque {};
pub const Buffer = opaque {};
pub const DrawFuncs = opaque {};
pub const PaintFuncs = opaque {};
pub const ColorLine = opaque {};
pub const UnicodeFuncs = opaque {};
pub const Language = opaque {};

/// `hb_destroy_func_t`: null for data that the caller keeps alive itself.
pub const DestroyFunc = ?*const fn (?*anyopaque) callconv(.c) void;

/// `hb_memory_mode_t`.
pub const MEMORY_MODE_READONLY: c_uint = 1;

/// `hb_buffer_cluster_level_t`: the clusters that parley uses.
pub const CLUSTER_LEVEL_MONOTONE_CHARACTERS: c_uint = 0;

/// `hb_direction_t`.
pub const DIRECTION_INVALID: c_uint = 0;
pub const DIRECTION_LTR: c_uint = 4;
pub const DIRECTION_RTL: c_uint = 5;
pub const DIRECTION_TTB: c_uint = 6;

/// `HB_FEATURE_GLOBAL_END`: a feature over the whole buffer.
pub const FEATURE_GLOBAL_END: c_uint = std.math.maxInt(c_uint);

/// `HB_TAG(c1, c2, c3, c4)`.
pub fn tag(comptime s: *const [4]u8) u32 {
    return (@as(u32, s[0]) << 24) | (@as(u32, s[1]) << 16) | (@as(u32, s[2]) << 8) | @as(u32, s[3]);
}

/// `hb_tag_t` of four bytes, as stored in the font files.
pub fn tagOfBytes(b: [4]u8) u32 {
    return (@as(u32, b[0]) << 24) | (@as(u32, b[1]) << 16) | (@as(u32, b[2]) << 8) | @as(u32, b[3]);
}

/// `hb_color_t`: BGRA packed as `HB_COLOR(b, g, r, a)`.
pub fn colorRed(c: u32) u8 {
    return @truncate(c >> 8);
}
pub fn colorGreen(c: u32) u8 {
    return @truncate(c >> 16);
}
pub fn colorBlue(c: u32) u8 {
    return @truncate(c >> 24);
}
pub fn colorAlpha(c: u32) u8 {
    return @truncate(c);
}
/// `HB_COLOR(b, g, r, a)`.
pub fn color(b: u8, g: u8, r: u8, a: u8) u32 {
    return (@as(u32, b) << 24) | (@as(u32, g) << 16) | (@as(u32, r) << 8) | @as(u32, a);
}

/// `hb_feature_t`.
pub const Feature = extern struct {
    tag: u32,
    value: u32,
    start: c_uint,
    end: c_uint,
};

/// `hb_variation_t`.
pub const Variation = extern struct {
    tag: u32,
    value: f32,
};

/// `hb_glyph_info_t`.
pub const GlyphInfo = extern struct {
    codepoint: u32,
    mask: u32,
    cluster: u32,
    var1: u32,
    var2: u32,
};

/// `hb_glyph_position_t`.
pub const GlyphPosition = extern struct {
    x_advance: i32,
    y_advance: i32,
    x_offset: i32,
    y_offset: i32,
    @"var": u32,
};

/// `hb_ot_var_axis_info_t`.
pub const VarAxisInfo = extern struct {
    axis_index: c_uint,
    tag: u32,
    name_id: c_uint,
    flags: c_uint,
    min_value: f32,
    default_value: f32,
    max_value: f32,
    reserved: c_uint,
};

/// `hb_color_stop_t`.
pub const ColorStop = extern struct {
    offset: f32,
    is_foreground: c_int,
    color: u32,
};

/// `hb_ot_color_layer_t` is a glyph id and a palette index.
pub const ColorLayer = extern struct {
    glyph: u32,
    color_index: c_uint,
};

/// `hb_ot_metrics_tag_t` values used for the font metrics (`hb-ot-metrics.h`).
pub const METRICS_HORIZONTAL_ASCENDER: u32 = tag("hasc");
pub const METRICS_HORIZONTAL_DESCENDER: u32 = tag("hdsc");
pub const METRICS_HORIZONTAL_CLIPPING_ASCENT: u32 = tag("hcla");
pub const METRICS_HORIZONTAL_CLIPPING_DESCENT: u32 = tag("hcld");
pub const METRICS_X_HEIGHT: u32 = tag("xhgt");
pub const METRICS_CAP_HEIGHT: u32 = tag("cpht");
pub const METRICS_SUBSCRIPT_EM_X_SIZE: u32 = tag("sbxs");
pub const METRICS_SUBSCRIPT_EM_Y_SIZE: u32 = tag("sbys");
pub const METRICS_SUBSCRIPT_EM_X_OFFSET: u32 = tag("sbxo");
pub const METRICS_SUBSCRIPT_EM_Y_OFFSET: u32 = tag("sbyo");
pub const METRICS_SUPERSCRIPT_EM_X_SIZE: u32 = tag("spxs");
pub const METRICS_SUPERSCRIPT_EM_Y_SIZE: u32 = tag("spys");
pub const METRICS_SUPERSCRIPT_EM_X_OFFSET: u32 = tag("spxo");
pub const METRICS_SUPERSCRIPT_EM_Y_OFFSET: u32 = tag("spyo");
pub const METRICS_STRIKEOUT_SIZE: u32 = tag("strs");
pub const METRICS_STRIKEOUT_OFFSET: u32 = tag("stro");
pub const METRICS_UNDERLINE_SIZE: u32 = tag("unds");
pub const METRICS_UNDERLINE_OFFSET: u32 = tag("undo");

/// `hb_paint_composite_mode_t`, in the order of the C enum.
pub const COMPOSITE_CLEAR: c_uint = 0;
pub const COMPOSITE_SRC: c_uint = 1;
pub const COMPOSITE_DEST: c_uint = 2;
pub const COMPOSITE_SRC_OVER: c_uint = 3;
pub const COMPOSITE_DEST_OVER: c_uint = 4;
pub const COMPOSITE_SRC_IN: c_uint = 5;
pub const COMPOSITE_DEST_IN: c_uint = 6;
pub const COMPOSITE_SRC_OUT: c_uint = 7;
pub const COMPOSITE_DEST_OUT: c_uint = 8;
pub const COMPOSITE_SRC_ATOP: c_uint = 9;
pub const COMPOSITE_DEST_ATOP: c_uint = 10;
pub const COMPOSITE_XOR: c_uint = 11;
pub const COMPOSITE_PLUS: c_uint = 12;
pub const COMPOSITE_SCREEN: c_uint = 13;
pub const COMPOSITE_OVERLAY: c_uint = 14;
pub const COMPOSITE_DARKEN: c_uint = 15;
pub const COMPOSITE_LIGHTEN: c_uint = 16;
pub const COMPOSITE_COLOR_DODGE: c_uint = 17;
pub const COMPOSITE_COLOR_BURN: c_uint = 18;
pub const COMPOSITE_HARD_LIGHT: c_uint = 19;
pub const COMPOSITE_SOFT_LIGHT: c_uint = 20;
pub const COMPOSITE_DIFFERENCE: c_uint = 21;
pub const COMPOSITE_EXCLUSION: c_uint = 22;
pub const COMPOSITE_MULTIPLY: c_uint = 23;
pub const COMPOSITE_HSL_HUE: c_uint = 24;
pub const COMPOSITE_HSL_SATURATION: c_uint = 25;
pub const COMPOSITE_HSL_COLOR: c_uint = 26;
pub const COMPOSITE_HSL_LUMINOSITY: c_uint = 27;

/// `hb_paint_extend_t`.
pub const EXTEND_PAD: c_uint = 0;
pub const EXTEND_REPEAT: c_uint = 1;
pub const EXTEND_REFLECT: c_uint = 2;

// Blobs, faces, fonts.
pub extern fn hb_blob_create(data: [*]const u8, length: c_uint, mode: c_uint, user_data: ?*anyopaque, destroy: DestroyFunc) ?*Blob;
pub extern fn hb_blob_destroy(blob: ?*Blob) void;
pub extern fn hb_blob_get_data(blob: ?*Blob, length: *c_uint) [*]const u8;
pub extern fn hb_blob_get_length(blob: ?*Blob) c_uint;

pub extern fn hb_face_count(blob: ?*Blob) c_uint;
pub extern fn hb_face_create(blob: ?*Blob, index: c_uint) ?*Face;
pub extern fn hb_face_create_or_fail(blob: ?*Blob, index: c_uint) ?*Face;
pub extern fn hb_face_destroy(face: ?*Face) void;
pub extern fn hb_face_reference_table(face: ?*const Face, tag: u32) ?*Blob;
pub extern fn hb_face_get_glyph_count(face: ?*const Face) c_uint;

pub extern fn hb_font_create(face: ?*Face) ?*Font;
pub extern fn hb_font_create_sub_font(parent: ?*Font) ?*Font;
pub extern fn hb_font_destroy(font: ?*Font) void;
pub extern fn hb_font_get_face(font: ?*Font) ?*Face;
pub extern fn hb_font_set_variations(font: ?*Font, variations: [*]const Variation, length: c_uint) void;
pub extern fn hb_font_get_nominal_glyph(font: ?*Font, unicode: u32, glyph: *u32) c_int;
pub extern fn hb_font_draw_glyph_or_fail(font: ?*Font, glyph: u32, dfuncs: ?*DrawFuncs, draw_data: ?*anyopaque) c_int;
pub extern fn hb_font_paint_glyph_or_fail(font: ?*Font, glyph: u32, pfuncs: ?*PaintFuncs, paint_data: ?*anyopaque, palette_index: c_uint, foreground: u32) c_int;

// OpenType metrics, variations, colour and names.
pub extern fn hb_ot_metrics_get_position(font: ?*Font, metrics_tag: u32, position: *i32) c_int;
pub extern fn hb_ot_var_get_axis_count(face: ?*Face) c_uint;
pub extern fn hb_ot_var_find_axis_info(face: ?*Face, axis_tag: u32, axis_info: *VarAxisInfo) c_int;
pub extern fn hb_ot_var_get_axis_infos(face: ?*Face, start_offset: c_uint, axes_count: *c_uint, axes_array: [*]VarAxisInfo) c_uint;
pub extern fn hb_ot_color_glyph_has_paint(face: ?*Face, glyph: u32) c_int;
pub extern fn hb_ot_color_glyph_get_layers(face: ?*Face, glyph: u32, start_offset: c_uint, layer_count: *c_uint, layers: ?[*]ColorLayer) c_uint;
pub extern fn hb_ot_color_glyph_reference_svg(face: ?*Face, glyph: u32) ?*Blob;
pub extern fn hb_ot_color_glyph_reference_png(font: ?*Font, glyph: u32) ?*Blob;
pub extern fn hb_ot_color_glyph_get_svg_document_index(face: ?*Face, glyph: u32, index: *c_uint) c_int;
pub extern fn hb_ot_color_get_svg_document_glyph_range(face: ?*Face, index: c_uint, start: *u32, end: *u32) c_int;
pub extern fn hb_ot_color_palette_get_count(face: ?*Face) c_uint;
pub extern fn hb_ot_color_palette_get_colors(face: ?*Face, palette_index: c_uint, start_offset: c_uint, color_count: *c_uint, colors: ?[*]u32) c_uint;

// Draw and paint callbacks. `paint_data` and `draw_data` are ours.
pub const DrawMoveTo = *const fn (?*DrawFuncs, ?*anyopaque, ?*anyopaque, f32, f32, ?*anyopaque) callconv(.c) void;
pub const DrawLineTo = DrawMoveTo;
pub const DrawQuadraticTo = *const fn (?*DrawFuncs, ?*anyopaque, ?*anyopaque, f32, f32, f32, f32, ?*anyopaque) callconv(.c) void;
pub const DrawCubicTo = *const fn (?*DrawFuncs, ?*anyopaque, ?*anyopaque, f32, f32, f32, f32, f32, f32, ?*anyopaque) callconv(.c) void;
pub const DrawClosePath = *const fn (?*DrawFuncs, ?*anyopaque, ?*anyopaque, ?*anyopaque) callconv(.c) void;

pub extern fn hb_draw_funcs_create() ?*DrawFuncs;
pub extern fn hb_draw_funcs_destroy(dfuncs: ?*DrawFuncs) void;
pub extern fn hb_draw_funcs_set_move_to_func(dfuncs: ?*DrawFuncs, func: DrawMoveTo, user_data: ?*anyopaque, destroy: DestroyFunc) void;
pub extern fn hb_draw_funcs_set_line_to_func(dfuncs: ?*DrawFuncs, func: DrawLineTo, user_data: ?*anyopaque, destroy: DestroyFunc) void;
pub extern fn hb_draw_funcs_set_quadratic_to_func(dfuncs: ?*DrawFuncs, func: DrawQuadraticTo, user_data: ?*anyopaque, destroy: DestroyFunc) void;
pub extern fn hb_draw_funcs_set_cubic_to_func(dfuncs: ?*DrawFuncs, func: DrawCubicTo, user_data: ?*anyopaque, destroy: DestroyFunc) void;
pub extern fn hb_draw_funcs_set_close_path_func(dfuncs: ?*DrawFuncs, func: DrawClosePath, user_data: ?*anyopaque, destroy: DestroyFunc) void;

pub const PaintPushTransform = *const fn (?*PaintFuncs, ?*anyopaque, f32, f32, f32, f32, f32, f32, ?*anyopaque) callconv(.c) void;
pub const PaintPopTransform = *const fn (?*PaintFuncs, ?*anyopaque, ?*anyopaque) callconv(.c) void;
pub const PaintPushClipGlyph = *const fn (?*PaintFuncs, ?*anyopaque, u32, ?*Font, ?*anyopaque) callconv(.c) void;
pub const PaintPushClipRectangle = *const fn (?*PaintFuncs, ?*anyopaque, f32, f32, f32, f32, ?*anyopaque) callconv(.c) void;
pub const PaintPopClip = *const fn (?*PaintFuncs, ?*anyopaque, ?*anyopaque) callconv(.c) void;
pub const PaintColor = *const fn (?*PaintFuncs, ?*anyopaque, c_int, u32, ?*anyopaque) callconv(.c) void;
pub const PaintLinearGradient = *const fn (?*PaintFuncs, ?*anyopaque, ?*ColorLine, f32, f32, f32, f32, f32, f32, ?*anyopaque) callconv(.c) void;
pub const PaintRadialGradient = *const fn (?*PaintFuncs, ?*anyopaque, ?*ColorLine, f32, f32, f32, f32, f32, f32, ?*anyopaque) callconv(.c) void;
pub const PaintSweepGradient = *const fn (?*PaintFuncs, ?*anyopaque, ?*ColorLine, f32, f32, f32, f32, ?*anyopaque) callconv(.c) void;
pub const PaintPushGroup = *const fn (?*PaintFuncs, ?*anyopaque, ?*anyopaque) callconv(.c) void;
pub const PaintPopGroup = *const fn (?*PaintFuncs, ?*anyopaque, c_uint, ?*anyopaque) callconv(.c) void;

pub extern fn hb_paint_funcs_create() ?*PaintFuncs;
pub extern fn hb_paint_funcs_destroy(pfuncs: ?*PaintFuncs) void;
pub extern fn hb_paint_funcs_set_push_transform_func(pfuncs: ?*PaintFuncs, func: PaintPushTransform, user_data: ?*anyopaque, destroy: DestroyFunc) void;
pub extern fn hb_paint_funcs_set_pop_transform_func(pfuncs: ?*PaintFuncs, func: PaintPopTransform, user_data: ?*anyopaque, destroy: DestroyFunc) void;
pub extern fn hb_paint_funcs_set_push_clip_glyph_func(pfuncs: ?*PaintFuncs, func: PaintPushClipGlyph, user_data: ?*anyopaque, destroy: DestroyFunc) void;
pub extern fn hb_paint_funcs_set_push_clip_rectangle_func(pfuncs: ?*PaintFuncs, func: PaintPushClipRectangle, user_data: ?*anyopaque, destroy: DestroyFunc) void;
pub extern fn hb_paint_funcs_set_pop_clip_func(pfuncs: ?*PaintFuncs, func: PaintPopClip, user_data: ?*anyopaque, destroy: DestroyFunc) void;
pub extern fn hb_paint_funcs_set_color_func(pfuncs: ?*PaintFuncs, func: PaintColor, user_data: ?*anyopaque, destroy: DestroyFunc) void;
pub extern fn hb_paint_funcs_set_linear_gradient_func(pfuncs: ?*PaintFuncs, func: PaintLinearGradient, user_data: ?*anyopaque, destroy: DestroyFunc) void;
pub extern fn hb_paint_funcs_set_radial_gradient_func(pfuncs: ?*PaintFuncs, func: PaintRadialGradient, user_data: ?*anyopaque, destroy: DestroyFunc) void;
pub extern fn hb_paint_funcs_set_sweep_gradient_func(pfuncs: ?*PaintFuncs, func: PaintSweepGradient, user_data: ?*anyopaque, destroy: DestroyFunc) void;
pub extern fn hb_paint_funcs_set_push_group_func(pfuncs: ?*PaintFuncs, func: PaintPushGroup, user_data: ?*anyopaque, destroy: DestroyFunc) void;
pub extern fn hb_paint_funcs_set_pop_group_func(pfuncs: ?*PaintFuncs, func: PaintPopGroup, user_data: ?*anyopaque, destroy: DestroyFunc) void;

pub extern fn hb_color_line_get_color_stops(color_line: ?*ColorLine, start: c_uint, count: *c_uint, color_stops: ?[*]ColorStop) c_uint;
pub extern fn hb_color_line_get_extend(color_line: ?*ColorLine) c_uint;

// Buffers and shaping.
pub extern fn hb_buffer_create() ?*Buffer;
pub extern fn hb_buffer_destroy(buffer: ?*Buffer) void;
pub extern fn hb_buffer_add_utf8(buffer: ?*Buffer, text: [*]const u8, text_length: c_int, item_offset: c_uint, item_length: c_int) void;
pub extern fn hb_buffer_set_direction(buffer: ?*Buffer, direction: c_uint) void;
pub extern fn hb_buffer_set_script(buffer: ?*Buffer, script: u32) void;
pub extern fn hb_buffer_set_language(buffer: ?*Buffer, language: ?*Language) void;
pub extern fn hb_buffer_set_cluster_level(buffer: ?*Buffer, level: c_uint) void;
pub extern fn hb_buffer_get_length(buffer: ?*const Buffer) c_uint;
pub extern fn hb_buffer_clear_contents(buffer: ?*Buffer) void;
pub extern fn hb_buffer_get_glyph_infos(buffer: ?*Buffer, length: *c_uint) [*]GlyphInfo;
pub extern fn hb_buffer_get_glyph_positions(buffer: ?*Buffer, length: *c_uint) [*]GlyphPosition;
pub extern fn hb_shape_full(font: ?*Font, buffer: ?*Buffer, features: ?[*]const Feature, num_features: c_uint, shaper_list: ?[*]const ?[*:0]const u8) c_int;
pub extern fn hb_language_from_string(str: [*]const u8, len: c_int) ?*Language;

// Unicode.
pub extern fn hb_unicode_funcs_get_default() ?*UnicodeFuncs;
pub extern fn hb_unicode_compose(ufuncs: ?*UnicodeFuncs, a: u32, b: u32, ab: *u32) c_int;
pub extern fn hb_unicode_decompose(ufuncs: ?*UnicodeFuncs, ab: u32, a: *u32, b: *u32) c_int;
pub extern fn hb_unicode_script(ufuncs: ?*UnicodeFuncs, unicode: u32) u32;
pub extern fn hb_script_from_iso15924_tag(tag: u32) u32;
