//! Requests from Tachytome, one JSON file each in `daemon/in/`.

const std = @import("std");
const constants = @import("constants.zig");
const Devices = @import("Devices.zig");
const fields = @import("fields.zig");
const Job = @import("Job.zig");
const wire = @import("wire.zig");

const Allocator = std.mem.Allocator;
const ObjectMap = std.json.ObjectMap;
const Value = std.json.Value;

/// Every request type, named as in the file.
pub const Type = enum {
    hello,
    submit,
    make,
    replace,
    settings,
    keep,
    cancel,
    move,
    hold,
    unhold,
    pause,
    @"resume",
    queue_pause,
    queue_resume,
    machine_pause,
    machine_resume,
    retry,
    claim,
    ack,
    cut_claim,
    cut,
    devices,
    pair,
    pair_code,
    pair_keep,
    pair_drop,
    ask,
    ask_answer,
    unpair,
    rename,
    remote,
    farm,
    list,
    options,
    stay,
    stop,
};

/// A job to queue and where. Index 0 is the front, `at` is the end when missing.
pub const Submit = struct {
    job: Job,
    at: ?usize,
};

/// A job for the daemon to make.
pub const Make = struct {
    id: []const u8,
    file: []const u8,
    at: ?usize,
    /// The whole request as JSON text, Tachytome's Lua reads the rest.
    text: []const u8,
    /// What may be saved of it: no URL headers, `had_headers` in their place.
    saved: []const u8,
    /// It was read back from `saved` and misses its headers.
    lost_headers: bool,
};

/// Moves a job to an index, 0 is the front.
pub const Move = struct {
    id: []const u8,
    at: usize,
};

/// New `settings` for a job, as JSON text, and its new output and `finish` if they changed.
pub const Settings = struct {
    id: []const u8,
    text: []const u8,
    writes: ?[]const u8,
    finish: ?[]const u8 = null,
};

/// The client makes the cut of a job at `path`.
pub const CutClaim = struct {
    id: []const u8,
    path: []const u8,
};

/// The cut at `path` is finished, or couldn't be made.
pub const Cut = struct {
    id: []const u8,
    path: []const u8,
    ok: bool,
    /// Why it couldn't be made, only for the log.
    reason: ?[]const u8 = null,
};

/// Pairing with the device at `address`.
pub const Pair = struct {
    address: []const u8,
    code: []const u8,
};

/// The user's answer to the pairing request `id`.
pub const AskAnswer = struct {
    id: []const u8,
    yes: bool,
};

/// A new name for a paired device or host, or one in the list. An empty `to` is the name it paired under.
pub const Rename = struct {
    name: []const u8,
    to: []const u8,
};

/// What a request asks, the payload is the fields beyond `type`, `version` and `client`.
pub const Body = union(Type) {
    hello: []const u8,
    submit: Submit,
    make: Make,
    replace: Job,
    settings: Settings,
    /// The path of a source that isn't trashed after all.
    keep: []const u8,
    cancel: []const u8,
    move: Move,
    hold: []const u8,
    unhold: []const u8,
    pause: []const u8,
    @"resume": []const u8,
    queue_pause,
    queue_resume,
    /// Whether the render that runs here may finish first.
    machine_pause: bool,
    machine_resume,
    retry: []const u8,
    claim: []const u8,
    ack: []const u8,
    cut_claim: CutClaim,
    cut: Cut,
    devices: Devices.Config,
    pair: Pair,
    pair_code,
    /// The name to store the key under.
    pair_keep: []const u8,
    pair_drop,
    /// The address of the device to pair with.
    ask: []const u8,
    ask_answer: AskAnswer,
    unpair: []const u8,
    rename: Rename,
    /// On or off.
    remote: bool,
    farm: bool,
    /// The device list in the state dir changed.
    list,
    /// `options.json` changed.
    options,
    stay,
    /// The pid of the daemon to stop.
    stop: u32,
};

