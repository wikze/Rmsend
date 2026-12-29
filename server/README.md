# Rmsend Signaling, Relay & Control Plane Server

Rmsend 自建服务端：Rust（Axum + WebSocket）信令与端到端加密短文本/文件直传中转服务，并内置设备认领、所有者批准与频道配置同步控制面。

## 推荐部署方式：`server/install.sh`（一键脚本，Linux + systemd）

当前生产基线与默认推荐方式一致：**Nginx 终结 TLS（TCP `3443`）+ Let's Encrypt `shortlived` 证书（IP 证书或域名证书）+ 反向代理到本机 `rmsend-server`**，配合 systemd 托管。

### 1. 准备二进制与脚本

`install.sh` 不在目标服务器上编译 Rust；它接收一个编译好的 Linux 二进制（文件名 `rmsend-server`）：

- 二进制来源（三选一）：
  1. 从 Release 或可信构建产物下载/上传到服务器目录（如 `/root/rmsend-deploy/rmsend-server`），注意架构需与服务器一致（`x86_64` 或 `aarch64`）。
  2. 交叉编译后上传：`cargo build --release -p server --target x86_64-unknown-linux-gnu`，将 `target/x86_64-unknown-linux-gnu/release/server` 重命名为 `rmsend-server`（arm64 同理用 `aarch64-unknown-linux-gnu`）。
  3. 若 Release 已提供 Linux 预编译产物，可直接 `curl`/`scp` 下载，建议同时记录 SHA-256 传给 `RMSEND_SHA256`。
- 把仓库的 `server/install.sh` 放到同一目录（`chmod +x install.sh rmsend-server`）。

### 2. 一条命令安装

```bash
# 公网 IP 证书（Let's Encrypt shortlived IP SAN 证书，默认对外 TCP 3443）
RMSEND_PUBLIC_IP=1.2.3.4 sh install.sh install

# 或者使用域名证书
RMSEND_DOMAIN=rmsend.example.com sh install.sh install

# 显式指定入口与后端端口 / 二进制哈希（可选）
RMSEND_PUBLIC_URL=https://1.2.3.4:3443 RMSEND_SHA256=<64位hex> sh install.sh install
```

前置条件：
- root（脚本会校验 `id -u`，非 root 直接报错退出非 0）、systemd（`/run/systemd/system` 存在）、架构 `x86_64` 或 `aarch64`。
- 云安全组 / 防火墙放行入方向 **TCP `3443`**（对外 TLS 入口）与 **TCP `80`**（ACME HTTP-01 签发与续期验证）。
- 已有 Nginx（未安装时脚本在 Debian/Ubuntu `apt-get` 环境下会自动安装 `nginx`、`curl`、`openssl`）。脚本只写 `${RMSEND_NGINX_CONF_DIR:-/etc/nginx/conf.d}/rmsend-tls.conf`（以及 ACME 验证用的 `rmsend-acme.conf`），**绝不覆盖**其他已有 `.conf` 文件或非本脚本管理的同名文件。

### 3. 终端输出与手机接入

安装/升级成功时，脚本最后一共只打印 4 行（日志输出到 stderr，不混入结果）：

1. 服务器地址（如 `https://1.2.3.4:3443`）
2. 状态：`待认领` 或 `已认领`
3. 一条一次性导入链接：`rmsend://server?d=<base64url无padding>`（`claim=open` 时内含 `name`、`serverUrl`、`serverToken`（空）、`claimCode`；已认领时不含 `claimCode`）
4. 下一步一句话：「在手机 Rmsend 的添加服务器框里粘贴此链接，或只填服务器地址后完成认领。」

**终端不会打印**：`RMSEND_MASTER_KEY` 明文、频道密码、设备私钥或长期 token。6 位认领码写在 `/var/lib/rmsend/claim.code`（0600），systemd 日志只记录 `unclaimed`，不打印认领码。

