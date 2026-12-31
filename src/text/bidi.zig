//! The Unicode Bidirectional Algorithm (UAX #9): embedding levels for a text,
//! with paired brackets (N0), up to the implicit levels (I1, I2). Like parley,
//! there is no line breaking here and the rules L1-L2 are left to the caller,
//! which applies them per line. Stands in for the bidi analysis that
//! parley_engine gets from ICU (`parley_engine/src/bidi.rs`,
//! `analysis.rs`); the character classes come from `bidi_table.zig`.
const std = @import("std");
const Allocator = std.mem.Allocator;
const table = @import("bidi_table.zig");

const Class = table.Class;

/// The base direction of a text. `auto` takes the direction of its first
/// strong character (P2, P3). usvg always shapes with `ltr`.
pub const BaseDirection = enum { ltr, rtl, auto };

/// The deepest embedding level (BD2).
pub const MAX_DEPTH: u8 = 125;

/// The bidi class of a code point (`Bidi_Class`).
pub fn classOf(cp: u21) Class {
    var lo: usize = 0;
    var hi: usize = table.ranges.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        const r = table.ranges[mid];
        if (cp < r.first) {
            hi = mid;
        } else if (cp > r.last) {
            lo = mid + 1;
        } else {
            return r.class;
        }
    }
    return .L;
}

const Bracket = table.Bracket;

/// The paired bracket of a code point, if it is one (`Bidi_Paired_Bracket_Type`).
fn bracketOf(cp: u21) ?Bracket {
    var lo: usize = 0;
    var hi: usize = table.brackets.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        const b = table.brackets[mid];
        if (cp < b.cp) {
            hi = mid;
        } else if (cp > b.cp) {
            lo = mid + 1;
        } else {
            return b;
        }
    }
    return null;
}

/// U+2329 and U+232A are canonically equivalent to U+3008 and U+3009, so
/// they pair with each other as well (BD16).
fn canonicalBracket(cp: u21) u21 {
    return switch (cp) {
        0x2329 => 0x3008,
        0x232A => 0x3009,
        else => cp,
    };
}

fn isIsolateInitiator(c: Class) bool {
    return c == .LRI or c == .RLI or c == .FSI;
}

/// Classes removed by X9: embeddings, overrides, PDF and BN.
fn isRemoved(c: Class) bool {
    return switch (c) {
        .RLE, .LRE, .RLO, .LRO, .PDF, .BN => true,
        else => false,
    };
}

/// Neutral and isolate classes (NI in N1 and N2).
fn isNeutral(c: Class) bool {
    return switch (c) {
        .B, .S, .WS, .ON, .LRI, .RLI, .FSI, .PDI => true,
        else => false,
    };
}

/// The strong direction of a resolved class for N0 and N1: EN and AN count as R.
fn strongDir(c: Class) ?Class {
    return switch (c) {
        .L => .L,
        .R, .AL, .EN, .AN => .R,
        else => null,
    };
}

/// The direction of an embedding level.
fn levelDir(level: u8) Class {
    return if (level & 1 == 1) .R else .L;
}

/// The matching PDI of the isolate initiator at `i` (BD9), or null. `classes`
/// is one paragraph.
fn matchingPdi(classes: []const Class, i: usize) ?usize {
    var depth: usize = 0;
    var j = i + 1;
    while (j < classes.len) : (j += 1) {
        const c = classes[j];
        if (isIsolateInitiator(c)) {
            depth += 1;
        } else if (c == .PDI) {
            if (depth == 0) return j;
            depth -= 1;
        }
    }
    return null;
}

/// P2, P3: the level that the first strong character of `classes` gives, skipping
/// isolates. Null when there is none.
fn firstStrongLevel(classes: []const Class) ?u8 {
    var i: usize = 0;
    while (i < classes.len) : (i += 1) {
        switch (classes[i]) {
            .L => return 0,
            .R, .AL => return 1,
            .LRI, .RLI, .FSI => {
                i = matchingPdi(classes, i) orelse return null;
            },
            else => {},
        }
    }
    return null;
}

