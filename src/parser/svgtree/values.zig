//! How attribute values are read: every `FromValue` impl of usvg in one place.
//! Ports of the impls in `usvg/src/parser/svgtree/mod.rs`, `style.rs`,
//! `text.rs`, `filter.rs` and `converter.rs`.
//!
//! `parseValue(T, ...)` is the single entry: a comptime switch on `T`. Opacity
//! has its own function, `parseOpacity`, because it is an `f32` in Zig.
const std = @import("std");
const log = std.log.scoped(.zvg);
const Allocator = std.mem.Allocator;
const svgtypes = @import("../../svgtypes/root.zig");
const tree = @import("../../tree.zig");
const pathlib = @import("../../path/root.zig");
const scalar = @import("../../path/scalar.zig");
const root = @import("root.zig");
const converter = @import("../converter.zig");

const SvgNode = root.SvgNode;
const AId = root.AId;

/// Reads `value` as `T`, the way the Rust `FromValue` impl for `T` does.
/// `node` and `aid` say where the value is from: links and `currentColor` need them.
/// Null when the value does not parse. Lists are allocated from the document's arena;
/// if that runs out, the list is null and an error is logged.
pub fn parseValue(comptime T: type, node: SvgNode, aid: AId, value: []const u8) ?T {
    switch (T) {
        []const u8 => return value,
        f32 => return parseNumber(value),
        svgtypes.Length => return svgtypes.Length.fromStr(value) catch null,
        tree.Transform => return parseTransform(value),
        svgtypes.TransformOrigin => return svgtypes.TransformOrigin.fromStr(value) catch null,
        svgtypes.ViewBox => return svgtypes.ViewBox.fromStr(value) catch null,
        svgtypes.AspectRatio => return svgtypes.AspectRatio.fromStr(value) catch null,
        svgtypes.PaintOrder => return svgtypes.PaintOrder.fromStr(value) catch null,
        svgtypes.Color => return parseColor(node, aid, value),
        svgtypes.Angle => return svgtypes.Angle.fromStr(value) catch null,
        []const f32 => return parseNumberList(node.document().arena, value),
        []const svgtypes.Length => return parseLengthList(node.document().arena, value),
        []const svgtypes.FilterValue => return parseFilterValueList(node.document().arena, value),
        SvgNode => return parseLink(node, aid, value),

        tree.Units => return parseEnum(tree.Units, value, .{
            .{ "userSpaceOnUse", tree.Units.user_space_on_use },
            .{ "objectBoundingBox", tree.Units.object_bounding_box },
        }),
        tree.Visibility => return parseEnum(tree.Visibility, value, .{
            .{ "visible", tree.Visibility.visible },
            .{ "hidden", tree.Visibility.hidden },
            .{ "collapse", tree.Visibility.collapse },
        }),
        tree.SpreadMethod => return parseEnum(tree.SpreadMethod, value, .{
            .{ "pad", tree.SpreadMethod.pad },
            .{ "reflect", tree.SpreadMethod.reflect },
            .{ "repeat", tree.SpreadMethod.repeat },
        }),
        tree.FillRule => return parseEnum(tree.FillRule, value, .{
            .{ "nonzero", tree.FillRule.non_zero },
            .{ "evenodd", tree.FillRule.even_odd },
        }),
        tree.LineCap => return parseEnum(tree.LineCap, value, .{
            .{ "butt", tree.LineCap.butt },
            .{ "round", tree.LineCap.round },
            .{ "square", tree.LineCap.square },
        }),
        tree.LineJoin => return parseEnum(tree.LineJoin, value, .{
            .{ "miter", tree.LineJoin.miter },
            .{ "miter-clip", tree.LineJoin.miter_clip },
            .{ "round", tree.LineJoin.round },
            .{ "bevel", tree.LineJoin.bevel },
        }),
        tree.ShapeRendering => return parseEnum(tree.ShapeRendering, value, .{
            .{ "optimizeSpeed", tree.ShapeRendering.optimize_speed },
            .{ "crispEdges", tree.ShapeRendering.crisp_edges },
            .{ "auto", tree.ShapeRendering.geometric_precision },
            .{ "geometricPrecision", tree.ShapeRendering.geometric_precision },
        }),
        tree.TextRendering => return parseEnum(tree.TextRendering, value, .{
            .{ "optimizeSpeed", tree.TextRendering.optimize_speed },
            .{ "auto", tree.TextRendering.optimize_legibility },
            .{ "optimizeLegibility", tree.TextRendering.optimize_legibility },
            .{ "geometricPrecision", tree.TextRendering.geometric_precision },
        }),
        tree.ImageRendering => return parseEnum(tree.ImageRendering, value, .{
            .{ "auto", tree.ImageRendering.optimize_quality },
            .{ "optimizeQuality", tree.ImageRendering.optimize_quality },
            .{ "optimizeSpeed", tree.ImageRendering.optimize_speed },
            .{ "smooth", tree.ImageRendering.smooth },
            .{ "high-quality", tree.ImageRendering.high_quality },
            .{ "crisp-edges", tree.ImageRendering.crisp_edges },
            .{ "pixelated", tree.ImageRendering.pixelated },
        }),
        tree.BlendMode => {
            // `plus-lighter` is only valid for `mix-blend-mode`.
            if (aid == .mix_blend_mode and std.mem.eql(u8, value, "plus-lighter")) return .plus_lighter;
            return parseEnum(tree.BlendMode, value, .{
                .{ "normal", tree.BlendMode.normal },
                .{ "multiply", tree.BlendMode.multiply },
                .{ "screen", tree.BlendMode.screen },
                .{ "overlay", tree.BlendMode.overlay },
                .{ "darken", tree.BlendMode.darken },
                .{ "lighten", tree.BlendMode.lighten },
                .{ "color-dodge", tree.BlendMode.color_dodge },
                .{ "color-burn", tree.BlendMode.color_burn },
                .{ "hard-light", tree.BlendMode.hard_light },
                .{ "soft-light", tree.BlendMode.soft_light },
                .{ "difference", tree.BlendMode.difference },
                .{ "exclusion", tree.BlendMode.exclusion },
                .{ "hue", tree.BlendMode.hue },
                .{ "saturation", tree.BlendMode.saturation },
                .{ "color", tree.BlendMode.color },
                .{ "luminosity", tree.BlendMode.luminosity },
            });
        },
        tree.ColorInterpolation => return parseEnum(tree.ColorInterpolation, value, .{
            .{ "sRGB", tree.ColorInterpolation.srgb },
            .{ "linearRGB", tree.ColorInterpolation.linear_rgb },
        }),
        tree.TextAnchor => return parseEnum(tree.TextAnchor, value, .{
            .{ "start", tree.TextAnchor.start },
            .{ "middle", tree.TextAnchor.middle },
            .{ "end", tree.TextAnchor.end },
        }),
        tree.AlignmentBaseline => return parseEnum(tree.AlignmentBaseline, value, .{
            .{ "auto", tree.AlignmentBaseline.auto },
            .{ "baseline", tree.AlignmentBaseline.baseline },
            .{ "before-edge", tree.AlignmentBaseline.before_edge },
            .{ "text-before-edge", tree.AlignmentBaseline.text_before_edge },
            .{ "middle", tree.AlignmentBaseline.middle },
            .{ "central", tree.AlignmentBaseline.central },
            .{ "after-edge", tree.AlignmentBaseline.after_edge },
            .{ "text-after-edge", tree.AlignmentBaseline.text_after_edge },
            .{ "ideographic", tree.AlignmentBaseline.ideographic },
            .{ "alphabetic", tree.AlignmentBaseline.alphabetic },
            .{ "hanging", tree.AlignmentBaseline.hanging },
            .{ "mathematical", tree.AlignmentBaseline.mathematical },
        }),
        tree.DominantBaseline => return parseEnum(tree.DominantBaseline, value, .{
            .{ "auto", tree.DominantBaseline.auto },
            .{ "use-script", tree.DominantBaseline.use_script },
            .{ "no-change", tree.DominantBaseline.no_change },
            .{ "reset-size", tree.DominantBaseline.reset_size },
            .{ "ideographic", tree.DominantBaseline.ideographic },
            .{ "alphabetic", tree.DominantBaseline.alphabetic },
            .{ "hanging", tree.DominantBaseline.hanging },
            .{ "mathematical", tree.DominantBaseline.mathematical },
            .{ "central", tree.DominantBaseline.central },
            .{ "middle", tree.DominantBaseline.middle },
            .{ "text-after-edge", tree.DominantBaseline.text_after_edge },
            .{ "text-before-edge", tree.DominantBaseline.text_before_edge },
        }),
        tree.LengthAdjust => return parseEnum(tree.LengthAdjust, value, .{
            .{ "spacing", tree.LengthAdjust.spacing },
            .{ "spacingAndGlyphs", tree.LengthAdjust.spacing_and_glyphs },
        }),
        tree.FontStyle => return parseEnum(tree.FontStyle, value, .{
            .{ "normal", tree.FontStyle.normal },
            .{ "italic", tree.FontStyle.italic },
            .{ "oblique", tree.FontStyle.oblique },
        }),
        converter.Isolation => return parseEnum(converter.Isolation, value, .{
            .{ "auto", converter.Isolation.auto },
            .{ "isolate", converter.Isolation.isolate },
        }),
        else => @compileError("no attribute parser for " ++ @typeName(T)),
    }
}

