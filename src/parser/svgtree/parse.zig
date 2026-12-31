//! Builds the SVG tree from the XML: attributes and CSS are resolved, `use` is
//! expanded, `inherit` is taken from the parent, and circular references are
//! found. Port of `usvg/src/parser/svgtree/parse.rs`.
const std = @import("std");
const log = std.log.scoped(.zvg);
const Allocator = std.mem.Allocator;
const xml = @import("../../xml.zig");
const css = @import("../../css.zig");
const svgtypes = @import("../../svgtypes/root.zig");
const root = @import("root.zig");
const text = @import("text.zig");

const AId = root.AId;
const EId = root.EId;
const Attribute = root.Attribute;
const Document = root.Document;
const NodeId = root.NodeId;
const NodeKind = root.NodeKind;
const ShortRange = root.ShortRange;
const SvgNode = root.SvgNode;
const ParseError = root.ParseError;

const SVG_NS = "http://www.w3.org/2000/svg";
const XLINK_NS = "http://www.w3.org/1999/xlink";
const XML_NAMESPACE_NS = xml.NS_XML_URI;

/// Elements by their `id`. The first one with an id wins.
const IdMap = std.StringHashMapUnmanaged(xml.Node);

/// Builds the tree for `xml_doc`. `injected` is a stylesheet the caller adds
/// before the document's own. `max_depth` limits how deep elements may nest,
/// through `use` too.
pub fn parseTree(arena: Allocator, xml_doc: *const xml.Document, injected: ?[]const u8, max_depth: u32) ParseError!*Document {
    return parseIndexed(arena, arena, xml_doc, injected, max_depth);
}

pub fn parseIndexed(arena: Allocator, index: Allocator, xml_doc: *const xml.Document, injected: ?[]const u8, max_depth: u32) ParseError!*Document {
    const doc = try index.create(Document);
    doc.* = .{ .arena = arena, .index = index };
    try doc.nodes.ensureTotalCapacityPrecise(index, xml_doc.nodes.len);
    try doc.attrs.ensureTotalCapacityPrecise(index, xml_doc.attributes.len);

    // Build a map of id -> node for resolve_href.
    var id_map: IdMap = .empty;
    var all = xml_doc.descendants();
    while (all.next()) |node| {
        if (node.attribute("id")) |id| {
            const gop = try id_map.getOrPut(index, id);
            if (!gop.found_existing) gop.value_ptr.* = node;
        }
    }

    // Add a root node.
    try doc.nodes.append(index, .{ .kind = .root });

    const style_texts = try styleTexts(arena, xml_doc);
    var style_sheet = try resolveCss(arena, style_texts, injected);

    var ancestors: Ancestors = .{ .arena = arena, .max_depth = max_depth };
    try parseXmlNodeChildren(xml_doc.root(), NodeId.init(0), &style_sheet, false, &ancestors, doc, &id_map);

    // Check that the root element is `svg`.
    const first = doc.root().firstElementChild() orelse return error.NoRootNode;
    if (first.tagName() != .svg) return error.NoRootNode;

    var links = doc.descendants();
    while (links.next()) |node| {
        if (node.attribute([]const u8, .id)) |id| try doc.links.put(index, id, node.id);
    }

    doc.circular_references = try findCircularReferences(index, doc);
    return doc;
}

/// The SVG element an XML node is, or null when it is not one.
pub fn parseTagName(node: xml.Node) ?EId {
    if (!node.isElement()) return null;

    const name = node.tagName();
    if (name.namespace) |ns| {
        if (!std.mem.eql(u8, ns, SVG_NS)) return null;
    }
    return EId.fromStr(name.name);
}

/// The XML ancestors of the current element, where the parent of a referenced element is the `use`.
pub const Ancestors = struct {
    arena: Allocator,
    ids: std.ArrayList(xml.NodeId) = .empty,
    max_depth: u32,

    pub fn push(self: *Ancestors, node: xml.Node) ParseError!void {
        if (self.ids.items.len > self.max_depth) return error.NodesLimitReached;
        try self.ids.append(self.arena, node.id);
    }

    pub fn pop(self: *Ancestors) void {
        _ = self.ids.pop();
    }

    pub fn contains(self: *const Ancestors, id: xml.NodeId) bool {
        for (self.ids.items) |x| {
            if (x.eql(id)) return true;
        }
        return false;
    }
};

