//! `daemon/keys/<name>.json`, one pre-shared key per paired device (see "Keys" in doc/DESIGN.md).

const std = @import("std");
const atomic_file = @import("atomic_file.zig");
const constants = @import("constants.zig");
const pairing = @import("pairing.zig");
const peer_id = @import("peer_id.zig");

const Io = std.Io;

const secureZero = std.crypto.secureZero;
const Sha256 = std.crypto.hash.sha2.Sha256;

/// Length of a stored key.
pub const psk_length = pairing.psk_length;

/// `BadName` is a name that could leave the folder, `BadKey` a file that is not a version 1 key file.
/// `NameTaken` is a rename to a name that has another key.
pub const Error = error{ BadName, BadKey, NameTaken };

/// Names a key without giving it away, see `id`.
pub const Id = [constants.key_id_length]u8;

/// A key and the peer it is for. `deinit` zeroes the key.
pub const Found = struct {
    psk: [psk_length]u8,
    /// Null for a key from before peers had one.
    peer: ?peer_id.Id = null,
    name_buffer: [constants.name_max_bytes]u8 = undefined,
    name_length: u8 = 0,

    /// The peer's name.
    pub fn name(found: *const Found) []const u8 {
        return found.name_buffer[0..found.name_length];
    }

    /// Zeroes the key.
    pub fn deinit(found: *Found) void {
        secureZero(u8, &found.psk);
    }
};

const hex_length = psk_length * 2;
const file_name_max = constants.name_max_bytes + constants.key_extension.len;
const file_buffer_size = 256;
const parse_buffer_size = 512;

const private_file: Io.File.Permissions = if (@hasDecl(Io.File.Permissions, "fromMode")) .fromMode(0o600) else .default_file;
const private_dir: Io.File.Permissions = if (@hasDecl(Io.File.Permissions, "fromMode")) .fromMode(0o700) else .default_dir;

const KeyFile = struct {
    version: u32,
    /// What the peer called itself when it paired.
    name: ?[]const u8 = null,
    id: ?[]const u8 = null,
    psk: []const u8,
};

/// Creates the keys folder in `daemon_dir` if missing (mode 0700 on POSIX) and opens it for listing.
pub fn openDir(io: Io, daemon_dir: Io.Dir) !Io.Dir {
    return daemon_dir.createDirPathOpen(io, constants.keys_dir_name, .{
        .open_options = .{ .iterate = true },
        .permissions = private_dir,
    });
}

/// Writes the key of a peer without an id that calls itself `name`, replacing an earlier one.
pub fn save(io: Io, keys_dir: Io.Dir, name: []const u8, psk: [psk_length]u8) !void {
    return write(io, keys_dir, name, name, null, psk);
}

/// Writes the key of a peer that is called `name` here, through a temp file and a rename, replacing an earlier one.
pub fn savePaired(io: Io, keys_dir: Io.Dir, name: []const u8, paired: *const pairing.Paired) !void {
    return write(io, keys_dir, name, paired.name(), paired.id, paired.psk);
}

/// Puts back what `read` gave for `name`.
pub fn restore(io: Io, keys_dir: Io.Dir, name: []const u8, found: *const Found) !void {
    return write(io, keys_dir, name, if (found.name_length > 0) found.name() else null, found.peer, found.psk);
}

fn write(io: Io, keys_dir: Io.Dir, name: []const u8, own_name: ?[]const u8, peer: ?peer_id.Id, psk: [psk_length]u8) !void {
    var file_name_buf: [file_name_max]u8 = undefined;
    const file_name = try fileName(&file_name_buf, name);
    var hex = std.fmt.bytesToHex(psk, .lower);
    defer secureZero(u8, &hex);
    var buf: [file_buffer_size]u8 = undefined;
    defer secureZero(u8, &buf);
    const peer_hex: ?peer_id.Hex = if (peer) |p| peer_id.toHex(p) else null;
    const key: KeyFile = .{ .version = constants.key_version, .name = own_name, .id = if (peer_hex) |*h| h else null, .psk = &hex };
    var writer: Io.Writer = .fixed(&buf);
    std.json.Stringify.value(key, .{ .emit_null_optional_fields = false }, &writer) catch unreachable;
    writer.writeByte('\n') catch unreachable;
    try atomic_file.writeWithPermissions(io, keys_dir, file_name, writer.buffered(), private_file);
}

