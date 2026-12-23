//! The host's connection to one device: dials its addresses in order, keeps the session up and redials with
//! backoff, on its own task, and moves the jobs the device has, its `Errand`s, usually one, a farm takes several. The main loop takes what changed with `take`, and
//! gives, follows and ends jobs. Lives on the heap, the task holds a pointer to it.

const std = @import("std");
const Capabilities = @import("Capabilities.zig");
const constants = @import("constants.zig");
const deadline = @import("deadline.zig");
const device_status = @import("device_status.zig");
const Devices = @import("Devices.zig");
const Errand = @import("Errand.zig");
const Job = @import("Job.zig");
const keys = @import("keys.zig");
const log = @import("log.zig");
const Outgoing = @import("Outgoing.zig");
const Queue = @import("Queue.zig");
const Session = @import("Session.zig");
const tcp = @import("tcp.zig");
const wire = @import("wire.zig");

const Link = @This();
const Allocator = std.mem.Allocator;
const Io = std.Io;
const secureZero = std.crypto.secureZero;

const stream_buffer_size = 4096;

/// What every link of this daemon shares, must outlive them.
pub const Shared = struct {
    gpa: Allocator,
    io: Io,
    keys_dir: Io.Dir,
    own_name: []const u8,
    /// This install's id in hex, what is offered says it came through here.
    own_id: []const u8,
    /// Set when a device unpaired and its key was deleted here.
    keys_changed: std.atomic.Value(bool) = .init(false),
};

shared: *Shared,
/// Only `rename` changes it, under `mutex`. The task reads it with `copyName`, the main loop as it is.
name: []u8,
/// Changes under `mutex` too, see `setAddresses`.
addresses: []const []const u8,
/// Set when the addresses changed, ends the wait for the next dial.
redial: Io.Event = .unset,
psk: [keys.psk_length]u8,
task: Io.Future(void),
done: std.atomic.Value(bool) = .init(false),
leaving: std.atomic.Value(bool),
mutex: Io.Mutex = .init,
/// Guarded by `mutex`, like everything up to `opened`.
update: Devices.Update = .{},
changed: bool = false,
/// Open while the device can be told something.
session: ?*Session = null,
/// Where the session is connected, only valid while there is one.
connected_at: []const u8 = "",
/// The device told all the jobs of ours it has, they are in `held`.
listed: bool = false,
held: std.ArrayList(Held) = .empty,
errands: std.ArrayList(Errand) = .empty,
/// Only the task uses the rest.
opened: bool = false,
told: bool = false,
last_reason: ?anyerror = null,

/// A job of ours on the device, also after it finished there.
const Held = struct {
    id: []u8,
    /// Not wanted any more. The device confirms once it is gone, until then its reports are ignored.
    dropping: bool = false,
    told: bool = false,
};

/// Starts dialing `addresses`. A `leaving` link connects once, only to tell the device to forget the key.
pub fn create(shared: *Shared, name: []const u8, addresses: []const []const u8, psk: [keys.psk_length]u8, leaving: bool) !*Link {
    const gpa = shared.gpa;
    const link = try gpa.create(Link);
    errdefer gpa.destroy(link);
    const own_copy = try gpa.dupe(u8, name);
    errdefer gpa.free(own_copy);
    const addresses_copy = try copyAddresses(gpa, addresses);
    errdefer freeAddresses(gpa, addresses_copy);
    link.* = .{
        .shared = shared,
        .name = own_copy,
        .addresses = addresses_copy,
        .psk = psk,
        .task = undefined,
        .leaving = .init(leaving),
    };
    errdefer secureZero(u8, &link.psk);
    link.task = try shared.io.concurrent(work, .{link});
    return link;
}

/// Ends the connection at once and frees the link.
pub fn destroy(link: *Link) void {
    const gpa = link.shared.gpa;
    link.task.cancel(link.shared.io);
    link.update.deinit(gpa);
    for (link.errands.items) |*errand| errand.deinit();
    link.errands.deinit(gpa);
    link.forgetHeld();
    link.held.deinit(gpa);
    secureZero(u8, &link.psk);
    gpa.free(link.name);
    freeAddresses(gpa, link.addresses);
    gpa.destroy(link);
}

