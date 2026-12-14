local DataStorage = require("datastorage")
local Dispatcher = require("dispatcher")
local Device = require("device")
local PluginLoader = require("pluginloader")
local PluginShare = require("pluginshare")
local InfoMessage = require("ui/widget/infomessage")
local InputDialog = require("ui/widget/inputdialog")
local Trapper = require("ui/trapper")
local UIManager = require("ui/uimanager")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local NetworkMgr = require("ui/network/manager")
local Json = require("json")
local lfs = require("libs/libkoreader-lfs")
local _ = require("ls_i18n")

local Config = require("ls_config")
local SyncEngine = require("ls_sync")
local Util = require("ls_util")

local GiB = 1024 * 1024 * 1024

local SyncProgressMessage = InfoMessage:extend{}

function SyncProgressMessage:setProgressText(text)
    if text == self._last_progress_text then
        return
    end
    local horizontal = self[1] and self[1][1] and self[1][1][1] and self[1][1][1][1]
    local text_widget = horizontal and horizontal[3]
    if not (text_widget and text_widget.setText) then
        return
    end
    local old_h = text_widget.dimen and text_widget.dimen.h or 0
    local ok = pcall(text_widget.setText, text_widget, text)
    if not ok then
        return
    end
    self._last_progress_text = text
    if horizontal.resetLayout then
        horizontal:resetLayout()
    end
    local new_h = text_widget.dimen and text_widget.dimen.h or 0
    if new_h ~= old_h then
        UIManager:setDirty("all", "ui")
    else
        UIManager:setDirty(self, "ui", self.movable and self.movable.dimen)
    end
end

local LibrarySync = WidgetContainer:extend{
    name = "librarysync",
    is_doc_only = false,
    busy = false,
    previous_pause_auto_suspend = false,
    wake_prevented = false,
    wifi_was_on = true,
    message_widget = nil,
    progress_timer = nil,
    engine = nil,
    state_dir = nil,
    settings = nil,
}

function LibrarySync:init()
    self.state_dir = Config.stateDir(DataStorage:getSettingsDir())
    self.settings = G_reader_settings:readSetting("librarysync") or {}
    self.engine = self:buildEngine(self.settings)
    if self.ui then
        self.ui.menu:registerToMainMenu(self)
    end
    Dispatcher:registerAction("librarysync_run", {
        category = "none",
        event = "LibrarySyncRun",
        title = _("Sync library now"),
        general = true,
    })
end

function LibrarySync:saveSettings()
    G_reader_settings:saveSetting("librarysync", self.settings)
    if G_reader_settings.flush then
        G_reader_settings:flush()
    end
end

function LibrarySync:buildEngine(cfg)
    local home = Device.home_dir and Device.home_dir ~= "" and Device.home_dir or DataStorage:getDataDir()
    local dest = (cfg and cfg.destination)
        or Config.defaultDestination(Device.home_dir, DataStorage:getDataDir())
    return SyncEngine:new{
        destination = dest,
        state_dir = self.state_dir,
        lfs = lfs,
        Json = Json,
        scan_roots = home and { home } or {},
        backup_sidecars = cfg == nil or cfg.backup_sidecars ~= false,
    }
end

function LibrarySync:showMessage(text, timeout)
    self:closeMessage()
    local options = { text = text }
    if timeout ~= 0 then
        options.timeout = timeout or 6
    end
    self.message_widget = InfoMessage:new(options)
    UIManager:show(self.message_widget)
end

function LibrarySync:closeMessage()
    if self.progress_timer then
        UIManager:unschedule(self.progress_timer)
        self.progress_timer = nil
    end
    if self.message_widget then
        self.message_widget.dismiss_callback = nil
        UIManager:close(self.message_widget)
        self.message_widget = nil
    end
end

