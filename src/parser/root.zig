//! Port of usvg/src/parser/mod.rs: an SVG file (plain or gzipped) becomes a
//! `tree.Tree`. The tree keeps the input bytes and normalized strings.
//! The flat XML and SVG indexes live only until their consumers finish.
const std = @import("std");
const Allocator = std.mem.Allocator;
const tree = @import("../tree.zig");
const xml = @import("../xml.zig");
const Options = @import("../options.zig").Options;
const svgtree = @import("svgtree/root.zig");
const converter = @import("converter.zig");

pub const Error = error{
    NotUtf8,
    MalformedGzip,
    /// The data decompresses to more than 1 GiB.
    SvgzDecompressionLimitReached,
    ElementsLimitReached,
    InvalidSize,
    ParsingFailed,
    OutOfMemory,
};

/// We do not allow SVGZ data that decompresses to more than 1 GiB for security reasons.
const svgz_decompression_limit: usize = 1024 * 1024 * 1024;

/// Parses an SVG, plain or gzipped, into a tree. Free it with `tree.deinit`.
pub fn parse(gpa: Allocator, data: []const u8, options: *const Options) Error!*tree.Tree {
    const arena = try newTreeArena(gpa);
    errdefer destroyTreeArena(arena);
    return parseIn(arena, data, options);
}

/// `Tree::from_data_nested`: a picture inside a picture. External files are
/// not loaded, and the nested document gets the default options otherwise.
pub fn parseNested(gpa: Allocator, data: []const u8, options: *const Options) Error!*tree.Tree {
    const nested_opt: Options = .{
        .dpi = options.dpi,
        .font_size = options.font_size,
        .languages = options.languages,
        .shape_rendering = options.shape_rendering,
        .text_rendering = options.text_rendering,
        .image_rendering = options.image_rendering,
        .default_size = options.default_size,
        .max_depth = options.max_depth,
        .fonts = options.fonts,
        // External images should be ignored.
        .images = null,
    };
    return parse(gpa, data, &nested_opt);
}

/// `Tree::from_xmltree`: a tree from an XML document that is already parsed.
pub fn parseXmlDoc(gpa: Allocator, doc: *const xml.Document, options: *const Options) Error!*tree.Tree {
    const arena = try newTreeArena(gpa);
    errdefer destroyTreeArena(arena);
    var index = std.heap.ArenaAllocator.init(gpa);
    defer index.deinit();
    return convert(arena, try readSvg(arena.allocator(), index.allocator(), doc, options), options);
}

fn newTreeArena(gpa: Allocator) Allocator.Error!*std.heap.ArenaAllocator {
    const arena = try gpa.create(std.heap.ArenaAllocator);
    arena.* = .init(gpa);
    return arena;
}

fn destroyTreeArena(arena: *std.heap.ArenaAllocator) void {
    const gpa = arena.child_allocator;
    arena.deinit();
    gpa.destroy(arena);
}

fn parseIn(tree_arena: *std.heap.ArenaAllocator, data: []const u8, options: *const Options) Error!*tree.Tree {
    const arena = tree_arena.allocator();
    if (std.mem.startsWith(u8, data, &.{ 0x1f, 0x8b })) {
        const decoded = try decompressSvgz(arena, data);
        if (!std.unicode.utf8ValidateSlice(decoded)) return error.NotUtf8;
        return parseStr(tree_arena, decoded, options);
    }
    if (!std.unicode.utf8ValidateSlice(data)) return error.NotUtf8;
    // The tree points into its text, so it keeps a copy.
    return parseStr(tree_arena, try arena.dupe(u8, data), options);
}

fn parseStr(tree_arena: *std.heap.ArenaAllocator, text: []const u8, options: *const Options) Error!*tree.Tree {
    const arena = tree_arena.allocator();
    var index = std.heap.ArenaAllocator.init(tree_arena.child_allocator);
    defer index.deinit();
    const doc = blk: {
        var xml_index = std.heap.ArenaAllocator.init(tree_arena.child_allocator);
        defer xml_index.deinit();
        var diag: xml.Diagnostic = .{};
        const xml_doc = @import("../xml/parse.zig").parseIndexed(arena, xml_index.allocator(), text, .{ .allow_dtd = true }, &diag) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.ParsingFailed,
        };
        break :blk try readSvg(arena, index.allocator(), &xml_doc, options);
    };
    return convert(tree_arena, doc, options);
}

fn readSvg(arena: Allocator, index: Allocator, xml_doc: *const xml.Document, options: *const Options) Error!*svgtree.Document {
    return svgtree.parseIndexed(arena, index, xml_doc, options.style_sheet, options.max_depth) catch |err| switch (err) {
        error.NodesLimitReached => return error.ElementsLimitReached,
        // `roxmltree::Error::NoRootNode`.
        error.NoRootNode => return error.ParsingFailed,
        error.OutOfMemory => return error.OutOfMemory,
    };
}

fn convert(tree_arena: *std.heap.ArenaAllocator, doc: *svgtree.Document, options: *const Options) Error!*tree.Tree {
    return converter.convertDoc(doc, options, tree_arena) catch |err| switch (err) {
        error.InvalidSize => return error.InvalidSize,
        error.OutOfMemory => return error.OutOfMemory,
    };
}

/// Decompresses an SVGZ file, into `arena`.
pub fn decompressSvgz(arena: Allocator, data: []const u8) Error![]const u8 {
    return decompressSvgzWithLimit(arena, data, svgz_decompression_limit);
}

fn decompressSvgzWithLimit(arena: Allocator, data: []const u8, limit: usize) Error![]const u8 {
    var input: std.Io.Reader = .fixed(data);
    var decompress: std.compress.flate.Decompress = .init(&input, .gzip, &.{});
    // Reads one byte past the limit, so that too much data can be told apart.
    const decoded = decompress.reader.allocRemaining(arena, .limited(limit + 1)) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.StreamTooLong => return error.SvgzDecompressionLimitReached,
        else => return error.MalformedGzip,
    };
    if (decoded.len > limit) return error.SvgzDecompressionLimitReached;
    return decoded;
}

test "accepts data at the limit" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const decoded = try decompressSvgzWithLimit(arena.allocator(), &gzip_1024_zeros, 1024);
    try std.testing.expectEqual(@as(usize, 1024), decoded.len);
}

test "rejects data over the limit" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectError(error.SvgzDecompressionLimitReached, decompressSvgzWithLimit(arena.allocator(), &gzip_1025_zeros, 1024));
}

// `gzip` of 1024 and 1025 zero bytes.
const gzip_1024_zeros = [_]u8{
    0x1f, 0x8b, 0x08, 0x00, 0x00, 0x00, 0x00, 0x00, 0x02, 0xff, 0x63, 0x60, 0x18, 0x05, 0xa3, 0x60,
    0x14, 0x8c, 0x54, 0x00, 0x00, 0x2e, 0xaf, 0xb5, 0xef, 0x00, 0x04, 0x00, 0x00,
};
const gzip_1025_zeros = [_]u8{
    0x1f, 0x8b, 0x08, 0x00, 0x00, 0x00, 0x00, 0x00, 0x02, 0xff, 0x63, 0x60, 0x18, 0x05, 0xa3, 0x60,
    0x14, 0x8c, 0x58, 0x00, 0x00, 0xed, 0x57, 0x3b, 0x0e, 0x01, 0x04, 0x00, 0x00,
};
