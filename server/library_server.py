#!/usr/bin/env python3
"""Zero-dependency HTTP book sync server for Library Sync (KOReader plugin)."""
from __future__ import annotations

import argparse
import base64
import hashlib
import hmac
import json
import os
from pathlib import Path, PurePosixPath
import re
import secrets
import socket
import subprocess
import tarfile
import tempfile
import threading
import time
import uuid
from datetime import datetime, timezone
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import urlsplit

DEFAULT_CONFIG = Path("./server.json")
FORMATS = {
    ".pdf", ".epub", ".cbz", ".cbr", ".mobi", ".azw", ".azw3", ".djvu",
    ".fb2", ".txt", ".rtf", ".doc", ".docx", ".png", ".jpg", ".jpeg", ".webp",
}
SIDECAR_LIMIT = 64 * 1024 * 1024


def atomic_json(path: Path, data: object) -> None:
    path.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
    with tempfile.NamedTemporaryFile("w", dir=path.parent, delete=False, encoding="utf-8") as out:
        json.dump(data, out, ensure_ascii=False, indent=2)
        out.write("\n")
        temp = Path(out.name)
    os.chmod(temp, 0o600)
    os.replace(temp, path)


def fingerprint(path: Path) -> list[int]:
    info = path.stat()
    return [info.st_size, info.st_mtime_ns, info.st_ino, info.st_ctime_ns]


def sha256(path: Path) -> str:
    before = fingerprint(path)
    value = hashlib.sha256()
    with path.open("rb") as source:
        for block in iter(lambda: source.read(1024 * 1024), b""):
            value.update(block)
    if before != fingerprint(path):
        raise ValueError("File changed while computing its hash")
    return value.hexdigest()


