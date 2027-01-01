-- Gives Tachytome's files what mpv gives them: `mp`, `mp.utils` and a script folder, which is inside the binary.
-- Gets the functions of src/Script.zig and the JSON of a request, returns the JSON of the answer.

local native, request_text, json_source = ...

local json    = assert(load(json_source, "@json.lua", "t"))()
local request = assert(json.decode(request_text))

local script_dir = "//tachytome"
local is_windows = package.config:sub(1, 1) == "\\"
local files      = { open = io.open, loadfile = loadfile }
local utils      = {}
local mp         = { msg = {} }
local props      = {}
local running    = {}
local ended      = {}

os.execute, os.exit, io.popen = nil, nil, nil

local function env(name)
    local val = os.getenv(name)
    return val ~= "" and val or nil
end

local function default_config()
    if env("MPV_HOME") then return env("MPV_HOME") end
    if is_windows then return (env("APPDATA") or "") .. "/mpv" end
    return (env("XDG_CONFIG_HOME") or (env("HOME") or "") .. "/.config") .. "/mpv"
end

local config_dir = request.config or default_config()
local options    = config_dir .. "/script-opts/tachytome"

-- The pack that ships with Tachytome, for somebody who never ran it in mpv.
local has_packs = native.stat(options .. "/packs") ~= nil

