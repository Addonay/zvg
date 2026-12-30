//! Port of filtra_types (filter.rs, color.rs, filter_function.rs and
//! primitive/*.rs) and of usvg/src/tree/filter.rs. The vocabulary of a filter
//! graph: primitives, their inputs and their subregions.
//!
//! `feImage` content is a `*tree.Group`; the generic `I` of filtra_types is
//! that type here. `as_ref`, `try_map_images` and serde are left out: nothing
//! in zvg uses them.
const std = @import("std");
const Allocator = std.mem.Allocator;
const pathlib = @import("../path/root.zig");
const tree = @import("../tree.zig");

pub const NonZeroRect = pathlib.NonZeroRect;

/// A color in gamma-encoded sRGB with unpremultiplied alpha.
pub const Color = struct {
    r: f32,
    g: f32,
    b: f32,
    a: f32,

    /// Opaque black.
    pub const black: Color = .init(0.0, 0.0, 0.0, 1.0);
    /// Opaque white.
    pub const white: Color = .init(1.0, 1.0, 1.0, 1.0);
    /// Fully transparent black.
    pub const transparent: Color = .init(0.0, 0.0, 0.0, 0.0);

    /// Creates a color from its components.
    pub fn init(r: f32, g: f32, b: f32, a: f32) Color {
        return .{ .r = r, .g = g, .b = b, .a = a };
    }

    /// The color with its alpha multiplied by `opacity`.
    pub fn withOpacity(self: Color, opacity: f32) Color {
        var out = self;
        out.a = std.math.clamp(self.a, 0.0, 1.0) * std.math.clamp(opacity, 0.0, 1.0);
        return out;
    }
};

/// The color space a filter primitive operates in (`color-interpolation-filters`).
pub const ColorInterpolation = enum {
    /// Lets the implementation choose.
    auto,
    /// Gamma-encoded sRGB.
    srgb,
    /// Linear-light sRGB.
    linear_rgb,

    pub const default: ColorInterpolation = .linear_rgb;

    /// The value of the `color-interpolation-filters` property.
    pub fn keyword(self: ColorInterpolation) []const u8 {
        return switch (self) {
            .auto => "auto",
            .srgb => "sRGB",
            .linear_rgb => "linearRGB",
        };
    }
};

/// A `filter` element: its region and its primitives.
pub const Filter = struct {
    /// Element's ID, taken from the SVG. Only used while writing SVG.
    id: []const u8 = "",
    /// The filter region in user space.
    region: Rect,
    /// The nodes in document order.
    nodes: []const Node = &.{},

    /// Filter region as a non-zero rect.
    pub fn rect(self: *const Filter) NonZeroRect {
        const region = self.region;
        // The parser only makes regions from a NonZeroRect.
        return NonZeroRect.fromXywh(region.x, region.y, region.width, region.height).?;
    }

    /// The filter primitive subregion of each node, with missing attributes filled in (§9.4).
    pub fn subregions(self: *const Filter, arena: Allocator) Allocator.Error![]Rect {
        const out = try arena.alloc(Rect, self.nodes.len);
        for (self.nodes, 0..) |node, i| {
            // Missing attributes default to the union of the input subregions, or to the filter
            // region for nodes without inputs, with a standard input, and for `feTile`.
            var uses_region = node.primitive == .tile;
            for (node.inputs) |input| {
                if (input == .source_graphic or input == .source_alpha) uses_region = true;
            }

            var default: ?Rect = null;
            if (!uses_region) {
                for (node.inputs) |input| {
                    switch (input) {
                        .result => |index| {
                            const sub = out[index];
                            default = if (default) |d| d.@"union"(sub) else sub;
                        },
                        else => {},
                    }
                }
            }
            const fallback = default orelse self.region;

            out[i] = node.subregion.resolve(fallback);
        }
        return out;
    }

    /// The filter equivalent to a list of filter functions applied to content within `bounds`.
    pub fn fromFunctions(arena: Allocator, functions: []const FilterFunction, bounds: Rect) Allocator.Error!Filter {
        var builder: FilterBuilder = .init(bounds);
        var input: Input = .source_graphic;
        for (functions) |function| {
            builder.region = function.extend(builder.region);
            var node: Node = try .new(arena, try function.toPrimitive(arena), &.{input});
            node.color_interpolation = .srgb;
            input = try builder.push(arena, node);
        }
        return builder.finish(arena, "");
    }
};

