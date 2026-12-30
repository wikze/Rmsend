# Rmsend

[![License](https://img.shields.io/badge/License-Apache_2.0-blue.svg)](../../LICENSE)
[![Version](https://img.shields.io/badge/Version-v2.0.3-teal.svg)](../../app/assets/CHANGELOG.md)
[![Build](https://github.com/wikze/Rmsend/actions/workflows/build_rmsend.yml/badge.svg)](https://github.com/wikze/Rmsend/actions/workflows/build_rmsend.yml)
[![Based on LocalSend](https://img.shields.io/badge/Based_on-LocalSend_v1.19.2-orange.svg)](https://github.com/localsend/localsend)

[简体中文](../../README.md) | **English**

**Rmsend** is a **remote-transfer fork** of [**LocalSend**](https://github.com/localsend/localsend) (`v1.19.2`, Apache License 2.0) — a **Windows ↔ Android** file transfer, instant chat and clipboard sync tool supporting LAN direct transfer, remote file transfer, large-file transfer, cable-free sharing and end-to-end encryption.

**Keywords**: LocalSend remote transfer edition · LocalSend alternative · Windows Android file transfer · phone to PC file transfer · PC to phone file transfer · free open-source file transfer · LAN file transfer · Wi-Fi file sharing · remote file transfer · WAN transfer · large file transfer · cable-free transfer · P2P file transfer · WebRTC · TURN · end-to-end encryption · clipboard sync

It stays **100% LAN-interoperable with official LocalSend** (same port `53317`, multicast addresses `224.0.0.167` / `ff12::fd3a:e420`, and v2 HTTP mTLS; installs side-by-side as `org.rmsend.rmsend_app` / `rmsend_app.exe`) and adds WAN P2P transfer: **no server needed** (public MQTT over WSS + free **ExpressTURN** relay + ≤ 2 MB encrypted signaling fallback), **more powerful with your own server** (self-hosted Rust signaling + `coturn`, server-level device identity & claim, owner approval for new devices, channel config sync, single-address onboarding, server direct relay), plus **clipboard sync** for trusted LAN devices and personal channels (including Android **Shizuku** background monitoring and a Quick Settings tile), and **optional Android background receive** (an opt-in `connectedDevice` foreground service).

> **Documentation**: see [docs/CURRENT_STATUS.md](../../docs/CURRENT_STATUS.md) for current status and verification boundaries, [docs/HISTORY.md](../../docs/HISTORY.md) for history and archives, and [server/README.md](../../server/README.md) for server deployment, environment variables and the trust model.
>
> **Version & verification boundary**: `app/pubspec.yaml` is currently `2.0.3+73`; this round's changes are recorded in the **Unreleased** section at the top of `app/assets/CHANGELOG.md` (version number unchanged). "New in this round" below refers to this round's commit and is based on the current source. **On-device end-to-end file reception on Android has not been confirmed this round** and should not be treated as verified on real hardware.

---

## Core Features

| Module | What it does |
| --- | --- |
| **LAN / Public Dual-Mode Send View** | The Send tab is split into **LAN / Public** views. When a peer is reachable on both, **LAN direct transfer is preferred** by default to save data; a manual *Force WAN* toggle is also available. |
| **100% LocalSend-compatible LAN** | Same port `53317`, multicast addresses (`224.0.0.167` / `ff12::fd3a:e420`) and v2 HTTP mTLS protocol, so files can be exchanged directly with official LocalSend on a LAN. Independent package name / data directory (`org.rmsend.rmsend_app`, `rmsend_app.exe`) allows side-by-side installation. |
| **Zero-Server Public Signaling + Free TURN** | *Zero-Server* mode uses public MQTT over WSS with multi-broker failover, mandatory channel password, hashed opaque topics and full-frame `ChaCha20-Poly1305` E2E encryption. A built-in TURN guide recommends **ExpressTURN** (no credit card; bare `host:port` is normalized to `turn:`, comma-separated URLs supported) with Cloudflare Realtime TURN as an alternative. When NAT traversal fails and no TURN is configured, **≤ 2 MB** files fall back to encrypted signaling. |
| **Server Control Plane & Channel Sync (new)** | Server-level **Ed25519 device identities**: the first device claims ownership; later devices show a 6-digit code and wait for owner approval (valid 10 minutes); device list and revocation included. The server authoritatively manages channel names, encrypted password blobs and deletion tombstones; clients sync incrementally by `revision` and handle `config.changed` pushes. **Single-address onboarding** accepts a server address or `rmsend://server?d=...` link; the entry URL is changed on the server side and synced. Local preferences such as enabled state, download directory, notifications, drafts and chat history are **not synced across devices**. |
| **Server Direct Relay (new)** | For `ws` channels on a self-hosted server, WAN files within a threshold (default **32 MB**, adjustable on the Channels tab, 0 disables) prefer **E2E-encrypted binary direct relay** without hole punching. Larger files still use WebRTC P2P / TURN; if P2P fails, ≤ 2 MB files fall back to encrypted signaling. |
| **WAN Transfer Progress & Cancel (new)** | Dedicated **WAN Transfer** progress page plus a floating pill: live speed, ETA, overall/per-file progress and the active route (server direct relay / P2P / TURN relay / encrypted signaling fallback). Cancel send/receive, keep running in background, and open the download folder in one tap (see [docs/CURRENT_STATUS.md](../../docs/CURRENT_STATUS.md) for what cancellation covers on each route and known gaps). Unified CrossFile reading supports Android `content://` URIs and reports readable errors. |
| **Android Background Receive (new, opt-in)** | Enabled manually under **Settings → Background receive**. Uses the `flutter_foreground_task` 10.0.0 `connectedDevice` foreground service with a silent persistent notification to keep WAN signaling alive while backgrounded or locked. Guides for notification permission, battery optimization exemption, HyperOS autostart / power saving / recent-task lock, and truthful degraded states. **Does not start on boot and does not promise automatic background acceptance**; after swiping away, force-stop or reboot, receiving is not guaranteed. See [docs/CURRENT_STATUS.md](../../docs/CURRENT_STATUS.md) for on-device acceptance status. |
| **WebRTC P2P + TURN Fallback** | WAN transfers try STUN hole punching first and fall back to free TURN (ExpressTURN recommended) or self-hosted `coturn`. Foreground keepalive notifications on both ends, instant reconnect on Wi-Fi ↔ 5G switches, and a configurable WAN large-file warning threshold (default 50 MB, 0 disables). |
| **Trusted LAN Clipboard & Background Sync** | Sync clipboard across explicitly trusted LAN peers without joining any channel (strict mutual TLS fingerprint verification, plaintext HTTP rejected, unified `messageId` deduplication). Android adds a *Push clipboard* Quick Settings tile, an optional persistent silent push notification, and optional **Shizuku** background monitoring. |
| **Server Profiles, Guest Tickets & One-Tap Import** | Server management lives in both Channels and Settings: reusable profiles, live connection tests, and one-step sync of edits to linked channels. Sharing with friends defaults to **single-channel scoped guest tickets** (`tkt_`); full-server export is password-encrypted (`rmsend://server?e=...`); guides and AI prompts support one-tap config-string import. |
| **Password-Protected Multi-Channel WAN** | Configure multiple self-hosted servers, zero-server public channels or friend-shared channels (`serverUrl + channelId + password`) at once. `PBKDF2-HMAC-SHA256` + `HKDF-SHA256` derive auth tokens (sent via `X-Channel-Auth` / `Authorization: Bearer` headers, never in URL logs) and `ChaCha20-Poly1305` E2E keys. |
| **Per-Channel Chat Tab** | Each public channel has its own room (plus a LAN room compatible with LocalSend `.txt` messages): instant E2E text, per-room local persistence, short-lived in-memory server replay, clickable URLs, one-tap copy, and inline file attachments. Desktop supports `Enter` to send / `Shift+Enter` for a newline. |
| **Privacy-Bounded Clipboard Sync** | Clipboard sync during remote transfers is **hard-restricted to personal channels** (blocked on shared channels in code). Continuous 1.2 s polling is **OFF by default** (zero idle timer); optional **Shizuku** background sync. Mobile defaults to one-shot sync on app open / foreground return (Xiaomi/HyperOS friendly), with anti-loop protection and an Android notification Copy button. |
| **Offline QR Import & Safe Sharing** | Import via `rmsend://channel?d=...` links and QR codes; duplicate imports can overwrite or keep both. Sharing strips personal-channel flags and TURN relay credentials by default. Android has a native offline camera & gallery scanner built on **CameraX + ZXing Core** with **no Google Mobile Services dependency**. |
| **Android Notifications & Live Updates (new)** | Android 16+ Live Updates / HyperOS Super Island show transfer progress and offer direct **Accept / Decline** actions on incoming-file notifications. The persistent notification text updates live with channel connection state (also in release builds); all notification small icons use a monochrome quicktile silhouette. |
| **In-App Updater & Deployment Guides** | GitHub Release update check with streaming **SHA-256** verification; built-in **Free TURN guide (ExpressTURN / Cloudflare)**, manual self-hosting guide and a customizable **AI deployment prompt**. |

---

## Comparison: LocalSend vs Rmsend

| Feature | LocalSend (`v1.19.2`) | Rmsend (Zero-Server Mode) | Rmsend (Self-Hosted Mode) |
| --- | --- | --- | --- |
| **App ID / Coexistence** | `org.localsend.localsend_app` | `org.rmsend.rmsend_app` (side-by-side) | `org.rmsend.rmsend_app` (side-by-side) |
| **LAN Transfer (`53317`)** | v2 HTTP/HTTPS + multicast | **100% compatible, untouched** | **100% compatible, untouched** |
| **Remote Transfer / WAN** | None (experimental, disabled) | Public MQTT-over-WSS failover (full-frame E2E encrypted) | Self-hosted Axum Rust signaling (`X-Channel-Auth` headers) |
| **NAT Traversal / Relay** | — | STUN + **Free TURN (ExpressTURN recommended)** + ≤ 2 MB encrypted fallback | STUN + self-hosted `coturn` / Free TURN + ≤ 2 MB encrypted fallback + server direct relay (default ≤ 32 MB) |
| **Server Control Plane** | — | No server needed | Device identity / claim, owner approval, incremental channel config sync, device revocation, entry URL sync |
| **Android Background Receive** | — | Opt-in `connectedDevice` foreground service (notification permission & battery-optimization guidance) | Same, using self-hosted server signaling |
| **WAN Transfer Progress** | — | Progress page / floating pill, live speed & ETA, cancel send/receive controls | Same + server direct relay |
| **Chat & Offline Queue** | LAN `.txt` prompt | Isolated E2E channel chat + local history | Isolated E2E chat + local history + in-memory server offline replay |
| **Clipboard Sync** | None | Trusted LAN mTLS / personal channel + Android Tile / **Shizuku** | Trusted LAN mTLS / personal channel + Android Tile / **Shizuku** |
| **Server Profiles & Sharing** | — | No server needed | Reusable profiles, single-channel `tkt_` guest tickets, encrypted backups `rmsend://server?e=...` |
| **QR & Updates** | No QR, no built-in updater | CameraX + ZXing offline QR + GitHub updater (SHA-256) | Same + in-app guides & AI deployment prompt |

### Main Features at a Glance

1. **Multi-channel encrypted WAN**: configure multiple self-hosted servers, zero-server public channels or friend-shared channels, with `PBKDF2-HMAC-SHA256` + `HKDF-SHA256` key derivation and `ChaCha20-Poly1305` E2E encryption (no plaintext downgrade for password-protected channels). Auth tokens are sent in `X-Channel-Auth` / `Authorization: Bearer` headers, never in URL logs.
2. **LAN / Public dual-mode & data-saving routing**: the Send tab separates LAN and public peers; dual-online peers prefer LAN by default, with a manual *Force WAN* toggle and WAN large-file warning.
3. **Server control plane & single-address onboarding (new)**: server-level Ed25519 device identities (private keys stay in local secure storage); the first device claims ownership, later devices get a 6-digit code and wait for owner approval. The server owns channel config; clients sync incrementally by `revision` and resolve write conflicts with `If-Match` CAS. Includes device list / revocation, entry URL sync and `rmsend://server?d=...` import. The single-address input recognizes bare addresses, server import links and single-channel links.
4. **Server direct relay, WAN progress & cancel (new)**: a self-hosted server carries E2E-encrypted binary direct relay for WAN files within the configurable threshold (default 32 MB); a dedicated **WAN Transfer** page and floating pill show live speed, ETA, file progress and route, with cancel send/receive controls, background running and open-download-folder actions (known cancellation gaps: [docs/CURRENT_STATUS.md](../../docs/CURRENT_STATUS.md)). Unified CrossFile reading supports Android `content://` files; signaling control frames never reuse a dead connection, and after returning to foreground or starting the background service, disconnected channels are retried after a 600 ms debounce.
5. **Android background receive (new, user opt-in)**: Settings → Background receive uses the `flutter_foreground_task` 10.0.0 `connectedDevice` foreground service to keep WAN signaling connected, with a silent persistent notification showing the connected channel count and *Open Rmsend* / *Stop background receive* buttons. Settings guides you through notification permission, battery optimization exemption and HyperOS autostart / power-saving / recent-task lock, and truthfully reports *notification permission required / degraded / receiving in background / start failed*. **It does not start on boot and does not promise automatic background acceptance**; receiving is not guaranteed after swiping the task away, force-stop or reboot; reopening the app with the switch still on and notification permission granted restores it; see [docs/CURRENT_STATUS.md](../../docs/CURRENT_STATUS.md) for on-device acceptance status.
6. **WebRTC P2P + TURN fallback**: WAN transfers try STUN hole punching, then fall back to free TURN (ExpressTURN recommended) or self-hosted `coturn`; instant reconnect on Wi-Fi ↔ 5G switches; WAN large-file warning threshold defaults to 50 MB.
7. **Per-channel chat & privacy-bounded clipboard**: an isolated room per channel (including a LocalSend-compatible LAN room), per-room local history limits, short-lived server offline replay, clickable URL highlighting, and clipboard sync restricted to personal channels with continuous polling off by default.
8. **Safe channel sharing & UI polish**: native offline Android camera/gallery QR scanning (no GMS); duplicate imports can overwrite or keep both; sharing strips personal flags and TURN credentials by default; collapsible settings with inline advanced options; GitHub Release in-app updater with streaming SHA-256 verification; AI deployment prompt generator.
9. **Lightweight self-hosted server**: an Axum WebSocket server with fine-grained per-room locks, split offline-queue replay to avoid deadlocks, separate connection and message rate limits, one-command `server/install.sh` deployment (Nginx TLS + Let's Encrypt + systemd + control plane), and Docker / GHCR options.
10. **Android notifications & desktop details (new)**: Android 16+ Live Updates / HyperOS Super Island show transfer progress with direct **Accept / Decline** actions on incoming-file notifications; the persistent notification text updates live with channel state (also in release builds); all notification small icons use a monochrome quicktile silhouette; on Windows 11, selecting a Win+V clipboard history entry now pastes correctly.

---

## Tech Stack & Frameworks

| Layer | Frameworks / Technologies | Purpose |
| --- | --- | --- |
| **Client UI** | Flutter `3.41.9` + Dart | Cross-platform Material 3 responsive UI (desktop & mobile) |
| **State / Routing / Models / i18n** | Refena (`refena_flutter`), Routerino, `dart_mappable` / `freezed`, Slang | State management, navigation, serialization, i18n codegen |
| **Isolates & FFI Bridge** | Dart `Isolate` (`localsend_isolates` / `typed_isolates`), `flutter_rust_bridge` `2.12` | Background networking off the UI thread and typed Dart ↔ Rust calls |
| **Rust Core Protocol** | `Tokio`, `Hyper` / `Reqwest` / `Rustls`, UDP multicast, `webrtc-rs`, `tokio-tungstenite`, `ring` / `ed25519-dalek` | HTTP v2 + mTLS, LAN discovery, WebRTC P2P, WSS signaling, PBKDF2/HKDF/ChaCha20-Poly1305 crypto, Ed25519 device identity |
| **Signaling, Relay & Control Plane Server** | Rust `Axum` + `Tokio`, SQLite control plane, `coturn` (STUN / TURN), Docker Compose & GHCR | Multi-channel auth, device claim/approval, channel config sync, ciphertext relay, server direct relay, in-memory offline queue & TURN fallback |
| **Android Native** | Kotlin `MethodChannel`, AndroidX `CameraX` + `ZXing Core`, `BroadcastReceiver`, `flutter_foreground_task` 10.0.0 (`connectedDevice`) | GMS-free offline QR scanner, notification Copy action, foreground keepalive for transfers & background receive, Android 16+ Live Updates |
| **CI / Releases** | GitHub Actions | Windows installer/portable, Android arm64 APK, Linux x64 server binary, `SHA256SUMS.txt`, GHCR Docker image |

---

## Repository Layout

| Path | Description |
| --- | --- |
| `app/` | Flutter client (`localsend_app`, version `2.0.3+73`): UI, Refena state, platform channels and persistence |
| `app/assets/CHANGELOG.md` | Release changelog; this round's changes are at the top under **Unreleased** |
| `packages/localsend_isolates/` | Dart isolate network layer and `flutter_rust_bridge` (FRB) Rust plugin bindings |
| `packages/core/` | Rust core protocol crate (`localsend`): HTTP v2, mTLS, multicast, WebRTC, channel E2E crypto |
| `server/` | Self-hosted WebSocket signaling server (Axum `/v1/ws`), with multi-channel auth, control plane (`server/src/control/`), server direct relay and in-memory offline queue |
| `server/install.sh` | Linux + systemd one-command install / upgrade / rollback script (Nginx TLS + Let's Encrypt + control plane) |
| `server/deploy/` | Self-hosting templates such as `docker-compose.yml`, `.env.example`, `turnserver.conf.example` |
| `docs/` | Current status and verification boundaries (`CURRENT_STATUS.md`), history archive (`HISTORY.md`) and related docs |
| `cli/` | Rust CLI client (`localsend-cli`) |
| `support/` | Build/packaging scripts, Inno Setup installer scripts and multilingual docs |

---

## Quick Self-Hosting

Recommended path: on Linux (systemd, x86_64 / arm64), use the bundled **`server/install.sh`** one-command deployment. The default baseline is **Nginx terminating TLS (TCP `3443`) + a Let's Encrypt `shortlived` certificate (IP or domain) + reverse proxy to the local `rmsend-server`**, with the device claim, owner approval and channel config sync control plane enabled.

Place the Linux binary (renamed to `rmsend-server`; the Cargo artifact is named `server`) next to `server/install.sh` and run as root:

```bash
chmod +x install.sh rmsend-server
# Public IP entry (Let's Encrypt IP certificate)
RMSEND_PUBLIC_IP=203.0.113.10 sh install.sh install
# Or a domain entry
# RMSEND_DOMAIN=rmsend.example.com sh install.sh install
```

The script picks a free backend port, generates and protects `/opt/rmsend/.env` (0600), configures systemd (`MemoryMax=256M`, `StateDirectory=rmsend`), issues or reuses a certificate and writes a dedicated `rmsend-tls.conf` (without overwriting other Nginx config). It only prints: (1) the server address, (2) `unclaimed` / `claimed`, (3) a one-time `rmsend://server?d=...` import link, and (4) the next step — **it never prints** the master key, channel passwords or device private keys.

In Rmsend's single **Add server** box on your phone, paste that link or enter just the server address: the first device becomes the owner (claim promptly while the claim window is open); later devices such as your computer enter the same address and are approved on the phone with *Set as owner device*.

Common maintenance commands (in the `install.sh` directory):
- `sh install.sh upgrade` (backs up the new binary before replacing; auto-rolls back on self-test failure), `sh install.sh rollback`
- `sh install.sh status` / `sh install.sh show-config` (non-secret summary only)
- `sh install.sh reopen-claim` (rescue when all device private keys are lost; **revokes every existing device**), `sh install.sh set-entry-url https://new-entry`

### Server Control Plane: Device Identity, Claim & Channel Sync

- **First claim**: while `claim=open` after installation, paste the `rmsend://server?d=...` import link or enter just the server address in the phone's single Add server box, and the first device becomes the owner. Claim promptly: while the claim window is open, anyone who can reach the entry could register first.
- **Owner approves new devices**: once claimed, later devices entering the same address receive a 6-digit verification code and wait for owner approval (valid 10 minutes). Online owners get a request and approve after checking the code with *Set as owner device*; they can also reject or revoke devices. Device identity is a local Ed25519 key pair per device; the private key stays in local secure storage only.
- **Channel config sync**: the server is authoritative for channel names, encrypted passwords, members/invites and deletion tombstones. Clients pull incrementally by `revision` and handle `config.changed` pushes; write conflicts return 409 via `If-Match: <revision>` CAS and are never silently overwritten. Local preferences such as enabled state, download directory, notifications, drafts and chat history are **not synced across devices**; *Remove locally* and *Delete server channel globally* are strictly distinct.
- **Single-address onboarding**: one input recognizes bare addresses, `rmsend://server?d=...` import strings and `rmsend://channel?...` single-channel links; legacy server/channel fields remain available under *Advanced*.
- **Server direct relay**: a self-hosted server (`ws` channels) offers E2E-encrypted binary direct relay for WAN files within the threshold (default **32 MB**, adjustable on the Channels tab, 0 disables). Larger files still use WebRTC P2P / TURN; if P2P fails, ≤ 2 MB files fall back to encrypted signaling.
- **Trust model**: with the control plane enabled, channel passwords are stored on the server as AES-256-GCM ciphertext, with the master key from `RMSEND_MASTER_KEY` in `/opt/rmsend/.env` (0600) — **the server holds the key, so this is not zero-knowledge**. Entry URL changes are pushed only to online devices; offline devices need the old entry to remain reachable until they sync. If every device private key is lost, run `sh install.sh reopen-claim` on the server (this revokes all existing devices).

The public capability probe `GET https://<entry>/.well-known/rmsend` returns `serverId`, `apiVersion`, `wsUrl`/`entryUrl`, `relayMaxBytes`, `claim` (`open`/`closed`) and `capabilities` — **never** channel lists, passwords, keys or device information.

### Firewall / Security Group Ports

| Direction | Protocol | Port | Purpose |
| --- | --- | --- | --- |
| Inbound | TCP | `3443` (or custom `RMSEND_TLS_PORT` / `443`) | Nginx HTTPS/WSS reverse-proxy entry (primary Rmsend entry) |
| Inbound | TCP | `80` | Let's Encrypt HTTP-01 certificate issuance and renewal validation |
| Inbound | TCP / UDP | `53317` | LAN transfer and multicast discovery (client side) |
| Inbound | TCP / UDP | `3478` (optional) | Self-hosted `coturn` STUN / TURN |
| Inbound | UDP | `49152-49352` (optional) | Self-hosted `coturn` TURN relay port range |

Environment variable tables, CLI subcommands, the trust model (channel passwords are AES-256-GCM hosted on the server, non-zero-knowledge; offline devices cannot receive a changed, now-invalid old entry URL) and advanced deployment options such as Docker Compose, coturn and Cloudflare Tunnel are all documented in [server/README.md](../../server/README.md). The in-app *Channels → Deployment guide / AI prompt* also provides a one-script AI deployment prompt.

---

## Building Locally

Requirements: Flutter (version in `.fvmrc`), Rust toolchain, Windows MSVC build tools or Android SDK (JDK 21).

```bash
# 1. Checks and unit tests (app/)
cd app
fvm flutter pub get
fvm flutter analyze
fvm flutter test

# 2. Build Windows Release
fvm flutter build windows --release

# 3. Build Android arm64 Release APK
fvm flutter build apk --release --target-platform android-arm64

# 4. Rust core tests (packages/core/ requires --features full)
cd ../packages/core
cargo test --features full

# 5. Signaling server tests (repository root)
cd ../..
cargo test -p server
```

The repository also provides the GitHub Actions workflow [.github/workflows/build_rmsend.yml](../../.github/workflows/build_rmsend.yml) (Windows installer/portable, Android arm64 APK and Linux x64 `rmsend-server`).

### Android Release Signing Certificate Fingerprint (SHA-256)

To allow seamless over-the-top upgrades between official Releases and locally built release APKs, and to prevent third-party repackaging, official APKs use a fixed release key (the public certificate fingerprint is safe to publish):

```text
A0:92:5E:13:15:B6:2C:87:AF:27:DA:24:BD:F1:5B:33:D9:55:FC:A4:13:40:08:F1:6D:C0:4A:9E:8F:17:E9:1C
```

---

## License & Attribution

- **Rmsend** is an independent project, not affiliated with the official LocalSend project. It is derived from [**LocalSend**](https://github.com/localsend/localsend) (© Tien Nam Do and LocalSend contributors), retaining the upstream copyright and license notices.
- Rmsend's modifications and additions are also released under the [**Apache License 2.0**](../../LICENSE); © 2026 Rmsend contributors.
- This project uses or references open-source components including `flutter_rust_bridge`, `webrtc`, `axum`, `coturn`, AndroidX `CameraX` and `ZXing Core`.

> Security note: never commit SSH passwords, TURN credentials, access tokens or personal private information to a public repository.
