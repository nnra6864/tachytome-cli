//! What the user does in the panel of `tachytome`: which row is picked, what a key means right now, and what the
//! last two lines say. It only decides, attach.zig does it.

const std = @import("std");
const AddPrompt = @import("AddPrompt.zig");
const Ask = @import("Ask.zig");
const constants = @import("constants.zig");
const Overview = @import("Overview.zig");
const pair_command = @import("pair_command.zig");
const pausing = @import("pausing.zig");
const status = @import("status.zig");
const Terminal = @import("Terminal.zig");

const Panel = @This();
const Row = Overview.Row;
const esc = std.ascii.control_code.esc;

/// Room for the longest line `text` makes, with a name in it.
pub const text_max_bytes = 256;

/// What to do about something the user did. The texts live in the panel or in the rows it was given.
pub const Action = union(enum) {
    none,
    /// Leaves, the daemon keeps running.
    detach,
    /// Leaves without a word, the terminal is gone or the daemon hangs.
    leave,
    stop,
    pause: pausing.Mode,
    pause_queue: bool,
    pair_code,
    answer: bool,
    add,
    turn: struct { name: []const u8, on: bool },
    remove: []const u8,
    pause_render: struct { id: []const u8, paused: bool },
    retry: []const u8,
    cancel: []const u8,
    /// Gives it its other value.
    change: Overview.Setting,
};

/// What `pairing.json` has for the user, whoever started it.
pub const Pairing = union(enum) {
    none,
    code: struct { digits: [constants.pair_code_digits]u8, seconds_left: i64 },
    /// A machine wants to pair.
    request: struct { id: Ask.Id, number: Ask.Number, name: Text, is_answered: bool, seconds_left: i64 },
};

/// What the daemon last said.
pub const Now = struct {
    /// The awake clock.
    ms: i64,
    doing: status.Doing = .{},
    pairing: Pairing = .none,
};

/// A short text it keeps, longer ones are cut.
pub const Text = struct {
    buffer: [text_max_bytes / 2]u8 = undefined,
    length: usize = 0,

    pub fn of(bytes: []const u8) Text {
        var kept: Text = .{ .length = @min(bytes.len, text_max_bytes / 2) };
        @memcpy(kept.buffer[0..kept.length], bytes[0..kept.length]);
        return kept;
    }

    pub fn slice(kept: *const Text) []const u8 {
        return kept.buffer[0..kept.length];
    }
};

/// What it waits for an answer to. The row may be gone by then, so names are copies.
const Question = union(enum) {
    none,
    /// What to do with the render of another machine.
    pausing,
    /// The address and the code of a device, in `prompt`.
    typing,
    remove: Text,
    cancel: struct { id: Text, title: Text },
};

cursor: usize = 0,
/// Until the user picks a row it is the first one, also when the devices are listed a moment later.
has_moved: bool = false,
/// `Row.key` of the picked row, it stays picked when the list changes.
picked: Text = .{},
question: Question = .none,
prompt: AddPrompt = .{},
/// The device in `prompt` is being added.
is_adding: bool = false,
/// Only the log is shown.
is_log: bool = false,
/// The name or id the last answer was about.
answer_text: Text = .{},
/// How something went, until the next key.
notice: Text = .{},
asked_ms: ?i64 = null,
stopping_ms: ?i64 = null,

/// Keeps the same row picked in new `rows`, or the one that is there now.
pub fn settle(panel: *Panel, rows: []const Row) void {
    if (!panel.has_moved) return panel.pick(rows, 0);
    var buffer: [Overview.key_max_bytes]u8 = undefined;
    for (rows, 0..) |*row, i| if (std.mem.eql(u8, Text.of(row.key(&buffer)).slice(), panel.picked.slice())) {
        panel.cursor = i;
        return;
    };
    panel.pick(rows, @min(panel.cursor, rows.len -| 1));
}

fn pick(panel: *Panel, rows: []const Row, index: usize) void {
    var buffer: [Overview.key_max_bytes]u8 = undefined;
    panel.cursor = index;
    panel.picked = if (index < rows.len) .of(rows[index].key(&buffer)) else .{};
}

