//! The one pairing request this machine takes part in, asking or asked (see "Pairing by request" in doc/DESIGN.md):
//! the number, when it ends and what the user said. The main loop answers it, the connection's task shows it and
//! waits for the answer, so every call takes the mutex. Must not move while a request runs.

const std = @import("std");
const constants = @import("constants.zig");
const pairing_file = @import("pairing_file.zig");
const Window = @import("Window.zig");

const Ask = @This();
const Io = std.Io;

/// What this machine's user said.
pub const Answer = enum(u8) { none, yes, no };

/// Digits of the number both machines show.
pub const Number = [constants.ask_number_digits]u8;

/// Names one request, random.
pub const Id = [constants.ask_id_length * 2]u8;

/// A shown request, copied out for `pairing.json`.
pub const View = struct {
    id: Id,
    name_buffer: [constants.name_max_bytes]u8,
    name_length: usize,
    number: Number,
    until: i64,
    incoming: bool,
    answered: bool,

    /// The peer's name.
    pub fn name(view: *const View) []const u8 {
        return view.name_buffer[0..view.name_length];
    }
};

mutex: Io.Mutex = .init,
answered: Io.Condition = .init,
/// Claimed by a connection or a pairing we started, `view` follows once there is a number.
taken: bool = false,
incoming: bool = false,
view: ?View = null,
until_ms: i64 = 0,
answer: Answer = .none,
/// Incoming requests are refused until then, on the awake clock.
refuse_until_ms: ?i64 = null,
outcome: ?Window.Outcome = null,
dirty: bool = false,

/// Takes the request for one pairing, false while another one has it, or for an incoming one soon after a no. Give
/// it back with `release`. `now_ms` is the awake clock.
pub fn claim(ask: *Ask, io: Io, incoming: bool, now_ms: i64) bool {
    ask.mutex.lockUncancelable(io);
    defer ask.mutex.unlock(io);
    if (ask.taken) return false;
    if (incoming) if (ask.refuse_until_ms) |at| if (now_ms < at) return false;
    ask.taken = true;
    ask.incoming = incoming;
    ask.answer = .none;
    return true;
}

/// Shows the claimed request, from here on it can be answered for `constants.ask_window_s`. `unix` is the wall clock in seconds.
pub fn show(ask: *Ask, io: Io, peer: []const u8, number: Number, now_ms: i64, unix: i64) void {
    ask.mutex.lockUncancelable(io);
    defer ask.mutex.unlock(io);
    var random: [constants.ask_id_length]u8 = undefined;
    io.random(&random);
    var view: View = .{
        .id = std.fmt.bytesToHex(random, .lower),
        .name_buffer = undefined,
        .name_length = peer.len,
        .number = number,
        .until = unix + constants.ask_window_s,
        .incoming = ask.incoming,
        .answered = false,
    };
    @memcpy(view.name_buffer[0..peer.len], peer);
    ask.view = view;
    ask.until_ms = now_ms + constants.ask_window_s * 1000;
    ask.dirty = true;
}

/// Stores the user's answer to the request `id`. A yes can still turn into a no, a no is final. False when that
/// request is gone.
pub fn give(ask: *Ask, io: Io, id: []const u8, yes: bool) bool {
    ask.mutex.lockUncancelable(io);
    defer ask.mutex.unlock(io);
    const view = if (ask.view) |*v| v else return false;
    if (!std.mem.eql(u8, &view.id, id)) return false;
    if (ask.answer == .no or (ask.answer == .yes and yes)) return true;
    ask.answer = if (yes) .yes else .no;
    view.answered = true;
    ask.dirty = true;
    ask.answered.broadcast(io);
    return true;
}

/// Blocks until the answer is another one than `seen`.
pub fn wait(ask: *Ask, io: Io, seen: Answer) Io.Cancelable!Answer {
    ask.mutex.lockUncancelable(io);
    defer ask.mutex.unlock(io);
    while (ask.answer == seen) try ask.answered.wait(io, &ask.mutex);
    return ask.answer;
}

