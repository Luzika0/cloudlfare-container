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
        self.assertEqual(self.db.execute("SELECT callback_hash FROM d1_portal_checkouts").fetchone(),('',))
        self.assertEqual(self.db.execute("SELECT transaction_id FROM d1_portal_khpay").fetchone(),('txn_test',))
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
        self.assertEqual(restored["before"],restored["after"])
        self.assertEqual(restored["after"][first]["customers"],21)
        self.assertEqual(restored["after"][second]["customers"],20)
        self.assertEqual(restored["after"][first]["wallet_cents"],40)
        self.assertEqual(restored["after"][second]["wallet_cents"],0)
        self.assertEqual(self.db.execute("SELECT distinct owner,typeof(owner) FROM d1_reseller_customers ORDER BY owner").fetchall(),[(first,"text"),(second,"text")])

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

if __name__=="__main__":
    unittest.main()