/// Moves down or up, from one end to the other.
fn move(panel: *Panel, rows: []const Row, down: bool, times: usize) void {
    if (rows.len == 0) return;
    panel.has_moved = true;
    const steps = times % rows.len;
    panel.pick(rows, (panel.cursor + if (down) steps else rows.len - steps) % rows.len);
}

/// Says `words` until the next key.
pub fn say(panel: *Panel, words: []const u8) void {
    panel.notice = .of(words);
}

pub fn next(panel: *Panel, event: Terminal.Event, now: Now, rows: []const Row) Action {
    switch (event) {
        .none, .@"resume" => return .none,
        .closed => return .leave,
        .typed => |typed| {
            panel.notice = .{};
            return panel.nextTyped(&typed, now, rows);
        },
        .interrupt => {},
    }
    panel.notice = .{};
    // It takes too long, the daemon goes on stopping without us.
    if (panel.stopping_ms != null) return .leave;
    if (panel.question != .none) {
        panel.question = .none;
        return .none;
    }
    if (now.doing.is_rendering and !panel.isAsking(now.ms)) {
        panel.asked_ms = now.ms;
        return .none;
    }
    panel.stopping_ms = now.ms;
    return .stop;
}

fn nextTyped(panel: *Panel, typed: *const Terminal.Typed, now: Now, rows: []const Row) Action {
    if (panel.stopping_ms != null) return if (typed.key() == 'q') .detach else .none;
    if (panel.question != .none) return panel.answered(typed);
    if (typed.special()) |special| {
        switch (special.key) {
            .up, .down => panel.move(rows, special.key == .down, special.times),
            .enter => if (panel.pickedRow(rows)) |row| return panel.enter(row),
        }
        return .none;
    }
    switch (typed.key() orelse return .none) {
        'q' => return .detach,
        'j', 'k' => |key| panel.move(rows, key == 'j', typed.length),
        'l' => panel.is_log = !panel.is_log,
        esc => panel.is_log = false,
        'p' => {
            if (now.doing.pause != .off) return .{ .pause = .off };
            if (!now.doing.has_guest) return .{ .pause = .on };
            // The render of this machine just freezes, the one of another has to go back or finish.
            panel.question = .pausing;
        },
        'P' => return .{ .pause_queue = !now.doing.is_queue_paused },
        'c' => return .pair_code,
        'y', 'n' => |key| if (now.pairing == .request) return .{ .answer = key == 'y' },
        'a' => if (panel.is_adding) panel.say("Still adding the last one") else {
            panel.prompt = .{};
            panel.question = .typing;
        },
        'd' => if (panel.pickedRow(rows)) |row| panel.askToDelete(row),
        else => {},
    }
    return .none;
}

/// The log hides the rows, nothing there should change unseen.
fn pickedRow(panel: *const Panel, rows: []const Row) ?*const Row {
    return if (panel.is_log or panel.cursor >= rows.len) null else &rows[panel.cursor];
}

fn enter(panel: *Panel, row: *const Row) Action {
    switch (row.*) {
        .device => |*device| return .{ .turn = .{ .name = device.name, .on = !device.isOn() } },
        .setting => |setting| return .{ .change = setting },
        .render => |*render| {
            if (render.host) |host| {
                panel.sayFormat("Only {s} can pause or cancel it", .{host});
            } else if (render.is("rendering") or render.is("paused")) {
                return .{ .pause_render = .{ .id = render.id, .paused = render.is("rendering") } };
            } else if (render.is("failed")) {
                if (!std.mem.eql(u8, render.error_text orelse "", "headers")) return .{ .retry = render.id };
                panel.say("Tachytome has to queue it again, only it knows how to open the URL");
            } else panel.say("It isn't rendering, there is nothing to pause");
        },
    }
    return .none;
}

