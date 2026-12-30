//! Port of roxmltree/src/tokenizer.rs. Splits the XML text into tokens and
//! reports them to an event sink (the parser in `parse.zig`).

const std = @import("std");
const xml = @import("../xml.zig");

const Error = xml.Error;
const Diagnostic = xml.Diagnostic;
const TextPos = xml.TextPos;
const Range = xml.Range;

/// Extension methods for XML-subset only operations.
pub fn isXmlNameStart(c: u21) bool {
    // Check for ASCII first.
    if (c <= 128) return isXmlNameStartByte(@intCast(c));
    return switch (c) {
        0x0000C0...0x0000D6,
        0x0000D8...0x0000F6,
        0x0000F8...0x0002FF,
        0x000370...0x00037D,
        0x00037F...0x001FFF,
        0x00200C...0x00200D,
        0x002070...0x00218F,
        0x002C00...0x002FEF,
        0x003001...0x00D7FF,
        0x00F900...0x00FDCF,
        0x00FDF0...0x00FFFD,
        0x010000...0x0EFFFF,
        => true,
        else => false,
    };
}

/// Checks if the value is within the NameChar range.
pub fn isXmlName(c: u21) bool {
    // Check for ASCII first.
    if (c <= 128) return isXmlNameByte(@intCast(c));
    return switch (c) {
        0x0000B7,
        0x0000C0...0x0000D6,
        0x0000D8...0x0000F6,
        0x0000F8...0x0002FF,
        0x000300...0x00036F,
        0x000370...0x00037D,
        0x00037F...0x001FFF,
        0x00200C...0x00200D,
        0x00203F...0x002040,
        0x002070...0x00218F,
        0x002C00...0x002FEF,
        0x003001...0x00D7FF,
        0x00F900...0x00FDCF,
        0x00FDF0...0x00FFFD,
        0x010000...0x0EFFFF,
        => true,
        else => false,
    };
}

/// Checks if the value is within the Char range.
pub fn isXmlChar(c: u21) bool {
    // Does not check for surrogate code points U+D800-U+DFFF,
    // since that check was performed when the text was validated.
    if (c < 0x20) return isXmlSpaceByte(@intCast(c));
    return !(c == 0xFFFF or c == 0xFFFE);
}

/// `[ \r\n\t]`
pub fn isXmlSpaceByte(b: u8) bool {
    return b == ' ' or b == '\t' or b == '\n' or b == '\r';
}

pub fn isXmlNameStartByte(b: u8) bool {
    return (b >= 'A' and b <= 'Z') or (b >= 'a' and b <= 'z') or b == ':' or b == '_';
}

pub fn isXmlNameByte(b: u8) bool {
    return (b >= 'A' and b <= 'Z') or (b >= 'a' and b <= 'z') or (b >= '0' and b <= '9') or
        b == ':' or b == '_' or b == '-' or b == '.';
}

/// ASCII Char range.
pub fn isXmlCharByte(b: u8) bool {
    return b > 0x20 or isXmlSpaceByte(b);
}

/// Decodes the code point at `pos` of validated UTF-8 text.
fn decodeAt(text: []const u8, pos: usize) struct { c: u21, len: usize } {
    const b = text[pos];
    if (b < 0x80) return .{ .c = b, .len = 1 };
    const len: usize = std.unicode.utf8ByteSequenceLength(b) catch 1;
    const c = std.unicode.utf8Decode(text[pos..][0..len]) catch 0xFFFD;
    return .{ .c = c, .len = len };
}

/// `char::from_u32`: surrogates and values past U+10FFFF give `null`.
fn charFromU32(n: u32) ?u21 {
    if (n > 0x10FFFF) return null;
    if (n >= 0xD800 and n <= 0xDFFF) return null;
    return @intCast(n);
}

fn isXmlStr(s: []const u8, value_start: usize, stream: *Stream) Error!void {
    var is_ascii_xml_str = true;
    for (s) |b| {
        is_ascii_xml_str = is_ascii_xml_str and (b < 0x80 and isXmlCharByte(b));
    }
    if (is_ascii_xml_str) return;

    // Cold path: check each code point.
    var i: usize = 0;
    while (i < s.len) {
        const d = decodeAt(s, i);
        if (!isXmlChar(d.c)) {
            stream.diag.char = d.c;
            return xml.fail(stream.diag, error.non_xml_char, stream.genTextPosFrom(value_start + i));
        }
        i += d.len;
    }
}

