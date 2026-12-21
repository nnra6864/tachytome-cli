//! Builds the ffmpeg command of a local run from a job's `args`: placeholders filled and the progress options
//! added after the program.

const std = @import("std");
const Job = @import("Job.zig");
const test_util = @import("test_util.zig");

const Allocator = std.mem.Allocator;

/// Put right after the program, so every block of progress goes to stdout and stderr keeps only messages.
pub const progress_args = [_][]const u8{ "-progress", "pipe:1", "-nostats" };

/// Joins URL headers into `{headers}`, like Tachytome's `source.lua`.
pub const header_separator = "\r\n";

/// What the placeholders stand for.
pub const Values = struct {
    input: []const u8,
    output: []const u8,
    headers: []const u8,
};

const Placeholder = struct {
    token: []const u8,
    field: enum { input, output, headers },
};

const placeholders = [_]Placeholder{
    .{ .token = "{input}", .field = .input },
    .{ .token = "{output}", .field = .output },
    .{ .token = "{headers}", .field = .headers },
};

/// The command of `job`, with `{input}`, `{output}` and `{headers}` filled wherever they appear. Everything
/// lives in `arena`. Fails with `error.NoProgram` when `args` is empty.
pub fn build(arena: Allocator, job: *const Job) (Allocator.Error || error{NoProgram})![]const []const u8 {
    if (job.args.len == 0) return error.NoProgram;
    return fillAll(arena, job.args, switch (job.input) {
        .path => |path| .{ .input = path, .output = job.temp, .headers = "" },
        .url => |url| .{ .input = url.url, .output = job.temp, .headers = try joinHeaders(arena, url.headers) },
    });
}

/// `args`, which has at least the program, with the placeholders filled and the progress options added.
pub fn fillAll(arena: Allocator, args: []const []const u8, values: Values) Allocator.Error![]const []const u8 {
    const argv = try arena.alloc([]const u8, args.len + progress_args.len);
    argv[0] = try fill(arena, args[0], values);
    @memcpy(argv[1..][0..progress_args.len], &progress_args);
    for (args[1..], argv[1 + progress_args.len ..]) |arg, *slot| slot.* = try fill(arena, arg, values);
    return argv;
}

/// Every header followed by CRLF, empty without headers.
pub fn joinHeaders(arena: Allocator, headers: []const []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (headers) |header| {
        try out.appendSlice(arena, header);
        try out.appendSlice(arena, header_separator);
    }
    return out.items;
}

/// `arg` with every placeholder replaced in one pass, so a value that holds a placeholder stays as it is.
pub fn fill(arena: Allocator, arg: []const u8, values: Values) Allocator.Error![]const u8 {
    if (std.mem.findScalar(u8, arg, '{') == null) return arena.dupe(u8, arg);
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    outer: while (i < arg.len) {
        if (arg[i] == '{') {
            for (placeholders) |p| {
                if (!std.mem.startsWith(u8, arg[i..], p.token)) continue;
                try out.appendSlice(arena, switch (p.field) {
                    .input => values.input,
                    .output => values.output,
                    .headers => values.headers,
                });
                i += p.token.len;
                continue :outer;
            }
        }
        try out.append(arena, arg[i]);
        i += 1;
    }
    return out.items;
}

const test_values: Values = .{ .input = "/v/a {output}.mkv", .output = "/t/out.tmp", .headers = "A: 1\r\n" };

test "a whole argument is replaced" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("/t/out.tmp", try fill(a, "{output}", test_values));
    try std.testing.expectEqualStrings("A: 1\r\n", try fill(a, "{headers}", test_values));
    try std.testing.expectEqualStrings("-c:v", try fill(a, "-c:v", test_values));
}

test "placeholders inside an argument are replaced, values are not looked into again" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("file:/v/a {output}.mkv", try fill(a, "file:{input}", test_values));
    try std.testing.expectEqualStrings("/t/out.tmp|/t/out.tmp", try fill(a, "{output}|{output}", test_values));
    try std.testing.expectEqualStrings("{inp}{x} {", try fill(a, "{inp}{x} {", test_values));
    try std.testing.expectEqualStrings("", try fill(a, "", test_values));
}

test "headers are joined with CRLF after each one" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("Cookie: x\r\nReferer: y\r\n", try joinHeaders(a, &.{ "Cookie: x", "Referer: y" }));
    try std.testing.expectEqualStrings("", try joinHeaders(a, &.{}));
}

test "build puts the progress options after the program and fills a url input" {
    const gpa = std.testing.allocator;
    var job = try test_util.job(gpa,
        \\{"id":"a","owner":1,"args":["ffmpeg","-headers","{headers}","-i","{input}","-y","{output}"],"input":{"url":"https://x/v","headers":["Cookie: s"]},"temp":"/t/a.tmp"}
    );
    defer job.deinit(gpa);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const argv = try build(arena.allocator(), &job);
    const expected = [_][]const u8{ "ffmpeg", "-progress", "pipe:1", "-nostats", "-headers", "Cookie: s\r\n", "-i", "https://x/v", "-y", "/t/a.tmp" };
    try std.testing.expectEqual(expected.len, argv.len);
    for (expected, argv) |want, got| try std.testing.expectEqualStrings(want, got);
}

test "build fills a path input and refuses empty args" {
    const gpa = std.testing.allocator;
    var job = try test_util.job(gpa,
        \\{"id":"a","owner":1,"args":["/opt/ffmpeg","-i","{input}","{output}"],"input":{"path":"/v/a.mkv"},"temp":"/t/a.tmp"}
    );
    defer job.deinit(gpa);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const argv = try build(arena.allocator(), &job);
    try std.testing.expectEqualStrings("/opt/ffmpeg", argv[0]);
    try std.testing.expectEqualStrings("/v/a.mkv", argv[5]);
    try std.testing.expectEqualStrings("/t/a.tmp", argv[6]);
    var empty = try test_util.job(gpa,
        \\{"id":"b","owner":1,"args":[],"input":{"path":"p"},"temp":"t"}
    );
    defer empty.deinit(gpa);
    try std.testing.expectError(error.NoProgram, build(arena.allocator(), &empty));
}
