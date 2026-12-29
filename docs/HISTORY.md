# Rmsend 开发历史

> 最后更新：2026-12-30（Asia/Shanghai）。当前状态见 [CURRENT_STATUS.md](CURRENT_STATUS.md)，产品介绍见 [README.md](../README.md)。
>
> 本文把 2026-12-29 至 2026-12-30 凌晨的规划、进度、交接、部署报告、速率报告与两份临时调研合并为一条时间线，保留“问题 → 根因 → 改动 → 验证”的经验。旧文档已在合并后删除，不再保留单独文件。
>
> 基线：`main` 分支，上一提交 `d8058db`（2026-12-28）。2026-12-29 各阶段当时未提交；收口时已把合并后的改动提交并推送到 `origin/main`（最新提交看 `git log -1`）。
>
> 隐私约定：本文不写真实公网/内网地址、个人域名、设备名、账号、口令、令牌或密钥值；需要指代部署位置时统一写 `<部署主机>` / `<example-domain>`。旧文档含这些真实值，已在 2026-12-30 的敏感数据审计中随原文件删除。

## 0. 时间线速览

| 时间（CST） | 阶段 | 结果与证据 |
|---|---|---|
| 2026-12-29 00:58–01:15 | Android SAF 接收、Rust fd writer、极速通道超时与接受态 | 500,003 B / 700,000 B / 局域网 500,000 B 真机保存，SHA-256 一致 |
| 02:00–02:13 | 服务端 Trickle ICE（`CANDIDATE`）升级 + coturn 审计 | 公网 WSS 能转发候选；确认 wire 字段名是 `sdpMlineIndex` |
| 02:42–02:59 | 加密二进制 relay（`/rmsend/v1/relay/{id}`）上线 | 服务端 30/30 测试；内存透传、50 MiB 上限 |
| 上午–10:44 | WAN `content://` 读取层、错误分类、取消与统一进度 UI | analyze 0；Flutter 318/318；真机矩阵只完成一部分 |
| 11:05–12:22 | WAN 提速：诊断 Cloudflare 路径 + IP 证书 TLS 3443 + 批量加密 | PC→ECS 32 MiB 约 4–5.5 MiB/s；客户端默认阈值 10 → 32 MiB |
| 14:34–14:57 | 手机→PC 9/30 MiB 真机「服务器直传」 | 双端 SHA-256 一致；30 MiB 28.053 s = 1.069 MiB/s |
| 15:00–15:06 | R1–R5 方向调研、下一阶段执行任务书 | 形成控制面 M0–M4 与 R4/R5 的范围和决策基线 |
| 18:35–19:26 | R4 速率验证 | 手机→PC 30 MiB 12.793 s = 2.459 MB/s；确认无 2 MB/s 限速 |
| 19:32–21:00 | 控制面 M0–M4 上线 + 真机认领/批准/迁移 + R5 | server 38/38；单测 59/59；widget 13/13；真实服务端 E2E 8/8 |
| 21:40–24:00 | Android 后台接收：定位 stale connection、P0-1..P0-4 | 代码完成、analyze 0、定向 22 项通过；端到端接收未完成 |
| 2026-12-30 00:32–01:40 | 通知图标修复、release 通知文字刷新、文档合并 | 图标用户确认已变；本轮 analyze 0；仅定向测试，未全量回归 |

## 1. 2026-12-29 凌晨：Android SAF 接收与极速通道

**现象**：手机通过 WAN 接收文件时保存失败（`PathAccessException ... Operation not permitted`）；重试出现重复文件；用户点「接受」后界面仍停在确认页，像没反应。

**根因**

- Android 10+ scoped storage：SAF 返回 `content://` tree URI，旧代码把它还原成 `/storage/emulated/0/...` 裸路径再用 `dart:io File` 写，必然 EPERM。
- 极速通道 ACK 超时固定 8 s，而慢中继上 ACK 要 ~43 s；发送端超时后改走 WebRTC，接收端因此保存两份（第二份被 Provider 重命名为 `(1)`）。
- 接受之后，迟到的 `Connected` 状态把 UI 覆盖回 waiting，确认页又没有及时关闭，所以看起来「点接受没用」。

**改动**