fn askToDelete(panel: *Panel, row: *const Row) void {
    switch (row.*) {
        .device => |*device| if (device.isLocal()) panel.say("This machine stays, Enter turns it off") else {
            panel.question = .{ .remove = .of(device.name) };
        },
        .render => |*render| if (render.host) |host| panel.sayFormat("Only {s} can pause or cancel it", .{host}) else {
            panel.question = .{ .cancel = .{ .id = .of(render.id), .title = .of(render.title) } };
        },
        .setting => panel.say("Settings can't be deleted, Enter changes them"),
    }
}

fn answered(panel: *Panel, typed: *const Terminal.Typed) Action {
    if (panel.question == .typing) {
        const outcome = panel.prompt.take(typed.text());
        if (outcome == .typing) return .none;
        panel.question = .none;
        if (outcome == .cancelled) return .none;
        panel.is_adding = true;
        return .add;
    }
    const key = if (isEnter(typed)) 'y' else typed.key() orelse return .none;
    const action: Action = switch (panel.question) {
        .none, .typing => unreachable, // `nextTyped` and the lines above
        .pausing => switch (key) {
            'c' => .{ .pause = .on },
            'w' => .{ .pause = .when_done },
            esc => .none,
            else => return .none,
        },
        .remove => |*name| switch (key) {
            'y' => .{ .remove = panel.keep(name) },
            'n', esc => .none,
            else => return .none,
        },
        .cancel => |*render| switch (key) {
            'y' => .{ .cancel = panel.keep(&render.id) },
            'n', esc => .none,
            else => return .none,
        },
    };
    panel.question = .none;
    return action;
}

fn isEnter(typed: *const Terminal.Typed) bool {
    const special = typed.special() orelse return false;
    return special.key == .enter;
}

/// The question is over before its answer is used.
fn keep(panel: *Panel, kept: *const Text) []const u8 {
    panel.answer_text = kept.*;
    return panel.answer_text.slice();
}

fn sayFormat(panel: *Panel, comptime fmt: []const u8, args: anytype) void {
    var buffer: [text_max_bytes]u8 = undefined;
    panel.say(std.fmt.bufPrint(&buffer, fmt, args) catch &buffer);
}

/// Whether the line `text` makes wants an answer.
pub fn isUrgent(panel: *const Panel, now: Now) bool {
    return panel.question != .none or panel.stopping_ms != null or panel.isAsking(now.ms) or now.pairing != .none or panel.notice.length > 0;
}

/// What the line above the keys says: a question, news, or what the picked row can do.
pub fn text(panel: *const Panel, buffer: *[text_max_bytes]u8, now: Now, rows: []const Row) []const u8 {
    if (panel.stopping_ms != null) return "Stopping";
    if (panel.isAsking(now.ms)) return "Rendering, Ctrl+C again to stop it";
    const printed = switch (panel.question) {
        .pausing => return "Rendering for another machine, c cancel it, w wait for it, Esc back",
        .typing => return panel.prompt.text(buffer[0..AddPrompt.text_max_bytes]),
        .remove => |*name| std.fmt.bufPrint(buffer, "Remove and unpair {s}? y/n", .{name.slice()}),
        .cancel => |*render| std.fmt.bufPrint(buffer, "Cancel this render? y/n  {s}", .{render.title.slice()}),
        .none => switch (now.pairing) {
            .request => |*request| if (request.is_answered)
                std.fmt.bufPrint(buffer, "Accepted, waiting for its yes, n refuse ({d} s left)", .{request.seconds_left})
            else
                std.fmt.bufPrint(buffer, "Does {s} show {s} too? y accept, n refuse ({d} s left)", .{ request.name.slice(), request.number, request.seconds_left }),
            else => if (panel.notice.length > 0)
                return panel.notice.slice()
            else if (now.pairing == .code)
                std.fmt.bufPrint(buffer, pair_command.code_format, .{ now.pairing.code.digits, now.pairing.code.seconds_left })
            else if (panel.is_adding)
                return "Adding it"
            else
                return panel.hint(rows),
        },
    };
    return printed catch buffer; // A name can be longer than there is room for.
}

