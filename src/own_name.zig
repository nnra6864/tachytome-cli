//! This device's name for pairing, made from its hostname (see "Pairing" in doc/DESIGN.md).

const std = @import("std");
const builtin = @import("builtin");
const constants = @import("constants.zig");
const pairing = @import("pairing.zig");

const fallback_name = "device";
const local_replacement = "local-device";

/// Turns `hostname` into a name `pairing.validName` accepts, the result lives in `buf`.
/// A hostname that is `local` gives `local-device`.
pub fn ownName(buf: *[constants.name_max_bytes]u8, hostname: []const u8) []const u8 {
    const len = @min(hostname.len, buf.len);
    for (hostname[0..len], buf[0..len]) |c, *out| {
        out.* = if (std.ascii.isAlphanumeric(c) or c == '.' or c == '_' or c == '-') c else '-';
    }
    const name = buf[0..len];
    if (name.len == 0) return copyInto(buf, fallback_name);
    if (std.mem.eql(u8, name, constants.local_device_name)) return copyInto(buf, local_replacement);
    return name;
}

/// Reads the machine's hostname and gives its own name. POSIX asks the OS, Windows has no std call
/// for it, so it takes `COMPUTERNAME` from `environ_map`.
pub fn read(buf: *[constants.name_max_bytes]u8, environ_map: *const std.process.Environ.Map) []const u8 {
    if (builtin.os.tag == .windows) {
        return ownName(buf, environ_map.get("COMPUTERNAME") orelse "");
    }
    var host_buf: [std.posix.HOST_NAME_MAX]u8 = undefined;
    const hostname = std.posix.gethostname(&host_buf) catch "";
    return ownName(buf, hostname);
}

fn copyInto(buf: *[constants.name_max_bytes]u8, text: []const u8) []const u8 {
    @memcpy(buf[0..text.len], text);
    return buf[0..text.len];
}

test "characters outside letters, digits and . _ - become dashes" {
    var buf: [constants.name_max_bytes]u8 = undefined;
    try std.testing.expectEqualStrings("my-laptop", ownName(&buf, "my laptop"));
    try std.testing.expectEqualStrings("a.b_c-d", ownName(&buf, "a.b_c-d"));
    try std.testing.expectEqualStrings("caf--bar", ownName(&buf, "caf\xc3\xa9bar"));
}

test "long names are cut to 63 bytes" {
    var buf: [constants.name_max_bytes]u8 = undefined;
    const long: [100]u8 = @splat('a');
    try std.testing.expectEqual(@as(usize, 63), ownName(&buf, &long).len);
}

test "an empty hostname gives device and local gives local-device" {
    var buf: [constants.name_max_bytes]u8 = undefined;
    try std.testing.expectEqualStrings("device", ownName(&buf, ""));
    try std.testing.expectEqualStrings("local-device", ownName(&buf, "local"));
    try std.testing.expectEqualStrings("Local", ownName(&buf, "Local"));
}

test "the result always passes validName" {
    var buf: [constants.name_max_bytes]u8 = undefined;
    const long: [200]u8 = @splat('x');
    const samples = [_][]const u8{ "", "local", "a b", "\xff\xfe", &long, "\n", "local ", "ok.name" };
    for (samples) |sample| try std.testing.expect(pairing.validName(ownName(&buf, sample)));
}
