//! One small shape per render. Compare the actual fixed-point edge states
//! after chopping, never an approximate path hash. Only integer translations
//! are removed, leaving subpixel phase and every curve increment intact.
const std = @import("std");
const Edge = @import("../edge.zig").Edge;
const AlphaRuns = @import("../alpha_runs.zig").AlphaRuns;
const Blitter = @import("../blitter.zig").Blitter;
const Rect = @import("../../path/root.zig").IntRect;
const Rule = @import("../painter.zig").FillRule;

pub const Cache = struct {
    edges: [8]Edge = undefined,
    n: usize = 0,
    rule: Rule = undefined,
    width: u32 = 0,
    height: u32 = 0,
    runs: [512]struct { y: u8, width: u8, alpha: u8 } = undefined,
    len: usize = 0,

    pub fn match(self: *Cache, edges: []const Edge, box: Rect, rule: Rule) bool {
        std.debug.assert(edges.len <= self.edges.len);
        var same = self.n == edges.len and self.width == box.width and self.height == box.height and self.rule == rule;
        for (edges, 0..) |edge, i| {
            const local = relative(edge, box);
            if (!same or !std.meta.eql(local, self.edges[i])) {
                self.edges[i] = local;
                same = false;
            }
        }
        if (!same) {
            self.width = box.width;
            self.height = box.height;
            self.rule = rule;
            self.n = edges.len;
            self.len = 0;
        }
        return same;
    }

    pub fn record(self: *Cache, y: i32, row: AlphaRuns) void {
        if (self.n == 0) return;
        var x: usize = 0;
        while (row.runs[x]) |w| : (x += w) {
            if (self.len == self.runs.len or y < 0 or y >= self.height) {
                self.n = 0;
                return;
            }
            self.runs[self.len] = .{ .y = @intCast(y), .width = @intCast(w), .alpha = row.alpha[x] };
            self.len += 1;
        }
    }

    pub fn replay(self: *const Cache, box: Rect, row: AlphaRuns, blitter: Blitter) void {
        var x: usize = 0;
        for (self.runs[0..self.len]) |run| {
            row.runs[x] = run.width;
            row.alpha[x] = run.alpha;
            x += run.width;
            if (x == self.width) {
                blitter.blitAntiH(@intCast(box.x), @intCast(box.y + run.y), row.alpha, row.runs);
                x = 0;
            }
        }
    }
};

fn relative(edge: Edge, box: Rect) Edge {
    var out = edge;
    // Four samples per pixel, followed by sixteen fractional bits.
    const dx = box.x << 18;
    const dy = box.y << 18;
    const line = out.asLineMut();
    line.x -%= dx;
    line.first_y -= box.y * 4;
    line.last_y -= box.y * 4;
    switch (out) {
        .line => {},
        .quadratic => |*q| {
            q.qx -%= dx;
            q.qy -%= dy;
            q.q_last_x -%= dx;
            q.q_last_y -%= dy;
        },
        .cubic => |*c| {
            c.cx -%= dx;
            c.cy -%= dy;
            c.c_last_x -%= dx;
            c.c_last_y -%= dy;
        },
    }
    return out;
}