fn hint(panel: *const Panel, rows: []const Row) []const u8 {
    if (panel.is_log) return "";
    const row = panel.pickedRow(rows) orelse return "";
    return switch (row.*) {
        .device => |*device| if (device.isLocal())
            if (device.isOn()) "Enter turn off" else "Enter turn on"
        else if (device.isOn()) "Enter turn off, d remove" else "Enter turn on, d remove",
        .render => |*render| if (render.host != null)
            ""
        else if (render.is("rendering"))
            "Enter pause, d cancel"
        else if (render.is("paused"))
            "Enter resume, d cancel"
        else if (render.is("failed"))
            "Enter try again, d remove"
        else
            "d cancel",
        .setting => "Enter change",
    };
}

/// The last line. It fits in 80 columns.
pub fn keysText(panel: *const Panel, doing: status.Doing) []const u8 {
    if (panel.is_log) return "l back, q leave, Ctrl+C stop";
    const front = "j/k move, a add, c pair, ";
    const end = ", l log, q leave, Ctrl+C stop";
    if (doing.pause == .off) return if (doing.is_queue_paused) front ++ "p pause, P resume queue" ++ end else front ++ "p pause, P pause queue" ++ end;
    return if (doing.is_queue_paused) front ++ "p resume, P resume queue" ++ end else front ++ "p resume, P pause queue" ++ end;
}

/// Whether it was asked to stop so long ago that it won't.
pub fn isStuck(panel: *const Panel, now_ms: i64) bool {
    const at = panel.stopping_ms orelse return false;
    return now_ms - at > constants.attach_stop_ms;
}

fn isAsking(panel: *const Panel, now_ms: i64) bool {
    const at = panel.asked_ms orelse return false;
    return now_ms - at <= constants.attach_again_ms;
}

const test_rows = [_]Row{
    .{ .device = .{ .name = "desk", .state = "idle" } },
    .{ .device = .{ .name = "local", .state = "off" } },
    .{ .render = .{ .id = "a", .state = "rendering", .title = "cut.mkv" } },
    .{ .render = .{ .id = "b", .state = "rendering", .host = "nas" } },
    .{ .setting = .{ .kind = .remote, .value = "on" } },
};

fn press(panel: *Panel, keys: []const u8) Action {
    return panel.next(.{ .typed = .of(keys) }, .{ .ms = 0 }, &test_rows);
}

fn expectText(expected: []const u8, panel: *const Panel, now: Now) !void {
    var buffer: [text_max_bytes]u8 = undefined;
    try std.testing.expectEqualStrings(expected, panel.text(&buffer, now, &test_rows));
}

test "Ctrl+C stops an idle daemon right away, a second one leaves it stopping" {
    var panel: Panel = .{};
    try std.testing.expectEqual(.stop, panel.next(.interrupt, .{ .ms = 0 }, &.{}));
    try std.testing.expectEqual(.none, panel.next(.none, .{ .ms = 1 }, &.{}));
    try std.testing.expectEqual(.leave, panel.next(.interrupt, .{ .ms = 2, .doing = .{ .is_rendering = true } }, &.{}));
}

test "Ctrl+C while rendering asks first, again if the last one was long ago" {
    const later = constants.attach_again_ms + 1;
    const rendering: status.Doing = .{ .is_rendering = true };
    var panel: Panel = .{};
    try std.testing.expectEqual(.none, panel.next(.interrupt, .{ .ms = 0, .doing = rendering }, &.{}));
    try expectText("Rendering, Ctrl+C again to stop it", &panel, .{ .ms = 1 });
    try std.testing.expect(!panel.isUrgent(.{ .ms = later }));
    try std.testing.expectEqual(.none, panel.next(.interrupt, .{ .ms = later, .doing = rendering }, &.{}));
    try std.testing.expectEqual(.stop, panel.next(.interrupt, .{ .ms = later + 1, .doing = rendering }, &.{}));
    try expectText("Stopping", &panel, .{ .ms = later + 1 });
}