/// Reads the key of `name`, null if there is none. A file that is not a valid key is `error.BadKey`.
pub fn load(io: Io, keys_dir: Io.Dir, name: []const u8) !?[psk_length]u8 {
    var found = try read(io, keys_dir, name) orelse return null;
    defer found.deinit();
    return found.psk;
}

/// Like `load`, with the peer's id and the name it called itself, empty when the file has none.
pub fn read(io: Io, keys_dir: Io.Dir, name: []const u8) !?Found {
    var file_name_buf: [file_name_max]u8 = undefined;
    const file_name = try fileName(&file_name_buf, name);
    var buf: [file_buffer_size]u8 = undefined;
    defer secureZero(u8, &buf);
    const content = keys_dir.readFile(io, file_name, &buf) catch |e| switch (e) {
        error.FileNotFound => return null,
        else => return e,
    };
    return try parse(content);
}

/// What the peer now called `name` called itself when it paired. Null without a key, or one from before that
/// was stored.
pub fn ownNameOf(io: Io, keys_dir: Io.Dir, name: []const u8, out: *[constants.name_max_bytes]u8) !?[]const u8 {
    var found = try read(io, keys_dir, name) orelse return null;
    defer found.deinit();
    @memcpy(out[0..found.name_length], found.name());
    return if (found.name_length > 0) out[0..found.name_length] else null;
}

/// Deletes the key of `name`, true if there was one.
pub fn remove(io: Io, keys_dir: Io.Dir, name: []const u8) !bool {
    var file_name_buf: [file_name_max]u8 = undefined;
    const file_name = try fileName(&file_name_buf, name);
    keys_dir.deleteFile(io, file_name) catch |e| switch (e) {
        error.FileNotFound => return false,
        else => return e,
    };
    return true;
}

/// Moves the key of `name` to `to`, false if there is none. Never replaces another key, not even a broken one.
pub fn rename(io: Io, keys_dir: Io.Dir, name: []const u8, to: []const u8) !bool {
    var psk = try load(io, keys_dir, name) orelse return false;
    defer secureZero(u8, &psk);
    if (try load(io, keys_dir, to)) |found| {
        var other = found;
        defer secureZero(u8, &other);
        // Where case doesn't matter in file names, `Phone` finds the key of `phone`.
        if (!std.mem.eql(u8, &psk, &other)) return error.NameTaken;
    }
    var from_buf: [file_name_max]u8 = undefined;
    var to_buf: [file_name_max]u8 = undefined;
    try keys_dir.rename(try fileName(&from_buf, name), keys_dir, try fileName(&to_buf, to), io);
    return true;
}

/// Deletes the key of `name` only if it still is `psk`, true if it was: a peer that unpairs must not take
/// a key with it that a newer pairing stored meanwhile.
pub fn removeIfSame(io: Io, keys_dir: Io.Dir, name: []const u8, psk: [psk_length]u8) !bool {
    var stored = try load(io, keys_dir, name) orelse return false;
    defer secureZero(u8, &stored);
    if (!std.mem.eql(u8, &stored, &psk)) return false;
    return remove(io, keys_dir, name);
}

/// What a host sends in the clear to say which key a session uses. Tells nothing about the key itself.
pub fn id(psk: [psk_length]u8) Id {
    var hash = Sha256.init(.{});
    hash.update(constants.key_id_label);
    hash.update(&psk);
    var digest: [Sha256.digest_length]u8 = undefined;
    hash.final(&digest);
    return digest[0..constants.key_id_length].*;
}

