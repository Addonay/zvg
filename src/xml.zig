//! Represent an XML document as a read-only tree. Port of roxmltree/src/lib.rs
//! (the parser is in `xml/parse.zig`, the tokenizer in `xml/tokenizer.zig`).
//!
//! Every string borrows from the input text, or lives in the arena that was
//! given to `Document.parseWithOptions`. Nothing is freed by hand.
//!
//! Deviations from roxmltree: `Error` is a Zig error set, so the details of a
//! failure (position, names) are written to a `Diagnostic` passed to
//! `Document.parseWithDiagnostic`. `Namespace.uri` is a plain `[]const u8`.
//! `NodeId` stores the index itself, not index + 1.

const std = @import("std");
const tokenizer = @import("xml/tokenizer.zig");
const parser = @import("xml/parse.zig");

const Allocator = std.mem.Allocator;

/// The <http://www.w3.org/XML/1998/namespace> URI.
pub const NS_XML_URI = "http://www.w3.org/XML/1998/namespace";
/// The prefix 'xml', which is by definition bound to NS_XML_URI.
pub const NS_XML_PREFIX = "xml";

/// The <http://www.w3.org/2000/xmlns/> URI.
pub const NS_XMLNS_URI = "http://www.w3.org/2000/xmlns/";
/// The string 'xmlns', which is used to declare new namespaces.
pub const XMLNS = "xmlns";

/// A byte range in the original document. Just like `Range`, but only for `usize`.
pub const Range = struct {
    start: usize,
    end: usize,
};

/// Position in text. Starting from 1:1.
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

/// Every error the parser can raise. Details go to a `Diagnostic`.
pub const Error = Allocator.Error || error{
    /// The input is not valid UTF-8.
    not_utf8,
    /// The `xmlns:xml` attribute must have an <http://www.w3.org/XML/1998/namespace> URI.
    invalid_xml_prefix_uri,
    /// Only the `xmlns:xml` attribute can have the <http://www.w3.org/XML/1998/namespace> URI.
    unexpected_xml_uri,
    /// The <http://www.w3.org/2000/xmlns/> URI must not be declared.
    unexpected_xmlns_uri,
    /// `xmlns` can't be used as an element prefix.
    invalid_element_name_prefix,
    /// A namespace was already defined on this element.
    duplicated_namespace,
    /// An element or an attribute has an unknown qualified name prefix.
    unknown_namespace,
    /// Incorrect tree structure: expected and actual tag names.
    unexpected_close_tag,
    /// Entity value starts or ends with a close tag.
    unexpected_entity_close_tag,
    /// A reference to an entity that was not defined in the DTD.
    unknown_entity_reference,
    /// A malformed entity reference.
    malformed_entity_reference,
    /// A possible entity reference loop.
    entity_reference_loop,
    /// Attribute value cannot have a `<` character.
    invalid_attribute_value,
    /// An element has a duplicated attribute, namespaces included.
    duplicated_attribute,
    /// The XML document must have at least one element.
    no_root_node,
    /// The root node was opened but never closed.
    unclosed_root_node,
    /// An XML document can have only one XML declaration and it must be at the start.
    unexpected_declaration,
    /// An XML with DTD detected, when `ParsingOptions.allow_dtd` is `false`.
    dtd_detected,
    /// The `nodes_limit` was reached, or elements are nested too deep.
    nodes_limit_reached,
    /// Too many attributes were parsed.
    attributes_limit_reached,
    /// Too many namespaces were parsed.
    namespaces_limit_reached,
    /// An invalid name.
    invalid_name,
    /// A non-XML character has occurred.
    non_xml_char,
    /// An invalid/unexpected character: expected and actual bytes.
    invalid_char,
    /// An invalid/unexpected character: expected description and actual byte.
    invalid_char2,
    /// An unexpected string: what was expected.
    invalid_string,
    /// An invalid ExternalID in the DTD.
    invalid_external_id,
    /// Resolving the given entity yielded an error.
    entity_resolver,
    /// A comment cannot contain `--` or end with `-`.
    invalid_comment,
    /// `]]>` is not allowed inside a character data.
    invalid_character_data,
    /// An unknown token.
    unknown_token,
    /// The stream ended earlier than expected.
    unexpected_end_of_stream,
};

