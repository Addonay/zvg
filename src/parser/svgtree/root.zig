//! The SVG tree that parsing makes: elements and text, each with its
//! attributes, kept in flat lists and linked by `NodeId`. Port of
//! `usvg/src/parser/svgtree/mod.rs`.
//!
//! Attribute values are parsed when they are asked for (`attribute`), not when
//! the tree is built. The tree is not changed after parsing, so the `SvgNode`s
//! taken from it stay valid. While parsing, do not keep an `SvgNode` across a
//! change to `Document.nodes`: the list may move.
const std = @import("std");
const log = std.log.scoped(.zvg);
const Allocator = std.mem.Allocator;
const xml = @import("../../xml.zig");
const svgtypes = @import("../../svgtypes/root.zig");
const pathlib = @import("../../path/root.zig");
const names = @import("names.zig");
const values = @import("values.zig");
const parse = @import("parse.zig");

pub const AId = names.AId;
pub const EId = names.EId;
pub const parseTree = parse.parseTree;
pub const parseIndexed = parse.parseIndexed;

/// What building the tree can fail with.
pub const ParseError = error{ NodesLimitReached, NoRootNode } || Allocator.Error;

/// An index into `Document.nodes`. Index 0 is the root, which is not an element.
pub const NodeId = struct {
    value: u32,

    pub fn init(index: usize) NodeId {
        return .{ .value = @intCast(index) };
    }

    pub fn get(self: NodeId) u32 {
        return self.value;
    }

    pub fn getUsize(self: NodeId) usize {
        return self.value;
    }

    pub fn eql(a: NodeId, b: NodeId) bool {
        return a.value == b.value;
    }
};

/// A range of `Document.attrs`: the attributes of one element.
pub const ShortRange = struct {
    start: u32,
    end: u32,

    pub fn init(start: u32, end: u32) ShortRange {
        return .{ .start = start, .end = end };
    }

    pub fn slice(self: ShortRange, attrs: []const Attribute) []const Attribute {
        return attrs[self.start..self.end];
    }
};

pub const Element = struct {
    tag_name: EId,
    attributes: ShortRange,
};

pub const NodeKind = union(enum) {
    root,
    element: Element,
    text: []const u8,
};

/// The first and the last child of a node.
pub const ChildRange = struct {
    first: NodeId,
    last: NodeId,
};

pub const NodeData = struct {
    parent: ?NodeId = null,
    next_sibling: ?NodeId = null,
    children: ?ChildRange = null,
    kind: NodeKind,
};

/// An attribute. `important` is the CSS `!important` flag.
pub const Attribute = struct {
    name: AId,
    value: []const u8,
    important: bool,
};

/// An element that uses a reference, and the attribute that holds it.
pub const CircularKey = struct {
    node: NodeId,
    aid: AId,
};

/// The index is needed only during conversion. Strings can outlive it.
pub const Document = struct {
    arena: Allocator,
    index: Allocator,
    nodes: std.ArrayList(NodeData) = .empty,
    attrs: std.ArrayList(Attribute) = .empty,
    links: std.StringHashMapUnmanaged(NodeId) = .empty,
    /// Keyed by the element that uses a reference rather than the one that
    /// sets it, so that an inherited reference stays valid outside the cycle
    /// it closes.
    circular_references: std.AutoHashMapUnmanaged(CircularKey, void) = .empty,

    /// The root node, which holds the root element.
    pub fn root(self: *const Document) SvgNode {
        return self.get(NodeId.init(0));
    }

    /// The root element. Parsing checks that there is one, so this cannot fail.
    pub fn rootElement(self: *const Document) SvgNode {
        return self.root().firstElementChild().?;
    }

    /// Every node below the root, in document order. Same as `root().descendants()`.
    pub fn descendants(self: *const Document) Descendants {
        return self.root().descendants();
    }

    /// Finds an element by its `id`. A hash lookup, so much faster than
    /// searching `descendants`.
    pub fn elementById(self: *const Document, id: []const u8) ?SvgNode {
        const node_id = self.links.get(id) orelse return null;
        return self.get(node_id);
    }

    pub fn get(self: *const Document, id: NodeId) SvgNode {
        return .{ .id = id, .doc = self, .d = &self.nodes.items[id.getUsize()] };
    }

    /// Adds `kind` as the last child of `parent_id`, and returns its id.
    pub fn append(self: *Document, parent_id: NodeId, kind: NodeKind) Allocator.Error!NodeId {
        const new_child_id = NodeId.init(self.nodes.items.len);
        try self.nodes.append(self.index, .{ .parent = parent_id, .kind = kind });

        const last_child_id: ?NodeId = if (self.nodes.items[parent_id.getUsize()].children) |c| c.last else null;
        if (last_child_id) |id| self.nodes.items[id.getUsize()].next_sibling = new_child_id;

        const parent = &self.nodes.items[parent_id.getUsize()];
        parent.children = if (parent.children) |c|
            .{ .first = c.first, .last = new_child_id }
        else
            .{ .first = new_child_id, .last = new_child_id };
        return new_child_id;
    }

    /// Adds an attribute to the list. Attributes of one element are kept together.
    pub fn appendAttribute(self: *Document, name: AId, value: []const u8, important: bool) Allocator.Error!void {
        try self.attrs.append(self.index, .{ .name = name, .value = value, .important = important });
    }
};

