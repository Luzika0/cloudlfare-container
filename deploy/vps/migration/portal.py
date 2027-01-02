"""Offline pn-worker-portal snapshot to initialized, stopped PN-CAM SQLite."""
import argparse
from contextlib import closing
from datetime import datetime, timezone
import hashlib
import json
import os
from pathlib import Path
import sqlite3
import uuid

SKIP = set("""pn_capacity pn_direct_profiles pn_node_limits pn_nodes pn_performance_report
pn_policy pn_relay_quality pn_requests pn_tcp_handoffs pn_tcp_pending pn_tcp_retries
pn_udp_retries portal_login_limits portal_oidc portal_sessions reseller_cards
telegram_pairing vpn_settings vpn_traffic_alerts vpn_traffic_hourly _cf_KV
sqlite_sequence sqlite_stat1 sqlite_stat4 d1_migrations""".split())
FIELDS = ("uuid,name,enabled,created_at,device_limit,client_ip_limit,validity_days,"
          "first_used_at,expires_at,bandwidth_limit_bytes,used_bytes")
TOTALS = {
    "live_checkout_cents": "sum(amount_cents) FROM portal_checkouts WHERE state='paid' AND environment='live'",
    "reseller_paid_cents": "sum(quantity*unit_cents) FROM reseller_orders WHERE paid_at IS NOT NULL",
    "period_cents": "sum(quantity*unit_cents) FROM reseller_periods",
    "debit_cents": "sum(quantity*unit_cents) FROM reseller_debits",
    "wallet_cents": "sum(credit_cents) FROM reseller_wallet",
    "purchased_slots": "sum(purchased) FROM reseller_balance",
    "allocated_slots": "sum(allocated) FROM reseller_balance",
    "all_epochs_bytes": "sum(used) FROM vpn_meter",
}


def require(condition, reason):
    if not condition:
        raise ValueError(reason)


def utc(n):
    return None if n is None else datetime.fromtimestamp(n, timezone.utc).isoformat()


def tables(db):
    return {row[0] for row in db.execute("SELECT name FROM sqlite_master WHERE type='table'")}


def open_file(path, mode):
    db = sqlite3.connect(path.resolve().as_uri()+"?mode="+mode, uri=True)
    db.execute("PRAGMA trusted_schema=OFF")
    return db


IDENTITY = {"owner", "telegram_sub", "friend", "inviter"}


def valid_id(subject):
    return isinstance(subject,str) and subject.isascii() and subject.isdecimal() and 1<=len(subject)<=32


def owners(db, prefix=""):
    rows = db.execute(f"""SELECT b.owner,b.purchased,b.allocated,w.credit_cents,
            count(c.uuid),count(CASE WHEN c.deleted_at IS NULL THEN c.uuid END)
        FROM {prefix}reseller_balance b
        JOIN {prefix}reseller_wallet w ON w.owner=b.owner
        LEFT JOIN {prefix}reseller_customers c ON c.owner=b.owner
        GROUP BY b.owner ORDER BY b.owner""")
    result = {}
    for key,purchased,allocated,credit,total,current in rows:
        require(valid_id(key) and key not in result,"Imprecise or duplicate owner")
        require(all(type(x) is int for x in (purchased,allocated,credit)), "Invalid reseller balance")
        require(credit >= 0, "Negative reseller wallet")
        result[key] = dict(purchased=purchased,allocated=allocated,available=purchased-allocated,
                           wallet_cents=credit,customers=current,including_deleted=total)
    require(len(result)==db.execute(f"SELECT count(*) FROM {prefix}portal_resellers").fetchone()[0],
            "Missing reseller balance")
    return result


