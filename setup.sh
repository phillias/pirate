#!/usr/bin/env bash
# shellcheck disable=SC1003,SC2016,SC2086
set -euo pipefail
shopt -s extglob

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
cd "$SCRIPT_DIR"

source "$SCRIPT_DIR/lib/pirate-common.sh"

SHELF_STAGE="shelfmark/.config-stage"
trap 'rm -rf -- "$SHELF_STAGE" decypharr/data/config.json.template jackett/config/Jackett/ServerConfig.json.template warp/conf.json.template' EXIT

# Env vars sourced exclusively from the BWS vault overlay — they must never
# appear as plaintext in .env.  bws_overlay() already overrides at render
# time (vault wins), so a stale plaintext copy is functionally inert but a
# security-hygiene risk (accidental commit, rotation confusion).
# check_bws_only_vars() below enforces this deterministically.
BWS_ONLY_VARS=(
  DATABASE_USERNAME
  DATABASE_PASSWORD
  SHADOWSOCKS_PASSWORD
  WIREGUARD_PRIVATE_KEY
  HTTP_CONTROL_SERVER_AUTH
  SHELFMARK_FLASK_SECRET
  SHELFMARK_ADMIN_USERNAME
  SHELFMARK_ADMIN_PASSWORD
  QBITTORRENT_USERNAME
  QBITTORRENT_PASSWORD
  TORBOX_API_KEY
  NZBNOOB_API_KEY
  SCENENZBS_API_KEY
  MIATRIX_API_KEY
  JACKETT_API_KEY
  NZBHYDRA2_API_KEY
  PROWLARR_API_KEY
  JACKETT_ADMIN_USERNAME
  JACKETT_ADMIN_PASSWORD
  JACKETT_INSTANCE_ID
  JACKETT_OMDB_KEY
  PROWLARR_ADMIN_USERNAME
  PROWLARR_ADMIN_PASSWORD
  NZBHYDRA2_ADMIN_USERNAME
  NZBHYDRA2_ADMIN_PASSWORD
  GRIMMORY_ADMIN_USERNAME
  GRIMMORY_ADMIN_PASSWORD
  CAPTAIN_EMAIL
  CAPTAIN_NAME
  WARP_OWN_PUBLIC_KEY
  WARP_REGISTRATION_ID
  WARP_ACCOUNT_ID
  WARP_ACCOUNT_LICENSE
  STORYTELLER_SECRET_KEY
  AIOS_SECRET_KEY
  AIOS_ADDON_PASSWORD
  RESTIC_REPOSITORY
  RESTIC_PASSWORD
  AWS_ACCESS_KEY_ID
  AWS_SECRET_ACCESS_KEY
)

# Compose interpolates these from .env, so they are always written (vault
# values included) and are exempt from the BWS-only plaintext check below.
COMPOSE_ENV_VARS="COMPOSE_PROJECT_NAME PUID PGID TZ DATABASE_USERNAME DATABASE_PASSWORD SHADOWSOCKS_PASSWORD WIREGUARD_PRIVATE_KEY HTTP_CONTROL_SERVER_AUTH GDRIVE_PHILLIAS_PATH AIOS_SECRET_KEY AIOS_ADDON_PASSWORD AIOS_DATABASE_DRIVER AIOS_DATABASE_URI AIOS_REDIS_URI"

decode_dotenv_double() {
  local input="$1" output="" i c next
  for ((i = 0; i < ${#input}; i++)); do
    c="${input:i:1}"
    if [[ "$c" == \\ && $((i + 1)) -lt ${#input} ]]; then
      next="${input:i+1:1}"
      case "$next" in
        n) output+=$'\n' ;;
        r) output+=$'\r' ;;
        t) output+=$'\t' ;;
        \\) output+='\\' ;;
        \" ) output+='"' ;;
        \$ ) output+=$'\001' ;;
        *) output+="$c"; continue ;;
      esac
      i=$((i + 1))
    else
      output+="$c"
    fi
  done
  DOTENV_DECODED="$output"
}

