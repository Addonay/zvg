//! Port of usvg/src/text/colr.rs: a best-effort translation of a colour
//! glyph (COLR) into an SVG document, which is then parsed as a tree. The font
//! drives the `GlyphPainter` through HarfBuzz's paint callbacks (`font.paintColr`),
//! which replaces skrifa's `PaintSink` that usvg uses.
const std = @import("std");
const Allocator = std.mem.Allocator;
const tree = @import("../tree.zig");
const pathlib = @import("../path/root.zig");
const fontmod = @import("font.zig");
const cache = @import("cache.zig");
const log = std.log.scoped(.zvg);

const FontFile = fontmod.Font;
const Transform = pathlib.Transform;
const Rgba = fontmod.Rgba;
const Point = fontmod.Point;
const ColorStop = fontmod.ColorStop;
const Extend = fontmod.Extend;
const CompositeMode = fontmod.CompositeMode;

/// A 2x3 affine matrix: x' = xx*x + xy*y + dx, y' = yx*x + yy*y + dy. The font
/// passes its own anonymous struct with these fields.
pub const Matrix = struct {
    xx: f32 = 1,
    yx: f32 = 0,
    xy: f32 = 0,
    yy: f32 = 1,
    dx: f32 = 0,
    dy: f32 = 0,

    /// `self * rhs` applies `rhs` first, as skrifa's `Mul`.
    pub fn mul(a: Matrix, b: Matrix) Matrix {
        return .{
            .xx = a.xx * b.xx + a.xy * b.yx,
            .yx = a.yx * b.xx + a.yy * b.yx,
            .xy = a.xx * b.xy + a.xy * b.yy,
            .yy = a.yx * b.xy + a.yy * b.yy,
            .dx = a.xx * b.dx + a.xy * b.dy + a.dx,
            .dy = a.yx * b.dx + a.yy * b.dy + a.dy,
        };
    }

    pub fn eql(a: Matrix, b: Matrix) bool {
        return a.xx == b.xx and a.yx == b.yx and a.xy == b.xy and a.yy == b.yy and a.dx == b.dx and a.dy == b.dy;
    }
};

/// Appends formatted text to a list that lives in an arena.
fn appendFmt(arena: Allocator, list: *std.ArrayList(u8), comptime fmt: []const u8, args: anytype) Allocator.Error!void {
    const s = try std.fmt.allocPrint(arena, fmt, args);
    try list.appendSlice(arena, s);
}

/// The small part of `xmlwriter` that the painter needs: nested elements with
/// attributes. A start tag stays open until the next element or its end.
const Xml = struct {
    arena: Allocator,
    buf: std.ArrayList(u8) = .empty,
    names: std.ArrayList([]const u8) = .empty,
    open: bool = false,

    fn startElement(self: *Xml, name: []const u8) Allocator.Error!void {
        if (self.open) try self.buf.append(self.arena, '>');
        try self.buf.append(self.arena, '<');
        try self.buf.appendSlice(self.arena, name);
        try self.names.append(self.arena, name);
        self.open = true;
    }

    fn writeAttribute(self: *Xml, name: []const u8, value: []const u8) Allocator.Error!void {
        try self.buf.append(self.arena, ' ');
        try self.buf.appendSlice(self.arena, name);
        try self.buf.appendSlice(self.arena, "=\"");
        try self.buf.appendSlice(self.arena, value);
        try self.buf.append(self.arena, '"');
    }

    fn writeAttributeFmt(self: *Xml, name: []const u8, comptime fmt: []const u8, args: anytype) Allocator.Error!void {
        const value = try std.fmt.allocPrint(self.arena, fmt, args);
        try self.writeAttribute(name, value);
    }

    /// Closes every element still open, as `xmlwriter` does at the end.
    fn endDocument(self: *Xml) Allocator.Error!void {
        while (self.names.items.len != 0) try self.endElement();
    }

    fn endElement(self: *Xml) Allocator.Error!void {
        const name = self.names.pop() orelse return;
        if (self.open) {
            try self.buf.appendSlice(self.arena, "/>");
            self.open = false;
        } else {
            try self.buf.appendSlice(self.arena, "</");
            try self.buf.appendSlice(self.arena, name);
            try self.buf.append(self.arena, '>');
        }
    }
};

