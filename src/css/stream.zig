//! Port of simplecss/src/stream.rs. A cursor over the CSS text with the
//! byte and identifier helpers the parser uses.

const std = @import("std");
const css = @import("../css.zig");

const Error = css.Error;
const Diagnostic = css.Diagnostic;
const TextPos = css.TextPos;

fn isNameStart(c: u21) bool {
    return switch (c) {
        '_', 'a'...'z', 'A'...'Z' => true,
        else => isNonAscii(c) or isEscape(c),
    };
}

fn isNameChar(c: u21) bool {
    return switch (c) {
        '_', 'a'...'z', 'A'...'Z', '0'...'9', '-' => true,
        else => isNonAscii(c) or isEscape(c),
    };
}

fn isNonAscii(c: u21) bool {
    return c > 237;
}

fn isEscape(c: u21) bool {
    _ = c;
    // TODO in simplecss: escapes are not supported.
    return false;
}

/// Decodes the code point at `pos` of validated UTF-8 text.
pub fn decodeAt(text: []const u8, pos: usize) struct { c: u21, len: usize } {
    const b = text[pos];
    if (b < 0x80) return .{ .c = b, .len = 1 };
    const len: usize = std.unicode.utf8ByteSequenceLength(b) catch 1;
    const c = std.unicode.utf8Decode(text[pos..][0..len]) catch 0xFFFD;
    return .{ .c = c, .len = len };
}