手机 App 端只需在「添加服务器」单框里粘贴上面的地址或 `rmsend://server?d=...` 链接即可。

## `install.sh` 子命令与选项

| 子命令 | 作用 |
|---|---|
| `install` | 全新安装：预检 → 选端口 → 装二进制并验 SHA-256 → 写 `.env`/systemd → 本机 `/health` 与 `/.well-known/rmsend` 自检 → 签/复用证书并写 Nginx → 公网自检 → 输出导入串。**检测到已安装（`.env` 存在）时自动走 `upgrade` 保护流程**（先备份再替换），不更换 `server_id`、`RMSEND_MASTER_KEY` 或数据库。 |
| `upgrade` | 先备份旧二进制、`.env`、systemd unit 与数据库（优先调用 `rmsend-server backup` 做 `VACUUM INTO` 快照，并复制 `control.db*`）到 `/opt/rmsend-backups/<timestamp>/`，替换二进制并重启；自检 `/health` 与 `/.well-known/rmsend`，失败**自动恢复备份并重启**。成功后维护指针文件 `/opt/rmsend-backups/LATEST`。 |
| `rollback` | 读取 `/opt/rmsend-backups/LATEST`，恢复二进制、`.env` 与 unit 并重启自检；找不到指针或自检失败以非 0 退出。 |
| `status` | 输出 `systemctl is-active`、本机 `/health` 结果、认领状态、`serverId`、入口与后端/TLS 端口；不含秘密（服务异常时退出码非 0）。 |
| `show-config` | 只输出非秘密运行参数摘要（`serverUrl`、`serverId`、后端端口、TLS 端口、TLS 模式、`masterKeyFingerprint`（SHA-256 前 8 位，非明文））。 |
| `reopen-claim` | 调用二进制 `reclaim` 子命令，重置为 `unclaimed` 并开启认领窗口，打印新 6 位认领码与导入串。**警告：此操作会把全部现存 active 设备置为 `revoked`（撤销所有现有所有者设备）**，仅用于所有设备私钥丢失后的救援。 |
| `set-entry-url <url>` | 先用 `curl` 探测 `<url>/.well-known/rmsend` 可达且返回的 `serverId` 与本机一致（防止误写到别的服务器），通过后调用 `rmsend-server set-entry-url <url>` 并更新 `.env` 中的 `RMSEND_PUBLIC_URL`。 |

### 环境变量表（命令行前缀传入即可，全部可选）

| 变量 | 默认值 | 说明 |
|---|---|---|
| `RMSEND_PUBLIC_IP` | — | 公网 IPv4，用于 Let's Encrypt IP 证书与生成 `https://<IP>:<TLS_PORT>` 入口 |
| `RMSEND_DOMAIN` | — | 域名，优先于 `RMSEND_PUBLIC_IP`（需已解析到本机） |
| `RMSEND_PUBLIC_URL` | 由 IP/域名与 TLS 端口推导 | 显式对外入口（须为 `https://...`；非 443 且未显式给 `RMSEND_TLS_PORT` 时需写端口） |
| `RMSEND_PORT` | 自动从 `3000` 起找空闲 | 指定后端监听端口；若指定端口已被占用则报错退出非 0（不杀其他进程） |
| `RMSEND_TLS_PORT` | `3443` | Nginx TLS `listen` 端口（支持 `443`） |
| `RMSEND_BINARY` | 脚本同目录或当前目录 `./rmsend-server` | 本地二进制路径或 `http(s)://` 下载 URL |
| `RMSEND_SHA256` | — | 预期 SHA-256（64 位 hex），提供则强校验；本地二进制同目录存在 `<file>.sha256` 时也会自动校验 |
| `RMSEND_INSTALL_DIR` | `/opt/rmsend` | 安装目录（二进制 `.env` `config.toml`） |
| `RMSEND_DATA_DIR` | `/var/lib/rmsend` | 数据目录（`control.db`、WAL、`master_key`、`backups/`） |
| `RMSEND_SERVICE_NAME` | `rmsend-server` | systemd 服务名 |
| `RMSEND_NGINX_CONF_DIR` | `/etc/nginx/conf.d` | Nginx 配置目录 |
| `RMSEND_ACME_SH` | 自动查找 `/root/.acme.sh/acme.sh` 或 `PATH` | 指定已有 `acme.sh` 路径；未找到时脚本会尝试从 `https://get.acme.sh` 安装 |
| `RMSEND_ACME_WEBROOT` | `/var/www/letsencrypt` | ACME HTTP-01 webroot 目录 |
| `RMSEND_SKIP_TLS` | `0` | 高级/调试开关：设为 `1` 时只做本机 HTTP 部署与自检，**明确打印警告**且不假装公网 TLS 已配好 |
| `RMSEND_SKIP_HTTP01_PROBE` | `0` | 特殊 NAT 回环网络下跳过 HTTP-01 自检探针（默认会自检公网 `http://<host>/.well-known/acme-challenge/...`） |

