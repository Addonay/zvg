//! zig build bench -Doptimize=ReleaseFast && zig-out/bin/zvg-bench file.svg ...
//! Self-contained SVGs without external fonts. Times include allocation and cleanup.
const std = @import("std");
const zvg = @import("zvg");

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    var args = try init.minimal.args.iterateAllocator(gpa);
    defer args.deinit();
    _ = args.next();
    var compare = false;
    while (args.next()) |file| {
        if (std.mem.eql(u8, file, "--compare")) {
            compare = true;
            continue;
        }
        const svg = try std.Io.Dir.cwd().readFileAlloc(init.io, file, gpa, .limited(256 << 20));
        defer gpa.free(svg);
        const tree = try zvg.parse(gpa, svg, &.{});
        defer if (!compare) tree.deinit();
        var pm = zvg.renderAlloc(gpa, tree, .{}) catch |err| {
            if (compare) tree.deinit();
            return err;
        };
        const width = pm.width;
        const height = pm.height;
        defer if (!compare) pm.deinit(gpa);
        if (compare) {
            defer tree.deinit();
            defer pm.deinit(gpa);
            try std.Io.File.stdout().writeStreamingAll(init.io, pm.data);
        } else std.debug.print("{s} {x}", .{ file, std.hash.Wyhash.hash(0, pm.data) });
        for ([_][]const u8{ "parse", "render", "total" }, 0..) |label, phase| {
            if (compare != (phase == 2)) continue;
            var times: [7]u64 = undefined;
            for (&times) |*time| {
                const start = std.Io.Clock.awake.now(init.io);
                var n: u64 = 0;
                while (true) {
                    if (phase == 0) {
                        const t = try zvg.parse(gpa, svg, &.{});
                        t.deinit();
                    } else {
                        const doc = if (phase == 2) try zvg.parse(gpa, svg, &.{}) else tree;
                        defer if (phase == 2) doc.deinit();
                        var pix = try zvg.renderAlloc(gpa, doc, .{});
                        std.mem.doNotOptimizeAway(pix.data.ptr);
                        pix.deinit(gpa);
                    }
                    n += 1;
                    const ns = start.durationTo(std.Io.Clock.awake.now(init.io)).nanoseconds;
                    if (ns >= 10_000_000) {
                        time.* = @as(u64, @intCast(ns)) / n;
                        break;
                    }
                }
            }
            std.sort.insertion(u64, &times, {}, std.sort.asc(u64));
            if (compare) std.debug.print("{d} {d} {d}", .{ width, height, times[3] }) else std.debug.print(" {s} {d} ns", .{ label, times[3] });
        }
        std.debug.print("\n", .{});
    }
}
