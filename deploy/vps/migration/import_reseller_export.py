"""Import a selective D1 reseller JSON export as disabled admin accounts.

Rehearse on a disposable copy of an initialized PN-CAM VPS database first.
A short SQLite transaction also permits adding disabled rows to the running
standalone admin database after an online backup. This tool never contacts D1,
enables an account, or updates an existing row.
"""
import argparse
from collections import Counter
from contextlib import closing
from datetime import datetime, timezone
import json
from pathlib import Path
import re
import sqlite3
import uuid

FIELDS = (
    "uuid", "name", "enabled", "created_at", "device_limit", "hwid_limit",
    "peak_devices", "validity_days", "first_used_at", "expires_at",
    "bandwidth_limit_bytes", "used_bytes", "client_ip_limit",
)
MAX_INT = 2**63 - 1


def require(condition, message):
    if not condition:
        raise ValueError(message)


def integer(value, label, low=0, high=MAX_INT):
    require(type(value) is int and low <= value <= high, "Invalid " + label)
    return value


def timestamp(value, optional=False):
    if optional and value is None:
        return None
    integer(value, "timestamp", 0, 253402300799)
    # Match the UTC lexicographically sortable format used by the VPS API.
    return datetime.fromtimestamp(value, timezone.utc).isoformat(timespec="microseconds").replace("+00:00", "Z")


def load_rows(source):
    data = json.loads(Path(source).read_text(encoding="utf-8-sig"))
    require(isinstance(data, dict) and isinstance(data.get("accounts"), list)
            and isinstance(data.get("counts"), dict), "Expected selective reseller export")
    require(data.get("manual_review_required") is True, "Expected manual-review export")
    expected = data["counts"]
    require(bool(expected), "Empty reseller counts")
    for owner, count in expected.items():
        require(isinstance(owner, str) and re.fullmatch(r"[0-9]{1,40}", owner) is not None,
                "Invalid string reseller identifier")
        integer(count, "customer count")
    rows = {}
    totals = Counter()
    missing_expiry = 0
    unknown_funding = 0
    for item in data["accounts"]:
        require(isinstance(item, dict), "Invalid customer row")
        owner = item.get("owner")
        require(isinstance(owner, str) and owner in expected, "Unrecognized reseller")
        key = item.get("uuid")
        try:
            canonical = str(uuid.UUID(key))
        except (ValueError, TypeError, AttributeError):
            raise ValueError("Invalid VPN UUID") from None
        require(isinstance(key, str) and key.lower() == canonical and canonical not in rows,
                "Malformed or duplicate VPN UUID")
        name = item.get("name")
        require(isinstance(name, str) and len(name) <= 64 and "\x00" not in name,
                "Invalid customer name")
        created = timestamp(item.get("created_at"))
        expires = timestamp(item.get("expires_at"), optional=True)
        ip = integer(item.get("ip_limit"), "IP limit", 1, 65535)
        integer(item.get("blocked"), "blocked flag", 0, 1)
        integer(item.get("reseller_enabled"), "reseller enabled flag", 0, 1)
        quota = integer(item.get("quota_bytes"), "quota")
        used = integer(item.get("used_bytes"), "usage")
        require(item.get("activation_review_required") is True, "Expected account review flag")
        funded = item.get("funded_ip_limit")
        if funded is None:
            unknown_funding += 1
        else:
            integer(funded, "funded IP limit", 0, ip)
            # Preserve an explicitly known, lower positive limit. Zero funded
            # slots cannot be represented as an active account's IP limit.
            ip = max(1, funded)
        missing_expiry += expires is None
        # Source reseller access permits 64 transport sessions. The source
        # export has no HWID registry or bans. Keep all accounts disabled.
        rows[canonical] = (
            canonical, name, 0, created, 64, 0, 0, 0, None, expires, quota, used, ip,
        )
        totals[owner] += 1
    require(bool(rows), "No customer records")
    require({key: totals[key] for key in expected} == expected, "Customer count mismatch")
    return rows, {
        "accounts": len(rows), "owners": len(expected),
        "missing_expiry": missing_expiry, "unverified_funding": unknown_funding,
        "enabled_by_import": 0,
    }


def migrate(source, database, apply=False):
    source, database = Path(source), Path(database)
    require(source.is_file() and database.is_file(), "Source and initialized database must exist")
    require(not source.samefile(database), "Source and database must be distinct")
    rows, report = load_rows(source)
    mode = "rw" if apply else "ro"
    with closing(sqlite3.connect(database.resolve().as_uri() + "?mode=" + mode, uri=True,
                                 timeout=10)) as dst:
        require(dst.execute("PRAGMA integrity_check").fetchall() == [("ok",)], "SQLite integrity check failed")
        require(set(FIELDS) <= {r[1] for r in dst.execute("PRAGMA table_info(accounts)")},
                "Unsupported VPS accounts schema")
        require(dst.execute("SELECT 1 FROM sqlite_master WHERE type='table' AND name='admin'").fetchone() is not None,
                "Expected initialized VPS admin database")
        dst.execute("BEGIN IMMEDIATE" if apply else "BEGIN")
        try:
            new_rows = []
            existing = 0
            for key, row in rows.items():
                found = dst.execute("SELECT " + ",".join(FIELDS) + " FROM accounts WHERE lower(uuid)=?", (key,)).fetchall()
                if not found:
                    new_rows.append(row)
                else:
                    require(found == [row], "Existing UUID conflicts; no accounts changed")
                    existing += 1
            if apply:
                dst.executemany("INSERT INTO accounts(" + ",".join(FIELDS) + ") VALUES (" +
                                ",".join("?" for _ in FIELDS) + ")", new_rows)
                for key, row in rows.items():
                    require(dst.execute("SELECT " + ",".join(FIELDS) + " FROM accounts WHERE uuid=?", (key,)).fetchall() == [row],
                            "Read-back verification failed")
                dst.commit()
            else:
                dst.rollback()
            report.update({"new_accounts": len(new_rows), "already_present": existing,
                           "applied": apply})
            return report
        except BaseException:
            dst.rollback()
            raise


def main():
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("source", type=Path)
    cli.add_argument("database", type=Path)
    cli.add_argument("--apply", action="store_true", help="Insert disabled accounts into the target database")
    args = cli.parse_args()
    try:
        print(json.dumps(migrate(args.source, args.database, args.apply), indent=2))
    except (OSError, ValueError, KeyError, TypeError, OverflowError, sqlite3.Error) as exc:
        # Do not print credentials, customer names or raw data on errors.
        reason = str(exc) if type(exc) is ValueError and not isinstance(exc, json.JSONDecodeError) else type(exc).__name__
        cli.exit(1, "Import aborted: " + reason + "\n")


if __name__ == "__main__":
    main()