/// A node of the SVG tree: `doc` and `d` point into the document, `id` is the
/// node's index. Small enough to pass by value.
pub const SvgNode = struct {
    id: NodeId,
    doc: *const Document,
    d: *const NodeData,

    pub fn eql(a: SvgNode, b: SvgNode) bool {
        return a.id.eql(b.id) and a.doc == b.doc and a.d == b.d;
    }

    pub fn isElement(self: SvgNode) bool {
        return switch (self.d.kind) {
            .element => true,
            else => false,
        };
    }

    pub fn isText(self: SvgNode) bool {
        return switch (self.d.kind) {
            .text => true,
            else => false,
        };
    }

    pub fn document(self: SvgNode) *const Document {
        return self.doc;
    }

    /// The element's tag, or null for a text node.
    pub fn tagName(self: SvgNode) ?EId {
        return switch (self.d.kind) {
            .element => |e| e.tag_name,
            else => null,
        };
    }

    /// The `id` attribute, or "" when there is none.
    pub fn elementId(self: SvgNode) []const u8 {
        return self.attribute([]const u8, .id) orelse "";
    }

    /// The value of an attribute, parsed as `T`. Null when the attribute is
    /// missing, is `none` where that means nothing, or does not parse (then a
    /// warning is logged). `T` is what `values.parseValue` knows about.
    pub fn attribute(self: SvgNode, comptime T: type, aid: AId) ?T {
        if (self.hasCircularReference(aid)) return null;
        return self.attributeImpl(T, aid);
    }

    fn attributeImpl(self: SvgNode, comptime T: type, aid: AId) ?T {
        const value = self.rawValue(aid) orelse return null;
        // These attributes have an initial value of `none`.
        if (isPossibleNone(aid) and std.mem.eql(u8, value, "none")) return null;
        if (values.parseValue(T, self, aid, value)) |v| return v;
        log.warn("Failed to parse {s} value: '{s}'.", .{ aid.toStr(), value });
        return null;
    }

    /// An opacity: a number or a percentage, clamped to 0..1. Its own function
    /// because `f32` and `Opacity` are the same type in Zig.
    pub fn attributeOpacity(self: SvgNode, aid: AId) ?f32 {
        if (self.hasCircularReference(aid)) return null;
        const value = self.rawValue(aid) orelse return null;
        if (values.parseOpacity(value)) |v| return v;
        log.warn("Failed to parse {s} value: '{s}'.", .{ aid.toStr(), value });
        return null;
    }

    /// Like `attribute`, but a value that does not parse is not logged.
    pub fn tryAttribute(self: SvgNode, comptime T: type, aid: AId) ?T {
        if (self.hasCircularReference(aid)) return null;
        const value = self.rawValue(aid) orelse return null;
        return values.parseValue(T, self, aid, value);
    }

    pub fn hasCircularReference(self: SvgNode, aid: AId) bool {
        return self.doc.circular_references.contains(.{ .node = self.id, .aid = aid });
    }

    /// The raw text of the first attribute called `aid`.
    pub fn rawValue(self: SvgNode, aid: AId) ?[]const u8 {
        for (self.attributes()) |a| {
            if (a.name == aid) return a.value;
        }
        return null;
    }

    pub fn hasAttribute(self: SvgNode, aid: AId) bool {
        for (self.attributes()) |a| {
            if (a.name == aid) return true;
        }
        return false;
    }

    /// All attributes of the element, in the order they were stored.
    pub fn attributes(self: SvgNode) []const Attribute {
        return switch (self.d.kind) {
            .element => |e| e.attributes.slice(self.doc.attrs.items),
            else => &.{},
        };
    }

    /// Finds the node that holds the attribute, then parses it. Inheritable
    /// attributes are looked for on every ancestor. Non-inheritable ones only on
    /// this element and its parent, as the SVG spec says.
    pub fn findAttribute(self: SvgNode, comptime T: type, aid: AId) ?T {
        if (self.hasCircularReference(aid)) return null;
        // A circular reference on the declaring element does not apply to the
        // elements inheriting it, which are checked on their own.
        const node = self.findAttributeImpl(aid) orelse return null;
        return node.attributeImpl(T, aid);
    }

    fn findAttributeImpl(self: SvgNode, aid: AId) ?SvgNode {
        if (aid.isInheritable()) {
            var it = self.ancestors();
            while (it.next()) |n| {
                if (n.hasAttribute(aid)) return n;
            }
            return null;
        } else {
            if (self.hasAttribute(aid)) return self;
            // Non-inheritable attributes can inherit a value only from a direct parent.
            const n = self.parentElement() orelse return null;
            return if (n.hasAttribute(aid)) n else null;
        }
    }

    /// The `color` property, black when none is set.
    pub fn currentColor(self: SvgNode) svgtypes.Color {
        return self.findAttribute(svgtypes.Color, .color) orelse svgtypes.Color.black;
    }

    /// The text of a text node. For an element, the text of its first child, if
    /// that is a text node; else "".
    pub fn text(self: SvgNode) []const u8 {
        switch (self.d.kind) {
            .element => {
                const child = self.firstChild() orelse return "";
                return switch (child.d.kind) {
                    .text => |t| t,
                    else => "",
                };
            },
            .text => |t| return t,
            else => return "",
        }
    }

    pub fn parent(self: SvgNode) ?SvgNode {
        const id = self.d.parent orelse return null;
        return self.doc.get(id);
    }

    /// The closest ancestor that is an element.
    pub fn parentElement(self: SvgNode) ?SvgNode {
        var it = self.ancestors();
        _ = it.next();
        while (it.next()) |n| {
            if (n.isElement()) return n;
        }
        return null;
    }

    pub fn nextSibling(self: SvgNode) ?SvgNode {
        const id = self.d.next_sibling orelse return null;
        return self.doc.get(id);
    }

    pub fn firstChild(self: SvgNode) ?SvgNode {
        const range = self.d.children orelse return null;
        return self.doc.get(range.first);
    }

    pub fn firstElementChild(self: SvgNode) ?SvgNode {
        var it = self.children();
        while (it.next()) |n| {
            if (n.isElement()) return n;
        }
        return null;
    }

    pub fn lastChild(self: SvgNode) ?SvgNode {
        const range = self.d.children orelse return null;
        return self.doc.get(range.last);
    }

    pub fn hasChildren(self: SvgNode) bool {
        return self.d.children != null;
    }

    /// This node and then its ancestors, up to the root.
    pub fn ancestors(self: SvgNode) Ancestors {
        return .{ .node = self };
    }

    /// The children of the node, in order.
    pub fn children(self: SvgNode) Children {
        return .{ .front = self.firstChild(), .back = self.lastChild() };
    }

    /// Every node of the subtree that starts at this node, this one first.
    pub fn descendants(self: SvgNode) Descendants {
        return .{ .traverse = self.traverse() };
    }

    pub fn traverse(self: SvgNode) Traverse {
        return .{ .root = self, .edge = null };
    }

    /// This element, then the element its `xlink:href` (or `href`) names, and so on.
    /// Stops at a cycle.
    pub fn hrefIter(self: SvgNode) HrefIter {
        return .{
            .doc = self.doc,
            .origin = self.id,
            .curr = self.id,
            .is_first = true,
            .is_finished = false,
            .visited = VisitedLinks.init(self.id),
        };
    }

    /// The element that `href` (or `xlink:href`) of this node points at.
    pub fn resolveHref(self: SvgNode) ?SvgNode {
        return self.tryAttribute(SvgNode, .href);
    }

    /// The `viewBox` as a rectangle. Null when it is missing, or its width or height is not positive.
    pub fn parseViewbox(self: SvgNode) ?pathlib.NonZeroRect {
        const vb = self.attribute(svgtypes.ViewBox, .view_box) orelse return null;
        return pathlib.NonZeroRect.fromXywh(@floatCast(vb.x), @floatCast(vb.y), @floatCast(vb.w), @floatCast(vb.h));
    }
};