test "a daemon that doesn't stop is given up on, one that nobody stopped never is" {
    var panel: Panel = .{};
    try std.testing.expect(!panel.isStuck(constants.attach_stop_ms * 2));
    try std.testing.expectEqual(.stop, panel.next(.interrupt, .{ .ms = 5 }, &.{}));
    try std.testing.expect(!panel.isStuck(5 + constants.attach_stop_ms));
    try std.testing.expect(panel.isStuck(6 + constants.attach_stop_ms));
}

test "q leaves also while it stops, other keys do nothing then" {
    var panel: Panel = .{ .stopping_ms = 0 };
    for ("pPcayd") |key| try std.testing.expectEqual(.none, press(&panel, &.{key}));
    try std.testing.expectEqual(.detach, press(&panel, "q"));
}

test "p pauses and resumes, a render for another machine asks first" {
    const guest: status.Doing = .{ .is_rendering = true, .has_guest = true };
    var panel: Panel = .{};
    try std.testing.expectEqual(Action{ .pause = .on }, press(&panel, "p"));
    for ([_]pausing.Mode{ .on, .when_done }) |mode| {
        try std.testing.expectEqual(Action{ .pause = .off }, panel.next(.{ .typed = .of("p") }, .{ .ms = 0, .doing = .{ .has_guest = true, .pause = mode } }, &.{}));
    }
    for ([_][]const u8{ "c", "w", "\x1b" }, [_]Action{ .{ .pause = .on }, .{ .pause = .when_done }, .none }) |key, action| {
        try std.testing.expectEqual(.none, panel.next(.{ .typed = .of("p") }, .{ .ms = 0, .doing = guest }, &.{}));
        try expectText("Rendering for another machine, c cancel it, w wait for it, Esc back", &panel, .{ .ms = 0 });
        try std.testing.expectEqual(.none, press(&panel, "P"));
        try std.testing.expectEqual(action, press(&panel, key));
        try std.testing.expect(panel.question == .none);
    }
    try std.testing.expectEqual(Action{ .pause_queue = true }, press(&panel, "P"));
    try std.testing.expectEqual(Action{ .pause_queue = false }, panel.next(.{ .typed = .of("P") }, .{ .ms = 0, .doing = .{ .is_queue_paused = true } }, &.{}));
}

test "the keys fit in 80 columns whatever is paused" {
    const panel: Panel = .{};
    for (std.enums.values(pausing.Mode)) |mode| {
        for ([_]bool{ false, true }) |queue| try std.testing.expect(panel.keysText(.{ .pause = mode, .is_queue_paused = queue }).len <= 80);
    }
}

test "the same row stays picked when others come and go" {
    var panel: Panel = .{};
    panel.settle(test_rows[4..]);
    panel.settle(&test_rows);
    try std.testing.expectEqual(0, panel.cursor);
    _ = press(&panel, "jjj");
    _ = press(&panel, "k");
    try std.testing.expectEqual(2, panel.cursor);
    panel.settle(test_rows[1..]);
    try std.testing.expectEqual(1, panel.cursor);
    // It is gone, the next one took its place.
    panel.settle(test_rows[3..]);
    try std.testing.expectEqual(1, panel.cursor);
    panel.settle(&test_rows);
    try std.testing.expectEqual(4, panel.cursor);
    _ = press(&panel, "\x1b[B");
    try std.testing.expectEqual(0, panel.cursor);
    _ = press(&panel, "k");
    try std.testing.expectEqual(4, panel.cursor);
    panel.settle(&.{});
    try std.testing.expectEqual(.none, panel.next(.{ .typed = .of("\r") }, .{ .ms = 0 }, &.{}));
}