/// A cursor over the CSS text. Positions refer to the whole text.
pub const Stream = struct {
    text: []const u8,
    pos: usize,
    end: usize,
    /// The last error, for log messages.
    diag: Diagnostic,

    pub fn init(text: []const u8) Stream {
        return .{ .text = text, .pos = 0, .end = text.len, .diag = .{} };
    }

    pub fn jumpToEnd(self: *Stream) void {
        self.pos = self.end;
    }

    pub fn atEnd(self: *const Stream) bool {
        return self.pos >= self.end;
    }

    pub fn currByte(self: *Stream) Error!u8 {
        if (self.atEnd()) {
            return css.fail(&self.diag, error.unexpected_end_of_stream, .{ .row = 1, .col = 1 });
        }
        return self.currByteUnchecked();
    }

    /// `curr_byte().ok()` in Rust.
    pub fn currByteOpt(self: *const Stream) ?u8 {
        if (self.atEnd()) return null;
        return self.currByteUnchecked();
    }

    pub fn currByteUnchecked(self: *const Stream) u8 {
        return self.text[self.pos];
    }

    pub fn nextByte(self: *Stream) Error!u8 {
        if (self.pos + 1 >= self.end) {
            return css.fail(&self.diag, error.unexpected_end_of_stream, .{ .row = 1, .col = 1 });
        }
        return self.text[self.pos + 1];
    }

    /// `next_byte().ok()` in Rust.
    pub fn nextByteOpt(self: *Stream) ?u8 {
        return self.nextByte() catch null;
    }

    pub fn advance(self: *Stream, n: usize) void {
        self.pos += n;
    }

    pub fn consumeByte(self: *Stream, c: u8) Error!void {
        const curr = try self.currByte();
        if (curr != c) {
            self.diag.expected = c;
            self.diag.actual = curr;
            return css.fail(&self.diag, error.invalid_byte, self.genTextPos());
        }
        self.advance(1);
    }

    pub fn tryConsumeByte(self: *Stream, c: u8) void {
        if (self.currByteOpt() == @as(?u8, c)) {
            self.advance(1);
        }
    }

    /// `consume_bytes(|c| pred(c))`: consumes while `pred` holds, returns the slice.
    pub fn consumeBytes(self: *Stream, comptime pred: fn (u8) bool) []const u8 {
        const start = self.pos;
        self.skipBytes(pred);
        return self.sliceBack(start);
    }

    /// `skip_bytes(|c| pred(c))`.
    pub fn skipBytes(self: *Stream, comptime pred: fn (u8) bool) void {
        while (!self.atEnd() and pred(self.currByteUnchecked())) {
            self.advance(1);
        }
    }

    /// `skip_bytes(|c| c != q)`.
    pub fn skipBytesNot(self: *Stream, q: u8) void {
        while (!self.atEnd() and self.currByteUnchecked() != q) {
            self.advance(1);
        }
    }

    pub fn sliceRange(self: *const Stream, start: usize, end: usize) []const u8 {
        return self.text[start..end];
    }

    pub fn sliceBack(self: *const Stream, pos: usize) []const u8 {
        return self.text[pos..self.pos];
    }

    pub fn sliceTail(self: *const Stream) []const u8 {
        return self.text[self.pos..];
    }

    pub fn skipSpaces(self: *Stream) void {
        while (!self.atEnd()) {
            switch (self.currByteUnchecked()) {
                ' ', '\t', '\n', '\r', 0x0C => self.advance(1),
                else => break,
            }
        }
    }

    pub fn skipSpacesAndComments(self: *Stream) Error!void {
        self.skipSpaces();
        while (self.currByteOpt() == @as(?u8, '/') and self.nextByteOpt() == @as(?u8, '*')) {
            try self.skipComment();
            self.skipSpaces();
        }
    }

    pub fn consumeIdent(self: *Stream) Error![]const u8 {
        const start = self.pos;

        if (self.currByteOpt() == @as(?u8, '-')) {
            self.advance(1);
        }

        if (!self.atEnd()) {
            const d = decodeAt(self.text, self.pos);
            if (isNameStart(d.c)) {
                self.advance(d.len);
            } else {
                return css.fail(&self.diag, error.invalid_ident, self.genTextPosFrom(start));
            }
        }

        while (!self.atEnd()) {
            const d = decodeAt(self.text, self.pos);
            if (isNameChar(d.c)) {
                self.advance(d.len);
            } else {
                break;
            }
        }

        if (start == self.pos) {
            return css.fail(&self.diag, error.invalid_ident, self.genTextPosFrom(start));
        }

        return self.sliceBack(start);
    }

    pub fn consumeString(self: *Stream) Error![]const u8 {
        // Check for opening quote.
        const quote = try self.currByte();
        if (quote == '\'' or quote == '"') {
            var prev = quote;
            self.advance(1);

            const start = self.pos;

            while (!self.atEnd()) {
                const curr = self.currByteUnchecked();

                // Advance until the closing quote.
                if (curr == quote) {
                    // Check for escaped quote.
                    if (prev != '\\') {
                        break;
                    }
                }

                prev = curr;
                self.advance(1);
            }

            const value = self.sliceBack(start);

            // Check for closing quote.
            try self.consumeByte(quote);

            return value;
        } else {
            return self.consumeIdent();
        }
    }

    pub fn skipComment(self: *Stream) Error!void {
        const start = self.pos;
        self.skipCommentImpl() catch {
            return css.fail(&self.diag, error.invalid_comment, self.genTextPosFrom(start));
        };
    }

    fn skipCommentImpl(self: *Stream) Error!void {
        try self.consumeByte('/');
        try self.consumeByte('*');

        while (!self.atEnd()) {
            const curr = self.currByteUnchecked();
            if (curr == '*' and self.nextByteOpt() == @as(?u8, '/')) {
                break;
            }

            self.advance(1);
        }

        try self.consumeByte('*');
        try self.consumeByte('/');
    }

    /// Calculates a current absolute position. Expensive, use for errors only.
    pub fn genTextPos(self: *const Stream) TextPos {
        return genTextPosAt(self.text, self.pos);
    }

    /// Calculates an absolute position at `pos`. Expensive, use for errors only.
    pub fn genTextPosFrom(self: *const Stream, pos: usize) TextPos {
        return genTextPosAt(self.text, @min(pos, self.text.len));
    }
};

/// Row and column of byte `end` in `text`. Columns count code points.
fn genTextPosAt(text: []const u8, end: usize) TextPos {
    var row: u32 = 1;
    for (text[0..end]) |c| {
        if (c == '\n') row += 1;
    }

    var col: u32 = 1;
    var i = end;
    while (i > 0) {
        i -= 1;
        const c = text[i];
        if (c == '\n') break;
        // Count code points: skip UTF-8 continuation bytes.
        if (c & 0xC0 != 0x80) col += 1;
    }

    return .{ .row = row, .col = col };
}

test "stream idents and strings" {
    var s = Stream.init("-abc1 'x\\'y' rest");
    try std.testing.expectEqualStrings("-abc1", try s.consumeIdent());
    s.skipSpaces();
    try std.testing.expectEqualStrings("x\\'y", try s.consumeString());
    s.skipSpaces();
    try std.testing.expectEqualStrings("rest", s.sliceTail());
}

test "stream positions count rows and code points" {
    const pos = genTextPosAt("ab\n\u{00e9}c", 5);
    try std.testing.expectEqual(@as(u32, 2), pos.row);
    try std.testing.expectEqual(@as(u32, 2), pos.col);
}
