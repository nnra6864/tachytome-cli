//! `stats.json` in the state dir, the totals Tachytome shows. Its `src/stats.lua` writes the same file.
//! `kept` has what was cut from each source that is still there, trashing one adds that to `trashed`.

const std = @import("std");
const atomic_file = @import("atomic_file.zig");
const constants = @import("constants.zig");
const fields = @import("fields.zig");
const file_key = @import("file_key.zig");
const Finish = @import("Finish.zig");
const log = @import("log.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;
const ObjectMap = std.json.ObjectMap;
const Value = std.json.Value;

/// Integers up to here are exact in a double, which is what Lua reads.
const exact_max = 1 << 53;

const empty_file =
    \\{"version":2,"renders":{"files":{},"urls":{}},"trashed":{"after_render":{},"trash_now":{}},"kept":{}}
;

/// A finished render.
pub const Render = struct {
    sources: []const Finish.Source,
    output_size: u64,
    output_duration_s: f64,
    render_s: f64,
};

/// The numbers every total has, named as in the file.
const Totals = struct {
    input_size: f64 = 0,
    input_duration: f64 = 0,
    output_size: f64 = 0,
    output_duration: f64 = 0,
    render_time: f64 = 0,

    fn addTo(totals: Totals, arena: Allocator, obj: *ObjectMap) Allocator.Error!void {
        inline for (@typeInfo(Totals).@"struct".field_names) |name| {
            const old = if (obj.get(name)) |value| fields.asNumber(value) orelse 0 else 0;
            try obj.put(arena, name, toValue(old + @field(totals, name)));
        }
    }

    fn of(obj: ObjectMap) Totals {
        var totals: Totals = .{};
        inline for (@typeInfo(Totals).@"struct".field_names) |name| {
            if (obj.get(name)) |value| @field(totals, name) = fields.asNumber(value) orelse 0;
        }
        return totals;
    }
};

/// Counts `render`, and the source `trashed_output` as trashed when its output took that one's place.
/// A file that can't be read or written is logged and nothing is counted.
pub fn countRender(gpa: Allocator, io: Io, dir: Io.Dir, render: Render, trashed_output: ?[]const u8) void {
    update(gpa, io, dir, .{ .render = render, .trashed = trashed_output }) catch |e| log.warn("the render isn't in {s}: {t}", .{ constants.stats_name, e });
}

/// Counts the source `path` as trashed.
pub fn countTrashed(gpa: Allocator, io: Io, dir: Io.Dir, path: []const u8) void {
    update(gpa, io, dir, .{ .trashed = path }) catch |e| log.warn("the trashed source isn't in {s}: {t}", .{ constants.stats_name, e });
}

const Change = struct { render: ?Render = null, trashed: ?[]const u8 = null };

fn update(gpa: Allocator, io: Io, dir: Io.Dir, change: Change) !void {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const text = dir.readFileAlloc(io, constants.stats_name, arena, .limited(constants.stats_max_bytes)) catch |e| switch (e) {
        error.FileNotFound => empty_file,
        else => return e,
    };
    var root = try std.json.parseFromSliceLeaky(Value, arena, text, fields.parse_options);
    const parts = try Parts.of(&root);
    if (change.render) |render| {
        pruneKept(io, parts.kept);
        try addRender(arena, parts, render);
    }
    if (change.trashed) |path| try moveToTrashed(arena, parts, path);
    try atomic_file.write(io, dir, constants.stats_name, try std.json.Stringify.valueAlloc(arena, root, .{}));
}

/// Where the numbers are. Tachytome turns older forms into this one before it sends a job.
const Parts = struct {
    files: *ObjectMap,
    urls: *ObjectMap,
    trashed: *ObjectMap,
    kept: *ObjectMap,

    fn of(root: *Value) error{UnknownForm}!Parts {
        const top = try object(root);
        const version = top.get("version") orelse return error.UnknownForm;
        if (fields.asInt(u32, version) != constants.stats_version) return error.UnknownForm;
        const renders = try inside(top, "renders");
        return .{
            .files = try inside(renders, "files"),
            .urls = try inside(renders, "urls"),
            .trashed = try inside(try inside(top, "trashed"), "after_render"),
            .kept = try inside(top, "kept"),
        };
    }

    fn inside(obj: *ObjectMap, name: []const u8) error{UnknownForm}!*ObjectMap {
        return object(obj.getPtr(name) orelse return error.UnknownForm);
    }

    fn object(value: *Value) error{UnknownForm}!*ObjectMap {
        // mpv writes an empty table as an array.
        if (value.* == .array and value.array.items.len == 0) value.* = .{ .object = .empty };
        return if (value.* == .object) &value.object else error.UnknownForm;
    }
};

fn pruneKept(io: Io, kept: *ObjectMap) void {
    var i = kept.count();
    while (i > 0) {
        i -= 1;
        const path = kept.keys()[i];
        if (Io.Dir.cwd().statFile(io, path, .{})) |_| continue else |_| {}
        _ = kept.orderedRemove(path);
    }
}

fn addRender(arena: Allocator, parts: Parts, render: Render) Allocator.Error!void {
    var all: Totals = .{
        .output_size = @floatFromInt(render.output_size),
        .output_duration = render.output_duration_s,
        .render_time = render.render_s,
    };
    for (render.sources) |source| {
        all.input_size += @floatFromInt(source.size);
        all.input_duration += source.duration_s;
    }
    const is_url = render.sources.len > 0 and file_key.isUrl(render.sources[0].path);
    try all.addTo(arena, if (is_url) parts.urls else parts.files);
    if (is_url) return;
    for (render.sources) |source| {
        const size: f64 = @floatFromInt(source.size);
        const part = if (all.input_size > 0) size / all.input_size else 1 / @as(f64, @floatFromInt(render.sources.len));
        const share: Totals = .{ .output_size = @round(all.output_size * part), .output_duration = all.output_duration * part, .render_time = all.render_time * part };
        if (try findKept(arena, parts.kept, source.path)) |path| {
            const entry = try entryOf(arena, parts.kept, path);
            try share.addTo(arena, entry);
        } else {
            var first = share;
            first.input_size = size;
            first.input_duration = source.duration_s;
            try first.addTo(arena, try entryOf(arena, parts.kept, source.path));
        }
    }
}

fn moveToTrashed(arena: Allocator, parts: Parts, path: []const u8) Allocator.Error!void {
    const name = try findKept(arena, parts.kept, path) orelse return;
    const entry = try entryOf(arena, parts.kept, name);
    try Totals.of(entry.*).addTo(arena, parts.trashed);
    _ = parts.kept.orderedRemove(name);
}

fn findKept(arena: Allocator, kept: *const ObjectMap, path: []const u8) Allocator.Error!?[]const u8 {
    if (kept.getKey(path)) |name| return name;
    const key = try file_key.of(arena, path);
    for (kept.keys()) |name| if (std.mem.eql(u8, try file_key.of(arena, name), key)) return name;
    return null;
}

fn entryOf(arena: Allocator, kept: *ObjectMap, name: []const u8) Allocator.Error!*ObjectMap {
    const entry = try kept.getOrPut(arena, name);
    if (!entry.found_existing or entry.value_ptr.* != .object) entry.value_ptr.* = .{ .object = .empty };
    return &entry.value_ptr.object;
}

fn toValue(number: f64) Value {
    if (@round(number) == number and @abs(number) < exact_max) return .{ .integer = @round(number) };
    return .{ .float = number };
}

fn expectNumbers(io: Io, dir: Io.Dir, where: []const []const u8, expected: Totals) !void {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const text = try dir.readFileAlloc(io, constants.stats_name, arena.allocator(), .limited(1 << 20));
    var value = try std.json.parseFromSliceLeaky(Value, arena.allocator(), text, fields.parse_options);
    for (where) |name| value = value.object.get(name) orelse return error.NotThere;
    try std.testing.expectEqual(expected, Totals.of(value.object));
}

test "renders are counted for files and URLs, a trashed source moves what it gave to trashed" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "a.mkv", .data = "x" });
    const a = try tmp.dir.realPathFileAlloc(io, "a.mkv", gpa);
    defer gpa.free(a);
    const source: Finish.Source = .{ .path = a, .size = 1000, .duration_s = 10, .mtime_s = null };
    const render: Render = .{ .sources = &.{source}, .output_size = 100, .output_duration_s = 2.5, .render_s = 4 };
    countRender(gpa, io, tmp.dir, render, null);
    countRender(gpa, io, tmp.dir, render, null);
    try expectNumbers(io, tmp.dir, &.{ "renders", "files" }, .{ .input_size = 2000, .input_duration = 20, .output_size = 200, .output_duration = 5, .render_time = 8 });
    // Both renders, but the source only once.
    const kept: Totals = .{ .input_size = 1000, .input_duration = 10, .output_size = 200, .output_duration = 5, .render_time = 8 };
    try expectNumbers(io, tmp.dir, &.{ "kept", a }, kept);

    var url = render;
    url.sources = &.{.{ .path = "https://x/v", .size = 7, .duration_s = 1, .mtime_s = null }};
    countRender(gpa, io, tmp.dir, url, null);
    try expectNumbers(io, tmp.dir, &.{ "renders", "urls" }, .{ .input_size = 7, .input_duration = 1, .output_size = 100, .output_duration = 2.5, .render_time = 4 });
    try std.testing.expectError(error.NotThere, expectNumbers(io, tmp.dir, &.{ "kept", "https://x/v" }, .{}));

    countTrashed(gpa, io, tmp.dir, a);
    countTrashed(gpa, io, tmp.dir, a);
    try expectNumbers(io, tmp.dir, &.{ "trashed", "after_render" }, kept);
    try std.testing.expectError(error.NotThere, expectNumbers(io, tmp.dir, &.{ "kept", a }, .{}));
}

