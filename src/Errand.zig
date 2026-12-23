//! One job this machine gave to a device, as its `Link` sees it: uploading the input, following the render,
//! downloading the output. It outlives a dropped connection, the device's reports say where to go on.
//! Everything here runs under the link's mutex.

const std = @import("std");
const constants = @import("constants.zig");
const Incoming = @import("Incoming.zig");
const Job = @import("Job.zig");
const job_file = @import("job_file.zig");
const Outgoing = @import("Outgoing.zig");
const schedule = @import("schedule.zig");
const wire = @import("wire.zig");

const Errand = @This();
const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const Phase = enum {
    /// The device doesn't have it yet.
    offering,
    /// The device should have it from before this daemon started.
    asking,
    uploading,
    rendering,
    downloading,
    done,
    /// See `error_text` and `log`.
    failed,
    /// The device lost it or took another job, it has to go back in line.
    returned,

    /// Whether the errand is over.
    pub fn isOver(phase: Phase) bool {
        return phase == .done or phase == .failed or phase == .returned;
    }
};

const text_max = 128;

gpa: Allocator,
arena: std.heap.ArenaAllocator.State,
id: []const u8,
/// Null for a URL.
input: ?[]const u8,
input_size: u64,
temp: []const u8,
/// JSON of the `wire.Offer`.
offer: []const u8,
phase: Phase,
offer_sent: bool = false,
/// The device reported it since the connection opened.
reported: bool = false,
want_paused: bool = false,
told_paused: bool = false,
outgoing: ?Outgoing = null,
incoming: ?Incoming = null,
progress: [constants.progress_block_max_bytes]u8 = undefined,
progress_length: usize = 0,
error_text: []const u8 = "",
log: []const u8 = "",
/// Something `Links` should know changed.
changed: bool = false,

/// For a job to hand out, or with `asking` for one the device got before a restart. `own_id` is this install's, in hex.
pub fn init(gpa: Allocator, io: Io, job: *const Job, own_id: []const u8, grace_s: u32, phase: Phase) !Errand {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();
    const input: ?[]const u8 = if (job.fileToSend()) |path| try a.dupe(u8, path) else null;
    // The output may be all that is left to fetch, a missing input only matters once it is needed.
    const size: u64 = if (input) |path| if (Io.Dir.cwd().statFile(io, path, .{})) |info| info.size else |e| missing: {
        if (phase == .offering) return e;
        break :missing 0;
    } else 0;
    const offer: wire.Offer = .{
        .id = job.id,
        .args = job.args,
        .size = if (input == null) null else size,
        .url = if (job.input == .url) job.input.url.url else null,
        .headers = if (job.input == .url) job.input.url.headers else &.{},
        .input_ext = if (input) |path| wire.extension(path) else "",
        .output_ext = wire.extension(job.temp),
        .grace_s = grace_s,
        // One that can't be read never gets this far.
        .needs = schedule.parseNeeds(a, job.needs) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidNeeds => .{},
        },
        .via = try std.mem.concat(a, []const u8, &.{ job.via, &.{own_id} }),
    };
    var errand: Errand = .{
        .gpa = gpa,
        .arena = undefined,
        .id = try a.dupe(u8, job.id),
        .input = input,
        .input_size = size,
        .temp = try a.dupe(u8, job.temp),
        .offer = try wire.render(a, offer),
        .phase = phase,
        .want_paused = job.state == .paused,
    };
    if (errand.offer.len >= constants.frame_max_bytes) return error.TooLarge;
    errand.arena = arena.state;
    return errand;
}

/// Frees everything, the files stay.
pub fn deinit(errand: *Errand) void {
    errand.closeOutgoing();
    if (errand.incoming) |*in| in.deinit();
    errand.arena.promote(errand.gpa).deinit();
    errand.* = undefined;
}

/// A new connection: everything said on the old one may be lost.
pub fn reconnect(errand: *Errand) void {
    errand.closeOutgoing();
    errand.offer_sent = false;
    errand.reported = false;
}

/// The device told all its jobs. When this one was there before and isn't any more, it is lost.
pub fn listed(errand: *Errand) void {
    if (errand.reported or errand.phase.isOver() or errand.phase == .offering) return;
    errand.enter(.returned);
}

/// Takes a report about this job. Returns how much of the output is here when the rest has to be fetched.
pub fn take(errand: *Errand, report: wire.Report) !?u64 {
    if (errand.phase.isOver()) return null;
    const first = !errand.reported;
    errand.reported = true;
    switch (report.state) {
        .uploading => {
            errand.enter(.uploading);
            errand.closeOutgoing();
            errand.outgoing = Outgoing.init(errand.gpa, errand.id, errand.input orelse return error.BadMessage, errand.input_size, report.bytes) catch |e| switch (e) {
                error.OutOfMemory => return e,
                error.BadOffset => {
                    errand.fail(constants.transfer_error, "the input is not the one the device started to receive");
                    return null;
                },
            };
        },
        .rendering, .paused => {
            errand.closeOutgoing();
            errand.told_paused = report.state == .paused;
            if (report.progress) |text| {
                errand.progress_length = @min(text.len, errand.progress.len);
                @memcpy(errand.progress[0..errand.progress_length], text[0..errand.progress_length]);
            }
            errand.enter(.rendering);
        },
        .done => {
            if (errand.phase == .downloading and !first) return null;
            if (report.progress) |text| {
                errand.progress_length = @min(text.len, errand.progress.len);
                @memcpy(errand.progress[0..errand.progress_length], text[0..errand.progress_length]);
            }
            if (errand.incoming) |*in| if (in.size != report.bytes) {
                in.deinit();
                errand.incoming = null;
            };
            if (errand.incoming == null) errand.incoming = try .init(errand.gpa, errand.temp, report.bytes);
            errand.enter(.downloading);
            return errand.incoming.?.received;
        },
        .failed => errand.fail(report.@"error" orelse constants.ffmpeg_error, report.log orelse ""),
        .refused => {
            const reason = report.@"error" orelse "";
            if (std.mem.eql(u8, reason, constants.busy_error)) return refused: {
                errand.enter(.returned);
                break :refused null;
            };
            errand.fail(reason, "the device refused the job");
        },
    }
    return null;
}

