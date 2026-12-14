# Library Sync for KOReader

[![Release](https://img.shields.io/github/v/release/pierspad/librarysync.koplugin)](https://github.com/pierspad/librarysync.koplugin/releases/latest)
[![CI](https://img.shields.io/github/actions/workflow/status/pierspad/librarysync.koplugin/ci.yaml?label=CI)](https://github.com/pierspad/librarysync.koplugin/actions/workflows/ci.yaml)
[![KOReader](https://img.shields.io/badge/KOReader-Plugin-2ea44f)](https://github.com/koreader/koreader)
[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)

[![GitHub Sponsors](https://img.shields.io/badge/Sponsor-%E2%9D%A4-ea4aaa?logo=github&style=flat)](https://github.com/sponsors/pierspad) [![Buy Me a Coffee](https://img.shields.io/badge/Buy%20Me%20A%20Coffee-Donate-yellow?logo=buymeacoffee)](https://buymeacoffee.com/pierspad) [![Ko-fi](https://img.shields.io/badge/Ko--fi-Support-ff5e5b?logo=ko-fi)](https://ko-fi.com/pierspad)

One-tap offline folder sync for [KOReader](https://github.com/koreader/koreader) — mirror any folder from your PC, laptop, or NAS onto your e-reader over Wi-Fi or Tailscale without OPDS or Calibre.

## How it works

1. You run a tiny Python script (or Docker container) on the PC/NAS that holds your books. It exposes **only the folder you choose** with a secret access token.
2. On KOReader, the plugin connects to that PC/NAS IP (LAN at home, or Tailscale anywhere), downloads new/updated books with **parallel HTTP streams**, verifies SHA-256 checksums, and keeps personal files and `.sdr` notes safe.

| Where are you? | Server URL to use | Tailscale plugin needed? |
| :--- | :--- | :--- |
| Same home Wi-Fi (LAN) | `http://<PC-LAN-IP>:8093` (e.g. `http://192.168.1.10:8093`) | No |
| Anywhere over internet | `http://<PC-TAILSCALE-IP>:8093` (`100.x.y.z`) | Optional (`Auto` turns it on only for `100.64.0.0/10` / `*.ts.net`) |

## Quick Start (3 steps)

1. **Expose your folder on PC/NAS** — either use the bundled server (`python3 server/library_server.py start ~/Books`, zero pip packages) or deploy the standalone self-hosted companion app [**librarysync-server**](https://github.com/pierspad/librarysync-server) (Docker/Podman/Python with cover previews, inline preview, e-reader capacity presets, and full library browser):
   ```sh
   python3 server/library_server.py start ~/Books
   ```
   It prints your **Web GUI URL** (`http://<PC-IP>:8093/`), **LAN/Tailscale URLs**, **Access token**, and a 1-line **`lsync://...` Quick setup code** (optionally pass `--write-client-json client.json`).
   Open the **Web GUI** (`http://<PC-IP>:8093/`) in any browser to choose which folders or books sync to your e-reader vs stay library-only (no symlink folder needed).
   *(For manual symlink curation, Docker/GHCR images, and `systemd`, see [**librarysync-server**](https://github.com/pierspad/librarysync-server) or [`server/`](server/).)*

2. **Install in KOReader:**
   Download `librarysync.koplugin-<version>.zip` from [Releases](https://github.com/pierspad/librarysync.koplugin/releases/latest), unzip it into `koreader/plugins/`, and restart KOReader.

3. **Pair & Sync on KOReader:**
   - Open **Tools → Library Sync → Quick setup (paste code or JSON)** and paste the `lsync://...` code (or `URL|TOKEN`, or JSON, or copy `client.json` to `koreader/settings/librarysync/client.json`).
   - Tap **Test server connection**, then **Sync library now**.
   - Adjust **Parallel downloads** (`1–4`, default `4`), size limits, or read **Setup guide** anytime in **Tools → Library Sync**.

## Highlights

- **Fast & freeze-free:** Background subprocess UI (instant tap-to-cancel), pipelined parallel downloads with live `MB/s` speed, `HTTP/1.1` keep-alive, and FUSE/vfat-safe `size:mtime` checksum caching.
- **Safe by default:** Never deletes personal documents or notebooks; backs up `.sdr` notes to the server before replacing or removing tracked books, and prunes only empty managed folders.
- **10+ Languages:** English + `de`, `es`, `fr`, `it`, `ja`, `pl`, `pt`, `pt_BR`, `ru`, `zh_CN`.

## Development

```sh
make ci   # luacheck, LuaJIT unit tests, Python server tests, E2E parallel sync test, i18n check, ZIP build
```

## Contributing

Bug reports and pull requests are welcome. See [CONTRIBUTING.md](CONTRIBUTING.md).

## AI Disclosure

Developed with assistance from language models for code, tests, and documentation.

## License

See [LICENSE](LICENSE).
