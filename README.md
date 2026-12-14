# Library Sync for KOReader

[![Release](https://img.shields.io/github/v/release/pierspad/librarysync.koplugin)](https://github.com/pierspad/librarysync.koplugin/releases/latest)
[![CI](https://img.shields.io/github/actions/workflow/status/pierspad/librarysync.koplugin/ci.yaml?label=CI)](https://github.com/pierspad/librarysync.koplugin/actions/workflows/ci.yaml)
[![KOReader](https://img.shields.io/badge/KOReader-Plugin-2ea44f)](https://github.com/koreader/koreader)
[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)

[![GitHub Sponsors](https://img.shields.io/badge/Sponsor-%E2%9D%A4-ea4aaa?logo=github&style=flat)](https://github.com/sponsors/pierspad) [![Buy Me a Coffee](https://img.shields.io/badge/Buy%20Me%20A%20Coffee-Donate-yellow?logo=buymeacoffee)](https://buymeacoffee.com/pierspad) [![Ko-fi](https://img.shields.io/badge/Ko--fi-Support-ff5e5b?logo=ko-fi)](https://ko-fi.com/pierspad)

One-tap offline folder sync for [KOReader](https://github.com/koreader/koreader) — mirror a curated folder from your own server without OPDS feeds or Calibre.

## Features

- Mirrors a server-selected folder (`Selected/`) onto your e-reader, preserving subfolders.
- Resumable HTTP `Range` downloads + SHA-256 verification + local hash cache.
- Never deletes personal documents, notebooks, or `.sdr` reading notes (backs up `.sdr` before updating/removing managed books).
- Zero server duplication (`select` uses symlinks).
- English UI + 10 translations (`de`, `es`, `fr`, `it`, `ja`, `pl`, `pt`, `pt_BR`, `ru`, `zh_CN`).

## Requirements

- **KOReader** on Kindle, Kobo, PocketBook, Boox, or Linux, plus Python 3.10+ (or Docker) on your server.
- **Optional:** Tailscale KOReader plugin — only needed if your server URL uses a Tailscale `100.64.0.0/10` IP or `*.ts.net` host (`Tailscale mode: Auto`). Over local LAN or HTTPS, no extra plugin is required.

## Quick Start

1. **Server:**
   ```sh
   python3 server/library_server.py init --config ./server.json --root ~/Books --bind 0.0.0.0 --port 8093
   python3 server/library_server.py select --config ./server.json --all
   python3 server/library_server.py serve --config ./server.json
   ```
   *(Docker & `systemd` examples are in [`server/`](server/).)*
2. **KOReader:** Download `librarysync.koplugin-<version>.zip` from [Releases](https://github.com/pierspad/librarysync.koplugin/releases/latest), extract into `koreader/plugins/`, and restart KOReader.
3. **Sync:** Open **Tools → Library Sync → Settings**, set **Server URL** and **Access token** (from `server.json`), run **Test server connection**, then tap **Sync library now**.

## Development

```sh
make ci   # luacheck, LuaJIT unit tests, Python server tests, E2E sync test, i18n check, ZIP build
```

## Contributing

Bug reports and pull requests are welcome. See [CONTRIBUTING.md](CONTRIBUTING.md).

## AI Disclosure

Developed with assistance from language models for code, tests, and documentation.

## License

See [LICENSE](LICENSE).
