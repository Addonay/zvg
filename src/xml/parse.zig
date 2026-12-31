//! Port of roxmltree/src/parse.rs. Turns the tokens of `tokenizer.zig` into
//! the node and attribute lists of a `Document`: namespaces, entities (with
//! the loop and expansion limits), attribute value normalisation and the
//! `nodes_limit`.

const std = @import("std");
const xml = @import("../xml.zig");
const tok = @import("tokenizer.zig");

const Allocator = std.mem.Allocator;
const Error = xml.Error;
const Diagnostic = xml.Diagnostic;
const TextPos = xml.TextPos;
const Range = xml.Range;
const StringStorage = xml.StringStorage;
const NodeId = xml.NodeId;
const NodeData = xml.NodeData;
const NodeKind = xml.NodeKind;
const AttributeData = xml.AttributeData;
const ExpandedNameIndexed = xml.ExpandedNameIndexed;
const NamespaceIdx = xml.NamespaceIdx;
const Namespace = xml.Namespace;
const ShortRange = xml.ShortRange;
const Token = tok.Token;
const Stream = tok.Stream;
const StrSpan = tok.StrSpan;
const ElementEnd = tok.ElementEnd;
const Reference = tok.Reference;

const TempAttributeData = struct {
    prefix: []const u8,
    local: []const u8,
    value: StringStorage,
    range: Range,
    qname_len: u32,
    eq_len: u32,
};

const Entity = struct {
    name: []const u8,
    value: StrSpan,
};

const TagNameSpan = struct {
    prefix: []const u8,
    name: []const u8,
    pos: usize,
    prefix_pos: usize,

    fn newNull() TagNameSpan {
        return .{ .prefix = "", .name = "", .pos = 0, .prefix_pos = 0 };
    }
};

/// Parse-time namespace table: deduplicated values, plus the order in which
/// each element declares them.
const NamespacesBuilder = struct {
    /// Deduplicated namespace values used throughout the document.
    values: std.ArrayList(Namespace) = .empty,
    /// Indices into `values` in tree order as the document is parsed.
    tree_order: std.ArrayList(NamespaceIdx) = .empty,
    /// Indices into `values` sorted by value, used for deduplication.
    sorted_order: std.ArrayList(NamespaceIdx) = .empty,

    fn pushNs(self: *NamespacesBuilder, arena: Allocator, diag: *Diagnostic, name: ?[]const u8, uri: []const u8) Error!void {
        // Binary search over `sorted_order` by (name, uri).
        var lo: usize = 0;
        var hi: usize = self.sorted_order.items.len;
        var found: ?NamespaceIdx = null;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            const cur = self.values.items[self.sorted_order.items[mid]];
            switch (compareNs(cur.name, cur.uri, name, uri)) {
                .lt => lo = mid + 1,
                .gt => hi = mid,
                .eq => {
                    found = self.sorted_order.items[mid];
                    break;
                },
            }
        }

        const idx: NamespaceIdx = if (found) |f| f else blk: {
            if (self.values.items.len > std.math.maxInt(u16)) {
                return xml.fail(diag, error.namespaces_limit_reached, .{ .row = 1, .col = 1 });
            }
            const new_idx: NamespaceIdx = @intCast(self.values.items.len);
            try self.values.append(arena, .{ .name = name, .uri = uri });
            try self.sorted_order.insert(arena, lo, new_idx);
            break :blk new_idx;
        };

        try self.tree_order.append(arena, idx);
    }

    /// Repeats the namespace at `tree_idx` for the current element.
    fn pushRef(self: *NamespacesBuilder, arena: Allocator, tree_idx: usize) Error!void {
        const idx = self.tree_order.items[tree_idx];
        try self.tree_order.append(arena, idx);
    }

    fn exists(self: *const NamespacesBuilder, range: Range, prefix: ?[]const u8) bool {
        for (self.tree_order.items[range.start..range.end]) |idx| {
            if (optStrEql(self.values.items[idx].name, prefix)) return true;
        }
        return false;
    }

    fn get(self: *const NamespacesBuilder, idx: NamespaceIdx) *const Namespace {
        return &self.values.items[idx];
    }
};

fn compareNs(a_name: ?[]const u8, a_uri: []const u8, b_name: ?[]const u8, b_uri: []const u8) std.math.Order {
    // `Option<&str>` orders `None` before `Some`, then the strings.
    if (a_name == null or b_name == null) {
        if (a_name == null and b_name == null) return std.mem.order(u8, a_uri, b_uri);
        if (a_name == null) return .lt;
        return .gt;
    }
    const name_order = std.mem.order(u8, a_name.?, b_name.?);
    if (name_order != .eq) return name_order;
    return std.mem.order(u8, a_uri, b_uri);
}