load_dotenv() {
  local line name value quote
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in
      ''|'#'*) continue ;;
    esac
    case "$line" in
      export\ *) line="${line#export }" ;;
    esac
    name="${line%%=*}"
    value="${line#*=}"
    name="${name##+([[:space:]])}"
    name="${name%%+([[:space:]])}"
    [[ "$name" =~ ^[a-zA-Z_][a-zA-Z0-9_]*$ ]] || continue
    [[ -v "$name" ]] && continue
    value="${value##+([[:space:]])}"
    if [[ "$value" =~ ^\"(.*)\"[[:space:]]*(#.*)?$ ]]; then
      quote=double
      value="${BASH_REMATCH[1]}"
      decode_dotenv_double "$value"
      value="$DOTENV_DECODED"
    elif [[ "$value" =~ ^\'(.*)\'[[:space:]]*(#.*)?$ ]]; then
      quote=single
      value="${BASH_REMATCH[1]}"
    else
      quote=unquoted
      value="${value%%[[:space:]]#*}"
    fi
    if [[ "$quote" != single ]]; then
      value="${value//\$\$/$'\001'}"
      while [[ "$value" =~ (.*)(\$\{([a-zA-Z_][a-zA-Z0-9_]*)\}|\$([a-zA-Z_][a-zA-Z0-9_]*))(.*) ]]; do
        local ref="${BASH_REMATCH[3]:-${BASH_REMATCH[4]}}"
        value="${BASH_REMATCH[1]}${!ref-}${BASH_REMATCH[5]}"
      done
      value="${value//$'\001'/\$}"
    fi
    export "$name=$value"
  done < "$1"
}

if [ -f .env ]; then
  set -a
  load_dotenv .env
  set +a
  echo "📦 Sourced: .env"
else
  echo "⚠️  No .env found, relying on BWS overlay only"
fi

BWS_APPLIED=" "
bws_overlay() {
  local fetched=0 k v name
  if command -v bws >/dev/null 2>&1 && command -v jq >/dev/null 2>&1 && [ -r "$BWS_TOKEN_FILE" ]; then
    if ! while IFS= read -r -d '' k && IFS= read -r -d '' v; do
      name="${k#"$BWS_SECRET_PREFIX"}"
      [[ "$k" == "$BWS_SECRET_PREFIX"* && "$name" =~ ^[a-zA-Z_][a-zA-Z0-9_]*$ ]] || continue
      [[ "$name" == COMPOSE_PROJECT_NAME && -v COMPOSE_PROJECT_NAME ]] && continue
      export "$name=$v"
      BWS_APPLIED+="$name "
      fetched=$((fetched + 1))
    done < <(BWS_ACCESS_TOKEN="$(cat "$BWS_TOKEN_FILE")" bws secret list "$BWS_PROJECT_ID" -o json 2>/dev/null | jq -j --arg pfx "$BWS_SECRET_PREFIX" '.[] | select(.key | startswith($pfx)) | .key, "\u0000", .value, "\u0000"'); then
      echo "   ⚠️  BWS fetch failed (token revoked? network?)"
    fi
    echo "   → BWS overlay: $fetched secret(s) applied from ${BWS_SECRET_PREFIX}*"
    [ "$fetched" -gt 0 ] && return 0
  else
    echo "   ⚠️  BWS unavailable; using existing plaintext configuration"
  fi
  if [ -z "${SHADOWSOCKS_PASSWORD:-}" ] && [ -z "${DATABASE_PASSWORD:-}" ] && [ -z "${PROWLARR_API_KEY:-}" ]; then
    echo "❌ No BWS secrets and no plaintext secrets. Refusing to render secretless config."
    exit 1
  fi
  echo "   ⚠️  Continuing on plaintext secrets."
}

missing_vars() {
  local names="$1" name missing=""
  for name in $names; do
    [ -n "${!name:-}" ] || missing="$missing $name"
  done
  printf '%s' "${missing# }"
}

envsubst_shell() {
  local template="$1" target="$2" names="$3" tmp name
  tmp="$(mktemp "${target}.tmp.XXXXXX")"
  (
    for name in $names; do
      local escaped
      escaped="$( { printf '%s' "${!name}" | sed "s/'/'\\''/g"; printf '\001'; } )"
      escaped="${escaped%$'\001'}"
      export "$name=$escaped"
    done
    envsubst "$(printf '${%s} ' $names)" < "$template" > "$tmp"
  )
  mv "$tmp" "$target"
}

envsubst_dotenv() {
  local template="$1" target="$2" names="$3" tmp name
  tmp="$(mktemp "${target}.tmp.XXXXXX")"
  (
    for name in $names; do
      local escaped
      escaped="$( { printf '%s' "${!name}" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g' -e 's/\$/$$/g'; printf '\001'; } )"
      escaped="${escaped%$'\001'}"
      export "$name=$escaped"
    done
    envsubst "$(printf '${%s} ' $names)" < "$template" > "$tmp"
  )
  mv "$tmp" "$target"
}

envsubst_raw() {
  local template="$1" target="$2" names="$3" tmp name
  tmp="$(mktemp "${target}.tmp.XXXXXX")"
  (
    for name in $names; do
      export "$name=${!name}"
    done
    envsubst "$(printf '${%s} ' $names)" < "$template" > "$tmp"
  )
  mv "$tmp" "$target"
}

ERRORS=0
render_shell() {
  local template="$1" target="$2" mode="$3" names="$4"
  envsubst_shell "$template" "$target" "$names"
  chmod "$mode" "$target"
  echo "   → $target"
}

render_dotenv() {
  local template="$1" target="$2" mode="$3" names="$4"
  envsubst_dotenv "$template" "$target" "$names"
  chmod "$mode" "$target"
  echo "   → $target"
}

render_raw() {
  local template="$1" target="$2" mode="$3" names="$4"
  envsubst_raw "$template" "$target" "$names"
  chmod "$mode" "$target"
  echo "   → $target"
}

render_json() {
  local target="$1" mode="$2" names="$3" filter="$4" tmp
  tmp="$(mktemp "${target}.tmp.XXXXXX")"
  jq "$filter" "$target.template" > "$tmp"
  mv "$tmp" "$target"
  chmod "$mode" "$target"
  echo "   → $target"
}

render_flask_secret() {
  local target="$1" tmp
  tmp="$(mktemp "${target}.tmp.XXXXXX")"
  printf '%s' "$SHELFMARK_FLASK_SECRET" | base64 --decode > "$tmp"
  mv "$tmp" "$target"
  chmod 640 "$target"
  echo "   → $target"
}

render_nzbhydra() {
  local target="$1" tmp escaped_username escaped_password escaped_api_key escaped_torbox escaped_nzbnoob escaped_scene escaped_miatrix
  tmp="$(mktemp "${target}.tmp.XXXXXX")"
  escaped_username="$(printf '%s' "$NZBHYDRA2_ADMIN_USERNAME" | jq -Rs .)"
  escaped_password="$(printf '%s' "$NZBHYDRA2_ADMIN_PASSWORD" | jq -Rs .)"
  escaped_api_key="$(printf '%s' "$NZBHYDRA2_API_KEY" | jq -Rs .)"
  escaped_torbox="$(printf '%s' "$TORBOX_API_KEY" | jq -Rs .)"
  escaped_nzbnoob="$(printf '%s' "$NZBNOOB_API_KEY" | jq -Rs .)"
  escaped_scene="$(printf '%s' "$SCENENZBS_API_KEY" | jq -Rs .)"
  escaped_miatrix="$(printf '%s' "$MIATRIX_API_KEY" | jq -Rs .)"
  NZBHYDRA2_ADMIN_USERNAME="$escaped_username" NZBHYDRA2_ADMIN_PASSWORD="$escaped_password" NZBHYDRA2_API_KEY="$escaped_api_key" TORBOX_API_KEY="$escaped_torbox" NZBNOOB_API_KEY="$escaped_nzbnoob" SCENENZBS_API_KEY="$escaped_scene" MIATRIX_API_KEY="$escaped_miatrix" envsubst '${NZBHYDRA2_ADMIN_USERNAME} ${NZBHYDRA2_ADMIN_PASSWORD} ${NZBHYDRA2_API_KEY} ${TORBOX_API_KEY} ${NZBNOOB_API_KEY} ${SCENENZBS_API_KEY} ${MIATRIX_API_KEY}' < templates/nzbhydra2/nzbhydra.yml > "$tmp"
  mv "$tmp" "$target"
  chmod 640 "$target"
  echo "   → $target"
}

# ── Idempotency: render modes ──────────────────────────────────
# init          — default; skip full-render of app-managed configs that exist
# refresh-secrets — patch only secret fields in-place in existing app-managed configs
# force         — unconditional full-render (original behavior)
RENDER_MODE="init"
RESTORE_PROWLARR=false
RESTORE_JACKETT=false
for arg in "$@"; do
  case "$arg" in
    --refresh-secrets) RENDER_MODE="refresh-secrets" ;;
    --force) RENDER_MODE="force" ;;
    --restore-prowlarr) RESTORE_PROWLARR=true ;;
    --restore-jackett) RESTORE_JACKETT=true ;;
  esac
