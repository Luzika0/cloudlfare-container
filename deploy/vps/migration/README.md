# Import VPN accounts into admin-managed staging

Only VPN accounts and a verification digest enter the VPS database. The original export and converted SQLite archive stay on encrypted offline storage. Never mount either archive into Compose, serve it through the dashboard or commit it to Git.

This offline tool targets [Pn-worker schema.sql at dbc9922](https://github.com/Luzika0/Pn-worker/blob/dbc992246dfc6610d05e801e02e09c76a2612b75/schema.sql). It needs Python 3.11+ with SQLite 3.38+. It has no Cloudflare API calls or payment client. There is no distributed PostgreSQL target in this branch.

## Export boundary

1. Use synthetic fixtures for rehearsal. Get separate approval before any live export, freeze, cutover or production write. The database name alone does not identify a Cloudflare account. Have an authorized operator verify account, binding, environment and schema revision.
2. For an approved cutover, freeze changes, payment settlement and renewals at source. Drain VPN sessions and settle all reserved budgets. Record independent source counts and financial totals. Preserve the current timestamp, reseller funding order and month boundary in Cambodia time. Avoid crossing a renewal boundary during migration.
3. Obtain a full, consistent SQL export of pn-worker-portal following [Cloudflare's export procedure](https://developers.cloudflare.com/d1/best-practices/import-export-data/#export-an-existing-d1-database). Include schema and data. Never use a remote execute/import command. Retain an encrypted, access-controlled original and checksum. Store private files outside Git, restrict permissions and delete working copies after signoff.
4. Obtain a clean, offline copy of an initialized VPS database using the parent README backup procedure. Keep an independent pre-import snapshot. Verify the target has no matching accounts, including any initial bootstrap account. Use a trusted, isolated offline machine with sufficient RAM for the dump and staged tables. Do not feed untrusted SQL to this tool.

## Rehearse from deploy/vps

```sh
umask 077
python3 migration/test_portal.py
python3 migration/unpack.py /private/export.sql /private/portal.sqlite
test ! -e /private/staging.sqlite && cp -n /private/pre-import.sqlite /private/staging.sqlite
python3 migration/portal.py /private/portal.sqlite /private/staging.sqlite
# Review totals, then apply to the disposable staging copy only.
python3 migration/portal.py /private/portal.sqlite /private/staging.sqlite --apply
python3 migration/portal.py /private/portal.sqlite /private/staging.sqlite
```

The converter accepts full SQLite-style SQL, rejects trigger side effects, attachments, unsupported pragmas and incomplete transactions, and refuses overwrites. If the exporter produces an unsupported dialect, stop and review it. A known-good SQLite snapshot can be passed directly to portal.py. Unknown business tables, missing columns, invalid references and unsettled leases stop migration. An empty or truncated export can still have valid structure. Compare the report against independently recorded source totals.

The default dry run opens both inputs read-only. Apply uses one transaction and never updates existing customer rows. Repeating the same import verifies the snapshot and mapped accounts. Drift, partial imports and conflicting UUIDs require review and a fresh staging copy. Time-dependent reseller funding or expiration changes may also require a fresh snapshot.

## Account mapping and archive

- The converter creates an owner-only SQLite archive without overwriting files. The archive contains legacy business tables and private identifiers. It clears callback hashes and raw usage IPs and excludes operational secrets and sessions. Retain the complete encrypted original separately, including separate receipt files if applicable. File permissions alone do not encrypt data.
- The importer projects managed, manual and reseller-created users into the same admin accounts table. It keeps UUID identity in canonical lowercase, names, creation time, effective session and IP limits, usage in the current quota epoch, bandwidth quota, suspension, first use and expiration. Deleted users stay offline. Expired accounts retain their deadline. Unstarted manual accounts retain their validity period.
- Funding order follows creation time and source row order. Disabled and unfunded accounts remain disabled. Partial funding limits usable IPs. For accounts depending on monthly slots the importer uses the earliest of the original deadline, applicable grace deadline, next cycle or first current coverage end. This conservative cutoff may require an admin renewal even when some slots remain. Review those accounts manually. No payment or renewal service runs on the VPS.
- The only extra table is vpn_import with one SHA-256 digest for repeat verification. Owner IDs, wallet totals, orders, payment records, referral history and portal identities stay offline. Older targets with legacy business tables are rejected. Retain them securely and start from a clean pre-import backup. Never drop live tables.
- The source schema has no portable HWID registry or device bans. Existing destination devices and bans remain unchanged. Obtain independent restrictions and review them before enabling access. Verify source totals and equal-time funding order independently. Block cutover on unresolved VPN links, broken renewals, duplicate identities, missing restrictions, unreconciled usage or incomplete archives.

## Private reconciliation

Store one required reseller subject per line as exact decimal text, including leading zeros. Keep private reports and IDs on encrypted offline storage. Never use a spreadsheet to convert IDs.

```sh
umask 077
python3 migration/portal.py /private/portal.sqlite /private/staging.sqlite \
  --owners-file /private/required.txt --reconcile > /private/before.json
python3 migration/portal.py /private/portal.sqlite /private/staging.sqlite \
  --owners-file /private/required.txt --reconcile --apply > /private/after.json
```

The before field reports offline balances and customer counts. verified_accounts is null for an initial dry run. After apply it counts verified destination accounts by their original owner using only the offline mapping. Compare with the nondeleted source count, including suspended and expired users. Missing required owners abort the import.

For rehearsal rollback discard only the disposable staging copy and repeat from the verified backup. For a separately approved production rollback, stop writers, reconcile intervening changes, restore the verified database and matching configuration using the parent README, and reopen a single authority. Never overwrite new usage or transactions with stale data.

## Selected reseller export (manual activation)

If full D1 export is unavailable, a selective read-only customer JSON export can be imported as disabled admin accounts. The destination does not retain owner IDs or payment history. The JSON remains private; never commit it. Use the selected-export importer only with an authorized export containing the `counts`, `accounts`, and manual review flags. Missing expiry stays unset, the unverified stored IP limit is retained on a disabled account, source quota and usage are preserved, and no HWID records are inferred. All imported users remain disabled until you manually set expiry and verify restrictions. An admin decision is required before activation.

On an initialized standalone VPS that is running, copy the two generic import scripts into a private directory and run:

```sh
bash import_reseller_export.sh /private/reseller-customers.json
```

The wrapper snapshots SQLite online, rehearses the transaction on a disposable copy, and inserts disabled accounts into the running admin database. It never restarts services or overwrites accounts. Conflicting UUIDs abort the transaction. An exact repeat is harmless before account edits; after edits use manual reconciliation. Protect the backup and rehearsal files. The wrapper requires the current backup tool and compatible schema. 
