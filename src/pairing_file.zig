//! `daemon/pairing.json`, the file Tachytome reads to show a pairing window and the last attempt
//! (see "pairing.json" in doc/DESIGN.md).

const std = @import("std");
const atomic_file = @import("atomic_file.zig");
const constants = @import("constants.zig");

const Io = std.Io;

/// Large enough for the longest name and address.
pub const buffer_size = 1024;

/// Why an attempt failed.
pub const Error = enum { unreachable_host, version, not_open, busy, wrong_code, failed };

/// The latest pairing attempt of either side. `address` is null on the device side,
/// `error_kind` is null when `ok`.
pub const Last = struct {
    at: i64,
    name: []const u8,
    address: ?[]const u8,
    ok: bool,
    error_kind: ?Error,
};

/// An open window's code and its end in unix seconds, null when closed.
pub const Window = struct {
    code: []const u8,
    until: i64,
};

const JsonLast = struct {
    at: i64,
    name: []const u8,
    address: ?[]const u8,
    ok: bool,
    @"error": ?[]const u8,
};

const Json = struct {
    version: u32,
    code: ?[]const u8,
    until: ?i64,
    last: ?JsonLast,
};

/// Formats the file into `buf`, one line with a newline.
pub fn format(buf: []u8, window: ?Window, last: ?Last) ![]const u8 {
    const json: Json = .{
        .version = constants.pairing_version,
        .code = if (window) |w| w.code else null,
        .until = if (window) |w| w.until else null,
        .last = if (last) |l| .{
            .at = l.at,
            .name = l.name,
            .address = l.address,
            .ok = l.ok,
            .@"error" = if (l.error_kind) |e| errorText(e) else null,
        } else null,
    };
    var writer = Io.Writer.fixed(buf);
    try std.json.Stringify.value(json, .{}, &writer);
    try writer.writeByte('\n');
    return writer.buffered();
}

/// Writes the file through a temp file and a rename, so a reader never sees half of it.
pub fn write(io: Io, dir: Io.Dir, window: ?Window, last: ?Last) !void {
    var buf: [buffer_size]u8 = undefined;
    defer std.crypto.secureZero(u8, &buf);
    const json = try format(&buf, window, last);
    try atomic_file.write(io, dir, constants.pairing_name, json);
}

/// Removes the file, a missing file is fine.
pub fn remove(io: Io, dir: Io.Dir) !void {
    dir.deleteFile(io, constants.pairing_name) catch |e| switch (e) {
        error.FileNotFound => {},
        else => return e,
    };
}

fn errorText(kind: Error) []const u8 {
    return switch (kind) {
        .unreachable_host => "unreachable",
        else => @tagName(kind),
    };
}

test "a closed window with no attempt" {
    var buf: [buffer_size]u8 = undefined;
    try std.testing.expectEqualStrings(
        "{\"version\":1,\"code\":null,\"until\":null,\"last\":null}\n",
        try format(&buf, null, null),
    );
}

test "an open window" {
    var buf: [buffer_size]u8 = undefined;
    try std.testing.expectEqualStrings(
        "{\"version\":1,\"code\":\"042917\",\"until\":1700000120,\"last\":null}\n",
        try format(&buf, .{ .code = "042917", .until = 1_700_000_120 }, null),
    );
}

test "a failed host attempt names the error" {
    var buf: [buffer_size]u8 = undefined;
    try std.testing.expectEqualStrings(
        "{\"version\":1,\"code\":null,\"until\":null,\"last\":{\"at\":1700000050,\"name\":\"phone\",\"address\":\"192.168.1.20:23800\",\"ok\":false,\"error\":\"wrong_code\"}}\n",
        try format(&buf, null, .{ .at = 1_700_000_050, .name = "phone", .address = "192.168.1.20:23800", .ok = false, .error_kind = .wrong_code }),
    );
}

test "a device side success has no address and no error" {
    var buf: [buffer_size]u8 = undefined;
    try std.testing.expectEqualStrings(
        "{\"version\":1,\"code\":null,\"until\":null,\"last\":{\"at\":1700000060,\"name\":\"desktop\",\"address\":null,\"ok\":true,\"error\":null}}\n",
        try format(&buf, null, .{ .at = 1_700_000_060, .name = "desktop", .address = null, .ok = true, .error_kind = null }),
    );
}

test "unreachable is spelled as the file documents it and quotes are escaped" {
    var buf: [buffer_size]u8 = undefined;
    const json = try format(&buf, null, .{ .at = 1, .name = "a\"b", .address = "x", .ok = false, .error_kind = .unreachable_host });
    try std.testing.expect(std.mem.indexOf(u8, json, "\"error\":\"unreachable\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"name\":\"a\\\"b\"") != null);
}

test "write replaces the file" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    try write(io, tmp.dir, .{ .code = "111111", .until = 5 }, null);
    try write(io, tmp.dir, null, null);
    var buf: [buffer_size]u8 = undefined;
    const content = try tmp.dir.readFile(io, constants.pairing_name, &buf);
    try std.testing.expectEqualStrings("{\"version\":1,\"code\":null,\"until\":null,\"last\":null}\n", content);
}
