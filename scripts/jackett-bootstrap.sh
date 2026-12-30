#!/usr/bin/env bash
# Register tracked Jackett indexers on the local Jackett instance.
# Jackett's admin config POST (api/v2.0/indexers/{id}/config) logs in and
# tests the tracker before it saves. Saved password fields are data-protected
# and only load on the instance that protected them. This script installs
# Indexers/*.json for definitions this Jackett still ships, skipping any
# indexer that is already configured and any file whose password is already
# protected. An unconfigured file is refreshed from the tracked source.
# Jackett is restarted so it loads those files, then vault-rendered plaintext
# passwords are posted so this instance re-protects them. A failed password
# post puts the captured file back and reloads it.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
DEFINITIONS_DIR="$SCRIPT_DIR/Jackett/Indexers"
LIVE_DIR="$SCRIPT_DIR/jackett/config/Jackett/Indexers"
JACKETT_URL="${JACKETT_URL:-http://127.0.0.1:9117}"
umask 077

source "$SCRIPT_DIR/lib/pirate-common.sh"

command -v bws >/dev/null 2>&1 || { log_error "bws CLI is required"; exit 1; }
command -v chezmoi >/dev/null 2>&1 || { log_error "chezmoi is required to render Jackett indexer credentials"; exit 1; }
command -v jq >/dev/null 2>&1 || { log_error "jq is required"; exit 1; }
command -v curl >/dev/null 2>&1 || { log_error "curl is required"; exit 1; }
command -v docker >/dev/null 2>&1 || { log_error "docker is required"; exit 1; }

# Refuse before any copy if the indexer files would push this host to 97%.
check_disk_headroom() {
  local target="$1" used avail projected
  read -r used avail < <(df -P "$target" | awk 'NR==2 {print $3, $4}')
  projected=$(( (used + 8192) * 100 / (used + avail) ))
  if [ "$projected" -ge 97 ]; then
    log_error "refusing Jackett restore: projected disk use is ${projected}% on $target"
    exit 1
  fi
}

load_bws_secrets || { log_error "could not load PIRATE_* secrets from BWS"; exit 1; }
: "${JACKETT_API_KEY:?PIRATE_JACKETT_API_KEY is required}"
: "${JACKETT_ADMIN_PASSWORD:?PIRATE_JACKETT_ADMIN_PASSWORD is required}"
export BWS_ACCESS_TOKEN
BWS_ACCESS_TOKEN="$(cat "$BWS_TOKEN_FILE")"

TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/pirate-jackett-bootstrap.XXXXXX")"
trap 'rm -rf -- "$TMP_DIR"' EXIT
mkdir -p "$TMP_DIR/rendered" "$TMP_DIR/api" "$TMP_DIR/disk"

if compgen -G "$SCRIPT_DIR/deploy/chezmoi/jackett/config/Jackett/Indexers/*.json.tmpl" >/dev/null; then
  mkdir -p "$TMP_DIR/rendered/jackett/config/Jackett/Indexers"
  chezmoi --source "$SCRIPT_DIR/deploy/chezmoi" --destination "$TMP_DIR/rendered" apply --include files -- "$TMP_DIR/rendered/jackett/config/Jackett/Indexers"
fi

check_disk_headroom /
mkdir -p "$LIVE_DIR"
check_disk_headroom "$LIVE_DIR"

if ! docker inspect -f '{{.State.Running}}' jackett 2>/dev/null | grep -qx true; then
  docker compose --project-directory "$SCRIPT_DIR" --profile arrs up -d --pull never --no-deps jackett >/dev/null
fi

wait_ready() {
  local _
  for _ in $(seq 1 60); do
    if curl --silent --fail --max-time 5 -o /dev/null "$JACKETT_URL/"; then
      return 0
    fi
    sleep 2
  done
  log_error "Jackett did not become ready"
  exit 1
}

list_ids() {
  local query="$1" dest="$2"
  curl --silent --fail --max-time 90 \
    "$JACKETT_URL/api/v2.0/indexers/all/results/torznab/api?apikey=${JACKETT_API_KEY}&t=indexers${query}" \
    -o "$TMP_DIR/indexers.xml"
  # An empty set makes grep exit 1. That is a valid result.
  grep -o 'indexer id="[^"]*"' "$TMP_DIR/indexers.xml" | cut -d'"' -f2 | sort -u > "$dest" || true
}

login_admin() {
  OUT="$TMP_DIR/login.body" python3 - <<'PY'
import os
import urllib.parse
password = os.environ["JACKETT_ADMIN_PASSWORD"]
open(os.environ["OUT"], "w").write("password=" + urllib.parse.quote(password, safe=""))
PY
  chmod 600 "$TMP_DIR/login.body"
  cat > "$TMP_DIR/login.conf" <<EOF
cookie-jar = "$TMP_DIR/cookies"
silent
show-error
request = "POST"
url = "$JACKETT_URL/UI/Dashboard"
header = "Content-Type: application/x-www-form-urlencoded"
data = "@$TMP_DIR/login.body"
EOF
  chmod 600 "$TMP_DIR/login.conf"
  curl --config "$TMP_DIR/login.conf" --max-time 30 -o /dev/null || true
  local code
  code="$(curl --silent --show-error --max-time 30 -b "$TMP_DIR/cookies" -c "$TMP_DIR/cookies" \
    -o /dev/null -w '%{http_code}' "$JACKETT_URL/api/v2.0/indexers?configured=true" || true)"
  [ "$code" = "200" ]
}

