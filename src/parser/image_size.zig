//! Port of the parts of the `imagesize` crate that usvg uses: telling PNG,
//! JPEG, GIF and WebP apart from their first bytes, and reading their size.
//! The other formats that crate knows are not read here: usvg only draws
//! these four.
const std = @import("std");

/// The formats that can be told apart and drawn.
pub const ImageType = enum { png, jpeg, gif, webp };

/// Width and height in pixels.
pub const Size = struct {
    width: usize,
    height: usize,
};

/// Which of the four formats `header` starts with. It needs the first 12
/// bytes, as the crate does, so shorter data is not an image.
pub fn imageType(header: []const u8) ?ImageType {
    if (header.len < 12) return null;
    // The order of the checks is the crate's; the signatures do not overlap.
    if (std.mem.startsWith(u8, header, "\xFF\xD8\xFF")) return .jpeg;
    if (std.mem.startsWith(u8, header, "\x89PNG")) return .png;
    if (std.mem.startsWith(u8, header, "GIF8")) return .gif;
    if (std.mem.startsWith(u8, header, "RIFF") and std.mem.eql(u8, header[8..12], "WEBP")) return .webp;
    return null;
}

/// The size of the image in `data`, found by its own format. Null when it is
/// not one of the four, or when the data is cut short.
pub fn blobSize(data: []const u8) ?Size {
    const kind = imageType(data) orelse return null;
    return switch (kind) {
        .png => pngSize(data),
        .jpeg => jpegSize(data),
        .gif => gifSize(data),
        .webp => webpSize(data),
    };
}

fn readU16Be(data: []const u8, at: usize) ?u16 {
    if (at > data.len or data.len - at < 2) return null;
    return std.mem.readInt(u16, data[at..][0..2], .big);
}

fn readU16Le(data: []const u8, at: usize) ?u16 {
    if (at > data.len or data.len - at < 2) return null;
    return std.mem.readInt(u16, data[at..][0..2], .little);
}

fn readU32Be(data: []const u8, at: usize) ?u32 {
    if (at > data.len or data.len - at < 4) return null;
    return std.mem.readInt(u32, data[at..][0..4], .big);
}

fn readU32Le(data: []const u8, at: usize) ?u32 {
    if (at > data.len or data.len - at < 4) return null;
    return std.mem.readInt(u32, data[at..][0..4], .little);
}

/// Three bytes, little endian.
fn readU24Le(data: []const u8, at: usize) ?u32 {
    if (at > data.len or data.len - at < 3) return null;
    return @as(u32, data[at]) | (@as(u32, data[at + 1]) << 8) | (@as(u32, data[at + 2]) << 16);
}

fn pngSize(data: []const u8) ?Size {
    const width = readU32Be(data, 0x10) orelse return null;
    const height = readU32Be(data, 0x14) orelse return null;
    return .{ .width = width, .height = height };
}

fn gifSize(data: []const u8) ?Size {
    const width = readU16Le(data, 6) orelse return null;
    const height = readU16Le(data, 8) orelse return null;
    return .{ .width = width, .height = height };
}

fn jpegSize(data: []const u8) ?Size {
    // Go to the first tag after FF D8.
    var pos: usize = 2;
    var depth: i32 = 0;

    while (true) {
        // Read current marker (FF XX).
        if (pos > data.len or data.len - pos < 2) return null;
        const marker0 = data[pos];
        const page = data[pos + 1];
        pos += 2;

        // Did not read a marker. Assume image is corrupt.
        if (marker0 != 0xFF) return null;

        // Check for valid SOFn markers. C4, C8, and CC aren't dimension markers.
        if ((0xC0 <= page and page <= 0xC3) or
            (0xC5 <= page and page <= 0xC7) or
            (0xC9 <= page and page <= 0xCB) or
            (0xCD <= page and page <= 0xCF))
        {
            // Only get outside image size.
            if (depth == 0) {
                // Correct marker, go forward 3 bytes so we're at height offset.
                pos += 3;
                break;
            }
        } else if (page == 0xD8) {
            depth += 1;
        } else if (page == 0xD9) {
            depth -= 1;
            if (depth < 0) return null;
        }

        // Read the marker length and skip over it entirely.
        const page_size: i64 = readU16Be(data, pos) orelse return null;
        pos += 2;
        const next: i64 = @as(i64, @intCast(pos)) + page_size - 2;
        if (next < 0) return null;
        pos = @intCast(next);
    }

    const height = readU16Be(data, pos) orelse return null;
    const width = readU16Be(data, pos + 2) orelse return null;
    return .{ .width = width, .height = height };
}

fn webpSize(data: []const u8) ?Size {
    // The chunk tag after "RIFF....WEBP" tells the flavour: the four bytes at 12.
    if (data.len < 16) return null;
    const tag = data[15];
    if (tag == ' ') {
        // VP8: a lossy stream.
        const width = readU16Le(data, 0x1A) orelse return null;
        const height = readU16Le(data, 0x1C) orelse return null;
        return .{ .width = width, .height = height };
    } else if (tag == 'L') {
        // VP8L: a lossless stream, width and height packed in 32 bits.
        const dims = readU32Le(data, 0x15) orelse return null;
        return .{
            .width = (dims & 0x3FFF) + 1,
            .height = ((dims >> 14) & 0x3FFF) + 1,
        };
    } else if (tag == 'X') {
        // VP8X: the extended header, with 24-bit sizes minus one.
        const width = readU24Le(data, 0x18) orelse return null;
        const height = readU24Le(data, 0x1B) orelse return null;
        return .{ .width = @as(usize, width) + 1, .height = @as(usize, height) + 1 };
    }
    return null;
}

test "png size and type" {
    const header = [_]u8{ 0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00, 0x00, 0x0D, 0x49, 0x48, 0x44, 0x52, 0x00, 0x00, 0x00, 0x7B, 0x00, 0x00, 0x01, 0x41 };
    try std.testing.expectEqual(ImageType.png, imageType(&header).?);
    const size = blobSize(&header).?;
    try std.testing.expectEqual(@as(usize, 123), size.width);
    try std.testing.expectEqual(@as(usize, 321), size.height);
}

test "gif size" {
    const data = "GIF89a" ++ [_]u8{ 0x10, 0x00, 0x20, 0x00, 0, 0 };
    try std.testing.expectEqual(ImageType.gif, imageType(data).?);
    const size = blobSize(data).?;
    try std.testing.expectEqual(@as(usize, 16), size.width);
    try std.testing.expectEqual(@as(usize, 32), size.height);
}

test "short data is not an image" {
    try std.testing.expect(imageType("GIF8") == null);
    try std.testing.expect(blobSize("\x89PNG") == null);
}
