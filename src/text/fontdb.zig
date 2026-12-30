//! Port of fontdb 0.24 (`.ref/crates/fontdb/src`, with the parts of
//! ttf-parser it uses) and usvg's `text/fontdb.rs`: a font database that
//! finds faces by CSS family, weight, stretch and style, and the fallback
//! that finds a face with a character. The font tables are read here, in
//! pure Zig, with every offset checked.
//!
//! Deviations from fontdb:
//! - `Language` only tells English US from the rest: nothing else reads it.
//! - Files are read with the `std.Io` given to the `load*` functions. They
//!   are kept in memory, where fontdb maps them. A face's data is read once
//!   and cached, so `load` and fallbacks do not read the file again.
//! - Fontconfig's files are read by a small scanner: their `<dir>` folders
//!   are searched, `<include>` and aliases are not. The environment comes
//!   from `/proc/self/environ`, as the library has no `Environ` to pass.
//! - Cmap formats 0, 4, 6, 10, 12 and 13 are all read. fontdb's skrifa only
//!   reads 4 and 12, so a font whose only cmap is another format is found
//!   here and not by resvg.
const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const log = std.log.scoped(.zvg);
const tree = @import("../tree.zig");
const options = @import("../options.zig");
const svgtypes = @import("../svgtypes/root.zig");

/// A family in a query: a name, or one of the generic families.
pub const Family = union(enum) {
    name: []const u8,
    serif,
    sans_serif,
    cursive,
    fantasy,
    monospace,
};

pub const Query = struct {
    families: []const Family,
    weight: u16,
    stretch: tree.FontStretch,
    style: tree.FontStyle,
};

/// Only English US is compared with anything, so the rest is `other`.
pub const Language = enum { english_united_states, other };

pub const FamilyName = struct {
    name: []const u8,
    language: Language,
};

/// Where a face's font file lives. Paths and binary data are in the
/// database's arena.
pub const Source = union(enum) {
    binary: []const u8,
    file: []const u8,
};

pub const Face = struct {
    source: Source,
    /// Which face of a collection this is.
    index: u32,
    /// English US first, if there is one.
    families: []const FamilyName,
    post_script_name: []const u8,
    style: tree.FontStyle,
    weight: u16,
    stretch: tree.FontStretch,
    monospaced: bool,
};

const LoadError = error{ MalformedFont, UnnamedFont };

// Big-endian reads that fail when the bytes are not there.

fn be16(data: []const u8, offset: usize) ?u16 {
    if (offset > data.len or data.len - offset < 2) return null;
    return std.mem.readInt(u16, data[offset..][0..2], .big);
}

fn be32(data: []const u8, offset: usize) ?u32 {
    if (offset > data.len or data.len - offset < 4) return null;
    return std.mem.readInt(u32, data[offset..][0..4], .big);
}

fn tagOf(comptime s: *const [4]u8) u32 {
    return std.mem.readInt(u32, s, .big);
}

const Magic = enum { true_type, open_type, font_collection };

fn magicAt(data: []const u8, offset: usize) ?Magic {
    return switch (be32(data, offset) orelse return null) {
        0x00010000, 0x74727565 => .true_type,
        0x4F54544F => .open_type,
        0x74746366 => .font_collection,
        else => null,
    };
}

/// The number of faces in a collection, or null for a single font.
fn fontsInCollection(data: []const u8) ?u32 {
    if ((magicAt(data, 0) orelse return null) != .font_collection) return null;
    return be32(data, 8);
}

/// The table directory of one face.
const RawFace = struct {
    data: []const u8,
    /// `num_tables` records of 16 bytes, sorted by tag.
    records: []const u8,

    fn parse(data: []const u8, index: u32) ?RawFace {
        // https://docs.microsoft.com/en-us/typography/opentype/spec/otff#organization-of-an-opentype-font
        var pos: usize = 4;
        const magic = magicAt(data, 0) orelse return null;
        if (magic == .font_collection) {
            // The version is skipped, then the number of faces.
            const number_of_faces = be32(data, 8) orelse return null;
            pos = 12;
            const offsets_len = @as(usize, number_of_faces) * 4;
            if (offsets_len > data.len - pos) return null;
            if (index >= number_of_faces) return null;
            const offsets_end = pos + offsets_len;
            const face_offset: usize = be32(data, pos + @as(usize, index) * 4) orelse return null;
            // The face's offset counts from the start of the data.
            if (face_offset < offsets_end) return null;
            if (face_offset > data.len) return null;
            pos = face_offset;
            // A face in a collection starts with its own magic, which cannot be a collection.
            const face_magic = magicAt(data, pos) orelse return null;
            if (face_magic == .font_collection) return null;
            pos += 4;
        } else if (index != 0) {
            // A single font is a collection of one.
            return null;
        }

        const num_tables = be16(data, pos) orelse return null;
        // searchRange, entrySelector and rangeShift.
        pos += 2 + 6;
        const records_len = @as(usize, num_tables) * 16;
        if (pos > data.len or records_len > data.len - pos) return null;
        return .{ .data = data, .records = data[pos..][0..records_len] };
    }

    fn recordTag(self: RawFace, i: usize) u32 {
        return std.mem.readInt(u32, self.records[i * 16 ..][0..4], .big);
    }

    /// The data of the table with `tag`. Same search as ttf-parser's.
    fn table(self: RawFace, tag: u32) ?[]const u8 {
        const count = self.records.len / 16;
        if (count == 0) return null;
        var size = count;
        var base: usize = 0;
        while (size > 1) {
            const half = size / 2;
            const mid = base + half;
            if (self.recordTag(mid) <= tag) base = mid;
            size -= half;
        }
        if (self.recordTag(base) != tag) return null;
        const rec = self.records[base * 16 ..][0..16];
        const offset: usize = std.mem.readInt(u32, rec[8..12], .big);
        const length: usize = std.mem.readInt(u32, rec[12..16], .big);
        const end = std.math.add(usize, offset, length) catch return null;
        if (end > self.data.len) return null;
        return self.data[offset..end];
    }
};

// The `name` table.

const Platform = enum { unicode, macintosh, iso, windows, custom };

fn platformFrom(value: u16) ?Platform {
    return switch (value) {
        0 => .unicode,
        1 => .macintosh,
        2 => .iso,
        3 => .windows,
        4 => .custom,
        else => null,
    };
}

const Name = struct {
    platform: Platform,
    encoding_id: u16,
    language_id: u16,
    name_id: u16,
    bytes: []const u8,

    fn isUnicode(self: Name) bool {
        return switch (self.platform) {
            .unicode => true,
            .windows => self.encoding_id == 0 or self.encoding_id == 1,
            else => false,
        };
    }

    fn isMacRoman(self: Name) bool {
        // https://docs.microsoft.com/en-us/typography/opentype/spec/name#macintosh-encoding-ids-script-manager-codes
        return self.platform == .macintosh and self.encoding_id == 0;
    }

    fn isSupportedEncoding(self: Name) bool {
        return self.isUnicode() or self.isMacRoman();
    }

    fn language(self: Name) Language {
        if (self.platform == .windows) {
            return if (self.language_id == 0x0409) .english_united_states else .other;
        }
        if (self.platform == .macintosh and self.encoding_id == 0 and self.language_id == 0) return .english_united_states;
        return .other;
    }
};