/// A string slice. Like `[]const u8`, but also contains the position in the input XML
/// from which it was parsed.
pub const StrSpan = struct {
    text: []const u8,
    start: usize,

    pub fn from(text: []const u8) StrSpan {
        return .{ .text = text, .start = 0 };
    }

    pub fn range(self: StrSpan) Range {
        return .{ .start = self.start, .end = self.start + self.text.len };
    }

    pub fn asStr(self: StrSpan) []const u8 {
        return self.text;
    }
};

/// Token payloads. Rust tuple variants are named structs here.
pub const Token = union(enum) {
    // <?target content?>
    processing_instruction: struct { target: []const u8, value: ?[]const u8, range: Range },
    // <!-- text -->
    comment: struct { text: []const u8, range: Range },
    // <!ENTITY ns_extend "http://test.com">
    entity_declaration: struct { name: []const u8, definition: StrSpan },
    // <ns:elem
    element_start: struct { prefix: []const u8, local: []const u8, start: usize },
    // ns:attr="value"
    attribute: struct {
        range: Range,
        qname_len: u32,
        eq_len: u32,
        prefix: []const u8,
        local: []const u8,
        value: StrSpan,
    },
    element_end: struct { end: ElementEnd, range: Range },
    // Contains text between elements including whitespaces.
    text: struct { text: []const u8, range: Range },
    // <![CDATA[text]]>
    cdata: struct { text: []const u8, range: Range },
};

/// `ElementEnd` token.
pub const ElementEnd = union(enum) {
    /// Indicates `>`
    open,
    /// Indicates `</ns:name>`
    close: struct { prefix: []const u8, local: []const u8 },
    /// Indicates `/>`
    empty,
};

/// Representation of the Reference value.
pub const Reference = union(enum) {
    /// An entity reference.
    entity: []const u8,
    /// A character reference.
    char: u21,
};

/// The external ID of a DTD entity: the public ID (may be absent) and the URI.
pub const ExternalId = struct {
    pub_id: ?[]const u8,
    uri: []const u8,
};

/// Result of the entity resolver: a value or an error message.
pub const ResolveResult = union(enum) {
    ok: ?[]const u8,
    err: []const u8,
};

/// Parses the document. `events` needs `token(Token) Error!void` and
/// `resolveEntity(?[]const u8, []const u8) ResolveResult`.
pub fn parse(text: []const u8, allow_dtd: bool, events: anytype, diag: *Diagnostic) Error!void {
    var s = Stream.init(text, diag);

    try parseDeclaration(&s);

    try parseMisc(&s, events);

    s.skipSpaces();
    if (s.startsWith("<!DOCTYPE")) {
        if (!allow_dtd) return xml.fail(diag, error.dtd_detected, .{ .row = 1, .col = 1 });

        try parseDoctype(&s, events);
        try parseMisc(&s, events);
    }

    s.skipSpaces();
    if (s.currByteOpt() == @as(?u8, '<')) {
        if (try parseStartTag(&s, events)) {
            try parseContent(&s, events);
        }
    }

    try parseMisc(&s, events);

    if (!s.atEnd()) return xml.fail(diag, error.unknown_token, s.genTextPos());
}

// Misc ::= Comment | PI | S
fn parseMisc(s: *Stream, events: anytype) Error!void {
    while (!s.atEnd()) {
        s.skipSpaces();
        if (s.startsWith("<!--")) {
            try parseComment(s, events);
        } else if (s.startsWith("<?")) {
            try parsePi(s, events);
        } else {
            break;
        }
    }
}

// XMLDecl ::= '<?xml' VersionInfo EncodingDecl? SDDecl? S? '?>'
//
// We don't actually return a token for the XML declaration and only validate it.
fn parseDeclaration(s: *Stream) Error!void {
    // Skip UTF-8 BOM.
    if (s.startsWith("\xEF\xBB\xBF")) {
        s.advance(3);
    }

    if (!s.startsWith("<?xml ")) return;

    s.advance(5); // <?xml
    try consumePiSpaces(s);

    // The `version` "attribute" is mandatory.
    if (!s.startsWith("version")) {
        // Will trigger the InvalidString error, which is what we want.
        return s.skipString("version");
    }
    _ = try parseAttribute(s);
    try consumePiSpaces(s);

    if (s.startsWith("encoding")) {
        _ = try parseAttribute(s);
        try consumePiSpaces(s);
    }

    if (s.startsWith("standalone")) {
        _ = try parseAttribute(s);
    }

    s.skipSpaces();
    try s.skipString("?>");
}

