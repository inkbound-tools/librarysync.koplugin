local DataStorage = require("datastorage")
local Dispatcher = require("dispatcher")
local Device = require("device")
local PluginLoader = require("pluginloader")
local PluginShare = require("pluginshare")
local ConfirmBox = require("ui/widget/confirmbox")
local InfoMessage = require("ui/widget/infomessage")
local InputDialog = require("ui/widget/inputdialog")
local UIManager = require("ui/uimanager")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local NetworkMgr = require("ui/network/manager")
local ffiutil = require("ffi/util")
local Json = require("json")
local lfs = require("libs/libkoreader-lfs")
local Meta = require("_meta")
local _ = require("ls_i18n")

local Config = require("ls_config")
local SyncEngine = require("ls_sync")
local Updater = require("ls_updater")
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
    sync_pid = nil,
    update_busy = false,
    plugin_dir = nil,
    cancelled_by_user = false,
    suspended_abort = false,
    previous_pause_auto_suspend = false,
    previous_kindle_prevent_ss = false,
    wake_prevented = false,
    wifi_was_on = true,
    message_widget = nil,
    progress_timer = nil,
    last_status_raw = "",
    last_status_changed_at = 0,
    engine = nil,
    state_dir = nil,
    wake_lock_path = nil,
    settings = nil,
}

function LibrarySync:recoverStaleState()
    if self.engine then
        pcall(function() self.engine:cleanupCurlConfig() end)
        pcall(function() os.remove(self.engine.result_path) end)
    end
    if self.plugin_dir then
        pcall(Updater.cleanupBackup, self.plugin_dir)
    end
    if self.wake_lock_path and self.engine and self.engine:existingSize(self.wake_lock_path) then
        os.remove(self.wake_lock_path)
        if Device:isKindle() and not PluginShare.keepalive then
            os.execute("lipc-set-prop com.lab126.powerd preventScreenSaver 0 >/dev/null 2>&1 </dev/null &")
        end
    end
end

function LibrarySync:init()
    self.state_dir = Config.stateDir(DataStorage:getSettingsDir())
    self.plugin_dir = Updater.detectPluginDir()
    self.wake_lock_path = self.state_dir .. "/.wake_lock"
    self.settings = G_reader_settings:readSetting("librarysync") or {}
    self.engine = self:buildEngine(self.settings)
    self:recoverStaleState()
    if self.ui then
        self.ui.menu:registerToMainMenu(self)
    end
    Dispatcher:registerAction("librarysync_run", {
        category = "none",
        event = "LibrarySyncRun",
        title = _("Sync library now"),
        general = true,
    })
    if self.settings.auto_update ~= false then
        local last_chk = tonumber(self.settings.last_update_check) or 0
        if (os.time() - last_chk) >= 86400 then
            UIManager:scheduleIn(6, function()
                if not self.busy and not self.update_busy and NetworkMgr:isConnected() then
                    self:checkForUpdates(false)
                end
            end)
        end
    end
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
        if UIManager.setDirty then
            UIManager:setDirty("all", "full")
        end
    end
end

local function readBatterySnapshot()
    local ok, powerd = pcall(function() return Device:getPowerDevice() end)
    if not ok or not powerd then
        return { ok = false, capacity = nil, charging = false }
    end
    local read_ok, capacity, charging = pcall(function()
        return powerd:getCapacity(), powerd:isCharging() or powerd:isCharged()
    end)
    if not read_ok then
        return { ok = false, capacity = nil, charging = false }
    end
    return { ok = true, capacity = capacity, charging = charging == true }
end

local function checkBatteryForBytes(bytes_to_process, battery_state)
    if bytes_to_process < GiB then
        return true
    end
    if not battery_state or not battery_state.ok or type(battery_state.capacity) ~= "number" then
        return true
    end
    if not battery_state.charging and battery_state.capacity < 70 then
        return false, _("To transfer several GiB, connect power or wait for at least 70% battery.")
    end
    return true
end

function LibrarySync:collectSubprocess(pid)
    if not pid then
        return
    end
    local tries = 0
    local function poll()
        tries = tries + 1
        local ok, done = pcall(ffiutil.isSubProcessDone, pid)
        if not ok or done or tries >= 15 then
            return
        end
        UIManager:scheduleIn(2, poll)
    end
    UIManager:scheduleIn(2, poll)
