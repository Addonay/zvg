//! Zig only compiles what is used. This uses everything a file declares, so
//! mistakes show before the rest of the library calls it.
const std = @import("std");

pub fn refAll(comptime T: type) void {
    @setEvalBranchQuota(100_000);
    inline for (comptime std.meta.declarations(T)) |name| {
        const D = @TypeOf(@field(T, name));
        if (D == type) {
            const Inner = @field(T, name);
            switch (@typeInfo(Inner)) {
                .@"struct", .@"enum", .@"union" => if (comptime own(T, Inner)) refAll(Inner),
                else => {},
            }
        }
        _ = &@field(T, name);
    }
}

/// Declared inside `T`, not merely imported or re-exported by it.
fn own(comptime T: type, comptime Inner: type) bool {
    return Inner != T and std.mem.startsWith(u8, @typeName(Inner), @typeName(T) ++ ".");
}
