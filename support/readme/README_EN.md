# Rmsend

[![License](https://img.shields.io/badge/License-Apache_2.0-blue.svg)](../../LICENSE)
[![Version](https://img.shields.io/badge/Version-v1.21.0-teal.svg)](../../app/assets/CHANGELOG.md)
[![Build](https://github.com/wikze/Rmsend/actions/workflows/build_rmsend.yml/badge.svg)](https://github.com/wikze/Rmsend/actions/workflows/build_rmsend.yml)
[![Based on LocalSend](https://img.shields.io/badge/Based_on-LocalSend_v1.19.2-orange.svg)](https://github.com/localsend/localsend)

[简体中文](../../README.md) | **English**

**Rmsend** is an open-source cross-platform file and message transfer app derived from [**LocalSend**](https://github.com/localsend/localsend) (`v1.19.2`, Apache License 2.0).

While staying **100% LAN-interoperable with official LocalSend** (same port `53317`, multicast discovery, and v2 HTTP mTLS protocol) and installing **side-by-side** with an independent identity (`org.rmsend.rmsend_app`, `rmsend_app.exe`), Rmsend adds self-hosted multi-channel WAN transfers, isolated per-channel chat, privacy-bounded clipboard sync, and offline Android QR scanning.

## What's New vs Upstream LocalSend (`v1.19.2`)

- **LAN / Public Dual-Mode Send View**: Clearly separates local and channel peers, defaulting to **LAN-first routing** when a peer is reachable on both networks (with a manual *Force WAN* toggle and configurable WAN file-size warnings).
- **Zero-Server Public Signaling & 2 MB Fallback**: Choose *Zero-Server* mode with public MQTT-over-WSS multi-broker failover (mandatory password, SHA-256 opaque topics, full-frame `ChaCha20-Poly1305` E2E encryption). Files always prefer WebRTC P2P; only **≤ 2 MB** files fall back to encrypted chunked signaling when P2P fails.
- **LAN Trusted Clipboard & Android Background Sync**: Sync clipboard directly across explicitly trusted LAN peers without joining any channel (strict mutual TLS fingerprint verification, plaintext HTTP rejected, unified `messageId` deduplication). Android adds a Quick Settings Tile (*推送剪贴板*), optional persistent silent push notification, and optional **Shizuku** true background clipboard monitor with guided setup.
- **Server Profiles, Scoped Guest Tickets & Encrypted Backups**: Manage reusable self-hosted servers from both *Channels* and *Settings*, test connectivity/auth live, sync edits across linked channels, issue **single-channel guest tickets** (`tkt_`) when sharing with friends, and back up/restore servers with password-encrypted `rmsend://server?e=...` links.
- **Password-Protected Multi-Channel Networking**: Connect to multiple self-hosted or shared signaling servers simultaneously (`PBKDF2-HMAC-SHA256` + `HKDF-SHA256` + `ChaCha20-Poly1305` E2E encryption with downgrade protection, header-based `X-Channel-Auth` / `Authorization: Bearer` auth kept out of URL logs), WebRTC P2P + `coturn` TURN fallback, real-time speed/ETA & cancellable sending, foreground keepalive notifications, and instant reconnect on network switch.
- **Per-Channel Chat Tab**: Isolated room per channel (plus a LAN room compatible with LocalSend v2 `.txt` messages), instant E2E text with per-room local persistence and short-lived in-memory offline replay, clickable URLs, one-tap copy, and inline file attachments.
- **Privacy-Bounded Clipboard Sync**: Hard-restricted to **personal channels only** (blocked on shared channels and LAN). Continuous 1.2s polling is **OFF by default** (zero idle timer); mobile devices default to one-shot foreground-resume sync (friendly to Xiaomi/HyperOS) plus Android notification one-tap Copy and anti-loop protection.
- **Offline QR Code Import & Safe Sharing**: Built-in Android **CameraX + ZXing Core** scanner (camera & gallery, zero GMS). Duplicate imports prompt to overwrite or keep both; sharing strips both the *personal* flag and *TURN relay credentials* by default.
- **Streamlined Settings, Updater & Self-Hosting**: Collapsible settings groups with inline expandable advanced settings, GitHub Release updater with streaming **SHA-256** verification, fine-grained per-room server locks with separate connection/message rate limits, prebuilt `ghcr.io/wikze/rmsend-server:latest` Docker image (no Rust compilation needed on 1C1G VPSs), and an in-app manual guide & customizable AI deployment prompt.

## Tech Stack & Frameworks

| Layer | Frameworks / Technologies | Purpose |
| --- | --- | --- |
| **Client UI** | Flutter `3.41` + Dart | Cross-platform Material 3 responsive UI (desktop & mobile) |
| **State / Routing / Models / i18n** | Refena (`refena_flutter`), Routerino, `dart_mappable` / `freezed`, Slang | State management, navigation, serialization, and i18n codegen |
| **Isolates & FFI Bridge** | Dart `Isolate` (`localsend_isolates` / `typed_isolates`), `flutter_rust_bridge` `2.12` | Background networking off the UI thread and typed Dart ↔ Rust calls |
| **Rust Core Protocol** | `Tokio`, `Hyper` / `Reqwest` / `Rustls`, UDP multicast, `webrtc-rs`, `tokio-tungstenite`, `ring` / `ed25519-dalek` | HTTP v2 + mTLS, LAN discovery, WebRTC P2P, WSS signaling, PBKDF2/HKDF/ChaCha20-Poly1305 crypto |
| **Signaling & Relay Server** | Rust `Axum` + `Tokio`, `coturn` (STUN / TURN), Docker Compose & GHCR | Multi-channel auth, ciphertext relay, offline queue, and relay fallback |
| **Android Native** | Kotlin `MethodChannel`, AndroidX `CameraX` + `ZXing Core`, `BroadcastReceiver`, `flutter_foreground_task` | Offline GMS-free QR scanner, notification Copy action, foreground transfer keepalive |
| **CI / Releases** | GitHub Actions | Windows installer/portable, Android arm64 APK, Linux x64 server binary, `SHA256SUMS.txt`, GHCR Docker image |

## Attribution & License

Derived from [**LocalSend**](https://github.com/localsend/localsend) (© Tien Nam Do and LocalSend contributors). Licensed under the [**Apache License 2.0**](../../LICENSE).

For full architecture notes, deployment templates, and build commands, see the primary [Chinese README](../../README.md) and [server/README.md](../../server/README.md).