/// Calls the device `to`, the connection and its job go on. Its key must have been renamed already.
pub fn rename(link: *Link, to: []const u8) Allocator.Error!void {
    const copy = try link.shared.gpa.dupe(u8, to);
    link.lock();
    defer link.unlock();
    link.shared.gpa.free(link.name);
    link.name = copy;
    // `jobs/<id>.json` has the name too.
    for (link.errands.items) |*errand| errand.changed = true;
}

/// Uses `addresses` from now on. A connection to one of them stays, another one ends and the device is dialed
/// again, its job goes on.
pub fn setAddresses(link: *Link, addresses: []const []const u8) Allocator.Error!void {
    if (Devices.sameAddresses(link.addresses, addresses)) return;
    const gpa = link.shared.gpa;
    const copy = try copyAddresses(gpa, addresses);
    link.lock();
    defer link.unlock();
    freeAddresses(gpa, link.addresses);
    link.addresses = copy;
    if (link.session) |session| {
        if (!link.hasAddress(link.connected_at)) session.close();
    }
    link.redial.set(link.shared.io);
}

fn copyAddresses(gpa: Allocator, addresses: []const []const u8) Allocator.Error![]const []const u8 {
    const copy = try gpa.alloc([]const u8, addresses.len);
    var count: usize = 0;
    errdefer {
        for (copy[0..count]) |address| gpa.free(address);
        gpa.free(copy);
    }
    for (addresses, copy) |from, *to| {
        to.* = try gpa.dupe(u8, from);
        count += 1;
    }
    return copy;
}

fn freeAddresses(gpa: Allocator, addresses: []const []const u8) void {
    for (addresses) |address| gpa.free(address);
    gpa.free(addresses);
}

fn hasAddress(link: *const Link, wanted: []const u8) bool {
    for (link.addresses) |address| {
        if (std.mem.eql(u8, address, wanted)) return true;
    }
    return false;
}

/// Tells the device to forget the key if it can be reached, then the link is `isDone`.
pub fn leave(link: *Link) void {
    link.leaving.store(true, .release);
}

/// True once `leave` was called.
pub fn isLeaving(link: *const Link) bool {
    return link.leaving.load(.acquire);
}

/// True when the task ended by itself: it left, or the device unpaired.
pub fn isDone(link: *const Link) bool {
    return link.done.load(.acquire);
}

/// What changed since the last call, null if nothing did. The caller owns its `caps`, `profile` and `address`.
pub fn take(link: *Link) ?Devices.Update {
    const io = link.shared.io;
    link.mutex.lockUncancelable(io);
    defer link.mutex.unlock(io);
    if (!link.changed) return null;
    link.changed = false;
    defer {
        link.update.caps = null;
        link.update.profile = null;
        link.update.address = null;
    }
    return link.update;
}

/// Whether the device can get a job: connected, and nothing left to clean up. How many it takes the caller knows.
pub fn isFree(link: *Link) bool {
    link.lock();
    defer link.unlock();
    if (link.session == null or !link.listed) return false;
    for (link.held.items) |held| {
        if (held.dropping) return false;
    }
    return true;
}

/// Whether the device is connected right now.
pub fn isConnected(link: *Link) bool {
    link.lock();
    defer link.unlock();
    return link.session != null;
}

/// Gives the device `job`, or with `asking` one it got before a restart. It must not have it already.
pub fn give(link: *Link, job: *const Job, grace_s: u32, phase: Errand.Phase) !void {
    var errand = try Errand.init(link.shared.gpa, link.shared.io, job, link.shared.own_id, grace_s, phase);
    errdefer errand.deinit();
    link.lock();
    defer link.unlock();
    std.debug.assert(link.findErrand(job.id) == null);
    // The device's jobs were told already, so it is known whether this one is there.
    if (link.listed) errand.listed();
    try link.errands.append(link.shared.gpa, errand);
}

/// Whether the job `id` is with the device.
pub fn hasErrand(link: *Link, id: []const u8) bool {
    link.lock();
    defer link.unlock();
    return link.findErrand(id) != null;
}

/// Calls `use(context, *Errand)` with the errand of the job `id`, if there is one.
pub fn withErrand(link: *Link, id: []const u8, context: anytype, comptime use: anytype) void {
    link.lock();
    defer link.unlock();
    if (link.findErrand(id)) |index| use(context, &link.errands.items[index]);
}

/// Forgets the errand of the job `id`. What the device has of it is dropped by `dropUnwanted`.
pub fn endErrand(link: *Link, id: []const u8) void {
    link.lock();
    defer link.unlock();
    link.removeErrand(link.findErrand(id) orelse return);
}

