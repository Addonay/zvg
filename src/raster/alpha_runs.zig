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
        @memset(runs, null);
        const alpha = try arena.alloc(u8, len);
        @memset(alpha, 0);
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
        var middle_count = middle_count_in;
        var x: usize = @as(usize, x_in);

        var runs_offset = offset_x;
        var alpha_offset = offset_x;
        var last_alpha_offset = offset_x;
        x -= offset_x;

        if (start_alpha != 0) {
            breakRun(self.runs[runs_offset..], self.alpha[alpha_offset..], x, 1);
            // I should be able to just add alpha[x] + start_alpha.
            // However, if the trailing edge of the previous span and the leading
            // edge of the current span round to the same super-sampled x value,
            // I might overflow to 256 with this add, hence the funny subtract (crud).
            const tmp: u16 = @as(u16, self.alpha[alpha_offset + x]) + @as(u16, start_alpha);
            std.debug.assert(tmp <= 256);
            // was (tmp >> 7), but that seems wrong if we're trying to catch 256
            self.alpha[alpha_offset + x] = @truncate(tmp - (tmp >> 8));

            runs_offset += x + 1;
            alpha_offset += x + 1;
            x = 0;
        }

        if (middle_count != 0) {
            breakRun(self.runs[runs_offset..], self.alpha[alpha_offset..], x, middle_count);
            alpha_offset += x;
            runs_offset += x;
            x = 0;
            while (true) {
                const a = catchOverflow(@as(u16, self.alpha[alpha_offset]) + @as(u16, max_value));
                self.alpha[alpha_offset] = a;

                const n: usize = self.runs[runs_offset].?;
                std.debug.assert(n <= middle_count);
                alpha_offset += n;
                runs_offset += n;
                middle_count -= n;

                if (middle_count == 0) break;
            }

            last_alpha_offset = alpha_offset;
        }

        if (stop_alpha != 0) {
            breakRun(self.runs[runs_offset..], self.alpha[alpha_offset..], x, 1);
            alpha_offset += x;
            self.alpha[alpha_offset] += stop_alpha;
            last_alpha_offset = alpha_offset;
        }

        // new offset_x
        return last_alpha_offset;
    }

    /// Break the runs in the buffer at offsets x and x+count, properly
    /// updating the runs to the right and left.
    ///
    /// i.e. from the state AAAABBBB, run-length encoded as A4B4,
    /// break_run(..., 2, 5) would produce AAAABBBB rle as A2A2B3B1.
    /// Allows add() to sum another run to some of the new sub-runs.
    /// i.e. adding ..CCCCC. would produce AADDEEEB, rle as A2D2E3B1.
    fn breakRun(runs: []AlphaRun, alpha: []u8, x_in: usize, count: usize) void {
        var x = x_in;
        std.debug.assert(count > 0);

        const orig_x = x;
        var runs_offset: usize = 0;
        var alpha_offset: usize = 0;

        while (x > 0) {
            const n: usize = runs[runs_offset].?;
            std.debug.assert(n > 0);

            if (x < n) {
                alpha[alpha_offset + x] = alpha[alpha_offset];
                runs[runs_offset + 0] = run(x);
                runs[runs_offset + x] = run(n - x);
                break;
            }
            runs_offset += n;
            alpha_offset += n;
            x -= n;
        }

        runs_offset = orig_x;
        alpha_offset = orig_x;
        x = count;

        while (true) {
            const n: usize = runs[runs_offset].?;
            std.debug.assert(n > 0);

            if (x < n) {
                alpha[alpha_offset + x] = alpha[alpha_offset];
                runs[runs_offset + 0] = run(x);
                runs[runs_offset + x] = run(n - x);
                break;
            }

            x -= n;
            if (x == 0) break;

            runs_offset += n;
            alpha_offset += n;
        }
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
