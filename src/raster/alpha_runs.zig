//! Port of tiny-skia/src/alpha_runs.rs.
//!
//! Sparse, run-length encoded alpha (supersampling coverage) for one scanline.
//! `AlphaRun` is Rust's `Option<NonZeroU16>`: `null` is no run, otherwise the
//! number of pixels with the same alpha.

const std = @import("std");
const Allocator = std.mem.Allocator;

/// A run length: `null` if none, otherwise a non-zero pixel count.
pub const AlphaRun = ?u16;

/// Turns a Rust `NonZeroU16::new(n as u16)`: zero is no run.
fn run(n: usize) AlphaRun {
    const v: u16 = @truncate(n);
    return if (v == 0) null else v;
}

/// Sparse array of run-length-encoded alpha (supersampling coverage) values.
///
/// Sparseness allows us to independently compose several paths into the
/// same AlphaRuns buffer.
pub const AlphaRuns = struct {
    runs: []AlphaRun,
    alpha: []u8,

    /// Allocates a buffer for a scanline of `width` pixels. The arena owns it.
    pub fn init(arena: Allocator, width: u32) Allocator.Error!AlphaRuns {
        const len: usize = @as(usize, width) + 1;
        const runs = try arena.alloc(AlphaRun, len);
        // reset seeds the only run. Splits initialize each new run head.
        const alpha = try arena.alloc(u8, len);
        var r: AlphaRuns = .{ .runs = runs, .alpha = alpha };
        r.reset(width);
        return r;
    }

    /// Returns 0-255 given 0-256.
    pub fn catchOverflow(alpha: u16) u8 {
        std.debug.assert(alpha <= 256);
        return @truncate(alpha - (alpha >> 8));
    }

    /// Returns true if the scanline contains only a single run, of alpha value 0.
    pub fn isEmpty(self: *const AlphaRuns) bool {
        std.debug.assert(self.runs[0] != null);
        if (self.runs[0]) |r| {
            return self.alpha[0] == 0 and self.runs[@as(usize, r)] == null;
        }
        return true;
    }

    /// Reinitialize for a new scanline.
    pub fn reset(self: *AlphaRuns, width: u32) void {
        const w: u16 = @intCast(width);
        self.runs[0] = if (w == 0) null else w;
        self.runs[@as(usize, width)] = null;
        self.alpha[0] = 0;
    }

    /// Insert into the buffer a run starting at (x-offset_x).
    ///
    /// if start_alpha > 0
    ///     one pixel with value += start_alpha,
    ///         max 255
    /// if middle_count > 0
    ///     middle_count pixels with value += max_value
    /// if stop_alpha > 0
    ///     one pixel with value += stop_alpha
    ///
    /// Returns the offset_x value that should be passed on the next call,
    /// assuming we're on the same scanline. If the caller is switching
    /// scanlines, then offset_x should be 0 when this is called.
    pub fn add(
        self: *AlphaRuns,
        x_in: u32,
        start_alpha: u8,
        middle_count_in: usize,
        stop_alpha: u8,
        max_value: u8,
        offset_x: usize,
    ) usize {
        var pos: usize = x_in;
        var last = offset_x;
        // Split only at the span start. While adding coverage we already
        // visit each run, so split the final one there instead of rescanning.
        var cursor = offset_x;
        while (cursor < pos) {
            const n = self.takeRun(cursor, pos - cursor);
            cursor += n;
        }
        if (start_alpha != 0) {
            _ = self.takeRun(pos, 1);
            self.alpha[pos] = catchOverflow(@as(u16, self.alpha[pos]) + start_alpha);
            pos += 1;
        }
        if (middle_count_in != 0) {
            const end = pos + middle_count_in;
            while (pos < end) {
                const n = self.takeRun(pos, end - pos);
                self.alpha[pos] = catchOverflow(@as(u16, self.alpha[pos]) + max_value);
                pos += n;
            }
            last = pos;
        }
        if (stop_alpha != 0) {
            _ = self.takeRun(pos, 1);
            self.alpha[pos] += stop_alpha;
            last = pos;
        }
        return last;
    }

    /// Preserve the old coverage on the untouched suffix.
    inline fn takeRun(self: *AlphaRuns, pos: usize, limit: usize) usize {
        const len: usize = self.runs[pos].?;
        if (len <= limit) return len;
        self.alpha[pos + limit] = self.alpha[pos];
        self.runs[pos] = run(limit);
        self.runs[pos + limit] = run(len - limit);
        return limit;
    }

    /// Cut (at offset x in the buffer) a run into two shorter runs with
    /// matching alpha values.
    ///
    /// Used by the RectClipBlitter to trim a RLE encoding to match the
    /// clipping rectangle.
    pub fn breakAt(alpha: []u8, runs: []AlphaRun, x_in: i32) void {
        var x = x_in;
        var alpha_i: usize = 0;
        var run_i: usize = 0;
        while (x > 0) {
            const n: u16 = runs[run_i].?;
            const n_usize: usize = @as(usize, n);
            const n_i32: i32 = @as(i32, n);
            if (x < n_i32) {
                const xu: usize = @intCast(x);
                alpha[alpha_i + xu] = alpha[alpha_i];
                runs[0] = run(xu);
                runs[xu] = run(@as(usize, @intCast(n_i32 - x)));
                break;
            }

            run_i += n_usize;
            alpha_i += n_usize;
            x -= n_i32;
        }
    }
};

test "coverage splits preserve suffixes and accumulate across existing boundaries" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var row = try AlphaRuns.init(arena.allocator(), 12);
    const cursor = row.add(1, 16, 3, 32, 64, 0);
    _ = row.add(7, 0, 4, 0, 64, cursor);
    _ = row.add(3, 48, 5, 16, 64, 0);
    const expected = [_]u8{ 0, 16, 64, 112, 128, 96, 64, 128, 128, 80, 64, 0 };
    var pos: usize = 0;
    while (row.runs[pos]) |len| : (pos += len) {
        for (expected[pos..][0..len]) |want| try std.testing.expectEqual(want, row.alpha[pos]);
    }
    try std.testing.expectEqual(expected.len, pos);
}