// '<!--' ((Char - '-') | ('-' (Char - '-')))* '-->'
fn parseComment(s: *Stream, events: anytype) Error!void {
    const start = s.pos;
    s.advance(4);
    const text = try s.consumeCharsUntilSeq("-->");
    try s.skipString("-->");

    if (std.mem.indexOf(u8, text, "--") != null) {
        return xml.fail(s.diag, error.invalid_comment, s.genTextPosFrom(start));
    }

    if (std.mem.endsWith(u8, text, "-")) {
        return xml.fail(s.diag, error.invalid_comment, s.genTextPosFrom(start));
    }

    const range = s.rangeFrom(start);
    try events.token(.{ .comment = .{ .text = text, .range = range } });
}

// PI       ::= '<?' PITarget (S (Char* - (Char* '?>' Char*)))? '?>'
// PITarget ::= Name - (('X' | 'x') ('M' | 'm') ('L' | 'l'))
fn parsePi(s: *Stream, events: anytype) Error!void {
    if (s.startsWith("<?xml ")) {
        return xml.fail(s.diag, error.unexpected_declaration, s.genTextPos());
    }

    const start = s.pos;
    s.advance(2);
    const target_start = s.pos;
    const target = try s.consumeName();
    // `PITarget ::= Name - (('X' | 'x') ('M' | 'm') ('L' | 'l'))`:
    // a target equal to `xml` (case-insensitively) is reserved and not a
    // valid processing instruction target.
    if (std.ascii.eqlIgnoreCase(target, "xml")) {
        return xml.fail(s.diag, error.invalid_name, s.genTextPosFrom(target_start));
    }

    try consumePiSpaces(s);

    const content = try s.consumeCharsUntilSeq("?>");
    const value: ?[]const u8 = if (content.len != 0) content else null;

    try s.skipString("?>");

    const range = s.rangeFrom(start);
    try events.token(.{ .processing_instruction = .{ .target = target, .value = value, .range = range } });
}

fn consumePiSpaces(s: *Stream) Error!void {
    if (!s.startsWith("?>")) {
        try s.consumeSpaces();
    }
}

fn parseDoctype(s: *Stream, events: anytype) Error!void {
    const start = s.pos;
    try parseDoctypeStart(s);
    s.skipSpaces();

    if (s.currByteOpt() == @as(?u8, '>')) {
        s.advance(1);
        return;
    }

    s.advance(1); // [
    while (!s.atEnd()) {
        s.skipSpaces();
        if (s.startsWith("<!ENTITY")) {
            try parseEntityDecl(s, events);
        } else if (s.startsWith("<!--")) {
            try parseComment(s, events);
        } else if (s.startsWith("<?")) {
            try parsePi(s, events);
        } else if (s.startsWith("]")) {
            // DTD ends with ']' S? '>', therefore we have to skip possible spaces.
            s.advance(1);
            s.skipSpaces();
            if (s.currByte()) |c| {
                if (c == '>') {
                    s.advance(1);
                    break;
                }
                s.diag.text = "'>'";
                s.diag.actual = c;
                return xml.fail(s.diag, error.invalid_char2, s.genTextPos());
            } else |_| {
                return xml.fail(s.diag, error.unexpected_end_of_stream, .{ .row = 1, .col = 1 });
            }
        } else if (s.startsWith("<!ELEMENT") or s.startsWith("<!ATTLIST") or s.startsWith("<!NOTATION")) {
            consumeDecl(s) catch {
                return xml.fail(s.diag, error.unknown_token, s.genTextPosFrom(start));
            };
        } else {
            return xml.fail(s.diag, error.unknown_token, s.genTextPos());
        }
    }
}

// doctypedecl ::= '<!DOCTYPE' S Name (S ExternalID)? S? ('[' intSubset ']' S?)? '>'
fn parseDoctypeStart(s: *Stream) Error!void {
    s.advance(9);

    try s.consumeSpaces();
    try s.skipName();
    s.skipSpaces();

    _ = try parseExternalId(s);
    s.skipSpaces();

    const c = try s.currByte();
    if (c != '[' and c != '>') {
        s.diag.text = "'[' or '>'";
        s.diag.actual = c;
        return xml.fail(s.diag, error.invalid_char2, s.genTextPos());
    }
}

