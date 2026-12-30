//! Writes a `Tree` back to a plain SVG file. A port of `usvg/src/writer.rs`,
//! and of the `xmlwriter` crate it uses (`XmlWriter` below, same output byte
//! for byte: quotes escaped, indentation, `/>` for empty elements).
//!
//! Numbers are written the way Rust's `Display` writes them: the shortest
//! form that reads back the same, never with an exponent, `NaN`, `inf`.
const std = @import("std");
const Allocator = std.mem.Allocator;
const tr = @import("tree.zig");
const Tree = tr.Tree;
const Group = tr.Group;
const Node = tr.Node;
const svgtypes = @import("svgtypes/root.zig");
const names = @import("parser/svgtree/names.zig");
const scalar = @import("path/scalar.zig");
const AId = names.AId;
const EId = names.EId;

const Err = Allocator.Error || std.Io.Writer.Error;

/// How deep and how wide the XML is indented.
pub const Indent = union(enum) {
    none,
    spaces: u8,
    tabs,
};

/// XML writing options.
pub const WriteOptions = struct {
    /// Put in front of every element ID and every reference to one.
    id_prefix: ?[]const u8 = null,
    /// Write text as `text` elements instead of paths.
    preserve_text: bool = false,
    /// Digits after the point for coordinates. Smaller can give broken output.
    coordinates_precision: u8 = 8,
    /// Digits after the point for transforms. Smaller can give broken output.
    transforms_precision: u8 = 8,
    /// Quote attributes with `'` instead of `"`.
    use_single_quote: bool = false,
    indent: Indent = .{ .spaces = 4 },
    attributes_indent: Indent = .none,
};

/// Writes `tree` as SVG to `out`. `gpa` is only used for scratch memory while
/// writing, freed before returning.
pub fn write(gpa: Allocator, tree: *const Tree, options: WriteOptions, out: *std.Io.Writer) !void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var xml: XmlWriter = .{
        .arena = a,
        .out = out,
        .use_single_quote = options.use_single_quote,
        .indent = options.indent,
        .attributes_indent = options.attributes_indent,
        .scratch = .init(a),
    };
    const opt: *const WriteOptions = &options;

    try xml.startSvgElement(.svg);
    try xml.svgAttribute(.width, tree.size.width);
    try xml.svgAttribute(.height, tree.size.height);
    try xml.attribute("xmlns", "http://www.w3.org/2000/svg");
    if (hasXlink(&tree.root)) try xml.attribute("xmlns:xlink", "http://www.w3.org/1999/xlink");

    const text_paths = hasTextPaths(&tree.root);
    if (tree.hasDefsNodes() or text_paths) try writeDefs(tree, opt, &xml, text_paths);

    try writeElements(&tree.root, false, opt, &xml);

    try xml.finish();
}

// The XML writer. Output goes straight to `out`; attribute values are first
// formatted into `scratch`, then escaped as they are written.

const State = enum { empty, document, attributes };

const Depth = struct {
    name: []const u8,
    has_children: bool,
};

const XmlWriter = struct {
    arena: Allocator,
    out: *std.Io.Writer,
    use_single_quote: bool,
    indent: Indent,
    attributes_indent: Indent,
    state: State = .empty,
    preserve_whitespaces: bool = false,
    depth_stack: std.ArrayList(Depth) = .empty,
    /// Holds the value of the attribute or text being written.
    scratch: std.Io.Writer.Allocating,

    fn startSvgElement(self: *XmlWriter, eid: EId) Err!void {
        try self.startElement(eid.toStr());
    }

    fn startElement(self: *XmlWriter, name: []const u8) Err!void {
        if (self.state == .attributes) try self.writeOpenElement();
        if (self.state != .empty) try self.writeNewLine();
        if (!self.preserve_whitespaces) try self.writeNodeIndent();
        try self.out.writeByte('<');
        try self.out.writeAll(name);
        try self.depth_stack.append(self.arena, .{ .name = name, .has_children = false });
        self.state = .attributes;
    }

    /// Writes an attribute whose value is already known.
    fn attribute(self: *XmlWriter, name: []const u8, value: []const u8) Err!void {
        std.debug.assert(self.state == .attributes);
        try self.writeAttributePrefix(name);
        try self.escapeAttributeValue(value);
        try self.writeQuote();
    }

    /// Writes an attribute from any value that `writeDisplay` knows, the way
    /// `write_svg_attribute` does.
    fn svgAttribute(self: *XmlWriter, aid: AId, value: anytype) Err!void {
        self.scratch.clearRetainingCapacity();
        try writeDisplay(&self.scratch.writer, value);
        try self.attribute(aid.toStr(), self.scratch.written());
    }

    /// Writes an attribute from a format string.
    fn attrFmt(self: *XmlWriter, name: []const u8, comptime fmt: []const u8, args: anytype) Err!void {
        self.scratch.clearRetainingCapacity();
        try self.scratch.writer.print(fmt, args);
        try self.attribute(name, self.scratch.written());
    }

    fn writeAttributePrefix(self: *XmlWriter, name: []const u8) Err!void {
        if (isNone(self.attributes_indent)) {
            try self.out.writeByte(' ');
        } else {
            try self.out.writeByte('\n');
            const depth = self.depth_stack.items.len;
            if (depth > 0) try self.writeIndent(depth - 1, self.indent);
            try self.writeIndent(1, self.attributes_indent);
        }
        try self.out.writeAll(name);
        try self.out.writeByte('=');
        try self.writeQuote();
    }

    /// Only the quote character is escaped, as in `xmlwriter`.
    fn escapeAttributeValue(self: *XmlWriter, value: []const u8) Err!void {
        const quote: u8 = if (self.use_single_quote) '\'' else '"';
        const replacement: []const u8 = if (self.use_single_quote) "&apos;" else "&quot;";
        var rest = value;
        while (std.mem.indexOfScalar(u8, rest, quote)) |i| {
            try self.out.writeAll(rest[0..i]);
            try self.out.writeAll(replacement);
            rest = rest[i + 1 ..];
        }
        try self.out.writeAll(rest);
    }

    fn writeQuote(self: *XmlWriter) Err!void {
        try self.out.writeByte(if (self.use_single_quote) '\'' else '"');
    }

    /// Writes text content. Only `<` is escaped.
    fn writeText(self: *XmlWriter, text: []const u8) Err!void {
        std.debug.assert(self.state != .empty and self.depth_stack.items.len != 0);
        if (self.state == .attributes) try self.writeOpenElement();
        if (self.state != .empty) try self.writeNewLine();
        try self.writeNodeIndent();
        var rest = text;
        while (std.mem.indexOfScalar(u8, rest, '<')) |i| {
            try self.out.writeAll(rest[0..i]);
            try self.out.writeAll("&lt;");
            rest = rest[i + 1 ..];
        }
        try self.out.writeAll(rest);
        self.state = .document;
    }

    fn endElement(self: *XmlWriter) Err!void {
        if (self.depth_stack.items.len != 0) {
            const depth = self.depth_stack.items[self.depth_stack.items.len - 1];
            self.depth_stack.shrinkRetainingCapacity(self.depth_stack.items.len - 1);
            if (depth.has_children) {
                if (!self.preserve_whitespaces) {
                    try self.writeNewLine();
                    try self.writeNodeIndent();
                }
                try self.out.writeAll("</");
                try self.out.writeAll(depth.name);
                try self.out.writeByte('>');
            } else {
                try self.out.writeAll("/>");
            }
        }
        self.state = .document;
    }

    /// Closes everything still open and ends the document with a new line.
    fn finish(self: *XmlWriter) Err!void {
        while (self.depth_stack.items.len != 0) try self.endElement();
        try self.writeNewLine();
    }

    fn writeOpenElement(self: *XmlWriter) Err!void {
        if (self.depth_stack.items.len != 0) {
            self.depth_stack.items[self.depth_stack.items.len - 1].has_children = true;
            try self.out.writeByte('>');
            self.state = .document;
        }
    }

    fn writeNodeIndent(self: *XmlWriter) Err!void {
        try self.writeIndent(self.depth_stack.items.len, self.indent);
    }

    fn writeIndent(self: *XmlWriter, depth: usize, indent: Indent) Err!void {
        if (isNone(indent) or self.preserve_whitespaces) return;
        for (0..depth) |_| {
            switch (indent) {
                .none => {},
                .spaces => |n| for (0..n) |_| try self.out.writeByte(' '),
                .tabs => try self.out.writeByte('\t'),
            }
        }
    }

    fn writeNewLine(self: *XmlWriter) Err!void {
        if (!isNone(self.indent) and !self.preserve_whitespaces) try self.out.writeByte('\n');
    }
};