/// Whether the time is up, or so close that the other side ran out of it first.
pub fn isOver(ask: *Ask, io: Io, now_ms: i64) bool {
    ask.mutex.lockUncancelable(io);
    defer ask.mutex.unlock(io);
    return ask.view != null and now_ms >= ask.until_ms - constants.ask_end_slack_ms;
}

/// Ends the claimed request. `outcome` is kept for `takeOutcome`.
pub fn release(ask: *Ask, io: Io, now_ms: i64, outcome: ?Window.Outcome) void {
    ask.mutex.lockUncancelable(io);
    defer ask.mutex.unlock(io);
    if (ask.incoming and ask.answer == .no) ask.refuse_until_ms = now_ms + constants.ask_refuse_s * 1000;
    ask.taken = false;
    if (ask.view != null) ask.dirty = true;
    ask.view = null;
    if (outcome) |o| ask.outcome = o;
}

/// The outcome of the latest incoming request since the last call, null if none finished.
pub fn takeOutcome(ask: *Ask, io: Io) ?Window.Outcome {
    ask.mutex.lockUncancelable(io);
    defer ask.mutex.unlock(io);
    const outcome = ask.outcome;
    ask.outcome = null;
    return outcome;
}

/// True once after what `snapshot` gives changed.
pub fn takeDirty(ask: *Ask, io: Io) bool {
    ask.mutex.lockUncancelable(io);
    defer ask.mutex.unlock(io);
    defer ask.dirty = false;
    return ask.dirty;
}

/// True while a request runs, also before it has a number.
pub fn isActive(ask: *Ask, io: Io) bool {
    ask.mutex.lockUncancelable(io);
    defer ask.mutex.unlock(io);
    return ask.taken;
}

/// The shown request, null if there is none.
pub fn snapshot(ask: *Ask, io: Io) ?View {
    ask.mutex.lockUncancelable(io);
    defer ask.mutex.unlock(io);
    return ask.view;
}

test "one request at a time, and none from outside for a while after a no" {
    const io = std.testing.io;
    var ask: Ask = .{};
    try std.testing.expect(ask.claim(io, true, 0));
    try std.testing.expect(!ask.claim(io, true, 0));
    try std.testing.expect(!ask.claim(io, false, 0));
    ask.show(io, "host", "123456".*, 0, 100);
    const id = ask.snapshot(io).?.id;
    try std.testing.expect(ask.give(io, &id, false));
    ask.release(io, 1000, .{ .error_kind = .declined });
    try std.testing.expect(!ask.claim(io, true, 30_999));
    try std.testing.expect(ask.claim(io, false, 1000));
    ask.release(io, 1000, null);
    try std.testing.expect(ask.claim(io, true, 31_000));
    ask.release(io, 31_000, null);
    try std.testing.expect(ask.claim(io, true, 31_000));
}

test "an answer to a request that is gone does nothing, and a no is final" {
    const io = std.testing.io;
    var ask: Ask = .{};
    _ = ask.claim(io, true, 0);
    ask.show(io, "host", "123456".*, 0, 100);
    const old = ask.snapshot(io).?.id;
    ask.release(io, 0, null);
    try std.testing.expect(!ask.give(io, &old, true));
    _ = ask.claim(io, true, 0);
    ask.show(io, "host", "123456".*, 0, 100);
    try std.testing.expect(!ask.give(io, &old, true));
    try std.testing.expectEqual(.none, ask.answer);
    const id = ask.snapshot(io).?.id;
    try std.testing.expect(ask.give(io, &id, true));
    try std.testing.expect(ask.snapshot(io).?.answered);
    try std.testing.expectEqual(.yes, try ask.wait(io, .none));
    try std.testing.expect(ask.give(io, &id, false));
    try std.testing.expect(ask.give(io, &id, true));
    try std.testing.expectEqual(.no, try ask.wait(io, .yes));
}
