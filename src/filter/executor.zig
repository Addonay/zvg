//! Port of filtra/src/cpu/mod.rs (the buffer pool) and filtra/src/cpu/executor.rs
//! (runs the steps of a plan with the kernels).
//!
//! Buffers are plain `[]u8` from the `gpa` the caller gives. A pool keeps up to
//! `max_buffers` of them between calls; `apply` uses a pool of 0, so they are
//! freed when the filter is done.
const std = @import("std");
const Allocator = std.mem.Allocator;
const core = @import("core.zig");
const plan_mod = @import("plan.zig");
const kernels = @import("kernels/root.zig");
const root = @import("root.zig");

const IntRect = core.IntRect;
const ImageId = plan_mod.ImageId;
const Step = plan_mod.Step;

/// Reusable memory for the intermediate images of `apply`.
pub const BufferPool = struct {
    buffers: std.ArrayList([]u8) = .empty,
    max_buffers: usize,

    /// Creates an empty pool that keeps up to `max_buffers` buffers between calls.
    pub fn init(max_buffers: usize) BufferPool {
        return .{ .max_buffers = max_buffers };
    }

    /// Frees every buffer the pool holds.
    pub fn deinit(self: *BufferPool, gpa: Allocator) void {
        for (self.buffers.items) |buffer| gpa.free(buffer);
        self.buffers.deinit(gpa);
    }

    /// The number of bytes held.
    pub fn memory(self: *const BufferPool) usize {
        var total: usize = 0;
        for (self.buffers.items) |buffer| total += buffer.len;
        return total;
    }

    /// Frees buffers, largest first, until at most `bytes` are held.
    pub fn shrinkTo(self: *BufferPool, gpa: Allocator, bytes: usize) void {
        while (self.memory() > bytes) {
            const buffer = self.buffers.orderedRemove(0);
            gpa.free(buffer);
        }
    }

    /// The first `count` buffers of the pool, padded with empty ones. The pool keeps the rest.
    fn take(self: *BufferPool, gpa: Allocator, count: usize) Allocator.Error![][]u8 {
        const n = @min(count, self.buffers.items.len);
        const out = try gpa.alloc([]u8, count);
        for (out, 0..) |*buffer, i| buffer.* = if (i < n) self.buffers.items[i] else &.{};
        self.buffers.replaceRangeAssumeCapacity(0, n, &.{});

        return out;
    }

    /// Takes back the buffers of a run. Buffers the pool has no room for are freed.
    fn keep(self: *BufferPool, gpa: Allocator, buffers: [][]u8) void {
        for (buffers) |buffer| {
            if (buffer.len == 0) continue;
            self.buffers.append(gpa, buffer) catch {
                gpa.free(buffer);
                continue;
            };
        }
        gpa.free(buffers);

        std.mem.sortUnstable([]u8, self.buffers.items, {}, largerFirst);
        while (self.buffers.items.len > self.max_buffers) {
            const buffer = self.buffers.pop().?;
            gpa.free(buffer);
        }
    }

    fn largerFirst(_: void, a: []u8, b: []u8) bool {
        return a.len > b.len;
    }
};

/// Runs `steps` on `pixmap`. `renderer.render(node, rect, data)` draws the
/// content of an `feImage` node into `data`, which holds the pixels of `rect`.
pub fn execute(
    pool: *BufferPool,
    gpa: Allocator,
    steps: plan_mod.Steps,
    assignment: plan_mod.Buffers,
    pixmap: root.PixmapMut,
    renderer: anytype,
) Allocator.Error!void {
    const images = try gpa.alloc(Image, steps.rects.len);
    defer gpa.free(images);
    for (steps.rects, assignment.images, images) |rect, buffer, *image| {
        image.* = .{
            .location = if (buffer) |b| .{ .buffer = b } else .source,
            .rect = rect,
        };
    }

    const in_place = blk: {
        if (steps.steps.len == 0) break :blk false;
        const last = steps.steps[steps.steps.len - 1];
        // `render_image` needs the rows of the image to be contiguous.
        if (last.writes() != steps.output or std.meta.activeTag(last) == .image) break :blk false;
        var reads = last.reads();
        while (reads.next()) |read| {
            if (assignment.images[read] == null) break :blk false;
        }
        break :blk true;
    };

    if (in_place) images[steps.output].location = .output;

    var store: Store = .{
        .pixmap = pixmap,
        .images = images,
        .buffers = try pool.take(gpa, assignment.sizes.len),
        .gpa = gpa,
    };
    defer pool.keep(gpa, store.buffers);

    // Kernels that need scratch memory allocate it from here; it is emptied after each step.
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();

    if (try blurInPlace(&store, steps, scratch.allocator())) return;
    for (steps.steps) |step| {
        try executeStep(&store, step, renderer, scratch.allocator());
        _ = scratch.reset(.retain_capacity);
    }

    if (!in_place) {
        const rect = store.images[steps.output].rect;
        var job = store.beginOutput(rect);
        kernels.offset(job.inputs.read(steps.output), job.target, .{ 0, 0 });
    }
}