- 新增 `app/lib/util/native/incoming_file_saver.dart`：统一 `IncomingFileHandle`（`add` / `finish` / `abort`），Android `content://` 走 `createFileAndroid` → SAF fd → Rust `createFileWriter`；`abort` 删除半成品。
- Rust 新增 `RTCFileWriter` / `create_file_writer`（仅 Unix/Android）；`MainActivity` 的 `createFile` 返回 `displayName`，新增 `deleteContentUri` 通道。
- 极速通道 ACK 超时改为 `clamp(12s + size/16, 15s, 45s)`（非 fastPath 25 s）；fastPath ≤ 512 KiB，托底上限 2 MiB，每片 24 KiB。
- WebRTC 接收改走 `openIncomingFile`；接受后立即关闭确认页并开始接收；已决定后忽略迟到的 `Connected`。

**验证**：强制信令 500,003 B（fastPath）桌面 23.308 s 收到 ACK，手机 SAF 保存仅 36 ms，SHA-256 一致；强制信令 700,000 B（WebRTC）手机接受后约 0.45 s 返回聊天并保存，SHA-256 一致；局域网 HTTP 500,000 B 回归哈希一致；`flutter analyze` 0；相关测试 9/9。

**教训**：SAF 只解决「能不能写」，不提高网络吞吐；超时要按真实链路取动态值；确认页/完成态必须防迟到的异步事件回写。

## 2. 服务端 Trickle ICE 与 coturn 审计（02:00–02:13）

**问题**：旧信令只转发 OFFER/ANSWER，必须等 ICE 收集完成，配了 TURN 时单边最多干等约 7 s，双边相加可达 14 s。

**改动**：`WsClientMessage` / `WsServerMessage` 新增 `CANDIDATE`；`ws_controller` 按 `sessionId + target` 定向转发；客户端边收集边发送。另对 coturn 做了只读审计（4.19.2，UDP/TCP 3478，relay 49152–49352，`total-quota=50`，`max-bps` 未设置）；STUN、TURN Allocate、CreatePermission、真实 UDP 中继与 Refresh 均实测通过。

**验证**：`cargo test -p server` 28/28；公网 WSS 用两个临时客户端转发一条 candidate，字段全部一致，旧路径 RTT 约 485 ms。**关键发现**：Rust `serde(rename_all = "camelCase")` 对 `sdp_mline_index` 实际产出 `sdpMlineIndex`（小写 m、l），不是浏览器标准的 `sdpMLineIndex`；仓库内两端一致，自写探针必须用实际字段名。

**教训**：wire 格式要以实测为准；「升级服务端、客户端稍后跟进」的协议扩展需保持向后兼容。安全组是否永久覆盖整个 TURN 端口段仍需人工确认。

## 3. 加密二进制 relay 上线（02:42–02:59）

**问题**：5G CGNAT 下 WebRTC P2P 会失败，回退到 Base64 JSON 的加密信令托底慢（900 KB 约 20 s 级），且体验不如直传。

**改动**：新增 `/rmsend/v1/relay/{transfer_id}`（并保留 `/v1/relay/...` 兼容）。发送端 HTTP POST 密文帧、接收端 GET 拉取；服务端 `mpsc` 纯内存透传、不落盘。明文按 256 KiB 分块做 ChaCha20-Poly1305，每帧 4 B 长度头 + 16 B tag，末尾 4 B 零长 EOF；服务端单文件上限 50 MiB（按密文计）、`MAX_RELAY_SLOTS=64`、`RELAY_IO_TIMEOUT=45s`。当时客户端默认直传上限为 10 MiB。

**验证**：`cargo test -p server` 30/30；1 MiB / 320 KiB / 128 KiB / 0 B / 错误 token / 413 等黑盒探针通过。上线后服务端二进制替换、systemd 重启成功；明文 TCP 3000 对公网放行（当时为了兼容旧客户端）。

**教训**：这条通道绕开打洞、明显改善中小文件中转，但新增了公网攻击面——`SERVER_ACCESS_TOKEN` 当时未启用、relay 无按 IP 限流、`MAX_RELAY_SLOTS` 只限槽位；安全加固成为长期待办。

## 4. WAN `content://` 读取层、取消链路与统一进度 UI（上午–10:44）

**问题**：手机选文件后走 WAN 发送报 `PathNotFoundException ... content://...`；发送错误被 `catch (_)` 吞掉后静默转 WebRTC，PC 端长时间停在「正在接收…」并留下 0 B 文件；手机端只有默认黑色 SnackBar 与旧对话框，没有统一进度页。

