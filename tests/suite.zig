//! Draws the SVGs named on stdin and compares each with resvg's picture, the
//! way resvg's own tests do. `tests/suite.py` runs this and adds up.
//!
//! A line is `KIND<tab>NAME<tab>ARG`: `fit` draws 300 wide, `scale` ARG times
//! its size, `node` only the element with the id ARG. The answer is
//! `NAME<tab>PIXELS THAT DIFFER`. `damage` spoils the file first, in a way ARG
//! decides, and answers 0 when it was refused or drawn without a leak.
const std = @import("std");
const zvg = @import("zvg");
const wuffz = @import("wuffz");

const root = ".ref/resvg/crates/resvg/tests/";

pub const std_options: std.Options = .{ .log_level = .err };

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    var out_dir: ?[]const u8 = null;
    var args = try init.minimal.args.iterateAllocator(gpa);
    defer args.deinit();
    _ = args.next();
    if (args.next()) |dir| out_dir = dir;

    var fonts: zvg.FontDb = .init(gpa);
    defer fonts.deinit();
    try loadFonts(gpa, io, &fonts);

    var in_buffer: [4096]u8 = undefined;
    var in = std.Io.File.stdin().readerStreaming(io, &in_buffer);
    var out_buffer: [4096]u8 = undefined;
    var out = std.Io.File.stdout().writerStreaming(io, &out_buffer);
    while (try in.interface.takeDelimiter('\n')) |line| {
        var parts = std.mem.splitScalar(u8, line, '\t');
        const kind = parts.next().?;
        const name = parts.next() orelse continue;
        const arg = parts.next() orelse "";
        try out.interface.print("start\t{s}\n", .{name});
        try out.interface.flush();
        if (one(gpa, io, &fonts, kind, name, arg, out_dir)) |differ| {
            try out.interface.print("{s}\t{d}\n", .{ name, differ });
        } else |err| try out.interface.print("{s}\t{s}\n", .{ name, @errorName(err) });
        try out.interface.flush();
    }
}

fn loadFonts(gpa: std.mem.Allocator, io: std.Io, fonts: *zvg.FontDb) !void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var dir = try std.Io.Dir.cwd().openDir(io, root ++ "fonts", .{ .iterate = true });
    defer dir.close(io);
    var names: std.ArrayList([]const u8) = .empty;
    var it = dir.iterate();
    while (try it.next(io)) |e| try names.append(a, try a.dupe(u8, e.name));
    std.mem.sort([]const u8, names.items, {}, struct {
        fn f(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.lessThan(u8, x, y);
        }
    }.f);
    for (names.items) |name| {
        if (!std.mem.endsWith(u8, name, ".ttf") and !std.mem.endsWith(u8, name, ".otf")) continue;
        try fonts.loadFontFile(io, try std.fmt.allocPrint(a, root ++ "fonts/{s}", .{name}));
    }
    try fonts.setSerifFamily("Noto Serif");
    try fonts.setSansSerifFamily("Noto Sans");
    try fonts.setCursiveFamily("Yellowtail");
    try fonts.setFantasyFamily("Sedgwick Ave Display");
    try fonts.setMonospaceFamily("Noto Mono");
}

const nasty = [_][]const u8{
    "-1",                "0",           "1e38",       "-1e38",   "1e-38", "NaN",                 "99999999999",  "2147483648", "%",          "url(#a)",
    "<g>",               "</g>",        "<use",       "/>",      "\"",    "&#x202E;",            "&#x1F468;",    "\xff\xfe",   "\x00",       "-->",
    "z",                 "M",           "a1 1 0 0 1", "em",      "rgb(",  "matrix(0 0 0 0 0 0)", ";",            "id=\"a\"",   "scale(0)",   "&#x301;",
    "<filter id=\"a\">", "href=\"#a\"", "<text>",     "<tspan>", "e",     "calc(",               "currentColor", "none",       "!important", "@import",
};

fn damage(a: std.mem.Allocator, svg: []const u8, seed: u64) ![]const u8 {
    var prng = std.Random.DefaultPrng.init(seed);
    const r = prng.random();
    var s: std.ArrayList(u8) = .empty;
    try s.appendSlice(a, svg);
    for (0..r.intRangeAtMost(usize, 1, 6)) |_| {
        if (s.items.len < 8) break;
        const at = r.uintLessThan(usize, s.items.len);
        const len = @min(s.items.len - at, r.uintLessThan(usize, 60));
        switch (r.uintLessThan(u8, 6)) {
            0 => s.items[at] = r.int(u8),
            1 => try s.replaceRange(a, at, len, ""),
            2 => try s.insertSlice(a, at, try a.dupe(u8, s.items[at..][0..len])),
            3 => try s.insertSlice(a, at, nasty[r.uintLessThan(usize, nasty.len)]),
            4, 5 => {
                // A whole number becomes something else.
                var i = at;
                while (i < s.items.len and !std.ascii.isDigit(s.items[i])) i += 1;
                var j = i;
                while (j < s.items.len and (std.ascii.isDigit(s.items[j]) or s.items[j] == '.')) j += 1;
                try s.replaceRange(a, i, j - i, nasty[r.uintLessThan(usize, 9)]);
            },
            else => unreachable,
        }
    }
    return s.items;
}

