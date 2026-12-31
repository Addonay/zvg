//! A simple CSS 2.1 parser and selector. Port of simplecss/src/lib.rs
//! (the cursor is in `css/stream.zig`, selectors in `css/selector.zig`).
//!
//! Limitations, as in simplecss: most at-rules are skipped (only `@font-face`
//! is parsed), property values are strings, CDO/CDC are not supported, the
//! parser is case sensitive and escapes like `\26` are not supported.
//!
//! Deviation: `trimRust` trims ASCII white space only, where Rust's `trim`
//! also trims Unicode white space. Errors are logged with `std.log`.

const std = @import("std");
const selector_mod = @import("css/selector.zig");
const stream_mod = @import("css/stream.zig");

const Allocator = std.mem.Allocator;
const Stream = stream_mod.Stream;

const log = std.log.scoped(.zvg);

pub const Selector = selector_mod.Selector;
pub const AttributeOperator = selector_mod.AttributeOperator;
pub const PseudoClass = selector_mod.PseudoClass;
pub const SelectorToken = selector_mod.SelectorToken;
pub const SelectorTokenizer = selector_mod.SelectorTokenizer;

/// Errors of the parser. Those are logged and skipped, except out of memory.
pub const Error = error{
    /// The steam ended earlier than we expected.
    unexpected_end_of_stream,
    /// An invalid ident.
    invalid_ident,
    /// An unclosed comment.
    invalid_comment,
    /// An invalid declaration value.
    invalid_value,
    /// An invalid byte: expected and actual.
    invalid_byte,
    /// A missing selector.
    selector_missing,
    /// An unexpected selector.
    unexpected_selector,
    /// An unexpected combinator.
    unexpected_combinator,
    /// An invalid or unsupported attribute selector.
    invalid_attribute_selector,
    /// An invalid language pseudo-class.
    invalid_language_pseudo_class,
};

/// The errors of the functions that also allocate.
pub const ParseError = Allocator.Error || Error;

/// A position in text. Starting from 1:1.
pub const TextPos = struct {
    row: u32,
    col: u32,

    /// Constructs a new `TextPos`.
    pub fn init(row: u32, col: u32) TextPos {
        return .{ .row = row, .col = col };
    }

    pub fn format(self: TextPos, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.print("{d}:{d}", .{ self.row, self.col });
    }
};

/// Details of the last error. Only used for log messages.
pub const Diagnostic = struct {
    err: Error = error.unexpected_end_of_stream,
    pos: TextPos = TextPos.init(1, 1),
    /// Expected byte (`invalid_byte`).
    expected: u8 = 0,
    /// Found byte (`invalid_byte`).
    actual: u8 = 0,

    pub fn format(self: Diagnostic, w: *std.Io.Writer) std.Io.Writer.Error!void {
        const pos = self.pos;
        switch (self.err) {
            error.unexpected_end_of_stream => try w.print("unexpected end of stream", .{}),
            error.invalid_ident => try w.print("invalid ident at {f}", .{pos}),
            error.invalid_comment => try w.print("invalid comment at {f}", .{pos}),
            error.invalid_value => try w.print("invalid value at {f}", .{pos}),
            error.invalid_byte => try w.print("expected '{c}' not '{c}' at {f}", .{ self.expected, self.actual, pos }),
            error.selector_missing => try w.print("selector missing", .{}),
            error.unexpected_selector => try w.print("unexpected selector", .{}),
            error.unexpected_combinator => try w.print("unexpected combinator", .{}),
            error.invalid_attribute_selector => try w.print("invalid or unsupported attribute selector", .{}),
            error.invalid_language_pseudo_class => try w.print("invalid language pseudo-class", .{}),
        }
    }
};

/// Records `err` at `pos` in `d` and returns it.
pub fn fail(d: *Diagnostic, err: Error, pos: TextPos) Error {
    d.err = err;
    d.pos = pos;
    return err;
}

/// Trims ASCII white space from both ends.
pub fn trimRust(s: []const u8) []const u8 {
    return std.mem.trim(u8, s, " \t\n\r\x0B\x0C");
}