const NameTable = struct {
    count: u16,
    records: []const u8,
    storage: []const u8,

    /// The name at `index`. Null ends an iteration: a record that does not
    /// parse stops the walk over the names, as fontdb's iterator does.
    fn get(self: NameTable, index: u16) ?Name {
        if (index >= self.count) return null;
        const rec = self.records[@as(usize, index) * 12 ..][0..12];
        const platform = platformFrom(std.mem.readInt(u16, rec[0..2], .big)) orelse return null;
        const start: usize = std.mem.readInt(u16, rec[10..12], .big);
        const length: usize = std.mem.readInt(u16, rec[8..10], .big);
        const end = start + length;
        if (end > self.storage.len) return null;
        return .{
            .platform = platform,
            .encoding_id = std.mem.readInt(u16, rec[2..4], .big),
            .language_id = std.mem.readInt(u16, rec[4..6], .big),
            .name_id = std.mem.readInt(u16, rec[6..8], .big),
            .bytes = self.storage[start..end],
        };
    }
};

fn parseNameTable(data: []const u8) ?NameTable {
    const version = be16(data, 0) orelse return null;
    const count = be16(data, 2) orelse return null;
    const storage_offset: usize = be16(data, 4) orelse return null;
    var pos: usize = 6;
    if (version == 0) {
        // Nothing more in the header.
    } else if (version == 1) {
        const lang_tag_count = be16(data, 6) orelse return null;
        pos = 8;
        const lang_tag_len = std.math.mul(u16, lang_tag_count, 4) catch return null;
        pos += lang_tag_len;
    } else {
        return null;
    }
    const records_len = @as(usize, count) * 12;
    if (pos > data.len or records_len > data.len - pos) return null;
    const records = data[pos..][0..records_len];
    pos += records_len;
    if (pos < storage_offset) pos = storage_offset;
    if (pos > data.len) return null;
    return .{ .count = count, .records = records, .storage = data[pos..] };
}

/// Decodes a name as UTF-8, or null when it is not one of the encodings
/// fontdb reads or the UTF-16 is broken.
fn nameToUnicode(arena: Allocator, name: Name) Allocator.Error!?[]const u8 {
    if (name.isUnicode()) {
        const units = try arena.alloc(u16, name.bytes.len / 2);
        for (units, 0..) |*unit, i| unit.* = std.mem.readInt(u16, name.bytes[i * 2 ..][0..2], .big);
        return utf16ToUtf8(arena, units);
    } else if (name.isMacRoman()) {
        // Only MacRoman is read; it is enough in most cases.
        const units = try arena.alloc(u16, name.bytes.len);
        for (name.bytes, units) |b, *unit| unit.* = mac_roman_table[b];
        return utf16ToUtf8(arena, units);
    }
    return null;
}

fn utf16ToUtf8(arena: Allocator, units: []const u16) Allocator.Error!?[]const u8 {
    return std.unicode.utf16LeToUtf8Alloc(arena, units) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => null,
    };
}

fn collectFamilies(arena: Allocator, table: NameTable, name_id: u16) Allocator.Error!std.ArrayList(FamilyName) {
    var families: std.ArrayList(FamilyName) = .empty;
    var i: u16 = 0;
    while (table.get(i)) |name| : (i += 1) {
        if (name.name_id == name_id and name.isUnicode()) {
            if (try nameToUnicode(arena, name)) |family| {
                try families.append(arena, .{ .name = family, .language = name.language() });
            }
        }
    }

    // If no Unicode English US family name was found then look for English MacRoman as well.
    var has_us = false;
    for (families.items) |f| {
        if (f.language == .english_united_states) has_us = true;
    }
    if (!has_us) {
        i = 0;
        while (table.get(i)) |name| : (i += 1) {
            if (name.name_id == name_id and name.isMacRoman()) {
                if (try nameToUnicode(arena, name)) |family| {
                    try families.append(arena, .{ .name = family, .language = name.language() });
                    break;
                }
            }
        }
    }
    return families;
}

const NamesInfo = struct {
    families: []const FamilyName,
    post_script_name: []const u8,
};

/// The family names and the PostScript name, or null when there is none.
fn parseNames(arena: Allocator, raw: RawFace) Allocator.Error!?NamesInfo {
    const name_data = raw.table(tagOf("name")) orelse return null;
    const table = parseNameTable(name_data) orelse return null;

    // Typographic family first, and the family name when there is none.
    var families = try collectFamilies(arena, table, 16);
    if (families.items.len == 0) families = try collectFamilies(arena, table, 1);

    // Make English US the first one.
    if (families.items.len > 1) {
        for (families.items, 0..) |f, index| {
            if (f.language == .english_united_states) {
                if (index != 0) std.mem.swap(FamilyName, &families.items[0], &families.items[index]);
                break;
            }
        }
    }
    if (families.items.len == 0) return null;

    var i: u16 = 0;
    var found: ?Name = null;
    while (table.get(i)) |name| : (i += 1) {
        if (name.name_id == 6 and name.isSupportedEncoding()) {
            found = name;
            break;
        }
    }
    const post_script = found orelse return null;
    const post_script_name = (try nameToUnicode(arena, post_script)) orelse return null;
    return .{ .families = try families.toOwnedSlice(arena), .post_script_name = post_script_name };
}

const Os2 = struct {
    style: tree.FontStyle,
    weight: u16,
    stretch: tree.FontStretch,
};

/// The style, weight and width from `OS/2`, or the defaults when it is missing or short.
fn parseOs2(raw: RawFace) Os2 {
    const normal: Os2 = .{ .style = .normal, .weight = 400, .stretch = .normal };
    const data = raw.table(tagOf("OS/2")) orelse return normal;
    const version = be16(data, 0) orelse return normal;
    const table_len: usize = switch (version) {
        0 => 78,
        1 => 86,
        2, 3, 4 => 96,
        5 => 100,
        else => return normal,
    };
    if (data.len < table_len) return normal;

    const selection = be16(data, 62) orelse 0;
    const italic = selection & (1 << 0) != 0;
    const oblique = selection & (1 << 9) != 0;
    const style: tree.FontStyle = if (italic) .italic else if (version >= 4 and oblique) .oblique else .normal;

    const stretch: tree.FontStretch = switch (be16(data, 6) orelse 0) {
        1 => .ultra_condensed,
        2 => .extra_condensed,
        3 => .condensed,
        4 => .semi_condensed,
        5 => .normal,
        6 => .semi_expanded,
        7 => .expanded,
        8 => .extra_expanded,
        9 => .ultra_expanded,
        else => .normal,
    };
    return .{ .style = style, .weight = be16(data, 4) orelse 0, .stretch = stretch };
}

/// Whether the `post` table says monospaced, and whether it has an italic angle.
fn parsePost(raw: RawFace) struct { monospaced: bool, italic: bool } {
    const data = raw.table(tagOf("post")) orelse return .{ .monospaced = false, .italic = false };
    // The `isFixedPitch` u32 at offset 12 and the italic angle at 4, as f16.16.
    // A short table is a mismatch with the expected zeros, as in fontdb.
    const monospaced = if (data.len >= 16) !std.mem.eql(u8, data[12..16], &.{ 0, 0, 0, 0 }) else true;
    const italic = if (data.len >= 8) !std.mem.eql(u8, data[4..8], &.{ 0, 0, 0, 0 }) else true;
    return .{ .monospaced = monospaced, .italic = italic };
}