// ExternalID ::= 'SYSTEM' S SystemLiteral | 'PUBLIC' S PubidLiteral S SystemLiteral
fn parseExternalId(s: *Stream) Error!?ExternalId {
    if (s.startsWith("SYSTEM") or s.startsWith("PUBLIC")) {
        const start = s.pos;
        s.advance(6);
        const id = s.sliceBack(start);

        try s.consumeSpaces();
        const quote = try s.consumeQuote();
        const first = s.consumeBytesNot(quote);
        try s.consumeByte(quote);

        if (std.mem.eql(u8, id, "SYSTEM")) {
            return .{ .pub_id = null, .uri = first };
        } else {
            try s.consumeSpaces();
            const quote2 = try s.consumeQuote();
            const second = s.consumeBytesNot(quote2);
            try s.consumeByte(quote2);

            return .{ .pub_id = first, .uri = second };
        }
    }
    return null;
}

// EntityDecl  ::= GEDecl | PEDecl
// GEDecl      ::= '<!ENTITY' S Name S EntityDef S? '>'
// PEDecl      ::= '<!ENTITY' S '%' S Name S PEDef S? '>'
fn parseEntityDecl(s: *Stream, events: anytype) Error!void {
    s.advance(8);
    try s.consumeSpaces();

    var is_ge = true;
    if (s.tryConsumeByte('%')) {
        try s.consumeSpaces();
        is_ge = false;
    }

    const name = try s.consumeName();
    try s.consumeSpaces();
    if (try parseEntityDef(s, events, is_ge)) |definition| {
        // Parameter entities have their own namespace and can only be
        // referenced in the DTD, so they must not resolve `&name;` references.
        if (is_ge) {
            try events.token(.{ .entity_declaration = .{ .name = name, .definition = definition } });
        }
    }
    s.skipSpaces();
    try s.consumeByte('>');
}

// EntityDef   ::= EntityValue | (ExternalID NDataDecl?)
// PEDef       ::= EntityValue | ExternalID
// EntityValue ::= '"' ([^%&"] | PEReference | Reference)* '"' |  "'" ([^%&']
//                             | PEReference | Reference)* "'"
// ExternalID  ::= 'SYSTEM' S SystemLiteral | 'PUBLIC' S PubidLiteral S SystemLiteral
// NDataDecl   ::= S 'NDATA' S Name
fn parseEntityDef(s: *Stream, events: anytype, is_ge: bool) Error!?StrSpan {
    const c = try s.currByte();
    switch (c) {
        '"', '\'' => {
            const quote = try s.consumeQuote();
            const start = s.pos;
            s.skipBytesNot(quote);
            const value = s.sliceBackSpan(start);
            try s.consumeByte(quote);
            return value;
        },
        'S', 'P' => {
            if (try parseExternalId(s)) |ext| {
                if (is_ge) {
                    s.skipSpaces();
                    if (s.startsWith("NDATA")) {
                        s.advance(5);
                        try s.consumeSpaces();
                        try s.skipName();
                        // TODO: NDataDecl is not supported
                    }
                }

                const value: ?[]const u8 = switch (events.resolveEntity(ext.pub_id, ext.uri)) {
                    .ok => |v| v,
                    .err => |msg| {
                        s.diag.text = msg;
                        return xml.fail(s.diag, error.entity_resolver, s.genTextPos());
                    },
                };

                if (value) |v| {
                    var stream = Stream.init(v, s.diag);
                    try parseDeclaration(&stream);
                    return StrSpan.from(v[stream.pos..]);
                } else {
                    return null;
                }
            } else {
                return xml.fail(s.diag, error.invalid_external_id, s.genTextPos());
            }
        },
        else => {
            s.diag.text = "a quote, SYSTEM or PUBLIC";
            s.diag.actual = c;
            return xml.fail(s.diag, error.invalid_char2, s.genTextPos());
        },
    }
}

fn consumeDecl(s: *Stream) Error!void {
    s.skipBytesNot('>');
    try s.consumeByte('>');
}

