-- Minimal pure-Lua JSON decoder for LuaJIT test benches (supports strings, numbers, booleans, null, arrays, objects).
local M = {}

local function skipWs(s, i)
    local _, j = s:find("^[ \t\r\n]*", i)
    return (j or i - 1) + 1
end

local decodeValue

local function decodeString(s, i)
    i = i + 1
    local buf = {}
    while i <= #s do
        local c = s:sub(i, i)
        if c == '"' then
            return table.concat(buf), i + 1
        elseif c == "\\" then
            local esc = s:sub(i + 1, i + 1)
            local map = { ['"'] = '"', ['\\'] = '\\', ['/'] = '/', b = '\b', f = '\f', n = '\n', r = '\r', t = '\t' }
            if map[esc] then
                buf[#buf + 1] = map[esc]
                i = i + 2
            elseif esc == "u" then
                local hex = s:sub(i + 2, i + 5)
                local code = tonumber(hex, 16)
                assert(code and code < 128, "only ASCII unicode escapes supported in test JSON decoder")
                buf[#buf + 1] = string.char(code)
                i = i + 6
            else
                error("invalid escape: \\" .. esc)
            end
        else
            buf[#buf + 1] = c
            i = i + 1
        end
    end
    error("unterminated JSON string")
end

local function decodeArray(s, i)
    local out = {}
    i = skipWs(s, i + 1)
    if s:sub(i, i) == "]" then
        return out, i + 1
    end
    while true do
        local val
        val, i = decodeValue(s, i)
        out[#out + 1] = val
        i = skipWs(s, i)
        local ch = s:sub(i, i)
        if ch == "]" then
            return out, i + 1
        end
        assert(ch == ",", "expected ',' in array")
        i = skipWs(s, i + 1)
    end
end

local function decodeObject(s, i)
    local out = {}
    i = skipWs(s, i + 1)
    if s:sub(i, i) == "}" then
        return out, i + 1
    end
    while true do
        assert(s:sub(i, i) == '"', "expected string key in object")
        local k
        k, i = decodeString(s, i)
        i = skipWs(s, i)
        assert(s:sub(i, i) == ":", "expected ':' in object")
        i = skipWs(s, i + 1)
        local v
        v, i = decodeValue(s, i)
        out[k] = v
        i = skipWs(s, i)
        local ch = s:sub(i, i)
        if ch == "}" then
            return out, i + 1
        end
        assert(ch == ",", "expected ',' in object")
        i = skipWs(s, i + 1)
    end
end

decodeValue = function(s, i)
    i = skipWs(s, i)
    local ch = s:sub(i, i)
    if ch == '"' then
        return decodeString(s, i)
    elseif ch == "[" then
        return decodeArray(s, i)
    elseif ch == "{" then
        return decodeObject(s, i)
    elseif s:sub(i, i + 3) == "true" then
        return true, i + 4
    elseif s:sub(i, i + 4) == "false" then
        return false, i + 5
    elseif s:sub(i, i + 3) == "null" then
        return nil, i + 4
    else
        local num = s:match("^-?%d+%.?%d*[eE]?[+-]?%d*", i)
        assert(num and #num > 0, "unexpected JSON token at " .. tostring(i))
        return tonumber(num), i + #num
    end
end

function M.decode(str)
    local val, _ = decodeValue(str, 1)
    return val
end

return M