/// Turns a colour glyph into SVG, as usvg's `GlyphPainter`.
pub const GlyphPainter = struct {
    arena: Allocator,
    font: *const FontFile,
    svg: *Xml,
    path_buf: std.ArrayList(u8) = .empty,
    gradient_index: usize = 1,
    clip_path_index: usize = 1,
    foreground_color: Rgba = .{ .red = 0, .green = 0, .blue = 0, .alpha = 255 },
    transform: Matrix = .{},
    outline_transform: Matrix = .{},
    transforms_stack: std.ArrayList(Matrix) = .empty,
    /// The bounding box of every active clip, in the root coordinate space.
    /// Null means the clip is empty (or its bounds are unknown).
    clip_stack: std.ArrayList(?pathlib.Rect) = .empty,
    /// Where each open group starts in the output. The group's start tag is
    /// written at its end, because HarfBuzz gives the composite mode then.
    group_marks: std.ArrayList(usize) = .empty,
    /// A glyph clip that has not been written. When only transforms and then a
    /// paint follow, the outline is painted instead: a clip and a covering
    /// rectangle would soften the edges twice.
    pending: ?u32 = null,
    pending_transforms: std.ArrayList(Matrix) = .empty,

    fn colorOf(self: *const GlyphPainter, is_foreground: bool, rgba: Rgba) Rgba {
        return if (is_foreground) self.foreground_color else rgba;
    }

    fn writeGradientStops(self: *GlyphPainter, stops: []const ColorStop) Allocator.Error!void {
        for (stops) |stop| {
            const stop_color = self.colorOf(stop.is_foreground, stop.color);
            try self.svg.startElement("stop");
            try self.svg.writeAttributeFmt("offset", "{d}", .{stop.offset});
            try writeColorAttribute(self.svg, "stop-color", stop_color);
            const opacity: f32 = @as(f32, @floatFromInt(stop_color.alpha)) / 255.0;
            try self.svg.writeAttributeFmt("stop-opacity", "{d}", .{opacity});
            try self.svg.endElement();
        }
    }

    fn paintSolid(self: *GlyphPainter, rgba: Rgba) Allocator.Error!void {
        try self.svg.startElement("path");
        try writeColorAttribute(self.svg, "fill", rgba);
        const opacity: f32 = @as(f32, @floatFromInt(rgba.alpha)) / 255.0;
        try self.svg.writeAttributeFmt("fill-opacity", "{d}", .{opacity});
        try writeTransformAttribute(self.svg, "transform", self.outline_transform);
        try self.svg.writeAttribute("d", self.path_buf.items);
        try self.svg.endElement();
    }

    fn paintLinearGradient(self: *GlyphPainter, p0: Point, p1: Point, color_stops: []const ColorStop, extend: Extend) Allocator.Error!void {
        const gradient_id = try std.fmt.allocPrint(self.arena, "lg{d}", .{self.gradient_index});
        self.gradient_index += 1;

        const gradient_transform = paintTransform(self.outline_transform, self.transform);

        try self.svg.startElement("linearGradient");
        try self.svg.writeAttribute("id", gradient_id);
        try self.svg.writeAttributeFmt("x1", "{d}", .{p0.x});
        try self.svg.writeAttributeFmt("y1", "{d}", .{p0.y});
        try self.svg.writeAttributeFmt("x2", "{d}", .{p1.x});
        try self.svg.writeAttributeFmt("y2", "{d}", .{p1.y});
        try self.svg.writeAttribute("gradientUnits", "userSpaceOnUse");
        try writeSpreadMethodAttribute(self.svg, extend);
        try writeTransformAttribute(self.svg, "gradientTransform", gradient_transform);
        try self.writeGradientStops(color_stops);
        try self.svg.endElement();

        try self.svg.startElement("path");
        try self.svg.writeAttributeFmt("fill", "url(#{s})", .{gradient_id});
        try writeTransformAttribute(self.svg, "transform", self.outline_transform);
        try self.svg.writeAttribute("d", self.path_buf.items);
        try self.svg.endElement();
    }

    fn paintRadialGradient(self: *GlyphPainter, c0: Point, r0: f32, c1: Point, r1: f32, color_stops: []const ColorStop, extend: Extend) Allocator.Error!void {
        const gradient_id = try std.fmt.allocPrint(self.arena, "rg{d}", .{self.gradient_index});
        self.gradient_index += 1;

        const gradient_transform = paintTransform(self.outline_transform, self.transform);

        // TODO: Normalizing the stops into the 0..1 range moves the circles onto the
        // first and last stop, which can make `r0` (and in theory `r1`) negative.
        // SVG cannot express that, so the color line should be cut where the radius
        // reaches zero, with an interpolated stop inserted at the cut and the
        // remaining stops reparameterized into the 0..1 range.
        try self.svg.startElement("radialGradient");
        try self.svg.writeAttribute("id", gradient_id);
        try self.svg.writeAttributeFmt("cx", "{d}", .{c1.x});
        try self.svg.writeAttributeFmt("cy", "{d}", .{c1.y});
        try self.svg.writeAttributeFmt("r", "{d}", .{r1});
        try self.svg.writeAttributeFmt("fr", "{d}", .{r0});
        try self.svg.writeAttributeFmt("fx", "{d}", .{c0.x});
        try self.svg.writeAttributeFmt("fy", "{d}", .{c0.y});
        try self.svg.writeAttribute("gradientUnits", "userSpaceOnUse");
        try writeSpreadMethodAttribute(self.svg, extend);
        try writeTransformAttribute(self.svg, "gradientTransform", gradient_transform);
        try self.writeGradientStops(color_stops);
        try self.svg.endElement();

        try self.svg.startElement("path");
        try self.svg.writeAttributeFmt("fill", "url(#{s})", .{gradient_id});
        try writeTransformAttribute(self.svg, "transform", self.outline_transform);
        try self.svg.writeAttribute("d", self.path_buf.items);
        try self.svg.endElement();
    }

    /// Outlines a glyph into `path_buf` at the current variation location
    /// (an empty path on failure), records the current transform as the
    /// outline transform and returns the outline's conservative bounding box
    /// in the glyph's local coordinate space.
    fn outlineGlyph(self: *GlyphPainter, glyph: u32) Allocator.Error!?pathlib.Rect {
        self.path_buf.clearRetainingCapacity();

        var bounds: ?pathlib.Rect = null;
        if (try self.font.outline(self.arena, glyph)) |outline| {
            var builder: Builder = .{ .arena = self.arena, .path = &self.path_buf };
            try builder.writePath(&outline);
            try builder.finish();
            bounds = builder.bounds();
        } else {
            // A partial outline may have been written before a draw error.
            self.path_buf.clearRetainingCapacity();
        }

        // We have to write outline using the current transform.
        self.outline_transform = self.transform;

        return bounds;
    }

    /// Sets `path_buf` to the rectangle that covers the intersection of all the
    /// active clips, in the root coordinate space. False if nothing is to be
    /// painted.
    fn coveringRegion(self: *GlyphPainter) Allocator.Error!bool {
        // A fill paints the intersection of all currently active clips.
        // Paint a rectangle covering that intersection and let the enclosing
        // clip groups shape it.
        if (self.clip_stack.items.len == 0) {
            log.warn("Unclipped COLR fills are not supported.", .{});
            return false;
        }

        var region: ?pathlib.Rect = null;
        for (self.clip_stack.items) |maybe| {
            // A clip with no (or unknown) bounds clips everything away.
            const bounds = maybe orelse return false;
            if (region) |r| {
                // An empty intersection - there is nothing to paint.
                region = intersectRects(r, bounds) orelse return false;
            } else {
                region = bounds;
            }
        }
        const r = region orelse return false;

        self.path_buf.clearRetainingCapacity();
        try appendFmt(self.arena, &self.path_buf, "M {d} {d} L {d} {d} L {d} {d} L {d} {d} Z", .{ r.left, r.top, r.right, r.top, r.right, r.bottom, r.left, r.bottom });

        // The covering rectangle is in the root coordinate space.
        self.outline_transform = .{};
        return true;
    }

    fn clipWithPath(self: *GlyphPainter, path: []const u8) Allocator.Error!void {
        const clip_id = try std.fmt.allocPrint(self.arena, "cp{d}", .{self.clip_path_index});
        self.clip_path_index += 1;

        try self.svg.startElement("clipPath");
        try self.svg.writeAttribute("id", clip_id);
        try self.svg.startElement("path");
        try writeTransformAttribute(self.svg, "transform", self.outline_transform);
        try self.svg.writeAttribute("d", path);
        try self.svg.endElement();
        try self.svg.endElement();

        try self.svg.startElement("g");
        try self.svg.writeAttributeFmt("clip-path", "url(#{s})", .{clip_id});
    }

    // ---- The paint callbacks, called by the font in paint order. ----

    pub fn pushTransform(self: *GlyphPainter, transform: Matrix) Allocator.Error!void {
        if (self.pending != null) return self.pending_transforms.append(self.arena, transform);
        try self.transforms_stack.append(self.arena, self.transform);
        self.transform = self.transform.mul(transform);
    }

    pub fn popTransform(self: *GlyphPainter) void {
        if (self.pending != null) {
            _ = self.pending_transforms.pop();
        } else if (self.transforms_stack.pop()) |ts| self.transform = ts;
    }

    /// A glyph outline as a clip. HarfBuzz paints the glyph's fill inside it.
    pub fn pushClipGlyph(self: *GlyphPainter, glyph: u32) Allocator.Error!void {
        try self.flushClip();
        self.pending = glyph;
        self.pending_transforms.clearRetainingCapacity();
    }

    /// Writes the glyph clip that was held back, because more than a paint is in it.
    fn flushClip(self: *GlyphPainter) Allocator.Error!void {
        const glyph = self.pending orelse return;
        self.pending = null;
        try self.clipGlyph(glyph);
        for (self.pending_transforms.items) |ts| try self.pushTransform(ts);
    }

    /// Makes `path_buf` what a paint covers, and gives the transform to set
    /// back afterwards. Null if nothing is to be painted.
    fn beginPaint(self: *GlyphPainter) Allocator.Error!?Matrix {
        const before = self.transform;
        const glyph = self.pending orelse return if (try self.coveringRegion()) before else null;
        _ = try self.outlineGlyph(glyph);
        for (self.pending_transforms.items) |ts| self.transform = self.transform.mul(ts);
        return before;
    }

    fn clipGlyph(self: *GlyphPainter, glyph: u32) Allocator.Error!void {
        const bounds = try self.outlineGlyph(glyph);

        // Clip with the outline. This must always open a clip group - even
        // when outlining failed (an empty path clips everything away) - since
        // the corresponding `pop_clip` will unconditionally close it.
        const path = try self.arena.dupe(u8, self.path_buf.items);
        try self.clipWithPath(path);

        const root_bounds: ?pathlib.Rect = if (bounds) |b| mapRect(b, toTspTransform(self.outline_transform)) else null;
        try self.clip_stack.append(self.arena, root_bounds);
    }

    pub fn pushClipRectangle(self: *GlyphPainter, x_min: f32, y_min: f32, x_max: f32, y_max: f32) Allocator.Error!void {
        try self.flushClip();
        const clip_path = try std.fmt.allocPrint(self.arena, "M {d} {d} L {d} {d} L {d} {d} L {d} {d} Z", .{ x_min, y_min, x_max, y_min, x_max, y_max, x_min, y_max });

        // The clip box is positioned by the current transform.
        self.outline_transform = self.transform;
        try self.clipWithPath(clip_path);

        const bounds: ?pathlib.Rect = if (pathlib.Rect.fromLtrb(x_min, y_min, x_max, y_max)) |b|
            mapRect(b, toTspTransform(self.outline_transform))
        else
            null;
        try self.clip_stack.append(self.arena, bounds);
    }

    pub fn popClip(self: *GlyphPainter) Allocator.Error!void {
        if (self.pending != null) {
            self.pending = null;
            return;
        }
        try self.svg.endElement();
        _ = self.clip_stack.pop();
    }

    /// Paints the active clips with a solid colour.
    pub fn color(self: *GlyphPainter, is_foreground: bool, paint: Rgba) Allocator.Error!void {
        const before = (try self.beginPaint()) orelse return;
        defer self.transform = before;
        try self.paintSolid(self.colorOf(is_foreground, paint));
    }

    pub fn linearGradient(self: *GlyphPainter, stops: []ColorStop, extend: Extend, p0: Point, p1: Point, p2: Point) Allocator.Error!void {
        try sortStops(self.arena, stops);
        if (stops.len == 0) return;
        const v1: Point = .{ .x = p1.x - p0.x, .y = p1.y - p0.y };
        const v2: Point = .{ .x = p2.x - p0.x, .y = p2.y - p0.y };
        // Nothing sensible can be drawn: the first colour, as skrifa does.
        if (v1.x * v2.y - v1.y * v2.x == 0) return self.color(stops[0].is_foreground, stops[0].color);
        const before = (try self.beginPaint()) orelse return;
        defer self.transform = before;

        // The colours run at a right angle to p0-p2, which the third point only
        // tells: move p1 onto that line.
        const normal: Point = .{ .x = v2.y, .y = -v2.x };
        const k = (v1.x * normal.x + v1.y * normal.y) / (normal.x * normal.x + normal.y * normal.y);
        const d: Point = .{ .x = normal.x * k, .y = normal.y * k };
        const line = (try normalStops(self.arena, stops, extend)) orelse return;
        try self.paintLinearGradient(
            .{ .x = p0.x + d.x * line.first, .y = p0.y + d.y * line.first },
            .{ .x = p0.x + d.x * line.last, .y = p0.y + d.y * line.last },
            line.stops,
            extend,
        );
    }

    pub fn radialGradient(self: *GlyphPainter, stops: []ColorStop, extend: Extend, c0: Point, r0: f32, c1: Point, r1: f32) Allocator.Error!void {
        try sortStops(self.arena, stops);
        const line = (try normalStops(self.arena, stops, extend)) orelse return;
        const before = (try self.beginPaint()) orelse return;
        defer self.transform = before;
        const d: Point = .{ .x = c1.x - c0.x, .y = c1.y - c0.y };
        const dr = r1 - r0;
        try self.paintRadialGradient(
            .{ .x = c0.x + d.x * line.first, .y = c0.y + d.y * line.first },
            r0 + dr * line.first,
            .{ .x = c0.x + d.x * line.last, .y = c0.y + d.y * line.last },
            r0 + dr * line.last,
            line.stops,
            extend,
        );
    }

    /// Sweep gradients are not supported: nothing is written.
    pub fn sweepGradient(self: *GlyphPainter, stops: []const ColorStop, extend: Extend, c0: Point, start_angle: f32, end_angle: f32) void {
        _ = self;
        _ = stops;
        _ = extend;
        _ = c0;
        _ = start_angle;
        _ = end_angle;
    }

    /// Opens a layer. Its start tag is written by `popGroup`, when the mode is known.
    pub fn pushGroup(self: *GlyphPainter) Allocator.Error!void {
        try self.flushClip();
        if (self.svg.open) {
            try self.svg.buf.append(self.arena, '>');
            self.svg.open = false;
        }
        try self.group_marks.append(self.arena, self.svg.buf.items.len);
    }

    pub fn popGroup(self: *GlyphPainter, mode: CompositeMode) Allocator.Error!void {
        if (self.svg.open) {
            try self.svg.buf.append(self.arena, '>');
            self.svg.open = false;
        }
        const mark = self.group_marks.pop() orelse return;

        // TODO: Need to figure out how to represent the other blend modes in SVG.
        const name: []const u8 = switch (mode) {
            .src_over => "normal",
            .screen => "screen",
            .overlay => "overlay",
            .darken => "darken",
            .lighten => "lighten",
            .color_dodge => "color-dodge",
            .color_burn => "color-burn",
            .hard_light => "hard-light",
            .soft_light => "soft-light",
            .difference => "difference",
            .exclusion => "exclusion",
            .multiply => "multiply",
            .hsl_hue => "hue",
            .hsl_saturation => "saturation",
            .hsl_color => "color",
            .hsl_luminosity => "luminosity",
            // Unsupported blend mode
            // TODO: support other blend modes
            // TODO: surface warning without printing to stdout
            else => "normal",
        };

        var start: std.ArrayList(u8) = .empty;
        try appendFmt(self.arena, &start, "<g style=\"mix-blend-mode: {s}; isolation: isolate\">", .{name});
        try self.svg.buf.insertSlice(self.arena, mark, start.items);
        try self.svg.buf.appendSlice(self.arena, "</g>");
    }
};

