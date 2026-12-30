//! Port of the `data-url` crate: `data:` URLs as the Fetch standard reads
//! them (`DataUrl.process`), their MIME type (`parseMime`), and the body with
//! forgiving base64 decoding. The fragment is returned raw: the crate's
//! percent-encoding of it is not needed by usvg, so it is not ported.
const std = @import("std");
const Allocator = std.mem.Allocator;

/// A MIME type with its parameters, as the MIME Sniffing standard parses it.
pub const Mime = struct {
    type_: []const u8,
    subtype: []const u8,
    parameters: []const Parameter = &.{},

    pub const Parameter = struct {
        name: []const u8,
        value: []const u8,
    };

    pub fn matches(self: Mime, type_: []const u8, subtype: []const u8) bool {
        return std.mem.eql(u8, self.type_, type_) and std.mem.eql(u8, self.subtype, subtype);
    }

    pub fn getParameter(self: Mime, name: []const u8) ?[]const u8 {
        for (self.parameters) |p| {
            if (std.mem.eql(u8, p.name, name)) return p.value;
        }
        return null;
    }
};

pub const DataUrlError = error{
    NotADataUrl,
    NoComma,
};

pub const Base64Error = error{
    UnexpectedSymbol,
    AlphabetSymbolAfterPadding,
    LoneAlphabetSymbol,
    Padding,
};

/// The decoded body, and the fragment (after `#`) if there was one.
pub const Decoded = struct {
    body: []const u8,
    fragment: ?[]const u8,
};

pub const DataUrl = struct {
    mime_type: Mime,
    base64: bool,
    encoded_body_plus_fragment: []const u8,

    /// The Fetch standard's data URL processor, on a string.
    pub fn process(arena: Allocator, input: []const u8) (Allocator.Error || DataUrlError)!DataUrl {
        const after_colon = pretendParseDataUrl(input) orelse return error.NotADataUrl;

        const split = findCommaBeforeFragment(after_colon) orelse return error.NoComma;

        const header = try parseHeader(arena, split.before);
        return .{
            .mime_type = header.mime,
            .base64 = header.base64,
            .encoded_body_plus_fragment = split.after,
        };
    }

    /// The body, decoded, and the fragment.
    pub fn decodeToVec(self: DataUrl, arena: Allocator) (Allocator.Error || Base64Error)!Decoded {
        var body: Body = .{
            .arena = arena,
            .base64 = if (self.base64) Base64State{} else null,
        };
        const fragment = try decodeWithoutBase64(&body, self.encoded_body_plus_fragment);
        if (body.base64) |state| try body.finish(state);
        return .{ .body = body.bytes.items, .fragment = fragment };
    }
};

/// Trims leading and trailing C0 controls and spaces, checks for `data:`
/// (ignoring tabs and newlines inside it), and returns what follows the colon.
fn pretendParseDataUrl(input: []const u8) ?[]const u8 {
    var start: usize = 0;
    while (start < input.len and input[start] <= ' ') start += 1;
    const left = input[start..];

    var i: usize = 0;
    for ("data:") |expected| {
        while (i < left.len and isUrlSkipped(left[i])) i += 1;
        if (i >= left.len) return null;
        const c = left[i];
        i += 1;
        if (expected == ':') {
            if (c != ':') return null;
        } else if (std.ascii.toLower(c) != expected) {
            return null;
        }
    }

    var end = left.len;
    while (end > i and left[end - 1] <= ' ') end -= 1;
    return left[i..end];
}

fn isUrlSkipped(c: u8) bool {
    return c == '\t' or c == '\n' or c == '\r';
}

const Split = struct {
    before: []const u8,
    after: []const u8,
};

/// The first comma, unless a `#` comes first.
fn findCommaBeforeFragment(after_colon: []const u8) ?Split {
    for (after_colon, 0..) |byte, i| {
        if (byte == ',') return .{ .before = after_colon[0..i], .after = after_colon[i + 1 ..] };
        if (byte == '#') break;
    }
    return null;
}

