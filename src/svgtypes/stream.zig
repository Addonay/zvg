//! Port of resvg/crates/svgtypes/src/stream.rs.
//!
//! A streaming text parser over bytes. Positions are byte offsets.

const std = @import("std");
const Error = @import("error.zig").Error;
const number = @import("number.zig");
const length = @import("length.zig");
const angle = @import("angle.zig");
const color = @import("color.zig");
const directional_position = @import("directional_position.zig");

fn isAsciiWhitespace(c: u8) bool {
    // Same set as Rust's `u8::is_ascii_whitespace`: no vertical tab.
    return c == ' ' or c == '\t' or c == '\n' or c == '\r' or c == 0x0C;
}

fn isAsciiDigit(c: u8) bool {
    return c >= '0' and c <= '9';
}

fn isAsciiAlphanumeric(c: u8) bool {
    return isAsciiDigit(c) or (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z');
}

fn isNameStart(c: u21) bool {
    return c == '_' or (c < 128 and isAsciiAlpha(@intCast(c))) or isNonAsciiIdent(c);
}

fn isAsciiAlpha(c: u8) bool {
    return (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z');
}

fn isNameChar(c: u21) bool {
    return c == '-' or (c < 128 and isAsciiDigit(@intCast(c))) or isNameStart(c);
}

/// <https://www.w3.org/TR/css-syntax-3/#non-ascii-ident-code-point>
fn isNonAsciiIdent(c: u21) bool {
    return switch (c) {
        0xB7,
        0xC0...0xD6,
        0xD8...0xF6,
        0xF8...0x37D,
        0x37F...0x1FFF,
        0x200C,
        0x200D,
        0x203F,
        0x2040,
        0x2070...0x218F,
        0x2C00...0x2FEF,
        0x3001...0xD7FF,
        0xF900...0xFDCF,
        0xFDF0...0xFFFD,
        0x10000...0x10FFFF,
        => true,
        else => false,
    };
}

/// Same as Rust's `str::trim`: strips Unicode white space from both ends.
pub fn trimUnicode(text: []const u8) []const u8 {
    var start: usize = 0;
    while (start < text.len) {
        const ch = decodeAt(text, start) orelse break;
        if (!isUnicodeWhitespace(ch.c)) break;
        start += ch.len;
    }

    var end: usize = text.len;
    while (end > start) {
        // Walk back to the first byte of the last character.
        var begin = end - 1;
        while (begin > start and (text[begin] & 0xC0) == 0x80) begin -= 1;
        const ch = decodeAt(text, begin) orelse break;
        if (!isUnicodeWhitespace(ch.c)) break;
        end = begin;
    }

    return text[start..end];
}

fn isUnicodeWhitespace(c: u21) bool {
    return switch (c) {
        0x09...0x0D, 0x20, 0x85, 0xA0, 0x1680, 0x2000...0x200A, 0x2028, 0x2029, 0x202F, 0x205F, 0x3000 => true,
        else => false,
    };
}

pub fn decodeAt(text: []const u8, i: usize) ?struct { c: u21, len: usize } {
    if (i >= text.len) return null;
    const len = std.unicode.utf8ByteSequenceLength(text[i]) catch return null;
    if (i + len > text.len) return null;
    const c = std.unicode.utf8Decode(text[i .. i + len]) catch return null;
    return .{ .c = c, .len = len };
}

/// A streaming text parsing interface.
pub const Stream = struct {
    text: []const u8,
    pos: usize = 0,

    // Methods that Rust defines in the number, length and angle modules.
    pub const parseNumber = number.parseNumber;
    pub const parseListNumber = number.parseListNumber;
    pub const parseLength = length.parseLength;
    pub const parseListLength = length.parseListLength;
    pub const parseAngle = angle.parseAngle;
    pub const parseAngleUnit = angle.parseAngleUnit;
    pub const parseColor = color.parseColor;
    pub const tryParseColor = color.tryParseColor;
    pub const parseDirectionalPosition = directional_position.parseDirectionalPosition;

    /// Parses the whole text with `f`, except for white space around the value.
    pub fn parseAll(comptime T: type, text: []const u8, comptime f: fn (*Stream) Error!T) Error!T {
        var s = Stream{ .text = text };
        s.skipSpaces();
        const value = try f(&s);
        s.skipSpaces();

        if (!s.atEnd()) return error.UnexpectedData;

        return value;
    }

    /// Sets current position equal to the end.
    ///
    /// Used to indicate end of parsing on error.
    pub fn jumpToEnd(self: *Stream) void {
        self.pos = self.text.len;
    }

    /// Checks if the stream is reached the end.
    pub fn atEnd(self: *const Stream) bool {
        return self.pos == self.text.len;
    }

    /// Returns the text from the current position to the end.
    pub fn rest(self: *const Stream) []const u8 {
        return self.text[self.pos..];
    }

    /// Returns the text from `pos` to the current position.
    pub fn sliceBack(self: *const Stream, pos: usize) []const u8 {
        return self.text[pos..self.pos];
    }

    /// Returns the byte at the current position.
    pub fn peek(self: *const Stream) ?u8 {
        if (self.pos >= self.text.len) return null;
        return self.text[self.pos];
    }

    /// Checks that the next token is a number.
    pub fn isNumberStart(self: *const Stream) bool {
        const c = self.peek() orelse return false;
        return c == '+' or c == '-' or c == '.' or isAsciiDigit(c);
    }

    /// Advances by `n` bytes.
    pub fn advance(self: *Stream, n: usize) void {
        self.pos += n;
    }

    /// Skips `text` if the stream continues with it.
    pub fn eat(self: *Stream, text: []const u8) bool {
        const found = std.mem.startsWith(u8, self.text[self.pos..], text);

        if (found) self.advance(text.len);

        return found;
    }

    /// Skips `text`, which has to be next.
    pub fn expect(self: *Stream, text: []const u8) Error!void {
        if (self.atEnd()) return error.UnexpectedEnd;

        if (!self.eat(text)) return error.UnexpectedData;
    }

    /// Consumes bytes as long as `f` returns `true`.
    ///
    /// To end at a char boundary, `f` may only return `false` for ASCII bytes
    /// or the first byte of a char.
    pub fn takeWhile(self: *Stream, comptime f: fn (u8) bool) []const u8 {
        const start = self.pos;

        while (self.peek()) |c| {
            if (!f(c)) break;
            self.advance(1);
        }

        return self.sliceBack(start);
    }

    /// Skips white space.
    pub fn skipSpaces(self: *Stream) void {
        _ = self.takeWhile(isAsciiWhitespace);
    }

    /// Skips the separator between two values of a list, which is white space and/or a comma.
    pub fn skipSeparator(self: *Stream) void {
        self.skipSpaces();
        _ = self.eat(",");
    }

    /// Parses a single [ident](https://drafts.csswg.org/css-syntax-3/#typedef-ident-token).
    pub fn parseIdent(self: *Stream) Error![]const u8 {
        const r = self.rest();
        const name = if (r.len > 0 and r[0] == '-') r[1..] else r;

        // The first character of `name` must be `-` or a name start.
        const first = decodeAt(name, 0) orelse return error.InvalidValue;
        if (!(first.c == '-' or isNameStart(first.c))) return error.InvalidValue;

        // `find` on chars: the first char that is not a name char.
        var len: usize = r.len;
        var i: usize = 0;
        while (i < r.len) {
            const ch = decodeAt(r, i) orelse {
                len = i;
                break;
            };
            if (!isNameChar(ch.c)) {
                len = i;
                break;
            }
            i += ch.len;
        }

        self.advance(len);
        return r[0..len];
    }

    /// Consumes a single ident consisting of ASCII characters, if available.
    pub fn consumeAsciiIdent(self: *Stream) []const u8 {
        return self.takeWhile(isAsciiIdentByte);
    }

    fn isAsciiIdentByte(c: u8) bool {
        return isAsciiAlphanumeric(c) or c == '-' or c == '_';
    }

    /// Parses a single [quoted string](https://drafts.csswg.org/css-syntax-3/#typedef-string-token)
    pub fn parseQuotedString(self: *Stream) Error![]const u8 {
        const quote: u8 = switch (self.peek() orelse return error.UnexpectedEnd) {
            '\'' => '\'',
            '"' => '"',
            else => return error.InvalidValue,
        };
        self.advance(1);

        // Same as the Rust closure: a quote ends the string unless it follows a backslash.
        const start = self.pos;
        var prev: u8 = quote;
        while (self.peek()) |c| {
            const is_end = c == quote and prev != '\\';
            prev = c;
            if (is_end) break;
            self.advance(1);
        }
        const value = self.sliceBack(start);

        if (self.atEnd()) return error.UnexpectedEnd;

        self.advance(1);
        return value;
    }

    /// Parses number or percent from the stream.
    ///
    /// Percent value will be normalized.
    pub fn parseNumberOrPercent(self: *Stream) Error!f64 {
        const n = try self.parseNumber();
        return if (self.eat("%")) n / 100.0 else n;
    }
};

test "is_name_start and is_name_char" {
    try std.testing.expect(isNameStart('_'));
    try std.testing.expect(isNameStart('a'));
    try std.testing.expect(!isNameStart('1'));
    try std.testing.expect(isNameChar('1'));
    try std.testing.expect(isNameChar('-'));
    try std.testing.expect(isNameStart(0x00E9));
}

test "parseIdent" {
    var s = Stream{ .text = "-webkit-foo bar" };
    try std.testing.expectEqualStrings("-webkit-foo", try s.parseIdent());
    s.skipSpaces();
    try std.testing.expectEqualStrings("bar", try s.parseIdent());
    var bad = Stream{ .text = "1abc" };
    try std.testing.expectError(error.InvalidValue, bad.parseIdent());
}
