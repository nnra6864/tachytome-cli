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
const console_input_name = std.unicode.utf8ToUtf16LeStringLiteral("CONIN$");
const window_title = std.unicode.utf8ToUtf16LeStringLiteral("Tachytome");
const enable_processed_input: u32 = 0x1;
const enable_processed_output: u32 = 0x1;
const enable_escape_sequences: u32 = 0x4;
const utf8_code_page: u32 = 65001;
const console_output_name = std.unicode.utf8ToUtf16LeStringLiteral("CONOUT$");

extern "kernel32" fn AttachConsole(process_id: u32) callconv(.winapi) c_int;
extern "kernel32" fn FreeConsole() callconv(.winapi) c_int;
extern "kernel32" fn AllocConsole() callconv(.winapi) c_int;
extern "kernel32" fn SetConsoleTitleW(title: [*:0]const u16) callconv(.winapi) c_int;
extern "kernel32" fn SetConsoleMode(handle: windows.HANDLE, mode: u32) callconv(.winapi) c_int;
extern "kernel32" fn SetConsoleOutputCP(code_page: u32) callconv(.winapi) c_int;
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
    const console = openConsole(console_output_name) orelse return;
    if (!isSet(params.hStdOutput)) params.hStdOutput = console;
    if (!isSet(params.hStdError)) params.hStdError = console;
}

/// Opens a console window for stdout and stderr and returns its keyboard. Null when a console didn't start this,
/// e.g. Explorer or autostart did, or when the output already leads somewhere.
pub fn openWindow() ?windows.HANDLE {
    if (!is_windows) return null;
    const params = windows.peb().ProcessParameters;
    if (isSet(params.hStdOutput) or isSet(params.hStdError)) return null;
    if (AttachConsole(attach_parent_process) == 0) return null;
    _ = FreeConsole();
    if (AllocConsole() == 0) return null;
    return takeWindow(params) orelse {
        _ = FreeConsole();
        return null;
    };
}

fn takeWindow(params: *windows.RTL_USER_PROCESS_PARAMETERS) ?windows.HANDLE {
    _ = SetConsoleTitleW(window_title);
    _ = SetConsoleOutputCP(utf8_code_page);
    const output = openConsole(console_output_name) orelse return null;
    const input = openConsole(console_input_name) orelse return null;
    // Ctrl+C as an event, without line input and echo.
    if (SetConsoleMode(input, enable_processed_input) == 0) return null;
    // Windows before 10 can't, the daemon runs without a window there.
    if (SetConsoleMode(output, enable_processed_output | enable_escape_sequences) == 0) return null;
    params.hStdOutput = output;
    params.hStdError = output;
    return input;
}

fn openConsole(name: [*:0]const u16) ?windows.HANDLE {
    const handle = CreateFileW(name, generic_read | generic_write, file_share_read | file_share_write, null, open_existing, 0, null);
    return if (handle == windows.INVALID_HANDLE_VALUE) null else handle;
}

fn isSet(handle: anytype) bool {
    const h: ?windows.HANDLE = handle;
    return h != null and h != windows.INVALID_HANDLE_VALUE;
}