/// Builds a `Filter`: `push` keeps every reference pointing at an earlier node.
pub const FilterBuilder = struct {
    /// The filter region in user space.
    region: Rect,
    nodes: std.ArrayList(Node) = .empty,

    /// Creates a builder with the given region and no primitives.
    pub fn init(region: Rect) FilterBuilder {
        return .{ .region = region };
    }

    /// Appends a node and returns the input that refers to its result.
    pub fn push(self: *FilterBuilder, arena: Allocator, node: Node) Allocator.Error!Input {
        const count = self.nodes.items.len;
        const owned = node;
        for (owned.inputs) |*input| {
            // A reference to a node that doesn't exist yet acts like a missing `in` (§9.2).
            if (input.* == .result and input.result >= count) {
                input.* = if (count == 0) .source_graphic else .{ .result = count - 1 };
            }
        }
        try self.nodes.append(arena, owned);
        return .{ .result = count };
    }

    /// Turns the builder into a filter with the given ID.
    pub fn finish(self: *FilterBuilder, arena: Allocator, id: []const u8) Allocator.Error!Filter {
        return .{
            .id = id,
            .region = self.region,
            .nodes = try self.nodes.toOwnedSlice(arena),
        };
    }
};

/// A filter primitive with its inputs and common attributes.
pub const Node = struct {
    /// The primitive.
    primitive: Primitive,
    /// The inputs in the order the primitive takes them (`in`, `in2` or the merge nodes).
    inputs: []Input,
    /// The filter primitive subregion.
    subregion: Subregion = .{},
    /// The `color-interpolation-filters` property.
    color_interpolation: ColorInterpolation = .default,

    /// Creates a node without subregion attributes and with the initial color interpolation.
    pub fn new(arena: Allocator, primitive: Primitive, inputs: []const Input) Allocator.Error!Node {
        return .{
            .primitive = primitive,
            .inputs = try arena.dupe(Input, inputs),
        };
    }
};

/// An input of a filter primitive.
pub const Input = union(enum) {
    /// The filtered element.
    source_graphic,
    /// The alpha channel of the filtered element, with black color.
    source_alpha,
    /// The result of an earlier node of the same filter, by index.
    result: usize,
};

/// The `x`, `y`, `width` and `height` attributes of a filter primitive in user space.
pub const Subregion = struct {
    x: ?f32 = null,
    y: ?f32 = null,
    width: ?f32 = null,
    height: ?f32 = null,

    fn resolve(self: Subregion, default: Rect) Rect {
        return .init(
            self.x orelse default.x,
            self.y orelse default.y,
            self.width orelse default.width,
            self.height orelse default.height,
        );
    }

    /// A subregion with every attribute set to `rect`.
    pub fn fromRect(rect: Rect) Subregion {
        return .{ .x = rect.x, .y = rect.y, .width = rect.width, .height = rect.height };
    }
};

/// A rectangle in user space.
pub const Rect = struct {
    /// The left edge.
    x: f32,
    /// The top edge.
    y: f32,
    /// The width.
    width: f32,
    /// The height.
    height: f32,

    /// Creates a rectangle from its position and size.
    pub fn init(x: f32, y: f32, width: f32, height: f32) Rect {
        return .{ .x = x, .y = y, .width = width, .height = height };
    }

    /// Creates a rectangle from its left, top, right and bottom edges.
    pub fn fromLtrb(left: f32, top: f32, right: f32, bottom: f32) Rect {
        return .init(left, top, right - left, bottom - top);
    }

    pub fn outset(self: Rect, amount: f32) Rect {
        return .init(
            self.x - amount,
            self.y - amount,
            self.width + 2.0 * amount,
            self.height + 2.0 * amount,
        );
    }

    pub fn @"union"(self: Rect, other: Rect) Rect {
        const x0 = @min(self.x, other.x);
        const y0 = @min(self.y, other.y);
        const x1 = @max(self.x + self.width, other.x + other.width);
        const y1 = @max(self.y + self.height, other.y + other.height);
        return fromLtrb(x0, y0, x1, y1);
    }
};

/// A filter primitive.
pub const Primitive = union(enum) {
    blend: Blend,
    color_matrix: ColorMatrix,
    component_transfer: ComponentTransfer,
    composite: Composite,
    convolve_matrix: ConvolveMatrix,
    diffuse_lighting: DiffuseLighting,
    displacement_map: DisplacementMap,
    drop_shadow: DropShadow,
    flood: Flood,
    gaussian_blur: GaussianBlur,
    /// Content of an `feImage`.
    image: *tree.Group,
    merge: Merge,
    morphology: Morphology,
    offset: Offset,
    specular_lighting: SpecularLighting,
    tile: Tile,
    turbulence: Turbulence,
};

