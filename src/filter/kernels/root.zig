//! Port of filtra_kernels/src/lib.rs: filter effect kernels on premultiplied RGBA8 pixmaps.
//!
//! This is the SIMD-accelerated CPU kernels for each filter primitive defined in Filter Effects
//! Module Level 1. Kernels work in a single coordinate space, in which every input is placed with
//! `Source.init` and the output with `Target.init`. A kernel writes every pixel of its target;
//! pixels outside of an input are transparent black.
//!
//! The Rust Cargo features are not here: every kernel is always built.

const core = @import("../core.zig");
const pixmap = @import("pixmap.zig");

pub const types = @import("../types.zig");

pub const Source = pixmap.Source;
pub const Target = pixmap.Target;

pub const alpha = @import("alpha.zig").alpha;
pub const blend = @import("blend.zig").blend;
pub const gaussianBlur = @import("blur.zig").gaussianBlur;
pub const colorMatrix = @import("color_matrix.zig").colorMatrix;
pub const convert = @import("color_space.zig").convert;
pub const componentTransfer = @import("component_transfer.zig").componentTransfer;
pub const composite = @import("composite.zig").composite;
pub const convolveMatrix = @import("convolve_matrix.zig").convolveMatrix;
pub const displacementMap = @import("displacement_map.zig").displacementMap;
pub const flood = @import("flood.zig").flood;
pub const lighting = @import("lighting.zig").lighting;
pub const merge = @import("merge.zig").merge;
pub const morphology = @import("morphology.zig").morphology;
pub const offset = @import("offset.zig").offset;
pub const tile = @import("tile.zig").tile;
pub const turbulence = @import("turbulence.zig").turbulence;

pub const ColorSpace = core.ColorSpace;
pub const IntRect = core.IntRect;
pub const Convolution = core.Convolution;
pub const Turbulence = core.Turbulence;
pub const Light = core.Light;
pub const Lighting = core.Lighting;
pub const Reflection = core.Reflection;
