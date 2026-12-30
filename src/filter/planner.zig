//! Port of filtra/src/plan/planner.rs: plans a filter into steps on pixel
//! images. Everything that changes the result is settled here: subregions,
//! color spaces, the sizes of the images, and the constants of each kernel.
const std = @import("std");
const Allocator = std.mem.Allocator;
const types = @import("types.zig");
const core = @import("core.zig");
const plan_mod = @import("plan.zig");
const root = @import("root.zig");

const Transform = root.Transform;
const IntRect = core.IntRect;
const ColorSpace = core.ColorSpace;
const ImageId = plan_mod.ImageId;
const Step = plan_mod.Step;
const Steps = plan_mod.Steps;

/// Plans `filter` for a source image covering `bounds`.
pub fn plan(arena: Allocator, filter: *const types.Filter, transform: Transform, bounds: IntRect) Allocator.Error!Steps {
    var planner = try Planner.init(arena, filter, transform, bounds);
    const output = try planner.planOutput();

    return .{
        .steps = try planner.steps.toOwnedSlice(arena),
        .rects = try planner.rects.toOwnedSlice(arena),
        .output = output,
    };
}

const Planner = struct {
    arena: Allocator,
    nodes: []const types.Node,
    transform: Transform,
    /// The filter region, clipped to the source.
    region: IntRect,
    subregions: []const types.Rect,
    /// The outputs of the nodes, followed by `SourceGraphic` and `SourceAlpha`.
    outputs: []?Output,
    steps: std.ArrayList(Step) = .empty,
    rects: std.ArrayList(IntRect) = .empty,

    fn init(arena: Allocator, filter: *const types.Filter, transform: Transform, bounds: IntRect) Allocator.Error!Planner {
        const nodes = filter.nodes;
        const outputs = try arena.alloc(?Output, nodes.len + 2);
        @memset(outputs, null);
        return .{
            .arena = arena,
            .nodes = nodes,
            .transform = transform,
            .region = coveredPixels(transform, filter.region).intersect(bounds),
            .subregions = try filter.subregions(arena),
            .outputs = outputs,
        };
    }

    fn planOutput(self: *Planner) Allocator.Error!ImageId {
        if (self.nodes.len == 0) {
            // A filter without primitives makes the element transparent.
            const dst = try self.image(.{});
            try self.steps.append(self.arena, .{ .flood = .{ .dst = dst, .color = .{ 0, 0, 0, 0 } } });

            return dst;
        }

        const last = self.nodes.len - 1;
        const needed = try self.arena.alloc(bool, self.nodes.len);
        @memset(needed, false);
        needed[last] = true;

        var index = self.nodes.len;
        while (index > 0) {
            index -= 1;
            if (needed[index]) {
                for (self.nodes[index].inputs) |input| {
                    switch (input) {
                        .result => |result| needed[result] = true,
                        else => {},
                    }
                }
            }
        }

        for (0..self.nodes.len) |i| {
            if (needed[i]) try self.planNode(i);
        }

        return self.convert(last, .srgb);
    }

    fn planNode(self: *Planner, index: usize) Allocator.Error!void {
        const node = self.nodes[index];
        const subregion = coveredPixels(self.transform, self.subregions[index]);
        const slots = try self.arena.alloc(usize, node.inputs.len);
        for (node.inputs, slots) |input, *slot| slot.* = try self.planInput(input);
        const first: ?Output = if (slots.len > 0) self.outputs[slots[0]].? else null;

        const interpolation: ColorSpace = switch (node.color_interpolation) {
            .linear_rgb => .linear_rgb,
            .srgb, .auto => .srgb,
        };
        // `feOffset`, `feTile` and `feDisplacementMap` move pixels without changing them, so their
        // result stays in the color space of their input (§10). Only the displacement map is read
        // in the primitive's color space (§9.11).
        const tag = std.meta.activeTag(node.primitive);
        const space: ColorSpace = switch (tag) {
            .image, .flood => .srgb,
            .offset, .tile, .displacement_map => if (first) |f| f.space else interpolation,
            else => interpolation,
        };
        const map: ?usize = if (tag == .displacement_map) 1 else null;
        // Lighting only reads alpha (§9.10, §9.19), which no color space changes.
        const alpha_only = tag == .diffuse_lighting or tag == .specular_lighting;

        const inputs = try self.arena.alloc(ImageId, slots.len);
        for (slots, inputs, 0..) |slot, *input, i| {
            if (alpha_only) {
                input.* = self.outputs[slot].?.image;
            } else {
                const in_space = if (map != null and map.? == i) interpolation else space;
                input.* = try self.convert(slot, in_space);
            }
        }
        const dst = try self.image(subregion.intersect(self.region));
        const step = try self.primitiveStep(index, node, dst, subregion, first, inputs, space);

        try self.steps.append(self.arena, step);
        self.outputs[index] = .{
            .image = dst,
            .space = space,
            .converted = null,
            .subregion = subregion,
        };
    }

    /// The step of a node, once its inputs are planned. Some primitives add
    /// steps of their own before it.
    fn primitiveStep(
        self: *Planner,
        index: usize,
        node: types.Node,
        dst: ImageId,
        subregion: IntRect,
        first: ?Output,
        inputs: []const ImageId,
        space: ColorSpace,
    ) Allocator.Error!Step {
        const ts = self.transform;
        switch (node.primitive) {
            .flood => |flood| {
                if (inputs.len == 0) return .{ .flood = .{
                    .dst = dst,
                    .color = premultipliedRgba8(flood.color.withOpacity(flood.opacity)),
                } };
            },
            // Image content is rendered by the caller.
            .image => {
                if (inputs.len == 0) return .{ .image = .{ .dst = dst, .node = index } };
            },
            .offset => |offset| {
                if (inputs.len == 1) {
                    const d = self.offsetBy(offset.dx, offset.dy);
                    return .{ .offset = .{ .src = inputs[0], .dst = dst, .dx = d[0], .dy = d[1] } };
                }
            },
            .tile => {
                if (inputs.len == 1) return .{ .tile = .{
                    .src = inputs[0],
                    .cell = first.?.subregion,
                    .dst = dst,
                } };
            },
            .merge => {
                return .{ .merge = .{ .srcs = try self.arena.dupe(ImageId, inputs), .dst = dst } };
            },
            .composite => |composite| {
                if (inputs.len == 2) return .{ .composite = .{
                    .src = inputs[0],
                    .backdrop = inputs[1],
                    .operator = composite.operator,
                    .dst = dst,
                } };
            },
            .blend => |blend| {
                if (inputs.len == 2) return .{ .blend = .{
                    .src = inputs[0],
                    .backdrop = inputs[1],
                    .mode = blend.mode,
                    .composite = !blend.no_composite,
                    .dst = dst,
                } };
            },
            .morphology => |morphology| {
                if (inputs.len == 1) {
                    // A radius that isn't positive disables the primitive, which passes its input on
                    // (§9.17). This includes a zero in only one of the two radii, which browsers instead
                    // treat as a window of one pixel along that axis.
                    if (!(morphology.radius_x > 0.0 and morphology.radius_y > 0.0)) {
                        return .{ .offset = .{ .src = inputs[0], .dst = dst, .dx = 0, .dy = 0 } };
                    }
                    return .{ .morphology = .{
                        .src = inputs[0],
                        .dst = dst,
                        .operator = morphology.operator,
                        .rx = std.math.lossyCast(u32, @round(morphology.radius_x * @abs(ts.sx))),
                        .ry = std.math.lossyCast(u32, @round(morphology.radius_y * @abs(ts.sy))),
                    } };
                }
            },
            .turbulence => |turbulence| {
                if (inputs.len == 0) {
                    // Negative values are unsupported (§9.21), and an unsupported value invalidates the
                    // whole attribute ("Partial implementations"), which then takes its initial value.
                    const bx = turbulence.base_frequency_x;
                    const by = turbulence.base_frequency_y;
                    const base_frequency: [2]f32 = if (bx >= 0.0 and by >= 0.0)
                        .{ bx / ts.sx, by / ts.sy }
                    else
                        .{ 0.0, 0.0 };
                    return .{ .turbulence = .{
                        .dst = dst,
                        .turbulence = .{
                            .base_frequency = base_frequency,
                            .octaves = if (turbulence.num_octaves < 0) 1 else @intCast(turbulence.num_octaves),
                            .seed = std.math.lossyCast(i64, turbulence.seed),
                            .stitch_tile = if (turbulence.stitch_tiles) subregion else null,
                            .fractal_noise = turbulence.kind == .fractal_noise,
                            .origin = .{ ts.tx, ts.ty },
                        },
                    } };
                }
            },
            .displacement_map => |displacement| {
                if (inputs.len == 2) return .{ .displacement_map = .{
                    .src = inputs[0],
                    .map = inputs[1],
                    .dst = dst,
                    .scale = .{ displacement.scale * ts.sx, displacement.scale * ts.sy },
                    .channels = .{ displacement.x_channel, displacement.y_channel },
                } };
            },
            .color_matrix => |color_matrix| {
                if (inputs.len == 1) return .{ .color_matrix = .{
                    .src = inputs[0],
                    .dst = dst,
                    .matrix = matrix(color_matrix),
                } };
            },
            .component_transfer => |transfer| {
                if (inputs.len == 1) return .{ .component_transfer = .{
                    .src = inputs[0],
                    .dst = dst,
                    .functions = .{
                        try regions(self.arena, transfer.red),
                        try regions(self.arena, transfer.green),
                        try regions(self.arena, transfer.blue),
                        try regions(self.arena, transfer.alpha),
                    },
                } };
            },
            .gaussian_blur => |blur| {
                if (inputs.len == 1) return .{ .gaussian_blur = .{
                    .src = inputs[0],
                    .dst = dst,
                    .std_dev = stdDev(.{ blur.std_dev_x, blur.std_dev_y }, ts),
                } };
            },
            // TODO: `kernelUnitLength`, which is deprecated (§9.10, §9.19).
            .diffuse_lighting => |diffuse| {
                if (inputs.len == 1) return .{ .lighting = .{
                    .src = inputs[0],
                    .dst = dst,
                    .lighting = .{
                        .reflection = .{ .diffuse = .{ .constant = diffuse.diffuse_constant } },
                        .surface_scale = diffuse.surface_scale,
                        .light = light(diffuse.light_source),
                        .color = colorIn(diffuse.lighting_color, space),
                        .scale = .{ ts.sx, ts.sy },
                        .origin = .{ ts.tx, ts.ty },
                    },
                } };
            },
            .specular_lighting => |specular| {
                if (inputs.len == 1) return .{ .lighting = .{
                    .src = inputs[0],
                    .dst = dst,
                    .lighting = .{
                        .reflection = .{ .specular = .{
                            .constant = specular.specular_constant,
                            .exponent = specular.specular_exponent,
                        } },
                        .surface_scale = specular.surface_scale,
                        .light = light(specular.light_source),
                        .color = colorIn(specular.lighting_color, space),
                        .scale = .{ ts.sx, ts.sy },
                        .origin = .{ ts.tx, ts.ty },
                    },
                } };
            },
            .convolve_matrix => |convolution| {
                if (inputs.len == 1) {
                    if (try convolveMatrix(self.arena, convolution, ts)) |conv| return .{ .convolve_matrix = .{
                        .src = inputs[0],
                        .dst = dst,
                        .convolution = conv,
                    } };
                    return .{ .offset = .{ .src = inputs[0], .dst = dst, .dx = 0, .dy = 0 } };
                }
            },
            .drop_shadow => |shadow| {
                if (inputs.len == 1) {
                    const src = inputs[0];
                    const d = self.offsetBy(shadow.dx, shadow.dy);
                    const source_rect = offsetSource(self.rects.items[dst], d[0], d[1]).intersect(self.region);
                    const blurred = try self.image(source_rect);
                    const colored = try self.image(source_rect);
                    const shifted = try self.image(self.rects.items[dst]);
                    const color = shadow.color.withOpacity(shadow.opacity);
                    const rgb = colorIn(color, space);
                    const color_matrix: [20]f32 = .{
                        0.0, 0.0, 0.0, 0.0,     rgb[0],
                        0.0, 0.0, 0.0, 0.0,     rgb[1],
                        0.0, 0.0, 0.0, 0.0,     rgb[2],
                        0.0, 0.0, 0.0, color.a, 0.0,
                    };

                    try self.steps.appendSlice(self.arena, &.{
                        .{ .gaussian_blur = .{
                            .src = src,
                            .dst = blurred,
                            .std_dev = stdDev(.{ shadow.std_dev_x, shadow.std_dev_y }, ts),
                        } },
                        .{ .color_matrix = .{ .src = blurred, .dst = colored, .matrix = color_matrix } },
                        .{ .offset = .{ .src = colored, .dst = shifted, .dx = d[0], .dy = d[1] } },
                    });

                    return .{ .merge = .{ .srcs = try self.arena.dupe(ImageId, &.{ shifted, src }), .dst = dst } };
                }
            },
        }

        // A node with the wrong number of inputs for its primitive is transparent.
        return .{ .flood = .{ .dst = dst, .color = .{ 0, 0, 0, 0 } } };
    }

    fn planInput(self: *Planner, input: types.Input) Allocator.Error!usize {
        const slot = switch (input) {
            .result => |index| return index,
            .source_graphic => self.nodes.len,
            .source_alpha => self.nodes.len + 1,
        };

        if (self.outputs[slot] == null) {
            const dst = try self.image(self.region);

            if (input == .source_alpha) {
                const source = try self.planInput(.source_graphic);
                const src = self.outputs[source].?.image;
                try self.steps.append(self.arena, .{ .alpha = .{ .src = src, .dst = dst } });
            }

            self.outputs[slot] = .{
                .image = dst,
                .space = .srgb,
                .converted = null,
                .subregion = self.region,
            };
        }

        return slot;
    }

    fn convert(self: *Planner, slot: usize, space: ColorSpace) Allocator.Error!ImageId {
        const output = self.outputs[slot].?;

        if (output.space == space) return output.image;

        if (output.converted) |converted| return converted;

        const dst = try self.image(self.rects.items[output.image]);
        try self.steps.append(self.arena, .{ .convert = .{
            .src = output.image,
            .dst = dst,
            .from = output.space,
            .to = space,
        } });
        self.outputs[slot].?.converted = dst;

        return dst;
    }

    fn offsetBy(self: *const Planner, dx: f32, dy: f32) [2]i64 {
        return .{
            std.math.lossyCast(i64, @round(dx * self.transform.sx)),
            std.math.lossyCast(i64, @round(dy * self.transform.sy)),
        };
    }

    fn image(self: *Planner, rect: IntRect) Allocator.Error!ImageId {
        try self.rects.append(self.arena, rect);

        return self.rects.items.len - 1;
    }
};