**根因**：三个发送调用点直接把 `content://` 当普通路径 `File(path).open()`；`webrtc_sender` 捕获过宽导致任何异常都降级；发送端取消不会通知接收端，接收端只能等 45 s 超时。

**改动**

- 新增 `cross_file_reader.dart`：`CrossFileByteSource` / `CrossFileChunkReader`，`content://` 仅 Android 走 `UriContent().getContentStream(Uri, bufferSize: 1 MiB)`，不落盘、不整文件读入；短读用 `StreamIterator` + 残留缓冲拼成精确 256 KiB 块；`readAllCapped` 限制托底读入。
- 直传 / WebRTC / 信令托底三处调用点全部替换；仅 `DirectRelayUnsupportedException`（404）才降级 WebRTC，其他错误 fail fast；新增 `relay_cancel` 控制帧，接收会话对象化，取消时 abort 请求并删除半成品。
- 新增 `WanTransferState` / `WanTransferSession` / `wanTransferProvider`；发送/接收共用 `WanProgressPage`，加 `WanTransferPill` 与主题化 `SnackBarTheme`；150 ms 进度限流、3 s 滑窗测速和 ETA、取消确认与后台运行。
- 自动化新增 60 项测试（读取 16、主题 8、状态 11、页面 25）；当轮 `flutter analyze` 0、全量 318/318。

**未完成与遗留**：真机矩阵只做了部分；**Major-1** 仍未修——WebRTC P2P 的 `dispose()` 不会中止 Rust 已 spawn 的任务，对端可能继续发送或误判完成。另有若干 Minor：多会话胶囊只记单 id、直传确认页 `popIfPossible` 可能误退、终态 session 延迟清理。

**教训**：只对可降级的异常降级；进度页文案必须区分「已入发送缓冲」和「对端已落盘」；自动化全绿不能替代真实双端矩阵。

## 5. WAN 提速：Cloudflare 路径、IP 证书 TLS 3443、批量加密（11:05–14:57）

**定位**：频道仍指向 Cloudflare Tunnel 入口，同一 8 MiB 负载 Cloudflare 60 s 未完成（0.11–0.14 MiB/s），源站直连 2.6–2.9 MiB/s（相差 10–25 倍）。次要因素是 Dart `bufferOutput=false`、4 B 帧头单独 `add`、未设 `contentLength`；合成测试中「合并写 + 精确 contentLength」从 3.25 → 4.93 MiB/s。另实测：未备案域名访问内地节点会被 ICP 拦截，故放弃「DNS-only 域名」路线，改签 Let's Encrypt IP 地址证书。

**改动**

- 客户端：一次加密 1 MiB（4 × 256 KiB）返回线格式帧，Dart 单次 `add`；仅 `bytes` 或普通文件 `File.length()` 可精确确证时设 `contentLength`，`content://` 保持 chunked；EOF 直接 `close()`。Rust 新增可复用 `RelayCipher` 与 `encrypt_relay_frames`（FRB）；接收端改队列式 `RelayFrameStreamReader`。默认直传上限 10 → **32 MiB**。
- 服务端：Nginx 在独立 TCP **3443** 终结 TLS（Let's Encrypt IP 证书，160 h，`shortlived`，acme.sh 每日 4 次续期），反代本机 `3000` 端口；不开 HTTP/2，保留 HTTP/1.1；8443 已是 DSH Web 远程入口，不能占用；没有采用原计划书偏好的 Rust 内置 TLS（axum-server）。
- 配置迁移：PC 两频道 + server profile 切到 `wss://<部署主机>:3443/rmsend/v1/ws`，重建 Windows Release 后实连 2 条 ESTABLISHED；手机 14:35 安装新 APK 并切两频道。

**验证**：PC→ECS TLS 3443 32 MiB：上传 4.1–5.3 MiB/s、下载 4.1–4.5 MiB/s；手机→PC 9 MiB 与 30 MiB 两个文件走「服务器直传」，PC 落盘 SHA-256 与源一致，ECS access log 可见手机 POST + PC GET 同一 relay id。30 MiB 计时 28.053 s = 1.069 MiB/s（8.97 Mbit/s）；当时手机走 5G NR、Wi-Fi 关闭。全量 318/318、analyze 0 在改后重建。