test "Enter switches devices and settings and pauses a render, others' renders stay theirs" {
    var panel: Panel = .{};
    panel.settle(&test_rows);
    const off = press(&panel, "\r").turn;
    try std.testing.expectEqualStrings("desk", off.name);
    try std.testing.expect(!off.on);
    _ = press(&panel, "j");
    try std.testing.expect(press(&panel, "\t").turn.on);
    _ = press(&panel, "j");
    try std.testing.expect(press(&panel, "\r").pause_render.paused);
    _ = press(&panel, "j");
    try std.testing.expectEqual(.none, press(&panel, "\r"));
    try expectText("Only nas can pause or cancel it", &panel, .{ .ms = 0 });
    _ = press(&panel, "j");
    try std.testing.expectEqual(.remote, press(&panel, "\r").change.kind);
    // Nothing changes that isn't shown.
    _ = press(&panel, "l");
    try std.testing.expectEqual(.none, press(&panel, "\r"));
}

test "d asks before it removes a device or cancels a render, about the one it was pressed on" {
    var panel: Panel = .{};
    panel.settle(&test_rows);
    _ = press(&panel, "d");
    try expectText("Remove and unpair desk? y/n", &panel, .{ .ms = 0 });
    try std.testing.expectEqual(.none, press(&panel, "n"));
    try std.testing.expect(panel.question == .none);
    _ = press(&panel, "d");
    panel.settle(test_rows[1..]);
    try std.testing.expectEqualStrings("desk", press(&panel, "y").remove);
    panel.has_moved = true;
    panel.settle(&test_rows);
    panel.pick(&test_rows, 1);
    _ = press(&panel, "d");
    try std.testing.expect(panel.question == .none);
    panel.pick(&test_rows, 2);
    _ = press(&panel, "d");
    try expectText("Cancel this render? y/n  cut.mkv", &panel, .{ .ms = 0 });
    try std.testing.expectEqualStrings("a", press(&panel, "\r").cancel);
    // Ctrl+C only takes the question back.
    _ = press(&panel, "d");
    try std.testing.expectEqual(.none, panel.next(.interrupt, .{ .ms = 0 }, &test_rows));
    try std.testing.expect(panel.question == .none);
}

test "y and n answer a machine that wants to pair, and only then" {
    var panel: Panel = .{};
    var now: Now = .{ .ms = 0, .pairing = .{ .request = .{ .id = @splat('a'), .number = "123456".*, .name = .of("desk"), .is_answered = false, .seconds_left = 100 } } };
    try expectText("Does desk show 123456 too? y accept, n refuse (100 s left)", &panel, now);
    try std.testing.expectEqual(Action{ .answer = true }, panel.next(.{ .typed = .of("y") }, now, &test_rows));
    now.pairing.request.is_answered = true;
    try expectText("Accepted, waiting for its yes, n refuse (100 s left)", &panel, now);
    try std.testing.expectEqual(Action{ .answer = false }, panel.next(.{ .typed = .of("n") }, now, &test_rows));
    try std.testing.expectEqual(.none, press(&panel, "y"));
    now.pairing = .{ .code = .{ .digits = "654321".*, .seconds_left = 118 } };
    try expectText("Pairing code: 654321 (valid for 118 s)", &panel, now);
}

test "a types an address and a code, keys are text then and Ctrl+C only cancels" {
    var panel: Panel = .{};
    _ = press(&panel, "a");
    for ("dpq") |key| try std.testing.expectEqual(.none, press(&panel, &.{key}));
    try expectText("Address of the device, Esc cancel: dpq", &panel, .{ .ms = 0 });
    try std.testing.expectEqual(.none, panel.next(.interrupt, .{ .ms = 0 }, &.{}));
    try std.testing.expect(panel.question == .none);

    _ = press(&panel, "a");
    _ = press(&panel, "desk\n");
    try std.testing.expectEqual(.add, press(&panel, "123456\n"));
    try std.testing.expectEqualStrings("desk", panel.prompt.address());
    try expectText("Adding it", &panel, .{ .ms = 0 });
    // Not another one before that is done, its address is still needed.
    _ = press(&panel, "a");
    try std.testing.expectEqualStrings("desk", panel.prompt.address());
    try expectText("Still adding the last one", &panel, .{ .ms = 0 });
}