/// What a node leaves behind for the nodes that read it.
const Output = struct {
    /// The result in `space`.
    image: ImageId,
    space: ColorSpace,
    /// The result in the other color space, if a step needs it.
    converted: ?ImageId,
    /// The subregion, not clipped to the filter region.
    subregion: IntRect,
};

/// The pixels a user-space rect covers under `ts`, rounded outwards.
fn coveredPixels(ts: Transform, rect: types.Rect) IntRect {
    if (!(rect.width > 0.0 and rect.height > 0.0 and @abs(ts.sx) > 0.0 and @abs(ts.sy) > 0.0)) {
        return .{};
    }

    const x0 = rect.x * ts.sx + ts.tx;
    const x1 = (rect.x + rect.width) * ts.sx + ts.tx;
    const y0 = rect.y * ts.sy + ts.ty;
    const y1 = (rect.y + rect.height) * ts.sy + ts.ty;

    return .init(
        std.math.lossyCast(i32, @floor(@min(x0, x1))),
        std.math.lossyCast(i32, @floor(@min(y0, y1))),
        std.math.lossyCast(i32, @ceil(@max(x0, x1))),
        std.math.lossyCast(i32, @ceil(@max(y0, y1))),
    );
}

fn matrix(color_matrix: types.ColorMatrix) [20]f32 {
    return switch (color_matrix) {
        .matrix => |m| m,
        .saturate => |s| .{
            0.213 + 0.787 * s, 0.715 - 0.715 * s, 0.072 - 0.072 * s, 0.0, 0.0,
            0.213 - 0.213 * s, 0.715 + 0.285 * s, 0.072 - 0.072 * s, 0.0, 0.0,
            0.213 - 0.213 * s, 0.715 - 0.715 * s, 0.072 + 0.928 * s, 0.0, 0.0,
            0.0,               0.0,               0.0,               1.0, 0.0,
        },
        .hue_rotate => |degrees| blk: {
            const rads_per_deg: f32 = @as(f32, std.math.pi) / 180.0;
            const radians = degrees * rads_per_deg;
            const sin = @sin(radians);
            const cos = @cos(radians);
            const a = struct {
                fn f(constant: f32, cos_factor: f32, sin_factor: f32, c: f32, s: f32) f32 {
                    return constant + c * cos_factor + s * sin_factor;
                }
            }.f;

            break :blk .{
                a(0.213, 0.787, -0.213, cos, sin),  a(0.715, -0.715, -0.715, cos, sin), a(0.072, -0.072, 0.928, cos, sin),  0.0, 0.0,
                a(0.213, -0.213, 0.143, cos, sin),  a(0.715, 0.285, 0.140, cos, sin),   a(0.072, -0.072, -0.283, cos, sin), 0.0, 0.0,
                a(0.213, -0.213, -0.787, cos, sin), a(0.715, -0.715, 0.715, cos, sin),  a(0.072, 0.928, 0.072, cos, sin),   0.0, 0.0,
                0.0,                                0.0,                                0.0,                                1.0, 0.0,
            };
        },
        .luminance_to_alpha => .{
            0.0,    0.0,    0.0,    0.0, 0.0,
            0.0,    0.0,    0.0,    0.0, 0.0,
            0.0,    0.0,    0.0,    0.0, 0.0,
            0.2126, 0.7152, 0.0722, 0.0, 0.0,
        },
    };
}