### TLS 与 Nginx 细节（生产基线见 [docs/HISTORY.md](../docs/HISTORY.md) 第 5 节）

- **证书复用优先**：若 `/etc/rmsend/tls/ip.crt`+`ip.key`（或域名 `domain.crt`+`domain.key`）已存在且未过期、SAN/`checkip`/`checkhost` 匹配目标主机、且公钥与私钥匹配，则直接复用，不重复签发。
- **新签发**：使用 acme.sh（找不到时自动安装）通过 HTTP-01 webroot（`/var/www/letsencrypt`）申请 Let's Encrypt `shortlived` 证书：
  ```bash
  acme.sh --issue --server letsencrypt -d <IP或域名> -w /var/www/letsencrypt --certificate-profile shortlived --days 3 --force
  acme.sh --install-cert -d <IP或域名> --ecc \
    --fullchain-file /etc/rmsend/tls/ip.crt --key-file /etc/rmsend/tls/ip.key \
    --reloadcmd "nginx -t && systemctl reload nginx"
  ```
  目录权限 `700`、私钥 `600`、证书 `644`，续期由 acme.sh 注册的 cron 与 `--reloadcmd` 自动完成。域名证书对应 `domain.crt`/`domain.key`。
  注意：`shortlived` 证书有效期约 6.5 天（160 小时），务必保持 cron 启用；若到期续期失败客户端会报「证书已过期」。
- **失败不伪装成功**：若缺少 `RMSEND_PUBLIC_IP`/`RMSEND_DOMAIN`/`RMSEND_PUBLIC_URL`、域名未解析、TCP 80 不可达、acme.sh 签发失败、证书校验失败、`nginx -t` 失败或公网 `https://.../.well-known/rmsend` 自检失败，脚本都会**明确报错并以非 0 退出**。此时本机 `rmsend-server` 可能已在运行，修正原因后重跑 `install` 即可（幂等，不换密钥/数据）。
- **Nginx 配置保护**：`${RMSEND_NGINX_CONF_DIR}/rmsend-tls.conf` 若存在且**没有** `# Managed by rmsend install.sh` 头：
  - 若它已经监听目标 `RMSEND_TLS_PORT ssl` 且反代到当前 `127.0.0.1:<后端端口>`，脚本判定为可复用的外部配置，**保持不动**并继续公网自检。
  - 否则**报错退出且不覆盖**（不会清掉生产 3443 配置，也不会去抢占 443/8443 等其它端口）。
- **反代参数**：TCP `listen <port> ssl`、HTTP/1.1、`ssl_protocols TLSv1.2 TLSv1.3`、`proxy_pass http://127.0.0.1:<BACKEND_PORT>`、`client_max_body_size 0`、`proxy_request_buffering off`、`proxy_buffering off`、`proxy_read_timeout/proxy_send_timeout/send_timeout 300s`、WebSocket `Upgrade`/`Connection` map、透传 `Host`/`X-Real-IP`/`X-Forwarded-For`/`X-Forwarded-Proto`（配合后端 `TRUSTED_PROXIES=127.0.0.1,::1`）。不启用 HTTP/2（客户端 `HttpClient` 走 HTTP/1.1）。