**教训**：先分清「路径慢」和「写法慢」，网络入口的收益远大于微优化；阈值不是限速；不要在 50 MiB 服务端上限边缘设 45–50 MiB 阈值（帧头/tag 会使密文略超）；测试中的 ±50% 合成结果噪声大，不应当作定论。证书有效期很短，**续期是持续风险**。

**仍开放**：PC→手机反向大文件、Wi-Fi 对比、旧入口/旧 APK 严格 A/B 没做；P2P/TURN 大文件与 webrtc-rs 升级未做；安全加固未做。

## 6. R1–R5 方向调研与下一阶段任务书（15:00–15:06）

基于 WAN 提速后的基线，把用户提出的五件事整理为任务：

- **R1** 客户端只填服务器地址即可完成配置（地址归一化、能力探测、自动认领、禁止静默降级明文）；**R2** 部署脚本自动生成并输出配置、改 AI 提示词和教程；**R3** 服务器级频道配置同步（列表/重命名/新增删除/密码轮换/入口地址）；**R4** 速率验证；**R5** 手机/PC 一键打开下载文件夹。
- 决策基线：第一台接入设备自动成为 owner；新增设备只走方式一（owner 点批准）；所有 owner 平级；频道密钥第一版由服务器托管（AES-256-GCM 信封，**不是零知识**）；owner 同步五类配置；频道按 `channelId` 认领合并；本机偏好不跨端同步。
- 约束：不破坏已上线的 LAN HTTP 与 WAN TLS 3443 基线；不复制/回退既有未提交改动；不把真实密钥写进文档。

## 7. 控制面 M0–M4 与真机认领/批准/迁移（19:32–21:00）

**服务端**：新增 `server/src/control/{mod,auth,handlers,store,tests}.rs`：SQLite（WAL）、设备 Ed25519 身份与 owner 审批、AES-256-GCM 频道密码信封、`If-Match` revision CAS、tombstone 事件流、邀请票据（DB 只存 hash）、审计；新增 `/.well-known/rmsend`、设备/同步/频道/控制 WS 等路由；旧 `/v1/ws`、`/v1/relay` 全部保留，旧客户端不受影响。`server/install.sh` 提供 install / upgrade / rollback / status / show-config / reopen-claim / set-entry-url，升级前备份数据库与旧二进制，失败可回滚。

**客户端**：新增 `server_address.dart` 解析；`app/lib/provider/control_plane/*`：签名客户端、频道合并（全量/增量/tombstone）、设备密钥（`flutter_secure_storage`）、控制面服务（注册、pending 轮询、owner push、同步、频道 CRUD+CAS、批准/撤销、密码轮换、票据、旧频道迁移）；新增添加服务器/验证码/批准弹窗/服务器控制详情页，以及 `ControlPlaneWatcher` 全局审批。`ServerProfile` / `ChannelConfig` 增加 `serverId`、`deviceId`、`role`、`configRevision`、`entryUrl`、`revision`、`keyVersion`、`serverManaged` 等字段。

**修复过的真实 bug**：`ControlPlaneClient._send` 遍历 `request.headers` 触发 `ConcurrentModificationError`；`entry_from_headers` 把 loopback Host 写进入口（已忽略 loopback/unspecified）；pending 轮询复用了已关闭的 `HttpClient`；批准后弹窗不关、弹窗出现两次、已撤销设备仍显示；界面示例暴露真实 IP（改为占位样例）；Windows Win+V 选历史项不粘贴（新增 `windows_clipboard_history_fix.dart`）。

**验证**：`cargo test -p server` 38/38；控制面单测 59/59（22+17+13+7）、widget 13/13、真实 Rust server + Dart 的 E2E 8/8；`flutter analyze` 0。真机：手机首次认领为 owner；PC 填地址进入 pending → 手机批准 → PC active 并拉全量；旧频道由手机迁移，服务器注册表出现两条 serverManaged 频道（后有 rev 更新）。部署脚本已在服务器上实测首次升级、二次升级（含 DB 备份）与 TLS 自检。

**未做 / 未验证**：`SERVER_ACCESS_TOKEN` 仍未启用、明文 3000 仍对公网开放、控制面接口已在 3443；离线设备收不到已失效入口地址的变更；`install.sh` 的首次安装完整路径与回滚只在已有环境验证；临时/备份目录待清理。