/// Why a request file was refused. For `UnknownType` the diagnostic holds the type, otherwise the field.
pub const ParseError = fields.Error || error{ InvalidJson, UnsupportedVersion, UnknownType };

/// A parsed request. Every string in it lives until `deinit`.
pub const Request = struct {
    client: u32,
    body: Body,
    parsed: std.json.Parsed(Value),

    /// Frees the request and everything in its body.
    pub fn deinit(req: *Request) void {
        req.parsed.deinit();
        req.* = undefined;
    }
};

/// Parses the text of one request file.
pub fn parse(gpa: Allocator, bytes: []const u8, diag: *fields.Diagnostic) ParseError!Request {
    var parsed = std.json.parseFromSlice(Value, gpa, bytes, fields.parse_options) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidJson,
    };
    errdefer parsed.deinit();
    if (parsed.value != .object) return error.InvalidJson;
    const obj = parsed.value.object;
    if (try fields.int(u32, obj, "version", diag) != constants.request_version) {
        diag.field = "version";
        return error.UnsupportedVersion;
    }
    const type_text = try fields.string(obj, "type", diag);
    const kind = std.meta.stringToEnum(Type, type_text) orelse {
        diag.setCopy(type_text);
        return error.UnknownType;
    };
    const client = try fields.int(u32, obj, "client", diag);
    return .{ .client = client, .body = try parseBody(parsed.arena.allocator(), kind, obj, diag), .parsed = parsed };
}

fn parseBody(arena: Allocator, kind: Type, obj: ObjectMap, diag: *fields.Diagnostic) fields.Error!Body {
    return switch (kind) {
        .hello => .{ .hello = try fields.string(obj, "ffmpeg", diag) },
        .submit => .{ .submit = .{
            .job = try Job.fromObject(arena, obj, diag),
            .at = try fields.optionalInt(usize, obj, "at", diag),
        } },
        .make => .{ .make = try parseMake(arena, obj, diag) },
        .replace => .{ .replace = try Job.fromObject(arena, obj, diag) },
        .settings => .{ .settings = .{
            .id = try fields.string(obj, "id", diag),
            .text = try std.json.Stringify.valueAlloc(arena, try fields.required(obj, "settings", diag), .{}),
            .writes = try fields.optionalString(obj, "writes", diag),
            .finish = try Job.readFinish(arena, obj, diag),
        } },
        .keep => .{ .keep = try fields.string(obj, "path", diag) },
        .cancel => .{ .cancel = try fields.string(obj, "id", diag) },
        .move => .{ .move = .{
            .id = try fields.string(obj, "id", diag),
            .at = try fields.int(usize, obj, "at", diag),
        } },
        .hold => .{ .hold = try fields.string(obj, "id", diag) },
        .unhold => .{ .unhold = try fields.string(obj, "id", diag) },
        .pause => .{ .pause = try fields.string(obj, "id", diag) },
        .@"resume" => .{ .@"resume" = try fields.string(obj, "id", diag) },
        .queue_pause => .queue_pause,
        .queue_resume => .queue_resume,
        .machine_pause => .{ .machine_pause = try fields.boolean(obj, "when_done", diag) },
        .machine_resume => .machine_resume,
        .retry => .{ .retry = try fields.string(obj, "id", diag) },
        .claim => .{ .claim = try fields.string(obj, "id", diag) },
        .ack => .{ .ack = try fields.string(obj, "id", diag) },
        .cut_claim => .{ .cut_claim = .{
            .id = try fields.string(obj, "id", diag),
            .path = try fields.string(obj, "path", diag),
        } },
        .cut => .{ .cut = .{
            .id = try fields.string(obj, "id", diag),
            .path = try fields.string(obj, "path", diag),
            .ok = try fields.boolean(obj, "ok", diag),
            .reason = try fields.optionalString(obj, "reason", diag),
        } },
        .devices => .{ .devices = try parseDevices(arena, obj, diag) },
        .pair => .{ .pair = .{
            .address = try fields.string(obj, "address", diag),
            .code = try fields.string(obj, "code", diag),
        } },
        .pair_code => .pair_code,
        .pair_keep => .{ .pair_keep = try fields.string(obj, "to", diag) },
        .pair_drop => .pair_drop,
        .ask => .{ .ask = try fields.string(obj, "address", diag) },
        .ask_answer => .{ .ask_answer = .{
            .id = try fields.string(obj, "id", diag),
            .yes = try fields.boolean(obj, "yes", diag),
        } },
        .unpair => .{ .unpair = try fields.string(obj, "name", diag) },
        .rename => .{ .rename = .{
            .name = try fields.string(obj, "name", diag),
            .to = try fields.string(obj, "to", diag),
        } },
        .remote => .{ .remote = try fields.boolean(obj, "on", diag) },
        .list => .list,
        .options => .options,
        .farm => .{ .farm = try fields.boolean(obj, "on", diag) },
        .stay => .stay,
        .stop => .{ .stop = try fields.int(u32, obj, "pid", diag) },
    };
}