fn parseFaceInfo(arena: Allocator, source: Source, data: []const u8, index: u32) (Allocator.Error || LoadError)!Face {
    const raw = RawFace.parse(data, index) orelse return error.MalformedFont;
    const names = (try parseNames(arena, raw)) orelse return error.UnnamedFont;
    const os2 = parseOs2(raw);
    const post = parsePost(raw);
    var style = os2.style;
    if (style == .normal and post.italic) style = .italic;
    return .{
        .source = source,
        .index = index,
        .families = names.families,
        .post_script_name = names.post_script_name,
        .style = style,
        .weight = os2.weight,
        .stretch = os2.stretch,
        .monospaced = post.monospaced,
    };
}

// The `cmap` table and the `head` flags.

/// One cmap subtable, from its format on. Formats 0, 4, 6, 10, 12 and 13.
const Subtable = struct {
    format: u16,
    data: []const u8,
};

const MappingKind = enum { none, bmp, full, symbol };

/// The subtable used for characters: the most comprehensive one, a symbol
/// table over all others, as in skrifa.
const CodepointMap = struct {
    subtable: Subtable,
    is_symbol: bool,
};

fn mappingKind(platform: u16, encoding: u16) MappingKind {
    // (Unicode, 5) is the variation sequence table, which maps no characters here.
    if (platform == 0 and encoding == 5) return .none;
    if (platform == 3 and encoding == 0) return .symbol;
    if ((platform == 3 and encoding == 10) or (platform == 0 and encoding == 4)) return .full;
    if (platform == 2 or platform == 0 or (platform == 3 and encoding == 1)) return .bmp;
    return .none;
}

fn parseSubtable(cmap: []const u8, offset: usize) ?Subtable {
    const format = be16(cmap, offset) orelse return null;
    return switch (format) {
        0, 4, 6, 10, 12, 13 => .{ .format = format, .data = cmap[offset..] },
        else => null,
    };
}

/// The subtable that maps characters: the records are looked at from the
/// last to the first, and a later kind wins only when it is higher.
fn selectCodepointMap(cmap: []const u8) ?CodepointMap {
    const count: usize = be16(cmap, 2) orelse return null;
    if (count * 8 > cmap.len - 4) return null;

    var best: ?CodepointMap = null;
    var kind: MappingKind = .none;
    var i: usize = count;
    while (i > 0) {
        i -= 1;
        const rec = 4 + i * 8;
        const platform = be16(cmap, rec) orelse return null;
        const encoding = be16(cmap, rec + 2) orelse return null;
        const offset: usize = be32(cmap, rec + 4) orelse return null;
        const k = mappingKind(platform, encoding);
        if (k == .none) continue;
        const subtable = parseSubtable(cmap, offset) orelse continue;
        if (@backingInt(k) > @backingInt(kind)) {
            kind = k;
            best = .{ .subtable = subtable, .is_symbol = k == .symbol };
        }
    }
    return best;
}

/// Format 4 lookup: segments of a binary search, then the glyph array.
fn mapFormat4(d: []const u8, c: u16) ?u32 {
    const seg_count: usize = (be16(d, 6) orelse return null) / 2;
    const end_base: usize = 14;
    const start_base = 16 + 2 * seg_count;
    const delta_base = start_base + 2 * seg_count;
    const range_base = delta_base + 2 * seg_count;
    const glyph_base = range_base + 2 * seg_count;

    var lo: usize = 0;
    var hi: usize = seg_count;
    while (lo < hi) {
        const i = (lo + hi) / 2;
        const start_code = be16(d, start_base + 2 * i) orelse return null;
        if (c < start_code) {
            hi = i;
        } else {
            const end_code = be16(d, end_base + 2 * i) orelse return null;
            if (c > end_code) {
                lo = i + 1;
            } else {
                // The final phase of the lookup.
                const delta: i32 = @as(i16, @bitCast(be16(d, delta_base + 2 * i) orelse return null));
                const range_offset: usize = be16(d, range_base + 2 * i) orelse return null;
                if (range_offset == 0) {
                    const sum: i32 = @as(i32, c) + delta;
                    return @as(u16, @truncate(@as(u32, @bitCast(sum))));
                }
                var offset = range_offset / 2 + (c - start_code);
                offset -|= seg_count - i;
                const gid = be16(d, glyph_base + 2 * offset) orelse return null;
                if (gid == 0) return null;
                const sum: i32 = @as(i32, gid) + delta;
                return @as(u16, @truncate(@as(u32, @bitCast(sum))));
            }
        }
    }
    return null;
}

/// Format 12 and 13: groups of consecutive characters, searched by binary search.
fn mapGroups(d: []const u8, cp: u32, constant: bool) ?u32 {
    const num_groups: usize = be32(d, 12) orelse return null;
    var lo: usize = 0;
    var hi: usize = num_groups;
    while (lo < hi) {
        const i = (lo + hi) / 2;
        const base = 16 + 12 * i;
        const start = be32(d, base) orelse return null;
        const end = be32(d, base + 4) orelse return null;
        const glyph = be32(d, base + 8) orelse return null;
        if (cp < start) {
            hi = i;
        } else if (cp > end) {
            lo = i + 1;
        } else {
            return if (constant) glyph else glyph +% (cp -% start);
        }
    }
    return null;
}

/// The glyph of one codepoint, or null for none.
fn mapSubtable(sub: Subtable, cp: u32) ?u32 {
    const d = sub.data;
    return switch (sub.format) {
        0 => blk: {
            if (cp >= 256) break :blk null;
            if (6 + cp >= d.len) break :blk null;
            break :blk @as(u32, d[6 + cp]);
        },
        4 => blk: {
            if (cp > 0xFFFF) break :blk null;
            break :blk mapFormat4(d, @intCast(cp));
        },
        6 => blk: {
            const first: u32 = be16(d, 6) orelse break :blk null;
            const entry_count: u32 = be16(d, 8) orelse break :blk null;
            const idx = std.math.sub(u32, cp, first) catch break :blk null;
            if (idx >= entry_count) break :blk null;
            break :blk be16(d, 10 + 2 * @as(usize, idx)) orelse break :blk null;
        },
        10 => blk: {
            const start = be32(d, 12) orelse break :blk null;
            const num_chars = be32(d, 16) orelse break :blk null;
            const idx = std.math.sub(u32, cp, start) catch break :blk null;
            if (idx >= num_chars) break :blk null;
            break :blk be16(d, 20 + 2 * @as(usize, idx)) orelse break :blk null;
        },
        12 => mapGroups(d, cp, false),
        13 => mapGroups(d, cp, true),
        else => null,
    };
}

/// The glyph of a codepoint, as skrifa's `Charmap::map`: no `.notdef`, and
/// symbol fonts also at 0xF000 + the codepoint.
fn mapCodepoint(map: CodepointMap, cp: u32) ?u32 {
    if (mapSubtable(map.subtable, cp)) |gid| {
        if (gid != 0) return gid;
    }
    if (map.is_symbol and cp <= 0xFF) {
        if (mapSubtable(map.subtable, cp + 0xF000)) |gid| {
            if (gid != 0) return gid;
        }
    }
    return null;
}