## 运行配置与环境变量

运行时配置写在 `/opt/rmsend/.env`（权限 **600**），由 systemd `EnvironmentFile=/opt/rmsend/.env` 加载；`/opt/rmsend/config.toml` 只是一份说明性部署记录文件，**二进制不读取 `config.toml`**。

systemd unit（见 `server/deploy/rmsend-server.service.example`）关键项：
`After=network.target`、`Type=simple`、`EnvironmentFile=/opt/rmsend/.env`、`ExecStart=/opt/rmsend/rmsend-server`、`Restart=always`、`RestartSec=2`、`MemoryMax=256M`、`StateDirectory=rmsend`（对应 `/var/lib/rmsend`，`StateDirectoryMode=0700`）、`NoNewPrivileges=true`、`PrivateTmp=true`。所有 CLI 子命令直接读写同一个 SQLite（WAL 模式，与运行中的服务并发安全）。

| 环境变量 | 默认值 | 说明 |
|---|---|---|
| `SERVER_IP` | `0.0.0.0`（install 脚本写入） | 后端绑定地址（有 Nginx 反代时可保持默认或改为 `127.0.0.1`） |
| `SERVER_PORT` | `3000`（冲突时脚本自动选 3000–3100 空闲端口） | 后端监听端口 |
| `RMSEND_DATA_DIR` | `/var/lib/rmsend` | SQLite 数据库、`claim.code`、`master_key` 与 `backups/` 所在目录（0700） |
| `RMSEND_MASTER_KEY` | 首次自动生成 64 位 hex（或回退读 `$RMSEND_DATA_DIR/master_key`，0600） | AES-256-GCM 主密钥，保护服务端托管的频道密码密文 |
| `RMSEND_CONTROL_PLANE_ENABLED` | `true` | 设为 `false` 时 `/.well-known/rmsend` 与 `/rmsend/v1/*` 全部 404，旧信令与 relay 不受影响 |
| `RMSEND_PROBE_PORTS` | `3443,443`（按脚本 TLS 端口生成） | 能力文档中返回给客户端的探测候选端口（逗号分隔） |
| `MAX_RELAY_FILE_BYTES` | `52428800` | 单文件 relay 最大字节数（50 MiB） |
| `TRUSTED_PROXIES` | `127.0.0.1,::1`（install 脚本写入） | 允许提供 `X-Forwarded-For` 的反向代理地址/CIDR |

其余信令限流与离线消息参数（`TRUSTED_PROXIES` 之外）继续支持：

| Variable                           | Default     | Description |
|------------------------------------|-------------|-------------|
| `MAX_CONNECTIONS_PER_IP`           | `10`        | Max concurrent connections in a legacy IP room. |
| `MAX_PEERS_PER_CHANNEL`            | `20`        | Max concurrent peers in a named channel. |
| `MAX_CHANNELS`                     | `1000`      | Max active named channels held in memory. |
| `MAX_REQUESTS_PER_IP_PER_HOUR`     | `1000`      | WebSocket connection upgrades per IP group per hour. |
| `MAX_MESSAGES_PER_IP_PER_HOUR`     | `10000`     | WebSocket messages (chat / clipboard / signaling) per IP group per hour. |
| `MAX_TEXT_PAYLOAD_BYTES`           | `65536`     | Max byte length of a relayed `RELAY_TEXT` payload (`413` if exceeded). |
| `MAX_OFFLINE_MESSAGES_PER_CHANNEL` | `30`        | Max in-memory offline encrypted messages kept per channel. |
| `OFFLINE_MESSAGE_TTL_SECS`         | `86400`     | Expiry duration for queued offline messages (seconds). |
| `CHANNEL_IDLE_TTL_SECS`            | `86400`     | Idle retention for empty channels. |
| `REQUIRE_CHANNEL_PASSWORD`         | `false`     | Require non-empty channel auth token for named channels. |
| `SERVER_ACCESS_TOKEN`              | *(empty)*   | Optional legacy server-wide access key. 控制面模式下一般由设备签名取代。 |

