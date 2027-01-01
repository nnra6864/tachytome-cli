-- JSON for Tachytome's files, like mpv's `utils.parse_json` and `utils.format_json`.

local M = {}

local escapes   = { ["\""] = "\\\"", ["\\"] = "\\\\", ["\b"] = "\\b", ["\f"] = "\\f", ["\n"] = "\\n", ["\r"] = "\\r", ["\t"] = "\\t" }
local unescapes = { b = "\b", f = "\f", n = "\n", r = "\r", t = "\t" }

local function quote(text)
    return "\"" .. text:gsub("[%c\"\\]", function(c) return escapes[c] or string.format("\\u%04x", c:byte()) end) .. "\""
end

local function number(n)
    if n ~= n or n == math.huge or n == -math.huge then return "null" end
    if n == math.floor(n) and math.abs(n) < 2 ^ 53 then return string.format("%.0f", n) end
    return string.format("%.17g", n)
end

-- An empty table is a list, Lua can't tell.
local function is_list(t)
    local count = 0
    for _ in pairs(t) do count = count + 1 end
    return count == #t
end

local function write(out, v)
    local kind = type(v)
    if kind == "string" then
        out[#out + 1] = quote(v)
    elseif kind == "number" then
        out[#out + 1] = number(v)
    elseif kind == "boolean" then
        out[#out + 1] = tostring(v)
    elseif kind ~= "table" then
        out[#out + 1] = "null"
    elseif is_list(v) then
        out[#out + 1] = "["
        for i, item in ipairs(v) do
            if i > 1 then out[#out + 1] = "," end
            write(out, item)
        end
        out[#out + 1] = "]"
    else
        local keys = {}
        for k in pairs(v) do keys[#keys + 1] = k end
        table.sort(keys, function(a, b) return tostring(a) < tostring(b) end)
        out[#out + 1] = "{"
        for i, k in ipairs(keys) do
            if i > 1 then out[#out + 1] = "," end
            out[#out + 1] = quote(tostring(k)) .. ":"
            write(out, v[k])
        end
        out[#out + 1] = "}"
    end
end

function M.encode(v)
    local out = {}
    write(out, v)
    return table.concat(out)
end

local function utf8(code)
    if code < 0x80 then return string.char(code) end
    if code < 0x800 then return string.char(0xC0 + math.floor(code / 0x40), 0x80 + code % 0x40) end
    if code < 0x10000 then return string.char(0xE0 + math.floor(code / 0x1000), 0x80 + math.floor(code / 0x40) % 0x40, 0x80 + code % 0x40) end
    return string.char(0xF0 + math.floor(code / 0x40000), 0x80 + math.floor(code / 0x1000) % 0x40, 0x80 + math.floor(code / 0x40) % 0x40, 0x80 + code % 0x40)
end

local function decoder(text)
    local pos = 1
    local value

    local function fail()
        error("bad JSON at " .. pos, 0)
    end

    local function next_char()
        pos = text:find("[^ \t\r\n]", pos) or #text + 1
        return text:sub(pos, pos)
    end

    local function expect(char)
        if next_char() ~= char then fail() end
        pos = pos + 1
    end

    local function hex(at)
        return tonumber(text:match("^%x%x%x%x", at) or fail(), 16)
    end

    local function escape()
        local char = text:sub(pos + 1, pos + 1)
        if char ~= "u" then
            pos = pos + 2
            return unescapes[char] or char
        end
        local code = hex(pos + 2)
        pos        = pos + 6
        if code >= 0xD800 and code < 0xDC00 and text:sub(pos, pos + 1) == "\\u" then
            local low = hex(pos + 2)
            if low >= 0xDC00 and low < 0xE000 then
                pos  = pos + 6
                code = 0x10000 + (code - 0xD800) * 0x400 + low - 0xDC00
            end
        end
        return utf8(code)
    end

    local function str()
        local out = {}
        pos = pos + 1
        while true do
            local stop = text:find("[\"\\]", pos) or fail()
            out[#out + 1] = text:sub(pos, stop - 1)
            pos = stop
            if text:sub(pos, pos) == "\"" then
                pos = pos + 1
                return table.concat(out)
            end
            out[#out + 1] = escape()
        end
    end

    local function items(close, read)
        pos = pos + 1
        if next_char() == close then
            pos = pos + 1
            return
        end
        while true do
            read()
            local char = next_char()
            pos = pos + 1
            if char == close then return end
            if char ~= "," then fail() end
        end
    end

    function value()
        local char = next_char()
        if char == "{" then
            local out = {}
            items("}", function()
                if next_char() ~= "\"" then fail() end
                local key = str()
                expect(":")
                out[key] = value()
            end)
            return out
        elseif char == "[" then
            local out, n = {}, 0
            items("]", function()
                n      = n + 1
                out[n] = value()
            end)
            return out
        elseif char == "\"" then
            return str()
        end
        for word, v in pairs({ ["true"] = true, ["false"] = false, null = "null" }) do
            if text:sub(pos, pos + #word - 1) == word then
                pos = pos + #word
                if v == "null" then return nil end
                return v
            end
        end
        local digits = text:match("^-?%d+%.?%d*[eE]?[-+]?%d*", pos) or fail()
        pos = pos + #digits
        return tonumber(digits) or fail()
    end

    return function()
        local v = value()
        if next_char() ~= "" then fail() end
        return v
    end
end

-- Nil and the reason when it isn't JSON.
function M.decode(text)
    local ok, v = pcall(decoder(text))
    if ok then return v end
    return nil, v
end

return M
