//! tachytome, the daemon that renders Tachytome's cuts on other devices.

const std = @import("std");
const attach = @import("attach.zig");
const cli = @import("cli.zig");
const console = @import("console.zig");
const daemon = @import("daemon.zig");
const device_command = @import("device_command.zig");
const log = @import("log.zig");
const pair_command = @import("pair_command.zig");
const render_command = @import("render_command.zig");
const set_command = @import("set_command.zig");
const switch_command = @import("switch_command.zig");
const Terminal = @import("Terminal.zig");
const update_command = @import("update_command.zig");
const version = @import("version.zig");

/// Runs what the command line asks for, see `cli.parse`.
pub fn main(init: std.process.Init) !u8 {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    switch (cli.parse(args[1..])) {
        .usage => {
            console.attachParent();
            try std.Io.File.stderr().writeStreamingAll(init.io, cli.usage_text);
            return cli.usage_exit_code;
        },
        .pair => {
            console.attachParent();
            log.init(init.io, true);
            return pair_command.run(init) catch |e| {
                log.err("cannot pair: {t}", .{e});
                return 1;
            };
        },
        .@"switch" => |wish| {
            console.attachParent();
            log.init(init.io, true);
            return switch_command.run(init, wish) catch |e| {
                log.err("cannot do that: {t}", .{e});
                return 1;
            };
        },
        .devices => |wish| {
            console.attachParent();
            log.init(init.io, true);
            return device_command.run(init, wish) catch |e| {
                log.err("cannot do that: {t}", .{e});
                return 1;
            };
        },
        .set => |wish| {
            console.attachParent();
            log.init(init.io, true);
            return set_command.run(init, wish) catch |e| {
                log.err("cannot do that: {t}", .{e});
                return 1;
            };
        },
        .render => |render_args| {
            console.attachParent();
            log.init(init.io, true);
            return render_command.run(init, render_args) catch |e| {
                log.err("cannot render: {t}", .{e});
                return 1;
            };
        },
        .update => |address| {
            console.attachParent();
            log.init(init.io, true);
            return update_command.run(init, address) catch |e| {
                log.err("cannot update: {t}", .{e});
                return 1;
            };
        },
        .version => {
            console.attachParent();
            try std.Io.File.stdout().writeStreamingAll(init.io, version.current ++ "\n");
            return 0;
        },
        .daemon => |options| {
            log.init(init.io, !options.exit_when_idle);
            if (!options.exit_when_idle) {
                if (attached(init)) |code| return code;
            }
            return daemon.run(init, options) catch |e| {
                log.err("cannot start: {t}", .{e});
                return 1;
            };
        },
    }
}

/// The exit code of `tachytome` in a terminal, null when the daemon has to run right here.
fn attached(init: std.process.Init) ?u8 {
    const terminal = (Terminal.open(init.io) catch null) orelse return null;
    defer terminal.close();
    return attach.run(init, &terminal) catch |e| {
        log.err("cannot attach: {t}", .{e});
        return 1;
    };
}