end

function LibrarySync:completeSubprocessSync(config)
    local payload = self.engine and Util.readFile(self.engine.result_path, 65536) or nil
    if self.engine and self.engine.result_path then
        os.remove(self.engine.result_path)
        os.remove(self.engine.result_path .. ".tmp")
    end
    self:finish()
    self:closeMessage()
    if self.suspended_abort then
        self.suspended_abort = false
        return
    end
    if self.cancelled_by_user then
        self.cancelled_by_user = false
        return
    end
    local marker, detail
    if type(payload) == "string" then
        marker, detail = payload:match("^(%u+)\n(.*)$")
    end
    if marker == "OK" then
        local count_str, bytes_str, lib_id = detail:match("^([^\n]+)\n([^\n]+)\n([^\n]+)$")
        local count_num = tonumber(count_str or detail) or self.engine.total_files
        local bytes_num = tonumber(bytes_str) or self.engine.total_bytes
        if lib_id and lib_id ~= "" and (not self.settings.library_id or self.settings.library_id == "") then
            self.settings.library_id = lib_id
            self:saveSettings()
        end
        self.engine.total_files = count_num
        self.engine.total_bytes = bytes_num
        self.engine.completed_files = count_num
        self.engine.completed_bytes = bytes_num
        self.engine:writeStatus("complete")
        self:showMessage(string.format(_("Sync complete: %s books."), tostring(count_num)), 8)
    else
        os.remove(self.engine.manifest_path .. ".incoming")
        if self.engine then
            pcall(function()
                self.engine:postServerStatus("error", nil, tostring(detail or "subproccess crashed"),
                    config and config.base_urls and config.base_urls[1])
            end)
        end
        local message = (marker == "ERROR" and detail ~= "") and detail or _("Sync crashed or interrupted; KOReader stayed safe. Retry to resume.")
        self.engine:writeStatus("error", nil, message)
        self:showMessage(message, 10)
    end
    if UIManager.setDirty then
        UIManager:setDirty("all", "full")
    end
end

function LibrarySync:abortActiveSync(mode)
    if mode == "suspend" then
        self.suspended_abort = true
    else
        self.cancelled_by_user = true
    end
    local pid = self.sync_pid
    self.sync_pid = nil
    if pid then
        pcall(ffiutil.terminateSubProcess, pid)
        self:collectSubprocess(pid)
    end
    if self.engine then
        pcall(function()
            self.engine:cancelActiveCurlAsync()
            os.remove(self.engine.manifest_path .. ".incoming")
            os.remove(self.engine.result_path)
            os.remove(self.engine.result_path .. ".tmp")
            self.engine:writeStatus("cancelled", nil, "paused; partial downloads can resume")
        end)
    end
    self:closeMessage()
    self:finish()
    if mode ~= "suspend" then
        self:showMessage(_("Sync paused. Downloaded books & partial files are saved; sync again to resume."), 10)
        if UIManager.setDirty then
            UIManager:setDirty("all", "full")
        end
    end
end

