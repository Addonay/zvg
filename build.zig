const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const text = b.option(bool, "text", "Lay out text, with HarfBuzz (default true). Without it text is left out") orelse true;
    const images = b.option(bool, "images", "Decode the PNG, JPEG, GIF and WebP pictures inside an SVG (default true). Without it they are left out") orelse true;
    const check_root = b.option([]const u8, "root", "Only for `zig build check-one`: the file to compile and test");

    const options = b.addOptions();
    options.addOption(bool, "text", text);
    options.addOption(bool, "images", images);

    const wuffz = b.dependency("wuffz", .{ .target = target, .optimize = optimize }).module("wuffz");
    const harfbuzz: ?*std.Build.Step.Compile = if (text) buildHarfbuzz(b, target, optimize) else null;
    // The dependency is still being fetched; Zig runs this again after.
    if (text and harfbuzz == null) return;

    const ctx: Context = .{ .options = options.createModule(), .wuffz = if (images) wuffz else null, .harfbuzz = harfbuzz };
    const zvg = b.addModule("zvg", .{ .root_source_file = b.path("src/root.zig"), .target = target, .optimize = optimize });
    ctx.apply(zvg);

    const exe = b.addExecutable(.{ .name = "zvg", .root_module = b.createModule(.{
        .root_source_file = b.path("examples/zvg.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "zvg", .module = zvg }},
    }) });
    b.installArtifact(exe);
    const run = b.addRunArtifact(exe);
    run.addPassthruArgs();
    b.step("run", "Turn an SVG into a PNG: zig build run -- in.svg out.png").dependOn(&run.step);

    const bench = b.addExecutable(.{ .name = "zvg-bench", .root_module = b.createModule(.{
        .root_source_file = b.path("tools/bench.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "zvg", .module = zvg }},
    }) });
    b.step("bench", "Build the in-memory SVG benchmark").dependOn(&b.addInstallArtifact(bench, .{}).step);

    const unit = b.addTest(.{ .root_module = zvg });
    b.step("test", "Run the unit tests").dependOn(&b.addRunArtifact(unit).step);

    const suite = b.addExecutable(.{ .name = "zvg-suite", .root_module = b.createModule(.{
        .root_source_file = b.path("tests/suite.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{ .{ .name = "zvg", .module = zvg }, .{ .name = "wuffz", .module = wuffz } },
    }) });
    b.step("suite", "Build the program that tests/suite.py scores with").dependOn(&b.addInstallArtifact(suite, .{}).step);

    const check = b.step("check", "Compile everything without running it");
    check.dependOn(&unit.step);
    check.dependOn(&exe.step);
    // The scores need both.
    if (text and images) check.dependOn(&suite.step);

    if (check_root) |path| {
        const one = b.createModule(.{ .root_source_file = b.path(path), .target = target, .optimize = optimize });
        ctx.apply(one);
        b.step("check-one", "Compile and test the file given with -Droot").dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = one })).step);
    }
}

const Context = struct {
    options: *std.Build.Module,
    wuffz: ?*std.Build.Module,
    harfbuzz: ?*std.Build.Step.Compile,

    fn apply(ctx: Context, m: *std.Build.Module) void {
        m.addImport("build_options", ctx.options);
        if (ctx.wuffz) |w| {
            m.addImport("wuffz", w);
        }
        if (ctx.harfbuzz) |h| m.linkLibrary(h);
    }
};

/// HarfBuzz shapes text and gives glyph outlines, metrics and colour glyphs.
/// Always optimised: a debug HarfBuzz is many times slower.
fn buildHarfbuzz(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.lang.Optimize) ?*std.Build.Step.Compile {
    const dep = b.lazyDependency("harfbuzz", .{}) orelse return null;
    const lib = b.addLibrary(.{ .name = "zvg_harfbuzz", .root_module = b.createModule(.{
        .target = target,
        .optimize = if (optimize == .small) .small else .fast,
        .link_libc = true,
        .link_libcpp = true,
    }) });
    for ([_][]const u8{
        "HB_DISABLE_DEPRECATED", "HB_NO_ATEXIT", "HB_NO_BUFFER_MESSAGE", "HB_NO_BUFFER_SERIALIZE",
        "HB_NO_BUFFER_VERIFY",   "HB_NO_ERRNO",  "HB_NO_GETENV",         "HB_NO_HINTING",
        "HB_NO_MATH",            "HB_NO_MMAP",   "HB_NO_OPEN",           "HB_NO_SUBSET_LAYOUT",
    }) |m| lib.root_module.addCMacro(m, "1");
    lib.root_module.addCSourceFiles(.{
        .root = dep.path("src"),
        .files = &.{"harfbuzz.cc"},
        .flags = &.{ "-std=c++11", "-fno-exceptions", "-fno-rtti", "-fno-threadsafe-statics", "-fno-sanitize=undefined" },
    });
    return lib;
}
