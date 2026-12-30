//! Port of roxmltree/src/tokenizer_tests.rs. Each Rust `test!` is a Zig
//! test that lists the tokens it expects. The text positions and the error
//! messages are checked too, as the Rust tests do.

const std = @import("std");
const xml = @import("../xml.zig");
const tok = @import("tokenizer.zig");

const Range = xml.Range;

fn r(start: usize, end: usize) Range {
    return .{ .start = start, .end = end };
}

/// The tokens the tests expect (the Rust `Token` of the test module).
const Want = union(enum) {
    pi: struct { []const u8, ?[]const u8, Range },
    comment: struct { []const u8, Range },
    entity_decl: struct { []const u8, []const u8 },
    element_start: struct { []const u8, []const u8, usize },
    attribute: struct { []const u8, []const u8, []const u8 },
    element_end_open: Range,
    element_end_close: struct { []const u8, []const u8, Range },
    element_end_empty: Range,
    text: struct { []const u8, Range },
    cdata: struct { []const u8, Range },
    err: []const u8,
};

const Collector = struct {
    arena: std.mem.Allocator,
    got: std.ArrayList(Want) = .empty,

    pub fn token(self: *Collector, t: tok.Token) xml.Error!void {
        const w: Want = switch (t) {
            .processing_instruction => |p| .{ .pi = .{ p.target, p.value, p.range } },
            .comment => |c| .{ .comment = .{ c.text, c.range } },
            .entity_declaration => |e| .{ .entity_decl = .{ e.name, e.definition.asStr() } },
            .element_start => |e| .{ .element_start = .{ e.prefix, e.local, e.start } },
            .attribute => |a| .{ .attribute = .{ a.prefix, a.local, a.value.asStr() } },
            .element_end => |e| switch (e.end) {
                .open => .{ .element_end_open = e.range },
                .close => |c| .{ .element_end_close = .{ c.prefix, c.local, e.range } },
                .empty => .{ .element_end_empty = e.range },
            },
            .text => |x| .{ .text = .{ x.text, x.range } },
            .cdata => |x| .{ .cdata = .{ x.text, x.range } },
        };
        try self.got.append(self.arena, w);
    }

    pub fn resolveEntity(self: *Collector, pub_id: ?[]const u8, uri: []const u8) xml.ResolveResult {
        _ = self;
        _ = pub_id;
        _ = uri;
        return .{ .ok = null };
    }
};

/// Runs the tokenizer like `collect_tokens`: on error, the message is the last token.
fn collectTokens(arena: std.mem.Allocator, text: []const u8) !std.ArrayList(Want) {
    var c: Collector = .{ .arena = arena };
    var diag: xml.Diagnostic = .{};
    tok.parse(text, true, &c, &diag) catch {
        const msg = try std.fmt.allocPrint(arena, "{f}", .{diag});
        try c.got.append(arena, .{ .err = msg });
    };
    return c.got;
}

fn expectTokens(text: []const u8, want: []const Want) !void {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const got = try collectTokens(arena_state.allocator(), text);
    try std.testing.expectEqual(want.len, got.items.len);
    for (want, got.items) |w, g| {
        try std.testing.expectEqualDeep(w, g);
    }
}

test "text pos 1" {
    var diag: xml.Diagnostic = .{};
    var s = tok.Stream.init("text", &diag);
    s.advance(2);
    try std.testing.expectEqual(xml.TextPos.init(1, 3), s.genTextPos());
}

test "text pos 2" {
    var diag: xml.Diagnostic = .{};
    var s = tok.Stream.init("text\ntext", &diag);
    s.advance(6);
    try std.testing.expectEqual(xml.TextPos.init(2, 2), s.genTextPos());
}

test "text pos 3" {
    var diag: xml.Diagnostic = .{};
    var s = tok.Stream.init("текст\nтекст", &diag);
    s.advance(15);
    try std.testing.expectEqual(xml.TextPos.init(2, 3), s.genTextPos());
}

// CDATA

test "cdata 01" {
    try expectTokens("<p><![CDATA[content]]></p>", &.{
        .{ .element_start = .{ "", "p", 0 } },
        .{ .element_end_open = r(2, 3) },
        .{ .cdata = .{ "content", r(3, 22) } },
        .{ .element_end_close = .{ "", "p", r(22, 26) } },
    });
}