class Library:
    def __init__(self, config: dict, config_path: Path):
        self.config = config
        self.config_path = config_path
        selection_dir = config.get("selection_dir") or config["library_dir"]
        self.selection = Path(selection_dir).resolve()
        self.canonical = Path(config["library_dir"]).resolve()
        self.cache_path = config_path.parent / "cache" / "hashes.json"
        self.lock = threading.RLock()
        self.entries: dict[str, dict] = {}
        self.last_scan = 0.0
        self.snapshot: dict | None = None
        self._urls: list[str] | None = None
        try:
            self.hashes = json.loads(self.cache_path.read_text())
        except (OSError, ValueError):
            self.hashes = {}

    def _parse_selection(self) -> tuple[bool, bool, list[str]]:
        if "selected_paths" not in self.config:
            return False, False, []
        raw = self.config.get("selected_paths")
        if raw is None:
            return True, True, []
        if not isinstance(raw, list):
            raise ValueError("Invalid selected_paths configuration")
        if "*" in raw:
            return True, True, []
        cleaned = [s.rstrip("/") for s in raw if isinstance(s, str) and s.rstrip("/")]
        return True, False, cleaned

    @staticmethod
    def _path_matches(rel: str, selected_list: list[str]) -> bool:
        return any(rel == sel or rel.startswith(sel + "/") for sel in selected_list)

    @staticmethod
    def _subtree_needed(rel: str, selected_list: list[str]) -> bool:
        return any(rel == sel or rel.startswith(sel + "/") or sel.startswith(rel + "/") for sel in selected_list)

    def urls(self) -> list[str]:
        if self._urls is None:
            self._urls = resolve_urls(self.config)
        return list(self._urls)

    def manifest(self, force: bool = False) -> dict:
        with self.lock:
            if not force and self.snapshot is not None and time.monotonic() - self.last_scan < 3:
                return self.snapshot
            json_mode, select_all, selected_list = self._parse_selection()
            if json_mode:
                if not self.canonical.is_dir():
                    raise ValueError("Library directory is unavailable")
                walk_root = self.canonical
            else:
                if not self.selection.is_dir() or not self.canonical.is_dir():
                    raise ValueError("Library or selection directory is unavailable")
                walk_root = self.selection
            files, entries, names = [], {}, set()
            cache = {}

            def walk(directory: Path, prefix: str, parents: frozenset[Path]) -> None:
                real_dir = directory.resolve(strict=True)
                if real_dir in parents:
                    raise ValueError("Circular symlink detected in selection")
                for child in sorted(directory.iterdir(), key=lambda p: p.name.casefold()):
                    if child.name.startswith(".") or child.name.endswith(".sdr"):
                        continue
                    rel = prefix + child.name
                    if any(ord(c) < 32 for c in rel) or "\\" in rel:
                        raise ValueError("Unsupported filename in selection")
                    physical = child.resolve(strict=True)
                    allowed = (
                        physical.is_relative_to(self.canonical)
                        if json_mode
                        else (physical.is_relative_to(self.canonical) or physical.is_relative_to(self.selection))
                    )
                    if not allowed:
                        raise ValueError("Selection contains a symlink pointing outside the library")
                    if child.is_dir():
                        if not json_mode or select_all or self._subtree_needed(rel, selected_list):
                            walk(child, rel + "/", parents | {real_dir})
                    elif child.is_file() and child.suffix.lower() in FORMATS:
                        if json_mode and not select_all and not self._path_matches(rel, selected_list):
                            continue
                        folded = rel.casefold()
                        if folded in names:
                            raise ValueError("Two paths differ only by letter case")
                        names.add(folded)
                        stamp = fingerprint(physical)
                        old = self.hashes.get(str(physical))
                        digest = old["sha256"] if old and old["fingerprint"] == stamp else sha256(physical)
                        cache[str(physical)] = {"fingerprint": stamp, "sha256": digest}
                        item = {"path": rel, "size": stamp[0], "sha256": digest, "mtime": int(child.stat().st_mtime)}
                        files.append(item)
                        entries[digest] = {"physical": physical, "fingerprint": stamp, "size": stamp[0]}

            walk(walk_root, "", frozenset())
            total = sum(item["size"] for item in files)
            if total > int(self.config["max_bytes"]):
                raise ValueError("Selection exceeds configured max_bytes limit")
            snapshot_id = hashlib.sha256(json.dumps(files, ensure_ascii=False, sort_keys=True).encode()).hexdigest()
            self.snapshot = {
                "version": 1,
                "library_id": self.config["library_id"],
                "snapshot_id": snapshot_id,
                "max_bytes": int(self.config["max_bytes"]),
                "reserve_bytes": int(self.config["reserve_bytes"]),
                "total_bytes": total,
                "files": files,
            }
            self.entries = entries
            self.hashes = cache
            atomic_json(self.cache_path, cache)
            self.last_scan = time.monotonic()
            return self.snapshot

    def catalog(self) -> dict:
        with self.lock:
            if not self.canonical.is_dir():
                raise ValueError("Library directory is unavailable")
            json_mode, select_all, selected_list = self._parse_selection()
            legacy_selected: set[str] = set()
            if not json_mode and self.selection.is_dir():
                for entry in self.selection.iterdir():
                    if entry.name.startswith(".") or entry.name.endswith(".sdr"):
                        continue
                    physical = entry.resolve(strict=True)
                    if physical.is_relative_to(self.canonical) or physical.is_relative_to(self.selection):
                        legacy_selected.add(entry.name)

            def count_dir(directory: Path, prefix: str, parents: frozenset[Path]) -> tuple[int, int, int, int]:
                real_dir = directory.resolve(strict=True)
                if real_dir in parents:
                    raise ValueError("Circular symlink detected in library")
                f_count, b_count, sf_count, sb_count = 0, 0, 0, 0
                for child in sorted(directory.iterdir(), key=lambda p: p.name.casefold()):
                    if child.name.startswith(".") or child.name.endswith(".sdr"):
                        continue
                    rel = prefix + child.name
                    if any(ord(c) < 32 for c in rel) or "\\" in rel:
                        raise ValueError("Unsupported filename in library")
                    physical = child.resolve(strict=True)
                    if not physical.is_relative_to(self.canonical):
                        raise ValueError("Library contains a symlink pointing outside the library")
                    if child.is_dir():
                        cf, cb, csf, csb = count_dir(child, rel + "/", parents | {real_dir})
                        f_count += cf
                        b_count += cb
                        sf_count += csf
                        sb_count += csb
                    elif child.is_file() and child.suffix.lower() in FORMATS:
                        sz = physical.stat().st_size
                        f_count += 1
                        b_count += sz
                        top_name = rel.split("/", 1)[0]
                        is_sel = (
                            (select_all or self._path_matches(rel, selected_list))
                            if json_mode
                            else (top_name in legacy_selected)
                        )
                        if is_sel:
                            sf_count += 1
                            sb_count += sz
                return f_count, b_count, sf_count, sb_count

            items = []
            total_files, total_bytes = 0, 0
            total_selected_files, total_selected_bytes = 0, 0
            root_real = self.canonical.resolve(strict=True)
            for child in sorted(self.canonical.iterdir(), key=lambda p: p.name.casefold()):
                if child.name.startswith(".") or child.name.endswith(".sdr"):
                    continue
                if any(ord(c) < 32 for c in child.name) or "\\" in child.name:
                    raise ValueError("Unsupported filename in library")
                physical = child.resolve(strict=True)
                if not physical.is_relative_to(self.canonical):
                    raise ValueError("Library contains a symlink pointing outside the library")
                if child.is_dir():
                    fc, bc, sfc, sbc = count_dir(child, child.name + "/", frozenset({root_real}))
                    is_sel = (
                        (
                            select_all
                            or self._path_matches(child.name, selected_list)
                            or any(s.startswith(child.name + "/") for s in selected_list)
                        )
                        if json_mode
                        else (child.name in legacy_selected)
                    )
                    items.append(
                        {
                            "name": child.name,
                            "path": child.name,
                            "is_dir": True,
                            "files": fc,
                            "bytes": bc,
                            "selected": is_sel,
                        }
                    )
                elif child.is_file() and child.suffix.lower() in FORMATS:
                    sz = physical.stat().st_size
                    fc, bc = 1, sz
                    is_sel = (
                        (select_all or self._path_matches(child.name, selected_list))
                        if json_mode
                        else (child.name in legacy_selected)
                    )
                    sfc, sbc = (1, sz) if is_sel else (0, 0)
                    items.append(
                        {
                            "name": child.name,
                            "path": child.name,
                            "is_dir": False,
                            "files": 1,
                            "bytes": sz,
                            "selected": is_sel,
                        }
                    )
                else:
                    continue
                total_files += fc
                total_bytes += bc
                total_selected_files += sfc
                total_selected_bytes += sbc

            return {
                "library_dir": str(self.canonical),
                "max_bytes": int(self.config["max_bytes"]),
                "reserve_bytes": int(self.config["reserve_bytes"]),
                "selection_mode": "json" if json_mode else "symlink",
                "selected_all": select_all if json_mode else (bool(items) and all(i["selected"] for i in items)),
                "selected_paths": self.config.get("selected_paths") if json_mode else sorted(legacy_selected),
                "total_files": total_files,
                "total_bytes": total_bytes,
                "total_selected_files": total_selected_files,
                "total_selected_bytes": total_selected_bytes,
                "items": items,
            }

    def ui_catalog(self) -> dict:
        data = self.catalog()
        urls = self.urls()
        data["ok"] = True
        data["urls"] = urls
        data["pairing_code"] = build_pairing_code(urls, self.config["token"])
        return data

    def client_config(self) -> dict:
        return {
            "version": 1,
            "library_id": self.config["library_id"],
            "base_urls": self.urls(),
            "token": self.config["token"],
            "max_bytes": int(self.config["max_bytes"]),
            "reserve_bytes": int(self.config["reserve_bytes"]),
        }

    def update_selection(self, selected_paths: object) -> dict:
        with self.lock:
            if selected_paths is None:
                normalized: list[str] | None = None
            elif isinstance(selected_paths, list):
                if selected_paths == ["*"]:
                    normalized = ["*"]
                else:
                    cleaned_list: list[str] = []
                    for raw in selected_paths:
                        if not isinstance(raw, str):
                            raise ValueError("Selection entries must be relative path strings")
                        if raw.startswith("/") or "\\" in raw or any(ord(c) < 32 for c in raw) or raw == "*":
                            raise ValueError(f"Unsafe path in selection: {raw}")
                        rel = raw.rstrip("/")
                        if not rel or "//" in rel:
                            raise ValueError(f"Invalid path in selection: {raw}")
                        parts = PurePosixPath(rel).parts
                        if not parts or any(
                            part in ("", ".", "..") or part.startswith(".") or part.endswith(".sdr")
                            for part in parts
                        ):
                            raise ValueError(f"Unsafe path in selection: {raw}")
                        cur = self.canonical
                        try:
                            for part in parts:
                                cur = cur / part
                                if cur.is_symlink():
                                    resolved_part = cur.resolve(strict=True)
                                    if not resolved_part.is_relative_to(self.canonical):
                                        raise ValueError(f"Path escapes library via symlink: {rel}")
                            physical = cur.resolve(strict=True)
                        except (OSError, RuntimeError) as exc:
                            raise ValueError(f"Path not found in library: {rel}") from exc
                        if not physical.is_relative_to(self.canonical):
                            raise ValueError(f"Path escapes library: {rel}")
                        if cur.is_file() and cur.suffix.lower() not in FORMATS:
                            raise ValueError(f"Unsupported file format: {rel}")
                        canonical_rel = "/".join(parts)
                        if canonical_rel not in cleaned_list:
                            cleaned_list.append(canonical_rel)
                    normalized = cleaned_list
            else:
                raise ValueError("selected_paths must be null or a list of relative paths")

            prev_config = dict(self.config)
            prev_snapshot = self.snapshot
            prev_entries = self.entries
            prev_hashes = self.hashes
            prev_last_scan = self.last_scan
            new_config = dict(self.config)
            new_config["selected_paths"] = normalized
            self.config = new_config
            try:
                self.manifest(force=True)
            except Exception:
                self.config = prev_config
                self.snapshot = prev_snapshot
                self.entries = prev_entries
                self.hashes = prev_hashes
                self.last_scan = prev_last_scan
                raise
            atomic_json(self.config_path, self.config)
            return self.ui_catalog()

    def file(self, digest: str) -> dict | None:
        with self.lock:
            self.manifest()
            entry = self.entries.get(digest)
            if entry is not None and fingerprint(entry["physical"]) != entry["fingerprint"]:
                raise ValueError("File changed on server; retry sync")
            return entry

    def backup_sidecars(self, body, length: int) -> dict:
        destination = Path(self.config["sidecar_backup_dir"])
        destination.mkdir(parents=True, exist_ok=True, mode=0o700)
        fd, name = tempfile.mkstemp(prefix=".incoming-", dir=destination)
        temp = Path(name)
        try:
            with os.fdopen(fd, "wb") as out:
                remaining = length
                digest = hashlib.sha256()
                while remaining:
                    block = body.read(min(1024 * 1024, remaining))
                    if not block:
                        raise ValueError("Incomplete sidecar backup upload")
                    out.write(block)
                    digest.update(block)
                    remaining -= len(block)
                out.flush()
                os.fsync(out.fileno())
            count, total = 0, 0
            with tarfile.open(temp, "r:*") as archive:
                for member in archive:
                    path = PurePosixPath(member.name)
                    if path.is_absolute() or ".." in path.parts or not (member.isdir() or member.isfile()):
                        raise ValueError("Unsafe path or entry type in sidecar backup")
                    if member.isfile():
                        if not any(part.endswith(".sdr") for part in path.parts[:-1]):
                            raise ValueError("Sidecar backup only accepts files inside .sdr folders")
                        count += 1
                        total += member.size
                        if count > 10000 or total > SIDECAR_LIMIT:
                            raise ValueError("Sidecar backup exceeds size or file count limit")
            if not count:
                return {"ok": True, "stored": False, "files": 0, "sha256": digest.hexdigest()}
            stamp = datetime.now(timezone.utc).strftime("%Y%m%dT%H%M%S")
            target = destination / f"sidecars-{stamp}-{time.time_ns()}.tar"
            os.replace(temp, target)
            for old in sorted(destination.glob("sidecars-*.tar"), key=lambda p: p.name, reverse=True)[10:]:
                old.unlink()
            return {"ok": True, "stored": True, "files": count, "sha256": digest.hexdigest()}
        finally:
            temp.unlink(missing_ok=True)


