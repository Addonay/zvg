//! The text of `text` elements: `xml:space`, the tabs and newlines that become
//! spaces, the spaces that are trimmed, and the copies that `tref` makes. Port
//! of `usvg/src/parser/svgtree/text.rs`.
const std = @import("std");
const Allocator = std.mem.Allocator;
const xml = @import("../../xml.zig");
const css = @import("../../css.zig");
const svgtypes = @import("../../svgtypes/root.zig");
const root = @import("root.zig");
const parse = @import("parse.zig");
const values = @import("values.zig");

const AId = root.AId;
const Document = root.Document;
const NodeId = root.NodeId;
const SvgNode = root.SvgNode;
const ParseError = root.ParseError;

const XLINK_NS = "http://www.w3.org/1999/xlink";

/// Adds the children of a `text` element: its text, its `tspan`, `tref` and
/// `textPath` children, and the whitespace rules for all of them.
pub fn parseSvgTextElement(
    parent: xml.Node,
    parent_id: NodeId,
    style_sheet: *const css.StyleSheet,
    ancestors: *parse.Ancestors,
    doc: *Document,
) ParseError!void {
    std.debug.assert(std.mem.eql(u8, parent.tagName().name, "text"));

    var space: XmlSpace = .default;
    if (doc.get(parent_id).hasAttribute(.space)) {
        space = getXmlspace(doc, parent_id, .default);
    } else {
        var it = doc.get(parent_id).ancestors();
        while (it.next()) |n| {
            if (n.hasAttribute(.space)) {
                space = getXmlspace(doc, n.id, .default);
                break;
            }
        }
    }

    try parseSvgTextElementImpl(parent, parent_id, style_sheet, space, ancestors, doc);

    try trimTextNodes(doc.arena, parent_id, space, doc);
}

fn parseSvgTextElementImpl(
    parent: xml.Node,
    parent_id: NodeId,
    style_sheet: *const css.StyleSheet,
    space: XmlSpace,
    ancestors: *parse.Ancestors,
    doc: *Document,
) ParseError!void {
    var it = parent.children();
    while (it.next()) |node| {
        if (node.isText()) {
            const t = try trimText(doc.arena, node.text().?, space);
            _ = try doc.append(parent_id, .{ .text = t });
            continue;
        }

        var tag_name = parse.parseTagName(node) orelse continue;

        if (tag_name == .a) {
            // Treat links as simple text.
            tag_name = .tspan;
        }

        if (!(tag_name == .tspan or tag_name == .tref or tag_name == .text_path)) continue;

        // `textPath` must be a direct `text` child.
        if (tag_name == .text_path and !std.mem.eql(u8, parent.tagName().name, "text")) continue;

        // We are converting `tref` into `tspan` to simplify later use.
        var is_tref = false;
        if (tag_name == .tref) {
            tag_name = .tspan;
            is_tref = true;
        }

        try ancestors.push(node);
        const node_id = try parse.parseSvgElement(node, parent_id, tag_name, style_sheet, false, doc);
        const node_space = getXmlspace(doc, node_id, space);

        if (is_tref) {
            const link_value = node.attribute(.{ XLINK_NS, "href" }) orelse node.attribute("href");

            if (link_value) |href| {
                if (try resolveTrefText(doc.arena, node.document(), href)) |linked| {
                    const t = try trimText(doc.arena, linked, node_space);
                    _ = try doc.append(node_id, .{ .text = t });
                }
            }
        } else {
            try parseSvgTextElementImpl(node, node_id, style_sheet, node_space, ancestors, doc);
        }

        ancestors.pop();
    }
}

/// The text of the element that `href` names, all of its text nodes joined.
/// Null when there is no such element, or it has no text.
fn resolveTrefText(arena: Allocator, xml_doc: *const xml.Document, href: []const u8) Allocator.Error!?[]const u8 {
    const id = (svgtypes.IRI.fromStr(href) catch return null).value;

    // Find linked element in the original tree.
    var found: ?xml.Node = null;
    var all = xml_doc.descendants();
    while (all.next()) |n| {
        const value = n.attribute("id") orelse continue;
        if (std.mem.eql(u8, value, id)) {
            found = n;
            break;
        }
    }
    const node = found orelse return null;

    // `tref` should be linked to an SVG element.
    if (parse.parseTagName(node) == null) return null;

    // 'All character data within the referenced element, including character data enclosed
    // within additional markup, will be rendered.'
    //
    // So we don't care about attributes and everything. Just collecting text nodes data.
    //
    // Note: we have to filter nodes by `is_text()` first since `text()` will look up
    // for text nodes in element children therefore we will get duplicates.
    var joined: std.ArrayList(u8) = .empty;
    var it = node.descendants();
    while (it.next()) |n| {
        if (!n.isText()) continue;
        if (n.text()) |t| try joined.appendSlice(arena, t);
    }
    if (joined.items.len == 0) return null;
    return try joined.toOwnedSlice(arena);
}