local function inside(path, folder)
    if path == folder then return "" end
    return path:sub(1, #folder + 1) == folder .. "/" and path:sub(#folder + 2) or nil
end

-- The name of a file in the binary, nil for one on the disk.
local function embedded(path)
    local name = inside(path, script_dir)
    if name or has_packs then return name end
    return inside(path, options .. "/packs") and "packs" .. path:sub(#options + #"/packs" + 1)
end

local function memory_file(data)
    local f, pos = {}, 1
    function f:read(what)
        if what and what:match("^%*?a") then
            local rest = data:sub(pos)
            pos = #data + 1
            return rest
        end
        if pos > #data then return nil end
        local stop = data:find("\n", pos, true) or #data + 1
        local line = data:sub(pos, stop - 1)
        pos = stop + 1
        return line
    end
    function f:lines() return function() return f:read() end end
    function f:close() return true end
    return f
end

function io.open(path, mode)
    local name = embedded(path)
    if not name then return files.open(path, mode) end
    local data = native.file(name)
    if not data or (mode or "r"):find("[wa+]") then return nil, path .. ": No such file or directory", 2 end
    return memory_file(data)
end

function loadfile(path, ...)
    local name = embedded(path)
    if not name then return files.loadfile(path, ...) end
    local data = native.file(name)
    if not data then return nil, "cannot open " .. path end
    return load(data, "@" .. name, ...)
end

table.insert(package.searchers, 2, function(module)
    local data = module:match("^src%.") and native.file(module:gsub("%.", "/") .. ".lua")
    if not data then return "\n\tno file in the daemon for " .. module end
    return assert(load(data, "@" .. module, "t"))
end)

local function is_absolute(path)
    return path:match("^/") ~= nil or is_windows and path:match("^%a?:?\\") ~= nil or is_windows and path:match("^%a:") ~= nil
end

function utils.join_path(a, b)
    if a == "" or is_absolute(b) then return b end
    if a:match(is_windows and "[/\\:]$" or "/$") then return a .. b end
    return a .. "/" .. b
end

function utils.split_path(path)
    local dir, name = path:match(is_windows and "^(.*[/\\:])([^/\\:]*)$" or "^(.*/)([^/]*)$")
    if not dir then return ".", path end
    return dir, name
end

function utils.getcwd() return request.cwd or env(is_windows and "USERPROFILE" or "HOME") end
utils.getpid      = native.pid
utils.parse_json  = json.decode
utils.format_json = json.encode

function utils.file_info(path)
    local name = embedded(path)
    if not name then
        local size, mtime, is_dir = native.stat(path)
        if not size then return nil, "error" end
        return { size = size, mtime = mtime, is_dir = is_dir, is_file = not is_dir }
    end
    local data = native.file(name)
    if not data and not native.files(name) then return nil, "error" end
    return { size = #(data or ""), mtime = 0, is_dir = data == nil, is_file = data ~= nil }
end

function utils.readdir(path, filter)
    local name        = embedded(path)
    local list, kinds = (name and native.files or native.list)(name or path)
    if not list then return nil, "error" end
    local out = {}
    for i, entry in ipairs(list) do
        local is_dir = kinds[i]
        if filter ~= "files" and filter ~= "dirs" or is_dir == (filter == "dirs") then out[#out + 1] = entry end
    end
    return out
end

-- Addresses can have keys in them, and everybody posts logs.
local function for_log(...)
    local parts = {}
    for i = 1, select("#", ...) do parts[i] = tostring((select(i, ...))) end
    return (table.concat(parts, " "):gsub("(%a[%w+.-]*://)([^%s'\"]*)", function(scheme, rest)
        return scheme .. rest:gsub("^[^/@]*@", ""):gsub("[?#].*$", "?...")
    end))
end

for name, level in pairs({ fatal = "err", error = "err", warn = "warn", info = "info" }) do
    mp.msg[name] = function(...) native.log(level, for_log(...)) end
end
for _, name in ipairs({ "verbose", "debug", "trace" }) do mp.msg[name] = function() end end

local function text_of(val)
    if type(val) == "boolean" then return val and "yes" or "no" end
    return tostring(val)
end

function mp.get_property_native(name, default)
    if props[name] == nil then return default end
    return props[name]
end

function mp.get_property(name, default)
    if props[name] == nil then return default end
    return text_of(props[name])
end

function mp.get_property_number(name, default) return tonumber(props[name]) or default end

function mp.set_property_native(name, val)
    if name == "user-data/tachytome/download" then native.watch(val.file, val.duration or 0) end
    props[name] = val
    return true
end

function mp.get_script_directory() return script_dir end
function mp.create_osd_overlay() return {} end
mp.get_time = native.time

local function start(command)
    local args = {}
    for i, arg in ipairs(command.args) do args[i] = tostring(arg) end
    local id, problem = native.start(args)
    if not id then return nil, problem end
    running[id] = { stdout = command.capture_stdout, stderr = command.capture_stderr }
    return id
end

local function failed(problem)
    return { status = -1, stdout = "", stderr = "", error_string = problem, killed_by_us = false }
end

-- Waits for the next command to end.
local function next_ended()
    local id, status, stdout, stderr, problem = native.wait()
    if not id then error(status, 0) end
    local command = running[id]
    running[id]   = nil
    return id, command, {
        status       = status,
        stdout       = command.stdout and stdout or nil,
        stderr       = command.stderr and stderr or nil,
        error_string = problem or "",
        killed_by_us = command.killed or false
    }
end

local function run(command)
    local wanted, problem = start(command)
    if not wanted then return failed(problem) end
    while true do
        local id, other, result = next_ended()
        if id == wanted then return result end
        ended[#ended + 1] = { command = other, result = result }
    end
end

local function expand(path)
    return (path:gsub("^~~", function() return config_dir end))
end

function mp.command_native(command)
    if command[1] == "expand-path" then return expand(command[2]) end
    if command.name == "subprocess" then return run(command) end
    error("the daemon can't " .. tostring(command.name or command[1]), 2)
end

function utils.subprocess(command)
    return run({ args = command.args, capture_stdout = true, capture_stderr = true })
end

function mp.command_native_async(command, callback)
    if command.name ~= "subprocess" then error("the daemon can't " .. tostring(command.name or command[1]), 2) end
    local id, problem = start(command)
    if id then
        running[id].callback = callback
    else
        ended[#ended + 1] = { command = { callback = callback }, result = failed(problem) }
    end
    return id
end

function mp.abort_async_command(id)
    if not id or not running[id] then return end
    running[id].killed = true
    native.kill(id)
end

package.loaded["mp"]       = mp
package.loaded["mp.utils"] = utils

local answer
require("src.engine").run(request, function(out) answer = out end)
while not answer do
    local next_one = table.remove(ended, 1)
    if not next_one then
        local _, command, result = next_ended()
        next_one = { command = command, result = result }
    end
    if next_one.command.callback then next_one.command.callback(next_one.result.status >= 0, next_one.result) end
end
return json.encode(answer)
