# Rmsend 当前状态

> 最后更新：**2026-12-30（Asia/Shanghai）**。本文是当下唯一入口；历史沿革与经验见 [HISTORY.md](HISTORY.md)，产品说明与自建教程见 [README.md](../README.md)。
>
> 仓库：`main` 分支，上一提交 `d8058db`（2026-12-28）；本轮收口已提交并推送到 `origin/main`（最新提交见 `git log -1`）。历史阶段当时未提交的状态记录在 [HISTORY.md](HISTORY.md)。
>
> 本文始终用 `<部署主机>`、`<example-domain>` 等占位符；不写真实服务器地址、域名、设备名、账号、口令、令牌或密钥值。

## 1. 一眼结论

| 领域 | 截至整理时点的状态 |
|---|---|
| 产品 | Rmsend 2.0.3+73，基于 LocalSend v1.19.2，Windows + Android；局域网 HTTP/mTLS、WAN 加密传输、聊天、剪贴板、控制面 |
| 局域网路径 | 保持不变；历史回归 500,000 B 保存哈希与源一致 |
| WAN 数据面 | 已用 Nginx TLS 3443 + Let's Encrypt IP 证书 + 加密 relay；默认 ≤32 MiB 走「服务器直传」；已知真机 9/30 MiB 成功 |
| 控制面 | M0–M4 源码完成并已部署；按 12-29 最后记录：手机已认领为 owner、PC 已批准、旧频道已迁移；服务端 38/38、单测 59/59、widget 13/13、真实 E2E 8/8 |
| Android 后台接收 | **P0 代码已落地**；`flutter analyze` 无问题；定向 3 组 22 项通过；最新 APK 已构建安装；新通知小图标经用户确认已变 |
| 端到端验收 | **未完成**：真机只看到「收到文件」通知与图标，随后用户点了**拒绝**；不能写成已接收成功 |
| 当前主要缺口 | 后台接收端到端真机验收、VPN 下 TLS 重连失败定位、P2P 取消 Major-1、服务端安全加固、WAN 剩余矩阵 |
| Git | 本轮收口已提交并推送 `origin/main`；14 份旧文档已合并删除，敏感数据审计已完成 |

## 2. 产品与架构

### 2.1 组件

| 层 | 位置 | 作用 |
|---|---|---|
| Flutter 客户端 | `app/` | UI、Refena 状态、持久化、平台通道；版本 2.0.3+73，Flutter 3.41.9 |
| Isolate / FRB | `packages/localsend_isolates/` | Dart isolate 网络层、flutter_rust_bridge 2.12 绑定；Rust fd writer |
| Rust 核心 | `packages/core/` | LAN HTTP v2 + mTLS、多播、WebRTC、信令、ChaCha20-Poly1305 |
| 自建服务端 | `server/` | Axum 信令 + 加密二进制 relay + 控制面（SQLite） |
| 基础设施 | 部署主机 | Nginx TLS 3443 → 本机 3000；coturn STUN/TURN 3478、49152–49352 |

WAN 的四条数据路由与阈值（全部是路由/分片常量，**不是限速**）：

| 路由 | 触发条件 | 关键参数 |
|---|---|---|
| 服务器直传 | `transport == ws`、直传上限 >0、总大小 ≤ 阈值（默认 **32 MiB**，可调，0 关闭） | HTTP POST/GET `/rmsend/v1/relay/<tid>_<idx>`；256 KiB 明文一块 ChaCha20-Poly1305；发送端 1 MiB（4 块）批量加密；服务端纯内存透传、单文件 50 MiB 上限 |
| WebRTC P2P / TURN | 超过阈值、直传关闭或不支持 | Rust `webrtc 0.14.0`；Dart 每次 256 KiB → Rust 切 60 KiB；高/低水位 2 MiB / 512 KiB；TURN 配置来自频道 |
| 加密信令托底 | 直传不可用或 P2P 失败后，且总大小 ≤ **2 MiB** | 24 KiB/片，≤512 KiB 为 fastPath；fastPath 每片 4 ms、普通 ws 12 ms、MQTT 35 ms；ACK 超时 clamp(12s + size/16, 15s, 45s) |
| 旧服务端降级 | relay 端点 404（`DirectRelayUnsupportedException`）才降级 | 进入 WebRTC；其他异常不降级 |

旧协议路径（`/v1/ws`、`/v1/relay/...`）保留用于旧客户端兼容；旧客户端不受控制面影响。**Cloudflare Tunnel 路线已退出数据面**（见 HISTORY 第 5 节）。