/// Whether the face has the character: a mapping, and not a last-resort font.
fn hasChar(data: []const u8, index: u32, c: u21) bool {
    const raw = RawFace.parse(data, index) orelse return false;
    const cmap = raw.table(tagOf("cmap")) orelse return false;
    const map = selectCodepointMap(cmap) orelse return false;
    if (mapCodepoint(map, c) == null) return false;
    return !isLastResort(raw);
}

/// Bit 14 of the `head` flags: the glyphs are generic, not real support.
fn isLastResort(raw: RawFace) bool {
    const head = raw.table(tagOf("head")) orelse return false;
    if (head.len < 54) return false;
    const flags = be16(head, 16) orelse return false;
    return flags & 0x4000 != 0;
}

/// The position of a stretch on its scale: `ultra_condensed` is 1.
fn stretchNumber(s: tree.FontStretch) i32 {
    return @as(i32, @backingInt(s)) + 1;
}

fn faceAt(faces: []const Face, cands: []const usize, p: usize) *const Face {
    return &faces[cands[p]];
}

/// CSS font matching (css-fonts-3, "font-style matching"), as fontdb's `find_best_match`.
/// Returns the position in `cands`.
fn findBestMatch(gpa: Allocator, faces: []const Face, cands: []const usize, q: Query) Allocator.Error!?usize {
    var set: std.ArrayList(usize) = .empty;
    defer set.deinit(gpa);
    for (0..cands.len) |p| try set.append(gpa, p);

    // Step 4a (`font-stretch`).
    var matches = false;
    for (set.items) |p| {
        if (faceAt(faces, cands, p).stretch == q.stretch) matches = true;
    }
    const matching_stretch: tree.FontStretch = if (matches)
        q.stretch
    else if (@backingInt(q.stretch) <= @backingInt(tree.FontStretch.normal)) blk: {
        // Closest stretch, first checking narrower values and then wider values.
        var best: ?usize = null;
        var best_d: i32 = 0;
        for (set.items) |p| {
            const s = faceAt(faces, cands, p).stretch;
            if (@backingInt(s) < @backingInt(q.stretch)) {
                const d = stretchNumber(q.stretch) - stretchNumber(s);
                if (best == null or d < best_d) {
                    best = p;
                    best_d = d;
                }
            }
        }
        if (best) |b| break :blk faceAt(faces, cands, b).stretch;
        var widest: ?usize = null;
        var widest_d: i32 = 0;
        for (set.items) |p| {
            const s = faceAt(faces, cands, p).stretch;
            const d = stretchNumber(s) - stretchNumber(q.stretch);
            if (widest == null or d < widest_d) {
                widest = p;
                widest_d = d;
            }
        }
        const m = widest orelse return null;
        break :blk faceAt(faces, cands, m).stretch;
    } else blk: {
        // Closest stretch, first checking wider values and then narrower values.
        var best: ?usize = null;
        var best_d: i32 = 0;
        for (set.items) |p| {
            const s = faceAt(faces, cands, p).stretch;
            if (@backingInt(s) > @backingInt(q.stretch)) {
                const d = stretchNumber(s) - stretchNumber(q.stretch);
                if (best == null or d < best_d) {
                    best = p;
                    best_d = d;
                }
            }
        }
        if (best) |b| break :blk faceAt(faces, cands, b).stretch;
        var narrowest: ?usize = null;
        var narrowest_d: i32 = 0;
        for (set.items) |p| {
            const s = faceAt(faces, cands, p).stretch;
            const d = stretchNumber(q.stretch) - stretchNumber(s);
            if (narrowest == null or d < narrowest_d) {
                narrowest = p;
                narrowest_d = d;
            }
        }
        const m = narrowest orelse return null;
        break :blk faceAt(faces, cands, m).stretch;
    };
    retainWhere(&set, faces, cands, struct {
        fn keep(f: *const Face, want: tree.FontStretch) bool {
            return f.stretch == want;
        }
    }.keep, matching_stretch);

    // Step 4b (`font-style`).
    const style_preference: [3]tree.FontStyle = switch (q.style) {
        .italic => .{ .italic, .oblique, .normal },
        .oblique => .{ .oblique, .italic, .normal },
        .normal => .{ .normal, .oblique, .italic },
    };
    var matching_style: ?tree.FontStyle = null;
    for (style_preference) |want| {
        var found = false;
        for (set.items) |p| {
            if (faceAt(faces, cands, p).style == want) found = true;
        }
        if (found) {
            matching_style = want;
            break;
        }
    }
    const style = matching_style orelse return null;
    retainWhere(&set, faces, cands, struct {
        fn keep(f: *const Face, want: tree.FontStyle) bool {
            return f.style == want;
        }
    }.keep, style);

    // Step 4c (`font-weight`).
    //
    // The spec doesn't say what to do if the weight is between 400 and 500 exclusive, so we
    // just use 450 as the cutoff.
    const weight: i32 = q.weight;
    const matching_weight: i32 = if (anyWeight(set.items, faces, cands, weight))
        weight
    else if (400 <= weight and weight < 450 and anyWeight(set.items, faces, cands, 500))
        500 // Check 500 first.
    else if (450 <= weight and weight <= 500 and anyWeight(set.items, faces, cands, 400))
        400 // Check 400 first.
    else if (weight <= 500) blk: {
        // Closest weight, first checking thinner values and then fatter ones.
        var best: ?usize = null;
        var best_d: i32 = 0;
        for (set.items) |p| {
            const w: i32 = faceAt(faces, cands, p).weight;
            if (w <= weight) {
                const d = weight - w;
                if (best == null or d < best_d) {
                    best = p;
                    best_d = d;
                }
            }
        }
        if (best) |b| break :blk faceAt(faces, cands, b).weight;
        var fattest: ?usize = null;
        var fattest_d: i32 = 0;
        for (set.items) |p| {
            const d = @as(i32, faceAt(faces, cands, p).weight) - weight;
            if (fattest == null or d < fattest_d) {
                fattest = p;
                fattest_d = d;
            }
        }
        const m = fattest orelse return null;
        break :blk faceAt(faces, cands, m).weight;
    } else blk: {
        // Closest weight, first checking fatter values and then thinner ones.
        var best: ?usize = null;
        var best_d: i32 = 0;
        for (set.items) |p| {
            const w: i32 = faceAt(faces, cands, p).weight;
            if (w >= weight) {
                const d = w - weight;
                if (best == null or d < best_d) {
                    best = p;
                    best_d = d;
                }
            }
        }
        if (best) |b| break :blk faceAt(faces, cands, b).weight;
        var thinnest: ?usize = null;
        var thinnest_d: i32 = 0;
        for (set.items) |p| {
            const d = weight - @as(i32, faceAt(faces, cands, p).weight);
            if (thinnest == null or d < thinnest_d) {
                thinnest = p;
                thinnest_d = d;
            }
        }
        const m = thinnest orelse return null;
        break :blk faceAt(faces, cands, m).weight;
    };
    retainWhere(&set, faces, cands, struct {
        fn keep(f: *const Face, want: u16) bool {
            return f.weight == want;
        }
    }.keep, @as(u16, @intCast(matching_weight)));

    // Ignore step 4d (`font-size`).
    if (set.items.len == 0) return null;
    return set.items[0];
}