test "cdata 02" {
    try expectTokens("<p><![CDATA[&amping]]></p>", &.{
        .{ .element_start = .{ "", "p", 0 } },
        .{ .element_end_open = r(2, 3) },
        .{ .cdata = .{ "&amping", r(3, 22) } },
        .{ .element_end_close = .{ "", "p", r(22, 26) } },
    });
}

test "cdata 03" {
    try expectTokens("<p><![CDATA[&amping ]]]></p>", &.{
        .{ .element_start = .{ "", "p", 0 } },
        .{ .element_end_open = r(2, 3) },
        .{ .cdata = .{ "&amping ]", r(3, 24) } },
        .{ .element_end_close = .{ "", "p", r(24, 28) } },
    });
}

test "cdata 04" {
    try expectTokens("<p><![CDATA[&amping]] ]]></p>", &.{
        .{ .element_start = .{ "", "p", 0 } },
        .{ .element_end_open = r(2, 3) },
        .{ .cdata = .{ "&amping]] ", r(3, 25) } },
        .{ .element_end_close = .{ "", "p", r(25, 29) } },
    });
}

test "cdata 05" {
    try expectTokens("<p><![CDATA[<message>text</message>]]></p>", &.{
        .{ .element_start = .{ "", "p", 0 } },
        .{ .element_end_open = r(2, 3) },
        .{ .cdata = .{ "<message>text</message>", r(3, 38) } },
        .{ .element_end_close = .{ "", "p", r(38, 42) } },
    });
}

test "cdata 06" {
    try expectTokens("<p><![CDATA[</this is malformed!</malformed</malformed & worse>]]></p>", &.{
        .{ .element_start = .{ "", "p", 0 } },
        .{ .element_end_open = r(2, 3) },
        .{ .cdata = .{ "</this is malformed!</malformed</malformed & worse>", r(3, 66) } },
        .{ .element_end_close = .{ "", "p", r(66, 70) } },
    });
}

test "cdata 07" {
    try expectTokens("<p><![CDATA[1]]><![CDATA[2]]></p>", &.{
        .{ .element_start = .{ "", "p", 0 } },
        .{ .element_end_open = r(2, 3) },
        .{ .cdata = .{ "1", r(3, 16) } },
        .{ .cdata = .{ "2", r(16, 29) } },
        .{ .element_end_close = .{ "", "p", r(29, 33) } },
    });
}

test "cdata 08" {
    try expectTokens("<p> \n <![CDATA[data]]> \t </p>", &.{
        .{ .element_start = .{ "", "p", 0 } },
        .{ .element_end_open = r(2, 3) },
        .{ .text = .{ " \n ", r(3, 6) } },
        .{ .cdata = .{ "data", r(6, 22) } },
        .{ .text = .{ " \t ", r(22, 25) } },
        .{ .element_end_close = .{ "", "p", r(25, 29) } },
    });
}

test "cdata 09" {
    try expectTokens("<p><![CDATA[bracket ]after]]></p>", &.{
        .{ .element_start = .{ "", "p", 0 } },
        .{ .element_end_open = r(2, 3) },
        .{ .cdata = .{ "bracket ]after", r(3, 29) } },
        .{ .element_end_close = .{ "", "p", r(29, 33) } },
    });
}

test "cdata err 01" {
    try expectTokens("<p><![CDATA[\x01]]></p>", &.{
        .{ .element_start = .{ "", "p", 0 } },
        .{ .element_end_open = r(2, 3) },
        .{ .err = "a non-XML character '\\u{1}' found at 1:13" },
    });
}

// Comments

test "comment 01" {
    try expectTokens("<!--comment-->", &.{.{ .comment = .{ "comment", r(0, 14) } }});
}
test "comment 02" {
    try expectTokens("<!--<head>-->", &.{.{ .comment = .{ "<head>", r(0, 13) } }});
}
test "comment 03" {
    try expectTokens("<!--<!-x-->", &.{.{ .comment = .{ "<!-x", r(0, 11) } }});
}
test "comment 04" {
    try expectTokens("<!--<!x-->", &.{.{ .comment = .{ "<!x", r(0, 10) } }});
}
test "comment 05" {
    try expectTokens("<!--<<!x-->", &.{.{ .comment = .{ "<<!x", r(0, 11) } }});
}
test "comment 06" {
    try expectTokens("<!--<<!-x-->", &.{.{ .comment = .{ "<<!-x", r(0, 12) } }});
}
test "comment 07" {
    try expectTokens("<!--<x-->", &.{.{ .comment = .{ "<x", r(0, 9) } }});
}
test "comment 08" {
    try expectTokens("<!--<>-->", &.{.{ .comment = .{ "<>", r(0, 9) } }});
}
test "comment 09" {
    try expectTokens("<!--<-->", &.{.{ .comment = .{ "<", r(0, 8) } }});
}
test "comment 10" {
    try expectTokens("<!--<!-->", &.{.{ .comment = .{ "<!", r(0, 9) } }});
}
test "comment 11" {
    try expectTokens("<!---->", &.{.{ .comment = .{ "", r(0, 7) } }});
}