fn sortStops(arena: Allocator, stops: []ColorStop) Allocator.Error!void {
    try @import("../stable_sort.zig").sort(arena, ColorStop, stops, struct {
        fn before(_: void, a: ColorStop, b: ColorStop) bool {
            return a.offset < b.offset;
        }
    }.before);
}

/// Stops from 0 to 1, as SVG wants them, and where the first and the last
/// were: the ends of the gradient move there. Null when it draws nothing.
fn normalStops(arena: Allocator, sorted: []const ColorStop, extend: Extend) Allocator.Error!?struct { stops: []const ColorStop, first: f32, last: f32 } {
    if (sorted.len == 0) return null;
    const first = sorted[0].offset;
    const last = sorted[sorted.len - 1].offset;
    var stops: std.ArrayList(ColorStop) = .empty;
    try stops.appendSlice(arena, sorted);
    if (first == last) {
        // All in one place: the first colour before it, the last after it.
        if (extend != .pad) return null;
        var end = sorted[sorted.len - 1];
        end.offset += 1;
        try stops.append(arena, end);
        // As skrifa, the gradient still ends where the font's last stop is.
        for (stops.items) |*s| s.offset -= first;
        return .{ .stops = stops.items, .first = first, .last = last };
    }
    for (stops.items) |*s| s.offset = (s.offset - first) / (last - first);
    return .{ .stops = stops.items, .first = first, .last = last };
}

