//! Port of filtra/src/plan/buffers.rs: assigns the images of a list of steps
//! to as few buffers as possible.
const std = @import("std");
const Allocator = std.mem.Allocator;
const core = @import("core.zig");
const plan = @import("plan.zig");

const IntRect = core.IntRect;
const ImageId = plan.ImageId;
const Step = plan.Step;

/// The buffers that hold the images of a list of steps.
pub const Buffers = struct {
    /// The largest number of pixels each buffer holds.
    sizes: []const u64,
    /// The buffer of each image that a step writes, indexed by `ImageId`.
    images: []const ?usize,
};

/// Assigns the images of `steps`, which cover `rects`, to as few buffers as possible.
pub fn assignBuffers(arena: Allocator, steps: []const Step, rects: []const IntRect, output: ImageId) Allocator.Error!Buffers {
    // The reads of all steps, each step's ending at its entry in `ends`.
    var reads: std.ArrayList(ImageId) = .empty;
    const ends = try arena.alloc(usize, steps.len);
    const last_reads = try arena.alloc(?usize, rects.len);
    @memset(last_reads, null);
    const written = try arena.alloc(bool, rects.len);
    @memset(written, false);

    for (steps, 0..) |*step, index| {
        const start = reads.items.len;
        var it = step.reads();
        while (it.next()) |read| try reads.append(arena, read);
        ends[index] = reads.items.len;

        for (reads.items[start..]) |read| last_reads[read] = index;

        const dst = step.writes();
        std.debug.assert(!written[dst]); // the planner writes every image once
        written[dst] = true;
    }

    last_reads[output] = std.math.maxInt(usize);

    var pool: Pool = .{};
    const assigned = try arena.alloc(?usize, rects.len);
    @memset(assigned, null);
    var start: usize = 0;

    for (steps, ends, 0..) |*step, end, index| {
        const dst = step.writes();
        const step_reads = reads.items[start..end];
        start = end;

        for (step_reads) |read| {
            std.debug.assert(assigned[read] != null or !written[read]); // read before written
        }

        assigned[dst] = try pool.allocate(arena, rects[dst]);

        // A step may read an image more than once, so clearing its last read keeps its buffer from
        // being freed twice.
        for (step_reads) |read| {
            if (last_reads[read] == index) {
                if (assigned[read]) |buffer| try pool.free.append(arena, buffer);
                last_reads[read] = null;
            }
        }

        if (last_reads[dst] == null) {
            if (assigned[dst]) |buffer| try pool.free.append(arena, buffer);
        }
    }

    return .{
        .sizes = pool.sizes.items,
        .images = assigned,
    };
}

const Pool = struct {
    /// The largest number of pixels each buffer holds.
    sizes: std.ArrayList(u64) = .empty,
    free: std.ArrayList(usize) = .empty,

    /// A free buffer for `rect`, preferring the smallest one that is large enough.
    fn allocate(self: *Pool, arena: Allocator, rect: IntRect) Allocator.Error!usize {
        const size: u64 = @as(u64, rect.width()) * @as(u64, rect.height());
        var fitting: ?usize = null;
        for (self.free.items, 0..) |buffer, index| {
            if (self.sizes.items[buffer] < size) continue;
            // The first of the smallest, as Rust's `min_by_key`.
            if (fitting) |best| {
                if (self.sizes.items[buffer] < self.sizes.items[self.free.items[best]]) fitting = index;
            } else {
                fitting = index;
            }
        }

        const choice: ?usize = fitting orelse if (self.free.items.len != 0) 0 else null;
        const buffer = if (choice) |index|
            self.free.swapRemove(index)
        else blk: {
            try self.sizes.append(arena, 0);
            break :blk self.sizes.items.len - 1;
        };

        self.sizes.items[buffer] = @max(self.sizes.items[buffer], size);

        return buffer;
    }
};

test "buffers are reused along a chain" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const rect: IntRect = .init(0, 0, 10, 10);
    var steps: [10]Step = undefined;
    for (&steps, 0..) |*step, i| step.* = .{ .offset = .{ .src = i, .dst = i + 1, .dx = 1, .dy = 1 } };
    var rects: [11]IntRect = undefined;
    @memset(&rects, rect);

    const buffers = try assignBuffers(arena, &steps, &rects, 10);
    try std.testing.expectEqualSlices(u64, &.{ 100, 100 }, buffers.sizes);
    try std.testing.expectEqual(@as(?usize, null), buffers.images[0]);
}