fn anyWeight(set: []const usize, faces: []const Face, cands: []const usize, want: i32) bool {
    for (set) |p| {
        if (@as(i32, faceAt(faces, cands, p).weight) == want) return true;
    }
    return false;
}

/// Drops the positions whose face `keep` rejects, keeping the order.
fn retainWhere(set: *std.ArrayList(usize), faces: []const Face, cands: []const usize, comptime keep: anytype, want: anytype) void {
    var w: usize = 0;
    for (set.items) |p| {
        if (keep(faceAt(faces, cands, p), want)) {
            set.items[w] = p;
            w += 1;
        }
    }
    set.items.len = w;
}

/// A font database: the faces that are loaded, and the families the generic
/// names stand for. Face indices are the `FontKey`s the resolver hands out.
pub const FontDb = struct {
    gpa: Allocator,
    arena: std.heap.ArenaAllocator,
    /// Given to the file reads. Set by the `load*` functions.
    io: ?std.Io = null,
    faces: std.ArrayList(Face) = .empty,
    /// The contents of font files, by path, read the first time a face needs them.
    files: std.StringHashMapUnmanaged([]const u8) = .empty,
    family_serif: []const u8 = "Times New Roman",
    family_sans_serif: []const u8 = "Arial",
    family_cursive: []const u8 = "Comic Sans MS",
    family_fantasy: []const u8 = if (builtin.os.tag == .macos or builtin.os.tag == .ios) "Papyrus" else "Impact",
    family_monospace: []const u8 = "Courier New",

    /// An empty database. Keep it where its address stays: the resolver points at it.
    pub fn init(gpa: Allocator) FontDb {
        return .{ .gpa = gpa, .arena = .init(gpa) };
    }

    pub fn deinit(self: *FontDb) void {
        self.arena.deinit();
    }

    /// Adds the faces of font data. The data is copied.
    pub fn loadFontData(self: *FontDb, data: []const u8) Allocator.Error!void {
        const owned = try self.arena.allocator().dupe(u8, data);
        try self.loadFaces(.{ .binary = owned }, owned);
    }

    /// Adds the faces of a font file.
    pub fn loadFontFile(self: *FontDb, io: std.Io, path: []const u8) !void {
        self.io = io;
        const file = try std.Io.Dir.cwd().openFile(io, path, .{});
        defer file.close(io);
        const len = std.math.cast(usize, (try file.stat(io)).size) orelse return error.FileTooBig;
        if (len == 0) return;
        // Mapped, because only a few of its tables are read.
        var map = try file.createMemoryMap(io, .{ .len = len, .protection = .{ .read = true }, .populate = false });
        defer map.destroy(io);
        const data: []const u8 = map.memory;
        const owned_path = try self.arena.allocator().dupe(u8, path);
        try self.loadFaces(.{ .file = owned_path }, data);
    }

    /// Adds the fonts in a folder and its subfolders, following symlinks once.
    pub fn loadFontsDir(self: *FontDb, io: std.Io, path: []const u8) Allocator.Error!void {
        self.io = io;
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        defer seen.deinit(self.gpa);
        try self.loadFontsDirImpl(io, path, &seen);
    }

    /// Adds the fonts of the system's usual folders and the user's; on Linux
    /// also those of the folders named in the fontconfig files.
    pub fn loadSystemFonts(self: *FontDb, io: std.Io) Allocator.Error!void {
        try self.loadSystemFolders(io);
        self.chooseGenericFamilies();
    }

    /// Points `serif`, `sans-serif` and so on at fonts that are here, unless the
    /// ones they name already are.
    fn chooseGenericFamilies(self: *FontDb) void {
        self.family_sans_serif = self.firstPresent(self.family_sans_serif, &.{ "Helvetica Neue", "Segoe UI", "Noto Sans", "DejaVu Sans", "Liberation Sans", "Open Sans", "Roboto", "Cantarell", "Adwaita Sans", "Ubuntu", "FreeSans" });
        self.family_serif = self.firstPresent(self.family_serif, &.{ "Times", "Noto Serif", "DejaVu Serif", "Liberation Serif", "FreeSerif" });
        self.family_monospace = self.firstPresent(self.family_monospace, &.{ "Menlo", "Consolas", "Noto Sans Mono", "DejaVu Sans Mono", "Liberation Mono", "Adwaita Mono", "Ubuntu Mono", "FreeMono" });
        self.family_cursive = self.firstPresent(self.family_cursive, &.{ "Comic Neue", "Apple Chancery", "Z003", "URW Chancery L", self.family_sans_serif });
        self.family_fantasy = self.firstPresent(self.family_fantasy, &.{ "Papyrus", self.family_sans_serif });
    }

    fn firstPresent(self: *const FontDb, now: []const u8, others: []const []const u8) []const u8 {
        if (self.hasFamily(now)) return now;
        for (others) |name| if (self.hasFamily(name)) return name;
        return now;
    }

    fn hasFamily(self: *const FontDb, name: []const u8) bool {
        for (self.faces.items) |face| {
            for (face.families) |f| if (std.mem.eql(u8, f.name, name)) return true;
        }
        return false;
    }

    fn loadSystemFolders(self: *FontDb, io: std.Io) Allocator.Error!void {
        self.io = io;
        const arena = self.arena.allocator();
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        defer seen.deinit(self.gpa);

        switch (@import("builtin").os.tag) {
            .windows => {
                const windows = environVar("SYSTEMROOT") orelse "C:\\Windows";
                try self.loadFontsDirImpl(io, try std.fs.path.join(arena, &.{ windows, "Fonts" }), &seen);
                if (environVar("LOCALAPPDATA")) |local| {
                    try self.loadFontsDirImpl(io, try std.fs.path.join(arena, &.{ local, "Microsoft\\Windows\\Fonts" }), &seen);
                }
                return;
            },
            .macos => {
                try self.loadFontsDirImpl(io, "/Library/Fonts", &seen);
                try self.loadFontsDirImpl(io, "/System/Library/Fonts", &seen);
                if (environVar("HOME")) |h| try self.loadFontsDirImpl(io, try std.fs.path.join(arena, &.{ h, "Library/Fonts" }), &seen);
                return;
            },
            else => {},
        }

        try self.loadFontsDirImpl(io, "/usr/share/fonts/", &seen);
        try self.loadFontsDirImpl(io, "/usr/local/share/fonts/", &seen);
        const home = environVar("HOME");
        if (home) |h| {
            try self.loadFontsDirImpl(io, try std.fs.path.join(arena, &.{ h, ".fonts" }), &seen);
            try self.loadFontsDirImpl(io, try std.fs.path.join(arena, &.{ h, ".local/share/fonts" }), &seen);
        }

        for (try fontconfigDirs(arena, io, home)) |dir| {
            try self.loadFontsDirImpl(io, dir, &seen);
        }
    }

    pub fn setSerifFamily(self: *FontDb, family: []const u8) Allocator.Error!void {
        self.family_serif = try self.arena.allocator().dupe(u8, family);
    }

    pub fn setSansSerifFamily(self: *FontDb, family: []const u8) Allocator.Error!void {
        self.family_sans_serif = try self.arena.allocator().dupe(u8, family);
    }

    pub fn setCursiveFamily(self: *FontDb, family: []const u8) Allocator.Error!void {
        self.family_cursive = try self.arena.allocator().dupe(u8, family);
    }

    pub fn setFantasyFamily(self: *FontDb, family: []const u8) Allocator.Error!void {
        self.family_fantasy = try self.arena.allocator().dupe(u8, family);
    }

    pub fn setMonospaceFamily(self: *FontDb, family: []const u8) Allocator.Error!void {
        self.family_monospace = try self.arena.allocator().dupe(u8, family);
    }

    fn familyName(self: *const FontDb, family: Family) []const u8 {
        return switch (family) {
            .name => |name| name,
            .serif => self.family_serif,
            .sans_serif => self.family_sans_serif,
            .cursive => self.family_cursive,
            .fantasy => self.family_fantasy,
            .monospace => self.family_monospace,
        };
    }

    /// The face index that best matches the query, in the order of the families.
    pub fn query(self: *const FontDb, q: Query) Allocator.Error!?usize {
        for (q.families) |family| {
            const name = self.familyName(family);
            var candidates: std.ArrayList(usize) = .empty;
            defer candidates.deinit(self.gpa);
            for (self.faces.items, 0..) |face, i| {
                for (face.families) |f| {
                    if (std.mem.eql(u8, f.name, name)) {
                        try candidates.append(self.gpa, i);
                        break;
                    }
                }
            }
            if (candidates.items.len != 0) {
                if (try findBestMatch(self.gpa, self.faces.items, candidates.items, q)) |pos| {
                    return candidates.items[pos];
                }
            }
        }
        return null;
    }

    /// The bytes of a face's font file. A file is read once, and then kept.
    fn faceData(self: *FontDb, face: Face) ?[]const u8 {
        return switch (face.source) {
            .binary => |data| data,
            .file => |path| self.fileData(path),
        };
    }

    fn fileData(self: *FontDb, path: []const u8) ?[]const u8 {
        if (self.files.get(path)) |data| return data;
        const io = self.io orelse return null;
        const arena = self.arena.allocator();
        const data = std.Io.Dir.cwd().readFileAlloc(io, path, arena, .unlimited) catch return null;
        self.files.put(arena, path, data) catch return null;
        return data;
    }

    fn loadFaces(self: *FontDb, source: Source, data: []const u8) Allocator.Error!void {
        const arena = self.arena.allocator();
        // A collection's offsets are four bytes each, so the count cannot be more than that.
        var n: u32 = fontsInCollection(data) orelse 1;
        if (@as(usize, n) > data.len / 4) n = @intCast(data.len / 4);
        var index: u32 = 0;
        while (index < n) : (index += 1) {
            const face = parseFaceInfo(arena, source, data, index) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => {
                    log.warn("Failed to load a font face {d} from source cause {s}.", .{ index, @errorName(err) });
                    continue;
                },
            };
            try self.faces.append(arena, face);
        }
    }

    /// Searches one folder. Symlinks are followed, once per real path.
    fn loadFontsDirImpl(self: *FontDb, io: std.Io, dir_path: []const u8, seen: *std.StringHashMapUnmanaged(void)) Allocator.Error!void {
        const arena = self.arena.allocator();
        var dir = std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true }) catch return;
        defer dir.close(io);
        var it = dir.iterate();
        while (true) {
            const entry = (it.next(io) catch break) orelse break;
            const path = try std.fs.path.join(arena, &.{ dir_path, entry.name });
            const resolved = (try self.canonicalize(io, path, entry.kind, seen)) orelse continue;
            switch (resolved.kind) {
                .file => if (hasFontExtension(resolved.path)) {
                    self.loadFontFile(io, resolved.path) catch |err| switch (err) {
                        error.OutOfMemory => return error.OutOfMemory,
                        else => log.warn("Failed to load '{s}' cause {s}.", .{ resolved.path, @errorName(err) }),
                    };
                },
                .directory => try self.loadFontsDirImpl(io, resolved.path, seen),
                else => {},
            }
        }
    }

    const Resolved = struct {
        path: []const u8,
        kind: std.Io.File.Kind,
    };

    fn canonicalize(self: *FontDb, io: std.Io, path: []const u8, kind: std.Io.File.Kind, seen: *std.StringHashMapUnmanaged(void)) Allocator.Error!?Resolved {
        const arena = self.arena.allocator();
        if (kind != .sym_link) {
            if (seen.count() > 0) {
                if (seen.contains(path)) return null;
                try seen.put(self.gpa, path, {});
            }
            return .{ .path = path, .kind = kind };
        }

        const stat = std.Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = true }) catch return null;
        if (stat.kind == .sym_link) return null;
        const canon = std.Io.Dir.cwd().realPathFileAlloc(io, path, arena) catch return null;
        if (seen.contains(canon)) return null;
        try seen.put(self.gpa, canon, {});
        return .{ .path = canon, .kind = stat.kind };
    }

    /// The face that a CSS query picks for a font, as usvg asks: the families,
    /// then serif as the default.
    pub fn selectFont(self: *FontDb, font: *const tree.Font) Allocator.Error!?tree.FontKey {
        const gpa = self.gpa;
        var name_list: std.ArrayList(Family) = .empty;
        defer name_list.deinit(gpa);
        for (font.families) |family| {
            try name_list.append(gpa, switch (family) {
                .serif => .serif,
                .sans_serif => .sans_serif,
                .cursive => .cursive,
                .fantasy => .fantasy,
                .monospace => .monospace,
                .named => |s| .{ .name = s },
            });
        }

        // Use the default font as fallback.
        try name_list.append(gpa, .serif);

        const index = (try self.query(.{
            .families = name_list.items,
            .weight = font.weight,
            .stretch = font.stretch,
            .style = font.style,
        })) orelse return null;
        return keyOf(index);
    }

    /// A face with `c` that is like the first face in `used`: as usvg does it.
    pub fn selectFallback(self: *FontDb, c: u21, used: []const tree.FontKey) ?tree.FontKey {
        if (used.len == 0) return null;
        const base_index = indexOf(used[0]) orelse return null;
        if (base_index >= self.faces.items.len) return null;
        const base_face = self.faces.items[base_index];

        for (0..self.faces.items.len) |i| {
            const key = keyOf(i);
            if (std.mem.indexOfScalar(tree.FontKey, used, key) != null) continue;

            const face = self.faces.items[i];
            if (base_face.style != face.style and base_face.weight != face.weight and base_face.stretch != face.stretch) continue;

            const data = self.faceData(face) orelse continue;
            if (!hasChar(data, face.index, c)) continue;

            const base_family = englishFamily(base_face.families);
            const new_family = englishFamily(face.families);
            log.warn("Fallback from {s} to {s}.", .{ base_family, new_family });
            return key;
        }
        return null;
    }

    /// The data of a face, with the face index in the collection.
    pub fn load(self: *FontDb, key: tree.FontKey) ?tree.FontData {
        const index = indexOf(key) orelse return null;
        if (index >= self.faces.items.len) return null;
        const face = self.faces.items[index];
        const data = self.faceData(face) orelse return null;
        return .{ .data = data, .index = face.index };
    }

    /// This database as a `FontResolver`.
    pub fn resolver(self: *FontDb) options.FontResolver {
        return .{ .ctx = self, .vtable = &resolver_vtable };
    }
};

