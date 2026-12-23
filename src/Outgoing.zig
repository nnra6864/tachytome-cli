//! A file on its way to the peer: chunk by chunk, a few unconfirmed at a time, then its hash. Resuming reads
//! the start again only to hash it. The file is opened for each chunk, so nothing holds it while the peer is slow.

const std = @import("std");
const constants = @import("constants.zig");
const log = @import("log.zig");
const Session = @import("Session.zig");
const wire = @import("wire.zig");

const Outgoing = @This();
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Blake3 = std.crypto.hash.Blake3;

gpa: Allocator,
path: []u8,
id_buffer: [constants.job_id_max_bytes]u8,
id_length: usize,
size: u64,
/// The peer has this much already.
start: u64,
offset: u64 = 0,
confirmed: u64,
hasher: Blake3 = .init(.{}),
ended: bool = false,

/// What to do next.
const Step = union(enum) {
    chunk: struct { offset: u64, data: []const u8 },
    /// Part of the start was hashed.
    hashed,
    end: [Blake3.digest_length]u8,
    /// Nothing until the peer confirms more.
    wait,
};

/// Sends the first `size` bytes of `path`, the peer already has `start` of them.
pub fn init(gpa: Allocator, id: []const u8, path: []const u8, size: u64, start: u64) !Outgoing {
    if (start > size) return error.BadOffset;
    var out: Outgoing = .{
        .gpa = gpa,
        .path = try gpa.dupe(u8, path),
        .id_buffer = undefined,
        .id_length = id.len,
        .size = size,
        .start = start,
        .confirmed = start,
    };
    @memcpy(out.id_buffer[0..id.len], id);
    return out;
}

/// Frees the path.
pub fn deinit(out: *Outgoing) void {
    out.gpa.free(out.path);
    out.* = undefined;
}

/// The job this file belongs to.
pub fn jobId(out: *const Outgoing) []const u8 {
    return out.id_buffer[0..out.id_length];
}

/// The peer has `bytes` now. More than was sent is ignored.
pub fn confirm(out: *Outgoing, bytes: u64) void {
    if (bytes <= out.offset) out.confirmed = @max(out.confirmed, bytes);
}

/// Sends `owner.outgoingFile() ?*Outgoing` until it has to wait, ended or is null, and calls
/// `owner.readFailed() void` when the file can't be read. Both run under `mutex`, which is not held while
/// sending, so the file may be another one, or none, after every chunk. An `ended` one must not be returned again.
pub fn pump(owner: anytype, mutex: *Io.Mutex, session: *Session) !void {
    const io = session.io;
    const buffer = try session.chunkBuffer();
    while (true) {
        var id_buffer: [constants.job_id_max_bytes]u8 = undefined;
        var job_id: []const u8 = undefined;
        const step = step: {
            try mutex.lock(io);
            defer mutex.unlock(io);
            const out = owner.outgoingFile() orelse return;
            @memcpy(id_buffer[0..out.id_length], out.jobId());
            job_id = id_buffer[0..out.id_length];
            break :step out.next(io, buffer) catch |e| {
                if (e == error.Canceled) return error.Canceled;
                log.warn("job {s}: cannot read {s}: {t}", .{ job_id, out.path, e });
                return owner.readFailed();
            };
        };
        switch (step) {
            .chunk => |chunk| try session.sendChunk(job_id, chunk.offset, chunk.data),
            .hashed => {},
            .end => |hash| try session.sendJob(.end, wire.End{ .id = job_id, .hash = &std.fmt.bytesToHex(hash, .lower) }),
            .wait => return,
        }
    }
}

fn next(out: *Outgoing, io: Io, buffer: []u8) !Step {
    if (out.offset == out.size) {
        if (out.ended) return .wait;
        out.ended = true;
        var hash: [Blake3.digest_length]u8 = undefined;
        out.hasher.final(&hash);
        return .{ .end = hash };
    }
    const known = out.offset < out.start;
    if (!known and out.offset - out.confirmed >= constants.transfer_window_bytes) return .wait;
    const limit = if (known) out.start else out.size;
    const wanted: usize = @intCast(@min(buffer.len, limit - out.offset));
    const file = try Io.Dir.cwd().openFile(io, out.path, .{});
    defer file.close(io);
    if (try file.readPositionalAll(io, buffer[0..wanted], out.offset) != wanted) return error.FileShrunk;
    out.hasher.update(buffer[0..wanted]);
    const offset = out.offset;
    out.offset += wanted;
    return if (known) .hashed else .{ .chunk = .{ .offset = offset, .data = buffer[0..wanted] } };
}