/// Finds the key `wanted` names, null if no stored key has that id. Unreadable key files are skipped.
pub fn find(io: Io, keys_dir: Io.Dir, wanted: Id) !?Found {
    return findWhere(io, keys_dir, wanted, hasKeyId);
}

/// Finds the key of the install `wanted`, whatever it is called here. Null if it isn't paired.
pub fn findPeer(io: Io, keys_dir: Io.Dir, wanted: peer_id.Id) !?Found {
    return findWhere(io, keys_dir, wanted, isPeer);
}

fn hasKeyId(found: *const Found, wanted: Id) bool {
    return std.mem.eql(u8, &id(found.psk), &wanted);
}

fn isPeer(found: *const Found, wanted: peer_id.Id) bool {
    return std.mem.eql(u8, &(found.peer orelse return false), &wanted);
}

/// The first key `matches` takes, with the name the peer has here.
fn findWhere(io: Io, keys_dir: Io.Dir, wanted: anytype, comptime matches: fn (*const Found, @TypeOf(wanted)) bool) !?Found {
    // Connections look at the same time, and listing moves the position of a shared handle.
    var dir = try keys_dir.openDir(io, ".", .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .file) continue;
        const name = std.mem.cutSuffix(u8, entry.name, constants.key_extension) orelse continue;
        var found = (read(io, keys_dir, name) catch continue) orelse continue;
        if (!matches(&found, wanted)) {
            found.deinit();
            continue;
        }
        @memcpy(found.name_buffer[0..name.len], name);
        found.name_length = @intCast(name.len);
        return found;
    }
    return null;
}

/// True if at least one key file exists, the listener runs while one does.
pub fn any(io: Io, keys_dir: Io.Dir) !bool {
    var it = keys_dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .file) continue;
        if (std.mem.endsWith(u8, entry.name, constants.key_extension)) return true;
    }
    return false;
}

fn fileName(buf: *[file_name_max]u8, name: []const u8) Error![]const u8 {
    if (!pairing.validName(name)) return error.BadName;
    return std.fmt.bufPrint(buf, "{s}{s}", .{ name, constants.key_extension }) catch unreachable;
}

/// The name in a key file is the peer's own one, empty when it has none.
fn parse(content: []const u8) !Found {
    var parse_buf: [parse_buffer_size]u8 = undefined;
    defer secureZero(u8, &parse_buf);
    var fba = std.heap.FixedBufferAllocator.init(&parse_buf);
    const key = std.json.parseFromSliceLeaky(KeyFile, fba.allocator(), content, .{}) catch return error.BadKey;
    if (key.version != constants.key_version or key.psk.len != hex_length) return error.BadKey;
    var found: Found = .{ .psk = undefined };
    _ = std.fmt.hexToBytes(&found.psk, key.psk) catch {
        found.deinit();
        return error.BadKey;
    };
    if (key.id) |text| found.peer = peer_id.fromHex(text) orelse {
        found.deinit();
        return error.BadKey;
    };
    const name = key.name orelse return found;
    if (!pairing.validName(name)) {
        found.deinit();
        return error.BadKey;
    }
    @memcpy(found.name_buffer[0..name.len], name);
    found.name_length = @intCast(name.len);
    return found;
}

const test_psk: [psk_length]u8 = blk: {
    var bytes: [psk_length]u8 = undefined;
    for (&bytes, 0..) |*b, i| b.* = @intCast(i * 7 + 1);
    break :blk bytes;
};

fn testDir(tmp: *std.testing.TmpDir) !Io.Dir {
    return openDir(std.testing.io, tmp.dir);
}

test "save then load gives the key back" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    var dir = try testDir(&tmp);
    defer dir.close(io);
    try save(io, dir, "phone", test_psk);
    try std.testing.expectEqualSlices(u8, &test_psk, &(try load(io, dir, "phone")).?);
    var buf: [file_buffer_size]u8 = undefined;
    const content = try dir.readFile(io, "phone.json", &buf);
    try std.testing.expectEqualStrings("{\"version\":1,\"name\":\"phone\",\"psk\":\"01080f161d242b323940474e555c636a71787f868d949ba2a9b0b7bec5ccd3da\"}\n", content);
}

