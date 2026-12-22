//! Asks in the terminal to let the daemon's port through ufw or firewalld (see "Firewall" in doc/DESIGN.md).
//! Tachytome asks the same in mpv, the rule and the record are the ones of its `src/firewall.lua`.

const std = @import("std");
const builtin = @import("builtin");
const atomic_file = @import("atomic_file.zig");
const constants = @import("constants.zig");
const Pairing = @import("Pairing.zig");

const Io = std.Io;

const Tool = enum { ufw, firewalld };
const Answer = enum { yes, no, never };

const ufw_conf_path = "/etc/ufw/ufw.conf";
const ufw_profile_path = "/etc/ufw/applications.d/tachytome";
const file_max_bytes = 16 * 1024;
const script_max_bytes = 512;
const never_record = "never\n";

/// Asks when a firewall is on, has no rule from Tachytome yet, and someone sits at the terminal.
/// `daemon_dir` is `daemon/` in Tachytome's state dir. A rule that can't be added only prints how to add it.
pub fn offer(io: Io, gpa: std.mem.Allocator, daemon_dir: Io.Dir, port_text: ?[]const u8) !void {
    if (builtin.os.tag != .linux) return;
    if (!try Io.File.stdin().isTty(io) or !try Io.File.stdout().isTty(io)) return;
    const tool = active(io, gpa) orelse return;
    var state = try daemon_dir.openDir(io, "..", .{});
    defer state.close(io);
    var record_buf: [64]u8 = undefined;
    const record: ?[]const u8 = state.readFile(io, constants.firewall_name, &record_buf) catch null;
    if (isSettled(tool, record, exists(io, ufw_profile_path))) return;

    const port = findPort(io, gpa, daemon_dir, port_text);
    var buf: [script_max_bytes + 256]u8 = undefined;
    try say(io, try std.fmt.bufPrint(&buf, "Let port {d} through {t}? Only needed if this machine renders for others. (y/n, never to not ask again)\n", .{ port, tool }));
    switch (try readAnswer(io)) {
        .no => return,
        .never => return atomic_file.write(io, state, constants.firewall_name, never_record),
        .yes => {},
    }
    var script_buf: [script_max_bytes]u8 = undefined;
    const command = try script(&script_buf, tool, port);
    if (!runAsRoot(io, command)) {
        return say(io, try std.fmt.bufPrint(&buf, "The firewall wasn't changed, let it through with:\nsudo sh -c '{s}'\n", .{command}));
    }
    var new_buf: [64]u8 = undefined;
    try atomic_file.write(io, state, constants.firewall_name, try std.fmt.bufPrint(&new_buf, "{t} {d}\n", .{ tool, port }));
    try say(io, try std.fmt.bufPrint(&buf, "{t} lets port {d} through\n", .{ tool, port }));
}

/// Whether there is nothing to ask: the rule is there, or the user said never.
fn isSettled(tool: Tool, record: ?[]const u8, has_ufw_profile: bool) bool {
    if (record) |text| if (std.mem.eql(u8, text, never_record)) return true;
    return switch (tool) {
        .ufw => has_ufw_profile,
        .firewalld => record != null,
    };
}

/// The port the daemon last said it has, else the one it would take. `port_text` is `constants.port_env`'s value.
fn findPort(io: Io, gpa: std.mem.Allocator, daemon_dir: Io.Dir, port_text: ?[]const u8) u16 {
    const wanted = Pairing.portFrom(port_text);
    const text = daemon_dir.readFileAlloc(io, constants.status_name, gpa, .limited(file_max_bytes)) catch return wanted;
    defer gpa.free(text);
    const Status = struct { port: u16 };
    var parsed = std.json.parseFromSlice(Status, gpa, text, .{ .ignore_unknown_fields = true }) catch return wanted;
    defer parsed.deinit();
    return if (parsed.value.port == 0) wanted else parsed.value.port;
}

fn active(io: Io, gpa: std.mem.Allocator) ?Tool {
    if (Io.Dir.cwd().readFileAlloc(io, ufw_conf_path, gpa, .limited(file_max_bytes))) |text| {
        defer gpa.free(text);
        if (isUfwOn(text)) return .ufw;
    } else |_| {} // not installed
    const result = std.process.run(gpa, io, .{ .argv = &.{ "systemctl", "is-active", "firewalld" } }) catch return null;
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);
    return if (result.term.success()) .firewalld else null;
}

fn isUfwOn(conf: []const u8) bool {
    var lines = std.mem.tokenizeAny(u8, conf, "\r\n");
    while (lines.next()) |line| {
        const value = std.mem.cutPrefix(u8, std.mem.trim(u8, line, " \t"), "ENABLED=") orelse continue;
        return std.mem.startsWith(u8, std.mem.trimStart(u8, value, "\"'"), "yes");
    }
    return false;
}