test "comment errors" {
    const texts = [_][]const u8{
        "<!----!>",      "<!----!",        "<!----",          "<!--->",       "<!----->",
        "<!-->",         "<!--",           "<!--x",           "<!--<",        "<!--<!",
        "<!--<!-",       "<!--<!--",       "<!--<!--!",       "<!--<!--!>",   "<!--<!---",
        "<!--<!--x",     "<!--<!--x-",     "<!--<!--x--",     "<!--<!--x-->", "<!--<!-x",
        "<!--<!-x-",     "<!--<!-x--",     "<!--<!x",         "<!--<!x-",     "<!--<!x--",
        "<!--<<!--x-->", "<!--<!<!--x-->", "<!--<!-<!--x-->", "<!----!->",    "<!----!x>",
        "<!-----x>",     "<!----->",       "<!------>",       "<!-- --->",    "<!--a--->",
    };
    for (texts) |text| {
        var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena_state.deinit();
        var c: Collector = .{ .arena = arena_state.allocator() };
        var diag: xml.Diagnostic = .{};
        if (tok.parse(text, true, &c, &diag)) |_| {
            return error.TestUnexpectedResult;
        } else |_| {}
    }
}

// DTD

test "dtd 01" {
    try expectTokens("<!DOCTYPE greeting SYSTEM \"hello.dtd\">", &.{});
}

test "dtd 02" {
    try expectTokens("<!DOCTYPE greeting PUBLIC \"hello.dtd\" \"goodbye.dtd\">", &.{});
}

test "dtd 03" {
    try expectTokens("<!DOCTYPE greeting SYSTEM 'hello.dtd'>", &.{});
}

test "dtd 04" {
    try expectTokens("<!DOCTYPE greeting>", &.{});
}

test "dtd 05" {
    try expectTokens("<!DOCTYPE greeting []>", &.{});
}

test "dtd 06" {
    try expectTokens("<!DOCTYPE greeting><a/>", &.{
        .{ .element_start = .{ "", "a", 19 } },
        .{ .element_end_empty = r(21, 23) },
    });
}

test "dtd 07" {
    try expectTokens("<!DOCTYPE greeting [] >", &.{});
}

test "dtd 08" {
    try expectTokens("<!DOCTYPE greeting [ ] >", &.{});
}

test "dtd entity 01" {
    try expectTokens("<!DOCTYPE svg [\n    <!ENTITY ns_extend \"http://ns.adobe.com/Extensibility/1.0/\">\n]>", &.{
        .{ .entity_decl = .{ "ns_extend", "http://ns.adobe.com/Extensibility/1.0/" } },
    });
}

test "dtd entity 02" {
    try expectTokens("<!DOCTYPE svg [\n    <!ENTITY Pub-Status \"This is a pre-release of the\nspecification.\">\n]>", &.{
        .{ .entity_decl = .{ "Pub-Status", "This is a pre-release of the\nspecification." } },
    });
}

test "dtd entity 03" {
    try expectTokens("<!DOCTYPE svg [\n    <!ENTITY open-hatch SYSTEM \"http://www.textuality.com/boilerplate/OpenHatch.xml\">\n]>", &.{});
}

test "dtd entity 04" {
    try expectTokens("<!DOCTYPE svg [\n    <!ENTITY open-hatch\n             PUBLIC \"-//Textuality//TEXT Standard open-hatch boilerplate//EN\"\n             \"http://www.textuality.com/boilerplate/OpenHatch.xml\">\n]>", &.{});
}

// TODO in the Rust test: NDATA is ignored.
test "dtd entity 05" {
    try expectTokens("<!DOCTYPE svg [\n    <!ENTITY hatch-pic SYSTEM \"../grafix/OpenHatch.gif\" NDATA gif >\n]>", &.{});
}

