//! Port of resvg/crates/svgtypes/src/font.rs.
//!
//! The Rust functions that return a `Vec` take an arena here; the lists are
//! allocated from it.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Error = @import("error.zig").Error;
const Stream = @import("stream.zig").Stream;
const trimUnicode = @import("stream.zig").trimUnicode;
const Length = @import("length.zig").Length;
const LengthUnit = @import("length.zig").LengthUnit;
const length = @import("length.zig");

/// Parses a list of font families and generic families from a string.
pub fn parseFontFamilies(arena: Allocator, text: []const u8) (Error || Allocator.Error)![]const FontFamily {
    var s = Stream{ .text = text };
    var families: std.ArrayList(FontFamily) = .empty;
    while (true) {
        s.skipSpaces();
        const family: FontFamily = if (s.peek() == '\'' or s.peek() == '"')
            .{ .named = try s.parseQuotedString() }
        else blk: {
            var idents: std.ArrayList([]const u8) = .empty;
            while (!(s.peek() == null or s.peek() == ',')) {
                try idents.append(arena, try s.parseIdent());
                s.skipSpaces();
            }
            // TODO: No CSS keyword must be matched as a family name...
            const joined = try std.mem.join(arena, " ", idents.items);
            if (std.mem.eql(u8, joined, "serif")) break :blk .serif;
            if (std.mem.eql(u8, joined, "sans-serif")) break :blk .sans_serif;
            if (std.mem.eql(u8, joined, "cursive")) break :blk .cursive;
            if (std.mem.eql(u8, joined, "fantasy")) break :blk .fantasy;
            if (std.mem.eql(u8, joined, "monospace")) break :blk .monospace;
            break :blk .{ .named = joined };
        };
        // An empty name is not a family.
        const is_empty_name = switch (family) {
            .named => |n| n.len == 0,
            else => false,
        };
        if (!is_empty_name) try families.append(arena, family);

        s.skipSpaces();
        if (s.atEnd()) return families.toOwnedSlice(arena);
        try s.expect(",");
    }
}

/// A type of font family.
pub const FontFamily = union(enum) {
    /// A serif font.
    serif,
    /// A sans-serif font.
    sans_serif,
    /// A cursive font.
    cursive,
    /// A fantasy font.
    fantasy,
    /// A monospace font.
    monospace,
    /// A custom named font.
    named: []const u8,

    /// Same as Rust's `PartialEq`.
    pub fn eql(a: FontFamily, b: FontFamily) bool {
        return switch (a) {
            .named => |n| switch (b) {
                .named => |m| std.mem.eql(u8, n, m),
                else => false,
            },
            else => std.meta.activeTag(a) == std.meta.activeTag(b),
        };
    }

    /// Same as Rust's `Display`: a named family is quoted.
    pub fn format(self: FontFamily, w: *std.Io.Writer) std.Io.Writer.Error!void {
        switch (self) {
            .monospace => try w.writeAll("monospace"),
            .serif => try w.writeAll("serif"),
            .sans_serif => try w.writeAll("sans-serif"),
            .cursive => try w.writeAll("cursive"),
            .fantasy => try w.writeAll("fantasy"),
            .named => |s| try w.print("\"{s}\"", .{s}),
        }
    }
};

