//! Port of resvg/crates/resvg/src/mask.rs.
const std = @import("std");
const Allocator = std.mem.Allocator;
const raster = @import("../raster/root.zig");
const pathlib = @import("../path/root.zig");
const tree = @import("../tree.zig");
const root = @import("root.zig");

const log = std.log.scoped(.zvg);

/// Applies a mask to `pixmap`. The mask is drawn with the same transform as the
/// group, clipped to the mask's rect, and turned into alpha or luminance.
pub fn apply(gpa: Allocator, ctx: *const root.Context, mask: *const tree.Mask, transform: pathlib.Transform, pixmap: *raster.Pixmap) Allocator.Error!void {
    if (!mask.root.hasChildren()) {
        pixmap.fill(raster.Color.TRANSPARENT);
        return;
    }

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    const size = pixmap.size();
    var mask_pixmap = (try raster.Pixmap.init(gpa, size.width, size.height)).?;
    defer mask_pixmap.deinit(gpa);

    {
        // TODO: only when needed
        // Mask has to be clipped by mask.region
        var alpha_mask = (try raster.Mask.init(gpa, size.width, size.height)).?;
        defer alpha_mask.deinit(gpa);
        const rect_path = try pathlib.PathBuilder.fromRect(a, mask.rect.toRect());
        try alpha_mask.fillPath(gpa, &rect_path, .winding, true, transform);

        var mask_mut = mask_pixmap.asMut();
        try root.renderNodes(ctx, &mask.root, transform, &mask_mut);

        mask_pixmap.applyMask(&alpha_mask);
    }

    if (mask.mask) |sub| {
        try apply(gpa, ctx, sub, transform, pixmap);
    }

    const mask_type: raster.MaskType = switch (mask.kind) {
        .luminance => .luminance,
        .alpha => .alpha,
    };

    if (mask.kind == .luminance and mask.color_interpolation == .linear_rgb) {
        intoLinearRgb(mask_pixmap.dataMut());
    }

    var mask_final = try raster.Mask.fromPixmap(gpa, mask_pixmap.asRef(), mask_type);
    defer mask_final.deinit(gpa);
    pixmap.applyMask(&mask_final);
}

/// Turns RGBA8 pixels (colours still multiplied by alpha) into linear RGB, in place.
fn intoLinearRgb(data: []u8) void {
    var i: usize = 0;
    while (i + 4 <= data.len) : (i += 4) {
        const a: f32 = @as(f32, @floatFromInt(data[i + 3])) / 255.0;
        for (0..3) |k| {
            const c = data[i + k];
            const lin = SRGB_TO_LINEAR_RGB_TABLE[std.math.lossyCast(u8, @as(f32, @floatFromInt(c)) / a + 0.5)];
            data[i + k] = std.math.lossyCast(u8, @as(f32, @floatFromInt(lin)) * a + 0.5);
        }
    }
}

/// Precomputed sRGB to LinearRGB table.
///
/// ```text
/// if (C_srgb <= 0.04045)
///     C_lin = C_srgb / 12.92;
///  else
///     C_lin = pow((C_srgb + 0.055) / 1.055, 2.4);
/// ```
const SRGB_TO_LINEAR_RGB_TABLE: [256]u8 = .{
    0,   0,   0,   0,   0,   0,   0,   1,   1,   1,   1,   1,   1,   1,   1,   1,
    1,   1,   2,   2,   2,   2,   2,   2,   2,   2,   3,   3,   3,   3,   3,   3,
    4,   4,   4,   4,   4,   5,   5,   5,   5,   6,   6,   6,   6,   7,   7,   7,
    8,   8,   8,   8,   9,   9,   9,   10,  10,  10,  11,  11,  12,  12,  12,  13,
    13,  13,  14,  14,  15,  15,  16,  16,  17,  17,  17,  18,  18,  19,  19,  20,
    20,  21,  22,  22,  23,  23,  24,  24,  25,  25,  26,  27,  27,  28,  29,  29,
    30,  30,  31,  32,  32,  33,  34,  35,  35,  36,  37,  37,  38,  39,  40,  41,
    41,  42,  43,  44,  45,  45,  46,  47,  48,  49,  50,  51,  51,  52,  53,  54,
    55,  56,  57,  58,  59,  60,  61,  62,  63,  64,  65,  66,  67,  68,  69,  70,
    71,  72,  73,  74,  76,  77,  78,  79,  80,  81,  82,  84,  85,  86,  87,  88,
    90,  91,  92,  93,  95,  96,  97,  99,  100, 101, 103, 104, 105, 107, 108, 109,
    111, 112, 114, 115, 116, 118, 119, 121, 122, 124, 125, 127, 128, 130, 131, 133,
    134, 136, 138, 139, 141, 142, 144, 146, 147, 149, 151, 152, 154, 156, 157, 159,
    161, 163, 164, 166, 168, 170, 171, 173, 175, 177, 179, 181, 183, 184, 186, 188,
    190, 192, 194, 196, 198, 200, 202, 204, 206, 208, 210, 212, 214, 216, 218, 220,
    222, 224, 226, 229, 231, 233, 235, 237, 239, 242, 244, 246, 248, 250, 253, 255,
};

test "table has an entry per value" {
    try std.testing.expectEqual(@as(u8, 0), SRGB_TO_LINEAR_RGB_TABLE[0]);
    try std.testing.expectEqual(@as(u8, 255), SRGB_TO_LINEAR_RGB_TABLE[255]);
}