fn isNone(indent: Indent) bool {
    return switch (indent) {
        .none => true,
        else => false,
    };
}

/// The `Display` of the values the writer passes to `svgAttribute`.
fn writeDisplay(w: *std.Io.Writer, value: anytype) std.Io.Writer.Error!void {
    const T = @TypeOf(value);
    switch (@typeInfo(T)) {
        .float, .comptime_float => try writeF32(w, value),
        .int, .comptime_int => try w.print("{d}", .{value}),
        .pointer => try w.writeAll(value),
        else => @compileError("not written as an attribute value: " ++ @typeName(T)),
    }
}

/// Rust's `Display` for `f32`: the shortest decimal that reads back the same,
/// no exponent.
fn writeF32(w: *std.Io.Writer, v: f32) std.Io.Writer.Error!void {
    if (std.math.isNan(v)) return w.writeAll("NaN");
    if (std.math.isInf(v)) return w.writeAll(if (v < 0) "-inf" else "inf");
    var buf: [std.fmt.float.bufferSize(.decimal, f32)]u8 = undefined;
    // The buffer is big enough for every f32 in decimal form.
    const s = std.fmt.float.render(&buf, v, .{ .mode = .decimal }) catch unreachable;
    try w.writeAll(s);
}

/// Rust's `f32::clamp`, which keeps NaN.
fn clampRust(x: f32, lo: f32, hi: f32) f32 {
    if (x < lo) return lo;
    if (x > hi) return hi;
    return x;
}

// Writes the document.

fn writeDefs(tree: *const Tree, opt: *const WriteOptions, xml: *XmlWriter, write_text_paths: bool) Err!void {
    try xml.startSvgElement(.defs);
    for (tree.linear_gradients.items) |lg| {
        try xml.startSvgElement(.linear_gradient);
        try writeIdAttribute(xml, lg.base.id, opt);
        try xml.svgAttribute(.x1, lg.x1);
        try xml.svgAttribute(.y1, lg.y1);
        try xml.svgAttribute(.x2, lg.x2);
        try xml.svgAttribute(.y2, lg.y2);
        try writeBaseGrad(&lg.base, opt, xml);
        try xml.endElement();
    }

    for (tree.radial_gradients.items) |rg| {
        try xml.startSvgElement(.radial_gradient);
        try writeIdAttribute(xml, rg.base.id, opt);
        try xml.svgAttribute(.cx, rg.cx);
        try xml.svgAttribute(.cy, rg.cy);
        try xml.svgAttribute(.r, rg.r);
        try xml.svgAttribute(.fx, rg.fx);
        try xml.svgAttribute(.fy, rg.fy);
        try writeBaseGrad(&rg.base, opt, xml);
        try xml.endElement();
    }

    for (tree.patterns.items) |pattern| {
        try xml.startSvgElement(.pattern);
        try writeIdAttribute(xml, pattern.id, opt);
        try writeRectAttrs(xml, pattern.rect);
        try writeUnits(xml, .pattern_units, pattern.units, .object_bounding_box);
        try writeUnits(xml, .pattern_content_units, pattern.content_units, .user_space_on_use);
        try writeTransform(xml, .pattern_transform, pattern.transform, opt);

        try writeElements(&pattern.root, false, opt, xml);

        try xml.endElement();
    }

    if (write_text_paths) try writeTextPathPaths(&tree.root, opt, xml);

    try writeFilters(tree, opt, xml);

    for (tree.clip_paths.items) |clip| {
        try xml.startSvgElement(.clip_path);
        try writeIdAttribute(xml, clip.id, opt);
        try writeTransform(xml, .transform, clip.transform, opt);

        if (clip.clip_path) |sub| try writeFuncIri(xml, .clip_path, sub.id, opt);

        try writeElements(&clip.root, true, opt, xml);

        try xml.endElement();
    }

    for (tree.masks.items) |mask| {
        try xml.startSvgElement(.mask);
        try writeIdAttribute(xml, mask.id, opt);
        if (mask.kind == .alpha) try xml.svgAttribute(.mask_type, "alpha");
        if (mask.color_interpolation == .linear_rgb) try xml.svgAttribute(.color_interpolation, "linearRGB");
        try writeUnits(xml, .mask_units, .user_space_on_use, .object_bounding_box);
        try writeRectAttrs(xml, mask.rect);

        if (mask.mask) |sub| try writeFuncIri(xml, .mask, sub.id, opt);

        try writeElements(&mask.root, false, opt, xml);

        try xml.endElement();
    }
    try xml.endElement(); // end EId::Defs
}

fn hasTextPaths(parent: *const Group) bool {
    for (parent.children.items) |node| {
        switch (node) {
            .group => |g| if (hasTextPaths(g)) return true,
            .text => |text| {
                for (text.chunks) |*chunk| if (chunk.text_flow == .path) return true;
            },
            else => {},
        }
        var need_path = false;
        node.subroots(&need_path, subrootHasTextPaths) catch unreachable;
        if (need_path) return true;
    }
    return false;
}

fn subrootHasTextPaths(need_path: *bool, g: *const Group) error{}!void {
    if (!need_path.* and hasTextPaths(g)) need_path.* = true;
}