/// Details of the last error: what it is, where, and the names or bytes it
/// carries. Only the fields its error uses are set.
pub const Diagnostic = struct {
    err: Error = error.unexpected_end_of_stream,
    /// Where the error is. `1:1` for errors that have no position.
    pos: TextPos = TextPos.init(1, 1),
    /// A prefix, name, string or message.
    text: []const u8 = "",
    /// The second name (the actual tag name of `unexpected_close_tag`).
    text2: []const u8 = "",
    /// The expected byte (`invalid_char`).
    expected: u8 = 0,
    /// The found byte (`invalid_char`, `invalid_char2`).
    actual: u8 = 0,
    /// A code point (`non_xml_char`).
    char: u21 = 0,

    /// Human-readable message, as roxmltree's Display.
    pub fn format(self: Diagnostic, w: *std.Io.Writer) std.Io.Writer.Error!void {
        const pos = self.pos;
        switch (self.err) {
            error.not_utf8 => try w.print("the input is not valid UTF-8", .{}),
            error.invalid_xml_prefix_uri => try w.print("'xml' namespace prefix mapped to wrong URI at {f}", .{pos}),
            error.unexpected_xml_uri => try w.print("the 'xml' namespace URI is used for not 'xml' prefix at {f}", .{pos}),
            error.unexpected_xmlns_uri => try w.print("the 'xmlns' URI is used at {f}, but it must not be declared", .{pos}),
            error.invalid_element_name_prefix => try w.print("the 'xmlns' prefix is used at {f}, but it must not be", .{pos}),
            error.duplicated_namespace => if (self.text.len == 0)
                try w.print("the default namespace at {f} is already defined", .{pos})
            else
                try w.print("namespace '{s}' at {f} is already defined", .{ self.text, pos }),
            error.unknown_namespace => try w.print("an unknown namespace prefix '{s}' at {f}", .{ self.text, pos }),
            error.unexpected_close_tag => try w.print("expected '{s}' tag, not '{s}' at {f}", .{ self.text, self.text2, pos }),
            error.unexpected_entity_close_tag => try w.print("unexpected close tag at {f}", .{pos}),
            error.malformed_entity_reference => try w.print("malformed entity reference at {f}", .{pos}),
            error.unknown_entity_reference => try w.print("unknown entity reference '{s}' at {f}", .{ self.text, pos }),
            error.entity_reference_loop => try w.print("a possible entity reference loop is detected at {f}", .{pos}),
            error.invalid_attribute_value => try w.print("unescaped '<' found at {f}", .{pos}),
            error.duplicated_attribute => try w.print("attribute '{s}' at {f} is already defined", .{ self.text, pos }),
            error.no_root_node => try w.print("the document does not have a root node", .{}),
            error.unclosed_root_node => try w.print("the root node was opened but never closed", .{}),
            error.unexpected_declaration => try w.print("unexpected XML declaration at {f}", .{pos}),
            error.dtd_detected => try w.print("XML with DTD detected", .{}),
            error.nodes_limit_reached => try w.print("nodes limit reached", .{}),
            error.attributes_limit_reached => try w.print("too many attributes were parsed", .{}),
            error.namespaces_limit_reached => try w.print("more than 2^16 unique namespaces were parsed", .{}),
            error.invalid_name => try w.print("invalid name token at {f}", .{pos}),
            error.non_xml_char => if (self.char < 0x20 or self.char == 0x7F)
                try w.print("a non-XML character '\\u{{{x}}}' found at {f}", .{ self.char, pos })
            else
                try w.print("a non-XML character '{u}' found at {f}", .{ self.char, pos }),
            error.invalid_char => try w.print("expected '{c}' not '{c}' at {f}", .{ self.expected, self.actual, pos }),
            error.invalid_char2 => try w.print("expected {s} not '{c}' at {f}", .{ self.text, self.actual, pos }),
            error.invalid_string => try w.print("expected '{s}' at {f}", .{ self.text, pos }),
            error.invalid_external_id => try w.print("invalid ExternalID at {f}", .{pos}),
            error.entity_resolver => try w.print("entity resolver failed at {f}: {s}", .{ pos, self.text }),
            error.invalid_comment => try w.print("comment at {f} contains '--'", .{pos}),
            error.invalid_character_data => try w.print("']]>' at {f} is not allowed inside a character data", .{pos}),
            error.unknown_token => try w.print("unknown token at {f}", .{pos}),
            error.unexpected_end_of_stream => try w.print("unexpected end of stream", .{}),
            else => try w.print("out of memory", .{}),
        }
    }
};