done

should_render() {
  local config="$1"
  case "$RENDER_MODE" in
    force) return 0 ;;
    init)
      if [ -f "$config" ] && [ -s "$config" ]; then
        echo "   ⏭️  $config exists — skipping full render ($RENDER_MODE mode)"
        return 1
      fi
      return 0
      ;;
    refresh-secrets)
      if [ -f "$config" ] && [ -s "$config" ]; then
        return 1
      fi
      return 0
      ;;
  esac
  return 0
}

refresh_prowlarr_secrets() {
  local target="prowlarr/config/config.xml"
  [ -f "$target" ] || return 0
  if [ -n "${PROWLARR_API_KEY:-}" ]; then
    sed -i "s|<ApiKey>[^<]*</ApiKey>|<ApiKey>${PROWLARR_API_KEY}</ApiKey>|" "$target"
    echo "   → $target (refreshed ApiKey)"
  fi
}

refresh_jackett_secrets() {
  local target="jackett/config/Jackett/ServerConfig.json"
  [ -f "$target" ] || return 0
  local changed=0
  if [ -n "${JACKETT_API_KEY:-}" ] && command -v jq >/dev/null 2>&1; then
    local tmp
    tmp="$(mktemp "${target}.tmp.XXXXXX")"
    JACKETT_ADMIN_PASSWORD_HASH="$(python3 -c 'import hashlib, sys; print(hashlib.sha512((sys.argv[1] + sys.argv[2]).encode("utf-16le")).hexdigest())' "$JACKETT_ADMIN_PASSWORD" "$JACKETT_API_KEY")"
    jq --arg api "$JACKETT_API_KEY" --arg pw "$JACKETT_ADMIN_PASSWORD_HASH" --arg id "${JACKETT_INSTANCE_ID:-}" --arg omdb "${JACKETT_OMDB_KEY:-}" '.APIKey = $api | .AdminPassword = $pw | .InstanceId = $id | .OmdbApiKey = $omdb' "$target" > "$tmp" && mv "$tmp" "$target"
    changed=1
  fi
  [ "$changed" -eq 1 ] && echo "   → $target (refreshed secrets)"
}

