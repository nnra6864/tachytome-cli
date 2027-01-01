//! The spelling of a path Tachytome compares files by, the same as `paths.key` there.

const std = @import("std");
const builtin = @import("builtin");

const Allocator = std.mem.Allocator;

/// Windows and macOS don't tell upper from lower case in file names.
const ignores_case = builtin.os.tag == .windows or builtin.os.tag == .macos;

/// One `/` between folders, no `.` or `..`, in lower case where that is the same file. For an absolute path, a
/// relative one only has its separators and dots cleaned.
pub fn of(arena: Allocator, path: []const u8) Allocator.Error![]const u8 {
    const key = if (isUrl(path)) try arena.dupe(u8, path) else try clean(arena, path);
    if (ignores_case) for (key) |*c| {
        c.* = std.ascii.toLower(c.*);
    };
    return key;
}

/// Whether both are the same file.
pub fn same(arena: Allocator, a: []const u8, b: []const u8) Allocator.Error!bool {
    return std.mem.eql(u8, try of(arena, a), try of(arena, b));
}

/// Whether it is an address like `https://host/file` and no file.
pub fn isUrl(path: []const u8) bool {
    const end = std.mem.find(u8, path, "://") orelse return false;
    if (end == 0 or !std.ascii.isAlphabetic(path[0])) return false;
    for (path[1..end]) |c| if (!std.ascii.isAlphanumeric(c) and std.mem.findScalar(u8, "+.-", c) == null) return false;
    return true;
}

/// Whether it starts at the root or a drive.
pub fn isAbsolute(path: []const u8) bool {
    if (path.len == 0) return false;
    return path[0] == '/' or path[0] == '\\' or startsWithDrive(path);
}

fn startsWithDrive(path: []const u8) bool {
    return path.len >= 2 and std.ascii.isAlphabetic(path[0]) and path[1] == ':';
}

fn clean(arena: Allocator, path: []const u8) Allocator.Error![]u8 {
    var parts: std.ArrayList([]const u8) = .empty;
    var it = std.mem.tokenizeAny(u8, path, "/\\");
    while (it.next()) |part| {
        if (std.mem.eql(u8, part, ".")) continue;
        if (std.mem.eql(u8, part, "..")) {
            const last = parts.getLastOrNull() orelse continue;
            const is_drive = last.len == 2 and startsWithDrive(last);
            if (!is_drive and !std.mem.eql(u8, last, "..")) {
                _ = parts.pop();
                continue;
            }
        }
        try parts.append(arena, part);
    }
    const starts_at_root = path.len > 0 and (path[0] == '/' or path[0] == '\\');
    return std.mem.concat(arena, u8, &.{ if (starts_at_root) "/" else "", try std.mem.join(arena, "/", parts.items) });
}

test "different spellings of a file have one key" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cases = [_][2][]const u8{
        .{ "/v/a.mkv", "/v/a.mkv" },
        .{ "/v//sub/../a.mkv", "/v/a.mkv" },
        .{ "/v/./a.mkv", "/v/a.mkv" },
        .{ "/../v/a.mkv", "/v/a.mkv" },
        .{ "\\\\nas\\v\\a.mkv", "/nas/v/a.mkv" },
        .{ "/v/..a/b...mkv", "/v/..a/b...mkv" },
    };
    for (cases) |case| try std.testing.expectEqualStrings(case[1], try of(a, case[0]));
    try std.testing.expect(try same(a, "/v/x/../a", "/v/a"));
    try std.testing.expect(!try same(a, "/v/a", "/v/b"));
    try std.testing.expectEqualStrings("https://host/a/../b", try of(a, "https://host/a/../b"));
}

test "an address is no file and a drive is absolute" {
    try std.testing.expect(isUrl("https://host/v.mkv"));
    try std.testing.expect(!isUrl("/v/https://x"));
    try std.testing.expect(!isUrl("/v/a.mkv"));
    try std.testing.expect(isAbsolute("/v") and isAbsolute("C:\\v") and isAbsolute("\\\\nas\\v"));
    try std.testing.expect(!isAbsolute("v/a") and !isAbsolute(""));
}
