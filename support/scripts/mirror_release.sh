#!/usr/bin/env bash
set -euo pipefail

# Syncs repository branch/tags (and optional Release assets) to Gitee and/or GitCode.
# Safely skips any target whose secrets are not configured.
#
# Optional env vars:
#   GITEE_TOKEN, GITEE_REPO (owner/repo), GITEE_USER (defaults to owner)
#   GITCODE_TOKEN, GITCODE_REPO (owner/repo)
#   TAG_NAME (e.g. v2.0.3), ASSETS_DIR (e.g. dist)

TAG_NAME="${TAG_NAME:-}"
ASSETS_DIR="${ASSETS_DIR:-}"

urlencode() {
  python3 -c 'import sys, urllib.parse; print(urllib.parse.quote(sys.argv[1], safe=""))' "$1"
}

sync_git_remote() {
  local name="$1"
  local remote_url="$2"
  local branch="${3:-main}"

  echo "[$name] Syncing branch '$branch' and tags..."
  git push --force "$remote_url" "HEAD:refs/heads/$branch"
  git push --force --tags "$remote_url"
}

sync_gitee_release() {
  local token="$1"
  local repo="$2"
  local tag="$3"
  local assets_dir="$4"
  local api="https://gitee.com/api/v5"
  local enc_token
  enc_token="$(urlencode "$token")"

  local release_json release_id
  release_json="$(curl -fsS "${api}/repos/${repo}/releases/tags/${tag}?access_token=${enc_token}" || true)"
  release_id="$(echo "$release_json" | jq -r '.id // empty' 2>/dev/null || true)"

  if [[ -z "$release_id" ]]; then
    echo "[Gitee] Creating release $tag..."
    local body_payload
    body_payload="$(jq -n \
      --arg token "$token" \
      --arg tag "$tag" \
      --arg name "Rmsend $tag" \
      --arg body "Mirrored release from GitHub tag $tag." \
      '{access_token: $token, tag_name: $tag, name: $name, body: $body, target_commitish: "main"}')"
    release_json="$(curl -fsS -X POST -H 'Content-Type: application/json' \
      -d "$body_payload" \
      "${api}/repos/${repo}/releases")"
    release_id="$(echo "$release_json" | jq -r '.id // empty')"
  fi

  if [[ -z "$release_id" ]]; then
    echo "[Gitee] Failed to resolve release id for $tag" >&2
    return 1
  fi

  local existing_names
  existing_names="$(curl -fsS "${api}/repos/${repo}/releases/${release_id}/attach_files?access_token=${enc_token}" | jq -r '.[].name // empty' || true)"

  while IFS= read -r file; do
    [[ -f "$file" ]] || continue
    local base size_bytes resp http_code body
    base="$(basename "$file")"
    size_bytes="$(wc -c <"$file" | tr -d ' ')"
    if grep -Fxq "$base" <<<"$existing_names"; then
      echo "[Gitee] Skipping existing asset: $base"
      continue
    fi
    echo "[Gitee] Uploading asset: $base (${size_bytes} bytes)"
    resp="$(curl --http1.1 --connect-timeout 20 --max-time 300 --retry 2 --retry-delay 5 -sS \
      -w '\n__HTTP_STATUS__:%{http_code}' \
      -X POST \
      -F "access_token=${token}" \
      -F "file=@${file}" \
      "${api}/repos/${repo}/releases/${release_id}/attach_files" || true)"
    http_code="$(echo "$resp" | sed -n 's/^__HTTP_STATUS__://p' | tail -n1)"
    body="$(echo "$resp" | sed '/^__HTTP_STATUS__:/d' | head -c 400)"
    if [[ "$http_code" =~ ^2[0-9][0-9]$ ]]; then
      echo "[Gitee] Uploaded $base (HTTP $http_code)"
    else
      echo "[Gitee] Warning: failed to upload $base (HTTP ${http_code:-curl_error}): ${body}" >&2
    fi
  done < <(find "$assets_dir" -maxdepth 1 -type f -printf '%s\t%p\n' | sort -n | cut -f2-)
}