### 2.2 控制面（服务器级身份与频道同步）

- 服务端：`server/src/control/*` 使用 SQLite（WAL）；每台设备有 Ed25519 密钥，设备签名访问控制面；首台设备凭部署认领窗口成为 owner，后续设备走「申请 → 另一台 owner 批准」；owner 平级。
- 数据：设备 / 频道注册表、`revision` 单调事件流、`If-Match` CAS（冲突 409）、tombstone、频道密码 **AES-256-GCM 服务器托管信封**、邀请票据（DB 存 hash）、审计。**这是服务器托管密钥，不是零知识**。
- 客户端：`server_address.dart` 归一化；`app/lib/provider/control_plane/*` 负责探测、签名、注册、pending 轮询、owner push、快照/增量同步、频道 CRUD、批准/撤销、密码轮换、票据与旧频道迁移；设备私钥在 `flutter_secure_storage`。
- 服务端部署：`server/install.sh` 支持 `install / upgrade / rollback / status / show-config / reopen-claim / set-entry-url`；升级前备份数据库/二进制，失败自动回滚。公网能力端点是 `GET /.well-known/rmsend`。

### 2.3 Android 后台接收（本轮新增）

- 开启「允许后台接收文件」后，前台服务类型是 **`connectedDevice`**（不是 `dataSync`，避开 Android 15+ 的后台 6 h/24 h 配额）；常驻通知通道 `rmsend_background_receive` 为 LOW、静音、`onlyAlertOnce`；默认不自动开机启动。
- **网络逻辑只在主 isolate**：`signalingProvider` 保持 WAN 信令连接；`flutter_foreground_task` 的 TaskHandler 是空壳，只通过 `sendDataToMain` 把「打开 Rmsend」「关闭后台接收」命令发给主 isolate。没有第二个 WebSocket。
- `ForegroundService` 统一协调「传输进度通知」与「后台待命通知」：只有一个 Android 服务实例；传输结束若待命仍开着，就切回待命通知，不把服务停掉。
- 回前台（`AppLifecycleState.resumed`）与服务启动后，600 ms 防抖调用 `scheduleResumeConnectionCheck()`；仅在启用频道存在「connections 为空 / 非 connected」时重连。发控制帧时由 `sendViaCurrentSignalingConnection` 取**当前** connection，等待最多 10 s；旧连接失败不重试旧对象。
- 设置页 `BackgroundReceiveSettingsContent` 给出 7 种状态（disabled / checking / permissionRequired / starting / running / degraded / error）与权限清单：通知 → 忽略电池优化 → HyperOS 自启动 → 省电策略「无限制」→ 最近任务锁定。未授权时明确显示「已降级 / 需要通知权限」。

## 3. 最近完成的内容

### 3.1 Android 后台接收 P0（2026-12-29 21:40 — 2026-12-30 00:32）

**起点**：21:40 手机被 MIUI 冻结清掉 TCP socket；20 多秒后回前台时信令其实已经重连成功，但 `_IncomingRelaySession` 仍用 offer 时的旧 connection 发 `relay_accept`，在 0 B 处报 `AnyhowException(channel closed)`。