fn optStrEql(a: ?[]const u8, b: ?[]const u8) bool {
    if (a == null or b == null) return a == null and b == null;
    return std.mem.eql(u8, a.?, b.?);
}

/// An entity loop detector.
///
/// Limits:
/// - Entities depth is 10.
/// - Maximum number of entity references per entity reference is 255.
const LoopDetector = struct {
    /// References depth.
    depth: u8 = 0,
    /// Number of references resolved by the root reference.
    references: u8 = 0,

    fn incDepth(self: *LoopDetector, stream: *const Stream, diag: *Diagnostic) Error!void {
        if (self.depth < 10) {
            self.depth += 1;
            return;
        }
        return xml.fail(diag, error.entity_reference_loop, stream.genTextPos());
    }

    fn decDepth(self: *LoopDetector) void {
        if (self.depth > 0) {
            self.depth -= 1;
        }

        // Reset references count after reaching zero depth.
        if (self.depth == 0) {
            self.references = 0;
        }
    }

    fn incReferences(self: *LoopDetector, stream: *const Stream, diag: *Diagnostic) Error!void {
        // Allow infinite amount of references at zero depth.
        if (self.depth == 0) return;

        if (self.references == std.math.maxInt(u8)) {
            return xml.fail(diag, error.entity_reference_loop, stream.genTextPos());
        }

        self.references += 1;
    }
};

/// A growing byte buffer for text and attribute values.
const TextBuffer = struct {
    buffer: std.ArrayList(u8) = .empty,

    fn pushRaw(self: *TextBuffer, arena: Allocator, c: u8) Error!void {
        try self.buffer.append(arena, c);
    }

    fn pushFromAttr(self: *TextBuffer, arena: Allocator, current_in: u8, next: ?u8) Error!void {
        var current = current_in;
        // \r in \r\n should be ignored.
        if (current == '\r' and next == @as(?u8, '\n')) return;

        // \n, \r and \t should be converted into spaces.
        current = switch (current) {
            '\n', '\r', '\t' => ' ',
            else => current,
        };

        try self.buffer.append(arena, current);
    }

    /// Translate \r\n and any \r that is not followed by \n into a single \n character.
    ///
    /// https://www.w3.org/TR/xml/#sec-line-ends
    fn pushFromText(self: *TextBuffer, arena: Allocator, c: u8, at_end: bool) Error!void {
        const items = self.buffer.items;
        if (items.len != 0 and items[items.len - 1] == '\r') {
            items[items.len - 1] = '\n';

            if (at_end and c == '\r') {
                try self.buffer.append(arena, '\n');
            } else if (c != '\n') {
                try self.buffer.append(arena, c);
            }
        } else if (at_end and c == '\r') {
            try self.buffer.append(arena, '\n');
        } else {
            try self.buffer.append(arena, c);
        }
    }

    fn clear(self: *TextBuffer) void {
        self.buffer.clearRetainingCapacity();
    }

    fn isEmpty(self: *const TextBuffer) bool {
        return self.buffer.items.len == 0;
    }

    /// Takes the content out as an arena slice; the buffer is left empty.
    fn finish(self: *TextBuffer, arena: Allocator) Error![]const u8 {
        return self.buffer.toOwnedSlice(arena);
    }
};

const NextChunk = union(enum) {
    byte: u8,
    char: u21,
    text: StrSpan,
};