fn parseXmlNodeChildren(
    parent: xml.Node,
    parent_id: NodeId,
    style_sheet: *const css.StyleSheet,
    ignore_ids: bool,
    ancestors: *Ancestors,
    doc: *Document,
    id_map: *const IdMap,
) ParseError!void {
    var it = parent.children();
    while (it.next()) |node| {
        try parseXmlNode(node, parent_id, style_sheet, ignore_ids, ancestors, doc, id_map);
    }
}

fn parseXmlNode(
    node: xml.Node,
    parent_id: NodeId,
    style_sheet: *const css.StyleSheet,
    ignore_ids: bool,
    ancestors: *Ancestors,
    doc: *Document,
    id_map: *const IdMap,
) ParseError!void {
    var tag_name = parseTagName(node) orelse return;

    if (tag_name == .style) return;

    // TODO: remove?
    // Treat links as groups.
    if (tag_name == .a) tag_name = .g;

    try ancestors.push(node);
    const node_id = try parseSvgElement(node, parent_id, tag_name, style_sheet, ignore_ids, doc);

    if (tag_name == .text) {
        try text.parseSvgTextElement(node, node_id, style_sheet, ancestors, doc);
    } else if (tag_name == .use) {
        try parseSvgUseElement(node, node_id, style_sheet, ancestors, doc, id_map);
    } else {
        try parseXmlNodeChildren(node, node_id, style_sheet, ignore_ids, ancestors, doc, id_map);
    }

    ancestors.pop();
}

/// Adds an element with its attributes: its own, then the ones CSS gives it.
pub fn parseSvgElement(
    xml_node: xml.Node,
    parent_id: NodeId,
    tag_name: EId,
    style_sheet: *const css.StyleSheet,
    ignore_ids: bool,
    doc: *Document,
) ParseError!NodeId {
    const attrs_start_idx = doc.attrs.items.len;
    var href_idx: ?usize = null;

    // Copy presentational attributes first.
    var attr_it = xml_node.attributes();
    while (attr_it.next()) |attr| {
        const ns = attr.namespace();
        if (ns) |n| {
            if (!std.mem.eql(u8, n, SVG_NS) and !std.mem.eql(u8, n, XLINK_NS) and !std.mem.eql(u8, n, XML_NAMESPACE_NS)) continue;
        }

        const aid = AId.fromStr(attr.name()) orelse continue;

        // During a `use` resolving, all `id` attributes must be ignored.
        // Otherwise we will get elements with duplicated id's.
        if (ignore_ids and aid == .id) continue;

        // For some reason those properties are allowed only inside a `style` attribute and CSS.
        switch (aid) {
            .mix_blend_mode, .isolation, .font_kerning, .font_feature_settings, .font_variant_numeric, .mask_mode => continue,
            else => {},
        }
        if (aid == .image_rendering) {
            const v = attr.value();
            if (std.mem.eql(u8, v, "smooth") or std.mem.eql(u8, v, "high-quality") or std.mem.eql(u8, v, "crisp-edges") or std.mem.eql(u8, v, "pixelated")) continue;
        }

        // SVG 2: when both `href` and `xlink:href` are present, the unprefixed
        // `href` takes precedence and the XLink one must be ignored, regardless
        // of their order in the source document.
        // https://www.w3.org/TR/SVG2/linking.html#XLinkRefAttrs
        if (aid == .href) {
            const is_unprefixed = ns == null;
            const is_xlink = if (ns) |n| std.mem.eql(u8, n, XLINK_NS) else false;
            if (!is_unprefixed and !is_xlink) continue;

            if (href_idx) |idx| {
                // An `href` was already stored. Only an unprefixed `href` is
                // allowed to override it; an `xlink:href` is ignored.
                if (is_unprefixed) doc.attrs.items[idx].value = attr.value();
                continue;
            }
        }

        const added = try appendAttribute(doc, parent_id, tag_name, aid, attr.value(), false);
        if (added and aid == .href) href_idx = doc.attrs.items.len - 1;
    }

    var inserter: Inserter = .{
        .doc = doc,
        .parent_id = parent_id,
        .tag_name = tag_name,
        .attrs_start_idx = attrs_start_idx,
    };

    // Apply CSS.
    for (style_sheet.rules.items) |rule| {
        if (rule.selector.matches(XmlNode{ .node = xml_node })) {
            for (rule.declarations) |declaration| {
                try writeDeclaration(declaration, &inserter);
            }
        }
    }

    // Split a `style` attribute.
    if (xml_node.attributeNode("style")) |style| {
        try writeDeclarations(style.value(), &inserter);
    }

    if (doc.nodes.items.len > 1_000_000) return error.NodesLimitReached;

    return doc.append(parent_id, .{ .element = .{
        .tag_name = tag_name,
        .attributes = ShortRange.init(@intCast(attrs_start_idx), @intCast(doc.attrs.items.len)),
    } });
}

