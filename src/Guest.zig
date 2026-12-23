//! One job a host gave this machine. Its folder `work/<id>/` holds the input, the output and `job.json`, which
//! is written once the input is there, so a restart renders it again. URL headers are never in that file.

const std = @import("std");
const atomic_file = @import("atomic_file.zig");
const constants = @import("constants.zig");
const Incoming = @import("Incoming.zig");
const Render = @import("Render.zig");
const wire = @import("wire.zig");

const Guest = @This();
const Allocator = std.mem.Allocator;
const Io = std.Io;

/// `ready` has its input and waits to be started.
pub const State = enum { uploading, ready, rendering, done, failed };

const Saved = struct {
    version: u32,
    host: []const u8,
    offer: wire.Offer,
    had_headers: bool,
    state: State,
    size: u64,
    @"error": ?[]const u8 = null,
    log: ?[]const u8 = null,
    pid: ?u32 = null,
    finished: ?i64 = null,
    on: ?[]const u8 = null,
};

/// Holds everything below that is a string or a list.
arena: std.heap.ArenaAllocator.State,
host: []const u8,
/// The program in `args` is this machine's.
offer: wire.Offer,
dir: []const u8,
input: []const u8,
output: []const u8,
state: State,
had_headers: bool,
incoming: ?Incoming = null,
render: ?*Render = null,
pid: ?u32 = null,
want_paused: bool = false,
/// The host doesn't want it any more, or nobody does.
dropping: bool = false,
/// This machine doesn't want it any more. The host is told to put it back in line, then it is `dropping`.
returning: bool = false,
/// It is in the queue of this farm, or a machine still uses its files, see farm.zig.
farmed: bool = false,
/// The device of this farm that has it, it is asked about the job after a restart. Change it with `setOn`.
on: ?[]const u8 = null,
/// Size of the output once `done`.
size: u64 = 0,
error_text: ?[]const u8 = null,
log: ?[]const u8 = null,
progress: [constants.progress_block_max_bytes]u8 = undefined,
progress_length: usize = 0,
/// Unix seconds.
finished: ?i64 = null,
/// Whether its host is connected, and since when it isn't.
host_here: bool,
host_gone_ms: ?i64 = null,
/// `Guests.changes` when something the host should hear about last changed.
changed_at: u64 = 0,

/// A copy of `offer` from `host`, `uploading` when it has a file and `ready` when it has a URL. `work_path`
/// is the absolute path of the work folder. Lives on the heap.
pub fn create(gpa: Allocator, work_path: []const u8, host: []const u8, offer: wire.Offer) !*Guest {
    const guest = try gpa.create(Guest);
    errdefer gpa.destroy(guest);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();
    var own = offer;
    own.id = try a.dupe(u8, offer.id);
    const args = try dupeStrings(a, offer.args);
    args[0] = constants.default_ffmpeg;
    own.args = args;
    own.headers = try dupeStrings(a, offer.headers);
    own.needs = .{
        .encoder = if (offer.needs.encoder) |encoder| try a.dupe(u8, encoder) else null,
        .features = try dupeStrings(a, offer.needs.features),
    };
    own.via = try dupeStrings(a, offer.via);
    own.input_ext = try a.dupe(u8, offer.input_ext);
    own.output_ext = try a.dupe(u8, offer.output_ext);
    if (offer.url) |url| own.url = try a.dupe(u8, url);
    const dir = try Io.Dir.path.join(a, &.{ work_path, own.id });
    const input = own.url orelse try std.fmt.allocPrint(a, "{s}{c}input{s}", .{ dir, Io.Dir.path.sep, own.input_ext });
    guest.* = .{
        .arena = undefined,
        .host = try a.dupe(u8, host),
        .offer = own,
        .dir = dir,
        .input = input,
        .output = try std.fmt.allocPrint(a, "{s}{c}output{s}", .{ dir, Io.Dir.path.sep, own.output_ext }),
        .state = if (own.url == null) .uploading else .ready,
        .had_headers = own.headers.len > 0,
        .host_here = true,
    };
    if (own.url == null) guest.incoming = try .init(gpa, input, own.size orelse return error.NoInput);
    guest.arena = arena.state;
    return guest;
}

fn dupeStrings(arena: Allocator, list: []const []const u8) Allocator.Error![][]const u8 {
    const copy = try arena.alloc([]const u8, list.len);
    for (list, copy) |from, *to| to.* = try arena.dupe(u8, from);
    return copy;
}

/// Frees it, the folder stays. Its render must have been destroyed.
pub fn destroy(guest: *Guest, gpa: Allocator) void {
    std.debug.assert(guest.render == null);
    if (guest.incoming) |*in| in.deinit();
    guest.arena.promote(gpa).deinit();
    gpa.destroy(guest);
}

