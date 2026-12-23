//! The JSON messages about jobs that a host and a device send each other (see "Messages" in doc/DESIGN.md).

const std = @import("std");
const constants = @import("constants.zig");
const job_file = @import("job_file.zig");

const Allocator = std.mem.Allocator;

/// Which message a body belongs to, the numbers are `Session`'s message types.
pub const Kind = enum(u8) {
    /// Host to device: `Offer`.
    offer = 4,
    /// Host to device: `Named`, stop the job and delete its files.
    drop = 5,
    /// Host to device: `Pause`.
    pause = 6,
    /// Host to device: `Offset`, send the output from there on.
    fetch = 7,
    /// Either way: `Offset`, how much of a file arrived.
    received = 8,
    /// Either way: `End`, the last chunk was sent.
    end = 9,
    /// Device to host: `Report`.
    report = 10,
    /// Device to host, no body: every job of this host was reported.
    listed = 11,
    /// Device to host: `Named`, the job is gone.
    dropped = 12,
};

/// What a job's `args` rely on.
pub const Needs = struct {
    encoder: ?[]const u8 = null,
    features: []const []const u8 = &.{},
};

/// A job for the device. A file input has `size`, a URL input has `url` and `headers`.
pub const Offer = struct {
    id: []const u8,
    args: []const []const u8,
    size: ?u64 = null,
    url: ?[]const u8 = null,
    headers: []const []const u8 = &.{},
    input_ext: []const u8 = "",
    output_ext: []const u8 = "",
    grace_s: u32 = constants.default_grace_s,
    /// Only a farm asks, it has to pick a machine.
    needs: Needs = .{},
    /// Ids of the host and the farms it came through, in that order. Empty from a host before 0.0.7.
    via: []const []const u8 = &.{},
};

pub const Named = struct { id: []const u8 };

pub const Pause = struct { id: []const u8, paused: bool };

pub const Offset = struct { id: []const u8, bytes: u64 };

/// `hash` is the BLAKE3 of the whole file in hex.
pub const End = struct { id: []const u8, hash: []const u8 };

/// How a job is doing on the device. `refused` means the device never took it.
pub const ReportState = enum { uploading, rendering, paused, done, failed, refused };

pub const Report = struct {
    id: []const u8,
    state: ReportState,
    /// How much of the input is there while `uploading`, the size of the output once `done`.
    bytes: u64 = 0,
    progress: ?[]const u8 = null,
    @"error": ?[]const u8 = null,
    log: ?[]const u8 = null,
};

/// The JSON of any of these, caller frees.
pub fn render(gpa: Allocator, message: anytype) Allocator.Error![]u8 {
    return std.json.Stringify.valueAlloc(gpa, message, .{ .emit_null_optional_fields = false });
}

/// Reads a `T`, its strings live in `arena`. Fields a newer peer adds are ignored.
pub fn parse(comptime T: type, arena: Allocator, body: []const u8) !T {
    return std.json.parseFromSliceLeaky(T, arena, body, .{ .ignore_unknown_fields = true, .allocate = .alloc_always });
}

/// Whether a job id can be a folder name on the device and fits a chunk's header.
pub fn validId(id: []const u8) bool {
    var buffer: [constants.job_id_max_bytes + constants.job_file_ext.len]u8 = undefined;
    return job_file.fileName(&buffer, id) != null;
}

/// The extension of `path` with its dot if it is a plain one, else nothing. ffmpeg picks formats by it.
pub fn extension(path: []const u8) []const u8 {
    const ext = std.Io.Dir.path.extension(path);
    return if (validExtension(ext)) ext else "";
}

/// Empty, or a dot and letters or digits.
pub fn validExtension(ext: []const u8) bool {
    if (ext.len == 0) return true;
    if (ext.len < 2 or ext.len > constants.extension_max_bytes or ext[0] != '.') return false;
    for (ext[1..]) |c| {
        if (!std.ascii.isAlphanumeric(c)) return false;
    }
    return true;
}

test "an offer round trips and leaves out what it doesn't have" {
    const gpa = std.testing.allocator;
    const text = try render(gpa, Offer{ .id = "a", .args = &.{ "ffmpeg", "{input}" }, .size = 5, .grace_s = 9 });
    defer gpa.free(text);
    try std.testing.expect(std.mem.find(u8, text, "url") == null);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const back = try parse(Offer, arena.allocator(), text);
    try std.testing.expectEqualStrings("{input}", back.args[1]);
    try std.testing.expectEqual(5, back.size.?);
    try std.testing.expectEqual(9, back.grace_s);
    try std.testing.expectError(error.MissingField, parse(Offer, arena.allocator(), "{\"id\":\"a\"}"));
}

test "ids that could leave the work folder and odd extensions are refused" {
    try std.testing.expect(validId("0f8c1f3e-41aa-4c0e-9d0b-0123456789ab"));
    for ([_][]const u8{ "", "..", "a/b", "a\\b", "a.b" }) |id| try std.testing.expect(!validId(id));
    const longest: [constants.job_id_max_bytes]u8 = @splat('a');
    try std.testing.expect(validId(&longest));
    const too_long: [constants.job_id_max_bytes + 1]u8 = @splat('a');
    try std.testing.expect(!validId(&too_long));
    try std.testing.expectEqualStrings(".mkv", extension("/v/a b.c.mkv"));
    try std.testing.expectEqualStrings("", extension("/v/a.m kv"));
    try std.testing.expectEqualStrings("", extension("/v/none"));
    for ([_][]const u8{ ".", "mkv", "./x", ".aaaaaaaaaaaaaaaaaaaaa" }) |ext| try std.testing.expect(!validExtension(ext));
}