/// Records `err` at `pos` in `d` and returns it, so a failing site reads
/// `return fail(d, error.x, pos);`.
pub fn fail(d: *Diagnostic, err: Error, pos: TextPos) Error {
    d.err = err;
    d.pos = pos;
    return err;
}

/// Parsing options.
pub const ParsingOptions = struct {
    /// Allow DTD parsing. When `false`, XML with DTD is an error, even an
    /// empty one like `<!DOCTYPE root>`. Default: false.
    allow_dtd: bool = false,
    /// Maximum number of nodes to parse. Default: no limit.
    nodes_limit: u32 = std.math.maxInt(u32),
    /// Resolves external entities. Null: they are discarded.
    entity_resolver: ?EntityResolver = null,
};

/// Result of resolving an external entity: the content (null: the entity is
/// discarded) or an error message.
pub const ResolveResult = tokenizer.ResolveResult;

/// Function to resolve external entities, see `ResolveResult`. `context` is
/// passed back to `resolve`.
pub const EntityResolver = struct {
    context: *anyopaque,
    resolve: *const fn (context: *anyopaque, pub_id: ?[]const u8, uri: []const u8) ResolveResult,
};

/// A list of supported node types.
pub const NodeType = enum {
    /// The root node of the `Document`.
    root,
    /// An element node.
    element,
    /// A processing instruction.
    pi,
    /// A comment node.
    comment,
    /// A text node.
    text,
};

/// A processing instruction.
pub const PI = struct {
    target: []const u8,
    value: ?[]const u8,
};

/// A string that is either a slice of the input or a copy in the arena.
pub const StringStorage = union(enum) {
    /// A raw slice of the input string.
    borrowed: []const u8,
    /// A copy, owned by the document's arena.
    owned: []const u8,

    /// Creates a new owned string copied from `s`, in `arena`.
    pub fn newOwned(arena: Allocator, s: []const u8) Allocator.Error!StringStorage {
        return .{ .owned = try arena.dupe(u8, s) };
    }

    /// Returns a string slice.
    pub fn asStr(self: StringStorage) []const u8 {
        return switch (self) {
            .borrowed => |s| s,
            .owned => |s| s,
        };
    }

    pub fn eql(a: StringStorage, b: StringStorage) bool {
        return std.mem.eql(u8, a.asStr(), b.asStr());
    }
};

/// Index into `Namespaces.values`.
pub const NamespaceIdx = u16;

/// A namespace: a URI and its prefix.
pub const Namespace = struct {
    /// The prefix, or null for the default namespace.
    name: ?[]const u8,
    uri: []const u8,
};

/// The namespaces of a document. `values` is deduplicated; `tree_order` lists
/// the namespaces in the order they were declared, per element (see `ShortRange`).
pub const Namespaces = struct {
    values: []const Namespace = &.{},
    tree_order: []const NamespaceIdx = &.{},

    pub fn get(self: *const Namespaces, idx: NamespaceIdx) *const Namespace {
        return &self.values[idx];
    }
};

/// A short range: a start and an end index, both `u32`.
pub const ShortRange = struct {
    start: u32,
    end: u32,

    pub fn init(start: u32, end: u32) ShortRange {
        return .{ .start = start, .end = end };
    }

    pub fn toUrange(self: ShortRange) Range {
        return .{ .start = self.start, .end = self.end };
    }
};

/// A tag or attribute name with its namespace index already resolved.
pub const ExpandedNameIndexed = struct {
    namespace_idx: ?NamespaceIdx,
    local_name: []const u8,
};

/// A node ID: an index into the document's node list. `NodeId.init(0)` is the root.
pub const NodeId = struct {
    value: u32,

    pub fn init(id: u32) NodeId {
        return .{ .value = id };
    }

    /// Returns the `u32` representation of the `NodeId`.
    pub fn get(self: NodeId) u32 {
        return self.value;
    }

    /// Returns the `usize` representation of the `NodeId`.
    pub fn getUsize(self: NodeId) usize {
        return self.value;
    }

    pub fn eql(a: NodeId, b: NodeId) bool {
        return a.value == b.value;
    }
};

/// The kind of a node, with the data each kind has.
pub const NodeKind = union(enum) {
    root,
    element: struct {
        tag_name: ExpandedNameIndexed,
        attributes: ShortRange,
        namespaces: ShortRange,
    },
    pi: PI,
    comment: StringStorage,
    text: StringStorage,
};