pub const Blend = struct {
    mode: BlendMode = .normal,
    no_composite: bool = false,
};

pub const BlendMode = enum {
    normal,
    multiply,
    screen,
    overlay,
    darken,
    lighten,
    color_dodge,
    color_burn,
    hard_light,
    soft_light,
    difference,
    exclusion,
    hue,
    saturation,
    color,
    luminosity,

    pub fn keyword(self: BlendMode) []const u8 {
        return switch (self) {
            .normal => "normal",
            .multiply => "multiply",
            .screen => "screen",
            .overlay => "overlay",
            .darken => "darken",
            .lighten => "lighten",
            .color_dodge => "color-dodge",
            .color_burn => "color-burn",
            .hard_light => "hard-light",
            .soft_light => "soft-light",
            .difference => "difference",
            .exclusion => "exclusion",
            .hue => "hue",
            .saturation => "saturation",
            .color => "color",
            .luminosity => "luminosity",
        };
    }
};

pub const ColorMatrix = union(enum) {
    matrix: [20]f32,
    saturate: f32,
    hue_rotate: f32,
    luminance_to_alpha,

    pub const identity: [20]f32 = .{
        1.0, 0.0, 0.0, 0.0, 0.0,
        0.0, 1.0, 0.0, 0.0, 0.0,
        0.0, 0.0, 1.0, 0.0, 0.0,
        0.0, 0.0, 0.0, 1.0, 0.0,
    };

    pub const default: ColorMatrix = .{ .matrix = identity };

    pub fn keyword(self: ColorMatrix) []const u8 {
        return switch (self) {
            .matrix => "matrix",
            .saturate => "saturate",
            .hue_rotate => "hueRotate",
            .luminance_to_alpha => "luminanceToAlpha",
        };
    }
};

pub const ComponentTransfer = struct {
    red: TransferFunction = .identity,
    green: TransferFunction = .identity,
    blue: TransferFunction = .identity,
    alpha: TransferFunction = .identity,
};

pub const TransferFunction = union(enum) {
    identity,
    table: []const f32,
    discrete: []const f32,
    linear: struct { slope: f32, intercept: f32 },
    gamma: struct { amplitude: f32, exponent: f32, offset: f32 },

    pub fn keyword(self: TransferFunction) []const u8 {
        return switch (self) {
            .identity => "identity",
            .table => "table",
            .discrete => "discrete",
            .linear => "linear",
            .gamma => "gamma",
        };
    }
};

pub const Composite = struct {
    operator: CompositeOperator = .over,
};

pub const CompositeOperator = union(enum) {
    over,
    in,
    out,
    atop,
    xor,
    lighter,
    arithmetic: struct { k1: f32, k2: f32, k3: f32, k4: f32 },

    pub fn keyword(self: CompositeOperator) []const u8 {
        return switch (self) {
            .over => "over",
            .in => "in",
            .out => "out",
            .atop => "atop",
            .xor => "xor",
            .lighter => "lighter",
            .arithmetic => "arithmetic",
        };
    }
};

pub const ConvolveMatrix = struct {
    order_x: u32 = 3,
    order_y: u32 = 3,
    kernel: []const f32 = &.{},
    divisor: ?f32 = null,
    bias: f32 = 0.0,
    target_x: ?i32 = null,
    target_y: ?i32 = null,
    edge_mode: EdgeMode = .duplicate,
    kernel_unit_length: ?struct { f32, f32 } = null,
    preserve_alpha: bool = false,
};

pub const DiffuseLighting = struct {
    surface_scale: f32 = 1.0,
    diffuse_constant: f32 = 1.0,
    kernel_unit_length: ?struct { f32, f32 } = null,
    lighting_color: Color = .white,
    light_source: LightSource,

    pub fn init(light_source: LightSource) DiffuseLighting {
        return .{ .light_source = light_source };
    }
};

pub const SpecularLighting = struct {
    surface_scale: f32 = 1.0,
    specular_constant: f32 = 1.0,
    specular_exponent: f32 = 1.0,
    kernel_unit_length: ?struct { f32, f32 } = null,
    lighting_color: Color = .white,
    light_source: LightSource,

    pub fn init(light_source: LightSource) SpecularLighting {
        return .{ .light_source = light_source };
    }
};