/// Writes the `path` elements for text paths.
fn writeTextPathPaths(parent: *const Group, opt: *const WriteOptions, xml: *XmlWriter) Err!void {
    for (parent.children.items) |node| {
        switch (node) {
            .group => |g| try writeTextPathPaths(g, opt, xml),
            .text => |text| {
                for (text.chunks) |*chunk| {
                    if (chunk.text_flow == .path) {
                        const text_path = chunk.text_flow.path;
                        const path: tr.Path = .{
                            .id = text_path.id,
                            .visible = true,
                            .data = text_path.path,
                        };
                        try writePath(&path, false, .identity, null, opt, xml);
                    }
                }
            },
            else => {},
        }

        var ctx: TextPathCtx = .{ .opt = opt, .xml = xml };
        try node.subroots(&ctx, subrootWriteTextPathPaths);
    }
}

const TextPathCtx = struct {
    opt: *const WriteOptions,
    xml: *XmlWriter,
};

fn subrootWriteTextPathPaths(ctx: *TextPathCtx, g: *const Group) Err!void {
    try writeTextPathPaths(g, ctx.opt, ctx.xml);
}

fn writeElements(parent: *const Group, is_clip_path: bool, opt: *const WriteOptions, xml: *XmlWriter) Err!void {
    for (parent.children.items) |n| try writeElement(n, is_clip_path, opt, xml);
}

fn writeElement(node: Node, is_clip_path: bool, opt: *const WriteOptions, xml: *XmlWriter) Err!void {
    switch (node) {
        .path => |p| try writePath(p, is_clip_path, .identity, null, opt, xml),
        .image => |img| {
            try xml.startSvgElement(.image);
            if (img.id.len != 0) try writeIdAttribute(xml, img.id, opt);

            try xml.svgAttribute(.width, img.size.width);
            try xml.svgAttribute(.height, img.size.height);

            try writeVisibility(xml, img.visible);

            switch (img.rendering_mode) {
                .optimize_quality => {},
                .optimize_speed => try xml.svgAttribute(.image_rendering, "optimizeSpeed"),
                .smooth => try xml.attribute(AId.style.toStr(), "image-rendering:smooth"),
                .high_quality => try xml.attribute(AId.style.toStr(), "image-rendering:high-quality"),
                .crisp_edges => try xml.attribute(AId.style.toStr(), "image-rendering:crisp-edges"),
                .pixelated => try xml.attribute(AId.style.toStr(), "image-rendering:pixelated"),
            }

            try writeImageData(xml, img.kind);

            try xml.endElement();
        },
        .group => |g| try writeGroupElement(g, is_clip_path, opt, xml),
        .text => |text| {
            if (opt.preserve_text) {
                try xml.startSvgElement(.text);

                if (text.id.len != 0) try writeIdAttribute(xml, text.id, opt);

                try xml.attribute("xml:space", "preserve");

                switch (text.writing_mode) {
                    .left_to_right => {},
                    .top_to_bottom => try xml.svgAttribute(.writing_mode, "tb"),
                }

                switch (text.rendering_mode) {
                    .optimize_speed => try xml.svgAttribute(.text_rendering, "optimizeSpeed"),
                    .geometric_precision => try xml.svgAttribute(.text_rendering, "geometricPrecision"),
                    .optimize_legibility => {},
                }

                if (anyNonZero(text.rotate)) try writeNumbers(xml, .rotate, text.rotate);

                if (anyNonZero(text.dx)) try writeNumbers(xml, .dx, text.dx);

                if (anyNonZero(text.dy)) try writeNumbers(xml, .dy, text.dy);

                xml.preserve_whitespaces = true;

                for (text.chunks) |*chunk| {
                    if (chunk.text_flow == .path) {
                        const text_path = chunk.text_flow.path;
                        try xml.startSvgElement(.text_path);

                        try xml.attrFmt("xlink:href", "#{s}{s}", .{ opt.id_prefix orelse "", text_path.id });

                        if (text_path.start_offset != 0) try xml.svgAttribute(.start_offset, text_path.start_offset);
                    }

                    try xml.startSvgElement(.tspan);

                    if (chunk.x) |x| try xml.svgAttribute(.x, x);

                    if (chunk.y) |y| try xml.svgAttribute(.y, y);

                    switch (chunk.anchor) {
                        .start => {},
                        .middle => try xml.svgAttribute(.text_anchor, "middle"),
                        .end => try xml.svgAttribute(.text_anchor, "end"),
                    }

                    for (chunk.spans.items) |*span| {
                        // Decorations go before the span itself, so that the
                        // stroke of the span does not touch the text, and the
                        // baseline shifts after it, since they depend on the font size.
                        const Deco = struct { name: []const u8, style: tr.TextDecorationStyle };
                        var decos_buf: [3]Deco = undefined;
                        var decos_len: usize = 0;
                        if (span.decoration.underline) |d| {
                            decos_buf[decos_len] = .{ .name = "underline", .style = d };
                            decos_len += 1;
                        }
                        if (span.decoration.line_through) |d| {
                            decos_buf[decos_len] = .{ .name = "line-through", .style = d };
                            decos_len += 1;
                        }
                        if (span.decoration.overline) |d| {
                            decos_buf[decos_len] = .{ .name = "overline", .style = d };
                            decos_len += 1;
                        }
                        const decorations = decos_buf[0..decos_len];

                        var paint_order: tr.PaintOrder = .fill_and_stroke;
                        for (decorations) |deco| {
                            try xml.startSvgElement(.tspan);
                            try xml.attribute(AId.text_decoration.toStr(), deco.name);
                            try writeFill(deco.style.fill, false, opt, xml);
                            try writeStroke(deco.style.stroke, opt, xml);
                            try writeTextPaintOrder(deco.style.paint_order, paint_order, xml);
                            paint_order = deco.style.paint_order;
                        }

                        try writeSpan(is_clip_path, opt, xml, chunk, span, paint_order);

                        // End for each tspan we needed to create for decorations.
                        for (decorations) |_| try xml.endElement();
                    }
                    try xml.endElement();

                    // End textPath element.
                    if (chunk.text_flow == .path) try xml.endElement();
                }

                try xml.endElement();
                xml.preserve_whitespaces = false;
            } else {
                try writeGroupElement(&text.flattened, is_clip_path, opt, xml);
            }
        },
    }
}

fn anyNonZero(list: []const f32) bool {
    for (list) |v| if (v != 0) return true;
    return false;
}

