local Util = require("ls_util")
local _ = require("ls_i18n")

local GiB = 1024 * 1024 * 1024

local M = {
    DEFAULT_MAX_BYTES = 40 * GiB,
    DEFAULT_RESERVE_BYTES = 4 * GiB,
    MAX_ALLOWED_BYTES = 512 * GiB,
    MIN_RESERVE_BYTES = 512 * 1024 * 1024,
}

function M.stateDir(settings_dir)
    local base = (settings_dir and settings_dir ~= "") and settings_dir or "/tmp"
    return base:gsub("/+$", "") .. "/librarysync"
end

function M.defaultDestination(home_dir, data_dir)
    local base = (home_dir and home_dir ~= "") and home_dir or data_dir
    if not base or base == "" then
        base = "/tmp"
    end
    return base:gsub("/+$", "") .. "/Library"
end

function M.validateUrl(url)
    if type(url) ~= "string" then
        return false
    end
    local trimmed = url:gsub("/+$", "")
    return trimmed:match("^https?://[%w%.%-_:]+$") ~= nil
end

function M.validateDestination(path)
    if type(path) ~= "string" or path == "" or path:sub(1, 1) ~= "/"
        or path:find("[%c]") or path:find("\\", 1, true) then
        return false
    end
    for part in path:gmatch("[^/]+") do
        if part == "." or part == ".." then
            return false
        end
    end
    return true
end

