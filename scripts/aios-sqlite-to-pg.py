#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.11"
# dependencies = ["psycopg[binary]>=3.2"]
# ///
"""Copy an AIOStreams SQLite database into an empty, schema-initialised Postgres.

AIOStreams ships no SQLite→Postgres tool, so this copies every table row for
row. The Postgres schema must already exist and be at the SAME migration level
as the SQLite file: start the same aios image once against the Postgres
DATABASE_URI (it migrates on boot), stop it, then run this. The copy runs in
one transaction (truncate + COPY in foreign-key order + sequence resync) and
verifies per-table row counts and a users-table digest before committing.

Usage (stop aios first so the SQLite file is quiescent):
  AIOS_PG_DSN='postgresql://…' scripts/aios-sqlite-to-pg.py AIOS/data/db.sqlite [--replace]

The DSN is read from the environment, never argv, so it stays out of `ps`.
libpq understands the fleet suffix (sslrootcert=system, channel_binding,
ssl_min_protocol_version) as stored in BWS. --replace allows overwriting a
Postgres database that already holds users.
"""

import argparse
import hashlib
import os
import sqlite3
import sys

import psycopg
from psycopg import sql

SKIP_TABLES = {"sqlite_sequence", "_migrations"}
SYSTEM_CA_BUNDLE = "/etc/ssl/certs/ca-certificates.crt"


def fail(msg: str) -> None:
    print(f"❌ {msg}", file=sys.stderr)
    sys.exit(1)


def sqlite_tables(lite: sqlite3.Connection) -> list[str]:
    rows = lite.execute(
        "SELECT name FROM sqlite_master WHERE type = 'table' ORDER BY name"
    ).fetchall()
    return [r[0] for r in rows if r[0] not in SKIP_TABLES]


def pg_columns(pg: psycopg.Connection) -> dict[str, dict[str, str]]:
    cols: dict[str, dict[str, str]] = {}
    for table, column, dtype in pg.execute(
        "SELECT table_name, column_name, data_type FROM information_schema.columns "
        "WHERE table_schema = 'public'"
    ):
        cols.setdefault(table, {})[column] = dtype
    return cols


def fk_order(pg: psycopg.Connection, tables: list[str]) -> list[str]:
    """Parents before children, so COPY never trips a REFERENCES check."""
    deps = {t: set() for t in tables}
    for child, parent in pg.execute(
        "SELECT c.conrelid::regclass::text, c.confrelid::regclass::text "
        "FROM pg_constraint c JOIN pg_namespace n ON n.oid = c.connamespace "
        "WHERE c.contype = 'f' AND n.nspname = 'public'"
    ):
        if child in deps and parent in deps and child != parent:
            deps[child].add(parent)
    ordered: list[str] = []
    while deps:
        ready = sorted(t for t, d in deps.items() if not d)
        if not ready:
            fail(f"foreign-key cycle among {sorted(deps)}")
        for t in ready:
            ordered.append(t)
            del deps[t]
        for d in deps.values():
            d.difference_update(ready)
    return ordered


def convert(value, dtype: str, where: str):
    if value is None:
        return None
    if dtype == "boolean":
        if isinstance(value, int):
            return bool(value)
        if isinstance(value, str) and value.lower() in ("0", "1", "true", "false"):
            return value.lower() in ("1", "true")
        fail(f"{where}: cannot map {type(value).__name__} to boolean")
    if dtype.startswith("timestamp") and not isinstance(value, str):
        fail(f"{where}: expected text timestamp, got {type(value).__name__}")
    return value


def users_digest(rows) -> str:
    h = hashlib.sha256()
    for row in rows:
        h.update(repr(tuple("" if v is None else str(v) for v in row)).encode())
    return h.hexdigest()