/// Reads an opacity: a number or a percentage, clamped to 0..1.
pub fn parseOpacity(value: []const u8) ?f32 {
    const opacity = svgtypes.parseNumberOrPercent(value) catch return null;
    return scalar.normalizedClamped(@floatCast(opacity));
}

/// Reads a number. Any `f64` that the text gives is rounded to `f32`.
pub fn parseNumber(value: []const u8) ?f32 {
    const n = svgtypes.Number.fromStr(value) catch return null;
    return @floatCast(n.value);
}

/// A transform. A matrix that is not invertible reads as the identity.
pub fn parseTransform(value: []const u8) ?pathlib.Transform {
    const ts = svgtypes.Transform.fromStr(value) catch return null;
    const t = pathlib.Transform.fromRow(
        @floatCast(ts.a),
        @floatCast(ts.b),
        @floatCast(ts.c),
        @floatCast(ts.d),
        @floatCast(ts.e),
        @floatCast(ts.f),
    );
    if (t.isValid()) return t;
    return pathlib.Transform.identity;
}

/// A colour. `currentColor` is the `color` of the parent for the `color` attribute,
/// and the element's own `color` for the others.
fn parseColor(node: SvgNode, aid: AId, value: []const u8) ?svgtypes.Color {
    if (!std.ascii.eqlIgnoreCase(trimRust(value), "currentColor")) {
        return svgtypes.Color.fromStr(value) catch null;
    }

    // In `color`, `currentColor` resolves to the inherited value.
    if (aid == .color) {
        const parent = node.parentElement();
        return if (parent) |p| p.currentColor() else svgtypes.Color.black;
    }

    return node.currentColor();
}

