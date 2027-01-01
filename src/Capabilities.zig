//! What one machine's ffmpeg can do: its version, the encoders that work and the features Tachytome asks about.

const std = @import("std");
const ffmpeg_output = @import("ffmpeg_output.zig");
const test_util = @import("test_util.zig");

const Capabilities = @This();
const Allocator = std.mem.Allocator;
const ArenaAllocator = std.heap.ArenaAllocator;

/// What ffmpeg printed for each command.
pub const Outputs = struct {
    version: []const u8,
    encoders: []const u8,
    bsfs: []const u8,
    /// `-h bsf=noise` and `-h bsf=setts`, empty when ffmpeg doesn't know the filter.
    noise_help: []const u8 = "",
    setts_help: []const u8 = "",
};

ffmpeg: ?[]const u8 = null,
encoders: []const []const u8 = &.{},
features: []const []const u8 = &.{},
memory: ArenaAllocator.State = .init,

/// Frees the strings.
pub fn deinit(c: *Capabilities, gpa: Allocator) void {
    c.memory.promote(gpa).deinit();
    c.* = undefined;
}

/// Builds the capabilities from ffmpeg's output. A hardware encoder is kept only when `tester.passes(name)`
/// says it works. Fails with `error.NotFfmpeg` when the version output is not ffmpeg's.
pub fn build(gpa: Allocator, outputs: Outputs, tester: anytype) (Allocator.Error || error{NotFfmpeg})!Capabilities {
    const version = ffmpeg_output.parseVersion(outputs.version) orelse return error.NotFfmpeg;
    var arena = ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();
    const text = try a.dupe(u8, version.text);
    var encoders: std.ArrayList([]const u8) = .empty;
    var it = ffmpeg_output.EncoderIterator.init(outputs.encoders);
    while (it.next()) |name| {
        if (ffmpeg_output.isHardware(name) and !tester.passes(name)) continue;
        try encoders.append(a, try a.dupe(u8, name));
    }
    var found: std.ArrayList([]const u8) = .empty;
    for (ffmpeg_output.features) |feature| {
        if (ffmpeg_output.hasBsf(outputs.bsfs, feature.bsf)) try found.append(a, feature.name);
    }
    if (ffmpeg_output.drop_packets.isIn(outputs.noise_help) and ffmpeg_output.set_duration.isIn(outputs.setts_help)) try found.append(a, ffmpeg_output.drop_feature);
    return .{ .ffmpeg = text, .encoders = encoders.items, .features = found.items, .memory = arena.state };
}

/// A copy that owns its memory, free it with `deinit`.
pub fn clone(src: Capabilities, gpa: Allocator) Allocator.Error!Capabilities {
    var arena = ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();
    return .{
        .ffmpeg = if (src.ffmpeg) |text| try a.dupe(u8, text) else null,
        .encoders = try dupeStrings(a, src.encoders),
        .features = try dupeStrings(a, src.features),
        .memory = arena.state,
    };
}

/// What all of `parts` together can do, with the version of the first that knows its own. Lives in `arena`.
pub fn unite(arena: Allocator, parts: []const Capabilities) Allocator.Error!Capabilities {
    var all: Capabilities = .{};
    var encoders: std.ArrayList([]const u8) = .empty;
    var found: std.ArrayList([]const u8) = .empty;
    for (parts) |part| {
        if (all.ffmpeg == null) all.ffmpeg = part.ffmpeg;
        try addNew(arena, &encoders, part.encoders);
        try addNew(arena, &found, part.features);
    }
    all.encoders = encoders.items;
    all.features = found.items;
    return all;
}

fn addNew(arena: Allocator, list: *std.ArrayList([]const u8), names: []const []const u8) Allocator.Error!void {
    for (names) |name| {
        for (list.items) |known| {
            if (std.mem.eql(u8, known, name)) break;
        } else try list.append(arena, name);
    }
}

fn dupeStrings(arena: Allocator, list: []const []const u8) Allocator.Error![]const []const u8 {
    const copy = try arena.alloc([]const u8, list.len);
    for (list, copy) |from, *to| to.* = try arena.dupe(u8, from);
    return copy;
}

/// True when both hold the same version, encoders and features.
pub fn eql(a: Capabilities, b: Capabilities) bool {
    if ((a.ffmpeg == null) != (b.ffmpeg == null)) return false;
    if (a.ffmpeg) |text| {
        if (!std.mem.eql(u8, text, b.ffmpeg.?)) return false;
    }
    return eqlStrings(a.encoders, b.encoders) and eqlStrings(a.features, b.features);
}

fn eqlStrings(a: []const []const u8, b: []const []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| {
        if (!std.mem.eql(u8, x, y)) return false;
    }
    return true;
}