- **P0-1 stale connection**：新增 `sendViaCurrentSignalingConnection`（发时取当前连接；旧连接失败不重试；10 s 超时返回可读的「网络重连失败，请重试」）；`_IncomingRelaySession` 不再缓存 connection；`webrtc_receiver` 的 `acceptOffer` 同样改用 resolver；`RemoveSignalingConnectionAction` 增加 `expectedConnection` 代际保护；新增 `signalingNeedsReconnectAfterResume` 与 600 ms 防抖的 `scheduleResumeConnectionCheck`。
- **P0-2 前台服务**：`flutter_foreground_task: 10.0.0`（锁定，不升 11）；Manifest 改成 `connectedDevice`，增加 `FOREGROUND_SERVICE_CONNECTED_DEVICE`、`POST_NOTIFICATIONS`、`WAKE_LOCK`、`CHANGE_NETWORK_STATE`、`REQUEST_IGNORE_BATTERY_OPTIMIZATIONS` 等；`BackgroundReceiveService`（Dart）只读权限、调 settings 页面、启停服务；`ForegroundService` 共用服务并协调传输/待命；TaskHandler 无网络；通知按钮只发命令。
- **P0-3 生命周期与重连**：`main.dart` resumed → `backgroundReceiveProvider.onAppResumed()`；服务启动后触发信令重连检查；待命通知文字按已连接数更新（「已连接 n 个频道…」/「信令重连中…」）。
- **P0-4 设置页**：新增 `BackgroundReceiveSettingsContent`，接在设置页的「后台接收」分组；显示状态，权限/省电/自启动/任务锁逐项引导；边界文案明说：划掉任务、强行停止、重启后不保证收到。
- **最新修的通知小图标**：`MainActivity` 3 处 `setSmallIcon` 由全彩 `R.mipmap.ic_launcher` 改成 `R.mipmap.ic_launcher_quicktile_foreground`，并 `.setColor(0xFF00897B.toInt())`；`AndroidManifest` 新增 `meta-data org.rmsend.rmsend_app.background_receive_icon` 指向 `@mipmap/ic_launcher_quicktile_foreground`；`foreground_service.dart` 增加 `NotificationIcon(metaDataName: 'org.rmsend.rmsend_app.background_receive_icon', backgroundColor: Color(0xFF00897B))`，传给 `startService` / `updateService`。**已构建安装，用户确认图标变了**。
- **release 下通知文字不刷新**：排查发现 `ReduxProvider.onChanged` 只在装了 observer（仅 debug 安装）时触发；改为 `_ref.stream(signalingProvider).listen` 后，通知文字可随连接数刷新。其他依赖 `onChanged` 的路径尚未全面排查。

### 3.2 前序轮次（12-29 白天到晚上已落地）

- WAN：`content://` 读取层、错误分类与 `relay_cancel`、统一 `WanProgressPage` / 胶囊 / 主题化 SnackBar；WAN 提速（TLS 3443、IP 证书、1 MiB 批量加密、阈值 32 MiB）；9/30 MiB 手机→PC 真机传输哈希一致。
- 控制面：服务端控制面 + `server/install.sh` + 客户端服务器地址归一化/认领/批准/同步/旧频道迁移 UI；真实服务端 E2E；手机认领 → PC 批准 → 旧频道迁移完成（12-29 19:51–20:53）。
- R4 速率验证结论见 [HISTORY.md](HISTORY.md) 第 8 节；R5 一键打开下载文件夹已完成。
- 控制面收尾修复：`_send` header 自遍历异常、loopback 入口、pending 轮询 HttpClient、重复审批弹窗、已撤销设备显示、示例文案泄露真实地址、Windows Win+V 粘贴。

## 4. 已验证的测试与证据

### 4.1 最新 Android 后台接收轮（交接给出的结果）

- `flutter analyze`：**无问题**。
- 定向测试 **3 组 22 项通过**：`signaling_connection_test.dart` 6、`direct_relay_test.dart` 11、`file_fallback_test.dart` 5。
- 最新源码已构建并安装到 Android 17 / SDK 37 测试机；新通知小图标由用户确认已变。
- 排查中修复了 release 下通知文字不刷新（见 3.1）。
- **收口轮最终验证**：在最新源码上重跑 `flutter analyze`（0 issue）与全部 unit/widget 测试（**427/427** 通过，含上述定向测试）；不代表真机端到端验收完成。

### 4.2 前序轮次留下的绿色记录（不是最新源码统一全量回归）

| 范围 | 结果（当时） |
|---|---|
| Flutter 全量（12-29 12:08，WAN 提速后） | `flutter analyze` 0；**318/318** 通过 |
| WAN 新测试 | cross_file_reader 16、theme_snackbar 8、wan_transfer_provider 11、wan_progress_page 25，共 60 |
| 控制面 | `cargo test -p server` **38/38**；单测 59/59（22+17+13+7）；widget 13/13；真实 Rust server + Dart E2E **8/8** |
| Rust core | `crypto::channel::tests` 8/8；全 lib 曾有 1 个既有无关 Windows timestamp 失败 |
| 真机 WAN | 9 MiB / 30 MiB 手机→PC「服务器直传」，SHA-256 与源一致；30 MiB 计时 28.053 s（1.069 MiB/s）与 R4 复测 12.793 s（2.459 MB/s）均记录 |
| 真机控制面 | 手机首次认领 owner；PC pending → 手机批准 → active + 同步；两条旧频道迁移为 serverManaged |
| R4 | PC→ECS TLS 3443 的 32 MiB 黑盒上传 4.367/5.248 MiB/s、下载 3.719/3.856 MiB/s；手机 30 MiB 2.459 MB/s |
| SAF 历史回归 | 强制信令 500,003 B 与 700,000 B 保存 SHA-256 一致；局域网 500,000 B 哈希一致 |