function LibrarySync:updateProgress(progress, config)
    if not self.busy or self.message_widget ~= progress then
        self.progress_timer = nil
        return
    end
    if self.sync_pid then
        local ok_chk, done = pcall(ffiutil.isSubProcessDone, self.sync_pid)
        if ok_chk and done then
            self.sync_pid = nil
            self:completeSubprocessSync(config)
            return
        end
    end
    local raw = Util.readFile(self.engine.status_path, 4096) or ""
    local now_t = os.time()
    if raw ~= self.last_status_raw then
        self.last_status_raw = raw
        self.last_status_changed_at = now_t
    elseif (self.last_status_changed_at or 0) > 0 and (now_t - self.last_status_changed_at) > 660 then
        self:abortActiveSync("watchdog")
        return
    end
    local state = raw:match("state=([^\n]+)") or ""
    local done = tonumber(raw:match("files_completed=(%d+)")) or 0
    local total = tonumber(raw:match("files_total=(%d+)")) or self.engine.total_files or 0
    local bytes_done = tonumber(raw:match("bytes_completed=(%d+)")) or 0
    local bytes_total = tonumber(raw:match("bytes_total=(%d+)")) or self.engine.total_bytes or 0
    local speed_bps = tonumber(raw:match("speed_bps=(%d+)")) or 0
    local current_path = raw:match("current_path=([^\n]+)") or ""
    local current_name = current_path:match("([^/]+)$") or ""
    if #current_name > 48 then
        current_name = current_name:sub(1, 45) .. "..."
    end
    local lines = {
        string.format(
            _("Syncing: %d / %d books. Tap here to pause safely (progress & partial files are saved)."),
            done, total
        ),
    }
    local details = {}
    if state ~= "" then
        local state_labels = {
            ["connecting-wifi"] = _("Connecting Wi-Fi…"),
            ["fetching-manifest"] = _("Fetching catalog…"),
            ["preflight"] = _("Checking local books & space…"),
            ["downloading"] = _("Downloading…"),
            ["complete"] = _("Completed"),
            ["cancelled"] = _("Cancelled"),
            ["error"] = _("Error"),
        }
        details[#details + 1] = state_labels[state] or state
    end
    if bytes_total > 0 then
        details[#details + 1] = string.format("%.2f / %.2f GiB", bytes_done / GiB, bytes_total / GiB)
    end
    if speed_bps > 0 then
        details[#details + 1] = string.format("%.2f MB/s", speed_bps / (1024 * 1024))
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
        self:updateProgress(progress, config)
    end
    self.progress_timer = timer_fn
    UIManager:scheduleIn(1, timer_fn)
end

function LibrarySync:keepAwake(enabled)
    if enabled and not self.wake_prevented then
        self.previous_pause_auto_suspend = PluginShare.pause_auto_suspend == true
        PluginShare.pause_auto_suspend = true
        UIManager:preventStandby()
        if Device:isKindle() then
            local ok_ss, ss_val = Util.runCommand("lipc-get-prop -i com.lab126.powerd preventScreenSaver 2>/dev/null")
            self.previous_kindle_prevent_ss = ok_ss and tostring(ss_val or ""):match("1") ~= nil
            if not self.previous_kindle_prevent_ss then
                if self.wake_lock_path and self.engine then
                    self.engine:ensureStateDir()
                    Util.writeFile(self.wake_lock_path, tostring(os.time()) .. "\n")
                end
                os.execute("lipc-set-prop com.lab126.powerd preventScreenSaver 1 >/dev/null 2>&1 </dev/null &")
            end
        end
        self.wake_prevented = true
    elseif not enabled and self.wake_prevented then
        if Device:isKindle() then
            if self.wake_lock_path then
                os.remove(self.wake_lock_path)
            end
            if not self.previous_kindle_prevent_ss and not PluginShare.keepalive then
                os.execute("lipc-set-prop com.lab126.powerd preventScreenSaver 0 >/dev/null 2>&1 </dev/null &")
            end
            self.previous_kindle_prevent_ss = false
        end
        UIManager:allowStandby()
        if not self.previous_pause_auto_suspend then
            PluginShare.pause_auto_suspend = false
        end
        self.wake_prevented = false
    end
end

function LibrarySync:finish()
    if self.progress_timer then
        UIManager:unschedule(self.progress_timer)
        self.progress_timer = nil
    end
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

function LibrarySync:onSuspend()
    if self.busy and self.engine then
        self:abortActiveSync("suspend")
    end
end

function LibrarySync:onResume()
    if self.message_widget or self.busy then
        UIManager:setDirty("all", "full")
    end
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
    self.cancelled_by_user = false
    self.suspended_abort = false
    self.sync_pid = nil
    self.last_status_raw = ""
    self.last_status_changed_at = os.time()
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

            local battery_state = readBatterySnapshot()
            self.engine:writeStatus("fetching-manifest")
            self:closeMessage()
            os.remove(self.engine.result_path)
            os.remove(self.engine.result_path .. ".tmp")

            local progress = SyncProgressMessage:new{
                width = math.floor(Device.screen:getWidth() * 0.78),
                text = _("Checking connection and library…"),
            }
            progress.dismiss_callback = function()
                self:abortActiveSync("user")
            end
            self.message_widget = progress
            UIManager:show(progress)
            UIManager:forceRePaint()
            self:keepAwake(true)

            local child_fn = function()
                local out_payload = nil
                local ok_call, err_call = xpcall(function()
                    local manifest, incoming = self.engine:fetchManifest(config)
                    if not manifest then
                        out_payload = "ERROR\n" .. tostring(incoming)
                        return
                    end
                    if manifest.total_bytes > config.max_bytes then
                        os.remove(incoming)
                        out_payload = "ERROR\n" .. _("Library exceeds the configured size limit. No files were modified.")
                        return
                    end
                    local success, detail = self.engine:sync(config, manifest, incoming, function(bytes_needed)
                        return checkBatteryForBytes(bytes_needed, battery_state)
                    end)
                    if success then
                        out_payload = "OK\n" .. tostring(detail) .. "\n"
                            .. tostring(manifest.total_bytes) .. "\n" .. tostring(manifest.library_id)
                        return
                    end
                    self.engine:postServerStatus("error", nil, tostring(detail))
                    os.remove(incoming)
                    out_payload = "ERROR\n" .. tostring(detail)
                end, debug.traceback)
                if not ok_call then
                    local short_err = tostring(err_call or "unknown error"):match("^([^\n]+)") or "unknown error"
                    out_payload = "ERROR\n" .. string.format(_("Sync plugin crashed safely (%s); retry to resume."), short_err)
                end
                local rtmp = self.engine.result_path .. ".tmp"
                if Util.writeFile(rtmp, out_payload or "ERROR\nUnexpected subprocess exit.") then
                    os.rename(rtmp, self.engine.result_path)
                end
                os.exit(0)
            end

            local pid = ffiutil.runInSubProcess(child_fn, false)
            if not pid then
                self:finish()
                self:closeMessage()
                os.remove(self.engine.manifest_path .. ".incoming")
                self.engine:writeStatus("error", nil, "unable to fork sync subprocess")
                self:showMessage(_("Error starting sync. Retry to resume."), 10)
                return
            end
            self.sync_pid = pid
            self:updateProgress(progress, config)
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
                        if key == "server_url" then
                            self.settings.base_urls = nil
                            self.settings.library_id = nil
                        end
                        self:saveSettings()
                        self.engine = self:buildEngine(self.settings)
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
    self.cancelled_by_user = false
    self.suspended_abort = false
    self.sync_pid = nil
    self.last_status_raw = ""
    self.last_status_changed_at = os.time()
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

            self:closeMessage()
            local res_path = self.state_dir .. "/probe-result.txt"
            os.remove(res_path)
            os.remove(res_path .. ".tmp")

            local probe_widget = SyncProgressMessage:new{
                text = _("Testing connection to book server…"),
            }
            probe_widget.dismiss_callback = function()
                self:abortActiveSync("user")
            end
            self.message_widget = probe_widget
            UIManager:show(probe_widget)
            UIManager:forceRePaint()

            local pid = ffiutil.runInSubProcess(function()
                local out_payload = nil
                local ok_c, err_c = xpcall(function()
                    local manifest, incoming = self.engine:fetchManifest(config)
                    if type(incoming) == "string" and incoming:sub(1, 1) == "/" then
                        os.remove(incoming)
                    end
                    if not manifest then
                        out_payload = "ERROR\n" .. tostring(incoming)
                        return
                    end
                    local free = self.engine:diskAvailable()
                    out_payload = "OK\n" .. tostring(#manifest.files) .. "\n"
                        .. tostring(manifest.total_bytes) .. "\n" .. tostring(free or 0)
                end, debug.traceback)
                if not ok_c then
                    local short_err = tostring(err_c or "unknown error"):match("^([^\n]+)") or "unknown error"
                    out_payload = "ERROR\n" .. short_err
                end
                local tmp = res_path .. ".tmp"
                if Util.writeFile(tmp, out_payload or "ERROR\nProbe subprocess failed.") then
                    os.rename(tmp, res_path)
                end
                os.exit(0)
            end, false)
            if not pid then
                self:finish()
                self:closeMessage()
                self:showMessage(_("Unable to start connection test."), 8)
                return
            end
            self.sync_pid = pid
            local function pollProbe()
                if not self.busy or self.sync_pid ~= pid then
                    return
                end
                local ok_d, done = pcall(ffiutil.isSubProcessDone, pid)
                if not ok_d or done then
                    self.sync_pid = nil
                    local payload = Util.readFile(res_path, 4096) or ""
                    os.remove(res_path)
                    os.remove(res_path .. ".tmp")
                    self:finish()
                    self:closeMessage()
                    local marker, detail = payload:match("^(%u+)\n(.*)$")
                    if marker == "OK" then
                        local count_s, total_s, free_s = detail:match("^([^\n]+)\n([^\n]+)\n([^\n]+)$")
                        local total_gib = (tonumber(total_s) or 0) / GiB
                        local free_gib = (tonumber(free_s) or 0) / GiB
                        self:showMessage(string.format(
                            _("Connected! Server has %d books (%.2f GiB). Local free space: %.2f GiB."),
                            tonumber(count_s) or 0, total_gib, free_gib
                        ), 10)
                    else
                        self:showMessage(
                            (marker == "ERROR" and detail ~= "") and detail or _("Subprocess failed; retry to resume."),
                            10
                        )
                    end
                    return
                end
                UIManager:scheduleIn(0.4, pollProbe)
            end
            UIManager:scheduleIn(0.4, pollProbe)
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

function LibrarySync:promptQuickSetup()
    local dialog
    dialog = InputDialog:new{
        title = _("Quick setup (paste code or JSON)"),
        input = "",
        input_hint = "lsync://... | http://192.168.1.10:8093|TOKEN | {...}",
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
                    text = _("Apply"),
                    is_enter_default = true,
                    callback = function()
                        local parsed, err = Config.parseQuickSetup(dialog:getInputText(), Json)
                        if not parsed then
                            self:showMessage(err, 8)
                            return
                        end
                        self.settings.server_url = parsed.server_url
                        self.settings.base_urls = nil
                        self.settings.token = parsed.token
                        self.settings.library_id = nil
                        if parsed.destination then
                            self.settings.destination = parsed.destination
                        end
                        if parsed.parallel_downloads then
                            self.settings.parallel_downloads = parsed.parallel_downloads
                        end
                        self:saveSettings()
                        self.engine = self:buildEngine(self.settings)
                        UIManager:close(dialog)
                        self:showMessage(_("Quick setup applied. Tap Test server connection next."), 6)
                    end,
                },
            },
        },
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

function LibrarySync:showSetupGuide()
    local guide = _(
        "1. Expose a folder on your PC or NAS:\n"
        .. "   python3 server/library_server.py start ~/Books\n\n"
        .. "2. Copy the printed lsync://... code (or URL + token).\n"
        .. "   Use your LAN IP at home, or your 100.x.y.z Tailscale IP anywhere "
        .. "(Tailscale mode Auto turns Tailscale on only when needed).\n\n"
        .. "3. In KOReader open Quick setup and paste the code, or place client.json in:\n"
        .. "   koreader/settings/librarysync/client.json\n\n"
        .. "4. Tap Test server connection, then Sync library now. "
        .. "Only the chosen folder is mirrored; personal files and .sdr notes stay safe."
    )
    self:closeMessage()
    self.message_widget = InfoMessage:new{
        text = guide,
        width = math.floor(Device.screen:getWidth() * 0.85),
        height = math.floor(Device.screen:getHeight() * 0.72),
    }
    UIManager:show(self.message_widget)
end

function LibrarySync:showLastStatus()
    local default_dest = Config.defaultDestination(Device.home_dir, DataStorage:getDataDir())
    local dest = self.settings.destination or default_dest
    local url = self.settings.server_url or _("not set")
    local mode = self.settings.use_tailscale or "auto"
    local parallel = tonumber(self.settings.parallel_downloads) or 4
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
        _("Server: %s\nDestination: %s\nParallel downloads: %d\nTailscale: %s\nConfig file: %s\nFree space: %s\nLast sync: %s"),
        url, dest, parallel, mode, self.state_dir .. "/client.json", free_str, state_str
    ), 14)