const Header = struct {
    mime: Mime,
    base64: bool,
};

fn parseHeader(arena: Allocator, from_colon_to_comma: []const u8) Allocator.Error!Header {
    // "Strip leading and trailing ASCII whitespace"
    //     \t, \n, and \r would have been filtered by the URL parser
    //     \f percent-encoded by the URL parser
    //     space is the only remaining ASCII whitespace
    const trimmed = std.mem.trim(u8, from_colon_to_comma, " \t\n\r");

    const without_base64_suffix = removeBase64Suffix(trimmed);
    const base64 = without_base64_suffix != null;
    const mime_type = without_base64_suffix orelse trimmed;

    var string: std.ArrayList(u8) = .empty;
    if (std.mem.startsWith(u8, mime_type, ";")) {
        try string.appendSlice(arena, "text/plain");
    }
    var in_query = false;
    for (mime_type) |byte| {
        switch (byte) {
            // Ignore ASCII tabs or newlines like the URL parser would
            '\t', '\n', '\r' => continue,

            // https://url.spec.whatwg.org/#c0-control-percent-encode-set
            0...0x08, 0x0B, 0x0C, 0x0E...0x1F, 0x7F...0xFF => try percentEncode(arena, &string, byte),

            // Bytes other than the C0 percent-encode set that are percent-encoded
            // by the URL parser in the query state.
            // '#' is also in that list but cannot occur here
            // since it indicates the start of the URL's fragment.
            ' ', '"', '<', '>' => if (in_query) try percentEncode(arena, &string, byte) else try string.append(arena, byte),

            '?' => {
                in_query = true;
                try string.append(arena, '?');
            },

            // Printable ASCII
            else => try string.append(arena, byte),
        }
    }

    const mime = (try parseMime(arena, string.items)) orelse Mime{
        .type_ = "text",
        .subtype = "plain",
        .parameters = &.{.{ .name = "charset", .value = "US-ASCII" }},
    };
    return .{ .mime = mime, .base64 = base64 };
}

/// The part before `;base64` (spaces allowed before the `;`, tabs and
/// newlines anywhere in it), or null when there is no such suffix.
fn removeBase64Suffix(s: []const u8) ?[]const u8 {
    var i: usize = s.len;
    // The next byte from the back, skipping tabs and newlines.
    const expected = "46esab";
    for (expected) |want| {
        const got = prevSignificant(s, &i) orelse return null;
        const matches = if (std.ascii.isAlphabetic(want)) std.ascii.toLower(got) == want else got == want;
        if (!matches) return null;
    }
    while (true) {
        const got = prevSignificant(s, &i) orelse return null;
        if (got == ' ') continue;
        if (got != ';') return null;
        break;
    }
    return s[0..i];
}

/// Steps back over `s` from `i`, skipping tabs and newlines, and returns the
/// byte it stepped over.
fn prevSignificant(s: []const u8, i: *usize) ?u8 {
    while (i.* > 0) {
        i.* -= 1;
        const b = s[i.*];
        if (isUrlSkipped(b)) continue;
        return b;
    }
    return null;
}

fn percentEncode(arena: Allocator, string: *std.ArrayList(u8), byte: u8) Allocator.Error!void {
    const hex = "0123456789ABCDEF";
    try string.append(arena, '%');
    try string.append(arena, hex[byte >> 4]);
    try string.append(arena, hex[byte & 0x0f]);
}