test "dtd entity 06" {
    try expectTokens("<!DOCTYPE svg [\n    <!ELEMENT sgml ANY>\n    <!ENTITY ns_extend \"http://ns.adobe.com/Extensibility/1.0/\">\n    <!NOTATION example1SVG-rdf SYSTEM \"example1.svg.rdf\">\n    <!ATTLIST img data ENTITY #IMPLIED>\n]>", &.{
        .{ .entity_decl = .{ "ns_extend", "http://ns.adobe.com/Extensibility/1.0/" } },
    });
}

// Unsupported declarations are skipped one by one. This used to recurse once per
// declaration, so 500 of them checks that the loop does not overflow the stack.
test "dtd entity 07" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var text: std.ArrayList(u8) = .empty;
    try text.appendSlice(arena_state.allocator(), "<!DOCTYPE svg [\n");
    for (0..500) |_| {
        try text.appendSlice(arena_state.allocator(), "<!ELEMENT sgml ANY>\n");
    }
    try text.appendSlice(arena_state.allocator(), "]>\n");

    var c: Collector = .{ .arena = arena_state.allocator() };
    var diag: xml.Diagnostic = .{};
    try tok.parse(text.items, true, &c, &diag);
}

test "dtd err 01" {
    try expectTokens("<!DOCTYPEEG[<!ENTITY%ETT\nSSSSSSSS<D_IDYT;->\n<", &.{
        .{ .err = "expected a whitespace not 'E' at 1:10" },
    });
}

test "dtd err 02" {
    try expectTokens("<!DOCTYPE s [<!ENTITY % name S YSTEM", &.{
        .{ .err = "invalid ExternalID at 1:30" },
    });
}

test "dtd err 03" {
    try expectTokens("<!DOCTYPE s [<!ENTITY % name B", &.{
        .{ .err = "expected a quote, SYSTEM or PUBLIC not 'B' at 1:30" },
    });
}

test "dtd err 04" {
    try expectTokens("<!DOCTYPE s []", &.{
        .{ .err = "unexpected end of stream" },
    });
}

test "dtd err 05" {
    try expectTokens("<!DOCTYPE s [] !", &.{
        .{ .err = "expected '>' not '!' at 1:16" },
    });
}

// Document

test "document 01" {
    try expectTokens("", &.{});
}

test "document 02" {
    try expectTokens("    ", &.{});
}

test "document 03" {
    try expectTokens(" \n\t\r ", &.{});
}

// BOM
test "document 05" {
    try expectTokens("\xEF\xBB\xBF<a/>", &.{
        .{ .element_start = .{ "", "a", 3 } },
        .{ .element_end_empty = r(5, 7) },
    });
}

test "document 06" {
    try expectTokens("\xEF\xBB\xBF<?xml version='1.0'?>", &.{});
}

test "document 07" {
    try expectTokens("<?xml version='1.0' encoding='utf-8'?>\n<!-- comment -->\n" ++
        "<!DOCTYPE svg PUBLIC '-//W3C//DTD SVG 1.1//EN' 'http://www.w3.org/Graphics/SVG/1.1/DTD/svg11.dtd'>", &.{
        .{ .comment = .{ " comment ", r(39, 55) } },
    });
}

test "document 08" {
    try expectTokens("<?xml-stylesheet?>\n" ++
        "<!DOCTYPE svg PUBLIC '-//W3C//DTD SVG 1.1//EN' 'http://www.w3.org/Graphics/SVG/1.1/DTD/svg11.dtd'>", &.{
        .{ .pi = .{ "xml-stylesheet", null, r(0, 18) } },
    });
}

test "document 09" {
    try expectTokens("<?xml version='1.0' encoding='utf-8'?>\n<?xml-stylesheet?>\n" ++
        "<!DOCTYPE svg PUBLIC '-//W3C//DTD SVG 1.1//EN' 'http://www.w3.org/Graphics/SVG/1.1/DTD/svg11.dtd'>", &.{
        .{ .pi = .{ "xml-stylesheet", null, r(39, 57) } },
    });
}

// TODO: better error
test "document err 01" {
    try expectTokens("<![CDATA[text]]>", &.{
        .{ .err = "invalid name token at 1:2" },
    });
}

test "document err 02" {
    try expectTokens(" &www---------\u{04E4}+----------w-----www_", &.{
        .{ .err = "unknown token at 1:2" },
    });
}

test "document err 03" {
    try expectTokens("q", &.{
        .{ .err = "unknown token at 1:1" },
    });
}

test "document err 04" {
    try expectTokens("<!>", &.{
        .{ .err = "invalid name token at 1:2" },
    });
}