def stage(source, work):
    # Only execute the reviewed local schema. Never replay source triggers or views.
    work.executescript(Path(__file__).with_name("portal.sql").read_text())
    source.execute("BEGIN")
    expected = tables(work)
    actual = tables(source)
    require(expected <= actual and not actual-expected-SKIP, "Unsupported source tables or incomplete export")
    for table in sorted(expected):
        def fields(db):
            return [row[1] for row in db.execute(f"PRAGMA table_xinfo({table})")]
        cols = fields(work)
        require(set(fields(source)) == set(cols), "Unsupported columns in "+table)
        for col in IDENTITY.intersection(cols):
            require(all(valid_id(r[0]) for r in source.execute(f"SELECT {col} FROM {table}")),
                    "Invalid or imprecise identity in "+table)
        # Preserve rowid ordering for equal-time reseller allocation priority.
        select = ",".join(cols)
        order = " ORDER BY rowid" if table == "reseller_customers" else ""
        work.executemany(f"INSERT INTO {table} VALUES ({','.join('?' for _ in cols)})",
                         source.execute(f"SELECT {select} FROM {table}"+order))
        require(work.execute(f"SELECT count(*) FROM {table}").fetchone() ==
                source.execute(f"SELECT count(*) FROM {table}").fetchone(), "Source count mismatch")
    require(not work.execute("PRAGMA foreign_key_check").fetchone(), "Broken source relationships")
    # Even deleted records participate in the projection's LEFT JOINs.
    require(not work.execute("""SELECT 1 FROM (
        SELECT uuid FROM vpn_manual UNION ALL SELECT uuid FROM portal_managed
        UNION ALL SELECT uuid FROM reseller_customers
    ) GROUP BY lower(uuid) HAVING count(*)>1""").fetchone(), "Duplicate account UUID")
    require(not work.execute("""SELECT 1 FROM reseller_customers
        WHERE typeof(expires_at) NOT IN ('null','integer')
        UNION ALL SELECT 1 FROM portal_managed WHERE typeof(expires_at)<>'integer'
        UNION ALL SELECT 1 FROM vpn_manual WHERE typeof(first_used) NOT IN ('null','integer')
        LIMIT 1""").fetchone(), "Invalid expiration or first use")
    require(not work.execute("""SELECT 1 FROM reseller_periods p
        LEFT JOIN reseller_periods prev ON prev.id=p.previous_id
        WHERE p.previous_id IS NOT NULL AND
          (prev.id IS NULL OR prev.root_id<>p.root_id OR prev.starts_at>=p.starts_at)""").fetchone(),
        "Invalid renewal predecessor")
    require(not work.execute("""SELECT 1 FROM vpn_meter m JOIN vpn_access a
        ON m.uuid=a.uuid COLLATE NOCASE AND m.epoch=a.quota_epoch
        WHERE m.uuid<>a.uuid""").fetchone(), "Usage UUID case mismatch")
    require(not work.execute("SELECT 1 FROM vpn_leases WHERE spent IS NULL").fetchone(),
            "Unsettled leases. Drain and reconcile reservations before export.")
    require(not work.execute("""SELECT 1 FROM portal_khpay k JOIN reseller_orders r
                    ON k.transaction_id=r.transaction_id""").fetchone(), "Duplicate transaction")
    for table in ("portal_checkouts", "portal_orders"):
        work.execute(f"UPDATE {table} SET callback_hash=''")
    work.execute("UPDATE vpn_meter SET ip=''")
    work.execute("UPDATE vpn_leases SET ip=''")
    return expected | {"reseller_balance", "reseller_wallet"}


def accounts(db):
    # Without a renewal service, a monthly slot must not become permanent.
    rows = db.execute("""SELECT a.*,
           CASE WHEN f.prior_slots+f.funded>f.lifetime AND f.funded>0 THEN
              min(k.following,coalesce((SELECT min(x.ends_at) FROM reseller_coverage x
                  WHERE x.owner=f.owner AND x.starts_at<=k.observed AND x.ends_at>k.observed),k.following))
           END funding_end,coalesce(v.name,c.name,m.display_name) name,
           coalesce(v.created_at,c.created_at,m.created_at) created_at,
           coalesce(v.validity_days,0) days,v.first_used,coalesce(q.used,0) used
        FROM vpn_access a LEFT JOIN vpn_manual v ON a.uuid=v.uuid
        LEFT JOIN reseller_customers c ON c.uuid=a.uuid
        LEFT JOIN reseller_funding f ON f.uuid=a.uuid
        CROSS JOIN reseller_clock k
        LEFT JOIN portal_managed p ON p.uuid=a.uuid
        LEFT JOIN portal_members m ON m.telegram_sub=p.telegram_sub
        LEFT JOIN vpn_meter q ON a.uuid=q.uuid AND a.quota_epoch=q.epoch""")
    result = {}
    for row in rows:
        r = dict(zip([d[0] for d in rows.description],row))
        key = str(uuid.UUID(r["uuid"]))
        require(key not in result and key == r["uuid"].lower(), "Duplicate or malformed UUID")
        expire = r["expires_at"]
        if r["funding_end"] is not None:
            expire = min(expire, r["funding_end"])
        if expire == 253402300799 or (r["days"] and r["first_used"] is None):
            expire = None
        require(r["blocked"] in (0,1) and r["created_at"] is not None, "Invalid entitlement")
        result[key] = (key,r["name"],1-r["blocked"],utc(r["created_at"]),r["connection_limit"],
                       r["ip_limit"],r["days"],utc(r["first_used"]),utc(expire),r["quota_bytes"],r["used"])
    return result


