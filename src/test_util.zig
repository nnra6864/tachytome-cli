//! Helpers shared by tests.

const std = @import("std");
const fields = @import("fields.zig");
const Job = @import("Job.zig");

/// Builds an owned job from the JSON text of a submit request's job fields.
pub fn job(gpa: std.mem.Allocator, text: []const u8) !Job {
    var parsed = try std.json.parseFromSlice(std.json.Value, gpa, text, fields.parse_options);
    defer parsed.deinit();
    var diag: fields.Diagnostic = .{};
    const parsed_job = try Job.fromObject(parsed.arena.allocator(), parsed.value.object, &diag);
    return parsed_job.clone(gpa);
}

/// JSON text of a minimal job with the given id.
pub fn jobText(buf: []u8, id: []const u8) []const u8 {
    return std.fmt.bufPrint(buf, "{{\"id\":\"{s}\",\"owner\":1,\"args\":[\"ffmpeg\"],\"input\":{{\"path\":\"/v/{s}.mkv\"}},\"temp\":\"/t/{s}.tmp\"}}", .{ id, id, id }) catch unreachable;
}
