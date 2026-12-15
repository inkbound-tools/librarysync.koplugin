package.path = "./lua/?.lua;./spec/?.lua;" .. package.path

package.preload["gettext"] = function()
    return function(s) return s end
end

local Util = require("ls_util")
local Config = require("ls_config")
local Manifest = require("ls_manifest")
local SyncEngine = require("ls_sync")
local Json = require("json_helper")

local function quote(s)
    return "'" .. tostring(s):gsub("'", "'\\''") .. "'"
end

local lfs = {
    attributes = function(path)
        local ok, out = Util.runCommand("stat -c '%F|%s|%Y|%i|%d' " .. quote(path) .. " 2>/dev/null")
        if not ok then return nil end
        local mode, size, mtime, ino, dev = out:match("([^|]+)|([^|]+)|([^|]+)|([^|]+)|([^|]+)")
        if not mode then return nil end
        return {
            mode = mode:match("regular") and "file" or (mode:match("directory") and "directory" or "other"),
            size = tonumber(size),
            modification = tonumber(mtime),
            ino = tonumber(ino),
            dev = tonumber(dev),
        }
    end,
    symlinkattributes = function(path)
        local ok, out = Util.runCommand("stat -c '%F' " .. quote(path) .. " 2>/dev/null")
        if not ok then return nil end
        if out:match("symbolic link") then return { mode = "link" } end
        return { mode = out:match("directory") and "directory" or "file" }
    end,
    rmdir = function(path)
        local ok, err = Util.runCommand("rmdir " .. quote(path) .. " 2>/dev/null")
        if ok then return true end
        return nil, err
    end,
}

-- 1. runCommand exit codes
local ok0, out0 = Util.runCommand("printf 'hello'")
assert(ok0 == true and out0 == "hello", "runCommand exit 0 failed")
local ok1, out1 = Util.runCommand("printf 'boom'; exit 7")
assert(ok1 == false and out1 == "boom", "runCommand exit 7 failed")

-- 2. safeRelativePath checks
assert(Util.safeRelativePath("Books/Dune.epub") == true)
assert(Util.safeRelativePath("../escape.pdf") == false)
assert(Util.safeRelativePath("/abs.pdf") == false)
assert(Util.safeRelativePath("Books/Note.sdr/meta.lua") == false)
assert(Util.safeRelativePath("bad\\path.pdf") == false)

-- 3. Tailscale URL detection
assert(Util.isTailscaleUrl("http://100.119.67.78:8093") == true)
assert(Util.isTailscaleUrl("https://mybox.tailnet.ts.net:8443") == true)
assert(Util.isTailscaleUrl("http://192.168.1.10:8093") == false)
assert(Util.isTailscaleUrl("http://100.63.0.1:8093") == false)

-- 4. Config validation & NUL/newline rejection under LuaJIT 2.1
local temp = "/tmp/ls_unit_" .. tostring(os.time())
os.execute("rm -rf " .. quote(temp) .. " && mkdir -p " .. quote(temp .. "/state"))
local client_json = temp .. "/state/client.json"
Util.writeFile(client_json, '{"version":1,"library_id":"lib1","token":"secret_token_123456","base_urls":["http://192.168.1.5:8093"],"max_bytes":1073741824,"reserve_bytes":536870912}')
local cfg, cerr = Config.load{
    settings = {},
    client_json_path = client_json,
    default_destination = temp .. "/Library",
    Json = Json,
}
assert(cfg and not cerr, "Config.load from client.json failed: " .. tostring(cerr))
assert(cfg.parallel_downloads == 2, "default parallel_downloads must be 2")
assert(Config.shouldUseTailscale(cfg) == false, "LAN IP must not require Tailscale in auto mode")

local bad_cfg, _ = Config.load{
    settings = { server_url = "http://192.168.1.5:8093", token = "bad\0token" },
    default_destination = temp .. "/Library",
    Json = Json,
}
assert(bad_cfg == nil, "NUL token must be rejected")

