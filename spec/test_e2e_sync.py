#!/usr/bin/env python3
"""End-to-end sync test: real Python library_server + real LuaJIT SyncEngine."""
from __future__ import annotations

from http.server import ThreadingHTTPServer
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import threading
import unittest

REPO = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(REPO / "server"))
os.environ["LIBRARY_SYNC_QUIET"] = "1"
from library_server import Library, atomic_json, handler, select_entries  # noqa: E402


LUA_RUNNER = r"""
package.path = "./lua/?.lua;./spec/?.lua;" .. package.path
package.preload["gettext"] = function() return function(s) return s end end

local Util = require("ls_util")
local Config = require("ls_config")
local SyncEngine = require("ls_sync")
local Json = require("json_helper")

local function quote(s) return "'" .. tostring(s):gsub("'", "'\\''") .. "'" end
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

local dest, state_dir, client_json = arg[1], arg[2], arg[3]
local cfg, cerr = Config.load{
    settings = {},
    client_json_path = client_json,
    default_destination = dest,
    Json = Json,
}
assert(cfg, cerr)

local engine = SyncEngine:new{
    destination = cfg.destination,
    state_dir = state_dir,
    lfs = lfs,
    Json = Json,
}
local curl_path, curl_err = engine:curlConfig(cfg.token)
assert(curl_path, curl_err)
cfg.token = nil
cfg.curl_path = curl_path

local manifest, incoming = engine:fetchManifest(cfg)
assert(manifest, tostring(incoming))
local ok, detail = engine:sync(cfg, manifest, incoming)
engine:cleanupCurlConfig()
if not ok then
    io.stderr:write("SYNC_ERR: " .. tostring(detail) .. "\n")
    os.exit(2)
end
print("SYNC_OK:" .. tostring(detail))
"""


class EndToEndSyncTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.root = Path(self.temp.name)
        self.library_dir = self.root / "server/Library"
        self.selection_dir = self.root / "server/Selected"
        self.backups_dir = self.root / "server/SidecarBackups"
        self.library_dir.mkdir(parents=True)
        (self.library_dir / "SciFi").mkdir()
        (self.library_dir / "Comics").mkdir()
        (self.library_dir / "SciFi/Dune.epub").write_bytes(b"DUNE_PAYLOAD_" * 128)
        (self.library_dir / "Comics/Vol1.pdf").write_bytes(b"%PDF-1.4\nVOL1\n")

        self.server_cfg_path = self.root / "server/config/server.json"
        self.server_cfg = {
            "version": 1,
            "library_id": "e2e-lib-1",
            "token": "e2e-secret-token-0123456789abcdef01234567",
            "library_dir": str(self.library_dir),
            "selection_dir": str(self.selection_dir),
            "sidecar_backup_dir": str(self.backups_dir),
            "bind": ["127.0.0.1"],
            "port": 0,
            "max_bytes": 100 * 1024 * 1024,
            "reserve_bytes": 512 * 1024 * 1024,
        }
        atomic_json(self.server_cfg_path, self.server_cfg)
        select_entries(self.server_cfg, None)

        self.lib = Library(self.server_cfg, self.server_cfg_path)
        self.httpd = ThreadingHTTPServer(("127.0.0.1", 0), handler(self.lib))
        self.thread = threading.Thread(target=self.httpd.serve_forever, daemon=True)
        self.thread.start()

        self.dest = self.root / "device/Library"
        self.state_dir = self.root / "device/state"
        self.client_json = self.state_dir / "client.json"
        atomic_json(
            self.client_json,
            {
                "version": 1,
                "library_id": "e2e-lib-1",
                "base_urls": [f"http://127.0.0.1:{self.httpd.server_port}"],
                "token": self.server_cfg["token"],
                "max_bytes": 100 * 1024 * 1024,
                "reserve_bytes": 512 * 1024 * 1024,
            },
        )
        self.runner_path = self.root / "run_sync.lua"
        self.runner_path.write_text(LUA_RUNNER)

    def tearDown(self):
        self.httpd.shutdown()
        self.httpd.server_close()
        self.thread.join()
        self.temp.cleanup()

    def run_sync(self, expect_ok=True):
        proc = subprocess.run(
            ["luajit", str(self.runner_path), str(self.dest), str(self.state_dir), str(self.client_json)],
            cwd=REPO,
            text=True,
            capture_output=True,
        )
        if expect_ok:
            self.assertEqual(proc.returncode, 0, f"stdout={proc.stdout}\nstderr={proc.stderr}")
        return proc

    def test_full_sync_resume_sidecar_backup_and_safe_removal(self):
        # 1. Seed a partial download for Dune.epub to verify Range resume works.
        partial = self.dest / "SciFi/Dune.epub.partial"
        partial.parent.mkdir(parents=True, exist_ok=True)
        full_dune = (self.library_dir / "SciFi/Dune.epub").read_bytes()
        partial.write_bytes(full_dune[:200])

        # Also add an unmanaged personal document that must NEVER be touched.
        personal = self.dest / "PersonalNote.pdf"
        personal.write_bytes(b"my personal document")

        res1 = self.run_sync()
        self.assertIn("SYNC_OK:2", res1.stdout)
        self.assertEqual((self.dest / "SciFi/Dune.epub").read_bytes(), full_dune)
        self.assertFalse(partial.exists())
        self.assertEqual(personal.read_bytes(), b"my personal document")

        # 2. Add a KOReader sidecar .sdr for Comics/Vol1.pdf, then deselect Comics on server.
        sdr = self.dest / "Comics/Vol1.pdf.sdr"
        sdr.mkdir()
        (sdr / "metadata.pdf.lua").write_text("return { page = 12 }\n")
        select_entries(self.server_cfg, ["SciFi"])
        self.lib.manifest(force=True)

        res2 = self.run_sync()
        self.assertIn("SYNC_OK:1", res2.stdout)
        # Old book removed, personal doc untouched, sidecar backed up on server and kept on device.
        self.assertFalse((self.dest / "Comics/Vol1.pdf").exists())
        self.assertTrue((sdr / "metadata.pdf.lua").exists())
        self.assertEqual(personal.read_bytes(), b"my personal document")
        self.assertEqual(len(list(self.backups_dir.glob("sidecars-*.tar"))), 1)

        # 3. Modify SciFi/Dune.epub locally on device: sync must refuse to overwrite it.
        (self.dest / "SciFi/Dune.epub").write_bytes(b"USER_MODIFIED")
        res3 = self.run_sync(expect_ok=False)
        self.assertNotEqual(res3.returncode, 0)
        self.assertIn("Existing file modified locally", res3.stderr)
        self.assertEqual((self.dest / "SciFi/Dune.epub").read_bytes(), b"USER_MODIFIED")

    def test_parallel_pool_multiple_files_and_cache(self):
        batch = self.library_dir / "Batch"
        batch.mkdir()
        for idx in range(1, 7):
            (batch / f"Book{idx:02d}.epub").write_bytes(f"PAYLOAD_{idx}_".encode() * 256)
        select_entries(self.server_cfg, ["Batch"])
        self.lib.manifest(force=True)
        cfg = json.loads(self.client_json.read_text())
        cfg["parallel_downloads"] = 3
        atomic_json(self.client_json, cfg)

        res1 = self.run_sync()
        self.assertIn("SYNC_OK:6", res1.stdout)
        for idx in range(1, 7):
            self.assertEqual((self.dest / f"Batch/Book{idx:02d}.epub").read_bytes(), f"PAYLOAD_{idx}_".encode() * 256)
        status_txt = (self.state_dir / "status.txt").read_text()
        self.assertIn("files_completed=6", status_txt)
        # Re-run hits checksum cache with zero errors and no leftover .partial/.rc files
        res2 = self.run_sync()
        self.assertIn("SYNC_OK:6", res2.stdout)
        self.assertEqual(list(self.state_dir.glob("slot-*")), [])


if __name__ == "__main__":
    unittest.main()
