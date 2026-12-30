#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
CONFIG_DIR="$SCRIPT_DIR/prowlarr/config"
DEFINITIONS_DIR="$CONFIG_DIR/Definitions"
INDEXERS_DIR="$CONFIG_DIR/indexers"
umask 077

source "$SCRIPT_DIR/lib/pirate-common.sh"

command -v bws >/dev/null 2>&1 || { log_error "bws CLI is required"; exit 1; }
command -v chezmoi >/dev/null 2>&1 || { log_error "chezmoi is required to render Prowlarr indexer credentials"; exit 1; }
command -v jq >/dev/null 2>&1 || { log_error "jq is required"; exit 1; }
command -v curl >/dev/null 2>&1 || { log_error "curl is required"; exit 1; }

load_bws_secrets || { log_error "could not load PIRATE_* secrets from BWS"; exit 1; }
: "${PROWLARR_API_KEY:?PIRATE_PROWLARR_API_KEY is required}"

mkdir -p "$DEFINITIONS_DIR" "$INDEXERS_DIR"
TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/pirate-prowlarr-bootstrap.XXXXXX")"
trap 'rm -rf -- "$TMP_DIR"; find "$INDEXERS_DIR" -maxdepth 1 -type f -name "*.json" -delete' EXIT

cp -a "$SCRIPT_DIR/prowlarr/data/Definitions/." "$DEFINITIONS_DIR/"

# The private instance resources are chezmoi templates. They are rendered
# only for this run and removed by the EXIT trap; no provider credential is
# persisted in the repository or in a long-lived config file.
# Scope the apply to prowlarr/. This source also contains Jackett templates,
# and applying those would replace saved Jackett configs, including a
# protected RuTracker password, without Jackett's skip checks or password POST.
chezmoi --source "$SCRIPT_DIR/deploy/chezmoi" --destination "$SCRIPT_DIR" apply --include files -- "$SCRIPT_DIR/prowlarr"
chmod 700 "$INDEXERS_DIR"
find "$INDEXERS_DIR" -maxdepth 1 -type f -name '*.json' -exec chmod 600 {} +

printf 'header = "X-Api-Key: %s"\nheader = "Content-Type: application/json"\n' \
  "$PROWLARR_API_KEY" > "$TMP_DIR/curl.conf"
chmod 600 "$TMP_DIR/curl.conf"

docker compose --profile arrs up -d prowlarr >/dev/null
for _ in $(seq 1 60); do
  if curl --config "$TMP_DIR/curl.conf" --silent --fail \
    http://127.0.0.1:9696/api/v1/system/status > "$TMP_DIR/status.json"; then
    break
  fi
  sleep 2
done
[ -s "$TMP_DIR/status.json" ] || { log_error "Prowlarr API did not become ready"; exit 1; }

curl --config "$TMP_DIR/curl.conf" --silent --fail \
  http://127.0.0.1:9696/api/v1/indexer > "$TMP_DIR/existing.json"

registered=0
skipped=0
failed=0

register_indexer() {
  local body="$1" name status
  name="$(jq -r '.name' <<< "$body")"
  if jq -e --arg name "$name" '.[] | select(.name == $name)' "$TMP_DIR/existing.json" >/dev/null; then
    skipped=$((skipped + 1))
    return 0
  fi

  status="$(curl --config "$TMP_DIR/curl.conf" --silent --show-error \
    --max-time 180 -o "$TMP_DIR/response.json" -w '%{http_code}' \
    -X POST http://127.0.0.1:9696/api/v1/indexer --data "$body" || true)"
  case "$status" in
    2*)
      registered=$((registered + 1))
      jq --argjson item "$(< "$TMP_DIR/response.json")" '. + [$item]' \
        "$TMP_DIR/existing.json" > "$TMP_DIR/existing.next.json"
      mv "$TMP_DIR/existing.next.json" "$TMP_DIR/existing.json"
      ;;
    *)
      failed=$((failed + 1))
      log_warn "Prowlarr registration failed for $name (HTTP ${status:-000})"
      ;;
  esac
}

while IFS= read -r body; do
  register_indexer "$body"
done < <(jq -c '.[]' "$SCRIPT_DIR/prowlarr/indexers/public.json")

for file in "$INDEXERS_DIR"/*.json; do
  [ -e "$file" ] || continue
  while IFS= read -r body; do
    register_indexer "$body"
  done < <(jq -c '.[]' "$file")
done

final_count="$(jq 'length' "$TMP_DIR/existing.json")"
log_ok "Prowlarr bootstrap complete: total=$final_count registered=$registered skipped=$skipped failed=$failed"
[ "$failed" -eq 0 ]