fn writeGroupElement(g: *const Group, is_clip_path: bool, opt: *const WriteOptions, xml: *XmlWriter) Err!void {
    if (is_clip_path) {
        // A `clipPath` in SVG has no groups, only shapes and text. In usvg a
        // `clip-path` can only be set on a group, so a `clipPath` child that
        // has a `clip-path` ends up inside a group. That group is skipped here
        // and its children are written. Text is turned into groups too.
        for (g.children.items) |child| {
            switch (child) {
                .group => |child_group| try writeGroupElement(child_group, is_clip_path, opt, xml),
                .path => |child_path| {
                    const clip_id: ?[]const u8 = if (g.clip_path) |cp| cp.id else null;
                    try writePath(child_path, is_clip_path, g.transform, clip_id, opt, xml);
                },
                else => {},
            }
        }
        return;
    }

    try xml.startSvgElement(.g);
    if (g.id.len != 0) try writeIdAttribute(xml, g.id, opt);

    if (g.clip_path) |clip| try writeFuncIri(xml, .clip_path, clip.id, opt);

    if (g.mask) |mask| try writeFuncIri(xml, .mask, mask.id, opt);

    if (g.filters.len != 0) {
        xml.scratch.clearRetainingCapacity();
        const w = &xml.scratch.writer;
        const prefix = opt.id_prefix orelse "";
        for (g.filters, 0..) |flt, i| {
            if (i != 0) try w.writeByte(' ');
            try w.print("url(#{s}{s})", .{ prefix, flt.id });
        }
        try xml.attribute(AId.filter.toStr(), xml.scratch.written());
    }

    if (g.opacity != 1) try xml.svgAttribute(.opacity, g.opacity);

    try writeTransform(xml, .transform, g.transform, opt);

    if (g.blend_mode != .normal or g.isolate) {
        // For reasons unknown, `mix-blend-mode` and `isolation` must be written
        // as `style` attribute.
        const isolation: []const u8 = if (g.isolate) "isolate" else "auto";
        try xml.attrFmt(AId.style.toStr(), "mix-blend-mode:{s};isolation:{s}", .{ g.blend_mode.name(), isolation });
    }

    try writeElements(g, false, opt, xml);

    try xml.endElement();
}

fn writeIdAttribute(xml: *XmlWriter, id: []const u8, opt: *const WriteOptions) Err!void {
    std.debug.assert(id.len != 0);
    if (opt.id_prefix) |prefix| {
        try xml.attrFmt("id", "{s}{s}", .{ prefix, id });
    } else {
        try xml.attribute("id", id);
    }
}

fn writeColor(xml: *XmlWriter, aid: AId, c: tr.Color) Err!void {
    const chars = "0123456789abcdef";
    const buf = [7]u8{
        '#',
        chars[c.red >> 4],
        chars[c.red & 0xf],
        chars[c.green >> 4],
        chars[c.green & 0xf],
        chars[c.blue >> 4],
        chars[c.blue & 0xf],
    };
    try xml.attribute(aid.toStr(), &buf);
}

fn unitsName(units: tr.Units) []const u8 {
    return switch (units) {
        .user_space_on_use => "userSpaceOnUse",
        .object_bounding_box => "objectBoundingBox",
    };
}

fn writeUnits(xml: *XmlWriter, aid: AId, units: tr.Units, def: tr.Units) Err!void {
    if (units != def) try xml.attribute(aid.toStr(), unitsName(units));
}

fn isDefaultTransform(ts: tr.Transform) bool {
    return ts.sx == 1 and ts.ky == 0 and ts.kx == 0 and ts.sy == 1 and ts.tx == 0 and ts.ty == 0;
}

fn writeTransform(xml: *XmlWriter, aid: AId, ts: tr.Transform, opt: *const WriteOptions) Err!void {
    if (isDefaultTransform(ts)) return;
    xml.scratch.clearRetainingCapacity();
    const w = &xml.scratch.writer;
    try w.writeAll("matrix(");
    try writeNum(w, ts.sx, opt.transforms_precision);
    try w.writeByte(' ');
    try writeNum(w, ts.ky, opt.transforms_precision);
    try w.writeByte(' ');
    try writeNum(w, ts.kx, opt.transforms_precision);
    try w.writeByte(' ');
    try writeNum(w, ts.sy, opt.transforms_precision);
    try w.writeByte(' ');
    try writeNum(w, ts.tx, opt.transforms_precision);
    try w.writeByte(' ');
    try writeNum(w, ts.ty, opt.transforms_precision);
    try w.writeByte(')');
    try xml.attribute(aid.toStr(), xml.scratch.written());
}

fn writeVisibility(xml: *XmlWriter, value: bool) Err!void {
    if (!value) try xml.attribute(AId.visibility.toStr(), "hidden");
}

fn writeFuncIri(xml: *XmlWriter, aid: AId, id: []const u8, opt: *const WriteOptions) Err!void {
    std.debug.assert(id.len != 0);
    try xml.attrFmt(aid.toStr(), "url(#{s}{s})", .{ opt.id_prefix orelse "", id });
}

fn writeRectAttrs(xml: *XmlWriter, r: anytype) Err!void {
    try xml.svgAttribute(.x, r.x());
    try xml.svgAttribute(.y, r.y());
    try xml.svgAttribute(.width, r.width());
    try xml.svgAttribute(.height, r.height());
}

/// Numbers separated by spaces.
fn writeNumbers(xml: *XmlWriter, aid: AId, list: []const f32) Err!void {
    xml.scratch.clearRetainingCapacity();
    const w = &xml.scratch.writer;
    for (list, 0..) |n, i| {
        if (i != 0) try w.writeByte(' ');
        try writeF32(w, n);
    }
    try xml.attribute(aid.toStr(), xml.scratch.written());
}

/// A colour as `write_filter_color` writes it: each channel rounded to 0..255.
fn writeFilterColor(xml: *XmlWriter, aid: AId, color: anytype) Err!void {
    const to_u8 = struct {
        fn f(c: f32) u8 {
            return std.math.lossyCast(u8, @round(c * 255.0));
        }
    }.f;
    try writeColor(xml, aid, tr.Color.rgb(to_u8(color.r), to_u8(color.g), to_u8(color.b)));
}

/// `write_flood`: the colour, and its alpha as the opacity.
fn writeFlood(xml: *XmlWriter, color: anytype, opacity: f32) Err!void {
    try writeFilterColor(xml, .flood_color, color);
    // `Color::with_opacity(opacity).a`.
    const a = clampRust(color.a, 0, 1) * clampRust(opacity, 0, 1);
    try xml.svgAttribute(.flood_opacity, a);
}

fn writeFilterInput(xml: *XmlWriter, aid: AId, input: anytype) Err!void {
    switch (input) {
        .source_graphic => try xml.attribute(aid.toStr(), "SourceGraphic"),
        .source_alpha => try xml.attribute(aid.toStr(), "SourceAlpha"),
        .result => |index| try xml.attrFmt(aid.toStr(), "result{d}", .{index + 1}),
    }
}

fn writeFilterPrimitiveAttrs(xml: *XmlWriter, index: usize, fe: anytype) Err!void {
    const subregion = fe.subregion;
    if (subregion.x) |v| try xml.svgAttribute(.x, v);
    if (subregion.y) |v| try xml.svgAttribute(.y, v);
    if (subregion.width) |v| try xml.svgAttribute(.width, v);
    if (subregion.height) |v| try xml.svgAttribute(.height, v);

    try xml.attribute(AId.color_interpolation_filters.toStr(), fe.color_interpolation.keyword());

    if (fe.primitive != .merge) {
        const input_names = [_]AId{ .in, .in2 };
        for (input_names, 0..) |aid, i| {
            if (i >= fe.inputs.len) break;
            try writeFilterInput(xml, aid, fe.inputs[i]);
        }
    }

    try xml.attrFmt(AId.result.toStr(), "result{d}", .{index + 1});
}