// EmptyElemTag ::= '<' Name (S Attribute)* S? '/>'
// STag         ::= '<' Name (S Attribute)* S? '>'
//
// Returns `true` for a start tag, i.e. when the element's content still has to be parsed.
fn parseStartTag(s: *Stream, events: anytype) Error!bool {
    const start = s.pos;
    s.advance(1); // <
    const qn = try s.consumeQname();
    try events.token(.{ .element_start = .{ .prefix = qn.prefix, .local = qn.local, .start = start } });

    var open = false;
    while (!s.atEnd()) {
        const has_space = s.startsWithSpace();
        s.skipSpaces();
        const attr_start = s.pos;
        const c = try s.currByte();
        switch (c) {
            '/' => {
                s.advance(1);
                try s.consumeByte('>');
                const range = s.rangeFrom(attr_start);
                try events.token(.{ .element_end = .{ .end = .empty, .range = range } });
                break;
            },
            '>' => {
                s.advance(1);
                const range = s.rangeFrom(attr_start);
                try events.token(.{ .element_end = .{ .end = .open, .range = range } });
                open = true;
                break;
            },
            else => {
                // An attribute must be preceded with a whitespace.
                if (!has_space) {
                    // Will always trigger an error. Which is what we want.
                    try s.consumeSpaces();
                }

                const aqn = try s.consumeQname();
                const qname_end = s.pos;
                const qname_len: u32 = std.math.cast(u32, qname_end - attr_start) orelse std.math.maxInt(u32);
                try s.consumeEq();
                const eq_len: u32 = std.math.cast(u32, s.pos - qname_end) orelse std.math.maxInt(u32);
                const quote = try s.consumeQuote();
                // The attribute value must not contain the < character.
                const value_start = s.pos;
                try s.advanceUntil2(quote, '<');
                const value = s.sliceBackSpan(value_start);
                try isXmlStr(value.text, value_start, s);
                try s.consumeByte(quote);
                const end = s.pos;
                try events.token(.{ .attribute = .{
                    .range = .{ .start = attr_start, .end = end },
                    .qname_len = qname_len,
                    .eq_len = eq_len,
                    .prefix = aqn.prefix,
                    .local = aqn.local,
                    .value = value,
                } });
            },
        }
    }

    return open;
}

// Attribute ::= Name Eq AttValue
fn parseAttribute(s: *Stream) Error!struct { prefix: []const u8, local: []const u8, value: StrSpan } {
    const qn = try s.consumeQname();
    try s.consumeEq();
    const quote = try s.consumeQuote();
    // The attribute value must not contain the < character.
    const value_start = s.pos;
    try s.skipCharsUntilAny(quote, '<');
    const value = s.sliceBackSpan(value_start);
    try s.consumeByte(quote);
    return .{ .prefix = qn.prefix, .local = qn.local, .value = value };
}

// content ::= CharData? ((element | Reference | CDSect | PI | Comment) CharData?)*
// element ::= EmptyElemTag | STag content ETag
//
// Nested elements are parsed iteratively, tracking the depth explicitly
// instead of recursing, so deeply nested documents cannot overflow the stack.
// An end tag at depth 0 closes the caller's element and ends this call.
pub fn parseContent(s: *Stream, events: anytype) Error!void {
    var depth: u32 = 0;

    while (!s.atEnd()) {
        const c = s.currByte() catch return xml.fail(s.diag, error.unknown_token, s.genTextPos());
        if (c == '<') {
            const next = s.nextByte() catch return xml.fail(s.diag, error.unknown_token, s.genTextPos());
            switch (next) {
                '!' => {
                    if (s.startsWith("<!--")) {
                        try parseComment(s, events);
                    } else if (s.startsWith("<![CDATA[")) {
                        try parseCdata(s, events);
                    } else {
                        return xml.fail(s.diag, error.unknown_token, s.genTextPos());
                    }
                },
                '?' => try parsePi(s, events),
                '/' => {
                    try parseCloseElement(s, events);
                    if (depth == 0) break;
                    depth -= 1;
                },
                else => {
                    if (try parseStartTag(s, events)) {
                        depth = std.math.add(u32, depth, 1) catch {
                            return xml.fail(s.diag, error.nodes_limit_reached, .{ .row = 1, .col = 1 });
                        };
                    }
                },
            }
        } else {
            try parseText(s, events);
        }
    }
}

// CDSect  ::= CDStart CData CDEnd
// CDStart ::= '<![CDATA['
// CData   ::= (Char* - (Char* ']]>' Char*))
// CDEnd   ::= ']]>'
fn parseCdata(s: *Stream, events: anytype) Error!void {
    const start = s.pos;
    s.advance(9); // <![CDATA[
    const text = try s.consumeCharsUntilSeq("]]>");
    try s.skipString("]]>");
    const range = s.rangeFrom(start);
    try events.token(.{ .cdata = .{ .text = text, .range = range } });
}

// '</' Name S? '>'
fn parseCloseElement(s: *Stream, events: anytype) Error!void {
    const start = s.pos;
    s.advance(2); // </

    const qn = try s.consumeQname();
    s.skipSpaces();
    try s.consumeByte('>');

    const range = s.rangeFrom(start);
    try events.token(.{ .element_end = .{
        .end = .{ .close = .{ .prefix = qn.prefix, .local = qn.local } },
        .range = range,
    } });
}

