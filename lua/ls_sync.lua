local Util = require("ls_util")
local Manifest = require("ls_manifest")
local _ = require("ls_i18n")

local SyncEngine = {}
SyncEngine.__index = SyncEngine

function SyncEngine:new(opts)
    local obj = {
        destination = opts.destination,
        state_dir = opts.state_dir,
        lfs = opts.lfs,
        Json = opts.Json,
        scan_roots = opts.scan_roots or {},
        backup_sidecars = opts.backup_sidecars ~= false,
        on_status = opts.on_status,
        completed_files = 0,
        completed_bytes = 0,
        total_files = 0,
        total_bytes = 0,
        session_bytes = 0,
        sync_started_at = 0,
        _speed_window_bytes = 0,
        _speed_window_start = 0,
        last_speed_bps = 0,
        hash_cache = nil,
        base_url = nil,
        _state_dir_ready = false,
    }
    obj.manifest_path = obj.state_dir .. "/manifest.json"
    obj.cache_path = obj.state_dir .. "/checksum-cache.tsv"
    obj.status_path = obj.state_dir .. "/status.txt"
    obj.active_curl_path = obj.state_dir .. "/active-curl.pid"
    obj.curl_conf_path = obj.state_dir .. "/curl.conf"
    obj.result_path = obj.state_dir .. "/result.txt"
    setmetatable(obj, self)
    return obj
end

function SyncEngine:ensureStateDir()
    if self._state_dir_ready then
        return true
    end
    local ok = Util.runCommand("mkdir -p " .. Util.shellQuote(self.state_dir)
        .. " && chmod 700 " .. Util.shellQuote(self.state_dir))
    if ok then
        self._state_dir_ready = true
    end
    return ok
end

local function isPartialPath(path)
    return type(path) == "string" and path:sub(-8) == ".partial"
end

local function hashSignature(attr)
    return tostring(attr.size or 0) .. ":" .. tostring(attr.modification or 0)
end

local function ownershipMatches(prev, entry)
    return prev ~= nil
        and prev.size == entry.size
        and prev.mtime == entry.mtime
        and type(prev.sha256) == "string"
        and prev.sha256:lower() == entry.sha256:lower()
end

local CLOSE_LOW_FDS = "3>&- 4>&- 5>&- 6>&- 7>&- 8>&- 9>&-"

local function isPidAlive(pid)
    if not pid or pid == "" then
        return false
    end
    local ok = Util.runCommand("kill -0 " .. pid .. " 2>/dev/null")
    return ok == true
end

local function killProcessIfMatching(pid)
    if not pid or pid == "" then
        return
    end
    local ok, exe = Util.runCommand("readlink -f /proc/" .. pid .. "/exe 2>/dev/null")
    local ok_comm, comm = Util.runCommand("cat /proc/" .. pid .. "/comm 2>/dev/null")
    local exe_match = ok and exe and (
        exe:match("/curl%s*$") or exe:match("/sha256sum%s*$") or exe:match("/busybox%s*$")
    )
    local comm_match = ok_comm and comm and (
        comm:match("^curl%s*$") or comm:match("^sha256sum%s*$") or comm:match("^sh%s*$")
    )
    if exe_match or comm_match then
        os.execute("kill -TERM " .. pid .. " 2>/dev/null; sleep 1; kill -KILL " .. pid .. " 2>/dev/null")
    end
end

function SyncEngine:computeSpeedBps()
    local now_t = os.time()
    local wbytes = self._speed_window_bytes or 0
    local wstart = self._speed_window_start or 0
    if wbytes > 0 and wstart > 0 then
        local elapsed = now_t - wstart
        if elapsed > 0 and elapsed <= 3600 then
            self.last_speed_bps = math.floor(wbytes / elapsed)
            return self.last_speed_bps
        end
    end
    if (self.session_bytes or 0) > 0 and (self.sync_started_at or 0) > 0 then
        local total_elapsed = now_t - self.sync_started_at
        if total_elapsed > 0 and total_elapsed <= 3600 then
            self.last_speed_bps = math.floor(self.session_bytes / total_elapsed)
            return self.last_speed_bps
        end
    end
    return self.last_speed_bps or 0
end

function SyncEngine:recordSpeedSample(bytes_added)
    local b = math.max(0, tonumber(bytes_added) or 0)
    self.session_bytes = (self.session_bytes or 0) + b
    local now_t = os.time()
    if (self._speed_window_start or 0) == 0 or (now_t - self._speed_window_start) > 120 or (now_t - self._speed_window_start) < 0 then
        self._speed_window_start = now_t - 1
        self._speed_window_bytes = b
    else
        self._speed_window_bytes = (self._speed_window_bytes or 0) + b
    end
end

function SyncEngine:writeStatus(state, current_path, message)
    self:ensureStateDir()
    local tmp = self.status_path .. ".tmp"
    local file = io.open(tmp, "w")
    if not file then
        return
    end
    local function clean(value)
        return tostring(value or ""):gsub("[%c]", " ")
    end
    local speed_bps = state == "downloading" and self:computeSpeedBps() or 0
    file:write("state=" .. clean(state) .. "\n")
    file:write("updated=" .. os.date("!%Y-%m-%dT%H:%M:%SZ") .. "\n")
    file:write("files_completed=" .. tostring(self.completed_files or 0) .. "\n")
    file:write("files_total=" .. tostring(self.total_files or 0) .. "\n")
    file:write("bytes_completed=" .. tostring(self.completed_bytes or 0) .. "\n")
    file:write("bytes_total=" .. tostring(self.total_bytes or 0) .. "\n")
    if speed_bps > 0 then
        file:write("speed_bps=" .. tostring(speed_bps) .. "\n")
    end
    if current_path then
        file:write("current_path=" .. clean(current_path) .. "\n")
    end
    if message then
        file:write("message=" .. clean(message) .. "\n")
    end
    file:flush()
    file:close()
    if not os.rename(tmp, self.status_path) then
        os.remove(tmp)
    end
    if self.on_status then
        self.on_status(state, self.completed_files, self.total_files, current_path, message)
    end
    if state == "downloading" and self.base_url then
        local now_t = os.time()
        if (now_t - (self._last_remote_status_at or 0)) >= 8 then
            self._last_remote_status_at = now_t
            self:postServerStatus(state, current_path, message)
        end
    end
end