function LibrarySync:updateProgress(progress)
    if not self.busy or self.message_widget ~= progress then
        self.progress_timer = nil
        return
    end
    local raw = Util.readFile(self.engine.status_path, 4096) or ""
    local done = tonumber(raw:match("files_completed=(%d+)")) or 0
    local total = tonumber(raw:match("files_total=(%d+)")) or self.engine.total_files or 0
    local bytes_done = tonumber(raw:match("bytes_completed=(%d+)")) or 0
    local bytes_total = tonumber(raw:match("bytes_total=(%d+)")) or self.engine.total_bytes or 0
    local current_path = raw:match("current_path=([^\n]+)") or ""
    local current_name = current_path:match("([^/]+)$") or ""
    if #current_name > 48 then
        current_name = current_name:sub(1, 45) .. "..."
    end
    local lines = {
        string.format(
            _("Syncing: %d / %d books. Tap here to cancel safely; you can resume later."),
            done, total
        ),
    }
    local details = {}
    if bytes_total > 0 then
        details[#details + 1] = string.format("%.2f / %.2f GiB", bytes_done / GiB, bytes_total / GiB)
    end
    if current_name ~= "" then
        details[#details + 1] = current_name
    end
    if #details > 0 then
        lines[#lines + 1] = table.concat(details, " — ")
    end
    if progress and progress.setProgressText then
        progress:setProgressText(table.concat(lines, "\n"))
    end
    local timer_fn = function()
        self:updateProgress(progress)
    end
    self.progress_timer = timer_fn
    UIManager:scheduleIn(2, timer_fn)
end

function LibrarySync:batteryReady(bytes_to_process)
    if bytes_to_process < GiB then
        return true
    end
    local ok, powerd = pcall(function() return Device:getPowerDevice() end)
    if not ok or not powerd then
        return true
    end
    local read_ok, capacity, charging = pcall(function()
        return powerd:getCapacity(), powerd:isCharging() or powerd:isCharged()
    end)
    if not read_ok or type(capacity) ~= "number" then
        return true
    end
    if not charging and capacity < 70 then
        return false, _("To transfer several GiB, connect power or wait for at least 70% battery.")
    end
    return true
end

function LibrarySync:keepAwake(enabled)
    if enabled and not self.wake_prevented then
        self.previous_pause_auto_suspend = PluginShare.pause_auto_suspend == true
        PluginShare.pause_auto_suspend = true
        UIManager:preventStandby()
        self.wake_prevented = true
    elseif not enabled and self.wake_prevented then
        UIManager:allowStandby()
        if not self.previous_pause_auto_suspend then
            PluginShare.pause_auto_suspend = false
        end
        self.wake_prevented = false
    end
end

function LibrarySync:finish()
    if self.wake_prevented then
        pcall(self.keepAwake, self, false)
    end
    if self.engine then
        self.engine:cleanupCurlConfig()
    end
    if not self.wifi_was_on then
        pcall(function() NetworkMgr:turnOffWifi() end)
    end
    self.busy = false
end

function LibrarySync:ensureTailscale(config, callback)
    if not Config.shouldUseTailscale(config) then
        callback()
        return
    end
    local ok, plugin = pcall(function() return PluginLoader:getPluginInstance("tailscale") end)
    if not ok or not plugin then
        self:finish()
        self:showMessage(_("Tailscale plugin is not installed in KOReader."), 8)
        return
    end
    local state = plugin:getBackendState()
    if state == "Running" then
        callback()
        return
    end
    self:showMessage(_("Connecting Tailscale to reach your library…"), 0)
    self.engine:writeStatus("connecting-tailscale")
    UIManager:forceRePaint()
    if state ~= "Running" and state ~= "NeedsLogin" and state ~= "Starting" then
        plugin:connectTailscale()
    end
    local attempts = 0
    local function poll()
        attempts = attempts + 1
        plugin:invalidateBackendState()
        if plugin:getBackendState() == "Running" then
            callback()
        elseif attempts >= 60 then
            self:finish()
            self:showMessage(_("Tailscale did not connect. Check Tailscale login on this device."), 10)
        else
            UIManager:scheduleIn(2, poll)
        end
    end
    UIManager:scheduleIn(2, poll)
end

function LibrarySync:loadResolvedConfig()
    return Config.load{
        settings = self.settings,
        client_json_path = self.state_dir .. "/client.json",
        default_destination = Config.defaultDestination(Device.home_dir, DataStorage:getDataDir()),
        Json = Json,
    }
end

function LibrarySync:doSync()
    if self.busy then
        return
    end
    self.busy = true
    self.wifi_was_on = NetworkMgr:isWifiOn()

    local config, config_err = self:loadResolvedConfig()
    if not config then
        self.engine:writeStatus("error", nil, config_err)
        self.busy = false
        self:showMessage(config_err, 8)
        return
    end
    self.engine = self:buildEngine(config)
    self.engine.completed_files = 0
    self.engine.completed_bytes = 0
    self.engine.total_files = 0
    self.engine.total_bytes = 0
    self.engine:writeStatus("connecting-wifi")
    self:showMessage(_("Checking connection and library…"), 0)

    local function afterWifi()
        self:ensureTailscale(config, function()
            local curl_path, curl_err = self.engine:curlConfig(config.token)
            config.token = nil
            if not curl_path then
                self.engine:writeStatus("error", nil, curl_err)
                self:finish()
                self:showMessage(curl_err)
                return
            end
            config.curl_path = curl_path

            local manifest, incoming = self.engine:fetchManifest(config)
            if not manifest then
                self.engine:writeStatus("error", nil, incoming)
                self:finish()
                self:showMessage(incoming)
                return
            end
            if not self.settings.library_id or self.settings.library_id == "" then
                self.settings.library_id = manifest.library_id
                self:saveSettings()
            end
            if manifest.total_bytes > config.max_bytes then
                os.remove(incoming)
                self.engine:writeStatus("error", nil, "library exceeds configured limit")
                self:finish()
                self:showMessage(_("Library exceeds the configured size limit. No files were modified."), 10)
                return
            end

            local already = self.engine:estimateAlreadySyncedBytes(manifest)
            local ready, reason = self:batteryReady(manifest.total_bytes - already)
            if not ready then
                os.remove(incoming)
                self.engine:writeStatus("error", nil, reason)
                self:finish()
                self:showMessage(reason, 10)
                return
            end

            self.engine.total_files = #manifest.files
            self.engine.total_bytes = manifest.total_bytes
            self.engine:writeStatus("ready")
            self:closeMessage()

            local initial_lines = {
                string.format(
                    _("Syncing %d books. Tap here to cancel safely; you can resume later."),
                    #manifest.files
                ),
            }
            if manifest.total_bytes > 0 then
                initial_lines[#initial_lines + 1] = string.format("0.00 / %.2f GiB", manifest.total_bytes / GiB)
            end
            local progress = SyncProgressMessage:new{
                text = table.concat(initial_lines, "\n"),
            }
            self.message_widget = progress
            UIManager:show(progress)
            self:updateProgress(progress)
            UIManager:forceRePaint()
            self:keepAwake(true)

            local wrapped, wrap_err = pcall(function()
                Trapper:wrap(function()
                    local completed, payload = Trapper:dismissableRunInSubprocess(function()
                        local success, detail = self.engine:sync(config, manifest, incoming)
                        if success then
                            return "OK\n" .. tostring(detail)
                        end
                        return "ERROR\n" .. tostring(detail)
                    end, progress, true)
                    if not completed then
                        self.engine:cancelActiveCurl()
                    end
                    self:finish()
                    self:closeMessage()
                    if not completed then
                        self.engine:writeStatus("cancelled", nil, "tap to cancel; partial downloads can resume")
                        self:showMessage(_("Sync cancelled. Verified files are preserved; you can resume later."), 10)
                        return
                    end
                    local marker, detail
                    if type(payload) == "string" then
                        marker, detail = payload:match("^(%u+)\n(.*)$")
                    end
                    if marker == "OK" then
                        self.engine.completed_files = self.engine.total_files
                        self.engine.completed_bytes = self.engine.total_bytes
                        self.engine:writeStatus("complete")
                        self:showMessage(string.format(_("Sync complete: %s books."), detail), 8)
                    else
                        os.remove(incoming)
                        local message = marker == "ERROR" and detail or _("Subprocess failed; retry to resume.")
                        self.engine:writeStatus("error", nil, message)
                        self:showMessage(message, 10)
                    end
                end)
            end)
            if not wrapped then
                self:finish()
                self:closeMessage()
                os.remove(incoming)
                self.engine:writeStatus("error", nil, tostring(wrap_err))
                self:showMessage(_("Error starting sync. Retry to resume."), 10)
            end
        end)
    end

    if NetworkMgr:isConnected() then
        afterWifi()
    else
        local result = NetworkMgr:turnOnWifiAndWaitForConnection(afterWifi)
        if result == false then
            self:finish()
            self:showMessage(_("Unable to connect Wi-Fi."), 8)
        end
    end
end

function LibrarySync:promptTextSetting(title, key, current, hint)
    local dialog
    dialog = InputDialog:new{
        title = title,
        input = current or "",
        input_hint = hint or "",
        buttons = {
            {
                {
                    text = _("Cancel"),
                    id = "close",
                    callback = function()
                        UIManager:close(dialog)
                    end,
                },
                {
                    text = _("Save"),
                    is_enter_default = true,
                    callback = function()
                        local value = dialog:getInputText() or ""
                        value = value:gsub("^%s+", ""):gsub("%s+$", "")
                        if value == "" then
                            self.settings[key] = nil
                        else
                            self.settings[key] = value
                        end
                        self:saveSettings()
                        UIManager:close(dialog)
                        self:showMessage(_("Setting saved."), 3)
                    end,
                },
            },
        },
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

function LibrarySync:testConnection()
    if self.busy then
        return
    end
    self.busy = true
    self.wifi_was_on = NetworkMgr:isWifiOn()

    local config, config_err = self:loadResolvedConfig()
    if not config then
        self.busy = false
        self:showMessage(config_err, 8)
        return
    end
    self.engine = self:buildEngine(config)
    self:showMessage(_("Testing connection to book server…"), 0)

    local function afterWifi()
        self:ensureTailscale(config, function()
            local curl_path, curl_err = self.engine:curlConfig(config.token)
            config.token = nil
            if not curl_path then
                self:finish()
                self:showMessage(curl_err, 8)
                return
            end
            config.curl_path = curl_path

            local manifest, incoming = self.engine:fetchManifest(config)
            if type(incoming) == "string" and incoming:sub(1, 1) == "/" then
                os.remove(incoming)
            end
            local free = self.engine:diskAvailable()
            self:finish()
            if not manifest then
                self:showMessage(incoming, 10)
                return
            end
            local total_gib = manifest.total_bytes / GiB
            local free_gib = (free or 0) / GiB
            self:showMessage(string.format(
                _("Connected! Server has %d books (%.2f GiB). Local free space: %.2f GiB."),
                #manifest.files, total_gib, free_gib
            ), 10)
        end)
    end

    if NetworkMgr:isConnected() then
        afterWifi()
    else
        local result = NetworkMgr:turnOnWifiAndWaitForConnection(afterWifi)
        if result == false then
            self:finish()
            self:showMessage(_("Unable to connect Wi-Fi."), 8)
        end
    end
end

function LibrarySync:showLastStatus()
    local default_dest = Config.defaultDestination(Device.home_dir, DataStorage:getDataDir())
    local dest = self.settings.destination or default_dest
    local url = self.settings.server_url or _("not set")
    local mode = self.settings.use_tailscale or "auto"
    local free = self.engine and self.engine:diskAvailable()
    local free_str = free and string.format("%.2f GiB", free / GiB) or _("unknown")
    local raw = Util.readFile(self.engine.status_path, 4096)
    local state_str = _("No sync has been run yet.")
    if raw and raw ~= "" then
        local st = raw:match("state=([^\n]+)") or "?"
        local done = raw:match("files_completed=(%d+)") or "0"
        local total = raw:match("files_total=(%d+)") or "0"
        local upd = raw:match("updated=([^\n]+)") or ""
        state_str = string.format("%s (%s/%s) · %s", st, done, total, upd)
    end
    self:showMessage(string.format(
        _("Server: %s\nDestination: %s\nTailscale: %s\nFree space: %s\nLast sync: %s"),
        url, dest, mode, free_str, state_str
    ), 12)
end

function LibrarySync:addToMainMenu(menu_items)
    local default_dest = Config.defaultDestination(Device.home_dir, DataStorage:getDataDir())
    menu_items.librarysync = {
        text = _("Library Sync"),
        sorting_hint = "tools",
        sub_item_table = {
            {
                text = _("Sync library now"),
                callback = function()
                    self:doSync()
                end,
            },
            {
                text = _("Test server connection"),
                callback = function()
                    self:testConnection()
                end,
            },
            {
                text = _("Library info & status"),
                callback = function()
                    self:showLastStatus()
                end,
            },
            {
                text = _("Settings"),
                sub_item_table = {
                    {
                        text_func = function()
                            return string.format(_("Server URL: %s"), self.settings.server_url or _("not set"))
                        end,
                        callback = function()
                            self:promptTextSetting(
                                _("Server URL"),
                                "server_url",
                                self.settings.server_url,
                                "http://192.168.1.10:8093"
                            )
                        end,
                    },
                    {
                        text_func = function()
                            local has = type(self.settings.token) == "string" and self.settings.token ~= ""
                            return string.format(_("Access token: %s"), has and _("configured") or _("not set"))
                        end,
                        callback = function()
                            self:promptTextSetting(_("Access token"), "token", self.settings.token, "")
                        end,
                    },
                    {
                        text_func = function()
                            return string.format(_("Destination: %s"), self.settings.destination or default_dest)
                        end,
                        callback = function()
                            self:promptTextSetting(
                                _("Destination folder"),
                                "destination",
                                self.settings.destination or default_dest,
                                default_dest
                            )
                        end,
                    },
                    {
                        text_func = function()
                            local mode = self.settings.use_tailscale or "auto"
                            return string.format(_("Tailscale mode: %s"), mode)
                        end,
                        sub_item_table = {
                            {
                                text = _("Auto (Tailscale URLs only)"),
                                checked_func = function()
                                    return (self.settings.use_tailscale or "auto") == "auto"
                                end,
                                callback = function()
                                    self.settings.use_tailscale = "auto"
                                    self:saveSettings()
                                end,
                            },
                            {
                                text = _("Always"),
                                checked_func = function()
                                    return self.settings.use_tailscale == "always"
                                end,
                                callback = function()
                                    self.settings.use_tailscale = "always"
                                    self:saveSettings()
                                end,
                            },
                            {
                                text = _("Never"),
                                checked_func = function()
                                    return self.settings.use_tailscale == "never"
                                end,
                                callback = function()
                                    self.settings.use_tailscale = "never"
                                    self:saveSettings()
                                end,
                            },
                        },
                    },
                    {
                        text = _("Backup .sdr notes before replacing or removing"),
                        checked_func = function()
                            return self.settings.backup_sidecars ~= false
                        end,
                        callback = function()
                            self.settings.backup_sidecars = self.settings.backup_sidecars == false
                            self:saveSettings()
                        end,
                    },
                },
            },
        },
    }
end

function LibrarySync:onLibrarySyncRun()
    self:doSync()
end

return LibrarySync