fn writeFilterTransferFunction(xml: *XmlWriter, eid: EId, fe: anytype) Err!void {
    try xml.startSvgElement(eid);
    try xml.svgAttribute(.type, fe.keyword());

    switch (fe) {
        .identity => {},
        .table, .discrete => |values| try writeNumbers(xml, .table_values, values),
        .linear => |l| {
            try xml.svgAttribute(.slope, l.slope);
            try xml.svgAttribute(.intercept, l.intercept);
        },
        .gamma => |g| {
            try xml.svgAttribute(.amplitude, g.amplitude);
            try xml.svgAttribute(.exponent, g.exponent);
            try xml.svgAttribute(.offset, g.offset);
        },
    }

    try xml.endElement();
}

/// Two numbers with a space between them.
fn writePair(xml: *XmlWriter, aid: AId, a: f32, b: f32) Err!void {
    xml.scratch.clearRetainingCapacity();
    const w = &xml.scratch.writer;
    try writeF32(w, a);
    try w.writeByte(' ');
    try writeF32(w, b);
    try xml.attribute(aid.toStr(), xml.scratch.written());
}

fn writeLightSource(xml: *XmlWriter, light: anytype) Err!void {
    switch (light) {
        .distant => |l| {
            try xml.startSvgElement(.fe_distant_light);
            try xml.svgAttribute(.azimuth, l.azimuth);
            try xml.svgAttribute(.elevation, l.elevation);
        },
        .point => |l| {
            try xml.startSvgElement(.fe_point_light);
            try xml.svgAttribute(.x, l.x);
            try xml.svgAttribute(.y, l.y);
            try xml.svgAttribute(.z, l.z);
        },
        .spot => |l| {
            try xml.startSvgElement(.fe_spot_light);
            try xml.svgAttribute(.x, l.x);
            try xml.svgAttribute(.y, l.y);
            try xml.svgAttribute(.z, l.z);
            try xml.svgAttribute(.points_at_x, l.points_at_x);
            try xml.svgAttribute(.points_at_y, l.points_at_y);
            try xml.svgAttribute(.points_at_z, l.points_at_z);
            try xml.svgAttribute(.specular_exponent, l.specular_exponent);
            if (l.limiting_cone_angle) |n| try xml.svgAttribute(.limiting_cone_angle, n);
        },
    }
    try xml.endElement();
}

fn writeFilters(tree: *const Tree, opt: *const WriteOptions, xml: *XmlWriter) Err!void {
    var written_fe_image_nodes: std.ArrayList([]const u8) = .empty;
    for (tree.filters.items) |flt| {
        const region = flt.rect();
        const nodes = flt.nodes;
        for (nodes) |fe| {
            if (fe.primitive == .image) {
                const root = fe.primitive.image;
                if (root.children.items.len != 0) {
                    const child = root.children.items[0];
                    var seen = false;
                    for (written_fe_image_nodes.items) |id| {
                        if (std.mem.eql(u8, id, child.id())) seen = true;
                    }
                    if (!seen) {
                        try writeElement(child, false, opt, xml);
                        try written_fe_image_nodes.append(xml.arena, child.id());
                    }
                }
            }
        }

        try xml.startSvgElement(.filter);
        try writeIdAttribute(xml, flt.id, opt);
        try xml.svgAttribute(.x, region.x());
        try xml.svgAttribute(.y, region.y());
        try xml.svgAttribute(.width, region.width());
        try xml.svgAttribute(.height, region.height());
        try writeUnits(xml, .filter_units, .user_space_on_use, .object_bounding_box);

        for (nodes, 0..) |fe, index| {
            switch (fe.primitive) {
                .drop_shadow => |shadow| {
                    try xml.startSvgElement(.fe_drop_shadow);
                    try writeFilterPrimitiveAttrs(xml, index, fe);
                    try writePair(xml, .std_deviation, shadow.std_dev_x, shadow.std_dev_y);
                    try xml.svgAttribute(.dx, shadow.dx);
                    try xml.svgAttribute(.dy, shadow.dy);
                    try writeFlood(xml, shadow.color, shadow.opacity);
                    try xml.endElement();
                },
                .gaussian_blur => |blur| {
                    try xml.startSvgElement(.fe_gaussian_blur);
                    try writeFilterPrimitiveAttrs(xml, index, fe);
                    try writePair(xml, .std_deviation, blur.std_dev_x, blur.std_dev_y);
                    try xml.endElement();
                },
                .offset => |offset| {
                    try xml.startSvgElement(.fe_offset);
                    try writeFilterPrimitiveAttrs(xml, index, fe);
                    try xml.svgAttribute(.dx, offset.dx);
                    try xml.svgAttribute(.dy, offset.dy);
                    try xml.endElement();
                },
                .blend => |blend| {
                    try xml.startSvgElement(.fe_blend);
                    try writeFilterPrimitiveAttrs(xml, index, fe);
                    try xml.svgAttribute(.mode, blend.mode.keyword());
                    try xml.endElement();
                },
                .flood => |flood| {
                    try xml.startSvgElement(.fe_flood);
                    try writeFilterPrimitiveAttrs(xml, index, fe);
                    try writeFlood(xml, flood.color, flood.opacity);
                    try xml.endElement();
                },
                .composite => |composite| {
                    try xml.startSvgElement(.fe_composite);
                    try writeFilterPrimitiveAttrs(xml, index, fe);
                    try xml.svgAttribute(.operator, composite.operator.keyword());

                    switch (composite.operator) {
                        .arithmetic => |a| {
                            try xml.svgAttribute(.k1, a.k1);
                            try xml.svgAttribute(.k2, a.k2);
                            try xml.svgAttribute(.k3, a.k3);
                            try xml.svgAttribute(.k4, a.k4);
                        },
                        else => {},
                    }

                    try xml.endElement();
                },
                .merge => {
                    try xml.startSvgElement(.fe_merge);
                    try writeFilterPrimitiveAttrs(xml, index, fe);
                    for (fe.inputs) |input| {
                        try xml.startSvgElement(.fe_merge_node);
                        try writeFilterInput(xml, .in, input);
                        try xml.endElement();
                    }

                    try xml.endElement();
                },
                .tile => {
                    try xml.startSvgElement(.fe_tile);
                    try writeFilterPrimitiveAttrs(xml, index, fe);
                    try xml.endElement();
                },
                .image => |root| {
                    try xml.startSvgElement(.fe_image);
                    try writeFilterPrimitiveAttrs(xml, index, fe);
                    if (root.children.items.len != 0) {
                        const child = root.children.items[0];
                        try xml.attrFmt("xlink:href", "#{s}{s}", .{ opt.id_prefix orelse "", child.id() });
                    }

                    try xml.endElement();
                },
                .component_transfer => |transfer| {
                    try xml.startSvgElement(.fe_component_transfer);
                    try writeFilterPrimitiveAttrs(xml, index, fe);

                    try writeFilterTransferFunction(xml, .fe_func_r, transfer.red);
                    try writeFilterTransferFunction(xml, .fe_func_g, transfer.green);
                    try writeFilterTransferFunction(xml, .fe_func_b, transfer.blue);
                    try writeFilterTransferFunction(xml, .fe_func_a, transfer.alpha);

                    try xml.endElement();
                },
                .color_matrix => |matrix| {
                    try xml.startSvgElement(.fe_color_matrix);
                    try writeFilterPrimitiveAttrs(xml, index, fe);

                    try xml.svgAttribute(.type, matrix.keyword());
                    switch (matrix) {
                        .matrix => |*values| try writeNumbers(xml, .values, values),
                        .saturate, .hue_rotate => |value| try xml.svgAttribute(.values, value),
                        .luminance_to_alpha => {},
                    }

                    try xml.endElement();
                },
                .convolve_matrix => |matrix| {
                    try xml.startSvgElement(.fe_convolve_matrix);
                    try writeFilterPrimitiveAttrs(xml, index, fe);

                    try writePairInt(xml, .order, matrix.order_x, matrix.order_y);
                    try writeNumbers(xml, .kernel_matrix, matrix.kernel);
                    if (matrix.divisor) |divisor| try xml.svgAttribute(.divisor, divisor);
                    try xml.svgAttribute(.bias, matrix.bias);
                    if (matrix.target_x) |target_x| try xml.svgAttribute(.target_x, target_x);
                    if (matrix.target_y) |target_y| try xml.svgAttribute(.target_y, target_y);
                    try xml.svgAttribute(.edge_mode, matrix.edge_mode.keyword());
                    const preserve: []const u8 = if (matrix.preserve_alpha) "true" else "false";
                    try xml.svgAttribute(.preserve_alpha, preserve);

                    try xml.endElement();
                },
                .morphology => |morphology| {
                    try xml.startSvgElement(.fe_morphology);
                    try writeFilterPrimitiveAttrs(xml, index, fe);

                    try xml.svgAttribute(.operator, morphology.operator.keyword());
                    try writePair(xml, .radius, morphology.radius_x, morphology.radius_y);

                    try xml.endElement();
                },
                .displacement_map => |map| {
                    try xml.startSvgElement(.fe_displacement_map);
                    try writeFilterPrimitiveAttrs(xml, index, fe);

                    try xml.svgAttribute(.scale, map.scale);

                    try xml.svgAttribute(.x_channel_selector, map.x_channel.keyword());
                    try xml.svgAttribute(.y_channel_selector, map.y_channel.keyword());

                    try xml.endElement();
                },
                .turbulence => |turbulence| {
                    try xml.startSvgElement(.fe_turbulence);
                    try writeFilterPrimitiveAttrs(xml, index, fe);

                    try writePair(xml, .base_frequency, turbulence.base_frequency_x, turbulence.base_frequency_y);
                    try xml.svgAttribute(.num_octaves, turbulence.num_octaves);
                    try xml.svgAttribute(.seed, turbulence.seed);
                    const stitch: []const u8 = if (turbulence.stitch_tiles) "stitch" else "noStitch";
                    try xml.svgAttribute(.stitch_tiles, stitch);
                    try xml.svgAttribute(.type, turbulence.kind.keyword());

                    try xml.endElement();
                },
                .diffuse_lighting => |light| {
                    try xml.startSvgElement(.fe_diffuse_lighting);
                    try writeFilterPrimitiveAttrs(xml, index, fe);

                    try xml.svgAttribute(.surface_scale, light.surface_scale);
                    try xml.svgAttribute(.diffuse_constant, light.diffuse_constant);
                    try writeFilterColor(xml, .lighting_color, light.lighting_color);
                    try writeLightSource(xml, light.light_source);

                    try xml.endElement();
                },
                .specular_lighting => |light| {
                    try xml.startSvgElement(.fe_specular_lighting);
                    try writeFilterPrimitiveAttrs(xml, index, fe);

                    try xml.svgAttribute(.surface_scale, light.surface_scale);
                    try xml.svgAttribute(.specular_constant, light.specular_constant);
                    try xml.svgAttribute(.specular_exponent, light.specular_exponent);
                    try writeFilterColor(xml, .lighting_color, light.lighting_color);
                    try writeLightSource(xml, light.light_source);

                    try xml.endElement();
                },
            }
        }

        try xml.endElement();
    }
}