## HTTP 端点

| Path | Method | Auth | Description |
|---|---|---|---|
| `/health`（及 `/rmsend/health`） | `GET` | 无 | 返回 `200 OK`（正文 `ok`） |
| `/.well-known/rmsend` | `GET` | 无 | 公开能力文档：`{"name":"Rmsend","serverId":"...","apiVersion":1,"wsUrl":"...","entryUrl":...,"relayMaxBytes":...,"claim":"open"\|"closed","capabilities":{...}}`（含 `probePorts`、`probePath`） |
| `/rmsend/v1/device/register` | `POST` | 首次认领无需签名 | JSON `{"name","platform","publicKey","claimCode"?}`；首次窗口开启时成为 owner，已认领时创建 `pending` 申请 |
| `/rmsend/v1/device/request/{id}` | `GET` | 申请人签名 | 轮询申请状态（`pending`/`approved`/`rejected`/`expired`） |
| `/rmsend/v1/device/pending` | `GET` | active owner 签名 | 待批准申请列表 |
| `/rmsend/v1/device/approve` / `reject` | `POST` | active owner 签名 | 核对验证码与目标公钥后批准/拒绝新设备 |
| `/rmsend/v1/device/list` / `revoke` | `GET`/`POST` | active owner 签名 | 设备列表 / 撤销设备（不允许撤销最后一台 active owner，返回 409） |
| `/rmsend/v1/sync?since=<revision>` | `GET` | active owner 签名 | 全量/增量频道配置、地址与能力；`since` 超前返回 409 要求全量重拉 |
| `/rmsend/v1/channels` 及 `/{channel_id}`（含 `/invite`） | `POST`/`PATCH`/`DELETE` | active owner 签名 | 创建、改名/轮换密码（`If-Match: <revision>` CAS）、软删除（tombstone）、访客邀请与撤销 |
| `/rmsend/v1/control/ws` | `GET` | owner 签名握手 | 长连接接收 `config.changed`、`device.request`、`device.revoked` 等唤醒通知 |
| `/v1/ws`（及 `/rmsend/v1/ws`） | `GET` | 见下节 | WebSocket 信令与加密聊天 relay |
| `/v1/relay/{transfer_id}`（及 `/rmsend/v1/relay/{transfer_id}`） | `POST`/`GET` | `X-Relay-Token` | 纯内存流式加密二进制直传（不落盘） |

### `/.well-known/rmsend` 隐私保证

该端点**不需要认证**，用于客户端探测与入口归一化；响应只包含 `serverId`、`apiVersion`、信令/入口地址、relay 上限、粗粒度认领状态（`open`/`closed`）与能力开关。**绝不返回**频道列表、频道密码或密文、密钥、`owner` 身份、设备列表或认领码。响应带 `Cache-Control: no-store`。

`RMSEND_CONTROL_PLANE_ENABLED=false` 时 `/.well-known/rmsend` 与所有 `/rmsend/v1/*`（控制面）路径全部返回 **404**，只有原有 WS 与 relay 路由继续工作。

### `/v1/ws` Authentication & Query Parameters（旧版/兼容信令协议保持不变）

| Param / Header | Required | Description |
|----------------|----------|-------------|
| `d` (query) | Yes | Base64url-encoded JSON `ClientInfoWithoutId` (`alias`, `version`, `deviceModel`, `deviceType`, `token`). |
| `c` (query) | No | Channel ID matching `[A-Za-z0-9_-]{1,64}`. When omitted, falls back to legacy IP-grouped discovery rooms. |
| `X-Channel-Auth` (header) / `a` (query) | No | Derived channel auth token (PBKDF2 + HKDF); hashed with SHA-256 on the server and compared in constant time. The E2E encryption key never leaves clients for legacy rooms. |
| `Authorization: Bearer <token>` (header) / `k` (query) | No | Server access token (required only when `SERVER_ACCESS_TOKEN` is set). |

