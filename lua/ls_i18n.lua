local ok_logger, logger = pcall(require, "logger")
local ok_gettext, gettext = pcall(require, "gettext")
if not ok_logger then
    logger = { dbg = function() end, warn = function() end }
end
if not ok_gettext then
    gettext = function(s) return s end
end

local catalogue = {}

local function parsePO(path)
    local file = io.open(path, "r")
    if not file then
        return nil
    end

    local entries = {}
    local ids = {}
    local id, str, target
    local fuzzy, has_context = false, false
    local next_fuzzy, next_context = false, false

    local function flush()
        if id and id ~= "" and not has_context then
            ids[id] = true
        end
        if id and id ~= "" and str and str ~= "" and not fuzzy and not has_context then
            entries[id] = str
        end
        id, str, target = nil, nil, nil
        fuzzy, has_context = false, false
    end

    local function unquote(line)
        return line:match('^%s*"(.*)"%s*$')
    end

    for line in file:lines() do
        if line:match("^%s*#, .*fuzzy") then
            next_fuzzy = true
        elseif line:match("^msgctxt") then
            flush()
            next_context = true
            target = nil
        elseif line:match("^msgid_plural") then
            has_context = true
        elseif line:match("^msgid ") then
            flush()
            fuzzy, next_fuzzy = next_fuzzy, false
            has_context, next_context = next_context, false
            id = unquote(line:sub(7)) or ""
            target = "id"
        elseif line:match("^msgstr ") then
            str = unquote(line:sub(8)) or ""
            target = "str"
        elseif line:match('^%s*"') then
            local more = unquote(line)
            if more then
                if target == "id" then
                    id = (id or "") .. more
                elseif target == "str" then
                    str = (str or "") .. more
                end
            end
        elseif line:match("^%s*$") then
            flush()
        end
    end
    flush()
    file:close()

    local escapes = { n = "\n", r = "\r", t = "\t", ['"'] = '"', ["\\"] = "\\" }
    local function decode(value)
        return (value:gsub("\\(.)", function(c) return escapes[c] or ("\\" .. c) end))
    end
    local decoded, decoded_ids = {}, {}
    for key, value in pairs(entries) do
        decoded[decode(key)] = decode(value)
    end
    for key in pairs(ids) do
        decoded_ids[decode(key)] = true
    end
    return decoded, decoded_ids
end

local function currentLanguage()
    local ok, setting = pcall(function()
        return G_reader_settings and G_reader_settings:readSetting("language")
    end)
    if ok and type(setting) == "string" and setting ~= "" then
        return setting
    end
    return os.getenv("LANGUAGE") or os.getenv("LANG") or "en"
end

local function localeDir()
    local this = debug.getinfo(1, "S").source:match("^@(.*)$")
    local dir = this and this:match("^(.*)/[^/]+$")
    return dir and (dir .. "/locale") or nil
end

local function load()
    local dir = localeDir()
    if not dir then
        return
    end
    local language = currentLanguage():gsub("[.@:].*$", ""):gsub("-", "_")
    local candidates = { language }
    local base = language:match("^(%a+)")
    if base and base ~= language then
        table.insert(candidates, base)
    end

    for idx, name in ipairs(candidates) do
        local entries = parsePO(dir .. "/" .. name .. ".po")
        if entries then
            catalogue = entries
            logger.dbg("LibrarySync: loaded translations for", name)
            return
        end
    end
end

local ok, err = pcall(load)
if not ok then
    logger.warn("LibrarySync: could not load translations:", err)
end

local Text = {
    parse = parsePO,
    ids = function(path)
        local _, ids = parsePO(path)
        return ids
    end,
}

return setmetatable(Text, {
    __call = function(_, text)
        return catalogue[text] or gettext(text)
    end,
})
