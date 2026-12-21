//! tachytome, the daemon that renders Tachytome's cuts on other devices.

const std = @import("std");
const daemon = @import("daemon.zig");
const log = @import("log.zig");

const usage = "usage: tachytome (takes no arguments, starts the daemon)\n";
const usage_exit_code = 2;

/// With no arguments runs the daemon, with any argument prints the usage and exits 2.
pub fn main(init: std.process.Init) !u8 {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len > 1) {
        try std.Io.File.stderr().writeStreamingAll(init.io, usage);
        return usage_exit_code;
    }
    log.init(init.io);
    return daemon.run(init) catch |e| {
        log.err("cannot start: {t}", .{e});
        return 1;
    };
}

test {
    std.testing.refAllDecls(@import("constants.zig"));
    std.testing.refAllDecls(@import("daemon.zig"));
    std.testing.refAllDecls(@import("log.zig"));
    std.testing.refAllDecls(@import("signals.zig"));
    std.testing.refAllDecls(@import("state_dir.zig"));
    std.testing.refAllDecls(@import("status.zig"));
}
