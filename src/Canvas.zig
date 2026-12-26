//! The whole terminal as a list of lines. Only lines that changed are written, and what was in the terminal before
//! is back once it's closed.

const std = @import("std");
const Terminal = @import("Terminal.zig");

const Canvas = @This();
const Allocator = std.mem.Allocator;
const Io = std.Io;

// The other screen, no cursor, and long lines are cut off.
const open_sequence = "\x1b[?1049h\x1b[?25l\x1b[?7l";
const close_sequence = "\x1b[?7h\x1b[?25h\x1b[?1049l";
const clear_sequence = "\x1b[0m\x1b[2J";

gpa: Allocator,
writer: *Io.Writer,
/// Hashes of the lines it shows, null when it has to write all of them.
shown: ?[]u64 = null,
size: Terminal.Size = .{ .rows = 0, .columns = 0 },

pub fn open(gpa: Allocator, writer: *Io.Writer) !Canvas {
    try writer.writeAll(open_sequence);
    try writer.flush();
    return .{ .gpa = gpa, .writer = writer };
}

/// Gives the terminal back. One that is gone needs nothing.
pub fn close(canvas: *Canvas) void {
    canvas.forget();
    canvas.writer.writeAll(close_sequence) catch return;
    canvas.writer.flush() catch return;
}

/// Something else wrote to the terminal, the next `show` writes everything.
pub fn redraw(canvas: *Canvas) !void {
    canvas.forget();
    try canvas.writer.writeAll(open_sequence);
}

/// Shows `lines` from the top, not more than `size` has rows.
pub fn show(canvas: *Canvas, size: Terminal.Size, lines: []const []const u8) !void {
    if (!std.meta.eql(size, canvas.size)) canvas.forget();
    canvas.size = size;
    const is_new = canvas.shown == null;
    if (is_new) {
        canvas.shown = try canvas.gpa.alloc(u64, size.rows);
        @memset(canvas.shown.?, hashOf(""));
        try canvas.writer.writeAll(clear_sequence);
    }
    for (canvas.shown.?, 0..) |*known, row| {
        const line = if (row < lines.len) lines[row] else "";
        const hash = hashOf(line);
        if (known.* == hash) continue;
        known.* = hash;
        try canvas.writer.print("\x1b[{d};1H\x1b[2K{s}", .{ row + 1, line });
    }
    try canvas.writer.flush();
}

fn forget(canvas: *Canvas) void {
    if (canvas.shown) |known| canvas.gpa.free(known);
    canvas.shown = null;
}

fn hashOf(line: []const u8) u64 {
    return std.hash.Wyhash.hash(0, line);
}

test "only lines that changed are written, all of them after a new size" {
    var written: Io.Writer.Allocating = .init(std.testing.allocator);
    defer written.deinit();
    var canvas: Canvas = try .open(std.testing.allocator, &written.writer);
    const size: Terminal.Size = .{ .rows = 3, .columns = 9 };
    written.clearRetainingCapacity();
    try canvas.show(size, &.{ "a", "", "c" });
    try std.testing.expectEqualStrings(clear_sequence ++ "\x1b[1;1H\x1b[2Ka\x1b[3;1H\x1b[2Kc", written.written());
    written.clearRetainingCapacity();
    try canvas.show(size, &.{ "a", "", "c" });
    try std.testing.expectEqualStrings("", written.written());
    try canvas.show(size, &.{ "a", "b" });
    try std.testing.expectEqualStrings("\x1b[2;1H\x1b[2Kb\x1b[3;1H\x1b[2K", written.written());
    written.clearRetainingCapacity();
    try canvas.show(.{ .rows = 1, .columns = 9 }, &.{ "a", "b" });
    try std.testing.expectEqualStrings(clear_sequence ++ "\x1b[1;1H\x1b[2Ka", written.written());
    written.clearRetainingCapacity();
    canvas.close();
    try std.testing.expectEqualStrings(close_sequence, written.written());
}
