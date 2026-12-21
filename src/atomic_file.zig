//! Writes whole files for the other side so a reader never sees half of one.

const std = @import("std");

const Io = std.Io;

const writer_buffer_size = 4096;

/// Writes `data` to `name` in `dir` through a temp file and a rename, replacing what is there.
/// The temp name is hex without an extension, so readers that filter by extension skip it.
pub fn write(io: Io, dir: Io.Dir, name: []const u8, data: []const u8) !void {
    return writeWithPermissions(io, dir, name, data, .default_file);
}

/// Same as `write`, the new file gets `permissions` (a mode on POSIX), the replaced one is gone.
pub fn writeWithPermissions(io: Io, dir: Io.Dir, name: []const u8, data: []const u8, permissions: Io.File.Permissions) !void {
    var atomic = try dir.createFileAtomic(io, name, .{ .replace = true, .permissions = permissions });
    defer atomic.deinit(io);
    var writer_buf: [writer_buffer_size]u8 = undefined;
    var file_writer = atomic.file.writer(io, &writer_buf);
    file_writer.interface.writeAll(data) catch return file_writer.err orelse error.WriteFailed;
    file_writer.interface.flush() catch return file_writer.err orelse error.WriteFailed;
    try atomic.replace(io);
}

test "write replaces a file and leaves no temp file" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const io = std.testing.io;
    try write(io, tmp.dir, "a.json", "one");
    try write(io, tmp.dir, "a.json", "two");
    var buf: [16]u8 = undefined;
    try std.testing.expectEqualStrings("two", try tmp.dir.readFile(io, "a.json", &buf));
    var it = tmp.dir.iterate();
    var count: usize = 0;
    while (try it.next(io)) |_| count += 1;
    try std.testing.expectEqual(@as(usize, 1), count);
}
