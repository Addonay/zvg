//! Port of tiny-skia/src/blend_mode.rs: the Porter-Duff and separable and
//! non-separable blend modes, and their pipeline stages.

const pipeline = @import("pipeline/root.zig");

/// A blending mode.
pub const BlendMode = enum {
    clear,
    source,
    destination,
    source_over,
    destination_over,
    source_in,
    destination_in,
    source_out,
    destination_out,
    source_atop,
    destination_atop,
    xor,
    plus,
    modulate,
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
    multiply,
    hue,
    saturation,
    color,
    luminosity,

    /// The default is `source_over`.
    pub const default: BlendMode = .source_over;

    pub fn shouldPreScaleCoverage(self: BlendMode) bool {
        // The most important things we do here are:
        //   1) never pre-scale with rgb coverage if the blend mode involves a source-alpha term;
        //   2) always pre-scale Plus.
        //
        // When we pre-scale with rgb coverage, we scale each of source r,g,b, with a distinct value,
        // and source alpha with one of those three values. This process destructively updates the
        // source-alpha term, so we can't evaluate blend modes that need its original value.
        //
        // Plus always requires pre-scaling as a specific quirk of its implementation in
        // RasterPipeline. This lets us put the clamp inside the blend mode itself rather
        // than as a separate stage that'd come after the lerp.
        //
        // This function is a finer-grained breakdown of SkBlendMode_SupportsCoverageAsAlpha().
        return switch (self) {
            .destination, // d              --> no sa term, ok!
            .destination_over, // d + s*inv(da)  --> no sa term, ok!
            .plus, // clamp(s+d)     --> no sa term, ok!
            .destination_out, // d * inv(sa)
            .source_atop, // s*da + d*inv(sa)
            .source_over, // s + d*inv(sa)
            .xor, // s*inv(da) + d*inv(sa)
            => true,
            else => false,
        };
    }

    pub fn toStage(self: BlendMode) ?pipeline.Stage {
        return switch (self) {
            .clear => .clear,
            .source => null, // This stage is a no-op.
            .destination => .move_destination_to_source,
            .source_over => .source_over,
            .destination_over => .destination_over,
            .source_in => .source_in,
            .destination_in => .destination_in,
            .source_out => .source_out,
            .destination_out => .destination_out,
            .source_atop => .source_atop,
            .destination_atop => .destination_atop,
            .xor => .xor,
            .plus => .plus,
            .modulate => .modulate,
            .screen => .screen,
            .overlay => .overlay,
            .darken => .darken,
            .lighten => .lighten,
            .color_dodge => .color_dodge,
            .color_burn => .color_burn,
            .hard_light => .hard_light,
            .soft_light => .soft_light,
            .difference => .difference,
            .exclusion => .exclusion,
            .multiply => .multiply,
            .hue => .hue,
            .saturation => .saturation,
            .color => .color,
            .luminosity => .luminosity,
        };
    }
};