fn parseMake(arena: Allocator, obj: ObjectMap, diag: *fields.Diagnostic) fields.Error!Make {
    const text = try std.json.Stringify.valueAlloc(arena, Value{ .object = obj }, .{});
    var saved = text;
    if (fields.optional(obj, "headers")) |_| {
        var copy = try obj.clone(arena);
        _ = copy.orderedRemove("headers");
        try copy.put(arena, "had_headers", .{ .bool = true });
        saved = try std.json.Stringify.valueAlloc(arena, Value{ .object = copy }, .{});
    }
    return .{
        .id = try fileId(obj, diag),
        .file = try fields.string(obj, "file", diag),
        .at = try fields.optionalInt(usize, obj, "at", diag),
        .text = text,
        .saved = saved,
        .lost_headers = try fields.optionalBoolean(obj, "had_headers", diag) orelse false,
    };
}

/// An id that names files.
fn fileId(obj: ObjectMap, diag: *fields.Diagnostic) fields.Error![]const u8 {
    const id = try fields.string(obj, "id", diag);
    return if (wire.validId(id)) id else fields.fail(diag, "id", error.WrongType);
}

fn parseAddresses(arena: Allocator, obj: ObjectMap, diag: *fields.Diagnostic) fields.Error![]const []const u8 {
    const items = try fields.array(obj, "addresses", diag);
    const list = try arena.alloc([]const u8, items.len);
    for (items, list) |item, *slot| {
        if (item != .string) return fields.fail(diag, "addresses", error.WrongType);
        slot.* = item.string;
    }
    return list;
}

fn parseDevices(arena: Allocator, obj: ObjectMap, diag: *fields.Diagnostic) fields.Error!Devices.Config {
    const items = try fields.array(obj, "list", diag);
    const list = try arena.alloc(Devices.Entry, items.len);
    for (items, list) |item, *slot| {
        if (item != .object) return fields.fail(diag, "list", error.WrongType);
        slot.* = .{
            .name = try fields.string(item.object, "name", diag),
            .addresses = try parseAddresses(arena, item.object, diag),
            .on = try fields.boolean(item.object, "on", diag),
        };
    }
    const unreachable_text = try fields.string(obj, "unreachable", diag);
    return .{
        .list = list,
        .grace_s = try fields.int(u32, obj, "grace", diag),
        .on_unreachable = std.meta.stringToEnum(Devices.OnUnreachable, unreachable_text) orelse
            return fields.fail(diag, "unreachable", error.WrongType),
    };
}

fn expectParsed(text: []const u8) !Request {
    var diag: fields.Diagnostic = .{};
    return parse(std.testing.allocator, text, &diag);
}

fn expectFailure(expected: ParseError, field: []const u8, text: []const u8) !void {
    var diag: fields.Diagnostic = .{};
    try std.testing.expectError(expected, parse(std.testing.allocator, text, &diag));
    try std.testing.expectEqualStrings(field, diag.field);
}

const job_fields =
    \\"id":"j1","owner":7,"args":["ffmpeg","-i","{input}","{output}"],"input":{"path":"/v/a.mkv"},"temp":"/t/a","settings":{"k":[1,2]}
