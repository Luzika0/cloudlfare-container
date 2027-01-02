import os
from pathlib import Path
import sqlite3
import subprocess
import sys
import tempfile

with tempfile.TemporaryDirectory() as data:
    def run(mode, raw=None):
        return subprocess.run([sys.executable, Path(__file__).with_name("database.py"), mode],
                              env=dict(os.environ, DATA_DIR=data), input=raw, capture_output=True)

    db = Path(data) / "pncam.sqlite3"
    writer = sqlite3.connect(db)
    writer.executescript("""PRAGMA journal_mode=WAL;
        CREATE TABLE accounts(uuid,enabled,used_bytes);
        CREATE TABLE admin(id);
        INSERT INTO accounts VALUES ('customer',1,123);""")
    saved = run("backup")
    saved.check_returncode()
    writer.executescript("UPDATE accounts SET used_bytes=456")
    writer.close()
    assert run("restore-offline",b"broken").returncode != 0
    reader = sqlite3.connect(db)
    assert reader.execute("SELECT used_bytes FROM accounts").fetchone()==(456,)
    reader.close()
    run("restore-offline",saved.stdout).check_returncode()
    assert sqlite3.connect(db).execute("SELECT * FROM accounts").fetchone()==("customer",1,123)
    print("Live WAL backup, invalid restore rejection and offline recovery passed")