has_protected_password() {
  local id="$1"
  [ -s "$LIVE_DIR/$id.json" ] || return 1
  jq -e 'any(.[]; ((.name | ascii_downcase) == "password") and ((.value | type) == "string") and (.value | startswith("CfDJ8")))' \
    "$LIVE_DIR/$id.json" >/dev/null
}

install_disk() {
  local id="$1"
  chmod 600 "$TMP_DIR/disk/$id.json"
  cp "$TMP_DIR/disk/$id.json" "$LIVE_DIR/$id.json"
  chmod 600 "$LIVE_DIR/$id.json"
}

prepare_body() {
  local id="$1" src="$2"
  jq -e 'type == "array"' "$src" >/dev/null
  jq 'map(if ((.name | ascii_downcase) == "password") and ((.value | type) == "string") and .value != "" then .value = "" else . end)' \
    "$src" > "$TMP_DIR/disk/$id.json"
  if jq -e 'any(.[]; ((.name | ascii_downcase) == "password") and ((.value | type) == "string") and .value != "" and (.value | startswith("CfDJ8") | not))' "$src" >/dev/null; then
    cp "$src" "$TMP_DIR/api/$id.json"
    chmod 600 "$TMP_DIR/api/$id.json"
  fi
}

wait_ready
list_ids "&configured=true" "$TMP_DIR/before.txt"
list_ids "" "$TMP_DIR/catalog.txt"

shopt -s nullglob
reload=0
for file in "$DEFINITIONS_DIR"/*.json; do
  id="$(basename "$file" .json)"
  if grep -Fxq "$id" "$TMP_DIR/before.txt"; then
    continue
  fi
  if ! grep -Fxq "$id" "$TMP_DIR/catalog.txt"; then
    continue
  fi
  if has_protected_password "$id"; then
    reload=1
    continue
  fi
  src="$file"
  rendered="$TMP_DIR/rendered/jackett/config/Jackett/Indexers/$id.json"
  if [ -s "$rendered" ]; then
    src="$rendered"
  fi
  prepare_body "$id" "$src"
  # Configured indexers and protected passwords are skipped above.
  install_disk "$id"
  reload=1
done

if [ "$reload" -eq 1 ]; then
  docker restart jackett >/dev/null
  wait_ready
  reload=0
fi

credentials_failed=0
if compgen -G "$TMP_DIR/api/*.json" >/dev/null; then
  if ! login_admin; then
    log_warn "Jackett admin login failed; vault passwords were not posted"
    credentials_failed="$(find "$TMP_DIR/api" -maxdepth 1 -name '*.json' | wc -l | tr -d ' ')"
  else
    for body in "$TMP_DIR/api"/*.json; do
      id="$(basename "$body" .json)"
      status="$(curl --silent --show-error --max-time 180 -b "$TMP_DIR/cookies" -c "$TMP_DIR/cookies" \
        -o "$TMP_DIR/post-response.txt" -w '%{http_code}' \
        -H 'Content-Type: application/json' \
        -X POST "$JACKETT_URL/api/v2.0/indexers/$id/config" \
        --data-binary "@$body" || true)"
      protected=""
      if [ -s "$LIVE_DIR/$id.json" ]; then
        protected="$(jq -r '.[] | select((.name | ascii_downcase) == "password") | .value' "$LIVE_DIR/$id.json" | head -n 1)"
      fi
      case "$status" in
        2*)
          case "$protected" in
            CfDJ8*) ;;
            *)
              credentials_failed=$((credentials_failed + 1))
              log_warn "Jackett accepted $id but the saved password is not protected"
              [ -s "$TMP_DIR/disk/$id.json" ] && install_disk "$id"
              reload=1
              ;;
          esac
          ;;
        *)
          credentials_failed=$((credentials_failed + 1))
          log_warn "Jackett password apply failed for $id (HTTP ${status:-000})"
          # A failed apply marks the indexer unconfigured in memory and can
          # rewrite the file. Put the captured config back, then reload.
          [ -s "$TMP_DIR/disk/$id.json" ] && install_disk "$id"
          reload=1
          ;;
      esac
    done
  fi
fi

if [ "$reload" -eq 1 ]; then
  docker restart jackett >/dev/null
  wait_ready
fi

list_ids "&configured=true" "$TMP_DIR/after.txt"
added=0
skipped=0
failed=0
obsolete=0
obsolete_ids=""
for file in "$DEFINITIONS_DIR"/*.json; do
  id="$(basename "$file" .json)"
  if grep -Fxq "$id" "$TMP_DIR/before.txt"; then
    skipped=$((skipped + 1))
  elif ! grep -Fxq "$id" "$TMP_DIR/catalog.txt"; then
    obsolete=$((obsolete + 1))
    obsolete_ids="${obsolete_ids} ${id}"
  elif grep -Fxq "$id" "$TMP_DIR/after.txt"; then
    added=$((added + 1))
  else
    failed=$((failed + 1))
    log_warn "Jackett indexer not configured after restore: $id"
  fi
done

if [ "$obsolete" -gt 0 ]; then
  log_warn "Jackett no longer ships:${obsolete_ids}"
fi
final_count="$(wc -l < "$TMP_DIR/after.txt" | tr -d ' ')"
log_ok "Jackett bootstrap complete: total=$final_count added=$added skipped=$skipped failed=$failed obsolete=$obsolete credentials_failed=$credentials_failed"
[ "$failed" -eq 0 ]