/// Attributes that are read as "none" when their value is `none`.
fn isPossibleNone(aid: AId) bool {
    return switch (aid) {
        .mask, .marker_start, .marker_mid, .marker_end, .clip_path, .filter, .font_size_adjust, .text_decoration, .stroke, .stroke_dasharray => true,
        else => false,
    };
}

/// The node and then its ancestors.
pub const Ancestors = struct {
    node: ?SvgNode,

    pub fn next(self: *Ancestors) ?SvgNode {
        const node = self.node;
        self.node = if (node) |n| n.parent() else null;
        return node;
    }
};

/// The children of a node, from both ends. Like roxmltree's: `front` and `back` are the
/// first and last child, and the iterator stops when they meet.
pub const Children = struct {
    front: ?SvgNode,
    back: ?SvgNode,

    pub fn next(self: *Children) ?SvgNode {
        const node = self.front;
        self.front = null;
        // In Rust this compares `front` (now None) with `back`: equal when `back` is None.
        if (self.back == null) {
            self.back = null;
        } else {
            self.front = if (node) |n| n.nextSibling() else null;
        }
        return node;
    }
};

/// Going into a node, or coming out of it.
pub const Edge = union(enum) {
    open: SvgNode,
    close: SvgNode,
};

/// Walks a subtree, giving an open and a close edge for each node.
pub const Traverse = struct {
    root: SvgNode,
    edge: ?Edge = null,

    pub fn next(self: *Traverse) ?Edge {
        if (self.edge) |edge| {
            switch (edge) {
                .open => |node| {
                    self.edge = if (node.firstChild()) |first|
                        Edge{ .open = first }
                    else
                        Edge{ .close = node };
                },
                .close => |node| {
                    if (node.eql(self.root)) {
                        self.edge = null;
                    } else if (node.nextSibling()) |sibling| {
                        self.edge = .{ .open = sibling };
                    } else {
                        self.edge = if (node.parent()) |p| Edge{ .close = p } else null;
                    }
                },
            }
        } else {
            self.edge = .{ .open = self.root };
        }
        return self.edge;
    }
};