const Context = struct {
    arena: Allocator,
    index: Allocator,
    text: []const u8,
    diag: *Diagnostic,
    opt: xml.ParsingOptions,
    namespace_start_idx: usize,
    current_attributes: std.ArrayList(TempAttributeData) = .empty,
    awaiting_subtree: std.ArrayList(NodeId) = .empty,
    parent_prefixes: std.ArrayList([]const u8) = .empty,
    entities: std.ArrayList(Entity) = .empty,
    after_text: std.ArrayList([]const u8) = .empty,
    parent_id: NodeId,
    tag_name: TagNameSpan,
    loop_detector: LoopDetector = .{},
    nodes: std.ArrayList(NodeData) = .empty,
    attributes: std.ArrayList(AttributeData) = .empty,
    namespaces: NamespacesBuilder = .{},

    fn textPos(self: *const Context, pos: usize) TextPos {
        return tok.genTextPosAt(self.text, @min(pos, self.text.len));
    }

    fn appendNode(self: *Context, kind: NodeKind, range: Range) Error!NodeId {
        if (self.nodes.items.len >= self.opt.nodes_limit) {
            return xml.fail(self.diag, error.nodes_limit_reached, .{ .row = 1, .col = 1 });
        }

        const new_child_id = NodeId.init(@intCast(self.nodes.items.len));

        const appending_element = std.meta.activeTag(kind) == .element;
        try self.nodes.append(self.index, .{
            .parent = self.parent_id,
            .prev_sibling = null,
            .next_subtree = null,
            .last_child = null,
            .kind = kind,
            .range = range,
        });

        const last_child_id = self.nodes.items[self.parent_id.getUsize()].last_child;
        self.nodes.items[new_child_id.getUsize()].prev_sibling = last_child_id;
        self.nodes.items[self.parent_id.getUsize()].last_child = new_child_id;

        for (self.awaiting_subtree.items) |id| {
            self.nodes.items[id.getUsize()].next_subtree = new_child_id;
        }
        self.awaiting_subtree.clearRetainingCapacity();

        if (!appending_element) {
            try self.awaiting_subtree.append(self.index, NodeId.init(@intCast(self.nodes.items.len - 1)));
        }

        return new_child_id;
    }

    /// `owned`: `text` is already a copy in the arena. Otherwise it borrows the input.
    fn appendText(self: *Context, text: []const u8, owned: bool, range: Range) Error!void {
        if (self.after_text.items.len == 0) {
            const storage: StringStorage = if (owned) .{ .owned = text } else .{ .borrowed = text };
            _ = try self.appendNode(.{ .text = storage }, range);
        }

        try self.after_text.append(self.index, text);
    }

    fn mergeText(self: *Context) Error!void {
        const joined = try std.mem.join(self.arena, "", self.after_text.items);
        const node = &self.nodes.items[self.nodes.items.len - 1];
        switch (node.kind) {
            // The last node is the text node that `appendText` just created.
            .text => node.kind = .{ .text = .{ .owned = joined } },
            else => unreachable,
        }
    }

    fn resetAfterText(self: *Context) Error!void {
        if (self.after_text.items.len == 0) return;

        if (self.after_text.items.len > 1) {
            try self.mergeText();
        }

        self.after_text.clearRetainingCapacity();
    }

    fn resolveNamespaces(self: *Context) Error!ShortRange {
        if (elementNamespaces(self.nodes.items[self.parent_id.getUsize()].kind)) |parent_ns| {
            if (self.namespace_start_idx == self.namespaces.tree_order.items.len) {
                return parent_ns;
            }

            // An inherited binding is shadowed only by the element's own
            // declarations. Those have distinct prefixes (a repeated `xmlns`
            // or `xmlns:p` is an error), and so do the parent's bindings,
            // so the ones copied here need not be searched again.
            const own_ns: Range = .{ .start = self.namespace_start_idx, .end = self.namespaces.tree_order.items.len };
            var i: usize = parent_ns.start;
            while (i < parent_ns.end) : (i += 1) {
                const name = self.namespaces.get(self.namespaces.tree_order.items[i]).name;
                if (!self.namespaces.exists(own_ns, name)) {
                    try self.namespaces.pushRef(self.arena, i);
                }
            }
        }

        return ShortRange.init(@intCast(self.namespace_start_idx), @intCast(self.namespaces.tree_order.items.len));
    }

    fn resolveAttributes(self: *Context, namespaces: ShortRange) Error!ShortRange {
        if (self.current_attributes.items.len == 0) {
            return ShortRange.init(0, 0);
        }

        // Duplicate-attribute checks are O(n²) in the current element's
        // attributes. Cap one element at u16::MAX so a huge attribute list
        // cannot turn into a parse DoS. The document-wide list still uses u32.
        if (self.current_attributes.items.len > std.math.maxInt(u16) or
            self.attributes.items.len + self.current_attributes.items.len >= std.math.maxInt(u32))
        {
            return xml.fail(self.diag, error.attributes_limit_reached, .{ .row = 1, .col = 1 });
        }

        const start_idx = self.attributes.items.len;

        for (self.current_attributes.items) |attr| {
            const namespace_idx: ?NamespaceIdx = if (std.mem.eql(u8, attr.prefix, xml.NS_XML_PREFIX))
                // The prefix 'xml' is by definition bound to the namespace name
                // http://www.w3.org/XML/1998/namespace. This namespace is added
                // to the document on creation and is always element 0.
                0
            else if (attr.prefix.len == 0)
                // 'The namespace name for an unprefixed attribute name
                // always has no value.'
                null
            else
                try self.getNsIdxByPrefix(namespaces, attr.range.start, attr.prefix);

            const attr_name = ExpandedNameIndexed{
                .namespace_idx = namespace_idx,
                .local_name = attr.local,
            };

            // Check for duplicated attributes. Local names are compared first,
            // so a long namespace URI isn't compared for every pair.
            for (self.attributes.items[start_idx..]) |other| {
                if (std.mem.eql(u8, other.name.local_name, attr_name.local_name) and
                    self.expandedEql(other.name, attr_name))
                {
                    self.diag.text = attr.local;
                    return xml.fail(self.diag, error.duplicated_attribute, self.textPos(attr.range.start));
                }
            }

            try self.attributes.append(self.index, .{
                .name = attr_name,
                .value = attr.value,
                .range = attr.range,
                .qname_len = attr.qname_len,
                .eq_len = attr.eq_len,
            });
        }
        self.current_attributes.clearRetainingCapacity();

        return ShortRange.init(@intCast(start_idx), @intCast(self.attributes.items.len));
    }

    /// Compares two indexed names by their namespace URI and local name.
    fn expandedEql(self: *const Context, a: ExpandedNameIndexed, b: ExpandedNameIndexed) bool {
        const a_uri: ?[]const u8 = if (a.namespace_idx) |i| self.namespaces.get(i).uri else null;
        const b_uri: ?[]const u8 = if (b.namespace_idx) |i| self.namespaces.get(i).uri else null;
        return optStrEql(a_uri, b_uri) and std.mem.eql(u8, a.local_name, b.local_name);
    }

    fn getNsIdxByPrefix(self: *Context, namespaces: ShortRange, prefix_pos: usize, prefix: []const u8) Error!?NamespaceIdx {
        // Prefix CAN be empty when the default namespace was defined.
        //
        // Example:
        // <e xmlns='http://www.w3.org'/>
        const prefix_opt: ?[]const u8 = if (prefix.len == 0) null else prefix;

        for (self.namespaces.tree_order.items[namespaces.start..namespaces.end]) |idx| {
            if (optStrEql(self.namespaces.get(idx).name, prefix_opt)) return idx;
        }

        if (prefix.len != 0) {
            // If an URI was not found and prefix IS NOT empty than
            // we have an unknown namespace.
            //
            // Example:
            // <e random:a='b'/>
            self.diag.text = prefix;
            return xml.fail(self.diag, error.unknown_namespace, self.textPos(prefix_pos));
        }

        // If an URI was not found and prefix IS empty than
        // an element or an attribute doesn't have a namespace.
        //
        // Example:
        // <e a='b'/>
        return null;
    }

    fn incReferences(self: *Context, stream: *const Stream) Error!void {
        try self.loop_detector.incReferences(stream, self.diag);
    }

    fn incDepth(self: *Context, stream: *const Stream) Error!void {
        try self.loop_detector.incDepth(stream, self.diag);
    }

    /// Entity content and attribute values are normalised with this resolver.
    pub fn resolveEntity(self: *Context, pub_id: ?[]const u8, uri: []const u8) xml.ResolveResult {
        if (self.opt.entity_resolver) |r| {
            return r.resolve(r.context, pub_id, uri);
        }
        return .{ .ok = null };
    }

    /// The `XmlEvents::token` of roxmltree.
    pub fn token(self: *Context, t: Token) Error!void {
        switch (t) {
            .processing_instruction => |p| {
                try self.resetAfterText();
                _ = try self.appendNode(.{ .pi = .{ .target = p.target, .value = p.value } }, p.range);
            },
            .comment => |c| {
                try self.resetAfterText();
                _ = try self.appendNode(.{ .comment = .{ .borrowed = c.text } }, c.range);
            },
            .entity_declaration => |e| {
                try self.entities.append(self.index, .{ .name = e.name, .value = e.definition });
            },
            .element_start => |e| {
                try self.resetAfterText();

                if (std.mem.eql(u8, e.prefix, xml.XMLNS)) {
                    return xml.fail(self.diag, error.invalid_element_name_prefix, self.textPos(e.start + 1));
                }

                self.tag_name = .{
                    .prefix = e.prefix,
                    .name = e.local,
                    .pos = e.start,
                    .prefix_pos = e.start + 1,
                };
            },
            .attribute => |a| {
                try self.processAttribute(a.range, a.qname_len, a.eq_len, a.prefix, a.local, a.value);
            },
            .element_end => |e| {
                try self.resetAfterText();
                try self.processElement(e.end, e.range);
            },
            .text => |t2| {
                try self.processText(t2.text, t2.range);
            },
            .cdata => |c| {
                try self.processCdata(c.text, c.range);
            },
        }
    }

    fn processAttribute(
        self: *Context,
        range: Range,
        qname_len: u32,
        eq_len: u32,
        prefix: []const u8,
        local: []const u8,
        value_span: StrSpan,
    ) Error!void {
        const value = try self.normalizeAttribute(value_span);
        const value_str = value.asStr();

        if (std.mem.eql(u8, prefix, xml.XMLNS)) {
            // The xmlns namespace MUST NOT be declared as the default namespace.
            if (std.mem.eql(u8, value_str, xml.NS_XMLNS_URI)) {
                return xml.fail(self.diag, error.unexpected_xmlns_uri, self.textPos(range.start));
            }

            const is_xml_ns_uri = std.mem.eql(u8, value_str, xml.NS_XML_URI);

            // The prefix 'xml' is by definition bound to the namespace name
            // http://www.w3.org/XML/1998/namespace.
            // It MUST NOT be bound to any other namespace name.
            if (std.mem.eql(u8, local, xml.NS_XML_PREFIX)) {
                if (!is_xml_ns_uri) {
                    return xml.fail(self.diag, error.invalid_xml_prefix_uri, self.textPos(range.start));
                }
            } else {
                // The xml namespace MUST NOT be bound to a non-xml prefix.
                if (is_xml_ns_uri) {
                    return xml.fail(self.diag, error.unexpected_xml_uri, self.textPos(range.start));
                }
            }

            // Check for duplicated namespaces.
            const own_ns: Range = .{ .start = self.namespace_start_idx, .end = self.namespaces.tree_order.items.len };
            if (self.namespaces.exists(own_ns, local)) {
                self.diag.text = local;
                return xml.fail(self.diag, error.duplicated_namespace, self.textPos(range.start));
            }

            // Xml namespace should not be added to the namespaces.
            if (!is_xml_ns_uri) {
                try self.namespaces.pushNs(self.arena, self.diag, local, value_str);
            }
        } else if (prefix.len == 0 and std.mem.eql(u8, local, xml.XMLNS)) {
            // The xml namespace MUST NOT be declared as the default namespace.
            if (std.mem.eql(u8, value_str, xml.NS_XML_URI)) {
                return xml.fail(self.diag, error.unexpected_xml_uri, self.textPos(range.start));
            }

            // The xmlns namespace MUST NOT be declared as the default namespace.
            if (std.mem.eql(u8, value_str, xml.NS_XMLNS_URI)) {
                return xml.fail(self.diag, error.unexpected_xmlns_uri, self.textPos(range.start));
            }

            const own_ns: Range = .{ .start = self.namespace_start_idx, .end = self.namespaces.tree_order.items.len };
            if (self.namespaces.exists(own_ns, null)) {
                self.diag.text = "";
                return xml.fail(self.diag, error.duplicated_namespace, self.textPos(range.start));
            }

            try self.namespaces.pushNs(self.arena, self.diag, null, value_str);
        } else {
            try self.current_attributes.append(self.index, .{
                .prefix = prefix,
                .local = local,
                .value = value,
                .range = range,
                .qname_len = qname_len,
                .eq_len = eq_len,
            });
        }
    }

    fn processElement(self: *Context, end_token: ElementEnd, token_range: Range) Error!void {
        if (self.tag_name.name.len == 0) {
            // May occur in XML like this:
            // <!DOCTYPE test [ <!ENTITY p '</p>'> ]>
            // <root>&p;</root>
            switch (end_token) {
                .close => return xml.fail(self.diag, error.unexpected_entity_close_tag, self.textPos(token_range.start)),
                // The tokenizer never emits an empty name for other element ends.
                else => unreachable,
            }
        }

        const namespaces = try self.resolveNamespaces();
        self.namespace_start_idx = self.namespaces.tree_order.items.len;

        const attributes = try self.resolveAttributes(namespaces);

        switch (end_token) {
            .empty => {
                const tag_ns_idx = try self.getNsIdxByPrefix(namespaces, self.tag_name.prefix_pos, self.tag_name.prefix);
                const new_element_id = try self.appendNode(.{ .element = .{
                    .tag_name = .{ .namespace_idx = tag_ns_idx, .local_name = self.tag_name.name },
                    .attributes = attributes,
                    .namespaces = namespaces,
                } }, .{ .start = self.tag_name.pos, .end = token_range.end });
                try self.awaiting_subtree.append(self.index, new_element_id);
            },
            .close => |c| {
                // should never fail as we start with the single prefix of the
                // root node and always push another one when changing the parent
                const parent_prefix = self.parent_prefixes.items[self.parent_prefixes.items.len - 1];

                self.nodes.items[self.parent_id.getUsize()].range.end = token_range.end;

                const parent_kind = self.nodes.items[self.parent_id.getUsize()].kind;
                if (elementName(parent_kind)) |parent_name| {
                    if (!std.mem.eql(u8, c.prefix, parent_prefix) or !std.mem.eql(u8, c.local, parent_name)) {
                        self.diag.text = try genQnameString(self.arena, parent_prefix, parent_name);
                        self.diag.text2 = try genQnameString(self.arena, c.prefix, c.local);
                        return xml.fail(self.diag, error.unexpected_close_tag, self.textPos(token_range.start));
                    }
                }
                try self.awaiting_subtree.append(self.index, self.parent_id);

                if (self.nodes.items[self.parent_id.getUsize()].parent) |id| {
                    self.parent_id = id;
                    _ = self.parent_prefixes.pop();
                } else {
                    // May occur in XML like this:
                    // <!DOCTYPE test [ <!ENTITY p '<p></p></p>'> ]>
                    // <p>&p;&p;
                    return xml.fail(self.diag, error.unexpected_entity_close_tag, self.textPos(token_range.start));
                }
            },
            .open => {
                const tag_ns_idx = try self.getNsIdxByPrefix(namespaces, self.tag_name.prefix_pos, self.tag_name.prefix);
                self.parent_id = try self.appendNode(.{ .element = .{
                    .tag_name = .{ .namespace_idx = tag_ns_idx, .local_name = self.tag_name.name },
                    .attributes = attributes,
                    .namespaces = namespaces,
                } }, .{ .start = self.tag_name.pos, .end = token_range.end });
                try self.parent_prefixes.append(self.index, self.tag_name.prefix);
            },
        }
    }

    fn processText(self: *Context, text: []const u8, range: Range) Error!void {
        // Add text as is if it has only valid characters.
        if (std.mem.indexOfAny(u8, text, "&\r") == null) {
            try self.appendText(text, false, range);
            return;
        }

        var text_buffer: TextBuffer = .{};
        var is_as_is = false; // Characters from the text itself are kept as is, see below.
        var stream = Stream.fromSubstr(self.text, range, self.diag);
        while (!stream.atEnd()) {
            switch (try self.parseNextChunk(&stream)) {
                .byte => |c| {
                    if (is_as_is) {
                        try text_buffer.pushRaw(self.arena, c);
                        is_as_is = false;
                    } else {
                        try text_buffer.pushFromText(self.arena, c, stream.atEnd());
                    }
                },
                .char => |ch| {
                    var buf: [4]u8 = undefined;
                    const n = std.unicode.utf8Encode(ch, &buf) catch 0;
                    for (buf[0..n]) |b| {
                        if (self.loop_detector.depth > 0) {
                            try text_buffer.pushFromText(self.arena, b, stream.atEnd());
                        } else {
                            // Characters not from entity should be added as is.
                            // Not sure why... At least `lxml` produces the same result.
                            try text_buffer.pushRaw(self.arena, b);
                            is_as_is = true;
                        }
                    }
                },
                .text => |fragment| {
                    is_as_is = false;

                    if (!text_buffer.isEmpty()) {
                        try self.appendText(try text_buffer.finish(self.arena), true, range);
                    }

                    try self.incReferences(&stream);
                    try self.incDepth(&stream);

                    const frag_range = fragment.range();
                    const text_src = if (frag_range.start == 0) fragment.text else self.text;

                    var inner = Stream.fromSubstr(text_src, frag_range, self.diag);
                    const prev_tag_name = self.tag_name;
                    self.tag_name = TagNameSpan.newNull();
                    try tok.parseContent(&inner, self);
                    self.tag_name = prev_tag_name;
                    text_buffer.clear();

                    self.loop_detector.decDepth();
                },
            }
        }

        if (!text_buffer.isEmpty()) {
            try self.appendText(try text_buffer.finish(self.arena), true, range);
        }
    }

    // While the whole purpose of CDATA is to indicate to an XML library that this text
    // has to be stored as is, carriage return (`\r`) is still has to be replaced with `\n`.
    fn processCdata(self: *Context, text_in: []const u8, range: Range) Error!void {
        var text = text_in;
        var pos = std.mem.indexOfScalar(u8, text, '\r');

        // Add text as is if it has only valid characters.
        if (pos == null) {
            try self.appendText(text, false, range);
            return;
        }

        var buf: std.ArrayList(u8) = .empty;

        while (pos) |pos1| {
            const line = text[0..pos1];
            const rest = text[pos1..];

            try buf.appendSlice(self.arena, line);
            try buf.append(self.arena, '\n');

            text = if (rest.len > 1 and rest[1] == '\n') rest[2..] else rest[1..];

            pos = std.mem.indexOfScalar(u8, text, '\r');
        }

        try buf.appendSlice(self.arena, text);

        try self.appendText(try buf.toOwnedSlice(self.arena), true, range);
    }

    fn parseNextChunk(self: *Context, stream: *Stream) Error!NextChunk {
        // Safe, because the caller checked that the stream is not at the end.
        const c = stream.currByteUnchecked();

        // Check for character/entity references.
        if (c == '&') {
            const start = stream.pos;
            const ref = stream.consumeReference() orelse {
                return xml.fail(self.diag, error.malformed_entity_reference, stream.genTextPosFrom(start));
            };
            switch (ref) {
                .char => |ch| return .{ .char = ch },
                .entity => |name| {
                    for (self.entities.items) |e| {
                        if (std.mem.eql(u8, e.name, name)) return .{ .text = e.value };
                    }
                    self.diag.text = name;
                    return xml.fail(self.diag, error.unknown_entity_reference, stream.genTextPosFrom(start));
                },
            }
        }

        stream.advance(1);
        return .{ .byte = c };
    }

    // https://www.w3.org/TR/REC-xml/#AVNormalize
    fn normalizeAttribute(self: *Context, text: StrSpan) Error!StringStorage {
        // We assume that `&` indicates an entity or a character reference.
        // But in rare cases it can be just an another character.
        const s = text.asStr();
        if (std.mem.indexOfAny(u8, s, "&\t") != null or std.mem.indexOfAny(u8, s, "\n\r") != null) {
            var text_buffer: TextBuffer = .{};
            try self.normalizeAttributeInto(text, &text_buffer);
            return .{ .owned = try text_buffer.finish(self.arena) };
        }
        return .{ .borrowed = s };
    }

    fn normalizeAttributeInto(self: *Context, text: StrSpan, buffer: *TextBuffer) Error!void {
        var stream = Stream.fromSubstr(self.text, text.range(), self.diag);
        while (!stream.atEnd()) {
            // Safe, because the stream is not at the end.
            const c = stream.currByteUnchecked();

            if (c != '&') {
                stream.advance(1);
                try buffer.pushFromAttr(self.arena, c, stream.currByteOpt());
                continue;
            }

            // Check for character/entity references.
            const start = stream.pos;
            const ref = stream.consumeReference() orelse {
                return xml.fail(self.diag, error.malformed_entity_reference, stream.genTextPosFrom(start));
            };
            switch (ref) {
                .char => |ch| {
                    var bytes: [4]u8 = undefined;
                    const n = std.unicode.utf8Encode(ch, &bytes) catch 0;
                    for (bytes[0..n]) |b| {
                        if (self.loop_detector.depth > 0) {
                            // Escaped `<` inside an ENTITY is an error.
                            // Escaped `<` outside an ENTITY is ok.
                            if (b == '<') {
                                return xml.fail(self.diag, error.invalid_attribute_value, stream.genTextPosFrom(start));
                            }

                            try buffer.pushFromAttr(self.arena, b, null);
                        } else {
                            // Characters not from entity should be added as is.
                            // Not sure why... At least `lxml` produces the same results.
                            try buffer.pushRaw(self.arena, b);
                        }
                    }
                },
                .entity => |name| {
                    var found: ?StrSpan = null;
                    for (self.entities.items) |e| {
                        if (std.mem.eql(u8, e.name, name)) {
                            found = e.value;
                            break;
                        }
                    }
                    const value = found orelse {
                        self.diag.text = name;
                        return xml.fail(self.diag, error.unknown_entity_reference, stream.genTextPosFrom(start));
                    };
                    try self.incReferences(&stream);
                    try self.incDepth(&stream);
                    try self.normalizeAttributeInto(value, buffer);
                    self.loop_detector.decDepth();
                },
            }
        }
    }
};