### 4.3 真机事实与解释边界

- **Android 后台接收**：真机上看到文件请求通知与修正后的图标，随后用户点了**拒绝**。没有点「接受」，没有从 0→100%，也没有校验 SHA-256。**禁止写成「后台接收成功」或「端到端完成」**。
- 测试机开 **VPN** 时曾出现信令 TLS 链路重连失败；临时关闭 VPN 后连接恢复正常。原因未定位（VPN 拦截/证书链/路由等均未证实）。
- 之前手机→PC 的 30 MiB 传输是另一阶段的 WAN 接收验证，与 Android 后台接收端到端无关。
- 手机测试机型号、serial、频道名、目标设备名等不在本文件写出。

## 5. 仍待验证、风险与未完成

### 5.1 Android 后台接收的验收矩阵（方案 A1–A7）

| 项 | 状态 |
|---|---|
| 后台/锁屏 5 分钟，PC 发文件 → 收到「收到文件」通知 | 部分：只看到通知与图标，随后拒绝；未锁屏持续验证 |
| 从通知/页面接受 → 0 B 到 100% → SHA-256 一致 | **未完成** |
| 后台 30 分钟 / 2 小时后仍可收 | 未验证 |
| 传输前切 Wi-Fi / 开关飞行模式 → 重连后成功 | 未验证（仅 helper/代际有单测） |
| 重连中点击接受 → 等新连接重发 `relay_accept`，10 s 超时提示 | 仅单测；真机未触发 |
| 关闭「后台接收」→ 常驻通知消失、服务停止 | 未验证 |
| 拒绝通知权限 → 明确显示需要授权/降级 | 未验证 |
| 重启手机不自动启动；重开 App 后开关仍开则恢复 | 未验证 |
| 待命 + 正在传输共用服务切换 | 未验证 |
| 2 小时待机电量/耗电观察 | 未验证 |
| VPN 下 TLS 信令失败 | 未解决、未定位原因 |

### 5.2 WAN 仍没跑完的矩阵

- 任务书 `7.2 十项：`content://` 文件管理器真机选 3 张截图 → PC；50/300 MB 的 P2P/TURN；关闭直传/模拟 P2P 失败的快路径/托底/超限文案；传输中取消/后台/强杀；PC 最小化接受；收藏 autoAccept；旧服务端 404 降级；PC→手机反向；四主题 SnackBar 截图。
- Wi-Fi 对比、旧 APK/旧入口严格 A/B、PC→手机反向 30 MiB、>32 MiB 真机文件都没做。
- **P2P 取消 Major-1**：`RTCSendController.dispose()` / `RTCReceiveController.dispose()` 只释放 Dart 句柄，不中止 Rust 已 spawn 的任务，也不关闭 PeerConnection；需显式 cancel token、关闭 PC、对端取消控制帧与实收字节校验。目前直传与信令托底有取消，P2P 路径仍有该风险。
- Minor（历史审查遗留）：多会话胶囊只记单一 id、同 session 重复 push 未去重、直传确认页 `popIfPossible` 可能误退上层路由、终态 session 延迟清理。未修。
- `ReduxProvider.onChanged` 只在有 observer 时触发（仅 debug）；当前已修 `backgroundReceiveProvider` 这一处，其他用法未系统审计。

### 5.3 安全与部署风险

- `SERVER_ACCESS_TOKEN` **未启用**；明文 TCP 3000 仍对公网开放（为兼容旧客户端），控制面与 TLS 入口在 3443。
- relay 端点无按 IP 限流；`MAX_RELAY_SLOTS=64` 只限槽位，不限制已配对的活跃流；`MemoryMax=256M` 只是最后保护。
- 控制面服务器托管频道密码（AES-256-GCM 信封），**不是零知识**；设备私钥在客户端安全存储。
- 认领窗口先到先得：开放期间有被扫描抢注风险；`claim.code` 只在服务器 600 权限文件里，文档不得抄录。
- IP 证书有效期约 160 小时，acme.sh 每日 4 次续期；下一次续期结果与 2027-01-04 前的 reload 需复查（本轮未联网检查）。
- 2026-12-30 敏感数据审计：已删除 14 份含真实部署地址、设备标识与日志的旧文档，并把测试夹具里的真实 IP、域名、设备别名改为 RFC 5737 示例；全仓未检出真实 API key、口令或私钥。`.gitignore` 仍排除 `app/android/key.properties`、`*.jks` 与 `local.properties`，不要 force-add 或整包分享工作区。

