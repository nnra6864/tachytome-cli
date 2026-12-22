//! The connections that haven't proven yet that they may be here. There is room for a few, and one address
//! can't take all of it, so a flood from one machine doesn't keep the paired ones out. The accept loop claims
//! and the connection tasks release, so every call takes the mutex.

const std = @import("std");
const constants = @import("constants.zig");

const Pending = @This();
const Io = std.Io;

/// An address without the port, an IPv4 one as IPv6 has it.
pub const Address = [16]u8;

mutex: Io.Mutex = .init,
/// The address each open connection came from.
slots: [constants.pending_max]?Address = @splat(null),

/// Takes a slot for a connection from `address`, null when there are too many. Give it back with `release`.
pub fn claim(pending: *Pending, io: Io, address: Address) ?usize {
    pending.mutex.lockUncancelable(io);
    defer pending.mutex.unlock(io);
    var free: ?usize = null;
    var from_address: usize = 0;
    for (pending.slots, 0..) |slot, i| {
        const other = slot orelse {
            free = i;
            continue;
        };
        if (std.mem.eql(u8, &other, &address)) from_address += 1;
    }
    if (from_address >= constants.pending_per_address_max) return null;
    const slot = free orelse return null;
    pending.slots[slot] = address;
    return slot;
}

/// The connection of `slot` is through or closed.
pub fn release(pending: *Pending, io: Io, slot: usize) void {
    pending.mutex.lockUncancelable(io);
    defer pending.mutex.unlock(io);
    pending.slots[slot] = null;
}

fn testAddress(a: u8, b: u8) Address {
    return .{ 0xfd, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, a, b };
}

test "one address can't take every slot, and a released one is free again" {
    const io = std.testing.io;
    var pending: Pending = .{};
    var last: usize = undefined;
    for (0..constants.pending_per_address_max) |_| last = pending.claim(io, testAddress(0, 1)).?;
    try std.testing.expectEqual(null, pending.claim(io, testAddress(0, 1)));
    try std.testing.expect(pending.claim(io, testAddress(0, 2)) != null);
    pending.release(io, last);
    try std.testing.expect(pending.claim(io, testAddress(0, 1)) != null);
}

test "many addresses together can't go past the limit" {
    const io = std.testing.io;
    var pending: Pending = .{};
    for (0..constants.pending_max) |i| _ = pending.claim(io, testAddress(0, @intCast(i))).?;
    try std.testing.expectEqual(null, pending.claim(io, testAddress(1, 1)));
    pending.release(io, 3);
    try std.testing.expectEqual(3, pending.claim(io, testAddress(1, 1)));
}
