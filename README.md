# Rmsend

[![License](https://img.shields.io/badge/License-Apache_2.0-blue.svg)](LICENSE)
[![Version](https://img.shields.io/badge/Version-v2.0.3-teal.svg)](app/assets/CHANGELOG.md)
[![Build](https://github.com/wikze/Rmsend/actions/workflows/build_rmsend.yml/badge.svg)](https://github.com/wikze/Rmsend/actions/workflows/build_rmsend.yml)
[![Based on LocalSend](https://img.shields.io/badge/Based_on-LocalSend_v1.19.2-orange.svg)](https://github.com/localsend/localsend)

**简体中文** | [English](support/readme/README_EN.md)

**Rmsend** 是基于开源项目 [**LocalSend**](https://github.com/localsend/localsend)（`v1.19.2`，Apache License 2.0）二次开发的 **LocalSend 跨网增强版**：一款面向 **Windows** 与 **Android** 的跨平台文件传输、即时聊天与剪贴板同步工具。

在**100% 兼容原版 LocalSend 局域网直连协议**（可与官方客户端互传、独立包名共存安装）的基础上，Rmsend 补齐了跨网（外网）P2P 传输能力：**没有服务器也能用**（免服务器公共 MQTT + 推荐免费 **ExpressTURN** 免绑卡中继 + ≤ 2MB 加密托底），**有服务器更强大**（自建 Rust 信令 + `coturn`、服务器档案复用、单频道访客票据、加密备份与 AI 一键部署提示词），并支持局域网信任设备与私人频道的 **剪贴板同步**（含 Android **Shizuku** 后台监听与下拉磁贴）。

---

## 核心特性

| 模块 | 能力说明 |
| --- | --- |
| **局域网 / 公网双模式** | 「发送」页清晰拆分为 **局域网 / 公网** 两个视图；同一设备同时在局域网和公网在线时，默认**优先走局域网直连省流量**，也支持手动切换「强制走公网」。 |
| **100% 兼容原版 LocalSend** | 保持相同端口 `53317`、组播地址（`224.0.0.167` / `ff12::fd3a:e420`）与 v2 HTTP mTLS 协议，可与官方 LocalSend 局域网直接互传文件；同时采用独立包名/数据目录（`org.rmsend.rmsend_app`、`rmsend_app.exe`），可与原版并存安装。 |
| **免服务器公共信令 + 免费 TURN** | 无服务器用户可直接选择「免服务器」模式（公共 MQTT over WSS 多节点故障切换，强制密码 + 哈希隐藏 Topic + 全帧 `ChaCha20-Poly1305` 端到端加密）；内置免费 TURN 教程：**推荐 ExpressTURN（免绑卡、裸地址自动补全 `turn:` 并支持逗号分隔多条地址）**，并附 Cloudflare Realtime TURN 等备选说明。遇严格 NAT 打洞失败时，未配 TURN 也支持 **≤ 2MB** 小文件加密信令托底。 |
| **局域网信任剪贴板 & 后台同步** | 支持不加入任何频道时在**已信任的局域网设备**间同步剪贴板（强制双向 mTLS 证书指纹校验，拒绝明文 HTTP，与私人频道共享 `messageId` 去重）；Android 新增下拉「推送剪贴板」磁贴、可选常驻快捷推送通知及可选 **Shizuku 后台自动监听**。 |
| **服务器档案、防蹭网票据与一键导入** | 「频道」页与「设置」页内置「服务器管理」：一次配置可无限复用、实时「测试连接」、修改一键同步关联频道；分享给朋友默认仅签发**单频道受限访客票据**（`tkt_`），导出整台服务器支持安全密码加密（`rmsend://server?e=...`）；教程与 AI 提示词支持配置串一键导入。 |
| **密码保护的多频道公网传输** | 支持同时配置多个自建服务器、免服务器公共频道或朋友分享的频道（`serverUrl + channelId + password`）；通过 `PBKDF2-HMAC-SHA256` + `HKDF-SHA256` 派生鉴权（通过 `X-Channel-Auth` / `Authorization: Bearer` 请求头传输，不暴露在 URL 日志中）与 `ChaCha20-Poly1305` 端到端加密密钥。 |
| **WebRTC P2P + TURN 兜底** | 跨网传输优先尝试 STUN 打洞直连，失败自动回落到免费 TURN（推荐 ExpressTURN）或自建 `coturn` 中继；发送端显示实时速度/剩余时间并支持取消发送，收发双端接入前台保活通知；支持网络切换（Wi-Fi ↔ 5G）即时重连与**外网大文件提醒阈值**（默认 50MB，可设为 0 关闭）。 |
| **按频道隔离的「聊天」页** | 每个公网频道拥有独立聊天室（含局域网会话），支持端到端加密短文本秒发免确认、按房间本地持久化与服务器内存级短时离线暂存、URL 高亮点击跳转、气泡一键复制与回形针直接发文件；桌面端支持 `Enter` 发送 / `Shift+Enter` 换行。 |
| **隐私边界清晰的剪贴板同步** | 跨网剪贴板同步**仅在「私人频道」生效**，共享频道在代码层硬性禁止。**默认关闭持续 1.2 秒轮询**（零后台定时器），支持按需开关或开启可选 **Shizuku** 后台自动同步；移动端默认开启「打开 / 切回前台自动同步」（适配小米 / HyperOS），并附带防循环回写保护与 Android 通知栏一键「复制」按钮。 |
| **离线扫码导入与防误分享** | 支持 `rmsend://channel?d=...` 分享链接与二维码导入，导入重复频道时可选择覆盖更新或保留两份；分享时**默认剥离私人频道标记与 TURN 中继凭据**，防止误授权或中继流量被蹭。Android 端内置基于 **CameraX + ZXing Core** 的原生离线相机与相册扫码器，**无 Google 服务（GMS）依赖**。 |
| **应用内更新与部署向导** | 内置 GitHub Release 应用内更新检查（支持流式 **SHA-256** 完整性校验）；「频道」页与「设置」内置 **免费 TURN 指南（ExpressTURN / Cloudflare）**、自建服务器手动教程与**可定制的 AI 自动化部署提示词**。 |

---

## 三种模式对比：LocalSend 原版 vs Rmsend

| 维度 | LocalSend 原版（`v1.19.2`） | Rmsend 免服务器模式（零部署） | Rmsend 自建服务器模式（推荐长期用） |
| --- | --- | --- | --- |
| **应用标识 / 共存** | `org.localsend.localsend_app` | `org.rmsend.rmsend_app`（可共存） | `org.rmsend.rmsend_app`（可共存） |
| **局域网传输（53317）** | v2 HTTP/HTTPS + 多播 | **100% 原版互通，零改动** | **100% 原版互通，零改动** |
| **跨网 / 外网传输** | 无（实验性未启用） | 公共 MQTT over WSS（多节点切换，全帧 E2E 加密） | 自建 Axum Rust 信令（`X-Channel-Auth` 请求头鉴权） |
| **NAT 穿透 / 中继** | — | STUN 直连 + **免费 TURN（推荐 ExpressTURN）** + ≤ 2MB 加密托底 | STUN 直连 + 自建 `coturn` / 免费 TURN + ≤ 2MB 加密托底 |
| **离线短消息 / 聊天室** | 局域网 `.txt` 弹窗确认 | 按频道隔离 E2E 聊天室 + 本地持久化 | 独立聊天室 + 本地持久化 + 服务端内存级离线暂存 |
| **剪贴板同步** | 无 | 局域网信任设备 mTLS / 私人频道 + Android 磁贴 / Shizuku | 局域网信任设备 mTLS / 私人频道 + Android 磁贴 / Shizuku |
| **服务器档案 & 防蹭网** | — | 无需服务器 | 一次配置复用、单频道访客票据 `tkt_`、加密备份 `rmsend://server?e=...` |
| **扫码与更新** | 无扫码、无内置更新 | CameraX + ZXing 离线扫码 + GitHub 更新（SHA-256） | 同左 + 应用内教程与 AI 部署提示词 |

### 主要新增功能一览

1. **公网多频道加密传输**：支持同时配置多个自建服务器或朋友分享的频道，使用 `PBKDF2-HMAC-SHA256` + `HKDF-SHA256` 派生密钥与 `ChaCha20-Poly1305` 端到端加密（禁止有密码频道明文降级）；鉴权令牌通过 `X-Channel-Auth` / `Authorization: Bearer` 请求头发送，不暴露在 URL 日志中。
2. **局域网 / 公网双模式与省流量路由**：「发送」页分离局域网与公网设备，同设备双端在线默认优先走局域网直连，支持手动切换「强制走公网」与外网大文件流量提醒。
3. **WebRTC 传输体验升级**：发送端显示实时速度、已传/总大小、预计剩余时间（ETA）并支持真正取消发送；收发双端接入前台保活通知（防止安卓切后台断传）；支持 Wi-Fi ↔ 5G 切网即时重连。
4. **按频道隔离聊天室 & 隐私受控剪贴板**：每个频道独立房间（含兼容原版的局域网会话），非剪贴板聊天记录按房间上限本地持久化，服务端支持短时离线重放；URL 自动高亮并可点击在浏览器打开；剪贴板同步硬性限定仅私人频道生效、默认关闭持续轮询。
5. **频道分享安全与界面优化**：Android 原生离线相机/相册二维码扫描（无 GMS 依赖）；重复导入可选择覆盖更新或保留两份；分享时默认剥离私人标记与 TURN 凭据；折叠式设置页搭配可在开关下方直接展开的高级设置；内置 GitHub Release 应用内更新（流式 SHA-256 校验）与 AI 自动化部署提示词生成器。
6. **轻量化自建服务端**：Axum WebSocket 服务端按房间细粒度加锁、拆分离线队列重放防死锁、分离连接限流与消息限流，并提供 GHCR 预构建精简 Docker 镜像（`debian:bookworm-slim`），小内存 VPS 秒级启动。

---

## 技术栈与核心框架

| 层级 | 框架 / 核心技术 | 用途说明 |
| --- | --- | --- |
| **客户端 UI** | Flutter `3.41` + Dart | 跨平台界面、Material 3 响应式布局（桌面端 & 移动端） |
| **状态 / 路由 / 模型 / i18n** | Refena（`refena_flutter`）、Routerino、`dart_mappable` / `freezed`、Slang | 状态管理、导航、数据序列化与多语言代码生成 |
| **多线程与桥接** | Dart `Isolate`（`localsend_isolates` / `typed_isolates`）、`flutter_rust_bridge` `2.12` | 网络任务隔离出主线程，Dart ↔ Rust 类型安全调用 |
| **Rust 核心协议层** | `Tokio`、`Hyper` / `Reqwest` / `Rustls`、UDP 多播、`webrtc-rs`、`tokio-tungstenite`、`ring` / `ed25519-dalek` | HTTP v2 + mTLS、局域网发现、WebRTC P2P、WSS 信令、PBKDF2/HKDF/ChaCha20-Poly1305 加密 |
| **自建信令与中继服务端** | Rust `Axum` + `Tokio`、`coturn`（STUN / TURN）、Docker Compose & GHCR | 多频道鉴权、密文转发、内存离线队列与跨网中继兜底 |
| **Android 原生增强** | Kotlin `MethodChannel`、AndroidX `CameraX` + `ZXing Core`、`BroadcastReceiver`、`flutter_foreground_task` | 无 GMS 离线扫码、通知栏一键复制、传输前台保活 |
| **CI / 自动发布** | GitHub Actions | 自动构建 Windows 安装/便携版、Android arm64 APK、Linux x64 服务端、`SHA256SUMS.txt` 与 GHCR 镜像 |

---

## 仓库结构

| 路径 | 说明 |
| --- | --- |
| `app/` | Flutter 客户端（`localsend_app`，版本 `2.0.2+72`）：UI、Refena 状态管理、平台通道与持久化 |
| `packages/localsend_isolates/` | Dart isolate 网络层与 `flutter_rust_bridge`（FRB）Rust 插件绑定 |
| `packages/core/` | Rust 核心协议 crate（`localsend`）：HTTP v2、mTLS、组播、WebRTC、频道端到端加密 |
| `server/` | 自建 WebSocket 信令服务（Axum `/v1/ws`），含多频道鉴权、密文转发与内存离线队列 |
| `server/deploy/` | `docker-compose.yml`、`.env.example`、`turnserver.conf.example` 自建部署模板 |
| `cli/` | Rust CLI 客户端（`localsend-cli`） |
| `support/` | 构建打包脚本、Inno Setup 安装脚本与多语言文档 |

---

## 快速自建服务端

Rmsend 的公网能力由两部分组成，1C1G / 2C2G Linux 云服务器即可轻松运行：

1. **`rmsend-server`（信令与短文本转发）**：默认监听 `127.0.0.1:3000`，建议通过 HTTPS/WSS 反向代理暴露（`wss://rmsend.example.com/v1/ws`）。
   - **免备案方案**：使用 **Cloudflare Tunnel** 将 `https://rmsend.example.com` 指向 `http://127.0.0.1:3000`。
   - **有备案 / 海外方案**：使用 Nginx / Caddy 配置 TLS 并启用 WebSocket `Upgrade` / `Connection` 转发。
2. **`coturn`（STUN / TURN 中继兜底）**：由于 Cloudflare Tunnel 不代理 UDP，STUN/TURN 需**直连服务器公网 IP**（`stun:<服务器IP>:3478`、`turn:<服务器IP>:3478`）。

默认拉取预构建镜像 `ghcr.io/wikze/rmsend-server:latest`，1C1G 小内存服务器也能秒级启动（无需在服务器上编译 Rust）：

```bash
git clone https://github.com/wikze/Rmsend.git
cd Rmsend/server/deploy
cp .env.example .env
cp turnserver.conf.example turnserver.conf
# 编辑 .env 和 turnserver.conf，填入你的服务器公网 IP 与强密码
# 注意：.env 中已内置 MAX_MESSAGES_PER_IP_PER_HOUR=10000 区分连接限流与消息限流
docker compose up -d
curl http://127.0.0.1:3000/health   # 预期输出 ok
```

如需在本地从源码构建镜像（例如 ARM64 服务器），取消 `server/deploy/docker-compose.yml` 中 `build:` 注释后执行 `docker compose up -d --build`。

### 防火墙 / 安全组端口

| 方向 | 协议 | 端口 | 用途 |
| --- | --- | --- | --- |
| 入方向 | TCP / UDP | `53317` | 局域网传输与组播发现（客户端本机） |
| 入方向 | TCP / UDP | `3478` | 云服务器 `coturn` STUN / TURN |
| 入方向 | UDP | `49152-49352` | 云服务器 `coturn` TURN 中继端口段 |
| 入方向 | TCP | `443` | 仅 Nginx / Caddy 直连反代方案需要 |

更完整的步骤与 AI 自动化部署提示词可查看 [server/README.md](server/README.md) 或直接在应用内「频道 → 部署教程」中获取。

---

## 本地构建

环境要求：Flutter（版本见 `.fvmrc`）、Rust toolchain、Windows MSVC 构建工具或 Android SDK（JDK 21）。

```bash
# 1. 代码检查与单元测试（app/）
cd app
fvm flutter pub get
fvm flutter analyze
fvm flutter test

# 2. 构建 Windows Release
fvm flutter build windows --release

# 3. 构建 Android arm64 Release APK
fvm flutter build apk --release --target-platform android-arm64

# 4. Rust 核心测试（packages/core/ 必须带 --features full）
cd ../packages/core
cargo test --features full

# 5. 信令服务端测试（仓库根目录）
cd ../..
cargo test -p server
```

项目也提供了 GitHub Actions 自动化构建工作流：[.github/workflows/build_rmsend.yml](.github/workflows/build_rmsend.yml)（支持一键产出 Windows 安装包/便携版、Android arm64 APK 与 Linux x64 `rmsend-server`）。

### Android 正式签名证书指纹（SHA-256）

为确保所有官方 Release 与本机正式包可无缝覆盖升级、且防止第三方伪造包覆盖，官方 APK 使用固定发布密钥签名（公钥指纹可公开校验）：

```text
A0:92:5E:13:15:B6:2C:87:AF:27:DA:24:BD:F1:5B:33:D9:55:FC:A4:13:40:08:F1:6D:C0:4A:9E:8F:17:E9:1C
```

---

## 致谢与开源协议

- **Rmsend** 基于 [**LocalSend**](https://github.com/localsend/localsend)（© Tien Nam Do 及全体 LocalSend 贡献者）进行二次开发。
- 原项目与本项目均遵循 [**Apache License 2.0**](LICENSE) 开源协议发布。
- 本项目使用或参考了 `flutter_rust_bridge`、`webrtc`、`axum`、`coturn`、AndroidX `CameraX` 与 `ZXing Core` 等优秀的开源组件。

> 安全提示：请勿将自建服务器的 SSH 密码、TURN 凭据、访问令牌或个人隐私信息提交至公开代码仓库。