**教训**：设备身份必须独立于频道密码（否则密码轮换会锁死离线设备）；版本必须用服务器单调 revision + CAS；托管密钥简化体验但改变安全承诺，文档必须明说（非零知识）。

## 8. R4 速率验证：没有 2 MB/s 限速（18:35–19:26）

- 手机→PC 30 MiB 随机文件，5G NR（Wi-Fi 未连接）：PC 落盘 12.793 s = **2.459 MB/s = 2.345 MiB/s = 19.67 Mbit/s**，SHA-256 一致，ECS access log 同一 relay id。
- 同一时段 PC→ECS TLS 3443 黑盒 32 MiB：上传 4.367 / 5.248 MiB/s（36.63 / 44.02 Mbit/s），下载 3.719 / 3.856 MiB/s（31.20 / 32.35 Mbit/s），约为 75 Mbps 理论 8.94 MiB/s 的 42–59%。
- 代码只读核对：没有应用层限速；**32 MiB 是路由阈值**，不是限速；>32 MiB 走 WebRTC P2P/TURN；P2P 失败后只有总大小 ≤2 MiB 才进「加密信令托底」，>2 MiB 直接报「超过 2MB 托底上限」。
- 未做：Wi-Fi 对比（已保存 AP 不在扫描范围）、PC→手机反向 30 MiB、>32 MiB 真机超大文件（仅代码核对）。手机实测从上一轮 1.069 到本轮 2.345 MiB/s，波动指向蜂窝上行条件，而不是 ECS 带宽；不能拿不同条件做严格倍数结论。

## 9. Android 后台接收：从 `channel closed` 到 P0 落地（21:40–24:00）

**事故时间线**：21:40:16 手机收到 offer 通知（当时仍是旧连接）→ 21:40:18 MIUI `GreezeManager` 快速冻结、清掉 TCP socket，服务端记录 Disconnect → 21:40:22 用户回前台，信令其实**已经重连成功** → 21:40:22.547 用户点接受 → 0 B 失败，日志 `AnyhowException(channel closed)`。

**根因（已坐实）**：`_IncomingRelaySession` 在 offer 到达时缓存了 `state.connections[config.id]` 这个旧连接对象；重连后 `state.connections` 已是新对象，但 `_sendControl` 仍用旧对象发 `relay_accept`，而旧连接的 Rust channel 已关闭。不是网络没恢复，不是文件权限，也不是服务端超时；`webrtc_receiver` 的 `acceptOffer` 有同类 stale connection。

**P0-1 修复**

- 新增 `sendViaCurrentSignalingConnection`：发控制帧时读当前 `connections[id]`，仅 `phase == connected` 才可用；如果旧连接发送失败，不重试同一对象，等新 connection 再试；默认 10 s 超时，抛可读的 `SignalingConnectionUnavailableException('网络重连失败，请重试')`；`isCancelled` 可中断等待（`SignalingConnectionWaitCancelled`）。
- `_IncomingRelaySession` 不再缓存 connection；直传 `_sendControl` 与 `webrtc_receiver` 的 `acceptOffer` 都改走 resolver。
- `RemoveSignalingConnectionAction` 增加 `expectedConnection` 代际比较；晚到的旧连接失败不能删掉新连接。
- 回前台/服务启动后调用 `scheduleResumeConnectionCheck()`：600 ms 防抖，仅在启用频道有任一「connections 为空或 phase 非 connected」时触发 `ReconnectOnNetworkChangeAction`。

**P0-2 前台服务**：锁定 `flutter_foreground_task: 10.0.0`；Manifest 用 `foregroundServiceType="connectedDevice"` 及 `FOREGROUND_SERVICE_CONNECTED_DEVICE`、`POST_NOTIFICATIONS`、`WAKE_LOCK`、`CHANGE_NETWORK_STATE`、`REQUEST_IGNORE_BATTERY_OPTIMIZATIONS` 等权限，**不用 dataSync**（Android 15+ 后台 24 h 累计 6 h 限制）。通知通道 `rmsend_background_receive`（LOW、静音、onlyAlertOnce）；`TaskHandler` 是空壳，不建网络/轮询，通知按钮只用 `sendDataToMain` 把 `openApp` / `stopBackgroundReceive` 交给主 isolate；`ForegroundService` 统一 reconcile「传输通知」与「后台待命」两种状态，共用一个服务，不互相覆盖；`autoRunOnBoot: false`，手动开启才启动，WakeLock/WifiLock 开启，仅状态变化时 `updateService`。