// TODO: `edgeMode` other than `none`.
fn stdDev(values: [2]f32, ts: Transform) [2]f32 {
    // A negative value disables the blur like zero does (§9.14), which browsers apply per axis.
    return .{
        @max(values[0], 0.0) * @abs(ts.sx),
        @max(values[1], 0.0) * @abs(ts.sy),
    };
}

fn offsetSource(rect: IntRect, dx: i64, dy: i64) IntRect {
    const back = struct {
        fn f(edge: i32, delta: i64) i32 {
            const moved = std.math.clamp(@as(i64, edge) -| delta, std.math.minInt(i32), std.math.maxInt(i32));
            return @intCast(moved);
        }
    }.f;

    return .init(
        back(rect.x0, dx),
        back(rect.y0, dy),
        back(rect.x1, dx),
        back(rect.y1, dy),
    );
}

fn light(source: types.LightSource) core.Light {
    switch (source) {
        .distant => |d| {
            const azimuth = d.azimuth * (@as(f32, std.math.pi) / 180.0);
            const elevation = d.elevation * (@as(f32, std.math.pi) / 180.0);

            return .{ .distant = .{ .direction = .{
                @cos(azimuth) * @cos(elevation),
                @sin(azimuth) * @cos(elevation),
                @sin(elevation),
            } } };
        },
        .point => |p| return .{ .point = .{ .position = .{ p.x, p.y, p.z } } },
        .spot => |s| {
            const axis: [3]f32 = .{ s.points_at_x - s.x, s.points_at_y - s.y, s.points_at_z - s.z };
            var sum: f32 = 0.0;
            for (axis) |v| sum += v * v;
            const length = @sqrt(sum);

            // A light pointing at itself has no direction and lights nothing.
            const direction: [3]f32 = if (length == 0.0)
                .{ 0.0, 0.0, 0.0 }
            else
                .{ axis[0] / length, axis[1] / length, axis[2] / length };

            const cone_rads_per_deg: f32 = @as(f32, std.math.pi) / 180.0;
            return .{ .spot = .{
                .position = .{ s.x, s.y, s.z },
                .direction = direction,
                .exponent = s.specular_exponent,
                .cone = if (s.limiting_cone_angle) |angle| @cos(angle * cone_rads_per_deg) else null,
            } };
        },
    }
}

