//! Port of simplecss/src/selector.rs. Selector parsing, specificity and
//! matching against an element the caller provides.
//!
//! Deviation: `AttributeOperator.matches` (a method in Rust) is `matchesValue`,
//! because the enum tag `.matches` has the same name.

const std = @import("std");
const css = @import("../css.zig");
const stream_mod = @import("stream.zig");

const Allocator = std.mem.Allocator;
const Error = css.Error;
const Diagnostic = css.Diagnostic;
const Stream = stream_mod.Stream;

const log = std.log.scoped(.zvg);

/// An attribute selector operator.
pub const AttributeOperator = union(enum) {
    /// `[attr]`
    exists,
    /// `[attr=value]`
    matches: []const u8,
    /// `[attr~=value]`
    contains: []const u8,
    /// `[attr|=value]`
    starts_with: []const u8,

    /// Checks that value is matching the operator.
    pub fn matchesValue(self: AttributeOperator, value: []const u8) bool {
        switch (self) {
            .exists => return true,
            .matches => |v| return std.mem.eql(u8, value, v),
            .contains => |v| {
                var it = std.mem.splitScalar(u8, value, ' ');
                while (it.next()) |s| {
                    if (std.mem.eql(u8, s, v)) return true;
                }
                return false;
            },
            .starts_with => |v| {
                // exactly `v` or beginning with `v` immediately followed by `-`
                if (std.mem.eql(u8, value, v)) {
                    return true;
                } else if (std.mem.startsWith(u8, value, v)) {
                    return v.len < value.len and value[v.len] == '-';
                } else {
                    return false;
                }
            },
        }
    }
};

/// A pseudo-class.
pub const PseudoClass = union(enum) {
    first_child,
    link,
    visited,
    hover,
    active,
    focus,
    lang: []const u8,

    pub fn format(self: PseudoClass, w: *std.Io.Writer) std.Io.Writer.Error!void {
        switch (self) {
            .first_child => try w.print("first-child", .{}),
            .link => try w.print("link", .{}),
            .visited => try w.print("visited", .{}),
            .hover => try w.print("hover", .{}),
            .active => try w.print("active", .{}),
            .focus => try w.print("focus", .{}),
            .lang => |lang| try w.print("lang({s})", .{lang}),
        }
    }
};

/// The simple selector kind: a type name, or `*`.
const SimpleSelectorType = union(enum) {
    type: []const u8,
    universal,
};

const SubSelector = union(enum) {
    attribute: struct { name: []const u8, op: AttributeOperator },
    pseudo_class: PseudoClass,
};

const SimpleSelector = struct {
    kind: SimpleSelectorType,
    subselectors: []const SubSelector,
};

const Combinator = enum {
    none,
    descendant,
    child,
    adjacent_sibling,
};

const Component = struct {
    /// A combinator that precede the selector.
    combinator: Combinator,
    selector: SimpleSelector,
};

/// A selector.
pub const Selector = struct {
    components: []const Component,

    /// Parses a selector from a string. Logs any errors as warnings.
    /// Parsing stops at EOF, `,` or `{`.
    pub fn parse(arena: Allocator, text: []const u8) Allocator.Error!?Selector {
        return (try parseSelector(arena, text)).selector;
    }

    /// Compute the selector's specificity.
    ///
    /// Cf. https://www.w3.org/TR/selectors/#specificity
    pub fn specificity(self: *const Selector) [3]u8 {
        var spec = [3]u8{ 0, 0, 0 };

        for (self.components) |c| {
            const selector = c.selector;
            if (selector.kind == .type) {
                spec[2] +|= 1;
            }

            for (selector.subselectors) |sub| {
                switch (sub) {
                    .attribute => |a| {
                        if (std.mem.eql(u8, a.name, "id")) {
                            spec[0] +|= 1;
                        } else {
                            spec[1] +|= 1;
                        }
                    },
                    .pseudo_class => spec[1] +|= 1,
                }
            }
        }

        return spec;
    }

    /// Checks that the provided element matches the current selector.
    /// `element` is any type with `parentElement() ?@TypeOf(element)`,
    /// `prevSiblingElement()`, `hasLocalName([]const u8) bool`,
    /// `attributeMatches([]const u8, AttributeOperator) bool` and
    /// `pseudoClassMatches(PseudoClass) bool`.
    pub fn matches(self: *const Selector, element: anytype) bool {
        std.debug.assert(self.components.len != 0); // selector must not be empty
        std.debug.assert(self.components[0].combinator == .none); // the first component must not have a combinator

        return matchesImpl(self, self.components.len - 1, element);
    }
};