function SyncEngine:postServerStatus(state, current_path, message, explicit_url)
    local base = explicit_url or self.base_url
    if type(base) ~= "string" or base == "" or not self.curl_conf_path then
        return false
    end
    if not self:existingSize(self.curl_conf_path) then
        return false
    end
    local speed_bps = state == "downloading" and self:computeSpeedBps() or 0
    local cur_json = (type(current_path) == "string" and current_path ~= "")
        and Util.jsonString(current_path) or "null"
    local msg_json = (type(message) == "string" and message ~= "")
        and Util.jsonString(message) or "null"
    local body = '{"state":' .. Util.jsonString(tostring(state or "unknown"))
        .. ',"completed_files":' .. tostring(math.floor(self.completed_files or 0))
        .. ',"total_files":' .. tostring(math.floor(self.total_files or 0))
        .. ',"completed_bytes":' .. tostring(math.floor(self.completed_bytes or 0))
        .. ',"total_bytes":' .. tostring(math.floor(self.total_bytes or 0))
        .. ',"current_path":' .. cur_json
        .. ',"speed_bps":' .. tostring(speed_bps)
        .. ',"message":' .. msg_json
        .. '}'
    local body_file = self.state_dir .. "/status-report.json"
    if not Util.writeFile(body_file, body) then
        return false
    end
    local cmd = "curl --silent --fail --connect-timeout 2 --max-time 4 --config "
        .. Util.shellQuote(self.curl_conf_path)
        .. " -H 'Content-Type: application/json' --data-binary @" .. Util.shellQuote(body_file)
        .. " -o /dev/null " .. Util.shellQuote(base .. "/v1/transfer/status")
        .. " >/dev/null 2>&1"
    local ok = Util.runCommand(cmd)
    os.remove(body_file)
    return ok
end

function SyncEngine:runTrackedCommand(command)
    self:ensureStateDir()
    local pidfile = self.active_curl_path
    local wrapped = command .. " </dev/null & child_pid=$!; echo $child_pid > "
        .. Util.shellQuote(pidfile)
        .. "; wait $child_pid; child_result=$?; rm -f " .. Util.shellQuote(pidfile) .. "; exit $child_result"
    return Util.runCommand(wrapped)
end

function SyncEngine:runCurl(command)
    return self:runTrackedCommand(command)
end

function SyncEngine:cancelActiveCurl()
    local pids = {}
    local raw = Util.readFile(self.active_curl_path, 4096) or ""
    for pid in raw:gmatch("(%d+)") do
        pids[pid] = true
    end
    if self.lfs and self.lfs.dir then
        local ok_dir, iter, dir_obj = pcall(self.lfs.dir, self.state_dir)
        if ok_dir and iter then
            for fname in iter, dir_obj do
                if fname:match("^slot%-%d+%.pid$") then
                    local slot_path = self.state_dir .. "/" .. fname
                    local spid = (Util.readFile(slot_path, 64) or ""):match("(%d+)")
                    if spid then
                        pids[spid] = true
                    end
                    os.remove(slot_path)
                elseif fname:match("^slot%-%d+%.rc") then
                    os.remove(self.state_dir .. "/" .. fname)
                end
            end
        end
    end
    for pid in pairs(pids) do
        killProcessIfMatching(pid)
    end
    os.remove(self.active_curl_path)
end

