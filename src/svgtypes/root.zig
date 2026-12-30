//! Port of resvg/crates/svgtypes/src/lib.rs: parsers for SVG types.
//!
//! Supported types: `<color>`, `<number>`, `<length>`, `<angle>`, `<viewBox>`,
//! `<path>`, `<transform>`, `transform-origin`, `<list-of-numbers>`,
//! `<list-of-lengths>`, `<list-of-points>`, `<filter-value-list>`, `<paint>`,
//! `<preserveAspectRatio>`, `<IRI>`, `<FuncIRI>`, `paint-order`,
//! `font-feature-settings`, `font-variant-numeric`, `font-family`, `font`.
//!
//! Parsers work on `[]const u8` and report one `Error` set. Iterators return
//! `Error!?T`: after an error the next call returns null.

pub const Error = @import("error.zig").Error;
pub const Stream = @import("stream.zig").Stream;

pub const Angle = @import("angle.zig").Angle;
pub const AngleUnit = @import("angle.zig").AngleUnit;

pub const AspectRatio = @import("aspect_ratio.zig").AspectRatio;
pub const Align = @import("aspect_ratio.zig").Align;

pub const Color = @import("color.zig").Color;
pub const tryParseColor = @import("color.zig").tryParseColor;

pub const DirectionalPosition = @import("directional_position.zig").DirectionalPosition;

pub const FilterValue = @import("filter_functions.zig").FilterValue;
pub const FilterValueListParser = @import("filter_functions.zig").FilterValueListParser;

pub const FontFamily = @import("font.zig").FontFamily;
pub const FontFeature = @import("font.zig").FontFeature;
pub const FontShorthand = @import("font.zig").FontShorthand;
pub const parseFontFamilies = @import("font.zig").parseFontFamilies;
pub const parseFontFeatureSettings = @import("font.zig").parseFontFeatureSettings;
pub const parseFontVariantNumeric = @import("font.zig").parseFontVariantNumeric;

pub const FuncIRI = @import("funciri.zig").FuncIRI;
pub const IRI = @import("funciri.zig").IRI;

pub const Length = @import("length.zig").Length;
pub const LengthUnit = @import("length.zig").LengthUnit;
pub const LengthListParser = @import("length.zig").LengthListParser;

pub const Number = @import("number.zig").Number;
pub const NumberListParser = @import("number.zig").NumberListParser;
pub const parseNumberOrPercent = @import("number.zig").parseNumberOrPercent;

pub const Paint = @import("paint.zig").Paint;
pub const PaintFallback = @import("paint.zig").PaintFallback;

pub const PaintOrder = @import("paint_order.zig").PaintOrder;
pub const PaintOrderKind = @import("paint_order.zig").PaintOrderKind;

pub const PathParser = @import("path.zig").PathParser;
pub const PathSegment = @import("path.zig").PathSegment;
pub const SimplifyingPathParser = @import("path.zig").SimplifyingPathParser;
pub const SimplePathSegment = @import("path.zig").SimplePathSegment;

pub const PointsParser = @import("points.zig").PointsParser;

pub const Transform = @import("transform.zig").Transform;
pub const TransformListParser = @import("transform.zig").TransformListParser;
pub const TransformListToken = @import("transform.zig").TransformListToken;

pub const TransformOrigin = @import("transform_origin.zig").TransformOrigin;

pub const percentDecode = @import("url.zig").percentDecode;

pub const ViewBox = @import("viewbox.zig").ViewBox;

test {
    _ = @import("error.zig");
    _ = @import("stream.zig");
    _ = @import("number.zig");
    _ = @import("length.zig");
    _ = @import("angle.zig");
    _ = @import("color.zig");
    _ = @import("colors.zig");
    _ = @import("directional_position.zig");
    _ = @import("filter_functions.zig");
    _ = @import("font.zig");
    _ = @import("funciri.zig");
    _ = @import("paint.zig");
    _ = @import("paint_order.zig");
    _ = @import("path.zig");
    _ = @import("points.zig");
    _ = @import("transform.zig");
    _ = @import("transform_origin.zig");
    _ = @import("url.zig");
    _ = @import("viewbox.zig");
    _ = @import("aspect_ratio.zig");
}
