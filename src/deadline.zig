//! A time limit for blocking network steps. std's `connect` has no timeout yet and stream reads have
//! none, so the step runs as its own task and is canceled when the time is up, which interrupts a
//! blocked connect, accept or read (see `std.Io.Future.cancel`).

const std = @import("std");

const Io = std.Io;

/// What `run` can fail with besides the errors of `function`.
pub const Error = error{Timeout} || Io.ConcurrentError || Io.Cancelable;

fn Result(comptime function: anytype) type {
    const Return = @typeInfo(@TypeOf(function)).@"fn".return_type.?;
    return (@typeInfo(Return).error_union.error_set || Error)!void;
}

/// Runs `function`, which returns an error union of `void`, and gives up after `limit` with `error.Timeout`.
/// Returns once `function` ended, so whatever it wrote through `args` is safe to look at, also on errors.
/// Cancelling the caller cancels `function` too.
pub fn run(io: Io, limit: Io.Duration, comptime function: anytype, args: std.meta.ArgsTuple(@TypeOf(function))) Result(function) {
    const Outcome = union(enum) {
        done: @typeInfo(@TypeOf(function)).@"fn".return_type.?,
        timeout: Io.Cancelable!void,
    };
    var buffer: [2]Outcome = undefined;
    var select: Io.Select(Outcome) = .init(io, &buffer);
    defer select.cancelDiscard();
    try select.concurrent(.done, function, args);
    try select.concurrent(.timeout, Io.sleep, .{ io, limit, .awake });
    return switch (try select.await()) {
        .done => |result| result,
        .timeout => error.Timeout,
    };
}

fn quick(value: *u32) error{Odd}!void {
    value.* += 1;
    if (value.* % 2 == 1) return error.Odd;
}

fn acceptOne(server: *Io.net.Server, io: Io) !void {
    const stream = try server.accept(io);
    stream.close(io);
}

test "a step that ends in time gives its own result" {
    var value: u32 = 0;
    try std.testing.expectError(error.Odd, run(std.testing.io, .fromSeconds(5), quick, .{&value}));
    try run(std.testing.io, .fromSeconds(5), quick, .{&value});
    try std.testing.expectEqual(2, value);
}

test "a blocked accept is interrupted when the time is up" {
    const io = std.testing.io;
    const address: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var server = try address.listen(io, .{});
    defer server.deinit(io);
    const start = Io.Clock.awake.now(io).toMilliseconds();
    try std.testing.expectError(error.Timeout, run(io, .fromMilliseconds(100), acceptOne, .{ &server, io }));
    try std.testing.expect(Io.Clock.awake.now(io).toMilliseconds() - start < 5000);
}
