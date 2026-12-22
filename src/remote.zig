//! `daemon/remote.json`, whether this machine talks to others at all (see "Remote" in doc/DESIGN.md).
//! The daemon writes it, `tachytome remote` too while none runs.

const std = @import("std");
const atomic_file = @import("atomic_file.zig");
const constants = @import("constants.zig");
const log = @import("log.zig");

const Io = std.Io;

const file_buffer_size = 128;
const parse_buffer_size = 256;

const File = struct {
    version: u32,
    on: bool,
};

/// Whether remote is on. Anything but a readable file that says so is off.
pub fn read(io: Io, daemon_dir: Io.Dir) bool {
    var buf: [file_buffer_size]u8 = undefined;
    const content = daemon_dir.readFile(io, constants.remote_name, &buf) catch |e| {
        if (e != error.FileNotFound) log.warn("cannot read {s}: {t}, remote is off", .{ constants.remote_name, e });
        return false;
    };
    return parse(content) orelse {
        log.warn("{s} is broken, remote is off", .{constants.remote_name});
        return false;
    };
}

/// Stores it for the next start.
pub fn write(io: Io, daemon_dir: Io.Dir, on: bool) !void {
    var buf: [file_buffer_size]u8 = undefined;
    const json = std.fmt.bufPrint(&buf, "{{\"version\":{d},\"on\":{}}}\n", .{ constants.remote_version, on }) catch unreachable; // always fits
    try atomic_file.write(io, daemon_dir, constants.remote_name, json);
}

fn parse(content: []const u8) ?bool {
    var parse_buf: [parse_buffer_size]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&parse_buf);
    const file = std.json.parseFromSliceLeaky(File, fba.allocator(), content, .{}) catch return null;
    return if (file.version == constants.remote_version) file.on else null;
}

test "remote is off until it's stored as on, and off again when the file is broken" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try std.testing.expect(!read(io, tmp.dir));
    try write(io, tmp.dir, true);
    try std.testing.expect(read(io, tmp.dir));
    try write(io, tmp.dir, false);
    try std.testing.expect(!read(io, tmp.dir));
    for ([_][]const u8{ "", "true", "{\"version\":1}", "{\"version\":2,\"on\":true}", "{\"version\":1,\"on\":1}" }) |bad| {
        try tmp.dir.writeFile(io, .{ .sub_path = constants.remote_name, .data = bad });
        try std.testing.expect(!read(io, tmp.dir));
    }
}