/// The values of a [`font` shorthand](https://www.w3.org/TR/css-fonts-3/#font-prop).
pub const FontShorthand = struct {
    /// The font style.
    font_style: ?[]const u8,
    /// The font variant.
    font_variant: ?[]const u8,
    /// The font weight.
    font_weight: ?[]const u8,
    /// The font stretch.
    font_stretch: ?[]const u8,
    /// The font size.
    font_size: []const u8,
    /// The font family.
    font_family: []const u8,

    /// Parses the `font` shorthand from a string.
    ///
    /// [font]: https://www.w3.org/TR/css-fonts-3/#font-prop
    pub fn fromStr(text: []const u8) Error!FontShorthand {
        var stream = Stream{ .text = text };
        stream.skipSpaces();
        var font_style: ?[]const u8 = null;
        var font_variant: ?[]const u8 = null;
        var font_weight: ?[]const u8 = null;
        var font_stretch: ?[]const u8 = null;
        for (0..4) |_| {
            const start = stream;
            const is_weight = blk: {
                const l = length.parseLength(&stream) catch break :blk false;
                break :blk l.unit == .none and l.number >= 1.0 and l.number <= 1000.0;
            };
            if (is_weight) {
                font_weight = stream.sliceBack(start.pos);
                stream.skipSpaces();
                continue;
            }
            stream = start;
            const ident = stream.consumeAsciiIdent();
            if (std.mem.eql(u8, ident, "normal")) {
                // We ignore normal because it's ambiguous to which it belongs and all
                // other attributes need to be reset anyway.
            } else if (std.mem.eql(u8, ident, "small-caps")) {
                font_variant = ident;
            } else if (std.mem.eql(u8, ident, "italic") or std.mem.eql(u8, ident, "oblique")) {
                font_style = ident;
            } else if (std.mem.eql(u8, ident, "bold") or std.mem.eql(u8, ident, "bolder") or std.mem.eql(u8, ident, "lighter")) {
                font_weight = ident;
            } else if (isStretch(ident)) {
                font_stretch = ident;
            } else {
                // Not one of the 4 properties, so we backtrack and then start
                // passing font size and family.
                stream = start;
                break;
            }
            stream.skipSpaces();
        }

        if (stream.atEnd()) return error.UnexpectedEnd;

        const size_pos = stream.pos;
        if (stream.isNumberStart()) {
            // A font size such as '15pt'.
            _ = try length.parseLength(&stream);
        } else {
            // A font size like 'xx-large'.
            const size = stream.consumeAsciiIdent();
            if (!isFontSizeKeyword(size)) return error.UnexpectedData;
        }
        const font_size = stream.sliceBack(size_pos);

        stream.skipSpaces();
        if (stream.eat("/")) {
            // We should ignore line height since it has no effect in SVG.
            stream.skipSpaces();
            if (!stream.eat("normal")) {
                _ = try length.parseLength(&stream);
            }
            stream.skipSpaces();
        }

        if (stream.atEnd()) return error.UnexpectedEnd;

        const font_family = stream.rest();
        return .{
            .font_style = font_style,
            .font_variant = font_variant,
            .font_weight = font_weight,
            .font_stretch = font_stretch,
            .font_size = font_size,
            .font_family = font_family,
        };
    }
};

fn isStretch(ident: []const u8) bool {
    const stretches = [_][]const u8{
        "ultra-condensed", "extra-condensed", "condensed",      "semi-condensed",
        "semi-expanded",   "expanded",        "extra-expanded", "ultra-expanded",
    };
    for (stretches) |s| {
        if (std.mem.eql(u8, ident, s)) return true;
    }
    return false;
}

fn isFontSizeKeyword(size: []const u8) bool {
    const sizes = [_][]const u8{
        "xx-small", "x-small",  "small",     "medium", "large",
        "x-large",  "xx-large", "xxx-large", "larger", "smaller",
    };
    for (sizes) |s| {
        if (std.mem.eql(u8, size, s)) return true;
    }
    return false;
}

/// An OpenType feature setting.
pub const FontFeature = struct {
    /// The feature tag.
    tag: [4]u8,
    /// The feature value: 0 disables the feature, 1 enables it,
    /// and larger values select an alternate.
    value: u32,
};

fn isPlusOrDigit(c: u8) bool {
    return c == '+' or (c >= '0' and c <= '9');
}

fn isAsciiPrintable(b: u8) bool {
    return b >= 0x20 and b <= 0x7E;
}

/// Parses a [`font-feature-settings`] value.
///
/// [`font-feature-settings`]: https://www.w3.org/TR/css-fonts-4/#font-feature-settings-prop
pub fn parseFontFeatureSettings(arena: Allocator, text: []const u8) (Error || Allocator.Error)![]const FontFeature {
    if (std.mem.eql(u8, trimUnicode(text), "normal")) return &.{};

    var s = Stream{ .text = text };
    var features: std.ArrayList(FontFeature) = .empty;
    while (true) {
        s.skipSpaces();
        const quoted = try s.parseQuotedString();
        if (quoted.len != 4) return error.InvalidValue;
        const tag: [4]u8 = quoted[0..4].*;
        for (tag) |b| {
            if (!isAsciiPrintable(b)) return error.InvalidValue;
        }

        s.skipSpaces();
        const value: u32 = switch (s.peek() orelse ',') {
            ',' => 1,
            '+', '0'...'9' => blk: {
                const digits = s.takeWhile(isPlusOrDigit);
                break :blk std.fmt.parseInt(u32, digits, 10) catch return error.InvalidNumber;
            },
            else => blk: {
                const ident = s.consumeAsciiIdent();
                if (std.mem.eql(u8, ident, "on")) break :blk 1;
                if (std.mem.eql(u8, ident, "off")) break :blk 0;
                return error.InvalidValue;
            },
        };
        try features.append(arena, .{ .tag = tag, .value = value });

        s.skipSpaces();
        if (s.atEnd()) return features.toOwnedSlice(arena);
        try s.expect(",");
    }
}

