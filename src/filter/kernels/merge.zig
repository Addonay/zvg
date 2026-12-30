//! Port of filtra_kernels/src/merge.rs: `feMerge`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const core = @import("../core.zig");
const simd = @import("simd.zig");
const pixmap = @import("pixmap.zig");

const Source = simd.Source;
const Target = simd.Target;

/// `feMerge`: the inputs source over each other, bottom first.
pub fn merge(arena: Allocator, inputs: []const Source, dst: Target) Allocator.Error!void {
    const rects = try arena.alloc(core.IntRect, inputs.len);
    for (inputs, rects) |input, *rect| rect.* = input.rect();
    const rows = try arena.alloc([]const u8, inputs.len);

    var segments = pixmap.Segments.init(dst, rects);
    while (segments.next()) |segment| {
        // Inputs that don't cover the segment are transparent, which source over leaves out.
        var count: usize = 0;
        for (inputs) |input| {
            if (input.row(segment.y, segment.x0, segment.x1)) |bytes| {
                rows[count] = bytes;
                count += 1;
            }
        }

        const output = segment.output;
        if (count == 0) {
            @memset(output, 0);
            continue;
        }

        @memcpy(output, rows[0]);
        for (rows[1..count]) |source| {
            var chunks: simd.ChunkIter(1) = .init(.{source}, output);
            while (chunks.next()) |item| {
                const backdrop = simd.Wide.load(item.output);
                const result = simd.combine(simd.Wide.load(item.inputs[0]), backdrop, {}, simd.sourceOver);
                result.store(item.output);
            }
        }
    }
}
