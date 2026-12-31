//! Stable ordering for large records. Sort offsets using the original
//! position as the tie-breaker, then move each record at most once.
const std = @import("std");

pub fn sort(arena: std.mem.Allocator, comptime T: type, items: []T, comptime less: fn (void, T, T) bool) std.mem.Allocator.Error!void {
    if (items.len < 2) return;
    if (items.len <= 16) return std.sort.insertion(T, items, {}, less);
    for (items[1..], items[0 .. items.len - 1]) |b, a| {
        if (less({}, b, a)) break;
    } else return;
    const order = try arena.alloc(usize, items.len);
    defer arena.free(order);
    for (order, 0..) |*idx, i| idx.* = i;
    std.sort.heap(usize, order, @as([]const T, items), struct {
        fn before(data: []const T, a: usize, b: usize) bool {
            return if (a < b) !less({}, data[b], data[a]) else less({}, data[a], data[b]);
        }
    }.before);

    for (order, 0..) |idx, i| {
        if (idx == i) continue;
        const saved = items[i];
        var j = i;
        while (order[j] != i) {
            const next = order[j];
            items[j] = items[next];
            order[j] = j;
            j = next;
        }
        items[j] = saved;
        order[j] = j;
    }
}

test "stable cycles preserve ties" {
    var items: [257]usize = undefined;
    for (&items, 0..) |*v, i| v.* = i;
    try sort(std.testing.allocator, usize, &items, struct {
        fn before(_: void, a: usize, b: usize) bool {
            return a % 7 < b % 7;
        }
    }.before);
    var i: usize = 0;
    for (0..7) |r| {
        var n = r;
        while (n < items.len) : (n += 7) {
            try std.testing.expectEqual(n, items[i]);
            i += 1;
        }
    }
}
