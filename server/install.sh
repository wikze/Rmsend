#!/bin/sh
# Rmsend one-command deploy/upgrade script for Linux + systemd.
# Managed files carry the marker "# Managed by rmsend install.sh" so re-runs can
# safely replace only files this script created. Existing databases and keys are
# never deleted or regenerated.
#
# Usage: sh server/install.sh <command> [args]
# Commands: install | upgrade | rollback | status | show-config | reopen-claim | set-entry-url <url>
set -eu

SCRIPT_NAME=$(basename "$0")

INSTALL_DIR=${RMSEND_INSTALL_DIR:-/opt/rmsend}
DATA_DIR=${RMSEND_DATA_DIR:-/var/lib/rmsend}
SERVICE_NAME=${RMSEND_SERVICE_NAME:-rmsend-server}
BACKUP_ROOT=${RMSEND_BACKUP_ROOT:-/opt/rmsend-backups}
NGINX_CONF_DIR=${RMSEND_NGINX_CONF_DIR:-/etc/nginx/conf.d}
TLS_DIR=/etc/rmsend/tls
ACME_WEBROOT=${RMSEND_ACME_WEBROOT:-/var/www/letsencrypt}
# Defaults, possibly refined by .env on existing installs.
TLS_PORT=${RMSEND_TLS_PORT:-}
SKIP_TLS=${RMSEND_SKIP_TLS:-0}

ENV_FILE="$INSTALL_DIR/.env"
CONFIG_FILE="$INSTALL_DIR/config.toml"
UNIT_PATH="/etc/systemd/system/${SERVICE_NAME}.service"
BIN_PATH="$INSTALL_DIR/rmsend-server"

TMP_DIR=""
BACKEND_PORT=""
PUBLIC_URL=""
TLS_HOST=""
TLS_HOST_KIND=""
TLS_CERT=""
TLS_KEY=""
NGINX_CONF_FILE=""
RESOLVED_BINARY=""
ACME_BIN=""
STATE_CLAIM=""
STATE_SERVER_ID=""

# ---------------------------------------------------------------------------
# Logging / generic helpers
# ---------------------------------------------------------------------------
info() { printf '[rmsend] %s\n' "$*" >&2; }
warn() { printf '[rmsend] 警告：%s\n' "$*" >&2; }
error() { printf '[rmsend] 错误：%s\n' "$*" >&2; }
die() { error "$*"; exit 1; }

cleanup() {
    if [ -n "${TMP_DIR:-}" ] && [ -d "$TMP_DIR" ]; then
        rm -rf "$TMP_DIR"
    fi
}
prepare_tmp() {
    TMP_DIR=$(mktemp -d "${TMPDIR:-/tmp}/rmsend-install.XXXXXX")
    trap cleanup 0 HUP INT TERM
}

usage() {
    cat <<'EOF'
Rmsend 部署脚本（Linux + systemd，需要 root）

用法：
  sh server/install.sh install
  sh server/install.sh upgrade
  sh server/install.sh rollback
  sh server/install.sh status
  sh server/install.sh show-config
  sh server/install.sh reopen-claim
  sh server/install.sh set-entry-url <https://地址[:端口]>
  sh server/install.sh --help

常用环境变量（全部可选，命令行前缀设置即可）：
  RMSEND_PUBLIC_IP=1.2.3.4         公网 IPv4；用 Let's Encrypt shortlived IP 证书
  RMSEND_DOMAIN=rmsend.example.com 域名（与 RMSEND_PUBLIC_IP 同时给出时优先用域名）
  RMSEND_PUBLIC_URL=https://1.2.3.4:3443  显式对外入口（须含端口，除非是 443 或 RMSEND_TLS_PORT 已指定）
  RMSEND_PORT=3000                 后端监听端口；留空则从 3000 起自动选空闲端口
  RMSEND_TLS_PORT=3443             Nginx TLS 端口，默认 3443
  RMSEND_BINARY=/path/orhttpsURL   本地二进制路径或下载地址；默认取脚本同目录/当前目录 ./rmsend-server
  RMSEND_SHA256=<64位hex>          预期 SHA-256，若提供则强校验；本地同目录 .sha256 也会校验
  RMSEND_SKIP_TLS=1                高级/调试：只做本机 HTTP 部署并打印警告，不配置公网 TLS/Nginx
  RMSEND_INSTALL_DIR=/opt/rmsend   安装目录
  RMSEND_DATA_DIR=/var/lib/rmsend  数据目录（control.db、WAL、backups）
  RMSEND_SERVICE_NAME=rmsend-server systemd 服务名
  RMSEND_NGINX_CONF_DIR=/etc/nginx/conf.d  Nginx 配置目录（只写 rmsend-tls.conf）
  RMSEND_ACME_SH=/path/acme.sh     已有 acme.sh 路径（默认自动查找 /root/.acme.sh/acme.sh）
  RMSEND_ACME_WEBROOT=/var/www/letsencrypt  HTTP-01 验证根目录

说明：
  - install/upgrade/rollback/reopen-claim/set-entry-url 需要 root；已安装时 install 自动走 upgrade 保护流程。
  - 重复 install/upgrade 不会更换 serverId、RMSEND_MASTER_KEY、控制数据库或频道。
  - 本脚本不会覆盖非本脚本管理的 Nginx 配置；已有可正常反代到本服务的 rmsend-tls.conf 会被复用。
  - 终端最终只输出：服务器地址、认领状态、一条 rmsend://server?d=... 链接、下一步一句话。
EOF
}

require_root() {
    if [ "$(id -u)" -ne 0 ]; then
        die "需要 root 权限，请使用：sudo sh $0 $*"
    fi
}

require_systemd() {
    command -v systemctl >/dev/null 2>&1 || die "未找到 systemctl；本脚本仅支持 systemd 环境的 Linux"
    [ -d /run/systemd/system ] || die "当前环境未运行 systemd（容器或 chroot 内请在宿主机执行）"
}

detect_arch() {
    RAW_ARCH=$(uname -m)
    case "$RAW_ARCH" in
        x86_64|amd64) ARCH=x86_64 ;;
        aarch64|arm64) ARCH=aarch64 ;;
        *) die "不支持的 CPU 架构：$RAW_ARCH（仅支持 x86_64/amd64 与 aarch64/arm64）" ;;
    esac
}

validate_port() {
    local p=$1 name=$2
    case "$p" in
        ''|*[!0-9]*) die "$name 不是有效端口：$p" ;;
    esac
    [ "${#p}" -le 5 ] || die "$name 不是有效端口：$p"
    [ "$p" -ge 1 ] && [ "$p" -le 65535 ] || die "$name 超出范围（1-65535）：$p"
}

is_valid_hex64() {
    case "$1" in
        *[!0-9a-f]*) return 1 ;;
    esac
    [ "${#1}" -eq 64 ]
}

is_ipv4_or_v6() {
    case "$1" in
        *:*) return 0 ;;
        *[!0-9.]*|'') return 1 ;;
        *.*.*.*) return 0 ;;
        *) return 1 ;;
    esac
}

sha256_of_file() {
    local f=$1 out=""
    if command -v sha256sum >/dev/null 2>&1; then
        out=$(sha256sum "$f" 2>/dev/null | awk '{print $1}')
    elif command -v shasum >/dev/null 2>&1; then
        out=$(shasum -a 256 "$f" 2>/dev/null | awk '{print $1}')
    elif command -v openssl >/dev/null 2>&1; then
        out=$(openssl dgst -sha256 "$f" 2>/dev/null | awk '{print $NF}')
    fi
    printf '%s' "$out" | tr 'A-F' 'a-f'
}

generate_master_key() {
    local k=""
    if command -v openssl >/dev/null 2>&1; then
        k=$(openssl rand -hex 32 2>/dev/null || true)
    fi
    if ! is_valid_hex64 "$k"; then
        k=$(od -An -tx1 -N 32 /dev/urandom 2>/dev/null | tr -d ' \r\n' || true)
    fi
    if ! is_valid_hex64 "$k"; then
        return 1
    fi
    printf '%s' "$k"
}

urlsafe_b64() {
    local out=""
    if command -v base64 >/dev/null 2>&1; then
        out=$(printf '%s' "$1" | base64 | tr -d '\r\n' | tr '+/' '-_' | tr -d '=')
    elif command -v openssl >/dev/null 2>&1; then
        out=$(printf '%s' "$1" | openssl base64 -A | tr '+/' '-_' | tr -d '=')
    else
        return 1
    fi
    printf '%s' "$out"
}