refresh_nzbhydra_secrets() {
  local target="nzbhydra2/config/nzbhydra.yml"
  [ -f "$target" ] || return 0
  if [ -n "${NZBHYDRA2_ADMIN_USERNAME:-}" ] && command -v python3 >/dev/null 2>&1; then
    python3 -c "
import sys
target, user, pw, key = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4]
with open(target) as f: lines = f.readlines()
section = None
for i, line in enumerate(lines):
    if line.startswith('auth:'): section = 'auth'
    elif line.startswith('main:'): section = 'main'
    elif line and not line[0].isspace() and not line.startswith('-'): section = None
    if section == 'auth' and 'username:' in line:
        lines[i] = '    username: ' + user + '\n'
    elif section == 'auth' and 'password:' in line:
        lines[i] = '    password: ' + pw + '\n'
    elif section == 'main' and 'apiKey:' in line:
        lines[i] = '  apiKey: ' + key + '\n'
with open(target, 'w') as f: f.writelines(lines)
" "$target" "$NZBHYDRA2_ADMIN_USERNAME" "$NZBHYDRA2_ADMIN_PASSWORD" "$NZBHYDRA2_API_KEY"
    echo "   → $target (refreshed username/password/apiKey)"
  fi
}

refresh_warp_secrets() {
  local target="warp/conf.json"
  [ -f "$target" ] || return 0
  if command -v jq >/dev/null 2>&1; then
    local tmp
    tmp="$(mktemp "${target}.tmp.XXXXXX")"
    jq --arg key "${WARP_OWN_PUBLIC_KEY:-}" --arg reg "${WARP_REGISTRATION_ID:-}" --arg aid "${WARP_ACCOUNT_ID:-}" --arg lic "${WARP_ACCOUNT_LICENSE:-}" '.own_public_key = $key | .registration_id = $reg | .account.id = $aid | .account.license = $lic' "$target" > "$tmp" && mv "$tmp" "$target"
    echo "   → $target (refreshed secrets)"
  fi
}

bws_overlay

# ── BWS-only vars hygiene check ──────────────────────────────────────────────
# Deterministic: scan .env for any BWS_ONLY_VARS present as plaintext.
# Vault already overrides, so this is a warning — but stale plaintext secrets
# in .env are a commit-risk and rotation-confusion hazard.
check_bws_only_vars() {
  local found=0 var
  for var in "${BWS_ONLY_VARS[@]}"; do
    [[ "$BWS_APPLIED" == *" $var "* ]] || continue
    [[ " $COMPOSE_ENV_VARS " == *" $var "* ]] && continue
    if [ -f .env ] && grep -Eq "^${var}=[\"']?[^\"'[:space:]\$]" .env 2>/dev/null; then
      echo "   ⚠️  ${var} is vault-sourced but still in .env — strip it"
      found=$((found + 1))
    fi
  done
  if [ "$found" -gt 0 ]; then
    echo "   ⚠️  $found vault-sourced secret(s) found in plaintext .env."
    echo "      Vault values override at render time, but strip for hygiene."
  fi
}
check_bws_only_vars