/// Changes the name of its host to a copy of `name`.
pub fn setHost(guest: *Guest, gpa: Allocator, name: []const u8) Allocator.Error!void {
    var arena = guest.arena.promote(gpa);
    defer guest.arena = arena.state;
    guest.host = try arena.allocator().dupe(u8, name);
}

/// Remembers a copy of `name`, returns whether that is new.
pub fn setOn(guest: *Guest, gpa: Allocator, name: ?[]const u8) Allocator.Error!bool {
    if (guest.on == null and name == null) return false;
    if (guest.on != null and name != null and std.mem.eql(u8, guest.on.?, name.?)) return false;
    var arena = guest.arena.promote(gpa);
    defer guest.arena = arena.state;
    guest.on = if (name) |text| try arena.allocator().dupe(u8, text) else null;
    return true;
}

/// Whether it takes up this machine: it arrives, renders or is about to.
pub fn isActive(guest: *const Guest) bool {
    if (guest.returning) return false;
    return guest.render != null or switch (guest.state) {
        .uploading, .ready, .rendering => true,
        .done, .failed => false,
    };
}

/// Marks it failed, with copies of the texts.
pub fn fail(guest: *Guest, gpa: Allocator, error_text: []const u8, log_text: []const u8) void {
    var arena = guest.arena.promote(gpa);
    defer guest.arena = arena.state;
    guest.state = .failed;
    guest.error_text = arena.allocator().dupe(u8, error_text) catch error_text[0..0];
    guest.log = arena.allocator().dupe(u8, log_text) catch null;
}

/// What the host gets to hear.
pub fn report(guest: *const Guest) wire.Report {
    if (guest.returning) return .{ .id = guest.offer.id, .state = .refused, .@"error" = constants.busy_error };
    return .{
        .id = guest.offer.id,
        .state = switch (guest.state) {
            .uploading => .uploading,
            .ready => .rendering,
            .rendering => if (guest.want_paused) .paused else .rendering,
            .done => .done,
            .failed => .failed,
        },
        .bytes = switch (guest.state) {
            .uploading => guest.incoming.?.received,
            .done => guest.size,
            else => 0,
        },
        .progress = if (guest.progress_length > 0) guest.progress[0..guest.progress_length] else null,
        .@"error" = guest.error_text,
        .log = guest.log,
    };
}

/// Writes `job.json`, without the headers.
pub fn save(guest: *const Guest, gpa: Allocator, io: Io) !void {
    var offer = guest.offer;
    offer.headers = &.{};
    const text = try wire.render(gpa, Saved{
        .version = constants.guest_version,
        .host = guest.host,
        .offer = offer,
        .had_headers = guest.had_headers,
        .state = guest.state,
        .size = guest.size,
        .@"error" = guest.error_text,
        .log = guest.log,
        .pid = guest.pid,
        .finished = guest.finished,
        .on = guest.on,
    });
    defer gpa.free(text);
    var dir = try Io.Dir.cwd().openDir(io, guest.dir, .{});
    defer dir.close(io);
    try atomic_file.write(io, dir, constants.guest_file_name, text);
}

/// Reads the job in the folder `id` of `work`. One that was rendering is `ready` again with its old `pid`.
pub fn load(gpa: Allocator, io: Io, work: Io.Dir, work_path: []const u8, id: []const u8) !*Guest {
    if (!wire.validId(id)) return error.BadId;
    var dir = try work.openDir(io, id, .{});
    defer dir.close(io);
    const text = try dir.readFileAlloc(io, constants.guest_file_name, gpa, .limited(constants.guest_max_bytes));
    defer gpa.free(text);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const saved = try wire.parse(Saved, arena.allocator(), text);
    if (saved.version != constants.guest_version) return error.UnsupportedVersion;
    if (!std.mem.eql(u8, saved.offer.id, id) or saved.offer.args.len == 0) return error.BadJob;
    if (saved.state == .uploading) return error.Unfinished;
    const guest = try create(gpa, work_path, saved.host, saved.offer);
    errdefer guest.destroy(gpa);
    if (guest.incoming) |*in| in.deinit();
    guest.incoming = null;
    guest.had_headers = saved.had_headers;
    guest.host_here = false;
    guest.state = if (saved.state == .rendering) .ready else saved.state;
    // Another device may still have it with them.
    if (guest.state == .ready and guest.had_headers and saved.on == null) return error.HeadersLost;
    _ = try guest.setOn(gpa, saved.on);
    if (saved.state == .failed) guest.fail(gpa, saved.@"error" orelse "", saved.log orelse "");
    guest.size = saved.size;
    guest.pid = saved.pid;
    guest.finished = saved.finished;
    return guest;
}