const XmlSpace = enum { default, preserve };

/// The `xml:space` of a node: `preserve`, the default for any other value, or
/// `default_space` when the node sets none.
fn getXmlspace(doc: *const Document, node_id: NodeId, default_space: XmlSpace) XmlSpace {
    const value = doc.get(node_id).attribute([]const u8, .space) orelse return default_space;
    if (std.mem.eql(u8, value, "preserve")) return .preserve;
    return .default;
}

/// The text node at `id`, so it can be changed in place. Null for other nodes.
fn textPtr(doc: *Document, id: NodeId) ?*[]const u8 {
    return switch (doc.nodes.items[id.getUsize()].kind) {
        .text => |*t| t,
        else => null,
    };
}

/// Removes the leading space of a text. The caller has checked there is one.
fn removeFirstSpace(t: *[]const u8) void {
    std.debug.assert(t.*[0] == ' ');
    t.* = t.*[1..];
}

/// Removes the trailing space of a text. The caller has checked there is one.
fn removeLastSpace(t: *[]const u8) void {
    std.debug.assert(t.*[t.*.len - 1] == ' ');
    t.* = t.*[0 .. t.*.len - 1];
}

/// A text node, and how deep it is under the `text` element.
const TextRef = struct {
    id: NodeId,
    depth: usize,
};