fn survive(io: std.Io, fonts: *zvg.FontDb, svg: []const u8, folder: []const u8) !usize {
    var debug: std.heap.DebugAllocator(.{ .stack_trace_frames = 0 }) = .init;
    {
        const gpa = debug.allocator();
        var images: zvg.FileImages = .{ .io = io, .folder = folder };
        const tree = zvg.parse(gpa, svg, &.{ .fonts = fonts.resolver(), .images = images.resolver() }) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => null,
        };
        if (tree) |t| {
            defer t.deinit();
            if (zvg.renderAlloc(gpa, t, .{ .width = 60, .height = 60 })) |p| {
                var pixmap = p;
                pixmap.deinit(gpa);
            } else |err| if (err == error.OutOfMemory) return err;
            var sink: std.Io.Writer.Discarding = .init(&.{});
            zvg.writer.write(gpa, t, .{}, &sink.writer) catch {};
        }
    }
    return if (debug.deinit() == .leak) error.Leaked else 0;
}

fn one(gpa: std.mem.Allocator, io: std.Io, fonts: *zvg.FontDb, kind: []const u8, name: []const u8, arg: []const u8, out_dir: ?[]const u8) !usize {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const svg_path = try std.fmt.allocPrint(a, root ++ "{s}.svg", .{name});
    const svg = try std.Io.Dir.cwd().readFileAlloc(io, svg_path, a, .limited(64 << 20));
    if (std.mem.eql(u8, kind, "damage")) {
        const spoiled = try damage(a, svg, try std.fmt.parseInt(u64, arg, 10));
        // With a folder given, the file is kept there.
        if (out_dir) |dir| {
            const flat = try std.mem.replaceOwned(u8, a, name, "/", "_");
            try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = try std.fmt.allocPrint(a, "{s}/{s}-{s}.svg", .{ dir, flat, arg }), .data = spoiled });
        }
        return survive(io, fonts, spoiled, std.fs.path.dirname(svg_path).?);
    }

    var images: zvg.FileImages = .{ .io = io, .folder = std.fs.path.dirname(svg_path).?, .anywhere = true };
    const tree = try zvg.parse(gpa, svg, &.{ .fonts = fonts.resolver(), .images = images.resolver() });
    defer tree.deinit();

    // Sizes as resvg's `to_int_size`, `scale_to_width` and `scale_by`.
    const w: u32 = @trunc(@max(1, @round(tree.size.width)));
    const h: u32 = @trunc(@max(1, @round(tree.size.height)));
    var pixmap: zvg.Pixmap = undefined;
    if (std.mem.eql(u8, kind, "node")) {
        const node = tree.nodeById(arg) orelse return error.NoSuchNode;
        const box = (try node.absLayerBoundingBox(gpa)) orelse return error.NoBox;
        pixmap = (try zvg.Pixmap.init(gpa, @trunc(@max(1, @round(box.width()))), @trunc(@max(1, @round(box.height()))))).?;
        var view = pixmap.asMut();
        try zvg.renderNode(gpa, node, .identity, &view) orelse return error.NoBox;
    } else {
        var ts: zvg.Transform = .identity;
        var pw: u32 = 300;
        var ph: u32 = undefined;
        if (std.mem.eql(u8, kind, "fit")) {
            const k = @as(f32, 300) * @as(f32, @floatFromInt(h)) / @as(f32, @floatFromInt(w));
            ph = @trunc(@ceil(k));
            ts = .fromScale(300 / tree.size.width, @as(f32, @floatFromInt(ph)) / tree.size.height);
        } else {
            const s = try std.fmt.parseFloat(f32, arg);
            pw = @trunc(@round(@as(f32, @floatFromInt(w)) * s));
            ph = @trunc(@round(@as(f32, @floatFromInt(h)) * s));
            ts = .fromScale(s, s);
        }
        pixmap = (try zvg.Pixmap.init(gpa, pw, ph)) orelse return error.InvalidSize;
        var view = pixmap.asMut();
        try zvg.render(gpa, tree, ts, &view);
    }
    defer pixmap.deinit(gpa);

    // Through a PNG, as resvg does, so both have been rounded the same way.
    const png = try zvg.png.encode(a, pixmap.asRef());
    if (out_dir) |dir| {
        const flat = try std.mem.replaceOwned(u8, a, name, "/", "_");
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = try std.fmt.allocPrint(a, "{s}/{s}.png", .{ dir, flat }), .data = png });
    }
    const got = try wuffz.Image.decode(a, png, .rgba8);
    const want_png = try std.Io.Dir.cwd().readFileAlloc(io, try std.fmt.allocPrint(a, root ++ "{s}.png", .{name}), a, .limited(64 << 20));
    const want = try wuffz.Image.decode(a, want_png, .rgba8);
    if (got.width != want.width or got.height != want.height) return error.OtherSize;
    var differ: usize = 0;
    for (0..got.height) |y| for (0..got.width) |x| {
        const p = premultiplied(got.row(y)[x * 4 ..][0..4].*);
        const q = premultiplied(want.row(y)[x * 4 ..][0..4].*);
        for (p, q) |m, n| if (@max(m, n) - @min(m, n) > 1) {
            differ += 1;
            break;
        };
    };
    return differ;
}

fn premultiplied(c: [4]u8) [4]u8 {
    var out = c;
    for (out[0..3]) |*v| {
        const prod = @as(u32, v.*) * c[3] + 128;
        v.* = @intCast((prod + (prod >> 8)) >> 8);
    }
    return out;
}