# ── AIOStreams database: node-local SQLite ─────────────────────────────────
# AIOStreams is intentionally local again. Keep the old Postgres branch below
# only as a guarded historical compatibility path; this resolver always emits
# SQLite so a stale rendered .env cannot send a node back to Neon.
# The existing AIOS_REDIS_URI is retained: Valkey is not Neon and remains a
# useful shared cache when present.
# Legacy AIOS_DATABASE_DRIVER=postgres used to read this node's
# SELFHOST_AIOS_DATABASE_URI__<node> and SELFHOST_AIOS_REDIS_URI__<node> from
# BWS — the fleet per-server key convention shared with the selfhost overlay;
# <node> is $FLEET_NODE, else `hostname -s`. Both are re-derived on every run,
# so a stale .env copy can never shadow the vault or survive a switch back to
# sqlite. Every node sharing the DB must also share AIOS_SECRET_KEY.
AIOS_DSN_SUFFIX="channel_binding=require sslmode=verify-full sslrootcert=system ssl_min_protocol_version=TLSv1.3"
resolve_aios_database() {
  AIOS_DATABASE_DRIVER=sqlite
  case "$AIOS_DATABASE_DRIVER" in
    sqlite)
      AIOS_DATABASE_URI="sqlite://./data/db.sqlite"
      AIOS_REDIS_URI="${AIOS_REDIS_URI:-}"
      ;;
    postgres)
      local node="${FLEET_NODE:-$(hostname -s)}" secrets dsn redis
      if ! command -v bws >/dev/null 2>&1 || ! command -v jq >/dev/null 2>&1 || [ ! -r "$BWS_TOKEN_FILE" ]; then
        echo "❌ AIOS_DATABASE_DRIVER=postgres needs bws, jq and a readable $BWS_TOKEN_FILE"
        exit 1
      fi
      if ! secrets="$(bws_run secret list "$BWS_PROJECT_ID" -o json 2>/dev/null)"; then
        echo "❌ BWS fetch failed; cannot resolve the aios Postgres DSN"
        exit 1
      fi
      dsn="$(jq -r --arg k "SELFHOST_AIOS_DATABASE_URI__$node" '.[] | select(.key == $k) | .value' <<< "$secrets")"
      redis="$(jq -r --arg k "SELFHOST_AIOS_REDIS_URI__$node" '.[] | select(.key == $k) | .value' <<< "$secrets")"
      if [ -z "$dsn" ] || [ -z "$redis" ]; then
        echo "❌ AIOS_DATABASE_DRIVER=postgres but SELFHOST_AIOS_DATABASE_URI__$node or SELFHOST_AIOS_REDIS_URI__$node is missing in BWS"
        exit 1
      fi
      # node-postgres reads sslrootcert as a file path (no libpq `system`
      # keyword), so point it at the CA bundle inside the aios image. It also
      # ignores channel_binding and ssl_min_protocol_version; they are still
      # required here so the stored DSN keeps the fleet shape.
      AIOS_DATABASE_URI="$(AIOS_PG_DSN="$dsn" AIOS_DSN_SUFFIX="$AIOS_DSN_SUFFIX" python3 - <<'PY'
import os
import sys
from urllib.parse import parse_qsl, urlencode, urlsplit, urlunsplit

def fail(msg):
    print(f"❌ SELFHOST_AIOS_DATABASE_URI: {msg}", file=sys.stderr)
    sys.exit(1)

url = urlsplit(os.environ["AIOS_PG_DSN"])
if url.scheme not in ("postgres", "postgresql"):
    fail("not a postgres:// or postgresql:// URL")
if not (url.hostname and url.username and url.password and url.path.strip("/")):
    fail("host, user, password and database are all required")
if "-pooler" in url.hostname:
    fail("use the direct compute endpoint, not -pooler (aios keeps its own pool and migration advisory lock)")
query = dict(parse_qsl(url.query))
for pair in os.environ["AIOS_DSN_SUFFIX"].split():
    key, want = pair.split("=", 1)
    if query.get(key) != want:
        fail(f"{key} must be exactly {want}")
