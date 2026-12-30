//! Shaping: a text becomes glyphs, in runs. Stands in for what usvg asks of
//! `parley_engine`'s shaper (`parley_engine/src/shape/shaper.rs`), with
//! HarfBuzz doing the shaping. A run is a stretch of the text that has one
//! bidi level and one script, as parley's itemizer splits them (see
//! `bidi.zig` and `script.zig`); each run is shaped with one font.
//!
//! Glyph positions and advances are in font units, as the font gives them.
//! Clusters are byte offsets into the text. Runs are in logical order, and
//! the glyphs of a run are in visual order (left to right on the line), as
//! HarfBuzz returns them. Reordering runs by level (UAX #9 L2) is up to the
//! caller.
const std = @import("std");
const Allocator = std.mem.Allocator;
const tree = @import("../tree.zig");
const harfbuzz = @import("harfbuzz.zig");
const font_mod = @import("font.zig");
const bidi = @import("bidi.zig");
const grapheme = @import("grapheme.zig");
const script_mod = @import("script.zig");

pub const Font = font_mod.Font;
pub const Script = script_mod.Script;

/// The base direction of a text. usvg always uses `ltr`.
pub const Direction = bidi.BaseDirection;

/// What to shape a text with.
pub const Options = struct {
    /// The font. It has its variations already (see `Font.withVariations`).
    font: *const Font,
    features: []const tree.FontFeature = &.{},
};

/// A glyph, in font units. `cluster` is the byte offset in the text.
pub const Glyph = struct {
    id: u32,
    cluster: usize,
    x_advance: f32,
    y_advance: f32,
    x_offset: f32,
    y_offset: f32,
};

/// A stretch of the text with one bidi level and one script, shaped together.
pub const Run = struct {
    /// Byte range of the text.
    start: usize,
    end: usize,
    /// The embedding level (UAX #9): odd is right to left.
    level: u8,
    rtl: bool,
    script: Script,
    glyphs: []const Glyph,
};

/// The characters of `text` with the byte offset where each one starts.
const Chars = struct {
    cps: []u21,
    starts: []usize,
};

/// Decodes UTF-8. A byte that does not start a valid sequence is U+FFFD, one byte long.
fn decode(arena: Allocator, text: []const u8) Allocator.Error!Chars {
    var cps: std.ArrayList(u21) = .empty;
    var starts: std.ArrayList(usize) = .empty;
    var i: usize = 0;
    while (i < text.len) {
        const len = std.unicode.utf8ByteSequenceLength(text[i]) catch 0;
        var cp: u21 = 0xFFFD;
        var step: usize = 1;
        if (len >= 1 and i + len <= text.len) {
            if (std.unicode.utf8Decode(text[i .. i + len])) |c| {
                cp = c;
                step = len;
            } else |_| {}
        }
        try cps.append(arena, cp);
        try starts.append(arena, i);
        i += step;
    }
    return .{ .cps = cps.items, .starts = starts.items };
}

/// What is known of a text before it has fonts, for each character.
pub const Analysis = struct {
    cps: []const u21,
    /// Where each character starts, in bytes.
    starts: []const usize,
    levels: []const u8,
    scripts: []const Script,
    /// Whether a grapheme cluster starts at the character.
    graphemes: []const bool,
};

pub fn analyze(arena: Allocator, text: []const u8, direction: Direction) Allocator.Error!Analysis {
    const chars = try decode(arena, text);
    return .{
        .cps = chars.cps,
        .starts = chars.starts,
        .levels = try bidi.resolve(arena, chars.cps, direction),
        .scripts = try script_mod.resolve(arena, chars.cps),
        .graphemes = try grapheme.starts(arena, chars.cps),
    };
}

/// Shapes `text[start..end]`, which has one level and one script, with one
/// font. The text around it counts as context.
pub fn shapeOne(arena: Allocator, text: []const u8, start: usize, end: usize, level: u8, script: Script, options: Options) Allocator.Error!Run {
    var features: std.ArrayList(harfbuzz.Feature) = .empty;
    for (options.features) |f| {
        try features.append(arena, .{ .tag = harfbuzz.tagOfBytes(f.tag), .value = f.value, .start = 0, .end = harfbuzz.FEATURE_GLOBAL_END });
    }
    const buffer = harfbuzz.hb_buffer_create() orelse return error.OutOfMemory;
    defer harfbuzz.hb_buffer_destroy(buffer);
    return .{
        .start = start,
        .end = end,
        .level = level,
        .rtl = level & 1 == 1,
        .script = script,
        .glyphs = if (text.len > std.math.maxInt(c_int)) &.{} else try shapeRun(arena, buffer, text, start, end, level, script, options.font, features.items),
    };
}

/// Shapes a whole text with one font.
pub fn shape(arena: Allocator, text: []const u8, options: Options) Allocator.Error![]Run {
    const info = try analyze(arena, text, .ltr);
    var runs: std.ArrayList(Run) = .empty;
    var first: usize = 0;
    while (first < info.cps.len) {
        var last = first + 1;
        while (last < info.cps.len and info.levels[last] == info.levels[first] and info.scripts[last] == info.scripts[first]) last += 1;
        const end = if (last < info.cps.len) info.starts[last] else text.len;
        try runs.append(arena, try shapeOne(arena, text, info.starts[first], end, info.levels[first], info.scripts[first], options));
        first = last;
    }
    return runs.items;
}