/// The target of a reference. `href` is an IRI (`#id`), other attributes take a
/// `url(#id)` form. Null when the target is not in the document.
fn parseLink(node: SvgNode, aid: AId, value: []const u8) ?SvgNode {
    const id = if (aid == .href)
        (svgtypes.IRI.fromStr(value) catch return null).value
    else
        (svgtypes.FuncIRI.fromStr(value) catch return null).value;
    return node.document().elementById(id);
}

/// A list of numbers, each read as `f32`. One bad item makes the whole list null.
fn parseNumberList(arena: Allocator, value: []const u8) ?[]const f32 {
    var list: std.ArrayList(f32) = .empty;
    var it = svgtypes.NumberListParser.init(value);
    while (true) {
        const item = it.next() catch return null;
        const n = item orelse break;
        list.append(arena, @floatCast(n)) catch |err| {
            logOutOfMemory(err);
            return null;
        };
    }
    return list.toOwnedSlice(arena) catch |err| {
        logOutOfMemory(err);
        return null;
    };
}

/// A list of lengths. One bad item makes the whole list null.
fn parseLengthList(arena: Allocator, value: []const u8) ?[]const svgtypes.Length {
    var list: std.ArrayList(svgtypes.Length) = .empty;
    var it = svgtypes.LengthListParser.init(value);
    while (true) {
        const item = it.next() catch return null;
        const n = item orelse break;
        list.append(arena, n) catch |err| {
            logOutOfMemory(err);
            return null;
        };
    }
    return list.toOwnedSlice(arena) catch |err| {
        logOutOfMemory(err);
        return null;
    };
}