class FastHTTPServer(ThreadingHTTPServer):
    daemon_threads = True
    allow_reuse_address = True


def detect_lan_ip() -> str:
    try:
        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as sock:
            sock.connect(("8.8.8.8", 80))
            ip = sock.getsockname()[0]
            if ip and not ip.startswith("127."):
                return ip
    except OSError:
        pass
    return "127.0.0.1"


def detect_tailscale_ip() -> str | None:
    try:
        proc = subprocess.run(["tailscale", "ip", "-4"], capture_output=True, text=True, timeout=2)
        if proc.returncode == 0:
            for line in proc.stdout.splitlines():
                candidate = line.strip()
                if re.fullmatch(r"100\.\d+\.\d+\.\d+", candidate):
                    return candidate
    except (OSError, subprocess.SubprocessError):
        pass
    return None


def build_pairing_code(urls: list[str], token: str) -> str:
    payload = json.dumps({"u": urls, "t": token}, separators=(",", ":"), ensure_ascii=False).encode("utf-8")
    encoded = base64.urlsafe_b64encode(payload).decode("ascii").rstrip("=")
    return "lsync://" + encoded


def resolve_urls(config: dict) -> list[str]:
    port = int(config.get("port", 8093))
    bind = config.get("bind") or ["0.0.0.0"]
    urls: list[str] = []
    if any(addr in ("0.0.0.0", "::", "") for addr in bind):
        ts_ip = detect_tailscale_ip()
        lan_ip = detect_lan_ip()
        if ts_ip:
            urls.append(f"http://{ts_ip}:{port}")
        if lan_ip != "127.0.0.1" and f"http://{lan_ip}:{port}" not in urls:
            urls.append(f"http://{lan_ip}:{port}")
    else:
        for addr in bind:
            url = f"http://{addr}:{port}"
            if url not in urls:
                urls.append(url)
    if not urls:
        urls.append(f"http://127.0.0.1:{port}")
    return urls