test "save replaces the earlier key" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    var dir = try testDir(&tmp);
    defer dir.close(io);
    const other: [psk_length]u8 = @splat(9);
    try save(io, dir, "phone", test_psk);
    try save(io, dir, "phone", other);
    try std.testing.expectEqualSlices(u8, &other, &(try load(io, dir, "phone")).?);
}

test "load of a missing key is null" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    var dir = try testDir(&tmp);
    defer dir.close(io);
    try std.testing.expectEqual(@as(?[psk_length]u8, null), try load(io, dir, "phone"));
}

test "a name that could leave the folder is refused" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    var dir = try testDir(&tmp);
    defer dir.close(io);
    const bad = [_][]const u8{ "", "../x", "a/b", "a\\b", "local", "a b" };
    for (bad) |name| {
        try std.testing.expectError(error.BadName, save(io, dir, name, test_psk));
        try std.testing.expectError(error.BadName, load(io, dir, name));
        try std.testing.expectError(error.BadName, remove(io, dir, name));
    }
}

test "remove says whether the key existed" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    var dir = try testDir(&tmp);
    defer dir.close(io);
    try save(io, dir, "phone", test_psk);
    try std.testing.expect(try remove(io, dir, "phone"));
    try std.testing.expect(!try remove(io, dir, "phone"));
    try std.testing.expectEqual(@as(?[psk_length]u8, null), try load(io, dir, "phone"));
}

test "rename moves the key, and refuses a name that has another or a broken one" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    var dir = try testDir(&tmp);
    defer dir.close(io);
    try std.testing.expect(!try rename(io, dir, "localhost", "phone"));
    try save(io, dir, "localhost", test_psk);
    try save(io, dir, "nas", @splat(9));
    try dir.writeFile(io, .{ .sub_path = "broken.json", .data = "x" });
    try std.testing.expectError(error.NameTaken, rename(io, dir, "localhost", "nas"));
    try std.testing.expectError(error.BadKey, rename(io, dir, "localhost", "broken"));
    try std.testing.expectError(error.BadName, rename(io, dir, "localhost", "../x"));
    try std.testing.expect(try rename(io, dir, "localhost", "phone"));
    try std.testing.expect(try load(io, dir, "localhost") == null);
    try std.testing.expectEqualSlices(u8, &test_psk, &(try load(io, dir, "phone")).?);
}

test "the name a peer paired under stays through renames" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    var dir = try testDir(&tmp);
    defer dir.close(io);
    var buf: [constants.name_max_bytes]u8 = undefined;
    try std.testing.expectEqual(null, try ownNameOf(io, dir, "localhost", &buf));
    const long: [constants.name_max_bytes]u8 = @splat('x');
    for ([_][]const u8{ "localhost", &long }) |name| {
        try save(io, dir, name, test_psk);
        try std.testing.expect(try rename(io, dir, name, "a"));
        try std.testing.expect(try rename(io, dir, "a", "b"));
        try std.testing.expectEqualStrings(name, (try ownNameOf(io, dir, "b", &buf)).?);
    }
    const old = "{\"version\":1,\"psk\":\"" ++ std.fmt.bytesToHex(@as([psk_length]u8, @splat(1)), .lower) ++ "\"}\n";
    try dir.writeFile(io, .{ .sub_path = "old.json", .data = old });
    try std.testing.expectEqual(null, try ownNameOf(io, dir, "old", &buf));
    try std.testing.expect(try load(io, dir, "old") != null);
}

test "find gives the key with that id and its name" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    var dir = try testDir(&tmp);
    defer dir.close(io);
    const other: [psk_length]u8 = @splat(9);
    try save(io, dir, "phone", test_psk);
    try save(io, dir, "nas.lan", other);
    try dir.writeFile(io, .{ .sub_path = "broken.json", .data = "x" });
    const found = (try find(io, dir, id(other))).?;
    try std.testing.expectEqualStrings("nas.lan", found.name());
    try std.testing.expectEqualSlices(u8, &other, &found.psk);
    try std.testing.expect(try find(io, dir, id(@splat(1))) == null);
}

