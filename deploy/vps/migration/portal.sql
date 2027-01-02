-- Adapted from Luzika0/Pn-worker schema.sql @ dbc992246dfc6610d05e801e02e09c76a2612b75. No triggers or production data.
CREATE TABLE portal_members (
  telegram_sub TEXT PRIMARY KEY,
  display_name TEXT NOT NULL,
  vpn_uuid TEXT UNIQUE,
  plan_id TEXT CHECK(plan_id IS NULL OR plan_id IN ('14d','1m','3m')),
  created_at INTEGER NOT NULL
);
CREATE TABLE portal_orders (
  id TEXT PRIMARY KEY,
  callback_hash TEXT NOT NULL,
  telegram_sub TEXT NOT NULL REFERENCES portal_members(telegram_sub),
  plan_id TEXT NOT NULL CHECK(plan_id IN ('14d','1m','3m')),
  amount_cents INTEGER NOT NULL CHECK(amount_cents IN(89,149,399)),
  currency TEXT NOT NULL DEFAULT 'USD' CHECK(currency='USD'),
  state TEXT NOT NULL DEFAULT 'pending' CHECK(state IN('pending','paid_sandbox')),
  environment TEXT NOT NULL DEFAULT 'sandbox' CHECK(environment='sandbox'),
  created_at INTEGER NOT NULL,
  checked_at INTEGER NOT NULL DEFAULT 0,
  paid_at INTEGER
);
CREATE TABLE portal_checkouts (
  id TEXT PRIMARY KEY,
  callback_hash TEXT NOT NULL,
  telegram_sub TEXT NOT NULL REFERENCES portal_members(telegram_sub),
  candidate_uuid TEXT NOT NULL UNIQUE,
  plan_id TEXT NOT NULL,
  amount_cents INTEGER NOT NULL,
  environment TEXT NOT NULL CHECK(environment IN ('sandbox','live')),
  state TEXT NOT NULL DEFAULT 'pending' CHECK(state IN ('pending','paid_sandbox','paid')),
  created_at INTEGER NOT NULL,
  checked_at INTEGER NOT NULL DEFAULT 0,
  paid_at INTEGER,
  CHECK ((plan_id='14d' AND amount_cents=89) OR (plan_id='1m' AND amount_cents=149) OR (plan_id='3m' AND amount_cents=399)),
  CHECK (state='pending' OR (state='paid_sandbox' AND environment='sandbox') OR (state='paid' AND environment='live')),
  CHECK ((state='pending' AND paid_at IS NULL) OR (state<>'pending' AND paid_at IS NOT NULL))
);
CREATE TABLE portal_managed (
  telegram_sub TEXT PRIMARY KEY REFERENCES portal_members(telegram_sub),
  uuid TEXT NOT NULL UNIQUE,
  plan_id TEXT NOT NULL CHECK(plan_id IN ('trial','14d','1m','3m')),
  expires_at INTEGER NOT NULL,
  trial_retry_at INTEGER NOT NULL DEFAULT 0,
  quota_epoch INTEGER NOT NULL DEFAULT 1,
  blocked INTEGER NOT NULL DEFAULT 0 CHECK(blocked IN (0,1)),
  revision INTEGER NOT NULL DEFAULT 1,
  synced_revision INTEGER NOT NULL DEFAULT 0,
  sync_attempt_at INTEGER NOT NULL DEFAULT 0,
  CHECK (synced_revision<=revision)
);
CREATE TABLE portal_calendar_orders (
  order_id TEXT PRIMARY KEY REFERENCES portal_checkouts(id) ON DELETE CASCADE
);
CREATE TABLE vpn_meter (
 uuid TEXT NOT NULL, epoch INTEGER NOT NULL, ip TEXT NOT NULL,
 used INTEGER NOT NULL CHECK(used>=0),PRIMARY KEY(uuid,epoch)
);
CREATE TABLE vpn_leases (
 id TEXT PRIMARY KEY,uuid TEXT NOT NULL,epoch INTEGER NOT NULL,revision INTEGER NOT NULL,
 ip TEXT NOT NULL,deadline INTEGER NOT NULL,budget INTEGER NOT NULL CHECK(budget>0),
 spent INTEGER CHECK(spent BETWEEN 0 AND budget), successor TEXT
);
CREATE TABLE vpn_manual (
 uuid TEXT PRIMARY KEY, name TEXT NOT NULL, created_at INTEGER NOT NULL,
 connection_limit INTEGER NOT NULL CHECK(connection_limit BETWEEN 1 AND 65535),
 ip_limit INTEGER NOT NULL CHECK(ip_limit BETWEEN 0 AND 65535),
 validity_days INTEGER NOT NULL CHECK(validity_days BETWEEN 0 AND 36500),
 first_used INTEGER, quota_bytes INTEGER NOT NULL CHECK(quota_bytes>=0),
 blocked INTEGER NOT NULL DEFAULT 0, revision INTEGER NOT NULL DEFAULT 1,
 deleted_at INTEGER
);
CREATE TABLE portal_member_controls (
 telegram_sub TEXT PRIMARY KEY REFERENCES portal_members(telegram_sub) ON DELETE CASCADE,
 paid_ip_limit INTEGER CHECK(paid_ip_limit BETWEEN 1 AND 65535),
 request_kind TEXT CHECK(request_kind IN ('trial','ips')),
 requested_at INTEGER,
 declined INTEGER NOT NULL DEFAULT 0 CHECK(declined IN (0,1))
);
CREATE TABLE portal_trial_settings (
 id INTEGER PRIMARY KEY CHECK(id=1),
 revision INTEGER NOT NULL CHECK(revision>0),
 days INTEGER NOT NULL CHECK(days BETWEEN 1 AND 3650),
 quota_bytes INTEGER NOT NULL CHECK(quota_bytes BETWEEN 100000000 AND 1000000000000000),
 cooldown_days INTEGER NOT NULL CHECK(cooldown_days BETWEEN 0 AND 3650),
 published INTEGER NOT NULL CHECK(published IN (0,1)),
 headline TEXT NOT NULL CHECK(length(headline)<=80),
 headline_km TEXT NOT NULL CHECK(length(headline_km)<=80)
);
CREATE TABLE portal_trial_terms (
 telegram_sub TEXT NOT NULL REFERENCES portal_members(telegram_sub) ON DELETE CASCADE,
 epoch INTEGER NOT NULL CHECK(epoch>=0),
 offer_revision INTEGER NOT NULL,
 days INTEGER NOT NULL CHECK(days BETWEEN 1 AND 3650),
 quota_bytes INTEGER NOT NULL CHECK(quota_bytes BETWEEN 100000000 AND 1000000000000000),
 cooldown_days INTEGER NOT NULL CHECK(cooldown_days BETWEEN 0 AND 3650),
 started_at INTEGER, candidate_uuid TEXT,
 PRIMARY KEY(telegram_sub,epoch),
 CHECK(epoch=0 OR (started_at IS NOT NULL AND candidate_uuid IS NOT NULL))
);
CREATE TABLE portal_resellers (
 owner TEXT PRIMARY KEY REFERENCES portal_members(telegram_sub),
 enabled INTEGER NOT NULL CHECK(enabled IN (0,1)), created_at INTEGER NOT NULL
);
CREATE TABLE reseller_applications (
 owner TEXT PRIMARY KEY REFERENCES portal_members(telegram_sub) ON DELETE CASCADE,
 request_id TEXT NOT NULL UNIQUE,
 requested_at INTEGER NOT NULL,
 declined_at INTEGER
);
CREATE TABLE reseller_pricing (
 id INTEGER PRIMARY KEY CHECK(id=1), cents INTEGER NOT NULL CHECK(cents BETWEEN 1 AND 100000),
 revision INTEGER NOT NULL CHECK(revision>0)
);
CREATE TABLE reseller_price_overrides (
 owner TEXT PRIMARY KEY REFERENCES portal_resellers(owner) ON DELETE CASCADE,
 cents INTEGER CHECK(cents IS NULL OR cents BETWEEN 1 AND 100000),
 version TEXT NOT NULL, changed_at INTEGER NOT NULL
);
CREATE TABLE reseller_orders (
 id TEXT PRIMARY KEY, owner TEXT NOT NULL REFERENCES portal_resellers(owner),
 quantity INTEGER NOT NULL CHECK(quantity BETWEEN 1 AND 10000),
 unit_cents INTEGER NOT NULL CHECK(unit_cents BETWEEN 1 AND 100000),
 created_at INTEGER NOT NULL, expires_at INTEGER NOT NULL,
 transaction_id TEXT UNIQUE, paid_at INTEGER, checked_at INTEGER NOT NULL DEFAULT 0,
 closed TEXT CHECK(closed IN ('failed','cancelled','expired')),
 CHECK(paid_at IS NULL OR transaction_id IS NOT NULL)
);
CREATE TABLE reseller_customers (
 uuid TEXT PRIMARY KEY, handle TEXT NOT NULL UNIQUE, owner TEXT NOT NULL REFERENCES portal_resellers(owner),
 name TEXT NOT NULL, created_at INTEGER NOT NULL, expires_at INTEGER,
 ip_limit INTEGER NOT NULL CHECK(ip_limit BETWEEN 1 AND 65535),
 quota_bytes INTEGER NOT NULL CHECK(quota_bytes>=0),
 revision INTEGER NOT NULL DEFAULT 1, blocked INTEGER NOT NULL DEFAULT 0 CHECK(blocked IN (0,1)),
 deleted_at INTEGER
);
CREATE TABLE reseller_intents (
 order_id TEXT PRIMARY KEY REFERENCES reseller_orders(id) ON DELETE CASCADE,
 kind TEXT NOT NULL CHECK(kind IN ('new','renew','credit')),
 previous_id TEXT, CHECK((kind='renew')=(previous_id IS NOT NULL))
);
CREATE TABLE reseller_periods (
 id TEXT PRIMARY KEY, root_id TEXT NOT NULL REFERENCES reseller_orders(id) ON DELETE CASCADE,
 previous_id TEXT UNIQUE, starts_at INTEGER NOT NULL, ends_at INTEGER NOT NULL CHECK(ends_at>starts_at),
 anchor_day INTEGER NOT NULL CHECK(anchor_day BETWEEN 1 AND 31),
 quantity INTEGER NOT NULL CHECK(quantity BETWEEN 1 AND 10000),
 unit_cents INTEGER NOT NULL CHECK(unit_cents BETWEEN 1 AND 100000),
 method TEXT NOT NULL CHECK(method IN ('new','renew','credit','auto')),
 charged_at INTEGER NOT NULL, CHECK((method='new')=(previous_id IS NULL)),
 CHECK(previous_id IS NOT NULL OR root_id=id)
);
CREATE TABLE reseller_autopay (
 root_id TEXT PRIMARY KEY REFERENCES reseller_orders(id) ON DELETE CASCADE,
 max_cents INTEGER NOT NULL CHECK(max_cents BETWEEN 1 AND 100000)
);
CREATE TABLE reseller_cutover(installed);
CREATE TABLE reseller_wallet_rules (
 owner TEXT PRIMARY KEY REFERENCES portal_resellers(owner) ON DELETE CASCADE,
 max_cents INTEGER NOT NULL CHECK(max_cents BETWEEN 1 AND 100000)
);
CREATE TABLE reseller_debits (
 id TEXT PRIMARY KEY, owner TEXT NOT NULL REFERENCES portal_resellers(owner) ON DELETE CASCADE,
 quantity INTEGER NOT NULL CHECK(quantity>0),
 unit_cents INTEGER NOT NULL CHECK(unit_cents BETWEEN 1 AND 100000),
 method TEXT NOT NULL CHECK(method IN ('buy','renew','qr','auto')),
 starts_at INTEGER NOT NULL, ends_at INTEGER NOT NULL CHECK(ends_at>starts_at), charged_at INTEGER NOT NULL
);
CREATE TABLE portal_khpay (
  order_id TEXT PRIMARY KEY REFERENCES portal_checkouts(id),
  transaction_id TEXT UNIQUE,
  expires_at INTEGER NOT NULL,
  closed TEXT CHECK(closed IN ('failed','expired','cancelled')),
  CHECK(transaction_id IS NULL OR substr(transaction_id,1,4)='txn_')
);
CREATE TABLE business_costs (
 month TEXT PRIMARY KEY, cents INTEGER NOT NULL CHECK(cents BETWEEN 0 AND 1000000000),
 updated_at INTEGER NOT NULL
);
CREATE TABLE business_reseller_daily (
 day TEXT NOT NULL, owner TEXT NOT NULL, bytes INTEGER NOT NULL CHECK(bytes>=0),
 PRIMARY KEY(day,owner)
) WITHOUT ROWID;
CREATE TABLE telegram_links (
 owner TEXT PRIMARY KEY, chat TEXT NOT NULL, linked_at INTEGER NOT NULL
);
CREATE TABLE telegram_delivery (
 owner TEXT NOT NULL, event TEXT NOT NULL, attempts INTEGER NOT NULL, retry_at INTEGER NOT NULL,
 sent_at INTEGER, created_at INTEGER NOT NULL, PRIMARY KEY(owner,event)
) WITHOUT ROWID;
CREATE TABLE reseller_activity (
 id INTEGER PRIMARY KEY, owner TEXT NOT NULL, handle TEXT NOT NULL,
 action TEXT NOT NULL, occurred_at INTEGER NOT NULL,
 ip_limit INTEGER NOT NULL, expires_at INTEGER, quota_bytes INTEGER NOT NULL
);
CREATE TABLE portal_coupons (
 code TEXT PRIMARY KEY, plan TEXT NOT NULL CHECK(plan IN ('all','14d','1m','3m')),
 cents INTEGER NOT NULL CHECK(cents BETWEEN 1 AND 398),
 max_uses INTEGER NOT NULL CHECK(max_uses BETWEEN 1 AND 100000),
 expires_at INTEGER NOT NULL, enabled INTEGER NOT NULL DEFAULT 1 CHECK(enabled IN (0,1)),
 created_at INTEGER NOT NULL
);
CREATE TABLE portal_coupon_orders (
 order_id TEXT PRIMARY KEY REFERENCES portal_checkouts(id) ON DELETE CASCADE,
 code TEXT NOT NULL REFERENCES portal_coupons(code), discount INTEGER NOT NULL CHECK(discount>0)
);
CREATE TABLE portal_referral_settings (
 id INTEGER PRIMARY KEY CHECK(id=1), enabled INTEGER NOT NULL CHECK(enabled IN (0,1)),
 inviter_days INTEGER NOT NULL CHECK(inviter_days BETWEEN 1 AND 90),
 friend_days INTEGER NOT NULL CHECK(friend_days BETWEEN 1 AND 90),
 revision INTEGER NOT NULL
);
CREATE TABLE portal_invitations (
 owner TEXT PRIMARY KEY REFERENCES portal_members(telegram_sub) ON DELETE CASCADE,
 code TEXT UNIQUE NOT NULL
);
CREATE TABLE portal_referrals (
 friend TEXT PRIMARY KEY REFERENCES portal_members(telegram_sub) ON DELETE CASCADE,
 inviter TEXT NOT NULL REFERENCES portal_members(telegram_sub) ON DELETE CASCADE,
 inviter_days INTEGER NOT NULL, friend_days INTEGER NOT NULL,
 accepted_at INTEGER NOT NULL, paid_order TEXT UNIQUE REFERENCES portal_checkouts(id) ON DELETE CASCADE,
 CHECK(friend<>inviter)
);
CREATE TABLE portal_day_rewards (
 owner TEXT NOT NULL REFERENCES portal_members(telegram_sub) ON DELETE CASCADE,
 source_order TEXT NOT NULL REFERENCES portal_checkouts(id) ON DELETE CASCADE,
 days INTEGER NOT NULL CHECK(days BETWEEN 1 AND 90), applied_at INTEGER,
 PRIMARY KEY(owner,source_order)
);
CREATE TABLE pn_events (
 event TEXT PRIMARY KEY, node TEXT NOT NULL, kind TEXT NOT NULL, at INTEGER NOT NULL, message TEXT NOT NULL
);
CREATE TABLE reseller_card_settings (
 owner TEXT PRIMARY KEY REFERENCES portal_resellers(owner) ON DELETE CASCADE,
 card_name TEXT NOT NULL CHECK(length(card_name)<=48),
 revision INTEGER NOT NULL CHECK(revision>0)
);
CREATE VIEW reseller_clock AS
 SELECT unixepoch() AS observed,
   unixepoch('now','+7 hours','start of month','-7 hours') AS first_day,
   unixepoch('now','+7 hours','start of month','+1 month','-7 hours') AS following;
