//! This device's pairing window: the code, when it ends, and whether a host is pairing right now.
//! The main loop opens and expires it, connection tasks of the listener claim and release it, so
//! every call takes the mutex. Must not move while the listener runs.

const std = @import("std");
const constants = @import("constants.zig");
const pairing = @import("pairing.zig");
const pairing_file = @import("pairing_file.zig");

const Window = @This();
const Io = std.Io;
const secureZero = std.crypto.secureZero;

/// Length of a code.
pub const code_length = constants.pair_code_digits;
/// The codes are `0` to `code_count - 1`, zero padded.
const code_count: u32 = std.math.pow(u32, 10, code_length);
/// The largest multiple of `code_count` a `u32` holds; samples from it up are drawn again, so every code is as likely.
const sample_limit: u64 = (@as(u64, std.math.maxInt(u32)) + 1) / code_count * code_count;
const code_format = std.fmt.comptimePrint("{{d:0>{d}}}", .{code_length});

/// A finished pairing on this side, for `last` in `pairing.json`. `name` is empty when it failed,
/// `pairing.accept` keeps the host's name to itself then.
pub const Outcome = struct {
    name_buffer: [constants.name_max_bytes]u8 = undefined,
    name_length: u8 = 0,
    error_kind: ?pairing_file.Error,

    /// The peer's name.
    pub fn name(outcome: *const Outcome) []const u8 {
        return outcome.name_buffer[0..outcome.name_length];
    }

    /// A successful pairing with `peer`.
    pub fn ok(peer: []const u8) Outcome {
        var outcome: Outcome = .{ .error_kind = null };
        @memcpy(outcome.name_buffer[0..peer.len], peer);
        outcome.name_length = @intCast(peer.len);
        return outcome;
    }
};

/// What `claim` hands a connection: the `pairing.Window` for `pairing.accept` and, if it took the
/// window, which opening it took. Give it back to `release`.
pub const Claim = struct {
    window: pairing.Window,
    generation: ?u32,
};

mutex: Io.Mutex = .init,
code: [code_length]u8 = @splat(0),
open: bool = false,
busy: bool = false,
generation: u32 = 0,
until_ms: i64 = 0,
until_unix: i64 = 0,
outcome: ?Outcome = null,

/// Opens the window with a fresh code for `constants.pair_window_s`, replacing an open one.
/// `now_ms` is the awake clock, `unix` the wall clock in seconds.
pub fn openFresh(window: *Window, io: Io, now_ms: i64, unix: i64) void {
    window.mutex.lockUncancelable(io);
    defer window.mutex.unlock(io);
    newCode(io, &window.code);
    window.open = true;
    window.generation +%= 1;
    window.until_ms = now_ms + constants.pair_window_s * 1000;
    window.until_unix = unix + constants.pair_window_s;
}

/// Closes the window when its time is up, true if it did.
pub fn expire(window: *Window, io: Io, now_ms: i64) bool {
    window.mutex.lockUncancelable(io);
    defer window.mutex.unlock(io);
    if (!window.open or now_ms < window.until_ms) return false;
    window.closeLocked();
    return true;
}

/// Closes the window.
pub fn close(window: *Window, io: Io) void {
    window.mutex.lockUncancelable(io);
    defer window.mutex.unlock(io);
    window.closeLocked();
}

/// Takes the window for one connection. The code is copied into `code`, which the caller zeroes.
pub fn claim(window: *Window, io: Io, code: *[code_length]u8) Claim {
    window.mutex.lockUncancelable(io);
    defer window.mutex.unlock(io);
    if (window.busy) return .{ .window = .busy, .generation = null };
    if (!window.open) return .{ .window = .closed, .generation = null };
    window.busy = true;
    code.* = window.code;
    return .{ .window = .{ .open = code }, .generation = window.generation };
}

/// Gives the window back after a connection. A `used` window is closed, unless a newer `pair_code`
/// opened it again meanwhile. `outcome` is kept for `takeOutcome`.
pub fn release(window: *Window, io: Io, taken: Claim, used: bool, outcome: ?Outcome) void {
    const generation = taken.generation orelse return;
    window.mutex.lockUncancelable(io);
    defer window.mutex.unlock(io);
    window.busy = false;
    if (used and generation == window.generation) window.closeLocked();
    if (outcome) |o| window.outcome = o;
}

