# <img src="icon.png" alt="" height="42" align="absmiddle"> Library Sync for KOReader

[![Release](https://img.shields.io/github/v/release/inkbound-tools/librarysync.koplugin)](https://github.com/inkbound-tools/librarysync.koplugin/releases/latest)
[![CI](https://img.shields.io/github/actions/workflow/status/inkbound-tools/librarysync.koplugin/ci.yaml?label=CI)](https://github.com/inkbound-tools/librarysync.koplugin/actions/workflows/ci.yaml)
[![KOReader](https://img.shields.io/badge/KOReader-Plugin-2ea44f)](https://github.com/koreader/koreader)
[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)

[![GitHub Sponsors](https://img.shields.io/badge/Sponsor-%E2%9D%A4-ea4aaa?logo=github&style=flat)](https://github.com/sponsors/pierspad) [![Buy Me a Coffee](https://img.shields.io/badge/Buy%20Me%20A%20Coffee-Donate-yellow?logo=buymeacoffee)](https://buymeacoffee.com/pierspad) [![Ko-fi](https://img.shields.io/badge/Ko--fi-Support-ff5e5b?logo=ko-fi)](https://ko-fi.com/pierspad)

Fast offline folder sync plugin for [KOReader](https://github.com/koreader/koreader) (Kindle, Kobo, Boox) paired with [**librarysync-server**](https://github.com/inkbound-tools/librarysync-server).
Mirror selected books over Wi-Fi or Tailscale with one tap—no OPDS, Calibre, or USB cable required.

[How Library Sync decides which books stay on your reader](https://pierspad.com/en/projects/2026-12-16-librarysync-koreader/)

## Quick Start

1. **Install plugin:** Download `librarysync.koplugin-<version>.zip` from [Releases](https://github.com/inkbound-tools/librarysync.koplugin/releases/latest), unzip it into `koreader/plugins/`, and restart KOReader.
2. **Get your pairing token from the server** *(the server generates `client.json` and the `lsync://...` code, **NOT** KOReader)*:
   Open your [**librarysync-server**](https://github.com/inkbound-tools/librarysync-server) Web UI → click **KOReader Pairing** → download `client.json` or copy `lsync://...` (or run `librarysync-server token` on the host).
3. **Pair & Sync:** Copy `client.json` to `koreader/settings/librarysync/client.json` (or open **Tools → Library Sync → Quick setup** in KOReader and paste `lsync://...`), then tap **Sync library now**.

## What happens to your files?

| Action | Result on your e-reader |
| :--- | :--- |
| Selected / dragged above the line on server | Synced to your e-reader |
| Deselected / dragged below the line on server | Removed cleanly on next sync after backing up `.sdr` notes and pruning empty managed folders |
| Personal files sent via **LocalSend**, USB, or KOReader notebooks | **Never touched or deleted** by sync |
| Book deleted manually on device | Restored from server on next sync unless deselected on server first |

## Syncing Outside Home Wi-Fi (Tailscale)

Local home Wi-Fi (`http://<PC-LAN-IP>:8093`) works out of the box with no extra plugins. To sync from anywhere over the internet without port forwarding:

1. Install **Tailscale** on your server host (or expose it via Caddy/Tailscale HTTPS).
2. Install **[koreader-tailscale](https://github.com/victoria-riley-barnett/koreader-tailscale)** on KOReader and sign in to the same tailnet.
3. Add your server's Tailscale IP/domain (e.g., `http://100.x.y.z:8093` or `https://books.example.ts.net`) to `server_urls` during pairing. Library Sync tries LAN first and automatically brings up/routes over Tailscale (`Auto` mode) when only the Tailscale URL is reachable.

## Setup with an AI Agent

Paste this prompt into an AI assistant with access to your computer/e-reader to install and pair the plugin:

```text
Install librarysync.koplugin from https://github.com/inkbound-tools/librarysync.koplugin/releases/latest into my KOReader device's `koreader/plugins/` directory, then pair it with my librarysync-server instance (obtain `client.json` or the `lsync://...` pairing code from librarysync-server's Web UI "KOReader Pairing" button or `librarysync-server token`, write `koreader/settings/librarysync/client.json`, and verify connection).
```

## Advanced Reference

See [`docs/ADVANCED.md`](docs/ADVANCED.md) for LAN vs Tailscale routing, the bundled CLI server vs `librarysync-server`, parallel stream & `.sdr` safety internals, translations, and `make ci`.

## Contributing

Bug reports and pull requests are welcome. See [CONTRIBUTING.md](CONTRIBUTING.md).

## AI Disclosure

Developed with assistance from language models for code, tests, and documentation.

## License

See [LICENSE](LICENSE).
