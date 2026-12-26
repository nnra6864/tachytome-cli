//! What the panel of `tachytome` lists, read from the daemon's files: the devices, the renders and the settings.
//! Every row can be picked, they are in the order they are shown in.

const std = @import("std");
const Adding = @import("Adding.zig");
const constants = @import("constants.zig");
const GuestList = @import("GuestList.zig");
const options = @import("options.zig");
const switch_file = @import("switch_file.zig");

const Overview = @This();
const Allocator = std.mem.Allocator;

/// An entry of `devices.json`.
pub const Device = struct {
    name: []const u8,
    state: []const u8,
    version: ?[]const u8 = null,
    warning: ?[]const u8 = null,

    pub fn isLocal(device: *const Device) bool {
        return std.mem.eql(u8, device.name, constants.local_device_name);
    }

    pub fn isOn(device: *const Device) bool {
        return !std.mem.eql(u8, device.state, "off");
    }
};

/// A render of this machine or of another one.
pub const Render = struct {
    id: []const u8,
    /// As in `queue.json` or `guests.json`.
    state: []const u8,
    device: ?[]const u8 = null,
    /// The machine it came from, null for this one.
    host: ?[]const u8 = null,
    /// What it makes, empty for one of another machine.
    title: []const u8 = "",
    error_text: ?[]const u8 = null,
    progress: ?Progress = null,

    pub fn is(render: *const Render, state: []const u8) bool {
        return std.mem.eql(u8, render.state, state);
    }
};

/// How far a render is.
pub const Progress = union(enum) {
    /// Of a file that moves.
    percent: u64,
    rendered: struct { seconds: u64, speed: []const u8 },
};

/// Something `tachytome remote`, `farm` or `set` changes too.
pub const Setting = struct {
    kind: Kind,
    value: []const u8,

    pub const Kind = enum { remote, farm, @"farm-renders", @"on-restart" };
};

pub const Row = union(enum) {
    device: Device,
    render: Render,
    setting: Setting,

    /// Tells rows apart, also after the list changed. Lives in `buffer`.
    pub fn key(row: *const Row, buffer: *[key_max_bytes]u8) []const u8 {
        const name = switch (row.*) {
            .device => |device| device.name,
            .render => |render| render.id,
            .setting => |setting| @tagName(setting.kind),
        };
        return std.fmt.bufPrint(buffer, "{t} {s}", .{ row.*, name }) catch buffer;
    }
};

/// Room for a name or an id, longer ones are cut.
pub const key_max_bytes = 160;

rows: []const Row = &.{},

const DevicesFile = struct { devices: []const Device };

const QueueFile = struct {
    jobs: []const struct {
        id: []const u8,
        state: []const u8,
        held: bool = false,
        running_on: ?[]const u8 = null,
        writes: ?[]const u8 = null,
        input: struct { path: ?[]const u8 = null, url: ?[]const u8 = null },
        @"error": ?[]const u8 = null,
    },
};

const JobFile = struct {
    bytes: ?u64 = null,
    total: ?u64 = null,
    progress: ?[]const u8 = null,
};

/// Reads everything, what isn't there is left out. Lives in `arena`.
pub fn read(arena: Allocator, place: Adding.Place) Allocator.Error!Overview {
    var renders: std.ArrayList(Render) = .empty;
    if (place.readLargeFile(QueueFile, arena, constants.queue_name, constants.queue_max_bytes)) |queue| for (queue.jobs) |job| {
        const is_running = job.running_on != null and !std.mem.eql(u8, job.state, "done");
        try renders.append(arena, .{
            .id = job.id,
            .state = if (job.held and std.mem.eql(u8, job.state, "waiting")) "held" else job.state,
            .device = job.running_on,
            .title = std.Io.Dir.path.basename(job.writes orelse job.input.path orelse job.input.url orelse ""),
            .error_text = job.@"error",
            .progress = if (is_running) try readProgress(arena, place, job.id) else null,
        });
    };
    if (place.readFile(GuestList.File, arena, constants.guest_list_name)) |list| for (list.guests) |guest| {
        try renders.append(arena, .{
            .id = guest.id,
            .state = @tagName(guest.state),
            .device = guest.device,
            .host = guest.host,
            .progress = if (guest.progress) |text| parseProgress(text) else null,
        });
    };
    const devices: DevicesFile = place.readFile(DevicesFile, arena, constants.devices_name) orelse .{ .devices = &.{} };
    const chosen = options.read(place.io, place.daemon);
    const settings = [_]Setting{
        .{ .kind = .remote, .value = onOff(switch_file.read(place.io, place.daemon, constants.remote_name)) },
        .{ .kind = .farm, .value = onOff(switch_file.read(place.io, place.daemon, constants.farm_name)) },
        .{ .kind = .@"farm-renders", .value = onOff(chosen.farm_renders) },
        .{ .kind = .@"on-restart", .value = @tagName(chosen.on_restart) },
    };
    return arrange(arena, devices.devices, renders.items, &settings);
}