**P0-3 生命周期**：`main.dart` 的 `AppLifecycleState.resumed` 调用 `backgroundReceiveProvider.onAppResumed()`；恢复到前台时重新读权限并在需要时重启服务；后台通知文本按已连接频道数更新（「已连接 n 个频道 · 正在等待接收文件」/「信令重连中…」）。

**P0-4 设置 UI**：新增 `BackgroundReceiveSettingsContent` 于设置页：开关、7 个状态（disabled / checking / permissionRequired / starting / running / degraded / error）；清单式权限引导：通知权限 → 忽略电池优化 → HyperOS 自启动 → 省电策略「无限制」→ 最近任务锁定；未授权时明确「已降级/需要通知权限」，不假装运行；说明划掉任务/强停/重启后不保证收到，重新打开 App 且开关仍开会恢复。

**收尾修复**

- **通知小图标**：`MainActivity` 3 处 `setSmallIcon` 从全彩 `R.mipmap.ic_launcher` 改为 `R.mipmap.ic_launcher_quicktile_foreground`，并 `.setColor(0xFF00897B.toInt())`；`AndroidManifest` 新增 `meta-data org.rmsend.rmsend_app.background_receive_icon`；`packages/localsend_isolates/lib/util/foreground_service.dart` 使用 `NotificationIcon(metaDataName: ..., backgroundColor: Color(0xFF00897B))` 并传入 `startService` / `updateService`。已构建安装，用户确认图标变了。
- **release 下通知文字不刷新**：排查发现 `ReduxProvider.onChanged` 只在装了 observer（仅 debug 安装）时触发；改为 `_ref.stream(signalingProvider).listen` 后，release 安装的通知文字能随连接数更新。这是 release-only 行为差异的典型例子。

**验证（截至整理时点）**

- `flutter analyze` 无问题；`signaling_connection_test.dart` 6 + `direct_relay_test.dart` 11 + `file_fallback_test.dart` 5 = **3 组 22 项通过**；最新源码已构建、安装到 Android 17/SDK37 测试机。
- 真机只做到：看到文件请求通知与修正后的图标，随后用户点了「拒绝」。**完整端到端文件接收未完成，不能写成接收成功**。没有验证锁屏/后台 5 min/30 min、接受后 0→100%、SHA-256、断网恢复、通知权限拒绝、重启恢复、耗电等。
- 测试机开 VPN 时曾出现信令 TLS 链路重连失败；临时关闭 VPN 后连接恢复正常。原因未定位，不能当作应用缺陷或已解决。
- 本轮只重跑了定向 22 项，没有在最新源码上重跑全量测试。

## 10. 2026-12-30 凌晨：文档合并与收口

- 把根目录 6 份大文档、`docs/history/*` 5 份、`docs/temp/*` 2 份以及 RATE 报告共 14 份旧文档合并为 `docs/HISTORY.md`（本文）与 `docs/CURRENT_STATUS.md`，随后删除旧文档。
- 敏感数据审计：删除旧文档，清洗测试夹具里的真实服务器地址、个人域名与设备别名。
- 更新中英文 `README.md`，清理构建缓存/临时产物，提交本次全部源码与文档改动并推送到 `origin/main`。

## 11. 跨阶段经验教训

| 主题 | 根因 | 采取的动作 | 验证边界 |
|---|---|---|---|
| 裸路径写共享存储必败 | scoped storage；SAF URI 被还原成裸路径 | fd writer + `openIncomingFile` + abort 删除 | 500,003 / 700,000 B 真机 SHA 一致 |
| 超时过短会制造重复 | 8 s 固定 ACK 超时无法覆盖慢中继 | `12s + size/16` clamp 15–45 s | 23.308 s 实测 ACK |
| stale connection | 会话缓存 offer 时的连接对象 | resolver + 等新连接 + 代际清理 | 22 项定向测试；真机未端到端 |
| 路径慢被误归因为代码慢 | Cloudflare Tunnel 入口 | IP 证书 TLS 3443 直连 + 缓存优化 | 10–25× 黑盒差；真机 9/30 MiB |
| 阈值不是限速 | 32 MiB 被当成速率设置 | 文档+代码核对，不改带宽 | 30 MiB 2.345 MiB/s 实测 |
| wire 字段想当然 | serde camelCase 把 `sdp_mline_index` 变成 `sdpMlineIndex` | 探针按实际字段发，记录陷阱 | 公网 WSS 探针通过 |
| 只有 debug 才有的 onChanged | `ReduxProvider.onChanged` 依赖 observer | 改用 stream listen | release 通知文字刷新 |
| 权限要如实显示 | 系统权限无法静默获得 | 7 状态 + 清单 + 降级文案 | 真机矩阵未跑完 |
| 脚手架/自动化绿不等于验收 | 只跑了单测与冒烟 | 在文档中区分「已验证/未验证」 | 本文与 CURRENT 均标注 |