/// Parses a [`font-variant-numeric`] value into the OpenType features it enables.
///
/// [`font-variant-numeric`]: https://www.w3.org/TR/css-fonts-4/#font-variant-numeric-prop
pub fn parseFontVariantNumeric(arena: Allocator, text: []const u8) (Error || Allocator.Error)![]const FontFeature {
    if (std.mem.eql(u8, trimUnicode(text), "normal")) return &.{};

    var groups = [_]?[4]u8{ null, null, null, null, null };
    var it = std.mem.tokenizeAny(u8, text, " \t\n\r\x0c");
    while (it.next()) |keyword| {
        const group_tag: struct { usize, *const [4]u8 } = if (std.mem.eql(u8, keyword, "lining-nums"))
            .{ 0, "lnum" }
        else if (std.mem.eql(u8, keyword, "oldstyle-nums"))
            .{ 0, "onum" }
        else if (std.mem.eql(u8, keyword, "proportional-nums"))
            .{ 1, "pnum" }
        else if (std.mem.eql(u8, keyword, "tabular-nums"))
            .{ 1, "tnum" }
        else if (std.mem.eql(u8, keyword, "diagonal-fractions"))
            .{ 2, "frac" }
        else if (std.mem.eql(u8, keyword, "stacked-fractions"))
            .{ 2, "afrc" }
        else if (std.mem.eql(u8, keyword, "ordinal"))
            .{ 3, "ordn" }
        else if (std.mem.eql(u8, keyword, "slashed-zero"))
            .{ 4, "zero" }
        else
            return error.InvalidValue;

        const group, const tag = group_tag;
        const previous = groups[group];
        groups[group] = tag.*;
        if (previous != null) return error.InvalidValue;
    }

    var features: std.ArrayList(FontFeature) = .empty;
    for (groups) |maybe_tag| {
        if (maybe_tag) |tag| try features.append(arena, .{ .tag = tag, .value = 1 });
    }
    if (features.items.len == 0) return error.InvalidValue;
    return features.toOwnedSlice(arena);
}

fn expectFamilies(text: []const u8, expected: []const FontFamily) !void {
    var arena_impl = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_impl.deinit();
    const got = try parseFontFamilies(arena_impl.allocator(), text);
    try std.testing.expectEqualDeep(expected, got);
}

test "font families" {
    try expectFamilies("Times New Roman", &.{.{ .named = "Times New Roman" }});
    try expectFamilies("serif", &.{.serif});
    try expectFamilies("sans-serif", &.{.sans_serif});
    try expectFamilies("cursive", &.{.cursive});
    try expectFamilies("fantasy", &.{.fantasy});
    try expectFamilies("monospace", &.{.monospace});
    try expectFamilies("'Times New Roman'", &.{.{ .named = "Times New Roman" }});
    try expectFamilies("'Times New Roman', sans-serif", &.{ .{ .named = "Times New Roman" }, .sans_serif });
    try expectFamilies("Arial, sans-serif, 'fantasy'", &.{ .{ .named = "Arial" }, .sans_serif, .{ .named = "fantasy" } });
    try expectFamilies("    Arial  , monospace  , 'fantasy'", &.{ .{ .named = "Arial" }, .monospace, .{ .named = "fantasy" } });
    try expectFamilies("Times    New Roman", &.{.{ .named = "Times New Roman" }});
    try expectFamilies("\"Times New Roman\", sans-serif, sans-serif, \"Arial\"", &.{
        .{ .named = "Times New Roman" }, .sans_serif, .sans_serif, .{ .named = "Arial" },
    });
    try expectFamilies("Times New Roman,,,Arial", &.{ .{ .named = "Times New Roman" }, .{ .named = "Arial" } });
    try expectFamilies("简体中文,sans-serif  , ,\"日本語フォント\",Arial", &.{
        .{ .named = "简体中文" },
        .sans_serif,
        .{ .named = "日本語フォント" },
        .{ .named = "Arial" },
    });
    try expectFamilies("", &.{});
    try expectFamilies("México, café, sans-serif", &.{ .{ .named = "México" }, .{ .named = "café" }, .sans_serif });
    try expectFamilies("--a, -b", &.{ .{ .named = "--a" }, .{ .named = "-b" } });
    try expectFamilies("'Arial' , serif", &.{ .{ .named = "Arial" }, .serif });
}

