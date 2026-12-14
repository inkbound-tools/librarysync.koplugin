local M = {}

function M.shellQuote(value)
    return "'" .. tostring(value):gsub("'", "'\\''") .. "'"
end

function M.readFile(path, limit)
    local file = io.open(path, "rb")
    if not file then return nil end
    local data = file:read(limit or "*a")
    file:close()
    return data
end

function M.writeFile(path, data)
    local file = io.open(path, "wb")
    if not file then return false end
    file:write(data)
    file:flush()
    file:close()
    return true
end

function M.isInteger(value)
    return type(value) == "number" and value >= 0 and value == math.floor(value)
end

function M.safeRelativePath(path)
    if type(path) ~= "string" or path == "" or path:sub(1, 1) == "/"
        or path:find("\\", 1, true) or path:find("\0", 1, true)
        or path:find("//", 1, true) or path:find("%c") or path:sub(-1) == "/" then
        return false
    end
    for part in path:gmatch("[^/]+") do
        if part == "." or part == ".." or part:lower():match("%.sdr$") then
            return false
        end
    end
    return true
end

function M.hexEncode(value)
    local bytes = {}
    for i = 1, #value do
        bytes[#bytes + 1] = string.format("%02x", value:byte(i))
    end
    return table.concat(bytes)
end

function M.hexDecode(value)
    if type(value) ~= "string" or #value % 2 ~= 0 or value:find("[^%x]") then
        return nil
    end
    local bytes = {}
    for i = 1, #value, 2 do
        bytes[#bytes + 1] = string.char(tonumber(value:sub(i, i + 1), 16))
    end
    return table.concat(bytes)
end

function M.jsonString(s)
    return '"' .. tostring(s):gsub('[%z\1-\31\\"]', function(c)
        if c == '"' then
            return '\\"'
        elseif c == '\\' then
            return '\\\\'
        end
        return string.format('\\u%04x', c:byte())
    end) .. '"'
end

function M.runCommand(command)
    local sentinel = "__LS_EXIT_CODE__="
    local handle = io.popen("( " .. command .. " ) 2>&1; printf '\\n" .. sentinel .. "%d' $?", "r")
    if not handle then
        return false, "command failed"
    end
    local raw = handle:read("*a") or ""
    handle:close()
    local output, code = raw:match("^(.*)\n" .. sentinel .. "(%d+)$")
    if not code then
        code = raw:match("^" .. sentinel .. "(%d+)$")
        output = ""
    end
    return tonumber(code) == 0, output or raw
end

function M.isTailscaleUrl(url)
    if type(url) ~= "string" then
        return false
    end
    local host = url:match("^https?://([^/:]+)")
    if not host then
        return false
    end
    local a, b, c, d = host:match("^(%d+)%.(%d+)%.(%d+)%.(%d+)$")
    if a then
        a, b, c, d = tonumber(a), tonumber(b), tonumber(c), tonumber(d)
        if a == 100 and b >= 64 and b <= 127 and c <= 255 and d <= 255 then
            return true
        end
    end
    return host:lower():match("%.ts%.net$") ~= nil
end

local B64_ALPHA = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
local B64_LOOKUP = {}
for idx = 1, #B64_ALPHA do
    B64_LOOKUP[B64_ALPHA:byte(idx)] = idx - 1
end

function M.base64UrlDecode(input)
    if type(input) ~= "string" or input == "" then
        return nil
    end
    local clean = input:gsub("%-", "+"):gsub("_", "/"):gsub("%s+", "")
    clean = clean:gsub("=+$", "")
    local out = {}
    local acc, bits = 0, 0
    for idx = 1, #clean do
        local val = B64_LOOKUP[clean:byte(idx)]
        if val == nil then
            return nil
        end
        acc = acc * 64 + val
        bits = bits + 6
        if bits >= 8 then
            bits = bits - 8
            local divisor = 2 ^ bits
            local byte_val = math.floor(acc / divisor)
            acc = acc - byte_val * divisor
            out[#out + 1] = string.char(byte_val % 256)
        end
    end
    return table.concat(out)
end

local sleep_usleep
local ok_ffi, ffi = pcall(require, "ffi")
if ok_ffi and ffi and ffi.C then
    pcall(ffi.cdef, "int usleep(unsigned int usec);")
    if pcall(function() return ffi.C.usleep end) then
        sleep_usleep = ffi.C.usleep
    end
end

function M.sleepMs(ms)
    local msec = math.max(1, math.floor(tonumber(ms) or 250))
    if sleep_usleep then
        pcall(sleep_usleep, msec * 1000)
    else
        os.execute("sleep " .. tostring(math.max(1, math.ceil(msec / 1000))))
    end
end

return M
