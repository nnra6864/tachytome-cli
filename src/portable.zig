//! Whether a job's `args` make sense on another machine: they may not name files outside the job's folder or
//! URLs besides the input, which stays a placeholder. The host keeps such jobs off devices, and a device
//! refuses them. It catches mistakes, it is no sandbox: a paired host may run ffmpeg as the device's user.

const std = @import("std");

/// The value after one of these is text that ffmpeg never opens.
const text_options = [_][]const u8{ "-referer", "-user_agent" };
const metadata_option = "-metadata";

/// True when every argument after the program is fine.
pub fn check(args: []const []const u8) bool {
    if (args.len == 0) return false;
    for (args[1..], args[0 .. args.len - 1]) |arg, before| {
        if (!isText(before) and namesPath(arg)) return false;
    }
    return true;
}

fn isText(option: []const u8) bool {
    for (text_options) |known| {
        if (std.mem.eql(u8, option, known)) return true;
    }
    // Also `-metadata:s:a:0`.
    const rest = std.mem.cutPrefix(u8, option, metadata_option) orelse return false;
    return rest.len == 0 or rest[0] == ':';
}

/// A slash is part of a relative path or a division like `iw/2` when something that can end a name or an
/// expression is before it, and starts an absolute path or a URL's host otherwise.
fn namesPath(arg: []const u8) bool {
    for (arg, 0..) |c, i| {
        switch (c) {
            '/' => if (i == 0 or !endsName(arg[i - 1])) return true,
            '\\' => {
                // `C:\x`, or `\\server` as the whole argument. Elsewhere a backslash is a filter escape.
                if (i == 0) return true;
                if (arg[i - 1] == ':' and i >= 2 and std.ascii.isAlphabetic(arg[i - 2]) and (i == 2 or !std.ascii.isAlphanumeric(arg[i - 3]))) return true;
            },
            '.' => if (isParent(arg, i)) return true,
            else => {},
        }
    }
    return false;
}

fn endsName(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c >= 0x80 or switch (c) {
        '_', '-', '.', ')', ']', '}' => true,
        else => false,
    };
}

/// Whether `..` at `i` is a whole path component.
fn isParent(arg: []const u8, i: usize) bool {
    if (!std.mem.startsWith(u8, arg[i..], "..")) return false;
    const starts = i == 0 or !(endsName(arg[i - 1]));
    const after = i + 2;
    const slash_before = i > 0 and (arg[i - 1] == '/' or arg[i - 1] == '\\');
    const slash_after = after < arg.len and (arg[after] == '/' or arg[after] == '\\');
    return (starts and (after == arg.len or slash_after)) or (slash_before and after == arg.len);
}

test "what Tachytome builds is portable" {
    const args = [_][]const u8{
        "/usr/bin/ffmpeg",          "-headers",                              "{headers}",
        "-user_agent",              "Mozilla/5.0 (+http://x)",               "-referer",
        "https://x/y",              "-i",                                    "{input}",
        "-filter_complex",          "[0:v]scale=iw/2:(ih)/2,setpts=PTS/1.5", "-r",
        "30000/1001",               "-metadata",                             "creation_time=2026-12-21T10:00:00Z",
        "-metadata:s:a:0",          "TITLE=/ AC/DC ../",                     "-vf",
        "drawtext=text='a\\:b...'", "-svtav1-params",                        "tune=0:scd=1",
        "{output}",
    };
    try std.testing.expect(check(&args));
}

test "paths, parents and URLs are not" {
    const bad = [_][]const u8{
        "/etc/passwd", "file:/x",    "subtitles=/a.ass", "movie='/a.mkv'", "https://x/y", "C:\\a",
        "lut3d=C:\\a", "\\\\srv\\a", "..",               "../a",           "a/../b",      "x=../a",
        "a/..",        "concat:/a",  "lut3d=C:/a",       "a|/b",
    };
    for (bad) |arg| {
        std.testing.expect(!check(&.{ "ffmpeg", arg })) catch |e| {
            std.debug.print("{s} passed\n", .{arg});
            return e;
        };
    }
    try std.testing.expect(!check(&.{}));
    try std.testing.expect(!check(&.{ "ffmpeg", "-metadatax", "/a" }));
}