// A standalone linear-light blur normally needs two full-size color
// buffers. Pointwise conversion can alias the input, and a multipass blur
// finishes reading the input before its final pass writes the output.
fn blurInPlace(store: *Store, plan: plan_mod.Steps, arena: Allocator) Allocator.Error!bool {
    const steps = plan.steps;
    if (steps.len != 3 or steps[0] != .convert or steps[1] != .gaussian_blur or steps[2] != .convert) return false;
    const before = steps[0].convert;
    const blur = steps[1].gaussian_blur;
    const after = steps[2].convert;
    if (before.dst != blur.src or blur.dst != after.src or after.dst != plan.output or
        before.from == before.to or after.from == after.to or store.images[before.src].location != .source) return false;
    const input = plan.rects[before.src];
    const output = plan.rects[blur.dst];
    if (!std.meta.eql(input, plan.rects[blur.src]) or !std.meta.eql(output, plan.rects[after.dst])) return false;
    const pm = &store.pixmap;
    const src = pm.source().clip(input);
    const dst = pm.target().clip(output);
    if (!std.meta.eql(src.rect(), input) or !std.meta.eql(dst.rect(), output)) return false;
    const kernel = try core.Blur.init(arena, blur.std_dev, input, output);
    if (kernel != .decimated or kernel.decimated.passes.len < 2) return false;
    try kernels.convert(arena, src, pm.target().clip(input), before.from, before.to);
    try @import("kernels/blur.zig").decimated(arena, src, dst, kernel.decimated.passes, kernel.decimated.weights);
    _ = store.beginOutput(output);
    try kernels.convert(arena, pm.source().clip(output), dst, after.from, after.to);
    return true;
}

const Location = union(enum) {
    source,
    buffer: usize,
    output,
};

const Image = struct {
    location: Location,
    rect: IntRect,
};

/// The images of a run, with the buffers that hold them.
const Store = struct {
    pixmap: root.PixmapMut,
    images: []Image,
    buffers: [][]u8,
    gpa: Allocator,

    /// The inputs of a step. Images held by the pixmap are read only when `source` is set.
    fn inputs(self: *const Store, with_source: bool) Inputs {
        return .{
            .images = self.images,
            .buffers = self.buffers,
            .source = if (with_source) self.pixmap.source() else null,
        };
    }

    /// Starts writing to `id`: the image takes its buffer out of the pool while the step runs.
    fn begin(self: *Store, id: ImageId) Allocator.Error!Job {
        const image = self.images[id];
        switch (image.location) {
            .buffer => |buffer| {
                const full = try sized(self.gpa, &self.buffers[buffer], image.rect);
                const len = lenOf(image.rect);
                self.buffers[buffer] = &.{};
                return .{
                    .inputs = self.inputs(true),
                    .target = kernels.Target.init(full[0..len], image.rect.width(), image.rect.height(), image.rect.x0, image.rect.y0),
                    .restore = .{ .buffer = buffer, .full = full },
                };
            },
            .output => return self.beginOutput(image.rect),
            // The planner never writes the source.
            .source => unreachable,
        }
    }

    /// Starts writing the output rect of the pixmap. The pixmap outside of it is made transparent.
    fn beginOutput(self: *Store, rect: IntRect) Job {
        const bounds = self.pixmap.target().rect();

        const outside = [4]IntRect{
            .init(bounds.x0, bounds.y0, bounds.x1, rect.y0),
            .init(bounds.x0, rect.y1, bounds.x1, bounds.y1),
            .init(bounds.x0, rect.y0, rect.x0, rect.y1),
            .init(rect.x1, rect.y0, bounds.x1, rect.y1),
        };
        for (outside) |area| kernels.flood(self.pixmap.target().clip(area), .{ 0, 0, 0, 0 });

        return .{
            .inputs = self.inputs(false),
            .target = self.pixmap.target().clip(rect),
            .restore = null,
        };
    }

    /// The buffer of `id`, sized for its rect and cleared by the caller if needed.
    fn bufferOf(self: *Store, id: ImageId) Allocator.Error!struct { rect: IntRect, data: []u8 } {
        const image = self.images[id];
        const buffer = switch (image.location) {
            .buffer => |b| b,
            // Only steps that draw into a buffer use this, and the planner keeps those out of the output.
            .source, .output => unreachable,
        };
        const full = try sized(self.gpa, &self.buffers[buffer], image.rect);
        return .{ .rect = image.rect, .data = full[0..lenOf(image.rect)] };
    }
};