/// Collects the path of one glyph as SVG path data, and a conservative
/// bounding box: the control points count too, so it is never smaller.
const Builder = struct {
    arena: Allocator,
    path: *std.ArrayList(u8),
    min_x: f32 = std.math.floatMax(f32),
    min_y: f32 = std.math.floatMax(f32),
    max_x: f32 = -std.math.floatMax(f32),
    max_y: f32 = -std.math.floatMax(f32),

    fn addPoint(self: *Builder, x: f32, y: f32) void {
        self.min_x = @min(self.min_x, x);
        self.min_y = @min(self.min_y, y);
        self.max_x = @max(self.max_x, x);
        self.max_y = @max(self.max_y, y);
    }

    fn bounds(self: *const Builder) ?pathlib.Rect {
        if (self.min_x <= self.max_x and self.min_y <= self.max_y) {
            return pathlib.Rect.fromLtrb(self.min_x, self.min_y, self.max_x, self.max_y);
        }
        return null;
    }

    fn finish(self: *Builder) Allocator.Error!void {
        // remove trailing space
        if (self.path.items.len != 0) _ = self.path.pop();
    }

    /// Writes the segments of `path` the way skrifa's path sink delivers them.
    fn writePath(self: *Builder, path: *const pathlib.Path) Allocator.Error!void {
        var it = path.segments();
        while (it.next()) |seg| switch (seg) {
            .move_to => |p| {
                self.addPoint(p.x, p.y);
                try appendFmt(self.arena, self.path, "M {d} {d} ", .{ p.x, p.y });
            },
            .line_to => |p| {
                self.addPoint(p.x, p.y);
                try appendFmt(self.arena, self.path, "L {d} {d} ", .{ p.x, p.y });
            },
            .quad_to => |pts| {
                const c = pts[0];
                const p = pts[1];
                self.addPoint(c.x, c.y);
                self.addPoint(p.x, p.y);
                try appendFmt(self.arena, self.path, "Q {d} {d} {d} {d} ", .{ c.x, c.y, p.x, p.y });
            },
            .cubic_to => |pts| {
                const c0 = pts[0];
                const c1 = pts[1];
                const p = pts[2];
                self.addPoint(c0.x, c0.y);
                self.addPoint(c1.x, c1.y);
                self.addPoint(p.x, p.y);
                try appendFmt(self.arena, self.path, "C {d} {d} {d} {d} {d} {d} ", .{ c0.x, c0.y, c1.x, c1.y, p.x, p.y });
            },
            .close => try self.path.appendSlice(self.arena, "Z "),
        };
    }
};