fn parseText(s: *Stream, events: anytype) Error!void {
    const start = s.pos;
    const text = try s.consumeCharsUntilAny('<', '<');

    // According to the spec, `]]>` must not appear inside a Text node.
    // https://www.w3.org/TR/xml/#syntax
    //
    // Search for `>` first, since it's a bit faster than looking for `]]>`.
    if (std.mem.indexOfScalar(u8, text, '>') != null and std.mem.indexOf(u8, text, "]]>") != null) {
        return xml.fail(s.diag, error.invalid_character_data, s.genTextPos());
    }

    const range = s.rangeFrom(start);
    try events.token(.{ .text = .{ .text = text, .range = range } });
}

/// A cursor over the input text.
pub const Stream = struct {
    pos: usize,
    end: usize,
    /// The whole input text. Positions refer to it.
    text: []const u8,
    /// Where errors are recorded.
    diag: *Diagnostic,

    pub fn init(text: []const u8, diag: *Diagnostic) Stream {
        return .{ .pos = 0, .end = text.len, .text = text, .diag = diag };
    }

    pub fn fromSubstr(text: []const u8, fragment: Range, diag: *Diagnostic) Stream {
        return .{ .pos = fragment.start, .end = fragment.end, .text = text, .diag = diag };
    }

    pub fn atEnd(self: *const Stream) bool {
        return self.pos >= self.end;
    }

    pub fn currByte(self: *const Stream) Error!u8 {
        if (self.atEnd()) {
            self.diag.* = .{ .err = error.unexpected_end_of_stream };
            return error.unexpected_end_of_stream;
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

    pub fn nextByte(self: *const Stream) Error!u8 {
        if (self.pos + 1 >= self.end) {
            self.diag.* = .{ .err = error.unexpected_end_of_stream };
            return error.unexpected_end_of_stream;
        }
        return self.text[self.pos + 1];
    }

    pub fn asBytes(self: *const Stream) []const u8 {
        return self.text[self.pos..self.end];
    }

    pub fn advance(self: *Stream, n: usize) void {
        self.pos += n;
    }

    pub fn startsWith(self: *const Stream, text: []const u8) bool {
        return std.mem.startsWith(u8, self.text[self.pos..self.end], text);
    }

    pub fn consumeByte(self: *Stream, c: u8) Error!void {
        const curr = try self.currByte();
        if (curr != c) {
            self.diag.expected = c;
            self.diag.actual = curr;
            return xml.fail(self.diag, error.invalid_char, self.genTextPos());
        }

        self.advance(1);
    }

    // Unlike `consumeByte()` will not return any errors.
    pub fn tryConsumeByte(self: *Stream, c: u8) bool {
        const b = self.currByteOpt() orelse return false;
        if (b == c) {
            self.advance(1);
            return true;
        }
        return false;
    }

    pub fn skipString(self: *Stream, text: []const u8) Error!void {
        if (!self.startsWith(text)) {
            self.diag.text = text;
            return xml.fail(self.diag, error.invalid_string, self.genTextPos());
        }

        self.advance(text.len);
    }

    pub fn consumeBytesNot(self: *Stream, q: u8) []const u8 {
        const start = self.pos;
        self.skipBytesNot(q);
        return self.sliceBack(start);
    }

    /// `consume_bytes(|c| pred(c))` in Rust.
    pub fn consumeBytesIf(self: *Stream, comptime pred: fn (u8) bool) []const u8 {
        const start = self.pos;
        while (!self.atEnd() and pred(self.currByteUnchecked())) {
            self.advance(1);
        }
        return self.sliceBack(start);
    }

    /// `skip_bytes(|c| c != q)`.
    pub fn skipBytesNot(self: *Stream, q: u8) void {
        while (!self.atEnd() and self.currByteUnchecked() != q) {
            self.advance(1);
        }
    }

    /// `consume_chars(|s, c| !(c == first && s.starts_with(seq)))` for the
    /// comment, PI and CDATA terminators: stops in front of `seq`.
    pub fn consumeCharsUntilSeq(self: *Stream, seq: []const u8) Error![]const u8 {
        const start = self.pos;
        while (!self.atEnd()) {
            const d = decodeAt(self.text, self.pos);
            if (!isXmlChar(d.c)) {
                self.diag.char = d.c;
                return xml.fail(self.diag, error.non_xml_char, self.genTextPos());
            }
            if (std.mem.startsWith(u8, self.text[self.pos..self.end], seq)) break;
            self.advance(d.len);
        }
        return self.sliceBack(start);
    }

    /// `consume_chars(|_, c| c != a && c != b)`: stops at either character.
    pub fn consumeCharsUntilAny(self: *Stream, a: u8, b: u8) Error![]const u8 {
        const start = self.pos;
        try self.skipCharsUntilAny(a, b);
        return self.sliceBack(start);
    }

    /// `skip_chars(|_, c| c != a && c != b)`.
    pub fn skipCharsUntilAny(self: *Stream, a: u8, b: u8) Error!void {
        while (!self.atEnd()) {
            const d = decodeAt(self.text, self.pos);
            if (!isXmlChar(d.c)) {
                self.diag.char = d.c;
                return xml.fail(self.diag, error.non_xml_char, self.genTextPos());
            }
            if (d.c == a or d.c == b) break;
            self.advance(d.len);
        }
    }

    pub fn advanceUntil2(self: *Stream, needle1: u8, needle2: u8) Error!void {
        const needles = [2]u8{ needle1, needle2 };
        if (std.mem.indexOfAny(u8, self.asBytes(), &needles)) |rel| {
            self.advance(rel);
            return;
        }
        self.diag.* = .{ .err = error.unexpected_end_of_stream };
        return error.unexpected_end_of_stream;
    }

    pub fn sliceBack(self: *const Stream, pos: usize) []const u8 {
        return self.text[pos..self.pos];
    }

    pub fn sliceBackSpan(self: *const Stream, pos: usize) StrSpan {
        return .{ .text = self.text[pos..self.pos], .start = pos };
    }

    pub fn rangeFrom(self: *const Stream, start: usize) Range {
        return .{ .start = start, .end = self.pos };
    }

    pub fn skipSpaces(self: *Stream) void {
        while (self.startsWithSpace()) {
            self.advance(1);
        }
    }

    pub fn startsWithSpace(self: *const Stream) bool {
        return !self.atEnd() and isXmlSpaceByte(self.currByteUnchecked());
    }

    // Like `skipSpaces()`, but checks that first char is actually a space.
    pub fn consumeSpaces(self: *Stream) Error!void {
        if (self.atEnd()) {
            self.diag.* = .{ .err = error.unexpected_end_of_stream };
            return error.unexpected_end_of_stream;
        }

        if (!self.startsWithSpace()) {
            self.diag.text = "a whitespace";
            self.diag.actual = self.currByteUnchecked();
            return xml.fail(self.diag, error.invalid_char2, self.genTextPos());
        }

        self.skipSpaces();
    }

    /// Consumes according to: https://www.w3.org/TR/xml/#NT-Reference
    pub fn consumeReference(self: *Stream) ?Reference {
        if (!self.tryConsumeByte('&')) return null;

        const reference: Reference = if (self.tryConsumeByte('#')) blk: {
            var value: []const u8 = undefined;
            var radix: u8 = undefined;
            if (self.tryConsumeByte('x')) {
                value = self.consumeBytesIf(std.ascii.isHex);
                radix = 16;
            } else {
                value = self.consumeBytesIf(std.ascii.isDigit);
                radix = 10;
            }

            const n = std.fmt.parseInt(u32, value, radix) catch return null;

            // Surrogates and values above U+10FFFF are not characters,
            // so they are not legal in a character reference either.
            const c = charFromU32(n) orelse return null;
            if (!isXmlChar(c)) return null;

            break :blk .{ .char = c };
        } else blk: {
            const name = self.consumeName() catch return null;
            if (std.mem.eql(u8, name, "quot")) break :blk .{ .char = '"' };
            if (std.mem.eql(u8, name, "amp")) break :blk .{ .char = '&' };
            if (std.mem.eql(u8, name, "apos")) break :blk .{ .char = '\'' };
            if (std.mem.eql(u8, name, "lt")) break :blk .{ .char = '<' };
            if (std.mem.eql(u8, name, "gt")) break :blk .{ .char = '>' };
            break :blk .{ .entity = name };
        };

        self.consumeByte(';') catch return null;

        return reference;
    }

    /// Consumes according to: https://www.w3.org/TR/xml/#NT-Name
    pub fn consumeName(self: *Stream) Error![]const u8 {
        const start = self.pos;
        try self.skipName();

        const name = self.sliceBack(start);
        if (name.len == 0) {
            return xml.fail(self.diag, error.invalid_name, self.genTextPosFrom(start));
        }

        return name;
    }

    /// The same as `consumeName()`, but does not return a consumed name.
    pub fn skipName(self: *Stream) Error!void {
        const start = self.pos;
        if (!self.atEnd()) {
            const d = decodeAt(self.text, self.pos);
            if (isXmlNameStart(d.c)) {
                self.advance(d.len);
            } else {
                return xml.fail(self.diag, error.invalid_name, self.genTextPosFrom(start));
            }
        }

        while (!self.atEnd()) {
            const d = decodeAt(self.text, self.pos);
            if (isXmlName(d.c)) {
                self.advance(d.len);
            } else {
                break;
            }
        }
    }

    /// Consumes a qualified XML name and returns it.
    ///
    /// Consumes according to: https://www.w3.org/TR/xml-names/#ns-qualnames
    pub fn consumeQname(self: *Stream) Error!struct { prefix: []const u8, local: []const u8 } {
        const start = self.pos;

        var splitter: ?usize = null;

        while (!self.atEnd()) {
            // Check for ASCII first for performance reasons.
            const b = self.currByteUnchecked();
            if (b < 128) {
                if (b == ':') {
                    if (splitter == null) {
                        splitter = self.pos;
                        self.advance(1);
                    } else {
                        // Multiple `:` is an error.
                        return xml.fail(self.diag, error.invalid_name, self.genTextPosFrom(start));
                    }
                } else if (isXmlNameByte(b)) {
                    self.advance(1);
                } else {
                    break;
                }
            } else {
                // Fallback to Unicode code point.
                const d = decodeAt(self.text, self.pos);
                if (isXmlName(d.c)) {
                    self.advance(d.len);
                } else {
                    break;
                }
            }
        }

        var prefix: []const u8 = undefined;
        var local: []const u8 = undefined;
        if (splitter) |sp| {
            prefix = self.text[start..sp];
            local = self.sliceBack(sp + 1);
        } else {
            local = self.sliceBack(start);
            // Slice an empty prefix. This way we can preserve attribute start position.
            prefix = self.text[start..start];
        }

        // Prefix must be empty or start with a `NameStartChar`.
        if (prefix.len != 0 and !isXmlNameStartStr(prefix)) {
            return xml.fail(self.diag, error.invalid_name, self.genTextPosFrom(start));
        }

        // Local name must start with a `NameStartChar`.
        if (!isXmlNameStartStr(local)) {
            return xml.fail(self.diag, error.invalid_name, self.genTextPosFrom(start));
        }

        return .{ .prefix = prefix, .local = local };
    }

    pub fn consumeEq(self: *Stream) Error!void {
        self.skipSpaces();
        try self.consumeByte('=');
        self.skipSpaces();
    }

    pub fn consumeQuote(self: *Stream) Error!u8 {
        const c = try self.currByte();
        if (c == '\'' or c == '"') {
            self.advance(1);
            return c;
        }
        self.diag.text = "a quote";
        self.diag.actual = c;
        return xml.fail(self.diag, error.invalid_char2, self.genTextPos());
    }

    /// Calculates a current absolute position.
    ///
    /// This operation is very expensive. Use only for errors.
    pub fn genTextPos(self: *const Stream) TextPos {
        return genTextPosAt(self.text, self.pos);
    }

    /// Calculates an absolute position at `pos`.
    ///
    /// This operation is very expensive. Use only for errors.
    pub fn genTextPosFrom(self: *const Stream, pos: usize) TextPos {
        return genTextPosAt(self.text, @min(pos, self.text.len));
    }
};

/// Row and column of byte `end` in `text`. Columns count code points.
pub fn genTextPosAt(text: []const u8, end: usize) TextPos {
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

/// `is_xml_name_start` for a whole name: the first code point decides.
fn isXmlNameStartStr(name: []const u8) bool {
    if (name.len == 0) return false;
    const b = name[0];
    if (b < 128) return isXmlNameStartByte(b);
    return isXmlNameStart(decodeAt(name, 0).c);
}

test "name and char classes" {
    try std.testing.expect(isXmlNameStartByte('a'));
    try std.testing.expect(!isXmlNameStartByte('1'));
    try std.testing.expect(isXmlNameByte('1'));
    try std.testing.expect(isXmlChar('\t'));
    try std.testing.expect(!isXmlChar(0x01));
    try std.testing.expect(!isXmlChar(0xFFFE));
    try std.testing.expect(isXmlNameStart(0x00C0));
    try std.testing.expect(!isXmlNameStart(0x00B7));
    try std.testing.expect(isXmlName(0x00B7));
}

test {
    _ = @import("tokenizer_tests.zig");
}

test "text positions count rows and code points" {
    const pos = genTextPosAt("ab\n\u{00e9}c", 5);
    try std.testing.expectEqual(@as(u32, 2), pos.row);
    try std.testing.expectEqual(@as(u32, 2), pos.col);
}
