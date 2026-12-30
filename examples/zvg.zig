//! Turns an SVG into a PNG: `zvg in.svg out.png [--width N] [--height N]
//! [--zoom N] [--no-text]`. Pictures the SVG names are read from its folder.
const std = @import("std");
const zvg = @import("zvg");

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    var files: [2][]const u8 = undefined;
    var given: usize = 0;
    var fit: zvg.Fit = .{};
    var text = true;
    var args = try init.minimal.args.iterateAllocator(init.gpa);
    defer args.deinit();
    _ = args.next();
    while (args.next()) |arg| {
        if (std.mem.eql(u8, arg, "--width")) {
            fit.width = try std.fmt.parseInt(u32, args.next() orelse return usage(), 10);
        } else if (std.mem.eql(u8, arg, "--height")) {
            fit.height = try std.fmt.parseInt(u32, args.next() orelse return usage(), 10);
        } else if (std.mem.eql(u8, arg, "--zoom")) {
            fit.scale = try std.fmt.parseFloat(f32, args.next() orelse return usage());
        } else if (std.mem.eql(u8, arg, "--no-text")) {
            text = false;
        } else {
            if (given == files.len) return usage();
            files[given] = arg;
            given += 1;
        }
    }
    if (given != files.len) return usage();

    const svg = try std.Io.Dir.cwd().readFileAlloc(io, files[0], gpa, .limited(256 << 20));
    defer gpa.free(svg);

    var fonts: if (zvg.FontDb == void) void else zvg.FontDb = if (zvg.FontDb == void) {} else .init(gpa);
    defer if (zvg.FontDb != void) fonts.deinit();
    var images: zvg.FileImages = .{ .io = io, .folder = std.fs.path.dirname(files[0]) orelse "." };
    var options: zvg.Options = .{ .images = images.resolver() };
    if (zvg.FontDb != void and text) {
        try fonts.loadSystemFonts(io);
        options.fonts = fonts.resolver();
    }

    const tree = try zvg.parse(gpa, svg, &options);
    defer tree.deinit();
    var pixmap = try zvg.renderAlloc(gpa, tree, fit);
    defer pixmap.deinit(gpa);
    const png = try zvg.png.encode(gpa, pixmap.asRef());
    defer gpa.free(png);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = files[1], .data = png });
}

fn usage() void {
    std.debug.print("zvg in.svg out.png [--width N] [--height N] [--zoom N] [--no-text]\n", .{});
}