;

test "hello carries the ffmpeg program" {
    var req = try expectParsed("{\"type\":\"hello\",\"version\":1,\"client\":42,\"ffmpeg\":\"/usr/bin/ffmpeg\"}");
    defer req.deinit();
    try std.testing.expectEqual(@as(u32, 42), req.client);
    try std.testing.expectEqualStrings("/usr/bin/ffmpeg", req.body.hello);
}

test "submit carries a job and an optional index" {
    var req = try expectParsed("{\"type\":\"submit\",\"version\":1,\"client\":7,\"at\":2," ++ job_fields ++ "}");
    defer req.deinit();
    try std.testing.expectEqual(@as(?usize, 2), req.body.submit.at);
    try std.testing.expectEqualStrings("j1", req.body.submit.job.id);
    try std.testing.expectEqualStrings("{\"k\":[1,2]}", req.body.submit.job.settings.?);
    var end = try expectParsed("{\"type\":\"submit\",\"version\":1,\"client\":7," ++ job_fields ++ "}");
    defer end.deinit();
    try std.testing.expectEqual(@as(?usize, null), end.body.submit.at);
}

test "settings carries an id and the settings as text" {
    var req = try expectParsed("{\"type\":\"settings\",\"version\":1,\"client\":7,\"id\":\"j1\",\"settings\":{\"output_file\":\"/o/b.mkv\",\"total_frames\":60}}");
    defer req.deinit();
    try std.testing.expectEqualStrings("j1", req.body.settings.id);
    try std.testing.expectEqualStrings("{\"output_file\":\"/o/b.mkv\",\"total_frames\":60}", req.body.settings.text);
    try std.testing.expectEqual(@as(?[]const u8, null), req.body.settings.writes);
    var moved = try expectParsed("{\"type\":\"settings\",\"version\":1,\"client\":7,\"id\":\"j1\",\"settings\":{},\"writes\":\"/o/c.mkv\"}");
    defer moved.deinit();
    try std.testing.expectEqualStrings("/o/c.mkv", moved.body.settings.writes.?);
    try std.testing.expect(moved.body.settings.finish == null);
    try expectFailure(error.MissingField, "output", "{\"type\":\"settings\",\"version\":1,\"client\":7,\"id\":\"j1\",\"settings\":{},\"finish\":{}}");
    try expectFailure(error.MissingField, "settings", "{\"type\":\"settings\",\"version\":1,\"client\":7,\"id\":\"j1\"}");
}

test "stop carries the pid of the daemon" {
    var req = try expectParsed("{\"type\":\"stop\",\"version\":1,\"client\":7,\"pid\":42}");
    defer req.deinit();
    try std.testing.expectEqual(@as(u32, 42), req.body.stop);
    try expectFailure(error.MissingField, "pid", "{\"type\":\"stop\",\"version\":1,\"client\":7}");
}

test "replace carries a job" {
    var req = try expectParsed("{\"type\":\"replace\",\"version\":1,\"client\":7," ++ job_fields ++ "}");
    defer req.deinit();
    try std.testing.expectEqualStrings("j1", req.body.replace.id);
}

test "requests that name a job by id" {
    const names = [_]Type{ .cancel, .hold, .unhold, .pause, .@"resume", .retry, .claim, .ack };
    inline for (names) |kind| {
        var req = try expectParsed("{\"type\":\"" ++ @tagName(kind) ++ "\",\"version\":1,\"client\":3,\"id\":\"abc\"}");
        defer req.deinit();
        try std.testing.expectEqualStrings("abc", @field(req.body, @tagName(kind)));
        try std.testing.expectEqual(@as(u32, 3), req.client);
    }
}

test "move carries an id and an index" {
    var req = try expectParsed("{\"type\":\"move\",\"version\":1,\"client\":3,\"id\":\"abc\",\"at\":4}");
    defer req.deinit();
    try std.testing.expectEqualStrings("abc", req.body.move.id);
    try std.testing.expectEqual(@as(usize, 4), req.body.move.at);
}