test "font family errors" {
    var arena_impl = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_impl.deinit();
    const a = arena_impl.allocator();
    try std.testing.expectError(error.InvalidValue, parseFontFamilies(a, "Red/Black, sans-serif"));
    try std.testing.expectError(error.UnexpectedData, parseFontFamilies(a, "\"Lucida\" Grande, sans-serif"));
    try std.testing.expectError(error.InvalidValue, parseFontFamilies(a, "Ahem!, sans-serif"));
    try std.testing.expectError(error.InvalidValue, parseFontFamilies(a, "test@foo, sans-serif"));
    try std.testing.expectError(error.InvalidValue, parseFontFamilies(a, "#POUND, sans-serif"));
    try std.testing.expectError(error.InvalidValue, parseFontFamilies(a, "Hawaii 5-0, sans-serif"));
    try std.testing.expectError(error.InvalidValue, parseFontFamilies(a, "Arial×Bold, sans-serif"));
    try std.testing.expectError(error.InvalidValue, parseFontFamilies(a, "-, sans-serif"));
}

test "font shorthand" {
    try std.testing.expectEqualDeep(FontShorthand{ .font_style = null, .font_variant = null, .font_weight = null, .font_stretch = null, .font_size = "12pt", .font_family = "sans-serif" }, try FontShorthand.fromStr("12pt/14pt sans-serif"));
    try std.testing.expectEqualDeep(FontShorthand{ .font_style = null, .font_variant = null, .font_weight = null, .font_stretch = null, .font_size = "80%", .font_family = "sans-serif" }, try FontShorthand.fromStr("80% sans-serif"));
    try std.testing.expectEqualDeep(FontShorthand{ .font_style = "italic", .font_variant = null, .font_weight = "bold", .font_stretch = null, .font_size = "large", .font_family = "Palatino, serif" }, try FontShorthand.fromStr("bold italic large Palatino, serif"));
    try std.testing.expectEqualDeep(FontShorthand{ .font_style = null, .font_variant = null, .font_weight = null, .font_stretch = null, .font_size = "x-large", .font_family = "\"new century schoolbook\", serif" }, try FontShorthand.fromStr("x-large/110% \"new century schoolbook\", serif"));
    try std.testing.expectEqualDeep(FontShorthand{ .font_style = null, .font_variant = "small-caps", .font_weight = null, .font_stretch = null, .font_size = "120%", .font_family = "fantasy" }, try FontShorthand.fromStr("normal small-caps 120%/120% fantasy"));
    try std.testing.expectEqualDeep(FontShorthand{ .font_style = "oblique", .font_variant = null, .font_weight = null, .font_stretch = "condensed", .font_size = "12pt", .font_family = "\"Helvetica Neue\", serif" }, try FontShorthand.fromStr("condensed oblique 12pt \"Helvetica Neue\", serif"));
    try std.testing.expectEqualDeep(FontShorthand{ .font_style = "italic", .font_variant = null, .font_weight = "500", .font_stretch = null, .font_size = "2em", .font_family = "sans-serif, 'Noto Sans'" }, try FontShorthand.fromStr("italic 500 2em sans-serif, 'Noto Sans'"));
    try std.testing.expectEqualDeep(FontShorthand{ .font_style = null, .font_variant = null, .font_weight = null, .font_stretch = null, .font_size = "xxx-large", .font_family = "'Noto Sans'" }, try FontShorthand.fromStr("xxx-large 'Noto Sans'"));
    try std.testing.expectEqualDeep(FontShorthand{ .font_style = "italic", .font_variant = "small-caps", .font_weight = null, .font_stretch = null, .font_size = "xx-small", .font_family = "Times" }, try FontShorthand.fromStr("small-caps normal normal italic xx-small Times"));
    try std.testing.expectEqualDeep(FontShorthand{ .font_style = "italic", .font_variant = null, .font_weight = "350", .font_stretch = null, .font_size = "12px", .font_family = "serif" }, try FontShorthand.fromStr("350 italic 12px serif"));
    try std.testing.expectEqualDeep(FontShorthand{ .font_style = null, .font_variant = null, .font_weight = null, .font_stretch = null, .font_size = ".5em", .font_family = "serif" }, try FontShorthand.fromStr(".5em serif"));
    try std.testing.expectEqualDeep(FontShorthand{ .font_style = null, .font_variant = null, .font_weight = null, .font_stretch = null, .font_size = "12px", .font_family = "serif" }, try FontShorthand.fromStr("12px/normal serif"));
}

