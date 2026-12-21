//! `daemon/id.json`, the random id this install tells its peers when pairing, so they know it again whatever
//! its hostname or address is by then (see "Ids" in doc/DESIGN.md).

const std = @import("std");
const atomic_file = @import("atomic_file.zig");
const constants = @import("constants.zig");
const log = @import("log.zig");

const Io = std.Io;

/// Says which install a peer is. Not a secret, and no proof either, that's the key.
pub const Id = [constants.peer_id_length]u8;

/// An id as files have it.
pub const Hex = [constants.peer_id_length * 2]u8;

const file_buffer_size = 256;
const parse_buffer_size = 512;

const File = struct {
    version: u32,
    id: []const u8,
};

/// Reads this install's id from `daemon_dir`. Makes one if there is none, or none that can be read.
pub fn own(io: Io, daemon_dir: Io.Dir) !Id {
    var buf: [file_buffer_size]u8 = undefined;
    if (daemon_dir.readFile(io, constants.id_name, &buf)) |content| {
        if (parseFile(content)) |id| return id;
        log.warn("{s} is broken, making a new id", .{constants.id_name});
    } else |e| switch (e) {
        error.FileNotFound => {},
        else => return e,
    }
    var id: Id = undefined;
    io.random(&id);
    const json = std.fmt.bufPrint(&buf, "{{\"version\":{d},\"id\":\"{s}\"}}\n", .{ constants.id_version, toHex(id) }) catch unreachable;
    try atomic_file.write(io, daemon_dir, constants.id_name, json);
    return id;
}

/// `id` in lowercase hex.
pub fn toHex(id: Id) Hex {
    return std.fmt.bytesToHex(id, .lower);
}

/// The id `text` spells, null if it isn't one.
pub fn fromHex(text: []const u8) ?Id {
    if (text.len != @typeInfo(Hex).array.len) return null;
    var id: Id = undefined;
    _ = std.fmt.hexToBytes(&id, text) catch return null;
    return id;
}

fn parseFile(content: []const u8) ?Id {
    var parse_buf: [parse_buffer_size]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&parse_buf);
    const file = std.json.parseFromSliceLeaky(File, fba.allocator(), content, .{}) catch return null;
    if (file.version != constants.id_version) return null;
    return fromHex(file.id);
}

test "the id stays, and two installs have different ones" {
    const io = std.testing.io;
    var one = std.testing.tmpDir(.{});
    defer one.cleanup();
    var two = std.testing.tmpDir(.{});
    defer two.cleanup();
    const id = try own(io, one.dir);
    try std.testing.expectEqual(id, try own(io, one.dir));
    try std.testing.expect(!std.mem.eql(u8, &id, &try own(io, two.dir)));
}

test "a broken file gets a new id, which stays" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_][]const u8{ "", "x", "{\"version\":1,\"id\":\"12\"}", "{\"version\":2,\"id\":\"000102030405060708090a0b0c0d0e0f\"}" }) |bad| {
        try tmp.dir.writeFile(io, .{ .sub_path = constants.id_name, .data = bad });
        const id = try own(io, tmp.dir);
        try std.testing.expectEqual(id, try own(io, tmp.dir));
    }
}

test "hex goes both ways" {
    const id: Id = @splat(0xa7);
    try std.testing.expectEqual(id, fromHex(&toHex(id)).?);
    try std.testing.expectEqual(null, fromHex("a7"));
    try std.testing.expectEqual(null, fromHex(&@as(Hex, @splat('z'))));
}