/// The outcome of the latest pairing since the last call, null if none finished.
pub fn takeOutcome(window: *Window, io: Io) ?Outcome {
    window.mutex.lockUncancelable(io);
    defer window.mutex.unlock(io);
    const outcome = window.outcome;
    window.outcome = null;
    return outcome;
}

/// True while the window is open or a host is pairing.
pub fn isActive(window: *Window, io: Io) bool {
    window.mutex.lockUncancelable(io);
    defer window.mutex.unlock(io);
    return window.open or window.busy;
}

/// The open window for `pairing.json`, its code copied into `code`, null when closed.
pub fn snapshot(window: *Window, io: Io, code: *[code_length]u8) ?pairing_file.Window {
    window.mutex.lockUncancelable(io);
    defer window.mutex.unlock(io);
    if (!window.open) return null;
    code.* = window.code;
    return .{ .code = code, .until = window.until_unix };
}

fn closeLocked(window: *Window) void {
    window.open = false;
    secureZero(u8, &window.code);
}

/// A uniformly random code, zero padded.
pub fn newCode(io: Io, code: *[code_length]u8) void {
    while (true) {
        var sample: [4]u8 = undefined;
        io.random(&sample);
        const value = codeFromSample(std.mem.readInt(u32, &sample, .little)) orelse continue;
        _ = std.fmt.bufPrint(code, code_format, .{value}) catch unreachable; // the digits fill the buffer exactly
        return;
    }
}

/// The code a random `u32` gives, null if it is past the last whole run of `code_count`.
fn codeFromSample(sample: u32) ?u32 {
    if (sample >= sample_limit) return null;
    return sample % code_count;
}

test "a sample past the last whole million is drawn again" {
    try std.testing.expectEqual(0, codeFromSample(0).?);
    try std.testing.expectEqual(999_999, codeFromSample(4_293_999_999).?);
    try std.testing.expectEqual(null, codeFromSample(4_294_000_000));
    try std.testing.expectEqual(null, codeFromSample(std.math.maxInt(u32)));
}

test "codes are six digits" {
    for (0..1000) |_| {
        var code: [code_length]u8 = undefined;
        newCode(std.testing.io, &code);
        for (code) |c| try std.testing.expect(std.ascii.isDigit(c));
    }
}

test "a used window closes, an unused one stays open, a busy one refuses" {
    const io = std.testing.io;
    var window: Window = .{};
    var code: [code_length]u8 = undefined;
    try std.testing.expectEqual(.closed, std.meta.activeTag(window.claim(io, &code).window));
    window.openFresh(io, 0, 100);
    const first = window.claim(io, &code);
    try std.testing.expectEqualSlices(u8, &window.code, first.window.open);
    try std.testing.expectEqual(.busy, std.meta.activeTag(window.claim(io, &code).window));
    window.release(io, first, false, null);
    try std.testing.expect(window.open);
    const second = window.claim(io, &code);
    window.release(io, second, true, .{ .error_kind = .failed });
    try std.testing.expect(!window.open);
    try std.testing.expect(std.mem.allEqual(u8, &window.code, 0));
    try std.testing.expectEqual(.failed, window.takeOutcome(io).?.error_kind.?);
    try std.testing.expectEqual(null, window.takeOutcome(io));
}

test "a code opened again meanwhile outlives the used one" {
    const io = std.testing.io;
    var window: Window = .{};
    var code: [code_length]u8 = undefined;
    window.openFresh(io, 0, 100);
    const taken = window.claim(io, &code);
    window.openFresh(io, 10, 100);
    window.release(io, taken, true, null);
    try std.testing.expect(window.open);
}

test "the window closes after two minutes" {
    const io = std.testing.io;
    var window: Window = .{};
    window.openFresh(io, 1000, 50);
    try std.testing.expect(!window.expire(io, 120_999));
    try std.testing.expect(window.expire(io, 121_000));
    var code: [code_length]u8 = undefined;
    try std.testing.expectEqual(null, window.snapshot(io, &code));
}
