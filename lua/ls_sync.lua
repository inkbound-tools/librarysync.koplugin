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
        hash_cache = nil,
        base_url = nil,
    }
    obj.manifest_path = obj.state_dir .. "/manifest.json"
    obj.cache_path = obj.state_dir .. "/checksum-cache.tsv"
    obj.status_path = obj.state_dir .. "/status.txt"
    obj.active_curl_path = obj.state_dir .. "/active-curl.pid"
    obj.curl_conf_path = obj.state_dir .. "/curl.conf"
    setmetatable(obj, self)
    return obj
end

function SyncEngine:ensureStateDir()
    local ok = Util.runCommand("mkdir -p " .. Util.shellQuote(self.state_dir)
        .. " && chmod 700 " .. Util.shellQuote(self.state_dir))
    return ok
end

local function isPartialPath(path)
    return type(path) == "string" and path:sub(-8) == ".partial"
end

local function hashSignature(attr)
    return tostring(attr.size or 0) .. ":" .. tostring(attr.modification or 0)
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
    file:write("state=" .. clean(state) .. "\n")
    file:write("updated=" .. os.date("!%Y-%m-%dT%H:%M:%SZ") .. "\n")
    file:write("files_completed=" .. tostring(self.completed_files or 0) .. "\n")
    file:write("files_total=" .. tostring(self.total_files or 0) .. "\n")
    file:write("bytes_completed=" .. tostring(self.completed_bytes or 0) .. "\n")
    file:write("bytes_total=" .. tostring(self.total_bytes or 0) .. "\n")
    if current_path then
        file:write("current_path=" .. clean(current_path) .. "\n")
    end
    if message then
        file:write("message=" .. clean(message) .. "\n")
    end
    file:flush()
    file:close()
    if os.rename(tmp, self.status_path) then
        os.execute("chmod 600 " .. Util.shellQuote(self.status_path) .. " 2>/dev/null")
    else
        os.remove(tmp)
    end
    if self.on_status then
        self.on_status(state, self.completed_files, self.total_files, current_path, message)
    end
end

function SyncEngine:runTrackedCommand(command)
    self:ensureStateDir()
    local pidfile = self.active_curl_path
    local wrapped = command .. " & child_pid=$!; echo $child_pid > " .. Util.shellQuote(pidfile)
        .. "; wait $child_pid; child_result=$?; rm -f " .. Util.shellQuote(pidfile) .. "; exit $child_result"
    return Util.runCommand(wrapped)
end

function SyncEngine:runCurl(command)
    return self:runTrackedCommand(command)
end

function SyncEngine:cancelActiveCurl()
    local pid = (Util.readFile(self.active_curl_path, 64) or ""):match("^%s*(%d+)%s*$")
    if not pid then
        return
    end
    local ok, exe = Util.runCommand("readlink -f /proc/" .. pid .. "/exe 2>/dev/null")
    local ok_comm, comm = Util.runCommand("cat /proc/" .. pid .. "/comm 2>/dev/null")
    local exe_match = ok and exe and (exe:match("/curl%s*$") or exe:match("/sha256sum%s*$") or exe:match("/busybox%s*$"))
    local comm_match = ok_comm and comm and (comm:match("^curl%s*$") or comm:match("^sha256sum%s*$"))
    if exe_match or comm_match then
        os.execute("kill -TERM " .. pid .. " 2>/dev/null; sleep 1; kill -KILL " .. pid .. " 2>/dev/null")
    end
    os.remove(self.active_curl_path)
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

