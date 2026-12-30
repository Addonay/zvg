//! Scripts of the characters of a text, as parley_engine's itemizer finds them
//! (`parley_engine/src/itemize.rs`): the script from `hb_unicode_script`, with
//! Common, Inherited and Unknown characters taking the script of the character
//! before them. The first script of the text is what leading ones take.
const std = @import("std");
const Allocator = std.mem.Allocator;
const harfbuzz = @import("harfbuzz.zig");

/// An ISO 15924 script tag packed as HarfBuzz does (`hb_script_t`): `Latn` is
/// `tag("Latn")`. Compare with `std.mem.eql` on `tagBytes` or with `tag`.
pub const Script = u32;

/// `Zyyy`, `Zinh` and `Zzzz`: the scripts that take their neighbour's.
pub const COMMON: Script = harfbuzz.tag("Zyyy");
pub const INHERITED: Script = harfbuzz.tag("Zinh");
pub const UNKNOWN: Script = harfbuzz.tag("Zzzz");
pub const LATIN: Script = harfbuzz.tag("Latn");

/// The four bytes of a script tag, as the text reads them.
pub fn tagBytes(script: Script) [4]u8 {
    return .{
        @truncate(script >> 24),
        @truncate(script >> 16),
        @truncate(script >> 8),
        @truncate(script),
    };
}

/// The script of one character, as HarfBuzz gives it, before the resolution.
pub fn scriptOf(cp: u21) Script {
    return harfbuzz.hb_unicode_script(harfbuzz.hb_unicode_funcs_get_default(), cp);
}

/// A script that counts for the text: not Common, Inherited or Unknown.
pub fn isReal(script: Script) bool {
    return script != COMMON and script != INHERITED and script != UNKNOWN;
}

/// The script of each character of `cps`, with those that have no script of
/// their own taking the script of the character before them. Leading ones
/// take the first real script of the text, or Latin when there is none.
pub fn resolve(arena: Allocator, cps: []const u21) Allocator.Error![]Script {
    const out = try arena.alloc(Script, cps.len);
    var first_real: Script = LATIN;
    for (cps) |cp| {
        const s = scriptOf(cp);
        if (isReal(s)) {
            first_real = s;
            break;
        }
    }
    var current: Script = first_real;
    for (cps, out) |cp, *o| {
        const s = scriptOf(cp);
        if (isReal(s)) current = s;
        o.* = current;
    }
    return out;
}

test "common characters take the script before them" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cps = [_]u21{ ' ', 'a', ' ', 'b', '1' };
    const scripts = try resolve(arena, &cps);
    for (scripts) |s| try std.testing.expectEqual(LATIN, s);
}

test "leading common characters take the first real script" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cps = [_]u21{ '1', ' ', 0x0627, 0x0628 };
    const scripts = try resolve(arena, &cps);
    const arab = harfbuzz.tag("Arab");
    try std.testing.expectEqual(arab, scripts[0]);
    try std.testing.expectEqual(arab, scripts[1]);
    try std.testing.expectEqual(arab, scripts[2]);
    try std.testing.expectEqual(arab, scripts[3]);
}

test "a text with no real script is Latin" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cps = [_]u21{ '1', ' ', '.' };
    const scripts = try resolve(arena, &cps);
    for (scripts) |s| try std.testing.expectEqual(LATIN, s);
}
