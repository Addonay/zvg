//! Where characters that belong together start: extended grapheme clusters
//! (UAX #29, section 3).
const std = @import("std");
const Allocator = std.mem.Allocator;
const table = @import("grapheme_table.zig");

pub const Class = table.Class;

pub fn classOf(c: u21) Class {
    // Hangul syllables are regular, and most text is ASCII.
    if (c >= 0x20 and c < 0x7F) return .any;
    var lo: usize = 0;
    var hi: usize = table.ranges.len;
    while (lo < hi) {
        const mid = (lo + hi) / 2;
        const r = table.ranges[mid];
        if (c < r[0]) hi = mid else if (c > r[1]) lo = mid + 1 else return r[2];
    }
    return .any;
}

fn isLinker(c: u21) bool {
    for (table.linkers) |r| if (c >= r[0] and c <= r[1]) return true;
    return false;
}

/// For each character, whether a grapheme cluster starts there.
pub fn starts(arena: Allocator, cps: []const u21) Allocator.Error![]bool {
    const out = try arena.alloc(bool, cps.len);
    var prev: Class = .any;
    // How many regional indicators end at the previous character.
    var indicators: usize = 0;
    // The previous characters are a pictograph and then only `extend`; with a joiner at the end, `joined`.
    var pictograph = false;
    var joined = false;
    // The previous characters are an Indic consonant and then only linkers and extenders.
    var consonant = false;
    var linked = false;
    for (cps, out, 0..) |c, *start, i| {
        const cur = classOf(c);
        start.* = i == 0 or breaksBetween(prev, cur, indicators, joined, consonant and linked);

        indicators = if (cur == .regional_indicator) indicators + 1 else 0;
        joined = pictograph and cur == .zwj;
        pictograph = cur == .extended_pictographic or (pictograph and cur == .extend);
        if (cur == .incb_consonant) {
            consonant = true;
            linked = false;
        } else if (isLinker(c)) {
            linked = consonant;
        } else if (cur != .extend and cur != .zwj) {
            consonant = false;
        }
        prev = cur;
    }
    return out;
}

fn breaksBetween(prev: Class, cur: Class, indicators: usize, joined: bool, conjunct: bool) bool {
    // GB3 to GB5.
    if (prev == .cr and cur == .lf) return false;
    switch (prev) {
        .control, .cr, .lf => return true,
        else => {},
    }
    switch (cur) {
        .control, .cr, .lf => return true,
        // GB9, GB9a.
        .extend, .zwj, .spacingmark => return false,
        else => {},
    }
    // GB6 to GB8: Hangul.
    if (prev == .l and (cur == .l or cur == .v or cur == .lv or cur == .lvt)) return false;
    if ((prev == .lv or prev == .v) and (cur == .v or cur == .t)) return false;
    if ((prev == .lvt or prev == .t) and cur == .t) return false;
    // GB9b, GB9c, GB11, GB12.
    if (prev == .prepend) return false;
    if (conjunct and cur == .incb_consonant) return false;
    if (joined and cur == .extended_pictographic) return false;
    if (cur == .regional_indicator and indicators % 2 == 1) return false;
    return true;
}

test starts {
    const a = std.testing.allocator;
    const cases = [_]struct { []const u21, []const u8 }{
        .{ &.{ 'a', 'b' }, "11" },
        .{ &.{ 'e', 0x301, 'x' }, "101" },
        .{ &.{ '\r', '\n', 'a' }, "101" },
        // A rainbow flag, two national flags, and a family.
        .{ &.{ 0x1F3F3, 0xFE0F, 0x200D, 0x1F308 }, "1000" },
        .{ &.{ 0x1F1F0, 0x1F1EA, 0x1F1EA, 0x1F1F9 }, "1010" },
        .{ &.{ 0x1F468, 0x200D, 0x1F469, 0x200D, 0x1F466, 'a' }, "100001" },
        // Hangul jamo, and a Devanagari conjunct.
        .{ &.{ 0x1100, 0x1161, 0x11A8 }, "100" },
        .{ &.{ 0x915, 0x94D, 0x937 }, "100" },
    };
    for (cases) |case| {
        const got = try starts(a, case[0]);
        defer a.free(got);
        for (got, case[1]) |g, want| try std.testing.expectEqual(want == '1', g);
    }
}
