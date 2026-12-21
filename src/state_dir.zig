//! Finds Tachytome's state dir, the same way `platform.get_state_dir()` does in the Lua script.

const std = @import("std");
const constants = @import("constants.zig");

/// Errors from `resolve`.
pub const Error = error{ NoHomeDir, OutOfMemory };

/// Returns the state dir for `os_tag`, caller frees. `env` needs `fn get(key) ?[]const u8`.
/// A variable that is set but empty counts as unset.
pub fn resolve(gpa: std.mem.Allocator, os_tag: std.Target.Os.Tag, env: anytype) Error![]u8 {
    const name = constants.state_dir_name;
    switch (os_tag) {
        .windows => {
            if (get(env, "LOCALAPPDATA")) |dir| return std.fmt.allocPrint(gpa, "{s}\\{s}", .{ dir, name });
            if (get(env, "APPDATA")) |dir| return std.fmt.allocPrint(gpa, "{s}\\{s}", .{ dir, name });
            const home = get(env, "USERPROFILE") orelse return error.NoHomeDir;
            return std.fmt.allocPrint(gpa, "{s}\\AppData\\Local\\{s}", .{ home, name });
        },
        .macos => {
            const home = get(env, "HOME") orelse return error.NoHomeDir;
            return std.fmt.allocPrint(gpa, "{s}/Library/Application Support/{s}", .{ home, name });
        },
        else => {
            if (get(env, "XDG_STATE_HOME")) |dir| return std.fmt.allocPrint(gpa, "{s}/{s}", .{ dir, name });
            const home = get(env, "HOME") orelse return error.NoHomeDir;
            return std.fmt.allocPrint(gpa, "{s}/.local/state/{s}", .{ home, name });
        },
    }
}

fn get(env: anytype, key: []const u8) ?[]const u8 {
    const value = env.get(key) orelse return null;
    return if (value.len == 0) null else value;
}

const TestEnv = struct {
    pairs: []const [2][]const u8,

    fn get(self: TestEnv, key: []const u8) ?[]const u8 {
        for (self.pairs) |pair| {
            if (std.mem.eql(u8, pair[0], key)) return pair[1];
        }
        return null;
    }
};

fn expectResolved(expected: []const u8, os_tag: std.Target.Os.Tag, pairs: []const [2][]const u8) !void {
    const path = try resolve(std.testing.allocator, os_tag, TestEnv{ .pairs = pairs });
    defer std.testing.allocator.free(path);
    try std.testing.expectEqualStrings(expected, path);
}

test "windows prefers LOCALAPPDATA" {
    try expectResolved("C:\\L\\tachytome", .windows, &.{
        .{ "LOCALAPPDATA", "C:\\L" },
        .{ "APPDATA", "C:\\A" },
        .{ "USERPROFILE", "C:\\U" },
    });
}

test "windows falls back to APPDATA, then USERPROFILE, skipping empty values" {
    try expectResolved("C:\\A\\tachytome", .windows, &.{ .{ "LOCALAPPDATA", "" }, .{ "APPDATA", "C:\\A" } });
    try expectResolved("C:\\U\\AppData\\Local\\tachytome", .windows, &.{
        .{ "APPDATA", "" },
        .{ "USERPROFILE", "C:\\U" },
    });
}

test "windows without any variable has no home dir" {
    try std.testing.expectError(error.NoHomeDir, resolve(std.testing.allocator, .windows, TestEnv{ .pairs = &.{} }));
}

test "macos uses Application Support under HOME" {
    try expectResolved("/Users/a/Library/Application Support/tachytome", .macos, &.{
        .{ "HOME", "/Users/a" },
        .{ "XDG_STATE_HOME", "/ignored" },
    });
    try std.testing.expectError(error.NoHomeDir, resolve(std.testing.allocator, .macos, TestEnv{ .pairs = &.{} }));
}

test "linux uses XDG_STATE_HOME when set and non-empty" {
    try expectResolved("/x/tachytome", .linux, &.{ .{ "XDG_STATE_HOME", "/x" }, .{ "HOME", "/home/a" } });
}

test "linux falls back to HOME/.local/state" {
    try expectResolved("/home/a/.local/state/tachytome", .linux, &.{ .{ "XDG_STATE_HOME", "" }, .{ "HOME", "/home/a" } });
    try expectResolved("/home/a/.local/state/tachytome", .freebsd, &.{.{ "HOME", "/home/a" }});
    try std.testing.expectError(error.NoHomeDir, resolve(std.testing.allocator, .linux, TestEnv{ .pairs = &.{} }));
}
