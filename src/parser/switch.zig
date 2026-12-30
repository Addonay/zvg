//! Port of usvg/src/parser/switch.rs: `switch` shows its first child whose
//! conditions pass, and the conditional attributes that decide it.
const std = @import("std");
const Allocator = std.mem.Allocator;
const tree = @import("../tree.zig");
const svgtree = @import("svgtree/root.zig");
const converter = @import("converter.zig");
const Options = @import("../options.zig").Options;

const AId = svgtree.AId;
const SvgNode = svgtree.SvgNode;

// Full list can be found here: https://www.w3.org/TR/SVG11/feature.html
const features = [_][]const u8{
    "http://www.w3.org/TR/SVG11/feature#SVGDOM-static",
    "http://www.w3.org/TR/SVG11/feature#SVG-static",
    "http://www.w3.org/TR/SVG11/feature#CoreAttribute", // no xml:base and xml:lang
    "http://www.w3.org/TR/SVG11/feature#Structure",
    "http://www.w3.org/TR/SVG11/feature#BasicStructure",
    "http://www.w3.org/TR/SVG11/feature#ContainerAttribute", // `enable-background`
    "http://www.w3.org/TR/SVG11/feature#ConditionalProcessing",
    "http://www.w3.org/TR/SVG11/feature#Image",
    "http://www.w3.org/TR/SVG11/feature#Style",
    // "http://www.w3.org/TR/SVG11/feature#ViewportAttribute", // `clip` and `overflow`, not yet
    "http://www.w3.org/TR/SVG11/feature#Shape",
    "http://www.w3.org/TR/SVG11/feature#Text",
    "http://www.w3.org/TR/SVG11/feature#BasicText",
    "http://www.w3.org/TR/SVG11/feature#PaintAttribute", // no color-interpolation and color-rendering
    "http://www.w3.org/TR/SVG11/feature#BasicPaintAttribute", // no color-interpolation
    "http://www.w3.org/TR/SVG11/feature#OpacityAttribute",
    "http://www.w3.org/TR/SVG11/feature#GraphicsAttribute",
    "http://www.w3.org/TR/SVG11/feature#BasicGraphicsAttribute",
    "http://www.w3.org/TR/SVG11/feature#Marker",
    // "http://www.w3.org/TR/SVG11/feature#ColorProfile", // not yet
    "http://www.w3.org/TR/SVG11/feature#Gradient",
    "http://www.w3.org/TR/SVG11/feature#Pattern",
    "http://www.w3.org/TR/SVG11/feature#Clip",
    "http://www.w3.org/TR/SVG11/feature#BasicClip",
    "http://www.w3.org/TR/SVG11/feature#Mask",
    "http://www.w3.org/TR/SVG11/feature#Filter",
    "http://www.w3.org/TR/SVG11/feature#BasicFilter",
    // only xlink:href
    "http://www.w3.org/TR/SVG11/feature#XlinkAttribute",
    // "http://www.w3.org/TR/SVG11/feature#Font",
    // "http://www.w3.org/TR/SVG11/feature#BasicFont",
};

/// Converts the first child of `switch` that passes its conditions.
pub fn convert(node: SvgNode, state: *const converter.State, cache: *converter.Cache, parent: *tree.Group) Allocator.Error!void {
    var child: ?SvgNode = null;
    var it = node.children();
    while (it.next()) |n| {
        if (isConditionPassed(n, state.opt)) {
            child = n;
            break;
        }
    }
    const first = child orelse return;

    const Ctx = struct { child: SvgNode, state: *const converter.State };
    const collect = struct {
        fn run(ctx: Ctx, cache_: *converter.Cache, g: *tree.Group) Allocator.Error!void {
            try converter.convertElement(ctx.child, ctx.state, cache_, g);
        }
    }.run;
    if (try converter.convertGroup(node, state, false, cache, parent, Ctx{ .child = first, .state = state }, collect)) |g| {
        try converter.appendGroup(cache.arena, parent, g);
    }
}

/// Whether the conditional attributes of `node` let it be rendered.
pub fn isConditionPassed(node: SvgNode, opt: *const Options) bool {
    if (!node.isElement()) return false;

    if (node.hasAttribute(.required_extensions)) return false;

    // 'The value is a list of feature strings, with the individual values separated by white space.
    // Determines whether all of the named features are supported by the user agent.
    // Only feature strings defined in the Feature String appendix are allowed.
    // If all of the given features are supported, then the attribute evaluates to true;
    // otherwise, the current element and its children are skipped and thus will not be rendered.'
    if (node.attribute([]const u8, .required_features)) |list| {
        var it = std.mem.splitScalar(u8, list, ' ');
        while (it.next()) |feature| {
            if (!isFeature(feature)) return false;
        }
    }

    if (!isValidSysLang(node, opt)) return false;

    return true;
}

fn isFeature(feature: []const u8) bool {
    for (features) |f| {
        if (std.mem.eql(u8, f, feature)) return true;
    }
    return false;
}

/// SVG spec 5.8.5
fn isValidSysLang(node: SvgNode, opt: *const Options) bool {
    // 'The attribute value is a comma-separated list of language names
    // as defined in BCP 47.'
    //
    // But we support only simple cases like `en` or `en-US`.
    // No one really uses this, especially with complex BCP 47 values.
    if (node.attribute([]const u8, .system_language)) |langs| {
        var has_match = false;
        var it = std.mem.splitScalar(u8, langs, ',');
        while (it.next()) |raw| {
            const lang = std.mem.trim(u8, raw, " \t\r\n");

            // 'Evaluates to `true` if one of the languages indicated by user preferences exactly
            // equals one of the languages given in the value of this parameter.'
            if (hasLanguage(opt, lang)) {
                has_match = true;
                break;
            }

            // 'If one of the languages indicated by user preferences exactly equals a prefix
            // of one of the languages given in the value of this parameter such that
            // the first tag character following the prefix is `-`.'
            if (std.mem.indexOfScalar(u8, lang, '-')) |idx| {
                if (hasLanguage(opt, lang[0..idx])) {
                    has_match = true;
                    break;
                }
            }
        }

        return has_match;
    }
    return true;
}

fn hasLanguage(opt: *const Options, lang: []const u8) bool {
    for (opt.languages) |v| {
        if (std.mem.eql(u8, v, lang)) return true;
    }
    return false;
}