const resolver_vtable: options.FontResolver.VTable = .{
    .selectFont = selectFontFn,
    .selectFallback = selectFallbackFn,
    .load = loadFn,
};

fn selectFontFn(ctx: *anyopaque, font: *const tree.Font) ?tree.FontKey {
    const self: *FontDb = @ptrCast(@alignCast(ctx));
    return self.selectFont(font) catch null;
}

fn selectFallbackFn(ctx: *anyopaque, c: u21, _: *const tree.Font, used: []const tree.FontKey) ?tree.FontKey {
    const self: *FontDb = @ptrCast(@alignCast(ctx));
    return self.selectFallback(c, used);
}

fn loadFn(ctx: *anyopaque, key: tree.FontKey) ?tree.FontData {
    const self: *FontDb = @ptrCast(@alignCast(ctx));
    return self.load(key);
}

fn keyOf(index: usize) tree.FontKey {
    return @fromBackingInt(@intCast(@as(u64, index)));
}

fn indexOf(key: tree.FontKey) ?usize {
    return std.math.cast(usize, @as(u64, @backingInt(key)));
}

fn englishFamily(families: []const FamilyName) []const u8 {
    for (families) |f| {
        if (f.language == .english_united_states) return f.name;
    }
    return families[0].name;
}

fn hasFontExtension(path: []const u8) bool {
    const base = std.fs.path.basename(path);
    const dot = std.mem.lastIndexOfScalar(u8, base, '.') orelse return false;
    if (dot == 0) return false;
    const ext = base[dot + 1 ..];
    const exts = [_][]const u8{ "ttf", "ttc", "TTF", "TTC", "otf", "otc", "OTF", "OTC" };
    for (exts) |e| {
        if (std.mem.eql(u8, ext, e)) return true;
    }
    return false;
}

