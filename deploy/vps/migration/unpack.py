"""Recover a trusted full Wrangler SQL dump offline. Never connects to D1."""
import argparse
from contextlib import closing
import os
from pathlib import Path
import sqlite3
import tempfile

from portal import stage


def allow(action, arg, value, database, origin):
    # No ATTACH, extensions, side-effecting pragmas or replay of payment triggers.
    if origin is not None:
        return sqlite3.SQLITE_DENY
    if action == sqlite3.SQLITE_PRAGMA:
        return sqlite3.SQLITE_OK if arg in ("foreign_keys","defer_foreign_keys") else sqlite3.SQLITE_DENY
    if action == sqlite3.SQLITE_FUNCTION:
        return sqlite3.SQLITE_OK if value in ("length","substr","replace","char","unhex","typeof","json_valid") else sqlite3.SQLITE_DENY
    if action in (sqlite3.SQLITE_CREATE_INDEX,sqlite3.SQLITE_CREATE_TABLE,
                  sqlite3.SQLITE_CREATE_TRIGGER,sqlite3.SQLITE_CREATE_VIEW,
                  sqlite3.SQLITE_INSERT,sqlite3.SQLITE_READ,sqlite3.SQLITE_SELECT,
                  sqlite3.SQLITE_TRANSACTION,sqlite3.SQLITE_REINDEX):
        return sqlite3.SQLITE_OK
    if action==sqlite3.SQLITE_UPDATE and arg=="sqlite_master":
        return sqlite3.SQLITE_OK
    return sqlite3.SQLITE_DENY


def unpack(dump, path):
    # Validate in memory, then export just the business snapshot without live secrets.
    with closing(sqlite3.connect(":memory:")) as raw, closing(sqlite3.connect(":memory:")) as clean:
        raw.execute("PRAGMA trusted_schema=OFF")
        raw.set_authorizer(allow)
        raw.executescript(dump.read_text(encoding="utf-8"))
        if raw.in_transaction:
            raise ValueError("Incomplete dump transaction")
        raw.set_authorizer(None)
        stage(raw,clean)
        clean.commit()
        with tempfile.TemporaryDirectory(dir=path.parent) as root:
            temp=Path(root)/"snapshot"
            with closing(sqlite3.connect(temp)) as dst:
                clean.backup(dst)
            temp.chmod(0o600)
            os.link(temp,path)  # exclusive creation, no overwrites


if __name__=="__main__":
    os.umask(0o077)
    cli=argparse.ArgumentParser(description=__doc__)
    cli.add_argument("dump",type=Path)
    cli.add_argument("snapshot",type=Path)
    args=cli.parse_args()
    try:
        unpack(args.dump,args.snapshot)
    except (sqlite3.Error,OSError,ValueError) as exc:
        cli.exit(1,f"Export conversion aborted ({type(exc).__name__}). Verify schema, leases and full dump.\n")