sync_gitcode_release() {
  local token="$1"
  local repo="$2"
  local tag="$3"
  local assets_dir="$4"
  local api="https://api.gitcode.com/api/v5"

  local release_json existing_assets
  release_json="$(curl -fsS -H "PRIVATE-TOKEN: ${token}" \
    "${api}/repos/${repo}/releases/tags/${tag}" || true)"
  local release_tag
  release_tag="$(echo "$release_json" | jq -r '.tag_name // empty' 2>/dev/null || true)"

  if [[ -z "$release_tag" ]]; then
    echo "[GitCode] Creating release $tag..."
    local body_payload
    body_payload="$(jq -n \
      --arg tag "$tag" \
      --arg name "Rmsend $tag" \
      --arg body "Mirrored release from GitHub tag $tag." \
      '{tag_name: $tag, name: $name, body: $body, target_commitish: "main"}')"
    release_json="$(curl -fsS -X POST \
      -H "PRIVATE-TOKEN: ${token}" \
      -H 'Content-Type: application/json' \
      -d "$body_payload" \
      "${api}/repos/${repo}/releases")"
  fi

  existing_assets="$(echo "$release_json" | jq -r '.assets[]?.name // empty' 2>/dev/null || true)"

  while IFS= read -r file; do
    [[ -f "$file" ]] || continue
    local base size_bytes resp http_code body
    base="$(basename "$file")"
    size_bytes="$(wc -c <"$file" | tr -d ' ')"
    if grep -Fxq "$base" <<<"$existing_assets"; then
      echo "[GitCode] Skipping existing asset: $base"
      continue
    fi
    echo "[GitCode] Uploading asset: $base (${size_bytes} bytes)"
    resp="$(curl --http1.1 --connect-timeout 20 --max-time 300 --retry 2 --retry-delay 5 -sS \
      -w '\n__HTTP_STATUS__:%{http_code}' \
      -X POST \
      -H "PRIVATE-TOKEN: ${token}" \
      -F "file=@${file}" \
      "${api}/repos/${repo}/releases/${tag}/attach_files" || true)"
    http_code="$(echo "$resp" | sed -n 's/^__HTTP_STATUS__://p' | tail -n1)"
    body="$(echo "$resp" | sed '/^__HTTP_STATUS__:/d' | head -c 400)"
    if [[ "$http_code" =~ ^2[0-9][0-9]$ ]]; then
      echo "[GitCode] Uploaded $base (HTTP $http_code)"
    else
      echo "[GitCode] Warning: failed to upload $base (HTTP ${http_code:-curl_error}): ${body}" >&2
    fi
  done < <(find "$assets_dir" -maxdepth 1 -type f -printf '%s\t%p\n' | sort -n | cut -f2-)
}

any_configured=0

if [[ -n "${GITEE_TOKEN:-}" && -n "${GITEE_REPO:-}" ]]; then
  any_configured=1
  GITEE_USER="${GITEE_USER:-${GITEE_REPO%%/*}}"
  enc_user="$(urlencode "$GITEE_USER")"
  enc_pass="$(urlencode "$GITEE_TOKEN")"
  sync_git_remote "Gitee" "https://${enc_user}:${enc_pass}@gitee.com/${GITEE_REPO}.git" "main"
  if [[ -n "$TAG_NAME" && -n "$ASSETS_DIR" && -d "$ASSETS_DIR" ]]; then
    sync_gitee_release "$GITEE_TOKEN" "$GITEE_REPO" "$TAG_NAME" "$ASSETS_DIR"
  fi
else
  echo "[Gitee] Skipped: GITEE_TOKEN or GITEE_REPO secret not set."
fi

if [[ -n "${GITCODE_TOKEN:-}" && -n "${GITCODE_REPO:-}" ]]; then
  any_configured=1
  enc_pass="$(urlencode "$GITCODE_TOKEN")"
  sync_git_remote "GitCode" "https://oauth2:${enc_pass}@gitcode.com/${GITCODE_REPO}.git" "main"
  if [[ -n "$TAG_NAME" && -n "$ASSETS_DIR" && -d "$ASSETS_DIR" ]]; then
    sync_gitcode_release "$GITCODE_TOKEN" "$GITCODE_REPO" "$TAG_NAME" "$ASSETS_DIR"
  fi
else
  echo "[GitCode] Skipped: GITCODE_TOKEN or GITCODE_REPO secret not set."
fi

if [[ "$any_configured" -eq 0 ]]; then
  echo "No China mirror target configured yet. Configure GITEE_TOKEN/GITEE_REPO or GITCODE_TOKEN/GITCODE_REPO in GitHub Secrets to enable automatic syncing."
fi