/// The paragraph level of `classes` for `base` (P2, P3).
pub fn paragraphLevel(cps: []const u21, base: BaseDirection) u8 {
    return switch (base) {
        .ltr => 0,
        .rtl => 1,
        .auto => blk: {
            var i: usize = 0;
            while (i < cps.len) : (i += 1) {
                switch (classOf(cps[i])) {
                    .L => break :blk 0,
                    .R, .AL => break :blk 1,
                    .LRI, .RLI, .FSI => {
                        // Skip to the matching PDI, or to the end.
                        var depth: usize = 0;
                        var j = i + 1;
                        var found = false;
                        while (j < cps.len) : (j += 1) {
                            const c = classOf(cps[j]);
                            if (isIsolateInitiator(c)) {
                                depth += 1;
                            } else if (c == .PDI) {
                                if (depth == 0) {
                                    found = true;
                                    break;
                                }
                                depth -= 1;
                            }
                        }
                        if (!found) break :blk 0;
                        i = j;
                    },
                    else => {},
                }
            }
            break :blk 0;
        },
    };
}

/// The embedding level of each code point of `cps` (UAX #9, up to I2). Levels
/// are for the text as one line, before L1 and L2.
pub fn resolve(arena: Allocator, cps: []const u21, base: BaseDirection) Allocator.Error![]u8 {
    const n = cps.len;
    const levels = try arena.alloc(u8, n);
    if (n == 0) return levels;
    const classes = try arena.alloc(Class, n);
    for (cps, classes) |cp, *c| c.* = classOf(cp);

    // Each paragraph ends after its paragraph separator (P1).
    var start: usize = 0;
    while (start < n) {
        var end = start;
        while (end < n and classes[end] != .B) end += 1;
        if (end < n) end += 1;
        try resolveParagraph(arena, cps[start..end], classes[start..end], levels[start..end], base);
        start = end;
    }
    return levels;
}

const Entry = struct {
    level: u8,
    override: ?Class,
    isolate: bool,
};