/// The MIME type of `s`, as the MIME Sniffing standard parses it. Null when
/// it is not a MIME type.
pub fn parseMime(arena: Allocator, s: []const u8) Allocator.Error!?Mime {
    const trimmed = std.mem.trim(u8, s, " \t\n\r");

    const slash = std.mem.indexOfScalar(u8, trimmed, '/') orelse return null;
    const type_ = trimmed[0..slash];
    if (!onlyHttpTokenCodePoints(type_) or type_.len == 0) return null;

    const after_type = trimmed[slash + 1 ..];
    const semi = std.mem.indexOfScalar(u8, after_type, ';');
    const subtype = std.mem.trimEnd(u8, if (semi) |k| after_type[0..k] else after_type, " \t\n\r");
    if (!onlyHttpTokenCodePoints(subtype) or subtype.len == 0) return null;

    var parameters: std.ArrayList(Mime.Parameter) = .empty;
    if (semi) |k| try parseParameters(arena, after_type[k + 1 ..], &parameters);

    return .{
        .type_ = try asciiLowerDup(arena, type_),
        .subtype = try asciiLowerDup(arena, subtype),
        .parameters = try parameters.toOwnedSlice(arena),
    };
}

/// The `name=value` pairs after the `;`. Quoted values may contain `;` and
/// backslash escapes. Invalid pairs are skipped.
fn parseParameters(arena: Allocator, s: []const u8, parameters: *std.ArrayList(Mime.Parameter)) Allocator.Error!void {
    var pieces = std.mem.splitScalar(u8, s, ';');
    while (pieces.next()) |raw_piece| {
        const piece = std.mem.trimStart(u8, raw_piece, " \t\n\r");
        const eq = std.mem.indexOfScalar(u8, piece, '=');
        const name = if (eq) |k| piece[0..k] else piece;
        // We can not early return on an invalid name here, because the value
        // parsing later may consume more semicolon seperated pieces.
        const name_valid = name.len != 0 and onlyHttpTokenCodePoints(name) and !containsName(parameters.items, name);
        const raw_value = if (eq) |k| piece[k + 1 ..] else continue;

        var value: []const u8 = undefined;
        if (std.mem.startsWith(u8, raw_value, "\"")) {
            var unescaped: std.ArrayList(u8) = .empty;
            var chars: []const u8 = raw_value[1..];
            outer: while (true) {
                while (chars.len != 0) {
                    const c = chars[0];
                    chars = chars[1..];
                    switch (c) {
                        '"' => break :outer,
                        '\\' => {
                            if (chars.len != 0) {
                                // A byte is enough: the escaped character is copied whole either way.
                                try unescaped.append(arena, chars[0]);
                                chars = chars[1..];
                            } else if (pieces.next()) |next_piece| {
                                // A semicolon inside a quoted value is not a separator
                                // for the next parameter, but part of the value.
                                chars = next_piece;
                                try unescaped.append(arena, ';');
                            } else {
                                try unescaped.append(arena, '\\');
                            }
                        },
                        else => try unescaped.append(arena, c),
                    }
                }
                if (pieces.next()) |next_piece| {
                    // A semicolon inside a quoted value is not a separator
                    // for the next parameter, but part of the value.
                    try unescaped.append(arena, ';');
                    chars = next_piece;
                } else {
                    break;
                }
            }
            // As in the standard, the validity check looks at the raw value.
            if (!name_valid or !validValue(raw_value)) continue;
            value = try unescaped.toOwnedSlice(arena);
        } else {
            const v = std.mem.trimEnd(u8, raw_value, " \t\n\r");
            if (v.len == 0) continue;
            if (!name_valid or !validValue(v)) continue;
            value = try arena.dupe(u8, v);
        }

        try parameters.append(arena, .{
            .name = try asciiLowerDup(arena, name),
            .value = value,
        });
    }
}

fn containsName(parameters: []const Mime.Parameter, name: []const u8) bool {
    for (parameters) |p| {
        if (std.mem.eql(u8, p.name, name)) return true;
    }
    return false;
}

/// Tab, the printable ASCII range, and the Latin-1 characters U+0080 to U+00FF.
fn validValue(s: []const u8) bool {
    const view = std.unicode.Utf8View.init(s) catch return false;
    var it = view.iterator();
    while (it.nextCodepoint()) |cp| {
        const ok = cp == '\t' or (cp >= ' ' and cp <= '~') or (cp >= 0x80 and cp <= 0xFF);
        if (!ok) return false;
    }
    return true;
}