/// A write in progress: the inputs to read, and the target to write.
const Job = struct {
    inputs: Inputs,
    target: kernels.Target,
    restore: ?struct { buffer: usize, full: []u8 } = null,

    /// Gives the buffer back to the pool.
    fn end(self: *Job, store: *Store) void {
        if (self.restore) |r| store.buffers[r.buffer] = r.full;
    }
};

const Inputs = struct {
    images: []const Image,
    buffers: []const []u8,
    source: ?kernels.Source,

    fn read(self: Inputs, id: ImageId) kernels.Source {
        const image = self.images[id];

        return switch (image.location) {
            // The pixmap holds the source only when the step doesn't write to it.
            .source => self.source.?.clip(image.rect),
            .buffer => |buffer| kernels.Source.init(
                self.buffers[buffer][0..lenOf(image.rect)],
                image.rect.width(),
                image.rect.height(),
                image.rect.x0,
                image.rect.y0,
            ),
            // No step reads the output while it is being written.
            .output => unreachable,
        };
    }
};

fn executeStep(store: *Store, step: Step, renderer: anytype, arena: Allocator) Allocator.Error!void {
    switch (step) {
        .alpha => |s| {
            var job = try store.begin(s.dst);
            defer job.end(store);
            kernels.alpha(job.inputs.read(s.src), job.target);
        },
        .convert => |s| {
            var job = try store.begin(s.dst);
            defer job.end(store);
            try kernels.convert(arena, job.inputs.read(s.src), job.target, s.from, s.to);
        },
        .flood => |s| {
            var job = try store.begin(s.dst);
            defer job.end(store);
            kernels.flood(job.target, s.color);
        },
        .image => |s| {
            const rendered = try store.bufferOf(s.dst);
            @memset(rendered.data, 0);

            if (!rendered.rect.isEmpty()) {
                try renderer.render(s.node, rendered.rect, rendered.data);
            }
        },
        .offset => |s| {
            var job = try store.begin(s.dst);
            defer job.end(store);
            kernels.offset(job.inputs.read(s.src), job.target, .{ s.dx, s.dy });
        },
        .tile => |s| {
            var job = try store.begin(s.dst);
            defer job.end(store);
            kernels.tile(job.inputs.read(s.src), job.target, s.cell);
        },
        .composite => |s| {
            var job = try store.begin(s.dst);
            defer job.end(store);
            const src = job.inputs.read(s.src);
            const backdrop = job.inputs.read(s.backdrop);
            kernels.composite(src, backdrop, job.target, s.operator);
        },
        .blend => |s| {
            var job = try store.begin(s.dst);
            defer job.end(store);
            const src = job.inputs.read(s.src);
            const backdrop = job.inputs.read(s.backdrop);
            kernels.blend(src, backdrop, job.target, s.mode, s.composite);
        },
        .merge => |s| {
            var job = try store.begin(s.dst);
            defer job.end(store);
            const srcs = try arena.alloc(kernels.Source, s.srcs.len);
            for (s.srcs, srcs) |src, *out| out.* = job.inputs.read(src);
            try kernels.merge(arena, srcs, job.target);
        },
        .morphology => |s| {
            var job = try store.begin(s.dst);
            defer job.end(store);
            try kernels.morphology(arena, job.inputs.read(s.src), job.target, s.operator, .{ s.rx, s.ry });
        },
        .displacement_map => |s| {
            var job = try store.begin(s.dst);
            defer job.end(store);
            const src = job.inputs.read(s.src);
            const map = job.inputs.read(s.map);
            kernels.displacementMap(src, map, job.target, s.scale, s.channels);
        },
        .turbulence => |s| {
            var job = try store.begin(s.dst);
            defer job.end(store);
            try kernels.turbulence(arena, job.target, &s.turbulence);
        },
        .color_matrix => |s| {
            var job = try store.begin(s.dst);
            defer job.end(store);
            kernels.colorMatrix(job.inputs.read(s.src), job.target, &s.matrix);
        },
        .component_transfer => |s| {
            var job = try store.begin(s.dst);
            defer job.end(store);
            kernels.componentTransfer(job.inputs.read(s.src), job.target, s.functions);
        },
        .convolve_matrix => |s| {
            var job = try store.begin(s.dst);
            defer job.end(store);
            try kernels.convolveMatrix(arena, job.inputs.read(s.src), job.target, &s.convolution);
        },
        .lighting => |s| {
            var job = try store.begin(s.dst);
            defer job.end(store);
            try kernels.lighting(arena, job.inputs.read(s.src), job.target, &s.lighting);
        },
        .gaussian_blur => |s| {
            var job = try store.begin(s.dst);
            defer job.end(store);
            try kernels.gaussianBlur(arena, job.inputs.read(s.src), job.target, s.std_dev);
        },
    }
}