pub const LightSource = union(enum) {
    distant: DistantLight,
    point: PointLight,
    spot: SpotLight,
};

pub const DistantLight = struct {
    azimuth: f32 = 0,
    elevation: f32 = 0,
};

pub const PointLight = struct {
    x: f32 = 0,
    y: f32 = 0,
    z: f32 = 0,
};

pub const SpotLight = struct {
    x: f32 = 0.0,
    y: f32 = 0.0,
    z: f32 = 0.0,
    points_at_x: f32 = 0.0,
    points_at_y: f32 = 0.0,
    points_at_z: f32 = 0.0,
    specular_exponent: f32 = 1.0,
    limiting_cone_angle: ?f32 = null,
};

pub const DisplacementMap = struct {
    scale: f32 = 0,
    x_channel: ColorChannel = .a,
    y_channel: ColorChannel = .a,
};

pub const ColorChannel = enum {
    r,
    g,
    b,
    a,

    pub fn keyword(self: ColorChannel) []const u8 {
        return switch (self) {
            .r => "R",
            .g => "G",
            .b => "B",
            .a => "A",
        };
    }
};

pub const DropShadow = struct {
    dx: f32 = 2.0,
    dy: f32 = 2.0,
    std_dev_x: f32 = 2.0,
    std_dev_y: f32 = 2.0,
    color: Color = .black,
    opacity: f32 = 1.0,
};

pub const EdgeMode = enum {
    duplicate,
    wrap,
    mirror,
    none,

    pub fn keyword(self: EdgeMode) []const u8 {
        return switch (self) {
            .duplicate => "duplicate",
            .wrap => "wrap",
            .mirror => "mirror",
            .none => "none",
        };
    }
};

pub const Flood = struct {
    color: Color = .black,
    opacity: f32 = 1.0,
};

pub const GaussianBlur = struct {
    std_dev_x: f32 = 0.0,
    std_dev_y: f32 = 0.0,
    edge_mode: EdgeMode = .none,
};

pub const Merge = struct {};

pub const Morphology = struct {
    operator: MorphologyOperator = .erode,
    radius_x: f32 = 0,
    radius_y: f32 = 0,
};

pub const MorphologyOperator = enum {
    erode,
    dilate,

    pub fn keyword(self: MorphologyOperator) []const u8 {
        return switch (self) {
            .erode => "erode",
            .dilate => "dilate",
        };
    }
};

pub const Offset = struct {
    dx: f32 = 0,
    dy: f32 = 0,
};

pub const Tile = struct {};

pub const Turbulence = struct {
    base_frequency_x: f32 = 0.0,
    base_frequency_y: f32 = 0.0,
    num_octaves: i32 = 1,
    seed: f32 = 0.0,
    stitch_tiles: bool = false,
    kind: TurbulenceType = .turbulence,
};

pub const TurbulenceType = enum {
    fractal_noise,
    turbulence,

    pub fn keyword(self: TurbulenceType) []const u8 {
        return switch (self) {
            .fractal_noise => "fractalNoise",
            .turbulence => "turbulence",
        };
    }
};

