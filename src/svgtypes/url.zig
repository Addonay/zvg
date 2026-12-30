//! Port of resvg/crates/svgtypes/src/url.rs.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Error = @import("error.zig").Error;

/// [Percent-decodes] a URL string.
///
/// A `%` that is not followed by two hex digits is kept as is.
///
/// Returns `error.InvalidValue` when the decoded bytes are not valid UTF-8.
/// The text is returned as it is when it has no `%`; otherwise the decoded
/// bytes come from `arena`.
///
/// [Percent-decodes]: https://url.spec.whatwg.org/#percent-decode
pub fn percentDecode(arena: Allocator, text: []const u8) (Error || Allocator.Error)![]const u8 {
    if (std.mem.indexOfScalar(u8, text, '%') == null) return text;

    const bytes = text;
    var decoded: std.ArrayList(u8) = .empty;
    try decoded.ensureTotalCapacity(arena, bytes.len);
    var i: usize = 0;
    while (i < bytes.len) {
        if (bytes[i] == '%') {
            if (i + 2 < bytes.len) {
                if (hexValue(bytes[i + 1])) |hi| {
                    if (hexValue(bytes[i + 2])) |lo| {
                        decoded.appendAssumeCapacity(hi << 4 | lo);
                        i += 3;
                        continue;
                    }
                }
            }
        }
        decoded.appendAssumeCapacity(bytes[i]);
        i += 1;
    }

    if (!std.unicode.utf8ValidateSlice(decoded.items)) return error.InvalidValue;
    return decoded.items;
}

fn hexValue(b: u8) ?u8 {
    return switch (b) {
        '0'...'9' => b - '0',
        'a'...'f' => b - 'a' + 10,
        'A'...'F' => b - 'A' + 10,
        else => null,
    };
}

test "percent decode" {
    const arena_state = std.testing.allocator;
    var arena_impl = std.heap.ArenaAllocator.init(arena_state);
    defer arena_impl.deinit();
    const arena = arena_impl.allocator();

    try std.testing.expectEqualStrings("image.png", try percentDecode(arena, "image.png"));
    try std.testing.expectEqualStrings("my image.png", try percentDecode(arena, "my%20image.png"));
    try std.testing.expectEqualStrings("细节.png", try percentDecode(arena, "%E7%BB%86%E8%8A%82.png"));
    try std.testing.expectEqualStrings("é.png", try percentDecode(arena, "%c3%a9.png"));
    try std.testing.expectEqualStrings("100%.png", try percentDecode(arena, "100%.png"));
    try std.testing.expectEqualStrings("%zz%2", try percentDecode(arena, "%zz%2"));
    try std.testing.expectEqualStrings("a%", try percentDecode(arena, "a%"));
    try std.testing.expectError(error.InvalidValue, percentDecode(arena, "%FF.png"));
}