/// The nodes of a subtree, each once, in document order.
pub const Descendants = struct {
    traverse: Traverse,

    pub fn next(self: *Descendants) ?SvgNode {
        while (self.traverse.next()) |edge| {
            switch (edge) {
                .open => |node| return node,
                .close => {},
            }
        }
        return null;
    }
};

fn sameId(a: ?NodeId, b: NodeId) bool {
    return if (a) |x| x.eql(b) else false;
}

/// The elements an `xlink:href` chain has visited. Four fit inline; more move to a hash set.
pub const VisitedLinks = union(enum) {
    small: [4]?NodeId,
    heap: std.AutoHashMapUnmanaged(NodeId, void),

    pub fn init(id: NodeId) VisitedLinks {
        return .{ .small = .{ id, null, null, null } };
    }

    /// Returns false if `id` was already visited.
    pub fn insert(self: *VisitedLinks, arena: Allocator, id: NodeId) bool {
        switch (self.*) {
            .small => |*ids| {
                for (ids.*) |slot| {
                    if (sameId(slot, id)) return false;
                }
                for (ids) |*slot| {
                    if (slot.* == null) {
                        slot.* = id;
                        return true;
                    }
                }
                var set: std.AutoHashMapUnmanaged(NodeId, void) = .empty;
                for (ids.*) |slot| {
                    if (slot) |v| set.put(arena, v, {}) catch |err| {
                        log.err("Out of memory while following references: {t}", .{err});
                        return false;
                    };
                }
                set.put(arena, id, {}) catch |err| {
                    log.err("Out of memory while following references: {t}", .{err});
                    return false;
                };
                self.* = .{ .heap = set };
                return true;
            },
            .heap => |*set| {
                const gop = set.getOrPut(arena, id) catch |err| {
                    log.err("Out of memory while following references: {t}", .{err});
                    return false;
                };
                return !gop.found_existing;
            },
        }
    }
};

/// The elements an `xlink:href` chain goes through, starting at the element itself.
pub const HrefIter = struct {
    doc: *const Document,
    origin: NodeId,
    curr: NodeId,
    is_first: bool,
    is_finished: bool,
    visited: VisitedLinks,

    pub fn next(self: *HrefIter) ?SvgNode {
        if (self.is_finished) return null;

        if (self.is_first) {
            self.is_first = false;
            return self.doc.get(self.curr);
        }

        if (self.doc.get(self.curr).tryAttribute(SvgNode, .href)) |link| {
            if (!self.visited.insert(self.doc.arena, link.id)) {
                log.warn("Element '#{s}' has a circular 'xlink:href' reference.", .{self.doc.get(self.origin).elementId()});
                self.is_finished = true;
                return null;
            }
            self.curr = link.id;
            return link;
        }
        return null;
    }
};

test "NodeId round trips through its index" {
    const id = NodeId.init(7);
    try std.testing.expectEqual(@as(u32, 7), id.get());
    try std.testing.expectEqual(@as(usize, 7), id.getUsize());
    try std.testing.expect(id.eql(NodeId.init(7)));
}

test "ShortRange slices the attributes of one element" {
    const attrs = [_]Attribute{
        .{ .name = .id, .value = "a", .important = false },
        .{ .name = .fill, .value = "red", .important = false },
        .{ .name = .stroke, .value = "blue", .important = false },
    };
    const range = ShortRange.init(1, 3);
    try std.testing.expectEqual(@as(usize, 2), range.slice(&attrs).len);
    try std.testing.expectEqual(AId.fill, range.slice(&attrs)[0].name);
}
