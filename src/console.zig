//! The Windows build has no console of its own, so `tachytome pair` and the usage text borrow the
//! console of the terminal that started them. Output that was redirected is left alone.

const std = @import("std");
const builtin = @import("builtin");

const windows = std.os.windows;
const is_windows = builtin.os.tag == .windows;

const attach_parent_process: u32 = 0xFFFFFFFF;
const generic_read: u32 = 0x80000000;
const generic_write: u32 = 0x40000000;
const file_share_read: u32 = 0x1;
const file_share_write: u32 = 0x2;
const open_existing: u32 = 3;
const console_output_name = std.unicode.utf8ToUtf16LeStringLiteral("CONOUT$");

extern "kernel32" fn AttachConsole(process_id: u32) callconv(.winapi) c_int;
extern "kernel32" fn CreateFileW(
    name: [*:0]const u16,
    access: u32,
    share: u32,
    security: ?*anyopaque,
    disposition: u32,
    flags: u32,
    template: ?windows.HANDLE,
) callconv(.winapi) windows.HANDLE;

/// Points stdout and stderr that lead nowhere at the parent's console, if it has one.
/// Does nothing on other systems.
pub fn attachParent() void {
    if (!is_windows) return;
    const params = windows.peb().ProcessParameters;
    if (isSet(params.hStdOutput) and isSet(params.hStdError)) return;
    if (AttachConsole(attach_parent_process) == 0) return;
    const console = CreateFileW(
        console_output_name,
        generic_read | generic_write,
        file_share_read | file_share_write,
        null,
        open_existing,
        0,
        null,
    );
    if (console == windows.INVALID_HANDLE_VALUE) return;
    if (!isSet(params.hStdOutput)) params.hStdOutput = console;
    if (!isSet(params.hStdError)) params.hStdError = console;
}

fn isSet(handle: anytype) bool {
    const h: ?windows.HANDLE = handle;
    return h != null and h != windows.INVALID_HANDLE_VALUE;
}