test "cut requests carry an id, a path and whether it worked" {
    var claim = try expectParsed("{\"type\":\"cut_claim\",\"version\":1,\"client\":3,\"id\":\"abc\",\"path\":\"/t/c.mkv\"}");
    defer claim.deinit();
    try std.testing.expectEqualStrings("/t/c.mkv", claim.body.cut_claim.path);
    var cut = try expectParsed("{\"type\":\"cut\",\"version\":1,\"client\":3,\"id\":\"abc\",\"path\":\"/t/c.mkv\",\"ok\":false,\"reason\":\"tags\"}");
    defer cut.deinit();
    try std.testing.expectEqualStrings("abc", cut.body.cut.id);
    try std.testing.expect(!cut.body.cut.ok);
    try std.testing.expectEqualStrings("tags", cut.body.cut.reason.?);
    try expectFailure(error.MissingField, "ok", "{\"type\":\"cut\",\"version\":1,\"client\":3,\"id\":\"abc\",\"path\":\"p\"}");
}

test "requests with no fields" {
    const names = [_]Type{ .queue_pause, .queue_resume, .pair_code, .pair_drop, .stay };
    inline for (names) |kind| {
        var req = try expectParsed("{\"type\":\"" ++ @tagName(kind) ++ "\",\"version\":1,\"client\":3}");
        defer req.deinit();
        try std.testing.expectEqual(kind, std.meta.activeTag(req.body));
    }
}

test "devices carries the list, grace and unreachable" {
    var req = try expectParsed(
        \\{"type":"devices","version":1,"client":3,"grace":45,"unreachable":"stop","list":[
        \\{"name":"local","addresses":[],"on":true},{"name":"phone","addresses":["10.0.0.2:5000","phone.lan"],"on":false}]}
    );
    defer req.deinit();
    const config = req.body.devices;
    try std.testing.expectEqual(@as(usize, 2), config.list.len);
    try std.testing.expectEqualStrings("phone", config.list[1].name);
    try std.testing.expectEqualStrings("10.0.0.2:5000", config.list[1].addresses[0]);
    try std.testing.expectEqualStrings("phone.lan", config.list[1].addresses[1]);
    try std.testing.expect(!config.list[1].on);
    try std.testing.expectEqual(@as(u32, 45), config.grace_s);
    try std.testing.expectEqual(Devices.OnUnreachable.stop, config.on_unreachable);
}

test "pair and unpair" {
    var pair = try expectParsed("{\"type\":\"pair\",\"version\":1,\"client\":3,\"address\":\"a:1\",\"code\":\"123456\"}");
    defer pair.deinit();
    try std.testing.expectEqualStrings("a:1", pair.body.pair.address);
    try std.testing.expectEqualStrings("123456", pair.body.pair.code);
    var unpair = try expectParsed("{\"type\":\"unpair\",\"version\":1,\"client\":3,\"name\":\"phone\"}");
    defer unpair.deinit();
    try std.testing.expectEqualStrings("phone", unpair.body.unpair);
}

test "ask carries the address, its answer the request and a yes or no" {
    var ask = try expectParsed("{\"type\":\"ask\",\"version\":1,\"client\":3,\"address\":\"a:1\"}");
    defer ask.deinit();
    try std.testing.expectEqualStrings("a:1", ask.body.ask);
    var answer = try expectParsed("{\"type\":\"ask_answer\",\"version\":1,\"client\":3,\"id\":\"ab12\",\"yes\":true}");
    defer answer.deinit();
    try std.testing.expectEqualStrings("ab12", answer.body.ask_answer.id);
    try std.testing.expect(answer.body.ask_answer.yes);
    try expectFailure(error.MissingField, "yes", "{\"type\":\"ask_answer\",\"version\":1,\"client\":3,\"id\":\"ab12\"}");
}

