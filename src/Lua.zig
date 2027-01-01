//! The few functions of Lua's C API that `Script` needs, from `vendor/lua`.
//!
//! Lua raises errors with `longjmp`, which skips `defer`. So a function Lua calls returns its errors as values,
//! and what Lua runs is always inside `call`.

const std = @import("std");

/// One Lua, for one thread at a time.
pub const State = opaque {
    /// A new one with its standard library.
    pub fn open() error{OutOfMemory}!*State {
        const lua = luaL_newstate() orelse return error.OutOfMemory;
        luaL_openlibs(lua);
        return lua;
    }

    /// Frees it and everything in it.
    pub fn close(lua: *State) void {
        lua_close(lua);
    }

    /// Compiles `source` and leaves it on the stack as a function. On an error its text is there.
    pub fn load(lua: *State, source: []const u8, name: [:0]const u8) bool {
        return luaL_loadbufferx(lua, source.ptr, source.len, name.ptr, "t") == 0;
    }

    /// Calls the function below its `args` arguments on the stack, leaves `results` or the text of the error.
    pub fn call(lua: *State, args: c_int, results: c_int) bool {
        return lua_pcallk(lua, args, results, 0, 0, null) == 0;
    }

    /// The string at `index`, valid while it is on the stack. Null for anything but strings and numbers.
    pub fn string(lua: *State, index: c_int) ?[]const u8 {
        var len: usize = 0;
        const ptr = lua_tolstring(lua, index, &len) orelse return null;
        return ptr[0..len];
    }

    /// The number at `index`, 0 for anything else.
    pub fn number(lua: *State, index: c_int) f64 {
        return lua_tonumberx(lua, index, null);
    }

    /// How many items the list at `index` has.
    pub fn length(lua: *State, index: c_int) usize {
        return lua_rawlen(lua, index);
    }

    /// Puts item `i` (from 1) of the list at `index` on the stack.
    pub fn pushItem(lua: *State, index: c_int, i: usize) void {
        lua_rawgeti(lua, index, @intCast(i));
    }

    /// Makes what is on top item `i` (from 1) of the list at `index`.
    pub fn setItem(lua: *State, index: c_int, i: usize) void {
        lua_rawseti(lua, index, @intCast(i));
    }

    /// Makes what is on top the field `name` of the table at `index`.
    pub fn setField(lua: *State, index: c_int, name: [:0]const u8) void {
        lua_setfield(lua, index, name.ptr);
    }

    /// Takes `count` items off the stack.
    pub fn pop(lua: *State, count: c_int) void {
        lua_settop(lua, -count - 1);
    }

    /// Puts an empty table on the stack.
    pub fn pushTable(lua: *State) void {
        lua_createtable(lua, 0, 0);
    }

    /// Puts a copy of `text` on the stack.
    pub fn pushString(lua: *State, text: []const u8) void {
        _ = lua_pushlstring(lua, text.ptr, text.len);
    }

    /// Puts a number on the stack.
    pub fn pushNumber(lua: *State, n: f64) void {
        lua_pushnumber(lua, n);
    }

    /// Puts a boolean on the stack.
    pub fn pushBoolean(lua: *State, b: bool) void {
        lua_pushboolean(lua, @intFromBool(b));
    }

    /// Puts nil on the stack.
    pub fn pushNil(lua: *State) void {
        lua_pushnil(lua);
    }

    /// Puts `function` on the stack, which gets `context` with `contextOf`.
    pub fn pushFunction(lua: *State, function: Function, context: *anyopaque) void {
        lua_pushlightuserdata(lua, context);
        lua_pushcclosure(lua, function, 1);
    }

    /// The context of the function that is running.
    pub fn contextOf(lua: *State, comptime T: type) *T {
        return @ptrCast(@alignCast(lua_touserdata(lua, first_upvalue).?));
    }
};

/// Returns how many of the items on top of the stack are its results.
pub const Function = *const fn (*State) callconv(.c) c_int;

// LUA_REGISTRYINDEX - 1, see lua_upvalueindex in lua.h.
const first_upvalue = -1_000_000 - 1000 - 1;

extern fn luaL_newstate() ?*State;
extern fn luaL_openlibs(lua: *State) void;
extern fn luaL_loadbufferx(lua: *State, source: [*]const u8, len: usize, name: [*:0]const u8, mode: ?[*:0]const u8) c_int;
extern fn lua_close(lua: *State) void;
extern fn lua_pcallk(lua: *State, args: c_int, results: c_int, handler: c_int, context: c_int, continuation: ?Function) c_int;
extern fn lua_tolstring(lua: *State, index: c_int, len: *usize) ?[*]const u8;
extern fn lua_tonumberx(lua: *State, index: c_int, is_number: ?*c_int) f64;
extern fn lua_rawlen(lua: *State, index: c_int) usize;
extern fn lua_rawgeti(lua: *State, index: c_int, i: c_int) void;
extern fn lua_rawseti(lua: *State, index: c_int, i: c_int) void;
extern fn lua_setfield(lua: *State, index: c_int, name: [*:0]const u8) void;
extern fn lua_settop(lua: *State, index: c_int) void;
extern fn lua_createtable(lua: *State, items: c_int, fields: c_int) void;
extern fn lua_pushlstring(lua: *State, text: [*]const u8, len: usize) ?[*]const u8;
extern fn lua_pushnumber(lua: *State, n: f64) void;
extern fn lua_pushboolean(lua: *State, b: c_int) void;
extern fn lua_pushnil(lua: *State) void;
extern fn lua_pushlightuserdata(lua: *State, pointer: *anyopaque) void;
extern fn lua_pushcclosure(lua: *State, function: Function, upvalues: c_int) void;
extern fn lua_touserdata(lua: *State, index: c_int) ?*anyopaque;

test "code runs and its errors come back as text" {
    const lua = try State.open();
    defer lua.close();
    try std.testing.expect(lua.load("local a = ... return a .. '!', pcall(error, 'inner')", "=test"));
    lua.pushString("hi");
    try std.testing.expect(lua.call(1, 2));
    try std.testing.expectEqualStrings("hi!", lua.string(-2).?);
    lua.pop(2);
    try std.testing.expect(lua.load("error('outer', 0)", "=test"));
    try std.testing.expect(!lua.call(0, 0));
    try std.testing.expectEqualStrings("outer", lua.string(-1).?);
    try std.testing.expect(!lua.load("not lua", "=test"));
}

test "a coroutine can wait inside a pcall" {
    const lua = try State.open();
    defer lua.close();
    try std.testing.expect(lua.load(
        \\local co = coroutine.create(function() return select(2, pcall(function() return coroutine.yield() + 1 end)) end)
        \\coroutine.resume(co)
        \\return select(2, coroutine.resume(co, 1))
    , "=test"));
    try std.testing.expect(lua.call(0, 1));
    try std.testing.expectEqual(2, lua.number(-1));
}