/// Two integers with a space between them.
fn writePairInt(xml: *XmlWriter, aid: AId, a: anytype, b: anytype) Err!void {
    try xml.attrFmt(aid.toStr(), "{d} {d}", .{ a, b });
}

fn writeImageData(xml: *XmlWriter, kind: tr.ImageKind) Err!void {
    var nested: std.Io.Writer.Allocating = .init(xml.arena);
    const picture: struct { mime: []const u8, data: []const u8 } = switch (kind) {
        .jpeg => |data| .{ .mime = "jpeg", .data = data },
        .png => |data| .{ .mime = "png", .data = data },
        .gif => |data| .{ .mime = "gif", .data = data },
        .webp => |data| .{ .mime = "webp", .data = data },
        .svg => |svg| blk: {
            try write(xml.arena, svg, .{}, &nested.writer);
            break :blk .{ .mime = "svg+xml", .data = nested.written() };
        },
    };

    const encoded = try xml.arena.alloc(u8, std.base64.standard.Encoder.calcSize(picture.data.len));
    _ = std.base64.standard.Encoder.encode(encoded, picture.data);

    try xml.attrFmt("xlink:href", "data:image/{s};base64, {s}", .{ picture.mime, encoded });
}

fn hasXlink(parent: *const Group) bool {
    for (parent.children.items) |node| {
        switch (node) {
            .group => |g| {
                for (g.filters) |flt| {
                    for (flt.nodes) |n| if (n.primitive == .image) return true;
                }

                if (g.mask) |mask| {
                    if (hasXlink(&mask.root)) return true;

                    if (mask.mask) |sub_mask| {
                        if (hasXlink(&sub_mask.root)) return true;
                    }
                }

                if (hasXlink(g)) return true;
            },
            .image => return true,
            .text => |text| {
                for (text.chunks) |*chunk| if (chunk.text_flow == .path) return true;
            },
            .path => {},
        }

        var present = false;
        node.subroots(&present, subrootHasXlink) catch unreachable;
        if (present) return true;
    }

    return false;
}

fn subrootHasXlink(present: *bool, g: *const Group) error{}!void {
    const r = hasXlink(g);
    present.* = present.* or r;
}

fn writeBaseGrad(g: *const tr.BaseGradient, opt: *const WriteOptions, xml: *XmlWriter) Err!void {
    try writeUnits(xml, .gradient_units, g.units, .object_bounding_box);
    try writeTransform(xml, .gradient_transform, g.transform, opt);

    switch (g.spread_method) {
        .pad => {},
        .reflect => try xml.svgAttribute(.spread_method, "reflect"),
        .repeat => try xml.svgAttribute(.spread_method, "repeat"),
    }

    if (g.color_interpolation == .linear_rgb) try xml.svgAttribute(.color_interpolation, "linearRGB");

    for (g.stops) |s| {
        try xml.startSvgElement(.stop);
        try xml.svgAttribute(.offset, s.offset);
        try writeColor(xml, .stop_color, s.color);
        if (s.opacity != 1) try xml.svgAttribute(.stop_opacity, s.opacity);

        try xml.endElement();
    }
}