## 设备认领、所有者批准与信任模型

### 首次认领与风险说明

- 全新部署后 `claim_state.status=unclaimed` 且 `opened_at` 非空，`/.well-known/rmsend` 报告 `claim:"open"`，`/var/lib/rmsend/claim.code`（0600）存有 6 位码。
- `POST /rmsend/v1/device/register`：
  - 带正确 `claimCode` → 直接登记为 `owner/active` 并关闭认领窗口，同时删除磁盘 `claim.code`。
  - **不带 `claimCode` 但窗口仍开启 → 服务端同样允许其直接成为 owner**（为了手机「只填地址一键认领」体验）。
  - **风险（任务书 §9）**：认领窗口开启期间，任何能访问该公网入口的人都可能抢先调用 `register` 成为 owner。**因此安装完成后请立即在手机上认领**；若怀疑被抢注或所有 owner 私钥已丢失，立刻在服务器本机执行 `sh install.sh reopen-claim`（或 `rmsend-server reclaim`）撤销现有全部 active 设备并重新生成一次性认领码，然后尽快用新导入串认领。当前二进制没有单独的 `close-claim-window` CLI 子命令，脚本也不会调用不存在的子命令。

### 新设备批准（方式一）

服务器已认领后，第二台设备（如新电脑）在单框填入同一服务器地址：
1. 客户端生成自己的 Ed25519 密钥对（私钥只存本机 Keystore/DPAPI，永不上传），调用 `register` 得到 `requestId` 与 6 位验证码，界面显示「等待手机批准（验证码 xxx）」并开始轮询（10 分钟未批准自动过期）。
2. 服务器向在线 owner 的 `/rmsend/v1/control/ws` 推送 `device.request`；手机不在线时，下次打开 App 拉 `/device/pending` 仍会看到。
3. 手机核对名称与验证码后点「设为所有者设备」（用本机设备私钥对批准规范串签名并调 `approve`），或点「拒绝」。
4. 批准后新设备获得 `owner/active` 身份，通过 `/rmsend/v1/sync` 拉取全部服务器频道与入口配置，权限与手机对等；离线期间错过的变更在下次连接任意服务器入口时按 `revision` 增量补齐。

控制面请求认证头：`X-Rmsend-Device`（device id）、`X-Rmsend-Timestamp`（unix 秒，±300s 有效）与 `X-Rmsend-Signature`（Ed25519 签名 base64url），写操作带 nonce 防重放，`revoked` 设备一律 403。

### 频道配置同步

- 五档同步范围：
  - **实例级**（`serverId`、`entryUrl`、协议/能力）：服务器权威下发。
  - **频道共享**（名称、`channelId`、密码密文、成员/邀请、tombstone）：服务器权威，`revision` 单调递增；写冲突用 `If-Match` CAS 返回 409 由客户端提示/重取，不静默覆盖。
  - **本机凭证**（`deviceId`、设备私钥）：仅存本机，不上传。
  - **本机偏好**（直传阈值、下载目录、通知、草稿、聊天记录、`enabled` 等）：不同步，各设备独立。
- 改名不触发 WS 重连；「删除服务器频道」仅 owner 可见、需二次确认并写 tombstone（其他 owner 设备同步移除，本地聊天记录保留），与「从本机移除」严格区分。
- 密码轮换后服务器将旧房间连接给短暂宽限或断开；在线设备收到 `config.changed` 后拉新密码重连。
- **入口地址变更**：只能在服务器本机用 `install.sh set-entry-url <https://...>` 或 `rmsend-server set-entry-url` 修改（脚本会先验证新地址可达且 `serverId` 与本机一致）。写入后 `active_entry_url` 更新、`revision+1` 并推送在线 owner。**离线设备收不到已经失效的旧入口地址的变更**：迁移入口前请保留旧入口可达（至少跳转或继续反代到新后端），直到所有设备上线同步过。