fn writeColorAttribute(svg: *Xml, name: []const u8, rgba: Rgba) Allocator.Error!void {
    try svg.writeAttributeFmt(name, "rgb({d}, {d}, {d})", .{ rgba.red, rgba.green, rgba.blue });
}

fn writeTransformAttribute(svg: *Xml, name: []const u8, ts: Matrix) Allocator.Error!void {
    if (ts.eql(.{})) return;
    try svg.writeAttributeFmt(name, "matrix({d} {d} {d} {d} {d} {d})", .{ ts.xx, ts.yx, ts.xy, ts.yy, ts.dx, ts.dy });
}

fn writeSpreadMethodAttribute(svg: *Xml, extend: Extend) Allocator.Error!void {
    const name: []const u8 = switch (extend) {
        .pad => "pad",
        .repeat => "repeat",
        .reflect => "reflect",
    };
    try svg.writeAttribute("spreadMethod", name);
}

fn toTspTransform(ts: Matrix) Transform {
    // [sx, ky, kx, sy, tx, ty] = elements
    return Transform.fromRow(ts.xx, ts.yx, ts.xy, ts.yy, ts.dx, ts.dy);
}

fn paintTransform(outline_transform: Matrix, transform: Matrix) Matrix {
    const outline = toTspTransform(outline_transform);
    const gradient = toTspTransform(transform);

    const inverted = outline.invert() orelse blk: {
        log.warn("Failed to calculate transform for gradient in glyph.", .{});
        break :blk Transform.identity;
    };
    const ts = inverted.preConcat(gradient);

    return .{ .xx = ts.sx, .yx = ts.ky, .xy = ts.kx, .yy = ts.sy, .dx = ts.tx, .dy = ts.ty };
}