fn matchesImpl(self: *const Selector, idx: usize, element: anytype) bool {
    const component = self.components[idx];

    if (!matchSelector(component.selector, element)) {
        return false;
    }

    switch (component.combinator) {
        .descendant => {
            var parent = element.parentElement();
            while (parent) |e| {
                if (matchesImpl(self, idx - 1, e)) {
                    return true;
                }

                parent = e.parentElement();
            }

            return false;
        },
        .child => {
            if (element.parentElement()) |parent| {
                if (matchesImpl(self, idx - 1, parent)) {
                    return true;
                }
            }

            return false;
        },
        .adjacent_sibling => {
            if (element.prevSiblingElement()) |prev| {
                if (matchesImpl(self, idx - 1, prev)) {
                    return true;
                }
            }

            return false;
        },
        .none => return true,
    }
}

fn matchSelector(selector: SimpleSelector, element: anytype) bool {
    if (selector.kind == .type) {
        if (!element.hasLocalName(selector.kind.type)) {
            return false;
        }
    }

    for (selector.subselectors) |sub| {
        switch (sub) {
            .attribute => |a| {
                if (!element.attributeMatches(a.name, a.op)) {
                    return false;
                }
            },
            .pseudo_class => |class| {
                if (!element.pseudoClassMatches(class)) {
                    return false;
                }
            },
        }
    }

    return true;
}

/// A component while the selector is being built: its subselectors grow.
const BuildComponent = struct {
    combinator: Combinator,
    kind: SimpleSelectorType,
    subs: std.ArrayList(SubSelector) = .empty,
};

/// Result of `parseSelector`: the selector (null if invalid) and where parsing stopped.
pub const ParseResult = struct {
    selector: ?Selector,
    offset: usize,
};