/// What a node stores. Links are `NodeId`s, so `null` means no node.
pub const NodeData = struct {
    parent: ?NodeId = null,
    prev_sibling: ?NodeId = null,
    next_subtree: ?NodeId = null,
    last_child: ?NodeId = null,
    kind: NodeKind,
    range: Range,
};

/// An attribute as stored in the document.
pub const AttributeData = struct {
    name: ExpandedNameIndexed,
    value: StringStorage,
    range: Range,
    qname_len: u32,
    /// Includes any surrounding spaces.
    eq_len: u32,
};

/// An XML tree container.
///
/// A tree consists of `Node`s. Check the type of a node with `Node.nodeType()`.
/// There are only 5 types: root, element, PI, comment and text.
/// The XML declaration is skipped. CDATA becomes a text node as is.
pub const Document = struct {
    /// The original data. Required for `textPosAt`.
    text: []const u8,
    nodes: []const NodeData,
    attributes: []const AttributeData,
    namespaces: Namespaces,

    /// Parses the input XML string with default options.
    pub fn parse(arena: Allocator, text: []const u8) Error!Document {
        return parseWithOptions(arena, text, .{});
    }

    /// Parses the input XML string using the selected options.
    pub fn parseWithOptions(arena: Allocator, text: []const u8, opt: ParsingOptions) Error!Document {
        var diag: Diagnostic = .{};
        return parseWithDiagnostic(arena, text, opt, &diag);
    }

    /// Like `parseWithOptions`, but on error `diag` holds the details.
    pub fn parseWithDiagnostic(arena: Allocator, text: []const u8, opt: ParsingOptions, diag: *Diagnostic) Error!Document {
        return parser.parseDocument(arena, text, opt, diag);
    }

    /// Returns the root node.
    pub fn root(self: *const Document) Node {
        return .{
            .id = NodeId.init(0),
            .d = &self.nodes[0],
            .doc = self,
        };
    }

    /// Returns the node of the tree with the given NodeId.
    pub fn getNode(self: *const Document, id: NodeId) ?Node {
        if (id.getUsize() >= self.nodes.len) return null;
        return .{
            .id = id,
            .d = &self.nodes[id.getUsize()],
            .doc = self,
        };
    }

    /// Returns the root element of the document. The root element always exists.
    pub fn rootElement(self: *const Document) Node {
        return self.root().firstElementChild().?;
    }

    /// Returns an iterator over document's descendant nodes.
    pub fn descendants(self: *const Document) Descendants {
        return self.root().descendants();
    }

    /// Calculates `TextPos` in the original document from position in bytes.
    /// This operation is expensive.
    pub fn textPosAt(self: *const Document, pos: usize) TextPos {
        return tokenizer.genTextPosAt(self.text, @min(pos, self.text.len));
    }

    /// Returns the input text of the original document.
    pub fn inputText(self: *const Document) []const u8 {
        return self.text;
    }
};

/// The kind of an axis iterator step.
pub const AxisStep = *const fn (Node) ?Node;

