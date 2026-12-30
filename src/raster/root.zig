//! The public API of the rasterizer, a port of tiny-skia's `lib.rs`: pixmaps,
//! masks, paints and shaders, and the path types from `../path/root.zig`.

const tsp = @import("../path/root.zig");

// Everything of the path crate, under the same names.
pub const scalar = tsp.scalar;
pub const path_geometry = tsp.path_geometry;
pub const path_builder = tsp.path_builder;
pub const SCALAR_MAX = tsp.SCALAR_MAX;
pub const SCALAR_NEARLY_ZERO = tsp.SCALAR_NEARLY_ZERO;
pub const SCALAR_ROOT_2_OVER_2 = tsp.SCALAR_ROOT_2_OVER_2;
pub const FLOAT_PI = tsp.FLOAT_PI;
pub const Rect = tsp.Rect;
pub const NonZeroRect = tsp.NonZeroRect;
pub const IntRect = tsp.IntRect;
pub const Size = tsp.Size;
pub const IntSize = tsp.IntSize;
pub const Transform = tsp.Transform;
pub const Path = tsp.Path;
pub const PathVerb = tsp.PathVerb;
pub const PathSegment = tsp.PathSegment;
pub const PathSegmentsIter = tsp.PathSegmentsIter;
pub const PathBuilder = tsp.PathBuilder;
pub const PathDirection = tsp.PathDirection;
pub const Stroke = tsp.Stroke;
pub const LineCap = tsp.LineCap;
pub const LineJoin = tsp.LineJoin;
pub const PathStroker = tsp.PathStroker;
pub const StrokeDash = tsp.StrokeDash;
pub const dashPath = tsp.dashPath;
pub const Point = tsp.Point;

// The rasterizer's own types.
pub const pixmap = @import("pixmap.zig");
pub const Pixmap = pixmap.Pixmap;
pub const PixmapRef = pixmap.PixmapRef;
pub const PixmapMut = pixmap.PixmapMut;
pub const SubPixmapMut = pixmap.SubPixmapMut;

pub const mask = @import("mask.zig");
pub const Mask = mask.Mask;
pub const MaskType = mask.MaskType;

pub const color = @import("color.zig");
pub const Color = color.Color;
pub const ColorU8 = color.ColorU8;
pub const PremultipliedColor = color.PremultipliedColor;
pub const PremultipliedColorU8 = color.PremultipliedColorU8;
pub const ColorSpace = color.ColorSpace;

pub const blend_mode = @import("blend_mode.zig");
pub const BlendMode = blend_mode.BlendMode;

pub const painter = @import("painter.zig");
pub const Paint = painter.Paint;
pub const FillRule = painter.FillRule;

pub const shaders = @import("shaders/root.zig");
pub const Shader = shaders.Shader;
pub const SpreadMode = shaders.SpreadMode;
pub const GradientStop = shaders.GradientStop;
pub const LinearGradient = shaders.LinearGradient;
pub const RadialGradient = shaders.RadialGradient;
pub const SweepGradient = shaders.SweepGradient;
pub const Pattern = shaders.Pattern;
pub const FilterQuality = shaders.FilterQuality;
pub const PixmapPaint = shaders.PixmapPaint;