# ---------------------------------------------------------------------------
# /etc/hosts-free URL parsing helpers (IPv4 / domain names)
# ---------------------------------------------------------------------------
url_authority() {
    local rest=${1#*://}
    rest=${rest%%/*}
    printf '%s' "$rest"
}
url_host() {
    local auth
    auth=$(url_authority "$1")
    case "$auth" in
        \[*\]:*) auth=${auth%%\]:*}; printf '%s' "${auth#\[}" ;;
        \[*\]) auth=${auth#\[}; printf '%s' "${auth%\]}" ;;
        *:*:*) printf '%s' "$auth" ;;
        *:*) printf '%s' "${auth%:*}" ;;
        *) printf '%s' "$auth" ;;
    esac
}
url_port() {
    local auth
    auth=$(url_authority "$1")
    case "$auth" in
        \[*\]:*) printf '%s' "${auth##*\]:}" ;;
        *:*:*) ;;
        *:*) printf '%s' "${auth##*:}" ;;
        *) printf '' ;;
    esac
}

# ---------------------------------------------------------------------------
# .env helpers (never print secret values)
# ---------------------------------------------------------------------------
env_exists() { [ -f "$ENV_FILE" ]; }

env_get() {
    local key=$1
    [ -f "$ENV_FILE" ] || return 0
    awk -v k="$key" 'index($0, k"=")==1 { print substr($0, length(k)+2); exit }' "$ENV_FILE" | tr -d '\r'
}

# Atomically set KEY=VALUE in .env, preserving all other lines. Mode 600.
set_env_var() {
    local key=$1 val=$2 tmp
    mkdir -p "$INSTALL_DIR"
    tmp=$(mktemp "$INSTALL_DIR/.env.tmp.XXXXXX")
    if [ -f "$ENV_FILE" ]; then
        awk -v k="$key" -v v="$val" '
            BEGIN { done=0 }
            index($0, k"=")==1 { print k"="v; done=1; next }
            { print }
            END { if (!done) print k"="v }
        ' "$ENV_FILE" > "$tmp"
    else
        printf '%s=%s\n' "$key" "$val" > "$tmp"
    fi
    chmod 600 "$tmp"
    mv -f "$tmp" "$ENV_FILE"
}

write_env_fresh() {
    local key=$1 tmp
    mkdir -p "$INSTALL_DIR"
    tmp=$(mktemp "$INSTALL_DIR/.env.tmp.XXXXXX")
    cat > "$tmp" <<EOF
# Managed by rmsend install.sh -- runtime configuration for rmsend-server.
# Keep this file root-only (600). Never commit or paste its contents.
SERVER_IP=0.0.0.0
SERVER_PORT=$BACKEND_PORT
RMSEND_DATA_DIR=$DATA_DIR
RMSEND_MASTER_KEY=$key
RMSEND_CONTROL_PLANE_ENABLED=true
RMSEND_PROBE_PORTS=$PROBE_PORTS_VALUE
RMSEND_PUBLIC_URL=$PUBLIC_URL
RMSEND_TLS_HOST=$TLS_HOST
RMSEND_TLS_HOST_KIND=$TLS_HOST_KIND
RMSEND_TLS_PORT=$TLS_PORT
RMSEND_TLS_MODE=$TLS_MODE_VALUE
MAX_RELAY_FILE_BYTES=52428800
TRUSTED_PROXIES=127.0.0.1,::1
EOF
    chmod 600 "$tmp"
    mv -f "$tmp" "$ENV_FILE"
}

write_config_record() {
    local pub host kind tlsport mode bind tmp
    pub=$(env_get RMSEND_PUBLIC_URL || true)
    host=$(env_get RMSEND_TLS_HOST || true)
    kind=$(env_get RMSEND_TLS_HOST_KIND || true)
    tlsport=$(env_get RMSEND_TLS_PORT || true)
    mode=$(env_get RMSEND_TLS_MODE || true)
    BACKEND_PORT=$(env_get SERVER_PORT || printf '%s' "$BACKEND_PORT")
    [ -n "$tlsport" ] || tlsport=0
    tmp=$(mktemp "$INSTALL_DIR/.config.toml.tmp.XXXXXX")
    cat > "$tmp" <<EOF
# 说明：本文件仅为部署记录，不被 rmsend-server 读取；运行时配置由 $ENV_FILE 驱动。
# This file is a descriptive deployment record only; actual runtime config is $ENV_FILE.
[deployment]
env_file = "$ENV_FILE"
install_dir = "$INSTALL_DIR"
data_dir = "$(env_get RMSEND_DATA_DIR || printf '%s' "$DATA_DIR")"
service_name = "$SERVICE_NAME"
backend_bind = "0.0.0.0:$BACKEND_PORT"
public_url = "$pub"
tls_host = "$host"
tls_host_kind = "$kind"
tls_port = $tlsport
tls_mode = "$mode"
manage_hint = "sh install.sh show-config | status | upgrade | rollback | reopen-claim | set-entry-url"
EOF
    chmod 644 "$tmp"
    mv -f "$tmp" "$CONFIG_FILE"
}

# ---------------------------------------------------------------------------
# Binary resolution / verification
# ---------------------------------------------------------------------------
download_file() {
    local url=$1 dest=$2
    if command -v curl >/dev/null 2>&1; then
        curl -fsSL --connect-timeout 15 --retry 2 -o "$dest" "$url"
    elif command -v wget >/dev/null 2>&1; then
        wget -q -T 60 -O "$dest" "$url"
    else
        error "需要 curl 或 wget 才能下载 $url"
        return 1
    fi
}

resolve_binary() {
    local src="" candidate="" expected="" actual="" sidecar=""
    if [ -n "${RMSEND_BINARY:-}" ]; then
        case "$RMSEND_BINARY" in
            http://*|https://*)
                src="$TMP_DIR/rmsend-server.download"
                info "下载二进制：$RMSEND_BINARY"
                download_file "$RMSEND_BINARY" "$src" || die "下载二进制失败：$RMSEND_BINARY"
                ;;
            *)
                src=$RMSEND_BINARY
                [ -f "$src" ] || die "RMSEND_BINARY 指向的文件不存在：$src"
                ;;
        esac
    else
        for candidate in "$(dirname "$0")/rmsend-server" "./rmsend-server"; do
            if [ -f "$candidate" ]; then
                src=$candidate
                break
            fi
        done
        [ -n "$src" ] || die "未找到 rmsend-server 二进制：请把二进制放到脚本同目录或当前目录并命名为 rmsend-server，或用 RMSEND_BINARY=/path 指定（架构 $ARCH）"
    fi

    if [ -n "${RMSEND_SHA256:-}" ]; then
        expected=$(printf '%s' "$RMSEND_SHA256" | tr 'A-F' 'a-f' | tr -d ' \r\n')
        case "$expected" in
            *[!0-9a-f]*|'') die "RMSEND_SHA256 不是有效的 64 位十六进制摘要" ;;
        esac
        [ "${#expected}" -eq 64 ] || die "RMSEND_SHA256 长度不是 64：${#expected}"
        actual=$(sha256_of_file "$src")
        [ -n "$actual" ] || die "无法计算 SHA-256（缺少 sha256sum/shasum/openssl）"
        [ "$actual" = "$expected" ] || die "SHA-256 校验失败：期望 $expected，实际 $actual"
        info "SHA-256 校验通过"
    fi

    case "$src" in
        http://*|https://*|"$TMP_DIR"/*) ;;
        *)
            sidecar="${src}.sha256"
            if [ -f "$sidecar" ]; then
                expected=$(awk 'NR==1 {print $1}' "$sidecar" | tr 'A-F' 'a-f' | tr -d ' \r\n')
                case "$expected" in
                    *[!0-9a-f]*|'') die "同目录校验文件格式无效：$sidecar" ;;
                esac
                [ "${#expected}" -eq 64 ] || die "同目录校验文件摘要长度无效：$sidecar"
                actual=$(sha256_of_file "$src")
                [ "$actual" = "$expected" ] || die "SHA-256 校验失败（$sidecar）：期望 $expected，实际 $actual"
                info "SHA-256 校验通过（$sidecar）"
            fi
            ;;
    esac

    [ -s "$src" ] || die "二进制文件为空：$src"
    RESOLVED_BINARY=$src
}

# ---------------------------------------------------------------------------
# Port selection
# ---------------------------------------------------------------------------
port_listening() {
    local p=$1 rc=1 out=""
    # Try TCP connect first via python3 when available (works even without iproute2).
    if command -v python3 >/dev/null 2>&1; then
        out=$(python3 -c 'import socket,sys
s=socket.socket(socket.AF_INET, socket.SOCK_STREAM)
s.settimeout(0.3)
try:
    s.connect(("127.0.0.1", int(sys.argv[1])))
    sys.exit(0)
except OSError:
    sys.exit(1)
finally:
    s.close()' "$p" 2>&1)
        rc=$?
        # rc 0 = listening, rc 1 = connection refused (free); other rc means python stub/unavailable -> fall through.
        if [ "$rc" -eq 0 ]; then return 0; fi
        if [ "$rc" -eq 1 ] && [ -z "$out" ]; then return 1; fi
    fi
    if command -v ss >/dev/null 2>&1; then
        if ss -ltn 2>/dev/null | awk 'NR>1 {print $4}' | grep -Eq "[:.]${p}$"; then return 0; fi
        return 1
    fi
    if command -v nc >/dev/null 2>&1; then
        nc -z 127.0.0.1 "$p" >/dev/null 2>&1
        return $?
    fi
    error "缺少可用的 ss / python3 / nc，无法检测端口占用"
    return 2
}

choose_backend_port() {
    local p
    if [ -n "${RMSEND_PORT:-}" ]; then
        validate_port "$RMSEND_PORT" "RMSEND_PORT"
        set +e
        port_listening "$RMSEND_PORT"
        local prc=$?
        set -e
        if [ "$prc" -eq 0 ]; then
            die "指定的 RMSEND_PORT=$RMSEND_PORT 已被占用，请换一个端口或留空自动选择"
        elif [ "$prc" -gt 1 ]; then
            die "缺少 ss / python3 / nc，无法检测端口占用"
        fi
        BACKEND_PORT=$RMSEND_PORT
        return 0
    fi
    p=3000
    while [ "$p" -le 3100 ]; do
        if ! port_listening "$p"; then
            BACKEND_PORT=$p
            return 0
        fi
        p=$((p + 1))
    done
    die "3000-3100 没有空闲端口，请用 RMSEND_PORT 指定"
}

# ---------------------------------------------------------------------------
# HTTP self-check helpers
# ---------------------------------------------------------------------------
fetch_url() {
    local url=$1
    if command -v curl >/dev/null 2>&1; then
        curl -fsS --connect-timeout 5 --max-time 20 "$url"
    elif command -v wget >/dev/null 2>&1; then
        wget -q -T 20 -O - "$url"
    else
        return 127
    fi
}

json_string_field() {
    local key=$1 input out
    input=$(cat)
    if [ -n "$input" ] && command -v python3 >/dev/null 2>&1; then
        out=$(printf '%s' "$input" | python3 -c 'import json,sys
try:
    d=json.load(sys.stdin)
    v=d.get(sys.argv[1], "")
    print(v if isinstance(v,str) else "")
except Exception:
    sys.exit(1)' "$key" 2>/dev/null) && {
            [ -n "$out" ] && printf '%s' "$out"
            return 0
        }
    fi
    printf '%s' "$input" | sed -n 's/.*"'"$key"'"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -n 1
}

wait_health() {
    local base=$1 i=0 body=""
    while [ "$i" -lt 20 ]; do
        body=$(fetch_url "$base/health" 2>/dev/null || true)
        if [ "$body" = "ok" ]; then
            return 0
        fi
        i=$((i + 1))
        sleep 0.5
    done
    return 1
}

read_state() {
    local base=$1 body="" claim="" sid=""
    body=$(fetch_url "$base/.well-known/rmsend" 2>/dev/null) || return 1
    claim=$(printf '%s' "$body" | json_string_field claim 2>/dev/null || true)
    sid=$(printf '%s' "$body" | json_string_field serverId 2>/dev/null || true)
    [ -n "$claim" ] || return 1
    STATE_CLAIM=$claim
    STATE_SERVER_ID=$sid
    return 0
}

wait_well_known() {
    local base=$1 i=0
    while [ "$i" -lt 20 ]; do
        if read_state "$base"; then
            return 0
        fi
        i=$((i + 1))
        sleep 0.5
    done
    return 1
}

wait_public_well_known() {
    local base=$1 i=0
    while [ "$i" -lt 10 ]; do
        if read_state "$base"; then
            return 0
        fi
        i=$((i + 1))
        sleep 0.5
    done
    return 1
}

print_last_logs() {
    printf '[rmsend] 最近日志（journalctl -u %s -n 30 --no-pager）：\n' "$SERVICE_NAME" >&2
    journalctl -u "$SERVICE_NAME" -n 30 --no-pager >&2 || true
}

# ---------------------------------------------------------------------------
# systemd unit
# ---------------------------------------------------------------------------
write_unit() {
    local tmp
    mkdir -p /etc/systemd/system
    tmp=$(mktemp "/etc/systemd/system/.${SERVICE_NAME}.service.tmp.XXXXXX")
    cat > "$tmp" <<EOF
# Managed by rmsend install.sh
[Unit]
Description=Rmsend signaling and relay server
After=network.target

[Service]
Type=simple
EnvironmentFile=$ENV_FILE
ExecStart=$INSTALL_DIR/rmsend-server
Restart=always
RestartSec=2
MemoryMax=256M
StateDirectory=rmsend
StateDirectoryMode=0700
NoNewPrivileges=true
PrivateTmp=true

[Install]
WantedBy=multi-user.target
EOF
    chmod 644 "$tmp"
    mv -f "$tmp" "$UNIT_PATH"
}

start_service() {
    systemctl daemon-reload
    systemctl enable "$SERVICE_NAME" >/dev/null 2>&1 || true
    systemctl restart "$SERVICE_NAME"
}

# ---------------------------------------------------------------------------
# Public URL / TLS target resolution
# ---------------------------------------------------------------------------
# Reads RMSEND_PUBLIC_URL, RMSEND_PUBLIC_IP, RMSEND_DOMAIN, RMSEND_TLS_PORT,
# RMSEND_SKIP_TLS (after fill from .env where appropriate). Sets:
# PUBLIC_URL, TLS_HOST, TLS_HOST_KIND, TLS_PORT, TLS_CERT, TLS_KEY.
resolve_public_config() {
    local url_host_v url_port_v
    if [ "$SKIP_TLS" = "1" ]; then
        TLS_PORT=${RMSEND_TLS_PORT:-3443}
        validate_port "$TLS_PORT" "RMSEND_TLS_PORT"
        if [ -n "${RMSEND_PUBLIC_URL:-}" ]; then
            PUBLIC_URL=$(printf '%s' "$RMSEND_PUBLIC_URL" | sed 's:/*$::')
        else
            PUBLIC_URL="http://127.0.0.1:$BACKEND_PORT"
        fi
        TLS_HOST=${RMSEND_DOMAIN:-${RMSEND_PUBLIC_IP:-}}
        if [ -n "$TLS_HOST" ]; then
            if is_ipv4_or_v6 "$TLS_HOST"; then TLS_HOST_KIND=ip; else TLS_HOST_KIND=domain; fi
        else
            TLS_HOST_KIND=""
        fi
        TLS_CERT=""
        TLS_KEY=""
        return 0
    fi

    if [ -n "${RMSEND_PUBLIC_URL:-}" ]; then
        PUBLIC_URL=$(printf '%s' "$RMSEND_PUBLIC_URL" | sed 's:/*$::')
        case "$PUBLIC_URL" in
            https://*) ;;
            *) error "RMSEND_PUBLIC_URL 必须以 https:// 开头（仅高级调试才用 RMSEND_SKIP_TLS=1）"; return 1 ;;
        esac
        case "$PUBLIC_URL" in
            *[[:space:]]*|*\?*|*#*) error "RMSEND_PUBLIC_URL 不能包含空白、查询串或片段：$PUBLIC_URL"; return 1 ;;
        esac
        url_host_v=$(url_host "$PUBLIC_URL")
        url_port_v=$(url_port "$PUBLIC_URL")
        [ -n "$url_host_v" ] || { error "RMSEND_PUBLIC_URL 缺少主机名：$PUBLIC_URL"; return 1; }
        case "$url_host_v" in *:*) error "暂不支持 IPv6 地址作为入口：$url_host_v"; return 1 ;; esac
        if [ -n "${RMSEND_TLS_PORT:-}" ]; then
            TLS_PORT=$RMSEND_TLS_PORT
            validate_port "$TLS_PORT" "RMSEND_TLS_PORT"
            if [ -n "$url_port_v" ] && [ "$url_port_v" != "$TLS_PORT" ]; then
                error "RMSEND_PUBLIC_URL 端口($url_port_v) 与 RMSEND_TLS_PORT($TLS_PORT) 不一致"
                return 1
            fi
            if [ -z "$url_port_v" ] && [ "$TLS_PORT" != "443" ]; then
                error "RMSEND_PUBLIC_URL 未写端口，但 RMSEND_TLS_PORT=$TLS_PORT；请写成 ${PUBLIC_URL}:${TLS_PORT} 或去掉 RMSEND_TLS_PORT"
                return 1
            fi
        else
            if [ -n "$url_port_v" ]; then
                TLS_PORT=$url_port_v
            else
                TLS_PORT=443
            fi
            validate_port "$TLS_PORT" "RMSEND_PUBLIC_URL 端口"
        fi
        if [ -n "${RMSEND_DOMAIN:-}" ] || [ -n "${RMSEND_PUBLIC_IP:-}" ]; then
            TLS_HOST=${RMSEND_DOMAIN:-$RMSEND_PUBLIC_IP}
            if [ "$TLS_HOST" != "$url_host_v" ]; then
                error "RMSEND_PUBLIC_URL 主机($url_host_v) 与证书主机($TLS_HOST) 不一致；请统一参数"
                return 1
            fi
        else
            TLS_HOST=$url_host_v
        fi
    else
        TLS_PORT=${RMSEND_TLS_PORT:-3443}
        validate_port "$TLS_PORT" "RMSEND_TLS_PORT"
        if [ -n "${RMSEND_DOMAIN:-}" ]; then
            TLS_HOST=$RMSEND_DOMAIN
        elif [ -n "${RMSEND_PUBLIC_IP:-}" ]; then
            TLS_HOST=$RMSEND_PUBLIC_IP
        else
            error "缺少公网入口参数：请设置 RMSEND_PUBLIC_IP=<公网IP> 或 RMSEND_DOMAIN=<域名>（或 RMSEND_PUBLIC_URL=https://主机:端口）；仅本机调试才可显式设置 RMSEND_SKIP_TLS=1"
            return 1
        fi
        case "$TLS_HOST" in
            *[[:space:]/]*|*:*) error "入口主机格式无效（暂不支持 IPv6 或带路径的主机）：$TLS_HOST"; return 1 ;;
        esac
        if [ "$TLS_PORT" = "443" ]; then
            PUBLIC_URL="https://$TLS_HOST"
        else
            PUBLIC_URL="https://$TLS_HOST:$TLS_PORT"
        fi
    fi

    case "$TLS_HOST" in
        *[!0-9.]*|'') TLS_HOST_KIND=domain ;;
        *.*.*.*) TLS_HOST_KIND=ip ;;
        *) TLS_HOST_KIND=domain ;;
    esac
    # Reject malformed dotted "IPv4" like 1.2.3 (treated as invalid hostname by LE anyway).
    if [ "$TLS_HOST_KIND" = "ip" ]; then
        TLS_CERT="$TLS_DIR/ip.crt"
        TLS_KEY="$TLS_DIR/ip.key"
    else
        TLS_CERT="$TLS_DIR/domain.crt"
        TLS_KEY="$TLS_DIR/domain.key"
    fi
    return 0
}

populate_public_inputs_from_env() {
    local stored_mode
    stored_mode=$(env_get RMSEND_TLS_MODE || true)
    if [ "$stored_mode" = "http-only" ] && [ -z "${RMSEND_PUBLIC_IP:-}" ] && [ -z "${RMSEND_DOMAIN:-}" ] && [ -z "${RMSEND_PUBLIC_URL:-}" ] && [ -z "${RMSEND_TLS_PORT:-}" ]; then
        RMSEND_SKIP_TLS=1
    fi
    [ -n "${RMSEND_TLS_PORT:-}" ] || RMSEND_TLS_PORT=$(env_get RMSEND_TLS_PORT || true)
    if [ "$SKIP_TLS" != "1" ] && [ -z "${RMSEND_PUBLIC_URL:-}" ] && [ -z "${RMSEND_PUBLIC_IP:-}" ] && [ -z "${RMSEND_DOMAIN:-}" ]; then
        local stored_host stored_kind
        RMSEND_PUBLIC_URL=$(env_get RMSEND_PUBLIC_URL || true)
        stored_host=$(env_get RMSEND_TLS_HOST || true)
        stored_kind=$(env_get RMSEND_TLS_HOST_KIND || true)
        if [ -n "$stored_host" ]; then
            if [ "$stored_kind" = "ip" ]; then
                RMSEND_PUBLIC_IP=$stored_host
            else
                RMSEND_DOMAIN=$stored_host
            fi
        fi
    fi
}

# ---------------------------------------------------------------------------
# TLS + Nginx
# ---------------------------------------------------------------------------
ensure_nginx_tools() {
    local need=""
    command -v nginx >/dev/null 2>&1 || need="$need nginx"
    command -v curl >/dev/null 2>&1 || need="$need curl"
    command -v openssl >/dev/null 2>&1 || need="$need openssl"
    if [ -n "$need" ]; then
        if command -v apt-get >/dev/null 2>&1; then
            info "安装依赖：$need"
            DEBIAN_FRONTEND=noninteractive apt-get update -y >&2 || return 1
            DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends $need >&2 || return 1
        else
            error "缺少依赖：$need，且未找到 apt-get，请手动安装后重试"
            return 1
        fi
    fi
    command -v nginx >/dev/null 2>&1 || { error "nginx 不可用"; return 1; }
    return 0
}

reload_nginx() {
    if systemctl is-active --quiet nginx; then
        systemctl reload nginx
    else
        systemctl start nginx
    fi
}

cert_valid_for_host() {
    local crt=$1 key=$2 host=$3 crt_pub="" key_pub=""
    [ -s "$crt" ] && [ -s "$key" ] || return 1
    command -v openssl >/dev/null 2>&1 || return 1
    openssl x509 -in "$crt" -noout -checkend 0 >/dev/null 2>&1 || return 1
    if [ "$TLS_HOST_KIND" = "ip" ]; then
        openssl x509 -in "$crt" -noout -checkip "$host" >/dev/null 2>&1 || return 1
    else
        openssl x509 -in "$crt" -noout -checkhost "$host" >/dev/null 2>&1 || return 1
    fi
    crt_pub=$(openssl x509 -in "$crt" -pubkey -noout 2>/dev/null | openssl pkey -pubin -outform der 2>/dev/null | openssl dgst -sha256 2>/dev/null | awk '{print $NF}')
    key_pub=$(openssl pkey -in "$key" -pubout -outform der 2>/dev/null | openssl dgst -sha256 2>/dev/null | awk '{print $NF}')
    [ -n "$crt_pub" ] && [ "$crt_pub" = "$key_pub" ]
}

find_or_install_acme() {
    local p=""
    if [ -n "${RMSEND_ACME_SH:-}" ]; then
        [ -x "$RMSEND_ACME_SH" ] || { error "RMSEND_ACME_SH 不存在或不可执行：$RMSEND_ACME_SH"; return 1; }
        ACME_BIN=$RMSEND_ACME_SH
        return 0
    fi
    if command -v acme.sh >/dev/null 2>&1; then
        ACME_BIN=$(command -v acme.sh)
        return 0
    fi
    for p in /root/.acme.sh/acme.sh "${HOME:-/root}/.acme.sh/acme.sh"; do
        if [ -x "$p" ]; then
            ACME_BIN=$p
            return 0
        fi
    done
    if [ "${RMSEND_AUTO_INSTALL_ACME:-1}" = "0" ]; then
        error "未找到 acme.sh；请先安装 acme.sh 或设置 RMSEND_ACME_SH=/path/acme.sh"
        return 1
    fi
    command -v curl >/dev/null 2>&1 || { error "未找到 acme.sh 且缺少 curl，无法自动安装"; return 1; }
    info "未找到 acme.sh，尝试通过官方脚本安装（https://get.acme.sh）..."
    curl -fsSL --connect-timeout 15 --max-time 60 https://get.acme.sh > "$TMP_DIR/get-acme.sh" || {
        error "下载 acme.sh 安装脚本失败；请手动安装 acme.sh 或设置 RMSEND_ACME_SH"
        return 1
    }
    sh "$TMP_DIR/get-acme.sh" >&2 || {
        error "acme.sh 自动安装失败；请手动安装后重试"
        return 1
    }
    for p in /root/.acme.sh/acme.sh "${HOME:-/root}/.acme.sh/acme.sh"; do
        if [ -x "$p" ]; then
            ACME_BIN=$p
            return 0
        fi
    done
    error "acme.sh 安装后仍未找到可执行文件"
    return 1
}

acme_run() {
    if [ -n "${RMSEND_ACME_HOME:-}" ]; then
        "$ACME_BIN" --home "$RMSEND_ACME_HOME" "$@"
    else
        "$ACME_BIN" "$@"
    fi
}

# Ensures port 80 serves /var/www/letsencrypt/.well-known/acme-challenge for TLS_HOST.
# Only writes a script-managed config; never overwrites foreign files.
ensure_acme_http_conf() {
    local target="$NGINX_CONF_DIR/rmsend-acme.conf" alt="$NGINX_CONF_DIR/rmsend-acme-managed-80.conf"
    local tmp old="$TMP_DIR/rmsend-acme.prev" had_old=0
    mkdir -p "$NGINX_CONF_DIR"
    if [ -f "$target" ] && ! grep -q '^# Managed by rmsend install.sh' "$target"; then
        target=$alt
    fi
    if [ -f "$target" ] && ! grep -q '^# Managed by rmsend install.sh' "$target"; then
        error "无法写入 ACME HTTP 验证配置：$target 已存在且非本脚本管理，拒绝覆盖"
        return 1
    fi
    if [ -f "$target" ]; then
        cp -p "$target" "$old"
        had_old=1
    fi
    tmp=$(mktemp "$NGINX_CONF_DIR/.rmsend-acme.conf.tmp.XXXXXX")
    cat > "$tmp" <<EOF
# Managed by rmsend install.sh
# HTTP-01 webroot for Let's Encrypt certificate issuance/renewal.
server {
    listen 80;
    server_name $TLS_HOST;
    location ^~ /.well-known/acme-challenge/ {
        root $ACME_WEBROOT;
        default_type text/plain;
        try_files \$uri =404;
    }
}
EOF
    chmod 644 "$tmp"
    mv -f "$tmp" "$target"
    if ! nginx -t >&2; then
        if [ "$had_old" = "1" ]; then cp -p "$old" "$target"; else rm -f "$target"; fi
        error "nginx -t 失败（ACME HTTP 配置未生效，已恢复）"
        return 1
    fi
    if ! reload_nginx >&2; then
        if [ "$had_old" = "1" ]; then cp -p "$old" "$target"; else rm -f "$target"; fi
        reload_nginx >&2 || true
        error "Nginx 重载失败（ACME HTTP 配置未生效，已恢复）"
        return 1
    fi
    return 0
}

probe_http01() {
    local probe="rmsend-probe-$$" body=""
    mkdir -p "$ACME_WEBROOT/.well-known/acme-challenge"
    chmod 755 "$ACME_WEBROOT" "$ACME_WEBROOT/.well-known" "$ACME_WEBROOT/.well-known/acme-challenge" 2>/dev/null || true
    printf 'ok' > "$ACME_WEBROOT/.well-known/acme-challenge/$probe"
    chmod 644 "$ACME_WEBROOT/.well-known/acme-challenge/$probe"
    if [ "${RMSEND_SKIP_HTTP01_PROBE:-0}" = "1" ]; then
        warn "已跳过 HTTP-01 自检（RMSEND_SKIP_HTTP01_PROBE=1）"
        rm -f "$ACME_WEBROOT/.well-known/acme-challenge/$probe"
        return 0
    fi
    body=$(fetch_url "http://$TLS_HOST/.well-known/acme-challenge/$probe" 2>/dev/null || true)
    rm -f "$ACME_WEBROOT/.well-known/acme-challenge/$probe"
    if [ "$body" != "ok" ]; then
        error "HTTP-01 自检失败：http://$TLS_HOST/.well-known/acme-challenge/ 未返回预期内容；请确认安全组/防火墙放行 TCP 80 且 Nginx 能读取 $ACME_WEBROOT"
        return 1
    fi
    return 0
}

write_nginx_tls() {
    local target="$NGINX_CONF_DIR/rmsend-tls.conf"
    local map_var="rmsend_connection_upgrade_${TLS_PORT}"
    local old="$TMP_DIR/rmsend-tls.prev" had_old=0 tmp
    mkdir -p "$NGINX_CONF_DIR"
    if [ -f "$target" ] && ! grep -q '^# Managed by rmsend install.sh' "$target"; then
        if grep -Eq "listen[[:space:]]+${TLS_PORT}[[:space:]]+ssl" "$target" \
            && grep -Eq "proxy_pass[[:space:]]+http://127\.0\.0\.1:${BACKEND_PORT}([;/]|$)" "$target"; then
            info "复用已有非托管 Nginx 配置 $target（未做任何修改）"
            NGINX_CONF_FILE=$target
            return 0
        fi
        error "已有非托管配置 $target（未包含本脚本标记）；为保护现有业务未覆盖，也无法复用（需监听 ${TLS_PORT} ssl 并反代到 127.0.0.1:${BACKEND_PORT}）。请手动调整或换 RMSEND_TLS_PORT/RMSEND_NGINX_CONF_DIR"
        return 1
    fi
    if [ -f "$target" ]; then
        cp -p "$target" "$old"
        had_old=1
    fi
    tmp=$(mktemp "$NGINX_CONF_DIR/.rmsend-tls.conf.tmp.XXXXXX")
    cat > "$tmp" <<EOF
# Managed by rmsend install.sh -- regenerated on install/upgrade; do not edit by hand.
# host: $TLS_HOST  backend: 127.0.0.1:$BACKEND_PORT  tls: $TLS_PORT
map \$http_upgrade \$$map_var {
    default upgrade;
    ''      close;
}

server {
    listen $TLS_PORT ssl;
    server_name $TLS_HOST;
    ssl_certificate     $TLS_CERT;
    ssl_certificate_key $TLS_KEY;
    ssl_protocols TLSv1.2 TLSv1.3;
    ssl_session_cache shared:rmsend_ssl:10m;
    ssl_session_timeout 1d;
    ssl_session_tickets off;

    client_max_body_size 0;
    proxy_http_version 1.1;
    proxy_set_header Host \$host;
    proxy_set_header X-Real-IP \$remote_addr;
    proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
    proxy_set_header X-Forwarded-Proto \$scheme;
    proxy_set_header Upgrade \$http_upgrade;
    proxy_set_header Connection \$$map_var;
    proxy_request_buffering off;
    proxy_buffering off;
    proxy_read_timeout 300s;
    proxy_send_timeout 300s;
    send_timeout 300s;

    location / {
        proxy_pass http://127.0.0.1:$BACKEND_PORT;
    }
}
EOF
    chmod 644 "$tmp"
    mv -f "$tmp" "$target"
    if ! nginx -t >&2; then
        if [ "$had_old" = "1" ]; then cp -p "$old" "$target"; else rm -f "$target"; fi
        nginx -t >&2 || true
        error "nginx -t 失败，已恢复原有 Nginx 配置"
        return 1
    fi
    if ! reload_nginx >&2; then
        if [ "$had_old" = "1" ]; then cp -p "$old" "$target"; else rm -f "$target"; fi
        reload_nginx >&2 || true
        error "Nginx 重载失败，已恢复原有 Nginx 配置"
        return 1
    fi
    NGINX_CONF_FILE=$target
    return 0
}

configure_public_tls() {
    local kind_name="IP 证书"
    [ "$TLS_HOST_KIND" = "ip" ] || kind_name="域名证书"
    if [ "$TLS_HOST_KIND" = "domain" ]; then
        if ! getent hosts "$TLS_HOST" >/dev/null 2>&1; then
            error "域名无法解析：$TLS_HOST；请先把域名 A/AAAA 记录指向本机公网 IP"
            return 1
        fi
    fi

    if cert_valid_for_host "$TLS_CERT" "$TLS_KEY" "$TLS_HOST"; then
        info "复用已有有效证书 $TLS_CERT（$kind_name，主机 $TLS_HOST）"
    else
        ensure_nginx_tools || { error "Nginx/依赖准备失败，无法配置 TLS"; return 1; }
        find_or_install_acme || { error "acme.sh 不可用，无法签发证书"; return 1; }

        mkdir -p "$ACME_WEBROOT/.well-known/acme-challenge"
        chmod 755 "$ACME_WEBROOT" "$ACME_WEBROOT/.well-known" "$ACME_WEBROOT/.well-known/acme-challenge" 2>/dev/null || true
        ensure_acme_http_conf || { error "ACME HTTP-01 配置失败"; return 1; }
        probe_http01 || { error "HTTP-01 公网验证不可达（若 NAT 回环受限可设 RMSEND_SKIP_HTTP01_PROBE=1 后重试）"; return 1; }

        info "使用 Let's Encrypt shortlived 配置签发 $kind_name：$TLS_HOST"
        if ! acme_run --issue --server letsencrypt -d "$TLS_HOST" -w "$ACME_WEBROOT" --certificate-profile shortlived --days 3 --force >&2; then
            error "acme.sh 签发失败（详见上方输出）；请确认 TCP 80 可达、$ACME_WEBROOT 可被 Nginx 读取、域名/IP 正确"
            return 1
        fi
        mkdir -p "$TLS_DIR"
        chmod 700 "$TLS_DIR"
        if ! acme_run --install-cert -d "$TLS_HOST" --ecc \
            --fullchain-file "$TLS_CERT" --key-file "$TLS_KEY" \
            --reloadcmd "nginx -t && systemctl reload nginx" >&2; then
            error "acme.sh --install-cert 失败"
            return 1
        fi
        chmod 644 "$TLS_CERT" 2>/dev/null || true
        chmod 600 "$TLS_KEY" 2>/dev/null || true
        if ! cert_valid_for_host "$TLS_CERT" "$TLS_KEY" "$TLS_HOST"; then
            error "证书安装后校验失败：$TLS_CERT / $TLS_KEY 未覆盖 $TLS_HOST、已过期、或与私钥不匹配"
            return 1
        fi
        info "证书签发并安装成功：$TLS_CERT（续期由 acme.sh cron + --reloadcmd 负责）"
    fi

    ensure_nginx_tools || { error "Nginx 不可用，无法写入 TLS 反向代理"; return 1; }
    write_nginx_tls || return 1
    set_env_var RMSEND_TLS_MODE nginx
    set_env_var RMSEND_NGINX_CONF_FILE "$NGINX_CONF_FILE"

    if ! wait_public_well_known "$PUBLIC_URL"; then
        error "公网入口自检失败：$PUBLIC_URL/.well-known/rmsend 不可达或证书不受信；请检查安全组是否放行 TCP $TLS_PORT"
        return 1
    fi
    info "公网 TLS 自检通过：$PUBLIC_URL/.well-known/rmsend"
    return 0
}

# ---------------------------------------------------------------------------
# Output
# ---------------------------------------------------------------------------
make_import_link() {
    local url=$1 code=${2:-} json encoded
    if [ -n "$code" ]; then
        json=$(printf '{"name":"Rmsend","serverUrl":"%s","serverToken":"","claimCode":"%s"}' "$url" "$code")
    else
        json=$(printf '{"name":"Rmsend","serverUrl":"%s","serverToken":""}' "$url")
    fi
    encoded=$(urlsafe_b64 "$json") || die "无法生成 base64url 导入串（缺少 base64/openssl）"
    [ -n "$encoded" ] || die "生成的导入串为空"
    printf 'rmsend://server?d=%s\n' "$encoded"
}

read_claim_code() {
    local f="$DATA_DIR/claim.code" code=""
    [ -f "$f" ] || return 1
    code=$(tr -d ' \r\n' < "$f")
    case "$code" in
        [0-9][0-9][0-9][0-9][0-9][0-9]) ;;
        *) return 1 ;;
    esac
    printf '%s' "$code"
}

# Bytes are generated locally; this only prints: address, state, link, next step.
print_access_summary() {
    local code="" link next
    read_state "http://127.0.0.1:$BACKEND_PORT" || die "读取本机 /.well-known/rmsend 失败，无法生成接入信息"
    if [ "$STATE_CLAIM" = "open" ]; then
        code=$(read_claim_code || true)
        [ -n "$code" ] || die "服务状态为待认领，但无法读取 $DATA_DIR/claim.code"
        link=$(make_import_link "$PUBLIC_URL" "$code")
        printf '%s\n' "$PUBLIC_URL"
        printf '待认领\n'
        printf '%s\n' "$link"
        printf '在手机 Rmsend 的添加服务器框里粘贴此链接，或只填服务器地址后完成认领。\n'
    else
        link=$(make_import_link "$PUBLIC_URL" "")
        printf '%s\n' "$PUBLIC_URL"
        printf '已认领\n'
        printf '%s\n' "$link"
        printf '在手机 Rmsend 的添加服务器框里粘贴此链接或只填服务器地址；新设备需由现有所有者设备批准。\n'
    fi
}

# ---------------------------------------------------------------------------
# upgrade / rollback
# ---------------------------------------------------------------------------
restore_from_backup() {
    local bak=$1
    [ -f "$bak/rmsend-server" ] && [ -f "$bak/.env" ] || { error "备份不完整：$bak"; return 1; }
    cp -p "$bak/rmsend-server" "$INSTALL_DIR/.rmsend-server.restore.$$" || return 1
    chmod 755 "$INSTALL_DIR/.rmsend-server.restore.$$" || return 1
    mv -f "$INSTALL_DIR/.rmsend-server.restore.$$" "$BIN_PATH" || return 1
    cp -p "$bak/.env" "$INSTALL_DIR/.env.restore.$$" || return 1
    chmod 600 "$INSTALL_DIR/.env.restore.$$" || return 1
    mv -f "$INSTALL_DIR/.env.restore.$$" "$ENV_FILE" || return 1
    if [ -f "$bak/unit.service" ]; then
        cp -p "$bak/unit.service" "/etc/systemd/system/.${SERVICE_NAME}.service.restore.$$" || return 1
        mv -f "/etc/systemd/system/.${SERVICE_NAME}.service.restore.$$" "$UNIT_PATH" || return 1
    fi
    systemctl daemon-reload || return 1
    systemctl restart "$SERVICE_NAME" || return 1
    return 0
}

do_upgrade() {
    [ -f "$ENV_FILE" ] || { error "未找到 $ENV_FILE，尚未安装，无法升级"; return 1; }
    [ -x "$BIN_PATH" ] || [ -f "$BIN_PATH" ] || { error "未找到已安装的二进制 $BIN_PATH"; return 1; }
    [ -n "$RESOLVED_BINARY" ] || { error "缺少待升级二进制"; return 1; }

    local old_port old_data key ts bak n rc=0 installed_same=0
    BACKEND_PORT=$(env_get SERVER_PORT || true)
    [ -n "$BACKEND_PORT" ] || { error "$ENV_FILE 缺少 SERVER_PORT"; return 1; }
    validate_port "$BACKEND_PORT" "现有 SERVER_PORT"
    old_data=$(env_get RMSEND_DATA_DIR || true)
    [ -n "$old_data" ] || old_data=/var/lib/rmsend
    DATA_DIR=$old_data

    key=$(env_get RMSEND_MASTER_KEY || true)
    if [ -n "$key" ]; then
        is_valid_hex64 "$key" || { error "$ENV_FILE 中的 RMSEND_MASTER_KEY 不是 64 位十六进制；拒绝覆盖或更换主密钥"; return 1; }
    else
        if [ -f "$DATA_DIR/master_key" ]; then
            key=$(tr -d ' \r\n' < "$DATA_DIR/master_key")
            is_valid_hex64 "$key" || { error "$DATA_DIR/master_key 内容不是 64 位十六进制；拒绝覆盖"; return 1; }
        else
            key=$(generate_master_key) || { error "无法生成 RMSEND_MASTER_KEY"; return 1; }
        fi
    fi

    # 1) Backup binary + .env + unit + database snapshot BEFORE any modification.
    ts=$(date +%Y%m%d-%H%M%S)
    bak="$BACKUP_ROOT/$ts"
    n=1
    while [ -e "$bak" ]; do bak="$BACKUP_ROOT/$ts-$n"; n=$((n + 1)); done
    mkdir -p "$BACKUP_ROOT"
    chmod 700 "$BACKUP_ROOT" 2>/dev/null || true
    mkdir -p "$bak/db"
    chmod 700 "$bak" "$bak/db" 2>/dev/null || true
    cp -p "$BIN_PATH" "$bak/rmsend-server" || { error "备份旧二进制失败，未做任何改动"; return 1; }
    cp -p "$ENV_FILE" "$bak/.env" || { error "备份 .env 失败，未做任何改动"; return 1; }
    chmod 600 "$bak/.env" 2>/dev/null || true
    if [ -f "$UNIT_PATH" ]; then
        cp -p "$UNIT_PATH" "$bak/unit.service" || { error "备份 systemd unit 失败，未做任何改动"; return 1; }
    fi

    info "已备份二进制与 .env 到 $bak"
    if [ -f "$DATA_DIR/control.db" ]; then
        info "备份控制面数据库（VACUUM INTO / control.db*）..."
        if ( set -a; . "$ENV_FILE"; set +a; "$BIN_PATH" backup "$DATA_DIR" ) > "$bak/db-backup.log" 2>&1; then
            local snap
            snap=$(tail -n 1 "$bak/db-backup.log" | tr -d '\r')
            if [ -n "$snap" ] && [ -f "$snap" ]; then
                cp -p "$snap" "$bak/control.db" || warn "复制数据库快照到备份目录失败（快照仍保留在 $snap）"
            fi
        else
            warn "现有二进制 backup 子命令不可用或执行失败，改用文件复制备份 control.db*"
            if [ -f "$bak/control.db" ]; then rm -f "$bak/control.db"; fi
        fi
        cp -p "$DATA_DIR"/control.db* "$bak/db/" 2>/dev/null || warn "复制 control.db* 到备份目录失败"
        chmod 600 "$bak"/db/* 2>/dev/null || true
        chmod 600 "$bak/db-backup.log" 2>/dev/null || true
    else
        info "未发现 $DATA_DIR/control.db，跳过数据库备份（首次启用控制面）"
    fi

    # 2) Fill missing config keys without touching existing ones.
    if [ -z "$(env_get RMSEND_MASTER_KEY || true)" ]; then set_env_var RMSEND_MASTER_KEY "$key"; fi
    [ -n "$(env_get RMSEND_DATA_DIR || true)" ] || set_env_var RMSEND_DATA_DIR "$DATA_DIR"
    [ -n "$(env_get RMSEND_CONTROL_PLANE_ENABLED || true)" ] || set_env_var RMSEND_CONTROL_PLANE_ENABLED true
    [ -n "$(env_get TRUSTED_PROXIES || true)" ] || set_env_var TRUSTED_PROXIES "127.0.0.1,::1"
    [ -n "$(env_get MAX_RELAY_FILE_BYTES || true)" ] || set_env_var MAX_RELAY_FILE_BYTES 52428800
    if [ -z "$(env_get RMSEND_PROBE_PORTS || true)" ]; then
        local pt=${RMSEND_TLS_PORT:-3443}
        if [ "$pt" = "443" ]; then set_env_var RMSEND_PROBE_PORTS "443"; else set_env_var RMSEND_PROBE_PORTS "$pt,443"; fi
    fi
    # Preserve resolved public entry/TLS metadata for pre-control-plane installs.
    if [ -z "$(env_get RMSEND_PUBLIC_URL || true)" ] && [ -n "${PUBLIC_URL:-}" ]; then
        set_env_var RMSEND_PUBLIC_URL "$PUBLIC_URL"
    fi
    if [ -z "$(env_get RMSEND_TLS_PORT || true)" ] && [ -n "${TLS_PORT:-}" ]; then
        set_env_var RMSEND_TLS_PORT "$TLS_PORT"
    fi
    if [ -z "$(env_get RMSEND_TLS_HOST || true)" ] && [ -n "${TLS_HOST:-}" ]; then
        set_env_var RMSEND_TLS_HOST "$TLS_HOST"
    fi
    if [ -z "$(env_get RMSEND_TLS_HOST_KIND || true)" ] && [ -n "${TLS_HOST_KIND:-}" ]; then
        set_env_var RMSEND_TLS_HOST_KIND "$TLS_HOST_KIND"
    fi

    # 3) Replace binary atomically (skip if source is the installed file itself).
    if [ "$RESOLVED_BINARY" != "$BIN_PATH" ] && [ "$(readlink -f "$RESOLVED_BINARY" 2>/dev/null || printf '%s' "$RESOLVED_BINARY")" != "$(readlink -f "$BIN_PATH" 2>/dev/null || printf '%s' "$BIN_PATH")" ]; then
        cp "$RESOLVED_BINARY" "$INSTALL_DIR/.rmsend-server.new.$$" || { error "复制新二进制失败，旧版本未受影响"; return 1; }
        chmod 755 "$INSTALL_DIR/.rmsend-server.new.$$"
        mv -f "$INSTALL_DIR/.rmsend-server.new.$$" "$BIN_PATH" || { error "替换二进制失败，旧版本未受影响"; return 1; }
    else
        installed_same=1
        info "待升级二进制与已安装文件相同，仅重启并校验服务"
    fi
    info "新二进制已就位：$BIN_PATH（sha256=$(sha256_of_file "$BIN_PATH")）"

    # 4) Refresh unit (backed up above) and restart.
    write_unit || { error "写入 systemd unit 失败，开始自动回滚"; rc=1; }
    if [ "$rc" -eq 0 ]; then
        if ! start_service; then
            error "systemctl restart $SERVICE_NAME 失败，开始自动回滚"
            rc=1
        fi
    fi
    if [ "$rc" -eq 0 ]; then
        if ! wait_health "http://127.0.0.1:$BACKEND_PORT" || ! wait_well_known "http://127.0.0.1:$BACKEND_PORT"; then
            error "升级后自检失败（/health 或 /.well-known/rmsend 未通过），开始自动回滚"
            rc=1
        fi
    fi

    if [ "$rc" -ne 0 ]; then
        print_last_logs
        warn "正在从 $bak 自动回滚..."
        if restore_from_backup "$bak"; then
            if wait_health "http://127.0.0.1:$BACKEND_PORT"; then
                error "升级失败，已自动回滚到升级前版本（$bak）"
            else
                error "升级失败；已恢复旧文件，但旧版本重启后 /health 仍未通过，请检查 journalctl -u $SERVICE_NAME -n 30 --no-pager"
            fi
        else
            error "自动回滚失败！备份位于 $bak，请手动恢复二进制与 .env 后执行 systemctl restart $SERVICE_NAME"
        fi
        return 1
    fi

    printf '%s\n' "$bak" > "$BACKUP_ROOT/.LATEST.tmp.$$"
    chmod 600 "$BACKUP_ROOT/.LATEST.tmp.$$"
    mv -f "$BACKUP_ROOT/.LATEST.tmp.$$" "$BACKUP_ROOT/LATEST"
    write_config_record || true
    info "升级完成，备份指针已更新：$BACKUP_ROOT/LATEST -> $bak"
    if [ "$installed_same" = "1" ]; then
        info "（本次仅重启校验，二进制未变）"
    fi
    return 0
}

cmd_upgrade() {
    prepare_tmp
    [ -f "$ENV_FILE" ] || die "未找到 $ENV_FILE，尚未安装，无法执行 upgrade"
    resolve_binary
    if ! do_upgrade; then
        exit 1
    fi
    populate_public_inputs_from_env
    # Public metadata may be missing on legacy installs; only print summary when known.
    BACKEND_PORT=$(env_get SERVER_PORT || printf '%s' "$BACKEND_PORT")
    if [ "$SKIP_TLS" = "1" ]; then
        warn "RMSEND_SKIP_TLS=1：跳过公网 TLS 验证（沿用 .env 或环境变量中的当前配置）。"
        print_access_summary
        exit 0
    fi
    if resolve_public_config 2>/dev/null; then
        print_access_summary
    fi
    exit 0
}

cmd_rollback() {
    local latest_file="$BACKUP_ROOT/LATEST" bak=""
    [ -f "$latest_file" ] || die "未找到 $latest_file；只能回滚由 upgrade 自动创建的备份"
    bak=$(tr -d '\r\n' < "$latest_file")
    case "$bak" in
        "$BACKUP_ROOT"/*) ;;
        *) die "$latest_file 内容异常（不在 $BACKUP_ROOT 下）：$bak" ;;
    esac
    [ -d "$bak" ] || die "备份目录不存在：$bak"
    [ -f "$bak/rmsend-server" ] && [ -f "$bak/.env" ] || die "备份不完整（缺少 rmsend-server 或 .env）：$bak"

    local port
    port=$(awk -F= 'index($0,"SERVER_PORT=")==1 {print $2; exit}' "$bak/.env" | tr -d '\r')
    [ -n "$port" ] || die "备份 .env 缺少 SERVER_PORT，无法自检"
    validate_port "$port" "备份中的 SERVER_PORT"

    info "从 $bak 恢复二进制、.env 与 systemd 配置..."
    restore_from_backup "$bak" || die "恢复文件或重启服务失败；备份位于 $bak"
    if wait_health "http://127.0.0.1:$port"; then
        printf '已回滚到备份：%s\n' "$bak"
        printf '服务健康检查通过（http://127.0.0.1:%s/health = ok）。\n' "$port"
        exit 0
    fi
    print_last_logs
    die "已恢复备份文件，但重启后健康检查未通过（http://127.0.0.1:$port/health）"
}

# ---------------------------------------------------------------------------
# install
# ---------------------------------------------------------------------------
install_binary_atomically() {
    local src=$1 tmp
    if [ -f "$BIN_PATH" ] && [ "$(readlink -f "$src" 2>/dev/null || printf '%s' "$src")" = "$(readlink -f "$BIN_PATH" 2>/dev/null || printf '%s' "$BIN_PATH")" ]; then
        chmod 755 "$BIN_PATH"
        return 0
    fi
    tmp="$INSTALL_DIR/.rmsend-server.new.$$"
    cp "$src" "$tmp" || die "复制二进制到 $INSTALL_DIR 失败"
    chmod 755 "$tmp"
    mv -f "$tmp" "$BIN_PATH" || die "安装二进制到 $BIN_PATH 失败"
}

cmd_install_fresh() {
    local key="" master_source="" probe
    # No side effects before validation completes.
    choose_backend_port
    resolve_public_config || exit 1

    if [ "$SKIP_TLS" = "1" ]; then
        TLS_MODE_VALUE=http-only
        warn "RMSEND_SKIP_TLS=1：仅完成本机 HTTP 部署与自检，未配置公网 TLS 与 Nginx 反向代理；客户端无法经此 HTTP 地址安全连接。"
    else
        TLS_MODE_VALUE=pending
    fi
    if [ -n "${RMSEND_PROBE_PORTS:-}" ]; then
        PROBE_PORTS_VALUE=$RMSEND_PROBE_PORTS
    elif [ "$TLS_PORT" = "443" ]; then
        PROBE_PORTS_VALUE=443
    else
        PROBE_PORTS_VALUE="$TLS_PORT,443"
    fi

    mkdir -p "$INSTALL_DIR"
    chmod 755 "$INSTALL_DIR" 2>/dev/null || true
    mkdir -p "$DATA_DIR"
    chmod 700 "$DATA_DIR"

    # Preserve existing binary just in case install is run after manual placement.
    if [ -f "$BIN_PATH" ]; then
        local pre="$BACKUP_ROOT/preinstall-$(date +%Y%m%d-%H%M%S)"
        mkdir -p "$pre"
        chmod 700 "$BACKUP_ROOT" "$pre" 2>/dev/null || true
        cp -p "$BIN_PATH" "$pre/rmsend-server" || true
        info "已备份安装目录中原有二进制到 $pre/rmsend-server"
    fi

    if [ -f "$DATA_DIR/master_key" ]; then
        master_source="master_key"
        key=$(tr -d ' \r\n' < "$DATA_DIR/master_key")
        is_valid_hex64 "$key" || die "$DATA_DIR/master_key 内容不是 64 位十六进制；拒绝覆盖已有密钥"
    else
        key=$(generate_master_key) || die "无法生成 RMSEND_MASTER_KEY（缺少 openssl 与 /dev/urandom）"
    fi

    write_env_fresh "$key" || die "写入 $ENV_FILE 失败"
    unset key
    info "已生成 $ENV_FILE（600）"
    if [ "$master_source" = "master_key" ]; then
        info "沿用已有 $DATA_DIR/master_key 对应的主密钥，未更换"
    fi

    install_binary_atomically "$RESOLVED_BINARY"
    info "二进制已安装：$BIN_PATH（架构 $ARCH，sha256=$(sha256_of_file "$BIN_PATH")）"

    write_unit || die "写入 systemd unit 失败"
    if ! start_service; then
        print_last_logs
        die "systemd 启动 $SERVICE_NAME 失败"
    fi
    if ! wait_health "http://127.0.0.1:$BACKEND_PORT"; then
        print_last_logs
        die "本机健康检查失败：http://127.0.0.1:$BACKEND_PORT/health 未返回 ok"
    fi
    if ! wait_well_known "http://127.0.0.1:$BACKEND_PORT"; then
        print_last_logs
        die "本机能力端点检查失败：http://127.0.0.1:$BACKEND_PORT/.well-known/rmsend 不可用或格式异常"
    fi
    info "本机自检通过：/health = ok，/.well-known/rmsend 可达"

    write_config_record || true

    if [ "$SKIP_TLS" = "1" ]; then
        set_env_var RMSEND_TLS_MODE http-only
        print_access_summary
        exit 0
    fi

    if ! configure_public_tls; then
        write_config_record || true
        error "本机 rmsend-server 已安装并运行（127.0.0.1:$BACKEND_PORT），但公网 TLS/反向代理未完成；修正上述问题后重新运行 install 即可（不会更换密钥或数据）"
        exit 1
    fi
    write_config_record || true
    print_access_summary
    exit 0
}

cmd_install() {
    prepare_tmp
    resolve_binary
    if [ -f "$ENV_FILE" ]; then
        info "检测到已安装（$ENV_FILE 已存在），按 upgrade 保护流程执行（先备份再替换）"
        populate_public_inputs_from_env
        resolve_public_config || exit 1
        if ! do_upgrade; then
            exit 1
        fi
        BACKEND_PORT=$(env_get SERVER_PORT)
        DATA_DIR=$(env_get RMSEND_DATA_DIR || printf '%s' "$DATA_DIR")
        if [ "$SKIP_TLS" = "1" ]; then
            warn "RMSEND_SKIP_TLS=1：已跳过公网 TLS/反向代理配置；未修改现有 Nginx 配置，也未验证公网入口。"
            print_access_summary
            exit 0
        fi
        if ! configure_public_tls; then
            write_config_record || true
            error "本机服务已升级并运行，但公网 TLS/反向代理未完成；修正上述问题后重新运行 install（不会更换密钥或数据）"
            exit 1
        fi
        write_config_record || true
        print_access_summary
        exit 0
    fi
    cmd_install_fresh
}

# ---------------------------------------------------------------------------
# status / show-config / reopen-claim / set-entry-url
# ---------------------------------------------------------------------------
cmd_status() {
    local active="inactive" health="failed" port=""
    port=$(env_get SERVER_PORT || true)
    [ -n "$port" ] || port=${RMSEND_PORT:-3000}
    active=$(systemctl is-active "$SERVICE_NAME" 2>/dev/null || true)
    [ -n "$active" ] || active=unknown
    if [ "$active" = "active" ] && [ "$(fetch_url "http://127.0.0.1:$port/health" 2>/dev/null || true)" = "ok" ]; then
        health="ok"
    fi
    printf '服务：%s（%s）\n' "$active" "$SERVICE_NAME"
    printf '本机健康：%s（http://127.0.0.1:%s/health）\n' "$health" "$port"
    if read_state "http://127.0.0.1:$port"; then
        printf '认领状态：%s（claim=%s）\n' "$([ "$STATE_CLAIM" = "open" ] && printf '待认领' || printf '已认领')" "$STATE_CLAIM"
        printf 'serverId：%s\n' "$STATE_SERVER_ID"
    else
        printf '认领状态：无法读取（/.well-known/rmsend 不可用）\n'
    fi
    printf '入口地址：%s\n' "$(env_get RMSEND_PUBLIC_URL || printf '(未配置)')"
    printf '后端端口：%s（实际监听：%s）\n' "$port" "$(port_listening "$port" && printf '是' || printf '否')"
    local tls_port tls_mode
    tls_port=$(env_get RMSEND_TLS_PORT || true)
    tls_mode=$(env_get RMSEND_TLS_MODE || true)
    printf 'TLS 端口：%s（模式：%s）\n' "${tls_port:-未配置}" "${tls_mode:-未配置}"
    if [ "$active" = "active" ] && [ "$health" = "ok" ]; then
        exit 0
    fi
    exit 1
}

cmd_show_config() {
    local key fp="(未设置)" url sid="" port tls_port tls_mode tls_host
    port=$(env_get SERVER_PORT || true)
    url=$(env_get RMSEND_PUBLIC_URL || true)
    tls_port=$(env_get RMSEND_TLS_PORT || true)
    tls_mode=$(env_get RMSEND_TLS_MODE || true)
    tls_host=$(env_get RMSEND_TLS_HOST || true)
    if read_state "http://127.0.0.1:${port:-3000}"; then sid=$STATE_SERVER_ID; fi
    key=$(env_get RMSEND_MASTER_KEY || true)
    if is_valid_hex64 "$key"; then
        fp=$(printf '%s' "$key" | sha256sum 2>/dev/null | cut -c1-8)
        [ -n "$fp" ] || fp="(无法计算)"
    fi
    unset key
    printf 'serverUrl=%s\n' "${url:-}"
    printf 'serverId=%s\n' "${sid:-}"
    printf 'backendPort=%s\n' "${port:-}"
    printf 'tlsPort=%s\n' "${tls_port:-}"
    printf 'tlsHost=%s\n' "${tls_host:-}"
    printf 'tlsMode=%s\n' "${tls_mode:-}"
    printf 'service=%s\n' "$SERVICE_NAME"
    printf 'masterKeyFingerprint=%s\n' "$fp"
    exit 0
}

load_env_for_cli() {
    [ -f "$ENV_FILE" ] || die "未找到 $ENV_FILE，尚未安装"
    [ -x "$BIN_PATH" ] || die "未找到已安装的二进制 $BIN_PATH"
    set -a
    # shellcheck disable=SC1090
    . "$ENV_FILE"
    set +a
}

cmd_reopen_claim() {
    local out code link pub port
    load_env_for_cli
    # CLI subcommand reads RMSEND_MASTER_KEY / RMSEND_DATA_DIR from the loaded env.
    DATA_DIR=$(env_get RMSEND_DATA_DIR || printf '%s' "$DATA_DIR")
    port=$(env_get SERVER_PORT || true)
    [ -n "$port" ] || port=3000
    out=$("$BIN_PATH" reclaim "$DATA_DIR") || die "reclaim 子命令执行失败"
    code=$(printf '%s\n' "$out" | sed -n 's/^claimCode=\([0-9][0-9][0-9][0-9][0-9][0-9]\)$/\1/p' | tail -n 1)
    [ -n "$code" ] || die "reclaim 成功但未解析到 claimCode"
    warn "此操作会撤销现有全部设备（active -> revoked），并重新开启认领窗口；原所有者的设备需要重新认领/批准。"
    pub=$(env_get RMSEND_PUBLIC_URL || true)
    [ -n "$pub" ] || pub="http://127.0.0.1:$port"
    link=$(make_import_link "$pub" "$code")
    # Confirm the control plane really is open now (best-effort; CLI already updated DB).
    if read_state "http://127.0.0.1:$port"; then
        [ "$STATE_CLAIM" = "open" ] || warn "CLI 已重置，但本机 /.well-known/rmsend 仍报告 claim=$STATE_CLAIM；请确认服务正在使用同一数据目录"
    else
        warn "无法从本机 /.well-known/rmsend 读取状态；若服务未重启，稍后重试 status"
    fi
    printf '警告：已撤销现有全部设备并重新开启认领窗口。\n'
    printf '认领码：%s\n' "$code"
    printf 'rmsend://server?d=%s\n' "${link#rmsend://server?d=}"
    printf '在手机 Rmsend 的添加服务器框里粘贴此链接，或只填服务器地址后完成认领。\n'
    exit 0
}

cmd_set_entry_url() {
    local new_url="${1:-}" norm local_state new_body new_sid
    [ -n "$new_url" ] || die "用法：sh $0 set-entry-url <https://地址[:端口]>"
    norm=$(printf '%s' "$new_url" | sed 's:/*$::')
    case "$norm" in
        https://*) ;;
        *) die "新入口地址必须以 https:// 开头：$new_url" ;;
    esac
    case "$norm" in
        *[[:space:]]*|*\?*|*#*) die "新入口地址不能包含空白、查询串或片段：$new_url" ;;
    esac
    load_env_for_cli
    local port bin
    port=$(env_get SERVER_PORT || true)
    [ -n "$port" ] || port=3000
    bin=$BIN_PATH

    read_state "http://127.0.0.1:$port" || die "无法读取本机能力端点，无法确认本机 serverId"
    local_state=$STATE_SERVER_ID
    [ -n "$local_state" ] || die "本机 /.well-known/rmsend 未返回 serverId"

    new_body=$(fetch_url "$norm/.well-known/rmsend" 2>/dev/null) || die "新入口不可达或 TLS 校验失败：$norm/.well-known/rmsend"
    new_sid=$(printf '%s' "$new_body" | json_string_field serverId 2>/dev/null || true)
    [ -n "$new_sid" ] || die "新入口未返回 serverId，可能不是 Rmsend 服务：$norm"
    if [ "$new_sid" != "$local_state" ]; then
        die "serverId 不一致（本机 $local_state，新入口 $new_sid）；拒绝写入，避免指向其他服务器"
    fi

    DATA_DIR=$(env_get RMSEND_DATA_DIR || printf '%s' "$DATA_DIR")
    "$bin" set-entry-url "$norm" "$DATA_DIR" || die "rmsend-server set-entry-url 执行失败"
    set_env_var RMSEND_PUBLIC_URL "$norm"
    write_config_record || true
    info "入口地址已更新为 $norm；在线 owner 设备会收到同步通知。"
    printf '%s\n' "$norm"
    exit 0
}

# ---------------------------------------------------------------------------
# main
# ---------------------------------------------------------------------------
main() {
    if [ "$#" -lt 1 ]; then
        usage >&2
        exit 2
    fi
    CMD=$1
    shift || true
    case "$CMD" in
        -h|--help|help)
            usage
            exit 0
            ;;
        install|upgrade|rollback|status|show-config|reopen-claim|set-entry-url) ;;
        *)
            error "未知子命令：$CMD"
            usage >&2
            exit 2
            ;;
    esac

    require_root "$CMD"
    require_systemd
    detect_arch

    case "$CMD" in
        install) cmd_install ;;
        upgrade) cmd_upgrade ;;
        rollback) cmd_rollback ;;
        status) cmd_status ;;
        show-config) cmd_show_config ;;
        reopen-claim) cmd_reopen_claim ;;
        set-entry-url) cmd_set_entry_url "$@" ;;
    esac
}

main "$@"
