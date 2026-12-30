//! PNG encoding of a pixmap, as tiny-skia's `Pixmap::encode_png` does it: RGBA8
//! with the colours divided by alpha (`PremultipliedColorU8::demultiply`), one
//! zlib stream from `std.compress.flate`. Port of tiny-skia/src/pixmap.rs.
const std = @import("std");
const Allocator = std.mem.Allocator;
const raster = @import("../raster/root.zig");

/// Encodes the pixmap as a PNG file. The caller frees the result with `gpa`.
pub fn encode(gpa: Allocator, pixmap: raster.PixmapRef) Allocator.Error![]u8 {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    const size = pixmap.size;
    const width: usize = size.width;
    const height: usize = size.height;
    const src = pixmap.getData();

    // Scanlines: a filter byte (0, none) and the demultiplied pixels.
    const row_len = width * 4 + 1;
    const raw = try a.alloc(u8, row_len * height);
    for (0..height) |y| {
        const row = raw[y * row_len ..][0..row_len];
        row[0] = 0;
        for (0..width) |x| {
            const p = src[(y * width + x) * 4 ..][0..4];
            const d = demultiply(p.*);
            @memcpy(row[1 + x * 4 ..][0..4], &d);
        }
    }

    // The zlib stream, in memory.
    const window = try a.alloc(u8, std.compress.flate.max_window_len);
    var zbuf: std.Io.Writer.Allocating = .init(a);
    try zbuf.ensureUnusedCapacity(256);
    // An allocating writer only fails when it runs out of memory.
    var compressor = std.compress.flate.Compress.init(&zbuf.writer, window, .zlib, .default) catch return error.OutOfMemory;
    compressor.writer.writeAll(raw) catch return error.OutOfMemory;
    compressor.finish() catch return error.OutOfMemory;
    const z = zbuf.written();

    // The file: signature, IHDR, IDAT, IEND.
    const total = 8 + (12 + 13) + (12 + z.len) + 12;
    const out = try gpa.alloc(u8, total);
    errdefer gpa.free(out);

    @memcpy(out[0..8], &[8]u8{ 137, 80, 78, 71, 13, 10, 26, 10 });
    var pos: usize = 8;

    var ihdr: [13]u8 = undefined;
    std.mem.writeInt(u32, ihdr[0..4], size.width, .big);
    std.mem.writeInt(u32, ihdr[4..8], size.height, .big);
    ihdr[8] = 8; // bit depth
    ihdr[9] = 6; // colour type: RGBA
    ihdr[10] = 0; // compression: deflate
    ihdr[11] = 0; // filter method
    ihdr[12] = 0; // no interlace
    pos += writeChunk(out[pos..], "IHDR", &ihdr);
    pos += writeChunk(out[pos..], "IDAT", z);
    pos += writeChunk(out[pos..], "IEND", "");

    std.debug.assert(pos == total);
    return out;
}

/// Divides the colours by alpha the way tiny-skia does it, in f64.
fn demultiply(p: [4]u8) [4]u8 {
    const alpha = p[3];
    if (alpha == 255) return p;
    const a: f64 = @as(f64, @floatFromInt(alpha)) / 255.0;
    return .{
        std.math.lossyCast(u8, @as(f64, @floatFromInt(p[0])) / a + 0.5),
        std.math.lossyCast(u8, @as(f64, @floatFromInt(p[1])) / a + 0.5),
        std.math.lossyCast(u8, @as(f64, @floatFromInt(p[2])) / a + 0.5),
        alpha,
    };
}

/// Writes one PNG chunk into `dst`, returns its length.
fn writeChunk(dst: []u8, kind: *const [4]u8, data: []const u8) usize {
    std.mem.writeInt(u32, dst[0..4], @intCast(data.len), .big);
    @memcpy(dst[4..8], kind);
    @memcpy(dst[8..][0..data.len], data);
    const crc = std.hash.Crc32.hash(dst[4..][0 .. 4 + data.len]);
    std.mem.writeInt(u32, dst[8 + data.len ..][0..4], crc, .big);
    return 12 + data.len;
}

test "encodes a signature and an IHDR" {
    const gpa = std.testing.allocator;
    var pixmap = (try raster.Pixmap.init(gpa, 2, 1)).?;
    defer pixmap.deinit(gpa);
    const data = pixmap.dataMut();
    @memcpy(data[0..8], &[8]u8{ 255, 0, 0, 255, 0, 128, 0, 128 });

    const png = try encode(gpa, pixmap.asRef());
    defer gpa.free(png);

    try std.testing.expectEqualSlices(u8, &[8]u8{ 137, 80, 78, 71, 13, 10, 26, 10 }, png[0..8]);
    try std.testing.expectEqualSlices(u8, "IHDR", png[12..16]);
    try std.testing.expectEqual(@as(u32, 2), std.mem.readInt(u32, png[16..20], .big));
    try std.testing.expectEqual(@as(u32, 1), std.mem.readInt(u32, png[20..24], .big));
}

test "demultiplies like tiny-skia" {
    try std.testing.expectEqual([4]u8{ 13, 19, 32, 40 }, demultiply(.{ 2, 3, 5, 40 }));
    try std.testing.expectEqual([4]u8{ 1, 2, 3, 255 }, demultiply(.{ 1, 2, 3, 255 }));
}
