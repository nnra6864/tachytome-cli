//! Runs ffmpeg to learn what it can do. Blocks for as long as ffmpeg takes, so it belongs on its own thread.

const std = @import("std");
const Capabilities = @import("Capabilities.zig");
const constants = @import("constants.zig");
const ffmpeg_output = @import("ffmpeg_output.zig");
const log = @import("log.zig");
const run_command = @import("run_command.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;

const summary_buffer_size = 400;

/// Asks `program` for its version, encoders and bitstream filters and tests its hardware encoders, then logs
/// one line. A program that cannot be run or is not ffmpeg gives empty capabilities. `stop` kills the
/// command that runs and ends the probe within `constants.probe_stop_check_ms`, with empty capabilities.
pub fn run(gpa: Allocator, io: Io, program: []const u8, stop: *const std.atomic.Value(bool)) Capabilities {
    var hardware: HardwareTester = .{ .gpa = gpa, .io = io, .program = program, .stop = stop };
    return probe(gpa, io, program, &hardware) catch |e| {
        if (e == error.Stopped) {
            log.info("ffmpeg {s}: probe stopped", .{program});
        } else {
            log.warn("ffmpeg {s}: probe failed, {t}", .{ program, e });
        }
        return .{};
    };
}

fn probe(gpa: Allocator, io: Io, program: []const u8, hardware: *HardwareTester) !Capabilities {
    const stop = hardware.stop;
    const version = try runText(gpa, io, &.{ program, "-hide_banner", "-version" }, constants.probe_timeout_s, stop);
    defer gpa.free(version);
    const encoders = try runText(gpa, io, &.{ program, "-hide_banner", "-encoders" }, constants.probe_timeout_s, stop);
    defer gpa.free(encoders);
    const bsfs = try runText(gpa, io, &.{ program, "-hide_banner", "-bsfs" }, constants.probe_timeout_s, stop);
    defer gpa.free(bsfs);
    const noise_help = try helpText(gpa, io, program, ffmpeg_output.drop_packets.bsf, stop);
    defer gpa.free(noise_help);
    const setts_help = try helpText(gpa, io, program, ffmpeg_output.set_duration.bsf, stop);
    defer gpa.free(setts_help);
    var caps = try Capabilities.build(gpa, .{ .version = version, .encoders = encoders, .bsfs = bsfs, .noise_help = noise_help, .setts_help = setts_help }, hardware);
    if (stop.load(.monotonic)) {
        caps.deinit(gpa);
        return error.Stopped;
    }
    hardware.logSummary(caps, encoders);
    return caps;
}

/// The options of a bitstream filter, empty when ffmpeg can't tell, which is no reason to fail the probe.
fn helpText(gpa: Allocator, io: Io, program: []const u8, bsf: []const u8, stop: *const std.atomic.Value(bool)) ![]u8 {
    const topic = try std.fmt.allocPrint(gpa, "bsf={s}", .{bsf});
    defer gpa.free(topic);
    return runText(gpa, io, &.{ program, "-hide_banner", "-h", topic }, constants.probe_timeout_s, stop) catch |e| switch (e) {
        error.Stopped, error.OutOfMemory => return e,
        else => {
            log.info("ffmpeg {s}: no help for {s}, {t}", .{ program, topic, e });
            return &.{};
        },
    };
}

fn runText(gpa: Allocator, io: Io, argv: []const []const u8, timeout_s: i64, stop: *const std.atomic.Value(bool)) ![]u8 {
    const result = try run_command.run(gpa, io, argv, .{ .timeout_s = timeout_s }, stop);
    defer gpa.free(result.stderr);
    errdefer gpa.free(result.stdout);
    if (!result.term.success()) return error.CommandFailed;
    return result.stdout;
}

/// Runs the one frame encode of each hardware encoder `Capabilities.build` asks about.
const HardwareTester = struct {
    gpa: Allocator,
    io: Io,
    program: []const u8,
    stop: *const std.atomic.Value(bool),

    pub fn passes(t: *const HardwareTester, name: []const u8) bool {
        if (t.stop.load(.monotonic)) return false;
        return t.works(name) catch false;
    }

    fn works(t: *const HardwareTester, name: []const u8) !bool {
        const argv = try ffmpeg_output.selfTestArgs(t.gpa, t.program, name);
        defer t.gpa.free(argv);
        const result = try run_command.run(t.gpa, t.io, argv, .{ .timeout_s = constants.hardware_test_timeout_s }, t.stop);
        defer t.gpa.free(result.stdout);
        defer t.gpa.free(result.stderr);
        return result.term.success();
    }

    fn logSummary(t: *const HardwareTester, caps: Capabilities, listing: []const u8) void {
        var passed_buf: [summary_buffer_size]u8 = undefined;
        var failed_buf: [summary_buffer_size]u8 = undefined;
        var passed: Io.Writer = .fixed(&passed_buf);
        var failed: Io.Writer = .fixed(&failed_buf);
        var it = ffmpeg_output.EncoderIterator.init(listing);
        while (it.next()) |name| {
            if (!ffmpeg_output.isHardware(name)) continue;
            const target = if (listed(caps.encoders, name)) &passed else &failed;
            appendName(target, name) catch break;
        }
        log.info("ffmpeg {s}: version {s}, {d} encoders, {d} features, hardware passed [{s}], failed [{s}]", .{
            t.program,
            caps.ffmpeg orelse "?",
            caps.encoders.len,
            caps.features.len,
            passed.buffered(),
            failed.buffered(),
        });
    }
};

// A summary that does not fit is cut, like a log line that is too long.
fn appendName(w: *Io.Writer, name: []const u8) Io.Writer.Error!void {
    if (w.buffered().len > 0) try w.writeAll(", ");
    try w.writeAll(name);
}

fn listed(names: []const []const u8, name: []const u8) bool {
    for (names) |entry| {
        if (std.mem.eql(u8, entry, name)) return true;
    }
    return false;
}