test {
    std.testing.refAllDecls(@import("Ask.zig"));
    std.testing.refAllDecls(@import("asking.zig"));
    std.testing.refAllDecls(@import("atomic_file.zig"));
    std.testing.refAllDecls(@import("attach.zig"));
    std.testing.refAllDecls(@import("Canvas.zig"));
    std.testing.refAllDecls(@import("Capabilities.zig"));
    std.testing.refAllDecls(@import("Channel.zig"));
    std.testing.refAllDecls(@import("cli.zig"));
    std.testing.refAllDecls(@import("Clients.zig"));
    std.testing.refAllDecls(@import("command.zig"));
    std.testing.refAllDecls(@import("console.zig"));
    std.testing.refAllDecls(@import("constants.zig"));
    std.testing.refAllDecls(@import("CPace.zig"));
    std.testing.refAllDecls(@import("Cuts.zig"));
    std.testing.refAllDecls(@import("Cutter.zig"));
    std.testing.refAllDecls(@import("daemon.zig"));
    std.testing.refAllDecls(@import("deadline.zig"));
    std.testing.refAllDecls(@import("device_command.zig"));
    std.testing.refAllDecls(@import("device_list.zig"));
    std.testing.refAllDecls(@import("device_status.zig"));
    std.testing.refAllDecls(@import("Devices.zig"));
    std.testing.refAllDecls(@import("dispatch.zig"));
    std.testing.refAllDecls(@import("Engine.zig"));
    std.testing.refAllDecls(@import("Errand.zig"));
    std.testing.refAllDecls(@import("errands.zig"));
    std.testing.refAllDecls(@import("farm.zig"));
    std.testing.refAllDecls(@import("ffmpeg_output.zig"));
    std.testing.refAllDecls(@import("fields.zig"));
    std.testing.refAllDecls(@import("file_key.zig"));
    std.testing.refAllDecls(@import("Finish.zig"));
    std.testing.refAllDecls(@import("Finisher.zig"));
    std.testing.refAllDecls(@import("firewall.zig"));
    std.testing.refAllDecls(@import("Forge.zig"));
    std.testing.refAllDecls(@import("Guest.zig"));
    std.testing.refAllDecls(@import("GuestList.zig"));
    std.testing.refAllDecls(@import("Guests.zig"));
    std.testing.refAllDecls(@import("Hosts.zig"));
    std.testing.refAllDecls(@import("Hub.zig"));
    std.testing.refAllDecls(@import("Idle.zig"));
    std.testing.refAllDecls(@import("inbox.zig"));
    std.testing.refAllDecls(@import("Incoming.zig"));
    std.testing.refAllDecls(@import("Job.zig"));
    std.testing.refAllDecls(@import("job_file.zig"));
    std.testing.refAllDecls(@import("keys.zig"));
    std.testing.refAllDecls(@import("Link.zig"));
    std.testing.refAllDecls(@import("Links.zig"));
    std.testing.refAllDecls(@import("Listener.zig"));
    std.testing.refAllDecls(@import("Local.zig"));
    std.testing.refAllDecls(@import("log.zig"));
    std.testing.refAllDecls(@import("LogTail.zig"));
    std.testing.refAllDecls(@import("Lua.zig"));
    std.testing.refAllDecls(@import("Machine.zig"));
    std.testing.refAllDecls(@import("made_files.zig"));
    std.testing.refAllDecls(@import("Noise.zig"));
    std.testing.refAllDecls(@import("options.zig"));
    std.testing.refAllDecls(@import("os_process.zig"));
    std.testing.refAllDecls(@import("Outgoing.zig"));
    std.testing.refAllDecls(@import("Overview.zig"));
    std.testing.refAllDecls(@import("own_name.zig"));
    std.testing.refAllDecls(@import("pair_command.zig"));
    std.testing.refAllDecls(@import("Pairer.zig"));
    std.testing.refAllDecls(@import("Pairing.zig"));
    std.testing.refAllDecls(@import("pairing.zig"));
    std.testing.refAllDecls(@import("pairing_file.zig"));
    std.testing.refAllDecls(@import("Panel.zig"));
    std.testing.refAllDecls(@import("panel_view.zig"));
    std.testing.refAllDecls(@import("pausing.zig"));
    std.testing.refAllDecls(@import("peer_id.zig"));
    std.testing.refAllDecls(@import("Pending.zig"));
    std.testing.refAllDecls(@import("placing.zig"));
    std.testing.refAllDecls(@import("portable.zig"));
    std.testing.refAllDecls(@import("probe.zig"));
    std.testing.refAllDecls(@import("Prober.zig"));
    std.testing.refAllDecls(@import("Progress.zig"));
    std.testing.refAllDecls(@import("Queue.zig"));
    std.testing.refAllDecls(@import("recovery.zig"));
    std.testing.refAllDecls(@import("Render.zig"));
    std.testing.refAllDecls(@import("render_command.zig"));
    std.testing.refAllDecls(@import("request.zig"));
    std.testing.refAllDecls(@import("run_command.zig"));
    std.testing.refAllDecls(@import("schedule.zig"));
    std.testing.refAllDecls(@import("Script.zig"));
    std.testing.refAllDecls(@import("Session.zig"));
    std.testing.refAllDecls(@import("set_command.zig"));
    std.testing.refAllDecls(@import("signals.zig"));
    std.testing.refAllDecls(@import("source.zig"));
    std.testing.refAllDecls(@import("state_dir.zig"));
    std.testing.refAllDecls(@import("stats.zig"));
    std.testing.refAllDecls(@import("status.zig"));
    std.testing.refAllDecls(@import("StderrTail.zig"));
    std.testing.refAllDecls(@import("switch_command.zig"));
    std.testing.refAllDecls(@import("switch_file.zig"));
    std.testing.refAllDecls(@import("tcp.zig"));
    std.testing.refAllDecls(@import("Terminal.zig"));
    std.testing.refAllDecls(@import("test_util.zig"));
    std.testing.refAllDecls(@import("Trash.zig"));
    std.testing.refAllDecls(@import("trashing.zig"));
    std.testing.refAllDecls(@import("update_command.zig"));
    std.testing.refAllDecls(@import("usage.zig"));
    std.testing.refAllDecls(@import("version.zig"));
    std.testing.refAllDecls(@import("Window.zig"));
    std.testing.refAllDecls(@import("wire.zig"));
}