/// An environment variable of this process, read from `/proc/self/environ`.
fn environVar(name: [*:0]const u8) ?[]const u8 {
    const value = std.c.getenv(name) orelse return null;
    return std.mem.span(value);
}

/// The folders named by `<dir>` elements in the fontconfig files, as
/// fontconfig reads them: `FONTCONFIG_FILE`, or the user's file and the
/// system's `local.conf` and `fonts.conf`.
fn fontconfigDirs(arena: Allocator, io: std.Io, home: ?[]const u8) Allocator.Error![]const []const u8 {
    var files: std.ArrayList([]const u8) = .empty;
    if (environVar("FONTCONFIG_FILE")) |file| {
        try files.append(arena, file);
    } else {
        if (environVar("XDG_CONFIG_HOME")) |xdg| {
            try files.append(arena, try std.fs.path.join(arena, &.{ xdg, "fontconfig/fonts.conf" }));
        } else if (home) |h| {
            try files.append(arena, try std.fs.path.join(arena, &.{ h, ".config/fontconfig/fonts.conf" }));
        }
        try files.append(arena, "/etc/fonts/local.conf");
        try files.append(arena, "/etc/fonts/fonts.conf");
    }

    var dirs: std.ArrayList([]const u8) = .empty;
    for (files.items) |file| {
        const text = std.Io.Dir.cwd().readFileAlloc(io, file, arena, .limited(1 << 20)) catch continue;
        var rest: []const u8 = text;
        while (std.mem.indexOf(u8, rest, "<dir")) |at| {
            rest = rest[at + "<dir".len ..];
            // `<dir` is the element, not `<dirs`: the next byte must end the name.
            if (rest.len == 0 or !(rest[0] == ' ' or rest[0] == '>' or rest[0] == '\n' or rest[0] == '\t' or rest[0] == '\r')) continue;
            const close = std.mem.indexOfScalar(u8, rest, '>') orelse break;
            const attrs = rest[0..close];
            const is_xdg = std.mem.indexOf(u8, attrs, "prefix=\"xdg\"") != null;
            rest = rest[close + 1 ..];
            const end = std.mem.indexOf(u8, rest, "</dir>") orelse break;
            const raw_path = std.mem.trim(u8, rest[0..end], &std.ascii.whitespace);
            rest = rest[end + "</dir>".len ..];
            if (raw_path.len == 0) continue;

            if (is_xdg) {
                const data_home = environVar("XDG_DATA_HOME") orelse if (home) |h| try std.fs.path.join(arena, &.{ h, ".local/share" }) else continue;
                try dirs.append(arena, try std.fs.path.join(arena, &.{ data_home, "fonts", raw_path }));
            } else if (raw_path[0] == '~') {
                const h = home orelse continue;
                try dirs.append(arena, try std.fs.path.join(arena, &.{ h, raw_path[1..] }));
            } else {
                try dirs.append(arena, raw_path);
            }
        }
    }
    return dirs.toOwnedSlice(arena);
}

/// Mac OS Roman bytes as UTF-16, from fontdb's `MAC_ROMAN`.
const mac_roman_table: [256]u16 = .{
    0x0000, 0x0001, 0x0002, 0x0003, 0x0004, 0x0005, 0x0006, 0x0007,
    0x0008, 0x0009, 0x000a, 0x000b, 0x000c, 0x000d, 0x000e, 0x000f,
    0x0010, 0x2318, 0x21e7, 0x2325, 0x2303, 0x0015, 0x0016, 0x0017,
    0x0018, 0x0019, 0x001a, 0x001b, 0x001c, 0x001d, 0x001e, 0x001f,
    0x0020, 0x0021, 0x0022, 0x0023, 0x0024, 0x0025, 0x0026, 0x0027,
    0x0028, 0x0029, 0x002a, 0x002b, 0x002c, 0x002d, 0x002e, 0x002f,
    0x0030, 0x0031, 0x0032, 0x0033, 0x0034, 0x0035, 0x0036, 0x0037,
    0x0038, 0x0039, 0x003a, 0x003b, 0x003c, 0x003d, 0x003e, 0x003f,
    0x0040, 0x0041, 0x0042, 0x0043, 0x0044, 0x0045, 0x0046, 0x0047,
    0x0048, 0x0049, 0x004a, 0x004b, 0x004c, 0x004d, 0x004e, 0x004f,
    0x0050, 0x0051, 0x0052, 0x0053, 0x0054, 0x0055, 0x0056, 0x0057,
    0x0058, 0x0059, 0x005a, 0x005b, 0x005c, 0x005d, 0x005e, 0x005f,
    0x0060, 0x0061, 0x0062, 0x0063, 0x0064, 0x0065, 0x0066, 0x0067,
    0x0068, 0x0069, 0x006a, 0x006b, 0x006c, 0x006d, 0x006e, 0x006f,
    0x0070, 0x0071, 0x0072, 0x0073, 0x0074, 0x0075, 0x0076, 0x0077,
    0x0078, 0x0079, 0x007a, 0x007b, 0x007c, 0x007d, 0x007e, 0x007f,
    0x00c4, 0x00c5, 0x00c7, 0x00c9, 0x00d1, 0x00d6, 0x00dc, 0x00e1,
    0x00e0, 0x00e2, 0x00e4, 0x00e3, 0x00e5, 0x00e7, 0x00e9, 0x00e8,
    0x00ea, 0x00eb, 0x00ed, 0x00ec, 0x00ee, 0x00ef, 0x00f1, 0x00f3,
    0x00f2, 0x00f4, 0x00f6, 0x00f5, 0x00fa, 0x00f9, 0x00fb, 0x00fc,
    0x2020, 0x00b0, 0x00a2, 0x00a3, 0x00a7, 0x2022, 0x00b6, 0x00df,
    0x00ae, 0x00a9, 0x2122, 0x00b4, 0x00a8, 0x2260, 0x00c6, 0x00d8,
    0x221e, 0x00b1, 0x2264, 0x2265, 0x00a5, 0x00b5, 0x2202, 0x2211,
    0x220f, 0x03c0, 0x222b, 0x00aa, 0x00ba, 0x03a9, 0x00e6, 0x00f8,
    0x00bf, 0x00a1, 0x00ac, 0x221a, 0x0192, 0x2248, 0x2206, 0x00ab,
    0x00bb, 0x2026, 0x00a0, 0x00c0, 0x00c3, 0x00d5, 0x0152, 0x0153,
    0x2013, 0x2014, 0x201c, 0x201d, 0x2018, 0x2019, 0x00f7, 0x25ca,
    0x00ff, 0x0178, 0x2044, 0x20ac, 0x2039, 0x203a, 0xfb01, 0xfb02,
    0x2021, 0x00b7, 0x201a, 0x201e, 0x2030, 0x00c2, 0x00ca, 0x00c1,
    0x00cb, 0x00c8, 0x00cd, 0x00ce, 0x00cf, 0x00cc, 0x00d3, 0x00d4,
    0xf8ff, 0x00d2, 0x00da, 0x00db, 0x00d9, 0x0131, 0x02c6, 0x02dc,
    0x00af, 0x02d8, 0x02d9, 0x02da, 0x00b8, 0x02dd, 0x02db, 0x02c7,
};

