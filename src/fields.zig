//! Typed access to fields of parsed JSON objects, naming the field that was wrong.

const std = @import("std");

const Value = std.json.Value;
const ObjectMap = std.json.ObjectMap;

/// Why a field could not be read.
pub const Error = error{ MissingField, WrongType, OutOfMemory };

/// Holds the name of the field that made a parse fail.
pub const Diagnostic = struct {
    field: []const u8 = "",
    buf: [48]u8 = undefined,

    /// Keeps a cut copy of `text`, for text that does not outlive the parse.
    pub fn setCopy(diag: *Diagnostic, text: []const u8) void {
        const len = @min(text.len, diag.buf.len);
        @memcpy(diag.buf[0..len], text[0..len]);
        diag.field = diag.buf[0..len];
    }
};

/// Parse options for every document: numbers stay text so opaque values round trip exactly.
pub const parse_options: std.json.ParseOptions = .{ .parse_numbers = false, .allocate = .alloc_always };

/// The field `key`, or null when it is missing or `null`.
pub fn optional(obj: ObjectMap, key: []const u8) ?Value {
    const value = obj.get(key) orelse return null;
    return if (value == .null) null else value;
}

/// The field `key`, which must be there.
pub fn required(obj: ObjectMap, key: []const u8, diag: *Diagnostic) Error!Value {
    return optional(obj, key) orelse fail(diag, key, error.MissingField);
}

/// A required string field.
pub fn string(obj: ObjectMap, key: []const u8, diag: *Diagnostic) Error![]const u8 {
    return asString(try required(obj, key, diag), key, diag);
}

/// An optional string field.
pub fn optionalString(obj: ObjectMap, key: []const u8, diag: *Diagnostic) Error!?[]const u8 {
    const value = optional(obj, key) orelse return null;
    return try asString(value, key, diag);
}

/// A required object field.
pub fn object(obj: ObjectMap, key: []const u8, diag: *Diagnostic) Error!ObjectMap {
    const value = try required(obj, key, diag);
    return if (value == .object) value.object else fail(diag, key, error.WrongType);
}

/// A required array field.
pub fn array(obj: ObjectMap, key: []const u8, diag: *Diagnostic) Error![]const Value {
    const value = try required(obj, key, diag);
    return if (value == .array) value.array.items else fail(diag, key, error.WrongType);
}

/// A required boolean field.
pub fn boolean(obj: ObjectMap, key: []const u8, diag: *Diagnostic) Error!bool {
    return (try optionalBoolean(obj, key, diag)) orelse fail(diag, key, error.MissingField);
}

/// An optional boolean field.
pub fn optionalBoolean(obj: ObjectMap, key: []const u8, diag: *Diagnostic) Error!?bool {
    const value = optional(obj, key) orelse return null;
    return if (value == .bool) value.bool else fail(diag, key, error.WrongType);
}

/// A required whole number that fits `T`.
pub fn int(comptime T: type, obj: ObjectMap, key: []const u8, diag: *Diagnostic) Error!T {
    return (try optionalInt(T, obj, key, diag)) orelse fail(diag, key, error.MissingField);
}

/// An optional whole number that fits `T`.
pub fn optionalInt(comptime T: type, obj: ObjectMap, key: []const u8, diag: *Diagnostic) Error!?T {
    const value = optional(obj, key) orelse return null;
    return asInt(T, value) orelse fail(diag, key, error.WrongType);
}

/// `value` as a whole number that fits `T`, or null.
pub fn asInt(comptime T: type, value: Value) ?T {
    return switch (value) {
        .number_string => |text| std.fmt.parseInt(T, text, 10) catch null,
        .integer => |n| std.math.cast(T, n),
        else => null,
    };
}

/// An optional number, whole or not.
pub fn optionalNumber(obj: ObjectMap, key: []const u8, diag: *Diagnostic) Error!?f64 {
    const value = optional(obj, key) orelse return null;
    return asNumber(value) orelse fail(diag, key, error.WrongType);
}

/// `value` as a finite number, or null.
pub fn asNumber(value: Value) ?f64 {
    const number = switch (value) {
        .number_string => |text| std.fmt.parseFloat(f64, text) catch return null,
        .integer => |n| @as(f64, @floatFromInt(n)),
        .float => |n| n,
        else => return null,
    };
    return if (std.math.isFinite(number)) number else null;
}

/// Marks `key` as the failing field and returns `err`.
pub fn fail(diag: *Diagnostic, key: []const u8, err: Error) Error {
    diag.field = key;
    return err;
}

fn asString(value: Value, key: []const u8, diag: *Diagnostic) Error![]const u8 {
    return if (value == .string) value.string else fail(diag, key, error.WrongType);
}