/// Forgets every errand for which `isUnwanted(context, *Errand)` is true. Returns whether there was one.
pub fn endErrands(link: *Link, context: anytype, comptime isUnwanted: anytype) bool {
    link.lock();
    defer link.unlock();
    var ended = false;
    var i = link.errands.items.len;
    while (i > 0) {
        i -= 1;
        if (!isUnwanted(context, &link.errands.items[i])) continue;
        link.removeErrand(i);
        ended = true;
    }
    return ended;
}

fn removeErrand(link: *Link, index: usize) void {
    // The order is the one they are sent in.
    var errand = link.errands.orderedRemove(index);
    errand.deinit();
}

fn findErrand(link: *const Link, id: []const u8) ?usize {
    for (link.errands.items, 0..) |errand, i| {
        if (std.mem.eql(u8, errand.id, id)) return i;
    }
    return null;
}

/// Tells the device to delete the jobs that aren't an errand or waiting in `q` to be acknowledged.
pub fn dropUnwanted(link: *Link, q: *const Queue) void {
    link.lock();
    defer link.unlock();
    for (link.held.items) |*held| {
        if (held.dropping) continue;
        if (link.findErrand(held.id) != null) continue;
        if (q.find(held.id)) |index| {
            const job = &q.jobs.items[index];
            if (job.state == .done and job.isOn(link.name)) continue;
        }
        held.dropping = true;
    }
}

fn work(link: *Link) void {
    defer link.done.store(true, .release);
    var failures: usize = 0;
    while (true) {
        const last = link.isLeaving();
        link.opened = false;
        link.redial.reset();
        const reason = link.connect();
        if (reason == error.Canceled) return;
        link.lost(reason);
        if (last or link.told or reason == error.Unpaired) return;
        if (link.opened) failures = 0;
        const wait_ms = constants.redial_backoff_ms[@min(failures, constants.redial_backoff_ms.len - 1)];
        failures += 1;
        link.redial.waitTimeout(link.shared.io, .{ .duration = .{ .raw = .fromMilliseconds(wait_ms), .clock = .awake } }) catch |e| switch (e) {
            error.Timeout => continue,
            error.Canceled => return,
        };
        failures = 0;
    }
}

/// Tries the addresses in order and stays connected to the first where the device answers. Returns why that
/// ended, or why there was none.
fn connect(link: *Link) anyerror {
    const gpa = link.shared.gpa;
    link.lock();
    const copied = copyAddresses(gpa, link.addresses);
    link.unlock();
    const addresses = copied catch |e| return e;
    defer freeAddresses(gpa, addresses);
    const limit: Io.Duration = .fromSeconds(if (addresses.len > 1) constants.dial_next_timeout_s else constants.dial_timeout_s);
    var result: anyerror = error.NoAddress;
    for (addresses) |address| {
        const reason = link.connectTo(address, limit);
        if (link.opened or reason == error.Canceled) return reason;
        // A device that lost the key says more than an address that doesn't answer.
        if (result != error.UnknownKey) result = reason;
    }
    return result;
}

fn connectTo(link: *Link, address: []const u8, limit: Io.Duration) anyerror {
    const io = link.shared.io;
    var stream: ?Io.net.Stream = null;
    defer if (stream) |s| s.close(io);
    deadline.run(io, limit, tcp.connect, .{ io, address, &stream }) catch |e| return e;
    var buffers: [2][stream_buffer_size]u8 = undefined;
    var reader = stream.?.reader(io, &buffers[0]);
    var writer = stream.?.writer(io, &buffers[1]);
    var session: ?Session = null;
    defer if (session) |*s| s.deinit();
    deadline.run(io, limit, open, .{ link, &reader.interface, &writer.interface, &session }) catch |e| return e;
    link.opened = true;
    link.last_reason = null;
    var name_buffer: NameBuffer = undefined;
    log.info("connected to device {s} at {s}", .{ link.copyName(&name_buffer), address });
    link.attach(&session.?, address) catch |e| return e;
    defer link.detach();
    return session.?.run(link);
}

fn open(link: *Link, reader: *Io.Reader, writer: *Io.Writer, session: *?Session) anyerror!void {
    const shared = link.shared;
    session.* = try Session.dial(shared.gpa, shared.io, reader, writer, shared.own_name, link.psk);
}