function M.normalizeUrls(raw_urls, single_url)
    local out = {}
    if type(raw_urls) == "table" and #raw_urls > 0 then
        for idx, url in ipairs(raw_urls) do
            if type(url) == "string" and url:match("%S") then
                out[#out + 1] = url:gsub("%s+$", ""):gsub("/+$", "")
            end
        end
    elseif type(single_url) == "string" and single_url:match("%S") then
        for part in single_url:gmatch("[^,%s]+") do
            out[#out + 1] = part:gsub("/+$", "")
        end
    end
    return out
end

function M.load(opts)
    opts = opts or {}
    local Json = opts.Json
    local settings = opts.settings or {}
    local file_cfg = {}

    if opts.client_json_path then
        local raw = Util.readFile(opts.client_json_path, 32768)
        if raw and Json then
            local ok, decoded = pcall(Json.decode, raw)
            if not ok or type(decoded) ~= "table" then
                return nil, _("Invalid client.json configuration.")
            end
            file_cfg = decoded
        end
    end

    local urls = M.normalizeUrls(settings.base_urls, settings.server_url)
    if #urls == 0 then
        urls = M.normalizeUrls(file_cfg.base_urls, file_cfg.server_url)
    end
    if #urls == 0 then
        return nil, _("Server URL not configured. Open Tools -> Library Sync -> Settings.")
    end
    for idx, url in ipairs(urls) do
        if not M.validateUrl(url) then
            return nil, _("Invalid server URL in configuration.")
        end
    end

    local token = settings.token
    if type(token) ~= "string" or token == "" then
        token = file_cfg.token
    end
    if type(token) ~= "string" then
        return nil, _("Access token not configured. Open Tools -> Library Sync -> Settings.")
    end
    token = token:gsub("%s+$", "")
    if token == "" or token:find("[\r\n%z]") then
        return nil, _("Invalid access token in configuration.")
    end

    local library_id = settings.library_id
    if type(library_id) ~= "string" or library_id == "" then
        library_id = file_cfg.library_id
    end
    if library_id ~= nil and (type(library_id) ~= "string" or library_id == "") then
        return nil, _("Invalid library_id in configuration.")
    end

    local destination = settings.destination
    if type(destination) ~= "string" or destination == "" then
        destination = file_cfg.destination or opts.default_destination
    end
    if not M.validateDestination(destination) then
        return nil, _("Invalid destination folder.")
    end
    destination = destination:gsub("/+$", "")

    local max_bytes = settings.max_bytes or file_cfg.max_bytes or M.DEFAULT_MAX_BYTES
    local reserve_bytes = settings.reserve_bytes or file_cfg.reserve_bytes or M.DEFAULT_RESERVE_BYTES
    if not Util.isInteger(max_bytes) or max_bytes <= 0 or max_bytes > M.MAX_ALLOWED_BYTES
        or not Util.isInteger(reserve_bytes) or reserve_bytes < M.MIN_RESERVE_BYTES then
        return nil, _("Configured size limits are out of allowed bounds.")
    end

    local use_tailscale = settings.use_tailscale or file_cfg.use_tailscale or "auto"
    if use_tailscale ~= "auto" and use_tailscale ~= "always" and use_tailscale ~= "never" then
        use_tailscale = "auto"
    end

    local backup_sidecars = settings.backup_sidecars
    if backup_sidecars == nil then
        backup_sidecars = file_cfg.backup_sidecars
    end
    if backup_sidecars == nil then
        backup_sidecars = true
    end

    local parallel = tonumber(settings.parallel_downloads) or tonumber(file_cfg.parallel_downloads) or 2
    parallel = math.max(1, math.min(4, math.floor(parallel)))

    return {
        version = 1,
        library_id = library_id,
        token = token,
        base_urls = urls,
        destination = destination,
        max_bytes = max_bytes,
        reserve_bytes = reserve_bytes,
        use_tailscale = use_tailscale,
        backup_sidecars = backup_sidecars == true,
        parallel_downloads = parallel,
    }
end

function M.parseQuickSetup(raw, Json)
    if type(raw) ~= "string" then
        return nil, _("Quick setup input is empty.")
    end
    local trimmed = raw:gsub("^%s+", ""):gsub("%s+$", "")
    if trimmed == "" then
        return nil, _("Quick setup input is empty.")
    end

    local data
    if trimmed:sub(1, 8):lower() == "lsync://" then
        local payload = Util.base64UrlDecode(trimmed:sub(9))
        if not payload then
            return nil, _("Invalid quick setup code.")
        end
        local ok, decoded = pcall(Json.decode, payload)
        if not ok or type(decoded) ~= "table" then
            return nil, _("Invalid quick setup code.")
        end
        data = decoded
    elseif trimmed:sub(1, 1) == "{" then
        local ok, decoded = pcall(Json.decode, trimmed)
        if not ok or type(decoded) ~= "table" then
            return nil, _("Invalid JSON quick setup configuration.")
        end
        data = decoded
    else
        local url_part, tok_part = trimmed:match("^([^|%s]+)[|%s]+([^|%s]+)$")
        if url_part and tok_part then
            data = { server_url = url_part, token = tok_part }
        end
    end

    if type(data) ~= "table" then
        return nil, _("Paste an lsync:// code, URL|TOKEN, or JSON snippet.")
    end

    local urls = M.normalizeUrls(data.u or data.base_urls, data.server_url or data.url)
    if #urls == 0 then
        return nil, _("Invalid server URL in quick setup.")
    end
    for idx, url in ipairs(urls) do
        if not M.validateUrl(url) then
            return nil, _("Invalid server URL in quick setup.")
        end
    end

    local token = data.t or data.token
    if type(token) ~= "string" then
        return nil, _("Access token missing in quick setup.")
    end
    token = token:gsub("%s+$", "")
    if token == "" or token:find("[\r\n%z]") then
        return nil, _("Invalid access token in quick setup.")
    end

    local destination = data.d or data.destination
    if destination ~= nil then
        if type(destination) ~= "string" or not M.validateDestination(destination) then
            return nil, _("Invalid destination folder in quick setup.")
        end
        destination = destination:gsub("/+$", "")
    end

    local parallel = data.p or data.parallel_downloads
    if parallel ~= nil then
        parallel = tonumber(parallel)
        if not parallel then
            return nil, _("Invalid parallel downloads value.")
        end
        parallel = math.max(1, math.min(4, math.floor(parallel)))
    end

    return {
        server_url = table.concat(urls, ", "),
        base_urls = urls,
        token = token,
        destination = destination,
        parallel_downloads = parallel,
    }
end

function M.shouldUseTailscale(config)
    if config.use_tailscale == "always" then
        return true
    elseif config.use_tailscale == "never" then
        return false
    end
    for idx, url in ipairs(config.base_urls or {}) do
        if Util.isTailscaleUrl(url) then
            return true
        end
    end
    return false
end

return M