test "findPeer gives the key of an install under the name it has here, and restore puts one back" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    var dir = try testDir(&tmp);
    defer dir.close(io);
    var paired: pairing.Paired = .{ .psk = test_psk, .id = @splat(3), .name_buffer = @splat('n'), .name_length = constants.name_max_bytes };
    try save(io, dir, "old", @splat(9));
    try savePaired(io, dir, "localhost", &paired);
    _ = try rename(io, dir, "localhost", "phone");
    const found = (try findPeer(io, dir, @splat(3))).?;
    try std.testing.expectEqualStrings("phone", found.name());
    try std.testing.expectEqualSlices(u8, &test_psk, &found.psk);
    try std.testing.expect(try findPeer(io, dir, @splat(4)) == null);

    const before = (try read(io, dir, "phone")).?;
    paired.psk = @splat(8);
    try savePaired(io, dir, "phone", &paired);
    try restore(io, dir, "phone", &before);
    const after = (try read(io, dir, "phone")).?;
    try std.testing.expectEqualStrings(paired.name(), after.name());
    try std.testing.expectEqual(paired.id, after.peer.?);
    try std.testing.expectEqualSlices(u8, &test_psk, &after.psk);
}

test "removeIfSame leaves a key a newer pairing stored" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    var dir = try testDir(&tmp);
    defer dir.close(io);
    try save(io, dir, "phone", test_psk);
    try std.testing.expect(!try removeIfSame(io, dir, "phone", @splat(9)));
    try std.testing.expect(try load(io, dir, "phone") != null);
    try std.testing.expect(try removeIfSame(io, dir, "phone", test_psk));
    try std.testing.expect(!try removeIfSame(io, dir, "phone", test_psk));
}

test "any is true only while a key file exists" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    var dir = try testDir(&tmp);
    defer dir.close(io);
    try std.testing.expect(!try any(io, dir));
    try dir.writeFile(io, .{ .sub_path = "notes.txt", .data = "x" });
    try std.testing.expect(!try any(io, dir));
    try save(io, dir, "phone", test_psk);
    try std.testing.expect(try any(io, dir));
    _ = try remove(io, dir, "phone");
    try std.testing.expect(!try any(io, dir));
}

test "a tampered key file is an error, not null" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    var dir = try testDir(&tmp);
    defer dir.close(io);
    const good_hex = "01080f161d242b323940474e555c636a71787f868d949ba2a9b0b7bec5ccd3da";
    const bad = [_][]const u8{
        "{\"version\":2,\"psk\":\"" ++ good_hex ++ "\"}\n",
        "{\"version\":1,\"psk\":\"" ++ good_hex[2..] ++ "\"}\n",
        "{\"version\":1,\"psk\":\"zz" ++ good_hex[2..] ++ "\"}\n",
        "{\"version\":1,\"id\":\"12\",\"psk\":\"" ++ good_hex ++ "\"}\n",
        "{\"version\":1}\n",
        "not json",
        "",
    };
    for (bad) |content| {
        try dir.writeFile(io, .{ .sub_path = "phone.json", .data = content });
        try std.testing.expectError(error.BadKey, load(io, dir, "phone"));
    }
}

test "the key file is 0600 and the folder 0700 on POSIX" {
    if (!@hasDecl(Io.File.Permissions, "toMode")) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    var dir = try testDir(&tmp);
    defer dir.close(io);
    try save(io, dir, "phone", test_psk);
    try save(io, dir, "phone", test_psk);
    const file_stat = try dir.statFile(io, "phone.json", .{});
    try std.testing.expectEqual(@as(u32, 0o600), file_stat.permissions.toMode() & 0o777);
    const dir_stat = try tmp.dir.statFile(io, constants.keys_dir_name, .{});
    try std.testing.expectEqual(@as(u32, 0o700), dir_stat.permissions.toMode() & 0o777);
}
