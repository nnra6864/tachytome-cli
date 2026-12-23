//! The small files that keep one thing on or off over restarts: `remote.json`, `farm.json` and `pause.json` in
//! the daemon folder. The daemon writes them, the command that switches it does too while none runs.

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

/// Whether the file `name` says on. Anything but a readable file that says so is off.
pub fn read(io: Io, daemon_dir: Io.Dir, name: []const u8) bool {
    var buf: [file_buffer_size]u8 = undefined;
    const content = daemon_dir.readFile(io, name, &buf) catch |e| {
        if (e != error.FileNotFound) log.warn("cannot read {s}: {t}, taken as off", .{ name, e });
        return false;
    };
    return parse(content) orelse {
        log.warn("{s} is broken, taken as off", .{name});
        return false;
    };
}

/// Stores it for the next start.
pub fn write(io: Io, daemon_dir: Io.Dir, name: []const u8, on: bool) !void {
    var buf: [file_buffer_size]u8 = undefined;
    const json = std.fmt.bufPrint(&buf, "{{\"version\":{d},\"on\":{}}}\n", .{ constants.switch_version, on }) catch unreachable; // always fits
    try atomic_file.write(io, daemon_dir, name, json);
}

fn parse(content: []const u8) ?bool {
    var parse_buf: [parse_buffer_size]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&parse_buf);
    const file = std.json.parseFromSliceLeaky(File, fba.allocator(), content, .{}) catch return null;
    return if (file.version == constants.switch_version) file.on else null;
}

test "a switch is off until it's stored as on, and off again when the file is broken" {
    const io = std.testing.io;
    const name = constants.remote_name;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try std.testing.expect(!read(io, tmp.dir, name));
    try write(io, tmp.dir, name, true);
    try std.testing.expect(read(io, tmp.dir, name));
    try std.testing.expect(!read(io, tmp.dir, constants.pause_name));
    try write(io, tmp.dir, name, false);
    try std.testing.expect(!read(io, tmp.dir, name));
    for ([_][]const u8{ "", "true", "{\"version\":1}", "{\"version\":2,\"on\":true}", "{\"version\":1,\"on\":1}" }) |bad| {
        try tmp.dir.writeFile(io, .{ .sub_path = name, .data = bad });
        try std.testing.expect(!read(io, tmp.dir, name));
    }
}