/// Adds the attributes of one element, applying the `!important` rule.
const Inserter = struct {
    doc: *Document,
    parent_id: NodeId,
    tag_name: EId,
    attrs_start_idx: usize,

    fn insert(self: *Inserter, aid: AId, value: []const u8, important: bool) Allocator.Error!void {
        const doc = self.doc;

        // Check that attribute already exists.
        var existing: ?usize = null;
        for (doc.attrs.items[self.attrs_start_idx..], 0..) |a, i| {
            if (a.name == aid) {
                existing = i;
                break;
            }
        }

        // Append an attribute as usual.
        const added = try appendAttribute(doc, self.parent_id, self.tag_name, aid, value, important);

        // Check that attribute was actually added, because it could be skipped.
        if (added) {
            if (existing) |idx| {
                const last_idx = doc.attrs.items.len - 1;
                const existing_idx = self.attrs_start_idx + idx;

                // See https://developer.mozilla.org/en-US/docs/Web/CSS/important
                // When a declaration is important, the order of precedence is reversed.
                // Declarations marked as important in the user-agent style sheets override
                // all important declarations in the user style sheets. Similarly, all important
                // declarations in the user style sheets override all important declarations in the
                // author's style sheets. Finally, all important declarations take precedence over
                // all animations.
                //
                // Which means:
                // 1) Existing is not important, new is not important -> swap
                // 2) Existing is important, new is not important -> don't swap
                // 3) Existing is not important, new is important -> swap
                // 4) Existing is important, new is important -> don't swap (since the order
                // is reversed, so existing important attributes take precedence over new
                // important attributes)
                const has_precedence = !doc.attrs.items[existing_idx].important;

                if (has_precedence) {
                    std.mem.swap(Attribute, &doc.attrs.items[existing_idx], &doc.attrs.items[last_idx]);
                }

                // Remove last.
                _ = doc.attrs.pop();
            }
        }
    }
};

fn writeDeclarations(text_value: []const u8, inserter: *Inserter) Allocator.Error!void {
    var tokenizer = css.DeclarationTokenizer.init(text_value);
    while (tokenizer.next()) |declaration| {
        try writeDeclaration(declaration, inserter);
    }
}

/// The attributes a CSS declaration sets. Only presentation attributes are taken,
/// and `marker` and `font` are shorthands.
fn writeDeclaration(declaration: css.Declaration, inserter: *Inserter) Allocator.Error!void {
    // TODO: perform XML attribute normalization
    const imp = declaration.important;
    const val = declaration.value;

    if (std.mem.eql(u8, declaration.name, "marker")) {
        try inserter.insert(.marker_start, val, imp);
        try inserter.insert(.marker_mid, val, imp);
        try inserter.insert(.marker_end, val, imp);
    } else if (std.mem.eql(u8, declaration.name, "font")) {
        if (svgtypes.FontShorthand.fromStr(val)) |shorthand| {
            // First we need to reset all values to their default.
            for (font_resets) |reset| {
                try inserter.insert(reset[0], reset[1], imp);
            }

            // Then, we set the properties that have been declared.
            if (shorthand.font_stretch) |s| try inserter.insert(.font_stretch, s, imp);
            if (shorthand.font_weight) |s| try inserter.insert(.font_weight, s, imp);
            if (shorthand.font_variant) |s| try inserter.insert(.font_variant, s, imp);
            if (shorthand.font_style) |s| try inserter.insert(.font_style, s, imp);
            try inserter.insert(.font_size, shorthand.font_size, imp);
            try inserter.insert(.font_family, shorthand.font_family, imp);
        } else |_| {
            log.warn("Failed to parse {s} value: '{s}'", .{ AId.font.toStr(), declaration.value });
        }
    } else if (AId.fromStr(declaration.name)) |aid| {
        // Parse only the presentation attributes.
        if (aid.isPresentation()) try inserter.insert(aid, val, imp);
    }
}