/// Parses one selector from the start of `text`.
pub fn parseSelector(arena: Allocator, text: []const u8) Allocator.Error!ParseResult {
    var components: std.ArrayList(BuildComponent) = .empty;
    var combinator: Combinator = .none;

    var tokenizer = SelectorTokenizer.init(text);
    while (tokenizer.next()) |token_result| {
        const token = token_result catch |e| {
            tokenizer.stream.diag.err = e;
            log.warn("Selector parsing failed cause {f}.", .{tokenizer.stream.diag});
            return .{ .selector = null, .offset = tokenizer.stream.pos };
        };

        switch (token) {
            .universal_selector => {
                try components.append(arena, .{ .combinator = combinator, .kind = .universal, .subs = .empty });
                combinator = .none;
            },
            .type_selector => |ident| {
                try components.append(arena, .{ .combinator = combinator, .kind = .{ .type = ident }, .subs = .empty });
                combinator = .none;
            },
            .class_selector => |ident| {
                try addSub(arena, &components, &combinator, .{ .attribute = .{ .name = "class", .op = .{ .contains = ident } } });
            },
            .id_selector => |id| {
                try addSub(arena, &components, &combinator, .{ .attribute = .{ .name = "id", .op = .{ .matches = id } } });
            },
            .attribute_selector => |a| {
                try addSub(arena, &components, &combinator, .{ .attribute = .{ .name = a.name, .op = a.op } });
            },
            .pseudo_class => |ident| {
                const class: PseudoClass = if (std.mem.eql(u8, ident, "first-child"))
                    .first_child
                else if (std.mem.eql(u8, ident, "link"))
                    .link
                else if (std.mem.eql(u8, ident, "visited"))
                    .visited
                else if (std.mem.eql(u8, ident, "hover"))
                    .hover
                else if (std.mem.eql(u8, ident, "active"))
                    .active
                else if (std.mem.eql(u8, ident, "focus"))
                    .focus
                else {
                    log.warn("':{s}' is not supported. Selector skipped.", .{ident});
                    return .{ .selector = null, .offset = tokenizer.stream.pos };
                };

                // TODO: duplicates
                // TODO: order

                try addSub(arena, &components, &combinator, .{ .pseudo_class = class });
            },
            .lang_pseudo_class => |lang| {
                try addSub(arena, &components, &combinator, .{ .pseudo_class = .{ .lang = lang } });
            },
            .descendant_combinator => combinator = .descendant,
            .child_combinator => combinator = .child,
            .adjacent_combinator => combinator = .adjacent_sibling,
        }
    }

    if (components.items.len == 0) {
        return .{ .selector = null, .offset = tokenizer.stream.pos };
    }

    if (components.items[0].combinator != .none) {
        // The first component must not have a combinator. The tokenizer
        // rejects those earlier, so this only guards the invariant.
        return .{ .selector = null, .offset = tokenizer.stream.pos };
    }

    const out = try arena.alloc(Component, components.items.len);
    for (components.items, out) |*bc, *o| {
        o.* = .{
            .combinator = bc.combinator,
            .selector = .{
                .kind = bc.kind,
                .subselectors = try bc.subs.toOwnedSlice(arena),
            },
        };
    }

    return .{ .selector = .{ .components = out }, .offset = tokenizer.stream.pos };
}

/// Adds a subselector to the last component, or starts a new universal
/// component when a combinator came before.
fn addSub(arena: Allocator, components: *std.ArrayList(BuildComponent), combinator: *Combinator, sub: SubSelector) Allocator.Error!void {
    if (combinator.* == .none and components.items.len != 0) {
        const last = &components.items[components.items.len - 1];
        try last.subs.append(arena, sub);
    } else {
        var subs: std.ArrayList(SubSelector) = .empty;
        try subs.append(arena, sub);
        try components.append(arena, .{ .combinator = combinator.*, .kind = .universal, .subs = subs });

        combinator.* = .none;
    }
}

/// A selector token.
pub const SelectorToken = union(enum) {
    /// `*`
    universal_selector,
    /// `div`
    type_selector: []const u8,
    /// `.class`
    class_selector: []const u8,
    /// `#id`
    id_selector: []const u8,
    /// `[color=red]`
    attribute_selector: struct { name: []const u8, op: AttributeOperator },
    /// `:first-child`
    pseudo_class: []const u8,
    /// `:lang(en)`
    lang_pseudo_class: []const u8,
    /// `a b`
    descendant_combinator,
    /// `a > b`
    child_combinator,
    /// `a + b`
    adjacent_combinator,
};