fn colorIn(color: types.Color, space: ColorSpace) [3]f32 {
    const channels: [3]f32 = .{ color.r, color.g, color.b };
    var out: [3]f32 = undefined;
    for (channels, &out) |c, *o| {
        const clamped = std.math.clamp(c, 0.0, 1.0);
        o.* = switch (space) {
            .srgb => clamped,
            .linear_rgb => srgbToLinear(clamped),
        };
    }
    return out;
}

fn premultipliedRgba8(color: types.Color) [4]u8 {
    const alpha = std.math.clamp(color.a, 0.0, 1.0);
    const toU8 = struct {
        fn f(value: f32) u8 {
            return std.math.lossyCast(u8, value * 255.0 + 0.5);
        }
    }.f;

    return .{
        toU8(std.math.clamp(color.r, 0.0, 1.0) * alpha),
        toU8(std.math.clamp(color.g, 0.0, 1.0) * alpha),
        toU8(std.math.clamp(color.b, 0.0, 1.0) * alpha),
        toU8(alpha),
    };
}

fn srgbToLinear(c: f32) f32 {
    if (c <= 0.04045) return c / 12.92;
    return std.math.pow(f32, (c + 0.055) / 1.055, 2.4);
}

// TODO: `kernelUnitLength`, which is deprecated (§9.9).
fn convolveMatrix(arena: Allocator, convolution: types.ConvolveMatrix, ts: Transform) Allocator.Error!?core.Convolution {
    // An unsupported value invalidates its attribute ("Partial implementations"), which then
    // takes its initial value.
    const size: [2]u32 = if (convolution.order_x == 0 or convolution.order_y == 0)
        .{ 3, 3 }
    else
        .{ convolution.order_x, convolution.order_y };
    const flipped: [2]bool = .{ ts.sx < 0.0, ts.sy < 0.0 };

    var target: [2]u32 = undefined;
    const targets: [2]?i32 = .{ convolution.target_x, convolution.target_y };
    for (0..2) |axis| {
        const len = size[axis];
        const raw: ?u32 = if (targets[axis]) |t| std.math.cast(u32, t) else null;
        const picked: u32 = if (raw) |t| (if (t < len) t else len / 2) else len / 2;
        target[axis] = if (flipped[axis]) len - 1 - picked else picked;
    }

    // A kernel matrix with the wrong number of entries makes the primitive a pass-through (§9.9).
    const len: u64 = @as(u64, size[0]) * @as(u64, size[1]);
    if (@as(u64, convolution.kernel.len) != len) return null;

    // `f64` keeps the sum of large weights finite.
    var sum: f64 = 0.0;
    for (convolution.kernel) |weight| sum += @as(f64, weight);
    const divisor: f64 = if (convolution.divisor) |d|
        (if (d != 0.0 and std.math.isFinite(d)) @as(f64, d) else if (sum == 0.0) 1.0 else sum)
    else if (sum == 0.0) 1.0 else sum;

    // The kernel is rotated by 180° relative to the pixels it covers (§9.9), which a flip of the
    // pixels undoes along its axis.
    const width: usize = size[0];
    const height: usize = size[1];
    const weights = try arena.alloc(f32, width * height);
    for (0..height) |r| {
        const row = if (flipped[1]) r else height - 1 - r;
        for (0..width) |c| {
            const column = if (flipped[0]) c else width - 1 - c;
            weights[r * width + c] = @floatCast(@as(f64, convolution.kernel[row * width + column]) / divisor);
        }
    }

    return .{
        .size = size,
        .weights = weights,
        .target = target,
        .bias = convolution.bias,
        .edge_mode = convolution.edge_mode,
        .preserve_alpha = convolution.preserve_alpha,
    };
}