/// A node in a document. Its fields are public: `id`, `doc` and `d`.
///
/// Order: nodes of one document are in document order (`order`).
pub const Node = struct {
    /// Node's ID.
    id: NodeId,
    /// The tree containing the node.
    doc: *const Document,
    /// Node's data.
    d: *const NodeData,

    pub fn eql(a: Node, b: Node) bool {
        return a.id.eql(b.id) and a.doc == b.doc;
    }

    /// Document order between two nodes of the same document.
    pub fn order(a: Node, b: Node) std.math.Order {
        const ia = a.id.get();
        const ib = b.id.get();
        if (ia != ib) return std.math.order(ia, ib);
        return std.math.order(@intFromPtr(a.doc), @intFromPtr(b.doc));
    }

    /// Returns node's type.
    pub fn nodeType(self: Node) NodeType {
        return switch (self.d.kind) {
            .root => .root,
            .element => .element,
            .pi => .pi,
            .comment => .comment,
            .text => .text,
        };
    }

    /// Checks that node is a root node.
    pub fn isRoot(self: Node) bool {
        return self.nodeType() == .root;
    }

    /// Checks that node is an element node.
    pub fn isElement(self: Node) bool {
        return self.nodeType() == .element;
    }

    /// Checks that node is a processing instruction node.
    pub fn isPi(self: Node) bool {
        return self.nodeType() == .pi;
    }

    /// Checks that node is a comment node.
    pub fn isComment(self: Node) bool {
        return self.nodeType() == .comment;
    }

    /// Checks that node is a text node.
    pub fn isText(self: Node) bool {
        return self.nodeType() == .text;
    }

    /// Returns node's document.
    pub fn document(self: Node) *const Document {
        return self.doc;
    }

    /// Returns node's tag name. Empty with no namespace if the node is not an element.
    pub fn tagName(self: Node) ExpandedName {
        return switch (self.d.kind) {
            .element => |e| expandedNameOf(self.doc, e.tag_name),
            else => .{ .namespace = null, .name = "" },
        };
    }

    /// Checks that node has a specified tag name. `name` is a `[]const u8`,
    /// a `.{ namespace, name }` tuple, or an `ExpandedName`.
    pub fn hasTagName(self: Node, name: anytype) bool {
        const want = expandedNameFrom(name);
        return switch (self.d.kind) {
            .element => |e| if (want.namespace != null)
                expandedNameOf(self.doc, e.tag_name).eql(want)
            else
                std.mem.eql(u8, e.tag_name.local_name, want.name),
            else => false,
        };
    }

    /// Returns node's default namespace URI.
    pub fn defaultNamespace(self: Node) ?[]const u8 {
        var it = self.namespaces();
        while (it.next()) |ns| {
            if (ns.name == null) return ns.uri;
        }
        return null;
    }

    /// Returns a prefix for a given namespace URI.
    pub fn lookupPrefix(self: Node, uri: []const u8) ?[]const u8 {
        if (std.mem.eql(u8, uri, NS_XML_URI)) {
            return NS_XML_PREFIX;
        }

        var it = self.namespaces();
        while (it.next()) |ns| {
            if (std.mem.eql(u8, ns.uri, uri)) return ns.name;
        }
        return null;
    }

    /// Returns an URI for a given prefix (`null`: the default namespace).
    pub fn lookupNamespaceUri(self: Node, prefix: ?[]const u8) ?[]const u8 {
        var it = self.namespaces();
        while (it.next()) |ns| {
            if (optStrEql(ns.name, prefix)) return ns.uri;
        }
        return null;
    }

    /// Returns element's attribute value. `name` as in `hasTagName`.
    pub fn attribute(self: Node, name: anytype) ?[]const u8 {
        const a = self.attributeNode(name) orelse return null;
        return a.value();
    }

    /// Returns element's attribute object.
    pub fn attributeNode(self: Node, name: anytype) ?Attribute {
        const want = expandedNameFrom(name);
        var it = self.attributes();
        while (it.next()) |a| {
            if (want.namespace != null) {
                if (expandedNameOf(self.doc, a.data.name).eql(want)) return a;
            } else {
                if (std.mem.eql(u8, a.data.name.local_name, want.name)) return a;
            }
        }
        return null;
    }

    /// Checks that element has a specified attribute.
    pub fn hasAttribute(self: Node, name: anytype) bool {
        return self.attributeNode(name) != null;
    }

    /// Returns element's attributes.
    pub fn attributes(self: Node) Attributes {
        return Attributes.init(self);
    }

    /// Returns element's namespaces.
    pub fn namespaces(self: Node) NamespaceIter {
        const list: []const NamespaceIdx = switch (self.d.kind) {
            .element => |e| self.doc.namespaces.tree_order[e.namespaces.start..e.namespaces.end],
            else => &.{},
        };
        return .{ .doc = self.doc, .namespaces = list };
    }

    /// Returns node's text.
    ///
    /// - for an element will return a first text child
    /// - for a comment will return a self text
    /// - for a text node will return a self text
    pub fn text(self: Node) ?[]const u8 {
        const s = self.textStorage() orelse return null;
        return s.asStr();
    }

    /// Returns node's text storage.
    pub fn textStorage(self: Node) ?StringStorage {
        return switch (self.d.kind) {
            .element => blk: {
                const child = self.firstChild() orelse break :blk null;
                if (!child.isText()) break :blk null;
                break :blk switch (self.doc.nodes[child.id.getUsize()].kind) {
                    .text => |t| t,
                    else => null,
                };
            },
            .comment => |t| t,
            .text => |t| t,
            else => null,
        };
    }

    /// Returns element's tail text.
    pub fn tail(self: Node) ?[]const u8 {
        const s = self.tailStorage() orelse return null;
        return s.asStr();
    }

    /// Returns element's tail text storage.
    pub fn tailStorage(self: Node) ?StringStorage {
        if (!self.isElement()) return null;

        const sib = self.nextSibling() orelse return null;
        return switch (self.doc.nodes[sib.id.getUsize()].kind) {
            .text => |t| t,
            else => null,
        };
    }

    /// Returns node as Processing Instruction.
    pub fn pi(self: Node) ?PI {
        return switch (self.d.kind) {
            .pi => |p| p,
            else => null,
        };
    }

    /// Returns the parent of this node.
    pub fn parent(self: Node) ?Node {
        const id = self.d.parent orelse return null;
        return self.doc.getNode(id);
    }

    /// Returns the parent element of this node.
    pub fn parentElement(self: Node) ?Node {
        var it = self.ancestors();
        _ = it.next();
        while (it.next()) |n| {
            if (n.isElement()) return n;
        }
        return null;
    }

    /// Returns the previous sibling of this node.
    pub fn prevSibling(self: Node) ?Node {
        const id = self.d.prev_sibling orelse return null;
        return self.doc.getNode(id);
    }

    /// Returns the previous sibling element of this node.
    pub fn prevSiblingElement(self: Node) ?Node {
        var it = self.prevSiblings();
        _ = it.next();
        while (it.next()) |n| {
            if (n.isElement()) return n;
        }
        return null;
    }

    /// Returns the next sibling of this node.
    pub fn nextSibling(self: Node) ?Node {
        const sub = self.d.next_subtree orelse return null;
        const node = self.doc.getNode(sub) orelse return null;
        const possibly_self = node.d.prev_sibling orelse return null;
        if (possibly_self.eql(self.id)) return node;
        return null;
    }

    /// Returns the next sibling element of this node.
    pub fn nextSiblingElement(self: Node) ?Node {
        var it = self.nextSiblings();
        _ = it.next();
        while (it.next()) |n| {
            if (n.isElement()) return n;
        }
        return null;
    }

    /// Returns the first child of this node.
    pub fn firstChild(self: Node) ?Node {
        // The first child, if any, is always stored right after its parent.
        if (self.d.last_child == null) return null;
        return self.doc.getNode(NodeId.init(self.id.get() + 1));
    }

    /// Returns the first element child of this node.
    pub fn firstElementChild(self: Node) ?Node {
        var it = self.children();
        while (it.next()) |n| {
            if (n.isElement()) return n;
        }
        return null;
    }

    /// Returns the last child of this node.
    pub fn lastChild(self: Node) ?Node {
        const id = self.d.last_child orelse return null;
        return self.doc.getNode(id);
    }

    /// Returns the last element child of this node.
    pub fn lastElementChild(self: Node) ?Node {
        var it = self.children();
        while (it.nextBack()) |n| {
            if (n.isElement()) return n;
        }
        return null;
    }

    /// Returns true if this node has siblings.
    pub fn hasSiblings(self: Node) bool {
        return self.d.prev_sibling != null or self.nextSibling() != null;
    }

    /// Returns true if this node has children.
    pub fn hasChildren(self: Node) bool {
        return self.d.last_child != null;
    }

    /// Returns an iterator over ancestor nodes starting at this node.
    pub fn ancestors(self: Node) AxisIter {
        return .{ .node = self, .step = Node.parent };
    }

    /// Returns an iterator over previous sibling nodes starting at this node.
    pub fn prevSiblings(self: Node) AxisIter {
        return .{ .node = self, .step = Node.prevSibling };
    }

    /// Returns an iterator over next sibling nodes starting at this node.
    pub fn nextSiblings(self: Node) AxisIter {
        return .{ .node = self, .step = Node.nextSibling };
    }

    /// Returns an iterator over first children nodes starting at this node.
    pub fn firstChildren(self: Node) AxisIter {
        return .{ .node = self, .step = Node.firstChild };
    }

    /// Returns an iterator over last children nodes starting at this node.
    pub fn lastChildren(self: Node) AxisIter {
        return .{ .node = self, .step = Node.lastChild };
    }

    /// Returns an iterator over children nodes.
    pub fn children(self: Node) Children {
        return .{ .front = self.firstChild(), .back = self.lastChild() };
    }

    /// Returns an iterator over this node and its descendants.
    pub fn descendants(self: Node) Descendants {
        return Descendants.init(self);
    }

    /// Returns node's range in bytes in the original document.
    pub fn range(self: Node) Range {
        return self.d.range;
    }
};

