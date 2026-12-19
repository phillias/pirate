# AIOStreams on node-local SQLite

The Pirate stack keeps AIOStreams (`aios`) on the existing bind-mounted local
database: `AIOS/data/db.sqlite`. This is the upstream default and is sufficient
for the addon/config store on each single node. The two nodes receive the same
Neon snapshot during cutover, but local databases are independent afterward.

`setup.sh` always renders `AIOS_DATABASE_URI=sqlite://./data/db.sqlite`, even
if an old `.env` still says `AIOS_DATABASE_DRIVER=postgres`. It preserves an
already-rendered `AIOS_REDIS_URI`; Valkey is a cache and is unrelated to Neon.
Do not add runtime settings or addon keys to compose: AIOStreams stores them in
the database and dashboard-pinned environment values become read-only.

## One-time migration per node

The source Neon DSN is read from BWS and must never be printed, committed, or
put in a process argument. Run these steps from the node's Pirate compose
directory while `aios` is stopped (it is already stopped for this migration):

1. Confirm the destination directory exists and is writable:

   ```sh
   mkdir -p AIOS/data
   ```

2. Create a fresh SQLite schema with the exact pinned AIOStreams image. The
   firstmate operator may use a temporary container with `AIOS/data` mounted,
   or start `aios` once after the compose change and stop it after the schema is
   created. Do not let it run against Neon.

3. Read the source DSN into an environment variable without displaying it,
   then copy every table in one transaction. Replace `<project-id>` with the
   full phillias BWS project id and use the node's local copy of this script:

   ```sh
   export AIOS_PG_DSN="$(bws secret list <project-id> -o json |
     jq -r '.[] | select(.key=="SELFHOST_AIOS_DATABASE_URI__primary") | .value')"
   test -n "$AIOS_PG_DSN" &&
     uv run --script scripts/aios-pg-to-sqlite.py AIOS/data/db.sqlite
   unset AIOS_PG_DSN
   ```

   On oci1, use the same Neon source key (the database is shared); never use a
   node-local Postgres container as a substitute. The script checks all source
   tables, copies settings/users/config rows, and verifies a configuration
   digest before committing. Its output is safe to retain; it contains row
   counts and a digest, not user data or credentials.

4. Render the local compose environment and start only AIOStreams from that
   node's own compose directory:

   ```sh
   ./setup.sh
   docker compose --profile stremio up -d aios
   ```

5. Verify `docker compose --profile stremio ps aios` is healthy/running, then
   open `https://aios.phillias.cc/dashboard/settings` through the GoDoxy route.
   Confirm the existing users, addon instances, and runtime settings are
   present. Repeat the dashboard check against each node if the route exposes
   both backends.

The staged export used to validate this migration is deliberately outside the
repository. Do not add a database file, SQL dump, DSN, token, or exported row
data to Git.

## Tuning follow-up

Issue [#34](https://github.com/phillias/pirate/issues/34) records the Neon
attribution capture and leaves an open tuning question: whether
`SETTINGS_REFRESH_INTERVAL: 30`, database/cache behavior, and
`DATABASE_POOL_SIZE: 5` caused the small-query traffic. Local SQLite removes
the transfer risk, but those settings should be measured and tuned separately;
this revert does not change them.

## Rollback

There is no supported rollback to Neon in this compose shape. Preserve the
SQLite file with the normal Pirate backup before any future migration. If a
local import must be retried, stop `aios`, restore the SQLite backup, rerun the
script into a newly initialized database, and verify the dashboard again.