CREATE VIEW reseller_wallet AS
 SELECT s.owner,s.enabled,
 coalesce((SELECT sum(o.quantity*o.unit_cents) FROM reseller_orders o JOIN reseller_intents i ON i.order_id=o.id
  WHERE o.owner=s.owner AND o.paid_at IS NOT NULL AND i.kind IN ('credit','renew')),0) -
 coalesce((SELECT sum(p.quantity*p.unit_cents) FROM reseller_orders o JOIN reseller_periods p ON p.root_id=o.id
  WHERE o.owner=s.owner AND p.previous_id IS NOT NULL),0) -
 coalesce((SELECT sum(d.quantity*d.unit_cents) FROM reseller_debits d WHERE d.owner=s.owner),0) AS credit_cents
 FROM portal_resellers s;
CREATE VIEW reseller_coverage AS
 SELECT o.owner,p.starts_at,p.quantity,p.quantity+p.quantity/10 AS slots,
   CASE WHEN p.ends_at<=(SELECT installed FROM reseller_cutover)
          OR EXISTS(SELECT 1 FROM reseller_periods n WHERE n.previous_id=p.id) THEN p.ends_at
        ELSE unixepoch(p.ends_at-1,'unixepoch','+7 hours','start of month','+1 month','-7 hours') END AS ends_at
 FROM reseller_orders o JOIN reseller_periods p ON p.root_id=o.id;