### 5.4 工作区与流程风险

- 所有改动都在 dirty tree，跨多轮、`git diff --stat` 显示数十个 tracked 文件改动 + 多个未跟踪文件；提交边界需 review/diff。
- 收口轮重跑了 `flutter analyze` 与 unit/widget 全量（**427/427**）；控制面 E2E 8/8、server 38/38 与 cargo 测试没有在收口轮重跑，不能当成最新源码的复验结果。
- 收口轮重新跑了 analyze 与 unit/widget 全量测试；没有重新 build，也没有在最终源码上重跑 live E2E 或 Rust 测试。
- 旧规划文档已合并到 [HISTORY.md](HISTORY.md) 并删除，不再保留重复状态或真实地址。
- 收口已完成：清理工作区、敏感数据审计、更新中英文 README、提交并推送。下面列的问题都是后续技术待办。

## 6. 推荐下一步（按优先级）

1. **先把 Android 后台接收真机验收做完**（关掉 VPN，避免重复干扰）：开后台接收 → 回桌面 → 锁屏 5 分钟 → PC 发文件 → 确认通知与图标 → 点击接受 → 0→100% 完成并校验两端 SHA-256。随后补 30 分钟、切网/飞行模式、10 s 重连、关闭开关、拒绝通知、重启恢复、2 小时耗电，逐项记结果；未过前不要把 P0 标为验收通过。
2. **定位 VPN 下 TLS 重连失败**：抓手机 logcat 与 `Signaling` 日志、核对 VPN 的 DNS/路由/TLS 中间证书；区分是系统 VPN 配置问题还是客户端 rustls/证书链路缺陷。定位前只能记录「临时关 VPN 恢复」。
3. **P2P 取消 Major-1**：按历史调研方案实现显式 cancel token + 关闭 PeerConnection + 控制帧 + 实收字节校验，补应有的 Rust/Dart 测试；顺手清理 Minor。
4. **安全加固**：在两端都升级并连 3443 后启用 `SERVER_ACCESS_TOKEN`、关闭公网 3000、给 relay 加按 IP/总字节限流；确认 TURN 端口范围与证书续期；对服务器、配置备份、日志与截图继续做同等审计（仓库本轮已完成）。
5. **补 WAN 回归矩阵**（反向、Wi-Fi、>32 MiB P2P/TURN、取消等）；在最终源码上重跑 `flutter analyze`、全量 `flutter test`、`cargo test -p server`，再做 release 构建/安装。
6. **下一轮开工前**：保持 `CURRENT_STATUS.md` 为唯一当前入口，改完同步更新它和 README；不提交本地 secrets 或构建产物。

## 7. 关键文件