// TODO: better error
test "document err 05" {
    try expectTokens("<!DOCTYPE greeting1><!DOCTYPE greeting2>", &.{
        .{ .err = "invalid name token at 1:22" },
    });
}

test "document err 06" {
    try expectTokens("&#x20;", &.{
        .{ .err = "unknown token at 1:1" },
    });
}

// Elements

test "element 01" {
    try expectTokens("<a/>", &.{
        .{ .element_start = .{ "", "a", 0 } },
        .{ .element_end_empty = r(2, 4) },
    });
}

test "element 02" {
    try expectTokens("<a></a>", &.{
        .{ .element_start = .{ "", "a", 0 } },
        .{ .element_end_open = r(2, 3) },
        .{ .element_end_close = .{ "", "a", r(3, 7) } },
    });
}

test "element 03" {
    try expectTokens("  \t  <a/>   \n ", &.{
        .{ .element_start = .{ "", "a", 5 } },
        .{ .element_end_empty = r(7, 9) },
    });
}

test "element 04" {
    try expectTokens("  \t  <b><a/></b>   \n ", &.{
        .{ .element_start = .{ "", "b", 5 } },
        .{ .element_end_open = r(7, 8) },
        .{ .element_start = .{ "", "a", 8 } },
        .{ .element_end_empty = r(10, 12) },
        .{ .element_end_close = .{ "", "b", r(12, 16) } },
    });
}

test "element 06" {
    try expectTokens("<俄语 լեզու=\"ռուսերեն\">данные</俄语>", &.{
        .{ .element_start = .{ "", "俄语", 0 } },
        .{ .attribute = .{ "", "լեզու", "ռուսերեն" } },
        .{ .element_end_open = r(37, 38) },
        .{ .text = .{ "данные", r(38, 50) } },
        .{ .element_end_close = .{ "", "俄语", r(50, 59) } },
    });
}

test "element 07" {
    try expectTokens("<svg:circle></svg:circle>", &.{
        .{ .element_start = .{ "svg", "circle", 0 } },
        .{ .element_end_open = r(11, 12) },
        .{ .element_end_close = .{ "svg", "circle", r(12, 25) } },
    });
}

test "element 08" {
    try expectTokens("<:circle/>", &.{
        .{ .element_start = .{ "", "circle", 0 } },
        .{ .element_end_empty = r(8, 10) },
    });
}

test "element err 01" {
    try expectTokens("<>", &.{.{ .err = "invalid name token at 1:2" }});
}

test "element err 02" {
    try expectTokens("</", &.{.{ .err = "invalid name token at 1:2" }});
}

test "element err 03" {
    try expectTokens("</a", &.{.{ .err = "invalid name token at 1:2" }});
}

test "element err 04" {
    try expectTokens("<a x='test' /", &.{
        .{ .element_start = .{ "", "a", 0 } },
        .{ .attribute = .{ "", "x", "test" } },
        .{ .err = "unexpected end of stream" },
    });
}

test "element err 05" {
    try expectTokens("<<", &.{.{ .err = "invalid name token at 1:2" }});
}

test "element err 06" {
    try expectTokens("< a", &.{.{ .err = "invalid name token at 1:2" }});
}

test "element err 07" {
    try expectTokens("< ", &.{.{ .err = "invalid name token at 1:2" }});
}

test "element err 08" {
    try expectTokens("<&#x9;", &.{.{ .err = "invalid name token at 1:2" }});
}

test "element err 09" {
    try expectTokens("<a></a></a>", &.{
        .{ .element_start = .{ "", "a", 0 } },
        .{ .element_end_open = r(2, 3) },
        .{ .element_end_close = .{ "", "a", r(3, 7) } },
        .{ .err = "unknown token at 1:8" },
    });
}

test "element err 10" {
    try expectTokens("<a/><a/>", &.{
        .{ .element_start = .{ "", "a", 0 } },
        .{ .element_end_empty = r(2, 4) },
        .{ .err = "unknown token at 1:5" },
    });
}

test "element err 11" {
    try expectTokens("<a></br/></a>", &.{
        .{ .element_start = .{ "", "a", 0 } },
        .{ .element_end_open = r(2, 3) },
        .{ .err = "expected '>' not '/' at 1:8" },
    });
}

test "element err 12" {
    try expectTokens("<svg:/>", &.{.{ .err = "invalid name token at 1:2" }});
}