-- 4b. Quick setup parser (lsync:// pairing code, JSON, URL|TOKEN, bounds)
local pairing_code = "lsync://eyJ1IjpbImh0dHA6Ly8xOTIuMTY4LjEuMTA6ODA5MyIsImh0dHA6Ly8xMDAuNjQuMC41OjgwOTMiXSwidCI6InNlY3JldF90b2tlbl8xMjM0NTYiLCJwIjozfQ"
local q1, qerr1 = Config.parseQuickSetup(pairing_code, Json)
assert(q1 and not qerr1, "lsync:// parse failed: " .. tostring(qerr1))
assert(#q1.base_urls == 2 and q1.token == "secret_token_123456" and q1.parallel_downloads == 3)
local q2, qerr2 = Config.parseQuickSetup('{"server_url":"http://192.168.1.9:8093","token":"tok_abc123"}', Json)
assert(q2 and not qerr2 and q2.base_urls[1] == "http://192.168.1.9:8093" and q2.token == "tok_abc123")
local q3, qerr3 = Config.parseQuickSetup("http://100.70.1.2:8093|tok_xyz789", Json)
assert(q3 and not qerr3 and q3.base_urls[1] == "http://100.70.1.2:8093" and q3.token == "tok_xyz789")
assert(Config.parseQuickSetup("bad input", Json) == nil)
assert(Config.load{
    settings = { server_url = "http://192.168.1.5:8093", token = "ok_token", parallel_downloads = 99 },
    default_destination = temp .. "/Library",
    Json = Json,
}.parallel_downloads == 4, "parallel_downloads must clamp to 4")

-- 5. Checksum cache + newline filename roundtrip + ownership journal
local engine = SyncEngine:new{
    destination = temp .. "/Library",
    state_dir = temp .. "/state",
    lfs = lfs,
    Json = Json,
}
local odd = temp .. "/sample\nfile.bin"
assert(Util.writeFile(odd, "ODD!"))
engine.hash_cache = {}
local d1 = engine:fileHash(odd)
assert(d1 and #d1 == 64)
engine.hash_cache = Manifest.loadHashCache(engine.cache_path)
assert(engine.hash_cache[odd] and engine.hash_cache[odd].hash == d1, "hash cache must roundtrip newline paths")

-- Legacy 4-field FUSE/vfat cache entries must survive inode changes, and .partial must never persist
local odd_hex = Util.hexEncode(odd)
local odd_attr = lfs.attributes(odd)
local expected_sig = tostring(odd_attr.size) .. ":" .. tostring(odd_attr.modification)
local legacy_line = odd_hex .. "\t" .. expected_sig .. ":999999:21\t" .. d1 .. "\n"
local partial_path = temp .. "/book.pdf.partial"
assert(Util.writeFile(partial_path, "PART"))
assert(Util.writeFile(engine.cache_path, legacy_line .. Util.hexEncode(partial_path) .. "\t4:1700000000\t" .. d1 .. "\n"))
local sha_called = 0
local fake_ino = {
    attributes = function(path)
        local a = lfs.attributes(path)
        if a then
            a.ino = 12345678
            a.dev = 999
        end
        return a
    end,
    symlinkattributes = lfs.symlinkattributes,
}
local fuse_engine = SyncEngine:new{
    destination = temp .. "/Library",
    state_dir = temp .. "/state",
    lfs = fake_ino,
    Json = Json,
}
local orig_run_tracked = SyncEngine.runTrackedCommand
fuse_engine.runTrackedCommand = function(self_e, cmd)
    sha_called = sha_called + 1
    return orig_run_tracked(self_e, cmd)
end
fuse_engine.hash_cache = Manifest.loadHashCache(fuse_engine.cache_path)
assert(fuse_engine.hash_cache[partial_path] == nil, ".partial cache entries must be ignored")
assert(fuse_engine.hash_cache[odd] and fuse_engine.hash_cache[odd].signature == expected_sig,
    "legacy 4-field signature must normalize to size:mtime")
assert(fuse_engine:fileHash(odd) == d1 and sha_called == 0, "FUSE inode change must still hit cache")
assert(fuse_engine:fileHash(partial_path) and fuse_engine.hash_cache[partial_path] == nil, ".partial must not cache")

local entries = {
    ["alpha/one.pdf"] = { path = "alpha/one.pdf", size = 4, mtime = 1, sha256 = string.rep("a", 64) },
    ["beta/two.pdf"] = { path = "beta/two.pdf", size = 8, mtime = 2, sha256 = string.rep("b", 64) },
}
assert(Manifest.saveOwnership(engine.manifest_path, entries, "lib1", "snap1"))
local loaded = Manifest.loadPreviousManifest(engine.manifest_path, Json)
assert(loaded and #loaded.files == 2, "ownership journal roundtrip failed")

-- 6. cancelActiveCurl safety
Util.writeFile(engine.active_curl_path, "999999\n")
engine:cancelActiveCurl()

-- 7. Empty directory pruning after obsolete file removal
local prune_dest = temp .. "/PruneLibrary"
local prune_state = temp .. "/prune_state"
assert(Util.runCommand("mkdir -p " .. quote(prune_dest .. "/Manga/OldSeries") .. " " .. quote(prune_state)))
local prune_engine = SyncEngine:new{
    destination = prune_dest,
    state_dir = prune_state,
    lfs = lfs,
    Json = Json,
    backup_sidecars = false,
}
local vol1_rel = "Manga/OldSeries/vol1.cbz"
local vol1_full = prune_dest .. "/" .. vol1_rel
assert(Util.writeFile(vol1_full, "CBZ_VOL1"))
local vol1_attr = lfs.attributes(vol1_full)
local vol1_hash = prune_engine:fileHash(vol1_full)
assert(vol1_attr and vol1_hash)
assert(Manifest.saveOwnership(prune_engine.manifest_path, {
    [vol1_rel] = { path = vol1_rel, size = vol1_attr.size, mtime = vol1_attr.modification, sha256 = vol1_hash },
}, "lib_prune", "snap1"))
local prune_incoming = prune_state .. "/incoming.json"
assert(Util.writeFile(prune_incoming, "{}"))
local ok_prune1, err_prune1 = prune_engine:sync(
    { reserve_bytes = 0, parallel_downloads = 1 },
    { library_id = "lib_prune", snapshot_id = "snap2", total_bytes = 0, files = {} },
    prune_incoming
)
assert(ok_prune1, "prune sync 1 failed: " .. tostring(err_prune1))
assert(lfs.attributes(vol1_full) == nil, "vol1.cbz must be deleted")
assert(lfs.attributes(prune_dest .. "/Manga/OldSeries") == nil, "empty OldSeries dir must be pruned")
assert(lfs.attributes(prune_dest .. "/Manga") == nil, "empty Manga parent dir must be pruned")
assert(lfs.attributes(prune_dest) and lfs.attributes(prune_dest).mode == "directory", "destination root must stay intact")

-- 7b. Unmanaged files, notebooks, and .sdr folders preserve Manga/MixedSeries and Manga
assert(Util.runCommand("mkdir -p "
    .. quote(prune_dest .. "/Manga/MixedSeries/vol2.cbz.sdr") .. " "
    .. quote(prune_dest .. "/Manga/SdrOnly/vol3.cbz.sdr")))
local mixed_rel = "Manga/MixedSeries/vol2.cbz"
local mixed_full = prune_dest .. "/" .. mixed_rel
local sdr_only_rel = "Manga/SdrOnly/vol3.cbz"
local sdr_only_full = prune_dest .. "/" .. sdr_only_rel
local unmanaged_book = prune_dest .. "/Manga/MixedSeries/personal_notebook.pdf"
assert(Util.writeFile(mixed_full, "CBZ_VOL2"))
assert(Util.writeFile(sdr_only_full, "CBZ_VOL3"))
assert(Util.writeFile(unmanaged_book, "KEEP_ME"))
assert(Util.writeFile(prune_dest .. "/Manga/MixedSeries/vol2.cbz.sdr/metadata.cbz.lua", "return {}"))
assert(Util.writeFile(prune_dest .. "/Manga/SdrOnly/vol3.cbz.sdr/metadata.cbz.lua", "return {}"))
local mixed_attr = lfs.attributes(mixed_full)
local mixed_hash = prune_engine:fileHash(mixed_full)
local sdr_only_attr = lfs.attributes(sdr_only_full)
local sdr_only_hash = prune_engine:fileHash(sdr_only_full)
assert(Manifest.saveOwnership(prune_engine.manifest_path, {
    [mixed_rel] = { path = mixed_rel, size = mixed_attr.size, mtime = mixed_attr.modification, sha256 = mixed_hash },
    [sdr_only_rel] = { path = sdr_only_rel, size = sdr_only_attr.size, mtime = sdr_only_attr.modification, sha256 = sdr_only_hash },
}, "lib_prune", "snap2"))
assert(Util.writeFile(prune_incoming, "{}"))
local ok_prune2, err_prune2 = prune_engine:sync(
    { reserve_bytes = 0, parallel_downloads = 1 },
    { library_id = "lib_prune", snapshot_id = "snap3", total_bytes = 0, files = {} },
    prune_incoming
)
assert(ok_prune2, "prune sync 2 failed: " .. tostring(err_prune2))
assert(lfs.attributes(mixed_full) == nil, "MixedSeries/vol2.cbz must be deleted")
assert(lfs.attributes(sdr_only_full) == nil, "SdrOnly/vol3.cbz must be deleted")
assert(lfs.attributes(unmanaged_book) ~= nil, "unmanaged notebook/book must be preserved")
assert(lfs.attributes(prune_dest .. "/Manga/MixedSeries/vol2.cbz.sdr/metadata.cbz.lua") ~= nil, ".sdr folder must be preserved")
assert(lfs.attributes(prune_dest .. "/Manga/MixedSeries").mode == "directory", "MixedSeries dir must be preserved")
assert(lfs.attributes(prune_dest .. "/Manga/SdrOnly").mode == "directory", "SdrOnly dir must be preserved when .sdr remains")
assert(lfs.attributes(prune_dest .. "/Manga").mode == "directory", "Manga dir must be preserved when MixedSeries/SdrOnly remain")

-- 7c. Symlink safety: pruneEmptyDirs must never follow or remove symlinked directories
local outside_dir = temp .. "/OutsideTarget"
assert(Util.runCommand("mkdir -p " .. quote(outside_dir .. "/Nested")
    .. " && ln -s " .. quote(outside_dir) .. " " .. quote(prune_dest .. "/Symlinked")))
assert(prune_engine:pruneEmptyDirs({ "Symlinked/Nested/book.epub", "", nil }) == 0)
assert(lfs.attributes(outside_dir .. "/Nested").mode == "directory", "symlinked ancestor must not be pruned")
assert(lfs.symlinkattributes(prune_dest .. "/Symlinked").mode == "link", "symlink itself must not be removed")

-- 8. i18n completeness across all 10 shipped .po catalogues
local i18n = require("ls_i18n")
local pot_ids = i18n.ids("./lua/locale/librarysync.pot")
assert(pot_ids and pot_ids["Library Sync"], "librarysync.pot missing expected keys")
local langs = { "de", "es", "fr", "it", "ja", "pl", "pt", "pt_BR", "ru", "zh_CN" }
for idx, lang in ipairs(langs) do
    local parsed_entries = i18n.parse("./lua/locale/" .. lang .. ".po")
    assert(parsed_entries, "failed to parse locale: " .. lang)
    for id in pairs(pot_ids) do
        assert(parsed_entries[id] and parsed_entries[id] ~= "", "missing translation in " .. lang .. " for: " .. id)
    end
end

-- 9. Anti-freeze pipe-less subprocess & updater checks
local main_src = assert(Util.readFile("./lua/main.lua", 1048576))
local sync_src = assert(Util.readFile("./lua/ls_sync.lua", 1048576))
assert(main_src:find("setDirty%(\"all\", \"full\"%)") ~= nil, "main.lua must force full e-ink refresh")
assert(main_src:find("last_status_changed_at") ~= nil, "main.lua must track stalled sync watchdog")
assert(main_src:find("runInSubProcess%(.-,%s*false%)") ~= nil, "main.lua must spawn subprocesses without pipe")
assert(main_src:find("dismissableRunInSubprocess") == nil, "main.lua must not use blocking Trapper pipe runner")
assert(sync_src:find("cancelActiveCurlAsync") ~= nil, "ls_sync.lua must expose non-blocking cancelActiveCurlAsync")
assert(sync_src:find("CLOSE_LOW_FDS") ~= nil, "ls_sync.lua must close inherited low FDs on background curl")
assert(sync_src:find("isPidAlive") ~= nil, "ls_sync.lua must monitor download slot wrapper PIDs")

local Updater = require("ls_updater")
assert(Updater.isNewer("v0.6.0", "v0.5.1") == true)
assert(Updater.isNewer("v0.5.1", "v0.5.1") == false)
assert(Updater.isNewer("v0.5.0", "0.5.1") == false)
assert(Updater.isNewer("1.0.0", "v0.9.9") == true)

os.execute("rm -rf " .. quote(temp))
print("LuaJIT unit tests passed")