/// The name of an element or attribute: a namespace URI and a local name.
pub const ExpandedName = struct {
    namespace: ?[]const u8,
    name: []const u8,

    /// Create a new instance from static data.
    pub fn fromStatic(uri: []const u8, name: []const u8) ExpandedName {
        return .{ .namespace = uri, .name = name };
    }

    pub fn eql(a: ExpandedName, b: ExpandedName) bool {
        return optStrEql(a.namespace, b.namespace) and std.mem.eql(u8, a.name, b.name);
    }

    pub fn format(self: ExpandedName, w: *std.Io.Writer) std.Io.Writer.Error!void {
        if (self.namespace) |ns| {
            try w.print("{{{s}}}{s}", .{ ns, self.name });
        } else {
            try w.print("{s}", .{self.name});
        }
    }
};

fn expandedNameOf(doc: *const Document, e: ExpandedNameIndexed) ExpandedName {
    return .{
        .namespace = if (e.namespace_idx) |idx| doc.namespaces.get(idx).uri else null,
        .name = e.local_name,
    };
}

/// Converts a name argument to an `ExpandedName`. Accepts `ExpandedName`,
/// `[]const u8` (no namespace) and a `.{ namespace, name }` tuple.
fn expandedNameFrom(name: anytype) ExpandedName {
    const T = @TypeOf(name);
    if (T == ExpandedName) return name;
    switch (@typeInfo(T)) {
        .@"struct" => |info| {
            if (info.is_tuple) {
                return .{ .namespace = name[0], .name = name[1] };
            }
        },
        else => {},
    }
    return .{ .namespace = null, .name = name };
}

