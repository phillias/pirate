# Pirate canonical redeploy report

Date: 2026-12-22 UTC; Round 2 alignment: 2026-12-25 UTC; Round 3 re-verification: 2026-12-25 UTC
Branch: `fm/pirate-canonical-redeploy` (Round 3 recorded on `fm/pirate-master-redeploy`)
Canonical source: `/home/ubuntu/firstmate/projects/pirate`

## Scope

Round 1 recreated the requested active services: `aios`, `decypharr`,
`nzbhydra2`, `prowlarr`, `jackett`, `warp`, `byparr`, `warpbyparr`,
`grimmory`, and `openbooks`. Parked services were not started. The
`warp` base was recreated and verified healthy before `warpbyparr`; grimmory
was recreated after decypharr and its database-aware healthcheck passed.

Redacted Docker inspect snapshots are retained outside the checkout:

- Pre-state: `/home/ubuntu/firstmate/data/pirate-canonical-redeploy/pre/`
- Post-state: `/home/ubuntu/firstmate/data/pirate-canonical-redeploy/post/`

## Round 1 verification

| Service | State | Health | Compose working directory | Image pin |
|---|---|---|---|---|
| aios | running | no healthcheck | canonical | match |
| decypharr | running | healthy | canonical | match |
| nzbhydra2 | running | healthy | canonical | match |
| prowlarr | running | healthy | canonical | match |
| jackett | running | healthy | canonical | match |
| warp | running | healthy | canonical | match |
| byparr | running | healthy | canonical | match |
| warpbyparr | running | healthy | canonical | match |
| grimmory | running | healthy | canonical | match |
| openbooks | running | no healthcheck | canonical | canonical compose is unpinned (`evanbuss/openbooks:latest`) |

For all nine digest-pinned images, the running image digest matched the
canonical compose digest. Mount type/destination/read-write/propagation and
network membership matched the pre-redeploy snapshots for every service.

Warp verification:

- `curl -x socks5h://127.0.0.1:1080 https://www.cloudflare.com/cdn-cgi/trace`
  returned `warp=on`.
- The current compose uses the `./warp` bind mount rather than a named
  `pirate_warp-secrets` volume. No volume or registration state was removed.
  The registration file hash remained
  `774c695fe25812fd2a8e66dfaf03f76b61c0007249af18f60c65d526521f37fb` before
  and after the cutover.

AIOS backend fingerprints were unchanged from the live treehouse configuration:
the `DATABASE_URI` hash remained the local SQLite value and the `REDIS_URI`
hash remained the shared TLS Valkey value. No backend database or Valkey data
was touched.

The first AIOS recreate exposed unrendered placeholder values in the canonical
clone's `.env`; it was stopped, `setup.sh` was run from a fresh login shell
with the BWS overlay, and AIOS was recreated once more. Setup retained existing
app-managed generated configuration, including NZBHydra's live configuration.
The final AIOS container remained running.

No parked service (`proton`, `protonbyparr`, `abr`, `abs`, `storyteller`,
`shelfmark`, or `flexget`) is running.

## Round 2 retirement alignment

On 2026-12-25, after [PR 41](https://github.com/phillias/pirate/pull/41)
merged on `origin/master` at `ea79331`, the canonical compose moved
`decypharr`, `grimmory`, and `openbooks` under the `retired` profile. The
branch was synced with `git fetch origin` and merged from `origin/master` in
commit `9b6bd13bcf83c219323d626ae517e564775afdb4`.

Using the canonical compose working directory
`/home/ubuntu/firstmate/projects/pirate`, only these three containers were
stopped:

```text
docker compose stop decypharr grimmory openbooks
```

They remain present and show `Exited`; no container was removed and no bind
mount, volume, database, or configuration data was deleted. The active set is
now:

| Service | State | Health | Working directory |
|---|---|---|---|
| aios | running | no healthcheck | canonical |
| byparr | running | healthy | canonical |
| jackett | running | healthy | canonical |
| nzbhydra2 | running | healthy | canonical |
| prowlarr | running | healthy | canonical |
| warp | running | healthy | canonical |
| warpbyparr | running | healthy | canonical |

`docker events` showed only stop/die events for `grimmory`, `openbooks`, and
`decypharr` during the alignment window. Round 2 redacted inspect snapshots
are retained at
`/home/ubuntu/firstmate/data/pirate-canonical-redeploy/round2/`.

## Round 3 re-verification (2026-12-25, oci1)

Canonical source is master at `ea79331` (PR #41). The live checkout at
`/home/ubuntu/firstmate/projects/pirate` is that commit, clean, 0 behind /
0 ahead. The earlier `fm/pirate-align-oci1` branch holds only the empty commit
`bff048d` on the Dec-18 base, so no project content was carried from it.

What was checked:

- `compose.yaml` and `setup.sh` in the live directory are byte-identical to
  master. The only compose-affecting commit since the Dec-22 recreate is
  `ea79331`, which touches only the three parked services (added `disabled`
  profile + comments), plus `greenfield.sh` (starts only services that do
  not carry `disabled`) and `README.md`. `setup.sh` renders configs only and
  never starts services.
- Rendered `docker compose --profile all config` versus `docker inspect` per
  service: all seven active images match their pinned digests; every
  compose-set env var and every published port matches the running
  container. The single rendered-vs-live env difference (`REDIS_URI` on
  `aios`: live carries the shared Valkey URI, a fresh render is empty
  because `.env` never held that key) predates this round — it is the
  round-1 creation-time value, and `aios` was created after the last `.env`
  write. No compose/env definition changed since any container was created.
- Profiles: `--profile all` enables the active seven plus the parked
  `decypharr`/`grimmory` (both also carry `disabled`, so greenfield skips
  them); `--profile retired` holds only `proton`/`protonbyparr`.

What drifted: nothing actionable. No service was recreated, restarted, or
otherwise touched on either node.

Verified end state:

| Service | State | Health |
|---|---|---|
| aios | running | no healthcheck by design; HTTP 200 on 127.0.0.1:3000 |
| byparr | running | healthy |
| jackett | running | healthy |
| nzbhydra2 | running | healthy |
| prowlarr | running | healthy; `AuthenticationMethod=None` (admin provisioning stays a separate step) |
| warp | running | healthy; SOCKS trace returns `warp=on` |
| warpbyparr | running | healthy |
| decypharr / grimmory / openbooks | Exited, not removed | definitions, bind mounts, and data intact |

Notes:

- primary55522 is retired and was never touched; no container, volume, bind
  mount, or data was removed anywhere, only the round-2 stops stand.
- All `*.phillias.cc` web traffic now lands on oci1 through the prod-web
  cloudflared tunnel (a `cloudflared tunnel --config
  ~/.cloudflared/prod-web.yml run` process is active on this host).
- `godoxy` on primary stays down per the retirement; the oci1
  `godoxy-proxy` container itself was out of scope and untouched.
