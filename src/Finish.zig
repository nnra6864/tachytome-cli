//! What Tachytome wants done with a render once its output is there, the `finish` of a job. The daemon does all of
//! it, see "Finishing" in doc/DESIGN.md.

const std = @import("std");
const fields = @import("fields.zig");
const file_key = @import("file_key.zig");

const Finish = @This();
const Allocator = std.mem.Allocator;
const ObjectMap = std.json.ObjectMap;
const Value = std.json.Value;

/// One file or address the render was cut from, several for a join.
pub const Source = struct {
    path: []const u8,
    size: u64,
    duration_s: f64,
    /// When it was last changed, a file changed since isn't trashed. Null trashes it either way.
    mtime_s: ?i64,
};

/// Where the output goes, absolute.
output: []const u8,
/// What moves files to the trash, see `trashing.zig`. Null trashes nothing, an old output is then replaced.
trash: ?[]const u8,
trash_sources: bool,
sources: []const Source,
/// How long the output is.
duration_s: f64,

/// Reads the text a job keeps. Everything points into `arena`.
pub fn parse(arena: Allocator, text: []const u8, diag: *fields.Diagnostic) fields.Error!Finish {
    const value = std.json.parseFromSliceLeaky(Value, arena, text, fields.parse_options) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return fields.fail(diag, "finish", error.WrongType),
    };
    if (value != .object) return fields.fail(diag, "finish", error.WrongType);
    return fromObject(arena, value.object, diag);
}

fn fromObject(arena: Allocator, obj: ObjectMap, diag: *fields.Diagnostic) fields.Error!Finish {
    const output = try fields.string(obj, "output", diag);
    if (!file_key.isAbsolute(output)) return fields.fail(diag, "output", error.WrongType);
    const items = try fields.array(obj, "sources", diag);
    const sources = try arena.alloc(Source, items.len);
    for (items, sources) |item, *source| {
        if (item != .object) return fields.fail(diag, "sources", error.WrongType);
        source.* = .{
            .path = try fields.string(item.object, "path", diag),
            .size = try fields.optionalInt(u64, item.object, "size", diag) orelse 0,
            .duration_s = try fields.optionalNumber(item.object, "duration", diag) orelse 0,
            .mtime_s = try fields.optionalInt(i64, item.object, "mtime", diag),
        };
    }
    return .{
        .output = output,
        .trash = try fields.optionalString(obj, "trash", diag),
        .trash_sources = try fields.optionalBoolean(obj, "trash_sources", diag) orelse false,
        .sources = sources,
        .duration_s = try fields.optionalNumber(obj, "duration", diag) orelse 0,
    };
}

/// Whether the file with `key` is one of the sources.
pub fn reads(finish: Finish, arena: Allocator, key: []const u8) Allocator.Error!bool {
    for (finish.sources) |source| {
        if (std.mem.eql(u8, try file_key.of(arena, source.path), key)) return true;
    }
    return false;
}

test "a finish names its output and sources, the rest has defaults" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var diag: fields.Diagnostic = .{};
    const full = try parse(a,
        \\{"output":"/o/b.mkv","trash":"gio trash","trash_sources":true,"duration":2.5,
        \\"sources":[{"path":"/v/x/../a.mkv","size":12,"duration":10.25,"mtime":1700}]}
    , &diag);
    try std.testing.expectEqualStrings("gio trash", full.trash.?);
    try std.testing.expect(full.trash_sources and try full.reads(a, "/v/a.mkv") and !try full.reads(a, "/o/b.mkv"));
    try std.testing.expectEqual(Source{ .path = full.sources[0].path, .size = 12, .duration_s = 10.25, .mtime_s = 1700 }, full.sources[0]);
    const bare = try parse(a, "{\"output\":\"/o/b.mkv\",\"sources\":[{\"path\":\"https://x/v\"}]}", &diag);
    try std.testing.expect(bare.trash == null and !bare.trash_sources and bare.sources[0].mtime_s == null);
}

test "a finish without a whole output path or with odd sources is refused" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const cases = [_]struct { text: []const u8, field: []const u8 }{
        .{ .text = "{\"sources\":[]}", .field = "output" },
        .{ .text = "{\"output\":\"b.mkv\",\"sources\":[]}", .field = "output" },
        .{ .text = "{\"output\":\"/b.mkv\"}", .field = "sources" },
        .{ .text = "{\"output\":\"/b.mkv\",\"sources\":[1]}", .field = "sources" },
        .{ .text = "{\"output\":\"/b.mkv\",\"sources\":[{\"path\":\"p\",\"duration\":\"x\"}]}", .field = "duration" },
        .{ .text = "[]", .field = "finish" },
    };
    for (cases) |case| {
        var diag: fields.Diagnostic = .{};
        if (parse(arena.allocator(), case.text, &diag)) |_| return error.TestUnexpectedResult else |_| {}
        try std.testing.expectEqualStrings(case.field, diag.field);
    }
}
