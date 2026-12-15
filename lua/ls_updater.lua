local Util = require("ls_util")
local _ = require("ls_i18n")

local Updater = {}

Updater.REPO = "inkbound-tools/librarysync.koplugin"
Updater.API_URL = "https://api.github.com/repos/" .. Updater.REPO .. "/releases/latest"
Updater.MAX_ZIP_BYTES = 16 * 1024 * 1024

function Updater.parseVersion(ver)
    if type(ver) ~= "string" then
        return nil
    end
    local clean = ver:match("^v?(%d+%.%d+%.%d+)")
    if not clean then
        return nil
    end
    local a, b, c = clean:match("^(%d+)%.(%d+)%.(%d+)$")
    return { tonumber(a), tonumber(b), tonumber(c) }
end

function Updater.isNewer(remote_ver, current_ver)
    local r = Updater.parseVersion(remote_ver)
    local c = Updater.parseVersion(current_ver)
    if not r then
        return false
    end
    if not c then
        return true
    end
    for i = 1, 3 do
        if r[i] > c[i] then
            return true
        elseif r[i] < c[i] then
            return false
        end
    end
    return false
end

function Updater.detectPluginDir()
    if type(debug) ~= "table" or type(debug.getinfo) ~= "function" then
        return nil
    end
    local info = debug.getinfo(1, "S")
    local src = info and info.source or ""
    if src:sub(1, 1) == "@" then
        src = src:sub(2)
    end
    return src:match("^(.+)/[^/]+$")
end

function Updater.cleanupBackup(plugin_dir)
    if type(plugin_dir) ~= "string" or not plugin_dir:match("/librarysync%.koplugin$") then
        return
    end
    local parent = plugin_dir:match("^(.+)/[^/]+$")
    if not parent then
        return
    end
    local backup = parent .. "/.librarysync-update-backup"
    os.execute("rm -rf " .. Util.shellQuote(backup) .. " >/dev/null 2>&1")
end

function Updater.fetchLatestRelease(state_dir, Json)
    if type(state_dir) ~= "string" or state_dir == "" then
        return nil, _("Updater state directory unavailable.")
    end
    Util.runCommand("mkdir -p " .. Util.shellQuote(state_dir))
    local meta_file = state_dir .. "/update-release.json"
    os.remove(meta_file)
    local cmd = "curl -fsSL --connect-timeout 10 --max-time 25"
        .. " -H 'Accept: application/vnd.github+json'"
        .. " -H 'User-Agent: LibrarySync-Updater'"
        .. " -o " .. Util.shellQuote(meta_file)
        .. " " .. Util.shellQuote(Updater.API_URL)
    local ok, err_out = Util.runCommand(cmd)
    if not ok then
        os.remove(meta_file)
        return nil, _("Failed to check GitHub releases: ") .. tostring(err_out or "network error")
    end
    local raw = Util.readFile(meta_file, 2 * 1024 * 1024)
    os.remove(meta_file)
    if not raw or raw == "" then
        return nil, _("Empty response from GitHub releases API.")
    end
    local parsed_ok, data = pcall(Json.decode, raw)
    if not parsed_ok or type(data) ~= "table" or type(data.tag_name) ~= "string" then
        return nil, _("Invalid release metadata received.")
    end
    local zip_url, zip_name, zip_size = nil, nil, 0
    if type(data.assets) == "table" then
        for _, asset in ipairs(data.assets) do
            if type(asset) == "table" and type(asset.name) == "string"
                and asset.name:match("^librarysync%.koplugin.*%.zip$")
                and type(asset.browser_download_url) == "string" then
                zip_url = asset.browser_download_url
                zip_name = asset.name
                zip_size = tonumber(asset.size) or 0
                break
            end
        end
    end
    if not zip_url then
        return nil, _("Release asset ZIP not found for tag: ") .. tostring(data.tag_name)
    end
    return {
        tag = data.tag_name,
        notes = type(data.body) == "string" and data.body or "",
        url = zip_url,
        name = zip_name,
        size = zip_size,
        prerelease = data.prerelease == true,
    }
end

local function validateLuaTree(dir_path)
    local cmd = "find " .. Util.shellQuote(dir_path) .. " -maxdepth 3 -type f -name '*.lua'"
    local ok, out = Util.runCommand(cmd)
    if not ok then
        return false, _("Unable to inspect extracted plugin files.")
    end
    for file_path in (out or ""):gmatch("[^\r\n]+") do
        local chunk, lerr = loadfile(file_path)
        if not chunk then
            return false, _("Invalid Lua file in update package: ") .. tostring(lerr)
        end
    end
    return true
