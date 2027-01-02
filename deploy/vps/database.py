"""Run via docker compose exec -T admin python - backup or offline run for restore."""
import os
from pathlib import Path
import sqlite3
import sys
import tempfile
from contextlib import closing


def validate(conn):
    if conn.execute("PRAGMA integrity_check").fetchall() != [("ok",)]:
        raise ValueError("SQLite integrity check failed")
    conn.execute("SELECT uuid,enabled,used_bytes FROM accounts LIMIT 1")
    conn.execute("SELECT id FROM admin LIMIT 1")


def snapshot(source, target):
    with closing(sqlite3.connect(source.resolve().as_uri()+"?mode=ro", uri=True)) as src:
        with closing(sqlite3.connect(target)) as dst:
            src.backup(dst)
            validate(dst)
            dst.execute("PRAGMA journal_mode=DELETE")


def main():
    os.umask(0o077)
    db = Path(os.environ.get("DATA_DIR", "/data")) / "pncam.sqlite3"
    with tempfile.TemporaryDirectory(dir=db.parent) as directory:
        tmp = Path(directory) / "copy.sqlite3"
        if sys.argv[1:] == ["backup"]:
            snapshot(db, tmp)
            with tmp.open("rb") as stream:
                import shutil
                shutil.copyfileobj(stream, sys.stdout.buffer)
        elif sys.argv[1:] == ["restore-offline"]:
            import shutil
            with tmp.open("wb") as stream:
                shutil.copyfileobj(sys.stdin.buffer, stream)
            if not tmp.stat().st_size:
                raise ValueError("Empty backup")
            checked = tmp.with_name("checked.sqlite3")
            snapshot(tmp, checked)
            if db.exists():
                # Opening and closing the last writer checkpoints WAL before replacement.
                with closing(sqlite3.connect(db)) as old:
                    if old.execute("PRAGMA wal_checkpoint(TRUNCATE)").fetchone()[0]:
                        raise RuntimeError("Stop all writers first")
            if any(Path(str(db)+ext).exists() for ext in ("-wal","-shm","-journal")):
                raise RuntimeError("Database sidecars still present")
            os.replace(checked, db)
        else:
            raise SystemExit("Expected backup or restore-offline")


if __name__ == "__main__":
    main()