test "pair_keep carries the name" {
    var req = try expectParsed("{\"type\":\"pair_keep\",\"version\":1,\"client\":3,\"to\":\"phone\"}");
    defer req.deinit();
    try std.testing.expectEqualStrings("phone", req.body.pair_keep);
}

test "rename carries the old and the new name" {
    var req = try expectParsed("{\"type\":\"rename\",\"version\":1,\"client\":3,\"name\":\"localhost\",\"to\":\"phone\"}");
    defer req.deinit();
    try std.testing.expectEqualStrings("localhost", req.body.rename.name);
    try std.testing.expectEqualStrings("phone", req.body.rename.to);
    try expectFailure(error.MissingField, "to", "{\"type\":\"rename\",\"version\":1,\"client\":3,\"name\":\"a\"}");
}

test "every request type has a case in the parser" {
    inline for (@typeInfo(Type).@"enum".field_names) |name| {
        var diag: fields.Diagnostic = .{};
        const result = parse(std.testing.allocator, "{\"type\":\"" ++ name ++ "\",\"version\":1,\"client\":1}", &diag);
        if (result) |ok| {
            var req = ok;
            req.deinit();
        } else |e| try std.testing.expect(e == error.MissingField);
    }
}

test "bad requests are refused with a reason" {
    try expectFailure(error.InvalidJson, "", "{\"type\":");
    try expectFailure(error.InvalidJson, "", "");
    try expectFailure(error.InvalidJson, "", "[1]");
    try expectFailure(error.MissingField, "version", "{\"type\":\"stay\",\"client\":1}");
    try expectFailure(error.UnsupportedVersion, "version", "{\"type\":\"stay\",\"version\":2,\"client\":1}");
    try expectFailure(error.WrongType, "version", "{\"type\":\"stay\",\"version\":\"1\",\"client\":1}");
    try expectFailure(error.MissingField, "type", "{\"version\":1,\"client\":1}");
    try expectFailure(error.UnknownType, "teleport", "{\"type\":\"teleport\",\"version\":1,\"client\":1}");
    try expectFailure(error.MissingField, "client", "{\"type\":\"stay\",\"version\":1}");
    try expectFailure(error.WrongType, "client", "{\"type\":\"stay\",\"version\":1,\"client\":-4}");
    try expectFailure(error.MissingField, "id", "{\"type\":\"cancel\",\"version\":1,\"client\":1}");
    try expectFailure(error.WrongType, "id", "{\"type\":\"cancel\",\"version\":1,\"client\":1,\"id\":5}");
    try expectFailure(error.MissingField, "at", "{\"type\":\"move\",\"version\":1,\"client\":1,\"id\":\"a\"}");
    try expectFailure(error.WrongType, "at", "{\"type\":\"move\",\"version\":1,\"client\":1,\"id\":\"a\",\"at\":-1}");
    try expectFailure(error.MissingField, "ffmpeg", "{\"type\":\"hello\",\"version\":1,\"client\":1}");
    try expectFailure(error.MissingField, "temp", "{\"type\":\"replace\",\"version\":1,\"client\":1,\"id\":\"j\",\"owner\":1,\"args\":[],\"input\":{\"path\":\"p\"}}");
    try expectFailure(error.WrongType, "unreachable", "{\"type\":\"devices\",\"version\":1,\"client\":1,\"list\":[],\"grace\":1,\"unreachable\":\"maybe\"}");
    try expectFailure(error.MissingField, "on", "{\"type\":\"devices\",\"version\":1,\"client\":1,\"list\":[{\"name\":\"a\",\"addresses\":[\"b\"]}],\"grace\":1,\"unreachable\":\"next\"}");
    try expectFailure(error.WrongType, "addresses", "{\"type\":\"devices\",\"version\":1,\"client\":1,\"list\":[{\"name\":\"a\",\"addresses\":[1],\"on\":true}],\"grace\":1,\"unreachable\":\"next\"}");
    try expectFailure(error.MissingField, "code", "{\"type\":\"pair\",\"version\":1,\"client\":1,\"address\":\"a\"}");
}
