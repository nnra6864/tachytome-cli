//! The last `constants.log_tail_max_bytes` of ffmpeg's stderr, what a failed job shows as its `log`.

const std = @import("std");
const constants = @import("constants.zig");

const StderrTail = @This();

/// Most bytes kept.
pub const capacity = constants.log_tail_max_bytes;

buf: [capacity]u8 = undefined,
len: usize = 0,

/// Adds `bytes` at the end and drops the oldest bytes past `capacity`.
pub fn append(t: *StderrTail, bytes: []const u8) void {
    if (bytes.len >= capacity) {
        @memcpy(&t.buf, bytes[bytes.len - capacity ..]);
        t.len = capacity;
        return;
    }
    const keep = @min(t.len, capacity - bytes.len);
    std.mem.copyForwards(u8, t.buf[0..keep], t.buf[t.len - keep .. t.len]);
    @memcpy(t.buf[keep..][0..bytes.len], bytes);
    t.len = keep + bytes.len;
}

/// What is kept, oldest first.
pub fn text(t: *const StderrTail) []const u8 {
    return t.buf[0..t.len];
}

test "small writes are kept whole and in order" {
    const t = try std.testing.allocator.create(StderrTail);
    defer std.testing.allocator.destroy(t);
    t.* = .{};
    t.append("one ");
    t.append("two");
    try std.testing.expectEqualStrings("one two", t.text());
}

test "the oldest bytes go once the tail is full" {
    const t = try std.testing.allocator.create(StderrTail);
    defer std.testing.allocator.destroy(t);
    t.* = .{};
    const half: [capacity / 2]u8 = @splat('a');
    t.append(&half);
    t.append(&half);
    try std.testing.expectEqual(capacity, t.text().len);
    t.append("xyz");
    try std.testing.expectEqual(capacity, t.text().len);
    try std.testing.expectEqualStrings("aaxyz", t.text()[capacity - 5 ..]);
    try std.testing.expectEqual(@as(u8, 'a'), t.text()[0]);
}

test "a write larger than the tail keeps only its end" {
    const gpa = std.testing.allocator;
    const t = try gpa.create(StderrTail);
    defer gpa.destroy(t);
    t.* = .{};
    t.append("old");
    const big = try gpa.alloc(u8, capacity + 100);
    defer gpa.free(big);
    for (big, 0..) |*byte, i| byte.* = @truncate(i);
    t.append(big);
    try std.testing.expectEqualSlices(u8, big[100..], t.text());
}