/// What the `font` shorthand resets to its initial values before it sets anything.
const font_resets = [_]struct { AId, []const u8 }{
    .{ .font_style, "normal" },
    .{ .font_variant, "normal" },
    .{ .font_weight, "normal" },
    .{ .font_stretch, "normal" },
    .{ .line_height, "normal" },
    .{ .font_size_adjust, "none" },
    .{ .font_kerning, "auto" },
    .{ .font_feature_settings, "normal" },
    .{ .font_variant_caps, "normal" },
    .{ .font_variant_ligatures, "normal" },
    .{ .font_variant_numeric, "normal" },
    .{ .font_variant_east_asian, "normal" },
    .{ .font_variant_position, "normal" },
};

/// Adds one attribute, unless it is skipped. Returns whether it was added.
/// `inherit` is resolved here, from the parent.
fn appendAttribute(doc: *Document, parent_id: NodeId, tag_name: EId, aid: AId, value: []const u8, important: bool) Allocator.Error!bool {
    switch (aid) {
        // The `style` attribute will be split into attributes, so we don't need it.
        .style,
        // No need to copy a `class` attribute since CSS were already resolved.
        .class,
        => return false,
        else => {},
    }

    // Ignore `xlink:href` on `tspan` (which was originally `tref` or `a`),
    // because we will convert `tref` into `tspan` anyway.
    if (tag_name == .tspan and aid == .href) return false;

    if (aid.allowsInheritValue() and std.mem.eql(u8, value, "inherit")) {
        return resolveInherit(parent_id, aid, doc);
    }

    try doc.appendAttribute(aid, value, important);
    return true;
}

/// The first attribute called `aid` on the node, copied out.
fn firstAttribute(node: SvgNode, aid: AId) ?Attribute {
    for (node.attributes()) |a| {
        if (a.name == aid) return a;
    }
    return null;
}

/// Gives an attribute the value of its parent (or, when it inherits, of an
/// ancestor), or the default value of the attribute when there is none.
fn resolveInherit(parent_id: NodeId, aid: AId, doc: *Document) Allocator.Error!bool {
    if (aid.isInheritable()) {
        // Inheritable attributes can inherit a value from an any ancestor.
        var found: ?Attribute = null;
        var it = doc.get(parent_id).ancestors();
        while (it.next()) |n| {
            if (firstAttribute(n, aid)) |a| {
                found = a;
                break;
            }
        }
        if (found) |a| {
            try doc.attrs.append(doc.index, a);
            return true;
        }
    } else {
        // Non-inheritable attributes can inherit a value only from a direct parent.
        if (firstAttribute(doc.get(parent_id), aid)) |a| {
            try doc.attrs.append(doc.index, a);
            return true;
        }
    }

    // Fallback to a default value if possible.
    const value: []const u8 = switch (aid) {
        .image_rendering, .shape_rendering, .text_rendering => "auto",

        .clip_path,
        .filter,
        .marker_end,
        .marker_mid,
        .marker_start,
        .mask,
        .stroke,
        .stroke_dasharray,
        .text_decoration,
        => "none",

        .font_stretch,
        .font_style,
        .font_variant,
        .font_weight,
        .letter_spacing,
        .word_spacing,
        => "normal",

        .fill, .flood_color, .stop_color => "black",

        .fill_opacity,
        .flood_opacity,
        .opacity,
        .stop_opacity,
        .stroke_opacity,
        => "1",

        .clip_rule, .fill_rule => "nonzero",

        .baseline_shift => "baseline",
        .color_interpolation_filters => "linearRGB",
        .direction => "ltr",
        .display => "inline",
        .font_size => "medium",
        .overflow => "visible",
        .stroke_dashoffset => "0",
        .stroke_linecap => "butt",
        .stroke_linejoin => "miter",
        .stroke_miterlimit => "4",
        .stroke_width => "1",
        .text_anchor => "start",
        .visibility => "visible",
        .writing_mode => "lr-tb",
        else => return false,
    };

    try doc.appendAttribute(aid, value, false);
    return true;
}

