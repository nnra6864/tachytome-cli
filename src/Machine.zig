//! A machine that can render, as a farm knows it: which one it is, the farms on the way to it, and what it can do.
//! The way keeps farms that know each other from counting a machine twice or sending a job in circles.

const std = @import("std");
const Capabilities = @import("Capabilities.zig");

const Machine = @This();
const Allocator = std.mem.Allocator;

/// The install id in hex, empty for one too old to tell.
id: []const u8,
/// Ids of the farms a job goes through to get there, the nearest first. Empty for a machine right here.
via: []const []const u8 = &.{},
/// It could start a job right now.
free: bool = false,
/// Its memory isn't used, the strings live as long as the rest.
caps: Capabilities = .{},

/// A copy that lives in `arena`.
pub fn clone(machine: Machine, arena: Allocator) Allocator.Error!Machine {
    return .{
        .id = try arena.dupe(u8, machine.id),
        .via = try dupeIds(arena, machine.via),
        .free = machine.free,
        .caps = .{
            .ffmpeg = if (machine.caps.ffmpeg) |text| try arena.dupe(u8, text) else null,
            .encoders = try dupeIds(arena, machine.caps.encoders),
            .features = try dupeIds(arena, machine.caps.features),
        },
    };
}

/// Copies of all of them.
pub fn cloneAll(machines: []const Machine, arena: Allocator) Allocator.Error![]const Machine {
    const copy = try arena.alloc(Machine, machines.len);
    for (machines, copy) |from, *to| to.* = try from.clone(arena);
    return copy;
}

/// Whether both lists say the same.
pub fn eqlAll(a: []const Machine, b: []const Machine) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| {
        if (x.free != y.free or !std.mem.eql(u8, x.id, y.id) or x.via.len != y.via.len or !x.caps.eql(y.caps)) return false;
        for (x.via, y.via) |p, q| if (!std.mem.eql(u8, p, q)) return false;
    }
    return true;
}

/// Whether the way there goes through the farm `id`.
pub fn goesThrough(machine: Machine, id: []const u8) bool {
    return has(machine.via, id);
}

/// Whether it is the machine `id`, one without an id is none that is known.
pub fn is(machine: Machine, id: []const u8) bool {
    return id.len > 0 and std.mem.eql(u8, machine.id, id);
}

/// Whether `ids` has `id`.
pub fn has(ids: []const []const u8, id: []const u8) bool {
    if (id.len == 0) return false;
    for (ids) |known| if (std.mem.eql(u8, known, id)) return true;
    return false;
}

fn dupeIds(arena: Allocator, ids: []const []const u8) Allocator.Error![]const []const u8 {
    const copy = try arena.alloc([]const u8, ids.len);
    for (ids, copy) |from, *to| to.* = try arena.dupe(u8, from);
    return copy;
}

test "a copy says the same, and nobody is or goes through a machine without an id" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const list = [_]Machine{ .{ .id = "w", .via = &.{ "f", "g" }, .free = true, .caps = .{ .ffmpeg = "8.0", .encoders = &.{"aac"} } }, .{ .id = "" } };
    const copy = try cloneAll(&list, arena.allocator());
    try std.testing.expect(eqlAll(&list, copy));
    try std.testing.expect(!eqlAll(&list, copy[0..1]));
    var other = list;
    other[0].via = &.{"f"};
    try std.testing.expect(!eqlAll(&other, copy));
    try std.testing.expect(list[0].is("w") and list[0].goesThrough("g") and !list[0].goesThrough("w"));
    try std.testing.expect(!list[1].is("") and !list[1].goesThrough(""));
}