/// One paragraph: `cps` and their classes `orig`. Writes the levels into `levels`.
fn resolveParagraph(arena: Allocator, cps: []const u21, orig: []const Class, levels: []u8, base: BaseDirection) Allocator.Error!void {
    const n = orig.len;
    const para_level: u8 = switch (base) {
        .ltr => 0,
        .rtl => 1,
        .auto => firstStrongLevel(orig) orelse 0,
    };

    // BD9: the matching PDI of each isolate initiator, and of each PDI its initiator.
    const none = n;
    const match = try arena.alloc(usize, n);
    @memset(match, none);
    {
        var open: std.ArrayList(usize) = .empty;
        for (orig, 0..) |c, i| {
            if (isIsolateInitiator(c)) {
                try open.append(arena, i);
            } else if (c == .PDI) {
                if (open.pop()) |o| {
                    match[o] = i;
                    match[i] = o;
                }
            } else if (c == .B) {
                open.clearRetainingCapacity();
            }
        }
    }

    // X1-X8: explicit levels and directions.
    const types = try arena.dupe(Class, orig);
    var stack: [MAX_DEPTH + 2]Entry = undefined;
    var sp: usize = 1;
    stack[0] = .{ .level = para_level, .override = null, .isolate = false };
    var overflow_isolate: usize = 0;
    var overflow_embedding: usize = 0;
    var valid_isolate: usize = 0;

    for (orig, 0..) |c, i| {
        const top = stack[sp - 1];
        switch (c) {
            .RLE, .LRE, .RLO, .LRO => {
                levels[i] = top.level;
                const rtl = c == .RLE or c == .RLO;
                const new_level: u8 = if (rtl) (top.level + 1) | 1 else (top.level + 2) & ~@as(u8, 1);
                if (new_level <= MAX_DEPTH and overflow_isolate == 0 and overflow_embedding == 0) {
                    const ov: ?Class = if (c == .RLO) .R else if (c == .LRO) .L else null;
                    stack[sp] = .{ .level = new_level, .override = ov, .isolate = false };
                    sp += 1;
                } else if (overflow_isolate == 0) {
                    overflow_embedding += 1;
                }
            },
            .RLI, .LRI, .FSI => {
                levels[i] = top.level;
                if (top.override) |ov| types[i] = ov;
                var rtl = c == .RLI;
                if (c == .FSI) {
                    const end = if (match[i] != none) match[i] else n;
                    rtl = (firstStrongLevel(orig[i + 1 .. end]) orelse 0) == 1;
                }
                const new_level: u8 = if (rtl) (top.level + 1) | 1 else (top.level + 2) & ~@as(u8, 1);
                if (new_level <= MAX_DEPTH and overflow_isolate == 0 and overflow_embedding == 0) {
                    valid_isolate += 1;
                    stack[sp] = .{ .level = new_level, .override = null, .isolate = true };
                    sp += 1;
                } else {
                    overflow_isolate += 1;
                }
            },
            .PDI => {
                if (overflow_isolate > 0) {
                    overflow_isolate -= 1;
                } else if (valid_isolate > 0) {
                    overflow_embedding = 0;
                    while (!stack[sp - 1].isolate) sp -= 1;
                    sp -= 1;
                    valid_isolate -= 1;
                }
                const after = stack[sp - 1];
                levels[i] = after.level;
                if (after.override) |ov| types[i] = ov;
            },
            .PDF => {
                levels[i] = top.level;
                if (overflow_isolate > 0) {
                    // Inside an overflowed isolate: nothing.
                } else if (overflow_embedding > 0) {
                    overflow_embedding -= 1;
                } else if (!top.isolate and sp >= 2) {
                    sp -= 1;
                }
            },
            .B => {
                levels[i] = para_level;
            },
            .BN => {
                levels[i] = top.level;
            },
            else => {
                levels[i] = top.level;
                if (top.override) |ov| types[i] = ov;
            },
        }
    }

    // X9 and X10: the characters that stay, and the isolating run sequences of them.
    var kept: std.ArrayList(usize) = .empty;
    for (orig, 0..) |c, i| {
        if (!isRemoved(c)) try kept.append(arena, i);
    }
    const k_len = kept.items.len;
    const pos_of = try arena.alloc(usize, n);
    for (kept.items, 0..) |idx, p| pos_of[idx] = p;

    // Level runs over the kept characters: [start, end) positions into `kept`.
    var run_starts: std.ArrayList(usize) = .empty;
    var p: usize = 0;
    while (p < k_len) {
        try run_starts.append(arena, p);
        const lv = levels[kept.items[p]];
        p += 1;
        while (p < k_len and levels[kept.items[p]] == lv) p += 1;
    }
    const run_count = run_starts.items.len;
    const run_of_pos = try arena.alloc(usize, k_len);
    for (0..run_count) |r| {
        const end = if (r + 1 < run_count) run_starts.items[r + 1] else k_len;
        for (run_starts.items[r]..end) |q| run_of_pos[q] = r;
    }
    const run_consumed = try arena.alloc(bool, run_count);
    @memset(run_consumed, false);

    for (0..run_count) |r| {
        // A run that starts with a matched PDI is reached from its initiator's
        // run, which comes first; if it was not, it starts a sequence of its own.
        if (run_consumed[r]) continue;

        // Chain the runs through matching isolates.
        var seq_pos: std.ArrayList(usize) = .empty;
        var cur = r;
        while (true) {
            run_consumed[cur] = true;
            const run_end = if (cur + 1 < run_count) run_starts.items[cur + 1] else k_len;
            for (run_starts.items[cur]..run_end) |q| try seq_pos.append(arena, q);
            const last_idx = kept.items[run_end - 1];
            if (!isIsolateInitiator(orig[last_idx]) or match[last_idx] == none) break;
            const pdi_pos = pos_of[match[last_idx]];
            const next_run = run_of_pos[pdi_pos];
            if (run_starts.items[next_run] != pdi_pos or run_consumed[next_run]) break;
            cur = next_run;
        }
        try resolveSequence(arena, cps, orig, types, levels, kept.items, seq_pos.items, para_level);
    }

    // Removed characters take the level of the character before them.
    for (orig, 0..) |c, i| {
        if (isRemoved(c)) {
            const pos = blk: {
                var q = i;
                while (q > 0) {
                    q -= 1;
                    if (!isRemoved(orig[q])) break :blk levels[q];
                }
                break :blk para_level;
            };
            levels[i] = pos;
        }
    }
}