test "element err 13" {
    try expectTokens("<root>\n</root>\n</root>", &.{
        .{ .element_start = .{ "", "root", 0 } },
        .{ .element_end_open = r(5, 6) },
        .{ .text = .{ "\n", r(6, 7) } },
        .{ .element_end_close = .{ "", "root", r(7, 14) } },
        .{ .err = "unknown token at 3:1" },
    });
}

test "element err 14" {
    try expectTokens("<-svg/>", &.{.{ .err = "invalid name token at 1:2" }});
}

test "element err 15" {
    try expectTokens("<svg:-svg/>", &.{.{ .err = "invalid name token at 1:2" }});
}

test "element err 16" {
    try expectTokens("<svg::svg/>", &.{.{ .err = "invalid name token at 1:2" }});
}

test "element err 17" {
    try expectTokens("<svg:s:vg/>", &.{.{ .err = "invalid name token at 1:2" }});
}

test "element err 18" {
    try expectTokens("<::svg/>", &.{.{ .err = "invalid name token at 1:2" }});
}

test "element err 19" {
    try expectTokens("<a><", &.{
        .{ .element_start = .{ "", "a", 0 } },
        .{ .element_end_open = r(2, 3) },
        .{ .err = "unknown token at 1:4" },
    });
}

// Attributes

test "attribute 01" {
    try expectTokens("<a ax=\"test\"/>", &.{
        .{ .element_start = .{ "", "a", 0 } },
        .{ .attribute = .{ "", "ax", "test" } },
        .{ .element_end_empty = r(12, 14) },
    });
}

test "attribute 02" {
    try expectTokens("<a ax='test'/>", &.{
        .{ .element_start = .{ "", "a", 0 } },
        .{ .attribute = .{ "", "ax", "test" } },
        .{ .element_end_empty = r(12, 14) },
    });
}

test "attribute 03" {
    try expectTokens("<a b='test1' c=\"test2\"/>", &.{
        .{ .element_start = .{ "", "a", 0 } },
        .{ .attribute = .{ "", "b", "test1" } },
        .{ .attribute = .{ "", "c", "test2" } },
        .{ .element_end_empty = r(22, 24) },
    });
}

test "attribute 04" {
    try expectTokens("<a b='\"test1\"' c=\"'test2'\"/>", &.{
        .{ .element_start = .{ "", "a", 0 } },
        .{ .attribute = .{ "", "b", "\"test1\"" } },
        .{ .attribute = .{ "", "c", "'test2'" } },
        .{ .element_end_empty = r(26, 28) },
    });
}

test "attribute 05" {
    try expectTokens("<c a=\"test1' c='test2\" b='test1\" c=\"test2'/>", &.{
        .{ .element_start = .{ "", "c", 0 } },
        .{ .attribute = .{ "", "a", "test1' c='test2" } },
        .{ .attribute = .{ "", "b", "test1\" c=\"test2" } },
        .{ .element_end_empty = r(42, 44) },
    });
}

test "attribute 06" {
    try expectTokens("<c   a   =    'test1'     />", &.{
        .{ .element_start = .{ "", "c", 0 } },
        .{ .attribute = .{ "", "a", "test1" } },
        .{ .element_end_empty = r(26, 28) },
    });
}

test "attribute 07" {
    try expectTokens("<c q:a='b'/>", &.{
        .{ .element_start = .{ "", "c", 0 } },
        .{ .attribute = .{ "q", "a", "b" } },
        .{ .element_end_empty = r(10, 12) },
    });
}

test "attribute err 01" {
    try expectTokens("<c az=test>", &.{
        .{ .element_start = .{ "", "c", 0 } },
        .{ .err = "expected a quote not 't' at 1:7" },
    });
}

test "attribute err 02" {
    try expectTokens("<c a>", &.{
        .{ .element_start = .{ "", "c", 0 } },
        .{ .err = "expected '=' not '>' at 1:5" },
    });
}

test "attribute err 03" {
    try expectTokens("<c a/>", &.{
        .{ .element_start = .{ "", "c", 0 } },
        .{ .err = "expected '=' not '/' at 1:5" },
    });
}

test "attribute err 04" {
    try expectTokens("<c a='b' q/>", &.{
        .{ .element_start = .{ "", "c", 0 } },
        .{ .attribute = .{ "", "a", "b" } },
        .{ .err = "expected '=' not '/' at 1:11" },
    });
}

test "attribute err 05" {
    try expectTokens("<c a='<'/>", &.{
        .{ .element_start = .{ "", "c", 0 } },
        .{ .err = "expected ''' not '<' at 1:7" },
    });
}