/// A `filter` value list. One bad item makes the whole list null.
fn parseFilterValueList(arena: Allocator, value: []const u8) ?[]const svgtypes.FilterValue {
    var list: std.ArrayList(svgtypes.FilterValue) = .empty;
    var it = svgtypes.FilterValueListParser.init(value);
    while (true) {
        const item = it.next() catch return null;
        const f = item orelse break;
        list.append(arena, f) catch |err| {
            logOutOfMemory(err);
            return null;
        };
    }
    return list.toOwnedSlice(arena) catch |err| {
        logOutOfMemory(err);
        return null;
    };
}

/// Exact match against the names in `pairs`, as Rust's `match value { .. }`.
fn parseEnum(comptime E: type, value: []const u8, comptime pairs: anytype) ?E {
    const map = comptime std.StaticStringMap(E).initComptime(pairs);
    return map.get(value);
}

/// Logs that a list could not be stored. The attribute then reads as missing.
fn logOutOfMemory(err: Allocator.Error) void {
    log.err("Out of memory while reading an attribute list: {t}", .{err});
}

/// Rust's `str::trim`: removes the Unicode whitespace from both ends.
pub fn trimRust(s: []const u8) []const u8 {
    var start: usize = 0;
    while (start < s.len) {
        const len = std.unicode.utf8ByteSequenceLength(s[start]) catch break;
        if (start + len > s.len) break;
        const cp = std.unicode.utf8Decode(s[start .. start + len]) catch break;
        if (!isWhitespace(cp)) break;
        start += len;
    }

    var end: usize = s.len;
    while (end > start) {
        var begin = end - 1;
        while (begin > start and (s[begin] & 0xC0) == 0x80) begin -= 1;
        const cp = std.unicode.utf8Decode(s[begin..end]) catch break;
        if (!isWhitespace(cp)) break;
        end = begin;
    }
    return s[start..end];
}

/// Rust's `str::trim().is_empty()`.
pub fn isBlank(s: []const u8) bool {
    return trimRust(s).len == 0;
}

/// The Unicode `White_Space` property, as Rust's `char::is_whitespace`.
fn isWhitespace(cp: u21) bool {
    return switch (cp) {
        0x09...0x0D, 0x20, 0x85, 0xA0, 0x1680, 0x2000...0x200A, 0x2028, 0x2029, 0x202F, 0x205F, 0x3000 => true,
        else => false,
    };
}

test "trimRust removes unicode whitespace at both ends" {
    try std.testing.expectEqualStrings("a b", trimRust(" \t a b\u{00A0}\n"));
    try std.testing.expectEqualStrings("", trimRust(" \u{3000} "));
    try std.testing.expect(isBlank("\r\n"));
    try std.testing.expect(!isBlank(" x "));
}

test "parseEnum matches whole names only" {
    try std.testing.expectEqual(tree.Units.object_bounding_box, parseEnum(tree.Units, "objectBoundingBox", .{
        .{ "userSpaceOnUse", tree.Units.user_space_on_use },
        .{ "objectBoundingBox", tree.Units.object_bounding_box },
    }).?);
    try std.testing.expectEqual(@as(?tree.Units, null), parseEnum(tree.Units, "object", .{
        .{ "objectBoundingBox", tree.Units.object_bounding_box },
    }));
}