function SyncEngine:cleanupCurlConfig()
    os.remove(self.curl_conf_path)
    os.remove(self.active_curl_path)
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
    for idx, base_url in ipairs(config.base_urls) do
        self.base_url = base_url
        for attempt = 1, 2 do
            local incoming = self.manifest_path .. ".incoming"
            os.remove(incoming)
            local command = "curl --silent --show-error --fail"
                .. " --connect-timeout 10 --max-time 25 --retry 1 --retry-delay 2 --config "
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
        or result.stored ~= true or not Util.isInteger(result.files) or result.files == 0 then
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

        local command = "curl --silent --show-error --fail --connect-timeout 10 --max-time 0"
            .. " --speed-limit 4096 --speed-time 45 --retry 3 --retry-delay 2 --config "
            .. Util.shellQuote(config.curl_path) .. (size and size > 0 and " -C -" or "")
            .. " -o " .. Util.shellQuote(partial)
            .. " " .. Util.shellQuote(self.base_url .. "/v1/files/" .. entry.sha256)
        local ok = self:runCurl(command)
        if not ok then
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

    local local_index = self:buildLocalFileIndex(manifest)
    self:writeStatus("downloading")

    for idx, entry in ipairs(manifest.files) do
        local path = self.destination .. "/" .. entry.path
        self:writeStatus("downloading", entry.path)
        local size = self:existingSize(path)
        if size then
            local digest = self:fileHash(path)
            local same_new = size == entry.size and digest and digest:lower() == entry.sha256:lower()
            if same_new then
                local sidecar = self:findLocalIdentical(entry, local_index)
                if sidecar and self:sidecarExists(sidecar) and not self:sidecarExists(path) then
                    local sidecar_link = self.lfs.symlinkattributes and self.lfs.symlinkattributes(path .. ".sdr")
                    if sidecar_link and sidecar_link.mode == "link" then
                        return false, _("Sidecar path contains a symlink.")
                    end
                    if not Util.runCommand("cp -rp " .. Util.shellQuote(sidecar .. ".sdr") .. " " .. Util.shellQuote(path .. ".sdr")) then
                        return false, _("Failed to copy local sidecar notes for: ") .. entry.path
                    end
                end
                self:rememberHash(path, digest)
            else
                local ok, err = self:downloadFile(config, entry, expected_by_path[entry.path])
                if not ok then
                    return false, err
                end
            end
        else
            local source = self:findLocalIdentical(entry, local_index)
            local partial_size = self:existingSize(path .. ".partial")
            if source and not partial_size then
                local source_attr = self.lfs.symlinkattributes and self.lfs.symlinkattributes(source)
                if source_attr and source_attr.mode == "link" then
                    return false, _("Local file candidate is a symlink.")
                end
                if not Util.runCommand("mkdir -p " .. Util.shellQuote(path:match("^(.*)/[^/]+$"))) then
                    return false, _("Unable to create library subfolder.")
                end
                local staged = path .. ".partial"
                if not self:safeBookPath(entry.path .. ".partial", false) or self:existingSize(staged) then
                    return false, _("Unmanaged temporary file already exists for: ") .. entry.path
                end
                if not Util.runCommand("cp -p " .. Util.shellQuote(source) .. " " .. Util.shellQuote(staged)) then
                    return false, _("Local copy failed for: ") .. entry.path
                end
                local digest = self:fileHash(staged, true)
                if not digest or digest:lower() ~= entry.sha256:lower() then
                    os.remove(staged)
                    return false, _("Local copy verification failed for: ") .. entry.path
                end
                if not self:expectedTargetMatches(path, expected_by_path[entry.path]) then
                    os.remove(staged)
                    return false, _("Local file changed during sync.")
                end
                if not os.rename(staged, path) then
                    return false, _("Unable to finalize local copy.")
                end
                self:rememberHash(path, digest)
                if self:sidecarExists(source) and not self:sidecarExists(path) then
                    local sidecar_link = self.lfs.symlinkattributes and self.lfs.symlinkattributes(path .. ".sdr")
                    if sidecar_link and sidecar_link.mode == "link" then
                        return false, _("Sidecar path contains a symlink.")
                    end
                    if not Util.runCommand("cp -rp " .. Util.shellQuote(source .. ".sdr") .. " " .. Util.shellQuote(path .. ".sdr")) then
                        return false, _("Failed to copy local sidecar notes for: ") .. entry.path
                    end
                end
            else
                local ok, err = self:downloadFile(config, entry, expected_by_path[entry.path])
                if not ok then
                    return false, err
                end
            end
        end

        self.completed_files = self.completed_files + 1
        self.completed_bytes = self.completed_bytes + entry.size
        owned_by_path[entry.path] = entry
        if not Manifest.saveOwnership(self.manifest_path, owned_by_path, manifest.library_id, manifest.snapshot_id) then
            return false, _("Unable to record verified file; retry to resume.")
        end
        self:writeStatus("downloading")
    end

    for idx, candidate in ipairs(to_remove) do
        if not self:expectedTargetMatches(candidate.path, candidate.expected) then
            return false, _("Obsolete file changed during sync; preserved.")
        end
        if not os.remove(candidate.path) then
            return false, _("Unable to remove obsolete file; sync paused.")
        end
        owned_by_path[candidate.relative] = nil
        if not Manifest.saveOwnership(self.manifest_path, owned_by_path, manifest.library_id, manifest.snapshot_id) then
            return false, _("Obsolete file removed but ownership journal update failed; retry.")
        end
    end

    os.remove(incoming)
    return true, #manifest.files
end

return SyncEngine