test "attribute err 06" {
    try expectTokens("<c a='\x01'/>", &.{
        .{ .element_start = .{ "", "c", 0 } },
        .{ .err = "a non-XML character '\\u{1}' found at 1:7" },
    });
}

test "attribute err 07" {
    try expectTokens("<c a='v'b='v'/>", &.{
        .{ .element_start = .{ "", "c", 0 } },
        .{ .attribute = .{ "", "a", "v" } },
        .{ .err = "expected a whitespace not 'b' at 1:9" },
    });
}

// PI

test "pi 01" {
    try expectTokens("<?xslt ma?>", &.{.{ .pi = .{ "xslt", "ma", r(0, 11) } }});
}

test "pi 02" {
    try expectTokens("<?xslt \t\n m?>", &.{.{ .pi = .{ "xslt", "m", r(0, 13) } }});
}

test "pi 03" {
    try expectTokens("<?xslt?>", &.{.{ .pi = .{ "xslt", null, r(0, 8) } }});
}

test "pi 04" {
    try expectTokens("<?xslt ?>", &.{.{ .pi = .{ "xslt", null, r(0, 9) } }});
}

test "pi 05" {
    try expectTokens("<?xml-stylesheet?>", &.{.{ .pi = .{ "xml-stylesheet", null, r(0, 18) } }});
}

test "pi err 01" {
    try expectTokens("<??xml \t\n m?>", &.{.{ .err = "invalid name token at 1:3" }});
}

// `xml` in any case is a reserved PITarget and must be rejected.
test "pi err 02" {
    try expectTokens("<?xml?>", &.{.{ .err = "invalid name token at 1:3" }});
}

test "pi err 03" {
    try expectTokens("<?XML?>", &.{.{ .err = "invalid name token at 1:3" }});
}

test "pi err 04" {
    try expectTokens("<?XmL data?>", &.{.{ .err = "invalid name token at 1:3" }});
}

// A PI target must be followed by whitespace or by `?>`.
test "pi err 05" {
    try expectTokens("<?pi\"x?>", &.{.{ .err = "expected a whitespace not '\"' at 1:5" }});
}

test "pi err 06" {
    try expectTokens("<?pi?x?>", &.{.{ .err = "expected a whitespace not '?' at 1:5" }});
}

test "pi 06" {
    try expectTokens("<?pi\tx?>", &.{.{ .pi = .{ "pi", "x", r(0, 8) } }});
}

test "declaration 01" {
    try expectTokens("<?xml version=\"1.0\"?>", &.{});
}

test "declaration 02" {
    try expectTokens("<?xml version='1.0'?>", &.{});
}

test "declaration 03" {
    try expectTokens("<?xml version='1.0' encoding=\"UTF-8\"?>", &.{});
}

test "declaration 04" {
    try expectTokens("<?xml version='1.0' encoding='UTF-8'?>", &.{});
}

test "declaration 05" {
    try expectTokens("<?xml version='1.0' encoding='utf-8'?>", &.{});
}

test "declaration 06" {
    try expectTokens("<?xml version='1.0' encoding='EUC-JP'?>", &.{});
}

test "declaration 07" {
    try expectTokens("<?xml version='1.0' encoding='UTF-8' standalone='yes'?>", &.{});
}

test "declaration 08" {
    try expectTokens("<?xml version='1.0' encoding='UTF-8' standalone='no'?>", &.{});
}

test "declaration 09" {
    try expectTokens("<?xml version='1.0' standalone='no'?>", &.{});
}

test "declaration 10" {
    try expectTokens("<?xml version='1.0' standalone='no' ?>", &.{});
}

// Declaration with an invalid order
test "declaration err 01" {
    try expectTokens("<?xml encoding='UTF-8' version='1.0'?>", &.{.{ .err = "expected 'version' at 1:7" }});
}

test "declaration err 05" {
    try expectTokens("<?xml version='1.0' yes='true'?>", &.{.{ .err = "expected '?>' at 1:21" }});
}

test "declaration err 06" {
    try expectTokens("<?xml version='1.0' encoding='UTF-8' standalone='yes' yes='true'?>", &.{
        .{ .err = "expected '?>' at 1:55" },
    });
}

test "declaration err 07" {
    try expectTokens("\n<?xml\n&jg'];", &.{.{ .err = "invalid name token at 2:3" }});
}

test "declaration err 08" {
    try expectTokens("<?xml \t\n ?m?>", &.{.{ .err = "expected 'version' at 2:2" }});
}

