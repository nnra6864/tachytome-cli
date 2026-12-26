//! A terminal with one line kept below everything else that is written. Overwrites that line with spaces, which
//! needs no escape sequences.

const std = @import("std");

const Screen = @This();
const Io = std.Io;

/// More than any terminal is wide.
const bottom_max_bytes = 512;

writer: *Io.Writer,
bottom_buffer: [bottom_max_bytes]u8 = undefined,
bottom_length: usize = 0,

/// Adds `lines`, whole ones, and shows `bottom` under them. Does nothing when nothing changed.
pub fn show(screen: *Screen, lines: []const u8, bottom: []const u8) !void {
    const old = screen.bottom_buffer[0..screen.bottom_length];
    if (lines.len == 0 and std.mem.eql(u8, old, bottom)) return;
    if (old.len > 0) {
        try screen.writer.writeByte('\r');
        try screen.writer.splatByteAll(' ', old.len);
        try screen.writer.writeByte('\r');
    }
    try screen.writer.writeAll(lines);
    try screen.writer.writeAll(bottom);
    try screen.writer.flush();
    screen.bottom_length = @min(bottom.len, bottom_max_bytes);
    @memmove(screen.bottom_buffer[0..screen.bottom_length], bottom[0..screen.bottom_length]);
}

/// Shows the bottom line again after something else wrote to the terminal.
pub fn redraw(screen: *Screen) !void {
    try screen.writer.writeAll(screen.bottom_buffer[0..screen.bottom_length]);
    try screen.writer.flush();
}

test "the bottom line stays under the log and is only written when something changed" {
    var written: Io.Writer.Allocating = .init(std.testing.allocator);
    defer written.deinit();
    var screen: Screen = .{ .writer = &written.writer };
    var bottom = "keys".*;
    try screen.show("a\n", &bottom);
    try screen.show("", &bottom);
    try screen.show("b\n", &bottom);
    // It keeps its own copy.
    bottom = "KEYS".*;
    try screen.show("", &bottom);
    try screen.show("", "");
    try std.testing.expectEqualStrings("a\nkeys\r    \rb\nkeys\r    \rKEYS\r    \r", written.written());
}