/// Resolves one isolating run sequence: W1-W7, N0-N2, I1-I2. `positions` are
/// positions into `kept`, in logical order.
fn resolveSequence(
    arena: Allocator,
    cps: []const u21,
    orig: []const Class,
    types_all: []Class,
    levels: []u8,
    kept: []const usize,
    positions: []const usize,
    para_level: u8,
) Allocator.Error!void {
    const m = positions.len;
    if (m == 0) return;
    const level = levels[kept[positions[0]]];
    const first_pos = positions[0];
    const last_pos = positions[m - 1];

    // sos: the level before the sequence; eos: the level after it.
    const prev_level: u8 = if (first_pos > 0) levels[kept[first_pos - 1]] else para_level;
    const sos = levelDir(@max(level, prev_level));
    const last_idx = kept[last_pos];
    const next_level: u8 = if (isIsolateInitiator(orig[last_idx]))
        para_level
    else if (last_pos + 1 < kept.len)
        levels[kept[last_pos + 1]]
    else
        para_level;
    const eos = levelDir(@max(level, next_level));
    const e_dir = levelDir(level);

    const t = try arena.alloc(Class, m);
    for (positions, t) |pos, *c| c.* = types_all[kept[pos]];

    // W1: NSM takes the type of the character before it.
    for (t, 0..) |*c, k| {
        if (c.* != .NSM) continue;
        if (k == 0) {
            c.* = sos;
        } else {
            const prev = t[k - 1];
            c.* = if (isIsolateInitiator(prev) or prev == .PDI) .ON else prev;
        }
    }

    // W2: EN after AL becomes AN.
    {
        var last: Class = sos;
        for (t) |*c| {
            switch (c.*) {
                .L, .R, .AL => last = c.*,
                .EN => if (last == .AL) {
                    c.* = .AN;
                },
                else => {},
            }
        }
    }
    // W3: AL becomes R.
    for (t) |*c| {
        if (c.* == .AL) c.* = .R;
    }
    // W4: a single ES between ENs is EN; a single CS between numbers of one kind is that kind.
    if (m >= 3) {
        for (1..m - 1) |k| {
            if (t[k] == .ES and t[k - 1] == .EN and t[k + 1] == .EN) {
                t[k] = .EN;
            } else if (t[k] == .CS and t[k - 1] == t[k + 1] and (t[k - 1] == .EN or t[k - 1] == .AN)) {
                t[k] = t[k - 1];
            }
        }
    }
    // W5: a run of ET next to an EN becomes EN.
    {
        var k: usize = 0;
        while (k < m) {
            if (t[k] != .ET) {
                k += 1;
                continue;
            }
            var e = k;
            while (e < m and t[e] == .ET) e += 1;
            const adjacent_en = (k > 0 and t[k - 1] == .EN) or (e < m and t[e] == .EN);
            if (adjacent_en) {
                for (t[k..e]) |*c| c.* = .EN;
            }
            k = e;
        }
    }
    // W6: separators and terminators left over are neutral.
    for (t) |*c| {
        switch (c.*) {
            .ES, .ET, .CS => c.* = .ON,
            else => {},
        }
    }
    // W7: EN after L (or sos L) becomes L.
    {
        var last: Class = sos;
        for (t) |*c| {
            switch (c.*) {
                .L, .R => last = c.*,
                .EN => if (last == .L) {
                    c.* = .L;
                },
                else => {},
            }
        }
    }

    // N0: paired brackets, in the order of their openings.
    try resolveBrackets(arena, cps, orig, kept, positions, t, sos, level);

    // N1, N2: neutrals between strong types take that direction, else the embedding's.
    {
        var k: usize = 0;
        while (k < m) {
            if (!isNeutral(t[k])) {
                k += 1;
                continue;
            }
            var e = k;
            while (e < m and isNeutral(t[e])) e += 1;
            const before: Class = if (k == 0) sos else (strongDir(t[k - 1]) orelse e_dir);
            const after: Class = if (e == m) eos else (strongDir(t[e]) orelse e_dir);
            const new: Class = if (before == after) before else e_dir;
            for (t[k..e]) |*c| c.* = new;
            k = e;
        }
    }

    // I1, I2: the levels of the characters from their final types.
    for (positions, t) |pos, c| {
        const ci = kept[pos];
        var lv = level;
        if (level & 1 == 0) {
            switch (c) {
                .R => lv += 1,
                .AN, .EN => lv += 2,
                else => {},
            }
        } else {
            switch (c) {
                .L, .EN, .AN => lv += 1,
                else => {},
            }
        }
        levels[ci] = lv;
    }
}