def main() -> None:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("sqlite", help="path to db.sqlite (aios stopped)")
    ap.add_argument("--replace", action="store_true",
                    help="overwrite a Postgres database that already has users")
    args = ap.parse_args()

    dsn = os.environ.get("AIOS_PG_DSN", "")
    if not dsn:
        fail("AIOS_PG_DSN is not set")
    # psycopg-binary bundles its own OpenSSL, whose compiled-in default CA path
    # does not exist on Debian/Ubuntu; point sslrootcert=system at the OS bundle.
    if os.path.isfile(SYSTEM_CA_BUNDLE):
        os.environ.setdefault("SSL_CERT_FILE", SYSTEM_CA_BUNDLE)
    if not os.path.isfile(args.sqlite):
        fail(f"{args.sqlite} not found")

    lite = sqlite3.connect(f"file:{args.sqlite}?mode=ro", uri=True)
    with psycopg.connect(dsn) as pg:
        info = pg.info
        print(f"→ connected: {info.host} db={info.dbname} server={info.server_version} "
              f"tls={'on' if pg.pgconn.ssl_in_use else 'off'}")

        lite_mig = sorted(lite.execute("SELECT id, name FROM _migrations").fetchall())
        if pg.execute("SELECT to_regclass('public._migrations')").fetchone()[0] is None:
            fail("Postgres has no _migrations table — boot the aios image once against it first")
        pg_mig = sorted(tuple(r) for r in pg.execute("SELECT id, name FROM _migrations"))
        if lite_mig != pg_mig:
            fail(f"migration level differs: sqlite={len(lite_mig)} postgres={len(pg_mig)} "
                 "— run the same aios image against both before copying")
        print(f"→ migration level matches ({len(pg_mig)} applied)")

        if pg.execute("SELECT count(*) FROM users").fetchone()[0] and not args.replace:
            fail("Postgres users table is not empty (pass --replace to overwrite)")

        cols = pg_columns(pg)
        src = {t.lower(): t for t in sqlite_tables(lite)}
        missing = sorted(set(src) - set(cols))
        if missing:
            fail(f"tables absent from Postgres: {missing}")
        order = fk_order(pg, sorted(src))

        with pg.transaction():
            pg.execute(sql.SQL("TRUNCATE {} RESTART IDENTITY CASCADE").format(
                sql.SQL(", ").join(sql.Identifier(t) for t in order)))
            counts = {}
            for table in order:
                lite_cols = [r[1] for r in lite.execute(f'PRAGMA table_info("{src[table]}")')]
                unknown = [c for c in lite_cols if c.lower() not in cols[table]]
                if unknown:
                    fail(f"{table}: columns absent from Postgres: {unknown}")
                types = [cols[table][c.lower()] for c in lite_cols]
                copy = sql.SQL("COPY {} ({}) FROM STDIN").format(
                    sql.Identifier(table),
                    sql.SQL(", ").join(sql.Identifier(c.lower()) for c in lite_cols))
                n = 0
                select = "SELECT " + ", ".join(f'"{c}"' for c in lite_cols) + f' FROM "{src[table]}"'
                with pg.cursor().copy(copy) as cp:
                    for row in lite.execute(select):
                        cp.write_row([convert(v, t, f"{table}.{c}")
                                      for v, t, c in zip(row, types, lite_cols)])
                        n += 1
                pg_n = pg.execute(sql.SQL("SELECT count(*) FROM {}").format(
                    sql.Identifier(table))).fetchone()[0]
                if pg_n != n:
                    fail(f"{table}: copied {n} rows but Postgres counts {pg_n}")
                counts[table] = n

            # Resync BIGSERIAL/identity sequences past the copied ids.
            for table, column, seq in pg.execute(
                "SELECT table_name, column_name, pg_get_serial_sequence(quote_ident(table_name), column_name) "
                "FROM information_schema.columns WHERE table_schema = 'public' "
                "AND pg_get_serial_sequence(quote_ident(table_name), column_name) IS NOT NULL"
            ).fetchall():
                pg.execute(sql.SQL(
                    "SELECT setval({seq}, COALESCE((SELECT max({col}) FROM {tbl}), 0) + 1, false)"
                ).format(seq=sql.Literal(seq), col=sql.Identifier(column), tbl=sql.Identifier(table)))

            q = "SELECT uuid, password_hash, config, config_salt FROM {} ORDER BY uuid"
            lite_digest = users_digest(lite.execute(q.format(f'"{src["users"]}"')))
            pg_digest = users_digest(pg.execute(q.format("users")))
            if lite_digest != pg_digest:
                fail("users digest mismatch after copy — rolled back")

        for table in order:
            if counts[table]:
                print(f"   {table}: {counts[table]}")
        print(f"✅ copied {sum(counts.values())} rows across {len(order)} tables; "
              f"users digest {pg_digest[:12]} matches")


if __name__ == "__main__":
    main()
