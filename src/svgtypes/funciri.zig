//! Port of resvg/crates/svgtypes/src/funciri.rs.

const std = @import("std");
const Error = @import("error.zig").Error;
const Stream = @import("stream.zig").Stream;
const trimUnicode = @import("stream.zig").trimUnicode;

/// Representation of the [`<IRI>`] type.
///
/// [`<IRI>`]: https://www.w3.org/TR/SVG11/types.html#DataTypeIRI
/// Rust's tuple field `.0` is `value` here.
pub const IRI = struct {
    value: []const u8,

    /// Parsers a `IRI` from a string.
    ///
    /// By the SVG spec, the ID must contain only [Name] characters,
    /// but since no one fallows this it will parse any characters.
    ///
    /// [Name]: https://www.w3.org/TR/xml/#NT-Name
    pub fn fromStr(text: []const u8) Error!IRI {
        return .{ .value = try Stream.parseAll([]const u8, text, parseIri) };
    }
};

/// Representation of the [`<FuncIRI>`] type.
///
/// [`<FuncIRI>`]: https://www.w3.org/TR/SVG11/types.html#DataTypeFuncIRI
/// Rust's tuple field `.0` is `value` here.
pub const FuncIRI = struct {
    value: []const u8,

    /// Parsers a `FuncIRI` from a string.
    ///
    /// By the SVG spec, the ID must contain only [Name] characters,
    /// but since no one fallows this it will parse any characters.
    ///
    /// [Name]: https://www.w3.org/TR/xml/#NT-Name
    pub fn fromStr(text: []const u8) Error!FuncIRI {
        return .{ .value = try Stream.parseAll([]const u8, text, parseFuncIri) };
    }
};

fn isNotAsciiWhitespace(c: u8) bool {
    return !(c == ' ' or c == '\t' or c == '\n' or c == '\r' or c == 0x0C);
}

fn isNotAsciiWhitespaceOrParen(c: u8) bool {
    return isNotAsciiWhitespace(c) and c != ')';
}

fn parseIri(self: *Stream) Error![]const u8 {
    try self.expect("#");
    const link = self.takeWhile(isNotAsciiWhitespace);
    if (link.len == 0) return error.InvalidValue;
    return link;
}

pub fn parseFuncIri(self: *Stream) Error![]const u8 {
    try self.expect("url(");
    self.skipSpaces();
    const url = if (self.peek() == '\'' or self.peek() == '"')
        trimUnicode(try self.parseQuotedString())
    else
        self.takeWhile(isNotAsciiWhitespaceOrParen);

    if (url.len == 0 or url[0] != '#') return error.InvalidValue;
    const link = url[1..];
    if (link.len == 0 or std.mem.indexOfAny(u8, link, "'\"") != null) return error.InvalidValue;

    self.skipSpaces();
    try self.expect(")");
    return link;
}

test "parse iri" {
    try std.testing.expectEqualStrings("id", (try IRI.fromStr("#id")).value);
    try std.testing.expectEqualStrings("id", (try IRI.fromStr("   #id   ")).value);
    try std.testing.expectEqualStrings("1", (try IRI.fromStr("#1")).value);
    // Trailing data is ok for the Stream, by not for IRI.
    var s = Stream{ .text = "#id   text" };
    try std.testing.expectEqualStrings("id", try parseIri(&s));
    try std.testing.expectError(error.UnexpectedData, IRI.fromStr("   #id   text"));
    try std.testing.expectError(error.InvalidValue, IRI.fromStr("# id"));
}

test "parse func iri" {
    try std.testing.expectEqualStrings("id", (try FuncIRI.fromStr("url(#id)")).value);
    try std.testing.expectEqualStrings("1", (try FuncIRI.fromStr("url(#1)")).value);
    try std.testing.expectEqualStrings("id", (try FuncIRI.fromStr("    url(    #id    )   ")).value);
    // Trailing data is ok for the Stream, by not for FuncIRI.
    var s = Stream{ .text = "url(#id) qwe" };
    try std.testing.expectEqualStrings("id", try parseFuncIri(&s));
    try std.testing.expectError(error.UnexpectedData, FuncIRI.fromStr("url(#id) qwe"));
    try std.testing.expectEqualStrings("id", (try FuncIRI.fromStr("url('#id')")).value);
    try std.testing.expectEqualStrings("id", (try FuncIRI.fromStr("url(' #id ')")).value);
    try std.testing.expectEqualStrings("id", (try FuncIRI.fromStr("url(\"#id\")")).value);
    try std.testing.expectEqualStrings("id", (try FuncIRI.fromStr("url(\" #id \")")).value);
}

test "parse err func iri" {
    try std.testing.expectError(error.UnexpectedData, FuncIRI.fromStr("url ( #1 )"));
    try std.testing.expectError(error.InvalidValue, FuncIRI.fromStr("url(#)"));
    try std.testing.expectError(error.InvalidValue, FuncIRI.fromStr("url(# id)"));
    // If single quotes are present around the ID, they should be on both sides
    try std.testing.expectError(error.UnexpectedEnd, FuncIRI.fromStr("url('#id)"));
    try std.testing.expectError(error.InvalidValue, FuncIRI.fromStr("url(#id')"));
}