query["sslrootcert"] = "/etc/ssl/certs/ca-certificates.crt"
print(urlunsplit(url._replace(query=urlencode(query))))
PY
)" || exit 1
      case "$redis" in
        rediss://*:*@*) ;;
        *) echo "❌ SELFHOST_AIOS_REDIS_URI__$node must be a rediss:// (TLS) URL with credentials"; exit 1 ;;
      esac
      case "$AIOS_DATABASE_URI$redis" in
        *[[:space:]]*) echo "❌ aios DSN or Redis URI contains whitespace"; exit 1 ;;
      esac
      AIOS_REDIS_URI="$redis"
      ;;
    *)
      echo "❌ AIOS_DATABASE_DRIVER must be sqlite or postgres (got '$AIOS_DATABASE_DRIVER')"
      exit 1
      ;;
  esac
  export AIOS_DATABASE_DRIVER AIOS_DATABASE_URI AIOS_REDIS_URI
  echo "   → aios database: $AIOS_DATABASE_DRIVER"
}
resolve_aios_database

[[ "${COMPOSE_PROJECT_NAME:-}" == '${COMPOSE_PROJECT_NAME}' ]] && unset COMPOSE_PROJECT_NAME
if [ -z "${COMPOSE_PROJECT_NAME:-}" ]; then
  COMPOSE_PROJECT_NAME="$(basename "$SCRIPT_DIR" | tr '[:upper:]' '[:lower:]' | tr -cd 'a-z0-9_-')"
  while [[ "$COMPOSE_PROJECT_NAME" == [-_]* ]]; do
    COMPOSE_PROJECT_NAME="${COMPOSE_PROJECT_NAME:1}"
  done
fi
export COMPOSE_PROJECT_NAME

if command -v docker >/dev/null 2>&1; then
  SHELFMARK_VOLUME="${COMPOSE_PROJECT_NAME:-pirate}_shelfmark-secrets"
  docker volume inspect "$SHELFMARK_VOLUME" >/dev/null 2>&1 || SHELFMARK_VOLUME=""
else
  SHELFMARK_VOLUME=""
fi

REQUIRED_VARS="PUID PGID TZ DATABASE_USERNAME DATABASE_PASSWORD SHADOWSOCKS_PASSWORD WIREGUARD_PRIVATE_KEY HTTP_CONTROL_SERVER_AUTH SHELFMARK_FLASK_SECRET SHELFMARK_ADMIN_USERNAME SHELFMARK_ADMIN_PASSWORD QBITTORRENT_USERNAME QBITTORRENT_PASSWORD TORBOX_API_KEY NZBNOOB_API_KEY SCENENZBS_API_KEY MIATRIX_API_KEY JACKETT_API_KEY NZBHYDRA2_API_KEY PROWLARR_API_KEY JACKETT_ADMIN_USERNAME JACKETT_ADMIN_PASSWORD JACKETT_INSTANCE_ID JACKETT_OMDB_KEY PROWLARR_ADMIN_USERNAME PROWLARR_ADMIN_PASSWORD NZBHYDRA2_ADMIN_USERNAME NZBHYDRA2_ADMIN_PASSWORD GRIMMORY_ADMIN_USERNAME GRIMMORY_ADMIN_PASSWORD CAPTAIN_EMAIL CAPTAIN_NAME WARP_OWN_PUBLIC_KEY WARP_REGISTRATION_ID WARP_ACCOUNT_ID WARP_ACCOUNT_LICENSE STORYTELLER_SECRET_KEY AIOS_SECRET_KEY AIOS_ADDON_PASSWORD RESTIC_REPOSITORY RESTIC_PASSWORD AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY"
MISSING_VARS="$(missing_vars "$REQUIRED_VARS")"
retained_config_ready() {
  [ -s .env ] && [ -s decypharr/data/config.json ] && [ -s prowlarr/config/config.xml ] && [ -s jackett/config/Jackett/ServerConfig.json ] && [ -s nzbhydra2/config/nzbhydra.yml ] && [ -s warp/conf.json ] && [ -s grimmory/secrets.env ] && [ -s storyteller/secrets.env ] && [ -s .restic-env ] && docker run --rm -v "$SHELFMARK_VOLUME:/config:ro" alpine:latest sh -c 'test -s /config/.flask_secret && test -s /config/plugins/security.json && test -s /config/plugins/prowlarr_clients.json' >/dev/null
}