fn attach(link: *Link, session: *Session, address: []const u8) Allocator.Error!void {
    const gpa = link.shared.gpa;
    const copy = try gpa.dupe(u8, address);
    link.lock();
    defer link.unlock();
    if (link.update.address) |unread| gpa.free(unread);
    link.update.address = copy;
    link.connected_at = address;
    // The addresses changed while it connected.
    if (!link.hasAddress(address)) session.close();
    link.session = session;
    link.listed = false;
    link.forgetHeld();
    for (link.errands.items) |*errand| errand.reconnect();
}

fn detach(link: *Link) void {
    link.lock();
    defer link.unlock();
    link.session = null;
}

fn forgetHeld(link: *Link) void {
    for (link.held.items) |held| link.shared.gpa.free(held.id);
    link.held.clearRetainingCapacity();
}

const NameBuffer = [constants.name_max_bytes]u8;

/// Only a name a key can have gets a link, so it fits.
fn copyName(link: *Link, buffer: *NameBuffer) []const u8 {
    link.lock();
    defer link.unlock();
    @memcpy(buffer[0..link.name.len], link.name);
    return buffer[0..link.name.len];
}

fn lock(link: *Link) void {
    link.mutex.lockUncancelable(link.shared.io);
}

fn unlock(link: *Link) void {
    link.mutex.unlock(link.shared.io);
}

/// For `Session.run`.
pub fn handle(link: *Link, session: *Session, message: Session.Message) !void {
    const shared = link.shared;
    const io = shared.io;
    switch (message) {
        .status => |text| {
            const status = try device_status.parse(shared.gpa, text);
            link.mutex.lockUncancelable(io);
            defer link.mutex.unlock(io);
            if (link.update.caps) |*unread| unread.deinit(shared.gpa);
            link.update.caps = status.caps;
            link.update.state = if (status.room.paused) .paused else if (status.room.busy) .busy else .idle;
            link.update.slots = status.room.slots;
            if (link.update.profile) |*unread| unread.deinit(shared.gpa);
            link.update.profile = status.profile;
            link.update.last_seen = Io.Clock.real.now(io).toSeconds();
            link.update.is_unreachable = false;
            link.update.version_issue = null;
            link.changed = true;
        },
        .rtt_ms => |rtt_ms| {
            link.mutex.lockUncancelable(io);
            defer link.mutex.unlock(io);
            link.update.last_seen = Io.Clock.real.now(io).toSeconds();
            if (link.update.rtt_ms != rtt_ms) link.changed = true;
            link.update.rtt_ms = rtt_ms;
        },
        .unpair => {
            var name_buffer: NameBuffer = undefined;
            const name = link.copyName(&name_buffer);
            if (try keys.removeIfSame(io, shared.keys_dir, name, link.psk)) log.info("device {s} unpaired", .{name});
            shared.keys_changed.store(true, .release);
            return error.Unpaired;
        },
        .chunk => |chunk| {
            const bytes = link.write(chunk) orelse return;
            try session.sendJob(.received, wire.Offset{ .id = chunk.id, .bytes = bytes });
        },
        .job => |job| {
            var arena: std.heap.ArenaAllocator = .init(shared.gpa);
            defer arena.deinit();
            try link.handleJob(session, arena.allocator(), job.kind, job.body);
        },
    }
}

fn handleJob(link: *Link, session: *Session, arena: Allocator, kind: wire.Kind, body: []const u8) !void {
    switch (kind) {
        .report => {
            const report = try wire.parse(wire.Report, arena, body);
            const from = try link.takeReport(session, report) orelse return;
            try session.sendJob(.fetch, wire.Offset{ .id = report.id, .bytes = from });
        },
        .listed => {
            link.lock();
            defer link.unlock();
            link.listed = true;
            for (link.errands.items) |*errand| errand.listed();
        },
        .dropped => link.takeDropped((try wire.parse(wire.Named, arena, body)).id),
        .received => {
            const news = try wire.parse(wire.Offset, arena, body);
            link.lock();
            defer link.unlock();
            const errand = link.errandOf(news.id) orelse return;
            errand.confirm(news.bytes);
            session.wakePump();
        },
        .end => {
            const news = try wire.parse(wire.End, arena, body);
            link.lock();
            defer link.unlock();
            const errand = link.errandOf(news.id) orelse return;
            errand.end(link.shared.io, news.hash);
        },
        // Those only go to devices.
        .offer, .drop, .pause, .fetch => return error.BadMessage,
    }
}