/// Shapes the bytes `start..end` of `text`, which have one level and one script.
fn shapeRun(
    arena: Allocator,
    buffer: ?*harfbuzz.Buffer,
    text: []const u8,
    start: usize,
    end: usize,
    level: u8,
    script: Script,
    font: *const Font,
    features: []const harfbuzz.Feature,
) Allocator.Error![]const Glyph {
    // The whole text is given, and only the run is shaped: the context around it counts.
    harfbuzz.hb_buffer_add_utf8(buffer, text.ptr, @intCast(text.len), @intCast(start), @intCast(end - start));
    harfbuzz.hb_buffer_set_direction(buffer, if (level & 1 == 1) harfbuzz.DIRECTION_RTL else harfbuzz.DIRECTION_LTR);
    harfbuzz.hb_buffer_set_script(buffer, script);
    harfbuzz.hb_buffer_set_cluster_level(buffer, harfbuzz.CLUSTER_LEVEL_MONOTONE_CHARACTERS);

    _ = harfbuzz.hb_shape_full(font.hb, buffer, if (features.len > 0) features.ptr else null, @intCast(features.len), null);

    var count: c_uint = 0;
    const infos = harfbuzz.hb_buffer_get_glyph_infos(buffer, &count);
    var count2: c_uint = 0;
    const positions = harfbuzz.hb_buffer_get_glyph_positions(buffer, &count2);
    const out = try arena.alloc(Glyph, count);
    for (0..count) |i| {
        const pos = positions[i];
        out[i] = .{
            .id = infos[i].codepoint,
            .cluster = infos[i].cluster,
            .x_advance = @floatFromInt(pos.x_advance),
            .y_advance = @floatFromInt(pos.y_advance),
            .x_offset = @floatFromInt(pos.x_offset),
            .y_offset = @floatFromInt(pos.y_offset),
        };
    }
    return out;
}

test "latin text is one left to right run" {
    const io = std.testing.io;
    const dir = std.Io.Dir.cwd();
    const bytes = dir.readFileAlloc(io, ".ref/resvg/crates/resvg/tests/fonts/NotoSans-Regular.ttf", std.testing.allocator, .limited(64 << 20)) catch return error.SkipZigTest;
    defer std.testing.allocator.free(bytes);

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var font = (try Font.init(arena, .{ .data = bytes })) orelse return error.TestUnexpectedResult;
    defer font.deinit();
    const runs = try shape(arena, "Hello", .{ .font = &font });
    try std.testing.expectEqual(@as(usize, 1), runs.len);
    try std.testing.expect(!runs[0].rtl);
    try std.testing.expectEqual(@as(usize, 5), runs[0].glyphs.len);
    try std.testing.expectEqual(@as(usize, 0), runs[0].glyphs[0].cluster);
    try std.testing.expectEqual(@as(usize, 4), runs[0].glyphs[4].cluster);
    try std.testing.expectEqual(font.glyphIndex('H').?, runs[0].glyphs[0].id);
}

test "a mixed text splits into runs by level" {
    const io = std.testing.io;
    const dir = std.Io.Dir.cwd();
    const bytes = dir.readFileAlloc(io, ".ref/resvg/crates/resvg/tests/fonts/NotoSans-Regular.ttf", std.testing.allocator, .limited(64 << 20)) catch return error.SkipZigTest;
    defer std.testing.allocator.free(bytes);

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var font = (try Font.init(arena, .{ .data = bytes })) orelse return error.TestUnexpectedResult;
    defer font.deinit();
    // "a " then Hebrew: two runs, the second right to left.
    const text = "a \xd7\x90\xd7\x91";
    const runs = try shape(arena, text, .{ .font = &font });
    try std.testing.expectEqual(@as(usize, 2), runs.len);
    try std.testing.expectEqual(@as(u8, 0), runs[0].level);
    try std.testing.expectEqual(@as(u8, 1), runs[1].level);
    try std.testing.expect(runs[1].rtl);
    try std.testing.expectEqual(@as(usize, 2), runs[0].end);
    try std.testing.expectEqual(@as(usize, 2), runs[1].start);
    try std.testing.expectEqual(@as(usize, text.len), runs[1].end);
}

test "kerning off and small caps add their features" {
    const io = std.testing.io;
    const dir = std.Io.Dir.cwd();
    const bytes = dir.readFileAlloc(io, ".ref/resvg/crates/resvg/tests/fonts/NotoSans-Regular.ttf", std.testing.allocator, .limited(64 << 20)) catch return error.SkipZigTest;
    defer std.testing.allocator.free(bytes);

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var font = (try Font.init(arena, .{ .data = bytes })) orelse return error.TestUnexpectedResult;
    defer font.deinit();
    const runs = try shape(arena, "AVAV", .{ .font = &font, .features = &.{ .{ .tag = "kern".*, .value = 0 }, .{ .tag = "smcp".*, .value = 1 } } });
    try std.testing.expectEqual(@as(usize, 1), runs.len);
    try std.testing.expectEqual(@as(usize, 4), runs[0].glyphs.len);
}