/// A selector tokenizer. `next` yields tokens, or the error that stops it.
pub const SelectorTokenizer = struct {
    stream: Stream,
    after_combinator: bool,
    finished: bool,

    pub fn init(text: []const u8) SelectorTokenizer {
        return .{
            .stream = Stream.init(text),
            .after_combinator = true,
            .finished = false,
        };
    }

    /// Stops the tokenizer and returns `e`.
    fn abort(self: *SelectorTokenizer, e: Error) ?Error!SelectorToken {
        self.finished = true;
        return e;
    }

    pub fn next(self: *SelectorTokenizer) ?Error!SelectorToken {
        if (self.finished or self.stream.atEnd()) {
            if (self.after_combinator) {
                self.after_combinator = false;
                return error.selector_missing;
            }

            return null;
        }

        switch (self.stream.currByteUnchecked()) {
            '*' => {
                if (!self.after_combinator) {
                    self.finished = true;
                    return error.unexpected_selector;
                }

                self.after_combinator = false;
                self.stream.advance(1);
                return .universal_selector;
            },
            '#' => {
                self.after_combinator = false;
                self.stream.advance(1);
                const ident = self.stream.consumeIdent() catch |e| return self.abort(e);
                return .{ .id_selector = ident };
            },
            '.' => {
                self.after_combinator = false;
                self.stream.advance(1);
                const ident = self.stream.consumeIdent() catch |e| return self.abort(e);
                return .{ .class_selector = ident };
            },
            '[' => {
                self.after_combinator = false;
                self.stream.advance(1);
                const ident = self.stream.consumeIdent() catch |e| return self.abort(e);

                const c = self.stream.currByte() catch |e| return self.abort(e);
                const op: AttributeOperator = switch (c) {
                    ']' => .exists,
                    '=' => blk: {
                        self.stream.advance(1);
                        const value = self.stream.consumeString() catch |e| return self.abort(e);
                        break :blk .{ .matches = value };
                    },
                    '~' => blk: {
                        self.stream.advance(1);
                        self.stream.consumeByte('=') catch |e| return self.abort(e);
                        const value = self.stream.consumeString() catch |e| return self.abort(e);
                        break :blk .{ .contains = value };
                    },
                    '|' => blk: {
                        self.stream.advance(1);
                        self.stream.consumeByte('=') catch |e| return self.abort(e);
                        const value = self.stream.consumeString() catch |e| return self.abort(e);
                        break :blk .{ .starts_with = value };
                    },
                    else => {
                        self.finished = true;
                        return error.invalid_attribute_selector;
                    },
                };

                self.stream.consumeByte(']') catch |e| return self.abort(e);

                return .{ .attribute_selector = .{ .name = ident, .op = op } };
            },
            ':' => {
                self.after_combinator = false;
                self.stream.advance(1);
                const ident = self.stream.consumeIdent() catch |e| return self.abort(e);

                if (std.mem.eql(u8, ident, "lang")) {
                    self.stream.consumeByte('(') catch |e| return self.abort(e);
                    const lang = css.trimRust(self.stream.consumeBytes(notRightParen));
                    self.stream.consumeByte(')') catch |e| return self.abort(e);

                    if (lang.len == 0) {
                        self.finished = true;
                        return error.invalid_language_pseudo_class;
                    }

                    return .{ .lang_pseudo_class = lang };
                } else {
                    return .{ .pseudo_class = ident };
                }
            },
            '>' => {
                if (self.after_combinator) {
                    self.after_combinator = false;
                    self.finished = true;
                    return error.unexpected_combinator;
                }

                self.stream.advance(1);
                self.after_combinator = true;
                return .child_combinator;
            },
            '+' => {
                if (self.after_combinator) {
                    self.after_combinator = false;
                    self.finished = true;
                    return error.unexpected_combinator;
                }

                self.stream.advance(1);
                self.after_combinator = true;
                return .adjacent_combinator;
            },
            ' ', '\t', '\n', '\r', 0x0C => {
                self.stream.skipSpaces();

                if (self.after_combinator) {
                    return self.next();
                }

                while (self.stream.currByteOpt() == @as(?u8, '/')) {
                    self.stream.skipComment() catch |e| return self.abort(e);
                    self.stream.skipSpaces();
                }

                const c = self.stream.currByteOpt();
                if (c == null or c.? == '>' or c.? == '+' or c.? == ',' or c.? == '{') {
                    return self.next();
                }

                // Here `after_combinator` is always false.
                self.after_combinator = true;
                return .descendant_combinator;
            },
            '/' => {
                if (self.stream.nextByteOpt() == @as(?u8, '*')) {
                    self.stream.skipComment() catch |e| return self.abort(e);
                } else {
                    self.finished = true;
                }

                return self.next();
            },
            ',', '{' => {
                self.finished = true;
                return self.next();
            },
            else => {
                const ident = self.stream.consumeIdent() catch |e| return self.abort(e);

                if (!self.after_combinator) {
                    self.finished = true;
                    return error.unexpected_selector;
                }

                self.after_combinator = false;
                return .{ .type_selector = ident };
            },
        }
    }
};