def migrate(source, target, apply=False, required=(), details=None):
    require(not source.samefile(target), "Source and destination must be separate")
    if apply:
        require(source.stat().st_mode & 0o077 == 0, "Offline archive must be owner-only")
    with closing(open_file(source,"ro")) as src, closing(sqlite3.connect(":memory:")) as work, \
            closing(open_file(target,"rw" if apply else "ro")) as dst:
        names = stage(src, work)
        before = owners(work)
        require(all(valid_id(key) and key in before for key in required), "Required reseller missing or invalid")
        orphan = work.execute("""SELECT count(*) FROM portal_members m WHERE m.vpn_uuid IS NOT NULL
                     AND NOT EXISTS (SELECT 1 FROM vpn_access a WHERE a.uuid=m.vpn_uuid)""").fetchone()[0]
        require(not apply or not orphan, "Unresolved external VPN links")
        mapped = accounts(work)
        require("accounts" in tables(dst), "Initialize the VPS database first")
        require(set(FIELDS.split(",")) <= {r[1] for r in dst.execute("PRAGMA table_info(accounts)")},
                "Unsupported VPS account schema")
        require(dst.execute("PRAGMA integrity_check").fetchall()==[("ok",)], "Target integrity failure")
        dst.execute("BEGIN IMMEDIATE" if apply else "BEGIN")
        existing = tables(dst)
        require(not any(t.lower().startswith(("d1_", "portal_", "reseller_")) for t in existing),
                "Legacy business tables detected. Use a clean staging backup")
        repeat = "vpn_import" in existing
        # Keep the sanitized archive offline. Only a one-way manifest digest
        # may accompany account data into the admin database.
        digest = hashlib.sha256()
        counts = {}
        for t in sorted(names):
            cursor = work.execute("SELECT * FROM "+t)
            columns = [d[0] for d in cursor.description]
            rows = list(cursor)
            counts[t] = len(rows)
            digest.update(json.dumps([t,columns,rows],sort_keys=True).encode())
        digest.update(json.dumps(mapped,sort_keys=True).encode())
        if repeat:
            require(dst.execute("SELECT * FROM vpn_import").fetchall()==[(digest.hexdigest(),)],
                    "Different snapshot. Restore a clean staging backup first")
        elif apply:
            dst.execute("CREATE TABLE vpn_import(digest TEXT PRIMARY KEY)")
            dst.execute("INSERT INTO vpn_import VALUES (?)",(digest.hexdigest(),))
        for key,row in mapped.items():
            if apply and not repeat:
                dst.execute(f"INSERT INTO accounts({FIELDS}) VALUES ({','.join('?' for _ in row)})",row)
            found = dst.execute(f"SELECT {FIELDS} FROM accounts WHERE lower(uuid)=?",(key,)).fetchall()
            require(found==([row] if apply or repeat else []), "Account conflict or drift")
        verified = None
        if apply or repeat:
            # Every mapped row above was read back from the destination.
            # Join to the offline ownership list without persisting IDs.
            verified = dict.fromkeys(before,0)
            for key,owner in work.execute("SELECT uuid,owner FROM reseller_customers WHERE deleted_at IS NULL"):
                require(key.lower() in mapped, "Unmapped reseller customer")
                verified[owner] += 1
            require(all(n==before[k]["customers"] for k,n in verified.items()), "Customer count mismatch")
        if details is not None:
            details.update(before=before,verified_accounts=verified)
        totals = {}
        for label,query in TOTALS.items():
            value = work.execute("SELECT "+query).fetchone()[0] or 0
            require(type(value) is int,"Noninteger financial or usage value")
            totals[label] = value
        report = dict(counts=counts,totals=totals,accounts=len(mapped),unresolved_external_links=orphan,
                      current_used_bytes=sum(r[-1] for r in mapped.values()),
                      reauthentication_required=True,receipt_binaries="not present in source schema")
        if apply:
            dst.commit()
        return report


if __name__=="__main__":
    os.umask(0o077)
    cli=argparse.ArgumentParser(description=__doc__)
    cli.add_argument("source",type=Path)
    cli.add_argument("staging",type=Path)
    cli.add_argument("--apply",action="store_true")
    cli.add_argument("--owners-file", type=Path, help="Private newline-delimited required reseller subjects")
    cli.add_argument("--reconcile", action="store_true", help="Include private reseller IDs and balances in stdout")
    args=cli.parse_args()
    try:
        required = args.owners_file.read_text().splitlines() if args.owners_file else []
        require(not args.owners_file or (required and len(set(required))==len(required)), "Invalid owner list")
        details = {} if args.reconcile else None
        report = migrate(args.source,args.staging,args.apply,required,details)
        if details is not None:
            report["resellers"] = details
        print(json.dumps(report,indent=2))
    except (sqlite3.Error, ValueError, OSError, OverflowError) as error:
        reason = str(error) if type(error) is ValueError else type(error).__name__
        cli.exit(1,"Import aborted: "+reason+"\n")