CREATE VIEW reseller_cycle AS
 SELECT s.owner,s.enabled,k.observed,k.first_day,k.following,
 coalesce((SELECT sum(o.quantity+o.quantity/10) FROM reseller_orders o
   WHERE o.owner=s.owner AND o.paid_at IS NOT NULL AND NOT EXISTS(
     SELECT 1 FROM reseller_intents i WHERE i.order_id=o.id)),0) AS lifetime,
 coalesce((SELECT sum(p.slots) FROM reseller_coverage p WHERE p.owner=s.owner
   AND p.ends_at=k.first_day),0) +
 coalesce((SELECT sum(d.quantity+d.quantity/10) FROM reseller_debits d WHERE d.owner=s.owner
   AND d.ends_at=k.first_day AND d.method='buy'),0) +
 coalesce((SELECT sum(d.quantity)+sum(d.quantity)/10 FROM reseller_debits d WHERE d.owner=s.owner
   AND d.ends_at=k.first_day AND d.method<>'buy'),0) AS carried,
 coalesce((SELECT sum(p.slots) FROM reseller_coverage p WHERE p.owner=s.owner
   AND p.starts_at<=k.observed AND p.ends_at>k.observed),0) +
 coalesce((SELECT sum(d.quantity+d.quantity/10) FROM reseller_debits d WHERE d.owner=s.owner
   AND d.ends_at=k.following AND d.method='buy'),0) AS additions,
 coalesce((SELECT sum(d.quantity)+sum(d.quantity)/10 FROM reseller_debits d WHERE d.owner=s.owner
   AND d.ends_at=k.following AND d.method<>'buy'),0) AS renewed
 FROM portal_resellers s CROSS JOIN reseller_clock k;
