# Rmsend

[![License](https://img.shields.io/badge/License-Apache_2.0-blue.svg)](LICENSE)
[![Version](https://img.shields.io/badge/Version-v2.0.3-teal.svg)](app/assets/CHANGELOG.md)
[![Build](https://github.com/wikze/Rmsend/actions/workflows/build_rmsend.yml/badge.svg)](https://github.com/wikze/Rmsend/actions/workflows/build_rmsend.yml)
[![Based on LocalSend](https://img.shields.io/badge/Based_on-LocalSend_v1.19.2-orange.svg)](https://github.com/localsend/localsend)

**简体中文** | [English](support/readme/README_EN.md)

**Rmsend** 是基于开源项目 [**LocalSend**](https://github.com/localsend/localsend)（`v1.19.2`，Apache License 2.0）二次开发的 **LocalSend 远程传输版**：一款面向 **Windows** 与 **Android** 的跨平台文件传输、即时聊天与剪贴板同步工具。

**关键词**：LocalSend 远程传输版 · LocalSend 替代 / 增强版 · Windows 安卓文件传输 · 手机电脑互传 · 手机传电脑 · 电脑传手机 · 免费开源文件传输 · 局域网文件传输 · Wi-Fi 直传 · 远程文件传输 · 外网传输 · 大文件传输 · 免数据线传输 · P2P 文件传输 · WebRTC · TURN · 端到端加密 · 剪贴板同步

在**100% 兼容原版 LocalSend 局域网直连协议**（可与官方客户端互传、独立包名共存安装）的基础上，Rmsend 补齐了远程文件传输能力（外网 P2P / 自建服务器）：**没有服务器也能用**（免服务器公共 MQTT + 推荐免费 **ExpressTURN** 免绑卡中继 + ≤ 2MB 加密托底），**有服务器更强大**（自建 Rust 信令 + `coturn`、服务器级设备身份与认领、所有者批准新设备、频道配置同步、单地址接入、服务器直传），并支持局域网信任设备与私人频道的 **剪贴板同步**（含 Android **Shizuku** 后台监听与下拉磁贴），以及 **Android 可选后台接收**（用户主动开启的 `connectedDevice` 前台服务）。

> **文档入口**：当前功能状态与验证边界见 [docs/CURRENT_STATUS.md](docs/CURRENT_STATUS.md)，历史变更与归档见 [docs/HISTORY.md](docs/HISTORY.md)，服务端部署、环境变量与信任模型见 [server/README.md](server/README.md)。
>
> **版本与验证边界**：`app/pubspec.yaml` 当前为 `2.0.3+73`；本轮收口改动记入 `app/assets/CHANGELOG.md` 的「未发布」条目（未升版本号）。下文的「本轮新增」均指本次收口提交的改动，描述基于当前源码；**Android 真机端到端文件接收本轮尚未确认**，不代表已经完成真机验证。

---

## 核心特性

| 模块 | 能力说明 |
| --- | --- |
| **局域网 / 公网双模式** | 「发送」页清晰拆分为 **局域网 / 公网** 两个视图；同一设备同时在局域网和公网在线时，默认**优先走局域网直连省流量**，也支持手动切换「强制走公网」。 |
| **100% 兼容原版 LocalSend** | 保持相同端口 `53317`、组播地址（`224.0.0.167` / `ff12::fd3a:e420`）与 v2 HTTP mTLS 协议，可与官方 LocalSend 局域网直接互传文件；同时采用独立包名/数据目录（`org.rmsend.rmsend_app`、`rmsend_app.exe`），可与原版并存安装。 |
| **免服务器公共信令 + 免费 TURN** | 无服务器用户可直接选择「免服务器」模式（公共 MQTT over WSS 多节点故障切换，强制密码 + 哈希隐藏 Topic + 全帧 `ChaCha20-Poly1305` 端到端加密）；内置免费 TURN 教程：**推荐 ExpressTURN（免绑卡、裸地址自动补全 `turn:` 并支持逗号分隔多条地址）**，并附 Cloudflare Realtime TURN 等备选说明。遇严格 NAT 打洞失败时，未配 TURN 也支持 **≤ 2MB** 小文件加密信令托底。 |
| **服务端控制面与频道同步（本轮新增）** | 服务器级 **Ed25519 设备身份**：首台设备认领后成为所有者，后续设备凭 6 位验证码由所有者批准（10 分钟内有效），支持设备列表与撤销；服务器权威管理频道名称、密码密文与删除 tombstone，客户端按 `revision` 增量同步并处理 `config.changed` 推送；**单地址接入**（粘贴服务器地址或 `rmsend://server?d=...` 即可认领/申请）；入口地址由服务器侧修改并同步。启用状态、下载目录、通知、草稿、聊天记录等**本地偏好不跨设备同步**。 |
| **服务器直传（本轮新增）** | 自建服务器（`ws` 频道）对不超过阈值（默认 **32MB**，可在「频道」页调整，设为 0 关闭）的外网文件优先走 **E2E 加密二进制直传**，无需打洞；超过阈值仍走 WebRTC P2P / TURN；P2P 失败时 ≤ 2MB 小文件走加密信令托底。 |
| **WAN 传输进度与取消（本轮新增）** | 独立「WAN 传输」进度页 + 悬浮胶囊：实时速度、ETA、总/单文件进度、当前路由（服务器直传 / P2P 直连 / TURN 中继 / 加密信令托底）；提供取消发送/接收入口、后台运行与一键打开下载文件夹（各路径的取消能力与已知缺口见 [docs/CURRENT_STATUS.md](docs/CURRENT_STATUS.md)）；统一 CrossFile 读取，兼容 Android `content://` 并给出可读错误。 |
| **Android 后台接收（本轮新增，需主动开启）** | 设置页「后台接收」可主动开启；使用 `flutter_foreground_task` 10.0.0 的 `connectedDevice` 前台服务 + 静音常驻通知，退到后台/锁屏时保持 WAN 信令连接。提供通知权限、忽略电池优化、HyperOS 自启动/省电策略/最近任务锁定引导与真实降级状态。**不会开机自启，不承诺后台自动接受**；划掉最近任务、强行停止或重启后不保证还能接收。真机端到端验收状态见 [docs/CURRENT_STATUS.md](docs/CURRENT_STATUS.md)。 |
| **WebRTC P2P + TURN 兜底** | 远程传输优先尝试 STUN 打洞直连，失败自动回落到免费 TURN（推荐 ExpressTURN）或自建 `coturn` 中继；收发双端接入前台保活通知；支持网络切换（Wi-Fi ↔ 5G）即时重连与**外网大文件提醒阈值**（默认 50MB，可设为 0 关闭）。 |
| **局域网信任剪贴板 & 后台同步** | 支持不加入任何频道时在**已信任的局域网设备**间同步剪贴板（强制双向 mTLS 证书指纹校验，拒绝明文 HTTP，与私人频道共享 `messageId` 去重）；Android 新增下拉「推送剪贴板」磁贴、可选常驻快捷推送通知及可选 **Shizuku 后台自动监听**。 |
| **服务器档案、防蹭网票据与一键导入** | 「频道」页与「设置」页内置「服务器管理」：一次配置可无限复用、实时「测试连接」、修改一键同步关联频道；分享给朋友默认仅签发**单频道受限访客票据**（`tkt_`），导出整台服务器支持安全密码加密（`rmsend://server?e=...`）；教程与 AI 提示词支持配置串一键导入。 |
| **密码保护的多频道公网传输** | 支持同时配置多个自建服务器、免服务器公共频道或朋友分享的频道（`serverUrl + channelId + password`）；通过 `PBKDF2-HMAC-SHA256` + `HKDF-SHA256` 派生鉴权（通过 `X-Channel-Auth` / `Authorization: Bearer` 请求头传输，不暴露在 URL 日志中）与 `ChaCha20-Poly1305` 端到端加密密钥。 |
| **按频道隔离的「聊天」页** | 每个公网频道拥有独立聊天室（含局域网会话），支持端到端加密短文本秒发免确认、按房间本地持久化与服务器内存级短时离线暂存、URL 高亮点击跳转、气泡一键复制与回形针直接发文件；桌面端支持 `Enter` 发送 / `Shift+Enter` 换行。 |
| **隐私边界清晰的剪贴板同步** | 远程传输中的剪贴板同步**仅在「私人频道」生效**，共享频道在代码层硬性禁止。**默认关闭持续 1.2 秒轮询**（零后台定时器），支持按需开关或开启可选 **Shizuku** 后台自动同步；移动端默认开启「打开 / 切回前台自动同步」（适配小米 / HyperOS），并附带防循环回写保护与 Android 通知栏一键「复制」按钮。 |
| **离线扫码导入与防误分享** | 支持 `rmsend://channel?d=...` 分享链接与二维码导入，导入重复频道时可选择覆盖更新或保留两份；分享时**默认剥离私人频道标记与 TURN 中继凭据**，防止误授权或中继流量被蹭。Android 端内置基于 **CameraX + ZXing Core** 的原生离线相机与相册扫码器，**无 Google 服务（GMS）依赖**。 |
| **Android 通知与实时活动（本轮新增）** | Android 16+ Live Updates / HyperOS 超级岛显示传输进度，支持在传入文件通知上直接「接受 / 拒绝」；常驻通知文本随频道连接状态实时更新（release 构建同样生效）；所有通知小图标统一为单色 quicktile 剪影。 |
| **应用内更新与部署向导** | 内置 GitHub Release 应用内更新检查（支持流式 **SHA-256** 完整性校验）；「频道」页与「设置」内置 **免费 TURN 指南（ExpressTURN / Cloudflare）**、自建服务器手动教程与**可定制的 AI 自动化部署提示词**。 |

---

## 三种模式对比：LocalSend 原版 vs Rmsend

| 维度 | LocalSend 原版（`v1.19.2`） | Rmsend 免服务器模式（零部署） | Rmsend 自建服务器模式（推荐长期用） |
| --- | --- | --- | --- |
| **应用标识 / 共存** | `org.localsend.localsend_app` | `org.rmsend.rmsend_app`（可共存） | `org.rmsend.rmsend_app`（可共存） |
| **局域网传输（53317）** | v2 HTTP/HTTPS + 多播 | **100% 原版互通，零改动** | **100% 原版互通，零改动** |
| **远程传输 / 外网** | 无（实验性未启用） | 公共 MQTT over WSS（多节点切换，全帧 E2E 加密） | 自建 Axum Rust 信令（`X-Channel-Auth` 请求头鉴权） |
| **NAT 穿透 / 中继** | — | STUN 直连 + **免费 TURN（推荐 ExpressTURN）** + ≤ 2MB 加密托底 | STUN 直连 + 自建 `coturn` / 免费 TURN + ≤ 2MB 加密托底 + 服务器直传（默认 ≤ 32MB） |
| **服务端控制面** | — | 无需服务器 | 设备身份/认领、所有者批准、频道配置增量同步、设备撤销、入口地址同步 |
| **Android 后台接收** | — | 用户主动开启的 `connectedDevice` 前台服务（需通知权限与电池优化引导） | 同左，配合自建服务器信令 |
| **WAN 传输进度** | — | 进度页 / 悬浮胶囊、实时速度 ETA、取消发送/接收入口 | 同左 + 服务器直传 |
| **离线短消息 / 聊天室** | 局域网 `.txt` 弹窗确认 | 按频道隔离 E2E 聊天室 + 本地持久化 | 独立聊天室 + 本地持久化 + 服务端内存级离线暂存 |
| **剪贴板同步** | 无 | 局域网信任设备 mTLS / 私人频道 + Android 磁贴 / Shizuku | 局域网信任设备 mTLS / 私人频道 + Android 磁贴 / Shizuku |
| **服务器档案 & 防蹭网** | — | 无需服务器 | 一次配置复用、单频道访客票据 `tkt_`、加密备份 `rmsend://server?e=...` |
| **扫码与更新** | 无扫码、无内置更新 | CameraX + ZXing 离线扫码 + GitHub 更新（SHA-256） | 同左 + 应用内教程与 AI 部署提示词 |

### 主要功能一览

1. **公网多频道加密传输**：支持同时配置多个自建服务器、免服务器公共频道或朋友分享的频道，使用 `PBKDF2-HMAC-SHA256` + `HKDF-SHA256` 派生密钥与 `ChaCha20-Poly1305` 端到端加密（禁止有密码频道明文降级）；鉴权令牌通过 `X-Channel-Auth` / `Authorization: Bearer` 请求头发送，不暴露在 URL 日志中。
2. **局域网 / 公网双模式与省流量路由**：「发送」页分离局域网与公网设备，同设备双端在线默认优先走局域网直连，支持手动切换「强制走公网」与外网大文件流量提醒。
3. **服务端控制面与单地址接入（本轮新增）**：服务器级 Ed25519 设备身份（私钥仅存本机安全存储）；首台设备认领成为所有者，后续设备填写同一地址后获得 6 位验证码并等待所有者批准；服务器权威管理频道配置，客户端按 `revision` 增量同步、写冲突用 `If-Match` CAS；支持设备列表/撤销、入口地址同步与 `rmsend://server?d=...` 导入。单地址输入框同时识别裸地址、服务器导入串与单频道链接。
4. **服务器直传、WAN 进度与取消（本轮新增）**：自建服务器对不超过直传阈值（默认 32MB，可调/可关）的外网文件走加密二进制直传；独立「WAN 传输」进度页与悬浮胶囊显示实时速度、ETA、文件进度和路由，提供取消发送/接收入口、后台运行与打开下载文件夹（取消路径的已知缺口见 [docs/CURRENT_STATUS.md](docs/CURRENT_STATUS.md)）；统一 CrossFile 读取以兼容 Android `content://` 文件；信令控制帧不再复用已失效的旧连接，回到前台/后台服务启动后 600ms 防抖重连未连接的频道。
5. **Android 后台接收（本轮新增，需用户主动开启）**：设置页「后台接收」使用 `flutter_foreground_task` 10.0.0 的 `connectedDevice` 前台服务保持 WAN 信令连接，静音常驻通知显示已连接频道数并提供「打开 Rmsend / 关闭后台接收」按钮。设置页提供通知权限、忽略电池优化、HyperOS 自启动 / 省电策略 / 最近任务锁定引导，并明确显示「需要通知权限 / 已降级 / 后台接收中 / 启动失败」。**不会开机自启，不承诺后台自动接受**；划掉最近任务、强行停止或重启后不保证还能接收；重新打开 App 且开关仍开启、通知权限已授予时才会恢复；真机验收状态见 [docs/CURRENT_STATUS.md](docs/CURRENT_STATUS.md)。
6. **WebRTC P2P + TURN 兜底**：远程传输优先 STUN 打洞直连，失败自动回落免费 TURN（推荐 ExpressTURN）或自建 `coturn`；支持 Wi-Fi ↔ 5G 切网即时重连；外网大文件提醒阈值默认 50MB。
7. **按频道隔离聊天室 & 隐私受控剪贴板**：每个频道独立房间（含兼容原版的局域网会话），非剪贴板聊天记录按房间上限本地持久化，服务端支持短时离线重放；URL 自动高亮并可点击在浏览器打开；剪贴板同步硬性限定仅私人频道生效、默认关闭持续轮询。
8. **频道分享安全与界面优化**：Android 原生离线相机/相册二维码扫描（无 GMS 依赖）；重复导入可选择覆盖更新或保留两份；分享时默认剥离私人标记与 TURN 凭据；折叠式设置页搭配可在开关下方直接展开的高级设置；内置 GitHub Release 应用内更新（流式 SHA-256 校验）与 AI 自动化部署提示词生成器。
9. **轻量化自建服务端**：Axum WebSocket 服务端按房间细粒度加锁、拆分离线队列重放防死锁、分离连接限流与消息限流，并提供 `server/install.sh` 一键部署（Nginx TLS + Let's Encrypt + systemd + 控制面）与 Docker / GHCR 部署方式。
10. **Android 通知与桌面细节（本轮新增）**：Android 16+ Live Updates / HyperOS 超级岛显示传输进度，支持在传入文件通知上直接「接受 / 拒绝」；常驻通知文本随频道状态实时更新（release 构建同样生效）；通知小图标统一为单色 quicktile 剪影；Windows 11 修复 Win+V 剪贴板历史选择无法粘贴的问题。

---

## 技术栈与核心框架

| 层级 | 框架 / 核心技术 | 用途说明 |
| --- | --- | --- |
| **客户端 UI** | Flutter `3.41.9` + Dart | 跨平台界面、Material 3 响应式布局（桌面端 & 移动端） |
| **状态 / 路由 / 模型 / i18n** | Refena（`refena_flutter`）、Routerino、`dart_mappable` / `freezed`、Slang | 状态管理、导航、数据序列化与多语言代码生成 |
| **多线程与桥接** | Dart `Isolate`（`localsend_isolates` / `typed_isolates`）、`flutter_rust_bridge` `2.12` | 网络任务隔离出主线程，Dart ↔ Rust 类型安全调用 |
| **Rust 核心协议层** | `Tokio`、`Hyper` / `Reqwest` / `Rustls`、UDP 多播、`webrtc-rs`、`tokio-tungstenite`、`ring` / `ed25519-dalek` | HTTP v2 + mTLS、局域网发现、WebRTC P2P、WSS 信令、PBKDF2/HKDF/ChaCha20-Poly1305 加密、Ed25519 设备身份 |
| **自建信令、中继与控制面服务端** | Rust `Axum` + `Tokio`、SQLite 控制面、`coturn`（STUN / TURN）、Docker Compose & GHCR | 多频道鉴权、设备认领/批准、频道配置同步、密文转发、服务器直传、内存离线队列与中继兜底 |
| **Android 原生增强** | Kotlin `MethodChannel`、AndroidX `CameraX` + `ZXing Core`、`BroadcastReceiver`、`flutter_foreground_task` 10.0.0（`connectedDevice`） | 无 GMS 离线扫码、通知栏一键复制、传输与后台接收前台保活、Android 16+ Live Updates |
| **CI / 自动发布** | GitHub Actions | 自动构建 Windows 安装/便携版、Android arm64 APK、Linux x64 服务端、`SHA256SUMS.txt` 与 GHCR 镜像 |

---

## 仓库结构

| 路径 | 说明 |
| --- | --- |
| `app/` | Flutter 客户端（`localsend_app`，版本 `2.0.3+73`）：UI、Refena 状态管理、平台通道与持久化 |
| `app/assets/CHANGELOG.md` | 版本更新日志；本轮收口改动记在顶部「未发布」条目 |
| `packages/localsend_isolates/` | Dart isolate 网络层与 `flutter_rust_bridge`（FRB）Rust 插件绑定 |
| `packages/core/` | Rust 核心协议 crate（`localsend`）：HTTP v2、mTLS、组播、WebRTC、频道端到端加密 |
| `server/` | 自建 WebSocket 信令服务（Axum `/v1/ws`），含多频道鉴权、控制面（`server/src/control/`）、服务器直传与内存离线队列 |
| `server/install.sh` | Linux + systemd 一键安装 / 升级 / 回滚脚本（Nginx TLS + Let's Encrypt + 控制面） |
| `server/deploy/` | `docker-compose.yml`、`.env.example`、`turnserver.conf.example` 等自建部署模板 |
| `docs/` | 当前状态与验证边界（`CURRENT_STATUS.md`）、历史归档（`HISTORY.md`）等文档 |
| `cli/` | Rust CLI 客户端（`localsend-cli`） |
| `support/` | 构建打包脚本、Inno Setup 安装脚本与多语言文档 |

---

## 快速自建服务端

推荐主路径：在 Linux（systemd 环境，x86_64 / arm64）上用仓库自带的 **`server/install.sh`** 一键部署。默认基线为：**Nginx 终结 TLS（TCP `3443`）+ Let's Encrypt `shortlived` 证书（IP 证书或域名证书）+ 反向代理本机 `rmsend-server`**，并开启设备认领、所有者批准与频道配置同步控制面。

把 Linux 版二进制（重命名为 `rmsend-server`；Cargo 编译产物原名是 `server`）与 `server/install.sh` 放在同一目录，然后以 root 执行：

```bash
chmod +x install.sh rmsend-server
# 纯公网 IP 入口（Let's Encrypt IP 证书）
RMSEND_PUBLIC_IP=203.0.113.10 sh install.sh install
# 或使用域名入口
# RMSEND_DOMAIN=rmsend.example.com sh install.sh install
```

脚本会自动挑选空闲后端端口、生成并保护 `/opt/rmsend/.env`（0600）、配置 systemd（`MemoryMax=256M`、`StateDirectory=rmsend`）、签发或复用证书并写独立的 `rmsend-tls.conf`（不覆盖其他 Nginx 配置），最后只在终端输出：① 服务器地址 ② `待认领` / `已认领` ③ 一条 `rmsend://server?d=...` 一次性导入链接 ④ 下一步提示（**不打印** master key、频道密码或设备私钥）。

在手机 Rmsend「添加服务器」单框里粘贴该链接或只填服务器地址即可：首台设备直接成为所有者（认领窗口开启期间请尽快认领）；后续电脑等设备填同一地址，在手机上点「设为所有者设备」批准即可。

常用维护命令（在 `install.sh` 所在目录）：
- `sh install.sh upgrade`（新二进制先备份再替换，自检失败自动回滚）、`sh install.sh rollback`
- `sh install.sh status` / `sh install.sh show-config`（只输出非秘密摘要）
- `sh install.sh reopen-claim`（所有设备私钥丢失救援；**会撤销全部现有设备**）、`sh install.sh set-entry-url https://新入口`

### 服务端控制面：设备身份、认领与频道同步

- **首次认领**：安装完成后 `claim=open` 期间，在手机「添加服务器」单框粘贴 `rmsend://server?d=...` 导入链接或只填服务器地址，首台设备成为所有者。请尽快认领：认领窗口开启期间，任何能访问该入口的人都可能抢先注册。
- **所有者批准新设备**：已认领后，后续设备填写同一地址会得到 6 位验证码并进入「等待所有者批准」（10 分钟内有效）；在线所有者会收到请求，核对验证码后点「设为所有者设备」批准，也可拒绝或撤销设备。设备身份是每台设备本地的 Ed25519 密钥对，私钥仅存本机安全存储。
- **频道配置同步**：服务器是频道名称、密码密文、成员/邀请与删除 tombstone 的权威来源；客户端按 `revision` 增量拉取并处理 `config.changed` 推送，写冲突用 `If-Match: <revision>` CAS 返回 409，不静默覆盖。启用状态、下载目录、通知、草稿、聊天记录等**本地偏好不跨设备同步**；「从本机移除」与「全局删除服务器频道」严格区分。
- **单地址接入**：一个输入框同时识别裸地址、`rmsend://server?d=...` 导入串、`rmsend://channel?...` 单频道链接；也可从「高级」手动填写旧版服务器/频道参数。
- **服务器直传**：自建服务器（`ws` 频道）对不超过阈值的外网文件提供 E2E 加密二进制直传（默认 **32MB**，可在「频道」页调整，设为 0 关闭）；超过阈值仍走 WebRTC P2P / TURN，P2P 失败时 ≤ 2MB 小文件走加密信令托底。
- **信任模型**：控制面开启后频道密码以 AES-256-GCM 密文存于服务器，主密钥来自 `/opt/rmsend/.env` 的 `RMSEND_MASTER_KEY`（0600）——**服务器托管密钥，非零知识**。入口地址变更只对在线设备实时同步，离线设备需旧入口保持可达直到同步；全部设备私钥丢失时可在服务器本机执行 `sh install.sh reopen-claim`（会撤销全部现有设备）。

公开能力探测端点 `GET https://<入口>/.well-known/rmsend` 返回 `serverId`、`apiVersion`、`wsUrl`/`entryUrl`、`relayMaxBytes`、`claim`（`open`/`closed`）与 `capabilities`，**不包含**频道列表、密码、密钥或设备信息。

### 防火墙 / 安全组端口

| 方向 | 协议 | 端口 | 用途 |
| --- | --- | --- | --- |
| 入方向 | TCP | `3443`（或自定义 `RMSEND_TLS_PORT` / `443`） | Nginx HTTPS/WSS 反代入口（Rmsend 对外主入口） |
| 入方向 | TCP | `80` | Let's Encrypt HTTP-01 证书签发与自动续期验证 |
| 入方向 | TCP / UDP | `53317` | 局域网传输与组播发现（客户端本机） |
| 入方向 | TCP / UDP | `3478`（可选） | 自建 `coturn` STUN / TURN |
| 入方向 | UDP | `49152-49352`（可选） | 自建 `coturn` TURN 中继端口段 |

环境变量表、CLI 子命令、信任模型（频道密码在服务器侧 AES-256-GCM 托管，非零知识；离线设备收不到已失效旧入口地址变更）以及 Docker Compose、coturn、Cloudflare Tunnel 等高级部署方式，全部见 [server/README.md](server/README.md)，也可在应用内「频道 → 部署教程 / AI 提示词」中获取一键脚本版 AI 部署提示词。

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

## 开源协议与致谢

- **Rmsend** 是独立项目，与 LocalSend 官方无隶属关系；它基于 [**LocalSend**](https://github.com/localsend/localsend)（© Tien Nam Do 及全体 LocalSend 贡献者）进行二次开发，并保留上游的版权与许可声明。
- **Rmsend** 的修改与新增代码同样以 [**Apache License 2.0**](LICENSE) 发布；© 2026 Rmsend contributors。
- 本项目使用或参考了 `flutter_rust_bridge`、`webrtc`、`axum`、`coturn`、AndroidX `CameraX` 与 `ZXing Core` 等优秀的开源组件。

> 安全提示：请勿将自建服务器的 SSH 密码、TURN 凭据、访问令牌或个人隐私信息提交至公开代码仓库。