/// Prepares text nodes according to the spec: https://www.w3.org/TR/SVG11/text.html#WhiteSpace
///
/// This function handles:
/// - 'xml:space' processing
/// - tabs and newlines removing/replacing
/// - spaces trimming
fn trimTextNodes(arena: Allocator, text_elem_id: NodeId, xmlspace: XmlSpace, doc: *Document) Allocator.Error!void {
    var nodes: std.ArrayList(TextRef) = .empty;
    try collectTextNodes(arena, doc.get(text_elem_id), 0, &nodes);

    // `trim` method has already collapsed all spaces into a single one,
    // so we have to check only for one leading or trailing space.

    if (nodes.items.len == 1) {
        // Process element with a single text node child.
        const node_id = nodes.items[0].id;

        if (xmlspace == .default) {
            if (textPtr(doc, node_id)) |t| {
                switch (t.len) {
                    0 => {}, // An empty string. Do nothing.
                    1 => {
                        // If string has only one character and it's a space - clear this string.
                        if (t.*[0] == ' ') t.* = t.*[0..0];
                    },
                    else => {
                        // 'text' has at least 2 bytes, so indexing is safe.
                        const c1 = t.*[0];
                        const c2 = t.*[t.len - 1];

                        if (c1 == ' ') removeFirstSpace(t);
                        if (c2 == ' ') removeLastSpace(t);
                    },
                }
            }
        }
        // Do nothing when xml:space=preserve.
    } else if (nodes.items.len > 1) {
        // Process element with many text node children.

        // We manage all text nodes as a single text node
        // and trying to remove duplicated spaces across nodes.
        //
        // For example    '<text>Text <tspan> text </tspan> text</text>'
        // is the same is '<text>Text <tspan>text</tspan> text</text>'

        var i: usize = 0;
        const len = nodes.items.len - 1;
        var last_non_empty: ?NodeId = null;
        while (i < len) {
            // Process pairs.
            var node1_id = nodes.items[i].id;
            const depth1 = nodes.items[i].depth;
            const node2_id = nodes.items[i + 1].id;
            const depth2 = nodes.items[i + 1].depth;

            if (doc.get(node1_id).text().len == 0) {
                if (last_non_empty) |n| node1_id = n;
            }

            // Parent of the text node is always an element node and always exist,
            // so unwrap is safe.
            const xmlspace1 = getXmlspace(doc, doc.get(node1_id).parent().?.id, xmlspace);
            const xmlspace2 = getXmlspace(doc, doc.get(node2_id).parent().?.id, xmlspace);

            // >text<..>text<
            //  1  2    3  4
            const text1 = doc.get(node1_id).text();
            const text2 = doc.get(node2_id).text();
            const c1: ?u8 = if (text1.len > 0) text1[0] else null;
            const c2: ?u8 = if (text1.len > 0) text1[text1.len - 1] else null;
            const c3: ?u8 = if (text2.len > 0) text2[0] else null;
            const c4: ?u8 = if (text2.len > 0) text2[text2.len - 1] else null;

            // NOTE: xml:space processing is mostly an undefined behavior,
            // because everyone do it differently.
            // We're mimicking the Chrome behavior.

            // Remove space from the second text node if both nodes has bound spaces.
            // From: '<text>Text <tspan> text</tspan></text>'
            // To:   '<text>Text <tspan>text</tspan></text>'
            //
            // See text-tspan-02-b.svg for details.
            if (depth1 < depth2) {
                if (c3 == ' ') {
                    if (xmlspace2 == .default) {
                        if (textPtr(doc, node2_id)) |t| removeFirstSpace(t);
                    }
                }
            } else {
                if (c2 == ' ' and c2 == c3) {
                    if (xmlspace1 == .default and xmlspace2 == .default) {
                        if (textPtr(doc, node1_id)) |t| removeLastSpace(t);
                    } else {
                        if (xmlspace1 == .preserve and xmlspace2 == .default) {
                            if (textPtr(doc, node2_id)) |t| removeFirstSpace(t);
                        }
                    }
                }
            }

            const is_first = i == 0;
            const is_last = i == len - 1;

            if (is_first and c1 == ' ' and xmlspace1 == .default and doc.get(node1_id).text().len != 0) {
                // Remove a leading space from a first text node.
                if (textPtr(doc, node1_id)) |t| removeFirstSpace(t);
            } else if (is_last and c4 == ' ' and doc.get(node2_id).text().len != 0 and xmlspace2 == .default) {
                // Remove a trailing space from a last text node.
                // Also check that 'text2' is not empty already.
                if (textPtr(doc, node2_id)) |t| removeLastSpace(t);
            }

            if (is_last and c2 == ' ' and doc.get(node1_id).text().len != 0 and doc.get(node2_id).text().len == 0 and endsWithSpace(doc.get(node1_id).text())) {
                if (textPtr(doc, node1_id)) |t| removeLastSpace(t);
            }

            if (!values.isBlank(doc.get(node1_id).text())) {
                last_non_empty = node1_id;
            }

            i += 1;
        }
    }
}

fn endsWithSpace(s: []const u8) bool {
    return s.len > 0 and s[s.len - 1] == ' ';
}

/// The text nodes under `parent`, in order, with their depth.
fn collectTextNodes(arena: Allocator, parent: SvgNode, depth: usize, nodes: *std.ArrayList(TextRef)) Allocator.Error!void {
    var it = parent.children();
    while (it.next()) |child| {
        if (child.isText()) {
            try nodes.append(arena, .{ .id = child.id, .depth = depth });
        } else if (child.isElement()) {
            try collectTextNodes(arena, child, depth + 1, nodes);
        }
    }
}

/// Turns `\r`, `\n` and `\t` into spaces, and, unless `xml:space` is preserved, collapses
/// runs of spaces into one.
fn trimText(arena: Allocator, text_value: []const u8, space: XmlSpace) Allocator.Error![]const u8 {
    var out = try arena.alloc(u8, text_value.len);
    var n: usize = 0;

    // Bytes are enough: a multi-byte UTF-8 character never contains a byte that
    // is one of the ASCII characters compared here.
    var prev: u8 = '0';
    for (text_value) |byte| {
        // \r, \n and \t should be converted into spaces.
        const c: u8 = switch (byte) {
            '\r', '\n', '\t' => ' ',
            else => byte,
        };

        // Skip continuous spaces.
        if (space == .default and c == ' ' and c == prev) continue;

        prev = c;
        out[n] = c;
        n += 1;
    }
    return out[0..n];
}

test "trimText turns line breaks into spaces and collapses runs of them" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try std.testing.expectEqualStrings(" a b ", try trimText(arena, "\ta\r\n\nb  ", .default));
    try std.testing.expectEqualStrings(" a   b  ", try trimText(arena, "\ta\r\n\nb  ", .preserve));
}