test "font shorthand errors" {
    try std.testing.expectError(error.UnexpectedEnd, FontShorthand.fromStr(""));
    try std.testing.expectError(error.UnexpectedData, FontShorthand.fromStr("Noto Sans"));
    try std.testing.expectError(error.UnexpectedEnd, FontShorthand.fromStr("12pt  "));
    try std.testing.expectError(error.UnexpectedData, FontShorthand.fromStr("something 12pt 'Noto Sans'"));
    try std.testing.expectError(error.UnexpectedData, FontShorthand.fromStr("'Noto Sans' 13pt"));
    try std.testing.expectError(error.UnexpectedData, FontShorthand.fromStr("small-caps normal normal normal italic xx-large Times"));
}

fn ft(tag: *const [4]u8, value: u32) FontFeature {
    return .{ .tag = tag.*, .value = value };
}

test "font feature settings" {
    var arena_impl = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_impl.deinit();
    const a = arena_impl.allocator();

    try std.testing.expectEqualDeep(@as([]const FontFeature, &.{}), try parseFontFeatureSettings(a, "normal"));
    try std.testing.expectEqualDeep(&[_]FontFeature{ft("tnum", 1)}, try parseFontFeatureSettings(a, "'tnum'"));
    try std.testing.expectEqualDeep(&[_]FontFeature{ ft("zero", 1), ft("liga", 0), ft("salt", 3), ft("ss01", 2) }, try parseFontFeatureSettings(a, "'zero' on, \"liga\" off, 'salt' 3,'ss01'+2"));
    try std.testing.expectEqualDeep(&[_]FontFeature{ft("tnum", 1)}, try parseFontFeatureSettings(a, "'tnum'1"));
    try std.testing.expectEqualDeep(&[_]FontFeature{ft(",,,,", 1)}, try parseFontFeatureSettings(a, "',,,,'"));
    try std.testing.expectError(error.UnexpectedEnd, parseFontFeatureSettings(a, ""));
    try std.testing.expectError(error.InvalidValue, parseFontFeatureSettings(a, "tnum"));
    try std.testing.expectError(error.InvalidValue, parseFontFeatureSettings(a, "'tnu'"));
    try std.testing.expectError(error.InvalidValue, parseFontFeatureSettings(a, "'tnü'"));
    try std.testing.expectError(error.InvalidValue, parseFontFeatureSettings(a, "'tnum' -1"));
    try std.testing.expectError(error.UnexpectedData, parseFontFeatureSettings(a, "'tnum' 1.5"));
    try std.testing.expectError(error.UnexpectedEnd, parseFontFeatureSettings(a, "'tnum',"));
    try std.testing.expectError(error.InvalidValue, parseFontFeatureSettings(a, "'tnum' 'zero'"));
}

test "font variant numeric" {
    var arena_impl = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_impl.deinit();
    const a = arena_impl.allocator();

    try std.testing.expectEqualDeep(@as([]const FontFeature, &.{}), try parseFontVariantNumeric(a, "normal"));
    try std.testing.expectEqualDeep(&[_]FontFeature{ ft("lnum", 1), ft("tnum", 1), ft("afrc", 1), ft("ordn", 1), ft("zero", 1) }, try parseFontVariantNumeric(a, "slashed-zero ordinal stacked-fractions tabular-nums lining-nums"));
    try std.testing.expectError(error.InvalidValue, parseFontVariantNumeric(a, ""));
    try std.testing.expectError(error.InvalidValue, parseFontVariantNumeric(a, "lining-nums oldstyle-nums"));
    try std.testing.expectError(error.InvalidValue, parseFontVariantNumeric(a, "ordinal ordinal"));
    try std.testing.expectError(error.InvalidValue, parseFontVariantNumeric(a, "normal ordinal"));
}
