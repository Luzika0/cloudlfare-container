# Recover pn-worker-portal into standalone staging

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
cp /private/pre-import.sqlite /private/staging.sqlite
python3 migration/portal.py /private/portal.sqlite /private/staging.sqlite
# Review totals, then apply to the disposable staging copy only.
python3 migration/portal.py /private/portal.sqlite /private/staging.sqlite --apply
python3 migration/portal.py /private/portal.sqlite /private/staging.sqlite
```

The converter accepts full SQLite-style SQL, rejects trigger side effects, attachments, unsupported pragmas and incomplete transactions, and refuses overwrites. If the exporter produces an unsupported dialect, stop and review it. A known-good SQLite snapshot can be passed directly to portal.py. Unknown business tables, missing columns, invalid references and unsettled leases stop migration. An empty or truncated export can still have valid structure. Compare the report against independently recorded source totals.

The default dry run opens both inputs read-only. Apply uses one transaction and never updates existing customer rows. Repeating the same import verifies the snapshot and mapped accounts. Drift, partial imports and conflicting UUIDs require review and a fresh staging copy. Time-dependent reseller funding or expiration changes may also require a fresh snapshot.

## Mapping and cutover gates

| Source | Standalone result |
| --- | --- |
| portal_managed, portal_members, portal_member_controls, portal_trial_terms | Keep Telegram subject and plan relationships in d1_ tables. Project customer UUID, name, status, expiry, trial terms and paid IP override into accounts using vpn_access. Dry runs count external vpn_uuid links without local entitlement. Apply refuses unresolved links. Never grant from membership alone. |
| vpn_manual, vpn_meter | Preserve manual first use, days, connection and IP limits, quotas and active-epoch usage. Unstarted manual accounts retain a null expiry. Historical usage stays in d1_vpn_meter. Deleted accounts remain archive-only. |
| portal_resellers, reseller_customers, reseller_periods, reseller_intents, reseller_debits, reseller_orders | Preserve owners, handles, links, allocation terms, revisions, payments and renewal records. Capture d1_reseller_wallet and d1_reseller_balance. Apply the source funded IP limit and suspension state. These are point-in-time projections. Reconcile equal-time customer priority against original row order. Automated renewal and ongoing funding enforcement require a compatible business service before cutover. |
| portal_checkouts, portal_orders, portal_khpay, reseller_activity, pn_events and related business tables | Preserve typed values in matching d1_ tables without source triggers. Check live plan cents, paid reseller cents, debits, periods, balances, slots, counts and current vs historical bytes separately. Never add debit and period totals to sales. Sandbox payments grant nothing. No receipt binary or receipt object key is defined in this schema. Obtain any separate storage manifest and verify object checksums before declaring receipts recovered. |
| Sessions, login attempts, OIDC challenges, pairing codes, reseller card tokens, node credentials and operational caches | Excluded. Callback hashes and raw meter/lease IPs are cleared. Source has no portable customer password, device registry, HWID policy or ban table. If those exist elsewhere, obtain a separate reviewed mapping before enabling users. Existing target devices and bans are unchanged. |

The d1_ tables are recovery records. They do not expose a new portal or activate payments. Keep customer and reseller access disabled until a compatible identity service requires a fresh verified Telegram sign-in and matches the exact stored subject. Never match by display name or imported chat link. Reissue share tokens after verification. Use the existing VPS admin setup with an independent secret. Do not reuse portal sessions.

Block cutover for unresolved links, missing external restrictions or assets, financial differences, unreviewed reseller funding, or outstanding payment callbacks. Verify expiry, revocation, usage, ownership and isolation against staging. Keep both systems from accepting writes simultaneously. After separate approval, switch only during a maintenance window. Roll back rehearsal by discarding the staging copy. For an approved deployment rollback stop writers, reconcile post-cutover payments and usage, restore the verified backup using the parent README, restore previous configuration and routes, then reopen only one authority. Do not overwrite new transactions from an older backup.

## Required reseller reconciliation

Use a protected file outside the repository with each required reseller subject on its own line. Enter the original decimal text exactly, including leading zeros. Never open it in a spreadsheet that auto-converts numeric IDs. Do not commit the file or attach private reconciliation output to a public issue. Set file permissions to owner-only.

```sh
umask 077
python3 migration/portal.py /private/portal.sqlite /private/staging.sqlite \
  --owners-file /private/required.txt --reconcile > /private/before.json
python3 migration/portal.py /private/portal.sqlite /private/staging.sqlite \
  --owners-file /private/required.txt --reconcile --apply > /private/after.json
```

Verify both named owners appear before applying. Missing required owners fail closed. Dry runs without an existing snapshot show null for after. Apply compares every owner and complete customer records before commit. Compare before and after by the exact string key. Metrics include nondeleted customer count, count including deletions, purchased and allocated IP slots, available slots and wallet cents. Nondeleted includes expired or suspended rows. The source funding view determines allocation.

Keep IDs quoted as text in exports. The importer rejects nontext or nondecimal subjects, including rounded exponential notation. Recovery columns use TEXT and private JSON uses string keys. Any future portal/API must pass these as opaque strings through request validation, SQL parameters, JSON and display. No Number, parseInt, floating point, signed BIGINT, arithmetic or numeric sorting. A previously rounded decimal cannot be repaired from its digits alone. Check the required list against an independent trusted record.

Migration also rejects duplicate UUIDs across account sources (including deleted records), inconsistent usage UUID casing in the current epoch, invalid expiration storage types, broken renewal predecessors and negative reseller wallets. Resolve these against an independently verified source before retrying.
