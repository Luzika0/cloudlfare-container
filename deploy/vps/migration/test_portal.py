from pathlib import Path
import sqlite3
import tempfile
import unittest
from unpack import unpack
from portal import migrate, FIELDS

class Migration(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.source = Path(tmp.name)/"source"
        self.target = Path(tmp.name)/"target"
        db = sqlite3.connect(self.source)
        db.executescript(Path(__file__).with_name("portal.sql").read_text())
        db.executescript("""
        INSERT INTO portal_members VALUES ('99999999999999999992','Alice',NULL,NULL,1700000000);
        INSERT INTO portal_members VALUES ('99999999999999999991','Shop',NULL,NULL,1700000000);
        INSERT INTO portal_managed(telegram_sub,uuid,plan_id,expires_at,quota_epoch)
        VALUES ('99999999999999999992','11111111-1111-4111-8111-111111111111','trial',2000000000,2);
        INSERT INTO vpn_meter VALUES ('11111111-1111-4111-8111-111111111111',1,'',500);
        INSERT INTO vpn_meter VALUES ('11111111-1111-4111-8111-111111111111',2,'',127);
        INSERT INTO vpn_manual VALUES ('22222222-2222-4222-8222-222222222222','Manual',1710000000,4,2,30,NULL,4096,1,1,NULL);
        INSERT INTO portal_resellers VALUES ('99999999999999999991',1,1700000000);
        INSERT INTO reseller_orders VALUES ('paid','99999999999999999991',5,20,1700000000,1700000900,'txn_first',1700000400,0,NULL);
        INSERT INTO reseller_orders VALUES ('wallet','99999999999999999991',4,20,1700000000,1700000900,'txn_next',1700000400,0,NULL);
        INSERT INTO reseller_intents VALUES ('wallet','credit',NULL);
        INSERT INTO reseller_debits VALUES ('renew','99999999999999999991',2,20,'renew',1700000000,1702000000,1700000000);
        INSERT INTO reseller_customers VALUES ('33333333-3333-4333-8333-333333333333','handle','99999999999999999991','Client',1700000000,NULL,2,1024,1,0,NULL);
        INSERT INTO portal_checkouts VALUES ('pay','sensitive','99999999999999999992','44444444-4444-4444-8444-444444444444','1m',149,'live','paid',1700000000,0,1700000001);
        INSERT INTO portal_khpay VALUES ('pay','txn_test',1700000900,NULL);
        INSERT INTO pn_events VALUES ('evt','node','test',1700000000,'Fixture');
        """)
        db.close()
        self.source.chmod(0o600)
        self.db=sqlite3.connect(self.target)
        self.addCleanup(self.db.close)
        self.db.execute("CREATE TABLE accounts("+FIELDS+",PRIMARY KEY(uuid))")

    def test_roundtrip(self):
        source=self.source.read_bytes()
        target=self.target.read_bytes()
        report=migrate(self.source,self.target)
        self.assertEqual(target,self.target.read_bytes())
        self.assertEqual(report["accounts"],3)
        self.assertEqual(report["totals"]["wallet_cents"],40)
        self.assertEqual(report["totals"]["reseller_paid_cents"],180)
        self.assertEqual(report["totals"]["live_checkout_cents"],149)
        for apply in (True,True,False):
            self.assertEqual(report,migrate(self.source,self.target,apply))
        self.assertEqual(self.source.read_bytes(),source)
        self.assertEqual(self.db.execute("SELECT name,enabled,device_limit,client_ip_limit,bandwidth_limit_bytes,used_bytes FROM accounts ORDER BY name").fetchall(),
                         [('Alice',1,64,1,30000000000,127),('Client',1,64,2,1024,0),('Manual',0,4,2,4096,0)])
        self.assertEqual(self.db.execute("SELECT name FROM sqlite_master WHERE type='table' ORDER BY name").fetchall(),
                         [('accounts',),('vpn_import',)])
        self.assertEqual(self.db.execute("PRAGMA table_info(vpn_import)").fetchone()[1],"digest")
        for private in (b"txn_test",b"99999999999999999991",b"live_checkout_cents",b"sensitive"):
            self.assertNotIn(private,self.target.read_bytes())
        self.assertIsNone(self.db.execute("SELECT expires_at FROM accounts WHERE name='Manual'").fetchone()[0])

    def test_sql_dump(self):
        dump = self.source.with_suffix(".sql")
        snapshot = self.source.with_suffix(".sqlite")
        with sqlite3.connect(self.source) as db:
            dump.write_text("\n".join(db.iterdump()))
        unpack(dump,snapshot)
        self.assertEqual(migrate(snapshot,self.target),migrate(self.source,self.target))
        with self.assertRaises(FileExistsError):
            unpack(dump,snapshot)
        dump.write_text("ATTACH DATABASE ':memory:' AS external;")
        with self.assertRaises(sqlite3.DatabaseError):
            unpack(dump,snapshot)

    def test_rollback(self):
        self.db.execute("INSERT INTO accounts(uuid) VALUES ('22222222-2222-4222-8222-222222222222')")
        self.db.commit()
        with self.assertRaises(sqlite3.IntegrityError):
            migrate(self.source,self.target,True)
        self.assertEqual(self.db.execute("SELECT count(*) FROM accounts").fetchone(),(1,))
        self.assertFalse(self.db.execute("SELECT 1 FROM sqlite_master WHERE name LIKE 'd1_%'").fetchone())

    def test_unsettled_leases(self):
        with sqlite3.connect(self.source) as db:
            db.execute("INSERT INTO vpn_leases VALUES ('x','test',1,1,'',1,42,NULL,NULL)")
        with self.assertRaisesRegex(ValueError,"Unsettled"):
            migrate(self.source,self.target)

    def test_drift(self):
        migrate(self.source,self.target,True)
        self.db.execute("UPDATE accounts SET used_bytes=999")
        self.db.commit()
        with self.assertRaisesRegex(ValueError,"drift"):
            migrate(self.source,self.target,True)

    def test_exact_owners(self):
        import json
        import uuid
        first,second="99999999999999999991","99999999999999999992"
        with sqlite3.connect(self.source) as db:
            db.execute("INSERT INTO portal_resellers VALUES (?,1,1700000000)",(second,))
            db.executemany("INSERT INTO reseller_customers VALUES (?,?,?,?,1700000000,NULL,1,0,1,0,NULL)",
                [(str(uuid.uuid4()),"card"+str(i),second if i%2 else first,"Fixture") for i in range(40)])
        with self.assertRaises(ValueError):
            migrate(self.source,self.target,True,["99999999999999999993"])
        self.assertEqual(self.db.execute("SELECT count(*) FROM accounts").fetchone()[0],0)
        private={}
        dump=self.source.with_suffix(".sql")
        recovered=self.source.with_suffix(".sqlite")
        with sqlite3.connect(self.source) as src:
            dump.write_text("\n".join(src.iterdump()))
        unpack(dump,recovered)
        migrate(recovered,self.target,True,[first,second],private)
        restored=json.loads(json.dumps(private))
        self.assertEqual(restored["verified_accounts"],{first:21,second:20})
        self.assertEqual(restored["before"][first]["wallet_cents"],40)
        self.assertEqual(restored["before"][second]["wallet_cents"],0)
        self.assertEqual(recovered.stat().st_mode & 0o777,0o600)
        with sqlite3.connect(recovered) as archive:
            self.assertEqual(archive.execute("SELECT distinct owner,typeof(owner) FROM reseller_customers ORDER BY owner").fetchall(),
                             [(first,"text"),(second,"text")])
            self.assertEqual(archive.execute("SELECT transaction_id FROM portal_khpay").fetchone(),('txn_test',))
            self.assertEqual(archive.execute("SELECT callback_hash FROM portal_checkouts").fetchone(),('',))

    def test_legacy_snapshot_refused_without_deleting(self):
        self.db.execute("CREATE TABLE d1_portal_orders(secret)")
        self.db.execute("INSERT INTO d1_portal_orders VALUES ('private')")
        self.db.commit()
        with self.assertRaisesRegex(ValueError,"clean"):
            migrate(self.source,self.target,True)
        self.assertEqual(self.db.execute("SELECT * FROM d1_portal_orders").fetchall(),[("private",)])

    def test_archive_permissions(self):
        self.source.chmod(0o644)
        with self.assertRaisesRegex(ValueError,"owner-only"):
            migrate(self.source,self.target,True)

    def test_monthly_slots_cannot_turn_into_permanent_access(self):
        with sqlite3.connect(self.source) as db:
            db.execute("UPDATE reseller_orders SET quantity=1 WHERE id='paid'")
            db.execute("""UPDATE reseller_debits SET starts_at=(SELECT first_day FROM reseller_clock),
                       ends_at=(SELECT following FROM reseller_clock)""")
            expected=db.execute("SELECT datetime(following,'unixepoch') FROM reseller_clock").fetchone()
        migrate(self.source,self.target,True)
        self.assertEqual(self.db.execute("SELECT datetime(expires_at) FROM accounts WHERE name='Client'").fetchone(),expected)

    def test_rounded_owner(self):
        with sqlite3.connect(self.source) as db:
            db.execute("UPDATE portal_members SET telegram_sub='1.0000000000000e+20' WHERE display_name='Alice'")
        with self.assertRaisesRegex(ValueError,"imprecise"):
            migrate(self.source,self.target,True)

    def test_unknown_schema(self):
        with sqlite3.connect(self.source) as db:
            db.execute("CREATE TABLE device_bans(uuid)")
        with self.assertRaises(ValueError):
            migrate(self.source,self.target,True)

    def assert_rejected(self, sql, reason):
        with sqlite3.connect(self.source) as src:
            src.executescript(sql)
        with self.assertRaisesRegex(ValueError,reason):
            migrate(self.source,self.target,True)
        self.assertEqual(self.db.execute("SELECT count(*) FROM accounts").fetchone(),(0,))
        self.assertFalse(self.db.execute("SELECT 1 FROM sqlite_master WHERE name LIKE 'd1_%'").fetchone())

    def test_deleted_uuid_collision(self):
        self.assert_rejected("""UPDATE vpn_manual SET deleted_at=1,validity_days=0,
            uuid=(SELECT uuid FROM portal_managed)""","Duplicate")

    def test_missing_owner(self):
        self.assert_rejected("DELETE FROM portal_resellers","Broken source")

    def test_unresolved_link(self):
        self.assert_rejected("UPDATE portal_members SET vpn_uuid='aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa' WHERE display_name='Shop'",
                             "Unresolved")

    def test_negative_wallet(self):
        self.assert_rejected("UPDATE reseller_debits SET quantity=8","Negative")

    def test_mismatched_usage(self):
        self.assert_rejected("""UPDATE vpn_manual SET uuid='AAAAAAAA-AAAA-4AAA-8AAA-AAAAAAAAAAAA';
            INSERT INTO vpn_meter SELECT lower(uuid),1,'',100 FROM vpn_manual""","case")

    def test_invalid_expiration(self):
        self.assert_rejected("UPDATE reseller_customers SET expires_at='invalid'","expiration")

    def test_broken_renewal(self):
        self.assert_rejected("""INSERT INTO reseller_periods VALUES
            ('next','paid','missing',1700000000,1702000000,1,1,20,'renew',1700000000)""","renewal")

    def test_funding_priority_and_restore(self):
        with sqlite3.connect(self.source) as src:
            src.execute("UPDATE portal_managed SET expires_at=1700000000")
            for i,name in enumerate(("Zulu","Alpha"),4):
                src.execute("""INSERT INTO reseller_customers VALUES
                    (?,?, '99999999999999999991',?,1700000000,NULL,4,1024,1,0,NULL)""",
                    (str(i)*8+"-1111-4111-8111-111111111111",name,name))
            dump=self.source.with_suffix(".sql")
            dump.write_text("\n".join(src.iterdump()))
        recovered=self.source.with_suffix(".sqlite")
        unpack(dump,recovered)
        with sqlite3.connect(self.target.with_suffix(".bak")) as backup:
            self.db.backup(backup)
            migrate(recovered,self.target,True)
            self.assertEqual(self.db.execute("""SELECT name,enabled,client_ip_limit FROM accounts
                WHERE name IN ('Zulu','Alpha','Client') ORDER BY name""").fetchall(),
                [('Alpha',0,1),('Client',1,2),('Zulu',1,3)])
            self.assertEqual(self.db.execute("SELECT expires_at FROM accounts WHERE name='Alice'").fetchone(),
                             ('2023-11-14T22:13:20+00:00',))
            backup.backup(self.db)
        self.assertEqual(self.db.execute("PRAGMA integrity_check").fetchall(),[("ok",)])
        self.assertEqual(self.db.execute("SELECT name FROM sqlite_master WHERE type='table'").fetchall(),[("accounts",)])
        self.assertEqual(self.db.execute("SELECT count(*) FROM accounts").fetchone(),(0,))

if __name__=="__main__":
    unittest.main()
