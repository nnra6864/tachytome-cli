//! This build's version, and picking the newest release that goes with the same Tachytome.

const std = @import("std");
const build_options = @import("build_options");

/// `version` in `build.zig.zon`.
pub const current = build_options.version;

/// Tachytome's major version that the 0.0.x test builds are for.
const tachytome_major = 3;

const Numbers = [3]u32;

/// The newest of `tags` with the major version of `own`, or of 0, null when there is none. Other tags are skipped,
/// with `before` also those that aren't older than it.
pub fn pick(own: []const u8, tags: []const []const u8, before: ?[]const u8) ?[]const u8 {
    const own_major = (parse(own) orelse return null)[0];
    const major = if (own_major == 0) tachytome_major else own_major;
    var best: ?[]const u8 = null;
    for (tags) |tag| {
        const numbers = parse(tag) orelse continue;
        if (numbers[0] != major and numbers[0] != 0) continue;
        if (before != null and !isNewer(before.?, tag)) continue;
        if (best == null or isNewer(tag, best.?)) best = tag;
    }
    return best;
}

/// Whether `a` is a newer version than `b`. False when one isn't a version.
pub fn isNewer(a: []const u8, b: []const u8) bool {
    const left = parse(a) orelse return false;
    const right = parse(b) orelse return false;
    return std.mem.order(u32, &left, &right) == .gt;
}

fn parse(text: []const u8) ?Numbers {
    var numbers: Numbers = @splat(0);
    var parts = std.mem.splitScalar(u8, std.mem.cutPrefix(u8, text, "v") orelse text, '.');
    var count: usize = 0;
    while (parts.next()) |part| : (count += 1) {
        if (count == numbers.len or part.len == 0 or !std.ascii.isDigit(part[0])) return null;
        numbers[count] = std.fmt.parseInt(u32, part, 10) catch return null;
    }
    return numbers;
}

test "this build has a version" {
    try std.testing.expect(parse(current) != null);
}

test "the newest release of the same major is picked, a test build moves on to the real one" {
    const tags = [_][]const u8{ "0.0.9", "v3.0.0", "0.0.10", "4.0.0", "3.1.0-rc1", "3.0.10", "nightly", "3.0.9" };
    try std.testing.expectEqualStrings("3.0.10", pick("3.0.0", &tags, null).?);
    try std.testing.expectEqualStrings("3.0.10", pick("0.0.5", &tags, null).?);
    try std.testing.expectEqualStrings("0.0.10", pick("0.0.5", tags[2..4], null).?);
    try std.testing.expectEqualStrings("4.0.0", pick("4.0.0", &tags, null).?);
    try std.testing.expectEqual(null, pick("3.0.0", tags[3..5], null));
}

test "the next older release is picked after one that can't be used" {
    const tags = [_][]const u8{ "0.0.8", "0.0.10", "4.0.0", "v0.0.10", "0.0.9" };
    try std.testing.expectEqualStrings("0.0.9", pick("0.0.6", &tags, "0.0.10").?);
    try std.testing.expectEqualStrings("0.0.8", pick("0.0.6", &tags, "0.0.9").?);
    try std.testing.expectEqual(null, pick("0.0.6", &tags, "0.0.8"));
}

test "versions compare by number" {
    try std.testing.expect(isNewer("0.0.10", "0.0.9"));
    try std.testing.expect(isNewer("v3.0.0", "0.0.99"));
    try std.testing.expect(!isNewer("3.0", "3.0.0"));
    try std.testing.expect(!isNewer("3.0.0.1", "3.0.0"));
    try std.testing.expect(!isNewer("+4.0.0", "3.0.0"));
}
