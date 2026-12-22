//! `daemon/source.json`, where this program was downloaded from (see "Updating" in doc/DESIGN.md). Tachytome and
//! its installers write it too.

const std = @import("std");
const atomic_file = @import("atomic_file.zig");
const constants = @import("constants.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;

const file_max_bytes = 4096;

/// The stored address, caller frees. Null when there is none, or the file is broken.
pub fn read(io: Io, gpa: Allocator, daemon_dir: Io.Dir) !?[]u8 {
    const text = daemon_dir.readFileAlloc(io, constants.source_name, gpa, .limited(file_max_bytes)) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    defer gpa.free(text);
    const File = struct { version: u32, url: []const u8 };
    // PowerShell may start a file with a byte order mark.
    const json = std.mem.cutPrefix(u8, text, "\u{feff}") orelse text;
    var parsed = std.json.parseFromSlice(File, gpa, json, .{ .ignore_unknown_fields = true }) catch return null;
    defer parsed.deinit();
    if (parsed.value.version != constants.source_version) return null;
    return try gpa.dupe(u8, parsed.value.url);
}

/// Stores `url`, one `Forge.parse` accepted, so it needs no escaping.
pub fn write(io: Io, daemon_dir: Io.Dir, url: []const u8) !void {
    var buf: [file_max_bytes]u8 = undefined;
    const json = try std.fmt.bufPrint(&buf, "{{\"version\":{d},\"url\":\"{s}\"}}\n", .{ constants.source_version, url });
    try atomic_file.write(io, daemon_dir, constants.source_name, json);
}

test "the address is kept, a missing or broken file has none" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try std.testing.expectEqual(null, try read(io, gpa, tmp.dir));
    try write(io, tmp.dir, "https://h/me/x");
    const url = (try read(io, gpa, tmp.dir)).?;
    defer gpa.free(url);
    try std.testing.expectEqualStrings("https://h/me/x", url);
    for ([_][]const u8{ "", "{\"version\":2,\"url\":\"u\"}", "{\"version\":1}" }) |bad| {
        try tmp.dir.writeFile(io, .{ .sub_path = constants.source_name, .data = bad });
        try std.testing.expectEqual(null, try read(io, gpa, tmp.dir));
    }
}