/// A declaration.
pub const Declaration = struct {
    name: []const u8,
    value: []const u8,
    important: bool,
};

/// A `@font-face` rule.
pub const FontFaceRule = struct {
    /// A list of declarations inside this `@font-face` rule.
    declarations: []const Declaration,
};

/// A rule.
pub const Rule = struct {
    /// A rule selector.
    selector: Selector,
    /// A rule declarations.
    declarations: []const Declaration,
};

/// A style sheet.
pub const StyleSheet = struct {
    /// A list of rules, sorted by specificity after `parseMore`.
    rules: std.ArrayList(Rule) = .empty,
    /// A list of `@font-face` rules.
    font_faces: std.ArrayList(FontFaceRule) = .empty,

    /// Creates an empty style sheet.
    pub fn init() StyleSheet {
        return .{};
    }

    /// Parses a style sheet from text. Most at-rules are skipped, except
    /// `@font-face`. Doesn't produce errors: at worst the sheet is empty.
    pub fn parse(arena: Allocator, text: []const u8) Allocator.Error!StyleSheet {
        var sheet = StyleSheet.init();
        try sheet.parseMore(arena, text);
        return sheet;
    }

    /// Parses a style sheet from a text into the current style sheet.
    pub fn parseMore(self: *StyleSheet, arena: Allocator, text: []const u8) Allocator.Error!void {
        var s = Stream.init(text);

        s.skipSpacesAndComments() catch return;

        while (!s.atEnd()) {
            s.skipSpacesAndComments() catch break;

            consumeStatement(&s, arena, &self.rules, &self.font_faces) catch |e| {
                if (e == error.OutOfMemory) return error.OutOfMemory;
            };
        }

        if (!s.atEnd()) {
            log.warn("{d} bytes were left.", .{s.sliceTail().len});
        }

        // Remove empty rules.
        var kept: usize = 0;
        for (self.rules.items) |rule| {
            if (rule.declarations.len != 0) {
                self.rules.items[kept] = rule;
                kept += 1;
            }
        }
        self.rules.items.len = kept;

        // Sort the rules by specificity. The sort is stable, like Rust's `sort_by_cached_key`.
        try @import("stable_sort.zig").sort(arena, Rule, self.rules.items, ruleLessThan);
    }

    /// Writes the style sheet back as CSS, one rule per line.
    pub fn format(self: StyleSheet, w: *std.Io.Writer) std.Io.Writer.Error!void {
        for (self.rules.items, 0..) |*rule, i| {
            try selector_mod.formatSelector(&rule.selector, w);
            try w.print(" {{ ", .{});
            for (rule.declarations) |dec| {
                try w.print("{s}:{s}", .{ dec.name, dec.value });
                if (dec.important) {
                    try w.print(" !important", .{});
                }
                try w.print(";", .{});
            }
            try w.print(" }}", .{});

            if (i != self.rules.items.len - 1) {
                try w.print("\n", .{});
            }
        }
    }
};

fn ruleLessThan(_: void, a: Rule, b: Rule) bool {
    const sa = a.selector.specificity();
    const sb = b.selector.specificity();
    if (sa[0] != sb[0]) return sa[0] < sb[0];
    if (sa[1] != sb[1]) return sa[1] < sb[1];
    return sa[2] < sb[2];
}

fn consumeStatement(s: *Stream, arena: Allocator, rules: *std.ArrayList(Rule), font_faces: *std.ArrayList(FontFaceRule)) ParseError!void {
    if (s.currByteOpt() == @as(?u8, '@')) {
        s.advance(1);
        try consumeAtRule(s, arena, font_faces);
    } else {
        try consumeRuleSet(s, arena, rules);
    }
}