/// Returns the bounding box of `rect` transformed by `ts`.
fn mapRect(rect: pathlib.Rect, ts: Transform) ?pathlib.Rect {
    const xs = [4]f32{ rect.left, rect.right, rect.left, rect.right };
    const ys = [4]f32{ rect.top, rect.top, rect.bottom, rect.bottom };
    var min_x: f32 = std.math.floatMax(f32);
    var min_y: f32 = std.math.floatMax(f32);
    var max_x: f32 = -std.math.floatMax(f32);
    var max_y: f32 = -std.math.floatMax(f32);
    for (xs, ys) |x, y| {
        // map_points: x' = sx*x + kx*y + tx, y' = ky*x + sy*y + ty
        const px = ts.sx * x + ts.kx * y + ts.tx;
        const py = ts.ky * x + ts.sy * y + ts.ty;
        min_x = @min(min_x, px);
        min_y = @min(min_y, py);
        max_x = @max(max_x, px);
        max_y = @max(max_y, py);
    }
    return pathlib.Rect.fromLtrb(min_x, min_y, max_x, max_y);
}

/// Returns the intersection of two rects, or null when they do not overlap.
fn intersectRects(a: pathlib.Rect, b: pathlib.Rect) ?pathlib.Rect {
    return pathlib.Rect.fromLtrb(
        @max(a.left, b.left),
        @max(a.top, b.top),
        @min(a.right, b.right),
        @min(a.bottom, b.bottom),
    );
}

/// Turns a colour glyph into a tree: its paint graph written as SVG, then
/// parsed. Null when the glyph has no colour paint or the SVG does not parse.
pub fn colrTree(arena: Allocator, font: *const FontFile, glyph: u32) Allocator.Error!?*tree.Tree {
    var svg: Xml = .{ .arena = arena };

    try svg.startElement("svg");
    try svg.writeAttribute("xmlns", "http://www.w3.org/2000/svg");
    try svg.writeAttribute("xmlns:xlink", "http://www.w3.org/1999/xlink");

    try svg.startElement("g");

    var painter: GlyphPainter = .{ .arena = arena, .font = font, .svg = &svg };
    try painter.transforms_stack.append(arena, .{});

    const painted = try font.paintColr(arena, glyph, &painter);
    if (!painted) return null;
    try svg.endDocument();

    return cache.parseDocument(arena, svg.buf.items);
}
