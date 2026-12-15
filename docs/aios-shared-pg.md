# AIOStreams on the shared Neon Postgres

`aios` can run on node-local SQLite (default) or mirrored on primary + oci1
against one shared Neon Postgres plus one shared Valkey cache
(phillias/selfhost#156). This file is the runbook for that switch.

## Environment model (v2.30+)

AIOStreams reads only **bootstrap** variables from the environment. They live
in `compose.yaml` (`aios.environment`), and the secret ones interpolate from
the root `.env` that `setup.sh` renders:

| Variable | Source |
|---|---|
| `SECRET_KEY` | `.env` `AIOS_SECRET_KEY` ← BWS `PIRATE_AIOS_SECRET_KEY` (64 hex). Never change it: stored configs and secret settings become undecryptable. Identical on every node. |
| `AIOSTREAMS_AUTH` | operator uuid + `.env` `AIOS_ADDON_PASSWORD` ← BWS `PIRATE_AIOS_ADDON_PASSWORD` |
| `DATABASE_URI`, `REDIS_URI` | `.env` `AIOS_DATABASE_URI` / `AIOS_REDIS_URI`, derived by `setup.sh` from `AIOS_DATABASE_DRIVER` |
| `BASE_URL`, `PORT`, `INTERNAL_URL`, `DATABASE_POOL_SIZE`, `SETTINGS_REFRESH_INTERVAL`, `LOG_LEVEL`, `LOG_FORMAT` | literal in `compose.yaml` |

Everything else (branding, built-ins and their API keys, TMDB/TVDB/GDrive
keys, proxy, caching, rate limits) is a **runtime setting** stored in the
database and edited at `/dashboard/settings`. Setting its env var would lock
the field read-only, so don't. The old `AIOS.env` is gone. Its pinned values
were copied into the DB with the dashboard's env import
(`POST /api/v1/dashboard/settings/import/env`) before cutover. The vaulted
`PIRATE_AIOS_{TMDB_*,TVDB_API_KEY,GDRIVE_CLIENT_SECRET}` keys remain the
record for re-entering them on a fresh database. Rotating one of them now
means editing it in the dashboard; `setup.sh` no longer pushes it.

## Switching a node to the shared database

1. BWS (phillias project) holds this node's keys, using the fleet per-server
   convention shared with the selfhost overlay:
   - `SELFHOST_AIOS_DATABASE_URI__<node>`: `postgresql://aios_app:…@<direct
     endpoint>/aios?channel_binding=require&sslmode=verify-full&sslrootcert=system&ssl_min_protocol_version=TLSv1.3`
     (Neon project `silent-mode-17660115`, direct endpoint, not `-pooler`).
   - `SELFHOST_AIOS_REDIS_URI__<node>`: `rediss://default:…@aios-valkey-phillias-f9cd.c.aivencloud.com:<port>`
     (Aiven free Valkey `aios-valkey`, project `phillias-f9cd`, `do-nyc`,
     `allkeys-lru`).

   `<node>` is `$FLEET_NODE`, falling back to `hostname -s`.
2. Set `AIOS_DATABASE_DRIVER=postgres` in `.env`, run `./setup.sh`, then
   `docker compose up -d aios`.

`setup.sh` enforces the fleet DSN suffix and requires `rediss://`. Because
node-postgres reads `sslrootcert` as a file path (it has no libpq `system`
keyword), setup rewrites it to the CA bundle inside the image,
`/etc/ssl/certs/ca-certificates.crt`. node-postgres ignores
`channel_binding` and `ssl_min_protocol_version`. Neon still negotiates
TLS 1.3 and the certificate is verified.

## Migrating an existing SQLite database

AIOStreams ships no SQLite→Postgres tool. `scripts/aios-sqlite-to-pg.py`
(uv inline script) does the copy:

1. On the live SQLite instance, log in to the dashboard and run the env
   import, so env-pinned settings exist as DB rows.
2. Create the schema by booting the **same image** once against the empty
   Postgres, or by calling `initDb(DATABASE_URI)` from `@aiostreams/core`.
3. Stop aios. Take a hot backup of `AIOS/data/db.sqlite` with the sqlite
   backup API (not `cp`); it is also the rollback artifact.
4. `AIOS_PG_DSN='<BWS DSN>' scripts/aios-sqlite-to-pg.py <backup>`. The script
   refuses a mismatched migration level or a non-empty users table
   (`--replace` overrides). It copies in one transaction in foreign-key order,
   resyncs sequences, and verifies row counts and a users digest.
5. Switch the driver (above) and start aios. Verify in the dashboard that the
   users list and `/dashboard/settings` match.

Watch for env-era values whose unit changed. The old env set
`ANIME_DB_*_REFRESH_INTERVAL` in milliseconds where the setting is seconds.
The scheduler then clamps the interval to about 24.8 days and logs
`task interval exceeds 32-bit`. Reset those keys to their defaults.

## Rollback

Set `AIOS_DATABASE_DRIVER=sqlite` (or remove it), run `./setup.sh`, and
`docker compose up -d aios`. On primary, `AIOS/data/db.sqlite` still holds
the pre-cutover data including the imported settings (cutover backup:
`db.sqlite.pre-neon-<UTC timestamp>`). Changes made while on Postgres do not
flow back.