# Compose reads these from .env at `up` time, so keep them current even when
# the app configs are retained: upsert each set COMPOSE_ENV_VARS entry in place
# (same escaping as envsubst_dotenv) and leave every other line untouched.
refresh_compose_env() {
  local tmp
  tmp="$(mktemp .env.tmp.XXXXXX)"
  python3 - .env "$tmp" $COMPOSE_ENV_VARS <<'PY'
import os
import re
import sys

src, out, names = sys.argv[1], sys.argv[2], sys.argv[3:]
lines = open(src).read().splitlines()


def enc(value):
    return '"' + value.replace("\\", "\\\\").replace('"', '\\"').replace("$", "$$") + '"'


seen = set()
for i, line in enumerate(lines):
    m = re.match(r"([A-Za-z_][A-Za-z0-9_]*)=", line)
    if m and m.group(1) in names and m.group(1) in os.environ:
        lines[i] = f"{m.group(1)}={enc(os.environ[m.group(1)])}"
        seen.add(m.group(1))
for name in names:
    if name not in seen and os.environ.get(name):
        lines.append(f"{name}={enc(os.environ[name])}")
with open(out, "w") as fh:
    fh.write("\n".join(lines) + "\n")
PY
  chmod 600 "$tmp"
  mv "$tmp" .env
  echo "   → .env (compose-interpolated vars refreshed)"
}

# Indexer restore loads its own vault secrets and does not need a full
# re-render. A retained config must still run a requested restore; exiting
# here used to report success without registering any indexers.
run_requested_restores() {
  if [ "$RESTORE_PROWLARR" = true ]; then
    echo "→ Bootstrapping Prowlarr indexers from repository definitions and BWS"
    "$SCRIPT_DIR/scripts/prowlarr-bootstrap.sh"
  fi
  if [ "$RESTORE_JACKETT" = true ]; then
    echo "→ Bootstrapping Jackett indexers from repository definitions and BWS"
    "$SCRIPT_DIR/scripts/jackett-bootstrap.sh"
  fi
}

if [ -n "$MISSING_VARS" ]; then
  if [ -n "$SHELFMARK_VOLUME" ] && retained_config_ready; then
    echo "   ⚠️  Keeping existing generated configuration; missing:$MISSING_VARS"
    refresh_compose_env
    run_requested_restores
    exit 0
  fi
  echo "❌ Cannot render complete configuration; missing:$MISSING_VARS"
  exit 1
fi

if [ -z "$SHELFMARK_VOLUME" ]; then
  SHELFMARK_VOLUME="${COMPOSE_PROJECT_NAME:-pirate}_shelfmark-secrets"
  docker volume create "$SHELFMARK_VOLUME" >/dev/null
fi

if [ -f .env.template ]; then
  GDRIVE_PHILLIAS_PATH="${GDRIVE_PHILLIAS_PATH:-}"
  # Every other template var is rendered too, so plaintext (non-BWS) values
  # survive the re-render; vault-sourced ones are blanked to keep them out of .env.
  (
    env_vars="$COMPOSE_ENV_VARS"
    for name in $REQUIRED_VARS; do
      [[ " $COMPOSE_ENV_VARS " == *" $name "* ]] && continue
      env_vars+=" $name"
      [[ "$BWS_APPLIED" == *" $name "* ]] && export "$name="
    done
    render_dotenv .env.template .env 600 "$env_vars"
  )
fi

mkdir -p "$SHELF_STAGE/plugins" decypharr/data prowlarr/config jackett/config/Jackett nzbhydra2/config grimmory storyteller warp

cp templates/decypharr/config.json decypharr/data/config.json.template
cp templates/shelfmark-plugins/prowlarr_clients.json "$SHELF_STAGE/plugins/prowlarr_clients.json.template"
cp templates/shelfmark/plugins/security.json "$SHELF_STAGE/plugins/security.json.template"
cp templates/jackett/Jackett/ServerConfig.json jackett/config/Jackett/ServerConfig.json.template
cp templates/warp/conf.json warp/conf.json.template

render_flask_secret "$SHELF_STAGE/.flask_secret"
SHELFMARK_ADMIN_PASSWORD_HASH="$(gen_password_hash "$SHELFMARK_ADMIN_PASSWORD")"
export SHELFMARK_ADMIN_PASSWORD_HASH
render_json "$SHELF_STAGE/plugins/security.json" 640 "SHELFMARK_ADMIN_USERNAME SHELFMARK_ADMIN_PASSWORD_HASH" '. + {BUILTIN_USERNAME: env.SHELFMARK_ADMIN_USERNAME, BUILTIN_PASSWORD_HASH: env.SHELFMARK_ADMIN_PASSWORD_HASH}'
render_json "$SHELF_STAGE/plugins/prowlarr_clients.json" 640 "QBITTORRENT_USERNAME QBITTORRENT_PASSWORD" '. + {QBITTORRENT_USERNAME: env.QBITTORRENT_USERNAME, QBITTORRENT_PASSWORD: env.QBITTORRENT_PASSWORD}'
render_json decypharr/data/config.json 600 "TORBOX_API_KEY JACKETT_API_KEY NZBHYDRA2_API_KEY PROWLARR_API_KEY" '.debrids[0].api_key = env.TORBOX_API_KEY | .debrids[0].download_api_keys[0] = env.TORBOX_API_KEY | .arrs[0].token = env.JACKETT_API_KEY | .arrs[1].token = env.NZBHYDRA2_API_KEY | .arrs[2].token = env.PROWLARR_API_KEY'
if should_render prowlarr/config/config.xml; then
  render_raw templates/prowlarr/config.xml prowlarr/config/config.xml 640 "PROWLARR_API_KEY"