/// The HTTP token characters of the MIME standard.
fn onlyHttpTokenCodePoints(s: []const u8) bool {
    for (s) |b| {
        const token = std.ascii.isAlphanumeric(b) or std.mem.indexOfScalar(u8, "!#$%&'*+-.^_`|~", b) != null;
        if (!token) return false;
    }
    return true;
}

fn asciiLowerDup(arena: Allocator, s: []const u8) Allocator.Error![]const u8 {
    const out = try arena.alloc(u8, s.len);
    for (s, out) |c, *o| o.* = std.ascii.toLower(c);
    return out;
}

/// Stream state of the forgiving base64 decoder: the bits read so far.
const Base64State = struct {
    bit_buffer: u32 = 0,
    buffer_bit_length: u8 = 0,
    padding_symbols: u8 = 0,
};

/// The decoded bytes so far. With `base64` set, input bytes go through the
/// base64 decoder on the way in.
const Body = struct {
    arena: Allocator,
    bytes: std.ArrayList(u8) = .empty,
    base64: ?Base64State = null,

    fn emit(self: *Body, bytes: []const u8) Allocator.Error!void {
        try self.bytes.appendSlice(self.arena, bytes);
    }

    /// Input bytes, decoded when the body is base64.
    fn push(self: *Body, bytes: []const u8) (Allocator.Error || Base64Error)!void {
        if (self.base64) |*st| {
            for (bytes) |byte| try self.feedOne(st, byte);
        } else {
            try self.emit(bytes);
        }
    }

    /// <https://infra.spec.whatwg.org/#forgiving-base64-decode>, one byte.
    fn feedOne(self: *Body, st: *Base64State, byte: u8) (Allocator.Error || Base64Error)!void {
        const value = base64Value(byte);
        if (value < 0) {
            // Remove ASCII whitespace
            if (byte == ' ' or byte == '\t' or byte == '\n' or byte == '\r' or byte == 0x0C) return;

            if (byte == '=') {
                st.padding_symbols +|= 1;
                return;
            }

            return error.UnexpectedSymbol;
        }
        if (st.padding_symbols > 0) return error.AlphabetSymbolAfterPadding;

        st.bit_buffer <<= 6;
        st.bit_buffer |= @as(u32, @intCast(value));
        // 18 before incrementing means we've just reached 24
        if (st.buffer_bit_length < 18) {
            st.buffer_bit_length += 6;
        } else {
            // We've accumulated four times 6 bits, which equals three times 8 bits.
            const out = [3]u8{
                @truncate(st.bit_buffer >> 16),
                @truncate(st.bit_buffer >> 8),
                @truncate(st.bit_buffer),
            };
            st.buffer_bit_length = 0;
            // No need to reset bit_buffer,
            // since next time we're only gonna read relevant bits.
            try self.emit(&out);
        }
    }

    /// The end of the input: the last bits, if they make whole bytes.
    fn finish(self: *Body, st: Base64State) (Allocator.Error || Base64Error)!void {
        const len = st.buffer_bit_length;
        const pad = st.padding_symbols;
        if (len == 0 and pad == 0) {
            // A multiple of four of alphabet symbols, and nothing else.
        } else if (len == 12 and (pad == 2 or pad == 0)) {
            // A multiple of four of alphabet symbols, followed by two more symbols,
            // optionally followed by two padding characters (which make a total multiple of four).
            const out = [1]u8{@truncate(st.bit_buffer >> 4)};
            try self.emit(&out);
        } else if (len == 18 and (pad == 1 or pad == 0)) {
            // A multiple of four of alphabet symbols, followed by three more symbols,
            // optionally followed by one padding character (which make a total multiple of four).
            const out = [2]u8{ @truncate(st.bit_buffer >> 10), @truncate(st.bit_buffer >> 2) };
            try self.emit(&out);
        } else if (len == 6) {
            return error.LoneAlphabetSymbol;
        } else {
            return error.Padding;
        }
    }
};