/// Returns where to fetch the output from when it is ready.
fn takeReport(link: *Link, session: *Session, report: wire.Report) !?u64 {
    link.lock();
    defer link.unlock();
    if (link.findHeld(report.id)) |index| {
        if (link.held.items[index].dropping) return null;
        if (report.state == .refused) link.shared.gpa.free(link.held.swapRemove(index).id);
    } else if (report.state != .refused) {
        try link.hold(report.id);
    }
    const errand = link.errandOf(report.id) orelse return null;
    const from = try errand.take(report);
    if (errand.outgoing != null) session.wakePump();
    return from;
}

fn takeDropped(link: *Link, id: []const u8) void {
    link.lock();
    defer link.unlock();
    const index = link.findHeld(id) orelse return;
    link.shared.gpa.free(link.held.swapRemove(index).id);
}

fn write(link: *Link, chunk: Session.Chunk) ?u64 {
    link.lock();
    defer link.unlock();
    const errand = link.errandOf(chunk.id) orelse return null;
    return errand.write(link.shared.io, chunk.offset, chunk.data);
}

/// The errand of the job `id` if the device isn't dropping an older version of it.
fn errandOf(link: *Link, id: []const u8) ?*Errand {
    const at = link.findErrand(id) orelse return null;
    if (link.findHeld(id)) |index| if (link.held.items[index].dropping) return null;
    return &link.errands.items[at];
}

fn hold(link: *Link, id: []const u8) Allocator.Error!void {
    const gpa = link.shared.gpa;
    try link.held.ensureUnusedCapacity(gpa, 1);
    link.held.appendAssumeCapacity(.{ .id = try gpa.dupe(u8, id) });
}

fn findHeld(link: *const Link, id: []const u8) ?usize {
    for (link.held.items, 0..) |held, i| {
        if (std.mem.eql(u8, held.id, id)) return i;
    }
    return null;
}

/// For `Session.run`.
pub fn tick(link: *Link, session: *Session) !void {
    if (link.isLeaving()) {
        link.told = true;
        return session.sendUnpair();
    }
    while (try link.nextMessage()) |message| {
        defer link.shared.gpa.free(message.text);
        try session.sendJobText(message.kind, message.text);
    }
}

/// For `Session.run`.
pub fn pump(link: *Link, session: *Session) !void {
    return Outgoing.pump(link, &link.mutex, session);
}

/// For `Outgoing.pump`. One input after the other, so the first render starts as soon as it can.
pub fn outgoingFile(link: *Link) ?*Outgoing {
    const errand = link.sending() orelse return null;
    return &errand.outgoing.?;
}

/// For `Outgoing.pump`.
pub fn readFailed(link: *Link) void {
    link.sending().?.failSending();
}

fn sending(link: *Link) ?*Errand {
    for (link.errands.items) |*errand| {
        if (errand.outgoing) |out| if (!out.ended) return errand;
    }
    return null;
}

/// The next thing to tell the device, sent without holding the mutex. Drops go before the offer, which may be
/// for the same job.
fn nextMessage(link: *Link) !?struct { kind: wire.Kind, text: []u8 } {
    const gpa = link.shared.gpa;
    link.lock();
    defer link.unlock();
    for (link.held.items) |*held| {
        if (!held.dropping or held.told) continue;
        const text = try wire.render(gpa, wire.Named{ .id = held.id });
        held.told = true;
        return .{ .kind = .drop, .text = text };
    }
    for (link.errands.items) |*errand| {
        if (errand.phase == .offering and link.listed and !errand.offer_sent) {
            const text = try gpa.dupe(u8, errand.offer);
            errdefer gpa.free(text);
            // The device has it from here on, a cancel or an edit before its first report has to drop it too.
            try link.hold(errand.id);
            errand.offer_sent = true;
            return .{ .kind = .offer, .text = text };
        }
        if (errand.phase == .rendering and errand.want_paused != errand.told_paused) {
            const text = try wire.render(gpa, wire.Pause{ .id = errand.id, .paused = errand.want_paused });
            errand.told_paused = errand.want_paused;
            return .{ .kind = .pause, .text = text };
        }
    }
    return null;
}