fn optStrEql(a: ?[]const u8, b: ?[]const u8) bool {
    if (a == null or b == null) return a == null and b == null;
    return std.mem.eql(u8, a.?, b.?);
}

/// An attribute.
pub const Attribute = struct {
    doc: *const Document,
    data: *const AttributeData,

    /// Returns attribute's namespace URI.
    pub fn namespace(self: Attribute) ?[]const u8 {
        const idx = self.data.name.namespace_idx orelse return null;
        return self.doc.namespaces.get(idx).uri;
    }

    /// Returns attribute's name (the local name).
    pub fn name(self: Attribute) []const u8 {
        return self.data.name.local_name;
    }

    /// Returns attribute's value.
    pub fn value(self: Attribute) []const u8 {
        return self.data.value.asStr();
    }

    /// Returns attribute's value storage.
    pub fn valueStorage(self: Attribute) StringStorage {
        return self.data.value;
    }

    /// Returns attribute's range in bytes in the original document.
    pub fn range(self: Attribute) Range {
        return self.data.range;
    }

    /// Returns attribute's qname's range in bytes in the original document.
    pub fn rangeQname(self: Attribute) Range {
        return .{ .start = self.data.range.start, .end = self.data.range.start + self.data.qname_len };
    }

    /// Returns attribute's value's range, excluding the surrounding quotes.
    pub fn rangeValue(self: Attribute) Range {
        // +1 on start and -1 on end are to exclude the quotes around the value.
        const start = self.data.range.start + self.data.qname_len + self.data.eq_len + 1;
        const end = self.data.range.end - 1;
        return .{ .start = start, .end = end };
    }

    pub fn eql(a: Attribute, b: Attribute) bool {
        return expandedNameOf(a.doc, a.data.name).eql(expandedNameOf(b.doc, b.data.name)) and
            a.data.value.eql(b.data.value);
    }
};

/// Iterator over a node's attributes.
pub const Attributes = struct {
    doc: *const Document,
    attrs: []const AttributeData,
    front: usize,
    back: usize,

    fn init(node: Node) Attributes {
        const list: []const AttributeData = switch (node.d.kind) {
            .element => |e| node.doc.attributes[e.attributes.start..e.attributes.end],
            else => &.{},
        };
        return .{ .doc = node.doc, .attrs = list, .front = 0, .back = list.len };
    }

    pub fn next(self: *Attributes) ?Attribute {
        if (self.front >= self.back) return null;
        const data = &self.attrs[self.front];
        self.front += 1;
        return .{ .doc = self.doc, .data = data };
    }

    pub fn nextBack(self: *Attributes) ?Attribute {
        if (self.front >= self.back) return null;
        self.back -= 1;
        return .{ .doc = self.doc, .data = &self.attrs[self.back] };
    }

    /// Skips `n` attributes, then returns the next.
    pub fn nth(self: *Attributes, n: usize) ?Attribute {
        var i: usize = 0;
        while (i < n) : (i += 1) {
            _ = self.next() orelse return null;
        }
        return self.next();
    }

    /// Number of attributes left.
    pub fn len(self: *const Attributes) usize {
        return self.back - self.front;
    }
};