/// The element an `href` (or `xlink:href`) names, if it is in the XML.
fn resolveHref(node: xml.Node, id_map: *const IdMap) ?xml.Node {
    // See the comment in `parseSvgElement` about `href` precedence.
    // `node.attribute("href")` would take whichever comes first.
    var plain: ?[]const u8 = null;
    var xlink: ?[]const u8 = null;
    var it = node.attributes();
    while (it.next()) |attr| {
        if (!std.mem.eql(u8, attr.name(), "href")) continue;
        if (attr.namespace()) |ns| {
            if (std.mem.eql(u8, ns, XLINK_NS)) xlink = attr.value();
        } else plain = attr.value();
    }
    const link_value = plain orelse xlink orelse return null;
    const link_id = (svgtypes.IRI.fromStr(link_value) catch return null).value;
    return id_map.get(link_id);
}

fn parseSvgUseElement(
    node: xml.Node,
    parent_id: NodeId,
    style_sheet: *const css.StyleSheet,
    ancestors: *Ancestors,
    doc: *Document,
    id_map: *const IdMap,
) ParseError!void {
    const link = resolveHref(node, id_map) orelse return;

    // Make sure we're linked to an SVG element.
    if (parseTagName(link) == null) return;

    if (ancestors.contains(link.id)) {
        log.warn("Recursive 'use' detected. '{s}' will be skipped.", .{node.attribute("id") orelse ""});
        return;
    }

    try parseXmlNode(link, parent_id, style_sheet, true, ancestors, doc, id_map);
}

/// The child text of each CSS `style` element. Only `text/css` (or no type) counts.
fn styleTexts(arena: Allocator, xml_doc: *const xml.Document) Allocator.Error![]const []const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    var it = xml_doc.descendants();
    while (it.next()) |n| {
        if (!n.hasTagName("style")) continue;
        if (n.attribute("type")) |t| {
            if (!(t.len == 0 or std.ascii.eqlIgnoreCase(t, "text/css"))) continue;
        }

        var joined: std.ArrayList(u8) = .empty;
        var children = n.children();
        while (children.next()) |c| {
            if (c.isText()) {
                if (c.text()) |t| try joined.appendSlice(arena, t);
            }
        }
        try list.append(arena, try joined.toOwnedSlice(arena));
    }
    return list.toOwnedSlice(arena);
}

/// The stylesheets of the document, with the injected one first. The
/// injected one does not override the document's (we mimic rsvg-convert).
fn resolveCss(arena: Allocator, style_texts: []const []const u8, injected: ?[]const u8) Allocator.Error!css.StyleSheet {
    var sheet = css.StyleSheet.init();

    // Injected style sheets do not override internal ones (we mimic the logic of rsvg-convert),
    // so we need to parse it first.
    if (injected) |style_sheet| try sheet.parseMore(arena, style_sheet);

    for (style_texts) |t| try sheet.parseMore(arena, t);

    return sheet;
}

/// An XML element as the CSS selectors see it.
const XmlNode = struct {
    node: xml.Node,

    pub fn parentElement(self: XmlNode) ?XmlNode {
        const p = self.node.parentElement() orelse return null;
        return .{ .node = p };
    }

    pub fn prevSiblingElement(self: XmlNode) ?XmlNode {
        const p = self.node.prevSiblingElement() orelse return null;
        return .{ .node = p };
    }

    pub fn hasLocalName(self: XmlNode, local_name: []const u8) bool {
        return std.mem.eql(u8, self.node.tagName().name, local_name);
    }

    pub fn attributeMatches(self: XmlNode, local_name: []const u8, operator: css.AttributeOperator) bool {
        const value = self.node.attribute(local_name) orelse return false;
        return operator.matchesValue(value);
    }

    pub fn pseudoClassMatches(self: XmlNode, class: css.PseudoClass) bool {
        return switch (class) {
            .first_child => self.prevSiblingElement() == null,
            // TODO: lang
            else => false, // Since we are querying a static SVG we can ignore other pseudo-classes.
        };
    }
};

const Visit = enum { in_progress, done };

/// A reference from an element to another, that the element uses: the element,
/// the attribute holding the reference, and the element it refers to.
pub const Reference = struct {
    user: SvgNode,
    aid: AId,
    target: SvgNode,
};