end

function LibrarySync:addToMainMenu(menu_items)
    local default_dest = Config.defaultDestination(Device.home_dir, DataStorage:getDataDir())
    local parallel_items = {}
    for idx, count in ipairs({ 1, 2, 3, 4 }) do
        local label = count == 1 and _("1 (Safe / low RAM)")
            or (count == 2 and _("2 (Balanced, recommended)")
            or (count == 3 and _("3 (Fast)") or _("4 (Maximum)")))
        parallel_items[idx] = {
            text = label,
            checked_func = function()
                return (tonumber(self.settings.parallel_downloads) or 2) == count
            end,
            callback = function()
                self.settings.parallel_downloads = count
                self:saveSettings()
            end,
        }
    end
    local max_gb_items = {}
    for idx, gb in ipairs({ 10, 20, 40, 80, 160 }) do
        max_gb_items[idx] = {
            text = string.format("%d GiB", gb),
            checked_func = function()
                return (self.settings.max_bytes or Config.DEFAULT_MAX_BYTES) == gb * GiB
            end,
            callback = function()
                self.settings.max_bytes = gb * GiB
                self:saveSettings()
            end,
        }
    end
    local reserve_gb_items = {}
    for idx, gb in ipairs({ 1, 2, 4, 8 }) do
        reserve_gb_items[idx] = {
            text = string.format("%d GiB", gb),
            checked_func = function()
                return (self.settings.reserve_bytes or Config.DEFAULT_RESERVE_BYTES) == gb * GiB
            end,
            callback = function()
                self.settings.reserve_bytes = gb * GiB
                self:saveSettings()
            end,
        }
    end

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
                text = _("Quick setup (paste code or JSON)"),
                callback = function()
                    self:promptQuickSetup()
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
                text = _("Setup guide"),
                callback = function()
                    self:showSetupGuide()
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
                            local n = tonumber(self.settings.parallel_downloads) or 2
                            return string.format(_("Parallel downloads: %d"), n)
                        end,
                        sub_item_table = parallel_items,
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
                        text_func = function()
                            local gb = math.floor((self.settings.max_bytes or Config.DEFAULT_MAX_BYTES) / GiB)
                            return string.format(_("Max library size: %d GiB"), gb)
                        end,
                        sub_item_table = max_gb_items,
                    },
                    {
                        text_func = function()
                            local gb = math.floor((self.settings.reserve_bytes or Config.DEFAULT_RESERVE_BYTES) / GiB)
                            return string.format(_("Minimum free space: %d GiB"), gb)
                        end,
                        sub_item_table = reserve_gb_items,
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
                    {
                        text = _("Auto-check for plugin updates"),
                        checked_func = function()
                            return self.settings.auto_update ~= false
                        end,
                        callback = function()
                            self.settings.auto_update = self.settings.auto_update == false
                            self:saveSettings()
                        end,
                    },
                },
            },
            {
                text_func = function()
                    return string.format(_("Check for updates (%s)"), tostring(Meta.version or "dev"))
                end,
                callback = function()
                    self:checkForUpdates(true)
                end,
            },
        },
    }