/// Puts the rows in order.
pub fn arrange(arena: Allocator, devices: []const Device, renders: []const Render, settings: []const Setting) Allocator.Error!Overview {
    var rows: std.ArrayList(Row) = try .initCapacity(arena, devices.len + renders.len + settings.len);
    for (devices) |device| {
        var shown = device;
        // The daemon calls one that only renders for hosts of this farm idle.
        if (std.mem.eql(u8, device.state, "idle") and has(renders, device.name)) shown.state = "busy";
        rows.appendAssumeCapacity(.{ .device = shown });
    }
    for (renders) |render| rows.appendAssumeCapacity(.{ .render = render });
    for (settings) |setting| rows.appendAssumeCapacity(.{ .setting = setting });
    return .{ .rows = rows.items };
}

fn has(renders: []const Render, name: []const u8) bool {
    for (renders) |*render| {
        const device = render.device orelse continue;
        if (std.mem.eql(u8, device, name) and !render.is("done") and !render.is("failed")) return true;
    }
    return false;
}

fn readProgress(arena: Allocator, place: Adding.Place, id: []const u8) Allocator.Error!?Progress {
    const name = try std.fmt.allocPrint(arena, "{s}/{s}{s}", .{ constants.jobs_dir_name, id, constants.job_file_ext });
    const file = place.readFile(JobFile, arena, name) orelse return null;
    if (file.bytes) |bytes| if (file.total) |total| return .{ .percent = if (total == 0) 0 else @min(bytes, total) * 100 / total };
    return parseProgress(file.progress orelse return null);
}

/// Reads a block of ffmpeg's `-progress`, null while it has no time yet.
fn parseProgress(block: []const u8) ?Progress {
    var seconds: ?u64 = null;
    var speed: []const u8 = "";
    var lines = std.mem.tokenizeAny(u8, block, "\r\n");
    while (lines.next()) |line| {
        if (std.mem.cutPrefix(u8, line, "out_time_us=")) |text| {
            const time_us = std.fmt.parseInt(i64, text, 10) catch continue; // "N/A"
            seconds = @intCast(@divTrunc(@max(time_us, 0), std.time.us_per_s));
        } else if (std.mem.cutPrefix(u8, line, "speed=")) |text| {
            speed = std.mem.trim(u8, text, " ");
        }
    }
    return .{ .rendered = .{ .seconds = seconds orelse return null, .speed = if (std.mem.eql(u8, speed, "N/A")) "" else speed } };
}

fn onOff(on: bool) []const u8 {
    return if (on) "on" else "off";
}

test "ffmpeg's progress is a time and a speed once it has them" {
    const progress = parseProgress("frame=75\nout_time_us=62500000\nspeed= 1.2x\nprogress=continue\n").?;
    try std.testing.expectEqual(62, progress.rendered.seconds);
    try std.testing.expectEqualStrings("1.2x", progress.rendered.speed);
    try std.testing.expectEqual(null, parseProgress("frame=0\nout_time_us=N/A\nspeed=N/A\n"));
    try std.testing.expectEqualStrings("", parseProgress("out_time_us=-5\nspeed=N/A\n").?.rendered.speed);
}

test "the files of a farm give its devices, both kinds of renders and the settings" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const place: Adding.Place = .{ .io = io, .state = tmp.dir, .daemon = tmp.dir, .in = tmp.dir };
    var overview = try read(arena_state.allocator(), place);
    try std.testing.expectEqual(4, overview.rows.len);
    try std.testing.expectEqualStrings("off", overview.rows[0].setting.value);

    try tmp.dir.createDirPath(io, constants.jobs_dir_name);
    const files = [_][2][]const u8{
        .{ constants.devices_name, "{\"version\":1,\"devices\":[{\"name\":\"phone\",\"addresses\":[],\"state\":\"idle\",\"version\":\"0.0.7\",\"warning\":null},{\"name\":\"local\",\"state\":\"off\"}]}" },
        .{ constants.queue_name, "{\"version\":1,\"paused\":false,\"jobs\":[{\"id\":\"a\",\"args\":[],\"input\":{\"path\":\"/v/in.mkv\"},\"writes\":\"/v/cut.mkv\",\"state\":\"uploading\",\"held\":false,\"running_on\":\"nas\"},{\"id\":\"b\",\"input\":{\"url\":\"https://h/x\"},\"state\":\"waiting\",\"held\":true}]}" },
        .{ constants.guest_list_name, "{\"version\":1,\"guests\":[{\"id\":\"c\",\"host\":\"desk\",\"state\":\"rendering\",\"device\":\"phone\",\"progress\":\"out_time_us=1000000\\nspeed=2x\\n\"}]}" },
        .{ constants.jobs_dir_name ++ "/a.json", "{\"state\":\"uploading\",\"bytes\":25,\"total\":100}" },
    };
    for (files) |file| try tmp.dir.writeFile(io, .{ .sub_path = file[0], .data = file[1] });
    overview = try read(arena_state.allocator(), place);
    try std.testing.expectEqual(9, overview.rows.len);
    try std.testing.expectEqualStrings("busy", overview.rows[0].device.state);
    try std.testing.expect(!overview.rows[1].device.isOn());
    try std.testing.expectEqualStrings("cut.mkv", overview.rows[2].render.title);
    try std.testing.expectEqual(Progress{ .percent = 25 }, overview.rows[2].render.progress.?);
    try std.testing.expect(overview.rows[3].render.is("held"));
    try std.testing.expectEqualStrings("desk", overview.rows[4].render.host.?);
    try std.testing.expectEqual(1, overview.rows[4].render.progress.?.rendered.seconds);
}
