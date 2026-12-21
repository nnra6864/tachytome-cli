//! A file arriving from the peer, hashed as it comes. It survives a dropped connection: the peer goes on at
//! `received`.

const std = @import("std");

const Incoming = @This();
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Blake3 = std.crypto.hash.Blake3;

gpa: Allocator,
path: []u8,
size: u64,
received: u64 = 0,
hasher: Blake3 = .init(.{}),

/// Expects `size` bytes for `path`, a file that is there is replaced by the first of them.
pub fn init(gpa: Allocator, path: []const u8, size: u64) Allocator.Error!Incoming {
    return .{ .gpa = gpa, .path = try gpa.dupe(u8, path), .size = size };
}

/// Frees the path, the file stays.
pub fn deinit(in: *Incoming) void {
    in.gpa.free(in.path);
    in.* = undefined;
}

/// Writes the chunk that comes next.
pub fn write(in: *Incoming, io: Io, offset: u64, data: []const u8) !void {
    if (offset != in.received) return error.BadOffset;
    if (data.len > in.size - in.received) return error.TooLong;
    const file = try in.open(io);
    defer file.close(io);
    try file.writePositionalAll(io, data, offset);
    in.hasher.update(data);
    in.received += data.len;
}

/// Checks that everything arrived and that its hash is `hash`, in hex.
pub fn finish(in: *Incoming, io: Io, hash: []const u8) !void {
    if (in.received != in.size) return error.TooShort;
    var own: [Blake3.digest_length]u8 = undefined;
    in.hasher.final(&own);
    if (!std.ascii.eqlIgnoreCase(&std.fmt.bytesToHex(own, .lower), hash)) return error.WrongHash;
    if (in.size == 0) (try in.open(io)).close(io);
}

/// Only the start creates the file, so a chunk that comes late can't bring back a deleted one.
fn open(in: *const Incoming, io: Io) !Io.File {
    if (in.received == 0) return Io.Dir.cwd().createFile(io, in.path, .{});
    return Io.Dir.cwd().openFile(io, in.path, .{ .mode = .write_only });
}

test "chunks out of place, too much data and a wrong hash are refused" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(dir);
    const path = try Io.Dir.path.join(gpa, &.{ dir, "f" });
    defer gpa.free(path);
    var in = try init(gpa, path, 4);
    defer in.deinit();
    try std.testing.expectError(error.BadOffset, in.write(io, 1, "a"));
    try std.testing.expectError(error.TooLong, in.write(io, 0, "abcde"));
    try in.write(io, 0, "ab");
    try std.testing.expectError(error.BadOffset, in.write(io, 0, "ab"));
    try std.testing.expectError(error.TooShort, in.finish(io, ""));
    try in.write(io, 2, "cd");
    try std.testing.expectError(error.WrongHash, in.finish(io, "00"));
}