test "the sources of a join share its output by size, and a source that is gone is forgotten" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "a", .data = "x" });
    const a = try tmp.dir.realPathFileAlloc(io, "a", gpa);
    defer gpa.free(a);
    // As mpv writes them, with an empty table and numbers Lua made.
    try tmp.dir.writeFile(io, .{ .sub_path = constants.stats_name, .data =
        \\{"version":2,"legacy":{"n":1.50},"renders":{"files":{"input_size":5.000000},"urls":[]},"trashed":{"after_render":{},"trash_now":{}},"kept":{"/nowhere/old":{"input_size":5}}}
    });
    const render: Render = .{ .sources = &.{
        .{ .path = a, .size = 300, .duration_s = 3, .mtime_s = 1 },
        .{ .path = "/nowhere/b", .size = 100, .duration_s = 1, .mtime_s = 1 },
    }, .output_size = 40, .output_duration_s = 4, .render_s = 8 };
    countRender(gpa, io, tmp.dir, render, null);
    try expectNumbers(io, tmp.dir, &.{ "renders", "files" }, .{ .input_size = 405, .input_duration = 4, .output_size = 40, .output_duration = 4, .render_time = 8 });
    try expectNumbers(io, tmp.dir, &.{ "kept", a }, .{ .input_size = 300, .input_duration = 3, .output_size = 30, .output_duration = 3, .render_time = 6 });
    try expectNumbers(io, tmp.dir, &.{ "kept", "/nowhere/b" }, .{ .input_size = 100, .input_duration = 1, .output_size = 10, .output_duration = 1, .render_time = 2 });
    try std.testing.expectError(error.NotThere, expectNumbers(io, tmp.dir, &.{ "kept", "/nowhere/old" }, .{}));
    var buf: [2048]u8 = undefined;
    try std.testing.expect(std.mem.find(u8, try tmp.dir.readFile(io, constants.stats_name, &buf), "\"legacy\":{\"n\":1.50}") != null);
}

test "a file in an older or broken form is left alone" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const render: Render = .{ .sources = &.{}, .output_size = 1, .output_duration_s = 1, .render_s = 1 };
    for ([_][]const u8{ "{\"source_space\":5}", "{\"version\":2,\"renders\":{\"local\":{},\"remote\":{}},\"trashed\":{\"after_render\":{}},\"kept\":{}}", "{\"version\":" }) |text| {
        try tmp.dir.writeFile(io, .{ .sub_path = constants.stats_name, .data = text });
        countRender(gpa, io, tmp.dir, render, null);
        var buf: [256]u8 = undefined;
        try std.testing.expectEqualStrings(text, try tmp.dir.readFile(io, constants.stats_name, &buf));
    }
}