const Incoming = @import("Incoming.zig");

const TestFiles = struct {
    tmp: std.testing.TmpDir,
    dir: [:0]u8,
    from: []u8,
    to: []u8,
    data: []u8,

    fn init(size: usize) !TestFiles {
        const gpa = std.testing.allocator;
        const io = std.testing.io;
        const tmp = std.testing.tmpDir(.{});
        const dir = try tmp.dir.realPathFileAlloc(io, ".", gpa);
        const data = try gpa.alloc(u8, size);
        io.random(data);
        try tmp.dir.writeFile(io, .{ .sub_path = "from", .data = data });
        return .{
            .tmp = tmp,
            .dir = dir,
            .from = try Io.Dir.path.join(gpa, &.{ dir, "from" }),
            .to = try Io.Dir.path.join(gpa, &.{ dir, "to" }),
            .data = data,
        };
    }

    fn deinit(f: *TestFiles) void {
        const gpa = std.testing.allocator;
        gpa.free(f.from);
        gpa.free(f.to);
        gpa.free(f.data);
        gpa.free(f.dir);
        f.tmp.cleanup();
    }

    fn expectArrived(f: *TestFiles) !void {
        const gpa = std.testing.allocator;
        const arrived = try f.tmp.dir.readFileAlloc(std.testing.io, "to", gpa, .unlimited);
        defer gpa.free(arrived);
        try std.testing.expectEqualSlices(u8, f.data, arrived);
    }
};

/// Moves chunks until `out` ended, or until `stop_at` bytes arrived. Returns whether it ended.
fn move(out: *Outgoing, in: *Incoming, buffer: []u8, stop_at: u64) !bool {
    const io = std.testing.io;
    while (in.received < stop_at) {
        switch (try out.next(io, buffer)) {
            .chunk => |chunk| {
                try in.write(io, chunk.offset, chunk.data);
                out.confirm(in.received);
            },
            .hashed => {},
            .wait => return error.Stuck,
            .end => |hash| {
                try in.finish(io, &std.fmt.bytesToHex(hash, .lower));
                return true;
            },
        }
    }
    return false;
}

test "a file arrives whole, also after the sender started over in the middle" {
    const gpa = std.testing.allocator;
    var files = try TestFiles.init(10_000);
    defer files.deinit();
    var in = try Incoming.init(gpa, files.to, files.data.len);
    defer in.deinit();
    var buffer: [700]u8 = undefined;
    {
        var out = try init(gpa, "a", files.from, files.data.len, 0);
        defer out.deinit();
        try std.testing.expect(!try move(&out, &in, &buffer, 3000));
    }
    var out = try init(gpa, "a", files.from, files.data.len, in.received);
    defer out.deinit();
    try std.testing.expect(try move(&out, &in, &buffer, std.math.maxInt(u64)));
    try files.expectArrived();
}

test "an empty file arrives" {
    const gpa = std.testing.allocator;
    var files = try TestFiles.init(0);
    defer files.deinit();
    var in = try Incoming.init(gpa, files.to, 0);
    defer in.deinit();
    var out = try init(gpa, "a", files.from, 0, 0);
    defer out.deinit();
    var buffer: [16]u8 = undefined;
    try std.testing.expect(try move(&out, &in, &buffer, 1));
    try files.expectArrived();
}

test "the sender waits for confirmations, and a file that shrank is an error" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const window: usize = constants.transfer_window_bytes;
    var files = try TestFiles.init(window + 10);
    defer files.deinit();
    const buffer = try gpa.alloc(u8, constants.chunk_max_bytes);
    defer gpa.free(buffer);
    var out = try init(gpa, "a", files.from, files.data.len, 0);
    defer out.deinit();
    for (0..window / buffer.len) |_| try std.testing.expect(try out.next(io, buffer) == .chunk);
    try std.testing.expect(try out.next(io, buffer) == .wait);
    out.confirm(files.data.len);
    try std.testing.expect(try out.next(io, buffer) == .wait);
    out.confirm(buffer.len);
    try files.tmp.dir.writeFile(io, .{ .sub_path = "from", .data = "x" });
    try std.testing.expectError(error.FileShrunk, out.next(io, buffer));
}
