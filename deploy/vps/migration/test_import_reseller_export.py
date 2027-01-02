import json
from pathlib import Path
import sqlite3
import tempfile
import unittest
import uuid
from import_reseller_export import FIELDS, load_rows, migrate

OWNER = "99999999999999999991"


def record():
    return dict(owner=OWNER, uuid=str(uuid.uuid4()), name="Example", created_at=1700000000,
                expires_at=None, ip_limit=2, blocked=0, reseller_enabled=1, quota_bytes=1024,
                used_bytes=31, funded_ip_limit=None, activation_review_required=True)


class SelectiveImport(unittest.TestCase):
    def setUp(self):
        root = tempfile.TemporaryDirectory()
        self.addCleanup(root.cleanup)
        self.source = Path(root.name) / "source.json"
        self.target = Path(root.name) / "database.sqlite"
        self.records = [record(), record()]
        self.refresh()
        with sqlite3.connect(self.target) as db:
            db.execute("CREATE TABLE admin(id INTEGER PRIMARY KEY)")
            db.execute("CREATE TABLE accounts(" + ",".join(FIELDS) + ", PRIMARY KEY(uuid))")

    def refresh(self):
        self.source.write_text(json.dumps(dict(counts={OWNER: len(self.records)},
            manual_review_required=True, accounts=self.records)))

    def test_round_trip(self):
        old = self.target.read_bytes()
        self.assertEqual(migrate(self.source, self.target)["new_accounts"], 2)
        self.assertEqual(self.target.read_bytes(), old)
        report = migrate(self.source, self.target, True)
        self.assertEqual(report["enabled_by_import"], 0)
        self.assertEqual(report["missing_expiry"], 2)
        self.assertEqual(report["unverified_funding"], 2)
        with sqlite3.connect(self.target) as db:
            self.assertEqual(db.execute("SELECT enabled,client_ip_limit,bandwidth_limit_bytes,used_bytes,expires_at,device_limit FROM accounts").fetchall(),
                             [(0,2,1024,31,None,64)] * 2)
        self.assertEqual(migrate(self.source, self.target, True)["already_present"], 2)

    def test_conflict_and_rollback(self):
        with sqlite3.connect(self.target) as db:
            db.execute("INSERT INTO accounts(uuid,name,enabled) VALUES (?,?,1)",
                       (self.records[1]["uuid"].upper(), "Existing"))
        with self.assertRaisesRegex(ValueError, "conflicts"):
            migrate(self.source,self.target, True)
        with sqlite3.connect(self.target) as db:
            self.assertEqual(db.execute("SELECT count(*) FROM accounts").fetchone(),(1,))
            self.assertEqual(db.execute("SELECT enabled FROM accounts").fetchone(),(1,))

    def test_duplicate_and_bad_counts(self):
        self.records[1]["uuid"] = self.records[0]["uuid"].upper()
        self.refresh()
        with self.assertRaisesRegex(ValueError,"duplicate"):
            load_rows(self.source)
        self.records[1] = record()
        self.refresh()
        data = json.loads(self.source.read_text())
        data["counts"][OWNER] = 1
        self.source.write_text(json.dumps(data))
        with self.assertRaisesRegex(ValueError,"count mismatch"):
            load_rows(self.source)

    def test_expired_funded_disabled(self):
        self.records[0].update(expires_at=1700000001, funded_ip_limit=1, blocked=1)
        self.records[1].update(funded_ip_limit=0, reseller_enabled=0)
        self.refresh()
        migrate(self.source,self.target,True)
        with sqlite3.connect(self.target) as db:
            self.assertEqual(db.execute("SELECT enabled,expires_at,client_ip_limit FROM accounts WHERE uuid=?",
                            (self.records[0]["uuid"],)).fetchone(),(0,"2023-11-14T22:13:21.000000Z",1))
            self.assertEqual(db.execute("SELECT enabled,client_ip_limit FROM accounts WHERE uuid=?",
                            (self.records[1]["uuid"],)).fetchone(),(0,1))

    def test_concurrent_reader_and_existing_user(self):
        with sqlite3.connect(self.target) as reader:
            reader.execute("PRAGMA journal_mode=WAL")
            reader.execute("INSERT INTO accounts(uuid,name,enabled,used_bytes) VALUES ('existing','Existing',1,444)")
            reader.commit()
            reader.execute("BEGIN")
            self.assertEqual(reader.execute("SELECT count(*) FROM accounts").fetchone(),(1,))
            migrate(self.source,self.target,True)
            self.assertEqual(reader.execute("SELECT count(*) FROM accounts").fetchone(),(1,))
            reader.rollback()
            self.assertEqual(reader.execute("SELECT count(*) FROM accounts").fetchone(),(3,))
            self.assertEqual(reader.execute("SELECT enabled,used_bytes FROM accounts WHERE uuid='existing'").fetchone(),(1,444))

    def test_precision(self):
        self.records[0]["owner"] = int(OWNER)
        self.refresh()
        with self.assertRaisesRegex(ValueError,"reseller"):
            load_rows(self.source)


if __name__ == "__main__":
    unittest.main()