fn lost(link: *Link, reason: anyerror) void {
    // Redials go on for as long as the device is away, so each reason is logged once.
    var name_buffer: NameBuffer = undefined;
    const name = link.copyName(&name_buffer);
    const said = if (link.last_reason) |last| last == reason else false;
    if (link.opened) {
        log.info("disconnected from device {s}: {t}", .{ name, reason });
    } else if (!said) {
        log.info("cannot reach device {s}: {t}", .{ name, reason });
        link.last_reason = reason;
    }
    const io = link.shared.io;
    link.mutex.lockUncancelable(io);
    defer link.mutex.unlock(io);
    const state: Devices.RemoteState = if (reason == error.UnknownKey) .unpaired else .offline;
    // A connection that just dropped gets a redial before the device counts as unreachable.
    const is_unreachable = !link.opened and state == .offline;
    const issue: ?Devices.VersionIssue = switch (reason) {
        error.PeerTooOld => .too_old,
        error.PeerTooNew => .too_new,
        else => null,
    };
    if (link.update.state == state and link.update.rtt_ms == null and link.update.is_unreachable == is_unreachable and link.update.version_issue == issue) return;
    link.update.version_issue = issue;
    link.update.is_unreachable = is_unreachable;
    link.update.state = state;
    link.update.rtt_ms = null;
    link.changed = true;
}

const test_util = @import("test_util.zig");

test "a job edited before the device's first report is dropped and offered again, the old copy's reports are ignored" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var shared: Shared = .{ .gpa = gpa, .io = std.testing.io, .keys_dir = tmp.dir, .own_name = "host", .own_id = "h" };
    // It never connects, the test plays the session.
    const link = try create(&shared, "phone", &.{}, @splat(1), false);
    defer link.destroy();
    var job = try test_util.job(gpa,
        \\{"id":"a","owner":1,"args":["ffmpeg"],"input":{"url":"https://x/v"},"temp":"/nonexistent/a.mkv"}
    );
    defer job.deinit(gpa);
    link.listed = true;
    try link.give(&job, 60, .offering);
    try expectNext(link, .offer);

    link.endErrand("a");
    link.dropUnwanted(&.{});
    try link.give(&job, 60, .offering);
    try expectNext(link, .drop);
    var session: Session = undefined;
    try std.testing.expectEqual(null, try link.takeReport(&session, .{ .id = "a", .state = .done, .bytes = 5 }));
    try std.testing.expectEqual(.offering, link.errands.items[0].phase);
    link.takeDropped("a");
    _ = try link.takeReport(&session, .{ .id = "a", .state = .rendering });
    try std.testing.expectEqual(.rendering, link.errands.items[0].phase);
}

test "several jobs are offered one by one, and their inputs go one after the other" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var shared: Shared = .{ .gpa = gpa, .io = std.testing.io, .keys_dir = tmp.dir, .own_name = "host", .own_id = "h" };
    const link = try create(&shared, "farm", &.{}, @splat(1), false);
    defer link.destroy();
    link.listed = true;
    const input = try tmp.dir.realPathFileAlloc(std.testing.io, ".", gpa);
    defer gpa.free(input);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "in.mkv", .data = "12345" });
    for ([_][]const u8{ "a", "b" }) |id| {
        const text = try std.fmt.allocPrint(gpa,
            \\{{"id":"{s}","owner":1,"args":["ffmpeg"],"input":{{"path":"{s}/in.mkv"}},"temp":"/nonexistent/{s}.mkv"}}
        , .{ id, input, id });
        defer gpa.free(text);
        var job = try test_util.job(gpa, text);
        defer job.deinit(gpa);
        try link.give(&job, 60, .offering);
    }
    try expectNext(link, .offer);
    try expectNext(link, .offer);
    try std.testing.expectEqual(null, try link.nextMessage());

    link.errands.items[0].outgoing = try .init(gpa, "a", input, 5, 0);
    link.errands.items[1].outgoing = try .init(gpa, "b", input, 5, 0);
    try std.testing.expectEqualStrings("a", link.outgoingFile().?.jobId());
    link.outgoingFile().?.ended = true;
    try std.testing.expectEqualStrings("b", link.outgoingFile().?.jobId());
    link.readFailed();
    try std.testing.expectEqual(.failed, link.errands.items[1].phase);
    try std.testing.expectEqual(null, link.outgoingFile());

    link.endErrand("a");
    try std.testing.expect(!link.hasErrand("a") and link.hasErrand("b"));
}

fn expectNext(link: *Link, kind: wire.Kind) !void {
    const message = (try link.nextMessage()).?;
    defer link.shared.gpa.free(message.text);
    try std.testing.expectEqual(kind, message.kind);
}
