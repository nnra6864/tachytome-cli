//! `tachytome update`: replaces this program with the newest release that goes with the same Tachytome (see
//! "Updating" in doc/DESIGN.md). curl does the downloads, as it does for Tachytome and its installers.

const std = @import("std");
const builtin = @import("builtin");
const constants = @import("constants.zig");
const Forge = @import("Forge.zig");
const pair_command = @import("pair_command.zig");
const root = @import("root.zig");
const source = @import("source.zig");
const state_dir = @import("state_dir.zig");
const version = @import("version.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;
const Sha256 = std.crypto.hash.sha2.Sha256;

const failed_exit_code: u8 = 1;
const text_max_bytes = 4 * 1024 * 1024;
const read_buffer_size = 64 * 1024;
const old_ext = ".old";
const is_windows = builtin.os.tag == .windows;
const place_script = "cp \"$1\" \"$2.new\" && chmod 755 \"$2.new\" && mv -f \"$2.new\" \"$2\"";

/// Runs the command, returns the exit code. `address` is kept for the next time once releases were found there,
/// without one the last is used.
pub fn run(init: std.process.Init, address: ?[]const u8) !u8 {
    // Everything here lives until the command ends.
    const arena = init.arena.allocator();
    const io = init.io;
    if (init.environ_map.get(constants.container_env) != null) {
        try say(io, arena, "It runs in a container, get the new source there and build it again: podman compose up -d --build\n", .{});
        return failed_exit_code;
    }
    const state = try state_dir.resolve(arena, builtin.os.tag, init.environ_map);
    const daemon_path = try Io.Dir.path.join(arena, &.{ state, constants.daemon_dir_name });
    try Io.Dir.cwd().createDirPath(io, daemon_path);
    var dir = try Io.Dir.cwd().openDir(io, daemon_path, .{ .iterate = true });
    defer dir.close(io);
    try state_dir.makePrivate(io, dir);

    const stored = try source.read(io, arena, dir);
    const forge = Forge.parse(address orelse stored orelse constants.default_source) orelse {
        try say(io, arena, "Not an http address: {s}\n", .{address orelse stored.?});
        return failed_exit_code;
    };
    var web: Web = .{ .io = io, .arena = arena };
    const found = try findTags(&web, forge);
    const newest = (if (found) |f| version.pick(version.current, f.tags, null) else null) orelse {
        try say(io, arena, "No release at {s}{s}{s}\n", .{ forge.url, if (web.problem.len > 0) ", " else "", web.problem });
        return failed_exit_code;
    };
    if (stored == null or !std.mem.eql(u8, stored.?, forge.url)) try source.write(io, dir, forge.url);
    if (!version.isNewer(newest, version.current)) {
        try say(io, arena, "Up to date, {s} is the newest at {s}\n", .{ version.current, forge.url });
        return 0;
    }
    const name = assetName() orelse {
        try say(io, arena, "There are no builds for this machine\n", .{});
        return failed_exit_code;
    };
    const release = (try findBuilt(&web, forge, found.?)) orelse {
        if (web.is_missing) {
            try say(io, arena, "{s} has no files yet, they're probably still being built, try again in a few minutes\n", .{newest});
        } else {
            try say(io, arena, "Couldn't download it, {s}\n", .{web.problem});
        }
        return failed_exit_code;
    };
    if (!std.mem.eql(u8, release.tag, newest)) try say(io, arena, "{s} has no files yet, {s} is the newest that does\n", .{ newest, release.tag });
    try say(io, arena, "{s} -> {s} from {s}\n", .{ version.current, release.tag, forge.url });
    if (!try isWanted(io, arena)) return 0;

    defer dir.deleteFile(io, constants.update_name) catch {}; // never downloaded
    const new_path = try Io.Dir.path.join(arena, &.{ daemon_path, constants.update_name });
    if (!try web.file(try forge.fileUrl(arena, found.?.kind, release.tag, name), new_path)) {
        try say(io, arena, "Couldn't download it, {s}\n", .{web.problem});
        return failed_exit_code;
    }
    const expected = hashOf(release.sums, name);
    if (expected == null or !std.mem.eql(u8, &expected.?, &try hashFile(io, dir, constants.update_name))) {
        try say(io, arena, "It doesn't match SHA256SUMS, not updated\n", .{});
        return failed_exit_code;
    }
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const own_path = path_buf[0..try std.process.executablePath(io, &path_buf)];
    place(io, arena, new_path, own_path) catch |e| {
        try say(io, arena, "Can't replace {s}: {t}{s}\n", .{ own_path, e, if (is_windows and e == error.AccessDenied) ", run it as admin" else "" });
        return failed_exit_code;
    };
    try say(io, arena, "Updated to {s}\n", .{release.tag});
    if (pair_command.daemonRuns(io, arena, dir)) try say(io, arena, "The running daemon stays the old one until it restarts\n", .{});
    return 0;
}

const Tags = struct { kind: Forge.Kind, tags: []const []const u8 };

fn findTags(web: *Web, forge: Forge) !?Tags {
    var first_problem: []const u8 = "";
    for (forge.kinds()) |kind| {
        web.problem = "";
        if (try web.text(try forge.tagsUrl(web.arena, kind))) |text| if (parseTags(web.arena, text)) |tags| {
            return .{ .kind = kind, .tags = tags };
        };
        // The likeliest kind is tried first, the others mostly fail because it isn't one.
        if (first_problem.len == 0) first_problem = web.problem;
    }
    web.problem = first_problem;
    return null;
}

/// `sums` is the text of `SHA256SUMS`.
const Release = struct { tag: []const u8, sums: []const u8 };

/// The newest release with files that is newer than this program. A tag is there minutes before its files, and
/// `SHA256SUMS` is the last of them. On null `web.is_missing` says whether the files were missing.
fn findBuilt(web: *Web, forge: Forge, found: Tags) !?Release {
    var before: ?[]const u8 = null;
    while (version.pick(version.current, found.tags, before)) |tag| : (before = tag) {
        if (!version.isNewer(tag, version.current)) break;
        if (try web.text(try forge.fileUrl(web.arena, found.kind, tag, "SHA256SUMS"))) |sums| return .{ .tag = tag, .sums = sums };
        if (!web.is_missing) break;
    }
    return null;
}

/// The names in a forge's JSON list of tags, null when it isn't one. `arena` keeps them.
fn parseTags(arena: Allocator, text: []const u8) ?[]const []const u8 {
    const Tag = struct { name: []const u8 };
    const tags = std.json.parseFromSliceLeaky([]const Tag, arena, text, .{ .ignore_unknown_fields = true }) catch return null;
    const names = arena.alloc([]const u8, tags.len) catch return null;
    for (names, tags) |*name, tag| name.* = tag.name;
    return names;
}

/// Name of the release file for this machine, null when releases have none.
fn assetName() ?[]const u8 {
    const has_os = switch (builtin.os.tag) {
        .linux, .macos, .windows => true,
        else => false,
    };
    const has_arch = switch (builtin.cpu.arch) {
        .x86_64, .aarch64 => true,
        else => false,
    };
    if (!has_os or !has_arch) return null;
    return "tachytome-" ++ @tagName(builtin.os.tag) ++ "-" ++ @tagName(builtin.cpu.arch) ++ if (is_windows) ".exe" else "";
}

const Hash = [Sha256.digest_length]u8;

/// The hash of `name` in the text of `SHA256SUMS`.
fn hashOf(sums: []const u8, name: []const u8) ?Hash {
    var lines = std.mem.tokenizeAny(u8, sums, "\r\n");
    while (lines.next()) |line| {
        var parts = std.mem.tokenizeScalar(u8, line, ' ');
        const hex = parts.next() orelse continue;
        const file = parts.next() orelse continue;
        if (!std.mem.eql(u8, std.mem.cutPrefix(u8, file, "*") orelse file, name)) continue;
        var hash: Hash = undefined;
        if (hex.len != hash.len * 2) return null;
        _ = std.fmt.hexToBytes(&hash, hex) catch return null;
        return hash;
    }
    return null;
}

fn hashFile(io: Io, dir: Io.Dir, name: []const u8) !Hash {
    const file = try dir.openFile(io, name, .{});
    defer file.close(io);
    var hasher = Sha256.init(.{});
    var buf: [read_buffer_size]u8 = undefined;
    var pos: u64 = 0;
    while (true) {
        const len = try file.readPositionalAll(io, &buf, pos);
        hasher.update(buf[0..len]);
        pos += len;
        if (len < buf.len) return hasher.finalResult();
    }
}

/// Puts `new_path` where this program is. A daemon that runs keeps the old file until it ends.
fn place(io: Io, arena: Allocator, new_path: []const u8, own_path: []const u8) !void {
    const cwd = Io.Dir.cwd();
    if (is_windows) {
        // A program that runs can be renamed there, but not replaced.
        const old_path = try std.mem.concat(arena, u8, &.{ own_path, old_ext });
        cwd.deleteFile(io, old_path) catch |e| if (e != error.FileNotFound) return e;
        try cwd.rename(own_path, cwd, old_path, io);
        cwd.copyFile(new_path, cwd, own_path, io, .{}) catch |e| {
            try cwd.rename(old_path, cwd, own_path, io);
            return e;
        };
        return;
    }
    cwd.copyFile(new_path, cwd, own_path, io, .{ .permissions = .executable_file }) catch |e| switch (e) {
        error.AccessDenied, error.PermissionDenied => {
            try say(io, arena, "{s} needs root\n", .{own_path});
            if (!root.run(io, place_script, &.{ new_path, own_path })) return e;
        },
        else => return e,
    };
}

/// Asks at a terminal. In a script, and on Windows where the shell keeps the keyboard, running it is the answer.
fn isWanted(io: Io, arena: Allocator) !bool {
    if (is_windows or !try Io.File.stdin().isTty(io)) return true;
    var buffer: [128]u8 = undefined;
    var reader = Io.File.stdin().readerStreaming(io, &buffer);
    while (true) {
        try say(io, arena, "Update? (Y/n)\n", .{});
        const line = (reader.interface.takeDelimiter('\n') catch return false) orelse return false;
        if (wantsUpdate(line)) |is_wanted| return is_wanted;
    }
}

/// What a typed line answers, Enter alone is yes. Null asks again.
fn wantsUpdate(line: []const u8) ?bool {
    if (std.mem.trim(u8, line, " \t\r").len == 0) return true;
    return switch (pair_command.parseAnswer(line)) {
        .yes => true,
        .no => false,
        .none => null,
    };
}

/// Runs curl. After something failed `problem` says why, and `is_missing` whether `text` got a 404.
const Web = struct {
    io: Io,
    arena: Allocator,
    problem: []const u8 = "",
    is_missing: bool = false,

    /// What `%{http_code}` always prints, e.g. 200, or 000 without an answer.
    const code_len = 3;

    fn text(web: *Web, url: []const u8) !?[]const u8 {
        web.is_missing = false;
        const result = try web.curl(&.{ "curl", "-fsSL", "--connect-timeout", "15", "-w", "%{http_code}", url }) orelse return null;
        const body_len = result.stdout.len -| code_len;
        if (result.term.success()) return result.stdout[0..body_len];
        web.is_missing = std.mem.eql(u8, result.stdout[body_len..], "404");
        return null;
    }

    fn file(web: *Web, url: []const u8, path: []const u8) !bool {
        const result = try web.curl(&.{ "curl", "-fsSL", "--connect-timeout", "15", "-o", path, url }) orelse return false;
        return result.term.success();
    }

    /// Null when curl didn't run.
    fn curl(web: *Web, argv: []const []const u8) !?std.process.RunResult {
        const result = std.process.run(web.arena, web.io, .{ .argv = argv, .stdout_limit = .limited(text_max_bytes) }) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.FileNotFound => {
                web.problem = "curl isn't installed";
                return null;
            },
            else => {
                web.problem = @errorName(e);
                return null;
            },
        };
        if (!result.term.success()) web.problem = std.mem.trim(u8, result.stderr, " \r\n");
        return result;
    }
};

