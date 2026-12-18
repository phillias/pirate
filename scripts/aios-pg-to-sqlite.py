#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.11"
# dependencies = ["psycopg[binary]>=3.2"]
# ///
"""Copy an initialized AIOStreams Postgres database into SQLite.

The destination must already have the same AIOStreams image's SQLite schema.
The DSN is read from AIOS_PG_DSN, never from argv. The copy is one transaction;
row counts and a digest of the settings/config tables are checked before it
commits.
"""

import argparse
import datetime as dt
import hashlib
import json
import os
import sqlite3
import sys

import psycopg
from psycopg import sql

SKIP = {"sqlite_sequence"}
SYSTEM_CA_BUNDLE = "/etc/ssl/certs/ca-certificates.crt"


def fail(message: str) -> None:
    print(f"❌ {message}", file=sys.stderr)
    raise SystemExit(1)


def sqlite_tables(db: sqlite3.Connection) -> list[str]:
    return [
        row[0]
        for row in db.execute(
            "SELECT name FROM sqlite_master WHERE type='table' ORDER BY name"
        )
        if row[0] not in SKIP
    ]


def digest(db: sqlite3.Connection, tables: list[str]) -> str:
    """Stable digest over the user-visible configuration tables."""
    wanted = [t for t in ("settings", "settings_version", "users", "config_profiles", "config_sessions") if t in tables]
    h = hashlib.sha256()
    for table in wanted:
        query = f'SELECT * FROM "{table}" ORDER BY rowid'
        for row in db.execute(query):
            h.update(table.encode())
            h.update(repr(tuple("" if value is None else str(value) for value in row)).encode())
    return h.hexdigest()


def sqlite_value(value):
    if value is None or isinstance(value, (str, int, float, bytes)):
        return value
    if isinstance(value, (dt.datetime, dt.date, dt.time)):
        return value.isoformat()
    if isinstance(value, memoryview):
        return bytes(value)
    if isinstance(value, (dict, list, tuple)):
        return json.dumps(value, separators=(",", ":"), sort_keys=True)
    return str(value)


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("sqlite", help="initialized SQLite db.sqlite destination")
    args = parser.parse_args()
    dsn = os.environ.get("AIOS_PG_DSN", "")
    if not dsn:
        fail("AIOS_PG_DSN is not set")
    if not os.path.isfile(args.sqlite):
        fail(f"destination does not exist: {args.sqlite}")
    if os.path.isfile(SYSTEM_CA_BUNDLE):
        os.environ.setdefault("SSL_CERT_FILE", SYSTEM_CA_BUNDLE)

    lite = sqlite3.connect(args.sqlite)
    lite.execute("PRAGMA foreign_keys = OFF")
    with psycopg.connect(dsn) as pg:
        pg_tables = [
            row[0]
            for row in pg.execute(
                "SELECT table_name FROM information_schema.tables "
                "WHERE table_schema='public' ORDER BY table_name"
            )
        ]
        dst_tables = sqlite_tables(lite)
        missing = sorted(set(pg_tables) - set(dst_tables) - {"_migrations"})
        if missing:
            fail(f"destination schema is missing tables: {missing}")
        counts: dict[str, int] = {}
        with lite:
            for table in pg_tables:
                if table == "_migrations":
                    continue
                columns = [
                    row[0]
                    for row in pg.execute(
                        "SELECT column_name FROM information_schema.columns "
                        "WHERE table_schema='public' AND table_name=%s "
                        "ORDER BY ordinal_position",
                        (table,),
                    )
                ]
                dst_columns = [row[1] for row in lite.execute(f'PRAGMA table_info("{table}")')]
                if columns != dst_columns:
                    fail(f"{table}: column layout differs from initialized SQLite schema")
                lite.execute(f'DELETE FROM "{table}"')
                placeholders = ",".join("?" for _ in columns)
                statement = f'INSERT INTO "{table}" ({",".join(chr(34)+c+chr(34) for c in columns)}) VALUES ({placeholders})'
                n = 0
                for row in pg.execute(sql.SQL("SELECT * FROM {} ORDER BY 1").format(sql.Identifier(table))):
                    values = tuple(sqlite_value(value) for value in row)
                    lite.execute(statement, values)
                    n += 1
                local_n = lite.execute(f'SELECT count(*) FROM "{table}"').fetchone()[0]
                if local_n != n:
                    fail(f"{table}: copied {n} rows but SQLite counts {local_n}")
                counts[table] = n
            src_digest = hashlib.sha256()
            for table in ("settings", "settings_version", "users", "config_profiles", "config_sessions"):
                if table not in pg_tables:
                    continue
                for row in pg.execute(sql.SQL("SELECT * FROM {} ORDER BY 1").format(sql.Identifier(table))):
                    values = tuple(sqlite_value(value) for value in row)
                    src_digest.update(table.encode())
                    src_digest.update(repr(tuple("" if value is None else str(value) for value in values)).encode())
            local_digest = digest(lite, dst_tables)
            if src_digest.hexdigest() != local_digest:
                fail("configuration digest mismatch before commit")
    lite.close()
    print(f"✅ copied {sum(counts.values())} rows across {len(counts)} tables")
    print(f"   configuration digest: {src_digest.hexdigest()[:16]}")
    for table, count in counts.items():
        if count:
            print(f"   {table}: {count}")


if __name__ == "__main__":
    main()