/// The buffer `slot` holds, grown to fit `rect` if it is too small. A new buffer is zeroed.
fn sized(gpa: Allocator, slot: *[]u8, rect: IntRect) Allocator.Error![]u8 {
    const needed = lenOf(rect);
    if (slot.len < needed) {
        if (slot.len != 0) gpa.free(slot.*);
        const fresh = try gpa.alloc(u8, needed);
        @memset(fresh, 0);
        slot.* = fresh;
    }

    return slot.*;
}

fn lenOf(rect: IntRect) usize {
    return @as(usize, rect.width()) * @as(usize, rect.height()) * 4;
}

test "in-place linear blur matches separate planes with clipped output" {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var data: [39 * 27 * 4]u8 = undefined;
    for (0..39 * 27) |i| {
        const channel: u8 = @truncate(i * 79);
        data[i * 4 ..][0..4].* = .{ channel, channel / 2, channel / 3, channel };
    }
    const input = IntRect.init(0, 0, 39, 27);
    const output = IntRect.init(1, 2, 35, 23);
    const std_dev = [2]f32{ 5, 3 };
    const steps = plan_mod.Steps{
        .steps = &.{
            .{ .convert = .{ .src = 0, .dst = 1, .from = .srgb, .to = .linear_rgb } },
            .{ .gaussian_blur = .{ .src = 1, .dst = 2, .std_dev = std_dev } },
            .{ .convert = .{ .src = 2, .dst = 3, .from = .linear_rgb, .to = .srgb } },
        },
        .rects = &.{ input, input, output, output },
        .output = 3,
    };
    var images = [_]Image{.{ .location = .source, .rect = input }};
    var store = Store{ .pixmap = .fromData(&data, 39, 27), .images = &images, .buffers = &.{}, .gpa = gpa };
    var temp: [data.len]u8 = undefined;
    var blurred: [data.len]u8 = undefined;
    var expected: [data.len]u8 = @splat(0);
    var linear = root.PixmapMut.fromData(&temp, 39, 27);
    var result = root.PixmapMut.fromData(&blurred, 39, 27);
    var reference = root.PixmapMut.fromData(&expected, 39, 27);
    try kernels.convert(a, store.pixmap.source(), linear.target(), .srgb, .linear_rgb);
    try kernels.gaussianBlur(a, linear.source(), result.target().clip(output), std_dev);
    try kernels.convert(a, result.source().clip(output), reference.target().clip(output), .linear_rgb, .srgb);
    try std.testing.expect(try blurInPlace(&store, steps, a));
    try std.testing.expectEqualSlices(u8, &expected, &data);
}
