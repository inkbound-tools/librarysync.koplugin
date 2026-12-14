# Library Sync (`librarysync.koplugin`)

One-tap offline folder sync for **KOReader** (Kindle, Kobo, PocketBook, Boox, Linux) paired with a zero-dependency Python book server.

Instead of browsing OPDS feeds and downloading books one by one, you keep your full library organized on your server, maintain a lightweight **Selected** folder (using symlinks so nothing is duplicated), and tap **Tools → Library Sync → Sync library now** in KOReader to mirror those books onto your e-reader.

> **Status:** `v0.1.0` (alpha). Core sync engine, SHA-256 verification, Range resume, and sidecar `.sdr` backup are tested end-to-end under LuaJIT 2.1.

---

## Features

- **Curated folder mirror:** Only books inside your server's `Selected` folder are synced, preserving subfolder layout.
- **No server duplication:** `library_server.py select` uses symlinks pointing back to your canonical `Library` folder.
- **Resumable downloads + SHA-256 verification:** Downloads write to `.partial` files, resume with HTTP `Range`, and atomically replace targets only after SHA-256 matches.
- **Zero-touch safety for personal files:** Personal documents, notebooks, and `.sdr` annotation folders are never deleted. Before removing or replacing an obsolete server-managed book, `.sdr` sidecars are backed up to the server.
- **Local hash cache:** Avoids re-hashing unchanged files across sync runs.
- **Multi-platform & optional Tailscale:** Works over standard LAN/HTTPS out of the box; automatically connects `tailscale.koplugin` when your server URL uses a Tailscale `100.64.0.0/10` IP or `*.ts.net` hostname (configurable in settings).

---

## 1. Install the KOReader Plugin

1. Download `librarysync.koplugin-vX.Y.Z.zip` from the [GitHub Releases](https://github.com/pierspad/librarysync.koplugin/releases) page.
2. Extract it into KOReader's `plugins/` folder so you have `koreader/plugins/librarysync.koplugin/main.lua`.
3. Restart KOReader.

---

## 2. Run the Companion Server

Requires **Python 3.10+** (no third-party packages required), or Docker/Podman using `server/Dockerfile`.

```sh
# 1. Initialize server config and generate a random Bearer token
python3 server/library_server.py init --config ./server.json --root ~/Books --bind 0.0.0.0 --port 8093

# 2. Select all folders in ~/Books/Library (or pass --title "Comics" --title "SciFi")
python3 server/library_server.py select --config ./server.json --all

# 3. Verify the manifest
python3 server/library_server.py manifest --config ./server.json

# 4. Start the server
python3 server/library_server.py serve --config ./server.json
```

See [server/docker-compose.example.yml](server/docker-compose.example.yml) and [server/library-sync.service.example](server/library-sync.service.example) for container and `systemd` setups.

---

## 3. Configure in KOReader

Open **Tools (🔧) → Library Sync → Settings** and set:

- **Server URL:** e.g. `http://192.168.1.10:8093` or `http://100.x.y.z:8093`
- **Access token:** the `token` generated in `server.json`
- **Destination:** optional custom folder (defaults to `<home_dir>/Library`)
- **Tailscale mode:** `Auto` (default), `Always`, or `Never`

Alternatively, you can generate a `client.json` file with `python3 server/library_server.py client-config --config ./server.json --output client.json` and place it in `<koreader_settings_dir>/librarysync/client.json`.

Then tap **Tools → Library Sync → Sync library now** (or bind the `Sync library now` Dispatcher action to a gesture).

---

## Development & Testing

```sh
make ci
```

This runs:
1. `luacheck lua`
2. LuaJIT 2.1 unit tests (`spec/test_util_and_manifest.lua`)
3. Python server unit tests (`server/test_library_server.py`)
4. End-to-end sync tests (`spec/test_e2e_sync.py` running `luajit` against the real HTTP server)
5. `msgfmt --check` on translations (`lua/locale/*.po`)
6. Package build & verification (`build/librarysync.koplugin-*.zip`)