fn regions(arena: Allocator, function: types.TransferFunction) Allocator.Error![]const [2]f32 {
    switch (function) {
        .identity => return arena.dupe([2]f32, &.{.{ 0.0, 1.0 }}),
        .table => |values| {
            if (values.len == 0) return arena.dupe([2]f32, &.{.{ 0.0, 1.0 }});
            if (values.len == 1) return arena.dupe([2]f32, &.{.{ values[0], values[0] }});
            const out = try arena.alloc([2]f32, values.len - 1);
            for (out, 0..) |*pair, i| pair.* = .{ values[i], values[i + 1] };
            return out;
        },
        .discrete => |values| {
            if (values.len == 0) return arena.dupe([2]f32, &.{.{ 0.0, 1.0 }});
            const out = try arena.alloc([2]f32, values.len);
            for (values, out) |value, *pair| pair.* = .{ value, value };
            return out;
        },
        .linear => |l| return arena.dupe([2]f32, &.{.{ l.intercept, l.slope + l.intercept }}),
        .gamma => |g| {
            const out = try arena.alloc([2]f32, 255);
            const gamma = struct {
                fn f(i: u8, amplitude: f32, exponent: f32, offset: f32) f32 {
                    return amplitude * std.math.pow(f32, @as(f32, @floatFromInt(i)) / 255.0, exponent) + offset;
                }
            }.f;
            for (out, 0..) |*pair, i| {
                const from: u8 = @intCast(i);
                pair.* = .{
                    gamma(from, g.amplitude, g.exponent, g.offset),
                    gamma(from + 1, g.amplitude, g.exponent, g.offset),
                };
            }
            return out;
        },
    }
}