test "united capabilities have everything once" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const all = try unite(arena.allocator(), &.{
        .{},
        .{ .ffmpeg = "8.0", .encoders = &.{ "libx264", "aac" }, .features = &.{"setts"} },
        .{ .ffmpeg = "9.0", .encoders = &.{ "aac", "av1_vaapi" } },
    });
    try std.testing.expect(all.eql(.{ .ffmpeg = "8.0", .encoders = &.{ "libx264", "aac", "av1_vaapi" }, .features = &.{"setts"} }));
    try std.testing.expectEqual(null, (try unite(arena.allocator(), &.{})).ffmpeg);
}

const sample_version = @embedFile("testdata/ffmpeg_8_0_version.txt");
const sample_encoders = @embedFile("testdata/ffmpeg_8_0_encoders.txt");
const sample_bsfs = @embedFile("testdata/ffmpeg_8_0_bsfs.txt");

fn contains(list: []const []const u8, name: []const u8) bool {
    for (list) |entry| {
        if (std.mem.eql(u8, entry, name)) return true;
    }
    return false;
}

test "software encoders are kept as listed and hardware ones only when they pass" {
    const gpa = std.testing.allocator;
    var caps = try build(gpa, .{ .version = sample_version, .encoders = sample_encoders, .bsfs = sample_bsfs }, test_util.AllowHardware{ .allowed = &.{"h264_nvenc"} });
    defer caps.deinit(gpa);
    try std.testing.expectEqualStrings("n8.0.1", caps.ffmpeg.?);
    try std.testing.expect(contains(caps.encoders, "libx264"));
    try std.testing.expect(contains(caps.encoders, "aac"));
    try std.testing.expect(contains(caps.encoders, "h264_nvenc"));
    try std.testing.expect(!contains(caps.encoders, "av1_nvenc"));
    try std.testing.expect(!contains(caps.encoders, "h264_amf"));
    try std.testing.expect(!contains(caps.encoders, "hevc_qsv"));
    try std.testing.expect(!contains(caps.encoders, "h264_videotoolbox"));
    try std.testing.expectEqual(@as(usize, 10), caps.encoders.len);
}

test "setts is a feature when the bsf exists and missing when it does not" {
    const gpa = std.testing.allocator;
    var with = try build(gpa, .{ .version = sample_version, .encoders = sample_encoders, .bsfs = sample_bsfs }, test_util.AllowHardware{ .allowed = &.{} });
    defer with.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 1), with.features.len);
    try std.testing.expectEqualStrings("setts", with.features[0]);
    var without = try build(gpa, .{ .version = sample_version, .encoders = sample_encoders, .bsfs = "Bitstream filters:\nnull\n" }, test_util.AllowHardware{ .allowed = &.{} });
    defer without.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 0), without.features.len);
}

test "drop is a feature only when both filters have the option" {
    const gpa = std.testing.allocator;
    const noise = "  -drop  <string>\n";
    const setts = "  -duration  <string>\n";
    for ([_][2][]const u8{ .{ noise, setts }, .{ noise, "" }, .{ "  -dropamount  <int>\n", setts } }, [_]bool{ true, false, false }) |help, expected| {
        var caps = try build(gpa, .{ .version = sample_version, .encoders = sample_encoders, .bsfs = sample_bsfs, .noise_help = help[0], .setts_help = help[1] }, test_util.AllowHardware{ .allowed = &.{} });
        defer caps.deinit(gpa);
        try std.testing.expect(contains(caps.features, "setts"));
        try std.testing.expectEqual(expected, contains(caps.features, "drop"));
    }
}

test "output that is not ffmpeg's fails" {
    const gpa = std.testing.allocator;
    try std.testing.expectError(error.NotFfmpeg, build(gpa, .{ .version = "hello", .encoders = "", .bsfs = "" }, test_util.AllowHardware{ .allowed = &.{} }));
}

test "eql compares the version, the encoders and the features" {
    const gpa = std.testing.allocator;
    const outputs: Outputs = .{ .version = sample_version, .encoders = sample_encoders, .bsfs = sample_bsfs };
    var a = try build(gpa, outputs, test_util.AllowHardware{ .allowed = &.{"h264_nvenc"} });
    defer a.deinit(gpa);
    var b = try build(gpa, outputs, test_util.AllowHardware{ .allowed = &.{"h264_nvenc"} });
    defer b.deinit(gpa);
    var c = try build(gpa, outputs, test_util.AllowHardware{ .allowed = &.{} });
    defer c.deinit(gpa);
    try std.testing.expect(a.eql(b));
    try std.testing.expect(!a.eql(c));
    try std.testing.expect(!a.eql(.{}));
    try std.testing.expect((Capabilities{}).eql(.{}));
}
