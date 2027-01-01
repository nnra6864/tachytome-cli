//! End-to-end tests: the built daemon runs real ffmpeg jobs, driven only through its files like Tachytome does.
//! Needs `ffmpeg` and `ffprobe` on PATH, Linux only.

const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const Harness = @import("Harness.zig");
const Proxy = @import("Proxy.zig");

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

const fast = [_][]const u8{ "ffmpeg", "-y", "-i", "{input}", "-c:v", "libx264", "-preset", "ultrafast", "{output}" };

test "with no player open a render is moved, counted and its source trashed, also by the next daemon" {
    var h = try Harness.start();
    defer h.deinit();
    const input = try h.makeInput("in.mkv");
    defer h.gpa.free(input);
    const late = try h.makeInput("late.mkv");
    defer h.gpa.free(late);
    const output = try h.path("out.mkv");
    defer h.gpa.free(output);
    const late_output = try h.path("late out.mkv");
    defer h.gpa.free(late_output);
    const temp = try h.path("temp.mkv");
    defer h.gpa.free(temp);
    const late_temp = try h.path("late temp.mkv");
    defer h.gpa.free(late_temp);
    const stats = try h.path("state/tachytome/stats.json");
    defer h.gpa.free(stats);

    try h.submitFinished("f1", &fast, input, temp, output);
    try h.leaveClient();
    try h.waitFile(output, true);
    try h.waitFile(input, false);
    try h.waitFor("f1", .gone);
    try expectDeleted(&h, temp);
    try std.testing.expectEqual(frames, try h.countFrames(output));
    try h.expectExists(stats);

    // Killed while it renders, the next one renders it again and finishes it.
    try h.submitFinished("f2", &slow, late, late_temp, late_output);
    try h.waitFor("f2", .running_pid);
    try h.restart();
    try h.waitFile(late_output, true);
    try h.waitFile(late, false);
    try h.stop();
}

test "the owner sees a finished render, its source stays as long as a player uses it" {
    var h = try Harness.start();
    defer h.deinit();
    const input = try h.makeInput("in.mkv");
    defer h.gpa.free(input);
    const output = try h.path("out.mkv");
    defer h.gpa.free(output);
    const temp = try h.path("temp.mkv");
    defer h.gpa.free(temp);

    try h.useFile(input);
    try h.submitFinished("f1", &fast, input, temp, output);
    try h.waitFile(output, true);
    try h.waitFor("f1", .{ .state = "done" });
    try h.waitFinished("f1");
    try h.send("ack", "\"id\":\"f1\"");
    try h.waitFor("f1", .gone);
    try h.sleep(1500);
    try h.expectExists(input);
    try h.touchClient();
    try h.waitFile(input, false);
    try h.stop();
}

test "a file and its marks are made into a render" {
    var h = try Harness.start();
    defer h.deinit();
    const input = try h.makeInput("a 'clip'.mkv");
    defer h.gpa.free(input);
    const output = try h.path("out dir/made.mkv");
    defer h.gpa.free(output);

    try h.make("m1", input, output, ",\"mark_in\":0.2,\"mark_out\":0.7");
    const answer = try h.waitAnswer("m1");
    defer h.gpa.free(answer);
    try expectPart(answer, "\"ok\":true");
    try expectPart(answer, "\"name\":\"made.mkv\"");
    try h.waitFile(output, true);
    try h.waitFinished("m1");
    try std.testing.expectEqual(5, try h.countFrames(output));
    try h.expectExists(input);

    // It's there now, so it has to be asked for.
    try h.make("m2", input, output, "");
    const refused = try h.waitAnswer("m2");
    defer h.gpa.free(refused);
    try expectPart(refused, "\"code\":\"exists\"");
    try h.waitFor("m2", .gone);
    try h.make("m3", input, output, ",\"overwrite\":true");
    try h.waitFinished("m3");
    try std.testing.expectEqual(frames, try h.countFrames(output));
    try h.stop();
}

test "files are joined, and a render of them leaves out what's cut out" {
    var h = try Harness.start();
    defer h.deinit();
    const one = try h.makeInput("one.mkv");
    defer h.gpa.free(one);
    const two = try h.makeInputWith("two.mkv", "hflip");
    defer h.gpa.free(two);
    const files = try std.fmt.allocPrint(h.gpa, "\"id\":\"j1\",\"files\":[\"{s}\",\"{s}\"]", .{ one, two });
    defer h.gpa.free(files);
    try h.send("join", files);
    const answer = try h.waitAnswer("j1");
    defer h.gpa.free(answer);
    try expectPart(answer, "\"ok\":true");
    const joined = try std.fmt.allocPrint(h.gpa, "{s}/joins/j1.mkv", .{h.daemon_dir});
    defer h.gpa.free(joined);
    try expectPart(answer, joined);
    try std.testing.expectEqual(2 * frames, try h.countFrames(joined));

    const output = try h.path("made.mkv");
    defer h.gpa.free(output);
    try h.make("m1", joined, output, ",\"cut_outs\":[{\"from\":0.5,\"to\":1.5}]");
    const made = try h.waitAnswer("m1");
    defer h.gpa.free(made);
    try expectPart(made, "\"ok\":true");
    try h.waitFinished("m1");
    try std.testing.expectEqual(frames, try h.countFrames(output));
    try h.stop();
}

test "a page is downloaded and rendered, the answer says how far it is, a cancelled one is given up" {
    var h = try Harness.start();
    defer h.deinit();
    const clip = try h.makeInputSecs("clip.mkv", 2);
    defer h.gpa.free(clip);
    try h.fakeYtdlp(clip);
    const output = try h.path("made.mkv");
    defer h.gpa.free(output);
    const marks = ",\"mark_in\":1.5,\"mark_out\":2.5";
    try h.make("m1", "https://site.invalid/watch?v=1", output, marks);
    const underway = try h.waitAnswer("m1");
    defer h.gpa.free(underway);
    try expectPart(underway, "\"state\":\"downloading\"");
    try h.waitFile(output, true);
    try h.waitFinished("m1");
    const answer = try h.waitAnswer("m1");
    defer h.gpa.free(answer);
    try expectPart(answer, "\"ok\":true");
    try std.testing.expectEqual(frames, try h.countFrames(output));

    try h.make("m2", "https://site.invalid/watch?v=2", output, marks);
    h.gpa.free(try h.waitAnswer("m2"));
    try h.send("cancel", "\"id\":\"m2\"");
    const gone = try h.path("state/tachytome/daemon/answers/m2.json");
    defer h.gpa.free(gone);
    try h.waitFile(gone, false);
    try h.waitFor("m2", .gone);
    try h.stop();
}

test "tachytome render queues a file, and says why it can't" {
    var h = try Harness.start();
    defer h.deinit();
    const input = try h.makeInput("in.mkv");
    defer h.gpa.free(input);
    const output = try h.path("made.mkv");
    defer h.gpa.free(output);
    const args = [_][]const u8{ "render", input, "--from", "0.5", "--output", output, "video_encoder=h264", "preset=ultrafast", "trash_source=no", "language=en" };
    try h.command(&args, 0, "Queued ");
    try h.waitFile(output, true);
    try std.testing.expectEqual(frames / 2, try h.countFrames(output));
    try h.command(&args, 1, "Use --overwrite");
    try h.command(&.{ "render", input, "nope=1", "language=en" }, 1, "Unknown option 'nope'");
    try h.command(&.{"render"}, 2, "usage: tachytome render");
    try h.stop();
}

test "a UI gets the options, and a check queues nothing" {
    var h = try Harness.start();
    defer h.deinit();
    try h.send("describe", "\"id\":\"d1\",\"options\":{\"language\":\"ru\"}");
    const described = try h.waitAnswer("d1");
    defer h.gpa.free(described);
    try expectPart(described, "\"key\":\"video_encoder\"");
    const input = try h.makeInput("in.mkv");
    defer h.gpa.free(input);
    const output = try h.path("made.mkv");
    defer h.gpa.free(output);
    try h.make("c1", input, output, ",\"check\":true");
    const checked = try h.waitAnswer("c1");
    defer h.gpa.free(checked);
    try expectPart(checked, "\"ok\":true");
    try h.sleep(600);
    try std.testing.expectError(error.FileNotFound, h.expectExists(output));
    try h.stop();
}

test "a render that is being made survives a crash" {
    var h = try Harness.start();
    defer h.deinit();
    const input = try h.makeInput("in.mkv");
    defer h.gpa.free(input);
    const output = try h.path("made.mkv");
    defer h.gpa.free(output);
    try h.make("m1", input, output, "");
    // The daemon looks every 250 ms, so this is about when it has it.
    try h.sleep(270);
    try h.restart();
    try h.waitFile(output, true);
    try std.testing.expectEqual(frames, try h.countFrames(output));
    try h.stop();
}