/// N0: resolves the paired brackets of one sequence. `t` holds the types so far.
fn resolveBrackets(
    arena: Allocator,
    cps: []const u21,
    orig: []const Class,
    kept: []const usize,
    positions: []const usize,
    t: []Class,
    sos: Class,
    level: u8,
) Allocator.Error!void {
    const m = positions.len;
    const e_dir = levelDir(level);

    // BD16: find the pairs with a stack of 63 openings.
    const Open = struct { close: u21, pos: usize };
    var stack: [63]Open = undefined;
    var depth: usize = 0;
    var pairs: std.ArrayList([2]usize) = .empty;
    for (0..m) |k| {
        if (t[k] != .ON) continue;
        const cp = cps[kept[positions[k]]];
        const br = bracketOf(cp) orelse continue;
        if (br.open) {
            if (depth == stack.len) break;
            stack[depth] = .{ .close = canonicalBracket(br.pair), .pos = k };
            depth += 1;
        } else {
            const close = canonicalBracket(cp);
            var j = depth;
            while (j > 0) {
                j -= 1;
                if (stack[j].close == close) {
                    try pairs.append(arena, .{ stack[j].pos, k });
                    depth = j;
                    break;
                }
            }
        }
    }
    std.sort.heap([2]usize, pairs.items, {}, struct {
        fn lt(_: void, a: [2]usize, b: [2]usize) bool {
            return a[0] < b[0];
        }
    }.lt);

    for (pairs.items) |pair| {
        const o = pair[0];
        const c = pair[1];
        var found_e = false;
        var found_opp = false;
        for (o + 1..c) |k| {
            const d = strongDir(t[k]) orelse continue;
            if (d == e_dir) {
                found_e = true;
            } else {
                found_opp = true;
            }
        }
        var new: ?Class = null;
        if (found_e) {
            new = e_dir;
        } else if (found_opp) {
            // The strong type before the opening bracket decides.
            var ctx: Class = sos;
            var k = o;
            while (k > 0) {
                k -= 1;
                if (strongDir(t[k])) |d| {
                    ctx = d;
                    break;
                }
            }
            new = if (ctx != e_dir) ctx else e_dir;
        }
        const dir = new orelse continue;
        t[o] = dir;
        t[c] = dir;
        // NSMs that followed a bracket take its type.
        for ([2]usize{ o, c }) |b| {
            var k = b + 1;
            while (k < m and orig[kept[positions[k]]] == .NSM) : (k += 1) {
                t[k] = dir;
            }
        }
    }
}

test "classes of common characters" {
    try std.testing.expectEqual(Class.L, classOf('a'));
    try std.testing.expectEqual(Class.R, classOf(0x05D0)); // alef
    try std.testing.expectEqual(Class.AL, classOf(0x0627)); // arabic alef
    try std.testing.expectEqual(Class.EN, classOf('1'));
    try std.testing.expectEqual(Class.WS, classOf(' '));
    try std.testing.expectEqual(Class.ON, classOf('('));
}

test "plain left to right text is level 0" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cps = [_]u21{ 'a', 'b', ' ', '1', '2' };
    const levels = try resolve(arena, &cps, .auto);
    for (levels) |lv| try std.testing.expectEqual(@as(u8, 0), lv);
}

test "hebrew between latin raises to level 1 and numbers stay left to right" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cps = [_]u21{ 'a', ' ', 0x05D0, 0x05D1, ' ', '1', '2' };
    const levels = try resolve(arena, &cps, .ltr);
    try std.testing.expectEqual(@as(u8, 0), levels[0]);
    try std.testing.expectEqual(@as(u8, 1), levels[2]);
    try std.testing.expectEqual(@as(u8, 1), levels[3]);
    // The space between Hebrew and a number takes the embedding (R) level.
    try std.testing.expectEqual(@as(u8, 1), levels[4]);
    try std.testing.expectEqual(@as(u8, 2), levels[5]);
    try std.testing.expectEqual(@as(u8, 2), levels[6]);
}

test "right to left base direction gives odd levels" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cps = [_]u21{ 'a', 'b' };
    const levels = try resolve(arena, &cps, .rtl);
    try std.testing.expectEqual(@as(u8, 2), levels[0]);
    try std.testing.expectEqual(@as(u8, 2), levels[1]);
}

test "auto base direction follows the first strong character" {
    const rtl_first = [_]u21{ ' ', 0x05D0, 'a' };
    try std.testing.expectEqual(@as(u8, 1), paragraphLevel(&rtl_first, .auto));
    const ltr_first = [_]u21{ '1', 'a', 0x05D0 };
    try std.testing.expectEqual(@as(u8, 0), paragraphLevel(&ltr_first, .auto));
    const isolated = [_]u21{ 0x2067, 0x05D0, 0x2069, 'a' };
    try std.testing.expectEqual(@as(u8, 0), paragraphLevel(&isolated, .auto));
}

test "brackets take the direction of the text inside them" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // Hebrew, then "(a)", all in an RTL paragraph: the brackets follow the 'a'
    // only when the context is L.
    const cps = [_]u21{ 0x05D0, ' ', '(', 'a', ')' };
    const levels = try resolve(arena, &cps, .rtl);
    // Inside the brackets: 'a' is level 2; the brackets are between R and L,
    // so they take the embedding direction (R): level 1.
    try std.testing.expectEqual(@as(u8, 2), levels[3]);
    try std.testing.expectEqual(@as(u8, 1), levels[2]);
    try std.testing.expectEqual(@as(u8, 1), levels[4]);
}
