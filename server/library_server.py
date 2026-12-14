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
        self.selection = Path(config["selection_dir"]).resolve()
        self.canonical = Path(config["library_dir"]).resolve()
        self.cache_path = config_path.parent / "cache" / "hashes.json"
        self.lock = threading.RLock()
        self.entries: dict[str, dict] = {}
        self.last_scan = 0.0
        self.snapshot: dict | None = None
        try:
            self.hashes = json.loads(self.cache_path.read_text())
        except (OSError, ValueError):
            self.hashes = {}

    def manifest(self, force: bool = False) -> dict:
        with self.lock:
            if not force and self.snapshot is not None and time.monotonic() - self.last_scan < 3:
                return self.snapshot
            if not self.selection.is_dir() or not self.canonical.is_dir():
                raise ValueError("Library or selection directory is unavailable")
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
                    if not (physical.is_relative_to(self.canonical) or physical.is_relative_to(self.selection)):
                        raise ValueError("Selection contains a symlink pointing outside the library")
                    if child.is_dir():
                        walk(child, rel + "/", parents | {real_dir})
                    elif child.is_file() and child.suffix.lower() in FORMATS:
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

            walk(self.selection, "", frozenset())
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

        def do_HEAD(self):
            self.do_GET()

        def do_GET(self):
            if not self.authorized():
                self.json_response(401, {"error": "Authentication required"})
                return
            route = urlsplit(self.path)
            try:
                if route.query:
                    self.json_response(400, {"error": "Query parameters are not allowed"})
                elif route.path == "/v1/manifest":
                    self.json_response(200, library.manifest())
                elif route.path == "/health":
                    self.json_response(200, {"ok": True, "version": 1})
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
            if self.path != "/v1/sidecars":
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
    config["library_dir"] = str(resolved)
    config["selection_dir"] = str(resolved)
    config["bind"] = list(dict.fromkeys(bind))
    config["port"] = int(port)
    config["max_bytes"] = max_bytes
    config["reserve_bytes"] = reserve_bytes
    config.setdefault("sidecar_backup_dir", str(config_path.resolve().parent / "SidecarBackups"))
    atomic_json(config_path, config)

    lan_ip = detect_lan_ip()
    ts_ip = detect_tailscale_ip()
    urls: list[str] = []
    if ts_ip:
        urls.append(f"http://{ts_ip}:{port}")
    if lan_ip != "127.0.0.1" and f"http://{lan_ip}:{port}" not in urls:
        urls.append(f"http://{lan_ip}:{port}")
    if not urls:
        urls.append(f"http://127.0.0.1:{port}")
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
        library.manifest(force=True)
        print("=== Library Sync Server Ready ===")
        print(f"Exposed folder : {config['library_dir']}")
        print(f"Config file    : {args.config.resolve()}")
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
