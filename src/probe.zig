//! Runs ffmpeg to learn what it can do. Blocks for as long as ffmpeg takes, so it belongs on its own thread.

const std = @import("std");
const Capabilities = @import("Capabilities.zig");
const constants = @import("constants.zig");
const ffmpeg_output = @import("ffmpeg_output.zig");
const log = @import("log.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;

const summary_buffer_size = 400;

/// Asks `program` for its version, encoders and bitstream filters and tests its hardware encoders, then logs
/// one line. A program that cannot be run or is not ffmpeg gives empty capabilities. `stop` ends the
/// hardware tests early, the result is then not complete.
pub fn run(gpa: Allocator, io: Io, program: []const u8, stop: *const std.atomic.Value(bool)) Capabilities {
    var hardware: HardwareTester = .{ .gpa = gpa, .io = io, .program = program, .stop = stop };
    return probe(gpa, io, program, &hardware) catch |e| {
        log.warn("ffmpeg {s}: probe failed, {t}", .{ program, e });
        return .{};
    };
}

fn probe(gpa: Allocator, io: Io, program: []const u8, hardware: *HardwareTester) !Capabilities {
    const version = try runText(gpa, io, &.{ program, "-hide_banner", "-version" }, constants.probe_timeout_s);
    defer gpa.free(version);
    const encoders = try runText(gpa, io, &.{ program, "-hide_banner", "-encoders" }, constants.probe_timeout_s);
    defer gpa.free(encoders);
    const bsfs = try runText(gpa, io, &.{ program, "-hide_banner", "-bsfs" }, constants.probe_timeout_s);
    defer gpa.free(bsfs);
    const caps = try Capabilities.build(gpa, .{ .version = version, .encoders = encoders, .bsfs = bsfs }, hardware);
    hardware.logSummary(caps, encoders);
    return caps;
}

fn runText(gpa: Allocator, io: Io, argv: []const []const u8, timeout_s: i64) ![]u8 {
    const result = try runCommand(gpa, io, argv, timeout_s);
    defer gpa.free(result.stderr);
    errdefer gpa.free(result.stdout);
    if (!result.term.success()) return error.CommandFailed;
    return result.stdout;
}

fn runCommand(gpa: Allocator, io: Io, argv: []const []const u8, timeout_s: i64) !std.process.RunResult {
    const timeout: Io.Timeout = .{ .duration = .{ .raw = .fromSeconds(timeout_s), .clock = .awake } };
    return std.process.run(gpa, io, .{
        .argv = argv,
        .stdout_limit = .limited(constants.probe_output_max_bytes),
        .stderr_limit = .limited(constants.probe_output_max_bytes),
        .timeout = timeout.toDeadline(io),
    });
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
        const result = try runCommand(t.gpa, t.io, argv, constants.hardware_test_timeout_s);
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