### 信任模型（重要）

- **服务器托管密钥，不是零知识（non-zero-knowledge）**：服务端开启控制面后，频道密码以 AES-256-GCM 密文（`password_ct`）存放在 `/var/lib/rmsend/control.db`，加密密钥来自 `/opt/rmsend/.env` 的 `RMSEND_MASTER_KEY`（权限 600；若 `.env` 未写则读/写 `$RMSEND_DATA_DIR/master_key`，0600）。
- 持有服务器 root 权限或同时拿到 `control.db` 与 `RMSEND_MASTER_KEY` 的人可以解密这些频道密码。`/.well-known/rmsend` 不泄露这些秘密，服务端日志也不打印 master key、频道密码或完整票据。
- 这与「免服务器/公共 MQTT 模式」或「纯客户端密码派生（服务端不存可解密密码）」的信任假设不同：请妥善保管 root SSH 与 `/opt/rmsend/.env` 备份（`/opt/rmsend-backups/` 内含 `.env` 与数据库快照，已设 0700/0600）。
- 设备私钥只存于各客户端安全存储（Android Keystore / Windows DPAPI）；删除 App 或清空数据后该设备私钥不可恢复，可由另一台仍存活的 owner 批准新设备；全部丢失时走 `reopen-claim` 救援流程。

## 本机 CLI 子命令（`rmsend-server`）

所有子命令直接操作 SQLite 数据目录（默认 `$RMSEND_DATA_DIR` 或 `/var/lib/rmsend`，也可作为位置参数 `[data-dir]` 显式传入），与运行中的服务并发安全。手动运行前必须先加载环境变量（确保 `RMSEND_MASTER_KEY` 与 `RMSEND_DATA_DIR` 和 systemd 一致）：

```bash
set -a; . /opt/rmsend/.env; set +a

# 重新打开认领窗口并生成新 6 位认领码（stdout 打印 claimCode=NNNNNN）；
# 注意：会同时把所有现存 active 设备置为 revoked！
/opt/rmsend/rmsend-server reclaim /var/lib/rmsend      # 别名 reopen-claim

# 以 TSV 列出设备：id  name  platform  role  status（不含密钥）
/opt/rmsend/rmsend-server list-devices /var/lib/rmsend

# 校验 https 后写入 active_entry_url 与 address_candidates 并 revision+1，触发在线 owner 同步
/opt/rmsend/rmsend-server set-entry-url https://rmsend.example.com:3443 /var/lib/rmsend

# 用 SQLite VACUUM INTO 生成带时间戳的数据库快照到 /var/lib/rmsend/backups/，并保留最近 7 份
/opt/rmsend/rmsend-server backup /var/lib/rmsend
```

另外每次服务启动时若已有 `control.db`，也会自动执行启动备份（同样保留最近若干份）。

## 运维速查

```bash
sh install.sh status              # 服务状态 + health + claim 状态 + 端口
sh install.sh show-config         # 非秘密参数摘要
sh install.sh reopen-claim        # 撤销全部设备并重新开启认领（救援用，慎用）
sh install.sh set-entry-url https://new.example.com:3443
sh install.sh upgrade             # 替换新二进制（先备份，失败自动回滚）
sh install.sh rollback            # 回滚到 LATEST 备份
journalctl -u rmsend-server -n 30 --no-pager
```

---

## 高级 / 其他部署方式（备选）

以下方式仍可使用，但不属于当前默认推荐路径，也不会自动获得 `install.sh` 的一键认领/证书保护流程。相关模板位于 `server/deploy/`（`rmsend-server.service.example` 与 `nginx-rmsend-tls.conf.example` 与 `install.sh` 生成物一致）。