/// A CSS filter function, with percentages converted so that 100% is 1.
pub const FilterFunction = union(enum) {
    /// `blur()` with the standard deviation.
    blur: f32,
    /// `brightness()` with the amount.
    brightness: f32,
    /// `contrast()` with the amount.
    contrast: f32,
    /// `drop-shadow()`.
    drop_shadow: struct {
        dx: f32,
        dy: f32,
        std_dev: f32,
        color: Color,
    },
    /// `grayscale()` with the amount, clamped to 1.
    grayscale: f32,
    /// `hue-rotate()` with the angle in degrees.
    hue_rotate: f32,
    /// `invert()` with the amount, clamped to 1.
    invert: f32,
    /// `opacity()` with the amount, clamped to 1.
    opacity: f32,
    /// `saturate()` with the amount.
    saturate: f32,
    /// `sepia()` with the amount, clamped to 1.
    sepia: f32,

    pub fn toPrimitive(self: FilterFunction, arena: Allocator) Allocator.Error!Primitive {
        return switch (self) {
            // The edge mode computes to `none` for the `filter` property (§13.1.9).
            .blur => |std_dev| .{ .gaussian_blur = .{
                .std_dev_x = std_dev,
                .std_dev_y = std_dev,
                .edge_mode = .none,
            } },
            .brightness => |amount| rgbTransfer(.{ .linear = .{ .slope = amount, .intercept = 0.0 } }),
            .contrast => |amount| rgbTransfer(.{ .linear = .{
                .slope = amount,
                .intercept = -(0.5 * amount) + 0.5,
            } }),
            .drop_shadow => |s| .{ .drop_shadow = .{
                .dx = s.dx,
                .dy = s.dy,
                .std_dev_x = s.std_dev,
                .std_dev_y = s.std_dev,
                .color = s.color,
                .opacity = 1.0,
            } },
            .grayscale => |amount| blk: {
                const a = 1.0 - @min(amount, 1.0);
                break :blk .{ .color_matrix = .{ .matrix = .{
                    0.2126 + 0.7874 * a, 0.7152 - 0.7152 * a, 0.0722 - 0.0722 * a, 0.0, 0.0,
                    0.2126 - 0.2126 * a, 0.7152 + 0.2848 * a, 0.0722 - 0.0722 * a, 0.0, 0.0,
                    0.2126 - 0.2126 * a, 0.7152 - 0.7152 * a, 0.0722 + 0.9278 * a, 0.0, 0.0,
                    0.0,                 0.0,                 0.0,                 1.0, 0.0,
                } } };
            },
            .hue_rotate => |angle| .{ .color_matrix = .{ .hue_rotate = angle } },
            .invert => |raw| blk: {
                const amount = @min(raw, 1.0);
                break :blk rgbTransfer(.{ .table = try arena.dupe(f32, &.{ amount, 1.0 - amount }) });
            },
            .opacity => |amount| .{ .component_transfer = .{
                .alpha = .{ .table = try arena.dupe(f32, &.{ 0.0, @min(amount, 1.0) }) },
            } },
            .saturate => |amount| .{ .color_matrix = .{ .saturate = amount } },
            .sepia => |raw| blk: {
                const a = 1.0 - @min(raw, 1.0);
                break :blk .{ .color_matrix = .{ .matrix = .{
                    0.393 + 0.607 * a, 0.769 - 0.769 * a, 0.189 - 0.189 * a, 0.0, 0.0,
                    0.349 - 0.349 * a, 0.686 + 0.314 * a, 0.168 - 0.168 * a, 0.0, 0.0,
                    0.272 - 0.272 * a, 0.534 - 0.534 * a, 0.131 + 0.869 * a, 0.0, 0.0,
                    0.0,               0.0,               0.0,               1.0, 0.0,
                } } };
            },
        };
    }

    /// `region` grown by what the function draws beyond it.
    pub fn extend(self: FilterFunction, region: Rect) Rect {
        return switch (self) {
            // A blur visibly extends the content by about 3 standard deviations on each side.
            .blur => |std_dev| region.outset(3.0 * @max(std_dev, 0.0)),
            .drop_shadow => |s| blk: {
                var shadow = region.outset(3.0 * @max(s.std_dev, 0.0));
                shadow.x += s.dx;
                shadow.y += s.dy;
                break :blk region.@"union"(shadow);
            },
            .brightness, .contrast, .invert, .opacity => region,
            .grayscale, .hue_rotate, .saturate, .sepia => region,
        };
    }
};

fn rgbTransfer(function: TransferFunction) Primitive {
    return .{ .component_transfer = .{
        .red = function,
        .green = function,
        .blue = function,
        .alpha = .identity,
    } };
}

test "push keeps forward references pointing at an earlier node" {
    const arena_state = std.heap.page_allocator;
    var arena: std.heap.ArenaAllocator = .init(arena_state);
    defer arena.deinit();
    const a = arena.allocator();

    var builder: FilterBuilder = .init(.init(0, 0, 100, 100));
    _ = try builder.push(a, try .new(a, .{ .offset = .{ .dx = 5, .dy = 5 } }, &.{.{ .result = 2 }}));
    try std.testing.expectEqual(Input.source_graphic, builder.nodes.items[0].inputs[0]);
    const second = try builder.push(a, try .new(a, .{ .merge = .{} }, &.{ .{ .result = 0 }, .source_graphic }));
    try std.testing.expectEqual(Input{ .result = 1 }, second);
    try std.testing.expectEqual(Input{ .result = 0 }, builder.nodes.items[1].inputs[0]);
}