CREATE VIEW reseller_capacity AS
 SELECT owner,enabled,lifetime,first_day,observed,additions+renewed AS confirmed,
   additions+max(renewed,CASE WHEN observed<first_day+172800 THEN carried ELSE 0 END) AS monthly
 FROM reseller_cycle;
CREATE VIEW reseller_demand AS
 SELECT c.owner,c.uuid,c.created_at,c.rowid AS seq,c.ip_limit FROM reseller_customers c
 WHERE (c.deleted_at IS NULL AND (c.expires_at IS NULL OR c.expires_at>unixepoch()))
 OR ((c.deleted_at>unixepoch()-31 OR (c.deleted_at IS NULL AND c.expires_at BETWEEN unixepoch()-31 AND unixepoch()))
    AND EXISTS(SELECT 1 FROM vpn_leases l WHERE l.uuid=c.uuid AND l.spent IS NULL AND l.deadline>unixepoch()));
CREATE VIEW reseller_balance AS
 SELECT s.owner,s.enabled,s.lifetime+s.monthly AS purchased,
 coalesce((SELECT sum(d.ip_limit) FROM reseller_demand d WHERE d.owner=s.owner),0) AS allocated
 FROM reseller_capacity s;
CREATE VIEW reseller_assignments AS
 SELECT c.*,s.enabled,s.lifetime,s.monthly,s.confirmed,s.first_day,s.observed,coalesce((
   SELECT sum(d.ip_limit) FROM reseller_demand d WHERE d.owner=c.owner
    AND (d.created_at,d.seq)<(c.created_at,c.rowid)),0) AS prior_slots
 FROM reseller_customers c JOIN reseller_capacity s ON s.owner=c.owner WHERE c.deleted_at IS NULL;