/// Writes a chunk of the output, returns how much is here. Null when none is expected.
pub fn write(errand: *Errand, io: Io, offset: u64, data: []const u8) ?u64 {
    if (errand.phase != .downloading) return null;
    const in = &errand.incoming.?;
    in.write(io, offset, data) catch |e| {
        errand.failWith("cannot write the output", e);
        return null;
    };
    errand.changed = true;
    return in.received;
}

/// The whole output was sent.
pub fn end(errand: *Errand, io: Io, hash: []const u8) void {
    if (errand.phase != .downloading) return;
    errand.incoming.?.finish(io, hash) catch |e| return errand.failWith("cannot use the output", e);
    errand.enter(.done);
}

/// The device has more of the input.
pub fn confirm(errand: *Errand, bytes: u64) void {
    if (errand.outgoing) |*out| {
        out.confirm(bytes);
        errand.changed = true;
    }
}

/// The input can't be read.
pub fn failSending(errand: *Errand) void {
    errand.fail(constants.transfer_error, "cannot read the input");
}

/// Bytes moved and the size of the file while one moves.
pub fn moved(errand: *const Errand) ?job_file.Moved {
    return switch (errand.phase) {
        .uploading => if (errand.outgoing) |out| .{ .bytes = out.confirmed, .total = out.size } else null,
        .downloading => .{ .bytes = errand.incoming.?.received, .total = errand.incoming.?.size },
        else => null,
    };
}

fn enter(errand: *Errand, phase: Phase) void {
    errand.phase = phase;
    errand.changed = true;
}

fn failWith(errand: *Errand, what: []const u8, e: anyerror) void {
    var buffer: [text_max]u8 = undefined;
    errand.fail(constants.transfer_error, std.fmt.bufPrint(&buffer, "{s}: {t}", .{ what, e }) catch what);
}

fn fail(errand: *Errand, error_text: []const u8, log_text: []const u8) void {
    errand.closeOutgoing();
    var arena = errand.arena.promote(errand.gpa);
    defer errand.arena = arena.state;
    errand.error_text = arena.allocator().dupe(u8, error_text) catch constants.transfer_error;
    errand.log = arena.allocator().dupe(u8, log_text) catch "";
    errand.enter(.failed);
}

fn closeOutgoing(errand: *Errand) void {
    if (errand.outgoing) |*out| out.deinit();
    errand.outgoing = null;
}

const test_util = @import("test_util.zig");

fn testErrand(phase: Phase) !Errand {
    const gpa = std.testing.allocator;
    var job = try test_util.job(gpa,
        \\{"id":"a","owner":1,"args":["ffmpeg"],"input":{"url":"https://x/v"},"temp":"/nonexistent/a.mkv"}
    );
    defer job.deinit(gpa);
    return init(gpa, std.testing.io, &job, "me", 60, phase);
}

test "a job the device no longer has goes back, one it never got is offered" {
    var given = try testErrand(.offering);
    defer given.deinit();
    given.listed();
    try std.testing.expectEqual(.offering, given.phase);
    _ = try given.take(.{ .id = "a", .state = .rendering });
    given.listed();
    try std.testing.expectEqual(.rendering, given.phase);
    given.reconnect();
    given.listed();
    try std.testing.expectEqual(.returned, given.phase);

    var asked = try testErrand(.asking);
    defer asked.deinit();
    asked.listed();
    try std.testing.expectEqual(.returned, asked.phase);
}

test "a finished output is fetched once per connection, from what is here" {
    var errand = try testErrand(.offering);
    defer errand.deinit();
    const done: wire.Report = .{ .id = "a", .state = .done, .bytes = 100 };
    try std.testing.expectEqual(0, (try errand.take(done)).?);
    try std.testing.expectEqual(null, try errand.take(done));
    errand.incoming.?.received = 40;
    errand.reconnect();
    try std.testing.expectEqual(40, (try errand.take(done)).?);
}

test "a busy device gives the job back, any other refusal fails it" {
    var busy = try testErrand(.offering);
    defer busy.deinit();
    _ = try busy.take(.{ .id = "a", .state = .refused, .@"error" = constants.busy_error });
    try std.testing.expectEqual(.returned, busy.phase);
    var refused = try testErrand(.offering);
    defer refused.deinit();
    _ = try refused.take(.{ .id = "a", .state = .refused, .@"error" = constants.args_error });
    try std.testing.expectEqual(.failed, refused.phase);
    try std.testing.expectEqualStrings(constants.args_error, refused.error_text);
}