test "fontdb reads the bundled fonts" {
    const io = std.testing.io;
    const dir = ".ref/resvg/crates/resvg/tests/fonts";
    std.Io.Dir.cwd().access(io, dir, .{}) catch return error.SkipZigTest;

    var db = FontDb.init(std.testing.allocator);
    defer db.deinit();
    try db.loadFontsDir(io, dir);
    try std.testing.expect(db.faces.items.len > 0);

    // Noto Sans is there in several weights; the bold one is picked for 700.
    const sans = [_]Family{.{ .name = "Noto Sans" }};
    const regular = (try db.query(.{ .families = &sans, .weight = 400, .stretch = .normal, .style = .normal })) orelse return error.TestUnexpectedResult;
    const bold = (try db.query(.{ .families = &sans, .weight = 700, .stretch = .normal, .style = .normal })) orelse return error.TestUnexpectedResult;
    try std.testing.expect(regular != bold);
    try std.testing.expectEqual(@as(u16, 700), db.faces.items[bold].weight);
    try std.testing.expectEqual(@as(u16, 400), db.faces.items[regular].weight);

    // A family that no face has gives nothing.
    const none = [_]Family{.{ .name = "No Such Family Here" }};
    try std.testing.expectEqual(@as(?usize, null), try db.query(.{ .families = &none, .weight = 400, .stretch = .normal, .style = .normal }));

    // The resolver hands out keys that load the data back.
    const res = db.resolver();
    const font: tree.Font = .{ .families = &.{.{ .named = "Noto Sans" }} };
    const key = res.selectFont(&font) orelse return error.TestUnexpectedResult;
    const data = res.load(key) orelse return error.TestUnexpectedResult;
    try std.testing.expect(data.data.len > 12);
    try std.testing.expectEqual(@as(u32, 0), data.index);

    // Other fonts have Latin letters too; a font that was tried is not given again.
    const used = [_]tree.FontKey{key};
    const other = res.selectFallback('A', &font, &used) orelse return error.TestUnexpectedResult;
    try std.testing.expect(other != key);
    try std.testing.expectEqual(@as(?tree.FontKey, null), res.selectFallback(0x10FFFE, &font, &used));
}

test "cmap formats 4 and 12 map characters" {
    // Format 4 with one segment: 'A'..'C' map to glyphs 1..3 by delta.
    const f4 = [_]u8{
        0, 4, 0, 32, 0, 0, // format, length, language
        0, 4, 0, 2, 0, 0, 0, 0, // segCountX2, search fields
        0x00, 0x43, 0xFF, 0xFF, // endCode: 'C', then the 0xFFFF segment
        0, 0, // reservedPad
        0x00, 0x41, 0xFF, 0xFF, // startCode: 'A', 0xFFFF
        0xFF, 0xC0, 0x00, 0x01, // idDelta: -64 ('A' -> 1), 1
        0, 0, 0, 0, // idRangeOffset
    };
    const sub4: CodepointMap = .{ .subtable = .{ .format = 4, .data = &f4 }, .is_symbol = false };
    try std.testing.expectEqual(@as(?u32, 1), mapCodepoint(sub4, 'A'));
    try std.testing.expectEqual(@as(?u32, 3), mapCodepoint(sub4, 'C'));
    try std.testing.expectEqual(@as(?u32, null), mapCodepoint(sub4, 'D'));

    // Format 12 with one group: U+1F600.. map to glyphs 7..
    const f12 = [_]u8{
        0, 12, 0, 0, 0, 0, 0, 28, 0, 0, 0, 0, // format, reserved, length, language
        0, 0,    0,    1, // numGroups
        0, 0x01, 0xF6, 0x00,
        0, 0x01, 0xF6, 0x4F,
        0, 0,    0,    7,
    };
    const sub12: CodepointMap = .{ .subtable = .{ .format = 12, .data = &f12 }, .is_symbol = false };
    try std.testing.expectEqual(@as(?u32, 7), mapCodepoint(sub12, 0x1F600));
    try std.testing.expectEqual(@as(?u32, 14), mapCodepoint(sub12, 0x1F607));
    try std.testing.expectEqual(@as(?u32, null), mapCodepoint(sub12, 0x1F650));
}

test "CSS matching picks the closest weight" {
    const gpa = std.testing.allocator;
    const faces = [_]Face{
        .{ .source = .{ .binary = "" }, .index = 0, .families = &.{}, .post_script_name = "", .style = .normal, .weight = 300, .stretch = .normal, .monospaced = false },
        .{ .source = .{ .binary = "" }, .index = 0, .families = &.{}, .post_script_name = "", .style = .normal, .weight = 600, .stretch = .normal, .monospaced = false },
        .{ .source = .{ .binary = "" }, .index = 0, .families = &.{}, .post_script_name = "", .style = .italic, .weight = 400, .stretch = .normal, .monospaced = false },
    };
    const cands = [_]usize{ 0, 1, 2 };
    const q: Query = .{ .families = &.{}, .weight = 500, .stretch = .normal, .style = .normal };
    // The italic 400 is out by style. Of the normal faces, 300 is 200 away and 600 is 100 away,
    // but 500 looks at the thinner weights first, so 300 wins.
    const pos = (try findBestMatch(gpa, &faces, &cands, q)) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 0), pos);
}
