//! How the panel of `tachytome` looks: a title, the rows of the `Overview`, the end of the log, and two lines with
//! what to answer and the keys. The rows scroll when there is no room for all.

const std = @import("std");
const constants = @import("constants.zig");
const Overview = @import("Overview.zig");
const pairing_file = @import("pairing_file.zig");
const Panel = @import("Panel.zig");
const pausing = @import("pausing.zig");
const Terminal = @import("Terminal.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;
const Line = []const u8;

/// The title, and the two lines at the bottom.
const fixed_rows = 3;
/// The log keeps this many rows, its title and the empty one above it included.
const log_min_rows = 6;
/// With fewer rows than this for both, the log is left out.
const both_min_rows = 14;

/// What is on the screen.
pub const Shown = struct {
    /// What this machine calls itself.
    name: []const u8,
    /// Of the daemon.
    version: []const u8,
    now: Panel.Now,
    overview: Overview,
    log: []const u8,
};

const Style = enum {
    plain,
    bold,
    dim,
    good,
    busy,
    bad,
    picked,

    fn code(style: Style) []const u8 {
        return switch (style) {
            .plain => "",
            .bold => "\x1b[1m",
            .dim => "\x1b[2m",
            .good => "\x1b[32m",
            .busy => "\x1b[33m",
            .bad => "\x1b[31m",
            .picked => "\x1b[7m",
        };
    }
};

/// Builds one line that isn't wider than the terminal.
const Builder = struct {
    out: Io.Writer.Allocating,
    left: usize,
    /// The picked row has one style.
    is_picked: bool = false,

    fn init(arena: Allocator, columns: usize) Builder {
        return .{ .out = .init(arena), .left = columns };
    }

    /// Adds `text` and spaces up to `width`. Names come from other machines, so nothing in it reaches the terminal as an escape sequence.
    fn put(line: *Builder, style: Style, text: []const u8, width: usize) Allocator.Error!void {
        line.write(style, text, width) catch return error.OutOfMemory;
    }

    fn write(line: *Builder, style: Style, text: []const u8, width: usize) Io.Writer.Error!void {
        const writer = &line.out.writer;
        const code = (if (line.is_picked) Style.picked else style).code();
        try writer.writeAll(code);
        var used: usize = 0;
        var i: usize = 0;
        while (i < text.len and line.left > 0) : (used += 1) {
            const length = lengthAt(text[i..]);
            if (length == 0) try writer.writeByte('?') else try writer.writeAll(text[i..][0..length]);
            i += @max(length, 1);
            line.left -= 1;
        }
        const spaces = @min(width -| used, line.left);
        try writer.splatByteAll(' ', spaces);
        line.left -= spaces;
        if (code.len > 0) try writer.writeAll("\x1b[0m");
    }

    fn finish(line: *Builder) Line {
        return line.out.written();
    }
};

/// Bytes of the character `text` starts with, 0 when it can't be shown.
fn lengthAt(text: []const u8) usize {
    const length = std.unicode.utf8ByteSequenceLength(text[0]) catch return 0;
    if (length > text.len) return 0;
    const char = std.unicode.utf8Decode(text[0..length]) catch return 0;
    // C1 is control characters too.
    return if (char < 0x20 or (char >= 0x7f and char < 0xa0)) 0 else length;
}

/// The lines from the top to the last row of the terminal. Lives in `arena`.
pub fn draw(arena: Allocator, size: Terminal.Size, panel: *const Panel, shown: Shown) Allocator.Error![]const Line {
    var lines: std.ArrayList(Line) = .empty;
    try lines.append(arena, try title(arena, size.columns, shown));
    const room = size.rows -| fixed_rows;
    if (panel.is_log) {
        try addLog(arena, &lines, size.columns, room, shown.log);
    } else {
        const body = try rowLines(arena, size.columns, panel.cursor, shown.overview.rows);
        const log_least: usize = if (room >= both_min_rows) log_min_rows else 0;
        const height = @min(body.lines.len, room - log_least);
        // One more than the picked row, so it shows that there are others.
        const first = @min((body.picked + 2) -| height, body.lines.len - height);
        try lines.appendSlice(arena, body.lines[first..][0..height]);
        try addLog(arena, &lines, size.columns, room - height, shown.log);
    }
    var buffer: [Panel.text_max_bytes]u8 = undefined;
    const text = panel.text(&buffer, shown.now, shown.overview.rows);
    try lines.append(arena, try oneStyle(arena, size.columns, if (panel.isUrgent(shown.now)) .bold else .dim, text));
    try lines.append(arena, try oneStyle(arena, size.columns, .dim, panel.keysText(shown.now.doing)));
    return lines.items[0..@min(lines.items.len, size.rows)];
}

fn oneStyle(arena: Allocator, columns: usize, style: Style, text: []const u8) Allocator.Error!Line {
    var line: Builder = .init(arena, columns);
    try line.put(style, text, 0);
    return line.finish();
}

fn title(arena: Allocator, columns: usize, shown: Shown) Allocator.Error!Line {
    const doing = shown.now.doing;
    var line: Builder = .init(arena, columns);
    try line.put(.bold, try std.fmt.allocPrint(arena, "Tachytome {s} on {s}", .{ shown.version, shown.name }), 0);
    try line.put(.plain, "  ", 0);
    if (doing.pause == .on) {
        try line.put(.busy, "paused", 0);
    } else if (doing.is_rendering) {
        try line.put(.good, if (doing.has_guest) "rendering for another machine" else "rendering", 0);
    } else try line.put(.plain, "idle", 0);
    if (doing.pause == .when_done) try line.put(.busy, ", pauses when done", 0);
    if (doing.is_queue_paused) try line.put(.busy, ", queue paused", 0);
    return line.finish();
}

/// Fills `height` rows with the end of `log`, under a title.
fn addLog(arena: Allocator, lines: *std.ArrayList(Line), columns: usize, height: usize, log: []const u8) Allocator.Error!void {
    if (height < 3) return lines.appendNTimes(arena, "", height);
    try lines.append(arena, "");
    try lines.append(arena, try oneStyle(arena, columns, .bold, "Log"));
    var start = log.len;
    var count: usize = 0;
    while (count < height - 2 and start > 0) : (count += 1) {
        start = if (std.mem.findScalarLast(u8, log[0 .. start - 1], '\n')) |i| i + 1 else 0;
    }
    var it = std.mem.splitScalar(u8, std.mem.trimEnd(u8, log[start..], "\n"), '\n');
    for (0..count) |_| try lines.append(arena, try oneStyle(arena, columns, .plain, it.next() orelse ""));
    try lines.appendNTimes(arena, "", height - 2 - count);
}

/// The rows with their titles, and which line the picked one is.
const Body = struct { lines: []const Line, picked: usize };

fn rowLines(arena: Allocator, columns: usize, cursor: usize, rows: []const Overview.Row) Allocator.Error!Body {
    var lines: std.ArrayList(Line) = .empty;
    var picked: usize = 0;
    // A column is as wide as its longest name.
    var name_width: usize = 0;
    var device_width: usize = 0;
    for (rows) |*row| switch (row.*) {
        .device => |*device| name_width = @max(name_width, device.name.len),
        .render => |*render| device_width = @max(device_width, deviceOf(render).len),
        .setting => {},
    };
    for (rows, 0..) |*row, i| {
        if (i == 0 or std.meta.activeTag(rows[i - 1]) != std.meta.activeTag(row.*)) {
            try lines.append(arena, "");
            try lines.append(arena, try oneStyle(arena, columns, .bold, switch (row.*) {
                .device => "Devices",
                .render => "Renders",
                .setting => "Settings",
            }));
        }
        if (i == cursor) picked = lines.items.len;
        var line: Builder = .init(arena, columns);
        line.is_picked = i == cursor;
        try line.put(.plain, if (i == cursor) "> " else "  ", 2);
        switch (row.*) {
            .device => |*device| try putDevice(arena, &line, device, name_width + 2),
            .render => |*render| try putRender(arena, &line, render, device_width + 2),
            .setting => |setting| try putSetting(&line, setting),
        }
        try lines.append(arena, line.finish());
    }
    return .{ .lines = lines.items, .picked = picked };
}

fn putDevice(arena: Allocator, line: *Builder, device: *const Overview.Device, name_width: usize) Allocator.Error!void {
    const style: Style = switch (std.meta.stringToEnum(enum { idle, busy, paused, offline, unpaired, off }, device.state) orelse .idle) {
        .idle => .plain,
        .busy => .good,
        .paused => .busy,
        .offline, .unpaired => .bad,
        .off => .dim,
    };
    try line.put(.plain, device.name, name_width);
    try line.put(style, device.state, 10);
    if (device.isLocal()) return line.put(.dim, "this machine", 0);
    if (device.warning) |warning| if (!std.mem.eql(u8, warning, constants.unreachable_error)) return line.put(.bad, pairing_file.describe(warning), 0);
    if (std.mem.eql(u8, device.state, "unpaired")) return line.put(.dim, "a pairs it, with the code it shows", 0);
    if (device.version) |version| try line.put(.dim, try std.fmt.allocPrint(arena, "tachytome {s}", .{version}), 0);
}

fn putRender(arena: Allocator, line: *Builder, render: *const Overview.Render, device_width: usize) Allocator.Error!void {
    const style: Style = if (render.is("failed")) .bad else if (render.is("paused") or render.is("held")) .busy else if (render.device != null) .good else .plain;
    try line.put(style, render.state, 13);
    try line.put(.plain, deviceOf(render), device_width);
    const progress: []const u8 = if (render.progress) |progress| switch (progress) {
        .percent => |percent| try std.fmt.allocPrint(arena, "{d}%", .{percent}),
        .rendered => |rendered| try std.fmt.allocPrint(arena, "{d}:{d:0>2} {s}", .{ rendered.seconds / 60, rendered.seconds % 60, rendered.speed }),
    } else "";
    try line.put(.plain, progress, 14);
    if (render.host) |host| return line.put(.plain, try std.fmt.allocPrint(arena, "from {s}", .{host}), 0);
    // The name is last, some characters are wider than one column.
    try line.put(.plain, render.title, 0);
    if (render.is("failed")) try line.put(.bad, try std.fmt.allocPrint(arena, "  {s}", .{describe(render.error_text orelse "")}), 0);
}

fn deviceOf(render: *const Overview.Render) []const u8 {
    return render.device orelse "";
}

/// What an `error` of `queue.json` means.
fn describe(reason: []const u8) []const u8 {
    const Reason = enum { ffmpeg, spawn, encoder, args, transfer, @"unreachable", headers, move, gone };
    return switch (std.meta.stringToEnum(Reason, reason) orelse return reason) {
        .ffmpeg => "ffmpeg failed",
        .spawn => "ffmpeg couldn't be started",
        .encoder => "no device can render it",
        .args => "only this machine has its files",
        .transfer => "its file couldn't be sent or fetched",
        .@"unreachable" => "no device was in reach",
        .headers => "queue it again in Tachytome",
        .move => "couldn't be moved to its folder",
        .gone => "its output is gone",
    };
}

fn putSetting(line: *Builder, setting: Overview.Setting) Allocator.Error!void {
    try line.put(.plain, @tagName(setting.kind), 14);
    try line.put(if (std.mem.eql(u8, setting.value, "on")) .good else .plain, setting.value, 11);
    try line.put(.dim, switch (setting.kind) {
        .remote => "paired machines can connect",
        .farm => "hands the renders it gets on to its devices",
        .@"farm-renders" => "a farm renders some of them itself",
        .@"on-restart" => "what happens to renders of other machines",
    }, 0);
}

const test_shown: Shown = .{
    .name = "nas",
    .version = "0.0.8",
    .now = .{ .ms = 0, .doing = .{ .is_queue_paused = true } },
    .overview = .{ .rows = &.{
        .{ .device = .{ .name = "phone", .state = "busy", .version = "0.0.7" } },
        .{ .device = .{ .name = "local", .state = "off" } },
        .{ .render = .{ .id = "a", .state = "failed", .title = "\xd1\x80\x1b[2J.mkv", .error_text = "ffmpeg" } },
        .{ .render = .{ .id = "b", .state = "rendering", .device = "phone", .host = "desk", .progress = .{ .rendered = .{ .seconds = 62, .speed = "1.2x" } } } },
        .{ .setting = .{ .kind = .farm, .value = "on" } },
    } },
    .log = "one\ntwo\nthree\n",
};

/// The lines without their styles, which must not be wider than `size`.
fn drawPlain(arena: Allocator, size: Terminal.Size, panel: *const Panel) ![]const u8 {
    var plain: std.ArrayList(u8) = .empty;
    const lines = try draw(arena, size, panel, test_shown);
    try std.testing.expectEqual(size.rows, lines.len);
    for (lines) |line| {
        const start = plain.items.len;
        var i: usize = 0;
        while (i < line.len) : (i += 1) {
            if (line[i] == 0x1b) i = std.mem.findScalarPos(u8, line, i, 'm').? else try plain.append(arena, line[i]);
        }
        try std.testing.expect(try std.unicode.utf8CountCodepoints(plain.items[start..]) <= size.columns);
        try plain.append(arena, '\n');
    }
    return plain.items;
}

test "everything is on the screen when there is room" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const panel: Panel = .{};
    try std.testing.expectEqualStrings(
        \\Tachytome 0.0.8 on nas  idle, queue paused
        \\
        \\Devices
        \\> phone  busy      tachytome 0.0.7
        \\  local  off       this machine
        \\
        \\Renders
        \\  failed                            
    ++ "\xd1\x80?[2J.mkv  ffmpeg failed\n" ++
        \\  rendering    phone  1:02 1.2x     from desk
        \\
        \\Settings
        \\  farm          on         hands the renders it gets on to its devices
        \\
        \\Log
        \\one
        \\two
        \\three
        \\
        \\Enter turn off, d remove
        \\j/k move, a add, c pair, p pause, P resume queue, l log, q leave, Ctrl+C stop
        \\
    , try drawPlain(arena.allocator(), .{ .rows = 20, .columns = 80 }, &panel));
}

test "a small terminal scrolls to the picked row, a tiny one still works" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const panel: Panel = .{ .cursor = 4 };
    const small = try drawPlain(arena.allocator(), .{ .rows = 8, .columns = 30 }, &panel);
    try std.testing.expect(std.mem.find(u8, small, "> farm") != null);
    try std.testing.expect(std.mem.find(u8, small, "phone  busy") == null);
    for (0..6) |rows| for (0..6) |columns| {
        _ = try drawPlain(arena.allocator(), .{ .rows = rows, .columns = columns }, &panel);
    };
}

test "l shows only the log, its end" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const panel: Panel = .{ .is_log = true };
    try std.testing.expectEqualStrings("Tachytome\n\nLog\ntwo\nthree\n\nl back, q\n", try drawPlain(arena.allocator(), .{ .rows = 7, .columns = 9 }, &panel));
}