end

function Updater.downloadAndInstall(release, plugin_dir, state_dir, lfs)
    if type(plugin_dir) ~= "string" or not plugin_dir:match("/librarysync%.koplugin$") then
        return false, _("Updates can only install into an installed librarysync.koplugin folder.")
    end
    if lfs and lfs.symlinkattributes and lfs.symlinkattributes(plugin_dir .. "/.git") then
        return false, _("Git checkout detected; update via git pull instead.")
    end
    local parent = plugin_dir:match("^(.+)/[^/]+$")
    if not parent then
        return false, _("Invalid plugin installation path.")
    end
    local stage = parent .. "/.librarysync-update-stage"
    local backup = parent .. "/.librarysync-update-backup"
    os.execute("rm -rf " .. Util.shellQuote(stage) .. " " .. Util.shellQuote(backup) .. " >/dev/null 2>&1")

    local zip_path = state_dir .. "/update.zip"
    os.remove(zip_path)
    local dl_cmd = "curl -fsSL --connect-timeout 10 --max-time 90"
        .. " -H 'User-Agent: LibrarySync-Updater'"
        .. " -o " .. Util.shellQuote(zip_path)
        .. " " .. Util.shellQuote(release.url)
    local dl_ok, dl_err = Util.runCommand(dl_cmd)
    if not dl_ok then
        os.remove(zip_path)
        return false, _("Failed to download update package: ") .. tostring(dl_err or "network error")
    end

    local zattr = lfs and lfs.attributes and lfs.attributes(zip_path)
    local zsize = zattr and tonumber(zattr.size) or 0
    if zsize < 1024 or zsize > Updater.MAX_ZIP_BYTES then
        os.remove(zip_path)
        return false, _("Downloaded update ZIP has an unexpected size.")
    end
    if (release.size or 0) > 0 and zsize ~= release.size then
        os.remove(zip_path)
        return false, _("Downloaded ZIP size does not match GitHub release asset.")
    end

    local ext_ok = Util.runCommand("mkdir -p " .. Util.shellQuote(stage)
        .. " && unzip -oq " .. Util.shellQuote(zip_path) .. " -d " .. Util.shellQuote(stage))
    os.remove(zip_path)
    if not ext_ok then
        os.execute("rm -rf " .. Util.shellQuote(stage) .. " >/dev/null 2>&1")
        return false, _("Failed to extract update ZIP archive.")
    end

    local staged_root = stage .. "/librarysync.koplugin"
    if not Util.readFile(staged_root .. "/main.lua", 64) then
        if Util.readFile(stage .. "/main.lua", 64) then
            staged_root = stage
        else
            os.execute("rm -rf " .. Util.shellQuote(stage) .. " >/dev/null 2>&1")
            return false, _("Incomplete plugin archive: main.lua missing.")
        end
    end
    for _, req in ipairs({ "_meta.lua", "main.lua", "ls_sync.lua", "ls_config.lua", "ls_updater.lua" }) do
        if not Util.readFile(staged_root .. "/" .. req, 64) then
            os.execute("rm -rf " .. Util.shellQuote(stage) .. " >/dev/null 2>&1")
            return false, _("Incomplete plugin archive; missing: ") .. req
        end
    end
    local lua_ok, lua_err = validateLuaTree(staged_root)
    if not lua_ok then
        os.execute("rm -rf " .. Util.shellQuote(stage) .. " >/dev/null 2>&1")
        return false, lua_err
    end

    local ok_mv1 = os.rename(plugin_dir, backup)
    if not ok_mv1 then
        os.execute("rm -rf " .. Util.shellQuote(stage) .. " >/dev/null 2>&1")
        return false, _("Unable to prepare plugin directory for replacement.")
    end
    local ok_mv2 = os.rename(staged_root, plugin_dir)
    if not ok_mv2 then
        os.rename(backup, plugin_dir)
        os.execute("rm -rf " .. Util.shellQuote(stage) .. " >/dev/null 2>&1")
        return false, _("Unable to swap updated plugin files; restored previous version.")
    end
    os.execute("rm -rf " .. Util.shellQuote(stage) .. " >/dev/null 2>&1")
    return true, release.tag
end

return Updater