### Nginx 手动反代片段

若只需要给已有 `server { ... }` 增加 location（注意大文件直传建议放在 server 块或独立端口，避免 body buffering）：

```nginx
map $http_upgrade $rmsend_upgrade {
    default upgrade;
    ''      close;
}
server {
    listen 3443 ssl;
    server_name YOUR_IP_OR_DOMAIN;
    ssl_certificate /etc/rmsend/tls/ip.crt;
    ssl_certificate_key /etc/rmsend/tls/ip.key;
    ssl_protocols TLSv1.2 TLSv1.3;
    client_max_body_size 0;
    location / {
        proxy_pass http://127.0.0.1:3000;
        proxy_http_version 1.1;
        proxy_set_header Upgrade $http_upgrade;
        proxy_set_header Connection $rmsend_upgrade;
        proxy_set_header Host $host;
        proxy_set_header X-Real-IP $remote_addr;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto $scheme;
        proxy_request_buffering off;
        proxy_buffering off;
        proxy_read_timeout 300s;
    }
}
```

### Docker Compose + coturn

模板位于 `server/deploy/`。默认拉取预构建镜像 `ghcr.io/wikze/rmsend-server:latest`，1C1G VPS 无需本地编译 Rust：

```bash
cp server/deploy/.env.example server/deploy/.env
cp server/deploy/turnserver.conf.example server/deploy/turnserver.conf
# 编辑 .env 和 turnserver.conf（公网 IP、TURN 凭据、realm 等）
# 注意：Dockerfile 编译出的二进制名是 server；如需新版控制面与一键认领，请确认镜像包含对应版本
docker compose -f server/deploy/docker-compose.yml up -d
```

若要从源码构建（例如 arm64 或本地修改），取消 `server/deploy/docker-compose.yml` 中 `build:` 注释后运行 `docker compose -f server/deploy/docker-compose.yml up -d --build`。

Docker 路径启用控制面时需额外注意：
- 持久卷挂载 `/var/lib/rmsend`，并在 `.env` 中设置 `RMSEND_DATA_DIR=/var/lib/rmsend` 与固定 `RMSEND_MASTER_KEY`（64 位 hex），否则容器重建后数据库或密钥丢失将无法同步。
- 容器端口建议只映射到宿主机回环（`127.0.0.1:3000:3000`），TLS 仍由宿主机 Nginx 终结。

### 防火墙 / 安全组规则

- **TCP `80`**：仅 Let's Encrypt HTTP-01 签发与续期时需要（域名/IP 证书均如此）。
- **TCP `3443`**（或自定义 `RMSEND_TLS_PORT` / `443`）：Nginx TLS 反代入口。
- **TCP/UDP `3478` 与 UDP `49152-49352`**（可选）：仅当自建 coturn 作为 P2P 打洞失败兜底时开放。客户端默认使用内置/公共 STUN 时无需开放这些端口。
- 后端 `SERVER_PORT`（默认 3000）不建议直接暴露到公网；若留在 `0.0.0.0` 仅为旧客户端兼容，请在安全组限制来源或后续收敛到回环。

### Cloudflare Tunnel + Direct IP STUN/TURN

若域名未备案且只想做轻量信令回源（不推荐作为大文件直传主入口，Cloudflare 链路大文件吞吐实测较慢）：

- 在 Cloudflare Zero Trust Tunnels 添加 Public Hostname：`rmsend.example.com` → `http://127.0.0.1:3000`（DNS 保持 Proxied）。此时客户端可用 `https://rmsend.example.com` 作为入口，或将入口显式设为该 https 地址后用 `install.sh set-entry-url https://rmsend.example.com` 同步给在线设备。
- Cloudflare Tunnel **不代理 UDP/TURN**；若使用自建 coturn，客户端 STUN/TURN 仍需直连 `stun:SERVER_IP:3478` / `turn:SERVER_IP:3478` 并开放相应 UDP/TCP 端口。