end

function LibrarySync:installUpdate(release)
    if self.update_busy or self.busy then
        return
    end
    local pdir = self.plugin_dir or Updater.detectPluginDir()
    if not pdir then
        self:showMessage(_("Unable to determine Library Sync plugin folder."), 6)
        return
    end
    self.update_busy = true
    local res_path = self.state_dir .. "/update-install.txt"
    os.remove(res_path)
    os.remove(res_path .. ".tmp")
    self:showMessage(string.format(_("Downloading Library Sync %s…"), tostring(release.tag)), 0)
    UIManager:forceRePaint()

    local pid = ffiutil.runInSubProcess(function()
        local ok, err = Updater.downloadAndInstall(release, pdir, self.state_dir, lfs)
        local tmp = res_path .. ".tmp"
        local body = ok and ("OK\n" .. tostring(release.tag)) or ("ERR\n" .. tostring(err))
        if Util.writeFile(tmp, body) then
            os.rename(tmp, res_path)
        end
        os.exit(0)
    end, false)
    if not pid then
        self.update_busy = false
        self:showMessage(_("Unable to start update installer."), 6)
        return
    end
    local function poll()
        local ok_d, done = pcall(ffiutil.isSubProcessDone, pid)
        if not ok_d or done then
            local raw = Util.readFile(res_path, 4096) or ""
            os.remove(res_path)
            self.update_busy = false
            self:closeMessage()
            local status, msg = raw:match("^(%u+)\n(.*)$")
            if status == "OK" then
                UIManager:show(ConfirmBox:new{
                    text = string.format(
                        _("Library Sync %s installed. Restart KOReader now to apply the update?"),
                        tostring(msg)
                    ),
                    ok_text = _("Restart"),
                    cancel_text = _("Later"),
                    ok_callback = function()
                        UIManager:restartKOReader()
                    end,
                })
            else
                self:showMessage(_("Update failed: ") .. tostring(msg or raw or "unknown error"), 8)
            end
            return
        end
        UIManager:scheduleIn(0.5, poll)
    end
    UIManager:scheduleIn(0.5, poll)
