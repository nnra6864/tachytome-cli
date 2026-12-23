//! `daemon/pairing.json`, the file Tachytome reads to show a pairing window and the last attempt
//! (see "pairing.json" in doc/DESIGN.md).

const std = @import("std");
const atomic_file = @import("atomic_file.zig");
const constants = @import("constants.zig");

const Io = std.Io;

/// Large enough for the longest name and address.
pub const buffer_size = 4096;

/// Why an attempt failed. `off` is remote turned off here. `name_taken` did not really: the key is there, but its name has another, see `Taken`.
pub const Error = enum { unreachable_host, too_old, too_new, not_open, busy, wrong_code, name_taken, declined, expired, lost, off, failed };

/// What the terminal says about the `error` of an attempt.
pub fn describe(reason: []const u8) []const u8 {
    return switch (std.meta.stringToEnum(Error, reason) orelse return reason) {
        .off => "remote is off, turn it on with: tachytome remote on",
        .too_old => "its tachytome is too old for this one, update it there",
        .too_new => "its tachytome is too new for this one, update this one with: tachytome update",
        else => reason,
    };
}

/// A pairing request both users are being asked about. `address` is null for one that came in.
pub const Request = struct {
    id: []const u8,
    name: []const u8,
    address: ?[]const u8,
    number: []const u8,
    until: i64,
    incoming: bool,
    answered: bool,
};

/// A device that paired under a name that has a key already, until Tachytome says what to do with it.
pub const Taken = struct {
    name: []const u8,
    address: []const u8,
};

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
    request: ?Request,
    taken: ?Taken,
    last: ?JsonLast,
};

/// Formats the file into `buf`, one line with a newline.
pub fn format(buf: []u8, window: ?Window, request: ?Request, taken: ?Taken, last: ?Last) ![]const u8 {
    const json: Json = .{
        .version = constants.pairing_version,
        .code = if (window) |w| w.code else null,
        .until = if (window) |w| w.until else null,
        .request = request,
        .taken = taken,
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
pub fn write(io: Io, dir: Io.Dir, window: ?Window, request: ?Request, taken: ?Taken, last: ?Last) !void {
    var buf: [buffer_size]u8 = undefined;
    defer std.crypto.secureZero(u8, &buf);
    const json = try format(&buf, window, request, taken, last);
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
        "{\"version\":1,\"code\":null,\"until\":null,\"request\":null,\"taken\":null,\"last\":null}\n",
        try format(&buf, null, null, null, null),
    );
}

test "an open window" {
    var buf: [buffer_size]u8 = undefined;
    try std.testing.expectEqualStrings(
        "{\"version\":1,\"code\":\"042917\",\"until\":1700000120,\"request\":null,\"taken\":null,\"last\":null}\n",
        try format(&buf, .{ .code = "042917", .until = 1_700_000_120 }, null, null, null),
    );
}

test "a failed host attempt names the error" {
    var buf: [buffer_size]u8 = undefined;
    try std.testing.expectEqualStrings(
        "{\"version\":1,\"code\":null,\"until\":null,\"request\":null,\"taken\":null,\"last\":{\"at\":1700000050,\"name\":\"phone\",\"address\":\"192.168.1.20:23800\",\"ok\":false,\"error\":\"wrong_code\"}}\n",
        try format(&buf, null, null, null, .{ .at = 1_700_000_050, .name = "phone", .address = "192.168.1.20:23800", .ok = false, .error_kind = .wrong_code }),
    );
}

test "a device side success has no address and no error" {
    var buf: [buffer_size]u8 = undefined;
    try std.testing.expectEqualStrings(
        "{\"version\":1,\"code\":null,\"until\":null,\"request\":null,\"taken\":null,\"last\":{\"at\":1700000060,\"name\":\"desktop\",\"address\":null,\"ok\":true,\"error\":null}}\n",
        try format(&buf, null, null, null, .{ .at = 1_700_000_060, .name = "desktop", .address = null, .ok = true, .error_kind = null }),
    );
}

test "unreachable is spelled as the file documents it and quotes are escaped" {
    var buf: [buffer_size]u8 = undefined;
    const json = try format(&buf, null, null, null, .{ .at = 1, .name = "a\"b", .address = "x", .ok = false, .error_kind = .unreachable_host });
    try std.testing.expect(std.mem.indexOf(u8, json, "\"error\":\"unreachable\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"name\":\"a\\\"b\"") != null);
}

test "a taken name says which device waits, and the longest ones fit" {
    var buf: [buffer_size]u8 = undefined;
    try std.testing.expectEqualStrings(
        "{\"version\":1,\"code\":null,\"until\":null,\"request\":null,\"taken\":{\"name\":\"localhost\",\"address\":\"10.0.0.7\"},\"last\":null}\n",
        try format(&buf, null, null, .{ .name = "localhost", .address = "10.0.0.7" }, null),
    );
    const name: [constants.name_max_bytes]u8 = @splat('n');
    const address: [constants.address_max_bytes]u8 = @splat('"');
    const request: Request = .{ .id = "0123456789abcdef", .name = &name, .address = &address, .number = "123456", .until = 1_700_000_120, .incoming = false, .answered = false };
    _ = try format(&buf, .{ .code = "042917", .until = 1_700_000_120 }, request, .{ .name = &name, .address = &address }, .{ .at = 1_700_000_120, .name = &name, .address = &address, .ok = false, .error_kind = .name_taken });
}

test "a request that came in" {
    var buf: [buffer_size]u8 = undefined;
    try std.testing.expectEqualStrings(
        "{\"version\":1,\"code\":null,\"until\":null,\"request\":{\"id\":\"0123456789abcdef\",\"name\":\"desktop\",\"address\":null,\"number\":\"004217\",\"until\":1700000120,\"incoming\":true,\"answered\":false},\"taken\":null,\"last\":null}\n",
        try format(&buf, null, .{ .id = "0123456789abcdef", .name = "desktop", .address = null, .number = "004217", .until = 1_700_000_120, .incoming = true, .answered = false }, null, null),
    );
}

test "write replaces the file" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    try write(io, tmp.dir, .{ .code = "111111", .until = 5 }, null, null, null);
    try write(io, tmp.dir, null, null, null, null);
    var buf: [buffer_size]u8 = undefined;
    const content = try tmp.dir.readFile(io, constants.pairing_name, &buf);
    try std.testing.expectEqualStrings("{\"version\":1,\"code\":null,\"until\":null,\"request\":null,\"taken\":null,\"last\":null}\n", content);
}

test "versions that don't go together say which side to update" {
    try std.testing.expect(std.mem.find(u8, describe("too_old"), "update it there") != null);
    try std.testing.expect(std.mem.find(u8, describe("too_new"), "tachytome update") != null);
    try std.testing.expectEqualStrings("busy", describe("busy"));
    try std.testing.expectEqualStrings("from the future", describe("from the future"));
}
