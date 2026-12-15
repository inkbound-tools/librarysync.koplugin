# Advanced Reference

Detailed connection modes, server options, sync internals, and development checks for **Library Sync**.

## LAN vs Tailscale Connections

| Where are you? | Server URL to use | Tailscale plugin needed? |
| :--- | :--- | :--- |
| Same home Wi-Fi (LAN) | `http://<PC-LAN-IP>:8093` (e.g. `http://192.168.1.10:8093`) | No |
| Anywhere over internet | `http://<PC-TAILSCALE-IP>:8093` (`100.x.y.z`) | Yes — install [**koreader-tailscale**](https://github.com/victoria-riley-barnett/koreader-tailscale) (`Auto` turns it on only for `100.64.0.0/10` / `*.ts.net`) |

In **Tools → Library Sync**, you can test connectivity with **Test server connection** and switch between LAN and Tailscale URLs or let `Auto` manage Tailscale routing when connecting to `100.64.0.0/10` or `*.ts.net` addresses.

## Bundled CLI Server vs Full Web UI Server

Choose the server that fits your setup:

| Option | Best for | Features & Usage |
| :--- | :--- | :--- |
| [**librarysync-server**](https://github.com/inkbound-tools/librarysync-server) *(recommended)* | Most users, NAS/Docker/Podman setups | Full Web UI with cover previews, inline reader preview, e-reader capacity presets, drag-to-select curation, **KOReader Pairing** (`client.json` / `lsync://...` generator), Docker/GHCR images, and `systemd` support. |
| **Bundled lightweight CLI server** ([`server/library_server.py`](../server/library_server.py)) | Minimal zero-dependency Python hosts | Single-script server (`python3 server/library_server.py start ~/Books`, zero `pip` packages) with built-in Web GUI, LAN/Tailscale URLs, token & `lsync://...` output (`--write-client-json client.json` optional). See [`server/`](../server/) for `Dockerfile`, `docker-compose.example.yml`, `server.example.json`, and `library-sync.service.example`. |

## Performance & Safety Details

- **Parallel HTTP/1.1 keep-alive streams & batching:** Downloads up to **4** concurrent streams (default **2** for optimal flash I/O on e-readers, configurable `1–4`) and batches small books over persistent HTTP/1.1 keep-alive connections (`curl --next`) so hundreds of small EPUBs/manga chapters transfer in seconds without TLS handshake overhead.
- **Suspend / resume wake-lock safety:** Holds an active sleep/screensaver guard during preflight and transfers, cleans up safely on suspend (`onSuspend`/`onResume`), and uses bounded subprocess timeouts so e-readers never freeze if Wi-Fi drops mid-sync.
- **SHA-256 verification & cache:** Verifies downloaded files against server SHA-256 checksums and uses FUSE/vfat-safe `size:mtime` caching to skip unchanged books quickly without re-hashing every file.
- **`.sdr` sidecar backups:** Before replacing or removing a managed book, the plugin backs up its `.sdr` reading-progress/annotations folder to the server so notes are never lost.
- **Empty-folder pruning & personal-file isolation:** Removes only empty directories that were created for managed sync content; personal documents, USB/LocalSend transfers, and KOReader notebooks are never touched or deleted.
- **Translations:** Available in 10+ languages: English plus `de`, `es`, `fr`, `it`, `ja`, `pl`, `pt`, `pt_BR`, `ru`, `zh_CN`.

## Development & CI

Run the full verification and packaging suite locally:

```sh
make ci   # luacheck, LuaJIT unit tests, Python server tests, E2E parallel sync test, i18n check, ZIP build
```
