//! Port of filtra/src/plan/mod.rs: turns a filter into steps on pixel images,
//! which settle everything that affects the result.
//!
//! Every step writes all pixels of its destination image. Pixels outside of a
//! source image are transparent black.
const std = @import("std");
const Allocator = std.mem.Allocator;
const core = @import("core.zig");
const types = @import("types.zig");

pub const Buffers = @import("buffers.zig").Buffers;
pub const assignBuffers = @import("buffers.zig").assignBuffers;
pub const plan = @import("planner.zig").plan;

const IntRect = core.IntRect;
const ColorSpace = core.ColorSpace;

/// The steps that evaluate a filter.
pub const Steps = struct {
    /// The steps in execution order.
    steps: []const Step,
    /// The pixels of each image, indexed by `ImageId`.
    rects: []const IntRect,
    /// The result in sRGB.
    output: ImageId,
};

/// An image that a step reads or writes: its index in `Steps.rects`.
pub const ImageId = usize;

/// An operation that computes the result of a primitive.
pub const Step = union(enum) {
    /// Copies the alpha channel of an image with black color.
    alpha: struct { src: ImageId, dst: ImageId },
    /// Converts the colors of an image.
    convert: struct {
        src: ImageId,
        dst: ImageId,
        from: ColorSpace,
        to: ColorSpace,
    },
    /// Fills with a premultiplied color.
    flood: struct { dst: ImageId, color: [4]u8 },
    /// Fills with the image of an `feImage` node, which the caller renders.
    image: struct {
        dst: ImageId,
        /// The index of the `feImage` node in the filter.
        node: usize,
    },
    /// Moves an image by whole pixels.
    offset: struct { src: ImageId, dst: ImageId, dx: i64, dy: i64 },
    /// Repeats the `cell` part of an image.
    tile: struct {
        src: ImageId,
        /// The repeated pixels.
        cell: IntRect,
        dst: ImageId,
    },
    /// Composites `src` onto `backdrop`.
    composite: struct {
        src: ImageId,
        backdrop: ImageId,
        operator: types.CompositeOperator,
        dst: ImageId,
    },
    /// Blends `src` into `backdrop`.
    blend: struct {
        src: ImageId,
        backdrop: ImageId,
        mode: types.BlendMode,
        /// Whether the result is composited onto the backdrop with source over.
        composite: bool,
        dst: ImageId,
    },
    /// Stacks images with source over, the first one at the bottom.
    merge: struct { srcs: []const ImageId, dst: ImageId },
    /// Sets each pixel to the component-wise minimum or maximum of an image over the
    /// `2 rx + 1` by `2 ry + 1` pixels centered on it.
    morphology: struct {
        src: ImageId,
        dst: ImageId,
        operator: types.MorphologyOperator,
        rx: u32,
        ry: u32,
    },
    /// Moves the pixels of `src` by the channels of `map`.
    displacement_map: struct {
        src: ImageId,
        map: ImageId,
        dst: ImageId,
        /// The horizontal and vertical displacement scale in pixels.
        scale: [2]f32,
        /// The channels of `map` moving pixels along x and y.
        channels: [2]types.ColorChannel,
    },
    /// Fills with Perlin turbulence.
    turbulence: struct {
        dst: ImageId,
        turbulence: core.Turbulence,
    },
    /// Transforms the unpremultiplied colors of an image with a matrix.
    color_matrix: struct {
        src: ImageId,
        dst: ImageId,
        /// A 4×5 matrix in row-major order, applied to `[R, G, B, A, 1]`.
        matrix: [20]f32,
    },
    /// Remaps the unpremultiplied channels of an image with a function per channel.
    component_transfer: struct {
        src: ImageId,
        dst: ImageId,
        /// The functions of red, green, blue and alpha, as the values at the start and end of
        /// equal regions of `[0, 1]`.
        functions: [4][]const [2]f32,
    },
    /// Sets each pixel to the sum of the pixels of `src` around it, weighted by a matrix.
    convolve_matrix: struct {
        src: ImageId,
        dst: ImageId,
        convolution: core.Convolution,
    },
    /// Lights the alpha of `src` as a height map, sampled at the corner of each pixel with the
    /// smallest user-space coordinates.
    lighting: struct {
        src: ImageId,
        dst: ImageId,
        lighting: core.Lighting,
    },
    /// Blurs an image with a Gaussian.
    gaussian_blur: struct {
        src: ImageId,
        dst: ImageId,
        /// The standard deviations along x and y in pixels.
        std_dev: [2]f32,
    },

    /// The images a step reads, in order.
    pub fn reads(self: *const Step) Reads {
        var out: Reads = .{ .fixed = .{ null, null }, .rest = &.{} };
        switch (self.*) {
            .flood, .image, .turbulence => {},
            .alpha => |s| out.fixed[0] = s.src,
            .convert => |s| out.fixed[0] = s.src,
            .offset => |s| out.fixed[0] = s.src,
            .tile => |s| out.fixed[0] = s.src,
            .composite => |s| out.fixed = .{ s.src, s.backdrop },
            .blend => |s| out.fixed = .{ s.src, s.backdrop },
            .merge => |s| out.rest = s.srcs,
            .morphology => |s| out.fixed[0] = s.src,
            .displacement_map => |s| out.fixed = .{ s.src, s.map },
            .color_matrix => |s| out.fixed[0] = s.src,
            .component_transfer => |s| out.fixed[0] = s.src,
            .convolve_matrix => |s| out.fixed[0] = s.src,
            .lighting => |s| out.fixed[0] = s.src,
            .gaussian_blur => |s| out.fixed[0] = s.src,
        }
        return out;
    }

    /// The image a step writes.
    pub fn writes(self: *const Step) ImageId {
        return switch (self.*) {
            inline else => |s| s.dst,
        };
    }
};

/// The images a step reads: up to two fixed ones, then the rest of a merge.
pub const Reads = struct {
    fixed: [2]?ImageId,
    rest: []const ImageId,
    index: usize = 0,

    pub fn next(self: *Reads) ?ImageId {
        while (self.index < 2) {
            const i = self.index;
            self.index += 1;
            if (self.fixed[i]) |id| return id;
        }
        const rest_index = self.index - 2;
        if (rest_index < self.rest.len) {
            self.index += 1;
            return self.rest[rest_index];
        }
        return null;
    }
};
