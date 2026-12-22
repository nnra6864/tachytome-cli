//! Where a repository's tags and release files are on GitHub, GitLab and Forgejo or Gitea. The same addresses as
//! Tachytome's `src/forge.lua`.

const std = @import("std");

const Forge = @This();
const Allocator = std.mem.Allocator;

/// What the server runs.
pub const Kind = enum { github, forgejo, gitlab };

/// `https://host/path`, without a slash or `.git` at the end.
url: []const u8,
host: []const u8,
path: []const u8,

/// Splits an address, null when it isn't an http one with a path. Points into `text`.
pub fn parse(text: []const u8) ?Forge {
    var url = std.mem.trimEnd(u8, std.mem.trim(u8, text, " \t\r\n"), "/");
    url = std.mem.cutSuffix(u8, url, ".git") orelse url;
    for (url) |byte| if (!std.ascii.isPrint(byte) or byte == ' ' or byte == '"' or byte == '\\') return null;
    const rest = std.mem.cutPrefix(u8, url, "https://") orelse std.mem.cutPrefix(u8, url, "http://") orelse return null;
    const slash = std.mem.findScalar(u8, rest, '/') orelse return null;
    if (slash == 0 or slash + 1 == rest.len) return null;
    return .{ .url = url, .host = rest[0..slash], .path = rest[slash + 1 ..] };
}

/// What the server may run, to be tried in order.
pub fn kinds(forge: Forge) []const Kind {
    if (std.ascii.eqlIgnoreCase(forge.host, "github.com")) return &.{.github};
    if (std.ascii.findIgnoreCase(forge.host, "gitlab") != null) return &.{.gitlab};
    return &.{ .forgejo, .gitlab };
}

/// Address of the JSON list of tags, caller frees.
pub fn tagsUrl(forge: Forge, gpa: Allocator, kind: Kind) ![]u8 {
    const root = forge.url[0 .. forge.url.len - forge.path.len];
    return switch (kind) {
        .github => std.fmt.allocPrint(gpa, "https://api.github.com/repos/{s}/tags?per_page=100", .{forge.path}),
        .forgejo => std.fmt.allocPrint(gpa, "{s}api/v1/repos/{s}/tags?limit=100", .{ root, forge.path }),
        .gitlab => blk: {
            const id = try std.mem.replaceOwned(u8, gpa, forge.path, "/", "%2F");
            defer gpa.free(id);
            break :blk std.fmt.allocPrint(gpa, "{s}api/v4/projects/{s}/repository/tags?per_page=100", .{ root, id });
        },
    };
}

/// Address of the file `name` of the release `tag`, caller frees.
pub fn fileUrl(forge: Forge, gpa: Allocator, kind: Kind, tag: []const u8, name: []const u8) ![]u8 {
    if (kind == .gitlab) return std.fmt.allocPrint(gpa, "{s}/-/releases/{s}/downloads/{s}", .{ forge.url, tag, name });
    return std.fmt.allocPrint(gpa, "{s}/releases/download/{s}/{s}", .{ forge.url, tag, name });
}

test "an address loses its slash and .git, anything but http is refused" {
    const forge = parse("https://git.example.com/me/tachytome-cli.git/").?;
    try std.testing.expectEqualStrings("https://git.example.com/me/tachytome-cli", forge.url);
    try std.testing.expectEqualStrings("git.example.com", forge.host);
    try std.testing.expectEqualStrings("me/tachytome-cli", forge.path);
    for ([_][]const u8{ "", "tachytome-cli", "git@github.com:me/x", "file:///etc/x", "https://host", "https:///x", "https://h/a b", "https://h/a\"" }) |bad| {
        try std.testing.expect(parse(bad) == null);
    }
}

test "tags and files are where each forge has them" {
    const gpa = std.testing.allocator;
    const cases = [_]struct { []const u8, Kind, []const u8, []const u8 }{
        .{ "https://github.com/me/x", .github, "https://api.github.com/repos/me/x/tags?per_page=100", "https://github.com/me/x/releases/download/3.0.0/f" },
        .{ "http://h:3000/me/x", .forgejo, "http://h:3000/api/v1/repos/me/x/tags?limit=100", "http://h:3000/me/x/releases/download/3.0.0/f" },
        .{ "https://gitlab.com/a/b/x", .gitlab, "https://gitlab.com/api/v4/projects/a%2Fb%2Fx/repository/tags?per_page=100", "https://gitlab.com/a/b/x/-/releases/3.0.0/downloads/f" },
    };
    for (cases) |case| {
        const forge = parse(case[0]).?;
        try std.testing.expectEqual(case[1], forge.kinds()[0]);
        const tags = try forge.tagsUrl(gpa, case[1]);
        defer gpa.free(tags);
        try std.testing.expectEqualStrings(case[2], tags);
        const file = try forge.fileUrl(gpa, case[1], "3.0.0", "f");
        defer gpa.free(file);
        try std.testing.expectEqualStrings(case[3], file);
    }
}