/// Iterator over a node along an axis.
pub const AxisIter = struct {
    node: ?Node,
    step: AxisStep,

    pub fn next(self: *AxisIter) ?Node {
        const node = self.node;
        self.node = if (node) |n| self.step(n) else null;
        return node;
    }
};

/// Iterator over children.
pub const Children = struct {
    front: ?Node,
    back: ?Node,

    pub fn next(self: *Children) ?Node {
        if (optNodeEql(self.front, self.back)) {
            const node = self.front;
            self.front = null;
            self.back = null;
            return node;
        }
        const node = self.front;
        self.front = if (node) |n| n.nextSibling() else null;
        return node;
    }

    pub fn nextBack(self: *Children) ?Node {
        if (optNodeEql(self.back, self.front)) {
            const node = self.back;
            self.front = null;
            self.back = null;
            return node;
        }
        const node = self.back;
        self.back = if (node) |n| n.prevSibling() else null;
        return node;
    }
};

fn optNodeEql(a: ?Node, b: ?Node) bool {
    if (a == null or b == null) return a == null and b == null;
    return a.?.eql(b.?);
}

/// Iterator over a node and its descendants.
pub const Descendants = struct {
    doc: *const Document,
    /// Index of the node the iterator started from.
    from: usize,
    /// Relative to `from`: the nodes still to yield are `front..back`.
    front: usize,
    back: usize,

    fn init(start: Node) Descendants {
        const from = start.id.getUsize();
        const until = if (start.d.next_subtree) |sub| sub.getUsize() else start.doc.nodes.len;
        return .{ .doc = start.doc, .from = from, .front = 0, .back = until - from };
    }

    pub fn next(self: *Descendants) ?Node {
        if (self.front >= self.back) return null;
        const idx = self.front;
        self.front += 1;
        return self.nodeAt(idx);
    }

    pub fn nextBack(self: *Descendants) ?Node {
        if (self.front >= self.back) return null;
        self.back -= 1;
        return self.nodeAt(self.back);
    }

    /// Skips `n` nodes, then returns the next.
    pub fn nth(self: *Descendants, n: usize) ?Node {
        var i: usize = 0;
        while (i < n) : (i += 1) {
            _ = self.next() orelse return null;
        }
        return self.next();
    }

    fn nodeAt(self: *const Descendants, rel: usize) Node {
        const abs = self.from + rel;
        return .{
            .id = NodeId.init(@intCast(abs)),
            .d = &self.doc.nodes[abs],
            .doc = self.doc,
        };
    }
};

/// Iterator over the namespaces attached to a node.
pub const NamespaceIter = struct {
    doc: *const Document,
    namespaces: []const NamespaceIdx,
    front: usize = 0,

    pub fn next(self: *NamespaceIter) ?*const Namespace {
        if (self.front >= self.namespaces.len) return null;
        const idx = self.namespaces[self.front];
        self.front += 1;
        return self.doc.namespaces.get(idx);
    }

    pub fn nth(self: *NamespaceIter, n: usize) ?*const Namespace {
        var i: usize = 0;
        while (i < n) : (i += 1) {
            _ = self.next() orelse return null;
        }
        return self.next();
    }
};

test "document basics" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const doc = try Document.parse(arena, "<e/>");
    try std.testing.expect(doc.root().isRoot());
    try std.testing.expect(doc.root().firstChild().?.hasTagName("e"));
    try std.testing.expect(doc.rootElement().hasTagName("e"));
    try std.testing.expectEqual(@as(usize, 2), countDescendants(doc.root()));
}

fn countDescendants(n: Node) usize {
    var it = n.descendants();
    var count: usize = 0;
    while (it.next()) |_| count += 1;
    return count;
}

test {
    _ = tokenizer;
    _ = parser;
}
