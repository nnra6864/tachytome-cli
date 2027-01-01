//! Helpers shared by tests.

const std = @import("std");
const fields = @import("fields.zig");
const Job = @import("Job.zig");

/// Builds an owned job from the JSON text of a submit request's job fields.
pub fn job(gpa: std.mem.Allocator, text: []const u8) !Job {
    var parsed = try std.json.parseFromSlice(std.json.Value, gpa, text, fields.parse_options);
    defer parsed.deinit();
    var diag: fields.Diagnostic = .{};
    const parsed_job = try Job.fromObject(parsed.arena.allocator(), parsed.value.object, &diag);
    return parsed_job.clone(gpa);
}

/// JSON text of a minimal job with the given id.
pub fn jobText(buf: []u8, id: []const u8) []const u8 {
    return std.fmt.bufPrint(buf, "{{\"id\":\"{s}\",\"owner\":1,\"args\":[\"ffmpeg\"],\"input\":{{\"path\":\"/v/{s}.mkv\"}},\"temp\":\"/t/{s}.tmp\"}}", .{ id, id, id }) catch unreachable;
}

const fake_ffmpeg_script =
    \\#!/bin/sh
    \\d=$(dirname "$0")
    \\case "$*" in
    \\*-version*) cat "$d/version.txt";;
    \\*-encoders*) cat "$d/encoders.txt";;
    \\*-bsfs*) cat "$d/bsfs.txt";;
    \\*bsf=noise*) echo "  -drop  <string>";;
    \\*bsf=setts*) echo "  -duration  <string>";;
    \\*h264_nvenc*) exit 0;;
    \\*) exit 1;;
    \\esac
    \\
;

/// Writes a shell script named `ffmpeg` into `dir` that answers like ffmpeg 7.1: the sample outputs for
/// `-version`, `-encoders` and `-bsfs`, the options a cut-out needs, and a hardware self test that only `h264_nvenc` passes.
/// Returns its absolute path, the caller frees it. Only for POSIX systems.
pub fn fakeFfmpeg(gpa: std.mem.Allocator, io: std.Io, dir: std.Io.Dir) ![]u8 {
    try dir.writeFile(io, .{ .sub_path = "version.txt", .data = @embedFile("testdata/ffmpeg_7_1_version.txt") });
    try dir.writeFile(io, .{ .sub_path = "encoders.txt", .data = @embedFile("testdata/ffmpeg_7_1_encoders.txt") });
    try dir.writeFile(io, .{ .sub_path = "bsfs.txt", .data = @embedFile("testdata/ffmpeg_7_1_bsfs.txt") });
    try dir.writeFile(io, .{ .sub_path = "ffmpeg", .data = fake_ffmpeg_script, .flags = .{ .permissions = .executable_file } });
    const path = try dir.realPathFileAlloc(io, "ffmpeg", gpa);
    defer gpa.free(path);
    return gpa.dupe(u8, path);
}

/// A hardware tester for `Capabilities.build` that passes the names in `allowed` and nothing else.
pub const AllowHardware = struct {
    allowed: []const []const u8 = &.{},

    pub fn passes(t: AllowHardware, name: []const u8) bool {
        for (t.allowed) |allowed| {
            if (std.mem.eql(u8, allowed, name)) return true;
        }
        return false;
    }
};
