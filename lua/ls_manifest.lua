local Util = require("ls_util")
local _ = require("ls_i18n")

local M = {}

function M.decodeManifest(path, expected_library_id, max_bytes, reserve_bytes, Json)
    local body = Util.readFile(path, 16 * 1024 * 1024)
    if not body then
        return nil, _("Unable to read server manifest.")
    end
    local ok, manifest = pcall(Json.decode, body)
    if not ok or type(manifest) ~= "table" or manifest.version ~= 1
        or type(manifest.library_id) ~= "string" or manifest.library_id == ""
        or type(manifest.snapshot_id) ~= "string" or manifest.snapshot_id == ""
        or type(manifest.files) ~= "table" or not Util.isInteger(manifest.total_bytes)
        or not Util.isInteger(manifest.max_bytes) or not Util.isInteger(manifest.reserve_bytes) then
        return nil, _("Server manifest is invalid or incomplete.")
    end
    if expected_library_id and expected_library_id ~= "" and manifest.library_id ~= expected_library_id then
        return nil, _("Server returned a different library than the configured one.")
    end
    if #manifest.files == 0 then
        return nil, _("Server returned an empty library; no local files will be removed.")
    end
    if manifest.max_bytes > max_bytes or manifest.reserve_bytes < reserve_bytes then
        return nil, _("Safety limits returned by server exceed local limits.")
    end
    local seen, computed = {}, 0
    for idx, entry in ipairs(manifest.files) do
        if type(entry) ~= "table" or not Util.safeRelativePath(entry.path)
            or not Util.isInteger(entry.size) or not Util.isInteger(entry.mtime)
            or type(entry.sha256) ~= "string" or #entry.sha256 ~= 64
            or not entry.sha256:match("^[0-9a-fA-F]+$") then
            return nil, _("Manifest contains an invalid file path or entry.")
        end
        local key = entry.path:lower()
        if seen[key] then
            return nil, _("Manifest contains case-colliding file paths.")
        end
        seen[key] = true
        computed = computed + entry.size
        if computed > max_bytes then
            return nil, _("Library exceeds configured safety limit.")
        end
    end
    if computed ~= manifest.total_bytes or computed > manifest.max_bytes then
        return nil, _("Manifest declared total size does not match file sizes.")
    end
    return manifest
end

function M.loadPreviousManifest(manifest_path, Json)
    local body = Util.readFile(manifest_path, 16 * 1024 * 1024)
    if not body then
        return nil
    end
    local ok, parsed = pcall(Json.decode, body)
    if not ok or type(parsed) ~= "table" or type(parsed.files) ~= "table"
        or type(parsed.library_id) ~= "string" then
        return nil
    end
    return parsed
end

function M.saveOwnership(manifest_path, by_path, library_id, snapshot_id)
    local entries = {}
    for path, entry in pairs(by_path) do
        entries[#entries + 1] = '{"path":' .. Util.jsonString(path)
            .. ',"size":' .. entry.size
            .. ',"mtime":' .. entry.mtime
            .. ',"sha256":' .. Util.jsonString(entry.sha256) .. '}'
    end
    local body = '{"version":1,"library_id":' .. Util.jsonString(library_id)
        .. ',"snapshot_id":' .. Util.jsonString(snapshot_id)
        .. ',"files":[' .. table.concat(entries, ',') .. ']}'
    local tmp = manifest_path .. ".new"
    if not Util.writeFile(tmp, body) or not os.rename(tmp, manifest_path) then
        return false
    end
    os.execute("chmod 600 " .. Util.shellQuote(manifest_path) .. " 2>/dev/null")
    return true
end

local function isPartialPath(path)
    return type(path) == "string" and path:sub(-8) == ".partial"
end

function M.loadHashCache(cache_path)
    local cache = {}
    local data = Util.readFile(cache_path, 8 * 1024 * 1024) or ""
    for line in data:gmatch("[^\n]+") do
        local path, signature, digest = line:match("^([0-9a-f]+)\t([^\t]+)\t([0-9a-fA-F]+)$")
        local decoded = path and Util.hexDecode(path)
        if decoded and not isPartialPath(decoded) and #digest == 64 then
            local norm_sig = signature:match("^(%d+:%d+)") or signature
            cache[decoded] = { signature = norm_sig, hash = digest:lower() }
        end
    end
    return cache
end

function M.saveHashCache(cache_path, cache)
    if not cache then
        return
    end
    local rows = {}
    for path, item in pairs(cache) do
        if not isPartialPath(path) then
            rows[#rows + 1] = Util.hexEncode(path) .. "\t" .. item.signature .. "\t" .. item.hash
        end
    end
    local tmp = cache_path .. ".new"
    if Util.writeFile(tmp, table.concat(rows, "\n") .. "\n") and os.rename(tmp, cache_path) then
        os.execute("chmod 600 " .. Util.shellQuote(cache_path) .. " 2>/dev/null")
    end
end

return M