## 12. 已被取代、已废弃或明确不采用

| 方案 | 结论 |
|---|---|
| Cloudflare Tunnel 作为 WAN 数据面 | **历史/已取代**：慢 10–25×；仅保留旧客户端兼容，PC/手机已切 TLS 3443 |
| DNS-only 未备案域名直连 | **不采用**：内地节点被 ICP 拦截（实测 403 备案阻断页） |
| Rust 进程内 TLS（axum-server） | **未采用**：改用 Nginx 终结 TLS，0 改动服务端二进制 |
| 8443 端口 | **未使用**：已属于 DSH Web 远程入口，不能复用 |
| 默认直传阈值 10 MiB | **已取代**：改为 32 MiB |
| 45–50 MiB 阈值 | **不采用**：紧贴服务端 50 MiB 密文上限会 413；32 MiB 留余量 |
| `dataSync` 前台服务做全天待命 | **不采用**：Android 15+ 6 h/24 h 配额；改 `connectedDevice` |
| FCM/厂商推送、后台 auto-accept | **不做**：用户明确否决/超出本期 |
| 固定 8 s fastPath ACK 超时 | **已取代**：动态 15–45 s |
| 把 SAF tree URI 当普通路径写 | **已废弃**：改 SAF fd + Rust fd writer |
| `sdpMLineIndex` wire 示例 | **已更正**：实际为 `sdpMlineIndex` |
| 单频道密码/墙钟 `nameUpdatedAt` 同步 | **已取代**：控制面 revision + CAS + tombstone |
| 纯明文 TCP 3000 作为长期入口 | **历史兼容**：仍在监听，安全加固待办（启用 token、限流、关闭公网 3000） |
| WebRTC 只靠 `dispose()` 取消 | **未修（Major-1）**：需显式 cancel token + 关闭 PeerConnection + 对端通知 |
| 旧「点接受没反应」/0 字节残留 | **已修**：见第 1、4 节 |

## 13. 验证台账：哪些已经证明，哪些没有

**有记录的验证**

- 2026-12-29 早上 SAF 三组真机传输；Trickle ICE 公网/WSS 探针；relay 黑盒与 server 30/30；WAN 读层/UI 当轮 318/318、analyze 0；提速后 PC→ECS + 手机→PC 真机；控制面 server 38/38、59/13/8 测试与真机认领/批准/迁移；R4 手机 30 MiB 两轮计时。
- 12-30 收口轮：`flutter analyze` 0；最新源码重跑全部 unit/widget 测试 **427/427**（含定向 3 组 22 项）；最新 APK 已构建安装，通知图标经用户确认已变。

**明确未验证或不能当作通过**

- Android 后台接收的完整端到端（仅见通知/图标 → 用户拒绝）；锁屏/后台 5、30、120 分钟；断网重连下 `relay_accept` 重发；关闭开关后的 Disconnect；通知权限拒绝；重启恢复；耗电。
- WAN 任务书 `7.2 的 10 项真机矩阵：`content://` 文件管理器选文件、50/300 MB P2P/TURN、取消/强杀、autoAccept、旧服务端 404 降级、PC→手机反向等。
- Wi-Fi 对比、旧 APK/旧入口严格 A/B、PC→手机反向 30 MiB、>32 MiB 真机超大文件。
- 收口轮没有重跑 live E2E、Rust 测试或重新构建产物；最新源码的 unit/widget 全量已重跑通过（427/427）。
- `SERVER_ACCESS_TOKEN` 启用后的鉴权回归、relay 限流、生产关闭明文 3000。
- acme 证书在 2026-12-31 续期后是否按预期 reload。

## 14. 关键常量与阈值索引

> 这些是路由、分片、超时与测试常量，不是限速设置；数值以当前代码为准。