fn consumeAtRule(s: *Stream, arena: Allocator, font_faces: *std.ArrayList(FontFaceRule)) ParseError!void {
    const ident = try s.consumeIdent();

    if (std.mem.eql(u8, ident, "font-face")) {
        try s.skipSpacesAndComments();

        if (s.currByteOpt() == @as(?u8, '{')) {
            s.advance(1);

            const declarations = try consumeDeclarations(s, arena);
            s.tryConsumeByte('}');

            if (declarations.len != 0) {
                try font_faces.append(arena, .{ .declarations = declarations });
            }
        } else {
            // Malformed `@font-face`; fall back to skipping it as an unknown at-rule.
            try skipAtRuleBody(s);
        }
    } else {
        log.warn("The @{s} rule is not supported. Skipped.", .{ident});
        try skipAtRuleBody(s);
    }
}

fn notSemicolonOrBrace(c: u8) bool {
    return c != ';' and c != '{';
}

fn skipAtRuleBody(s: *Stream) Error!void {
    s.skipBytes(notSemicolonOrBrace);

    switch (try s.currByte()) {
        ';' => s.advance(1),
        '{' => consumeBlock(s),
        else => {},
    }
}

fn consumeRuleSet(s: *Stream, arena: Allocator, rules: *std.ArrayList(Rule)) ParseError!void {
    const start_rule_idx = rules.items.len;

    while (true) {
        const c = try s.currByte();
        if (!(c == ',' or start_rule_idx == rules.items.len)) break;

        if ((try s.currByte()) == ',') {
            s.advance(1);
        }

        const parsed = try selector_mod.parseSelector(arena, s.sliceTail());
        s.advance(parsed.offset);
        s.skipSpaces();

        if (parsed.selector) |selector| {
            try rules.append(arena, .{
                .selector = selector,
                .declarations = &.{},
            });
        }

        switch (try s.currByte()) {
            '{' => break,
            ',' => {},
            else => {
                s.skipBytes(notOpenBrace);
                break;
            },
        }
    }

    s.tryConsumeByte('{');

    const declarations = try consumeDeclarations(s, arena);
    for (rules.items[start_rule_idx..]) |*rule| {
        rule.declarations = declarations;
    }

    s.tryConsumeByte('}');
}

fn notOpenBrace(c: u8) bool {
    return c != '{';
}

fn consumeBlock(s: *Stream) void {
    s.tryConsumeByte('{');
    consumeUntilBlockEnd(s);
}

fn consumeUntilBlockEnd(s: *Stream) void {
    // Block can have nested blocks, so we have to check for matching braces.
    // We simply counting the number of opening braces, which is incorrect,
    // since `{` can be inside a string, but it's fine for majority of the cases.
    var braces: u32 = 0;
    while (!s.atEnd()) {
        switch (s.currByteUnchecked()) {
            '{' => braces += 1,
            '}' => {
                if (braces == 0) {
                    break;
                } else {
                    braces -= 1;
                }
            },
            else => {},
        }

        s.advance(1);
    }

    s.tryConsumeByte('}');
}

fn consumeDeclarations(s: *Stream, arena: Allocator) ParseError![]const Declaration {
    var declarations: std.ArrayList(Declaration) = .empty;

    while (!s.atEnd() and s.currByteOpt() != @as(?u8, '}')) {
        const declaration = consumeDeclaration(s) catch {
            consumeUntilBlockEnd(s);
            break;
        };
        try declarations.append(arena, declaration);
    }

    return declarations.toOwnedSlice(arena);
}

/// A declaration tokenizer. It stops at the first invalid token.
///
/// Example: "background: url(\"img.png\"); color:red !important" gives
/// `background` (value `url("img.png")`) and `color` (value `red`, important).
pub const DeclarationTokenizer = struct {
    stream: Stream,

    pub fn init(text: []const u8) DeclarationTokenizer {
        return .{ .stream = Stream.init(text) };
    }

    pub fn next(self: *DeclarationTokenizer) ?Declaration {
        self.stream.skipSpacesAndComments() catch {};

        if (self.stream.atEnd()) {
            return null;
        }

        return consumeDeclaration(&self.stream) catch {
            self.stream.jumpToEnd();
            return null;
        };
    }
};

