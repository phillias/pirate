# FlexGet blackhole feed

FlexGet watches a Google Drive folder (`gdrive-phillias:` remote) for
`*.torrent` files and publishes them as a public RSS feed that remote
download clients subscribe to.

Flow: torrent file dropped in Google Drive `blackhole/` folder →
`flexget-rclone` (FUSE mount, `--vfs-cache-mode writes`) exposes it to
FlexGet → `scan-blackhole` task picks it up on its 15-minute schedule →
`make_rss` rewrites the file URLs from `file:///...` to
`https://flexget-feed.phillias.cc/...` and writes `blackhole.rss` back to
the Drive folder → `flexget-feed` (chainguard nginx) serves the Drive
directory read-only at `https://flexget-feed.phillias.cc/blackhole.rss`
through GoDoxy (frontnet labels in `compose.yml`).

## Services

| Service | Image | Role |
|---|---|---|
| flexget-init | us-chicago-1.ocir.io/axh7zpa5qpqc/bws-init | Renders `FG_WEBUI_PASSWORD` from BWS into the `flexget-secrets` volume (runs once) |
| flexget-rclone | rclone/rclone | FUSE-mounts `gdrive-phillias:` into the stack |
| flexget | lscr.io/linuxserver/flexget | Runs the `scan-blackhole` task; WebUI on 5050 |
| flexget-feed | cgr.dev/chainguard/nginx | Serves the Drive dir read-only as the public RSS endpoint |

## Files

- `compose.yml` — stack definition (external network `selfhost_frontnet`).
- `config/flexget/config.yml` — seed copy of the FlexGet config. Note:
  FlexGet manages this file in the `flexget-config` volume; this copy is a
  migration seed, not a live source of truth.
- `config/nginx/default.conf` — feed server config.
- `config/rclone/rclone.conf.template` — structure of the gdrive-phillias
  remote. The real `rclone.conf` carries OAuth tokens; it is gitignored and
  must be provisioned before first start.
- `secrets-entrypoint.sh` — sources the rendered `.env` from the secrets
  volume, then execs FlexGet.

## Environment

Copy `.env.template` to `.env`. `FG_WEBUI_PASSWORD` is never stored here;
the `flexget-init` sidecar fetches it from BWS and writes it into the
`flexget-secrets` volume (see `BWS_KEY_MAPPING` in `compose.yml`).

## Ops notes

- A new torrent appears in the feed within ~15 minutes of dropping the
  `.torrent` file in the Drive `blackhole/` folder.
- If the feed serves stale content, check the rclone mount health
  (`mountpoint -q /mnt/gdrive-phillias` inside `flexget-rclone`) and the
  `scan-blackhole` task logs in the `flexget` container.
- Wiring this stack into the root `compose.yaml` and the GoDoxy route set
  is a migration-time decision; this directory is a faithful capture of
  the primary55522 deployment.