fn say(io: Io, arena: Allocator, comptime fmt: []const u8, args: anytype) !void {
    try Io.File.stdout().writeStreamingAll(io, try std.fmt.allocPrint(arena, fmt, args));
}

test "a file's hash is read from SHA256SUMS, with and without the binary mark" {
    const hex: [64]u8 = @splat('a');
    const sums = "00  other\n" ++ hex ++ "  tachytome-linux-x86_64\r\n" ++ hex ++ " *win.exe\nabcd  short\n";
    const expected: Hash = @splat(0xaa);
    try std.testing.expectEqual(expected, hashOf(sums, "tachytome-linux-x86_64").?);
    try std.testing.expectEqual(expected, hashOf(sums, "win.exe").?);
    try std.testing.expectEqual(null, hashOf(sums, "short"));
    try std.testing.expectEqual(null, hashOf(sums, "tachytome-linux"));
}

test "Enter alone updates, anything unclear asks again" {
    try std.testing.expectEqual(true, wantsUpdate(""));
    try std.testing.expectEqual(true, wantsUpdate("\r"));
    try std.testing.expectEqual(true, wantsUpdate("y"));
    try std.testing.expectEqual(false, wantsUpdate("n"));
    try std.testing.expectEqual(null, wantsUpdate("what"));
}

test "tags are read from a forge's list, an error page has none" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const tags = parseTags(arena.allocator(), "[{\"name\":\"3.0.0\",\"commit\":{\"sha\":\"x\"}},{\"name\":\"0.0.1\"}]").?;
    try std.testing.expectEqual(2, tags.len);
    try std.testing.expectEqualStrings("3.0.0", tags[0]);
    try std.testing.expect(parseTags(arena.allocator(), "{\"message\":\"404\"}") == null);
    try std.testing.expect(parseTags(arena.allocator(), "<html>") == null);
}

test "a file is hashed whole" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const data: [read_buffer_size + 10]u8 = @splat('x');
    try tmp.dir.writeFile(io, .{ .sub_path = "f", .data = &data });
    var expected: Hash = undefined;
    Sha256.hash(&data, &expected, .{});
    try std.testing.expectEqual(expected, try hashFile(io, tmp.dir, "f"));
}