/// The namespace range of an element node; null for other kinds.
fn elementNamespaces(kind: NodeKind) ?ShortRange {
    return switch (kind) {
        .element => |e| e.namespaces,
        else => null,
    };
}

/// The local name of an element node; null for other kinds.
fn elementName(kind: NodeKind) ?[]const u8 {
    return switch (kind) {
        .element => |e| e.tag_name.local_name,
        else => null,
    };
}

fn genQnameString(arena: Allocator, prefix: []const u8, local: []const u8) Error![]const u8 {
    if (prefix.len == 0) {
        return arena.dupe(u8, local);
    }
    return std.fmt.allocPrint(arena, "{s}:{s}", .{ prefix, local });
}

/// Parses `text`. Called by `xml.Document.parseWithDiagnostic`.
pub fn parseDocument(arena: Allocator, text: []const u8, opt: xml.ParsingOptions, diag: *Diagnostic) Error!xml.Document {
    return parseIndexed(arena, arena, text, opt, diag);
}

/// Keep normalized strings in arena. Only the document index and temporary
/// parser stacks use index, which can be discarded after reading the XML.
pub fn parseIndexed(arena: Allocator, index: Allocator, text: []const u8, opt: xml.ParsingOptions, diag: *Diagnostic) Error!xml.Document {
    if (!std.unicode.utf8ValidateSlice(text)) {
        return xml.fail(diag, error.not_utf8, .{ .row = 1, .col = 1 });
    }

    var ctx: Context = .{
        .arena = arena,
        .index = index,
        .text = text,
        .diag = diag,
        .opt = opt,
        .namespace_start_idx = 1,
        .parent_id = NodeId.init(0),
        .tag_name = TagNameSpan.newNull(),
    };

    // Add a root node.
    // Bound speculative allocations even for malformed or text-heavy input.
    if (text.len >= 2048) {
        const sample = text[0..@min(text.len, 256 * 1024)];
        try ctx.nodes.ensureTotalCapacityPrecise(index, @min(8192, std.mem.countScalar(u8, sample, '<') + 1));
        try ctx.attributes.ensureTotalCapacityPrecise(index, @min(32768, std.mem.countScalar(u8, sample, '=')));
    }
    try ctx.nodes.append(index, .{
        .parent = null,
        .prev_sibling = null,
        .next_subtree = null,
        .last_child = null,
        .kind = .root,
        .range = .{ .start = 0, .end = text.len },
    });

    try ctx.namespaces.pushNs(arena, diag, xml.NS_XML_PREFIX, xml.NS_XML_URI);

    try ctx.parent_prefixes.append(index, "");

    try tok.parse(text, opt.allow_dtd, &ctx, diag);

    const doc: xml.Document = .{
        .text = text,
        .nodes = ctx.nodes.items,
        .attributes = ctx.attributes.items,
        .namespaces = .{
            .values = ctx.namespaces.values.items,
            .tree_order = ctx.namespaces.tree_order.items,
        },
    };

    if (doc.root().firstElementChild() == null) {
        return xml.fail(diag, error.no_root_node, .{ .row = 1, .col = 1 });
    }

    if (ctx.parent_prefixes.items.len > 1) {
        return xml.fail(diag, error.unclosed_root_node, .{ .row = 1, .col = 1 });
    }

    return doc;
}