| 领域 | 文件 | 说明 |
|---|---|---|
| 文档 | [CURRENT_STATUS.md](CURRENT_STATUS.md) · [HISTORY.md](HISTORY.md) · [README.md](../README.md) | 当前入口；历史；产品/部署说明 |
| 后台接收 | [background_receive_provider.dart](../app/lib/provider/network/background_receive_provider.dart) | 状态机、权限、启停、通知文本、stream listen |
| 后台接收 | [background_receive_service.dart](../app/lib/util/native/background_receive_service.dart) · [background_receive_settings_content.dart](../app/lib/widget/background_receive_settings_content.dart) | 平台适配、权限入口、设置 UI |
| 前台服务 | [foreground_service.dart](../packages/localsend_isolates/lib/util/foreground_service.dart) | 共用服务、待命/传输协调、NotificationIcon |
| Android | [AndroidManifest.xml](../app/android/app/src/main/AndroidManifest.xml) · [MainActivity.kt](../app/android/app/src/main/kotlin/org/localsend/localsend_app/MainActivity.kt) | 权限/类型/meta-data；通知小图标等 |
| 启动接线 | [main.dart](../app/lib/main.dart) · [init.dart](../app/lib/config/init.dart) · [settings_tab.dart](../app/lib/pages/tabs/settings_tab.dart) | 生命周期、初始化、设置入口 |
| 信令连接 | [signaling_provider.dart](../app/lib/provider/network/webrtc/signaling_provider.dart) | `sendViaCurrentSignalingConnection`、代际清理、重连 |
| 直传 | [direct_relay_service.dart](../app/lib/provider/network/webrtc/direct_relay_service.dart) | `_IncomingRelaySession`、`relay_cancel`、读层 |
| WebRTC | [webrtc_receiver.dart](../app/lib/provider/network/webrtc/webrtc_receiver.dart) · [webrtc_sender.dart](../app/lib/provider/network/webrtc/webrtc_sender.dart) · [file_fallback_service.dart](../app/lib/provider/network/webrtc/file_fallback_service.dart) | 收/发、降级、托底 |
| WAN 通用 | [cross_file_reader.dart](../app/lib/util/native/cross_file_reader.dart) · [incoming_file_saver.dart](../app/lib/util/native/incoming_file_saver.dart) · [wan_progress_page.dart](../app/lib/pages/wan_progress_page.dart) | `content://` 读取、SAF 保存、统一进度 UI |
| 控制面 | [control_plane_client.dart](../app/lib/provider/control_plane/control_plane_client.dart) · [control_plane_service.dart](../app/lib/provider/control_plane/control_plane_service.dart) · [channel_sync_merge.dart](../app/lib/provider/control_plane/channel_sync_merge.dart) · [server_address.dart](../app/lib/model/persistence/server_address.dart) | 客户端控制面 |
| 服务端 | [server/src/control/](../server/src/control/) · [main.rs](../server/src/main.rs) · [ws_controller.rs](../server/src/controller/ws_controller.rs) · [relay_controller.rs](../server/src/controller/relay_controller.rs) | 控制面、路由、信令、relay |
| 部署 | [server/install.sh](../server/install.sh) · [server/README.md](../server/README.md) | 一键安装/升级/回滚与说明 |
| 测试 | [signaling_connection_test.dart](../app/test/unit/provider/signaling_connection_test.dart) · [direct_relay_test.dart](../app/test/unit/provider/direct_relay_test.dart) · [file_fallback_test.dart](../app/test/unit/provider/file_fallback_test.dart) · [control_plane_live_test.dart](../app/test/e2e/control_plane_live_test.dart) | 最新 22 项 / 历史 E2E |
| 历史方案 | [HISTORY.md](HISTORY.md) | Android 后台接收、WAN 与 R4 的方案、验收口径与实验记录已并入 |

## 8. 常用命令

> 以下命令在仓库根目录或标注的 workdir 执行；`fvm` 可用时用 `fvm flutter` / `fvm dart` 等价替换 `flutter` / `dart`。真实路径请用 `<部署主机>` 等占位符替换。

```bash
# Flutter（workdir: app）
flutter analyze
flutter test

# 最新一轮定向 3 组 22 项
flutter test test/unit/provider/signaling_connection_test.dart test/unit/provider/direct_relay_test.dart test/unit/provider/file_fallback_test.dart

# 构建（workdir: app）
flutter build apk --release
flutter build windows --release

# Rust 服务端 / core（workdir: 仓库根 / packages/core）
cargo test -p server
cargo test -p localsend --features full

# 真机安装与日志（用 <serial> 占位，不在文档里写真实设备序列号）
adb -s <serial> install -r app/build/app/outputs/flutter-apk/app-release.apk
adb -s <serial> logcat -d -v time | Select-String -Pattern 'BackgroundReceive|ForegroundService|Signaling|DirectRelay'
```

```bash
# 服务端只读探针（替换 <部署主机> 为真实入口）
curl -fsS https://<部署主机>:3443/health
curl -fsS https://<部署主机>:3443/.well-known/rmsend

# 部署脚本（在服务器上执行；<部署主机> 只是占位）
RMSEND_PUBLIC_IP=<部署主机> sh install.sh install
sh install.sh status
sh install.sh show-config
```

`用户提示`：本次收口已获用户明确授权并完成 commit/push；后续无用户要求不要再次 push。旧 `SERVER_*` 部署指南已删除，当前部署以 [server/README.md](../server/README.md) 为准。

## 9. 事实边界与待确认

- 本文的「已部署/已认领/已迁移」来自 2026-12-29 的最后记录；本轮没有登录服务器重新核对，线上实际状态与证书续期需再确认。
- 收口轮在最新源码上重跑 `flutter analyze`（0 issue）与 unit/widget 全量 **427/427**；本轮没有重新构建产物，也没有重跑 live E2E/Rust 测试。
- Android 后台接收完整端到端、VPN 下 TLS 失败原因、后台长时耗电与重启行为都**待确认**，不能用现有单测替代。
- 控制面 38/38、59/13/8 与全量 318/318 属于前序源码；最新源码尚未全量回归。
- 14 份含真实地址/设备标识的旧文档已合并删除；敏感数据审计已完成（无真实 API key/口令/私钥命中），脱敏后的改动已提交并推送。
