//! End-to-end tests: the built daemon runs real ffmpeg jobs, driven only through its files like Tachytome does.
//! Needs `ffmpeg` and `ffprobe` on PATH, Linux only.

const std = @import("std");
const Harness = @import("Harness.zig");

const frames = 10;

test "an h264 job renders, is claimed and acked, and the temp is left alone" {
    var h = try Harness.start();
    defer h.deinit();
    const input = try h.makeInput("in.mkv");
    defer h.gpa.free(input);
    const temp = try h.path("out.mkv");
    defer h.gpa.free(temp);

    try h.submit("job1", &.{ "ffmpeg", "-y", "-i", "{input}", "-c:v", "libx264", "-preset", "ultrafast", "{output}" }, input, temp, null);
    try h.waitFor("job1", .{ .state = "done" });
    try std.testing.expectEqual(frames, try h.countFrames(temp));

    try h.send("claim", "\"id\":\"job1\"");
    try h.waitFor("job1", .{ .claimed_by = h.client });
    try h.send("ack", "\"id\":\"job1\"");
    try h.waitFor("job1", .gone);
    try h.expectExists(temp);
    try h.stop();
}

test "a job whose ffmpeg fails is failed with a log" {
    var h = try Harness.start();
    defer h.deinit();
    const input = try h.makeInput("in.mkv");
    defer h.gpa.free(input);
    const temp = try h.path("out.mkv");
    defer h.gpa.free(temp);

    try h.submit("bad", &.{ "ffmpeg", "-y", "-i", "{input}", "-no_such_option", "1", "{output}" }, input, temp, null);
    try h.waitFor("bad", .{ .state = "failed" });
    const log = try h.jobFileText("bad", "log");
    defer h.gpa.free(log);
    try std.testing.expect(log.len > 0);
    try h.stop();
}

test "a job needing an encoder ffmpeg lacks fails with encoder" {
    var h = try Harness.start();
    defer h.deinit();
    const input = try h.makeInput("in.mkv");
    defer h.gpa.free(input);
    const temp = try h.path("out.mkv");
    defer h.gpa.free(temp);

    try h.submit("noenc", &.{ "ffmpeg", "-y", "-i", "{input}", "{output}" }, input, temp, "nonexistent_enc");
    try h.waitFor("noenc", .{ .state = "failed" });
    try h.waitFor("noenc", .{ .error_is = "encoder" });
    try h.stop();
}

test "an input path with spaces, quotes and braces renders" {
    var h = try Harness.start();
    defer h.deinit();
    const input = try h.makeInput("a {output} 'b'.mkv");
    defer h.gpa.free(input);
    const temp = try h.path("out {input} \"c\".mkv");
    defer h.gpa.free(temp);

    try h.submit("odd", &.{ "ffmpeg", "-y", "-i", "{input}", "-c:v", "libx264", "-preset", "ultrafast", "{output}" }, input, temp, null);
    try h.waitFor("odd", .{ .state = "done" });
    try std.testing.expectEqual(frames, try h.countFrames(temp));
    try h.stop();
}