fn consumeDeclaration(s: *Stream) Error!Declaration {
    try s.skipSpacesAndComments();

    // Parse name.

    // https://snook.ca/archives/html_and_css/targetting_ie7
    if (s.currByteOpt() == @as(?u8, '*')) {
        s.advance(1);
    }

    const name = try s.consumeIdent();

    try s.skipSpacesAndComments();
    try s.consumeByte(':');
    try s.skipSpacesAndComments();

    // Parse value.
    const start = s.pos;
    var end = s.pos;
    while (true) {
        consumeTerm(s) catch break;
        end = s.pos;
        try s.skipSpacesAndComments();
    }
    const value = trimRust(s.sliceRange(start, end));

    try s.skipSpacesAndComments();

    // Check for `important`.
    var important = false;
    if (s.currByteOpt() == @as(?u8, '!')) {
        s.advance(1);
        try s.skipSpacesAndComments();
        if (std.mem.startsWith(u8, s.sliceTail(), "important")) {
            s.advance(9);
            important = true;
        }
    }

    try s.skipSpacesAndComments();

    while (s.currByteOpt() == @as(?u8, ';')) {
        s.advance(1);
        try s.skipSpacesAndComments();
    }

    try s.skipSpacesAndComments();

    if (value.len == 0) {
        return fail(&s.diag, error.invalid_value, s.genTextPosFrom(start));
    }

    return .{
        .name = name,
        .value = value,
        .important = important,
    };
}

fn consumeDigits(s: *Stream) void {
    while (s.currByteOpt()) |c| {
        if (c < '0' or c > '9') break;
        s.advance(1);
    }
}

fn notRightParen(c: u8) bool {
    return c != ')';
}

fn consumeTerm(s: *Stream) Error!void {
    switch (try s.currByte()) {
        '#' => {
            s.advance(1);
            if (s.consumeIdent()) |_| {} else |_| {
                // Try consume as a hex color.
                while (s.currByteOpt()) |c| {
                    switch (c) {
                        '0'...'9', 'a'...'f', 'A'...'F' => s.advance(1),
                        else => break,
                    }
                }
            }
        },
        '+', '-', '0'...'9', '.' => {
            // Consume number.

            s.advance(1);
            consumeDigits(s);
            if (s.currByteOpt() == @as(?u8, '.')) {
                s.advance(1);
                consumeDigits(s);
            }

            if (s.currByteOpt() == @as(?u8, '%')) {
                s.advance(1);
            } else {
                // Consume suffix if any.
                _ = s.consumeIdent() catch {};
            }
        },
        '\'', '"' => {
            _ = try s.consumeString();
        },
        ',' => {
            s.advance(1);
        },
        else => {
            _ = try s.consumeIdent();

            // Consume function.
            if (s.currByteOpt() == @as(?u8, '(')) {
                s.skipBytes(notRightParen);
                try s.consumeByte(')');
            }
        },
    }
}

test "stylesheet sorts by specificity and keeps declarations" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const sheet = try StyleSheet.parse(arena, "a.b#c { fill: red !important } rect, circle { x: 1 } empty {}");
    // `rect, circle` is two rules; the empty `empty {}` rule is removed.
    try std.testing.expectEqual(@as(usize, 3), sheet.rules.items.len);
    try std.testing.expectEqualStrings("x", sheet.rules.items[0].declarations[0].name);
    try std.testing.expectEqualStrings("x", sheet.rules.items[1].declarations[0].name);
    // The `#c` rule is the most specific, so it comes last.
    try std.testing.expectEqualStrings("red", sheet.rules.items[2].declarations[0].value);
    try std.testing.expect(sheet.rules.items[2].declarations[0].important);
}

test "declaration tokenizer" {
    var t = DeclarationTokenizer.init("background: url(\"img.png\"); color:red !important");
    const a = t.next().?;
    try std.testing.expectEqualStrings("background", a.name);
    try std.testing.expectEqualStrings("url(\"img.png\")", a.value);
    try std.testing.expect(!a.important);
    const b = t.next().?;
    try std.testing.expectEqualStrings("red", b.value);
    try std.testing.expect(b.important);
    try std.testing.expect(t.next() == null);
}

test {
    _ = stream_mod;
    _ = selector_mod;
}