const Refs = struct {
    arena: Allocator,
    list: std.ArrayList(Reference) = .empty,

    fn push(self: *Refs, user: SvgNode, aid: AId, target: SvgNode) Allocator.Error!void {
        try self.list.append(self.arena, .{ .user = user, .aid = aid, .target = target });
    }
};

const Frame = struct {
    id: NodeId,
    refs: []const Reference,
    next: usize,
};

fn findCircularReferences(arena: Allocator, doc: *const Document) Allocator.Error!std.AutoHashMapUnmanaged(root.CircularKey, void) {
    var search: CycleSearch = .{ .arena = arena };
    var it = doc.descendants();
    while (it.next()) |node| {
        if (isResource(node)) try search.visit(node);
    }
    return search.circular_references;
}

/// Depth-first search over the references, to find the ones that close a cycle.
const CycleSearch = struct {
    arena: Allocator,
    visits: std.AutoHashMapUnmanaged(NodeId, Visit) = .empty,
    templates: std.AutoHashMapUnmanaged(NodeId, NodeId) = .empty,
    chain: std.ArrayList(NodeId) = .empty,
    circular_references: std.AutoHashMapUnmanaged(root.CircularKey, void) = .empty,

    fn visit(self: *CycleSearch, node: SvgNode) Allocator.Error!void {
        const start = try self.withContent(node);
        if (self.visits.contains(start.id)) return;

        try self.visits.put(self.arena, start.id, .in_progress);
        var stack: std.ArrayList(Frame) = .empty;
        try stack.append(self.arena, .{ .id = start.id, .refs = try references(self.arena, start), .next = 0 });

        while (stack.items.len > 0) {
            const top = stack.items.len - 1;
            if (stack.items[top].next < stack.items[top].refs.len) {
                const r = stack.items[top].refs[stack.items[top].next];
                stack.items[top].next += 1;

                const content = try self.withContent(r.target);
                if (self.visits.get(content.id)) |state| {
                    switch (state) {
                        .in_progress => {
                            log.warn("Circular reference to '{s}' via '{s}' ignored.", .{ r.target.elementId(), r.aid.toStr() });
                            try self.circular_references.put(self.arena, .{ .node = r.user.id, .aid = r.aid }, {});
                        },
                        .done => {},
                    }
                } else {
                    try self.visits.put(self.arena, content.id, .in_progress);
                    try stack.append(self.arena, .{ .id = content.id, .refs = try references(self.arena, content), .next = 0 });
                }
            } else {
                try self.visits.put(self.arena, stack.items[top].id, .done);
                _ = stack.pop();
            }
        }
    }

    /// Returns the first element in the `xlink:href` chain of a pattern or filter that has
    /// children, since its children are used instead. Elements sharing a template are resolved to
    /// the same element, so its content is only walked once, and results are cached along the
    /// chain.
    fn withContent(self: *CycleSearch, node: SvgNode) Allocator.Error!SvgNode {
        const tag = node.tagName();
        if (tag != .pattern and tag != .filter) return node;

        var current = node;
        const content: SvgNode = blk: {
            while (true) {
                if (self.templates.get(current.id)) |id| break :blk node.doc.get(id);

                if (current.hasChildren()) break :blk current;

                // Resolves to `node` until the chain is done, which also ends an `xlink:href` cycle.
                try self.templates.put(self.arena, current.id, node.id);
                try self.chain.append(self.arena, current.id);
                if (current.tryAttribute(SvgNode, .href)) |link| {
                    if (link.tagName() == tag) {
                        current = link;
                        continue;
                    }
                }
                break :blk node;
            }
        };

        for (self.chain.items) |id| try self.templates.put(self.arena, id, content.id);
        self.chain.clearRetainingCapacity();

        return content;
    }
};

