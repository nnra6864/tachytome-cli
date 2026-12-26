//! Asks for the address and the code of a device on the bottom line of the attached terminal.

const std = @import("std");
const constants = @import("constants.zig");

const AddPrompt = @This();
const control = std.ascii.control_code;

/// How much of a long address is shown, its end.
const shown_max_bytes = 40;

/// Room for the longest line `text` makes.
pub const text_max_bytes = 128;

/// What a key press led to.
pub const Outcome = enum { typing, cancelled, done };

address_buffer: [constants.address_max_bytes]u8 = undefined,
address_length: usize = 0,
code_buffer: [constants.pair_code_digits]u8 = undefined,
code_length: usize = 0,
has_address: bool = false,

pub fn address(prompt: *const AddPrompt) []const u8 {
    return prompt.address_buffer[0..prompt.address_length];
}

pub fn code(prompt: *const AddPrompt) []const u8 {
    return prompt.code_buffer[0..prompt.code_length];
}

/// Takes what one read of the terminal gave, a key or a paste. `done` once both are there.
pub fn take(prompt: *AddPrompt, typed: []const u8) Outcome {
    if (typed.len > 0 and typed[0] == control.esc) return if (typed.len == 1) .cancelled else .typing;
    for (typed) |char| switch (char) {
        '\r', '\n' => {
            if (prompt.has_address) return if (prompt.code_length == constants.pair_code_digits) .done else .typing;
            prompt.has_address = prompt.address_length > 0;
            // The rest of a paste is no code.
            return .typing;
        },
        control.del, control.bs => prompt.length().* -|= 1,
        control.nak => prompt.length().* = 0,
        else => prompt.add(char),
    };
    return .typing;
}

fn length(prompt: *AddPrompt) *usize {
    return if (prompt.has_address) &prompt.code_length else &prompt.address_length;
}

fn add(prompt: *AddPrompt, char: u8) void {
    const fits = if (prompt.has_address) std.ascii.isDigit(char) else std.ascii.isPrint(char) and char != ' ';
    const buffer: []u8 = if (prompt.has_address) &prompt.code_buffer else &prompt.address_buffer;
    const len = prompt.length();
    if (!fits or len.* == buffer.len) return;
    buffer[len.*] = char;
    len.* += 1;
}

/// The line to show, in `buffer`.
pub fn text(prompt: *const AddPrompt, buffer: *[text_max_bytes]u8) []const u8 {
    const whole = prompt.address();
    const end = whole[whole.len -| shown_max_bytes..];
    const printed = if (prompt.has_address)
        std.fmt.bufPrint(buffer, "Code {s} shows, Esc cancel: {s}", .{ end, prompt.code() })
    else
        std.fmt.bufPrint(buffer, "Address of the device, Esc cancel: {s}", .{end});
    return printed catch unreachable; // `text_max_bytes` has room for both.
}

test "an address and a code are typed, pasted and corrected" {
    var prompt: AddPrompt = .{};
    var buffer: [text_max_bytes]u8 = undefined;
    try std.testing.expectEqual(.typing, prompt.take("\n"));
    try std.testing.expect(!prompt.has_address);
    try std.testing.expectEqual(.typing, prompt.take("wrong"));
    try std.testing.expectEqual(.typing, prompt.take("\x15"));
    try std.testing.expectEqual(.typing, prompt.take(" laptop.lann"));
    try std.testing.expectEqual(.typing, prompt.take("\x7f"));
    try std.testing.expectEqual(.typing, prompt.take("\x1b[D"));
    try std.testing.expectEqualStrings("Address of the device, Esc cancel: laptop.lan", prompt.text(&buffer));
    try std.testing.expectEqual(.typing, prompt.take("\r"));
    try std.testing.expectEqual(.typing, prompt.take("123"));
    try std.testing.expectEqual(.typing, prompt.take("\n"));
    try std.testing.expectEqual(.typing, prompt.take("x 4567"));
    try std.testing.expectEqualStrings("Code laptop.lan shows, Esc cancel: 123456", prompt.text(&buffer));
    try std.testing.expectEqual(.done, prompt.take("\n"));
    try std.testing.expectEqualStrings("laptop.lan", prompt.address());
    try std.testing.expectEqualStrings("123456", prompt.code());
}

test "Esc cancels, and nothing typed is too long" {
    var prompt: AddPrompt = .{};
    var buffer: [text_max_bytes]u8 = undefined;
    for (0..300) |_| _ = prompt.take("aa");
    try std.testing.expectEqual(constants.address_max_bytes, prompt.address().len);
    _ = prompt.text(&buffer);
    _ = prompt.take("\n");
    _ = prompt.take("1234567890");
    _ = prompt.text(&buffer);
    try std.testing.expectEqual(.cancelled, prompt.take("\x1b"));
}
