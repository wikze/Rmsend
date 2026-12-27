# Rmsend Signaling & Relay Server

A lightweight Rust (Axum + WebSocket) signaling and encrypted short-message relay server for Rmsend / LocalSend.

## Endpoints

| Path      | Method | Description |
|-----------|--------|-------------|
| `/health` | `GET`  | Returns `200 OK` (`ok`) for health checks. |
| `/v1/ws`  | `GET`  | WebSocket upgrade endpoint supporting both legacy IP-grouped discovery and password-protected named channels. |

### `/v1/ws` Authentication & Query Parameters

| Param / Header | Required | Description |
|----------------|----------|-------------|
| `d` (query) | Yes | Base64url-encoded JSON `ClientInfoWithoutId` (`alias`, `version`, `deviceModel`, `deviceType`, `token`). |
| `c` (query) | No | Channel ID matching `[A-Za-z0-9_-]{1,64}`. When omitted, falls back to legacy IP-grouped discovery rooms. |
| `X-Channel-Auth` (header) / `a` (query) | No | Derived channel auth token (`ChannelKeys::auth_token` via PBKDF2 + HKDF). Clients send it via the `X-Channel-Auth` header so secrets stay out of URL logs; `?a=` remains accepted for legacy clients. Hashed with SHA-256 on the server and compared in constant time. The E2E encryption key never leaves clients. |
| `Authorization: Bearer <token>` (header) / `k` (query) | No | Server access token (required only when `SERVER_ACCESS_TOKEN` is set). Clients send `Authorization: Bearer`; `?k=` remains accepted for legacy clients. |

## Configuration

Environment variables:

| Variable                           | Default     | Description |
|------------------------------------|-------------|-------------|
| `SERVER_IP`                        | `0.0.0.0`   | Address to bind to. |
| `SERVER_PORT`                      | `3000`      | Port to bind to. |
| `TRUSTED_PROXIES`                  | loopback    | Reverse proxies whose `X-Forwarded-For` header is trusted. |
| `MAX_CONNECTIONS_PER_IP`           | `10`        | Max concurrent connections in a legacy IP room. |
| `MAX_PEERS_PER_CHANNEL`            | `20`        | Max concurrent peers in a named channel. |
| `MAX_CHANNELS`                     | `1000`      | Max active named channels held in memory. |
| `MAX_REQUESTS_PER_IP_PER_HOUR`     | `1000`      | WebSocket connection upgrades per IP group per hour. |
| `MAX_MESSAGES_PER_IP_PER_HOUR`     | `10000`     | WebSocket messages (chat / clipboard / signaling) per IP group per hour. |
| `MAX_TEXT_PAYLOAD_BYTES`           | `65536`     | Max byte length of a relayed `RELAY_TEXT` payload (returns error code `413` if exceeded). |
| `MAX_OFFLINE_MESSAGES_PER_CHANNEL` | `30`        | Max in-memory offline encrypted messages kept per channel. |
| `OFFLINE_MESSAGE_TTL_SECS`         | `86400`     | Expiry duration for queued offline messages (seconds). |
| `CHANNEL_IDLE_TTL_SECS`            | `86400`     | Idle retention for empty channels (preserves password hash and offline queue). |
| `REQUIRE_CHANNEL_PASSWORD`         | `false`     | Require non-empty `a` auth token for all named channels (`401` otherwise). |
| `SERVER_ACCESS_TOKEN`              | *(empty)*   | Optional server-wide access key (`403` on missing/wrong token). |

## Deploying on a Linux VPS (Docker Compose + coturn)

Templates live in `server/deploy/`. By default, `docker-compose.yml` pulls the prebuilt `ghcr.io/wikze/rmsend-server:latest` image so even a 1C1G VPS starts in seconds without compiling Rust locally:

```bash
cp server/deploy/.env.example server/deploy/.env
cp server/deploy/turnserver.conf.example server/deploy/turnserver.conf
# Edit .env and turnserver.conf (set public IP, TURN credentials, realm, etc.)
docker compose -f server/deploy/docker-compose.yml up -d
```

To build from source instead (e.g. on arm64 or with local modifications), uncomment the `build:` block in `server/deploy/docker-compose.yml` and run `docker compose -f server/deploy/docker-compose.yml up -d --build`.

### Firewall / Security Group Rules

- **TCP `443`** (or `80` for ACME): Nginx / Caddy terminating TLS and reverse-proxying `/v1/ws` to `http://127.0.0.1:3000` (with WebSocket upgrade headers and `X-Forwarded-For`).
- **TCP/UDP `3478`**: coturn STUN/TURN listener.
- **UDP `49152-49352`**: coturn relay media port range.

Do **not** expose port `3000` directly to the public internet.

## Nginx Reverse Proxy Snippet

```nginx
location /v1/ws {
    proxy_pass http://127.0.0.1:3000;
    proxy_http_version 1.1;
    proxy_set_header Upgrade $http_upgrade;
    proxy_set_header Connection "upgrade";
    proxy_set_header Host $host;
    proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
    proxy_read_timeout 360s;
}
```

## Cloudflare Tunnel (WSS without ICP) + Direct IP STUN/TURN

If your domain is not ICP-filed (or you don't want to manage TLS certificates directly on the server):

- **WebSocket signaling (`wss://`)**: Add a public hostname route in your existing Cloudflare Tunnel pointing `rmsend.example.com` → `http://127.0.0.1:3000` (keep the DNS record **Proxied**). Clients connect to `wss://rmsend.example.com/v1/ws` with zero ICP blocking or manual TLS setup.
- **STUN/TURN (`coturn`)**: Cloudflare Tunnel does **not** proxy raw UDP/TURN traffic. Point clients directly at `stun:YOUR_SERVER_IP:3478` and `turn:YOUR_SERVER_IP:3478` and open `TCP/UDP 3478` plus `UDP 49152-49352` in the cloud firewall. Direct IP UDP traffic does not trigger HTTP ICP Host-header checks, keeps latency low, and avoids consuming relay quota when STUN hole punching succeeds.