CREATE VIEW reseller_funding AS
 SELECT a.*,min(a.ip_limit,max(0,a.lifetime+a.monthly-a.prior_slots)) AS funded
 FROM reseller_assignments a;
CREATE VIEW vpn_access AS
 SELECT m.uuid,m.revision,m.blocked,m.expires_at,m.quota_epoch,64 AS connection_limit,
   CASE WHEN m.plan_id='trial' THEN 1 ELSE coalesce(c.paid_ip_limit,3) END AS ip_limit,
   CASE WHEN m.plan_id='trial' THEN coalesce(t.quota_bytes,30000000000) ELSE 0 END AS quota_bytes
 FROM portal_managed m LEFT JOIN portal_member_controls c ON c.telegram_sub=m.telegram_sub
 LEFT JOIN portal_trial_terms t ON t.telegram_sub=m.telegram_sub AND t.epoch=m.quota_epoch
 UNION ALL
 SELECT uuid,revision,blocked,
   CASE WHEN validity_days=0 THEN 253402300799 ELSE coalesce(first_used,unixepoch())+validity_days*86400 END,
   1,connection_limit,ip_limit,quota_bytes
 FROM vpn_manual WHERE deleted_at IS NULL
 UNION ALL
 SELECT c.uuid,c.revision,CASE WHEN c.enabled=1 AND c.funded>0 THEN c.blocked ELSE 1 END,
   min(coalesce(c.expires_at,253402300799),CASE WHEN c.observed<c.first_day+172800
     AND c.prior_slots+c.funded>c.lifetime+c.confirmed THEN c.first_day+172800 ELSE 253402300799 END),
   1,64,max(1,c.funded),c.quota_bytes
 FROM reseller_funding c;