/// The same commands as Tachytome's, its uninstaller removes what they add.
fn script(buf: []u8, tool: Tool, port: u16) ![]const u8 {
    return switch (tool) {
        .ufw => std.fmt.bufPrint(buf, "printf \"%s\\n\" \"[tachytome]\" \"title=Tachytome\" \"description=Renders for paired machines\" \"ports={d}/tcp\" > " ++ ufw_profile_path ++ " && ufw allow tachytome", .{port}),
        .firewalld => std.fmt.bufPrint(buf, "firewall-cmd --permanent --new-service=tachytome; firewall-cmd --permanent --service=tachytome --add-port={d}/tcp && firewall-cmd --permanent --add-service=tachytome && firewall-cmd --add-port={d}/tcp", .{ port, port }),
    };
}

/// False when it failed, or there is no sudo. sudo asks for the password on this terminal.
fn runAsRoot(io: Io, command: []const u8) bool {
    const as_root = [_][]const u8{ "sudo", "sh", "-c", command };
    const argv: []const []const u8 = if (std.os.linux.geteuid() == 0) as_root[1..] else &as_root;
    var child = std.process.spawn(io, .{ .argv = argv }) catch return false;
    const term = child.wait(io) catch return false;
    return term.success();
}

fn readAnswer(io: Io) !Answer {
    var buffer: [128]u8 = undefined;
    var reader = Io.File.stdin().readerStreaming(io, &buffer);
    while (true) {
        // Closed input or a line too long to be an answer changes nothing.
        const line = (reader.interface.takeDelimiter('\n') catch return .no) orelse return .no;
        if (parseAnswer(line)) |answer| return answer;
        try say(io, "y, n or never?\n");
    }
}

fn parseAnswer(line: []const u8) ?Answer {
    const text = std.mem.trim(u8, line, " \t\r");
    if (std.ascii.eqlIgnoreCase(text, "y") or std.ascii.eqlIgnoreCase(text, "yes")) return .yes;
    if (std.ascii.eqlIgnoreCase(text, "n") or std.ascii.eqlIgnoreCase(text, "no")) return .no;
    if (std.ascii.eqlIgnoreCase(text, "never")) return .never;
    return null;
}

fn exists(io: Io, path: []const u8) bool {
    Io.Dir.accessAbsolute(io, path, .{}) catch return false;
    return true;
}

fn say(io: Io, text: []const u8) !void {
    try Io.File.stdout().writeStreamingAll(io, text);
}

test "ufw is on only when its config says so outside a comment" {
    try std.testing.expect(isUfwOn("# ENABLED=no\nENABLED=yes\nLOGLEVEL=low\n"));
    try std.testing.expect(isUfwOn("ENABLED=\"yes\"\n"));
    try std.testing.expect(!isUfwOn("#ENABLED=yes\nENABLED=no\n"));
    try std.testing.expect(!isUfwOn(""));
}

test "a rule that is there or a never isn't asked about again" {
    try std.testing.expect(!isSettled(.ufw, null, false));
    try std.testing.expect(isSettled(.ufw, null, true));
    // The rule was removed by hand, so it is needed again.
    try std.testing.expect(!isSettled(.ufw, "ufw 23800\n", false));
    try std.testing.expect(!isSettled(.firewalld, null, false));
    try std.testing.expect(isSettled(.firewalld, "firewalld 23800\n", false));
    try std.testing.expect(isSettled(.ufw, never_record, false));
    try std.testing.expect(isSettled(.firewalld, never_record, false));
}

test "the commands are the ones Tachytome runs" {
    var buf: [script_max_bytes]u8 = undefined;
    try std.testing.expectEqualStrings(
        "printf \"%s\\n\" \"[tachytome]\" \"title=Tachytome\" \"description=Renders for paired machines\" \"ports=23800/tcp\" > /etc/ufw/applications.d/tachytome && ufw allow tachytome",
        try script(&buf, .ufw, constants.default_port),
    );
    try std.testing.expectEqualStrings(
        "firewall-cmd --permanent --new-service=tachytome; firewall-cmd --permanent --service=tachytome --add-port=65535/tcp && firewall-cmd --permanent --add-service=tachytome && firewall-cmd --add-port=65535/tcp",
        try script(&buf, .firewalld, 65535),
    );
}

test "the port is the running daemon's, else the one it would take" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try std.testing.expectEqual(constants.default_port, findPort(io, gpa, tmp.dir, null));
    try std.testing.expectEqual(23900, findPort(io, gpa, tmp.dir, "23900"));
    try std.testing.expectEqual(constants.default_port, findPort(io, gpa, tmp.dir, "nope"));
    try tmp.dir.writeFile(io, .{ .sub_path = constants.status_name, .data = "{\"version\":1,\"pid\":1,\"port\":23901,\"beat\":5}\n" });
    try std.testing.expectEqual(23901, findPort(io, gpa, tmp.dir, "23900"));
}

test "only y, n and never are answers" {
    try std.testing.expectEqual(.yes, parseAnswer("Y\r"));
    try std.testing.expectEqual(.no, parseAnswer(" no "));
    try std.testing.expectEqual(.never, parseAnswer("never"));
    try std.testing.expectEqual(null, parseAnswer(""));
    try std.testing.expectEqual(null, parseAnswer("123456"));
}