end

function LibrarySync:promptUpdateAvailable(release)
    local cur = tostring(Meta.version or "dev")
    local notes = tostring(release.notes or "")
    if #notes > 700 then
        notes = notes:sub(1, 700) .. "…"
    end
    local msg = string.format(_("New Library Sync update available: %s → %s"), cur, tostring(release.tag))
    if notes ~= "" then
        msg = msg .. "\n\n" .. notes
    end
    UIManager:show(ConfirmBox:new{
        text = msg,
        ok_text = _("Update now"),
        cancel_text = _("Later"),
        ok_callback = function()
            self:installUpdate(release)
        end,
    })
end

function LibrarySync:checkForUpdates(manual)
    if self.update_busy or self.busy then
        return
    end
    self.update_busy = true
    local res_path = self.state_dir .. "/update-check.json"
    os.remove(res_path)
    os.remove(res_path .. ".tmp")

    local function runCheck()
        if manual then
            self:showMessage(_("Checking for Library Sync updates…"), 0)
            UIManager:forceRePaint()
        end
        local pid = ffiutil.runInSubProcess(function()
            local rel, err = Updater.fetchLatestRelease(self.state_dir, Json)
            local payload = rel and { ok = true, release = rel } or { ok = false, err = tostring(err) }
            local enc_ok, raw = pcall(Json.encode, payload)
            if enc_ok and raw then
                local tmp = res_path .. ".tmp"
                if Util.writeFile(tmp, raw) then
                    os.rename(tmp, res_path)
                end
            end
            os.exit(0)
        end, false)
        if not pid then
            self.update_busy = false
            if manual then
                self:showMessage(_("Unable to check for updates."), 6)
            end
            return
        end
        local function poll()
            local ok_d, done = pcall(ffiutil.isSubProcessDone, pid)
            if not ok_d or done then
                local raw = Util.readFile(res_path, 262144) or ""
                os.remove(res_path)
                self.update_busy = false
                if manual then
                    self:closeMessage()
                end
                self.settings.last_update_check = os.time()
                self:saveSettings()
                local dec_ok, res = pcall(Json.decode, raw)
                if not dec_ok or type(res) ~= "table" or not res.ok or type(res.release) ~= "table" then
                    if manual then
                        self:showMessage(_("Update check failed: ") .. tostring(res and res.err or "network error"), 8)
                    end
                    return
                end
                if Updater.isNewer(res.release.tag, Meta.version) then
                    self:promptUpdateAvailable(res.release)
                elseif manual then
                    self:showMessage(
                        string.format(_("Library Sync is up to date (%s)."), tostring(Meta.version or "unknown")),
                        5
                    )
                end
                return
            end
            UIManager:scheduleIn(0.5, poll)
        end
        UIManager:scheduleIn(0.5, poll)
    end

    if NetworkMgr:isConnected() then
        runCheck()
    elseif manual then
        local result = NetworkMgr:turnOnWifiAndWaitForConnection(runCheck)
        if result == false then
            self.update_busy = false
            self:showMessage(_("Unable to connect Wi-Fi."), 6)
        end
    else
        self.update_busy = false
    end
end

function LibrarySync:onLibrarySyncRun()
    self:doSync()
end

return LibrarySync
