# Rmsend

[![License](https://img.shields.io/badge/License-Apache_2.0-blue.svg)](LICENSE)
[![Version](https://img.shields.io/badge/Version-v1.20.0-teal.svg)](app/assets/CHANGELOG.md)
[![Build](https://github.com/wikze/Rmsend/actions/workflows/build_rmsend.yml/badge.svg)](https://github.com/wikze/Rmsend/actions/workflows/build_rmsend.yml)
[![Based on LocalSend](https://img.shields.io/badge/Based_on-LocalSend_v1.19.2-orange.svg)](https://github.com/localsend/localsend)

**简体中文** | [English](support/readme/README_EN.md)

**Rmsend** 是基于开源项目 [**LocalSend**](https://github.com/localsend/localsend)（`v1.19.2`，Apache License 2.0）进行二次开发的跨平台文件与消息传输工具。

在**完全保留原版局域网免流量直连能力与 100% 协议互通**的基础上，Rmsend 新增了**自建多频道加密公网传输**、**按频道隔离的即时聊天与文本复制**、**隐私受控的私人剪贴板同步**，以及**独立共存的应用标识**，主要面向 **Windows** 与 **Android** 跨网日常使用场景。

---

## 核心特性

| 模块 | 能力说明 |
| --- | --- |
| **局域网 / 公网双模式** | 「发送」页清晰拆分为 **局域网 / 公网** 两个视图；同一设备同时在局域网和公网在线时，默认**优先走局域网直连省流量**，也支持手动切换「强制走公网」。 |
| **100% 兼容原版 LocalSend** | 保持相同端口 `53317`、组播地址（`224.0.0.167` / `ff12::fd3a:e420`）与 v2 HTTP mTLS 协议，可与官方 LocalSend 局域网直接互传文件；同时采用独立包名/数据目录（`org.rmsend.rmsend_app`、`rmsend_app.exe`），可与原版并存安装。 |
| **密码保护的多频道公网传输** | 支持同时配置多个自建服务器或朋友分享的频道（`serverUrl + channelId + password`）；通过 `PBKDF2-HMAC-SHA256` + `HKDF-SHA256` 派生鉴权与 `ChaCha20-Poly1305` 端到端加密密钥。 |
| **WebRTC P2P + TURN 兜底** | 跨网传输优先尝试 STUN 打洞直连，失败自动回落到自建 `coturn` 中继；内置**外网大文件提醒阈值**（默认 50MB，可设为 0 关闭），避免误耗服务器月度流量。 |
| **按频道隔离的「聊天」页** | 每个公网频道拥有独立聊天室（含局域网会话），支持端到端加密短文本秒发免确认、服务器内存级短时离线暂存、气泡一键复制、以及聊天框内回形针直接发文件；桌面端支持 `Enter` 发送 / `Shift+Enter` 换行。 |
| **隐私边界清晰的剪贴板同步** | 剪贴板同步**仅在「私人频道」生效**，共享频道与局域网在代码层硬性禁止。**默认关闭持续 1.2 秒轮询**（零后台定时器），支持按需开关；移动端默认开启「打开 / 切回前台自动同步」（适配小米 / HyperOS），并附带防循环回写保护与 Android 通知栏一键「复制」按钮。 |
| **离线扫码导入频道** | 支持 `rmsend://channel?d=...` 分享链接与二维码导入（默认剥离私人频道标记以防误分享）；Android 端内置基于 **CameraX + ZXing Core** 的原生离线相机与相册扫码器，**无 Google 服务（GMS）依赖**。 |
| **内置部署教程与 AI 提示词** | 应用内「频道」页与「设置 → 网络」内置**自建服务器手动配置教程**和**可定制的 AI 自动化部署提示词**，可一键复制给 AI 助手完成部署。 |

---

## 与原版 LocalSend 的主要差异

| 维度 | LocalSend（上游） | Rmsend（本项目） |
| --- | --- | --- |
| 应用名称 / 包名 | `LocalSend` / `org.localsend.localsend_app` | `Rmsend` / `org.rmsend.rmsend_app`（可共存） |
| Windows 配置目录 | `%APPDATA%\LocalSend\` | `%APPDATA%\Rmsend\`（互不干扰） |
| 局域网传输与协议 | v2 HTTP/HTTPS + 多播 (`53317`) | 完全一致，100% 互通 |
| 公网 / 跨网传输 | 实验性默认关闭、无频道鉴权 | 多频道密码鉴权 + E2E 加密 + WebRTC/TURN + 省流量路由 |
| 即时文本 / 剪贴板 | 局域网 `.txt` 文件弹窗确认 | 独立分频道聊天室 + 离线暂存 + 私人频道剪贴板同步（通知一键复制） |
| 扫码导入 | 无 | Android 原生离线 CameraX + ZXing 相机/相册扫码 |

---

## 仓库结构

| 路径 | 说明 |
| --- | --- |
| `app/` | Flutter 客户端（`localsend_app`，版本 `1.20.0+68`）：UI、Refena 状态管理、平台通道与持久化 |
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

```bash
git clone https://github.com/wikze/Rmsend.git
cd Rmsend/server/deploy
cp .env.example .env
cp turnserver.conf.example turnserver.conf
# 编辑 .env 和 turnserver.conf，填入你的服务器公网 IP 与强密码
docker compose up -d --build
curl http://127.0.0.1:3000/health   # 预期输出 ok
```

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

---

## 致谢与开源协议

- **Rmsend** 基于 [**LocalSend**](https://github.com/localsend/localsend)（© Tien Nam Do 及全体 LocalSend 贡献者）进行二次开发。
- 原项目与本项目均遵循 [**Apache License 2.0**](LICENSE) 开源协议发布。
- 本项目使用或参考了 `flutter_rust_bridge`、`webrtc`、`axum`、`coturn`、AndroidX `CameraX` 与 `ZXing Core` 等优秀的开源组件。

> 安全提示：请勿将自建服务器的 SSH 密码、TURN 凭据、访问令牌或个人隐私信息提交至公开代码仓库。