test "parse keeps namespaces and resolves prefixes" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const doc = try xml.Document.parse(arena, "<svg xmlns='a' xmlns:x='b'><x:rect x:y='1'/></svg>");
    const root = doc.rootElement();
    try std.testing.expect(root.hasTagName(.{ @as([]const u8, "a"), "svg" }));
    const rect = root.firstElementChild().?;
    try std.testing.expect(rect.hasTagName(.{ @as([]const u8, "b"), "rect" }));
    try std.testing.expectEqualStrings("1", rect.attribute(.{ @as([]const u8, "b"), "y" }).?);
}

test "entities expand and the loop limit trips" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const doc = try xml.Document.parseWithOptions(arena, "<!DOCTYPE e [<!ENTITY a 'x&amp;y'>]><e>&a;</e>", .{ .allow_dtd = true });
    try std.testing.expectEqualStrings("x&y", doc.rootElement().text().?);

    var diag: Diagnostic = .{};
    const looped = xml.Document.parseWithDiagnostic(arena, "<!DOCTYPE e [<!ENTITY a '&a;'>]><e>&a;</e>", .{ .allow_dtd = true }, &diag);
    try std.testing.expectError(error.entity_reference_loop, looped);
}

test "duplicated attributes are rejected" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var diag: Diagnostic = .{};
    try std.testing.expectError(error.duplicated_attribute, xml.Document.parseWithDiagnostic(arena, "<e a='1' a='2'/>", .{}, &diag));
    try std.testing.expectEqual(@as(u32, 1), diag.pos.row);
}