function SyncEngine:cancelActiveCurlAsync()
    local pids = {}
    local raw = Util.readFile(self.active_curl_path, 4096) or ""
    for pid in raw:gmatch("(%d+)") do
        pids[#pids + 1] = pid
    end
    if self.lfs and self.lfs.dir then
        local ok_dir, iter, dir_obj = pcall(self.lfs.dir, self.state_dir)
        if ok_dir and iter then
            for fname in iter, dir_obj do
                if fname:match("^slot%-%d+%.pid$") then
                    local slot_path = self.state_dir .. "/" .. fname
                    local spid = (Util.readFile(slot_path, 64) or ""):match("(%d+)")
                    if spid then
                        pids[#pids + 1] = spid
                    end
                    os.remove(slot_path)
                elseif fname:match("^slot%-%d+%.rc") then
                    os.remove(self.state_dir .. "/" .. fname)
                end
            end
        end
    end
    os.remove(self.active_curl_path)
    if #pids > 0 then
        local plist = table.concat(pids, " ")
        os.execute("( kill -TERM " .. plist .. " 2>/dev/null; sleep 1; kill -KILL " .. plist
            .. " 2>/dev/null ) >/dev/null 2>&1 </dev/null &")
    end
end

function SyncEngine:curlConfig(token)
    self:ensureStateDir()
    local escaped = token:gsub("\\", "\\\\"):gsub('"', '\\"')
    if not Util.writeFile(self.curl_conf_path, 'header = "Authorization: Bearer ' .. escaped .. '"\n') then
        return nil, _("Unable to prepare secure connection config.")
    end
    os.execute("chmod 600 " .. Util.shellQuote(self.curl_conf_path) .. " 2>/dev/null")
    return self.curl_conf_path
end

function SyncEngine:cleanupSlotFiles()
    if self.lfs and self.lfs.dir and type(self.state_dir) == "string" then
        local ok_dir, iter, dir_obj = pcall(self.lfs.dir, self.state_dir)
        if ok_dir and iter then
            for fname in iter, dir_obj do
                if fname:match("^slot%-%d+%.pid$") or fname:match("^slot%-%d+%.rc") then
                    os.remove(self.state_dir .. "/" .. fname)
                end
            end
        end
    end
end

function SyncEngine:cleanupCurlConfig()
    os.remove(self.curl_conf_path)
    os.remove(self.active_curl_path)
    self:cleanupSlotFiles()
end

function SyncEngine:existingSize(path)
    local attr = self.lfs.attributes(path)
    if attr and attr.mode == "file" and type(attr.size) == "number" then
        return attr.size
    end
    return nil
end

function SyncEngine:flushHashCache()
    if self.hash_cache_dirty then
        Manifest.saveHashCache(self.cache_path, self.hash_cache)
        self.hash_cache_dirty = false
        self.hash_cache_pending = 0
    end
end

function SyncEngine:fileHash(path, force, defer_save)
    local attr = self.lfs.attributes(path)
    if not attr or attr.mode ~= "file" then
        return nil
    end
    self.hash_cache = self.hash_cache or {}
    local signature = hashSignature(attr)
    local cached = self.hash_cache[path]
    if not force and cached and cached.signature == signature then
        return cached.hash
    end
    local ok, output = self:runTrackedCommand("sha256sum " .. Util.shellQuote(path))
    if not ok then
        return nil
    end
    local digest = output:match("^\\?([0-9a-fA-F]+)")
    if digest and #digest == 64 then
        digest = digest:lower()
        if not isPartialPath(path) then
            self.hash_cache[path] = { signature = signature, hash = digest }
            if defer_save then
                self.hash_cache_dirty = true
                self.hash_cache_pending = (self.hash_cache_pending or 0) + 1
                if self.hash_cache_pending >= 8 then
                    self:flushHashCache()
                end
            else
                Manifest.saveHashCache(self.cache_path, self.hash_cache)
            end
        end
        return digest
    end
    return nil
end

function SyncEngine:rememberHash(path, digest)
    if isPartialPath(path) then
        return
    end
    local attr = self.lfs.attributes(path)
    if not attr or not digest then
        return
    end
    self.hash_cache = self.hash_cache or {}
    local signature = hashSignature(attr)
    self.hash_cache[path] = { signature = signature, hash = digest:lower() }
    Manifest.saveHashCache(self.cache_path, self.hash_cache)
end

function SyncEngine:safeBookPath(relative, expected_directory)
    if relative and not Util.safeRelativePath(relative) then
        return false
    end
    local full = self.destination .. (relative and ("/" .. relative) or "")
    local components, current = {}, ""
    for part in full:gmatch("[^/]+") do
        components[#components + 1] = part
    end
    for i, part in ipairs(components) do
        current = current .. "/" .. part
        local attr = self.lfs.symlinkattributes and self.lfs.symlinkattributes(current) or self.lfs.attributes(current)
        if attr then
            if attr.mode == "link" then
                return false
            end
            local must_be_dir = i < #components or (relative == nil and expected_directory)
            if must_be_dir and attr.mode ~= "directory" then
                return false
            end
            if i == #components and expected_directory and attr.mode ~= "directory" then
                return false
            end
        end
    end
    return true
end

local function relativeDepth(rel)
    local depth = 0
    for _ in rel:gmatch("/") do
        depth = depth + 1
    end
    return depth
end

function SyncEngine:pruneEmptyDirs(removed_relatives)
    if type(removed_relatives) ~= "table" or #removed_relatives == 0 then
        return 0
    end
    if not self.lfs or not self.lfs.rmdir or type(self.destination) ~= "string" or self.destination == "" then
        return 0
    end

    local seen = {}
    local dirs = {}
    for _, rel in ipairs(removed_relatives) do
        if type(rel) == "string" and rel ~= "" then
            local parent = rel:match("^(.*)/[^/]+$")
            while parent and parent ~= "" do
                if not seen[parent] then
                    seen[parent] = true
                    dirs[#dirs + 1] = parent
                end
                parent = parent:match("^(.*)/[^/]+$")
            end
        end
    end

    table.sort(dirs, function(a, b)
        local da, db = relativeDepth(a), relativeDepth(b)
        if da ~= db then
            return da > db
        end
        return a < b
    end)

    local pruned = 0
    for _, rel_dir in ipairs(dirs) do
        if rel_dir ~= "" and self:safeBookPath(rel_dir, true) then
            local full_dir = self.destination .. "/" .. rel_dir
            if self.lfs.rmdir(full_dir) then
                pruned = pruned + 1
            end
        end
    end
    return pruned
end

function SyncEngine:expectedTargetMatches(path, expected)
    if not self:safeBookPath(path:sub(#self.destination + 2), false) then
        return false
    end
    local size = self:existingSize(path)
    if not expected or not expected.exists then
        return size == nil
    end
    if size ~= expected.size then
        return false
    end
    local digest = self:fileHash(path, true)
    return digest and digest:lower() == expected.sha256:lower()
end

function SyncEngine:diskAvailable()
    local probe = self.destination
    while probe ~= "/" do
        local attr = self.lfs.attributes(probe)
        if attr and attr.mode == "directory" then
            break
        end
        probe = probe:match("^(.*)/[^/]+$") or "/"
        if probe == "" then
            probe = "/"
        end
    end
    local ok, output = Util.runCommand("df -Pk " .. Util.shellQuote(probe) .. " | tail -n 1")
    if not ok then
        return nil
    end
    local fields = {}
    for value in output:gmatch("%S+") do
        fields[#fields + 1] = value
    end
    return tonumber(fields[4]) and tonumber(fields[4]) * 1024 or nil
end

function SyncEngine:fetchManifest(config)
    self:ensureStateDir()
    self:writeStatus("fetching-manifest")
    local connect_timeout = (#config.base_urls > 1) and 4 or 10
    for idx, base_url in ipairs(config.base_urls) do
        self.base_url = base_url
        for attempt = 1, 2 do
            local incoming = self.manifest_path .. ".incoming"
            os.remove(incoming)
            local command = "curl --silent --show-error --fail"
                .. " --connect-timeout " .. tostring(connect_timeout)
                .. " --max-time 25 --retry 1 --retry-delay 2 --config "
                .. Util.shellQuote(config.curl_path) .. " -H 'Accept: application/json' -o "
                .. Util.shellQuote(incoming) .. " " .. Util.shellQuote(base_url .. "/v1/manifest")
            local ok = self:runCurl(command)
            if ok then
                local manifest, err = Manifest.decodeManifest(
                    incoming, config.library_id, config.max_bytes, config.reserve_bytes, self.Json
                )
                if not manifest then
                    os.remove(incoming)
                    return nil, err
                end
                return manifest, incoming
            end
            os.remove(incoming)
            if attempt < 2 then
                os.execute("sleep 2")
            end
        end
    end
    return nil, _("Book server unreachable or request unauthorized.")
end

function SyncEngine:sidecarExists(path)
    local attr = self.lfs.attributes(path .. ".sdr")
    return attr ~= nil and attr.mode == "directory"
end

function SyncEngine:requestSidecarBackup(config)
    local list = self.state_dir .. "/sidecars.list"
    local archive = self.state_dir .. "/sidecars.tar"
    local response = self.state_dir .. "/sidecars-response.json"
    os.remove(list)
    os.remove(archive)
    os.remove(response)

    local ok = Util.runCommand("cd " .. Util.shellQuote(self.destination)
        .. " && find . -type d -name '*.sdr' -print0 > " .. Util.shellQuote(list))
    if not ok then
        return false, _("Sidecar notes backup failed; no files will be removed.")
    end
    local nul_list = Util.readFile(list, 16 * 1024 * 1024)
    if not nul_list or (#nul_list > 0 and nul_list:sub(-1) ~= "\0") then
        os.remove(list)
        return false, _("Invalid sidecar list; no files will be removed.")
    end
    local text_paths = {}
    for path in nul_list:gmatch("([^%z]+)") do
        if path:find("[%c]") then
            os.remove(list)
            return false, _("A sidecar folder contains unsafe characters; no files will be removed.")
        end
        text_paths[#text_paths + 1] = path
    end
    if not Util.writeFile(list, table.concat(text_paths, "\n") .. (#text_paths > 0 and "\n" or "")) then
        os.remove(list)
        return false, _("Unable to prepare sidecar backup.")
    end
    local packed = Util.runCommand("cd " .. Util.shellQuote(self.destination) .. " && tar -cf "
        .. Util.shellQuote(archive) .. " -T " .. Util.shellQuote(list))
    if not packed then
        os.remove(list)
        os.remove(archive)
        return false, _("Sidecar archive creation failed; no files will be removed.")
    end
    local size = self:existingSize(archive) or 0
    if size > 64 * 1024 * 1024 then
        os.remove(list)
        os.remove(archive)
        return false, _("Sidecar backup exceeds 64 MiB; no files will be removed.")
    end
    local upload = self:runCurl("curl --silent --show-error --fail --connect-timeout 8 --max-time 180 --config "
        .. Util.shellQuote(config.curl_path) .. " -H 'Content-Type: application/x-tar' --data-binary @"
        .. Util.shellQuote(archive) .. " -o " .. Util.shellQuote(response) .. " "
        .. Util.shellQuote(self.base_url .. "/v1/sidecars"))
    os.remove(list)
    os.remove(archive)
    if not upload then
        os.remove(response)
        return false, _("Sidecar backup upload failed; no files will be removed.")
    end
    local raw = Util.readFile(response, 4096) or ""
    os.remove(response)
    local parsed, result = pcall(self.Json.decode, raw)
    if not parsed or type(result) ~= "table" or result.ok ~= true
        or result.stored ~= true or not Util.isInteger(result.files) or result.files < 0 then
        return false, _("Server did not confirm sidecar backup; no files will be removed.")
    end
    return true
end

function SyncEngine:downloadFile(config, entry, expected)
    local path = self.destination .. "/" .. entry.path
    local partial = path .. ".partial"
    if not self:safeBookPath(entry.path, false) or not self:safeBookPath(entry.path .. ".partial", false) then
        return false, _("Unsafe library path; no file overwritten.")
    end
    local parent = path:match("^(.*)/[^/]+$")
    if not Util.runCommand("mkdir -p " .. Util.shellQuote(parent)) then
        return false, _("Unable to create library subfolder.")
    end

    local backoffs = { 2, 5 }
    local last_err = _("Download interrupted for: ") .. entry.path
    for attempt = 1, 3 do
        local size = self:existingSize(partial)
        if size and size > entry.size then
            os.remove(partial)
            size = nil
        end
        if size == entry.size then
            local digest = self:fileHash(partial)
            if digest and digest:lower() == entry.sha256:lower() then
                if not self:expectedTargetMatches(path, expected) then
                    return false, _("Local file changed during transfer.")
                end
                if not os.rename(partial, path) then
                    return false, _("Unable to finalize downloaded file.")
                end
                self:rememberHash(path, digest)
                return true
            end
            os.remove(partial)
            size = nil
        end

        local command = "curl --silent --show-error --fail --connect-timeout 10 --max-time 600"
            .. " --speed-limit 4096 --speed-time 45 --retry 3 --retry-delay 2 --config "
            .. Util.shellQuote(config.curl_path) .. (size and size > 0 and " -C -" or "")
            .. " -o " .. Util.shellQuote(partial)
            .. " " .. Util.shellQuote(self.base_url .. "/v1/files/" .. entry.sha256)
        local ok = self:runCurl(command)
        if not ok then
            if size and size > 0 then
                os.remove(partial)
            end
            last_err = _("Download interrupted for: ") .. entry.path
        elseif self:existingSize(partial) ~= entry.size then
            last_err = _("Size mismatch for: ") .. entry.path
        else
            local digest = self:fileHash(partial, true)
            if not digest or digest:lower() ~= entry.sha256:lower() then
                os.remove(partial)
                last_err = _("SHA-256 verification failed for: ") .. entry.path
            else
                if not self:expectedTargetMatches(path, expected) then
                    return false, _("Local file changed during transfer: ") .. entry.path
                end
                if not os.rename(partial, path) then
                    return false, _("Unable to finalize downloaded file: ") .. entry.path
                end
                self:rememberHash(path, digest)
                return true
            end
        end
        if attempt < 3 then
            os.execute("sleep " .. tostring(backoffs[attempt]))
        end
    end
    return false, last_err
end

function SyncEngine:buildLocalFileIndex(manifest)
    local needed, index = {}, {}
    for idx, entry in ipairs(manifest.files) do
        needed[entry.size] = true
    end
    for idx, root in ipairs(self.scan_roots) do
        local ok, listing = Util.runCommand("find " .. Util.shellQuote(root) .. " -type f -print0 2>/dev/null")
        if ok and listing ~= "" then
            for path in listing:gmatch("([^%z]+)") do
                local is_sidecar = false
                for component in path:gmatch("[^/]+") do
                    if component:lower():match("%.sdr$") then
                        is_sidecar = true
                        break
                    end
                end
                if not is_sidecar and not path:match("%.partial$")
                    and path:sub(1, #self.destination + 1) ~= self.destination .. "/" then
                    local attr = self.lfs.attributes(path)
                    if attr and attr.mode == "file" and needed[attr.size] then
                        index[attr.size] = index[attr.size] or {}
                        index[attr.size][#index[attr.size] + 1] = path
                    end
                end
            end
        end
    end
    return index
end

function SyncEngine:findLocalIdentical(entry, index)
    for idx, path in ipairs(index[entry.size] or {}) do
        local digest = self:fileHash(path)
        if digest and digest:lower() == entry.sha256:lower() then
            return path
        end
    end
    return nil
end

function SyncEngine:estimateAlreadySyncedBytes(manifest)
    self.hash_cache = Manifest.loadHashCache(self.cache_path)
    local already = 0
    for idx, entry in ipairs(manifest.files) do
        local path = self.destination .. "/" .. entry.path
        if self:existingSize(path) == entry.size then
            local digest = self:fileHash(path)
            if digest and digest:lower() == entry.sha256:lower() then
                already = already + entry.size
            end
        end
    end
    return already
end

function SyncEngine:sync(config, manifest, incoming, battery_check_fn)
    self.hash_cache = Manifest.loadHashCache(self.cache_path)
    self.hash_cache_dirty = false
    self.hash_cache_pending = 0
    self.completed_files = 0
    self.completed_bytes = 0
    self.total_files = #manifest.files
    self.total_bytes = manifest.total_bytes
    self:writeStatus("preflight")
    self:postServerStatus("preflight")

    local previous = Manifest.loadPreviousManifest(self.manifest_path, self.Json)
    if previous and previous.library_id ~= manifest.library_id then
        return false, _("Server returned a different library; aborted for safety.")
    end

    local old_by_path, incoming_by_path = {}, {}
    if previous then
        for idx, entry in ipairs(previous.files) do
            if Util.safeRelativePath(entry.path) then
                old_by_path[entry.path] = entry
            end
        end
    end
    for idx, entry in ipairs(manifest.files) do
        incoming_by_path[entry.path] = entry
    end

    local owned_by_path = {}
    for path, entry in pairs(old_by_path) do
        owned_by_path[path] = entry
    end

    local additions, backup_needed, to_remove = 0, false, {}
    local expected_by_path = {}
    if not self:safeBookPath(nil, true) then
        return false, _("Destination folder contains a symlink or unsafe path.")
    end

    for idx, entry in ipairs(manifest.files) do
        self.completed_files = idx
        if idx == 1 or idx % 5 == 0 or idx == #manifest.files then
            self:writeStatus("preflight", entry.path)
        end
        local path = self.destination .. "/" .. entry.path
        if not self:safeBookPath(entry.path, false) or not self:safeBookPath(entry.path .. ".partial", false) then
            self:flushHashCache()
            return false, _("Unsafe library path: ") .. entry.path
        end
        local size = self:existingSize(path)
        if size then
            local digest = self:fileHash(path, false, true)
            local old = old_by_path[entry.path]
            local same_new = size == entry.size and digest and digest:lower() == entry.sha256:lower()
            if not same_new then
                self:writeStatus("preflight", entry.path)
                digest = self:fileHash(path, true, true)
                same_new = size == entry.size and digest and digest:lower() == entry.sha256:lower()
            end
            local owned_old = old and size == old.size and digest and digest:lower() == old.sha256:lower()
            if not same_new and not owned_old then
                self:flushHashCache()
                return false, string.format(_("Existing file modified locally: %s. Not overwritten."), entry.path)
            end
            if not same_new then
                expected_by_path[entry.path] = { exists = true, size = size, sha256 = digest }
                additions = additions + entry.size
                if self.backup_sidecars and self:sidecarExists(path) then
                    backup_needed = true
                end
            else
                expected_by_path[entry.path] = { exists = true, size = size, sha256 = digest }
            end
        else
            expected_by_path[entry.path] = { exists = false }
            additions = additions + entry.size
        end
    end
    self:flushHashCache()

    if battery_check_fn then
        local ready, reason = battery_check_fn(additions)
        if not ready then
            return false, reason
        end
    end

    self.completed_files = 0
    self.completed_bytes = 0

    for path, old in pairs(old_by_path) do
        if not incoming_by_path[path] then
            local full = self.destination .. "/" .. path
            if not self:safeBookPath(path, false) then
                return false, _("Unsafe obsolete path; no files removed.")
            end
            local size = self:existingSize(full)
            if size then
                local digest = self:fileHash(full, true, true)
                if size == old.size and digest and digest:lower() == old.sha256:lower() then
                    to_remove[#to_remove + 1] = {
                        path = full,
                        relative = path,
                        expected = { exists = true, size = old.size, sha256 = old.sha256 },
                    }
                    if self.backup_sidecars and self:sidecarExists(full) then
                        backup_needed = true
                    end
                end
            end
        end
    end
    self:flushHashCache()

    local free = self:diskAvailable()
    if not free then
        return false, _("Unable to check available storage space.")
    end
    if additions + config.reserve_bytes > free then
        return false, _("Insufficient free space to respect the configured safety reserve.")
    end
    if backup_needed then
        self:writeStatus("backup-notes")
        local ok, err = self:requestSidecarBackup(config)
        if not ok then
            return false, err
        end
    end
    if not Util.runCommand("mkdir -p " .. Util.shellQuote(self.destination)) then
        return false, _("Destination folder unavailable.")
    end
    if not self:safeBookPath(nil, true) then
        return false, _("Destination folder is unsafe.")
    end

    self.session_bytes = 0
    self.sync_started_at = os.time()
    local local_index = self:buildLocalFileIndex(manifest)
    self:writeStatus("downloading")

    local pending_downloads = {}
    local ownership_dirty = false
    for idx, entry in ipairs(manifest.files) do
        local path = self.destination .. "/" .. entry.path
        local size = self:existingSize(path)
        local handled = false
        if size then
            local digest = self:fileHash(path, false, true)
            local same_new = size == entry.size and digest and digest:lower() == entry.sha256:lower()
            if same_new then
                local sidecar = self:findLocalIdentical(entry, local_index)
                if sidecar and self:sidecarExists(sidecar) and not self:sidecarExists(path) then
                    local sidecar_link = self.lfs.symlinkattributes and self.lfs.symlinkattributes(path .. ".sdr")
                    if sidecar_link and sidecar_link.mode == "link" then
                        self:flushHashCache()
                        return false, _("Sidecar path contains a symlink.")
                    end
                    local cp_cmd = "cp -rp " .. Util.shellQuote(sidecar .. ".sdr") .. " " .. Util.shellQuote(path .. ".sdr")
                    if not Util.runCommand(cp_cmd) then
                        self:flushHashCache()
                        return false, _("Failed to copy local sidecar notes for: ") .. entry.path
                    end
                end
                self.completed_files = self.completed_files + 1
                self.completed_bytes = self.completed_bytes + entry.size
                if not ownershipMatches(owned_by_path[entry.path], entry) then
                    owned_by_path[entry.path] = entry
                    ownership_dirty = true
                end
                handled = true
            end
        else
            local source = self:findLocalIdentical(entry, local_index)
            local partial_size = self:existingSize(path .. ".partial")
            if source and not partial_size then
                self:writeStatus("downloading", entry.path)
                local source_attr = self.lfs.symlinkattributes and self.lfs.symlinkattributes(source)
                if source_attr and source_attr.mode == "link" then
                    self:flushHashCache()
                    return false, _("Local file candidate is a symlink.")
                end
                if not Util.runCommand("mkdir -p " .. Util.shellQuote(path:match("^(.*)/[^/]+$"))) then
                    self:flushHashCache()
                    return false, _("Unable to create library subfolder.")
                end
                local staged = path .. ".partial"
                if not self:safeBookPath(entry.path .. ".partial", false) or self:existingSize(staged) then
                    self:flushHashCache()
                    return false, _("Unmanaged temporary file already exists for: ") .. entry.path
                end
                if not Util.runCommand("cp -p " .. Util.shellQuote(source) .. " " .. Util.shellQuote(staged)) then
                    self:flushHashCache()
                    return false, _("Local copy failed for: ") .. entry.path
                end
                local digest = self:fileHash(staged, true)
                if not digest or digest:lower() ~= entry.sha256:lower() then
                    os.remove(staged)
                    self:flushHashCache()
                    return false, _("Local copy verification failed for: ") .. entry.path
                end
                if not self:expectedTargetMatches(path, expected_by_path[entry.path]) then
                    os.remove(staged)
                    self:flushHashCache()
                    return false, _("Local file changed during sync.")
                end
                if not os.rename(staged, path) then
                    self:flushHashCache()
                    return false, _("Unable to finalize local copy.")
                end
                self:rememberHash(path, digest)
                if self:sidecarExists(source) and not self:sidecarExists(path) then
                    local sidecar_link = self.lfs.symlinkattributes and self.lfs.symlinkattributes(path .. ".sdr")
                    if sidecar_link and sidecar_link.mode == "link" then
                        self:flushHashCache()
                        return false, _("Sidecar path contains a symlink.")
                    end
                    local cp_cmd = "cp -rp " .. Util.shellQuote(source .. ".sdr") .. " " .. Util.shellQuote(path .. ".sdr")
                    if not Util.runCommand(cp_cmd) then
                        self:flushHashCache()
                        return false, _("Failed to copy local sidecar notes for: ") .. entry.path
                    end
                end
                self.completed_files = self.completed_files + 1
                self.completed_bytes = self.completed_bytes + entry.size
                owned_by_path[entry.path] = entry
                ownership_dirty = true
                handled = true
            end
        end

        if not handled then
            pending_downloads[#pending_downloads + 1] = {
                entry = entry,
                path = path,
                expected = expected_by_path[entry.path],
                attempt = 1,
                ready_at = 0,
            }
        end
    end
    self:flushHashCache()
    self:writeStatus("downloading")

    if ownership_dirty and #pending_downloads == 0 and #to_remove == 0 then
        if not Manifest.saveOwnership(self.manifest_path, owned_by_path, manifest.library_id, manifest.snapshot_id) then
            return false, _("Unable to record verified file; retry to resume.")
        end
        ownership_dirty = false
    end

    local small_queue, large_queue = {}, {}
    for _, item in ipairs(pending_downloads) do
        local psize = self:existingSize(item.path .. ".partial")
        if item.entry.size <= (2 * 1024 * 1024) and not psize then
            small_queue[#small_queue + 1] = item
        else
            large_queue[#large_queue + 1] = item
        end
    end

    if #small_queue > 0 then
        local idx_s = 1
        while idx_s <= #small_queue do
            local chunk = {}
            local end_s = math.min(#small_queue, idx_s + 9)
            for k = idx_s, end_s do
                chunk[#chunk + 1] = small_queue[k]
            end
            self:writeStatus("downloading", chunk[1].entry.path)
            local ok_b, err_b, failed = self:downloadSmallBatch(config, chunk, owned_by_path, manifest)
            if not ok_b then
                return false, err_b
            end
            ownership_dirty = false
            for _, fitem in ipairs(failed or {}) do
                large_queue[#large_queue + 1] = fitem
            end
            idx_s = end_s + 1
        end
    end
    pending_downloads = large_queue

    local concurrency = math.max(1, math.min(4, math.floor(tonumber(config.parallel_downloads) or 4)))
    if concurrency == 1 or #pending_downloads <= 1 then
        for idx, item in ipairs(pending_downloads) do
            self:writeStatus("downloading", item.entry.path)
            local initial_partial = self:existingSize(item.path .. ".partial") or 0
            local ok, err = self:downloadFile(config, item.entry, item.expected)
            if not ok then
                return false, err
            end
            self.completed_files = self.completed_files + 1
            self.completed_bytes = self.completed_bytes + item.entry.size
            self:recordSpeedSample(item.entry.size - initial_partial)
            owned_by_path[item.entry.path] = item.entry
            if not Manifest.saveOwnership(self.manifest_path, owned_by_path, manifest.library_id, manifest.snapshot_id) then
                return false, _("Unable to record verified file; retry to resume.")
            end
            ownership_dirty = false
            self:writeStatus("downloading", item.entry.path)
        end
    else
        local ok_pool, pool_err = self:downloadPool(config, pending_downloads, concurrency, owned_by_path, manifest)
        if not ok_pool then
            return false, pool_err
        end
        ownership_dirty = false
    end

    local removed_relatives = {}
    for idx, candidate in ipairs(to_remove) do
        if not self:expectedTargetMatches(candidate.path, candidate.expected) then
            return false, _("Obsolete file changed during sync; preserved.")
        end
        if not os.remove(candidate.path) then
            return false, _("Unable to remove obsolete file; sync paused.")
        end
        removed_relatives[#removed_relatives + 1] = candidate.relative
        owned_by_path[candidate.relative] = nil
        if not Manifest.saveOwnership(self.manifest_path, owned_by_path, manifest.library_id, manifest.snapshot_id) then
            return false, _("Obsolete file removed but ownership journal update failed; retry.")
        end
        ownership_dirty = false
    end
    self:pruneEmptyDirs(removed_relatives)

    if ownership_dirty then
        if not Manifest.saveOwnership(self.manifest_path, owned_by_path, manifest.library_id, manifest.snapshot_id) then
            return false, _("Unable to record verified file; retry to resume.")
        end
    end

    os.remove(incoming)
    self.completed_files = #manifest.files
    self.completed_bytes = manifest.total_bytes
    self:postServerStatus("complete")
    return true, #manifest.files
end

function SyncEngine:writeActiveSlotPids(slots)
    local rows = {}
    for idx, slot in ipairs(slots) do
        local cpid = (Util.readFile(slot.curl_pid_path, 64) or ""):match("(%d+)")
        if cpid then
            rows[#rows + 1] = cpid
        elseif slot.sh_pid then
            rows[#rows + 1] = slot.sh_pid
        end
    end
    if #rows > 0 then
        Util.writeFile(self.active_curl_path, table.concat(rows, "\n") .. "\n")
    else
        os.remove(self.active_curl_path)
    end
end

function SyncEngine:killSlots(slots)
    for idx, slot in ipairs(slots) do
        local cpid = (Util.readFile(slot.curl_pid_path, 64) or ""):match("(%d+)")
        if cpid then
            killProcessIfMatching(cpid)
        end
        if slot.sh_pid then
            killProcessIfMatching(slot.sh_pid)
        end
        os.remove(slot.curl_pid_path)
        os.remove(slot.rc_path)
        os.remove(slot.rc_tmp)
    end
    os.remove(self.active_curl_path)
end

function SyncEngine:downloadSmallBatch(config, batch, owned_by_path, manifest)
    if #batch == 0 then
        return true, nil, {}
    end
    local function qcfg(val)
        return '"' .. tostring(val):gsub('\\', '\\\\'):gsub('"', '\\"') .. '"'
    end
    local cfg_lines = {}
    for idx, item in ipairs(batch) do
        local entry = item.entry
        local path = item.path
        local partial = path .. ".partial"
        if not self:safeBookPath(entry.path, false) or not self:safeBookPath(entry.path .. ".partial", false) then
            return false, _("Unsafe library path; no file overwritten.")
        end
        local parent = path:match("^(.*)/[^/]+$")
        if not Util.runCommand("mkdir -p " .. Util.shellQuote(parent)) then
            return false, _("Unable to create library subfolder.")
        end
        if idx > 1 then
            cfg_lines[#cfg_lines + 1] = "next"
        end
        cfg_lines[#cfg_lines + 1] = "silent"
        cfg_lines[#cfg_lines + 1] = "show-error"
        cfg_lines[#cfg_lines + 1] = "fail"
        cfg_lines[#cfg_lines + 1] = "connect-timeout = 10"
        cfg_lines[#cfg_lines + 1] = "max-time = 600"
        cfg_lines[#cfg_lines + 1] = "speed-limit = 4096"
        cfg_lines[#cfg_lines + 1] = "speed-time = 45"
        cfg_lines[#cfg_lines + 1] = "url = " .. qcfg(self.base_url .. "/v1/files/" .. entry.sha256)
        cfg_lines[#cfg_lines + 1] = "output = " .. qcfg(partial)
    end
    local batch_conf = self.state_dir .. "/batch.conf"
    if not Util.writeFile(batch_conf, table.concat(cfg_lines, "\n") .. "\n") then
        return true, nil, batch
    end
    os.execute("chmod 600 " .. Util.shellQuote(batch_conf) .. " 2>/dev/null")
    self:runCurl("curl --config " .. Util.shellQuote(config.curl_path) .. " --config " .. Util.shellQuote(batch_conf))
    os.remove(batch_conf)

    local retry_items = {}
    local any_saved = false
    for _, item in ipairs(batch) do
        local entry = item.entry
        local partial = item.path .. ".partial"
        if self:existingSize(partial) == entry.size then
            local digest = self:fileHash(partial, true)
            if digest and digest:lower() == entry.sha256:lower() then
                if not self:expectedTargetMatches(item.path, item.expected) then
                    return false, _("Local file changed during transfer: ") .. entry.path
                end
                if not os.rename(partial, item.path) then
                    return false, _("Unable to finalize downloaded file: ") .. entry.path
                end
                self:rememberHash(item.path, digest)
                self.completed_files = self.completed_files + 1
                self.completed_bytes = self.completed_bytes + entry.size
                self:recordSpeedSample(entry.size)
                owned_by_path[entry.path] = entry
                any_saved = true
            else
                os.remove(partial)
                retry_items[#retry_items + 1] = item
            end
        else
            retry_items[#retry_items + 1] = item
        end
    end
    if any_saved then
        if not Manifest.saveOwnership(self.manifest_path, owned_by_path, manifest.library_id, manifest.snapshot_id) then
            return false, _("Unable to record verified file; retry to resume.")
        end
        self:writeStatus("downloading", batch[#batch].entry.path)
    end
    return true, nil, retry_items
end

function SyncEngine:downloadPool(config, queue, concurrency, owned_by_path, manifest)
    local backoffs = { 2, 5 }
    local slots = {}
    local slot_seq = 0
    local last_status_at = 0

    local function completeItem(item, digest, transferred_bytes)
        if not self:expectedTargetMatches(item.path, item.expected) then
            return false, _("Local file changed during transfer: ") .. item.entry.path
        end
        local partial = item.path .. ".partial"
        if not os.rename(partial, item.path) then
            return false, _("Unable to finalize downloaded file: ") .. item.entry.path
        end
        self:rememberHash(item.path, digest)
        self.completed_files = self.completed_files + 1
        self.completed_bytes = self.completed_bytes + item.entry.size
        self:recordSpeedSample(transferred_bytes)
        owned_by_path[item.entry.path] = item.entry
        if not Manifest.saveOwnership(self.manifest_path, owned_by_path, manifest.library_id, manifest.snapshot_id) then
            return false, _("Unable to record verified file; retry to resume.")
        end
        self:writeStatus("downloading", item.entry.path)
        last_status_at = os.time()
        return true
    end

    local function popReadyIndex(now)
        for idx, item in ipairs(queue) do
            if (item.ready_at or 0) <= now then
                return table.remove(queue, idx)
            end
        end
        return nil
    end

    while #queue > 0 or #slots > 0 do
        local now = os.time()
        while #slots < concurrency and #queue > 0 do
            local item = popReadyIndex(now)
            if not item then
                break
            end
            local entry = item.entry
            local path = item.path
            local partial = path .. ".partial"
            if not self:safeBookPath(entry.path, false) or not self:safeBookPath(entry.path .. ".partial", false) then
                self:killSlots(slots)
                return false, _("Unsafe library path; no file overwritten.")
            end
            local parent = path:match("^(.*)/[^/]+$")
            if not Util.runCommand("mkdir -p " .. Util.shellQuote(parent)) then
                self:killSlots(slots)
                return false, _("Unable to create library subfolder.")
            end
            local size = self:existingSize(partial)
            if size and size > entry.size then
                os.remove(partial)
                size = nil
            end
            local finalized = false
            if size == entry.size then
                local digest = self:fileHash(partial)
                if digest and digest:lower() == entry.sha256:lower() then
                    local ok_fin, err_fin = completeItem(item, digest, 0)
                    if not ok_fin then
                        self:killSlots(slots)
                        return false, err_fin
                    end
                    finalized = true
                else
                    os.remove(partial)
                    size = nil
                end
            end

            if not finalized then
                slot_seq = slot_seq + 1
                local rc_path = self.state_dir .. "/slot-" .. tostring(slot_seq) .. ".rc"
                local rc_tmp = rc_path .. ".tmp"
                local curl_pid_path = self.state_dir .. "/slot-" .. tostring(slot_seq) .. ".pid"
                os.remove(rc_path)
                os.remove(rc_tmp)
                os.remove(curl_pid_path)
                local resume_flag = (size and size > 0) and " -C -" or ""
                local curl_cmd = "curl --silent --show-error --fail --connect-timeout 10 --max-time 600"
                    .. " --speed-limit 4096 --speed-time 45 --retry 3 --retry-delay 2 --config "
                    .. Util.shellQuote(config.curl_path) .. resume_flag
                    .. " -o " .. Util.shellQuote(partial)
                    .. " " .. Util.shellQuote(self.base_url .. "/v1/files/" .. entry.sha256)
                local wrapper = "( " .. curl_cmd .. " >/dev/null 2>&1 </dev/null " .. CLOSE_LOW_FDS
                    .. " & cpid=$!; echo $cpid > "
                    .. Util.shellQuote(curl_pid_path)
                    .. "; wait $cpid; printf '%d\\n' $? > " .. Util.shellQuote(rc_tmp)
                    .. " && mv -f " .. Util.shellQuote(rc_tmp) .. " " .. Util.shellQuote(rc_path)
                    .. " ) >/dev/null 2>&1 </dev/null & echo $!"
                local handle = io.popen(wrapper, "r")
                local sh_pid = handle and (handle:read("*l") or ""):match("(%d+)") or nil
                if handle then
                    handle:close()
                end
                local start_t = os.time()
                slots[#slots + 1] = {
                    item = item,
                    partial = partial,
                    start_size = size or 0,
                    rc_path = rc_path,
                    rc_tmp = rc_tmp,
                    curl_pid_path = curl_pid_path,
                    sh_pid = sh_pid,
                    started_at = start_t,
                    last_alive_check = start_t,
                }
                self:writeActiveSlotPids(slots)
            end
        end

        if #slots > 0 then
            Util.sleepMs(250)
            self:writeActiveSlotPids(slots)
            local poll_t = os.time()
            local finished_indices = {}
            for s_idx, slot in ipairs(slots) do
                local rc_raw = Util.readFile(slot.rc_path, 32)
                local rc_num = rc_raw and tonumber(rc_raw:match("(%d+)"))
                if rc_num ~= nil then
                    finished_indices[#finished_indices + 1] = { idx = s_idx, code = rc_num }
                elseif (poll_t - (slot.started_at or poll_t)) > 660 then
                    local cpid = (Util.readFile(slot.curl_pid_path, 64) or ""):match("(%d+)")
                    if cpid then
                        killProcessIfMatching(cpid)
                    end
                    if slot.sh_pid then
                        killProcessIfMatching(slot.sh_pid)
                    end
                    finished_indices[#finished_indices + 1] = { idx = s_idx, code = 124 }
                elseif slot.sh_pid and (poll_t - (slot.last_alive_check or poll_t)) >= 5 then
                    slot.last_alive_check = poll_t
                    if not isPidAlive(slot.sh_pid) then
                        local rc_recheck = Util.readFile(slot.rc_path, 32)
                        local rc_code = rc_recheck and tonumber(rc_recheck:match("(%d+)"))
                        finished_indices[#finished_indices + 1] = { idx = s_idx, code = rc_code or 137 }
                    end
                end
            end

            for f_idx = #finished_indices, 1, -1 do
                local info = finished_indices[f_idx]
                local slot = table.remove(slots, info.idx)
                os.remove(slot.rc_path)
                os.remove(slot.rc_tmp)
                os.remove(slot.curl_pid_path)
                local item = slot.item
                local entry = item.entry
                local fail_err = nil
                if info.code ~= 0 then
                    if slot.start_size and slot.start_size > 0 then
                        os.remove(slot.partial)
                    end
                    fail_err = _("Download interrupted for: ") .. entry.path
                elseif self:existingSize(slot.partial) ~= entry.size then
                    fail_err = _("Size mismatch for: ") .. entry.path
                else
                    local digest = self:fileHash(slot.partial, true)
                    if not digest or digest:lower() ~= entry.sha256:lower() then
                        os.remove(slot.partial)
                        fail_err = _("SHA-256 verification failed for: ") .. entry.path
                    else
                        local ok_fin, err_fin = completeItem(item, digest, entry.size - slot.start_size)
                        if not ok_fin then
                            self:killSlots(slots)
                            return false, err_fin
                        end
                    end
                end
                if fail_err then
                    if item.attempt < 3 then
                        item.attempt = item.attempt + 1
                        item.ready_at = os.time() + (backoffs[item.attempt - 1] or 5)
                        queue[#queue + 1] = item
                    else
                        self:killSlots(slots)
                        return false, fail_err
                    end
                end
            end
            self:writeActiveSlotPids(slots)
            local cur_t = os.time()
            if #slots > 0 and cur_t - last_status_at >= 2 then
                self:writeStatus("downloading", slots[1].item.entry.path)
                last_status_at = cur_t
            end
        elseif #queue > 0 then
            Util.sleepMs(250)
        end
    end

    os.remove(self.active_curl_path)
    return true
end

return SyncEngine