fn notRightParen(c: u8) bool {
    return c != ')';
}

// The Selector Display of simplecss.
pub fn formatSelector(sel: *const Selector, w: *std.Io.Writer) std.Io.Writer.Error!void {
    for (sel.components) |component| {
        switch (component.combinator) {
            .descendant => try w.print(" ", .{}),
            .child => try w.print(" > ", .{}),
            .adjacent_sibling => try w.print(" + ", .{}),
            .none => {},
        }

        switch (component.selector.kind) {
            .universal => try w.print("*", .{}),
            .type => |ident| try w.print("{s}", .{ident}),
        }

        for (component.selector.subselectors) |sub| {
            switch (sub) {
                .attribute => |a| switch (a.op) {
                    .exists => try w.print("[{s}]", .{a.name}),
                    .matches => |value| try w.print("[{s}='{s}']", .{ a.name, value }),
                    .contains => |value| try w.print("[{s}~='{s}']", .{ a.name, value }),
                    .starts_with => |value| try w.print("[{s}|='{s}']", .{ a.name, value }),
                },
                .pseudo_class => |class| try w.print(":{f}", .{class}),
            }
        }
    }
}

test "selector tokens" {
    var t = SelectorTokenizer.init("div > p:first-child");
    try std.testing.expectEqualStrings("div", (try t.next().?).type_selector);
    try std.testing.expectEqual(SelectorToken.child_combinator, try t.next().?);
    try std.testing.expectEqualStrings("p", (try t.next().?).type_selector);
    try std.testing.expectEqualStrings("first-child", (try t.next().?).pseudo_class);
    try std.testing.expect(t.next() == null);
}

const MockElement = struct {
    name: []const u8,
    class: []const u8 = "",
    parent: ?*const MockElement = null,

    pub fn parentElement(self: MockElement) ?MockElement {
        return if (self.parent) |p| p.* else null;
    }

    pub fn prevSiblingElement(self: MockElement) ?MockElement {
        _ = self;
        return null;
    }

    pub fn hasLocalName(self: MockElement, name: []const u8) bool {
        return std.mem.eql(u8, self.name, name);
    }

    pub fn attributeMatches(self: MockElement, name: []const u8, op: AttributeOperator) bool {
        if (std.mem.eql(u8, name, "class")) return op.matchesValue(self.class);
        return false;
    }

    pub fn pseudoClassMatches(self: MockElement, class: PseudoClass) bool {
        _ = self;
        return class == .first_child;
    }
};

test "selector specificity and matching" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const g = MockElement{ .name = "g" };
    const rect = MockElement{ .name = "rect", .class = "x y", .parent = &g };

    const child = (try Selector.parse(arena, "g > rect.x")).?;
    try std.testing.expectEqual([3]u8{ 0, 1, 2 }, child.specificity());
    try std.testing.expect(child.matches(rect));

    const descendant = (try Selector.parse(arena, "g rect")).?;
    try std.testing.expect(descendant.matches(rect));

    const wrong_class = (try Selector.parse(arena, "rect.z")).?;
    try std.testing.expect(!wrong_class.matches(rect));

    const no_parent = (try Selector.parse(arena, "svg rect")).?;
    try std.testing.expect(!no_parent.matches(rect));

    try std.testing.expect((try Selector.parse(arena, "rect:before")) == null);
}