/// The references that are followed when rendering `node`, as (element that uses
/// the reference, attribute, referenced element).
fn references(arena: Allocator, node: SvgNode) Allocator.Error![]const Reference {
    var refs: Refs = .{ .arena = arena };
    const tag = node.tagName();

    // Masks, filters, paint servers and markers are ignored inside clip paths.
    if (tag == .clip_path) {
        try pushLink(&refs, node, .clip_path, .clip_path);
        try forEachContentDescendant(node, &refs, pushClipLink);
    } else if (tag == .mask) {
        try pushLink(&refs, node, .mask, .mask);
        try forEachContentDescendant(node, &refs, pushReferences);
    } else if (tag == .pattern) {
        try forEachContentDescendant(node, &refs, pushReferences);
    } else if (tag == .filter) {
        var it = node.descendants();
        while (it.next()) |child| {
            if (child.tagName() != .fe_image) continue;
            const link = child.tryAttribute(SvgNode, .href) orelse continue;
            const is_picture = if (link.tagName()) |t| (t.isGraphic() or t == .g or t == .@"switch" or t == .svg) else false;
            if (is_picture) try refs.push(child, .href, link);
        }
    } else if (tag == .marker) {
        try forEachContentDescendant(node, &refs, pushReferences);
    } else {
        // An element referenced by `feImage`.
        try pushReferences(&refs, node);
        try forEachContentDescendant(node, &refs, pushReferences);
    }

    return refs.list.toOwnedSlice(arena);
}

/// Calls `f` for each displayed descendant of `node`, skipping nested resources and other
/// definitions. Those are only rendered where they are referenced, and resources are visited on
/// their own.
fn forEachContentDescendant(
    node: SvgNode,
    refs: *Refs,
    comptime f: fn (*Refs, SvgNode) Allocator.Error!void,
) Allocator.Error!void {
    var it = node.children();
    while (it.next()) |child| {
        // A `use` stores a copy of the `symbol` it references as its child.
        const is_definition = isResource(child) or child.tagName() == .defs or (child.tagName() == .symbol and node.tagName() != .use);
        const is_hidden = if (child.attribute([]const u8, .display)) |d| std.mem.eql(u8, d, "none") else false;
        if (!is_definition and !is_hidden) {
            try f(refs, child);
            try forEachContentDescendant(child, refs, f);
        }
    }
}

fn pushClipLink(refs: *Refs, node: SvgNode) Allocator.Error!void {
    try pushLink(refs, node, .clip_path, .clip_path);
}

fn isResource(node: SvgNode) bool {
    const tag = node.tagName() orelse return false;
    return switch (tag) {
        .clip_path, .mask, .pattern, .filter, .marker => true,
        else => false,
    };
}

fn pushReferences(refs: *Refs, node: SvgNode) Allocator.Error!void {
    if (!node.isElement()) return;

    try pushLink(refs, node, .clip_path, .clip_path);
    try pushLink(refs, node, .mask, .mask);

    if (node.tryAttribute([]const svgtypes.FilterValue, .filter)) |filters| {
        for (filters) |filter| {
            switch (filter) {
                .url => |id| {
                    if (node.document().elementById(id)) |link| {
                        if (link.tagName() == .filter) try refs.push(node, .filter, link);
                    }
                },
                else => {},
            }
        }
    }

    // Paint and markers are inherited, so they have to be resolved like during conversion.
    for ([_]AId{ .fill, .stroke }) |aid| {
        if (node.findAttribute([]const u8, aid)) |value| {
            const paint = svgtypes.Paint.fromStr(value) catch continue;
            switch (paint) {
                .func_iri => |f| {
                    if (node.document().elementById(f[0])) |link| {
                        if (link.tagName() == .pattern) try refs.push(node, aid, link);
                    }
                },
                else => {},
            }
        }
    }

    const is_shape = if (node.tagName()) |t| switch (t) {
        .rect, .circle, .ellipse, .line, .polyline, .polygon, .path => true,
        else => false,
    } else false;

    // Markers are never drawn inside a clip path.
    if (is_shape and !hasClipPathAncestor(node)) {
        for ([_]AId{ .marker_start, .marker_mid, .marker_end }) |aid| {
            if (node.findAttribute(SvgNode, aid)) |link| {
                if (link.tagName() == .marker) try refs.push(node, aid, link);
            }
        }
    }
}

fn hasClipPathAncestor(node: SvgNode) bool {
    var it = node.ancestors();
    while (it.next()) |n| {
        if (n.tagName() == .clip_path) return true;
    }
    return false;
}

fn pushLink(refs: *Refs, node: SvgNode, aid: AId, tag_name: EId) Allocator.Error!void {
    if (node.tryAttribute(SvgNode, aid)) |link| {
        if (link.tagName() == tag_name) try refs.push(node, aid, link);
    }
}
