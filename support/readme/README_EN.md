# Rmsend

[![License](https://img.shields.io/badge/License-Apache_2.0-blue.svg)](../../LICENSE)
[![Version](https://img.shields.io/badge/Version-v1.20.0-teal.svg)](../../app/assets/CHANGELOG.md)
[![Build](https://github.com/wikze/Rmsend/actions/workflows/build_rmsend.yml/badge.svg)](https://github.com/wikze/Rmsend/actions/workflows/build_rmsend.yml)
[![Based on LocalSend](https://img.shields.io/badge/Based_on-LocalSend_v1.19.2-orange.svg)](https://github.com/localsend/localsend)

[简体中文](../../README.md) | **English**

**Rmsend** is an open-source cross-platform file and message transfer app derived from [**LocalSend**](https://github.com/localsend/localsend) (`v1.19.2`, Apache License 2.0).

While staying **100% LAN-interoperable with official LocalSend** (same port `53317`, multicast discovery, and v2 HTTP mTLS protocol) and installing **side-by-side** with an independent identity (`org.rmsend.rmsend_app`, `rmsend_app.exe`), Rmsend adds self-hosted multi-channel WAN transfers, isolated per-channel chat, privacy-bounded clipboard sync, and offline Android QR scanning.

## Key Features

- **LAN / Public Dual-Mode Send View**: Clearly separates local and channel peers, defaulting to **LAN-first routing** when a peer is reachable on both networks (with a manual *Force WAN* toggle for testing).
- **Password-Protected Multi-Channel Networking**: Connect to multiple self-hosted or shared signaling servers simultaneously (`PBKDF2-HMAC-SHA256` + `HKDF-SHA256` + `ChaCha20-Poly1305` E2E encryption), with WebRTC P2P + `coturn` TURN fallback and configurable WAN file-size warnings.
- **Per-Channel Chat Tab**: Isolated room per channel (plus a LAN room compatible with LocalSend v2 `.txt` messages), instant E2E text with short-lived in-memory offline replay, one-tap copy, and inline file attachments.
- **Privacy-Bounded Clipboard Sync**: Hard-restricted to **personal channels only** (blocked on shared channels and LAN). Continuous 1.2s polling is **OFF by default** (zero idle timer); mobile devices default to one-shot foreground-resume sync (friendly to Xiaomi/HyperOS) plus Android notification one-tap Copy and anti-loop protection.
- **Offline QR Code Import (Android)**: Built-in **CameraX + ZXing Core** scanner supporting both camera and gallery images with zero GMS dependencies (`rmsend://channel?d=...`).
- **In-App Self-Hosting Guide & AI Prompt**: Generic manual setup tutorial and customizable AI deployment prompt generator accessible from the Channels tab and Settings.

## Attribution & License

Derived from [**LocalSend**](https://github.com/localsend/localsend) (© Tien Nam Do and LocalSend contributors). Licensed under the [**Apache License 2.0**](../../LICENSE).

For full architecture notes, deployment templates, and build commands, see the primary [Chinese README](../../README.md) and [server/README.md](../../server/README.md).