fn writePath(
    path: *const tr.Path,
    is_clip_path: bool,
    path_transform: tr.Transform,
    clip_path: ?[]const u8,
    opt: *const WriteOptions,
    xml: *XmlWriter,
) Err!void {
    try xml.startSvgElement(.path);
    if (path.id.len != 0) try writeIdAttribute(xml, path.id, opt);

    try writeFill(path.fill, is_clip_path, opt, xml);
    try writeStroke(path.stroke, opt, xml);

    try writeVisibility(xml, path.visible);

    if (path.paint_order == .stroke_and_fill) try xml.svgAttribute(.paint_order, "stroke");

    switch (path.rendering_mode) {
        .optimize_speed => try xml.svgAttribute(.shape_rendering, "optimizeSpeed"),
        .crisp_edges => try xml.svgAttribute(.shape_rendering, "crispEdges"),
        .geometric_precision => {},
    }

    if (clip_path) |id| try writeFuncIri(xml, .clip_path, id, opt);

    try writeTransform(xml, .transform, path_transform, opt);

    // The segments, each followed by a space; the last space is dropped.
    xml.scratch.clearRetainingCapacity();
    {
        const w = &xml.scratch.writer;
        var it = path.data.segments();
        const p = opt.coordinates_precision;
        while (it.next()) |seg| switch (seg) {
            .move_to => |pt| {
                try w.writeAll("M ");
                try writeNum(w, pt.x, p);
                try w.writeByte(' ');
                try writeNum(w, pt.y, p);
                try w.writeByte(' ');
            },
            .line_to => |pt| {
                try w.writeAll("L ");
                try writeNum(w, pt.x, p);
                try w.writeByte(' ');
                try writeNum(w, pt.y, p);
                try w.writeByte(' ');
            },
            .quad_to => |pts| {
                try w.writeAll("Q ");
                try writeNum(w, pts[0].x, p);
                try w.writeByte(' ');
                try writeNum(w, pts[0].y, p);
                try w.writeByte(' ');
                try writeNum(w, pts[1].x, p);
                try w.writeByte(' ');
                try writeNum(w, pts[1].y, p);
                try w.writeByte(' ');
            },
            .cubic_to => |pts| {
                try w.writeAll("C ");
                try writeNum(w, pts[0].x, p);
                try w.writeByte(' ');
                try writeNum(w, pts[0].y, p);
                try w.writeByte(' ');
                try writeNum(w, pts[1].x, p);
                try w.writeByte(' ');
                try writeNum(w, pts[1].y, p);
                try w.writeByte(' ');
                try writeNum(w, pts[2].x, p);
                try w.writeByte(' ');
                try writeNum(w, pts[2].y, p);
                try w.writeByte(' ');
            },
            .close => try w.writeAll("Z "),
        };
    }
    const d = xml.scratch.written();
    try xml.attribute("d", d[0 .. d.len - @intFromBool(d.len != 0)]);

    try xml.endElement();
}

fn writeFill(fill: ?tr.Fill, is_clip_path: bool, opt: *const WriteOptions, xml: *XmlWriter) Err!void {
    if (fill) |f| {
        try writePaint(.fill, f.paint, opt, xml);

        if (f.opacity != 1) try xml.svgAttribute(.fill_opacity, f.opacity);

        if (f.rule != .non_zero) {
            const name: AId = if (is_clip_path) .clip_rule else .fill_rule;
            try xml.svgAttribute(name, "evenodd");
        }
    } else {
        try xml.svgAttribute(.fill, "none");
    }
}

fn writeStroke(stroke: ?tr.Stroke, opt: *const WriteOptions, xml: *XmlWriter) Err!void {
    if (stroke) |s| {
        try writePaint(.stroke, s.paint, opt, xml);

        if (s.opacity != 1) try xml.svgAttribute(.stroke_opacity, s.opacity);

        if (!scalar.approxZeroUlps(s.dashoffset, 4)) try xml.svgAttribute(.stroke_dashoffset, s.dashoffset);

        if (s.miterlimit != 4) try xml.svgAttribute(.stroke_miterlimit, s.miterlimit);

        if (s.width != 1) try xml.svgAttribute(.stroke_width, s.width);

        switch (s.linecap) {
            .butt => {},
            .round => try xml.svgAttribute(.stroke_linecap, "round"),
            .square => try xml.svgAttribute(.stroke_linecap, "square"),
        }

        switch (s.linejoin) {
            .miter => {},
            .miter_clip => try xml.svgAttribute(.stroke_linejoin, "miter-clip"),
            .round => try xml.svgAttribute(.stroke_linejoin, "round"),
            .bevel => try xml.svgAttribute(.stroke_linejoin, "bevel"),
        }

        if (s.dasharray) |array| try writeNumbers(xml, .stroke_dasharray, array);
    } else {
        // Always set `stroke` to `none` to override the parent value. A group
        // with a filter that uses the stroke paint would otherwise leak it to
        // the children.
        try xml.svgAttribute(.stroke, "none");
    }
}

fn writePaint(aid: AId, paint: tr.Paint, opt: *const WriteOptions, xml: *XmlWriter) Err!void {
    switch (paint) {
        .color => |c| try writeColor(xml, aid, c),
        .linear_gradient => |lg| try writeFuncIri(xml, aid, lg.base.id, opt),
        .radial_gradient => |rg| try writeFuncIri(xml, aid, rg.base.id, opt),
        .pattern => |patt| try writeFuncIri(xml, aid, patt.id, opt),
    }
}

/// Writes a number the way `write_num` does: an integer as `i32`, anything else
/// rounded to `precision` digits first, so that `29.999999999999996` comes out
/// as `30`.
fn writeNum(w: *std.Io.Writer, num: f32, precision: u8) std.Io.Writer.Error!void {
    // Integers are written as `i32`.
    if (scalar.approxZeroUlps(num - @trunc(num), 4)) {
        try w.print("{d}", .{std.math.lossyCast(i32, num)});
        return;
    }

    // Round to the precision, so that numbers like 29.999999999999996 are not written.
    // Not exact, but the difference does not show.
    const pow = POW_VEC[precision];
    const v = @round(num * pow) / pow;

    try writeF32(w, v);
}

const POW_VEC = [_]f32{
    1.0,
    10.0,
    100.0,
    1_000.0,
    10_000.0,
    100_000.0,
    1_000_000.0,
    10_000_000.0,
    100_000_000.0,
    1_000_000_000.0,
    10_000_000_000.0,
    100_000_000_000.0,
    1_000_000_000_000.0,
};

/// The `paint-order` of a tspan, only when it differs from the parent's.
fn writeTextPaintOrder(order: tr.PaintOrder, inherited: tr.PaintOrder, xml: *XmlWriter) Err!void {
    if (order != inherited) {
        const value: []const u8 = switch (order) {
            .fill_and_stroke => "normal",
            .stroke_and_fill => "stroke fill",
        };
        try xml.svgAttribute(.paint_order, value);
    }
}