UI_HTML = """<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>Library Sync</title>
<style>
:root{--bg:#0d1117;--card:#161b22;--line:#30363d;--fg:#e6edf3;--muted:#8b949e;--accent:#3b82f6;--ok:#22c55e;--warn:#f59e0b;--err:#ef4444}
*{box-sizing:border-box}
body{margin:0;font-family:system-ui,-apple-system,Segoe UI,Roboto,sans-serif;background:var(--bg);color:var(--fg);line-height:1.45}
.wrap{max-width:980px;margin:0 auto;padding:24px 16px 48px}
.card{background:var(--card);border:1px solid var(--line);border-radius:10px;padding:18px;margin-bottom:16px}
.row{display:flex;gap:10px;align-items:center;flex-wrap:wrap}
.between{justify-content:space-between}
h1,h2{margin:0 0 8px;font-size:1.25rem}
h2{font-size:1.05rem}
.muted{color:var(--muted);font-size:.9rem}
.mono{font-family:ui-monospace,SFMono-Regular,Menlo,monospace;font-size:.85rem;word-break:break-all}
input,button{font:inherit;border-radius:8px;border:1px solid var(--line);padding:8px 12px;background:#0d1117;color:var(--fg)}
input:focus{outline:2px solid var(--accent);border-color:transparent}
button{cursor:pointer;background:#21262d;font-weight:600}
button:hover{border-color:#58a6ff}
button.primary{background:var(--accent);border-color:var(--accent);color:#fff}
button.primary:disabled{opacity:.5;cursor:not-allowed}
.bar{height:10px;background:#0d1117;border:1px solid var(--line);border-radius:999px;overflow:hidden;margin:10px 0 6px}
.fill{height:100%;background:var(--ok);transition:width .2s}
.fill.warn{background:var(--warn)}
.fill.err{background:var(--err)}
table{width:100%;border-collapse:collapse;margin-top:8px}
th,td{text-align:left;padding:10px 8px;border-bottom:1px solid var(--line);font-size:.92rem}
th{color:var(--muted);font-weight:600;font-size:.8rem;text-transform:uppercase;letter-spacing:.03em}
tr:hover td{background:rgba(255,255,255,.02)}
.badge{display:inline-block;padding:2px 8px;border-radius:999px;font-size:.78rem;font-weight:600;border:1px solid var(--line)}
.badge.sync{color:#86efac;border-color:#166534;background:rgba(34,197,94,.12)}
.badge.only{color:var(--muted);background:rgba(139,148,158,.08)}
.codebox{background:#0d1117;border:1px solid var(--line);border-radius:8px;padding:10px;margin:8px 0}
.msg{margin-top:8px;font-size:.9rem}
.msg.err{color:#fca5a5}
.msg.ok{color:#86efac}
.hidden{display:none}
.right{text-align:right}
</style>
</head>
<body>
<div class="wrap">
  <div id="auth-view" class="card" style="max-width:460px;margin:48px auto">
    <h1>Library Sync</h1>
    <p class="muted">Enter your server Access Token to manage synced folders and pair KOReader.</p>
    <form id="auth-form" class="row">
      <input id="token-input" type="password" placeholder="Access token" autocomplete="off" style="flex:1;min-width:220px" required>
      <button type="submit" class="primary">Unlock</button>
    </form>
    <div id="auth-error" class="msg err hidden"></div>
  </div>

  <div id="app-view" class="hidden">
    <div class="card row between">
      <div>
        <h1>Library Sync</h1>
        <div id="lib-dir" class="mono muted"></div>
      </div>
      <div class="row">
        <span id="mode-badge" class="badge"></span>
        <button id="btn-logout" type="button">Lock</button>
      </div>
    </div>

    <div class="card">
      <div class="row between">
        <strong>Reader capacity</strong>
        <span id="cap-label" class="mono"></span>
      </div>
      <div class="bar"><div id="cap-fill" class="fill" style="width:0%"></div></div>
      <div class="row between muted" style="font-size:.85rem">
        <span id="cap-files"></span>
        <span id="cap-reserve"></span>
      </div>
    </div>

    <div class="card">
      <div class="row between">
        <input id="search" type="search" placeholder="Filter folders or books..." style="flex:1;min-width:200px">
        <div class="row">
          <button id="btn-all" type="button">Select all</button>
          <button id="btn-clear" type="button">Clear</button>
          <button id="btn-save" type="button" class="primary">Save selection</button>
        </div>
      </div>
      <div id="save-status" class="msg hidden"></div>
      <table>
        <thead>
          <tr>
            <th style="width:36px"><input id="chk-master" type="checkbox" aria-label="Toggle all visible"></th>
            <th>Folder / Book</th>
            <th>Status</th>
            <th class="right">Files</th>
            <th class="right">Size</th>
          </tr>
        </thead>
        <tbody id="catalog-body"></tbody>
      </table>
    </div>

    <div class="card">
      <h2>Connect KOReader</h2>
      <div class="muted">Server URL(s): <span id="urls-list" class="mono"></span></div>
      <div class="codebox mono" id="pairing-code"></div>
      <div class="row">
        <button id="btn-copy" type="button">Copy lsync:// code</button>
        <button id="btn-download" type="button">Download client.json</button>
        <span id="connect-status" class="msg hidden" style="margin:0"></span>
      </div>
    </div>
  </div>
</div>
<script>
(() => {
  const KEY = "ls_token";
  const $ = (id) => document.getElementById(id);
  let state = { catalog: null, selectAll: false, selected: new Set() };

  function fmtBytes(b) {
    if (b >= 1024 ** 3) return (b / 1024 ** 3).toFixed(2) + " GiB";
    if (b >= 1024 ** 2) return (b / 1024 ** 2).toFixed(1) + " MiB";
    if (b >= 1024) return (b / 1024).toFixed(0) + " KiB";
    return b + " B";
  }

  function showMsg(el, text, cls) {
    el.textContent = text;
    el.className = "msg " + cls;
  }

  async function api(path, opts = {}) {
    const token = sessionStorage.getItem(KEY) || "";
    const headers = Object.assign({}, opts.headers || {}, { Authorization: "Bearer " + token });
    const res = await fetch(path, Object.assign({}, opts, { headers }));
    const data = await res.json().catch(() => ({}));
    if (res.status === 401) {
      sessionStorage.removeItem(KEY);
      $("app-view").classList.add("hidden");
      $("auth-view").classList.remove("hidden");
      throw new Error(data.error || "Invalid access token");
    }
    if (!res.ok) throw new Error(data.error || ("Request failed (" + res.status + ")"));
    return data;
  }

  function renderCapacity() {
    const c = state.catalog;
    if (!c) return;
    let bytes = 0, files = 0;
    for (const item of c.items) {
      if (state.selectAll || state.selected.has(item.path)) {
        bytes += item.bytes;
        files += item.files;
      }
    }
    const maxB = c.max_bytes || 1;
    const pct = Math.min(100, (bytes / maxB) * 100);
    $("cap-label").textContent = fmtBytes(bytes) + " / " + fmtBytes(maxB);
    const fill = $("cap-fill");
    fill.style.width = pct.toFixed(1) + "%";
    fill.className = "fill" + (bytes > maxB ? " err" : pct > 85 ? " warn" : "");
    $("cap-files").textContent = files + " selected book(s) of " + c.total_files;
    $("cap-reserve").textContent = "Reserve: " + fmtBytes(c.reserve_bytes);
    $("btn-save").disabled = bytes > maxB;
  }

  function renderTable() {
    const c = state.catalog;
    if (!c) return;
    const q = $("search").value.trim().toLowerCase();
    const tbody = $("catalog-body");
    tbody.textContent = "";
    const filtered = c.items.filter((it) => !q || it.name.toLowerCase().includes(q));
    for (const item of filtered) {
      const checked = state.selectAll || state.selected.has(item.path);
      const tr = document.createElement("tr");

      const tdChk = document.createElement("td");
      const chk = document.createElement("input");
      chk.type = "checkbox";
      chk.checked = checked;
      chk.addEventListener("change", () => {
        if (state.selectAll) {
          state.selectAll = false;
          state.selected = new Set(c.items.map((x) => x.path));
        }
        if (chk.checked) state.selected.add(item.path);
        else state.selected.delete(item.path);
        renderCapacity();
        renderTable();
      });
      tdChk.appendChild(chk);

      const tdName = document.createElement("td");
      tdName.textContent = (item.is_dir ? "[Folder] " : "") + item.name;

      const tdStatus = document.createElement("td");
      const badge = document.createElement("span");
      badge.className = "badge " + (checked ? "sync" : "only");
      badge.textContent = checked ? "Sync on reader" : "Library only";
      tdStatus.appendChild(badge);

      const tdFiles = document.createElement("td");
      tdFiles.className = "right mono";
      tdFiles.textContent = String(item.files);

      const tdSize = document.createElement("td");
      tdSize.className = "right mono";
      tdSize.textContent = fmtBytes(item.bytes);

      tr.append(tdChk, tdName, tdStatus, tdFiles, tdSize);
      tbody.appendChild(tr);
    }
    $("chk-master").checked = filtered.length > 0 && filtered.every((it) => state.selectAll || state.selected.has(it.path));
  }

  function applyCatalog(data) {
    state.catalog = data;
    state.selectAll = Boolean(data.selected_all);
    state.selected = new Set(data.items.filter((i) => i.selected).map((i) => i.path));
    $("lib-dir").textContent = data.library_dir;
    $("mode-badge").textContent = data.selected_all ? "Entire library" : "Custom selection";
    $("urls-list").textContent = (data.urls || []).join(", ");
    $("pairing-code").textContent = data.pairing_code || "";
    $("auth-view").classList.add("hidden");
    $("app-view").classList.remove("hidden");
    renderCapacity();
    renderTable();
  }

  async function loadCatalog() {
    const data = await api("/api/ui/catalog");
    applyCatalog(data);
  }

  $("auth-form").addEventListener("submit", async (e) => {
    e.preventDefault();
    $("auth-error").classList.add("hidden");
    sessionStorage.setItem(KEY, $("token-input").value.trim());
    $("token-input").value = "";
    try { await loadCatalog(); }
    catch (err) { showMsg($("auth-error"), err.message, "err"); }
  });

  $("btn-logout").addEventListener("click", () => {
    sessionStorage.removeItem(KEY);
    $("app-view").classList.add("hidden");
    $("auth-view").classList.remove("hidden");
  });

  $("search").addEventListener("input", renderTable);

  $("btn-all").addEventListener("click", () => {
    state.selectAll = true;
    state.selected = new Set((state.catalog?.items || []).map((i) => i.path));
    renderCapacity();
    renderTable();
  });

  $("btn-clear").addEventListener("click", () => {
    state.selectAll = false;
    state.selected.clear();
    renderCapacity();
    renderTable();
  });

  $("chk-master").addEventListener("change", (e) => {
    const q = $("search").value.trim().toLowerCase();
    const visible = (state.catalog?.items || []).filter((it) => !q || it.name.toLowerCase().includes(q));
    if (state.selectAll) {
      state.selectAll = false;
      state.selected = new Set((state.catalog?.items || []).map((i) => i.path));
    }
    for (const item of visible) {
      if (e.target.checked) state.selected.add(item.path);
      else state.selected.delete(item.path);
    }
    renderCapacity();
    renderTable();
  });

  $("btn-save").addEventListener("click", async () => {
    const st = $("save-status");
    st.classList.add("hidden");
    const payload = { selected_paths: state.selectAll ? null : Array.from(state.selected) };
    try {
      const updated = await api("/api/ui/selection", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify(payload),
      });
      applyCatalog(updated);
      showMsg(st, "Selection saved (" + updated.total_selected_files + " files).", "ok");
    } catch (err) {
      showMsg(st, err.message, "err");
    }
  });

  $("btn-copy").addEventListener("click", async () => {
    const code = $("pairing-code").textContent;
    if (!code) return;
    try {
      await navigator.clipboard.writeText(code);
      showMsg($("connect-status"), "Copied pairing code.", "ok");
    } catch {
      showMsg($("connect-status"), "Select and copy the code above.", "err");
    }
  });

  $("btn-download").addEventListener("click", async () => {
    try {
      const cfg = await api("/api/ui/client-config");
      const blob = new Blob([JSON.stringify(cfg, null, 2) + "\\n"], { type: "application/json" });
      const a = document.createElement("a");
      a.href = URL.createObjectURL(blob);
      a.download = "client.json";
      a.click();
      URL.revokeObjectURL(a.href);
    } catch (err) {
      showMsg($("connect-status"), err.message, "err");
    }
  });

  if (sessionStorage.getItem(KEY)) {
    loadCatalog().catch((err) => showMsg($("auth-error"), err.message, "err"));
  }
})();
</script>
</body>
</html>
"""