test "inputs are connected to the nodes they name" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var builder: types.FilterBuilder = .init(.init(0, 0, 100, 100));
    const shifted = try builder.push(arena, try srgbNode(arena, .{ .offset = .{ .dx = 1, .dy = 1 } }, &.{.source_graphic}));
    const flooded = try builder.push(arena, try srgbNode(arena, .{ .flood = .{} }, &.{}));
    const composited = try builder.push(arena, try srgbNode(arena, .{ .composite = .{} }, &.{ shifted, flooded }));
    _ = try builder.push(arena, try srgbNode(arena, .{ .merge = .{} }, &.{ .source_alpha, .source_alpha, composited }));
    const filter = try builder.finish(arena, "");

    const planned = try plan(arena, &filter, .{ .sx = 1, .sy = 1, .tx = 0, .ty = 0 }, .init(0, 0, 100, 100));
    var has_alpha = false;
    for (planned.steps) |*step| {
        if (std.meta.activeTag(step.*) == .merge) {
            try std.testing.expectEqual(planned.output, step.writes());
        }
        if (std.meta.activeTag(step.*) == .alpha) has_alpha = true;
    }
    try std.testing.expect(has_alpha);
}

test "a filter without primitives is transparent" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const filter: types.Filter = .{ .region = .init(0, 0, 100, 100), .nodes = &.{} };
    const planned = try plan(arena, &filter, .{ .sx = 1, .sy = 1, .tx = 0, .ty = 0 }, .init(0, 0, 100, 100));
    try std.testing.expectEqual(@as(usize, 1), planned.steps.len);
    try std.testing.expect(planned.rects[planned.output].isEmpty());
}

fn srgbNode(arena: Allocator, primitive: types.Primitive, inputs: []const types.Input) Allocator.Error!types.Node {
    var node: types.Node = try .new(arena, primitive, inputs);
    node.color_interpolation = .srgb;
    return node;
}