elif [ "$RENDER_MODE" = "refresh-secrets" ]; then
  refresh_prowlarr_secrets
fi
JACKETT_ADMIN_PASSWORD_HASH="$(python3 -c 'import hashlib, sys; print(hashlib.sha512((sys.argv[1] + sys.argv[2]).encode("utf-16le")).hexdigest())' "$JACKETT_ADMIN_PASSWORD" "$JACKETT_API_KEY")"
export JACKETT_ADMIN_PASSWORD_HASH
if should_render jackett/config/Jackett/ServerConfig.json; then
  render_json jackett/config/Jackett/ServerConfig.json 640 "JACKETT_API_KEY JACKETT_ADMIN_PASSWORD_HASH JACKETT_INSTANCE_ID JACKETT_OMDB_KEY" '.APIKey = env.JACKETT_API_KEY | .AdminPassword = env.JACKETT_ADMIN_PASSWORD_HASH | .InstanceId = env.JACKETT_INSTANCE_ID | .OmdbApiKey = env.JACKETT_OMDB_KEY'
elif [ "$RENDER_MODE" = "refresh-secrets" ]; then
  refresh_jackett_secrets
fi
if should_render nzbhydra2/config/nzbhydra.yml; then
  render_nzbhydra nzbhydra2/config/nzbhydra.yml
elif [ "$RENDER_MODE" = "refresh-secrets" ]; then
  refresh_nzbhydra_secrets
fi
if should_render warp/conf.json; then
  render_json warp/conf.json 600 "WARP_OWN_PUBLIC_KEY WARP_REGISTRATION_ID WARP_ACCOUNT_ID WARP_ACCOUNT_LICENSE" '.own_public_key = env.WARP_OWN_PUBLIC_KEY | .registration_id = env.WARP_REGISTRATION_ID | .account.id = env.WARP_ACCOUNT_ID | .account.license = env.WARP_ACCOUNT_LICENSE'
elif [ "$RENDER_MODE" = "refresh-secrets" ]; then
  refresh_warp_secrets
fi
render_shell templates/grimmory/secrets.env grimmory/secrets.env 600 "DATABASE_USERNAME DATABASE_PASSWORD"
render_shell templates/storyteller/secrets.env storyteller/secrets.env 600 "STORYTELLER_SECRET_KEY"
render_shell templates/restic/restic.env .restic-env 600 "RESTIC_REPOSITORY RESTIC_PASSWORD AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY"

docker run --rm -v "$SHELFMARK_VOLUME:/config" -v "$PWD/$SHELF_STAGE:/src:ro" alpine:latest sh -c 'mkdir -p /config/plugins && cp /src/.flask_secret /config/.flask_secret && cp /src/plugins/security.json /config/plugins/security.json && cp /src/plugins/prowlarr_clients.json /config/plugins/prowlarr_clients.json && chown 1001:998 /config/.flask_secret /config/plugins/security.json /config/plugins/prowlarr_clients.json && chmod 640 /config/.flask_secret /config/plugins/security.json /config/plugins/prowlarr_clients.json'

check_file() {
  if [ ! -f "$1" ] || [ ! -s "$1" ]; then
    echo "   ❌ Missing or empty: $1"
    ERRORS=$((ERRORS + 1))
  fi
}

for file in .env "$SHELF_STAGE/.flask_secret" "$SHELF_STAGE/plugins/security.json" "$SHELF_STAGE/plugins/prowlarr_clients.json" decypharr/data/config.json prowlarr/config/config.xml jackett/config/Jackett/ServerConfig.json nzbhydra2/config/nzbhydra.yml warp/conf.json grimmory/secrets.env storyteller/secrets.env .restic-env; do
  check_file "$file"
done

if [ "$ERRORS" -gt 0 ]; then
  echo "❌ Setup failed with $ERRORS error(s)."
  exit 1
fi
echo "✅ Setup complete ($RENDER_MODE). Ready for: docker compose up -d"

run_requested_restores