/// Index in the base64 alphabet of `byte`, or -1 for a byte outside it.
fn base64Value(byte: u8) i8 {
    return switch (byte) {
        'A'...'Z' => @intCast(byte - 'A'),
        'a'...'z' => @intCast(byte - 'a' + 26),
        '0'...'9' => @intCast(byte - '0' + 52),
        '+' => 62,
        '/' => 63,
        else => -1,
    };
}

/// Percent-decodes `input` into `body`. Tabs and newlines are dropped, and
/// the scan stops at the first `#`, whose text is the fragment.
fn decodeWithoutBase64(body: *Body, input: []const u8) (Allocator.Error || Base64Error)!?[]const u8 {
    var slice_start: usize = 0;
    var i: usize = 0;
    while (i < input.len) : (i += 1) {
        const byte = input[i];
        // We only need to look for 5 different "special" byte values.
        // For everything else we make slices as large as possible, borrowing the input,
        // in order to make fewer write_all() calls.
        if (!(byte == '%' or byte == '#' or byte == '\t' or byte == '\n' or byte == '\r')) continue;

        // Write everything (if anything) "non-special" we've accumulated
        // before this special byte
        if (i > slice_start) {
            try body.push(input[slice_start..i]);
            slice_start = i;
        }
        // Then deal with the special byte.
        switch (byte) {
            '%' => {
                const h = hexDigit(input, i + 1);
                const l = hexDigit(input, i + 2);
                if (h != null and l != null) {
                    // '%' followed by two ASCII hex digits
                    const one_byte: u8 = h.? * 0x10 + l.?;
                    try body.push(&[1]u8{one_byte});
                    slice_start = i + 3;
                }
                // Otherwise slice_start stays where it is: the % sign is part of the next slice.
            },
            '#' => return input[i + 1 ..],
            // Ignore over '\t' | '\n' | '\r'
            else => slice_start = i + 1,
        }
    }
    try body.push(input[slice_start..]);
    return null;
}

fn hexDigit(input: []const u8, index: usize) ?u8 {
    if (index >= input.len) return null;
    return switch (input[index]) {
        '0'...'9' => |c| c - '0',
        'a'...'f' => |c| c - 'a' + 10,
        'A'...'F' => |c| c - 'A' + 10,
        else => null,
    };
}

test "data url with base64 body" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const url = try DataUrl.process(arena, "data:image/png;base64,iVBORw0KGgo=");
    try std.testing.expect(url.mime_type.matches("image", "png"));
    try std.testing.expect(url.base64);
    const decoded = try url.decodeToVec(arena);
    try std.testing.expectEqualSlices(u8, &.{ 0x89, 'P', 'N', 'G', 0x0D, 0x0A, 0x1A, 0x0A }, decoded.body);
    try std.testing.expect(decoded.fragment == null);
}

test "data url without mime type is text/plain" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const url = try DataUrl.process(arena, "data:,Hello%20World!");
    try std.testing.expect(url.mime_type.matches("text", "plain"));
    try std.testing.expectEqualStrings("US-ASCII", url.mime_type.getParameter("charset").?);
    const decoded = try url.decodeToVec(arena);
    try std.testing.expectEqualStrings("Hello World!", decoded.body);
}

test "data url fragment and not a data url" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const url = try DataUrl.process(arena, "data:image/svg+xml,<svg/>#frag");
    const decoded = try url.decodeToVec(arena);
    try std.testing.expectEqualStrings("<svg/>", decoded.body);
    try std.testing.expectEqualStrings("frag", decoded.fragment.?);
    try std.testing.expectError(error.NotADataUrl, DataUrl.process(arena, "http://example.com"));
    try std.testing.expectError(error.NoComma, DataUrl.process(arena, "data:image/png"));
}

test "mime parameters with quoted values" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const mime = (try parseMime(arena, "Text/HTML; Charset=\"a;b\\\"c\"")).?;
    try std.testing.expectEqualStrings("text", mime.type_);
    try std.testing.expectEqualStrings("html", mime.subtype);
    try std.testing.expectEqualStrings("a;b\"c", mime.getParameter("charset").?);
}