test "declaration err 09" {
    try expectTokens("<?xml \t\n m?>", &.{.{ .err = "expected 'version' at 2:2" }});
}

// XML declaration allowed only at the start of the document.
test "declaration err 10" {
    try expectTokens(" <?xml version='1.0'?>", &.{.{ .err = "unexpected XML declaration at 1:2" }});
}

// XML declaration allowed only at the start of the document.
test "declaration err 11" {
    try expectTokens("<!-- comment --><?xml version='1.0'?>", &.{
        .{ .comment = .{ " comment ", r(0, 16) } },
        .{ .err = "unexpected XML declaration at 1:17" },
    });
}

// Duplicate.
test "declaration err 12" {
    try expectTokens("<?xml version='1.0'?><?xml version='1.0'?>", &.{
        .{ .err = "unexpected XML declaration at 1:22" },
    });
}

test "declaration err 13" {
    try expectTokens("<?target \x01content>", &.{.{ .err = "a non-XML character '\\u{1}' found at 1:10" }});
}

test "declaration err 14" {
    try expectTokens("<?xml version='1.0'encoding='UTF-8'?>", &.{.{ .err = "expected a whitespace not 'e' at 1:20" }});
}

test "declaration err 15" {
    try expectTokens("<?xml version='1.0' encoding='UTF-8'standalone='yes'?>", &.{
        .{ .err = "expected a whitespace not 's' at 1:37" },
    });
}

test "declaration err 16" {
    try expectTokens("<?xml version='1.0'", &.{.{ .err = "unexpected end of stream" }});
}

// Text

test "text 01" {
    try expectTokens("<p>text</p>", &.{
        .{ .element_start = .{ "", "p", 0 } },
        .{ .element_end_open = r(2, 3) },
        .{ .text = .{ "text", r(3, 7) } },
        .{ .element_end_close = .{ "", "p", r(7, 11) } },
    });
}

test "text 02" {
    try expectTokens("<p> text </p>", &.{
        .{ .element_start = .{ "", "p", 0 } },
        .{ .element_end_open = r(2, 3) },
        .{ .text = .{ " text ", r(3, 9) } },
        .{ .element_end_close = .{ "", "p", r(9, 13) } },
    });
}

// 欄 is EF A4 9D. And EF can be mistreated for UTF-8 BOM.
test "text 03" {
    try expectTokens("<p>欄</p>", &.{
        .{ .element_start = .{ "", "p", 0 } },
        .{ .element_end_open = r(2, 3) },
        .{ .text = .{ "欄", r(3, 6) } },
        .{ .element_end_close = .{ "", "p", r(6, 10) } },
    });
}

test "text 04" {
    try expectTokens("<p> </p>", &.{
        .{ .element_start = .{ "", "p", 0 } },
        .{ .element_end_open = r(2, 3) },
        .{ .text = .{ " ", r(3, 4) } },
        .{ .element_end_close = .{ "", "p", r(4, 8) } },
    });
}

test "text 05" {
    try expectTokens("<p> \r\n\t </p>", &.{
        .{ .element_start = .{ "", "p", 0 } },
        .{ .element_end_open = r(2, 3) },
        .{ .text = .{ " \r\n\t ", r(3, 8) } },
        .{ .element_end_close = .{ "", "p", r(8, 12) } },
    });
}

test "text 06" {
    try expectTokens("<p>&#x20;</p>", &.{
        .{ .element_start = .{ "", "p", 0 } },
        .{ .element_end_open = r(2, 3) },
        .{ .text = .{ "&#x20;", r(3, 9) } },
        .{ .element_end_close = .{ "", "p", r(9, 13) } },
    });
}

test "text 07" {
    try expectTokens("<p>]></p>", &.{
        .{ .element_start = .{ "", "p", 0 } },
        .{ .element_end_open = r(2, 3) },
        .{ .text = .{ "]>", r(3, 5) } },
        .{ .element_end_close = .{ "", "p", r(5, 9) } },
    });
}

test "text err 01" {
    try expectTokens("<p>]]></p>", &.{
        .{ .element_start = .{ "", "p", 0 } },
        .{ .element_end_open = r(2, 3) },
        .{ .err = "']]>' at 1:7 is not allowed inside a character data" },
    });
}

test "text err 02" {
    try expectTokens("<p>\x0c</p>", &.{
        .{ .element_start = .{ "", "p", 0 } },
        .{ .element_end_open = r(2, 3) },
        .{ .err = "a non-XML character '\\u{c}' found at 1:4" },
    });
}