fn expectPart(text: []const u8, part: []const u8) !void {
    if (std.mem.find(u8, text, part) != null) return;
    std.debug.print("no {s} in {s}\n", .{ part, text });
    return error.PartMissing;
}

test "the daemon folder is closed to other users, also when it was there before" {
    var h = try Harness.start();
    defer h.deinit();
    try h.waitPortOpen(23800);
    const info = try std.Io.Dir.cwd().statFile(h.io, h.daemon_dir, .{});
    try std.testing.expectEqual(@as(u32, 0o700), info.permissions.toMode() & 0o777);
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

test "a held job starts once the client that held it is gone, also over a restart" {
    var h = try Harness.start();
    defer h.deinit();
    const input = try h.makeInput("in.mkv");
    defer h.gpa.free(input);
    const temp = try h.path("out.mkv");
    defer h.gpa.free(temp);

    try h.send("queue_pause", "");
    try h.submit("h2", &.{ "ffmpeg", "-y", "-i", "{input}", "-c:v", "libx264", "-preset", "ultrafast", "{output}" }, input, temp, null);
    try h.waitFor("h2", .{ .state = "waiting" });
    try h.send("hold", "\"id\":\"h2\"");
    try h.send("queue_resume", "");
    try h.sleep(1000);
    try h.restart();
    try h.sleep(1500);
    try h.waitFor("h2", .{ .state = "waiting" });
    try h.leaveClient();
    try h.waitFor("h2", .{ .state = "done" });
    try std.testing.expectEqual(frames, try h.countFrames(temp));
}

test "pause-queue without a daemon is done by the next one" {
    var h = try Harness.start();
    defer h.deinit();
    errdefer h.dumpLog();
    try h.stop();
    try h.command(&.{"pause-queue"}, 0, "Queue paused");
    try h.restart();
    try h.waitLogged("queue paused");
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

const second_farm_port: u16 = 23996;
const device_port: u16 = 23997;
const host_port: u16 = 23998;
const pair_command_port: u16 = 23999;

fn pairedPair() !struct { host: Harness, device: Harness } {
    var device = try Harness.startOnPort(device_port);
    errdefer device.deinit();
    var host = try Harness.startOnPort(host_port);
    errdefer host.deinit();
    try device.send("pair_code", "");
    const code = try device.pairingCode();
    try host.pairWith(device_port, &code);
    try host.waitPairing(.paired);
    try device.waitPairing(.paired);
    return .{ .host = host, .device = device };
}

fn expectOneKey(h: *Harness) ![]u8 {
    var names = try h.keyNames();
    defer Harness.freeNames(h.gpa, &names);
    try std.testing.expectEqual(1, names.items.len);
    return h.keyPsk(names.items[0]);
}

test "two daemons pair over loopback and share one key" {
    var pair = try pairedPair();
    defer pair.host.deinit();
    defer pair.device.deinit();
    const host_psk = try expectOneKey(&pair.host);
    defer pair.host.gpa.free(host_psk);
    const device_psk = try expectOneKey(&pair.device);
    defer pair.device.gpa.free(device_psk);
    try std.testing.expectEqualStrings(host_psk, device_psk);

    var host_names = try pair.host.keyNames();
    defer Harness.freeNames(pair.host.gpa, &host_names);
    var device_names = try pair.device.keyNames();
    defer Harness.freeNames(pair.device.gpa, &device_names);
    try std.testing.expectEqualStrings(host_names.items[0], device_names.items[0]);
    try pair.device.waitPairing(.closed);
}

test "a wrong code closes the window, and a device with a key then says not_open" {
    var pair = try pairedPair();
    defer pair.host.deinit();
    defer pair.device.deinit();

    try pair.device.send("pair_code", "");
    var code = try pair.device.pairingCode();
    var wrong = code;
    wrong[5] = '0' + (wrong[5] - '0' + 1) % 10;
    try pair.host.pairWith(device_port, &wrong);
    try pair.host.waitPairing(.{ .error_is = "wrong_code" });
    try pair.device.waitPairing(.closed);

    try pair.host.pairWith(device_port, &code);
    try pair.host.waitPairing(.{ .error_is = "not_open" });
}

test "a wrong code on a device with no key closes the window, and it says not_open after that" {
    var device = try Harness.startOnPort(device_port);
    defer device.deinit();
    var host = try Harness.startOnPort(host_port);
    defer host.deinit();

    try device.send("pair_code", "");
    const code = try device.pairingCode();
    var wrong = code;
    wrong[5] = '0' + (wrong[5] - '0' + 1) % 10;
    try host.pairWith(device_port, &wrong);
    try host.waitPairing(.{ .error_is = "wrong_code" });
    try device.waitPairing(.closed);

    try host.pairWith(device_port, &code);
    try host.waitPairing(.{ .error_is = "not_open" });
    var names = try host.keyNames();
    defer Harness.freeNames(host.gpa, &names);
    try std.testing.expectEqual(0, names.items.len);
}

test "keys survive a restart and the port is open right after it" {
    var pair = try pairedPair();
    defer pair.host.deinit();
    defer pair.device.deinit();
    const before = try expectOneKey(&pair.device);
    defer pair.device.gpa.free(before);

    try pair.device.stop();
    try std.testing.expect(!pair.host.canConnect(device_port));
    try pair.device.restart();
    try pair.device.waitPortOpen(device_port);

    const after = try expectOneKey(&pair.device);
    defer pair.device.gpa.free(after);
    try std.testing.expectEqualStrings(before, after);
    const host_psk = try expectOneKey(&pair.host);
    defer pair.host.gpa.free(host_psk);
    try std.testing.expectEqualStrings(before, host_psk);
}

/// The name the other daemon paired under, from the only key file. The caller frees it.
fn peerName(h: *Harness) ![]u8 {
    var names = try h.keyNames();
    defer Harness.freeNames(h.gpa, &names);
    try std.testing.expectEqual(1, names.items.len);
    return h.gpa.dupe(u8, std.mem.cutSuffix(u8, names.items[0], ".json").?);
}

test "a device goes idle, offline when it's killed, idle again after a restart, and unpairs on both ends" {
    var pair = try pairedPair();
    defer pair.host.deinit();
    defer pair.device.deinit();
    const name = try peerName(&pair.host);
    defer pair.host.gpa.free(name);
    try pair.host.listDevice(name, device_port);
    try pair.host.waitDevice("idle", true);

    try pair.device.stop();
    try pair.host.waitDevice("offline", true);
    try pair.device.restart();
    try pair.host.waitDevice("idle", true);

    const unpair = try std.fmt.allocPrint(pair.host.gpa, "\"name\":\"{s}\"", .{name});
    defer pair.host.gpa.free(unpair);
    try pair.host.send("unpair", unpair);
    try pair.host.waitDevice("unpaired", false);
    try pair.host.waitNoKeys();
    try pair.device.waitNoKeys();
}

test "a host that restarts still knows what an offline device can do" {
    var pair = try pairedPair();
    defer pair.host.deinit();
    defer pair.device.deinit();
    const name = try peerName(&pair.host);
    defer pair.host.gpa.free(name);
    try pair.host.listDevice(name, device_port);
    try pair.host.waitDevice("idle", true);

    try pair.device.stop();
    try pair.host.stop();
    try pair.host.restart();
    // The second address tells the new file from the one of the daemon before.
    try pair.host.listTwoPorts(name, .{ device_port, device_port + 1 });
    const second = std.fmt.comptimePrint("127.0.0.1:{d}", .{device_port + 1});
    try pair.host.waitDevicesFile(&.{ second, "\"state\":\"offline\"", "\"libx264\"", "\"features\":[\"setts\",\"drop\"]" });
}

test "a device busy with its own render says so" {
    var pair = try pairedPair();
    defer pair.host.deinit();
    defer pair.device.deinit();
    const name = try peerName(&pair.host);
    defer pair.host.gpa.free(name);
    try pair.host.listDevice(name, device_port);
    try pair.host.waitDevice("idle", true);

    const input = try slowInput(&pair.device);
    defer pair.device.gpa.free(input);
    const temp = try pair.device.path("out.mkv");
    defer pair.device.gpa.free(temp);
    try pair.device.send("devices", "\"grace\":60,\"unreachable\":\"next\",\"list\":[{\"name\":\"local\",\"addresses\":[],\"on\":true}]");
    try pair.device.submit("b1", &slow, input, temp, null);
    try pair.host.waitDevice("busy", true);
    try pair.device.waitFor("b1", .{ .state = "done" });
    try pair.host.waitDevice("idle", true);
}

/// Two paired daemons with a `Proxy` between them, the host lists the device through it.
const Lab = struct {
    host: Harness,
    device: Harness,
    proxy: *Proxy,
    name: []u8,

    fn init(grace_s: u32, with_local: bool) !Lab {
        var pair = try pairedPair();
        errdefer pair.host.deinit();
        errdefer pair.device.deinit();
        const name = try peerName(&pair.host);
        errdefer pair.host.gpa.free(name);
        const proxy = try Proxy.start(pair.host.gpa, pair.host.io, device_port);
        errdefer proxy.stop();
        try pair.host.listDevices(name, proxy.port(), grace_s, with_local);
        try pair.host.waitDevice("idle", true);
        return .{ .host = pair.host, .device = pair.device, .proxy = proxy, .name = name };
    }

    fn deinit(lab: *Lab) void {
        lab.host.gpa.free(lab.name);
        lab.host.deinit();
        lab.device.deinit();
        lab.proxy.stop();
    }

    fn expectOn(lab: *Lab, id: []const u8, device: []const u8) !void {
        const on = try lab.host.queueField(id, "running_on");
        defer lab.host.gpa.free(on);
        try std.testing.expectEqualStrings(device, std.mem.trim(u8, on, "\""));
    }
};

test "a job renders on a device, survives a cut mid upload, mid render and mid download, and ack cleans up" {
    var lab = try Lab.init(60, false);
    defer lab.deinit();
    const h = &lab.host;
    const secs = 4;
    const input = try h.makeBigInput("in.mkv", secs);
    defer h.gpa.free(input);
    const size = (try std.Io.Dir.cwd().statFile(h.io, input, .{})).size;
    const temp = try h.path("out.mkv");
    defer h.gpa.free(temp);

    lab.proxy.setRate(5 * 1024 * 1024);
    try h.submit("d1", &.{ "/not/here/ffmpeg", "-y", "-readrate", "1", "-i", "{input}", "-c", "copy", "{output}" }, input, temp, null);
    try h.waitMoved("d1", "uploading", 2 * 1024 * 1024);
    lab.proxy.cut();
    try h.waitFor("d1", .{ .state = "rendering" });
    try lab.expectOn("d1", lab.name);
    // Resumed: starting over would have sent the first part twice.
    try std.testing.expect(lab.proxy.sent.load(.monotonic) < size + 5 * 1024 * 1024);
    try h.waitProgress("d1");
    lab.proxy.cut();
    try h.waitMoved("d1", "downloading", 2 * 1024 * 1024);
    lab.proxy.cut();
    try h.waitFor("d1", .{ .state = "done" });
    try std.testing.expectEqual(secs * frames, try h.countFrames(temp));
    try std.testing.expectEqual(1, try lab.device.countInLog("rendering, ffmpeg"));
    try std.testing.expectEqual(3, try h.countInLog("disconnected from device"));

    try h.touchClient();
    try h.send("claim", "\"id\":\"d1\"");
    try h.waitFor("d1", .{ .claimed_by = h.client });
    // Kept until the ack, only its ffmpeg is over.
    try std.testing.expectError(error.NoPid, lab.device.guestPid("d1"));
    try h.send("ack", "\"id\":\"d1\"");
    try h.waitFor("d1", .gone);
    try lab.device.waitNoGuest("d1");
    try h.expectExists(temp);
}

const copy_args = [_][]const u8{ "ffmpeg", "-y", "-i", "{input}", "-c", "copy", "{output}" };

fn expectDeleted(h: *Harness, file: []const u8) !void {
    for (0..100) |_| {
        h.expectExists(file) catch return;
        try h.sleep(50);
    }
    return error.StillThere;
}

test "a device gets only the part a render reads, with no player open, and the cut is deleted after" {
    var lab = try Lab.init(60, false);
    defer lab.deinit();
    const h = &lab.host;
    const input = try h.makeInputSecs("in.mkv", 4);
    defer h.gpa.free(input);
    const temp = try h.path("out.mkv");
    defer h.gpa.free(temp);
    const cut = try h.path("out_cut1.mkv");
    defer h.gpa.free(cut);
    try h.submitCuttable("c1", &copy_args, input, temp, "matroska,webm");
    try h.waitFor("c1", .{ .state = "done" });
    try lab.expectOn("c1", lab.name);
    try std.testing.expectEqual(frames, try h.countFrames(temp));
    try h.waitLogged(cut);
    try expectDeleted(h, cut);
    try h.expectExists(input);
}

test "a device gets the whole input when its cut can't be made" {
    var lab = try Lab.init(60, false);
    defer lab.deinit();
    const h = &lab.host;
    const secs = 3;
    const input = try h.makeInputSecs("in.mkv", secs);
    defer h.gpa.free(input);
    const temp = try h.path("out.mkv");
    defer h.gpa.free(temp);
    try h.submitCuttable("c1", &copy_args, input, temp, "avi");
    try h.waitLogged("job c1: its cut can't be made (extract_container");
    try h.waitFor("c1", .{ .state = "done" });
    try std.testing.expectEqual(secs * frames, try h.countFrames(temp));
    try h.waitDevice("idle", true);
}

test "a device out of reach for the grace loses its job, and its old copy is cancelled when it's back" {
    var lab = try Lab.init(2, true);
    defer lab.deinit();
    const h = &lab.host;
    const input = try h.makeInputSecs("in.mkv", 20);
    defer h.gpa.free(input);
    const temp = try h.path("out.mkv");
    defer h.gpa.free(temp);
    try h.submit("g1", &slow, input, temp, null);
    try h.waitProgress("g1");
    try lab.expectOn("g1", lab.name);
    const old = try lab.device.guestPid("g1");

    lab.proxy.block(true);
    try h.waitFor("g1", .running_pid);
    try lab.expectOn("g1", "local");
    try std.testing.expect(lab.device.pidAlive(old));

    lab.proxy.block(false);
    try lab.device.waitDead(old);
    try lab.device.waitNoGuest("g1");
    try h.waitFor("g1", .{ .state = "done" });
    try std.testing.expectEqual(200, try h.countFrames(temp));
    try std.testing.expectEqual(1, try h.countJobs("g1"));
}

fn expectLogged(h: *Harness, comptime fmt: []const u8, what: []const u8) !void {
    var buf: [64]u8 = undefined;
    const text = try std.fmt.bufPrint(&buf, fmt, .{what});
    errdefer std.debug.print("not once in the log: {s}\n", .{text});
    try std.testing.expectEqual(1, try h.countInLog(text));
}

test "pause, resume, replace and cancel reach a job on a device" {
    var lab = try Lab.init(60, false);
    defer lab.deinit();
    const h = &lab.host;
    const input = try h.makeInputSecs("in.mkv", 20);
    defer h.gpa.free(input);
    const temp = try h.path("out.mkv");
    defer h.gpa.free(temp);
    try h.submit("p1", &slow, input, temp, null);
    try h.waitProgress("p1");
    const first = try lab.device.guestPid("p1");
    try h.send("pause", "\"id\":\"p1\"");
    try h.sleep(1500);
    try std.testing.expect(try lab.device.isStopped(first));
    lab.proxy.cut();
    try h.sleep(2500);
    try std.testing.expect(try lab.device.isStopped(first));
    try h.waitFor("p1", .{ .state = "paused" });
    try h.send("resume", "\"id\":\"p1\"");
    try h.sleep(1500);
    try std.testing.expect(!try lab.device.isStopped(first));
    for ([_][]const u8{ "paused", "resumed" }) |what| {
        try expectLogged(h, "job p1: {s} on ", what);
        try expectLogged(&lab.device, ": {s}\n", what);
    }

    try h.replace("p1", &slow, input, temp);
    try lab.device.waitDead(first);
    try h.waitProgress("p1");
    try h.waitFor("p1", .{ .state = "rendering" });
    const second = try lab.device.guestPid("p1");
    try std.testing.expect(first != second);
    try h.send("cancel", "\"id\":\"p1\"");
    try h.waitFor("p1", .gone);
    try lab.device.waitDead(second);
    try lab.device.waitNoGuest("p1");
    try std.testing.expectError(error.FileNotFound, h.expectExists(temp));
    try h.waitDevice("idle", true);
}

test "a paused machine freezes its render until it's resumed and stays paused over a restart" {
    var h = try Harness.start();
    defer h.deinit();
    errdefer h.dumpLog();
    const input = try slowInput(&h);
    defer h.gpa.free(input);
    const temp = try h.path("out.mkv");
    defer h.gpa.free(temp);
    try h.submit("m1", &slow, input, temp, null);
    try h.waitFor("m1", .running_pid);
    const first = try h.jobPid("m1");
    try h.sleep(300);
    try h.send("machine_pause", "\"when_done\":false");
    try h.waitFor("m1", .{ .state = "paused" });
    try h.sleep(500);
    try std.testing.expect(try h.isStopped(first));
    try h.send("machine_resume", "");
    try h.waitFor("m1", .{ .state = "rendering" });
    try h.sleep(500);
    try std.testing.expect(!try h.isStopped(first));

    try h.send("machine_pause", "\"when_done\":false");
    try h.waitFor("m1", .{ .state = "paused" });
    try h.stop();
    try h.restart();
    try h.waitFor("m1", .{ .state = "waiting" });
    try h.sleep(1500);
    try h.waitFor("m1", .{ .state = "waiting" });
    try h.send("machine_resume", "");
    try h.waitFor("m1", .{ .state = "done" });
    try std.testing.expectEqual(slow_frames, try h.countFrames(temp));
}

test "a paused device gives its render back and the next device takes it" {
    var lab = try Lab.init(60, true);
    defer lab.deinit();
    const h = &lab.host;
    errdefer h.dumpLog();
    errdefer lab.device.dumpLog();
    const input = try slowInput(h);
    defer h.gpa.free(input);
    const temp = try h.path("out.mkv");
    defer h.gpa.free(temp);
    try h.submit("m2", &slow, input, temp, null);
    try h.waitProgress("m2");
    try lab.expectOn("m2", lab.name);
    const old = try lab.device.guestPid("m2");
    try lab.device.send("machine_pause", "\"when_done\":false");
    try h.waitFor("m2", .running_pid);
    try lab.expectOn("m2", "local");
    try lab.device.waitDead(old);
    try lab.device.waitNoGuest("m2");
    try h.waitDevice("paused", true);
    try h.waitFor("m2", .{ .state = "done" });
    try std.testing.expectEqual(slow_frames, try h.countFrames(temp));
    try lab.device.send("machine_resume", "");
    try h.waitDevice("idle", true);
}

test "p in a terminal asks about the render of another machine, waiting pauses once it's done" {
    var lab = try Lab.init(60, false);
    defer lab.deinit();
    const h = &lab.host;
    const d = &lab.device;
    errdefer h.dumpLog();
    errdefer d.dumpLog();
    try d.stop();
    d.kind = .terminal;
    try d.restart();
    try d.waitOutput("p pause, P pause queue");
    try d.press("P");
    try d.waitOutput("p pause, P resume queue");
    try std.testing.expectEqual(1, try d.countInLog("queue paused"));
    try d.press("P");
    try d.waitLogged("queue resumed");
    // The status follows a moment later.
    try h.sleep(1000);
    try h.waitDevice("idle", true);
    const input = try slowInput(h);
    defer h.gpa.free(input);
    const temp = try h.path("out.mkv");
    defer h.gpa.free(temp);
    try h.submit("m3", &slow, input, temp, null);
    try h.waitProgress("m3");
    // The status follows a moment later.
    try h.sleep(1000);
    try d.waitOutput("rendering for another machine");
    try d.waitOutput("from ");
    try d.press("p");
    try d.waitOutput("c cancel it, w wait for it, Esc back");
    try d.press("w");
    try d.waitOutput("pauses when done");
    try h.submit("m4", &slow, input, temp, null);
    try h.waitFor("m3", .{ .state = "done" });
    try std.testing.expectEqual(slow_frames, try h.countFrames(temp));
    try d.waitOutput("\x1b[33mpaused\x1b[0m");
    try h.waitDevice("paused", true);
    try h.waitFor("m4", .{ .state = "waiting" });
    try d.press("p");
    try h.waitProgress("m4");
    try h.sleep(1000);
    try d.press("p");
    try h.sleep(500);
    try d.press("c");
    try h.waitFor("m4", .{ .state = "waiting" });
    try h.waitDevice("paused", true);
}

test "a job goes on after the host restarts, and is rendered again after the device was killed" {
    var lab = try Lab.init(60, false);
    defer lab.deinit();
    const h = &lab.host;
    const input = try slowInput(h);
    defer h.gpa.free(input);
    const temp = try h.path("out.mkv");
    defer h.gpa.free(temp);
    try h.submit("r1", &slow, input, temp, null);
    try h.waitProgress("r1");
    const first = try lab.device.guestPid("r1");

    try h.stop();
    try h.restart();
    try h.listDevices(lab.name, lab.proxy.port(), 60, false);
    try h.waitDevice("busy", true);
    try h.sleep(500);
    try std.testing.expectEqual(first, try lab.device.guestPid("r1"));

    try lab.device.restart();
    try h.waitFor("r1", .{ .state = "done" });
    try std.testing.expect(!lab.device.pidAlive(first));
    try std.testing.expectEqual(slow_frames, try h.countFrames(temp));
    try std.testing.expectEqual(2, try lab.device.countInLog("rendering, ffmpeg"));
}

test "a job whose ffmpeg fails on a device is failed with that log" {
    var lab = try Lab.init(60, false);
    defer lab.deinit();
    const h = &lab.host;
    const input = try h.makeInput("in.mkv");
    defer h.gpa.free(input);
    const temp = try h.path("out.mkv");
    defer h.gpa.free(temp);
    try h.submit("f1", &.{ "ffmpeg", "-y", "-i", "{input}", "-no_such_option", "1", "{output}" }, input, temp, null);
    try h.waitFor("f1", .{ .error_is = "ffmpeg" });
    const log = try h.jobFileText("f1", "log");
    defer h.gpa.free(log);
    try std.testing.expect(std.mem.find(u8, log, "no_such_option") != null);
    try lab.device.waitNoGuest("f1");
}

test "two devices with the same hostname pair side by side once the first is renamed, which its render survives" {
    var pair = try pairedPair();
    defer pair.host.deinit();
    defer pair.device.deinit();
    const h = &pair.host;
    const hostname = try peerName(h);
    defer h.gpa.free(hostname);
    try h.listDevice(hostname, device_port);
    try h.waitDevice("idle", true);
    const input = try h.makeInputSecs("in.mkv", 20);
    defer h.gpa.free(input);
    const temp = try h.path("out.mkv");
    defer h.gpa.free(temp);
    try h.submit("n1", &slow, input, temp, null);
    try h.waitProgress("n1");
    const pid = try pair.device.guestPid("n1");

    try h.rename(hostname, "phone-1");
    try h.waitDeviceNamed(0, "phone-1", "busy");
    try h.listDevice("phone-1", device_port);

    var second = try Harness.startOnPort(pair_command_port);
    defer second.deinit();
    try second.send("pair_code", "");
    const code = try second.pairingCode();
    try h.pairWith(pair_command_port, &code);
    try second.waitPairing(.paired);
    const list = try std.fmt.allocPrint(h.gpa, "\"grace\":60,\"unreachable\":\"next\",\"list\":[{{\"name\":\"phone-1\",\"addresses\":[\"127.0.0.1:{d}\"],\"on\":true}},{{\"name\":\"{s}\",\"addresses\":[\"127.0.0.1:{d}\"],\"on\":true}}]", .{ device_port, hostname, pair_command_port });
    defer h.gpa.free(list);
    try h.send("devices", list);
    try h.waitDeviceNamed(1, hostname, "idle");
    try h.waitDeviceNamed(0, "phone-1", "busy");
    try std.testing.expectEqual(pid, try pair.device.guestPid("n1"));

    try h.waitFor("n1", .{ .state = "done" });
    const on = try h.queueField("n1", "running_on");
    defer h.gpa.free(on);
    try std.testing.expectEqualStrings("\"phone-1\"", on);
    try std.testing.expectEqual(200, try h.countFrames(temp));
    try std.testing.expectEqual(0, try h.countInLog("disconnected from device"));
}

test "a second device with a taken name waits until it's dropped, kept under another name or replaces the first" {
    var pair = try pairedPair();
    defer pair.host.deinit();
    defer pair.device.deinit();
    const h = &pair.host;
    const hostname = try peerName(h);
    defer h.gpa.free(hostname);
    const first = try expectOneKey(h);
    defer h.gpa.free(first);
    try h.listDevice(hostname, device_port);
    try h.waitDevice("idle", true);
    var second = try Harness.startOnPort(pair_command_port);
    defer second.deinit();

    try pairTaken(h, &second);
    try h.send("pair_drop", "");
    try second.waitNoKeys();
    try h.waitPairing(.not_taken);
    try expectSameKey(first, h, hostname);

    try pairTaken(h, &second);
    try h.send("pair_keep", "\"to\":\"phone-2\"");
    try h.waitPairing(.paired);
    try expectSameKey(first, h, hostname);
    const kept = try expectOneKey(&second);
    defer h.gpa.free(kept);
    try expectSameKey(kept, h, "phone-2");

    // Pairing it again asks nothing, it stays phone-2.
    try second.send("pair_code", "");
    const code = try second.pairingCode();
    try h.pairWith(pair_command_port, &code);
    try second.waitPairing(.closed);
    try h.waitPairing(.paired);
    const again = try expectOneKey(&second);
    defer h.gpa.free(again);
    try std.testing.expect(!std.mem.eql(u8, kept, again));
    try waitSameKey(again, h, "phone-2");
    try expectSameKey(first, h, hostname);

    try h.send("unpair", "\"name\":\"phone-2\"");
    try pairTaken(h, &second);
    const replace = try std.fmt.allocPrint(h.gpa, "\"to\":\"{s}\"", .{hostname});
    defer h.gpa.free(replace);
    try h.send("pair_keep", replace);
    try h.waitPairing(.paired);
    const new = try expectOneKey(&second);
    defer h.gpa.free(new);
    try expectSameKey(new, h, hostname);
    try h.listDevice(hostname, pair_command_port);
    try h.waitDevice("idle", true);
}

fn pairTaken(h: *Harness, device: *Harness) !void {
    try device.send("pair_code", "");
    const code = try device.pairingCode();
    try h.pairWith(pair_command_port, &code);
    try h.waitPairing(.taken);
    try h.waitPairing(.{ .error_is = "name_taken" });
    try device.waitPairing(.closed);
}

/// Like `expectSameKey`, the host stores a key a moment after the device.
fn waitSameKey(psk: []const u8, h: *Harness, name: []const u8) !void {
    var tries: usize = 0;
    while (true) : (tries += 1) {
        return expectSameKey(psk, h, name) catch |e| {
            if (tries >= 50) return e;
            try h.sleep(100);
            continue;
        };
    }
}

fn expectSameKey(psk: []const u8, h: *Harness, name: []const u8) !void {
    const file = try std.fmt.allocPrint(h.gpa, "{s}.json", .{name});
    defer h.gpa.free(file);
    const stored = try h.keyPsk(file);
    defer h.gpa.free(stored);
    try std.testing.expectEqualStrings(psk, stored);
}

test "a render goes on when the device's address changes, and over the second address when the first dies" {
    var lab = try Lab.init(60, false);
    defer lab.deinit();
    const h = &lab.host;
    const input = try h.makeInputSecs("in.mkv", 20);
    defer h.gpa.free(input);
    const temp = try h.path("out.mkv");
    defer h.gpa.free(temp);
    try h.submit("a1", &slow, input, temp, null);
    try h.waitProgress("a1");

    const second = try Proxy.start(h.gpa, h.io, device_port);
    defer second.stop();
    try h.listDevice(lab.name, second.port());
    try waitConnectedAt(h, second.port());
    try h.listTwoPorts(lab.name, .{ second.port(), device_port });
    second.block(true);
    try waitConnectedAt(h, device_port);

    try h.waitFor("a1", .{ .state = "done" });
    try std.testing.expectEqual(200, try h.countFrames(temp));
    try std.testing.expectEqual(1, try lab.device.countInLog("rendering, ffmpeg"));
    try std.testing.expectEqual(2, try h.countInLog("disconnected from device"));
}

/// Waits up to 10 s until a connection to a device at `port` was logged.
fn waitConnectedAt(h: *Harness, port: u16) !void {
    var buffer: [32]u8 = undefined;
    const text = try std.fmt.bufPrint(&buffer, " at 127.0.0.1:{d}", .{port});
    for (0..100) |_| {
        if (try h.countInLog(text) > 0) return;
        try h.sleep(100);
    }
    h.dumpLog();
    return error.Timeout;
}

test "a device renames its host mid render, the host comes back and gets the output" {
    var lab = try Lab.init(60, false);
    defer lab.deinit();
    const h = &lab.host;
    const input = try h.makeInputSecs("in.mkv", 20);
    defer h.gpa.free(input);
    const temp = try h.path("out.mkv");
    defer h.gpa.free(temp);
    try h.submit("m1", &slow, input, temp, null);
    try h.waitProgress("m1");
    try lab.device.rename(lab.name, "desktop");
    try h.waitFor("m1", .{ .state = "done" });
    try std.testing.expectEqual(200, try h.countFrames(temp));
    try std.testing.expectEqual(1, try lab.device.countInLog("rendering, ffmpeg"));
    try std.testing.expectEqual(1, try lab.device.countInLog("host desktop connected"));
}

test "tachytome pair starts a daemon, shows the code and exits 0 once a host pairs" {
    var shown = try Harness.startPairCommand(pair_command_port);
    defer shown.deinit();
    var host = try Harness.startOnPort(host_port);
    defer host.deinit();

    const code = try shown.pairingCode();
    try host.pairWith(pair_command_port, &code);
    try std.testing.expectEqual(0, try shown.waitExit());

    const out = try shown.pairOutput();
    defer shown.gpa.free(out);
    const expected = try std.fmt.allocPrint(shown.gpa, "Pairing code: {s} (valid for", .{code});
    defer shown.gpa.free(expected);
    try std.testing.expect(std.mem.startsWith(u8, out, expected));
    try std.testing.expect(std.mem.indexOf(u8, out, "\nPaired with ") != null);
    try host.waitPairing(.paired);
    shown.stopBackground();
}

test "tachytome pair asks about a request, and a y there and a yes from the host pair them" {
    var shown = try Harness.startPairCommand(pair_command_port);
    defer shown.deinit();
    var host = try Harness.startOnPort(host_port);
    defer host.deinit();
    _ = try shown.pairingCode();

    try host.askDevice(pair_command_port);
    try host.waitPairing(.request);
    const request = try host.pairingRequest();
    const expected = try std.fmt.allocPrint(shown.gpa, "wants to pair, number: {s}\n", .{request.number});
    defer shown.gpa.free(expected);
    try shown.waitOutput(expected);
    try shown.typeLine("y");
    try shown.waitOutput("\nWaiting for ");
    try host.answerRequest(&request.id, true);
    try std.testing.expectEqual(0, try shown.waitExit());
    try shown.waitOutput("\nPaired with ");
    try host.waitPairing(.paired);
    shown.stopBackground();
}

test "tachytome pair in a terminal counts down on one line" {
    var shown = try Harness.startPairInTerminal(pair_command_port);
    defer shown.deinit();
    var host = try Harness.startOnPort(host_port);
    defer host.deinit();
    const code = try shown.pairingCode();
    var expected: [64]u8 = undefined;
    try shown.waitOutput(try std.fmt.bufPrint(&expected, "\rPairing code: {s} (valid for 116 s)", .{code}));
    try host.pairWith(pair_command_port, &code);
    try std.testing.expectEqual(0, try shown.waitExit());
    try shown.waitOutput("\rPaired with ");
    shown.stopBackground();
}

test "in an attached terminal c shows a code, y answers a request and a adds a device" {
    var shown = try Harness.startInTerminalOnPort(device_port);
    defer shown.deinit();
    errdefer shown.dumpLog();
    var other = try Harness.startOnPort(host_port);
    defer other.deinit();
    try shown.waitOutput("listening on port");

    try shown.press("c");
    const code = try shown.pairingCode();
    var expected: [64]u8 = undefined;
    try shown.waitOutput(try std.fmt.bufPrint(&expected, "Pairing code: {s} (valid for 117 s)", .{code}));

    try other.askDevice(device_port);
    try other.waitPairing(.request);
    const request = try other.pairingRequest();
    try shown.waitLogged("run tachytome to answer");
    try shown.waitOutput(try std.fmt.bufPrint(&expected, " show {s} too? y accept, n refuse", .{request.number}));
    try shown.press("y");
    try shown.waitOutput("Accepted, waiting for its yes");
    try other.answerRequest(&request.id, true);
    try other.waitPairing(.paired);
    try shown.waitOutput("paired with host ");

    try other.send("pair_code", "");
    const wanted = try other.pairingCode();
    try shown.press("a");
    try shown.waitOutput("Address of the device");
    try shown.press(try std.fmt.bufPrint(&expected, "127.0.0.1:{d}\n", .{host_port}));
    try shown.waitOutput("Code 127.0.0.1:");
    try shown.press(&wanted);
    try shown.press("\n");
    try shown.waitOutput("Added ");

    // The new device is under this machine, which is picked.
    const name = try peerName(&shown);
    defer shown.gpa.free(name);
    try shown.waitDeviceNamed(1, name, "idle");
    try shown.sleep(1500);
    try shown.press("j");
    try shown.waitOutput("Enter turn off, d remove");
    try shown.press("\n");
    try shown.waitDeviceNamed(1, name, "off");
    try shown.waitOutput("Enter turn on, d remove");
    try shown.press("d");
    try shown.waitOutput("Remove and unpair ");
    try shown.press("y");
    try shown.waitOutput("Removed ");
    try shown.press("q");
    try std.testing.expectEqual(0, try shown.waitExit());
}

test "the settings in an attached terminal change what the daemon does" {
    var h = try Harness.startInTerminal();
    defer h.deinit();
    errdefer h.dumpLog();
    try h.waitOutput("q leave, Ctrl+C stop");
    try h.waitLogged("remote is on");
    try h.sleep(1500);
    // This machine, then the settings.
    try h.press("j");
    try h.sleep(300);
    try h.press("\n");
    try h.waitLogged("remote is off");
    try h.press("j");
    try h.sleep(300);
    try h.press("\n");
    try h.waitLogged("farm is on");
    try h.waitOutput("Remote is off, a farm needs it on");
    try h.press("j");
    try h.sleep(300);
    try h.press("\n");
    try h.waitLogged("options read");
    try h.command(&.{"set"}, 0, "farm-renders on");
    try h.press("q");
    try std.testing.expectEqual(0, try h.waitExit());
}

/// A host whose only device is a farm, which has one worker and renders itself too. All have the same hostname,
/// so the farm calls the host `host`.
const FarmLab = struct {
    host: Harness,
    farm: Harness,
    worker: Harness,
    /// What the host calls the farm, and the farm the worker.
    name: []u8,

    const worker_port = pair_command_port;

    fn init() !FarmLab {
        var pair = try pairedPair();
        errdefer pair.host.deinit();
        errdefer pair.device.deinit();
        const name = try peerName(&pair.host);
        errdefer pair.host.gpa.free(name);
        try pair.device.rename(name, "host");
        try pair.host.listDevices(name, device_port, 60, false);
        var worker = try Harness.startOnPort(worker_port);
        errdefer worker.deinit();
        try worker.send("pair_code", "");
        const code = try worker.pairingCode();
        try pair.device.pairWith(worker_port, &code);
        try worker.waitPairing(.paired);
        try pair.device.waitPairing(.paired);
        try pair.device.command(&.{ "set", "farm-renders", "on" }, 0, "farm-renders is on");
        try pair.device.makeFarm(name, worker_port);
        try pair.device.waitDevice("idle", true);
        try pair.host.waitDevice("idle", true);
        // The host hears about the second place a moment later.
        try pair.host.sleep(1000);
        return .{ .host = pair.host, .farm = pair.device, .worker = worker, .name = name };
    }

    fn deinit(lab: *FarmLab) void {
        lab.host.gpa.free(lab.name);
        lab.host.deinit();
        lab.farm.deinit();
        lab.worker.deinit();
    }

    fn dump(lab: *FarmLab) void {
        for ([_]*Harness{ &lab.host, &lab.farm, &lab.worker }) |h| h.dumpLog();
    }
};

test "a farm renders two jobs of a host at once, one on its worker and one itself, a third waits" {
    var lab = try FarmLab.init();
    defer lab.deinit();
    errdefer lab.dump();
    const h = &lab.host;
    const input = try slowInput(h);
    defer h.gpa.free(input);
    var temps: [3][]u8 = undefined;
    const ids = [_][]const u8{ "f1", "f2", "f3" };
    for (ids, &temps) |id, *temp| {
        var buf: [16]u8 = undefined;
        temp.* = try h.path(try std.fmt.bufPrint(&buf, "{s}.mkv", .{id}));
        try h.submit(id, &slow, input, temp.*, "libx264");
    }
    defer for (temps) |temp| h.gpa.free(temp);
    try h.waitProgress("f1");
    try h.waitProgress("f2");
    try h.waitFor("f3", .{ .state = "waiting" });
    _ = try lab.worker.guestPid("f1");
    try std.testing.expectEqual(1, try lab.farm.countInLog("job f2: rendering, ffmpeg"));
    // What a host sent is no business of the farm's own clients.
    try std.testing.expectEqual(0, try lab.farm.countJobs("f1"));
    for (ids, temps) |id, temp| {
        try h.waitFor(id, .{ .state = "done" });
        try std.testing.expectEqual(slow_frames, try h.countFrames(temp));
        var buf: [32]u8 = undefined;
        const fields = try std.fmt.bufPrint(&buf, "\"id\":\"{s}\"", .{id});
        try h.send("claim", fields);
        try h.waitFor(id, .{ .claimed_by = h.client });
        try h.send("ack", fields);
        try lab.farm.waitNoGuest(id);
        try lab.worker.waitNoGuest(id);
    }
}

test "pause, resume and cancel reach a job through a farm, a paused worker hands it to the next" {
    var lab = try FarmLab.init();
    defer lab.deinit();
    errdefer lab.dump();
    const h = &lab.host;
    const input = try h.makeInputSecs("in.mkv", 20);
    defer h.gpa.free(input);
    const temp = try h.path("out.mkv");
    defer h.gpa.free(temp);
    try h.submit("f1", &slow, input, temp, null);
    try h.waitProgress("f1");
    const first = try lab.worker.guestPid("f1");
    try h.send("pause", "\"id\":\"f1\"");
    try h.sleep(2000);
    try std.testing.expect(try lab.worker.isStopped(first));
    try h.send("resume", "\"id\":\"f1\"");
    try h.sleep(2000);
    try std.testing.expect(!try lab.worker.isStopped(first));

    try lab.worker.send("machine_pause", "\"when_done\":false");
    try lab.worker.waitDead(first);
    try lab.farm.waitLogged("job f1: rendering, ffmpeg");
    try h.waitFor("f1", .{ .state = "rendering" });
    // The farm's own machine paused leaves nobody, so the host gets it back.
    try lab.farm.send("machine_pause", "\"when_done\":false");
    try h.waitFor("f1", .{ .state = "waiting" });
    try h.waitDevice("paused", true);
    try lab.farm.waitNoGuest("f1");
    try lab.worker.send("machine_resume", "");
    try h.waitProgress("f1");
    const second = try lab.worker.guestPid("f1");
    try h.send("cancel", "\"id\":\"f1\"");
    try lab.worker.waitDead(second);
    try lab.worker.waitNoGuest("f1");
    try lab.farm.waitNoGuest("f1");
    try h.waitDevice("idle", true);
}

test "a render goes on while its farm restarts, and one that is no farm any more renders it itself" {
    var lab = try FarmLab.init();
    defer lab.deinit();
    errdefer lab.dump();
    const h = &lab.host;
    const input = try slowInput(h);
    defer h.gpa.free(input);
    const temp = try h.path("out.mkv");
    defer h.gpa.free(temp);
    try h.submit("f1", &slow, input, temp, null);
    try h.waitProgress("f1");
    const ffmpeg = try lab.worker.guestPid("f1");
    try lab.farm.restart();
    try lab.farm.waitLogged("job f1: rendering on");
    try std.testing.expectEqual(ffmpeg, try lab.worker.guestPid("f1"));
    try h.waitFor("f1", .{ .state = "done" });
    try std.testing.expectEqual(slow_frames, try h.countFrames(temp));
    try std.testing.expectEqual(1, try h.countJobs("f1"));

    const other = try h.path("other.mkv");
    defer h.gpa.free(other);
    try h.submit("f2", &slow, input, other, null);
    try h.waitProgress("f2");
    try lab.farm.send("farm", "\"on\":false");
    try lab.worker.waitNoGuest("f2");
    try h.waitFor("f2", .{ .state = "done" });
    try std.testing.expectEqual(slow_frames, try h.countFrames(other));
    try std.testing.expectEqual(1, try lab.farm.countInLog("job f2 of host: rendering, ffmpeg"));
}

test "with on-restart give-back a restarted farm hands its jobs back, they start over" {
    var lab = try FarmLab.init();
    defer lab.deinit();
    errdefer lab.dump();
    const h = &lab.host;
    const input = try slowInput(h);
    defer h.gpa.free(input);
    const temp = try h.path("out.mkv");
    defer h.gpa.free(temp);
    try lab.farm.command(&.{ "set", "on-restart", "later" }, 1, "tachytome set on-restart render|give-back");
    try lab.farm.command(&.{ "set", "on-restart", "give-back" }, 0, "on-restart is give-back");
    try lab.farm.command(&.{"set"}, 0, "farm-renders on  (on|off)");
    try h.submit("f1", &slow, input, temp, null);
    try h.waitProgress("f1");
    const ffmpeg = try lab.worker.guestPid("f1");
    try lab.farm.restart();
    try lab.farm.waitLogged("job f1: given back to host");
    try lab.worker.waitDead(ffmpeg);
    try h.waitFor("f1", .{ .state = "done" });
    try std.testing.expectEqual(slow_frames, try h.countFrames(temp));
    try std.testing.expectEqual(2, try h.countInLog("job f1: given to"));
}

test "a job goes through two farms that know each other, never in a circle, and they count the worker once" {
    var host = try Harness.startOnPort(host_port);
    defer host.deinit();
    var first = try Harness.startOnPort(device_port);
    defer first.deinit();
    var second = try Harness.startOnPort(second_farm_port);
    defer second.deinit();
    var worker = try Harness.startOnPort(FarmLab.worker_port);
    defer worker.deinit();
    errdefer for ([_]*Harness{ &host, &first, &second, &worker }) |h| h.dumpLog();
    try second.introduce(&worker, FarmLab.worker_port, "worker", "second");
    try first.introduce(&second, second_farm_port, "second", "first");
    try second.introduce(&first, device_port, "first", "second");
    try host.introduce(&first, device_port, "first", "host");
    for ([_]*Harness{ &first, &second }) |farm| try farm.command(&.{ "farm", "on" }, 0, "This machine is a farm");
    try second.writeList(&.{ .{ .name = "first", .port = device_port }, .{ .name = "worker", .port = FarmLab.worker_port } }, true);
    try first.writeList(&.{.{ .name = "second", .port = second_farm_port }}, true);
    try host.writeList(&.{.{ .name = "first", .port = device_port }}, false);
    try host.waitDevice("idle", true);

    const input = try slowInput(&host);
    defer host.gpa.free(input);
    const temps = [_][]u8{ try host.path("1.mkv"), try host.path("2.mkv") };
    defer for (temps) |temp| host.gpa.free(temp);
    for ([_][]const u8{ "f1", "f2" }, temps) |id, temp| try host.submit(id, &slow, input, temp, "libx264");
    try host.waitProgress("f1");
    _ = try worker.guestPid("f1");
    // There is one machine, and neither farm renders itself unless told to.
    try host.sleep(1500);
    try host.waitFor("f2", .{ .state = "waiting" });
    for ([_][]const u8{ "f1", "f2" }, temps) |id, temp| {
        try host.waitFor(id, .{ .state = "done" });
        try std.testing.expectEqual(slow_frames, try host.countFrames(temp));
    }
    try std.testing.expectEqual(0, try first.countInLog("rendering, ffmpeg"));
    try std.testing.expectEqual(0, try second.countInLog("rendering, ffmpeg"));
    try std.testing.expectEqual(2, try worker.countInLog("rendering, ffmpeg"));
}

test "a host that is in its own farm gets a render back only when the others are busy" {
    var host = try Harness.startOnPort(host_port);
    defer host.deinit();
    var farm = try Harness.startOnPort(device_port);
    defer farm.deinit();
    var worker = try Harness.startOnPort(FarmLab.worker_port);
    defer worker.deinit();
    errdefer for ([_]*Harness{ &host, &farm, &worker }) |h| h.dumpLog();
    try host.introduce(&farm, device_port, "farm", "host");
    try farm.introduce(&host, host_port, "host", "farm");
    try farm.introduce(&worker, FarmLab.worker_port, "worker", "farm");
    try farm.writeList(&.{ .{ .name = "host", .port = host_port }, .{ .name = "worker", .port = FarmLab.worker_port } }, true);
    try farm.command(&.{ "farm", "on" }, 0, "This machine is a farm");
    try host.writeList(&.{.{ .name = "farm", .port = device_port }}, false);
    try farm.waitDeviceNamed(0, "host", "idle");
    try farm.waitDeviceNamed(1, "worker", "idle");
    try host.waitDevice("idle", true);
    try host.sleep(1000);

    const input = try slowInput(&host);
    defer host.gpa.free(input);
    const temps = [_][]u8{ try host.path("1.mkv"), try host.path("2.mkv") };
    defer for (temps) |temp| host.gpa.free(temp);
    try host.submit("b1", &slow, input, temps[0], "libx264");
    try host.waitProgress("b1");
    _ = try worker.guestPid("b1");
    try host.submit("b2", &slow, input, temps[1], "libx264");
    try host.waitProgress("b2");
    _ = try host.guestPid("b2");
    for ([_][]const u8{ "b1", "b2" }, temps) |id, temp| {
        try host.waitFor(id, .{ .state = "done" });
        try std.testing.expectEqual(slow_frames, try host.countFrames(temp));
    }
    // With `local` on it takes its own jobs right away, nothing goes there and back.
    try host.writeList(&.{.{ .name = "farm", .port = device_port }}, true);
    try host.sleep(1000);
    const more = [_][]u8{ try host.path("3.mkv"), try host.path("4.mkv") };
    defer for (more) |temp| host.gpa.free(temp);
    for ([_][]const u8{ "b3", "b4" }, more) |id, temp| try host.submit(id, &slow, input, temp, "libx264");
    try host.waitProgress("b3");
    try host.waitProgress("b4");
    try std.testing.expectEqual(0, try host.countInLog("job b4: taken from"));
    try std.testing.expectEqual(0, try host.countInLog("job b3: taken from"));
}

test "a paused queue of a farm lets what renders finish and gives the rest back" {
    var lab = try FarmLab.init();
    defer lab.deinit();
    errdefer lab.dump();
    const h = &lab.host;
    const input = try slowInput(h);
    defer h.gpa.free(input);
    const temps = [_][]u8{ try h.path("1.mkv"), try h.path("2.mkv") };
    defer for (temps) |temp| h.gpa.free(temp);
    try h.submit("f1", &slow, input, temps[0], null);
    try h.waitProgress("f1");
    try lab.farm.command(&.{"pause-queue"}, 0, "Queue paused");
    try h.waitDevice("busy", true);
    try h.sleep(1000);
    try h.submit("f2", &slow, input, temps[1], null);
    try h.waitFor("f1", .{ .state = "done" });
    try h.waitDevice("paused", true);
    try h.waitFor("f2", .{ .state = "waiting" });
    try lab.farm.command(&.{"resume-queue"}, 0, "Queue resumed");
    try h.waitProgress("f2");
    try std.testing.expectEqual(slow_frames, try h.countFrames(temps[0]));
}

test "add, devices and remove keep a farm's list from the terminal" {
    var pair = .{ .farm = try Harness.startOnPort(host_port), .worker = try Harness.startOnPort(device_port) };
    defer pair.farm.deinit();
    defer pair.worker.deinit();
    errdefer pair.farm.dumpLog();
    var address_buf: [32]u8 = undefined;
    const address = try std.fmt.bufPrint(&address_buf, "127.0.0.1:{d}", .{device_port});
    try pair.farm.command(&.{ "farm", "on" }, 0, "It has no devices yet");
    try pair.farm.command(&.{ "add", address, "000000" }, 1, "Not added: not_open");
    try pair.worker.send("pair_code", "");
    const code = try pair.worker.pairingCode();
    try pair.farm.command(&.{ "add", address, &code }, 0, "Added ");
    const name = try peerName(&pair.farm);
    defer pair.farm.gpa.free(name);
    try pair.farm.waitDeviceNamed(1, name, "idle");
    try pair.farm.command(&.{"devices"}, 0, name);
    try pair.farm.command(&.{ "remove", "nobody" }, 1, "No device nobody");
    try pair.farm.command(&.{ "remove", name }, 0, "Removed ");
    try pair.farm.waitNoKeys();
    try pair.worker.waitNoKeys();
}

test "machines that share a name are numbered when added, or called what you say" {
    var farm = try Harness.startOnPort(host_port);
    defer farm.deinit();
    errdefer farm.dumpLog();
    var first = try Harness.startOnPort(device_port);
    defer first.deinit();
    var second = try Harness.startOnPort(second_farm_port);
    defer second.deinit();
    var third = try Harness.startOnPort(FarmLab.worker_port);
    defer third.deinit();
    var host_buf: [std.posix.HOST_NAME_MAX]u8 = undefined;
    const hostname = try std.posix.gethostname(&host_buf);
    const cases = [_]struct { device: *Harness, port: u16, name: ?[]const u8 }{
        .{ .device = &first, .port = device_port, .name = null },
        .{ .device = &second, .port = second_farm_port, .name = null },
        .{ .device = &third, .port = FarmLab.worker_port, .name = "nas" },
    };
    for (cases, 1..) |case, number| {
        try case.device.send("pair_code", "");
        const code = try case.device.pairingCode();
        var address_buf: [32]u8 = undefined;
        const address = try std.fmt.bufPrint(&address_buf, "127.0.0.1:{d}", .{case.port});
        var name_buf: [std.posix.HOST_NAME_MAX + 8]u8 = undefined;
        const name = case.name orelse if (number == 1) hostname else try std.fmt.bufPrint(&name_buf, "{s}-{d}", .{ hostname, number });
        var said_buf: [std.posix.HOST_NAME_MAX + 32]u8 = undefined;
        const said = try std.fmt.bufPrint(&said_buf, "Added {s}\n", .{name});
        if (case.name) |wanted| {
            try farm.command(&.{ "add", address, &code, "local" }, 1, "A name has only");
            try farm.command(&.{ "add", address, &code, wanted }, 0, said);
        } else {
            try farm.command(&.{ "add", address, &code }, 0, said);
        }
        try farm.command(&.{ "farm", "on" }, 0, "This machine is a farm");
        try farm.waitDeviceNamed(number, name, "idle");
    }
}

const ctrl_c = "\x03";

test "tachytome in a terminal starts a daemon, q leaves it running, and Ctrl+C in the next one stops it" {
    var h = try Harness.startInTerminal();
    defer h.deinit();
    errdefer h.dumpLog();
    try h.waitOutput("q leave, Ctrl+C stop");
    try h.waitOutput("remote is on");
    try h.press("q");
    try std.testing.expectEqual(0, try h.waitExit());
    try h.waitOutput("Detached, it keeps running");
    const daemon = try h.daemonPid();
    try h.send("stop", "\"pid\":1");
    try h.sleep(1000);
    try std.testing.expect(h.pidAlive(daemon));

    try h.restart();
    try h.waitOutput("q leave, Ctrl+C stop");
    try h.waitOutput("remote is on");
    try std.testing.expectEqual(daemon, try h.daemonPid());
    try h.press(ctrl_c);
    try std.testing.expectEqual(0, try h.waitExit());
    try h.waitOutput("info stopped");
    try h.waitDead(daemon);
}

test "Ctrl+C in a terminal gives up on a daemon that doesn't stop" {
    var h = try Harness.startInTerminal();
    defer h.deinit();
    errdefer h.dumpLog();
    try h.waitOutput("remote is on");
    const daemon: std.posix.pid_t = @intCast(try h.daemonPid());
    try std.posix.kill(daemon, .STOP);
    defer std.posix.kill(daemon, .CONT) catch {};
    try h.press(ctrl_c);
    try h.waitOutput("Stopping");
    try h.sleep(8000);
    var buf: [64]u8 = undefined;
    try h.waitOutput(try std.fmt.bufPrint(&buf, "It didn't stop, this does it: kill {d}", .{daemon}));
    try std.testing.expectEqual(1, try h.waitExit());
}

test "a closed terminal leaves the daemon running" {
    var h = try Harness.startInTerminal();
    defer h.deinit();
    errdefer h.dumpLog();
    try h.waitOutput("remote is on");
    const daemon = try h.daemonPid();
    h.closeTerminal();
    try h.sleep(1500);
    try std.testing.expect(h.pidAlive(daemon));
}

test "Ctrl+C asks while it renders, the render starts over with the next daemon" {
    var h = try Harness.startInTerminal();
    defer h.deinit();
    errdefer h.dumpLog();
    try h.waitOutput("remote is on");
    const daemon = try h.daemonPid();
    const input = try slowInput(&h);
    defer h.gpa.free(input);
    const temp = try h.path("temp.mkv");
    defer h.gpa.free(temp);
    try h.touchClient();
    try h.submit("a", &slow, input, temp, null);
    try h.waitFor("a", .running_pid);
    const ffmpeg = try h.jobPid("a");
    // The status follows the queue a moment later.
    try h.sleep(1000);
    try h.press(ctrl_c);
    try h.waitOutput("Rendering, Ctrl+C again to stop it");
    try std.testing.expect(h.pidAlive(ffmpeg));
    try h.press(ctrl_c);
    try std.testing.expectEqual(0, try h.waitExit());
    try h.waitDead(daemon);
    try h.waitDead(ffmpeg);
    try std.testing.expectEqual(1, try h.countJobs("a"));
}

/// A copy of the daemon's program with a state dir of its own, and a server on `port` with one release of it.
const Updater = struct {
    tmp: std.testing.TmpDir,
    root: [:0]u8,
    server: std.process.Child,

    const port = 23995;
    const address = std.fmt.comptimePrint("http://127.0.0.1:{d}/me/tachytome-cli", .{port});
    const asset = "tachytome-linux-" ++ @tagName(builtin.cpu.arch);
    const files = "www/me/tachytome-cli/releases/download/3.0.7";
    const tags = "www/api/v1/repos/me/tachytome-cli";
    const new_program = "the new one";

    fn init() !Updater {
        const io = std.testing.io;
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        const root = try tmp.dir.realPathFileAlloc(io, ".", std.testing.allocator);
        errdefer std.testing.allocator.free(root);
        try tmp.dir.createDirPath(io, files);
        try tmp.dir.createDirPath(io, tags);
        try tmp.dir.writeFile(io, .{ .sub_path = tags ++ "/tags", .data = "[{\"name\":\"4.0.0\"},{\"name\":\"3.0.7\"},{\"name\":\"0.0.1\"}]" });
        try tmp.dir.writeFile(io, .{ .sub_path = files ++ "/" ++ asset, .data = new_program });
        var u: Updater = .{ .tmp = tmp, .root = root, .server = undefined };
        try u.writeSums(new_program);
        try u.putProgram();
        var port_buf: [8]u8 = undefined;
        u.server = try std.process.spawn(io, .{
            .argv = &.{ "python3", "-m", "http.server", "--bind", "127.0.0.1", try std.fmt.bufPrint(&port_buf, "{d}", .{port}) },
            .cwd = .{ .dir = try tmp.dir.openDir(io, "www", .{}) },
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .ignore,
        });
        return u;
    }

    fn deinit(u: *Updater) void {
        u.server.kill(std.testing.io);
        std.testing.allocator.free(u.root);
        u.tmp.cleanup();
    }

    fn putProgram(u: *Updater) !void {
        const io = std.testing.io;
        try std.Io.Dir.cwd().copyFile(build_options.daemon_path, u.tmp.dir, "tachytome", io, .{ .permissions = .executable_file });
    }

    fn writeSums(u: *Updater, content: []const u8) !void {
        var hash: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(content, &hash, .{});
        var buf: [256]u8 = undefined;
        const text = try std.fmt.bufPrint(&buf, "{x}  {s}\n", .{ &hash, asset });
        try u.tmp.dir.writeFile(std.testing.io, .{ .sub_path = files ++ "/SHA256SUMS", .data = text });
    }

    /// Runs it with `args` until the server answers, fails unless it prints `part` and exits with `code`.
    fn expect(u: *Updater, args: []const []const u8, code: u8, part: []const u8) !void {
        const io = std.testing.io;
        const gpa = std.testing.allocator;
        const program = try std.fmt.allocPrint(gpa, "{s}/tachytome", .{u.root});
        defer gpa.free(program);
        var argv: [3][]const u8 = undefined;
        argv[0] = program;
        @memcpy(argv[1..][0..args.len], args);
        const state = try std.fmt.allocPrint(gpa, "{s}/state", .{u.root});
        defer gpa.free(state);
        var env = try std.testing.environ.createMap(gpa);
        defer env.deinit();
        try env.put("XDG_STATE_HOME", state);
        var tries: usize = 0;
        while (true) : (tries += 1) {
            const result = try std.process.run(gpa, io, .{ .argv = argv[0 .. args.len + 1], .environ_map = &env });
            defer gpa.free(result.stdout);
            defer gpa.free(result.stderr);
            // The server takes a moment to start.
            if (tries < 50 and std.mem.find(u8, result.stdout, "Failed to connect") != null) {
                try io.sleep(.fromMilliseconds(100), .awake);
                continue;
            }
            errdefer std.debug.print("printed: {s}{s}\n", .{ result.stdout, result.stderr });
            try std.testing.expect(std.mem.find(u8, result.stdout, part) != null);
            try std.testing.expectEqual(code, result.term.exited);
            return;
        }
    }

    fn isNew(u: *Updater) !bool {
        const gpa = std.testing.allocator;
        const text = try u.tmp.dir.readFileAlloc(std.testing.io, "tachytome", gpa, .limited(64 * 1024 * 1024));
        defer gpa.free(text);
        return std.mem.eql(u8, text, new_program);
    }
};

test "update replaces the program with the newest one of its major and remembers the address" {
    var u = try Updater.init();
    defer u.deinit();
    try u.expect(&.{ "update", Updater.address ++ ".git" }, 0, "Updated to 3.0.7");
    try std.testing.expect(try u.isNew());
    const stat = try u.tmp.dir.statFile(std.testing.io, "tachytome", .{});
    try std.testing.expect(stat.permissions.toMode() & 0o100 != 0);
    try u.putProgram();
    try u.expect(&.{"update"}, 0, "3.0.7 from " ++ Updater.address);
    try std.testing.expect(try u.isNew());
    try std.testing.expectError(error.FileNotFound, u.tmp.dir.statFile(std.testing.io, "state/tachytome/daemon/update.new", .{}));
}

test "update leaves the program alone when the download is wrong, and an address without releases isn't remembered" {
    var u = try Updater.init();
    defer u.deinit();
    try u.writeSums("something else");
    try u.expect(&.{ "update", Updater.address }, 1, "It doesn't match SHA256SUMS");
    try std.testing.expect(!try u.isNew());
    try u.expect(&.{ "update", Updater.address ++ "-wrong" }, 1, "No release at");
    try u.expect(&.{ "update", "git@host:me/x" }, 1, "Not an http address");
    try u.writeSums(Updater.new_program);
    try u.expect(&.{"update"}, 0, "Updated to 3.0.7");
}