def handler(library: Library):
    class Handler(BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"
        server_version = "LibrarySyncServer/1"

        def log_message(self, format, *args):  # noqa: A002
            if os.environ.get("LIBRARY_SYNC_QUIET") == "1":
                return
            super().log_message(format, *args)

        def authorized(self) -> bool:
            supplied = self.headers.get("Authorization", "")
            return hmac.compare_digest(supplied, "Bearer " + library.config["token"])

        def json_response(self, code: int, data: dict) -> None:
            body = json.dumps(data, ensure_ascii=False).encode()
            self.send_response(code)
            self.send_header("Content-Type", "application/json; charset=utf-8")
            self.send_header("Content-Length", str(len(body)))
            self.send_header("Cache-Control", "no-store")
            self.end_headers()
            if self.command != "HEAD":
                self.wfile.write(body)

        def html_response(self, code: int, html: str) -> None:
            body = html.encode("utf-8")
            self.send_response(code)
            self.send_header("Content-Type", "text/html; charset=utf-8")
            self.send_header("Content-Length", str(len(body)))
            self.send_header("Cache-Control", "no-store")
            self.send_header("X-Content-Type-Options", "nosniff")
            self.send_header("Referrer-Policy", "no-referrer")
            self.end_headers()
            if self.command != "HEAD":
                self.wfile.write(body)

        def do_HEAD(self):
            self.do_GET()

        def do_GET(self):
            route = urlsplit(self.path)
            if route.path in ("/", "/ui") and not route.query:
                self.html_response(200, UI_HTML)
                return
            if not self.authorized():
                self.json_response(401, {"error": "Authentication required"})
                return
            try:
                if route.query:
                    self.json_response(400, {"error": "Query parameters are not allowed"})
                elif route.path == "/v1/manifest":
                    self.json_response(200, library.manifest())
                elif route.path == "/health":
                    self.json_response(200, {"ok": True, "version": 1})
                elif route.path == "/api/ui/catalog":
                    self.json_response(200, library.ui_catalog())
                elif route.path == "/api/ui/client-config":
                    self.json_response(200, library.client_config())
                elif re.fullmatch(r"/v1/files/[0-9a-f]{64}", route.path):
                    entry = library.file(route.path.rsplit("/", 1)[1])
                    if entry is None:
                        self.json_response(404, {"error": "File not in selection"})
                        return
                    size, start, end = entry["size"], 0, entry["size"] - 1
                    requested = self.headers.get("Range")
                    if requested:
                        match = re.fullmatch(r"bytes=(\d+)-(\d*)", requested)
                        if not match or int(match[1]) >= size or (match[2] and int(match[2]) < int(match[1])):
                            self.send_response(416)
                            self.send_header("Content-Range", f"bytes */{size}")
                            self.send_header("Content-Length", "0")
                            self.end_headers()
                            return
                        start = int(match[1])
                        end = min(int(match[2]), size - 1) if match[2] else size - 1
                    with entry["physical"].open("rb") as source:
                        if fingerprint(entry["physical"]) != entry["fingerprint"]:
                            raise ValueError("File changed during transfer")
                        self.send_response(206 if requested else 200)
                        self.send_header("Content-Type", "application/octet-stream")
                        self.send_header("Content-Length", str(max(0, end - start + 1)))
                        self.send_header("Accept-Ranges", "bytes")
                        self.send_header("ETag", '"' + route.path.rsplit("/", 1)[1] + '"')
                        if requested:
                            self.send_header("Content-Range", f"bytes {start}-{end}/{size}")
                        self.end_headers()
                        if self.command != "HEAD":
                            source.seek(start)
                            remaining = max(0, end - start + 1)
                            while remaining:
                                block = source.read(min(1024 * 1024, remaining))
                                if not block:
                                    break
                                self.wfile.write(block)
                                remaining -= len(block)
                else:
                    self.json_response(404, {"error": "Not found"})
            except (ValueError, FileNotFoundError) as error:
                self.json_response(409, {"error": str(error)})
            except (BrokenPipeError, ConnectionResetError):
                pass

        def do_POST(self):
            if not self.authorized():
                self.json_response(401, {"error": "Authentication required"})
                return
            route = urlsplit(self.path)
            if route.query:
                self.json_response(400, {"error": "Query parameters are not allowed"})
                return
            if route.path == "/api/ui/selection":
                try:
                    length = int(self.headers.get("Content-Length", "0"))
                    if length <= 0 or length > 1024 * 1024:
                        self.json_response(400, {"error": "Invalid selection payload size"})
                        return
                    payload = json.loads(self.rfile.read(length).decode("utf-8"))
                    if not isinstance(payload, dict) or "selected_paths" not in payload:
                        self.json_response(400, {"error": "Missing selected_paths in JSON body"})
                        return
                    self.json_response(200, library.update_selection(payload["selected_paths"]))
                except (ValueError, UnicodeDecodeError) as error:
                    self.json_response(400, {"error": str(error)})
                return
            if route.path != "/v1/sidecars":
                self.json_response(404, {"error": "Not found"})
                return
            try:
                length = int(self.headers.get("Content-Length", "0"))
                if length <= 0 or length > SIDECAR_LIMIT:
                    self.json_response(413, {"error": "Sidecar backup payload exceeds allowed size"})
                    return
                self.json_response(200, library.backup_sidecars(self.rfile, length))
            except (ValueError, tarfile.TarError) as error:
                self.json_response(400, {"error": str(error)})

    return Handler


def initialize(path: Path, library_root: Path, bind: list[str], port: int) -> None:
    if path.exists():
        raise SystemExit(f"Configuration already exists: {path}")
    config = {
        "version": 1,
        "library_id": str(uuid.uuid4()),
        "token": secrets.token_hex(32),
        "library_dir": str(library_root / "Library"),
        "selection_dir": str(library_root / "Selected"),
        "sidecar_backup_dir": str(library_root / "SidecarBackups"),
        "bind": list(dict.fromkeys(bind)),
        "port": port,
        "max_bytes": 40 * 1024 ** 3,
        "reserve_bytes": 4 * 1024 ** 3,
    }
    library_root.mkdir(parents=True, exist_ok=True)
    (library_root / "Library").mkdir(exist_ok=True)
    (library_root / "Selected").mkdir(exist_ok=True)
    atomic_json(path, config)
    print("Created private server configuration:", path)


def select_entries(config: dict, names: list[str] | None) -> None:
    selection = Path(config["selection_dir"])
    canonical = Path(config["library_dir"])
    selection.mkdir(parents=True, exist_ok=True)
    marker = selection / ".selection.json"
    previous = json.loads(marker.read_text()) if marker.exists() else {}

    def valid_name(name: object) -> bool:
        return (
            isinstance(name, str)
            and bool(name)
            and not name.startswith(".")
            and Path(name).name == name
            and "\\" not in name
            and not any(ord(c) < 32 for c in name)
        )

    if not isinstance(previous, dict) or any(
        not valid_name(name) or not isinstance(target, str) for name, target in previous.items()
    ):
        raise ValueError("Invalid selection marker; no symlinks modified")

    wanted = [p.name for p in canonical.iterdir() if not p.name.startswith(".")] if names is None else names
    for name in wanted:
        if not valid_name(name) or not (canonical / name).exists():
            raise ValueError(f"Invalid title in selection: {name}")
        destination = selection / name
        if destination.exists() or destination.is_symlink():
            if not destination.is_symlink() or destination.resolve() != (canonical / name).resolve():
                raise ValueError(f"Selection already contains a conflicting file or folder: {name}")

    for name, old_target in previous.items():
        destination = selection / name
        if name not in wanted and destination.is_symlink() and os.readlink(destination) == old_target:
            destination.unlink()

    current = {}
    for name in wanted:
        destination = selection / name
        target = os.path.relpath(canonical / name, selection)
        if not destination.is_symlink():
            destination.symlink_to(target, target_is_directory=(canonical / name).is_dir())
        current[name] = target

    atomic_json(marker, current)
    print(f"Selected {len(current)} entries; originals remain in {canonical}")


def prepare_quick_start(
    config_path: Path,
    folder: Path,
    bind: list[str],
    port: int,
    max_gb: int,
    reserve_gb: int,
) -> tuple[dict, list[str], str]:
    resolved = folder.expanduser().resolve()
    if not resolved.is_dir():
        raise SystemExit(f"Folder not found or not a directory: {resolved}")
    max_bytes = max(1, min(int(max_gb), 512)) * 1024 ** 3
    reserve_bytes = max(1, min(int(reserve_gb), 64)) * 1024 ** 3
    if config_path.exists():
        config = json.loads(config_path.read_text(encoding="utf-8"))
    else:
        config = {
            "version": 1,
            "library_id": str(uuid.uuid4()),
            "token": secrets.token_hex(32),
            "sidecar_backup_dir": str(config_path.resolve().parent / "SidecarBackups"),
        }
    prev_library_dir = config.get("library_dir")
    config["library_dir"] = str(resolved)
    config["selection_dir"] = str(resolved)
    if "selected_paths" not in config or prev_library_dir != str(resolved):
        config["selected_paths"] = None
    config["bind"] = list(dict.fromkeys(bind))
    config["port"] = int(port)
    config["max_bytes"] = max_bytes
    config["reserve_bytes"] = reserve_bytes
    config.setdefault("sidecar_backup_dir", str(config_path.resolve().parent / "SidecarBackups"))
    atomic_json(config_path, config)

    urls = resolve_urls(config)
    return config, urls, build_pairing_code(urls, config["token"])


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("action", choices=["start", "init", "manifest", "serve", "client-config", "select"])
    parser.add_argument("folder", nargs="?", type=Path, help="Library folder to expose directly (for 'start')")
    parser.add_argument("--config", type=Path, default=DEFAULT_CONFIG)
    parser.add_argument("--root", type=Path, default=Path.home() / "Books")
    parser.add_argument("--bind", action="append", default=[])
    parser.add_argument("--port", type=int, default=8093)
    parser.add_argument("--max-gb", type=int, default=40)
    parser.add_argument("--reserve-gb", type=int, default=4)
    parser.add_argument("--write-client-json", type=Path)
    parser.add_argument("--output", type=Path)
    parser.add_argument("--all", action="store_true", help="Select every entry in library_dir")
    parser.add_argument("--title", action="append", default=[], help="Entry name in library_dir to select; repeatable")
    args = parser.parse_args()

    if args.action == "start":
        target_dir = args.folder if args.folder is not None else args.root
        bind_list = args.bind if args.bind else ["0.0.0.0"]
        config, urls, pairing = prepare_quick_start(
            args.config, target_dir, bind_list, args.port, args.max_gb, args.reserve_gb
        )
        if args.write_client_json is not None:
            atomic_json(
                args.write_client_json,
                {
                    "version": 1,
                    "library_id": config["library_id"],
                    "base_urls": urls,
                    "token": config["token"],
                    "max_bytes": config["max_bytes"],
                    "reserve_bytes": config["reserve_bytes"],
                },
            )
        library = Library(config, args.config)
        library._urls = urls
        try:
            library.manifest(force=True)
        except ValueError as warning:
            print(f"Warning        : {warning} (open Web GUI to select a subset)")
        print("=== Library Sync Server Ready ===")
        print(f"Exposed folder : {config['library_dir']}")
        print(f"Config file    : {args.config.resolve()}")
        print(f"Web GUI        : {urls[0]}/")
        print(f"Server URL(s)  : {', '.join(urls)}")
        print(f"Access token   : {config['token']}")
        print(f"Quick setup    : {pairing}")
        if args.write_client_json is not None:
            print(f"client.json    : {args.write_client_json.resolve()}")
        print("In KOReader    : Tools -> Library Sync -> Quick setup (paste the Quick setup line)")
        print("Or copy client.json to: koreader/settings/librarysync/client.json")
        print("Press Ctrl+C to stop.")
        servers = [FastHTTPServer((address, int(config["port"])), handler(library)) for address in config["bind"]]
        for server in servers[:-1]:
            threading.Thread(target=server.serve_forever, daemon=True).start()
        try:
            servers[-1].serve_forever()
        finally:
            for server in servers:
                server.server_close()
        return

    if args.action == "init":
        bind_list = args.bind if args.bind else ["127.0.0.1"]
        initialize(args.config, args.root.expanduser().resolve(), bind_list, args.port)
        return

    config = json.loads(args.config.read_text())
    if len(config.get("token", "")) < 32 or config["token"].startswith("GENERATED"):
        raise SystemExit("Private token is uninitialized: run 'init' first")

    if args.action == "select":
        if not args.all and not args.title:
            parser.error("specify --all or one or more --title arguments")
        select_entries(config, None if args.all else args.title)
        return

    if args.action == "client-config":
        if args.output is None:
            parser.error("--output is required so credentials are never printed to stdout")
        urls = [f"http://{address}:{config['port']}" for address in config["bind"] if address != "127.0.0.1"]
        if not urls:
            urls = [f"http://{config['bind'][0]}:{config['port']}"]
        atomic_json(
            args.output,
            {
                "version": 1,
                "library_id": config["library_id"],
                "base_urls": urls,
                "token": config["token"],
                "max_bytes": config["max_bytes"],
                "reserve_bytes": config["reserve_bytes"],
            },
        )
        print("Created private client configuration:", args.output)
        return

    library = Library(config, args.config)
    if args.action == "manifest":
        data = library.manifest(force=True)
        if args.output:
            atomic_json(args.output, data)
        print(json.dumps({"files": len(data["files"]), "bytes": data["total_bytes"], "max_bytes": data["max_bytes"]}))
        return

    servers = [FastHTTPServer((address, int(config["port"])), handler(library)) for address in dict.fromkeys(config["bind"])]
    for server in servers[:-1]:
        threading.Thread(target=server.serve_forever, daemon=True).start()
    try:
        servers[-1].serve_forever()
    finally:
        for server in servers:
            server.server_close()


if __name__ == "__main__":
    main()
