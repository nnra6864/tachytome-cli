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

const slow = [_][]const u8{ "ffmpeg", "-y", "-readrate", "1", "-i", "{input}", "-c:v", "libx264", "-preset", "ultrafast", "{output}" };
const slow_frames = 50;
const slow_secs = 5;

fn slowInput(h: *Harness) ![]u8 {
    return h.makeInputSecs("slow.mkv", slow_secs);
}

test "cancel while rendering drops the job, kills its ffmpeg and deletes the temp" {
    var h = try Harness.start();
    defer h.deinit();
    const input = try slowInput(&h);
    defer h.gpa.free(input);
    const temp = try h.path("out.mkv");
    defer h.gpa.free(temp);

    try h.submit("c1", &slow, input, temp, null);
    try h.waitFor("c1", .running_pid);
    const ffmpeg_pid = try h.jobPid("c1");
    try h.sleep(500);
    try h.send("cancel", "\"id\":\"c1\"");
    try h.waitFor("c1", .gone);
    try h.waitDead(ffmpeg_pid);
    try h.sleep(300);
    try std.testing.expectError(error.FileNotFound, h.expectExists(temp));
}

test "pause then resume goes paused, rendering, done with every frame" {
    var h = try Harness.start();
    defer h.deinit();
    const input = try slowInput(&h);
    defer h.gpa.free(input);
    const temp = try h.path("out.mkv");
    defer h.gpa.free(temp);

    try h.submit("p1", &slow, input, temp, null);
    try h.waitFor("p1", .running_pid);
    try h.sleep(300);
    try h.send("pause", "\"id\":\"p1\"");
    try h.waitFor("p1", .{ .state = "paused" });
    try h.sleep(500);
    try h.send("resume", "\"id\":\"p1\"");
    try h.waitFor("p1", .{ .state = "rendering" });
    try h.waitFor("p1", .{ .state = "done" });
    try std.testing.expectEqual(slow_frames, try h.countFrames(temp));
}

test "a held waiting job is never started until unheld" {
    var h = try Harness.start();
    defer h.deinit();
    const input = try h.makeInput("in.mkv");
    defer h.gpa.free(input);
    const temp = try h.path("out.mkv");
    defer h.gpa.free(temp);

    try h.send("queue_pause", "");
    try h.submit("h1", &.{ "ffmpeg", "-y", "-i", "{input}", "-c:v", "libx264", "-preset", "ultrafast", "{output}" }, input, temp, null);
    try h.waitFor("h1", .{ .state = "waiting" });
    try h.send("hold", "\"id\":\"h1\"");
    try h.send("queue_resume", "");
    try h.sleep(1500);
    try h.waitFor("h1", .{ .state = "waiting" });
    try h.send("unhold", "\"id\":\"h1\"");
    try h.waitFor("h1", .{ .state = "done" });
    try std.testing.expectEqual(frames, try h.countFrames(temp));
}

test "queue_pause keeps a submitted job waiting until queue_resume" {
    var h = try Harness.start();
    defer h.deinit();
    const input = try h.makeInput("in.mkv");
    defer h.gpa.free(input);
    const temp = try h.path("out.mkv");
    defer h.gpa.free(temp);

    try h.send("queue_pause", "");
    try h.submit("q1", &.{ "ffmpeg", "-y", "-i", "{input}", "-c:v", "libx264", "-preset", "ultrafast", "{output}" }, input, temp, null);
    try h.waitFor("q1", .{ .state = "waiting" });
    try h.sleep(1500);
    try h.waitFor("q1", .{ .state = "waiting" });
    try h.send("queue_resume", "");
    try h.waitFor("q1", .{ .state = "done" });
    try std.testing.expectEqual(frames, try h.countFrames(temp));
}

test "settings while rendering change queue.json and leave the render alone" {
    var h = try Harness.start();
    defer h.deinit();
    const input = try slowInput(&h);
    defer h.gpa.free(input);
    const temp = try h.path("out.mkv");
    defer h.gpa.free(temp);

    try h.submit("s1", &slow, input, temp, null);
    try h.waitFor("s1", .running_pid);
    const before = try h.jobPid("s1");
    try h.send("settings", "\"id\":\"s1\",\"settings\":{\"a\":1,\"b\":[\"x\"]}");
    try h.sleep(500);
    const value = try h.queueField("s1", "settings");
    defer h.gpa.free(value);
    try std.testing.expectEqualStrings("{\"a\":1,\"b\":[\"x\"]}", value);
    const state = try h.queueField("s1", "state");
    defer h.gpa.free(state);
    try std.testing.expectEqualStrings("\"rendering\"", state);
    try std.testing.expectEqual(before, try h.jobPid("s1"));
    try std.testing.expect(h.pidAlive(before));
    try h.waitFor("s1", .{ .state = "done" });
    try std.testing.expectEqual(slow_frames, try h.countFrames(temp));
}

test "replace while rendering restarts the render with a new ffmpeg" {
    var h = try Harness.start();
    defer h.deinit();
    const input = try slowInput(&h);
    defer h.gpa.free(input);
    const temp = try h.path("out.mkv");
    defer h.gpa.free(temp);

    try h.submit("r1", &slow, input, temp, null);
    try h.waitFor("r1", .running_pid);
    const before = try h.jobPid("r1");
    try h.sleep(500);
    const edited = [_][]const u8{ "ffmpeg", "-y", "-readrate", "1", "-i", "{input}", "-c:v", "libx264", "-preset", "ultrafast", "-crf", "30", "{output}" };
    try h.replace("r1", &edited, input, temp);
    var waited: i64 = 0;
    while (true) : (waited += 50) {
        const now = h.jobPid("r1") catch before;
        if (now != before) break;
        if (waited > 5000) return error.NoRestart;
        try h.sleep(50);
    }
    try h.waitDead(before);
    try h.waitFor("r1", .{ .state = "done" });
    try std.testing.expectEqual(slow_frames, try h.countFrames(temp));
}

test "a daemon killed mid render comes back, kills the old ffmpeg and finishes the job once" {
    var h = try Harness.start();
    defer h.deinit();
    const input = try slowInput(&h);
    defer h.gpa.free(input);
    const temp = try h.path("out.mkv");
    defer h.gpa.free(temp);

    try h.submit("k1", &slow, input, temp, null);
    try h.waitFor("k1", .running_pid);
    const old = try h.jobPid("k1");
    try h.sleep(500);
    try h.restart();
    try h.send("stay", "");
    try h.waitDead(old);
    var waited: i64 = 0;
    while ((h.jobPid("k1") catch old) == old) : (waited += 50) {
        if (waited > 5000) {
            const text = try h.queueField("k1", "state");
            defer h.gpa.free(text);
            std.debug.print("k1 never restarted, state {s}, pid still {d}\n", .{ text, old });
            return error.NoRestart;
        }
        try h.sleep(50);
    }
    try std.testing.expectEqual(1, try h.countJobs("k1"));
    try h.waitFor("k1", .{ .state = "done" });
    try std.testing.expectEqual(1, try h.countJobs("k1"));
    try std.testing.expectEqual(slow_frames, try h.countFrames(temp));
}