| 项 | 值 | 阶段/说明 |
|---|---|---|
| fastPath 阈值 | 512 KiB | 信令托底小文件快路径（第 1、4 节） |
| 加密信令托底上限 | 2 MiB | 超过即不走托底 |
| 托底分片 | 24 KiB | Base64 后走 JSON 控制帧 |
| fastPath ACK 超时 | clamp(12s + size/16, 15s, 45s) | 旧 8 s 已废弃；非 fastPath 25 s |
| relay 明文块 | 256 KiB | ChaCha20-Poly1305，4 B 长度头 + 16 B tag |
| relay 批量帧 | 1 MiB（4 块） | Dart 单次 add，FRB 一次加密 |
| EOF 帧 | 4 B 零长度 | 由接收端 RelayFrameStreamReader 识别 |
| 服务端 relay 单文件上限 | 50 MiB（密文计） | `MAX_RELAY_FILE_BYTES=52428800` |
| 客户端默认直传阈值 | 32 MiB | 旧 10 MiB 已取代；不是限速 |
| relay 并发/超时 | slots 64、capacity 32、TTL 60 s、IO 45 s | 只做内存保护，不是按 IP 限流 |
| WebRTC 发送块 / Rust 子块 | 256 KiB / 60 KiB | Rust `webrtc = "0.14.0"` |
| WebRTC 缓冲水位 | 高 2 MiB / 低 512 KiB | P2P/TURN 背压 |
| 读取 buffer | 1 MiB | `CrossFileChunkReader`，输出仍按 256 KiB 精确拼块 |
| 后台回前台重连防抖 | 600 ms | `scheduleResumeConnectionCheck` |
| 发控制帧等当前连接 | 10 s 超时 | `sendViaCurrentSignalingConnection` |
| 前台服务类型 / 插件 | `connectedDevice` / `flutter_foreground_task` 10.0.0 | 不用 dataSync |
| 通知刷新节流 | 500 ms | 仅传输进度；待命文本只在变化时更新 |
| 进度 UI 刷新 / 测速窗口 | 150 ms / 3 s | `WanTransferSession` |
| 测试口径（分时点） | 318 全量、59+13+8、38、本次 22 | 不同轮次，不是同一最终源码 |

## 15. 尚未闭合的线索

- Android 后台接收的真机端到端验收（锁屏/后台、接受后 0→100%、断网重生、停止服务、权限拒绝、重启恢复、耗电）。
- 测试机 VPN 下 TLS 信令重连失败的原因；关闭 VPN 后恢复，但缺陷未定位。
- WAN 真机矩阵剩余项与 P2P Major-1（显式取消）。
- 生产安全加固：`SERVER_ACCESS_TOKEN` 未启用、明文 3000 仍开放、relay 无按 IP 限流；控制面密钥托管不是零知识。
- IP 证书短期续期（160 h）之后的自动续期观察；安全组/TURN 端口最终确认。
- `ReduxProvider.onChanged` 依赖 observer 的同类路径是否还有遗漏（本轮只修了后台接收这一处）。

## 16. 旧文档出处（已在合并后删除）

| 已删除文档 | 内容并入 |
|---|---|
| 根目录 `PROGRESS.md` | 全文主线；当前结论见 CURRENT_STATUS |
| 根目录 `HANDOFF_NEXT_WINDOW_2026-12-29.md` | 第 7 节 |
| 根目录 `RMSEND_NEXT_EXECUTION_PLAN.md` | 第 6–8 节 |
| 根目录 `ANDROID_BACKGROUND_RECEIVE_PLAN.md` | 第 9–10 节与 CURRENT_STATUS §2.3/§5.1 |
| 根目录 `WAN_TRANSFER_FIX_PLAN.md`、`WAN_SPEED_FIX_PLAN.md` | 第 4–5 节 |
| `docs/RATE_VERIFICATION_2026-12-29.md` | 第 8 节 |
| `docs/history/HANDOFF_2026-12-29.md` | 第 1–5 节 |
| `docs/history/SERVER_*` 共 4 份 | 第 2–3、5 节 |
| `docs/temp/RMSEND_NEXT_DIRECTION_RESEARCH_TEMP.md`、`docs/temp/WAN_SPEED_ANALYSIS_TEMP.md` | 第 5–6、15 节 |

旧文档含真实地址与设备标识，已随审计删除。本文件只做归纳，不复制这些值。