fn writeSpan(
    is_clip_path: bool,
    opt: *const WriteOptions,
    xml: *XmlWriter,
    chunk: *const tr.TextChunk,
    span: *const tr.TextSpan,
    inherited_paint_order: tr.PaintOrder,
) Err!void {
    try xml.startSvgElement(.tspan);

    if (span.font.families.len != 0) {
        var families: std.Io.Writer.Allocating = .init(xml.arena);
        for (span.font.families, 0..) |family, i| {
            if (i != 0) try families.writer.writeAll(", ");
            switch (family) {
                .monospace => try families.writer.writeAll("monospace"),
                .serif => try families.writer.writeAll("serif"),
                .sans_serif => try families.writer.writeAll("sans-serif"),
                .cursive => try families.writer.writeAll("cursive"),
                .fantasy => try families.writer.writeAll("fantasy"),
                .named => |s| {
                    // Only quote when it has to be.
                    if (svgtypes.parseFontFamilies(xml.arena, s)) |_| {
                        try families.writer.writeAll(s);
                    } else |_| {
                        if (opt.use_single_quote) {
                            try families.writer.print("\"{s}\"", .{s});
                        } else {
                            try families.writer.print("'{s}'", .{s});
                        }
                    }
                },
            }
        }
        try xml.attribute(AId.font_family.toStr(), families.written());
    }

    switch (span.font.style) {
        .normal => {},
        .italic => try xml.svgAttribute(.font_style, "italic"),
        .oblique => try xml.svgAttribute(.font_style, "oblique"),
    }

    if (span.font.weight != 400) try xml.svgAttribute(.font_weight, span.font.weight);

    if (span.font.stretch != .normal) {
        const name: []const u8 = switch (span.font.stretch) {
            .condensed => "condensed",
            .extra_condensed => "extra-condensed",
            .ultra_condensed => "ultra-condensed",
            .semi_condensed => "semi-condensed",
            .expanded => "expanded",
            .semi_expanded => "semi-expanded",
            .extra_expanded => "extra-expanded",
            .ultra_expanded => "ultra-expanded",
            .normal => unreachable,
        };
        try xml.svgAttribute(.font_stretch, name);
    }

    try xml.svgAttribute(.font_size, span.font_size);

    try writeVisibility(xml, span.visible);

    if (span.letter_spacing != 0) try xml.svgAttribute(.letter_spacing, span.letter_spacing);

    if (span.word_spacing != 0) try xml.svgAttribute(.word_spacing, span.word_spacing);

    if (span.text_length) |text_length| try xml.svgAttribute(.text_length, text_length);

    if (span.length_adjust == .spacing_and_glyphs) try xml.svgAttribute(.length_adjust, "spacingAndGlyphs");

    if (span.small_caps) try xml.svgAttribute(.font_variant, "small-caps");

    try writeTextPaintOrder(span.paint_order, inherited_paint_order, xml);

    // The style properties, joined by `;`.
    var style: std.Io.Writer.Allocating = .init(xml.arena);
    var style_count: usize = 0;
    if (!span.apply_kerning) {
        try style.writer.writeAll("font-kerning:none");
        style_count += 1;
    }
    if (span.font_features.len != 0) {
        if (style_count != 0) try style.writer.writeByte(';');
        try style.writer.writeAll("font-feature-settings:");
        for (span.font_features, 0..) |f, i| {
            if (i != 0) try style.writer.writeAll(", ");
            try style.writer.writeByte('\'');
            try writeLossyUtf8(&style.writer, &f.tag);
            try style.writer.print("' {d}", .{f.value});
        }
        style_count += 1;
    }
    if (style_count != 0) try xml.attribute(AId.style.toStr(), style.written());

    if (span.dominant_baseline != .auto) {
        const name: []const u8 = switch (span.dominant_baseline) {
            .use_script => "use-script",
            .no_change => "no-change",
            .reset_size => "reset-size",
            .text_before_edge => "text-before-edge",
            .middle => "middle",
            .central => "central",
            .text_after_edge => "text-after-edge",
            .ideographic => "ideographic",
            .alphabetic => "alphabetic",
            .hanging => "hanging",
            .mathematical => "mathematical",
            .auto => unreachable,
        };
        try xml.svgAttribute(.dominant_baseline, name);
    }

    if (span.alignment_baseline != .auto) {
        const name: []const u8 = switch (span.alignment_baseline) {
            .baseline => "baseline",
            .before_edge => "before-edge",
            .text_before_edge => "text-before-edge",
            .middle => "middle",
            .central => "central",
            .after_edge => "after-edge",
            .text_after_edge => "text-after-edge",
            .ideographic => "ideographic",
            .alphabetic => "alphabetic",
            .hanging => "hanging",
            .mathematical => "mathematical",
            .auto => unreachable,
        };
        try xml.svgAttribute(.alignment_baseline, name);
    }

    try writeFill(span.fill, is_clip_path, opt, xml);
    try writeStroke(span.stroke, opt, xml);

    for (span.baseline_shift) |baseline_shift| {
        try xml.startSvgElement(.tspan);
        switch (baseline_shift) {
            .baseline => {},
            .number => |num| try xml.svgAttribute(.baseline_shift, num),
            .subscript => try xml.svgAttribute(.baseline_shift, "sub"),
            .superscript => try xml.svgAttribute(.baseline_shift, "super"),
        }
    }

    const cur_text = chunk.text.items[span.start..span.end];

    // `&` first, then the `<` that `write_text` escapes.
    var escaped: std.Io.Writer.Allocating = .init(xml.arena);
    for (cur_text) |c| {
        if (c == '&') {
            try escaped.writer.writeAll("&amp;");
        } else {
            try escaped.writer.writeByte(c);
        }
    }
    try xml.writeText(escaped.written());

    // End for each tspan we needed to create for baseline_shift.
    for (span.baseline_shift) |_| try xml.endElement();

    try xml.endElement();
}

/// `String::from_utf8_lossy`: each invalid piece, as far as it is a valid start
/// of a character, becomes one U+FFFD.
fn writeLossyUtf8(w: *std.Io.Writer, bytes: []const u8) std.Io.Writer.Error!void {
    var i: usize = 0;
    while (i < bytes.len) {
        const lead = bytes[i];
        const n: usize = switch (lead) {
            0x00...0x7F => 1,
            0xC2...0xDF => 2,
            0xE0...0xEF => 3,
            0xF0...0xF4 => 4,
            else => 0,
        };
        if (n == 0) {
            try w.writeAll("\u{FFFD}");
            i += 1;
            continue;
        }
        // How many bytes are a valid start: the continuation bytes must be in
        // these ranges.
        var valid: usize = 1;
        while (valid < n and i + valid < bytes.len) : (valid += 1) {
            const b = bytes[i + valid];
            const lo: u8 = if (valid == 1) switch (lead) {
                0xE0 => 0xA0,
                0xF0 => 0x90,
                else => 0x80,
            } else 0x80;
            const hi: u8 = if (valid == 1) switch (lead) {
                0xED => 0x9F,
                0xF4 => 0x8F,
                else => 0xBF,
            } else 0xBF;
            if (b < lo or b > hi) break;
        }
        if (valid == n) {
            try w.writeAll(bytes[i .. i + n]);
            i += n;
        } else {
            try w.writeAll("\u{FFFD}");
            i += valid;
        }
    }
}
